{ config, pkgs, lib, sshPubKey, ... }:
let
  # Pin only Pi; advancing nixpkgs-ai would also change the kernel, NVIDIA drivers, and k3s.
  # Hashes are from the Nixpkgs pi-coding-agent 1.12.0 package definition.
  piSrc_1_12_0 = pkgs.fetchFromGitHub {
    owner = "earendil-works";
    repo = "pi";
    tag = "v1.12.0";
    hash = "sha256-ivbJVyL22LtbPofPM7DuOa0G54Vq6iHL6gAtwnRBVfk=";
  };
  piNpmDeps_1_12_0 = pkgs.fetchNpmDeps {
    name = "pi-coding-agent-1.12.0-npm-deps";
    src = piSrc_1_12_0;
    hash = "sha256-JWqS+tRJQpaG5Jnb2+8ECpWKoDSmLWl4WOYA3ngzqqQ=";
    fetcherVersion = 1;
  };
  piCodingAgent_1_12_0 = pkgs.pi-coding-agent.overrideAttrs (old: {
    version = "1.12.0";
    src = piSrc_1_12_0;
    npmDepsHash = "sha256-JWqS+tRJQpaG5Jnb2+8ECpWKoDSmLWl4WOYA3ngzqqQ=";
    npmDeps = piNpmDeps_1_12_0;
    modelData = pkgs.fetchurl {
      url = "https://registry.npmjs.org/@earendil-works/pi-ai/-/pi-ai-1.12.0.tgz";
      hash = "sha256-3qgR1nWpa3LXD3V+3Vzp/dV8MUt/qiAqxXDSZFMonAM=";
    };
  });
in

