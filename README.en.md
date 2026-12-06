# pve-esxi-import: migrate VMware ESXi VMs to Proxmox VE

> [Version française](README.md)

A bash script that migrates a **VMware ESXi → Proxmox VE** VM in a single command. It reads the disks
**directly from the NFS datastore, read-only** (or, failing that, downloads them over HTTPS through ESXi), creates
the matching Proxmox VM, **prepares the guest offline** (VirtIO drivers, qemu agent, initramfs, network), boots it,
watches it come back online, then **quarantines the source VM** on the VMware side (NIC disconnected and renamed,
both reversible).

It was used for a real migration of **about 200 VMs** (Debian, Ubuntu, RHEL/CentOS/Oracle Linux, SUSE,
Windows Server 2016 to 2022, vendor appliances), from the ESXi hosts of a vCenter farm to a Proxmox VE 9 cluster.

> **⚠️ Shared as-is, not maintained**
> This code is **given away, not maintained**. It grew out of one specific migration, was **written with AI
> assistance** ("vibe coding"), then proven in production. It is published as a **starting point to adapt**:
> **read it, understand it and test it on a throwaway VM** before any real use.
> No support, no roadmap. Issues and pull requests are disabled: to fix or adapt it, fork it.
>
> **The script's messages and code comments are in French.** This English documentation covers everything you
> need to configure and run it. **Answer prompts with `o` (oui = yes), not `y`**: `[o/N]` means yes/No.

## Why this script?

Migrating a VM from VMware to Proxmox is not just copying a disk. You also have to install the VirtIO drivers
(often through a SATA-then-virtio switch with several reboots), rebuild the initramfs, reconfigure networking
(NIC names change), remove VMware Tools and install a guest agent. These steps are tedious and error-prone.
Multiplied by dozens or hundreds of VMs, they add up to days of work.

**Here, everything is automated and done offline, before the first boot.** Windows drivers are injected into the
image, the VM boots straight into virtio-scsi, network and IP settings are restored, VMware Tools is removed.
**The migrated VM boots ready to use**, with no console work. For a mass migration, the time saved is considerable.

## Why not just use Proxmox's built-in import wizard?

The native wizard (Datacenter > Storage > ESXi) is fine for a handful of VMs. This script adds:

| | Native wizard | esxi-import.sh |
|---|---|---|
| Disk reading | through the ESXi HTTPS API (`hostd`) | **direct read-only NFS**, no load on `hostd`; single-stream HTTPS fallback |
| Observed throughput | limited by `hostd` (one HTTPS connection) | NFS: **a 1 TB VM in ~20 min** measured (~850 MB/s, capped by the source array's 10 Gb/s link) |
| Windows VirtIO drivers | to install afterwards | **injected offline** (virt-v2v): direct virtio-scsi boot |
| VMware Tools | left installed | cleanly removed (Windows) / purged (Linux) |
| Windows static IP | lost (new NIC) | **re-applied** at first boot |
| qemu agent | to install | installed (Debian/Ubuntu: even without Internet in the guest, the host downloads it) |
| VMware source | untouched, can be powered on by mistake | clean shutdown, NIC disconnected, renamed `[Proxmox]…` |
| Tracking | — | inventory, "to migrate / migrated" status, anti-double-migration lock |

## What it does, step by step

1. **Inventory** of the ESXi host (`list`, `search`): OS, power state, size, datastore, importable or not.
2. **Safety checks**: refuses VMs with active snapshots, RDM disks, VMs registered on another host.
   Offers a **clean guest shutdown** if the VM is running (never a forced power-off).
3. Interactive **proposal panel**: name, vCPU, RAM, storage (picked automatically, least loaded first),
   disk bus, NICs with their **original MAC** and the bridge derived from the VMware port group.
4. **Copy**: read-only NFS mount, then parallel `qemu-img convert` to Proxmox storage.
   Without NFS: HTTPS download **over a single connection** through ESXi (rate-limitable), then conversion.
5. **Offline guest preparation** (libguestfs):
   - Linux: virtio modules in the initramfs, UEFI fallback boot path, network remapping, qemu agent,
     open-vm-tools purge, fstrim. Old kernels are detected and switched to SATA;
   - Windows: NTFS cleanup, VirtIO drivers injected by `virt-v2v-in-place` (boot-start vioscsi, netkvm, agent),
     first-boot script that re-applies the IP, removes VMware Tools, purges ghost NICs and runs ReTrim.
6. **Boot** (through HA when available) and **live monitoring**: state, agent, IP.
7. **Validation**, then **quarantine of the VMware source** and entry in the migrated-VMs registry.

## Original context, and what you will need to adapt

**This script was written for one specific environment**: VMware datastores **on NFS**, served by storage arrays
that the first Proxmox hypervisor could mount directly. That node, the **pivot node**, had a foot in both worlds:
it could see the VMware storage (read-only) and the Proxmox storage. It ran every migration.

**Depending on your datastores' storage, you will need to adapt how the pivot node reaches the source disks.**

| VMware datastores | What to do | Status |
|---|---|---|
| **NFS** (the original case) | Allow the pivot node on the export, set `NFSMAP["datastore"]="server:/export"`. The script mounts it read-only. | ✅ proven (~200 VMs) |
| **VMFS over iSCSI or Fibre Channel** | Mount the LUN yourself, read-only, on the pivot node, then set its **local path** (details below). | ⚠️ untested path |
| **ESXi local disk**, or none of the above | Nothing to do: automatic fallback to **single-stream HTTPS** through ESXi (slower, loads `hostd`). | ⚠️ not proven at scale |

For iSCSI or FC: present the LUN to the pivot node, **preferably read-only on the array side**, mount it read-only
with `vmfs6-fuse` (package `vmfs6-tools`), then set `NFSMAP["datastore"]="/mnt/vmfs-ds1"`. The script then reads
the disks without mounting or unmounting anything. Be very careful:
- **never** let Proxmox (LVM, multipath) claim the LUN: exclude it with `global_filter` in `lvm.conf`;
- never write to it. `vmfs6-fuse` is read-only, and reading a **powered-off** VM is safe;
- open-source VMFS tooling is less mature than NFS: validate on a throwaway VM first.

The relevant code is short and self-contained (the `nfs_mount` function and the `NFSMAP` table): that is where to
make changes if your access to the source storage is different.

## Requirements

- Proxmox VE 9 (proven; PVE 8 untested), run **as root on the pivot node**.
- Access to the source disks: see the table above. Over HTTPS, plan temporary space equal to the disk's actual
  data. Only "flat" disks (thick or thin VMFS) work; "sparse" formats require direct reading (NFS or local path).
- HTTPS access to each ESXi host (lightweight inventory through the datastore browser). The script talks **directly
  to the ESXi hosts**, never to vCenter: it was used on hosts belonging to a vCenter cluster, and migrates a whole
  farm that way, host by host. A standalone ESXi exposes the same interface.
- Packages: `libguestfs-tools`, `ntfs-3g`; `virt-v2v` and `rhsrvany` are installed when needed.
- [`govc`](https://github.com/vmware/govmomi/releases): **practically required**. Without it, three safety checks are inactive: checking that the VM is registered on this host, clean shutdown of the source, quarantine.
- For Windows: the [`virtio-win`](https://github.com/virtio-win/virtio-win-pkg-scripts) ISO on an ISO storage.
- **Security**: the script does not verify the ESXi hosts' TLS certificates (`curl -k`, `GOVC_INSECURE=1`) and passes
  the ESXi password as a `curl` argument (visible to root in `ps` while the call runs). Run it from a trusted node on a
  trusted management network.

## Quick start

```bash
apt install libguestfs-tools ntfs-3g   # + govc: https://github.com/vmware/govmomi/releases
git clone https://github.com/did43-devj/pve-esxi-import.git && cd pve-esxi-import
cp esxi-import.conf.example esxi-import.conf
nano esxi-import.conf                  # NFSMAP (recommended), NETMAP, bridges…
./esxi-import.sh preflight             # checks tools, configuration, ESXi and NFS access
./esxi-import.sh list                  # inventory
./esxi-import.sh import "MyVM"         # interactive migration (editable proposal)
```

Sample output (made-up names and addresses, colours removed; the script's messages are in French):

```text
$ ./esxi-import.sh list
NOM                                OS       ETAT    DISQUE    DATASTORE              IMPORTABLE     MIGRATION
----------------------------------------------------------------------------------------------------------------
srv-web01                          linux    ON      40GB      datastore-nfs-01       oui            —
srv-app02                          windows  OFF     120GB     datastore-nfs-01       oui            —
srv-db03                           linux    OFF     500GB     datastore-nfs-02       NON (snap!)    —
srv-old04                          linux    OFF     20GB      datastore-nfs-02       oui            MigrateOK

$ ./esxi-import.sh import "srv-web01"
 ┌─ IMPORT VM ──────────────────────────────────────────────
 │  Source VMware : srv-web01  (datastore-nfs-01)
 │  [n] Nom VM    : srv-web01
 │  [c] vCPU      : 2  (1 socket × 2 cœurs · x86-64-v2-AES)
 │  [r] RAM       : 4096 Mo
 │  [s] Stockage  : vmstore1  (équilibré · 42 VM · 3.1TB libre)
 │      OS / FW   : debian12_64Guest → linux · l26 · seabios · q35
 │      VMID      : 100    (scsihw virtio-scsi-single · scsi0 · discard+iothread+ssd · cache=none · agent+trim)
 │      Transport : NFS lecture seule  ← 192.0.2.50:/export/vmware
 │      Disque 0  : 40GB
 │      Réseau    : 1 carte(s) virtio
 │        net0 MAC 00:50:56:00:00:01  bridge=vnet-srv   [auto(map) ← 'PG-Serveurs']
 │  ● Boot disque : virtio-scsi
 │  Démarrage  : HA activé (démarre la VM + rebalance CRS)
 └──────────────────────────────────────────────────────────
  [o] importer  [h]HA on/off  [v]ancienne→SATA [n]nom [c]vCPU [r]RAM [s]stockage [a]annuler :
```

The easiest way to give the script ESXi access: add the host in Proxmox (*Datacenter > Storage > Add > ESXi*).
The script then picks up the address and password by itself. **Remember to disable that storage outside import
windows** (see [docs/en/PITFALLS.md](docs/en/PITFALLS.md)).

## Safety checks

The script is built for **mass** migration without breakage. It refuses or stops rather than guessing:

**VMware source side**
- **Running VM**: offers a **clean guest shutdown**, never a forced power-off. If the shutdown is not confirmed
  within the timeout (`SHUTDOWN_TIMEOUT`), it aborts and leaves the source untouched.
- **Active snapshot**: refused. Consolidate on the ESXi side first, otherwise the copy would be inconsistent.
  Orphan delta descriptors left by backup software do not block: only the `.vmx` counts.
- **RDM disks**, missing extents, disk on another datastore: refused.
- **VM registered on another ESXi host** (shared datastores): refused, since it could neither be shut down nor
  quarantined, and its disk might be in use. With `govc`, the script switches to the right host by itself.
- **Ambiguous names** (two VMs with the same name, orphan `.vmx` after Storage vMotion): resolved through the
  inventory, or refused.
- **Read-only everywhere**: `ro` NFS mount, read-only libguestfs probes. Source `.vmdk` files are **never**
  modified; our mounts are unmounted even on interruption.
- **`hostd` spared**: a single download connection, low inventory parallelism, spaced-out retries.

**Concurrency**
- **Anti-double-migration lock**: one migration at a time per node. **Run every import from the same node (the
  pivot node)**: the lock is local. A second run is blocked and shows who is migrating (user, IP, terminal, PID,
  action, start time). Forcing the unlock requires typing `FORCE`: it **kills the running migration**, with an
  explicit warning. A stale lock (dead process) is recovered automatically.
- The menu and the imports it launches share the same lock without blocking each other.

**Proxmox side**
- Free VMID requested from the cluster, no existing disk ever overwritten, storage chosen only if it can hold the disks.
- **Boot disk missing** after import: stop, rather than a VM that would boot from the network.
- **Old Linux kernel** without virtio-scsi: detected, and the disk is switched to SATA.
- **Windows driver injection failure**: automatic fallback to SATA so the VM still boots.
- Guest preparation **never** fails the import: at worst it is skipped with a warning.

**Validation and rollback**
- The source is **quarantined** only after validation: in automatic mode, only if the new VM's agent and IP come
  up. Otherwise the source is left untouched and the operator decides.
- The quarantine is **reversible**: reconnect the NIC, restore the original name, power the VM back on.
- The migrated-VMs registry prevents migrating the same VM twice (note: it lives in `/var/tmp`, see
  [CONFIG](docs/en/CONFIG.md#files-created-on-the-node)).

## Commands

| Command | Purpose |
|---|---|
| `./esxi-import.sh` | interactive menu: search, pick, import |
| `preflight` | checks dependencies, configuration and access, without changing anything |
| `list` | full ESXi inventory, cached |
| `search <pattern> [--importable --linux --windows --on --off --todo --done --ds=<name>]` | search the cache |
| `state <name>` | refresh the state of a single VM |
| `import "<name>"` | interactive migration |
| `migrate "<name>"` | automatic migration, proposed values accepted. **Shuts a running source down without asking.** If the return to production is not confirmed, validation is still asked of the operator. |
| `check <vmid>` | post-migration check: agent, IP, HA |
| `winprep <vmid>` | replay the Windows preparation on a stopped VM |
| `winnet <vmid>` | Windows with several NICs: guided IP ↔ NIC assignment, by MAC |
| `lock` / `unlock` | show or release the anti-double-migration lock |

Useful variables at launch: `GUEST_PREP=0` for a pure *lift-and-shift* without touching the guest (vendor
appliances), and `ESXI_HOST=… PW_FILE=…` to target another host.

## Documentation

- [docs/en/CONFIG.md](docs/en/CONFIG.md): every variable;
- [docs/en/HOW-IT-WORKS.md](docs/en/HOW-IT-WORKS.md): detailed internals;
- [docs/en/PITFALLS.md](docs/en/PITFALLS.md): **pitfalls met during 200 migrations**. Probably the most useful
  part, even if you never run the script;
- [CHANGELOG.md](CHANGELOG.md): version history (French).

## What has (and has not) been proven

- ✅ Validated in production: vCenter-managed ESXi hosts (addressed directly, host by host), NFS datastores, shared directory-type Proxmox
  storage, qcow2, Debian, Ubuntu, CentOS 7/8, Oracle Linux, SLES 12, Windows Server 2016 to 2022, BIOS and UEFI.
- ⏱ Measured order of magnitude over NFS: **1 TB in ~20 minutes**, capped by the source array's 10 Gb/s link (Proxmox array on
  25 Gb/s).
- ⚠️ Added for publication and **not proven in production**: non-file storage (LVM-thin, ZFS, Ceph, through
  `qm disk import`), script-driven `DISK_FORMAT=raw`, single node without HA. The single-stream HTTPS fallback
  reuses a mechanism used during the migration (then multi-stream), reduced to one connection.
- ❌ Out of scope: going through the vCenter API (not needed, the script queries the hosts), VMs with snapshots, RDM disks, Windows older than 2012 R2.
- Windows Server 2012 R2: migrated by hand with SATA + e1000, **not automated** (see the pitfalls, SHA-2 section).

## Author and licence

Author: **Didier Paulin**.

[EUPL-1.2](LICENSE), the European Union Public Licence, GPL-compatible. You may use, modify and redistribute
this code; modified versions you distribute stay under the EUPL or a compatible licence.
