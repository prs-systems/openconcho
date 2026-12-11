#!/bin/sh
# Regenerate the SPA's runtime config from the environment at container start.
# Lets one prebuilt image target any Honcho backend without a rebuild.
#   OPENCONCHO_DEFAULT_HONCHO_URL — absolute URL seeding the first instance, or empty.
#   OPENCONCHO_UPSTREAM_ALLOWLIST — optional comma-separated host globs (SSRF guard).
#   OPENCONCHO_SCOPED_HONCHO_{HOST,DIAL_HOST} — opt into the fixed HTTPS workspace view.
# Runs from /docker-entrypoint.d before nginx starts. Writes config.js to /tmp
# so the container works cleanly under a read-only root filesystem.
set -eu

logical=${OPENCONCHO_SCOPED_HONCHO_HOST:-}
dial=${OPENCONCHO_SCOPED_HONCHO_DIAL_HOST:-}
if [ "${OPENCONCHO_SCOPED_HONCHO_HOST+x}${OPENCONCHO_SCOPED_HONCHO_DIAL_HOST+x}" != "" ]; then
	# DNS names only. These values become nginx config/JavaScript, not paths or URLs.
	valid_dns() {
		[ "${#1}" -le 253 ] || return 1
		case "$1" in ''|*[!a-z0-9.-]*) return 1;; esac
		printf '%s\n' "$1" | LC_ALL=C grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
	}
	if ! valid_dns "$logical" || ! valid_dns "$dial"; then
		printf '%s\n' 'Scoped Honcho requires both logical and dial DNS names.' >&2
		exit 1
	fi
	envsubst '${OPENCONCHO_SCOPED_HONCHO_HOST} ${OPENCONCHO_SCOPED_HONCHO_DIAL_HOST}' \
		< /etc/openconcho/scoped-proxy.conf.template > /tmp/openconcho-proxy.conf
	printf 'window.__OPENCONCHO_SCOPED_HONCHO_ORIGIN__ = "https://%s";\n' "$logical" > /tmp/openconcho-config.js
else
	cp /etc/openconcho/dynamic-proxy.conf /tmp/openconcho-proxy.conf
	cat > /tmp/openconcho-config.js <<EOF
window.__OPENCONCHO_DEFAULT_HONCHO_URL__ = "${OPENCONCHO_DEFAULT_HONCHO_URL:-}";
EOF
fi

# Derive nginx's resolver from the container's own DNS so the runtime-variable
# proxy_pass resolves on BOTH user-defined networks (Docker embedded DNS at
# 127.0.0.11) and the default bridge (host nameservers from /etc/resolv.conf).
# Hardcoding 127.0.0.11 breaks `docker run` on the default bridge (no embedded DNS).
# IPv6 nameservers (e.g. Fly.io's fdaa::3) must be bracketed, or nginx reads the
# text after the last colon as a port and dies: [emerg] invalid port in resolver.
RESOLVERS=$(awk '/^nameserver/ { print ($2 ~ /:/) ? "[" $2 "]" : $2 }' /etc/resolv.conf | tr '\n' ' ' | sed 's/ *$//')
[ -z "$RESOLVERS" ] && RESOLVERS=127.0.0.11
# No ipv6=off here: IPv6-only upstreams (e.g. Fly.io .flycast) need AAAA answers.
printf 'resolver %s valid=10s;\n' "$RESOLVERS" > /etc/nginx/conf.d/00-resolver.conf

# The fixed route does not use or interpret the dynamic host allowlist.
[ -z "$logical" ] || exit 0

# Render the SSRF allowlist into an nginx map for $allow_upstream.
# Unset/empty OPENCONCHO_UPSTREAM_ALLOWLIST → open (default 1), fine for the
# localhost-bound default. Set it (comma-separated host globs) before exposing
# the proxy (e.g. behind a tunnel) to reject non-matching upstreams.
ALLOWLIST_CONF=/etc/nginx/conf.d/allowlist_map.conf
if [ -z "${OPENCONCHO_UPSTREAM_ALLOWLIST:-}" ]; then
	printf 'map $http_x_honcho_upstream $allow_upstream { default 1; }\n' > "$ALLOWLIST_CONF"
else
	{
		printf 'map $http_x_honcho_upstream $allow_upstream {\n'
		printf '    default 0;\n'
		IFS=','
		for host in $OPENCONCHO_UPSTREAM_ALLOWLIST; do
			host=$(printf '%s' "$host" | tr -d ' ')
			[ -z "$host" ] && continue
			esc=$(printf '%s' "$host" | sed -e 's/[.]/\\./g' -e 's#[*]#[^/]*#g')
			printf '    "~^https?://%s(:[0-9]+)?(/.*)?$" 1;\n' "$esc"
		done
		printf '}\n'
	} > "$ALLOWLIST_CONF"
fi
