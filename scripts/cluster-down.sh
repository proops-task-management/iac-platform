#!/usr/bin/env bash
# ===========================================================================
# cluster-down.sh — stop the k3s-dev cluster, remove its app A records, and
# print today's cost estimate (IRD-016 §daily-ops). Instances STOP (not
# terminate) — EBS + the k3s state persist, so cluster-up.sh brings the same
# cluster back. The `global` guardrails (budgets, zone, buckets) are a
# different root and stay untouched.
#
# DNS contract (MIN-84): the app A records exist ONLY while the cluster is up.
# A stopped node has no public IP — AWS hands it back to the pool — so a record
# left behind points at an address another AWS customer may receive, which is a
# subdomain takeover (they serve content and can pass an HTTP-01 ACME challenge
# on our names). A record is deleted only when its value EQUALS this cluster's
# IP: the name alone is not proof of ownership (D23's DNS cutover repoints the
# same names at EKS, and a k3s cluster-down must not delete those).
#
# Before `terraform destroy` of k3s-dev, run this script FIRST: it hard-fails
# once the instances are gone, so the records could no longer be cleaned here.
#
# Usage: ./scripts/cluster-down.sh
#   Overrides: PROJECT, REGION, DOMAIN, HOURLY_RATE (one $/h for EVERY node — overrides the
#   per-type table in rate_for(); for a type not listed there yet)
# ===========================================================================
set -euo pipefail

PROJECT="${PROJECT:-proops-taskmgmt}"
REGION="${REGION:-ap-southeast-1}"
DOMAIN="${DOMAIN:-taskmgmt.dpdns.org}"
# Keep in lockstep with cluster-up.sh's SUBDOMAINS: these are the names it upserts.
SUBDOMAINS=(app api argocd grafana)
# Each node is priced at its OWN type's rate (ADR-021, MIN-87): the server is t3.large and the
# agent t3.medium, so one rate for both under-reports the session by a third.
# Rates: Linux, on-demand, ap-southeast-1. Source: AWS Pricing API (us-east-1 endpoint),
# usagetype APS1-BoxUsage:<type>, effective 2026-12-01 (t3.medium looked up 2026-12-12 for
# MIN-82, t3.large 2026-12-13 for ADR-021). Re-check when a type or the region changes.
# HOURLY_RATE, if set, overrides the table for EVERY node. A type that is neither in the table
# nor overridden prints NO estimate: no figure beats a wrong one (MIN-82).
HOURLY_RATE="${HOURLY_RATE:-}"
rate_for() {
  if [[ -n "$HOURLY_RATE" ]]; then
    [[ "$HOURLY_RATE" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    printf '%s' "$HOURLY_RATE"
    return 0
  fi
  case "$1" in
    t3.medium) printf '0.0528' ;;
    t3.large)  printf '0.1056' ;;
    *) return 1 ;;
  esac
}
ANSIBLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../ansible" && pwd)"
MARKER="$ANSIBLE_DIR/.artifacts/last-up-epoch"   # cost-clock FALLBACK only (MIN-82)
IP_MARKER="$ANSIBLE_DIR/.artifacts/last-up-ip"   # written by cluster-up.sh (MIN-84)

log()  { printf '\033[1;34m[down]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[down] WARN:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[down] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ISO-8601 UTC, as the AWS CLI prints LaunchTime (2026-11-04T07:47:12+00:00), -> epoch seconds.
# GNU date (Linux) first, then BSD date (macOS). A non-UTC or unparseable value returns non-zero,
# and the caller falls back instead of printing a number it cannot stand behind (MIN-82).
iso_to_epoch() {
  local ts="$1" base
  case "$ts" in
    *Z|*+00:00) ;;
    *) return 1 ;;
  esac
  base="${ts%%[.+Z]*}"
  date -u -d "${base}Z" +%s 2>/dev/null || date -j -u -f '%Y-%m-%dT%H:%M:%S' "$base" +%s 2>/dev/null
}

command -v aws >/dev/null || die "aws CLI not found"

