{ config, pkgs, lib, sshPubKey, ... }:

# malunggay-ai (.85) — Lenovo ThinkStation P520c (32 GB RAM, NVIDIA RTX A4500 20 GB ECC).
#
# Dedicated, bleeding-edge AI host running a standalone single-node k3s cluster (SQLite, NOT joined
# to Bakuran's 3-node etcd cluster). Evaluates from the dedicated `nixpkgs-ai` (nixos-unstable)
# flake input so kernel, NVIDIA open drivers, CDI toolkit, and k3s stay latest without ever
# mutating .80/.81/.82.
#
# Deliberately does NOT import `modules/base.nix` or `modules/k3s.nix`:
#   - No Longhorn/open-iscsi, no cloudflared, no cluster .80-.84 node-to-node firewall rules.
#   - Sits at .85, outside Bakuran's trusted 192.168.10.80-192.168.10.84 range.
#   - Bakuran's ArgoCD (.82) deploys `clusters/ai/` one-way to :6443 and VictoriaMetrics scrapes
#     node-exporter (:9100) + dcgm-exporter (:9400), leaving ~29-30 GB of the 32 GB RAM free for
#     Strata's warm MoE expert cache.
{
  imports = [
    ./disko.nix
    ./dev.nix
      ./../../modules/power-metrics.nix
      ./../../modules/backup-openwebui.nix
      ./../../modules/ai-research-probe.nix
];

  nixpkgs.config.allowUnfree = true;

  networking.hostName = "malunggay-ai";

  # ---- Trust the estate's own CA ---------------------------------------------------------------
  # Everything on this host that talks to `https://llm.lan` failed verification until it was given
  # this file: `curl` exited 60 (unable to get local issuer), and `lane status` reported
  # "gateway: DOWN" while the gateway was serving - a false alarm from a diagnostic, which is the
  # worst kind. The sandboxed workers worked around it with ORCHESTRA_CA_BUNDLE; the host itself had
  # no equivalent.
  # The file is the public root CA from the other cluster (`ai-gateway/llm-tls` ca.crt, cn
  # malunggay-ai-root-ca). It is committed here because a trust anchor is configuration, not a
  # secret - and because an unstated one is how this drifts. Refresh it in the same PR that rotates
  # that CA.
  security.pki.certificateFiles = [ ./malunggay-ca.crt ];

  # ---- Boot, latest kernel, and P520c hardware -------------------------------------------------
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Latest mainline Linux kernel from `nixpkgs-ai` (nixos-unstable).
  boot.kernelPackages = pkgs.linuxPackages_latest;

  # Lenovo ThinkStation P520c: Intel Xeon W, NVMe, Intel I219-LM GbE (`e1000e`).
  boot.initrd.availableKernelModules = [
    "nvme"
    "xhci_pci"
    "ahci"
    "usbhid"
    "usb_storage"
    "sd_mod"
    "e1000e"
  ];
  boot.kernelModules = [ "kvm-intel" ];
  # Disable the onboard Intel AX210 Wi-Fi card (`wlp4s0`) at the driver level so the host can
  # never dual-home onto VLAN 20 (network.md 7.13).
  boot.blacklistedKernelModules = [ "iwlwifi" ];
  boot.kernelParams = [ "intel_iommu=on" "iommu=pt" ];

  hardware.cpu.intel.updateMicrocode = true;
  hardware.enableAllFirmware = true;

  # Headless server: never suspend/hibernate.
  systemd.targets = {
    sleep.enable = false;
    suspend.enable = false;
    hibernate.enable = false;
    hybrid-sleep.enable = false;
  };

  # ---- Latest NVIDIA open driver + CDI container toolkit ---------------------------------------
  # RTX A4500 is Ampere GA102 professional workstation silicon: full-speed FP16/BF16->FP32 Tensor
  # Cores out of the box (do NOT install consumer `gpu-unlock` kernel modules). Open kernel modules
  # are NVIDIA's official path for Turing+ and track `linuxPackages_latest` fastest.
  hardware.graphics.enable = true;
  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia = {
    modesetting.enable = true;
    open = true;
    nvidiaSettings = false;
    nvidiaPersistenced = true;
    package = config.boot.kernelPackages.nvidiaPackages.latest;
  };
  hardware.nvidia-container-toolkit.enable = true;

  # ---- Networking: static 192.168.10.85/24 on wired VLAN 10 (eno1, f4:6b:8c:cb:f2:ec) ----------
  # Wired Intel I219-LM (`eno1`, `e1000e`, 1000Mb/s, verified 2026-12-01). Onboard AX210 Wi-Fi
  # (`wlp4s0`) is blacklisted above so this host never dual-homes VLAN 10 + VLAN 20.
  networking.networkmanager.enable = false;
  networking.useDHCP = false;
  networking.useNetworkd = true;
  systemd.network.enable = true;
  systemd.network.networks."10-lan" = {
    matchConfig.Name = "eno1";
    address = [ "192.168.10.85/24" ];
    routes = [ { Gateway = "192.168.10.1"; } ];
    dns = [ "192.168.10.1" "192.168.10.80" ];
    networkConfig.IPv6AcceptRA = false;
  };

  services.resolved = {
    enable = true;
    settings.Resolve = {
      LLMNR = "false";
      MulticastDNS = "false";
    };
  };

  # ---- Compressed swap: elasticity instead of stalls --------------------------------------------
  # There was no swap of any kind. PSI after one day of uptime reported ~1011 s in which *every*
  # task was stalled on memory reclaim - that is the freeze. With no swap the only responses to
  # running out are reclaim-thrash (slow) or the OOM killer (a session dies), and zram replaces both
  # with a cheap compression job at RAM speed: nothing touches the disk and nothing is thrown away.
  # 50% of RAM is only the device ceiling; it costs nothing until memory is actually tight.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
    algorithm = "zstd";
  };

  # ---- Kernel hardening + AI memory tuning -----------------------------------------------------
  boot.kernel.sysctl = {
    "kernel.kptr_restrict" = 2;
    "kernel.dmesg_restrict" = 1;
    "kernel.yama.ptrace_scope" = 1;
    "kernel.unprivileged_bpf_disabled" = 1;
    "net.core.bpf_jit_harden" = 2;
    "fs.protected_fifos" = 2;
    "fs.protected_regular" = 2;
    # k3s pod routing.
    "net.ipv4.ip_forward" = 1;
    "net.ipv4.conf.all.forwarding" = lib.mkForce 1;
    "net.ipv4.conf.default.forwarding" = 1;
    # `vm.swappiness = 1` used to sit here, with a note about keeping Strata's warm MoE experts in
    # RAM. That rule was about paging experts out to *disk*, and with no swap configured it did
    # nothing at all - it was inert, not protective. 60 keeps hot anonymous pages resident while
    # letting cold ones compress into zram, which is the trade that removes the stall without
    # evicting the expert weights that matter. Swap-in from zram is RAM-speed, not disk-speed.
    # `page-cluster = 0` reads one page per fault instead of a cluster: lower latency on zram.
    "vm.swappiness" = 60;
    "vm.page-cluster" = 0;
  };

  # ---- SSH & admin accounts (key-only, matching Bakuran policy) --------------------------------
  services.openssh = {
    enable = true;
    # Port 22 is source-scoped in `networking.firewall.extraCommands` below; do not open 0.0.0.0/0.
    openFirewall = false;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AllowUsers = [ "root" "calamansi" "labanos" ];
      MaxAuthTries = 3;
      LoginGraceTime = 30;
      ClientAliveInterval = 300;
      ClientAliveCountMax = 2;
      X11Forwarding = false;
    };
  };

  users.users.calamansi = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [ sshPubKey ];
  };

  users.users.root.openssh.authorizedKeys.keys = [
    sshPubKey
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILj/syjQTnLwTGNHC4IKec2QXJpzXOExBQKGJI6/p4Mz nix-station-opencode"
  ];

  # ---- Standalone single-node k3s (latest from nixpkgs-ai, SQLite, CDI enabled) ----------------
  # k3s 1.36+ runs containerd 2.x (`version = 3`) and imports
  # `/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/*.toml`.
  environment.etc."rancher/k3s/containerd-99-nvidia.toml".text = ''
    version = 3

    [plugins.'io.containerd.cri.v1.runtime']
      enable_cdi = true
      cdi_spec_dirs = ["/etc/cdi", "/var/run/cdi"]

    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.nvidia]
      privileged_without_host_devices = false
      runtime_type = "io.containerd.runc.v2"

    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.nvidia.options]
      BinaryName = "${pkgs.nvidia-container-toolkit.tools}/bin/nvidia-container-runtime.cdi"
      SystemdCgroup = true
  '';

  environment.etc."nvidia-container-runtime/config.toml".text = ''
    [nvidia-container-runtime]
    mode = "cdi"
    runtimes = ["/var/lib/rancher/k3s/data/current/bin/runc", "${pkgs.runc}/bin/runc"]

    [nvidia-container-runtime.modes.cdi]
    spec-dirs = ["/etc/cdi", "/var/run/cdi"]
    default-kind = "nvidia.com/gpu"
  '';

  # `sops-install-secrets` writes the bws token but does not create its directory, and a missing
  # parent fails activation rather than the file write. (Declared below with the secret.)
  systemd.tmpfiles.rules = [
    "d /home/labanos/.config 0755 labanos users -"
    "d /home/labanos/.config/bws 0700 labanos users -"
    "d /mnt/models 0755 root root -"
    # vramsched mode state persists here across scheduler pod restarts (bakuran-gitops
    # manifests/base/ai-platform/vramsched-state.yaml). uid/gid 65532 = the scheduler's runAsUser.
    "d /mnt/models/vramsched-state 0700 65532 65532 -"
    "d /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d 0755 root root -"
    "r /var/lib/rancher/k3s/agent/etc/containerd/config.toml.tmpl - - - -"
    "r /var/lib/rancher/k3s/agent/etc/containerd/config.toml.d/99-nvidia.toml - - - -"
    "L+ /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/99-nvidia.toml - - - - /etc/rancher/k3s/containerd-99-nvidia.toml"
  ];

  services.k3s = {
    enable = true;
    role = "server";
    clusterInit = false;
    package = pkgs.k3s_1_37;
    extraFlags = toString [
      # k3s 1.37 bundles Gateway API CRDs as a dedicated chart; the NixOS 1.37.3 build does not
      # carry gateway-api-crd-1.7.1.tgz, so helm-install-gateway-api-crd loops on 404. We do not
      # use Gateway API CRDs; disable the addon declaratively.
      "--disable=gateway-api-crd"
      "--node-ip=192.168.10.85"
      "--advertise-address=192.168.10.85"
      "--disable=traefik"
      "--disable=local-storage"
      "--secrets-encryption"
      "--write-kubeconfig-mode=0600"
      "--tls-san=llm.lan"
      "--tls-san=llm.lab.bismigel.dev"
      "--tls-san=malunggay-ai.internal"
      "--tls-san=192.168.10.85"
      "--kubelet-arg=container-log-max-size=10Mi"
      "--kubelet-arg=container-log-max-files=5"
      # Reserve host + `dev-herdr.slice` (12 GiB hard cap) + k3s overhead so Allocatable drops cleanly
      # from 8000m / 30.93 GiB to 7000m / 18 804 488Ki (~17.93 GiB). The 12 GiB is the slice's
      # MemoryMax in dev.nix: the two numbers are one decision, and if they drift apart kubelet is
      # promising memory it cannot defend. Still fits baseline 435m/1.14 GiB + llm-qwen4
      # 2000m/14 GiB req, and shortlist-train 5000m/12 GiB req; that job's 24 GiB limit plus a full
      # dev slice cannot coexist, which is the mutual exclusion already designed in.
      # Changing these restarts k3s.service — deploy only with lanes idle and no training active.
      "--kubelet-arg=system-reserved=cpu=500m,memory=12Gi"
      "--kubelet-arg=kube-reserved=cpu=500m,memory=1Gi"
    ];
  };

  # Ensure containerd CDI spec exists before k3s starts pods.
  systemd.services.k3s = {
    after = [ "nvidia-container-toolkit-cdi-generator.service" ];
    wants = [ "nvidia-container-toolkit-cdi-generator.service" ];
  };

  # ---- Host metrics for Bakuran's VictoriaMetrics ----------------------------------------------
  # Bind 0.0.0.0 and wait for network-online.target: binding 192.168.10.85 directly raced
  # systemd-networkd on boot (`bind: cannot assign requested address`, start-limit-hit).
  # The firewall below restricts tcp/9100 strictly to Bakuran cluster nodes (.80-.82).
  # `textfile` + the RAPL sampler (modules/power-metrics.nix) is what makes CPU package power a measured
  # number here rather than a modelled one: measured 2026-12-15, this host had no power metric at all, and
  # the estate-wide "cluster power" panel therefore described 3 of 4 k3s nodes. The collector itself cannot
  # read RAPL (`energy_uj` is 0400 root, node-exporter runs as nobody), so the host writes a gauge.
  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "0.0.0.0";
    port = 9100;
    enabledCollectors = [ "systemd" "nvme" "textfile" ];
    extraFlags = [ "--collector.textfile.directory=/var/lib/node-exporter/textfile" ];
  };
  homelab.powerMetrics.enable = true;
  systemd.services.prometheus-node-exporter = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  };

  # ---- Strict source-scoped firewall -----------------------------------------------------------
  # Keep `allowedTCPPorts` empty so nothing opens to 0.0.0.0/0. Inference backends (Strata/vLLM)
  # stay ClusterIP-only behind LiteLLM on :443; k8s API (:6443) and metrics (:9100/:9400/:9401)
  # admit only Bakuran and admin sources.
  networking.firewall = {
    enable = true;
    checkReversePath = false;
    trustedInterfaces = [ "cni+" "flannel+" ];
    allowedTCPPorts = [ ];
    allowedUDPPorts = [ ];
    extraCommands = ''
      # LiteLLM HTTPS front door (:443): LAN (including Bakuran cluster) + VLAN 20 clients.
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.0/24 --dport 443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.0/24 --dport 443 -j nixos-fw-accept

      # k3s API (:6443): Bakuran cluster nodes (.80-.82, so the ArgoCD application controller can
      # reach this cluster whichever node it is scheduled on), admin laptop Wi-Fi (.20.50), wired
      # admin (.150, .245).
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.80 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.81 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.82 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.50 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.150 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.245 --dport 6443 -j nixos-fw-accept

      # Metrics (:9100 node-exporter, :9400 dcgm-exporter, :9401 vllm read-only /metrics proxy):
      # Bakuran cluster nodes only (.80-.82).
      iptables -I nixos-fw 1 -p tcp -m iprange --src-range 192.168.10.80-192.168.10.82 -m multiport --dports 9100,9400,9401 -j nixos-fw-accept

      # NetBird mesh (`nb-lab`): the same two things a VLAN-20 phone gets - a shell and the LiteLLM
      # front door - so a roaming device needs no port forward and no VPN server on the router.
      iptables -I nixos-fw 1 -i nb-lab -p tcp --dport 22 -j nixos-fw-accept
      iptables -I nixos-fw 1 -i nb-lab -p tcp --dport 443 -j nixos-fw-accept

      # SSH (:22, key-only): LAN admin + admin laptop Wi-Fi (.20.50).
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.0/24 --dport 22 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.50 --dport 22 -j nixos-fw-accept

      # Jiffley Realms prototype (:8099, HTTP + WebSocket on the same origin), LAN only, NOT public.
      # Five sources, all narrow on purpose:
      #   * .20.50 is the admin-laptop Kea RESERVATION (opentofu/opnsense/kea.tf, fc:b0:de:18:16:5b), i.e. a fixed
      #     address rather than a hope. The laptop is on VLAN 20 (the single SSID "Master Siomai"), so this rule is
      #     what makes LAN play cross the router at all - without it the client sees a timeout and it looks like the
      #     server is not listening.
      #   * .20.51 is the personal-pc / gaming PC Kea RESERVATION (d8:80:83:c0:7c:d3), added 2026-12-18 with the
      #     matching `clients_jiffley` rule in opentofu/opnsense/firewall-clients.tf - the owner plays from the
      #     gaming PC, which the router's clients VLAN block and this firewall both refused before.
      #   * .10.86 is the wired-LAN PC (Kalachuchi-PC, same /24 as .85 so no router rule is involved), added
      #     2026-12-18 after a diagnosis: it could reach 22/80/443 and not 8099, because this allowlist had never
      #     included the LAN subnet and the chain ends in DROP (so the packet was filtered, no RST).
      #   * nb-lab is the NetBird mesh, so the same game is reachable while roaming without a port forward, and the
      #     traffic is WireGuard-encrypted.
      #   * 192.168.10.80-192.168.10.82 are the three Bakuran cluster nodes, so Bakuran's ingress-nginx can
      #     proxy realms.jiffley.com through the existing HA Cloudflare Tunnel. On jfr-server, JFR_TRUSTED_PROXY
      #     must match 192.168.10.80/32,192.168.10.81/32,192.168.10.82/32 so forwarded client addresses are
      #     trusted only from these proxies.
      # NOT opened to 192.168.20.0/24: that VLAN carries every Wi-Fi client in the house (phones, TVs, IoT, guests) and
      # the server's prototype join is ID-based. The shared token is the first control, this rule is the second.
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.50 --dport 8099 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.51 --dport 8099 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.86 --dport 8099 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -m iprange --src-range 192.168.10.80-192.168.10.82 --dport 8099 -j nixos-fw-accept
      iptables -I nixos-fw 1 -i nb-lab -p tcp --dport 8099 -j nixos-fw-accept
    '';
    extraStopCommands = ''
      iptables -D nixos-fw -p tcp -s 192.168.10.0/24 --dport 443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.0/24 --dport 443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.80 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.81 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.82 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.50 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.150 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.245 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -m iprange --src-range 192.168.10.80-192.168.10.82 -m multiport --dports 9100,9400,9401 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.0/24 --dport 22 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.50 --dport 22 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.50 --dport 8099 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.51 --dport 8099 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.86 --dport 8099 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -m iprange --src-range 192.168.10.80-192.168.10.82 --dport 8099 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -i nb-lab -p tcp --dport 8099 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -i nb-lab -p tcp --dport 22 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -i nb-lab -p tcp --dport 443 -j nixos-fw-accept 2>/dev/null || true
    '';
  };

  # ---- NetBird mesh: reach this host from anywhere, without opening a port ---------------------
  # The dev workspace is the main one now and the phone has to reach it from outside the house.
  # That rules out a VPN server on the router: it needs a public UDP endpoint, and this estate's
  # only public path is a Cloudflare Tunnel (HTTP). A mesh peer dials OUT instead, so the router
  # stays closed and the device works behind any NAT, including mobile data.
  #
  # Management stays on NetBird's SaaS. Self-hosted NetBird needs a publicly reachable STUN/TURN,
  # i.e. exactly the inbound UDP this cannot have, so a self-hosted relay would be unreachable for
  # the roaming client it exists to serve. The data plane is still WireGuard peer-to-peer; when a
  # relay is used instead, `netbird status` says so.
  #
  # Access is scoped by the two iptables lines in `networking.firewall.extraCommands` above, not by
  # the module: `openInternalFirewall` only opens NetBird's own DNS forwarder (UDP 5353/22054) and
  # exposes no port. Interface name is pinned here so the firewall rules cannot outlive it.
  # Enrolment is a one-time command, not a secret in git: this host does not import the sops
  # module (its secrets are k8s-side), and the setup key is a one-shot token in any case -
  # `netbird up --setup-key <key>` writes the peer identity to the state directory and it
  # survives reboots. So the daemon starts with `login.enable = false` and lives on that identity:
  #
  #   nixos-rebuild switch --flake .#malunggay-ai     # this file
  #   netbird up --setup-key <KEY>                    # once, as root; then revoke the key
  #
  # Keeping the key out of the store is deliberate: it is the only credential that can enrol a
  # device into the mesh, and a one-shot key that already earned its keep does not need a home.
  services.netbird.clients.lab = {
    interface = "nb-lab";
    login.enable = false;
    # WireGuard listen port the daemon is configured with. `openFirewall` stays false: this host
    # keeps no port open to the internet (`allowedTCPPorts = [ ]`, everything source-scoped), and a
    # roaming client only has to *reach out*. Direct peer-to-peer still happens through NAT
    # hole punching; when it cannot, NetBird relays, and `netbird status` says which was used.
    port = 51820;
    openFirewall = false;
  };

  # ---- The Bitwarden Secrets Manager token ----------------------------------------------------
  #
  # Deliberately declared here rather than left as a hand copy (2026-12-12). Two facts made this a
  # change and not a note:
  #
  #  1. Both hosts hold the *same* machine account (`pi-agent`, project `homelab-kube`, Can read
  #     write over ~111 secrets), byte-identical. The owner chose to keep both (development happens
  #     here), so this host must be one of two declared holders — not an unmanaged copy nobody can
  #     account for. Revocation stays a single action in the Bitwarden UI either way.
  #  2. It was hand-`scp`'d before this. A credential that only exists because someone copied it is
  #     the same drift that left the router's heartbeat probe pointing at a renumbered address for
  #     18 days (docs/records/2026-12-12-… in homelab-context). The Nix store is world-readable, so
  #     it cannot be a string in a module: it comes from `secrets/homelab.yaml` through sops-nix, and
  #     `sops-install-secrets` writes it 0400 to the path the agents already read.
  #
  # The file is written into the user's home on purpose: `bws` reads `$BWS_ACCESS_TOKEN` or its own
  # profile, and every consumer here (four pi agent sessions) reads this exact path. A /run/secrets
  # path would be tidier and is the better design for services; it is the wrong shape for an
  # interactive credential, because it would have to be re-exported into each shell.
  #
  # Rotation: `bws` → machine account `pi-agent` → new access token, then
  # `sops set --value-file secrets/homelab.yaml '["bws_access_token"]' <file>` and deploy. The
  # workstation's copy is hand-managed (that host is not in this flake) and is audited by
  # `check-bws-token-leak` in homelab-context, which greps agent transcripts, repos and logs for the
  # value and reports file names only.
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  sops.defaultSopsFile = ../../secrets/homelab.yaml;
  sops.secrets."bws_access_token" = {
    path = "/home/labanos/.config/bws/access-token";
    owner = "labanos";
    group = "users";
    mode = "0400";
  };
  # R2 credential-backup env (R2_* + AGE_RECIPIENT) for modules/backup-openwebui.nix, the same
  # sops secret the Bakuran cluster uses (modules/base.nix). Rendered root-only.
  sops.secrets."homelab_backup_env" = {
    path = "/root/.config/homelab-backup.env";
    owner = "root";
    mode = "0600";
  };
  # sops-install-secrets writes the file but does not create its directory; the directory is
  # declared in the `systemd.tmpfiles.rules` block above, next to the k3s ones.

  # ---- Log retention & operator packages -------------------------------------------------------
  services.journald.settings.Journal = {
    SystemMaxUse = "2G";
    SystemMaxFileSize = "50M";
    MaxRetentionSec = "30day";
    Compress = true;
  };

  environment.systemPackages = with pkgs; [
    vim
    curl
    git
    htop
    btop
    jq
    kubectl
    pciutils
    lm_sensors
    nvtop
    nvidia-container-toolkit
    util-linux
    e2fsprogs
  ];

  # ---- /tmp build-temp sweeper --------------------------------------------------------------------
  # `nix develop` / `nix shell` give every invocation a private TMPDIR at /tmp/nix-shell.XXXXXX and
  # never remove it. On 2026-12-21 3,252 of them held 15 GiB of Go build caches and took / to 88%
  # (the same incident filled /mnt/dev/orchestra/sandbox-home on the other side). This hourly
  # timer sweeps stale nix-shell.* (older than 15 min), go-build* and guards-go-* dirs that NO live
  # process still references - its cwd, an open fd, or TMPDIR in its environment (a command run by
  # `nix develop -c ...` keeps its cwd in the project, not the temp dir, so TMPDIR is what names it).
  # Declared here so the host owns it and nobody has to remember to run a cleanup by hand.
  systemd.services."clean-tmp-build-temps" = {
    description = "sweep stale nix-shell/go-build temp dirs from /tmp";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
    path = [ pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gnused pkgs.procps ];
    script = ''
      set -eu
      live=$(mktemp)
      trap 'rm -f "$live"' EXIT
      # one pass over /proc: first path component under /tmp for cwd/fd/TMPDIR of every process
      {
        for p in /proc/[0-9]*; do
          readlink "$p/cwd" 2>/dev/null | sed -n 's|^/tmp/\([^/]*\).*|\1|p' || true
          tr '\0' '\n' < "$p/environ" 2>/dev/null | sed -n 's|^TMPDIR=/tmp/\([^/]*\).*|\1|p' || true
          ls -l "$p/fd" 2>/dev/null | sed -n 's|.* -> /tmp/\([^/]*\).*|\1|p' || true
        done | grep -E '^(nix-shell|go-build|guards-go)[.-][A-Za-z0-9]+$' | sort -u || true
      } > "$live"

      for d in /tmp/nix-shell.* /tmp/go-build* /tmp/guards-go-*; do
        [ -d "$d" ] || continue
        name=''${d#/tmp/}
        if grep -qxF "$name" "$live"; then continue; fi
        # be kind to a nix command that has just started and not yet put TMPDIR in its env
        if [ -n "$(find "$d" -maxdepth 0 -mmin +15 2>/dev/null)" ]; then
          rm -rf -- "$d"
        fi
      done
    '';
  };
  systemd.timers."clean-tmp-build-temps" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
  };

  # ---- Weekly nix store GC ----------------------------------------------------------------------
  # 2026-12-24: / (98G ext4) hit ENOSPC because the nix store had grown to ~50G with 19,789 dead
  # paths (~33.6 GiB of garbage) and nothing collected them automatically. A manual
  # `nix-collect-garbage` recovered it (34G used / 60G free). NixOS's built-in `nix.gc` timer is
  # the host-owned fix, mirroring `clean-tmp-build-temps` above: `--delete-older-than 30d` keeps
  # anything a recent build might still be touching and only removes paths unreferenced for a month.
  nix.gc = {
    automatic = true;
    dates = [ "weekly" ];
    options = "--delete-older-than 30d";
  };

  system.stateVersion = "25.11";
}
