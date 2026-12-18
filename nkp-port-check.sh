#!/usr/bin/env bash
# =============================================================================
# nkp-port-check.sh — NKP (Nutanix Kubernetes Platform) pre-flight port checker
#
# Run it FROM a source machine (bastion / NKP control-plane / worker node) and
# it tests TCP reachability to Prism Central, Prism Element, Data Services IP,
# the control-plane VIP, other nodes and registries, per the NKP port matrix.
#
# Result meanings (TCP):
#   OPEN      - TCP handshake succeeded (firewall open, service listening)
#   REFUSED   - got a RST: path is OPEN through the firewall, nothing listening
#               (normal before NKP is installed, e.g. 6443/2379 on new VMs)
#   FILTERED  - timed out: a firewall/security group is most likely dropping it
#   DNS-FAIL  - hostname did not resolve
#   PLANNED   - --dry-run: check listed, nothing was sent on the network
#   SKIP      - UDP (can't be verified reliably without a listener) or no target
#
# Usage:
#   ./nkp-port-check.sh --role bastion --pc 10.0.0.10 --vip 10.0.1.50
#   ./nkp-port-check.sh --role cp --pc 10.0.0.10 --pe 10.0.0.20 --dsip 10.0.0.21 \
#        --vip 10.0.1.50 --cp-nodes 10.0.1.11,10.0.1.12,10.0.1.13 \
#        --workers 10.0.1.21,10.0.1.22
#   ./nkp-port-check.sh --role worker --env-file site.env --rules my-rules.txt --csv out.csv
#   --rule "nodes | PC | 9400 | tcp | my test"   add one extra check (repeatable)
#   --csv -  writes CSV to stdout and the table to stderr (used by nkp-remote-check.sh)
#   ./nkp-port-check.sh --role cp --dry-run          # no network: just print the plan
#
# Roles: bastion | cp | worker
# Exit code: 0 = no FILTERED/DNS-FAIL, 1 = at least one problem, 2 = usage error
# =============================================================================
set -uo pipefail

TIMEOUT=3
ROLE=""
RULES_FILE=""
CSV_OUT=""
ENV_FILE=""
SHOW_ONLY_FAIL=0
DRY_RUN=0

# Targets (can also come from env vars / --env-file)
PC="${PC:-}"                 # Prism Central IP/FQDN
PE="${PE:-}"                 # Prism Element cluster VIP
DSIP="${DSIP:-}"             # Prism Element Data Services IP (iSCSI for CSI)
VIP="${VIP:-}"               # NKP control-plane endpoint (kube-vip / LB)
CP_NODES="${CP_NODES:-}"     # comma-separated control-plane node IPs
WORKERS="${WORKERS:-}"       # comma-separated worker node IPs
REGISTRY="${REGISTRY:-}"     # comma-separated registries (host or host:port)
DNS="${DNS:-}"               # comma-separated DNS servers
NTP="${NTP:-}"               # comma-separated NTP servers

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --role)       ROLE="$2"; shift 2 ;;
    --pc)         PC="$2"; shift 2 ;;
    --pe)         PE="$2"; shift 2 ;;
    --dsip)       DSIP="$2"; shift 2 ;;
    --vip)        VIP="$2"; shift 2 ;;
    --cp-nodes)   CP_NODES="$2"; shift 2 ;;
    --workers)    WORKERS="$2"; shift 2 ;;
    --registry)   REGISTRY="$2"; shift 2 ;;
    --dns)        DNS="$2"; shift 2 ;;
    --ntp)        NTP="$2"; shift 2 ;;
    --rules)      RULES_FILE="$2"; shift 2 ;;
    --rule)       EXTRA_RULES="${EXTRA_RULES:-}$2"$'\n'; shift 2 ;;
    --env-file)   ENV_FILE="$2"; shift 2 ;;
    --timeout)    TIMEOUT="$2"; shift 2 ;;
    --csv)        CSV_OUT="$2"; shift 2 ;;
    --fail-only)  SHOW_ONLY_FAIL=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    usage ;;
    *) echo "Unknown option: $1"; usage ;;
  esac
done

