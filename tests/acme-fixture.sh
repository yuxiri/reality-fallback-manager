#!/usr/bin/env bash
# Test the real RFM/Certbot boundary with a fixture that performs zero DNS requests.
set -euo pipefail
trap 'printf "ACME fixture failed at line %s.\n" "$LINENO" >&2' ERR
umask 077
[[ -f /etc/rfm-test-environment ]] || exit 2
tmp=$1
app=reality-fallback-manager
active=/var/lib/$app/active
initial=$(readlink "$active")
[[ -x /usr/bin/certbot && ! -e /usr/bin/certbot.rfm-fixture-original ]]
# Exercise RFM's actual Certbot invocation twice, starting from the old on-disk
# directory modes. Listing certificates does not request a certificate or use DNS.
(
    BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
    # shellcheck source=/dev/null
    source "$BASE/lib/common.sh"
    # shellcheck source=/dev/null
    source "$BASE/lib/certificate.sh"
    # Read by cert_paths and certbot_run from the sourced library.
    # shellcheck disable=SC2034
    CFG[CERT_MODE]=http-01 CFG[DOMAIN]=site.rfm.test CFG[EMAIL]='' CFG[STAGING]=1
    cert_paths
    install -d -m 0700 "$ACME_ENV/config" "$ACME_ENV/work"
    certbot_run certificates
    certbot_run certificates
    [[ $(stat -c '%a:%u' "$ACME") == 700:0 &&
        $(stat -c '%a:%u' "$ACME_ENV/config") == 755:0 &&
        $(stat -c '%a:%u' "$ACME_ENV/work") == 755:0 ]]
)
mkdir "$tmp/certbot-check"
: > "$tmp/certbot-check/cli.ini"
/usr/bin/certbot plugins --authenticators --config "$tmp/certbot-check/cli.ini" \
    --config-dir "$tmp/certbot-check/config" --work-dir "$tmp/certbot-check/work" \
    --logs-dir "$tmp/certbot-check/logs" 2>/dev/null | grep -i dns-cloudflare >/dev/null
mv /usr/bin/certbot /usr/bin/certbot.rfm-fixture-original
cleanup() {
    mv -f /usr/bin/certbot.rfm-fixture-original /usr/bin/certbot
    if [[ -f $tmp/hosts.before ]]; then cat "$tmp/hosts.before" > /etc/hosts; fi
    if [[ -n ${listener:-} ]]; then kill "$listener" 2>/dev/null || true; fi
}
trap cleanup EXIT
export TEST_CERTBOT_TMP="$tmp"
token='synthetic-rfm-fixture-token-only'
printf 'dns_cloudflare_api_token = %s\n' "$token" > "$tmp/cf.ini"
cat > /usr/bin/certbot <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077
op=$1
shift
dry=0
logs= config= name= cli_config= standalone=0 challenge= no_email=0 email=
while (($#)); do
    case $1 in
        --logs-dir) logs=$2; shift ;;
        --config-dir) config=$2; shift ;;
        --config) cli_config=$2; shift ;;
        --cert-name) name=$2; shift ;;
        --dry-run) dry=1 ;;
        --standalone) standalone=1 ;;
        --preferred-challenges) challenge=$2; shift ;;
        --register-unsafely-without-email) no_email=1 ;;
        --email) email=$2; shift ;;
    esac
    shift
done
[[ $logs && $config && $name && -f $cli_config && ! -s $cli_config &&
    -L $logs/letsencrypt.log && $(readlink "$logs/letsencrypt.log") == /dev/null ]]
