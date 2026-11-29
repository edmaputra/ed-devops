#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Apply retention to OpenObserve streams.
#
# Local lab defaults:
#   - logs    -> 3 days   (k8s_logs, semgrep)
#   - metrics -> 14 days  (all Prometheus/remote-write streams)
#
# OpenObserve exposes per-stream retention via:
#   PUT /api/{org}/streams/{name}/settings          (logs)
#   PUT /api/{org}/streams/{name}/settings?type=metrics  (metrics)
# Metrics streams return 404/405 on the plain route, hence the query param.
# ==============================================================================

O2_URL="${O2_URL:-https://openobserve.localhost}"
O2_ORG="${O2_ORG:-default}"
O2_USER="${O2_USER:-admin@example.com}"
O2_PASS="${O2_PASS:-DevOps_OpenObserve#2026}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-3}"
METRIC_RETENTION_DAYS="${METRIC_RETENTION_DAYS:-14}"

python3 - "$O2_URL" "$O2_ORG" "$O2_USER" "$O2_PASS" "$LOG_RETENTION_DAYS" "$METRIC_RETENTION_DAYS" <<'PY'
import base64, json, sys, urllib.error, urllib.request

url, org, user, password, log_days, metric_days = sys.argv[1:7]
log_days, metric_days = int(log_days), int(metric_days)
base = f"{url}/api/{org}"
auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

def call(path, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    req.add_header("Authorization", auth)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()

status, raw = call("/streams")
if status != 200:
    sys.exit(f"failed to list streams: HTTP {status}")

streams = json.loads(raw)["list"]
ok = fail = 0
for stream in streams:
    name = stream["name"]
    stype = stream["stream_type"]
    days = log_days if stype == "logs" else metric_days if stype == "metrics" else None
    if days is None or stream["settings"].get("data_retention") == days:
        continue
    stream["settings"]["data_retention"] = days
    path = f"/streams/{name}/settings" + ("?type=metrics" if stype == "metrics" else "")
    code, _ = call(path, method="PUT", body=stream["settings"])
    if code == 200:
        ok += 1
    else:
        fail += 1
        print(f"  FAIL {stype} {name}: HTTP {code}")

print(f"retention applied: ok={ok} fail={fail} (logs={log_days}d metrics={metric_days}d)")
PY
