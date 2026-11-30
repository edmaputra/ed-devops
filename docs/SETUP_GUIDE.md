# Complete Step-by-Step Setup Guide: Local Kubernetes DevOps Laboratory

This guide explains in detail how the entire local DevOps platform is architected and built from scratch using **k3d**, **Rootless Podman**, **Woodpecker CI**, **PostgreSQL**, **HashiCorp Vault**, **HashiCorp Consul**, **mkcert Local TLS**, and **Traefik Ingress**.

---

## 1. Architectural Overview

```mermaid
graph TD
    User([Browser / Developer]) -->|HTTPS Port 443 / HTTP Port 80| Traefik[Traefik Ingress Controller<br/>Ports 80 & 443 with local-wildcard-tls]
    User -->|TCP Port 5432| Postgres[PostgreSQL Latest<br/>Port 5432]
    
    subgraph Host [Host Machine - Ubuntu Linux / Rootless Podman]
        subgraph PodmanNet [Podman Network: podman]
            Reg[Local Container Registry<br/>k3d-dev-registry:5000]
            
            subgraph K3sCluster [k3d Kubernetes Cluster: dev-cluster]
                Traefik -->|https://woodpecker.localhost| Woodpecker[Woodpecker CI<br/>Port 8000]
                Traefik -->|https://gitea.localhost| Gitea[Gitea Forge<br/>Port 3000]
                Traefik -->|https://openobserve.localhost| OpenObserve[OpenObserve<br/>Port 5080]
                Traefik -->|https://vault.localhost| Vault[HashiCorp Vault<br/>Port 8200]
                Traefik -->|https://consul.localhost| Consul[HashiCorp Consul<br/>Port 80]
                Traefik -->|https://app.localhost| Apps[Deployed Applications]
                
                Apps -->|Database Connection| Postgres
                
                Woodpecker -.->|Dynamic agent pods via Kaniko| K8sAgents[Kubernetes Build Agents]
                K8sAgents -.->|Push Images| Reg
                Woodpecker -->|Rollout after build| Apps
                VaultInjector[Vault Agent Injector] -.->|Injects Secrets| Apps
            end
        end
    end
```

### Key Architectural Decisions
1. **Clean URLs on Standard Ports**: All traffic runs on standard port `80` (HTTP) and `443` (HTTPS). No explicit ports like `:8080` in the browser.
2. **Zero-Warning Local TLS (`mkcert`)**: Root CA installed in system and browser NSS trust stores, generating valid certificates with explicit SANs for `*.localhost`.
3. **Decoupled Platform Architecture**: The platform provides foundational infrastructure (Kubernetes, Ingress, CI/CD, Secrets, Service Mesh) while individual application repositories manage their own builds and deployments.
4. **Rootless Podman Compatibility**: 100% daemonless, rootless container execution with cgroup v2 delegation and unprivileged port access.
5. **In-Cluster Dynamic Builds**: Woodpecker uses ephemeral Kubernetes Pods running **Kaniko** to compile and push images without needing Docker-in-Docker or root permissions.

---

## 2. Host Prerequisites & Rootless Configuration

### Step 2.1: Enable Cgroup v2 `cpuset` Delegation
By default, Ubuntu user sessions only delegate `cpu memory pids`. Kubelet requires the `cpuset` controller to manage CPU core allocations.

```bash
sudo mkdir -p /etc/systemd/system/user@.service.d
sudo tee /etc/systemd/system/user@.service.d/delegate.conf << 'EOF'
[Service]
Delegate=cpu cpuset io memory pids
EOF

sudo systemctl daemon-reload
systemctl --user daemon-reexec
```
*Verification:*
```bash
cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/cgroup.controllers
# Output must include: cpuset cpu io memory pids
```

### Step 2.2: Enable Unprivileged Port 80 & 443 Binding
Linux restricts ports below 1024 to root. To allow rootless Podman to bind ports `80` and `443`:

```bash
sudo tee /etc/sysctl.d/99-rootless.conf << 'EOF'
net.ipv4.ip_unprivileged_port_start=80
EOF

sudo sysctl --system
```
*Verification:*
```bash
cat /proc/sys/net/ipv4/ip_unprivileged_port_start
# Output must be: 80
```

### Step 2.3: Podman Docker-Compatible Socket
k3d interacts with container engines via the Docker REST API. Ensure the user socket is running:
```bash
systemctl --user enable --now podman.socket
```

Set environment variables in `~/.bashrc`:
```bash
export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/podman/podman.sock"
export DOCKER_SOCK="$XDG_RUNTIME_DIR/podman/podman.sock"
```

### Step 2.4: Host Tuning for Low-Spec Machines
A 16 GiB laptop running eleven services plus CI needs compressed swap and
thermal management. On such a host, run once with root:

```bash
sudo ./scripts/host-tuning.sh
```

The script configures zram (lz4, half of RAM capped at 8 GiB), sets
`vm.swappiness=100` and `vm.page-cluster=0` for zram, enables `thermald`, and
reports the memory channel layout. It is idempotent.

Verify:
```bash
swapon --show
zramctl
sysctl vm.swappiness vm.page-cluster
```

Skip this step on a high-memory machine. See
[PERFORMANCE_TUNING.md](PERFORMANCE_TUNING.md) for the full rationale.

---

## 3. Tooling Installation

Install all required command-line tools into `~/bin/` (or `/usr/local/bin/`):

### Step 3.1: Install `kubectl`, `helm`, and `k3d`
```bash
mkdir -p ~/bin

# 1. kubectl
KUBECTL_VERSION=$(curl -L -s https://dl.k8s.io/release/stable.txt)
curl -Lo ~/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
chmod +x ~/bin/kubectl

# 2. helm
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | USE_SUDO=false HELM_INSTALL_DIR=~/bin bash

# 3. k3d
curl -s https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | USE_SUDO=false K3D_INSTALL_DIR=~/bin bash
```

### Step 3.2: k3d Wrapper Script for Podman
To ensure every invocation of `k3d` automatically targets Podman's rootless socket:
```bash
mv ~/bin/k3d ~/bin/k3d.bin
cat << 'EOF' > ~/bin/k3d
#!/usr/bin/env bash
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
export DOCKER_HOST=${DOCKER_HOST:-unix://$XDG_RUNTIME_DIR/podman/podman.sock}
export DOCKER_SOCK=${DOCKER_SOCK:-$XDG_RUNTIME_DIR/podman/podman.sock}
exec "$HOME/bin/k3d.bin" "$@"
EOF
chmod +x ~/bin/k3d
```

### Step 3.3: Install `mkcert` and Browser Trust Tooling
To prevent browser `net::ERR_CERT_AUTHORITY_INVALID` warnings, install `libnss3-tools` (`certutil`) so `mkcert` can inject its Root CA into Chrome/Firefox NSS databases:

```bash
sudo apt update && sudo apt install -y libnss3-tools

# Download mkcert binary
curl -Lo ~/bin/mkcert https://github.com/FiloSottile/mkcert/releases/download/v1.4.4/mkcert-v1.4.4-linux-amd64
chmod +x ~/bin/mkcert

# Install local root CA into system and browser trust stores
mkcert -install
```

> [!NOTE]
> Completely close and reopen your browser after running `mkcert -install` to reload the certificate database.

---

## 4. Local TLS Certificates Generation

Because browsers and OpenSSL enforce RFC 6125 §6.4.3 (rejecting wildcards on single-level domains like `*.localhost`), we issue certificates with **explicit Subject Alternative Names (SANs)**:

```bash
mkdir -p certs
mkcert -cert-file certs/local-cert.pem -key-file certs/local-key.pem \
  localhost \
  "*.localhost" \
  vault.localhost \
  consul.localhost \
  woodpecker.localhost \
  gitea.localhost \
  ilmiya.localhost \
  "*.ilmiya.localhost" \
  openobserve.localhost
```

