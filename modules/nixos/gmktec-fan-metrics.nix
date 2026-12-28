# Export GMKtec M5 PLUS fan state (RPM, PWM duty, curve level, EC CPU temp)
# from the IT5570E embedded controller into node-exporter's textfile collector.
#
# WHY: the M5 Plus fan is driven entirely by EC firmware and Linux sees no fan
# at all -- no hwmon pwm*, no ACPI fan object -- so node_hwmon_fan_speed_rpm
# is empty on these nodes and fan state was unverifiable from the cluster
# (the 2026-12-28 fan-noise investigation had to estimate RPMs from the stock
# curve table). The EC publishes fan state in its SRAM (firmware-computed RPM
# at 0x0298/0x0299, live PWM duty at 0x1805, active curve level at 0x077D,
# CPU temp at 0x0470), which the vendored gmktec-fanctl reads. This unit
# samples it every 30 s and writes:
#
#   node_fan_rpm                    fan RPM per the EC firmware
#   node_fan_duty                   live PWM duty (0-255)
#   node_fan_level                  active fan-curve level (1-6)
#   node_fan_ec_cpu_temp_celsius    EC CPU temp (mirrors k10temp)
#   node_cpu_boost_enabled          1 = boost on; the cpu-boost-off unit in
#                                   revachol-common.nix holds this at 0
#   node_fan_metrics_last_success_timestamp_seconds
#
# Alerted on by the gmktec-fan rule group in gitops-cluster
# infra/monitoring/fan-thermal-alerts.yaml. Same shape as
# node-runtime-drift-metrics.nix: oneshot + timer, atomic 0644 write --
# node-exporter (the DaemonSet) runs as uid 65534, and a root-0600 textfile
# breaks every scrape on the node (see that module's comment for the
# katsuragi 2026-12-14 incident).
{ pkgs, ... }:

let
  # Where node-exporter's textfile collector reads from on the host.
  textfileDir = "/var/lib/node_exporter/textfile_collector";

  fanctl = pkgs.callPackage ./gmktec-fan-control/package.nix { };

  exporter = pkgs.writeShellApplication {
    name = "gmktec-fan-metrics";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -eu -o pipefail

      out_dir=/var/lib/node_exporter/textfile_collector
      out_file=$out_dir/gmktec_fan.prom

      # One sample from the EC: "12:34:56 47C 45 1300 1" = clock temp duty
      # rpm level. Any EC access failure (wrong chip ID, /dev/port gone)
      # makes gmktec-fanctl exit non-zero and pipefail fail the pipeline, so
      # this unit fails loudly and NodeFanTelemetryStale names it.
      sample=$("${fanctl}/bin/gmktec-fanctl" monitor --interval 1 --seconds 1 | tail -n 1)
      read -r _clock temp duty rpm level <<< "$sample"
      temp=''${temp%C}

      # Malformed output must fail, not export garbage as gauges.
      for v in "$temp" "$duty" "$rpm" "$level"; do
        case "$v" in
          "" | *[!0-9]*)
            echo "gmktec-fan-metrics: unparsable EC sample: $sample" >&2
            exit 1
            ;;
        esac
      done

      # Only exported when the attribute exists (it does on every cpufreq
      # driver NixOS ships); the cpu-boost-off unit itself fails loudly if
      # the file is ever missing.
      boost=""
      if [ -r /sys/devices/system/cpu/cpufreq/boost ]; then
        boost=$(cat /sys/devices/system/cpu/cpufreq/boost)
      fi

      mkdir -p "$out_dir"
      tmp_file=$(mktemp "$out_dir/.gmktec_fan.XXXXXX")
      trap 'rm -f "$tmp_file"' EXIT

      {
        printf '# HELP node_fan_rpm CPU fan RPM reported by the IT5570E EC firmware (GMKtec M5 Plus).\n'
        printf '# TYPE node_fan_rpm gauge\n'
        printf 'node_fan_rpm %s\n' "$rpm"
        printf '# HELP node_fan_duty Live PWM duty (0-255) the EC is driving.\n'
        printf '# TYPE node_fan_duty gauge\n'
        printf 'node_fan_duty %s\n' "$duty"
        printf '# HELP node_fan_level Active fan curve level, 1-6.\n'
        printf '# TYPE node_fan_level gauge\n'
        printf 'node_fan_level %s\n' "$level"
        printf '# HELP node_fan_ec_cpu_temp_celsius CPU temperature from EC SRAM (tracks k10temp).\n'
        printf '# TYPE node_fan_ec_cpu_temp_celsius gauge\n'
        printf 'node_fan_ec_cpu_temp_celsius %s\n' "$temp"
        if [ -n "$boost" ]; then
          printf '# HELP node_cpu_boost_enabled 1 when AMD boost is on; cpu-boost-off (revachol-common.nix) holds it at 0. 1 = drifted or that unit failed.\n'
          printf '# TYPE node_cpu_boost_enabled gauge\n'
          printf 'node_cpu_boost_enabled %s\n' "$boost"
        fi
        printf '# HELP node_fan_metrics_last_success_timestamp_seconds Unix time of the last successful fan-metrics export.\n'
        printf '# TYPE node_fan_metrics_last_success_timestamp_seconds gauge\n'
        printf 'node_fan_metrics_last_success_timestamp_seconds %s\n' "$(date +%s)"
      } > "$tmp_file"

      # node-exporter (DaemonSet, uid 65534) must be able to read it -- see
      # node-runtime-drift-metrics.nix for the 0600 failure mode.
      chmod 0644 "$tmp_file"
      mv "$tmp_file" "$out_file"
      trap - EXIT

      echo "gmktec-fan-metrics: level=$level duty=$duty rpm=$rpm temp=$temp C boost=$boost"
    '';
  };
in
{
  # The collector needs the directory to exist; node-exporter cannot create it.
  systemd.tmpfiles.rules = [
    "d ${textfileDir} 0755 root root -"
  ];

  systemd.services.gmktec-fan-metrics = {
    description = "Export GMKtec M5 Plus (IT5570E EC) fan state for node-exporter";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${exporter}/bin/gmktec-fan-metrics";
    };
  };

  systemd.timers.gmktec-fan-metrics = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "gmktec-fan-metrics.service";
      OnBootSec = "1min";
      OnUnitActiveSec = "30s";
    };
  };
}
