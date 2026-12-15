# CPU package power, from Intel RAPL, published through node_exporter's textfile collector.
#
# Why not `--collector.rapl` on node-exporter itself:
#   - on the k3s nodes, node-exporter runs as a container confined by the cri-containerd AppArmor profile,
#     which carries `deny /sys/devices/virtual/powercap/** rwklx` (modules/base.nix) - the collector would
#     start, find nothing, and publish nothing, which is the failure mode this estate keeps paying for;
#   - `energy_uj` is mode 0400 root, and node-exporter runs as 65534 on every host here.
# So the read happens on the HOST, as root, in a tiny loop that writes a gauge. Same mechanism as the
# WireGuard, stray-CNI and backup-age metrics: a file in /var/lib/node-exporter/textfile, 0644, atomic.
#
# What it publishes (only where the domains exist - a host without RAPL writes nothing and says so in the log):
#   node_cpu_package_power_watts{domain="package-0"}   watts, 10 s window
#   node_cpu_dram_power_watts{domain="dram"}           watts, 10 s window (Intel client/server with DRAM domain)
#
# Measured 2026-12-15: `sum by (instance) (rate(kepler_node_package_joules_total{mode="dynamic"}))` read 3.0 W
# on calamansi-intel and 3.1 W on patola-thinkcentre, which is a floor (Kepler's `dynamic` mode excludes
# idle), and malunggay-ai had no Kepler at all. Wall power for any host remains unmeasured: there is no smart
# plug, and that is a purchase, not a manifest.
{ config, lib, pkgs, ... }:

let
  cfg = config.homelab.powerMetrics;
  textfileDir = cfg.textfileDirectory;

  sampler = pkgs.writeShellScript "rapl-power-sampler" ''
    set -u
    out=${lib.escapeShellArg "${textfileDir}/power.prom"}
    interval=${toString cfg.intervalSeconds}

    # Domains that expose energy_uj. package-N and their dram child live under intel-rapl:N and intel-rapl:N:2.
    domains() { ls -d /sys/class/powercap/intel-rapl:* 2>/dev/null || true; }
    read_uj() { cat "$1/energy_uj" 2>/dev/null || echo ""; }

    mapfile -t doms < <(domains)
    if [ "''${#doms[@]}" -eq 0 ]; then
      echo "rapl-power-sampler: no /sys/class/powercap/intel-rapl:* on this host - nothing published" >&2
      # Not an error: an AMD host without the amd_energy driver or a VM has no RAPL, and a silent absence is
      # honest. The metric simply does not exist, and a panel querying it shows no data rather than a zero.
      exit 0
    fi

    declare -A prev=()
    for d in "''${doms[@]}"; do prev["$d"]=$(read_uj "$d"); done
    sleep "$interval"

    tmp="$out.tmp.$$"
    : > "$tmp"
    for d in "''${doms[@]}"; do
      now=$(read_uj "$d")
      [ -n "$now" ] && [ -n "''${prev[$d]:-}" ] || continue
      # energy_uj wraps at max_energy_range_uj; a negative delta is a wrap, not a measurement.
      delta=$(( now - ''${prev[$d]} ))
      prev["$d"]="$now"
      [ "$delta" -ge 0 ] || continue
      # The domain names itself: package-0, core, uncore, dram, psys. Deriving these from the sysfs path is
      # how the first version published `domain="package-0:0"` for the core subdomain - a label nobody can
      # query and a number that means something else.
      dom=$(cat "$d/name" 2>/dev/null || echo unknown)
      watts=$(${pkgs.gawk}/bin/awk -v d="$delta" -v i="$interval" 'BEGIN{ if (i > 0) printf "%.2f", d/1000000/i }')
      [ -n "$watts" ] || continue
      case "$dom" in
        package-*) echo "node_cpu_package_power_watts{domain=\"$dom\"} $watts" >> "$tmp" ;;
        dram)      echo "node_cpu_dram_power_watts{domain=\"$dom\"} $watts" >> "$tmp" ;;
        core|uncore) echo "node_cpu_component_power_watts{component=\"$dom\"} $watts" >> "$tmp" ;;
        *)         : ;;
      esac
    done
    if [ -s "$tmp" ]; then
      chmod 0644 "$tmp"
      mv -f "$tmp" "$out"
    else
      rm -f "$tmp"
    fi
  '';
in
{
  options.homelab.powerMetrics = {
    enable = lib.mkEnableOption "CPU package/DRAM power from RAPL, published as a node_exporter textfile metric";
    intervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 10;
      description = "Sampling window. Long enough that the counter delta is far above its resolution, short enough to see a burst.";
    };
    textfileDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/node-exporter/textfile";
      description = "The directory node_exporter reads with --collector.textfile.directory.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d ${textfileDir} 0755 root root -" ];

    # A loop, not a timer: the gauge is a delta between two reads, so the sampler stays alive and keeps the
    # previous sample in memory. Restart=always because a host that loses RAPL should recover without a reboot.
    systemd.services.rapl-power-metrics = {
      description = "Publish CPU package power (RAPL) as a node_exporter textfile metric";
      wantedBy = [ "multi-user.target" ];
      after = [ "node-exporter.service" "prometheus-node-exporter.service" ];
      serviceConfig = {
        ExecStart = sampler;
        # Measured 2026-12-15: without this the unit ran with a PATH that has no awk, printed
        # "awk: command not found" once per sample, and left the previous (empty) textfile in place - a
        # sampler that looks active and publishes nothing. gawk is referenced absolutely too, so this is
        # belt and braces rather than the only guard.
        path = [ pkgs.coreutils pkgs.gawk ];
        Restart = "always";
        RestartSec = 5;
        # Reads /sys only; no network, no writes outside its own textfile.
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ReadOnlyPaths = [ "/sys/class/powercap" ];
        ReadWritePaths = [ textfileDir ];
        DynamicUser = false;
        User = "root";
      };
    };
  };
}