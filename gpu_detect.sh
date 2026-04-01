#!/bin/bash
# ============================================================
#  gpu_detect.sh — Diagnóstico GPU para Proxmox
#  Beelink SER5 / AMD Ryzen 5800H
#  Uso: bash gpu_detect.sh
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

if [ "$EUID" -ne 0 ]; then fail "Corré como root"; exit 1; fi

clear
echo -e "${BOLD}"
echo "  ██████╗ ██████╗ ██╗   ██╗    ██████╗ ███████╗████████╗███████╗ ██████╗████████╗"
echo "  ██╔════╝ ██╔══██╗██║   ██║    ██╔══██╗██╔════╝╚══██╔══╝██╔════╝██╔════╝╚══██╔══╝"
echo "  ██║  ███╗██████╔╝██║   ██║    ██║  ██║█████╗     ██║   █████╗  ██║        ██║   "
echo "  ██║   ██║██╔═══╝ ██║   ██║    ██║  ██║██╔══╝     ██║   ██╔══╝  ██║        ██║   "
echo "  ╚██████╔╝██║     ╚██████╔╝    ██████╔╝███████╗   ██║   ███████╗╚██████╗   ██║   "
echo "   ╚═════╝ ╚═╝      ╚═════╝     ╚═════╝ ╚══════╝   ╚═╝   ╚══════╝ ╚═════╝   ╚═╝  "
echo -e "${NC}"
echo -e "  ${CYAN}Proxmox GPU Passthrough Diagnostic Tool${NC}"
echo -e "  $(date)\n"

# ── 1. SISTEMA ───────────────────────────────────────────────
section "1. SISTEMA"
info "Hostname:     $(hostname)"
info "Proxmox:      $(pveversion 2>/dev/null | head -1)"
info "Kernel:       $(uname -r)"
info "Uptime:       $(uptime -p)"
echo ""
info "CPU:"
lscpu | grep -E "Model name|Core|Thread|Virtualization" | sed 's/^/             /'
echo ""
info "RAM:          $(free -h | awk '/^Mem/{print $2}') total, $(free -h | awk '/^Mem/{print $7}') disponible"

# ── 2. ESTADO ACTUAL DE LA GPU ───────────────────────────────
section "2. ESTADO ACTUAL DE LA GPU"

GPU_LINE=$(lspci -nn | grep -iE "VGA|Display|Radeon" | head -1)
GPU_BUS=$(echo "$GPU_LINE" | awk '{print $1}')
GPU_IDS=$(echo "$GPU_LINE" | grep -oP '\[\K[0-9a-f]{4}:[0-9a-f]{4}')

info "Dispositivo GPU:"
echo "    $GPU_LINE"
echo ""

CURRENT_DRIVER=$(lspci -k -s "$GPU_BUS" 2>/dev/null | grep "Kernel driver in use" | awk '{print $NF}')

if [ -z "$CURRENT_DRIVER" ]; then
    warn "GPU sin driver cargado"
    echo -e "\n  ${YELLOW}→ Estado: NEUTRAL (listo para configurar LXC o VM)${NC}"
elif [ "$CURRENT_DRIVER" = "vfio-pci" ]; then
    ok "Driver actual: ${BOLD}vfio-pci${NC}"
    echo -e "\n  ${GREEN}→ Estado: CONFIGURADO PARA VM${NC}"
elif [ "$CURRENT_DRIVER" = "amdgpu" ]; then
    ok "Driver actual: ${BOLD}amdgpu${NC}"
    echo -e "\n  ${GREEN}→ Estado: CONFIGURADO PARA LXC${NC}"
else
    info "Driver actual: $CURRENT_DRIVER"
fi

echo ""
info "Dispositivos relacionados:"
lspci -nn | grep "04:00\." | sed 's/^/    /'

# ── 3. IOMMU ─────────────────────────────────────────────────
section "3. IOMMU / AMD-Vi"

if dmesg | grep -q "AMD-Vi\|IOMMU"; then
    ok "AMD-Vi detectado en el kernel"
else
    fail "AMD-Vi NO detectado — habilitalo en BIOS (AMD-Vi / SVM)"
fi

if grep -q "svm" /proc/cpuinfo; then
    ok "SVM (AMD-V) habilitado en CPU"
else
    fail "SVM no encontrado en CPU flags"
fi

if [ -d "/sys/kernel/iommu_groups" ] && [ "$(ls /sys/kernel/iommu_groups | wc -l)" -gt 0 ]; then
    GROUP_COUNT=$(ls /sys/kernel/iommu_groups | wc -l)
    ok "IOMMU groups activos: $GROUP_COUNT grupos"
else
    fail "IOMMU groups no encontrados"
fi

CMDLINE=$(cat /proc/cmdline)
if echo "$CMDLINE" | grep -q "amd_iommu=on"; then
    ok "amd_iommu=on presente en kernel cmdline"
else
    warn "amd_iommu=on NO está en kernel cmdline"
fi

if echo "$CMDLINE" | grep -q "iommu=pt"; then
    ok "iommu=pt presente en kernel cmdline"
else
    warn "iommu=pt NO está en kernel cmdline"
fi

