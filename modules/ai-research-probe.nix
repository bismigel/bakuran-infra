{ config, pkgs, ... }:

# Synthetic probe for the self-hosted web-research backends on malunggay-ai (.85), 2026-12-27.
#
# Runs from inside the open-webui pod every 5 minutes and publishes textfile metrics through the
# .85 node-exporter textfile collector (job malunggay-node in Bakuran's VictoriaMetrics):
#   ai_research_probe_success{component="searxng"}    GET /search?q=test&format=json -> 200 and results >= 1
#   ai_research_probe_success{component="playwright"}  WebSocket handshake to :3000 -> 101
#   ai_research_probe_last_run_timestamp_seconds
# Alerts: MalunggayResearchProbeFailing and MalunggayResearchProbeStale (bakuran-gitops
# alerting-ai-platform.yaml). This catches a SearXNG engine-scrape break that returns 200 with
# zero results, and a Playwright WebSocket server that stops answering, without exposing either
# service outside the ai-gateway NetworkPolicy.
let
  probe = pkgs.writeShellScript "ai-research-probe" ''
    set -u
    K="${pkgs.kubectl}/bin/kubectl --kubeconfig /etc/rancher/k3s/k3s.yaml -n ai-gateway"
    out=$(timeout 45 $K exec -i deploy/open-webui -- python3 - <<'PY'
import json, socket, urllib.request
res = {"searxng": 0, "playwright": 0}
try:
    r = urllib.request.urlopen("http://searxng.ai-gateway.svc.cluster.local:8080/search?q=test&format=json", timeout=15)
    d = json.load(r)
    if r.status == 200 and len(d.get("results") or []) > 0:
        res["searxng"] = 1
except Exception as e:
    print("searxng probe error:", e)
try:
    s = socket.create_connection(("playwright.ai-gateway.svc.cluster.local", 3000), timeout=10)
    key = "dGhlIHNhbXBsZSBub25jZQ=="
    s.sendall(("GET / HTTP/1.1\r\nHost: playwright:3000\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " + key + "\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    line = s.recv(128).decode(errors="replace").split("\r\n", 1)[0]
    s.close()
    if line.endswith(" 101") or " 101 " in line:
        res["playwright"] = 1
except Exception as e:
    print("playwright probe error:", e)
print(json.dumps(res))
PY
    ) || out=""
    searx=0; pw=0
    echo "$out" | grep -q '"searxng": 1' && searx=1
    echo "$out" | grep -q '"playwright": 1' && pw=1
    dir=/var/lib/node-exporter/textfile
    install -d -m 0755 "$dir"
    tmp="$dir/ai_research_probe.prom.tmp"
    {
      echo "ai_research_probe_success{component=\"searxng\"} $searx"
      echo "ai_research_probe_success{component=\"playwright\"} $pw"
      echo "ai_research_probe_last_run_timestamp_seconds $(date +%s)"
    } > "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$dir/ai_research_probe.prom"
    echo "probe: searxng=$searx playwright=$pw"
  '';
in
{
  systemd.services.ai-research-probe = {
    description = "Synthetic probe of SearXNG and Playwright on malunggay-ai";
    path = with pkgs; [ coreutils gnugrep ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = probe;
      Nice = 10;
    };
  };
  systemd.timers.ai-research-probe = {
    description = "Probe web-research backends every 5 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      AccuracySec = "30s";
      Persistent = false;
    };
  };
}
