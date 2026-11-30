# Performance & Resource Tuning

How the lab is tuned for a low-spec Linux host, and what stays at safe defaults
on macOS.

The stack runs eleven platform services plus two application workloads on a
single k3d node. That fits comfortably on a modern laptop, but a 16 GiB
DDR3-era machine with four cores will thrash unless memory, disk, and CPU are
bounded. This document records the tuning that is actually applied, why each
knob exists, and what is still deferred.

---

## 1. Machine profiles

| | Low-spec (Linux laptop) | High-spec (macOS M4 Pro) |
| :--- | :--- | :--- |
| **Host** | Intel i7-3630QM, 4C/8T, 16 GiB DDR3 | Apple M4 Pro, 32 GiB |
| **k3d config** | `k3d-config.yaml` | `k3d-config.macos.yaml` |
| **Container runtime** | Rootless Podman | OrbStack (Docker API) |
| **Kubelet resource caps** | Applied | Not applied |
| **Host zram / swappiness** | Applied via `scripts/host-tuning.sh` | Not applied |

The split is per file, not a runtime switch: the Makefile picks the config by
OS, so the Mac never receives the Linux-only kubelet arguments. Keep aggressive
tuning out of `k3d-config.macos.yaml`.

---

## 2. Kubelet tuning (`k3d-config.yaml`)

Applied as `--kubelet-arg` flags on `server:0`. Verify them inside the node:

```bash
podman exec k3d-dev-cluster-server-0 tr '\0' '\n' < /proc/1/cmdline | grep kubelet-arg
kubectl get node k3d-dev-cluster-server-0 -o jsonpath='{.status.allocatable}'
```

| Flag | Value | Why |
| :--- | :--- | :--- |
| `feature-gates` | `KubeletInUserNamespace=true` | Required for rootless Podman. |
| `container-log-max-size` | `10Mi` | Stops a chatty pod from filling nodefs with `/var/log/pods` files. |
| `container-log-max-files` | `2` | Caps log rotation per container at two files. |
| `eviction-hard` | `memory.available<1Gi,nodefs.available<10%,nodefs.inodesFree<5%` | Evicts before the node OOMs during a CI burst. |
| `image-gc-high-threshold` | `80` | Starts image GC at 80% disk use. |
| `image-gc-low-threshold` | `60` | Frees image space down to 60%. |
| `system-reserved` | `cpu=500m,memory=1Gi` | Keeps headroom for the host OS. |
| `kube-reserved` | `cpu=500m,memory=512Mi` | Keeps headroom for k3s itself. |

Result on the low-spec host: 7 allocatable CPUs and roughly 13 GiB allocatable
memory, with ~1.5 GiB reserved for the OS and k3s.

Log caps and eviction thresholds are the two that matter most in practice. A
cold start of all eleven services plus a pipeline is the worst case; without
them the node evicted PostgreSQL with exit 137.

---

## 3. Host tuning (`scripts/host-tuning.sh`)

Needs root. Run once after the host is provisioned, and again after a kernel or
zram-generator change:

```bash
sudo ./scripts/host-tuning.sh
```

The script is idempotent and applies:

1. **zram swap** via `systemd-zram-generator`: `min(ram / 2, 8192)` MiB, lz4.
   On a 16 GiB machine this gives 8 GiB of compressed swap.
2. **Swap sysctls**: `vm.swappiness=100`, `vm.page-cluster=0`. Both are correct
   for zram (swap is cheap and local; the kernel should use it early).
3. **thermald**, for thermal management on older Intel CPUs.
4. **A memory channel report** from `dmidecode`, to catch a single-stick DDR3
   configuration that halves memory bandwidth.

Verify:

```bash
swapon --show
zramctl
sysctl vm.swappiness vm.page-cluster
systemctl status thermald
```

The script is not part of `make deploy-all` because it needs `sudo` and touches
the host, not the cluster.

---

## 4. Service-level values

Resource limits in `helm/*/values.yaml` are sized for the low-spec host. The
current state is intentionally conservative:

| Service | Requests | Limits |
| :--- | :--- | :--- |
| Woodpecker server | 100m / 128Mi | 1000m / 512Mi |
| Woodpecker agent | — | — |
| PostgreSQL | 256Mi | 1024Mi |

Further caps are **deferred** and live on the `wip/perf-tuning` branch:

