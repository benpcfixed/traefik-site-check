#!/bin/bash
# =============================================================================
# run_tests.sh - tests of traefik_site_check.sh against real local HTTP/HTTPS servers
# Nothing leaves the machine. Docker is replaced by a small stand-in.
# Usage: tests/run_tests.sh [--coverage]
# Needs: bash 4+, curl, openssl 3, python3.
# shellcheck disable=SC2016  # the "$(...)" given to the script must stay as is
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../traefik_site_check.sh"
COVERAGE=0; [[ "${1:-}" == "--coverage" ]] && COVERAGE=1
W="$(mktemp -d)"
trap 'kill "${SRV:-}" 2>/dev/null; rm -rf "$W"' EXIT
PASS=0; KO=0

# --- certificates: one CA, then valid, soon expired, expired, wrong name, self-signed
mkdir "$W/certs" "$W/bin" "$W/dyn"
C="$W/certs"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$C/ca.key" -out "$C/ca.pem" -days 400 -subj "/O=Test CA/CN=Test CA" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout "$C/key.pem" -out "$C/req.csr" -subj "/CN=test" 2>/dev/null
sign() { # $1=file $2=SAN, then the validity options
    local out="$1" san="$2"; shift 2
    openssl x509 -req -in "$C/req.csr" -CA "$C/ca.pem" -CAkey "$C/ca.key" -set_serial "$RANDOM" \
        -extfile <(echo "subjectAltName=$san") -out "$C/$out.pem" "$@" 2>/dev/null
}
sign ok "DNS:*.test.example" -days 90
sign soon "DNS:*.test.example" -days 5
sign wrongname "DNS:other.example" -days 90
# "openssl ca" is the portable way to choose both dates
: > "$C/index.txt"; echo 1000 > "$C/serial"
printf '[ca]\ndefault_ca=d\n[d]\ndatabase=%s/index.txt\nserial=%s/serial\nnew_certs_dir=%s\ndefault_md=sha256\npolicy=p\nx509_extensions=e\n[p]\ncommonName=supplied\n[e]\nsubjectAltName=DNS:*.test.example\n' "$C" "$C" "$C" > "$C/ca.cnf"
openssl ca -batch -config "$C/ca.cnf" -cert "$C/ca.pem" -keyfile "$C/ca.key" -in "$C/req.csr" -out "$C/expired.pem" -notext \
    -startdate "$(date -u -d '10 days ago' +%Y%m%d%H%M%SZ)" -enddate "$(date -u -d '2 hours ago' +%Y%m%d%H%M%SZ)" 2>/dev/null
openssl req -x509 -key "$C/key.pem" -out "$C/selfsigned.pem" -days 90 -subj "/CN=TRAEFIK DEFAULT CERT" -addext "subjectAltName=DNS:*.test.example" 2>/dev/null
export SSL_CERT_FILE="$C/ca.pem"

# --- servers
python3 -I "$HERE/server.py" "$C" > "$W/ports" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/ports" ]] && break; sleep 0.1; done
read -r TLS PLAIN < "$W/ports" || { echo "servers not started" >&2; exit 1; }

# --- stand-in for docker: DOCKER_STATE, DOCKER_IP, DOCKER_DOWN, ACME
cat > "$W/bin/docker" <<'EOF'
#!/bin/bash
[[ -n "${DOCKER_DOWN:-}" ]] && exit 1
case "$1" in
    ps) exit 0 ;;
    exec) cat "$ACME" ;;
    inspect) [[ "$*" == *IPAddress* ]] && printf '%s\n' "${DOCKER_IP:-}" || printf '%s\n' "${DOCKER_STATE:-}" ;;
esac
EOF
chmod +x "$W/bin/docker"
export PATH="$W/bin:$PATH"

