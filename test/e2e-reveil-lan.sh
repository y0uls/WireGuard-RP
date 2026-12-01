#!/usr/bin/env bash
# Réveil à distance de bout en bout, vu du réseau de la maison. À lancer DEPUIS L'HÔTE
# (Git Bash ou Linux), pas dans un conteneur : il démarre un second conteneur,
# wgpi-e2e-lan, sur le même réseau Docker que le conteneur de test wgpi-e2e-run — le Pi.
# Ce second conteneur joue une machine de la maison :
#   1. il écoute en UDP sur le port 9 et doit recevoir le paquet magique (102 octets, la
#      bonne MAC) envoyé par « wg-pi wake » — le seul test du VRAI envoi sur la carte ;
#   2. avec une route vers le VPN par le Pi, il doit être refusé par la porte du raccourci :
#      connexion acceptée puis fermée sans un octet (curl : 52).
# Le conteneur wgpi-e2e-lan est supprimé en sortant, même en cas d'échec.
#
# Prérequis : wgpi-e2e-run démarré et wg-pi installé dedans (après e2e.sh ou
# e2e-reveil-maj.sh). Voir test/e2e-lancer.md.
#
# Usage : bash test/e2e-reveil-lan.sh
set -uo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash : ne pas réécrire /tmp/… en chemin Windows

PI=wgpi-e2e-run LAN=wgpi-e2e-lan IMAGE=${WGPI_E2E_IMAGE:-wgpi-e2e}
MAC=02:00:00:00:00:01

pass=0 fail=0
ok() { echo "  OK   $1"; pass=$((pass + 1)); }
ko() { echo "  KO   $1"; fail=$((fail + 1)); }
eq() {
  if [[ $2 == "$3" ]]; then ok "$1"; else ko "$1"; echo "       obtenu  : [$2]"; echo "       attendu : [$3]"; fi
}
ge() { if [[ ${2:-0} -ge ${3:-0} ]]; then ok "$1"; else ko "$1 (obtenu $2, attendu au moins $3)"; fi; }

pi()  { docker exec "$PI" bash -c "$1"; }
lan() { docker exec "$LAN" bash -c "$1"; }
nettoyer() { docker rm -f "$LAN" >/dev/null 2>&1; }
trap nettoyer EXIT

echo "-- prerequis"
if [[ $(docker inspect -f '{{.State.Running}}' "$PI" 2>/dev/null) == true ]]; then
  ok "le conteneur $PI tourne"
else
  ko "le conteneur $PI ne tourne pas : voir test/e2e-lancer.md"; exit 1
fi
if pi 'command -v wg-pi >/dev/null'; then
  ok "wg-pi est installe dans $PI"
else
  ko "wg-pi n est pas installe dans $PI : lancez d abord e2e.sh ou e2e-reveil-maj.sh"; exit 1
fi
RESEAU=$(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$PI" | awk '{ print $1 }')
PI_IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$RESEAU\").IPAddress}}" "$PI")
eq "le Pi a une adresse sur le reseau $RESEAU" "$([[ $PI_IP =~ ^[0-9.]+$ ]] && echo oui || echo non)" "oui"

echo "-- une machine de la maison, a l ecoute sur le port 9"
nettoyer
if docker run -d --name "$LAN" --network "$RESEAU" --cap-add NET_ADMIN "$IMAGE" sleep infinity >/dev/null; then
  ok "le conteneur $LAN demarre sur $RESEAU"
else
  ko "le conteneur $LAN ne demarre pas"; exit 1
fi
LAN_IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$RESEAU\").IPAddress}}" "$LAN")
# Une ligne par paquet reçu : « <octets> <contenu en hexadécimal> <source> ».
docker exec -d "$LAN" python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 9))
while True:
    data, src = s.recvfrom(4096)
    with open("/tmp/recu", "a") as f:
        f.write("%d %s %s\n" % (len(data), data.hex(), src[0]))
'
i=0
until lan "ss -Hlun 'sport = :9' | grep -q ." || (( i >= 20 )); do sleep 0.5; i=$(( i + 1 )); done
eq "l ecouteur UDP est en place sur :9" "$(lan "ss -Hlun 'sport = :9' | wc -l")" "1"

echo "-- la ressource a reveiller"
# Une adresse du réseau où personne ne répond : ni le Pi, ni la machine de la maison, ni
# la passerelle. Le paquet part en diffusion : l'adresse ne compte pas pour l'envoi, mais
# figer la MAC fausse sur une adresse occupée détournerait son trafic.
GW=$(pi 'source <(head -n -1 /usr/local/sbin/wg-pi); load_settings; echo "$LAN_GW"')
LIBRE=""
for n in 250 251 252 253 254; do
  c="${PI_IP%.*}.$n"
  [[ $c == "$PI_IP" || $c == "$LAN_IP" || $c == "$GW" ]] && continue
  pi "ip neigh show $c | grep -q 'lladdr $MAC PERMANENT'" && { LIBRE=$c; break; }
  pi "ping -c1 -W1 $c >/dev/null 2>&1" && continue
  LIBRE=$c
  break
