#!/usr/bin/env bash
# rustuya-manager — Tuya <-> MQTT bridge (embedded) for FrameworX, as a Proxmox LXC.
# Self-contained, community-scripts style. No build.func / fork / hosting of helpers.
#
# Host THIS file on your GitHub, then on a Proxmox VE node shell run:
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/<repo>/main/rustuya-manager.sh)"
#
# Override any default inline, e.g.:
#   CTID=141 BRIDGE=vmbr0 VLAN_TAG=20 IPCONF=dhcp BROKER=mqtt://192.168.3.10:1883 \
#     bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/<repo>/main/rustuya-manager.sh)"

set -euo pipefail

GN='\033[1;32m'; BL='\033[1;34m'; RD='\033[1;31m'; CL='\033[0m'
msg_info()  { echo -e " ${BL}➜${CL} $*"; }
msg_ok()    { echo -e " ${GN}✓${CL} $*"; }
msg_error() { echo -e " ${RD}✗${CL} $*"; }

# ---- defaults (override via env) ----
APP="rustuya-manager"
CTID="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 141)}"
HOSTNAME_="${HOSTNAME_:-rustuya}"
STORAGE="${STORAGE:-local-lvm}"          # rootfs storage
BRIDGE="${BRIDGE:-vmbr0}"               # bridge reaching the Tuya device VLAN
VLAN_TAG="${VLAN_TAG:-}"               # e.g. 20 for a tagged VLAN; blank = untagged
IPCONF="${IPCONF:-dhcp}"              # "dhcp" or "192.168.20.50/24,gw=192.168.20.1"
CORES="${CORES:-1}"
RAM="${RAM:-1024}"
DISK="${DISK:-4}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
BROKER="${BROKER:-mqtt://192.168.x.x:1883}"   # FrameworX built-in broker (host IP)
AUTH="${AUTH:-admin:CHANGE_ME}"               # web UI basic auth user:pass

[ "$(id -u)" -eq 0 ] || { msg_error "Run as root on a Proxmox VE node."; exit 1; }
command -v pct >/dev/null || { msg_error "pct not found — run this on a Proxmox VE host."; exit 1; }

msg_info "Fetching Debian 12 template"
pveam update >/dev/null 2>&1 || true
TEMPLATE=$(pveam available --section system | awk '/debian-12-standard/{print $2}' | sort -V | tail -1)
pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "$TEMPLATE" || pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null 2>&1
msg_ok "Template ready ($TEMPLATE)"

msg_info "Creating LXC $CTID"
NET="name=eth0,bridge=${BRIDGE},ip=${IPCONF%%,*}"
[ -n "$VLAN_TAG" ] && NET="${NET},tag=${VLAN_TAG}"
case "$IPCONF" in *,gw=*) NET="${NET},gw=${IPCONF#*,gw=}" ;; esac
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$HOSTNAME_" --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "${STORAGE}:${DISK}" --net0 "$NET" \
  --unprivileged 1 --onboot 1 --start 1 >/dev/null
msg_ok "Created LXC $CTID"

msg_info "Waiting for network"
for _ in $(seq 1 30); do pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 && break; sleep 1; done
msg_ok "Network up"

msg_info "Installing dependencies"
pct exec "$CTID" -- bash -c 'apt-get update >/dev/null && apt-get install -y python3 python3-venv pipx >/dev/null'
msg_ok "Installed dependencies"

msg_info "Installing $APP"
pct exec "$CTID" -- bash -c '
export PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin
# Not on PyPI yet? swap the next line for:
#   pipx install "git+https://github.com/3735943886/rustuya-manager" >/dev/null
pipx install rustuya-manager >/dev/null
mkdir -p /opt/rustuya-manager/data
'
msg_ok "Installed $APP"

msg_info "Writing config + service"
cat > /tmp/r.env <<ENV
AUTH=${AUTH}
BROKER=${BROKER}
ROOT=rustuya
PORT=8373
EMBED_BRIDGE=1
CLOUD=/opt/rustuya-manager/data/tuyadevices.json
BRIDGE_CONFIG=/opt/rustuya-manager/data/config.json
BRIDGE_STATE=/opt/rustuya-manager/data/rustuya.json
PLUGIN_DIR=/opt/rustuya-manager/data/plugins
ENV
pct push "$CTID" /tmp/r.env /opt/rustuya-manager/data/rustuya-manager.env
cat > /tmp/r.service <<'UNIT'
[Unit]
Description=rustuya-manager (Tuya <-> MQTT, embedded bridge)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/rustuya-manager/data/rustuya-manager.env
ExecStart=/usr/local/bin/rustuya-manager --web --embed-bridge
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
pct push "$CTID" /tmp/r.service /etc/systemd/system/rustuya-manager.service
rm -f /tmp/r.env /tmp/r.service
msg_ok "Config + service written"

msg_info "Starting service"
pct exec "$CTID" -- systemctl enable --now rustuya-manager >/dev/null 2>&1
msg_ok "Service started"

IP=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')
msg_ok "Done — ${APP} web UI: http://${IP}:8373"
[ "$BROKER" = "mqtt://192.168.x.x:1883" ] && echo -e " ${BL}➜${CL} Set your broker IP: pct exec ${CTID} -- sed -i 's#192.168.x.x#<FRAMEWORX_IP>#' /opt/rustuya-manager/data/rustuya-manager.env && pct exec ${CTID} -- systemctl restart rustuya-manager"