# Close the SSM tunnel to the k3s API FIRST (MIN-50): once the server stops, the session
# dies upstream but the local listener + pid file would linger as an orphan that the next
# `k8s-tunnel.sh up` must reconcile. Idempotent — a no-op when no tunnel is running.
TUNNEL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/k8s-tunnel.sh"
if [[ -x "$TUNNEL" ]]; then
  "$TUNNEL" down
else
  warn "$TUNNEL not executable — skipping tunnel cleanup"
fi

# Discover instances by tag (same as cluster-up).
# Read into an ARRAY, not a space-joined string. `aws --output text` separates with TABs, so
# `--instance-ids $IDS` (unquoted, SC2086) only worked because bash word-splits on the default
# IFS — an assumption that broke on a hand-run variant during the Phase-3 window (MIN-60).
# Normalise tabs to newlines and split once, here. Indexed arrays only (macOS bash 3.2).
IDS=()
while IFS= read -r id; do
  if [[ -n "$id" ]]; then IDS+=("$id"); fi
done < <(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Project,Values=$PROJECT" "Name=tag:Role,Values=k3s-server,k3s-agent" \
            "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text | tr '\t' '\n')
NODE_COUNT="${#IDS[@]}"
[[ "$NODE_COUNT" -gt 0 ]] || die "no k3s instances found by tag"

# Read each RUNNING node's LaunchTime BEFORE the stop (MIN-82). EC2 resets LaunchTime on every
# start, so it marks the start of billing on both paths: a fresh `iac-manual apply` after a
# destroy, and a stop->start. The last-up-epoch marker sees only the second, and missed the
# minutes between the apply and cluster-up.sh. A node that is already stopped is not billing
# compute, so it is left out: the 23:00 auto-stop's stopped hours are never priced.
# Type and LaunchTime are read as a PAIR, one line per instance (`--output text` prints each
# inner list on its own line, tab-separated), so a node's clock and its rate cannot be
# mismatched across two calls (MIN-87).
NODE_TYPES=()
LAUNCH_TIMES=()
while IFS=$'\t' read -r itype lt; do
  if [[ -n "$itype" && -n "$lt" && "$lt" != "None" ]]; then
    NODE_TYPES+=("$itype")
    LAUNCH_TIMES+=("$lt")
  fi
done < <(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Project,Values=$PROJECT" "Name=tag:Role,Values=k3s-server,k3s-agent" \
            "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].[InstanceType,LaunchTime]' --output text)
RUNNING_COUNT="${#LAUNCH_TIMES[@]}"

# Resolve THIS cluster's IP BEFORE the stop (MIN-84) — a stopped instance has no public IP.
# Order of trust: the server's live public IP, then the marker cluster-up.sh wrote. With
# neither (e.g. the 23:00 auto-stop already ran AND the marker is gone), CLUSTER_IP stays
# empty and the cleanup deletes nothing: fail-safe, never "delete by name and hope".
LIVE_IP="$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Project,Values=$PROJECT" "Name=tag:Role,Values=k3s-server" \
            "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
MARKER_IP=""
if [[ -f "$IP_MARKER" ]]; then MARKER_IP="$(tr -d '[:space:]' < "$IP_MARKER")"; fi
is_ipv4() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }
CLUSTER_IP=""
if is_ipv4 "$LIVE_IP"; then
  CLUSTER_IP="$LIVE_IP"
  if [[ -n "$MARKER_IP" && "$MARKER_IP" != "$LIVE_IP" ]]; then
    warn "marker IP $MARKER_IP differs from the live server IP $LIVE_IP — trusting the live IP"
  fi
elif is_ipv4 "$MARKER_IP"; then
  CLUSTER_IP="$MARKER_IP"
  log "server has no live public IP — using the IP cluster-up.sh recorded: $CLUSTER_IP"
fi