done
eq "une adresse libre est trouvee" "$([[ -n $LIBRE ]] && echo oui || echo non)" "oui"
pi "wg-pi resource add pcreveil $LIBRE --mac=$MAC" >/dev/null 2>&1
eq "la ressource pcreveil est reveillable" "$(pi "grep -c '^RES|pcreveil|.*|$LIBRE|$MAC\$' /etc/wg-pi/access.conf")" "1"

echo "-- wg-pi wake : le vrai envoi, sur la vraie carte"
SORTIE=$(pi 'wg-pi wake pcreveil' 2>&1)
eq "wg-pi wake reussit" "$?" "0"
eq "et annonce un paquet envoye" "$(grep -c 'Paquet de réveil envoyé' <<<"$SORTIE")" "1"
ATTENDU="ffffffffffff$(for _ in $(seq 16); do printf '%s' "${MAC//:/}"; done)"
i=0
until [[ -n $(lan 'cat /tmp/recu 2>/dev/null') ]] || (( i >= 10 )); do sleep 0.5; i=$(( i + 1 )); done
sleep 1   # les trois répétitions, à 100 ms d'intervalle
RECU=$(lan 'cat /tmp/recu 2>/dev/null')
ge "la machine de la maison a recu le paquet magique" "$(grep -c . <<<"$RECU")" "1"
eq "chaque paquet fait 102 octets" "$(awk '$1 != 102' <<<"$RECU" | grep -c .)" "0"
ge "avec 6 x FF puis 16 x la bonne MAC" "$(awk -v a="$ATTENDU" '$1 == 102 && $2 == a' <<<"$RECU" | grep -c .)" "1"
eq "envoye par le Pi" "$(awk '{ print $3 }' <<<"$RECU" | sort -u)" "$PI_IP"
# Trois répétitions, chacune vers 255.255.255.255 et vers la diffusion du réseau.
ge "les trois repetitions vers les deux destinations" "$(grep -c . <<<"$RECU")" "6"

echo "-- la porte du raccourci refuse le reseau de la maison"
pi 'grep -q "^password=" /etc/wg-pi/web.conf || wg-pi web --yes' >/dev/null 2>&1
CLEJSON=$(pi 'wg-pi web cle-reveil --json' 2>/dev/null)
CLE=$(sed -n 's/.*"cle":"\([a-z0-9]*\)".*/\1/p' <<<"$CLEJSON")
PORTE=$(sed -n 's/.*"port":\([0-9]*\).*/\1/p' <<<"$CLEJSON")
PANNEAU=$(pi "sed -n 's/^port=//p' /etc/wg-pi/web.conf")
eq "une cle et un port" "$([[ $CLE =~ ^[a-z0-9]{32}$ && $PORTE =~ ^[0-9]+$ ]] && echo oui || echo non)" "oui"
URL="http://10.8.0.1:$PORTE/api/v1/reveil/pcreveil"
# La porte relit web.conf toutes les cinq secondes. On la regarde écouter plutôt que de
# l'interroger depuis le Pi : une requête du Pi vers 10.8.0.1 sort par lo, et la règle
# MASQUERADE du VPN lui donne l'adresse d'eth0 (e2e.sh passe par un vrai tunnel pour cela).
ecoute() { pi "ss -Hltn 'sport = :$PORTE'" | awk '{ print $4 }'; }
i=0
until [[ $(ecoute) == "10.8.0.1:$PORTE" ]] || (( i >= 30 )); do sleep 0.5; i=$(( i + 1 )); done
eq "la porte ecoute sur l adresse du Pi dans le VPN" "$(ecoute)" "10.8.0.1:$PORTE"
lan "ip route add 10.8.0.0/24 via $PI_IP"
# Le témoin : par cette route, la maison joint bien le Pi à son adresse du VPN — le panneau,
# ouvert à la maison, répond. Le refus de la porte n'est donc pas un défaut de routage.
eq "par la route, le panneau repond a la maison" \
   "$(lan "curl -sk -o /dev/null -w '%{http_code}' --max-time 5 https://10.8.0.1:$PANNEAU/login")" "200"
AVANT=$(lan 'grep -c . /tmp/recu')
R=$(lan "curl -s -o /dev/null -w '%{http_code}' --max-time 5 -X POST -H 'Authorization: Bearer $CLE' $URL; echo \" \$?\"")
eq "la porte ferme la connexion sans repondre (000, curl 52)" "$R" "000 52"
sleep 1
eq "et rien n a ete envoye" "$(lan 'grep -c . /tmp/recu')" "$AVANT"

echo
echo "  $pass réussi(s), $fail échoué(s)"
(( fail == 0 ))
