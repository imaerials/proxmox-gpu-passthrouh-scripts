#!/usr/bin/env bash
# =============================================================================
#  Ollama LXC — AMD ROCm Edition
#  Instala Ollama con soporte GPU AMD (ROCm) en un LXC de Proxmox VE
#  Uso: bash ollama-rocm-lxc.sh
# =============================================================================

# ─── Log ─────────────────────────────────────────────────────────────────────
BUILD_LOG="/tmp/ollama-rocm-lxc-$(date +%Y%m%d_%H%M%S).log"
touch "$BUILD_LOG"

# ─── Colores ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# ─── Logging ──────────────────────────────────────────────────────────────────
msg_info()  { echo -e "  ${CYAN}  ⚡ ${1}${NC}";  echo "  [INFO] $1" >> "$BUILD_LOG"; }
msg_ok()    { echo -e "  ${GREEN} ✓ ${1}${NC}";   echo "  [OK]   $1" >> "$BUILD_LOG"; }
msg_warn()  { echo -e "  ${YELLOW} ⚠ ${1}${NC}";  echo "  [WARN] $1" >> "$BUILD_LOG"; }
msg_error() { echo -e "  ${RED} ✗ ${1}${NC}";     echo "  [ERR]  $1" >> "$BUILD_LOG"; exit 1; }
msg_title() {
  echo -e "\n${BOLD}${BLUE}▶ ${1}${NC}"
  echo "" >> "$BUILD_LOG"
  echo "=== $1 ===" >> "$BUILD_LOG"
}

# ─── Error handler global ─────────────────────────────────────────────────────
set -Eeuo pipefail
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

on_error() {
  local line="$1" cmd="$2"
  echo ""
  echo -e "  ${RED}${BOLD}✗ ERROR en línea ${line}${NC}"
  echo -e "  ${RED}  Comando fallido: ${cmd}${NC}"
  echo ""
  echo -e "  ${YELLOW}  Últimas 20 líneas del log:${NC}"
  tail -20 "$BUILD_LOG" 2>/dev/null | sed 's/^/    /'
  echo ""
  echo -e "  ${YELLOW}  Log completo: cat ${BUILD_LOG}${NC}"
  echo ""
  exit 1
}

# ─── Ejecutar dentro del LXC con manejo de errores ───────────────────────────
lxc_exec() {
  # lxc_exec "descripción" "comando bash"
  local desc="$1"
  local cmd="$2"
  echo "  [LXC] $desc" >> "$BUILD_LOG"
  if ! pct exec "$CTID" -- bash -c "$cmd" >> "$BUILD_LOG" 2>&1; then
    echo ""
    echo -e "  ${RED}✗ Falló dentro del LXC: ${desc}${NC}"
    echo -e "  ${YELLOW}  Últimas líneas del log:${NC}"
    tail -20 "$BUILD_LOG" | sed 's/^/    /'
    echo ""
    echo -e "  ${YELLOW}  Log completo: cat ${BUILD_LOG}${NC}"
    exit 1
  fi
}

# ─── Header ───────────────────────────────────────────────────────────────────
header() {
  clear
  echo -e "${CYAN}${BOLD}"
  echo "  ╔═══════════════════════════════════════════════════╗"
  echo "  ║          OLLAMA LXC — AMD ROCm Edition            ║"
  echo "  ║     Proxmox VE — GPU Passthrough Automatizado     ║"
  echo "  ╚═══════════════════════════════════════════════════╝"
  echo -e "${NC}"
  echo -e "  ${BLUE}Log en: ${BUILD_LOG}${NC}"
  echo ""
}

# ─── Verificar Proxmox ───────────────────────────────────────────────────────
check_proxmox() {
  msg_title "Verificando entorno Proxmox"
  command -v pct &>/dev/null  || msg_error "Ejecutá este script en el HOST de Proxmox VE."
  pveversion &>/dev/null      || msg_error "No se detectó Proxmox VE."
  msg_ok "Proxmox VE: $(pveversion | head -1)"
}

