#!/usr/bin/env bash
# Run only inside a disposable systemd Linux VM or container.
set -euo pipefail
umask 077
export LC_ALL=C.UTF-8
[[ $EUID == 0 && -f /etc/rfm-test-environment ]] || { echo 'A disposable test VM marker is required.' >&2; exit 2; }
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
root=$PWD
ssl=/usr/local/share/ca-certificates/rfm-integration.crt
app=reality-fallback-manager
state=/var/lib/$app
unit=$app.service
drop="/etc/systemd/system/$unit.d"
port=${RFM_TEST_PORT:-18443}
old_port=$((port+1))
stock_port=$((port+8))
tmp=$(mktemp -d "/run/rfm-integration.XXXXXXXX")
existing_unit_pid=
stock_fixture=/etc/nginx/sites-enabled/rfm-fixture-test.conf
stock_default=/etc/nginx/sites-enabled/default
[[ ! -e $state && ! -e $ssl && ! -e $drop && ! -L /usr/local/sbin/rfm ]] || { echo 'Use a clean fixture.' >&2; exit 2; }

cleanup() {
    local code=$?
    trap - EXIT
    if (( code )); then
        journalctl -b -u "$unit" --no-pager -n 30 >&2 || true
    fi
    rm -f -- "$drop/95-test.conf"
    rmdir -- "$drop" 2>/dev/null || true
    systemctl daemon-reload || true
    if [[ -L /usr/local/sbin/rfm ]]; then rfm uninstall --purge || true; fi
    if [[ -n $existing_unit_pid ]]; then systemctl stop nginx.service || true; fi
    if [[ -f $tmp/stock-fixture-armed ]]; then rm -f -- "$stock_fixture"; fi
    if [[ -L $tmp/stock-default ]]; then mv -T -- "$tmp/stock-default" "$stock_default"; fi
    rm -f -- "$ssl"
    update-ca-certificates --fresh >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
    exit "$code"
}
trap cleanup EXIT

step() { printf '\nTEST %s\n' "$*"; }
fail() { printf 'FAILED %s\n' "$*" >&2; exit 1; }
must_fail() { if "$@"; then fail "unexpected success: $1"; fi; }
get() {
    curl --noproxy '*' --http2 -sS --max-time 20 --resolve "site.rfm.test:$port:127.0.0.1" \
        "https://site.rfm.test:$port/" "$@"
}

issue_leaf() {
    local serial=$1
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=site.rfm.test \
        -keyout "$tmp/site.next.key" -out "$tmp/site.csr" 2>/dev/null
    openssl x509 -req -in "$tmp/site.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" -set_serial "$serial" \
        -days 80 -extfile "$tmp/ext" -out "$tmp/site.next.pem" 2>/dev/null
    mv "$tmp/site.next.key" "$tmp/site.key"
    mv "$tmp/site.next.pem" "$tmp/site.pem"
}

step 'fixture CA and unattended dual-stack installation'
printf '[req]\ndistinguished_name=dn\n[dn]\n' > "$tmp/ca.cnf"
openssl req -x509 -config "$tmp/ca.cnf" -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=RFM-Integration-Root -days 365 \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -addext 'subjectKeyIdentifier=hash' \
    -keyout "$tmp/ca.key" -out "$tmp/ca.crt" 2>/dev/null
printf '%s\n' 'subjectAltName=DNS:site.rfm.test' 'extendedKeyUsage=serverAuth' \
    'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' \
    'authorityKeyIdentifier=keyid,issuer' 'subjectKeyIdentifier=hash' > "$tmp/ext"