- PostgreSQL `shared_buffers=256MB`, `max_connections=50`.
- OpenObserve retention: logs 3 days, metrics 14 days.
- Gitea actions and cron disabled.
- Woodpecker `MAX_WORKFLOWS=1` with a 3 GiB memory ceiling.

Apply those only after the platform is stable; each one trades functionality
for headroom.

---

## 5. CI tuning

Two pipeline knobs exist for the slow host:

- **Kaniko `--snapshot-mode=redo`** on the backend. `time` is cheaper but
  interacts badly with the Gradle build; `redo` has been the stable choice.
- **`--compressed-caching=false`** and a 72h cache TTL on the shared
  `kaniko-cache` repository, to avoid recompressing large layers on every run.
- **`kubectl rollout status --timeout=300s`** in both deploy steps. The old
  180s timeout was shorter than a cold image pull plus JVM start on this
  hardware, so a successful build could still mark the pipeline failed.

The backend Kaniko step also disables the Kotlin compiler daemon:

```bash
./gradlew :ilmiya-app:bootJar -x test --no-daemon \
  -Pkotlin.compiler.execution.strategy=in-process; rm -rf /root/.kotlin/daemon
```

`--no-daemon` stops the Gradle daemon but not the Kotlin daemon. Kaniko scans
`/root/.kotlin/daemon`, and the daemon deletes its `*.run` lockfile between the
scan and the hash, which fails the snapshot with exit 1. The `-P` project
property forces in-process compilation, and the `rm -rf` removes any leftover
lockfile. `-D` does not work here: the Kotlin Gradle plugin reads a project
property, not a JVM system property.

---

## 6. Image pre-caching

Docker Hub pulls on this host can drop to tens of bytes per second. A 120s
helper-pod timeout then kills PVC provisioning or an image pull.

Warm the node's containerd cache before deploying:

```bash
make preload-images
```

`make cluster-up` also seeds the local registry and node cache. If a pull still
times out, pull directly into the node:

```bash
podman exec k3d-dev-cluster-server-0 \
  ctr -n k8s.io images pull docker.io/woodpeckerci/woodpecker-server:v3.21.0
```

---

## 7. Verification

```bash
make status
make healthcheck
```

Target: zero failed checks. A stale pipeline pod in `Unknown` state counts as a
failure; delete it:

```bash
kubectl delete pod <wp-pod> --force --grace-period=0
```

---

## 8. Troubleshooting

### Node flaps between `Ready` and `EOF` after `k3d cluster start`

Symptom: `kubectl` alternates between `Ready` and `Unable to connect to the
server: EOF` or `connection refused` on `:6443`.

Cause: the k3d load balancer and server port-forward come up out of order after
a raw start.

Fix:

```bash
k3d cluster stop dev-cluster
k3d cluster start dev-cluster
kubectl wait --for=condition=Ready node --all --timeout=180s
```

PVC data is preserved.

### PostgreSQL OOM-killed on cold start

Symptom: `postgres-0` exits 137 while all services boot together.

Cause: no zram, a full 512 MiB swap file, and `vm.swappiness=100` on a 16 GiB
machine.

Fix: run `sudo ./scripts/host-tuning.sh`, then restart the cluster. Keep the
kubelet eviction threshold in place so the node sheds load instead of OOMing.

### App pods stuck in `ImagePullBackOff`

Symptom: `ilmiya-backend` or `ilmiya-frontend` cannot pull `:latest`.

Cause: a fresh registry has no application images; CI builds them.

Fix: activate the repository in Woodpecker
(`https://woodpecker.localhost/repos`) and run the pipeline on `main`.

### Woodpecker server wedged after a manual SQLite edit

Symptom: pod is `Running` but never `Ready`, no logs, probe gets connection
refused.

Cause: the database file was replaced under a live connection.

Fix: force-delete the pod so the server reopens the file:

```bash
kubectl delete pod woodpecker-server-0 --force --grace-period=0
```

---

## 9. Known limits

- Single node, no agents: every workload shares one kubelet and one disk.
- Local-path storage: PVCs are pinned to this host; there is no replication.
- Rootless Podman: no privileged containers, and the Podman socket mount is
  Linux-only.
- The pending Woodpecker migration `remove-sqlite-legacy-inline-unique` is
  optional for a fresh database. Enable it with
  `WOODPECKER_MIGRATIONS_ALLOW_LONG` only if you need the legacy cleanup.
