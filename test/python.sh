#!/usr/bin/env bash
# Tests du Python du panneau web, EXÉCUTÉ et non relu.
#
# `test/heredoc.sh` se contentait de le compiler : une fonction pouvait devenir muette, ou
# changer de réponse, sans qu'aucun test ne tombe. Or ce Python décide ce que l'utilisateur
# voit — un refus sans son explication, un avertissement jeté, une règle acceptée alors
# qu'elle est invalide.
#
# Le module s'importe sans aucun effet de bord : rien n'est lu, rien n'est écouté, aucun
# fichier n'est touché. Ses fonctions pures sont donc directement appelables.
#
# Usage : ./python.sh [chemin/vers/wg-pi.sh]
set -uo pipefail
cd "$(dirname "$0")"
SCRIPT=${1:-../wg-pi.sh}
[[ -f $SCRIPT ]] || { echo "Script introuvable : $SCRIPT" >&2; exit 2; }

if ! command -v python3 >/dev/null 2>&1; then
  echo "-- Python du panneau"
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
( source "$SRC"; web_app_source ) > "$TMP/app.py" 2>"$TMP/err"
[[ -s $TMP/app.py ]] || { echo "Extraction du Python impossible : $(cat "$TMP/err")" >&2; exit 2; }

# Les empreintes de la clé de réveil sont calculées par le CLI, en bash, et passées au Python
# par l'environnement : le panneau doit reconnaître exactement ce que le script écrit.
# shellcheck source=/dev/null
RAPIDE=$(printf '%s' bonne-cle | ( source "$SRC"; web_empreinte_rapide ))
# shellcheck source=/dev/null
HASH_PBKDF2=$(printf '%s' ma-cle-de-reveil-2026 | ( source "$SRC"; web_hash_password ))
[[ $RAPIDE == 'sha256$'?* && $HASH_PBKDF2 == 'pbkdf2_sha256$'?* ]] ||
  { echo "Empreintes de la clé de réveil impossibles à calculer" >&2; exit 2; }

cat > "$TMP/essai.py" <<'PYEOF'
"""Exercice des fonctions pures du panneau, puis de ses routes sur un serveur d'essai.
Rend un code non nul si une assertion échoue."""
import hashlib
import http.client
import http.server
import json
import os
import socket
import subprocess
import sys
import threading
import time
import traceback
import types

sys.argv = ["app.py"]
# Le panneau fixe l'adresse de web.conf à l'import : un fichier temporaire, vide, posé AVANT,
# jamais le vrai /etc/wg-pi/web.conf. Aucune adresse VPN : la carte du réveil la rend vide.
WEB_CONF = os.path.join(os.path.dirname(os.path.abspath(__file__)), "web.conf")
open(WEB_CONF, "w").close()
os.environ["WGPI_WEB_CONF"] = WEB_CONF
os.environ.pop("WGPI_VPN_ADDR", None)
os.environ.pop("WGPI_VPN_NET", None)
import app  # noqa: E402  (le chemin est posé par le lanceur)
# Mesuré aussitôt : l'import ne doit lancer aucun fil, et le serveur d'essai n'en laisser aucun.
FILS_APRES_IMPORT = threading.active_count()


def fils_apres_arret(delai=5):
    """Le nombre de fils une fois finis ceux qui se terminaient encore. Les fils des
    gestionnaires sont des démons (daemon_threads) : server_close ne les attend pas, et l'un
    d'eux peut encore fermer sa connexion quand le serveur est déjà arrêté. Un fil qui ne
    s'arrête pas du tout reste compté au bout du délai."""
    limite = time.monotonic() + delai
    while threading.active_count() > FILS_APRES_IMPORT and time.monotonic() < limite:
        time.sleep(0.02)
    return threading.active_count()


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


# ---------------------------------------------------------------- avertissements
# Les « warn » du CLI sortent sur la sortie standard, mêlés aux succès. Les jeter laissait
# l'utilisateur découvrir seul qu'une ressource est hors du réseau, ou qu'une règle bloque
# le DNS de sa box. Rendre cette fonction muette ne faisait tomber aucun test.
print("-- avertissements : garder les lignes marquées, et rien d'autre")
eq("texte vide", app.avertissements(""), "")
eq("texte sans marqueur", app.avertissements("Regle enregistree\nTout va bien"), "")
eq("une ligne marquee est gardee",
   app.avertissements("Regle enregistree\n⚠  Sans Internet : « a »"),
   "Sans Internet : « a »")
eq("deux lignes sont jointes par une espace",
   app.avertissements("⚠ premier\nsucces\n⚠ second"),
   "premier second")
eq("les marqueurs en tete et les espaces sont retires",
   app.avertissements("⚠ ⚠ double marqueur"), "⚠ double marqueur")
eq("les codes de couleur sont retires",
   app.avertissements("\x1b[33m⚠ colore\x1b[0m"), "colore")
eq("une ligne de succes seule ne donne rien",
   app.avertissements("✔ Regle enregistree"), "")
# La troncature porte sur les CARACTÈRES et non sur les octets : couper au milieu d'un
# caractère accentué produirait un JSON invalide, donc un panneau entièrement blanc.
long_accentue = "⚠ " + ("é" * 500)
tronque = app.avertissements(long_accentue)
eq("la troncature tient 400 caracteres", len(tronque), 400)
eq("et ne coupe aucun caractere en deux", tronque, "é" * 400)
eq("le resultat reste encodable en UTF-8", tronque.encode("utf-8").decode("utf-8"), tronque)


# ---------------------------------------------------------------- message_erreur
# Le refus du CLI et son explication ne sortent pas au même endroit : « fail » sur la
# sortie d'erreur, « txt » sur la sortie standard. Ne lire que la première affichait le
# « non » sans le « comment faire ».
print("")
print("-- message_erreur : le refus ET son explication")


def faux_processus(sortie, erreur):
    return types.SimpleNamespace(stdout=sortie, stderr=erreur, returncode=1)


eq("les deux sorties sont reunies, l erreur d abord",
   app.message_erreur(faux_processus("Posez une regle d abord.", "Aucune regle enregistree.")),
   "Aucune regle enregistree. Posez une regle d abord.")
eq("l explication seule suffit",
   app.message_erreur(faux_processus("Explication", "")), "Explication")
eq("les marqueurs sont retires",
   app.message_erreur(faux_processus("", "✖ Refuse")), "Refuse")
eq("deux sorties vides donnent un message par defaut",
   app.message_erreur(faux_processus("", "")), "Erreur inconnue.")
eq("une sortie absente ne fait pas planter",
   app.message_erreur(faux_processus(None, None)), "Erreur inconnue.")


# ---------------------------------------------------------------- valider_regle
# Contrôle de FORME d'une règle venue du panneau. C'est la seule barrière avant le CLI
# pour une requête forgée à la main : le panneau n'est pas la seule façon d'atteindre la
# route.
print("")
print("-- valider_regle : la forme d une regle")


def valide(**kw):
    base = {"source": "jeu", "destination": "internet"}
    base.update(kw)
    champs, err = app.valider_regle(base)
    return err


eq("une regle minimale est acceptee", valide(), None)
eq("et ses valeurs par defaut sont posees",
   app.valider_regle({"source": "jeu", "destination": "internet"})[0],
   {"src": "jeu", "dst": "internet", "proto": "any", "ports": "", "sens": "aller", "lib": ""})