install -m 0644 "$tmp/ca.crt" "$ssl"
update-ca-certificates >/dev/null
issue_leaf 1
prior_nginx=$(systemctl is-active nginx.service || true)
cat > "$tmp/rfm.conf" <<EOF
MODE=local
DOMAIN=site.rfm.test
LISTEN=127.0.0.1,::1
PORT=$port
CERT_MODE=manual
CERT_FILE=$tmp/site.pem
KEY_FILE=$tmp/site.key
EOF
bash install.sh --config "$tmp/rfm.conf" | tee "$tmp/install.out"
tail -n 8 "$tmp/install.out" > "$tmp/summary.out"
grep -Fxq "  Target / Dest = 127.0.0.1:$port" "$tmp/summary.out" || fail 'missing Target in final output'
grep -Fxq '  Server Names = site.rfm.test' "$tmp/summary.out" || fail 'missing Server Names in final output'
grep -Fxq '  Xver = 0' "$tmp/summary.out" || fail 'missing Xver in final output'
grep -Fxq '  SNI / serverName = site.rfm.test' "$tmp/summary.out" || fail 'missing client SNI in final output'
systemctl is-active --quiet "$unit"
systemctl is-active --quiet "$app-renew.timer"
systemctl is-active --quiet "$app-rotate.timer"
[[ $(systemctl is-active nginx.service || true) == "$prior_nginx" ]] || fail 'distro Nginx activation changed'
[[ $(stat -c %a "$state/active/privkey.pem") == 600 ]] || fail 'installed private key mode'
rfm status
rfm test
rfm test --host ::1 --port "$port" --sni site.rfm.test
[[ $(get -o /dev/null -w '%{http_version} %{http_code}') == '2 200' ]] || fail 'actual HTTP/2 GET'
[[ $(get -I -o /dev/null -w '%{http_code}') == 200 ]] || fail 'HEAD'

step 'idempotence and coexistence with system Nginx'
original=$(readlink "$state/active")
if ! systemctl is-active --quiet nginx.service; then
    [[ ! -e $stock_fixture && ! -L $stock_fixture ]] || fail 'existing test nginx configuration'
    touch "$tmp/stock-fixture-armed"
    if [[ -L $stock_default && $(readlink -f "$stock_default") == /etc/nginx/sites-available/default ]]; then
        mv -T -- "$stock_default" "$tmp/stock-default"
    fi
    printf 'server { listen 127.0.0.1:%s; return 204; }\n' "$stock_port" > "$stock_fixture"
    systemctl start nginx.service
    existing_unit_pid=$(systemctl show -p MainPID --value nginx.service)
else
    stock_port=80
fi
default_hash=$(sha256sum /etc/nginx/nginx.conf)
default_pid=$(systemctl show -p MainPID --value nginx.service)
bash install.sh --config "$tmp/rfm.conf"
[[ $(readlink "$state/active") == "$original" ]] || fail 'same settings generated a new deployment'
[[ $(sha256sum /etc/nginx/nginx.conf) == "$default_hash" ]] || fail 'main config modified'
[[ $(systemctl show -p MainPID --value nginx.service) == "$default_pid" ]] || fail 'normal nginx restarted'

step 'port conflict, validation, SNI, Host and methods'
must_fail rfm configure --port "$stock_port"
must_fail rfm configure --listen '127.0.0.1;include'
must_fail rfm configure --set 'CF_API_TOKEN=placeholder'
must_fail curl --noproxy '*' -fsS --max-time 6 --resolve "bad.rfm.test:$port:127.0.0.1" "https://bad.rfm.test:$port/"
if timeout 4 openssl s_client -connect "127.0.0.1:$port" -noservername </dev/null >/dev/null 2>&1; then fail 'no SNI'; fi
[[ $(get -H 'Host: bad.rfm.test' -o /dev/null -w '%{http_code}') == 421 ]] || fail 'unexpected Host'
[[ $(get -X POST -o /dev/null -w '%{http_code}') == 403 ]] || fail 'POST'
[[ $(get -X CONNECT -o /dev/null -w '%{http_code}') =~ ^(400|403|405|421)$ ]] || fail 'CONNECT'
[[ $(get -d 'blocked' -o /dev/null -w '%{http_code}') == 413 ]] || fail 'body filtering'
[[ $(get --request-target /private.key -o /dev/null -w '%{http_code}') == 404 ]] || fail 'unexpected file'

step 'global HTTP request rate, response cap, and stream TCP concurrency'
rfm configure --set HTTP_GLOBAL=1 --set HTTP_BURST=0
mapfile -t codes < <(for _ in {1..4}; do get -o /dev/null -w '%{http_code}\n'; done)
[[ ${codes[*]} == *200*429* ]] || fail 'global request rate'
rfm traffic | grep -F '429' >/dev/null
python3 - "$tmp/large.html" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[1]).write_text("<p>" + "a"*12288 + "</p>", encoding="ascii")
PY
rfm configure --html "$tmp/large.html" --set RESPONSE_BPS=4096 --set HTTP_GLOBAL=50 \
    --set TCP_GLOBAL=2 --set HTTP_CONN_GLOBAL=1