---

## 5. Local Container Registry & Cluster Creation

### Step 5.1: Create Local Registry
```bash
k3d registry create --default-network podman dev-registry --port 0.0.0.0:5000
```
*Accessible from host:* `http://localhost:5000/v2/_catalog`  
*Accessible within cluster:* `k3d-dev-registry:5000`

### Step 5.2: Cluster Configuration (`k3d-config.yaml`)
```yaml
apiVersion: k3d.io/v1alpha5
kind: Simple
metadata:
  name: dev-cluster
servers: 1
agents: 0
kubeAPI:
  hostPort: "6443"
ports:
  - port: 80:80
    nodeFilters:
      - loadbalancer
  - port: 443:443
    nodeFilters:
      - loadbalancer
  - port: 5432:5432
    nodeFilters:
      - loadbalancer
registries:
  use:
    - k3d-dev-registry:5000
volumes:
  - volume: /run/user/1000/podman:/run/podman
    nodeFilters:
      - server:0
options:
  k3s:
    extraArgs:
      - arg: "--kubelet-arg=feature-gates=KubeletInUserNamespace=true"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=container-log-max-size=10Mi"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=container-log-max-files=2"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=eviction-hard=memory.available<1Gi,nodefs.available<10%,nodefs.inodesFree<5%"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=image-gc-high-threshold=80"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=image-gc-low-threshold=60"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=system-reserved=cpu=500m,memory=1Gi"
        nodeFilters:
          - server:0
      - arg: "--kubelet-arg=kube-reserved=cpu=500m,memory=512Mi"
        nodeFilters:
          - server:0
```

> [!NOTE]
> The arguments after `KubeletInUserNamespace` are low-spec tuning for a 16 GiB
> host: bounded container logs, early eviction, image GC, and 1.5 GiB reserved
> for the OS and k3s. `k3d-config.macos.yaml` intentionally omits them. See
> [PERFORMANCE_TUNING.md](PERFORMANCE_TUNING.md).


### Step 5.3: Start Cluster
```bash
k3d cluster create --config k3d-config.yaml
```

### Step 5.4: Apply TLS Secret to Kubernetes
```bash
kubectl create secret tls local-wildcard-tls \
  --cert=certs/local-cert.pem \
  --key=certs/local-key.pem \
  --dry-run=client -o yaml | kubectl apply -f -
```

---

## 6. Deploying Platform Services via Helm

### Step 6.1: HashiCorp Vault
Add repository:
```bash
helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo update
```

Configuration (`helm/vault/values.yaml`):
```yaml
global:
  enabled: true
server:
  dev:
    enabled: true
    devRootToken: "root"
ui:
  enabled: true
  serviceType: "ClusterIP"
injector:
  enabled: true
```

Deploy:
```bash
helm upgrade --install vault hashicorp/vault -f helm/vault/values.yaml
```

---

### Step 6.2: HashiCorp Consul
Configuration (`helm/consul/values.yaml`):
```yaml
global:
  name: consul
  installK8sNetworkingCRDs: false
server:
  replicas: 1
  bootstrapExpect: 1
ui:
  enabled: true
  service:
    enabled: true
    type: ClusterIP
client:
  enabled: false
connectInject:
  enabled: false
```
> [!IMPORTANT]
> `connectInject: enabled: false` and `installK8sNetworkingCRDs: false` prevent mutating webhook crashes from blocking subsequent pod creations across the cluster.

Deploy:
```bash
helm upgrade --install consul hashicorp/consul -f helm/consul/values.yaml
```

---

### Step 6.3: Gitea Git Forge
Gitea provides self-hosted Git repositories, webhooks, and OAuth2 authentication for Woodpecker CI. It is packaged as a local Helm chart in `helm/gitea`.

Deploy:
```bash
make deploy-gitea
```

---

### Step 6.4: Woodpecker CI/CD
Add repository:
```bash
helm repo add woodpecker https://woodpecker-ci.org/
helm repo update
```

