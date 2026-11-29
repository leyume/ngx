#!/bin/sh
# Caddy-style config from env (or /etc/ngx/ngx.env, which overrides it):
#   SITES="example.com,www.example.com=app:3000  static.example.com=/srv/www"
# Entry: domain[,domain][/path]=target
#   target  /dir                           static files: SPA fallback to /index.html, dotfiles (.git, .env) hidden
#           host:port, http(s)://host[:port][/prefix]   reverse proxy; https upstreams are verified
#           https+insecure://host[:port]   same, without verifying the upstream's certificate
#           fastcgi://host:port/docroot    PHP: files from docroot, *.php to php-fpm (WordPress-style permalinks)
#           A /dir or docroot can carry %XX escapes for bytes SITES can't hold: "/srv/my%20site".
#   /path   only that exact request path (path* = prefix) goes to target, which must be a proxy;
#           the domain needs its own entry too. e.g. "app.test=/srv/app app.test/api*=api:8080"
# TLS: public domains get Let's Encrypt via nginx's ACME module (http-01); wildcards use DNS-01 via acme.sh,
#   needing DNS_PROVIDER (acme.sh name, e.g. dns_cf) + that provider's env vars (e.g. CF_Token).
#   Local domains (localhost, *.localhost, .test, .local, .internal, .home.arpa) and those in TLS_INTERNAL
#   ("a.dev b.dev", or "*" for all) get certificates from a local CA instead: offline, no DNS, wildcards too.
#   An entry mixing both kinds ("shop.com,shop.test=...") is served as two sites, one per kind.
#   LOCAL_CA_CERT + LOCAL_CA_KEY sign with your own CA (one browsers already trust); otherwise one is
#   generated in /var/cache/nginx/acme/local/ca.crt. LOCAL_CERT_DAYS (90) = leaf lifetime, renewed at 1/3 left.
# ACME_EMAIL, ACME_URL (default Let's Encrypt prod), ACME_CA (CA file for private ACME servers),
#   DNS_SLEEP (fixed propagation wait instead of acme.sh's public-DNS check)
# HTTPS_REDIRECT=off also serves sites on :80; HTTPS_PORT=8443 points the :80 redirect at that port.
# No SITES = no generated config; drop your own files in /etc/nginx/conf.d or /etc/nginx/templates instead.
#
# Modes: (none)     boot: build the config; if that fails, fall back to the last one that worked (or none),
#                    so nginx always starts. In a container, also starts --watch.
#        --apply    build, nginx -t, hot reload; on failure the running config is kept
#        --watch    --apply whenever ngx.env changes (checked every second), a 12h renewal pass,
#                   and a retry every 5 min while the last apply failed or had warnings
#        --health   container healthcheck: nginx alive and answering; restarts the watcher if it died
#        --generate internal: write the config from ngx.env, nothing else
# Every apply writes "<sha256 of ngx.env> ok" or "... error: <why>" to $NGX_STATUS (/etc/ngx/ngx.status),
# followed by one line per warning, so whatever wrote ngx.env can tell when and whether it took effect.
# Its last line, "features: ...", names what this version understands (pct = %-escaped roots), so a
# writer can tell whether it may use them.
set -eu
env_file=/etc/ngx/ngx.env
out=/etc/nginx/conf.d/sites.conf
state=/var/cache/nginx/acme
# The ACME module's state (account key, certificates) is written by nginx's workers, and nginx makes that
# directory theirs on every start, so it has one of its own: $state/module. The volume root and everything
# root reads back - acme.sh's config, the fallback config - stay root's, so a worker can't swap them out.
modstate=$state/module
own=$state/ngx  # root only
good=$own/last-good.conf  # on the state volume, so it survives the container being recreated
features="features: pct"
status=${NGX_STATUS:-/etc/ngx/ngx.status}
pidfile=/run/nginx.pid