CONF="$W/t.conf"
base() { # common settings, then the lines given
    printf 'set|CONNECT|127.0.0.1\nset|CHECK_ACME|no\nset|EXPECTED_ISSUER|\nset|TIMEOUT|5\nset|HTTPS_PORT|%s\nset|LOCAL_URL|http://127.0.0.1:%s\n' "$TLS" "$PLAIN" > "$CONF"
    printf '%s\n' "$@" >> "$CONF"
}
run() { # runs the script ; sets OUT and RC
    if [[ $COVERAGE -eq 1 ]]; then
        OUT="$(BASH_XTRACEFD=9 PS4='+L${LINENO} ' timeout 60 bash -x "$SCRIPT" -c "$CONF" "$@" 2>&1 9>> "$W/trace")"; RC=$?
    else
        OUT="$(timeout 60 bash "$SCRIPT" -c "$CONF" "$@" 2>&1)"; RC=$?
    fi
}
ok() { PASS=$((PASS + 1)); }
ko() { KO=$((KO + 1)); echo "KO   $1"; printf '%s\n' "$OUT" | sed 's/^/     | /'; }
rc() { if [[ $RC -eq $2 ]]; then ok; else ko "$1: exit code $RC, expected $2"; fi; }
has() { if grep -qE -- "$2" <<< "$OUT"; then ok; else ko "$1: '$2' not found"; fi; }
hasnt() { if grep -qE -- "$2" <<< "$OUT"; then ko "$1: '$2' found"; else ok; fi; }
conf_has() { if grep -qxF -- "$2" "$CONF"; then ok; else OUT="$(cat "$CONF")"; ko "$1: line '$2' missing"; fi; }
conf_hasnt() { if grep -qF -- "$2" "$CONF"; then OUT="$(cat "$CONF")"; ko "$1: '$2' still there"; else ok; fi; }

# === options ===================================================================
base "site|ok.test.example"
run --help; rc help 0; has help '--add-host HOST'
run --lang fr -h; has help-fr '--rm-host HOTE'
run -V; has version '^traefik_site_check 1\.0\.0$'
run --nope; rc unknown-option 2
for o in -c --log --lang --add-host --rm-host; do run "$o"; rc "$o without value" 2; has "$o" 'needs a value'; done
run --add-host --rm-host; rc value-is-an-option 2
run --config="$W/none"; rc missing-conf 2; has missing-conf 'not found'
run --config="$CONF" --lang=fr --no-color --log="$W/r.log"; rc log 0; has fr 'Tout est OK'
OUT="$(cat "$W/r.log")"; has log 'ok.test.example \(https\)'
run --log "$W/no/r.log"; rc log-unwritable 2

printf 'set|LANG|fr\nset|CONNECT|dns\nhttp|x|http://nowhere.invalid/\nset|CHECK_ACME|no\n' > "$CONF"
run; rc conf-fr 1; has conf-fr 'injoignable'
if command -v script >/dev/null; then
    base 'site|ok.test.example'
    OUT="$(script -qec "bash '$SCRIPT' -c '$CONF'" /dev/null)"; has colours $'\033\\[0;32mOK'
    OUT="$(script -qec "bash '$SCRIPT' -c '$CONF' --no-color" /dev/null)"; hasnt no-color $'\033'
fi

# === configuration =============================================================
bad() { base "$2"; run; rc "$1" 2; }
bad line 'foo|x'; bad setting 'set|FOO|x'; bad scheme 'https|x|http://a.example/'
bad scheme2 'http|x|https://a.example/'; bad name 'https|x|https://{nope}/'
bad host 'https|x|https://a b/'; bad port 'https|x|https://a.example:x/'
bad expected 'https|x|https://a.example/|abc'; bad expected2 'site|a.example|302>a b'
bad expected3 'site|a.example||9'; bad site 'site|a_$(id).example'; bad site2 'site|{nope}'
bad site-path 'site|a.example/x y'; bad ignore 'ignore|a b'
bad acme 'set|CHECK_ACME|maybe'; bad cont 'set|CHECK_CONTAINER|x'; bad contname 'set|TRAEFIK_CONTAINER|-x'
bad connect 'set|CONNECT|a b'; bad local 'set|LOCAL_URL|ftp://x'; bad local2 'set|LOCAL_URL|http://a:b'
bad issuer 'set|EXPECTED_ISSUER|('; bad empty ''
base 'set|WARN_DAYS|a[$(touch '"$W"'/pwned)0]' 'site|ok.test.example'
run; rc injection 2
if [[ -e "$W/pwned" ]]; then ko "injection: command executed"; else ok; fi

# === sites =====================================================================
base 'section|S' 'site|ok.test.example|200|200' 'site|ACCESS.test.example|302>login.example|403' \
     'site|ok.test.example/proto|-|200' 'site|ok.test.example/404|404|404'