Configuration (`helm/woodpecker/values.yaml`):
Woodpecker Server connects to Gitea via OAuth2 and uses the Kubernetes backend to execute pipeline steps dynamically inside isolated Pods. The chart pins server and agent to `v3.21.0`; keep both tags equal so the agent protocol matches the server.

Deploy & configure:
```bash
make deploy-woodpecker-rbac
make setup-gitea-woodpecker
make deploy-woodpecker
```

After deploy, activate each repository once in the Woodpecker UI
(`https://woodpecker.localhost/repos`). `make setup-gitea-woodpecker` seeds the
Gitea repository and pipeline file but does not activate the repository in
Woodpecker.

> [!NOTE]
> The backend pipeline patches the upstream Dockerfile to disable the Kotlin
> compiler daemon. Kaniko fails its snapshot otherwise, because the daemon
> deletes a `*.run` lockfile between the directory scan and the hash. See
> [PERFORMANCE_TUNING.md](PERFORMANCE_TUNING.md) §5.

---

### Step 6.5: PostgreSQL Latest Database
PostgreSQL Latest is packaged as a local Helm chart in `helm/postgres` and declarative Kubernetes manifests in `manifests/postgres`. It provides persistent storage via `local-path`, automated initialization of application databases and users (including `ilmiya_db` for `ilmiya` and `uwati` for `uwati`), and dual service aliases (`postgres` and `postgresql`).

Configuration (`helm/postgres/values.yaml`):
```yaml
fullnameOverride: "postgres"

image:
  repository: postgres
  tag: latest
  pullPolicy: IfNotPresent

auth:
  postgresPassword: "P0stgr3s_L4b_Adm!n#2026"
  database: "postgres"
  ilmiya:
    database: "ilmiya_db"
    user: "ilmiya_user"
    password: "Ilm!y4_Db_P@ss2026#Secure"
  uwati:
    database: "uwati"
    user: "uwati"
    password: "Uwat!_Db_P@ss2026#Secure"

persistence:
  enabled: true
  storageClass: "local-path"
  size: "5Gi"

resources:
  requests:
    cpu: "100m"
    memory: "256Mi"
  limits:
    cpu: "1000m"
    memory: "1024Mi"

service:
  type: LoadBalancer
  port: 5432
```

Deploy:
```bash
make deploy-postgres
# Or directly with Helm:
# helm upgrade --install postgres helm/postgres --timeout 15m
```

---

### Step 6.6: Ingress for Platform Services
Defined in `manifests/ingress/local-ingress.yaml`:
```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: local-ingress
  namespace: default
spec:
  ingressClassName: traefik
  tls:
    - hosts:
        - vault.localhost
        - consul.localhost
        - woodpecker.localhost
        - gitea.localhost
        - openobserve.localhost
      secretName: local-wildcard-tls
  rules:
    - host: vault.localhost
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: vault-ui
                port:
                  number: 8200
    - host: consul.localhost
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: consul-ui
                port:
                  number: 80
    - host: woodpecker.localhost
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: woodpecker-server
                port:
                  number: 80
    - host: gitea.localhost
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: gitea-http
                port:
                  number: 3000
```
Apply:
```bash
kubectl apply -f manifests/ingress/local-ingress.yaml
```

---

### Step 6.7: Grant Deployer Permissions to Woodpecker Agents
To allow Woodpecker pipeline agent pods to deploy and trigger rollouts on Kubernetes workloads:

```bash
kubectl apply -f manifests/woodpecker/woodpecker-deployer-rbac.yaml
```

---

### Step 6.8: Seed Centralized Local Deployment Pipelines
Pipelines are stored under `pipelines/`:
- `pipelines/ilmiya-backend.woodpecker.yaml` (Java / Kotlin Spring Boot Backend)
  - Unit and integration tests with JaCoCo code coverage enforcement (`>= 80%`).
  - Semgrep static security scan with findings published to OpenObserve.
  - Kaniko rootless image build and push.
  - Automatic Kubernetes rollout restart.
