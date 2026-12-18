# lab/: Docker labs for nkp-port-check

Simulates an NKP + Nutanix environment on one machine. Each component is a
container built from the same image (`lab/Dockerfile`, Debian slim + netcat +
iptables) and configured through two environment variables:

| Variable | Effect |
|----------|--------|
| `LISTEN_PORTS` | ports to listen on (`9440`, `2379,2380`, `30000-32767` → first/middle/last) |
| `BLOCK_PORTS`  | ports dropped with iptables → the checker reports **FILTERED** |

`entrypoint.sh` applies the drops, then starts one `nc -lk` listener per port.
Containers get `NET_ADMIN` only so iptables works.

## Two labs

### 1. Fixed lab: `docker-compose.yml` (172.28.10.0/24)

| Container | IP | Notes |
|-----------|----|-------|
| jumphost | 172.28.10.5 | runs checks as `bastion` |
| prism-central | 172.28.10.10 | 9440 |
| prism-element | 172.28.10.20 | 9440 |
| data-services-ip | 172.28.10.21 | 3260, 3205 |
| cp1-cp3 | 172.28.10.31-33 | control-plane ports |
| worker1-2 | 172.28.10.41-42 | worker ports |
| cp-vip | 172.28.10.50 | 6443 |
| registry | 172.28.10.60 | 443, alias `registry.nkp.lab` |

```bash
docker compose -f lab/docker-compose.yml up -d --build
docker compose -f lab/docker-compose.yml exec cp1 /lab/nkp-port-check.sh --role cp --env-file /lab/lab.env
SSH_CMD=./lab/lab-ssh.sh ./nkp-remote-check.sh -i lab/inventory.txt -e lab/lab.env
docker compose -f lab/docker-compose.yml down
```

Nothing is blocked by default. To demo a drop, add e.g.
`environment: { LISTEN_PORTS: "9440", BLOCK_PORTS: "9440" }` to `prism-central` and recreate with
`--force-recreate`. `../test-all.sh` uses this lab and adds its own temporary drop with `iptables`.

### 2. Site lab: `site-lab.sh` (your IPs)

Generates `lab/generated/docker-compose.yml` from a `site.env`, so containers
use your real or sample IPs:

```bash
lab/site-lab.sh up site.env                                # clean: nothing blocked
lab/site-lab.sh up site.env --block 10.0.0.10:9440 --block cp2:2379
lab/site-lab.sh check site.env                             # remote runner from the jumphost
lab/site-lab.sh shell 10.0.1.11                            # bash inside that component
lab/site-lab.sh down
```

How it works:
- **Subnet:** the smallest subnet covering every IP in `site.env` (never smaller than a /24), with the gateway at broadcast-1.
- **Jumphost and registry:** placed on free IPs at the top of the subnet, unless `JUMPHOST=` / `LAB_REGISTRY_IP=` is set.
- **Registry names:** the registry container gets every `REGISTRY` hostname as a network alias, and listens on every port used.
- **Generated files:** `generated/ip-map.txt` maps IP → container, so `lab-ssh.sh` and the inventory can use your IPs.
- **Blocks:** none unless you pass `--block`.
- **Not simulated:** DNS and NTP are left out (they would need real servers).

## `lab-ssh.sh`

A drop-in for `ssh` that uses `docker compose exec`. `nkp-remote-check.sh`
calls it via `SSH_CMD`. It honours `LAB_COMPOSE`, `LAB_PROJECT` and `LAB_MAP`.

## Base image

`BASE` defaults to `debian:bookworm-slim` and the packages are installed at build time.
If Docker Hub is unreachable, build any image that has bash, `nc` (OpenBSD),
`iptables` and `hostname`, then run with
`LAB_BASE=<your-image> LAB_INSTALL_PKGS=0`.