timing=$(get -o /dev/null -w '%{time_total}')
awk -v seconds="$timing" 'BEGIN {exit !(seconds>=1.5 && seconds<16)}'
get -o /dev/null &
inflight=$!
sleep 0.3
[[ $(get -o /dev/null -w '%{http_code}') == 429 ]] || fail 'HTTP request concurrency'
wait "$inflight"
python3 - "$port" <<'PY'
import contextlib, socket, sys, time
port = int(sys.argv[1])
with contextlib.ExitStack() as sockets:
    for _ in range(2):
        sockets.enter_context(socket.create_connection(("127.0.0.1",port), timeout=2))
    time.sleep(.15)
    with socket.create_connection(("127.0.0.1", port), timeout=1) as extra:
        try:
            assert extra.recv(1) == b""
        except ConnectionResetError:
            pass
PY

step 'central source ACL and per-source HTTP rate over IPv4 and IPv6'
rfm configure --mode central --target-host 127.0.0.1 --allow 127.0.0.1,::1 \
    --set TCP_GLOBAL=96 --set RESPONSE_BPS=16384 --set HTTP_CONN_GLOBAL=48 \
    --set HTTP_SOURCE=1 --set HTTP_BURST=0 --page welcome
rfm configure --allow 192.0.2.15
rfm test --host ::1 --port "$port" --sni site.rfm.test
must_fail get --interface 127.0.0.2 -o /dev/null
mapfile -t codes < <(for _ in {1..4}; do get -o /dev/null -w '%{http_code}\n'; done)
[[ ${codes[*]} == *200*429* ]] || fail 'per-source request rate'
rfm traffic --logs tcp | grep -E '127\.0\.0\.2 403' >/dev/null

step 'backup/restore custom page and traffic log privacy'
rfm configure --mode local --allow '' --target-host '' --html "$tmp/large.html" --set HTTP_BURST=16
rfm backup create "$tmp/backup.tar.gz"
[[ $(stat -c %a "$tmp/backup.tar.gz") == 600 ]] || fail 'backup permissions'
[[ $(tar -tzf "$tmp/backup.tar.gz" | sort | paste -sd ,) == config,page.html ]] || fail 'backup contents'
rfm configure --port "$old_port" --page tech
rfm backup restore "$tmp/backup.tar.gz"
get -o "$tmp/received"
cmp "$tmp/received" "$tmp/large.html"
curl --noproxy '*' -fsS --resolve "site.rfm.test:$port:127.0.0.1" "https://site.rfm.test:$port/?token=rfm-url-secret-fixture" >/dev/null
if grep -R -q rfm-url-secret-fixture "/var/log/$app"; then fail 'URL logged'; fi

step 'size-based log rotation and reopen'
python3 - "/var/log/$app/tcp.log" <<'PY'
from pathlib import Path
import sys
with Path(sys.argv[1]).open("ab") as log:
    log.write(b"0.000 127.0.0.1 200 0 0 0.000\n" * 147000)
PY
systemctl start "$app-rotate.service"
[[ -s /var/log/$app/tcp.log.1 && $(stat -c %a "/var/log/$app/tcp.log") == 600 ]] || fail 'size-based rotation'
for _ in {1..10}; do
    get -o /dev/null
    [[ -s /var/log/$app/tcp.log ]] && break
    sleep 0.2
done
[[ -s /var/log/$app/tcp.log ]] || fail 'Nginx logs not reopened'

step 'certificate snapshot replacement, graceful reload and rejection of mismatched key'
pid=$(systemctl show -p MainPID --value "$unit")
issue_leaf 2
rfm cert sync
[[ $(openssl x509 -noout -serial -in "$state/active/fullchain.pem") == serial=02 ]] || fail 'new certificate not activated'
[[ $(systemctl show -p MainPID --value "$unit") == "$pid" ]] || fail 'master restarted'
keep=$(readlink "$state/active")
must_fail rfm configure --key-file "$tmp/ca.key"
[[ $(readlink "$state/active") == "$keep" ]] || fail 'invalid key altered deployment'