# Les ports absents restent une chaîne VIDE et non None : la modification les passe toujours,
# même vides, car c'est le seul moyen d'annuler une restriction depuis le panneau.
eq("les ports absents sont une chaine vide",
   app.valider_regle({"source": "jeu", "destination": "internet"})[0]["ports"], "")

eq("un groupe source vide est refuse", valide(source=""), "Groupe source invalide.")
eq("un groupe source avec un tiret en tete est refuse", valide(source="-x"), "Groupe source invalide.")
eq("un groupe source trop long est refuse", valide(source="a" * 16), "Groupe source invalide.")
eq("un groupe source avec une espace est refuse", valide(source="a b"), "Groupe source invalide.")

for d in ("tout", "internet", "maison", "pi", "res:nas", "grp:jeu"):
    eq("destination " + d + " acceptee", valide(destination=d), None)
eq("une destination inventee est refusee", valide(destination="ailleurs"), "Destination invalide.")
eq("un prefixe sans nom est refuse", valide(destination="res:"), "Destination invalide.")
eq("un prefixe inconnu est refuse", valide(destination="svc:x"), "Destination invalide.")

for p in ("any", "tcp", "udp", "tcpudp", "icmp"):
    eq("protocole " + p + " accepte", valide(proto=p), None)
eq("un protocole inconnu est refuse", valide(proto="sctp"), "Protocole invalide.")
# tcpudp est nouveau : le refuser ici rendrait le modele « Jeu en reseau » du panneau
# inutilisable, et la commande documentee dans le README mourrait sur « Protocole invalide ».
eq("tcpudp accepte des ports", valide(proto="tcpudp", ports="27015,27036"), None)

eq("un port simple est accepte", valide(ports="445"), None)
eq("une plage est acceptee", valide(ports="5000-5001"), None)
eq("une liste melangee est acceptee", valide(ports="445,5000-5001,139"), None)
eq("une virgule en trop est refusee", valide(ports="445,"),
   "Liste de ports invalide. Exemples : 445 ou 445,5000-5001.")
eq("un port non numerique est refuse", valide(ports="http"),
   "Liste de ports invalide. Exemples : 445 ou 445,5000-5001.")
eq("une espace dans les ports est refusee", valide(ports="445, 139"),
   "Liste de ports invalide. Exemples : 445 ou 445,5000-5001.")

eq("le sens aller est accepte", valide(sens="aller"), None)
eq("le sens deux est accepte", valide(sens="deux"), None)
eq("un sens invente est refuse", valide(sens="retour"), "Sens invalide.")

eq("un libelle accentue est accepte", valide(libelle="Règle « spéciale »"), None)
eq("un libelle de 60 caracteres est accepte", valide(libelle="a" * 60), None)
eq("un libelle de 61 caracteres est refuse", valide(libelle="a" * 61),
   "Libellé invalide : au plus 60 caractères, sans barre verticale.")
# La barre verticale est le séparateur d'access.conf : la laisser passer couperait la ligne
# en deux et le fichier deviendrait illisible.
eq("une barre verticale est refusee", valide(libelle="a|b"),
   "Libellé invalide : au plus 60 caractères, sans barre verticale.")
eq("un caractere de controle est refuse", valide(libelle="a\tb"),
   "Libellé invalide : au plus 60 caractères, sans barre verticale.")
eq("un saut de ligne est refuse", valide(libelle="a\nb"),
   "Libellé invalide : au plus 60 caractères, sans barre verticale.")

# Un corps qui n'est pas ce qu'on attend : une requête forgée peut envoyer n'importe quoi,
# et le panneau n'est pas la seule façon d'atteindre la route.
eq("un corps vide est refuse", app.valider_regle({})[1], "Groupe source invalide.")
eq("une liste a la place d un nom est refusee",
   app.valider_regle({"source": ["a"], "destination": "internet"})[1], "Groupe source invalide.")
# Ces deux-là PASSENT le contrôle de forme, et c'est voulu : str() en fait « 12 » et
# « None », deux noms de groupe syntaxiquement valides. C'est le CLI qui refuse ensuite,
# parce que lui seul sait quels groupes existent. On le constate ici pour que personne ne
# croie cette barrière plus forte qu'elle n'est, et pour que le jour où l'on voudrait
# resserrer la forme, le changement soit visible.
eq("un nombre devient un nom de groupe, refuse plus loin par le CLI",
   app.valider_regle({"source": 12, "destination": "internet"})[0]["src"], "12")
eq("et null devient le nom « None », de meme",
   app.valider_regle({"source": None, "destination": "internet"})[0]["src"], "None")


# ---------------------------------------------------------------- les motifs
print("")
print("-- les motifs de validation")
eq("un nom d appareil ordinaire passe", bool(app.NAME_RE.fullmatch("pc-salon")), True)
eq("un nom avec un point est refuse", bool(app.NAME_RE.fullmatch("pc.salon")), False)
# NEW_NAME_RE refuse le tiret en tête : un nom pris pour une option par le CLI.
eq("un nom neuf ne commence pas par un tiret", bool(app.NEW_NAME_RE.fullmatch("-x")), False)
eq("mais peut en contenir un", bool(app.NEW_NAME_RE.fullmatch("pc-salon")), True)
eq("une MAC a deux-points passe", bool(app.MAC_RE.fullmatch("aa:bb:cc:dd:ee:ff")), True)
eq("une MAC a tirets passe", bool(app.MAC_RE.fullmatch("aa-bb-cc-dd-ee-ff")), True)
eq("une MAC de cinq groupes est refusee", bool(app.MAC_RE.fullmatch("aa:bb:cc:dd:ee")), False)
eq("une adresse IP n est pas une MAC", bool(app.MAC_RE.fullmatch("192.168.1.20")), False)
eq("une cible IPv4 passe", bool(app.CIBLE_RE.fullmatch("192.168.1.20")), True)
eq("une cible en reseau passe", bool(app.CIBLE_RE.fullmatch("192.168.1.0/24")), True)
eq("un nom d hote n est pas une cible", bool(app.CIBLE_RE.fullmatch("nas.local")), False)

# Le panneau ne doit jamais charger de ressource externe : une page qui dépend d'un CDN
# cesse de fonctionner le jour où le Pi n'a plus Internet — justement quand on en a besoin.
print("")
print("-- la politique de securite du contenu")
eq("aucune source externe n est permise", "default-src 'none'" in app.CSP, True)
eq("les scripts viennent du Pi seul", "script-src 'self'" in app.CSP, True)
eq("la page ne peut pas etre encadree", "frame-ancestors 'none'" in app.CSP, True)


# ---------------------------------------------------------------- réveil : le garde de rôle
# Le compte de consultation peut réveiller (cela ne modifie aucune configuration). Le garde
# unique de do_POST laisse donc passer une liste blanche EXACTE, testée en correspondance
# complète : un sous-chemin, la gestion de la clé ou un identifiant pris pour une option
# restent refusés.
print("")
print("-- reveil : ce que le compte de consultation peut faire")
eq("logout permis en lecture", app.permis_en_lecture("/api/logout"), True)
eq("reveiller permis en lecture", app.permis_en_lecture("/api/reveil/pc"), True)
eq("un sous-chemin ne l est pas", app.permis_en_lecture("/api/reveil/pc/x"), False)
eq("la gestion de la cle ne l est pas", app.permis_en_lecture("/api/cle-reveil/generer"), False)
eq("un identifiant en tiret ne l est pas", app.permis_en_lecture("/api/reveil/-x"), False)
eq("les appareils ne le sont pas", app.permis_en_lecture("/api/peers"), False)


