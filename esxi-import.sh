#!/usr/bin/env bash
#
# esxi-import.sh — Inventaire + import SÛR de VM VMware ESXi vers Proxmox VE
# ---------------------------------------------------------------------------------------
# Lit les disques DIRECTEMENT sur le datastore NFS (montage LECTURE SEULE, sans passer par hostd) ou, à défaut,
# les télécharge en HTTPS MONO-flux via ESXi ;
# crée la VM Proxmox (CPU/RAM/firmware/MAC d'origine), prépare l'invité HORS-LIGNE (pilotes VirtIO,
# agent qemu, initramfs, réseau), démarre la VM, suit son retour en production, puis met la source
# VMware en quarantaine (carte déconnectée + renommage, réversible).
#
#   ./esxi-import.sh                      # menu interactif guidé
#   ./esxi-import.sh list                 # inventaire de l'ESXi
#   ./esxi-import.sh import "<NomVM>"     # propose puis réalise l'import
#   ./esxi-import.sh preflight            # vérifie dépendances + configuration
#
# Projet partagé « en l'état » (AS-IS), NON maintenu : à lire, comprendre et adapter avant usage.
# Auteur : Didier Paulin — Licence : EUPL-1.2 (voir LICENSE). Documentation : README.md et docs/.
# Version : 1.0.1 — https://github.com/did43-devj/pve-esxi-import
# SPDX-License-Identifier: EUPL-1.2
#
# Prérequis : VM source sans snapshot ; idéalement datastore exporté en NFS et joignable depuis le nœud Proxmox.
#
# shellcheck disable=SC2178,SC2128,SC2034  # faux positifs : variables locales homonymes (tableau/chaîne) dans des fonctions distinctes ; quelques variables lues mais non réutilisées
set -uo pipefail

############################  CONFIGURATION  ###################################
# NE PAS éditer ici : copier esxi-import.conf.example en esxi-import.conf (à côté du script)
# ou en /etc/esxi-import.conf, ou pointer ESXI_IMPORT_CONF=<fichier>. Le fichier est du bash « sourcé ».
# Priorité : variables d'environnement  >  fichier de conf  >  valeurs par défaut ci-dessous.
declare -A NETMAP=()   # port group VMware -> bridge Proxmox   (rempli par le fichier de conf)
declare -A NFSMAP=()   # datastore VMware  -> serveur:/export   (rempli par le fichier de conf)
_CONF_VARS="ESXI_HOST PW_FILE ESXI_USER DCPATH AUTO TARGET_STORAGE LINUX_BRIDGE WINDOWS_BRIDGE NET_MTU CPU_MODEL
WIN_NIC WIN_DISK_CACHE LINUX_DISK_CACHE DISK_FORMAT HA_DEFAULT PARALLEL_LIST GUEST_PREP QUAR_PREFIX VIRTIO_WIN_ISO
NFS_MOUNTOPTS SHUTDOWN_TIMEOUT HTTPS_FALLBACK HTTPS_LIMIT_RATE IMPORT_TMP"
USER_SET_HOST="${ESXI_HOST:+1}"   # 1 = ESXI_HOST fixé par l'environnement → respecté (pas d'auto-détection)
declare -A _ENV_SAVE=()
for _v in $_CONF_VARS; do [ -n "${!_v+x}" ] && _ENV_SAVE[$_v]="${!_v}"; done
for _c in "${ESXI_IMPORT_CONF:-}" "$(dirname "$(readlink -f "$0")")/esxi-import.conf" /etc/esxi-import.conf; do
  # shellcheck disable=SC1090  # fichier de conf choisi à l'exécution
  [ -n "$_c" ] && [ -f "$_c" ] && { CONF_FILE="$_c"; . "$_c"; break; }
done
for _v in "${!_ENV_SAVE[@]}"; do printf -v "$_v" '%s' "${_ENV_SAVE[$_v]}"; done
unset _v _c _ENV_SAVE

# Hôte ESXi : par défaut le 1er stockage de type « esxi » déclaré dans Proxmox (Datacenter > Stockage > ESXi) ;
# son mot de passe est alors déjà dans /etc/pve/priv/storage/<id>.pw (posé par Proxmox).
if [ -z "${ESXI_HOST:-}" ]; then
  read -r _sid _sip < <(awk '/^esxi:/{n=$2; next} n && /^[[:space:]]*server[[:space:]]/{print n, $2; exit}' /etc/pve/storage.cfg 2>/dev/null)
  ESXI_HOST="${_sip:-}"; : "${PW_FILE:=/etc/pve/priv/storage/${_sid:-esxi}.pw}"; unset _sid _sip
fi
export ESXI_HOST
export PW_FILE="${PW_FILE:-/etc/pve/priv/storage/esxi.pw}"
export ESXI_USER="${ESXI_USER:-root}"
export DCPATH="${DCPATH:-ha-datacenter}"          # « ha-datacenter » = vue locale de l'hôte (aussi s'il est géré par vCenter)
export AUTO="${AUTO:-0}"                          # 1 = mode hands-off (sous-cmd 'migrate') : aucune question
export TARGET_STORAGE="${TARGET_STORAGE:-local-lvm}"   # repli si aucun stockage d'images n'est détecté
export LINUX_BRIDGE="${LINUX_BRIDGE:-vmbr0}"      # bridge par défaut (réseau VMware non mappé)
export WINDOWS_BRIDGE="${WINDOWS_BRIDGE:-vmbr0}"
export NET_MTU="${NET_MTU:-1500}"
export CPU_MODEL="${CPU_MODEL:-x86-64-v2-AES}"    # défaut Proxmox, compatible partout ; v3/v4 si parc homogène récent
export WIN_NIC="${WIN_NIC:-virtio}"               # virtio (défaut) | e1000 (repli si l'install du pilote NetKVM pose souci)
export WIN_DISK_CACHE="${WIN_DISK_CACHE:-none}"   # none (recommandé) | writeback | directsync…
export LINUX_DISK_CACHE="${LINUX_DISK_CACHE:-none}"
export DISK_FORMAT="${DISK_FORMAT:-qcow2}"        # qcow2 | raw — ne s'applique qu'aux stockages « fichier » (dir/nfs/cifs)
export HA_DEFAULT="${HA_DEFAULT:-auto}"           # auto (= on si cluster HA) | 1 | 0 — ajoute la VM à la HA (qui la démarre)
export PARALLEL_LIST="${PARALLEL_LIST:-3}"        # VM énumérées en parallèle (list) — rester modéré : hostd est fragile
GUEST_PREP="${GUEST_PREP:-1}"                     # prépa invité hors-ligne (1=auto). GUEST_PREP=0 = appliance « boîte noire »
export QUAR_PREFIX="${QUAR_PREFIX:-[Proxmox]}"    # préfixe ajouté au nom de la VM SOURCE après migration validée
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-300}"       # s : attente max d'un arrêt invité PROPRE ; au-delà = abandon
HTTPS_FALLBACK="${HTTPS_FALLBACK:-1}"             # 1 = datastore hors NFSMAP → téléchargement HTTPS MONO-flux via ESXi (lent, sollicite hostd)
HTTPS_LIMIT_RATE="${HTTPS_LIMIT_RATE:-}"          # bride du flux HTTPS (format curl : 80M = 80 Mo/s ; vide = sans bride)
IMPORT_TMP="${IMPORT_TMP:-}"                      # dossier temporaire du téléchargement HTTPS (vide = auto : stockage cible fichier, sinon /var/tmp)
NFS_MOUNTOPTS="${NFS_MOUNTOPTS:-ro,vers=3,nconnect=8,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2}"  # ro = lecture seule
export LIBGUESTFS_BACKEND=direct                  # libguestfs sans libvirt
# ISO virtio-win (pilotes Windows) — détection auto sur les stockages ISO ; requise pour la prépa Windows.
VIRTIO_WIN_ISO="${VIRTIO_WIN_ISO:-$(ls /mnt/*/template/iso/virtio-win*.iso /mnt/pve/*/template/iso/virtio-win*.iso /var/lib/vz/template/iso/virtio-win*.iso 2>/dev/null | head -1)}"
case "$HA_DEFAULT" in auto) HA_DEFAULT=0; command -v ha-manager >/dev/null 2>&1 && [ -f /etc/pve/corosync.conf ] && HA_DEFAULT=1;; esac
###############################################################################

if [ "${1:-}" != preflight ]; then
  [ -z "$ESXI_HOST" ] && { echo "ERREUR: hôte ESXi inconnu — renseigne ESXI_HOST (conf ou env) ou déclare un stockage ESXi dans Proxmox. Voir : $0 preflight"; exit 1; }
  export PW; PW="$(cat "$PW_FILE" 2>/dev/null)"
  [ -z "$PW" ] && { echo "ERREUR: mot de passe ESXi introuvable ($PW_FILE). Voir : $0 preflight"; exit 1; }
fi
export BASE="https://${ESXI_HOST}"
CACHE="/var/tmp/esxi-import-${ESXI_HOST//[^a-zA-Z0-9]/_}.cache"        # index réutilisable par 'search'
MIGRATED_LOG="/var/tmp/esxi-import-migrated-${ESXI_HOST//[^a-zA-Z0-9]/_}.log"  # registre des imports réussis (displayName source)

# --- Mise en quarantaine de la VM SOURCE après migration validée (govc → API SOAP ESXi 443) ---
# govc = client sur le nœud Proxmox ; parle à hostd par le réseau (mêmes creds root, port 443 déjà utilisé).
# Ne touche JAMAIS les .vmdk (data) : seulement état/.vmx via hostd → repli disque source intact + réversible.
HAVE_GOVC=0; [ -n "$(type -P govc)" ] && HAVE_GOVC=1   # type -P = binaire dans le PATH (ignore la fonction ci-dessous)
govc() { GOVC_URL="https://${ESXI_HOST}" GOVC_USERNAME="$ESXI_USER" GOVC_PASSWORD="$PW" \
         GOVC_INSECURE=1 GOVC_DATACENTER="$DCPATH" GOVC_PERSIST_SESSION=false command govc "$@"; }
govc_esc() { printf '%s' "$1" | sed 's/[][]/\\&/g'; }   # échappe [ ] (métacaractères de glob govc)
govc_try() { local n=0; until govc "$@"; do n=$((n+1)); [ "$n" -ge 3 ] && return 1; sleep 5; done; }  # retry doux (hostd 503)
# Datastores NFS PARTAGÉS entre plusieurs hôtes ESXi : le navigateur de datastore de CET hôte
# voit AUSSI les VM des autres hôtes ESXi. Une VM migrable depuis ICI doit être enregistrée dans
# l'inventaire de CET hôte. Signal fiable = le CHEMIN du .vmx (les fichiers ne sont jamais renommés, contrairement
# au displayName des VM déjà migrées). local_inv_paths() = jeu "[ds] dossier/fichier.vmx" des VM locales.
local_inv_paths() {
  [ "$HAVE_GOVC" = 1 ] || return 0
  local p e
  govc find / -type m 2>/dev/null | sed 's|.*/vm/||' | while IFS= read -r p; do
    [ -z "$p" ] && continue
    e=$(govc_esc "$p")
    govc object.collect -s "vm/$e" config.files.vmPathName 2>/dev/null
  done
}
# Tableau de bord TEMPS RÉEL du retour en production d'UNE VM Proxmox (multi-nœud via l'API cluster pvesh).
# Rafraîchit en place : état VM · agent qemu · IP invité. Retour 0 dès que running+agent+IP, 1 si timeout.
# $1=vmid $2=timeout_s (défaut 300).
watch_back_in_prod() {
  local vmid="$1" tmo="${2:-300}" name="${3:-}" conf node t=0 run ip ifj key first=1 tty=0 ok
  local SPIN=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') si=0 sc tick=0   # spinner animé (signal « ça travaille »)
  [ -t 1 ] && tty=1
  local DASH='──────────────────────────────'
  run=""; ifj=""; ip=""; ok=0
  [ "$tty" = 1 ] && echo    # ligne d'air avant le panneau (le redraw remonte de 6 lignes ensuite)
  while [ "$t" -lt "$tmo" ]; do
    # API interrogée toutes les ~5s (léger) ; en TTY on redessine CHAQUE seconde pour animer le spinner.
    if [ "$tty" != 1 ] || [ $(( tick % 5 )) -eq 0 ]; then
      # RE-détection du nœud À CHAQUE FOIS : HA/CRS peut relocaliser la VM pendant le suivi.
      conf=$(ls /etc/pve/nodes/*/qemu-server/"${vmid}".conf 2>/dev/null | head -1)
      node=$(basename "$(dirname "$(dirname "$conf")")"); run=""; ifj=""
      if [ -n "$node" ]; then
        run=$(pvesh get "/nodes/$node/qemu/$vmid/status/current" --output-format json 2>/dev/null | grep -oE '"status":"[a-z]+"' | head -1 | cut -d'"' -f4)
        # network-get-interfaces (GET) = preuve que l'agent répond ET réseau configuré (l'endpoint /agent/ping est en POST)
        ifj=$(pvesh get "/nodes/$node/qemu/$vmid/agent/network-get-interfaces" --output-format json 2>/dev/null)
      fi
      [ -n "$ifj" ] && ip=$(printf '%s' "$ifj" | grep -oE '"ip-address":"[0-9.]+"' | cut -d'"' -f4 | grep -v '^127\.' | head -1) || ip=""
      ok=0; [ "$run" = running ] && [ -n "$ip" ] && ok=1
    fi
    sc=${SPIN[$si]}; si=$(( (si + 1) % ${#SPIN[@]} ))
    local s_vm s_ag s_ip
    [ "$run" = running ] && s_vm="${C_GR}●${C_R} en marche"        || s_vm="${C_YE}${sc}${C_R} ${C_D}démarrage…${C_R}"
    [ -n "$ifj" ]        && s_ag="${C_GR}✓${C_R} répond"           || s_ag="${C_YE}${sc}${C_R} ${C_D}en attente du boot…${C_R}"
    [ -n "$ip" ]         && s_ip="${C_GR}✓${C_R} ${C_B}${ip}${C_R}" || s_ip="${C_YE}${sc}${C_R} ${C_D}—${C_R}"
    if [ "$tty" = 1 ]; then
      [ "$first" = 0 ] && printf '\e[6A'; first=0
      printf '  %s┌─ RETOUR EN PRODUCTION %s%s%s ─ VM %s%s ─ ⏱ %02d:%02d %s%s\e[K\n' "$C_HK" "$C_YE$C_B" "$sc" "$C_HK" "$vmid" "${name:+ « $name »}" "$((t/60))" "$((t%60))" "$DASH" "$C_R"
      # libellés pré-paddés à 14 colonnes d'AFFICHAGE (les accents comptent 2 octets → %-Ns mésaligne)
      printf '  %s│%s   %s%s\e[K\n' "$C_HK" "$C_R" "Hôte Proxmox  " "${C_CY}${node:-?}${C_R}"
      printf '  %s│%s   %s%s\e[K\n' "$C_HK" "$C_R" "État VM       " "$s_vm"
      printf '  %s│%s   %s%s\e[K\n' "$C_HK" "$C_R" "Agent qemu    " "$s_ag"
      printf '  %s│%s   %s%s\e[K\n' "$C_HK" "$C_R" "Réseau (IP)   " "$s_ip"
      if [ "$ok" = 1 ]; then printf '  %s└─%s %s✅ DE RETOUR EN PRODUCTION — validé sur Proxmox%s %s\e[K\n' "$C_HK" "$C_R" "$C_GR$C_B" "$C_R" "$DASH"
      else printf '  %s└─%s %s%s migration en cours…%s  %s[Q]%s = passer / valider à la main\e[K\n' "$C_HK" "$C_R" "$C_YE$C_B" "$sc" "$C_R" "$C_B" "$C_R"; fi
    elif [ $(( tick % 5 )) -eq 0 ]; then
      printf '   …retour en prod : nœud %s · VM %s · agent %s · IP %s (⏱%02d:%02d)\n' "${node:-?}" "${run:-?}" "$([ -n "$ifj" ] && echo OK || echo …)" "${ip:-—}" "$((t/60))" "$((t%60))"
    fi
    [ "$ok" = 1 ] && return 0
    # TTY : tick 1s (spinner fluide) + bypass « Q » ; sinon (fond/batch) : pas d'animation, 5s.
    if [ "$tty" = 1 ]; then read -t 1 -r key; [[ "${key,,}" =~ ^q ]] && { printf '  %s⏭  Vérification passée (Q) — à valider ci-dessous.%s\n' "$C_YE" "$C_R"; return 2; }; t=$((t+1))
    else sleep 5; t=$((t+5)); fi
    tick=$((tick+1))
  done
  printf '  %s⚠  Retour en prod non confirmé après %ss — valide à la main si la VM est bien en service.%s\n' "$C_YE" "$tmo" "$C_R"; return 1
}
# Registre des hôtes ESXi (depuis storage.cfg) : "<nom> <ip>" (1re ligne 'server' de chaque bloc 'esxi:').
esxi_hosts() { awk '/^esxi:/{n=$2; next} n && /^[[:space:]]*server[[:space:]]/{print n, $2; n=""}' /etc/pve/storage.cfg 2>/dev/null; }
# Sur QUEL(s) hôte(s) la VM $1 est-elle ENREGISTRÉE ? echo "ip<TAB>pwfile<TAB>nom" par hôte trouvé (govc inventaire).
find_vm_host() {
  local name="$1" esc; esc=$(govc_esc "$name"); local hn hip pw
  while read -r hn hip; do
    pw="/etc/pve/priv/storage/${hn}.pw"; [ -f "$pw" ] || continue
    [ -n "$(GOVC_URL="https://$hip" GOVC_USERNAME="$ESXI_USER" GOVC_PASSWORD="$(cat "$pw")" GOVC_INSECURE=1 \
            GOVC_DATACENTER="$DCPATH" GOVC_PERSIST_SESSION=false command govc object.collect -s "vm/$esc" name 2>/dev/null)" ] \
      && printf '%s\t%s\t%s\n' "$hip" "$pw" "$hn"
  done < <(esxi_hosts)
}
# couleurs (terminal interactif)
C_R=$'\e[0m'; C_B=$'\e[1m'; C_D=$'\e[2m'; C_CY=$'\e[36m'; C_GR=$'\e[32m'; C_YE=$'\e[33m'; C_RD=$'\e[31m'; C_BL=$'\e[94m'; C_HK=$'\e[1;36m'

# --- affichage encadré du DÉROULÉ (même style que le panneau IMPORT VM) ---
# IN_BOX=1 → lignes bordées │ (dans le cadre EXÉCUTION) ; sinon rendu plat (cmd 'winprep' isolée).
IN_BOX=""; BAR_PFX=""
box_top()  { printf '\n %s┌─ %s ─────────────────────────────────────────────%s\n' "$C_HK" "$1" "$C_R"; }
box_end()  { printf ' %s└──────────────────────────────────────────────────────────%s\n' "$C_HK" "$C_R"; }
box_step() { if [ -n "$IN_BOX" ]; then printf ' %s│%s  %s▸%s %s\n' "$C_HK" "$C_R" "$C_B" "$C_R" "$1"; else printf ' %s▸%s %s\n' "$C_B" "$C_R" "$1"; fi; }
box_ok()   { if [ -n "$IN_BOX" ]; then printf ' %s│%s      %s✓%s %s\n' "$C_HK" "$C_R" "$C_GR" "$C_R" "$1"; else printf '    %s✓%s %s\n' "$C_GR" "$C_R" "$1"; fi; }
box_info() { if [ -n "$IN_BOX" ]; then printf ' %s│%s      %s%s%s\n' "$C_HK" "$C_R" "$C_D" "$1" "$C_R"; else printf '    %s%s%s\n' "$C_D" "$1" "$C_R"; fi; }
box_warn() { if [ -n "$IN_BOX" ]; then printf ' %s│%s      %s⚠ %s%s\n' "$C_HK" "$C_R" "$C_YE" "$1" "$C_R"; else printf '    %s⚠ %s%s\n' "$C_YE" "$1" "$C_R"; fi; }

ecurl() { curl -sk --max-time 60 --retry 2 --retry-delay 5 -u "${ESXI_USER}:${PW}" "$@"; }  # retry DOUX (laisse hostd respirer)
vmx_get() { printf '%s\n' "$1" | grep -iE "^[[:space:]]*$2[[:space:]]*=" | head -1 | sed 's/.*=[[:space:]]*"//; s/".*//' | tr -d '\r'; }
os_family() { case "${1,,}" in *win*) echo windows;; *) echo linux;; esac; }
ostype_of() { local g="${1,,}"
  case "$g" in *win*) ;; *) echo l26; return;; esac          # non-Windows -> Linux
  case "$g" in
    *windows*11*|*win11*|*2025*|*2022*)                 echo win11;;
    *windows*10*|*win10*|*windows9*|*2019*|*2016*|*2012*) echo win10;;
    *2008*|*2003*|*windows7*|*windows8*|*vista*)        echo w2k8;;
    *) echo win10;;
  esac; }