run; rc sites 0; has access 'access.test.example \(https\) +HTTP 302'; has local 'access.test.example \(local\) +HTTP 403'
hasnt dash 'proto \(https\)'; has total 'Total +: 7'
one() { # $1=site line $2=regular expression $3=exit code
    base "$1"; run; rc "$1" "$3"; has "$1" "$2"
}
one 'site|access.test.example|302>other.example|-' 'FAIL.*302 to https://team' 1
one 'site|evil.test.example|302>login.example|-' 'FAIL.*expected' 1
one 'site|ok.test.example|302,303|-' 'FAIL.*HTTP 200 \(expected 302,303\)' 1
one 'site|ok.test.example|-|403' 'FAIL.*HTTP 200 \(expected 403\)' 1
one 'site|access.test.example|-|302>login.example' 'FAIL.*HTTP 403' 1
one 'site|down.test.example' 'FAIL.*HTTP 502' 1
one 'site|down.test.example|200|-' 'FAIL.*HTTP 502' 1
one 'site|down.test.example|502|502' 'OK +down' 0
one 'site|noroute.test.example|-' 'WARN.*no Traefik route' 0
one 'site|noroute.test.example|-|200' 'FAIL.*HTTP 404' 1
one 'site|expired.test.example||-' 'FAIL.*EXPIRED' 1
one 'site|selfsigned.test.example||-' 'FAIL.*INVALID.*self-signed' 1
one 'site|wrongname.test.example||-' 'FAIL.*INVALID.*[Hh]ostname mismatch' 1
one 'site|soon.test.example||-' 'WARN.*expires in 4 days' 0
one 'https|x|https://ok.test.example:'"$TLS"'/|204' 'WARN.*expected 204' 0
base 'set|VERIFY_CERT|no' 'site|wrongname.test.example||-' 'site|expired.test.example||-'
run; rc noverify 1; has noverify 'OK +wrongname'; has noverify 'EXPIRED'
base 'set|EXPECTED_ISSUER|let.s encrypt' 'site|ok.test.example||-'; run; has issuer 'WARN.*unexpected issuer'
base 'set|EXPECTED_ISSUER|test ca' 'site|ok.test.example||-'; run -v; has issuer-ok 'Issuer : O *= *Test CA'
base 'set|LOCAL_URL|http://127.0.0.1:1' 'set|HTTPS_PORT|1' 'site|ok.test.example'; run; rc closed 1; has closed 'local\) +curl exit=7'
base 'site|escape.test.example|200|200'; run; has escape '\\033\[2J'
if LC_ALL=C grep -q $'[\033\x9b]' <<< "$OUT"; then ko "escape: control character in the output"; else ok; fi

# a stand-in for openssl that never answers a handshake
mkdir "$W/noopenssl"; printf '#!/bin/bash\nexit 1\n' > "$W/noopenssl/openssl"; chmod +x "$W/noopenssl/openssl"
base 'site|ok.test.example||-'; PATH="$W/noopenssl:$PATH" run; has unreadable 'WARN.*certificate unreadable'

# === redirect / http ===========================================================
base 'domain|d|ok.test.example' "redirect|r|http://{d}:$PLAIN/moved" "http|h|http://{d}:$PLAIN/" "http|m|http://{d}:$PLAIN/moved" "http|n|http://{d}:$PLAIN/404"
run; rc http 0; has redirect 'OK +r +HTTP 301'; has http 'HTTP 301 -> https'; has http4 'WARN +n'
base "redirect|r|http://ok.test.example:$PLAIN/plain-redirect" "http|h|http://ok.test.example:$PLAIN/500" "http|z|http://ok.test.example:1/"
run; rc http-ko 1; has http-ko 'Failures +: 3'

# === Traefik files =============================================================
cat > "$W/dyn/a.yml" <<'EOF'
http:
  routers:
    a:
      rule: "Host(`ok.test.example`) && PathPrefix(`/x`)"
    b:
      rule: Host(`Access.test.example`, `noroute.test.example`) || Host("evil.test.example")
    c:
      rule: "HostRegexp(`^.+\.test\.example$`)"
    # d: Host(`comment.test.example`)
    e:
      rule: "Host(`ok.test.example`) && !Host(`negated.test.example`)"
    f:
      rule: "Host(`bad|name`) || Host(`$(id)`)"
    g:
      rule: Path(`/`)  # Host(`comment2.test.example`)