# ---------------------------------------------------------------- réveil : la clé
# La clé n'est lue que dans l'en-tête Authorization. Les empreintes viennent du CLI (bash) :
# le Python doit reconnaître exactement ce que le script a écrit dans web.conf.
print("")
print("-- reveil : l en-tete Authorization et la cle")
eq("bearer simple", app.bearer("Bearer abc"), "abc")
eq("bearer tolerant", app.bearer("  bearer   abc  "), "abc")
eq("autre schema", app.bearer("Basic abc"), None)
eq("cle vide", app.bearer("Bearer"), None)
eq("cle avec espace", app.bearer("Bearer a b"), None)
eq("en-tete absent", app.bearer(None), None)
HASH_PBKDF2 = os.environ["HASH_PBKDF2"]
eq("empreinte calculee en bash reconnue", app.cle_reveil_valide("bonne-cle", os.environ["RAPIDE"]), True)
eq("une cle choisie en PBKDF2 est reconnue", app.cle_reveil_valide("ma-cle-de-reveil-2026", HASH_PBKDF2), True)
eq("une autre cle ne l est pas (rapide)", app.cle_reveil_valide("autre-cle", os.environ["RAPIDE"]), False)
eq("une autre cle ne l est pas (PBKDF2)", app.cle_reveil_valide("autre-cle-de-reveil", HASH_PBKDF2), False)
eq("une empreinte inconnue ne reconnait rien", app.cle_reveil_valide("bonne-cle", "md5$abc"), False)


# ---------------------------------------------------------------- réveil : la porte
# L'ordre des contrôles est celui de la conception (§6.5) : rien n'est compté avant la clé,
# et la ressource n'est consultée qu'une fois la clé reconnue — sans quoi la porte dirait,
# sans clé, quelles ressources existent.
print("")
print("-- reveil : la porte du raccourci, dans l ordre")
P = app.Porte("10.8.0.0/24", "10.8.0.1", pause=0)
T0 = 1000.0
CONF = {"wake_key": "sha256$" + hashlib.sha256(b"bonne-cle").hexdigest(), "porte_reveil": "51822"}
CONF2 = {"wake_key": "sha256$" + hashlib.sha256(b"nouvelle-cle").hexdigest(), "porte_reveil": "51822"}
RES = {"pc": "Serveur « Jeu »"}


def ok(**kw):
    base = {"methode": "POST", "chemin": "/api/v1/reveil/pc", "ip": "10.8.0.2", "hote": "10.8.0.1:51822",
            "entetes": {"Authorization": "Bearer bonne-cle"}, "conf": CONF,
            "ressources": lambda: RES, "maintenant": T0}
    base.update(kw)
    return P.controler(**base)


eq("source hors VPN : connexion fermee", ok(ip="192.168.1.10")[0], 0)
eq("et rien n est compte", P.echecs, {})
eq("hote etranger", ok(hote="evil.example:51822")[:2], (404, "Adresse inconnue."))
eq("en-tete de navigateur", ok(entetes={"Origin": "http://x", "Authorization": "Bearer bonne-cle"})[0], 403)
eq("GET sur la bonne adresse", ok(methode="GET")[:2], (405, "Choisissez la méthode POST dans le raccourci."))
eq("sous-chemin inconnu", ok(chemin="/api/v1/reveil/pc/x")[0], 404)
eq("sans cle configuree", ok(conf={"porte_reveil": "51822"})[0], 403)
eq("sans en-tete", ok(entetes={})[0], 401)
eq("qui ne compte pas", P.echecs, {})
eq("mauvaise cle et ressource inconnue : 401 d abord",
   ok(entetes={"Authorization": "Bearer faux"}, chemin="/api/v1/reveil/xyz")[:2], (401, "Clé de réveil incorrecte."))
eq("bonne cle, ressource inconnue", ok(chemin="/api/v1/reveil/xyz")[:2], (404, "Ressource inconnue ou sans adresse MAC."))
eq("bonne cle, ressource connue", ok(), (200, "Paquet de réveil envoyé à Serveur « Jeu ».", "pc"))
P.noter_reveil("pc", T0)
eq("anti-rafale", ok(maintenant=T0 + 1), (200, "Réveil déjà envoyé il y a quelques secondes.", None))
eq("ancienne cle apres regeneration", ok(conf=CONF2)[:2], (401, "Clé de réveil incorrecte."))
# quatre fausses clés de plus depuis 10.8.0.2 : cinq échecs depuis la dernière réussite
eq("quatre fausses cles de plus, toutes verifiees", [ok(conf=CONF2)[:2] for _ in range(4)],
   [(401, "Clé de réveil incorrecte.")] * 4)
eq("bloque apres cinq essais", ok()[0], 429)
eq("le blocage dit combien de temps attendre", ok(maintenant=T0 + 1)[1], "Trop d'essais : réessayez dans 5 min.")
eq("une autre adresse du VPN n est pas bloquee", ok(ip="10.8.0.3", maintenant=T0 + 10)[0], 200)
eq("le compteur de connexion est intact", app.failures, {})
eq("le blocage expire", ok(maintenant=T0 + 301)[0], 200)
# La réservation de l'anti-rafale est prise par controler lui-même, dans la même section que
# la vérification : un second appui qui arrive pendant que le premier réveil part encore ne
# doit pas en envoyer un autre. Si l'envoi échoue, oublier_reveil la lève.
eq("premier appui : a reveiller", ok(maintenant=T0 + 400), (200, "Paquet de réveil envoyé à Serveur « Jeu ».", "pc"))
eq("second appui aussitot, sans noter_reveil : rien a envoyer", ok(maintenant=T0 + 400),
   (200, "Réveil déjà envoyé il y a quelques secondes.", None))
P.oublier_reveil("pc")
eq("apres un envoi rate, un nouvel essai passe", ok(maintenant=T0 + 400), (200, "Paquet de réveil envoyé à Serveur « Jeu ».", "pc"))
# Un port recopié à la main avec un zéro en tête : la porte écoute sur 5182 (porte_tick lit un
# nombre), le téléphone envoie donc « Host: 10.8.0.1:5182 ». Le comparer au texte brut
# « 05182 » refusait toute requête (404).
eq("port 05182 ecrit a la main : le Host en 5182 est reconnu",
   ok(conf=dict(CONF, porte_reveil="05182"), hote="10.8.0.1:5182", maintenant=T0 + 500)[0], 200)
# La clé choisie (PBKDF2), vérifiée sous le verrou PROPRE à la porte, pris avec un délai :
# la bonne passe deux fois de suite, hors de l'anti-rafale (le verrou est donc bien rendu,
# sinon la seconde attendrait 3 s puis rendrait 503), une fausse est refusée.
PC = app.Porte("10.8.0.0/24", "10.8.0.1", pause=0)
CONF_CHOISIE = {"wake_key": HASH_PBKDF2, "porte_reveil": "51822"}


def choisie(cle, maintenant):
    return PC.controler("POST", "/api/v1/reveil/pc", "10.8.0.2", "10.8.0.1:51822",
                        {"Authorization": "Bearer " + cle}, CONF_CHOISIE, lambda: RES, maintenant)