if [[ -n "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi

[[ -z "$ROLE" ]] && { echo "ERROR: --role is required (bastion|cp|worker)"; usage; }
[[ "$ROLE" =~ ^(bastion|cp|worker)$ ]] || { echo "ERROR: invalid role '$ROLE'"; exit 2; }

# Default registries if none given (connected/online install)
[[ -z "$REGISTRY" ]] && REGISTRY="registry-1.docker.io,ghcr.io,quay.io,registry.k8s.io"
[[ "$REGISTRY" == "none" ]] && REGISTRY=""   # --registry none: skip registry checks

# -----------------------------------------------------------------------------
# Port matrix
# Format:  SOURCE_ROLES | TARGET_GROUP | PORTS | PROTO | DESCRIPTION
#   SOURCE_ROLES : comma list of bastion,cp,worker  (or "nodes" = cp+worker)
#   TARGET_GROUP : PC, PE, DSIP, VIP, CP_NODES, WORKERS, ALL_NODES, REGISTRY, DNS, NTP
#   PORTS        : single (9440), list (2379,2380) or range (30000-32767)
#
# Verify/extend these against the official Nutanix Ports & Protocols page for
# your NKP version, then keep your own copy and pass it with --rules.
# -----------------------------------------------------------------------------
read -r -d '' DEFAULT_RULES <<'EOF'
# --- Bastion / NKP CLI host ---
bastion        | PC        | 9440        | tcp | NKP CLI / CAPX bootstrap -> Prism Central API
bastion        | VIP       | 6443        | tcp | kubectl / NKP CLI -> cluster API server
bastion        | CP_NODES  | 22          | tcp | SSH to control-plane nodes (troubleshooting)
bastion        | REGISTRY  | 443         | tcp | Pull NKP bundles / images

# --- All NKP nodes -> Nutanix infra ---
nodes          | PC        | 9440        | tcp | CAPX + Nutanix CCM -> Prism Central API
nodes          | PE        | 9440        | tcp | Nutanix CSI -> Prism Element API
nodes          | DSIP      | 3260        | tcp | Nutanix CSI Volumes iSCSI data path
nodes          | DSIP      | 3205        | tcp | Nutanix Volumes iSCSI redirect/discovery
nodes          | REGISTRY  | 443         | tcp | Container image pulls
nodes          | DNS       | 53          | udp | DNS resolution
nodes          | NTP       | 123         | udp | Time sync

# --- Kubernetes control plane ---
nodes          | VIP       | 6443        | tcp | Kubernetes API server (control-plane endpoint)
nodes          | CP_NODES  | 6443        | tcp | Kubernetes API server on each CP node
cp             | CP_NODES  | 2379,2380   | tcp | etcd client / peer
cp             | CP_NODES  | 10257       | tcp | kube-controller-manager (secure)
cp             | CP_NODES  | 10259       | tcp | kube-scheduler (secure)

# --- Node to node (CNI / kubelet / metrics) ---
nodes          | ALL_NODES | 10250       | tcp | kubelet API
nodes          | ALL_NODES | 179         | tcp | Calico BGP
nodes          | ALL_NODES | 5473        | tcp | Calico Typha
nodes          | ALL_NODES | 4789        | udp | Calico VXLAN (if VXLAN mode)
nodes          | ALL_NODES | 1338        | tcp | containerd metrics
nodes          | ALL_NODES | 10256       | tcp | kube-proxy health
nodes          | ALL_NODES | 30000-32767 | tcp | Kubernetes NodePort range (sampled)
EOF

if [[ -n "$RULES_FILE" ]]; then
  [[ -f "$RULES_FILE" ]] || { echo "ERROR: rules file not found: $RULES_FILE"; exit 2; }
  RULES="$(cat "$RULES_FILE")"
else
  RULES="$DEFAULT_RULES"
fi
# --rule "ROLES | GROUP | PORTS | PROTO | DESC" (repeatable) appends extra checks
[[ -n "${EXTRA_RULES:-}" ]] && RULES="$RULES"$'\n'"$EXTRA_RULES"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; B=$'\e[1m'; N=$'\e[0m'
else
  G=""; Y=""; R=""; C=""; B=""; N=""
fi

# portable timeout: GNU timeout -> gtimeout (brew coreutils) -> perl alarm (macOS)
if command -v timeout >/dev/null 2>&1; then TO=(timeout)
elif command -v gtimeout >/dev/null 2>&1; then TO=(gtimeout)
else TO=(perl -e 'alarm shift; exec @ARGV or exit 127'); fi
run_to() {  # run_to <secs> cmd... ; returns 124 on timeout like GNU timeout
  local rc; "${TO[@]}" "$@"; rc=$?
  [[ "${TO[0]}" == perl && $rc -eq 142 ]] && rc=124
  return $rc
}

trim() { local s="$*"; s="${s#"${s%%[![:space:]]*}"}"; echo "${s%"${s##*[![:space:]]}"}"; }

MY_IPS="$(hostname -I 2>/dev/null || ip -o addr 2>/dev/null | awk '{print $4}' | cut -d/ -f1 \
          || ifconfig 2>/dev/null | awk '/inet /{print $2}')"
is_self() { [[ " $MY_IPS " == *" $1 "* ]]; }

role_matches() {
  local roles="$1" r
  IFS=',' read -ra arr <<<"$roles"
  for r in "${arr[@]}"; do
    r="$(trim "$r")"
    [[ "$r" == "$ROLE" ]] && return 0
    [[ "$r" == "nodes" && ( "$ROLE" == "cp" || "$ROLE" == "worker" ) ]] && return 0
    [[ "$r" == "all" ]] && return 0
  done
  return 1
}

resolve_group() {
  case "$1" in
    PC) echo "$PC" ;;  PE) echo "$PE" ;;  DSIP) echo "$DSIP" ;;  VIP) echo "$VIP" ;;
    CP_NODES) echo "$CP_NODES" ;;  WORKERS) echo "$WORKERS" ;;
    ALL_NODES) echo "${CP_NODES}${CP_NODES:+${WORKERS:+,}}${WORKERS}" ;;
    REGISTRY) echo "$REGISTRY" ;;  DNS) echo "$DNS" ;;  NTP) echo "$NTP" ;;
    *) echo "" ;;
  esac
}