- `pipelines/ilmiya-frontend.woodpecker.yaml` (Flutter Web Frontend)

Seed these repositories and pipelines in Gitea at any time:
```bash
make setup-gitea-woodpecker
```

---

## 7. Connecting External Applications & Microservices

When deploying microservices to this lab:

1. **Building Images with Kaniko**:
   In your application pipeline, use the dynamic Kubernetes agent with `gcr.io/kaniko-project/executor:debug` to build and push to `k3d-dev-registry:5000/<your-image>:<tag>`.
2. **Reverse Proxy & Single Domain**:
   If deploying a Frontend SPA and Backend REST API together, route them in an Ingress under a single host (e.g., `<app>.localhost` with `/` to the frontend and `/api` to the backend). This avoids CORS issues and port conflicts.
3. **Centralized Configuration & Secrets with HashiCorp Consul & Vault**:
   The platform implements a clean separation of concerns:
   - **HashiCorp Consul KV**: Distributed application configuration, feature flags, log levels, and non-sensitive business properties (`config/<app-name>/data` and `config/application/data`). Seeded via:
     ```bash
     make setup-consul-config
     ```
   - **HashiCorp Vault**: Encrypted secrets, database credentials, and cryptographic keys (`secret/database/<app-name>` for agent injection and `secret/<app-name>` for Spring Cloud Vault). Seeded via:
     ```bash
     make setup-vault-secrets
     ```
   - In your application Deployment manifest, configure Spring Cloud Consul and Vault simultaneously (supporting both native Spring Cloud Vault and Vault sidecar injection):
     ```yaml
     metadata:
       annotations:
         vault.hashicorp.com/agent-inject: "true"
         vault.hashicorp.com/role: "ilmiya-backend"
         vault.hashicorp.com/agent-inject-secret-database.properties: "secret/data/database/ilmiya"
         vault.hashicorp.com/agent-inject-template-database.properties: |
           {{- with secret "secret/data/database/ilmiya" -}}
           spring.datasource.url={{ .Data.data.url }}
           spring.datasource.username={{ .Data.data.username }}
           spring.datasource.password={{ .Data.data.password }}
           {{- end }}
     spec:
       serviceAccountName: ilmiya-backend
       containers:
         - name: ilmiya-backend
           image: k3d-dev-registry:5000/ilmiya-backend:latest
           env:
             - name: SPRING_PROFILES_ACTIVE
               value: "local"
             # Imports Consul KV configuration, Vault KV secrets, and injected properties
             - name: SPRING_CONFIG_IMPORT
               value: "optional:consul:,optional:vault://,optional:file:/vault/secrets/database.properties"
             - name: SPRING_CLOUD_CONSUL_HOST
               value: "consul-server"
             - name: SPRING_CLOUD_CONSUL_PORT
               value: "8500"
             - name: SPRING_CLOUD_VAULT_URI
               value: "http://vault:8200"
             - name: SPRING_CLOUD_VAULT_TOKEN
               value: "root"
     ```
   - Spring Boot dynamically binds properties from both Consul KV and Vault at startup with zero configuration in Git.
   - Expose REST API, OpenAPI docs, Swagger UI, and Actuator health probes cleanly via Ingress under `ilmiya.localhost` (`/api`, `/swagger-ui`, `/api-docs`, `/actuator`).
4. **Integration Testing with Testcontainers in Woodpecker Agent Pods**:
   Java Spring Boot microservices utilizing Testcontainers (e.g. `testcontainers-postgresql`) require access to a container engine:
   - **On GitHub Actions**: Docker is natively available out of the box.
   - **On Woodpecker Kubernetes Agents**: Add a `docker:dind` sidecar to the pod spec with `securityContext.privileged: true`, or mount the host Podman/Docker socket (rootless Podman cannot run privileged sidecars):
     ```yaml
     spec:
       containers:
         - name: gradle
           image: gradle:jdk25
           env:
             - name: DOCKER_HOST
               value: tcp://localhost:2375
             - name: DOCKER_TLS_VERIFY
               value: "0"
             - name: TESTCONTAINERS_HOST_OVERRIDE
               value: localhost
         - name: dind
           image: docker:dind
           securityContext:
             privileged: true
           env:
             - name: DOCKER_TLS_CERTDIR
               value: ""
     ```

