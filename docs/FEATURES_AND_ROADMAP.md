# Features and Roadmap: Local Kubernetes DevOps Laboratory

This document outlines the architectural features, current capabilities, and strategic roadmap for the `ed-devops` local Kubernetes platform.

---

## 1. Executive Summary & Architecture Vision

`ed-devops` is an enterprise-grade, rootless-compatible local DevOps and GitOps platform. It simulates real-world production engineering environments on a local workstation using lightweight, open-source technologies:
- **Zero-Warning Local TLS** (`mkcert`) on **Standard Ports (`80` / `443`)**
- **Rootless Podman + k3d (k3s)** with cgroup v2 delegation
- **In-Cluster CI/CD Engine** (Woodpecker CI with dynamic Kubernetes agent pods & Kaniko rootless image builds)
- **Self-Hosted Git Forge** (Gitea with automated webhooks and OAuth2)
- **Enterprise Secret & Config Management** (HashiCorp Vault with Kubernetes Auth & Consul KV)
- **Autonomous Resource Maintenance** (Scheduled build discarding, image pruning, and volume cleanup)
- **Unified Observability & Telemetry** (OpenObserve standalone engine + Fluent Bit DaemonSet log & metric shipper)

```mermaid
graph TD
    User([Developer / Browser]) -->|HTTPS Port 443 / HTTP Port 80| Traefik[Traefik Ingress Controller]
    
    subgraph K3sCluster [k3d Kubernetes Cluster: dev-cluster]
        Traefik --> Woodpecker[Woodpecker CI]
        Traefik --> Gitea[Gitea Forge]
        Traefik --> OpenObserve[OpenObserve Unified Observability]
        Traefik --> Vault[HashiCorp Vault]
        Traefik --> Consul[HashiCorp Consul]
        Traefik --> Apps[Applications: Backend & Frontend]
        
        FluentBit[Fluent Bit DaemonSet] -->|Container Logs & Host Metrics| OpenObserve
        Gitea -->|Webhooks & OAuth| Woodpecker
        Woodpecker -->|Kubernetes Pods| Kaniko[Kaniko Builder]
        Kaniko -->|Push Images| Registry[Local Registry :5000]
        Woodpecker -->|Continuous Delivery Rollout| Apps
        Vault -->|Inject Secrets| Apps
    end
```

---

## 2. Platform Capability Matrix

| Capability | Current State | Target Future State | Status |
| :--- | :--- | :--- | :--- |
| **Container Engine** | Rootless Podman 4/5 + k3d | Rootless Podman + k3d | ✅ Implemented |
| **Ingress & Networking** | Traefik Ingress (Ports 80/443), mkcert TLS | Gateway API / Traefik Ingress | ✅ Implemented |
| **CI/CD Engine** | Woodpecker CI + Kubernetes Backend Agents | Declarative Pipelines & Matrix Builds | ✅ Implemented |
| **Git Forge & Auth** | Gitea (OAuth2 & Webhooks) | Multi-org & Team Access Control | ✅ Implemented |
| **Secret Management** | Vault KV-v2 + K8s Auth Injector | Vault Auto-rotation & Dynamic DB Credentials | ✅ Implemented |
| **Observability** | OpenObserve + Fluent Bit (Cluster Logs & Metrics) | Spring Boot Micrometer Dashboards & Alert Rules | ✅ Implemented |
| **Storage Lifecycle** | Autonomous Build & Image Cleanup CronJob | Autonomous Cleanup + Metrics Alerting | ✅ Implemented |
| **Resource Footprint** | Low-spec kubelet profile (log caps, eviction, image GC, 1.5 GiB reserved) + host zram | Adaptive profiles per machine class | ✅ Implemented |
| **Developer Experience** | Healthcheck (`make healthcheck`), Lint (`make lint`), Worktrees (`make worktree`) | One-click local disaster recovery drill | ✅ Implemented |

---

## 3. Strategic Improvement Roadmap

### Milestone 1: CI/CD Build Optimization & Performance
**Objective**: Drastically reduce build times, preserve network bandwidth, and provide rich test analytics.
**Status**: ✅ **Completed**

