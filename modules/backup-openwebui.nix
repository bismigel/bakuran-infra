{ config, pkgs, ... }:

# Nightly Open WebUI backup for the standalone malunggay-ai (.85) cluster (2026-12-27).
#
# Open WebUI keeps its state in SQLite on the host-local PV /mnt/models/openwebui (hostPath
# local-nvme, not backed up by any other module - backup-apps.nix runs on the Bakuran 3-node
# cluster and only execs into its own k3s). This runs on .85 itself: a consistent SQLite backup
# (python sqlite3 backup API, so the WAL is folded into the copy) plus uploads + vector_db
# (cache/ is 889M of reconstructible model cache and is excluded), sealed with age to the same
# recipient as the rest of the estate and uploaded to r2:<bucket>/openwebui/.
let
  script = pkgs.writeShellScript "homelab-backup-openwebui" ''
    set -euo pipefail
    export HOME=/root   # rclone otherwise probes getent for the home dir and logs errors (no getent in PATH)
    env_file=/root/.config/homelab-backup.env
    [ -s "$env_file" ] || { echo "missing $env_file"; exit 1; }
    set -a; . "$env_file"; set +a
    export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare \
      RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
      RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
      RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT"

    K="${pkgs.kubectl}/bin/kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml -n ai-gateway"
    w=$(mktemp -d); out=""; trap 'rm -rf "$w"; [ -z "$out" ] || rm -f "$out"' EXIT
    host=$(cat /proc/sys/kernel/hostname)
    out="$w/openwebui-$host-$(date -u +%Y%m%dT%H%M%SZ).tar.gz.age"

    # sqlite3 online backup: consistent snapshot including the WAL, inside the pod's data dir.
    $K exec deploy/open-webui -- python3 -c 'import sqlite3; s=sqlite3.connect("/app/backend/data/webui.db"); d=sqlite3.connect("/app/backend/data/.backup-webui.db"); s.backup(d); d.close()'
    cleanup() { $K exec deploy/open-webui -- rm -f /app/backend/data/.backup-webui.db >/dev/null 2>&1 || true; }
    trap 'cleanup; rm -rf "$w"; [ -z "$out" ] || rm -f "$out"' EXIT

    $K exec deploy/open-webui -- sh -c 'cd /app/backend/data && tar czf - .backup-webui.db uploads vector_db' > "$w/payload.tgz" 2> "$w/payload.err" || {
      echo "backup FAILED: tar: $(tail -1 "$w/payload.err" 2>/dev/null | cut -c1-200)"; cleanup; exit 1;
    }
    cleanup
    tar tzf "$w/payload.tgz" >/dev/null 2>&1 || { echo "backup FAILED: archive does not list"; exit 1; }

    ${pkgs.age}/bin/age -r "$AGE_RECIPIENT" "$w/payload.tgz" > "$out"
    ${pkgs.rclone}/bin/rclone copy "$out" "r2:$R2_BUCKET/openwebui/"
    # Freshness metric for the node-exporter textfile collector on .85 (alert OpenWebUIBackupStale).
    metric_dir=/var/lib/node-exporter/textfile
    install -d -m 0755 "$metric_dir"
    printf 'openwebui_backup_last_success_timestamp_seconds %s\n' "$(date +%s)" > "$metric_dir/openwebui_backup.prom.tmp"
    chmod 0644 "$metric_dir/openwebui_backup.prom.tmp"
    mv "$metric_dir/openwebui_backup.prom.tmp" "$metric_dir/openwebui_backup.prom"
    echo "openwebui backup -> r2:$R2_BUCKET/openwebui/ ($(du -h "$out" | cut -f1))"
  '';
in
{
  systemd.services.homelab-backup-openwebui = {
    description = "Nightly Open WebUI SQLite + uploads backup to R2 (malunggay-ai)";
    path = with pkgs; [ coreutils gnutar gzip age rclone kubectl ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = script;
      Nice = 10;
    };
  };
  systemd.timers.homelab-backup-openwebui = {
    description = "Nightly Open WebUI backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:35:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };
}
