#!/usr/bin/env bash
# Mise à jour de bout en bout vers la version du réveil à distance : on installe la version
# publiée, on active le panneau (port 443), on occupe le port par défaut de la porte du
# réveil (51822), puis on met à jour vers la version de travail. La porte doit prendre le
# port suivant, répondre, et le panneau rester sur 443.
#
# À lancer DANS un conteneur Debian avec systemd et NET_ADMIN, sur un système vierge
# (mêmes prérequis qu'e2e-migration.sh). Depuis Windows, voir test/e2e-lancer.md.
#
# Usage : ./e2e-reveil-maj.sh <wg-pi.sh publié> <wg-pi.sh de travail>
set -uo pipefail
V0=${1:?usage : e2e-reveil-maj.sh <wg-pi.sh publié> <wg-pi.sh de travail>}
V1=${2:?usage : e2e-reveil-maj.sh <wg-pi.sh publié> <wg-pi.sh de travail>}
[[ -f $V0 && -f $V1 ]] || { echo "Script introuvable" >&2; exit 2; }

pass=0 fail=0
ok() { echo "  OK   $1"; pass=$((pass + 1)); }
ko() { echo "  KO   $1"; fail=$((fail + 1)); }
eq() {
  if [[ $2 == "$3" ]]; then ok "$1"; else ko "$1"; echo "       obtenu  : [$2]"; echo "       attendu : [$3]"; fi
}

A=/root/v-publiee.sh B=/root/v-travail.sh
tr -d '\r' < "$V0" > "$A" && chmod +x "$A"
tr -d '\r' < "$V1" > "$B" && chmod +x "$B"

