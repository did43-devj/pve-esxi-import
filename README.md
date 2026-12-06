# pve-esxi-import : migrer des VM VMware ESXi vers Proxmox VE

> [English version](README.en.md)

Script bash qui migre une VM **VMware ESXi → Proxmox VE** en une commande. Il lit les disques
**directement sur le datastore NFS, en lecture seule** (ou, à défaut, les télécharge en HTTPS par ESXi), crée la VM Proxmox équivalente, **prépare l'invité
hors-ligne** (pilotes VirtIO, agent qemu, initramfs, réseau), la démarre, suit son retour en production,
puis **met la VM source en quarantaine** côté VMware (carte réseau déconnectée et renommage, réversibles).

Il a servi à une migration réelle d'**environ 200 VM** (Debian, Ubuntu, RHEL/CentOS/Oracle Linux, SUSE,
Windows Server 2016 à 2022, appliances d'éditeurs), depuis les hôtes ESXi d'une ferme vCenter vers un cluster Proxmox VE 9.

> **⚠️ Projet partagé « en l'état », non maintenu**
> Ce code est **donné, pas maintenu**. Il est né d'une migration précise et a été **écrit avec l'aide d'une IA**
> (« vibe coding »), puis éprouvé en production. Il est publié pour servir de **base à adapter** :
> **lisez-le, comprenez-le et testez-le sur une VM sans enjeu** avant tout usage réel.
> Pas de support, pas de feuille de route. Issues et pull requests sont désactivées : pour corriger ou adapter, forkez.

## Pourquoi ce script ?

Migrer une VM de VMware vers Proxmox, ce n'est pas seulement copier un disque. Il faut aussi installer les
pilotes VirtIO, souvent par une bascule SATA puis virtio avec plusieurs redémarrages, reconstruire l'initramfs,
reconfigurer le réseau dont les cartes changent de nom, retirer VMware Tools et réinstaller un agent. Ces
manipulations sont lourdes et sources d'erreurs. Multipliées par des dizaines ou des centaines de VM, elles
représentent des jours de travail.

**Ici, tout est fait automatiquement et hors-ligne, avant le premier démarrage.** Les pilotes Windows sont injectés
dans l'image, la VM démarre directement en virtio-scsi, le réseau et l'IP sont remis en place, VMware Tools est
retiré. **La VM migrée démarre opérationnelle**, sans intervention à la console. Sur une migration massive, le gain
de temps est considérable.

## Pourquoi pas simplement l'assistant d'import intégré à Proxmox ?

L'assistant natif (Datacenter > Stockage > ESXi) est très bien pour quelques VM. Ce script apporte :

| | Assistant natif | esxi-import.sh |
|---|---|---|
| Lecture des disques | via l'API HTTPS d'ESXi (`hostd`) | **NFS direct en lecture seule**, sans solliciter `hostd` ; repli HTTPS mono-flux |
| Débit observé | limité par `hostd` (une connexion HTTPS) | NFS : **une VM de 1 To en ~20 min** mesurée (~850 Mo/s, plafonné par le lien 10 Gb/s de la baie source) |
| Pilotes VirtIO Windows | à installer après coup | **injectés hors-ligne** (virt-v2v) : boot virtio-scsi direct |
| VMware Tools | restent installés | retirés proprement (Windows) / purgés (Linux) |
| IP statique Windows | perdue (nouvelle carte) | **réappliquée** au 1er démarrage |
| Agent qemu | à installer | installé (Debian/Ubuntu : même si l'invité n'a pas Internet, c'est l'hôte qui télécharge) |
| Source VMware | intacte, allumable par erreur | arrêt propre, carte coupée, renommée `[Proxmox]…` |
| Suivi | — | inventaire, état « à migrer / migrée », verrou anti-double migration |

## Ce qu'il fait, étape par étape

1. **Inventaire** de l'ESXi (`list`, `search`) : OS, état, taille, datastore, importable ou pas.
2. **Garde-fous** : refuse les VM avec snapshot actif, les RDM, les VM enregistrées sur un autre hôte.
   Propose un **arrêt propre** de l'invité si la VM est allumée (jamais d'arrêt forcé).
