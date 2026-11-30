{ config, pkgs, lib, ... }:

# Turns a host into a *staging host*: KVM, the br-staging bridge, and the tap
# devices the VM runners in ../staging/cluster-3node expect.
#
# Imported by kamatis-mbp (.83), which left the production cluster on 2026-10-28
# for exactly this purpose. The point of the machine is to be disposable: if a
# CNI or WireGuard experiment wedges it, it gets rebuilt, not debugged.
#
# Deliberately NOT a cluster node any more: staging VMs take memory the kubelet
# cannot account for, and a staging experiment must never be able to disturb
# etcd.
let
  bridge = "br-staging";
  subnet = "10.10.50.1/24";
  taps = [ "tap-server" "tap-agent1" "tap-agent2" ];

  mkBridge = pkgs.writeShellScript "staging-bridge" ''
    set -euo pipefail
    ip=${pkgs.iproute2}/bin/ip

    if ! $ip link show ${bridge} >/dev/null 2>&1; then
      $ip link add ${bridge} type bridge
      echo "created ${bridge}"
    fi
    $ip addr replace ${subnet} dev ${bridge}
    $ip link set ${bridge} up

    for t in ${builtins.concatStringsSep " " taps}; do
      if ! $ip link show "$t" >/dev/null 2>&1; then
        $ip tuntap add "$t" mode tap
        echo "created $t"
      fi
      $ip link set "$t" master ${bridge}
      $ip link set "$t" up
    done
  '';
in
{
  boot.kernelModules = [ "kvm-intel" "tun" ];

  # Grafana 13 on the staging host (2026-11-30). Production cannot take the 13.x bump yet: 13.3.2
  # initialises and then never opens a listener there, tested three ways (existing PVC state, a fresh
  # PVC without the boot-time plugin install, and an emptyDir instead of Longhorn). This box is the
  # cheap place to find out whether that is Grafana or the cluster: 16 GB, idle, and nothing on it
  # matters if it breaks.
  #
  # A container rather than services.grafana on purpose - the point is the upstream 13.x image, not
  # whatever nixpkgs happens to package. Admin password is Grafana's default and the port is LAN-only
  # on 192.168.10.83:3000; this host is disposable by design (see this directory's README).
  virtualisation.podman.enable = true;
  virtualisation.oci-containers = {
    backend = "podman";
    containers.grafana13 = {
      image = "docker.io/grafana/grafana:13.3.2";
      ports = [ "192.168.10.83:3000:3000" ];
      volumes = [ "/var/lib/grafana13:/var/lib/grafana" ];
      environment = {
        GF_SECURITY_ADMIN_USER = "admin";
        GF_USERS_ALLOW_SIGN_UP = "false";
        GF_ANALYTICS_REPORTING_ENABLED = "false";
        GF_ANALYTICS_CHECK_FOR_UPDATES = "false";
      };
      extraOptions = [ "--pull=newer" ];
    };
  };
  systemd.tmpfiles.rules = [ "d /var/lib/grafana13 0755 472 472 -" ];

  environment.systemPackages = with pkgs; [
    qemu_kvm
    iproute2
    socat
    cloud-utils
    # `staging-vm <name> <runner>` — the launcher used to live only in /root, so
    # the guests were reproducible from source but the thing that started them
    # was not. See staging/startvm.sh.
    (writeShellScriptBin "staging-vm" (builtins.readFile ./startvm.sh))
    # Consistent snapshots over QMP (snapshot.sh explains why qemu-img cannot do
    # this on a live guest).
    (writeShellScriptBin "staging-snap" (builtins.readFile ./snapshot.sh))
  ];

  systemd.services.staging-bridge = {
    description = "Staging bridge and tap devices for the lab VMs";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "${mkBridge}";
  };
}
