{ config, pkgs, lib, sshPubKey, ... }:

# Remote development and headless Herdr workspace on malunggay-ai (.85).
#
# Design constraints (measured 2026-12-07):
#   - Node capacity: 8 CPU, 30.93 GiB RAM (`32435976Ki`), systemd-oomd active.
#   - Baseline system pods (12 pods): 435m CPU, 1.14 GiB memory requests.
#   - Peak single-GPU pods (mutually exclusive): `llm-qwen4` 14 GiB req / 2 CPU,
#     `bench/shortlist-train` 12 GiB req (24 GiB lim) / 5 CPU.
#   - With `--system-reserved=cpu=500m,memory=4Gi` and `--kube-reserved=cpu=500m,memory=1Gi`,
#     Allocatable becomes 7 000m CPU and ~25.93 GiB RAM — leaving room for every current lane
#     and training pod while protecting host + dev sessions.
#   - `/mnt/models` (839 G ext4, 601 G used, 196 G free) backs the `models` PVC and has no ext4
#     project quotas, so dev workspaces live inside a fixed-size 40 GiB ext4 loop image
#     (`/mnt/models/dev.img` -> `/mnt/dev`) that cannot crowd model weights.
{
  # Enable flakes for `nix develop` / checks on the remote dev host.
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # Unprivileged dev account (no wheel/sudo; `calamansi` remains the sudo admin account).
  # Linger keeps `systemd --user` and `herdr-server` running across SSH disconnects / lid closes.
  users.users.labanos = {
    isNormalUser = true;
    linger = true;
    openssh.authorizedKeys.keys = [
      sshPubKey
      # Same workstation key already authorized for root in default.nix; grants access strictly to
      # the unprivileged `labanos` dev slice (no wheel/sudo) so `herdr machine add` works directly.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILj/syjQTnLwTGNHC4IKec2QXJpzXOExBQKGJI6/p4Mz nix-station-opencode"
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

  environment.extraInit = ''
    if [ "''${USER:-}" = "labanos" ] && [ -d /mnt/dev/cache ]; then
      export XDG_CACHE_HOME=/mnt/dev/cache
      export GOPATH=/mnt/dev/go
      export GOMODCACHE=/mnt/dev/cache/gomod
      export UV_CACHE_DIR=/mnt/dev/cache/uv
    fi
  '';

  # ---- Cgroup-bounded headless Herdr server (enforced by active systemd-oomd) ------------------
  # Everything a pane runs is charged here: the `pi`/`claude`/`agy` process, their MCP servers, and
  # any build started in a pane. The original 3 GiB soft / 4 GiB hard ceiling was sized for the
  # `herdr server` process alone and assumed a build would be *contained* by the soft limit.
  #
  # Measured 2026-12-08, it is contained the wrong way. A `nix flake check --no-build` in a pane took
  # the slice to `memory.current` 3.47 GB against `memory.high` 3.00 GB; the slice holds almost no
  # page cache (`anon` 3.43 GB, `file` 24 kB) and this host has no swap, so reclaim had nothing to
  # evict (`pgscan` 3.31 M vs `pgsteal` 0.78 M) and pressure went to `full avg10=78.66` — every task
  # in the slice, including the server's event loop, stalled in direct reclaim. `herdr status` then
  # took 5.8 s over SSH (0.01 s locally), the client's endpoint health check timed out, and the
  # remote TUI reconnected every ~4 minutes. Raising `memory.high` above current use collapsed the
  # latency to 0.20 s and the pressure to `avg10=10`; that is the fix, not a theory.
  #
  # 6 GiB soft / 8 GiB hard is ~1.7x the observed worst case. The soft limit stays because a soft
  # limit is what keeps a runaway agent from OOM-killing k3s/GPU pods, but it must sit far enough
  # above normal use that ordinary work never trips it. These are still inside the node's headroom:
  # `system-reserved` 4 GiB + `kube-reserved` 1 GiB are separate budgets, and measured peak kubepods
  # usage is 16.6 GiB of 31.6 GiB. Heavy builds should still be kept out of the slice
  # (`systemd-run --slice=build.slice --scope nix flake check`), because a pane's children inherit it.
  # Deliberately no swap on this host: `vm.swappiness = 1` and the warm MoE expert cache are there
  # so inference keeps its pages, and kubelet's LimitedSwap would hand a Burstable GPU lane swap up
  # to its memory request — a stalling dev slice is a cheaper failure than a lane that pages.
  systemd.user.slices."dev-herdr" = {
    description = "Resource-bounded slice for headless Herdr and dev shells";
    sliceConfig = {
      CPUAccounting = true;
      MemoryAccounting = true;
      TasksAccounting = true;
      CPUWeight = 50;
      MemoryHigh = "6G";
      MemoryMax = "8G";
      TasksMax = 4096;
    };
  };

  systemd.user.services.herdr-server = {
    description = "Headless Herdr terminal workspace server";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "labanos";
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
      pi-coding-agent
      claude-code
      antigravity-cli
      gh
      rsync
    ];
    serviceConfig = {
      Slice = "dev-herdr.slice";
      ExecStart = "${pkgs.herdr}/bin/herdr server";
      Restart = "on-failure";
      RestartSec = 3;
    };
  };

  # ---- Headless Chromium for the `chrome-devtools` MCP (CDP on 127.0.0.1:9222) -------------------
  # `chrome-devtools-mcp` attaches to a browser through `--browserUrl`, so one instance serves every
  # harness on this host. Two deliberate choices:
  #
  #   * NOT in `dev-herdr.slice`. The browser is ~160 MB in its own cgroup, and keeping it out of the
  #     agent budget means a stalled build can never freeze the browser the way it froze herdr on
  #     2026-12-08, nor can a runaway page eat the 8 GiB the agents need.
  #   * `--user-data-dir` on the persistent loop mount, never `%t`. The hand-written unit this
  #     replaces used `/run/user/1001/chromium-cdp`, so every reboot silently dropped every cookie and
  #     forced a fresh login. `RequiresMountsFor` makes a missing loop image a refusal to start
  #     instead of a browser quietly writing its profile onto a full root filesystem.
  #
  # `--disable-dev-shm-usage` because the profile lives on an ext4 loop image, not a tmpfs sized for
  # a renderer's arenas; `--ozone-platform=headless` + swiftshader because the A4500 is reserved for
  # inference pods and a headless browser has no use for it. Playwright MCP does NOT share this
  # browser: it launches its own instance with its own profile, so the two can never fight over a tab.
  systemd.user.services.chromium-cdp = {
    description = "Headless Chromium with CDP on 127.0.0.1:9222 (chrome-devtools MCP)";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "labanos";
    after = [ "default.target" ];
    serviceConfig = {
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.chromium}/bin/chromium"
        "--headless=new"
        "--remote-debugging-address=127.0.0.1"
        "--remote-debugging-port=9222"
        "--user-data-dir=/mnt/dev/cache/chromium-cdp"
        "--no-first-run"
        "--no-default-browser-check"
        "--disable-gpu"
        "--disable-dev-shm-usage"
        "--noerrdialogs"
        "--ozone-platform=headless"
        "--ozone-override-screen-size=800,600"
        "--use-angle=swiftshader-webgl"
        "about:blank"
      ];
      RequiresMountsFor = [ "/mnt/dev" ];
      Restart = "always";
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
    pi-coding-agent
    claude-code
    antigravity-cli
    gh
    rsync
    # `orchestra-worker doctor` fails without it: workers run inside a bubblewrap sandbox.
    bubblewrap
  ];
}
