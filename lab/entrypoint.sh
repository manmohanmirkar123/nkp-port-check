#!/usr/bin/env bash
# LISTEN_PORTS: "9440" | "2379,2380" | "30000-32767" (ranges -> first/mid/last, same as the checker)
# BLOCK_PORTS : ports to DROP with iptables -> checker reports FILTERED
set -u
expand() {
  local IFS=','; for p in $1; do
    if [[ "$p" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}; echo "$a $(( (a+b)/2 )) $b"
    else echo "$p"; fi
  done
}
IPT=iptables; command -v iptables-legacy >/dev/null && ! iptables -L -n >/dev/null 2>&1 && IPT=iptables-legacy
for p in $(expand "${BLOCK_PORTS:-}"); do
  if $IPT -A INPUT -p tcp --dport "$p" -j DROP; then echo "[$(hostname)] firewall DROP tcp/$p"
  else echo "[$(hostname)] WARNING: could not block tcp/$p (needs cap_add: NET_ADMIN)" >&2; fi
done
for p in $(expand "${LISTEN_PORTS:-}"); do
  nc -lk "$p" >/dev/null 2>&1 &
  echo "[$(hostname)] listening tcp/$p"
done
exec sleep infinity
