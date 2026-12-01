#!/usr/bin/env bash
# =============================================================================
#  wg-pi — Serveur VPN WireGuard « clé en main » pour Raspberry Pi
#
#  Pour : Raspberry Pi OS / Debian 11, 12, 13 (et dérivés comme Ubuntu)
#  But  : tout installer et configurer avec des réglages sûrs, en guidant
#         pas à pas, y compris pour ouvrir le port sur la box.
#
#  Installation :  curl -fsSL https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh | sudo bash
#            ou :  sudo bash wg-pi.sh   (depuis le fichier téléchargé)
#  Ensuite      :  sudo wg-pi          (menu)
#                  sudo wg-pi help     (toutes les commandes)
#
#  Projet : https://github.com/y0uls/WireGuard-RP — Licence MIT
# =============================================================================

set -uo pipefail
umask 077

readonly WGPI_VERSION="1.10.0"
readonly WGPI_GH="y0uls/WireGuard-RP"
readonly WGPI_BRANCH="main"
readonly WGPI_REPO="https://github.com/$WGPI_GH"
readonly WGPI_DEFAULT_URL="https://raw.githubusercontent.com/$WGPI_GH/$WGPI_BRANCH/wg-pi.sh"
# Adresse de la dernière version (modifiable pour un fork : WGPI_URL=… sudo -E wg-pi update)
readonly WGPI_URL="${WGPI_URL:-$WGPI_DEFAULT_URL}"
# Fichier lancé, capturé hors de toute fonction : vide si le script arrive par un pipe
# (dans une fonction, BASH_SOURCE[0] vaudrait alors « main » et pourrait désigner un fichier ./main)
readonly WGPI_SELF="${BASH_SOURCE[0]:-}"
readonly WG_IF="wg0"
readonly WG_DIR="/etc/wireguard"
readonly WG_CONF="$WG_DIR/$WG_IF.conf"
readonly STATE_DIR="/etc/wg-pi"
readonly SETTINGS_FILE="$STATE_DIR/settings.conf"
readonly CLIENTS_DIR="$STATE_DIR/clients"
readonly FW_SCRIPT="$STATE_DIR/firewall.sh"
readonly DUCKDNS_FILE="$STATE_DIR/duckdns.conf"
readonly SYSCTL_FILE="/etc/sysctl.d/99-wg-pi.conf"
readonly UNATTENDED_FILE="/etc/apt/apt.conf.d/51wg-pi-unattended"
readonly BIN_PATH="/usr/local/sbin/wg-pi"
readonly UNIT_DIR="/etc/systemd/system"
readonly LOG_FILE="/var/log/wg-pi.log"
readonly LOCK_FILE="/run/wg-pi.lock"
readonly MARK="### Client:"
readonly KEEPALIVE=25
# Génération du pare-feu généré. À incrémenter dès que write_firewall_script change :
# c'est ce qui déclenche la migration d'une installation existante par « wg-pi update ».
readonly FW_GEN=7
# Groupes, ressources et règles d'accès (sudo wg-pi group / resource / access)
readonly ACCESS_FILE="$STATE_DIR/access.conf"
readonly ACCESS_VER=1
readonly ACCESS_ALL="tous"      # identifiant du groupe virtuel « tous les appareils »
# Chemin séparé pour que les tests puissent le rediriger : le garde-fou SSH doit être
# vérifiable sans toucher à la configuration réelle de la machine.
readonly SSHD_CONFIG="/etc/ssh/sshd_config"
# Instantané du pare-feu et minuteur d'annulation : dans /run, donc effacés au
# redémarrage — c'est voulu, un instantané périmé serait pire que pas d'instantané.
readonly ACCESS_SNAP="/run/wg-pi/access-snapshot"
# Le relevé des mises à jour vit dans /run et NON dans STATE_DIR : « wg-pi backup » empaquette
# STATE_DIR entier et « restore » le réinstalle tel quel, éventuellement sur un AUTRE Pi. Le
# panneau afficherait alors un compte de paquets et une version de WireGuard venus d'ailleurs,
# sous un horodatage qui les ferait passer pour frais.
readonly SYS_DIR="/run/wg-pi"
readonly SYS_FILE="/run/wg-pi/systeme.json"
# Posé par les mises à jour quand un paquet déjà installé ne prendra effet qu'au
# redémarrage (noyau, libc, systemd). Nommé plutôt qu'écrit en dur aux six endroits qui le
# lisent : les tests le redirigent comme ils redirigent STATE_DIR, et écrire dans le VRAI
# /run depuis un test serait dangereux sur un Pi en service.
readonly REBOOT_FILE="/run/reboot-required"
readonly ACCESS_ROLLBACK_UNIT="wg-pi-access-rollback"
# La confirmation, elle, doit SURVIVRE au redémarrage : dans STATE_DIR, pas dans /run.
readonly ACCESS_CONFIRMED="$STATE_DIR/access-confirme"
readonly STEPS=7
# Interface web d'administration (sudo wg-pi web)
readonly WEB_CONF="$STATE_DIR/web.conf"
readonly WEB_DIR="$STATE_DIR/web"
readonly WEB_UNIT="wg-pi-web.service"
readonly WEB_DEFAULT_PORT=51821
# Porte du réveil par raccourci (HTTP simple, dans le tunnel seulement) : 51822 ou le suivant
# libre, jamais le port du panneau.
readonly WAKE_DEFAULT_PORT=51822

# Réglages enregistrés dans $SETTINGS_FILE (valeurs par défaut ci-dessous)
WG_PORT=51820
WG_NET4=""            # 3 premiers octets du réseau VPN (/24), ex. 10.8.0
WG_NET6=""            # préfixe IPv6 privé (ULA, /64), ex. fd12:3456:789a::
IPV6_ON=0             # adresses IPv6 dans le tunnel
IPV6_NAT=0            # le Pi a une IPv6 publique : il relaie aussi l'IPv6
LAN_IF="" LAN_IP="" LAN_PREFIX="" LAN_GW="" LAN_NET="" LAN_MAC=""
ENDPOINT=""           # adresse publique (IP ou nom) contactée par les appareils
CLIENT_DNS=""
DEFAULT_ROUTE="full"  # full = tout le trafic par la maison, split = réseau maison seulement
SERVER_PUBKEY=""
DDNS="none"           # none | duckdns
UPNP=0
UNATTENDED=0
ISP=""
IP_MODE=""            # static | reserve | nm | later
REACH="unknown"       # ok | cgnat | unknown : la box peut-elle recevoir une connexion entrante ?

# État pendant l'exécution
AUTO=0
TTY=""
PUBLIC_IP=""
UPNP_OK=0
REACH_WHY=""          # phrase qui explique l’indice retenu par detect_reachability
DNS_LOCAL=0
LOCAL_DNS_ADDR="" LOCAL_DNS_NAME="" LOCAL_DNS_KNOWN=0
DUCKDNS_DOMAIN="" DUCKDNS_TOKEN=""
OPT_ENDPOINT="" OPT_PORT="" OPT_CLIENT=""
EXPORT_PATH=""
APT_UPDATED=0

# ----------------------------------------------------------------------------
# Affichage
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  BOLD=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' CYAN=$'\e[36m' RESET=$'\e[0m'
else
  BOLD="" DIM="" RED="" GREEN="" YELLOW="" CYAN="" RESET=""
fi

info()  { printf '%s\n' "${CYAN}➜${RESET} $*"; }
ok()    { printf '%s\n' "${GREEN}✔${RESET} $*"; }
warn()  { printf '%s\n' "${YELLOW}⚠  $*${RESET}"; }
fail()  { printf '%s\n' "${RED}✖ $*${RESET}" >&2; }
die()   { fail "$*"; exit 1; }
title() { printf '\n%s\n\n' "${BOLD}${CYAN}━━━━ $* ━━━━${RESET}"; }
txt()   { printf '%s\n' "$@"; }

# pad <texte> <largeur> : complète avec des espaces. Compte les caractères, pas les octets,
# quelle que soit la locale (les octets de suite UTF-8 0x80-0xBF ne sont pas comptés).
pad() {
  local LC_ALL=C s=${1//[$'\x80'-$'\xbf']/}
  printf '%s%*s' "$1" $(( $2 > ${#s} ? $2 - ${#s} : 0 )) ""
}
kv()  { printf '   %s %s\n' "$(pad "$1" 22)" "${BOLD}$2${RESET}"; }

# ----------------------------------------------------------------------------
# Questions (lues sur le terminal, même si le script arrive par un pipe)
# ----------------------------------------------------------------------------
init_input() {
  if [[ -t 0 ]]; then
    TTY=/dev/stdin
  elif (exec </dev/tty) 2>/dev/null; then
    TTY=/dev/tty
  else
    TTY=""
  fi
}

interactive() { (( ! AUTO )) && [[ -n $TTY ]]; }

trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

# ask <variable> <question> [défaut]
ask() {
  local _ask_var=$1 _ask_q=$2 _ask_def=${3-} _ask_ans=""
  if interactive; then
    printf '%s ' "${BOLD}?${RESET} ${_ask_q}${_ask_def:+ ${DIM}[${_ask_def}]${RESET}}"
    IFS= read -r _ask_ans <"$TTY" || _ask_ans=""
    _ask_ans=$(trim "$_ask_ans")
    _ask_ans=${_ask_ans:-$_ask_def}
  else
    _ask_ans=$_ask_def
    printf '%s\n' "${BOLD}?${RESET} ${_ask_q} ${DIM}→ ${_ask_def:-(vide)}${RESET}"
  fi
  printf -v "$_ask_var" '%s' "$_ask_ans"
}

# ask_yn <question> <o|n> : code retour 0 = oui
ask_yn() {
  local _q=$1 _def=${2:-o} _ans _hint="o/N"
  [[ $_def == o ]] && _hint="O/n"
  while true; do
    if interactive; then
      printf '%s ' "${BOLD}?${RESET} $_q ${DIM}[$_hint]${RESET}"
      IFS= read -r _ans <"$TTY" || _ans=""
      _ans=$(trim "$_ans")
      _ans=${_ans:-$_def}
    else
      _ans=$_def
      printf '%s\n' "${BOLD}?${RESET} $_q ${DIM}→ $([[ $_def == o ]] && echo oui || echo non)${RESET}"
    fi
    case ${_ans,,} in
      o|oui|y|yes) return 0 ;;
      n|non|no)    return 1 ;;
      *) warn "Répondez par o (oui) ou n (non)." ;;
    esac
  done
}

# choose <variable> <question> <n° par défaut> <choix 1> <choix 2> ...
choose() {
  local _var=$1 _q=$2 _def=$3 _i _ans
  shift 3
  printf '%s\n' "${BOLD}?${RESET} $_q"
  for (( _i = 1; _i <= $#; _i++ )); do
    printf '    %s %s\n' "${BOLD}${_i})${RESET}" "${!_i}"
  done
  while true; do
    ask _ans "  Votre choix" "$_def"
    if [[ $_ans =~ ^[0-9]+$ ]] && (( _ans >= 1 && _ans <= $# )); then
      printf -v "$_var" '%s' "$_ans"
      return 0
    fi
    warn "Tapez un numéro entre 1 et $#."
  done
}

pause() {
  interactive || return 0
  printf '%s ' "${DIM}${1:-Appuyez sur Entrée pour continuer…}${RESET}"
  IFS= read -r _ <"$TTY" || true
}

# ----------------------------------------------------------------------------
# Petits outils
# ----------------------------------------------------------------------------
# run <message> <commande...> : exécute en journalisant, affiche ok/échec
run() {
  local msg=$1
  shift
  printf '%s' "${CYAN}➜${RESET} $msg… "
  printf '\n[%s] %s\n$ %s\n' "$(date '+%F %T')" "$msg" "$*" >>"$LOG_FILE"
  # </dev/null : apt & co ne doivent ni attendre ni « manger » ce que l'utilisateur tape
  if "$@" </dev/null >>"$LOG_FILE" 2>&1; then
    printf '%s\n' "${GREEN}ok${RESET}"
    return 0
  fi
  printf '%s\n' "${RED}échec${RESET}"
  printf '%s\n' "${DIM}--- fin du journal $LOG_FILE ---${RESET}" >&2
  tail -n 15 "$LOG_FILE" >&2
  return 1
}

field_after() { awk -v k="$1" '{ for (i = 1; i < NF; i++) if ($i == k) { print $(i + 1); exit } }' <<<"$2"; }
os_field()    { sed -n "s/^$1=//p" /etc/os-release 2>/dev/null | head -n1 | tr -d '"'; }

is_ipv4() {
  local IFS=. o
  local -a parts
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  read -ra parts <<<"$1"
  for o in "${parts[@]}"; do (( 10#$o <= 255 )) || return 1; done
}

ip2int() {
  local IFS=.
  local -a o
  read -ra o <<<"$1"
  echo $(( (10#${o[0]} << 24) + (10#${o[1]} << 16) + (10#${o[2]} << 8) + 10#${o[3]} ))
}

int2ip()      { printf '%d.%d.%d.%d' $(( $1 >> 24 & 255 )) $(( $1 >> 16 & 255 )) $(( $1 >> 8 & 255 )) $(( $1 & 255 )); }
prefix_mask() { echo $(( $1 == 0 ? 0 : (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF )); }
network_of()  { echo "$(int2ip $(( $(ip2int "$1") & $(prefix_mask "$2") )))/$2"; }

# cidr_overlap <a/len> <b/len> : vrai si les deux réseaux se chevauchent
cidr_overlap() {
  local la=${1#*/} lb=${2#*/} l m
  l=$(( la < lb ? la : lb ))
  m=$(prefix_mask "$l")
  (( ($(ip2int "${1%/*}") & m) == ($(ip2int "${2%/*}") & m) ))
}

in_cidr()         { cidr_overlap "$1/32" "$2"; }
is_private_ipv4() { is_ipv4 "$1" && { in_cidr "$1" 10.0.0.0/8 || in_cidr "$1" 172.16.0.0/12 || in_cidr "$1" 192.168.0.0/16; }; }
is_cgnat()        { is_ipv4 "${1:-}" && in_cidr "$1" 100.64.0.0/10; }
is_hostname()     { [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; }
valid_port()      { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_name()      { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,14}$ ]]; }   # pas de « - » en tête (pris pour une option)
port_in_use()     { [[ -n $(ss -Hlun "sport = :$1" 2>/dev/null) ]]; }
is_installed()    { [[ -f $SETTINGS_FILE && -f $WG_CONF ]]; }
wg_running()      { systemctl is-active --quiet "wg-quick@$WG_IF"; }

# Repose les associations ARP figées immédiatement, au lieu d'attendre le prochain
# montage du tunnel. Sans effet si le tunnel est à l'arrêt — c'est alors son démarrage
# qui s'en charge — ou si le pare-feu installé est trop ancien pour connaître ce verbe,
# auquel cas « wg-pi update » le régénérera.
arp_resync() {
  [[ -x $FW_SCRIPT ]] || return 0
  wg_running || return 0
  "$FW_SCRIPT" arp >>"$LOG_FILE" 2>&1 || true
  return 0
}

human() { numfmt --to=iec --suffix=o "${1:-0}" 2>/dev/null || echo "${1:-0} o"; }

# json_esc <texte> : echappe une valeur pour une chaine JSON.
# cmd_json n'echappait rien : des qu'un libelle saisi par l'utilisateur y entre, le JSON
# devient invalide, json.loads leve, et /api/state repond 500 — soit le panneau entier
# blanc, et pas seulement la vue concernee. Tout nouveau champ texte doit passer par ici.
json_esc() {
  local s=${1-}
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  # TOUS les octets de contrôle, et non les trois habituels. Un seul octet brut rend le
  # document invalide, « json.loads » lève côté panneau, et c'est la page ENTIÈRE qui
  # devient blanche — pour un caractère invisible. access_valid_label les refuse à la
  # saisie, mais le README présente access.conf comme modifiable à la main : c'est
  # exactement là qu'un octet parasite entre.
  local LC_ALL=C
  s=${s//[$'\x01'-$'\x1f'$'\x7f']/ }
  printf '%s' "$s"
}

# atomic_write <fichier> [droits] : ecrit l entree standard dans <fichier> sans jamais
# le laisser tronque. Sans <droits>, les droits existants sont conserves (600 pour un
# fichier neuf) ; avec, ils sont imposes — ce qui remet d aplomb un fichier que
# l utilisateur aurait cree a la main avec des droits trop larges.
# tronque. Le motif « cmd > tmp && cat tmp > fichier » employe ailleurs dans ce script vide
# la cible avant de la recopier : une coupure au mauvais moment faisait perdre le fichier,
# donc pour wg0.conf la cle privee du serveur et tous les appareils. mktemp est place dans
# le dossier de destination, sinon « mv » degenere en copie puis suppression et perd son
# atomicite.
atomic_write() {
  local dest=$1 want=${2-} dir tmp mode
  dir=$(dirname "$dest")
  if [[ -n $want ]]; then
    mode=$want
  else
    mode=$(stat -c '%a' "$dest" 2>/dev/null) || mode=600
  fi
  tmp=$(mktemp "$dir/.$(basename "$dest").XXXXXX") || return 1
  cat >"$tmp" || { rm -f "$tmp"; return 1; }
  [[ -s $tmp ]] || { rm -f "$tmp"; return 1; }   # un generateur en echec ne doit pas installer un fichier vide
  # Un chmod ou un mv en échec laisserait le temporaire sur place. Ce n'est pas
  # seulement de l'encombrement : atomic_write sert aussi à écrire wg0.conf, qui
  # contient la clé privée du serveur.
  if ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$dest"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

ago() {
  local s=$(( $(date +%s) - $1 ))
  if   (( s < 60 ));    then echo "il y a ${s} s"
  elif (( s < 3600 ));  then echo "il y a $(( s / 60 )) min"
  elif (( s < 86400 )); then echo "il y a $(( s / 3600 )) h"
  else                       echo "il y a $(( s / 86400 )) j"
  fi
}

endpoint_str() {
  if [[ $ENDPOINT == *:* ]]; then echo "[$ENDPOINT]:$WG_PORT"; else echo "$ENDPOINT:$WG_PORT"; fi
}

take_lock() {
  exec 9>"$LOCK_FILE"
  if interactive; then
    flock -n 9 || die "wg-pi est déjà en cours d'exécution dans un autre terminal."
  else
    # Sans terminal (interface web, scripts) : on attend son tour plutôt que d'échouer
    flock -w 30 9 || die "Une autre opération wg-pi est en cours, réessayez dans un instant."
  fi
}

# Chemin du fichier de ce script, vide s'il est lu depuis un pipe (curl … | sudo bash)
self_path() {
  local p=$WGPI_SELF
  [[ -n $p && -f $p ]] && grep -q '^readonly WGPI_VERSION=' "$p" 2>/dev/null && readlink -f -- "$p"
}

require_root() {
  (( EUID == 0 )) && return 0
  local self
  self=$(self_path)
  if [[ -n $self ]] && command -v sudo >/dev/null 2>&1; then
    exec sudo -- bash "$self" "$@"
  fi
  if [[ -n $self ]]; then die "Ce script doit être lancé en administrateur : sudo bash $self"; fi
  die "Ce script doit être lancé en administrateur : curl -fsSL $WGPI_URL | sudo bash"
}

# ----------------------------------------------------------------------------
# Paquets
# ----------------------------------------------------------------------------
apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get -y -q -o DPkg::Lock::Timeout=300 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    install --no-install-recommends "$@"
}

ensure_packages() {
  local p
  local -a missing=()
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "ok installed" || missing+=("$p")
  done
  (( ${#missing[@]} == 0 )) && return 0
  if (( ! APT_UPDATED )); then
    run "Mise à jour de la liste des paquets" apt-get -q -o DPkg::Lock::Timeout=300 update || return 1
    APT_UPDATED=1
  fi
  run "Installation de ${missing[*]}" apt_install "${missing[@]}"
}

check_wg_module() {
  modprobe wireguard >/dev/null 2>&1 || true
  if ip link add dev wgpitest type wireguard >/dev/null 2>&1; then
    ip link del dev wgpitest >/dev/null 2>&1
    return 0
  fi
  fail "Le noyau ($(uname -r)) ne sait pas créer d'interface WireGuard."
  txt "  Mettez le système à jour puis redémarrez, et relancez ce script :" \
      "    sudo apt update && sudo apt full-upgrade -y && sudo reboot"
  return 1
}

# ----------------------------------------------------------------------------
# Détection du réseau
# ----------------------------------------------------------------------------
detect_network() {
  local r
  r=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)
  [[ -n $r ]] || die "Pas de route vers Internet : le Pi est-il bien connecté à la box ?"
  LAN_IF=$(field_after dev "$r")
  LAN_GW=$(field_after via "$r")
  LAN_IP=$(field_after src "$r")
  [[ -n $LAN_IF && -n $LAN_IP ]] || die "Impossible de détecter la configuration réseau."
  LAN_PREFIX=$(ip -4 -o addr show dev "$LAN_IF" | awk -v ip="$LAN_IP" '{ split($4, a, "/"); if (a[1] == ip) { print a[2]; exit } }')
  LAN_PREFIX=${LAN_PREFIX:-24}
  LAN_NET=$(network_of "$LAN_IP" "$LAN_PREFIX")
  LAN_MAC=$(cat "/sys/class/net/$LAN_IF/address" 2>/dev/null || echo "?")
}

current_lan_ip() { field_after src "$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)"; }

iface_kind() { if [[ -d /sys/class/net/$1/wireless ]]; then echo "Wi-Fi"; else echo "Ethernet"; fi; }

detect_ipv6() {
  IPV6_ON=0 IPV6_NAT=0
  [[ -e /proc/net/if_inet6 ]] || return 0
  [[ $(sysctl -n net.ipv6.conf.default.disable_ipv6 2>/dev/null) == 1 ]] && return 0
  IPV6_ON=1
  local r src
  r=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | head -n1) || return 0
  src=$(field_after src "$r")
  [[ -n $src && $src != fe80:* && $src != f[cd]* ]] && IPV6_NAT=1
  return 0
}

get_public_ip() {
  local url ip
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip https://ipinfo.io/ip; do
    ip=$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]') || continue
    if is_ipv4 "$ip"; then printf '%s' "$ip"; return 0; fi
  done
  return 1
}

# Votre box peut-elle recevoir une connexion venant d’Internet ?
# Positionne REACH (ok | cgnat | unknown) et REACH_WHY (l’indice retenu, en français).
# Les indices viennent de la box elle-même (UPnP) et de sondes ICMP : aucun service tiers,
# aucun paquet supplémentaire. Presque toujours < 3 s, 10 s au pire (box muette), et
# « unknown » dès que rien n’est concluant : on ne rassure jamais à tort.
detect_reachability() {
  REACH=unknown
  REACH_WHY="Impossible de le vérifier depuis le Pi : la box ne répond pas en UPnP et ne laisse pas passer les sondes."
  local ext hop ttl self probe=1.1.1.1

  # 1. L’adresse que la box annonce côté Internet est l’indice le plus fiable.
  ext=$(upnp_external_ip) || ext=""
  if [[ -n $ext ]]; then
    if is_private_ipv4 "$ext" || is_cgnat "$ext"; then
      REACH=cgnat
      REACH_WHY="La box annonce l’adresse $ext côté Internet : elle n’est pas directement sur Internet (un autre routeur devant, ou une adresse partagée par l’opérateur)."
      return 0
    fi
    if [[ -n $PUBLIC_IP && $ext != "$PUBLIC_IP" ]]; then
      REACH=cgnat
      REACH_WHY="La box annonce $ext côté Internet, mais vos connexions sortent avec l’adresse $PUBLIC_IP : votre opérateur partage son adresse entre plusieurs abonnés (CGNAT)."
      return 0
    fi
    if [[ $ext == "$PUBLIC_IP" ]]; then
      # Verdict favorable, mais pas definitif : certaines box 4G/5G interrogent un serveur
      # STUN et annoncent l'adresse publique vue depuis Internet, alors qu'elles sont
      # elles-memes derriere le NAT de l'operateur. On retient « ok » sans sortir, et on
      # laisse les indices suivants le contredire s'ils trouvent un routeur d'operateur
      # au-dessus de la box : un verdict favorable doit etre le plus difficile a obtenir.
      REACH=ok
      REACH_WHY="La box porte bien votre adresse publique $PUBLIC_IP : une redirection de port est possible."
    fi
  fi

  # 2. Le Pi est lui-même sur un réseau d'opérateur : clé 4G/5G branchée dessus, partage de
  #    connexion depuis un téléphone. C'est l'adresse DU PI qu'il faut regarder, et pas l'IP
  #    publique : api.ipify.org et les services du même genre rapportent l'adresse qu'ils
  #    voient, donc celle du NAT de l'opérateur, qui est publique — jamais du 100.64.0.0/10.
  self=$(current_lan_ip) || self=""
  [[ -n $self ]] || self=$LAN_IP
  if is_cgnat "$self"; then
    REACH=cgnat
    REACH_WHY="Le Pi a reçu l'adresse $self, dans la plage partagée des opérateurs (100.64.0.0/10) : il est lui-même derrière le NAT de l'opérateur, et aucune connexion entrante ne peut l'atteindre."
    return 0
  fi

  # 3. Sonde TTL : un routeur en 100.64.0.0/10, ou à adresse privée au-delà de la box,
  #    trahit un NAT d’opérateur entre la box et Internet. Beaucoup de box filtrent ces
  #    réponses ICMP : dans ce cas on ne conclut rien plutôt que de rassurer à tort.
  command -v ping >/dev/null 2>&1 || return 0
  for ttl in 1 2 3 4; do
    hop=$(LC_ALL=C ping -4 -n -t "$ttl" -c 1 -W 1 "$probe" 2>/dev/null |
            sed -n 's/^From \([0-9.]*\).*[Tt]ime to live exceeded.*/\1/p' | head -n1) || true
    [[ -n $hop ]] || continue
    is_ipv4 "$hop" || continue
    if is_cgnat "$hop"; then
      REACH=cgnat
      REACH_WHY="Un routeur de votre opérateur répond en $hop (plage partagée 100.64.0.0/10) entre votre box et Internet : les connexions entrantes n’arrivent jamais jusqu’à la box."
      return 0
    fi
    if is_private_ipv4 "$hop" && [[ $hop != "${LAN_GW:-}" ]]; then
      REACH=cgnat
      REACH_WHY="Un routeur à adresse privée ($hop) se trouve entre votre box (${LAN_GW:-?}) et Internet : la redirection devrait aussi être faite sur ce routeur, ou votre opérateur partage son adresse."
      return 0
    fi
    # Premier saut déjà public : rien d’anormal au-dessus de la box, on arrête de sonder.
    is_private_ipv4 "$hop" || break
  done
  return 0
}

# Devine l'opérateur grâce au nom inverse (PTR) de l'IP publique
detect_isp() {
  local host
  [[ -n ${1:-} ]] || return 0
  host=$(getent hosts "$1" 2>/dev/null | awk '{ print tolower($2) }')
  case $host in
    *wanadoo.fr|*orange.fr|*orange-business.com) echo orange ;;
    *proxad.net|*free.fr|*freebox.fr)            echo free ;;
    *sfr.net|*sfr.fr|*numericable.fr|*neufcegetel.fr) echo sfr ;;
    *bbox.fr|*bouyguestelecom.fr|*bytel.fr)      echo bouygues ;;
    *) echo "" ;;
  esac
}

isp_label() {
  case ${1:-} in
    orange) echo "Orange / Sosh" ;;
    free) echo "Free" ;;
    sfr) echo "SFR / RED" ;;
    bouygues) echo "Bouygues Telecom" ;;
    *) echo "inconnu" ;;
  esac
}

# Un réseau /24 donné (ex. 10.8.0) chevauche-t-il un réseau déjà utilisé par le Pi ?
subnet_in_use() {
  local cand="$1.0/24" dst
  while read -r dst; do
    [[ $dst == default || -z $dst ]] && continue
    [[ $dst == */* ]] || dst="$dst/32"
    is_ipv4 "${dst%/*}" || continue
    cidr_overlap "$cand" "$dst" && return 0
  done < <(ip -4 route show table all 2>/dev/null |
           awk '{ print ($1 == "local" || $1 == "broadcast" || $1 == "unicast" || $1 == "unreachable") ? $2 : $1 }')
  return 1
}

pick_subnet() {
  local c
  for c in 10.8.0 10.9.0 10.66.66 10.77.0 10.99.0 172.30.0; do
    subnet_in_use "$c" || { echo "$c"; return 0; }
  done
  echo 10.8.0
}

random_ula() {
  local h
  h=$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')
  printf 'fd%s:%s:%s::' "${h:0:2}" "${h:2:4}" "${h:6:4}"
}

# Serveur DNS (Pi-hole, AdGuard Home…) déjà présent sur le Pi et joignable depuis le VPN ?
detect_local_dns() {
  local addrs
  addrs=$(ss -Hlnu 'sport = :53' 2>/dev/null | awk '{ print $4 }')
  if grep -qE '^(0\.0\.0\.0|\*|\[::\]):53$' <<<"$addrs"; then
    LOCAL_DNS_ADDR="wg"          # écoute partout : on utilisera l'adresse VPN du Pi
  elif grep -qxF "$LAN_IP:53" <<<"$addrs"; then
    LOCAL_DNS_ADDR=$LAN_IP
  else
    return 1
  fi
  LOCAL_DNS_KNOWN=1
  if command -v pihole >/dev/null 2>&1; then LOCAL_DNS_NAME="Pi-hole"
  elif [[ -x /opt/AdGuardHome/AdGuardHome ]] || systemctl list-unit-files 2>/dev/null | grep -qi '^adguardhome'; then LOCAL_DNS_NAME="AdGuard Home"
  else LOCAL_DNS_NAME="Le serveur DNS"; LOCAL_DNS_KNOWN=0
  fi
}

# ----------------------------------------------------------------------------
# Lecture / écriture des réglages
# ----------------------------------------------------------------------------
save_settings() {
  local v
  install -d -m 700 "$STATE_DIR"
  {
    echo "# Réglages wg-pi $WGPI_VERSION — mis à jour le $(date '+%F %T')"
    for v in WG_PORT WG_NET4 WG_NET6 IPV6_ON IPV6_NAT LAN_IF LAN_IP LAN_PREFIX LAN_GW LAN_NET LAN_MAC \
             ENDPOINT CLIENT_DNS DEFAULT_ROUTE SERVER_PUBKEY DDNS UPNP UNATTENDED ISP IP_MODE REACH; do
      printf '%s=%q\n' "$v" "${!v-}"
    done
  } >"$SETTINGS_FILE"
  chmod 600 "$SETTINGS_FILE"
}

load_settings() {
  is_installed || die "wg-pi n'est pas encore installé sur ce Pi. Pour l'installer : curl -fsSL $WGPI_URL | sudo bash"
  # shellcheck source=/dev/null
  source "$SETTINGS_FILE"
}

save_duckdns() {
  printf 'DUCKDNS_DOMAIN=%q\nDUCKDNS_TOKEN=%q\n' "$DUCKDNS_DOMAIN" "$DUCKDNS_TOKEN" >"$DUCKDNS_FILE"
  chmod 600 "$DUCKDNS_FILE"
}

# ----------------------------------------------------------------------------
# Fichiers du serveur
# ----------------------------------------------------------------------------
write_server_conf() {
  local priv addr="$WG_NET4.1/24"
  priv=$(wg genkey) || return 1
  SERVER_PUBKEY=$(wg pubkey <<<"$priv")
  (( IPV6_ON )) && addr+=", ${WG_NET6}1/64"
  {
    echo "# Serveur WireGuard géré par wg-pi : utilisez « sudo wg-pi » pour gérer les appareils."
    echo "[Interface]"
    echo "Address = $addr"
    echo "ListenPort = $WG_PORT"
    echo "PrivateKey = $priv"
    echo "PostUp = $FW_SCRIPT up"
    echo "PostDown = $FW_SCRIPT down"
  } >"$WG_CONF"
  chmod 600 "$WG_CONF"
}

write_firewall_script() {
  {
    echo "#!/bin/sh"
    echo "# wg-pi-fw-gen: $FW_GEN"
    echo "# Généré par wg-pi : règles pare-feu et NAT du VPN, appliquées par wg-quick"
    echo "# (PostUp/PostDown de $WG_CONF). Usage : firewall.sh up|down|reload"
    echo "WG_IF='$WG_IF'"
    echo "PORT='$WG_PORT'"
    echo "ACCESS_FILE='$ACCESS_FILE'"
    echo "BIN='$BIN_PATH'"
    echo "NET4='$WG_NET4.0/24'"
    echo "NET6='${WG_NET6}/64'"
    echo "IPV6_NAT='$IPV6_NAT'"
    echo "IPV6_ON='$IPV6_ON'"
    echo "LAN_IF='$LAN_IF'"
    echo "LAN_GW='$LAN_GW'"
    echo "LAN_IP='$LAN_IP'"
    # Liste des associations que CE script a figées. Dans /run : une entrée permanente du
    # noyau ne survit pas davantage à un redémarrage, les deux durées de vie coïncident donc
    # exactement, et rien ne reste à nettoyer après une coupure de courant.
    echo "ARP_STATE='/run/wg-pi/arp-figees'"
    cat <<'EOF'

# Le filtrage est-il demandé ? Lu dans le fichier d'accès, pas dans les réglages : c'est
# la même source de vérité que la commande wg-pi. Le test porte sur « filtre » et jamais
# sur « ouvert », pour qu'un fichier absent ou abîmé laisse passer le trafic.
filtering() {
  [ -r "$ACCESS_FILE" ] || return 1
  [ "$(awk -F"|" '$1 == "MODE" { print $2; exit }' "$ACCESS_FILE" 2>/dev/null)" = "filtre" ]
}

rules() { # $1 = -I (ajout) ou -D (retrait), $2 = iptables ou ip6tables, $3 = réseau du VPN
  rc=0
  "$2" -w "$1" INPUT -p udp --dport "$PORT" -j ACCEPT || rc=1
  # « ! -i $WG_IF » est indispensable : sans lui, cette règle accepte aussi le trafic d'un
  # appareil du VPN vers un autre (il entre ET sort par wg0) dès que la connexion est
  # établie, ce qui contournerait tout filtrage entre appareils.
  "$2" -w "$1" FORWARD -o "$WG_IF" ! -i "$WG_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || rc=1
  "$2" -w -t nat "$1" POSTROUTING -s "$3" ! -o "$WG_IF" -j MASQUERADE || rc=1
  return $rc
}

# Retire les règles des générations précédentes, dont la forme a changé : sans ça, une
# ancienne règle conntrack « -o wg0 » sans « ! -i wg0 » survivrait au rechargement et
# continuerait d'accepter le trafic déjà établi entre deux appareils.
legacy_down() {
  _ld_del() {
    i=0
    while [ "$i" -lt 5 ]; do
      "$1" -w -D FORWARD -o "$WG_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || break
      i=$((i + 1))
    done
  }
  _ld_del iptables
  [ "$IPV6_NAT" = 1 ] && _ld_del ip6tables
  return 0
}

# Retire l'acceptation générale du trafic venant du VPN, en boucle bornée : un
# rechargement antérieur a pu la poser plusieurs fois. TOUJOURS, sans regarder le mode :
# la poser dépend du filtrage, la retirer non. Sans cela elle survivait à une
# désinstallation faite pendant que le filtrage était actif.
blanket_del() {
  _bd() {
    i=0
    while [ "$i" -lt 10 ]; do
      "$1" -w -D FORWARD -i "$WG_IF" -j ACCEPT 2>/dev/null || break
      i=$((i + 1))
    done
  }
  _bd iptables
  [ "$IPV6_NAT" = 1 ] && _bd ip6tables
  return 0
}

# Le moteur d'accès ne filtre que l'IPv4. Laisser passer l'IPv6 rendrait ses règles
# contournables : deux appareils se joindraient par leur adresse IPv6 du tunnel sans que
# rien ne l'examine, et le panneau afficherait un cloisonnement qui n'en est pas un.
# Tant que le filtrage est demandé, l'IPv6 ne traverse donc pas le VPN. Une promesse
# tenue vaut mieux qu'une promesse complète et fausse.
#
# Le RETRAIT est inconditionnel, comme pour l'acceptation générale : la pose dépend du
# mode, le retrait non. Sans cela la règle survivrait à une désinstallation faite pendant
# que le filtrage était actif, et couperait l'IPv6 d'un Pi qui n'a plus de VPN.
v6_block_del() {
  command -v ip6tables >/dev/null 2>&1 || return 0
  for d in -i -o; do
    i=0
    while [ "$i" -lt 10 ]; do
      ip6tables -w -D FORWARD "$d" "$WG_IF" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || break
      i=$((i + 1))
    done
  done
  return 0
}

v6_block_add() {
  command -v ip6tables >/dev/null 2>&1 || return 0
  ip6tables -w -I FORWARD 1 -i "$WG_IF" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || true
  ip6tables -w -I FORWARD 1 -o "$WG_IF" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || true
  return 0
}

# Réveil à distance (Wake-on-LAN) à travers le VPN.
#
# Une machine endormie ne répond plus à l'ARP : le Pi ne sait donc pas à quelle carte
# livrer le paquet magique, et le jette avant même d'arriver aux règles de filtrage.
# Figer l'association adresse → carte lève cet obstacle. Cela se perd à chaque
# redémarrage, d'où la repose ici : wg-quick appelle ce script au démarrage du tunnel,
# donc à chaque démarrage du Pi.
#
# On lit le fichier d'accès DIRECTEMENT, et non par wg-pi : ce script tourne dans
# PostUp, avant que quoi que ce soit d'autre soit garanti disponible.
# Ici les champs sont ceux du FICHIER : RES|<id>|<libellé>|<cible>|<mac>, donc $4 et $5.
arp_fige() {
  [ -n "$LAN_IF" ] || return 0
  [ -r "$ACCESS_FILE" ] || return 0
  command -v ip >/dev/null 2>&1 || return 0
  # Le dossier se deduit du chemin de la liste, et n est pas ecrit en dur : un test qui
  # execute ce script pour de vrai doit pouvoir detourner les deux.
  mkdir -p "${ARP_STATE%/*}" 2>/dev/null || true
  chmod 700 "${ARP_STATE%/*}" 2>/dev/null || true
  awk -F'|' '$1 == "RES" && $5 != "" { print $4 " " $5 }' "$ACCESS_FILE" |
  while read -r cible mac; do
    [ -n "$cible" ] && [ -n "$mac" ] || continue
    # Un réseau entier n'a pas de carte : seule une adresse unique se fige. Un « /32 » en
    # est une — un access.conf écrit à la main ou par une version antérieure peut en
    # contenir, et « resource list » annonçait alors « réveil : aa:bb:… » sur une ligne que
    # ce script écartait en silence.
    case "$cible" in
      */32) cible=${cible%/32} ;;
      */*)  continue ;;
    esac
    # Dernier rempart, pour un fichier édité à la main : figer une MAC fausse sur la box
    # ou sur le Pi lui-même couperait le réseau du Pi DÉFINITIVEMENT — plus d'Internet,
    # plus de mise à jour, plus de VPN pour diagnostiquer, et rien de réparable à
    # distance. La saisie le refuse déjà ; ici on refuse de l'exécuter.
    [ "$cible" = "$LAN_GW" ] && continue
    [ "$cible" = "$LAN_IP" ] && continue
    # Une entrée permanente DÉJÀ posée n'est pas la nôtre. « ip neigh replace » réussit
    # aussi dans ce cas, et l'inscrire dans notre liste revient à s'en approprier — puis à
    # la supprimer au premier rechargement du pare-feu. C'est exactement ce que le
    # commentaire ci-dessus promet d'éviter : « ce n'est pas à wg-pi de défaire ce qu'il
    # n'a pas fait ». L'administrateur qui fige la MAC de sa box contre l'usurpation ARP
    # voyait son durcissement effacé, sans un mot, dès qu'il déclarait la même machine
    # comme ressource à réveiller.
    deja=0
    ip neigh show "$cible" dev "$LAN_IF" 2>/dev/null | grep -q PERMANENT && deja=1
    if ip neigh replace "$cible" lladdr "$mac" dev "$LAN_IF" nud permanent 2>/dev/null; then
      # On note ce que NOUS avons figé : au retrait, il ne faut toucher qu'à ça.
      [ "$deja" = 0 ] && echo "$cible" >> "$ARP_STATE"
    fi
  done
  return 0
}

# Retrait fondé sur ce que NOUS avons posé, et non sur ce que déclare le fichier d'accès
# ni sur tout ce que porte le noyau.
#
# Déduire la liste à retirer de l'état VOULU laissait orpheline toute association dont
# l'adresse venait de changer, dont la MAC venait d'être effacée, ou dont la ressource
# venait d'être supprimée : elle n'était plus citée nulle part, donc plus jamais retirée.
# Or une entrée permanente ne se réapprend jamais par ARP, et elle envoie vers une carte
# inexistante TOUT le trafic du Pi vers cette adresse — y compris celui destiné à
# l'appareil qui récupérerait ensuite ce bail DHCP.
#
# Balayer à l'inverse TOUT ce que le noyau marque « permanent » sur l'interface locale
# allait trop loin : un administrateur qui fige lui-même la MAC de sa box contre
# l'usurpation ARP voyait son durcissement effacé au premier rechargement du pare-feu,
# sans un mot. Ce n'est pas à wg-pi de défaire ce qu'il n'a pas fait.
#
# D'où cette liste, écrite par arp_fige : elle dit ce que ce script a figé pendant la
# session en cours, ce qui couvre les trois cas orphelins ci-dessus sans toucher au reste.
arp_libere() {
  [ -n "$LAN_IF" ] || return 0
  command -v ip >/dev/null 2>&1 || return 0
  [ -r "$ARP_STATE" ] || return 0
  while read -r cible; do
    [ -n "$cible" ] || continue
    ip neigh del "$cible" dev "$LAN_IF" 2>/dev/null || true
  done < "$ARP_STATE"
  rm -f "$ARP_STATE"
  return 0
}

base_down() {
  legacy_down
  blanket_del
  v6_block_del
  arp_libere
  rules -D iptables "$NET4" 2>/dev/null
  [ "$IPV6_NAT" = 1 ] && rules -D ip6tables "$NET6" 2>/dev/null
  return 0
}

base_up() {
  # Nettoie d'éventuels restes avant d'ajouter (évite les doublons)
  base_down
  rules -I iptables "$NET4" || return 1
  if [ "$IPV6_NAT" = 1 ]; then
    rules -I ip6tables "$NET6" || echo "wg-pi : règles IPv6 non appliquées (IPv6 ignoré)" >&2
  fi
  # L'acceptation générale n'est posée QUE hors filtrage : sinon elle accepterait tout
  # avant que le moteur ait son mot à dire, et les règles seraient sans effet alors que
  # l'interface annoncerait le contraire.
  if ! filtering; then
    iptables -w -I FORWARD 1 -i "$WG_IF" -j ACCEPT || return 1
    [ "$IPV6_NAT" = 1 ] && { ip6tables -w -I FORWARD 1 -i "$WG_IF" -j ACCEPT || true; }
  elif [ "$IPV6_ON" = 1 ]; then
    v6_block_add
  fi
  # APRÈS le base_down du début, qui vient de les retirer.
  arp_fige
  return 0
}

# Reconstruit les chaînes du moteur et pose les sauts. Au démarrage, le minuteur
# d'annulation transitoire n'a pas survécu au redémarrage : --boot le RÉARME, parce que le
# réflexe de quelqu'un qui vient de se couper l'accès est de redémarrer.
access_up() {
  filtering || return 0
  [ -x "$BIN" ] || { echo "wg-pi : $BIN introuvable, filtrage non appliqué" >&2; return 1; }
  # WGPI_LOCKED : ARBITRAGE ASSUMÉ, et son prix est connu.
  #
  # wg-quick est le plus souvent lancé PAR une commande wg-pi qui tient déjà le verrou —
  # « uninstall », « restore », « access on », « fw-sync ». Mais systemd coupe à la fois
  # l'environnement et l'arbre de processus : l'enfant ne peut ni hériter d'une variable,
  # ni reconnaître son ancêtre. Sans ce drapeau, le PostDown d'une désinstallation attend
  # trente secondes le verrou que son propre appelant détient, puis renonce — et les
  # chaînes du moteur SURVIVENT à la désinstallation. Mesuré sur un vrai noyau.
  #
  # Le prix : au DÉMARRAGE, où personne ne tient le verrou, le montage du tunnel réécrit
  # les chaînes sans exclusion. Une écriture simultanée venue de la CLI ou du panneau peut
  # vider (-F) ce que le montage vient de remplir. La fenêtre est courte, et le remède est
  # « sudo wg-pi access-apply », que le diagnostic affiche de lui-même. La fermer demande
  # un autre mécanisme — un détenteur identifié dans /run, ou un service unique
  # d'application — et non un drapeau d'environnement.
  WGPI_LOCKED=1 "$BIN" access-apply --boot
}

access_down() {
  [ -x "$BIN" ] || return 0
  WGPI_LOCKED=1 "$BIN" access-apply --remove >/dev/null 2>&1 || true
  return 0
}

case "$1" in
  up)   base_up || exit 1; access_up || echo "wg-pi : règles d'accès non appliquées (sudo wg-pi access check)" >&2 ;;
  down) access_down; base_down ;;
  # « reload » refait le chemin COMPLET. C'est ce que conseille « wg-pi check » et ce
  # qu'appelle la migration après une mise à jour : jamais un sous-ensemble des règles,
  # sinon la remédiation affichée serait fausse.
  reload) access_down; base_down; base_up || exit 1; access_up || echo "wg-pi : règles d'accès non appliquées (sudo wg-pi access check)" >&2 ;;
  # Les seules associations figées, sans toucher au pare-feu. « wg-pi resource » l'appelle
  # dès qu'une adresse matérielle change, pour que le réveil prenne effet TOUT DE SUITE.
  # Sans ce verbe, la pose n'avait lieu qu'au montage suivant du tunnel : la commande
  # annonçait un succès que le noyau ignorait, et une MAC corrigée laissait en place
  # l'ancienne, fausse — donc la machine injoignable alors même qu'on venait de la réparer.
  arp)  arp_libere; arp_fige ;;
  *)
    echo "usage : $0 up|down|reload|arp" >&2
    exit 2
    ;;
esac
exit 0
EOF
  } | atomic_write "$FW_SCRIPT" 700
}

# Génération du pare-feu actuellement installé, ou 0 s'il est absent ou antérieur au marqueur.
fw_installed_gen() {
  local g=""
  [[ -f $FW_SCRIPT ]] || { echo 0; return 0; }
  # awk plutot que sed : le motif tient sans aucun echappement, donc rien a casser.
  g=$(awk '/^# wg-pi-fw-gen: / { print $3; exit }' "$FW_SCRIPT" 2>/dev/null)
  echo "${g:-0}"
}

# Régénère le pare-feu et le recharge si celui installé date d'une version antérieure.
# Appelé par « wg-pi update » : write_firewall_script n'était sinon appelé qu'à
# l'installation et à la restauration, de sorte qu'une mise à jour laissait en place
# l'ancien pare-feu et qu'aucune correction de règle n'atteignait jamais les installations
# existantes.
# fw_sync [--force] : régénère le pare-feu quand sa génération est périmée. « --force »
# régénère même à génération égale, pour les cas où ce n est pas la génération qui a changé
# mais les réglages recopiés DANS le fichier généré (LAN_IF, LAN_GW, LAN_IP).
fw_sync() {
  local cur sauve="" force=0
  [[ ${1-} == --force ]] && force=1
  cur=$(fw_installed_gen)
  (( ! force && cur == FW_GEN )) && return 0
  if (( force )); then
    info "Régénération des règles du pare-feu…"
  else
    info "Mise à jour des règles du pare-feu (génération $cur → $FW_GEN)…"
  fi
  # Le nouveau fichier porte la nouvelle génération DÈS SON ÉCRITURE. Si le
  # rechargement échoue ensuite, le laisser en place ferait mentir « fw-sync » et
  # « check », qui se croiraient à jour précisément quand il faut agir. On garde donc
  # de quoi revenir à l'ancien.
  if [[ -f $FW_SCRIPT ]]; then
    sauve=$(mktemp) || sauve=""
    # Un mktemp réussi suivi d'une copie en échec laisserait un fichier orphelin.
    if [[ -n $sauve ]] && ! cp -p "$FW_SCRIPT" "$sauve" 2>/dev/null; then
      rm -f "$sauve"
      sauve=""
    fi
  fi
  write_firewall_script || {
    fail "Impossible de régénérer $FW_SCRIPT."
    [[ -n $sauve ]] && rm -f "$sauve"
    return 1
  }
  if wg_running; then
    if "$FW_SCRIPT" reload; then
      ok "Règles du pare-feu rechargées."
    else
      if [[ -n $sauve ]]; then
        cp -p "$sauve" "$FW_SCRIPT" 2>/dev/null &&
          info "Ancien pare-feu rétabli : « sudo wg-pi fw-sync » pourra réessayer."
      fi
      rm -f "$sauve"
      fail "Rechargement des règles impossible → sudo systemctl restart wg-quick@$WG_IF"
      return 1
    fi
  else
    ok "Règles du pare-feu régénérées (appliquées au prochain démarrage du VPN)."
  fi
  [[ -n $sauve ]] && rm -f "$sauve"
  return 0
}

# Une version de wg-pi antérieure à 1.4.0 rangeait son instantané directement dans /run
# et lui appliquait « install -d -m 700 », ce qui revenait à faire « chmod 700 /run ».
# Tout ce qui ne tourne pas en root s'en trouvait cassé : Docker sans privilèges, la
# session de l'utilisateur, mDNS, la résolution de noms. On répare, et UNIQUEMENT quand
# les droits valent exactement 700 — c'est-à-dire quand c'est bien nous qui les avons posés.
repair_run_mode() {
  local m
  m=$(stat -c '%a' /run 2>/dev/null) || return 0
  [[ $m == 700 ]] || return 0
  chmod 755 /run 2>/dev/null &&
    warn "Droits de /run remis à 755 : une version précédente de wg-pi les avait restreints à 700."
  return 0
}

write_sysctl() {
  local ra
  {
    echo "# Généré par wg-pi : le Pi relaie le trafic des appareils connectés au VPN"
    echo "net.ipv4.ip_forward = 1"
    if (( IPV6_NAT )); then
      # Avec le routage IPv6 activé, le noyau ignore les annonces de la box (accept_ra=1)
      # et le Pi perdrait son IPv6 : accept_ra=2 les garde.
      ra=$(cat "/proc/sys/net/ipv6/conf/$LAN_IF/accept_ra" 2>/dev/null || echo 0)
      [[ $ra != 0 ]] && echo "net.ipv6.conf.$LAN_IF.accept_ra = 2"
      echo "net.ipv6.conf.all.forwarding = 1"
    fi
  } >"$SYSCTL_FILE"
  chmod 644 "$SYSCTL_FILE"
}

open_ufw() {
  command -v ufw >/dev/null 2>&1 || return 0
  LC_ALL=C ufw status 2>/dev/null | grep -q "^Status: active" || return 0
  run "Ouverture du port $WG_PORT/udp dans le pare-feu UFW" ufw allow "$WG_PORT/udp" comment "WireGuard (wg-pi)"
}

# Les mises à jour de sécurité tournent-elles VRAIMENT ? actif | incoherent | inactif.
#
# Même doctrine que pour le filtrage : settings.conf dit ce qui a été DEMANDÉ, le système dit
# ce qui EST. Trois faits sont nécessaires, et un seul manquant suffit à tout rendre inerte :
# le paquet installé, la clé APT à 1, et le minuteur d'APT qui seul relit cette clé.
# La clé est lue par « apt-config », donc sur la fusion de tout /etc/apt/apt.conf.d : un grep
# sur 20auto-upgrades manquerait un fichier de rang supérieur qui le contredit.
unattended_state() {
  local k t
  dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "ok installed" ||
    { echo inactif; return 0; }
  command -v apt-config >/dev/null 2>&1 || { echo inactif; return 0; }
  k=$(apt-config dump --format '%v%n' APT::Periodic::Unattended-Upgrade 2>/dev/null)
  t=$(systemctl is-active apt-daily-upgrade.timer 2>/dev/null || echo inactif)
  [[ ${k:-0} != 0 && $t == active ]] && { echo actif; return 0; }
  # « incohérent » veut dire : DEMANDÉ mais inopérant. Le test était un OU, si bien qu un
  # Pi où l utilisateur venait de faire « maj-auto off » (clé à 0) était déclaré incohérent
  # parce que le minuteur d apt, livré ACTIF par Debian, tournait toujours. « wg-pi check »
  # comptait donc un problème juste après avoir obéi, et proposait « maj-auto on » comme
  # remède à ce que l utilisateur venait de demander.
  [[ ${k:-0} != 0 ]] && { echo incoherent; return 0; }
  echo inactif
}

# Nombre de paquets en attente, d'après le cache LOCAL : aucun accès réseau.
# « Debug::NoLocking » est obligatoire — le panneau tourne en root, et apt-get ne renonce au
# verrou en simulation que pour un utilisateur ordinaire : sans cela une simple lecture
# pourrait attendre qu'unattended-upgrades ait fini.
pending_upgrades() {
  local n
  n=$(LC_ALL=C apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null | grep -c '^Inst ' || true)
  printf '%s' "${n:-0}"
}

# Version de wireguard-tools. L'idiome complet, statut compris : un paquet supprimé mais non
# purgé rendrait tout de même une version.
wg_tools_version() {
  local s
  s=$(dpkg-query -W -f='${Status}|${Version}' wireguard-tools 2>/dev/null) || return 0
  [[ $s == *"ok installed"* ]] || return 0
  printf '%s' "${s#*|}"
}

# Version publiée au dépôt, sans télécharger les 375 Ko du script : « readonly WGPI_VERSION= »
# est à la ligne 20, donc dans les deux premiers kilo-octets. Une requête de plage suffit.
# Les CRLF sont retirés : le motif est ancré sur le guillemet de fin, et un fichier en CRLF
# rendrait une version vide EN SILENCE.
# N'écrit rien sur la sortie d'erreur de l'appelant : latest_script_url y pose son propre
# avertissement, que l'on redirige.
depot_version() {
  local url v
  url=$(latest_script_url 2>/dev/null) || return 1
  [[ -n $url ]] || return 1
  v=$(curl -fsSL --max-time 10 -r 0-2047 "$url" 2>/dev/null | tr -d '\r' |
        sed -n 's/^readonly WGPI_VERSION="\(.*\)"$/\1/p' | head -n1)
  [[ $v =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
  printf '%s' "$v"
}

setup_unattended() {
  ensure_packages unattended-upgrades || return 1
  printf '%s\n' 'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' \
    >/etc/apt/apt.conf.d/20auto-upgrades
  chmod 644 /etc/apt/apt.conf.d/20auto-upgrades
  # Raspberry Pi OS : par défaut, unattended-upgrades ne connaît que les dépôts Debian
  local sources=(/etc/apt/sources.list /etc/apt/sources.list.d)
  if grep -rqsE 'raspbian\.raspberrypi\.(org|com)|archive\.raspberrypi\.(org|com)' "${sources[@]}"; then
    {
      echo '// Ajouté par wg-pi : mises à jour automatiques des dépôts Raspberry Pi OS'
      echo 'Unattended-Upgrade::Origins-Pattern {'
      grep -rqsE 'raspbian\.raspberrypi\.(org|com)' "${sources[@]}" &&
        echo '        "origin=Raspbian,codename=${distro_codename},label=Raspbian";'
      grep -rqsE 'archive\.raspberrypi\.(org|com)' "${sources[@]}" &&
        echo '        "origin=Raspberry Pi Foundation,codename=${distro_codename},label=Raspberry Pi Foundation";'
      echo '};'
    } >"$UNATTENDED_FILE"
    chmod 644 "$UNATTENDED_FILE"
  fi
  # Les clés APT DEMANDENT la mise à jour ; c est le minuteur du système qui l EXÉCUTE.
  # Sans cette ligne, « maj-auto on » rendait 0 et annonçait « activées » sur un Pi où le
  # minuteur avait été désactivé — l état que unattended_state appelle « incohérent », et
  # dont le diagnostic proposait de sortir... par « maj-auto on ». Le remède ne pouvait pas
  # agir sur la cause. apt-daily rafraîchit les listes, apt-daily-upgrade installe.
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >>"$LOG_FILE" 2>&1 ||
    warn "Le minuteur du système n'a pas pu être activé : rien ne s'installera tout seul."
  ok "Mises à jour de sécurité automatiques activées"
}

# Adresse à télécharger. Le lien « main » de raw.githubusercontent.com reste en cache jusqu'à
# 5 minutes après un envoi : on demande donc le dernier commit à l'API GitHub et on télécharge
# par son identifiant (adresse jamais en cache). Si l'API ne répond pas, on garde le lien habituel.
latest_script_url() {
  local sha
  if [[ $WGPI_URL == "$WGPI_DEFAULT_URL" ]]; then
    sha=$(curl -fsSL --max-time 15 -H "Accept: application/vnd.github.sha" \
      "https://api.github.com/repos/$WGPI_GH/commits/$WGPI_BRANCH" 2>>"$LOG_FILE")
    if [[ $sha =~ ^[0-9a-f]{40}$ ]]; then
      echo "https://raw.githubusercontent.com/$WGPI_GH/$sha/wg-pi.sh"
      return 0
    fi
    echo "API GitHub indisponible, téléchargement via $WGPI_URL" >>"$LOG_FILE"
    warn "API GitHub injoignable : la version récupérée peut avoir jusqu'à 5 minutes de retard." >&2
  fi
  echo "$WGPI_URL"
}

# version_lt <a> <b> : vrai si la version a est strictement plus ancienne que b
version_lt() { [[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | head -n1) == "$1" ]]; }

# download_script <variable> : télécharge la dernière version dans un fichier temporaire
# et vérifie qu'il s'agit bien d'un script wg-pi valide
download_script() {
  local _f _url
  _f=$(mktemp) || return 1
  _url=$(latest_script_url)
  echo "Téléchargement de $_url" >>"$LOG_FILE"
  if ! curl -fsSL --max-time 60 "$_url" -o "$_f" 2>>"$LOG_FILE"; then
    rm -f "$_f"
    return 1
  fi
  sed -i 's/\r$//' "$_f"   # au cas où le fichier aurait été envoyé avec des fins de ligne Windows
  if ! head -n1 "$_f" | grep -q '^#!/usr/bin/env bash' || ! grep -q '^readonly WGPI_VERSION=' "$_f" ||
     ! bash -n "$_f" 2>>"$LOG_FILE"; then
    rm -f "$_f"
    return 1
  fi
  printf -v "$1" '%s' "$_f"
}

script_version() { sed -n 's/^readonly WGPI_VERSION="\(.*\)"$/\1/p' "$1" | head -n1; }

# put_bin <fichier> : remplace la commande wg-pi (renommage atomique, sans casser une exécution en cours)
put_bin() {
  install -m 755 "$1" "$BIN_PATH.new" && mv -f "$BIN_PATH.new" "$BIN_PATH"
}

# Installe la commande wg-pi : copie du fichier lancé, ou téléchargement depuis le dépôt
# si le script arrive par un pipe (curl … | sudo bash)
install_self() {
  local src tmp
  src=$(self_path)
  if [[ -n $src ]]; then
    [[ $src == "$BIN_PATH" ]] || put_bin "$src" || return 1
  else
    download_script tmp || return 1
    put_bin "$tmp"
    rm -f "$tmp"
  fi
  [[ -x $BIN_PATH ]]
}

write_unit() {
  local name=$1
  shift
  printf '%s\n' "$@" >"$UNIT_DIR/$name"
  chmod 644 "$UNIT_DIR/$name"
}

setup_timers() {
  if [[ $DDNS == duckdns ]]; then
    write_unit wg-pi-duckdns.service "[Unit]" "Description=wg-pi : mise à jour du nom DuckDNS" \
      "Wants=network-online.target" "After=network-online.target" "" \
      "[Service]" "Type=oneshot" "ExecStart=$BIN_PATH ddns-update"
    write_unit wg-pi-duckdns.timer "[Unit]" "Description=wg-pi : mise à jour DuckDNS toutes les 5 minutes" "" \
      "[Timer]" "OnBootSec=1min" "OnUnitActiveSec=5min" "" "[Install]" "WantedBy=timers.target"
  else
    systemctl disable --now wg-pi-duckdns.timer >/dev/null 2>&1
    rm -f "$UNIT_DIR"/wg-pi-duckdns.{service,timer} "$DUCKDNS_FILE"
  fi
  if (( UPNP )); then
    write_unit wg-pi-upnp.service "[Unit]" "Description=wg-pi : maintient l'ouverture du port sur la box (UPnP)" \
      "Wants=network-online.target" "After=network-online.target" "" \
      "[Service]" "Type=oneshot" "ExecStart=$BIN_PATH upnp-refresh"
    write_unit wg-pi-upnp.timer "[Unit]" "Description=wg-pi : vérifie l'ouverture du port toutes les 30 minutes" "" \
      "[Timer]" "OnBootSec=2min" "OnUnitActiveSec=30min" "" "[Install]" "WantedBy=timers.target"
  fi
  # Hors de tout « if » : contrairement à DuckDNS et à UPnP, savoir si une mise à jour existe
  # ne dépend d'aucun choix d'installation. Le délai aléatoire évite que tous les Pi du monde
  # interrogent GitHub à la même seconde après une coupure de courant de quartier.
  write_unit wg-pi-update-check.service "[Unit]" "Description=wg-pi : recherche des mises à jour disponibles" \
    "Wants=network-online.target" "After=network-online.target" "" \
    "[Service]" "Type=oneshot" "ExecStart=$BIN_PATH update-check"
  write_unit wg-pi-update-check.timer "[Unit]" "Description=wg-pi : vérifie les mises à jour une fois par jour" "" \
    "[Timer]" "OnBootSec=10min" "OnUnitActiveSec=24h" "RandomizedDelaySec=1h" "" "[Install]" "WantedBy=timers.target"
  systemctl daemon-reload
  [[ $DDNS == duckdns ]] && { systemctl enable --now wg-pi-duckdns.timer >>"$LOG_FILE" 2>&1 || warn "Impossible d'activer la mise à jour DuckDNS."; }
  (( UPNP )) && { systemctl enable --now wg-pi-upnp.timer >>"$LOG_FILE" 2>&1 || warn "Impossible d'activer le maintien UPnP."; }
  systemctl enable --now wg-pi-update-check.timer >>"$LOG_FILE" 2>&1 || warn "Impossible d'activer la vérification des mises à jour."
  return 0
}

start_wg() { systemctl enable "wg-quick@$WG_IF" && systemctl restart "wg-quick@$WG_IF"; }

reload_wg() {
  wg_running || return 0
  if ! wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF") 2>>"$LOG_FILE"; then
    systemctl restart "wg-quick@$WG_IF" || warn "Le rechargement de WireGuard a échoué : sudo systemctl restart wg-quick@$WG_IF"
  fi
}

# Partie commune à l'installation et à la restauration
apply_system() {
  write_firewall_script
  write_sysctl
  run "Activation du routage" sysctl -q -p "$SYSCTL_FILE" || return 1
  open_ufw
  (( UNATTENDED )) && setup_unattended
  install_self || warn "Impossible d'installer la commande wg-pi dans $BIN_PATH."
  setup_timers
  if ! run "Démarrage de WireGuard" start_wg; then
    journalctl -u "wg-quick@$WG_IF" -n 20 --no-pager >&2
    return 1
  fi
  (( UPNP )) && upnp_open
  return 0
}

# ----------------------------------------------------------------------------
# UPnP (ouverture automatique du port sur la box) et DuckDNS
# ----------------------------------------------------------------------------
# Adresse que la box annonce côté Internet (UPnP), ou rien si elle ne répond pas.
upnp_external_ip() {
  local out ip
  command -v upnpc >/dev/null 2>&1 || return 1
  out=$(timeout 6 upnpc -m "$LAN_IF" -s 2>/dev/null) || true
  ip=$(sed -n 's/^ExternalIPAddress = //p' <<<"$out" | head -n1 | tr -d '[:space:]')
  is_ipv4 "$ip" || return 1
  printf '%s' "$ip"
}

# Trois etats, et non deux. « La box ne repond pas en UPnP » etait trompeur dans le cas
# le plus frequent : des appareils UPnP repondent bien sur le reseau — une imprimante,
# une TV, un NAS — mais aucun n'est une PASSERELLE. Sur Livebox, cela veut dire que
# l'option « UPnP IGD » est desactivee, alors que le partage multimedia UPnP/DLNA, lui,
# peut etre coche : l'utilisateur voit « UPnP » actif dans sa box et ne comprend pas.
upnp_etat() {   # ecrit : ok | sans-passerelle | absent
  local out
  command -v upnpc >/dev/null 2>&1 || { echo absent; return 0; }
  out=$(timeout 8 upnpc -m "$LAN_IF" -s 2>&1) || true
  if grep -q '^ExternalIPAddress = ' <<<"$out"; then echo ok; return 0; fi
  if grep -q 'UPnP device found' <<<"$out"; then echo sans-passerelle; return 0; fi
  echo absent
}

# Le conseil qui correspond a l'etat observe, et rien de plus.
upnp_conseil() {
  case $(upnp_etat) in
    sans-passerelle)
      warn "Des appareils UPnP répondent sur votre réseau, mais aucun n'est une passerelle Internet."
      txt "   Sur Livebox, c'est l'option ${BOLD}UPnP IGD${RESET} qu'il faut activer : elle est distincte" \
          "   du partage multimédia UPnP/DLNA, qui peut être coché sans elle." \
          "   Sinon, ouvrez le port à la main : ${BOLD}sudo wg-pi box${RESET}" \
          "   puis cessez d'être averti : ${BOLD}sudo wg-pi upnp off${RESET}"
      ;;
    *)
      warn "La box ne répond pas en UPnP (option désactivée ?)."
      txt "   Ouvrez le port à la main : ${BOLD}sudo wg-pi box${RESET}" \
          "   puis cessez d'être averti : ${BOLD}sudo wg-pi upnp off${RESET}"
      ;;
  esac
}

upnp_has_mapping() { upnpc -m "$LAN_IF" -l 2>/dev/null | grep -Eq "UDP +$WG_PORT->$LAN_IP:$WG_PORT( |$)"; }

# Adresse vers laquelle la box redirige CE port, quelle qu'elle soit. Sert à distinguer
# deux situations que « redirection introuvable » confondait : la box n'en a aucune, ou
# elle en a une qui pointe ailleurs — typiquement l'ancienne adresse du Pi après un
# changement de bail DHCP. Le remède n'est pas le même, et le second cas est invisible
# depuis l'interface de la box, où la ligne a l'air parfaitement normale.
upnp_mapping_target() {
  upnpc -m "$LAN_IF" -l 2>/dev/null |
    awk -v p="$WG_PORT" '$2 == "UDP" && $3 ~ ("^" p "->") {
      split($3, a, "->"); split(a[2], b, ":"); print b[1]; exit
    }'
}

upnp_map() {
  upnp_has_mapping && return 0
  upnpc -m "$LAN_IF" -d "$WG_PORT" UDP >/dev/null 2>&1   # ancienne redirection vers une autre IP
  upnpc -m "$LAN_IF" -e "WireGuard (wg-pi)" -a "$LAN_IP" "$WG_PORT" "$WG_PORT" UDP >/dev/null 2>&1
  upnp_has_mapping && return 0
  # Certaines box refusent les redirections permanentes : bail de 24 h, renouvelé par le timer
  upnpc -m "$LAN_IF" -e "WireGuard (wg-pi)" -a "$LAN_IP" "$WG_PORT" "$WG_PORT" UDP 86400 >/dev/null 2>&1
  upnp_has_mapping
}

upnp_open() {
  UPNP_OK=0
  local ext
  info "Ouverture automatique du port $WG_PORT/UDP sur la box (UPnP)…"
  if ! ext=$(upnp_external_ip); then
    upnp_conseil
    return 1
  fi
  if is_private_ipv4 "$ext" || is_cgnat "$ext"; then
    warn "Votre box n'a elle-même qu'une adresse privée ($ext) : il y a sans doute un autre routeur devant,"
    warn "ou votre opérateur partage son IP (CGNAT). La redirection devra aussi être faite sur l'autre routeur."
  fi
  if upnp_map; then
    UPNP_OK=1
    ok "Port $WG_PORT/UDP ouvert automatiquement sur la box"
    return 0
  fi
  warn "La box a refusé l'ouverture automatique : ouvrez le port à la main (guide pas à pas : sudo wg-pi box)."
  return 1
}

duckdns_call() {
  curl -fsS --max-time 20 -K - 2>/dev/null <<<"url = \"https://www.duckdns.org/update?domains=$1&token=$2&ip=\""
}

# ----------------------------------------------------------------------------
# Appareils (clients)
# ----------------------------------------------------------------------------
# Affiche « nom ip clé_publique état » (état : on, ou off si désactivé) pour chaque appareil de wg0.conf.
# Un appareil désactivé garde son bloc, commenté par « #~ ».
peers_table() {
  awk -v mark="$MARK" '
    index($0, mark " ") == 1 { name = substr($0, length(mark) + 2); state = "on"; next }
    name != "" {
      line = $0
      if (index(line, "#~ ") == 1) { line = substr(line, 4); state = "off" }
      split(line, f, " ")
      if (f[1] == "PublicKey") pub = f[3]
      if (f[1] == "AllowedIPs") { split(f[3], a, "/"); print name, a[1], pub, state; name = "" }
    }
  ' "$WG_CONF"
}

client_exists() { grep -qxF "$MARK $1" "$WG_CONF"; }
# (comparaisons forcées en texte : en awk, « 01 » et « 1 » seraient égaux en nombre)
client_pubkey() { peers_table | awk -v n="$1" '$1 "" == n "" { print $3 }'; }
client_names()  { peers_table | awk '{ print $1 }'; }
client_state()  { peers_table | awk -v n="$1" '$1 "" == n "" { print $4 }'; }

# Mode de routage d'un appareil : ce que SON fichier de configuration lui fait envoyer dans
# le tunnel. C'est le seul endroit où il est écrit — ni wg0.conf, ni settings.conf, ni
# access.conf ne le connaissent.
#
# Ne JAMAIS le déduire de DEFAULT_ROUTE : ce réglage n'est que la valeur proposée au
# prochain « wg-pi add », et créer un appareil dans l'autre mode est parfaitement légal.
# Fichier absent ou illisible : on répond « split », le mode qui ne déclenche aucun
# avertissement. Se taire vaut mieux qu'alarmer sur une lecture ratée.
client_route_mode() {
  grep -q '^AllowedIPs = 0\.0\.0\.0/0' "$CLIENTS_DIR/${1-}.conf" 2>/dev/null && { echo full; return 0; }
  echo split
}

# set_client_state <nom> on|off : coupe ou rétablit l'accès d'un appareil sans le supprimer.
# Désactivé, son bloc [Peer] reste dans wg0.conf (il garde son IP) mais commenté : wg-quick l'ignore.
set_client_state() {
  local tmp
  tmp=$(mktemp) || return 1
  awk -v m="$MARK $1" -v p="$MARK " -v st="$2" '
    $0 == m { inblk = 1; print; next }
    inblk && index($0, p) == 1 { inblk = 0 }
    inblk && NF && st == "off" && index($0, "#~ ") != 1 { print "#~ " $0; next }
    inblk && st == "on" && index($0, "#~ ") == 1 { print substr($0, 4); next }
    { print }
  ' "$WG_CONF" >"$tmp" && atomic_write "$WG_CONF" <"$tmp"
  rm -f "$tmp"
  reload_wg
}

next_free_ip() {
  local n
  local -A used=()
  while read -r _ ip _; do used[${ip##*.}]=1; done < <(peers_table)
  for (( n = 2; n <= 254; n++ )); do
    [[ -z ${used[$n]:-} ]] && { echo "$n"; return 0; }
  done
  return 1
}

# Copie la configuration dans ~/wireguard-clients de l'utilisateur (pour la récupérer facilement)
export_client() {
  local name=$1 user=${SUDO_USER:-} home group dir
  EXPORT_PATH=""
  [[ -n $user && $user != root ]] || return 0
  home=$(getent passwd "$user" | cut -d: -f6)
  [[ -d $home ]] || return 0
  group=$(id -gn "$user")
  dir="$home/wireguard-clients"
  install -d -m 700 -o "$user" -g "$group" "$dir" || return 0
  install -m 600 -o "$user" -g "$group" "$CLIENTS_DIR/$name.conf" "$dir/$name.conf" || return 0
  if qrencode -t png -s 8 -o "$dir/$name.png" <"$CLIENTS_DIR/$name.conf" 2>/dev/null; then
    chown "$user:$group" "$dir/$name.png"
    chmod 600 "$dir/$name.png"
  fi
  EXPORT_PATH="$dir/$name.conf"
}

# print_fetch_hint <chemin relatif au dossier personnel> : commande à taper sur l'ordinateur
# pour récupérer un fichier du Pi (destination explicite : pas de « . » final facile à oublier)
print_fetch_hint() {
  local src="$SUDO_USER@$LAN_IP:$1"
  txt "  Pour le récupérer, tapez sur l'ordinateur (pas sur le Pi) :" \
      "    Windows (PowerShell) : ${BOLD}scp $src \$HOME\\Downloads\\${RESET}" \
      "    Mac / Linux          : ${BOLD}scp $src ~/${RESET}" \
      "  ${DIM}La première fois, répondez « yes », puis tapez le mot de passe de « $SUDO_USER » sur le Pi.${RESET}"
}

show_client() {
  local name=$1
  echo
  qrencode -t ansiutf8 -m 2 <"$CLIENTS_DIR/$name.conf"
  txt "  ↑ QR code de « ${BOLD}$name${RESET} » : application WireGuard › ${BOLD}+${RESET} › ${BOLD}Scanner un code QR${RESET}"
  if [[ -n $EXPORT_PATH ]]; then
    txt "  Fichier pour un ordinateur : ${BOLD}$EXPORT_PATH${RESET} (+ image .png du QR code)"
    print_fetch_hint "wireguard-clients/$name.conf"
    txt "  Puis dans l'application WireGuard : ${BOLD}Importer un tunnel depuis un fichier${RESET}."
  else
    txt "  Fichier de configuration : ${BOLD}$CLIENTS_DIR/$name.conf${RESET}"
  fi
  echo
}

# add_client <nom> <full|split>
add_client() {
  local name=$1 route=${2:-$DEFAULT_ROUTE} n priv pub psk addr allowed dns_line=""
  valid_name "$name" || { fail "Nom invalide : 1 à 15 caractères parmi lettres, chiffres, - et _ (sans espace ni accent)."; return 1; }
  client_exists "$name" && { fail "Un appareil nommé « $name » existe déjà."; return 1; }
  n=$(next_free_ip) || { fail "Plus d'adresse libre dans le VPN (253 appareils maximum)."; return 1; }
  priv=$(wg genkey)
  pub=$(wg pubkey <<<"$priv")
  psk=$(wg genpsk)

  addr="$WG_NET4.$n/32"
  (( IPV6_ON )) && addr+=", ${WG_NET6}$n/128"
  if [[ $route == split ]]; then
    allowed="$WG_NET4.0/24, $LAN_NET"
    (( IPV6_ON )) && allowed+=", ${WG_NET6}/64"
  else
    # ::/0 même sans IPv6 : évite que le trafic IPv6 sorte hors du tunnel
    allowed="0.0.0.0/0, ::/0"
  fi
  [[ -n $CLIENT_DNS ]] && dns_line="DNS = $CLIENT_DNS"

  {
    echo
    echo "$MARK $name"
    echo "[Peer]"
    echo "PublicKey = $pub"
    echo "PresharedKey = $psk"
    echo "AllowedIPs = $addr"
  } >>"$WG_CONF"

  {
    echo "[Interface]"
    echo "PrivateKey = $priv"
    echo "Address = $addr"
    [[ -n $dns_line ]] && echo "$dns_line"
    echo
    echo "[Peer]"
    echo "PublicKey = $SERVER_PUBKEY"
    echo "PresharedKey = $psk"
    echo "Endpoint = $(endpoint_str)"
    echo "AllowedIPs = $allowed"
    echo "PersistentKeepalive = $KEEPALIVE"
  } >"$CLIENTS_DIR/$name.conf"
  chmod 600 "$CLIENTS_DIR/$name.conf"

  reload_wg
  export_client "$name"
  ok "Appareil « $name » créé (adresse VPN $WG_NET4.$n)"
  show_client "$name"
  # reload_wg fait « wg syncconf » : wg-quick ne rejoue pas son PostUp, donc le moteur
  # d'accès n'est pas réappliqué. Sans cette ligne, le nouvel appareil n'a aucun saut vers
  # la chaîne de son groupe, tombe sur WGPI-DENY, et ne joint RIEN — alors que le QR code
  # vient de s'afficher et que tous les diagnostics restent verts.
  # --deja-valide : la liste des appareils change, mais pas ce que les appareils déjà en
  # place peuvent joindre. Rien à revalider, donc rien à redemander.
  access_apply_apres_ecriture --deja-valide
}

# Dossier ~/wireguard-clients de l'utilisateur qui a lancé sudo (vide si root direct)
user_export_dir() {
  local user=${SUDO_USER:-} home
  [[ -n $user && $user != root ]] || return 0
  home=$(getent passwd "$user" | cut -d: -f6)
  [[ -n $home ]] && echo "$home/wireguard-clients"
}

remove_client() {
  local name=$1 tmp dir
  client_exists "$name" || { fail "Aucun appareil nommé « $name »."; return 1; }
  tmp=$(mktemp)
  # Les lignes vides sont retenues puis écrites devant la ligne suivante : pas de ligne vide en trop
  awk -v m="$MARK $name" -v p="$MARK " '
    $0 == m { skip = 1; next }
    skip && index($0, p) == 1 { skip = 0 }
    skip { next }
    /^[[:space:]]*$/ { blank = blank $0 "\n"; next }
    { printf "%s", blank; blank = ""; print }
  ' "$WG_CONF" >"$tmp" && atomic_write "$WG_CONF" <"$tmp"
  rm -f "$tmp" "$CLIENTS_DIR/$name.conf"
  dir=$(user_export_dir)
  if [[ -n $dir ]]; then
    rm -f "$dir/$name.conf" "$dir/$name.png"
  else
    # Lancé sans sudo (interface web) : on retire la copie où qu'elle soit
    for dir in /home/*/wireguard-clients; do
      [[ -d $dir ]] && rm -f "$dir/$name.conf" "$dir/$name.png"
    done
  fi
  reload_wg
  ok "Appareil « $name » supprimé : il ne peut plus se connecter."
}

# pick_client <variable> <question> : fait choisir un appareil dans la liste
pick_client() {
  local -a names
  local c
  mapfile -t names < <(client_names)
  (( ${#names[@]} )) || { info "Aucun appareil pour l'instant. Ajoutez-en un avec : sudo wg-pi add"; return 1; }
  interactive || { fail "Précisez le nom de l'appareil (appareils : ${names[*]})."; return 1; }
  choose c "$2" 1 "${names[@]}"
  printf -v "$1" '%s' "${names[c - 1]}"
}

latest_handshake() { wg show "$WG_IF" latest-handshakes 2>/dev/null | awk -v k="$1" '$1 == k { print $2 }'; }
peer_endpoint()    { wg show "$WG_IF" endpoints 2>/dev/null | awk -v k="$1" '$1 == k { print $2 }'; }

# wait_handshake <clé publique> <secondes> : 0 = connecté, 1 = délai dépassé, 2 = passé par l'utilisateur
wait_handshake() {
  local pub=$1 timeout=${2:-300} start now ts
  start=$(date +%s)
  info "J'attends la connexion de l'appareil… (appuyez sur Entrée pour passer ce test)"
  while true; do
    ts=$(latest_handshake "$pub")
    if [[ -n $ts && $ts != 0 ]]; then printf '\r\033[K'; return 0; fi
    now=$(date +%s)
    if (( now - start >= timeout )); then printf '\r\033[K'; return 1; fi
    printf '\r   ⏳ encore %3d s… ' $(( timeout - (now - start) ))
    if IFS= read -r -t 2 _ <"$TTY"; then printf '\r\033[K'; return 2; fi
  done
}

# ----------------------------------------------------------------------------
# Accès : groupes d'appareils, ressources de la maison et règles d'accès.
#
# Tout tient dans un seul fichier, $ACCESS_FILE, en champs séparés par « | ».
#
# Un SEUL fichier, parce que « mv » n'est atomique que pour un fichier : les lecteurs
# (cmd_json, firewall.sh) ne prennent donc aucun verrou et ne peuvent jamais voir un
# état à moitié écrit. Avec plusieurs fichiers, un lecteur mélangerait la nouvelle
# composition d'un groupe avec l'ancienne version d'une règle.
#
# Le séparateur « | » et non la tabulation : la tabulation est un caractère IFS blanc,
# donc « read » fusionne les délimiteurs consécutifs. Une règle sans port aurait
# silencieusement décalé tous les champs suivants, et rien ne l'aurait signalé.
#
# Jamais dans settings.conf, que load_settings charge par « source » : un libellé y
# deviendrait du code shell exécuté en root. Jamais dans wg0.conf non plus, dont
# peers_table termine la lecture d'un bloc sur la ligne AllowedIPs.
#
# Format :
#   V|<version>
#   MODE|ouvert                        ouvert = aucun filtrage, comportement historique
#   GROUP|<id>|<libellé>
#   MEMBER|<appareil>|<groupe>
#   RES|<id>|<libellé>|<ip ou cidr>
#   POLICY|<id>|<actif>|<source>|<destination>|<proto>|<ports>|<sens>|<libellé>
#
# Sources      : grp:<id>
# Destinations : internet | maison | pi | res:<id> | grp:<id>
# Protocoles   : any | tcp | udp | tcpudp | icmp
# Sens         : aller (seule la source initie) | deux
# ----------------------------------------------------------------------------

# Le groupe « tous » est VIRTUEL : jamais écrit en lignes MEMBER, calculé à la lecture.
# Rien à réconcilier quand un appareil est ajouté, aucune dérive possible, et tout nouvel
# appareil est immédiatement couvert par les règles qui l'utilisent.
access_is_all() { [[ ${1-} == "$ACCESS_ALL" ]]; }

# Contenu du fichier, ou le contenu par défaut s'il n'existe pas encore. Toute la lecture
# passe par ici : une installation sans fichier se comporte donc exactement comme avant.
access_cat() {
  if [[ -r $ACCESS_FILE ]]; then
    cat "$ACCESS_FILE"
  else
    echo "V|$ACCESS_VER"
    echo "MODE|ouvert"
  fi
}

# access_rows <TYPE> : les lignes du type demandé, préfixe retiré. Les champs sont
# reconstruits plutôt que découpés par une expression : rien à échapper, donc rien à
# casser, et un libellé contenant « | » resterait entier.
access_rows() {
  access_cat | awk -F'|' -v t="$1" '
    NF && $1 == t {
      out = $2
      for (i = 3; i <= NF; i++) out = out "|" $i
      print out
    }'
}

# Mode courant. Le test porte sur « filtre » et jamais sur « ouvert » : un fichier vide,
# tronqué ou illisible doit laisser passer le trafic, jamais déclencher un filtrage.
access_mode() {
  local m
  m=$(access_cat | awk -F'|' '$1 == "MODE" { print $2; exit }')
  [[ $m == filtre ]] && { echo filtre; return 0; }
  echo ouvert
}

access_group_exists() {
  access_is_all "${1-}" && return 0
  access_rows GROUP | awk -F'|' -v g="${1-}" '$1 == g { f = 1 } END { exit !f }'
}

# Ce groupe a-t-il une règle active qui donne Internet ? DEUX destinations le donnent :
# « internet », et « tout » qui ne pose aucune contrainte de destination. Les oublier l'une
# ou l'autre ferait un avertissement faux, c'est-à-dire pire que pas d'avertissement.
# access_rows retire le préfixe de type : l'activité est $2 et la destination $4.
access_group_has_internet() {
  # Une ressource peut couvrir tout Internet : « resource add monde 0.0.0.0/0 » est accepté,
  # et le moteur en fait « -d 0.0.0.0/0 -j ACCEPT ». Ne regarder que les destinations
  # nommées faisait sonner l avertissement « sans Internet » sur un appareil qui a tout.
  # Les ressources sont lues d abord, séparées des règles par une ligne « -- » : access_rows
  # retire le préfixe de type, donc une ressource est id|libellé|cible|mac.
  { access_rows RES; echo '--'; access_rows POLICY; } | awk -F'|' -v g="grp:${1-}" '
    $1 == "--" { regles = 1; next }
    !regles { cible[$1] = $3; next }
    $2 == 1 && $3 == g && ($4 == "internet" || $4 == "tout") { f = 1 }
    $2 == 1 && $3 == g && $4 ~ /^res:/ && cible[substr($4, 5)] == "0.0.0.0/0" { f = 1 }
    END { exit !f }'
}

access_res_exists() {
  access_rows RES | awk -F'|' -v r="${1-}" '$1 == r { f = 1 } END { exit !f }'
}

# Rend la cible TELLE QUE LE NOYAU LA VERRA. access_target_host_bits refuse désormais
# « 192.168.1.20/24 » à la saisie, mais un access.conf écrit par une version antérieure ou
# à la main peut en contenir : on normalise ici plutôt que de laisser l'écran annoncer une
# machine unique là où le pare-feu ouvre tout un réseau. « access check » le signale à part.
access_res_target() {
  local t
  t=$(access_rows RES | awk -F'|' -v r="${1-}" '$1 == r { print $3; exit }')
  if access_target_host_bits "$t"; then
    network_of "${t%/*}" "${t#*/}"
  else
    printf '%s
' "$t"
  fi
}

# La MAC est le CINQUIÈME champ du fichier, mais le QUATRIÈME ici : access_rows retire le
# préfixe de type. Un « print $5 » écrit de mémoire lirait du vide sans rien signaler.
access_res_mac() {
  access_rows RES | awk -F'|' -v r="${1-}" '$1 == r { print $4; exit }'
}

# Libellé d'un groupe, ou son identifiant à défaut.
access_group_label() {
  local l
  access_is_all "${1-}" && { echo "Tous les appareils"; return 0; }
  l=$(access_rows GROUP | awk -F'|' -v g="${1-}" '$1 == g { print $2; exit }')
  echo "${l:-${1-}}"
}

access_res_label() {
  local l
  l=$(access_rows RES | awk -F'|' -v r="${1-}" '$1 == r { print $2; exit }')
  echo "${l:-${1-}}"
}

# Groupes d'un appareil, « tous » compris.
access_device_groups() {
  access_rows MEMBER | awk -F'|' -v d="${1-}" '$1 == d { print $2 }' | sort -u
  echo "$ACCESS_ALL"
}

# Appareils d'un groupe. Pour « tous », la liste complète des appareils configurés.
access_group_devices() {
  if access_is_all "${1-}"; then
    peers_table | awk '{ print $1 }'
    return 0
  fi
  access_rows MEMBER | awk -F'|' -v g="${1-}" '$2 == g { print $1 }' | sort -u
}

# Libellé lisible d'une destination de règle.
access_dest_label() {
  case ${1-} in
    tout)     echo "Tout le trafic" ;;
    internet) echo "Internet" ;;
    maison)   echo "Le réseau de la maison (${LAN_NET:-?})" ;;
    pi)       echo "Le Raspberry Pi lui-même" ;;
    res:*)    echo "$(access_res_label "${1#res:}") ($(access_res_target "${1#res:}"))" ;;
    grp:*)    echo "Le groupe « $(access_group_label "${1#grp:}") »" ;;
    *)        echo "${1-}" ;;
  esac
}

# Le même nom, SANS adresse : pour ce qui est ÉCRIT dans le fichier.
#
# Le libellé automatique d'une règle était calculé une fois avec access_dest_label, donc
# avec l'adresse du moment, puis gravé. cmd_resource promet pourtant, en commentaire, que
# « toutes les règles res:<nom> suivent la nouvelle adresse sans changer d'un caractère à
# l'écran » : la destination suivait bien, mais le titre stocké gardait l'ANCIENNE adresse,
# et « access list » affichait deux adresses différentes pour la même règle. Un titre ne
# doit porter que ce qui ne bouge pas ; l'adresse est affichée à côté, à jour.
access_dest_label_fixe() {
  case ${1-} in
    res:*)  access_res_label "${1#res:}" ;;
    maison) echo "Le réseau de la maison" ;;
    *)      access_dest_label "${1-}" ;;
  esac
}

# Affichage d'une liste de ports. Surtout pas une substitution du tiret : ${p/-/ à }
# transformerait 8000-9000 en « 8000 à 9000 » mais aussi 80,8000-9000 de travers.
access_ports_label() {
  [[ -z ${1-} ]] && { echo "tous les ports"; return 0; }
  echo "${1//,/, }"
}

# emit <ligne...> : imprime chaque argument sur sa propre ligne.
emit() { local x; for x in "$@"; do echo "$x"; done; }

# --- validation de saisie ---------------------------------------------------
# Les identifiants suivent exactement valid_name, pour trois raisons cumulées : la limite
# de 28 caractères des noms de chaînes iptables, le découpage par espaces au moment
# d'appliquer les règles, et le fait qu'un identifiant se retrouve dans des noms de
# chaînes. Les LIBELLÉS, eux, sont libres et accentués : ils passent par json_esc.
access_valid_id() { valid_name "${1-}"; }
# Un libelle est du texte libre, mais access.conf est un format a barres verticales, et
# « RES|<id>|<libelle>|<cible> » place le libelle AU MILIEU : une barre y decalerait la
# cible, et la ressource designerait alors une autre machine. On refuse donc la barre,
# les caracteres de controle, et on borne la longueur.
access_valid_label() {
  local v=${1-}
  (( ${#v} <= 60 )) || return 1
  [[ $v == *"|"* ]] && return 1
  [[ $v == *[[:cntrl:]]* ]] && return 1
  return 0
}

access_valid_proto() {
  case ${1-} in any|tcp|udp|tcpudp|icmp) return 0 ;; *) return 1 ;; esac
}

access_valid_dir() {
  case ${1-} in aller|deux) return 0 ;; *) return 1 ;; esac
}

# Une cible de ressource : une adresse IPv4 ou un réseau IPv4.
# Une adresse MAC, et RIEN d'autre : aa:bb:cc:dd:ee:ff. Le séparateur est le deux-points,
# comme l'écrit « ip neigh », et les tirets de Windows sont acceptés à la saisie puis
# normalisés — jamais stockés tels quels, sinon deux écritures de la même carte donneraient
# deux chaînes différentes.
#
# La sévérité n'est pas du zèle. access_check ne détectait une barre verticale glissée dans
# un LIBELLÉ de ressource que parce que quatre champs étaient la seule arité légitime : au
# cinquième champ, « RES|nas|Le NAS|192.168.1.99|192.168.1.20 » redeviendrait indiscernable
# d'une ressource munie d'une MAC. C'est ce validateur qui reprend ce rôle, et il ne peut le
# tenir que s'il refuse une adresse IP.
access_valid_mac() {
  [[ ${1-} =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]
}

# aa-bb-... ou AA:BB:... deviennent aa:bb:... Appelé AVANT la validation.
access_norm_mac() {
  local m=${1-}
  m=${m//-/:}
  printf '%s' "${m,,}"
}

access_valid_target() {
  local t=${1-}
  if [[ $t == */* ]]; then
    is_ipv4 "${t%/*}" || return 1
    [[ ${t#*/} =~ ^[0-9]{1,2}$ ]] && (( 10#${t#*/} <= 32 ))
  else
    is_ipv4 "$t"
  fi
}

# Vrai si la cible est un réseau dont les bits d'hôte ne sont pas nuls : « 192.168.1.20/24 ».
#
# Le noyau MASQUE ces bits. « -d 192.168.1.20/24 » devient « -d 192.168.1.0/24 », soit les
# 254 machines du réseau, box comprise — pendant que le panneau, « access list » et le
# libellé automatique affichent tous « 192.168.1.20/24 », c'est-à-dire une machine unique.
# Or « 192.168.1.20/24 » est exactement ce qu'on recopie depuis les réglages réseau de sa
# machine : un caractère de trop transforme un accès au NAS en accès à toute la maison.
#
# On REFUSE à la saisie plutôt que de normaliser : les deux lectures sont plausibles, et
# en choisir une en silence serait choisir la plus large. L'utilisateur tranche.
access_target_host_bits() {
  local t=${1-}
  [[ $t == */* ]] || return 1
  access_valid_target "$t" || return 1
  [[ $(network_of "${t%/*}" "${t#*/}") != "$t" ]]
}

# Liste de ports : vide (tous les ports), ou des entrées « N » et « N-M » séparées par des
# virgules. Le budget est contrôlé ici parce que « -m multiport » n'accepte que 15 ports,
# une plage en comptant deux : mieux vaut refuser à la saisie qu'échouer à l'application.
access_valid_ports() {
  local p=${1-} item lo hi budget=0
  [[ -z $p ]] && return 0
  for item in ${p//,/ }; do
    # Un zéro en tête est refusé. iptables lit « 053 » comme de l'OCTAL, donc 43 : la
    # règle ouvrait un autre port que celui affiché partout, et le garde-fou DNS — qui
    # normalise en décimal avec « 10# » — déclarait couvert un DNS en réalité fermé. Deux
    # lectures du même texte, dont une invisible. Mieux vaut refuser une écriture ambiguë
    # que la laisser produire deux vérités.
    [[ $item =~ (^|-)0[0-9] ]] && return 1
    if [[ $item =~ ^[0-9]{1,5}$ ]]; then
      valid_port "$item" || return 1
      budget=$(( budget + 1 ))
    elif [[ $item =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
      lo=${BASH_REMATCH[1]} hi=${BASH_REMATCH[2]}
      valid_port "$lo" && valid_port "$hi" || return 1
      (( 10#$lo < 10#$hi )) || return 1
      budget=$(( budget + 2 ))
    else
      return 1
    fi
  done
  (( budget <= 15 ))
}

# Le sens « deux » n'est filtrable que vers un groupe : c'est le seul cas où les deux
# sens du trafic traversent wg0 et passent donc par le moteur. Vers Internet, la maison ou
# une ressource, le trafic entrant vient de l'autre interface, ne traverse pas la chaîne du
# moteur, et dépend de la box et d'UFW : promettre un filtrage symétrique serait faux.
access_valid_two_way() {   # <sens> <destination>
  [[ ${1-} != deux ]] && return 0
  [[ ${2-} == grp:* ]]
}

# Forme d'une destination. L'existence de la ressource ou du groupe est vérifiée à part :
# ici on ne juge que la syntaxe.
access_valid_dest() {
  case ${1-} in
    tout|internet|maison|pi) return 0 ;;
    res:*) access_valid_id "${1#res:}" ;;
    grp:*) access_valid_id "${1#grp:}" ;;
    *) return 1 ;;
  esac
}

# --- écriture ---------------------------------------------------------------
# access_save : lit le contenu voulu sur l'entrée standard, retire les références mortes,
# ordonne les lignes, et installe le tout atomiquement.
#
# Les références mortes sont PURGÉES à l'écriture plutôt que refusées : un appareil
# supprimé à la main dans wg0.conf ne bloque donc jamais la commande suivante, et
# l'anomalie se résorbe d'elle-même. L'ordre des lignes est fixe pour que le fichier soit
# stable d'une écriture à l'autre, donc lisible, comparable et testable.
access_save() {
  local src type a b c d e f g h name mode=ouvert ver=$ACCESS_VER
  local -A dev=() grp=() res=() seen=()
  local -a groups=() members=() resources=() policies=()
  src=$(cat)

  while read -r name _; do
    [[ -n $name ]] && dev[$name]=1
  done < <(peers_table)

  # Premier passage : ce que le contenu voulu déclare.
  while IFS='|' read -r type a b c d e f g h; do
    case $type in
      V)     [[ -n $a ]] && ver=$a ;;
      MODE)  if [[ $a == filtre ]]; then mode=filtre; else mode=ouvert; fi ;;
      GROUP) if [[ -n $a ]] && ! access_is_all "$a"; then grp[$a]=1; fi ;;
      RES)   [[ -n $a ]] && res[$a]=1 ;;
    esac
  done <<<"$src"

  # Second passage : on retient, en écartant tout ce qui pointe dans le vide.
  while IFS='|' read -r type a b c d e f g h; do
    case $type in
      GROUP)
        [[ -n $a ]] || continue
        access_is_all "$a" && continue            # « tous » est virtuel, jamais écrit
        [[ -n ${seen[G$a]:-} ]] && continue
        seen[G$a]=1
        groups+=("GROUP|$a|$b")
        ;;
      RES)
        [[ -n $a ]] || continue
        [[ -n ${seen[R$a]:-} ]] && continue
        seen[R$a]=1
        # « ${d:+|$d} » et non « |$d » : sans ressource munie d'une MAC, le fichier doit
        # rester octet pour octet celui d'avant. Trois tests comparent son contenu littéral,
        # et surtout une barre vide en fin de ligne serait un cinquième champ — donc une MAC
        # vide que access_check signalerait à tort sur toutes les installations existantes.
        resources+=("RES|$a|$b|$c${d:+|$d}")
        ;;
      MEMBER)
        [[ -n $a && -n $b ]] || continue
        [[ -n ${dev[$a]:-} ]] || continue         # appareil disparu
        [[ -n ${grp[$b]:-} ]] || continue         # groupe disparu
        [[ -n ${seen[M$a/$b]:-} ]] && continue    # doublon
        seen[M$a/$b]=1
        members+=("MEMBER|$a|$b")
        ;;
      POLICY)
        [[ -n $a ]] || continue
        [[ -n ${seen[P$a]:-} ]] && continue
        # La source est toujours un groupe. Une règle qui pointe un groupe disparu est
        # écartée, « tous » étant toujours valide puisqu il est virtuel.
        case $c in
          grp:*) [[ -n ${grp[${c#grp:}]:-} ]] || access_is_all "${c#grp:}" || continue ;;
          *) continue ;;
        esac
        case $d in
          grp:*) [[ -n ${grp[${d#grp:}]:-} ]] || access_is_all "${d#grp:}" || continue ;;
          res:*) [[ -n ${res[${d#res:}]:-} ]] || continue ;;
        esac
        seen[P$a]=1
        policies+=("POLICY|$a|$b|$c|$d|$e|$f|$g|$h")
        ;;
    esac
  done <<<"$src"

  {
    echo "# Généré et relu par wg-pi. Champs séparés par « | ». Après une modification à"
    echo "# la main : sudo wg-pi access check"
    echo "V|$ver"
    echo "MODE|$mode"
    emit "${groups[@]+"${groups[@]}"}" | sort
    emit "${resources[@]+"${resources[@]}"}" | sort
    emit "${members[@]+"${members[@]}"}" | sort
    emit "${policies[@]+"${policies[@]}"}" | sort
  } | atomic_write "$ACCESS_FILE" 600
}

# Crée le fichier s'il n'existe pas, sans rien changer d'autre.
access_init() {
  [[ -f $ACCESS_FILE ]] && return 0
  install -d -m 700 "$STATE_DIR" || return 1
  access_cat | access_save
}

# ----------------------------------------------------------------------------
# Guides
# ----------------------------------------------------------------------------
# print_box_guide <redirection 0|1> <réservation DHCP 0|1>
print_box_guide() {
  local fwd=${1:-1} res=${2:-0} name url fwd_path res_path host
  local -a extra=()
  host=$(hostname)
  case ${ISP:-} in
    free)
      name="Freebox"; url="http://mafreebox.freebox.fr (ou l'application Freebox Connect)"
      fwd_path="Paramètres de la Freebox › Mode avancé › Gestion des ports › Ajouter une redirection"
      res_path="Paramètres de la Freebox › DHCP › Baux statiques › Ajouter un bail DHCP statique"
      extra=("Ligne Free récente ? L'IPv4 est peut-être « partagée » : seuls certains ports sont alors"
             "redirigeables. Demandez l'IP fixe V4 « full-stack » (gratuit) dans l'espace abonné :"
             "Ma Freebox › Demander une adresse IP fixe V4 full-stack, puis redémarrez la Freebox.") ;;
    orange)
      name="Livebox"; url="http://192.168.1.1 (identifiant « admin », mot de passe sur l'étiquette de la box)"
      fwd_path="Paramètres avancés › Réseau › NAT/PAT (règle personnalisée)"
      res_path="Paramètres avancés › Réseau › DHCP › Baux DHCP statiques" ;;
    sfr)
      name="box SFR"; url="http://192.168.1.1"
      fwd_path="Réseau v4 › NAT (translation de ports)"
      res_path="Réseau v4 › DHCP › Adresses statiques" ;;
    bouygues)
      name="Bbox"; url="https://mabbox.bytel.fr (ou http://192.168.1.254)"
      fwd_path="Services de la Bbox › Redirection de ports (NAT/PAT)"
      res_path="Réseau domestique › DHCP › Attribuer une adresse IP fixe" ;;
    *)
      name="box"; url="http://${LAN_GW:-192.168.1.1}"
      fwd_path="menu « Redirection de ports », « NAT/PAT », « Port forwarding » ou « Serveur virtuel »"
      res_path="menu « DHCP » › « Bail statique » ou « Réservation d'adresse »" ;;
  esac

  txt "Connectez-vous à votre ${BOLD}$name${RESET} depuis un appareil de la maison :" "   $url" ""
  if (( fwd )); then
    txt "${BOLD}① Ouvrir le port du VPN${RESET} — $fwd_path"
    kv "Nom / application" "WireGuard"
    kv "Protocole" "UDP (pas TCP)"
    kv "Port externe" "$WG_PORT"
    kv "Port interne" "$WG_PORT"
    kv "Appareil / IP" "$LAN_IP ($host)"
    echo
  fi
  if (( res )); then
    txt "${BOLD}$( (( fwd )) && echo ② || echo ①) Réserver l'adresse du Pi${RESET} — $res_path"
    kv "Appareil (adresse MAC)" "$LAN_MAC ($host)"
    kv "Adresse IP" "$LAN_IP"
    echo
  fi
  if (( ${#extra[@]} )); then
    warn "${extra[0]}"
    printf '   %s\n' "${extra[@]:1}"
    echo
  fi
  txt "${DIM}(Les noms des menus peuvent varier légèrement selon le modèle de box.)${RESET}"
}

# Explique une ligne qui ne peut pas recevoir de connexion entrante, et quoi demander.
print_cgnat_guide() {
  txt "${BOLD}Pourquoi c’est bloquant${RESET} : un VPN à la maison suppose que vos appareils puissent" \
      "joindre votre box depuis l’extérieur. Ici elle ne l’est pas — soit l’opérateur partage la" \
      "même adresse publique entre plusieurs abonnés, soit un autre routeur se trouve devant" \
      "elle — et aucune redirection de port ne peut y changer quoi que ce soit." ""
  txt "${BOLD}La solution${RESET} : une adresse IPv4 publique, à demander à votre opérateur (souvent gratuit)."
  case ${ISP:-} in
    free)     txt "   Chez Free : espace abonné › Ma Freebox › « Demander une adresse IP fixe V4" \
                  "   full-stack » (gratuit), puis redémarrez la Freebox." ;;
    orange)   txt "   Chez Orange : l’IPv4 publique est la règle sur la fibre et l’ADSL. Ce blocage vient" \
                  "   plutôt d’un accès 4G/5G, ou d’un routeur supplémentaire devant la Livebox." ;;
    sfr|bouygues)
              txt "   Chez $(isp_label "$ISP") : demandez au support une IPv4 publique, non partagée." ;;
    *)        txt "   Box 4G/5G, Starlink, partage de connexion depuis un téléphone : ces accès sont" \
                  "   presque toujours partagés, et l’opérateur n’y propose pas d’IPv4 publique." ;;
  esac
  echo
  txt "wg-pi ne peut pas contourner ça : il configure un serveur WireGuard chez vous, et c’est" \
      "votre ligne qui ne peut pas être jointe depuis l’extérieur." ""
}

print_troubleshooting() {
  txt "" "${BOLD}Pistes à vérifier :${RESET}"
  if [[ $REACH == cgnat ]]; then
    txt "  • ${BOLD}Votre ligne ne peut pas recevoir de connexion depuis Internet${RESET} — c’est la cause" \
        "    la plus probable, et la redirection de la box n’y changera rien." \
        "    ${REACH_WHY:-Votre box n’est pas directement joignable depuis Internet.}" \
        "    → demandez une IPv4 publique à votre opérateur (souvent gratuit)."
  fi
  txt "  • La redirection du port ${BOLD}$WG_PORT en UDP${RESET} vers ${BOLD}$LAN_IP${RESET} est-elle enregistrée sur la box ?" \
      "  • Le téléphone est-il bien en 4G/5G (Wi-Fi coupé) ?" \
      "  • Le tunnel est-il activé dans l'application WireGuard ?" \
      "  • L'adresse « $ENDPOINT » est-elle à jour ? (IP publique actuelle : ${PUBLIC_IP:-inconnue})"
  [[ $ISP == free && $REACH != cgnat ]] && txt "  • Free : votre IPv4 est peut-être partagée (voir « sudo wg-pi box »)."
  txt "  • Lancez ${BOLD}sudo wg-pi check${RESET} pour un diagnostic complet." ""
}

# ----------------------------------------------------------------------------
# Installation : étapes
# ----------------------------------------------------------------------------
banner() {
  printf '\n%s\n' "${BOLD}${CYAN}  ╔════════════════════════════════════════════════╗"
  printf '%s\n'   "  ║   wg-pi — votre VPN WireGuard à la maison      ║"
  printf '%s\n'   "  ╚════════════════════════════════════════════════╝${RESET}  ${DIM}v$WGPI_VERSION${RESET}"
  echo
}

step_intro() {
  banner
  txt "Ce script transforme ce Raspberry Pi en ${BOLD}serveur VPN WireGuard${RESET}." \
      "Vos appareils (téléphone, PC…) pourront se connecter à la maison depuis" \
      "n'importe où, de façon chiffrée : Wi-Fi public sécurisé, accès au NAS, etc." "" \
      "Je m'occupe de tout : installation, clés, pare-feu, QR codes…" \
      "Votre seule tâche : ${BOLD}ouvrir un port sur la box${RESET} (je vous guide, ou je le fais via UPnP)." "" \
      "${DIM}Astuce : appuyez sur Entrée pour accepter la réponse proposée entre [crochets].${RESET}" ""
  pause
}

step_system() {
  title "Étape 1/$STEPS — Vérification du système"
  [[ -r /etc/os-release ]] || die "Système non reconnu (/etc/os-release absent)."
  local id like ver pretty model
  id=$(os_field ID); like=$(os_field ID_LIKE); ver=$(os_field VERSION_ID); pretty=$(os_field PRETTY_NAME)
  model=""
  [[ -r /proc/device-tree/model ]] && model=$(tr -d '\0' </proc/device-tree/model)
  kv "Système" "${pretty:-?}"
  kv "Matériel" "${model:-$(uname -m)}"
  kv "Noyau" "$(uname -r)"
  echo
  [[ $id == debian || $id == raspbian || $like == *debian* ]] ||
    die "Ce script est prévu pour Raspberry Pi OS / Debian (système détecté : ${pretty:-inconnu})."
  if [[ $id == debian || $id == raspbian ]] && [[ $ver =~ ^[0-9]+$ ]] && (( ver < 11 )); then
    die "Debian $ver est trop ancien : il faut Debian 11 (Bullseye) ou plus récent."
  fi
  [[ -d /run/systemd/system ]] || die "systemd est nécessaire."
  command -v apt-get >/dev/null 2>&1 || die "apt-get est introuvable."

  if [[ -f $WG_CONF ]]; then
    warn "Une configuration WireGuard existe déjà ($WG_CONF), peut-être créée par PiVPN ou à la main."
    txt "   Je peux la mettre de côté (copie de sauvegarde) et la remplacer. L'ancien VPN sera arrêté."
    ask_yn "Remplacer l'ancienne configuration ?" n || die "Installation annulée : rien n'a été modifié."
    systemctl disable --now "wg-quick@$WG_IF" >>"$LOG_FILE" 2>&1
    mv "$WG_CONF" "$WG_CONF.avant-wg-pi.$(date +%Y%m%d-%H%M%S)" || die "Impossible de déplacer $WG_CONF."
    ok "Ancienne configuration mise de côté dans $WG_DIR"
  fi

  ensure_packages wireguard-tools qrencode iptables curl ca-certificates ||
    die "L'installation des paquets a échoué (connexion Internet ?)."
  check_wg_module || exit 1
  ok "Système compatible, WireGuard est disponible"
}

step_network() {
  title "Étape 2/$STEPS — Votre réseau local"
  detect_network
  kv "Connexion" "$LAN_IF ($(iface_kind "$LAN_IF"))"
  kv "Adresse du Pi" "$LAN_IP"
  kv "Box (passerelle)" "${LAN_GW:-?}"
  kv "Réseau local" "$LAN_NET"
  kv "Adresse MAC" "$LAN_MAC"
  echo
  [[ $(iface_kind "$LAN_IF") == Wi-Fi ]] && { warn "Le Pi est en Wi-Fi : ça marche, mais un câble Ethernet est plus fiable pour un serveur."; echo; }
  is_private_ipv4 "$LAN_IP" || warn "Le Pi a directement une adresse publique : aucune box à configurer, a priori."

  if ! ip -4 addr show dev "$LAN_IF" | grep -q "inet $LAN_IP/.* dynamic"; then
    IP_MODE="static"
    ok "Le Pi a déjà une adresse IP fixe"
    return 0
  fi

  txt "La box a prêté l'adresse ${BOLD}$LAN_IP${RESET} à ce Pi, mais elle peut la changer un jour" \
      "(après une coupure…). Or la box doit toujours envoyer le VPN vers la même adresse." ""
  local -a opts=("Je réserverai cette adresse dans ma box (recommandé, je vous montre où à la fin)")
  local nm=0 c
  if command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager &&
     LC_ALL=C nmcli -t -f DEVICE,STATE device 2>/dev/null | grep -q "^$LAN_IF:connected"; then
    nm=1
    opts+=("Fixer l'adresse $LAN_IP directement sur le Pi (NetworkManager)")
  fi
  opts+=("Je verrai plus tard")
  choose c "Comment garder cette adresse ?" 1 "${opts[@]}"
  if (( c == 1 )); then IP_MODE="reserve"
  elif (( nm && c == 2 )); then IP_MODE="nm"
  else IP_MODE="later"
  fi
}

set_static_nm() {
  local con dns
  con=$(LC_ALL=C nmcli -g GENERAL.CONNECTION device show "$LAN_IF" 2>/dev/null | sed 's/\\:/:/g')
  [[ -n $con ]] || return 1
  dns=$(LC_ALL=C nmcli -g IP4.DNS device show "$LAN_IF" 2>/dev/null | tr '|' ',' | tr -d ' ')
  [[ -n $dns ]] || dns=$LAN_GW
  nmcli con mod "$con" ipv4.method manual ipv4.addresses "$LAN_IP/$LAN_PREFIX" \
    ipv4.gateway "$LAN_GW" ipv4.dns "$dns" &&
    nmcli device reapply "$LAN_IF"
}

ask_duckdns() {
  interactive || { warn "DuckDNS demande une saisie : relancez sans --yes."; return 1; }
  txt "" "${BOLD}Créer votre nom DuckDNS (gratuit, 2 minutes) :${RESET}" \
      "  1. Sur votre téléphone ou PC, ouvrez ${BOLD}https://www.duckdns.org${RESET}" \
      "  2. Connectez-vous (compte Google, GitHub, Reddit…)" \
      "  3. Choisissez un nom (ex. ${BOLD}chezmoi-vpn${RESET}) puis cliquez sur « add domain »" \
      "  4. Copiez le ${BOLD}token${RESET} affiché en haut de la page" ""
  local sub token resp
  while true; do
    ask sub "Nom DuckDNS choisi, sans .duckdns.org (vide = annuler)" ""
    sub=${sub,,}; sub=${sub#*://}; sub=${sub%%/*}; sub=${sub%.duckdns.org}
    [[ -z $sub ]] && return 1
    [[ $sub =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] && break
    warn "Nom invalide : lettres minuscules, chiffres et tirets uniquement."
  done
  while true; do
    ask token "Token DuckDNS (vide = annuler)" ""
    [[ -z $token ]] && return 1
    if [[ ! $token =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
      warn "Ce n'est pas un token DuckDNS (format attendu : xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx)."
      continue
    fi
    info "Vérification auprès de DuckDNS…"
    resp=$(duckdns_call "$sub" "$token")
    [[ $resp == OK* ]] && break
    warn "DuckDNS a refusé (réponse : ${resp:-aucune}). Vérifiez le nom et le token."
  done
  ok "$sub.duckdns.org pointe maintenant vers votre maison (mis à jour toutes les 5 minutes)"
  DUCKDNS_DOMAIN=$sub DUCKDNS_TOKEN=$token ENDPOINT="$sub.duckdns.org" DDNS=duckdns
}

ask_hostname() {
  local h r
  while true; do
    ask h "Votre nom de domaine (vide = annuler)" ""
    h=${h,,}; h=${h#*://}; h=${h%%/*}
    [[ -z $h ]] && return 1
    is_hostname "$h" || { warn "Nom de domaine invalide."; continue; }
    r=$(getent ahostsv4 "$h" 2>/dev/null | awk 'NR == 1 { print $1 }')
    if [[ -z $r ]]; then
      warn "Ce nom ne pointe vers aucune adresse pour l'instant."
      ask_yn "L'utiliser quand même ?" n || continue
    elif [[ -n $PUBLIC_IP && $r != "$PUBLIC_IP" ]]; then
      warn "$h pointe vers $r, mais votre IP publique est $PUBLIC_IP."
      ask_yn "L'utiliser quand même ?" n || continue
    else
      ok "$h pointe bien vers votre IP publique"
    fi
    ENDPOINT=$h DDNS=none
    return 0
  done
}

# Choix de l'adresse publique (utilisé à l'installation et par « wg-pi endpoint »)
choose_endpoint() {
  info "Recherche de votre adresse IP publique…"
  PUBLIC_IP=$(get_public_ip) || PUBLIC_IP=""
  ISP=$(detect_isp "$PUBLIC_IP")
  if [[ -n $PUBLIC_IP ]]; then
    kv "IP publique" "$PUBLIC_IP"
    kv "Opérateur" "$(isp_label "$ISP")"
  else
    warn "Impossible de trouver votre IP publique (pas d'accès Internet ?)."
  fi
  echo
  info "Vérification : votre box peut-elle recevoir une connexion depuis Internet ?…"
  detect_reachability
  case $REACH in
    ok)
      ok "$REACH_WHY" ;;
    cgnat)
      warn "Votre ligne ne peut pas recevoir de connexion depuis Internet."
      txt "   $REACH_WHY" ""
      print_cgnat_guide
      if is_installed; then
        warn "Tant que c’est le cas, le VPN ne sera pas joignable depuis l’extérieur."
      elif interactive; then
        ask_yn "Continuer quand même l’installation ?" n ||
          die "Installation interrompue. Relancez-la quand vous aurez une IPv4 publique."
      else
        die "Ligne sans connexion entrante possible (CGNAT) : installation interrompue."
      fi ;;
    *)
      warn "$REACH_WHY"
      txt "   Le seul test fiable est une vraie connexion depuis la 4G/5G : il a lieu à la dernière étape." ;;
  esac
  echo

  if [[ -n $OPT_ENDPOINT ]]; then
    OPT_ENDPOINT=${OPT_ENDPOINT,,}
    is_ipv4 "$OPT_ENDPOINT" || is_hostname "$OPT_ENDPOINT" || die "Adresse --endpoint invalide : $OPT_ENDPOINT"
    ENDPOINT=$OPT_ENDPOINT DDNS=none
    ok "Adresse publique imposée : $ENDPOINT"
    [[ $ENDPOINT == *.duckdns.org ]] &&
      warn "Une adresse donnée directement n'est pas mise à jour automatiquement. Pour DuckDNS, utilisez le menu (sudo wg-pi endpoint, sans adresse)."
    return 0
  fi

  case $ISP in
    orange) txt "Chez Orange, l'IP publique change de temps en temps (redémarrage de la Livebox…)." \
                "→ Un nom gratuit DuckDNS évite que le VPN tombe en panne ce jour-là." ;;
    free)   txt "Chez Free, l'IP publique est fixe si vous avez l'IPv4 « full-stack » : vous pouvez" \
                "alors l'utiliser directement (le nom xxxx.freeboxos.fr fonctionne aussi)." \
                "→ En IPv4 partagée, elle reste fixe mais seule une petite plage de ports est" \
                "  redirigeable : demandez l'IP fixe V4 full-stack (gratuit) dans l'espace abonné." ;;
    *)      txt "Si votre IP publique change un jour (ça arrive chez certains opérateurs)," \
                "un nom gratuit DuckDNS garde le VPN joignable automatiquement." ;;
  esac
  echo

  local def=1 c
  [[ $ISP == orange ]] && def=2
  [[ -z $PUBLIC_IP ]] && def=3
  if ! interactive; then
    [[ -n $PUBLIC_IP ]] || die "IP publique introuvable : précisez-la avec --endpoint <adresse>."
    def=1
  fi
  while true; do
    choose c "Quelle adresse vos appareils doivent-ils utiliser pour joindre la maison ?" "$def" \
      "Mon IP publique (${PUBLIC_IP:-inconnue})" \
      "Un nom gratuit DuckDNS (xxx.duckdns.org) mis à jour automatiquement — je vous guide" \
      "J'ai déjà un nom de domaine / DynDNS (xxxx.freeboxos.fr, No-IP…)"
    case $c in
      1) if [[ -n $PUBLIC_IP ]]; then ENDPOINT=$PUBLIC_IP DDNS=none; return 0; fi
         warn "IP publique inconnue : choisissez une autre option." ;;
      2) ask_duckdns && return 0 ;;
      3) ask_hostname && return 0 ;;
    esac
  done
}

configure_dns() {
  local -a labels=() values=()
  local c def=1 v6cf="" v6q9=""
  if (( IPV6_NAT )); then v6cf=", 2606:4700:4700::1111"; v6q9=", 2620:fe::fe"; fi
  DNS_LOCAL=0
  if detect_local_dns; then
    labels+=("$LOCAL_DNS_NAME installé sur ce Pi (filtre aussi les pubs en déplacement)")
    values+=("local")
    (( LOCAL_DNS_KNOWN )) || def=2
  fi
  if [[ -n $LAN_GW ]]; then
    labels+=("Le DNS de votre box ($LAN_GW) — simple, comme à la maison"); values+=("$LAN_GW")
  fi
  labels+=("Cloudflare (1.1.1.1) — rapide")                   ; values+=("1.1.1.1, 1.0.0.1$v6cf")
  labels+=("Quad9 (9.9.9.9) — bloque les sites malveillants") ; values+=("9.9.9.9, 149.112.112.112$v6q9")
  labels+=("Autre (saisie manuelle)")                         ; values+=("custom")

  choose c "Quel serveur DNS vos appareils utiliseront-ils à travers le VPN ?" "$def" "${labels[@]}"
  CLIENT_DNS=${values[c - 1]}
  if [[ $CLIENT_DNS == local ]]; then
    DNS_LOCAL=1
  elif [[ $CLIENT_DNS == custom ]]; then
    local d ok_all x
    while true; do
      ask d "Adresse(s) IP du DNS, séparées par des virgules" "1.1.1.1"
      ok_all=1
      for x in ${d//,/ }; do is_ipv4 "$x" || [[ $x =~ ^[0-9a-fA-F:]+$ && $x == *:* ]] || ok_all=0; done
      (( ok_all )) && break
      warn "Adresse invalide."
    done
    CLIENT_DNS=$(sed 's/ *, */, /g' <<<"$d")
  fi
}

step_vpn() {
  title "Étape 4/$STEPS — Réglages du VPN"
  detect_ipv6
  WG_NET4=$(pick_subnet)
  WG_NET6=$(random_ula)
  if [[ -n $OPT_PORT ]]; then
    valid_port "$OPT_PORT" || die "Port --port invalide : $OPT_PORT"
    port_in_use "$OPT_PORT" && die "Le port UDP $OPT_PORT est déjà utilisé sur ce Pi."
    WG_PORT=$OPT_PORT
  else
    WG_PORT=51820
    while port_in_use "$WG_PORT"; do (( WG_PORT++ )); done
  fi

  configure_dns
  echo
  local c
  choose c "Quand le VPN est activé sur un appareil, que doit-il faire passer par la maison ?" 1 \
    "Tout le trafic (recommandé : sécurité sur les Wi-Fi publics, accès « depuis la France » à l'étranger)" \
    "Seulement l'accès au réseau de la maison (NAS, Home Assistant, imprimante…), le reste en direct"
  if (( c == 2 )); then DEFAULT_ROUTE="split"; else DEFAULT_ROUTE="full"; fi
  echo

  if ask_yn "Modifier les réglages avancés (port UDP $WG_PORT, réseau du VPN $WG_NET4.0/24) ?" n; then
    local p n
    while true; do
      ask p "Port UDP du VPN" "$WG_PORT"
      if ! valid_port "$p"; then warn "Port invalide (1 à 65535)."; continue; fi
      if port_in_use "$p"; then warn "Ce port est déjà utilisé sur le Pi."; continue; fi
      WG_PORT=$((10#$p)); break
    done
    while true; do
      ask n "Réseau du VPN (les 3 premiers nombres, ex. 10.8.0)" "$WG_NET4"
      [[ $n =~ ^([0-9]+\.[0-9]+\.[0-9]+)(\.[0-9]+)?(/24)?$ ]] && n=${BASH_REMATCH[1]}
      if ! is_ipv4 "$n.1" || ! is_private_ipv4 "$n.1"; then warn "Il faut un réseau privé (10.x.x, 172.16-31.x, 192.168.x)."; continue; fi
      if subnet_in_use "$n"; then warn "Ce réseau est déjà utilisé sur le Pi ou sa box."; continue; fi
      WG_NET4=$n; break
    done
  fi
  if (( DNS_LOCAL )); then
    if [[ $LOCAL_DNS_ADDR == wg ]]; then CLIENT_DNS="$WG_NET4.1"; else CLIENT_DNS=$LOCAL_DNS_ADDR; fi
  fi
  echo

  txt "Pour que le VPN soit joignable depuis Internet, la box doit laisser passer le port ${BOLD}$WG_PORT (UDP)${RESET}."
  if ask_yn "Essayer de l'ouvrir automatiquement (UPnP) ? Sinon je vous guiderai pas à pas." o; then UPNP=1; else UPNP=0; fi
  if ask_yn "Activer les mises à jour de sécurité automatiques du Pi (recommandé) ?" o; then UNATTENDED=1; else UNATTENDED=0; fi
}

step_recap() {
  title "Récapitulatif"
  kv "Adresse publique" "$(endpoint_str) (UDP)"
  [[ $DDNS == duckdns ]] && kv "Nom DuckDNS" "mis à jour automatiquement"
  kv "Adresse du Pi" "$LAN_IP ($LAN_IF)"
  kv "Réseau du VPN" "$WG_NET4.0/24$( (( IPV6_ON )) && echo " + ${WG_NET6}/64")"
  kv "IPv6 vers Internet" "$( (( IPV6_NAT )) && echo oui || echo "non (pas d'IPv6 publique sur le Pi)")"
  kv "DNS des appareils" "${CLIENT_DNS:-aucun}"
  kv "Trafic" "$([[ $DEFAULT_ROUTE == full ]] && echo "tout passe par la maison" || echo "réseau de la maison seulement")"
  kv "Ouverture du port" "$( (( UPNP )) && echo "automatique (UPnP), sinon guidée" || echo "guidée (manuelle)")"
  kv "Mises à jour auto" "$( (( UNATTENDED )) && echo oui || echo non)"
  case $IP_MODE in
    nm)      kv "IP du Pi" "fixée sur le Pi" ;;
    reserve) kv "IP du Pi" "à réserver dans la box" ;;
  esac
  echo
  ask_yn "Tout est bon, on lance l'installation ?" o ||
    die "Installation annulée : seuls les paquets ont été installés, rien n'est configuré."
}

step_apply() {
  title "Étape 5/$STEPS — Installation"
  if [[ $IP_MODE == nm ]]; then
    run "Fixation de l'adresse IP $LAN_IP sur le Pi" set_static_nm ||
      { warn "Échec : faites plutôt la réservation dans la box."; IP_MODE="reserve"; }
  fi
  (( UPNP )) && { ensure_packages miniupnpc || { warn "UPnP indisponible."; UPNP=0; }; }

  install -d -m 700 "$WG_DIR" "$STATE_DIR" "$CLIENTS_DIR"
  run "Génération des clés et de la configuration du serveur" write_server_conf || die "Échec de la configuration."
  [[ $DDNS == duckdns ]] && save_duckdns
  save_settings
  apply_system || die "L'installation a échoué. Journal complet : $LOG_FILE"
  ok "Serveur WireGuard installé et démarré (il redémarrera tout seul avec le Pi)"
}

step_box() {
  title "Étape 6/$STEPS — Ouvrir le port sur votre box"
  local res=0
  [[ $IP_MODE == reserve || $IP_MODE == later ]] && res=1
  if (( UPNP_OK )); then
    ok "Le port $WG_PORT/UDP a été ouvert automatiquement : rien à faire de ce côté-là !"
    if (( res )); then
      echo
      txt "Il reste à réserver l'adresse du Pi dans la box :" ""
      print_box_guide 0 1
    fi
  else
    print_box_guide 1 "$res"
  fi
  echo
  pause "Quand c'est fait, appuyez sur Entrée pour créer votre premier appareil…"
}

step_first_client() {
  title "Étape 7/$STEPS — Votre premier appareil"
  local name pub rc tmo
  while true; do
    ask name "Nom du premier appareil (ex. telephone, pc-portable)" "${OPT_CLIENT:-telephone}"
    valid_name "$name" && break
    warn "Nom invalide : 1 à 15 caractères parmi lettres, chiffres, - et _ (sans espace ni accent)."
    interactive || die "Nom d'appareil invalide : $name"
  done
  add_client "$name" "$DEFAULT_ROUTE" || return 1
  interactive || return 0

  txt "${BOLD}Testons tout de suite depuis votre téléphone :${RESET}" \
      "  1. Installez l'application ${BOLD}WireGuard${RESET} (App Store / Google Play)" \
      "  2. Appuyez sur ${BOLD}+${RESET} › ${BOLD}Scanner un code QR${RESET} et visez le QR code ci-dessus" \
      "  3. ${BOLD}Coupez le Wi-Fi${RESET} du téléphone (pour passer par la 4G/5G) puis activez le tunnel" ""
  pub=$(client_pubkey "$name")
  tmo=300
  if [[ $REACH == cgnat ]]; then
    tmo=30
    warn "Rappel : votre ligne ne peut pas recevoir de connexion depuis Internet (voir l’étape 3)."
    txt "   Ce test va donc très probablement échouer, et la box n’y est pour rien."
  fi
  wait_handshake "$pub" "$tmo"
  rc=$?
  case $rc in
    0) ok "🎉 Ça marche ! « $name » est connecté (depuis $(peer_endpoint "$pub"))." ;;
    1) warn "Aucune connexion reçue pour l'instant."; print_troubleshooting ;;
    *) info "Test passé. Vous pourrez vérifier plus tard avec : sudo wg-pi list" ;;
  esac
}

step_done() {
  title "C'est terminé 🎉"
  txt "Votre serveur VPN tourne et redémarrera tout seul avec le Pi." "" \
      "${BOLD}Commandes utiles${RESET} (à taper sur le Pi) :" \
      "  ${BOLD}sudo wg-pi${RESET}               menu (ajouter / supprimer des appareils…)" \
      "  ${BOLD}sudo wg-pi add pc${RESET}        ajouter un appareil et afficher son QR code" \
      "  ${BOLD}sudo wg-pi list${RESET}          voir les appareils et qui est connecté" \
      "  ${BOLD}sudo wg-pi check${RESET}         diagnostic si quelque chose ne marche pas" \
      "  ${BOLD}sudo wg-pi backup${RESET}        sauvegarde (les cartes SD finissent par s'user !)" \
      "  ${BOLD}sudo wg-pi web${RESET}           gérer le VPN depuis un navigateur (QR codes, appareils…)" \
      "  ${BOLD}sudo wg-pi update${RESET}        mettre à jour wg-pi" \
      "  ${BOLD}sudo wg-pi help${RESET}          toutes les commandes" ""
  [[ -f $REBOOT_FILE ]] && warn "Le système demande un redémarrage (mises à jour en attente) : sudo reboot"
  return 0
}

cmd_install() {
  while (( $# )); do
    case $1 in
      --endpoint) OPT_ENDPOINT=${2:-}; shift ;;
      --port)     OPT_PORT=${2:-}; shift ;;
      --client)   OPT_CLIENT=${2:-}; shift ;;
      *) die "Option inconnue : $1 (voir : wg-pi help)" ;;
    esac
    shift
  done
  is_installed && die "wg-pi est déjà installé. Menu : sudo wg-pi — pour repartir de zéro : sudo wg-pi uninstall"
  take_lock
  step_intro
  step_system
  step_network
  title "Étape 3/$STEPS — Comment vos appareils trouveront votre maison"
  choose_endpoint
  step_vpn
  step_recap
  step_apply
  step_box
  step_first_client
  step_done
}

# ----------------------------------------------------------------------------
# Commandes de gestion
# ----------------------------------------------------------------------------
cmd_add() {
  load_settings
  take_lock
  local name="" route=$DEFAULT_ROUTE c a
  for a in "$@"; do
    case $a in
      --split) route="split" ;;
      --full)  route="full" ;;
      -*) die "Option inconnue : $a" ;;
      *) name=$a ;;
    esac
  done
  if [[ -z $name ]]; then
    while true; do
      ask name "Nom du nouvel appareil (ex. pc-portable, tablette)" ""
      valid_name "$name" && ! client_exists "$name" && break
      if client_exists "$name"; then warn "Ce nom est déjà pris."; else warn "Nom invalide : 1 à 15 caractères parmi lettres, chiffres, - et _."; fi
      interactive || exit 1
    done
    choose c "Que doit faire passer cet appareil par la maison ?" "$([[ $route == split ]] && echo 2 || echo 1)" \
      "Tout son trafic" "Seulement l'accès au réseau de la maison"
    if (( c == 2 )); then route="split"; else route="full"; fi
  fi
  add_client "$name" "$route"
}

cmd_remove() {
  load_settings
  take_lock
  local name=${1:-}
  [[ -n $name ]] || pick_client name "Quel appareil supprimer ?" || return 1
  client_exists "$name" || die "Aucun appareil nommé « $name »."
  if (( ! AUTO )); then
    ask_yn "Supprimer « $name » ? Il ne pourra plus se connecter." n || { info "Rien n'a été supprimé."; return 0; }
  fi
  remove_client "$name"
  # Les appartenances de groupe partent AVEC l'appareil. access_save purge bien les
  # références mortes, mais seulement à la prochaine écriture d'accès : d'ici là la ligne
  # MEMBER survit, et « wg-pi add » sous le même nom — un nom que l'utilisateur choisit,
  # donc qu'il réemploie — rendait au nouvel appareil TOUS les accès de l'ancien, sans
  # un mot. Même traitement que dans cmd_rename, qui réécrit ces lignes.
  # Une simple REECRITURE suffit : access_save purge les references mortes, et l appareil
  # vient de disparaitre de wg0.conf. Ce qui manquait, c etait l ecriture elle-meme —
  # cmd_remove n appliquait que le pare-feu, donc la ligne MEMBER survivait jusqu a la
  # prochaine ecriture d acces, parfois des jours.
  if [[ -f $ACCESS_FILE ]]; then
    access_cat | access_save ||
      warn "Appartenances de groupe non purgées : vérifiez « sudo wg-pi group list »."
  fi
  # Plus important encore que pour un ajout : les adresses du tunnel sont réattribuées.
  # Sans réapplication, le saut de l'appareil supprimé reste dans le noyau, et le PROCHAIN
  # appareil qui reçoit la même adresse hérite de ses accès.
  # --deja-valide : la liste des appareils change, mais pas ce que les appareils déjà en
  # place peuvent joindre. Rien à revalider, donc rien à redemander.
  access_apply_apres_ecriture --deja-valide
}

# cmd_set_state on|off [nom] : rétablit ou coupe l'accès d'un appareil (sans le supprimer)
cmd_set_state() {
  load_settings
  take_lock
  local want=$1 name=${2:-}
  [[ -n $name ]] || pick_client name "Quel appareil ?" || return 1
  client_exists "$name" || die "Aucun appareil nommé « $name »."
  if [[ $(client_state "$name") == "$want" ]]; then
    ok "« $name » est déjà $([[ $want == on ]] && echo activé || echo désactivé)."
    return 0
  fi
  set_client_state "$name" "$want" || die "Impossible de modifier « $name »."
  if [[ $want == off ]]; then
    ok "Accès de « $name » coupé : il ne peut plus se connecter (pour le rétablir : sudo wg-pi enable $name)."
  else
    ok "Accès de « $name » rétabli."
  fi
  # « Coupé » doit l'être dans le noyau aussi, et « rétabli » doit retrouver ses accès :
  # le moteur ne pose de saut que pour les appareils actifs.
  # --deja-valide : la liste des appareils change, mais pas ce que les appareils déjà en
  # place peuvent joindre. Rien à revalider, donc rien à redemander.
  access_apply_apres_ecriture --deja-valide
}

# Menu : bascule l'état d'un appareil
cmd_toggle() {
  load_settings
  local name
  pick_client name "Quel appareil ?" || return 1
  if [[ $(client_state "$name") == off ]]; then cmd_set_state on "$name"; else cmd_set_state off "$name"; fi
}

cmd_rename() {
  load_settings
  take_lock
  local old=${1:-} new=${2:-} tmp dir
  [[ -n $old ]] || pick_client old "Quel appareil renommer ?" || return 1
  client_exists "$old" || die "Aucun appareil nommé « $old »."
  [[ -n $new ]] || ask new "Nouveau nom pour « $old »" ""
  if ! valid_name "$new"; then
    die "Nom invalide : 1 à 15 caractères parmi lettres, chiffres, - et _ (sans espace ni accent)."
  fi
  [[ $new == "$old" ]] && { info "Le nom ne change pas."; return 0; }
  client_exists "$new" && die "Un appareil nommé « $new » existe déjà."
  tmp=$(mktemp) || die "Impossible de créer un fichier temporaire."
  awk -v o="$MARK $old" -v n="$MARK $new" '$0 == o { print n; next } { print }' "$WG_CONF" >"$tmp" &&
    atomic_write "$WG_CONF" <"$tmp"
  rm -f "$tmp"
  mv -f "$CLIENTS_DIR/$old.conf" "$CLIENTS_DIR/$new.conf"
  for dir in /home/*/wireguard-clients; do
    [[ -f $dir/$old.conf ]] && mv -f "$dir/$old.conf" "$dir/$new.conf"
    [[ -f $dir/$old.png ]] && mv -f "$dir/$old.png" "$dir/$new.png"
  done
  # Les appartenances de groupe citent l'appareil par son NOM. Sans ce renommage, elles
  # désignent un appareil qui n'existe plus : le moteur ne pose plus le saut vers la chaîne
  # du groupe — l'appareil perd donc tous ses accès — et la première écriture suivante
  # d'access.conf les purge pour de bon, sans rien dire. Après le déplacement des fichiers,
  # pour que la purge d'access_save reconnaisse le nouveau nom.
  if [[ -f $ACCESS_FILE ]]; then
    access_cat |
      awk -F'|' -v OFS='|' -v o="$old" -v nn="$new" \
        '{ if (NF && $1 == "MEMBER" && $2 == o) $2 = nn; print }' |
      access_save ||
        warn "Appartenances de groupe non renommées : vérifiez « sudo wg-pi group list »."
  fi
  ok "« $old » s'appelle maintenant « $new » (rien à changer sur l'appareil)."
  # --deja-valide : les appartenances sont les mêmes, sous un autre nom. La politique
  # approuvée par un humain est inchangée.
  access_apply_apres_ecriture --deja-valide
}

cmd_qr() {
  load_settings
  local name=${1:-}
  [[ -n $name ]] || pick_client name "Quel appareil ?" || return 1
  [[ -f $CLIENTS_DIR/$name.conf ]] || die "Aucun appareil nommé « $name »."
  export_client "$name"
  show_client "$name"
}

cmd_list() {
  load_settings
  local -A hs=() rx=() tx=() ep=()
  local pub _psk endpoint _allowed latest r t _ka name ip state shown count=0 online=0 now
  # La colonne des groupes n'apparaît que si l'utilisateur en a créé : une installation qui
  # n'utilise pas la fonctionnalité voit exactement le tableau d'avant.
  local groupes="" ghdr="" has_groups=0
  [[ -n $(access_rows GROUP) ]] && has_groups=1
  if wg show "$WG_IF" >/dev/null 2>&1; then
    while IFS=$'\t' read -r pub _psk endpoint _allowed latest r t _ka; do
      hs["$pub"]=$latest rx["$pub"]=$r tx["$pub"]=$t ep["$pub"]=$endpoint
    done < <(wg show "$WG_IF" dump | tail -n +2)
  fi
  now=$(date +%s)
  echo
  if wg_running; then
    printf '  %s\n' "Serveur : ${GREEN}● actif${RESET} — $(endpoint_str) — réseau $WG_NET4.0/24"
  else
    printf '  %s\n' "Serveur : ${RED}● arrêté${RESET} (sudo systemctl restart wg-quick@$WG_IF)"
  fi
  echo
  (( has_groups )) && ghdr="$(pad GROUPES 20) "
  printf '  %s %s%s %s %s  %s\n' "$(pad APPAREIL 16)" "$ghdr" "$(pad "IP VPN" 13)" \
    "$(pad REÇU 9)" "$(pad ENVOYÉ 9)" "DERNIÈRE CONNEXION"
  while read -r name ip pub state; do
    (( count++ ))
    latest=${hs["$pub"]:-0}
    if [[ $state == off ]]; then
      shown="${YELLOW}⏸ désactivé${RESET} ${DIM}(sudo wg-pi enable $name)${RESET}"
    elif (( latest == 0 )); then
      shown="${DIM}jamais${RESET}"
    elif (( now - latest < 180 )); then
      shown="${GREEN}● connecté${RESET} (${ep["$pub"]:-?})"
      (( online++ ))
    else
      shown=$(ago "$latest")
    fi
    groupes=""
    if (( has_groups )); then
      # Le groupe « tous » est implicite : l'afficher sur chaque ligne n'apprendrait rien.
      groupes=$(access_device_groups "$name" | grep -v "^$ACCESS_ALL\$" | paste -sd, -)
      groupes="$(pad "${groupes:-—}" 20) "
    fi
    printf '  %s %s%s %s %s  %s\n' "$(pad "$name" 16)" "$groupes" "$(pad "$ip" 13)" \
      "$(pad "$(human "${rx["$pub"]:-0}")" 9)" "$(pad "$(human "${tx["$pub"]:-0}")" 9)" "$shown"
  done < <(peers_table)
  echo
  if (( count )); then
    info "$count appareil(s), dont $online connecté(s) en ce moment."
  else
    info "Aucun appareil pour l'instant. Ajoutez-en un avec : sudo wg-pi add"
  fi
}

cmd_check() {
  load_settings
  title "Diagnostic wg-pi"
  local problems=0 cur r ts online=0 total=0 now
  if wg_running; then ok "Service WireGuard actif"
  else fail "Service WireGuard arrêté → sudo systemctl restart wg-quick@$WG_IF  (détails : journalctl -u wg-quick@$WG_IF)"; (( problems++ ))
  fi
  if port_in_use "$WG_PORT"; then ok "WireGuard écoute sur le port $WG_PORT/UDP"
  else fail "Personne n'écoute sur le port $WG_PORT/UDP"; (( problems++ ))
  fi
  if [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null) == 1 ]]; then ok "Routage IPv4 activé"
  else fail "Routage IPv4 désactivé → sudo sysctl -p $SYSCTL_FILE"; (( problems++ ))
  fi
  if iptables -w -t nat -C POSTROUTING -s "$WG_NET4.0/24" ! -o "$WG_IF" -j MASQUERADE 2>/dev/null; then ok "Partage de connexion (NAT) en place"
  else fail "Règle NAT absente → sudo systemctl restart wg-quick@$WG_IF"; (( problems++ ))
  fi

  cur=$(current_lan_ip)
  if [[ $cur == "$LAN_IP" ]]; then ok "Adresse du Pi inchangée ($LAN_IP)"
  else
    fail "L'adresse du Pi a changé : $LAN_IP → ${cur:-aucune}. La redirection de la box pointe vers l'ancienne adresse !"
    txt "   Corrigez la redirection (sudo wg-pi box) et réservez l'adresse dans la box."
    (( problems++ ))
  fi

  PUBLIC_IP=$(get_public_ip) || PUBLIC_IP=""
  if [[ -z $PUBLIC_IP ]]; then
    warn "Impossible de connaître l'IP publique (pas d'accès Internet ?)"; (( problems++ ))
  else
    if is_ipv4 "$ENDPOINT"; then r=$ENDPOINT; else r=$(getent ahostsv4 "$ENDPOINT" 2>/dev/null | awk 'NR == 1 { print $1 }'); fi
    if [[ $r == "$PUBLIC_IP" ]]; then ok "L'adresse des appareils ($ENDPOINT) correspond à l'IP publique ($PUBLIC_IP)"
    else
      fail "Les appareils contactent $ENDPOINT (${r:-introuvable}) mais l'IP publique est maintenant $PUBLIC_IP !"
      if [[ $DDNS == duckdns ]]; then txt "   La mise à jour DuckDNS va corriger ça (sinon : sudo systemctl start wg-pi-duckdns)."
      else txt "   Changez l'adresse avec : sudo wg-pi endpoint (DuckDNS recommandé pour ne plus y penser)."
      fi
      (( problems++ ))
    fi
  fi

  detect_reachability
  case $REACH in
    ok)    ok "$REACH_WHY" ;;
    cgnat) fail "$REACH_WHY"
           echo
           print_cgnat_guide
           (( problems++ )) ;;
    *)     warn "$REACH_WHY" ;;
  esac

  local fwgen
  fwgen=$(fw_installed_gen)
  if (( fwgen == FW_GEN )); then
    ok "Règles du pare-feu à jour (génération $FW_GEN)"
  else
    fail "Pare-feu resté en génération $fwgen au lieu de $FW_GEN → sudo wg-pi fw-sync"
    txt "   Une mise à jour venue d'une version antérieure ne pouvait pas le régénérer"         "   toute seule. La commande ci-dessus le fait, sans toucher à vos appareils."
    (( problems++ ))
  fi

  # Le filtrage : son état est lu dans le NOYAU, jamais dans le fichier de réglages. Sans
  # cette section, un utilisateur dont les règles viennent d'être effacées par un
  # « ufw reload » n'apprenait rien en lançant le diagnostic principal.
  if [[ $(access_mode) == filtre ]]; then
    case $(access_kernel_state_safe) in
      actif)
        ok "Filtrage des accès actif"
        access_confirmed || { warn "Filtrage non confirmé : il sera annulé automatiquement → sudo wg-pi access confirm"; (( problems++ )); }
        ;;
      inconnu)
        warn "Filtrage demandé, mais l'état du pare-feu n'a pas pu être lu"
        ;;
      *)
        fail "Filtrage demandé mais NON appliqué : tous vos appareils peuvent se joindre → sudo wg-pi access on"
        (( problems++ ))
        ;;
    esac
    access_dns_warn || (( problems++ ))
    access_route_warn || (( problems++ ))
    access_hostbits_warn || (( problems++ ))
    access_inet_stale_warn || (( problems++ ))
  else
    info "Aucun cloisonnement entre appareils (sudo wg-pi access show pour en savoir plus)"
  fi

  if [[ $DDNS == duckdns ]]; then
    if systemctl is-active --quiet wg-pi-duckdns.timer; then ok "Mise à jour DuckDNS automatique active"
    else fail "Mise à jour DuckDNS inactive → sudo systemctl enable --now wg-pi-duckdns.timer"; (( problems++ ))
    fi
  fi
  # Le minuteur de vérification, et surtout l état RÉEL des mises à jour de sécurité : le
  # réglage enregistré dit ce qui a été demandé, pas ce qui tourne. Un Pi exposé à Internet
  # qui n applique plus ses correctifs est le risque le plus discret de toute l installation.
  if systemctl is-active --quiet wg-pi-update-check.timer; then ok "Recherche des mises à jour active (une fois par jour)"
  else warn "Recherche des mises à jour inactive → sudo wg-pi fw-sync"
  fi
  local attente
  case $(unattended_state) in
    actif)      ok "Mises à jour de sécurité automatiques actives" ;;
    incoherent) fail "Mises à jour de sécurité demandées mais inopérantes : le minuteur du système ne tourne pas → sudo wg-pi maj-auto on"; (( problems++ )) ;;
    *)          warn "Mises à jour de sécurité automatiques arrêtées → sudo wg-pi maj-auto on" ;;
  esac
  attente=$(pending_upgrades)
  if (( attente > 0 )); then warn "$attente paquet(s) du système en attente → sudo apt full-upgrade"; fi
  if [[ -f $REBOOT_FILE ]]; then warn "Un redémarrage est demandé par des mises à jour déjà installées → sudo reboot"; fi
  if (( UPNP )); then
    # Le minuteur était activé à l'installation puis plus jamais vérifié. Or une box qui
    # redémarre efface ses redirections UPnP, et c'est lui qui les repose : sans lui, le
    # VPN cesse d'être joignable de l'extérieur au premier redémarrage de la box, sans
    # qu'aucun diagnostic ne le signale.
    if systemctl is-active --quiet wg-pi-upnp.timer; then
      ok "Maintien de l'ouverture du port actif (toutes les 30 min)"
    else
      fail "Maintien UPnP inactif : la redirection disparaîtra au prochain redémarrage de la box"
      txt "   ${BOLD}sudo systemctl enable --now wg-pi-upnp.timer${RESET}"
      (( problems++ ))
    fi
    local cible=""
    command -v upnpc >/dev/null 2>&1 && cible=$(upnp_mapping_target)
    if [[ $cible == "$LAN_IP" && -n $cible ]]; then
      ok "Port $WG_PORT/UDP ouvert sur la box (vérifié via UPnP)"
    elif [[ -n $cible ]]; then
      fail "La box redirige bien $WG_PORT/UDP, mais vers $cible — le Pi est en $LAN_IP"
      txt "   L'adresse du Pi a changé. Pour la corriger :" \
          "   ${BOLD}sudo wg-pi upnp-refresh${RESET}" \
          "   Puis réservez son adresse dans la box (bail DHCP statique) : ${BOLD}sudo wg-pi box${RESET}"
      (( problems++ ))
    else
      upnp_conseil
    fi
  fi

  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "^Status: active"; then
    if LC_ALL=C ufw status | grep -qE "^$WG_PORT/udp +ALLOW"; then ok "Pare-feu UFW : port $WG_PORT/udp autorisé"
    else fail "Pare-feu UFW actif sans règle pour le VPN → sudo ufw allow $WG_PORT/udp"; (( problems++ ))
    fi
  fi

  if [[ -f $UNIT_DIR/$WEB_UNIT ]]; then
    local wport
    wport=$(web_conf_get port)
    if systemctl is-active --quiet "$WEB_UNIT" && tcp_port_in_use "$wport"; then
      ok "Interface web active : $(web_url "$LAN_IP" "$wport")"
    else
      fail "Interface web arrêtée → sudo wg-pi web  (journal : journalctl -u $WEB_UNIT)"; (( problems++ ))
    fi
  fi
  wake_diag || (( problems++ ))

  now=$(date +%s)
  local name state off_names=""
  while read -r name _ pub state; do
    (( total++ ))
    if [[ $state == off ]]; then off_names+=" $name"; continue; fi
    ts=$(latest_handshake "$pub")
    [[ -n $ts ]] && (( ts > 0 && now - ts < 180 )) && (( online++ ))
  done < <(peers_table)
  info "$total appareil(s) configuré(s), $online connecté(s) en ce moment"
  [[ -n $off_names ]] && warn "Accès coupé pour :$off_names (ils ne peuvent pas se connecter) → sudo wg-pi enable <nom>"
  [[ -f $REBOOT_FILE ]] && warn "Un redémarrage est demandé par les mises à jour : sudo reboot"

  echo
  if (( problems == 0 )); then
    ok "${BOLD}Tout est en ordre côté Pi.${RESET}"
    [[ -n $off_names ]] && txt "   Un appareil désactivé ne peut pas se connecter : vérifiez d'abord la liste ci-dessus."
    txt "   Si un appareil n'arrive pas à se connecter, c'est presque toujours la redirection du port" \
        "   $WG_PORT/UDP sur la box (sudo wg-pi box). Testez en 4G, pas sur le Wi-Fi de la maison."
  else
    warn "$problems problème(s) détecté(s), voir ci-dessus."
  fi
  echo
}

cmd_box() {
  load_settings
  local old_ip=$LAN_IP
  detect_network
  title "Configurer la box"
  if [[ $LAN_IP != "$old_ip" ]]; then
    warn "L'adresse du Pi a changé : $old_ip → $LAN_IP. La redirection de la box doit maintenant pointer vers $LAN_IP."
    if ask_yn "Enregistrer la nouvelle adresse du Pi ?" o; then
      take_lock
      save_settings
      if (( IPV6_NAT )); then write_sysctl; sysctl -q -p "$SYSCTL_FILE" >>"$LOG_FILE" 2>&1; fi
      # Le pare-feu généré porte LAN_IF, LAN_GW et LAN_IP recopiés à sa génération, et rien
      # ne les rafraîchissait : fw_sync sort aussitôt quand la génération correspond déjà.
      # Un Pi passé du Wi-Fi à l Ethernet gardait donc l ancienne interface — le réveil à
      # distance figeait les MAC sur une carte disparue, en silence — et les deux gardes-fous
      # qui refusent de figer la passerelle et le Pi lui-même comparaient aux ANCIENNES
      # adresses, laissant passer la nouvelle passerelle. Figer une MAC fausse sur la
      # passerelle coupe le réseau du Pi sans retour possible à distance.
      fw_sync --force || warn "Pare-feu non régénéré : lancez « sudo wg-pi fw-sync »."
      ok "Nouvelle adresse enregistrée"
    fi
    echo
  fi
  print_box_guide 1 1
  echo
}

# wg-pi upnp [etat|on|off]
#
# Sans cette commande, UPNP n'etait fixe qu'a l'installation : une box qui ne sait pas
# faire d'IGD laissait un avertissement permanent que rien ne pouvait eteindre, et la
# seule issue etait d'editer settings.conf a la main.
cmd_upnp() {
  load_settings
  local action=${1-} etat
  case $action in
    ""|etat|status)
      title "Ouverture du port sur la box"
      kv "Mode" "$( (( UPNP )) && echo "automatique (UPnP)" || echo "manuelle")"
      etat=$(upnp_etat)
      case $etat in
        ok)              kv "Passerelle UPnP" "trouvée" ;;
        sans-passerelle) kv "Passerelle UPnP" "aucune (des appareils UPnP répondent, mais pas de passerelle)" ;;
        *)               kv "Passerelle UPnP" "aucune réponse" ;;
      esac
      if command -v upnpc >/dev/null 2>&1; then
        kv "Redirection du port $WG_PORT" "$(upnp_mapping_target || true)"
      fi
      (( UPNP )) && kv "Maintien automatique" "$(systemctl is-active wg-pi-upnp.timer 2>/dev/null || echo inactif)"
      echo
      txt "   ${BOLD}sudo wg-pi upnp off${RESET}  ouvrir le port à la main, sans plus être averti" \
          "   ${BOLD}sudo wg-pi upnp on${RESET}   réessayer l'ouverture automatique" ""
      ;;
    off|manuel|manuelle)
      take_lock
      (( UPNP )) || { info "L'ouverture est déjà manuelle : rien à changer."; return 0; }
      # La redirection déjà posée est LAISSÉE EN PLACE. « off » veut dire « ne la renouvelle
      # plus tout seul », pas « coupe le VPN maintenant » — et le README promet exactement
      # cela : « le port reste ouvert, seule l'ouverture automatique est désactivée ».
      # L'ancienne branche faisait « upnpc -d », qui SUPPRIME la redirection : la commande
      # censée rendre la main coupait l'accès depuis l'extérieur, sans le dire.
      # La désinstallation, elle, la retire bien : là c'est ce qu'on veut.
      systemctl disable --now wg-pi-upnp.timer >>"$LOG_FILE" 2>&1
      UPNP=0
      save_settings
      ok "Ouverture automatique désactivée. La redirection déjà en place n'est pas touchée."
      txt "   Le port $WG_PORT/UDP se gère maintenant à la main sur la box :" \
          "   ${BOLD}sudo wg-pi box${RESET}" \
          "   ${DIM}Beaucoup de box oublient une redirection UPnP au redémarrage : vérifiez-la" \
          "   après une coupure de courant.${RESET}" ""
      ;;
    on|auto|automatique)
      take_lock
      ensure_packages miniupnpc || die "miniupnpc est nécessaire pour l'ouverture automatique."
      # On n'enregistre le mode qu'APRES une ouverture reussie : annoncer « automatique »
      # sur une box qui refuse laisserait croire le port ouvert alors qu'il ne l'est pas.
      if ! upnp_map; then
        upnp_conseil
        die "La box n'a pas accepté l'ouverture automatique : rien n'a été changé."
      fi
      UPNP=1
      save_settings
      setup_timers
      ok "Port $WG_PORT/UDP ouvert sur la box, et maintenu automatiquement."
      ;;
    *) die "Action inconnue : upnp $action (etat, on, off)" ;;
  esac
  return 0
}

cmd_endpoint() {
  load_settings
  take_lock
  local f
  OPT_ENDPOINT=${1:-}
  if [[ $DDNS == duckdns && -n $OPT_ENDPOINT && ${OPT_ENDPOINT,,} == "$ENDPOINT" ]]; then
    ok "$ENDPOINT est déjà l'adresse utilisée, avec mise à jour DuckDNS automatique : rien à changer."
    return 0
  fi
  title "Changer l'adresse publique (actuellement : $ENDPOINT)"
  choose_endpoint
  for f in "$CLIENTS_DIR"/*.conf; do
    [[ -f $f ]] && sed -i "s|^Endpoint = .*|Endpoint = $(endpoint_str)|" "$f"
  done
  [[ $DDNS == duckdns ]] && save_duckdns
  save_settings
  install_self
  setup_timers
  for f in "$CLIENTS_DIR"/*.conf; do [[ -f $f ]] && export_client "$(basename "$f" .conf)"; done
  ok "Nouvelle adresse : $(endpoint_str)"
  warn "Les appareils déjà configurés doivent réimporter leur configuration : sudo wg-pi qr <nom>"
}

backup_dir() {
  local user=${SUDO_USER:-} home
  if [[ -n $user && $user != root ]]; then
    home=$(getent passwd "$user" | cut -d: -f6)
    [[ -d $home ]] && { echo "$home"; return; }
  fi
  echo /root
}

cmd_backup() {
  load_settings
  local f
  f="$(backup_dir)/wg-pi-sauvegarde-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -czf "$f" -C / "${WG_CONF#/}" "${STATE_DIR#/}" || die "La sauvegarde a échoué."
  chmod 600 "$f"
  [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]] && chown "$SUDO_USER:" "$f"
  ok "Sauvegarde créée : ${BOLD}$f${RESET}"
  warn "Elle contient les clés du VPN : gardez-la en lieu sûr (pas par e-mail)."
  # Copiée hors du Pi, elle survit à une carte SD morte
  [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]] && print_fetch_hint "$(basename "$f")"
  txt "  Restauration (ex. sur une nouvelle carte SD), depuis le dossier de la sauvegarde :" \
      "    curl -fsSL $WGPI_URL | sudo bash -s -- restore $(basename "$f")"
}

cmd_restore() {
  local file=${1:-} old_ip
  [[ -n $file ]] || die "Usage : sudo wg-pi restore <fichier.tar.gz>  (sur un Pi neuf : curl -fsSL $WGPI_URL | sudo bash -s -- restore <fichier.tar.gz>)"
  [[ -f $file ]] || die "Fichier introuvable : $file"
  tar -tzf "$file" 2>/dev/null | grep -qx "${SETTINGS_FILE#/}" || die "Ce fichier n'est pas une sauvegarde wg-pi."
  take_lock
  if is_installed || [[ -f $WG_CONF ]]; then
    ask_yn "Une configuration existe déjà ici. L'écraser avec la sauvegarde ?" n || die "Restauration annulée."
  fi
  title "Restauration de la sauvegarde"
  ensure_packages wireguard-tools qrencode iptables curl ca-certificates || die "L'installation des paquets a échoué."
  check_wg_module || exit 1
  systemctl stop "wg-quick@$WG_IF" >/dev/null 2>&1
  install -d -m 700 "$WG_DIR"
  run "Extraction de la sauvegarde" tar -xzf "$file" -C / "${WG_CONF#/}" "${STATE_DIR#/}" || die "Extraction impossible."
  load_settings
  old_ip=$LAN_IP
  detect_network
  [[ $old_ip != "$LAN_IP" ]] && warn "L'adresse du Pi a changé ($old_ip → $LAN_IP) : mettez à jour la redirection de port sur la box (sudo wg-pi box)."
  (( UPNP )) && { ensure_packages miniupnpc || UPNP=0; }
  save_settings
  apply_system || die "La restauration a échoué. Journal : $LOG_FILE"
  ok "Restauration terminée : vos appareils peuvent se reconnecter sans rien changer."
  # L'interface web était activée dans la sauvegarde : on la remet en route (pas si elle avait été coupée)
  if [[ $(web_conf_get enabled) == 1 && -n $(web_conf_get password) && -s $WEB_DIR/cert.pem ]] &&
     ensure_packages python3 openssl; then
    local wport wporte
    wport=$(web_conf_get port)
    wporte=$(web_conf_get porte_reveil)
    web_write_unit
    web_ufw allow "$wport"
    [[ -n $(web_conf_get wake_key) && -n $wporte ]] && web_ufw_porte allow "$wporte"
    if web_start "$wport"; then ok "Interface web réactivée : $(web_url "$LAN_IP" "$wport")"
    else warn "Interface web non redémarrée : sudo wg-pi web"
    fi
  fi
}

cmd_uninstall() {
  load_settings
  take_lock
  warn "Cela supprime le serveur VPN et la configuration de tous les appareils."
  if (( ! AUTO )); then
    ask_yn "Désinstaller wg-pi ?" n || { info "Rien n'a été modifié."; return 0; }
  fi
  ask_yn "Faire une sauvegarde avant ?" o && cmd_backup
  systemctl disable --now "wg-quick@$WG_IF" >>"$LOG_FILE" 2>&1
  local t wport wporte
  for t in wg-pi-duckdns wg-pi-upnp wg-pi-update-check; do
    systemctl disable --now "$t.timer" >/dev/null 2>&1
    rm -f "$UNIT_DIR/$t.service" "$UNIT_DIR/$t.timer"
  done
  if [[ -f $UNIT_DIR/$WEB_UNIT ]]; then
    wport=$(web_conf_get port)
    systemctl disable --now "$WEB_UNIT" >/dev/null 2>&1
    rm -f "$UNIT_DIR/$WEB_UNIT"
    [[ -n $wport ]] && web_ufw delete "$wport"
  fi
  # Hors du bloc ci-dessus : une clé créée après « web off » rouvre la porte sans service
  # installé, et son autorisation UFW ne doit pas survivre à la désinstallation.
  wporte=$(web_conf_get porte_reveil)
  [[ -n $wporte ]] && web_ufw_porte delete "$wporte"
  systemctl daemon-reload
  (( UPNP )) && command -v upnpc >/dev/null 2>&1 && upnpc -m "$LAN_IF" -d "$WG_PORT" UDP >/dev/null 2>&1
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "^Status: active"; then
    ufw delete allow "$WG_PORT/udp" >/dev/null 2>&1
  fi
  # Copies des configurations dans ~/wireguard-clients (elles contiennent les clés des appareils)
  local dir name
  dir=$(user_export_dir)
  if [[ -n $dir && -d $dir ]]; then
    while read -r name; do rm -f "$dir/$name.conf" "$dir/$name.png"; done < <(client_names)
    rmdir "$dir" 2>/dev/null
  fi
  rm -f "$WG_CONF" "$SYSCTL_FILE" "$UNATTENDED_FILE"
  rm -rf "$STATE_DIR"
  rm -f "$BIN_PATH"
  ok "wg-pi est désinstallé."
  txt "   • Les paquets restent installés (pour les retirer : sudo apt remove wireguard-tools qrencode miniupnpc)." \
      "   • Pensez à supprimer la redirection du port $WG_PORT/UDP sur la box." \
      "   • Le routage restera actif jusqu'au prochain redémarrage du Pi."
  (( UNATTENDED )) && txt "   • Les mises à jour de sécurité automatiques restent actives (c'est recommandé)."
  [[ $IP_MODE == nm ]] && txt "   • L'adresse IP fixe du Pi ($LAN_IP) reste configurée dans NetworkManager."
  return 0
}

cmd_update() {
  load_settings
  take_lock
  repair_run_mode
  local tmp new old
  old=$(script_version "$BIN_PATH" 2>/dev/null)
  old=${old:-$WGPI_VERSION}
  info "Recherche d'une nouvelle version sur $WGPI_REPO…"
  command -v curl >/dev/null 2>&1 || ensure_packages curl ca-certificates || die "curl est nécessaire."
  download_script tmp || die "Téléchargement impossible, ou fichier reçu invalide (rien n'a été changé). Détails : $LOG_FILE"
  new=$(script_version "$tmp")
  if [[ -f $BIN_PATH ]] && cmp -s "$tmp" "$BIN_PATH"; then
    rm -f "$tmp"
    ok "wg-pi est déjà à jour (v$old)."
    return 0
  fi
  # Jamais de retour en arrière (ex. API en panne juste après un envoi → lien « main » encore en cache)
  if [[ -n $new ]] && version_lt "$new" "$old"; then
    rm -f "$tmp"
    ok "Pas de version plus récente sur le dépôt (installée : v$old, dépôt : v$new)."
    return 0
  fi
  put_bin "$tmp" || { rm -f "$tmp"; die "Impossible de remplacer $BIN_PATH."; }
  rm -f "$tmp"
  ok "wg-pi mis à jour : v$old → v${new:-?} (vos réglages et appareils ne changent pas)"
  # Le relevé est périmé, et pas seulement sa moitié locale : son verdict distant dit
  # encore qu une version plus récente existe. Le laisser faisait afficher au panneau
  # « 1.9.0 → 1.9.0 disponible » avec son bouton de mise à jour, jusqu à six heures après.
  # Même raison qu après « maj-auto ».
  rm -f "$SYS_FILE"
  # La migration doit tourner dans la NOUVELLE version : on passe par le binaire
  # fraîchement installé, et non depuis ce processus qui exécute encore l'ancien script.
  # WGPI_LOCKED évite que l'enfant retente un flock que ce processus détient déjà :
  # take_lock fait « exec 9> », l'enfant hériterait du descripteur mais créerait une
  # nouvelle description, et le verrou échouerait au lieu d'être reconnu.
  WGPI_LOCKED=1 "$BIN_PATH" fw-sync ||
    warn "Les règles du pare-feu n'ont pas pu être mises à jour : lancez « sudo wg-pi check »."
  # Le pare-feu généré n'est qu'une MOITIÉ de ce qui tourne dans le noyau. L'autre — les
  # chaînes du moteur d'accès — est calculée par access_rules_plan, dans ce script même.
  # Une version qui corrige le moteur ne changeait donc rien au noyau : fw_sync sort par
  # « return 0 » dès que la génération du pare-feu n'a pas bougé, ce qui est le cas normal,
  # et personne d'autre ne réappliquait. La correction attendait le prochain redémarrage ou
  # la prochaine écriture de règle — des jours — pendant que « wg-pi check » affirmait que
  # tout était à jour et que « access on » répondait « déjà actif ».
  #
  # Sans « --modifie » : réappliquer n'est pas modifier. Armer l'annulation de deux minutes
  # ici effacerait la confirmation humaine et menacerait de tout défaire faute de réponse,
  # juste après une mise à jour que personne ne regarde peut-être.
  if [[ $(access_mode) == filtre ]] && wg_running; then
    WGPI_LOCKED=1 "$BIN_PATH" access-apply ||
      warn "Les règles d'accès n'ont pas pu être réappliquées : lancez « sudo wg-pi access check »."
  fi
  # L'interface web est générée par la commande : on la relance pour qu'elle prenne la nouvelle version
  systemctl try-restart "$WEB_UNIT" >/dev/null 2>&1
  return 0
}

# Redémarrage du Pi. Certaines mises à jour — le noyau, la bibliothèque C, systemd — ne
# prennent effet qu'après, et jusqu'ici il fallait un terminal pour le faire : le panneau
# savait le DIRE mais pas l'exécuter, ce qui est le plus frustrant des deux.
#
# Différé de quelques secondes : « systemctl reboot » coupe immédiatement, donc la réponse
# HTTP ne part pas et le navigateur affiche une erreur réseau sur une action qui a pourtant
# réussi — l'utilisateur ne sait alors pas si son Pi redémarre ou si sa demande a échoué.
# Même idiome que le minuteur d'annulation du filtrage.
cmd_reboot() {
  local a delai=3
  for a in "$@"; do
    case $a in
      --delai=*) delai=${a#*=} ;;
      *) die "Option inconnue : « $a » (--delai=N)." ;;
    esac
  done
  [[ $delai =~ ^[0-9]{1,3}$ ]] || die "Délai invalide : un nombre de secondes est attendu."
  if (( ! AUTO )) &&
     ! ask_yn "Redémarrer le Pi maintenant ? Le VPN sera coupé le temps du démarrage." n; then
    info "Redémarrage annulé."
    return 0
  fi
  if command -v systemd-run >/dev/null 2>&1 &&
     systemd-run --quiet --collect --unit=wg-pi-reboot --on-active="$delai" \
       systemctl reboot >/dev/null 2>&1; then
    ok "Redémarrage dans $delai secondes."
    return 0
  fi
  # Sans systemd-run, on redémarre tout de suite : au terminal cela convient, et le panneau
  # perdra sa réponse — son bandeau « Impossible de joindre le Pi » dira alors la vérité.
  ok "Redémarrage immédiat."
  systemctl reboot >/dev/null 2>&1 || reboot >/dev/null 2>&1 ||
    die "Le redémarrage a été refusé. Lancez « sudo reboot » depuis le Pi."
  return 0
}

# ----------------------------------------------------------------------------
# Interface web (sudo wg-pi web) : panneau HTTPS servi par le Pi, accessible
# seulement depuis le réseau local et le VPN. Toutes les actions passent par wg-pi.
# ----------------------------------------------------------------------------
web_conf_get() { sed -n "s/^$1=//p" "$WEB_CONF" 2>/dev/null | head -n1; }

# web_conf_set et web_conf_del rendent l'échec de l'écriture : « Supprimer la clé de réveil »
# ne doit jamais annoncer un succès alors que l'ancienne clé ouvre encore la porte.
web_conf_set() {
  local tmp rc
  install -d -m 700 "$STATE_DIR" || return 1
  tmp=$(mktemp) || return 1
  { grep -v "^$1=" "$WEB_CONF" 2>/dev/null; printf '%s=%s\n' "$1" "$2"; } >"$tmp"
  atomic_write "$WEB_CONF" 600 <"$tmp"
  rc=$?
  rm -f "$tmp"
  return $rc
}

# Retire une clé du fichier de configuration du panneau.
web_conf_del() {
  local tmp rc
  [[ -f $WEB_CONF ]] || return 0
  tmp=$(mktemp) || return 1
  grep -v "^$1=" "$WEB_CONF" 2>/dev/null >"$tmp"
  atomic_write "$WEB_CONF" 600 <"$tmp"
  rc=$?
  rm -f "$tmp"
  return $rc
}

tcp_port_in_use() { [[ -n $(ss -Hltn "sport = :$1" 2>/dev/null) ]]; }

# Certificat auto-signé conforme aux exigences d'Apple (825 jours max, usage « serveur », pas une AC),
# sinon Safari sur iPhone/Mac peut refuser la connexion. Renouvelé automatiquement par web-serve.
web_make_cert() {
  local host cfg rc
  host=$(hostname)
  install -d -m 700 "$WEB_DIR"
  cfg=$(mktemp) || return 1
  cat >"$cfg" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = wg-pi $host
[ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = IP:$LAN_IP,IP:$WG_NET4.1,DNS:$host,DNS:$host.local
EOF
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 825 \
    -config "$cfg" -keyout "$WEB_DIR/key.pem" -out "$WEB_DIR/cert.pem"
  rc=$?
  rm -f "$cfg"
  (( rc == 0 )) && chmod 600 "$WEB_DIR/key.pem" "$WEB_DIR/cert.pem"
  return $rc
}

# Hache le mot de passe lu sur l'entrée standard (PBKDF2-SHA256, sel aléatoire)
web_hash_password() {
  python3 -I -c '
import hashlib, os, sys
pw = sys.stdin.buffer.read()
salt = os.urandom(16)
rounds = 200000
print("pbkdf2_sha256$%d$%s$%s" % (rounds, salt.hex(), hashlib.pbkdf2_hmac("sha256", pw, salt, rounds).hex()))'
}

# Le mot de passe lu sur l'entrée standard correspond-il à l'empreinte donnée en argument ?
# Sert à refuser un mot de passe de consultation identique à celui de l'administrateur :
# il donnerait silencieusement l'accès complet, puisque l'empreinte admin est testée
# d'abord.
web_password_matches() {
  [[ -n ${1-} ]] || return 1
  python3 -I -c '
import hashlib, hmac, sys
stored = sys.argv[1]
pw = sys.stdin.buffer.read()
try:
    algo, rounds, salt, digest = stored.split("$")
except ValueError:
    sys.exit(1)
if algo != "pbkdf2_sha256":
    sys.exit(1)
calc = hashlib.pbkdf2_hmac("sha256", pw, bytes.fromhex(salt), int(rounds)).hex()
sys.exit(0 if hmac.compare_digest(calc, digest) else 1)' "$1"
}

# web_set_password [--lecture-seule] : enregistre le mot de passe administrateur, ou
# celui du compte de consultation.
web_set_password() {
  local p1="" p2 hash generated=0 ro=0 cle=password quoi="de l'interface web"
  if [[ ${1-} == --lecture-seule ]]; then
    ro=1 cle=password_ro quoi="du compte de consultation"
  fi
  if interactive; then
    while true; do
      printf '%s ' "${BOLD}?${RESET} Mot de passe $quoi (8 caractères minimum) :"
      IFS= read -rs p1 <"$TTY" || p1=""
      echo
      (( ${#p1} >= 8 )) || { warn "Trop court : 8 caractères minimum."; continue; }
      printf '%s ' "${BOLD}?${RESET} Retapez-le pour confirmer :"
      IFS= read -rs p2 <"$TTY" || p2=""
      echo
      [[ $p1 == "$p2" ]] && break
      warn "Les deux saisies sont différentes, recommencez."
    done
  else
    p1=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
    generated=1
  fi
  # Un mot de passe de consultation identique à celui de l'administrateur donnerait
  # l'accès complet sans le dire : l'empreinte admin étant vérifiée en premier, le rôle
  # retenu serait « admin ». On refuse plutôt que de laisser passer ce piège silencieux.
  if (( ro )) && printf '%s' "$p1" | web_password_matches "$(web_conf_get password)"; then
    fail "Ce mot de passe est celui de l'administrateur : il donnerait l'accès complet."
    return 1
  fi
  # La clé de réveil est recopiée en clair dans le téléphone : un mot de passe identique la
  # transformerait en accès au panneau. Refus net, sans redemander (pas de boucle).
  if printf '%s' "$p1" | web_egale_cle_reveil; then
    fail "Ce mot de passe est votre clé de réveil : choisissez-en un autre."
    return 1
  fi
  hash=$(printf '%s' "$p1" | web_hash_password) || return 1
  [[ $hash == pbkdf2_sha256\$* ]] || return 1
  web_conf_set "$cle" "$hash"
  (( generated )) && warn "Mot de passe généré (notez-le, il ne sera plus affiché) : $p1"
  return 0
}

# ----------------------------------------------------------------------------
# Clé de réveil et porte du raccourci (sudo wg-pi web cle-reveil). Aucune de ces fonctions
# ne lit les réglages ni ne prend le verrou : c'est cmd_web qui s'en charge.
# ----------------------------------------------------------------------------

# Clé générée : 32 caractères parmi [a-z0-9] (plus de 160 bits), rien que la correction
# automatique d'un téléphone puisse altérer.
web_cle_generer() {
  python3 -I -c '
import secrets, string
abc = string.ascii_lowercase + string.digits
print("".join(secrets.choice(abc) for _ in range(32)))'
}

# Empreinte rapide « sha256$<hex> » du secret lu sur l'entrée standard, octet pour octet :
# rien n'y est ajouté (les appelants passent par printf '%s'). Une clé générée est assez
# longue pour que PBKDF2 soit inutile, et sa vérification reste instantanée.
web_empreinte_rapide() {
  python3 -I -c '
import hashlib, sys
print("sha256$" + hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

# Le secret lu sur l'entrée standard est-il la clé de réveil actuelle ? L'empreinte stockée
# dit comment la vérifier : rapide pour une clé générée, PBKDF2 pour une clé choisie.
web_egale_cle_reveil() {
  local stored
  stored=$(web_conf_get wake_key)
  case $stored in
    'sha256$'?*)        [[ $(web_empreinte_rapide) == "$stored" ]] ;;
    'pbkdf2_sha256$'?*) web_password_matches "$stored" ;;
    *)                  return 1 ;;
  esac
}

# Vrai si la clé n'a que des caractères ASCII imprimables sans espace (codes 33 à 126). Une
# autre serait enregistrée sans jamais pouvoir ouvrir la porte : celle-ci refuse une clé
# contenant une espace, et http.server décode les en-têtes en latin-1. En locale C,
# [:graph:] couvre exactement cet intervalle (aucun octet au-delà de 127).
web_cle_imprimable() {
  local LC_ALL=C
  [[ $1 != *[![:graph:]]* ]]
}

# Port de la porte : WAKE_DEFAULT_PORT ou le suivant libre, jamais celui du panneau.
web_porte_choisir() {
  local p panneau
  panneau=$(web_conf_get port)
  for (( p = WAKE_DEFAULT_PORT; p <= 65535; p++ )); do
    [[ $p == "$panneau" ]] && continue
    tcp_port_in_use "$p" && continue
    echo "$p"
    return 0
  done
  return 1
}

# web_ufw_porte allow|delete <port> : la porte n'est ouverte qu'aux appareils du VPN, vers
# l'adresse du Pi dans le tunnel, et seulement si UFW est actif (mêmes tests que web_ufw).
web_ufw_porte() {
  command -v ufw >/dev/null 2>&1 || return 0
  LC_ALL=C ufw status 2>/dev/null | grep -q "^Status: active" || return 0
  if [[ $1 == allow ]]; then
    ufw allow in on "$WG_IF" from "$WG_NET4.0/24" to "$WG_NET4.1" port "$2" proto tcp comment "wg-pi reveil" >>"$LOG_FILE" 2>&1
  else
    ufw delete allow in on "$WG_IF" from "$WG_NET4.0/24" to "$WG_NET4.1" port "$2" proto tcp >>"$LOG_FILE" 2>&1
  fi
}

# web_cle_reveil [--choisir] [--json] : crée (ou remplace) la clé de réveil et ouvre la porte
# du raccourci. Code 3 : la clé choisie est l'un des mots de passe du panneau ; 1 : autre échec.
# La clé générée n'est affichée qu'ici, une seule fois : jamais par warn, jamais au journal.
web_cle_reveil() {
  local a choisir=0 json=0 cle="" cle2="" hash port
  for a in "$@"; do
    case $a in
      --choisir) choisir=1 ;;
      --json)    json=1 ;;
      *) fail "Usage : sudo wg-pi web cle-reveil [--choisir] [--json]"; return 1 ;;
    esac
  done
  if [[ -z $(web_conf_get password) ]]; then
    fail "Activez d'abord l'interface web : sudo wg-pi web"
    return 1
  fi
  if (( choisir )); then
    # Saisie masquée seulement devant un terminal ; les questions vont sur la sortie
    # d'erreur, pour que --json ne porte jamais que le JSON.
    if [[ -t 0 ]] && (( ! AUTO )); then
      printf '%s ' "${BOLD}?${RESET} Clé de réveil (12 à 128 caractères) :" >&2
      IFS= read -rs cle || cle=""
      echo >&2
      printf '%s ' "${BOLD}?${RESET} Retapez-la pour confirmer :" >&2
      IFS= read -rs cle2 || cle2=""
      echo >&2
      if [[ $cle != "$cle2" ]]; then
        fail "Les deux saisies sont différentes : rien n'a été changé."
        return 1
      fi
    else
      # Toute l'entrée standard, moins le saut de ligne final. Le panneau passe la clé
      # par ici : jamais en argument (visible dans « ps »), jamais dans le journal.
      IFS= read -r -d '' cle || true
      cle=${cle%$'\n'}
    fi
    # Vide : échec, jamais une clé générée à la place.
    if [[ -z $cle ]]; then
      fail "Aucune clé reçue : rien n'a été changé."
      return 1
    fi
    if ! web_cle_imprimable "$cle"; then
      fail "La clé ne doit contenir que des lettres, chiffres et symboles, sans espace ni accent."
      return 1
    fi
    # Toujours de l'ASCII ici : la longueur en octets est bien celle en caractères
    if (( ${#cle} < 12 || ${#cle} > 128 )); then
      fail "La clé de réveil doit faire de 12 à 128 caractères."
      return 1
    fi
    # Elle sera recopiée en clair dans le téléphone : identique à un mot de passe, elle
    # ouvrirait le panneau à qui lit le raccourci.
    if printf '%s' "$cle" | web_password_matches "$(web_conf_get password)" ||
       printf '%s' "$cle" | web_password_matches "$(web_conf_get password_ro)"; then
      fail "Cette clé est l'un de vos mots de passe : choisissez-en une autre."
      return 3
    fi
    hash=$(printf '%s' "$cle" | web_hash_password)
    cle=""   # une clé choisie n'est jamais réaffichée
    [[ $hash == 'pbkdf2_sha256$'?* ]] || { fail "L'empreinte de la clé n'a pas pu être calculée."; return 1; }
  else
    cle=$(web_cle_generer)
    [[ $cle =~ ^[a-z0-9]{32}$ ]] || { fail "La clé de réveil n'a pas pu être générée."; return 1; }
    hash=$(printf '%s' "$cle" | web_empreinte_rapide)
    [[ $hash == 'sha256$'?* ]] || { fail "L'empreinte de la clé n'a pas pu être calculée."; return 1; }
  fi
  # Le port est choisi avant toute écriture : pas de clé enregistrée sans porte possible.
  port=$(web_conf_get porte_reveil)
  if valid_port "$port"; then
    # Le nombre : « 05182 » recopié à la main donnerait « "port":05182 », qui n'est pas du
    # JSON. web.conf est réécrit plus bas avec cette forme.
    port=$((10#$port))
  else
    port=$(web_porte_choisir) || { fail "Aucun port libre pour la porte du réveil."; return 1; }
  fi
  if ! web_conf_set wake_key "$hash" || [[ $(web_conf_get wake_key) != "$hash" ]]; then
    fail "La clé de réveil n'a pas pu être enregistrée dans $WEB_CONF."
    return 1
  fi
  if [[ $(web_conf_get porte_reveil) != "$port" ]]; then
    if ! web_conf_set porte_reveil "$port" || [[ $(web_conf_get porte_reveil) != "$port" ]]; then
      fail "Le port du réveil n'a pas pu être enregistré dans $WEB_CONF."
      return 1
    fi
  fi
  web_ufw_porte allow "$port"
  if (( json )); then
    printf '{"cle":"%s","port":%s,"adresse":"%s"}\n' "$cle" "$port" "$WG_NET4.1"
    return 0
  fi
  if (( choisir )); then
    ok "Clé de réveil enregistrée : le réveil par raccourci est ouvert (port $port, depuis le VPN seulement)."
  else
    ok "Clé de réveil générée : le réveil par raccourci est ouvert (port $port, depuis le VPN seulement)."
    txt "   Clé (notez-la, elle ne sera plus affichée) : ${BOLD}$cle${RESET}"
  fi
  txt "   Adresse du raccourci : ${BOLD}http://$WG_NET4.1:$port/api/v1/reveil/<ressource>${RESET}" \
      "   Méthode POST, en-tête « Authorization: Bearer <clé> »." \
      "   Pour la supprimer : ${BOLD}sudo wg-pi web cle-reveil off${RESET}"
}

# web_cle_reveil_off : supprime la clé et referme la porte. web.conf est relu : jamais de
# succès annoncé tant que l'ancienne clé ouvrirait encore la porte.
web_cle_reveil_off() {
  local port
  port=$(web_conf_get porte_reveil)
  [[ -n $port ]] && web_ufw_porte delete "$port"
  web_conf_del wake_key
  web_conf_del porte_reveil
  if [[ -n $(web_conf_get wake_key) || -n $(web_conf_get porte_reveil) ]]; then
    fail "La clé de réveil n'a pas pu être retirée de $WEB_CONF."
    return 1
  fi
  ok "Clé de réveil supprimée : le réveil par raccourci est fermé."
}

# web_ufw allow|delete <port> : autorise le panneau depuis le réseau local et le VPN si UFW est actif
web_ufw() {
  command -v ufw >/dev/null 2>&1 || return 0
  LC_ALL=C ufw status 2>/dev/null | grep -q "^Status: active" || return 0
  local net
  for net in "$LAN_NET" "$WG_NET4.0/24"; do
    if [[ $1 == allow ]]; then
      ufw allow from "$net" to any port "$2" proto tcp comment "wg-pi web" >>"$LOG_FILE" 2>&1
    else
      ufw delete allow from "$net" to any port "$2" proto tcp >>"$LOG_FILE" 2>&1
    fi
  done
}

web_write_unit() {
  write_unit "$WEB_UNIT" "[Unit]" "Description=wg-pi : interface web d'administration du VPN" \
    "Wants=network-online.target" "After=network-online.target wg-quick@$WG_IF.service" "" \
    "[Service]" "ExecStart=$BIN_PATH web-serve" "Restart=on-failure" "RestartSec=5" \
    "RuntimeDirectory=wg-pi-web" "RuntimeDirectoryMode=0700" "NoNewPrivileges=yes" "PrivateTmp=yes" "" \
    "[Install]" "WantedBy=multi-user.target"
  systemctl daemon-reload
}

# Démarre (ou redémarre) le service et attend que CE service écoute sur le port (et pas un autre
# programme). En cas d'échec, le service est désactivé pour ne pas redémarrer en boucle.
web_start() {
  local port=$1 i pid
  systemctl enable "$WEB_UNIT" >>"$LOG_FILE" 2>&1
  if systemctl restart "$WEB_UNIT" >>"$LOG_FILE" 2>&1; then
    for (( i = 0; i < 20; i++ )); do
      sleep 0.5
      pid=$(systemctl show -p MainPID --value "$WEB_UNIT" 2>/dev/null)
      [[ -n $pid && $pid != 0 ]] && ss -Hltnp "sport = :$port" 2>/dev/null | grep -q "pid=$pid," && return 0
    done
  fi
  systemctl disable --now "$WEB_UNIT" >>"$LOG_FILE" 2>&1
  return 1
}

# web_url <hôte> <port> : adresse du panneau (sans « :443 », le port par défaut du HTTPS)
web_url() { if [[ $2 == 443 ]]; then echo "https://$1"; else echo "https://$1:$2"; fi; }

# Port proposé : 443 (adresse sans numéro) s'il est libre, sinon 51821 ou le suivant libre.
# Jamais celui de la porte du réveil, qui paraît libre tant que le panneau est arrêté.
web_pick_port() {
  local p=443 porte
  porte=$(web_conf_get porte_reveil)
  valid_port "$porte" && porte=$((10#$porte))   # « 05182 » recopié à la main : 5182
  if [[ $p == "$porte" ]] || tcp_port_in_use "$p"; then
    p=$WEB_DEFAULT_PORT
    while [[ $p == "$porte" ]] || tcp_port_in_use "$p"; do (( p++ )); done
  fi
  echo "$p"
}

web_print_access() {
  local port=$1
  echo
  txt "Ouvrez dans un navigateur (ordinateur ou téléphone) :"
  kv "Depuis la maison" "$(web_url "$LAN_IP" "$port")"
  # Nom en .local : publié sur le réseau par avahi (présent sur Raspberry Pi OS)
  systemctl is-active --quiet avahi-daemon 2>/dev/null && kv "ou par son nom" "$(web_url "$(hostname).local" "$port")"
  kv "Depuis le VPN" "$(web_url "$WG_NET4.1" "$port")"
  echo
  txt "${DIM}La première fois, le navigateur affiche un avertissement de sécurité : c'est normal, le certificat${RESET}" \
      "${DIM}a été créé par le Pi lui-même. Choisissez « Paramètres avancés » puis « Continuer vers le site ».${RESET}" \
      "${DIM}Le panneau n'est joignable que depuis le réseau de la maison et le VPN : rien à ouvrir sur la box.${RESET}" "" \
      "  Mot de passe : ${BOLD}sudo wg-pi web password${RESET}   ·   Port : ${BOLD}sudo wg-pi web port <numéro>${RESET}   ·   Désactiver : ${BOLD}sudo wg-pi web off${RESET}"
}

web_enable() {
  local port inst porte
  take_lock
  title "Interface web d'administration"
  ensure_packages python3 openssl || die "Impossible d'installer python3 et openssl."
  port=$(web_conf_get port)
  # Pas de port enregistré, ou port repris entre-temps par un autre programme : on en choisit un libre
  if [[ ! $port =~ ^[0-9]+$ ]] || { ! systemctl is-active --quiet "$WEB_UNIT" && tcp_port_in_use "$port"; }; then
    port=$(web_pick_port)
    web_conf_set port "$port"
  fi
  # Le service lance la commande installée : elle doit connaître « web-serve »
  inst=$(script_version "$BIN_PATH" 2>/dev/null)
  if [[ -z $inst ]] || version_lt "$inst" "$WGPI_VERSION"; then
    install_self || die "Impossible d'installer la commande wg-pi : lancez d'abord sudo wg-pi update."
  fi
  if [[ ! -s $WEB_DIR/cert.pem || ! -s $WEB_DIR/key.pem ]]; then
    run "Création du certificat HTTPS du Pi" web_make_cert || die "Impossible de créer le certificat HTTPS."
  fi
  if [[ -z $(web_conf_get password) ]]; then
    web_set_password || die "Le mot de passe n'a pas pu être enregistré."
  fi
  web_write_unit
  web_ufw allow "$port"
  # La porte du réveil, refermée par « web off », rouvre avec le panneau
  porte=$(web_conf_get porte_reveil)
  [[ -n $(web_conf_get wake_key) && -n $porte ]] && web_ufw_porte allow "$porte"
  if ! run "Démarrage de l'interface web (port $port)" web_start "$port"; then
    journalctl -u "$WEB_UNIT" -n 20 --no-pager >&2
    die "L'interface web ne démarre pas. Journal : journalctl -u $WEB_UNIT"
  fi
  web_conf_set enabled 1
  ok "Interface web active (elle redémarrera toute seule avec le Pi)"
  web_print_access "$port"
}

web_disable() {
  local port porte
  take_lock
  port=$(web_conf_get port)
  porte=$(web_conf_get porte_reveil)
  systemctl disable --now "$WEB_UNIT" >>"$LOG_FILE" 2>&1
  rm -f "$UNIT_DIR/$WEB_UNIT"
  systemctl daemon-reload
  [[ -n $port ]] && web_ufw delete "$port"
  # La clé reste enregistrée (comme le mot de passe) ; la porte, elle, se referme
  [[ -n $porte ]] && web_ufw_porte delete "$porte"
  web_conf_set enabled 0
  ok "Interface web désactivée (mot de passe et certificat conservés pour une prochaine activation)."
}

# web_set_port [port] : change le port du panneau ; en cas d'échec, revient à l'ancien
web_set_port() {
  local new=${1:-} old porte
  take_lock
  [[ -n $new ]] || ask new "Nouveau port de l'interface web (443 = adresse sans numéro de port)" "443"
  valid_port "$new" || die "Port invalide : un nombre entre 1 et 65535."
  new=$((10#$new))
  # Jamais le port de la porte du réveil, même s'il paraît libre (panneau arrêté), et avant
  # même la comparaison avec l'ancien port : ce port ne doit jamais être confirmé au panneau.
  # Comparé en nombre : « 05182 » recopié à la main, c'est 5182 qu'écoute la porte.
  porte=$(web_conf_get porte_reveil)
  valid_port "$porte" && porte=$((10#$porte))
  [[ $new == "$porte" ]] && die "Ce port est celui du réveil par raccourci : choisissez-en un autre."
  old=$(web_conf_get port)
  if [[ $new == "$old" ]]; then
    ok "L'interface web utilise déjà le port $new."
    return 0
  fi
  if tcp_port_in_use "$new"; then
    die "Le port $new est déjà utilisé par un autre programme sur le Pi (détail : sudo ss -ltnp 'sport = :$new')."
  fi
  web_conf_set port "$new"
  if [[ ! -f $UNIT_DIR/$WEB_UNIT ]]; then
    ok "Port $new enregistré : il sera utilisé à l'activation (sudo wg-pi web)."
    return 0
  fi
  [[ -n $old ]] && web_ufw delete "$old"
  web_ufw allow "$new"
  if ! run "Redémarrage de l'interface web sur le port $new" web_start "$new"; then
    web_ufw delete "$new"
    if [[ -n $old ]]; then
      web_conf_set port "$old"
      web_ufw allow "$old"
      web_start "$old"
    fi
    die "L'interface web ne démarre pas sur le port $new : retour au port ${old:-précédent}."
  fi
  ok "Interface web déplacée sur le port $new"
  web_print_access "$new"
}

cmd_web() {
  load_settings
  case ${1:-on} in
    on|activer)
      web_enable ;;
    off|desactiver)
      web_disable ;;
    port)
      web_set_port "${2:-}" ;;
    password|mot-de-passe)
      take_lock
      web_set_password || die "Le mot de passe n'a pas pu être enregistré."
      # Les sessions sont en mémoire : redémarrer le panneau déconnecte tout le monde
      systemctl try-restart "$WEB_UNIT" >/dev/null 2>&1
      ok "Mot de passe de l'interface web changé (les sessions ouvertes ont été fermées)." ;;
    lecture-seule|consultation)
      take_lock
      [[ -n $(web_conf_get password) ]] || die "Activez d'abord l'interface web : sudo wg-pi web"
      if [[ ${2:-} == off ]]; then
        web_conf_del password_ro
        systemctl try-restart "$WEB_UNIT" >/dev/null 2>&1
        ok "Compte de consultation supprimé."
      else
        web_set_password --lecture-seule || die "Le mot de passe n'a pas pu être enregistré."
        systemctl try-restart "$WEB_UNIT" >/dev/null 2>&1
        ok "Compte de consultation activé."
        txt "   Ce mot de passe permet de ${BOLD}regarder${RESET} : voir les appareils, les débits et les"             "   accès. Il ne permet ni d'ajouter ou supprimer un appareil, ni de récupérer une"             "   configuration ou un QR code — ceux-ci contiennent la clé privée de l'appareil."             "   Pour le retirer : ${BOLD}sudo wg-pi web lecture-seule off${RESET}"
      fi ;;
    cle-reveil)
      # Sans « || die » : le code 3 (clé égale à un mot de passe) doit sortir tel quel pour
      # le panneau. Sans redémarrage non plus : la porte relit web.conf d'elle-même.
      take_lock
      if [[ ${2:-} == off ]]; then web_cle_reveil_off; else web_cle_reveil "${@:2}"; fi
      return $? ;;
    *)
      die "Usage : sudo wg-pi web [on|off|password|lecture-seule [off]|cle-reveil [--choisir] [--json]|cle-reveil off|port <numéro>]" ;;
  esac
}

# Lancé par le service : écrit l'application de la version installée puis la démarre
cmd_web_serve() {
  load_settings
  local port app dir=${RUNTIME_DIRECTORY:-/run/wg-pi-web}
  port=$(web_conf_get port)
  [[ $port =~ ^[0-9]+$ ]] || port=$WEB_DEFAULT_PORT
  # Certificat absent ou expirant dans moins de 30 jours : on le refait
  if ! openssl x509 -checkend 2592000 -noout -in "$WEB_DIR/cert.pem" >/dev/null 2>&1; then
    web_make_cert >/dev/null 2>&1 || echo "wg-pi : impossible de renouveler le certificat HTTPS" >&2
  fi
  install -d -m 700 "$dir"
  app="$dir/web.py"
  web_app_source >"$app"
  # env plutôt qu'une affectation devant exec : WGPI_VERSION est en lecture seule dans ce script
  # WGPI_VPN_ADDR / WGPI_VPN_NET : adresse du Pi et réseau du VPN, pour la porte du réveil
  exec env WGPI_WEB_PORT="$port" WGPI_BIN="$BIN_PATH" WGPI_VERSION="$WGPI_VERSION" WGPI_WEB_CONF="$WEB_CONF" \
    WGPI_WEB_DIR="$WEB_DIR" WGPI_CLIENTS="$CLIENTS_DIR" WGPI_REBOOT_FILE="$REBOOT_FILE" \
    WGPI_VPN_ADDR="$WG_NET4.1" WGPI_VPN_NET="$WG_NET4.0/24" \
    python3 -I "$app"
}

# État du serveur et des appareils en JSON (lu par l'interface web). Les champs sont sûrs :
# noms validés, adresses IP, clés et compteurs ; aucun échappement JSON n'est nécessaire.
# Les règles qui concernent un groupe donné, rendues en texte lisible.
access_group_rules() {   # <groupe>
  local id a src dst proto ports sens libelle n=0
  while IFS='|' read -r id a src dst proto ports sens libelle; do
    [[ -n $id ]] || continue
    [[ ${src#grp:} == "$1" ]] || continue
    n=$(( n + 1 ))
    # Le champ « actif » était lu et jamais testé : une règle désactivée s'affichait
    # exactement comme un accès autorisé. Le moteur, lui, ne la pose pas — l'écran
    # annonçait donc un accès qui n'existe pas.
    local detail="$proto"
    [[ $proto == any ]] && detail="tous protocoles"
    [[ $proto == tcpudp ]] && detail="TCP et UDP"
    [[ -n $ports ]] && detail="$detail $(access_ports_label "$ports")"
    [[ $sens == deux ]] && detail="$detail, dans les deux sens"
    [[ $a == 1 ]] || detail="$detail — ${BOLD}DÉSACTIVÉE${RESET}${DIM}, elle ne s'applique pas"
    printf '   %s %s\n' "$(pad "$([[ $n -eq 1 ]] && echo "peut joindre" || echo "")" 15)" \
      "$(access_dest_label "$dst") ${DIM}($detail)${RESET}"
  done < <(access_rows POLICY)
  (( n == 0 )) && printf '   %s %s\n' "$(pad "peut joindre" 15)" "${DIM}rien : aucune règle ne concerne ce groupe${RESET}"
  return 0
}

# Vue d'ensemble : pour chaque groupe, ses appareils et ce qu'il peut joindre.
# Une liste par groupe plutôt qu'un tableau : les libellés accentués et les noms de
# ressources ont des largeurs trop variables pour tenir en colonnes dans un terminal.
access_show() {
  local mode noyau id libelle devs
  mode=$(access_mode)
  title "Accès"

  if [[ $mode == ouvert ]]; then
    warn "Aucun cloisonnement pour l'instant."
    txt "   Tous vos appareils peuvent joindre le réseau de la maison ($LAN_NET), le Pi" \
        "   lui-même et Internet. Les groupes et les règles ci-dessous sont enregistrés," \
        "   mais ils ne seront appliqués qu'une fois le filtrage activé." ""
  else
    # L'état vient du NOYAU, pas du fichier. Le projet se donne cette règle par écrit
    # quelques fonctions plus bas — « un panneau qui annonce “filtrage actif” sur la foi
    # d'un fichier mentirait dès qu'un “ufw reload” ou un redémarrage de Docker a effacé
    # les chaînes » — et c'était le seul affichage à ne pas la suivre, alors que c'est
    # celui que le menu et « wg-pi check » mettent en avant.
    noyau=$(access_kernel_state)
    case $noyau in
      actif)
        ok "Filtrage actif : seul ce qui est autorisé ci-dessous passe." ;;
      incoherent)
        fail "Filtrage demandé, mais le noyau ne l'applique pas complètement."
        txt "   Un autre outil a touché au pare-feu — « ufw reload », un redémarrage de" \
            "   Docker, un « iptables-restore ». Les règles ci-dessous sont enregistrées" \
            "   mais ne protègent rien pour l'instant." \
            "   Pour les remettre en place : ${BOLD}sudo wg-pi access-apply${RESET}" ;;
      *)
        fail "Filtrage demandé, mais AUCUNE règle n'est en place dans le noyau."
        txt "   Tout passe. Les règles ci-dessous sont enregistrées et ne s'appliquent pas." \
            "   Pour les remettre en place : ${BOLD}sudo wg-pi access-apply${RESET}" ;;
    esac
    echo
  fi

  while IFS='|' read -r id libelle; do
    [[ -n $id ]] || continue
    devs=$(access_group_devices "$id" | paste -sd' ' -)
    printf '%s\n' "${BOLD}Groupe « $libelle »${RESET} ${DIM}($id)${RESET}"
    printf '   %s %s\n' "$(pad "appareils" 15)" "${devs:-${DIM}aucun${RESET}}"
    access_group_rules "$id"
    echo
  done < <(access_rows GROUP)

  devs=$(access_group_devices "$ACCESS_ALL" | paste -sd' ' -)
  printf '%s\n' "${BOLD}Groupe « Tous les appareils »${RESET} ${DIM}($ACCESS_ALL, automatique)${RESET}"
  printf '   %s %s\n' "$(pad "appareils" 15)" "${devs:-${DIM}aucun${RESET}}"
  access_group_rules "$ACCESS_ALL"
  echo

  # Les appareils qui ne sont dans aucun groupe nommé : utile à voir, parce qu'une fois le
  # filtrage actif ils ne dépendront plus que des règles portant sur « tous ».
  #
  # Mais seulement s'il EXISTE au moins un groupe nommé : sinon cette ligne répète mot pour
  # mot la liste du groupe « tous » affichée juste au-dessus, et n'apprend rien.
  local orphans="" name
  if [[ -n $(access_rows GROUP) ]]; then
    while read -r name _; do
      [[ -n $name ]] || continue
      [[ $(access_device_groups "$name" | grep -vc "^$ACCESS_ALL$") -eq 0 ]] && orphans="$orphans $name"
    done < <(peers_table)
    [[ -n $orphans ]] && txt "${DIM}Appareils dans aucun groupe nommé :$orphans${RESET}" ""
  fi

  access_route_note
  access_listening_note
  access_hostbits_note
}

# Les ressources dont la cible ouvre tout un réseau. Rend non nul quand il y en a.
#
# Ce contrôle ne vivait que dans « access check », alors que le README présente
# « sudo wg-pi check » comme le « diagnostic complet » et le met en avant partout, tandis
# qu'« access check » n'apparaît que dans un tableau de référence. Le diagnostic que
# l'utilisateur lance ne disait donc rien d'une ressource qui ouvre 254 machines.
access_hostbits_warn() {
  local id libelle a mac n=0
  while IFS='|' read -r id libelle a mac; do
    [[ -n $id ]] || continue
    access_target_host_bits "$a" || continue
    n=$(( n + 1 ))
    fail "Ressource « $id » : « $a » ouvre tout le réseau $(network_of "${a%/*}" "${a#*/}"), pas une machine."
    txt "   Corrigez-la : ${BOLD}sudo wg-pi resource add $id ${a%/*}${RESET} (cette machine seule)."
  done < <(access_rows RES)
  (( n == 0 ))
}

# La même chose, sans jamais devenir un code d'erreur : « access show » décrit, il ne juge
# pas. Même paire que access_route_warn / access_route_note.
access_hostbits_note() { access_hostbits_warn || true; }

# La chaîne « Internet seulement » est un INSTANTANÉ de la liste des réseaux locaux, pris à
# la dernière application. Un pont créé depuis par un « docker compose up », une seconde
# carte branchée, un VLAN monté : le réseau est joignable depuis un groupe censé n'avoir
# qu'Internet, et rien ne provoque de réapplication — aucun minuteur, et l'état lu dans le
# noyau reste « actif » puisque la topologie des sauts, elle, est intacte.
#
# Le diagnostic est donc le seul endroit où l'écart peut se voir. Rend non nul s'il y en a.
access_inet_stale_warn() {
  local b inet net manquants="" n=0
  [[ $(access_mode) == filtre ]] || return 0
  b=$(access_active_buffer) || return 0
  inet=$(access_chain_inet "$b")
  iptables -w -S "$inet" >/dev/null 2>&1 || return 0
  while read -r net; do
    [[ -n $net ]] || continue
    iptables -w -S "$inet" 2>/dev/null | grep -qF -- " -d $net " && continue
    n=$(( n + 1 ))
    manquants="$manquants $net"
  done < <(access_local_nets)
  (( n == 0 )) && return 0
  warn "Un réseau local du Pi est apparu depuis la dernière application :$manquants"
  txt "   « Internet seulement » ne l'écarte pas encore, donc il est joignable depuis les" \
      "   groupes qui n'ont qu'Internet. Pour le refermer :" \
      "     ${BOLD}sudo wg-pi access-apply${RESET}"
  return 1
}

access_inet_stale_note() { access_inet_stale_warn || true; }

# Ce qui écoute sur le Pi et que les appareils du VPN peuvent joindre. C'est la partie
# « les accès derrière » que personne ne voit : un conteneur Docker publié sur 0.0.0.0 est
# joignable par tous les appareils du VPN, et aucune règle de ce fichier ne le filtre tant
# que le moteur n'est pas actif.
access_listening_note() {
  command -v ss >/dev/null 2>&1 || return 0
  local lines
  lines=$(ss -Hltn 2>/dev/null | awk '{ print $4 }' |
    awk -F: '{ print $NF }' | sort -un | paste -sd' ' -)
  [[ -n $lines ]] || return 0
  txt "${BOLD}Ports en écoute sur le Pi${RESET} (joignables depuis le VPN) : $lines"
  txt "${DIM}   Un service publié sur toutes les interfaces, par exemple un conteneur Docker," \
      "   est atteignable par chacun de vos appareils du VPN.${RESET}" ""
  return 0
}

# Vérification de cohérence du fichier d'accès. Rend un code non nul s'il y a un problème.
access_check() {
  local problems=0 id libelle a src dst proto ports sens n
  title "Vérification des accès"

  if [[ -f $ACCESS_FILE ]]; then
    ok "Fichier $ACCESS_FILE présent"
    local m
    m=$(stat -c '%a' "$ACCESS_FILE" 2>/dev/null)
    if [[ $m == 600 ]]; then
      ok "Droits 600"
    else
      fail "Droits $m au lieu de 600 → ils seront remis d'aplomb à la prochaine écriture"
      problems=$(( problems + 1 ))
    fi
  else
    info "Aucun fichier d'accès : aucun groupe, aucune règle, aucun filtrage (comportement d'origine)."
    echo
    return 0
  fi

  kv "Mode" "$(access_mode)"
  kv "État réel (noyau)" "$(access_kernel_state_safe)"
  if [[ $(access_mode) == filtre ]]; then
    if access_confirmed; then
      ok "Configuration confirmée : elle survit aux redémarrages."
    else
      warn "Configuration non confirmée : elle sera annulée automatiquement → sudo wg-pi access confirm"
      problems=$(( problems + 1 ))
    fi
  fi
  access_dns_warn || problems=$(( problems + 1 ))
  access_route_warn || problems=$(( problems + 1 ))
  access_hostbits_warn || problems=$(( problems + 1 ))
  access_inet_stale_warn || problems=$(( problems + 1 ))

  n=$(access_rows GROUP | grep -c . || true)
  kv "Groupes" "$n"
  n=$(access_rows RES | grep -c . || true)
  kv "Ressources" "$n"
  n=$(access_rows POLICY | grep -c . || true)
  kv "Règles" "$n"

  # Toutes les ECRITURES de wg-pi passent par access_valid_label. Restent les fichiers
  # ecrits a la main et les sauvegardes anciennes : comme « RES|<id>|<libelle>|<cible> »
  # place le libelle AU MILIEU, une barre verticale y decale la cible, et la ressource
  # designe alors une AUTRE machine sans que rien ne change a l ecran. Le diagnostic est
  # le dernier endroit ou cela peut encore se voir.
  while IFS="|" read -r id libelle a mac; do
    [[ -n $id ]] || continue
    if ! access_valid_target "$a"; then
      fail "Ressource « $id » : « $a » n'est ni une adresse IP ni un réseau. Le fichier a-t-il été modifié à la main ?"
      problems=$(( problems + 1 ))
    fi
    # Les bits d'hôte sont signalés par access_hostbits_warn, appelé plus bas : le même
    # message en deux endroits aurait divergé à la première retouche.
    if ! access_valid_label "$libelle"; then
      fail "Ressource « $id » : libellé invalide (une barre verticale décalerait la cible)."
      problems=$(( problems + 1 ))
    fi
    # Depuis qu'un cinquième champ existe, c'est CE contrôle qui détecte la barre verticale
    # glissée dans un libellé : elle décale tout d'un cran et fait atterrir l'adresse réelle
    # là où une MAC est attendue. Sans lui, la ligne décalée redeviendrait silencieuse.
    if [[ -n $mac ]] && ! access_valid_mac "$mac"; then
      fail "Ressource « $id » : « $mac » n'est pas une adresse MAC (attendu aa:bb:cc:dd:ee:ff). Une barre verticale dans le libellé décalerait les champs ainsi."
      problems=$(( problems + 1 ))
    fi
    # Un fichier édité à la main peut porter ce que la saisie refuse. Le pare-feu épargne
    # déjà ces deux adresses, mais l'utilisateur doit savoir que sa ligne est sans effet.
    if [[ -n $mac ]] && [[ -n ${LAN_GW:-} && $a == "$LAN_GW" || -n ${LAN_IP:-} && $a == "$LAN_IP" ]]; then
      fail "Ressource « $id » : une adresse matérielle sur la box ou sur le Pi est ignorée (elle couperait le réseau du Pi si elle était fausse)."
      problems=$(( problems + 1 ))
    fi
  done < <(access_rows RES)
  while IFS="|" read -r id libelle; do
    [[ -n $id ]] || continue
    access_valid_label "$libelle" || {
      fail "Groupe « $id » : libellé invalide."
      problems=$(( problems + 1 ))
    }
  done < <(access_rows GROUP)

  # Un groupe vide n'est pas une erreur, mais une règle qui s'appuie dessus n'aura aucun
  # effet : autant le dire.
  while IFS='|' read -r id libelle; do
    [[ -n $id ]] || continue
    if [[ -z $(access_group_devices "$id") ]]; then
      if access_rows POLICY | awk -F'|' -v g="grp:$id" '$3 == g { f = 1 } END { exit !f }'; then
        warn "Le groupe « $libelle » ($id) n'a aucun appareil, mais une règle l'utilise comme source : elle ne s'appliquera à personne."
      else
        info "Le groupe « $libelle » ($id) n'a aucun appareil."
      fi
    fi
  done < <(access_rows GROUP)

  # Les références mortes sont purgées à l'écriture : si on en voit encore, le fichier a
  # été modifié à la main depuis.
  while IFS='|' read -r id a src dst proto ports sens libelle; do
    [[ -n $id ]] || continue
    access_valid_proto "$proto" || { fail "Règle $id : protocole « $proto » inconnu."; problems=$(( problems + 1 )); }
    access_valid_dir "$sens" || { fail "Règle $id : sens « $sens » inconnu."; problems=$(( problems + 1 )); }
    access_valid_two_way "$sens" "$dst" || { fail "Règle $id : « deux sens » n'est filtrable que vers un groupe, pas vers « $dst »."; problems=$(( problems + 1 )); }
    access_valid_ports "$ports" || { fail "Règle $id : liste de ports « $ports » invalide (au plus 15 ports, une plage en comptant deux)."; problems=$(( problems + 1 )); }
    access_valid_dest "$dst" || { fail "Règle $id : destination « $dst » invalide."; problems=$(( problems + 1 )); }
    case $dst in
      res:*) access_res_exists "${dst#res:}" || { fail "Règle $id : la ressource « ${dst#res:} » n'existe pas."; problems=$(( problems + 1 )); } ;;
      grp:*) access_is_all "${dst#grp:}" || access_group_exists "${dst#grp:}" || { fail "Règle $id : le groupe « ${dst#grp:} » n'existe pas."; problems=$(( problems + 1 )); } ;;
    esac
  done < <(access_rows POLICY)

  echo
  if (( problems == 0 )); then
    ok "${BOLD}Le fichier d'accès est cohérent.${RESET}"
  else
    warn "$problems problème(s). Une écriture (par exemple sudo wg-pi group list puis une modification) purge les références mortes."
  fi
  echo
  (( problems == 0 ))
}

# ----------------------------------------------------------------------------
# Moteur d'accès : traduction des règles en filtrage effectif.
#
# Le cœur est access_rules_plan, une fonction PURE : elle ne touche pas au noyau, elle
# écrit le plan des règles sur sa sortie standard. Tout ce qui peut être faux dans ce
# palier est donc vérifiable sans root, sans iptables et sans Raspberry Pi — et c'est
# aussi ce que « wg-pi access plan » montre à l'utilisateur avant d'appliquer.
#
# Topologie posée dans le noyau, deux sauts seulement dans les chaînes intégrées :
#
#   filter/FORWARD
#     1  -o wg0 ! -i wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT   (socle)
#     2  -i wg0 -j WGPI-FWD-<tampon>            ← unique point d'entrée du moteur
#     …  -j DOCKER-USER, ufw-*                  (jamais touchés)
#
#   filter/INPUT
#     1  -i wg0 -j WGPI-IN-<tampon>
#
# Les chaînes portent un suffixe de tampon, A ou B : le nouveau jeu est construit à froid
# dans le tampon inactif, qu'aucun saut ne désigne, donc un échec en cours de route n'a
# aucun effet sur le trafic. La bascule insère le nouveau saut DEVANT l'ancien avant de
# retirer l'ancien : il n'y a jamais d'instant sans règles.
#
# Un refus répond REJECT et non DROP : l'accès interdit échoue instantanément
# (« connexion refusée ») au lieu d'une attente de trente secondes. Pour un
# non-technicien, c'est la différence entre « c'est interdit » et « c'est en panne ».
# ----------------------------------------------------------------------------

access_chain_fwd()  { echo "WGPI-FWD-$1"; }
access_chain_in()   { echo "WGPI-IN-$1"; }
access_chain_deny() { echo "WGPI-DENY-$1"; }
access_chain_grp()  { echo "WGPI-S-$2-$1"; }   # $1 = tampon, $2 = groupe
access_chain_inet() { echo "WGPI-INET-$1"; }

# Les réseaux locaux du Pi : tout ce que « Internet seulement » ne doit PAS couvrir.
#
# Cette destination n'excluait que LAN_NET, le réseau de la box. Or un Pi qui héberge
# Pi-hole, Home Assistant ou Vaultwarden porte aussi des ponts Docker — 172.17.0.0/16, et
# un réseau par « docker compose » — et il peut avoir une seconde carte ou un VLAN. Tout
# cela restait joignable depuis un groupe censé n'avoir qu'Internet. Pire : le saut du
# moteur étant posé en PREMIÈRE position de FORWARD, l'acceptation court-circuitait
# DOCKER-USER et DOCKER-ISOLATION au passage.
#
# La liste est relue à chaque application, et non figée à l'installation : un pont créé
# plus tard est pris en compte dès la prochaine application. LAN_NET y figure d'abord et
# toujours, pour que la promesse tienne même là où « ip » manque.
# Un réseau est-il privé ? C'est le critère qui sépare « un autre réseau de la maison »
# d'« Internet » parmi les routes du Pi : une route vers un réseau RFC 1918, vers la plage
# partagée des opérateurs ou vers le lien-local désigne quelque chose de local.
access_net_prive() {
  local n=${1-} b
  [[ $n == */* ]] || n="$n/32"
  is_ipv4 "${n%/*}" || return 1
  for b in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10; do
    cidr_overlap "$n" "$b" && return 0
  done
  return 1
}

access_local_nets() {
  local ifn cidr adr pfx dest dev
  { [[ -n ${LAN_NET:-} ]] && echo "$LAN_NET"
    if command -v ip >/dev/null 2>&1; then
      # 1. Les réseaux sur lesquels le Pi porte une ADRESSE. « show up » exclut les
      #    interfaces restées DOWN : leur réseau n'est joignable par personne, et le
      #    nommer n'ajoutait qu'une règle morte dans la chaîne.
      while read -r ifn cidr; do
        [[ -n $ifn && -n $cidr ]] || continue
        [[ $ifn == lo || $ifn == "${WG_IF:-wg0}" ]] && continue
        adr=${cidr%/*} pfx=${cidr#*/}
        is_ipv4 "$adr" || continue
        [[ $pfx =~ ^[0-9]{1,2}$ ]] || continue
        # /0 serait « tout Internet » : une telle adresse n'existe pas sur une interface,
        # et la prendre au mot viderait la destination de tout sens.
        (( 10#$pfx >= 1 && 10#$pfx <= 32 )) || continue
        network_of "$adr" "$pfx"
      done < <(ip -4 -o addr show up 2>/dev/null | awk '{ sub(/@.*/, "", $2); print $2, $4 }')
      # 2. Les réseaux que le Pi ROUTE sans y avoir d'adresse : un second routeur, le VLAN
      #    invités ou IoT de la box, le réseau d'un point d'accès maillé. Ne regarder que
      #    les adresses les laissait entièrement dehors, et un groupe « Internet seulement »
      #    y entrait — alors que « maison » ne couvre que LAN_NET, donc rien d'autre ne les
      #    atteignait non plus. L'information était là, dans la table de routage.
      #
      #    Seules les destinations PRIVÉES comptent : une route vers un réseau public est
      #    un chemin vers Internet, et l'écarter viderait la destination de son sens. La
      #    route par défaut est exclue pour la même raison.
      while read -r dest dev; do
        [[ -n $dest && -n $dev ]] || continue
        [[ $dest == default ]] && continue
        [[ $dev == lo || $dev == "${WG_IF:-wg0}" ]] && continue
        [[ $dest == */* ]] || continue
        access_net_prive "$dest" || continue
        echo "$dest"
      done < <(ip -4 route show 2>/dev/null |
                 awk '{ d = ""; for (i = 1; i <= NF; i++) if ($i == "dev") d = $(i + 1); print $1, d }')
    fi
  } | awk '!vu[$0]++'
}

# Fragment de correspondance protocole + ports. « -m multiport » n'accepte que 15 ports,
# une plage en comptant deux : la limite est contrôlée à la saisie par access_valid_ports,
# donc ici on se contente de traduire. Les plages s'écrivent « 8000-9000 » côté
# utilisateur et « 8000:9000 » côté iptables, et la conversion se fait port par port.
# Les protocoles qu'une règle fait poser, un par ligne.
#
# Une ligne iptables ne porte qu'un protocole : « tcpudp » en pose donc DEUX, sous le même
# identifiant de règle. C'est voulu — un NAS, une imprimante, un service de jeu se décrivent
# naturellement « TCP et UDP sur ces ports-là », et obliger l'utilisateur à tenir deux règles
# jumelles à jour en parallèle est une façon sûre de les voir diverger.
#
# Fonction séparée de access_match_proto, qui peut légitimement n'émettre AUCUNE ligne
# (« any » sans ports, qui ne contraint rien) : faire boucler l'appelant sur sa sortie ferait
# alors disparaître la règle. Ici une ligne sort toujours.
access_proto_list() {
  case ${1-} in
    tcpudp) printf '%s\n' tcp udp ;;
    *)      printf '%s\n' "${1-}" ;;
  esac
}

access_match_proto() {   # <proto> <ports>
  local proto=$1 ports=${2-} item out=""
  [[ $proto == any ]] && { [[ -z $ports ]] && return 0; proto=tcp; }
  [[ $proto == icmp ]] && { echo "-p icmp"; return 0; }
  out="-p $proto"
  if [[ -n $ports ]]; then
    local list=""
    for item in ${ports//,/ }; do
      if [[ $item == *-* ]]; then
        item="${item%-*}:${item#*-}"
      fi
      [[ -n $list ]] && list="$list,$item"
      [[ -z $list ]] && list="$item"
    done
    out="$out -m multiport --dports $list"
  fi
  echo "$out"
}

# Fragment de correspondance pour une destination. Rend une ligne par cible : une
# destination « groupe » en produit une par appareil du groupe.
access_match_dest() {   # <destination>
  local d=$1 ip name
  case $d in
    internet)
      # « Tout ce qui ne rentre pas dans le tunnel ». On exclut par « ! -o $WG_IF » et non
      # en nommant l'interface de la box : c'est vrai quel que soit le nombre d'interfaces
      # montantes, et ça exclut bien le trafic entre appareils du VPN.
      #
      # Les réseaux LOCAUX, eux, ne sont plus exclus ici : une seule option « ! -d » ne
      # peut en nommer qu'un, et le Pi en a souvent plusieurs. Ils sont écartés dans la
      # chaîne WGPI-INET, vers laquelle l'émetteur fait sauter cette destination.
      echo "! -o $WG_IF"
      ;;
    maison)
      # L'adresse de destination suffit. Contraindre l'interface de sortie n'ajoute rien et
      # casse la règle dès que la cible est joignable par un autre chemin.
      echo "-d $LAN_NET"
      ;;
    res:*)
      ip=$(access_res_target "${d#res:}")
      [[ -n $ip ]] || return 0
      echo "-d $ip"
      ;;
    grp:*)
      # Un appareil du VPN se joint par son adresse dans le tunnel, et le trafic sort par
      # wg0 : c'est le seul cas où source et destination sont toutes deux dans le VPN.
      while read -r name; do
        [[ -n $name ]] || continue
        ip=$(client_ip "$name")
        [[ -n $ip ]] && echo "-o $WG_IF -d $ip"
      done < <(access_group_devices "${d#grp:}")
      ;;
    tout)
      # Aucune contrainte de destination ni d'interface : tout ce que le Pi achemine pour
      # ce groupe passe — Internet, la maison, les autres appareils du VPN. « -d 0.0.0.0/0 »
      # plutôt qu'une chaîne vide, parce que l'émetteur ignore les lignes vides, et plutôt
      # que « -o + » parce que tous les iptables ne l'acceptent pas.
      # L'accès au Pi lui-même est ajouté à part, dans la chaîne INPUT.
      echo "-d 0.0.0.0/0"
      ;;
    pi)
      # Joindre le Pi lui-même relève de la chaîne INPUT, pas de FORWARD : rien à émettre
      # ici. access_rules_plan s'en occupe à part.
      return 0
      ;;
  esac
  return 0
}

# Adresse d'un appareil dans le tunnel.
client_ip() { peers_table | awk -v n="$1" '$1 "" == n "" { print $2; exit }'; }

# Le port SSH, tel que sshd le déclare. En cas de doute on ne devine pas : le secours est
# émis pour TOUS les ports trouvés, et si rien n'est déterminable l'appelant refuse
# d'activer le filtrage plutôt que de poser un garde-fou sur le mauvais port.
access_ssh_ports() {
  local out
  if command -v sshd >/dev/null 2>&1; then
    out=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }')
    [[ -n $out ]] && { echo "$out"; return 0; }
  fi
  out=$(awk '$1 == "Port" && $2 ~ /^[0-9]+$/ { print $2 }' "$SSHD_CONFIG" 2>/dev/null)
  [[ -n $out ]] && { echo "$out"; return 0; }
  # Aucune configuration lisible : sshd écoute alors sur son défaut.
  if command -v sshd >/dev/null 2>&1 || systemctl is-active --quiet ssh 2>/dev/null; then
    echo 22
  fi
  return 0
}

# Vrai si le port SSH a pu être établi. L'activation du filtrage s'y refuse sinon : poser
# un garde-fou sur le mauvais port serait pire que de ne pas filtrer du tout.
access_ssh_known() { [[ -n $(access_ssh_ports) ]]; }

# access_rules_plan <tampon> [ctdir 0|1] : écrit le plan complet des règles, une
# invocation iptables par ligne, arguments séparés par des espaces.
#
# INVARIANT : aucun argument émis ne contient d'espace. C'est pourquoi le préfixe de
# journal est « wg-pi-refus: » sans espace final. L'appelant peut donc découper chaque
# ligne par mots sans aucun quoting, ce qui évite toute une classe de bogues.
#
# Fonction PURE : elle lit l'état et écrit du texte. Elle ne touche jamais au noyau.
access_rules_plan() {
  local buf=${1:-B} ctdir=${2:-1}
  local fwd deny inch inet net gid name ip g rank
  local pid pact psrc pdst pproto pports psens m frag pr saut
  fwd=$(access_chain_fwd "$buf")
  deny=$(access_chain_deny "$buf")
  inch=$(access_chain_in "$buf")
  inet=$(access_chain_inet "$buf")

  # --- création des chaînes -------------------------------------------------
  echo "-N $fwd"
  echo "-N $inch"
  echo "-N $deny"
  echo "-N $inet"
  while IFS='|' read -r gid _; do
    [[ -n $gid ]] || continue
    echo "-N $(access_chain_grp "$buf" "$gid")"
  done < <(access_rows GROUP)
  echo "-N $(access_chain_grp "$buf" "$ACCESS_ALL")"

  # --- chaîne de refus -----------------------------------------------------
  # Le journal est limité en débit : un appareil qui boucle ne doit pas remplir la carte SD.
  echo "-A $deny -m limit --limit 2/min --limit-burst 5 -j LOG --log-prefix wg-pi-refus:"
  # REJECT et non DROP : « connexion refusée » tout de suite, au lieu d'une attente de 30 s.
  echo "-A $deny -p tcp -j REJECT --reject-with tcp-reset"
  echo "-A $deny -j REJECT --reject-with icmp-admin-prohibited"

  # --- chaîne « Internet seulement » ---------------------------------------
  # RETURN et non refus : on revient dans la chaîne du groupe, où une règle « maison »,
  # « ressource » ou pair-à-pair plus bas peut encore autoriser cette destination. Un
  # REJECT ici retirerait au groupe des accès qu'il a par ailleurs.
  while read -r net; do
    [[ -n $net ]] || continue
    echo "-A $inet -d $net -m comment --comment wgpi:local -j RETURN"
  done < <(access_local_nets)
  echo "-A $inet -j ACCEPT"

  # --- chaîne d'entrée FORWARD ---------------------------------------------
  # Le retour d'un flux déjà autorisé entre deux appareils du VPN : il entre ET sort par
  # wg0, donc la règle de socle ne le couvre pas (elle porte « ! -i wg0 »). Sans ceci, le
  # sens « aller » casserait la réponse. Avec --ctdir REPLY on n'autorise QUE la réponse,
  # et non une nouvelle connexion en sens inverse.
  if (( ctdir )); then
    echo "-A $fwd -m conntrack --ctstate RELATED,ESTABLISHED --ctdir REPLY -j ACCEPT"
  else
    # xt_conntrack sans --ctdir : on dégrade honnêtement, le sens « aller » devient « deux »
    # pour le pair-à-pair uniquement. wg-pi check le signale.
    echo "-A $fwd -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  fi

  # Un saut par couple (appareil, groupe). Une chaîne de groupe qui ne correspond à rien
  # revient à l'appelante, donc le saut suivant est essayé : l'appartenance à plusieurs
  # groupes cumule naturellement les autorisations.
  while read -r name ip _; do
    [[ -n $name && -n $ip ]] || continue
    while read -r g; do
      [[ -n $g ]] || continue
      echo "-A $fwd -s $ip -m comment --comment wgpi:dev:$name -j $(access_chain_grp "$buf" "$g")"
    done < <(access_device_groups "$name")
  done < <(peers_table)
  echo "-A $fwd -j $deny"

  # --- une chaîne par groupe ----------------------------------------------
  # Les règles sont émises dans l'ordre internet, puis maison et ressources, puis
  # pair-à-pair : le trafic de masse correspond ainsi à la première règle.
  {
    while IFS='|' read -r gid _; do
      [[ -n $gid ]] && echo "$gid"
    done < <(access_rows GROUP)
    echo "$ACCESS_ALL"
  } | while read -r gid; do
    for rank in 1 2 3; do
      while IFS='|' read -r pid pact psrc pdst pproto pports psens _; do
        [[ -n $pid ]] || continue
        [[ $pact == 1 ]] || continue
        [[ ${psrc#grp:} == "$gid" ]] || continue
        : "$psens"   # utilise plus bas, dans la passe « deux sens »
        case $pdst in
          tout|internet) (( rank == 1 )) || continue ;;
          maison|res:*) (( rank == 2 )) || continue ;;
          grp:*) (( rank == 3 )) || continue ;;
          pi) continue ;;   # traité dans INPUT
          *) continue ;;
        esac
        # « Internet seulement » ne saute pas droit sur ACCEPT : il passe par la chaîne qui
        # écarte les réseaux locaux du Pi, et qui RETOURNE ici pour les laisser aux règles
        # suivantes. Toutes les autres destinations nomment déjà leur cible.
        saut=ACCEPT
        [[ $pdst == internet ]] && saut=$(access_chain_inet "$buf")
        while read -r pr; do
          frag=$(access_match_proto "$pr" "$pports")
          while read -r m; do
            [[ -n $m ]] || continue
            echo "-A $(access_chain_grp "$buf" "$gid") $m $frag -m comment --comment wgpi:pol:$pid -j $saut"
          done < <(access_match_dest "$pdst")
        done < <(access_proto_list "$pproto")
      done < <(access_rows POLICY)
    done

    # Sens « deux » : une règle qui autorise A vers le groupe B dans les deux sens doit
    # aussi permettre à B d'initier vers A. On émet donc le miroir dans la chaîne de B.
    # C'est limité aux destinations « groupe », les seules où les deux sens traversent
    # wg0 et sont donc filtrables ici ; access_valid_two_way le fait respecter à la saisie.
    while IFS='|' read -r pid pact psrc pdst pproto pports psens _; do
      [[ -n $pid ]] || continue
      [[ $pact == 1 ]] || continue
      [[ $psens == deux ]] || continue
      [[ ${pdst#grp:} == "$gid" && $pdst == grp:* ]] || continue
      while read -r pr; do
        frag=$(access_match_proto "$pr" "$pports")
        while read -r m; do
          [[ -n $m ]] || continue
          echo "-A $(access_chain_grp "$buf" "$gid") $m $frag -m comment --comment wgpi:pol:$pid:retour -j ACCEPT"
        done < <(access_match_dest "$psrc")
      done < <(access_proto_list "$pproto")
    done < <(access_rows POLICY)
  done

  # --- chaîne INPUT --------------------------------------------------------
  # SSH est accepté inconditionnellement, et EN TÊTE : ce Pi s'administre souvent à
  # travers le VPN lui-même, et une règle fausse ne doit jamais pouvoir enfermer
  # l'utilisateur dehors. Aucune politique ne peut retirer cette ligne.
  echo "-A $inch -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  while read -r m; do
    [[ -n $m ]] || continue
    echo "-A $inch -p tcp --dport $m -m comment --comment wgpi:secours:ssh -j ACCEPT"
  done < <(access_ssh_ports)
  # Le port du VPN et l'ICMP restent toujours joignables : sans eux, plus de tunnel ni de
  # diagnostic possible.
  echo "-A $inch -p udp --dport $WG_PORT -m comment --comment wgpi:secours:vpn -j ACCEPT"
  echo "-A $inch -p icmp -m comment --comment wgpi:secours:ping -j ACCEPT"

  while IFS='|' read -r pid pact psrc pdst pproto pports _ _; do
    [[ -n $pid ]] || continue
    [[ $pact == 1 ]] || continue
    # « tout » inclut le Pi : sinon « accès à tout » serait un mensonge sur le seul point
    # que l'utilisateur vérifie en premier, le panneau web ou SSH.
    [[ $pdst == pi || $pdst == tout ]] || continue
    while read -r pr; do
      frag=$(access_match_proto "$pr" "$pports")
      while read -r name; do
        [[ -n $name ]] || continue
        ip=$(client_ip "$name")
        [[ -n $ip ]] || continue
        echo "-A $inch -s $ip $frag -m comment --comment wgpi:pol:$pid -j ACCEPT"
      done < <(access_group_devices "${psrc#grp:}")
    done < <(access_proto_list "$pproto")
  done < <(access_rows POLICY)

  # JAMAIS d'ACCEPT terminal ici : la chaîne revient, et c'est UFW ou la politique par
  # défaut qui tranche. Un ACCEPT final court-circuiterait UFW et exposerait tous les
  # services du Pi, conteneurs Docker publiés sur 0.0.0.0 compris, à tous les appareils.
  echo "-A $inch -j RETURN"
  return 0
}

# --- lecture de l'état réel, dans le noyau ----------------------------------
# JAMAIS dans un fichier de réglages : un panneau qui annonce « filtrage actif » sur la
# foi d'un fichier mentirait dès qu'un « ufw reload » ou un redémarrage de Docker a effacé
# les chaînes. Tout ce qui est affiché à l'utilisateur vient d'ici.

# Tampon actuellement désigné par le saut dans FORWARD, ou rien.
access_active_buffer() {
  local b
  for b in A B; do
    if iptables -w -C FORWARD -i "$WG_IF" -j "$(access_chain_fwd "$b")" 2>/dev/null; then
      echo "$b"
      return 0
    fi
  done
  return 1
}

access_other_buffer() { if [[ ${1-} == A ]]; then echo B; else echo A; fi; }

# actif | incoherent | inactif. « incoherent » signifie que des chaînes existent mais que
# le chemin n'est pas complet : c'est le cas après qu'un autre outil a touché au pare-feu.
access_kernel_state() {
  local b fwd deny last blanket=0
  if ! b=$(access_active_buffer); then
    echo inactif
    return 0
  fi
  fwd=$(access_chain_fwd "$b")
  deny=$(access_chain_deny "$b")
  last=$(iptables -w -S "$fwd" 2>/dev/null | tail -n1)
  # La chaîne d'entrée doit se terminer par le saut vers le refus : sans lui, tout ce qui
  # n'a pas correspondu retombe dans la politique par défaut, donc passe.
  if [[ $last != *"-j $deny" ]]; then
    echo incoherent
    return 0
  fi
  # Et l'acceptation générale ne doit plus être là, sinon elle court-circuite le moteur.
  iptables -w -C FORWARD -i "$WG_IF" -j ACCEPT 2>/dev/null && blanket=1
  if (( blanket )); then
    echo incoherent
    return 0
  fi
  # Et le saut doit être en PREMIÈRE position. access_jump_first existait, avec le bon
  # commentaire, et n'était appelée par RIEN d'autre qu'un test : la chaîne pouvait être
  # reléguée derrière les règles que le démon Docker réinstalle à chaque redémarrage, et
  # un paquet du VPN vers un port publié d'un conteneur était accepté dans la chaîne
  # DOCKER sans jamais atteindre le moteur. Tout l'affichage restait vert, parce que
  # « iptables -C » réussit encore : la chaîne EST là, elle n'est simplement plus lue.
  access_jump_first || { echo incoherent; return 0; }
  echo actif
  return 0
}

# Le saut est-il en PREMIÈRE position de FORWARD ? Docker, en redémarrant, insère ses
# propres règles en tête : la chaîne existe toujours mais n'est plus consultée en premier.
# « iptables -C » réussirait quand même, d'où cette vérification de position.
access_jump_first() {
  local b first
  b=$(access_active_buffer) || return 1
  first=$(iptables -w -S FORWARD 2>/dev/null | awk 'NR == 2 { print; exit }')
  [[ $first == *"-j $(access_chain_fwd "$b")" ]]
}

# --- sonde des fonctions du noyau -------------------------------------------
# « --ctdir » est sondé dans une chaîne jetable qu'aucun saut ne désigne : aucun paquet ne
# la traverse, donc aucun effet sur le trafic. Le résultat est mis en cache par version de
# noyau, pour que la sonde soit refaite après une mise à jour du noyau.
access_ctdir_supported() {
  local cache rc=1
  cache="/run/wg-pi-ctdir-$(uname -r 2>/dev/null)"
  if [[ -r $cache ]]; then
    [[ $(cat "$cache" 2>/dev/null) == 1 ]]
    return
  fi
  if iptables -w -N WGPI-PROBE 2>/dev/null; then
    if iptables -w -A WGPI-PROBE -m conntrack --ctstate ESTABLISHED --ctdir REPLY -j ACCEPT 2>/dev/null; then
      rc=0
    fi
    iptables -w -F WGPI-PROBE 2>/dev/null
    iptables -w -X WGPI-PROBE 2>/dev/null
  fi
  echo $(( 1 - rc )) > "$cache" 2>/dev/null
  return $rc
}

# --- instantané et annulation automatique -----------------------------------
# L'instantané est pris AVANT la première écriture, jamais au début de l'application :
# sinon il capturerait un état déjà abîmé.
access_snapshot() {
  install -d -m 700 "$(dirname "$ACCESS_SNAP")" 2>/dev/null
  iptables-save > "$ACCESS_SNAP" 2>/dev/null && [[ -s $ACCESS_SNAP ]]
}

access_rollback_now() {
  [[ -s $ACCESS_SNAP ]] || return 1
  iptables-restore < "$ACCESS_SNAP" 2>>"$LOG_FILE"
}

# Arme le retour en arrière automatique. Seule une confirmation humaine le désarme :
# « --boot » et « --no-confirm » ne valident rien, et au démarrage ils RÉARMENT, parce que
# le minuteur transitoire ne survit pas au redémarrage et que le réflexe de quelqu'un qui
# vient de se couper l'accès est justement de redémarrer.
access_arm_rollback() {
  local delay=${1:-120}
  command -v systemd-run >/dev/null 2>&1 || return 1
  systemctl stop "$ACCESS_ROLLBACK_UNIT.timer" >/dev/null 2>&1
  systemd-run --quiet --collect --unit="$ACCESS_ROLLBACK_UNIT" --on-active="$delay" \
    "$BIN_PATH" access-rollback >/dev/null 2>&1
}

access_rollback_armed() {
  systemctl is-active --quiet "$ACCESS_ROLLBACK_UNIT.timer" 2>/dev/null
}

access_disarm_rollback() {
  systemctl stop "$ACCESS_ROLLBACK_UNIT.timer" >/dev/null 2>&1
  systemctl stop "$ACCESS_ROLLBACK_UNIT.service" >/dev/null 2>&1
  rm -f "$ACCESS_SNAP"
  return 0
}

# --- construction et démontage des chaînes ----------------------------------
# Chaînes d'un tampon réellement présentes dans le noyau.
access_buffer_chains() {   # <tampon>
  iptables -w -S 2>/dev/null |
    awk -v suf="-$1" '$1 == "-N" && $2 ~ ("^WGPI-.*" suf "$") { print $2 }'
}

# Vide puis supprime les chaînes d'un tampon. « -X » échoue tant qu'un saut désigne encore
# la chaîne : c'est exactement la protection voulue, on ignore donc l'échec plutôt que de
# forcer. Une chaîne vide mais encore désignée tuerait SSH et le panneau.
access_teardown() {   # <tampon>
  local c
  while read -r c; do
    [[ -n $c ]] && iptables -w -F "$c" 2>/dev/null
  done < <(access_buffer_chains "$1")
  while read -r c; do
    [[ -n $c ]] && iptables -w -X "$c" 2>/dev/null
  done < <(access_buffer_chains "$1")
  return 0
}

# Exécute un plan. Le plan garantit qu'aucun argument ne contient d'espace : le découpage
# par mots est donc sûr, et c'est ce qui permet de se passer de tout quoting ici.
access_run_plan() {
  local line rc=0
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    # shellcheck disable=SC2086
    if ! iptables -w $line 2>>"$LOG_FILE"; then
      fail "Règle refusée par le noyau : iptables $line"
      rc=1
      break
    fi
  done
  return $rc
}

# --- bascule ----------------------------------------------------------------
# Le nouveau saut est inséré DEVANT l'ancien, puis l'ancien est retiré : il n'y a jamais
# d'instant où aucune règle ne s'applique. L'acceptation générale du trafic venant du VPN
# est retirée en dernier, et en boucle, parce qu'un rechargement antérieur a pu la poser
# plusieurs fois.
# Le moteur d'accès ne filtre que l'IPv4. Laisser passer l'IPv6 rendrait ses règles
# contournables : deux appareils se joindraient par leur adresse IPv6 du tunnel sans que
# rien ne l'examine. Ces deux fonctions doublent celles du pare-feu généré, parce que la
# bascule À CHAUD ne repasse pas par base_up — c'est ici que l'acceptation générale IPv4
# est retirée, et c'est donc ici que l'IPv6 doit être coupée.
access_v6_block_add() {
  (( IPV6_ON )) || return 0
  command -v ip6tables >/dev/null 2>&1 || return 0
  local d
  for d in -i -o; do
    ip6tables -w -C FORWARD "$d" "$WG_IF" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null ||
      ip6tables -w -I FORWARD 1 "$d" "$WG_IF" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null || true
  done
  return 0
}

# Retrait INCONDITIONNEL, sans regarder IPV6_ON : la pose dépend de l'état du tunnel, le
# retrait non. Sans cela la coupure survivrait à une désinstallation faite pendant que le
# filtrage était actif, et couperait l'IPv6 d'un Pi qui n'a plus de VPN du tout.
access_v6_block_del() {
  command -v ip6tables >/dev/null 2>&1 || return 0
  local d i
  for d in -i -o; do
    i=0
    while (( i < 10 )) && ip6tables -w -D FORWARD "$d" "$WG_IF" -j REJECT --reject-with icmp6-adm-prohibited 2>/dev/null; do
      i=$(( i + 1 ))
    done
  done
  return 0
}

access_switch() {   # <nouveau tampon> [ancien tampon]
  local new=$1 old=${2-} i
  iptables -w -I FORWARD 1 -i "$WG_IF" -j "$(access_chain_fwd "$new")" || return 1
  iptables -w -I INPUT 1 -i "$WG_IF" -j "$(access_chain_in "$new")" || return 1
  # Retirée en boucle, parce qu'un rechargement antérieur a pu la poser plusieurs fois,
  # mais BORNÉE : une boucle qui ne s'arrête que sur l'échec d'une commande externe est une
  # boucle infinie en puissance, et celle-ci tournerait dans du code de pare-feu.
  i=0
  while (( i < 10 )) && iptables -w -D FORWARD -i "$WG_IF" -j ACCEPT 2>/dev/null; do
    i=$(( i + 1 ))
  done
  access_v6_block_add
  if [[ -n $old && $old != "$new" ]]; then
    iptables -w -D FORWARD -i "$WG_IF" -j "$(access_chain_fwd "$old")" 2>/dev/null
    iptables -w -D INPUT -i "$WG_IF" -j "$(access_chain_in "$old")" 2>/dev/null
    access_teardown "$old"
  fi
  return 0
}

# Retire tout : les sauts, les chaînes des deux tampons, et remet l'acceptation générale.
access_unswitch() {
  local b
  for b in A B; do
    iptables -w -D FORWARD -i "$WG_IF" -j "$(access_chain_fwd "$b")" 2>/dev/null
    iptables -w -D INPUT -i "$WG_IF" -j "$(access_chain_in "$b")" 2>/dev/null
  done
  access_v6_block_del
  iptables -w -C FORWARD -i "$WG_IF" -j ACCEPT 2>/dev/null ||
    iptables -w -I FORWARD 1 -i "$WG_IF" -j ACCEPT
  # L'IPv6 aussi. base_up pose les DEUX acceptations hors filtrage ; ce chemin de sortie à
  # chaud retirait bien la coupure IPv6 mais ne reposait que l'IPv4. Sur un Pi à IPv6
  # publique derrière UFW, « access off » annonçait « tous vos appareils peuvent à nouveau
  # tout joindre » et l'IPv6 du VPN restait muette jusqu'au prochain redémarrage du tunnel.
  if (( IPV6_NAT )); then
    ip6tables -w -C FORWARD -i "$WG_IF" -j ACCEPT 2>/dev/null ||
      ip6tables -w -I FORWARD 1 -i "$WG_IF" -j ACCEPT 2>/dev/null || true
  fi
  for b in A B; do
    access_teardown "$b"
  done
  return 0
}

# --- application ------------------------------------------------------------
# cmd_access_apply [--boot] [--remove] : construit le jeu de règles dans le tampon
# inactif, vérifie qu'il est accepté par le noyau, puis bascule. Un échec en cours de
# construction n'a aucun effet sur le trafic, puisque aucun saut ne désigne encore ces
# chaînes.
cmd_access_apply() {
  load_settings
  local a boot=0 remove=0 sans_filet=0 modifie=0 ctdir=1 cur new filet=1
  for a in "$@"; do
    case $a in
      --boot)        boot=1 ;;
      --remove)      remove=1 ;;
      --sans-filet)  sans_filet=1 ;;
      --modifie)     modifie=1 ;;
      *) die "Option inconnue : $a" ;;
    esac
  done
  [[ -n ${WGPI_LOCKED:-} ]] || take_lock

  if (( remove )); then
    access_unswitch
    access_disarm_rollback
    return 0
  fi

  [[ $(access_mode) == filtre ]] || { access_unswitch; return 0; }

  # Sans aucune règle, appliquer le filtrage couperait tout : le moteur n'autorise que
  # ce qui est écrit. « access on » refuse déjà ce cas, mais il n'est pas le seul
  # chemin — le panneau web réapplique après chaque écriture, et supprimer la dernière
  # règle arrivait donc ici sans garde-fou, coupant tous les appareils d'un coup.
  if [[ $(access_policy_count) -eq 0 ]]; then
    die "Aucune règle enregistrée : appliquer le filtrage couperait tous vos appareils.
Posez une règle, ou coupez le filtrage : sudo wg-pi access off"
  fi

  # Le garde-fou SSH n'a de valeur que si l'on connaît le bon port. Dans le doute, on
  # refuse de filtrer : poser un secours sur le mauvais port est pire que ne pas filtrer.
  access_ssh_known || die "Port SSH indéterminable : le filtrage n'est pas appliqué (sécurité). Vérifiez /etc/ssh/sshd_config."

  access_ctdir_supported || ctdir=0

  cur=$(access_active_buffer) || cur=""
  new=$(access_other_buffer "${cur:-B}")

  # Construction à froid dans le tampon inactif.
  access_teardown "$new"
  if ! access_rules_plan "$new" "$ctdir" | access_run_plan; then
    access_teardown "$new"
    die "Les règles ont été refusées par le noyau : rien n'a été changé. Détails : $LOG_FILE"
  fi

  # L'instantané est pris maintenant : juste avant la première écriture qui touche au
  # trafic, et donc sur un état encore sain.
  access_snapshot || filet=0

  # Au démarrage, le minuteur n'est réarmé que si la configuration n'a JAMAIS été
  # confirmée. Sinon le filtrage se désactiverait tout seul après chaque redémarrage passé
  # inaperçu plus de deux minutes — un filet de sécurité qui se referme sur l'utilisateur
  # n'en est pas un.
  #
  # Attention : on saute seulement l'ARMEMENT, jamais la bascule qui suit. Sortir ici
  # laisserait les chaînes construites mais aucun saut pour y mener, donc un filtrage
  # annoncé et inexistant.
  # Une modification efface la validation : la configuration appliquée n'est plus celle
  # qu'un humain avait approuvée, et le filet doit jouer pour la NOUVELLE.
  (( modifie )) && access_set_confirmed 0

  if access_confirmed; then
    # Configuration déjà validée par un humain ET inchangée : pas de minuteur. Le cas
    # visé est la réapplication à l'identique, après qu'un « ufw reload » ou un
    # redémarrage de Docker a effacé les chaînes — redemander une confirmation pour
    # un jeu de règles qui tournait déjà serait du bruit, et personne n'y répondrait.
    :
  elif (( sans_filet )); then
    warn "Aucune annulation automatique : vous avez demandé à passer outre."
  elif (( ! filet )); then
    # Sans instantané, le minuteur n'aurait RIEN à restaurer. L'armer quand même
    # donnerait un filet qui n'existe pas, et « access-rollback » affirmerait plus tard
    # une restauration qui n'a pas eu lieu. Mieux vaut refuser que mentir.
    if (( boot )); then
      warn "Instantané du pare-feu impossible : aucune annulation automatique disponible."
    else
      access_teardown "$new"
      die "Instantané du pare-feu impossible : le retour en arrière ne peut pas être garanti,
le filtrage n'est donc pas appliqué.
Pour forcer malgré tout, en acceptant le risque de perdre l'accès : sudo wg-pi access on --sans-filet"
    fi
  elif ! access_arm_rollback 120; then
    if (( boot )); then
      warn "Minuteur d'annulation indisponible : les règles de secours SSH restent le seul filet."
    else
      access_teardown "$new"
      die "Impossible d'armer l'annulation automatique (systemd-run). Filtrage non appliqué.
Pour forcer malgré tout, en acceptant le risque de perdre l'accès : sudo wg-pi access on --sans-filet"
    fi
  else
    # INVARIANT : un minuteur armé implique une configuration non confirmée. Sans lui,
    # « confirme » pouvait rester vrai alors qu'une annulation était en vol : le panneau
    # web n'affichait pas son bandeau, personne ne confirmait, et deux minutes plus tard
    # tout le cloisonnement tombait — pour une simple modification de règle.
    access_set_confirmed 0
  fi

  if ! access_switch "$new" "$cur"; then
    access_rollback_now
    access_teardown "$new"
    die "Bascule impossible : l'état précédent a été restauré."
  fi
  return 0
}

# Appelé par le minuteur : remet l'état d'avant si personne n'a confirmé.
cmd_access_rollback() {
  load_settings
  [[ -s $ACCESS_SNAP ]] || return 0
  warn "Aucune confirmation reçue : retour à l'état précédent du pare-feu."
  access_rollback_now
  # Le mode repasse à ouvert, sinon le prochain démarrage réappliquerait les règles qui
  # viennent justement de couper l'accès.
  access_cat | access_set_mode_line ouvert | access_save
  access_set_confirmed 0
  # L'instantané pris au démarrage ne contient PAS l'acceptation générale du trafic du VPN,
  # puisque le pare-feu l'avait omise en mode filtré. Le restaurer seul laisserait donc un
  # tunnel qui monte et un accès mort là où la politique par défaut de FORWARD est DROP,
  # c'est-à-dire dès que Docker ou UFW est présent. On repasse explicitement par le
  # démontage, qui garantit son retour.
  access_unswitch
  rm -f "$ACCESS_SNAP"
  return 0
}

# La confirmation est persistée dans un fichier, et non en mémoire : sans cela, le minuteur
# d'annulation serait réarmé à CHAQUE démarrage du Pi, et le filtrage se désactiverait tout
# seul dès qu'un redémarrage passerait inaperçu plus de deux minutes. Le fichier vit dans
# STATE_DIR, donc il est inclus dans les sauvegardes.
access_confirmed() { [[ -f $ACCESS_CONFIRMED ]]; }
access_set_confirmed() {
  if [[ ${1:-0} == 1 ]]; then
    install -d -m 700 "$STATE_DIR" 2>/dev/null
    : > "$ACCESS_CONFIRMED" && chmod 600 "$ACCESS_CONFIRMED"
  else
    rm -f "$ACCESS_CONFIRMED"
  fi
  return 0
}

# Une règle « Internet seulement » exclut le réseau de la maison, donc aussi la box. Si le
# DNS des appareils EST la box — c'est le choix proposé par défaut à l'installation — plus
# aucun nom ne se résout : l'utilisateur a « Internet » et croit que rien ne marche. On le
# prévient avant d'appliquer, avec la commande exacte qui répare.
# Une règle couvre-t-elle le DNS ? Il lui faut l'UDP — c'est par là que passe l'immense
# majorité des résolutions — et le port 53. « any » couvre tous les protocoles, et une
# liste de ports vide couvre tous les ports.
#
# Sans ce contrôle, une règle « maison » restreinte au port 445 comptait comme couverture
# du DNS : l'avertissement se taisait sur une configuration où aucun nom ne se résout.
access_dns_port_ok() {   # <protocole> <ports>
  local pr=${1-} po=${2-} item lo hi
  case $pr in
    any|udp|tcpudp) ;;
    *) return 1 ;;
  esac
  [[ -z $po ]] && return 0
  for item in ${po//,/ }; do
    [[ $item == 53 ]] && return 0
    if [[ $item =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
      lo=${BASH_REMATCH[1]} hi=${BASH_REMATCH[2]}
      (( 10#$lo <= 53 && 53 <= 10#$hi )) && return 0
    fi
  done
  return 1
}

# L'adresse du DNS que « Internet seulement » rendrait injoignable, ou rien.
#
# Trois corrections tiennent ici. (1) Le périmètre : on cherchait le DNS dans LAN_NET
# seul, alors que la chaîne WGPI-INET écarte désormais TOUS les réseaux locaux du Pi — un
# Pi-hole en conteneur, sur un pont Docker, devenait donc injoignable sans un mot. (2) Le
# Pi lui-même : quand le résolveur tourne sur le Pi (CLIENT_DNS = LAN_IP, ce que
# l'installation propose), le paquet passe par INPUT et non par FORWARD, donc il arrive
# toujours — avertir était faux, et le remède dicté posait une règle dans une chaîne où un
# tel paquet ne passe jamais.
access_dns_a_surveiller() {
  local dns net
  for dns in ${CLIENT_DNS//,/ }; do
    dns=${dns// /}
    is_ipv4 "$dns" || continue
    # Une adresse du Pi : joignable par INPUT, quelles que soient les règles de FORWARD.
    [[ -n ${LAN_IP:-} && $dns == "$LAN_IP" ]] && continue
    [[ $dns == 127.* ]] && continue
    while read -r net; do
      [[ -n $net ]] || continue
      if cidr_overlap "$dns/32" "$net"; then printf '%s' "$dns"; return 0; fi
    done < <(access_local_nets)
  done
  return 0
}

# Les APPAREILS qui ont Internet et ne peuvent pas joindre leur DNS. Une ligne « nom|dns ».
#
# Par appareil, et non par groupe : le moteur pose un saut par couple (appareil, groupe)
# et les chaînes CUMULENT les autorisations. Le garde-fou voisin le sait et l'écrit — « un
# seul groupe avec Internet suffit » — celui-ci jugeait chaque groupe seul. Comme tout
# appareil appartient toujours à « tous », il suffisait que la couverture DNS soit posée
# sur un groupe et Internet sur un autre pour que l'avertissement soit FAUX, et
# « access check » sortait alors en erreur sur une configuration qui marche. Le projet se
# donne la règle contraire deux fois par écrit : « un avertissement faux finit par ne plus
# être lu du tout ».
access_dns_blocked_devices() {
  local dns name g a_internet couvert d pr po cible
  dns=$(access_dns_a_surveiller)
  [[ -n $dns ]] || return 0

  while read -r name _; do
    [[ -n $name ]] || continue
    a_internet=0 couvert=0
    while read -r g; do
      [[ -n $g ]] || continue
      while IFS='|' read -r d pr po; do
        [[ $d == internet ]] && a_internet=1
        access_dns_port_ok "$pr" "$po" || continue
        case $d in
          tout|maison) couvert=1 ;;
          res:*)
            # access_res_target rend « a.b.c.d » OU « a.b.c.d/N » : ajouter « /32 » sans
            # regarder faisait échouer la comparaison sur toute ressource RÉSEAU, et une
            # ressource qui couvre pourtant le DNS ne comptait pas.
            cible=$(access_res_target "${d#res:}")
            [[ -n $cible ]] || continue
            [[ $cible == */* ]] || cible="$cible/32"
            access_valid_target "$cible" || continue
            cidr_overlap "$dns/32" "$cible" && couvert=1
            ;;
        esac
      done < <(access_rows POLICY |
                 awk -F'|' -v OFS='|' -v g="grp:$g" '$2 == 1 && $3 == g { print $4, $5, $6 }')
    done < <(access_device_groups "$name")
    (( a_internet && ! couvert )) && printf '%s|%s\n' "$name" "$dns"
  done < <(peers_table)
  return 0
}


access_dns_warn() {
  local name dns noms="" dernier="" n=0
  while IFS='|' read -r name dns; do
    [[ -n $name ]] || continue
    n=$(( n + 1 ))
    dernier=$dns
    (( n <= 4 )) && noms="$noms « $name »"
  done < <(access_dns_blocked_devices)
  (( n == 0 )) && return 0
  warn "Attention au DNS : « Internet seulement » exclut aussi votre box."
  txt "  $noms$( (( n > 4 )) && printf ' et %s autre(s)' "$(( n - 4 ))" ) ont Internet mais ne" \
      "   peuvent pas joindre leur DNS ($dernier) : aucun nom de site ne s'y résoudra." \
      "   Pour le réparer :" \
      "     ${BOLD}sudo wg-pi resource add dns $dernier --libelle=\"Le DNS de la box\"${RESET}" \
      "     ${BOLD}sudo wg-pi access allow $ACCESS_ALL res:dns --proto=udp --ports=53${RESET}" \
      "     ${BOLD}sudo wg-pi access allow $ACCESS_ALL res:dns --proto=tcp --ports=53${RESET}"
  # Le remède porte sur « tous », qui contient TOUJOURS tout le monde : la commande donnée
  # ne peut donc pas tomber à côté, quels que soient les groupes de l'appareil bloqué.
  return 1
}

# Le même, sans jamais devenir un code d'erreur. C'est ce qu'appellent les chemins
# d'ÉCRITURE : le garde-fou n'avait que trois appelants — « check », « access check » et
# « access on » — et aucun chemin d'écriture. Or le panneau web n'apprend un avertissement
# que par les lignes « ⚠ » de la commande qu'il vient de lancer : poser la règle piège
# depuis le navigateur coupait donc toute résolution de noms sans un mot, alors que la
# docstring du panneau promet exactement l'inverse.
access_dns_note() { access_dns_warn || true; }

# Un appareil qui envoie TOUT son trafic dans le tunnel alors qu'aucun de ses groupes
# n'autorise Internet. Le symptôme est le plus déroutant qui soit : les noms de sites se
# résolvent — le DNS de la box est dans le réseau de la maison, donc autorisé — et aucune
# page ne charge. L'utilisateur conclut que « le VPN est cassé ».
#
# Le garde-fou DNS voisin ne voit pas ce cas : il ne s'intéresse qu'aux groupes ayant DÉJÀ
# une règle Internet. Un groupe qui n'en a aucune passe donc sous son radar, et c'est
# précisément la configuration qui casse.
access_route_blocked_devices() {   # écrit : <appareil>|<groupes cités>
  local name ip pub state g labels has
  # En mode ouvert rien ne filtre : l'appareil a réellement Internet, avertir serait faux.
  [[ $(access_mode) == filtre ]] || return 0
  while read -r name ip pub state; do
    [[ -n $name ]] || continue
    [[ $state == off ]] && continue          # un appareil coupé ne se connecte pas : du bruit
    [[ $(client_route_mode "$name") == full ]] || continue
    has=0 labels=""
    # Les appartenances CUMULENT les autorisations : un seul groupe avec Internet suffit.
    while read -r g; do
      [[ -n $g ]] || continue
      access_group_has_internet "$g" && { has=1; break; }
      labels+="${labels:+, }« $(access_group_label "$g") »"
    done < <(access_device_groups "$name")
    (( has )) && continue
    printf '%s|%s\n' "$name" "$labels"
  done < <(peers_table)
  return 0
}

# UNE SEULE ligne « ⚠ », et elle porte les noms. Le panneau web ne remonte que les lignes
# commençant par ce signe, les joint par une espace et tronque à 400 caractères : un
# avertissement par appareil donnerait un pavé collé et coupé au milieu d'un nom.
# Rend NON NUL quand il a quelque chose à dire, comme access_dns_warn.
# Avertit SANS jamais devenir le code de retour de l'appelant.
#
# En dernière instruction d'une branche de « case », un code non nul se propage à la
# commande entière. Le panneau web, qui se fie à ce code, prend alors un succès pour une
# erreur : message de réussite affiché dans le bandeau rouge, fenêtre qui reste ouverte, et
# surtout pare-feu jamais appliqué. Ce piège a déjà coûté une version ; toutes les écritures
# passent donc par ici, et jamais par access_route_warn directement.
access_route_note() { access_route_warn || true; }

access_route_warn() {
  local name labels n=0 noms=""
  while IFS='|' read -r name labels; do
    [[ -n $name ]] || continue
    n=$(( n + 1 ))
    (( n <= 3 )) && noms+="${noms:+, }« $name »"
    txt "   « $name » envoie tout son trafic par la maison, mais ${labels:-aucun de ses groupes} n'autorise pas Internet." \
        "   Les noms de sites se résoudront et aucune page ne chargera. Deux réparations :" \
        "     ${BOLD}sudo wg-pi access allow <groupe> tout${RESET}   ouvrir Internet à son groupe" \
        "     ou recréer l'appareil en « réseau maison », puis réimporter sa configuration"
  done < <(access_route_blocked_devices)
  if (( n )); then
    warn "Sans Internet malgré « tout le trafic » : $noms$( (( n > 3 )) && printf ' et %s autre(s)' "$(( n - 3 ))" )."
  fi
  (( n == 0 ))
}

# --- activation et désactivation --------------------------------------------
# Nombre de règles enregistrées et actives.
access_policy_count() { access_rows POLICY | awk -F'|' '$2 == 1' | grep -c . || true; }

cmd_access_on() {
  local a sans_filet=0
  for a in "$@"; do
    case $a in
      --sans-filet) sans_filet=1 ;;
      *) die "Option inconnue : $a" ;;
    esac
  done
  take_lock
  if [[ $(access_mode) == filtre ]]; then
    local etat
    etat=$(access_kernel_state)
    if [[ $etat == actif ]]; then
      info "Le filtrage est déjà actif."
      return 0
    fi
    # Le filtrage est demandé mais absent du pare-feu. C'est le cas après qu'un autre outil
    # a effacé les chaînes : un « ufw reload », un redémarrage de Docker. Il faut
    # RÉAPPLIQUER, et surtout pas sortir en annonçant que tout va bien — c'est la commande
    # que le dépannage conseille dans cette situation précise.
    warn "Le filtrage est demandé mais n'est pas appliqué (état lu dans le noyau : $etat)."
    info "Réapplication des règles…"
    local WGPI_LOCKED=1
    # Dans un SOUS-SHELL : cmd_access_apply signale chacun de ses six échecs par « die »,
    # et « die » fait « exit 1 ». Appelée directement, elle tuait donc le processus entier,
    # et tout ce qui suit un échec — ici le « return 1 », plus bas la remise du mode à
    # « ouvert » — n'était jamais exécuté.
    ( cmd_access_apply ) || return 1
    ok "${BOLD}Filtrage réappliqué.${RESET} État lu dans le noyau : $(access_kernel_state)."
    return 0
  fi

  # Sans aucune règle, activer le filtrage couperait tout : le moteur n'autorise que ce
  # qui est écrit. On refuse plutôt que de produire un VPN muet.
  if [[ $(access_policy_count) -eq 0 ]]; then
    fail "Aucune règle enregistrée : activer le filtrage couperait tous vos appareils."
    txt "" "Posez d'abord une base large, que vous resserrerez ensuite :" \
        "  ${BOLD}sudo wg-pi access allow tous internet${RESET}" \
        "  ${BOLD}sudo wg-pi access allow tous maison${RESET}" \
        "  ${BOLD}sudo wg-pi access allow tous pi${RESET}" ""
    return 1
  fi

  # L'IPv6 du tunnel n'est pas filtrée par ce moteur. Si elle est routée vers Internet,
  # une règle du type « invités : Internet seulement » serait contournable en IPv6 : la
  # promesse serait fausse, et une promesse de cloisonnement fausse est pire que pas de
  # cloisonnement du tout.
  # Le moteur ne filtre que l'IPv4. Plutôt que de refuser — ce qui rendait le
  # cloisonnement inaccessible à tout Pi ayant une IPv6 publique — on coupe l'IPv6 du
  # tunnel pendant le filtrage : les règles redeviennent incontournables, au prix de
  # l'IPv6 à travers le VPN. C'est annoncé, et c'est réversible en coupant le filtrage.
  if (( IPV6_ON )); then
    warn "L'IPv6 ne traversera pas le VPN tant que le filtrage est actif."
    txt "   Le moteur d'accès ne sait filtrer que l'IPv4. La laisser passer rendrait vos" \
        "   règles contournables : deux appareils se joindraient par leur adresse IPv6." \
        "   Tout l'IPv4 continue de fonctionner, et « sudo wg-pi access off » rétablit l'IPv6." ""
  fi

  # Le pare-feu doit être de la génération qui sait omettre l'acceptation générale.
  fw_sync || die "Le pare-feu n'a pas pu être mis à jour : filtrage non activé."

  # Toute activation repart d'une configuration NON confirmée : le filet de sécurité doit
  # jouer pour la nouvelle configuration, pas hériter d'une confirmation ancienne.
  access_set_confirmed 0
  access_cat | access_set_mode_line filtre | access_save || die "Écriture de $ACCESS_FILE impossible."

  # Avertissement sur le DNS avant d'appliquer : une fois le filtrage en place, l'utilisateur
  # verrait « Internet » marcher et tous les noms de sites échouer, sans comprendre pourquoi.
  access_dns_warn || echo
  access_route_warn || echo

  local -a opts=()
  if (( sans_filet )); then
    warn "Activation sans annulation automatique, à votre demande."
    opts+=(--sans-filet)
  fi
  # Dans un SOUS-SHELL : cmd_access_apply signale chacun de ses six echecs par « die », et
  # « die » fait « exit 1 ». Appelee directement, elle tuait le processus entier — ce
  # rattrapage n etait JAMAIS execute, le fichier restait sur « MODE|filtre », et le
  # filtrage s activait tout seul au montage suivant du tunnel alors que l utilisateur
  # venait de lire « le filtrage n est donc pas applique ».
  # WGPI_LOCKED dans le sous-shell : le verrou est deja tenu PAR CE PROCESSUS. Sans lui,
  # cmd_access_apply refait « exec 9> » puis « flock -n », cree une nouvelle description du
  # meme fichier, echoue, et annonce « wg-pi est deja en cours d execution dans un autre
  # terminal » — contre lui-meme. C est le piege que le commentaire de cmd_update decrit.
  if ! ( WGPI_LOCKED=1 cmd_access_apply "${opts[@]+"${opts[@]}"}" ); then
    access_cat | access_set_mode_line ouvert | access_save
    warn "Le mode est remis à « ouvert » : rien ne sera réappliqué au prochain démarrage."
    return 1
  fi

  echo
  ok "${BOLD}Filtrage actif.${RESET} État lu dans le noyau : $(access_kernel_state)."
  if access_rollback_armed; then
    warn "${BOLD}Vérifiez tout de suite que vos appareils fonctionnent encore.${RESET}"
    txt_confirm
  else
    txt "   Aucune annulation automatique n'est armée : vérifiez vos appareils, et en cas" \
        "   de problème lancez ${BOLD}sudo wg-pi access off${RESET}."
  fi
  echo
  return 0
}

txt_confirm() {
  txt "   Sans confirmation de votre part, tout revient à l'état précédent dans 2 minutes." \
      "   Si tout va bien : ${BOLD}sudo wg-pi access confirm${RESET}" \
      "   Si quelque chose ne va plus : ${BOLD}sudo wg-pi access off${RESET} (ou attendez)."
}

# Applique le pare-feu après une écriture de la CLI. À appeler à la fin de TOUTE commande
# qui change le jeu de règles effectif : access allow/set/rm, group rm/join/leave/set,
# resource add/rm.
#
# La CLI écrivait sans jamais appliquer : seul le panneau web rappelait « access-apply »
# après chaque mutation. Avec le filtrage actif, « access rm » annonçait donc « supprimée »
# et l'accès restait OUVERT dans le noyau jusqu'au prochain montage du tunnel. Pire, les
# identifiants de règles sont réemployés : après une suppression suivie d'un ajout, le noyau
# appliquait un « p1 » qui désignait désormais un tout autre accès. Et « access check »,
# qui comparait le fichier à lui-même, confirmait que tout était cohérent.
#
# « --modifie » comme le panneau, et pour la même raison : le jeu de règles appliqué n'est
# plus celui qu'un humain a approuvé, donc le filet doit jouer pour le NOUVEAU. D'où la
# demande de confirmation, la même que celle d'« access on ».
#
# « --deja-valide » fait l'inverse : il applique SANS effacer la validation humaine, donc
# sans armer d'annulation et sans rien redemander. À réserver aux changements qui ne
# touchent pas à ce que les appareils DÉJÀ en place peuvent joindre : ajouter, retirer,
# renommer, couper ou rétablir un appareil. Sans cette distinction, un simple « wg-pi add »
# désarmait la confirmation — et l'administrateur qui refermait son portable sans répondre
# voyait, deux minutes plus tard, TOUT son cloisonnement retomber en mode ouvert.
#
# Sans tunnel, rien à faire : c'est son prochain montage qui posera les règles.
access_apply_apres_ecriture() {
  # Le panneau web applique LUI-MÊME, une seule fois pour tout un lot d'écritures, et sa
  # docstring explique pourquoi : « le second instantané ne contiendrait plus l'état
  # d'avant, mais l'état intermédiaire — le filet de sécurité ne ramènerait plus là où l'on
  # croit ». Depuis que la CLI applique après chaque écriture, une règle posée depuis le
  # navigateur était appliquée deux fois (trois pour un lot de deux), et l'instantané de
  # secours était pris APRÈS que la règle était déjà en vigueur. Le panneau pose donc cette
  # variable, et garde la main.
  [[ -n ${WGPI_SANS_APPLY:-} ]] && return 0
  [[ $(access_mode) == filtre ]] || return 0
  wg_running || return 0
  local -a opts=(--modifie)
  [[ ${1-} == --deja-valide ]] && opts=()
  # Le verrou est déjà tenu par la commande d'écriture. « local » le signale à
  # cmd_access_apply, qui ne le reprend donc pas : son « exec 9> » relâcherait et
  # reprendrait le même verrou, pour rien.
  local WGPI_LOCKED=1
  echo
  cmd_access_apply "${opts[@]+"${opts[@]}"}" || return 1
  ok "Pare-feu réappliqué. État lu dans le noyau : $(access_kernel_state)."
  if access_rollback_armed; then
    warn "${BOLD}Vérifiez tout de suite que vos appareils fonctionnent encore.${RESET}"
    txt_confirm
  fi
  return 0
}

cmd_access_off() {
  take_lock
  access_cat | access_set_mode_line ouvert | access_save || die "Écriture de $ACCESS_FILE impossible."
  access_set_confirmed 0
  local WGPI_LOCKED=1
  cmd_access_apply --remove
  ok "Filtrage désactivé : tous vos appareils peuvent à nouveau tout joindre."
  txt "   Vos groupes et vos règles sont conservés : ${BOLD}sudo wg-pi access on${RESET} les réappliquera."
  echo
  return 0
}

cmd_access_confirm() {
  take_lock
  if ! access_rollback_armed && [[ ! -s $ACCESS_SNAP ]]; then
    # Aucune annulation en vol. Si le filtrage tourne pourtant sans être marqué comme
    # confirmé, c'est l'état enregistré qui est en retard sur la réalité : on le remet
    # d'aplomb. Sans cela, le bandeau du panneau web resterait affiché indéfiniment et
    # son bouton ne pourrait rien y changer.
    if [[ $(access_mode) == filtre ]] && ! access_confirmed; then
      access_set_confirmed 1
      ok "Configuration confirmée : aucune annulation n'était en attente."
      return 0
    fi
    info "Rien à confirmer : aucune annulation n'est en attente."
    return 0
  fi
  access_disarm_rollback
  access_set_confirmed 1
  ok "Configuration confirmée : elle ne sera plus annulée automatiquement, redémarrages compris."
  echo
  return 0
}

# Essai à blanc. Les règles sont réellement posées dans le tampon inactif, qu'aucun saut
# ne désigne : aucun paquet ne les traverse, et c'est le seul moyen fiable de détecter un
# module de noyau manquant. Puis tout est démonté.
cmd_access_plan() {
  load_settings
  local ctdir=1 buf plan rc=0
  title "Essai à blanc des règles d'accès"

  if [[ $(access_policy_count) -eq 0 ]]; then
    warn "Aucune règle active : le filtrage refuserait tout."
    echo
  fi

  if command -v iptables >/dev/null 2>&1 && [[ $(id -u) == 0 ]]; then
    access_ctdir_supported || { ctdir=0; warn "Ce noyau ne connaît pas « --ctdir » : le sens « aller » sera dégradé en « deux » pour le pair-à-pair."; }
  else
    info "iptables n'est pas interrogeable ici : le plan est affiché sans être essayé."
  fi

  plan=$(access_rules_plan "T" "$ctdir")
  printf '%s\n' "$plan" | sed 's/^/   iptables /'
  echo
  kv "Règles à poser" "$(printf '%s\n' "$plan" | grep -c .)"

  if command -v iptables >/dev/null 2>&1 && [[ $(id -u) == 0 ]]; then
    take_lock
    access_teardown T
    if printf '%s\n' "$plan" | access_run_plan; then
      ok "Toutes les règles sont acceptées par le noyau."
    else
      fail "Au moins une règle est refusée par ce noyau : l'activation échouerait."
      rc=1
    fi
    access_teardown T
  fi
  echo
  return $rc
}

# --- vue d'accès pour le panneau web ----------------------------------------
# Le panneau n'évalue RIEN : il affiche ce que cette fonction a résolu. C'est la
# contrainte la plus importante de tout le palier — si l'évaluation était dupliquée en
# JavaScript, les deux implémentations dériveraient et la vue finirait par annoncer un
# cloisonnement que le pare-feu n'applique pas.
#
# Tous les libellés passent par json_esc : ils viennent de l'utilisateur, et un guillemet
# non échappé rendrait /api/state invalide, donc le panneau entier blanc.

# État réel, ou « inconnu » quand on ne peut pas interroger le noyau. Surtout pas
# « inactif » dans ce cas : ce serait affirmer une absence de filtrage non vérifiée.
access_kernel_state_safe() {
  command -v iptables >/dev/null 2>&1 || { echo inconnu; return 0; }
  iptables -w -S FORWARD >/dev/null 2>&1 || { echo inconnu; return 0; }
  access_kernel_state
}

# Les ports en écoute sur le Pi, joignables depuis le VPN. C'est la partie « les accès
# derrière » que personne ne voit : un conteneur publié sur 0.0.0.0 est atteignable par
# tous les appareils du VPN.
access_listening_ports() {
  command -v ss >/dev/null 2>&1 || return 0
  ss -Hltn 2>/dev/null | awk '{ print $4 }' | awk -F: '{ print $NF }' |
    awk '$0 ~ /^[0-9]+$/' | sort -un
}

# Flux d'un groupe, en JSON. La source de vérité est access_rows POLICY, exactement comme
# pour le générateur de règles.
access_json_flows() {   # <groupe>
  local pid pact psrc pdst pproto pports psens plabel first=1
  printf '['
  while IFS='|' read -r pid pact psrc pdst pproto pports psens plabel; do
    [[ -n $pid ]] || continue
    [[ $pact == 1 ]] || continue
    [[ ${psrc#grp:} == "$1" ]] || continue
    (( first )) || printf ','
    first=0
    printf '{"id":"%s","dest":"%s","label":"%s","proto":"%s","ports":"%s","sens":"%s","titre":"%s"}' \
      "$(json_esc "$pid")" "$(json_esc "$pdst")" "$(json_esc "$(access_dest_label "$pdst")")" \
      "$(json_esc "$pproto")" "$(json_esc "$pports")" "$(json_esc "$psens")" "$(json_esc "$plabel")"
  done < <(access_rows POLICY)
  printf ']'
}

access_json_devices() {   # <groupe>
  local d first=1
  printf '['
  while read -r d; do
    [[ -n $d ]] || continue
    (( first )) || printf ','
    first=0
    printf '"%s"' "$(json_esc "$d")"
  done < <(access_group_devices "$1")
  printf ']'
}

access_json() {
  local gid glabel rid rlabel rmac p first=1
  printf '{"mode":"%s","noyau":"%s","confirme":%s,"groupes":[' \
    "$(access_mode)" "$(access_kernel_state_safe)" \
    "$(if access_confirmed; then echo true; else echo false; fi)"
  while IFS='|' read -r gid glabel; do
    [[ -n $gid ]] || continue
    (( first )) || printf ','
    first=0
    printf '{"id":"%s","libelle":"%s","auto":false,"appareils":%s,"flux":%s}' \
      "$(json_esc "$gid")" "$(json_esc "$glabel")" \
      "$(access_json_devices "$gid")" "$(access_json_flows "$gid")"
  done < <(access_rows GROUP)
  (( first )) || printf ','
  printf '{"id":"%s","libelle":"Tous les appareils","auto":true,"appareils":%s,"flux":%s}' \
    "$ACCESS_ALL" "$(access_json_devices "$ACCESS_ALL")" "$(access_json_flows "$ACCESS_ALL")"

  printf '],"ressources":['
  first=1
  # La cible brute n est pas lue : access_res_target la rend normalisee, plus bas.
  while IFS='|' read -r rid rlabel _ rmac; do
    [[ -n $rid ]] || continue
    (( first )) || printf ','
    first=0
    # La cible TELLE QUE LE NOYAU LA VERRA, comme partout ailleurs : access_res_target
    # normalise les bits d'hôte d'un fichier écrit par une version antérieure. Lire le
    # champ brut ici faisait annoncer par la tuile du panneau une machine unique là où le
    # pare-feu ouvrait les 254 du réseau — et le panneau est la seule interface du public
    # visé, donc le seul endroit où l'écart pouvait se voir.
    printf '{"id":"%s","libelle":"%s","cible":"%s","mac":"%s"}' \
      "$(json_esc "$rid")" "$(json_esc "$rlabel")" \
      "$(json_esc "$(access_res_target "$rid")")" "$(json_esc "$rmac")"
  done < <(access_rows RES)

  printf '],"ecoute":['
  first=1
  while read -r p; do
    [[ -n $p ]] || continue
    (( first )) || printf ','
    first=0
    printf '%s' "$p"
  done < <(access_listening_ports)

  # Les appareils pris entre deux réglages contradictoires. Résolu ICI et non dans le
  # panneau : la même question se pose en ligne de commande, et deux implémentations de la
  # même règle finissent toujours par diverger. Le panneau affiche, il ne juge pas.
  printf '],"avertissements":['
  first=1
  while IFS='|' read -r rid rlabel; do
    [[ -n $rid ]] || continue
    (( first )) || printf ','
    first=0
    printf '{"appareil":"%s","groupes":"%s"}' "$(json_esc "$rid")" "$(json_esc "$rlabel")"
  done < <(access_route_blocked_devices)
  printf ']}'
}

# Groupes d'un appareil, en tableau JSON.
access_json_device_groups() {   # <appareil>
  local g first=1
  printf '['
  while read -r g; do
    [[ -n $g ]] || continue
    (( first )) || printf ','
    first=0
    printf '"%s"' "$(json_esc "$g")"
  done < <(access_device_groups "$1")
  printf ']'
}

# --- filtres de mutation ----------------------------------------------------
# Chaque mutation lit le fichier, le filtre, ajoute ses lignes, et repasse le tout à
# access_save qui purge et installe atomiquement. Les filtres passent par awk plutôt que
# par grep -v : un grep qui ne retient aucune ligne sort en échec, ce qui ferait tomber
# toute la chaîne sous « pipefail ».
access_drop() {        # <TYPE> <identifiant> : retire les lignes de ce type portant cet identifiant
  awk -F'|' -v t="$1" -v k="$2" '!(NF && $1 == t && $2 == k)'
}

access_drop_member() { # <appareil> [groupe] : sans groupe, toutes les appartenances de l'appareil
  awk -F'|' -v d="$1" -v g="${2-}" '!(NF && $1 == "MEMBER" && $2 == d && (g == "" || $3 == g))'
}

access_set_mode_line() {  # <ouvert|filtre>
  awk -F'|' -v m="$1" '
    $1 == "MODE" { next }
    { print }
    END { print "MODE|" m }'
}

# Prochain identifiant de règle libre : p1, p2, p3...
access_next_policy_id() {
  local n=1
  while access_cat | awk -F'|' -v i="p$n" '$1 == "POLICY" && $2 == i { f = 1 } END { exit !f }'; do
    n=$(( n + 1 ))
  done
  echo "p$n"
}

# Lit une option de la forme --cle=valeur. Rend la valeur, ou rien.
# Noms de variables distinctifs : un « k » tout court était confondu par l'analyseur
# statique avec un tableau associatif utilisé ailleurs dans le fichier.
# (Un commentaire commençant par le nom de cet analyseur serait pris pour une directive.)
opt_value() {
  local _ov_arg=$1 _ov_key=$2
  [[ $_ov_arg == "--$_ov_key="* ]] && printf '%s' "${_ov_arg#--$_ov_key=}"
}

# --- groupes ----------------------------------------------------------------
cmd_group() {
  load_settings
  local action=${1-} id grp dev libelle="" a
  [[ -n $action ]] && shift
  case $action in
    ""|list|liste)
      title "Groupes d'appareils"
      local n=0
      while IFS='|' read -r id libelle; do
        [[ -n $id ]] || continue
        n=$(( n + 1 ))
        printf '   %s %s %s\n' "$(pad "$id" 16)" "$(pad "$libelle" 28)" "${DIM}$(access_group_devices "$id" | wc -l) appareil(s)${RESET}"
      done < <(access_rows GROUP)
      printf '   %s %s %s\n' "$(pad "$ACCESS_ALL" 16)" "$(pad "Tous les appareils" 28)" "${DIM}$(access_group_devices "$ACCESS_ALL" | wc -l) appareil(s)${RESET}"
      if (( n == 0 )); then
        echo
        txt "Aucun groupe pour l'instant. Le groupe « $ACCESS_ALL » existe toujours et contient" \
            "tous vos appareils." "" \
            "Pour en créer un : ${BOLD}sudo wg-pi group add invites --libelle=\"Invités\"${RESET}"
      fi
      echo
      ;;
    add|ajouter)
      take_lock
      id=${1-}; [[ -n $id ]] && shift
      [[ -n $id ]] || die "Usage : wg-pi group add <nom> [--libelle=\"...\"]"
      access_valid_id "$id" || die "Nom de groupe invalide : 1 à 15 caractères parmi lettres, chiffres, - et _."
      access_is_all "$id" && die "« $ACCESS_ALL » est le groupe automatique : il existe déjà et contient tous vos appareils."
      for a in "$@"; do libelle=$(opt_value "$a" libelle); [[ -n $libelle ]] && break; done
      access_valid_label "$libelle" ||
        die "Libelle invalide : au plus 60 caracteres, sans barre verticale ni caractere de controle."
      [[ -n $libelle ]] || libelle=$id
      access_group_exists "$id" && info "Le groupe « $id » existait déjà : son libellé est mis à jour."
      { access_cat | access_drop GROUP "$id"; echo "GROUP|$id|$libelle"; } | access_save ||
        die "Écriture de $ACCESS_FILE impossible."
      ok "Groupe « $libelle » ($id) enregistré."
      txt "   Pour y mettre un appareil : ${BOLD}sudo wg-pi group join <appareil> $id${RESET}"
      ;;
    rm|remove|supprimer)
      take_lock
      id=${1-}
      [[ -n $id ]] || die "Usage : wg-pi group rm <nom>"
      access_is_all "$id" && die "« $ACCESS_ALL » est le groupe automatique : il ne peut pas être supprimé."
      access_group_exists "$id" || die "Aucun groupe « $id »."
      # Une règle qui s'appuie sur ce groupe doit être retirée sciemment : la purge
      # silencieuse d'access_save effacerait la règle sans que l'utilisateur le sache.
      local used
      used=$(access_rows POLICY | awk -F'|' -v g="grp:$id" '$3 == g || $4 == g { printf " %s", $1 }')
      [[ -n $used ]] && die "Le groupe « $id » est utilisé par la ou les règles :$used. Supprimez-les d'abord (sudo wg-pi access rm <id>)."
      { access_cat | access_drop GROUP "$id" | awk -F'|' -v g="$id" '!(NF && $1 == "MEMBER" && $3 == g)'; } | access_save ||
        die "Écriture de $ACCESS_FILE impossible."
      ok "Groupe « $id » supprimé."
      access_route_note
      access_dns_note
      access_apply_apres_ecriture
      ;;
    join|ajoute)
      take_lock
      dev=${1-} grp=${2-}
      [[ -n $dev && -n $grp ]] || die "Usage : wg-pi group join <appareil> <groupe>"
      client_exists "$dev" || die "Aucun appareil « $dev » (liste : sudo wg-pi list)."
      access_is_all "$grp" && die "« $ACCESS_ALL » contient déjà tous les appareils : rien à faire."
      access_group_exists "$grp" || die "Aucun groupe « $grp » (créez-le : sudo wg-pi group add $grp)."
      { access_cat; echo "MEMBER|$dev|$grp"; } | access_save || die "Écriture de $ACCESS_FILE impossible."
      ok "« $dev » fait maintenant partie de : $(access_device_groups "$dev" | paste -sd' ' -)"
      access_route_note
      access_dns_note
      access_apply_apres_ecriture
      ;;
    leave|retire)
      take_lock
      dev=${1-} grp=${2-}
      [[ -n $dev && -n $grp ]] || die "Usage : wg-pi group leave <appareil> <groupe>"
      access_is_all "$grp" && die "« $ACCESS_ALL » est automatique : un appareil ne peut pas en sortir."
      # « join » vérifie l'appareil ET le groupe juste au-dessus ; « leave » ne vérifiait
      # RIEN. Une faute de frappe sur l'un des deux noms réécrivait un fichier identique et
      # annonçait quand même « ne fait plus partie de » — puis réappliquait le pare-feu en
      # mode « modifié », ce qui EFFACE la validation humaine et réarme l'annulation de
      # deux minutes : faute de réponse, tout le cloisonnement retombait.
      client_exists "$dev" || die "Aucun appareil nommé « $dev » (liste : sudo wg-pi list)."
      access_group_exists "$grp" || die "Aucun groupe « $grp » (liste : sudo wg-pi group list)."
      if ! access_rows MEMBER | awk -F'|' -v d="$dev" -v g="$grp" '$1 == d && $2 == g { f = 1 } END { exit !f }'; then
        info "« $dev » ne fait déjà pas partie de « $grp » : rien à faire."
        return 0
      fi
      access_cat | access_drop_member "$dev" "$grp" | access_save || die "Écriture de $ACCESS_FILE impossible."
      ok "« $dev » ne fait plus partie de « $grp »."
      access_route_note
      access_dns_note
      access_apply_apres_ecriture
      ;;
    set|definir)
      take_lock
      dev=${1-} grp=${2-}
      [[ -n $dev ]] || die "Usage : wg-pi group set <appareil> <groupe1,groupe2,...>  (liste vide = aucun groupe)"
      client_exists "$dev" || die "Aucun appareil « $dev »."
      for a in ${grp//,/ }; do
        access_is_all "$a" && continue
        access_group_exists "$a" || die "Aucun groupe « $a »."
      done
      {
        access_cat | access_drop_member "$dev"
        for a in ${grp//,/ }; do
          access_is_all "$a" || echo "MEMBER|$dev|$a"
        done
      } | access_save || die "Écriture de $ACCESS_FILE impossible."
      ok "Groupes de « $dev » : $(access_device_groups "$dev" | paste -sd' ' -)"
      access_route_note
      access_dns_note
      access_apply_apres_ecriture
      ;;
    *)
      die "Action inconnue : group $action (list, add, rm, join, leave, set)"
      ;;
  esac
}

# --- réveil : paquet magique Wake-on-LAN et sonde ARP ------------------------
# Module Python (bibliothèque standard seulement), lancé par cmd_wake via `python3 -I -c`.
# Il s'importe sans effet de bord : ni socket, ni fil, ni fichier.
wake_py_source() {
  cat <<'PYEOF'
import errno
import select
import socket
import sys
import time

SO_BINDTODEVICE = 25


def mac_octets(mac):
    """Six octets depuis aa:bb:cc:dd:ee:ff ou aa-bb-cc-dd-ee-ff, toute casse."""
    texte = str(mac).strip().replace("-", ":")
    morceaux = texte.split(":")
    if len(morceaux) != 6 or any(len(m) != 2 for m in morceaux):
        raise ValueError("adresse MAC invalide")
    try:
        return bytes(int(m, 16) for m in morceaux)
    except ValueError:
        raise ValueError("adresse MAC invalide") from None


def mac_texte(octets):
    return ":".join("%02x" % o for o in octets)


def paquet_magique(mac):
    return bytes([255]) * 6 + mac_octets(mac) * 16


def envoyer(mac, interface, destinations, ports=(9, 7), repetitions=3, intervalle=0.1):
    paquet = paquet_magique(mac)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        if interface:
            s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, interface.encode() + b"\0")
        for i in range(repetitions):
            if i:
                time.sleep(intervalle)
            for dest in destinations:
                for port in ports:
                    s.sendto(paquet, (dest, port))
    finally:
        s.close()


def requete_arp(mac_src, ip_src, ip_cible):
    src = mac_octets(mac_src)
    return (bytes([255]) * 6 + src + bytes([8, 6])
            + bytes([0, 1, 8, 0, 6, 4, 0, 1])
            + src + socket.inet_aton(ip_src)
            + bytes(6) + socket.inet_aton(ip_cible))


def lire_reponse_arp(trame):
    if len(trame) < 42 or trame[12:14] != bytes([8, 6]) or trame[20:22] != bytes([0, 2]):
        return None
    return socket.inet_ntoa(trame[28:32]), mac_texte(trame[22:28])


def classer(reponses, attendues):
    etats = {}
    for ip, mac in attendues.items():
        vues = {m.lower() for m in reponses.get(ip, ())}
        if not vues:
            etats[ip] = "eteint"
        elif mac.lower() in vues:
            etats[ip] = "allume"
        else:
            etats[ip] = "autre"
    return etats


# Rend les réponses brutes {ip: {mac vues}} : le classement se fait par couple adresse=MAC,
# car deux ressources peuvent viser la même adresse avec deux MAC (la carte filaire et la
# carte Wi-Fi d'un même PC). Classer par adresse donnait aux deux l'état de la dernière.
def sonder(interface, ip_src, mac_src, cibles, delai=1.0, envois=3):
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
    reponses = {}
    try:
        s.bind((interface, 0))
        debut = time.monotonic()
        echeance = debut + delai
        pas = delai / (envois + 1)
        faits = 0
        while True:
            maintenant = time.monotonic()
            if maintenant >= echeance:
                break
            if faits < envois and maintenant >= debut + faits * pas:
                for ip in cibles:
                    s.send(requete_arp(mac_src, ip_src, ip))
                faits += 1
                continue
            attente = echeance - maintenant
            if faits < envois:
                attente = min(attente, debut + faits * pas - maintenant)
            prets, _, _ = select.select([s], [], [], max(attente, 0))
            if prets:
                lu = lire_reponse_arp(s.recv(2048))
                if lu and lu[0] in cibles:
                    reponses.setdefault(lu[0], set()).add(lu[1])
    finally:
        s.close()
    return reponses


def nom_erreur(e):
    if isinstance(e, OSError):
        return errno.errorcode.get(e.errno, type(e).__name__)
    return "ValueError"


def main(argv):
    try:
        if len(argv) >= 5 and argv[0] == "envoi":
            interface = None if argv[2] == "-" else argv[2]
            ports = tuple(int(p) for p in argv[3].split(","))
            envoyer(argv[1], interface, argv[4:], ports=ports)
            return 0
        if len(argv) >= 5 and argv[0] == "sonde":
            couples = []
            for couple in argv[4:]:
                ip, sep, mac = couple.partition("=")
                if not sep:
                    raise ValueError("cible invalide")
                couples.append((couple, ip, mac))
            mac_octets(argv[3])
            reponses = sonder(argv[1], argv[2], argv[3], {ip for _, ip, _ in couples})
            # Une ligne « <ip>=<mac> <état> » par couple reçu, tel quel
            for couple, ip, mac in couples:
                print(couple + " " + classer(reponses, {ip: mac})[ip])
            return 0
        raise ValueError("usage : envoi|sonde")
    except (OSError, ValueError) as e:
        print(nom_erreur(e) + (" : " + str(e) if isinstance(e, ValueError) else ""), file=sys.stderr)
        return 3 if argv[:1] == ["sonde"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PYEOF
}

# Adresse de diffusion du réseau de la maison, calculée depuis LAN_IP/LAN_PREFIX.
wake_diffusion() {
  int2ip $(( $(ip2int "$LAN_IP") | (~$(prefix_mask "$LAN_PREFIX") & 0xFFFFFFFF) ))
}

# wake_envoyer <mac> <destination>... : le paquet magique, trois fois, ports 9 et 7, par
# l'interface de la maison. WGPI_REVEIL_TEST=<port> détourne l'envoi vers 127.0.0.1:<port>
# SANS liaison à l'interface : liée à eth0, la socket n'atteindrait jamais un écouteur
# local. Rend le code de Python ; l'échec est expliqué sur la sortie d'erreur, et sa raison
# courte (ENODEV, EPERM…) laissée dans WAKE_RAISON pour le journal de cmd_wake.
wake_envoyer() {
  local mac=$1 interface=$LAN_IF ports=9,7 err rc
  shift
  local -a destinations=("$@")
  WAKE_RAISON=""
  if [[ -n ${WGPI_REVEIL_TEST:-} ]]; then
    interface=-
    ports=$WGPI_REVEIL_TEST
    destinations=(127.0.0.1)
  fi
  err=$(python3 -I -c "$(wake_py_source)" envoi "$mac" "$interface" "$ports" "${destinations[@]}" 2>&1 >/dev/null)
  rc=$?
  (( rc )) || return 0
  # La dernière ligne : la seule si l'erreur vient du module, l'exception si c'est une trace
  WAKE_RAISON=${err##*$'\n'}
  WAKE_RAISON=${WAKE_RAISON:-erreur inconnue}
  fail "Envoi du paquet de réveil impossible : ${err:-erreur inconnue}"
  # LAN_IF est un relevé de l'installation : une carte renommée ou remplacée depuis.
  [[ $err == ENODEV* ]] && fail "Interface « $LAN_IF » introuvable : sudo wg-pi box"
  return "$rc"
}

# wake_sonde <ip>=<mac>... : sonde ARP sur l'interface de la maison. Une ligne
# « <ip>=<mac> <état> » par couple ; rend le code de Python (3 : sonde impossible).
wake_sonde() {
  local mac_src
  mac_src=$(cat "/sys/class/net/$LAN_IF/address" 2>/dev/null)
  python3 -I -c "$(wake_py_source)" sonde "$LAN_IF" "$LAN_IP" "${mac_src:-$LAN_MAC}" "$@"
}

# Une ligne « <id>|<état>|<cible>|<mac>|<libellé> » par ressource qui a une MAC, dans
# l'ordre du fichier. Seule une adresse unique du réseau de la maison part à la sonde : un
# réseau, une adresse hors de la maison ou une MAC abîmée restent « inconnu » sans jamais
# l'atteindre — une seule MAC abîmée ferait sinon échouer la sonde de toutes. Une sonde en
# échec rend tout « inconnu » et laisse une ligne de journal, jamais un mot sur la sortie
# standard : le panneau y lit du JSON.
# L'état se lit par couple « <ip>=<mac> », pas par adresse : deux ressources sur la même
# adresse avec deux MAC (cartes filaire et Wi-Fi d'un même PC) recevaient sinon toutes deux
# l'état calculé pour la dernière — « une autre machine répond » sur la bonne MAC.
# Le panneau sonde toutes les 15 s et le journal n'est jamais tourné (carte SD) : une même
# panne n'y laisse qu'UNE ligne. Sa dernière erreur est gardée dans SYS_DIR (/run, effacé
# au redémarrage), oubliée dès qu'une sonde réussit : la panne revenue se journalise.
wake_etats() {
  local id l t m ip e sortie i erreur derniere vue="$SYS_DIR/reveil-sonde-erreur"
  local -a ids=() libelles=() cibles=() macs=() ips=() paires=()
  local -A vus=()
  while IFS='|' read -r id l t m; do
    [[ -n $id && -n $m ]] || continue
    t=$(access_res_target "$id")
    ip=""
    if [[ $t != */* || $t == */32 ]] && is_ipv4 "${t%/32}" && [[ -n $LAN_NET ]] &&
       in_cidr "${t%/32}" "$LAN_NET" && access_valid_mac "$m"; then
      ip=${t%/32}=$m
      paires+=("$ip")
    fi
    ids+=("$id"); libelles+=("$l"); cibles+=("$t"); macs+=("$m"); ips+=("$ip")
  done < <(access_rows RES)
  if (( ${#paires[@]} )); then
    if sortie=$(wake_sonde "${paires[@]}" 2>&1); then
      while read -r ip e; do
        case $e in allume|autre|eteint) vus[$ip]=$e ;; esac
      done <<<"$sortie"
      [[ -e $vue ]] && rm -f "$vue"
    else
      erreur=${sortie//$'\n'/ }
      derniere=$(cat "$vue" 2>/dev/null)
      if [[ $erreur != "$derniere" ]]; then
        printf '[%s] réveil : sonde impossible, état inconnu pour toutes les machines (%s)\n' \
          "$(date '+%F %T')" "$erreur" >>"$LOG_FILE"
        install -d -m 700 "$SYS_DIR" 2>/dev/null && printf '%s\n' "$erreur" 2>/dev/null >"$vue"
      fi
    fi
  fi
  for i in "${!ids[@]}"; do
    e=inconnu
    [[ -n ${ips[i]} ]] && e=${vus[${ips[i]}]-inconnu}
    printf '%s|%s|%s|%s|%s\n' "${ids[i]}" "$e" "${cibles[i]}" "${macs[i]}" "${libelles[i]}"
  done
}

# Le réveil à distance dans « wg-pi check » : rien tant qu'aucune ressource n'a de MAC.
# Rend 1 si un fail a été émis, 0 sinon (un avertissement ne compte pas). La clé n'est
# jamais lue ici : seule sa présence compte. La porte n'est déclarée ouverte que si
# l'écoute est sur l'adresse du Pi dans le VPN : un autre programme sur le même port
# l'empêche justement d'écouter.
wake_diag() {
  local id m n=0 porteuse=non port st net rc=0
  while IFS='|' read -r id _ _ m; do
    [[ -n $id && -n $m ]] && n=$(( n + 1 ))
  done < <(access_rows RES)
  (( n > 0 )) || return 0
  [[ $(cat "/sys/class/net/$LAN_IF/carrier" 2>/dev/null) == 1 ]] && porteuse=oui
  info "Réveil à distance : $n ressource(s) réveillable(s), interface $LAN_IF (porteuse : $porteuse)"
  if [[ $porteuse == non ]]; then
    if [[ -e /sys/class/net/$LAN_IF ]]; then
      warn "Aucune liaison sur l'interface « $LAN_IF » (câble débranché ?) : le paquet de réveil risque de ne pas partir."
    else
      warn "Interface « $LAN_IF » introuvable : le paquet de réveil ne partira pas → sudo wg-pi box"
    fi
  fi
  if [[ -z $(web_conf_get wake_key) ]]; then
    info "Réveil par raccourci : aucune clé (désactivé)"
    return 0
  fi
  # « web off » referme la porte et retire son autorisation UFW, en gardant la clé : c'est
  # voulu, pas une panne.
  if [[ $(web_conf_get enabled) == 0 ]]; then
    warn "Réveil par raccourci : clé enregistrée, mais l'interface web est désactivée, et la porte avec elle → sudo wg-pi web on"
    return 0
  fi
  port=$(web_conf_get porte_reveil)
  if ! valid_port "$port"; then
    fail "La porte du réveil n'a pas de port : créez de nouveau la clé → sudo wg-pi web cle-reveil"
    return 1
  fi
  # Le nombre, comme le panneau qui l'écoute : « 05182 » recopié à la main écoute sur 5182
  port=$((10#$port))
  if ss -Hltn "sport = :$port" 2>/dev/null |
     awk -v a="$WG_NET4.1:$port" '$4 == a { f = 1 } END { exit !f }'; then
    ok "Réveil par raccourci : porte $WG_NET4.1:$port"
  else
    fail "La porte du réveil n'écoute pas → journalctl -u ${WEB_UNIT%.service}"
    rc=1
  fi
  # Lu une seule fois : un « grep -q » qui sort au premier motif ferait mourir ufw d'un
  # SIGPIPE, et pipefail compterait l'échec d'ufw.
  if command -v ufw >/dev/null 2>&1; then
    st=$(LC_ALL=C ufw status 2>/dev/null)
    net=${WG_NET4//./[.]}
    # La ligne que « ufw status » affiche pour la règle de web_ufw_porte :
    # « 10.8.0.1 51822/tcp on wg0   ALLOW   10.8.0.0/24   # wg-pi reveil »
    if grep -q "^Status: active" <<<"$st" &&
       ! grep -qE "^${net}[.]1 $port/tcp( on $WG_IF)? +ALLOW( IN)? +${net}[.]0/24( |$)" <<<"$st"; then
      fail "Pare-feu UFW actif sans autorisation pour la porte du réveil ($port/tcp depuis le VPN) → sudo wg-pi web on"
      rc=1
    fi
  fi
  return "$rc"
}

# --- réveil à distance ------------------------------------------------------
# Ne prend PAS le verrou : la commande ne fait que lire access.conf, et un réveil doit
# rester possible pendant une mise à jour. Les options vont dans n'importe quel ordre.
cmd_wake() {
  load_settings
  local a nom="" etat=0 origine=cli id e t m l cible mac first=1 n=0
  for a in "$@"; do
    case $a in
      --etat) etat=1 ;;
      --origine=cli|--origine=panneau|--origine=raccourci) origine=${a#*=} ;;
      # Vide compris : le panneau qui passerait un identifiant vide recevrait sinon la
      # liste, avec le code 0 d'un réveil réussi.
      ""|-*) die "Nom de ressource invalide : « $a »." ;;
      *)
        [[ -z $nom ]] || die "Une seule ressource à la fois : « $nom » ou « $a » ?"
        nom=$a ;;
    esac
  done
  if (( etat )); then
    [[ -z $nom ]] || die "--etat s'emploie sans nom de ressource."
    # Une LISTE et non un objet indexé par identifiant : « constructor » est un
    # identifiant valide, et une propriété de tout objet JavaScript.
    printf '['
    while IFS='|' read -r id e _; do
      (( first )) || printf ','
      first=0
      printf '{"id":"%s","etat":"%s"}' "$(json_esc "$id")" "$e"
    done < <(wake_etats)
    printf ']\n'
    return 0
  fi
  if [[ -z $nom ]]; then
    title "Réveil à distance"
    while IFS='|' read -r id e t m l; do
      n=$(( n + 1 ))
      case $e in
        allume) e="allumé" ;;
        eteint) e="éteint" ;;
        autre)  e="une autre machine répond à cette adresse" ;;
        *)      e="état inconnu" ;;
      esac
      kv "$(pad "$id" 16)$l" "$t   $m   $e"
    done < <(wake_etats)
    echo
    if (( n == 0 )); then
      txt "Aucune ressource réveillable : ajoutez une MAC à une ressource" \
          "(${BOLD}sudo wg-pi resource add <nom> <adresse> --mac=aa:bb:cc:dd:ee:ff${RESET})."
    else
      txt "Pour réveiller une machine : ${BOLD}sudo wg-pi wake <nom>${RESET}"
    fi
    echo
    return 0
  fi
  access_res_exists "$nom" || die "Ressource inconnue : $nom"
  cible=$(access_res_target "$nom")
  mac=$(access_res_mac "$nom")
  [[ -n $mac ]] ||
    die "Cette ressource n'a pas d'adresse MAC : ajoutez-la avec Modifier la ressource dans le panneau, ou sudo wg-pi resource add $nom $cible --mac=…"
  if [[ -n $LAN_NET ]] && is_ipv4 "${cible%/*}" && ! in_cidr "${cible%/*}" "$LAN_NET"; then
    warn "« $cible » est hors du réseau de la maison ($LAN_NET) : le paquet part quand même, mais il n'atteindra sans doute pas la machine."
  fi
  if [[ $(cat "/sys/class/net/$LAN_IF/carrier" 2>/dev/null) == 0 ]]; then
    warn "Aucune liaison sur l'interface « $LAN_IF » (câble débranché ?) : le paquet risque de ne pas partir."
  fi
  # Journalisé APRÈS l'envoi, avec son issue : une ligne écrite avant laissait croire, en cas
  # d'échec, que le paquet était parti.
  if ! wake_envoyer "$mac" 255.255.255.255 "$(wake_diffusion)"; then
    printf '[%s] %s\n' "$(date '+%F %T')" "réveil de $nom ($mac) depuis $origine : échec ($WAKE_RAISON)" >>"$LOG_FILE"
    return 1
  fi
  printf '[%s] %s\n' "$(date '+%F %T')" "réveil de $nom ($mac) depuis $origine : paquet envoyé" >>"$LOG_FILE"
  # « envoyé », jamais « réveillée » : seul un échec LOCAL est détectable.
  ok "Paquet de réveil envoyé à $(access_res_label "$nom") ($mac)."
}

# --- ressources de la maison ------------------------------------------------
cmd_resource() {
  load_settings
  local action=${1-} id target libelle="" mac="" a l t m
  [[ -n $action ]] && shift
  case $action in
    ""|list|liste)
      title "Ressources de la maison"
      local n=0
      while IFS='|' read -r id l t m; do
        [[ -n $id ]] || continue
        n=$(( n + 1 ))
        # La cible du PARE-FEU, et non le champ brut : sinon cette liste contredit
        # « access list » et le panneau sur la même machine. L'écart, lui, est signalé
        # par le diagnostic, qui est l'endroit pour cela.
        t=$(access_res_target "$id")
        kv "$(pad "$id" 16)$l" "$t${m:+   réveil : $m}"
      done < <(access_rows RES)
      if (( n == 0 )); then
        echo
        txt "Aucune ressource déclarée. Une ressource est un appareil de la maison que vous" \
            "voulez pouvoir citer dans une règle : le NAS, Home Assistant, l'imprimante…" "" \
            "Exemple : ${BOLD}sudo wg-pi resource add nas 192.168.1.20 --libelle=\"Le NAS\"${RESET}"
      fi
      echo
      ;;
    add|ajouter)
      take_lock
      id=${1-}; [[ -n $id ]] && shift
      target=${1-}; [[ -n $target ]] && shift
      [[ -n $id && -n $target ]] || die "Usage : wg-pi resource add <nom> <ip ou réseau> [--libelle=\"...\"]"
      access_valid_id "$id" || die "Nom de ressource invalide : 1 à 15 caractères parmi lettres, chiffres, - et _."
      access_valid_target "$target" ||
        die "« $target » n'est ni une adresse IP ni un réseau (exemples : 192.168.1.20 ou 192.168.1.64/28)."
      # Les deux lectures sont nommées, et on laisse l'utilisateur trancher : le noyau, lui,
      # choisirait toujours la plus large sans le dire.
      if access_target_host_bits "$target"; then
        die "« $target » désigne tout le réseau $(network_of "${target%/*}" "${target#*/}"), pas une machine : écrivez « ${target%/*} » pour cette seule machine, ou « $(network_of "${target%/*}" "${target#*/}") » si vous voulez vraiment tout le réseau."
      fi
      # Une ressource hors du réseau de la maison ne serait jamais joignable par le VPN :
      # mieux vaut le dire tout de suite que laisser une règle sans effet.
      # Tous les réseaux locaux du Pi, et non le seul réseau de la box : un Pi-hole ou un
      # Home Assistant en conteneur vit sur un pont Docker, et déclarer sa machine est
      # exactement la bonne chose à faire — lui répondre que « la règle risque d'être sans
      # effet » décourageait la réparation au moment où elle était juste.
      local joignable=0 net
      while read -r net; do
        [[ -n $net ]] || continue
        cidr_overlap "${target%/*}/32" "$net" && { joignable=1; break; }
      done < <(access_local_nets)
      if (( ! joignable )) && [[ -n ${LAN_NET:-} ]]; then
        warn "« $target » n'est dans aucun réseau local du Pi (la maison est $LAN_NET) : la règle risque d'être sans effet."
      fi
      local existait=0 vu_mac=0
      access_res_exists "$id" && existait=1
      # « resource add » remplace en place. Sans reprise de l'existant, redonner une adresse
      # sans repasser --mac effacerait le réveil en silence — et le panneau web, dont le
      # formulaire renvoie tous ses champs, le ferait à chaque enregistrement.
      (( existait )) && mac=$(access_res_mac "$id")
      # Le libellé est repris pour la MÊME raison que la MAC, écrite juste au-dessus :
      # « sans reprise de l'existant, redonner une adresse sans repasser --mac effacerait
      # le réveil en silence ». Or le libellé est le seul texte que l'utilisateur lit —
      # dans le panneau, dans chaque titre de règle, en tête de colonne de la matrice — et
      # ni la commande que le diagnostic affiche pour corriger une cible, ni l'exemple
      # « une machine a changé d'adresse » du README ne le repassent : les deux le
      # remplaçaient donc par l'identifiant, en silence.
      (( existait )) && libelle=$(access_res_label "$id")
      # Un libellé abîmé — fichier édité à la main — est abandonné plutôt que de faire
      # échouer la commande qui sert justement à réparer. Même règle que pour la MAC.
      if [[ -n $libelle ]] && ! access_valid_label "$libelle"; then libelle=""; fi
      # Valeur REPRISE du fichier, et non saisie par l'utilisateur : si elle est abîmée
      # — fichier édité à la main, sauvegarde ancienne — on l'abandonne en silence plutôt
      # que de refuser la commande. Sinon une ligne corrompue deviendrait irréparable par
      # l'outil même qui sert à la réparer. C'est la règle qu'access_save applique déjà
      # aux références mortes : on purge à l'écriture, on ne meurt pas dessus.
      if [[ -n $mac ]] && ! access_valid_mac "$mac"; then mac=""; fi
      # Boucle SANS « break » : celle d'origine sortait dès le libellé trouvé et n'aurait
      # jamais lu --mac. On distingue aussi « --mac= » (effacer) de « option absente » (garder).
      for a in "$@"; do
        case $a in
          --libelle=*) libelle=${a#*=} ;;
          --mac=*)     mac=${a#*=}; vu_mac=1 ;;
          *) die "Option inconnue : « $a » (--libelle, --mac)." ;;
        esac
      done
      access_valid_label "$libelle" ||
        die "Libelle invalide : au plus 60 caracteres, sans barre verticale ni caractere de controle."
      [[ -n $libelle ]] || libelle=$id
      if [[ -n $mac ]]; then
        mac=$(access_norm_mac "$mac")
        access_valid_mac "$mac" ||
          die "Adresse MAC invalide : « $mac ». Attendu six octets, par exemple aa:bb:cc:dd:ee:ff."
        # Figer une association, c'est dire au noyau de ne plus jamais redemander. Une
        # erreur d'un seul octet sur la box rendrait le Pi incapable de joindre sa
        # passerelle : plus d'Internet, plus de DNS dynamique, plus de mise à jour, et
        # plus de VPN pour venir réparer. Rien ne se récupère à distance. On refuse donc,
        # au lieu d'avertir : ces trois cibles n'ont de toute façon aucune raison d'être
        # réveillées.
        # « /32 » EST une adresse unique, et access_target_host_bits — écrite justement
        # pour trancher entre « une machine » et « un réseau » — la classe comme telle.
        # Refuser toute barre oblique faisait porter au produit deux définitions
        # contradictoires de « une adresse unique », et c'était la plus ancienne qui
        # parlait à l'utilisateur : la même machine était acceptée en « 192.168.1.20 » et
        # refusée en « 192.168.1.20/32 ».
        if [[ $target == */* && ${target#*/} != 32 ]]; then
          die "Un réseau entier n'a pas de carte réseau : « --mac » ne vaut que pour une adresse unique (ou un /32)."
        fi
        # Le reste des garde-fous compare des adresses nues : on retire le /32.
        target=${target%/32}
        if [[ -n ${LAN_GW:-} && $target == "$LAN_GW" ]]; then
          die "« $target » est votre box. Figer son adresse matérielle couperait l'accès Internet du Pi si elle était fausse, sans réparation possible à distance."
        fi
        if [[ -n ${LAN_IP:-} && $target == "$LAN_IP" ]]; then
          die "« $target » est le Pi lui-même : il n'a pas besoin d'être réveillé."
        fi
        if [[ -n ${LAN_NET:-} ]] && ! cidr_overlap "$target/32" "$LAN_NET"; then
          die "« $target » n'est pas dans le réseau de la maison ($LAN_NET) : une adresse matérielle n'y aurait aucun effet."
        fi
      fi
      { access_cat | access_drop RES "$id"; echo "RES|$id|$libelle|$target${mac:+|$mac}"; } | access_save ||
        die "Écriture de $ACCESS_FILE impossible."
      (( vu_mac )) && [[ -z $mac ]] && info "Réveil à distance retiré de « $id »."
      arp_resync
      if (( existait )); then
        # Toutes les règles « res:<nom> » suivent la nouvelle adresse sans changer d'un
        # caractère à l'écran : le dire est le seul moyen que ce ne soit pas une surprise.
        ok "Ressource « $id » modifiée : $libelle ($target)."
        local citee
        citee=$(access_rows POLICY | awk -F'|' -v r="res:$id" '$4 == r { printf " %s", $1 }')
        [[ -n $citee ]] &&
          txt "   ${DIM}Les règles suivantes visent désormais $target :$citee${RESET}"
      else
        ok "Ressource « $libelle » ($target) enregistrée sous le nom « $id »."
      fi
      txt "   Pour y donner accès : ${BOLD}sudo wg-pi access allow <groupe> res:$id${RESET}"
      access_apply_apres_ecriture
      ;;
    rm|remove|supprimer)
      take_lock
      id=${1-}
      [[ -n $id ]] || die "Usage : wg-pi resource rm <nom>"
      access_res_exists "$id" || die "Aucune ressource « $id »."
      local used
      used=$(access_rows POLICY | awk -F'|' -v r="res:$id" '$4 == r { printf " %s", $1 }')
      [[ -n $used ]] && die "La ressource « $id » est utilisée par la ou les règles :$used. Supprimez-les d'abord."
      access_cat | access_drop RES "$id" | access_save || die "Écriture de $ACCESS_FILE impossible."
      # Avant tout message : l'association figée de la ressource disparue doit partir avec
      # elle, sinon elle survit à tout et détourne le trafic du Pi vers cette adresse.
      arp_resync
      ok "Ressource « $id » supprimée."
      access_apply_apres_ecriture
      ;;
    *)
      die "Action inconnue : resource $action (list, add, rm)"
      ;;
  esac
}

# --- règles d'accès ---------------------------------------------------------
# Une règle AUTORISE, jamais n'interdit : il n'y a donc ni ordre, ni priorité, ni règle à
# déboguer en cascade. C'est la simplification la plus importante pour un non-technicien,
# et c'est aussi le modèle de NetBird.
# Les contrôles communs à la création et à la modification d'une règle. Les deux chemins
# DOIVENT refuser exactement la même chose : si « access set » acceptait ce que
# « access allow » refuse, il suffirait de créer une règle anodine puis de la modifier
# pour contourner la validation. Une seule copie, donc, appelée par les deux.
#
# Se termine par « return 0 » : la dernière instruction est un test, et sa valeur
# deviendrait sinon le code de retour de la fonction.
access_valider_regle() {   # <groupe> <destination> <proto> <ports> <sens>
  local src=$1 dest=$2 proto=$3 ports=$4 sens=$5
  access_is_all "$src" || access_group_exists "$src" || die "Aucun groupe « $src »."
  access_valid_dest "$dest" || die "Destination invalide : « $dest » (tout, internet, maison, pi, res:<nom>, grp:<nom>)."
  case $dest in
    res:*) access_res_exists "${dest#res:}" || die "Aucune ressource « ${dest#res:} »." ;;
    grp:*) access_is_all "${dest#grp:}" || access_group_exists "${dest#grp:}" || die "Aucun groupe « ${dest#grp:} »." ;;
  esac
  access_valid_proto "$proto" || die "Protocole invalide : « $proto » (any, tcp, udp, tcpudp, icmp)."
  access_valid_dir "$sens" || die "Sens invalide : « $sens » (aller, deux)."
  access_valid_two_way "$sens" "$dest" ||
    die "« --sens=deux » n'a de sens que vers un groupe (grp:<nom>).
Vers Internet, la maison ou une ressource, le trafic qui revient ne passe pas par le VPN :
il dépend de votre box et d'UFW, et wg-pi ne peut rien en promettre."
  access_valid_ports "$ports" ||
    die "Liste de ports invalide : « $ports ». Exemples : 445 ou 445,5000-5001. Au plus 15 ports, une plage en comptant deux."
  [[ -n $ports && $proto != tcp && $proto != udp && $proto != tcpudp ]] &&
    die "Des ports n'ont de sens qu'avec --proto=tcp, --proto=udp ou --proto=tcpudp."
  return 0
}

cmd_access() {
  load_settings
  local action=${1-} src dst proto=any ports="" sens=aller libelle="" id a v
  [[ -n $action ]] && shift
  case $action in
    ""|show|montre)
      access_show
      ;;
    list|liste)
      title "Règles d'accès"
      local n=0
      while IFS='|' read -r id a src dst proto ports sens libelle; do
        [[ -n $id ]] || continue
        n=$(( n + 1 ))
        printf '   %s %s\n' "${BOLD}$(pad "$id" 5)${RESET}" "$libelle"
        printf '         %s → %s\n' "Le groupe « $(access_group_label "${src#grp:}") »" "$(access_dest_label "$dst")"
        printf '         %s, %s, %s\n' "$([[ $proto == tcpudp ]] && echo "TCP et UDP" || echo "$proto")" "$(access_ports_label "$ports")" \
          "$([[ $sens == deux ]] && echo "dans les deux sens" || echo "la source initie")"
      done < <(access_rows POLICY)
      (( n == 0 )) && txt "Aucune règle. Tous vos appareils peuvent tout joindre (mode « $(access_mode) »)."
      echo
      ;;
    allow|autorise)
      take_lock
      src=${1-}; [[ -n $src ]] && shift
      dst=${1-}; [[ -n $dst ]] && shift
      [[ -n $src && -n $dst ]] ||
        die "Usage : wg-pi access allow <groupe> <destination> [--proto=tcp] [--ports=445,5000-5001] [--sens=deux] [--libelle=\"...\"]
Destinations : tout, internet, maison, pi, res:<ressource>, grp:<groupe>"
      for a in "$@"; do
        v=$(opt_value "$a" proto);   [[ -n $v ]] && proto=$v
        v=$(opt_value "$a" ports);   [[ -n $v ]] && ports=$v
        v=$(opt_value "$a" sens);    [[ -n $v ]] && sens=$v
        v=$(opt_value "$a" libelle); [[ -n $v ]] && libelle=$v
      done
      access_valider_regle "$src" "$dst" "$proto" "$ports" "$sens"
      access_valid_label "$libelle" ||
        die "Libelle invalide : au plus 60 caracteres, sans barre verticale ni caractere de controle."
      [[ -n $libelle ]] || libelle="$(access_group_label "$src") → $(access_dest_label_fixe "$dst")"
      id=$(access_next_policy_id)
      { access_cat; echo "POLICY|$id|1|grp:$src|$dst|$proto|$ports|$sens|$libelle"; } | access_save ||
        die "Écriture de $ACCESS_FILE impossible."
      ok "Règle $id enregistrée : $libelle"
      access_route_note
      access_dns_note
      # « if » et NON « [[ … ]] && … » : en dernière instruction d'une branche de « case »,
      # un test faux devient le code de retour de cmd_access. Avec le filtrage déjà actif,
      # « access allow » sortait donc en ERREUR après avoir correctement enregistré la règle.
      # Le panneau web se fie à ce code : il affichait le message de succès dans le bandeau
      # rouge, gardait la fenêtre ouverte, et surtout n'appelait jamais « access-apply ».
      # La règle apparaissait dans la liste sans exister dans le noyau.
      if [[ $(access_mode) == ouvert ]]; then
        txt "   ${DIM}Le filtrage n'est pas encore actif : cette règle est enregistrée mais ne change rien pour l'instant.${RESET}"
      fi
      access_apply_apres_ecriture
      ;;
    set|modifier|edit)
      # Sans ceci, changer un seul port obligeait à supprimer la règle puis à la ressaisir
      # entièrement — liste de ports comprise. L'identifiant et le groupe source ne bougent
      # pas : changer « qui » fait une autre règle, pas une modification de celle-ci.
      take_lock
      id=${1-}; [[ -n $id ]] && shift
      [[ -n $id ]] ||
        die "Usage : wg-pi access set <identifiant> [--dest=...] [--proto=tcp] [--ports=...] [--sens=aller|deux] [--libelle=\"...\"]
Les identifiants sont donnés par : sudo wg-pi access list"
      local ligne pact psrc
      ligne=$(access_rows POLICY | awk -F'|' -v i="$id" '$1 == i { print; exit }')
      [[ -n $ligne ]] || die "Aucune règle « $id ». Liste : sudo wg-pi access list"
      IFS="|" read -r _ pact psrc dst proto ports sens libelle <<<"$ligne"
      # On distingue « option absente » de « option vide » : « --ports= » doit pouvoir
      # REMETTRE tous les ports, ce qu'un simple test de non-vacuité rendrait impossible.
      for a in "$@"; do
        case $a in
          --dest=*|--destination=*) dst=${a#*=} ;;
          --proto=*)                proto=${a#*=} ;;
          --ports=*)                ports=${a#*=} ;;
          --sens=*)                 sens=${a#*=} ;;
          --libelle=*)              libelle=${a#*=} ;;
          *) die "Option inconnue : « $a » (--dest, --proto, --ports, --sens, --libelle)." ;;
        esac
      done
      [[ -n $proto ]] || proto=any
      [[ -n $sens ]] || sens=aller
      access_valider_regle "${psrc#grp:}" "$dst" "$proto" "$ports" "$sens"
      access_valid_label "$libelle" ||
        die "Libelle invalide : au plus 60 caracteres, sans barre verticale ni caractere de controle."
      [[ -n $libelle ]] || libelle="$(access_group_label "${psrc#grp:}") → $(access_dest_label_fixe "$dst")"
      # Réécriture EN PLACE, et non suppression puis ajout : la règle garderait son
      # identifiant mais sauterait en bas de la liste, et l'utilisateur qui vient de
      # corriger un port la chercherait là où elle n'est plus.
      {
        while IFS= read -r l; do
          case $l in
            "POLICY|$id|"*) printf '%s\n' "POLICY|$id|$pact|$psrc|$dst|$proto|$ports|$sens|$libelle" ;;
            *)              printf '%s\n' "$l" ;;
          esac
        done < <(access_cat)
      } | access_save || die "Écriture de $ACCESS_FILE impossible."
      ok "Règle $id modifiée : $libelle"
      access_route_note
      access_dns_note
      if [[ $(access_mode) == ouvert ]]; then
        txt "   ${DIM}Le filtrage n'est pas encore actif : cette règle est enregistrée mais ne change rien pour l'instant.${RESET}"
      fi
      access_apply_apres_ecriture
      ;;
    rm|remove|supprimer)
      take_lock
      id=${1-}
      [[ -n $id ]] || die "Usage : wg-pi access rm <identifiant de règle>  (liste : sudo wg-pi access list)"
      access_cat | awk -F'|' -v i="$id" '$1 == "POLICY" && $2 == i { f = 1 } END { exit !f }' ||
        die "Aucune règle « $id »."
      # La DERNIÈRE règle ne se supprime pas tant que le filtrage tourne. Le moteur
      # n'autorise que ce qui est écrit : zéro règle, c'est tout couper. cmd_access_apply
      # refuse donc d'appliquer — et la suppression, elle, avait déjà eu lieu. On se
      # retrouvait avec la règle absente du fichier, l'ANCIENNE encore appliquée dans le
      # noyau (donc l'accès « supprimé » toujours ouvert), et une erreur rouge à l'écran.
      # Rien ne réparait, et au redémarrage suivant il n'y avait plus ni règle ni filtrage.
      #
      # On refuse AVANT d'écrire, et on nomme la seule action qui a du sens.
      if [[ $(access_mode) == filtre ]] &&
         [[ $(access_rows POLICY | awk -F'|' -v i="$id" '$2 == 1 && $1 != i' | grep -c .) -eq 0 ]]; then
        fail "« $id » est la dernière règle active : la supprimer couperait TOUS vos appareils."
        txt "" "Pour tout réouvrir : ${BOLD}sudo wg-pi access off${RESET}" \
            "Pour la remplacer : posez d'abord la nouvelle règle, puis supprimez celle-ci." ""
        return 1
      fi
      access_cat | access_drop POLICY "$id" | access_save || die "Écriture de $ACCESS_FILE impossible."
      ok "Règle « $id » supprimée."
      access_route_note
      access_dns_note
      access_apply_apres_ecriture
      ;;
    check|verifie)
      access_check
      ;;
    plan|essai)
      cmd_access_plan
      ;;
    on|active|activer)
      cmd_access_on "$@"
      ;;
    off|desactive|desactiver)
      cmd_access_off
      ;;
    confirm|confirme|confirmer)
      cmd_access_confirm
      ;;
    *)
      die "Action inconnue : access $action (show, list, allow, set, rm, check, plan, on, off, confirm)"
      ;;
  esac
}

# Aligne le pare-feu installé sur la version du script. Appelée automatiquement par
# « wg-pi update », et proposée par le diagnostic quand une mise à jour venue d'une version
# antérieure n'a pas pu le faire : cette version-là ne connaissait pas cette commande.
# Relevé des mises à jour, en JSON, pour le panneau comme pour le terminal.
#
# Il est MIS EN CACHE parce que le panneau interroge son état en boucle : une requête vers
# GitHub et un fork d'apt à chaque relevé mettraient un Raspberry Pi à genoux. Deux
# horodatages, parce que les deux moitiés n'ont ni le même coût ni les mêmes pannes : ce qui
# se lit localement vaut un quart d'heure, ce qui demande le réseau vaut six heures.
#
# N'ÉCRIT RIEN d'autre que du JSON : ni ok, ni warn, ni info — ils vont tous sur la sortie
# standard, et la moindre ligne parasite ferait échouer la lecture côté Python.
# Le drapeau de redémarrage, dans un relevé déjà en cache. C'est un simple test de
# présence de fichier : il ne coûte rien, et c'est le seul champ qu'il serait absurde de
# laisser périmer — quinze minutes après avoir installé un noyau, l'utilisateur regarde
# justement si son Pi a quelque chose à lui dire.
sys_json_reboot_frais() {
  local j=${1-} r=false
  [[ -f $REBOOT_FILE ]] && r=true
  sed "s/\"reboot\":\(true\|false\)/\"reboot\":$r/" <<<"$j"
}

cmd_sys_json() {
  load_settings
  local force=0 local_force=0 maintenant ts=0 majts=0 ancien="" v dispo etat
  # Trois niveaux, parce que les deux moitiés n'ont ni le même coût ni les mêmes pannes :
  #   (rien)        le cache de quinze minutes, pour le minuteur quotidien ;
  #   --local       on refait la moitié LOCALE (paquets, redémarrage, mises à jour auto)
  #                 et on garde la moitié distante en cache : aucun accès réseau ;
  #   --rafraichir  on refait tout, GitHub compris.
  #
  # « --local » existe parce que le panneau servait le bloc ENTIER depuis le cache : après
  # un « apt full-upgrade » fait à la main, la fenêtre « Mises à jour » continuait d'annoncer
  # les paquets déjà installés, et le redémarrage demandé ne s'y voyait pas du tout. Ouvrir
  # cette fenêtre est un geste délibéré de l'utilisateur : il mérite un relevé vrai, et
  # « apt-get -s upgrade » ne touche pas au réseau.
  case ${1-} in
    --rafraichir) force=1 ;;
    --local)      local_force=1 ;;
  esac
  maintenant=$(date +%s)
  if [[ -r $SYS_FILE ]]; then
    ancien=$(cat "$SYS_FILE" 2>/dev/null)
    ts=$(sed -n 's/.*"ts":\([0-9]*\).*/\1/p' <<<"$ancien")
    majts=$(sed -n 's/.*"maj_ts":\([0-9]*\).*/\1/p' <<<"$ancien")
  fi
  if (( ! force && ! local_force )) && [[ -n $ancien ]] && (( maintenant - ${ts:-0} < 900 )); then
    sys_json_reboot_frais "$ancien"
    return 0
  fi
  # La moitié distante n'est refaite que si elle est vraiment périmée, même quand la moitié
  # locale l'est : interroger GitHub toutes les quinze minutes serait inutile et impoli.
  dispo=$(sed -n 's/.*"maj_version":"\([^"]*\)".*/\1/p' <<<"$ancien")
  etat=$(sed -n 's/.*"maj_etat":"\([^"]*\)".*/\1/p' <<<"$ancien")
  if (( force )) || (( maintenant - ${majts:-0} > 21600 )) || [[ ${etat:-inconnu} == inconnu ]]; then
    majts=$maintenant
    if v=$(depot_version); then
      dispo=$v
      # « inconnu » n'est pas « à jour » : l'adresse de repli peut servir une version en
      # cache jusqu'à cinq minutes, et ne pas savoir doit se dire.
      if version_lt "$WGPI_VERSION" "$v"; then etat=neuf; else etat=ajour; fi
    else
      dispo="" etat=inconnu
      # Périmé plus vite en cas d'échec : une coupure réseau ne doit pas geler le verdict
      # pendant six heures.
      majts=$(( maintenant - 20700 ))
    fi
  fi
  local reboot=false
  [[ -f $REBOOT_FILE ]] && reboot=true
  install -d -m 700 "$SYS_DIR" 2>/dev/null || true
  local json
  json=$(printf '{"ts":%s,"wgpi":"%s","wireguard":"%s","auto":"%s","demande":%s,"paquets":%s,"reboot":%s,"maj_ts":%s,"maj_version":"%s","maj_etat":"%s"}' \
    "$maintenant" "$(json_esc "$WGPI_VERSION")" "$(json_esc "$(wg_tools_version)")" \
    "$(unattended_state)" "$( (( UNATTENDED )) && echo true || echo false)" \
    "$(pending_upgrades)" "$reboot" "${majts:-0}" "$(json_esc "$dispo")" "$(json_esc "${etat:-inconnu}")")
  printf '%s' "$json" | atomic_write "$SYS_FILE" 600 2>/dev/null || true
  printf '%s' "$json"
}

# Appelée par le minuteur quotidien : rafraîchit le relevé, sans rien afficher.
cmd_update_check() { cmd_sys_json --rafraichir >/dev/null; }

# Le relevé LOCAL, pour le panneau : à jour, et sans toucher au réseau.
cmd_sys_local() { cmd_sys_json --local; }

# wg-pi maj-auto on|off : les mises à jour de sécurité du système.
#
# UNATTENDED n'était fixé qu'à l'installation : ensuite, rien ne permettait de les activer,
# de les couper, ni même de savoir si elles tournaient vraiment.
cmd_maj_auto() {
  load_settings
  take_lock
  case ${1-} in
    on|activer)
      setup_unattended || die "Les mises à jour automatiques n'ont pas pu être activées."
      UNATTENDED=1
      save_settings
      ;;
    off|desactiver)
      # On réécrit le fichier avec les clés à zéro au lieu de le supprimer : c'est un fichier
      # de configuration du paquet, que dpkg restaurerait ou dont il demanderait le sort à la
      # prochaine mise à jour d'apt.
      # La liste des paquets continue d être rafraîchie : cette clé-là ne commande aucune
      # installation, et la mettre à zéro figeait le compteur « paquets en attente » du
      # panneau et de « wg-pi check » — on cesserait de savoir ce qui manque, au moment
      # précis où plus rien ne s installe tout seul.
      printf '%s\n' 'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "0";' \
        >/etc/apt/apt.conf.d/20auto-upgrades
      chmod 644 /etc/apt/apt.conf.d/20auto-upgrades
      UNATTENDED=0
      save_settings
      warn "Mises à jour de sécurité automatiques désactivées. Pensez à faire « sudo apt full-upgrade » régulièrement."
      ;;
    *) die "Action inconnue : maj-auto ${1-} (on, off)" ;;
  esac
  rm -f "$SYS_FILE"   # le relevé est périmé : la prochaine lecture le refera
  return 0
}

cmd_fw_sync() {
  load_settings
  [[ -n ${WGPI_LOCKED:-} ]] || take_lock
  # Les minuteurs font partie de la migration, pas seulement le pare-feu. « update » ne
  # rappelle jamais setup_timers — seuls l'installation, « upnp on » et « endpoint » le font —
  # donc sans cette ligne un minuteur ajouté par une nouvelle version ne serait jamais posé
  # sur les installations existantes, et personne ne s'en apercevrait. fw_sync, lui, sort
  # immédiatement quand la génération correspond : il ne peut pas porter cette tâche.
  setup_timers
  fw_sync
}

cmd_json() {
  load_settings
  local -A hs=() rx=() tx=() ep=()
  local pub _psk endpoint _allowed latest r t _ka name ip state mode ip6 enabled net6="" first=1 running=false
  if wg show "$WG_IF" >/dev/null 2>&1; then
    while IFS=$'\t' read -r pub _psk endpoint _allowed latest r t _ka; do
      hs["$pub"]=$latest rx["$pub"]=$r tx["$pub"]=$t ep["$pub"]=$endpoint
    done < <(wg show "$WG_IF" dump | tail -n +2)
  fi
  wg_running && running=true
  (( IPV6_ON )) && net6="${WG_NET6}/64"
  printf '{"version":"%s","running":%s,"endpoint":"%s","port":%s,"net":"%s","net6":"%s","dns":"%s","keepalive":%s,' \
    "$WGPI_VERSION" "$running" "$(endpoint_str)" "$WG_PORT" "$WG_NET4.0/24" "$net6" "$CLIENT_DNS" "$KEEPALIVE"
  # Le redémarrage demandé voyage avec l'état, et non avec le relevé des mises à jour :
  # c'est un test de présence de fichier, donc gratuit, et le panneau doit pouvoir le dire
  # sur TOUS ses écrans. Il ne se voyait que dans la fenêtre « Mises à jour », qu'il faut
  # ouvrir exprès — « wg-pi check » le disait, le panneau le taisait.
  local reboot=false
  [[ -f $REBOOT_FILE ]] && reboot=true
  printf '"pubkey":"%s","lan_ip":"%s","lan_net":"%s","default_route":"%s","reboot":%s,"now":%s,"peers":[' \
    "$SERVER_PUBKEY" "$LAN_IP" "$LAN_NET" "$DEFAULT_ROUTE" "$reboot" "$(date +%s)"
  while read -r name ip pub state; do
    mode=$(client_route_mode "$name")
    ip6=""
    (( IPV6_ON )) && ip6="${WG_NET6}${ip##*.}"
    enabled=true
    [[ $state == off ]] && enabled=false
    (( first )) || printf ','
    first=0
    printf '{"name":"%s","ip":"%s","ip6":"%s","pub":"%s","enabled":%s,"mode":"%s","handshake":%s,"rx":%s,"tx":%s,"endpoint":"%s","groupes":%s}' \
      "$(json_esc "$name")" "$ip" "$ip6" "$pub" "$enabled" "$mode" "${hs["$pub"]:-0}" "${rx["$pub"]:-0}" "${tx["$pub"]:-0}" \
      "$(json_esc "${ep["$pub"]:-}")" "$(access_json_device_groups "$name")"
  done < <(peers_table)
  printf '],"acces":%s}\n' "$(access_json)"
}

# Application web (Python 3, bibliothèque standard uniquement)
web_app_source() {
  cat <<'PYEOF'
#!/usr/bin/env python3
# Interface web de wg-pi, écrite et lancée par « wg-pi web-serve » (service wg-pi-web).
# Bibliothèque standard uniquement. Toutes les modifications passent par la commande wg-pi :
# le terminal et le navigateur voient donc toujours les mêmes appareils.
import hashlib
import hmac
import html
import http.server
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import socketserver
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse

VERSION = os.environ.get("WGPI_VERSION", "?")
PORT = int(os.environ.get("WGPI_WEB_PORT", "51821"))
WGPI = os.environ.get("WGPI_BIN", "/usr/local/sbin/wg-pi")
CONF = os.environ.get("WGPI_WEB_CONF", "/etc/wg-pi/web.conf")
WEB_DIR = os.environ.get("WGPI_WEB_DIR", "/etc/wg-pi/web")
CLIENTS = os.environ.get("WGPI_CLIENTS", "/etc/wg-pi/clients")
WG_IF = os.environ.get("WGPI_WG_IF", "wg0")
# Posé par les mises à jour quand un paquet déjà installé ne prendra effet qu'au
# redémarrage. Passé par le service, comme les autres chemins, pour qu'une instance de
# développement puisse le déplacer.
REBOOT_FILE = os.environ.get("WGPI_REBOOT_FILE", "/run/reboot-required")
# Adresse du Pi dans le VPN et réseau du VPN, pour la porte du réveil. Passés par le service
# et JAMAIS analysés ici, à l'import : une valeur vide ou abîmée ne doit pas empêcher le
# panneau de démarrer.
VPN_ADDR = os.environ.get("WGPI_VPN_ADDR", "")
VPN_NET = os.environ.get("WGPI_VPN_NET", "")
COOKIE = "wgpi_session"
SESSION_TTL = 12 * 3600
MAX_FAILS = 5
BLOCK_SECONDS = 300
CACHE_SECONDS = 30
ETAT_SECONDS = 10   # état des ressources réveillables (« wg-pi wake --etat »)
# Pendant ETAT_SUIVI secondes après un réveil réussi, la page relit l'état toutes les 3 s :
# le cache tombe alors à ETAT_SECONDS_SUIVI, sinon il lui rendrait trois fois le même relevé.
ETAT_SECONDS_SUIVI = 3
ETAT_SUIVI = 120
NAME_RE = re.compile(r"[A-Za-z0-9_-]{1,15}")
NEW_NAME_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_-]{0,14}")  # pas de « - » en tête (pris pour une option)
# Identifiants et destinations des règles. Jamais de « - » en tête : wg-pi recevrait
# l'argument comme une option. Les motifs reprennent ceux du script, volontairement.
ACCES_ID_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_-]{0,14}")
DEST_RE = re.compile(r"tout|internet|maison|pi|(?:res|grp):[A-Za-z0-9_][A-Za-z0-9_-]{0,14}")
PORTS_RE = re.compile(r"[0-9]{1,5}(?:-[0-9]{1,5})?(?:,[0-9]{1,5}(?:-[0-9]{1,5})?)*")
CIBLE_RE = re.compile(r"[0-9a-fA-F:.]{2,45}(?:/[0-9]{1,3})?")
# Les tirets sont acceptés ici — Windows écrit les MAC ainsi — et le CLI normalise en
# deux-points avant d'écrire. Côté bash, access_valid_mac est plus strict : il refuse une
# adresse IP, parce que c'est lui qui détecte une barre verticale glissée dans un libellé.
MAC_RE = re.compile(r"(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}")


def valider_regle(body):
    """Contrôle de FORME d'une règle. Rend (champs, erreur) ; erreur vaut None si tout va bien.

    Rend un dictionnaire de champs et NON une liste d'arguments : la création n'ajoute
    --ports et --libelle que s'ils sont renseignés, alors que la modification les passe
    toujours, même vides — c'est le seul moyen d'annuler une restriction depuis le
    panneau. Une fonction qui rendrait des arguments effacerait cette différence.

    Le contrôle de FOND reste celui du CLI : lui seul connaît les groupes, les ressources
    et le budget de ports du pare-feu."""
    src = str(body.get("source", "")).strip()
    dst = str(body.get("destination", "")).strip()
    proto = str(body.get("proto", "any")).strip() or "any"
    ports = str(body.get("ports", "")).strip()
    sens = str(body.get("sens", "aller")).strip() or "aller"
    lib = str(body.get("libelle", "")).strip()
    if not ACCES_ID_RE.fullmatch(src):
        return None, "Groupe source invalide."
    if not DEST_RE.fullmatch(dst):
        return None, "Destination invalide."
    if proto not in ("any", "tcp", "udp", "tcpudp", "icmp"):
        return None, "Protocole invalide."
    if sens not in ("aller", "deux"):
        return None, "Sens invalide."
    if ports and not PORTS_RE.fullmatch(ports):
        return None, "Liste de ports invalide. Exemples : 445 ou 445,5000-5001."
    if not libelle_ok(lib):
        return None, "Libellé invalide : au plus 60 caractères, sans barre verticale."
    return {"src": src, "dst": dst, "proto": proto, "ports": ports, "sens": sens, "lib": lib}, None
REGLE_ID_RE = re.compile(r"[A-Za-z0-9_-]{1,16}")


def libelle_ok(v):
    """La barre verticale est le séparateur d'access.conf : elle n'entre pas dans un libellé."""
    return len(v) <= 60 and "|" not in v and all(32 <= ord(c) != 127 for c in v)
# Seuls le réseau local, le VPN et la machine elle-même peuvent joindre le panneau
ALLOWED_NETS = [ipaddress.ip_network(n) for n in (
    "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10")]
CSP = ("default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'; script-src 'self'; "
       "connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")

sessions = {}   # jeton -> {"expires": horodatage, "csrf": jeton anti-CSRF, "role": admin|lecture}
failures = {}   # ip -> (échecs, bloqué jusqu'à)
lock = threading.Lock()
login_lock = threading.Lock()   # une vérification de mot de passe à la fois (limite le débit des essais)
cache = {"time": 0.0, "data": None}   # dernier « wg-pi json » (appareils, réglages)
cache_lock = threading.Lock()
# Dernier « wg-pi wake --etat ». Ses verrous sont les SIENS, jamais cache_lock : une sonde
# dure jusqu'à une seconde, et /api/state, interrogé en boucle, ne doit pas l'attendre.
# etat_lock : une seule sonde à la fois. etat_court : quelques instructions seulement, pour
# lire ou écrire le résultat et sa génération — c'est le seul que prend invalider_etat.
# « reveil » : l'heure (monotone) du dernier réveil réussi, ou None.
etat = {"time": 0.0, "data": None, "generation": 0, "reveil": None}
etat_lock = threading.Lock()
etat_court = threading.Lock()
esc = html.escape

# Réveil à distance. Le compte de consultation peut réveiller une ressource : envoyer un
# paquet de réveil ne modifie aucune configuration. Le garde unique de do_POST laisse donc
# passer cette liste blanche EXACTE, et elle seule, en correspondance complète : ni
# sous-chemin, ni gestion de la clé (sous /api/cle-reveil/, volontairement hors de cette
# liste). Toute route posée sous /api/reveil/ serait permise à ce compte : il n'y en a
# aucune autre.
LECTURE_PERMIS = re.compile(r"/api/logout|/api/reveil/[A-Za-z0-9_][A-Za-z0-9_-]{0,14}")
# La seule adresse servie par la porte du raccourci (HTTP simple, dans le tunnel seulement)
REVEIL_RE = re.compile(r"/api/v1/reveil/([A-Za-z0-9_][A-Za-z0-9_-]{0,14})")
ANTI_RAFALE = 5   # secondes : un raccourci déclenché deux fois de suite n'envoie qu'un réveil
# La réponse fixe de la porte quand l'envoi échoue côté Pi : elle renvoie à un diagnostic que
# l'on peut lancer. Le détail va au journal du service (journalctl -u wg-pi-web).
ECHEC_ENVOI = "Échec de l'envoi : lancez sudo wg-pi check sur le Pi."


def permis_en_lecture(path):
    """Vrai si le compte de consultation a droit à ce POST (liste blanche exacte)."""
    return LECTURE_PERMIS.fullmatch(path) is not None


def bearer(valeur):
    """La clé d'un en-tête « Authorization: Bearer <clé> », ou None.

    Le schéma est reconnu sans tenir compte de la casse et les espaces autour de la clé
    sont retirés : les applications de raccourcis ne sont pas toutes rigoureuses. Un autre
    schéma, une clé vide ou contenant une espace donnent None."""
    morceaux = (valeur or "").split(None, 1)
    if len(morceaux) != 2 or morceaux[0].lower() != "bearer":
        return None
    cle = morceaux[1].strip()
    if not cle or any(c.isspace() for c in cle):
        return None
    return cle


def cle_reveil_valide(cle, stockee):
    """La clé correspond-elle à l'empreinte wake_key écrite par le CLI dans web.conf ?

    « sha256$<hex> » : clé générée, assez longue pour qu'une empreinte rapide suffise.
    « pbkdf2_sha256$… » : clé choisie, vérifiée comme les mots de passe du panneau.
    Toute autre forme est refusée."""
    stockee = stockee or ""
    if stockee.startswith("sha256$"):
        calc = hashlib.sha256(cle.encode("utf-8")).hexdigest()
        # En octets : compare_digest refuse une chaîne non ASCII (web.conf abîmé)
        return hmac.compare_digest(calc.encode(), stockee[len("sha256$"):].encode("utf-8"))
    if stockee.startswith("pbkdf2_sha256$"):
        return _verify(stockee, cle)
    return False


class Porte:
    """Les règles de la porte du raccourci, sans aucun réseau : le gestionnaire lui passe la
    requête et reçoit (statut, texte, ressource à réveiller ou None). Le statut 0 veut dire
    « fermer la connexion sans répondre ».

    Son compteur d'essais est le SIEN, avec ses propres verrous : rien de commun avec la
    connexion au panneau (failures, lock, login_lock). Un raccourci qui se trompe de clé ne
    peut pas bloquer la connexion au panneau, ni l'inverse."""

    def __init__(self, reseau, adresse, pause=1.0):
        self.reseau = ipaddress.ip_network(reseau, strict=False)
        self.adresse = adresse
        self.pause = pause
        self.echecs = {}     # ip -> (essais comptés, jusqu'à) ; bloquée dès MAX_FAILS essais
        self.derniers = {}   # ressource -> horodatage du dernier réveil envoyé
        self._verrou = threading.Lock()       # protège echecs et derniers
        self._verrou_cle = threading.Lock()   # une vérification PBKDF2 à la fois
        self.en_cours = threading.BoundedSemaphore(2)   # au plus deux « wg-pi wake » en parallèle

    def _purger(self, maintenant):
        """Oublie les essais et blocages échus, et les réveils sortis de l'anti-rafale.
        À appeler sous self._verrou."""
        for ip in [ip for ip, (_, jusqua) in self.echecs.items() if jusqua <= maintenant]:
            del self.echecs[ip]
        for rid in [rid for rid, t in self.derniers.items() if maintenant - t >= ANTI_RAFALE]:
            del self.derniers[rid]

    def _attente(self, ip, maintenant):
        """Minutes de blocage restantes pour cette adresse (0 : pas bloquée).
        À appeler sous self._verrou."""
        n, jusqua = self.echecs.get(ip, (0, 0))
        if n < MAX_FAILS or jusqua <= maintenant:
            return 0
        return int(-(-(jusqua - maintenant) // 60))   # arrondi au-dessus : jamais « 0 min »

    def controler(self, methode, chemin, ip, hote, entetes, conf, ressources, maintenant):
        """Les contrôles de la conception, dans cet ordre. « entetes » se lit comme un
        dictionnaire insensible à la casse ; « ressources » est une fonction sans argument
        rendant {id: libellé} des ressources avec MAC, appelée seulement une fois la clé
        reconnue : sans la clé, la porte ne dit rien de ce qui existe."""
        with self._verrou:
            self._purger(maintenant)
        # 1. Hors du VPN : on ferme sans répondre, et rien n'est compté
        try:
            dans_vpn = ipaddress.ip_address(ip) in self.reseau
        except ValueError:
            dans_vpn = False
        if not dans_vpn:
            return 0, "", None
        # 2. Host : l'adresse du Pi dans le VPN, avec ou sans le port. Bloque le « DNS
        #    rebinding » d'une page web qui viserait la porte sous un autre nom.
        #    Le port en nombre, comme porte_tick qui l'écoute : « 05182 » recopié à la main
        #    dans web.conf écoute sur 5182, et c'est ce que le téléphone envoie.
        hotes = {self.adresse}
        try:
            hotes.add(f"{self.adresse}:{int(conf.get('porte_reveil', ''))}")
        except ValueError:
            pass
        if hote not in hotes:
            return 404, "Adresse inconnue.", None
        # 3. Les signes d'un navigateur : les applications de raccourcis n'en envoient pas
        noms = [k.lower() for k in entetes.keys()]
        if any(n in ("origin", "cookie") or n.startswith("sec-fetch-") for n in noms):
            return 403, "Requête refusée : elle vient d'un navigateur.", None
        # 4. L'adresse, puis la méthode : les deux applications partent en GET par défaut
        m = REVEIL_RE.fullmatch(chemin or "")
        if not m:
            return 404, "Adresse inconnue.", None
        if methode != "POST":
            return 405, "Choisissez la méthode POST dans le raccourci.", None
        rid = m.group(1)
        # 5. Blocage en cours pour cette adresse
        with self._verrou:
            attente = self._attente(ip, maintenant)
        if attente:
            return 429, f"Trop d'essais : réessayez dans {attente} min.", None
        # 6. Aucune clé : la porte ne devrait plus écouter, mais web.conf a pu changer entre-temps
        stockee = conf.get("wake_key", "")
        if not stockee:
            return 403, "Le réveil par raccourci est désactivé : créez une clé dans l'onglet Serveur du panneau.", None
        # 7. En-tête absent ou mal formé : une erreur de recopie, pas un essai. Rien n'est compté.
        cle = bearer(entetes.get("Authorization"))
        if cle is None:
            return 401, "En-tête Authorization absent ou mal formé (attendu : Bearer <clé>).", None
        # 8. L'essai est compté AVANT la vérification, sous le verrou, et le blocage revérifié
        #    dans la même section : des requêtes parallèles ne contournent pas la limite.
        with self._verrou:
            attente = self._attente(ip, maintenant)
            if not attente:
                n = self.echecs.get(ip, (0, 0))[0] + 1
                self.echecs[ip] = (n, maintenant + BLOCK_SECONDS)
        if attente:
            return 429, f"Trop d'essais : réessayez dans {attente} min.", None
        if stockee.startswith("pbkdf2_sha256$"):
            # Verrou PROPRE à la porte, pris avec un délai, jamais login_lock : le réveil ne
            # doit pas pouvoir bloquer la connexion au panneau, ni l'inverse.
            if not self._verrou_cle.acquire(timeout=3):
                return 503, "Le Pi est occupé, réessayez dans un instant.", None
            try:
                bonne = cle_reveil_valide(cle, stockee)
            finally:
                self._verrou_cle.release()
        else:
            bonne = cle_reveil_valide(cle, stockee)
        if not bonne:
            time.sleep(self.pause)
            return 401, "Clé de réveil incorrecte.", None
        with self._verrou:
            self.echecs.pop(ip, None)   # bonne clé : le compteur de cette adresse repart de zéro
        # 9. Seulement maintenant, la ressource
        res = ressources()
        if rid not in res:
            return 404, "Ressource inconnue ou sans adresse MAC.", None
        # 10 et 11. Anti-rafale : un raccourci déclenché deux fois n'envoie pas deux réveils.
        #    Vérifier ET réserver dans la même section : un second appui qui arrive pendant
        #    que le premier « wg-pi wake » tourne encore trouve la réservation et s'arrête là.
        #    Le gestionnaire envoie ; il n'appelle oublier_reveil que si l'envoi ÉCHOUE, pour
        #    qu'un nouvel essai passe aussitôt.
        with self._verrou:
            dernier = self.derniers.get(rid)
            if dernier is not None and maintenant - dernier < ANTI_RAFALE:
                return 200, "Réveil déjà envoyé il y a quelques secondes.", None
            self.derniers[rid] = maintenant
        return 200, f"Paquet de réveil envoyé à {res[rid]}.", rid

    def noter_reveil(self, rid, maintenant):
        """Retient l'heure du réveil de cette ressource, pour l'anti-rafale (controler le fait
        déjà quand il rend une ressource à réveiller)."""
        with self._verrou:
            self.derniers[rid] = maintenant

    def oublier_reveil(self, rid):
        """Lève la réservation de l'anti-rafale : l'envoi a échoué, un nouvel essai doit passer."""
        with self._verrou:
            self.derniers.pop(rid, None)


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def read_conf():
    conf = {}
    try:
        with open(CONF, encoding="utf-8") as f:
            for line in f:
                key, sep, value = line.strip().partition("=")
                if sep:
                    conf[key] = value
    except OSError:
        pass
    return conf


def _verify(stored, password):
    try:
        algo, rounds, salt, digest = (stored or "").split("$")
        if algo != "pbkdf2_sha256":
            return False
        calc = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt), int(rounds)).hex()
        return hmac.compare_digest(calc.encode(), digest.encode())
    except ValueError:
        return False


def check_password(password):
    return check_password_role(password) is not None


def check_password_role(password):
    """Rend « admin », « lecture », ou None.

    L'empreinte de consultation n'est calculée QUE si celle de l'administrateur a
    échoué. Le conseil habituel serait de calculer les deux systématiquement pour
    aplatir le temps de réponse, mais PBKDF2-SHA256 tourne ici à 200 000 itérations :
    sur un Pi 1 en ARMv6 c'est de l'ordre de la seconde, et en calculer deux doublerait
    le temps de connexion POUR TOUT LE MONDE, sous un verrou qui sérialise déjà les
    essais. Ce qui fuit alors — « un second mot de passe existe » — n'a aucune valeur
    pour un attaquant déjà limité aux réseaux privés et à 5 essais par 5 minutes, et le
    time.sleep(1) du chemin d'échec masque l'écart.
    """
    conf = read_conf()
    if _verify(conf.get("password", ""), password):
        return "admin"
    ro = conf.get("password_ro", "")
    if ro and _verify(ro, password):
        return "lecture"
    return None


def same(a, b):
    return hmac.compare_digest(a.encode("utf-8"), b.encode("utf-8"))


def compter_essai(ip, maintenant):
    """Compte un essai de connexion de cette adresse et rend l'échéance du blocage en cours,
    ou 0 s'il n'y en a pas — l'essai est alors compté. Pendant un blocage, il ne l'est pas.

    Appelé AVANT toute vérification, sous le verrou : des requêtes envoyées en parallèle ne
    peuvent pas contourner le blocage. Le même compteur sert à la connexion et au choix de
    la clé de réveil : ce choix compare la clé aux mots de passe du panneau, et ne doit pas
    devenir un moyen de les deviner sans limite."""
    with lock:
        fails, until = failures.get(ip, (0, 0))
        if until <= maintenant:
            fails += 1
            failures[ip] = (0, maintenant + BLOCK_SECONDS) if fails >= MAX_FAILS else (fails, 0)
    return until if until > maintenant else 0


def run_wgpi(*args, timeout=90, sans_appliquer=False, entree=None):
    env = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
           "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"}
    # Le panneau applique lui-même, UNE SEULE FOIS pour tout un lot : voir la docstring
    # d'appliquer_acces. Sans ce drapeau, la CLI appliquait aussi après chaque écriture,
    # donc deux fois pour une règle (trois pour un lot de deux) — et l'instantané de
    # secours était pris après que la règle était déjà en vigueur.
    if sans_appliquer:
        env["WGPI_SANS_APPLY"] = "1"
    # Un secret (la clé de réveil choisie) passe par l'entrée standard : un argument se lit
    # dans « ps » par n'importe quel compte du Pi. Sans entrée, /dev/null, comme toujours :
    # une commande qui poserait une question échoue au lieu d'attendre.
    flux = {"input": entree} if entree is not None else {"stdin": subprocess.DEVNULL}
    try:
        return subprocess.run([WGPI, *args], capture_output=True,
                              text=True, timeout=timeout, env=env, **flux)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(args, 1, "", "wg-pi ne répond pas (délai dépassé).")


def message_erreur(r):
    """Le refus du CLI et son EXPLICATION ne sortent pas au même endroit.

    « fail » écrit sur la sortie d'erreur, « txt » sur la sortie standard. Ne lire que la
    première laissait le panneau afficher le « non » sans le « pourquoi » ni le « comment
    faire » — précisément ce qui manque quand on est bloqué devant une fenêtre de
    confirmation. chr(10) plutôt qu'un littéral : ce fichier traverse un heredoc, et les
    séquences d'échappement y ont déjà été une source d'ennuis."""
    morceaux = [m for m in (r.stderr, r.stdout) if m and m.strip()]
    return clean_message(chr(10).join(morceaux))


def clean_message(text):
    text = re.sub(r"\x1b\[[0-9;]*m", "", text or "")
    lines = [line.strip().lstrip("✖⚠✔➜").strip() for line in text.splitlines() if line.strip()]
    return " ".join(lines)[:400] or "Erreur inconnue."


def load_base(force=False):
    """Appareils et réglages (« wg-pi json »), relus toutes les 30 s ou après une modification."""
    with cache_lock:
        if force or cache["data"] is None or time.time() - cache["time"] > CACHE_SECONDS:
            r = run_wgpi("json", timeout=30)
            if r.returncode != 0:
                raise RuntimeError(message_erreur(r))
            cache["data"] = json.loads(r.stdout)
            cache["time"] = time.time()
        return cache["data"]


def invalidate():
    with cache_lock:
        cache["data"] = None


def etat_reveil():
    """L'état des ressources réveillables (« wg-pi wake --etat ») : [{"id", "etat"}…].

    Gardé ETAT_SECONDS : le panneau l'interroge toutes les quelques secondes, et chaque
    relevé envoie des requêtes ARP sur le réseau de la maison. ETAT_SECONDS_SUIVI seulement
    pendant les ETAT_SUIVI secondes qui suivent un réveil réussi, quand la page guette la
    machine qui démarre. Une seule sonde à la fois (etat_lock) : les requêtes arrivées
    pendant ce temps attendent son résultat au lieu d'en lancer une en même temps. L'âge
    d'un relevé compte depuis le DÉBUT de sa sonde : compté depuis la fin, une sonde de 2 s
    repoussait le relevé suivant à 5 s, et la page, qui revient toutes les 3 s pendant le
    suivi, n'en voyait un nouveau qu'une fois sur deux. Deux sondes commencent donc
    toujours à au moins cette durée d'écart, même si l'une dure plus longtemps qu'elle.
    Lève RuntimeError si la commande échoue."""
    with etat_lock:
        with etat_court:
            maintenant = time.monotonic()
            duree = ETAT_SECONDS
            if etat["reveil"] is not None and maintenant - etat["reveil"] < ETAT_SUIVI:
                duree = ETAT_SECONDS_SUIVI
            if etat["data"] is not None and maintenant - etat["time"] < duree:
                return etat["data"]
            generation = etat["generation"]
        debut = time.monotonic()
        r = run_wgpi("wake", "--etat", timeout=10)
        if r.returncode != 0:
            raise RuntimeError(message_erreur(r))
        try:
            data = json.loads(r.stdout)
        except ValueError:
            data = None
        if not isinstance(data, list):
            raise RuntimeError("État du réveil illisible.")
        with etat_court:
            # Un réveil arrivé PENDANT la sonde : ce relevé date d'avant lui. On le rend à
            # qui l'a demandé, mais on ne le garde pas : le suivant sondera à nouveau.
            if etat["generation"] == generation:
                etat["data"], etat["time"] = data, debut
        return data


def invalider_etat():
    """Oublie l'état du réveil, après un réveil réussi, et ouvre la période de suivi (cache
    court). Ne prend que le verrou court : la réponse au réveil n'attend JAMAIS une sonde en
    cours, et la génération incrémentée empêche cette sonde, commencée avant, d'écrire son
    résultat."""
    with etat_court:
        etat["generation"] += 1
        etat["data"] = None
        etat["reveil"] = time.monotonic()


def wg_live():
    """Compteurs en direct (rapide, appelé à chaque rafraîchissement) : clé publique -> état."""
    try:
        r = subprocess.run(["wg", "show", WG_IF, "dump"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    live = {}
    for line in r.stdout.splitlines()[1:]:
        f = line.split("\t")
        if len(f) >= 7:
            try:
                live[f[0]] = (f[2], int(f[4]), int(f[5]), int(f[6]))
            except ValueError:
                pass
    return live


def get_state():
    base = load_base()
    live = wg_live()
    now = int(time.time())
    peers, online = [], 0
    for p in base.get("peers", []):
        endpoint, hs, rx, tx = (live or {}).get(p.get("pub"), ("", 0, 0, 0))
        enabled = bool(p.get("enabled", True))
        age = now - hs if hs else None
        connected = enabled and age is not None and age < 180
        online += 1 if connected else 0
        peers.append({"name": p.get("name", ""), "ip": p.get("ip", ""), "ip6": p.get("ip6", ""),
                      "mode": p.get("mode", "full"), "enabled": enabled, "connected": connected,
                      "age": age, "rx": rx, "tx": tx,
                      "groupes": p.get("groupes", []),
                      "endpoint": "" if endpoint in ("", "(none)") else endpoint})
    server = {k: base.get(k, "") for k in ("version", "endpoint", "port", "net", "net6", "dns",
                                            "keepalive", "pubkey", "lan_net", "default_route")}
    server.update({"running": live is not None, "online": online, "total": len(peers)})
    # La vue d'acces est resolue par la commande wg-pi : le panneau n'evalue rien, il
    # affiche. Dupliquer l'evaluation en JavaScript ferait deriver les deux, et la vue
    # finirait par annoncer un cloisonnement que le pare-feu n'applique pas.
    # Le redémarrage demandé est lu À CHAQUE relevé, hors du cache de trente secondes :
    # c'est un test de présence de fichier, donc gratuit, et c'est exactement ce que fait
    # déjà wg_live() juste au-dessus. « wg-pi json » le porte aussi — les deux lisent le
    # MÊME fichier, ils ne peuvent donc pas se contredire.
    return {"server": server, "peers": peers, "acces": base.get("acces", {}),
            "reboot": os.path.exists(REBOOT_FILE),
            "time": time.time()}


def acces_vue(force=False):
    """La vue d'accès déjà résolue par « wg-pi json » : mode, groupes, ressources.

    « force » relit sans passer par le cache de trente secondes. À réserver aux garde-fous
    d'unicité : décider qu'un nom est libre d'après un relevé vieux d'une demi-minute,
    c'est accepter de repointer les règles d'une ressource créée entre-temps."""
    try:
        return load_base(force=force).get("acces") or {}
    except Exception:
        return {}


def acces_actif():
    """Le filtrage tourne-t-il ? Une règle écrite pendant qu'il tourne ne vaut rien
    tant qu'elle n'est pas poussée dans le noyau."""
    return acces_vue().get("mode") == "filtre"


def avertissements(texte):
    """Les « warn » du CLI sortent sur la SORTIE STANDARD, mêlés aux messages de succès.

    clean_message() aplatit tout et retire les marqueurs : il ne sait donc pas distinguer
    un avertissement d'un succès. On relit le texte brut pour ne garder que les lignes
    marquées, car ce sont les seules qui apprennent quelque chose au panneau — qu'une
    ressource est hors du réseau de la maison, ou qu'une règle va bloquer le DNS de la
    box. Les jeter, c'était laisser l'utilisateur découvrir le problème par lui-même."""
    propre = re.sub(r"\x1b\[[0-9;]*m", "", texte or "")
    gardes = [l.strip().lstrip("⚠").strip()
              for l in propre.splitlines() if l.strip().startswith("⚠")]
    return " ".join(g for g in gardes if g)[:400]


def client_conf_path(name):
    if not NAME_RE.fullmatch(name or ""):
        return None
    path = os.path.join(CLIENTS, name + ".conf")
    return path if os.path.isfile(path) else None


def qr_png(path):
    with open(path, "rb") as f:
        data = f.read()
    try:
        r = subprocess.run(["qrencode", "-t", "PNG", "-s", "8", "-m", "2", "-o", "-"], input=data,
                           capture_output=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return b""
    return r.stdout if r.returncode == 0 else b""


# Emblème officiel de WireGuard (tracés repris tels quels de https://www.wireguard.com/img/wireguard.svg).
# Le dragon est une découpe : un disque blanc derrière le garde blanc sur fond sombre, sans toucher au logo.
# « WireGuard » et le logo « WireGuard » sont des marques déposées de Jason A. Donenfeld.
WG_PATHS = (
    "m301.28 145.56s6.9396-145.56-153.04-145.56c-141.48 0-145.9 139.63-145.9 139.63s-20.811 160.37 149.16 160.37c163.02 0 149.78-154.44 149.78-154.44zm-197.8-50.863c30.017-18.364 68.366-7.1401 82.735 20.476 2.7233 5.2338 3.0694 13.291 1.3447 18.782-5.9546 18.956-20.014 29.587-39.312 34.103 5.6892-4.8707 10.218-10.394 11.659-18.025a26.402 26.402 0 0 0-4.5425-20.956 26.76 26.76 0 0 0-30.811-9.3892c-11.881 4.5111-18.389 15.354-17.216 28.683 1.0898 12.381 10.484 20.405 28.061 23.453-2.627 1.3904-4.6503 2.4144-6.6299 3.5172a63.918 63.918 0 0 0-20.544 17.868c-1.7839 2.4084-3.0104 2.6024-5.727 0.94116-35.338-21.61-37.609-75.844 0.98226-99.453zm-26.449 133.53c-5.6769 1.441-11.178 3.5742-16.981 5.4775 2.8385-19.151 25.265-36.788 44.23-34.776a48.881 48.881 0 0 0-9.242 25.893c-6.302 1.1606-12.241 1.9414-18.007 3.405zm120.79-186.98c5.6099 0.20612 11.23 0.12091 16.844 0.25378a29.052 29.052 0 0 1 4.1674 0.58069 40.607 40.607 0 0 1-4.2357 5.4332c-2.007 1.8701-4.2745 3.6986-7.1661 0.856-0.6955-0.68372-2.3386-0.52679-3.5487-0.54272-5.5823-0.07336-11.172-0.25177-16.746-0.04132a104.04 104.04 0 0 0-14.425 1.473c-0.89368 0.16046-2.2299 3.1315-1.8191 4.227 0.9693 2.5853 2.3833 5.4363 4.4779 7.0898 7.7403 6.11 15.972 11.596 23.748 17.664 7.556 5.8966 14.589 12.358 18.875 21.253 5.5843 11.59 5.747 23.743 3.3388 35.95-4.0203 20.378-14.333 37.261-31.032 49.524-6.7288 4.941-15.06 7.7451-22.767 11.295-6.778 3.1225-13.755 5.8115-20.549 8.9008-12.249 5.5695-19.133 18.865-17.108 32.688 1.8585 12.685 12.987 23.271 25.735 25.456 15.292 2.6216 31.071-7.3163 34.812-22.86 4.2067-17.478-5.2898-33.083-23.065-37.813-0.78271-0.20831-1.5684-0.40552-3.2012-0.8269 4.7549-2.1245 8.8614-3.6381 12.653-5.7244q9.9213-5.4594 19.481-11.562c1.8742-1.199 2.8868-1.1996 4.4852 0.18225 12.225 10.57 19.518 23.718 21.563 39.839 3.3845 26.684-9.2471 51.198-33.072 63.762-36.86 19.439-81.965-2.6864-90.106-43.552-6.9738-35.003 17.73-66.754 47.462-72.884 12.787-2.6364 24.48-7.9596 33.57-17.807 5.8652-6.3541 8.7084-11.806 9.6772-14.266a39.565 39.565 0 0 0 2.7211-14.469 33.867 33.867 0 0 0-2.9654-12.398c-3.104-7.075-14.995-18.33-17.939-20.704l-28-21.921c-0.98761-0.81256-2.0994-0.75366-4.5079-0.59045-2.8611 0.19391-10.175 0.59888-13.331-0.22815 2.553-1.9321 9.5132-4.7451 12.502-7.007-9.0734-6.1297-19.43-3.9158-28.941-5.7461 2.1992-4.0959 13.081-10.39 19.27-11.091a91.533 91.533 0 0 0-1.6876-10.281c-0.37781-1.3917-1.9312-2.7408-3.2864-3.5355-3.286-1.9267-6.7694-3.5167-10.549-5.4327a21.936 21.936 0 0 1 11.332-3.5055 42.316 42.316 0 0 1 11.348 1.1056c6.7422 1.5405 12.124 0.53491 17.488-4.048-4.222-1.7002-8.4435-3.2535-12.538-5.0907a123.04 123.04 0 0 1-11.779-6.1583c10.622 1.4755 20.896 5.4585 31.757 4.0034q0.1387-0.74048 0.27728-1.4809c-8.1194-1.8899-16.239-3.7798-25.229-5.8724 15.04-1.3769 29.042-1.604 42.301 4.8541 3.731 1.8173 7.6348 3.3215 11.211 5.3972 1.7443 1.0124 2.9186 3.0078 4.3496 4.5594 1.1366 1.2325 2.0495 2.8837 3.446 3.6264 5.3 2.8184 11.134 2.9291 17.078 2.7879 0.04443-0.67694 0.08606-1.3114 0.1308-1.9933 5.9821 1.8693 12.715 8.7679 12.704 13.806-9.6911 0-19.374-0.037-29.056 0.05389-1.0348 0.0097-2.0626 0.76563-3.0936 1.1754 0.97986 0.57067 1.9428 1.5994 2.9423 1.6362z",
    "m185.32 26.906a1.4806 1.4806 0 0 0-0.18927 2.3686 2.2326 2.2326 0 0 0 3.0724 0.8219c0.9328-0.47052 1.8478-0.97137 2.975-1.5665-0.9079-0.775-1.6362-1.4148-2.3857-2.0324-1.318-1.086-2.411-0.40386-3.4724 0.40833z",
)
LOGO = ('<svg class="logo" viewBox="-2 -2 305 304" aria-hidden="true"><circle cx="150" cy="150" r="146" fill="#fff"/>'
        + "".join(f'<path fill="#88171a" transform="translate(-1.5394)" d="{d}"/>' for d in WG_PATHS) + '</svg>')
FAVICON = "data:image/svg+xml," + urllib.parse.quote(LOGO.replace('class="logo" ', 'xmlns="http://www.w3.org/2000/svg" '))
TRADEMARK = ('« WireGuard » et le logo « WireGuard » sont des marques déposées de Jason A. Donenfeld · '
             '<a href="https://www.wireguard.com/" target="_blank" rel="noopener noreferrer">wireguard.com</a>')

DARK = ("--bg:#0d0f12;--card:#16191e;--soft:#1d2127;--text:#e7e9ec;--muted:#98a2b3;--line:#282d35;"
        "--accent:#e5484d;--accent-2:#f05b60;--accent-soft:#2d1618;--on-accent:#16191e;--ok:#3ccb7f;--ok-soft:#10291c;--bad:#f97066;--bad-soft:#2c1412;"
        "--g1:#60a5fa;--g2:#34d399;--g3:#fbbf24;--g4:#a78bfa;--g5:#22d3ee;--g6:#f472b6;"
        "--warn:#fb923c;--shadow:none")
CSS = """
:root{--bg:#f3f4f6;--card:#fff;--soft:#f7f8fa;--text:#14171a;--muted:#667085;--line:#e5e7eb;
--accent:#88171a;--accent-2:#6f1215;--on-accent:#fff;--accent-soft:#f7e9e9;--ok:#12a150;--ok-soft:#e8f7ee;--bad:#d92d20;--bad-soft:#fdeeec;
--g1:#2563eb;--g2:#059669;--g3:#b45309;--g4:#7c3aed;--g5:#0e7490;--g6:#be185d;--warn:#c2410c;
--shadow:0 1px 2px rgba(16,24,40,.05),0 2px 8px rgba(16,24,40,.06);--mono:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
:root[data-theme=dark]{%DARK%}
@media (prefers-color-scheme:dark){:root:not([data-theme=light]){%DARK%}}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;background:var(--bg);color:var(--text);font:14px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",sans-serif;
-webkit-font-smoothing:antialiased}
a{color:var(--accent)}
.wrap{max-width:1040px;margin:0 auto;padding:0 18px}
.mono{font-family:var(--mono);font-size:12.5px}
.acces .clients-head{align-items:center;gap:10px}
#acc-matrix{overflow-x:auto;-webkit-overflow-scrolling:touch}
table.matrix{border-collapse:separate;border-spacing:0;width:100%;min-width:min-content;font-size:13px}
table.matrix th,table.matrix td{border-bottom:1px solid var(--line);padding:9px 10px;text-align:left;vertical-align:middle}
table.matrix th:first-child,table.matrix td:first-child{padding-left:16px}
table.matrix th:last-child,table.matrix td:last-child{padding-right:16px}
table.matrix thead th{position:sticky;top:0;background:var(--card);font-size:12px;color:var(--muted);font-weight:600;white-space:nowrap}
table.matrix tbody th{position:sticky;left:0;background:var(--card);min-width:9.5rem;font-weight:600}
table.matrix th.corner{left:0;z-index:2;background:var(--card)}
table.matrix tbody th small{display:block;color:var(--muted);font-weight:400;font-size:11.5px}
table.matrix tbody th small.auto{color:var(--accent)}
table.matrix td.yes{background:var(--ok-soft)}
table.matrix td.yes span{font-family:var(--mono);font-size:12px}
table.matrix td.no{background:repeating-linear-gradient(135deg,transparent,transparent 5px,var(--line) 5px,var(--line) 6px)}
.acc-note{color:var(--muted);font-size:12.5px;margin:12px 0 0}
.pan > .acc-note{padding:0 16px 14px;margin-top:12px}
.pan > .alert{margin:12px 16px}
.pan > #map-box{padding:0 16px}
/* Pastille de groupe sur la ligne d un appareil, et fiche d acces. */
.badge.grp{border-color:currentColor}
.badge.grp.g1{color:var(--g1)}.badge.grp.g2{color:var(--g2)}.badge.grp.g3{color:var(--g3)}
.badge.grp.g4{color:var(--g4)}.badge.grp.g5{color:var(--g5)}.badge.grp.g6{color:var(--g6)}
.fiche h4{margin:16px 0 6px;font-size:12.5px;color:var(--muted);font-weight:600;
text-transform:uppercase;letter-spacing:.04em}
.fiche h4:first-child{margin-top:4px}
.fiche-badges{display:flex;flex-wrap:wrap;gap:6px}
.fiche-l{display:flex;flex-wrap:wrap;align-items:baseline;gap:8px;padding:6px 0;
border-bottom:1px solid var(--line)}
.fiche-l:last-of-type{border-bottom:0}
.fiche-l .via{color:var(--muted);font-size:12.5px}
.fiche-l .det{margin-left:auto;font-family:var(--mono);font-size:12px;color:var(--muted)}
.fiche-vide{color:var(--muted);font-size:13px;padding:4px 0}
.fiche-note{background:var(--soft);border:1px solid var(--line);border-radius:10px;
padding:10px 12px;margin:10px 0;color:var(--muted);font-size:12.5px}
.fiche-note.bad{background:var(--bad-soft);border-color:var(--bad);color:var(--text)}
@media (max-width:760px){.fiche-l .det{margin-left:0;flex-basis:100%}}
/* Compte de consultation : les commandes qui ne feraient rien sont masquees. Purement
   cosmetique — le refus est applique cote serveur. */
body[data-role=lecture] [data-admin]{display:none!important}
body[data-role=lecture] .chip{padding:2px 9px}
body[data-role=lecture] .ro-note{display:block}
.ro-note{display:none;color:var(--muted);font-size:12.5px;margin:0 0 12px}
/* Carte. Le SVG garde une largeur minimale et le conteneur defile : a 375 px, des
   etiquettes tassees se chevaucheraient, ce qui est pire qu un defilement. */
#map-box{overflow-x:auto;-webkit-overflow-scrolling:touch;margin-top:16px}
svg.map{width:100%;min-width:640px;height:auto;display:block}
svg.map text{font:11.5px system-ui,-apple-system,"Segoe UI",sans-serif;fill:var(--text)}
svg.map text.rate{font-size:10.5px;fill:var(--muted);font-family:var(--mono)}
svg.map text.ports{font-size:10px;fill:var(--muted);font-family:var(--mono)}
svg.map text.pi-lbl{fill:var(--muted);font-size:10.5px}
svg.map circle.pi{fill:var(--accent)}
svg.map circle.dot{fill:var(--muted)}
svg.map .map-node.on circle.dot{fill:var(--ok)}
svg.map .map-node.off text.lbl{fill:var(--muted);text-decoration:line-through}
svg.map .map-node{cursor:pointer}
svg.map .map-link{fill:none;stroke-linecap:round}
svg.map .map-link.axis{stroke:var(--muted)}
svg.map .map-link.axis.off{stroke:var(--line);stroke-dasharray:3 4}
/* Le cycle de tirets reste CONSTANT (12 unites) et le decalage vaut exactement un cycle :
   l animation boucle donc sans saut. Seules l intensite et l epaisseur varient avec le
   debit, parce qu elles se transitionnent, contrairement a la duree d animation. */
svg.map .map-link.live{stroke-dasharray:2 10;animation:wgflow 1.1s linear infinite;
transition:stroke-opacity .7s linear,stroke-width .7s linear}
svg.map .map-link.live.s2{animation-duration:.62s}
svg.map .map-link.live.s3{animation-duration:.34s}
@keyframes wgflow{to{stroke-dashoffset:-12}}
@media (prefers-reduced-motion:reduce){svg.map .map-link.live{animation:none}}
.paused svg.map .map-link.live{animation-play-state:paused}
svg.map .map-link.pol{stroke-width:1.6;stroke-opacity:.8}
svg.map .map-link.pol.wide{stroke-width:3.4}
svg.map .map-link.pol.oneway{stroke-dasharray:6 4}
svg.map.focus .map-link,svg.map.focus .map-node{opacity:.12;transition:opacity .2s linear}
svg.map.focus .map-link.sel,svg.map.focus .map-node.sel,svg.map.focus .map-pi{opacity:1}
svg.map .g1{stroke:var(--g1)}svg.map .g2{stroke:var(--g2)}svg.map .g3{stroke:var(--g3)}
svg.map .g4{stroke:var(--g4)}svg.map .g5{stroke:var(--g5)}svg.map .g6{stroke:var(--g6)}
svg.map circle.gdot{stroke:none}
svg.map circle.gdot.g1{fill:var(--g1)}svg.map circle.gdot.g2{fill:var(--g2)}
svg.map circle.gdot.g3{fill:var(--g3)}svg.map circle.gdot.g4{fill:var(--g4)}
svg.map circle.gdot.g5{fill:var(--g5)}svg.map circle.gdot.g6{fill:var(--g6)}
@media (max-width:760px){table.matrix tbody th{min-width:7.5rem}}
.top{position:sticky;top:0;z-index:5;background:var(--card);border-bottom:1px solid var(--line)}
@supports (backdrop-filter:blur(1px)){.top{background:color-mix(in srgb,var(--card) 82%,transparent);backdrop-filter:saturate(1.4) blur(10px)}}
.bar{display:flex;align-items:center;justify-content:space-between;height:56px}
.brand{display:flex;align-items:center;gap:10px;color:inherit;text-decoration:none}
.brand b{font-size:17px;letter-spacing:-.01em}.brand small{color:var(--muted);font-size:12.5px}
.logo{width:32px;height:32px;flex:none}
.tm{color:var(--muted);font-size:11.5px;text-align:center;margin-top:2px}.tm a{color:inherit}
.tools{display:flex;align-items:center;gap:8px}
.ico{display:inline-flex}
.ico svg,.icon-btn svg,.btn svg,.search svg,.step h4 svg{width:18px;height:18px;fill:none;stroke:currentColor;stroke-width:2;
stroke-linecap:round;stroke-linejoin:round;flex:none}
svg .f{fill:currentColor;stroke:none}
.btn{display:inline-flex;align-items:center;justify-content:center;gap:7px;height:36px;padding:0 14px;border-radius:10px;
border:1px solid var(--line);background:var(--card);color:var(--text);font:inherit;font-weight:600;cursor:pointer;
text-decoration:none;white-space:nowrap;transition:background .15s,border-color .15s}
.btn:hover{background:var(--soft)}.btn:active{transform:translateY(1px)}
.btn.primary{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}.btn.primary:hover{background:var(--accent-2)}
.btn.danger{background:var(--bad);border-color:var(--bad);color:#fff}
.btn.ghost{background:transparent}.btn.block{width:100%}.btn[disabled]{opacity:.6;cursor:default}
/* « ghost danger » : un bouton de suppression discret. Sans cette regle, il heriterait
   du texte blanc de .btn.danger sur un fond transparent, donc blanc sur blanc. */
.btn.ghost.danger{background:transparent;border-color:var(--line);color:var(--bad)}
.btn.ghost.danger:hover{background:var(--bad-soft);border-color:transparent;color:var(--bad)}
.icon-btn{display:inline-flex;align-items:center;justify-content:center;width:34px;height:34px;padding:0;border-radius:9px;
border:1px solid var(--line);background:var(--card);color:var(--text);cursor:pointer;text-decoration:none;
transition:background .15s,color .15s,border-color .15s}
.icon-btn:hover{background:var(--soft)}.icon-btn.danger:hover{color:var(--bad);border-color:var(--bad)}
.card{background:var(--card);border:1px solid var(--line);border-radius:16px;box-shadow:var(--shadow)}
/* « main.wrap » et non « main » : le padding de .wrap (une classe) passait avant celui de
   la balise, et la premiere carte collait a la barre du haut. */
main.wrap{padding-top:16px;padding-bottom:4px}
.alert{margin-bottom:12px;padding:10px 14px;border-radius:12px;background:var(--bad-soft);color:var(--bad);font-weight:600}
.server{padding:12px 16px;margin-bottom:14px}
.srv-main{display:flex;flex-wrap:wrap;align-items:center;gap:10px 28px}
.pill{display:inline-flex;align-items:center;gap:7px;padding:4px 11px;border-radius:999px;font-weight:700;font-size:13px}
.pill::before{content:"";width:8px;height:8px;border-radius:50%;background:currentColor}
.pill.ok{background:var(--ok-soft);color:var(--ok)}.pill.bad{background:var(--bad-soft);color:var(--bad)}
.kv{display:flex;flex-direction:column;min-width:0}.kv>span{color:var(--muted);font-size:12px}.kv b{font-weight:600;overflow-wrap:anywhere}
.push{margin-left:auto}
.srv-details{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:12px 24px;
padding:14px 16px 16px}
.srv-details .wide{grid-column:1/-1}.key{display:flex;align-items:center;gap:8px}
.clients{overflow:hidden}
.tabs{display:flex;gap:4px;margin:0 0 14px;padding:4px;background:var(--card);border:1px solid var(--line);
border-radius:14px;box-shadow:var(--shadow);overflow-x:auto;scrollbar-width:none}
.tabs::-webkit-scrollbar{display:none}
.tabs button{flex:1 1 auto;height:38px;padding:0 14px;border:none;border-radius:10px;background:transparent;
color:var(--muted);font:inherit;font-weight:600;cursor:pointer;white-space:nowrap;
display:inline-flex;align-items:center;justify-content:center;gap:7px}
.tabs button:hover{background:var(--soft);color:var(--text)}
.tabs button:focus-visible{outline:2px solid var(--accent);outline-offset:-2px}
.tabs button[aria-selected=true]{background:var(--accent);color:var(--on-accent)}
.tabs button[aria-selected=true]:hover{background:var(--accent-2)}
/* Sur l onglet actif, le fond EST deja l accent : un anneau de focus de la meme
   couleur y serait invisible, et la navigation au clavier se ferait a l aveugle. */
.tabs button[aria-selected=true]:focus-visible{outline-color:var(--on-accent)}
.tcount{font-size:11px;font-weight:700;padding:1px 6px;border-radius:999px;background:var(--soft);color:var(--muted)}
.tcount:empty{display:none}
.tabs button[aria-selected=true] .tcount{background:rgba(0,0,0,.26);color:var(--on-accent)}
.pan[hidden]{display:none}
.secbox{padding:14px 16px}.secbox+.secbox{border-top:1px solid var(--line)}
.sec-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:10px;margin-bottom:10px}
.sec-head h3{margin:0;font-size:15px;display:flex;align-items:center;gap:8px}
.tile{display:flex;flex-wrap:wrap;align-items:center;gap:10px;padding:10px 12px;border:1px solid var(--line);
border-radius:12px;background:var(--soft)}
.tile+.tile{margin-top:8px}.tile b{font-size:14px}
.tile .push,.regle .push{margin-left:auto;display:flex;flex-wrap:wrap;gap:8px}
.tile .sub{color:var(--muted);font-size:12.5px}
/* Reveil a distance : la carte de la page principale, les tuiles de ressources et le bloc
   de la cle dans l onglet Serveur. Le voyant : plein vert allume, plein gris eteint, plein
   orange quand une autre machine repond a l adresse, simple contour tant que l etat est
   inconnu. Le texte de l etat passe a la ligne, jamais le bouton : sur un telephone, la
   ligne garde son bouton visible a droite. */
.reveil{padding:12px 16px;margin-bottom:14px}
.reveil h2{margin:0 0 2px;font-size:15px}
.reveil-l{display:flex;align-items:center;gap:10px;padding:8px 0}
.reveil-l+.reveil-l{border-top:1px solid var(--line)}
.reveil-l .btn{flex:none}
.reveil-info{flex:1 1 auto;min-width:0;display:flex;flex-wrap:wrap;align-items:baseline;gap:2px 14px}
.reveil-info b{font-size:14px}
.reveil-etat{color:var(--muted);font-size:12.5px}
.reveil-etat[data-etat=allume]{color:var(--ok);font-weight:600}
.reveil-etat[data-etat=autre]{color:var(--warn);font-weight:600}
.voyant{display:inline-block;width:11px;height:11px;border-radius:50%;flex:none;
border:2px solid var(--muted);background:transparent}
.voyant[data-etat=allume]{background:var(--ok);border-color:var(--ok)}
.voyant[data-etat=eteint]{background:var(--muted);border-color:var(--muted)}
.voyant[data-etat=autre]{background:var(--warn);border-color:var(--warn)}
#srv-reveil{border-top:1px solid var(--line)}
#srv-reveil .acc-note{margin:0 0 10px}
.reveil-statut{margin:0 0 8px}
.reveil-url{display:flex;flex-wrap:wrap;align-items:center;gap:6px 10px;padding:6px 0}
.reveil-url code,.reveil-secret{overflow-wrap:anywhere;user-select:all;-webkit-user-select:all}
.reveil-secret{font-size:14px;padding:4px 8px}
.reveil-pas{margin-top:8px}
.reveil-pas summary{cursor:pointer;font-weight:600;color:var(--accent)}
pre.reveil-texte{white-space:pre-wrap;overflow-wrap:anywhere;font-family:var(--mono);font-size:12px;
background:var(--soft);border:1px solid var(--line);border-radius:10px;padding:10px 12px;margin:8px 0 0}
.reveil-actions{display:flex;flex-wrap:wrap;gap:8px;margin-top:12px}
.chips{display:flex;flex-wrap:wrap;gap:6px}
.chip{display:inline-flex;align-items:center;gap:5px;font-size:12px;font-weight:600;padding:2px 4px 2px 9px;
border-radius:999px;background:var(--card);border:1px solid var(--line);color:var(--muted)}
.chip.plain{padding:2px 9px}
.chip button{border:none;background:transparent;color:var(--muted);cursor:pointer;font:inherit;line-height:1;
padding:2px 4px;border-radius:999px}
.chip button:hover{background:var(--bad-soft);color:var(--bad)}
.grid-form{display:grid;grid-template-columns:repeat(auto-fit,minmax(165px,1fr));gap:12px;align-items:start}
.grid-form .field{margin:0 0 6px}.grid-form select{width:100%}
.grid-form .wide{grid-column:1/-1}
.alert .btn{margin-left:auto}
.alert-ligne{display:flex;flex-wrap:wrap;align-items:center;gap:10px}
.regle{display:flex;flex-wrap:wrap;align-items:center;gap:8px;padding:10px 16px;border-bottom:1px solid var(--line)}
.regle:last-child{border-bottom:none}
.regle .fleche{color:var(--muted)}
.regle .push{margin-left:auto}
.regle-vide{padding:22px 16px;text-align:center;color:var(--muted)}
.clients-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:10px;padding:12px 16px;
border-bottom:1px solid var(--line)}
.clients-head h2{margin:0;font-size:17px;display:flex;align-items:center;gap:8px}
.count{font-size:12px;font-weight:700;color:var(--muted);background:var(--soft);border:1px solid var(--line);border-radius:999px;padding:0 8px}
.clients-tools{display:flex;flex-wrap:wrap;gap:8px;align-items:center}
.search{display:flex;align-items:center;gap:6px;height:36px;padding:0 10px;border:1px solid var(--line);border-radius:10px;
background:var(--soft);color:var(--muted)}
.search input{border:none;background:transparent;color:var(--text);font:inherit;width:170px;outline:none}
select{height:36px;padding:0 8px;border:1px solid var(--line);border-radius:10px;background:var(--soft);color:var(--text);font:inherit}
.row{position:relative;border-bottom:1px solid var(--line);overflow:hidden}
.row:last-child{border-bottom:none}.row:hover{background:var(--soft)}
.spark{position:absolute;left:0;top:0;right:0;bottom:0;width:100%;height:100%;pointer-events:none;z-index:0}
.spark path{fill:var(--accent);opacity:.13}
.row-main{position:relative;z-index:1;display:grid;grid-template-columns:42px minmax(0,1fr) auto auto;
align-items:center;gap:2px 14px;padding:10px 16px}
.avatar{position:relative;width:42px;height:42px;border-radius:50%;display:grid;place-items:center;color:#fff;
font-weight:700;font-size:15px;flex:none}
.avatar .dot{position:absolute;right:-1px;bottom:-1px;width:13px;height:13px;border-radius:50%;background:var(--muted);
border:2px solid var(--card)}
.row.online .avatar .dot{background:var(--ok);animation:pulse 2s infinite}
@keyframes pulse{0%{box-shadow:0 0 0 0 rgba(18,161,80,.55)}70%{box-shadow:0 0 0 7px rgba(18,161,80,0)}100%{box-shadow:0 0 0 0 rgba(18,161,80,0)}}
.row.disabled .avatar{filter:grayscale(1);opacity:.45}.row.disabled .name{color:var(--muted)}
.l1{display:flex;flex-wrap:wrap;align-items:center;gap:4px 8px}
.name{font-weight:700;font-size:15px}
.badge{font-size:11.5px;font-weight:600;padding:0 8px;border-radius:999px;background:var(--soft);border:1px solid var(--line);color:var(--muted)}
.badge.off{background:var(--bad-soft);border-color:transparent;color:var(--bad)}
.badge.alerte{background:var(--bad-soft);border-color:transparent;color:var(--bad)}
.alerte-texte{color:var(--bad)}
.info{min-width:0}
.l2{display:flex;flex-wrap:wrap;align-items:baseline;gap:2px 10px;margin-top:2px}
.ips{color:var(--muted);font-size:12.5px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.ips .sep{opacity:.45;margin:0 2px}
.status{font-size:12.5px;color:var(--muted)}.status.on{color:var(--ok);font-weight:600}
.traffic{text-align:right;min-width:0;display:flex;flex-direction:column;align-items:flex-end;gap:3px}
.traffic[hidden]{display:flex!important;visibility:hidden}
.rates{font-weight:700;font-size:12.5px;font-variant-numeric:tabular-nums;white-space:nowrap;
padding:2px 9px;border-radius:999px;background:var(--accent-soft);color:var(--accent)}
.rates:empty{display:none}
.totals{font-size:12px;color:var(--muted);font-variant-numeric:tabular-nums;white-space:nowrap}
.actions{display:flex;align-items:center;gap:6px}
.switch{position:relative;display:inline-block;width:38px;height:22px;margin-right:4px;flex:none}
.switch input{position:absolute;inset:0;opacity:0;margin:0;cursor:pointer;z-index:1}
.slider{position:absolute;inset:0;border-radius:999px;background:var(--line);transition:background .2s}
.slider::after{content:"";position:absolute;top:3px;left:3px;width:16px;height:16px;border-radius:50%;background:#fff;
box-shadow:0 1px 2px rgba(0,0,0,.3);transition:transform .2s}
.switch input:checked+.slider{background:var(--ok)}.switch input:checked+.slider::after{transform:translateX(16px)}
.switch input:focus-visible+.slider{outline:2px solid var(--accent);outline-offset:2px}
.switch input:disabled+.slider{opacity:.6}
.empty{padding:30px 16px;text-align:center;color:var(--muted)}.empty .btn{margin-top:10px}
footer{color:var(--muted);font-size:12.5px;text-align:center;padding:12px 16px 16px}
dialog{border:none;border-radius:18px;padding:0;width:min(580px,calc(100vw - 24px));max-height:calc(100vh - 24px);
background:var(--card);color:var(--text);box-shadow:0 24px 64px rgba(0,0,0,.35)}
dialog::backdrop{background:rgba(10,12,16,.55)}
.dlg{padding:16px 20px 20px}
.dlg-head{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:12px}
.dlg-head h3{margin:0;font-size:18px;overflow-wrap:anywhere}
.dlg-actions{display:flex;justify-content:flex-end;gap:8px;margin-top:16px}
.note{padding:9px 12px;border-radius:10px;font-weight:600;margin-bottom:12px}
.note.ok{background:var(--ok-soft);color:var(--ok)}.note.bad{background:var(--bad-soft);color:var(--bad)}
.qr-wrap{display:grid;grid-template-columns:auto 1fr;gap:20px;align-items:start}
.qr{display:block;width:220px;height:220px;image-rendering:pixelated;background:#fff;border-radius:12px;padding:4px;border:1px solid var(--line)}
.steps{display:flex;flex-direction:column;gap:12px}
.step h4{display:flex;align-items:center;gap:8px;margin:0 0 4px;font-size:14px}
.step ol{margin:0 0 8px;padding-left:20px;color:var(--muted)}
.hint{color:var(--muted);font-size:12.5px;margin:10px 0 0}
.field{display:block;font-weight:600;margin:0 0 6px}
input[type=text],input[type=password]{width:100%;height:40px;padding:0 12px;border:1px solid var(--line);border-radius:10px;
background:var(--soft);color:var(--text);font:inherit}
input[type=text]:focus,input[type=password]:focus,select:focus,.search:focus-within{outline:2px solid var(--accent);outline-offset:1px}
input:disabled,select:disabled{opacity:.5;cursor:not-allowed}
input:disabled+.hint,select:disabled+.hint{color:var(--muted)}
.form .hint{margin:6px 0 14px}
.choices{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.choice{display:flex;gap:10px;align-items:flex-start;padding:11px 12px;border:1px solid var(--line);border-radius:12px;cursor:pointer}
.choice.on{border-color:var(--accent);background:var(--soft)}
.choice input{margin-top:3px;accent-color:var(--accent)}
.choice-text{display:flex;flex-direction:column}.choice-text span{color:var(--muted);font-size:12.5px}
code{font-family:var(--mono);font-size:12px;background:var(--soft);border:1px solid var(--line);border-radius:6px;padding:1px 5px}
.login{min-height:100vh;display:flex;flex-direction:column;align-items:center;justify-content:center;padding:24px 16px}
.login-card{width:min(380px,100%);padding:26px 24px}
.login-logo{display:flex;align-items:center;gap:12px;margin-bottom:20px}.login-logo .logo{width:42px;height:42px}
.login-logo b{display:block;font-size:20px}.login-logo span{color:var(--muted);font-size:13px}
.login .btn{margin-top:14px;height:42px}
.login .foot{color:var(--muted);font-size:12.5px;margin-top:16px;text-align:center}
.toast{position:fixed;left:50%;bottom:22px;transform:translateX(-50%);z-index:50;max-width:calc(100vw - 32px);padding:10px 16px;
border-radius:12px;background:#111827;color:#fff;font-weight:600;box-shadow:0 10px 30px rgba(0,0,0,.25)}
.toast.bad{background:var(--bad)}
@media (max-width:760px){
.row-main{grid-template-columns:42px minmax(0,1fr);gap:8px 12px}
.traffic{grid-column:2;align-items:flex-start;text-align:left;min-width:0}
.traffic[hidden]{display:none!important}
.actions{grid-column:1/-1;justify-content:flex-end}
.tabs button{flex:0 0 auto;padding:0 12px}
.search input{width:110px}.brand small,.hide-sm{display:none}
.qr-wrap{grid-template-columns:1fr;justify-items:center}.choices{grid-template-columns:1fr}
}
""".replace("%DARK%", DARK)

THEME_JS = r"""
try { var t = localStorage.getItem("wgpi-theme"); if (t === "light" || t === "dark") { document.documentElement.setAttribute("data-theme", t); } } catch (e) {}
"""

APP_JS = r"""
"use strict";
(function () {
  var ICONS = {
    plus: '<svg viewBox="0 0 24 24"><path d="M12 5v14M5 12h14"/></svg>',
    search: '<svg viewBox="0 0 24 24"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg>',
    qr: '<svg viewBox="0 0 24 24"><rect x="4" y="4" width="6" height="6" rx="1"/><rect x="14" y="4" width="6" height="6" rx="1"/><rect x="4" y="14" width="6" height="6" rx="1"/><path class="f" d="M14 14h2.5v2.5H14zM17.5 17.5H20V20h-2.5zM14 18h2v2h-2zM18 14h2v2h-2z"/></svg>',
    edit: '<svg viewBox="0 0 24 24"><path d="M4 20h4L19 9a2.8 2.8 0 0 0-4-4L4 16v4z"/><path d="m13.5 6.5 4 4"/></svg>',
    download: '<svg viewBox="0 0 24 24"><path d="M12 4v11"/><path d="m7 10 5 5 5-5"/><path d="M5 20h14"/></svg>',
    trash: '<svg viewBox="0 0 24 24"><path d="M4 7h16"/><path d="M10 11v6M14 11v6"/><path d="M6 7l1 13h10l1-13"/><path d="M9 7V4h6v3"/></svg>',
    logout: '<svg viewBox="0 0 24 24"><path d="M14 4h5v16h-5"/><path d="m10 8-4 4 4 4"/><path d="M6 12h10"/></svg>',
    sun: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M2 12h2M20 12h2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>',
    moon: '<svg viewBox="0 0 24 24"><path d="M20 14.5A8 8 0 1 1 9.5 4a6.5 6.5 0 0 0 10.5 10.5z"/></svg>',
    auto: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="8"/><path class="f" d="M12 4a8 8 0 0 1 0 16z"/></svg>',
    chevron: '<svg viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg>',
    copy: '<svg viewBox="0 0 24 24"><rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V5a1 1 0 0 1 1-1h10"/></svg>',
    close: '<svg viewBox="0 0 24 24"><path d="M6 6l12 12M18 6 6 18"/></svg>',
    phone: '<svg viewBox="0 0 24 24"><rect x="7" y="3" width="10" height="18" rx="2"/><path d="M11 17h2"/></svg>',
    /* Deux curseurs sur des rails : ni le demi-disque de « auto », ni le disque rayonnant de
       « sun », qui sont les deux états du bouton voisin. Aucun attribut de tracé : le CSS
       impose déjà la taille, l'absence de remplissage et l'épaisseur du trait. */
    rouage: '<svg viewBox="0 0 24 24"><path d="M4 8h9M17 8h3M4 16h3M11 16h9"/><circle cx="15" cy="8" r="2"/><circle cx="7" cy="16" r="2"/></svg>',
    laptop: '<svg viewBox="0 0 24 24"><rect x="4" y="5" width="16" height="11" rx="1.5"/><path d="M2 19h20"/></svg>',
    acces: '<svg viewBox="0 0 24 24"><path d="M12 3l7 3v5.5c0 4.2-2.9 7.6-7 8.5-4.1-.9-7-4.3-7-8.5V6l7-3z"/><path d="m9 12 2 2 4-4"/></svg>'
  };
  var root = document.documentElement;
  function $(id) { return document.getElementById(id); }
  function el(tag, cls, text) { var e = document.createElement(tag); if (cls) { e.className = cls; } if (text != null) { e.textContent = text; } return e; }

  /* Icônes et thème (aussi sur la page de connexion) */
  document.querySelectorAll("[data-icon]").forEach(function (e) { e.insertAdjacentHTML("afterbegin", ICONS[e.getAttribute("data-icon")] || ""); });
  var THEMES = ["auto", "light", "dark"], THEME_NAMES = {auto: "automatique", light: "clair", dark: "sombre"};
  function getTheme() { try { return localStorage.getItem("wgpi-theme") || "auto"; } catch (e) { return "auto"; } }
  function applyTheme(t) {
    if (t === "auto") { root.removeAttribute("data-theme"); } else { root.setAttribute("data-theme", t); }
    var b = $("theme");
    if (b) { b.innerHTML = ICONS[t === "auto" ? "auto" : (t === "light" ? "sun" : "moon")]; b.title = "Thème : " + THEME_NAMES[t]; }
  }
  applyTheme(getTheme());
  if ($("theme")) {
    $("theme").addEventListener("click", function () {
      var t = THEMES[(THEMES.indexOf(getTheme()) + 1) % THEMES.length];
      try { localStorage.setItem("wgpi-theme", t); } catch (e) {}
      applyTheme(t);
    });
  }
  if (!$("list")) { return; }   /* page de connexion : rien d'autre à faire */

  var csrf = (document.querySelector('meta[name="csrf"]') || {}).content || "";
  /* Object.create(null) : un appareil nommé « constructor » ou « __proto__ » ne doit rien casser */
  var state = null, rows = Object.create(null), history = Object.create(null), query = "", sortKey = "name", toastTimer = null;
  var inflight = false, again = false;
  /* Pas de tri des relevés, et c'est VOULU.

     Le tri se faisait sur « d.time », c'est-à-dire l'heure du Pi. Dès qu'elle reculait
     — correction à la main, Pi sans pile remis à l'heure au démarrage, dérive en avance
     rattrapée par le serveur de temps — tous les relevés suivants étaient jetés pendant
     toute la durée du recul. Et aucune des trois issues ne se voyait : la requête
     réussissait, donc le bandeau d'alerte restait caché et l'écran continuait d'afficher
     « Filtrage actif » alors que le serveur disait le contraire.

     Un compteur de requêtes l'a remplacé un temps. Il ne servait à rien : poll() sort
     d'emblée sur « if (inflight) », donc DEUX requêtes ne sont jamais en vol en même
     temps et aucune réponse ne peut en dépasser une autre. Un garde-fou qui ne peut
     jamais être vrai est pire qu'absent : son commentaire fait croire à une protection.
     C'est « inflight » et « again » qui sérialisent, et le recul d'horloge est traité
     là où il fait du dégât — dans update(), sur le calcul des débits. */
  var nf = new Intl.NumberFormat("fr-FR", {maximumFractionDigits: 1});
  var NBSP = " ";

  function bytes(n) {
    var u = ["o", "Ko", "Mo", "Go", "To"], i = 0;
    n = Number(n) || 0;
    while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
    return (i ? nf.format(n) : String(Math.round(n))) + NBSP + u[i];
  }
  function rate(n) { return bytes(n) + "/s"; }
  function ago(s) {
    if (s < 60) { return "il y a " + s + " s"; }
    if (s < 3600) { return "il y a " + Math.floor(s / 60) + " min"; }
    if (s < 86400) { return "il y a " + Math.floor(s / 3600) + " h"; }
    return "il y a " + Math.floor(s / 86400) + " j";
  }
  function hostOf(ep) { var m = /^\[(.*)\]:\d+$/.exec(ep) || /^(.*):\d+$/.exec(ep); return m ? m[1] : ep; }
  function initials(name) {
    var parts = name.split(/[^A-Za-z0-9]+/).filter(Boolean);
    var s = parts.length > 1 ? parts[0][0] + parts[1][0] : (parts[0] || name).slice(0, 2);
    return s.toUpperCase();
  }
  function color(name) {
    var h = 0;
    for (var i = 0; i < name.length; i++) { h = (h * 31 + name.charCodeAt(i)) % 360; }
    return "hsl(" + h + " 52% 46%)";
  }
  function iconBtn(name, title, cls) {
    var b = el("button", "icon-btn" + (cls ? " " + cls : ""));
    b.type = "button"; b.title = title; b.setAttribute("aria-label", title); b.innerHTML = ICONS[name];
    return b;
  }
  function toast(msg, bad) {
    var t = $("toast");
    t.textContent = msg; t.className = "toast" + (bad ? " bad" : ""); t.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { t.hidden = true; }, 3500);
  }
  function api(method, url, body) {
    var opts = {method: method, credentials: "same-origin", cache: "no-store", headers: {"X-CSRF-Token": csrf}};
    if (body) { opts.headers["Content-Type"] = "application/json"; opts.body = JSON.stringify(body); }
    return fetch(url, opts).then(function (r) {
      if (r.status === 401) { window.location.href = "/login"; throw new Error("session"); }
      return r.json().catch(function () { return {}; }).then(function (d) {
        if (!r.ok) { throw new Error(d.error || ("Erreur " + r.status)); }
        return d;
      });
    });
  }
  function peerUrl(name, suffix) { return "/api/peers/" + encodeURIComponent(name) + "/" + suffix; }

  /* L'animation de la carte est suspendue quand l'onglet est caché. Un tableau de bord
     laissé ouvert toute la journée sur un téléphone animerait sinon dans le vide, et ça
     se paie en batterie. */
  function syncPaused() {
    if (document.hidden) { root.classList.add("paused"); } else { root.classList.remove("paused"); }
  }
  document.addEventListener("visibilitychange", syncPaused);
  syncPaused();

  /* ---- Rafraîchissement ---- */
  /* Une seule requête à la fois ; une demande arrivée entre-temps est rejouée ensuite */
  function poll() {
    if (document.hidden) { return; }
    if (inflight) { again = true; return; }
    inflight = true;
    api("GET", "/api/state").then(function (d) {
      $("alert").hidden = true;
      update(d);
    }).catch(function (e) {
      if (e.message === "session") { return; }
      $("alert").textContent = "Impossible de joindre le Pi : " + e.message;
      $("alert").hidden = false;
    }).then(function () {
      inflight = false;
      if (again) { again = false; poll(); }
    });
  }
  function update(d) {
    d.peers.forEach(function (p) {
      var h = history[p.name] || (history[p.name] = {samples: []});
      /* L'horloge du Pi a reculé : l'écart est négatif, aucun débit n'est calculable.
         On repart d'un nouveau point de mesure plutôt que de répéter l'ancien débit,
         qui resterait affiché jusqu'à ce que l'heure ait rattrapé son retard. */
      if (h.t != null && d.time < h.t) {
        h.t = d.time; h.rx = p.rx; h.tx = p.tx; h.down = 0; h.up = 0;
        p.down = 0; p.up = 0;
        return;
      }
      if (h.t != null && d.time - h.t < 1) {   /* deux mesures trop proches : on garde le débit précédent */
        p.down = h.down || 0; p.up = h.up || 0;
        return;
      }
      var down = 0, up = 0;
      if (h.t != null) {
        /* vu depuis l'appareil : il reçoit ce que le serveur envoie (tx) et envoie ce que le serveur reçoit (rx) */
        down = Math.max(0, (p.tx - h.tx) / (d.time - h.t));
        up = Math.max(0, (p.rx - h.rx) / (d.time - h.t));
      }
      h.t = d.time; h.rx = p.rx; h.tx = p.tx; h.down = down; h.up = up;
      h.samples.push(down + up);
      if (h.samples.length > 40) { h.samples.shift(); }
      p.down = down; p.up = up;
    });
    state = d;
    renderRedemarrage();
    renderServer();
    renderReveil();
    renderCleReveil();
    renderList();
    renderAcces();
    renderGroupes();
    renderRegles();
    renderConfirmation();
    majBascule();
    renderMap();
    /* Après les rendus : la liste des ressources réveillables vient de ce relevé. */
    majEtatReveil(horloge());
  }



  /* ---- Carte des accès ---- */
  /* Trois colonnes : les appareils, le Pi, les destinations. Toutes les arêtes sont
     pincées au point du Pi, parce que c'est la vérité du routage — chez wg-pi tout passe
     par lui. Un graphe radial a été écarté : le réseau est une étoile par construction,
     donc l'étoile ne porte aucune information, et à 30 appareils les étiquettes
     tangentielles demanderaient un rayon de 454 px quand un téléphone en offre 170.

     L'ANIMATION ne porte QUE sur les liens appareil↔Pi. « wg show » ne donne que des
     compteurs rx/tx PAR PAIR : animer une arête de politique selon le trafic supposerait
     d'attribuer ce trafic à une règle précise, ce qu'aucune donnée ne permet. Ce serait
     inventer un chiffre, et c'est le mensonge le plus tentant de cette vue. */
  var MAP_W = 700, MAP_ROW = 34, MAP_X_DEV = 150, MAP_X_PI = 350, MAP_X_DEST = 550;
  var mapFocus = null;

  function svgEl(tag, cls) {
    var e = document.createElementNS("http://www.w3.org/2000/svg", tag);
    if (cls) { e.setAttribute("class", cls); }
    return e;
  }
  function svgText(x, y, cls, text, anchor) {
    var t = svgEl("text", cls);
    t.setAttribute("x", x); t.setAttribute("y", y);
    t.setAttribute("dominant-baseline", "middle");
    if (anchor) { t.setAttribute("text-anchor", anchor); }
    t.textContent = text;
    return t;
  }
  /* Courbe pincée au point du Pi : départ, point de contrôle au tiers, arrivée. */
  function mapPath(x1, y1, x2, y2) {
    var mx = (x1 + x2) / 2;
    return "M" + x1 + " " + y1 + "C" + mx + " " + y1 + " " + mx + " " + y2 + " " + x2 + " " + y2;
  }
  /* Palier de vitesse discret : « animation-duration » n'est pas interpolable, donc le
     faire varier en continu provoquerait un saut visible à chaque relevé. On n'en change
     qu'au franchissement d'un palier, et c'est l'intensité et l'épaisseur — qui se
     transitionnent proprement — qui portent la nuance. */
  function mapTier(bps) {
    if (bps > 2000000) { return 3; }
    if (bps > 200000) { return 2; }
    return 1;
  }
  function mapGroupClass(groupes, id) {
    var i = 0;
    for (i = 0; i < groupes.length; i++) {
      if (groupes[i].id === id) { return "g" + ((i % 6) + 1); }
    }
    return "g6";
  }

  function renderMap() {
    var a = state.acces || {}, box = $("map-box");
    if (!box) { return; }
    var groupes = a.groupes || [], peers = state.peers || [];

    /* Destinations citées par au moins une règle, dans le même ordre que les règles. */
    var destLabels = Object.create(null);
    groupes.forEach(function (g) {
      (g.flux || []).forEach(function (f) { destLabels[f.dest] = f.label; });
    });
    var dests = Object.keys(destLabels).sort(function (x, y) {
      var r = destRang(x) - destRang(y);
      return r !== 0 ? r : (destLabels[x] < destLabels[y] ? -1 : 1);
    });

    box.textContent = "";
    if (!peers.length) {
      /* Les quatre autres vues ont toutes leur texte de vide. Sortir ici laissait le volet
         entièrement blanc sous le titre « Carte des accès » — rien, pas même un mot — et
         la légende restait affichée en décrivant des traits et des pointillés absents. */
      box.append(el("p", "regle-vide", "Aucun appareil pour l'instant : la carte se dessinera"
        + " dès que vous en aurez ajouté un."));
      var leg0 = $("map-legend");
      if (leg0) { leg0.textContent = ""; leg0.hidden = true; }
      return;
    }

    var rows = Math.max(peers.length, dests.length, 1);
    var h = rows * MAP_ROW + 48;
    var svg = svgEl("svg", "map" + (mapFocus ? " focus" : ""));
    svg.setAttribute("viewBox", "0 0 " + MAP_W + " " + h);
    svg.setAttribute("role", "img");
    svg.setAttribute("aria-label", "Carte des acces : appareils, Pi, destinations");

    var yOf = function (i, n) { return 32 + (h - 48) * (i + 0.5) / Math.max(n, 1); };
    var yPi = h / 2;
    var liens = svgEl("g", "map-links");

    /* --- liens appareil vers Pi : les SEULS animes, sur de vraies mesures -------- */
    peers.forEach(function (p, i) {
      var y = yOf(i, peers.length);
      var bps = (p.down || 0) + (p.up || 0);
      var cls = "map-link axis";
      if (!p.enabled) { cls += " off"; } else if (bps > 0) { cls += " live s" + mapTier(bps); }
      var path = svgEl("path", cls);
      path.setAttribute("d", mapPath(MAP_X_DEV + 8, y, MAP_X_PI - 16, yPi));
      path.setAttribute("data-dev", p.name);
      /* Intensite et epaisseur portent le debit : elles se transitionnent proprement,
         contrairement a la duree d animation. Un lien au repos n est pas anime du tout —
         un point qui circule sur une liaison inactive serait un mensonge visuel. */
      var k = bps > 0 ? Math.min(1, Math.log(1 + bps / 1000) / 9.2) : 0;
      /* stroke-opacity, et surtout pas opacity : un style inline l emporte sur la
         feuille de style, donc une opacite inline bloquerait l estompage du mode focus.
         Les deux proprietes se composent au lieu de se concurrencer. */
      path.style.strokeOpacity = String(0.25 + 0.6 * k);
      path.style.strokeWidth = String(1.2 + 2.3 * k);
      liens.appendChild(path);
    });

    /* --- liens Pi vers destination : la POLITIQUE, jamais le trafic -------------- */
    dests.forEach(function (d, j) {
      var y = yOf(j, dests.length);
      groupes.forEach(function (g) {
        var fs = fluxVers(g, d);
        if (!fs.length) { return; }
        var f = fs[0];
        var cls = "map-link pol " + mapGroupClass(groupes, g.id);
        /* Epaisseur : ports listes contre tous les ports. Gros tuyau = large ouvert.
           Avec plusieurs regles, c est la plus large qui decide : une seule ouverture sans
           ports suffit a rendre le tuyau large. */
        if (fs.some(function (x) { return !x.ports; })) { cls += " wide"; }
        /* Sens unique seulement si AUCUNE des regles ne va dans les deux sens. */
        if (!fs.some(function (x) { return x.sens === "deux"; })) { cls += " oneway"; }
        var path = svgEl("path", cls);
        path.setAttribute("d", mapPath(MAP_X_PI + 16, yPi, MAP_X_DEST - 8, y));
        path.setAttribute("data-grp", g.id);
        path.setAttribute("data-dest", d);
        var titre = svgEl("title");
        titre.textContent = g.libelle + " vers " + f.label + " (" + fluxTexteListe(fs) + ")";
        path.appendChild(titre);
        liens.appendChild(path);
      });
    });
    svg.appendChild(liens);

    /* --- colonne des appareils -------------------------------------------------- */
    var gdev = svgEl("g", "map-devs");
    peers.forEach(function (p, i) {
      var y = yOf(i, peers.length);
      var cls = "map-node dev";
      if (p.connected) { cls += " on"; }
      if (!p.enabled) { cls += " off"; }
      var n = svgEl("g", cls);
      n.setAttribute("data-dev", p.name);
      n.appendChild(svgText(MAP_X_DEV - 16, y, "lbl", p.name, "end"));
      var dot = svgEl("circle", "dot");
      dot.setAttribute("cx", MAP_X_DEV);
      dot.setAttribute("cy", y);
      dot.setAttribute("r", 4.5);
      n.appendChild(dot);
      /* Pastilles de groupe : la couleur relie l appareil a ses aretes de politique. */
      var k = 0;
      (p.groupes || []).forEach(function (gid) {
        if (gid === "tous") { return; }
        var b = svgEl("circle", "gdot " + mapGroupClass(groupes, gid));
        b.setAttribute("cx", MAP_X_DEV - 8 - k * 7);
        b.setAttribute("cy", y - 10);
        b.setAttribute("r", 2.6);
        n.appendChild(b);
        k++;
      });
      var bps = (p.down || 0) + (p.up || 0);
      if (bps > 0) { n.appendChild(svgText(MAP_X_DEV + 14, y, "rate", humanRate(bps), "start")); }
      gdev.appendChild(n);
    });
    svg.appendChild(gdev);

    /* --- le Pi, au centre ------------------------------------------------------- */
    var gpi = svgEl("g", "map-pi");
    var pi = svgEl("circle", "pi");
    pi.setAttribute("cx", MAP_X_PI);
    pi.setAttribute("cy", yPi);
    pi.setAttribute("r", 13);
    gpi.appendChild(pi);
    gpi.appendChild(svgText(MAP_X_PI, yPi + 28, "lbl pi-lbl", "votre Pi", "middle"));
    svg.appendChild(gpi);

    /* --- colonne des destinations ----------------------------------------------- */
    var gdest = svgEl("g", "map-dests");
    dests.forEach(function (d, j) {
      var y = yOf(j, dests.length);
      var n = svgEl("g", "map-node dest");
      n.setAttribute("data-dest", d);
      var dot = svgEl("circle", "dot");
      dot.setAttribute("cx", MAP_X_DEST);
      dot.setAttribute("cy", y);
      dot.setAttribute("r", 4.5);
      n.appendChild(dot);
      n.appendChild(svgText(MAP_X_DEST + 14, y, "lbl", destLabels[d], "start"));
      /* Les ports vont en BOUT d arete, chaque arrivee ayant son creneau : a un point
         fixe sur la courbe, toutes les aretes convergeant vers une meme destination
         feraient se chevaucher leurs pastilles. */
      var ports = [];
      groupes.forEach(function (g) {
        fluxVers(g, d).forEach(function (f) { ports.push(f.ports ? f.ports : "tout"); });
      });
      if (ports.length) {
        n.appendChild(svgText(MAP_X_DEST + 14, y + 13, "ports", ports.join(" / "), "start"));
      }
      gdest.appendChild(n);
    });
    svg.appendChild(gdest);

    box.appendChild(svg);
    applyMapFocus(svg);
    svg.addEventListener("click", onMapClick);

    /* La légende ne décrit que ce qui est RÉELLEMENT à l'écran. Sans aucune règle il n'y a
       pas d'arête de politique : parler de leur épaisseur et de leurs pointillés enverrait
       le lecteur chercher quelque chose qui n'existe pas. */
    var leg = $("map-legend");
    if (leg) {
      var t = "À gauche vos appareils, au centre le Pi. Le trait animé suit le débit réel de"
        + " l'appareil ; un appareil au repos n'est pas animé.";
      if (dests.length) {
        t += " À droite, ce qu'ils peuvent joindre : un trait épais signifie tous les ports,"
          + " un trait pointillé que seul l'appareil peut engager la connexion."
          + " Cliquez sur un appareil ou une destination pour n'afficher que ce qui le concerne.";
      } else {
        t += " La colonne de droite se remplira quand vous aurez créé des règles d'accès.";
      }
      leg.textContent = t;
      leg.hidden = false;
    }
  }

  /* Mode focus : sans lui, douze aretes sont illisibles. Un clic sur un appareil ou une
     destination estompe tout ce qui ne lui est pas lie ; un second clic retablit. */
  function mapKeyOf(node) {
    var n = node, i = 0, dev, dest;
    while (n && i < 6) {
      if (n.getAttribute) {
        dev = n.getAttribute("data-dev");
        dest = n.getAttribute("data-dest");
        if (dev) { return "dev:" + dev; }
        if (dest) { return "dest:" + dest; }
      }
      n = n.parentNode;
      i++;
    }
    return null;
  }
  function onMapClick(ev) {
    var key = mapKeyOf(ev.target);
    if (!key) { return; }
    mapFocus = mapFocus === key ? null : key;
    renderMap();
  }
  /* Le focus suit le CHEMIN COMPLET, et pas seulement le segment clique.

     Les liens de gauche portent « data-dev », ceux de droite « data-grp » et
     « data-dest » : ne filtrer que sur l'attribut du type clique arretait donc la mise
     en evidence au Pi. Or la question que l'on se pose en cliquant sur un appareil est
     precisement « et ensuite, qu'est-ce qu'il atteint ? » — s'arreter au Pi laissait
     croire qu'elle n'avait pas de reponse. La symetrie vaut dans l'autre sens : cliquer
     sur une destination montre quels appareils peuvent l'atteindre. */
  function applyMapFocus(svg) {
    if (!mapFocus) { return; }
    var kind = mapFocus.indexOf("dev:") === 0 ? "dev" : "dest";
    var val = mapFocus.slice(kind.length + 1);
    var groupes = (state && state.acces && state.acces.groupes) || [];
    /* Le focus doit désigner quelque chose qui EXISTE ENCORE. Il retient une clé, et si
       l appareil visé est supprimé — ou sa dernière règle retirée — plus aucun nœud ne
       reçoit la classe « sel » : le CSS laisse alors TOUTE la carte à 12 % d opacité, sans
       un mot, et il n y a même plus rien à cliquer pour en sortir. On oublie donc un focus
       devenu orphelin plutôt que de laisser une carte illisible. */
    var existe = kind === "dev"
      ? (state && state.peers || []).some(function (p) { return p.name === val; })
      : groupes.some(function (g) {
          return (g.flux || []).some(function (f) { return f.dest === val; });
        });
    if (!existe) { mapFocus = null; svg.setAttribute("class", "map"); return; }
    var devs = Object.create(null), dests = Object.create(null), grps = Object.create(null);

    if (kind === "dev") {
      devs[val] = true;
      groupes.forEach(function (g) {
        if ((g.appareils || []).indexOf(val) < 0) { return; }
        grps[g.id] = true;
        (g.flux || []).forEach(function (f) { dests[f.dest] = true; });
      });
    } else {
      dests[val] = true;
      groupes.forEach(function (g) {
        var mene = (g.flux || []).filter(function (f) { return f.dest === val; }).length > 0;
        if (!mene) { return; }
        grps[g.id] = true;
        (g.appareils || []).forEach(function (d) { devs[d] = true; });
      });
    }

    /* « sel » et non « on » : « on » marque deja les appareils connectes, et le
       reutiliser rendrait opaque tout appareil connecte en mode focus. */
    function balayer(attr, retenu) {
      var lies = svg.querySelectorAll("[" + attr + "]") || [];
      Array.prototype.forEach.call(lies, function (e) {
        if (retenu(e.getAttribute(attr), e)) {
          e.setAttribute("class", (e.getAttribute("class") || "") + " sel");
        }
      });
    }
    balayer("data-dev", function (v) { return !!devs[v]; });
    /* Un lien de politique n'est retenu que si SES DEUX bouts le sont. Sans cette
       condition, selectionner un appareil allumerait aussi la regle d'un AUTRE groupe
       vers la meme destination, et donnerait a lire un droit qu'il n'a pas. */
    balayer("data-grp", function (v, e) {
      return !!grps[v] && !!dests[e.getAttribute("data-dest")];
    });
    /* Les liens de politique portent AUSSI « data-dest » : ils viennent d'etre traites,
       on ne garde ici que les noeuds de destination, pour ne pas marquer deux fois. */
    balayer("data-dest", function (v, e) {
      return e.getAttribute("data-grp") == null && !!dests[v];
    });
  }

  /* Debit lisible. Le panneau parle d octets ailleurs ; ici il s agit d un debit. */
  function humanRate(bps) {
    if (bps > 1000000) { return (bps / 1000000).toFixed(1) + " Mo/s"; }
    if (bps > 1000) { return Math.round(bps / 1000) + " ko/s"; }
    return Math.round(bps) + " o/s";
  }


  /* ---- Fiche d'accès d'un appareil ---- */
  /* Répond à la seule question que se pose vraiment un non-technicien : « qu'est-ce que
     la tablette de ma fille peut joindre ? ». Le panneau n'évalue rien — il expanse
     groupe → appareils, ce qui est de l'affichage, et lit des flux déjà résolus en bash. */
  /* Cet appareil envoie-t-il tout son trafic dans le tunnel sans qu'aucun de ses groupes
     n'autorise Internet ? La réponse vient de bash, qui la calcule déjà pour « wg-pi check ».
     Le panneau ne la recalcule pas : deux implémentations de la même règle divergeraient,
     et c'est exactement la panne que ce cloisonnement sert à éviter. */
  function appareilSansInternet(nom) {
    return (acces().avertissements || []).some(function (a) { return a.appareil === nom; });
  }

  function groupesNommes(p) {
    return (p.groupes || []).filter(function (g) { return g !== "tous"; });
  }
  /* Les flux qui s'appliquent à cet appareil : ceux de chacun de ses groupes, « tous »
     compris puisqu'il en fait toujours partie. */
  function fluxSortants(nom) {
    var a = state.acces || {}, mes = Object.create(null), out = [];
    var p = (state.peers || []).filter(function (x) { return x.name === nom; })[0];
    if (!p) { return out; }
    (p.groupes || []).forEach(function (g) { mes[g] = true; });
    (a.groupes || []).forEach(function (g) {
      if (!mes[g.id]) { return; }
      (g.flux || []).forEach(function (f) { out.push({groupe: g, flux: f}); });
    });
    return out;
  }
  /* Ce qui peut joindre cet appareil : les règles dont la destination est un groupe dont
     il fait partie. Le sens compte — « aller » signifie que seule la source initie. */
  function fluxEntrants(nom) {
    var a = state.acces || {}, mes = Object.create(null), out = [];
    var p = (state.peers || []).filter(function (x) { return x.name === nom; })[0];
    if (!p) { return out; }
    (p.groupes || []).forEach(function (g) { mes[g] = true; });
    (a.groupes || []).forEach(function (g) {
      (g.flux || []).forEach(function (f) {
        /* « Tout le trafic » compte AUSSI. Le moteur en fait « -d 0.0.0.0/0 », qui contient
           le réseau du tunnel : une telle règle laisse donc ce groupe joindre CHAQUE
           appareil du VPN, sur tous les ports. Ne regarder que les destinations « groupe »
           faisait écrire « Aucun autre appareil n a de règle vers lui » sur la fiche de
           tous les appareils, y compris ceux que ce groupe peut effectivement joindre. */
        if (f.dest === "tout") {
          /* Sauf pour les appareils de ce groupe-là : ils se joindraient eux-mêmes. */
          if (!mes[g.id]) { out.push({groupe: g, flux: f}); }
          return;
        }
        if (f.dest.indexOf("grp:") !== 0) { return; }
        if (!mes[f.dest.slice(4)]) { return; }
        out.push({groupe: g, flux: f});
      });
    });
    return out;
  }
  function ligneFlux(e, principal, secondaire, detail) {
    var l = el("div", "fiche-l");
    l.append(el("b", null, principal));
    if (secondaire) { l.append(el("span", "via", secondaire)); }
    if (detail) { l.append(el("span", "det", detail)); }
    e.appendChild(l);
  }
  function openAcces(nom) {
    openDialog("Accès de « " + nom + " »", function (b) {
      var a = state.acces || {}, mode = a.mode || "ouvert", noyau = a.noyau || "inconnu";
      var p = (state.peers || []).filter(function (x) { return x.name === nom; })[0] || {};
      var box = el("div", "fiche");

      /* L'avertissement d'abord : sans lui, la liste se lirait comme une restriction
         appliquée, alors que rien ne filtre encore. */
      if (mode !== "filtre") {
        var n = el("div", "fiche-note");
        n.textContent = "Aucun cloisonnement pour l'instant : cet appareil atteint tout, "
          + "quelles que soient les règles ci-dessous. Elles ne s'appliqueront qu'une fois "
          + "le filtrage activé sur le Pi.";
        box.appendChild(n);
      } else if (noyau !== "actif") {
        var n2 = el("div", "fiche-note bad");
        n2.textContent = "Les règles sont demandées mais ne sont PAS appliquées en ce moment : "
          + "cet appareil atteint tout.";
        box.appendChild(n2);
      }

      var g = groupesNommes(p);
      box.appendChild(el("h4", null, "Groupes"));
      if (g.length) {
        var lg = el("div", "fiche-badges");
        g.forEach(function (id, i) {
          var lib = ((a.groupes || []).filter(function (x) { return x.id === id; })[0] || {}).libelle || id;
          lg.appendChild(el("span", "badge grp " + mapGroupClass(a.groupes || [], id), lib));
          if (i === 0) { lg.title = ""; }
        });
        box.appendChild(lg);
      } else {
        box.appendChild(el("div", "fiche-vide", "Aucun groupe nommé. Cet appareil ne dépend que des règles qui portent sur « tous les appareils »."));
      }

      box.appendChild(el("h4", null, "Peut joindre"));
      var sortants = fluxSortants(nom);
      if (sortants.length) {
        sortants.forEach(function (x) {
          ligneFlux(box, x.flux.label, "par « " + x.groupe.libelle + " »", fluxTexte(x.flux));
        });
      } else {
        box.appendChild(el("div", "fiche-vide", mode === "filtre"
          ? "Rien. Avec le filtrage actif, cet appareil ne peut joindre aucune destination."
          : "Aucune règle ne concerne cet appareil."));
      }

      box.appendChild(el("h4", null, "Peut être joint par"));
      var entrants = fluxEntrants(nom);
      if (entrants.length) {
        entrants.forEach(function (x) {
          ligneFlux(box, "Le groupe « " + x.groupe.libelle + " »",
            x.flux.sens === "deux" ? "dans les deux sens" : "qui initie la connexion",
            fluxTexte(x.flux));
        });
      } else {
        box.appendChild(el("div", "fiche-vide", "Aucun autre appareil n'a de règle vers lui."));
      }

      /* Ce que le filtrage ne couvre pas, dit ici plutôt que découvert à ses frais. */
      var pi = el("div", "fiche-note");
      pi.textContent = "Les services qui tournent sur le Pi lui-même — SSH, ce panneau, "
        + "un conteneur Docker — restent joignables par tous vos appareils, quelles que "
        + "soient ces règles.";
      box.appendChild(pi);

      b.appendChild(box);
      var bar = el("div", "dlg-actions"), fermer = el("button", "btn ghost", "Fermer");
      fermer.type = "button";
      fermer.addEventListener("click", closeDialog);
      bar.appendChild(fermer);
      b.appendChild(bar);
    });
  }

  /* Couture de test. Dans un navigateur « module » n'existe pas, cette ligne est donc
     inerte ; sous node elle permet d'EXÉCUTER le rendu, et pas seulement de le parser.
     C'est ce qui attrape une variable non déclarée, qu'un simple « node --check » laisse
     passer et qui ne casserait qu'au premier rafraîchissement, chez l'utilisateur. */
  /* Modèles de règles. Chacun ne porte QUE le protocole, les ports et un libellé : la
     destination reste le choix de l utilisateur, qui seul sait si Moonlight vise le PC du
     salon ou toute la maison, et le sens est verrouillé ailleurs selon la destination.

     Certains en posent DEUX. Ce n est pas de l ergonomie : une règle ne porte qu un seul
     protocole, et les ports TCP de Moonlight ne sont pas ses ports UDP. */
  var MODELES_REGLE = [
    {cle: "moonlight", titre: "Moonlight", aide: "Jeu en flux depuis un PC de la maison",
     regles: [{proto: "tcp", ports: "47984,47989,48010", libelle: "Moonlight (TCP)"},
              {proto: "udp", ports: "47998-48000,48010", libelle: "Moonlight (UDP)"}]},
    {cle: "plex", titre: "Plex", aide: "Serveur multimédia",
     regles: [{proto: "tcp", ports: "32400", libelle: "Plex"},
              {proto: "udp", ports: "32410,32412,32413,32414", libelle: "Plex (découverte)"}]},
    {cle: "nas", titre: "NAS", aide: "Partage de fichiers Windows (SMB)",
     regles: [{proto: "tcp", ports: "445,139", libelle: "NAS (partage Windows)"}]},
    {cle: "jeu", titre: "Jeu en réseau", aide: "Mêmes ports en TCP et en UDP : une seule règle",
     regles: [{proto: "tcpudp", ports: "27015,27036", libelle: "Jeu en réseau"}]},
    {cle: "imprimante", titre: "Imprimante", aide: "Impression réseau",
     regles: [{proto: "tcp", ports: "631,9100,515", libelle: "Imprimante"}]},
    {cle: "bureau", titre: "Bureau à distance", aide: "RDP ou VNC",
     regles: [{proto: "tcp", ports: "3389,5900", libelle: "Bureau à distance"}]},
    {cle: "domotique", titre: "Home Assistant", aide: "Sur une machine de la maison : les services du Pi sont déjà joignables",
     regles: [{proto: "tcp", ports: "8123", libelle: "Home Assistant"}]},
    {cle: "reveil", titre: "Réveil à distance",
     aide: "Wake-on-LAN envoyé par une application du téléphone (Moonlight…). Inutile pour le bouton « Réveiller » du panneau, qui part du Pi lui-même",
     regles: [{proto: "udp", ports: "9", libelle: "Réveil (Wake-on-LAN)"}]}
  ];

  /* Remplit le formulaire, et rend le nombre de règles que le modèle posera.
     L ORDRE EST OBLIGATOIRE : majSens vide le champ des ports dès que le protocole n est
     ni TCP ni UDP. Écrire les ports avant le protocole les perdrait en silence. */
  function remplirModele(m, ch) {
    var r0 = m.regles[0];
    ch.proto.value = r0.proto;
    ch.maj();
    ch.ports.value = r0.ports;
    /* Un libellé que l utilisateur a écrit est le SIEN : on ne l écrase pas. Mais celui
       qu un PRÉCÉDENT clic de modèle a posé ne vient pas de lui — le garder faisait créer
       des règles intitulées « NAS (partage Windows) » ouvrant les ports de Moonlight.
       On retient donc ce qu on a écrit soi-même, pour savoir qu on peut le remplacer.
       « ch » doit survivre d un clic au suivant : un objet neuf à chaque fois ne se
       souviendrait de rien, et c était précisément le défaut. */
    /* Un modèle à plusieurs règles remplit des lignes qui PARTAGENT un seul libellé :
       proposer « Moonlight (TCP) » collerait « (TCP) » sur la règle UDP. Le nom du service
       convient aux deux. Un modèle à une seule règle garde son libellé détaillé. */
    var propose = m.regles.length > 1 ? m.titre : r0.libelle;
    if (!ch.lib.value || ch.lib.value === ch.libAuto) {
      ch.lib.value = propose;
      ch.libAuto = propose;
    }
    return m.regles.length;
  }

  /* ---- Réveil à distance : état du module ----
     Déclaré AVANT la couture de test, qui exporte ces deux objets par valeur : déclarés
     plus bas, ils vaudraient encore undefined au moment de l export. Pour la même raison
     « etatsReveil » est modifié en place et jamais réaffecté. Object.create(null) : une
     ressource nommée « constructor » ne doit pas lire une fonction héritée. */
  var ETAT_REVEIL_TEXTE = {
    allume: "allumé",
    eteint: "éteint",
    autre: "une autre machine répond à cette adresse : vérifiez la MAC ou réservez l'adresse dans la box",
    inconnu: "état inconnu"
  };
  var etatsReveil = Object.create(null);
  /* L horloge du module, consultée PARTOUT — clic, rythme rapide, interrogation : les tests
     la remplacent, et une seule lecture de Date.now() oubliée ailleurs les rendrait faux. */
  var horloge = Date.now;
  var dernierEtatReveil = -Infinity, etatReveilEnVol = false;
  var rapideJusqua = -Infinity, rapideId = null;
  var REVEIL_PAS = 15000, REVEIL_PAS_RAPIDE = 3000, REVEIL_DUREE_RAPIDE = 120000;

  if (typeof module !== "undefined" && module.exports) {
    module.exports = {
      renderAcces: renderAcces,
      renderGroupes: renderGroupes,
      renderRegles: renderRegles,
      renderConfirmation: renderConfirmation,
      renderRedemarrage: renderRedemarrage,
      montrerOnglet: montrerOnglet,
      majBascule: majBascule,
      ouvrirAjoutMembre: ouvrirAjoutMembre,
      ouvrirNouvelleRegle: ouvrirNouvelleRegle,
      ouvrirNouvelleRessource: ouvrirNouvelleRessource,
      renderMap: renderMap,
      /* « poll » et « ouvrirReglages » sont exposés pour que les tests exercent le
         TRAITEMENT d'une réponse, et non seulement la requête : un relevé jeté à tort et
         un bouton qui part deux fois ne se voient pas autrement. */
      poll: poll,
      ouvrirReglages: ouvrirReglages,
      openAcces: openAcces,
      fluxSortants: fluxSortants,
      fluxEntrants: fluxEntrants,
      groupesNommes: groupesNommes,
      appareilSansInternet: appareilSansInternet,
      MODELES_REGLE: MODELES_REGLE,
      remplirModele: remplirModele,
      destRang: destRang,
      fluxTexte: fluxTexte,
      humanRate: humanRate,
      mapTier: mapTier,
      renderReveil: renderReveil,
      renderCleReveil: renderCleReveil,
      reveillables: reveillables,
      appliquerEtats: appliquerEtats,
      boutonReveil: boutonReveil,
      majEtatReveil: majEtatReveil,
      instructionsRaccourci: instructionsRaccourci,
      setHorloge: setHorloge,
      ETAT_REVEIL_TEXTE: ETAT_REVEIL_TEXTE,
      etatsReveil: etatsReveil,
      setState: function (d) { state = d; },
      mapReset: function () { mapFocus = null; },
      mapClick: function (node) { onMapClick({target: node}); },
      mapFocusKey: function () { return mapFocus; }
    };
  }

  /* ---- Accès ---- */
  /* Le panneau n'évalue RIEN : il affiche ce que « wg-pi json » a déjà résolu. Dupliquer
     ici l'évaluation des règles ferait dériver les deux implémentations, et la vue
     finirait par annoncer un cloisonnement que le pare-feu n'applique pas. */
  /* Les rangs commencent à 1 : « if (DEST_RANG[d]) » tiendrait un 0 pour absent. */
  var DEST_RANG = {tout: 1, internet: 2, maison: 3, pi: 4};
  function destRang(d) {
    if (DEST_RANG[d]) { return DEST_RANG[d]; }
    return d.indexOf("res:") === 0 ? 5 : 6;
  }
  function fluxTexte(f) {
    /* « tcpudp » vient du fichier : ce n est ni du français ni un mot que l utilisateur a
       tapé. La liste des règles disait déjà « TCP et UDP » ; la matrice, la carte et la
       fiche d appareil affichaient le jeton brut, dans le même écran. */
    var t = f.proto === "any" ? "tout" : (f.proto === "tcpudp" ? "TCP et UDP" : f.proto);
    if (f.ports) { t += " " + f.ports; }
    if (f.sens === "deux") { t += " ⇄"; }
    return t;
  }

  /* TOUTES les règles d un groupe vers une destination, et non la première.
     Un modèle comme Moonlight pose deux règles vers la même destination, une par
     protocole : n en montrer qu une faisait annoncer par la carte et par la matrice un
     cloisonnement plus étroit que le vrai. Sur l onglet Accès la liste des règles juste en
     dessous rattrapait le coup ; sur la carte, il n y a rien à côté. */
  function fluxVers(g, d) {
    return (g.flux || []).filter(function (x) { return x.dest === d; });
  }

  /* Le texte de plusieurs règles vers une même destination, dans l ordre des règles. */
  function fluxTexteListe(fs) {
    return fs.map(fluxTexte).join(" + ");
  }
  function renderAcces() {
    var a = state.acces || {}, sect = $("p-acc");
    if (!sect) { return; }
    var groupes = a.groupes || [], pill = $("acc-state"), warn = $("acc-warn");

    /* L'état affiché vient du noyau, jamais d'un fichier de réglages : un panneau qui
       annonce « filtrage actif » sur la foi d'un fichier mentirait dès qu'un « ufw reload »
       ou un redémarrage de Docker a effacé les chaînes. */
    var mode = a.mode || "ouvert", noyau = a.noyau || "inconnu";
    warn.hidden = true;
    if (mode !== "filtre") {
      pill.textContent = "Aucun cloisonnement";
      pill.className = "pill";
    } else if (noyau === "actif") {
      pill.textContent = "Filtrage actif";
      pill.className = "pill ok";
    } else if (noyau === "inconnu") {
      pill.textContent = "Filtrage demandé";
      pill.className = "pill";
      warn.textContent = "L'état du pare-feu n'a pas pu être lu : impossible de confirmer que vos règles sont appliquées.";
      warn.hidden = false;
    } else {
      pill.textContent = "Règles non appliquées";
      pill.className = "pill bad";
      warn.textContent = "Vos règles ne sont PAS appliquées en ce moment : tous vos appareils peuvent se joindre. Lancez « sudo wg-pi access on » sur le Pi.";
      warn.hidden = false;
    }

    /* Colonnes : l'ensemble des destinations citées par au moins une règle. La matrice est
       donc en O(groupes x destinations) — quelques dizaines de cellules au plus, quel que
       soit le nombre d'appareils. */
    var dests = Object.create(null);
    groupes.forEach(function (g) {
      (g.flux || []).forEach(function (f) { dests[f.dest] = f.label; });
    });
    var cols = Object.keys(dests).sort(function (x, y) {
      var r = destRang(x) - destRang(y);
      return r !== 0 ? r : (dests[x] < dests[y] ? -1 : 1);
    });

    var box = $("acc-matrix");
    box.textContent = "";
    if (!cols.length) {
      var vide = el("div", "empty");
      vide.append(el("div", null, mode === "filtre"
        ? "Aucune règle : avec le filtrage actif, rien ne passerait."
        : "Aucune règle d'accès. Créez des groupes et des règles depuis le Pi : sudo wg-pi access allow"));
      box.appendChild(vide);
    } else {
      var tbl = el("table", "matrix"), thead = el("thead"), trh = el("tr");
      trh.appendChild(el("th", "corner", "Groupe"));
      cols.forEach(function (d) {
        var th = el("th", null, dests[d]);
        th.title = d;
        trh.appendChild(th);
      });
      thead.appendChild(trh);
      tbl.appendChild(thead);
      var tb = el("tbody");
      groupes.forEach(function (g) {
        var tr = el("tr"), nb = (g.appareils || []).length;
        var th = el("th");
        th.appendChild(el("b", null, g.libelle));
        th.appendChild(el("small", null, nb + (nb === 1 ? " appareil" : " appareils")));
        if (g.auto) { th.appendChild(el("small", "auto", "automatique")); }
        th.title = (g.appareils || []).join(", ");
        tr.appendChild(th);
        cols.forEach(function (d) {
          var fs = fluxVers(g, d);
          var f = fs[0];
          var td = el("td");
          if (f) {
            td.className = "yes";
            td.appendChild(el("span", null, fluxTexteListe(fs)));
            td.title = fs.map(function (x) { return x.titre || ""; }).join(" · ");
          } else {
            td.className = "no";
            td.setAttribute("aria-label", "aucune règle");
          }
          tr.appendChild(td);
        });
        tb.appendChild(tr);
      });
      tbl.appendChild(tb);
      box.appendChild(tbl);
    }

    /* Les ports en écoute sur le Pi : la partie « les accès derrière » que personne ne
       voit. Un service publié sur toutes les interfaces, par exemple un conteneur Docker,
       est atteignable par chacun des appareils du VPN. */
    var note = $("acc-listen"), ports = a.ecoute || [];
    if (ports.length) {
      note.textContent = "Ports en écoute sur le Pi, joignables depuis le VPN : " + ports.join(", ")
        + " — un service publié sur toutes les interfaces, par exemple un conteneur Docker, est atteignable par chacun de vos appareils.";
      note.hidden = false;
    } else {
      note.hidden = true;
    }
  }

  /* ---- Serveur ---- */
  /* « Un redémarrage est demandé » ne se voyait que dans la fenêtre « Mises à jour », qu'il
     faut ouvrir exprès — alors que « wg-pi check » le dit en clair. Quelqu'un qui installe
     ses mises à jour puis revient regarder le panneau n'avait aucun moyen de l'apprendre,
     et son Pi tournait encore sur l'ancien noyau.

     Le texte n'est réécrit qu'au changement : « role=status » est relu par un lecteur
     d'écran à chaque modification, et le relevé tourne toutes les deux secondes. */
  function renderRedemarrage() {
    var box = $("reboot-note");
    if (!box) { return; }
    var demande = !!(state && state.reboot);
    if (inchange("reboot", String(demande))) { return; }
    box.textContent = "";
    if (!demande) { box.hidden = true; return; }
    var l = el("div", "alert-ligne");
    l.append(el("b", null, "Un redémarrage du Pi est demandé."),
             el("span", null, "Des mises à jour déjà installées ne prendront effet qu'après."
               + " Tant qu'il n'a pas eu lieu, le système tourne encore sur l'ancienne version."),
             /* boutonTexte marque « data-admin » : la règle de masquage du thème le retire
                d'elle-même pour un compte de consultation, qui ne modifie rien. Mieux vaut
                ne pas proposer ce que la route refuserait. */
             boutonTexte("Redémarrer le Pi", "danger", function () {
               confirmer("Redémarrer le Pi maintenant ?",
                         "Le VPN sera coupé le temps du démarrage, en général moins d'une"
                         + " minute. Le panneau perdra le contact, puis reviendra tout seul.",
                         "Redémarrer", "/api/reboot", "Redémarrage lancé");
             }));
    box.append(l);
    box.hidden = false;
  }

  function renderServer() {
    var s = state.server;
    var pill = $("srv-state");
    pill.textContent = s.running ? "Serveur actif" : "Serveur arrêté";
    pill.className = "pill " + (s.running ? "ok" : "bad");
    $("srv-endpoint").textContent = s.endpoint;
    $("srv-net").textContent = s.net;
    $("srv-online").textContent = s.online + " / " + s.total;
    $("d-pubkey").textContent = s.pubkey || "—";
    $("d-port").textContent = s.port + " (UDP)";
    $("d-net6").textContent = s.net6 || "désactivé";
    $("d-dns").textContent = s.dns || "—";
    $("d-keepalive").textContent = s.keepalive + " s";
    $("d-lan").textContent = s.lan_net || "—";
    $("d-mode").textContent = s.default_route === "split" ? "Réseau de la maison" : "Tout le trafic";
    $("d-version").textContent = "wg-pi " + s.version;
  }

  /* ---- Appareils ---- */
  function makeRow(name) {
    var r = {name: name, el: el("div", "row")};
    r.spark = svgEl("svg", "spark");
    r.spark.setAttribute("viewBox", "0 0 100 30");
    r.spark.setAttribute("preserveAspectRatio", "none");
    r.spark.setAttribute("aria-hidden", "true");
    r.area = svgEl("path");
    r.spark.appendChild(r.area);
    r.avatar = el("div", "avatar");
    r.ini = el("span");
    r.avatar.append(r.ini, el("span", "dot"));
    var info = el("div", "info"), l1 = el("div", "l1");
    r.nameEl = el("span", "name"); r.mode = el("span", "badge"); r.off = el("span", "badge off", "Désactivé");
    r.grp = el("span", "badge grp");
    /* Collée au mode qu'elle contredit, et SANS data-admin : la règle de masquage du
       compte de consultation cacherait l'information à celui qui en a le plus besoin. */
    r.alerte = el("span", "badge alerte");
    l1.append(r.nameEl, r.mode, r.alerte, r.grp, r.off);
    r.ips = el("span", "ips mono"); r.status = el("span", "status");
    var l2 = el("div", "l2"); l2.append(r.ips, r.status);
    info.append(l1, l2);
    r.traffic = el("div", "traffic"); r.rates = el("div", "rates"); r.totals = el("div", "totals");
    r.traffic.append(r.rates, r.totals);
    var act = el("div", "actions"), sw = el("label", "switch");
    r.toggle = el("input"); r.toggle.type = "checkbox";
    sw.append(r.toggle, el("span", "slider"));
    r.acc = iconBtn("acces", "Ce que cet appareil peut joindre");
    r.acc.addEventListener("click", function () { openAcces(r.name); });
    r.qr = iconBtn("qr", "QR code"); r.ren = iconBtn("edit", "Renommer");
    r.dl = el("a", "icon-btn"); r.dl.innerHTML = ICONS.download;
    r.dl.title = "Télécharger le fichier .conf"; r.dl.setAttribute("aria-label", r.dl.title);
    r.del = iconBtn("trash", "Supprimer", "danger");
    /* Marquées « data-admin » : masquées pour un compte de consultation, parce qu'elles
       ne feraient rien. Le refus réel est côté serveur — la garde unique de do_POST pour
       les mutations, et le refus des deux GET pour le .conf et le QR code, qui
       contiennent la clé privée de l'appareil. */
    [sw, r.qr, r.ren, r.dl, r.del].forEach(function (e) { e.setAttribute("data-admin", ""); });
    act.append(sw, r.acc, r.qr, r.ren, r.dl, r.del);
    /* Le sparkline est POSE EN SUPERPOSITION, hors de la grille : « r.main » porte seul
       la mise en colonnes. Si « position:absolute » venait a ne pas s appliquer, la
       grille resterait intacte au lieu de se decaler d une colonne. */
    r.main = el("div", "row-main");
    r.main.append(r.avatar, info, r.traffic, act);
    r.el.append(r.spark, r.main);
    r.toggle.addEventListener("change", function () { setEnabled(r, r.toggle.checked); });
    r.qr.addEventListener("click", function () { openQR(r.name, false); });
    r.ren.addEventListener("click", function () { openRename(r.name); });
    r.del.addEventListener("click", function () { openDelete(r.name); });
    return r;
  }
  function fillRow(r, p) {
    r.nameEl.textContent = p.name;
    r.ini.textContent = initials(p.name);
    r.avatar.style.background = color(p.name);
    r.el.classList.toggle("disabled", !p.enabled);
    r.el.classList.toggle("online", p.connected);
    r.mode.textContent = p.mode === "full" ? "Tout le trafic" : "Réseau maison";
    var muet = appareilSansInternet(p.name);
    r.alerte.hidden = !muet;
    if (muet) {
      r.alerte.textContent = "sans Internet";
      r.alerte.title = "Cet appareil envoie tout son trafic par la maison, mais aucun de ses "
        + "groupes n'a le droit de joindre Internet : les noms de sites se résoudront et "
        + "aucune page ne chargera.";
    }
    r.mode.title = p.mode === "full" ? "Tout le trafic de l'appareil passe par la maison" : "Seul l'accès au réseau de la maison passe par le VPN";
    r.off.hidden = p.enabled;
    /* La pastille ne montre que les groupes NOMMÉS : « tous » contient tout le monde, donc
       l'afficher sur chaque ligne n'apprendrait rien. */
    var gs = groupesNommes(p), acc = state.acces || {};
    r.grp.hidden = !gs.length;
    if (gs.length) {
      r.grp.textContent = gs.map(function (id) {
        return ((acc.groupes || []).filter(function (x) { return x.id === id; })[0] || {}).libelle || id;
      }).join(" · ");
      r.grp.className = "badge grp " + mapGroupClass(acc.groupes || [], gs[0]);
      r.grp.title = gs.length === 1 ? "Groupe de cet appareil" : "Groupes de cet appareil";
    }
    r.ips.textContent = p.ip + (p.ip6 ? "  ·  " + p.ip6 : "");
    var st;
    if (!p.enabled) { st = "Accès coupé : l'appareil ne peut plus se connecter"; }
    else if (p.connected) { st = "Connecté" + (p.endpoint ? " depuis " + hostOf(p.endpoint) : ""); }
    else if (p.age != null) { st = "Vu " + ago(p.age); }
    else { st = "Jamais connecté"; }
    r.status.textContent = st;
    r.status.className = "status" + (p.connected ? " on" : "");
    r.rates.textContent = (p.connected || p.down || p.up) ? "↓ " + rate(p.down) + "   ↑ " + rate(p.up) : "";
    r.totals.textContent = (p.rx || p.tx) ? "Total ↓ " + bytes(p.tx) + " · ↑ " + bytes(p.rx) : "";
    r.totals.title = "Reçu (↓) et envoyé (↑) par l'appareil depuis le démarrage du VPN";
    r.traffic.hidden = !r.rates.textContent && !r.totals.textContent;
    if (!r.busy) { r.toggle.checked = p.enabled; }
    r.toggle.title = p.enabled ? "Accès autorisé : cliquez pour le couper" : "Accès coupé : cliquez pour le rétablir";
    r.toggle.setAttribute("aria-label", r.toggle.title);
    r.dl.href = "/device/" + encodeURIComponent(p.name) + "/conf";
    r.dl.setAttribute("download", p.name + ".conf");
    drawSpark(r, (history[p.name] || {samples: []}).samples);
  }
  function drawSpark(r, s) {
    var max = Math.max.apply(null, s.concat([0]));
    if (max < 2048) { r.area.setAttribute("d", ""); return; }
    var n = 40, off = n - s.length, d = "M0,30";
    for (var i = 0; i < s.length; i++) {
      d += " L" + ((off + i) * 100 / (n - 1)).toFixed(1) + "," + (30 - s[i] / max * 26).toFixed(1);
    }
    r.area.setAttribute("d", d + " L100,30 Z");
  }
  function compare(a, b) {
    if (sortKey === "seen") {
      var ka = a.connected ? -1 : (a.age == null ? 1e12 : a.age), kb = b.connected ? -1 : (b.age == null ? 1e12 : b.age);
      if (ka !== kb) { return ka - kb; }
    } else if (sortKey === "traffic") {
      var ta = a.rx + a.tx, tb = b.rx + b.tx;
      if (ta !== tb) { return tb - ta; }
    }
    return a.name.localeCompare(b.name, "fr");
  }
  function renderList() {
    var list = $("list"), q = query.trim().toLowerCase();
    var peers = state.peers.filter(function (p) { return !q || (p.name + " " + p.ip + " " + p.ip6).toLowerCase().indexOf(q) >= 0; });
    peers.sort(compare);
    var names = Object.create(null), wanted = [];
    peers.forEach(function (p) {
      var r = rows[p.name] || (rows[p.name] = makeRow(p.name));
      fillRow(r, p);
      names[p.name] = true;
      wanted.push(r.el);
    });
    Object.keys(rows).forEach(function (n) {
      if (!names[n]) { rows[n].el.remove(); if (!state.peers.some(function (p) { return p.name === n; })) { delete rows[n]; } }
    });
    var empty = $("empty");
    if (!wanted.length) {
      if (!empty) { empty = el("div", "empty"); empty.id = "empty"; }
      var kind = state.peers.length ? "q:" + query.trim() : "none";
      if (empty.getAttribute("data-kind") !== kind) {   /* reconstruit seulement si le message change */
        empty.setAttribute("data-kind", kind);
        empty.textContent = "";
        if (state.peers.length) { empty.append(el("div", null, "Aucun appareil ne correspond à « " + query.trim() + " ».")); }
        else {
          empty.append(el("div", null, "Aucun appareil pour l'instant."));
          var b = el("button", "btn primary"); b.type = "button"; b.innerHTML = ICONS.plus; b.append(el("span", null, "Ajouter le premier"));
          b.setAttribute("data-admin", "");
          b.addEventListener("click", openNew); empty.append(b);
        }
      }
      if (empty.parentNode !== list) { list.appendChild(empty); }
    } else if (empty) { empty.remove(); }
    /* ne réordonne le DOM que si l'ordre a changé (évite de perdre le focus) */
    var current = Array.prototype.filter.call(list.children, function (c) { return c.id !== "empty"; });
    var same = current.length === wanted.length && wanted.every(function (e, i) { return current[i] === e; });
    if (!same) { wanted.forEach(function (e) { list.appendChild(e); }); }
    $("count").textContent = state.peers.length ? String(state.peers.length) : "";
  }

  /* ---- Actions ---- */
  function setEnabled(r, on) {
    r.busy = true; r.toggle.disabled = true;
    api("POST", peerUrl(r.name, on ? "enable" : "disable"), {}).then(function () {
      toast(on ? "Accès de « " + r.name + " » rétabli" : "Accès de « " + r.name + " » coupé");
      poll();
    }).catch(function (e) {
      r.toggle.checked = !on;
      if (e.message !== "session") { toast(e.message, true); }
    }).then(function () { r.busy = false; r.toggle.disabled = false; });
  }
  var dlg = $("dlg"), dbody = $("dlg-body");
  function openDialog(title, build) {
    dbody.textContent = "";
    var head = el("div", "dlg-head"), h = el("h3", null, title);
    h.id = "dlg-title";
    var x = iconBtn("close", "Fermer");
    x.addEventListener("click", closeDialog);
    head.append(h, x);
    dbody.append(head);
    build(dbody);
    if (!dlg.open) { if (dlg.showModal) { dlg.showModal(); } else { dlg.setAttribute("open", ""); } }
  }
  function closeDialog() { if (dlg.open) { if (dlg.close) { dlg.close(); } else { dlg.removeAttribute("open"); } } }
  /* Fermeture par clic sur le fond, seulement si le clic a aussi commencé sur le fond
     (une sélection de texte relâchée à l'extérieur ne doit pas fermer la fenêtre) */
  var downOnBackdrop = false;
  dlg.addEventListener("pointerdown", function (e) { downOnBackdrop = e.target === dlg; });
  dlg.addEventListener("click", function (e) { if (e.target === dlg && downOnBackdrop) { closeDialog(); } downOnBackdrop = false; });
  /* Erreur d'une fenêtre déjà fermée : affichée en notification plutôt que perdue */
  function showError(f, err, ok, x) {
    if (f.isConnected && dlg.open) { err.textContent = x.message; err.hidden = false; ok.disabled = false; }
    else if (x.message !== "session") { toast(x.message, true); }
  }
  function actionsBar(cancelText, okText, okClass) {
    var bar = el("div", "dlg-actions"), cancel = el("button", "btn ghost", cancelText), ok = el("button", "btn " + okClass, okText);
    cancel.type = "button"; ok.type = "submit";
    cancel.addEventListener("click", closeDialog);
    bar.append(cancel, ok);
    return {bar: bar, ok: ok};
  }
  function errorBox() { var e = el("div", "note bad"); e.hidden = true; return e; }
  function nameInput(id, value) {
    var inp = el("input"); inp.id = id; inp.type = "text"; inp.required = true; inp.maxLength = 15;
    inp.pattern = "[A-Za-z0-9_][A-Za-z0-9_\\-]{0,14}"; inp.placeholder = "ex. telephone, pc-salon";
    inp.autocomplete = "off"; inp.spellcheck = false; inp.setAttribute("autocapitalize", "off");
    inp.value = value || "";
    return inp;
  }
  function step(iconName, title, items) {
    var s = el("div", "step"), h = el("h4"), ol = el("ol");
    h.innerHTML = ICONS[iconName]; h.append(document.createTextNode(title));
    items.forEach(function (t) { ol.append(el("li", null, t)); });
    s.append(h, ol);
    return s;
  }
  function openQR(name, isNew) {
    openDialog(name, function (b) {
      if (isNew) { b.append(el("div", "note ok", "Appareil créé : scannez ce QR code avec l'application WireGuard.")); }
      var wrap = el("div", "qr-wrap"), img = el("img", "qr");
      img.alt = "QR code de configuration de " + name;
      img.src = "/device/" + encodeURIComponent(name) + "/qr?v=" + Date.now();
      var steps = el("div", "steps");
      steps.append(step("phone", "Téléphone ou tablette", ["Installez l'application WireGuard.", "Touchez + › Scanner un code QR.", "Visez ce QR code, puis activez le tunnel."]));
      var pc = step("laptop", "Ordinateur", ["Téléchargez le fichier de configuration.", "WireGuard › Importer un tunnel depuis un fichier."]);
      var a = el("a", "btn primary"); a.innerHTML = ICONS.download; a.append(el("span", null, "Télécharger " + name + ".conf"));
      a.href = "/device/" + encodeURIComponent(name) + "/conf"; a.setAttribute("download", name + ".conf");
      pc.append(a);
      steps.append(pc);
      wrap.append(img, steps);
      b.append(wrap, el("p", "hint", "Ce QR code et ce fichier contiennent la clé privée de l'appareil : ne les partagez pas."));
    });
  }
  function choice(value, title, desc, checked) {
    var l = el("label", "choice" + (checked ? " on" : "")), r = el("input"), t = el("span", "choice-text");
    r.type = "radio"; r.name = "mode"; r.value = value; r.checked = checked;
    t.append(el("b", null, title), el("span", null, desc));
    l.append(r, t);
    return l;
  }
  function openNew() {
    var def = state && state.server.default_route === "split" ? "split" : "full";
    openDialog("Nouvel appareil", function (b) {
      var f = el("form", "form"), lab = el("label", "field", "Nom de l'appareil"), inp = nameInput("new-name");
      lab.htmlFor = "new-name";
      var modes = el("div", "choices");
      modes.append(choice("full", "Tout le trafic", "Wi-Fi publics sécurisés, Internet « depuis la maison ».", def === "full"),
                   choice("split", "Réseau de la maison", "NAS, PC de jeu, imprimante… le reste passe en direct.", def === "split"));
      modes.addEventListener("change", function () {
        modes.querySelectorAll(".choice").forEach(function (c) { c.classList.toggle("on", c.querySelector("input").checked); });
      });
      var err = errorBox(), act = actionsBar("Annuler", "Créer l'appareil", "primary");
      f.append(lab, inp, el("div", "hint", "1 à 15 caractères : lettres, chiffres, - et _ (sans espace ni accent)."),
               el("div", "field", "Ce que l'appareil fait passer par la maison"), modes, err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        var mode = (f.querySelector("input[name=mode]:checked") || {}).value || "full";
        api("POST", "/api/peers", {name: inp.value.trim(), mode: mode}).then(function (d) {
          poll();
          if (f.isConnected && dlg.open) { openQR(d.name, true); } else { toast("Appareil « " + d.name + " » créé"); }
        }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
      setTimeout(function () { inp.focus(); }, 30);
    });
  }
  function openRename(name) {
    openDialog("Renommer « " + name + " »", function (b) {
      var f = el("form", "form"), lab = el("label", "field", "Nouveau nom"), inp = nameInput("ren-name", name);
      lab.htmlFor = "ren-name";
      var err = errorBox(), act = actionsBar("Annuler", "Renommer", "primary");
      f.append(lab, inp, el("div", "hint", "Rien à changer sur l'appareil : son accès continue de fonctionner."), err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        var to = inp.value.trim();
        api("POST", peerUrl(name, "rename"), {name: to}).then(function () {
          if (f.isConnected) { closeDialog(); }
          toast("« " + name + " » s'appelle maintenant « " + to + " »");
          history[to] = history[name]; delete history[name];
          poll();
        }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
      setTimeout(function () { inp.focus(); inp.select(); }, 30);
    });
  }
  function openDelete(name) {
    openDialog("Supprimer « " + name + " » ?", function (b) {
      var f = el("form", "form"), err = errorBox(), act = actionsBar("Annuler", "Supprimer définitivement", "danger");
      f.append(el("p", null, "L'appareil ne pourra plus se connecter et sa configuration sera effacée. Pour couper l'accès temporairement, utilisez plutôt l'interrupteur."), err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true;
        api("POST", peerUrl(name, "delete"), {}).then(function () {
          if (f.isConnected) { closeDialog(); }
          toast("« " + name + " » supprimé"); delete history[name]; poll();
        }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
    });
  }

  /* ---- Groupes, ressources et règles ---- */
  /* Tout passe par les routes du panneau, qui appellent wg-pi. Rien n'est écrit ici :
     le JavaScript propose, le script dispose — et c'est lui qui tient le verrou. */
  function acces() { return (state && state.acces) || {}; }
  function groupesTous() { return acces().groupes || []; }
  function groupesNommesListe() {
    return groupesTous().filter(function (g) { return !g.auto; });
  }
  function regleToutes() {
    var out = [];
    groupesTous().forEach(function (g) {
      (g.flux || []).forEach(function (f) { out.push({groupe: g, flux: f}); });
    });
    return out;
  }
  function libelleProto(f) {
    if (f.proto === "any" || !f.proto) { return "tous les ports"; }
    /* « TCPUDP » ne veut rien dire pour qui lit : une règle qui porte les deux protocoles
       se nomme comme on la décrit à voix haute. */
    var nom = f.proto === "tcpudp" ? "TCP et UDP" : f.proto.toUpperCase();
    if (!f.ports) { return nom; }
    return nom + " " + f.ports;
  }
  /* « data-admin » va sur le BOUTON de retrait, jamais sur la pastille : posé sur la
     pastille, il masquait le nom de l'appareil lui-même, et un compte de consultation
     voyait tous les groupes vides — c'est-à-dire un mensonge, pas une restriction. */
  function puce(texte, surRetrait) {
    var c = el("span", "chip" + (surRetrait ? "" : " plain"), texte);
    if (surRetrait) {
      var x = el("button", null, "×");
      x.type = "button"; x.title = "Retirer"; x.setAttribute("aria-label", "Retirer " + texte);
      x.setAttribute("data-admin", "");
      x.addEventListener("click", function () { surRetrait(x); });
      c.append(x);
    }
    return c;
  }
  /* Un envoi en cours désactive son bouton. Sans cela, deux clics rapides font deux
     écritures — et chacune réarme le minuteur d'annulation de deux minutes. */
  function envoiUnique(bouton, lancer) {
    if (!bouton || bouton.disabled) { return; }
    bouton.disabled = true;
    lancer().catch(function (x) {
      if (x && x.message !== "session") { toast(x.message, true); }
    }).then(function () { bouton.disabled = false; });
  }
  /* Un rendu qui reconstruit son conteneur alors que rien n'a changé vole le focus et
     avale les clics : le relevé tourne toutes les deux secondes, et il suffit de viser
     « Supprimer » au mauvais moment. On ne redessine que sur changement réel. */
  var signatures = Object.create(null);
  function inchange(cle, valeur) {
    if (signatures[cle] === valeur) { return true; }
    signatures[cle] = valeur;
    return false;
  }
  function boutonTexte(libelle, classe, action) {
    var b = el("button", "btn " + classe, libelle);
    b.type = "button";
    b.setAttribute("data-admin", "");
    b.addEventListener("click", function () { action(b); });
    return b;
  }
  /* Une écriture a abouti : on prévient, on signale une application ratée, et on
     rafraîchit. L'avertissement n'est PAS avalé : une règle enregistrée mais non
     appliquée doit se voir, sinon le panneau laisserait croire qu'elle protège. */
  function apresEcriture(d, message) {
    toast(message);
    if (d && d.avertissement) { toast(d.avertissement, true); }
    /* Le bandeau de confirmation se déduit de l'état renvoyé par le serveur, donc il
       apparaîtra au prochain relevé. Le dire tout de suite évite deux secondes pendant
       lesquelles un minuteur est armé sans que rien à l'écran ne le laisse voir. */
    if (d && d.aconfirmer) {
      toast("Règles appliquées : confirmez dans les deux minutes, sinon tout revient en arrière.");
    }
    poll();
  }

  function renderGroupes() {
    var box = $("grp-list"), rbox = $("res-list");
    if (!box || !rbox) { return; }
    var nommes = groupesNommesListe(), res = acces().ressources || [];
    $("c-grp").textContent = nommes.length ? String(nommes.length) : "";
    $("c-acc").textContent = regleToutes().length ? String(regleToutes().length) : "";
    if (inchange("groupes", JSON.stringify([nommes, res]))) { return; }

    box.textContent = "";
    if (!nommes.length) {
      box.append(el("p", "regle-vide", "Aucun groupe pour l'instant. Créez-en un, puis glissez-y des appareils."));
    }
    nommes.forEach(function (g) {
      var tuile = el("div", "tile"), tete = el("div");
      tete.append(el("b", null, g.libelle), el("div", "sub", g.id));
      var ch = el("div", "chips");
      (g.appareils || []).forEach(function (d) {
        ch.append(puce(d, function (bouton) { quitterGroupe(d, g, bouton); }));
      });
      if (!(g.appareils || []).length) { ch.append(puce("aucun appareil", null)); }
      var fin = el("div", "push");
      fin.append(boutonTexte("Ajouter un appareil", "ghost", function () { ouvrirAjoutMembre(g); }),
                 boutonTexte("Supprimer", "ghost danger", function () { ouvrirSupprGroupe(g); }));
      tuile.append(tete, ch, fin);
      box.append(tuile);
    });

    rbox.textContent = "";
    if (!res.length) {
      rbox.append(el("p", "regle-vide", "Aucune ressource. Nommez une machine de la maison pour pouvoir y donner accès."));
    }
    res.forEach(function (r) {
      var tuile = el("div", "tile"), tete = el("div");
      /* La MAC n est affichée que si elle existe : une mention « réveil : — » sur chaque
         ressource ferait du bruit chez tous ceux qui ne s en servent pas. */
      tete.append(el("b", null, r.libelle),
                  el("div", "sub mono", r.cible + " · " + r.id + (r.mac ? " · réveil " + r.mac : "")));
      var fin = el("div", "push");
      /* Une ressource avec MAC est réveillable : voyant, état et bouton « Réveiller », comme
         sur la carte de la page principale. L état n entre PAS dans la signature plus
         haut : il change toutes les quinze secondes, et reconstruire la liste à chaque fois
         volerait le clic. peindreVoyants le pose en place, ici et à chaque relevé. */
      if (r.mac) {
        tuile.setAttribute("data-reveil-id", r.id);
        tuile.append(voyantReveil());
        tete.append(texteEtatReveil("div"));
        fin.append(boutonReveil(r));
      }
      fin.append(boutonTexte("Modifier", "ghost", function () { ouvrirNouvelleRessource(r); }),
                 boutonTexte("Supprimer", "ghost danger", function () { ouvrirSupprRessource(r); }));
      tuile.append(tete, fin);
      rbox.append(tuile);
    });
    peindreVoyants();
  }

  function renderRegles() {
    var box = $("acc-rules");
    if (!box) { return; }
    var toutes = regleToutes();
    if (inchange("regles", JSON.stringify(toutes))) { return; }
    box.textContent = "";
    if (!toutes.length) {
      box.append(el("p", "regle-vide", "Aucune règle. Tant qu'il n'y en a pas, activer le filtrage couperait tout."));
      return;
    }
    toutes.forEach(function (x) {
      var l = el("div", "regle");
      l.append(el("span", "chip plain", x.groupe.libelle), el("span", "fleche", "→"),
               el("b", null, x.flux.label), el("span", "chip plain", libelleProto(x.flux)));
      if (x.flux.sens === "deux") { l.append(el("span", "chip plain", "les deux sens")); }
      var fin = el("div", "push");
      fin.append(boutonTexte("Modifier", "ghost", function () { ouvrirNouvelleRegle(x); }),
                 boutonTexte("Supprimer", "ghost danger", function () { ouvrirSupprRegle(x); }));
      l.append(fin);
      box.append(l);
    });
  }

  /* ---- Réveil à distance ---- */
  /* Le panneau n envoie rien lui-même : « Réveiller » poste /api/reveil/<id>, qui lance
     « wg-pi wake ». Les voyants viennent de « wg-pi wake --etat », par /api/etat-reveil.
     Les éléments sont MARQUÉS par « data-reveil-id », et retrouvés par cette marque : la
     carte et les tuiles se reconstruisent rarement, les voyants changent souvent. */
  function setHorloge(fn) { horloge = typeof fn === "function" ? fn : Date.now; }

  /* Les ressources qui portent une MAC. Jamais d exception : un relevé sans vue d accès —
     installation ancienne, réponse tronquée — donne une liste vide, et la carte se cache. */
  function reveillables() {
    var res = acces().ressources;
    if (!Array.isArray(res)) { return []; }
    return res.filter(function (r) { return r && r.id && r.mac; }).map(function (r) {
      return {id: r.id, libelle: r.libelle || r.id, cible: r.cible || "", mac: r.mac};
    });
  }
  /* Un état que le panneau ne connaît pas — ou une clé héritée comme « constructor » —
     devient « inconnu », jamais un texte vide ni une fonction affichée. */
  function etatValide(e) {
    return typeof e === "string" && Object.prototype.hasOwnProperty.call(ETAT_REVEIL_TEXTE, e) ? e : "inconnu";
  }
  function voyantReveil() {
    var v = el("span", "voyant");
    v.setAttribute("data-voyant", "");
    v.setAttribute("role", "img");
    return v;
  }
  function texteEtatReveil(balise) {
    var t = el(balise, "reveil-etat");
    t.setAttribute("data-etat-texte", "");
    return t;
  }
  /* Pose l état connu sur chaque voyant de la carte et des tuiles, EN PLACE : rien n est
     reconstruit, donc le bouton visé et sa garde anti-double-envoi restent les mêmes. */
  function peindreVoyants() {
    ["reveil-list", "res-list"].forEach(function (boite) {
      var b = $(boite);
      if (!b) { return; }
      b.querySelectorAll("[data-reveil-id]").forEach(function (m) {
        var etat = etatValide(etatsReveil[m.getAttribute("data-reveil-id")]), mot = ETAT_REVEIL_TEXTE[etat];
        m.querySelectorAll("[data-voyant]").forEach(function (v) {
          v.setAttribute("data-etat", etat);
          v.setAttribute("aria-label", mot);
          v.title = mot;
        });
        m.querySelectorAll("[data-etat-texte]").forEach(function (t) {
          t.setAttribute("data-etat", etat);
          if (t.textContent !== mot) { t.textContent = mot; }
        });
      });
    });
  }
  function appliquerEtats(liste) {
    (Array.isArray(liste) ? liste : []).forEach(function (x) {
      if (x && typeof x.id === "string") { etatsReveil[x.id] = etatValide(x.etat); }
    });
    /* La machine réveillée répond : le rythme rapide n a plus d objet. */
    if (rapideId !== null && etatsReveil[rapideId] === "allume") {
      rapideJusqua = -Infinity;
      rapideId = null;
    }
    peindreVoyants();
  }

  /* PAS de « data-admin », donc pas boutonTexte : le compte de consultation peut réveiller,
     le garde du serveur le lui permet expressément. */
  function boutonReveil(r) {
    var nom = r.libelle || r.id, b = el("button", "btn ghost", "Réveiller");
    b.type = "button";
    b.setAttribute("aria-label", "Réveiller " + nom);
    b.addEventListener("click", function () {
      envoiUnique(b, function () {
        return api("POST", "/api/reveil/" + encodeURIComponent(r.id), {}).then(function () {
          toast("Paquet de réveil envoyé à " + nom);
          /* La machine met quelques secondes à démarrer : on regarde plus souvent, pendant
             deux minutes ou jusqu à ce qu elle réponde. */
          rapideJusqua = horloge() + REVEIL_DUREE_RAPIDE;
          rapideId = r.id;
        });
      });
    });
    return b;
  }

  /* Carte de la page principale : une ligne par ressource réveillable, cachée s il n y en
     a aucune. Ne reconstruit que si la LISTE change ; l état, lui, est peint en place. */
  function renderReveil() {
    var carte = $("reveil-card"), box = $("reveil-list");
    if (!carte || !box) { return; }
    var liste = reveillables();
    if (inchange("reveil", JSON.stringify(liste))) { return; }
    box.textContent = "";
    carte.hidden = !liste.length;
    liste.forEach(function (r) {
      var l = el("div", "reveil-l"), info = el("div", "reveil-info");
      l.setAttribute("data-reveil-id", r.id);
      info.append(el("b", null, r.libelle), el("span", "mono", r.cible), texteEtatReveil("span"));
      l.append(voyantReveil(), info, boutonReveil(r));
      box.append(l);
    });
    peindreVoyants();
  }

  /* Appelée à chaque relevé. Une seule requête à la fois, rien si l onglet est caché ou si
     rien n est réveillable ; toutes les 15 s, toutes les 3 s pendant le rythme rapide. */
  function majEtatReveil(maintenant) {
    if (document.hidden || etatReveilEnVol || !reveillables().length) { return; }
    var pas = maintenant < rapideJusqua ? REVEIL_PAS_RAPIDE : REVEIL_PAS;
    var ecart = maintenant - dernierEtatReveil;
    /* Un écart NÉGATIF — horloge du navigateur reculée — relance l interrogation, au lieu de
       la geler pendant toute la durée du recul. */
    if (ecart >= 0 && ecart < pas) { return; }
    etatReveilEnVol = true;
    dernierEtatReveil = maintenant;
    api("GET", "/api/etat-reveil").then(function (liste) {
      appliquerEtats(liste);
    }).catch(function (x) {
      if (x && x.message === "session") { return; }
      /* Sonde impossible : un voyant resté « allumé » affirmerait ce qu on ne sait plus. */
      reveillables().forEach(function (r) { etatsReveil[r.id] = "inconnu"; });
      peindreVoyants();
    }).then(function () { etatReveilEnVol = false; });
  }

  /* ---- Clé de réveil (onglet Serveur) ---- */
  var SAUT_LIGNE = String.fromCharCode(10);
  function urlReveil(adresse, port, id) {
    return "http://" + adresse + ":" + port + "/api/v1/reveil/" + id;
  }
  /* La marche à suivre sur le téléphone. Sans clé — dans l onglet Serveur, où la clé n est
     jamais montrée — une place marquée pour elle. */
  function instructionsRaccourci(adresse, port, id, cle) {
    var url = urlReveil(adresse, port, id), k = cle || "<votre clé>";
    return [
      "Adresse de réveil : " + url,
      "",
      "iPhone ou iPad (app Raccourcis) :",
      "1. Action « Régler le VPN → Connecter », sur le tunnel wg-pi.",
      "2. Action « Obtenir le contenu de l'URL » : " + url + ", méthode POST, en-tête Authorization = Bearer " + k,
      "3. Action « Afficher la notification » avec le résultat.",
      "",
      "Android (app HTTP Shortcuts) :",
      "1. Créez le raccourci en important cette commande cURL :",
      '   curl -X POST -H "Authorization: Bearer ' + k + '" ' + url,
      "2. Affichez la réponse en notification.",
      "3. Activez le « VPN permanent » pour WireGuard (Paramètres › Réseau › VPN), ou touchez la tuile WireGuard avant le raccourci.",
      "4. Sur Android 17 et plus, acceptez l'accès au réseau local (ou activez-le dans HTTP Shortcuts › Dépannage).",
      "",
      "À la maison : le VPN reste nécessaire. Sans lui, réveillez la machine depuis la carte « Réveil à distance » du panneau, ou avec Moonlight en Wi-Fi.",
      "",
      "Attention : un raccourci synchronisé par iCloud ou partagé emporte la clé avec lui. Ne la mettez jamais dans un QR code ni dans un lien d'import."
    ].join(SAUT_LIGNE);
  }
  function copier(texte, message) {
    if (!navigator.clipboard) { toast("Copie impossible ici : sélectionnez le texte à la main.", true); return; }
    navigator.clipboard.writeText(texte).then(function () { toast(message); },
      function () { toast("Copie impossible : sélectionnez le texte à la main.", true); });
  }
  /* Le compte de consultation « voit seulement si une clé existe » : la porte, les
     adresses, la marche à suivre et les boutons sont réservés à l administrateur. */
  function reserve(e) { e.setAttribute("data-admin", ""); return e; }

  function renderCleReveil() {
    var box = $("reveil-cle");
    if (!box) { return; }
    var rv = (state && state.reveil) || {}, liste = reveillables();
    var cle = rv.cle === true, port = rv.port, adresse = rv.adresse || "";
    /* Reconstruit au changement seulement : sinon la marche à suivre dépliée se replierait
       toutes les deux secondes, et « Générer une clé » perdrait sa garde d envoi. */
    if (inchange("cle-reveil", JSON.stringify([cle, port, adresse, liste]))) { return; }
    box.textContent = "";
    var statut = el("p", "reveil-statut");
    if (!cle) {
      statut.append(el("span", null, "Aucune clé : le réveil par raccourci est désactivé."));
    } else {
      statut.append(el("b", null, "Clé créée"));
      if (port && adresse) { statut.append(reserve(el("span", null, " — porte " + adresse + ":" + port))); }
    }
    box.append(statut);
    if (cle && port && adresse) {
      liste.forEach(function (r) {
        var url = urlReveil(adresse, port, r.id), l = reserve(el("div", "reveil-url"));
        /* Marqué lui aussi, et pas seulement par sa ligne : déplacé un jour hors d elle, il
           resterait masqué pour la consultation. */
        var copie = reserve(iconBtn("copy", "Copier l'adresse de " + r.libelle));
        copie.addEventListener("click", function () { copier(url, "Adresse copiée"); });
        l.append(el("b", null, r.libelle), el("code", null, url), copie);
        box.append(l);
      });
      if (liste.length) {
        var pas = reserve(el("details", "reveil-pas"));
        pas.append(el("summary", null, "Marche à suivre sur le téléphone"),
                   el("pre", "reveil-texte", instructionsRaccourci(adresse, port, liste[0].id, "")));
        if (liste.length > 1) {
          pas.append(el("p", "hint", "Pour une autre machine, prenez son adresse ci-dessus : seule la fin change."));
        }
        box.append(pas);
      } else {
        box.append(reserve(el("p", "hint", "Aucune ressource n'a d'adresse MAC : renseignez-en une dans "
          + "Groupes › Ressources pour obtenir son adresse de réveil.")));
      }
    } else if (cle) {
      box.append(reserve(el("p", "hint", "La porte du raccourci n'a pas de port : générez ou choisissez "
        + "de nouveau une clé pour la rouvrir.")));
    }
    var barre = reserve(el("div", "reveil-actions"));
    barre.append(boutonTexte("Générer une clé", cle ? "ghost" : "primary", genererCleReveil),
                 boutonTexte("Choisir ma clé", "ghost", function () { ouvrirChoixCle(); }));
    if (cle) { barre.append(boutonTexte("Supprimer la clé", "ghost danger", function () { ouvrirSupprCle(); })); }
    box.append(barre);
  }

  /* Commun aux deux fenêtres qui remplacent une clé en place. */
  var AVERTISSEMENT_CLE = "Les raccourcis déjà installés cesseront de fonctionner jusqu'à leur mise à jour.";
  function genererCleReveil(bouton) {
    function apresGeneration(d) {
      montrerCleReveil(d || {});
      poll();
    }
    /* Une clé existe : en générer une autre révoque celle que chaque raccourci du téléphone
       utilise. On demande donc confirmation AVANT tout envoi. L état est lu au clic, et non
       au rendu du bouton : c est celui que le serveur s apprête à remplacer. */
    if (state && state.reveil && state.reveil.cle === true) {
      confirmer("Remplacer la clé de réveil ?", AVERTISSEMENT_CLE, "Remplacer la clé",
                "/api/cle-reveil/generer", "Clé de réveil remplacée", {}, apresGeneration);
      return;
    }
    envoiUnique(bouton, function () {
      return api("POST", "/api/cle-reveil/generer", {}).then(apresGeneration);
    });
  }
  /* La SEULE fois où la clé générée est visible : le Pi n en garde que l empreinte, et elle
     n est copiée ni dans l état, ni dans le stockage du navigateur, ni ailleurs dans la page.
     Aucune garde « isConnected » ici, à la différence des autres fenêtres : si autre chose
     a été ouvert entre-temps, le remplacer vaut mieux que perdre la clé pour de bon. */
  function montrerCleReveil(d) {
    var cle = String(d.cle || ""), rv = (state && state.reveil) || {}, liste = reveillables();
    var adresse = d.adresse || rv.adresse || "", port = d.port || rv.port || "";
    openDialog("Clé de réveil", function (b) {
      var zone = el("div");
      zone.setAttribute("data-secret", "");
      zone.append(el("div", "note ok", "Clé créée. Copiez-la maintenant : elle ne sera plus jamais affichée."));
      var l = el("div", "reveil-url"), copie = el("button", "btn ghost", "Copier la clé");
      copie.type = "button";
      copie.addEventListener("click", function () { copier(cle, "Clé copiée"); });
      l.append(el("code", "reveil-secret", cle), copie);
      zone.append(l, el("pre", "reveil-texte",
        instructionsRaccourci(adresse, port, liste.length ? liste[0].id : "<ressource>", cle)));
      if (!liste.length) {
        zone.append(el("p", "hint", "Renseignez d'abord l'adresse MAC d'une ressource (Groupes › Ressources) : "
          + "<ressource> est son nom court."));
      } else if (liste.length > 1) {
        zone.append(el("p", "hint", "Pour une autre machine, seule la fin de l'adresse change : son nom court."));
      }
      var barre = el("div", "dlg-actions"), fermer = el("button", "btn primary", "Fermer");
      fermer.type = "button";
      fermer.addEventListener("click", function () {
        dbody.textContent = "";
        closeDialog();
      });
      barre.append(fermer);
      zone.append(barre);
      b.append(zone);
    });
    dlg.addEventListener("close", oublierCleALaFermeture);
  }
  /* Fermée autrement — la croix, Échap, un clic sur le fond — la fenêtre garderait la clé
     dans la page jusqu à la prochaine ouverture. On la vide donc aussi à la fermeture, si
     c est encore elle qui est affichée. */
  function oublierCleALaFermeture() {
    dlg.removeEventListener("close", oublierCleALaFermeture);
    if (dbody.querySelectorAll("[data-secret]").length) { dbody.textContent = ""; }
  }

  /* La clé choisie est jugée par le serveur, qui rend son refus en français : le panneau
     le montre tel quel. Le champ ne filtre aucun caractère, il borne seulement la longueur. */
  function ouvrirChoixCle() {
    var remplace = !!(state && state.reveil && state.reveil.cle === true), saisie = null;
    openDialog("Choisir ma clé", function (b) {
      var f = el("form", "form"), lab = el("label", "field", "Clé de réveil"), inp = el("input");
      /* Comme la clé générée : vidée à la fermeture (Annuler, Échap, la croix, le fond),
         même après un refus du serveur, pour ne pas rester dans la page. */
      f.setAttribute("data-secret", "");
      saisie = inp;
      lab.htmlFor = "cle-choisie";
      inp.id = "cle-choisie"; inp.type = "password"; inp.required = true;
      inp.minLength = 12; inp.maxLength = 128;
      inp.autocomplete = "new-password"; inp.spellcheck = false; inp.setAttribute("autocapitalize", "off");
      var err = errorBox(), act = actionsBar("Annuler", "Enregistrer la clé", "primary");
      f.append(lab, inp,
               el("div", "hint", (remplace ? "Elle remplacera la clé actuelle. " + AVERTISSEMENT_CLE + " " : "")
                 + "12 à 128 caractères, sans espace ni accent. Prenez-la différente de vos "
                 + "mots de passe du panneau : elle sera recopiée en clair dans le téléphone. "
                 + "Une clé générée reste le choix le plus sûr."),
               err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        api("POST", "/api/cle-reveil/choisir", {cle: inp.value}).then(function () {
          inp.value = "";
          if (f.isConnected) { closeDialog(); }
          toast("Clé de réveil enregistrée");
          poll();
        }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
      setTimeout(function () { inp.focus(); }, 30);
    });
    function oublierSaisie() {
      dlg.removeEventListener("close", oublierSaisie);
      if (saisie) { saisie.value = ""; }
      oublierCleALaFermeture();
    }
    dlg.addEventListener("close", oublierSaisie);
  }
  function ouvrirSupprCle() {
    confirmer("Supprimer la clé de réveil ?",
              "Les raccourcis du téléphone cesseront de fonctionner et la porte du raccourci se "
              + "refermera. Le bouton « Réveiller » du panneau, lui, continue de marcher.",
              "Supprimer la clé", "/api/cle-reveil/supprimer", "Clé de réveil supprimée");
  }

  /* ---- Fenêtres de création ---- */
  function champ(id, libelle, aide, valeur, gabarit) {
    var enveloppe = el("div"), lab = el("label", "field", libelle), inp = el("input");
    lab.htmlFor = id;
    inp.id = id; inp.type = "text"; inp.value = valeur || ""; inp.autocomplete = "off";
    inp.spellcheck = false; inp.setAttribute("autocapitalize", "off");
    if (gabarit) { inp.pattern = gabarit; }
    enveloppe.append(lab, inp);
    /* L'aide est créée même vide : c'est elle qui portera l'explication quand le champ
       devient inopérant. Une explication en bas du formulaire laisse le champ mort sans
       raison visible à côté de lui. */
    var h = el("div", "hint", aide || "");
    enveloppe.append(h);
    return {bloc: enveloppe, input: inp, aide: h};
  }
  function liste(id, libelle, options, valeur, aide) {
    var enveloppe = el("div"), lab = el("label", "field", libelle), sel = el("select");
    lab.htmlFor = id; sel.id = id;
    options.forEach(function (o) {
      var op = el("option", null, o.texte);
      op.value = o.valeur;
      if (o.valeur === valeur) { op.selected = true; }
      sel.append(op);
    });
    enveloppe.append(lab, sel);
    var h = el("div", "hint", aide || "");
    enveloppe.append(h);
    return {bloc: enveloppe, select: sel, aide: h};
  }

  function ouvrirNouveauGroupe() {
    openDialog("Nouveau groupe", function (b) {
      var f = el("form", "form");
      var nom = champ("grp-id", "Nom court", "1 à 15 caractères : lettres, chiffres, - et _.", "",
                      "[A-Za-z0-9_][A-Za-z0-9_-]{0,14}");
      nom.input.required = true; nom.input.maxLength = 15; nom.input.placeholder = "ex. famille, invites";
      var lib = champ("grp-lib", "Libellé affiché", "Facultatif. Ce que vous lirez dans le panneau.", "");
      lib.input.maxLength = 60; lib.input.placeholder = "ex. Ma famille";
      var err = errorBox(), act = actionsBar("Annuler", "Créer le groupe", "primary");
      f.append(nom.bloc, lib.bloc, err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        api("POST", "/api/groupes", {id: nom.input.value.trim(), libelle: lib.input.value.trim()})
          .then(function (d) {
            if (f.isConnected) { closeDialog(); }
            apresEcriture(d, "Groupe créé");
          }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
      setTimeout(function () { nom.input.focus(); }, 30);
    });
  }

  /* « r » absent : création. « r » présent : modification de cette ressource-là. Un seul
     formulaire pour les deux, sinon les deux copies divergent au premier champ ajouté. */
  function ouvrirNouvelleRessource(r) {
    /* Une ressource se reconnaît à son identifiant, et non au simple fait d'être un objet :
       un appelant distrait — un auditeur de clic câblé directement, par exemple — passerait
       autre chose, et la fenêtre basculerait en modification d'une ressource inexistante. */
    if (!r || !r.id) { r = null; }
    openDialog(r ? "Modifier la ressource" : "Nouvelle ressource", function (b) {
      var f = el("form", "form");
      var nom = champ("res-id", "Nom court", "1 à 15 caractères : lettres, chiffres, - et _.", r ? r.id : "",
                      "[A-Za-z0-9_][A-Za-z0-9_-]{0,14}");
      nom.input.required = true; nom.input.maxLength = 15; nom.input.placeholder = "ex. nas, imprimante";
      /* Le nom est la clé citée par les règles : le renommer en ferait une autre ressource
         et laisserait les règles pointer dans le vide. On le montre, on l interdit. */
      if (r) { nom.input.disabled = true; nom.input.required = false; nom.aide.textContent = "Le nom ne peut pas changer : les règles le citent."; }
      var cible = champ("res-ip", "Adresse ou réseau", "Exemples : 192.168.1.20 ou 192.168.1.64/28.", r ? r.cible : "");
      cible.input.required = true; cible.input.placeholder = "192.168.1.20";
      var lib = champ("res-lib", "Libellé affiché", "Facultatif.", r ? r.libelle : "");
      lib.input.maxLength = 60; lib.input.placeholder = "ex. Le NAS";
      var mac = champ("res-mac", "Réveil à distance",
                      "Facultatif. L'adresse MAC de la machine, pour la réveiller depuis le VPN.",
                      r ? (r.mac || "") : "");
      mac.input.maxLength = 17; mac.input.placeholder = "aa:bb:cc:dd:ee:ff";
      var err = errorBox(), act = actionsBar("Annuler", r ? "Enregistrer" : "Créer la ressource", "primary");
      /* Combien de règles suivront l adresse sans que leur ligne change d un caractère. */
      var cites = 0;
      if (r) {
        groupesTous().forEach(function (g) {
          (g.flux || []).forEach(function (fl) { if (fl.dest === "res:" + r.id) { cites += 1; } });
        });
      }
      if (cites) {
        f.append(el("p", "sub", cites > 1
          ? cites + " règles visent cette ressource : elles pointeront toutes vers la nouvelle adresse."
          : "Une règle vise cette ressource : elle pointera vers la nouvelle adresse."));
      }
      f.append(nom.bloc, cible.bloc, lib.bloc, mac.bloc, err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        api("POST", r ? "/api/ressources/" + encodeURIComponent(r.id) + "/edit" : "/api/ressources",
            {id: nom.input.value.trim(), cible: cible.input.value.trim(),
             libelle: lib.input.value.trim(), mac: mac.input.value.trim()})
          .then(function (d) {
            if (f.isConnected) { closeDialog(); }
            apresEcriture(d, r ? "Ressource modifiée" : "Ressource créée");
          }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
      setTimeout(function () { (r ? cible.input : nom.input).focus(); }, 30);
    });
  }

  function destinationsPossibles() {
    /* « Tout le trafic » en tête, et dans les mots employés à la création d'un appareil :
       deux vocabulaires pour la même idée obligeraient à traduire mentalement. */
    var out = [{valeur: "tout", texte: "Tout le trafic"},
               {valeur: "internet", texte: "Internet"},
               {valeur: "maison", texte: "Le réseau de la maison"},
               {valeur: "pi", texte: "Le Pi lui-même"}];
    (acces().ressources || []).forEach(function (r) {
      out.push({valeur: "res:" + r.id, texte: "Ressource : " + r.libelle});
    });
    groupesTous().forEach(function (g) {
      out.push({valeur: "grp:" + g.id, texte: "Groupe : " + g.libelle});
    });
    return out;
  }

  /* « x » absent : création. « x » présent — {groupe, flux} tel que le rendu des règles le
     manipule — : modification de cette règle-là. Ajouter un port obligeait sinon à supprimer
     la règle et à ressaisir toute la liste de ports de mémoire. */
  /* Les protocoles proposés, pour le formulaire principal comme pour les lignes ajoutées.
     « TCP et UDP » pose une seule règle dont le moteur fait deux lignes de pare-feu :
     c est ce qu il faut quand les DEUX protocoles portent les MÊMES ports. Quand ils
     diffèrent — Moonlight, Plex — il faut deux règles, d où le « + ». */
  function optionsProto() {
    return [
      {valeur: "any", texte: "Tous (et tous les ports)"},
      {valeur: "tcp", texte: "TCP"}, {valeur: "udp", texte: "UDP"},
      {valeur: "tcpudp", texte: "TCP et UDP (mêmes ports)"}, {valeur: "icmp", texte: "ICMP (ping)"}
    ];
  }

  /* Un protocole porte-t-il des ports ? ICMP n en a pas, « tous » ne contraint rien. */
  function protoAvecPorts(p) {
    return p === "tcp" || p === "udp" || p === "tcpudp";
  }

  function ouvrirNouvelleRegle(x) {
    /* Même précaution que pour les ressources : une règle à modifier se reconnaît à son
       flux ET à l'identifiant de ce flux, que la route /api/regles/<id>/edit exige. */
    var r = (x && x.flux && x.flux.id) ? x.flux : null;
    openDialog(r ? "Modifier la règle d'accès" : "Nouvelle règle d'accès", function (b) {
      var f = el("form", "form");
      var sources = groupesTous().map(function (g) { return {valeur: g.id, texte: g.libelle}; });
      if (!sources.length) {
        b.append(el("p", null, "Créez d'abord un groupe : une règle part toujours d'un groupe d'appareils."));
        return;
      }
      var src = liste("reg-src", "Qui ?", sources, r ? x.groupe.id : sources[0].valeur);
      /* Changer « qui » ne modifie pas une règle : cela en fait une autre. On verrouille,
         pour que la fenêtre ne promette pas un changement que le serveur ignorerait. */
      if (r) { src.select.disabled = true; }
      var dst = liste("reg-dst", "Peut joindre quoi ?", destinationsPossibles(), r ? r.dest : "internet");
      var proto = liste("reg-proto", "Protocole", optionsProto(), r ? r.proto : "any");
      var ports = champ("reg-ports", "Ports", "Avec TCP ou UDP. Exemples : 445 ou 445,5000-5001. Vide = tous.", r ? r.ports : "");
      ports.input.placeholder = "445,5000-5001";
      ports.input.maxLength = 120;   /* le corps des requêtes est borné à 4096 octets */
      var sens = liste("reg-sens", "Sens", [
        {valeur: "aller", texte: "Aller simple : la source appelle"},
        {valeur: "deux", texte: "Les deux sens"}
      ], r ? r.sens : "aller", "");
      var lib = champ("reg-lib", "Libellé affiché", "Facultatif.", r ? r.titre : "");
      lib.input.maxLength = 60;
      var grille = el("div", "grid-form");
      grille.append(src.bloc, dst.bloc, proto.bloc, ports.bloc, sens.bloc);
      /* Deux champs dépendent des autres. Plutôt que de les laisser inertes sans
         explication — ce qui se lit comme une panne — chacun dit JUSTE EN DESSOUS de
         lui-même pourquoi il ne répond pas, et à quelle condition il répondra. */
      function majSens() {
        var versGroupe = dst.select.value.indexOf("grp:") === 0;
        sens.select.disabled = !versGroupe;
        if (!versGroupe) { sens.select.value = "aller"; }
        sens.aide.textContent = versGroupe
          ? "Les deux sens : chacun des deux groupes peut appeler l'autre."
          : "Réservé aux destinations « Groupe ». Ailleurs, le trafic de retour ne repasse pas "
            + "par le VPN : il dépend de votre box, et wg-pi ne peut rien en promettre.";
        var avecPorts = protoAvecPorts(proto.select.value);
        ports.input.disabled = !avecPorts;
        if (!avecPorts) { ports.input.value = ""; }
        ports.aide.textContent = avecPorts
          ? "Exemples : 445 ou 445,5000-5001. Laissez vide pour tous les ports."
          : "Choisissez d'abord TCP, UDP ou les deux : les autres protocoles n'ont pas de ports.";
      }
      dst.select.addEventListener("change", majSens);
      proto.select.addEventListener("change", majSens);
      majSens();

      /* Plusieurs règles dans UNE fenêtre.

         Deux protocoles sur les MÊMES ports tiennent dans une seule règle : c est
         « TCP et UDP », dont le moteur fait deux lignes de pare-feu. Mais Moonlight ouvre
         47984,47989,48010 en TCP et 47998-48000,48010 en UDP — des ports différents, donc
         deux règles. Les créer l une après l autre obligeait à valider, rouvrir la fenêtre,
         et retaper le groupe et la destination.

         Les lignes ajoutées sont VISIBLES, et c est tout l intérêt : un modèle à deux
         règles en remplit une au lieu d en créer une seconde dans le dos de l utilisateur.
         Elles partagent le groupe, la destination et le sens de la première : une règle
         vers une AUTRE destination est une autre règle, pas une variante de celle-ci. */
      var supplements = [];
      var lignesSup = el("div");
      var blocSup = el("div");
      var compteurSup = 0;
      var plus = null, aideSup = null;
      /* La route de lot en accepte quatre au plus ; la fenêtre s arrête donc là plutôt que
         de laisser envoyer un lot que le serveur refusera. */
      function majPlus() {
        if (!plus) { return; }
        var max = supplements.length >= 3;
        plus.disabled = max;
        aideSup.textContent = max
          ? "Quatre règles au plus en une fois."
          : (supplements.length
             ? "Ces règles partageront le groupe, la destination et le sens de la première."
             : "Pour ouvrir le même service sur un autre protocole, avec d'autres ports.");
      }
      function ajouterLigne(regle) {
        compteurSup += 1;
        var p = liste("reg-proto-sup-" + compteurSup, "Protocole",
                      optionsProto(), regle ? regle.proto : "udp");
        var q = champ("reg-ports-sup-" + compteurSup, "Ports", "", "");
        q.input.maxLength = 120;
        q.input.placeholder = "47998-48000";
        function majLigne() {
          var avec = protoAvecPorts(p.select.value);
          q.input.disabled = !avec;
          if (!avec) { q.input.value = ""; }
          q.aide.textContent = avec
            ? "Exemples : 445 ou 445,5000-5001. Laissez vide pour tous les ports."
            : "Choisissez d'abord TCP, UDP ou les deux : les autres protocoles n'ont pas de ports.";
        }
        p.select.addEventListener("change", majLigne);
        /* Même ordre obligatoire que pour les modèles : le protocole, puis la remise à jour
           qui vide les ports si le protocole n en porte pas, PUIS les ports. */
        majLigne();
        if (regle) { q.input.value = regle.ports; }
        var grid = el("div", "grid-form");
        grid.append(p.bloc, q.bloc);
        var ligne = el("div", "note");
        var entree = {proto: p.select, ports: q.input};
        ligne.append(grid, boutonTexte("Retirer cette règle", "ghost danger", function () {
          ligne.remove();
          supplements = supplements.filter(function (s) { return s !== entree; });
          majPlus();
        }));
        lignesSup.append(ligne);
        supplements.push(entree);
        majPlus();
      }
      function viderLignes() {
        lignesSup.textContent = "";
        supplements = [];
        majPlus();
      }
      if (!r) {
        plus = boutonTexte("+ Ajouter une règle", "ghost", function () { ajouterLigne(); });
        plus.id = "reg-plus";
        aideSup = el("div", "hint", "");
        blocSup.append(lignesSup, plus, aideSup);
        majPlus();
      }

      var err = errorBox(), act = actionsBar("Annuler", r ? "Enregistrer" : "Créer la règle", "primary");
      /* Uniquement à la création : appliquer un modèle à une règle existante écraserait
         les ports que l utilisateur vient précisément d ouvrir la fenêtre pour corriger. */
      if (!r) {
        var barre = el("div", "chips");
        var noteM = el("div", "hint", "Facultatif : remplit le protocole et les ports pour vous.");
        /* UN SEUL objet, hors de la boucle : il porte la mémoire du libellé posé au clic
           précédent. Reconstruit à chaque fois, il aurait tout oublié entre deux modèles. */
        var champsModele = {proto: proto.select, ports: ports.input,
                            lib: lib.input, maj: majSens, libAuto: ""};
        MODELES_REGLE.forEach(function (m) {
          barre.append(boutonTexte(m.titre, "ghost", function () {
            var k = remplirModele(m, champsModele);
            /* Les règles au-delà de la première deviennent des LIGNES VISIBLES. Elles
               étaient créées implicitement : l utilisateur validait une règle et en
               obtenait deux, sans jamais voir la seconde ni pouvoir la corriger. */
            viderLignes();
            m.regles.slice(1).forEach(ajouterLigne);
            noteM.textContent = m.aide + (k > 1
              ? " — ses ports diffèrent selon le protocole : la seconde règle est ajoutée"
                + " ci-dessous, modifiable comme la première."
              : "");
          }));
        });
        f.append(el("div", "field", "Modèles"), barre, noteM);
      }
      f.append(grille, blocSup, lib.bloc, err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        var champs = {source: src.select.value, destination: dst.select.value,
                      proto: proto.select.value, ports: ports.input.value.trim(),
                      sens: sens.select.value, libelle: lib.input.value.trim()};
        /* Un seul chemin vers la route de lot : les lignes que l utilisateur VOIT.
           Le modèle les a peut-être remplies, mais il peut aussi les avoir corrigées ou
           retirées — et dans tous les cas ce qui part est ce qui est à l écran. */
        var lot = supplements.length
          ? [champs].concat(supplements.map(function (s) {
              return {source: champs.source, destination: champs.destination,
                      proto: s.proto.value, ports: s.ports.value.trim(),
                      sens: champs.sens, libelle: champs.libelle};
            }))
          : null;
        api("POST",
            lot ? "/api/regles/lot"
                : (r ? "/api/regles/" + encodeURIComponent(r.id) + "/edit" : "/api/regles"),
            lot ? {regles: lot} : champs)
          .then(function (d) {
            if (f.isConnected) { closeDialog(); }
            apresEcriture(d, r ? "Règle modifiée" : (lot ? "Règles créées" : "Règle créée"));
          }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
    });
  }

  function ouvrirAjoutMembre(g) {
    /* Object.create(null) et non « {} » : un appareil nomme « constructor » ou
       « toString » heritait d une valeur vraie du prototype, et n etait donc jamais
       propose a l ajout. */
    var dedans = Object.create(null);
    (g.appareils || []).forEach(function (d) { dedans[d] = true; });
    var libres = ((state && state.peers) || []).filter(function (p) { return !dedans[p.name]; });
    openDialog("Ajouter un appareil à « " + g.libelle + " »", function (b) {
      if (!libres.length) {
        b.append(el("p", null, "Tous vos appareils sont déjà dans ce groupe."));
        return;
      }
      var f = el("form", "form");
      var sel = liste("grp-dev", "Appareil", libres.map(function (p) {
        return {valeur: p.name, texte: p.name};
      }), libres[0].name);
      var err = errorBox(), act = actionsBar("Annuler", "Ajouter", "primary");
      f.append(sel.bloc, err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        api("POST", "/api/groupes/" + encodeURIComponent(g.id) + "/join", {appareil: sel.select.value})
          .then(function (d) {
            if (f.isConnected) { closeDialog(); }
            apresEcriture(d, "Appareil ajouté");
          }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
    });
  }

  function quitterGroupe(appareil, g, bouton) {
    envoiUnique(bouton, function () {
      return api("POST", "/api/groupes/" + encodeURIComponent(g.id) + "/leave", {appareil: appareil})
        .then(function (d) { apresEcriture(d, "« " + appareil + " » retiré de « " + g.libelle + " »"); });
    });
  }

  /* « corps » n'est pas facultatif par confort : /api/filtrage EXIGE une action, et
     l'oublier faisait répondre 400 « Action inconnue. » au bouton « Couper le filtrage »
     — le seul moyen, depuis le navigateur, de défaire un cloisonnement qui vous enferme. */
  /* « suite », facultative, remplace la fermeture et apresEcriture quand la réponse doit
     être MONTRÉE : la clé de réveil générée n est visible qu une fois, dans sa fenêtre. */
  function confirmer(titre, texte, bouton, url, message, corps, suite) {
    openDialog(titre, function (b) {
      var f = el("form", "form"), err = errorBox(), act = actionsBar("Annuler", bouton, "danger");
      f.append(el("p", null, texte), err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        api("POST", url, corps || {}).then(function (d) {
          if (suite) { suite(d); return; }
          if (f.isConnected) { closeDialog(); }
          apresEcriture(d, message);
        }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
    });
  }
  function ouvrirSupprGroupe(g) {
    confirmer("Supprimer le groupe « " + g.libelle + " » ?",
              "Les appareils ne sont pas supprimés : ils sortent simplement du groupe. " +
              "Un groupe encore cité par une règle ne peut pas être supprimé.",
              "Supprimer le groupe", "/api/groupes/" + encodeURIComponent(g.id) + "/delete",
              "Groupe supprimé");
  }
  function ouvrirSupprRessource(r) {
    confirmer("Supprimer la ressource « " + r.libelle + " » ?",
              "La machine n'est pas touchée : seul son nom dans wg-pi disparaît. " +
              "Une ressource encore citée par une règle ne peut pas être supprimée.",
              "Supprimer la ressource", "/api/ressources/" + encodeURIComponent(r.id) + "/delete",
              "Ressource supprimée");
  }
  function ouvrirSupprRegle(x) {
    confirmer("Supprimer cette règle ?",
              "« " + x.groupe.libelle + " » ne pourra plus joindre « " + x.flux.label + " ».",
              "Supprimer la règle", "/api/regles/" + encodeURIComponent(x.flux.id) + "/delete",
              "Règle supprimée");
  }

  /* ---- Activer ou couper le filtrage ---- */
  function ouvrirBascule() {
    var actif = acces().mode === "filtre";
    if (actif) {
      confirmer("Couper le filtrage ?",
                "Tous vos appareils pourront de nouveau se joindre entre eux et joindre la maison. " +
                "Vos groupes et vos règles sont conservés : vous pourrez les réactiver.",
                "Couper le filtrage", "/api/filtrage", "Filtrage coupé", {action: "off"});
      return;
    }
    openDialog("Activer le filtrage ?", function (b) {
      var f = el("form", "form"), err = errorBox();
      var act = actionsBar("Annuler", "Activer le filtrage", "primary");
      f.append(el("p", null, "À partir de maintenant, seules vos règles passeront : tout le reste sera refusé " +
                             "entre appareils."),
               el("p", null, "wg-pi arme un retour arrière automatique de deux minutes. Si vous perdez la main, " +
                             "ne touchez à rien : l'état précédent revient tout seul. Si tout va bien, confirmez " +
                             "avec le bouton qui apparaîtra."),
               err, act.bar);
      f.addEventListener("submit", function (e) {
        e.preventDefault();
        if (act.ok.disabled) { return; }
        act.ok.disabled = true; err.hidden = true;
        api("POST", "/api/filtrage", {action: "on"}).then(function (d) {
          if (f.isConnected) { closeDialog(); }
          apresEcriture(d, "Filtrage activé : confirmez dans les deux minutes.");
        }).catch(function (x) { showError(f, err, act.ok, x); });
      });
      b.append(f);
    });
  }

  /* Bandeau de confirmation : il doit survivre à un rechargement de page, donc son
     affichage est déduit de l'état renvoyé par le serveur, jamais d'une variable locale. */
  function renderConfirmation() {
    var box = $("acc-confirm");
    if (!box) { return; }
    var a = acces();
    /* Même garde que renderGroupes et renderRegles, et pour une raison de plus : ce
       bandeau porte « Tout va bien, confirmer », dont envoiUnique désactive le bouton le
       temps de la requête. Reconstruit toutes les deux secondes, ce bouton repartait
       actif — la garde anti-double-envoi était donc annulée par le relevé suivant — et
       le focus du clavier retombait sur le corps de la page en pleine lecture. */
    if (inchange("confirm", a.mode + "|" + a.confirme)) { return; }
    box.textContent = "";
    if (a.mode !== "filtre" || a.confirme !== false) { box.hidden = true; return; }
    var l = el("div", "alert-ligne");
    l.append(el("b", null, "Filtrage en attente de confirmation."),
             el("span", null, "Sans confirmation, wg-pi rétablira tout seul l'état précédent."),
             boutonTexte("Tout va bien, confirmer", "primary", function (bouton) {
               envoiUnique(bouton, function () {
                 return api("POST", "/api/filtrage", {action: "confirm"})
                   .then(function (d) { apresEcriture(d, "Filtrage confirmé"); });
               });
             }));
    box.append(l);
    box.hidden = false;
  }

  function majBascule() {
    var b = $("acc-switch");
    if (!b) { return; }
    var actif = acces().mode === "filtre";
    b.textContent = actif ? "Couper le filtrage" : "Activer le filtrage";
    b.className = "btn " + (actif ? "ghost danger" : "ghost");
  }

  /* ---- Onglets ---- */
  var ONGLETS = ["app", "grp", "acc", "map", "srv"], ongletCourant = "app";
  /* Les mêmes mots que les boutons, pour le titre de l'onglet du NAVIGATEUR : il annonçait
     « Appareils · wg-pi » quelle que soit la section, donc deux fenêtres ouvertes sur deux
     sections étaient indiscernables dans la barre d'onglets, dans l'historique et dans un
     favori. Une table plutôt que le libellé du bouton : celui-ci porte aussi le compteur,
     ce qui donnerait « Appareils3 · wg-pi ». */
  var TITRES_ONGLET = {app: "Appareils", grp: "Groupes", acc: "Accès",
                       map: "Carte", srv: "Serveur"};
  function montrerOnglet(cle) {
    if (ONGLETS.indexOf(cle) < 0) { cle = "app"; }
    ongletCourant = cle;
    document.title = (TITRES_ONGLET[cle] || "Appareils") + " · wg-pi";
    ONGLETS.forEach(function (c) {
      var b = $("t-" + c), p = $("p-" + c), actif = (c === cle);
      b.setAttribute("aria-selected", String(actif));
      b.tabIndex = actif ? 0 : -1;
      p.hidden = !actif;
    });
    try { localStorage.setItem("wgpi-onglet", cle); } catch (e) { /* navigation privee */ }
    /* La carte se mesure a l affichage : la dessiner pendant que son volet est
       cache donnerait une largeur nulle et une carte vide. */
    if (cle === "map" && state) { renderMap(); }
  }
  ONGLETS.forEach(function (c) {
    $("t-" + c).addEventListener("click", function () { montrerOnglet(c); });
  });
  $("tabs").addEventListener("keydown", function (ev) {
    var d = ev.key === "ArrowRight" ? 1 : (ev.key === "ArrowLeft" ? -1 : 0);
    if (!d) { return; }
    ev.preventDefault();
    var i = (ONGLETS.indexOf(ongletCourant) + d + ONGLETS.length) % ONGLETS.length;
    montrerOnglet(ONGLETS[i]);
    $("t-" + ONGLETS[i]).focus();
  });
  try { montrerOnglet(localStorage.getItem("wgpi-onglet") || "app"); }
  catch (e) { montrerOnglet("app"); }

  /* ---- Barre d'outils ---- */
  $("new").addEventListener("click", openNew);
  $("grp-new").addEventListener("click", ouvrirNouveauGroupe);
  /* Enveloppées, et non passées directement : addEventListener appelle son auditeur avec
     l'objet Event en PREMIER argument. Depuis que ces deux fonctions acceptent un
     paramètre — la ressource ou la règle à modifier — un câblage direct leur livrait
     l'Event à sa place, un objet bien vrai : le bouton « Nouvelle ressource » ouvrait
     « Modifier la ressource », nom verrouillé et vide, vers /api/ressources/undefined/edit. */
  $("res-new").addEventListener("click", function () { ouvrirNouvelleRessource(); });
  $("rule-new").addEventListener("click", function () { ouvrirNouvelleRegle(); });
  $("acc-switch").addEventListener("click", ouvrirBascule);
  $("search").addEventListener("input", function (e) { query = e.target.value; if (state) { renderList(); } });
  $("sort").addEventListener("change", function (e) { sortKey = e.target.value; if (state) { renderList(); } });
  $("copy-key").addEventListener("click", function () {
    if (!state || !navigator.clipboard) { return; }
    navigator.clipboard.writeText(state.server.pubkey).then(function () { toast("Clé publique copiée"); });
  });
  /* ---- Mises à jour ---- */
  function ligneInfo(libelle, valeur, alerte) {
    var l = el("div", "regle");
    l.append(el("span", "chip plain", libelle));
    l.append(el("b", alerte ? "alerte-texte" : null, valeur));
    return l;
  }

  function ouvrirReglages() {
    openDialog("Mises à jour", function (b) {
      var corps = el("div");
      corps.append(el("p", "hint", "Relevé en cours…"));
      b.append(corps);
      api("GET", "/api/systeme").then(function (d) {
        /* Une reponse tronquee ou inattendue ne doit pas afficher « undefined » : ce mot ne
           veut rien dire pour qui lit, et il masque la vraie panne. */
        if (!d || !d.wgpi) {
          corps.textContent = "";
          corps.append(el("p", "hint", "Relevé illisible. En ligne de commande : sudo wg-pi check"));
          return;
        }
        corps.textContent = "";
        /* L avertissement EN PREMIER quand il y en a un : il conditionne la lecture de
           tout le reste, et surtout le bouton de mise à jour plus bas. */
        if (d.par_vpn) {
          var av = el("div", "alert");
          av.textContent = "Vous êtes connecté à travers le VPN. Mettre wg-pi à jour recharge "
            + "le pare-feu : vous risquez de vous couper vous-même en pleine opération. "
            + "Faites-le plutôt depuis votre réseau à la maison, ou avec un clavier sur le Pi.";
          corps.append(av);
        }
        if (d.reboot) {
          var rb = el("div", "alert");
          rb.textContent = "Un redémarrage est demandé par des mises à jour déjà installées.";
          corps.append(rb);
        }
        var neuf = d.maj_etat === "neuf";
        corps.append(ligneInfo("wg-pi", d.wgpi + (neuf ? "  →  " + d.maj_version + " disponible" : ""), neuf));
        if (d.maj_etat === "inconnu") {
          corps.append(el("div", "hint", "La version publiée n'a pas pu être vérifiée : le Pi n'a "
            + "peut-être pas accès à Internet."));
        }
        corps.append(ligneInfo("WireGuard", d.wireguard || "inconnue"));
        corps.append(ligneInfo("Paquets du système en attente", String(d.paquets),
                               d.paquets > 0));
        var auto = d.auto === "actif";
        corps.append(ligneInfo("Mises à jour de sécurité automatiques",
          auto ? "actives" : (d.auto === "incoherent" ? "demandées, mais inopérantes" : "arrêtées"),
          !auto));
        if (d.auto === "incoherent") {
          corps.append(el("div", "hint", "Le réglage est posé mais le minuteur du système ne "
            + "tourne pas : rien ne s'installe. Réactivez-les pour remettre les deux d'accord."));
        }
        if (!d.admin) { return; }
        var barre = el("div", "chips");
        /* Ces deux boutons écrivent, comme tous les autres du panneau : ils passent donc
           par envoiUnique. Sans lui, un double clic partait deux fois — et côté serveur
           « systemd-run » refuse une seconde unité du même nom, donc la réponse était un
           409 : l'utilisateur voyait un échec rouge sur une mise à jour qui, elle, était
           bel et bien lancée. Le pire des messages possibles. */
        barre.append(boutonTexte(auto ? "Arrêter les mises à jour auto" : "Activer les mises à jour auto",
          auto ? "ghost danger" : "ghost", function (bouton) {
            envoiUnique(bouton, function () {
              return api("POST", "/api/auto-updates", {action: auto ? "off" : "on"})
                .then(function () {
                  /* Seulement si c est ENCORE notre fenêtre. Partout ailleurs dans le
                     panneau ce geste est gardé ainsi, dix fois : openDialog commence par
                     vider le corps du dialogue, donc rouvrir « Mises à jour » depuis un
                     .then effaçait la fenêtre que l utilisateur venait d ouvrir — et le
                     formulaire qu il y remplissait. */
                  if (!bouton.isConnected) { return; }
                  closeDialog();
                  ouvrirReglages();
                });
            });
          }));
        if (neuf) {
          barre.append(boutonTexte("Mettre wg-pi à jour", "primary", function (bouton) {
            envoiUnique(bouton, function () {
              return api("POST", "/api/update", {}).then(function () {
                /* Même garde : la mise à jour prend du temps, et l utilisateur a pu ouvrir
                   autre chose entre-temps. Le message passager, lui, part toujours. */
                if (bouton.isConnected) { closeDialog(); }
                toast("Mise à jour lancée. Le panneau va redémarrer dans un instant.");
              });
            });
          }));
        }
        corps.append(barre);
      }).catch(function (x) {
        corps.textContent = "";
        corps.append(el("p", "hint", "Relevé indisponible : " + (x && x.message ? x.message : x)));
      });
    });
  }
  if ($("reglages")) { $("reglages").addEventListener("click", function () { ouvrirReglages(); }); }

  $("logout").addEventListener("click", function () {
    api("POST", "/api/logout", {}).catch(function () {}).then(function () { window.location.href = "/login"; });
  });
  document.addEventListener("visibilitychange", poll);
  poll();
  setInterval(poll, 2000);
})();
"""


def head(title, csrf=""):
    meta = f'<meta name="csrf" content="{esc(csrf)}">' if csrf else ""
    return (f'<!doctype html><html lang="fr"><head><meta charset="utf-8">'
            f'<meta name="viewport" content="width=device-width,initial-scale=1">'
            f'<meta name="robots" content="noindex">{meta}<title>{esc(title)} · wg-pi</title>'
            f'<link rel="icon" href="{FAVICON}"><style>{CSS}</style>'
            f'<script src="/static/theme.js"></script></head>')


def login_page(error=""):
    err = f'<div class="note bad">{esc(error)}</div>' if error else ""
    return head("Connexion") + f"""<body><main class="login">
<div class="card login-card">
<div class="login-logo">{LOGO}<div><b>wg-pi</b><span>VPN WireGuard®</span></div></div>{err}
<form method="post" action="/login"><label class="field" for="password">Mot de passe</label>
<input type="password" id="password" name="password" required autofocus autocomplete="current-password">
<button type="submit" class="btn primary block">Se connecter</button></form>
<p class="hint">Mot de passe oublié ? Sur le Pi : <code>sudo wg-pi web password</code></p></div>
<p class="foot">Accessible uniquement depuis le réseau de la maison et le VPN</p>
<p class="tm">{TRADEMARK}</p>
</main><script src="/static/app.js"></script></body></html>"""


def app_page(sess):
    # data-role est PUREMENT COSMETIQUE : il sert à masquer des boutons qui ne feraient
    # rien. La vraie application est la garde unique de do_POST et le refus des deux GET
    # qui exposent une clé privée. Masquer un bouton n'a jamais protégé une route.
    role = sess.get("role", "lecture")
    return head("Appareils", sess["csrf"]) + f"""<body data-role="{esc(role)}">
<header class="top"><div class="wrap bar">
<a class="brand" href="/">{LOGO}<b>wg-pi</b><small>VPN WireGuard®</small></a>
<div class="tools">
<button type="button" class="icon-btn" id="theme" aria-label="Changer de thème"></button>
<button type="button" class="icon-btn" id="reglages" data-icon="rouage" title="Mises à jour" aria-label="Mises à jour"></button>
<button type="button" class="btn ghost" id="logout" data-icon="logout"><span class="hide-sm">Déconnexion</span></button>
</div></div></header>
<main class="wrap">
<div class="alert" id="alert" role="alert" hidden></div>
<div class="alert" id="reboot-note" role="status" hidden></div>
<p class="ro-note">Compte de consultation : vous pouvez tout voir et réveiller une machine, mais rien modifier. Les configurations et les QR codes ne sont pas téléchargeables, car ils contiennent la clé privée de l'appareil.</p>
<section class="card server" aria-label="Serveur">
<div class="srv-main">
<span class="pill ok" id="srv-state">Chargement…</span>
<div class="kv"><span>Adresse publique</span><b class="mono" id="srv-endpoint">…</b></div>
<div class="kv"><span>Réseau du VPN</span><b class="mono" id="srv-net">…</b></div>
<div class="kv"><span>Connectés</span><b id="srv-online">…</b></div>
<span class="pill push" id="srv-filtre" hidden>…</span>
</div></section>
<section class="card reveil" id="reveil-card" aria-label="Réveil à distance" hidden>
<h2>Réveil à distance</h2>
<div id="reveil-list"></div>
</section>
<nav class="tabs" id="tabs" role="tablist" aria-label="Sections du panneau">
<button type="button" role="tab" id="t-app" aria-controls="p-app" aria-selected="true">Appareils<span class="tcount" id="count"></span></button>
<button type="button" role="tab" id="t-grp" aria-controls="p-grp" aria-selected="false" tabindex="-1">Groupes<span class="tcount" id="c-grp"></span></button>
<button type="button" role="tab" id="t-acc" aria-controls="p-acc" aria-selected="false" tabindex="-1">Accès<span class="tcount" id="c-acc"></span></button>
<button type="button" role="tab" id="t-map" aria-controls="p-map" aria-selected="false" tabindex="-1">Carte</button>
<button type="button" role="tab" id="t-srv" aria-controls="p-srv" aria-selected="false" tabindex="-1">Serveur</button>
</nav>
<section class="card clients pan" id="p-app" role="tabpanel" aria-labelledby="t-app">
<div class="clients-head"><h2>Appareils</h2>
<div class="clients-tools">
<label class="search" data-icon="search"><input type="search" id="search" placeholder="Rechercher…" aria-label="Rechercher un appareil" autocomplete="off"></label>
<select id="sort" aria-label="Trier les appareils"><option value="name">Nom</option><option value="seen">Dernière connexion</option><option value="traffic">Trafic</option></select>
<button type="button" class="btn primary" id="new" data-icon="plus" data-admin><span>Nouvel appareil</span></button>
</div></div>
<div id="list"></div>
</section>
<section class="card pan" id="p-grp" role="tabpanel" aria-labelledby="t-grp" hidden>
<div class="secbox">
<div class="sec-head"><h3>Groupes</h3>
<button type="button" class="btn primary" id="grp-new" data-icon="plus" data-admin><span>Nouveau groupe</span></button></div>
<p class="acc-note">Un groupe rassemble des appareils pour leur donner les mêmes droits. Le groupe « tous » existe toujours et contient chaque appareil.</p>
<div id="grp-list"></div>
</div>
<div class="secbox">
<div class="sec-head"><h3>Ressources</h3>
<button type="button" class="btn primary" id="res-new" data-icon="plus" data-admin><span>Nouvelle ressource</span></button></div>
<p class="acc-note">Une ressource est une machine ou un réseau de la maison que vous nommez une fois pour y donner accès ensuite : le NAS, une imprimante, la box…</p>
<div id="res-list"></div>
</div>
</section>
<section class="card acces pan" id="p-acc" role="tabpanel" aria-labelledby="t-acc" hidden>
<div class="clients-head"><h2>Règles d'accès <span class="pill" id="acc-state">…</span></h2>
<div class="clients-tools">
<button type="button" class="btn ghost" id="acc-switch" data-admin><span>…</span></button>
<button type="button" class="btn primary" id="rule-new" data-icon="plus" data-admin><span>Nouvelle règle</span></button>
</div></div>
<div class="alert" id="acc-warn" role="status" hidden></div>
<div class="alert" id="acc-confirm" role="status" hidden></div>
<div id="acc-matrix"></div>
<div id="acc-rules"></div>
<p class="acc-note" id="acc-listen" hidden></p>
</section>
<section class="card pan" id="p-map" role="tabpanel" aria-labelledby="t-map" hidden>
<div class="clients-head"><h2>Carte des accès</h2></div>
<div id="map-box" aria-label="Carte des accès"></div>
<p class="acc-note" id="map-legend" hidden></p>
</section>
<section class="card pan" id="p-srv" role="tabpanel" aria-labelledby="t-srv" hidden>
<div class="clients-head"><h2>Serveur</h2></div>
<div class="srv-details" id="srv-details">
<div class="kv wide"><span>Clé publique du serveur</span><div class="key"><b class="mono" id="d-pubkey"></b>
<button type="button" class="icon-btn" id="copy-key" data-icon="copy" title="Copier la clé publique" aria-label="Copier la clé publique"></button></div></div>
<div class="kv"><span>Port</span><b id="d-port"></b></div>
<div class="kv"><span>Réseau IPv6 du VPN</span><b class="mono" id="d-net6"></b></div>
<div class="kv"><span>DNS des appareils</span><b class="mono" id="d-dns"></b></div>
<div class="kv"><span>Keepalive</span><b id="d-keepalive"></b></div>
<div class="kv"><span>Réseau de la maison</span><b class="mono" id="d-lan"></b></div>
<div class="kv"><span>Mode par défaut</span><b id="d-mode"></b></div>
<div class="kv"><span>Version</span><b id="d-version"></b></div>
</div>
<div class="secbox" id="srv-reveil">
<div class="sec-head"><h3>Réveil depuis le téléphone</h3></div>
<p class="acc-note" data-admin>Un raccourci sur le téléphone réveille une machine de la maison d'une seule touche, à travers le VPN. Sa clé ne sert qu'à cela : elle ne permet ni de se connecter au panneau, ni de rien modifier.</p>
<div id="reveil-cle"></div>
</div></section>
</main>
<footer>Accessible uniquement depuis le réseau de la maison et le VPN · wg-pi {esc(VERSION)}<div class="tm">{TRADEMARK}</div></footer>
<dialog id="dlg" aria-labelledby="dlg-title"><div class="dlg" id="dlg-body"></div></dialog>
<div class="toast" id="toast" role="status" hidden></div>
<script src="/static/app.js"></script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "wg-pi"
    sys_version = ""
    timeout = 30

    def setup(self):
        super().setup()
        self.connection.do_handshake()

    def log_message(self, fmt, *args):
        pass

    def is_allowed(self):
        try:
            ip = ipaddress.ip_address(self.client_address[0])
        except ValueError:
            return False
        if ip.version == 6 and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        return any(ip in net for net in ALLOWED_NETS)

    def vient_du_vpn(self):
        """Cette requête arrive-t-elle PAR le tunnel ?

        Mettre wg-pi à jour recharge le pare-feu. Lancé depuis le panneau par quelqu'un qui
        y accède à travers le VPN, le bouton coupe donc la connexion de celui qui l'a pressé,
        en pleine opération. Mieux vaut l'avertir avant.

        On compare au réseau du TUNNEL, et surtout pas à ALLOWED_NETS, qui contient
        10.0.0.0/8 tout entier et étiquetterait « VPN » n'importe quel réseau local privé.
        Le serveur est lui-même le point de terminaison TLS et ne lit aucun en-tête
        X-Forwarded : l'adresse du client est donc la vraie."""
        try:
            base = get_state().get("server", {})
            reseau = base.get("net") or ""
            if not reseau:
                return False
            return ipaddress.ip_address(self.client_address[0]) in ipaddress.ip_network(reseau)
        except Exception:
            # Large VOLONTAIREMENT : get_state() lit « wg-pi json », qui lève RuntimeError
            # dès que la commande échoue ou dépasse son délai — un Pi chargé, beaucoup
            # d'appareils, un accès concurrent au fichier d'accès. Avec une liste fermée,
            # cette RuntimeError remontait jusqu'à do_GET : la requête se terminait sans
            # aucune réponse HTTP, et la fenêtre « Mises à jour » restait sur « Relevé en
            # cours… » pour toujours. Ne pas savoir si l'on passe par le VPN ne vaut pas
            # de perdre tout le relevé : on se contente de ne pas avertir.
            return False

    def send(self, code, body, ctype="text/html; charset=utf-8", headers=None):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", CSP)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def send_json(self, code, obj, headers=None):
        self.send(code, json.dumps(obj, ensure_ascii=False), "application/json; charset=utf-8", headers)

    def redirect(self, location, headers=None):
        self.send(303, "", headers=dict({"Location": location}, **(headers or {})))

    def forbidden(self):
        self.send(403, "Accès réservé au réseau de la maison et au VPN.\n", "text/plain; charset=utf-8")

    def get_session(self):
        token = ""
        for part in self.headers.get("Cookie", "").split(";"):
            key, _, value = part.strip().partition("=")
            if key == COOKIE:
                token = value
        if not token:
            return None
        with lock:
            s = sessions.get(token)
            if not s or s["expires"] < time.time():
                sessions.pop(token, None)
                return None
            s["expires"] = time.time() + SESSION_TTL
            # Par défaut « lecture » et non « admin » : une session sans rôle explicite,
            # par exemple créée par une version antérieure, ne doit pas donner les pleins
            # pouvoirs.
            return {"token": token, "csrf": s["csrf"], "role": s.get("role", "lecture")}

    def do_GET(self):
        if not self.is_allowed():
            return self.forbidden()
        path = urllib.parse.urlsplit(self.path).path
        if path == "/static/app.js":
            return self.send(200, APP_JS, "application/javascript; charset=utf-8")
        if path == "/static/theme.js":
            return self.send(200, THEME_JS, "application/javascript; charset=utf-8")
        if path == "/login":
            return self.send(200, login_page())
        sess = self.get_session()
        if not sess:
            if path.startswith("/api/"):
                return self.send_json(401, {"error": "Session expirée : reconnectez-vous."})
            return self.redirect("/login")
        if path == "/":
            return self.send(200, app_page(sess))
        if path == "/api/state":
            try:
                d = get_state()
            except Exception as e:  # état illisible : on le signale à la page plutôt que de planter
                return self.send_json(500, {"error": str(e)})
            # La clé de réveil existe-t-elle, et sur quel port ouvre-t-elle la porte ? Ajouté
            # ICI, sur la copie rendue, et non dans get_state : web.conf est relu à chaque
            # relevé, pour que la carte change dès que la clé est créée ou supprimée. Ni la
            # clé ni son empreinte ne sortent d'ici : seulement « il y en a une ».
            conf = read_conf()
            porte = conf.get("porte_reveil", "")
            port = int(porte) if re.fullmatch(r"[0-9]{1,5}", porte) else 0
            d["reveil"] = {"cle": bool(conf.get("wake_key")),
                           "port": port if 0 < port <= 65535 else None,
                           "adresse": VPN_ADDR}
            return self.send_json(200, d)
        # État des ressources réveillables, pour les deux rôles. Volontairement HORS de
        # /api/reveil/ : tout ce qui vit sous ce préfixe est permis en POST au compte de
        # consultation.
        if path == "/api/etat-reveil":
            try:
                return self.send_json(200, etat_reveil())
            except Exception as e:  # sonde impossible : la page garde ses voyants gris
                return self.send_json(500, {"error": str(e)})
        # Relevé des mises à jour. Route SÉPARÉE de /api/state, qui est interrogé en boucle :
        # le relevé n'est lu qu'à l'ouverture de la fenêtre, et le CLI le met lui-même en
        # cache. Accessible au compte de consultation : savoir que son Pi a vingt paquets de
        # sécurité en retard ne demande aucun droit d'écriture.
        if path == "/api/systeme":
            # « sys-local » et non « sys-json » : la fenêtre servait le cache de quinze
            # minutes du CLI, donc elle annonçait encore les paquets que l'utilisateur
            # venait d'installer, et taisait le redémarrage que ces paquets demandaient.
            # Ouvrir cette fenêtre est un geste délibéré : la moitié locale est refaite,
            # la moitié distante reste en cache (aucun appel à GitHub).
            r = run_wgpi("sys-local", timeout=120)
            if r.returncode != 0:
                return self.send_json(500, {"error": message_erreur(r)})
            try:
                d = json.loads(r.stdout)
            except ValueError:
                return self.send_json(500, {"error": "Relevé des mises à jour illisible."})
            d["par_vpn"] = self.vient_du_vpn()
            d["admin"] = sess.get("role") == "admin"
            return self.send_json(200, d)
        m = re.fullmatch(r"/device/([A-Za-z0-9_-]{1,15})/(conf|qr)", path)
        if m:
            # Les deux seuls GET à protéger : le fichier .conf et le QR code contiennent la
            # CLÉ PRIVÉE de l'appareil. Un compte de consultation qui pourrait les
            # télécharger pourrait connecter un nouvel appareil, ce qui n'est pas « regarder ».
            # /api/state, lui, convient aux deux rôles.
            if sess.get("role") != "admin":
                return self.send(403, "Compte de consultation : cette configuration contient une clé privée.\n",
                                 "text/plain; charset=utf-8")
            name, kind = m.groups()
            conf = client_conf_path(name)
            if not conf:
                return self.send(404, "Appareil introuvable.\n", "text/plain; charset=utf-8")
            if kind == "qr":
                png = qr_png(conf)
                if not png:
                    return self.send(500, "QR code indisponible (qrencode).\n", "text/plain; charset=utf-8")
                return self.send(200, png, "image/png")
            with open(conf, "rb") as f:
                data = f.read()
            log(f"{self.client_address[0]} : téléchargement de {name}.conf")
            return self.send(200, data, "application/octet-stream",
                             {"Content-Disposition": f'attachment; filename="{name}.conf"'})
        if path.startswith("/device/"):
            return self.redirect("/")
        return self.send(404, "Page introuvable.\n", "text/plain; charset=utf-8")

    def do_POST(self):
        if not self.is_allowed():
            return self.forbidden()
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = -1
        if not 0 <= length <= 4096:
            # En JSON : le panneau lit « error ». Un texte brut lui faisait afficher
            # « Erreur 413 », qui n apprend rien a personne.
            return self.send_json(413, {"error": "Requête trop volumineuse : raccourcissez votre saisie."})
        raw = self.rfile.read(length).decode("utf-8", "replace")
        path = urllib.parse.urlsplit(self.path).path
        if path == "/login":
            form = urllib.parse.parse_qs(raw)
            return self.handle_login((form.get("password") or [""])[0])
        sess = self.get_session()
        if not sess:
            return self.send_json(401, {"error": "Session expirée : reconnectez-vous."})
        # Jeton anti-CSRF dans un en-tête : impossible à poser depuis un autre site
        if not same(self.headers.get("X-CSRF-Token", ""), sess["csrf"]):
            return self.send_json(403, {"error": "Jeton de sécurité invalide : rechargez la page."})
        # UN SEUL point d'application : toutes les mutations du panneau sont des POST, et
        # tous les POST franchissent cette ligne. Elle couvre donc les routes actuelles ET
        # toutes celles à venir, sans qu'il faille y penser. Ne JAMAIS disséminer de
        # vérification par route : c'est ainsi qu'on finit par en oublier une.
        # Le compte de consultation n'a droit qu'à une liste blanche EXACTE (LECTURE_PERMIS,
        # en correspondance complète) : se déconnecter, et réveiller une ressource — un
        # paquet de réveil ne modifie aucune configuration. Tout le reste lui est refusé ici,
        # y compris la gestion de la clé de réveil.
        if sess.get("role") != "admin" and not permis_en_lecture(path):
            return self.send_json(403, {"error": "Compte de consultation : modification impossible."})
        try:
            body = json.loads(raw) if raw else {}
        except ValueError:
            body = {}
        if not isinstance(body, dict):
            body = {}
        if path == "/api/logout":
            with lock:
                sessions.pop(sess["token"], None)
            return self.send_json(200, {"ok": True},
                                  {"Set-Cookie": f"{COOKIE}=; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=0"})

        # ---- Réveil à distance ----
        # Réveiller : la seule route du panneau sous /api/reveil/, permise aux deux rôles par
        # le garde unique. L'identifiant suit ACCES_ID_RE (jamais de « - » en tête) et passe
        # APRÈS les options : la commande wake le contrôle elle-même.
        m = re.fullmatch(r"/api/reveil/([A-Za-z0-9_][A-Za-z0-9_-]{0,14})", path)
        if m:
            rid = m.group(1)
            r = run_wgpi("wake", "--origine=panneau", rid, timeout=20)
            if r.returncode != 0:
                return self.send_json(400, {"error": message_erreur(r)})
            # Le verrou court seulement : cette réponse n'attend jamais une sonde en cours
            invalider_etat()
            log(f"{self.client_address[0]} : réveil de « {rid} » envoyé ({sess.get('role')})")
            return self.send_json(200, {"ok": True})
        # Gestion de la clé de réveil : administrateur seulement, par le garde unique (ces
        # routes sont hors de /api/reveil/, donc hors de la liste blanche de la consultation).
        # La clé n'est JAMAIS passée à log(), ni en argument d'une commande.
        if path == "/api/cle-reveil/generer":
            r = run_wgpi("web", "cle-reveil", "--json")
            if r.returncode != 0:
                return self.send_json(400, {"error": message_erreur(r)})
            try:
                d = json.loads(r.stdout)
            except ValueError:
                d = None
            if not isinstance(d, dict):
                return self.send_json(500, {"error": "Réponse illisible de wg-pi : la clé a peut-être changé, "
                                                     "générez-en une autre."})
            log(f"{self.client_address[0]} : clé de réveil générée")
            # La seule fois où cette clé est montrée : le panneau l'affiche avec « Copier »
            return self.send_json(200, d)
        if path == "/api/cle-reveil/choisir":
            cle = body.get("cle")
            if not isinstance(cle, str):
                cle = ""
            # Les règles du CLI, vérifiées ici AVANT tout appel : une clé refusée pour sa
            # forme ne coûte ni un processus ni un essai de connexion.
            if not 12 <= len(cle) <= 128:
                return self.send_json(400, {"error": "La clé doit faire de 12 à 128 caractères."})
            # ASCII imprimable sans espace (33 à 126) : la porte refuse une clé avec une espace,
            # et http.server lit les en-têtes en latin-1 — une clé accentuée n'ouvrirait jamais.
            if not all(33 <= ord(c) <= 126 for c in cle):
                return self.send_json(400, {"error": "La clé ne doit contenir que des lettres, chiffres et "
                                                     "symboles, sans espace ni accent."})
            # Le CLI compare la clé aux mots de passe du panneau : le code 3 dit « c'en est
            # un », le code 0 « ce n'en est pas un ». Sans limite, ce serait un moyen de les
            # deviner. Chaque choix qui passe le contrôle de forme coûte donc un essai, compté
            # AVANT l'appel sur le compteur de la connexion, et RIEN sur cette route ne le
            # rend, pas même un succès : un succès qui remettrait le compteur à zéro effacerait
            # chaque essai manqué, et le blocage n'arriverait jamais.
            ip = self.client_address[0]
            now = time.time()
            until = compter_essai(ip, now)
            if until > now:
                wait = int((until - now) // 60) + 1
                return self.send_json(429, {"error": f"Trop d'essais : réessayez dans {wait} min."})
            r = run_wgpi("web", "cle-reveil", "--choisir", "--json", entree=cle)
            if r.returncode != 0:
                return self.send_json(400, {"error": message_erreur(r)})
            log(f"{ip} : clé de réveil choisie")
            try:
                d = json.loads(r.stdout)
            except ValueError:
                d = None
            return self.send_json(200, d if isinstance(d, dict) else {"ok": True})
        if path == "/api/cle-reveil/supprimer":
            r = run_wgpi("web", "cle-reveil", "off")
            if r.returncode != 0:
                return self.send_json(400, {"error": message_erreur(r)})
            log(f"{self.client_address[0]} : clé de réveil supprimée")
            return self.send_json(200, {"ok": True})

        if path == "/api/peers":
            name = str(body.get("name", "")).strip()
            if not NEW_NAME_RE.fullmatch(name):
                return self.send_json(400, {"error": "Nom invalide : 1 à 15 caractères parmi lettres, chiffres, - et _ "
                                                     "(sans espace, sans accent, sans tiret au début)."})
            mode = "--split" if body.get("mode") == "split" else "--full"
            return self.mutate(("add", name, mode), f"appareil « {name} » ajouté", {"ok": True, "name": name})
        m = re.fullmatch(r"/api/peers/([A-Za-z0-9_-]{1,15})/(delete|enable|disable|rename)", path)
        if m:
            name, action = m.groups()
            # Un ancien appareil peut commencer par « - » : seules les options de wg-pi sont refusées
            if name in ("-y", "--yes", "--auto"):
                return self.send_json(404, {"error": "Appareil introuvable."})
            if action == "rename":
                new = str(body.get("name", "")).strip()
                if not NEW_NAME_RE.fullmatch(new):
                    return self.send_json(400, {"error": "Nouveau nom invalide : 1 à 15 caractères parmi lettres, "
                                                         "chiffres, - et _ (sans tiret au début)."})
                return self.mutate(("rename", name, new), f"« {name} » renommé en « {new} »", {"ok": True, "name": new})
            args = ("remove", name, "--yes") if action == "delete" else (action, name)
            labels = {"delete": "supprimé", "enable": "réactivé", "disable": "désactivé"}
            return self.mutate(args, f"appareil « {name} » {labels[action]}", {"ok": True})

        # ---- Groupes, ressources et règles ----
        # Toutes passent par le CLI : le panneau n'écrit JAMAIS access.conf lui-même.
        # Une seconde écriture du même fichier dériverait de la première au premier
        # changement de format, et le verrou de wg-pi ne protégerait plus rien.
        if path == "/api/groupes":
            gid = str(body.get("id", "")).strip()
            lib = str(body.get("libelle", "")).strip()
            if not ACCES_ID_RE.fullmatch(gid):
                return self.send_json(400, {"error": "Nom de groupe invalide : 1 à 15 caractères parmi "
                                                     "lettres, chiffres, - et _ (sans tiret au début)."})
            if not libelle_ok(lib):
                return self.send_json(400, {"error": "Libellé invalide : au plus 60 caractères, sans barre verticale."})
            # « group add » est un enregistrement : sur un nom déjà pris, il remplace le
            # libellé sans rien demander. En ligne de commande c'est pratique ; derrière
            # un bouton « Nouveau groupe », c'est une surprise. On refuse.
            if any(g.get("id") == gid for g in acces_vue().get("groupes", [])):
                return self.send_json(409, {"error": f"Un groupe « {gid} » existe déjà."})
            args = ["group", "add", gid] + (["--libelle=" + lib] if lib else [])
            return self.mutate_acces(args, f"groupe « {gid} » créé")
        m = re.fullmatch(r"/api/groupes/([A-Za-z0-9_][A-Za-z0-9_-]{0,14})/(delete|join|leave)", path)
        if m:
            gid, action = m.groups()
            if action == "delete":
                return self.mutate_acces(("group", "rm", gid), f"groupe « {gid} » supprimé")
            dev = str(body.get("appareil", "")).strip()
            if not NAME_RE.fullmatch(dev) or dev.startswith("-"):
                return self.send_json(400, {"error": "Appareil invalide."})
            quoi = "ajouté au" if action == "join" else "retiré du"
            return self.mutate_acces(("group", action, dev, gid), f"« {dev} » {quoi} groupe « {gid} »")
        if path == "/api/auto-updates":
            action = str(body.get("action", "")).strip()
            if action not in ("on", "off"):
                return self.send_json(400, {"error": "Action inconnue."})
            r = run_wgpi("maj-auto", action, timeout=300)
            if r.returncode != 0:
                return self.send_json(400, {"error": message_erreur(r)})
            log(f"{self.client_address[0]} : mises à jour automatiques {action}")
            # On renvoie l'état RELU, et non un simple accusé : la fenêtre ne se rafraîchit
            # pas toute seule, et annoncer « activé » sans vérifier serait reprendre le
            # défaut que cette fenêtre existe justement pour corriger.
            s = run_wgpi("sys-json", "--rafraichir", timeout=120)
            try:
                return self.send_json(200, json.loads(s.stdout))
            except ValueError:
                return self.send_json(200, {"ok": True})
        if path == "/api/reboot":
            # Le contrôle du rôle est déjà fait plus haut, pour TOUS les POST : ne pas le
            # redire ici : c'est ainsi qu'on finit par en oublier un.
            r = run_wgpi("reboot", "--yes", timeout=30)
            if r.returncode != 0:
                return self.send_json(500, {"error": message_erreur(r)})
            log(f"{self.client_address[0]} : redémarrage demandé")
            return self.send_json(200, {"ok": True})
        if path == "/api/update":
            # DÉTACHÉ, et ce n'est pas un détail : « wg-pi update » redémarre le service du
            # panneau, qui tuerait son propre groupe de processus — donc la mise à jour en
            # cours. Une unité transitoire a son propre groupe et y survit. Le délai d'attente
            # de run_wgpi mentirait de toute façon bien avant la fin.
            if not shutil.which("systemd-run"):
                return self.send_json(409, {"error": "Mise à jour impossible depuis le panneau sur ce système. "
                                                     "En ligne de commande : sudo wg-pi update"})
            try:
                subprocess.run(["systemd-run", "--quiet", "--collect",
                                "--unit=wg-pi-update", WGPI, "update"],
                               capture_output=True, timeout=20, check=True)
            except subprocess.CalledProcessError as e:
                # L'unité porte un nom FIXE : tant que la mise à jour tourne, systemd-run
                # refuse (« Unit wg-pi-update.service already exists »). C'est le cas le plus
                # fréquent — un second clic, ou deux onglets ouverts — et il était rendu par
                # la repr d'une CalledProcessError : un message Python en anglais, avec la
                # ligne de commande interne, sous le titre « n'a pas pu être lancée ». Alors
                # qu'elle l'était, et qu'elle tournait.
                detail = (e.stderr or "") + (e.stdout or "")
                if "already exists" in detail or "already running" in detail:
                    return self.send_json(409, {"error": "Une mise à jour est déjà en cours. "
                                                         "Laissez-la finir : le panneau redémarrera tout seul."})
                return self.send_json(409, {"error": "La mise à jour n'a pas pu être lancée : "
                                                     + clean_message(detail or str(e))})
            except (OSError, subprocess.SubprocessError) as e:
                return self.send_json(409, {"error": "La mise à jour n'a pas pu être lancée : " + str(e)})
            log(f"{self.client_address[0]} : mise à jour de wg-pi lancée")
            return self.send_json(200, {"ok": True, "lancee": True})
        if path == "/api/ressources":
            rid = str(body.get("id", "")).strip()
            cible = str(body.get("cible", "")).strip()
            lib = str(body.get("libelle", "")).strip()
            if not ACCES_ID_RE.fullmatch(rid):
                return self.send_json(400, {"error": "Nom de ressource invalide : 1 à 15 caractères parmi "
                                                     "lettres, chiffres, - et _ (sans tiret au début)."})
            if not CIBLE_RE.fullmatch(cible):
                return self.send_json(400, {"error": "Adresse invalide (exemples : 192.168.1.20 ou 192.168.1.64/28)."})
            if not libelle_ok(lib):
                return self.send_json(400, {"error": "Libellé invalide : au plus 60 caractères, sans barre verticale."})
            # Plus grave encore que pour un groupe : réutiliser un nom de ressource
            # repointerait TOUTES les règles « res:<nom> » vers une autre machine, sans
            # que la liste des règles change d'un caractère.
            # Lecture FORCÉE, pas le cache : celui-ci a jusqu'à trente secondes, et une
            # ressource créée en SSH pendant cette fenêtre était invisible du garde-fou.
            # « resource add » remplace en place : le panneau repointait alors TOUTES les
            # règles « res:<nom> » vers une autre machine, sans que la liste des règles
            # change d'un caractère. C'est exactement ce que le commentaire ci-dessus dit
            # vouloir empêcher.
            if any(r.get("id") == rid for r in acces_vue(force=True).get("ressources", [])):
                return self.send_json(409, {"error": f"Une ressource « {rid} » existe déjà. "
                                                     f"Supprimez-la d'abord si vous voulez la faire pointer ailleurs."})
            mac = str(body.get("mac", "")).strip()
            if mac and not MAC_RE.fullmatch(mac):
                return self.send_json(400, {"error": "Adresse MAC invalide (attendu aa:bb:cc:dd:ee:ff)."})
            args = ["resource", "add", rid, cible] + (["--libelle=" + lib] if lib else [])
            if mac:
                args.append("--mac=" + mac)
            return self.mutate_acces(args, f"ressource « {rid} » créée")
        m = re.fullmatch(r"/api/ressources/([A-Za-z0-9_][A-Za-z0-9_-]{0,14})/delete", path)
        if m:
            return self.mutate_acces(("resource", "rm", m.group(1)), f"ressource « {m.group(1)} » supprimée")
        # Changer l'adresse d'une ressource est REFUSÉ sur /api/ressources (409), parce que
        # réutiliser un nom par inadvertance repointerait toutes les règles « res:<nom> » vers
        # une autre machine. Ici c'est demandé explicitement, sur une ressource qui existe :
        # l'intention est claire, donc on l'accepte. Le CLI « resource add » remplace en place.
        m = re.fullmatch(r"/api/ressources/([A-Za-z0-9_][A-Za-z0-9_-]{0,14})/edit", path)
        if m:
            rid = m.group(1)
            cible = str(body.get("cible", "")).strip()
            lib = str(body.get("libelle", "")).strip()
            if not any(r.get("id") == rid for r in acces_vue().get("ressources", [])):
                return self.send_json(404, {"error": f"Aucune ressource « {rid} »."})
            if not CIBLE_RE.fullmatch(cible):
                return self.send_json(400, {"error": "Adresse invalide (exemples : 192.168.1.20 ou 192.168.1.64/28)."})
            if not libelle_ok(lib):
                return self.send_json(400, {"error": "Libellé invalide : au plus 60 caractères, sans barre verticale."})
            mac = str(body.get("mac", "")).strip()
            if mac and not MAC_RE.fullmatch(mac):
                return self.send_json(400, {"error": "Adresse MAC invalide (attendu aa:bb:cc:dd:ee:ff)."})
            # « --mac= » est passé MÊME VIDE, contrairement à la création : le formulaire
            # renvoie tous ses champs, donc vider la case est le seul moyen de retirer un
            # réveil. Un envoi conditionnel rendrait ce retrait impossible depuis le panneau.
            args = ["resource", "add", rid, cible, "--mac=" + mac] + (["--libelle=" + lib] if lib else [])
            return self.mutate_acces(args, f"ressource « {rid} » modifiée")
        # Un modèle de règle en pose parfois DEUX : Moonlight a besoin de TCP et d'UDP, et
        # ce ne sont pas les mêmes ports — une règle ne porte qu'un protocole. Les envoyer
        # en deux requêtes appliquerait le pare-feu deux fois, réarmerait deux minuteurs et
        # demanderait deux confirmations pour un seul clic. Ici tout est écrit, puis appliqué
        # une seule fois.
        if path == "/api/regles/lot":
            lot = body.get("regles")
            if not isinstance(lot, list) or not 1 <= len(lot) <= 4:
                return self.send_json(400, {"error": "Lot de règles invalide."})
            # Tout valider AVANT d'écrire quoi que ce soit : un lot à moitié posé laisserait
            # une règle orpheline que l'utilisateur n'a pas demandée.
            prepares = []
            for brut in lot:
                if not isinstance(brut, dict):
                    return self.send_json(400, {"error": "Lot de règles invalide."})
                champs, err = valider_regle(brut)
                if err:
                    return self.send_json(400, {"error": err})
                prepares.append(champs)
            averts, faites = [], 0
            for c in prepares:
                args = ["access", "allow", c["src"], c["dst"], "--proto=" + c["proto"],
                        "--sens=" + c["sens"]]
                if c["ports"]:
                    args.append("--ports=" + c["ports"])
                if c["lib"]:
                    args.append("--libelle=" + c["lib"])
                a, err = self.ecrire_acces(args, f"règle « {c['src']} vers {c['dst']} » créée")
                if err:
                    # On s'arrête et on N'APPLIQUE PAS : le pare-feu reste intact, et ce qui
                    # a été écrit n'est qu'une ligne visible dans la liste, supprimable.
                    return self.send_json(409, {"error": err + (
                        f" {faites} règle(s) du modèle ont déjà été enregistrées." if faites else "")})
                faites += 1
                if a:
                    averts.append(a)
            return self.appliquer_acces(" ".join(averts)[:400])
        if path == "/api/regles":
            champs, err = valider_regle(body)
            if err:
                return self.send_json(400, {"error": err})
            src, dst = champs["src"], champs["dst"]
            proto, ports = champs["proto"], champs["ports"]
            sens, lib = champs["sens"], champs["lib"]
            args = ["access", "allow", src, dst, "--proto=" + proto, "--sens=" + sens]
            if ports:
                args.append("--ports=" + ports)
            if lib:
                args.append("--libelle=" + lib)
            return self.mutate_acces(args, f"règle « {src} vers {dst} » créée")
        # Modifier plutôt que supprimer-recréer : ajouter un port à une règle obligeait
        # sinon à ressaisir toute la liste. Le formulaire renvoie TOUS les champs, y compris
        # ceux qui n'ont pas bougé — « ports » vide remet donc bien tous les ports, qui est
        # le seul moyen d'annuler une restriction depuis le panneau.
        m = re.fullmatch(r"/api/regles/([A-Za-z0-9_-]{1,16})/edit", path)
        if m:
            rid = m.group(1)
            if rid.startswith("-"):
                return self.send_json(404, {"error": "Règle introuvable."})
            dst = str(body.get("destination", "")).strip()
            proto = str(body.get("proto", "any")).strip() or "any"
            ports = str(body.get("ports", "")).strip()
            sens = str(body.get("sens", "aller")).strip() or "aller"
            lib = str(body.get("libelle", "")).strip()
            if not DEST_RE.fullmatch(dst):
                return self.send_json(400, {"error": "Destination invalide."})
            if proto not in ("any", "tcp", "udp", "tcpudp", "icmp"):
                return self.send_json(400, {"error": "Protocole invalide."})
            if sens not in ("aller", "deux"):
                return self.send_json(400, {"error": "Sens invalide."})
            if ports and not PORTS_RE.fullmatch(ports):
                return self.send_json(400, {"error": "Liste de ports invalide. Exemples : 445 ou 445,5000-5001."})
            if not libelle_ok(lib):
                return self.send_json(400, {"error": "Libellé invalide : au plus 60 caractères, sans barre verticale."})
            args = ["access", "set", rid, "--dest=" + dst, "--proto=" + proto,
                    "--sens=" + sens, "--ports=" + ports, "--libelle=" + lib]
            return self.mutate_acces(args, f"règle « {rid} » modifiée")
        m = re.fullmatch(r"/api/regles/([A-Za-z0-9_-]{1,16})/delete", path)
        if m:
            rid = m.group(1)
            if rid.startswith("-"):
                return self.send_json(404, {"error": "Règle introuvable."})
            return self.mutate_acces(("access", "rm", rid), f"règle « {rid} » supprimée")
        if path == "/api/filtrage":
            action = str(body.get("action", "")).strip()
            if action not in ("on", "off", "confirm"):
                return self.send_json(400, {"error": "Action inconnue."})
            # « on » et « off » ne repassent PAS par mutate_acces : ce sont eux qui
            # appliquent, il n'y a rien à réappliquer derrière.
            libelles = {"on": "filtrage activé", "off": "filtrage désactivé", "confirm": "filtrage confirmé"}
            r = run_wgpi("access", action, timeout=180)
            invalidate()
            if r.returncode != 0:
                return self.send_json(400, {"error": message_erreur(r)})
            log(f"{self.client_address[0]} : {libelles[action]}")
            return self.send_json(200, {"ok": True, "aconfirmer": action == "on"})
        return self.send_json(404, {"error": "Action inconnue."})

    def mutate_acces(self, args, what):
        """Écrit par le CLI, puis REPOUSSE les règles dans le noyau si le filtrage tourne.

        Sans cela, le panneau afficherait une règle que le pare-feu n'applique pas : la
        vue mentirait, ce qui est pire que de ne rien afficher. La réapplication arme le
        retour arrière de deux minutes de wg-pi — c'est voulu : une règle maladroite posée
        à distance se défait toute seule au lieu de couper l'accès pour de bon."""
        avert, erreur = self.ecrire_acces(args, what)
        if erreur is not None:
            return self.send_json(400, {"error": erreur})
        return self.appliquer_acces(avert)

    def ecrire_acces(self, args, what):
        """Écrit par le CLI, sans toucher au pare-feu. Rend (avertissement, erreur)."""
        r = run_wgpi(*args, sans_appliquer=True)
        invalidate()
        if r.returncode != 0:
            return None, message_erreur(r)
        log(f"{self.client_address[0]} : {what}")
        return avertissements(r.stdout), None

    def appliquer_acces(self, avert):
        """Repousse les règles dans le noyau, UNE SEULE FOIS pour un lot d'écritures.

        Chaque application reconstruit toutes les chaînes, reprend un instantané et
        réarme le minuteur d'annulation de deux minutes. Deux écritures enchaînées
        feraient donc tout cela deux fois, pour une seule action de l'utilisateur — et
        le second instantané ne contiendrait plus l'état d'avant, mais l'état
        intermédiaire : le filet de sécurité ne ramènerait plus là où l'on croit."""
        if not acces_actif():
            return self.send_json(200, {"ok": True, "applique": False, "avertissement": avert})
        # --modifie : ce n'est plus la configuration validée, il faut la revalider.
        a = run_wgpi("access-apply", "--modifie", timeout=180)
        invalidate()
        if a.returncode != 0:
            # L'écriture a réussi, l'application NON. Répondre « ok » laisserait le panneau
            # afficher une règle que le pare-feu n'applique pas, sous une pastille verte :
            # access_kernel_state ne juge que la topologie des sauts, pas le contenu des
            # chaînes, et l'ancien jeu de règles est toujours en vigueur. Une erreur reste
            # à l'écran ; un message passager, non.
            return self.send_json(409, {
                "error": "Enregistré, mais le pare-feu a refusé de l'appliquer : "
                         + message_erreur(a)
                         + " Le cloisonnement en vigueur est toujours le précédent."})
        return self.send_json(200, {"ok": True, "applique": True, "aconfirmer": True,
                                    "avertissement": avert})

    def mutate(self, args, what, result):
        r = run_wgpi(*args)
        invalidate()
        if r.returncode != 0:
            return self.send_json(400, {"error": message_erreur(r)})
        log(f"{self.client_address[0]} : {what}")
        return self.send_json(200, result)

    def handle_login(self, password):
        ip = self.client_address[0]
        now = time.time()
        # L'essai est compté AVANT la vérification, sous le verrou : des requêtes envoyées
        # en parallèle ne peuvent pas contourner le blocage
        until = compter_essai(ip, now)
        if until > now:
            wait = int((until - now) // 60) + 1
            return self.send(429, login_page(f"Trop d'essais : réessayez dans {wait} min."))
        with login_lock:
            role = check_password_role(password) if password else None
        if role:
            token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
            with lock:
                failures.pop(ip, None)
                for t in [t for t, s in sessions.items() if s["expires"] < now]:
                    del sessions[t]
                sessions[token] = {"expires": now + SESSION_TTL, "csrf": csrf, "role": role}
            log(f"{ip} : connexion réussie ({role})")
            return self.redirect("/", {"Set-Cookie": f"{COOKIE}={token}; Path=/; HttpOnly; Secure; SameSite=Strict"})
        time.sleep(1)
        log(f"{ip} : mot de passe incorrect")
        return self.send(401, login_page("Mot de passe incorrect."))


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 32

    def handle_error(self, request, client_address):
        if isinstance(sys.exc_info()[1], (ssl.SSLError, OSError)):
            return  # client non HTTPS, connexion coupée… sans intérêt dans le journal
        super().handle_error(request, client_address)


# ---- La porte du raccourci (conception §6.5) ----
# HTTP simple, dans le tunnel seulement : l'iPhone refuse le certificat du panneau, et sur
# Android la confiance accordée casserait à chaque renouvellement. C'est le SEUL endroit où
# l'API de réveil existe ; le port HTTPS du panneau, ouvert à toute la maison, ne la sert pas.
# Même processus que le panneau, mais son propre fil, son propre serveur et son propre
# gestionnaire : rien de commun avec la session, le cookie ou le compteur de la connexion.


class PorteHandler(http.server.BaseHTTPRequestHandler):
    """Une requête par connexion (HTTP/1.0), contrôlée par self.server.porte (Porte.controler).
    Réponses en texte brut, une phrase en français que Raccourcis et HTTP Shortcuts affichent
    telle quelle en notification. Jamais d'en-tête CORS : aucune page web n'a affaire ici."""
    server_version = "wg-pi"
    sys_version = ""
    timeout = 5          # délai de lecture : un client lent ne garde pas sa place
    corps_max = 4096

    def log_message(self, fmt, *args):
        pass

    def repondre(self, code, texte, entetes=None):
        data = texte.encode("utf-8")
        self.close_connection = True
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Connection", "close")
        for cle, valeur in (entetes or {}).items():
            self.send_header(cle, valeur)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def send_error(self, code, message=None, explain=None):
        """Les refus de http.server lui-même (requête mal formée, méthode inconnue, en-têtes
        trop longs) : en texte brut eux aussi, sans la page HTML par défaut, et jamais vers
        une source hors du VPN."""
        self.close_connection = True
        if self.server.source_permise(self.client_address[0]):
            self.repondre(code, "Requête invalide.")

    def traiter(self):
        porte = self.server.porte
        ip = self.client_address[0]
        # 1. Hors du réseau du VPN : fermer sans lire le corps ni répondre, sans rien compter.
        #    (ServeurPorte refuse déjà ces connexions avant d'en lire un seul octet.)
        if not self.server.source_permise(ip):
            self.close_connection = True
            return
        # 2. Le corps : borné, lu puis ignoré. Une longueur illisible vaut un corps trop gros,
        #    comme dans le panneau.
        try:
            longueur = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            longueur = -1
        if not 0 <= longueur <= self.corps_max:
            return self.repondre(413, "Requête trop volumineuse.")
        if longueur:
            self.rfile.read(longueur)
        # 3. Les contrôles de la conception, dans leur ordre. L'horloge monotone : un Pi n'a
        #    pas d'horloge sauvegardée, l'heure murale saute à la synchronisation NTP.
        try:
            chemin = urllib.parse.urlsplit(self.path).path
        except ValueError:
            chemin = ""
        try:
            code, message, rid = porte.controler(
                self.command, chemin, ip, self.headers.get("Host", ""), self.headers, read_conf(),
                ressources_reveillables, time.monotonic())
        except RessourcesIllisibles as e:
            # Une panne, pas « ressource inconnue » : 500 et le texte fixe, le détail au
            # journal. controler n'a encore rien réservé : la réservation de l'anti-rafale
            # vient APRÈS la lecture des ressources, l'essai suivant passe donc aussitôt.
            log(f"{ip} : réveil par raccourci impossible, ressources illisibles : {e}")
            return self.repondre(500, ECHEC_ENVOI)
        if code == 0:
            self.close_connection = True
            return
        if rid is None:
            return self.repondre(code, message, {"Allow": "POST"} if code == 405 else None)
        # 4. L'envoi. controler a déjà réservé l'anti-rafale pour cette ressource : tant
        #    que rien n'est parti, la réservation est levée, sinon le prochain essai serait
        #    pris pour une rafale et rien ne partirait.
        if not porte.en_cours.acquire(blocking=False):
            porte.oublier_reveil(rid)
            return self.repondre(503, "Le Pi est occupé, réessayez dans un instant.")
        try:
            r = run_wgpi("wake", "--origine=raccourci", rid, timeout=20)
        except Exception as e:   # wg-pi introuvable… : un échec comme un autre
            r = subprocess.CompletedProcess([], 1, "", str(e))
        finally:
            porte.en_cours.release()
        if r.returncode != 0:
            porte.oublier_reveil(rid)
            # Le détail va au journal ; la réponse reste un texte fixe
            log(f"{ip} : réveil de {rid} (raccourci) impossible : {message_erreur(r)}")
            return self.repondre(500, ECHEC_ENVOI)
        porte.noter_reveil(rid, time.monotonic())
        invalider_etat()
        log(f"{ip} : réveil de {rid} (raccourci)")
        return self.repondre(200, message)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_HEAD = traiter


class RessourcesIllisibles(Exception):
    """« wg-pi json » a échoué ou rendu autre chose qu'une vue : la porte répond 500."""


def ressources_reveillables():
    """{id: libellé, ou l'id à défaut} des ressources qui ont une MAC. Appelée par
    Porte.controler seulement une fois la clé reconnue, donc rarement : la vue est relue à
    chaque fois, sans le cache de trente secondes du panneau. Ce cache ne voit pas les
    écritures du CLI : une MAC ajoutée par « wg-pi resource add » à l'instant valait sinon
    « Ressource inconnue » au raccourci pendant une demi-minute.

    « wg-pi json » est lancé ICI, hors de cache_lock : par load_base, une requête de la porte
    munie de la bonne clé faisait attendre /api/state. Son échec lève RessourcesIllisibles,
    jamais une vue vide : la ressource n'est pas « inconnue », le Pi est en panne. Y compris
    quand subprocess lève au lieu de rendre un code (wg-pi introuvable, sortie qui n'est pas
    de l'UTF-8) : sinon l'exception sortait du gestionnaire, et le téléphone n'avait aucune
    réponse."""
    try:
        r = run_wgpi("json", timeout=20)
    except Exception as e:   # comme pour l'envoi : un échec comme un autre
        raise RessourcesIllisibles(str(e)) from None
    if r.returncode != 0:
        raise RessourcesIllisibles(message_erreur(r))
    try:
        vue = json.loads(r.stdout).get("acces") or {}
        return {x["id"]: x.get("libelle") or x["id"]
                for x in vue.get("ressources") or [] if x.get("id") and x.get("mac")}
    except (ValueError, AttributeError, TypeError, KeyError) as e:
        raise RessourcesIllisibles(f"vue d'accès illisible ({e})") from None


class ServeurPorte(http.server.ThreadingHTTPServer):
    """Le serveur de la porte. « porte » (une Porte) est posée après la création ; sans
    elle, toute connexion est refusée."""
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 8
    porte = None
    places_max = 8   # connexions traitées en même temps ; au-delà, fermées aussitôt

    def __init__(self, adresse, gestionnaire, bind_and_activate=True):
        self.places = threading.BoundedSemaphore(self.places_max)
        super().__init__(adresse, gestionnaire, bind_and_activate)

    def server_bind(self):
        # IP_FREEBIND (15 sous Linux) AVANT de lier : l'adresse du Pi dans le VPN n'existe
        # que lorsque wg0 est monté. La porte démarre donc même avant lui, et survit à son
        # redémarrage. TCPServer et non HTTPServer : celui-ci chercherait le nom de l'adresse
        # dans le DNS, ce qui peut bloquer au démarrage, sans aucun usage ici.
        self.socket.setsockopt(socket.IPPROTO_IP, getattr(socket, "IP_FREEBIND", 15), 1)
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

    def source_permise(self, ip):
        try:
            return self.porte is not None and ipaddress.ip_address(ip) in self.porte.reseau
        except ValueError:
            return False

    def verify_request(self, request, client_address):
        # Hors du VPN : refusée à l'acceptation, avant qu'un seul octet soit lu
        return self.source_permise(client_address[0])

    def process_request(self, request, client_address):
        if not self.places.acquire(blocking=False):
            self.shutdown_request(request)   # plafond atteint : fermée sans réponse
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.places.release()   # le fil n'a pas démarré : il ne la rendra pas
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.places.release()

    def handle_error(self, request, client_address):
        if isinstance(sys.exc_info()[1], OSError):
            return   # connexion coupée, délai dépassé… : sans intérêt dans le journal
        super().handle_error(request, client_address)


def porte_tick(etat):
    """Ouvre, déplace ou ferme la porte d'après web.conf : elle n'écoute que si une clé
    existe et qu'un port est enregistré. Ne lève JAMAIS : une porte qui ne peut pas écouter
    ne doit pas emporter le panneau. Une ligne de journal par erreur distincte, et l'essai
    recommence au tour suivant.

    VPN_ADDR et VPN_NET sont lus ici, à l'appel, jamais à l'import : une valeur abîmée
    devient une ligne de journal, pas un panneau qui ne démarre plus."""
    port = None
    try:
        if etat.get("porte") is None:
            etat["porte"] = Porte(VPN_NET, VPN_ADDR)
        conf = read_conf()
        if conf.get("wake_key") and conf.get("porte_reveil"):
            port = int(conf["porte_reveil"])
            if not 1 <= port <= 65535:
                raise ValueError(f"port de la porte invalide : {port}")
        if port != etat.get("port"):
            ancien = etat.get("serveur")
            etat["serveur"], etat["port"] = None, None
            if ancien is not None:
                ancien.shutdown()
                ancien.server_close()
                if port is None:
                    log("Porte du réveil fermée")
            if port is not None:
                # Jamais une adresse vide ou 0.0.0.0 : ce serait écouter hors du tunnel
                if ipaddress.ip_address(VPN_ADDR).is_unspecified:
                    raise ValueError(f"adresse d'écoute non précisée : {VPN_ADDR}")
                serveur = ServeurPorte((VPN_ADDR, port), PorteHandler)
                try:
                    serveur.porte = etat["porte"]
                    threading.Thread(target=serveur.serve_forever, name="porte-reveil", daemon=True).start()
                except BaseException:
                    serveur.server_close()
                    raise
                etat["serveur"], etat["port"] = serveur, port
                log(f"Porte du réveil à l'écoute sur {VPN_ADDR}:{port}")
        etat["derniere_erreur"] = None
    except Exception as e:
        lieu = f" sur {VPN_ADDR}:{port}" if port else ""
        texte = f"Porte du réveil : écoute impossible{lieu} ({e}) ; nouvel essai dans quelques secondes"
        if texte != etat.get("derniere_erreur"):
            etat["derniere_erreur"] = texte
            log(texte)


def porte_boucle(arret, intervalle=5):
    """Le fil de la porte : porte_tick, puis attente, jusqu'à « arret » ; la porte est
    refermée en sortant."""
    etat = {"serveur": None, "port": None, "porte": None, "derniere_erreur": None}
    try:
        while not arret.is_set():
            porte_tick(etat)
            arret.wait(intervalle)
    finally:
        serveur = etat.get("serveur")
        if serveur is not None:
            try:
                serveur.shutdown()
                serveur.server_close()
            except Exception as e:
                log(f"Porte du réveil : fermeture incomplète ({e})")


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(os.path.join(WEB_DIR, "cert.pem"), os.path.join(WEB_DIR, "key.pem"))
    httpd = Server(("0.0.0.0", PORT), Handler)
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True, do_handshake_on_connect=False)
    # La porte du raccourci, dans son propre fil. Rien de ce qui la concerne ne doit empêcher
    # le panneau de servir : ses erreurs restent dans le journal.
    if VPN_ADDR and VPN_NET:
        try:
            threading.Thread(target=porte_boucle, args=(threading.Event(),),
                             name="porte-reveil-boucle", daemon=True).start()
        except Exception as e:
            log(f"Porte du réveil : démarrage impossible ({e})")
    log(f"Interface web wg-pi {VERSION} à l'écoute en HTTPS sur le port {PORT}")
    httpd.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
}

cmd_menu() {
  load_settings
  local c
  while true; do
    title "wg-pi — menu"
    txt "   1) Ajouter un appareil" \
        "   2) Supprimer un appareil" \
        "   3) Couper / rétablir l'accès d'un appareil" \
        "   4) Renommer un appareil" \
        "   5) Voir les appareils (qui est connecté ?)" \
        "   6) Afficher le QR code d'un appareil" \
        "   7) Accès : qui peut joindre quoi" \
        "   8) Diagnostic : ça ne marche pas ?" \
        "   9) Aide pour configurer la box" \
        "  10) Changer l'adresse publique (IP, DuckDNS…)" \
        "  11) Sauvegarder la configuration" \
        "  12) Interface web (gérer depuis le navigateur)" \
        "  13) Mettre à jour wg-pi" \
        "  14) Désinstaller" \
        "  15) Réveiller une machine de la maison" \
        "   0) Quitter" ""
    ask c "Votre choix" "0"
    case $c in
      1) (cmd_add) ;;
      2) (cmd_remove) ;;
      3) (cmd_toggle) ;;
      4) (cmd_rename) ;;
      5) (cmd_list) ;;
      6) (cmd_qr) ;;
      7) (cmd_access) ;;
      8) (cmd_check) ;;
      9) (cmd_box) ;;
      10) (cmd_endpoint) ;;
      11) (cmd_backup) ;;
      12) (cmd_web) ;;
      13) (cmd_update) ;;
      14) (cmd_uninstall); is_installed || return 0 ;;
      15) ( local nom
            cmd_wake || exit
            ask nom "Nom de la machine à réveiller (vide = annuler)" ""
            [[ -z $nom ]] || cmd_wake "$nom" ) ;;
      0|q|Q) return 0 ;;
      *) warn "Choix inconnu." ;;
    esac
    pause
  done
}

# Commandes internes appelées par les timers systemd
cmd_ddns_update() {
  [[ -r $DUCKDNS_FILE ]] || exit 0
  # shellcheck source=/dev/null
  source "$DUCKDNS_FILE"
  local r
  r=$(duckdns_call "$DUCKDNS_DOMAIN" "$DUCKDNS_TOKEN")
  [[ $r == OK* ]] || { echo "DuckDNS : échec de la mise à jour (réponse : ${r:-aucune})" >&2; exit 1; }
  echo "DuckDNS : $DUCKDNS_DOMAIN.duckdns.org à jour"
}

cmd_upnp_refresh() {
  load_settings
  (( UPNP )) || exit 0
  local cur
  cur=$(current_lan_ip)
  [[ -n $cur ]] && LAN_IP=$cur
  upnp_map || { echo "UPnP : impossible d'ouvrir le port $WG_PORT/UDP vers $LAN_IP" >&2; exit 1; }
  echo "UPnP : port $WG_PORT/UDP ouvert vers $LAN_IP"
}

usage() {
  cat <<EOF
${BOLD}wg-pi $WGPI_VERSION${RESET} — serveur VPN WireGuard « clé en main » pour Raspberry Pi

Utilisation : sudo wg-pi [commande]

  (sans commande)       menu interactif (ou installation si rien n'est installé)
  install [options]     installation assistée
  add [nom] [--split|--full]
                        ajouter un appareil et afficher son QR code
                        (--split : seulement l'accès au réseau de la maison,
                         --full : tout le trafic ; sinon le mode choisi à l'installation)
  remove [nom]          supprimer un appareil
  disable [nom]         couper l'accès d'un appareil sans le supprimer
  enable [nom]          rétablir l'accès d'un appareil
  rename [nom] [nouveau] renommer un appareil (rien à changer sur l'appareil)
  list                  appareils et état des connexions
  qr [nom]              réafficher le QR code / exporter la config d'un appareil
  wake [nom]            réveiller une machine de la maison (Wake-on-LAN) ;
                        sans nom : les machines réveillables et leur état
  check                 diagnostic complet
  box                   rappel : comment configurer la box
  upnp [on|off]         ouverture du port : automatique (UPnP) ou à la main
  endpoint [adresse]    changer l'adresse publique (IP, nom de domaine, DuckDNS)
  backup                sauvegarder la configuration (clés comprises)
  restore <fichier>     restaurer une sauvegarde (ex. sur une nouvelle carte SD)
  web [off|password|port N]
                        interface web d'administration (navigateur, réseau local et VPN)
  web lecture-seule [off]
                        second mot de passe qui permet de regarder, pas de modifier
  web cle-reveil [--choisir|off]
                        clé du raccourci de réveil sur le téléphone (VPN requis) :
                        générée, choisie (--choisir) ou supprimée (off)

  ${BOLD}Accès : qui peut joindre quoi${RESET}
  group list            groupes d'appareils et leur contenu
  group add <nom> [--libelle="..."]
                        créer un groupe (ex. « invites », « confiance »)
  group rm <nom>        supprimer un groupe
  group join <appareil> <groupe>
  group leave <appareil> <groupe>
  group set <appareil> <g1,g2,...>
                        fixer la liste des groupes d'un appareil (vide = aucun)
  resource list         appareils de la maison déclarés (NAS, Home Assistant…)
  resource add <nom> <ip|réseau> [--libelle="..."] [--mac=aa:bb:cc:dd:ee:ff]
                        déclarer une machine, changer son adresse, ou lui donner
                        une MAC pour le réveil à distance (Wake-on-LAN)
  resource rm <nom>
  access show           ce que chaque groupe peut joindre
  access list           les règles, une par une
  access allow <groupe> <destination> [--proto=] [--ports=] [--sens=] [--libelle=]
                        autoriser un accès. Destinations : internet, maison, pi,
                        res:<ressource>, grp:<groupe>
  access set <id> [--dest=] [--proto=] [--ports=] [--sens=] [--libelle=]
                        modifier une règle sans la ressaisir (seul ce qui est
                        donné change ; --ports= vide remet tous les ports)
  access rm <id>        supprimer une règle
  access check          vérifier la cohérence du fichier d'accès
  access plan           essai à blanc : les règles qui seraient posées
  access on             activer le filtrage (annulation automatique en 2 minutes)
  access confirm        confirmer après activation, sinon tout revient en arrière
  access off            désactiver le filtrage (groupes et règles conservés)
  update                mettre à jour wg-pi depuis le dépôt GitHub
  reboot                redémarrer le Pi (certaines mises à jour système l'exigent)
  fw-sync               régénérer les règles du pare-feu après une mise à jour
                        (le diagnostic vous le dit s'il en a besoin)
  uninstall             tout désinstaller
  help | version

Option générale :
  --yes                 sans questions : réponses par défaut pour l'installation,
                        confirmation automatique pour remove et uninstall

Options d'installation :
  --endpoint <adresse>  IP publique ou nom de domaine à utiliser
  --port <port>         port UDP (par défaut 51820)
  --client <nom>        nom du premier appareil (par défaut « telephone »)

Journal : $LOG_FILE
Projet  : $WGPI_REPO
EOF
}

main() {
  # Copie temporaire lancée par l'amorçage plus bas : supprimée en sortant
  if [[ -n ${WGPI_BOOTSTRAP:-} && $WGPI_BOOTSTRAP == "$WGPI_SELF" ]]; then
    trap 'rm -f -- "$WGPI_BOOTSTRAP"' EXIT
  fi
  local -a orig=("$@") args=()
  local a
  for a in "$@"; do
    case $a in
      -y|--yes|--auto) AUTO=1 ;;
      *) args+=("$a") ;;
    esac
  done
  set -- "${args[@]+"${args[@]}"}"
  local cmd=${1:-}
  (( $# )) && shift

  case $cmd in
    help|-h|--help|aide) usage; return 0 ;;
    version|-v|--version) echo "wg-pi $WGPI_VERSION — $WGPI_REPO"; return 0 ;;
  esac
  require_root "${orig[@]+"${orig[@]}"}"
  # Arrivé par un pipe (curl … | sudo bash) : le lien « main » de GitHub peut servir une version
  # en cache. On relance d'abord la toute dernière version, téléchargée par commit, pour que ce
  # soit elle qui installe (et pas seulement elle qui soit copiée à la fin).
  local boot
  if [[ -z $(self_path) && $WGPI_URL == "$WGPI_DEFAULT_URL" && -z ${WGPI_BOOTSTRAP:-} ]] &&
     command -v curl >/dev/null 2>&1 && download_script boot; then
    WGPI_BOOTSTRAP=$boot exec bash "$boot" "${orig[@]+"${orig[@]}"}"
  fi
  init_input
  touch "$LOG_FILE" 2>/dev/null
  trap 'printf "\n"; fail "Interrompu."; exit 130' INT

  case $cmd in
    "")
      if is_installed; then
        if interactive; then cmd_menu; else usage; fi
      else
        cmd_install
      fi ;;
    menu)                    cmd_menu ;;
    install)                 cmd_install "$@" ;;
    add|ajouter)             cmd_add "$@" ;;
    remove|rm|del|supprimer) cmd_remove "$@" ;;
    list|ls|liste|status)    cmd_list ;;
    qr|show)                 cmd_qr "$@" ;;
    check|doctor|diagnostic) cmd_check ;;
    box)                     cmd_box ;;
    upnp)                    cmd_upnp "$@" ;;
    endpoint)                cmd_endpoint "$@" ;;
    backup|sauvegarde)       cmd_backup ;;
    restore)                 cmd_restore "$@" ;;
    update|mise-a-jour)      cmd_update ;;
    disable|desactiver)      cmd_set_state off "$@" ;;
    enable|activer)          cmd_set_state on "$@" ;;
    rename|renommer)         cmd_rename "$@" ;;
    group|groupe)            cmd_group "$@" ;;
    resource|ressource)      cmd_resource "$@" ;;
    access|acces)            cmd_access "$@" ;;
    wake|reveiller)          cmd_wake "$@" ;;
    web)                     cmd_web "$@" ;;
    web-serve)               cmd_web_serve ;;
    json)                    cmd_json ;;
    sys-json)                cmd_sys_json "$@" ;;
    sys-local)               cmd_sys_local ;;
    reboot|redemarrer)       cmd_reboot "$@" ;;
    update-check)            cmd_update_check ;;
    maj-auto)                cmd_maj_auto "$@" ;;
    fw-sync)                 cmd_fw_sync ;;
    access-apply)            cmd_access_apply "$@" ;;
    access-rollback)         cmd_access_rollback ;;
    uninstall|desinstaller)  cmd_uninstall ;;
    ddns-update)             cmd_ddns_update ;;
    upnp-refresh)            cmd_upnp_refresh ;;
    *) fail "Commande inconnue : $cmd"; echo; usage; return 1 ;;
  esac
}

main "$@"
