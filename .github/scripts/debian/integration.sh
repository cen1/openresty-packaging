#!/bin/bash
# Some simple integration tests to make sure our built packages actually work.
# See also. Dockerfile.runtime and runtime-container.sh. The runtime packages are
# already installed; OUTPUT is the directory of all built packages.
set -Eeuo pipefail
trap 'echo "FAIL at line $LINENO: $BASH_COMMAND" >&2' ERR

distro=$1

# shellcheck source=/dev/null
. /etc/os-release
test "$VERSION_CODENAME" = "$distro"
cd "$OUTPUT"
runtime=(./openresty_*.deb ./openresty-resty_*.deb ./openresty-opm_*.deb
    ./openresty-restydoc_*.deb ./openresty-zlib_*.deb
    ./openresty-pcre2_*.deb ./openresty-openssl3_*.deb)

# Verify installed packages
test -z "$(dpkg --audit)"
for package in "${runtime[@]}"; do
    name=$(dpkg-deb -f "$package" Package)
    version=$(dpkg-deb -f "$package" Version)
    [[ "$version" == *"~${distro}1" ]]
    test "$(dpkg-query -W -f '${Status} ${Version}' "$name")" = \
        "install ok installed $version"
done

# Verify there are no missing dependencies
ldd /usr/local/openresty/nginx/sbin/nginx > /tmp/openresty.ldd
if grep 'not found' /tmp/openresty.ldd; then
    exit 1
fi
grep -F '/usr/local/openresty/zlib/lib/libz.so.1' /tmp/openresty.ldd
grep -F '/usr/local/openresty/pcre2/lib/libpcre2-8.so.0' /tmp/openresty.ldd
grep -F '/usr/local/openresty/openssl3/lib/libssl.so.3' /tmp/openresty.ldd
grep -F '/usr/local/openresty/openssl3/lib/libcrypto.so.3' /tmp/openresty.ldd

apt-get update
apt-get install -y --no-install-recommends curl ca-certificates
openresty -V
openresty -t

# Basic check if the packaged command-line Lua runtime works
resty -e 'require "resty.core"; local json = require "cjson.safe"; assert(json.decode(json.encode({ok=true})).ok); assert(ngx.re.match("debian-13", [[^debian-\d+$]], "jo")); assert(jit); print("LuaJIT, Lua libraries and PCRE2: OK")'
opm --help
restydoc -h
ssl=/usr/local/openresty/openssl3/bin/openssl
"$ssl" version
"$ssl" list -providers -provider legacy | grep 'OpenSSL Legacy Provider' > /dev/null

# Installation must enable the systemd service, so systemd started it at boot.
systemd-analyze verify /lib/systemd/system/openresty.service
systemctl is-enabled openresty
systemctl is-active openresty
# set -e ignores a negated command, so wrap the negation in a function.
service_stopped() { ! systemctl is-active --quiet openresty; }
welcome() {
    curl --fail --silent --show-error --retry 10 --retry-connrefused \
        http://127.0.0.1/ | grep -i openresty > /dev/null
}
welcome
main_pid=$(systemctl show -p MainPID --value openresty)
systemctl reload openresty
test "$(systemctl show -p MainPID --value openresty)" = "$main_pid"
welcome
systemctl restart openresty
systemctl is-active openresty
welcome
systemctl stop openresty
service_stopped
systemctl start openresty
welcome

work=$(mktemp -d)
chmod 755 "$work"
mkdir "$work/logs"
cleanup() {
    status=$?
    if [ -f "$work/nginx.pid" ]; then
        openresty -p "$work/" -c nginx.conf -s quit || true
    fi
    if [ "$status" -ne 0 ]; then
        cat "$work/error.log" 2>/dev/null || true
    fi
    return "$status"
}
trap cleanup EXIT
"$ssl" req -x509 -newkey rsa:2048 -nodes -days 1 \
    -config /etc/ssl/openssl.cnf -subj /CN=localhost \
    -addext subjectAltName=DNS:localhost \
    -keyout "$work/key.pem" -out "$work/cert.pem"
