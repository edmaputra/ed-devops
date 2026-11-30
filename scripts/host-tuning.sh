#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Host tuning for a 16 GB DDR3 laptop running the local DevOps lab.
#
# Applies:
#   1. zram swap (lz4) sized to half of RAM, capped at 8 GiB
#   2. Swap settings tuned for zram (swappiness 100, page-cluster 0)
#   3. thermald for Ivy Bridge thermal management
#   4. A memory channel report (single-stick DDR3 costs bandwidth)
#
# Run with sudo. Idempotent.
# ==============================================================================

if [[ ${EUID} -ne 0 ]]; then
  echo "Run as root: sudo $0" >&2
  exit 1
fi

echo "==> [1/4] Configuring zram swap..."
if ! command -v zramctl > /dev/null 2>&1; then
  if command -v apt-get > /dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y systemd-zram-generator
  elif command -v dnf > /dev/null 2>&1; then
    dnf install -y zram-generator
  else
    echo "Install systemd-zram-generator manually, then rerun." >&2
    exit 1
  fi
fi

cat > /etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = lz4
EOF

echo "==> [2/4] Configuring swap sysctls..."
cat > /etc/sysctl.d/99-devops-lab.conf <<'EOF'
vm.swappiness = 100
vm.page-cluster = 0
EOF

systemctl daemon-reload
systemctl restart systemd-zram-setup@zram0.service 2>/dev/null || \
  systemctl start systemd-zram-setup@zram0.service 2>/dev/null || true
sysctl --system > /dev/null

echo "==> [3/4] Enabling thermald..."
if ! command -v thermald > /dev/null 2>&1 && command -v apt-get > /dev/null 2>&1; then
  apt-get install -y thermald
fi
if command -v thermald > /dev/null 2>&1; then
  systemctl enable --now thermald || true
else
  echo "thermald not available. Install it from your distribution." >&2
fi

echo "==> [4/4] Reporting status..."
echo ""
echo "--- Swap ---"
swapon --show || true
echo ""
echo "--- zram ---"
zramctl || true
echo ""
echo "--- Memory channels ---"
dmidecode -t memory 2>/dev/null | grep -E "Size|Speed|Locator" || true
echo ""
echo "--- Thermal ---"
sensors 2>/dev/null | grep -E "Package|Core" || true
echo ""
echo "Host tuning complete."
