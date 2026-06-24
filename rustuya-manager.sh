#!/usr/bin/env bash
# rustuya-manager — Tuya <-> MQTT bridge (embedded) for FrameworX, as a Proxmox LXC.
# Run on a PVE node: bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/<repo>/main/rustuya-manager.sh)"
# Override inline, e.g.: BRIDGE=vmbr1 IPCONF=dhcp BROKER=mqtt://192.168.1.50:1883 bash -c "$(curl -fsSL .../rustuya-manager.sh)"
set -euo pipefail
GN='\033[1;32m'; BL='\033[1;34m'; RD='\033[1;31m'; CL='\033[0m'
msg_info(){ echo -e " ${BL}➜${CL} $*"; }
msg_ok(){ echo -e " ${GN}✓${CL} $*"; }
msg_error(){ echo -e " ${RD}✗${CL} $*"; }

APP="rustuya-manager"
CTID="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 141)}"
HOSTNAME_="${HOSTNAME_:-rustuya}"
STORAGE="${STORAGE:-local-lvm}"
BRIDGE="${BRIDGE:-vmbr1}"
VLAN_TAG="${VLAN_TAG:-}"
IPCONF="${IPCONF:-dhcp}"
CORES="${CORES:-1}"; RAM="${RAM:-1024}"; DISK="${DISK:-4}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
BROKER="${BROKER:-mqtt://192.168.x.x:1883}"
AUTH="${AUTH:-admin:CHANGE_ME}"

[ "$(id -u)" -eq 0 ] || { msg_error "Run as root on a Proxmox VE node."; exit 1; }
command -v pct >/dev/null || { msg_error "pct not found — run on a Proxmox VE host."; exit 1; }
if [ ! -d "/sys/class/net/$BRIDGE" ]; then
  msg_error "Bridge '$BRIDGE' does not exist. Available: $(ls /sys/class/net | grep '^vmbr' | tr '\n' ' ')"
  exit 1
fi

CT_CREATED=0
cleanup(){ local rc=$?; if [ "$rc" -ne 0 ] && [ "$CT_CREATED" = 1 ]; then msg_error "Failed (exit $rc) — removing LXC $CTID"; pct stop "$CTID" &>/dev/null || true; pct destroy "$CTID" &>/dev/null || true; fi; }
trap cleanup EXIT

msg_info "Fetching Debian 12 template"
pveam update >/dev/null 2>&1 || true
TEMPLATE=$(pveam available --section system | awk '/debian-12-standard/{print $2}' | sort -V | tail -1)
pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "$TEMPLATE" || pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null 2>&1
msg_ok "Template ready ($TEMPLATE)"

msg_info "Creating LXC $CTID on $BRIDGE"
NET="name=eth0,bridge=${BRIDGE},ip=${IPCONF%%,*}"
[ -n "$VLAN_TAG" ] && NET="${NET},tag=${VLAN_TAG}"
case "$IPCONF" in *,gw=*) NET="${NET},gw=${IPCONF#*,gw=}" ;; esac
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$HOSTNAME_" --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "${STORAGE}:${DISK}" --net0 "$NET" --unprivileged 1 --onboot 1 >/dev/null
CT_CREATED=1
pct start "$CTID" >/dev/null
msg_ok "Created + started LXC $CTID"

msg_info "Waiting for network"
ok=0
for _ in $(seq 1 30); do pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 && { ok=1; break; }; sleep 1; done
[ "$ok" = 1 ] || { msg_error "No network — check $BRIDGE has DHCP / the right VLAN."; exit 1; }
msg_ok "Network up"

msg_info "Installing dependencies"
pct exec "$CTID" -- bash -c 'apt-get update >/dev/null && apt-get install -y python3 python3-venv pipx git >/dev/null'
msg_ok "Installed dependencies"

msg_info "Installing $APP (from git; pulls the pyrustuyabridge prerelease wheel)"
pct exec "$CTID" -- bash -euc '
export PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin
pipx install --pip-args=--pre "git+https://github.com/3735943886/rustuya-manager"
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

trap - EXIT
IP=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')
msg_ok "Done — ${APP} web UI: http://${IP}:8373"
[ "$BROKER" = "mqtt://192.168.x.x:1883" ] && echo -e " ${BL}➜${CL} Set broker: pct exec ${CTID} -- sed -i 's#192.168.x.x#<FRAMEWORX_IP>#' /opt/rustuya-manager/data/rustuya-manager.env && pct exec ${CTID} -- systemctl restart rustuya-manager"