# Assainit un nom VMware -> nom Proxmox valide ([a-zA-Z0-9-.]) : /, espaces, crochets... -> '-'
pmx_name() { echo "$1" | sed 's/[^a-zA-Z0-9.-]/-/g; s/-\+/-/g; s/^[.-]*//; s/[.-]*$//' | cut -c1-60; }
urldec() { printf '%b' "${1//%/\\x}"; }      # %20 -> espace, etc.
# Encode un CHEMIN de dossier pour l'API /folder d'ESXi : préserve les '/', encode espace + [ ] + % + #.
# (Sans ça, une VM dont le dossier contient des crochets — ex. « app-web [PROD] » — donne
#  une URL malformée → curl rc=3 → listing vide → VM « introuvable » à tort.)
urlenc_path() { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/\[/%5B/g' -e 's/\]/%5D/g' -e 's/#/%23/g'; }
# Construit l'index "basename_décodé<TAB>href" des fichiers d'un dossier
files_decoded() { local h; while IFS= read -r h; do [ -z "$h" ] && continue; printf '%s\t%s\n' "$(urldec "$(basename "${h%%\?*}")")" "$h"; done; }
# Résout un nom de fichier littéral -> href encodé (match exact, insensible à la casse)
resolve_href() { awk -F'\t' -v n="$1" 'tolower($1)==tolower(n){print $2; exit}'; }
export -f ecurl vmx_get os_family ostype_of pmx_name urldec files_decoded resolve_href

# --- Cartes réseau du VMX (préfère .address à .generatedAddress) ---
vmx_nics() {  # sortie: "<idx>\t<MAC>\t<networkName>" par carte
  local v; v=$(printf '%s\n' "$1" | tr -d '\r')
  local i mac net
  for i in $(printf '%s\n' "$v" | grep -oiE '^ethernet[0-9]+\.' | grep -oE '[0-9]+' | sort -un); do
    mac=$(printf '%s\n' "$v" | grep -iE "^ethernet${i}\.address[[:space:]]*=" | sed 's/.*"\(.*\)".*/\1/' | head -1)
    [ -z "$mac" ] && mac=$(printf '%s\n' "$v" | grep -iE "^ethernet${i}\.generatedAddress[[:space:]]*=" | sed 's/.*"\(.*\)".*/\1/' | head -1)
    [ -z "$mac" ] && continue
    net=$(printf '%s\n' "$v" | grep -iE "^ethernet${i}\.networkName[[:space:]]*=" | sed 's/.*"\(.*\)".*/\1/' | head -1)
    printf '%s\t%s\t%s\n' "$i" "$mac" "$net"
  done
}
export -f vmx_nics

# --- Disques déclarés dans le VMX (descripteurs .vmdk, hors cdrom/iso) ---
vmx_disks() { # $1=contenu vmx
  printf '%s\n' "$1" | grep -iE '^[[:space:]]*(scsi|sata|ide|nvme)[0-9]+:[0-9]+\.fileName' \
    | sed 's/.*=[[:space:]]*"//; s/".*//' | tr -d '\r' | grep -iE '\.vmdk$' | grep -viE '\.iso$'
}
export -f vmx_disks

# --- Pour un descripteur .vmdk (dans le dossier), renvoie : "TYPE<TAB>flatbasename<TAB>octets" ---
disk_info() { # $1=href descripteur  ($BASE prefixé)
  local desc; desc=$(ecurl "${BASE}$1")
  local ctype; ctype=$(printf '%s\n' "$desc" | grep -iE '^createType' | sed 's/.*"\(.*\)".*/\1/' | tr -d '\r')
  # extents : RW <sectors> <KIND> "flat"
  local sectors flat kind
  sectors=$(printf '%s\n' "$desc" | grep -iE '^(RW|RDONLY) [0-9]+' | awk '{s+=$2} END{print s+0}')
  flat=$(printf '%s\n' "$desc" | grep -iE '^(RW|RDONLY) [0-9]+' | head -1 | sed 's/.*"\(.*\)".*/\1/' | tr -d '\r')
  kind=$(printf '%s\n' "$desc" | grep -iE '^(RW|RDONLY) [0-9]+' | head -1 | awk '{print $3}')
  printf '%s\t%s\t%s\t%s\n' "${ctype:-$kind}" "$flat" "$(( sectors * 512 ))" "$kind"
}
export -f disk_info

# === Worker : traite UNE VM (utilisé en parallèle) ===========================
# entrée: "dsname<TAB>vmdir_href"   ; MODE=table -> ligne tableau ; MODE=index -> "name\tds\tvmdir"
vm_worker() {
  local line="$1" dsname vmh; dsname="${line%%$'\t'*}"; vmh="${line#*$'\t'}"
  local listing files vmxhref vmx name guest fam state snap
  listing=$(ecurl "${BASE}${vmh}")
  files=$(printf '%s\n' "$listing" | grep -oiE 'href="[^"]*"' | sed 's/href="//;s/"$//;s/&amp;/\&/g')
  vmxhref=$(printf '%s\n' "$files" | grep -iE '/[^/]+\.vmx\?' | grep -viE '\.vmxf|\.vmx\.lck' | head -1)
  [ -z "$vmxhref" ] && return
  vmx=$(ecurl "${BASE}${vmxhref}")
  name=$(vmx_get "$vmx" "displayName"); [ -z "$name" ] && name=$(printf '%s' "$vmh" | grep -oiE '/folder/[^?]+' | sed 's|/folder/||')
  if [ "${MODE:-table}" = "index" ]; then printf '%s\t%s\t%s\n' "$name" "$dsname" "$vmh"; return; fi
  guest=$(vmx_get "$vmx" "guestOS"); fam=$(os_family "$guest")
  if printf '%s\n' "$files" | grep -qiE '\.vmx\.lck|\.vswp'; then state="ON"; else state="OFF"; fi
  # snapshot ACTIF = le .vmx attache un delta -NNNNNN.vmdk (et non simple présence du fichier :
  # un descripteur -NNNNNN.vmdk orphelin -delta consolidé/supprimé par un logiciel de sauvegarde reste sinon un faux positif)
  if vmx_disks "$vmx" | grep -qiE '\-[0-9]{6}\.vmdk'; then snap="snap!"; else snap=""; fi
  # taille réelle via descripteurs déclarés dans le vmx (résolution sur noms décodés)
  local fdec; fdec=$(printf '%s\n' "$files" | files_decoded)
  local total=0 unresolved="" d dh info
  while IFS= read -r d; do
    [ -z "$d" ] && continue
    dh=$(printf '%s\n' "$fdec" | resolve_href "$(basename "$d")")
    if [ -z "$dh" ]; then unresolved="*"; continue; fi   # disque hors dossier (autre datastore) -> à vérifier
    info=$(disk_info "$dh"); total=$(( total + $(printf '%s' "$info" | cut -f3) ))
  done <<< "$(vmx_disks "$vmx")"
  local size_h; size_h=$(numfmt --to=iec --suffix=B "$total" 2>/dev/null); [ "$total" -eq 0 ] && size_h="?"
  local importable
  # Seuls les VRAIS blocages = NON. L'état ON et l'hôte ne bloquent PLUS : la source est éteinte
  # automatiquement (auto/opt-in) et l'import route vers le bon hôte ESXi.
  if [ "$total" -le 0 ]; then importable="NON (vide)"
  elif [ -n "$snap" ]; then importable="NON (snap!)"
  elif [ -n "$unresolved" ]; then importable="NON (disque*)"
  else importable="oui"; fi
  # VM sur un AUTRE hôte ESXi (datastore partagé) : importable quand même (bascule auto), juste signalé.
  if [ "$importable" = oui ] && [ -n "$LOCAL_INV_PATHS" ]; then
    local vpath; vpath=$(urldec "$(printf '%s' "$vmxhref" | sed 's|^.*/folder/||; s|?.*$||')")
    printf '%s\n' "$LOCAL_INV_PATHS" | grep -qxF -- "[$dsname] $vpath" || importable="oui (autre)"
  fi
  case "$name" in "$QUAR_PREFIX"*) importable="NON (migrée)";; esac   # source déjà migrée (préfixe QUAR_PREFIX)
  # 7e colonne (cachée) = href du dossier VM → permet un recheck d'état ciblé sans réindexer
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$fam" "$state" "${size_h}${unresolved}" "$dsname" "$importable" "$vmh"
}
export -f vm_worker

# --- Liste "dsname<TAB>vmdir_href" de toutes les VM (1 appel/datastore) ---
enumerate_pairs() {
  local ds_hrefs dsh dsname
  ds_hrefs=$(ecurl "${BASE}/folder?dcPath=${DCPATH}" | grep -oiE 'href="[^"]*dsName=[^"]*"' | sed 's/href="//;s/"$//;s/&amp;/\&/g')
  while IFS= read -r dsh; do
    [ -z "$dsh" ] && continue
    dsname=$(printf '%s' "$dsh" | grep -oiE 'dsName=[^&]*' | cut -d= -f2)
    ecurl "${BASE}${dsh}" | grep -oiE 'href="/folder/[^"?]+\?[^"]*"' | sed 's/href="//;s/"$//;s/&amp;/\&/g' | sort -u \
      | while IFS= read -r vmh; do [ -n "$vmh" ] && printf '%s\t%s\n' "$dsname" "$vmh"; done
  done <<< "$ds_hrefs"
}

# === list / search ===========================================================
print_header() { printf "%-34s %-8s %-7s %-9s %-22s %-14s %s\n" "NOM" "OS" "ETAT" "DISQUE" "DATASTORE" "IMPORTABLE" "MIGRATION"; printf '%.0s-' {1..112}; echo; }
build_rows()   { MODE=table enumerate_pairs | xargs -d '\n' -P "$PARALLEL_LIST" -I{} bash -c 'MODE=table vm_worker "$@"' _ {} | sort -u; }
# Index en UNION : chaque passe AJOUTE les VM capturées sans perdre les précédentes (hostd fragile
# => l'index complet se construit en 1-2 passes). Ne touche pas au cache si l'ESXi ne répond pas.
refresh_cache() {
  echo "(indexation de l'ESXi...)" >&2
  local tmp="${CACHE}.tmp"
  # inventaire LOCAL (1 fois) → permet à vm_worker de marquer « autre hôte » les VM des autres hôtes vues
  # via les datastores partagés. Vide si govc absent → pas de marquage (comportement inchangé).
  export LOCAL_INV_PATHS; LOCAL_INV_PATHS="$(local_inv_paths)"
  [ -n "$LOCAL_INV_PATHS" ] && echo "(inventaire local $ESXI_HOST : $(printf '%s\n' "$LOCAL_INV_PATHS" | grep -c .) VM)" >&2
  build_rows > "$tmp" 2>/dev/null
  if [ ! -s "$tmp" ]; then rm -f "$tmp"; echo "⚠ ESXi injoignable (hostd 503 ?) — cache conservé." >&2; return 1; fi
  # union (nouveau prioritaire) + dédup par nom+datastore
  { cat "$tmp"; [ -f "$CACHE" ] && cat "$CACHE"; } | awk -F'\t' 'NF{ if(!seen[$1 FS $5]++) print }' | sort > "${CACHE}.new"
  mv "${CACHE}.new" "$CACHE"; rm -f "$tmp"
  echo "(cache: $(wc -l <"$CACHE") VM)" >&2
}

# === recheck d'état d'UNE VM (1 seul appel ESXi, sans réindexer) ==============
# Relit .vmx.lck/.vswp + snapshots du dossier de CETTE VM, met à jour ETAT et
# IMPORTABLE dans le cache (en place). echo le nouvel état (ON/OFF) sur stdout.
# Renvoie 1 si VM absente, cache ancien (pas de href) ou ESXi injoignable.
recheck_state() {
  local name="$1"
  [ -s "$CACHE" ] || { echo "  Pas de cache — lance '$0 list' d'abord." >&2; return 1; }
  local row
  row=$(awk -F'\t' -v n="${name,,}" 'tolower($1)==n{print; exit}' "$CACHE")
  [ -z "$row" ] && row=$(awk -F'\t' -v n="${name,,}" 'index(tolower($1),n){print; exit}' "$CACHE")
  [ -z "$row" ] && { echo "  VM « $name » absente du cache." >&2; return 1; }
  local cname cfam cstate csize cds cimp cvmh
  IFS=$'\t' read -r cname cfam cstate csize cds cimp cvmh <<< "$row"
  [ -z "$cvmh" ] && { echo "  Cache ancien (sans href) — relance '$0 list' pour activer le recheck ciblé." >&2; return 1; }
  local listing files state snap unresolved
  listing=$(ecurl "${BASE}${cvmh}")
  [ -z "$listing" ] && { echo "  ESXi injoignable pour « $cname »." >&2; return 1; }
  files=$(printf '%s\n' "$listing" | grep -oiE 'href="[^"]*"' | sed 's/href="//;s/"$//;s/&amp;/\&/g')
  if printf '%s\n' "$files" | grep -qiE '\.vmx\.lck|\.vswp'; then state="ON"; else state="OFF"; fi
  # snapshot ACTIF = disque attaché par le .vmx (lit le .vmx, ignore descripteurs orphelins)
  local vmxhref vmx
  vmxhref=$(printf '%s\n' "$files" | grep -iE '/[^/]+\.vmx\?' | grep -viE '\.vmxf|\.vmx\.lck' | head -1)
  vmx=$(ecurl "${BASE}${vmxhref}")
  if vmx_disks "$vmx" | grep -qiE '\-[0-9]{6}\.vmdk'; then snap="snap!"; else snap=""; fi
  case "$csize" in *\*) unresolved="*";; *) unresolved="";; esac   # '*' = disque hors dossier (réutilise l'info disque du cache)
  local imp   # même logique que vm_worker : ON n'est plus un blocage (arrêt auto + routage auto)
  if [ "$csize" = "?" ]; then imp="NON (vide)"
  elif [ -n "$snap" ]; then imp="NON (snap!)"
  elif [ -n "$unresolved" ]; then imp="NON (disque*)"
  else imp="oui"; fi
  case "$cname" in "$QUAR_PREFIX"*) imp="NON (migrée)";; esac
  local newrow; newrow=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$cname" "$cfam" "$state" "$csize" "$cds" "$imp" "$cvmh")
  awk -F'\t' -v k1="$cname" -v k5="$cds" -v repl="$newrow" '
    ($1==k1 && $5==k5){ print repl; next } { print }' "$CACHE" > "${CACHE}.rc" && mv "${CACHE}.rc" "$CACHE"
  echo "$state"
}

# Met à jour (ou crée) la ligne de cache d'UNE VM avec un état FRAIS + href, quel que soit le format
# existant (corrige un cache périmé ou ancien sans href). Appelé à la fin d'un import réussi : la VM
# affiche aussitôt le bon état, et sa ligne acquiert le href → recheck ciblé fonctionnel ensuite.
cache_upsert() { # $1=name $2=fam $3=state $4=size $5=ds $6=importable $7=vmh
  [ -s "$CACHE" ] || return 0
  local repl; repl=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" "$5" "$6" "$7")
  awk -F'\t' -v k1="$1" -v k5="$5" -v repl="$repl" '
    ($1==k1 && $5==k5){ print repl; f=1; next } { print }
    END{ if(!f) print repl }' "$CACHE" > "${CACHE}.up" 2>/dev/null && mv "${CACHE}.up" "$CACHE" 2>/dev/null
  return 0
}

# Éteint PROPREMENT la VM source (ShutdownGuest via VMware Tools), attend l'arrêt complet.
# $1 = nom d'inventaire (displayName). Retour 0 = éteinte, 1 = abandon (jamais d'arrêt FORCÉ).
quar_poweroff() {
  local name="$1" esc; esc=$(govc_esc "$name")
  box_step "Arrêt propre de la source « $name » (ShutdownGuest)…"
  if ! govc vm.power -s=true "$esc" >/dev/null 2>&1; then   # vm.power : VM en argument POSITIONNEL (pas de -vm, contrairement à device.*)
    box_warn "ShutdownGuest refusé (VMware Tools absent/injoignable côté source). On NE force PAS."; return 1
  fi
  local t=0
  while [ "$t" -lt "$SHUTDOWN_TIMEOUT" ]; do
    [ "$(govc object.collect -s "vm/$esc" runtime.powerState 2>/dev/null)" = poweredOff ] \
      && { box_ok "Source éteinte proprement."; return 0; }
    sleep 10; t=$((t+10))
  done
  box_warn "Toujours allumée après ${SHUTDOWN_TIMEOUT}s — arrêt non confirmé. On NE force PAS."; return 1
}

# Met la source en QUARANTAINE après migration validée : coupe la/les carte(s) réseau + préfixe le nom
# (= marqueur "migrée", anti-conflit IP/MAC si rallumage accidentel). NON bloquant : un échec laisse la
# source ÉTEINTE = sûre, l'opérateur finit à la main. Ne touche aucun .vmdk → tout est réversible.
# $1 = displayName source (sans préfixe).
quar_source() {
  local name="$1"
  [ "$HAVE_GOVC" = 1 ] || { box_warn "govc absent : coupe la carte + renomme « ${QUAR_PREFIX}${name} » à la main (vSphere)."; return 0; }
  case "$name" in "$QUAR_PREFIX"*) box_info "Source déjà préfixée « $QUAR_PREFIX » — quarantaine ignorée."; return 0;; esac
  local esc nic; esc=$(govc_esc "$name")
  # 1) couper la/les carte(s) — réversible (govc device.connect), ne touche aucune donnée disque
  for nic in $(govc device.ls -vm "$esc" 2>/dev/null | awk '/ethernet-/{print $1}'); do
    govc_try device.disconnect -vm "$esc" "$nic" >/dev/null 2>&1
    if govc device.info -vm "$esc" "$nic" 2>/dev/null | grep -qiE 'start connected:[[:space:]]*true'; then
      box_warn "« $nic » coupée à chaud mais « Connect at power on » reste coché → décocher dans vSphere."
    else box_ok "Carte « $nic » coupée (source, y compris au boot)."; fi
  done
  # 2) renommer la source → marqueur de migration (propagé jusque dans le .vmx → vu par 'list')
  if govc_try object.rename "/${DCPATH}/vm/${esc}" "${QUAR_PREFIX}${name}" >/dev/null 2>&1; then
    box_ok "Source renommée « ${QUAR_PREFIX}${name} » (marquée migrée côté ESXi)."
  else
    box_warn "Renommage « ${QUAR_PREFIX}${name} » échoué (hostd ?) — à faire à la main."
  fi
}

# === recherche CIBLÉE sur l'ESXi d'une VM absente du cache ====================
# Énumère les dossiers (1 appel/datastore, léger : pas de lecture vmx), ne traite
# à fond (vm_worker) que ceux dont le NOM DE DOSSIER matche le motif, et AJOUTE
# les lignes trouvées au cache. echo les lignes TSV trouvées. Renvoie 1 si rien.
# Recherche par DISPLAYNAME dans l'inventaire govc de TOUS les hôtes (≠ nom de dossier). Le datastore étant
# partagé, on lit ensuite le vmx via le navigateur de l'hôte courant. Sortie : pairs "dsname<TAB>vmh".
lookup_govc() { # $1=motif
  local pat="$1" hn hip pw nm esc vmpath ds folder enc
  while read -r hn hip; do
    pw="/etc/pve/priv/storage/${hn}.pw"; [ -f "$pw" ] || continue
    while IFS= read -r nm; do
      [ -z "$nm" ] && continue
      esc=$(printf '%s' "$nm" | sed 's/[][]/\\&/g')
      vmpath=$(GOVC_URL="https://$hip" GOVC_USERNAME="$ESXI_USER" GOVC_PASSWORD="$(cat "$pw")" GOVC_INSECURE=1 \
               GOVC_DATACENTER=ha-datacenter GOVC_PERSIST_SESSION=false command govc object.collect -s "vm/$esc" config.files.vmPathName 2>/dev/null)
      [ -z "$vmpath" ] && continue                      # ex: "[datastore1] dossier/fichier.vmx"
      ds=$(printf '%s' "$vmpath" | sed 's/^\[//; s/\].*//')
      folder=$(printf '%s' "$vmpath" | sed 's/^\[[^]]*\] //; s|/[^/]*$||')
      enc=$(urlenc_path "$folder")
      printf '%s\t/folder/%s?dcPath=%s&dsName=%s\n' "$ds" "$enc" "$DCPATH" "$ds"
    done < <(GOVC_URL="https://$hip" GOVC_USERNAME="$ESXI_USER" GOVC_PASSWORD="$(cat "$pw")" GOVC_INSECURE=1 \
             GOVC_DATACENTER=ha-datacenter GOVC_PERSIST_SESSION=false command govc find / -type m 2>/dev/null | sed 's|.*/vm/||' | grep -iF -- "$pat")
  done < <(esxi_hosts)
}

lookup_esxi() {
  local pat="$1"; [ -z "$pat" ] && return 1
  echo "  ${C_D}→ complément par NOM via l'inventaire (tous hôtes) pour « $pat »…${C_R}" >&2
  # govc UNIQUEMENT (inventaire des hôtes = léger). Pas d'enumerate_pairs ici : énumérer tous les datastores
  # à chaque recherche martèle hostd. Un vrai orphelin hors inventaire se récupère via 'list'/menu « 2 » (réindex).
  local hits=""
  [ "$HAVE_GOVC" = 1 ] && hits=$(lookup_govc "$pat")
  [ -z "$hits" ] && { return 1; }   # silencieux : appelé en complément à chaque recherche
  hits=$(printf '%s\n' "$hits" | sort -u)
  local nh; nh=$(printf '%s\n' "$hits" | grep -c .)
  if [ "$nh" -gt 20 ]; then   # garde-fou : motif trop large → ne pas lire 50 vmx (protège hostd)
    echo "  ${C_YE}⚠ « $pat » correspond à $nh VM — motif trop large, affine (lecture limitée aux 20 premières).${C_R}" >&2
    hits=$(printf '%s\n' "$hits" | head -20)
  fi
  local rows
  rows=$(printf '%s\n' "$hits" | xargs -d '\n' -P "$PARALLEL_LIST" -I{} bash -c 'MODE=table vm_worker "$@"' _ {} 2>/dev/null | sort -u)
  [ -z "$rows" ] && { return 1; }
  # union dans le cache (nouvelles lignes prioritaires, dédup nom+datastore)
  { printf '%s\n' "$rows"; [ -f "$CACHE" ] && cat "$CACHE"; } \
    | awk -F'\t' 'NF{ if(!seen[$1 FS $5]++) print }' | sort > "${CACHE}.new" && mv "${CACHE}.new" "$CACHE"
  echo "  ${C_GR}✓ $(printf '%s\n' "$rows" | grep -c .) VM ajoutée(s) au cache.${C_R}" >&2
  printf '%s\n' "$rows"
}

# extrait le 1er motif non-option de la liste d'arguments (pour le repli ESXi)
_bare_pat() { local a; for a in "$@"; do case "$a" in --*) ;; *) printf '%s' "$a"; return;; esac; done; }

# Si le jeu de résultats est PETIT (recherche d'une VM précise), rafraîchit leur
# état EN DIRECT avant affichage (1 appel ESXi/VM, instantané). Au-delà du seuil
# (listing large) → pas de recheck (on garde le cache). echo les lignes à jour.
AUTO_RECHECK_MAX=5
auto_recheck_rows() {   # $1=rows(TSV) ; $2.. = arguments de filtre d'origine
  local rows="$1"; shift
  local n; n=$(printf '%s\n' "$rows" | grep -c .)
  if [ "$n" -ge 1 ] && [ "$n" -le "$AUTO_RECHECK_MAX" ]; then
    local nm
    while IFS= read -r nm; do [ -n "$nm" ] && recheck_state "$nm" >/dev/null 2>&1; done < <(printf '%s\n' "$rows" | cut -f1)
    rows=$(filter_rows "$@")
  fi
  printf '%s' "$rows"
}

# commande "state <nom>" : recheck ciblé + affichage avant/après
state_vm() {
  local name="$1"; [ -z "$name" ] && { echo "Usage: $0 state <nom-ou-motif>"; return 1; }
  local before after
  before=$(awk -F'\t' -v n="${name,,}" 'tolower($1)==n{print $3; exit} index(tolower($1),n){r=$3} END{if(r)print r}' "$CACHE" 2>/dev/null)
  [ -z "$before" ] && lookup_esxi "$name" >/dev/null   # absente du cache → repli ESXi ciblé
  echo "  → recheck d'état de « $name » (1 appel ESXi)…"
  after=$(recheck_state "$name") || return 1
  local arrow="="; [ -n "$before" ] && [ "$before" != "$after" ] && arrow="≠"
  printf "  %s : %s %s %s\n" "$name" "${before:-?}" "$arrow" "$after"
  print_header
  awk -F'\t' -v n="${name,,}" 'tolower($1)==n||index(tolower($1),n)' "$CACHE" | decorate
}

