{
  config,
  pkgs,
  lib,
  user,
  inputs,
  ...
}:

{
  # TRIM: SSDs had gone un-trimmed since node install (529 days) — discards counter
  # showed ~150MB total per node. Packed FTL causes chronic write-latency collapse
  # (0.8ms idle -> 50-85ms under write bursts), which wedged Longhorn replicas into
  # the 2026-11-06..09 rebuild churn loops. Weekly fstrim keeps the FTL clean.
  services.fstrim.enable = true;

  imports = [
    # Shared Tailscale/subnet-router config (imported by cluster nodes + dolores).
    ../../modules/nixos/tailscale.nix
    ../../modules/nixos/k3s-gvisor.nix # gVisor runtime for sandboxed pods (RuntimeClass gvisor)
    # Exports the versions the node actually runs (k3s, open-iscsi, booted vs
    # switched generation) so a generation mismatch is alertable instead of
    # silent -- the mismatch that wedged every Longhorn attach on dubois on
    # 2026-11-27. See docs/runbooks/node-runtime-drift.md.
    ../../modules/nixos/node-runtime-drift-metrics.nix
    # Quiet fan curve for the ITE IT5570E EC on these GMKtec M5 Plus nodes
    # (vendored, provenance and safety rails in
    # modules/nixos/gmktec-fan-control/README.md) and fan-state telemetry
    # for node-exporter (gmktec-fan-metrics.nix).
    ../../modules/nixos/gmktec-fan-control/module.nix
    ../../modules/nixos/gmktec-fan-metrics.nix
  ];

  # WHY THE FAN CURVE: the three cluster nodes are GMKtec M5 Plus mini PCs
  # (Ryzen 7 5825U) whose fan is driven entirely by the ITE IT5570E EC --
  # Linux sees no fan at all (no hwmon pwm*, no ACPI fan object), and the
  # stock EC curve holds ~1300-2700 rpm across the 49-74 C band where these
  # CPUs sit under normal cluster load, so all three nodes ran their fans at
  # permanently audible speeds. Measured 2026-12-28: k10temp 47-62 C at
  # idle/normal load (82 C 24h peak on cuno during a load wave), which puts
  # the EC in curve levels 1-4 = ~1300-2700 rpm.
  #
  # The module drops the idle-band duties from 45/54/73/91 (~1300-2700 rpm)
  # to 25/32/40/50 (~600-1500 rpm) and leaves the >74 C steps at factory
  # values, so sustained-load cooling is unchanged -- upstream measured zero
  # CPU-temperature change from lowering the mid band (the chassis is
  # heatsink-limited, not airflow-limited; the extra rpm was pure noise).
  # The service re-applies the curve every 60 s (the EC reloads its factory
  # table on resume) and a power cycle restores the factory curve entirely,
  # so nothing here can wedge a node. Rollout staging is free: `nh os switch`
  # runs per node -- switch katsuragi first, check `systemctl status
  # gmktec-fan-control` and node_fan_rpm in Grafana, then dubois and cuno.
  hardware.gmktecFanControl.enable = true;

  # Second half of the quieting: stop feeding the fan curve boost spikes.
  # Disabling AMD boost takes single-thread bursts from 4.5 GHz down to the
  # ~3.5 GHz all-core ceiling: community measurements on GMKtec M-series
  # report idle k10temp dropping ~47 -> 35-40 C and load peaks ~90 -> 55-65 C,
  # which keeps the CPU inside the quietest fan band almost always. For
  # k3s/Longhorn the burst premium is noise, not throughput -- sustained
  # all-core clocks are unaffected.
  #
  # Fail-loud by design: if /sys/.../cpufreq/boost is missing (no cpufreq
  # driver) or the write does not stick, the unit lands in `systemctl
  # --failed`, and gmktec-fan-metrics exports the state as
  # node_cpu_boost_enabled (alerted as NodeCpuBoostEnabled in gitops
  # infra/monitoring/fan-thermal-alerts.yaml).
  #
  # Reverting: `git revert` + `nh os switch` only stops re-applying the
  # value -- the sysfs setting is volatile but survives a switch, so
  # re-enable immediately with:
  #   echo 1 | sudo tee /sys/devices/system/cpu/cpufreq/boost
  # (or just reboot onto the reverted generation).
  systemd.services.cpu-boost-off = {
    description = "Disable AMD CPU boost (keeps GMKtec M5 Plus fans in their lowest band)";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      f=/sys/devices/system/cpu/cpufreq/boost
      if [ ! -w "$f" ]; then
        echo "cpu-boost-off: $f is missing or not writable -- is a cpufreq driver loaded?" >&2
        exit 1
      fi
      echo 0 > "$f"
      readback=$(cat "$f")
      if [ "$readback" != "0" ]; then
        echo "cpu-boost-off: disabling boost failed (readback: $readback)" >&2
        exit 1
      fi
      echo "cpu-boost-off: CPU boost disabled (sysfs readback 0)"
    '';
  };

  # Third quieting lever (2026-12-28): amd-pstate EPP -> balance_power.
  #
  # With boost off the nodes idle at k10temp ~49-51 C -- right at the EC's
  # 49 C fan-off floor: katsuragi dips below it and goes fanless, cuno and
  # dubois sit 1-2 C above it and run the minimum fan (~600 rpm). The
  # kernel-default EPP (balance_performance) biases frequency ramps toward
  # performance even at idle; balance_power is the standard choice for
  # always-on boxes and typically saves a few watts at idle -- roughly the
  # 2 C that decides which side of that floor a node idles on. Sustained
  # throughput is barely affected: boost is already off and the governor
  # still ramps all cores under load; what changes is how eagerly clocks
  # are held up for tiny blips.
  #
  # Same contract as cpu-boost-off: fail loud into `systemctl --failed`
  # when the EPP sysfs files are missing (cpufreq driver not in
  # amd-pstate active mode) or a write does not stick. Revert: git revert
  # + switch, or echo balance_performance into the files by hand.
  systemd.services.cpu-epp-quiet = {
    description = "Set amd-pstate EPP to balance_power (less idle heat, cooler fan bands)";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      if [ ! -e /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference ]; then
        echo "cpu-epp-quiet: EPP sysfs missing -- is the cpufreq driver amd-pstate (active)?" >&2
        exit 1
      fi
      n=0
      for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/energy_performance_preference; do
        if [ ! -w "$f" ]; then
          echo "cpu-epp-quiet: $f is not writable" >&2
          exit 1
        fi
        echo balance_power > "$f"
        readback=$(cat "$f")
        if [ "$readback" != "balance_power" ]; then
          echo "cpu-epp-quiet: EPP write failed at $f (readback: $readback)" >&2
          exit 1
        fi
        n=$((n + 1))
      done
      echo "cpu-epp-quiet: EPP = balance_power on $n CPUs"
    '';
  };

  # Previously pinned+compiled a custom 6.17 from source to work around an NFS xattr
  # regression present from 6.12.44 onward (https://bbs.archlinux.org/viewtopic.php?id=307804).
  # `linux_6_16` was removed from nixpkgs (EOL upstream) as of the 26.05 bump, and the fix
  # has since landed upstream in-tree, so just take nixpkgs's default kernel again.
  # boot.kernelPackages left unset = pkgs.linuxPackages (whatever 26.05 ships as current).

  #
  # Shutting down cluster makes pods not shut down correctly
  # removing for now

  # Shut down cluster at 1 in the morning, wake up at certain times depending on the day
  #systemd.services."rtcwake-weekdays" = {
  #  description = "Suspending the system on weekdays";
  #  serviceConfig = {
  #    Type = "oneshot";
  #    ExecStart = "${pkgs.util-linux}/bin/rtcwake -m off -s 19080";
  #  };
  #};
#
#systemd.timers."rtcwake-weekdays" = {
#  description = "Run rtcwake at 1 AM on weekdays";
#  wantedBy = [ "timers.target" ];
#  timerConfig = {
#    OnCalendar = "Mon..Fri 01:00:00";
#    Persistent = true;
#  };
#};
#
#systemd.services."rtcwake-weekends" = {
#  description = "Suspending the system on weekends";
#  serviceConfig = {
#    Type = "oneshot";
#    ExecStart = "${pkgs.util-linux}/bin/rtcwake -m off -s 28800";
#  };
#};
#
#systemd.timers."rtcwake-weekends" = {
#  description = "Run rtcwake at 1 AM on weekends";
#  wantedBy = [ "timers.target" ];
#  timerConfig = {
#    OnCalendar = "Sat,Sun 01:00:00";
#    Persistent = true;
#  };
#};

  # Locale configuration
  i18n = {
    supportedLocales = [
      "en_GB.UTF-8/UTF-8"
      "es_ES.UTF-8/UTF-8"
      "en_US.UTF-8/UTF-8"
    ];
  };

  # Common networking settings
  networking.firewall.enable = false;
  networking.firewall.allowedTCPPorts = [
    22
    6443 # k3s: kube api server
    2379 # k3s, etcd clients
    2380 # k3s, etcd peers
  ];

  networking.firewall.allowedUDPPorts = [
    8472 # k3s, flannel
  ];

  boot.kernelModules = [
    "ip_vs"
    "ip_vs_rr" # Round Robin scheduler
    "ip_vs_wrr" # Weighted Round Robin scheduler
    "ip_vs_sh" # Source Hashing scheduler
    "nf_conntrack" # Required by IPVS
  ];

  boot.kernel.sysctl = {
    "net.ipv4.conf.all.arp_filter" = 0;

    "net.ipv4.conf.all.route_localnet" = 1;
    "net.ipv4.conf.enp2s0.route_localnet" = 1; # Also set it on the specific interface

    # Ignore ARP requests for IPs that dont match the receiving interface
    "net.ipv4.conf.enp2s0.arp_ignore" = 1;
    # When sending packets through enp2s0, the sending IP must exist in the interface
    # if not it may use Virtual IP from metallb
    "net.ipv4.conf.enp2s0.arp_announce" = 2;

    # Also good practice for Kubernetes networking in general
    "net.bridge.bridge-nf-call-iptables" = 1;
    "net.ipv4.ip_forward" = 1;
  };

  # k3s (kube-router/flannel) rewrites iptables when it starts, which can drop the
  # rules tailscaled installs to forward and masquerade subnet-router traffic: the
  # router node then forwards nothing (seen 2026-10-01 on dubois, 2026-10-05 on cuno,
  # both after k3s restarted later than tailscaled). Restart tailscaled a minute
  # after k3s starts, so its rules are reinstalled on top.
  systemd.services.k3s.serviceConfig.ExecStartPost = [
    "-+${pkgs.systemd}/bin/systemd-run --on-active=60 ${pkgs.systemd}/bin/systemctl restart tailscaled.service"
  ];

  # Enable agenix
  age = {
    identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
    secretsDir = "/run/agenix";
  };

  age.secrets.github_node_key = {
    file = ./secrets/github_node_key.age;
    mode = "600";
    owner = "ntb";
    group = "users";
  };

  age.secrets.k3s_token = {
    file = ./secrets/k3s_token.age;
    mode = "600";
    owner = "ntb";
    group = "users";
  };

  age.secrets.nas_node_key = {
    file = ./secrets/nas_node_key.age;
    mode = "600";
    owner = "ntb";
    group = "users";
  };

  age.secrets.gitops_deploy_key = {
    file = ./secrets/gitops_deploy_key.age;
    mode = "600";
    owner = "ntb";
    group = "users";
  };

  age.secrets.infisical_machine_creds_manifest = {
    file = ./secrets/infisical_machine_creds_manifest.age;
    mode = "600";
    owner = "ntb";
    group = "users";
  };

  age.secrets.etcd_s3_backup_manifest = {
    file = ./secrets/etcd_s3_backup_manifest.age;
    mode = "600";
    owner = "ntb";
    group = "users";
  };

  age.secrets.tailscale_authkey = {
    file = ./secrets/tailscale_authkey.age;
    mode = "600";
    owner = "root";
    group = "root";
  };

  programs.nix-ld.enable = true;

  # `nh os switch` instead of `sudo nixos-rebuild switch --flake /etc/nixos#<host>` —
  # nicer diffs, generation cleanup. Flake path matches the fleet convention
  # (every host's checkout now lives at /etc/nixos).
  programs.nh = {
    enable = true;
    flake = "/etc/nixos";
  };
  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Enable networking
  networking.networkmanager.enable = true;

  # Set your time zone.
  time.timeZone = "Europe/Madrid";

  # Configure console keymap
  console.keyMap = "uk";

  users.users.${user} = {
    isNormalUser = true;
    description = "Cluster User";
    extraGroups = [
      "wheel"
      "docker"
    ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMlMp3gOmuiGEjtG7d/c7CIqQpId49EZoX5Nu1J6Pfuo" # ntb user
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOOVwSQAPzm403xgtVXkniuc3r8v16l9rFl5CBJH8zZs" # cfv@hatsum
    ];
    #packages = with pkgs; [ ];
  };

  nixpkgs.config.allowUnfree = true;

  environment.systemPackages = with pkgs; [
    vim
    wget
    git
    htop
    tmux
    tcpdump
    # install agenix defined in flake
    inputs.agenix.packages.${pkgs.system}.default
    nixd
    nixfmt-rfc-style
    kubernetes-helm
    # for longhorn
    cryptsetup
    lvm2_vdo
    # nfs test
    acl
    nfs-utils
  ];

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;
  services.openssh.settings.PasswordAuthentication = false;
  services.openssh.settings.X11Forwarding = true;

  # Important to enable rpcbind for kubernetes NFS PVC mounting
  services.rpcbind.enable = true;

  # For longhorn
  services.openiscsi = {
    enable = true;
    name = "${config.networking.hostName}-initiatorhost";
  };

  # Boot-time guard for the iSCSI node-record database in /etc/iscsi/nodes.
  #
  # A node record that names a session parameter the local iscsiadm does not
  # know makes iscsiadm reject the WHOLE database (idbm parses the directory in
  # one pass), so one such record breaks every iscsiadm call on the node with
  # "iSCSI ERROR: Unknown parameter name node.session.<param> ... config file
  # .../default invalid", exit 7 -- not just its own target. longhorn-manager
  # runs the HOST's iscsiadm (`nsenter --mount=/host/proc/1/ns/mnt ... iscsiadm`,
  # its image installs no open-iscsi), so the whole node loses its engine
  # frontends ("failed to start up frontend: Failed to get node.session.scan
  # mode") and volumes on the other nodes whose engine lives there stall behind
  # it.
  #
  # This is a version mismatch, and it can only be a record from an EARLIER boot:
  # reader and writer within one boot are the same package. open-iscsi renames
  # and adds these parameters in PATCH releases -- 2.1.11 -> 2.1.12 renamed
  # node.session.conn_reopen_log_freq to node.session.sess_reopen_log_freq
  # (open-iscsi#540, longhorn#13733 -- why Longhorn's install docs warn about
  # 2.1.12), and 2.1.13 (2026-08-05) added node.session.login_redirect_max,
  # absent in 2.1.9-2.1.12.
  #
  # 2026-11-27: that turned the site-wide power event into a ~4.5h outage.
  # dubois had been switched to the newer nixpkgs-cluster lock (open-iscsi
  # 2.1.13) without it becoming the boot default, so the reboot came back on the
  # older generation (2.1.12 -- NixOS/nixpkgs a9e6d84 ships 2.1.12, the lock in
  # flake.lock 1f607aa ships 2.1.13) and the records it had written were suddenly
  # unreadable: 294 "config file ... invalid" + 147 "failed to start up
  # frontend" in an hour on dubois, 0 on cuno and katsuragi, which had not been
  # switched. Pol cleared it by hand with `rm -rf /etc/iscsi/nodes/*`.
  #
  # The records are a cache: Longhorn re-creates them on attach, and at a boot no
  # session can exist yet, so dropping them costs nothing (deleting the directory
  # is open-iscsi's own remedy, open-iscsi#463). The guard runs once per boot,
  # before iscsid, and touches nothing unless iscsiadm says the database is
  # unreadable -- and only for that reason, not for e.g. an iscsid that is not up
  # yet. It exits non-zero when it fires so the node shows up in
  # `systemctl --failed` rather than recovering quietly.
  #
  # What this does NOT fix: a node that boots an older generation than it was
  # running still ran the mismatched open-iscsi until the reboot (the guard fires
  # at the NEXT boot, when it may already have cost an outage), and a rollback in
  # place leaves the newer version's records in RAM with iscsid not restarted.
  # The discipline half is "nixos-rebuild boot", never a bare switch -- see
  # docs/runbooks/cluster-nixos-rebuild.md; `iscsiadm -m node -o show` (exit 7)
  # stays the detector for the rollback case.
  # Diagnosis and remedy: docs/runbooks/iscsi-node-records.md
  systemd.services.iscsi-node-record-guard = {
    description = "Drop iSCSI node records this open-iscsi cannot read";
    wantedBy = [ "iscsid.service" ];
    before = [ "iscsid.service" ];
    unitConfig.ConditionPathExists = "!/run/iscsi-node-record-guard.done";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = false;
    };
    script = ''
      # Not PATH: openiscsi installs iscsiadm into sbin, and systemd's `path`
      # option only ever adds bin/.
      iscsiadm="${config.services.openiscsi.package}/sbin/iscsiadm"
      marker=/run/iscsi-node-record-guard.done

      out=$("$iscsiadm" -m node -o show 2>&1)
      rc=$?
      # 0 = readable, 21 = ISCSI_ERR_NO_OBJS_FOUND, i.e. no records at all.
      if [ "$rc" -eq 0 ] || [ "$rc" -eq 21 ]; then
        touch "$marker"
        exit 0
      fi

      # Only a record-format problem justifies dropping the database.
      case "$out" in
        *"Unknown parameter name"* | *"config file"*"invalid"*)
          ;;
        *)
          echo "iscsi-node-record-guard: iscsiadm -m node -o show failed (exit $rc) for an unrelated reason; leaving /etc/iscsi/nodes alone:" >&2
          echo "$out" >&2
          exit 0
          ;;
      esac

      echo "iscsi-node-record-guard: the iSCSI node database is unreadable by $("$iscsiadm" --version 2>&1) -- dropping it; Longhorn re-creates records on attach:" >&2
      echo "$out" >&2
      for dir in /etc/iscsi/nodes/*; do
        [ -e "$dir" ] || continue
        echo "iscsi-node-record-guard: dropped $(basename "$dir")" >&2
      done
      rm -rf /etc/iscsi/nodes/* /etc/iscsi/send_targets/*
      touch "$marker"
      exit 1
    '';
  };

  # Longhorn (specifically nsenter) expects the necessary binaries in /bin.
  # so we bind the binaries to path (https://github.com/longhorn/longhorn/issues/2166)
  systemd.services.iscsid = {
    serviceConfig = {
      PrivateMounts = "yes";
      BindPaths = "/run/current-system/sw/bin:/bin";
    };
    # The BindPaths above binds /run/current-system/sw/bin -> /bin, but
    # /run/current-system is a symlink repointed on every `nh os switch`. A
    # long-running iscsid keeps the OLD store path bound; once that path is
    # GC'd the bind points at a deleted store path and iscsiadm vanishes from
    # iscsid's mount namespace. longhorn-manager then nsenter's into iscsid's
    # namespace to run iscsiadm and crashloops ("iscsiadm: No such file or
    # directory"). (2026-09-08: dubois hit this after gen 172.)
    #
    # This used to carry `restartTriggers = [ config.system.build.toplevel ]`
    # to restart iscsid on every rebuild. That is INFINITE RECURSION: this unit
    # is part of toplevel, so toplevel cannot be evaluated to decide whether to
    # restart the unit that defines it. It made the three cluster nodes
    # impossible to evaluate at all -- `nixos-rebuild` failed outright, which is
    # why the very fix it belonged to never reached a node. It went unnoticed
    # for twelve days because every node's /etc/nixos checkout predated it
    # (dubois sat at 5a812db, 2026-09-03), so nothing had pulled it yet.
    # Reproduced and confirmed on dubois 2026-09-20: eval fails with this line,
    # succeeds with it removed, nothing else changed.
    #
    # The `L+ /usr/bin/iscsiadm` tmpfiles rule below is what handles this now.
    # It targets the /run/current-system indirection rather than a store path,
    # so it follows every switch without anything being restarted, and Longhorn
    # resolves iscsiadm through /usr/bin before /bin. Its own comment records
    # that it was verified on all three nodes -- restoring crashlooping
    # longhorn-managers -- precisely in the case where iscsid was NOT restarted.
    #
    # If the restart is ever genuinely wanted back, it has to come from outside
    # toplevel (a system.activationScripts entry running `systemctl try-restart
    # iscsid`), never from restartTriggers. Be deliberate about it: restarting
    # iscsid disturbs live iSCSI sessions, i.e. attached Longhorn volumes.
  };

  # same as above
  systemd.tmpfiles.rules = [
    # Create a symbolic link /usr/bin/mount -> /run/current-system/sw/bin/mount
    "L /usr/bin/mount - - - - /run/current-system/sw/bin/mount"
    # Second line of defence for the iscsid BindPaths problem above. Longhorn
    # resolves iscsiadm through its container PATH (/usr/bin before /bin), and
    # this symlink targets the /run/current-system indirection rather than a
    # store path, so it keeps working across `nh os switch` and nix-gc without
    # depending on iscsid having been restarted. The bind can still dangle if
    # iscsid is not restarted (e.g. restartTriggers skipped); this catches
    # that case. L+ (not L) because a hand-made link to a store path already
    # exists on all three nodes and plain L would leave it in place.
    # Verified 2026-09-08 on all three nodes: a hand-made version of
    # this link brought crashlooping longhorn-managers straight back.
    "L+ /usr/bin/iscsiadm - - - - /run/current-system/sw/bin/iscsiadm"
  ];

  boot.blacklistedKernelModules = [ "nfsv3" ];
  boot.supportedFilesystems = [ "nfs" ];
  services.nfs.settings.nfsd = {
    rdma = false; # Remote Direct Memory Access
    vers3 = false;
    vers4 = false;
    "vers4.0" = false;
    "vers4.1" = false;
    "vers4.2" = true;
  };
  services.nfs.server = {
    enable = false;
  };
  # Configure git to use the decrypted github_node_key for SSH
  programs.ssh = {
    extraConfig = ''
      Host github.com
            AddKeysToAgent yes
            Hostname github.com
            IdentitiesOnly yes
            IdentityFile  ${config.age.secrets.github_node_key.path}
      Host dolores.home
            AddKeysToAgent yes
            Hostname dolores.home
            IdentitiesOnly yes
            IdentityFile  ${config.age.secrets.nas_node_key.path}
    '';
  };

  home-manager.users.${user} = {
    programs.git = {
      enable = true;
      userName = lib.mkOverride 10 "ntb";
      userEmail = lib.mkOverride 10 "ipolmonxammar@gmail.com";
      extraConfig = {
        "safe" = {
          directory = "/etc/nixos";
        };
      };
    };
  };

  # Common security settings
  security.sudo.wheelNeedsPassword = true;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It's perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "24.11"; # Did you read the comment?
}