eq("cle choisie (PBKDF2) : 200", choisie("ma-cle-de-reveil-2026", T0), (200, "Paquet de réveil envoyé à Serveur « Jeu ».", "pc"))
eq("et encore apres l anti-rafale : le verrou est rendu", choisie("ma-cle-de-reveil-2026", T0 + 6),
   (200, "Paquet de réveil envoyé à Serveur « Jeu ».", "pc"))
eq("une fausse cle choisie : 401", choisie("autre-cle-de-reveil", T0 + 12)[:2], (401, "Clé de réveil incorrecte."))
eq("le verrou de la cle est libre apres un refus", PC._verrou_cle.locked(), False)


# ---------------------------------------------------------------- réveil : les routes du panneau
# Le vrai gestionnaire, servi en HTTP simple (setup sans poignée de main TLS) sur un port
# local quelconque. wg-pi, get_state et acces_vue sont remplacés par des doublures qui notent
# leurs appels : APPELS (les arguments) et ENTREES (l'entrée standard, None si aucune).
print("")
print("-- reveil : les routes du panneau, sur un serveur d essai")
APPELS = []
ENTREES = []
JOURNAL = []
app.log = JOURNAL.append
# Ce que rend la doublure : code de « web cle-reveil --choisir » ; « ok », « echec »,
# « invalider » (un réveil arrive pendant la sonde) ou « lente » (la sonde dure 2 s sur
# l'horloge fictive) pour « wake --etat » ; « ok » ou « echec » pour un réveil
# (« wake <id> ») ; « ok », « echec », « absent » (wg-pi introuvable) ou « binaire » (une
# sortie qui n'est pas de l'UTF-8) pour « json ». Dans ces deux derniers cas, subprocess
# lève au lieu de rendre un code : la doublure lève la même exception.
DOUBLURE = {"choisir": 0, "etat": "ok", "wake": "ok", "json": "ok"}
# La vue d'accès que rend « wg-pi json » (doublure), sous sa clé « acces »
VUE_JSON = [lambda: {"mode": "ouvert", "groupes": [], "ressources": [{"id": "pc", "mac": "aa:bb:cc:dd:ee:ff"}]}]
PENDANT = []             # l'invalidation lancée pendant la sonde a-t-elle fini sans attendre ?
FILS_INVALIDATION = []


def invalider_pendant_la_sonde():
    f = threading.Thread(target=app.invalider_etat)
    f.start()
    f.join(timeout=2)
    FILS_INVALIDATION.append(f)
    PENDANT.append(not f.is_alive())


def faux_wgpi(*args, timeout=90, sans_appliquer=False, entree=None):
    APPELS.append(list(args))
    ENTREES.append(entree)
    if list(args) == ["wake", "--etat"]:
        if DOUBLURE["etat"] == "echec":
            return subprocess.CompletedProcess(args, 1, "", "✖ Sonde impossible.")
        if DOUBLURE["etat"] == "invalider":
            invalider_pendant_la_sonde()
        if DOUBLURE["etat"] == "lente":
            HORLOGE[0] += 2
        return subprocess.CompletedProcess(args, 0, '[{"id": "pc", "etat": "eteint"}]', "")
    if list(args) == ["json"]:
        if DOUBLURE["json"] == "echec":
            return subprocess.CompletedProcess(args, 1, "", "✖ Lecture impossible.")
        if DOUBLURE["json"] == "absent":
            raise FileNotFoundError(2, "No such file or directory", "/usr/local/sbin/wg-pi")
        if DOUBLURE["json"] == "binaire":
            raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")
        return subprocess.CompletedProcess(args, 0, json.dumps({"acces": VUE_JSON[0]()}), "")
    if args[:1] == ("wake",) and args[-1] == "inconnu":
        return subprocess.CompletedProcess(args, 1, "", "✖ Aucune ressource « inconnu ».")
    if args[:1] == ("wake",) and DOUBLURE["wake"] == "echec":
        return subprocess.CompletedProcess(args, 1, "", "✖ Envoi impossible : interface absente.")
    if "--choisir" in args and DOUBLURE["choisir"]:
        return subprocess.CompletedProcess(args, DOUBLURE["choisir"], "",
                                           "✖ Cette clé est l'un de vos mots de passe : choisissez-en une autre.")
    if args[:2] == ("web", "cle-reveil") and "--json" in args:
        cle = "" if "--choisir" in args else "a" * 32
        return subprocess.CompletedProcess(args, 0, json.dumps({"cle": cle, "port": 51822, "adresse": "10.8.0.1"}), "")
    return subprocess.CompletedProcess(args, 0, "", "")


def faux_etat():
    APPELS.append(["get_state"])
    ENTREES.append(None)
    return {"server": {}, "peers": [], "acces": {}, "reboot": False, "time": 0}


def fausse_vue(force=False):
    APPELS.append(["acces_vue"])
    ENTREES.append(None)
    return {"mode": "ouvert", "groupes": [], "ressources": [{"id": "pc", "mac": "aa:bb:cc:dd:ee:ff"}]}


ACCES_VUE = app.acces_vue   # la vraie, rendue plus bas pour les essais de la porte
app.run_wgpi = faux_wgpi
app.get_state = faux_etat
app.acces_vue = fausse_vue

ADMIN, LECTURE = "jeton-admin", "jeton-lecture"
for jeton, role in ((ADMIN, "admin"), (LECTURE, "lecture")):
    app.sessions[jeton] = {"expires": time.time() + 3600, "csrf": "csrf-" + jeton, "role": role}


class Essai(app.Handler):
    setup = http.server.BaseHTTPRequestHandler.setup   # pas de TLS


SERVEUR = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Essai)
# daemon : une assertion qui lève ne doit pas laisser le processus suspendu à ce fil
FIL = threading.Thread(target=SERVEUR.serve_forever, daemon=True)
FIL.start()


def requete(methode, jeton, chemin, corps=None):
    """(statut, corps lu en JSON, ou texte brut s'il n'en est pas)"""
    cnx = http.client.HTTPConnection("127.0.0.1", SERVEUR.server_address[1], timeout=10)
    try:
        entetes = {"Cookie": app.COOKIE + "=" + jeton, "X-CSRF-Token": "csrf-" + jeton}
        donnees = None
        if corps is not None:
            donnees = json.dumps(corps).encode("utf-8")
            entetes["Content-Type"] = "application/json"
        cnx.request(methode, chemin, body=donnees, headers=entetes)
        rep = cnx.getresponse()
        brut = rep.read().decode("utf-8")
        try:
            return rep.status, json.loads(brut)
        except ValueError:
            return rep.status, brut
    finally:
        cnx.close()


def post(jeton, chemin, corps=None):
    return requete("POST", jeton, chemin, corps)


def get(jeton, chemin):
    return requete("GET", jeton, chemin)


REFUS = []   # dernière réponse complète de refus_code3


def refus_code3():
    """La doublure rend le code 3 (la clé est l'un des mots de passe) pour « --choisir »."""
    DOUBLURE["choisir"] = 3
    try:
        REFUS.append(post(ADMIN, "/api/cle-reveil/choisir", {"cle": "motdepasse-admin"}))
        return REFUS[-1][0]
    finally:
        DOUBLURE["choisir"] = 0