envsum() { sha256sum "$env_file" 2>/dev/null | cut -d' ' -f1; }
report() { (umask 022; printf '%s\n' "$@" "$features" | sed '/^$/d' > "$status.tmp" && mv "$status.tmp" "$status") 2>/dev/null || true; }
acmesh() { /opt/acme.sh/acme.sh --home /opt/acme.sh --config-home "$state/dns" "$@"; }
# File sharing (Docker Desktop, Kiri) can keep a stale entry after ngx.env is replaced by a rename:
# it "exists" but can't be opened, sometimes for many seconds. Listing the directory refreshes it.
refresh() { for _ in "${env_file%/*}"/*; do :; done; }
nginx_up() { [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; }
# a root-owned directory nobody else can write: one that isn't (planted by a worker, or a symlink) is replaced
root_dir() {
    if [ -L "$1" ] || { [ -e "$1" ] && [ "$(stat -c %u "$1")" != 0 ]; }; then rm -rf "$1"; fi
    mkdir -p "$1"; chmod go-w "$1"
}
secure_state() {
    [ "$(id -u)" = 0 ] || { mkdir -p "$own" "$modstate"; return 0; }  # tests, rootless: nothing to guard
    mkdir -p "$state"; chown root "$state"; chmod 755 "$state"
    for d in "$own" "$state/dns" "$state/certs" "$state/local"; do root_dir "$d"; done
    rm -f "$state/last-good.conf"  # where it used to be, writable by workers: never trusted again
    if [ -L "$modstate" ] || [ ! -d "$modstate" ]; then
        rm -f "$modstate"; mkdir -m 700 "$modstate"
        # the module used to keep its files in $state itself: move them over once, so nothing is re-ordered
        find "$state" -maxdepth 1 -type f -exec mv {} "$modstate"/ \;
        chown -R nginx "$modstate" 2>/dev/null || :
    fi
}

# Returns 0 = applied, 3 = applied with warnings, 1 = rejected (previous config kept).
apply() {  # $1: reload | boot
    # Read ngx.env once: the checksum we report and the config we build come from the same bytes,
    # even if the file changes (or is caught half-written) while we work.
    secure_state
    snap=$(mktemp)
    refresh
    if [ -e "$env_file" ]; then
        if ! cat "$env_file" > "$snap" 2>/dev/null; then  # never build from a file we couldn't read
            rm -f "$snap"; echo "40-sites.sh: can't read $env_file; config unchanged" >&2; return 1
        fi
        sum=$(sha256sum < "$snap" | cut -d' ' -f1)
    else sum=; fi
    cp -p "$out" "$out.prev" 2>/dev/null || rm -f "$out.prev"
    if log=$(NGX_ENV_SNAPSHOT=$snap "$0" --generate 2>&1 && nginx -t 2>&1 && { [ "$1" = boot ] || nginx -s reload 2>&1; }); then
        rm -f "$snap"
        rm -f "$out.prev"
        if [ -f "$out" ]; then cp -p "$out" "$good"; else rm -f "$good"; fi
        warn=$(echo "$log" | sed -n 's/^40-sites.sh: warning: //p')
        report "$sum ok" "$warn"
        echo "$log" | grep '^40-sites.sh' || :
        [ -z "$warn" ] || return 3
        return 0
    fi
    rm -f "$snap"
    why=$(echo "$log" | grep -v -e '^40-sites.sh: wrote' -e 'syntax is ok$' -e 'is successful$' | tr '\n' ' ')
    if [ -f "$out.prev" ]; then mv "$out.prev" "$out"
    elif [ -f "$good" ]; then cp -p "$good" "$out"  # boot: the last config that worked
    else rm -f "$out"; fi  # a rejected first config, with nothing to go back to: never left for a restart
    # never leave nginx unable to start: an unusable fallback is dropped, nginx then serves no sites
    [ "$1" != boot ] || nginx -t >/dev/null 2>&1 || rm -f "$out"
    report "$sum error: $why"
    echo "40-sites.sh: not applied, serving the previous config: $why" >&2
    return 1
}

case ${1:-} in
--apply)
    # one apply at a time (native: the path unit and `systemctl reload` can overlap)
    # in /run, which only root can write: a lock in /tmp could be held by any user
    if [ -w /run ]; then exec 9>/run/ngx-apply.lock; else exec 9>"${TMPDIR:-/tmp}/ngx-apply.lock"; fi
    if command -v flock >/dev/null; then flock 9; fi
    rc=0; apply reload || rc=$?
    # systemd's path unit ignores a change made while this ran: pick it up now (a few times at most)
    i=0
    while [ $i -lt 5 ] && [ -n "$sum" ] && [ "$(envsum)" != "$sum" ]; do
        i=$((i + 1)); rc=0; apply reload || rc=$?
    done
    exit $rc ;;
--watch)
    # Polls every 0.1s: inotify never sees writes made through Docker Desktop's or Kiri's file sharing.
    # A poll only compares the file's mtime with a stamp holding the last one seen (one stat, no
    # subprocess); the contents are read when that moved, and once a second regardless: busybox's -nt
    # compares whole seconds, and file sharing can report a stale mtime. Changes come in bursts, so for
    # 2s after one every poll reads again: a second change in the same second isn't left waiting. Reading every poll cost ~1.5%
    # of a core for a 3 KB ngx.env (`read` takes it a byte per syscall).
    until nginx_up; do sleep 0.1; done  # a reload before nginx runs would fail and lose the change
    # One `read` of the whole file: a redirection that fails on a compound command (a while loop)
    # kills a non-interactive shell, and file sharing briefly shows a renamed file as missing.
    readenv() {
        c=; IFS= read -r -d '' c 2>/dev/null < "$env_file" || :
        [ -n "$c" ] || { refresh; IFS= read -r -d '' c 2>/dev/null < "$env_file" || :; }
    }
    # nap = sleep without starting a process: `read -t` on a pipe nobody writes to
    fifo=$(mktemp -u); mkfifo "$fifo"; exec 8<>"$fifo"; rm -f "$fifo"
    nap() { read -t "$1" _ <&8 || :; }
    stamp=$(mktemp); touch -r "$env_file" "$stamp" 2>/dev/null || :
    readenv; seen=$c pending= hot=0
    rc=${3:-0}  # how the boot apply went
    if [ "$(envsum)" != "${2:-}" ]; then rc=0; "$0" --apply || rc=$?; fi  # changed while booting ("" = always catch up)
    ticks=0 period=432000  # 0.1s ticks: 12h
    [ "$rc" = 0 ] || period=3000  # a failed or partial boot is retried like any other apply
    while nap 0.1; do
        ticks=$((ticks + 1))
        if [ "$env_file" -nt "$stamp" ]; then
            touch -r "$env_file" "$stamp" 2>/dev/null || :; hot=20
        elif [ -z "$pending" ] && [ $hot = 0 ] && [ $((ticks % 10)) != 0 ] && [ $ticks -lt $period ]; then
            continue
        fi
        [ $hot = 0 ] || hot=$((hot - 1))
        pending=; readenv
        # an empty read (file missing, or caught mid-replace) is never a change: it would remove every site.
        # The periodic pass still runs: it renews certificates from the last config read.
        if [ -z "$c" ] && [ -n "$seen" ]; then
            [ $ticks -ge $period ] || continue
            c=$seen
        fi
        if [ "$c" != "$seen" ]; then
            hot=20
            # a file still being written reads differently a moment later: wait until it holds still
            held=$c; nap 0.03; readenv; [ "$c" = "$held" ] || { pending=1; continue; }  # read again next poll
        elif [ $ticks -lt $period ]; then continue
        fi
        [ $ticks -lt 432000 ] || [ ! -d "$state/dns" ] || acmesh --cron >/dev/null || :  # wildcard renewals
        seen=$c; ticks=0
        rc=0; "$0" --apply || rc=$?  # also renews local certificates nearing expiry
        period=432000; [ $rc = 0 ] || period=3000  # retry failures and warnings every 5 min
    done ;;
--health)
    nginx_up || { echo "nginx is not running"; exit 1; }
    # with no sites (none configured yet, or a broken first config) nothing listens, and that's fine
    [ ! -f "$out" ] || curl -s -o /dev/null --max-time 5 http://127.0.0.1/ || { echo "nginx is not answering on :80"; exit 1; }
    if [ "${NGX_RENEW_LOOP:-1}" = 1 ] && ! pgrep -f '40-sites.sh --watch' >/dev/null; then
        # the watcher keeps config changes and renewals flowing: bring it back, catching up on what it missed
        setsid "$0" --watch "" </dev/null >/proc/1/fd/1 2>&1 &
        echo "40-sites.sh: watcher was not running; restarted" | tee /proc/1/fd/1
    fi
    exit 0 ;;
--generate) ;;
"")
    if [ "${NGX_RENEW_LOOP:-1}" = 1 ]; then  # container boot
        rm -f "$pidfile"  # a stale one from before a restart would make the watcher start too early
        boot=$(envsum)
        rc=0; apply boot || rc=$?
        "$0" --watch "$boot" "$rc" &
    else
        apply boot || :  # native ExecStartPre: same fallback, systemd runs the renewals and reloads
    fi
    exit 0 ;;
*) echo "usage: 40-sites.sh [--apply|--watch|--health]" >&2; exit 2 ;;
esac

# --generate: everything below reads ngx.env and writes $out, nothing else
src=${NGX_ENV_SNAPSHOT:-$env_file}
if [ -s "$src" ]; then set -a; . "$src"; set +a; fi
if [ -z "${SITES:-}" ]; then  # SITES removed -> drop the old generated config too
    rm -f "$out"; exit 0
fi
set -f  # no globbing while splitting SITES
# docker entrypoint exports NGINX_LOCAL_RESOLVERS; natively, read resolv.conf (IPv6 needs [brackets])
: "${NGINX_LOCAL_RESOLVERS:=$(awk '/^nameserver/ { print ($2 ~ ":") ? "[" $2 "]" : $2 }' /etc/resolv.conf | xargs)}"
certs=$state/certs local=$state/local
mkdir -p "$certs" "$local"
now=$(date +%s)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
: > "$tmp/ups"; : > "$tmp/servers"; : > "$tmp/hosts"
wildcard= public= ups= cabundle=
days=${LOCAL_CERT_DAYS:-90}
# kernel TLS (`ssl_conf_command Options KTLS`) is an OpenSSL 3 option: 1.1.1 (RHEL 8, Debian 11) rejects
# the whole config over it
ktls=; nginx -V 2>&1 | grep -Eq 'OpenSSL ([3-9]|[1-9][0-9])\.' && ktls=1
for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
    if [ -f "$f" ]; then cabundle=$f; break; fi
done

die() { echo "40-sites.sh: $*" >&2; exit 1; }
warn() { echo "40-sites.sh: warning: $*" >&2; }

is_local() {
    case $1 in localhost|*.localhost|*.test|*.local|*.internal|*.home.arpa) return 0 ;; esac
    case " ${TLS_INTERNAL:-} " in *" * "*|*" $1 "*) return 0 ;; esac
    return 1
}

# DNS-01 needs no running web server, so the first issue happens here, before nginx starts.
issue_dns() {
    : "${DNS_PROVIDER:?wildcard in SITES needs DNS_PROVIDER, e.g. dns_cf (see acme.sh dnsapi wiki)}"
    set --
    for d in $domains; do set -- "$@" -d "$d"; done
    rc=0
    ACCOUNT_EMAIL=${ACME_EMAIL:-} acmesh --issue --dns "$DNS_PROVIDER" "$@" \
        --server "${ACME_URL:-letsencrypt}" ${ACME_CA:+--ca-bundle "$ACME_CA"} ${DNS_SLEEP:+--dnssleep "$DNS_SLEEP"} || rc=$?
    [ $rc = 0 ] || [ $rc = 2 ] || return 1  # 2 = not due yet
    # installed already and nothing new: installing again would reload nginx on every apply
    [ $rc = 0 ] || [ ! -f "$certs/$first.crt" ] || [ ! -f "$certs/$first.key" ] || return 0
    acmesh --install-cert -d "$first" --key-file "$certs/$first.key" --fullchain-file "$certs/$first.crt" \
        --reloadcmd 'nginx -s reload 2>/dev/null || true'
}

# Local CA leaf for the entry's domains, reissued when missing, renamed, older than the CA, or 1/3 from expiry.
local_cert() {
    ca=${LOCAL_CA_CERT:-$local/ca.crt} cakey=${LOCAL_CA_KEY:-$local/ca.key}
    if [ ! -f "$cakey" ]; then
        # never generate over a CA certificate of the user's own
        [ -z "${LOCAL_CA_KEY:-}${LOCAL_CA_CERT:-}" ] || die "local CA key $cakey not found (LOCAL_CA_CERT and LOCAL_CA_KEY go together)"
        (umask 077; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
            -subj "/CN=ngx local CA" -addext basicConstraints=critical,CA:TRUE \
            -addext keyUsage=critical,keyCertSign,cRLSign -keyout "$cakey" -out "$ca" 2>"$tmp/err") \
            || die "could not create the local CA: $(cat "$tmp/err")"
        chmod 644 "$ca"
        echo "40-sites.sh: created local CA $ca; trust it to avoid browser warnings" >&2
    fi
    leaf=$local/$file names=
    [ ! -f "$leaf.names" ] || read -r names < "$leaf.names"
    if [ -f "$leaf.crt" ] && [ "$names" = "$domains" ] && [ "$ca" -ot "$leaf.crt" ]; then
        # due at 1/3 of its own lifetime left, from the dates recorded when it was issued (so changing
        # LOCAL_CERT_DAYS or restoring files without their mtimes never pushes renewal past expiry);
        # a leaf from before those were recorded asks openssl once
        if [ -f "$leaf.life" ]; then
            read -r issued expires < "$leaf.life"
            [ "$now" -ge $((expires - (expires - issued) / 3)) ] || return 0
        elif openssl x509 -checkend $((days * 86400 / 3)) -noout -in "$leaf.crt" >/dev/null 2>&1; then
            return 0
        fi
    fi
    san=; for d in $domains; do san="$san${san:+,}DNS:$d"; done
    printf '%s\n' "subjectAltName=$san" extendedKeyUsage=serverAuth keyUsage=critical,digitalSignature \
        basicConstraints=critical,CA:FALSE authorityKeyIdentifier=keyid subjectKeyIdentifier=hash > "$tmp/ext"
    # a CN holds at most 64 bytes; the names that matter are in the SAN
    cn=$first; [ ${#cn} -le 64 ] || cn="ngx local site"
    (umask 077; openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$cn" \
        -keyout "$tmp/key" -out "$tmp/csr" 2>"$tmp/err") || die "could not make a key for $first: $(cat "$tmp/err")"
    openssl x509 -req -in "$tmp/csr" -CA "$ca" -CAkey "$cakey" -set_serial "0x$(openssl rand -hex 16)" \
        -days "$days" -extfile "$tmp/ext" -out "$tmp/crt" 2>"$tmp/err" || die "local CA could not sign $first: $(cat "$tmp/err")"
    # ponytail: always append the signer; clients ignore a root in the chain, and an intermediate is needed
    cat "$tmp/crt" "$ca" > "$leaf.crt.new"
    mv "$tmp/key" "$leaf.key"; mv "$leaf.crt.new" "$leaf.crt"; echo "$domains" > "$leaf.names"
    echo "$now $((now + days * 86400))" > "$leaf.life"
}

# "server" argument for host:port. nginx's `resolve` asks only DNS (the resolver below), never
# /etc/hosts, so a name that lives there - host.docker.internal from --add-host, localhost - would
# never resolve: it is pinned to its address instead. Everything else re-resolves at runtime.
hosts_file=${NGX_HOSTS_FILE:-/etc/hosts}
server_arg() {
    h=${1%:*} p=${1##*:}
    case $h in \[*|*[!0-9.]*) ;; *) echo "$1 resolve"; return ;; esac  # IPv4 literal
    case $h in \[*) echo "$1"; return ;; esac  # IPv6 literal
    ip=$(awk -v h="$h" '$1 !~ /^#/ { for (i = 2; i <= NF; i++) if ($i == h) { print $1; exit } }' "$hosts_file" 2>/dev/null)
    case $ip in
        "") echo "$1 resolve" ;;
        *:*) echo "[$ip]:$p" ;;
        *) echo "$ip:$p" ;;
    esac
}

# Sets $up to the upstream block for kind (h http, s https, v https verified, f fastcgi) + host:port,
# adding it the first time ($new=1). One block per target, named after it: entries sharing a backend
# (xdev's deploy path on every host) share its zone and keepalive pool, and the names don't shift when
# other entries come and go. The kind is in the name because the Host map below is keyed on it.
upstream() {
    up=$1_$(printf '%s' "$2" | tr -c 'A-Za-z0-9' _) new=
    case " $ups " in *" $up "*) return ;; esac
    ups="$ups $up" new=1
    echo "upstream $up { zone $up 64k; server $(server_arg "$2"); keepalive $3; }" >> "$tmp/ups"
}

# Sets $loc for a proxy target and adds its upstream (re-resolved at runtime, so nginx boots
# even when the app is down, and keeps backend connections alive).
proxy_loc() {
    case $1 in
        https+insecure://*) scheme=https port=443 verify= ;;
        https://*)          scheme=https port=443 verify=1 ;;
        *)                  scheme=http port=80 verify= ;;
    esac
    hp=${1#*://} path=
    case $hp in */*) path=/${hp#*/}; hp=${hp%%/*} ;; esac
    case $hp in *:*) ;; *) hp=$hp:$port ;; esac
    kind=h; [ $scheme = http ] || kind=s; [ -z "$verify" ] || kind=v
    upstream "$kind" "$hp" 32
    # a /prefix goes in front of the whole original URI (Caddy's `rewrite * /prefix{uri}`)
    path=${path%/}
    loc="proxy_pass $scheme://$up${path:+$path\$request_uri};"
    if [ $scheme = https ]; then loc="$loc proxy_ssl_server_name on; proxy_ssl_name ${hp%:*};"; fi
    if [ -n "$verify" ]; then
        # another server (an origin with a public certificate) knows itself by its own name, not by ours:
        # sending it the client's Host gets a 404, a redirect, or a loop back to us. The map below sends
        # this upstream its own name; container upstreams (and https+insecure ones) keep the client's.
        [ -z "$new" ] || echo "    $up ${hp%:*};" >> "$tmp/hosts"
        loc="$loc proxy_ssl_verify on; proxy_ssl_verify_depth 4; proxy_ssl_trusted_certificate ${cabundle:?no CA bundle to verify https upstreams};"
    fi
}