cat > "$work/nginx.conf" <<'NGINX'
worker_processes 1;
pid nginx.pid;
error_log error.log notice;
events { worker_connections 64; }
http {
    access_log off;
    lua_shared_dict smoke 1m;
    gzip on;
    gzip_min_length 20;
    gzip_types text/plain;
    server {
        listen 127.0.0.1:18080;
        listen 127.0.0.1:18443 ssl;
        server_name localhost;
        ssl_certificate cert.pem;
        ssl_certificate_key key.pem;
        # Offer the ML-KEM hybrid key agreement of OpenSSL 3.5, with X25519 for
        # clients without it (such as curl on older releases).
        ssl_ecdh_curve X25519MLKEM768:X25519;
        location /lua {
            default_type text/plain;
            content_by_lua_block {
                local m = assert(ngx.re.match("debian-42", [[^(\w+)-(\d+)$]], "jo"))
                assert(m[1] == "debian" and m[2] == "42")
                assert(ngx.shared.smoke:set("ok", true))
                assert(ngx.shared.smoke:get("ok"))
                ngx.say("lua-pcre2-shared-dict-ok")
            }
        }
        location /gzip {
            default_type text/plain;
            content_by_lua_block { ngx.print(string.rep("openresty", 1024)) }
        }
        location /generation { return 200 "before"; }
        location /kem { return 200 "$ssl_curve"; }
    }
}
NGINX
openresty -p "$work/" -c nginx.conf -t
openresty -p "$work/" -c nginx.conf

fetch() { curl --fail --silent --show-error --max-time 10 "$@"; }

test "$(fetch http://127.0.0.1:18080/lua)" = lua-pcre2-shared-dict-ok
test "$(fetch --cacert "$work/cert.pem" --resolve localhost:18443:127.0.0.1 \
    https://localhost:18443/lua)" = lua-pcre2-shared-dict-ok

# Post-quantum key agreement: a client offering only X25519MLKEM768 must
# connect, and nginx must report that group as the negotiated one.
kem=$(printf 'GET /kem HTTP/1.0\r\nHost: localhost\r\n\r\n' |
    "$ssl" s_client -quiet -connect 127.0.0.1:18443 -servername localhost \
        -groups X25519MLKEM768 -CAfile "$work/cert.pem" -verify_return_error \
        2>/dev/null | tail -n 1)
test "$kem" = X25519MLKEM768

fetch --compressed -D "$work/headers" http://127.0.0.1:18080/gzip > "$work/body"
grep -qi '^Content-Encoding: gzip' "$work/headers"
test "$(wc -c < "$work/body")" -eq 9216
master=$(cat "$work/nginx.pid")
sed -i 's/200 "before"/200 "after"/' "$work/nginx.conf"
openresty -p "$work/" -c nginx.conf -s reload
for _ in {1..50}; do
    [ "$(fetch http://127.0.0.1:18080/generation)" = after ] && break
    sleep 0.1
done
test "$(fetch http://127.0.0.1:18080/generation)" = after
test "$(cat "$work/nginx.pid")" = "$master"
openresty -p "$work/" -c nginx.conf -s quit
for _ in {1..50}; do
    [ ! -f "$work/nginx.pid" ] && break
    sleep 0.1
done
test ! -f "$work/nginx.pid"
if grep -E '\[(emerg|alert|crit)\]' "$work/error.log"; then
    exit 1
fi

# Also install every development/debug-symbol package and exercise the package
# lifecycle. Reinstallation must preserve an administrator's configuration.
apt-get install -y --no-install-recommends ./*.deb
conf=/usr/local/openresty/nginx/conf/nginx.conf
echo '# packaging integration test' >> "$conf"
apt-get install -y --reinstall --no-install-recommends ./openresty_*.deb
grep -q '^# packaging integration test$' "$conf"
openresty -t
packages=()
for package in ./*.deb; do
    packages+=("$(dpkg-deb -f "$package" Package)")
done
apt-get remove -y "${packages[@]}"

# Removal must stop the service and keep the administrator's configuration.
service_stopped
test -f "$conf"

# APT no longer knows removed local packages that have no conffiles; dpkg can
# purge the remaining configuration while ignoring those already gone.
dpkg --purge "${packages[@]}"
test ! -e "$conf"
test ! -e /etc/init.d/openresty
test ! -e /lib/systemd/system/openresty.service
test ! -e /etc/systemd/system/multi-user.target.wants/openresty.service
test -z "$(dpkg --audit)"
echo "PASS: $distro package installation, CLI, HTTP/Lua/PCRE2, TLS, ML-KEM, gzip, reload, shutdown, systemd service, reinstall, removal and purge"
