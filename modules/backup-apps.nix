{ config, pkgs, ... }:

let
  # Back up stateful app data (config PVCs) to R2, age-encrypted, using the same
  # env file / recipient as the credentials backup. Runs on the control plane so
  # it can exec into pods on every node.
  script = pkgs.writeShellScript "homelab-backup-apps" ''
    set -euo pipefail
    env_file=/root/.config/homelab-backup.env
    [ -f "$env_file" ] || { echo "missing $env_file"; exit 1; }
    set -a; . "$env_file"; set +a
    export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare \
      RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
      RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
      RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT"
    K="k3s kubectl"
    w=$(mktemp -d); sealed=$(mktemp -d); trap 'rm -rf "$w" "$sealed"' EXIT
    failed=0
    # <ns> <deploy> <path> <name> [exclude...]
    #
    # Two things this does that the previous version did not, both learned on 2026-12-08 when forgejo failed at
    # minute 8 and the only evidence was `2>/dev/null`:
    #   - the exec's stderr is kept and its last line printed, so a failure names its cause instead of leaving a
    #     bare SKIP that reads like a race;
    #   - the archive is validated on the HOST (`tar tzf`, GNU tar from the service PATH) before it counts as ok.
    #     The tar inside the pod is BusyBox 1.37, which rejects GNU's `--warning=no-file-changed`, so tolerating a
    #     non-zero exit inside the container is not an option - validating the product here is.
    # How long one `kubectl exec` dump may take. This is a NO-PROGRESS ceiling, not a throughput budget.
#
# Measured 2026-12-15 while proving the appdata backup: the exec proxy moves ~1.2 MiB/s, grafana's 221 MiB took ~3 min,
# and forgejo's /data minus the package registry is ~3 GiB - roughly 45 minutes on its own. A first attempt at 900 s
# would have killed a HEALTHY transfer and turned a working backup into a nightly failure, which is worse than the
# hang it was meant to catch. 7200 s keeps the "something is stuck" guard (nothing legitimately pauses for two hours)
# without becoming a size limit that the biggest target fails by construction.
#
# The real lever if this ever needs to be faster is the target list (what forgejo must keep), not this number.
DUMP_TIMEOUT=''${DUMP_TIMEOUT:-7200}