expand_ports() {
  # Ranges are sampled (first, middle, last) - checking 2768 ports is pointless
  local spec="$1" p
  IFS=',' read -ra parts <<<"$spec"
  for p in "${parts[@]}"; do
    p="$(trim "$p")"
    if [[ "$p" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
      echo "$a"; echo $(( (a + b) / 2 )); echo "$b"
    else
      echo "$p"
    fi
  done
}

resolves() {
  local h="$1"
  [[ "$h" =~ ^[0-9.]+$ || "$h" == *:*:* ]] && return 0
  getent hosts "$h" >/dev/null 2>&1 && return 0
  command -v nslookup >/dev/null && nslookup "$h" >/dev/null 2>&1 && return 0
  return 1
}

check_tcp() {
  local host="$1" port="$2" err rc
  err="$(run_to "$TIMEOUT" bash -c "exec 3<>/dev/tcp/$host/$port" 2>&1)"; rc=$?
  if   [[ $rc -eq 0 ]]; then echo "OPEN"
  elif [[ $rc -eq 124 ]]; then echo "FILTERED"
  elif [[ "$err" == *"refused"* ]]; then echo "REFUSED"
  elif [[ "$err" == *"No route"* || "$err" == *"unreachable"* ]]; then echo "NO-ROUTE"
  else echo "FILTERED"
  fi
}

check_dns_server() {
  local server="$1"
  if command -v dig >/dev/null; then
    dig +time="$TIMEOUT" +tries=1 @"$server" kubernetes.io >/dev/null 2>&1 && echo "OPEN" || echo "FILTERED"
  elif command -v nslookup >/dev/null; then
    run_to "$TIMEOUT" nslookup kubernetes.io "$server" >/dev/null 2>&1 && echo "OPEN" || echo "FILTERED"
  else
    echo "SKIP"
  fi
}

# -----------------------------------------------------------------------------
# Run
# -----------------------------------------------------------------------------
declare -i n_open=0 n_ref=0 n_fail=0 n_skip=0 n_plan=0
if [[ "$CSV_OUT" == "-" ]]; then
  exec 3>&1 1>&2            # CSV -> original stdout, everything else -> stderr
else
  [[ -n "$CSV_OUT" ]] && exec 3>"$CSV_OUT"
fi
[[ -n "$CSV_OUT" ]] && echo "source_role,source_host,target_group,target,port,proto,result,description" >&3

[[ $DRY_RUN -eq 1 ]] && echo "${Y}${B}DRY RUN - no connections will be made${N}"
echo "${B}NKP port check${N}  role=${C}${ROLE}${N}  host=$(hostname)  timeout=${TIMEOUT}s"
printf "%-10s %-28s %-7s %-5s %-9s %s\n" "GROUP" "TARGET" "PORT" "PROTO" "RESULT" "DESCRIPTION"
printf '%.0s-' {1..100}; echo

while IFS= read -r line; do
  line="$(trim "$line")"
  [[ -z "$line" || "$line" == \#* ]] && continue
  IFS='|' read -r roles group ports proto desc <<<"$line"
  roles="$(trim "$roles")"; group="$(trim "$group")"; ports="$(trim "$ports")"
  proto="$(trim "$proto")"; desc="$(trim "$desc")"

  role_matches "$roles" || continue

  targets="$(resolve_group "$group")"
  [[ -z "$targets" && $DRY_RUN -eq 1 ]] && targets="<$group>"
  if [[ -z "$targets" ]]; then
    [[ $SHOW_ONLY_FAIL -eq 0 ]] && printf "%-10s %-28s %-7s %-5s ${Y}%-9s${N} %s\n" "$group" "(not set)" "$ports" "$proto" "SKIP" "$desc"
    n_skip+=1; continue
  fi

  IFS=',' read -ra tlist <<<"$targets"
  for t in "${tlist[@]}"; do
    t="$(trim "$t")"; [[ -z "$t" ]] && continue
    host="$t"; tport=""
    # registry entries may carry their own port: host:5000
    if [[ "$t" =~ ^([^:]+):([0-9]+)$ ]]; then host="${BASH_REMATCH[1]}"; tport="${BASH_REMATCH[2]}"; fi
    [[ $DRY_RUN -eq 0 ]] && is_self "$host" && continue    # don't test ourselves

    for p in $( [[ -n "$tport" ]] && echo "$tport" || expand_ports "$ports" ); do
      if [[ $DRY_RUN -eq 1 ]]; then
        res="PLANNED"
      elif ! resolves "$host"; then
        res="DNS-FAIL"
      elif [[ "$proto" == "udp" ]]; then
        if [[ "$group" == "DNS" ]]; then res="$(check_dns_server "$host")"; else res="SKIP"; fi
      else
        res="$(check_tcp "$host" "$p")"
      fi

      case "$res" in
        OPEN)    col="$G"; n_open+=1 ;;
        REFUSED) col="$Y"; n_ref+=1 ;;
        SKIP)    col="$C"; n_skip+=1 ;;
        PLANNED) col="$C"; n_plan+=1 ;;
        *)       col="$R"; n_fail+=1 ;;
      esac

      if [[ $SHOW_ONLY_FAIL -eq 0 || "$res" =~ ^(FILTERED|DNS-FAIL|NO-ROUTE)$ ]]; then
        printf "%-10s %-28s %-7s %-5s ${col}%-9s${N} %s\n" "$group" "$host" "$p" "$proto" "$res" "$desc"
      fi
      [[ -n "$CSV_OUT" ]] && printf '%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
        "$ROLE" "$(hostname)" "$group" "$host" "$p" "$proto" "$res" "$desc" >&3
    done
  done
done <<<"$RULES"

printf '%.0s-' {1..100}; echo
if [[ $DRY_RUN -eq 1 ]]; then
  echo "${C}PLANNED checks: $n_plan${N}  (dry run - share this list / CSV with the firewall team)"
  [[ -n "$CSV_OUT" && "$CSV_OUT" != "-" ]] && echo "CSV written to $CSV_OUT"
  exit 0
fi
echo "${G}OPEN: $n_open${N}   ${Y}REFUSED (fw open, no listener): $n_ref${N}   ${R}BLOCKED/FAILED: $n_fail${N}   ${C}SKIPPED: $n_skip${N}"
[[ -n "$CSV_OUT" && "$CSV_OUT" != "-" ]] && echo "CSV written to $CSV_OUT"

if (( n_fail > 0 )); then
  echo "${R}One or more required paths look blocked. Check firewall / security policies (Flow) for the FILTERED rows.${N}"
  exit 1
fi
exit 0