if [[ $config == */http-01/* ]]; then
    [[ $no_email == 1 && -z $email ]]
    if [[ $op == certonly ]]; then
        [[ $standalone == 1 && $challenge == http-01 ]]
        touch "$TEST_CERTBOT_TMP/http-issued"
    fi
else
    if [[ $op == certonly ]]; then [[ $no_email == 0 && $email == operator@example.com ]]; fi
    file="$config/../$name.ini"
    cat "$file"
    cat "$file" >&2
    cat "$file" >> "$logs/letsencrypt.log"
fi
if [[ -f $TEST_CERTBOT_TMP/certbot-fail ]]; then
    if [[ $config == */http-01/* ]]; then
        echo 'Detail: Timeout during connect accessing /.well-known/acme-challenge/test-challenge-value (operator@example.com)' >&2
    fi
    exit 71
fi
if (( dry )); then
    touch "$TEST_CERTBOT_TMP/dry-ran"
    exit 0
fi
[[ $op == certonly || $op == renew ]]
mkdir -p "$config/live/$name"
cp "$TEST_CERTBOT_TMP/site.pem" "$config/live/$name/fullchain.pem"
cp "$TEST_CERTBOT_TMP/site.key" "$config/live/$name/privkey.pem"
EOF
chmod 0755 /usr/bin/certbot
chmod 0644 "$tmp/cf.ini"
if rfm configure --cert-mode cloudflare --cert-file '' --key-file '' --email operator@example.com \
    --credentials-file "$tmp/cf.ini" > "$tmp/denied.out" 2>&1; then exit 1; fi
[[ $(readlink "$active") == "$initial" ]]
chmod 0600 "$tmp/cf.ini"
rfm configure --cert-mode cloudflare --cert-file '' --key-file '' --email operator@example.com --staging 1 \
    --credentials-file "$tmp/cf.ini" > "$tmp/issued.out" 2>&1
before=$(readlink "$active")
rfm cert dry-run > "$tmp/dry.out" 2>&1
[[ -f $tmp/dry-ran && $(readlink "$active") == "$before" ]]
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=site.rfm.test \
    -keyout "$tmp/site.key" -out "$tmp/site.csr" 2>/dev/null
openssl x509 -req -in "$tmp/site.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" -set_serial 3 \
    -days 80 -extfile "$tmp/ext" -out "$tmp/site.pem" 2>/dev/null
rfm cert renew > "$tmp/renew.out" 2>&1
[[ $(openssl x509 -noout -serial -in "$active/fullchain.pem") == serial=03 ]]
before=$(readlink "$active")
touch "$tmp/certbot-fail"
if rfm cert renew > "$tmp/failed.out" 2>&1; then exit 1; fi
[[ $(readlink "$active") == "$before" ]]
grep -F '71' "$tmp/failed.out" >/dev/null
if grep -Fq "$token" "$tmp/"*.out || grep -RFq "$token" "/var/log/$app"; then exit 1; fi
rm "$tmp/certbot-fail" "$tmp/dry-ran"
cp /etc/hosts "$tmp/hosts.before"
printf '127.0.0.1 site.rfm.test\n' >> /etc/hosts
mkdir "$tmp/port80-empty"
python3 -m http.server 80 --bind 127.0.0.1 --directory "$tmp/port80-empty" > "$tmp/port80.log" 2>&1 &
listener=$!
for _ in {1..50}; do
    if [[ -n $(ss -H -ltn 'sport = :80') ]]; then break; fi
    sleep 0.05
done
if rfm configure --cert-mode http-01 > "$tmp/http-denied.out" 2>&1; then exit 1; fi
grep -Fq 'TCP 80 正被占用' "$tmp/http-denied.out"
[[ $(readlink "$active") == "$before" && ! -e $tmp/http-issued ]]
kill "$listener"
wait "$listener" || true
listener=
rfm configure --cert-mode http-01 --email ''
[[ -f $tmp/http-issued ]]
before=$(readlink "$active")
rfm cert dry-run
[[ -f $tmp/dry-ran && $(readlink "$active") == "$before" ]]
openssl x509 -req -in "$tmp/site.csr" -CA "$tmp/ca.crt" -CAkey "$tmp/ca.key" -set_serial 4 \
    -days 80 -extfile "$tmp/ext" -out "$tmp/site.pem" 2>/dev/null
rfm cert renew
[[ $(openssl x509 -noout -serial -in "$active/fullchain.pem") == serial=04 ]]
before=$(readlink "$active")
touch "$tmp/certbot-fail"
if rfm cert renew > "$tmp/http-failed.out" 2>&1; then exit 1; fi
grep -Fq 'Detail: Timeout during connect' "$tmp/http-failed.out"
if grep -Eq 'test-challenge-value|operator@example.com' "$tmp/http-failed.out"; then exit 1; fi
[[ $(readlink "$active") == "$before" ]]
rfm configure --cert-mode manual --cert-file "$tmp/site.pem" --key-file "$tmp/site.key" --staging 0
echo 'PASS isolated ACME fixture'
