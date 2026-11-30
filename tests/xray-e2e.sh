#!/usr/bin/env bash
# Called by integration.sh with its disposable PKI and active local backend.
set -euo pipefail
umask 077
[[ -f /etc/rfm-test-environment ]] || exit 2
xray=$1 target=$2 tmp=$3
server_port=$((target+3))
socks_port=$((target+4))
origin_port=$((target+5))
pids=()
cleanup() {
    if (("${#pids[@]}")); then kill "${pids[@]}" 2>/dev/null || true; wait 2>/dev/null || true; fi
}
trap cleanup EXIT
mapfile -t keys < <("$xray" x25519 | awk -F ': *' 'tolower($1) ~ /^(private ?key|password( [(]publickey[)])?|public ?key)$/ {print $2}')
if [[ ${#keys[@]} -ne 2 ]]; then printf 'Unexpected Xray x25519 output format.\n' >&2; exit 1; fi
id=$("$xray" uuid)
cat > "$tmp/server.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen":"127.0.0.1", "port":$server_port, "protocol":"vless",
    "settings":{"clients":[{"id":"$id","flow":"xtls-rprx-vision"}],"decryption":"none"},
    "streamSettings":{"network":"raw","security":"reality","realitySettings":{
      "target":"127.0.0.1:$target","serverNames":["site.rfm.test"],"xver":0,
      "privateKey":"${keys[0]}","shortIds":["e49384af2305c96b"],
      "limitFallbackUpload":{"afterBytes":0,"bytesPerSec":4096,"burstBytesPerSec":4096},
      "limitFallbackDownload":{"afterBytes":0,"bytesPerSec":4096,"burstBytesPerSec":4096}
    }}
  }],
  "outbounds":[{"protocol":"freedom","settings":{"finalRules":[
    {"action":"allow","network":"tcp","ip":["127.0.0.1/32"],"port":$origin_port},
    {"action":"block"}
  ]}}]
}
EOF
cat > "$tmp/client.json" <<EOF
{
  "log":{"loglevel":"warning"},
  "inbounds":[{"listen":"127.0.0.1","port":$socks_port,"protocol":"socks","settings":{"auth":"noauth"}}],
  "outbounds":[{
    "protocol":"vless",
    "settings":{"vnext":[{"address":"127.0.0.1","port":$server_port,"users":[{"id":"$id","encryption":"none","flow":"xtls-rprx-vision"}]}]},
    "streamSettings":{"network":"raw","security":"reality","realitySettings":{
      "serverName":"site.rfm.test","fingerprint":"chrome","password":"${keys[1]}","shortId":"e49384af2305c96b","spiderX":"/"
    }}
  }]
}
EOF
mkdir "$tmp/origin"
python3 - "$tmp/fallback.html" "$tmp/origin/origin.bin" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[1]).write_bytes(b"<p>"+b"f"*32768+b"</p>")
Path(sys.argv[2]).write_bytes(b"origin"*43691)
PY
rfm configure --html "$tmp/fallback.html" --set RESPONSE_BPS=1048576 --set IDLE_TIMEOUT=25
"$xray" run -config "$tmp/server.json" >"$tmp/server.log" 2>&1 & pids+=("$!")
"$xray" run -config "$tmp/client.json" >"$tmp/client.log" 2>&1 & pids+=("$!")
python3 -m http.server "$origin_port" --bind 127.0.0.1 --directory "$tmp/origin" >"$tmp/origin.log" 2>&1 & pids+=("$!")
ready=0
for _ in {1..15}; do
    if curl --noproxy '' --proxy "socks5h://127.0.0.1:$socks_port" --max-time 7 -fsS \
        "http://127.0.0.1:$origin_port/origin.bin" -o "$tmp/authenticated.bin" 2>/dev/null; then
        ready=1
        break
    fi
    for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null || break 2; done
    sleep 1
done
if (( ! ready )); then
    printf 'Xray fixture failed to establish an authenticated connection.\n' >&2
    wc -l "$tmp/server.log" "$tmp/client.log" >&2
    exit 1
fi
cmp "$tmp/origin/origin.bin" "$tmp/authenticated.bin"
direct=$(curl --noproxy '*' --resolve "site.rfm.test:$target:127.0.0.1" --http2 --max-time 12 -fsS \
    "https://site.rfm.test:$target/" -o "$tmp/direct.html" -w '%{time_total}')
fallback=$(curl --noproxy '*' --resolve "site.rfm.test:$server_port:127.0.0.1" --http2 --max-time 25 -fsS \
    "https://site.rfm.test:$server_port/" -o "$tmp/fallback-out.html" -w '%{time_total}')
authenticated=$(curl --noproxy '' --proxy "socks5h://127.0.0.1:$socks_port" --max-time 8 -fsS \
    "http://127.0.0.1:$origin_port/origin.bin" -o "$tmp/authenticated.bin" -w '%{time_total}')
cmp "$tmp/fallback.html" "$tmp/direct.html"
cmp "$tmp/fallback.html" "$tmp/fallback-out.html"
cmp "$tmp/origin/origin.bin" "$tmp/authenticated.bin"
awk -v d="$direct" -v f="$fallback" -v a="$authenticated" 'BEGIN {exit !(f >= 4 && f > d+3 && a < f)}'
printf 'PASS Xray direct=%ss unauthenticated=%ss authenticated=%ss\n' "$direct" "$fallback" "$authenticated"