# Stop (idempotent: stop on an already-stopped instance is a no-op).
# Stop runs BEFORE the DNS cleanup on purpose: cost control must never be blocked by a
# Route 53 error. The cost is a ~60 s window where the records outlive the IP, against the
# hours-to-days window this script used to leave behind.
log "stopping: ${IDS[*]}"
STOP_EPOCH="$(date +%s)"   # compute billing ends at the stop request: the cost clock stops here
aws ec2 stop-instances --region "$REGION" --instance-ids "${IDS[@]}" >/dev/null
aws ec2 wait instance-stopped --region "$REGION" --instance-ids "${IDS[@]}"
log "stopped $NODE_COUNT instance(s)."

# Delete the app A records that point at this cluster's IP (MIN-84). Idempotent: absent
# records are a no-op and, with nothing to delete, no Route 53 change is submitted at all.
# Route 53 DELETE must match the record set exactly (name, type, TTL, values), so each
# record is READ first and deleted with the values it actually has.
cleanup_dns() {
  local ip="$1" zone_id sub fqdn row ttl values changes="" kept=0 change_id
  zone_id="$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN." \
    --query "HostedZones[?Name=='$DOMAIN.'] | [0].Id" --output text | sed 's#/hostedzone/##')"
  if [[ -z "$zone_id" || "$zone_id" == "None" ]]; then
    warn "hosted zone for $DOMAIN not found — DNS cleanup skipped"
    return 0
  fi
  for sub in "${SUBDOMAINS[@]}"; do
    fqdn="$sub.$DOMAIN."
    # One record per call, starting at its own name: the [?Name..] filter turns "the next
    # record in the zone" into None when ours is absent. An ALIAS record has no TTL and no
    # ResourceRecords — the `|| []` keeps join() from erroring, and it is never "ours".
    row="$(aws route53 list-resource-record-sets --hosted-zone-id "$zone_id" \
      --start-record-name "$fqdn" --start-record-type A --max-items 1 \
      --query "ResourceRecordSets[?Name=='$fqdn' && Type=='A'] | [0].[TTL, join(',', ResourceRecords[].Value || \`[]\`)]" \
      --output text)"
    if [[ -z "$row" || "$row" == "None" ]]; then
      log "  $fqdn A — absent"
      continue
    fi
    IFS=$'\t' read -r ttl values <<< "$row"
    if [[ -n "$ip" && "$ttl" =~ ^[0-9]+$ && "$values" == "$ip" ]]; then
      log "  $fqdn A -> $values — this cluster's IP, deleting"
      changes+="{\"Action\":\"DELETE\",\"ResourceRecordSet\":{\"Name\":\"$fqdn\",\"Type\":\"A\",\"TTL\":$ttl,\"ResourceRecords\":[{\"Value\":\"$ip\"}]}},"
    else
      warn "$fqdn A -> ${values:-<alias>} is not this cluster's IP (${ip:-unknown}) — left in place"
      kept=$((kept + 1))
    fi
  done
  if [[ -z "$changes" ]]; then
    log "DNS: nothing to delete — no Route 53 change submitted."
  else
    change_id="$(aws route53 change-resource-record-sets --hosted-zone-id "$zone_id" \
      --change-batch "{\"Changes\":[${changes%,}]}" --query 'ChangeInfo.Id' --output text)"
    aws route53 wait resource-record-sets-changed --id "$change_id"
    log "DNS: owned A records deleted (change $change_id, INSYNC)."
  fi
  if [[ "$kept" -gt 0 && -z "$ip" ]]; then
    warn "this cluster's IP is unknown (no live IP, no valid $IP_MARKER). If the records above"
    warn "are dangling, inspect and delete them by hand:"
    warn "  aws route53 list-resource-record-sets --hosted-zone-id $zone_id --query \"ResourceRecordSets[?Type=='A']\""
  fi
}
cleanup_dns "$CLUSTER_IP"

# Cost estimate for this session (compute only; excludes EBS, public IPv4, data transfer) (MIN-82).
# Each node that was running is priced from its own LaunchTime to STOP_EPOCH, at its own type's
# rate (MIN-87), and the nodes are summed: they can start minutes apart and differ in size, so
# `one window x NODE_COUNT x one rate` was wrong three ways.
# Fallback, only when a LaunchTime cannot be parsed: the last-up-epoch marker for every node.
# With no node running, nothing was billing compute when this script ran: no estimate at all.
# Arrays are walked by index up to RUNNING_COUNT, never expanded while possibly empty:
# macOS bash 3.2 treats "${empty[@]}" as an unbound variable under `set -u`.
STARTS=()
clock=""
if [[ "$RUNNING_COUNT" -gt 0 ]]; then
  clock="LaunchTime"
  i=0
  while [[ "$i" -lt "$RUNNING_COUNT" ]]; do
    if launch_epoch="$(iso_to_epoch "${LAUNCH_TIMES[$i]}")"; then
      STARTS+=("$launch_epoch")
    else
      warn "cannot parse LaunchTime '${LAUNCH_TIMES[$i]}' — falling back to the start marker"
      clock=""
      break
    fi
    i=$((i + 1))
  done
  if [[ -z "$clock" && -f "$MARKER" ]]; then
    marker_epoch="$(tr -d '[:space:]' < "$MARKER")"
    if [[ "$marker_epoch" =~ ^[0-9]+$ ]]; then
      clock="last-up-epoch marker"
      STARTS=()
      i=0
      while [[ "$i" -lt "$RUNNING_COUNT" ]]; do
        STARTS+=("$marker_epoch")
        i=$((i + 1))
      done
    fi
  fi
fi

# One "seconds rate type" line per node; awk sums them below. A node with no rate stops it.
priced=""
unpriced=""
if [[ -n "$clock" ]]; then
  i=0
  while [[ "$i" -lt "$RUNNING_COUNT" ]]; do
    if ! rate="$(rate_for "${NODE_TYPES[$i]}")"; then
      unpriced="${NODE_TYPES[$i]}"
      break
    fi
    priced+="$((STOP_EPOCH - STARTS[i])) ${rate} ${NODE_TYPES[$i]}"$'\n'
    i=$((i + 1))
  done
fi

if [[ "$RUNNING_COUNT" -eq 0 ]]; then
  warn "no node was running when this script started (already stopped, e.g. by the 23:00 auto-stop) —"
  warn "no estimate printed; check AWS Budgets / Cost Explorer for the real figure."
elif [[ -z "$clock" ]]; then
  warn "no usable start time (LaunchTime unparseable, no valid marker) — check AWS Budgets / Cost Explorer."
elif [[ -n "$unpriced" ]]; then
  warn "no rate for instance type '${unpriced}' (not in rate_for(), and HOURLY_RATE is unset or not a number) —"
  warn "no estimate printed. Add the type from the AWS Pricing API, or re-run with HOURLY_RATE=<per-node \$/h>."
else
  # Output: "<total node-h>|<total $>|<per-type breakdown>". Types print in sorted order so the
  # line is stable run to run (awk's `for (t in ...)` order is unspecified).
  summary="$(printf '%s' "$priced" | sort -k3 | awk '
    { n[$3]++; secs[$3] += $1; rate[$3] = $2; cost += $1 / 3600 * $2; total += $1
      if (!($3 in seen)) { seen[$3] = 1; order[++k] = $3 } }
    END {
      for (j = 1; j <= k; j++) {
        t = order[j]
        parts = parts sprintf("%s%d x %s %.2f node-h @ $%s/h", (j > 1 ? " + " : ""), n[t], t, secs[t] / 3600, rate[t])
      }
      printf "%.2f|%.2f|%s", total / 3600, cost, parts
    }')"
  IFS='|' read -r node_hours cost breakdown <<< "$summary"
  log "session ~${node_hours} node-hours (${RUNNING_COUNT} node(s), clock from ${clock}): ${breakdown} ≈ \$${cost} (compute only)."
fi
rm -f "$MARKER"
log "guardrails (budgets, Route 53 zone, S3 buckets) remain — compute is stopped, app A records removed."