step 'post-switch failure rollback and recovery after SIGKILL'
mkdir "$drop"
cat > "$tmp/reload" <<EOF
#!/bin/sh
if grep -Fq 'rollback sentinel' "$state/active/page.html"; then sleep 2; exit 27; fi
exec /bin/kill -HUP "\$1"
EOF
chmod 0755 "$tmp/reload"
# systemd expands this variable when it executes the unit command.
# shellcheck disable=SC2016
printf '[Service]\nExecReload=\nExecReload=%s %s\n' "$tmp/reload" '$MAINPID' > "$drop/95-test.conf"
systemctl daemon-reload
printf 'rollback sentinel\n' > "$tmp/bad.html"
must_fail rfm configure --html "$tmp/bad.html"
[[ $(readlink "$state/active") == "$keep" && ! -e $state/pending ]] || fail 'reload rollback'
get -o /dev/null
rfm configure --html "$tmp/bad.html" &
interrupted=$!
for _ in {1..100}; do [[ -f $state/pending && $(readlink "$state/active") != "$keep" ]] && break; sleep 0.02; done
[[ -f $state/pending ]] || fail 'could not interrupt active transaction'
kill -KILL "$interrupted"
wait "$interrupted" 2>/dev/null || true
rfm configure --html "$tmp/large.html"
[[ ! -e $state/pending && $(readlink "$state/active") == "$keep" ]] || fail 'interruption recovery'
rm "$drop/95-test.conf"; rmdir "$drop"; systemctl daemon-reload

if [[ ${RFM_TEST_ACME:-0} == 1 ]]; then
    step 'Synthetic DNS-01 and HTTP-01 issuance, renew, dry run and failure'
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -qy certbot python3-certbot-dns-cloudflare
    bash tests/acme-fixture.sh "$tmp"
fi

if [[ -n ${RFM_TEST_XRAY:-} ]]; then
    step 'real Xray authentication and unverified fallback'
    bash tests/xray-e2e.sh "$RFM_TEST_XRAY" "$port" "$tmp"
fi

step 'checksum verification and uninstall with preserved data, reinstall, then purge'
mkdir "$tmp/artifact"
bash scripts/package.sh "$tmp/artifact"
archive="$tmp/artifact/$app.tar.gz"
must_fail rfm update --archive "$archive" --sha256 "$(printf '%064d' 0)"
rfm update --archive "$archive" --sha256 "$(sha256sum "$archive" | cut -d' ' -f1)"
cp -a "$root" "$tmp/next"
version=$(cat VERSION)
next="${version%.*}.$(( ${version##*.} + 1 ))"
broken="${version%.*}.$(( ${version##*.} + 2 ))"
printf '%s\n' "$next" > "$tmp/next/VERSION"
bash "$tmp/next/scripts/package.sh" "$tmp/artifact"
rfm update --archive "$archive" --sha256 "$(sha256sum "$archive" | cut -d' ' -f1)" --version "$next"
[[ $(rfm --version) == "$next" ]] || fail 'new version not active'
rfm update --rollback
[[ $(rfm --version) == "$version" ]] || fail 'explicit rollback'
printf '%s\n' "$broken" > "$tmp/next/VERSION"
# shellcheck disable=SC2016
sed -i '2i if [[ ${2:-} == nginx-check ]]; then exit 42; fi' "$tmp/next/rfm.sh"
bash "$tmp/next/scripts/package.sh" "$tmp/artifact"
must_fail rfm update --archive "$archive" --sha256 "$(sha256sum "$archive" | cut -d' ' -f1)" --version "$broken"
[[ $(rfm --version) == "$version" && ! -f /opt/reality-fallback-manager/update-pending ]] || fail 'failed update not rolled back'
get -o /dev/null
rfm uninstall --keep-data
[[ -f $state/active/privkey.pem && ! -e /usr/local/sbin/rfm ]] || fail 'data preservation'
bash "$root/install.sh" --config "$tmp/rfm.conf"
rfm uninstall --purge
[[ ! -e $state && ! -e /usr/local/sbin/rfm && -f $tmp/site.key ]] || fail 'purge scope'
[[ $(systemctl show -p MainPID --value nginx.service) == "$default_pid" ]] || fail 'default nginx affected by uninstall'
echo 'PASS integration'
