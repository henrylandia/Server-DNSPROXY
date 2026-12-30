#!/bin/bash
# ============================================================
# Coltan DNS+Proxy Service — Instalador interactivo
# Para un Debian 12+ recién instalado. Ejecutar como root:
#   bash install.sh
# ============================================================
set -e
export DEBIAN_FRONTEND=noninteractive

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/opt/dnspanel"
REPO_CATEGORIES_DIR="/opt/coltan-dns-proxy"
PAYLOAD_URL_BASE="https://raw.githubusercontent.com/henrylandia/Server-DNSPROXY"
WORK_TMP="$(mktemp -d /tmp/coltan-install.XXXXXX)"
trap 'rm -rf "$WORK_TMP"' EXIT

say()  { echo -e "\n==> $*"; }
fail() { echo -e "\nERROR: $*" >&2; exit 1; }

ask() { # ask "texto" "default" -> REPLY
  local prompt="$1" def="$2" ans
  if [ -n "$def" ]; then read -r -p "$prompt [$def]: " ans </dev/tty; ans="${ans:-$def}"
  else read -r -p "$prompt: " ans </dev/tty; fi
  REPLY="$ans"
}
valid_ip() {
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do [ "$o" -le 255 ] || return 1; done
}
prefix_to_mask() {
  local p=$1 m="" i bits
  for i in 1 2 3 4; do
    if [ "$p" -ge 8 ]; then bits=255; p=$((p-8))
    elif [ "$p" -gt 0 ]; then bits=$((256 - 2**(8-p))); p=0
    else bits=0; fi
    m+="$bits"; [ $i -lt 4 ] && m+="."
  done
  echo "$m"
}

# ---------- 0. Chequeos previos ----------
[ "$(id -u)" -eq 0 ] || fail "Ejecutá este instalador como root."
[ -r /etc/os-release ] && . /etc/os-release
[ "${ID:-}" = "debian" ] || fail "Este instalador es solo para Debian."
[ "${VERSION_ID:-0}" -ge 12 ] 2>/dev/null || fail "Se requiere Debian 12 o superior (detectado: ${VERSION_ID:-?})."
[ -e /dev/tty ] || fail "Se necesita una terminal interactiva."
if [ -d "$INSTALL_DIR" ]; then
  fail "Ya existe ${INSTALL_DIR}. Corré uninstall.sh primero si querés reinstalar."
fi

clear 2>/dev/null || true
echo "===================================================="
echo " Coltan DNS+Proxy Service — Instalación"
echo "===================================================="

apt-get update -qq
apt-get install -y -qq curl ca-certificates openssl iproute2 >/dev/null

# ---------- 1. Preguntas ----------
echo ""
echo "--- 1/5 Placa de red ---"
mapfile -t IFACES < <(ip -o link show | awk -F': ' '{print $2}' | grep -Ev '^(lo|ifb[0-9]*|docker.*|veth.*|br-.*|virbr.*)$')
[ "${#IFACES[@]}" -gt 0 ] || fail "No se encontró ninguna placa de red."
DEF_IFACE=$(ip route | awk '/^default/ {print $5; exit}')
[ -n "$DEF_IFACE" ] || DEF_IFACE="${IFACES[0]}"
echo "Placas detectadas:"
for i in "${!IFACES[@]}"; do
  ifc="${IFACES[$i]}"
  ipa=$(ip -4 -o addr show dev "$ifc" 2>/dev/null | awk '{print $4}' | head -1)
  echo "  $((i+1))) $ifc  ${ipa:-sin IP}"
done
while true; do
  ask "Placa que atiende a la LAN (nombre)" "$DEF_IFACE"
  IFACE="$REPLY"
  printf '%s\n' "${IFACES[@]}" | grep -qx "$IFACE" && break
  echo "  Esa placa no existe, elegí una de la lista."
done

