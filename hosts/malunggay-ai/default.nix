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
  ];

  nixpkgs.config.allowUnfree = true;

  networking.hostName = "malunggay-ai";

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
  boot.kernelModules = [
    "kvm-intel"
    # WireGuard's userspace side needs the tun device (`/dev/net/tun`) for tailscaled.
    "tun"
  ];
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
    # Keep Strata's warm MoE experts in the 32 GB RAM instead of paging them out.
    "vm.swappiness" = 1;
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

  # ---- Tailscale: operator access off-LAN without a WAN port -----------------------------------
  # Remote shells (herdr TUI, `pi`, `kubectl`) had no path from outside the house: every listener on
  # this host is source-scoped to `192.168.10.0/24` and `192.168.20.50`, and there is no cloudflared
  # here by design — the tunnel publishes HTTP on `.81`/`.82` and cannot hand a phone an SSH session.
  # network.md rule 12 forbids opening a WAN port to make remote administration convenient, so the
  # mesh is the policy-compatible answer: tailscaled dials out over WireGuard and accepts nothing
  # inbound.
  #
  # `useRoutingFeatures = "none"` is deliberate: this node is neither a subnet router nor an exit
  # node, so joining the tailnet does not expose `192.168.10.0/24` to a roaming device and traffic
  # cannot be routed *through* here.
  #
  # This is a deliberate second path onto the host. The physical Wi-Fi card stays blacklisted
  # (network.md 7.13), but `tailscale0` is a virtual NIC, so an authenticated device on any network
  # can now reach tcp/22 — which is the point of the feature, and why the firewall rule added in
  # `extraCommands` below is exactly one port wide. Worth an ADR rather than a surprise.
  #
  # One-time login, run as root (labanos has no sudo here); state lives in /var/lib/tailscale, so a
  # reboot does not need it again and no auth key has to be committed:
  #   ssh root@192.168.10.85 tailscale up
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "none";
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

  systemd.tmpfiles.rules = [
    "d /mnt/models 0755 root root -"
    "d /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d 0755 root root -"
    "r /var/lib/rancher/k3s/agent/etc/containerd/config.toml.tmpl - - - -"
    "r /var/lib/rancher/k3s/agent/etc/containerd/config.toml.d/99-nvidia.toml - - - -"
    "L+ /var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/99-nvidia.toml - - - - /etc/rancher/k3s/containerd-99-nvidia.toml"
  ];

  services.k3s = {
    enable = true;
    role = "server";
    clusterInit = false;
    extraFlags = toString [
      "--node-ip=192.168.10.85"
      "--advertise-address=192.168.10.85"
      "--disable=traefik"
      "--disable=local-storage"
      "--secrets-encryption"
      "--write-kubeconfig-mode=0600"
      "--tls-san=llm.lan"
      "--tls-san=malunggay-ai.internal"
      "--tls-san=192.168.10.85"
      "--kubelet-arg=container-log-max-size=10Mi"
      "--kubelet-arg=container-log-max-files=5"
      # Reserve host + `dev-herdr.slice` (4 GiB hard cap) + k3s overhead so Allocatable drops cleanly
      # from 8000m / 30.93 GiB to 7000m / ~25.93 GiB (still fits baseline 435m/1.14 GiB + peak
      # single-GPU pods: llm-qwen4 2000m/14 GiB req, shortlist-train 5000m/12 GiB req & 24 GiB lim).
      # Changing these restarts k3s.service — deploy only with lanes idle and no training active.
      "--kubelet-arg=system-reserved=cpu=500m,memory=4Gi"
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
  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "0.0.0.0";
    port = 9100;
    enabledCollectors = [ "systemd" "nvme" ];
  };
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

      # k3s API (:6443): Bakuran ArgoCD (.82), admin laptop Wi-Fi (.20.50), wired admin (.150, .245).
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.82 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.50 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.150 --dport 6443 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.245 --dport 6443 -j nixos-fw-accept

      # Metrics (:9100 node-exporter, :9400 dcgm-exporter, :9401 vllm read-only /metrics proxy):
      # Bakuran cluster nodes only (.80-.82).
      iptables -I nixos-fw 1 -p tcp -m iprange --src-range 192.168.10.80-192.168.10.82 -m multiport --dports 9100,9400,9401 -j nixos-fw-accept

      # SSH (:22, key-only): LAN admin + admin laptop Wi-Fi (.20.50).
      iptables -I nixos-fw 1 -p tcp -s 192.168.10.0/24 --dport 22 -j nixos-fw-accept
      iptables -I nixos-fw 1 -p tcp -s 192.168.20.50 --dport 22 -j nixos-fw-accept

      # Tailscale (:22 only). The mesh arrives on `tailscale0` from wherever an authenticated
      # device happens to be, so it is scoped to exactly the port an operator needs: no trusted
      # interface, no 6443, no 9100/9400/9401, no 443. Tailnet ACLs still decide which of your
      # devices may reach this node at all, and sshd stays key-only with `AllowUsers` unchanged.
      # This adds an *accept* only; with tailscaled down the LAN rules above are untouched.
      iptables -I nixos-fw 1 -i tailscale0 -p tcp --dport 22 -j nixos-fw-accept
    '';
    extraStopCommands = ''
      iptables -D nixos-fw -p tcp -s 192.168.10.0/24 --dport 443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.0/24 --dport 443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.82 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.50 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.150 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.245 --dport 6443 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -m iprange --src-range 192.168.10.80-192.168.10.82 -m multiport --dports 9100,9400,9401 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.10.0/24 --dport 22 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -p tcp -s 192.168.20.50 --dport 22 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -i tailscale0 -p tcp --dport 22 -j nixos-fw-accept 2>/dev/null || true
    '';
  };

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

  system.stateVersion = "25.11";
}