3. **Panneau de proposition** interactif : nom, vCPU, RAM, stockage (choisi automatiquement, le moins chargé),
   bus disque, cartes réseau avec **MAC d'origine** et bridge déduit du port group VMware.
4. **Copie** : montage NFS en lecture seule, puis `qemu-img convert` en parallèle vers le stockage Proxmox.
   Sans NFS : téléchargement HTTPS **sur une seule connexion** via ESXi (bridable), puis conversion.
5. **Préparation de l'invité, hors-ligne** (libguestfs) :
   - Linux : modules virtio dans l'initramfs, chemin de boot UEFI de secours, réseau remappé, agent qemu,
     purge d'open-vm-tools, fstrim. Les vieux noyaux sont détectés et basculés en SATA ;
   - Windows : NTFS assaini, pilotes VirtIO injectés par `virt-v2v-in-place` (vioscsi boot-start, netkvm,
     agent), script de 1er démarrage qui réapplique l'IP, retire VMware Tools, purge les cartes fantômes et lance ReTrim.
6. **Démarrage** (via la HA si présente) et **suivi en direct** : état, agent, IP.
7. **Validation**, puis **quarantaine de la source** VMware et inscription au registre des VM migrées.

## Le contexte d'origine, et ce que vous devrez adapter

**Ce script a été écrit pour un environnement précis** : des datastores VMware **en NFS**, servis par des baies
que le premier hyperviseur Proxmox pouvait monter directement. Ce nœud, dit **nœud pivot**, avait la main sur les
deux mondes : il voyait le stockage VMware (en lecture seule) et le stockage Proxmox. C'est lui qui lançait
toutes les migrations.

**Selon le stockage de vos datastores, il faudra donc adapter la façon dont le nœud pivot accède aux disques source.**

