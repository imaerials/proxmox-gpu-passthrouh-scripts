#!/bin/bash
# ============================================================
#  gpu_vm_setup.sh — GPU Passthrough para VM (vfio-pci)
#  Configura vfio-pci para pasar la GPU a una VM KVM/QEMU
#
#  Beelink SER5 / AMD Ryzen 5800H / Proxmox 9.x
#  Uso: bash gpu_vm_setup.sh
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

# ── IDs de GPU detectados automáticamente ───────────────────
GPU_VGA_BUS=$(lspci | grep -iE "VGA.*AMD|Radeon" | awk '{print $1}' | head -1)
GPU_VGA_ID=$(lspci -nn -s "$GPU_VGA_BUS" 2>/dev/null | grep -oP '\[\K[0-9a-f]{4}:[0-9a-f]{4}' | head -1)
GPU_AUD_BUS="${GPU_VGA_BUS%.*}.1"
GPU_AUD_ID=$(lspci -nn -s "$GPU_AUD_BUS" 2>/dev/null | grep -oP '\[\K[0-9a-f]{4}:[0-9a-f]{4}' | head -1)

if [ -z "$GPU_VGA_ID" ]; then
    fail "No se pudo detectar la GPU. Verificá con: lspci | grep -i vga"
fi

echo -e "\n${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║  GPU → VM Setup (vfio-pci passthrough)       ║${NC}"
echo -e "${BOLD}║  VGA:   $GPU_VGA_BUS [$GPU_VGA_ID]                ║${NC}"
echo -e "${BOLD}║  Audio: $GPU_AUD_BUS [$GPU_AUD_ID]                ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"