tcp:
  routers:
    t:
      rule: "HostSNI(`sni.test.example`)"
EOF
sync=("set|SYNC_DIR|$W/dyn")
base "${sync[@]}" '# my comment' 'site|ok.test.example|200|200' 'ignore|evil.test.example'
chmod 640 "$CONF"; cp "$CONF" "$W/before"
run; rc sync 0
conf_has sync 'site|access.test.example||'; conf_has sync 'site|noroute.test.example||'; conf_has sync '# my comment'
for h in comment comment2 negated sni evil.test.example\|; do conf_hasnt "sync $h" "site|$h"; done
conf_hasnt sync 'bad|name'
has sync 'added to the configuration'; has regexp 'to add by hand: HostRegexp'; has sync-checked 'access.test.example \(local\)'
if cmp -s "$W/before" "$CONF.bak"; then ok; else ko "sync: .bak differs"; fi
if [[ "$(stat -c %a "$CONF")" == 640 ]]; then ok; else ko "sync: mode changed"; fi
cp "$CONF" "$W/after"; run; has again 'up to date'
if cmp -s "$W/after" "$CONF"; then ok; else ko "sync: second run changed the file"; fi
if compgen -G "$CONF.??????" > /dev/null; then ko "sync: temporary file left"; else ok; fi
printf 'http: {routers: {n: {rule: "Host(`soon.test.example`)"}}}' > "$W/dyn/b.yaml"
run --no-sync; conf_hasnt no-sync 'soon'
run; conf_has second-add 'site|soon.test.example||'
if [[ "$(grep -c '^section|Added' "$CONF")" == 1 ]]; then ok; else ko "sync: section duplicated"; fi
rm "$W/dyn/b.yaml"; run; has gone 'WARN +soon.test.example +no longer'; conf_has gone 'site|soon.test.example||'
base "${sync[@]}" 'site|docker.test.example|200|-'; run; hasnt outside 'no longer'
base "set|SYNC_DIR|$W/none" 'site|ok.test.example'; run; has sync-unreadable 'WARN +SYNC_DIR +Directory'
mkdir -p "$W/empty"; base "set|SYNC_DIR|$W/empty" 'site|ok.test.example'; run; has sync-empty 'No Host'

# === --add-host / --rm-host ====================================================
base 'site|ok.test.example'
run --add-host https://Soon.test.example/ --add-host=ok.test.example; rc add 0
conf_has add 'site|soon.test.example||'; has add-twice 'Already'; hasnt add-stops 'Summary'
run --add-host ok.test.example/proto; conf_has add-path 'site|ok.test.example/proto||'
for h in 'a|b' 'a b' '$(id)' '../x' $'a\nset|LANG|fr'; do run --add-host "$h"; rc "add $h" 2; done
run --rm-host soon.test.example; rc rm 0; conf_hasnt rm soon; conf_hasnt rm-no-ignore 'ignore|'
run --rm-host=soon.test.example; rc rm-unknown 2
printf 'domain|d|ok.test.example\nhttps|x|https://{d}/\n' >> "$CONF"
run --rm-host ok.test.example; has rm-all '3 line'; conf_hasnt rm-all 'https|x'
base "${sync[@]}" 'site|ok.test.example'
run --add-host elsewhere.test.example; conf_has add-public 'site|elsewhere.test.example||-'
run --rm-host ok.test.example; conf_has rm-ignore 'ignore|ok.test.example'
run; conf_hasnt rm-stays 'site|ok.test'
run --add-host ok.test.example; conf_hasnt unignore 'ignore|ok'; conf_has unignore 'site|ok.test.example||'
printf 'site|ok.test.example' > "$CONF"; run --add-host b.example
conf_has no-final-newline 'site|ok.test.example'; conf_has no-final-newline 'site|b.example||'
ln -s "$CONF" "$W/link.conf"; CONF="$W/link.conf"; run --add-host c.example; CONF="$W/t.conf"
if [[ -L "$W/link.conf" ]]; then ok; else ko "symbolic link replaced"; fi
conf_has link 'site|c.example||'
if [[ $EUID -ne 0 ]]; then
    base "${sync[@]}" 'site|ok.test.example'; chmod 400 "$CONF"
    run; has readonly 'NOT saved'; has readonly 'access.test.example \(local\)'
    run --add-host d.example; rc readonly 2
    run --rm-host ok.test.example; rc readonly-rm 2
    chmod 600 "$CONF"
    chmod 000 "$W/dyn/a.yml"; run; has file-unreadable 'Directory not readable'; chmod 600 "$W/dyn/a.yml"