dump() {
      local ns=$1 dep=$2 path=$3 name=$4; shift 4
      local excl="" e
      for e in "$@"; do excl="$excl --exclude=$e"; done
      # **The archive is the product, not the exit status.** A live app writes files while tar reads them, and BusyBox
      # tar (inside every one of these pods) reports that as `exit 1` with no GNU `--warning` flag to silence it. On
      # 2026-12-08 kavita "failed" this way, and a manual re-run of the exact command succeeded - the dump was fine and
      # the status was the transient thing. So: run it, tolerate the status, and then validate the archive on the host.
      # A warning that left a usable archive is reported as `ok (warned: …)` so it stays visible without failing the run.
      # A dump can also die mid-stream: on 2026-12-08 immich-library failed with
      #   `error reading from error stream: read tcp 127.0.0.1:…->127.0.0.1:6443: i/o timeout`
      # i.e. the exec proxy to the local API server dropped a 1.5 GB transfer. That is transient and it is not the
      # app's fault, so try twice before calling it a failure - the same two-attempt rule `dump_live` already uses for
      # hermes. The second attempt starts from zero; a 1.5 GB stream is cheap next to a night with no archive.
      local attempt=1
      while [ "$attempt" -le 2 ]; do
        # `timeout` on the exec, not just on the retry loop. Measured 2026-12-15: one `kubectl exec` sat in
        # futex_wait for 14 minutes with no output, so the whole run blocked BEFORE the upload - the same
        # symptom as a broken dump (BackupArchiveStale), with a different cause. A bounded attempt fails, the
        # archive validation fails with it, and attempt 2 starts clean.
        timeout "''${DUMP_TIMEOUT:-7200}" $K -n "$ns" exec "deploy/$dep" -- sh -c "cd '$path' && tar czf - $excl ." > "$w/$name.tgz" 2>"$w/$name.err" || true
        tar tzf "$w/$name.tgz" >/dev/null 2>&1 && break
        echo "  $name attempt $attempt failed: $(tail -1 "$w/$name.err" 2>/dev/null | cut -c1-160)"
        rm -f "$w/$name.tgz"
        [ "$attempt" -eq 2 ] && break
        attempt=$((attempt + 1)); sleep 5
      done
      if tar tzf "$w/$name.tgz" >/dev/null 2>&1; then
        local warn=""
        [ -s "$w/$name.err" ] && warn=" (tar warned: $(tail -1 "$w/$name.err" | cut -c1-120))"
        echo "  $name ok ($(du -h "$w/$name.tgz" | cut -f1))$warn"
        return 0
      fi
      echo "  $name INVALID (archive does not list): $(tail -1 "$w/$name.err" 2>/dev/null | cut -c1-200)"
      rm -f "$w/$name.tgz"; failed=$((failed + 1)); return 1
    }
      dump_live() { # <ns> <deploy> <path> <name>
        # Hermes writes sockets and cache while tar reads. Excluding those keeps
        # the archive stable. A tar warning can return non-zero even when the
        # stream is usable, so validate the archive before deciding it failed.
        for attempt in 1 2; do
          timeout "''${DUMP_TIMEOUT:-7200}" $K -n "$1" exec "deploy/$2" -- sh -c "cd '$3' && tar czf - --warning=no-file-changed --exclude='./cache' --exclude='*.sock' ." > "$w/$4.tgz" 2>"$w/$4.err" || true
          if tar tzf "$w/$4.tgz" >/dev/null 2>&1; then
            echo "  $4 ok (live, $(du -h "$w/$4.tgz" | cut -f1))"
            return 0
          fi
          echo "  $4 INVALID (attempt $attempt)"
          tail -2 "$w/$4.err" | sed 's/^/    /'
          rm -f "$w/$4.tgz"
          sleep 2
        done
        failed=$((failed + 1))
      }
    dump media     sonarr      /config        sonarr
    dump media     radarr      /config        radarr
    dump media     prowlarr    /config        prowlarr
    dump media     bazarr      /config        bazarr
    dump downloads qbittorrent /config        qbittorrent
    dump downloads sabnzbd     /config        sabnzbd
    dump default   jellyfin    /config        jellyfin
    dump monitoring grafana    /var/lib/grafana grafana
    # Forgejo is no longer a mirror of GitHub - since ADR 0015 it is the origin. What is irreplaceable is
    # /data/git plus the CNPG dump of forgejo-pg; the rest of /data was 8.2 GB on 2026-12-08, measured:
    #   gitea/packages 5.1G (62%)  gitea/tmp, queues, indexers, log  ~47M  dumps 221M (a backup of a backup)
    # A nightly 8.2 GB stream is slow by construction and is what failed at minute 8, so the transient set and
    # the package registry are excluded here; the registry has its own weekly job below rather than being
    # silently dropped.
    dump forgejo   forgejo     /data           forgejo \
         ./gitea/tmp ./gitea/queues ./gitea/indexers ./gitea/log ./dumps ./gitea/packages
    # Prometheus was removed on 2026-11-21 (#172: one metrics stack — VictoriaMetrics stores,
    # vmalert evaluates). This line stayed behind, so `kubectl exec deploy/prometheus` failed
    # every night, the SKIP counted as a failure, and the guard below therefore never uploaded
    # the appdata archive at all: R2's newest appdata object was 2026-11-21 while the job had been
    # red since. It is removed rather than repointed at VictoriaMetrics: the TSDB is retention-
    # limited and reconstructible, and a 20 GiB nightly archive is a storage decision, not a fix.
    # hermes was removed from the estate (2026-12-14) and this line stayed behind - the SAME failure as the
    # Prometheus line above: `kubectl exec deploy/hermes` returns NotFound, the dump counts as a failure, the
    # guard below refuses to upload, and the appdata archive stops moving while every other dataset looks fine.
    # Measured consequence: R2's newest appdata object was 133 h old (limit 36 h) and BackupArchiveStale was
    # critical, while `homelab-backup.service` kept reporting success on its own datasets.
    #
    # Twice now is a pattern, not a slip: a workload that leaves the cluster must leave this list in the same
    # change. The guard that would have caught it - each dump target's Deployment checked to exist - is worth
    # adding; until it exists, the alert above is the backstop and it took 5.5 days to speak.
    # dump_live duwende hermes   /opt/data      hermes
    # Immich — the DB must be dumped (never file-copied) and the photo library
    # lives on the server pod's upload volume.
    #
    # The cluster is `immich-postgres` (renamed from `immich-pg` on 2026-11-25, because the old
    # object's status was wedged at Initialized=True against a data directory that never got past
    # initdb, and CNPG would neither bootstrap nor start Postgres in it - a fresh object on a fresh
    # volume bootstraps fine, and the object name decides the volume name).
    #
    # The database is a CloudNativePG cluster since story 8.2, so this asks for
    # whichever pod currently holds the primary rather than a fixed name. It used
    # to exec into `immich-postgres-0`, which no longer exists: from 2026-11-05
    # that line reported SKIP every night and the estate's most irreplaceable
    # database had no backup at all — the job failed loudly, which is the only
    # reason it was found.
    #
    # `pg_dump` over the local socket as the `postgres` superuser needs no
    # password and is unaffected by a promotion (the label follows the role).
    if $K -n immich get pod -l cnpg.io/cluster=immich-postgres,role=primary \
         -o jsonpath='{.items[0].metadata.name}' > "$w/pgpod" 2>/dev/null \
       && [ -s "$w/pgpod" ] \
       && $K -n immich exec "$(cat "$w/pgpod")" -c postgres -- \
            pg_dump -U postgres -d immich 2>/dev/null | gzip > "$w/immich-db.sql.gz"; then
      echo "  immich-db ok ($(du -h "$w/immich-db.sql.gz" | cut -f1))"
      # The dump also goes to R2 as its own small, separately-sealed object, so a rest
      # rehearsal does not have to fetch the 6.8 GB archive first. It is written
      # outside `$w` on purpose: the tarball's contents must not change. The same
      # recipient as `appdata/`, so restoring both needs one key. A failed seal or
      # upload counts against `$failed` exactly like a failed dump.
      if [ -s "$w/immich-db.sql.gz" ]; then
        if ${pkgs.age}/bin/age -r "$AGE_RECIPIENT" < "$w/immich-db.sql.gz" \
             > "$sealed/immich-db.sql.gz.age" \
           && ${pkgs.rclone}/bin/rclone copyto "$sealed/immich-db.sql.gz.age" \
                "r2:$R2_BUCKET/immich-dump/immich-db.sql.gz.age"; then
          # copyto, not copy: `rclone copy FILE DEST` treats DEST as a directory, so until 2026-11-25
          # this wrote immich-dump/immich-db.sql.gz.age/immich-db.sql.gz.age. The age metric (which
          # lists immich-dump/ for files) then reported an error, and a restore following the
          # documented path would have found nothing there.
          echo "  immich-dump ok ($(du -h "$sealed/immich-db.sql.gz.age" | cut -f1))"
        else
          echo "  immich-dump FAILED"; rm -f "$sealed/immich-db.sql.gz.age"; failed=$((failed + 1))
        fi
      fi
    else
      echo "  immich-db SKIP"; rm -f "$w/immich-db.sql.gz"; failed=$((failed + 1))
    fi
    dump immich    immich-server /usr/src/app/upload immich-library
    # Newer self-hosted apps (configs + bookmark/reading data).
    dump books     kavita      /config kavita
    dump books     lazylibrarian /config lazylibrarian
    dump books     audiobookshelf /config audiobookshelf
    if [ "$failed" -ne 0 ]; then echo "error: $failed app dump(s) failed"; exit 1; fi
    out="/tmp/appdata-$(cat /proc/sys/kernel/hostname)-$(date -u +%Y%m%dT%H%M%SZ).tar.gz.age"
    tar czf - -C "$w" . | ${pkgs.age}/bin/age -r "$AGE_RECIPIENT" > "$out"
    ${pkgs.rclone}/bin/rclone copy "$out" "r2:$R2_BUCKET/appdata/"
    rm -f "$out"
    echo "app state -> r2:$R2_BUCKET/appdata/"
  '';
  packagesScript = pkgs.writeShellScript "homelab-backup-packages" ''
    set -euo pipefail
    env_file=/root/.config/homelab-backup.env
    [ -f "$env_file" ] || { echo "missing $env_file"; exit 1; }
    set -a; . "$env_file"; set +a
    export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare \
      RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
      RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
      RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT"
    K="k3s kubectl"
    w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
    out="$w/forgejo-packages-$(cat /proc/sys/kernel/hostname)-$(date -u +%Y%m%dT%H%M%SZ).tar.gz.age"
    # Same evidence rule as the nightly: keep the exec's stderr and validate on the host (the pod's tar is BusyBox).
    if ! $K -n forgejo exec deploy/forgejo -- sh -c 'cd /data && tar czf - ./gitea/packages' \
         > "$w/payload.tgz" 2>"$w/payload.err"; then
      echo "forgejo packages SKIP: $(tail -1 "$w/payload.err" 2>/dev/null | cut -c1-200)"; exit 1
    fi
    tar tzf "$w/payload.tgz" >/dev/null 2>&1 || { echo "forgejo packages INVALID: archive does not list"; exit 1; }
    ${pkgs.age}/bin/age -r "$AGE_RECIPIENT" "$w/payload.tgz" > "$out"
    ${pkgs.rclone}/bin/rclone copy "$out" "r2:$R2_BUCKET/packages/"
    echo "forgejo packages -> r2:$R2_BUCKET/packages/ ($(du -h "$out" | cut -f1))"
  '';