try:
    eq("la consultation peut reveiller", post(LECTURE, "/api/reveil/pc")[0], 200)
    eq("par la commande wake", APPELS[-1], ["wake", "--origine=panneau", "pc"])
    eq("un reveil refuse rend le message du CLI", post(ADMIN, "/api/reveil/inconnu"),
       (400, {"error": "Aucune ressource « inconnu »."}))
    n = len(APPELS)
    eq("la consultation ne peut pas generer de cle", (post(LECTURE, "/api/cle-reveil/generer")[0], len(APPELS)), (403, n))
    eq("ni la choisir", (post(LECTURE, "/api/cle-reveil/choisir", {"cle": "x" * 12})[0], len(APPELS)), (403, n))
    eq("ni la supprimer", (post(LECTURE, "/api/cle-reveil/supprimer")[0], len(APPELS)), (403, n))
    eq("l API du raccourci n est pas servie en HTTPS", (post(ADMIN, "/api/v1/reveil/pc")[0], len(APPELS)), (404, n))
    eq("une cle trop courte est refusee sans appel", (post(ADMIN, "/api/cle-reveil/choisir", {"cle": "court"})[0], len(APPELS)), (400, n))
    eq("avec le message de longueur", post(ADMIN, "/api/cle-reveil/choisir", {"cle": "c" * 129}),
       (400, {"error": "La clé doit faire de 12 à 128 caractères."}))
    eq("une cle avec une espace est refusee sans appel",
       (post(ADMIN, "/api/cle-reveil/choisir", {"cle": "ma cle de reveil 2026"}), len(APPELS)),
       ((400, {"error": "La clé ne doit contenir que des lettres, chiffres et symboles, sans espace ni accent."}), n))
    eq("une cle accentuee aussi", (post(ADMIN, "/api/cle-reveil/choisir", {"cle": "clé-de-réveil-2026"})[0], len(APPELS)), (400, n))
    eq("une cle qui n est pas du texte aussi", (post(ADMIN, "/api/cle-reveil/choisir", {"cle": 1234567890123})[0], len(APPELS)), (400, n))
    eq("rien de refuse n est compte comme un essai", "127.0.0.1" in app.failures, False)
    choix = post(ADMIN, "/api/cle-reveil/choisir", {"cle": "ma-cle-de-reveil-2026"})
    eq("la cle choisie passe par l entree standard", (APPELS[-1], ENTREES[-1]), (["web", "cle-reveil", "--choisir", "--json"], "ma-cle-de-reveil-2026"))
    eq("et jamais en argument", any("ma-cle-de-reveil-2026" in a for a in APPELS[-1]), False)
    eq("ni dans le journal", any("ma-cle-de-reveil-2026" in l for l in JOURNAL), False)
    eq("le choix rend le JSON du CLI", choix, (200, {"cle": "", "port": 51822, "adresse": "10.8.0.1"}))
    eq("les autres appels n ont rien sur l entree standard", ENTREES[:-1], [None] * (len(ENTREES) - 1))
    eq("generer rend le JSON du CLI", post(ADMIN, "/api/cle-reveil/generer"),
       (200, {"cle": "a" * 32, "port": 51822, "adresse": "10.8.0.1"}))
    eq("par la commande web cle-reveil --json", APPELS[-1], ["web", "cle-reveil", "--json"])
    eq("la cle generee n est pas journalisee", any("a" * 32 in l for l in JOURNAL), False)
    eq("supprimer la cle", post(ADMIN, "/api/cle-reveil/supprimer"), (200, {"ok": True}))
    eq("par la commande web cle-reveil off", APPELS[-1], ["web", "cle-reveil", "off"])

    get(LECTURE, "/api/etat-reveil"); get(LECTURE, "/api/etat-reveil")
    eq("l etat est mis en cache", APPELS.count(["wake", "--etat"]), 1)
    post(LECTURE, "/api/reveil/pc"); get(LECTURE, "/api/etat-reveil")
    eq("un reveil invalide le cache", APPELS.count(["wake", "--etat"]), 2)
    eq("l etat rend la liste du CLI", get(LECTURE, "/api/etat-reveil"), (200, [{"id": "pc", "etat": "eteint"}]))
    # Un réveil pendant la sonde : l'invalidation n'attend pas la fin du calcul, et ce
    # calcul, commencé avant elle, ne garde pas son résultat (il date d'avant le réveil).
    app.invalider_etat()
    DOUBLURE["etat"] = "invalider"
    app.etat_reveil()
    DOUBLURE["etat"] = "ok"
    for f in FILS_INVALIDATION:
        f.join()
    eq("une invalidation n attend pas la sonde en cours", PENDANT, [True])
    avant = APPELS.count(["wake", "--etat"])
    app.etat_reveil()
    eq("et la sonde commencee avant elle n est pas gardee", APPELS.count(["wake", "--etat"]), avant + 1)
    app.invalider_etat()
    DOUBLURE["etat"] = "echec"
    eq("une sonde en echec rend 500 et son message", get(LECTURE, "/api/etat-reveil"), (500, {"error": "Sonde impossible."}))
    DOUBLURE["etat"] = "ok"

    eq("l etat expose la cle absente", get(LECTURE, "/api/state")[1]["reveil"]["cle"], False)
    eq("sans port", get(LECTURE, "/api/state")[1]["reveil"]["port"], None)
    with open(WEB_CONF, "w", encoding="utf-8") as f:
        print("wake_key=sha256$" + hashlib.sha256(b"bonne-cle").hexdigest(), file=f)
        print("porte_reveil=51822", file=f)
    eq("puis presente", get(LECTURE, "/api/state")[1]["reveil"], {"cle": True, "port": 51822, "adresse": ""})
    # Le compteur est vidé entre les cas indépendants qui suivent : le choix accepté plus haut
    # a déjà compté son essai, et rien sur cette route ne le rend.
    app.failures.clear()
    eq("un refus code 3 compte un essai de connexion", (refus_code3(), app.failures.get("127.0.0.1", (0, 0))[0]), (400, 1))
    eq("avec le message du CLI", REFUS[-1][1], {"error": "Cette clé est l'un de vos mots de passe : choisissez-en une autre."})
    # Le code 0 est la réponse « ce n'est pas un mot de passe » : s'il remettait le compteur à
    # zéro, chaque essai manqué effacerait le précédent, et le choix de la clé deviendrait un
    # moyen sans limite de deviner les mots de passe du panneau.
    app.failures.clear()
    eq("une cle acceptee laisse son essai compte",
       (post(ADMIN, "/api/cle-reveil/choisir", {"cle": "ma-cle-de-reveil-2026"})[0], app.failures.get("127.0.0.1", (0, 0))[0]),
       (200, 1))
    app.failures.clear()
    cinq = [post(ADMIN, "/api/cle-reveil/choisir", {"cle": "ma-cle-de-reveil-2026"})[0] for _ in range(5)]
    n = len(APPELS)
    sixieme = post(ADMIN, "/api/cle-reveil/choisir", {"cle": "ma-cle-de-reveil-2026"})
    eq("cinq cles acceptees passent", cinq, [200] * 5)
    eq("la sixieme est refusee sans appel", (sixieme[0], len(APPELS)), (429, n))
    app.failures.clear()
    app.failures["127.0.0.1"] = (0, time.time() + 300)
    n = len(APPELS)
    bloque = post(ADMIN, "/api/cle-reveil/choisir", {"cle": "ma-cle-de-reveil-2026"})
    eq("pendant un blocage, le choix est refuse sans appel", (bloque[0], len(APPELS)), (429, n))
    eq("et dit combien de temps attendre", bloque[1], {"error": "Trop d'essais : réessayez dans 5 min."})
    app.failures.clear()
