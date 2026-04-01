#!/bin/bash
# ============================================================
#  gpu_rollback.sh — Rollback completo a estado neutro
#  Revierte TODA configuración de GPU passthrough (LXC o VM)
#  y deja el sistema en estado limpio / sin passthrough
#
#  Beelink SER5 / AMD Ryzen 5800H / Proxmox 9.x
#  Uso: bash gpu_rollback.sh
# ============================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

ok()      { echo -e "  ${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "  ${YELLOW}[WARN]${NC}  $1"; }
fail()    { echo -e "  ${RED}[FAIL]${NC}  $1"; }
info()    { echo -e "  ${CYAN}[INFO]${NC}  $1"; }
section() {
    echo -e "\n${BOLD}╔══════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║  $1${NC}"
    echo -e "${BOLD}╚══════════════════════════════════════════╝${NC}"
}
backup()  {
    [ -f "$1" ] && cp "$1" "${1}.bak.rollback.$(date +%Y%m%d_%H%M%S)" && ok "Backup: ${1}.bak.rollback.*"
}

if [ "$EUID" -ne 0 ]; then echo "Corré como root"; exit 1; fi

echo -e "\n${BOLD}╔══════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║  GPU Rollback — Restaurar estado neutro      ║${NC}"
echo -e "${BOLD}║  Borra: vfio, blacklists, LXC device mounts  ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════╝${NC}"

echo ""
warn "Este script revierte TODA configuración de GPU passthrough."
warn "El host quedará sin ninguna configuración especial de GPU."
echo ""
read -p "  ¿Continuar? (s/N): " confirm
[[ "$confirm" =~ ^[sS]$ ]] || { echo "Cancelado."; exit 0; }

# ─────────────────────────────────────────────────────────────
section "PASO 1 — Limpiar vfio.conf"
# ─────────────────────────────────────────────────────────────

VFIO_CONF="/etc/modprobe.d/vfio.conf"
backup "$VFIO_CONF"
cat > "$VFIO_CONF" << 'EOF'
# vfio-pci deshabilitado por rollback
EOF
ok "vfio.conf vaciado"

# ─────────────────────────────────────────────────────────────
section "PASO 2 — Limpiar amdgpu.conf"
# ─────────────────────────────────────────────────────────────

if [ -f /etc/modprobe.d/amdgpu.conf ]; then
    backup /etc/modprobe.d/amdgpu.conf
    cat > /etc/modprobe.d/amdgpu.conf << 'EOF'
# amdgpu restaurado por rollback (sin opciones especiales)
EOF
    ok "amdgpu.conf restaurado a estado neutro"
else
    ok "amdgpu.conf no existía, nada que hacer"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 3 — Remover módulos vfio de /etc/modules"
# ─────────────────────────────────────────────────────────────

backup /etc/modules
sed -i '/^vfio/d' /etc/modules
ok "Módulos vfio removidos de /etc/modules"

info "Contenido de /etc/modules:"
grep -v "^#" /etc/modules | grep -v "^$" | sed 's/^/    /' || echo "    (vacío)"

# ─────────────────────────────────────────────────────────────
section "PASO 4 — Restaurar blacklist.conf"
# ─────────────────────────────────────────────────────────────

BLACKLIST_CONF="/etc/modprobe.d/blacklist.conf"
backup "$BLACKLIST_CONF"

# Quitar blacklists de amdgpu y radeon (dejar que el kernel decida)
sed -i '/^blacklist amdgpu/d' "$BLACKLIST_CONF"
sed -i '/^blacklist radeon/d' "$BLACKLIST_CONF"
ok "Removido blacklist de amdgpu y radeon"

# Quitar softdep entries si quedaron
sed -i '/^softdep amdgpu/d' "$BLACKLIST_CONF"
sed -i '/^softdep radeon/d' "$BLACKLIST_CONF"
ok "Removidos softdep entries"

info "blacklist.conf actual:"
grep -v "^#" "$BLACKLIST_CONF" | grep -v "^$" | sed 's/^/    /' || echo "    (vacío)"

# ─────────────────────────────────────────────────────────────
section "PASO 5 — Revertir kernel cmdline"
# ─────────────────────────────────────────────────────────────

# GRUB
if [ -f /etc/default/grub ]; then
    backup /etc/default/grub
    sed -i 's/ amd_iommu=on//g; s/ iommu=pt//g' /etc/default/grub
    update-grub 2>&1 | tail -2 | sed 's/^/    /'
    ok "GRUB cmdline revertido"
    info "Línea actual: $(grep '^GRUB_CMDLINE_LINUX_DEFAULT' /etc/default/grub)"
fi

# systemd-boot
if [ -f /etc/kernel/cmdline ]; then
    backup /etc/kernel/cmdline
    sed -i 's/ amd_iommu=on//g; s/ iommu=pt//g' /etc/kernel/cmdline
    proxmox-boot-tool refresh 2>&1 | tail -2 | sed 's/^/    /'
    ok "systemd-boot cmdline revertido"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 6 — Limpiar LXC configs (device mounts GPU)"
# ─────────────────────────────────────────────────────────────

LXC_CHANGED=()
for conf in /etc/pve/lxc/*.conf; do
    [ -f "$conf" ] || continue
    if grep -q "dev/dri\|dev/kfd\|vfio\|cgroup2.devices.*226\|cgroup2.devices.*238" "$conf" 2>/dev/null; then
        LXC_ID=$(basename "$conf" .conf)
        LXC_NAME=$(grep "^hostname:" "$conf" | awk '{print $2}')
        backup "$conf"

        # Remover líneas relacionadas a GPU passthrough
        sed -i '/lxc\.mount\.entry:.*dev\/dri/d'   "$conf"
        sed -i '/lxc\.mount\.entry:.*dev\/kfd/d'   "$conf"
        sed -i '/lxc\.cgroup2\.devices\.allow.*226/d' "$conf"
        sed -i '/lxc\.cgroup2\.devices\.allow.*238/d' "$conf"

        ok "LXC $LXC_ID ($LXC_NAME) — device mounts GPU removidos"
        LXC_CHANGED+=("$LXC_ID")
    fi
done

if [ ${#LXC_CHANGED[@]} -eq 0 ]; then
    ok "Ningún LXC tenía configuración de GPU"
fi

# ─────────────────────────────────────────────────────────────
section "PASO 7 — Rebuild initramfs"
# ─────────────────────────────────────────────────────────────

info "Ejecutando update-initramfs..."
update-initramfs -u -k all 2>&1 | tail -4 | sed 's/^/    /'
ok "initramfs reconstruido"

# ─────────────────────────────────────────────────────────────
section "ESTADO FINAL"
# ─────────────────────────────────────────────────────────────

echo ""
echo -e "  ${GREEN}${BOLD}✔ Rollback completo. Sistema en estado neutro.${NC}"
echo ""
echo -e "  ${BOLD}Qué se revirtió:${NC}"
echo -e "  ✓ vfio.conf vaciado"
echo -e "  ✓ Módulos vfio removidos de /etc/modules"
echo -e "  ✓ Blacklist de amdgpu/radeon removido"
echo -e "  ✓ amd_iommu / iommu=pt removidos del cmdline"
if [ ${#LXC_CHANGED[@]} -gt 0 ]; then
    echo -e "  ✓ LXCs limpiados: ${LXC_CHANGED[*]}"
fi
echo ""
echo -e "  ${BOLD}Todos los archivos modificados tienen backup:${NC}"
echo -e "  ${CYAN}ls /etc/modprobe.d/*.bak.rollback.*${NC}"
echo -e "  ${CYAN}ls /etc/default/grub.bak.rollback.*${NC}"
echo ""
echo -e "  ${YELLOW}${BOLD}➜ Reiniciá para aplicar:${NC}"
echo -e "     ${CYAN}reboot${NC}"
echo ""
echo -e "  ${BOLD}Para reconfigurar después del reboot:${NC}"
echo -e "  • LXC (Ollama):     ${CYAN}bash gpu_lxc_setup.sh${NC}"
echo -e "  • VM (passthrough): ${CYAN}bash gpu_vm_setup.sh${NC}"
echo -e "  • Diagnóstico:      ${CYAN}bash gpu_detect.sh${NC}"
echo ""
