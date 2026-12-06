# Pitfalls met along the way (field notes, ~200 VMs)

> [Version française](../PITFALLS.md)

These lessons apply even without the script, to any VMware → Proxmox migration.

---

## VMware / ESXi side

### `hostd` saturates and ESXi administration locks up
The ESXi web service (`hostd`) serves the API, the web UI **and** disk downloads. An early version of the script
downloaded disks over HTTPS on **several parallel connections** to get past the ~130 MB/s per-connection limit.
Throughput was there, but **`hostd` saturated**: HTTP 503, ESXi administration UI locked up, production VMs could
no longer be managed. Once down, `hostd` does not always come back on its own (`/etc/init.d/hostd restart` over SSH
on the ESXi host).
**Multi-stream was therefore removed**: disks go through NFS (a 1 TB VM in ~20 minutes), and `hostd` only gets
light requests. For datastores without NFS, a **single-connection** HTTPS fallback remains, rate-limitable with
`HTTPS_LIMIT_RATE`. Its behaviour is then close to Proxmox's native wizard. If the ESXi host still runs production,
limit that stream and migrate during off-peak hours. The inventory also keeps parallelism low (`PARALLEL_LIST=3`).

### Proxmox "ESXi" storages slow down the whole Proxmox UI
An `esxi`-type storage declared in Proxmox is polled on every `pvestatd` cycle. If the ESXi host is slow, the cycle
goes from 1-2 s to over 40 s: stale statuses and random "connection error" messages in the UI.
Diagnosis: `journalctl -u pvestatd | grep "status update time"`.
Fix: `pvesm set <id> --disable 1` outside import windows.

### Datastores shared by several ESXi hosts
Each ESXi host sees **every** VM on the datastore, including the other hosts' VMs. Migrating from the wrong host
means you cannot shut the source down, and you risk copying a disk **that is being written to**. The script checks
the VM's registration on the host with `govc` and refuses otherwise.

### Snapshots, orphan `.vmx` files
- An active snapshot (the `.vmx` points to a `-000001.vmdk` disk) produces an inconsistent copy:
  **consolidate first**. Only the `.vmx` counts: orphan delta descriptors left by backup software must not block.
- After a Storage vMotion, an orphan folder with the same name may remain. The inventory path settles it.

### Shutting the source down
Always a **clean guest shutdown** (ShutdownGuest), never a forced power-off. Without VMware Tools, ESXi cannot shut
the guest down cleanly: shut it down from inside. For a database or mail server, stop the application services first.

---

## Proxmox storage side

### qcow2 + `discard` + internal snapshot: possible corruption with some QEMU versions
A rare race in qcow2 (discard during a copy-on-write write) can corrupt a VM when three conditions are met: an
active internal snapshot, `discard=on`, and heavy writes (an OS upgrade, for example). It is fixed upstream in
**QEMU 11.0.2** (`pve-qemu-kvm` package ≥ 11.0.2-1). Check the version **actually running** for each VM: a VM
started before the upgrade still runs the old binary. On earlier versions, take a backup before maintenance rather
than a snapshot.

### O_DIRECT and cluster file systems
On some cluster file systems running on a shared LUN, `cache=none` uses O_DIRECT. Writes that allocate blocks in a sparse
image can then fail (EIO), and the guest remounts its disk read-only.
Case-by-case fix: `cache=writeback` (`WIN_DISK_CACHE`/`LINUX_DISK_CACHE` variables) or a preallocated raw image.
**Do not make it the general rule**: `cache=none` remains the right default.

### Raw format and live migration
A disk left as `.vmdk` on Proxmox works, but **blocks live migration**. Convert it with
`qm disk move <vmid> <disk> <storage> --format raw` (or `qcow2`), which works live.

### TRIM that does not give everything back
`fstrim` reports gigabytes freed, but the storage reclaims only part of it when the guest file system is heavily
fragmented (millions of small files): reclaim on the host side happens in aligned blocks.

---

## Linux guests

### Boot disk not found (dracut emergency shell)
The initramfs was built on VMware in "hostonly" mode: it only contains the `vmw_pvscsi` driver.
`virtio_scsi`, `virtio_blk` and `ahci` must be added **before** the first boot. The script does this offline.

### RHEL 8 and derivatives: virtio modules built into the kernel
`virtio_pci`, `virtio` and `virtio_ring` are **built in**. Passing them to `dracut --add-drivers` makes dracut
fail. Only list `virtio_blk virtio_scsi virtio_net`.

### UEFI: the VM does not boot, empty NVRAM
The new VM's OVMF NVRAM has no boot entry. You need to create the **removable path** `\EFI\BOOT\BOOTX64.EFI`
(a copy of `shimx64.efi`, with `grubx64.efi` next to it).
⚠️ **Never run `efibootmgr` in a chroot on the host**: it writes to the **Proxmox host's** NVRAM.

### The network does not come up: interface names change
`ens192` (vmxnet3) becomes `ens18` (virtio). Depending on the guest, the configuration refers to the MAC (nothing to
do), the name (pin the name with a `.link` file), or `eth0` (usually fine). Universal offline fix:
`/etc/systemd/network/10-ens192.link` containing `[Match] MACAddress=<mac>` and `[Link] Name=ens192`.
For an appliance, **test the first boot** before touching anything.

