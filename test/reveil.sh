#!/usr/bin/env bash
# Tests du module Python du réveil (paquet magique Wake-on-LAN et sonde ARP), EXÉCUTÉ.
#
# Le module s'importe sans effet de bord : aucun fil, aucune socket. L'envoi réel est vérifié
# sur 127.0.0.1 ; la sonde ARP exige root et AF_PACKET, seul son chemin d'erreur est testé ici.
#
# Usage : ./reveil.sh [chemin/vers/wg-pi.sh]
set -uo pipefail
cd "$(dirname "$0")"
SCRIPT=${1:-../wg-pi.sh}
[[ -f $SCRIPT ]] || { echo "Script introuvable : $SCRIPT" >&2; exit 2; }

if ! command -v python3 >/dev/null 2>&1; then
  echo "-- Python du réveil"
  echo "  --   python3 absent, tests ignorés"
  exit 0
fi

TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
SRC=$TMP/wgpi.sh
if [[ $(tail -n1 "$SCRIPT") == 'main "$@"' ]]; then
  head -n -1 "$SCRIPT" > "$SRC"
else
  cp "$SCRIPT" "$SRC"
fi

# shellcheck source=/dev/null
( source "$SRC"; wake_py_source ) > "$TMP/reveil.py" 2>"$TMP/err"
[[ -s $TMP/reveil.py ]] || { echo "Extraction du Python impossible : $(cat "$TMP/err")" >&2; exit 2; }

cat > "$TMP/essai.py" <<'PYEOF'
"""Exercice du module de réveil. Rend un code non nul si une assertion échoue."""
import contextlib
import io
import socket
import sys
import threading

import reveil  # noqa: E402  (le chemin est posé par le lanceur)

FILS = threading.active_count()   # mesure prise juste après l'import
reussis = 0
echoues = 0


def eq(nom, obtenu, attendu):
    global reussis, echoues
    if obtenu == attendu:
        print("  OK   " + nom)
        reussis += 1
    else:
        print("  KO   " + nom)
        print("       obtenu  : [" + repr(obtenu) + "]")
        print("       attendu : [" + repr(attendu) + "]")
        echoues += 1


def leve(f):
    try:
        f()
    except Exception as e:
        return type(e).__name__
    return None


def reponse():
    """Trame ARP, operation 2, de 192.168.1.18 / cc:96:e5:20:8e:33 vers 192.168.1.50."""
    mac = bytes.fromhex("cc96e5208e33")
    moi = bytes.fromhex("dca632112233")
    return (moi + mac + bytes([8, 6]) + bytes([0, 1, 8, 0, 6, 4, 0, 2])
            + mac + socket.inet_aton("192.168.1.18")
            + moi + socket.inet_aton("192.168.1.50"))