# ── Verificar IOMMU ──────────────────────────────────────────
echo ""
GPU_GROUP=$(find /sys/kernel/iommu_groups/*/devices/ -name "$GPU_VGA_BUS" 2>/dev/null | grep -oP 'iommu_groups/\K[0-9]+')
if [ -n "$GPU_GROUP" ]; then
    DEV_COUNT=$(ls /sys/kernel/iommu_groups/$GPU_GROUP/devices/ | wc -l)
    ok "GPU en IOMMU Group $GPU_GROUP ($DEV_COUNT dispositivo/s)"
    if [ "$DEV_COUNT" -le 2 ]; then
        ok "Grupo aislado — passthrough limpio ✓"
    else
        warn "GPU comparte grupo IOMMU con $DEV_COUNT dispositivos"
        warn "Puede necesitar ACS override patch"
    fi
else
    warn "No se pudo verificar IOMMU group — asegurate de que IOMMU está activo"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 1 — Kernel cmdline (amd_iommu)"
# ─────────────────────────────────────────────────────────────

CMDLINE=$(cat /proc/cmdline)
NEEDS_REBOOT=false

# --- GRUB ---
if [ -f /etc/default/grub ]; then
    backup /etc/default/grub
    GRUB_LINE=$(grep "^GRUB_CMDLINE_LINUX_DEFAULT" /etc/default/grub | head -1)

    if echo "$CMDLINE" | grep -q "amd_iommu=on"; then
        ok "amd_iommu=on ya está en el cmdline activo"
    else
        sed -i 's|^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"|GRUB_CMDLINE_LINUX_DEFAULT="\1 amd_iommu=on iommu=pt"|' /etc/default/grub
        sed -i 's|  | |g' /etc/default/grub
        update-grub 2>&1 | tail -2 | sed 's/^/    /'
        ok "GRUB actualizado con amd_iommu=on iommu=pt"
        NEEDS_REBOOT=true
    fi
fi

# --- systemd-boot ---
if [ -f /etc/kernel/cmdline ]; then
    backup /etc/kernel/cmdline
    if echo "$CMDLINE" | grep -q "amd_iommu=on"; then
        ok "amd_iommu=on ya está activo"
    else
        CURRENT_KCMDLINE=$(cat /etc/kernel/cmdline | tr -d '\n')
        echo "$CURRENT_KCMDLINE amd_iommu=on iommu=pt" > /etc/kernel/cmdline
        proxmox-boot-tool refresh 2>&1 | tail -2 | sed 's/^/    /'
        ok "systemd-boot actualizado"
        NEEDS_REBOOT=true
    fi
fi

# ─────────────────────────────────────────────────────────────
section "PASO 2 — Blacklist drivers GPU en el host"
# ─────────────────────────────────────────────────────────────

BLACKLIST_CONF="/etc/modprobe.d/blacklist.conf"
backup "$BLACKLIST_CONF"

for driver in amdgpu radeon; do
    if grep -q "^blacklist $driver" "$BLACKLIST_CONF" 2>/dev/null; then
        ok "$driver ya está en blacklist"
    else
        echo "blacklist $driver" >> "$BLACKLIST_CONF"
        ok "Agregado: blacklist $driver"
    fi
done

# Limpiar amdgpu.conf si quedó de config LXC anterior
if [ -f /etc/modprobe.d/amdgpu.conf ]; then
    backup /etc/modprobe.d/amdgpu.conf
    echo "# deshabilitado — GPU en modo VM (vfio-pci)" > /etc/modprobe.d/amdgpu.conf
    ok "amdgpu.conf limpiado"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 3 — Módulos VFIO"
# ─────────────────────────────────────────────────────────────

backup /etc/modules
for mod in vfio vfio_iommu_type1 vfio_pci; do
    add_if_missing "$mod" /etc/modules
done

info "Contenido de /etc/modules:"
grep -v "^#" /etc/modules | grep -v "^$" | sed 's/^/    /'

# ─────────────────────────────────────────────────────────────
section "PASO 4 — Configurar vfio.conf"
# ─────────────────────────────────────────────────────────────

VFIO_CONF="/etc/modprobe.d/vfio.conf"
backup "$VFIO_CONF"

cat > "$VFIO_CONF" << EOF
# vfio-pci passthrough para VM
# GPU:   AMD Cezanne Radeon Vega  [$GPU_VGA_ID]
# Audio: Renoir HDMI Audio        [$GPU_AUD_ID]
options vfio-pci ids=${GPU_VGA_ID},${GPU_AUD_ID}
softdep amdgpu pre: vfio-pci
softdep radeon  pre: vfio-pci
EOF

ok "Creado $VFIO_CONF"
info "Contenido:"
cat "$VFIO_CONF" | sed 's/^/    /'

# ─────────────────────────────────────────────────────────────
section "PASO 5 — Rebuild initramfs"
# ─────────────────────────────────────────────────────────────

info "Ejecutando update-initramfs..."
update-initramfs -u -k all 2>&1 | tail -4 | sed 's/^/    /'
ok "initramfs reconstruido"

# ─────────────────────────────────────────────────────────────
section "RESUMEN Y PRÓXIMOS PASOS"
# ─────────────────────────────────────────────────────────────

echo ""
echo -e "  ${GREEN}${BOLD}✔ Host configurado para GPU passthrough a VM.${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}1. Reiniciá el host:${NC}"
echo -e "     ${CYAN}reboot${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}2. Verificá después del reboot:${NC}"
echo -e "     ${CYAN}lspci -nnk | grep -A3 '$GPU_VGA_BUS'${NC}"
echo -e "     # Debe mostrar: Kernel driver in use: vfio-pci"
echo ""
echo -e "  ${YELLOW}${BOLD}3. Crear/configurar la VM en Proxmox con estos ajustes:${NC}"
echo ""
echo -e "     ${BOLD}Hardware básico:${NC}"
echo -e "     • Machine type:  ${CYAN}q35${NC}"
echo -e "     • BIOS:          ${CYAN}OVMF (UEFI)${NC}"
echo -e "     • CPU type:      ${CYAN}host${NC}"
echo ""
echo -e "     ${BOLD}Agregar PCI Device → GPU (${GPU_VGA_BUS}):${NC}"
echo -e "     • PCI device:    ${CYAN}${GPU_VGA_BUS}${NC} (VGA - ${GPU_VGA_ID})"
echo -e "     • ✅ All Functions"
echo -e "     • ✅ ROM-Bar"
echo -e "     • ✅ PCI-Express"
echo ""
echo -e "     ${BOLD}Agregar PCI Device → GPU Audio (${GPU_AUD_BUS}):${NC}"
echo -e "     • PCI device:    ${CYAN}${GPU_AUD_BUS}${NC} (Audio - ${GPU_AUD_ID})"
echo ""
echo -e "     ${BOLD}Comandos qm equivalentes (reemplazá VMID):${NC}"
echo -e "     ${CYAN}qm set VMID --machine q35${NC}"
echo -e "     ${CYAN}qm set VMID --bios ovmf${NC}"
echo -e "     ${CYAN}qm set VMID --cpu host${NC}"
echo -e "     ${CYAN}qm set VMID --hostpci0 ${GPU_VGA_BUS},allfunc=1,pcie=1,rombar=1${NC}"
echo -e "     ${CYAN}qm set VMID --hostpci1 ${GPU_AUD_BUS},pcie=1${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}4. Dentro de la VM (Windows):${NC}"
echo -e "     • Instalar drivers AMD desde: amd.com/support"
echo -e "     • Para Windows: instalar VirtIO drivers primero"
echo ""
echo -e "  Para deshacer: ${CYAN}bash gpu_rollback.sh${NC}"
echo ""