1. **Kaniko Remote Layer Caching** (✅ Completed):
   - Enabled `--cache=true` and `--cache-repo=k3d-dev-registry:5000/kaniko-cache` in Woodpecker pipelines with `--cache=true`.
   - Cache intermediate Dockerfile layers directly inside the local registry.
   - Accelerates container build times by 5x to 10x for recurring commits.
2. **Persistent Volume Caching for Frontend & Backend** (✅ Completed):
   - Provisioned persistent storage for Flutter packages (`/root/.pub-cache` via `jenkins-flutter-cache-pvc`).
   - Persistent volume storage configured for Gradle caches (`jenkins-gradle-cache-pvc`).
   - Eliminates re-downloading Flutter and Gradle dependencies across clean builds.
3. **JUnit Test Report Analytics** (✅ Completed):
   - Integrated `junit testResults: '**/build/test-results/test/*.xml'` into backend deployment pipeline.
   - Exposes test execution trends, pass/fail ratios, and failure stack traces directly in the Woodpecker pipeline view.

---

### Milestone 2: Developer Experience (DX) & Quality Assurance
**Objective**: Enhance developer workflow velocity and provide automated verification.
**Status**: ✅ **Completed**

1. **Unified Health Check (`make healthcheck`)** (✅ Completed):
   - Automated script `scripts/healthcheck.sh` that validates:
     - Kubernetes cluster and node readiness
     - Ingress routes and TLS certificates (`*.localhost`)
     - System APIs: Vault (unsealed), Consul (leader elected), OpenObserve (`ok`), Woodpecker (HTTP 200), Gitea (HTTP 200)
     - Application Ingress & Spring Boot Actuator status
     - PostgreSQL database ping and user connections
     - Pod health & abnormal restart detection across all namespaces
2. **Automated Worktree Helper (`make worktree BRANCH=<name>`)** (✅ Completed):
   - Automated helper `scripts/worktree-helper.sh` ensuring `origin/main` is fetched before branching into isolated worktrees.
3. **Static Analysis & Linting (`make lint`)** (✅ Completed):
   - Automated script `scripts/lint.sh` validating:
     - Shell script syntax across all `scripts/*.sh` (`bash -n`)
     - Helm chart validation (`helm lint helm/postgres`)
     - YAML validation across all Helm values and Kubernetes manifests
     - Kubernetes manifest dry-run validation (`kubectl apply --dry-run=client -R -f manifests/`)

---

### Milestone 3: Observability & Telemetry Stack
**Objective**: Full visibility into cluster resource consumption, application performance, and access logs.
**Status**: ✅ **Implemented**

1. **Unified Log & Metric Engine (OpenObserve + Fluent Bit)** (✅ Completed):
   - Deployed single-binary OpenObserve (`openobserve.localhost`) with persistent storage on k3s local-path and zero-warning TLS.
   - Deployed Fluent Bit DaemonSet collecting stdout/stderr container logs from all pods across all namespaces (`k8s_logs`).
   - Node and host telemetry collected via `node_exporter_metrics`.
   - Integrated OpenObserve UI into local wildcard TLS ingress (`https://openobserve.localhost`).
2. **Spring Boot Application Telemetry (`ilmiya-backend`)** (✅ Completed):
   - Scrapes Actuator Micrometer metrics (`/actuator/prometheus`) directly into OpenObserve via Fluent Bit.
   - Monitors JVM Heap usage, Garbage Collection pauses, thread pool saturation, and HikariCP connection pool metrics.
   - Tracks HTTP request latency percentiles (p50, p95, p99) and response code distributions (2xx, 4xx, 5xx).
3. **Dashboards & Visualizations** (✅ Completed):
   - Automated provisioning script (`scripts/setup-openobserve-dashboards.sh`) to seed production-grade dashboards.
4. **Frontend Telemetry & Web Vitals (`ilmiya-frontend`)** (⚪ Planned):
   - Stream Nginx access logs with structured request attributes (client IP, latency, HTTP method, user agent).