# Noms de VM Proxmox (cluster, via pmxcfs partagé) + registre, en minuscules
pmx_names_lc() { grep -hs '^name:' /etc/pve/nodes/*/qemu-server/*.conf 2>/dev/null | sed 's/^name:[[:space:]]*//' | tr -d '\r' | tr 'A-Z' 'a-z' | sort -u; }
migrated_lc()  { [ -f "$MIGRATED_LOG" ] && tr 'A-Z' 'a-z' < "$MIGRATED_LOG" | sort -u; }

# lit des lignes TSV (6 champs), ajoute le tag vert "MigrateOK" si la VM est déjà migrée
decorate() {
  local pmx reg; pmx=$(pmx_names_lc); reg=$(migrated_lc)
  awk -F'\t' -v pmx="$pmx" -v reg="$reg" -v pfx="$QUAR_PREFIX" '
    function sani(s){ gsub(/[^a-zA-Z0-9.-]/,"-",s); gsub(/-+/,"-",s); sub(/^[-.]+/,"",s); sub(/[-.]+$/,"",s); return tolower(s) }
    BEGIN{ n=split(pmx,A,"\n"); for(i=1;i<=n;i++) if(A[i]!="") P[A[i]]=1;
           m=split(reg,B,"\n"); for(i=1;i<=m;i++) if(B[i]!="") R[B[i]]=1 }
    { mig=((tolower($1) in R) || (sani($1) in P) || (pfx!="" && substr($1,1,length(pfx))==pfx));
      tag = mig ? "\033[1;42;30m MigrateOK \033[0m" : "\033[2m—\033[0m";
      printf "%-34.34s %-8s %-7s %-9s %-22.22s %-14s %s\n",$1,$2,$3,$4,$5,$6,tag }'
}

list_vms() {
  refresh_cache
  print_header
  [ -s "$CACHE" ] && decorate < "$CACHE"
  echo
  echo "→ Importable = disque(s) OK, sans snapshot actif. L'état ON et l'hôte sont gérés AUTO (arrêt propre + bascule vers le bon hôte)."
  echo "  ${C_D}'oui (autre)' = sur un autre ESXi (bascule auto). NON = bloquant réel : (snap!) snapshot · (disque*) hors dossier/RDM · (vide) sans disque · (migrée).${C_R}"
  printf '→ \033[1;42;30m MigrateOK \033[0m = déjà migré sur Proxmox (même nom ou import enregistré).\n'
  echo "→ Recherche : $0 search <motif> [--importable --linux --windows --on --off --todo --done --ds=<nom> --refresh]"
}

# filtre le cache -> lignes TSV (motif + --importable/--linux/--windows/--on/--off/--todo/--done/--ds=)
filter_rows() {
  local pat="" FIMP="" FOS="" FST="" FDS="" FMIG="" a
  # shellcheck disable=SC1010  # « --done) » est un motif de case, pas le mot-clé done
  for a in "$@"; do case "$a" in
    --importable) FIMP=1 ;; --linux) FOS=linux ;; --windows) FOS=windows ;;
    --on) FST=ON ;; --off) FST=OFF ;; --todo) FMIG=todo ;; --done) FMIG=done ;;
    --ds=*) FDS="${a#--ds=}" ;; --refresh|--*) ;; *) pat="$a" ;;
  esac; done
  local rows; rows=$(awk -F'\t' -v p="${pat,,}" -v imp="$FIMP" -v os="$FOS" -v st="$FST" -v ds="$FDS" '
    { row=tolower($1 FS $2 FS $5) }
    p!=""   && index(row,p)==0                    { next }
    imp!="" && $6!="oui"                          { next }
    os!=""  && $2!=os                             { next }
    st!=""  && $3!=st                             { next }
    ds!=""  && index(tolower($5),tolower(ds))==0  { next }
    { print }' "$CACHE")
  if [ -n "$FMIG" ]; then
    local pmx reg; pmx=$(pmx_names_lc); reg=$(migrated_lc)
    rows=$(printf '%s\n' "$rows" | awk -F'\t' -v pmx="$pmx" -v reg="$reg" -v want="$FMIG" '
      function sani(s){ gsub(/[^a-zA-Z0-9.-]/,"-",s); gsub(/-+/,"-",s); sub(/^[-.]+/,"",s); sub(/[-.]+$/,"",s); return tolower(s) }
      BEGIN{ n=split(pmx,A,"\n"); for(i=1;i<=n;i++) if(A[i]!="")P[A[i]]=1; m=split(reg,B,"\n"); for(i=1;i<=m;i++) if(B[i]!="")R[B[i]]=1 }
      NF{ mig=((tolower($1) in R)||(sani($1) in P)); if((want=="done")==mig) print }')
  fi
  [ -n "$rows" ] && printf '%s\n' "$rows"
}

search_vms() {
  { [ ! -s "$CACHE" ] || [[ " $* " == *" --refresh "* ]]; } && refresh_cache
  [ ! -s "$CACHE" ] && { echo "Aucun cache — lance '$0 list' quand l'ESXi répond."; return 1; }
  local rows pat; pat=$(_bare_pat "$@")
  # motif donné → on COMPLÈTE toujours via l'inventaire govc (VM absentes du cache + lignes périmées), tous hôtes.
  # (vide = tout → on n'interroge pas l'ESXi, on montre le cache tel quel)
  [ -n "$pat" ] && [ "$HAVE_GOVC" = 1 ] && lookup_esxi "$pat" >/dev/null
  rows=$(filter_rows "$@")
  rows=$(auto_recheck_rows "$rows" "$@")       # ≤5 résultats → état rafraîchi en direct
  print_header
  [ -n "$rows" ] && printf '%s\n' "$rows" | decorate
  echo
  local n; n=$(printf '%s\n' "$rows" | grep -c .)
  if [ "$n" -ge 1 ] && [ "$n" -le "$AUTO_RECHECK_MAX" ]; then
    printf "→ %d résultat(s)  ·  ${C_D}état rafraîchi en direct${C_R}  ·  --refresh pour tout réindexer\n" "$n"
  else
    printf "→ %d résultat(s)  ·  --refresh pour réindexer l'ESXi\n" "$n"
  fi
}

# affiche les résultats NUMÉROTÉS et propose d'en importer un (guidage opérateur)
pick_and_import() {
  [ -s "$CACHE" ] || refresh_cache
  [ ! -s "$CACHE" ] && { echo "  Pas de cache disponible."; return; }
  local rows num pat; pat=$(_bare_pat "$@")
  # motif donné → compléter via l'inventaire govc (VM absentes du cache + lignes périmées), tous hôtes — 1 seule fois
  [ -n "$pat" ] && [ "$HAVE_GOVC" = 1 ] && lookup_esxi "$pat" >/dev/null
  while true; do
    rows=$(filter_rows "$@")
    [ -z "$rows" ] && { echo "  Aucun résultat pour ces critères."; return; }
    rows=$(auto_recheck_rows "$rows" "$@")     # ≤5 résultats → état rafraîchi en direct
    local -a NAMES=(); mapfile -t NAMES < <(printf '%s\n' "$rows" | cut -f1)
    echo "   N° │ NOM                              OS       ETAT    DISQUE    DATASTORE              IMPORTABLE     MIGRATION"
    printf '%s\n' "$rows" | decorate | nl -ba -w4 -s' │ '
    echo
    echo "  ${C_D}rN = rafraîchir la ligne N · Entrée = nouvelle recherche · q = quitter${C_R}"
    read -r -p "  → Numéro de la VM à importer (rN · q=quitter) : " num
    case "$num" in [qQ]) echo "  À bientôt."; exit 0 ;; esac
    if [[ "$num" =~ ^[rR][0-9]+$ ]]; then            # recheck d'état ciblé de la ligne N
      local i="${num#[rR]}"
      [ -n "${NAMES[$((i-1))]:-}" ] && recheck_state "${NAMES[$((i-1))]}" >/dev/null
      continue
    fi
    if [[ "$num" =~ ^[0-9]+$ ]] && [ -n "${NAMES[$((num-1))]:-}" ]; then
      recheck_state "${NAMES[$((num-1))]}" >/dev/null 2>&1   # état frais juste avant l'import
      # passe par le dispatch 'import' (auto-détection de l'hôte propriétaire) : la VM peut être sur un autre hôte ESXi.
      # env -u ESXI_HOST/PW_FILE : le menu les EXPORTE → sans ça l'enfant en hériterait et croirait l'hôte « forcé »
      # (USER_SET_HOST=1) → l'auto-détection serait court-circuitée. On les retire pour forcer la re-détection.
      # exec DANS le sous-shell → seul le sous-shell est remplacé ; le menu survit après l'import.
      ( exec env -u ESXI_HOST -u PW_FILE "$0" import "${NAMES[$((num-1))]}" )
    else
      echo "  Retour au menu."
    fi
    return
  done
}

# === menu interactif =========================================================
menu_vms() {
  local hosts; hosts=$(esxi_hosts 2>/dev/null | awk '{printf "%s%s", sep, $1; sep=" · "}')
  printf '\n  %s════════════════════════════════════════════════════════════%s\n' "$C_HK" "$C_R"
  printf   '  %s   ESXi  →  Proxmox      ·      Migration assistée%s\n' "$C_HK$C_B" "$C_R"
  printf   '  %s════════════════════════════════════════════════════════════%s\n' "$C_HK" "$C_R"
  printf   '  %sHôtes : %s%s   ·   stockage équilibré auto   ·   HA=$HA_DEFAULT%s\n' "$C_D" "${hosts:-$ESXI_HOST}" "" "$C_R"
  printf   '  %sTape le nom (ou un motif) de la VM — l'\''hôte est trouvé automatiquement.%s\n' "$C_D" "$C_R"
  local line
  while true; do
    echo
    read -r -p "$(printf '  %s🔍 VM à migrer%s  %s(motif · filtres --linux/--windows/… · Entrée=tout · q=quitter)%s : ' "$C_B$C_GR" "$C_R" "$C_D" "$C_R")" line
    case "$line" in
      q|Q) echo "  À bientôt."; break ;;
      *)   pick_and_import $line ;;     # vide = tout ; sinon motif + filtres éventuels
    esac
  done
}

# barre de progression : $1=octets faits  $2=total  $3=info (débit/état)
_bar() {
  local d="$1" t="$2" w=38 pct fill i bar=""
  [ "$t" -le 0 ] && t=1
  pct=$(( d*100/t )); [ "$pct" -gt 100 ] && pct=100
  fill=$(( pct*w/100 ))
  for ((i=0;i<w;i++)); do [ "$i" -lt "$fill" ] && bar+="#" || bar+="."; done
  printf '\r%s    [%s] %3d%%  %s/%s  %s        ' "$BAR_PFX" "$bar" "$pct" \
    "$(numfmt --to=iec --suffix=B "$d" 2>/dev/null)" "$(numfmt --to=iec --suffix=B "$t" 2>/dev/null)" "$3"
}

# formatage compact d'une durée en secondes : "m:ss" ou "Hhmm" au-delà d'une heure
_hms() { local s=${1:-0} h m; h=$((s/3600)); m=$(((s%3600)/60)); if [ "$h" -gt 0 ]; then printf '%dh%02d' "$h" "$m"; else printf '%d:%02d' "$m" $((s%60)); fi; }

# barre basée sur un POURCENTAGE explicite (progression réelle qemu-img -p), + octets écrits + débit + temps/ETA
_barp() { # $1=pct(0-100)  $2=octets écrits (du qcow2)  $3=débit / "terminé"  $4=temps (écoulé · ETA)
  local pct=${1:-0} w=38 fill i bar=""
  [ "$pct" -gt 100 ] && pct=100
  fill=$(( pct*w/100 ))
  for ((i=0;i<w;i++)); do [ "$i" -lt "$fill" ] && bar+="#" || bar+="."; done
  printf '\r%s    [%s] %3d%%  %s écrits  %s  %s        ' "$BAR_PFX" "$bar" "$pct" \
    "$(numfmt --to=iec --suffix=B "$2" 2>/dev/null)" "$3" "${4:-}"
}

# montage NFS LECTURE SEULE d'un datastore mappé -> imprime le point de montage (rien = échec)
nfs_mount() {
  local ds="$1"; local src="${NFSMAP[$ds]:-}"; [ -z "$src" ] && return 1
  # Valeur commençant par « / » = chemin LOCAL déjà monté par l'opérateur sur ce nœud (ex. LUN VMFS iSCSI/FC
  # montée en lecture seule avec vmfs6-fuse) : on ne monte rien, on vérifie juste qu'il existe.
  case "$src" in /*) [ -d "$src" ] && { echo "$src"; return 0; }; return 1;; esac
  local mp="/mnt/.nfsimport-${ds//[^a-zA-Z0-9]/_}"
  mkdir -p "$mp"
  mountpoint -q "$mp" && { echo "$mp"; return 0; }
  if timeout 25 mount -t nfs -o "$NFS_MOUNTOPTS" "$src" "$mp" 2>/dev/null; then echo "$mp"; return 0; fi
  rmdir "$mp" 2>/dev/null; return 1
}
# ne démonte QUE nos propres montages (/mnt/.nfsimport-*) — jamais un chemin local fourni par l'opérateur
nfs_umount() { case "${1:-}" in /mnt/.nfsimport-*) umount "$1" 2>/dev/null; rmdir "$1" 2>/dev/null;; esac; }

# Téléchargement HTTPS MONO-flux d'un extent -flat via le navigateur de datastore d'ESXi (hostd).
# Volontairement UNE seule connexion : le multi-flux saturait hostd et bloquait l'administration ESXi.
# Écriture creuse (dd conv=sparse) : les blocs de zéros ne consomment pas de place. Pas de --retry curl : dans un
# pipe, une reprise réémettrait le flux depuis le début et décalerait l'image → échec franc préféré. $1=href $2=sortie $3=octets
https_download() {
  local href="$1" out="$2" size="$3" prog rc t0=$SECONDS d el rate
  prog=$(mktemp); truncate -s "$size" "$out" || return 1
  local -a lim=(); [ -n "$HTTPS_LIMIT_RATE" ] && lim=(--limit-rate "$HTTPS_LIMIT_RATE")
  ( curl -sk -u "${ESXI_USER}:${PW}" --speed-limit 1048576 --speed-time 120 "${lim[@]}" "${BASE}${href}" \
      | dd of="$out" bs=1M conv=notrunc,sparse iflag=fullblock status=progress ) 2>"$prog" &
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    d=$(tr '\r' '\n' <"$prog" 2>/dev/null | grep -E '^[0-9]+ ' | tail -1 | awk '{print $1+0}')
    el=$(( SECONDS - t0 )); [ "$el" -le 0 ] && el=1; rate=$(( ${d:-0} / el ))
    _bar "${d:-0}" "$size" "$(numfmt --to=iec --suffix=B/s "$rate" 2>/dev/null) · ⏱ $(_hms "$el")"
    sleep 2
  done
  wait "$pid"; rc=$?
  d=$(tr '\r' '\n' <"$prog" 2>/dev/null | grep -E '^[0-9]+ ' | tail -1 | awk '{print $1+0}')
  rm -f "$prog"
  if [ "$rc" -ne 0 ] || [ "${d:-0}" -lt "$size" ]; then echo; box_warn "téléchargement incomplet (${d:-0}/${size} octets, code $rc)"; return 1; fi
  _bar "$size" "$size" "terminé · ⏱ $(_hms $((SECONDS-t0)))"; echo
}

# conversion NFS(RO) → qcow2/raw parallélisée, AVEC barre de progression + débit
nfs_convert() { # $1=src  $2=dest  $3=octets virtuels  $4=format source (raw|vmdk)  $5=format cible (qcow2|raw)
  local prog="/tmp/.qiconv.$$" err="/tmp/.qierr.$$"
  # -p : progression RÉELLE basée sur les secteurs source traités (et NON la taille du qcow2, qui n'augmente que
  # pour les données non-nulles → un disque thin paraît « figé » à ~50% le temps de scanner la queue de zéros).
  qemu-img convert -p -W -m 16 -f "${4:-vmdk}" -O "${5:-qcow2}" "$1" "$2" >"$prog" 2>"$err" &
  local pid=$! prev=0 prevt=$SECONDS start=$SECONDS cur now rate=0 pct=0 el eta tinfo
  while kill -0 "$pid" 2>/dev/null; do
    pct=$(tr '\r' '\n' < "$prog" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+/100%' | tail -1 | cut -d. -f1); pct=${pct:-0}
    cur=$(du -B1 "$2" 2>/dev/null | cut -f1); cur=${cur:-0}
    now=$SECONDS; if [ $((now-prevt)) -ge 2 ]; then rate=$(( (cur-prev)/(now-prevt) )); prev=$cur; prevt=$now; fi
    el=$((SECONDS-start))
    if [ "$pct" -gt 0 ] && [ "$pct" -lt 100 ]; then eta=$(( el*(100-pct)/pct )); tinfo="⏱ $(_hms "$el") · ETA $(_hms "$eta")"; else tinfo="⏱ $(_hms "$el")"; fi
    _barp "$pct" "$cur" "$(numfmt --to=iec --suffix=B/s "$rate" 2>/dev/null)" "$tinfo"
    sleep 1
  done
  wait "$pid"; local rc=$?
  cur=$(du -B1 "$2" 2>/dev/null | cut -f1); cur=${cur:-0}
  _barp 100 "$cur" "terminé" "⏱ $(_hms $((SECONDS-start)))"; echo
  [ "$rc" -ne 0 ] && cat "$err" >&2; rm -f "$prog" "$err"; return $rc
}

# guide des actions à faire DANS la VM après migration (commandes prêtes à copier/coller)
post_guide() { # $1=vmid  $2=fam  $3=WIN_PREP  $4=nb_cartes
  local id="$1" fam="$2" nnic="${4:-1}"
  echo
  echo "${C_HK}╶─ POST-MIGRATION (dans la VM) ─────────────────────────────╴${C_R}"
  if [ "$fam" = windows ]; then
    if [ "${3:-0}" = 1 ]; then
      echo " ${C_GR}Windows : pilotes VirtIO injectés HORS-LIGNE par virt-v2v${C_R} → ${C_CY}boot virtio-scsi direct${C_R} (vioscsi boot-start),"
      echo "   ${C_CY}NetKVM${C_R} (réseau) + ${C_CY}qemu-guest-agent${C_R} installés au 1er boot. La VM démarre et l'agent répond en ~90 s, sans intervention."
      echo " ${C_YE}⚠ La VM va REBOOTER PLUSIEURS FOIS (4-5), c'est NORMAL${C_R} : Windows installe ses pilotes (vioscsi, chipset, réseau…) un par un."
      echo "   ${C_YE}Attendre la FIN DE TOUS LES CYCLES de redémarrage avant de valider la migration.${C_R}"
      echo "   Le ${C_CY}firstboot${C_R} (post-traitement, sans install pilote) : ré-applique l'${C_CY}IP statique${C_R}, purge les cartes fantômes, retire ${C_CY}VMware Tools${C_R}, ReTrim. Journal : ${C_CY}C:\\temp\\esxi-import-win.log${C_R}"
      echo " ${C_D}Si l'AV bloque le firstboot, l'agent reste up (qemu-ga, injecté par virt-v2v) → l'IP peut être reposée depuis l'hôte. Manuel : ${C_CY}powershell -ExecutionPolicy Bypass -File C:\\temp\\esxi-import-winprep.ps1${C_R}"
      echo " ${C_B}Vérifs${C_R} : ${C_CY}$0 check ${id}${C_R} (agent + IP) · pas de bascule à faire (déjà virtio-scsi)."
      [ "${nnic:-1}" -gt 1 ] && echo " ${C_YE}Multi-cartes (${nnic}) :${C_R} l'IP auto ne vaut que pour 1 carte → assigne chaque IP à sa carte : ${C_CY}$0 winnet ${id}${C_R}"
    else
      echo " ${C_YE}Windows : prépa désactivée${C_R} (GUEST_PREP=0 ou ISO virtio-win absente) → pilotes VirtIO à injecter à la main (virt-v2v ou ISO)."
    fi
  elif [ "${GUEST_PREP:-0}" = 1 ]; then
    echo " ${C_GR}Préparation AUTO au 1er boot${C_R} : remap cartes réseau + retrait VMware Tools + fstrim,"
    echo "   ${C_GR}puis 1 redémarrage auto${C_R} (monte la carte) ; l'agent qemu/acpid s'installe juste après (réseau online)."
    echo "   Compter ~2-3 min ; « Guest Agent not running » au tout début = normal, se résout après le reboot auto."
    echo " ${C_B}Vérifs${C_R} : ${C_CY}qm agent ${id} ping${C_R} répond · l'IP apparaît dans le Summary · log : ${C_CY}/var/log/esxi-import-firstboot.log${C_R}"
    [ "${nnic:-1}" -gt 1 ] && echo " ${C_YE}Multi-cartes (${nnic}) :${C_R} le remap réseau se fait ${C_YE}PAR ORDRE${C_R} (pas par MAC) → ${C_YE}vérifier que chaque IP est sur la bonne carte/VLAN${C_R} (MAC dans ${C_CY}/var/log/esxi-import-firstboot.log${C_R} ; cf. ${C_CY}ip -br link${C_R})."
    echo " ${C_D}Secours :${C_R}"
    echo "   • Réseau (si remap auto KO) : adapter le nom de carte (interfaces/netplan/ifcfg, cf. ${C_CY}ip -br link${C_R} ; sauvegardes ${C_CY}*.esxi-import.bak${C_R})"
    echo "   • Outils : ${C_CY}apt/dnf/zypper install qemu-guest-agent acpid${C_R}  ·  Espace : ${C_CY}fstrim -av${C_R}"
  else
    echo " ${C_YE}À faire à la main${C_R} (prép auto désactivée) :"
    echo "   • Réseau : changer le nom de la carte dans ${C_CY}/etc/network/interfaces${C_R} (ancien→nouveau, cf. ${C_CY}ip -br link${C_R}), puis ${C_CY}systemctl restart networking${C_R}"
    echo "   • Outils : ${C_CY}apt -y remove open-vm-tools${C_R} ; ${C_CY}apt -y install qemu-guest-agent acpid${C_R}"
    echo "   • Espace : ${C_CY}fstrim -av${C_R}"
  fi
  echo "${C_HK}╶───────────────────────────────────────────────────────────╴${C_R}"
}

# Pré-télécharge HORS-LIGNE les .deb de qemu-guest-agent (+ acpid + deps directes MANQUANTES) ADAPTÉS à la distrib
# INVITÉE (codename lu dans l'invité), dans <outdir>/esxi-import-debs. But : agent installable sans Internet
# dans l'invité (c'est l'HÔTE Proxmox qui télécharge). NB : l'HÔTE peut être en trixie alors que l'invité est bookworm → on NE PEUT PAS utiliser apt-get
# download local ; on tire les .deb du pool de la suite de l'invité. Best-effort, Debian/Ubuntu seulement, ne casse
# jamais l'import. Renvoie 0 si ≥1 .deb stagé. $1=outdir  $2..=disques.
linux_stage_agent_debs() {
  local out="$1"; shift
  command -v curl >/dev/null 2>&1 && command -v guestfish >/dev/null 2>&1 || return 1
  local -a a=(); local d; for d in "$@"; do [ -f "$d" ] && a+=(-a "$d"); done
  [ "${#a[@]}" -eq 0 ] && return 1
  local osr statusf; osr=$(mktemp); statusf=$(mktemp)
  guestfish --ro "${a[@]}" -i > "$osr" 2>/dev/null <<GF
cat /etc/os-release
download /var/lib/dpkg/status $statusf
GF
  local id codename installed
  id=$(sed -n 's/^ID=//p' "$osr" | tr -d '"' | head -1)
  codename=$(sed -n 's/^VERSION_CODENAME=//p' "$osr" | tr -d '"' | head -1)
  installed=$(awk '/^Package: /{print $2}' "$statusf" 2>/dev/null)
  rm -f "$osr" "$statusf"
  # garde-fous : sans codename (suite inconnue) ou sans liste installée (download KO) → on s'abstient
  # (sinon on risquerait de tirer/poser libc6 & co). Le repli apt-au-firstboot prend alors le relais.
  [ -n "$codename" ] && [ -n "$installed" ] || return 1
  local base sec suites secsuite comps="main"
  case "$id" in
    debian) base="http://deb.debian.org/debian"; sec="http://security.debian.org/debian-security"
            suites="$codename $codename-updates"; secsuite="$codename-security" ;;
    ubuntu) base="http://archive.ubuntu.com/ubuntu"; sec="http://security.ubuntu.com/ubuntu"; comps="main universe"
            suites="$codename $codename-updates"; secsuite="$codename-security" ;;
    *) return 1 ;;
  esac
  # index Packages (amd64) de toutes les suites concaténés (Debian : main ; Ubuntu : qemu-guest-agent est dans universe)
  local pkgs; pkgs=$(mktemp); local s c
  for c in $comps; do
    for s in $suites; do curl -fsSL --max-time 30 "$base/dists/$s/$c/binary-amd64/Packages.gz" 2>/dev/null | gzip -dc 2>/dev/null >>"$pkgs"; done
    curl -fsSL --max-time 30 "$sec/dists/$secsuite/$c/binary-amd64/Packages.gz" 2>/dev/null | gzip -dc 2>/dev/null >>"$pkgs"
  done
  [ -s "$pkgs" ] || { rm -f "$pkgs"; return 1; }
  _deb_field() { awk -v p="$1" -v f="$2" 'BEGIN{RS="";FS="\n"}{ ip=0; v=""; for(i=1;i<=NF;i++){ if($i=="Package: "p)ip=1; if(index($i,f": ")==1)v=substr($i,length(f)+3) } if(ip&&v!="")last=v } END{print last}' "$pkgs"; }
  _is_inst() { printf '%s\n' "$installed" | grep -qx "$1"; }
  # ensemble à télécharger : qemu-guest-agent + acpid + leurs deps DIRECTES manquantes (libc6 & co déjà présents → ignorés)
  local want="qemu-guest-agent acpid" need="" p dep
  for p in $want; do
    _is_inst "$p" && continue
    case " $need " in *" $p "*) ;; *) need="$need $p" ;; esac
    for dep in $(_deb_field "$p" Depends | tr ',' '\n' | sed 's/(.*)//; s/|.*//; s/[^a-zA-Z0-9.+-]//g' | grep .); do
      _is_inst "$dep" && continue
      case " $need " in *" $dep "*) ;; *) need="$need $dep" ;; esac
    done
  done
  [ -n "$need" ] || { rm -f "$pkgs"; return 1; }   # rien à injecter (agent déjà présent dans l'invité)
  mkdir -p "$out/esxi-import-debs"; local fn bb got=0
  for p in $need; do
    fn=$(_deb_field "$p" Filename); [ -n "$fn" ] || continue
    for bb in "$base" "$sec"; do   # Filename est relatif à l'archive (base OU sécurité) → on tente les deux
      curl -fsSL --max-time 60 -o "$out/esxi-import-debs/$p.deb" "$bb/$fn" 2>/dev/null && { got=$((got+1)); break; }
    done
  done
  rm -f "$pkgs"
  [ "$got" -gt 0 ]
}

