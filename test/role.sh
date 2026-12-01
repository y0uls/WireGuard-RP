#!/usr/bin/env bash
# Tests du rôle lecture seule : stockage du second mot de passe, calcul du rôle, et
# emplacement des gardes.
#
# Le calcul de rôle est testé pour de vrai : le panneau Python lit son fichier de
# configuration depuis WGPI_WEB_CONF, donc il suffit de rediriger cette variable.
#
# Ce fichier ne contient volontairement aucun backslash.
#
# Usage : ./role.sh [chemin/vers/wg-pi.sh]
set -uo pipefail
cd "$(dirname "$0")"
SCRIPT=${1:-../wg-pi.sh}
[[ -f $SCRIPT ]] || { echo "Script introuvable : $SCRIPT" >&2; exit 2; }

TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
SRC=$TMP/wgpi.sh
mkdir -p "$TMP/etc"

sed -e "s|^readonly STATE_DIR=.*|readonly STATE_DIR='$TMP/etc'|" \
    -e "s|^readonly LOG_FILE=.*|readonly LOG_FILE='$TMP/log'|" \
    -e "s|^readonly LOCK_FILE=.*|readonly LOCK_FILE='$TMP/lock'|" \
    "$SCRIPT" > "$TMP/full.sh"
# Le marqueur de redirection est verifie comme dans cli-access.sh : un « sed » qui ne mord
# plus ferait ecrire le test dans le VRAI /etc/wg-pi, ou prendre le verrou dans /run (non
# accessible en ecriture sans privileges, comme dans la CI).
for marqueur in "STATE_DIR='$TMP/etc'" "LOG_FILE='$TMP/log'" "LOCK_FILE='$TMP/lock'"; do
  grep -q "$marqueur" "$TMP/full.sh" || { echo "Redirection manquante : $marqueur" >&2; exit 2; }
done
head -n -1 "$TMP/full.sh" > "$SRC"

pass=0 fail=0
ok() { echo "  OK   $1"; pass=$((pass + 1)); }
ko() { echo "  KO   $1"; fail=$((fail + 1)); }
eq() {
  if [[ $2 == "$3" ]]; then ok "$1"; else ko "$1"; echo "       obtenu  : [$2]"; echo "       attendu : [$3]"; fi
}

CONF=$TMP/etc/web.conf

echo "-- stockage dans web.conf"
( source "$SRC"; web_conf_set port 51821 )
( source "$SRC"; web_conf_set password "pbkdf2_sha256,admin" )
eq "lecture d une cle" "$(source "$SRC"; web_conf_get port)" "51821"
( source "$SRC"; web_conf_set password_ro "pbkdf2_sha256,ro" )
eq "trois cles presentes" "$(grep -c '=' "$CONF")" "3"
( source "$SRC"; web_conf_del password_ro )
eq "la cle supprimee a disparu" "$(source "$SRC"; web_conf_get password_ro)" ""
eq "les autres cles sont intactes" "$(source "$SRC"; web_conf_get port)" "51821"
eq "droits 600 conserves" "$(stat -c '%a' "$CONF")" "600"
( source "$SRC"; web_conf_del inexistante )
eq "supprimer une cle absente est sans effet" "$(grep -c '=' "$CONF")" "2"

echo "-- verification d un mot de passe contre une empreinte"
ADMIN=$(printf '%s' "motdepasse-admin" | ( source "$SRC"; web_hash_password ))
case $ADMIN in pbkdf2_sha256*) ok "empreinte produite" ;; *) ko "empreinte invalide : $ADMIN" ;; esac
if printf '%s' "motdepasse-admin" | ( source "$SRC"; web_password_matches "$ADMIN" ); then
  ok "le bon mot de passe correspond"
else
  ko "le bon mot de passe ne correspond pas"
fi
if printf '%s' "autre-chose" | ( source "$SRC"; web_password_matches "$ADMIN" ) 2>/dev/null; then
  ko "un mauvais mot de passe correspond"
else
  ok "un mauvais mot de passe ne correspond pas"
fi
if printf '%s' "x" | ( source "$SRC"; web_password_matches "" ) 2>/dev/null; then
  ko "une empreinte vide correspond"
else
  ok "une empreinte vide ne correspond jamais"
fi
if printf '%s' "x" | ( source "$SRC"; web_password_matches "n-importe-quoi" ) 2>/dev/null; then
  ko "une empreinte illisible correspond"
else
  ok "une empreinte illisible ne correspond jamais"
fi

echo "-- calcul du role par le panneau"
RO=$(printf '%s' "motdepasse-consultation" | ( source "$SRC"; web_hash_password ))
{
  echo "enabled=1"
  echo "port=51821"
  echo "password=$ADMIN"
  echo "password_ro=$RO"
} > "$CONF"