except Exception:
    echoues += 1
    print("  KO   exception pendant les essais des routes :")
    traceback.print_exc(file=sys.stdout)
finally:
    SERVEUR.shutdown()
    SERVEUR.server_close()
    FIL.join(timeout=10)
eq("aucun fil ne reste apres l arret du serveur d essai", fils_apres_arret(), FILS_APRES_IMPORT)


# ---------------------------------------------------------------- réveil : le cache de l'état
# Après un réveil réussi, la page relit l'état toutes les 3 s pendant deux minutes : un cache
# de 10 s lui rendait trois fois le même relevé. Une horloge fictive remplace time.monotonic
# dans le module seulement, le temps de ces essais (aucun serveur ne tourne alors).
print("")
print("-- reveil : le cache de l etat suit le rythme rapide apres un reveil")
HORLOGE = [50000.0]
VRAI_TEMPS = app.time
app.time = types.SimpleNamespace(**dict(vars(time), monotonic=lambda: HORLOGE[0]))


def sondes():
    return APPELS.count(["wake", "--etat"])


try:
    app.invalider_etat()          # un réveil réussi, à 50000
    app.etat_reveil()
    n = sondes()
    HORLOGE[0] += 4
    app.etat_reveil()
    eq("dans les deux minutes d un reveil, un releve vieux de 4 s est refait", sondes(), n + 1)
    HORLOGE[0] = 50000.0 + 200    # deux minutes passées depuis le réveil
    app.etat_reveil()
    n = sondes()
    HORLOGE[0] += 4
    app.etat_reveil()
    eq("passe ce delai, un releve vieux de 4 s est garde (cache de 10 s)", sondes(), n)
    # L'âge d'un relevé compte depuis le DÉBUT de sa sonde. Compté depuis la fin, une sonde
    # de 2 s repoussait le relevé suivant à 5 s du précédent : la page, qui revient toutes
    # les 3 s, ne voyait un nouvel état qu'une fois sur deux.
    app.invalider_etat()          # un réveil réussi
    DOUBLURE["etat"] = "lente"
    try:
        app.etat_reveil()         # la sonde dure 2 s
    finally:
        DOUBLURE["etat"] = "ok"
    n = sondes()
    HORLOGE[0] += 1               # 3 s après le début de la sonde, 1 s après sa fin
    app.etat_reveil()
    eq("l age d un releve compte depuis le debut de sa sonde", sondes(), n + 1)
except Exception:
    echoues += 1
    print("  KO   exception pendant les essais du cache de l etat :")
    traceback.print_exc(file=sys.stdout)
finally:
    app.time = VRAI_TEMPS
    app.invalider_etat()


# ---------------------------------------------------------------- la porte
# La porte du raccourci servie pour de vrai : ServeurPorte et PorteHandler sur un port local
# quelconque, interrogés par http.client. faux_wgpi note toujours ses appels dans APPELS ; la
# vue d'accès offre une ressource réveillable avec libellé (pc), une sans libellé (nas) et
# une sans MAC (sansmac).
print("")
print("-- la porte : le serveur HTTP du raccourci, dans le tunnel")
eq("l import n a lance aucun fil", FILS_APRES_IMPORT, 1)
CLE_PORTE = "wake_key=sha256$" + hashlib.sha256(b"bonne-cle").hexdigest()
BON = {"Authorization": "Bearer bonne-cle"}
# Le texte fixe d'un échec : il renvoie à un diagnostic que l'on peut lancer, pas à un
# journal qui ne contient pas l'erreur.
ECHEC_ENVOI = "Échec de l'envoi : lancez sudo wg-pi check sur le Pi."
PORT_PORTE = []     # le port du serveur de porte d'essai, connu une fois lancé
EN_TETES_VUS = []   # le nom de chaque en-tête reçu de la porte : aucun ne doit être CORS


def vue_porte():
    """La vue d'accès que rend la doublure de « wg-pi json » pendant les essais de la porte."""
    return {"mode": "ouvert", "groupes": [], "ressources": [
        {"id": "pc", "libelle": "Serveur « Jeu »", "cible": "192.168.1.20", "mac": "aa:bb:cc:dd:ee:ff"},
        {"id": "nas", "libelle": "", "cible": "192.168.1.30", "mac": "aa:bb:cc:dd:ee:01"},
        {"id": "sansmac", "libelle": "Imprimante", "cible": "192.168.1.40", "mac": ""}]}


def ecrire_conf(cle, port):
    with open(WEB_CONF, "w", encoding="utf-8") as f:
        if cle:
            print(CLE_PORTE, file=f)
        if port:
            print("porte_reveil=" + str(port), file=f)


def reveils():
    """Nombre de « wg-pi wake <id> » demandés à la doublure (les sondes --etat exclues)."""
    return sum(1 for a in APPELS if a[:1] == ["wake"] and a[1:2] != ["--etat"])


def requete(methode, entetes=None, chemin="/api/v1/reveil/pc", corps=None, port=None):
    """(statut, corps décodé, en-têtes en minuscules), ou (0, "", {}) si la porte ferme la
    connexion sans répondre. Remplace le « requete » des routes du panneau, dont les essais
    sont finis."""
    cnx = http.client.HTTPConnection("127.0.0.1", port or PORT_PORTE[0], timeout=10)
    try:
        cnx.request(methode, chemin, body=corps, headers=dict(entetes or {}))
        rep = cnx.getresponse()
        brut = rep.read().decode("utf-8")
        noms = {k.lower(): v for k, v in rep.getheaders()}
        EN_TETES_VUS.extend(noms)
        return rep.status, brut, noms
    except (ConnectionError, http.client.HTTPException):
        return 0, "", {}
    finally:
        cnx.close()


