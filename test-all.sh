#!/usr/bin/env bash
# =============================================================================
# test-all.sh - end-to-end self-test of the NKP port-check project.
#
#   ./test-all.sh            run everything, then tear the Docker lab down
#   ./test-all.sh --keep     leave the lab running afterwards (poke around)
#   ./test-all.sh --no-lab   only the tests that need no Docker
#
# Works on Linux and macOS (bash 3.2+). Needs Docker + Compose v2 for the lab.
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")"
KEEP=0; NOLAB=0
for a in "$@"; do
  case "$a" in --keep) KEEP=1 ;; --no-lab) NOLAB=1 ;; -h|--help) sed -n '2,10p' "$0"; exit 0 ;; esac
done

if [[ -t 1 ]]; then G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'; else G=; R=; Y=; B=; N=; fi
PASS=0; FAIL=0; FAILED=()
ok()   { echo "  ${G}PASS${N} $1"; PASS=$((PASS+1)); }
bad()  { echo "  ${R}FAIL${N} $1"; FAIL=$((FAIL+1)); FAILED+=("$1"); }
step() { echo; echo "${B}== $1${N}"; }
check(){ local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

mkdir -p results
DC=(docker compose -f lab/docker-compose.yml)

# ---------------------------------------------------------------- 1. static
step "1. Syntax check"
for f in nkp-port-check.sh nkp-remote-check.sh test-all.sh lab/entrypoint.sh lab/lab-ssh.sh; do
  check "bash -n $f" bash -n "$f"
done

# ---------------------------------------------------------------- 2. dry run
step "2. Dry run (no network) - builds the firewall request CSV"
for role in bastion cp worker; do
  out="results/dry-run-$role.csv"
  ./nkp-port-check.sh --role "$role" --dry-run --env-file examples/site.env.example --csv "$out" >/dev/null
  rc=$?
  n=$(grep -c ',PLANNED,' "$out" 2>/dev/null || echo 0)
  check "dry-run role=$role exits 0 and plans $n checks" test "$rc" -eq 0 -a "$n" -gt 0
done
check "rules/nkp-default-rules.txt matches the built-in rules" \
  bash -c 'diff <(./nkp-port-check.sh --role cp --dry-run --rules rules/nkp-default-rules.txt --csv - 2>/dev/null) \
                <(./nkp-port-check.sh --role cp --dry-run --csv - 2>/dev/null) >/dev/null'

if (( NOLAB )); then
  echo; echo "${Y}--no-lab: skipping Docker tests${N}"
else
# ---------------------------------------------------------------- 3. lab up
step "3. Start Docker lab (PC, PE, DSIP, VIP, 3 CP, 2 workers, registry, jumphost)"
if ! docker info >/dev/null 2>&1; then
  bad "docker daemon reachable (start Docker Desktop / Colima / Rancher Desktop)"
else
  ok "docker daemon reachable"
  if "${DC[@]}" up -d --build >results/lab-build.log 2>&1; then
    ok "lab built and started (log: results/lab-build.log)"
  else
    bad "lab build/start - see results/lab-build.log"; tail -15 results/lab-build.log
  fi
  sleep 4
  drops=$("${DC[@]}" logs 2>/dev/null | grep -c 'firewall DROP')
  check "lab is clean - no firewall drops configured (got $drops)" test "$drops" -eq 0

# ---------------------------------------------------------------- 4. per-node
  step "4. Checks inside the nodes (clean lab)"
  "${DC[@]}" exec -T jumphost /lab/nkp-port-check.sh --role bastion --env-file /lab/lab.env \
      --timeout 2 --csv /results/jumphost.csv >results/jumphost.log 2>&1
  check "jumphost (bastion): all paths OPEN, exit 0" test $? -eq 0

  "${DC[@]}" exec -T cp1 /lab/nkp-port-check.sh --role cp --env-file /lab/lab.env \
      --timeout 2 --csv /results/cp1.csv >results/cp1.log 2>&1
  rc=$?
  check "cp1 (cp): all paths OPEN, exit 0" test "$rc" -eq 0
  check "cp1: 0 FILTERED rows" test "$(grep -c ',FILTERED,' results/cp1.csv)" -eq 0

  printf 'bastion | PC | 9441 | tcp | nothing listens here\n' > results/refused-rule.txt
  "${DC[@]}" exec -T jumphost bash -c 'cat > /tmp/refused-rule.txt' < results/refused-rule.txt
  "${DC[@]}" exec -T jumphost /lab/nkp-port-check.sh --role bastion --env-file /lab/lab.env \
      --rules /tmp/refused-rule.txt --csv - 2>/dev/null >results/refused.csv
  check "REFUSED = firewall open, no listener (PC:9441)" grep -q ',9441,tcp,REFUSED,' results/refused.csv

  step "5. Detect a firewall drop (temporary iptables rule on Prism Central 9440)"
  "${DC[@]}" exec -T prism-central iptables -A INPUT -p tcp --dport 9440 -j DROP >/dev/null 2>&1 \
    || "${DC[@]}" exec -T prism-central iptables-legacy -A INPUT -p tcp --dport 9440 -j DROP >/dev/null 2>&1
  check "temporary DROP added on prism-central tcp/9440" test $? -eq 0
  "${DC[@]}" exec -T cp1 /lab/nkp-port-check.sh --role cp --env-file /lab/lab.env \
      --timeout 2 --csv /results/cp1-blocked.csv >results/cp1-blocked.log 2>&1
  check "cp1: exit 1 when a path is blocked" test $? -eq 1
  check "cp1: reports PC 9440 as FILTERED" grep -q '172.28.10.10,9440,tcp,FILTERED' results/cp1-blocked.csv
  check "cp1: nothing else FILTERED" test "$(grep -c ',FILTERED,' results/cp1-blocked.csv)" -eq 1

  step "6. Remote runner from the jumpbox (docker exec stands in for ssh), PC 9440 still blocked"
  SSH_CMD=./lab/lab-ssh.sh ./nkp-remote-check.sh -i lab/inventory.txt -e lab/lab.env \
      -o results/remote -- --timeout 2 >results/remote.log 2>&1
  rc=$?
  check "remote run exits 1 (blocked path exists)" test "$rc" -eq 1
  check "all 6 nodes reported, none SSH-FAIL" \
        bash -c '! grep -q SSH-FAIL results/remote.log && test $(grep -cE "^(cp[123]|worker[12]|jumphost) " results/remote.log) -eq 6'
  n=$(grep -c ',FILTERED,' results/remote/all-results.csv 2>/dev/null || echo 0)
  check "merged CSV: exactly 6 FILTERED rows (every node -> PC 9440) - got $n" test "$n" -eq 6
  echo "     (expected - the test blocked PC 9440 on purpose; details: results/remote.log)"

  "${DC[@]}" exec -T prism-central iptables -D INPUT -p tcp --dport 9440 -j DROP >/dev/null 2>&1 \
    || "${DC[@]}" exec -T prism-central iptables-legacy -D INPUT -p tcp --dport 9440 -j DROP >/dev/null 2>&1
  "${DC[@]}" exec -T cp1 /lab/nkp-port-check.sh --role cp --env-file /lab/lab.env --timeout 2 >/dev/null 2>&1
  check "temporary DROP removed - cp1 back to all OPEN" test $? -eq 0

  step "7. Final remote run after removing the temporary drop (should be all OK)"
  SSH_CMD=./lab/lab-ssh.sh ./nkp-remote-check.sh -i lab/inventory.txt -e lab/lab.env \
      -o results/remote-clean -- --timeout 2 >results/remote-clean.log 2>&1
  check "all 6 nodes OK, nothing blocked, exit 0" test $? -eq 0
  sed -n '/^NODE/,$p' results/remote-clean.log | sed 's/^/     /'

# ---------------------------------------------------------------- 8. down
  if (( KEEP )); then
    echo; echo "${Y}--keep: lab still running. Stop it with: docker compose -f lab/docker-compose.yml down${N}"
  else
    "${DC[@]}" down --remove-orphans >/dev/null 2>&1 && ok "lab stopped and removed"
  fi
fi
fi

# ---------------------------------------------------------------- summary
echo; echo "${B}Result: ${G}$PASS passed${N}${B}, ${R}$FAIL failed${N}   (artifacts in ./results)"
if (( FAIL > 0 )); then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