CUR_CIDR=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | head -1)
CUR_IP="${CUR_CIDR%/*}"; CUR_PREFIX="${CUR_CIDR#*/}"
CUR_GW=$(ip route | awk -v i="$IFACE" '/^default/ && $5==i {print $3; exit}')

echo ""
echo "--- 2/5 Dirección IP ---"
echo "  1) Dejar la configuración de red como está (no se toca nada)"
echo "  2) Fijar una IP estática"
ask "Opción" "1"
NET_MODE="$REPLY"
STATIC_IP=""; STATIC_PREFIX=""; STATIC_GW=""; STATIC_DNS=""
if [ "$NET_MODE" = "2" ]; then
  while true; do ask "IP del servidor" "$CUR_IP"; valid_ip "$REPLY" && { STATIC_IP="$REPLY"; break; }; echo "  IP inválida."; done
  while true; do ask "Prefijo de máscara (ej. 24)" "${CUR_PREFIX:-24}"
    [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 8 ] && [ "$REPLY" -le 30 ] && { STATIC_PREFIX="$REPLY"; break; }; echo "  Prefijo inválido (8-30)."; done
  while true; do ask "Gateway" "$CUR_GW"; valid_ip "$REPLY" && { STATIC_GW="$REPLY"; break; }; echo "  Gateway inválido."; done
  STATIC_DNS="1.1.1.1 8.8.8.8"
fi

echo ""
echo "--- 3/5 DNS upstream (a dónde consulta el servidor) ---"
while true; do
  ask "DNS upstream separados por coma" "1.1.1.1,8.8.8.8"
  UPSTREAM="${REPLY// /}"; ok=1
  IFS=',' read -ra _u <<< "$UPSTREAM"
  for u in "${_u[@]}"; do valid_ip "$u" || ok=0; done
  [ "$ok" = 1 ] && [ "${#_u[@]}" -gt 0 ] && break
  echo "  Lista inválida."
done

echo ""
echo "--- 4/5 Panel web ---"
while true; do
  ask "Puerto del panel" "3030"
  [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1024 ] && [ "$REPLY" -le 65535 ] && { PANEL_PORT="$REPLY"; break; }
  echo "  Puerto inválido (1024-65535)."
done
ask "Usuario administrador" "admin"
ADMIN_USER="${REPLY//[^a-zA-Z0-9_.-]/}"
[ -n "$ADMIN_USER" ] || ADMIN_USER="admin"
while true; do
  read -r -s -p "Contraseña del administrador (mín. 8 caracteres): " ADMIN_PASS </dev/tty; echo ""
  if [ "${#ADMIN_PASS}" -lt 8 ]; then echo "  Muy corta."; continue; fi
  read -r -s -p "Repetí la contraseña: " ADMIN_PASS2 </dev/tty; echo ""
  [ "$ADMIN_PASS" = "$ADMIN_PASS2" ] && break
  echo "  No coinciden."
done

echo ""
echo "--- 5/5 Clave de instalación ---"
read -r -s -p "Clave del paquete: " INSTALL_PASSWORD </dev/tty; echo ""
export INSTALL_PASSWORD

# ---------- Resumen ----------
echo ""
echo "===================================================="
echo " Resumen"
echo "===================================================="
echo " Placa:            $IFACE"
if [ "$NET_MODE" = "2" ]; then
  echo " IP estática:      $STATIC_IP/$STATIC_PREFIX  gw $STATIC_GW"
else
  echo " IP:               sin cambios (${CUR_IP:-sin IP})"
fi
echo " DNS upstream:     $UPSTREAM"
echo " Panel:            puerto $PANEL_PORT, usuario $ADMIN_USER"
echo "===================================================="
ask "¿Continuar con la instalación? (s/n)" "s"
[[ "$REPLY" =~ ^[sSyY]$ ]] || fail "Instalación cancelada."

