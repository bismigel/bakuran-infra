{ lib, pkgs, ... }:
let
  vramsched = pkgs.stdenvNoCC.mkDerivation {
    pname = "vramsched";
    version = "0.4.0";
    src = pkgs.fetchurl {
      url = "https://github.com/bismigel/vramsched/releases/download/v0.4.0/vramsched_linux_amd64.tar.gz";
      hash = "sha256-3Klkf14ah0y8QSsT5pDIUOpO4b/IUU7En/ncccn0xKY=";
    };
    sourceRoot = ".";
    installPhase = ''
      install -Dm755 vramsched "$out/bin/vramsched"
    '';
  };
  launcher = pkgs.buildGoModule {
    pname = "saluyot-radiance";
    version = "4";
    src = lib.cleanSource ../..;
    subPackages = [ "cmd/saluyot-radiance" ];
    vendorHash = null;
    env.CGO_ENABLED = 0;
  };
  image = "docker.io/stilldeadcode/radiance:2.12.0@sha256:492916619739d14bfa5fb972c5e6a87f0d8e0637e65044f7b3daf2873d4460e8";
  podman = lib.getExe pkgs.podman;
  containerStore = "--root /mnt/models/radiance-bench/containers --runroot /run/saluyot-radiance-bench --storage-driver vfs --runtime ${lib.getExe pkgs.crun}";
  mkModel = name: opt: {
    inherit name;
    engine = "process";
    gpu = "1,2";
    command = [
      "${launcher}/bin/saluyot-radiance" "launch" opt "\${PORT}"
      podman "${./radiance-nano.yaml}" "/run/saluyot-vramsched"
    ];
    upstream_model = "mistral-5-nano";
    api_key_env = "RADIANCE_API_KEY";
    vram_mb = 23000;
    host_ram_mb = 36864;
    idle_ttl = "30m";
    startup_timeout = "10m";
    shutdown_timeout = "90s";
    health_path = "/health";
    default_params = {
      temperature = 1.0;
      top_p = 1.0;
      reasoning_effort = "high";
    };
  };
  config = (pkgs.formats.yaml { }).generate "saluyot-vramsched.yaml" {
    server = {
      listen_addr = "0.0.0.0:8000";
      auth = {
        api_keys_env = "VRAMSCHED_API_KEYS";
        admin_token_env = "VRAMSCHED_ADMIN_TOKEN";
      };
    };
    telemetry = {
      gpu = "amd";
      amd_gpu_sysfs_root = "/sys/class/drm";
      require_telemetry = true;
    };
    scheduler = {
      sweep_interval = "30s";
      eviction_release_timeout = "15s";
      safety_margin_mb = 256;
      ram_buffer_mb = 1024;
      cancel_orphan_wakes = true;
      mode_state_file = "/var/lib/saluyot-vramsched/modes.json";
    };
    # Exactly one pooled NemoChonk Heretic IQ3R shape can run at once on dual RX 7900 XTX.
    modes.xtx = {
      alias = "local-xtx";
      default = "2m";
      keep_warm = true;
      auto_wake = false;
      options = {
        "1m" = "nano-1m";
        "2m" = "nano-2m";
        "512k" = "nano-512k";
        "262k" = "nano-262k";
      };
    };
    models = [
      (mkModel "nano-1m" "1m")
      (mkModel "nano-2m" "2m")
      (mkModel "nano-512k" "512k")
      (mkModel "nano-262k" "262k")
    ];
  };
in
{
  virtualisation.podman.enable = true;
  networking.firewall.interfaces.eno1.allowedTCPPorts = [ 8000 ];
  environment.systemPackages = [ vramsched ];
  environment.etc."vramsched/saluyot.yaml".source = config;
  systemd.services.saluyot-vramsched = {
    description = "Saluyot LAN-authenticated AI inference scheduler";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    unitConfig = {
      RequiresMountsFor = "/mnt/models";
      ConditionPathExists = "/var/lib/saluyot-vramsched/credentials.env";
    };
    path = [ pkgs.podman pkgs.crun ];
    serviceConfig = {
      EnvironmentFile = "/var/lib/saluyot-vramsched/credentials.env";
      StateDirectory = "saluyot-vramsched";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "saluyot-vramsched";
      RuntimeDirectoryMode = "0755";
      ExecCondition = "${launcher}/bin/saluyot-radiance check";
      ExecStartPre = "${pkgs.bash}/bin/bash -ec '${podman} ${containerStore} image exists ${image} || ${podman} ${containerStore} pull ${image}'";
      ExecStart = "${vramsched}/bin/vramsched serve --config ${config}";
      LimitMEMLOCK = "infinity";
      TimeoutStartSec = "15min";
      TimeoutStopSec = "2min";
    };
  };
}