---

## 8. Troubleshooting & FAQ

### 1. `net::ERR_CERT_AUTHORITY_INVALID` in Chrome / Chromium
- **Cause**: Linux browsers use their own NSS database (`~/.pki/nssdb`) instead of `/etc/ssl/certs`. Without `certutil`, `mkcert -install` cannot automatically register the CA.
- **Fix**:
  ```bash
  sudo apt install -y libnss3-tools
  mkcert -install
  ```
  Then completely close and restart your browser.

### 2. `curl: (60) SSL: no alternative certificate subject name matches target hostname`
- **Cause**: OpenSSL adheres strictly to RFC 6125 §6.4.3, which rejects wildcards matching single-label TLDs (`*.localhost`).
- **Fix**: Re-issue certificates with explicit Subject Alternative Names (`vault.localhost`, `consul.localhost`, `woodpecker.localhost`, `gitea.localhost`).

### 3. Webhook Failures on Pod Creation
- **Symptom**: `failed calling webhook consul-connect-injector.consul.hashicorp.com: no endpoints available`
- **Fix**: Set `connectInject.enabled: false` in `helm/consul/values.yaml` and delete any stale `mutatingwebhookconfiguration`.

### 4. Node Flaps Between `Ready` and `EOF` After a Cluster Start
- **Symptom**: `kubectl` alternates between `Ready` and `Unable to connect to the server: EOF`, or `connection refused` on `:6443`.
- **Cause**: The k3d load balancer and server port-forward come up out of order after a raw `k3d cluster start`.
- **Fix**:
  ```bash
  k3d cluster stop dev-cluster
  k3d cluster start dev-cluster
  kubectl wait --for=condition=Ready node --all --timeout=180s
  ```
  PVC data is preserved. See [PERFORMANCE_TUNING.md](PERFORMANCE_TUNING.md) §8.

### 5. PostgreSQL OOM-Killed on Cold Start
- **Symptom**: `postgres-0` exits with code 137 while all services boot together.
- **Cause**: No zram, a full 512 MiB swap file, and `vm.swappiness=100` on a 16 GiB host.
- **Fix**: Run `sudo ./scripts/host-tuning.sh`, then restart the cluster. The kubelet `eviction-hard` threshold in `k3d-config.yaml` makes the node shed load before it OOMs.

---

## 9. Dashboard URLs & Access Directory

| Component | Protocol & Port | URL | Credentials |
| :--- | :--- | :--- | :--- |
| **Woodpecker CI** | HTTPS (443) | `https://woodpecker.localhost` | Gitea OAuth2 login |
| **Gitea Forge** | HTTPS (443) | `https://gitea.localhost` | `gitea_admin` / `DevOps_Gitea#2026` |
| **OpenObserve** | HTTPS (443) | `https://openobserve.localhost` | `admin@example.com` / `DevOps_OpenObserve#2026` |
| **PostgreSQL** | TCP (5432) | `postgres:5432` (k8s) / `localhost:5432` (host) | Superuser: `postgres` / `P0stgr3s_L4b_Adm!n#2026`<br>Ilmiya: `ilmiya_db` / `ilmiya_user` / `Ilm!y4_Db_P@ss2026#Secure`<br>Uwati: `uwati` / `uwati` / `Uwat!_Db_P@ss2026#Secure` |
| **HashiCorp Vault UI** | HTTPS (443) | `https://vault.localhost/ui/` | Token: `root` |
| **HashiCorp Consul UI** | HTTPS (443) | `https://consul.localhost/ui/` | No auth required |
| **Local Container Registry** | HTTP (5000) | `http://localhost:5000/v2/_catalog` | Docker Registry API |