echo ""
info "GPU IOMMU group isolation:"
if [ -n "$GPU_BUS" ]; then
    GPU_GROUP=$(find /sys/kernel/iommu_groups/*/devices/ -name "$GPU_BUS" 2>/dev/null | grep -oP 'iommu_groups/\K[0-9]+')
    if [ -n "$GPU_GROUP" ]; then
        DEV_COUNT=$(ls /sys/kernel/iommu_groups/$GPU_GROUP/devices/ | wc -l)
        info "GPU está en IOMMU Group $GPU_GROUP ($DEV_COUNT dispositivo/s)"
        ls /sys/kernel/iommu_groups/$GPU_GROUP/devices/ | while read d; do
            echo -n "    "; lspci -nns "$d" 2>/dev/null
        done
        if [ "$DEV_COUNT" -eq 1 ]; then
            ok "Grupo perfectamente aislado ✓"
        else
            warn "GPU comparte grupo con otros dispositivos"
        fi
    fi
fi

# ── 4. MÓDULOS ───────────────────────────────────────────────
section "4. MÓDULOS DEL KERNEL"

for mod in vfio vfio_iommu_type1 vfio_pci amdgpu kvm kvm_amd; do
    if lsmod | grep -q "^$mod"; then
        ok "$mod → ${GREEN}cargado${NC}"
    else
        warn "$mod → no cargado"
    fi
done

# ── 5. CONFIGURACIÓN ACTUAL ──────────────────────────────────
section "5. ARCHIVOS DE CONFIGURACIÓN"

info "Kernel cmdline:"
echo "    $(cat /proc/cmdline)"
echo ""

info "/etc/modprobe.d/vfio.conf:"
cat /etc/modprobe.d/vfio.conf 2>/dev/null | grep -v "^#" | grep -v "^$" | sed 's/^/    /' || echo "    (vacío o no existe)"
echo ""

info "/etc/modprobe.d/blacklist.conf (entradas GPU):"
grep -iE "amdgpu|radeon|nouveau|nvidia" /etc/modprobe.d/blacklist.conf 2>/dev/null | sed 's/^/    /' || echo "    (sin entradas GPU)"
echo ""

info "/etc/modules:"
grep -v "^#" /etc/modules 2>/dev/null | grep -v "^$" | sed 's/^/    /' || echo "    (vacío)"

# ── 6. DEVICES /dev ──────────────────────────────────────────
section "6. DISPOSITIVOS /dev"

if [ -d /dev/dri ]; then
    ok "/dev/dri existe:"
    ls -la /dev/dri/ | sed 's/^/    /'
else
    warn "/dev/dri no existe — amdgpu no está cargado"
fi

echo ""
if [ -c /dev/kfd ]; then
    ok "/dev/kfd existe (ROCm disponible)"
    ls -la /dev/kfd | sed 's/^/    /'
else
    warn "/dev/kfd no existe — ROCm no disponible (solo necesario para LXC+Ollama)"
fi

# ── 7. VMs y LXCs ────────────────────────────────────────────
section "7. VMs Y CONTENEDORES LXC"

info "Virtual Machines:"
qm list 2>/dev/null | sed 's/^/    /' || echo "    Ninguna"
echo ""
info "Contenedores LXC:"
pct list 2>/dev/null | sed 's/^/    /' || echo "    Ninguno"

# ── RESUMEN FINAL ────────────────────────────────────────────
section "RESUMEN Y RECOMENDACIÓN"

echo ""
BIOS_OK=false
IOMMU_OK=false
GPU_READY=false

dmesg | grep -q "AMD-Vi" && grep -q "svm" /proc/cpuinfo && BIOS_OK=true
[ -d "/sys/kernel/iommu_groups" ] && [ "$(ls /sys/kernel/iommu_groups | wc -l)" -gt 0 ] && IOMMU_OK=true
[ -n "$CURRENT_DRIVER" ] && GPU_READY=true

if $BIOS_OK; then ok "BIOS: AMD-V / AMD-Vi OK"; else fail "BIOS: Revisar AMD-Vi en BIOS"; fi
if $IOMMU_OK; then ok "IOMMU: Grupos activos"; else fail "IOMMU: No activo"; fi

echo ""
echo -e "  ${BOLD}¿Qué script usar?${NC}"
echo ""

if [ "$CURRENT_DRIVER" = "vfio-pci" ]; then
    echo -e "  ${GREEN}▶ GPU configurada para VM${NC} — podés crear una VM con PCI passthrough"
    echo -e "    Si querés cambiar a LXC: ${CYAN}bash gpu_lxc_setup.sh${NC}"
elif [ "$CURRENT_DRIVER" = "amdgpu" ]; then
    echo -e "  ${GREEN}▶ GPU configurada para LXC${NC} — /dev/dri y /dev/kfd disponibles"
    echo -e "    Si querés cambiar a VM: ${CYAN}bash gpu_vm_setup.sh${NC}"
else
    echo -e "  ${YELLOW}▶ GPU sin configurar. Elegí tu caso:${NC}"
    echo -e "    Para LXC (Ollama, transcoding): ${CYAN}bash gpu_lxc_setup.sh${NC}"
    echo -e "    Para VM  (Windows, gaming):     ${CYAN}bash gpu_vm_setup.sh${NC}"
fi

echo ""
echo -e "  Para deshacer cualquier cambio: ${CYAN}bash gpu_rollback.sh${NC}"
echo ""
echo -e "  ${BOLD}══════════════════════════════════════════${NC}\n"