( source "$SRC"; web_app_source ) > "$TMP/app.py" 2>/dev/null || { ko "extraction du panneau impossible"; }
role() {
  WGPI_WEB_CONF="$CONF" python3 -c "
import sys
sys.path.insert(0, '$TMP')
import app
r = app.check_password_role(sys.argv[1])
print('' if r is None else r, end='')
" "$1" 2>/dev/null
}
eq "mot de passe administrateur" "$(role motdepasse-admin)" "admin"
eq "mot de passe de consultation" "$(role motdepasse-consultation)" "lecture"
eq "mot de passe inconnu" "$(role nimportequoi)" ""
eq "mot de passe vide" "$(role '')" ""

# Compatibilite : check_password doit continuer de rendre un booleen pour les deux roles.
boolean() {
  WGPI_WEB_CONF="$CONF" python3 -c "
import sys
sys.path.insert(0, '$TMP')
import app
print('oui' if app.check_password(sys.argv[1]) else 'non', end='')
" "$1" 2>/dev/null
}
eq "check_password accepte l administrateur" "$(boolean motdepasse-admin)" "oui"
eq "check_password accepte la consultation" "$(boolean motdepasse-consultation)" "oui"
eq "check_password refuse le reste" "$(boolean autre)" "non"

# Sans second mot de passe, rien ne change pour les installations existantes.
grep -v '^password_ro=' "$CONF" > "$TMP/c2" && mv "$TMP/c2" "$CONF"
eq "sans compte de consultation : admin inchange" "$(role motdepasse-admin)" "admin"
eq "sans compte de consultation : l ancien mot de passe de consultation est refuse" "$(role motdepasse-consultation)" ""

echo "-- emplacement des gardes dans le source"
# Ces assertions sont structurelles : elles vérifient qu'il existe UN SEUL point
# d'application pour les mutations, et qu'il est au bon endroit. C'est l'invariant qui
# compte — une vérification par route finirait par en oublier une.
APP=$TMP/app.py
lineno() { grep -n -- "$1" "$APP" | head -n1 | cut -d: -f1; }
L_CSRF=$(lineno 'Jeton de sécurité invalide')
L_ROLE=$(lineno 'Compte de consultation : modification impossible')
L_BODY=$(lineno 'body = json.loads(raw) if raw else {}')
if [[ -n $L_CSRF && -n $L_ROLE && -n $L_BODY ]] && (( L_CSRF < L_ROLE && L_ROLE < L_BODY )); then
  ok "la garde de rôle est après le contrôle CSRF et avant la lecture du corps"
else
  ko "garde de rôle mal placée (csrf $L_CSRF, role $L_ROLE, corps $L_BODY)"
fi
eq "une seule garde de mutation" "$(grep -c 'Compte de consultation : modification impossible' "$APP")" "1"
# Le compte de consultation garde la déconnexion et gagne le réveil : une liste blanche
# EXACTE, testée en correspondance complète (python.sh vérifie ce qu elle laisse passer).
if grep -q 'if sess.get("role") != "admin" and not permis_en_lecture(path):' "$APP"; then
  ok "le garde unique consulte la liste blanche de la consultation"
else
  ko "le garde de rôle ne passe pas par permis_en_lecture(path)"
fi
if grep -q 'LECTURE_PERMIS.fullmatch(' "$APP"; then
  ok "la liste blanche est testée en correspondance complète"
else
  ko "LECTURE_PERMIS n est pas testé en fullmatch : un sous-chemin passerait"
fi
# Toute route posée sous /api/reveil/ serait permise au compte de consultation : il n y en a
# aucune de fixe, la gestion de la clé vit sous /api/cle-reveil/.
eq "aucune route fixe sous /api/reveil/" "$(grep -cE '"/api/reveil/[a-z]' "$APP")" "0"

# Le .conf et le QR code contiennent la cle privee de l appareil : ce sont les deux seuls
# GET a proteger. /api/state, lui, convient aux deux roles.
L_DEV=$(lineno 'cette configuration contient une clé privée')
L_GROUPS=$(lineno 'name, kind = m.groups()')
if [[ -n $L_DEV && -n $L_GROUPS ]] && (( L_DEV < L_GROUPS )); then
  ok "le .conf et le QR code sont refusés avant tout traitement"
else
  ko "garde des téléchargements mal placée (garde $L_DEV, traitement $L_GROUPS)"
fi
if grep -A3 'if path == "/api/state"' "$APP" | grep -q 'Compte de consultation'; then
  ko "/api/state est refusé à la consultation : le panneau serait vide"