bad=$(printf '%s\n' $SITES | grep -Ev '^[A-Za-z0-9.,*-]+(/[A-Za-z0-9._~/-]*\*?)?=[A-Za-z0-9._:/+~%-]+$' | head -1 || :)
[ -z "$bad" ] || die "bad SITES entry '$bad' (want domain[,domain][/path]=target)"

# %XX -> the byte, for root paths; a root nginx can't hold in quotes ($ " \ or a control byte) is refused
unpct() {
    case $1 in *%*) ;; *) printf '%s' "$1"; return ;; esac
    printf '%s' "$1" | LC_ALL=C awk 'BEGIN { for (i = 1; i < 256; i++) hex[sprintf("%02X", i)] = i }
        { s = $0; o = ""
          while ((i = index(s, "%")) > 0) {
              h = toupper(substr(s, i + 1, 2)); o = o substr(s, 1, i - 1)
              if (h in hex) { o = o sprintf("%c", hex[h]); s = substr(s, i + 3) } else { o = o "%"; s = substr(s, i + 1) }
          }
          printf "%s", o s }'
}
root_of() {
    r=$(unpct "$1")
    case $r in *[\"\\\$]*|*[[:cntrl:]]*) die "'$site': root '$r' has a character nginx can't take (\" \\ \$ or a control byte)" ;; esac
    printf '%s' "$r"
}

# An entry naming both local and public domains gets two server blocks: each kind has its own certificate
# (local CA vs ACME), and one order can't cover both. Path entries still find their domain's block.
split=
for site in $SITES; do
    key=${site%%=*} target=${site#*=}
    case $key in
        */*) split="$split $site"; continue ;;  # a path entry: attaches by domain
        *,*) ;;
        *) split="$split $site"; continue ;;
    esac
    lk= pk=
    IFS=,; for d in $key; do if is_local "$d"; then lk="$lk${lk:+,}$d"; else pk="$pk${pk:+,}$d"; fi; done
    IFS=' 	
'
    if [ -n "$lk" ] && [ -n "$pk" ]; then split="$split $pk=$target $lk=$target"; else split="$split $site"; fi
done
SITES=${split# }

# path entries first: their locations go into the server block of the domain's own entry
for site in $SITES; do
    key=${site%%=*} target=${site#*=}
    case $key in */*) ;; *) continue ;; esac
    first=${key%%[,/]*} at=/${key#*/}
    case $target in /*|fastcgi://*) die "'$site': a /path entry needs a proxy target" ;; esac
    proxy_loc "$target"
    case $at in
        *\*) echo "    location ^~ ${at%\*} { $loc }" ;;
        *)   echo "    location = $at { $loc }" ;;
    esac >> "$tmp/loc.$first"
done

redirect="https://\$host\$request_uri"
[ "${HTTPS_PORT:-443}" = 443 ] || redirect="https://\$host:$HTTPS_PORT\$request_uri"
# IPv6 too, when the host has it: a site with an AAAA record is otherwise unreachable over IPv6, and
# Let's Encrypt validates over IPv6 when it can. Same check as the official image's
# 10-listen-on-ipv6-by-default.sh; IPV6=off skips it.
v6=; [ "${IPV6:-on}" = off ] || [ ! -f /proc/net/if_inet6 ] || v6=1
six() { [ -z "$v6" ] || printf '%s' "$*"; }  # "$(six 'listen [::]:443 ssl;')" = that line, or nothing
plain=; [ "${HTTPS_REDIRECT:-on}" != off ] || plain="listen 80;$(six ' listen [::]:80;')"
hide='location ~ /\.(?!well-known(/|$)) { return 404; }  # .git, .env, ...: 404 tells a scanner less than 403'
# /dir -> /dir/ when it holds an index file (as Caddy does), so the page's relative links resolve.
# Server level on purpose: an `if` inside a location turns off that location's try_files.
slash() { echo 'set $dir_index ""; if ($uri !~ /$) { set $dir_index $request_filename/'"$1"'; } if (-f $dir_index) { return 308 $uri/$is_args$args; }'; }
slash_html=$(slash index.html) slash_php=$(slash index.php)

for site in $SITES; do
    key=${site%%=*} target=${site#*=}
    case $key in */*) continue ;; esac
    first=${key%%,*}
    IFS=,; set -- $key; IFS=' 	
