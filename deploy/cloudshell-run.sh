#!/usr/bin/env bash
# cloudshell-run.sh — runs inside an authenticated Aliyun Cloud Shell.
# Downloads deploy/ecs-bootstrap.sh from GitHub and executes it on the ECS host
# through Aliyun Cloud Assistant (RunCommand). Prints compact status markers.
# Optional env: RUNNER_TOKEN_RUOYI, RUNNER_TOKEN_GAOKAO.
set -uo pipefail

REPO="Gi9623/ruoyi-CERS"
BRANCH="main"
API_BASE="https://api.github.com/repos/$REPO/contents"
RAW_BASE="https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_BASE="https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH"

fetch_file() {
  local path="$1" out
  out="$(mktemp)"
  if curl -fsSL --max-time 30 -H 'Accept: application/vnd.github.raw' "$API_BASE/$path?ref=$BRANCH" -o "$out"; then cat "$out"; rm -f "$out"; return 0; fi
  if curl -fsSL --max-time 30 "$RAW_BASE/$path" -o "$out"; then cat "$out"; rm -f "$out"; return 0; fi
  if curl -fsSL --max-time 30 "$PROXY_BASE/$path" -o "$out"; then cat "$out"; rm -f "$out"; return 0; fi
  rm -f "$out"; return 1
}

TMP="$(mktemp -d)"
if ! fetch_file "deploy/ecs-bootstrap.sh" > "$TMP/bootstrap.sh"; then echo "BOOTSTRAP_DOWNLOAD_FAIL"; exit 1; fi
if ! grep -q 'ecs-bootstrap start' "$TMP/bootstrap.sh"; then echo "BOOTSTRAP_BAD"; exit 1; fi
{
  printf 'RUNNER_TOKEN_RUOYI=%s\n' "${RUNNER_TOKEN_RUOYI:-}"
  printf 'RUNNER_TOKEN_GAOKAO=%s\n' "${RUNNER_TOKEN_GAOKAO:-}"
  cat "$TMP/bootstrap.sh"
} > "$TMP/full.sh"
B64="$(base64 -w0 "$TMP/full.sh")"
echo "bootstrap bytes=$(wc -c < "$TMP/full.sh" | tr -d ' ') b64=$(printf %s "$B64" | wc -c | tr -d ' ')"

python3 - "$B64" <<'PY'
import sys, json, subprocess, time, base64
b64 = sys.argv[1]
inst = "i-2ze67yz9tf3zy58l63gh"
region = "cn-beijing"
def al(args):
    p = subprocess.run(["aliyun"] + args, capture_output=True, text=True)
    if p.returncode != 0:
        print("ALIYUN_ERR rc=", p.returncode); print((p.stdout or "")[:1000]); print((p.stderr or "")[:1000]); sys.exit(1)
    return json.loads(p.stdout)
r = al(["ecs","RunCommand","--RegionId",region,"--InstanceId.1",inst,"--Type","RunShellScript","--ContentEncoding","Base64","--CommandContent",b64,"--Timeout","3600"])
inv = r.get("InvokeId"); print("InvokeId", inv, flush=True)
last=None; seen=False
for i in range(1500):
    time.sleep(2)
    q = al(["ecs","DescribeInvocationResults","--RegionId",region,"--InvokeId",inv,"--InstanceId",inst])
    q = q.get("Invocation", q)
    res = q.get("InvocationResults", {}).get("InvocationResult", [])
    if not res: continue
    r0 = res[0]; st = r0.get("InvocationStatus")
    if st != last: print("poll", st, flush=True); last=st
    if st in ("Success","Failed","Timeout","Cancelled","Error"):
        print("Status", st, "Exit", r0.get("ExitCode"))
        out = r0.get("Output","")
        try: txt = base64.b64decode(out).decode("utf-8","replace")
        except Exception: txt = out[:800]
        lines = [l for l in txt.splitlines() if l.strip()]
        marks = [l.replace("## ","").strip() for l in lines if l.startswith("##")]
        print("MARKS " + " | ".join(marks))
        print("--- tail ---")
        print("\n".join(lines[-20:]))
        seen=True; break
if not seen: print("TIMEOUT waiting invocation", inv)
PY