in
{
  systemd.services.homelab-backup-apps = {
    description = "Back up stateful app data (config PVCs) to R2 (age-encrypted)";
    path = with pkgs; [ coreutils gnutar gzip age rclone k3s ];
    unitConfig.OnFailure = [ "homelab-alert@%N.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = script;
    };
  };

  # The Forgejo package registry (5.1 GB of blobs) is out of the nightly above on purpose: it is neither
  # transient nor small, and its size is what made the nightly stream 8.2 GB. It gets its own weekly copy so
  # nothing is silently dropped - if these artefacts turn out to be reproducible or mirrored elsewhere, delete
  # this unit rather than shrink it.
  systemd.services.homelab-backup-packages = {
    description = "Weekly copy of the Forgejo package registry to R2 (the set the nightly excludes)";
    path = with pkgs; [ coreutils gnutar gzip age rclone k3s ];
    unitConfig.OnFailure = [ "homelab-alert@%N.service" ];
    serviceConfig = { Type = "oneshot"; ExecStart = packagesScript; };
  };

  systemd.timers.homelab-backup-packages = {
    description = "Weekly Forgejo package registry to R2";
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "Sun 03:30"; Persistent = true; RandomizedDelaySec = "1h"; };
  };

  systemd.timers.homelab-backup-apps = {
    description = "Daily stateful app-data backup to R2";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };
}
