kube-bench v0.17.0's `cfg/k3s-cis-1.11`, with one change: every
`journalctl -m -u k3s [-u k3s-agent] |` audit reads
`/var/lib/rancher/k3s/k3s-startup.log` instead. k3d nodes have no systemd
journal (k3s logs to the container's output), so the stock checks find no
flags and fail. `scripts/kube-bench.sh` writes that file from `docker logs`
before each run.
