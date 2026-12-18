# k8s/: post-install check without SSH

`nkp-port-check-daemonset.yaml` runs `nkp-port-check.sh` on **every NKP node**:

- `nkp-port-check-cp`: control-plane nodes (`--role cp`)
- `nkp-port-check-worker`: all other nodes (`--role worker`)

Both use `hostNetwork: true`, so each check leaves from the node's own IP, which is
what the firewall sees. They tolerate all taints, request 10m CPU / 16Mi memory,
and `sleep` after the check so the logs stay readable.

## Run

```bash
kubectl create ns nkp-port-check
kubectl -n nkp-port-check create configmap nkp-port-check-script --from-file=nkp-port-check.sh
kubectl -n nkp-port-check create configmap nkp-port-check-env --from-env-file=site.env
kubectl apply -f k8s/nkp-port-check-daemonset.yaml

kubectl -n nkp-port-check get pods -o wide
kubectl -n nkp-port-check logs -l app=nkp-port-check --prefix --tail=-1            # full tables
kubectl -n nkp-port-check logs -l app=nkp-port-check --prefix | grep -E "FILTERED|EXIT="

kubectl delete ns nkp-port-check                                                     # cleanup
```

`site.env` is the same file used everywhere else (`PC=`, `PE=`, `DSIP=`, `VIP=`,
`CP_NODES=`, `WORKERS=`, `REGISTRY=`, `DNS=`, `NTP=`). Inline `# comments` are not
allowed in `--from-env-file`, so strip them first:
`sed 's/[[:space:]]*#.*//' site.env | grep . > site.k8s.env`

## Notes

- **Air-gapped:** change `image:` to your mirror. Any image with bash and coreutils works.
- **Pods show `EXIT=1`:** at least one path is blocked from that node. Look for FILTERED rows.
- **Validated:** the manifest is valid YAML with two DaemonSets, but it hasn't been applied to a live cluster yet. Try it on a test cluster first.