SERVEUR_PORTE = None
FIL_PORTE = None
try:
    # La vraie acces_vue : la porte ne doit plus passer par elle (ni par cache_lock), mais un
    # retour en arrière se verrait ici. Les ressources viennent de la doublure de « wg-pi json ».
    app.acces_vue = ACCES_VUE
    VUE_JSON[0] = vue_porte
    PORTE = app.Porte("127.0.0.0/8", "127.0.0.1", pause=0)
    SERVEUR_PORTE = app.ServeurPorte(("127.0.0.1", 0), app.PorteHandler)
    SERVEUR_PORTE.porte = PORTE
    FIL_PORTE = threading.Thread(target=SERVEUR_PORTE.serve_forever, daemon=True)
    FIL_PORTE.start()
    PORT_PORTE.append(SERVEUR_PORTE.server_address[1])
    ecrire_conf(True, PORT_PORTE[0])

    eq("GET donne 405", requete("GET")[:2], (405, "Choisissez la méthode POST dans le raccourci."))
    eq("OPTIONS aussi, sans CORS", (requete("OPTIONS")[0], "access-control-allow-origin" in requete("OPTIONS")[2]), (405, False))
    eq("HEAD aussi, sans corps", requete("HEAD")[:2], (405, ""))
    eq("sans cle : 401 explicite", "Bearer" in requete("POST", {})[1], True)
    eq("en texte brut", requete("POST", {})[2]["content-type"], "text/plain; charset=utf-8")
    eq("jamais garde en cache", requete("POST", {})[2]["cache-control"], "no-store")
    eq("un hote etranger : 404", requete("POST", dict(BON, Host="evil.example"))[0], 404)
    eq("un en-tete de navigateur : 403", requete("POST", dict(BON, Origin="http://evil.example"))[0], 403)
    n = reveils()
    eq("bonne cle : 200", requete("POST", BON)[:2], (200, "Paquet de réveil envoyé à Serveur « Jeu »."))
    eq("par la commande wake, origine raccourci", APPELS[-1], ["wake", "--origine=raccourci", "pc"])
    eq("journalise sans la cle", JOURNAL[-1], "127.0.0.1 : réveil de pc (raccourci)")
    eq("un second appui aussitot n envoie rien", (requete("POST", BON)[:2], reveils()),
       ((200, "Réveil déjà envoyé il y a quelques secondes."), n + 1))
    eq("ressource sans MAC : 404 apres la cle", requete("POST", BON, chemin="/api/v1/reveil/sansmac")[0], 404)
    eq("sans la cle, elle reste muette : 401", requete("POST", {}, chemin="/api/v1/reveil/sansmac")[0], 401)
    eq("corps trop gros : 413", requete("POST", BON, corps=bytes(5000))[0], 413)
    eq("avec son message", requete("POST", BON, corps=bytes(5000))[1], "Requête trop volumineuse.")
    eq("longueur illisible : 413 aussi", requete("POST", dict(BON, **{"Content-Length": "-1"}))[0], 413)
    # Deux réveils déjà en cours : rien n'est envoyé, et la réservation de l'anti-rafale prise
    # par controler est levée, sinon le prochain essai serait pris pour une rafale.
    PORTE.en_cours.acquire()
    PORTE.en_cours.acquire()
    try:
        occupe = requete("POST", BON, chemin="/api/v1/reveil/nas", corps=b"{}")
    finally:
        PORTE.en_cours.release()
        PORTE.en_cours.release()
    eq("deux reveils en cours : 503, rien n est envoye", (occupe[:2], reveils()),
       ((503, "Le Pi est occupé, réessayez dans un instant."), n + 1))
    DOUBLURE["wake"] = "echec"
    try:
        rate = requete("POST", BON, chemin="/api/v1/reveil/nas")
    finally:
        DOUBLURE["wake"] = "ok"
    eq("apres le 503, l essai suivant part ; s il echoue : 500", (rate[:2], reveils()),
       ((500, ECHEC_ENVOI), n + 2))
    eq("le detail de l echec va au journal", ("Envoi impossible" in JOURNAL[-1], "nas" in JOURNAL[-1]), (True, True))
    eq("et pas dans la reponse", "Envoi impossible" in rate[1], False)
    eq("apres un echec, un nouvel essai n est pas pris pour une rafale",
       (requete("POST", BON, chemin="/api/v1/reveil/nas")[:2], reveils()), ((200, "Paquet de réveil envoyé à nas."), n + 3))
    # Une MAC ajoutée par le CLI à l'instant : le cache de trente secondes du panneau ne la
    # connaît pas encore. La porte relit « wg-pi json » au lieu de répondre « inconnue ».
    # Trouvé par le bout en bout (e2e.sh), où le panneau venait de remplir son cache.
    def vue_fraiche():
        vue = vue_porte()
        vue["ressources"].append({"id": "neuf", "libelle": "Ajouté à l'instant",
                                  "cible": "192.168.1.50", "mac": "aa:bb:cc:dd:ee:50"})
        return vue
    with app.cache_lock:
        app.cache["data"], app.cache["time"] = {"acces": vue_porte()}, time.time()
    VUE_JSON[0] = vue_fraiche
    try:
        eq("une MAC ajoutee a l instant est reconnue malgre le cache",
           (requete("POST", BON, chemin="/api/v1/reveil/neuf")[:2], reveils()),
           ((200, "Paquet de réveil envoyé à Ajouté à l'instant."), n + 4))
    finally:
        VUE_JSON[0] = vue_porte
        app.invalidate()
    # « wg-pi json » en échec : une panne (500, le texte fixe, une ligne au journal), jamais
    # « ressource inconnue » (404). Et l'anti-rafale n'est pas pris : l'essai suivant part.
    # Les réveils précédents sont d'abord sortis de l'anti-rafale.
    PORTE.derniers.clear()
    DOUBLURE["json"] = "echec"
    try:
        nj = len(JOURNAL)
        panne = requete("POST", BON)
    finally:
        DOUBLURE["json"] = "ok"
    eq("ressources illisibles : 500 et le texte fixe, rien n est envoye", (panne[:2], reveils()),
       ((500, ECHEC_ENVOI), n + 4))
    eq("avec une ligne au journal", (len(JOURNAL) - nj, "Lecture impossible" in JOURNAL[-1]), (1, True))
    eq("et l essai suivant n est pas pris pour une rafale", (requete("POST", BON)[:2], reveils()),
       ((200, "Paquet de réveil envoyé à Serveur « Jeu »."), n + 5))
    # wg-pi introuvable, ou une sortie qui n'est pas de l'UTF-8 : subprocess lève au lieu de
    # rendre un code d'erreur. C'est la même panne : 500 et le texte fixe. Sans quoi
    # l'exception sortait du gestionnaire, et le téléphone n'avait aucune réponse.
    for mode in ("absent", "binaire"):
        PORTE.derniers.clear()
        DOUBLURE["json"] = mode
        try:
            nj = len(JOURNAL)
            panne = requete("POST", BON)
        finally:
            DOUBLURE["json"] = "ok"
        eq(f"wg-pi json qui leve ({mode}) : 500 et le texte fixe, rien n est envoye",
           (panne[:2], reveils()), ((500, ECHEC_ENVOI), n + 5))
        eq(f"avec une ligne au journal ({mode})",
           (len(JOURNAL) - nj, "ressources illisibles" in JOURNAL[-1]), (1, True))
    # Hors de cache_lock : /api/state, interrogé en boucle, n'attend pas le « wg-pi json » que
    # la porte lance après chaque clé reconnue.
    LUES = []
    with app.cache_lock:
        lecteur = threading.Thread(target=lambda: LUES.append(app.ressources_reveillables()), daemon=True)
        lecteur.start()
        lecteur.join(timeout=3)
        sans_attendre = not lecteur.is_alive()
    lecteur.join(timeout=10)
    eq("la porte lit les ressources sans prendre cache_lock", (sans_attendre, "pc" in (LUES or [{}])[0]), (True, True))
    # Une source hors du réseau du VPN : connexion fermée sans un mot, et rien n'est consulté
    SERVEUR_PORTE.porte = app.Porte("10.8.0.0/24", "127.0.0.1", pause=0)
    try:
        nb = len(APPELS)
        eq("source hors VPN : fermee sans reponse", (requete("POST", BON)[0], len(APPELS)), (0, nb))
    finally:
        SERVEUR_PORTE.porte = PORTE
    # Le plafond : huit connexions muettes occupent toutes les places (leur gestionnaire attend
    # la ligne de requête) ; la neuvième est fermée aussitôt, sans réponse. Chacune rend sa
    # place en se fermant. « places._value » : le compte du sémaphore, lu pour attendre que
    # le serveur ait bien accepté les huit.
    muettes = [socket.create_connection(("127.0.0.1", PORT_PORTE[0]), timeout=5) for _ in range(8)]
    try:
        limite = time.monotonic() + 4
        while SERVEUR_PORTE.places._value and time.monotonic() < limite:
            time.sleep(0.02)
        eq("huit connexions en cours : la neuvieme est fermee sans reponse", requete("GET")[0], 0)
    finally:
        for s in muettes:
            s.close()
    limite = time.monotonic() + 5
    while SERVEUR_PORTE.places._value < SERVEUR_PORTE.places_max and time.monotonic() < limite:
        time.sleep(0.02)
    eq("les places sont rendues en se fermant", requete("GET")[0], 405)
    # IP_FREEBIND : la porte se lie à l'adresse du Pi dans le VPN même quand wg0 n'est pas
    # (encore) là. 192.0.2.1 (TEST-NET-1) n'est portée par aucune interface : sans l'option,
    # bind échoue (« Cannot assign requested address »).
    try:
        sans_wg0 = app.ServeurPorte(("192.0.2.1", 0), app.PorteHandler)
        sans_wg0.server_close()
        lie = True
    except OSError as e:
        lie = repr(e)
    eq("se lie a l adresse du VPN meme sans wg0 (IP_FREEBIND)", lie, True)
    eq("aucun en-tete CORS, sur aucune reponse", [h for h in EN_TETES_VUS if h.startswith("access-control-")], [])
    eq("la cle n est jamais journalisee", any("bonne-cle" in l for l in JOURNAL), False)