# ─── Verificar GPU AMD ────────────────────────────────────────────────────────
check_amd_gpu() {
  msg_title "Detectando GPU AMD"

  if ! lsmod | grep -q amdgpu 2>/dev/null; then
    msg_info "Cargando módulo amdgpu..."
    modprobe amdgpu >> "$BUILD_LOG" 2>&1 || true
    sleep 2
  fi

  ls /dev/dri/renderD128 &>/dev/null \
    || msg_error "/dev/dri/renderD128 no encontrado. Verificá que amdgpu esté cargado en el host."

  ls /dev/kfd &>/dev/null \
    || msg_error "/dev/kfd no encontrado. ROCm requiere este dispositivo.\n  Agregá 'amdgpu' a /etc/modules y reiniciá el host."

  GPU_NAME=$(lspci 2>/dev/null | grep -i "vga\|display\|3d" | grep -i "amd\|ati" \
             | head -1 | sed 's/.*: //' || echo "AMD GPU")
  KFD_MAJOR=$(printf '%d' "0x$(stat -c '%t' /dev/kfd)")
  KFD_MINOR=$(printf '%d' "0x$(stat -c '%T' /dev/kfd)")

  msg_ok "GPU detectada: ${GPU_NAME}"
  msg_ok "Dispositivos: /dev/kfd (${KFD_MAJOR}:${KFD_MINOR}), /dev/dri/renderD128"
}

# ─── Configuración interactiva ────────────────────────────────────────────────
configure() {
  msg_title "Configuración del LXC"
  echo ""

  # CTID
  DEFAULT_CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo "200")
  read -rp "  ID del contenedor [${DEFAULT_CTID}]: " INPUT_CTID
  CTID=${INPUT_CTID:-$DEFAULT_CTID}
  pct status "$CTID" &>/dev/null && msg_error "Ya existe un LXC con ID ${CTID}."

  read -rp "  Hostname [ollama-rocm]: " HOSTNAME
  HOSTNAME=${HOSTNAME:-ollama-rocm}

  read -rp "  Memoria RAM en MB [12288]: " MEMORY
  MEMORY=${MEMORY:-12288}

  read -rp "  Cores de CPU [4]: " CORES
  CORES=${CORES:-4}

  read -rp "  Tamaño de disco en GB [64]: " DISK
  DISK=${DISK:-64}

  # Detectar storage disponible
  DEFAULT_STORAGE=$(pvesm status --content rootdir 2>/dev/null \
    | awk 'NR>1 && $3=="active" {print $1; exit}')
  DEFAULT_STORAGE=${DEFAULT_STORAGE:-local-lvm}
  read -rp "  Storage [${DEFAULT_STORAGE}]: " INPUT_STORAGE
  STORAGE=${INPUT_STORAGE:-$DEFAULT_STORAGE}

  # Validar storage
  if ! pvesm status 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$STORAGE"; then
    msg_error "Storage '${STORAGE}' no encontrado.\n  Ejecutá 'pvesm status' para ver los disponibles."
  fi

  read -rp "  Bridge de red [vmbr0]: " BRIDGE
  BRIDGE=${BRIDGE:-vmbr0}

  read -rp "  Timezone [America/Argentina/Buenos_Aires]: " TIMEZONE
  TIMEZONE=${TIMEZONE:-America/Argentina/Buenos_Aires}

  # Password con confirmación
  while true; do
    echo -ne "  Contraseña root del LXC: "
    read -rs PASSWORD; echo ""
    if [ -z "$PASSWORD" ]; then
      PASSWORD=$(openssl rand -base64 12)
      echo -e "  ${YELLOW}Contraseña generada: ${BOLD}${PASSWORD}${NC}"
      break
    fi
    echo -ne "  Confirmá la contraseña:   "
    read -rs PASSWORD_CONFIRM; echo ""
    if [ "$PASSWORD" = "$PASSWORD_CONFIRM" ]; then
      msg_ok "Contraseña confirmada"
      break
    else
      msg_warn "Las contraseñas no coinciden, intentá de nuevo."
    fi
  done

  read -rp "  HSA GFX version override [9.0.0]: " GFX_VERSION
  GFX_VERSION=${GFX_VERSION:-9.0.0}

  echo ""
  echo -e "  ${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "  ${BOLD}Resumen:${NC}"
  echo -e "  ${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo -e "  CTID:       ${CYAN}${CTID}${NC}"
  echo -e "  Hostname:   ${CYAN}${HOSTNAME}${NC}"
  echo -e "  RAM:        ${CYAN}${MEMORY} MB${NC}"
  echo -e "  Cores:      ${CYAN}${CORES}${NC}"
  echo -e "  Disco:      ${CYAN}${DISK} GB${NC}"
  echo -e "  Storage:    ${CYAN}${STORAGE}${NC}"
  echo -e "  Bridge:     ${CYAN}${BRIDGE}${NC}"
  echo -e "  GFX:        ${CYAN}${GFX_VERSION}${NC}"
  echo -e "  ${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  echo ""
  read -rp "  ¿Continuar con la instalación? [s/N]: " CONFIRM
  [[ "$CONFIRM" =~ ^[sS]$ ]] || { echo "  Cancelado."; exit 0; }
}

