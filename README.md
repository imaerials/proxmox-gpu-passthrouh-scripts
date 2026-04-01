# 🖥️ Proxmox GPU Passthrough Toolkit
### Beelink SER5 · AMD Ryzen 5800H · Proxmox 9.x

Scripts para configurar el iGPU AMD Cezanne (Radeon Vega) en Proxmox,
ya sea para compartirlo con contenedores LXC (Ollama, Jellyfin, transcoding)
o hacer passthrough completo a una VM (Windows, gaming).

---

## 📁 Scripts incluidos

| Script | Propósito |
|---|---|
| `gpu_detect.sh` | Diagnóstico completo del estado actual |
| `gpu_lxc_setup.sh` | Configurar GPU para LXC (amdgpu) |
| `gpu_vm_setup.sh` | Configurar GPU para VM (vfio-pci) |
| `gpu_rollback.sh` | Revertir todo a estado neutro |

---

## 🗺️ Flujo recomendado

```
                   ┌──────────────────┐
                   │  gpu_detect.sh   │  ← Siempre empezar acá
                   └────────┬─────────┘
                            │
           ┌────────────────┴────────────────┐
           │                                 │
  gpu_lxc_setup.sh                  gpu_vm_setup.sh
  Ollama / ROCm / Jellyfin          Windows / Gaming
  driver: amdgpu                    driver: vfio-pci
           │                                 │
           └────────────────┬────────────────┘
                            │
                   gpu_rollback.sh
                   Vuelve a cero
```

> ⚠️ **LXC y VM son mutuamente excluyentes** con una sola GPU.
> No se puede usar `amdgpu` (LXC) y `vfio-pci` (VM) al mismo tiempo.

---

## 📋 Uso de cada script

### `gpu_detect.sh` — Diagnóstico

Corre esto primero, siempre. Te muestra el estado actual y qué script usar.

```bash
bash gpu_detect.sh
```

**Qué verifica:**
- Estado del driver actual (`amdgpu` / `vfio-pci` / ninguno)
- IOMMU activo y grupos de aislamiento
- Módulos cargados en el kernel
- Existencia de `/dev/dri` y `/dev/kfd`
- VMs y LXCs en ejecución
- Recomendación final según el estado detectado

---

### `gpu_lxc_setup.sh` — GPU para LXC

Configura `amdgpu` en el host y expone la GPU a uno o más contenedores LXC.
Ideal para **Ollama**, **Jellyfin**, **Plex**, o cualquier app que use ROCm/OpenCL.

```bash
# Pasando el ID del LXC directamente
bash gpu_lxc_setup.sh 103

# Sin argumento — muestra la lista y pregunta
bash gpu_lxc_setup.sh
```

**Qué hace:**
1. Revierte vfio-pci si estaba configurado
2. Remueve blacklist de `amdgpu` y `radeon`
3. Agrega device mounts al LXC elegido:
   - `/dev/dri/card0` — nodo de display
   - `/dev/dri/renderD128` — nodo de render/compute
   - `/dev/kfd` — ROCm kernel driver (necesario para Ollama/HIP)
4. Configura permisos cgroup2
5. Reconstruye initramfs

**Asignar a múltiples LXC:**
```bash
bash gpu_lxc_setup.sh 101   # primer contenedor
bash gpu_lxc_setup.sh 103   # segundo contenedor
reboot                       # un solo reboot al final
```

**Verificar después del reboot:**
```bash
lspci -nnk | grep -A3 "04:00.0"
# → Kernel driver in use: amdgpu

ls /dev/dri/    # → card0  renderD128
ls /dev/kfd     # → existe

# Verificar dentro del LXC
pct exec 103 -- ls -la /dev/dri/
pct exec 103 -- ls -la /dev/kfd
```

**Verificar que Ollama usa la GPU:**
```bash
pct exec 103 -- journalctl -u ollama --no-pager | grep -i "gpu\|rocm\|amd"
```

---

### `gpu_vm_setup.sh` — GPU para VM (passthrough completo)

Configura `vfio-pci` para pasar la GPU íntegramente a una VM KVM/QEMU.
Ideal para **Windows**, gaming, o cualquier uso que necesite acceso exclusivo.

```bash
bash gpu_vm_setup.sh
```

**Qué hace:**
1. Agrega `amd_iommu=on iommu=pt` al cmdline del kernel (GRUB o systemd-boot)
2. Blacklistea `amdgpu` y `radeon` en el host
3. Agrega módulos `vfio`, `vfio_iommu_type1`, `vfio_pci` a `/etc/modules`
4. Configura `/etc/modprobe.d/vfio.conf` con los IDs de la GPU
5. Reconstruye initramfs
6. Muestra los comandos exactos para configurar la VM

**Verificar después del reboot:**
```bash
lspci -nnk | grep -A3 "04:00.0"
# → Kernel driver in use: vfio-pci  ✅
```

**Configurar la VM en Proxmox (web UI):**

| Parámetro | Valor |
|---|---|
| Machine | `q35` |
| BIOS | `OVMF (UEFI)` |
| CPU | `host` |
| PCI Device 0 | `04:00.0` · ✅ All Functions · ✅ ROM-Bar · ✅ PCI-Express |
| PCI Device 1 | `04:00.1` (GPU Audio) |

