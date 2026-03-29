#!/usr/bin/env bash
# Run on the Proxmox VE host shell — creates one AdGuard Home HA LXC node.
# Run twice (once per node) with different CTIDs and IPs.
#
# Usage (interactive):
#   bash proxmox/create-lxc.sh
#
# Usage (scripted):
#   bash proxmox/create-lxc.sh \
#     --ctid 101 --hostname agh-primary \
#     --ip 192.168.1.5/24 --gw 192.168.1.1 \
#     --bridge vmbr0 --storage local-lvm \
#     --disk 8 --mem 512 --cores 2
#
# Requirements:
#   - Run as root on the Proxmox VE host
#   - Internet access to download the Debian 12 LXC template
set -euo pipefail

YELLOW='\033[1;33m'; GREEN='\033[0;32m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { echo -e "${GREEN}==>${NC} $*"; }
step()    { echo -e "${CYAN}---${NC} $*"; }
warn()    { echo -e "${YELLOW}warn:${NC} $*"; }
die()     { echo -e "${RED}error:${NC} $*" >&2; exit 1; }
confirm() { read -r -p "$1 [y/N]: " a; [[ "${a,,}" == y || "${a,,}" == yes ]]; }

[[ $EUID -eq 0 ]] || die "Run as root on the Proxmox host: sudo bash $0"
command -v pct    >/dev/null 2>&1 || die "pct not found — run this on a Proxmox VE host"
command -v pveam  >/dev/null 2>&1 || die "pveam not found — run this on a Proxmox VE host"

# ── Locate this script's project root ─────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── Parse flags ───────────────────────────────────────────────────────────────
CTID="" HOSTNAME_LXC="" IP="" GW="" BRIDGE="" STORAGE="" DISK="" MEM="" CORES=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --ctid)     CTID="$2";        shift 2 ;;
    --hostname) HOSTNAME_LXC="$2"; shift 2 ;;
    --ip)       IP="$2";          shift 2 ;;
    --gw)       GW="$2";          shift 2 ;;
    --bridge)   BRIDGE="$2";      shift 2 ;;
    --storage)  STORAGE="$2";     shift 2 ;;
    --disk)     DISK="$2";        shift 2 ;;
    --mem)      MEM="$2";         shift 2 ;;
    --cores)    CORES="$2";       shift 2 ;;
    -h|--help)
      grep '^# ' "$0" | head -20 | sed 's/^# //'
      exit 0 ;;
    *) die "Unknown flag: $1" ;;
  esac
done

echo
echo -e "${CYAN}=== AdGuard Home HA — LXC node creator ===${NC}"
echo

# ── Interactive prompts for missing values ────────────────────────────────────
prompt() {
  local label=$1 var=$2 default=$3 val
  read -r -p "$label [${default}]: " val
  printf -v "$var" '%s' "${val:-$default}"
}
prompt_required() {
  local label=$1 var=$2 val
  while true; do
    read -r -p "$label: " val
    [[ -n "${val// }" ]] && { printf -v "$var" '%s' "$val"; return; }
    echo "  (required)"
  done
}

# Auto-detect next available CTID if not provided
if [[ -z "$CTID" ]]; then
  NEXT_CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo 100)
  prompt "Container ID (CTID)" CTID "$NEXT_CTID"
fi
[[ "$CTID" =~ ^[0-9]+$ ]] || die "CTID must be numeric"
pct status "$CTID" 2>/dev/null && die "CTID $CTID already exists"

[[ -z "$HOSTNAME_LXC" ]] && prompt_required "Hostname (e.g. agh-primary)" HOSTNAME_LXC
[[ -z "$IP" ]]            && prompt_required "LAN IP with CIDR (e.g. 192.168.1.5/24)" IP
[[ -z "$GW" ]]            && prompt_required "Default gateway (e.g. 192.168.1.1)" GW

