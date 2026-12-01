<div align="center">

# WireGuard-RP

**Votre VPN WireGuard à la maison, sur Raspberry Pi, avec une installation entièrement guidée.**

Un seul script en français : il installe tout, crée les QR codes de vos appareils
et vous accompagne jusqu'à l'ouverture du port sur votre box.

[![ShellCheck](https://github.com/y0uls/WireGuard-RP/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/y0uls/WireGuard-RP/actions/workflows/shellcheck.yml)
![Raspberry Pi OS | Debian](https://img.shields.io/badge/Raspberry%20Pi%20OS%20%7C%20Debian-11%20%C3%A0%2013-A22846?logo=raspberrypi&logoColor=white)
![WireGuard](https://img.shields.io/badge/VPN-WireGuard-88171A?logo=wireguard&logoColor=white)
![Bash](https://img.shields.io/badge/script-bash-4EAA25?logo=gnubash&logoColor=white)
[![Licence MIT](https://img.shields.io/badge/licence-MIT-blue)](LICENSE)

```bash
curl -fsSL https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh | sudo bash
```

<img src="docs/panneau-appareils.png" width="820"
     alt="Le panneau web de wg-pi : chaque appareil sur une ligne, avec son débit en direct">

<sub>Le panneau web, servi par le Pi lui-même. Aucun service en ligne, aucun compte.</sub>

</div>

---

## Sommaire

- [Fonctionnalités](#fonctionnalités)
- [Prérequis](#prérequis)
- [Installation](#installation)
- [Aperçu](#aperçu)
- [Utilisation](#utilisation)
- [Interface web](#interface-web)
- [Connecter un appareil](#connecter-un-appareil)
- [Qui peut joindre quoi](#qui-peut-joindre-quoi)
- [Mise à jour](#mise-à-jour)
- [Sauvegarde et restauration](#sauvegarde-et-restauration)
- [Désinstallation](#désinstallation)
- [Dépannage](#dépannage)
- [Comment ça marche](#comment-ça-marche)
- [Pourquoi ce projet](#pourquoi-ce-projet)
- [Contribuer](#contribuer)
- [Licence](#licence)

## Fonctionnalités

- **Installation guidée en 7 étapes**, entièrement en français. Entrée accepte la réponse proposée.
- **Détection automatique** du réseau (adresse du Pi, box, adresse MAC), de l'IP publique et de
  l'opérateur (Orange, Free, SFR, Bouygues) pour adapter les conseils.
- **IP fixe du Pi** : explique comment la réserver dans la box, ou la fixe directement via NetworkManager.
- **DuckDNS intégré** (gratuit) si votre IP publique change : le nom est mis à jour toutes les 5 minutes.
- **Ouverture automatique du port via UPnP**, vérifiée toutes les 30 minutes. Si la box refuse, le
  script affiche le chemin des menus de *votre* box (Freebox, Livebox, box SFR, Bbox) avec les
  valeurs exactes à saisir.
- **QR code** pour chaque appareil, plus un fichier `.conf` et une image `.png` prêts à copier sur un PC.
- **Test en direct** : après l'installation, le script attend que votre téléphone se connecte et
  confirme que tout fonctionne.
- **Deux modes par appareil** : tout le trafic passe par la maison, ou seulement l'accès au réseau
  local (NAS, Home Assistant…).
- **DNS au choix** : box, Cloudflare, Quad9, ou Pi-hole / AdGuard Home s'il est détecté sur le Pi.
- **Commande `wg-pi`** pour gérer les appareils, faire un diagnostic complet, sauvegarder,
  restaurer et se mettre à jour.
- **Interface web moderne** (optionnelle) pour tout gérer depuis un navigateur, téléphone compris :
  débit en direct par appareil, ajout avec QR code, accès coupé ou rétabli d'un clic, renommage,
  téléchargement du fichier `.conf`, suppression.
- **Couper l'accès d'un appareil sans le supprimer** (téléphone perdu, accès prêté à un ami…), puis
  le rétablir sans rien reconfigurer.
- **Groupes et règles d'accès** pour décider qui peut joindre quoi : « les invités n'ont
  qu'Internet », « seule la famille atteint le NAS ». Essai à blanc avant d'appliquer, et
  retour en arrière automatique si vous ne confirmez pas.
- **Compte de consultation** pour l'interface web : un second mot de passe qui permet de
  regarder, pas de modifier.
- **Réveil à distance** (Wake-on-LAN) : un bouton dans le panneau, `sudo wg-pi wake`, ou une
  touche sur le téléphone relié au VPN, et le Pi réveille le PC de la maison. Un voyant dit
  s'il est allumé.
- **Réglages sûrs par défaut** : clé pré-partagée par appareil, IPv6 sans fuite, compatibilité
  Docker et UFW, mises à jour de sécurité automatiques en option.

## Prérequis

- Un Raspberry Pi sous **Raspberry Pi OS** ou **Debian 11, 12 ou 13** (les dérivés de Debian
  comme Ubuntu devraient fonctionner, sans garantie).
- Un accès SSH (ou un écran et un clavier) avec un compte qui peut utiliser `sudo`.
- Le Pi branché à la box, de préférence **en Ethernet**.
- L'accès à l'interface d'administration de la box.
- Une **IPv4 publique** : pas de CGNAT (voir [Dépannage](#dépannage)).

## Installation

Sur le Raspberry Pi, une seule commande :

```bash
curl -fsSL https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh | sudo bash
```

Ou, si vous préférez lire le script avant de le lancer :

```bash
curl -O https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh
chmod +x wg-pi.sh
sudo ./wg-pi.sh
```

<details>
<summary>Pas de <code>curl</code> (Debian minimale) ? Avec <code>wget</code></summary>

En une ligne :

```bash
wget -qO- https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh | sudo bash
```

Ou en téléchargeant d'abord le script :

```bash
wget -O wg-pi.sh https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh
chmod +x wg-pi.sh
sudo ./wg-pi.sh
```

</details>

L'assistant se déroule en 7 étapes :

| Étape | Ce qui se passe |
|:-:|---|
| 1 | Vérification du système et installation des paquets (`wireguard-tools`, `qrencode`, `iptables`…) |
| 2 | Détection du réseau local et choix pour garder une IP fixe au Pi |
| 3 | Adresse publique : IP, nom DuckDNS ou votre propre nom de domaine |
| 4 | Réglages du VPN : DNS, mode de routage, port, UPnP, mises à jour automatiques, puis récapitulatif |
| 5 | Génération des clés, configuration, pare-feu, démarrage du service |
| 6 | Ouverture du port sur la box (automatique ou guidée) |
| 7 | Création du premier appareil, QR code et test de connexion en direct |

**Ce qu'il vous reste à faire :**

1. Ouvrir le port UDP sur la box, si l'UPnP n'a pas fonctionné. Le script vous dit où cliquer.
2. Réserver l'adresse du Pi dans la box. Le script vous donne l'adresse MAC.
3. Installer l'application **WireGuard** sur le téléphone, scanner le QR code, **couper le Wi-Fi**
   et activer le tunnel.

<details>
<summary>Installation sans aucune question</summary>

Toutes les réponses par défaut sont acceptées. L'adresse publique est votre IP actuelle, sauf si
vous en précisez une avec `--endpoint`. DuckDNS ne peut pas être configuré dans ce mode.

```bash
curl -fsSL https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh | sudo bash -s -- install --yes --client telephone
```

| Option | Rôle |
|---|---|
| `--yes` | accepter toutes les réponses par défaut |
| `--endpoint <adresse>` | IP publique ou nom de domaine utilisé par les appareils |
| `--port <port>` | port UDP du VPN (par défaut `51820`) |
| `--client <nom>` | nom du premier appareil (par défaut `telephone`) |

</details>

## Aperçu

Exemple avec une Livebox (extraits) :

```text
━━━━ Étape 3/7 — Comment vos appareils trouveront votre maison ━━━━

➜ Recherche de votre adresse IP publique…
   IP publique            86.xxx.xxx.xxx
   Opérateur              Orange / Sosh

Chez Orange, l'IP publique change de temps en temps (redémarrage de la Livebox…).
→ Un nom gratuit DuckDNS évite que le VPN tombe en panne ce jour-là.

? Quelle adresse vos appareils doivent-ils utiliser pour joindre la maison ?
    1) Mon IP publique (86.xxx.xxx.xxx)
    2) Un nom gratuit DuckDNS (xxx.duckdns.org) mis à jour automatiquement — je vous guide
    3) J'ai déjà un nom de domaine / DynDNS (xxxx.freeboxos.fr, No-IP…)
?   Votre choix [2]
```

```text
━━━━ Étape 6/7 — Ouvrir le port sur votre box ━━━━

Connectez-vous à votre Livebox depuis un appareil de la maison :
   http://192.168.1.1 (identifiant « admin », mot de passe sur l'étiquette de la box)

① Ouvrir le port du VPN — Paramètres avancés › Réseau › NAT/PAT (règle personnalisée)
   Nom / application      WireGuard
   Protocole              UDP (pas TCP)
   Port externe           51820
   Port interne           51820
   Appareil / IP          192.168.1.50 (raspberrypi)

② Réserver l'adresse du Pi — Paramètres avancés › Réseau › DHCP › Baux DHCP statiques
   Appareil (adresse MAC) dc:a6:32:xx:xx:xx (raspberrypi)
   Adresse IP             192.168.1.50
```

```text
$ sudo wg-pi list

  Serveur : ● actif — chezmoi-vpn.duckdns.org:51820 — réseau 10.8.0.0/24

  APPAREIL         IP VPN        REÇU      ENVOYÉ     DERNIÈRE CONNEXION
  telephone        10.8.0.2      2.2Mo     18Mo       ● connecté (37.xxx.xxx.xxx:51023)
  pc-portable      10.8.0.3      0o        0o         jamais

➜ 2 appareil(s), dont 1 connecté(s) en ce moment.
```

```text
$ sudo wg-pi access show

━━━━ Accès ━━━━

✔ Filtrage actif : seul ce qui est autorisé ci-dessous passe.

Groupe « Ma famille » (famille)
   appareils       pc-portable telephone
   peut joindre    Internet (tous protocoles)
                   Le réseau de la maison (192.168.1.0/24) (tous protocoles)
                   Le NAS (192.168.1.20) (tcp 445, 5000-5001)

Groupe « Invités » (invites)
   appareils       tablette-amis
   peut joindre    Internet (tous protocoles)

Groupe « Tous les appareils » (tous, automatique)
   appareils       telephone pc-portable tablette-amis
   peut joindre    rien : aucune règle ne concerne ce groupe

Ports en écoute sur le Pi (joignables depuis le VPN) : 22 443 51820
   Un service publié sur toutes les interfaces, par exemple un conteneur Docker,
   est atteignable par chacun de vos appareils du VPN.
```

## Utilisation

Une fois l'installation terminée, tout se gère avec la commande `wg-pi` :

| Commande | Rôle |
|---|---|
| `sudo wg-pi` | menu interactif |
| `sudo wg-pi add [nom] [--split\|--full]` | ajouter un appareil et afficher son QR code |
| `sudo wg-pi remove [nom]` | supprimer un appareil |
| `sudo wg-pi disable [nom]` | couper l'accès d'un appareil sans le supprimer |
| `sudo wg-pi enable [nom]` | rétablir l'accès d'un appareil |
| `sudo wg-pi rename [nom] [nouveau]` | renommer un appareil (rien à changer sur l'appareil) |
| `sudo wg-pi list` | appareils, trafic, groupes et état des connexions |
| `sudo wg-pi qr [nom]` | réafficher le QR code d'un appareil |
| `sudo wg-pi wake [nom]` | réveiller une machine de la maison (Wake-on-LAN) ; sans nom, les machines réveillables et leur état — voir [Réveiller une machine éteinte](#réveiller-une-machine-éteinte-depuis-le-vpn) |
| `sudo wg-pi check` | diagnostic complet |
| `sudo wg-pi box` | rappel de la configuration de la box |
| `sudo wg-pi upnp` · `on` · `off` | ouverture du port : automatique (UPnP) ou à la main |
| `sudo wg-pi endpoint [adresse]` | changer l'adresse publique : sans adresse, menu (IP, DuckDNS, nom de domaine) ; avec une adresse, IP ou nom fixe |
| `sudo wg-pi backup` | sauvegarder la configuration, clés comprises |
| `sudo wg-pi restore <fichier>` | restaurer une sauvegarde |
| `sudo wg-pi web [off\|password\|port N]` | activer ou désactiver l'interface web, changer son mot de passe ou son port |
| `sudo wg-pi web lecture-seule [off]` | second mot de passe qui permet de regarder, pas de modifier |
| `sudo wg-pi web cle-reveil [--choisir\|off]` | clé du raccourci de réveil sur le téléphone : générée, choisie, ou supprimée |
| `sudo wg-pi group …` | groupes d'appareils — voir [Qui peut joindre quoi](#qui-peut-joindre-quoi) |
| `sudo wg-pi resource …` | appareils de la maison que vos règles peuvent citer |
| `sudo wg-pi access …` | règles d'accès : qui peut joindre quoi, sur quels ports |
| `sudo wg-pi update` | mettre à jour wg-pi depuis ce dépôt |
| `sudo wg-pi uninstall` | tout désinstaller |
| `sudo wg-pi help` | aide complète |

Sans nom, `remove` et `qr` vous proposent la liste des appareils, et `add` vous demande le nom.
Un nom fait de 1 à 15 caractères parmi lettres, chiffres, `-` et `_`.

Sans option, un nouvel appareil utilise le mode choisi à l'installation.

```bash
sudo wg-pi add tablette           # mode choisi à l'installation
sudo wg-pi add pc-portable --full # tout le trafic passe par la maison
sudo wg-pi add nas-acces --split  # seulement l'accès au réseau de la maison
```

`--yes` confirme automatiquement `remove` et `uninstall`, ce qui est pratique dans un script.

## Interface web

Tout ce que fait la commande `wg-pi` est aussi possible depuis un navigateur, sur un
ordinateur ou sur le téléphone. Le panneau est rangé en cinq onglets.

**Appareils** — chacun sur une ligne : qui est connecté (point vert), d'où, depuis quand,
**débit en direct** (↓ ↑) sur fond de sa courbe, totaux échangés. Un interrupteur coupe ou
rétablit son accès sans le supprimer ; un bouton ouvre sa **fiche d'accès** — ce qu'il peut
joindre, ce qui peut le joindre, sur quels ports, la réponse directe à « qu'est-ce que la
tablette des enfants peut atteindre ? ». Nouvel appareil en deux clics avec son **QR code**
affiché aussitôt, téléchargement du `.conf` sans passer par `scp`, renommage, suppression,
recherche et tri.

**Groupes** — créez un groupe, mettez-y des appareils, retirez-les d'un clic. Déclarez aussi
vos **ressources** : le NAS, une imprimante, la box… nommées une fois pour leur donner accès
ensuite.

![L'onglet Groupes : trois groupes d'appareils et trois ressources de la maison](docs/panneau-groupes.png)

**Accès** — le tableau de ce que chaque groupe peut joindre et sur quels ports, les cases
hachurées signalant ce qui n'est pas autorisé ; la liste des règles une par une, avec leur
suppression ; et le bouton qui **active ou coupe le filtrage**, avec le même filet de
sécurité qu'en ligne de commande (voir [Qui peut joindre quoi](#qui-peut-joindre-quoi)).

![L'onglet Accès : la matrice des droits et la liste des règles](docs/panneau-acces.png)

**Carte** — vos appareils à gauche, le Pi au centre, ce qu'ils peuvent joindre à droite. Le
trait reliant chaque appareil au Pi **s'anime au rythme de son débit réel**. Un clic sur un
appareil ou une destination n'affiche plus que ce qui le concerne — le tracé traverse le Pi
et continue jusqu'aux destinations autorisées, pour répondre à « et ensuite, qu'est-ce qu'il
atteint ? ».

![L'onglet Carte : un appareil sélectionné, et tout ce qu'il peut joindre](docs/panneau-carte.png)

**Serveur** — la clé publique (copiable), le port, le DNS, l'IPv6, le keepalive, le réseau de
la maison, la version, et la clé du **réveil depuis le téléphone**. L'essentiel — adresse
publique, réseau du VPN, appareils connectés — reste affiché en permanence au-dessus des
onglets, avec, dès qu'une ressource a une adresse MAC, la carte **Réveil à distance** et
son bouton « Réveiller » (voir
[Réveiller une machine éteinte](#réveiller-une-machine-éteinte-depuis-le-vpn)).

Thème clair, sombre ou automatique, affichage adapté au téléphone.

Pour l'activer, y compris sur une installation existante après `sudo wg-pi update` :

```bash
sudo wg-pi web
```

Choisissez un mot de passe (8 caractères minimum), puis ouvrez l'adresse affichée :

- `https://<adresse du Pi>`, ou `https://raspberrypi.local` avec le nom de votre Pi ;
- depuis l'extérieur, en passant par le VPN : `https://10.8.0.1`.

Le panneau utilise le port HTTPS standard (443) s'il est libre. Si un autre programme l'occupe
déjà (Pi-hole v6, serveur web…), il prend automatiquement le port 51821, et l'adresse devient
`https://<adresse du Pi>:51821`. Pour changer de port à tout moment, par exemple
`sudo wg-pi web port 443`.

> [!NOTE]
> La première fois, le navigateur affiche un avertissement de sécurité. C'est normal : le
> certificat HTTPS a été créé par le Pi lui-même. Choisissez **Paramètres avancés** puis
> **Continuer vers le site**.

**Sécurité**
- Le panneau refuse toute connexion venue d'une adresse **publique** : **il n'y a rien à ouvrir
  sur la box, et il ne faut surtout pas le faire**. En pratique cela veut dire votre réseau de la
  maison et votre VPN ; la règle exacte est « toute adresse privée », donc un appareil posé sur un
  autre réseau privé du Pi — un VLAN invités, un conteneur — atteint la page de connexion, qui
  demande un mot de passe et bloque après cinq essais.
- Il est servi en HTTPS et protégé par un mot de passe stocké haché. Les sessions sont protégées
  contre le CSRF, et l'accès est bloqué 5 minutes après 5 essais ratés.
- Il ne fait qu'appeler la commande `wg-pi` : le terminal et le navigateur voient toujours les mêmes
  appareils.
- Il ne demande que Python, déjà présent sur Raspberry Pi OS, sans Docker ni dépendance à
  télécharger.

| Commande | Rôle |
|---|---|
| `sudo wg-pi web` | activer (ou réafficher l'adresse) |
| `sudo wg-pi web password` | changer le mot de passe (déconnecte les sessions ouvertes) |
| `sudo wg-pi web port <numéro>` | changer de port (retour automatique à l'ancien en cas d'échec) |
| `sudo wg-pi web lecture-seule` | créer un compte de consultation (voir ci-dessous) |
| `sudo wg-pi web lecture-seule off` | le supprimer |
| `sudo wg-pi web cle-reveil` · `--choisir` · `off` | générer, choisir ou supprimer la clé du raccourci de réveil (voir [Réveiller une machine éteinte](#réveiller-une-machine-éteinte-depuis-le-vpn)) |
| `sudo wg-pi web off` | désactiver |

**Un compte pour regarder sans toucher**

`sudo wg-pi web lecture-seule` crée un **second mot de passe**. Qui s'en sert voit tout —
les appareils, les débits, les accès — mais ne peut rien modifier : ni ajouter ou supprimer
un appareil, ni couper un accès. Les fichiers `.conf` et les QR codes ne sont pas non plus
téléchargeables, car ils contiennent la clé privée de l'appareil. Pratique pour montrer
l'installation, ou pour que quelqu'un vérifie que le VPN tourne sans pouvoir y toucher.
Il peut en revanche **réveiller** une machine de la maison : cela ne change aucun réglage.

Le mot de passe doit être différent de celui de l'administrateur : wg-pi refuse de
l'enregistrer sinon, car il donnerait l'accès complet sans le dire.

## Connecter un appareil

**Téléphone ou tablette** : installez l'application WireGuard
([Android](https://play.google.com/store/apps/details?id=com.wireguard.android) /
[iOS](https://apps.apple.com/app/wireguard/id1441195209)), puis **+** › **Scanner un code QR**.

**Ordinateur** : la configuration est copiée dans `~/wireguard-clients/` sur le Pi. Récupérez-la
en tapant la commande **sur l'ordinateur**, pas sur le Pi. Le script l'affiche avec votre
utilisateur et l'adresse du Pi.

Windows (PowerShell), le fichier arrive dans Téléchargements :

```bash
scp utilisateur@192.168.1.50:wireguard-clients/pc-portable.conf $HOME\Downloads\
```

Mac / Linux, le fichier arrive dans le dossier personnel :

```bash
scp utilisateur@192.168.1.50:wireguard-clients/pc-portable.conf ~/
```

La première fois, répondez `yes` (en entier) à la question sur l'empreinte du Pi, puis tapez le
mot de passe de votre utilisateur sur le Pi. Importez ensuite le fichier dans l'application
[WireGuard](https://www.wireguard.com/install/) avec **Importer un tunnel depuis un fichier**, et
supprimez-le de l'ordinateur une fois importé : il contient la clé privée de l'appareil.

> [!IMPORTANT]
> Pour tester, utilisez la **4G/5G** et non le Wi-Fi de la maison : beaucoup de box ne savent pas
> renvoyer vers elles-mêmes une connexion qui part de chez vous.

## Qui peut joindre quoi

Par défaut, un appareil connecté au VPN atteint **tout** : le réseau de la maison, le Pi
lui-même et Internet. C'est simple, et c'est souvent ce qu'on veut. Mais si vous prêtez un
accès à un ami, ou si la tablette des enfants est sur le VPN, vous préférerez sans doute
qu'ils n'atteignent pas le NAS.

L'idée tient en trois mots : des **groupes** d'appareils, des **ressources** de la maison,
et des **règles** qui disent qui peut joindre quoi.

Tout ce qui suit se fait **aussi depuis le panneau web**, dans les onglets « Groupes » et
« Accès » : créer un groupe, y mettre des appareils, déclarer une ressource, ajouter ou
supprimer une règle, activer ou couper le filtrage. Les commandes restent utiles pour aller
vite, ou quand le panneau n'est pas installé.

Les règles portent sur ce qui **traverse** le Pi : le réseau de la maison, Internet, les
autres appareils du VPN. Ce que le Pi **héberge lui-même** — SSH, le panneau web, un
Pi-hole installé directement sur le Pi — reste joignable par tous vos appareils du VPN,
quelles que soient vos règles : ces connexions s'arrêtent au Pi, elles ne le traversent
pas.

> [!IMPORTANT]
> Un **conteneur Docker** fait exception, même si son port est publié sur le Pi. Docker
> réécrit l'adresse de destination puis laisse le Pi **router** le paquet jusqu'au
> conteneur : il traverse donc le Pi, et vos règles s'y appliquent. Déclarez le conteneur
> comme une ressource et autorisez-le :
>
> ```bash
> sudo wg-pi resource add pihole 172.18.0.5 --libelle="Pi-hole"
> sudo wg-pi access allow tous res:pihole --proto=tcpudp --ports=53
> ```

### Un exemple complet

```bash
sudo wg-pi group add invites --libelle="Invités"
sudo wg-pi group add famille --libelle="Ma famille"
sudo wg-pi group join tablette-amis invites
sudo wg-pi group join telephone famille

sudo wg-pi resource add nas 192.168.1.20 --libelle="Le NAS"

sudo wg-pi access allow invites internet                        # les invités : Internet seulement
sudo wg-pi access allow famille maison                          # la famille : tout le réseau
sudo wg-pi access allow famille res:nas --proto=tcp --ports=445 # et les partages du NAS

# Les mêmes ports en TCP et en UDP, en UNE règle plutôt que deux à tenir à jour :
sudo wg-pi access allow famille res:nas --proto=tcpudp --ports=27015,27036

# Ajouter un port à une règle existante, sans retaper la liste.
# « sudo wg-pi access list » donne les identifiants.
sudo wg-pi access set p3 --ports=445,139

# Réveiller un PC éteint (Wake-on-LAN) : la MAC suffit pour le bouton du panneau et pour
# « sudo wg-pi wake pc-jeu ». La règle sur le port 9 ne sert qu'au réveil lancé par une
# application du téléphone, comme Moonlight.
sudo wg-pi resource add pc-jeu 192.168.1.18 --mac=aa:bb:cc:dd:ee:ff
sudo wg-pi access allow famille res:pc-jeu --proto=udp --ports=9

# Une machine a changé d'adresse : toutes les règles qui la citent suivent.
sudo wg-pi resource add nas 192.168.1.25
```

> [!TIP]
> Une adresse seule désigne **une** machine ; une adresse suivie de `/24` désigne **tout le
> réseau**. `192.168.1.20/24`, qu'on recopie volontiers depuis les réglages réseau de sa
> machine, voudrait donc dire « les 254 machines de 192.168.1.0/24, box comprise ». wg-pi
> refuse cette écriture ambiguë et vous demande laquelle des deux vous voulez.

> [!IMPORTANT]
> Si vos appareils utilisent le **DNS de votre box** — c'est ce qui est proposé par défaut à
> l'installation — la règle « Internet seulement » le refuse aussi, car la box fait partie du
> réseau de la maison. Les invités auraient Internet, mais plus aucun nom de site ne se
> résoudrait. Autorisez-leur le DNS :
>
> ```bash
> sudo wg-pi resource add dns 192.168.1.1 --libelle="Le DNS de la box"
> sudo wg-pi access allow invites res:dns --proto=udp --ports=53
> sudo wg-pi access allow invites res:dns --proto=tcp --ports=53
> ```
>
> en remplaçant `192.168.1.1` par l'adresse de votre box. Avec un DNS public (Cloudflare,
> Quad9) ou un Pi-hole sur le Pi, il n'y a rien à faire. `wg-pi access on` vous prévient de
> toute façon si une de vos règles tombe dans ce piège.

Puis, pour voir le résultat avant d'y toucher :

```bash
sudo wg-pi access show
```

Rien n'est encore appliqué à ce stade : les groupes et les règles sont enregistrés, mais le
trafic n'est pas filtré. C'est volontaire, vous pouvez tout préparer tranquillement.

### Activer, et le filet de sécurité

`access plan` affiche les autorisations telles qu'elles seront posées, et ne change rien :

```bash
sudo wg-pi access plan
```

Relisez la liste. Si un appareil qui vous sert tous les jours n'y apparaît nulle part, c'est
qu'il n'est dans aucun groupe autorisé : corrigez avant d'aller plus loin.

> [!NOTE]
> `access on` refuse de s'activer tant qu'aucune règle n'est enregistrée : le filtrage ne
> laisse passer que ce qui est autorisé, il couperait donc tout. Posez d'abord une base
> large, puis resserrez :
>
> ```bash
> sudo wg-pi access allow tous internet
> sudo wg-pi access allow tous maison
> ```

Quand la liste vous convient, activez — de préférence avec le Pi à portée de main, pas à
distance pendant les vacances :

```bash
sudo wg-pi access on
```

> [!IMPORTANT]
> Après `access on`, vous avez **deux minutes** pour confirmer. Sans confirmation, tout
> revient automatiquement à l'état précédent. Vérifiez donc tout de suite que vos appareils
> fonctionnent encore, puis lancez `sudo wg-pi access confirm`. Si quelque chose ne va plus,
> `sudo wg-pi access off` — ou ne faites rien et attendez.

Le SSH **vers le Pi** est accepté quoi qu'il arrive, et aucune règle ne peut le retirer :
vous ne pouvez pas vous enfermer dehors avec une règle maladroite. Le SSH vers un autre
appareil de la maison, lui, dépend de vos règles comme le reste.

Tant que vous n'avez pas confirmé, le filet reste tendu : il se remet en place même après un
redémarrage du Pi, parce que le premier réflexe quand on se coupe l'accès est justement de
redémarrer. Une fois `access confirm` passé, c'est réglé pour de bon et vous n'avez plus à y
penser.

### Les commandes

| Commande | Rôle |
|---|---|
| `sudo wg-pi group list` | les groupes et ce qu'ils contiennent |
| `sudo wg-pi group add <nom> [--libelle="…"]` | créer un groupe |
| `sudo wg-pi group rm <nom>` | supprimer un groupe |
| `sudo wg-pi group join <appareil> <groupe>` | mettre un appareil dans un groupe |
| `sudo wg-pi group leave <appareil> <groupe>` | l'en retirer |
| `sudo wg-pi group set <appareil> <g1,g2,…>` | fixer d'un coup la liste de ses groupes |
| `sudo wg-pi resource add <nom> <ip\|réseau> [--libelle="…"] [--mac=…]` | déclarer un appareil de la maison, changer son adresse, ou activer son réveil à distance |
| `sudo wg-pi resource list` · `resource rm <nom>` | lister, supprimer |
| `sudo wg-pi access show` | ce que chaque groupe peut joindre |
| `sudo wg-pi access list` | les règles, une par une |
| `sudo wg-pi access allow <groupe> <destination> [options]` | autoriser un accès |
| `sudo wg-pi access set <id> [options]` | modifier une règle sans la ressaisir |
| `sudo wg-pi access rm <id>` | supprimer une règle |
| `sudo wg-pi access plan` | essai à blanc, sans rien appliquer |
| `sudo wg-pi access on` · `confirm` · `off` | activer, confirmer, désactiver |
| `sudo wg-pi access check` | vérifier la cohérence |

### Mises à jour

Le panneau web porte un rouage en haut à droite : il dit la version installée, celle du
dépôt, les paquets du système en attente, et met à jour wg-pi en un clic. En ligne de
commande :

| Commande | Ce qu'elle fait |
|---|---|
| `sudo wg-pi update` | installer la dernière version de wg-pi (vos réglages ne changent pas) |
| `sudo wg-pi maj-auto on` · `off` | activer ou désactiver les mises à jour de **sécurité** du système |
| `sudo wg-pi check` | état complet, dont les mises à jour en attente et les redémarrages demandés |

> [!TIP]
> `maj-auto on` confie les correctifs de sécurité du système à Debian lui-même
> (`unattended-upgrades`). C'est la protection qui demande le moins d'attention : la
> plupart des failles exploitées le sont des mois après leur correctif.

Certaines mises à jour — le noyau, la bibliothèque C, systemd — ne prennent effet qu'au
redémarrage. Tant qu'il n'a pas eu lieu, le panneau l'affiche en bandeau sur **tous** ses
écrans, et `sudo wg-pi check` le dit aussi. Un `sudo reboot` suffit.

### Réveiller une machine éteinte depuis le VPN

Donnez son adresse MAC à une ressource, et le Pi saura la réveiller (Wake-on-LAN). C'est
**le Pi lui-même** qui envoie le paquet de réveil, en diffusion sur le réseau de la maison :
la carte dont la MAC figure dans le paquet se réveille, quelle que soit l'adresse IP de la
machine. Aucune règle d'accès n'est nécessaire pour cela.

```bash
sudo wg-pi resource add pc-jeu 192.168.1.18 --libelle="PC de jeu" --mac=aa:bb:cc:dd:ee:ff
```

Dans le panneau, c'est le champ « Réveil à distance » de la ressource (onglet Groupes,
section Ressources). `--mac=` sans valeur retire le réveil. Avant tout, préparez le PC :
voir [Préparer le PC](#préparer-le-pc) plus bas.

La machine doit être sur le même réseau que le Pi : un paquet de réveil diffusé ne traverse
ni un routeur, ni un VLAN séparé.

#### Le bouton du panneau

Dès qu'une ressource a une MAC, une carte **Réveil à distance** apparaît sur la page
principale, au-dessus des onglets : une ligne par machine, avec un bouton **Réveiller** et
un voyant qui se met à jour tout seul. Le même bouton et le même voyant figurent sur la
tuile de la ressource, dans l'onglet Groupes.

| Voyant | Ce qu'il veut dire |
|---|---|
| allumé | la machine répond, avec la MAC que vous avez donnée |
| éteint | personne ne répond à son adresse |
| une autre machine répond à cette adresse | une autre carte occupe l'adresse : souvent l'autre carte du même PC (Wi-Fi au lieu d'Ethernet), ou un bail que la box a redonné. Vérifiez la MAC, ou réservez l'adresse de la machine dans la box |
| état inconnu | la ressource est un réseau, ou elle est hors du réseau de la maison, ou le Pi n'a pas pu interroger le réseau |

Après un clic, le voyant est relu toutes les trois secondes pendant deux minutes : vous
voyez la machine passer à « allumé » sans recharger la page. Le compte de consultation peut
aussi réveiller une machine : cela ne change aucun réglage.

#### La commande

```bash
sudo wg-pi wake            # les machines réveillables et leur état
sudo wg-pi wake pc-jeu     # réveiller celle-ci (ou : sudo wg-pi reveiller pc-jeu)
```

Le menu de `sudo wg-pi` la propose aussi (choix 15). Elle annonce « paquet de réveil
envoyé », jamais « machine réveillée » : le Pi sait seulement que le paquet est parti. Le
voyant, ou `sudo wg-pi wake` quelques instants plus tard, vous dit si la machine a démarré.

#### D'une touche sur le téléphone

Un raccourci sur le téléphone — l'app **Raccourcis** sur iPhone, **HTTP Shortcuts** sur
Android — demande au Pi de réveiller la machine. Il est protégé par une **clé de réveil**,
qui ne sert qu'à cela : elle ne permet ni de se connecter au panneau, ni de voir vos
machines, ni de rien modifier.

1. Dans le panneau, onglet **Serveur**, section « Réveil depuis le téléphone » : **Générer
   une clé** (conseillé), ou **Choisir ma clé** — 12 à 128 caractères, sans espace ni
   accent, différente de vos mots de passe du panneau. Une clé générée ne s'affiche
   **qu'une fois** : copiez-la aussitôt. En ligne de commande : `sudo wg-pi web cle-reveil`
   (ou `sudo wg-pi web cle-reveil --choisir`).
2. L'onglet donne l'adresse de chaque machine, par exemple
   `http://10.8.0.1:51822/api/v1/reveil/pc-jeu`, et la **marche à suivre** sur le
   téléphone. `10.8.0.1` est l'adresse du Pi dans le VPN ; le port est 51822, ou le suivant
   s'il était déjà pris.

Sur **iPhone ou iPad**, dans l'app Raccourcis, trois actions :

1. « Régler le VPN » → **Connecter**, sur le tunnel wg-pi ;
2. « Obtenir le contenu de l'URL » : l'adresse de la machine, méthode **POST**, en-tête
   `Authorization` = `Bearer <votre clé>` ;
3. « Afficher la notification », avec le résultat.

Sur **Android**, dans l'app HTTP Shortcuts :

1. créez le raccourci en important la commande cURL que donne le panneau :
   `curl -X POST -H "Authorization: Bearer <votre clé>" http://10.8.0.1:51822/api/v1/reveil/pc-jeu` ;
   pour l'essayer avant, lancez-la depuis un appareil relié au VPN (un portable connecté au
   VPN, par exemple), jamais depuis le Pi lui-même : la porte refuse ce qui ne vient pas du
   réseau du VPN, et le trafic du Pi n'en vient pas (curl affiche alors « Empty reply ») ;
2. affichez la réponse en notification ;
3. activez le « VPN permanent » pour WireGuard (Paramètres › Réseau › VPN), ou touchez la
   tuile WireGuard avant le raccourci ;
4. sur Android 17 et plus, acceptez l'accès au réseau local (ou activez-le dans
   HTTP Shortcuts › Dépannage).

Le Pi répond par une courte phrase que le téléphone affiche telle quelle : « Paquet de
réveil envoyé à PC de jeu. », « Clé de réveil incorrecte. », « Choisissez la méthode POST
dans le raccourci. »…

> [!IMPORTANT]
> Le raccourci passe **toujours par le VPN, même à la maison** : l'adresse `10.8.0.1`
> n'existe que dans le tunnel, et rien n'écoute pour lui sur le réseau de la maison. Si
> votre box ne sait pas joindre son propre VPN depuis chez vous, réveillez la machine depuis
> la carte « Réveil à distance » du panneau, ou avec Moonlight en Wi-Fi.

**Sécurité du raccourci**
- La porte du raccourci n'écoute que sur l'adresse du Pi dans le VPN, et refuse tout
  appareil qui n'est pas du VPN : rien à ouvrir sur la box. Elle parle en HTTP simple,
  parce que l'iPhone refuse le certificat créé par le Pi ; c'est le tunnel WireGuard qui
  chiffre l'échange. Si UFW est actif, wg-pi y autorise la porte, depuis le VPN seulement.
- Le Pi ne garde que l'empreinte de la clé. Cinq clés fausses depuis un même appareil le
  bloquent cinq minutes, sans rien changer à la connexion au panneau.
- Un raccourci synchronisé par iCloud ou partagé emporte la clé avec lui. Ne la mettez
  jamais dans un QR code ni dans un lien d'import.
- Une nouvelle clé, générée ou choisie, remplace l'ancienne (le panneau demande
  confirmation) : les raccourcis déjà installés cessent de marcher jusqu'à leur mise à
  jour. **Supprimer la clé** (ou `sudo wg-pi web cle-reveil off`) referme la porte ; le
  bouton du panneau, lui, continue de marcher. `sudo wg-pi web off` referme aussi la porte
  en gardant la clé, et `sudo wg-pi web on` la rouvre.

#### Avec Moonlight, ou une autre application du téléphone

Moonlight sait aussi réveiller le PC. Le paquet part alors **du téléphone** et traverse le
tunnel ; si le filtrage est actif, il lui faut une règle (dans le panneau : **Nouvelle
règle**, modèle « Réveil à distance ») :

```bash
sudo wg-pi group add gaming --libelle="Jeu"
sudo wg-pi group join telephone gaming
sudo wg-pi access allow gaming res:pc-jeu --proto=udp --ports=9
```

Le port 9 est celui qu'utilisent Moonlight et la plupart des applications. Ce chemin est
moins fiable que le bouton : le paquet n'arrive à la carte que si l'adresse visée par
l'application est la bonne. Un PC à deux cartes réseau, ou une application qui a retenu
l'adresse de l'autre carte, et rien ne se passe. Le bouton, la commande et le raccourci
n'ont pas ce problème.

<details><summary>Pourquoi une adresse MAC est nécessaire sur ce chemin</summary>

Une machine endormie ne répond plus aux appels du réseau. Votre Pi ne sait donc pas à
quelle carte livrer le paquet de réveil venu du téléphone, et le jette avant même
d'arriver aux règles.

Donner la MAC permet au Pi de figer l'association adresse → carte. Elle prend effet tout de
suite, et se repose toute seule à chaque démarrage du Pi : vous n'avez rien à refaire.

Trois adresses sont refusées, parce qu'une erreur d'un seul octet y serait sans retour :
votre box, le Pi lui-même, et tout ce qui est hors du réseau de la maison. Une adresse
figée ne se réapprend jamais — sur la passerelle, le Pi perdrait Internet définitivement.

</details>

#### Préparer le PC

Un PC éteint n'écoute le réseau que si on le lui a demandé. Une fois pour toutes :

- **Dans le BIOS (ou l'UEFI)** : activez le réveil par le réseau (« Wake on LAN », « Power
  On by PCI-E »… selon la carte mère), et **désactivez l'option ErP** (ou « EuP ») : elle
  coupe l'alimentation de la carte réseau quand le PC est éteint.
- **Dans Windows** : désactivez le **démarrage rapide** (Panneau de configuration › Options
  d'alimentation › Choisir l'action des boutons d'alimentation, décochez « Activer le
  démarrage rapide »). Avec lui, « Arrêter » n'éteint pas vraiment le PC, et la carte
  réseau n'est souvent pas prête à recevoir le paquet de réveil.
- **Sur la carte réseau** (Gestionnaire de périphériques, propriétés de la carte
  Ethernet) : onglet Avancé, activez « Wake on Magic Packet » (le nom varie un peu selon
  la carte) ; onglet Gestion de l'alimentation, cochez « Autoriser ce périphérique à sortir
  l'ordinateur du mode veille ».
- **Donnez la MAC de la carte filaire.** Une carte Wi-Fi ne sait presque jamais réveiller
  un PC éteint, et sur un PC qui a les deux, c'est l'erreur la plus courante. Sous Windows,
  `ipconfig /all` la donne à la ligne « Adresse physique » de la carte Ethernet (les tirets
  sont acceptés). Depuis le Pi, pendant que le PC est **allumé** :

  ```bash
  ip neigh show 192.168.1.18
  ```

Réservez aussi l'adresse du PC dans la box : si une autre machine récupère son bail, le
voyant dira « une autre machine répond à cette adresse ».

> [!NOTE]
> **Limite du voyant.** Certaines cartes répondent au réseau **à la place d'un PC en
> veille** (« ARP offload ») : le voyant affiche alors « allumé » alors que le PC dort. Un
> PC **éteint**, lui, ne répond jamais. Si votre carte propose l'option « ARP Offload »
> (onglet Avancé), la désactiver rend le voyant exact.

Un doute ? `sudo wg-pi check` fait le point : machines réveillables, interface du Pi et sa
liaison, clé, porte du raccourci à l'écoute, autorisation UFW.

### Destinations et options des règles

Les destinations possibles :

| Destination | Ce qu'elle couvre |
|---|---|
| `tout` | **Tout le trafic** : Internet, la maison, le Pi, et les autres appareils du VPN |
| `internet` | Internet seulement — ni la maison, ni un autre réseau local du Pi, ni les autres appareils |
| `maison` | le réseau de la maison |
| `pi` | les services du Pi lui-même |
| `res:<ressource>` | une machine ou un réseau que vous avez nommé |
| `grp:<groupe>` | les appareils d'un groupe, pour qu'ils se joignent entre eux |

`tout` est le raccourci d'un groupe d'administration : une seule règle, qui reste juste
quand vous ajoutez un groupe plus tard. Sans elle, il en faudrait quatre, et une de plus
à chaque nouveau groupe.

```bash
sudo wg-pi group add admin --libelle="Administration"
```

```bash
sudo wg-pi group join mon-portable admin
```

```bash
sudo wg-pi access allow admin tout
```

| Option de `access allow` | Rôle |
|---|---|
| `--proto=tcp` · `udp` · `tcpudp` · `icmp` · `any` | le protocole ; `any` par défaut, c'est-à-dire tous |
| `--ports=445,5000-5001` | les ports ; avec `tcp`, `udp` ou `tcpudp` seulement. Au plus 15 ports, une plage en comptant deux |
| `--sens=deux` | les deux appareils peuvent engager la connexion — **uniquement** vers un `grp:`, voir ci-dessous |
| `--libelle="…"` | un intitulé lisible, affiché dans les listes et le panneau web |

`tcpudp` pose les deux protocoles sur les mêmes ports, en **une seule règle** : c'est ce
dont ont besoin un NAS, une imprimante ou un service de jeu, et cela évite de tenir deux
règles jumelles à jour en parallèle — la façon la plus sûre de les voir diverger.

Par défaut, seule la source engage la connexion : les réponses reviennent, mais la
destination ne peut rien initier. `--sens=deux` lève cette restriction, et n'est accepté
que vers un groupe : vers Internet, la maison ou une ressource, le trafic qui revient ne
passe pas par le VPN et dépend de votre box, donc wg-pi ne peut rien en promettre.

Le groupe **`tous`** existe toujours et contient automatiquement tous vos appareils, y
compris ceux que vous ajouterez demain. Une règle **autorise**, jamais n'interdit : il n'y
a donc ni ordre, ni priorité, rien à déboguer en cascade.

> [!NOTE]
> À retenir : vos appareils continuent de **voir** toute la plage du VPN, c'est normal. Ils
> peuvent *essayer* de joindre ce qui est interdit, et le Pi refuse immédiatement —
> « connexion refusée », sans attente. Modifier le fichier de configuration sur l'appareil
> ne donne aucun accès supplémentaire.

<details>
<summary><b>Deux limites à connaître</b></summary>

**Le Pi lui-même reste joignable.** Vos règles ne protègent pas les services qui tournent
sur le Pi : SSH, le panneau web, Pi-hole, un conteneur Docker publié sur toutes les
interfaces. Tous vos appareils du VPN les atteignent, même ceux qui n'ont aucune règle vers
`pi` — une règle `access allow <groupe> pi` **ouvre** un accès, elle n'en ferme aucun.
`sudo wg-pi access show` liste les ports en écoute sur le Pi pour que vous sachiez de quoi
on parle. Si l'un de ces services doit rester privé, réglez-le dans le service lui-même, ou
avec UFW.

**L'IPv6.** Le moteur ne sait filtrer que l'IPv4. Tant que le filtrage est actif, **l'IPv6
ne traverse donc pas le VPN** : elle est refusée dans les deux sens sur `wg0`. Sans cela vos
règles seraient contournables — deux appareils se joindraient par leur adresse IPv6 du
tunnel sans que rien ne l'examine.

Tout l'IPv4 continue de fonctionner normalement, et `sudo wg-pi access off` rétablit l'IPv6
immédiatement. En pratique, chez un particulier, à peu près tout reste joignable en IPv4 ;
une promesse de cloisonnement tenue vaut mieux qu'une promesse complète et fausse.

</details>

## Mise à jour

```bash
sudo wg-pi update
```

La dernière version est téléchargée depuis ce dépôt, directement par le dernier commit (sans
attendre le cache de GitHub), puis vérifiée avant de remplacer la commande. Vos réglages et vos
appareils ne changent pas, et une version plus ancienne n'est jamais installée à la place.

## Sauvegarde et restauration

Les cartes SD finissent par s'user : faites une sauvegarde de temps en temps.

```bash
sudo wg-pi backup
```

Le fichier `wg-pi-sauvegarde-AAAAMMJJ-HHMMSS.tar.gz` est créé dans votre dossier personnel, et le
script affiche la commande `scp` pour le copier sur votre ordinateur. Faites-le : une sauvegarde
restée sur la carte SD disparaît avec elle. Elle contient les clés du VPN, gardez-la en lieu sûr.

Pour tout retrouver sur un Pi neuf, copiez-y la sauvegarde puis lancez, depuis le dossier où elle
se trouve :

```bash
curl -fsSL https://raw.githubusercontent.com/y0uls/WireGuard-RP/main/wg-pi.sh | sudo bash -s -- restore wg-pi-sauvegarde-AAAAMMJJ-HHMMSS.tar.gz
```

Vos appareils se reconnectent sans rien changer. Si l'adresse du Pi a changé, le script vous
prévient qu'il faut mettre à jour la redirection de port.

## Désinstallation

```bash
sudo wg-pi uninstall
```

Le script propose une sauvegarde, puis supprime le service, la configuration (copies de
`~/wireguard-clients` comprises) et les tâches DuckDNS/UPnP. Il retire aussi la redirection UPnP
et la règle UFW si elles existent.

Restent en place : les paquets installés, les mises à jour de sécurité automatiques et l'IP fixe
du Pi si vous l'aviez fixée via NetworkManager. Pensez à supprimer la redirection de port sur la
box si vous l'aviez faite à la main.

## Dépannage

Commencez toujours par :

```bash
sudo wg-pi check
```

Le diagnostic vérifie le service, le port, le routage, le NAT, l'adresse du Pi, l'IP publique,
DuckDNS, UPnP, UFW et le réveil à distance. Si tout est vert et que ça ne marche pas, c'est presque toujours la
**redirection de port sur la box** : protocole UDP, bon port, bonne IP du Pi.

<details>
<summary><b>Le téléphone ne se connecte pas</b></summary>

- Testez en **4G/5G**, Wi-Fi coupé.
- Vérifiez la redirection sur la box : **UDP** (pas TCP), port `51820` (ou celui choisi), vers l'IP du Pi.
- Vérifiez que l'adresse publique est à jour : `sudo wg-pi check` compare l'adresse utilisée par
  les appareils à votre IP publique actuelle.

</details>

<details>
<summary><b>« Redirection UPnP introuvable » alors que l UPnP est activé sur ma box</b></summary>

Les box distinguent deux options que leur interface appelle toutes les deux « UPnP » :
le **partage multimédia UPnP/DLNA**, qui diffuse vos photos et vos vidéos, et l **UPnP IGD**,
le seul qui autorise un appareil à ouvrir un port. Sur Livebox, voir le premier coché ne dit
rien du second.

Pour savoir lequel vous avez :

```bash
sudo wg-pi upnp
```

- **« aucune réponse »** : aucun appareil UPnP sur le réseau, ou le Pi interroge la mauvaise
  interface.
- **« des appareils UPnP répondent, mais pas de passerelle »** : c'est le cas ci-dessus.
  Activez l UPnP IGD dans la box, ou ouvrez le port à la main.

Si votre box ne sait pas faire d UPnP IGD — ou si vous préférez garder la main — ouvrez le
port vous-même avec `sudo wg-pi box`, puis dites-le à wg-pi pour qu'il cesse de vous avertir :

```bash
sudo wg-pi upnp off
```

Le port reste ouvert : seule l'ouverture **automatique** est désactivée. Attention, beaucoup
de box oublient une redirection UPnP quand elles redémarrent : vérifiez-la après une coupure
de courant, avec `sudo wg-pi box`.
</details>

<details>
<summary><b>Free : la redirection ne marche pas</b></summary>

Sur les lignes Free récentes, l'IPv4 peut être **partagée** : seule une plage de ports est alors
redirigeable. Demandez l'« IP fixe V4 full-stack » (gratuite) dans votre espace abonné, puis
redémarrez la Freebox.

</details>

<details>
<summary><b>Box 4G/5G, Starlink… (CGNAT)</b></summary>

L'opérateur partage la même IP publique entre plusieurs clients : aucune redirection de port n'est
possible. Il faut lui demander une IPv4 publique. Le script détecte ce cas quand la box répond en UPnP.

</details>

<details>
<summary><b>Mon IP publique a changé</b></summary>

```bash
sudo wg-pi endpoint
```

Choisissez la nouvelle adresse, idéalement un nom DuckDNS pour ne plus y penser, puis réimportez
les QR codes sur les appareils (`sudo wg-pi qr <nom>`).

</details>

<details>
<summary><b>L'adresse du Pi a changé</b></summary>

`sudo wg-pi check` le signale. Lancez `sudo wg-pi box` : il enregistre la nouvelle adresse et
affiche la redirection à corriger sur la box. Réservez ensuite l'adresse du Pi dans le DHCP de la
box pour que ça ne se reproduise pas.

</details>

<details>
<summary><b>Je n'accède pas à certains appareils là où je me trouve</b></summary>

En France, beaucoup de box utilisent la même plage `192.168.1.x`. En mode `--split`, si le réseau
où vous êtes utilise la même plage que chez vous, ses appareils peuvent devenir injoignables tant
que le VPN est actif. C'est une limite commune à tous les VPN.

</details>

<details>
<summary><b>J'ai activé le filtrage et un appareil ne passe plus</b></summary>

Le plus simple, et sans risque :

```bash
sudo wg-pi access off
```

Vos groupes et vos règles sont conservés, seul le filtrage s'arrête. Regardez ensuite ce
qui manquait avec `sudo wg-pi access show` : un appareil n'atteint que ce que ses groupes
autorisent, et un appareil dans aucun groupe nommé ne dépend que des règles portant sur
`tous`.

Si vous veniez d'activer et que vous n'avez pas confirmé, il n'y a rien à faire : tout
revient de lui-même au bout de deux minutes.

Pour voir ce que le Pi a refusé :

```bash
sudo journalctl -k | grep wg-pi-refus
```

</details>

<details>
<summary><b>Le panneau web affiche « Règles non appliquées » en rouge</b></summary>

Vos règles sont enregistrées, mais le pare-feu ne les applique pas en ce moment : tous vos
appareils peuvent donc se joindre. Ça arrive quand un autre outil a touché au pare-feu —
un `ufw reload`, ou un redémarrage de Docker.

```bash
sudo wg-pi access on
```

La commande voit que le filtrage est demandé sans être appliqué, et repose les règles.

Quand le panneau affiche « Filtrage actif », vous pouvez le croire : il va vérifier l'état
réel du pare-feu, et non un fichier de réglages. `sudo wg-pi access check` le vérifie aussi
depuis le terminal.

</details>

<details>
<summary><b>La machine ne se réveille pas</b></summary>

- Revoyez [Préparer le PC](#préparer-le-pc) : réveil activé dans le BIOS et option ErP
  coupée, démarrage rapide de Windows désactivé, « Wake on Magic Packet » activé, et surtout
  la MAC de la carte **filaire**.
- Le voyant dit « une autre machine répond à cette adresse » : la MAC donnée n'est pas celle
  de la carte qui porte cette adresse.
- `sudo wg-pi check` dit si l'interface du Pi a sa liaison, et si la porte du raccourci
  écoute.
- Le raccourci ne répond pas du tout : le VPN est-il connecté sur le téléphone, même à la
  maison ?

</details>

<details>
<summary><b>Journaux</b></summary>

- Installation : `/var/log/wg-pi.log` (aussi chaque réveil, avec son issue : « paquet
  envoyé » ou « échec »)
- Panneau et porte du raccourci : `journalctl -u wg-pi-web` (porte à l'écoute ou non,
  réveils demandés par le panneau ou le raccourci, et le détail d'un échec)
- Service WireGuard : `journalctl -u wg-quick@wg0`
- État brut : `sudo wg show`

</details>

## Comment ça marche

| Élément | Choix |
|---|---|
| VPN | WireGuard du noyau, service `wg-quick@wg0` démarré automatiquement |
| Clés | Curve25519, plus une **clé pré-partagée** par appareil |
| Réseau du VPN | `10.8.0.0/24` par défaut (une autre plage si celle-ci est déjà utilisée), jusqu'à 253 appareils |
| IPv6 | réseau privé aléatoire (ULA) dans le tunnel, relayé vers Internet si le Pi a une IPv6 publique ; `::/0` toujours routé en mode « tout le trafic » pour éviter les fuites ; coupée sur `wg0` tant que le filtrage des accès est actif |
| Pare-feu / NAT | règles `iptables` insérées en tête de chaîne par `PostUp`/`PostDown`, compatibles Docker et UFW |
| Ajout / suppression | à chaud (`wg syncconf`), sans couper les autres appareils |
| Appareils | `PersistentKeepalive = 25` pour garder la connexion à travers les NAT des réseaux mobiles |
| Mises à jour | `unattended-upgrades` en option, dépôts Raspberry Pi OS inclus |
| Sécurité des fichiers | clés et token DuckDNS en `600` (lisibles par root seulement) |
| Interface web | Python (bibliothèque standard) en HTTPS sur le port 443 (51821 s'il est pris), réseau local et VPN uniquement, service `wg-pi-web` |
| Réveil à distance | paquet magique envoyé par le Pi en diffusion sur le réseau de la maison (UDP, ports 9 et 7) ; voyant par une sonde ARP ; raccourci du téléphone servi en HTTP sur l'adresse du Pi dans le VPN (port 51822 par défaut), aux appareils du VPN seulement |
| Règles d'accès | chaînes `iptables` dédiées, construites à froid puis basculées d'un coup ; un accès refusé répond `REJECT`, donc « connexion refusée » tout de suite au lieu d'une longue attente |
| Garde-fous | SSH accepté quoi qu'il arrive et qu'aucune règle ne peut retirer ; annulation automatique en 2 minutes sans confirmation, réarmée au redémarrage |

Fichiers créés sur le Pi :

| Fichier | Contenu |
|---|---|
| `/etc/wireguard/wg0.conf` | configuration du serveur et liste des appareils |
| `/etc/wg-pi/settings.conf` | réglages choisis à l'installation |
| `/etc/wg-pi/clients/*.conf` | configuration de chaque appareil |
| `/etc/wg-pi/firewall.sh` | règles pare-feu et NAT |
| `/etc/wg-pi/access.conf` | groupes, ressources et règles d'accès (lisible, modifiable à la main) |
| `/etc/sysctl.d/99-wg-pi.conf` | activation du routage |
| `/usr/local/sbin/wg-pi` | la commande de gestion |
| `/etc/wg-pi/web.conf`, `/etc/wg-pi/web/` | interface web : port, mot de passe haché, empreinte de la clé de réveil, certificat HTTPS |
| `~/wireguard-clients/` | copies des configurations et QR codes, pour les récupérer facilement |

## Pourquoi ce projet

Plusieurs scripts existent déjà, mais aucun ne vise le cas « Raspberry Pi derrière une box » :

| Projet | Points forts | Limites pour un Pi à la maison |
|---|---|---|
| [PiVPN](https://github.com/pivpn/pivpn) | la référence historique sur Pi, WireGuard et OpenVPN | fin du projet annoncée avec la v4.6.0, maintenu « au mieux » depuis |
| [angristan/wireguard-install](https://github.com/angristan/wireguard-install) | simple, IPv4/IPv6, gestion des clients | pensé pour un serveur VPS : rien pour la box, l'IP locale ou le DynDNS |
| [Nyr/wireguard-install](https://github.com/Nyr/wireguard-install) | très simple | même public (VPS) |
| [wg-easy](https://github.com/wg-easy/wg-easy) | interface web | nécessite Docker ; la v15 ne prend plus en charge les Pi 32 bits |

WireGuard-RP ajoute ce qui manque chez soi : le guidage pour la box et l'IP fixe, DuckDNS, l'UPnP,
le test de connexion en direct, le diagnostic, la sauvegarde et la restauration. Il y ajoute une
interface web sans Docker, qui fonctionne aussi sur les Pi 32 bits.

> [!NOTE]
> Le script a été testé dans un conteneur Debian 12 : installation, connexion réelle d'un client,
> gestion des appareils, sauvegarde/restauration et redémarrage. Les retours sur de vrais Raspberry
> Pi et de vraies box (UPnP, DuckDNS) sont les bienvenus dans les
> [issues](https://github.com/y0uls/WireGuard-RP/issues).

## Contribuer

Les issues et les pull requests sont les bienvenues. Avant de proposer une modification :

- gardez des fins de ligne Unix (LF) : un fichier en CRLF ne s'exécute pas sur le Pi ;
- vérifiez le script avec `bash -n wg-pi.sh` et `shellcheck -S warning wg-pi.sh` (la même
  vérification tourne automatiquement sur GitHub à chaque envoi).

## Licence

Distribué sous licence [MIT](LICENSE).

« WireGuard » et le logo « WireGuard » sont des marques déposées de Jason A. Donenfeld. Ce projet
n'est ni affilié ni approuvé par le projet WireGuard : il installe et configure le logiciel officiel
disponible sur [wireguard.com](https://www.wireguard.com/).
