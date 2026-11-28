#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Autonomous Storage & Woodpecker Build Cleanup Script
# Prunes:
#   1. Unused & dangling Podman / Docker container images
#   2. Orphaned / unattached storage volumes
#   3. Stopped containers
#   4. Unused containerd images inside k3d cluster node
#   5. Leaked Woodpecker pipeline PVCs (wp-*) no longer mounted by a pod
# ==============================================================================

WOODPECKER_URL="${WOODPECKER_URL:-https://woodpecker.localhost}"
IMAGE_RETENTION="${IMAGE_RETENTION:-72h}"

echo "=================================================================="
echo " Starting Autonomous Storage & Build Cleanup"
echo " Date: $(date)"
echo " Retention Policy:"
echo "   - Container Image Age : Prune unused older than ${IMAGE_RETENTION}"
echo "=================================================================="

# ------------------------------------------------------------------------------
# 1. Prune Host Podman / Docker Images & Volumes
# ------------------------------------------------------------------------------
echo ""
echo "==> [1/4] Pruning Host container engine unused images, volumes, and stopped containers..."
if command -v podman > /dev/null 2>&1; then
  echo "-> Pruning stopped containers..."
  podman container prune --force || true

  echo "-> Pruning dangling & unused images older than ${IMAGE_RETENTION}..."
  podman image prune -a --force --filter "until=${IMAGE_RETENTION}" || true

  echo "-> Pruning dangling storage volumes..."
  podman volume prune --force || true
elif command -v docker > /dev/null 2>&1; then
  echo "-> Pruning stopped containers..."
  docker container prune --force || true

  echo "-> Pruning dangling & unused images older than ${IMAGE_RETENTION}..."
  docker image prune -a --force --filter "until=${IMAGE_RETENTION}" || true

  echo "-> Pruning dangling storage volumes..."
  docker volume prune --force || true
fi

# ------------------------------------------------------------------------------
# 2. Prune k3d Cluster Node containerd Images
# ------------------------------------------------------------------------------
echo ""
echo "==> [2/4] Pruning unused CRI containerd images inside k3d cluster node..."
if podman ps --format '{{.Names}}' 2>/dev/null | grep -q "k3d-dev-cluster-server-0"; then
  podman exec k3d-dev-cluster-server-0 crictl rmi --prune || true
elif docker ps --format '{{.Names}}' 2>/dev/null | grep -q "k3d-dev-cluster-server-0"; then
  docker exec k3d-dev-cluster-server-0 crictl rmi --prune || true
else
  echo "k3d-dev-cluster-server-0 container not running. Skipping CRI prune."
fi

# ------------------------------------------------------------------------------
# 3. Prune Leaked Woodpecker Pipeline PVCs
#    Woodpecker creates wp-<pipeline>-<step>-default PVCs per workflow and does
#    not delete them. Delete only PVCs older than 2h that no pod mounts.
# ------------------------------------------------------------------------------
echo ""
echo "==> [3/4] Pruning leaked Woodpecker pipeline PVCs (wp-*)..."
if command -v kubectl > /dev/null 2>&1 && kubectl get pvc > /dev/null 2>&1; then
  mounted_claims="$(kubectl get pods -A -o jsonpath='{range .items[*]}{range .spec.volumes[*]}{.persistentVolumeClaim.claimName}{"\n"}{end}{end}' 2>/dev/null || true)"
  for pvc in $(kubectl get pvc -o name 2>/dev/null | grep '/wp-' || true); do
    pvc_name="${pvc#persistentvolumeclaim/}"
    created="$(kubectl get "$pvc" -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)"
    if [ -z "$created" ]; then
      continue
    fi
    age_seconds=$(( $(date +%s) - $(date -d "$created" +%s) ))
    if [ "$age_seconds" -lt 7200 ]; then
      continue
    fi
    if echo "$mounted_claims" | grep -Fxq "$pvc_name"; then
      echo "-> Keeping mounted PVC: $pvc_name"
    else
      echo "-> Deleting orphaned PVC: $pvc_name"
      kubectl delete "$pvc" --ignore-not-found || true
    fi
  done
else
  echo "kubectl unavailable or cluster unreachable. Skipping PVC prune."
fi

# ------------------------------------------------------------------------------
# 4. Storage Usage Report
# ------------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "==> [4/4] Storage Cleanup Summary"
echo "=================================================================="
if command -v podman > /dev/null 2>&1; then
  echo "--- Podman System Storage ---"
  podman system df || true
elif command -v docker > /dev/null 2>&1; then
  echo "--- Docker System Storage ---"
  docker system df || true
fi

echo ""
echo "--- Host Filesystem Storage ---"
df -h /

echo ""
echo "Cleanup completed successfully!"
