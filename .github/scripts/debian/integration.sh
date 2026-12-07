#!/bin/bash
# Some simple integration tests to make sure our built packages actually work.
# See also Dockerfile.runtime and runtime-container.sh. The runtime packages of
# the image's variant (OPENRESTY_VARIANT) are already installed; OUTPUT is the
# directory of all built packages.
set -Eeuo pipefail
trap 'echo "FAIL at line $LINENO: $BASH_COMMAND" >&2' ERR

distro=$1
variant=$OPENRESTY_VARIANT

# shellcheck source=/dev/null
. /etc/os-release
test "$VERSION_CODENAME" = "$distro"
cd "$OUTPUT"

apt-get update
# ca-certificates brings the distribution's openssl command.
apt-get install -y --no-install-recommends curl ca-certificates

ldd /usr/local/openresty/nginx/sbin/nginx > /tmp/openresty.ldd
cat /tmp/openresty.ldd
if grep 'not found' /tmp/openresty.ldd; then
    exit 1
fi

# Everything that differs between the variants. Below this, the checks are
# the same for both.
case "$variant" in
main)
    # openresty and its companion packages, linked against OpenResty's own
    # zlib, PCRE2 and OpenSSL builds.
    server=openresty
    ssl=/usr/local/openresty/openssl3/bin/openssl
    for package in openresty-resty openresty-opm openresty-restydoc \
        openresty-zlib openresty-pcre2 openresty-openssl3; do
        dpkg-query -W -f '${Status}\n' "$package" | grep -Fx 'install ok installed'
    done
    grep -F '/usr/local/openresty/zlib/lib/libz.so.1' /tmp/openresty.ldd
    grep -F '/usr/local/openresty/pcre2/lib/libpcre2-8.so.0' /tmp/openresty.ldd
    grep -F '/usr/local/openresty/openssl3/lib/libssl.so.3' /tmp/openresty.ldd
    grep -F '/usr/local/openresty/openssl3/lib/libcrypto.so.3' /tmp/openresty.ldd

    # Basic check if the packaged command-line Lua runtime works
    resty -e 'require "resty.core"; local json = require "cjson.safe"; assert(json.decode(json.encode({ok=true})).ok); assert(ngx.re.match("debian-13", [[^debian-\d+$]], "jo")); assert(jit); print("LuaJIT, Lua libraries and PCRE2: OK")'
    opm --help
    restydoc -h
    ;;
distro-libs)
    # openresty-distro: only the server, linked against the distribution's
    # libraries.
    server=openresty-distro
    ssl=/usr/bin/openssl
    if grep -E '/usr/local/openresty/(zlib|pcre2|openssl3)/' /tmp/openresty.ldd; then
        echo "linked against OpenResty's builds of the libraries" >&2
        exit 1
    fi
    for lib in libz.so.1 libpcre2-8.so.0 libssl.so.3 libcrypto.so.3; do
        grep -E "$lib => /(usr/)?lib/" /tmp/openresty.ldd
    done
    openresty -V 2>&1 | grep -F "built with OpenSSL $("$ssl" version | awk '{print $2}')"
    ;;
*)
    echo "unknown variant: $variant" >&2
    exit 1
    ;;
esac

# Every built package that is installed is the version built for this release,
# and the server is one of them.
test -z "$(dpkg --audit)"
dpkg-query -W -f '${Status}\n' "$server" | grep -Fx 'install ok installed'
for package in ./*.deb; do
    name=$(dpkg-deb -f "$package" Package)
    version=$(dpkg-deb -f "$package" Version)
    [[ "$version" == *"~${distro}1" ]]
    installed=$(dpkg-query -W -f '${Status} ${Version}' "$name" 2>/dev/null || true)
    if [[ "$installed" == "install ok installed "* ]]; then
        test "$installed" = "install ok installed $version"
    fi
done

openresty -V
openresty -t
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
    lua_shared_dict sessions 1m;
    gzip on;
    gzip_min_length 20;
    gzip_types text/plain;
    # TLS session resumption through the Lua hooks, with a lookup that does
    # not yield: nginx keeps no session cache or tickets of its own.
    ssl_session_cache none;
    ssl_session_tickets off;
    ssl_session_store_by_lua_block {
        local session = require "ngx.ssl.session"
        assert(ngx.shared.sessions:set(session.get_session_id(),
                                       session.get_serialized_session()))
    }
    ssl_session_fetch_by_lua_block {
        local session = require "ngx.ssl.session"
        local data = ngx.shared.sessions:get(session.get_session_id())
        if data then
            assert(session.set_serialized_session(data))
        end
    }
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

# The client's five reconnections must all resume its first TLS 1.2 session.
sessions=$("$ssl" s_client -connect 127.0.0.1:18443 -servername localhost \
    -tls1_2 -no_ticket -reconnect < /dev/null 2>&1 || true)
test "$(grep -c '^Reused,' <<< "$sessions")" -eq 5

fetch --compressed -D "$work/headers" http://127.0.0.1:18080/gzip > "$work/body"
grep -qi '^Content-Encoding: gzip' "$work/headers"
test "$(wc -c < "$work/body")" -eq 9216
# The old workers still accept connections for a moment after a reload, so
# wait for them to exit before expecting the new configuration.
master=$(cat "$work/nginx.pid")
workers_of() { grep -l "^PPid:[[:space:]]*$1\$" /proc/[0-9]*/status 2> /dev/null |
    cut -d/ -f3 || true; }
old_workers=$(workers_of "$master")
test -n "$old_workers"
sed -i 's/200 "before"/200 "after"/' "$work/nginx.conf"
openresty -p "$work/" -c nginx.conf -s reload
old_workers_gone() {
    for pid in $old_workers; do
        [ ! -e "/proc/$pid" ] || return 1
    done
}
for _ in {1..100}; do
    old_workers_gone && break
    sleep 0.1
done
old_workers_gone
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
apt-get install -y --reinstall --no-install-recommends ./"$server"_*.deb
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
echo "PASS: $distro $variant package installation, CLI, HTTP/Lua/PCRE2, TLS, ML-KEM, session resumption, gzip, reload, shutdown, systemd service, reinstall, removal and purge"