# ---------- 2. Obtener y validar el paquete (antes de instalar nada) ----------
PAYLOAD_ENC="${SCRIPT_DIR}/payload.tar.gz.enc"
if [ ! -f "$PAYLOAD_ENC" ]; then
  say "Descargando paquete..."
  PAYLOAD_ENC="${WORK_TMP}/payload.tar.gz.enc"
  curl -fsSL "${PAYLOAD_URL_BASE}/main/payload.tar.gz.enc" -o "$PAYLOAD_ENC" \
    || curl -fsSL "${PAYLOAD_URL_BASE}/master/payload.tar.gz.enc" -o "$PAYLOAD_ENC" \
    || fail "No se pudo descargar el paquete."
fi
say "Verificando clave..."
PAYLOAD_TAR="${WORK_TMP}/payload.tar.gz"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in "$PAYLOAD_ENC" -out "$PAYLOAD_TAR" \
  -pass env:INSTALL_PASSWORD 2>/dev/null || true
if [ ! -s "$PAYLOAD_TAR" ] || ! tar -tzf "$PAYLOAD_TAR" >/dev/null 2>&1; then
  fail "Clave incorrecta o paquete dañado. No se instaló nada."
fi
unset INSTALL_PASSWORD
export ADMIN_PASS

# ---------- 3. Dependencias del sistema ----------
say "Instalando paquetes del sistema..."
apt-get install -y dnsmasq nftables sniproxy sqlite3 git curl build-essential \
  dnsutils tcpdump rsync jq openssh-server p0f arp-scan iproute2 gnupg

say "Instalando Ookla Speedtest CLI..."
curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.deb.sh | bash
apt-get install -y speedtest

say "Instalando Node.js LTS..."
curl -fsSL https://deb.nodesource.com/setup_lts.x | bash -
apt-get install -y nodejs

say "Instalando pm2..."
npm install -g pm2

# dnsmasq/sniproxy base: los controla el panel, no arrancan solos
systemctl stop dnsmasq sniproxy 2>/dev/null || true
systemctl disable sniproxy 2>/dev/null || true

# ---------- 4. Extraer aplicación ----------
say "Extrayendo aplicación a ${INSTALL_DIR}..."
mkdir -p "$INSTALL_DIR" "${WORK_TMP}/x"
tar -xzf "$PAYLOAD_TAR" -C "${WORK_TMP}/x"
cp -r "${WORK_TMP}/x/app/." "$INSTALL_DIR/"
cp "${WORK_TMP}/x/schema.sql" "$INSTALL_DIR/schema.sql"
cd "$INSTALL_DIR"
say "Instalando dependencias de Node..."
npm install

# ---------- 5. Base de datos ----------
say "Creando base de datos..."
mkdir -p "$INSTALL_DIR/db"
sqlite3 "$INSTALL_DIR/db/panel.db" < "$INSTALL_DIR/schema.sql"

sqlite3 "$INSTALL_DIR/db/panel.db" << SEEDEOF
INSERT OR IGNORE INTO mail_settings (id) VALUES (1);

INSERT OR IGNORE INTO system_settings (key, value) VALUES
  ('websafe_enabled', '0'),
  ('dns_upstream', '${UPSTREAM}'),
  ('repo_url', 'https://raw.githubusercontent.com/henrylandia/coltan-dns-proxy/main');

INSERT OR IGNORE INTO categories (name, source, github_path, enabled_by_default) VALUES
  ('Streaming', 'github', 'categories/streaming.txt', 0),
  ('Porno', 'github', 'categories/porno.txt', 0),
  ('Phishing', 'github', 'security/phishing.txt', 1),
  ('Musica', 'github', 'categories/musica.txt', 0),
  ('Video', 'github', 'categories/video.txt', 0),
  ('Gambling', 'github', 'categories/gambling.txt', 0),
  ('Torrents', 'github', 'categories/torrents.txt', 0),
  ('Software', 'github', 'categories/software.txt', 0),
  ('Noticias', 'github', 'categories/noticias.txt', 0),
  ('Redes Sociales', 'github', 'categories/redes_sociales.txt', 0);

