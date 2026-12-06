# How it works

> [Version française](../HOW-IT-WORKS.md)

## Overview

```
 ESXi (hostd)                       NFS array (datastore)             Proxmox node
 ───────────                        ─────────────────────             ────────────
 lightweight inventory (HTTPS, .vmx) ────────────────────────────▶  proposal panel
 clean shutdown / quarantine (govc) ◀─────────────────────────────  qm create (MAC, CPU, RAM, UEFI…)
                                    .vmdk ── read-only NFS mount ─▶  qemu-img convert (parallel)
                                                                     offline guest preparation
                                                                     boot + monitoring (agent, IP)
```

`hostd`, the ESXi web service, only receives **small requests**: listing folders and reading `.vmx` files.
Disk **data** goes through NFS; failing that, through a single HTTPS stream.

## Inventory

- The ESXi datastore browser (`/folder?dcPath=…`) lists the folders. Each `.vmx` is read to get the name, OS,
  power state (whether a `.lck` file exists), disks, snapshots and NICs.
- `list` re-indexes everything, with deliberately low parallelism. `search` works on the cache and refreshes live
  when it finds 5 results or fewer. If a VM is missing from the cache, it runs a targeted search on the ESXi host.
- On datastores shared by several ESXi hosts, each host sees the others' VMs. `govc` tells which VM is
  **registered** on which host (the `.vmx` path is the only reliable marker).

## Disk copy

- `mount -t nfs -o ro,…` of the export matching the datastore (`NFSMAP`). If the value is a local path (a VMFS
  mount made by the operator), it is used as is and never unmounted by the script.
- If the `.vmdk` descriptor has a single flat extent (`-flat.vmdk`), the script reads the flat file directly as
  **raw** (about 1.7× faster than qemu's vmdk driver). Otherwise it goes through the descriptor.
- **File-based storage**: `qemu-img convert -p -W -m 16` (parallel writes) writes straight into
  `<storage>/images/<vmid>/` as qcow2 or raw. Empty areas are not written; the disk stays thin.
- **Other storage** (LVM, ZFS, Ceph): `qm disk import` from the NFS mount.
- The mount is removed at the end of the import, and also on interruption (trap).
- **Without NFS** (HTTPS fallback): the `.vmdk` descriptor is read through `hostd`, then the `-flat.vmdk` extent is
  downloaded over **a single connection** (`curl | dd conv=sparse`, optional rate limit), aborting if the stream
  stalls. The temporary raw file then follows the same conversion path and is deleted. The "old kernel → SATA"
  probe is not available in this mode (the source is not mounted): use the manual `[v]` choice in the panel.

## Linux preparation (offline, libguestfs)

Before the first boot, on the image:

1. **Kernel probe**: a kernel too old for virtio-scsi automatically switches the disk to SATA.
2. **initramfs**: adds the `virtio_scsi`/`virtio_blk`/`virtio_net` + `ahci` modules to every initramfs
   (dracut or initramfs-tools).
3. **UEFI**: creates the fallback path `\EFI\BOOT\BOOTX64.EFI`. The OVMF NVRAM is brand new, with no boot entry,
   and this path is always tried.
4. **qemu agent**: `.deb` packages downloaded by the host for the guest's exact release, when the guest has no
   Internet access.
5. **First-boot script**: remaps the NICs (names change, `ens192` becomes `ens18`), installs or enables the agent,
   purges open-vm-tools, runs `fstrim` and enables `fstrim.timer`.

## Windows preparation (offline)

1. **NTFS cleanup**: removes `hiberfil.sys` and the "dirty" flag. Without this, the volume is mounted read-only and
   nothing can be injected.
2. **`virt-v2v-in-place --block-driver virtio-scsi`** with the virtio-win ISO: installs `vioscsi` as **boot-start**,
   plus `netkvm` and the qemu agent. The VM boots straight into virtio-scsi.
3. **First-boot script** (64-bit PowerShell, started at boot without any logon):
   - re-applies the old NIC's **static IP** to the new one (single NIC; for several NICs, see `winnet`);
   - purges ghost NICs;
   - **removes VMware Tools** cleanly: the MSI uninstaller fails outside VMware, so removal is done by hand;
   - brings offline disks back online and runs **ReTrim**;
   - writes a log to `C:\temp\esxi-import-win.log`.

## Boot, validation, quarantine

- The VM is added to HA (`state started`), or simply started. A live dashboard shows the state, the agent and the
  IP reported by the guest.
- **Validation** (automatic in `migrate` mode if the agent and IP come up): the VM is added to the registry and the
  VMware source is:
  - **disconnected** from the network, including "connect at power on";
  - **renamed** `[Proxmox]<name>`.

  Source disks are **never touched**. To roll back: reconnect the NIC, rename, power on.