5. **Advanced Alert Thresholds & RCA** (⚪ Planned):
   - Configure alert rules (e.g. JVM memory > 85%, HTTP 5xx error spikes, or container CrashLoopBackOff events).

---

### Milestone 4: GitOps Standardization & Manifest Architecture (✅ Completed)
**Objective**: Eliminate imperative rollouts and achieve fully automated GitOps synchronization.

1. **Kustomize App Manifests Architecture** (✅ Completed):
   - Refactored `manifests/apps/ilmiya-backend` and `manifests/apps/ilmiya-frontend` from monolithic manifests to structured Kustomize bases (`base/`) and environment overlays (`overlays/local/`).
   - Split manifests into standard resources (`deployment.yaml`, `service.yaml`, `serviceaccount.yaml`, `kustomization.yaml`).
   - Standardized resource limits, health probes, labels, and image tag overrides.
2. **Continuous Delivery Rollout** (✅ Completed):
   - The Woodpecker deploy step runs `kubectl rollout restart` and `kubectl rollout status --timeout=300s` for the application deployment after Kaniko pushes the image.
   - The 300s timeout covers a cold image pull plus JVM start on the low-spec host; 180s was shorter than a real cold start.
   - ArgoCD and ArgoCD Image Updater were evaluated but are not part of the current stack; delivery is pipeline-driven.
3. **CI/CD & Lint Integration** (✅ Completed):
   - Integrated Kustomize package dry-run validation into platform static analysis (`scripts/lint.sh`, `make lint`).
   - Updated `Makefile` targets (`deploy-apps`, `deploy-argocd-image-updater`, `seed-images`, `preload-images`) supporting the new manifest structure.

---

### Milestone 5: Database Resilience & Disaster Recovery
**Objective**: Guarantee state persistence, safety, and smooth schema evolution.

1. **Automated PostgreSQL Backup & Retention**:
   - Implement scheduled `pg_dump` backups with gzip compression.
   - Support automated restore verification drills.
2. **Database Migration Pre-Flight Checks**:
   - Add automated Flyway/Liquibase schema validation in CI pipelines before triggering application rollouts.

---

## 6. Low-Spec Performance Profile (✅ Completed)

**Objective**: Run the full platform on a 16 GiB, four-core, thermally limited Linux laptop without OOM churn or disk saturation.

1. **Kubelet Resource Bounds** (✅ Completed):
   - `container-log-max-size=10Mi` and `container-log-max-files=2` bound `/var/log/pods` growth.
   - `eviction-hard` at `memory.available<1Gi`, `nodefs.available<10%`, `nodefs.inodesFree<5%`.
   - Image GC at 80/60 percent keeps the node disk lean.
   - `system-reserved` (500m / 1Gi) and `kube-reserved` (500m / 512Mi) keep ~1.5 GiB for the OS and k3s.
   - Applied only in `k3d-config.yaml`; the macOS config keeps safe defaults.
2. **Host Tuning** (✅ Completed):
   - `scripts/host-tuning.sh` configures zram (lz4, half of RAM capped at 8 GiB), zram-appropriate swappiness, and thermald.
3. **CI Stability on Slow Hardware** (✅ Completed):
   - Backend Kaniko build disables the Kotlin compiler daemon (`-Pkotlin.compiler.execution.strategy=in-process`) and clears `/root/.kotlin/daemon`, fixing the snapshot race that failed the build with exit 1.
   - Deploy steps use a 300s rollout timeout.
   - Woodpecker server and agent are pinned to `v3.21.0` in both the Helm values and the image seeding targets.
4. **Deferred Service-Level Caps** (⚪ Planned):
   - PostgreSQL `shared_buffers=256MB`, `max_connections=50`.
   - OpenObserve retention: logs 3 days, metrics 14 days.
   - Gitea actions and cron disabled.
   - Woodpecker `MAX_WORKFLOWS=1` with a 3 GiB ceiling.
   - Tracked on the `wip/perf-tuning` branch and documented in [PERFORMANCE_TUNING.md](PERFORMANCE_TUNING.md) §4.