INSERT OR IGNORE INTO websafe_categories (name, github_path) VALUES
  ('Tracking', 'categories/tracking.txt'),
  ('Ads', 'categories/ads.txt');

INSERT OR IGNORE INTO proxy_bypass_groups (name, description, cidrs, enabled) VALUES
  ('Google Workspace', 'Gmail, Drive, Meet y servicios de Google (salen directo, sin proxy)', '', 1),
  ('Microsoft 365', 'Outlook, Teams, Office y login de Microsoft (salen directo, sin proxy)', '', 1);
SEEDEOF

# ---------- 6. Usuario admin ----------
say "Creando usuario ${ADMIN_USER}..."
ADMIN_HASH=$(node -e "console.log(require('bcrypt').hashSync(process.env.ADMIN_PASS, 10))")
sqlite3 "$INSTALL_DIR/db/panel.db" \
  "INSERT INTO users (username, password_hash, role) VALUES ('${ADMIN_USER}', '${ADMIN_HASH}', 'admin');"
unset ADMIN_PASS ADMIN_PASS2

# ---------- 7. .env ----------
JWT_SECRET=$(openssl rand -hex 32)
cat > "$INSTALL_DIR/.env" << EOF
PORT=${PANEL_PORT}
DB_PATH=${INSTALL_DIR}/db/panel.db
JWT_SECRET=${JWT_SECRET}
EOF
chmod 600 "$INSTALL_DIR/.env"

# ---------- 8. Carpetas ----------
mkdir -p /var/log/coltan /etc/dnsmasq.d/clients /etc/dnsmasq.d/websafe /etc/sniproxy/clients "$REPO_CATEGORIES_DIR"
chmod 777 /var/log/coltan

# Rotación de logs (dnsmasq reabre su log con SIGUSR2)
cat > /etc/logrotate.d/coltan << 'LOGEOF'
/var/log/coltan/dnsmasq-client-*.log {
    daily
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    sharedscripts
    postrotate
        for f in /run/dnsmasq-client-*.pid; do [ -f "$f" ] && kill -USR2 "$(cat "$f")" 2>/dev/null; done; true
    endscript
}
/var/log/coltan/p0f.log /var/log/coltan/report-check.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
LOGEOF

# ---------- 9. dnsmasq global (LAN libre) ----------
say "Configurando dnsmasq global..."
[ -f /etc/dnsmasq.conf ] && cp /etc/dnsmasq.conf /etc/dnsmasq.conf.orig
{
  echo "# Generado por el instalador de Coltan DNS+Proxy"
  echo "port=53"
  echo "no-resolv"
  echo "bind-interfaces"
  echo "cache-size=1000"
  IFS=',' read -ra _ups <<< "$UPSTREAM"
  for u in "${_ups[@]}"; do echo "server=$u"; done
  echo "conf-dir=/etc/dnsmasq.d/,*.conf"
} > /etc/dnsmasq.conf

# ---------- 10. Forwarding + NAT ----------
say "Habilitando IP forwarding y NAT de salida..."
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-coltan.conf
sysctl -p /etc/sysctl.d/99-coltan.conf >/dev/null
cat > /etc/nftables-nat.conf << EOF
table ip nat_out
delete table ip nat_out
table ip nat_out {
  chain postrouting {
    type nat hook postrouting priority 100; policy accept;
    oifname "${IFACE}" masquerade
  }
}
EOF
cat > /etc/systemd/system/coltan-nat.service << 'EOF'
[Unit]
Description=NAT de salida de Coltan DNS+Proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables-nat.conf

[Install]
WantedBy=multi-user.target
EOF

# ---------- 9. Unidades systemd (plantillas por cliente) ----------
echo "==> Instalando unidades systemd..."