# Remote development and headless Herdr workspace on malunggay-ai (.85).
#
# Design constraints (measured 2026-12-07):
#   - Node capacity: 8 CPU, 30.93 GiB RAM (`32435976Ki`), systemd-oomd active.
#   - Baseline system pods (12 pods): 435m CPU, 1.14 GiB memory requests.
#   - Peak single-GPU pods (mutually exclusive): `llm-qwen4` 14 GiB req / 2 CPU,
#     `bench/shortlist-train` 12 GiB req (24 GiB lim) / 5 CPU.
#   - With `--system-reserved=cpu=500m,memory=12Gi` and `--kube-reserved=cpu=500m,memory=1Gi`,
#     Allocatable becomes 7 000m CPU and 18 804 488Ki (~17.93 GiB) RAM. The 12 GiB system
#     reservation equals the `dev-herdr` slice's hard cap below, so it is a guarantee the kubelet can
#     keep rather than a hope. It still covers baseline 1.14 GiB + a 14 GiB lane; a 24 GiB-limit
#     training job no longer coexists with a full dev slice (those two were already exclusive).
#   - `/mnt/models` (839 G ext4, 601 G used, 196 G free) backs the `models` PVC and has no ext4
#     project quotas, so dev workspaces live inside a fixed-size 40 GiB ext4 loop image
#     (`/mnt/models/dev.img` -> `/mnt/dev`) that cannot crowd model weights.
{
  # Enable flakes for `nix develop` / checks on the remote dev host.
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # ---- pi over Telegram: the durable chat we keep after hermes goes -------------------------------
  # Deliberately NOT `wantedBy default.target`: Telegram allows one getUpdates poller per bot token, and
  # hermes holds it until it is deleted. Enabling this first means both processes fight over updates and
  # each gets 409s ("terminated by other getUpdates request"), which reads as a broken bot. Install now,
  # `systemctl --user enable --now pi-telegram` in the same breath as removing hermes.
  #
  # The binary comes from the homelab-context flake (`nix profile install
  # path:~/projects/homelab-context#pi-telegram`), the same way the agent's other tools arrive. The token
  # is a 0600 file the program reads itself, so it never appears in a unit's Environment= or in `ps`.
  systemd.user.services.pi-telegram = {
    description = "pi over Telegram: a durable pi session in a fixed workdir";
    # Declared rather than enabled by hand. Enabling it with `systemctl --user enable` back when it was
    # installed wrote ~/.config/systemd/user/pi-telegram.service pointing at THAT build's store path, and
    # a user-level file shadows /etc: every later deploy of this unit was ignored while the machine kept
    # running the first version. Measured: FragmentPath was the home-directory symlink, not /etc.
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "labanos";
    serviceConfig = {
      # The model and the PATH are set here rather than inherited, because a systemd user unit gets
      # neither: `pi`'s own default was `deepseek-flash` (a metered cloud alias, via the estate gateway)
      # and the unit's PATH is coreutils and systemd only - so the bot could answer but every shell tool
      # it tried (kubectl, gh, orchestra-worker, nix) was "command not found".
      # local/auto on purpose: the estate's semantic router, which picks the lane per prompt (the same
      # alias kagent uses - measured 200 in 0.66 s from kagent's namespace). Naming one backend here
      # would pin the bot to it and quietly stop following the router when the lanes change.
      # Literal paths, not %h: a specifier there is not expanded, and the unit then ran with the literal
      # string as PATH. /run/current-system/sw/bin is how the agent tools resolve here.
      Environment = "PATH=/home/labanos/.local/bin:/home/labanos/.nix-profile/bin:/run/wrappers/bin:/run/current-system/sw/bin";
      ExecStart = "%h/.nix-profile/bin/pi-telegram -allow 607008268 -workdir %h/pi-telegram-work -pi /run/current-system/sw/bin/pi -token-file %h/.config/pi-telegram/token -model local/auto";
      Restart = "always";
      RestartSec = 10;
      # A long prompt is a long run: do not SIGKILL the agent mid-answer.
      TimeoutStopSec = "30s";
      KillSignal = "SIGTERM";
    };
  };

  # ---- NetBird mesh client CLI ---------------------------------------------------------------
  # `services.netbird.clients.lab` (default.nix) brings the daemon, not the CLI, and the daemon
  # socket lives at /run/netbird-lab/sock rather than NetBird's default /var/run/netbird/sock.
  # Both are pinned here so `netbird status` / `netbird up` work without a store path on the line.
  # NetBird itself restricts the socket to its own user group, so only root can drive it from here -
  # which is what enrolment needs anyway, and root is reachable with `ssh root@127.0.0.1`.
  # Socket path the module's daemon actually uses; without it `netbird status` looks in NetBird's
  # default /var/run/netbird/sock and reports a daemon that is in fact running.
  environment.variables.NB_DAEMON_ADDR = "unix:///run/netbird-lab/sock";

  # ---- Builds yield to the human -----------------------------------------------------------------
  # Measured 2026-12-08 after one day of uptime: ~1011 s of *full* memory-reclaim stall, and every
  # nix build running at SCHED_OTHER on all eight cores (`max-jobs = 8`, `cores = 0`, so a flake
  # build can put 64 threads on 8 cores). That combination is what makes an interactive session
  # stutter while something compiles; it is a scheduling problem, not a shortage of cores.
  # SCHED_IDLE means builds use only the CPU nothing else wants, and the idle I/O class keeps them
  # from queueing ahead of a shell on the nvme. Builds still finish at full speed on an idle box.
  nix.daemonCPUSchedPolicy = "idle";
  nix.daemonIOSchedClass = "idle";
  nix.daemonIOSchedPriority = 7;

  # Unprivileged dev account (no wheel/sudo; `calamansi` remains the sudo admin account).
  # Linger keeps `systemd --user` and `herdr-server` running across SSH disconnects / lid closes.
  users.users.labanos = {
    isNormalUser = true;
    linger = true;
    # The Herdr iOS app's own key. It was added by hand to ~/.ssh/authorized_keys, which this
    # attribute owns, so a deploy could take the phone's access away without saying so. Declared here
    # (a public key; the private half never leaves the phone) so it survives every rebuild.
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID8rb/amRtnEQpFTDs6krP4QNdV2X897FXMgChNY0T60 herdr-mobile"
      sshPubKey
      # Same workstation key already authorized for root in default.nix; grants access strictly to
      # the unprivileged `labanos` dev slice (no wheel/sudo) so `herdr machine add` works directly.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILj/syjQTnLwTGNHC4IKec2QXJpzXOExBQKGJI6/p4Mz nix-station-opencode"
      # Gaming PC (Kalachuchi-PC, .86) dev key so `herdr` on `halaman` can attach to malunggay-ai.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPfWxvkd3Yfc8fi4AyLPZ/np1XgpoknCEE+JgbXp8syJ halaman@Kalachuchi-PC"
    ];
  };

  # ---- Bounded 40 GiB dev filesystem on /mnt/models --------------------------------------------
  # Fixed-size ext4 loop image enforces a hard 40 GiB cap so runaway repos or build caches can
  # never exhaust the 196 G free on `/mnt/models`. Replaceable later with a dedicated SATA/NVMe
  # disk in one of the P520c's spare bays without changing `/mnt/dev` paths.
  systemd.services.malunggay-dev-image = {
    description = "Initialize fixed-size 40 GiB ext4 image for malunggay-ai dev workspace";
    after = [ "mnt-models.mount" ];
    requires = [ "mnt-models.mount" ];
    before = [ "mnt-dev.mount" ];
    unitConfig.ConditionPathExists = "!/mnt/models/dev.img";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.coreutils}/bin/truncate -s 40G /mnt/models/dev.img
      ${pkgs.e2fsprogs}/bin/mkfs.ext4 -F -L malunggay-dev /mnt/models/dev.img
    '';
  };

  fileSystems."/mnt/dev" = {
    device = "/mnt/models/dev.img";
    fsType = "ext4";
    options = [
      "loop"
      "noatime"
      "nofail"
      "x-systemd.requires=malunggay-dev-image.service"
      "x-systemd.after=malunggay-dev-image.service"
      "x-systemd.requires-mounts-for=/mnt/models"
    ];
  };

  # Keep `/home/labanos` on `/` for tiny dotfiles/SSH state so login never depends on `nofail`
  # `/mnt/dev`, and initialize dev directories strictly after `/mnt/dev` is mounted (never on `/`).
  systemd.services.malunggay-dev-dirs = {
    description = "Ensure labanos dev directories exist inside /mnt/dev";
    after = [ "mnt-dev.mount" ];
    requires = [ "mnt-dev.mount" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathIsMountPoint = "/mnt/dev";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.coreutils}/bin/install -d -m 0750 -o labanos -g users \
        /mnt/dev/projects \
        /mnt/dev/cache \
        /mnt/dev/cache/gomod \
        /mnt/dev/cache/uv \
        /mnt/dev/go
    '';
  };

  # `~/.local/bin` carries the agent helpers the MCP servers call by bare name
  # (`forgejo-mcp-token`, `orchestra-worker`, `lane`, `forgejo-merge`). NixOS does not put it on
  # PATH, and an MCP launcher inherits the PATH of the harness that spawned it, so a missing entry
  # looks like "the MCP server failed to start" rather than like a PATH problem (2026-12-08: the
  # gitea and artifact-server MCP servers silently disappeared for exactly this reason).
  environment.extraInit = ''
    if [ "''${USER:-}" = "labanos" ]; then
      export PATH="$HOME/.local/bin:''${PATH:-/run/current-system/sw/bin}"
    fi
    if [ "''${USER:-}" = "labanos" ] && [ -d /mnt/dev/cache ]; then
      export XDG_CACHE_HOME=/mnt/dev/cache
      export GOPATH=/mnt/dev/go
      export GOMODCACHE=/mnt/dev/cache/gomod
      export UV_CACHE_DIR=/mnt/dev/cache/uv
    fi
  '';

  # ---- Cgroup-bounded headless Herdr server (enforced by active systemd-oomd) ------------------
  # Kept generous for a developer's main box (three harnesses, browsers, builds) while still
  # remaining inside the kubelet's reservation - see the note on the pairing below.
  #
  # 10G soft / 12G hard. The soft limit is where the cgroup starts reclaiming its own pages, so it
  # sits well above what a full session uses (~2 GiB) and only bites a genuine build. The hard cap is
  # mirrored by kubelet's `--system-reserved` in default.nix: kubelet promises pods that 12 GiB
  # exists for non-pod work, and this slice is the only non-pod consumer big enough to break that
  # promise. Change one, change the other.
  #
  # CPUWeight 500 makes interactive work in this slice win against k3s pods when they contend. It
  # matters less than it looks: the real contention fix is `nix.daemonCPUSchedPolicy = "idle"` below,
  # which puts builds at SCHED_IDLE so a compile never makes the terminal stutter.
  #
  # A full-size build (chromium, llama.cpp) does not fit in 12 GiB and belongs outside the slice.
  # `CPUAccounting` was dropped: systemd 262 reports it as removed and ignored for slices, so it was
  # dead configuration that looked like it did something (user journal, 2026-12-08).
  systemd.user.slices."dev-herdr" = {
    description = "Resource-bounded slice for headless Herdr and dev shells";
    sliceConfig = {
      MemoryAccounting = true;
      TasksAccounting = true;
      CPUWeight = 500;
      MemoryHigh = "10G";
      MemoryMax = "12G";
      TasksMax = 8192;
    };
  };

  systemd.user.services.herdr-server = {
    description = "Headless Herdr terminal workspace server";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "labanos";
    # /mnt/dev is a loop image under /mnt/models mounted by the system manager.
    # The lingering user manager starts herdr-server before that mount exists at
    # boot, so every saved pane failed to restore ("Saved directory is
    # unavailable"). RequiresMountsFor orders against the mount unit when visible;
    # the ExecStartPre loop keeps waiting if the user manager started first.
    path = with pkgs; [
      bashInteractive
      coreutils
      git
      go
      ripgrep
      fd
      jq
      tmux
      kubectl
      opentofu
      nodejs_22
      python3
      herdr
      nix
      openssh
      # Harness binaries the panes launch (`pi`, `claude`, `agy`) plus the tools agents expect.
      piCodingAgent_1_12_0
      claude-code
      antigravity-cli
      gh
      rsync
    ];
    serviceConfig = {
      Slice = "dev-herdr.slice";
      RequiresMountsFor = [ "/mnt/dev" ];
      ExecStartPre = pkgs.writeShellScript "wait-mnt-dev" ''
        for _ in $(seq 1 120); do
          grep -q ' /mnt/dev ' /proc/self/mountinfo && exit 0
          sleep 1
        done
        echo "timed out waiting for /mnt/dev to mount" >&2
        exit 1
      '';
      ExecStart = "${pkgs.herdr}/bin/herdr server";
      Restart = "on-failure";
      RestartSec = 3;
    };
  };

  # Forgejo reachable at the same URL every agent config already uses (`http://127.0.0.1:18085`).
  # The workstation runs this port-forward by hand; on the always-on dev host it has to survive a
  # reboot, and `kubectl port-forward` exits when its stream drops, so `Restart=always` is required.
  systemd.user.services.forgejo-portforward = {
    description = "Port-forward Forgejo so the git remotes resolve on the dev host";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "labanos";
    after = [ "herdr-server.service" ];
    serviceConfig = {
      Slice = "dev-herdr.slice";
      ExecStart = "${pkgs.kubectl}/bin/kubectl --kubeconfig /home/labanos/.kube/config -n forgejo port-forward svc/forgejo 18085:3000";
      Restart = "always";
      RestartSec = 5;
    };
  };

  environment.systemPackages = with pkgs; [
    herdr
    go
    ripgrep
    fd
    tmux
    opentofu
    nodejs_22
    python3
    # Agent toolchain so `pi`, `claude` and `agy` run on `.85` instead of the memory-constrained
    # workstation (plan: docs/plans/2026-12-07-remote-herdr-dev-on-malunggay.md). Kept declarative so
    # the three harnesses upgrade with the host, not with an ad-hoc `nix profile install`.
    piCodingAgent_1_12_0
    claude-code
    antigravity-cli
    gh
    rsync
    # `orchestra-worker doctor` fails without it: workers run inside a bubblewrap sandbox.
    bubblewrap
    # The NetBird CLI. `services.netbird.clients.lab` (default.nix) ships the daemon only, and
    # NetBird restricts its socket to its own group, so enrolment runs as root - reachable here
    # with `ssh root@127.0.0.1`, since this account has no sudo.
    netbird
    # herdr-core (`hc`): the agent the Herdr app starts on this host. Declared because the app's own
    # installer writes it to ~/.local/bin unpinned - and because that installer skips its copy when
    # `herdr-core` is already on PATH, declaring it is what stops the drift instead of fighting it.
    (pkgs.callPackage ./herdr-core.nix { })
    # The agent/MCP plumbing: `bws` reads Bitwarden Secrets Manager (unfree, allowed on this host),
    # `uv`/`uvx` run the python MCP servers (`gitea-mcp`), `chromium` backs chrome-devtools MCP.
    # Declared, not `nix profile install`ed, so they survive an activation and upgrade with the host.
    bws
    uv
    chromium
  ];

  # Headless Chromium with CDP so the `chrome-devtools` MCP server has a browser to attach to
  # (`--browserUrl http://127.0.0.1:9222` in ~/.agent/mcp/servers.json). A user unit: the browser
  # must run as `labanos`, and that account already lingers.
  systemd.user.services.chromium-cdp = {
    description = "Headless Chromium with CDP on 127.0.0.1:9222 (chrome-devtools MCP)";
    wantedBy = [ "default.target" ];
    serviceConfig = {
      ExecStart = pkgs.lib.concatStringsSep " " [
        "${pkgs.chromium}/bin/chromium"
        "--headless=new"
        "--remote-debugging-address=127.0.0.1"
        "--remote-debugging-port=9222"
        "--user-data-dir=%t/chromium-cdp"
        "--no-first-run"
        "--no-default-browser-check"
        "--disable-gpu"
        "--disable-dev-shm-usage"
        "about:blank"
      ];
      Restart = "always";
      RestartSec = 3;
    };
  };
}