**O por comando (reemplazá `VMID`):**
```bash
qm set VMID --machine q35
qm set VMID --bios ovmf
qm set VMID --cpu host
qm set VMID --hostpci0 04:00.0,allfunc=1,pcie=1,rombar=1
qm set VMID --hostpci1 04:00.1,pcie=1
```

---

### `gpu_rollback.sh` — Rollback universal

Revierte **toda** configuración de GPU passthrough y deja el sistema en estado neutro.
Funciona sin importar si estabas en modo LXC o VM.

```bash
bash gpu_rollback.sh
reboot
```

**Qué revierte:**
- Vacía `vfio.conf`
- Remueve módulos `vfio*` de `/etc/modules`
- Quita blacklist de `amdgpu` y `radeon`
- Elimina `amd_iommu=on` y `iommu=pt` del cmdline
- Limpia automáticamente los device mounts en **todos** los LXC que los tengan
- Reconstruye initramfs

> Todos los archivos modificados se guardan con backup `.bak.rollback.<timestamp>`
> antes de cualquier cambio.

---

## 💾 Sistema de backups

Todos los scripts hacen backup automático de cada archivo antes de modificarlo:

```
/etc/default/grub                    → /etc/default/grub.bak.20260401_120000
/etc/modules                         → /etc/modules.bak.20260401_120000
/etc/modprobe.d/vfio.conf            → /etc/modprobe.d/vfio.conf.bak.20260401_120000
/etc/modprobe.d/blacklist.conf       → /etc/modprobe.d/blacklist.conf.bak.20260401_120000
/etc/pve/lxc/103.conf                → /etc/pve/lxc/103.conf.bak.20260401_120000
```

**Restaurar manualmente un archivo:**
```bash
cp /etc/default/grub.bak.20260401_120000 /etc/default/grub
update-grub
update-initramfs -u -k all
reboot
```

---

## ⚙️ Archivos que modifican los scripts

| Archivo | LXC setup | VM setup | Rollback |
|---|:---:|:---:|:---:|
| `/etc/modprobe.d/vfio.conf` | limpia | configura IDs | limpia |
| `/etc/modprobe.d/blacklist.conf` | quita amdgpu | agrega amdgpu | quita amdgpu |
| `/etc/modprobe.d/amdgpu.conf` | crea | limpia | neutraliza |
| `/etc/modules` | quita vfio | agrega vfio | quita vfio |
| `/etc/default/grub` | quita iommu | agrega iommu | quita iommu |
| `/etc/kernel/cmdline` | quita iommu | agrega iommu | quita iommu |
| `/etc/pve/lxc/<ID>.conf` | agrega mounts | — | limpia mounts |

---

## 🖥️ Hardware de referencia

| Componente | Detalle |
|---|---|
| Equipo | Beelink SER5 |
| CPU | AMD Ryzen 7 5800H with Radeon Graphics |
| RAM | 32 GB |
| GPU | AMD Cezanne Radeon Vega `[1002:1638]` · bus `04:00.0` |
| GPU Audio | Renoir HDMI Audio `[1002:1637]` · bus `04:00.1` |
| IOMMU Group GPU | 12 (aislado) |
| IOMMU Group Audio | 13 (aislado) |
| OS | Proxmox VE 9.1.7 · kernel 6.17.13-2-pve |
| Almacenamiento | Micron 2550 NVMe (DRAM-less) |

---

## ❓ Preguntas frecuentes

**¿Pierdo acceso SSH o a la web UI de Proxmox al configurar el passthrough?**
No. El acceso es por red (`192.168.68.55:8006`), independiente de la GPU.
Lo único que se pierde es la salida HDMI física — que con `amdgpu` blacklisteado
ya no funcionaba de todos modos.

**¿Puedo asignar la GPU a varios LXC al mismo tiempo?**
Sí en modo LXC (`amdgpu`). La GPU se comparte entre contenedores.
No en modo VM — el passthrough es exclusivo.

**¿Funciona ROCm/Ollama con la iGPU AMD Cezanne?**
Sí, pero requiere instalar los paquetes ROCm dentro del LXC:
```bash
apt install rocm-hip-sdk rocm-opencl-sdk
```

**¿Se puede usar la GPU para transcoding en Jellyfin y para Ollama al mismo tiempo?**
Sí, si ambos están en LXC. Ambos acceden a `/dev/dri/renderD128` simultáneamente.

**¿Qué pasa si algo sale mal y el sistema no bootea?**
En el menú GRUB (tecla `ESC` al iniciar) podés seleccionar un kernel anterior.
Una vez adentro, corré `bash gpu_rollback.sh` y reiniciá.

---

## 📝 Notas adicionales

- Los scripts detectan automáticamente si usás **GRUB** o **systemd-boot** (Proxmox 8+)
- Los IDs de GPU (`1002:1638`, `1002:1637`) están hardcodeados para el 5800H pero
  `gpu_vm_setup.sh` los detecta dinámicamente con `lspci`
- El LXC no necesita ser privilegiado — los permisos se dan por `cgroup2.devices.allow`
- Si Ollama corre como `root` dentro del LXC, no hace falta agregar el usuario
  a grupos `render`/`video`