else
    echo "NOTE run as root: read-only cases skipped"
fi

# full disk or refused rename: the original stays, no temporary file is left
mkdir "$W/nomv"; printf '#!/bin/bash\nexit 1\n' > "$W/nomv/mv"; chmod +x "$W/nomv/mv"
base 'site|ok.test.example'; cp "$CONF" "$W/before"
PATH="$W/nomv:$PATH" run --add-host d.example; rc no-mv 2
if cmp -s "$W/before" "$CONF"; then ok; else ko "no-mv: configuration changed"; fi
if compgen -G "$CONF.??????" > /dev/null; then ko "no-mv: temporary file left"; else ok; fi

# === container and acme.json ===================================================
b64() { base64 -w0 "$C/$1.pem"; }
export ACME="$W/acme.json"
printf '{"le":{"Certificates":[{"domain":{"main":"*.test.example","sans":["a.example"]},"certificate":"%s","key":"SECRET"},{"domain":{"main":"s.example"},"certificate":"%s"},{"domain":{"main":"bad.example"},"certificate":"eA=="}]},"x":1}' "$(b64 ok)" "$(b64 soon)" > "$ACME"
legacy() { printf 'set|EXPECTED_ISSUER|\ndomain|m|ok.test.example\ndomain|n|a.b.test.example\nhttps|App|https://{m}:%s/\n' "$TLS" > "$CONF"; }
legacy
DOCKER_STATE='running|' DOCKER_IP=127.0.0.1 run; rc container 0
has container "is running"; has acme 'OK +\*.test.example'; has acme-soon 'EXPIRES IN 4'; has acme-bad 'expiry unreadable'
has covered 'covered: ok.test'; has not-covered 'No certificate.*a.b.test'; hasnt secret 'SECRET'
DOCKER_STATE='exited|' DOCKER_IP=127.0.0.1 run; rc stopped 1; hasnt stopped 'Summary'
DOCKER_STATE='' DOCKER_IP='' run; rc no-ip 1; has no-ip 'IP address'
printf 'set|ACME_CONTAINER_PATH|/data/acme.json\n' >> "$CONF"
# PATH without python3
mkdir "$W/nopython"
for tool in bash curl openssl grep sed head tr date timeout base64 cat; do ln -s "$(command -v "$tool")" "$W/nopython/$tool"; done
cp "$W/bin/docker" "$W/nopython/docker"
OUT="$(PATH="$W/nopython" DOCKER_STATE='running|' DOCKER_IP=127.0.0.1 bash "$SCRIPT" -c "$CONF" 2>&1)"; has no-python 'python3 not found'
echo '{bad' > "$ACME"; DOCKER_STATE='running|healthy' DOCKER_IP=127.0.0.1 run; has acme-invalid 'Cannot read acme'
printf 'set|ACME_HOST_FILE|%s/none\n' "$W" >> "$CONF"; DOCKER_STATE='running|' DOCKER_IP=127.0.0.1 run; has acme-missing 'Cannot read acme'
base 'set|CHECK_CONTAINER|yes' 'site|ok.test.example'
DOCKER_STATE='running|healthy' run; rc healthy 0
DOCKER_STATE='running|starting' run; rc starting 0; has starting 'WARN'
DOCKER_STATE='running|unhealthy' run; rc unhealthy 1
DOCKER_STATE='exited|' run; rc exited 1; has exited 'Summary'
DOCKER_DOWN=1 run; rc docker-down 0; has docker-down 'sudo'
base 'set|CONNECT|dns' 'site|nowhere.invalid||-'; run; rc dns 1; has dns 'nowhere.invalid \(public\)'
base 'set|CONNECT|::1' 'site|ok.test.example||-'; run; rc ipv6 1; has ipv6 'Target +: \[::1\]'

echo "$PASS passed, $KO failed"
if [[ $COVERAGE -eq 1 ]]; then python3 -I "$HERE/coverage.py" "$SCRIPT" "$W/trace"; fi
[[ $KO -eq 0 ]]
