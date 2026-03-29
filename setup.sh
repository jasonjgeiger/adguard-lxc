#!/usr/bin/env bash
# One-time bootstrap for a Proxmox LXC container (Debian 12 / Ubuntu 24.04).
# Run as root on each LXC node: bash setup.sh
#
# What this does:
#   1. Disables systemd-resolved stub (frees port 53 for AdGuard Home)
#   2. Installs Docker Engine + Compose plugin
#   3. Installs keepalived
#   4. Configures sysctl for VRRP (ip_nonlocal_bind)
#   5. Enables keepalived.service (config deployed separately by stack.sh apply-keepalived)
#
# Proxmox host requirements (do this BEFORE running this script in the LXC):
#   See "Proxmox LXC config" section at the bottom of this file.
set -euo pipefail

YELLOW='\033[1;33m'; GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}==>${NC} $*"; }
warn()  { echo -e "${YELLOW}warn:${NC} $*"; }
die()   { echo -e "${RED}error:${NC} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"

# ── Detect OS ─────────────────────────────────────────────────────────────────
if [[ -f /etc/os-release ]]; then
  # shellcheck source=/dev/null
  source /etc/os-release
  OS_ID="${ID:-}"
  OS_CODENAME="${VERSION_CODENAME:-}"
else
  die "Cannot detect OS — /etc/os-release not found"
fi

[[ "$OS_ID" == debian || "$OS_ID" == ubuntu ]] || \
  warn "Untested OS '$OS_ID' — script targets Debian/Ubuntu"

# ── 1. Free port 53 from systemd-resolved ────────────────────────────────────
info "Configuring systemd-resolved (freeing port 53)"
if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
  RESOLVED_CONF=/etc/systemd/resolved.conf
  if ! grep -q "^DNSStubListener=no" "$RESOLVED_CONF" 2>/dev/null; then
    sed -i 's/^#\?DNSStubListener=.*/DNSStubListener=no/' "$RESOLVED_CONF"
    grep -q "^DNSStubListener=" "$RESOLVED_CONF" || echo "DNSStubListener=no" >>"$RESOLVED_CONF"
    systemctl restart systemd-resolved
    info "systemd-resolved stub listener disabled"
  else
    info "systemd-resolved already configured"
  fi
else
  info "systemd-resolved not active — skipping"
fi

# ── 2. Install Docker Engine ──────────────────────────────────────────────────
if command -v docker &>/dev/null; then
  info "Docker already installed: $(docker --version)"
else
  info "Installing Docker Engine"
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg

  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${OS_ID}/gpg" \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg

  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/${OS_ID} ${OS_CODENAME} stable" \
    >/etc/apt/sources.list.d/docker.list

  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin

  systemctl enable --now docker
  info "Docker installed: $(docker --version)"
fi

# ── 3. Install keepalived ─────────────────────────────────────────────────────
if command -v keepalived &>/dev/null; then
  info "keepalived already installed: $(keepalived --version 2>&1 | head -1)"
else
  info "Installing keepalived"
  apt-get update -qq
  apt-get install -y -qq keepalived
  info "keepalived installed"
fi

# ── 4. sysctl — allow binding to non-local IPs (required for VIP) ─────────────
info "Configuring sysctl for keepalived"
SYSCTL_CONF=/etc/sysctl.d/90-keepalived.conf
cat >"$SYSCTL_CONF" <<EOF
# Allow processes to bind to an IP address that is not (yet) local.
# Required for keepalived to bring up a VIP.
net.ipv4.ip_nonlocal_bind = 1
# Forward packets (needed if this node should route VIP traffic)
net.ipv4.ip_forward = 1
EOF
sysctl --system -q
info "sysctl applied"

# ── 5. Enable keepalived service (config deployed by stack.sh apply-keepalived) ─
info "Enabling keepalived service"
mkdir -p /etc/keepalived
if [[ ! -f /etc/keepalived/keepalived.conf ]]; then
  # Placeholder so service starts without error; will be replaced by stack.sh
  cat >/etc/keepalived/keepalived.conf <<EOF
# Placeholder — run: sudo ./stack.sh apply-keepalived
global_defs { router_id PLACEHOLDER; }
EOF
fi
systemctl enable keepalived
info "keepalived enabled (not yet started — deploy config first)"

# ── Done ─────────────────────────────────────────────────────────────────────
echo
info "Bootstrap complete."
echo
echo "  Next steps on this node:"
echo "    1. cd into the project directory (clone/copy the repo)"
echo "    2. ./stack.sh init              — configure this node (.env + configs)"
echo "    3. sudo ./stack.sh apply-keepalived   — deploy keepalived config + start service"
echo "    4. ./stack.sh up                — start AdGuard Home + sync"
CALLING_USER="${SUDO_USER:-}"
if [[ -n "$CALLING_USER" ]] && ! groups "$CALLING_USER" 2>/dev/null | grep -q docker; then
  echo
  warn "Add your user to the docker group to run stack.sh without sudo:"
  echo "    sudo usermod -aG docker ${CALLING_USER} && newgrp docker"
fi
echo

cat <<'PROXMOX_NOTES'
─────────────────────────────────────────────────────────────────────────────
Proxmox host requirements (set in /etc/pve/lxc/<CTID>.conf on the PVE host):

  1. Docker requires nesting:
       lxc.features: nesting=1

  2. keepalived requires NET_ADMIN capability. Options:

     a) Unprivileged LXC — add capability allowlist:
          lxc.cap.keep: net_admin net_broadcast net_raw

     b) Privileged LXC — already has full capabilities (simpler but less isolated).

  3. Load ip_vs on the Proxmox HOST (once, or add to /etc/modules):
       modprobe ip_vs

  Apply changes with: pct reboot <CTID>
─────────────────────────────────────────────────────────────────────────────
PROXMOX_NOTES