def recus_apres(envoi):
    """Lie une socket UDP sur 127.0.0.1 avant l envoi, rend les datagrammes recus."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", 0))
    s.settimeout(0.5)
    envoi(s.getsockname()[1])
    recus = []
    try:
        while True:
            recus.append(s.recv(2048))
    except socket.timeout:
        pass
    s.close()
    return recus


print("-- reveil : paquet magique, trames ARP, classement")
eq("l import ne lance rien", FILS, 1)
p = reveil.paquet_magique("aa:bb:cc:dd:ee:ff")
eq("le paquet fait 102 octets", len(p), 102)
eq("il commence par six 0xFF", p[:6], bytes([255]) * 6)
eq("puis la MAC repetee seize fois", p[6:], bytes([0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]) * 16)
eq("les tirets et majuscules donnent le meme paquet", reveil.paquet_magique("AA-BB-CC-DD-EE-FF"), p)
eq("une MAC tronquee est refusee", leve(lambda: reveil.paquet_magique("aa:bb:cc")), "ValueError")
r = reveil.requete_arp("dc:a6:32:11:22:33", "192.168.1.50", "192.168.1.18")
eq("trame ARP de 42 octets", len(r), 42)
eq("envoyee a tous", r[:6], bytes([255]) * 6)
eq("ethertype ARP", r[12:14], bytes([8, 6]))
eq("operation : requete", r[20:22], bytes([0, 1]))
eq("IP visee en fin de trame", r[38:42], socket.inet_aton("192.168.1.18"))
eq("une reponse est lue", reveil.lire_reponse_arp(reponse()), ("192.168.1.18", "cc:96:e5:20:8e:33"))
eq("une requete n est pas une reponse", reveil.lire_reponse_arp(r), None)
eq("une trame courte est ignoree", reveil.lire_reponse_arp(bytes(10)), None)
eq("la bonne MAC repond : allume", reveil.classer({"a": {"cc:96:e5:20:8e:33"}}, {"a": "CC:96:E5:20:8E:33"}), {"a": "allume"})
eq("une autre MAC repond : autre", reveil.classer({"a": {"10:f6:0a:74:5c:20"}}, {"a": "cc:96:e5:20:8e:33"}), {"a": "autre"})
eq("personne : eteint", reveil.classer({}, {"a": "cc:96:e5:20:8e:33"}), {"a": "eteint"})
eq("deux envois recus", recus_apres(lambda port: reveil.envoyer("aa:bb:cc:dd:ee:ff", None, ["127.0.0.1"], ports=(port,), repetitions=2, intervalle=0)), [p, p])
with contextlib.redirect_stderr(io.StringIO()) as erreur:
    code_envoi = reveil.main(["envoi", "zz", "-", "9", "127.0.0.1"])
    code_sonde = reveil.main(["sonde", "nexiste0", "192.168.1.50", "?", "192.168.1.18=cc:96:e5:20:8e:33"])
    code_reseau = reveil.main(["sonde", "nexiste0", "192.168.1.50", "dc:a6:32:11:22:33", "192.168.1.18=cc:96:e5:20:8e:33"])
eq("une MAC invalide en ligne de commande rend 1", code_envoi, 1)
eq("une sonde impossible rend 3", code_sonde, 3)
eq("une interface absente rend 3 aussi", code_reseau, 3)
eq("l erreur est nommee sur la sortie d erreur, sans trace", "Traceback" in erreur.getvalue(), False)
# Le classement se fait par couple adresse=MAC : deux ressources sur la meme adresse avec
# deux MAC (cartes filaire et Wi-Fi d un meme PC) ont chacune leur etat. La sonde (root,
# AF_PACKET) est remplacee par ses reponses brutes ; chaque adresse n est sondee qu une fois.
vues = []
reelle = reveil.sonder
reveil.sonder = lambda interface, ip_src, mac_src, cibles: vues.append(set(cibles)) or {"192.168.1.18": {"cc:96:e5:20:8e:33"}}
with contextlib.redirect_stdout(io.StringIO()) as sortie:
    code_couples = reveil.main(["sonde", "eth0", "192.168.1.50", "dc:a6:32:11:22:33",
                                "192.168.1.18=cc:96:e5:20:8e:33", "192.168.1.18=10:f6:0a:74:5c:20",
                                "192.168.1.19=aa:bb:cc:dd:ee:01"])
reveil.sonder = reelle
eq("la sonde par couples rend 0", code_couples, 0)
eq("chaque adresse n est sondee qu une fois", vues, [{"192.168.1.18", "192.168.1.19"}])
eq("une ligne par couple, chacun son etat", sortie.getvalue().splitlines(),
   ["192.168.1.18=cc:96:e5:20:8e:33 allume", "192.168.1.18=10:f6:0a:74:5c:20 autre",
    "192.168.1.19=aa:bb:cc:dd:ee:01 eteint"])

print("")
print("  %d réussi(s), %d échoué(s)" % (reussis, echoues))
sys.exit(1 if echoues else 0)
PYEOF

echo "-- Python du réveil, exécuté"
( cd "$TMP" && python3 essai.py )
