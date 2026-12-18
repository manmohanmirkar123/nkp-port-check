#!/usr/bin/env bash
# =============================================================================
# site-lab.sh - build a Docker lab that uses YOUR site IPs from site.env
#
# Each component becomes a container with the exact IP from site.env
# (PC, PE, DSIP, VIP, every CP node, every worker) plus a registry and a
# jumphost, then the normal checks run against those IPs.
#
#   lab/site-lab.sh up    site.env [--block <ip|name>:<port> ...]
#   lab/site-lab.sh check site.env [checker args, e.g. --rule "nodes|PC|9400|tcp|test"]
#   lab/site-lab.sh shell <ip|name>       # shell inside a component
#   lab/site-lab.sh down
#
# Optional in site.env:  JUMPHOST=<ip>   LAB_REGISTRY_IP=<ip>
# Nothing is blocked unless you pass --block (e.g. --block 10.0.0.10:9440)
# DNS/NTP are not simulated (they would need real servers) and are left out.
# Compatible with macOS bash 3.2.
# =============================================================================
set -uo pipefail
LAB_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$LAB_DIR/.." && pwd)"
GEN="$LAB_DIR/generated"
COMPOSE="$GEN/docker-compose.yml"
MAP="$GEN/ip-map.txt"            # "<ip> <service>" for lab-ssh.sh
DC=(docker compose -p nkp-site-lab -f "$COMPOSE")

CMD="${1:-}"; shift || true
die() { echo "ERROR: $*" >&2; exit 2; }

