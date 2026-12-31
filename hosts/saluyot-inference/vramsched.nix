{ lib, pkgs, ... }:
let
  vramsched = pkgs.stdenvNoCC.mkDerivation {
    pname = "vramsched";
    version = "0.3.0";
    src = pkgs.fetchurl {
      url = "https://github.com/bismigel/vramsched/releases/download/v0.3.0/vramsched_linux_amd64.tar.gz";
      hash = "sha256-stj2FsJ0a7gWluc9/FtsKyEsVd+hR0X3V0nqEMs90Io=";
    };
    sourceRoot = ".";
    installPhase = ''
      install -Dm755 vramsched "$out/bin/vramsched"
    '';
  };
  launcher = pkgs.buildGoModule {
    pname = "saluyot-radiance";
    version = "1";
    src = lib.cleanSource ../..;
    subPackages = [ "cmd/saluyot-radiance" ];
    vendorHash = null;
    env.CGO_ENABLED = 0;
  };
  image = "docker.io/stilldeadcode/radiance@sha256:fe3b8c875dc2160bd49f7256544aeed34cb83f879174832b9054fe6a5624edc8";
  podman = lib.getExe pkgs.podman;
  containerStore = "--root /mnt/models/.saluyot-oci --storage-driver vfs";
  mkModel = name: lane: gpu: vram: {
    inherit name gpu;
    engine = "process";
    command = [
      "${launcher}/bin/saluyot-radiance" "launch" lane "\${PORT}"
      podman "${./radiance-nano.yaml}" "/run/saluyot-vramsched"
    ];
    upstream_model = "mistral-5-nano";
    api_key_env = "RADIANCE_API_KEY";
    vram_mb = vram;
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
    telemetry = { gpu = "amd"; require_telemetry = true; };
    scheduler = {
      safety_margin_mb = 64;
      ram_buffer_mb = 4096;
      mode_state_file = "/var/lib/saluyot-vramsched/mode.json";
    };
    # Exactly one choice can run at once. Inactive choices fail rather than auto-evicting a stream.
    modes.xtx = {
      alias = "local-xtx";
      default = "dual";
      keep_warm = false;
      auto_wake = false;
      options = { reference = "xtx-reference"; nitro = "xtx-nitro"; dual = "xtx-dual"; };
    };
    models = [
      (mkModel "xtx-reference" "reference" "1" 23000)
      (mkModel "xtx-nitro" "nitro" "2" 23000)
      (mkModel "xtx-dual" "dual" "1,2" 46000)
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
      ExecStartPre = "${podman} ${containerStore} pull ${image}";
      ExecStart = "${vramsched}/bin/vramsched serve --config ${config}";
      LimitMEMLOCK = "infinity";
      TimeoutStartSec = "15min";
      TimeoutStopSec = "2min";
    };
  };
}
