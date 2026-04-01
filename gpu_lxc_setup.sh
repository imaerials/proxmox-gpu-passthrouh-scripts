#!/bin/bash
# ============================================================
#  gpu_lxc_setup.sh — GPU para LXC (Ollama / ROCm / Transcoding)
#  Configura amdgpu en el host y expone la GPU al LXC indicado
#
#  Beelink SER5 / AMD Ryzen 5800H / Proxmox 9.x
#  Uso: bash gpu_lxc_setup.sh [LXC_ID]
#  Ej:  bash gpu_lxc_setup.sh 103
# ============================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

ok()      { echo -e "  ${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "  ${YELLOW}[WARN]${NC}  $1"; }
fail()    { echo -e "  ${RED}[FAIL]${NC}  $1"; exit 1; }
info()    { echo -e "  ${CYAN}[INFO]${NC}  $1"; }
section() {
    echo -e "\n${BOLD}╔══════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║  $1${NC}"
    echo -e "${BOLD}╚══════════════════════════════════════════╝${NC}"
}
backup()  {
    [ -f "$1" ] && cp "$1" "${1}.bak.$(date +%Y%m%d_%H%M%S)" && ok "Backup: ${1}.bak.*"
}
add_if_missing() {
    grep -qF "$1" "$2" 2>/dev/null || { echo "$1" >> "$2"; ok "Agregado: $1"; return; }
    ok "Ya existe: $1"
}

if [ "$EUID" -ne 0 ]; then fail "Corré como root"; fi

# ── LXC ID ───────────────────────────────────────────────────
LXC_ID="${1:-}"
if [ -z "$LXC_ID" ]; then
    echo ""
    info "LXCs disponibles:"
    pct list 2>/dev/null | sed 's/^/    /'
    echo ""
    read -p "  Ingresá el ID del LXC al que querés asignar la GPU: " LXC_ID
fi

LXC_CONF="/etc/pve/lxc/${LXC_ID}.conf"
if [ ! -f "$LXC_CONF" ]; then
    fail "No existe el LXC con ID $LXC_ID (no encontré $LXC_CONF)"
fi

LXC_NAME=$(grep "^hostname:" "$LXC_CONF" 2>/dev/null | awk '{print $2}')

echo -e "\n${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║  GPU → LXC Setup                              ║${NC}"
echo -e "${BOLD}║  Driver: amdgpu (host) + device passthrough  ║${NC}"
echo -e "${BOLD}║  LXC target: $LXC_ID ($LXC_NAME)$(printf '%*s' $((23 - ${#LXC_ID} - ${#LXC_NAME})) '')║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"

# ── Verificar que no hay vfio activo ─────────────────────────
CURRENT_DRIVER=$(lspci -k -s "04:00.0" 2>/dev/null | grep "Kernel driver in use" | awk '{print $NF}')
if [ "$CURRENT_DRIVER" = "vfio-pci" ]; then
    warn "La GPU está actualmente usando vfio-pci (modo VM)"
    warn "Este script va a revertir eso y configurar amdgpu"
    echo ""
    read -p "  ¿Continuar? (s/N): " confirm
    [[ "$confirm" =~ ^[sS]$ ]] || { echo "Cancelado."; exit 0; }
fi

# ─────────────────────────────────────────────────────────────
section "PASO 1 — Revertir vfio-pci (si estaba configurado)"
# ─────────────────────────────────────────────────────────────

# Limpiar vfio.conf
VFIO_CONF="/etc/modprobe.d/vfio.conf"
backup "$VFIO_CONF"
cat > "$VFIO_CONF" << 'EOF'
# vfio-pci deshabilitado — GPU en modo LXC (amdgpu)
EOF
ok "vfio.conf limpiado"

# Quitar módulos vfio de /etc/modules
backup /etc/modules
sed -i '/^vfio/d' /etc/modules
ok "Módulos vfio removidos de /etc/modules"

# Quitar iommu del cmdline de GRUB
if [ -f /etc/default/grub ]; then
    backup /etc/default/grub
    sed -i 's/ amd_iommu=on//g; s/ iommu=pt//g' /etc/default/grub
    update-grub 2>&1 | tail -2 | sed 's/^/    /'
    ok "Parámetros iommu removidos de GRUB"
fi

# Quitar iommu de systemd-boot si existe
if [ -f /etc/kernel/cmdline ]; then
    backup /etc/kernel/cmdline
    sed -i 's/ amd_iommu=on//g; s/ iommu=pt//g' /etc/kernel/cmdline
    proxmox-boot-tool refresh 2>&1 | tail -2 | sed 's/^/    /'
    ok "Parámetros iommu removidos de systemd-boot"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 2 — Habilitar amdgpu en el host"
# ─────────────────────────────────────────────────────────────

BLACKLIST_CONF="/etc/modprobe.d/blacklist.conf"
backup "$BLACKLIST_CONF"

# Quitar blacklist de amdgpu y radeon
sed -i '/^blacklist amdgpu/d'  "$BLACKLIST_CONF" 2>/dev/null
sed -i '/^blacklist radeon/d'  "$BLACKLIST_CONF" 2>/dev/null
ok "Removido blacklist de amdgpu y radeon"

# Asegurar que amdgpu carga al boot
MODULES_CONF="/etc/modprobe.d/amdgpu.conf"
cat > "$MODULES_CONF" << 'EOF'
# Habilitar amdgpu para uso en LXC
# sin opciones especiales — modo compatibilidad máxima
softdep amdgpu post: drm_kms_helper
EOF
ok "Creado $MODULES_CONF"

if modinfo amdgpu &>/dev/null; then
    ok "Módulo amdgpu disponible en el kernel $(uname -r)"
else
    warn "Módulo amdgpu no encontrado — puede faltar firmware AMD"
    info "Instalá firmware con: apt install firmware-amd-graphics"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 3 — Configurar LXC $LXC_ID ($LXC_NAME)"
# ─────────────────────────────────────────────────────────────

backup "$LXC_CONF"

info "Configuración actual del LXC:"
cat "$LXC_CONF" | sed 's/^/    /'
echo ""

# Determinar major numbers de los devices en este sistema
# card0 → 226:0 / renderD128 → 226:128 / kfd → usualmente 238:0
CARD_MAJOR=226
RENDER_MINOR=128
KFD_MAJOR=$(ls -la /dev/kfd 2>/dev/null | awk '{print $5}' | tr -d ',')
KFD_MAJOR=${KFD_MAJOR:-238}

# Agregar permisos de cgroup2 para los devices
add_if_missing "lxc.cgroup2.devices.allow: c ${CARD_MAJOR}:0 rwm"     "$LXC_CONF"
add_if_missing "lxc.cgroup2.devices.allow: c ${CARD_MAJOR}:${RENDER_MINOR} rwm" "$LXC_CONF"
add_if_missing "lxc.cgroup2.devices.allow: c ${KFD_MAJOR}:0 rwm"      "$LXC_CONF"

# Mount de los devices dentro del LXC
add_if_missing "lxc.mount.entry: /dev/dri dev/dri none bind,optional,create=dir"      "$LXC_CONF"
add_if_missing "lxc.mount.entry: /dev/kfd dev/kfd none bind,optional,create=file 0 0" "$LXC_CONF"

# Features
# Quitar features duplicadas antes de agregar
sed -i '/^features:/d' "$LXC_CONF"
echo "features: nesting=1" >> "$LXC_CONF"
ok "features: nesting=1 configurado"

echo ""
info "Configuración actualizada del LXC:"
cat "$LXC_CONF" | sed 's/^/    /'

# ─────────────────────────────────────────────────────────────
section "PASO 4 — Reconstruir initramfs"
# ─────────────────────────────────────────────────────────────

info "Ejecutando update-initramfs..."
update-initramfs -u -k all 2>&1 | tail -4 | sed 's/^/    /'
ok "initramfs reconstruido"

# ─────────────────────────────────────────────────────────────
section "RESUMEN Y PRÓXIMOS PASOS"
# ─────────────────────────────────────────────────────────────

echo ""
echo -e "  ${GREEN}${BOLD}✔ Configuración completa.${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}1. Reiniciá el host:${NC}"
echo -e "     ${CYAN}reboot${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}2. Verificá que amdgpu cargó (después del reboot):${NC}"
echo -e "     ${CYAN}lspci -nnk | grep -A3 '04:00.0'${NC}"
echo -e "     ${CYAN}ls /dev/dri/${NC}   # → card0  renderD128"
echo -e "     ${CYAN}ls /dev/kfd${NC}    # → debe existir"
echo ""
echo -e "  ${YELLOW}${BOLD}3. Iniciá el LXC y verificá los devices:${NC}"
echo -e "     ${CYAN}pct start $LXC_ID${NC}"
echo -e "     ${CYAN}pct exec $LXC_ID -- ls -la /dev/dri/${NC}"
echo -e "     ${CYAN}pct exec $LXC_ID -- ls -la /dev/kfd${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}4. Verificá que Ollama usa la GPU:${NC}"
echo -e "     ${CYAN}pct exec $LXC_ID -- journalctl -u ollama --no-pager | grep -i 'gpu\|rocm\|amd'${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}5. Si Ollama no detecta la GPU:${NC}"
echo -e "     Dentro del LXC instalá ROCm:"
echo -e "     ${CYAN}apt install rocm-hip-sdk rocm-opencl-sdk${NC}"
echo ""
echo -e "  Para deshacer: ${CYAN}bash gpu_rollback.sh${NC}"
echo ""