# ---------------------------------------------------------------- IP helpers
ip2int() { local IFS=.; set -- $1; echo $(( ($1<<24) + ($2<<16) + ($3<<8) + $4 )); }
int2ip() { echo "$(( ($1>>24)&255 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }
is_ip()  { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
split()  { echo "$1" | tr ',' ' '; }

CP_PORTS="22,6443,2379,2380,10257,10259,10250,179,5473,1338,10256,30000-32767"
WK_PORTS="22,10250,179,5473,1338,10256,30000-32767"

load_env() {
  [[ -f "${1:-}" ]] || die "site env file not found: ${1:-<none>}"
  PC=; PE=; DSIP=; VIP=; CP_NODES=; WORKERS=; REGISTRY=; JUMPHOST=; LAB_REGISTRY_IP=
  # shellcheck disable=SC1090
  source "$1"
  [[ -n "$PC" && -n "$VIP" && -n "$CP_NODES" ]] || die "site.env needs at least PC, VIP and CP_NODES"
  [[ -z "$REGISTRY" ]] && REGISTRY="registry-1.docker.io,ghcr.io,quay.io,registry.k8s.io"
}

# ---------------------------------------------------------------- up
cmd_up() {
  local envf="$1"; shift
  local blocks="" noblock=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --block) blocks="$blocks $2"; shift 2 ;;
      --no-block) noblock=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  load_env "$envf"
  mkdir -p "$GEN"

  # component table: service ip ports
  local TABLE="" i=0 ip
  add() { is_ip "$2" || die "'$2' for $1 is not an IPv4 address"; TABLE="$TABLE$1 $2 $3"$'\n'; }
  add prism-central "$PC" 9440
  [[ -n "$PE"   ]] && add prism-element "$PE" 9440
  [[ -n "$DSIP" ]] && add data-services-ip "$DSIP" 3260,3205
  add cp-vip "$VIP" 6443
  i=0; for ip in $(split "$CP_NODES"); do i=$((i+1)); add "cp$i" "$ip" "$CP_PORTS"; done
  local nwk=0
  for ip in $(split "$WORKERS"); do nwk=$((nwk+1)); add "worker$nwk" "$ip" "$WK_PORTS"; done

  # duplicate IP check
  local dup; dup=$(echo "$TABLE" | awk 'NF{print $2}' | sort | uniq -d)
  [[ -z "$dup" ]] || die "same IP used twice in site.env: $dup"

  # smallest subnet covering everything (at most /24 so there is room)
  local min=4294967295 max=0 n
  for ip in $(echo "$TABLE" | awk 'NF{print $2}'); do
    n=$(ip2int "$ip"); (( n < min )) && min=$n; (( n > max )) && max=$n
  done
  local x=$(( min ^ max )) bits=0
  while (( x > 0 )); do x=$(( x >> 1 )); bits=$((bits+1)); done
  (( bits < 8 )) && bits=8
  local prefix=$(( 32 - bits ))
  local mask=$(( (0xFFFFFFFF << bits) & 0xFFFFFFFF ))
  local net=$(( min & mask )) bcast=$(( (min & mask) | (~mask & 0xFFFFFFFF) ))
  local SUBNET; SUBNET="$(int2ip $net)/$prefix"

  used() { echo "$TABLE" | awk -v ip="$1" '$2==ip{f=1} END{exit !f}'; }
  pick_free() { local c=$(( bcast - 2 )); while used "$(int2ip $c)"; do c=$((c-1)); done; int2ip $c; }
  [[ -z "$JUMPHOST" ]] && JUMPHOST=$(pick_free)
  add jumphost "$JUMPHOST" ""
  [[ -z "$LAB_REGISTRY_IP" ]] && LAB_REGISTRY_IP=$(pick_free)
  # registry: one container, every registry name as a DNS alias, all their ports
  local rports="" raliases="" r h p
  for r in $(split "$REGISTRY"); do
    h="${r%%:*}"; p=443; [[ "$r" == *:* ]] && p="${r##*:}"
    raliases="$raliases $h"; [[ ",$rports," == *",$p,"* ]] || rports="${rports:+$rports,}$p"
  done
  add registry "$LAB_REGISTRY_IP" "$rports"
  local GW; GW=$(int2ip $(( bcast - 1 )))
  used "$GW" && die "gateway $GW collides with a site IP - set JUMPHOST/LAB_REGISTRY_IP elsewhere"

  # blocks
  (( noblock )) && blocks=""
  local BLK="" b who port svc   # lines: "service port"
  for b in $blocks; do
    who="${b%:*}"; port="${b##*:}"
    svc=$(echo "$TABLE" | awk -v w="$who" 'NF && ($1==w || $2==w){print $1}')
    [[ -n "$svc" ]] || die "--block $b: no component with name/IP '$who'"
    BLK="$BLK$svc $port"$'\n'
  done

  # blocked ports always get a listener too (so the block is what changes the result)
  if [[ -n "$BLK" ]]; then
    TABLE=$(echo "$TABLE" | awk -v blk="$BLK" 'BEGIN{n=split(blk,L,"\n"); for(i=1;i<=n;i++){split(L[i],f," "); if(f[1]!="") add[f[1]]=add[f[1]] "," f[2]}}
      NF{ports=$3; m=split(substr(add[$1],2),P,","); for(i=1;i<=m;i++){ if(index(","ports",", ","P[i]",")==0) ports=(ports==""?P[i]:ports","P[i]) } print $1, $2, ports}')$'\n'
  fi

  # ---- write compose
  {
    echo "# GENERATED by lab/site-lab.sh from $(basename "$envf") - do not edit"
    echo "x-node: &node"
    echo "  build: { context: ../.., dockerfile: lab/Dockerfile,"
    echo "           args: { BASE: \"\${LAB_BASE:-debian:bookworm-slim}\", INSTALL_PKGS: \"\${LAB_INSTALL_PKGS:-1}\" } }"
    echo "  image: nkp-port-lab:latest"
    echo "  cap_add: [NET_ADMIN]"
    echo "  volumes: [ \"./lab.env:/lab/lab.env:ro\", \"../../results:/results\" ]"
    echo "services:"
    echo "$TABLE" | while read -r svc ip ports; do
      [[ -z "$svc" ]] && continue
      local bl; bl=$(echo "$BLK" | awk -v s="$svc" '$1==s{print $2}' | paste -sd, -)
      for _p in $(echo "$bl" | tr ',' ' '); do
        [[ ",$ports," == *",$_p,"* ]] || ports="${ports:+$ports,}$_p"   # listen on blocked ports too
      done
      echo "  $svc:"
      echo "    <<: *node"
      echo "    hostname: $svc"
      echo "    environment: { LISTEN_PORTS: \"$ports\", BLOCK_PORTS: \"$bl\" }"
      echo "    networks:"
      echo "      site:"
      echo "        ipv4_address: $ip"
      if [[ "$svc" == registry ]]; then
        echo "        aliases: [$(echo $raliases | sed 's/ /, /g')]"
      fi
    done
    echo "networks:"
    echo "  site:"
    echo "    ipam: { config: [ { subnet: $SUBNET, gateway: $GW } ] }"
  } >"$COMPOSE"

  # ---- lab.env (same targets as the site, minus DNS/NTP) + inventory + map
  {
    echo "PC=$PC"; [[ -n "$PE" ]] && echo "PE=$PE"; [[ -n "$DSIP" ]] && echo "DSIP=$DSIP"
    echo "VIP=$VIP"; echo "CP_NODES=$CP_NODES"; [[ -n "$WORKERS" ]] && echo "WORKERS=$WORKERS"
    echo "REGISTRY=$REGISTRY"
  } >"$GEN/lab.env"
  echo "$TABLE" | awk 'NF{print $2, $1}' >"$MAP"
  {
    echo "# host  role"
    for ip in $(split "$CP_NODES"); do echo "$ip cp"; done
    for ip in $(split "$WORKERS");  do echo "$ip worker"; done
    echo "$JUMPHOST bastion"
  } >"$GEN/inventory.txt"

  echo "Subnet $SUBNET (gateway $GW) - containers:"
  echo "$TABLE" | awk 'NF{printf "  %-16s %-16s %s\n", $1, $2, $3}'
  [[ -n "$BLK" ]] && { echo "Simulated firewall drops:"; echo "$BLK" | awk 'NF{printf "  %-16s tcp/%s\n",$1,$2}'; }

  if ! "${DC[@]}" up -d --build >"$GEN/build.log" 2>&1; then
    tail -20 "$GEN/build.log"
    grep -qi "overlap\|Pool overlaps" "$GEN/build.log" && \
      echo "Hint: $SUBNET overlaps a network on this machine (VPN/LAN or another Docker network). Use different sample IPs."
    exit 1
  fi
  sleep 3
  echo "Lab is up. Next: lab/site-lab.sh check $envf"
}

# ---------------------------------------------------------------- check
cmd_check() {   # extra args are passed to the checker, e.g. --rule "..."
  [[ -f "$COMPOSE" ]] || die "lab not generated - run: lab/site-lab.sh up site.env"
  mkdir -p "$ROOT/results"
  LAB_COMPOSE="$COMPOSE" LAB_PROJECT=nkp-site-lab LAB_MAP="$MAP" SSH_CMD="$LAB_DIR/lab-ssh.sh" \
    "$ROOT/nkp-remote-check.sh" -i "$GEN/inventory.txt" -e "$GEN/lab.env" \
      -o "$ROOT/results/site-lab" -- --timeout 2 "$@"
}

cmd_shell() {
  local who="${1:-}" svc
  svc=$(awk -v w="$who" '$1==w || $2==w {print $2}' "$MAP" 2>/dev/null)
  [[ -n "$svc" ]] || die "unknown component '$who' (see $MAP)"
  "${DC[@]}" exec "$svc" bash
}

case "$CMD" in
  up)    [[ $# -ge 1 ]] || die "usage: $0 up site.env"; cmd_up "$@" ;;
  check) shift 2>/dev/null; cmd_check "$@" ;;
  shell) cmd_shell "${1:-}" ;;
  down)  [[ -f "$COMPOSE" ]] && "${DC[@]}" down --remove-orphans ;;
  *)     sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