# préparation hors-ligne de l'invité Linux (virt-customize) — n'échoue JAMAIS l'import.
# Injecte un script de PREMIER BOOT qui, dans l'invité : remappe les cartes réseau déclarées
# vers les cartes PHYSIQUES réelles (multi-cartes, par ordre), installe l'agent, fait un fstrim.
prepare_guest() { # $@ = chemins qcow2 de TOUS les disques (boot en 1er) — un VG LVM peut s'étaler sur plusieurs disques
  command -v virt-customize >/dev/null 2>&1 || { echo "    (virt-customize absent → prep ignorée)"; return 0; }
  local -a aargs=(); local d; for d in "$@"; do [ -f "$d" ] && aargs+=(-a "$d"); done   # attache TOUS les disques
  [ "${#aargs[@]}" -eq 0 ] && { echo "    (aucun disque lisible → prep ignorée)"; return 0; }
  local fb; fb=$(mktemp)
  cat > "$fb" <<'EOF'
#!/bin/sh
exec >>/var/log/esxi-import-firstboot.log 2>&1
MARK=/var/lib/esxi-import-firstboot.done                 # exécution UNE seule fois
[ -e "$MARK" ] && { echo "$(date) déjà exécuté — skip"; exit 0; }
: > "$MARK"
echo "=== esxi-import firstboot $(date) ==="
# 1) Réseau : remap multi-stack (ifupdown / netplan / ifcfg / NetworkManager), best-effort + sauvegardes .esxi-import.bak
#    édition FICHIER seulement (pas de manip réseau à chaud) ; la carte est montée au reboot si un remap a eu lieu
NEW=$(for d in /sys/class/net/*; do [ -e "$d/device" ] && basename "$d"; done | sort)   # cartes PHYSIQUES (ordre)
REMAPPED=0
if [ -f /etc/network/interfaces ]; then                          # --- ifupdown (Debian / Ubuntu-ifupdown) ---
  FILES="/etc/network/interfaces"; for f in /etc/network/interfaces.d/*; do [ -f "$f" ] && FILES="$FILES $f"; done
  OLD=$(awk '/^[[:space:]]*(auto|allow-hotplug|iface)[[:space:]]/{print $2}' $FILES 2>/dev/null | grep -vx lo | awk '!s[$0]++')
  i=1; for o in $OLD; do nw=$(echo "$NEW" | sed -n "${i}p"); i=$((i+1)); [ -n "$nw" ] && [ "$o" != "$nw" ] && { for f in $FILES; do cp -n "$f" "$f.esxi-import.bak" 2>/dev/null; sed -i "s/\\b$o\\b/$nw/g" "$f"; done; echo "remap(ifupdown) $o -> $nw"; REMAPPED=1; }; done
elif ls /etc/netplan/*.yaml >/dev/null 2>&1; then                # --- netplan (Ubuntu) ---
  YML=$(ls /etc/netplan/*.yaml)
  OLD=$(grep -hoE '\b(eth[0-9]+|en[a-z0-9]+)\b' $YML 2>/dev/null | sort -u)
  i=1; for o in $OLD; do nw=$(echo "$NEW" | sed -n "${i}p"); i=$((i+1)); [ -n "$nw" ] && [ "$o" != "$nw" ] && { for f in $YML; do cp -n "$f" "$f.esxi-import.bak" 2>/dev/null; sed -i "s/\\b$o\\b/$nw/g" "$f"; done; echo "remap(netplan) $o -> $nw"; REMAPPED=1; }; done
  command -v netplan >/dev/null 2>&1 && netplan generate 2>/dev/null
else                                                              # --- ifcfg (CentOS/RHEL, SUSE) ---
  for D in /etc/sysconfig/network-scripts /etc/sysconfig/network; do
    { [ -d "$D" ] && ls "$D"/ifcfg-* >/dev/null 2>&1; } || continue
    OLD=$(ls "$D"/ifcfg-* 2>/dev/null | sed 's#.*/ifcfg-##' | grep -vx lo)
    i=1; for o in $OLD; do nw=$(echo "$NEW" | sed -n "${i}p"); i=$((i+1))
      { [ -n "$nw" ] && [ "$o" != "$nw" ]; } || continue
      cp -n "$D/ifcfg-$o" "$D/ifcfg-$o.esxi-import.bak" 2>/dev/null
      sed -i "s/\\b$o\\b/$nw/g" "$D/ifcfg-$o" 2>/dev/null
      mv "$D/ifcfg-$o" "$D/ifcfg-$nw" 2>/dev/null
      echo "remap(ifcfg) $o -> $nw"; REMAPPED=1
    done; break
  done
  if [ -d /etc/NetworkManager/system-connections ]; then         # --- NetworkManager keyfiles ---
    j=1; for kf in /etc/NetworkManager/system-connections/*; do [ -f "$kf" ] || continue
      o=$(sed -n 's/^interface-name=//p' "$kf" | head -1); [ -z "$o" ] && continue
      nw=$(echo "$NEW" | sed -n "${j}p"); j=$((j+1))
      [ -n "$nw" ] && [ "$o" != "$nw" ] && { cp -n "$kf" "$kf.esxi-import.bak" 2>/dev/null; sed -i "s/^interface-name=.*/interface-name=$nw/" "$kf"; echo "remap(NM) $o -> $nw"; REMAPPED=1; }
    done
  fi
fi
# 1bis) trace MAC <-> nouvelle carte : sur du MULTI-CARTES, le remap par ORDRE peut viser le mauvais VLAN.
#       On journalise la correspondance pour vérif (la MAC est conservée → identifie la carte de façon fiable).
NNIC=$(echo "$NEW" | grep -c .)
for d in $NEW; do echo "carte $d MAC $(cat /sys/class/net/$d/address 2>/dev/null)"; done
[ "$NNIC" -gt 1 ] && echo "ATTENTION multi-cartes ($NNIC) : remap par ORDRE — VERIFIER que chaque IP est sur la bonne carte/VLAN (cf. MAC ci-dessus)."
# 2) Retrait VMware Tools (local, sans réseau)
[ -x /usr/bin/vmware-uninstall-tools.pl ] && /usr/bin/vmware-uninstall-tools.pl
systemctl disable --now vmtoolsd 2>/dev/null
export DEBIAN_FRONTEND=noninteractive
command -v apt-get >/dev/null 2>&1 && apt-get -y purge open-vm-tools open-vm-tools-desktop 2>/dev/null
command -v zypper  >/dev/null 2>&1 && zypper -n rm open-vm-tools 2>/dev/null
command -v dnf     >/dev/null 2>&1 && dnf -y remove open-vm-tools 2>/dev/null
command -v yum     >/dev/null 2>&1 && yum -y remove open-vm-tools 2>/dev/null
# 3) Réclamation d'espace : TRIM one-shot maintenant + garantir le TRIM récurrent À VIE (fstrim.timer hebdo)
fstrim -av 2>/dev/null || true
systemctl enable --now fstrim.timer 2>/dev/null || true   # si absent (vieille distrib), le one-shot ci-dessus a au moins tourné
# 4) Service de FINALISATION : au PROCHAIN boot (carte montée + réseau online), installe l'agent puis se désactive
cat > /usr/local/sbin/esxi-import-finalize.sh <<'FIN'
#!/bin/sh
exec >>/var/log/esxi-import-firstboot.log 2>&1
echo "=== finalize $(date) ==="
agent_present() { command -v qemu-ga >/dev/null 2>&1 || systemctl list-unit-files 2>/dev/null | grep -q '^qemu-guest-agent'; }
# 1) agent déjà posé (injecté HORS-LIGNE à la prep) → aucune attente réseau
# 2) sinon .deb HORS-LIGNE pré-stagés (invité sans accès Internet)
if ! agent_present && ls /var/cache/esxi-import-debs/*.deb >/dev/null 2>&1; then
  echo "install agent depuis .deb hors-ligne pré-stagés"; dpkg -i /var/cache/esxi-import-debs/*.deb 2>/dev/null
fi
# 3) toujours absent → install EN LIGNE (attente réseau best-effort)
if ! agent_present; then
  i=0; while [ $i -lt 60 ] && ! getent hosts deb.debian.org >/dev/null 2>&1 && ! ping -c1 -W2 1.1.1.1 >/dev/null 2>&1; do sleep 2; i=$((i+1)); done
  echo "réseau prêt après $((i*2))s (install en ligne)"
  if   command -v apt-get >/dev/null 2>&1; then apt-get update; apt-get -y install qemu-guest-agent acpid
  elif command -v zypper  >/dev/null 2>&1; then zypper -n in qemu-guest-agent acpid
  elif command -v dnf     >/dev/null 2>&1; then dnf -y install qemu-guest-agent acpid
  elif command -v yum     >/dev/null 2>&1; then yum -y install qemu-guest-agent acpid; fi
fi
systemctl enable --now qemu-guest-agent acpid 2>/dev/null
if systemctl is-active --quiet qemu-guest-agent; then
  # NO-TRACE : une fois l'agent actif, on retire NOTRE outillage + le framework firstboot de virt-sysprep.
  # (On garde les sauvegardes *.esxi-import.bak = rollback réseau, et le log = audit.)
  systemctl disable guestfs-firstboot.service virt-sysprep-firstboot.service 2>/dev/null
  rm -f /etc/systemd/system/guestfs-firstboot.service /usr/lib/systemd/system/guestfs-firstboot.service 2>/dev/null
  rm -rf /usr/lib/virt-sysprep 2>/dev/null
  rm -f /var/lib/esxi-import-firstboot.done 2>/dev/null
  rm -rf /var/cache/esxi-import-debs 2>/dev/null      # .deb agent pré-stagés (hors-ligne) — devenus inutiles
  systemctl disable esxi-import-finalize.service 2>/dev/null
  rm -f /etc/systemd/system/esxi-import-finalize.service /usr/local/sbin/esxi-import-finalize.sh 2>/dev/null
  systemctl daemon-reload 2>/dev/null
  echo "finalize OK (agent actif) + nettoyage no-trace effectué"
else echo "finalize: agent KO, retry au prochain boot"; fi
FIN
chmod +x /usr/local/sbin/esxi-import-finalize.sh
cat > /etc/systemd/system/esxi-import-finalize.service <<'SVC'
[Unit]
Description=esxi-import finalize (guest agent)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/esxi-import-finalize.sh
[Install]
WantedBy=multi-user.target
SVC
systemctl enable esxi-import-finalize.service 2>/dev/null
if [ "$REMAPPED" = 1 ]; then
  echo "=== firstboot done — remap réseau appliqué -> reboot (agent installé au boot suivant) ==="
  ( sleep 5; systemctl reboot 2>/dev/null || reboot ) &
else
  echo "=== firstboot done — AUCUN remap appliqué (réseau déjà correct, ou pile non reconnue) ==="
  echo "    Si pas de réseau : reconfigurer la carte à la main (sauvegardes *.esxi-import.bak conservées)."
  /usr/local/sbin/esxi-import-finalize.sh &     # tente l'agent maintenant (réseau présumé up), SANS reboot
fi
EOF
  # Désactive cloud-init HORS-LIGNE s'il est présent (Ubuntu/cloud-images) : sans datasource côté Proxmox il ne fait
  # que ralentir/polluer le boot (« vieille dette »). Méthode officielle + réversible (rm du fichier). Désactivable
  # par run : CLOUDINIT_DISABLE=0. N'agit que si cloud-init est installé (test /etc/cloud/cloud.cfg).
  local -a ciargs=()
  [ "${CLOUDINIT_DISABLE:-1}" = 1 ] && ciargs=(--run-command 'if [ -e /etc/cloud/cloud.cfg ]; then touch /etc/cloud/cloud-init.disabled; echo "[esxi-import] cloud-init desactive (/etc/cloud/cloud-init.disabled)"; fi')
  # DURCISSEMENT 1 — injection HORS-LIGNE de l'agent (invité sans accès Internet) : on pré-télécharge les .deb adaptés à la
  # distrib invitée puis on les pose à la prep (dpkg -i, sans Internet). Le service est activé par le périphérique
  # (BindsTo canal virtio) → démarre seul au 1er boot. L'apt-au-firstboot reste en repli si ceci échoue.
  local debstage; debstage=$(mktemp -d); local -a dbargs=()
  if [ "${AGENT_OFFLINE:-1}" = 1 ] && linux_stage_agent_debs "$debstage" "$@" && ls "$debstage/esxi-import-debs/"*.deb >/dev/null 2>&1; then
    dbargs=(--copy-in "$debstage/esxi-import-debs":/var/cache \
            --run-command 'dpkg -i /var/cache/esxi-import-debs/*.deb 2>/dev/null || true')
  fi
  # DURCISSEMENT 2 — fallback de boot UEFI : à la migration l'NVRAM OVMF est recréé VIERGE (pas d'entrée vers
  # \EFI\<distrib>\shimx64.efi) ; si l'ESP n'a pas le chemin amovible \EFI\BOOT\BOOTX64.EFI → "failed to load bootNNNN".
  # On le crée (= grub-install --removable) : l'UEFI le charge toujours, survit à tout reset NVRAM. Idempotent,
  # no-op si BIOS (pas d'ESP) ou si déjà présent. S'appuie sur /boot/efi monté par virt-customize (fstab).
  local -a efiargs=(--run-command 'ESP=/boot/efi; if [ -d "$ESP/EFI" ] && [ ! -e "$ESP/EFI/BOOT/BOOTX64.EFI" ]; then src=`ls "$ESP"/EFI/*/shimx64.efi "$ESP"/EFI/*/grubx64.efi 2>/dev/null | head -1`; if [ -n "$src" ]; then d=`dirname "$src"`; mkdir -p "$ESP/EFI/BOOT"; if [ -f "$d/shimx64.efi" ]; then cp "$d/shimx64.efi" "$ESP/EFI/BOOT/BOOTX64.EFI"; else cp "$d/grubx64.efi" "$ESP/EFI/BOOT/BOOTX64.EFI"; fi; for x in grubx64.efi mmx64.efi grub.cfg; do [ -f "$d/$x" ] && cp "$d/$x" "$ESP/EFI/BOOT/"; done; echo "[esxi-import] EFI fallback BOOTX64.EFI cree"; fi; fi')
  # DURCISSEMENT 3 — RECONSTRUCTION DE L'INITRAMFS avec les pilotes du contrôleur CIBLE (ahci + virtio). Un initramfs
  # "hostonly" (défaut CentOS/RHEL/SUSE) ne contient QUE le pilote du contrôleur VMware d'origine (pvscsi/mptspi) → migré
  # sur SATA(AHCI q35) OU virtio-scsi, le disque root est invisible → dracut → EMERGENCY MODE (vu sur CentOS 7).
  # On injecte ahci+virtio dans TOUS les initramfs (idempotent, comme virt-v2v). Non bloquant (se termine toujours par true).
  local _drv='ahci libahci ata_piix libata sd_mod virtio_blk virtio_scsi virtio_pci virtio_net virtio_ring virtio'
  local -a iniargs=(--run-command "DRV=\"$_drv\"; if command -v dracut >/dev/null 2>&1; then dracut -f --regenerate-all --add-drivers \"\$DRV\" && echo '[esxi-import] initramfs reconstruit (dracut +ahci/virtio)' || echo '[esxi-import] WARN reconstruction initramfs (dracut)'; elif command -v update-initramfs >/dev/null 2>&1; then for m in virtio_blk virtio_scsi virtio_pci virtio_net ahci libahci sd_mod; do grep -qxF \"\$m\" /etc/initramfs-tools/modules 2>/dev/null || echo \"\$m\" >> /etc/initramfs-tools/modules; done; update-initramfs -u -k all && echo '[esxi-import] initramfs reconstruit (update-initramfs +ahci/virtio)' || echo '[esxi-import] WARN reconstruction initramfs (update-initramfs)'; fi; true")
  local log; log=$(mktemp)
  if virt-customize "${aargs[@]}" "${ciargs[@]}" "${dbargs[@]}" "${efiargs[@]}" "${iniargs[@]}" --firstboot "$fb" >"$log" 2>&1; then
    box_ok "remap auto des cartes réseau + agent/acpid/fstrim au 1er boot${C_D} (${#aargs[@]} disque(s) attaché(s))${C_R}"
    [ "${#dbargs[@]}" -gt 0 ] && box_ok "agent qemu pré-injecté HORS-LIGNE (.deb invité) — aucun Internet requis au 1er boot"
    grep -q 'EFI fallback BOOTX64.EFI cree' "$log" 2>/dev/null && box_ok "boot UEFI sécurisé (\\EFI\\BOOT\\BOOTX64.EFI créé) — survit à un reset NVRAM"
    grep -q 'initramfs reconstruit' "$log" 2>/dev/null && box_ok "initramfs reconstruit (pilotes ahci+virtio injectés) — évite l'emergency mode (CentOS/RHEL hostonly)"
    grep -q 'WARN reconstruction initramfs' "$log" 2>/dev/null && box_warn "reconstruction initramfs en échec — si la VM tombe en emergency, refaire à la main : dracut -f --regenerate-all --add-drivers \"ahci virtio_scsi virtio_blk virtio_pci\""
    grep -q 'cloud-init desactive' "$log" 2>/dev/null && box_ok "cloud-init désactivé (datasource absente côté Proxmox) — réversible : rm /etc/cloud/cloud-init.disabled"
    box_info "journal VM : /var/log/esxi-import-firstboot.log"
  else
    box_warn "Préparation invité échouée (VM importée OK) — voir guide manuel. Détail :"; tail -3 "$log" | sed 's/^/        /'
  fi
  rm -f "$fb" "$log"; rm -rf "$debstage"
}

# Injection HORS-LIGNE des pilotes VirtIO dans une image Windows via virt-v2v-in-place (méthode STANDARD
# VMware→KVM, fiable, validée bout-en-bout). Résultat : vioscsi en BOOT-START (boot virtio-scsi direct),
# netkvm + qemu-ga installés au 1er boot. Installe le paquet officiel Debian 'virt-v2v' si absent.
# Renvoie 0 si l'injection est confirmée, 1 sinon (l'appelant rebascule alors le boot en SATA).
# Nettoie le NTFS d'une image Windows AVANT virt-v2v : retire hiberfil.sys (Fast Startup / veille prolongée
# écrivent un état hybride qui marque le volume « hibernated ») et efface le bit DIRTY (rejoue $LogFile).
# Sans ça, ntfs-3g/virt-v2v montent en LECTURE SEULE → injection des pilotes impossible → repli SATA + chkdsk
# au boot. Non destructif (n'efface QUE l'état de veille + le journal, jamais de données), idempotent. Toujours 0.
win_clean_ntfs() { # $1 = chemin du disque de boot (qcow2/raw)
  local disk="$1" nbd="" i p fstype mp cleaned=0
  command -v qemu-nbd >/dev/null 2>&1 || { box_warn "qemu-nbd absent — nettoyage NTFS sauté."; return 0; }
  modprobe nbd max_part=16 2>/dev/null || true
  for i in $(seq 0 15); do
    [ -e "/sys/block/nbd$i" ] && [ "$(cat /sys/block/nbd$i/size 2>/dev/null)" = 0 ] && { nbd="/dev/nbd$i"; break; }
  done
  [ -n "$nbd" ] || { box_warn "aucun /dev/nbd libre — nettoyage NTFS sauté."; return 0; }
  qemu-nbd --connect="$nbd" -f qcow2 "$disk" >/dev/null 2>&1 \
    || qemu-nbd --connect="$nbd" "$disk" >/dev/null 2>&1 \
    || { box_warn "qemu-nbd: connexion KO — nettoyage NTFS sauté."; return 0; }
  sleep 1; partprobe "$nbd" 2>/dev/null || true; sleep 1
  mp=$(mktemp -d)
  for p in "$nbd"p*; do
    [ -b "$p" ] || continue
    fstype=$(blkid -o value -s TYPE "$p" 2>/dev/null); [ "$fstype" = ntfs ] || continue
    # Un volume NTFS « unclean » (bit dirty / cache Windows / Fast Startup) fait que ntfs-3g REFUSE le rw et se
    # rabat en LECTURE SEULE → virt-v2v ET virt-customize --upload échouent (« Read-only file system »). On ne
    # nettoie QUE dans ce cas : si le montage rw réussit (volume propre), on ne touche à rien.
    if mount -t ntfs-3g "$p" "$mp" 2>/dev/null; then
      [ "$(findmnt -nro OPTIONS "$mp" 2>/dev/null | cut -d, -f1)" = ro ] || { umount "$mp" 2>/dev/null; continue; }
      umount "$mp" 2>/dev/null
    fi
    # ici : montage refusé OU rabattu en ro → on assainit (remove_hiberfile + efface le bit dirty, rejoue $LogFile)
    mount -t ntfs-3g -o remove_hiberfile "$p" "$mp" 2>/dev/null && umount "$mp" 2>/dev/null
    ntfsfix -d "$p" >/dev/null 2>&1
    cleaned=1
  done
  rmdir "$mp" 2>/dev/null
  qemu-nbd --disconnect "$nbd" >/dev/null 2>&1
  [ "$cleaned" = 1 ] && box_ok "NTFS assaini (état dirty/hiberfil effacé) — disque en lecture/écriture pour virt-v2v + upload firstboot"
  return 0
}
win_v2v() { # $1 = chemin du disque de boot (qcow2)
  local disk="$1" vlog
  # DURCISSEMENT : retirer hiberfil + bit dirty AVANT v2v (Fast Startup Windows → sinon montage RO → repli SATA).
  win_clean_ntfs "$disk"
  if ! command -v virt-v2v-in-place >/dev/null 2>&1; then
    echo "    ${C_D}(installation de virt-v2v — paquet officiel Debian…)${C_R}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y virt-v2v >/dev/null 2>&1 || true
  fi
  command -v virt-v2v-in-place >/dev/null 2>&1 || { box_warn "virt-v2v indisponible — pilotes VirtIO non injectés."; return 1; }
  [ -n "$VIRTIO_WIN_ISO" ] && [ -f "$VIRTIO_WIN_ISO" ] || { box_warn "ISO virtio-win absente — injection impossible."; return 1; }
  box_step "Pilotes VirtIO  ${C_D}·  virt-v2v hors-ligne (vioscsi boot-start + netkvm + qemu-ga)${C_R}"
  vlog=$(mktemp)
  # VIRTIO_WIN DOIT pointer l'ISO (sinon « no virtio drivers available » → périphériques émulés lents).
  if LIBGUESTFS_BACKEND=direct VIRTIO_WIN="$VIRTIO_WIN_ISO" virt-v2v-in-place -i disk "$disk" --block-driver virtio-scsi >"$vlog" 2>&1 \
     && grep -q 'virtio drivers installed' "$vlog"; then
    box_ok "injectés → boot virtio-scsi direct"; rm -f "$vlog"; return 0
  fi
  box_warn "virt-v2v n'a pas confirmé l'injection :"; grep -iE 'virtio|error|warning|UEFI' "$vlog" | tail -4 | sed 's/^/        /'; rm -f "$vlog"; return 1
}

# Détecte le dossier temp RÉEL de l'invité en RESPECTANT sa casse exacte ('temp', 'TEMP', 'Temp'…). On y dépose le
# PS1 du firstboot car c'est un dossier souvent EXCLU de l'antivirus (C:\temp) — ailleurs un AV peut bloquer le script.
# libguestfs est casse-SENSIBLE : sur un volume NTFS à casse sensible où 'temp' et 'TEMP' coexistent, écrire dans le
# mauvais → le firstboot (C:\<td>) ne le retrouve pas. On PRÉFÈRE 'temp' minuscule (ce que cible C:\temp) ; sinon la
# casse trouvée ; si AUCUN n'existe on crée /temp (comportement historique). Echo : le nom de dossier à utiliser.
win_tempdir() { # $1 = disk
  local disk="$1" hits
  hits=$(guestfish --ro -a "$disk" -i ls / 2>/dev/null | tr -d '\r' | grep -iE '^temp$')
  if printf '%s\n' "$hits" | grep -qx 'temp'; then printf 'temp'
  elif [ -n "$hits" ]; then printf '%s' "$(printf '%s\n' "$hits" | head -n1)"
  else virt-customize -a "$disk" --mkdir /temp >/dev/null 2>&1 || true; printf 'temp'; fi
}

# préparation Windows MINIMALE (post virt-v2v) : firstboot qui fait UNIQUEMENT le post-traitement réseau +
# nettoyage — AUCUNE install de pilote (donc aucun blocage en session 0). Les pilotes + l'agent sont déjà là.
win_prep() { # $1=chemin qcow2 du disque de boot
  local disk="$1"
  command -v virt-customize >/dev/null 2>&1 || { echo "    (virt-customize absent → prep ignorée)"; return 0; }
  local ps1; ps1=$(mktemp --suffix=.ps1)
  cat > "$ps1" <<'PS1'
# Forcer PowerShell 64 bits : lance par rhsrvany (32 bits) ou RunOnce, la redirection WOW64 masquerait les
# entrees 64 bits de VMware Tools (-> faux "RETIRE" + demi-retrait casse). On se relance en 64 bits si besoin.
if([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess){
  & "$env:WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -ExecutionPolicy Bypass -NoProfile -File $PSCommandPath
  exit $LASTEXITCODE
}
$ErrorActionPreference='Continue'
New-Item -ItemType Directory -Path 'C:\temp' -Force -ErrorAction SilentlyContinue | Out-Null
$log='C:\temp\esxi-import-win.log'
function L($m){ "$([DateTime]::Now.ToString('s')) $m" | Out-File -FilePath $log -Append -Encoding ascii }
L "=== esxi-import win firstboot (post virt-v2v) start ==="
# Les pilotes virtio (vioscsi/netkvm/vioser) + qemu-ga sont DEJA injectes hors-ligne par virt-v2v. Ce firstboot
# ne fait QUE : attendre la carte, purger les cartes fantomes, reappliquer l'IP statique, retirer VMware Tools, ReTrim.
# 1) attendre que la carte NetKVM soit Up (pour poser l'IP)
$wait=0
while($wait -lt 60){ if(@(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object {$_.Status -eq 'Up'}).Count -ge 1){ L "carte Up apres ${wait}s"; break }; Start-Sleep -Seconds 3; $wait+=3 }
if($wait -ge 60){ L "ATTENTION: aucune carte Up apres 60s -> IP a verifier" }
# 2) supprimer les cartes reseau fantomes (l'ancienne vmxnet3 detient encore l'IP)
$ghostN=0
Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Unknown' } | ForEach-Object { $ghostN++; L "remove ghost $($_.InstanceId)"; & pnputil /remove-device "$($_.InstanceId)" 2>&1 | Out-File $log -Append }
Start-Sleep -Seconds 3
# 3) reappliquer l'IP statique (mono-carte) sur la carte Up
$ipResult='(non execute)'
$base='HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
$st = Get-ChildItem $base -ErrorAction SilentlyContinue | ForEach-Object { Get-ItemProperty $_.PSPath } |
      Where-Object { $_.EnableDHCP -eq 0 -and $_.IPAddress -and (@($_.IPAddress)[0]) -and (@($_.IPAddress)[0]) -ne '0.0.0.0' }
$n=@($st).Count; L "interfaces statiques: $n"
if ($n -eq 1) {
  $ip=@($st.IPAddress)[0]; $mask=@($st.SubnetMask)[0]; $gw=@($st.DefaultGateway)[0]; $dns=$st.NameServer
  $pfx=((($mask -split '\.')|ForEach-Object{[Convert]::ToString([int]$_,2)}) -join '' -replace '0','').Length
  $nic=(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object {$_.Status -eq 'Up'} | Select-Object -First 1).Name
  if (-not $nic){ $nic=(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Select-Object -First 1).Name }
  L "applique sur '$nic': $ip/$pfx gw=$gw dns=$dns"
  try {
    Get-NetIPAddress -InterfaceAlias $nic -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    if ($gw){ New-NetIPAddress -InterfaceAlias $nic -IPAddress $ip -PrefixLength $pfx -DefaultGateway $gw -ErrorAction Stop | Out-Null }
    else    { New-NetIPAddress -InterfaceAlias $nic -IPAddress $ip -PrefixLength $pfx -ErrorAction Stop | Out-Null }
    if ($dns){ Set-DnsClientServerAddress -InterfaceAlias $nic -ServerAddresses ($dns -split '[ ,]+') -ErrorAction SilentlyContinue }
    $ipResult="OK ($ip/$pfx sur '$nic')"; L "OK IP appliquee"
  } catch { $ipResult="ERREUR ($_)"; L "ERREUR IP: $_" }
} else { $ipResult="a verifier a la main (DHCP ou multi-cartes: $n)"; L "DHCP ou multi-cartes -> IP a verifier"; if($n -gt 1){ $st | ForEach-Object { L ("statique: "+(@($_.IPAddress)[0])) } } }
# 3b) DISQUES DE DONNEES EN LIGNE — Windows Server applique par defaut "SAN policy = Offline Shared" : tout disque
#     NON-systeme arrivant sur un bus juge "partage" (ici virtio-scsi apres migration) est laisse HORS-LIGNE (parfois
#     en lecture seule). C'est pourquoi le 2e disque montait offline. On force la politique persistante OnlineAll +
#     on remet en ligne les disques deja offline/RO de CETTE session. Operation non destructive (online + clear RO).
$diskResult='(non execute)'
try {
  $dpf="$env:TEMP\esxi-san.txt"; Set-Content -Path $dpf -Value "san policy=OnlineAll`r`nexit`r`n" -Encoding ascii
  & diskpart /s $dpf 2>&1 | Out-File $log -Append; Remove-Item $dpf -Force -ErrorAction SilentlyContinue
  $off=@(Get-Disk -ErrorAction SilentlyContinue | Where-Object { $_.IsOffline -or $_.IsReadOnly })
  foreach($d in $off){ L "disque $($d.Number) offline=$($d.IsOffline) ro=$($d.IsReadOnly) -> online"
    if($d.IsReadOnly){ Set-Disk -Number $d.Number -IsReadOnly $false -ErrorAction SilentlyContinue }
    if($d.IsOffline){ Set-Disk -Number $d.Number -IsOffline $false -ErrorAction SilentlyContinue } }
  $diskResult="OnlineAll + $($off.Count) disque(s) remis en ligne"; L "SAN policy OnlineAll; $($off.Count) disque(s) remis en ligne"
} catch { $diskResult="ERREUR ($_)"; L "ERREUR disques: $_" }
# 4) ReTrim (libere l'espace sur le stockage thin ; disque vu SSD via ssd=1 -> ReTrim accepte)
$trimResult='(non execute)'
try { $vols=Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 'Fixed' -and $_.DriveLetter -and $_.FileSystem -eq 'NTFS' }
  foreach($v in $vols){ Optimize-Volume -DriveLetter $v.DriveLetter -ReTrim -ErrorAction SilentlyContinue }
  $trimResult="OK (" + (($vols|ForEach-Object{"$($_.DriveLetter):"}) -join ' ') + ")" } catch { $trimResult="ERREUR ($_)" }
# 5) retrait VMware Tools — APRES migration le desinstalleur MSI ECHOUE (CustomAction VM_CheckRequirements -> 1603,
#    plus d'hyperviseur VMware) : on fait donc un RETRAIT MANUEL COMPLET. EN DERNIER pour ne jamais bloquer l'IP.
# 5a) decouverte du produit via la base Installer (reg_id compacte + msi_id lisible) — fiable, independant du DisplayName
$reg_id=$null; $msi_id=$null
foreach($it in (Get-ChildItem 'Registry::HKEY_CLASSES_ROOT\Installer\Products' -ErrorAction SilentlyContinue)){
  if($it.GetValue('ProductName') -eq 'VMware Tools'){ $reg_id=$it.PSChildName; $mm=[Regex]::Match([string]$it.GetValue('ProductIcon'),'(?<={)(.*?)(?=})'); if($mm.Success){$msi_id=$mm.Value}; break } }
L "VMware Tools reg_id=$reg_id msi_id=$msi_id"
# 5b) tuer les process VMware
Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -match 'VMware' -or $_.Name -match '^(vmtoolsd|vmware|vm3dservice|VGAuthService|vmacthlp)$' } | ForEach-Object { L "kill $($_.Name)"; Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
# 5c) stopper + supprimer TOUS les services VMware (par binaire ET noms connus, dont VM3DService que l'ancien filtre ratait)
Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object { $_.PathName -match 'VMware' -or $_.Name -match '^(VMTools|VM3DService|VGAuthService|vmvss|GISvc|vmci|vmhgfs|vmmemctl|vmmouse|vmrawdsk|vmusbmouse|vsock|pvscsi|vmxnet3)$' } | ForEach-Object { L "del service $($_.Name)"; Stop-Service $_.Name -Force -ErrorAction SilentlyContinue; & sc.exe delete $_.Name 2>&1 | Out-Null }
# 5d) purger la base MSI (sinon produit fantome dans Installer) + la cle Uninstall + la cle VMware,Inc.
$regTargets=@()
if($reg_id){ foreach($p in 'Registry::HKEY_CLASSES_ROOT\Installer\Features\','Registry::HKEY_CLASSES_ROOT\Installer\Products\','HKLM:\SOFTWARE\Classes\Installer\Features\','HKLM:\SOFTWARE\Classes\Installer\Products\','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18\Products\'){ $regTargets += ($p+$reg_id) } }
if($msi_id){ $regTargets += "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{$msi_id}" }
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | Where-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DisplayName -like '*VMware Tools*' } | ForEach-Object { $regTargets += $_.PSPath }
$regTargets += 'HKLM:\SOFTWARE\VMware, Inc.'
foreach($t in $regTargets){ if(Test-Path $t){ L "reg del $t"; Remove-Item $t -Recurse -Force -ErrorAction SilentlyContinue } }
# 5e) retirer les valeurs Run/RunOnce vmtoolsd (sinon boite d'erreur "vmtoolsd" au logon)
foreach($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'){ (Get-ItemProperty $k -ErrorAction SilentlyContinue).PSObject.Properties | Where-Object { $_.Value -match 'VMware|vmtool' } | ForEach-Object { L "run del $($_.Name)"; Remove-ItemProperty -Path $k -Name $_.Name -ErrorAction SilentlyContinue } }
# 5f) supprimer les dossiers (Program Files + Common Files ~500Mo)
foreach($d in "$env:ProgramFiles\VMware","${env:ProgramFiles(x86)}\VMware","$env:ProgramFiles\Common Files\VMware"){ if(Test-Path $d){ L "rmdir $d"; Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue } }
# 5g) retrait du service libguestfs 'firstboot' (inerte) -> DIFFERE via tache ONSTART.
#     CRITIQUE : ce script (firstboot 5000-0001) tourne AVANT les scripts virt-v2v qui installent qemu-ga (5000-0003)
#     + BalloonService (5000-0004), et la sequence s'etale sur PLUSIEURS reboots. Supprimer 'firstboot' ICI tuerait
#     ces installs (qemu-ga jamais pose = agent KO). -> tache ONSTART (SYSTEM) qui ne supprime le service 'firstboot'
#     QUE lorsque la sequence est FINIE (scripts/ vide + QEMU-GA present), puis s'auto-supprime. Le DOSSIER Guestfs
#     est CONSERVE (virt-v2v y heberge blnsvr.exe = service BalloonService) : sortie standard supportee de virt-v2v.
$cleanPs = @'
$ErrorActionPreference='SilentlyContinue'
$sc='C:\Program Files\Guestfs\Firstboot\scripts'
$pending = (Test-Path $sc) -and (@(Get-ChildItem $sc -File).Count -gt 0)
$ga = Get-Service QEMU-GA -ErrorAction SilentlyContinue
if(-not $pending -and $ga){
  # On supprime UNIQUEMENT le service 'firstboot' (inerte/Disabled apres la sequence). On NE TOUCHE PAS au dossier
  # C:\Program Files\Guestfs : virt-v2v y heberge blnsvr.exe et y fait pointer le service BalloonService -> le
  # supprimer casserait le ballooning. C'est la sortie STANDARD et SUPPORTEE de virt-v2v.
  & sc.exe stop firstboot | Out-Null
  & sc.exe delete firstboot | Out-Null
  schtasks /Delete /TN 'esxi-import-cleanup' /F | Out-Null
  Remove-Item 'C:\temp\esxi-import-cleanup.ps1' -Force -ErrorAction SilentlyContinue
}
'@
Set-Content -Path 'C:\temp\esxi-import-cleanup.ps1' -Value $cleanPs -Encoding ASCII
& schtasks /Create /TN 'esxi-import-cleanup' /TR 'powershell.exe -ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File C:\temp\esxi-import-cleanup.ps1' /SC ONSTART /RU SYSTEM /RL HIGHEST /F 2>&1 | Out-Null
L "nettoyage 'no trace' DIFFERE : tache ONSTART (efface firstboot+Guestfs apres install qemu-ga, puis s'auto-supprime)"
# 5h) fichiers VMware encore verrouilles (services pas decharges) -> suppression au prochain reboot. PAS Guestfs (cf. 5g).
$rem=@(); foreach($d in "$env:ProgramFiles\VMware","$env:ProgramFiles\Common Files\VMware"){ if(Test-Path $d){ Get-ChildItem $d -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { $rem += ('\??\'+$_.FullName) }; $rem += ('\??\'+$d) } }
if($rem.Count){ L "$($rem.Count) fichier(s) verrouille(s) -> suppression au reboot (PendingFileRenameOperations)"; $smp='HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'; $cur=(Get-ItemProperty $smp -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations; $new=@(); foreach($f in $rem){ $new+=$f; $new+='' }; if($cur){ $new=@($cur)+$new }; Set-ItemProperty $smp -Name PendingFileRenameOperations -Value $new -Type MultiString -ErrorAction SilentlyContinue }
$rVt = if((Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {$_.PathName -match 'VMware' -or $_.Name -eq 'VM3DService'}) -or (Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | Get-ItemProperty | Where-Object {$_.DisplayName -like '*VMware Tools*'})){'PARTIEL (un reboot finit le retrait)'} elseif($rem.Count){'RETIRE (dossier purge au reboot)'} else{'RETIRE'}
function W($m){ Write-Host $m; L $m }
W ''
W '=================== RESUME esxi-import (Windows, post virt-v2v) ==================='
W ("  Pilotes virtio   : injectes hors-ligne par virt-v2v (vioscsi boot-start, netkvm, qemu-ga)")
W ("  Cartes fantomes  : " + $ghostN + " supprimee(s)")
W ("  IP statique      : " + $ipResult)
W ("  Disques data     : " + $diskResult)
W ("  TRIM (ReTrim)    : " + $trimResult)
W ("  VMware Tools     : " + $rVt)
W ("  Outils migration : service 'firstboot' retire en differe (Guestfs garde = BalloonService)")
W ("  Journal          : " + $log)
W '=================================================================================='
L "=== esxi-import win firstboot end ==="
PS1
  local log; log=$(mktemp)
  # DURCISSEMENT : un NTFS « unclean » (dirty/Fast Startup) → ntfs-3g en lecture seule → l'upload du firstboot
  # échoue (« Read-only file system ») = firstboot jamais injecté. On réassainit ici (idempotent), car virt-v2v
  # a pu re-marquer le volume, ou cette VM a été importée par une ancienne version sans nettoyage.
  win_clean_ntfs "$disk"
  # On dépose le PS1 dans le dossier temp EXISTANT de l'invité (sa casse réelle), JAMAIS ailleurs : c'est là que
  # C:\temp est souvent exclu de l'antivirus ; ailleurs un AV peut bloquer le firstboot. Si aucun temp
  # n'existe, win_tempdir crée /temp. NB : le vrai bug historique (« -File n'existe pas ») n'était PAS la casse mais
  # le NTFS read-only (dirty) qui faisait échouer l'upload → fichier jamais déposé ; win_clean_ntfs ci-dessus le règle.
  local td; td=$(win_tempdir "$disk")
  box_step "Post-traitement (1er boot)  ${C_D}·  IP statique + retrait VMware Tools + ReTrim  ${C_D}(C:\\${td})${C_R}"
  if ! virt-customize -a "$disk" --upload "${ps1}:/${td}/esxi-import-winprep.ps1" >"$log" 2>&1; then
    box_warn "Upload du script échoué (VM OK, post-traitement à faire à la main) :"; tail -4 "$log" | sed 's/^/        /'; rm -f "$ps1" "$log"; return 0
  fi
  # Déclencheur : firstboot libguestfs (AU BOOT, sans login) via le paquet OFFICIEL Debian 'rhsrvany' ;
  # à défaut repli RunOnce (1re ouverture de session admin). NB : ce firstboot n'installe PAS de pilote,
  # donc même si l'AV le bloque, l'agent (qemu-ga, injecté par virt-v2v) reste up → l'hôte peut finir l'IP.
  local fbcmd="powershell -ExecutionPolicy Bypass -NoProfile -File C:\\${td}\\esxi-import-winprep.ps1"
  if [ ! -f /usr/share/virt-tools/rhsrvany.exe ] && [ ! -f /usr/share/virt-tools/pvvxsvc.exe ]; then
    box_info "installation du paquet officiel 'rhsrvany' pour le firstboot Windows…"
    DEBIAN_FRONTEND=noninteractive apt-get install -y rhsrvany >/dev/null 2>&1 || true
  fi
  if [ -f /usr/share/virt-tools/rhsrvany.exe ] || [ -f /usr/share/virt-tools/pvvxsvc.exe ]; then
    if virt-customize -a "$disk" --firstboot-command "$fbcmd" >"$log" 2>&1; then
      box_ok "firstboot injecté (s'exécute AU 1er BOOT, sans login)"
    else
      box_warn "firstboot libguestfs échoué — bascule sur RunOnce :"; tail -3 "$log" | sed 's/^/        /'; _winprep_runonce "$disk" "$td"
    fi
  else
    box_info "rhsrvany indisponible → repli RunOnce : à la 1re ouverture de session admin"
    _winprep_runonce "$disk" "$td"
  fi
  box_info "journal VM : C:\\${td}\\esxi-import-win.log"
  rm -f "$ps1" "$log"
}

# repli offline : injecte une entrée RunOnce (HKLM) → la prép s'exécute à la 1re ouverture de session admin
_winprep_runonce() {
  local disk="$1" td="${2:-temp}" reg; reg=$(mktemp --suffix=.reg)
  cat > "$reg" <<'REG'
[HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce]
"esxi-import"="powershell.exe -ExecutionPolicy Bypass -NoProfile -File C:\\__TD__\\esxi-import-winprep.ps1"
REG
  sed -i "s/__TD__/${td}/" "$reg"
  if virt-win-reg --merge "$disk" "$reg" >/dev/null 2>&1; then
    box_ok "injecté via RunOnce (s'exécute à la 1re OUVERTURE DE SESSION admin)"
  else
    box_warn "Injection RunOnce échouée — à lancer à la main : powershell -File C:\\${td}\\esxi-import-winprep.ps1"
  fi
  rm -f "$reg"
}

# stockages acceptant des disques : les PARTAGÉS (shared 1) en priorité ; s'il n'y en a aucun (nœud seul),
# tous les stockages « content images » actifs.
shared_image_storages() {
  local sh; sh=$(_image_storages 1); [ -n "$sh" ] && { printf '%s\n' "$sh"; return; }
  _image_storages 0
}
# chemin racine d'un stockage « fichier » (dir/nfs/cifs/glusterfs…) ; vide sinon (LVM, ZFS, Ceph…)
storage_dir() {
  local p; p=$(pvesm path "${1}:${2:-999999}/x.raw" 2>/dev/null) || return 0
  case "$p" in /*/images/*) printf '%s' "${p%/images/*}";; esac
}
_image_storages() { # $1 = 1 → partagés seulement
  awk -v want="$1" '
    /^[a-zA-Z]+:[[:space:]]/ { if(n&&img&&(sh||want!=1)&&!dis)print n; n=$2; img=0; sh=0; dis=0
                               if($1=="lvmthin:"||$1=="zfspool:"||$1=="rbd:"||$1=="lvm:")img=1 }
    /^[[:space:]]*content/   && /images/        { img=1 }
    /^[[:space:]]*shared[[:space:]]+1/          { sh=1 }
    /^[[:space:]]*disable/                      { dis=1 }
    END { if(n&&img&&(sh||want!=1)&&!dis)print n }
  ' /etc/pve/storage.cfg 2>/dev/null
}

# Métriques d'une LUN pour l'affichage : "<espace libre lisible>\t<nb de VM>"
storage_metrics() { # $1=storage
  local s="$1" avail vm
  avail=$(pvesm status 2>/dev/null | awk -v s="$s" '$1==s{print $6}')   # KiB dispo
  vm=$(pvesm list "$s" 2>/dev/null | awk 'NR>1{print $NF}' | sort -u | grep -c .)
  printf '%s\t%s' "$(numfmt --to=iec --suffix=B "$(( ${avail:-0} * 1024 ))" 2>/dev/null)" "$vm"
}

# Choisit la LUN cible par ÉQUILIBRAGE (score combiné 50/50 : taux de remplissage + part de VM).
# Plus le score est BAS, moins la LUN est chargée. Garde-fou : écarte une LUN qui ne peut pas
# contenir les disques (octets en $1, +5% de marge) ; si aucune ne tient, repli sur la plus libre.
# echo le nom de la LUN retenue (vide si aucune LUN d'images partagée). Tout en entiers (bash, pas de flottant).
pick_storage() { # $1 = octets nécessaires (somme des disques)
  local need="${1:-0}"
  local -a cand; mapfile -t cand < <(shared_image_storages)
  [ "${#cand[@]}" -eq 0 ] && return 1
  [ "${#cand[@]}" -eq 1 ] && { printf '%s' "${cand[0]}"; return 0; }
  local status; status=$(pvesm status 2>/dev/null)
  local -A FILL VMC AVAIL; local st sumfill=0 sumvm=0
  for st in "${cand[@]}"; do
    local tot used avail vm
    read -r tot used avail < <(printf '%s\n' "$status" | awk -v s="$st" '$1==s{print $4, $5, $6}')
    [ -z "$tot" ] && { tot=1; used=0; avail=0; }
    vm=$(pvesm list "$st" 2>/dev/null | awk 'NR>1{print $NF}' | sort -u | grep -c .)
    FILL[$st]=$(( used * 1000 / (tot>0?tot:1) ))   # remplissage en millièmes
    VMC[$st]=$vm; AVAIL[$st]=$(( avail * 1024 ))    # KiB -> octets
    sumfill=$(( sumfill + FILL[$st] )); sumvm=$(( sumvm + vm ))
  done
  local best="" bestscore=-1 margin=$(( need + need/20 ))
  for st in "${cand[@]}"; do
    [ "$need" -gt 0 ] && [ "${AVAIL[$st]}" -lt "$margin" ] && continue   # n'y tient pas -> écartée
    local sf=0 sv=0
    [ "$sumfill" -gt 0 ] && sf=$(( 500 * FILL[$st] / sumfill ))
    [ "$sumvm"  -gt 0 ] && sv=$(( 500 * VMC[$st]  / sumvm  ))
    local score=$(( sf + sv ))
    if [ "$bestscore" -lt 0 ] || [ "$score" -lt "$bestscore" ]; then bestscore=$score; best=$st; fi
  done
  if [ -z "$best" ]; then   # aucune ne tient -> la plus libre (le garde-fou d'écriture parlera ensuite)
    local maxav=-1; for st in "${cand[@]}"; do [ "${AVAIL[$st]}" -gt "$maxav" ] && { maxav=${AVAIL[$st]}; best=$st; }; done
  fi
  printf '%s' "$best"
}

# si le networkName VMware == un bridge/IntPort Proxmox existant (insensible à la casse) -> renvoie son nom
bridge_match() {
  local want b; want=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  [ -z "$want" ] && return 1
  for b in /sys/class/net/*; do b="${b##*/}"
    [ "$(printf '%s' "$b" | tr 'A-Z' 'a-z')" = "$want" ] && { printf '%s' "$b"; return 0; }
  done
  return 1
}

