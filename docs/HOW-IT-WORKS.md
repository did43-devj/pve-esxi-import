# Fonctionnement

> [English version](en/HOW-IT-WORKS.md)

## Vue d'ensemble

```
 ESXi (hostd)                       Baie NFS (datastore)              Nœud Proxmox
 ───────────                        ────────────────────              ────────────
 inventaire léger (HTTPS, .vmx) ─────────────────────────────────▶  panneau de proposition
 arrêt propre / quarantaine (govc) ◀──────────────────────────────  qm create (MAC, CPU, RAM, UEFI…)
                                    .vmdk ── montage NFS RO ──────▶  qemu-img convert (parallèle)
                                                                     préparation invité hors-ligne
                                                                     démarrage + suivi (agent, IP)
```

`hostd`, le service web d'ESXi, n'est sollicité que pour des **petites requêtes** : lister les dossiers et lire
les `.vmx`. Les **données** des disques passent par NFS ; à défaut, par un unique flux HTTPS.

## Inventaire

- Le navigateur de datastore d'ESXi (`/folder?dcPath=…`) liste les dossiers. Chaque `.vmx` est lu pour en tirer
  le nom, l'OS, l'état (fichier `.lck` présent ou non), les disques, les snapshots et les cartes réseau.
- `list` réindexe tout, avec un parallélisme volontairement bas. `search` travaille sur le cache et rafraîchit
  en direct quand il trouve 5 résultats ou moins. Si une VM est absente du cache, il fait une recherche ciblée sur l'ESXi.
- Sur des datastores partagés entre plusieurs ESXi, chaque hôte voit les VM des autres. `govc` sert à savoir
  quelle VM est **enregistrée** sur quel hôte (le chemin du `.vmx` est le seul repère fiable).

## Copie des disques

- Montage `mount -t nfs -o ro,…` de l'export qui correspond au datastore (`NFSMAP`). Si la valeur est un chemin
  local (montage VMFS fait par l'opérateur), il est utilisé tel quel, et jamais démonté par le script.
- Si le descripteur `.vmdk` n'a qu'un seul extent plat (`-flat.vmdk`), le script lit directement le fichier plat
  en **raw** (environ 1,7 fois plus rapide que le pilote vmdk de qemu). Sinon il passe par le descripteur.
- **Stockage fichier** : `qemu-img convert -p -W -m 16` (écritures parallèles) écrit directement dans
  `<stockage>/images/<vmid>/` en qcow2 ou raw. Les zones vides ne sont pas écrites, le disque reste fin.
- **Autres stockages** (LVM, ZFS, Ceph) : `qm disk import` depuis le montage NFS.
- Le montage est démonté en fin d'import, et aussi sur interruption (trap).
- **Sans NFS** (repli HTTPS) : le descripteur `.vmdk` est lu via `hostd`, puis l'extent `-flat.vmdk` est téléchargé
  sur **une seule connexion** (`curl | dd conv=sparse`, bride optionnelle), avec un abandon si le flux cale. Le raw
  temporaire suit ensuite le même chemin de conversion, puis il est supprimé. La sonde « vieux noyau → SATA » n'est
  pas disponible dans ce mode (la source n'est pas montée) : choix manuel `[v]` dans le panneau.

## Préparation Linux (hors-ligne, libguestfs)

Avant le premier démarrage, sur l'image :

1. **Sonde du noyau** : un noyau trop ancien pour virtio-scsi bascule automatiquement le disque en SATA.
2. **initramfs** : ajout des modules `virtio_scsi`/`virtio_blk`/`virtio_net` + `ahci` dans tous les initramfs
   (dracut ou initramfs-tools).
3. **UEFI** : création du chemin de secours `\EFI\BOOT\BOOTX64.EFI`. La NVRAM d'OVMF est neuve, sans entrée de
   boot, et ce chemin est toujours essayé.
4. **Agent qemu** : paquets `.deb` téléchargés par l'hôte pour la version exacte de l'invité, quand celui-ci n'a pas Internet.
5. **Script de 1er démarrage** : remappe les cartes réseau (les noms changent, `ens192` devient `ens18`), installe
   ou active l'agent, purge open-vm-tools, lance `fstrim` et active `fstrim.timer`.

## Préparation Windows (hors-ligne)

1. **Assainissement NTFS** : suppression de `hiberfil.sys` et de l'état « dirty ». Sans ça, le volume est monté en
   lecture seule et rien ne peut être injecté.
2. **`virt-v2v-in-place --block-driver virtio-scsi`** avec l'ISO virtio-win : installe `vioscsi` en **boot-start**,
   plus `netkvm` et l'agent qemu. La VM démarre directement en virtio-scsi.
3. **Script de 1er démarrage** (PowerShell 64 bits, lancé au boot sans ouverture de session) :
   - réapplique l'**IP statique** de l'ancienne carte sur la nouvelle (mono-carte ; pour plusieurs cartes, voir `winnet`) ;
   - purge les cartes fantômes ;
   - **retire VMware Tools** proprement : le désinstalleur MSI échoue hors VMware, le retrait est donc fait à la main ;
   - remet en ligne les disques hors-ligne et lance **ReTrim** ;
   - laisse un journal dans `C:\temp\esxi-import-win.log`.

## Démarrage, validation, quarantaine

- VM ajoutée à la HA (`state started`), ou démarrée simplement. Un tableau de bord en direct montre l'état, l'agent
  et l'IP remontée par l'invité.
- **Validation** (automatique en mode `migrate` si l'agent et l'IP remontent) : la VM est inscrite au registre et la source VMware est :
  - **déconnectée** du réseau, y compris « connecter à la mise sous tension » ;
  - **renommée** `[Proxmox]<nom>`.

  Les disques source ne sont **jamais touchés**. Pour revenir en arrière : reconnecter la carte, renommer, rallumer.