cat > /etc/systemd/system/dnsmasq-client@.service << 'EOF'
[Unit]
Description=dnsmasq instance for client %i
After=network.target

[Service]
Type=simple
ExecStart=/usr/sbin/dnsmasq --conf-file=/etc/dnsmasq.d/clients/client_%i.conf --keep-in-foreground
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/sniproxy-client@.service << 'EOF'
[Unit]
Description=sniproxy instance for client %i
After=network.target

[Service]
Type=simple
ExecStart=/usr/sbin/sniproxy -f -c /etc/sniproxy/clients/client_%i.conf
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

# ---------- 10. Servicio de restauración al boot ----------
cat > /etc/systemd/system/coltan-restore.service << EOF
[Unit]
Description=Reaplica todas las reglas de Coltan DNS+Proxy al arrancar
After=network-online.target dnsmasq.service
Wants=network-online.target
Before=coltan-bandwidth-restore.service

[Service]
Type=oneshot
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/node -e " \\
  const db = require('./db'); \\
  const { applyClientDns } = require('./dnsmasq.service'); \\
  const { applyClientProxy } = require('./sniproxy.service'); \\
  const { applyRuleset } = require('./firewall.service'); \\
  const clients = db.prepare('SELECT * FROM clients').all(); \\
  for (const c of clients) { \\
    if (c.dns_enabled) { try { applyClientDns(c.id); } catch(e) { console.error('dns', c.id, e.message); } } \\
    if (c.proxy_enabled) { try { applyClientProxy(c.id); } catch(e) { console.error('proxy', c.id, e.message); } } \\
  } \\
  applyRuleset(); \\
  console.log('Reglas reaplicadas para', clients.length, 'clientes'); \\
"

[Install]
WantedBy=multi-user.target
EOF

# ---------- 11. Shaping de ancho de banda al boot ----------
cat > /etc/systemd/system/coltan-bandwidth-restore.service << EOF
[Unit]
Description=Reaplica shaping de ancho de banda al arrancar
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/node -e "const {applyDownloadShaping,applyUploadShaping}=require('./tc.service'); applyDownloadShaping(); applyUploadShaping();"

[Install]
WantedBy=multi-user.target
EOF

# ---------- 12. p0f (detección pasiva de dispositivos) ----------
cat > /etc/systemd/system/coltan-p0f.service << EOF
[Unit]
Description=p0f - deteccion pasiva de dispositivos para Coltan DNS+Proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/sbin/p0f -i ${IFACE} -o /var/log/coltan/p0f.log
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

# ---------- 13. Sync de bypass (Google/Microsoft) diario ----------
cat > /etc/systemd/system/coltan-bypass-sync.service << EOF
[Unit]
Description=Sincroniza rangos de bypass (Google, Microsoft) para el proxy

[Service]
Type=oneshot
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/node -e "const {syncGoogle,syncMicrosoft365,syncMicrosoftAuthHosts}=require('./bypass-sync.service'); (async()=>{await syncGoogle();await syncMicrosoft365();await syncMicrosoftAuthHosts();require('./firewall.service').applyRuleset();})();"
EOF

cat > /etc/systemd/system/coltan-bypass-sync.timer << 'EOF'
[Unit]
Description=Corre la sync de bypass todos los días

