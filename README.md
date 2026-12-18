# nkp-port-check

Pre-flight **firewall / port checker for Nutanix Kubernetes Platform (NKP)**.

It verifies that every network path NKP needs is open between the jumphost,
Prism Central, Prism Element, the Data Services IP, the control-plane VIP,
the control-plane and worker nodes, and the container registries. It also
ships Docker labs so the whole thing can be tested on a laptop without any
Nutanix infrastructure.

---

## Contents

1. [What it does](#1-what-it-does)
2. [Project layout](#2-project-layout)
3. [Requirements](#3-requirements)
4. [Port matrix](#4-port-matrix)
5. [Result meanings](#5-result-meanings)
6. [Quick start: self-test](#6-quick-start-self-test)
7. [Simulating a blocked port (demo)](#7-simulating-a-blocked-port-demo)
8. [Dry run: firewall request without any infra](#8-dry-run-firewall-request-without-any-infra)
9. [Checking a single machine](#9-checking-a-single-machine)
10. [Checking every node from the jumpbox (no manual login)](#10-checking-every-node-from-the-jumpbox-no-manual-login)
11. [Docker lab: fixed lab IPs](#11-docker-lab-fixed-lab-ips)
12. [Docker lab: your own site IPs](#12-docker-lab-your-own-site-ips)
13. [Plain Docker only (no make / compose)](#13-plain-docker-only-no-make--compose)
14. [Stopping and cleaning up](#14-stopping-and-cleaning-up)
15. [After NKP is installed: Kubernetes DaemonSet](#15-after-nkp-is-installed-kubernetes-daemonset)
16. [Make targets](#16-make-targets)
17. [Script reference](#17-script-reference)
18. [Troubleshooting](#18-troubleshooting)
19. [Tested results](#19-tested-results)
20. [Sources and caveats](#20-sources-and-caveats)

---

## 1. What it does

- **Checks TCP reachability** from the machine it runs on to each NKP target, and tells
  apart *open*, *firewall open but nothing listening*, and *dropped by a firewall*.
- **Works by role:** `bastion` (jumphost / NKP CLI host), `cp` (control plane) or `worker`.
  Each role only checks the paths that role originates.
- **Has a dry-run mode:** prints or exports the full check plan with no network
  traffic. You can hand the CSV to the firewall team before any VM exists.
- **Fans out from the jumpbox:** streams the checker to every node over SSH (key
  auth, nothing installed on the nodes) and merges the results.
- **Includes Docker labs** that simulate PC, PE, DSIP, VIP, CP nodes, workers, a registry
  and a jumphost, either with fixed lab IPs or with **the IPs from your own `site.env`**.
  Ports can be blocked with iptables to simulate firewalls.
- **Has a Kubernetes DaemonSet** for re-checking from every node after NKP is up, with no SSH needed.
- **Runs on Linux and macOS** (bash 3.2+). It falls back to `gtimeout` or `perl` when GNU `timeout` is missing.

## 2. Project layout

```
nkp-port-check/
├── README.md                     # this file
├── Makefile                      # shortcuts (make test, make site-test, ...)
├── nkp-port-check.sh             # the checker - runs on one source machine
├── nkp-remote-check.sh           # runs the checker on every node from the jumpbox (SSH)
├── test-all.sh                   # end-to-end self-test (22 checks)
├── rules/
│   └── nkp-default-rules.txt     # the port matrix, editable, use with --rules
├── docs/
│   └── nkp-port-matrix.csv       # firewall-request matrix with <PLACEHOLDERS>
├── examples/
│   ├── site.env.example          # PC / PE / DSIP / VIP / node IPs / registries
│   └── inventory.example.txt     # node list for the remote runner
├── lab/                          # Docker labs - see lab/README.md
│   ├── Dockerfile                # one "fake component" image for every container
│   ├── entrypoint.sh             # listens on LISTEN_PORTS, iptables-drops BLOCK_PORTS
│   ├── docker-compose.yml        # fixed-IP lab (172.28.10.0/24)
│   ├── lab.env / inventory.txt   # targets + nodes for the fixed lab
│   ├── lab-ssh.sh                # "fake ssh" (docker exec) for the remote runner
│   └── site-lab.sh               # generates a lab from YOUR site.env IPs
└── k8s/
    ├── README.md
    └── nkp-port-check-daemonset.yaml
```

Generated at runtime (not shipped): `results/` and `lab/generated/`.

## 3. Requirements

| Use | Needs |
|-----|-------|
| Checker / dry run | bash 3.2+, coreutils (`timeout`, or `gtimeout`/`perl` on macOS) |
| Remote runner | SSH key access from the jumpbox to the nodes (`BatchMode`, so it never prompts) |
| Docker labs | Docker + Compose v2 (Docker Desktop, Colima or Rancher Desktop on macOS) |
| DaemonSet | `kubectl` access to the NKP cluster, an image with bash (default `debian:bookworm-slim`) |

The checker connects using bash's `/dev/tcp`, so `nc`/`nmap` aren't needed on the nodes.

## 4. Port matrix

Defaults live in `rules/nkp-default-rules.txt` (the same rules are built into the script).

| Source | Target | Port | Proto | Purpose |
|--------|--------|------|-------|---------|
| bastion | Prism Central | 9440 | tcp | NKP CLI / CAPX bootstrap → PC API |
| bastion | CP VIP | 6443 | tcp | kubectl / NKP CLI → API server |
| bastion | CP nodes | 22 | tcp | SSH (troubleshooting) |
| bastion | Registries | 443 | tcp | NKP bundles / images |
| nodes | Prism Central | 9440 | tcp | CAPX + Nutanix CCM |
| nodes | Prism Element | 9440 | tcp | Nutanix CSI |
| nodes | Data Services IP | 3260 | tcp | CSI Volumes iSCSI data path |
| nodes | Data Services IP | 3205 | tcp | Volumes iSCSI redirect / discovery |
| nodes | Registries | 443 | tcp | image pulls |
| nodes | DNS / NTP | 53 / 123 | udp | resolution / time sync |
| nodes | CP VIP + each CP | 6443 | tcp | Kubernetes API |
| cp | CP nodes | 2379, 2380 | tcp | etcd client / peer |
| cp | CP nodes | 10257, 10259 | tcp | controller-manager / scheduler |
| nodes | all nodes | 10250 | tcp | kubelet |
| nodes | all nodes | 179 | tcp | Calico BGP |
| nodes | all nodes | 5473 | tcp | Calico Typha |
| nodes | all nodes | 4789 | udp | Calico VXLAN (if used) |
| nodes | all nodes | 1338 | tcp | containerd metrics |
| nodes | all nodes | 10256 | tcp | kube-proxy health |
| nodes | all nodes | 30000-32767 | tcp | NodePorts (first/middle/last sampled) |

`nodes` = both `cp` and `worker`. Rule file format:

```
# SOURCE_ROLES | TARGET_GROUP | PORTS | PROTO | DESCRIPTION
nodes          | PC           | 9440  | tcp   | CAPX + Nutanix CCM -> Prism Central API
cp             | CP_NODES     | 2379,2380 | tcp | etcd client / peer
```
Target groups: `PC PE DSIP VIP CP_NODES WORKERS ALL_NODES REGISTRY DNS NTP`.
Ports: single, comma list, or range.

## 5. Result meanings

| Result | Meaning | Action |
|--------|---------|--------|
| **OPEN** | TCP handshake succeeded | none |
| **REFUSED** | got a RST: the firewall lets it through, nothing is listening yet | normal before NKP is installed |
| **FILTERED** | timed out: most likely dropped by a firewall / security policy / Flow | open this path |
| **NO-ROUTE** | no route to host | check routing / VLAN |
| **DNS-FAIL** | hostname didn't resolve | fix DNS |
| **SKIP** | UDP (only DNS is really verified), or the target isn't set | - |
| **PLANNED** | dry run: listed, nothing was sent | - |

### How a port is actually checked

There's no `nc`, `telnet` or `nmap` on the source side. The checker opens a TCP connection
with bash's built-in `/dev/tcp`, wrapped in a timeout (`check_tcp` in `nkp-port-check.sh`):

```bash
timeout "$TIMEOUT" bash -c "exec 3<>/dev/tcp/$host/$port"
```

| On the wire | bash returns | Result |
|-------------|--------------|--------|
| SYN → SYN-ACK | exit 0 | OPEN |
| SYN → RST | "Connection refused" | REFUSED |
| SYN → no reply (dropped) | timeout, exit 124 | FILTERED |
| ICMP unreachable | "No route to host" | NO-ROUTE |

On macOS the `timeout` wrapper falls back to `gtimeout` or `perl`. DNS servers are checked
with `dig`/`nslookup`, hostnames are resolved with `getent`/`nslookup`, and other UDP rules are SKIP.
Using `/dev/tcp` means nothing has to be installed on the nodes.

**Run the same check by hand** (here from cp1 to Prism Central 9440 in the lab):

```bash
docker compose -f lab/docker-compose.yml exec cp1 bash -c \
  'timeout 2 bash -c "exec 3<>/dev/tcp/172.28.10.10/9440" && echo OPEN || echo "rc=$?"'
```

`OPEN` = reachable. `rc=124` = FILTERED (timed out). `rc=1` with "Connection refused" = REFUSED.
On a real node, run the inner part directly:
`timeout 2 bash -c "exec 3<>/dev/tcp/<ip>/<port>" && echo OPEN || echo "rc=$?"`.

**Find a lab container's IP:**

```bash
docker network inspect lab_nkp -f '{{range .Containers}}{{.Name}}  {{.IPv4Address}}{{"\n"}}{{end}}'
```

Use `nkp-site-lab_site` for the site lab, or `cat lab/generated/ip-map.txt`.

Exit code: `0` = nothing blocked, `1` = at least one FILTERED / DNS-FAIL / NO-ROUTE
(or SSH failure in the remote runner), `2` = usage error. That makes it usable in CI and Ansible.

## 6. Quick start: self-test

```bash
unzip -o nkp-port-check.zip && cd nkp-port-check
./test-all.sh              # or: make test
./test-all.sh --keep       # leave the lab running afterwards
./test-all.sh --no-lab     # only the tests that need no Docker
```

`test-all.sh` runs 26 checks. The lab starts **clean** (nothing blocked); the test adds one temporary drop itself and removes it again:

1. **Syntax:** `bash -n` on every script.
2. **Dry run:** each role plans checks (bastion 9, cp 80, worker 68 with the example env) and
   `rules/nkp-default-rules.txt` produces exactly the built-in plan.
3. **Lab:** builds and starts the fixed-IP lab and confirms no ports are blocked.
4. **Clean checks:** jumphost and cp1 are all OPEN with exit 0; a port with no listener reports REFUSED.
5. **Firewall drop:** adds a temporary iptables DROP on Prism Central tcp/9440. cp1 must exit 1
   with exactly that one row FILTERED.
6. **Remote runner:** with the drop still in place, all 6 nodes are reached via the fake-SSH transport,
   none SSH-FAIL, and the merged CSV has exactly 6 FILTERED rows (every node → PC 9440). The drop is
   then removed and cp1 is back to all OPEN. (Only a one-line note is printed for this step.)
7. **Final remote run:** all 6 nodes OK, "Blocked paths: none", exit 0. This is the table you see.
8. **Teardown:** lab stopped and removed.

## 7. Simulating a blocked port (demo)

Nothing is blocked by default. To show what a firewall drop looks like, block a port
yourself. The example here is **port 9400 on Prism Central**.
The labs used here are described in full in sections 11 (fixed lab) and 12 (your own site IPs).
When you're done, stop everything as described in section 14.

**First, decide whether the port is one the checker already tests.**

- **A port already in the matrix** (9440, 6443, 2379, 3260 and so on; see section 4):
  just block it. The listener and the check already exist.
- **Any other port, such as 9400:** the block needs a **listener** (something answering on 9400)
  and a **check** (a rule that tests 9400). Otherwise nothing tests it and the result
  doesn't change. Add the check with `--rule`:

```
--rule "all | PC | 9400 | tcp | Demo: custom port on Prism Central"
#       who  target port  proto description       (all = every role, or bastion / cp / worker / nodes)
```

### Option A: site lab (easiest, no file edits)

`--block` adds the iptables DROP **and** a listener on that port automatically.

```bash
lab/site-lab.sh up site.env --block 10.0.0.10:9400            # or prism-central:9400
lab/site-lab.sh check site.env --rule "all | PC | 9400 | tcp | Demo: custom port on Prism Central"
lab/site-lab.sh down
```

For a port already in the matrix, the `--rule` part isn't needed:
`make site-test ENV=site.env BLOCK="10.0.0.10:9440"`.

### Option B: fixed lab, by editing `lab/docker-compose.yml`

Add the port to `LISTEN_PORTS` (so something answers on it) **and** to `BLOCK_PORTS`
(so it gets dropped), inside `environment:` on one line:

```yaml
  prism-central:
    <<: *node
    hostname: prism-central
    environment: { LISTEN_PORTS: "9440,9400", BLOCK_PORTS: "9400" }
    networks: { nkp: { ipv4_address: 172.28.10.10 } }
```

```bash
docker compose -f lab/docker-compose.yml config --quiet && echo "compose OK"   # catches YAML typos
docker compose -f lab/docker-compose.yml up -d --build --force-recreate        # rules apply at start
docker compose -f lab/docker-compose.yml logs prism-central | grep 9400        # "firewall DROP tcp/9400"

# one node
docker compose -f lab/docker-compose.yml exec jumphost /lab/nkp-port-check.sh --role bastion \
  --env-file /lab/lab.env --rule "all | PC | 9400 | tcp | Demo: custom port on Prism Central"
# every node
SSH_CMD=./lab/lab-ssh.sh ./nkp-remote-check.sh -i lab/inventory.txt -e lab/lab.env -- \
  --rule "all | PC | 9400 | tcp | Demo: custom port on Prism Central"
```

Expected:
```
PC   172.28.10.10   9400   tcp   FILTERED  Demo: custom port on Prism Central
Blocked paths:
  cp1       -> 172.28.10.10   9400/tcp  FILTERED
  ...       (one line per node, including the jumphost)
```

Common mistakes:
- **`BLOCK_PORTS` on its own line under the service, outside `environment:`:** you get
  `services.prism-central.BLOCK_PORTS ... schema`.
- **Mixing `{ ... }` with extra lines:** you get `mapping values are not allowed`.
- **Forgetting `--force-recreate`:** the old rules stay.

Undo it by putting the line back to `environment: { LISTEN_PORTS: "9440" }`, then
`up -d --force-recreate`. Leave it out before running `make test`: the self-test expects a clean lab.

### Option C: block and unblock live (no restart)

This works on any running lab container, because they all have `NET_ADMIN`. The port still needs a
listener. 9400 only has one if you added it in A or B; 9440 always has one.

```bash
docker compose -f lab/docker-compose.yml exec prism-central iptables -A INPUT -p tcp --dport 9400 -j DROP   # block
docker compose -f lab/docker-compose.yml exec cp1 bash -c \
  'timeout 2 bash -c "exec 3<>/dev/tcp/172.28.10.10/9400" && echo OPEN || echo "rc=$?"'                  # rc=124
docker compose -f lab/docker-compose.yml exec prism-central iptables -D INPUT -p tcp --dport 9400 -j DROP   # unblock
#  -> same check now prints OPEN
```

### What each setup shows

| Listener on 9400? | Blocked? | Result |
|---|---|---|
| yes | no  | OPEN |
| yes | yes | **FILTERED** (firewall drop) |
| no  | no  | REFUSED (firewall open, service not running) |
| no  | yes | FILTERED |

## 8. Dry run: firewall request without any infra

```bash
cp examples/site.env.example site.env       # fill in the real values
make dry-run                                # -> results/plan-{bastion,cp,worker}.csv
# or per role:
./nkp-port-check.sh --role cp --dry-run --env-file site.env --csv cp-plan.csv
./nkp-port-check.sh --role worker --dry-run                  # no IPs -> <PC>, <VIP> placeholders
```

`docs/nkp-port-matrix.csv` is a ready-made 49-rule matrix covering all three roles,
with placeholders and the NodePort range as one row.

## 9. Checking a single machine

Run it **on** the source machine (the path a firewall sees depends on the source IP):

```bash
./nkp-port-check.sh --role bastion --env-file site.env
./nkp-port-check.sh --role cp --pc 10.0.0.10 --pe 10.0.0.20 --dsip 10.0.0.21 \
    --vip 10.0.1.50 --cp-nodes 10.0.1.11,10.0.1.12,10.0.1.13 \
    --workers 10.0.1.21,10.0.1.22 --csv cp1.csv
./nkp-port-check.sh --role worker --env-file site.env --fail-only   # only problems
```

Sample output:

```
NKP port check  role=worker  host=worker1  timeout=2s
GROUP      TARGET              PORT  PROTO RESULT    DESCRIPTION
PC         172.28.10.10        9440  tcp   OPEN      CAPX + Nutanix CCM -> Prism Central API
DSIP       172.28.10.21        3205  tcp   FILTERED  Nutanix Volumes iSCSI redirect/discovery
ALL_NODES  172.28.10.42        179   tcp   FILTERED  Calico BGP
OPEN: 39   REFUSED (fw open, no listener): 0   BLOCKED/FAILED: 2   SKIPPED: 6
```

## 10. Checking every node from the jumpbox (no manual login)

From the jumpbox alone you can only test jumpbox → X. Node → node and node → Nutanix
paths must run *from* each node. `nkp-remote-check.sh` does that over SSH, with nothing
installed on the nodes: the script is streamed with `ssh host "bash -s"`.

```bash
cp examples/inventory.example.txt inventory.txt     # <host> <cp|worker|bastion> [user]
./nkp-remote-check.sh -i inventory.txt -e site.env -u nutanix --local
#   --local   also run the bastion checks on this jumpbox
#   -p 10     check 10 nodes in parallel (default 5)
#   -k key    SSH private key
#   -- ...    extra args for the checker, e.g. -- --timeout 5
SSH_CMD="ssh -J admin@bastion2" ./nkp-remote-check.sh ...   # through another jump host
```

Output: `results/<host>.log` (table per node), `results/all-results.csv` (merged),
and a summary:

```
NODE         STATUS   OPEN REFUSED BLOCKED SKIP
10.0.1.11    BLOCKED    57       0       2    5
10.0.1.253   OK          9       0       0    0
Blocked paths:
  cp1      -> 10.0.0.21   3205/tcp  FILTERED
  cp1      -> 10.0.1.23    179/tcp  FILTERED
```

If NKP nodes don't exist yet, run this against temporary VMs in the same subnets and
security policies.

## 11. Docker lab: fixed lab IPs

Every component is a container on `172.28.10.0/24` listening on its real ports
(details in `lab/README.md`):

| Container | IP | Listens on |
|-----------|----|-----------|
| jumphost | 172.28.10.5 | runs the checks |
| prism-central | .10 | 9440 |
| prism-element | .20 | 9440 |
| data-services-ip | .21 | 3260, 3205 |
| cp1 / cp2 / cp3 | .31 / .32 / .33 | 22, 6443, 2379-2380, 10250, 10257, 10259, 179, 5473, 1338, 10256, NodePorts |
| worker1 / worker2 | .41 / .42 | 22, 10250, 179, 5473, 1338, 10256, NodePorts |
| cp-vip | .50 | 6443 |
| registry | .60 | 443 (`registry.nkp.lab`) |

```bash
make lab-up
docker compose -f lab/docker-compose.yml exec worker1 \
    /lab/nkp-port-check.sh --role worker --env-file /lab/lab.env
SSH_CMD=./lab/lab-ssh.sh ./nkp-remote-check.sh -i lab/inventory.txt -e lab/lab.env
make lab-down
```

Nothing is blocked by default, so a fresh lab reports every node OK.

- **Simulate a firewall drop:** add `BLOCK_PORTS` to that service, e.g.
  `environment: { LISTEN_PORTS: "9440", BLOCK_PORTS: "9440" }` on `prism-central`, then
  `docker compose -f lab/docker-compose.yml up -d --force-recreate` → **FILTERED**.
- **Simulate "service not installed yet":** remove it from `LISTEN_PORTS` → **REFUSED**.

## 12. Docker lab: your own site IPs

`lab/site-lab.sh` reads `site.env` and gives each container **the exact IP from it**
(PC, PE, DSIP, VIP, every CP node and worker), plus a jumphost and a registry. The
registry answers to every name in `REGISTRY`, so `ghcr.io` etc. resolve to the lab.

```bash
cp examples/site.env.example site.env                   # sample IPs, edit freely
make site-test ENV=site.env                             # up + check + down (all OK)
make site-test ENV=site.env BLOCK="10.0.0.10:9440 cp-vip:6443"   # your own drops

lab/site-lab.sh up site.env [--block <ip|name>:<port> ...]
lab/site-lab.sh check site.env
lab/site-lab.sh shell 10.0.1.11       # shell inside cp1
lab/site-lab.sh down
```

- It works out the smallest Docker subnet that covers all your IPs (e.g. `10.0.0.0/23`), with the gateway at
  the top of the range.
- The jumphost and registry go on free IPs at the top of the subnet, or you can set `JUMPHOST=` /
  `LAB_REGISTRY_IP=` in `site.env`.
- Nothing is blocked unless you pass `--block` / `BLOCK=`.
- DNS and NTP aren't simulated (they would need real servers).
- Choose sample IPs that don't overlap your LAN or VPN. Docker refuses overlapping subnets.
- Generated files go in `lab/generated/` (compose file, `lab.env`, inventory, IP→container map).

## 13. Plain Docker only (no make / compose)

The same test with nothing but `docker` commands. Run from the project root.

**1. Build the image once**
```bash
docker build -t nkp-port-lab -f lab/Dockerfile .
```

**2. Create a network and start the targets with your IPs**
```bash
docker network create --subnet 10.0.0.0/23 nkp-net

docker run -d --name pc   --net nkp-net --ip 10.0.0.10 --cap-add NET_ADMIN -e LISTEN_PORTS=9440 nkp-port-lab
docker run -d --name pe   --net nkp-net --ip 10.0.0.20 -e LISTEN_PORTS=9440 nkp-port-lab
docker run -d --name dsip --net nkp-net --ip 10.0.0.21 -e LISTEN_PORTS=3260,3205 nkp-port-lab
docker run -d --name vip  --net nkp-net --ip 10.0.1.50 -e LISTEN_PORTS=6443 nkp-port-lab
docker run -d --name cp1  --net nkp-net --ip 10.0.1.11 \
  -e LISTEN_PORTS=22,6443,2379,2380,10250,10257,10259,179,5473,1338,10256 nkp-port-lab
docker run -d --name jumphost --net nkp-net --ip 10.0.1.253 nkp-port-lab
```
`LISTEN_PORTS` makes each container listen on its real ports (via `lab/entrypoint.sh` in the image).
`--cap-add NET_ADMIN` on `pc` is only there so you can block a port on it in step 5.

**3. Check one port by hand**
```bash
docker exec jumphost bash -c \
  'timeout 2 bash -c "exec 3<>/dev/tcp/10.0.0.10/9440" && echo OPEN || echo "rc=$?"'
```

**4. Run the full checker from a container**
```bash
docker exec jumphost /lab/nkp-port-check.sh --role bastion \
  --pc 10.0.0.10 --vip 10.0.1.50 --cp-nodes 10.0.1.11 --registry none --timeout 2

docker exec cp1 /lab/nkp-port-check.sh --role cp \
  --pc 10.0.0.10 --pe 10.0.0.20 --dsip 10.0.0.21 --vip 10.0.1.50 \
  --cp-nodes 10.0.1.11 --registry none --timeout 2
```
`--registry none` skips the registry checks, since no registry container runs here.

**5. Simulate a firewall block (no restart needed)**
```bash
docker exec pc iptables -A INPUT -p tcp --dport 9440 -j DROP      # block
docker exec jumphost bash -c 'timeout 2 bash -c "exec 3<>/dev/tcp/10.0.0.10/9440" && echo OPEN || echo "rc=$?"'
#  -> rc=124  (FILTERED)
docker exec pc iptables -D INPUT -p tcp --dport 9440 -j DROP      # unblock
```
Alternatively, start a container with `-e BLOCK_PORTS=9440 --cap-add NET_ADMIN` to have the port blocked from the start.

**6. Clean up:** see section 14.

Any IPs work, as long as they're inside the `--subnet` you created and don't overlap your LAN or VPN.

## 14. Stopping and cleaning up

Use the command that matches how you started the containers (from the project root):

| Started with | Stop with |
|--------------|-----------|
| `make test --keep`, `make lab-up`, `docker compose -f lab/docker-compose.yml up` | `docker compose -f lab/docker-compose.yml down` |
| `lab/site-lab.sh up` / `make site-up` | `lab/site-lab.sh down` (or `make site-down`) |
| plain `docker run` (section 13) | `docker rm -f pc pe dsip vip cp1 jumphost && docker network rm nkp-net` |

`make test` and `make site-test` clean up after themselves.

**Not sure which one is running?** This removes every lab container and network, and nothing else:
```bash
docker ps -a --format '{{.Names}}' | grep -E '^(lab-|nkp-site-lab-)|^(pc|pe|dsip|vip|cp1|jumphost)$' | xargs -r docker rm -f
docker network ls --format '{{.Name}}' | grep -E '^(lab_nkp|nkp-site-lab_site|nkp-net)$' | xargs -r docker network rm
```

Check:
```bash
docker ps            # no lab containers
docker network ls    # lab_nkp / nkp-site-lab_site / nkp-net gone
```

The `nkp-port-lab` image is kept, so the next run starts quickly. To remove it: `docker rmi nkp-port-lab`.

## 15. After NKP is installed: Kubernetes DaemonSet

There are two DaemonSets (control-plane nodes and workers). Both use `hostNetwork: true`, so checks
use each node's own IP, and results come back through `kubectl logs`. No SSH is involved. See `k8s/README.md`.

```bash
kubectl create ns nkp-port-check
kubectl -n nkp-port-check create configmap nkp-port-check-script --from-file=nkp-port-check.sh
kubectl -n nkp-port-check create configmap nkp-port-check-env --from-env-file=site.env
kubectl apply -f k8s/nkp-port-check-daemonset.yaml
kubectl -n nkp-port-check logs -l app=nkp-port-check --prefix --tail=-1 | grep -E "FILTERED|OPEN:"
kubectl delete ns nkp-port-check
```

## 16. Make targets

| Target | What it does |
|--------|--------------|
| `make test` / `test-keep` / `test-nolab` | self-test (`test-all.sh`) |
| `make dry-run` | plan CSVs from `site.env` into `results/` |
| `make remote` | remote runner with `inventory.txt` + `site.env`, plus local bastion checks |
| `make lab-up` / `lab-down` | fixed-IP lab |
| `make site-up ENV=site.env [BLOCK="ip:port ..."]` | site-IP lab up |
| `make site-check ENV=site.env` | run checks in the site-IP lab |
| `make site-down` | remove the site-IP lab |
| `make site-test ENV=site.env [BLOCK=...]` | up, check, down in one go |

## 17. Script reference

**`nkp-port-check.sh`**

```
--role bastion|cp|worker   (required)
--pc --pe --dsip --vip      targets (IP or FQDN)
--cp-nodes --workers        comma-separated node IPs
--registry                  comma list, host or host:port (default: docker.io, ghcr.io, quay.io, registry.k8s.io; "none" = skip)
--dns --ntp                 comma lists
--env-file FILE             read the targets above from FILE (PC=, PE=, ...)
--rules FILE                custom port matrix
--rule "R | G | P | proto | desc"   add one extra check (repeatable)
--timeout N                 seconds per check (default 3)
--csv FILE | --csv -        CSV to a file, or to stdout (table then goes to stderr)
--fail-only                 print only blocked rows
--dry-run                   plan only, no traffic
```

**`nkp-remote-check.sh`**

```
-i inventory  -e site.env  [-u user] [-k key] [-p parallel] [-o outdir] [--local] [-- checker args]
SSH_CMD=...   custom transport (default: ssh -o BatchMode=yes -o ConnectTimeout=8)
```

**`lab/site-lab.sh`**

```
up <site.env> [--block <ip|name>:<port>]...  |  check <site.env> [--rule ...]  |  shell <ip|name>  |  down
```

## 18. Troubleshooting

| Symptom | Fix |
|---------|-----|
| `make: No rule to make target 'site-test'` | You have an older copy. Re-download the zip and run `unzip -o nkp-port-check.zip` (`-o` overwrites). Check with `ls lab/site-lab.sh`. |
| `zsh: no matches found: ...*.zip` | No file matched that path. Find the zip with `mdfind -name nkp-port-check \| grep '\.zip$'`. |
| Everything FILTERED from a node | Host firewall (`firewalld`/`ufw`), a Flow security policy, or the wrong subnet/VLAN. |
| REFUSED on 6443 / 2379 before install | Expected: the path is open, nothing listens yet. |
| `SSH-FAIL` in the remote summary | Key auth not set up, wrong user, or host unreachable. See `results/<host>.log`. |
| Lab: `temporary DROP added` fails, or a `BLOCK_PORTS` port still shows OPEN | Containers need `NET_ADMIN`; the entrypoint prints a WARNING if iptables can't apply a rule. Recreate with `--force-recreate` after editing compose. |
| Site lab: `Pool overlaps` | Your sample subnet collides with the LAN, VPN or another Docker network. Pick other IPs. |
| Lab image build fails | Docker needs to reach Docker Hub and the Debian mirrors. See `results/lab-build.log` / `lab/generated/build.log`. |
| No `timeout` on macOS | Handled automatically (gtimeout → perl). `brew install coreutils` is optional. |

## 19. Tested results

- **Sandbox (Linux):** `test-all.sh` passed 26/26 with the clean-by-default lab. The site-IP lab with
  `examples/site.env.example` and no `--block` reported all 7 machines OK (exit 0); custom drops
  (PC 9440, VIP 6443) were detected. The macOS fallback was verified by hiding GNU `timeout`.
- **macOS (Apple Silicon, Docker), earlier version with two built-in drops:** `make test` passed 22/22,
  a manual `BLOCK_PORTS: "9440"` on prism-central was caught from every node, and
  `make site-test ENV=site.env` ran all 12 containers on `10.0.0.0/23`:

```
10.0.1.11-13   BLOCKED  57 open / 2 blocked   (DSIP 3205, worker3 179)
10.0.1.21-22   BLOCKED  50 open / 2 blocked
10.0.1.23      BLOCKED  51 open / 1 blocked   (does not test itself)
10.0.1.253     OK        9 open (jumphost)
```

## 20. Sources and caveats

- Prism Central 9440 from the management cluster and from Kubernetes nodes: Nutanix CAPX and
  CCM docs on opendocs.nutanix.com (`capx/latest/port_requirements`, `ccm/latest/requirements`).
- Kubernetes component ports (22, 179, 1338, 2379-2380, 5473, 6443, 10250-10259, NodePorts):
  NKP (formerly DKP) ports documentation.
- The official matrix is at portal.nutanix.com → *Ports and Protocols* → *Nutanix Kubernetes Platform*.
  That page renders with JavaScript and couldn't be read automatically, so **verify
  `rules/nkp-default-rules.txt` against it for your NKP version** and adjust (CSI, Files/NFS,
  Objects, monitoring or air-gapped registry ports may differ).
- UDP can't be confirmed without a listener. DNS is verified with `dig`/`nslookup`; NTP and VXLAN show SKIP.
- The checks test reachability from the source IP. They don't prove the remote service is healthy.
