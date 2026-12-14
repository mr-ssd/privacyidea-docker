#!/bin/sh
#
# Input contract for the optional `tls` profile's proxy.
#
# Validates CADDY_HOST, CADDY_MODE and CADDY_EMAIL as whole values before the
# Caddyfile substitution runs, then hands the container over to Caddy. A missing
# or invalid value exits non-zero before a listener opens, and the diagnostic
# names the field and the reason only: it never echoes the rejected value and
# there is no recovery or retry path.
#
# Run with `sh caddy-guard.sh` on the host to exercise the refusals without a
# container; a valid input ends in the exec and needs Caddy.
set -e
export LC_ALL=C

refuse() {
	printf 'refused: %s: %s\n' "$1" "$2" >&2
	exit 1
}

# Delete every byte the field accepts and require nothing to remain. This is
# deliberately byte-wise and whole-value, so whitespace, tabs, CR, LF, other
# control characters, non-ASCII bytes, quotes, backticks and Caddyfile
# punctuation are refused without needing to enumerate them, and a trailing
# byte is not missed by a line-based check.
only_bytes() {
	left="$(printf '%s' "$2" | tr -d "$3" | wc -c)"
	[ "$left" -eq 0 ] || refuse "$1" "contains a byte outside $4"
}

# A whole DNS name: labels of 1-63 ASCII letters, digits or interior hyphens,
# never an IP literal, no empty label, at most the length the caller passes. The
# site name is bounded at 239, below the DNS maximum of 253, because the pinned
# proxy names its certificate-issuance lock issue_cert_<host>.lock and a file
# name stops at 255 bytes: a longer name starts, redirects, and never obtains a
# certificate. The mailbox's domain names no certificate lock, so it is held to
# the DNS maximum instead.
check_dns() {
	[ "$2" != "" ] || refuse "$1" "is empty"
	case "$2" in
		*[!0-9.]*) ;;
		*) refuse "$1" "is an IP literal" ;;
	esac
	[ "${#2}" -le "$3" ] || refuse "$1" "is longer than $3 characters"
	case "$2" in
		.*|*.|*..*) refuse "$1" "has an empty label" ;;
	esac
	set -f
	OLD_IFS="$IFS"
	IFS=.
	for label in $2; do
		[ "$label" != "" ] || refuse "$1" "has an empty label"
		[ "${#label}" -le 63 ] || refuse "$1" "has a label longer than 63 characters"
		case "$label" in
			-*|*-) refuse "$1" "has a label with a leading or trailing hyphen" ;;
		esac
	done
	IFS="$OLD_IFS"
	set +f
}

host="${CADDY_HOST:-}"
mode="${CADDY_MODE:-}"
mail="${CADDY_EMAIL:-}"

only_bytes CADDY_HOST "$host" 'A-Za-z0-9.-' 'letters, digits, dot and hyphen'
check_dns CADDY_HOST "$host" 239

case "$mode" in
	internal|acme|staging) ;;
	"") refuse CADDY_MODE "is unset" ;;
	*) refuse CADDY_MODE "must be internal, acme or staging" ;;
esac

if [ "$mode" = internal ]; then
	# The local-CA mode imports no snippet that substitutes an account address,
	# so an address in the file is removed rather than validated or passed on.
	unset CADDY_EMAIL
else
	[ "$mail" != "" ] || refuse CADDY_EMAIL "is required for a public mode"
	only_bytes CADDY_EMAIL "$mail" 'A-Za-z0-9._%+@-' 'letters, digits, dot, underscore, percent, plus, at and hyphen'
	case "$mail" in
		*@*@*) refuse CADDY_EMAIL "must contain exactly one @" ;;
		*@*) ;;
		*) refuse CADDY_EMAIL "must contain exactly one @" ;;
	esac
	mail_local="${mail%@*}"
	mail_domain="${mail#*@}"
	[ "$mail_local" != "" ] || refuse CADDY_EMAIL "has an empty local part"
	[ "$mail_domain" != "" ] || refuse CADDY_EMAIL "has an empty domain"
	case "$mail_local" in
		.*|*.|*..*) refuse CADDY_EMAIL "has an empty local part" ;;
	esac
	case "$mail_domain" in
		*.*) ;;
		*) refuse CADDY_EMAIL "has a domain without a dot" ;;
	esac
	check_dns CADDY_EMAIL "$mail_domain" 253
fi

exec caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