# ─── Template Ubuntu 24.04 ────────────────────────────────────────────────────
get_template() {
  msg_title "Preparando template"
  msg_info "Buscando template Ubuntu 24.04..."

  TEMPLATE=$(pveam list local 2>/dev/null \
    | grep "ubuntu-24.04-standard" | tail -1 | awk '{print $1}')

  if [ -z "$TEMPLATE" ]; then
    msg_info "Descargando template Ubuntu 24.04..."
    pveam update >> "$BUILD_LOG" 2>&1
    TEMPLATE_NAME=$(pveam available --section system 2>/dev/null \
      | grep "ubuntu-24.04-standard" | tail -1 | awk '{print $2}')
    [ -z "$TEMPLATE_NAME" ] && msg_error "No se encontró template Ubuntu 24.04."
    pveam download local "$TEMPLATE_NAME" >> "$BUILD_LOG" 2>&1
    TEMPLATE="local:vztmpl/${TEMPLATE_NAME}"
  fi

  msg_ok "Template: ${TEMPLATE}"
}

# ─── Crear LXC ────────────────────────────────────────────────────────────────
create_lxc() {
  msg_title "Creando LXC"
  msg_info "Creando contenedor ${CTID}..."

  pct create "$CTID" "$TEMPLATE" \
    --hostname   "$HOSTNAME" \
    --memory     "$MEMORY" \
    --cores      "$CORES" \
    --rootfs     "${STORAGE}:${DISK}" \
    --net0       "name=eth0,bridge=${BRIDGE},ip=dhcp,ip6=auto,type=veth" \
    --ostype     ubuntu \
    --password   "$PASSWORD" \
    --unprivileged 1 \
    --features   "nesting=1,keyctl=1" \
    --timezone   "$TIMEZONE" \
    --swap       512 \
    --tags       "ai,ollama,rocm" \
    --onboot     1 >> "$BUILD_LOG" 2>&1

  msg_ok "LXC ${CTID} creado"
}

# ─── Passthrough GPU ──────────────────────────────────────────────────────────
configure_gpu_passthrough() {
  msg_title "Configurando passthrough de GPU AMD"

  KFD_MAJOR=$(printf '%d' "0x$(stat -c '%t' /dev/kfd)")
  KFD_MINOR=$(printf '%d' "0x$(stat -c '%T' /dev/kfd)")
  VIDEO_GID=$(getent group video  2>/dev/null | cut -d: -f3 || echo "44")
  RENDER_GID=$(getent group render 2>/dev/null | cut -d: -f3 || echo "993")

  cat >> /etc/pve/lxc/${CTID}.conf << EOF

# ── AMD GPU Passthrough (ROCm) ──
dev0: /dev/dri/renderD128,gid=${RENDER_GID}
dev1: /dev/dri/card0,gid=${VIDEO_GID}
dev2: /dev/kfd,gid=${VIDEO_GID}
lxc.cgroup2.devices.allow: c 226:* rwm
lxc.cgroup2.devices.allow: c ${KFD_MAJOR}:${KFD_MINOR} rwm
EOF

  echo "  [GPU] Config LXC:" >> "$BUILD_LOG"
  cat /etc/pve/lxc/${CTID}.conf >> "$BUILD_LOG"

  msg_ok "/dev/dri/renderD128  (gid=${RENDER_GID})"
  msg_ok "/dev/dri/card0       (gid=${VIDEO_GID})"
  msg_ok "/dev/kfd             (gid=${VIDEO_GID}, ${KFD_MAJOR}:${KFD_MINOR})"
}

