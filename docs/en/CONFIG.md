# Configuration

> [Version française](../CONFIG.md)

The configuration lives in `esxi-import.conf`, a bash file that is "sourced". The script looks for it in this order:

1. `$ESXI_IMPORT_CONF` (environment variable);
2. `esxi-import.conf` next to the script;
3. `/etc/esxi-import.conf`.

**Precedence**: environment variable at launch > configuration file > script default.
Check the result with `./esxi-import.sh preflight`.

## ESXi host

| Variable | Default | Purpose |
|---|---|---|
| `ESXI_HOST` | first `esxi` storage in `/etc/pve/storage.cfg` | address of the source ESXi |
| `PW_FILE` | `/etc/pve/priv/storage/<id>.pw` | file containing **only** the password |
| `ESXI_USER` | `root` | ESXi account |
| `DCPATH` | `ha-datacenter` | datacenter as seen by the host; fixed value, including for a vCenter-managed ESXi |

**Several ESXi hosts**: add each one as an ESXi storage in Proxmox. With `govc`, `import "<VM>"` **finds the host**
that owns the VM and switches to it. To force a host:
`ESXI_HOST=192.0.2.11 PW_FILE=/etc/pve/priv/storage/esxi-b.pw ./esxi-import.sh import "<VM>"`.

**vCenter farm**: this is the original use case. The script never connects to vCenter; it talks directly to each
ESXi host in the cluster (one ESXi storage per host in Proxmox). A whole farm is migrated that way, host by host.

## Direct access to source disks (recommended)

The script runs on the **pivot node**: the Proxmox node that can reach both the VMware storage and the Proxmox
storage. `NFSMAP` tells, for each datastore, how that node reads the disks:

```bash
# NFS datastore (original case): the script mounts the export read-only, then unmounts it
NFSMAP["<datastore name in ESXi>"]="<NFS server>:/<export>"

# VMFS datastore (iSCSI/FC) that YOU have already mounted read-only on the pivot node (e.g. vmfs6-fuse):
# a local path starting with "/" → the script neither mounts nor unmounts anything
NFSMAP["<datastore name in ESXi>"]="/mnt/vmfs-ds1"
```

Example read-only VMFS mount (not tested by the author, validate it yourself):
`apt install vmfs6-tools && mkdir -p /mnt/vmfs-ds1 && vmfs6-fuse /dev/mapper/<lun> /mnt/vmfs-ds1`
(`vmfs-fuse` for VMFS 5). Exclude the LUN from LVM (`global_filter` in `/etc/lvm/lvm.conf`) so Proxmox never
touches it.

The script mounts the export **read-only** under `/mnt/.nfsimport-<datastore>`, reads the `.vmdk` files, then
unmounts. Nothing is ever written to the array. `NFS_MOUNTOPTS` lets you tune the options (default:
`ro,vers=3,nconnect=8,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2`).

To find a datastore's export: vSphere > Datastore > Configure > *Server / Folder*, or
`esxcli storage nfs list` on the ESXi host.

Measured order of magnitude: **a 1 TB VM in ~20 minutes** (~850 MB/s), with a source array on 10 Gb/s and a Proxmox
array on 25 Gb/s. The source's 10 Gb/s link was the limiting factor: throughput depends first on the slowest link
in the chain (source array, network, destination array).

## Single-stream HTTPS fallback (non-NFS datastores)

| Variable | Default | Purpose |
|---|---|---|
| `HTTPS_FALLBACK` | `1` | datastore not in `NFSMAP` (or NFS mount failure) → HTTPS download through ESXi; `0` = refuse |
| `HTTPS_LIMIT_RATE` | *(empty)* | stream rate limit, curl format: `50M` = 50 MB/s. Useful if the ESXi still runs production |
| `IMPORT_TMP` | auto | temporary file folder: target storage if file-based, otherwise `/var/tmp/esxi-import` |

**One connection** per disk, never more (see [PITFALLS](PITFALLS.md): multi-stream locked up ESXi administration).
The disk is first downloaded as a sparse raw file into the temporary folder, then converted to the target storage.
Plan space for the disk's **actual data**. "Sparse" or multi-extent disks: NFS required.

## Network

| Variable | Default | Purpose |
|---|---|---|
| `NETMAP["<port group>"]` | — | VMware port group → Proxmox bridge or SDN VNet |
| `LINUX_BRIDGE` / `WINDOWS_BRIDGE` | `vmbr0` | bridge when nothing matches |
| `NET_MTU` | `1500` | MTU of the created NICs |
| `WIN_NIC` | `virtio` | Windows NIC model (`e1000` as a fallback) |

For a port group missing from `NETMAP`, the script tries, in order:

1. a bridge **with the same name** (case-insensitive);
2. an **approximate** word or substring match, shown as "⚠ À VÉRIFIER" (to check);
3. otherwise the default bridge, shown as "À REVOIR" (to review).

The approximate match can be wrong on a generic word (`PROD-…` landing on `prod`).
**Fill in `NETMAP` before a mass import.**

**Original MAC addresses** are always kept (licences, DHCP reservations, appliances).

## Created VMs

| Variable | Default | Purpose |
|---|---|---|
| `CPU_MODEL` | `x86-64-v2-AES` | CPU type; `x86-64-v3`/`v4` if every node supports it |
| `TARGET_STORAGE` | `local-lvm` | **fallback**: storage is picked automatically (see below) |
| `DISK_FORMAT` | `qcow2` | `qcow2` or `raw`, for file-based storage (dir, NFS, CIFS) |
| `LINUX_DISK_CACHE` / `WIN_DISK_CACHE` | `none` | disk cache mode |
| `HA_DEFAULT` | `auto` | adds the VM to HA, which starts it (`auto` = yes if there is an HA cluster) |

**Storage choice**: among shared storages that accept disks (or all of them, on a single node), the script picks
the one with the best combined "fill level + number of VMs" score that can hold the disks.
The choice can be changed in the panel (`[s]`).

**Disk options** always set: `discard=on,ssd=1` (TRIM, space reclaim) and `iothread=1` (virtio-scsi).
Controller: `virtio-scsi-single`. Old Linux kernels without virtio-scsi are detected and switched to SATA.

## Guest preparation, quarantine, misc

| Variable | Default | Purpose |
|---|---|---|
| `GUEST_PREP` | `1` | `0` = no change at all to the guest (appliance *lift-and-shift*) |
| `VIRTIO_WIN_ISO` | auto-detected | virtio-win ISO, required to prepare Windows |
| `QUAR_PREFIX` | `[Proxmox]` | prefix given to the source VM after validation |
| `SHUTDOWN_TIMEOUT` | `300` | max wait (s) for the source's clean shutdown |
| `PARALLEL_LIST` | `3` | VMs read in parallel during `list`; do not raise it (see [PITFALLS](PITFALLS.md)) |
| `AUTO` | `0` | `1` = no questions (set by `migrate`) |

## Files created on the node

- `/var/tmp/esxi-import-<host>.cache`: inventory cache (`list`, `search`);
- `/var/tmp/esxi-import-migrated-<host>.log`: registry of validated VMs;
- `/run/esxi-import.lock`: lock (one migration at a time **per node**: run imports from a single node).

⚠️ systemd-tmpfiles purges `/var/tmp` after 30 days without access: during a long migration, back up the registry.
The `[Proxmox]…` rename on the VMware side remains the durable trace.
