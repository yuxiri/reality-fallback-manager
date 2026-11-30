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
mkdir "$tmp/certbot-check"
: > "$tmp/certbot-check/cli.ini"
/usr/bin/certbot plugins --authenticators --config "$tmp/certbot-check/cli.ini" \
    --config-dir "$tmp/certbot-check/config" --work-dir "$tmp/certbot-check/work" \
    --logs-dir "$tmp/certbot-check/logs" 2>/dev/null | grep -i dns-cloudflare >/dev/null
mv /usr/bin/certbot /usr/bin/certbot.rfm-fixture-original
cleanup() { mv -f /usr/bin/certbot.rfm-fixture-original /usr/bin/certbot; }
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
logs= config= name= cli_config=
while (($#)); do
    case $1 in
        --logs-dir) logs=$2; shift ;;
        --config-dir) config=$2; shift ;;
        --config) cli_config=$2; shift ;;
        --cert-name) name=$2; shift ;;
        --dry-run) dry=1 ;;
    esac
    shift
done
[[ $logs && $config && $name && -f $cli_config && ! -s $cli_config &&
    -L $logs/letsencrypt.log && $(readlink "$logs/letsencrypt.log") == /dev/null ]]
file="$config/../$name.ini"
cat "$file"
cat "$file" >&2
cat "$file" >> "$logs/letsencrypt.log"
if [[ -f $TEST_CERTBOT_TMP/certbot-fail ]]; then exit 71; fi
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
rfm configure --cert-mode manual --cert-file "$tmp/site.pem" --key-file "$tmp/site.key" --staging 0
echo 'PASS isolated ACME fixture'