# Matching APPROXIMATIF d'un networkName VMware vers le meilleur bridge Proxmox, quand il n'y a ni entrée
# NETMAP ni homonyme exact. Candidats = bridges Linux réels (/sys/class/net/*/bridge). Stratégie :
#   1) un MOT du nom réseau == un nom de bridge (ex. "PG-Prod-Web" → mot "prod" == bridge "prod") ;
#   2) sinon un nom de bridge (≥4 car.) contenu dans le nom réseau (le plus long gagne).
# Renvoie le bridge trouvé (à signaler "à vérifier" car heuristique), sinon rien.
bridge_fuzzy() {
  local want; want=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  [ -z "$want" ] && return 1
  local tokens wn brs best="" bestlen=0 b t
  tokens=$(printf '%s' "$want" | tr -cs 'a-z0-9' ' ')   # mots du nom réseau
  wn=$(printf '%s' "$want" | tr -cd 'a-z0-9')           # nom réseau "collé" (pour sous-chaîne)
  brs=$(for d in /sys/class/net/*; do [ -e "$d/bridge" ] && basename "$d"; done)
  # 1) mot == bridge (le plus long l'emporte)
  for b in $brs; do
    for t in $tokens; do
      [ "$t" = "$b" ] && [ "${#b}" -gt "$bestlen" ] && { best="$b"; bestlen=${#b}; }
    done
  done
  [ -n "$best" ] && { printf '%s' "$best"; return 0; }
  # 2) bridge (≥4 car.) sous-chaîne du nom réseau (le plus long l'emporte)
  for b in $brs; do
    [ "${#b}" -ge 4 ] || continue
    case "$wn" in *"$b"*) [ "${#b}" -gt "$bestlen" ] && { best="$b"; bestlen=${#b}; } ;; esac
  done
  [ -n "$best" ] && { printf '%s' "$best"; return 0; }
  return 1
}

# Sonde HORS-LIGNE (lecture seule) du disque de boot Linux : peut-on booter en virtio-scsi ?
# Le champ guestOS du vmx n'est PAS fiable (souvent un vieux label, ex. "debian6" pour un Debian 12).
# On lit donc l'OS RÉEL + la version de noyau dans l'image (libguestfs --ro → overlay temp, JAMAIS d'écriture) :
#   - noyau < 3.4  -> pilote virtio_scsi inexistant         -> SATA
#   - Debian/Ubuntu (initramfs MODULES=most) + noyau >= 3.4 -> virtio-scsi OK
#   - autre (RHEL-like en hostonly, OS illisible, etc.)      -> SATA par prudence (boot garanti, basculable après)
# Sortie : 1re ligne = "scsi" | "sata" | "skip" ; 2e ligne = raison courte.
linux_probe_bus() { # $@ = chemins de TOUS les disques (un VG LVM peut s'étaler sur plusieurs), lecture seule
  local out kern maj min; local -a aargs=(); local d
  command -v guestfish >/dev/null 2>&1 || { echo skip; echo "sonde indisponible (guestfish absent sur ce noeud)"; return; }
  for d in "$@"; do aargs+=(-a "$d"); done   # attache TOUS les disques → guestfs assemble le VG complet et monte /
  out=$(LIBGUESTFS_BACKEND=direct timeout 180 guestfish --ro "${aargs[@]}" -i 2>/dev/null <<'GF'
sh "grep -E '^ID=' /etc/os-release 2>/dev/null | head -1; ls /boot 2>/dev/null; ls /lib/modules 2>/dev/null"
GF
)
  [ -z "$out" ] && { echo sata; echo "OS illisible hors-ligne (chiffre / FS exotique ?) -> SATA par prudence"; return; }
  kern=$(printf '%s\n' "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^[:space:]]*' | sort -V | tail -1)
  [ -z "$kern" ] && { echo sata; echo "noyau introuvable -> SATA par prudence"; return; }
  maj=${kern%%.*}; min=$(printf '%s' "$kern" | cut -d. -f2)
  if [ "${maj:-0}" -lt 3 ] || { [ "${maj:-0}" -eq 3 ] && [ "${min:-0}" -lt 4 ]; }; then
    echo sata; echo "noyau $kern < 3.4 : pilote virtio_scsi inexistant -> SATA"; return; fi
  if printf '%s\n' "$out" | grep -qiE '^ID=(debian|ubuntu)'; then
    echo scsi; echo "Debian/Ubuntu (noyau $kern, initramfs generique) -> virtio-scsi OK"
  else
    echo sata; echo "OS non Debian/Ubuntu (noyau $kern) : l'initramfs peut exclure virtio_scsi -> SATA par prudence"
  fi
}

# === import ==================================================================
import_vm() {
  local target="$1"; [ -z "$target" ] && { echo "Usage: $0 import \"<NomVM>\""; exit 1; }
  local _t0; _t0=$(date +%s)   # chrono : début de la migration (durée totale affichée à la fin)

  # Garde-fou « bon hôte » : datastores partagés → on ne voit pas que NOS VM. Refus net si « $target »
  # n'est pas enregistrée sur CET hôte ESXi (sinon : autre hôte ESXi, ou orpheline). On ne peut ni
  # l'éteindre ni la quarantainer d'ici, et son disque peut être écrit en direct par l'autre hôte.
  if [ "$HAVE_GOVC" = 1 ] && [ -z "$(govc object.collect -s "vm/$(govc_esc "$target")" name 2>/dev/null)" ]; then
    echo "⛔ « $target » n'est PAS enregistrée sur cet hôte ESXi ($ESXI_HOST)."
    echo "   → Gérée par un AUTRE hôte ESXi ou orpheline. Migre-la depuis SON hôte,"
    echo "      ou enregistre-la sur $ESXI_HOST d'abord. (Extinction/quarantaine impossibles d'ici.)"
    exit 1
  fi

  echo "Recherche chirurgicale de « $target »..."
  local found_ds vmh files vmx cand=""
  # 1) chemin EXACT via l'inventaire govc (gère displayName ≠ nom de dossier ; léger : pas d'enumerate datastores)
  local INVPATH=""; [ "$HAVE_GOVC" = 1 ] && INVPATH=$(govc object.collect -s "vm/$(govc_esc "$target")" config.files.vmPathName 2>/dev/null)
  if [ -n "$INVPATH" ]; then
    local _ds _folder _enc
    _ds=$(printf '%s' "$INVPATH" | sed 's/^\[//; s/\].*//')
    _folder=$(printf '%s' "$INVPATH" | sed 's/^\[[^]]*\] //; s|/[^/]*$||')
    _enc=$(urlenc_path "$_folder")
    cand=$(printf '%s\t/folder/%s?dcPath=%s&dsName=%s' "$_ds" "$_enc" "$DCPATH" "$_ds")
  else
    # repli (govc absent / orphelin hors inventaire) : candidats par NOM DE DOSSIER
    cand=$(enumerate_pairs | while IFS=$'\t' read -r ds vmh; do
        [ -z "$vmh" ] && continue
        fb=$(urldec "$(basename "${vmh%%\?*}")")
        shopt -s nocasematch
        [[ "$target" == *"$fb"* || "$fb" == *"$target"* ]] && printf '%s\t%s\n' "$ds" "$vmh"
        shopt -u nocasematch
      done)
  fi
  [ -z "$cand" ] && { echo "⛔ « $target » introuvable. Vérifie le nom exact via: $0 search <motif>"; exit 1; }
  # 2) confirmation par displayName EXACT ; chemin d'inventaire pour trancher d'éventuels doublons
  local -a M_DS=() M_VMH=() M_FILES=() M_VMX=() M_PATH=()
  while IFS=$'\t' read -r ds ch; do
    [ -z "$ch" ] && continue
    local cf vmxh cv vpath
    cf=$(ecurl "${BASE}${ch}" | grep -oiE 'href="[^"]*"' | sed 's/href="//;s/"$//;s/&amp;/\&/g')
    vmxh=$(printf '%s\n' "$cf" | grep -iE '/[^/]+\.vmx\?' | grep -viE '\.vmxf|\.vmx\.lck' | head -1)
    [ -z "$vmxh" ] && continue
    cv=$(ecurl "${BASE}${vmxh}")
    [ "$(vmx_get "$cv" displayName)" = "$target" ] || continue
    vpath="[$ds] $(urldec "$(printf '%s' "$vmxh" | sed 's|^.*/folder/||; s|?.*$||')")"
    M_DS+=("$ds"); M_VMH+=("$ch"); M_FILES+=("$cf"); M_VMX+=("$cv"); M_PATH+=("$vpath")
  done <<< "$cand"
  local nmatch=${#M_DS[@]} sel=-1
  [ "$nmatch" -eq 0 ] && { echo "⛔ VM « $target » introuvable (nom exact attendu). Si déjà migrée, elle est préfixée « ${QUAR_PREFIX} » côté ESXi."; exit 1; }
  if [ "$nmatch" -eq 1 ]; then sel=0
  else
    # doublons (typiquement un .vmx ORPHELIN après storage-vMotion) : on garde celui de l'inventaire
    local i hit=-1 nhit=0
    [ -n "$INVPATH" ] && for i in "${!M_PATH[@]}"; do [ "${M_PATH[$i]}" = "$INVPATH" ] && { hit=$i; nhit=$((nhit+1)); }; done
    if [ "$nhit" -eq 1 ]; then sel=$hit
      echo "  ${C_D}↳ $nmatch dossiers « $target » trouvés ; doublon(s) orphelin(s) ignoré(s) via l'inventaire → ${M_PATH[$sel]}${C_R}"
    else
      echo "⛔ AMBIGU : $nmatch VM portent ce nom (${M_PATH[*]})."
      echo "   Nettoie le(s) dossier(s) orphelin(s) côté ESXi, ou renomme l'une d'elles."; exit 1
    fi
  fi
  found_ds="${M_DS[$sel]}"; vmh="${M_VMH[$sel]}"; files="${M_FILES[$sel]}"; vmx="${M_VMX[$sel]}"

  # ---- garde-fous ----
  if printf '%s\n' "$files" | grep -qiE '\.vmx\.lck|\.vswp'; then
    if [ "$HAVE_GOVC" = 1 ]; then
      local ans
      if [ "$AUTO" = 1 ]; then ans=o; echo "  ${C_D}[auto] source allumée → arrêt propre…${C_R}"
      else read -r -p "$(printf '  %sSource ALLUMÉE.%s La couper PROPREMENT maintenant (ShutdownGuest) ? [o/N] : ' "$C_YE" "$C_R")" ans; fi
      if [[ "${ans,,}" =~ ^o ]]; then
        quar_poweroff "$target" || { echo "⛔ Arrêt non confirmé — import annulé (source intacte, à éteindre à la main)."; exit 1; }
      else
        echo "⛔ VM ALLUMÉE. Éteins-la d'abord."; exit 1
      fi
    else
      echo "⛔ VM ALLUMÉE (disque verrouillé). Éteins-la d'abord. (govc absent : arrêt auto indisponible)"; exit 1
    fi
  fi
  vmx_disks "$vmx" | grep -qiE '\-[0-9]{6}\.vmdk' && { echo "⛔ VM avec SNAPSHOTS ACTIFS (le .vmx attache un delta). Consolide-les côté ESXi d'abord."; exit 1; }

  # ---- métadonnées ----
  local guest fam ost mem cores cps fw bios machine rawname name srcname STORAGE="$TARGET_STORAGE"
  srcname="$target"                                        # displayName source (pour le registre, fixe même si on renomme)
  guest=$(vmx_get "$vmx" "guestOS"); fam=$(os_family "$guest"); ost=$(ostype_of "$guest")
  mem=$(vmx_get "$vmx" "memSize"); [ -z "$mem" ] && mem=2048
  cores=$(vmx_get "$vmx" "numvcpus"); [ -z "$cores" ] && cores=2          # total vCPU -> cœurs
  cps=$(vmx_get "$vmx" "cpuid.coresPerSocket")
  fw=$(vmx_get "$vmx" "firmware"); [ "${fw,,}" = "efi" ] && bios="ovmf" || bios="seabios"
  machine=q35; [ "$ost" = w2k8 ] && machine=pc             # vieux Windows (2008/2003) : i440fx plus sûr
  rawname="$target"; name=$(pmx_name "$rawname")

  # ---- transport : NFS direct LECTURE SEULE (recommandé), sinon HTTPS MONO-flux via ESXi (repli) ----
  # NFS : rapide, ne sollicite pas hostd. HTTPS : une seule connexion (le multi-flux, retiré, saturait hostd et
  # bloquait l'administration ESXi — cf. docs/PITFALLS.md) ; débit typique ~100-130 Mo/s, bridable (HTTPS_LIMIT_RATE).
  local TRANSPORT="nfs" folder; NFSMP=""   # NFSMP GLOBAL : démonté par _cleanup (trap commun verrou+NFS)
  folder=$(urldec "$(basename "${vmh%%\?*}")")
  if [ -n "${NFSMAP[$found_ds]:-}" ]; then
    NFSMP=$(nfs_mount "$found_ds") || {
      [ "$HTTPS_FALLBACK" = 1 ] || { echo "⛔ Montage NFS (lecture seule) de ${NFSMAP[$found_ds]} impossible (export, réseau, droits). HTTPS_FALLBACK=0 → abandon."; exit 1; }
      echo "  ${C_YE}⚠ Montage NFS de ${NFSMAP[$found_ds]} impossible → repli HTTPS mono-flux.${C_R}"; TRANSPORT="https"; }
  elif [ "$HTTPS_FALLBACK" = 1 ]; then
    TRANSPORT="https"
    echo "  ${C_YE}⚠ Datastore « $found_ds » absent de NFSMAP → téléchargement HTTPS mono-flux via ESXi (plus lent).${C_R}"
  else
    echo "⛔ Datastore « $found_ds » absent de NFSMAP et HTTPS_FALLBACK=0. Ajoute : NFSMAP[\"$found_ds\"]=\"<serveur>:/<export>\""; exit 1
  fi

  # ---- disques : résolution + sécurité (selon transport) ----
  local DISKS=() d base octets
  if [ "$TRANSPORT" = nfs ]; then
    local nsrc                                          # lecture directe sur le montage RO
    while IFS= read -r d; do
      [ -z "$d" ] && continue
      base=$(basename "$d"); nsrc="$NFSMP/$folder/$base"
      [ -f "$nsrc" ] || { echo "⛔ Disque « $base » introuvable sur le montage NFS (dossier '$folder')."; exit 1; }
      local qinfo; qinfo=$(qemu-img info --output=json "$nsrc" 2>/dev/null)
      octets=$(printf '%s' "$qinfo" | grep -oE '"virtual-size":[[:space:]]*[0-9]+' | head -1 | grep -oE '[0-9]+')
      local act; act=$(printf '%s' "$qinfo" | grep -oE '"actual-size":[[:space:]]*[0-9]+' | head -1 | grep -oE '[0-9]+')
      # viser le -flat en RAW si extent unique VMFS plat (≈×1.7 vs driver vmdk) ; sinon descripteur vmdk
      local convsrc="$nsrc" cfmt="vmdk" desc nextent fl
      desc=$(tr -d '\r' < "$nsrc" 2>/dev/null)
      nextent=$(printf '%s\n' "$desc" | grep -icE '^(RW|RDONLY) [0-9]+ ')
      fl=$(printf '%s\n' "$desc" | grep -iE '^(RW|RDONLY) [0-9]+ (VMFS|FLAT) ' | head -1 | sed 's/.*"\(.*\)".*/\1/')
      if [ "${nextent:-0}" -eq 1 ] && [ -n "$fl" ] && [ -f "$NFSMP/$folder/$fl" ]; then convsrc="$NFSMP/$folder/$fl"; cfmt="raw"; fi
      DISKS+=("${convsrc}|${octets:-0}|nfs:${cfmt}|${act:-0}")
    done <<< "$(vmx_disks "$vmx")"
  else
    # HTTPS : descripteur lu via hostd → extent -flat (seul format téléchargeable tel quel)
    local fdec dh ctype flat kind fh; fdec=$(printf '%s\n' "$files" | files_decoded)
    while IFS= read -r d; do
      [ -z "$d" ] && continue
      base=$(basename "$d")
      dh=$(printf '%s\n' "$fdec" | resolve_href "$base")
      [ -z "$dh" ] && { echo "⛔ Disque « $base » introuvable dans le dossier (autre datastore / RDM ?). Import refusé."; exit 1; }
      IFS=$'\t' read -r ctype flat octets kind <<< "$(disk_info "$dh")"
      case "${ctype,,}" in *rawdevicemap*|*passthru*) echo "⛔ Disque « $base » = RDM. Non importable."; exit 1;; esac
      case "${kind^^}" in VMFS|FLAT) ;; *) echo "⛔ Disque « $base » : extent « ${kind:-?} » non téléchargeable en HTTPS (sparse/multi-extent) → passer par NFS."; exit 1;; esac
      fh=$(printf '%s\n' "$fdec" | resolve_href "$flat")
      [ -z "$fh" ] && { echo "⛔ Extent « $flat » introuvable. Import refusé."; exit 1; }
      DISKS+=("${fh}|${octets}|https:raw|${octets}")
    done <<< "$(vmx_disks "$vmx")"
  fi
  [ "${#DISKS[@]}" -eq 0 ] && { echo "⛔ Aucun disque exploitable."; exit 1; }

  local vmid; vmid=$(pvesh get /cluster/nextid 2>/dev/null)
  local bridge netmodel diskbus optsumm WIN_PREP=0 FORCE_SATA=0 AUTO_SATA=0 SATA_REASON=""
  # Windows : virt-v2v-in-place injecte les pilotes virtio HORS-LIGNE (vioscsi BOOT-START + netkvm + qemu-ga) →
  # on boote DIRECTEMENT en virtio-scsi (fiable, validé bout-en-bout). PLUS de SATA/disque-leurre/CD/winvirtio.
  # Le firstboot ne fait QUE le post-traitement (retrait VMware Tools, IP statique, ReTrim) — aucune install
  # pilote, donc aucun blocage session 0. WIN_PREP=1 requiert l'ISO virtio-win + virt-v2v (installé au besoin).
  [ "$fam" = windows ] && [ "${GUEST_PREP:-0}" = 1 ] && [ -n "$VIRTIO_WIN_ISO" ] && [ -f "$VIRTIO_WIN_ISO" ] && WIN_PREP=1
  local diskopts
  # bridge + modèle de carte par famille. Le BUS de boot (virtio-scsi vs SATA) et les options disque sont décidés
  # juste avant l'affichage du panneau (sonde Linux + option opérateur [v]) ; cf. bloc dans la boucle ci-dessous.
  # Rappel options : ssd=1 (retrim, pas defrag) · discard=on (TRIM/unmap) · iothread=1 (UNIQUEMENT virtio-scsi/blk,
  # jamais SATA) · cache : WIN_DISK_CACHE / LINUX_DISK_CACHE (none recommandé ; writeback = cas particuliers).
  if [ "$fam" = windows ]; then bridge="$WINDOWS_BRIDGE"; netmodel="$WIN_NIC"
  else bridge="$LINUX_BRIDGE"; netmodel="virtio"; fi
  # NB : iothread n'est valide que sur virtio-scsi/virtio-blk — JAMAIS sur SATA (sinon qm set rejette le disque)
  # cartes réseau : MAC d'origine + AUTO-MAPPING du bridge depuis le networkName VMware
  local NICS=(); mapfile -t NICS < <(vmx_nics "$vmx")
  local NICSPECS=() NICDESC=() nic idx mac net br src bm
  for nic in "${NICS[@]}"; do
    idx=$(printf '%s' "$nic"|cut -f1); mac=$(printf '%s' "$nic"|cut -f2); net=$(printf '%s' "$nic"|cut -f3)
    if [ -n "$net" ] && [ -n "${NETMAP[$net]:-}" ]; then br="${NETMAP[$net]}"; src="auto(map) ← '$net'"
    elif [ -n "$net" ] && bm=$(bridge_match "$net"); then br="$bm"; src="auto(bridge homonyme) ← '$net'"
    elif [ -n "$net" ] && bm=$(bridge_fuzzy "$net"); then br="$bm"; src="approx « $bm » ← '$net'  ⚠ À VÉRIFIER"
    else br="$bridge"; src="défaut (réseau '${net:-?}' non mappé → À REVOIR)"; fi
    NICSPECS+=("${netmodel}=${mac},bridge=${br},mtu=${NET_MTU}")
    NICDESC+=("MAC ${mac}  bridge=${br}   [${src}]")
  done

  # ---- sonde HORS-LIGNE du bus de boot Linux (le guestOS du vmx n'est PAS fiable, cf. linux_probe_bus) ----
  # NFS uniquement (source montée RO) : en HTTPS la source n'est pas montée → défaut virtio-scsi + option [v] manuelle.
  if [ "$fam" = linux ] && [ "$TRANSPORT" = nfs ]; then
    local _pout _pbus; local -a _psrcs=(); local _e
    for _e in "${DISKS[@]}"; do _psrcs+=("$(printf '%s' "$_e" | cut -d'|' -f1)"); done   # TOUS les disques (LVM multi-disques)
    echo "  ${C_D}sonde OS (lecture seule, ${#_psrcs[@]} disque(s))…${C_R}"
    _pout=$(linux_probe_bus "${_psrcs[@]}"); _pbus=$(printf '%s\n' "$_pout" | head -1); SATA_REASON=$(printf '%s\n' "$_pout" | tail -1)
    [ "$_pbus" = sata ] && AUTO_SATA=1
  fi

  # ---- proposition INTERACTIVE : valider / changer Nom, vCPU, RAM, Stockage ----
  local -a STS=(); mapfile -t STS < <(shared_image_storages)
  local STAVAIL; STAVAIL=$(printf '%s ' "${STS[@]}")
  # stockage par défaut = ÉQUILIBRAGE auto (score 50/50 remplissage + nb de VM) au lieu d'un stockage fixe
  local _need=0 _e2 _b _auto
  for _e2 in "${DISKS[@]}"; do _b=$(printf '%s' "$_e2" | cut -d'|' -f2); _need=$(( _need + ${_b:-0} )); done
  _auto=$(pick_storage "$_need"); [ -n "$_auto" ] && STORAGE="$_auto"
  local d j v ch line osc trc trtxt k e AUTO_HA="$HA_DEFAULT"   # HA_DEFAULT (conf) ; toggle via [h] dans le panneau
  while true; do
    [ "$fam" = windows ] && osc="$C_BL" || osc="$C_GR"
    # bus de boot effectif : Windows = virtio-scsi (repli SATA géré par virt-v2v) ; Linux = virtio-scsi
    # sauf sonde « ancien noyau » (AUTO_SATA) ou choix opérateur [v] (FORCE_SATA) → SATA (sans iothread).
    local _cache="$LINUX_DISK_CACHE"; [ "$fam" = windows ] && _cache="$WIN_DISK_CACHE"
    if [ "$fam" = windows ]; then diskbus=scsi; diskopts="aio=threads,cache=${_cache},discard=on,iothread=1,ssd=1"; optsumm="discard+iothread+ssd · cache=${_cache}"
    elif [ "$FORCE_SATA" = 1 ] || [ "$AUTO_SATA" = 1 ]; then diskbus=sata; diskopts="aio=threads,cache=${_cache},discard=on,ssd=1"; optsumm="discard+ssd · cache=${_cache} · SATA, sans iothread"
    else diskbus=scsi; diskopts="aio=threads,cache=${_cache},discard=on,iothread=1,ssd=1"; optsumm="discard+iothread+ssd · cache=${_cache}"; fi
    if [ "$TRANSPORT" = nfs ]; then trc="$C_GR"; trtxt="NFS lecture seule  ← ${NFSMAP[$found_ds]}"
    else trc="$C_YE"; trtxt="HTTPS mono-flux via ESXi${HTTPS_LIMIT_RATE:+ (bridé ${HTTPS_LIMIT_RATE}/s)} — plus lent, sollicite hostd"; fi
    printf '\n%s ┌─ IMPORT VM ──────────────────────────────────────────────%s\n' "$C_HK" "$C_R"
    printf '%s │%s  Source VMware : %s%s%s  %s(%s)%s\n'              "$C_HK" "$C_R" "$C_B" "$rawname" "$C_R" "$C_D" "$found_ds" "$C_R"
    printf '%s │%s  %s[n]%s Nom VM    : %s%s%s%s\n'                  "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_B$C_CY" "$name" "$C_R" "$([ "$name" != "$rawname" ] && printf '%s  (assaini)%s' "$C_D" "$C_R")"
    printf '%s │%s  %s[c]%s vCPU      : %s%s%s  %s(1 socket × %s cœurs · %s)%s\n' "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_CY" "$cores" "$C_R" "$C_D" "$cores" "$CPU_MODEL" "$C_R"
    printf '%s │%s  %s[r]%s RAM       : %s%s Mo%s\n'                 "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_CY" "$mem" "$C_R"
    local _sf _sv; IFS=$'\t' read -r _sf _sv < <(storage_metrics "$STORAGE")
    printf '%s │%s  %s[s]%s Stockage  : %s%s%s  %s(équilibré · %s VM · %s libre)%s\n'   "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_B$C_CY" "$STORAGE" "$C_R" "$C_D" "$_sv" "$_sf" "$C_R"
    printf '%s │%s      OS / FW   : %s%s%s → %s%s%s · %s · %s · %s\n' "$C_HK" "$C_R" "$osc" "$guest" "$C_R" "$osc" "$fam" "$C_R" "$ost" "$bios" "$machine"
    printf '%s │%s      VMID      : %s%s%s   (scsihw virtio-scsi-single · %s0 · %s · agent+trim)\n' "$C_HK" "$C_R" "$C_CY" "$vmid" "$C_R" "$diskbus" "$optsumm"
    printf '%s │%s      Transport : %s%s%s\n'                        "$C_HK" "$C_R" "$trc$C_B" "$trtxt" "$C_R"
    k=0; for e in "${DISKS[@]}"; do
      printf '%s │%s      Disque %s  : %s%s%s\n' "$C_HK" "$C_R" "$k" "$C_CY" "$(numfmt --to=iec --suffix=B "$(echo "$e"|cut -d'|' -f2)")" "$C_R"; k=$((k+1)); done
    printf '%s │%s      Réseau    : %s carte(s) %s\n' "$C_HK" "$C_R" "${#NICS[@]}" "$netmodel"
    j=0; for d in "${NICDESC[@]}"; do printf '%s │%s        net%s %s\n' "$C_HK" "$C_R" "$j" "$d"; j=$((j+1)); done
    if [ "$fam" = windows ]; then
      if [ "$WIN_PREP" = 1 ]; then printf '%s │%s  %sWindows : virt-v2v injecte les pilotes hors-ligne → boot virtio-scsi direct + réseau + agent ; firstboot = IP/Tools/TRIM%s\n' "$C_HK" "$C_R" "$C_GR" "$C_R"
      else printf '%s │%s  %sWindows : prépa désactivée (GUEST_PREP=0 ou ISO virtio-win absente) → pilotes à poser à la main%s\n' "$C_HK" "$C_R" "$C_YE" "$C_R"; fi
    fi
    if [ "$fam" = linux ]; then
      if [ "$diskbus" = sata ]; then
        printf '%s │%s  %s ⚠  REPLI SATA (AHCI) %s  %sdisque NON virtio-scsi%s\n' "$C_HK" "$C_R" $'\e[1;43;30m' "$C_R" "$C_YE$C_B" "$C_R"
        [ -n "$SATA_REASON" ] && printf '%s │%s      %sraison : %s%s\n' "$C_HK" "$C_R" "$C_D" "$SATA_REASON" "$C_R"
        printf '%s │%s      %s%s[v]%s pour basculer en virtio-scsi (si tu sais que le noyau le gère)%s\n' "$C_HK" "$C_R" "$C_D" "$C_HK" "$C_D" "$C_R"
      else printf '%s │%s  %s● Boot disque : virtio-scsi%s%s\n' "$C_HK" "$C_R" "$C_GR" "$C_R" "$([ -n "$SATA_REASON" ] && printf '  %s· %s%s' "$C_D" "$SATA_REASON" "$C_R")"; fi
    fi
    if [ "$AUTO_HA" = 1 ]; then printf '%s │%s  Démarrage  : %sHA activé%s %s(démarre la VM + rebalance CRS)%s\n' "$C_HK" "$C_R" "$C_GR$C_B" "$C_R" "$C_D" "$C_R"
    else printf '%s │%s  Démarrage  : %smanuel%s %s(pas de démarrage auto)%s\n' "$C_HK" "$C_R" "$C_YE" "$C_R" "$C_D" "$C_R"; fi
    printf '%s └──────────────────────────────────────────────────────────%s\n' "$C_HK" "$C_R"
    local vhint=""; [ "$fam" = linux ] && vhint=$(printf '%s[v]%s%s ' "$C_HK" "$C_R" "$([ "$FORCE_SATA" = 1 ] && echo 'SATA✓' || echo 'ancienne→SATA')")
    # Le PANNEAU reste interactif dès qu'un terminal est présent (l'opérateur valide/ajuste nom, vCPU, RAM, stockage ;
    # HA activé PAR DÉFAUT). MAIS sans tty (lancement en fond / non interactif), on NE PEUT PAS lire → on valide
    # automatiquement avec les défauts affichés (sinon 'read' tombe en EOF et BOUCLE à l'infini sur « choix inconnu »).
    if [ ! -t 0 ]; then echo "    ${C_D}[auto] aucun terminal → panneau validé avec les valeurs ci-dessus → import.${C_R}"; break; fi
    read -r -p "$(printf '  %s[o]%s importer  %s[h]%sHA on/off  %s%s[n]%snom %s[c]%svCPU %s[r]%sRAM %s[s]%sstockage %s[a]%sannuler : ' "$C_B$C_GR" "$C_R" "$C_HK" "$C_R" "$vhint" "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_HK" "$C_R" "$C_RD" "$C_R")" ch
    case "${ch,,}" in
      o) break ;;
      h) AUTO_HA=$(( 1 - AUTO_HA )) ;;
      v) if [ "$fam" != linux ]; then echo "    ${C_D}(option SATA réservée aux VM Linux — Windows gère son repli via virt-v2v)${C_R}"
         elif [ "$FORCE_SATA" = 1 ]; then FORCE_SATA=0; echo "    → boot SATA annulé (retour au choix automatique de la sonde)."
         else FORCE_SATA=1
           echo
           echo "    ${C_YE}Boot forcé en SATA (AHCI)${C_R} : compatible avec TOUS les noyaux Linux, même sans pilote"
           echo "    virtio-scsi (vieilles distrib). La VM démarrera à coup sûr."
           echo "    ${C_D}• Perf disque ~10-15 % sous virtio — négligeable pour une VM legacy.${C_R}"
           echo "    ${C_D}• SATA est limité à 6 disques ; au-delà, garder virtio-scsi.${C_R}"
           echo "    ${C_D}• Repasser en virtio-scsi plus tard (optionnel) — DANS la VM, ajouter le module à l'initramfs :${C_R}"
           echo "    ${C_CY}      Debian : echo virtio_scsi >>/etc/initramfs-tools/modules && update-initramfs -u${C_R}"
           echo "    ${C_CY}      RHEL   : dracut --add-drivers virtio_scsi -f${C_R}"
           echo "    ${C_D}  PUIS, VM arrêtée, côté hôte :${C_R}"
           echo "    ${C_CY}      qm set $vmid --scsi0 <vol>,discard=on,iothread=1,ssd=1 --delete sata0 --boot order=scsi0${C_R}"
           echo "    ${C_D}• Sinon, rien de particulier : la VM tourne très bien en SATA.${C_R}"
         fi ;;
      a) echo "Annulé."; exit 0 ;;
      r) read -r -p "    RAM en Mo (actuel $mem) : " v
         if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 256 ]; then mem="$v"; else echo "    ⚠ entier ≥256 — inchangé."; fi ;;
      c) read -r -p "    Nb de cœurs (actuel $cores) : " v
         if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ]; then cores="$v"; else echo "    ⚠ entier ≥1 — inchangé."; fi ;;
      s) echo "    Stockage cible (partagé) — défaut = équilibrage auto :"
         local si=1 st mf mv; for st in "${STS[@]}"; do
           IFS=$'\t' read -r mf mv < <(storage_metrics "$st")
           printf '      %s%s)%s %-8s %s(%s VM · %s libre)%s%s\n' "$C_HK" "$si" "$C_R" "$st" "$C_D" "$mv" "$mf" "$C_R" "$([ "$st" = "$STORAGE" ] && echo ' (actuel)')"; si=$((si+1)); done
         read -r -p "    Numéro : " v
         if [[ "$v" =~ ^[0-9]+$ ]] && [ -n "${STS[$((v-1))]:-}" ]; then STORAGE="${STS[$((v-1))]}"; else echo "    ⚠ choix invalide — inchangé."; fi ;;
      n) echo "    Nom Proxmox : a-z A-Z 0-9 - . (pas d'espace ni / [ ]), max 60."
         read -r -p "    Nouveau nom : " v
         if [ -n "$v" ]; then name=$(pmx_name "$v"); rawname="$v"; echo "    → $name"; fi ;;
      *) echo "    ? choix inconnu." ;;
    esac
  done

  # ---- exécution ----  (déroulé encadré, même style que le panneau IMPORT VM)
  IN_BOX=1; BAR_PFX=" ${C_HK}│${C_R} "
  box_top "EXÉCUTION"
  local EXTRA=(); [ "$fam" = linux ] && EXTRA+=(--rng0 source=/dev/urandom)
  local net0spec="${netmodel},bridge=${bridge},mtu=${NET_MTU}"
  [ "${#NICSPECS[@]}" -gt 0 ] && net0spec="${NICSPECS[0]}"
  local cout
  cout=$(qm create "$vmid" --name "$name" --ostype "$ost" --cpu "$CPU_MODEL" \
     --cores "$cores" --sockets 1 --numa 0 --memory "$mem" --bios "$bios" --machine "$machine" \
     --scsihw virtio-scsi-single --agent enabled=1,fstrim_cloned_disks=1 \
     --net0 "$net0spec" "${EXTRA[@]}" 2>&1) || { box_warn "qm create a échoué :"; printf '%s\n' "$cout" | sed 's/^/        /'; exit 1; }
  local _efifmt=""; [ -n "$(storage_dir "$STORAGE")" ] && _efifmt=",format=qcow2"
  [ "$bios" = ovmf ] && qm set "$vmid" --efidisk0 "${STORAGE}:0,efitype=4m,pre-enrolled-keys=0${_efifmt}" >/dev/null 2>&1  # qcow2 sinon raw bloque les snapshots de toute la VM
  # cartes réseau supplémentaires (net1, net2, ...)
  local ni=1
  while [ "$ni" -lt "${#NICSPECS[@]}" ]; do qm set "$vmid" --net${ni} "${NICSPECS[$ni]}" >/dev/null 2>&1; ni=$((ni+1)); done
  box_step "VM $vmid créée  ${C_D}·  $machine · $bios · cpu $CPU_MODEL · ${#NICS[@]} carte(s) réseau${C_R}"

  k=0
  for e in "${DISKS[@]}"; do
    src=$(echo "$e"|cut -d'|' -f1); octets=$(echo "$e"|cut -d'|' -f2)
    local hsize; hsize=$(numfmt --to=iec --suffix=B "$octets" 2>/dev/null)
    local sdir; sdir=$(storage_dir "$STORAGE")
    local act fmt; act=$(echo "$e"|cut -d'|' -f4); fmt=$(echo "$e"|cut -d'|' -f3|cut -d: -f2)
    local dl=""
    if [ "$TRANSPORT" = https ]; then
      local tdir="${IMPORT_TMP:-}"; [ -z "$tdir" ] && { [ -n "$sdir" ] && tdir="${sdir}/_import_tmp" || tdir="/var/tmp/esxi-import"; }
      mkdir -p "$tdir"; dl="${tdir}/${vmid}-disk${k}.raw"
      local tfree; tfree=$(df -B1 --output=avail "$tdir" 2>/dev/null | tail -1)
      [ -n "$tfree" ] && [ "$tfree" -lt "$octets" ] && box_warn "espace temporaire ($tdir) < taille du disque : OK seulement si le disque est peu rempli (écriture creuse)"
      box_step "Disque $k  ${C_D}·  $hsize  ·  téléchargement HTTPS mono-flux → $tdir${C_R}"
      https_download "$src" "$dl" "$octets" || { rm -f "$dl"; box_warn "Téléchargement échoué. Abandon."; exit 1; }
      src="$dl"; act=$(du -B1 "$dl" 2>/dev/null | cut -f1)
    fi
    if [ -n "$sdir" ]; then
      # stockage « fichier » (dir/nfs/cifs…) : conversion directe NFS(RO) → $DISK_FORMAT, parallélisée + barre/débit
      local dest="${sdir}/images/${vmid}"; mkdir -p "$dest"
      local di=0; while ls "${dest}/vm-${vmid}-disk-${di}".* >/dev/null 2>&1; do di=$((di+1)); done  # index libre toutes extensions
      local qfile="vm-${vmid}-disk-${di}.${DISK_FORMAT}"
      box_step "Disque $k  ${C_D}·  $hsize  ·  ${TRANSPORT^^} (${fmt:-vmdk}) → ${DISK_FORMAT} sur $STORAGE${C_R}"
      nfs_convert "$src" "${dest}/${qfile}" "${act:-$octets}" "${fmt:-vmdk}" "$DISK_FORMAT" || { box_warn "conversion échouée."; exit 1; }
      qm set "$vmid" --${diskbus}${k} "${STORAGE}:${vmid}/${qfile},${diskopts}" >/dev/null 2>&1 \
        || { box_warn "Attache du disque $k (${diskbus}${k}) échouée. Abandon."; exit 1; }
    else
      # autre stockage (LVM, LVM-thin, ZFS, Ceph…) : import générique par Proxmox depuis le montage NFS RO
      box_step "Disque $k  ${C_D}·  $hsize  ·  ${TRANSPORT^^} (${fmt:-vmdk}) → qm disk import sur $STORAGE${C_R}"
      local before_un; before_un=$(qm config "$vmid" | grep -oE '^unused[0-9]+: \S+' | awk '{print $2}')
      qm disk import "$vmid" "$src" "$STORAGE" 2>&1 | tr '\r' '\n' | grep --line-buffered -oE '[0-9.]+ ?%|transferred.*' | tail -n1 \
        || true
      local diskref; diskref=$(qm config "$vmid" | grep -oE '^unused[0-9]+: \S+' | awk '{print $2}' \
                      | grep -vxF "$before_un" | head -1)
      [ -n "$diskref" ] || { box_warn "Volume importé introuvable (qm disk import). Abandon."; exit 1; }
      qm set "$vmid" --${diskbus}${k} "${diskref},${diskopts}" >/dev/null 2>&1 \
        || { box_warn "Attache du disque $k (${diskbus}${k}) échouée. Abandon."; exit 1; }
    fi
    [ -n "$dl" ] && { rm -f "$dl"; rmdir "$(dirname "$dl")" 2>/dev/null; }
    box_ok "attaché en ${diskbus}${k}  ${C_D}·  discard + iothread + ssd${C_R}"
    k=$((k+1))
  done
  [ -n "$NFSMP" ] && { nfs_umount "$NFSMP"; NFSMP=""; }

  # garde-fou : le disque de boot DOIT être attaché (sinon la VM démarrerait sur le réseau / rien)
  qm config "$vmid" | grep -qE "^${diskbus}0:" || { box_warn "Disque de boot ${diskbus}0 absent après import — VM incomplète. Abandon."; exit 1; }
  qm set "$vmid" --boot "order=${diskbus}0;net0" >/dev/null 2>&1 || { box_warn "Réglage du boot order échoué."; exit 1; }

  # ---- préparation invité (hors-ligne) ----
  if { [ "$GUEST_PREP" = 1 ] && [ "$fam" = linux ]; } || [ "$WIN_PREP" = 1 ]; then
    local bootvol bootpath
    bootvol=$(qm config "$vmid" | awk "/^${diskbus}0:/{print \$2}" | cut -d, -f1)
    bootpath=$(pvesm path "$bootvol" 2>/dev/null)
    if [ -z "$bootpath" ] || [ ! -f "$bootpath" ]; then box_warn "disque de boot introuvable → prep ignorée"
    elif [ "$fam" = linux ]; then
      # TOUS les disques (boot en 1er) : un VG LVM étalé sur plusieurs disques n'est montable que si tous sont attachés.
      local -a _allp=("$bootpath") _v _p
      while read -r _v; do _p=$(pvesm path "$_v" 2>/dev/null); [ -f "$_p" ] && [ "$_p" != "$bootpath" ] && _allp+=("$_p"); done \
        < <(qm config "$vmid" | grep -oE "^${diskbus}[0-9]+: \S+" | awk '{print $2}' | cut -d, -f1)
      box_step "Préparation invité Linux  ${C_D}·  hors-ligne (virt-customize, ${#_allp[@]} disque(s))${C_R}"; prepare_guest "${_allp[@]}"
    else
      # Windows : injection virtio HORS-LIGNE par virt-v2v (vioscsi boot-start + netkvm + qemu-ga) → boot
      # virtio-scsi direct, fiable et validé. Puis firstboot MINIMAL (VMware Tools + IP statique + ReTrim).
      if win_v2v "$bootpath"; then
        win_prep "$bootpath"
      else
        # repli si virt-v2v indispo/échoué : rebasculer le boot en SATA (pilotes AHCI natifs) pour que la VM
        # DÉMARRE quand même ; les pilotes VirtIO seront à poser à la main ensuite (sinon virtio-scsi = 0x7B).
        box_warn "Repli : disque de boot en SATA (boot natif) ; pilotes VirtIO à poser à la main."
        qm set "$vmid" --sata0 "${bootvol},aio=threads,cache=${WIN_DISK_CACHE},discard=on,ssd=1" --delete "${diskbus}0" --boot "order=sata0;net0" >/dev/null 2>&1
      fi
    fi
  fi
  box_end
  IN_BOX=""; BAR_PFX=""

  echo; echo "${C_GR}${C_B}✅ VM $vmid (« $name ») importée sur $STORAGE.${C_R}   ${C_D}(config : qm config $vmid)${C_R}"

  # met à jour le cache pour CETTE VM (état frais + href) → fini l'affichage périmé « ON » sur une VM éteinte,
  # et la ligne acquiert le href même si le cache était en ancien format (cf. cache_upsert).
  local _tot=0 _e
  for _e in "${DISKS[@]}"; do _tot=$(( _tot + $(printf '%s' "$_e" | cut -d'|' -f2) )); done
  cache_upsert "$srcname" "$fam" OFF "$(numfmt --to=iec --suffix=B "$_tot" 2>/dev/null)" "$found_ds" oui "$vmh"

  # ---- HA en fin (démarre la VM) ---- décidé au PANNEAU (AUTO_HA, on par défaut) ; plus de question ici.
  local ha; ha=$([ "$AUTO_HA" = 1 ] && echo o || echo n)
  if [ "$ha" = n ] && [ "$AUTO" = 1 ]; then qm start "$vmid" >/dev/null 2>&1 && echo "  ${C_D}VM démarrée (sans HA).${C_R}"; ha=s; fi
  [ "$ha" = o ] && echo "  ${C_D}HA activé (la VM démarre)…${C_R}"
  if [[ "${ha,,}" =~ ^o ]]; then
    if command -v ha-manager >/dev/null 2>&1 && ha-manager add "vm:$vmid" --state started 2>/dev/null; then
      echo "  ${C_GR}→ HA activé (state started) — la VM démarre + rebalance CRS.${C_R}"
    else echo "  ${C_YE}⚠ échec ha-manager — manuel : ha-manager add vm:$vmid --state started${C_R}"; fi
  else
    echo "  HA non activé. Plus tard : ${C_CY}ha-manager add vm:$vmid --state started${C_R}  ·  démarrer seul : ${C_CY}qm start $vmid${C_R}"
  fi

  # ---- Windows : finalisation virtio-scsi = commande GUIDÉE (1 boot SATA + prép dans la VM, puis bascule) ----
  post_guide "$vmid" "$fam" "$WIN_PREP" "${#NICS[@]}"

  # ---- retour en PRODUCTION en temps réel + validation finale (MigrateOK + quarantaine source) ----
  # Si la VM a été démarrée, on affiche le retour en prod EN DIRECT (running · agent · IP), dans les 2 modes.
  # AUTO : quarantaine SEULEMENT si le retour est confirmé (sinon source intacte → l'opérateur tranche).
  echo
  local valid _back=1
  [[ "${ha,,}" =~ ^[os] ]] && { watch_back_in_prod "$vmid" 300 "$srcname"; _back=$?; }
  if [ "$AUTO" = 1 ] && [ "$_back" -eq 0 ]; then
    valid=o; echo "  ${C_GR}→ retour en prod confirmé → validation automatique.${C_R}"
  elif [ "$AUTO" = 1 ] && [ ! -t 0 ]; then
    valid=n; echo "  ${C_YE}⚠ retour non confirmé (mode auto sans opérateur) → NON validée, source intacte (à valider à la main).${C_R}"
  else
    # interactif, OU auto+retour-non-confirmé avec opérateur présent → l'opérateur tranche (BYPASS de la vérif live)
    [ "$AUTO" = 1 ] && echo "  ${C_YE}→ retour non auto-confirmé : valide si la VM est bien en prod (sinon N).${C_R}"
    read -r -p "$(printf '  %sValider la migration%s de « %s » et la marquer %s MigrateOK %s (+ quarantaine source) ? [o/N] : ' "$C_B" "$C_R" "$srcname" $'\e[1;42;30m' "$C_R")" valid
  fi
  if [[ "${valid,,}" =~ ^o ]]; then
    if ! grep -qixF "$srcname" "$MIGRATED_LOG" 2>/dev/null; then echo "$srcname" >> "$MIGRATED_LOG"; fi
    echo "  ${C_GR}→ Migration validée — « $srcname » marquée MigrateOK.${C_R}"
    quar_source "$srcname"                                 # quarantaine source : coupe NIC + renomme avec QUAR_PREFIX (réversible, non bloquant)
    echo "  ${C_D}↩ rollback source : reconnecter la carte + 'govc object.rename' sans le préfixe + 'govc vm.power -on' (échapper \\[ \\] dans le nom).${C_R}"
    recheck_state "$srcname" >/dev/null 2>&1 || true       # rafraîchit l'état dans le cache (souvent ON après import)
  else
    echo "  ${C_YE}→ Non validée — pas de marquage. (validable plus tard : la VM réapparaîtra comme « à migrer »)${C_R}"
  fi

  # ---- bandeau de fin + durée totale de la migration ----
  local _dur=$(( $(date +%s) - _t0 )) _m _s _dtxt
  _m=$(( _dur / 60 )); _s=$(( _dur % 60 ))
  if [ "$_m" -gt 0 ]; then _dtxt="${_m} min ${_s} s"; else _dtxt="${_s} s"; fi
  local _bar='────────────────────────────────────────────────────────────'
  echo
  if [[ "${valid,,}" =~ ^o ]]; then
    printf '  %s┌%s%s\n'   "$C_GR$C_B" "$_bar" "$C_R"
    printf '  %s│%s   %s🎉  MIGRATION RÉUSSIE — good job !%s\n' "$C_GR$C_B" "$C_R" "$C_GR$C_B" "$C_R"
    printf '  %s│%s   VM %s%s%s « %s » · sur %s · ⏱ durée totale %s%s%s\n' "$C_GR$C_B" "$C_R" "$C_CY" "$vmid" "$C_R" "$srcname" "$STORAGE" "$C_B" "$_dtxt" "$C_R"
    [ "$diskbus" = sata ] && printf '  %s│%s   %s ⚠ REPLI SATA %s %sdisque en sata0 (pas virtio-scsi) — bascule possible plus tard.%s\n' "$C_GR$C_B" "$C_R" $'\e[1;43;30m' "$C_R" "$C_YE" "$C_R"
    printf '  %s└%s%s\n'   "$C_GR$C_B" "$_bar" "$C_R"
  else
    printf '  %s┌%s%s\n'   "$C_YE" "$_bar" "$C_R"
    printf '  %s│%s   ✔ Import terminé (VM %s) — %snon validé%s, à finaliser plus tard.  ⏱ %s\n' "$C_YE" "$C_R" "$vmid" "$C_B" "$C_R" "$_dtxt"
    printf '  %s└%s%s\n'   "$C_YE" "$_bar" "$C_R"
  fi
  return 0
}

