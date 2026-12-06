# Pièges rencontrés (retours d'expérience, ~200 VM)

> [English version](en/PITFALLS.md)

Ces enseignements valent aussi sans le script, pour toute migration VMware → Proxmox.

---

## Côté VMware / ESXi

### `hostd` sature, et l'interface d'administration ESXi se bloque
Le service web d'ESXi (`hostd`) sert l'API, l'interface web **et** les téléchargements de disques. Une première
version du script téléchargeait les disques en HTTPS sur **plusieurs connexions parallèles** pour contourner la
limite d'environ 130 Mo/s par connexion. Le débit était au rendez-vous, mais **`hostd` saturait** : HTTP 503,
interface d'administration ESXi bloquée, VM de production non administrables. Une fois tombé, `hostd` ne repart
pas toujours seul (`/etc/init.d/hostd restart` en SSH sur l'ESXi).
**Le multi-flux a donc été retiré** : les disques passent par NFS (une VM de 1 To en ~20 minutes), et `hostd` ne
reçoit plus que des requêtes légères. Pour les datastores sans NFS, il reste un repli HTTPS **sur une seule
connexion**, bridable avec `HTTPS_LIMIT_RATE`. Le comportement est alors proche de l'assistant natif de Proxmox.
Si l'ESXi porte encore de la production, bridez ce flux et migrez en période creuse.
L'inventaire garde lui aussi un parallélisme bas (`PARALLEL_LIST=3`).

### Les stockages « ESXi » de Proxmox ralentissent toute l'interface Proxmox
Un stockage de type `esxi` déclaré dans Proxmox est interrogé à chaque cycle de `pvestatd`. Si l'ESXi est lent,
le cycle passe de 1-2 s à plus de 40 s : statuts périmés et erreurs « connection error » aléatoires dans l'interface.
Diagnostic : `journalctl -u pvestatd | grep "status update time"`.
Remède : `pvesm set <id> --disable 1` hors des périodes d'import.

### Datastores partagés entre plusieurs ESXi
Chaque ESXi voit **toutes** les VM du datastore, y compris celles des autres hôtes. Migrer depuis le mauvais hôte,
c'est ne pas pouvoir éteindre la source et risquer de copier un disque **en cours d'écriture**. Le script vérifie
l'enregistrement de la VM sur l'hôte avec `govc` et refuse sinon.

### Snapshots, `.vmx` orphelins
- Un snapshot actif (le `.vmx` pointe sur un disque `-000001.vmdk`) donne une copie incohérente :
  **consolider avant**. Seul le `.vmx` fait foi : des descripteurs delta orphelins laissés par un logiciel de
  sauvegarde ne doivent pas bloquer.
- Après un Storage vMotion, il peut rester un dossier orphelin du même nom. Le chemin d'inventaire tranche.

### Arrêt de la source
Toujours un **arrêt propre** de l'invité (ShutdownGuest), jamais d'arrêt forcé. Sans VMware Tools, ESXi ne peut pas
arrêter l'invité proprement : il faut l'éteindre de l'intérieur. Pour une base de données ou une messagerie,
arrêter d'abord les services applicatifs.

---

## Côté stockage Proxmox

### qcow2 + `discard` + snapshot interne : corruption possible avec certaines versions de QEMU
Une concurrence rare dans qcow2 (discard pendant une écriture avec copie-sur-écriture) peut corrompre une VM
quand trois conditions sont réunies : snapshot interne actif, `discard=on`, et grosses écritures (une mise à jour
de l'OS par exemple). Elle est corrigée en amont dans **QEMU 11.0.2** (paquet `pve-qemu-kvm` ≥ 11.0.2-1).
Vérifier la version **réellement exécutée** par chaque VM : une VM démarrée avant la mise à jour tourne encore
l'ancien binaire. Sur des versions antérieures, sauvegarder avant les maintenances plutôt que prendre un snapshot.

### O_DIRECT et systèmes de fichiers en cluster
Sur certains systèmes de fichiers en cluster posés sur une LUN partagée, `cache=none` utilise O_DIRECT. Des écritures qui
allouent des blocs dans une image creuse peuvent alors échouer (EIO), et l'invité remonte son disque en lecture seule.
Remède au cas par cas : `cache=writeback` (variable `WIN_DISK_CACHE`/`LINUX_DISK_CACHE`) ou image raw préallouée.
**Ne pas le généraliser** : `cache=none` reste la bonne valeur par défaut.

### Format raw et migration à chaud
Un disque laissé en `.vmdk` sur Proxmox fonctionne, mais **bloque la migration à chaud**. Convertir avec
`qm disk move <vmid> <disque> <stockage> --format raw` (ou `qcow2`), possible à chaud.

### TRIM qui ne rend pas tout
`fstrim` annonce des gigaoctets libérés, mais le stockage n'en récupère qu'une partie quand le système de fichiers
de l'invité est très fragmenté (millions de petits fichiers) : la libération côté hôte se fait par blocs alignés.

---

## Invités Linux

### Le disque de boot n'est pas trouvé (dracut emergency shell)
L'initramfs a été construit sur VMware en mode « hostonly » : il ne contient que le pilote `vmw_pvscsi`.
Il faut y ajouter `virtio_scsi`, `virtio_blk` et `ahci` **avant** le premier démarrage. Le script le fait hors-ligne.

### RHEL 8 et dérivés : modules virtio intégrés au noyau
`virtio_pci`, `virtio` et `virtio_ring` y sont **compilés en dur**. Les passer à `dracut --add-drivers` fait échouer
dracut. Ne lister que `virtio_blk virtio_scsi virtio_net`.

### UEFI : la VM ne démarre pas, NVRAM vide
La NVRAM OVMF de la nouvelle VM ne contient aucune entrée de boot. Il faut créer le **chemin amovible**
`\EFI\BOOT\BOOTX64.EFI` (copie de `shimx64.efi`, avec `grubx64.efi` à côté).
⚠️ **Ne jamais lancer `efibootmgr` dans un chroot sur l'hôte** : il écrit dans la NVRAM **de l'hôte Proxmox**.

### Le réseau ne monte pas : les noms d'interface changent
`ens192` (vmxnet3) devient `ens18` (virtio). Selon l'invité, la configuration référence la MAC (rien à faire),
le nom (fixer le nom par un fichier `.link`), ou `eth0` (souvent sans souci). Correctif universel, hors-ligne :
`/etc/systemd/network/10-ens192.link` contenant `[Match] MACAddress=<mac>` et `[Link] Name=ens192`.
Pour une appliance, **tester le premier démarrage** avant de toucher quoi que ce soit.

### Linux à plusieurs cartes réseau
Le script remappe les cartes **par ordre, pas par MAC**. Après le premier démarrage, vérifier que chaque IP est sur
la bonne carte et le bon VLAN (`ip -br link`, journal `/var/log/esxi-import-firstboot.log`).

### LVM réparti sur plusieurs disques
Les outils libguestfs doivent recevoir **tous** les disques (`-a d0 -a d1 …`), sinon la racine ne se monte pas.

### Vieux Ubuntu : l'agent ne démarre pas
Sur certaines versions (18.04), le service SysV de qemu-guest-agent ne démarre pas, même activé.
Remède : une unité systemd native (`ExecStart=/usr/sbin/qemu-ga`, `Restart=always`).

### Montages NFS dans l'invité
Ajouter `nofail,_netdev` aux montages réseau de `/etc/fstab`, sinon le démarrage peut rester bloqué si le
réseau ou l'export ne sont pas encore joignables.

### IPv6 désactivé et services qui écoutent sur `::1`
Si l'invité désactive IPv6 globalement, `::1` disparaît de `lo` et les services qui s'y lient ne démarrent plus
(vu sur une messagerie : amavis, puis le MTA). Garder `net.ipv6.conf.lo.disable_ipv6=0`.

---

## Invités Windows

### Pilotes VirtIO : les injecter hors-ligne, pas au premier démarrage
Installer les pilotes au premier démarrage (service en session 0) échoue de deux façons :
- Windows demande de **confirmer l'éditeur** du pilote. La fenêtre ne peut pas s'afficher en session 0, et
  l'installation attend indéfiniment (sauf à importer le certificat dans `TrustedPublisher` avant) ;
- même installés dans le magasin de pilotes, ils **ne se lient pas** aux périphériques.

**Solution fiable** : `virt-v2v-in-place --block-driver virtio-scsi` avec `VIRTIO_WIN=<iso>`. Il pose `vioscsi` en
démarrage précoce, et la VM démarre directement en virtio-scsi.

### Ne pas supprimer `C:\Program Files\Guestfs`
virt-v2v y installe `blnsvr.exe`, et le service BalloonService pointe dessus. Ses scripts de premier démarrage
s'exécutent **sur plusieurs redémarrages** et dans un ordre précis : un nettoyage trop tôt casse l'installation de
l'agent. Le script diffère le nettoyage avec une tâche planifiée.

### VMware Tools ne se désinstalle pas après migration
Le MSI contient une action qui exige un hyperviseur VMware. Hors VMware, il renvoie **1603** et ne supprime rien.
Il faut un retrait manuel : services, pilotes, entrées MSI dans 5 emplacements du registre, clé Uninstall, clés Run.
Attention : un PowerShell 32 bits ne voit pas la clé d'inventaire 64 bits (redirection WOW64), il faut forcer le 64 bits.

### NTFS en lecture seule
Si l'image a été arrêtée en veille prolongée ou avec le démarrage rapide (`hiberfil.sys`, état « dirty »),
ntfs-3g la monte en lecture seule et l'injection échoue. Il faut l'assainir d'abord.

### Windows Server 2012 R2 non patché SHA-2
Les pilotes virtio-win récents sont signés SHA-2. Sans les mises à jour KB4474419/KB4490628, le démarrage échoue en
`0xc0000428` (signature non vérifiable), et `nointegritychecks` ne suffit pas pour un pilote de démarrage.
**Migrer 100 % natif** : disque en `sata0` (pilote AHCI de Microsoft) + carte `e1000`. Éviter `megasas`, qui donne
`BAD_SYSTEM_CONFIG_INFO` malgré l'apparition du logo. L'agent qemu ne fonctionnera pas avant d'avoir appliqué les
correctifs SHA-2, parce qu'il a besoin de `vioser`.
Ne pas multiplier les arrêts forcés pendant un démarrage Windows qui échoue : diagnostiquer hors-ligne.

### Antivirus et script de premier démarrage
Un antivirus peut bloquer un PowerShell lancé au démarrage. Le script le dépose dans `C:\temp`, souvent exclu.
Comme l'agent qemu est déjà injecté, l'IP peut de toute façon être reposée depuis l'hôte (`winnet`).

### Plusieurs cartes réseau
L'IP se réapplique automatiquement s'il n'y a qu'une carte. Avec plusieurs cartes, associer chaque IP à la bonne
carte **par MAC** (sous-commande `winnet`) : l'ordre des cartes ne suffit pas.

---

## Appliances et licences

### Appliances d'éditeurs : ne pas toucher à l'invité
OS verrouillé, réseau géré par le framework de l'éditeur : utiliser `GUEST_PREP=0` (copie + matériel virtio + MAC
d'origine, **aucune modification de l'invité**). La source n'est mise en quarantaine qu'après validation manuelle.

### Licences liées à la MAC
Des logiciels (licences de type FlexLM, appliances) dérivent leur identifiant hôte de la MAC.
**Toujours conserver la MAC d'origine** : le script le fait. Si une VM a été recréée avec une autre MAC, remettre
l'ancienne puis redémarrer. Sans redémarrage, la carte virtio garde l'ancienne valeur.

### Tronc multi-VLAN (VGT, VLAN 4095 côté VMware)
Un port group en VLAN 4095, où l'invité étiquette lui-même ses trames, ne peut pas devenir un VNet SDN.
Utiliser une carte sur le bridge avec `tag=<natif>,trunks=<a-b>`. ⚠️ Éditer cette carte depuis l'interface web
Proxmox **supprime `trunks`** : la gérer en ligne de commande et le noter dans les notes de la VM.

### Problèmes latents révélés par le redémarrage
Une migration, c'est un redémarrage. Il révèle des problèmes déjà présents et jusque-là invisibles : certificats
Kubernetes expirés, système de fichiers corrompu, verrouillage `pam_tally2` du compte root, socket Unix périmé
d'un service. Avant d'accuser la migration, regarder ce qui date d'avant.

### Pare-feu interne des appliances
Beaucoup d'appliances filtrent leur administration par adresse source. Le ping passe mais le 443 non, depuis le
nœud Proxmox. Valider l'accès depuis un poste du bon réseau.

---

## Méthode

- **Tester sur une VM sans enjeu**, puis sur une VM de chaque famille (Linux BIOS, Linux UEFI, Windows) avant la masse.
- **Garder la source intacte** jusqu'à validation : c'est le retour arrière le plus fiable.
- **Diagnostiquer hors-ligne** : `virt-cat`, `guestfish --ro`, capture d'écran de la console
  (`screendump` via `qm monitor`) plutôt que des redémarrages à répétition.
- Une seule migration à la fois par nœud. Surveiller le corosync si le NFS partage un lien avec lui.