# ─── Iniciar LXC ─────────────────────────────────────────────────────────────
start_lxc() {
  msg_title "Iniciando LXC"
  msg_info "Arrancando contenedor..."
  pct start "$CTID" >> "$BUILD_LOG" 2>&1
  sleep 5

  local retries=15
  until pct exec "$CTID" -- true >> "$BUILD_LOG" 2>&1; do
    sleep 2
    ((retries--))
    [ $retries -le 0 ] \
      && msg_error "Timeout esperando al LXC.\n  Revisá: journalctl -u pve-container@${CTID}"
  done
  msg_ok "LXC ${CTID} en línea"
}

# ─── Instalación dentro del LXC ──────────────────────────────────────────────
install_inside_lxc() {
  msg_title "Instalando dentro del LXC"

  msg_info "Actualizando paquetes..."
  lxc_exec "apt-get update"  "apt-get update -qq"
  lxc_exec "apt-get upgrade" "DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq"
  lxc_exec "dependencias"    "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl wget gnupg ca-certificates zstd"
  msg_ok "Sistema actualizado"

  msg_info "Creando grupos render y video..."
  lxc_exec "grupos" "groupadd -f render; groupadd -f video"
  msg_ok "Grupos configurados"

  msg_info "Instalando Ollama (instalador oficial con soporte ROCm)..."
  lxc_exec "instalar ollama" "curl -fsSL https://ollama.com/install.sh | sh"
  OLLAMA_VER=$(pct exec "$CTID" -- ollama --version 2>/dev/null || echo "desconocida")
  msg_ok "Ollama instalado: ${OLLAMA_VER}"

  # Verificar libs ROCm
  ROCM_LIBS=$(pct exec "$CTID" -- bash -c \
    "ls /usr/local/lib/ollama/lib/ollama/ 2>/dev/null | grep -ci rocm" 2>/dev/null || echo "0")
  if [ "${ROCM_LIBS:-0}" -gt 0 ]; then
    msg_ok "Binario Ollama con soporte ROCm (${ROCM_LIBS} libs detectadas)"
  else
    msg_warn "No se detectaron libs ROCm en el binario — el override HSA se aplica igual"
  fi

  msg_info "Configurando override ROCm (HSA_OVERRIDE_GFX_VERSION=${GFX_VERSION})..."
  lxc_exec "crear dir override" "mkdir -p /etc/systemd/system/ollama.service.d"

  # Escribir override — sin heredoc para evitar problemas con variables
  pct exec "$CTID" -- bash -c "
cat > /etc/systemd/system/ollama.service.d/rocm.conf << 'ROCMEOF'
[Service]
Environment=\"HSA_OVERRIDE_GFX_VERSION=${GFX_VERSION}\"
Environment=\"ROCR_VISIBLE_DEVICES=0\"
Environment=\"LD_LIBRARY_PATH=/opt/rocm/lib\"
ROCMEOF
" >> "$BUILD_LOG" 2>&1
  msg_ok "Override ROCm configurado"

  msg_info "Reiniciando servicio Ollama..."
  lxc_exec "daemon-reload"   "systemctl daemon-reload"
  lxc_exec "enable ollama"   "systemctl enable ollama --quiet"
  lxc_exec "restart ollama"  "systemctl restart ollama"
  sleep 5

  # Estado del servicio
  SERVICE_STATUS=$(pct exec "$CTID" -- systemctl is-active ollama 2>/dev/null || echo "unknown")
  if [ "$SERVICE_STATUS" = "active" ]; then
    msg_ok "Servicio Ollama: ${SERVICE_STATUS}"
  else
    msg_warn "Servicio Ollama: ${SERVICE_STATUS}"
  fi

  # Verificación de GPU
  sleep 3
  INFERENCE=$(pct exec "$CTID" -- bash -c \
    "journalctl -u ollama --no-pager -n 50 2>/dev/null | grep 'inference compute' | tail -1" \
    2>/dev/null || echo "")

  echo ""
  echo -e "  ${BOLD}Detección de hardware:${NC}"
  if echo "$INFERENCE" | grep -q "library=rocm"; then
    echo -e "  ${GREEN}${BOLD}  🎉 GPU AMD con ROCm — ¡funcionando!${NC}"
  elif echo "$INFERENCE" | grep -q "library=cpu"; then
    echo -e "  ${YELLOW}  ⚠ CPU — reiniciá el LXC y volvé a verificar${NC}"
  else
    echo -e "  ${YELLOW}  ? No determinado aún — verificá después del reinicio${NC}"
  fi

  # Últimas líneas de log de Ollama
  echo ""
  echo -e "  ${BOLD}Logs de Ollama (últimas líneas):${NC}"
  pct exec "$CTID" -- bash -c \
    "journalctl -u ollama --no-pager -n 8 2>/dev/null" \
    2>/dev/null | sed 's/^/    /' || true
}

