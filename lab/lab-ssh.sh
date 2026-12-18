#!/usr/bin/env bash
# Fake "ssh" for the Docker labs:  lab-ssh.sh [user@]<node|ip> "<remote command>"
#   LAB_COMPOSE / LAB_PROJECT  pick the compose file / project (default: lab/docker-compose.yml)
#   LAB_MAP                    "<ip> <service>" file, so inventories can use real-looking IPs
cd "$(dirname "$0")"
node="${1#*@}"; shift
if [[ -n "${LAB_MAP:-}" && -f "$LAB_MAP" ]]; then
  svc=$(awk -v n="$node" '$1==n{print $2}' "$LAB_MAP"); [[ -n "$svc" ]] && node="$svc"
fi
args=(docker compose)
[[ -n "${LAB_PROJECT:-}" ]] && args+=(-p "$LAB_PROJECT")
[[ -n "${LAB_COMPOSE:-}" ]] && args+=(-f "$LAB_COMPOSE")
exec "${args[@]}" exec -T "$node" bash -c "$*"