attendre_panneau() {
  local i=0
  while (( i < 40 )); do
    [[ $(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://127.0.0.1:$1/login" 2>/dev/null) == 200 ]] && return 0
    sleep 0.5
    i=$(( i + 1 ))
  done
  return 1
}
# Un vrai appareil du VPN, comme dans e2e.sh. Une requête partie du Pi lui-même vers
# 10.8.0.1 sort par lo, et la règle MASQUERADE du VPN (« -s 10.8.0.0/24 ! -o wg0 ») lui
# donne l'adresse d'eth0 : la porte la refuserait comme une source hors du VPN. L'appareil
# « telephone » vit donc dans son propre espace réseau et passe par un vrai tunnel.
client_vpn() {
  local conf=/etc/wg-pi/clients/telephone.conf
  ip netns del wgpi-tel 2>/dev/null
  ip link del wgpi-tel0 2>/dev/null
  ip netns add wgpi-tel &&
  ip link add wgpi-tel0 type veth peer name wgpi-tel1 netns wgpi-tel &&
  ip addr add 192.0.2.1/30 dev wgpi-tel0 && ip link set wgpi-tel0 up &&
  ip -n wgpi-tel addr add 192.0.2.2/30 dev wgpi-tel1 && ip -n wgpi-tel link set wgpi-tel1 up &&
  ip -n wgpi-tel link set lo up &&
  ip -n wgpi-tel link add wgtel type wireguard &&
  ip netns exec wgpi-tel wg set wgtel private-key <(sed -n 's/^PrivateKey = //p' "$conf") \
    peer "$(wg show wg0 public-key)" preshared-key <(sed -n 's/^PresharedKey = //p' "$conf") \
    endpoint "192.0.2.1:$(wg show wg0 listen-port)" allowed-ips 10.8.0.0/24 &&
  ip -n wgpi-tel addr add "$(sed -n 's/^Address = \([0-9.]*\)\/.*/\1/p' "$conf")/32" dev wgtel &&
  ip -n wgpi-tel link set wgtel up &&
  ip -n wgpi-tel route add 10.8.0.0/24 dev wgtel
}
# « <statut HTTP> <code de sortie de curl> », depuis l'appareil du VPN : un 000 ne se lit
# qu'avec le code de curl.
porte() {
  local code rc
  code=$(ip netns exec wgpi-tel curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" 2>/dev/null)
  rc=$?
  echo "$code $rc"
}

OCCUPANT=""
nettoyer() {
  [[ -n $OCCUPANT ]] && kill "$OCCUPANT" 2>/dev/null
  ip netns del wgpi-tel 2>/dev/null
}
trap nettoyer EXIT

echo "-- installation de la version publiee"
VER_PUB=$(grep -m1 '^readonly WGPI_VERSION=' "$A" | cut -d'"' -f2)
VER_TRA=$(grep -m1 '^readonly WGPI_VERSION=' "$B" | cut -d'"' -f2)
eq "la version publiee ne connait pas le reveil" "$(grep -c '^cmd_wake() {' "$A")" "0"
eq "la version de travail le connait" "$(grep -c '^cmd_wake() {' "$B")" "1"
if timeout 900 bash "$A" install --yes --endpoint 203.0.113.10 --client telephone >/tmp/rm-install.log 2>&1; then
  ok "la version publiee ($VER_PUB) s installe"
else
  ko "l installation de la version publiee a echoue"; tail -15 /tmp/rm-install.log; exit 1
fi
eq "le service tourne" "$(systemctl is-active wg-quick@wg0)" "active"
wg-pi web --yes >/tmp/rm-web.log 2>&1
eq "le panneau est actif" "$(systemctl is-active wg-pi-web)" "active"
eq "le panneau a pris le port 443" "$(sed -n 's/^port=//p' /etc/wg-pi/web.conf)" "443"
if attendre_panneau 443; then ok "le panneau repond sur 443"; else ko "le panneau ne repond pas sur 443"; fi

echo "-- le port par defaut de la porte est deja pris"
python3 -m http.server 51822 >/dev/null 2>&1 &
OCCUPANT=$!
i=0
until ss -Hltn 'sport = :51822' 2>/dev/null | grep -q . || (( i >= 20 )); do sleep 0.5; i=$(( i + 1 )); done
eq "51822 est occupe par un autre programme" "$(ss -Hltnp 'sport = :51822' 2>/dev/null | grep -c "pid=$OCCUPANT,")" "1"

echo "-- mise a jour vers la version de travail"
if WGPI_URL="file://$B" timeout 600 wg-pi update >/tmp/rm-update.log 2>&1; then
  ok "la mise a jour se termine sans erreur"
else
  ko "la mise a jour a echoue"; tail -10 /tmp/rm-update.log
fi
eq "le binaire est la version de travail ($VER_TRA)" \
   "$(grep -m1 '^readonly WGPI_VERSION=' /usr/local/sbin/wg-pi | cut -d'"' -f2)" "$VER_TRA"
eq "le panneau tourne toujours" "$(systemctl is-active wg-pi-web)" "active"
if attendre_panneau 443; then ok "le panneau repond toujours sur 443"; else ko "le panneau ne repond plus sur 443"; fi
# Sans clé, rien de nouveau n'écoute : la mise à jour n'ouvre aucune porte toute seule.
eq "aucune porte avant la creation de la cle" "$(grep -cE '^(wake_key|porte_reveil)=' /etc/wg-pi/web.conf)" "0"

echo "-- cle de reveil sur l installation mise a jour"
CLEJSON=$(wg-pi web cle-reveil --json 2>/dev/null)
json_de() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1" <<<"$CLEJSON" 2>/dev/null; }
CLE=$(json_de cle) PORTE=$(json_de port)
eq "--json ne sort que du JSON" "$(python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)))' <<<"$CLEJSON" 2>/dev/null)" "['adresse', 'cle', 'port']"
eq "51822 etant pris, la porte prend 51823" "$PORTE" "51823"
eq "le port est enregistre" "$(sed -n 's/^porte_reveil=//p' /etc/wg-pi/web.conf)" "51823"
URL="http://10.8.0.1:$PORTE/api/v1/reveil/inconnue"
if client_vpn; then ok "un appareil du VPN est monte (vrai tunnel WireGuard)"; else ko "l appareil du VPN ne se monte pas"; fi
i=0
until [[ $(porte "$URL") == "405 0" ]] || (( i >= 30 )); do sleep 0.5; i=$(( i + 1 )); done
eq "la porte repond dans les 15 s (GET : 405)" "$(porte "$URL")" "405 0"
# La bonne clé passe le contrôle : seule la ressource manque.
eq "la cle est reconnue (ressource inconnue : 404)" "$(porte -X POST -H "Authorization: Bearer $CLE" "$URL")" "404 0"
eq "une mauvaise cle est refusee (401)" "$(porte -X POST -H 'Authorization: Bearer mauvaise-cle-de-reveil' "$URL")" "401 0"
eq "la porte ecoute sur l adresse du Pi dans le VPN" \
   "$(ss -Hltn "sport = :$PORTE" 2>/dev/null | awk '{ print $4 }')" "10.8.0.1:$PORTE"
eq "le panneau est reste sur 443" "$(sed -n 's/^port=//p' /etc/wg-pi/web.conf)" "443"
eq "le panneau repond toujours sur 443" "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 https://127.0.0.1:443/login)" "200"
eq "l autre programme garde son port" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:51822/)" "200"

echo
echo "  $pass réussi(s), $fail échoué(s)"
(( fail == 0 ))