| Datastores VMware | Ce qu'il faut faire | Statut |
|---|---|---|
| **NFS** (le cas d'origine) | Autoriser le nœud pivot sur l'export, renseigner `NFSMAP["datastore"]="serveur:/export"`. Le script monte en lecture seule. | ✅ éprouvé (~200 VM) |
| **VMFS sur iSCSI ou Fibre Channel** | Monter la LUN vous-même en lecture seule sur le nœud pivot, puis renseigner son **chemin local** (détail ci-dessous). | ⚠️ piste non éprouvée |
| **Disque local d'un ESXi**, ou aucune des solutions ci-dessus | Rien à faire : repli automatique en **HTTPS mono-flux** via ESXi (plus lent, sollicite `hostd`). | ⚠️ non éprouvé en masse |

Pour iSCSI ou FC : présentez la LUN au nœud pivot, **de préférence en lecture seule côté baie**, montez-la en
lecture seule avec `vmfs6-fuse` (paquet `vmfs6-tools`), puis renseignez `NFSMAP["datastore"]="/mnt/vmfs-ds1"`.
Le script lit alors les disques sans rien monter ni démonter. Soyez très prudents :
- ne laissez **jamais** Proxmox (LVM, multipath) s'approprier la LUN : excluez-la avec `global_filter` dans `lvm.conf` ;
- n'écrivez jamais dessus. `vmfs6-fuse` est en lecture seule, et la lecture d'une VM **éteinte** est sans risque ;
- l'outillage VMFS libre est moins mûr que NFS : validez d'abord sur une VM sans enjeu.

Le code concerné est court et isolé (fonction `nfs_mount` et table `NFSMAP`) : c'est l'endroit à modifier si
votre accès au stockage source est différent.

## Prérequis

- Proxmox VE 9 (éprouvé ; PVE 8 non testé), à lancer **en root sur le nœud pivot**.
- Un accès aux disques source : voir le tableau ci-dessus. En HTTPS, prévoir un espace temporaire égal aux données
  du disque. Seuls les disques « plats » (thick ou thin VMFS) passent ; les formats « sparse » exigent une lecture
  directe (NFS ou chemin local).
- Accès HTTPS à chaque hôte ESXi (inventaire léger via le navigateur de datastore). Le script s'adresse **directement
  aux hôtes ESXi**, jamais à vCenter : il a servi sur des hôtes membres d'un cluster vCenter, et migre ainsi une
  ferme entière, hôte par hôte. Un ESXi autonome expose la même interface.
- Paquets : `libguestfs-tools`, `ntfs-3g` ; `virt-v2v` et `rhsrvany` sont installés au besoin.
- [`govc`](https://github.com/vmware/govmomi/releases) : **quasi obligatoire**. Sans lui, trois garde-fous sont inactifs : vérification que la VM est bien enregistrée sur cet hôte, arrêt propre de la source, quarantaine.
- Pour Windows : l'ISO [`virtio-win`](https://github.com/virtio-win/virtio-win-pkg-scripts) déposée sur un stockage ISO.
- **Sécurité** : le script ne vérifie pas le certificat TLS des hôtes ESXi (`curl -k`, `GOVC_INSECURE=1`) et passe
  le mot de passe ESXi en argument de `curl` (visible dans `ps` par root le temps de l'appel). À lancer depuis un nœud
  et un réseau d'administration de confiance.

## Démarrage rapide

```bash
apt install libguestfs-tools ntfs-3g   # + govc : https://github.com/vmware/govmomi/releases
git clone https://github.com/did43-devj/pve-esxi-import.git && cd pve-esxi-import
cp esxi-import.conf.example esxi-import.conf
nano esxi-import.conf                  # NFSMAP (recommandé), NETMAP, bridges…
./esxi-import.sh preflight             # vérifie outils, configuration, accès ESXi et NFS
./esxi-import.sh list                  # inventaire
./esxi-import.sh import "MaVM"         # migration interactive (proposition modifiable)
```

Exemple de sortie (noms et adresses fictifs, couleurs retirées) :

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

Le plus simple pour l'accès ESXi : déclarer l'hôte dans Proxmox (*Datacenter > Stockage > Ajouter > ESXi*).
Le script reprend alors l'adresse et le mot de passe tout seul. **Pensez à désactiver ce stockage hors des
périodes d'import** (voir [docs/PITFALLS.md](docs/PITFALLS.md)).

## Garde-fous

Le script est conçu pour une migration **massive** sans casse. Il refuse ou s'arrête plutôt que de deviner :

**Côté source VMware**
- **VM allumée** : il propose un **arrêt propre** de l'invité, jamais d'arrêt forcé. Si l'arrêt n'est pas confirmé
  dans le délai (`SHUTDOWN_TIMEOUT`), il abandonne et laisse la source intacte.
- **Snapshot actif** : refus. Il faut consolider côté ESXi, sinon la copie serait incohérente. Les descripteurs delta
  orphelins laissés par un logiciel de sauvegarde ne bloquent pas : seul le `.vmx` fait foi.
- **Disques RDM**, extents introuvables, disque sur un autre datastore : refus.
- **VM enregistrée sur un autre hôte ESXi** (datastores partagés) : refus, car on ne pourrait ni l'éteindre ni la mettre
  en quarantaine, et son disque pourrait être en cours d'écriture. Avec `govc`, le script bascule tout seul sur le bon hôte.
- **Noms ambigus** (deux VM du même nom, `.vmx` orphelin après Storage vMotion) : il tranche par l'inventaire, ou refuse.
- **Lecture seule partout** : montage NFS `ro`, sondes libguestfs en lecture seule. Les `.vmdk` source ne sont
  **jamais** modifiés ; nos montages sont démontés même en cas d'interruption.
- **`hostd` ménagé** : une seule connexion de téléchargement, inventaire peu parallélisé, nouvelles tentatives espacées.

**Concurrence**
- **Verrou anti-double migration** : une seule migration à la fois par nœud. **Lancez tous les imports depuis le
  même nœud (le nœud pivot)** : le verrou est local. Un second lancement est bloqué et affiche qui migre
  (utilisateur, IP, terminal, PID, action, heure). Le déverrouillage forcé exige de taper `FORCE` : il **tue la
  migration en cours**, avec un avertissement explicite. Un verrou orphelin (processus mort) est récupéré automatiquement.
- Le menu et les imports qu'il lance partagent le même verrou, sans se bloquer entre eux.

**Côté Proxmox**
- VMID libre demandé au cluster, aucun écrasement de disque existant, stockage choisi seulement s'il peut contenir les disques.
- **Disque de boot absent** après import : arrêt, plutôt qu'une VM qui démarrerait sur le réseau.
- **Vieux noyau Linux** sans virtio-scsi : détecté, et le disque est basculé en SATA.
- **Échec de l'injection des pilotes Windows** : repli automatique en SATA pour que la VM démarre quand même.
- La préparation de l'invité n'échoue **jamais** l'import : au pire, elle est sautée avec un avertissement.

**Validation et retour arrière**
- La source n'est mise en **quarantaine** qu'après validation : en mode automatique, seulement si l'agent et l'IP de la
  nouvelle VM remontent. Sinon, la source reste intacte et c'est à l'opérateur de trancher.
- La quarantaine est **réversible** : carte reconnectée, nom d'origine remis, VM rallumée.
- Le registre des VM migrées évite de migrer deux fois la même VM (attention : il vit dans `/var/tmp`, voir
  [CONFIG](docs/CONFIG.md#fichiers-produits-sur-le-nœud)).

## Commandes

| Commande | Rôle |
|---|---|
| `./esxi-import.sh` | menu interactif : rechercher, choisir, importer |
| `preflight` | vérifie dépendances, configuration et accès, sans rien modifier |
| `list` | inventaire complet de l'ESXi, mis en cache |
| `search <motif> [--importable --linux --windows --on --off --todo --done --ds=<nom>]` | recherche dans le cache |
| `state <nom>` | rafraîchit l'état d'une seule VM |
| `import "<nom>"` | migration interactive |
| `migrate "<nom>"` | migration automatique, valeurs proposées acceptées. **Éteint la source allumée sans confirmation.** Si le retour en production n'est pas confirmé, la validation reste demandée à l'opérateur. |
| `check <vmid>` | vérification après migration : agent, IP, HA |
| `winprep <vmid>` | rejoue la préparation Windows sur une VM arrêtée |
| `winnet <vmid>` | Windows multi-cartes : association IP ↔ carte guidée, par MAC |
| `lock` / `unlock` | état ou levée du verrou anti-double migration |

Variables utiles au lancement : `GUEST_PREP=0` pour un *lift-and-shift* pur, sans toucher l'invité
(appliances d'éditeurs), et `ESXI_HOST=… PW_FILE=…` pour viser un autre hôte.

## Documentation

- [docs/CONFIG.md](docs/CONFIG.md) : toutes les variables ;
- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) : fonctionnement détaillé ;
- [docs/PITFALLS.md](docs/PITFALLS.md) : **pièges rencontrés pendant 200 migrations**. C'est sans doute la partie la plus utile, même si vous n'utilisez pas le script ;
- [CHANGELOG.md](CHANGELOG.md) : historique des versions.

## Ce qui a été (ou non) éprouvé

- ✅ Validé en production : hôtes ESXi gérés par vCenter (attaqués directement, hôte par hôte), datastores NFS, stockage Proxmox partagé de type
  « répertoire », qcow2, Debian, Ubuntu, CentOS 7/8, Oracle Linux, SLES 12, Windows Server 2016 à 2022, BIOS et UEFI.
- ⏱ Ordre de grandeur mesuré en NFS : **1 To en ~20 minutes**, plafonné par le lien 10 Gb/s de la baie source (baie Proxmox
  en 25 Gb/s).
- ⚠️ Ajouté pour la publication et **non éprouvé en production** : stockages non-fichier (LVM-thin, ZFS, Ceph,
  via `qm disk import`), `DISK_FORMAT=raw` piloté par le script, nœud seul sans HA. Le repli HTTPS mono-flux reprend
  une mécanique utilisée pendant la migration (alors en multi-flux), simplifiée à une connexion.
- ❌ Hors champ : passage par l'API vCenter (inutile, le script interroge les hôtes), VM avec snapshots, disques RDM, Windows antérieurs à 2012 R2.
- Windows Server 2012 R2 : migré à la main en SATA + e1000, **non automatisé** (voir les pièges, section SHA-2).

## Auteur et licence

Auteur : **Didier Paulin**.

[EUPL-1.2](LICENSE), licence libre européenne, compatible GPL. Vous pouvez utiliser, modifier et redistribuer ce code ;
les versions modifiées que vous distribuez restent sous EUPL ou une licence compatible.

