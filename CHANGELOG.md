# Changelog

## 1.0.0 — 2026-12

Première publication, issue d'une migration réelle d'environ 200 VM (Linux et Windows) de VMware ESXi vers Proxmox VE 9.

Par rapport à la version d'origine, interne :
- configuration sortie dans un fichier externe (`esxi-import.conf`), avec des valeurs par défaut neutres ;
- **retrait du téléchargement HTTPS multi-flux** : il saturait `hostd` et bloquait l'interface d'administration ESXi. Le NFS en lecture seule devient le transport principal, avec un **repli HTTPS mono-flux** bridable (`HTTPS_FALLBACK`, `HTTPS_LIMIT_RATE`) pour les datastores non NFS ;
- repli HTTPS sans reprise automatique (une reprise dans un pipe pouvait décaler l'image) ;
- `preflight` reconnaît les chemins locaux de `NFSMAP` ;
- prise en charge de tout type de stockage Proxmox (fichier : conversion directe ; LVM/ZFS/Ceph : `qm disk import`) ;
- format disque (`DISK_FORMAT`), cache disque et HA rendus configurables ;
- disque EFI créé au format natif sur les stockages non-fichier (le qcow2 forcé y échouait en silence) ;
- nouvelle sous-commande `preflight` ;
- `NFSMAP` accepte un chemin local déjà monté (ex. LUN VMFS iSCSI/FC montée en lecture seule), jamais démonté par le script ;
- README : contexte d'origine (datastores NFS, nœud pivot), adaptation selon le stockage source, liste des garde-fous ;
- documentation complète en anglais (`README.en.md`, `docs/en/`).

## 1.0.1 — 2026-12

Documentation uniquement, aucun changement de comportement :
- éprouvé sur des hôtes ESXi membres d'un vCenter (attaqués directement, hôte par hôte) ;
- débit NFS mesuré précisé (lien 10 Gb/s de la baie source comme facteur limitant) ;
- exemple de sortie, avertissement sécurité (TLS non vérifié, mot de passe en argument), purge de `/var/tmp`,
  remappage réseau Linux par ordre ;
- version et identifiant SPDX en tête du script.

Projet publié **en l'état** : pas de nouvelle version prévue.
