#!/usr/bin/env bash
# verify-dns.sh
# Checks the Route 53 routing policies and the CloudFront custom domain
# created in this project.
#
# Usage:
#   ./verify-dns.sh <command>
#   DOMAIN=lab.example.com CDN_DOMAIN=cdn.example.com ./verify-dns.sh all
#
# Commands:
#   simple      primary and secondary records (simple routing)
#   weighted    repeated queries against the weighted record (about 70/30)
#   latency     latency-based record
#   failover    failover record (changes to the secondary when the primary is unhealthy)
#   cdn         CloudFront custom domain: CNAME, HTTPS response, HTTP redirect
#   all         run every check above
#
# Environment variables:
#   DOMAIN       hosted zone used for the routing records (default: lab.example.com)
#   CDN_DOMAIN   custom domain attached to CloudFront     (default: cdn.example.com)
#   SAMPLES      number of queries for the weighted test  (default: 20)
#   RESOLVER     optional DNS resolver to use, e.g. 8.8.8.8
#
# Requires: dig (built into macOS; on Debian or Ubuntu: apt install dnsutils) and curl.

set -euo pipefail

DOMAIN="${DOMAIN:-lab.example.com}"
CDN_DOMAIN="${CDN_DOMAIN:-cdn.example.com}"
SAMPLES="${SAMPLES:-20}"
RESOLVER="${RESOLVER:-}"

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing required tool: $1" >&2; exit 1; }
}

heading() {
  printf '\n== %s ==\n' "$1"
}

# query <name> [record type]
query() {
  local name="$1" type="${2:-A}"
  if [[ -n "$RESOLVER" ]]; then
    dig "@${RESOLVER}" "$name" "$type" +short
  else
    dig "$name" "$type" +short
  fi
}

# Join the answer lines into one comma separated string.
answer() {
  local out
  out="$(query "$@" | paste -sd, -)"
  printf '%s' "${out:-no answer}"
}

check_simple() {
  heading "Simple routing"
  printf '%-10s -> %s\n' "primary"   "$(answer "primary.${DOMAIN}")"
  printf '%-10s -> %s\n' "secondary" "$(answer "secondary.${DOMAIN}")"
}

check_weighted() {
  heading "Weighted routing (${SAMPLES} queries, expect roughly 70/30)"
  # Ask a Route 53 name server directly. A normal resolver caches the answer
  # for the 60 second TTL, which hides the weighting in a short test.
  local ns
  ns="$(dig "$DOMAIN" NS +short | head -n 1)"
  for _ in $(seq 1 "$SAMPLES"); do
    if [[ -n "$ns" ]]; then
      dig "@${ns}" "weighted.${DOMAIN}" A +short
    else
      query "weighted.${DOMAIN}"
    fi
  done | sort | uniq -c | sort -rn
  [[ -n "$ns" ]] || echo "(zone name servers not found, used the normal resolver, so caching may skew the result)"
}

check_latency() {
  heading "Latency-based routing"
  printf 'latency    -> %s\n' "$(answer "latency.${DOMAIN}")"
  echo "From Asia you should get the Mumbai IP, from North America the N. Virginia IP."
}

check_failover() {
  heading "Failover routing"
  printf 'app        -> %s\n' "$(answer "app.${DOMAIN}")"
  echo "Primary healthy: Mumbai IP. After Nginx is stopped on Mumbai and its health"
  echo "check turns Unhealthy: N. Virginia IP (allow for the 60 second TTL)."
}

check_cdn() {
  need curl
  heading "CloudFront custom domain: ${CDN_DOMAIN}"
  printf 'CNAME      -> %s\n' "$(answer "$CDN_DOMAIN" CNAME)"
  echo
  echo "HTTPS response:"
  curl -sSI --max-time 10 "https://${CDN_DOMAIN}" | grep -iE '^(HTTP/|server|x-cache|via)' || true
  echo
  echo "HTTP request (should redirect to HTTPS):"
  curl -sSI --max-time 10 "http://${CDN_DOMAIN}" | grep -iE '^(HTTP/|location)' || true
  echo
  echo "A 403 on the HTTPS response from a blocked IP means the WAF rule is working."
}

case "${1:-all}" in
  -h|--help|help) usage; exit 0 ;;
esac

need dig

case "${1:-all}" in
  simple)   check_simple ;;
  weighted) check_weighted ;;
  latency)  check_latency ;;
  failover) check_failover ;;
  cdn)      check_cdn ;;
  all)      check_simple; check_weighted; check_latency; check_failover; check_cdn ;;
  *)        usage; exit 1 ;;
esac