# vérification post-migration d'une VM (agent, IP, HA)
check_vm() {
  local id="$1"; [ -z "$id" ] && { echo "Usage: $0 check <vmid>"; return 1; }
  qm config "$id" >/dev/null 2>&1 || { echo "VM $id inexistante."; return 1; }
  echo "VM $id « $(qm config "$id" | awk -F': ' '/^name:/{print $2; exit}') » — état: $(qm status "$id" 2>/dev/null | awk '{print $2}')"
  echo -n "  Agent qemu : "
  if qm agent "$id" ping >/dev/null 2>&1; then echo "${C_GR}OK (répond)${C_R}"
  else echo "${C_YE}ne répond pas${C_R} (VM éteinte, firstboot/reboot en cours, ou agent pas encore installé)"; fi
  echo "  IP(s) détectée(s) :"
  qm agent "$id" network-get-interfaces 2>/dev/null | grep -oE '"ip-address"[^,]*"[0-9.]+"' | grep -oE '[0-9]+\.[0-9.]+' | grep -v '^127\.' | sed 's/^/     /' || true
  echo "  HA : $(ha-manager status 2>/dev/null | grep -E "vm:$id\b" || echo 'non géré')"
}


# Exécute un script PowerShell dans l'invité via l'agent et renvoie sa SORTIE STD décodée.
# -EncodedCommand (UTF-16LE/base64) = aucun souci de guillemets/échappement ; out-data extrait en JSON via python3.
_guest_ps_out() {  # $1=vmid  $2=script PowerShell
  local b64; b64=$(printf '%s' "$2" | iconv -f UTF-8 -t UTF-16LE 2>/dev/null | base64 -w0)
  qm guest exec "$1" --timeout 60 -- powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand "$b64" 2>/dev/null \
    | python3 -c 'import sys,json
try:
 d=json.load(sys.stdin); sys.stdout.write(d.get("out-data","") or "")
except Exception: pass'
}