# Auto-detect bridge
if [[ -z "$BRIDGE" ]]; then
  DEFAULT_BRIDGE=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1 || echo vmbr0)
  # Proxmox bridges start with vmbr
  pvs_bridge=$(pvesh get /nodes/localhost/network 2>/dev/null | python3 -c "
import sys,json
data=json.load(sys.stdin)
bridges=[n['iface'] for n in data if n.get('type')=='bridge']
print(bridges[0] if bridges else 'vmbr0')
" 2>/dev/null || echo vmbr0)
  prompt "Network bridge" BRIDGE "${pvs_bridge:-vmbr0}"
fi

# Auto-detect storage supporting rootdir
if [[ -z "$STORAGE" ]]; then
  DEFAULT_STORAGE=$(pvesm status --content rootdir 2>/dev/null \
    | awk 'NR>1 && $3=="active" {print $1}' | head -1 || echo local-lvm)
  prompt "Storage for rootfs" STORAGE "${DEFAULT_STORAGE:-local-lvm}"
fi

[[ -z "$DISK" ]]  && prompt "Disk size (GB)" DISK "8"
[[ -z "$MEM" ]]   && prompt "Memory (MB)"    MEM  "512"
[[ -z "$CORES" ]] && prompt "CPU cores"      CORES "2"

echo
info "Node summary:"
echo "  CTID:      $CTID"
echo "  Hostname:  $HOSTNAME_LXC"
echo "  IP:        $IP  gw=$GW  bridge=$BRIDGE"
echo "  Resources: ${CORES} cores / ${MEM}MB RAM / ${DISK}GB disk on $STORAGE"
echo "  Project:   $PROJECT_ROOT"
echo
confirm "Create this LXC?" || { echo "Aborted."; exit 0; }

# ── Load ip_vs on the PVE host (required for keepalived VRRP) ─────────────────
step "Loading ip_vs kernel module"
modprobe ip_vs 2>/dev/null && info "ip_vs loaded" || warn "Could not load ip_vs — keepalived may not work"
if ! grep -q "^ip_vs$" /etc/modules 2>/dev/null; then
  echo ip_vs >> /etc/modules && info "ip_vs added to /etc/modules (persistent)"
fi

# ── Find and download Debian 12 template ──────────────────────────────────────
step "Finding latest Debian 12 LXC template"
TEMPLATE=$(pveam available --section system 2>/dev/null \
  | grep "debian-12-standard" | awk '{print $2}' | sort -V | tail -1)
[[ -n "$TEMPLATE" ]] || die "Could not find debian-12-standard template. Check: pveam available --section system"
info "Template: $TEMPLATE"

if ! pveam list local 2>/dev/null | grep -q "$TEMPLATE"; then
  step "Downloading template (may take a minute)"
  pveam download local "$TEMPLATE"
  info "Template downloaded"
else
  info "Template already cached"
fi

# ── Create the LXC ────────────────────────────────────────────────────────────
step "Creating LXC $CTID ($HOSTNAME_LXC)"
pct create "$CTID" "local:vztmpl/$TEMPLATE" \
  --hostname   "$HOSTNAME_LXC" \
  --ostype     debian \
  --arch       amd64 \
  --unprivileged 1 \
  --features   "nesting=1,keyctl=1" \
  --cores      "$CORES" \
  --memory     "$MEM" \
  --swap       128 \
  --rootfs     "${STORAGE}:${DISK}" \
  --net0       "name=eth0,bridge=${BRIDGE},ip=${IP},gw=${GW},firewall=0" \
  --nameserver "1.1.1.1 8.8.8.8" \
  --onboot     1 \
  --start      0

# ── Add capabilities for keepalived (NET_ADMIN, NET_RAW, NET_BROADCAST) ───────
# These must be in the conf file — pct create has no flag for cap.keep.
LXC_CONF="/etc/pve/lxc/${CTID}.conf"
step "Configuring LXC capabilities for keepalived"
{
  echo "# keepalived requires NET_ADMIN, NET_BROADCAST, NET_RAW"
  echo "lxc.cap.keep: net_admin net_broadcast net_raw"
} >> "$LXC_CONF"
info "Capabilities added to $LXC_CONF"

# ── Start and wait for boot ───────────────────────────────────────────────────
step "Starting LXC $CTID"
pct start "$CTID"

echo -n "  Waiting for container to boot"
for i in $(seq 1 30); do
  sleep 1
  echo -n "."
  if pct exec "$CTID" -- test -f /etc/os-release 2>/dev/null; then
    echo " ready"
    break
  fi
  [[ $i -eq 30 ]] && { echo; die "LXC did not boot in 30 seconds"; }
done

# ── Install prerequisite packages ────────────────────────────────────────────
step "Installing prerequisites in LXC"
pct exec "$CTID" -- bash -c "
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates gettext-base git
"
info "Prerequisites installed"

# ── Push project files into the LXC ──────────────────────────────────────────
step "Copying project files into LXC"
TARBALL="/tmp/adguard-ha-$CTID.tar.gz"
tar czf "$TARBALL" -C "$PROJECT_ROOT" \
  --exclude='.git' \
  --exclude='adguardhome/conf' \
  --exclude='adguardhome/work' \
  --exclude='.env' \
  --exclude='adguardhome-sync.yaml' \
  --exclude='keepalived/keepalived.conf' \
  .

pct push "$CTID" "$TARBALL" /root/adguard-ha.tar.gz
pct exec "$CTID" -- bash -c "
  mkdir -p /opt/adguard-ha
  tar xzf /root/adguard-ha.tar.gz -C /opt/adguard-ha
  rm /root/adguard-ha.tar.gz
  chmod +x /opt/adguard-ha/stack.sh /opt/adguard-ha/setup.sh
"
rm -f "$TARBALL"
info "Project deployed to /opt/adguard-ha"

# ── Run setup.sh inside LXC ──────────────────────────────────────────────────
step "Running setup.sh inside LXC $CTID"
pct exec "$CTID" -- bash /opt/adguard-ha/setup.sh
info "Setup complete"

# ── Done ─────────────────────────────────────────────────────────────────────
echo
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN} LXC $CTID ($HOSTNAME_LXC) is ready${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo
echo "  Enter the container:"
echo "    pct exec $CTID -- bash"
echo "    # or: pct enter $CTID"
echo
echo "  Inside the container — configure and start the stack:"
echo "    cd /opt/adguard-ha"
echo "    ./stack.sh init"
echo "    sudo ./stack.sh apply-keepalived"
echo "    ./stack.sh up"
echo
echo "  Repeat this script for the second node with a different CTID and IP."
echo
