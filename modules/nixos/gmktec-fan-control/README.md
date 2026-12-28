# GMKtec M5 PLUS EC fan control (vendored)

Vendored from <https://github.com/huynhduc9905/gmktec-m5-fan-control>
at commit `405a992b49588bba6ca2c5f928aea14a51608cc6` (pulled 2026-12-28).
License: GPL-2.0-only (upstream's choice; this copy keeps it).

Copied files, byte-identical to upstream:

- `gmktec-fanctl` — the tool (Python 3; needs root and `/dev/port`).
- `package.nix` — its nixpkgs package.
- `module.nix` — NixOS module `hardware.gmktecFanControl`: applies the fan
  curve at boot and re-applies it on a timer (the EC reloads its factory
  table on resume).

Deliberately NOT vendored:

- `tools/tdp.sh` — a ryzenadj wrapper that pokes SMU power limits. We cut
  heat declaratively instead (the `cpu-boost-off` unit in
  hosts/revachol-cluster/revachol-common.nix); SMU register writes are a
  bigger hammer than this fleet needs.
- `tools/correlate.py` — the reverse-engineering instrument (EC SRAM
  correlation sweep), nothing a node should run.

Why vendor instead of a flake input: this module writes EC SRAM on all three
cluster nodes, and those exact bytes should be pinned and reviewable in this
repo, not floated on an upstream default branch. To update: re-vendor the
three files from a new upstream commit, keep them byte-identical, update the
commit hash above, and let CI evaluate the fleet.

Why it exists at all: the M5 Plus fan is driven entirely by the IT5570E EC
firmware. Linux sees no fan — no hwmon `pwm*`, no ACPI fan object — so
nothing could read or change it. The tool edits the EC's own fan-curve table
through the Super I/O SMFI window (`0x4E`/`0x4F`), and the EC keeps enforcing
the modified curve by itself; there is no polling daemon fighting it.

Safety rails (from the upstream tool):

- Refuses to write anything unless the Super I/O chip ID reads `0x5570`.
- Writes only the curve duty/bound bytes and verifies every write by readback.
- Serialises access with a lock (interleaved SIO index/data sequences would
  corrupt each other) — safe to run `status`/`monitor` alongside the module.
- All changes live in volatile EC SRAM: a power cycle fully restores the
  factory curve; `gmktec-fanctl restore` does it without rebooting.
- Levels 5-6 (the >74 °C steps) default to factory duty, so sustained-load
  cooling and the thermal protection above 96 °C are unchanged.

Built on top of the tool: `modules/nixos/gmktec-fan-metrics.nix` (fan RPM /
duty / level as node_exporter textfile metrics). Alerts:
gitops-cluster `infra/monitoring/fan-thermal-alerts.yaml`.