# Assignation GUIDÉE des IP statiques sur une VM Windows MULTI-CARTES (par MAC, jamais de pari).
# Liste les cartes virtio (MAC+bridge, depuis qm config) et les IP statiques orphelines (registre, via l'agent),
# l'opérateur associe chaque IP à sa carte, application via l'agent (purge fantômes incluse). Mono-carte : le
# firstboot l'a déjà fait — utile surtout au-delà d'une carte, ou pour corriger une assignation.
winnet() {
  local vmid="$1"; [ -n "$vmid" ] || { echo "Usage: $0 winnet <vmid>"; return 1; }
  command -v python3 >/dev/null 2>&1 && command -v iconv >/dev/null 2>&1 || { echo "${C_YE}⚠ winnet nécessite python3 + iconv sur l'hôte (extraction agent). Installe-les puis relance.${C_R}"; return 1; }
  qm config "$vmid" >/dev/null 2>&1 || { echo "VM $vmid inexistante."; return 1; }
  [ "$(qm status "$vmid" 2>/dev/null | awk '{print $2}')" = running ] || { echo "VM $vmid arrêtée — démarre-la d'abord : ${C_CY}qm start $vmid${C_R}"; return 1; }
  qm agent "$vmid" ping >/dev/null 2>&1 || { echo "Agent qemu muet — la prép invité a-t-elle tourné ? (${C_CY}$0 check $vmid${C_R})"; return 1; }

  # 1) cartes Proxmox : index / MAC / bridge (autorité = qm config)
  local -a NIDX NMAC NBR; local line idx mac br
  while IFS= read -r line; do
    idx=$(printf '%s' "$line" | sed -nE 's/^net([0-9]+):.*/\1/p')
    mac=$(printf '%s' "$line" | grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | head -1)
    br=$(printf '%s' "$line"  | sed -nE 's/.*bridge=([^,]+).*/\1/p')
    [ -n "$idx" ] && { NIDX+=("$idx"); NMAC+=("$mac"); NBR+=("$br"); }
  done < <(qm config "$vmid" | grep -iE '^net[0-9]+:')
  [ "${#NIDX[@]}" -ge 1 ] || { echo "Aucune carte réseau sur la VM $vmid."; return 1; }

  # 2) découverte invité : IP statiques orphelines (EnableDHCP=0 + IP valide)
  local disco; disco=$(_guest_ps_out "$vmid" '
foreach($a in (Get-NetAdapter -Physical -ErrorAction SilentlyContinue)){ "A`t$($a.MacAddress)`t$($a.Name)`t$($a.Status)" }
$base="HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces"
Get-ChildItem $base -ErrorAction SilentlyContinue | ForEach-Object { $p=Get-ItemProperty $_.PSPath; if($p.EnableDHCP -eq 0 -and $p.IPAddress -and (@($p.IPAddress)[0]) -and (@($p.IPAddress)[0]) -ne "0.0.0.0"){ "S`t$(@($p.IPAddress)[0])`t$(@($p.SubnetMask)[0])`t$(@($p.DefaultGateway)[0])`t$($p.NameServer)" } }')
  local -a SIP SMASK SGW SDNS; local tag a b c d
  while IFS=$'\t' read -r tag a b c d; do
    [ "$tag" = S ] || continue
    SIP+=("$a"); SMASK+=("$b"); SGW+=("$c"); SDNS+=("$d")
  done < <(printf '%s\n' "$disco" | tr -d '\r')

  echo
  echo "${C_HK}╶─ Assignation IP multi-cartes — VM $vmid ──────────────────╴${C_R}"
  echo "  Cartes virtio de la VM :"
  local i; for i in "${!NIDX[@]}"; do printf '    %s[%s]%s MAC %s  bridge %s%s%s\n' "$C_HK" "${NIDX[$i]}" "$C_R" "${NMAC[$i]}" "$C_CY" "${NBR[$i]}" "$C_R"; done
  if [ "${#SIP[@]}" -eq 0 ]; then
    echo "  ${C_YE}Aucune IP statique orpheline trouvée${C_R} (DHCP, ou IP déjà appliquées). Rien à faire."
    echo "${C_HK}╶───────────────────────────────────────────────────────────╴${C_R}"; return 0
  fi
  local letters=(a b c d e f g h i j); echo "  IP statiques orphelines trouvées (registre) :"
  for i in "${!SIP[@]}"; do printf '    %s(%s)%s %s mask %s gw %s dns %s\n' "$C_GR" "${letters[$i]}" "$C_R" "${SIP[$i]}" "${SMASK[$i]}" "${SGW[$i]:-—}" "${SDNS[$i]:-—}"; done
  echo "${C_HK}╶───────────────────────────────────────────────────────────╴${C_R}"

  # 3) saisie : pour chaque carte, quelle lettre d'IP (Entrée = ignorer)
  local -a A_MAC A_IP A_MASK A_GW A_DNS; local ans li used=" "
  for i in "${!NIDX[@]}"; do
    read -r -p "  Carte [${NIDX[$i]}] (MAC ${NMAC[$i]}, ${NBR[$i]}) : quelle IP ? [lettre / Entrée=ignorer] : " ans
    [ -z "$ans" ] && continue
    li=-1; local k; for k in "${!letters[@]}"; do [ "${letters[$k]}" = "${ans,,}" ] && { li=$k; break; }; done
    if [ "$li" -lt 0 ] || [ -z "${SIP[$li]:-}" ]; then echo "    ${C_YE}⚠ lettre invalide — carte ignorée.${C_R}"; continue; fi
    case "$used" in *" $li "*) echo "    ${C_YE}⚠ IP ($ans) déjà assignée à une autre carte — ignorée.${C_R}"; continue ;; esac
    used="$used$li "
    A_MAC+=("${NMAC[$i]}"); A_IP+=("${SIP[$li]}"); A_MASK+=("${SMASK[$li]}"); A_GW+=("${SGW[$li]}"); A_DNS+=("${SDNS[$li]}")
  done
  [ "${#A_MAC[@]}" -ge 1 ] || { echo "  Aucune assignation — rien appliqué."; return 0; }

  # 4) confirmation
  echo "  ${C_B}Récapitulatif à appliquer :${C_R}"
  for i in "${!A_MAC[@]}"; do printf '    MAC %s ← %s gw %s dns %s\n' "${A_MAC[$i]}" "${A_IP[$i]}" "${A_GW[$i]:-—}" "${A_DNS[$i]:-—}"; done
  local ok; read -r -p "  Appliquer via l'agent ? [o/N] : " ok
  [[ "${ok,,}" =~ ^o ]] || { echo "  Annulé."; return 0; }

  # 5) application dans l'invité (par MAC) — purge des fantômes puis pose IP/passerelle/DNS sur la carte qui matche
  local ps='$ErrorActionPreference="Continue"
Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Unknown" } | ForEach-Object { & pnputil /remove-device $_.InstanceId 2>&1 | Out-Null }
function ApplyMac($mac,$ip,$mask,$gw,$dns){
  $nmac=($mac -replace "[:-]","").ToUpper()
  $a=Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { ($_.MacAddress -replace "[:-]","").ToUpper() -eq $nmac } | Select-Object -First 1
  if(-not $a){ Write-Output "KO $mac : carte introuvable"; return }
  $pfx=(((($mask -split "\.")|ForEach-Object{[Convert]::ToString([int]$_,2)}) -join "") -replace "0","").Length
  Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
  try {
    if($gw -and $gw -ne ""){ New-NetIPAddress -InterfaceIndex $a.ifIndex -IPAddress $ip -PrefixLength $pfx -DefaultGateway $gw -ErrorAction Stop | Out-Null }
    else { New-NetIPAddress -InterfaceIndex $a.ifIndex -IPAddress $ip -PrefixLength $pfx -ErrorAction Stop | Out-Null }
    if($dns -and $dns -ne ""){ Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses ($dns -split "[ ,]+") -ErrorAction SilentlyContinue }
    Write-Output "OK $ip -> $($a.Name)"
  } catch { Write-Output "KO $ip : $_" }
}
'
  local qm_ qi_ qk_ qg_ qd_
  for i in "${!A_MAC[@]}"; do
    # échappement PowerShell : ' -> '' (les valeurs DNS/IP viennent du registre invité, jamais de confiance aveugle)
    qm_=${A_MAC[$i]//\'/\'\'}; qi_=${A_IP[$i]//\'/\'\'}; qk_=${A_MASK[$i]//\'/\'\'}; qg_=${A_GW[$i]//\'/\'\'}; qd_=${A_DNS[$i]//\'/\'\'}
    ps+="ApplyMac '${qm_}' '${qi_}' '${qk_}' '${qg_}' '${qd_}'"$'\n'
  done
  echo "  ${C_GR}→ Application via l'agent...${C_R}"
  local res; res=$(_guest_ps_out "$vmid" "$ps" | tr -d '\r')
  printf '%s\n' "$res" | sed -E "s/^OK /    ${C_GR}✓${C_R} /; s/^KO /    ${C_YE}✗${C_R} /"
  echo "  ${C_D}IP vues par l'agent : $(qm agent "$vmid" network-get-interfaces 2>/dev/null | grep -oE '"ip-address" : "[0-9.]+"' | grep -vE '127\.0\.0|169\.254' | grep -oE '[0-9.]+' | paste -sd' ' || echo '—')${C_R}"
}


# (re)joue la préparation Windows sur une VM EXISTANTE (rattrapage) : ré-injection des pilotes virtio par
# virt-v2v + firstboot minimal. La VM doit être ARRÊTÉE (virt-v2v/virt-customize modifient le disque hors-ligne).
winprep() {
  local vmid="$1"; [ -n "$vmid" ] || { echo "Usage: $0 winprep <vmid>"; return 1; }
  qm config "$vmid" >/dev/null 2>&1 || { echo "VM $vmid inexistante."; return 1; }
  [ "$(qm status "$vmid" 2>/dev/null | awk '{print $2}')" = stopped ] || { echo "Arrête d'abord la VM : ${C_CY}qm shutdown $vmid${C_R} (virt-v2v modifie le disque hors-ligne)."; return 1; }
  local bootvol bootpath
  bootvol=$(qm config "$vmid" | awk '/^scsi0:/{print $2}' | cut -d, -f1)
  [ -z "$bootvol" ] && bootvol=$(qm config "$vmid" | awk '/^sata0:/{print $2}' | cut -d, -f1)
  [ -n "$bootvol" ] || { echo "Pas de disque scsi0/sata0 sur $vmid."; return 1; }
  bootpath=$(pvesm path "$bootvol" 2>/dev/null)
  [ -f "$bootpath" ] || { echo "Chemin disque introuvable pour $bootvol."; return 1; }
  echo "→ (Ré)injection Windows (virt-v2v + firstboot) sur VM $vmid ..."
  if win_v2v "$bootpath"; then
    win_prep "$bootpath"
    echo "${C_GR}✓ Pilotes virtio injectés + firstboot.${C_R} Si le disque est encore en SATA, bascule-le en virtio-scsi :"
    echo "   ${C_CY}qm set $vmid --scsi0 ${bootvol},aio=threads,cache=${WIN_DISK_CACHE},discard=on,iothread=1,ssd=1 --delete sata0 --boot order=scsi0${C_R}  puis démarre."
  else
    echo "${C_YE}⚠ Injection virt-v2v échouée (voir ci-dessus).${C_R}"
  fi
}

# ============================ PREFLIGHT ============================
# Vérifie dépendances, configuration et accès, sans rien modifier. Code retour 0 = prêt (avertissements possibles).
preflight() {
  local ok=0 c
  _pf() { case "$1" in ok) printf '  %s✓%s %s\n' "$C_GR" "$C_R" "$2";; warn) printf '  %s⚠%s %s\n' "$C_YE" "$C_R" "$2";; ko) printf '  %s✗%s %s\n' "$C_RD" "$C_R" "$2"; ok=1;; esac; }
  echo "${C_B}Configuration${C_R}  ${C_D}(${CONF_FILE:-aucun fichier de conf — valeurs par défaut/env})${C_R}"
  [ -n "$ESXI_HOST" ] && _pf ok "ESXI_HOST=$ESXI_HOST" || _pf ko "ESXI_HOST vide (conf, env, ou stockage ESXi Proxmox)"
  [ -s "$PW_FILE" ] && _pf ok "mot de passe ESXi : $PW_FILE" || _pf ko "fichier mot de passe absent/vide : $PW_FILE"
  if [ "${#NFSMAP[@]}" -gt 0 ]; then _pf ok "NFSMAP : ${#NFSMAP[@]} datastore(s)"
  elif [ "$HTTPS_FALLBACK" = 1 ]; then _pf warn "NFSMAP vide : tout passera en HTTPS mono-flux (lent, sollicite hostd)"
  else _pf ko "NFSMAP vide et HTTPS_FALLBACK=0 : aucun datastore importable"; fi
  _pf ok "repli HTTPS mono-flux : $([ "$HTTPS_FALLBACK" = 1 ] && echo "activé${HTTPS_LIMIT_RATE:+, bridé à ${HTTPS_LIMIT_RATE}/s}" || echo désactivé)"
  [ "${#NETMAP[@]}" -gt 0 ] && _pf ok "NETMAP : ${#NETMAP[@]} réseau(x)" || _pf warn "NETMAP vide : bridges devinés (homonyme/approx) sinon $LINUX_BRIDGE/$WINDOWS_BRIDGE"
  _pf ok "CPU=$CPU_MODEL · disque=$DISK_FORMAT · cache lin/win=$LINUX_DISK_CACHE/$WIN_DISK_CACHE · HA=$HA_DEFAULT · bridges=$LINUX_BRIDGE/$WINDOWS_BRIDGE"
  echo "${C_B}Outils${C_R}"
  for c in qm pvesh pvesm qemu-img curl mount.nfs numfmt; do command -v "$c" >/dev/null 2>&1 && _pf ok "$c" || _pf ko "$c manquant"; done
  [ "$HAVE_GOVC" = 1 ] && _pf ok "govc (arrêt propre, quarantaine, multi-hôtes)" || _pf warn "govc absent : pas d'arrêt auto ni de quarantaine de la source (https://github.com/vmware/govmomi)"
  for c in virt-customize guestfish; do command -v "$c" >/dev/null 2>&1 && _pf ok "$c" || _pf warn "$c absent (apt install libguestfs-tools) : pas de prépa invité"; done
  command -v virt-v2v-in-place >/dev/null 2>&1 && _pf ok "virt-v2v-in-place" || _pf warn "virt-v2v absent (installé automatiquement au 1er import Windows)"
  command -v ntfsfix >/dev/null 2>&1 && _pf ok "ntfs-3g" || _pf warn "ntfs-3g absent (apt install ntfs-3g) : nettoyage NTFS Windows impossible"
  [ -n "$VIRTIO_WIN_ISO" ] && [ -f "$VIRTIO_WIN_ISO" ] && _pf ok "ISO virtio-win : $VIRTIO_WIN_ISO" || _pf warn "ISO virtio-win introuvable : prépa Windows désactivée (déposer virtio-win*.iso sur un stockage ISO)"
  echo "${C_B}Stockage cible${C_R}"
  local st; st=$(shared_image_storages | tr '\n' ' ')
  [ -n "$st" ] && _pf ok "candidats : $st" || _pf warn "aucun stockage d'images détecté → repli TARGET_STORAGE=$TARGET_STORAGE"
  echo "${C_B}Accès${C_R}"
  if [ -n "$ESXI_HOST" ] && [ -s "$PW_FILE" ]; then
    local code; code=$(curl -sk -o /dev/null -m 10 -w '%{http_code}' -u "${ESXI_USER}:$(cat "$PW_FILE")" "https://${ESXI_HOST}/folder?dcPath=${DCPATH}")
    [ "$code" = 200 ] && _pf ok "ESXi https://$ESXI_HOST : authentifié" || _pf ko "ESXi https://$ESXI_HOST : HTTP $code (réseau, identifiants, DCPATH ?)"
  fi
  local ds srv; for ds in "${!NFSMAP[@]}"; do srv="${NFSMAP[$ds]%%:*}"
    case "${NFSMAP[$ds]}" in /*)   # chemin local déjà monté par l'opérateur (ex. VMFS iSCSI/FC via vmfs6-fuse)
      [ -d "${NFSMAP[$ds]}" ] && _pf ok "local $ds ← ${NFSMAP[$ds]}" || _pf ko "chemin local absent : ${NFSMAP[$ds]} ($ds)"; continue;; esac
    if command -v showmount >/dev/null 2>&1 && timeout 10 showmount -e "$srv" 2>/dev/null | grep -q "^${NFSMAP[$ds]#*:}[[:space:]]"; then _pf ok "NFS $ds ← ${NFSMAP[$ds]} (export visible)"
    elif timeout 5 bash -c "</dev/tcp/$srv/2049" 2>/dev/null; then _pf warn "NFS $ds ← ${NFSMAP[$ds]} : serveur joignable, export non vérifié (showmount absent/filtré)"
    else _pf ko "NFS $ds ← ${NFSMAP[$ds]} : $srv:2049 injoignable"; fi
  done
  echo; [ "$ok" = 0 ] && echo "${C_GR}Prêt.${C_R}" || echo "${C_RD}Des points bloquants sont à corriger.${C_R}"
  return $ok
}

# ============================ VERROU MONO-OPÉRATEUR ============================
# Empêche DEUX migrations simultanées (corruption disque / NFS / état ESXi). Verrou LOCAL au nœud (lancer les imports depuis un seul nœud),
# liveness par kill -0, déverrouillage forcé = kill du process concurrent AVEC avertissement fort. "Détenu par
# session" : la navigation menu pose le verrou et ses imports-enfants (exec/subshell) en HÉRITENT via
# ESXI_LOCK_OWNED → aucun blocage interne. Fichier sur /run (tmpfs) → auto-nettoyé au reboot. Non bloquant à écrire.
LOCKFILE="/run/esxi-import.lock"; LOCK_HELD=0
_lockf() { sed -n "s/^$1=//p" "$LOCKFILE" 2>/dev/null | head -1; }
release_lock() { [ "$LOCK_HELD" = 1 ] || return 0; [ "$(_lockf pid)" = "$$" ] && rm -f "$LOCKFILE" 2>/dev/null; LOCK_HELD=0; }
_cleanup() { nfs_umount "${NFSMP:-}"; release_lock; }      # nettoyage commun : démonte le NFS RO + lève notre verrou
_lock_show() {
  printf '   %sOpérateur%s %s   %sdepuis%s %s   %stty%s %s\n' "$C_D" "$C_R" "$(_lockf user)" "$C_D" "$C_R" "$(_lockf ip)" "$C_D" "$C_R" "$(_lockf tty)"
  printf '   %sPID%s %s   %sdémarré%s %s\n' "$C_D" "$C_R" "$(_lockf pid)" "$C_D" "$C_R" "$(_lockf start)"
  printf '   %sAction%s %s\n' "$C_D" "$C_R" "$(_lockf action)"
}
acquire_lock() {   # $1 = description de l'action ; bloque si un autre process vivant détient le verrou
  trap _cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM    # armé MÊME si on hérite (pour démonter le NFS)
  [ -n "${ESXI_LOCK_OWNED:-}" ] && return 0                        # déjà détenu par ma session (process ancêtre)
  local lpid; lpid=$(_lockf pid)
  if [ -n "$lpid" ] && [ "$lpid" != "$$" ] && kill -0 "$lpid" 2>/dev/null; then
    local vu vi vt vs va; vu=$(_lockf user); vi=$(_lockf ip); vt=$(_lockf tty); vs=$(_lockf start); va=$(_lockf action)
    printf '\n %s ⛔ MIGRATION DÉJÀ EN COURS — lancement bloqué %s\n' "$C_RD$C_B"$'\e[7m' "$C_R"
    printf "   %sOpérateur%s %s   %sdepuis%s %s   %stty%s %s\n" "$C_D" "$C_R" "$vu" "$C_D" "$C_R" "$vi" "$C_D" "$C_R" "$vt"
    printf "   %sPID%s %s   %sdémarré%s %s   %sAction%s %s\n" "$C_D" "$C_R" "$lpid" "$C_D" "$C_R" "$vs" "$C_D" "$C_R" "$va"
    if [ ! -t 0 ] || [ "${AUTO:-0}" = 1 ]; then
      printf "   %srefus : un autre opérateur migre déjà (mode non interactif). Déverrouillage : %s unlock%s\n" "$C_YE" "$0" "$C_R"; exit 1
    fi
    printf "\n   %s⚠ DÉVERROUILLAGE FORCÉ%s : tue le process %s (migration EN COURS).\n" "$C_RD$C_B" "$C_R" "$lpid"
    printf "     %sRisque : VM à moitié migrée, disque/NFS verrouillé. À n'utiliser que si l'autre session est morte/abandonnée.%s\n" "$C_YE" "$C_R"
    local ans; read -r -p "$(printf "   Tape %sFORCE%s pour tuer + continuer, ou Entrée pour annuler : " "$C_RD$C_B" "$C_R")" ans
    [ "$ans" = "FORCE" ] || { echo "   Annulé."; exit 1; }
    echo "   → kill $lpid…"; kill "$lpid" 2>/dev/null; sleep 3; kill -0 "$lpid" 2>/dev/null && { kill -9 "$lpid" 2>/dev/null; sleep 1; }
    rm -f "$LOCKFILE" 2>/dev/null
    printf "   %s⚠ Process concurrent tué, verrou levé. VÉRIFIE l'état de la VM qu'il migrait : %s%s\n" "$C_YE" "$va" "$C_R"
  fi
  local ip tty_ now
  ip="${SSH_CLIENT%% *}"; [ -n "$ip" ] || ip="${SSH_CONNECTION%% *}"; [ -n "$ip" ] || ip="console/local"
  tty_=$(tty 2>/dev/null); [ -n "$tty_" ] || tty_="?"; now=$(date '+%F %T')
  printf 'pid=%s\nuser=%s\nip=%s\ntty=%s\nstart=%s\naction=%s\n' "$$" "$(id -un 2>/dev/null)" "$ip" "$tty_" "$now" "${1:-?}" > "$LOCKFILE" 2>/dev/null \
    || { box_warn "verrou non écrit ($LOCKFILE) — on continue sans."; return 0; }
  LOCK_HELD=1; export ESXI_LOCK_OWNED=$$
}

case "${1:-}" in
  ""|menu)   acquire_lock "menu / navigation"; menu_vms ;;
  list)      list_vms ;;
  search)    shift; search_vms "$@" ;;
  import|migrate)
    _cmd="$1"; shift
    [ "$_cmd" = migrate ] && export AUTO=1   # mode hands-off : aucune question, tout automatique
    # Auto-détection de l'hôte propriétaire (sauf si ESXI_HOST forcé par l'utilisateur).
    if [ -z "$USER_SET_HOST" ] && [ "$HAVE_GOVC" = 1 ] && [ -n "${1:-}" ]; then
      hits=$(find_vm_host "$1"); nh=$(printf '%s' "$hits" | grep -c .)
      if [ "$nh" -eq 1 ]; then
        IFS=$'\t' read -r _hip _hpw _hn <<< "$hits"
        echo "→ « $1 » localisée sur ${_hn} (${_hip}) — bascule automatique sur cet hôte." >&2
        exec env AUTO="$AUTO" ESXI_HOST="$_hip" PW_FILE="$_hpw" "$0" import "$1"
      elif [ "$nh" -eq 0 ]; then
        echo "⛔ « $1 » introuvable dans l'inventaire des hôtes ESXi ($(esxi_hosts | awk '{printf "%s ",$1}')). Vérifie le nom exact."; exit 1
      else
        echo "⛔ « $1 » trouvée sur PLUSIEURS hôtes :"; printf '%s\n' "$hits" | awk -F'\t' '{print "   - "$3" ("$1")"}'
        echo "   Lève l'ambiguïté : ESXI_HOST=<ip> PW_FILE=<pw> $0 import \"$1\""; exit 1
      fi
    fi
    acquire_lock "import « ${1:-tout} »"   # verrou : refuse si une autre migration tourne (hérité si lancé depuis le menu)
    import_vm "${1:-}" ;;
  preflight) preflight; exit $? ;;
  check)     shift; check_vm "${1:-}" ;;
  state)     shift; state_vm "${1:-}" ;;
  winprep)   shift; winprep "${1:-}" ;;
  winnet)    shift; winnet "${1:-}" ;;
  lock)      if [ -f "$LOCKFILE" ] && kill -0 "$(_lockf pid)" 2>/dev/null; then
               printf '%s🔒 verrou ACTIF%s\n' "$C_RD$C_B" "$C_R"; _lock_show
             else echo "🔓 aucune migration en cours."; [ -f "$LOCKFILE" ] && echo "   (verrou périmé présent → récupéré au prochain lancement)"; fi ;;
  unlock)    if [ ! -f "$LOCKFILE" ]; then echo "🔓 aucun verrou."; exit 0; fi
             _ulp=$(_lockf pid)
             if kill -0 "$_ulp" 2>/dev/null; then
               printf '%s🔒 migration EN COURS (PID %s)%s\n' "$C_RD$C_B" "$_ulp" "$C_R"; _lock_show
               read -r -p "$(printf '   Tape %sFORCE%s pour TUER le process et lever le verrou, sinon Entrée : ' "$C_RD$C_B" "$C_R")" _a
               [ "$_a" = FORCE ] || { echo "   Annulé."; exit 1; }
               kill "$_ulp" 2>/dev/null; sleep 3; kill -0 "$_ulp" 2>/dev/null && kill -9 "$_ulp" 2>/dev/null
               printf '   %s⚠ Process tué — vérifie l'\''état de la VM migrée (%s).%s\n' "$C_YE" "$(_lockf action)" "$C_R"
             else echo "   (verrou périmé, process déjà mort)"; fi
             rm -f "$LOCKFILE"; echo "🔓 verrou levé." ;;
  *) echo "Usage: $0 [menu] | preflight | list | search <motif> [filtres] | state <nom> | migrate \"<NomVM>\" (auto) | import \"<NomVM>\" | check <vmid> | winprep <vmid> | winnet <vmid> | lock | unlock" ;;
esac
