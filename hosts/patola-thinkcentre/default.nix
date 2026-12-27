{ config, pkgs, lib, ... }:

{
  imports = [
    ../../modules/base.nix
    ../../modules/k3s.nix
    ../../modules/cni-cleanup.nix
    # homelab-backup-r2-copy lives here: the offline copy of R2 writes to
    # /mnt/data/backup-r2 on this host, deliberately a different machine from the
    # SD media mirror (2026-11-03).
    ../../modules/backup-local.nix
    ../../modules/backup-etcd.nix
    # The second DNS resolver (story 4.8, ADR 0020 in homelab-context). On this host because it carries no stateful role,
    # unlike .82, which is already the estate's single point for the media pool.
    ../../modules/dns-secondary.nix
    ../../modules/netbird-router.nix
    ./disko.nix
  ];

  networking.hostName = "patola-thinkcentre";

  # Static IP on the wired Intel I219-V (eno1).
  networking.networkmanager.enable = lib.mkForce false;
  networking.useDHCP = false;
  networking.interfaces.eno1.useDHCP = false;
  networking.interfaces.eno1.ipv4.addresses = [
    { address = "192.168.10.80"; prefixLength = 24; }
  ];
  networking.defaultGateway = "192.168.10.1";
  # DNS via the router's unbound, NOT 1.1.1.1 through the WireGuard tunnel.
  # Resolving through the tunnel means an egress fault becomes a DNS fault: on
  # 2026-11-01 wireguard-proton0 did not start, so `lookup ghcr.io` failed and
  # forty pods landed in ImagePullBackOff. The router is on the LAN; if it is
  # unreachable nothing else works either. Verified 2026-11-01: unbound on .1
  # answers for example.com with NOERROR and two records.
  networking.nameservers = [ "192.168.10.1" ];

  # Hardware: i5-6500T (Skylake), 16 GB, SanDisk 256G SATA SSD, Intel I219-V.
  # File systems come from disko.
  boot.initrd.availableKernelModules = [
    "ahci"
    "sd_mod"
    "xhci_pci"
    "usbhid"
    "usb_storage"
  ];
  boot.kernelModules = [ "kvm-intel" ];
  hardware.cpu.intel.updateMicrocode = true;
  hardware.enableRedistributableFirmware = true;

  # Workstation key (base.nix already adds the labanos key)
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILj/syjQTnLwTGNHC4IKec2QXJpzXOExBQKGJI6/p4Mz nix-station-opencode"
  ];

  # Joins sitaw-amd's embedded etcd as a server.
  #
  # Deliberately NOT tainted (unlike kamatis-mbp): the cluster only had two
  # schedulable nodes, and a 16 GB mini PC doing nothing but etcd is wasted.
  # Taint and failure tolerance get reassessed once it is carrying workloads.
  services.k3s = {
    # Capability labels, so manifests select *why* a pod needs a node rather than
    # which machine it happens to be. media-pool = /mnt/media lives here;
    # qsv = Intel QuickSync available for hardware transcoding.
    nodeLabel = [ "homelab.io/qsv=true" ];
    enable = true;
    role = "server";
    serverAddr = "https://192.168.10.82:6443";
    tokenFile = config.sops.secrets."k3s_cluster_token".path;
    extraFlags = toString [
      # k3s 1.37 bundles Gateway API CRDs as a dedicated chart; the NixOS 1.37.3 build does not
      # carry gateway-api-crd-1.7.1.tgz, so helm-install-gateway-api-crd loops on 404. We do not
      # use Gateway API CRDs; disable the addon declaratively.
      "--disable=gateway-api-crd"
      # The API VIP (kube-vip, gitops manifests/base/monitoring/kube-vip.yaml) has to be
      # in the serving certificate or clients get a TLS name error.
      # Secrets are encrypted at rest (story 10.1). Without this every Secret is stored as plaintext JSON in
      # etcd, and every etcd snapshot inherits that - so anything holding a backup could read every credential in
      # the cluster. k3s encrypts on write from the moment this starts; existing Secrets are re-encrypted with
      # `k3s secrets-encrypt reencrypt`.
      "--secrets-encryption"
      # An audit trail (story 10.2). There was none: "who deleted that" and "who read that Secret" had no answer.
      # Metadata level for everything, Request level for Secrets only - enough to answer both without logging
      # every request body in the cluster.
      # Not `--audit-policy-file`: k3s v1.34.5 does not define those as server flags (the first deploy attempt
      # rolled back with `Incorrect Usage: flag provided but not defined: -audit-policy-file`). They are kube-apiserver
      # flags, so they go through `--kube-apiserver-arg`, which is what k3s exposes for exactly this.
      #
      # The rollback is worth recording as a thing that worked: deploy-rs restored the previous generation, k3s came
      # back healthy on all three nodes, and nothing needed a human at a console.
      "--kube-apiserver-arg=audit-policy-file=/etc/k3s/audit-policy.yaml"
      "--kube-apiserver-arg=audit-log-path=/var/log/k3s-audit.log"
      "--kube-apiserver-arg=audit-log-maxage=30"
      "--kube-apiserver-arg=audit-log-maxbackup=10"
      "--kube-apiserver-arg=audit-log-maxsize=100"
      "--tls-san=192.168.10.100"
      # Cilium serves services now (story 10.10): kubeProxyReplacement=true in bakuran-gitops. Two datapaths
      # cannot coexist — while both ran, cross-node scrapes broke (cAdvisor through the API proxy and Longhorn
      # pod metrics, measured 2026-11-11). The two changes are one operation, split per node only for blast radius.
      "--disable-kube-proxy"
      "--flannel-backend=none"
      "--disable-network-policy"
      "--disable"
      "traefik"
      "--disable"
      "servicelb"
      "--write-kubeconfig-mode"
      "0600"
      # Container log rotation: 10Mi per file, 3 files per container, so the
      # kubelet keeps at most ~30Mi of stdout/stderr per container on /.
      "--kubelet-arg"
      "container-log-max-size=10Mi"
      "--kubelet-arg"
      "container-log-max-files=3"
      # NODE RESERVATIONS (2026-11-30). Until now the kubelet had NO system-reserved, no kube-reserved and
      # eviction-hard carried only the two filesystem signals: measured on sitaw-amd during the night's
      # incident, `kubeletconfig` reported systemReserved=None kubeReserved=None and evictionHard with
      # imagefs/nodefs only. With no swap and nothing reserved, memory climbed to 14.7G of 15.3G and the
      # kernel spent its time reclaiming; the kubelet stalled past the node-status timeout and the node
      # went NotReady three times, taking Forgejo and the artifact server's Postgres primary with it.
      # A node that OOMs the kubelet cannot evict anything, so the reservation is what makes eviction
      # possible at all: -1G for the system and the kubelet itself, and a 300Mi memory floor that makes
      # the kubelet evict pods instead of dying.
      "--kubelet-arg"
      "system-reserved=cpu=250m,memory=512Mi,ephemeral-storage=1Gi"
      "--kubelet-arg"
      "kube-reserved=cpu=250m,memory=512Mi"
      "--kubelet-arg"
      "eviction-hard=memory.available<300Mi,nodefs.available<10%,imagefs.available<10%"
      # Kubelet image GC: default high=85% is too close to full on a 98G root (the image store holds
      # 45G on .81 by 2026-12-21, 119 images of which 88 are <none>/old builds). Lower the high water
      # mark so unused images are collected at 70% instead of waiting until the root is nearly wedged.
      "--kubelet-arg"
      "image-gc-high-threshold=70"
      "--kubelet-arg"
      "image-gc-low-threshold=60"
      # Edge lock: NodePorts only on loopback, so only a local cloudflared
      # connector can reach them; LAN clients cannot bypass Cloudflare Access.
      "--kube-proxy-arg"
      "nodeport-addresses=127.0.0.1/32"
    ];
  };

  networking.firewall = {
    enable = true;
    # 2379/2380/10250 are node-to-node only; base.nix allowlists them to
    # 192.168.10.81-84 (+ pod CIDR for kubelet) via firewall.extraCommands.
    allowedTCPPorts = [ 22 6443 4240 4244 ];
    allowedUDPPorts = [ 8472 ];
    # 8096 on the LAN NIC only, since 2026-11-05 (story 8.3). Jellyfin is reachable at the kube-vip
    # service address 192.168.10.84, which any node may hold — `.80` was the node it landed on, and its
    # firewall allowed only 22/6443/4240/4244, so the VIP answered ICMP and timed out on TCP. The
    # cluster's own nodes masked this: their IPVS intercepts the VIP locally, so they returned 200
    # while every real client got nothing.
    interfaces.eno1.allowedTCPPorts = [ 80 443 8096 ];
  };

  # ---- Cloudflare tunnel connector (direct WAN; moved from .81 2026-12-27) ----
  # Two connectors give the edge HA (with .82) and each reaches the ingress ClusterIP over the LAN.
  # .81 cannot hold one: its ProtonVPN killswitch routes all egress through proton0 (public IP
  # 84.20.16.49), adding ~50-90ms and a QUIC reconnect path to the tunnel; Cloudflare balances
  # across connectors, so the edge was bimodal. .80/.82 both exit direct (142.188.66.229).
  # The tunnel is remote-managed, so this ingress map is only a reference fallback.
  services.cloudflared = {
    enable = true;
    tunnels."8dcc83bd-eb95-4c0d-8f71-b92a27d37649" = {
      credentialsFile = "/root/.cloudflared/8dcc83bd-eb95-4c0d-8f71-b92a27d37649.json";
      default = "http_status:404";
      ingress = {
        "ciceley.cc" = "http://10.43.46.55:80";
        "www.ciceley.cc" = "http://10.43.46.55:80";
        "bismigel.dev" = "http://10.43.46.55:80";
        "www.bismigel.dev" = "http://10.43.46.55:80";
        "miguelarbis.dev" = "http://10.43.46.55:80";
        "www.miguelarbis.dev" = "http://10.43.46.55:80";
        "status.bismigel.dev" = "http://10.43.46.55:80";
        "private.bismigel.dev" = "http://10.43.46.55:80";
        "grafana.bismigel.dev" = "http://10.43.46.55:80";
        "agent.bismigel.dev" = "http://10.43.46.55:80";
        "jellyfin.bismigel.dev" = "http://127.0.0.1:30096";
      };
    };
  };

  # SOPS: host key = age identity; k3s cluster token comes from Bitwarden-backed
  # SOPS (secrets/homelab.yaml) and decrypts on first boot.
  sops.defaultSopsFile = ../../secrets/homelab.yaml;
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  sops.secrets."k3s_cluster_token" = {
    owner = "root";
    mode = "0400";
  };
  sops.secrets."cloudflared_credentials" = {
    path = "/root/.cloudflared/8dcc83bd-eb95-4c0d-8f71-b92a27d37649.json";
    owner = "root";
    mode = "0400";
  };
  systemd.tmpfiles.rules = [
    "d /root/.cloudflared 0700 root root -"
  ];

  system.stateVersion = lib.mkForce "25.11";
}