[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

# ---------- 14. Sync de Web Safe diario ----------
cat > /etc/systemd/system/coltan-websafe-sync.service << EOF
[Unit]
Description=Sincroniza listas de Web Safe (tracking/ads)

[Service]
Type=oneshot
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/node -e "const {syncWebsafeCategories,applyWebsafeToggle,getWebsafeStatus}=require('./websafe.service'); syncWebsafeCategories().then(()=>{ if(getWebsafeStatus().enabled) applyWebsafeToggle(true); });"
EOF

cat > /etc/systemd/system/coltan-websafe-sync.timer << 'EOF'
[Unit]
Description=Corre la sync de Web Safe todos los días

[Timer]
OnCalendar=*-*-* 04:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

# ---------- 15. Collector de tráfico (cada 5 min) ----------
cat > /etc/systemd/system/coltan-traffic-collector.service << EOF
[Unit]
Description=Recolecta muestras de tráfico por identificador

[Service]
Type=oneshot
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/node -e "require('./traffic-collector.service').collectTrafficSample();"
EOF

cat > /etc/systemd/system/coltan-traffic-collector.timer << 'EOF'
[Unit]
Description=Corre el collector de tráfico cada 5 minutos

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF

# ---------- 16. Chequeo de reporte por mail (cada hora) ----------
cat > /etc/systemd/system/coltan-report-check.service << EOF
[Unit]
Description=Chequea si corresponde enviar el reporte automatico por mail

[Service]
Type=oneshot
WorkingDirectory=${INSTALL_DIR}
ExecStart=/usr/bin/node -e "require('./report.service').checkAndSendIfDue().then(r => console.log(JSON.stringify(r)));"
StandardOutput=append:/var/log/coltan/report-check.log
EOF

cat > /etc/systemd/system/coltan-report-check.timer << 'EOF'
[Unit]
Description=Corre el chequeo de reporte cada hora

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF


# ---------- 11. pm2 ----------
say "Configurando pm2..."
cd "$INSTALL_DIR"
pm2 start server.js --name dnspanel
pm2 save
pm2 startup systemd -u root --hp /root >/dev/null

# ---------- 12. Habilitar todo ----------
say "Habilitando servicios..."
systemctl daemon-reload
systemctl enable --now dnsmasq
systemctl enable --now coltan-nat.service
systemctl enable coltan-restore.service
systemctl enable coltan-bandwidth-restore.service
systemctl enable --now coltan-p0f.service
systemctl enable --now coltan-bypass-sync.timer
systemctl enable --now coltan-websafe-sync.timer
systemctl enable --now coltan-traffic-collector.timer
systemctl enable --now coltan-report-check.timer

# ---------- Primera sincronización de bypass (Google / Microsoft) ----------
say "Sincronizando rangos de bypass de Google y Microsoft..."
(cd "$INSTALL_DIR" && node -e "
const b = require('./bypass-sync.service');
(async () => {
  console.log(JSON.stringify(await b.syncAllBypassGroups()));
  console.log(JSON.stringify(await b.syncMicrosoftAuthHosts()));
  require('./firewall.service').applyRuleset();
})().catch(e => console.error('sync de bypass:', e.message));
") || echo "  (no se pudo sincronizar ahora; lo hace el timer diario)"

# ---------- 13. IP estática (al final, para no cortar la instalación) ----------
FINAL_IP="${CUR_IP}"
if [ "$NET_MODE" = "2" ]; then
  say "Guardando IP estática en /etc/network/interfaces..."
  [ -f /etc/network/interfaces ] && cp /etc/network/interfaces /etc/network/interfaces.bak-coltan
  cat > /etc/network/interfaces << EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto ${IFACE}
iface ${IFACE} inet static
    address ${STATIC_IP}
    netmask $(prefix_to_mask "$STATIC_PREFIX")
    gateway ${STATIC_GW}
    dns-nameservers ${STATIC_DNS}
EOF
  FINAL_IP="$STATIC_IP"
fi

echo ""
echo "===================================================="
echo " Instalación completa"
echo "===================================================="
echo ""
echo " Panel:      http://${FINAL_IP}:${PANEL_PORT}"
echo " Usuario:    ${ADMIN_USER}"
echo " Contraseña: la que ingresaste"
echo ""
if [ "$NET_MODE" = "2" ]; then
  echo " La IP estática queda aplicada al reiniciar."
  ask "¿Reiniciar ahora? (s/n)" "s"
  [[ "$REPLY" =~ ^[sSyY]$ ]] && reboot || true
fi