# ─── Resumen final ────────────────────────────────────────────────────────────
show_summary() {
  sleep 2
  IP=$(pct exec "$CTID" -- ip -4 addr show eth0 2>/dev/null \
    | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -1 || echo "dhcp-pendiente")

  echo ""
  echo -e "${GREEN}${BOLD}"
  echo "  ╔══════════════════════════════════════════════════╗"
  echo "  ║          ✓  INSTALACIÓN COMPLETADA              ║"
  echo "  ╚══════════════════════════════════════════════════╝"
  echo -e "${NC}"
  echo -e "  ${BOLD}LXC ID:${NC}       ${CYAN}${CTID}${NC}"
  echo -e "  ${BOLD}Hostname:${NC}     ${CYAN}${HOSTNAME}${NC}"
  echo -e "  ${BOLD}IP:${NC}           ${CYAN}${IP}${NC}"
  echo -e "  ${BOLD}Ollama API:${NC}   ${CYAN}http://${IP}:11434${NC}"
  echo -e "  ${BOLD}Log:${NC}          ${YELLOW}${BUILD_LOG}${NC}"
  echo ""
  echo -e "  ${BOLD}Verificar GPU:${NC}"
  echo -e "  ${YELLOW}pct exec ${CTID} -- journalctl -u ollama | grep 'inference compute'${NC}"
  echo -e "  ${GREEN}library=rocm${NC} → GPU  |  ${RED}library=cpu${NC} → CPU"
  echo ""
  echo -e "  ${BOLD}Comandos:${NC}"
  echo -e "  ${YELLOW}pct enter ${CTID}${NC}                         entrar al LXC"
  echo -e "  ${YELLOW}ollama run llama3.2:3b${NC}                   probar modelo"
  echo -e "  ${YELLOW}watch -n1 rocm-smi${NC}                       monitorear GPU"
  echo ""
  echo -e "  ${BOLD}Si sigue en CPU después del reinicio:${NC}"
  echo -e "  ${YELLOW}pct stop ${CTID} && pct start ${CTID}${NC}"
  echo ""
}

# ─── Main ─────────────────────────────────────────────────────────────────────
main() {
  header
  check_proxmox
  check_amd_gpu
  configure
  get_template
  create_lxc
  configure_gpu_passthrough
  start_lxc
  install_inside_lxc
  show_summary
}

main "$@"