#!/usr/bin/env bash
# =============================================================================
# nkp-remote-check.sh - run nkp-port-check.sh on every node FROM the jumpbox
#
# Nothing is installed on the nodes: the checker is streamed over SSH
# ("bash -s") and runs with each node's own IP, so node->node and
# node->Nutanix paths are tested from the right source.
#
# Usage:
#   ./nkp-remote-check.sh -i inventory.txt -e site.env [-u nutanix] [-k ~/.ssh/id_rsa]
#                         [-p 5] [-o results] [--local] [-- <extra checker args>]
#
#   inventory.txt  one node per line:   <host-or-ip>  <role: cp|worker|bastion>  [ssh-user]
#                  # comments and blank lines allowed
#   site.env       PC=, PE=, DSIP=, VIP=, CP_NODES=, WORKERS=, REGISTRY=, DNS=, NTP=
#   --local        also run the bastion checks on this jumpbox
#   -p N           how many nodes to check in parallel (default 5)
#
#   SSH_CMD        override the transport (default: ssh with BatchMode, i.e. key auth,
#                  never prompts). Examples:
#                    SSH_CMD="ssh -J admin@bastion2"           (via another jump host)
#                    SSH_CMD="docker compose exec -T"          (Docker lab)
#
# Output: results/<host>.log (table per node), results/all-results.csv (merged),
#         summary on screen. Exit 1 if any node has a blocked path or SSH failed.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHECKER="$HERE/nkp-port-check.sh"

INV=""; ENVF=""; SSH_USER=""; KEY=""; PAR=5; OUT="results"; LOCAL=0; EXTRA=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -i) INV="$2"; shift 2 ;;
    -e) ENVF="$2"; shift 2 ;;
    -u) SSH_USER="$2"; shift 2 ;;
    -k) KEY="$2"; shift 2 ;;
    -p) PAR="$2"; shift 2 ;;
    -o) OUT="$2"; shift 2 ;;
    --local) LOCAL=1; shift ;;
    --) shift; EXTRA=("$@"); break ;;
    -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done
[[ -f "$INV" && -f "$ENVF" && -f "$CHECKER" ]] || {
  echo "Need -i inventory, -e env file, and nkp-port-check.sh next to this script"; exit 2; }

# Env file -> checker arguments (nodes can't read a file on the jumpbox)
# shellcheck disable=SC1090
source "$ENVF"
ARGS=()
add() { [[ -n "${2:-}" ]] && ARGS+=("$1" "$2"); }
add --pc "${PC:-}"; add --pe "${PE:-}"; add --dsip "${DSIP:-}"; add --vip "${VIP:-}"
add --cp-nodes "${CP_NODES:-}"; add --workers "${WORKERS:-}"; add --registry "${REGISTRY:-}"
add --dns "${DNS:-}"; add --ntp "${NTP:-}"
ARGS+=(${EXTRA[@]+"${EXTRA[@]}"})

if [[ -n "${SSH_CMD:-}" ]]; then
  read -ra TRANSPORT <<<"$SSH_CMD"
else
  TRANSPORT=(ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
  [[ -n "$KEY" ]] && TRANSPORT+=(-i "$KEY")
fi

mkdir -p "$OUT"; for f in "$OUT"/*.csv "$OUT"/*.log "$OUT"/*.rc; do [[ -f "$f" ]] && rm -f -- "$f"; done

run_node() {   # host role user
  local host="$1" role="$2" user="$3" target="$1"
  [[ -n "$user" ]] && target="$user@$host"
  # Quote args for the remote shell
  local q; q="$(printf '%q ' --role "$role" --csv - ${ARGS[@]+"${ARGS[@]}"})"
  "${TRANSPORT[@]}" "$target" "bash -s -- $q" <"$CHECKER" \
      >"$OUT/$host.csv" 2>"$OUT/$host.log"
  echo $? >"$OUT/$host.rc"
}

echo "Checking nodes from $(hostname) (parallel=$PAR) ..."
declare -a HOSTS=()
while read -r host role user _; do
  [[ -z "${host:-}" || "$host" == \#* ]] && continue
  [[ "$role" =~ ^(cp|worker|bastion)$ ]] || { echo "skip $host: bad role '$role'"; continue; }
  HOSTS+=("$host")
  run_node "$host" "$role" "${user:-$SSH_USER}" &
  while (( $(jobs -rp | wc -l) >= PAR )); do sleep 0.3; done
done <"$INV"

if (( LOCAL )); then
  HOSTS+=("$(hostname)")
  bash "$CHECKER" --role bastion --csv - ${ARGS[@]+"${ARGS[@]}"} >"$OUT/$(hostname).csv" 2>"$OUT/$(hostname).log"
  echo $? >"$OUT/$(hostname).rc"
fi
wait

# Merge + summarise
MERGED="$OUT/all-results.csv"; first=1; rc_all=0
printf "\n%-22s %-8s %6s %8s %8s %6s  %s\n" NODE STATUS OPEN REFUSED BLOCKED SKIP NOTE
printf '%.0s-' {1..80}; echo
for h in ${HOSTS[@]+"${HOSTS[@]}"}; do
  rc=$(cat "$OUT/$h.rc" 2>/dev/null || echo 255)
  csv="$OUT/$h.csv"
  if [[ -s "$csv" ]] && head -1 "$csv" | grep -q '^source_role'; then
    if (( first )); then cat "$csv" >"$MERGED"; first=0; else tail -n +2 "$csv" >>"$MERGED"; fi
    o=$(grep -c ',OPEN,' "$csv"); r=$(grep -c ',REFUSED,' "$csv")
    b=$(grep -cE ',(FILTERED|DNS-FAIL|NO-ROUTE),' "$csv"); s=$(grep -cE ',(SKIP|PLANNED),' "$csv")
    if (( b > 0 )); then st="BLOCKED"; note="see $OUT/$h.log"; rc_all=1
    else st="OK"; note=""; fi
    printf "%-22s %-8s %6s %8s %8s %6s  %s\n" "$h" "$st" "$o" "$r" "$b" "$s" "$note"
  else
    rc_all=1
    printf "%-22s %-8s %6s %8s %8s %6s  %s\n" "$h" "SSH-FAIL" - - - - \
      "$(tail -1 "$OUT/$h.log" 2>/dev/null | cut -c1-40) (rc=$rc)"
  fi
done
echo
[[ -f "$MERGED" ]] && echo "Merged CSV: $MERGED"
echo "Blocked paths:"
grep -hE ',(FILTERED|DNS-FAIL|NO-ROUTE),' "$MERGED" 2>/dev/null \
  | awk -F, '{printf "  %-12s -> %-22s %s/%s  %s\n", $2, $4, $5, $6, $7}' | sort -u || true
[[ $rc_all -eq 0 ]] && echo "  none"
exit $rc_all
