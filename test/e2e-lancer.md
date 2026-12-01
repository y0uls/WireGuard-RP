# Lancer les tests de bout en bout

Les tests de `test/run-all.sh` ne demandent aucun privilège : ils vérifient la logique.
Les tests ci-dessous vont plus loin — ils **installent réellement**, montent une
interface `wg0`, posent de vraies règles `iptables`, activent le filtrage et désinstallent.
C'est le seul moyen de prouver que les règles sont acceptées par un noyau.

Ils demandent donc un conteneur avec `systemd`, `NET_ADMIN`, et un noyau hôte qui sait
créer une interface WireGuard.

## L'image

```bash
docker build -t wgpi-e2e - <<'EOF'
FROM debian:12
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus iproute2 iptables ca-certificates curl procps \
      openssh-server python3 iputils-ping netcat-openbsd && \
    rm -rf /var/lib/apt/lists/* && \
    rm -f /lib/systemd/system/multi-user.target.wants/* \
          /etc/systemd/system/*.wants/* \
          /lib/systemd/system/local-fs.target.wants/* \
          /lib/systemd/system/sockets.target.wants/*udev* \
          /lib/systemd/system/basic.target.wants/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
EOF
```

## Installation complète, filtrage, désinstallation

```bash
docker run -d --name wgpi-e2e-run --privileged --cgroupns=host --cap-add NET_ADMIN --tmpfs /run --tmpfs /run/lock -v "$PWD:/repo:ro" wgpi-e2e /sbin/init
```

Puis, une fois systemd démarré (quelques secondes) :

```bash
docker exec wgpi-e2e-run bash -c 'tr -d "\r" < /repo/test/e2e.sh > /root/e2e.sh && bash /root/e2e.sh /repo/wg-pi.sh'
```

## Migration depuis une version antérieure

`e2e.sh` se termine par une **restauration**, donc il laisse wg-pi installé. Or
`e2e-migration.sh` commence par installer la version publiée, ce que `cmd_install` refuse
sur un système déjà installé (« wg-pi est déjà installé »). Si vous venez d'enchaîner le
test précédent dans le même conteneur, repartez donc d'un système vierge :

```bash
docker exec wgpi-e2e-run bash -c 'command -v wg-pi >/dev/null && wg-pi uninstall --yes || true'
```

Exportez ensuite la version publiée, puis lancez le test avec les deux fichiers :

```bash
git show HEAD:wg-pi.sh > /tmp/publie.sh
```

```bash
docker cp /tmp/publie.sh wgpi-e2e-run:/root/publie.sh && docker exec wgpi-e2e-run bash -c 'tr -d "\r" < /repo/test/e2e-migration.sh > /root/m.sh && tr -d "\r" < /repo/wg-pi.sh > /root/nouvelle.sh && bash /root/m.sh /root/publie.sh /root/nouvelle.sh'
```

## Réveil à distance : mise à jour depuis la version publiée

`e2e.sh` prouve déjà le réveil sur une installation neuve : le voyant sur une vraie sonde
ARP (« allumé », « éteint », « autre »), la porte du raccourci (200, 405, 401, 429, source
hors du VPN refusée), le panneau qui démarre sans `wg0` et la porte qui suit son retour.

`e2e-reveil-maj.sh` vérifie la **mise à jour** d'une installation publiée dont le panneau
est sur 443, alors qu'un autre programme occupe déjà 51822, le port par défaut de la porte :
elle doit prendre 51823, répondre, et laisser le panneau sur 443. Mêmes prérequis
qu'`e2e-migration.sh` : un système vierge, puis la version publiée exportée.

```bash
docker exec wgpi-e2e-run bash -c 'command -v wg-pi >/dev/null && wg-pi uninstall --yes || true'
git show HEAD:wg-pi.sh > /tmp/publie.sh
```

```bash
docker cp /tmp/publie.sh wgpi-e2e-run:/root/publie.sh && docker exec wgpi-e2e-run bash -c 'tr -d "\r" < /repo/test/e2e-reveil-maj.sh > /root/rm.sh && tr -d "\r" < /repo/wg-pi.sh > /root/nouvelle.sh && bash /root/rm.sh /root/publie.sh /root/nouvelle.sh'
```

## Réveil à distance : depuis le réseau de la maison

`e2e-reveil-lan.sh` se lance **depuis l'hôte**, et non dans le conteneur : il démarre un
second conteneur, `wgpi-e2e-lan`, sur le même réseau Docker que `wgpi-e2e-run`. Cette
« machine de la maison » doit recevoir le paquet magique envoyé par `wg-pi wake` (le seul
test du vrai envoi sur la carte), puis être refusée par la porte du raccourci alors qu'elle
a une route vers le VPN. Il demande que wg-pi soit installé dans `wgpi-e2e-run` (après l'un
des deux tests précédents) et supprime `wgpi-e2e-lan` en sortant.

```bash
bash test/e2e-reveil-lan.sh
```

Depuis Git Bash, préfixez les commandes `docker` qui contiennent un chemin par
`MSYS_NO_PATHCONV=1` : sans cela, `/root/…` devient un chemin Windows. Le script le fait
lui-même pour les siennes.

## Nettoyage

```bash
docker rm -f wgpi-e2e-run wgpi-e2e-lan
```

## Ce que ces tests ne couvrent pas

Un conteneur n'est pas un Raspberry Pi derrière une box. Restent non vérifiés : le
comportement réel de l'UPnP et de DuckDNS, la détection d'opérateur, la cohabitation avec
Docker et UFW **installés sur le Pi** (ici le pare-feu est vierge), et les performances de
chiffrement sur du matériel ARM.

Pour le réveil à distance, seul le vrai matériel dira : le réveil d'un PC réellement éteint,
depuis le bouton du panneau puis depuis le raccourci du téléphone ; le voyant d'un PC en
veille, dont la carte peut répondre à l'ARP à sa place (« ARP offload ») ; un Pi relié en
Wi-Fi ; et le comportement de Raccourcis et de HTTP Shortcuts face à la porte.