### Linux with several NICs
The script remaps NICs **by order, not by MAC**. After the first boot, check that each IP is on the right NIC and
VLAN (`ip -br link`, log `/var/log/esxi-import-firstboot.log`).

### LVM spread across several disks
libguestfs tools must be given **all** the disks (`-a d0 -a d1 …`), otherwise the root file system cannot be mounted.

### Old Ubuntu: the agent does not start
On some releases (18.04), the qemu-guest-agent SysV service does not start, even when enabled.
Fix: a native systemd unit (`ExecStart=/usr/sbin/qemu-ga`, `Restart=always`).

### NFS mounts inside the guest
Add `nofail,_netdev` to network mounts in `/etc/fstab`, otherwise boot can hang if the network or the export is not
reachable yet.

### IPv6 disabled and services listening on `::1`
If the guest disables IPv6 globally, `::1` disappears from `lo` and services that bind to it no longer start (seen
on a mail server: amavis, then the MTA). Keep `net.ipv6.conf.lo.disable_ipv6=0`.

---

## Windows guests

### VirtIO drivers: inject them offline, not at first boot
Installing drivers at first boot (a service in session 0) fails in two ways:
- Windows asks to **confirm the driver publisher**. The prompt cannot be shown in session 0, and the installation
  waits forever (unless the certificate is imported into `TrustedPublisher` first);
- even once in the driver store, the drivers **do not bind** to the devices.

**Reliable fix**: `virt-v2v-in-place --block-driver virtio-scsi` with `VIRTIO_WIN=<iso>`. It installs `vioscsi`
as boot-start, and the VM boots straight into virtio-scsi.

### Do not delete `C:\Program Files\Guestfs`
virt-v2v installs `blnsvr.exe` there, and the BalloonService service points to it. Its first-boot scripts run
**across several reboots**, in a precise order: cleaning up too early breaks the agent installation. The script
defers the cleanup with a scheduled task.

### VMware Tools does not uninstall after migration
The MSI contains an action that requires a VMware hypervisor. Outside VMware it returns **1603** and removes
nothing. A manual removal is needed: services, drivers, MSI entries in 5 registry locations, Uninstall key, Run
keys. Watch out: a 32-bit PowerShell does not see the 64-bit inventory key (WOW64 redirection); force 64-bit.

### Read-only NTFS
If the image was shut down hibernated or with Fast Startup (`hiberfil.sys`, "dirty" flag), ntfs-3g mounts it
read-only and the injection fails. It has to be cleaned up first.

### Windows Server 2012 R2 without SHA-2 updates
Recent virtio-win drivers are SHA-2 signed. Without updates KB4474419/KB4490628, boot fails with `0xc0000428`
(signature cannot be verified), and `nointegritychecks` is not enough for a boot driver.
**Migrate 100% native**: disk on `sata0` (Microsoft's AHCI driver) + `e1000` NIC. Avoid `megasas`, which gives
`BAD_SYSTEM_CONFIG_INFO` even though the logo shows. The qemu agent will not work until the SHA-2 updates are
applied, because it needs `vioser`.
Do not keep forcing power-offs during a failing Windows boot: diagnose offline.

### Antivirus and the first-boot script
An antivirus can block a PowerShell script started at boot. The script drops it in `C:\temp`, which is often
excluded. Since the qemu agent is already injected, the IP can be set from the host anyway (`winnet`).

### Several NICs
The IP is re-applied automatically when there is a single NIC. With several NICs, match each IP to the right NIC
**by MAC** (`winnet` subcommand): NIC order is not enough.

---

## Appliances and licences

### Vendor appliances: do not touch the guest
Locked-down OS, networking managed by the vendor's framework: use `GUEST_PREP=0` (copy + virtio hardware + original
MAC, **no change to the guest**). The source is quarantined only after manual validation.

### MAC-locked licences
Some software (FlexLM-style licences, appliances) derives its host ID from the MAC address.
**Always keep the original MAC**: the script does. If a VM was recreated with a different MAC, set the old one
back, then reboot. Without a reboot, the virtio NIC keeps the previous value.

### Multi-VLAN trunk (VGT, VLAN 4095 on VMware)
A port group on VLAN 4095, where the guest tags its own frames, cannot become an SDN VNet.
Use a NIC on the bridge with `tag=<native>,trunks=<a-b>`. ⚠️ Editing that NIC from the Proxmox web UI **drops
`trunks`**: manage it from the command line and write it down in the VM notes.

### Latent problems revealed by the reboot
A migration is a reboot. It reveals problems that were already there but invisible: expired Kubernetes
certificates, a corrupted file system, a `pam_tally2` lockout of the root account, a stale Unix socket of a
service. Before blaming the migration, look at what predates it.

### Appliance internal firewalls
Many appliances filter their admin interface by source address. Ping works but 443 does not, from the Proxmox
node. Check access from a workstation on the right network.

---

## Method

- **Test on a throwaway VM**, then on one VM of each family (Linux BIOS, Linux UEFI, Windows) before going at scale.
- **Keep the source untouched** until validation: it is the most reliable rollback.
- **Diagnose offline**: `virt-cat`, `guestfish --ro`, console screenshots (`screendump` through `qm monitor`)
  rather than repeated reboots.
- One migration at a time per node. Watch corosync if NFS shares a link with it.