else
  ok "/api/state reste accessible aux deux rôles"
fi

# Une session sans role explicite ne doit pas donner les pleins pouvoirs.
if grep -q 's.get("role", "lecture")' "$APP"; then
  ok "une session sans rôle retombe sur « lecture », pas « admin »"
else
  ko "une session sans rôle pourrait valoir « admin »"
fi

# Et l empreinte de consultation n est calculee que dans le chemin d echec : PBKDF2 a
# 200 000 tours coute environ une seconde sur un Pi en ARMv6, en calculer deux
# systematiquement doublerait le temps de connexion pour tout le monde.
if grep -A2 'if _verify(conf.get("password", ""), password):' "$APP" | grep -q 'return "admin"'; then
  ok "l empreinte administrateur est testée en premier et sort aussitôt"
else
  ko "l ordre de vérification des empreintes n est pas celui attendu"
fi

echo "-- clé de réveil"
# Un faux « ufw » en tete du PATH : « status » le dit actif, tout autre appel est note dans
# UFWLOG. Le vrai pare-feu de la machine n est jamais touche.
FAUX=$TMP/faux UFWLOG=$TMP/ufw.log
mkdir -p "$FAUX"
: > "$UFWLOG"
export UFWLOG
{ echo '#!/bin/sh'
  echo 'if [ "$1" = status ]; then echo "Status: active"; exit 0; fi'
  echo 'echo "$*" >> "$UFWLOG"'
} > "$FAUX/ufw"
chmod +x "$FAUX/ufw"
{ echo "password=$ADMIN"; echo "password_ro=$RO"; echo "port=443"; } > "$CONF"
chmod 600 "$CONF"
# WG_IF vaut deja wg0 et est en lecture seule : l affecter arreterait le sous-shell.
reveil()   { ( source "$SRC"; TTY=""; AUTO=1; WG_NET4=10.8.0; PATH=$FAUX:$PATH; "$@" ); }
cle()      { reveil web_cle_reveil "$@" 2>/dev/null; }
cleok()    { if reveil web_cle_reveil "$@" >/dev/null 2>&1; then echo oui; else echo non; fi; }
clecode()  { reveil web_cle_reveil "$@" >/dev/null 2>&1; echo $?; }
egale()    { if reveil web_egale_cle_reveil 2>/dev/null; then echo oui; else echo non; fi; }
champ()    { printf '%s' "$1" | python3 -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$2" 2>/dev/null; }
cle_off()  { reveil web_cle_reveil_off >/dev/null 2>&1; }
choisir_port_avec_panneau() {
  reveil web_conf_set port "$1"
  reveil web_porte_choisir 2>/dev/null
  reveil web_conf_set port 443
}
run_web_set_port() { reveil web_set_port "$1" 2>&1; }
# Le panneau (Python) reconnait-il la cle $1 contre l empreinte $2 ecrite par le CLI (bash) ?
panneau_reconnait() {
  python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import app; print(app.cle_reveil_valide(sys.argv[2], sys.argv[3]))' "$TMP" "$1" "$2" 2>/dev/null
}
wake_key() { sed -n 's/^wake_key=//p' "$CONF"; }

J=$(cle --json)
eq "la cle generee fait 32 caracteres minuscules ou chiffres" "$(champ "$J" cle | grep -cE '^[a-z0-9]{32}$')" "1"
eq "elle est reconnue (empreinte rapide)" "$(printf '%s' "$(champ "$J" cle)" | egale)" oui
eq "le panneau reconnait la cle generee par le CLI" "$(panneau_reconnait "$(champ "$J" cle)" "$(wake_key)")" "True"
eq "et refuse une autre cle" "$(panneau_reconnait "$(champ "$J" cle)x" "$(wake_key)")" "False"
eq "le port par defaut est 51822" "$(champ "$J" port)" "51822"
eq "l adresse est celle du Pi dans le VPN" "$(champ "$J" adresse)" "10.8.0.1"
eq "UFW autorise le VPN seulement" "$(grep -c 'allow in on wg0 from 10.8.0.0/24 to 10.8.0.1 port 51822 proto tcp' "$UFWLOG")" "1"
# 51822 parait occupe pour ce second appel (la porte du panneau en marche y ecoute) : seul
# porte_reveil peut alors redonner 51822 ; un nouveau choix donnerait 51823 et casserait
# tous les raccourcis deja recopies dans les telephones.
eq "regenerer garde le port" "$(champ "$( ( source "$SRC"; TTY=""; AUTO=1; WG_NET4=10.8.0; PATH=$FAUX:$PATH; tcp_port_in_use() { [[ $1 == 51822 ]]; }; web_cle_reveil --json ) 2>/dev/null)" port)" "51822"
AVANT=$(sed -n 's/^wake_key=//p' "$CONF")
eq "une entree vide echoue" "$(printf '' | cleok --choisir --json)" non
eq "sans generer de cle a la place" "$(sed -n 's/^wake_key=//p' "$CONF")" "$AVANT"
eq "une cle choisie trop courte est refusee" "$(printf 'court' | cleok --choisir --json)" non
# ASCII imprimable sans espace seulement : la porte refuse une cle avec une espace, et
# http.server lit les en-tetes en latin-1. Assez longues, ces cles ne tombent que sur ce controle.
eq "une cle avec une espace est refusee (code 1, pas 3)" "$(printf 'ma cle de reveil 2026' | clecode --choisir --json)" "1"
eq "sans toucher a la cle enregistree" "$(sed -n 's/^wake_key=//p' "$CONF")" "$AVANT"
eq "une cle accentuee est refusee (code 1, pas 3)" "$(printf 'clé-de-réveil-2026' | clecode --choisir --json)" "1"
eq "sans toucher a la cle enregistree non plus" "$(sed -n 's/^wake_key=//p' "$CONF")" "$AVANT"
eq "le mot de passe admin est refuse avec le code 3" "$(printf 'motdepasse-admin' | clecode --choisir --json)" "3"
eq "celui de consultation aussi" "$(printf 'motdepasse-consultation' | clecode --choisir --json)" "3"
eq "une cle choisie est acceptee" "$(printf 'ma-cle-de-reveil-2026' | cleok --choisir --json)" oui
eq "et stockee en PBKDF2" "$(sed -n 's/^wake_key=//p' "$CONF" | cut -c1-14)" 'pbkdf2_sha256$'
eq "la cle choisie est reconnue" "$(printf 'ma-cle-de-reveil-2026' | egale)" oui
eq "le panneau reconnait la cle choisie par le CLI" "$(panneau_reconnait ma-cle-de-reveil-2026 "$(wake_key)")" "True"
eq "un mot de passe egal a la cle est refuse" "$(printf '%s' ma-cle-de-reveil-2026 > "$TMP/saisie"; echo >> "$TMP/saisie"; printf '%s' ma-cle-de-reveil-2026 >> "$TMP/saisie"; echo >> "$TMP/saisie"; if ( source "$SRC"; TTY="$TMP/saisie"; AUTO=0; web_set_password ) >/dev/null 2>&1; then echo oui; else echo non; fi)" non
eq "une ecriture ratee est signalee" "$(if ( source "$SRC"; atomic_write() { return 1; }; web_conf_set x 1 ) 2>/dev/null; then echo oui; else echo non; fi)" non
eq "le port du panneau est saute" "$(choisir_port_avec_panneau 51822)" "51823"
eq "le port de la porte est refuse au panneau" "$(run_web_set_port 51822 | grep -c 'réveil par raccourci')" "1"
# Un port recopie a la main avec un zero en tete : valid_port l accepte (5182), mais
# « "port":05182 » n est pas du JSON. Le CLI rend, et enregistre, le nombre.
reveil web_conf_set porte_reveil 05182
# Sans ecriture ni redemarrage possibles (web_conf_set et web_start neutralises) : si le refus
# regressait, le test ne toucherait pas au panneau d un Pi en service.
eq "ce port reste refuse au panneau, en 5182" "$( ( source "$SRC"; TTY=""; AUTO=1; WG_NET4=10.8.0; PATH=$FAUX:$PATH; web_conf_set() { return 0; }; web_start() { return 1; }; web_set_port 5182 ) 2>&1 | grep -c 'réveil par raccourci')" "1"
eq "un port 05182 ecrit a la main donne un entier JSON" "$(champ "$(cle --json)" port)" "5182"
eq "et web.conf est remis au propre" "$(sed -n 's/^porte_reveil=//p' "$CONF")" "5182"
reveil web_conf_set porte_reveil 51822
eq "off retire la cle" "$(cle_off; sed -n 's/^wake_key=//p' "$CONF")" ""
eq "off retire le port" "$(sed -n 's/^porte_reveil=//p' "$CONF")" ""
eq "off retire l autorisation UFW" "$(grep -c 'delete allow in on wg0 from 10.8.0.0/24 to 10.8.0.1 port 51822' "$UFWLOG")" "1"
eq "les droits 600 sont conserves" "$(stat -c '%a' "$CONF")" "600"

echo
echo "  $pass réussi(s), $fail échoué(s)"
(( fail == 0 ))