except Exception:
    echoues += 1
    print("  KO   exception pendant les essais de la porte :")
    traceback.print_exc(file=sys.stdout)
finally:
    if FIL_PORTE is not None:
        SERVEUR_PORTE.shutdown()
        FIL_PORTE.join(timeout=10)
    if SERVEUR_PORTE is not None:
        SERVEUR_PORTE.server_close()


# ---------------------------------------------------------------- la porte : porte_tick
# La porte s'ouvre et se ferme d'après web.conf, sans jamais lever : une porte qui ne peut
# pas écouter ne doit pas emporter le panneau. VPN_ADDR et VPN_NET sont lus à l'appel.
print("")
print("-- la porte : ouverte et fermee selon web.conf")
app.VPN_ADDR, app.VPN_NET = "127.0.0.1", "127.0.0.0/8"


def etat_neuf():
    return {"serveur": None, "port": None, "porte": None, "derniere_erreur": None}


ETAT = etat_neuf()
PORT_TICK = []
FIL_BOUCLE = []
ARRET = threading.Event()


def port_libre():
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]
    finally:
        s.close()


def connexion_possible(port):
    try:
        socket.create_connection(("127.0.0.1", port), timeout=2).close()
        return True
    except OSError:
        return False


def porte_tick_sans_cle():
    ecrire_conf(False, PORT_TICK[0])   # un port enregistré, mais aucune clé
    app.porte_tick(ETAT)
    return ETAT


def porte_tick_avec_cle():
    ecrire_conf(True, PORT_TICK[0])
    app.porte_tick(ETAT)
    return PORT_TICK[0]


def porte_tick_sans_cle_apres():
    ecrire_conf(False, PORT_TICK[0])
    app.porte_tick(ETAT)
    return PORT_TICK[0]


def ticks_sur_port_occupe(nombre):
    """« nombre » porte_tick vers un port déjà pris par une socket du test, avec un état neuf.
    Rend (lignes ajoutées au journal, serveur retenu), ou l'exception levée."""
    occupant = socket.socket()
    try:
        occupant.bind(("127.0.0.1", 0))
        occupant.listen(1)
        ecrire_conf(True, occupant.getsockname()[1])
        etat = etat_neuf()
        avant = len(JOURNAL)
        for _ in range(nombre):
            app.porte_tick(etat)
        return len(JOURNAL) - avant, etat["serveur"]
    except Exception as e:
        return repr(e)
    finally:
        occupant.close()


def porte_tick_port_occupe():
    return ticks_sur_port_occupe(1) == (1, None)


def nb_lignes_apres_deux_ticks_occupes():
    resultat = ticks_sur_port_occupe(2)
    return resultat[0] if isinstance(resultat, tuple) else resultat


def tick_reseau_invalide():
    """Un réseau du VPN illisible : Porte(...) lève ValueError, porte_tick ne doit pas."""
    app.VPN_NET = "pas-un-reseau"
    try:
        etat = etat_neuf()
        avant = len(JOURNAL)
        app.porte_tick(etat)
        app.porte_tick(etat)
        return len(JOURNAL) - avant, etat["serveur"]
    except Exception as e:
        return repr(e)
    finally:
        app.VPN_NET = "127.0.0.0/8"


try:
    PORT_TICK.append(port_libre())
    eq("sans cle, rien n ecoute", porte_tick_sans_cle()["serveur"], None)
    eq("ni sur le port enregistre", connexion_possible(PORT_TICK[0]), False)
    eq("avec cle, la porte ecoute", connexion_possible(porte_tick_avec_cle()), True)
    eq("et le dit au journal", JOURNAL[-1], "Porte du réveil à l'écoute sur 127.0.0.1:%d" % PORT_TICK[0])
    eq("elle repond comme la porte", requete("GET", port=PORT_TICK[0])[:2],
       (405, "Choisissez la méthode POST dans le raccourci."))
    nb = len(JOURNAL)
    app.porte_tick(ETAT)
    eq("un tick sans changement ne rouvre rien", (len(JOURNAL), ETAT["port"]), (nb, PORT_TICK[0]))
    eq("cle retiree, la porte se ferme", connexion_possible(porte_tick_sans_cle_apres()), False)
    # port deja occupe par une socket du test : aucune exception, une ligne dans JOURNAL
    eq("port occupe : journalise sans lever", porte_tick_port_occupe(), True)
    eq("une seule ligne pour la meme erreur repetee", nb_lignes_apres_deux_ticks_occupes(), 1)
    eq("reseau du VPN invalide : une ligne, sans lever", tick_reseau_invalide(), (1, None))
    # porte_boucle : porte_tick puis attente, jusqu'à l'arrêt ; la porte est refermée en sortant
    PORT_BOUCLE = port_libre()
    ecrire_conf(True, PORT_BOUCLE)
    FIL_BOUCLE.append(threading.Thread(target=app.porte_boucle, args=(ARRET, 0.05), daemon=True))
    FIL_BOUCLE[0].start()
    limite = time.monotonic() + 5
    while not connexion_possible(PORT_BOUCLE) and time.monotonic() < limite:
        time.sleep(0.05)
    eq("porte_boucle ouvre la porte", connexion_possible(PORT_BOUCLE), True)
    ARRET.set()
    FIL_BOUCLE[0].join(timeout=10)
    eq("et la referme a l arret", (FIL_BOUCLE[0].is_alive(), connexion_possible(PORT_BOUCLE)), (False, False))
except Exception:
    echoues += 1
    print("  KO   exception pendant les essais de porte_tick :")
    traceback.print_exc(file=sys.stdout)
finally:
    ARRET.set()
    for f in FIL_BOUCLE:
        f.join(timeout=10)
    if ETAT.get("serveur") is not None:
        ETAT["serveur"].shutdown()
        ETAT["serveur"].server_close()
eq("aucun fil ne reste apres les essais de la porte", fils_apres_arret(), FILS_APRES_IMPORT)

print("")
print("  %d réussi(s), %d échoué(s)" % (reussis, echoues))
sys.exit(1 if echoues else 0)
PYEOF

echo "-- Python du panneau, execute"
( cd "$TMP" && RAPIDE=$RAPIDE HASH_PBKDF2=$HASH_PBKDF2 python3 essai.py )
