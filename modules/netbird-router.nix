# NetBird mesh peer for hosts that only route to internal services (`*.lab.bismigel.dev`).
#
# HARD INVARIANT: NetBird Masquerade (SNAT) MUST remain enabled in NetBird Cloud. The cluster
# nodes (`.80`/`.82`) reach the `.81`/media side over the LAN; if `.81` (`proton0` policy routing)
# sees a `100.64.0.0/10` packet without masquerade it answers out the WireGuard tunnel instead of
# `eno1` and blackholes the reply. Masquerade is what keeps the reply on `192.168.10.x`.
{ config, lib, pkgs, ... }:

{
  # Interface name is pinned so the firewall rules below and the peer identity cannot drift.
  # `login.enable = false`: enrolment is a one-time `netbird up --setup-key <KEY>` command, and
  # the setup key is a one-shot credential that never belongs in the Nix store.
  services.netbird.clients.lab = {
    interface = "nb-lab";
    login.enable = false;
    port = 51820;
    # Never open WireGuard's listen port to the internet: peers dial out.
    openFirewall = false;
  };

  environment.systemPackages = [ pkgs.netbird ];
  environment.variables.NB_DAEMON_ADDR = "unix:///run/netbird-lab/sock";

  # `mkAfter` composes with base.nix and host files without conflicting.
  networking.firewall.extraCommands = lib.mkAfter ''
    iptables -I nixos-fw 1 -i nb-lab -p tcp -m multiport --dports 22,53,80,443,8096 -j nixos-fw-accept
    iptables -I nixos-fw 1 -i nb-lab -p udp --dport 53 -j nixos-fw-accept
  '';

  networking.firewall.extraStopCommands = lib.mkAfter ''
    iptables -D nixos-fw -i nb-lab -p tcp -m multiport --dports 22,53,80,443,8096 -j nixos-fw-accept 2>/dev/null || true
    iptables -D nixos-fw -i nb-lab -p udp --dport 53 -j nixos-fw-accept 2>/dev/null || true
  '';
}
