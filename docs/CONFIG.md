# Configuration

> [English version](en/CONFIG.md)

La configuration se trouve dans `esxi-import.conf`, un fichier bash « sourcé ». Le script le cherche dans cet ordre :

1. `$ESXI_IMPORT_CONF` (variable d'environnement) ;
2. `esxi-import.conf` à côté du script ;
3. `/etc/esxi-import.conf`.

**Priorité** : variable d'environnement au lancement > fichier de conf > valeur par défaut du script.
Vérifier le résultat avec `./esxi-import.sh preflight`.

## Hôte ESXi

| Variable | Défaut | Rôle |
|---|---|---|
| `ESXI_HOST` | 1er stockage `esxi` de `/etc/pve/storage.cfg` | adresse de l'ESXi source |
| `PW_FILE` | `/etc/pve/priv/storage/<id>.pw` | fichier contenant **uniquement** le mot de passe |
| `ESXI_USER` | `root` | compte ESXi |
| `DCPATH` | `ha-datacenter` | datacenter vu par l'hôte ; valeur fixe, y compris pour un ESXi géré par vCenter |

**Plusieurs hôtes ESXi** : déclarez chacun comme stockage ESXi dans Proxmox. Avec `govc`, `import "<VM>"`
**trouve seul l'hôte** qui porte la VM et bascule dessus. Pour forcer un hôte :
`ESXI_HOST=192.0.2.11 PW_FILE=/etc/pve/priv/storage/esxi-b.pw ./esxi-import.sh import "<VM>"`.

**Ferme vCenter** : c'est le cas d'origine. Le script ne se connecte jamais à vCenter ; il s'adresse directement à
chaque hôte ESXi membre du cluster (un stockage ESXi par hôte dans Proxmox). Une ferme entière se migre ainsi, hôte
par hôte.

## Accès direct aux disques source (recommandé)

Le script s'exécute sur le **nœud pivot** : le nœud Proxmox qui a accès à la fois au stockage VMware et au
stockage Proxmox. `NFSMAP` indique, pour chaque datastore, comment ce nœud lit les disques :

```bash
# datastore NFS (cas d'origine) : le script monte l'export en lecture seule, puis le démonte
NFSMAP["<nom du datastore dans ESXi>"]="<serveur NFS>:/<export>"

# datastore VMFS (iSCSI/FC) que VOUS avez déjà monté en lecture seule sur le nœud pivot (ex. vmfs6-fuse) :
# chemin local commençant par « / » → le script ne monte ni ne démonte rien
NFSMAP["<nom du datastore dans ESXi>"]="/mnt/vmfs-ds1"
```

Exemple de montage VMFS en lecture seule (non éprouvé par l'auteur, à valider chez vous) :
`apt install vmfs6-tools && mkdir -p /mnt/vmfs-ds1 && vmfs6-fuse /dev/mapper/<lun> /mnt/vmfs-ds1`
(`vmfs-fuse` pour VMFS 5). Excluez la LUN de LVM (`global_filter` dans `/etc/lvm/lvm.conf`) pour que Proxmox ne
la touche jamais.

Le script monte l'export **en lecture seule** sous `/mnt/.nfsimport-<datastore>`, lit les `.vmdk`, puis démonte.
Rien n'est jamais écrit sur la baie. `NFS_MOUNTOPTS` permet d'ajuster les options (par défaut :
`ro,vers=3,nconnect=8,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2`).

Pour retrouver l'export d'un datastore : vSphere > Datastore > Configurer > *Serveur / Dossier*, ou
`esxcli storage nfs list` sur l'ESXi.

Ordre de grandeur mesuré : **une VM de 1 To en ~20 minutes** (~850 Mo/s), avec une baie source en 10 Gb/s et une
baie Proxmox en 25 Gb/s. Le lien 10 Gb/s de la source était le facteur limitant : le débit dépend d'abord du
maillon le plus lent (baie source, réseau, baie de destination).

## Repli HTTPS mono-flux (datastores non NFS)

| Variable | Défaut | Rôle |
|---|---|---|
| `HTTPS_FALLBACK` | `1` | datastore hors `NFSMAP` (ou montage NFS en échec) → téléchargement HTTPS via ESXi ; `0` = refuser |
| `HTTPS_LIMIT_RATE` | *(vide)* | bride du flux, format curl : `50M` = 50 Mo/s. Utile si l'ESXi porte encore de la production |
| `IMPORT_TMP` | auto | dossier du fichier temporaire : stockage cible s'il est de type fichier, sinon `/var/tmp/esxi-import` |

Une **seule connexion** par disque, jamais plus (voir [PITFALLS](PITFALLS.md) : le multi-flux bloquait l'administration ESXi).
Le disque est d'abord téléchargé en raw creux dans le dossier temporaire, puis converti vers le stockage cible.
Prévoir l'espace des **données réelles** du disque. Disques « sparse » ou multi-extents : NFS obligatoire.

## Réseau

| Variable | Défaut | Rôle |
|---|---|---|
| `NETMAP["<port group>"]` | — | port group VMware → bridge ou VNet SDN Proxmox |
| `LINUX_BRIDGE` / `WINDOWS_BRIDGE` | `vmbr0` | bridge si rien ne correspond |
| `NET_MTU` | `1500` | MTU des cartes créées |
| `WIN_NIC` | `virtio` | modèle de carte Windows (`e1000` en repli) |

Pour un port group absent de `NETMAP`, le script cherche dans l'ordre :

1. un bridge **de même nom** (insensible à la casse) ;
2. un rapprochement **approximatif** par mot ou sous-chaîne, affiché « ⚠ À VÉRIFIER » ;
3. à défaut, le bridge par défaut, affiché « À REVOIR ».

Le rapprochement approximatif peut se tromper sur un mot générique (`PROD-…` qui tombe sur `prod`).
**Remplissez `NETMAP` avant un import de masse.**

Les **MAC d'origine** sont toujours conservées (licences, réservations DHCP, appliances).

## VM créées

| Variable | Défaut | Rôle |
|---|---|---|
| `CPU_MODEL` | `x86-64-v2-AES` | type de CPU ; `x86-64-v3`/`v4` si tous les nœuds le supportent |
| `TARGET_STORAGE` | `local-lvm` | **repli** : le stockage est choisi automatiquement (voir plus bas) |
| `DISK_FORMAT` | `qcow2` | `qcow2` ou `raw`, pour les stockages fichier (dir, NFS, CIFS) |
| `LINUX_DISK_CACHE` / `WIN_DISK_CACHE` | `none` | mode de cache des disques |
| `HA_DEFAULT` | `auto` | ajoute la VM à la HA, qui la démarre (`auto` = oui si cluster HA) |

**Choix du stockage** : parmi les stockages partagés acceptant des disques (ou tous, sur un nœud seul),
le script prend celui qui a le meilleur score combiné « remplissage + nombre de VM » et qui peut contenir les disques.
Le choix reste modifiable dans le panneau (`[s]`).

**Options disque** toujours posées : `discard=on,ssd=1` (TRIM, récupération d'espace) et `iothread=1` (virtio-scsi).
Contrôleur : `virtio-scsi-single`. Les vieux noyaux Linux sans virtio-scsi sont détectés et basculés en SATA.

## Préparation invité, quarantaine, divers

| Variable | Défaut | Rôle |
|---|---|---|
| `GUEST_PREP` | `1` | `0` = aucune modification de l'invité (*lift-and-shift* d'appliance) |
| `VIRTIO_WIN_ISO` | auto-détectée | ISO virtio-win, requise pour préparer Windows |
| `QUAR_PREFIX` | `[Proxmox]` | préfixe donné à la VM source après validation |
| `SHUTDOWN_TIMEOUT` | `300` | attente max (s) de l'arrêt propre de la source |
| `PARALLEL_LIST` | `3` | VM lues en parallèle pendant `list` ; ne pas monter (voir [PITFALLS](PITFALLS.md)) |
| `AUTO` | `0` | `1` = aucune question (positionné par `migrate`) |

## Fichiers produits sur le nœud

- `/var/tmp/esxi-import-<hôte>.cache` : cache d'inventaire (`list`, `search`) ;
- `/var/tmp/esxi-import-migrated-<hôte>.log` : registre des VM validées ;
- `/run/esxi-import.lock` : verrou (une seule migration à la fois **par nœud** : lancez les imports depuis un seul nœud).

⚠️ `/var/tmp` est purgé par systemd-tmpfiles après 30 jours sans accès : sur une migration longue, sauvegardez le
registre. Le renommage `[Proxmox]…` côté VMware reste la trace durable.