'; domains="$*"  # a,b -> "a b" without a subprocess
    case $first in \**) file=_${first#\*} ;; *) file=$first ;; esac
    case $target in
        /*) body="root \"$(root_of "$target")\";
    $slash_html
    $hide
    # an address with no file: the site's own 404.html, with a 404 status, when it has one (a static site);
    # otherwise index.html, so a single-page app routes it. return in an if is the safe use of if
    error_page 404 /404.html;
    location / { try_files \$uri \$uri/ @missing; }
    location @missing { if (-f \$document_root/404.html) { return 404; } try_files /index.html =404; }" ;;
        fastcgi://*)
            hp=${target#fastcgi://}; root=/${hp#*/}; hp=${hp%%/*}
            case $root in /|"/$hp") die "'$site': fastcgi target needs a docroot, e.g. fastcgi://php:9000/var/www" ;; esac
            root=$(root_of "$root")
            upstream f "$hp" 8
            body="root \"$root\";
    index index.php index.html;
    $slash_php
    $hide
    location / { try_files \$uri \$uri/ /index.php\$is_args\$args; }
    location ~ [^/]\.php(/|\$) {
        fastcgi_split_path_info ^(.+?\.php)(/.*)\$;
        set \$path_info \$fastcgi_path_info;  # try_files clears it
        try_files \$fastcgi_script_name =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$path_info;
        fastcgi_buffer_size 64k;
        fastcgi_buffers 16 16k;
        fastcgi_read_timeout 1h;
        fastcgi_keep_conn on;
        fastcgi_pass $up;
    }" ;;
        *) proxy_loc "$target"; body="location / { $loc }" ;;
    esac
    skip=
    # HSTS pins a name to https for a year: not for local names (a dev domain shared by many tools)
    # nor when plain http is served on purpose
    hsts='add_header Strict-Transport-Security "max-age=31536000" always;'
    if is_local "$first" || [ -n "$plain" ]; then hsts=; fi
    if is_local "$first"; then
        local_cert
        tls="ssl_certificate $local/$file.crt;
    ssl_certificate_key $local/$file.key;"
    else
        case $key in
            *\**) wildcard=1
                 # A DNS provider outage must not block every other site's change: keep serving the
                 # certificate we have, or leave just this site out until a retry succeeds.
                 if ! issue_dns >&2; then  # stdout is the conf file
                     if [ -f "$certs/$first.crt" ]; then warn "DNS-01 for $domains failed; serving its existing certificate"
                     else warn "DNS-01 for $domains failed; site left out until a retry succeeds"; skip=1; fi
                 fi
                 tls="ssl_certificate $certs/$first.crt;
    ssl_certificate_key $certs/$first.key;" ;;
            *)   public=$((${public:-0} + 1))  # counted: sizes the module's shared zone below
                 tls="acme_certificate main;
    ssl_certificate \$acme_certificate;
    ssl_certificate_key \$acme_certificate_key;
    ssl_certificate_cache max=2;" ;;
        esac
    fi
    paths=
    for d in $domains; do
        [ -f "$tmp/loc.$d" ] || continue
        paths="$paths$(cat "$tmp/loc.$d")
"
        rm "$tmp/loc.$d"
    done
    [ -z "$skip" ] || continue
cat >> "$tmp/servers" <<EOF

server {
    listen 443 ssl;
    listen 443 quic;
    $(six 'listen [::]:443 ssl;
    listen [::]:443 quic;')
    $plain
    http2 on;
    server_name $domains;

    $tls

    $hsts
    add_header Alt-Svc 'h3=":${HTTPS_PORT:-443}"; ma=86400' always;

$paths    $body
}
EOF
done
# a path whose domain has no entry of its own has no server block to go in: one such entry must not
# hold every other site's change back, so it is left out with a warning
left=$(ls "$tmp" | sed -n 's/^loc\.//p' | xargs)
[ -z "$left" ] || warn "path entries for $left have no site entry of their own; left out"

{
echo "resolver ${NGINX_LOCAL_RESOLVERS:?no resolver found} valid=30s;"
echo "resolver_timeout 5s;"
zone=1024; while [ "$zone" -lt $(( ${public:-0} * 32 )) ]; do zone=$((zone * 2)); done
[ -z "$public" ] || cat <<EOF

acme_issuer main {
    uri ${ACME_URL:-https://acme-v02.api.letsencrypt.org/directory};
    state_path $modstate;
    accept_terms_of_service;
${ACME_EMAIL:+    contact $ACME_EMAIL;}
${ACME_CA:+    ssl_trusted_certificate $ACME_CA;}
}
# Every certificate and key lives in this zone. The module's 256k default holds ~50 ECDSA keys and,
# once full, fails each new one ("ngx_slab_alloc() failed: no memory") into handshakes that load
# no certificate, with workers spinning on the retries. 32k per site is ~6x what one needs, rounded up
# to a power of two from 1m: a resized zone starts empty on reload, so it should rarely change size.
acme_shared_zone zone=ngx_acme_shared:${ACME_SHARED_ZONE:-${zone}k};
EOF
# kernel TLS: lets sendfile work over HTTPS. Needs `modprobe tls` on the host; silently falls back otherwise.
[ -z "$ktls" ] || printf '\nssl_conf_command Options KTLS;\n'
cat <<'EOF'

server_tokens off;
absolute_redirect off;  # relative Location headers stay right behind remapped ports

# skip open()/stat() per static request; 10s revalidation so deploys show up quickly
open_file_cache max=10000 inactive=60s;
open_file_cache_valid 10s;
# TLS resumption across workers (returning visitors skip the full handshake)
ssl_session_cache shared:SSL:10m;
ssl_session_timeout 1d;
gzip on;
gzip_vary on;
gzip_proxied any;
gzip_types text/plain text/css text/xml application/json application/javascript application/xml image/svg+xml;

# Caddy-like proxy defaults: no upload limit, long requests and idle websockets survive,
# responses stream (SSE) instead of buffering, big cookie/JWT headers fit.
client_max_body_size 0;
large_client_header_buffers 4 32k;
proxy_connect_timeout 5s;  # a dead backend fails fast instead of hanging for nginx's default 60s
proxy_read_timeout 1h;
proxy_send_timeout 1h;
proxy_buffering off;
proxy_buffer_size 64k;
proxy_buffers 16 16k;  # with 64k above, so nginx accepts the busy-buffers default
proxy_http_version 1.1;
proxy_set_header Host $ngx_proxy_host;  # the client's, except for https origins (map below)
# The client's host as it asked for it. HTTP/3 has no Host header, only :authority, so $http_host is
# empty there and an upstream would get no Host at all (and refuse Origin checks, or route wrongly);
# $host falls back to :authority. HTTP/1.1 and HTTP/2 keep $http_host, port included.
map $http_host $ngx_client_host { "" $host; default $http_host; }
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For $remote_addr;  # replace, not append: a client-sent X-Forwarded-For is spoofable
proxy_set_header X-Forwarded-Proto $scheme;
proxy_set_header X-Forwarded-Host $ngx_client_host;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection $connection_upgrade;
map $http_upgrade $connection_upgrade { default upgrade; '' ''; }  # '' = no header, so backend keepalive works

EOF
cat <<EOF

# unknown hostnames: drop the TLS handshake instead of leaking a cert
server {
    listen 443 ssl default_server;
    listen 443 quic reuseport default_server;
    $(six 'listen [::]:443 ssl default_server;
    listen [::]:443 quic reuseport default_server;')
    ssl_reject_handshake on;
}
EOF
cat <<EOF

# :80 -> https (ACME http-01 challenges are answered by the module before this)
server {
    listen 80 default_server;
    $(six 'listen [::]:80 default_server;')
    location / { return 301 $redirect; }
}
EOF
echo
echo 'map $proxy_host $ngx_proxy_host {'
echo '    default $ngx_client_host;'
cat "$tmp/hosts"
echo '}'
cat "$tmp/ups" "$tmp/servers"
} > "$out.new"
mv "$out.new" "$out"
echo "40-sites.sh: wrote $out for: $SITES"
