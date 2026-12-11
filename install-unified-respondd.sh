#!/bin/sh
# unified_respondd auf einem Gluon-Offloader (z. B. NanoPi R2S) installieren.
# https://github.com/freifunkMUC/unified_respondd
#
# Aufruf auf dem Knoten (als root):
#   sh install-unified-respondd.sh            installieren / aktualisieren
#   sh install-unified-respondd.sh --auto     nach einem Firmware-Update automatisch
#                                             neu installieren (wartet aufs Netz)
#   sh install-unified-respondd.sh --find-yanic  yanic-Adresse im Mesh suchen
#   sh install-unified-respondd.sh --uninstall
#
# Das Skript kann beliebig oft ausgeführt werden. Nach jedem Firmware-Update
# (auch Autoupdate) installiert es Python und die Pakete neu; die Config bleibt.

set -eu

# ---- Einstellungen ----------------------------------------------------------
PREFIX=/opt/unified-respondd
CONFIG=/etc/unified_respondd.yaml
INIT=/etc/init.d/unified-respondd
WRAPPER=/usr/sbin/unified-respondd
SELF=/root/install-unified-respondd.sh

# Python & Pakete mit C-Erweiterungen kommen vom Paketmanager (opkg oder apk)
SYS_PKGS="python3 python3-pip python3-yaml python3-requests ca-bundle"

# Reine Python-Pakete, fest versioniert (passend zu unified_respondd 0.2.0)
PIP_PKGS="unified_respondd==0.2.0 dataclasses-json==0.6.7 marshmallow==3.26.2
typing-inspect==0.9.0 mypy_extensions==1.2.0 typing_extensions==4.16.0
packaging==26.4 geopy==2.5.0 geographiclib==2.1 pyunifi==2.21"

MIN_FREE_MB=40
# -----------------------------------------------------------------------------

log() { echo "[unified-respondd] $*"; logger -t unified-respondd-install "$*" 2>/dev/null || true; }
die() { log "FEHLER: $*"; exit 1; }

[ "$(id -u)" = 0 ] || die "bitte als root ausführen"
[ -f /lib/gluon/gluon-version ] || log "Warnung: das sieht nicht nach einem Gluon-Knoten aus"

pkg_install() {
	# update darf scheitern: bei Test-/PR-Builds fehlt oft nur die Gluon-Paketquelle
	# der Community, Python kommt aus den OpenWrt-Quellen
	if command -v apk >/dev/null 2>&1; then
		apk update || log "Warnung: nicht alle Paketquellen erreichbar, versuche es trotzdem"
		apk add $SYS_PKGS
	elif command -v opkg >/dev/null 2>&1; then
		opkg update || log "Warnung: nicht alle Paketquellen erreichbar, versuche es trotzdem"
		opkg install $SYS_PKGS
	else
		die "weder apk noch opkg gefunden"
	fi
}

python_ok() {
	command -v python3 >/dev/null 2>&1 &&
		python3 -c 'import sys, yaml, requests, ssl, zlib; sys.exit(sys.version_info < (3, 10))' 2>/dev/null
}

pip_install() {
	tmp="$PREFIX/lib.new"
	rm -rf "$tmp"
	mkdir -p "$PREFIX"
	# --no-deps: die Abhängigkeiten stehen oben fest in PIP_PKGS, yaml und
	# requests nimmt Python aus dem System (keine Compiler nötig)
	PIP_BREAK_SYSTEM_PACKAGES=1 PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore \
		python3 -m pip install --no-cache-dir --no-deps --only-binary=:all: \
		--target "$tmp" $PIP_PKGS
	rm -rf "${PREFIX:?}/lib"
	mv "$tmp" "$PREFIX/lib"
}

write_wrapper() {
	if is_parker; then mode=parker; else mode=batman; fi
	cat >"$WRAPPER" <<EOF
#!/bin/sh
# Startet unified_respondd, z. B. zum Testen: unified-respondd --dry-run
# Modus beim Installieren erkannt: $mode
export PYTHONPATH="$PREFIX/lib"
export UNIFIED_RESPONDD_CONFIG_FILE="\${UNIFIED_RESPONDD_CONFIG_FILE:-$CONFIG}"
if [ \$# -eq 0 ] && [ "$mode" = parker ]; then
	# Parker: auf die Abfragen von polld antworten
	exec python3 "$PREFIX/parker_responder.py"
fi
exec python3 -m unified_respondd "\$@"
EOF
	chmod 755 "$WRAPPER"
	log "Modus: $mode"
}

# Parker-Knoten werden von polld abgefragt. Erkennung am Parker-Paket, denn
# manche Parker-Builds haben trotzdem ein bat0 (lokales Mesh).
is_parker() {
	if command -v apk >/dev/null 2>&1; then
		apk info -e ffbs-mesh-vpn-parker >/dev/null 2>&1 && return 0
	elif command -v opkg >/dev/null 2>&1; then
		opkg status ffbs-mesh-vpn-parker 2>/dev/null | grep -q 'Status:.* installed' && return 0
	fi
	[ ! -d /sys/class/net/bat0 ]
}

write_responder() {
	cat >"$PREFIX/parker_responder.py" <<'PYEOF'
#!/usr/bin/env python3
"""unified_respondd für Parker-Knoten: antwortet auf die Abfragen von polld.

Bei Parker fragt polld auf dem Gateway jeden Knoten per Unicast an Port 1001
ab, von einem zufälligen Port aus, und leitet jede Antwort an yanic weiter.
Port 1001 gehört Gluons respondd. Dieses Programm liest die Anfragen daher
nur mit (Packet-Socket) und schickt die AP-Daten aus unified_respondd an
Adresse und Port der jeweiligen Anfrage. So passt es sich an, wenn polld neu
startet oder mehrere Gateways fragen.

Konfiguration: dieselbe YAML wie unified_respondd. Zusätzlich optional
  responder_ignore_interfaces: [br-wan, lo]   # dort eingehende Anfragen ignorieren
  responder_min_interval: 10                  # Sekunden je Absender zwischen Antworten
"""

import logging
import socket
import struct
import sys
import time

from unified_respondd import backends, config
from unified_respondd.respondd_client import (
    CACHE_SECONDS,
    ResponddClient,
    parse_request,
)
from unified_respondd.timeouts import set_default_request_timeout

ETH_P_IPV6 = 0x86DD
PACKET_OUTGOING = 4
RESPONDD_PORT = 1001

logger = logging.getLogger("parker_responder")


def parse_udp6(pkt):
    """Returns (src, dst, sport, dport, payload) of an IPv6/UDP packet or None."""
    if len(pkt) < 48 or pkt[0] >> 4 != 6:
        return None
    nh, off = pkt[6], 40
    while nh in (0, 43, 60) and len(pkt) >= off + 8:  # Extension-Header
        nh, off = pkt[off], off + (pkt[off + 1] + 1) * 8
    if nh != 17 or len(pkt) < off + 8:
        return None
    sport, dport, length = struct.unpack("!HHH", pkt[off : off + 6])
    payload = pkt[off + 8 : off + length] if length >= 8 else b""
    src = socket.inet_ntop(socket.AF_INET6, pkt[8:24])
    dst = socket.inet_ntop(socket.AF_INET6, pkt[24:40])
    return src, dst, sport, dport, payload


class Responder:
    def __init__(self, cfg, raw):
        self.client = ResponddClient(cfg)
        self.ignore = set(raw.get("responder_ignore_interfaces", ["br-wan", "lo"]))
        self.min_interval = float(raw.get("responder_min_interval", 10))
        self.fetched_at = None
        self.last_answer = {}

    def aps(self):
        now = time.monotonic()
        if self.fetched_at is None or now - self.fetched_at >= CACHE_SECONDS:
            self.client._aps = self.client.fetch()
            self.fetched_at = now
        return self.client._aps

    def answer(self, ifname, src, sport, payload):
        request = parse_request(payload)
        if request is None:
            return
        now = time.monotonic()
        key = (src, sport)
        if now - self.last_answer.get(key, -1e9) < self.min_interval:
            return  # Doppelte Anfrage oder Flut: nicht noch einmal antworten
        self.last_answer = {
            k: t for k, t in self.last_answer.items() if now - t < 600
        }
        self.last_answer[key] = now

        if self.aps() is None:
            return
        types, multi = request
        dest = (src, sport, 0, socket.if_nametoindex(ifname))
        structs = {t: self.client.buildStruct(t) for t in types}
        try:
            self.client.sendStruct(dest, structs, multi)
        except OSError as exc:
            logger.warning("Antwort an [%s]:%d fehlgeschlagen: %s", src, sport, exc)
            return
        count = len(getattr(self.client._aps, "accesspoints", []) or [])
        logger.info("%d APs an [%s]:%d (%s) gesendet", count, src, sport, ifname)

    def run(self):
        sock = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.htons(ETH_P_IPV6))
        logger.info("lausche auf respondd-Anfragen an Port %d", RESPONDD_PORT)
        while True:
            pkt, addr = sock.recvfrom(65535)
            ifname, pkttype = addr[0], addr[2]
            if pkttype == PACKET_OUTGOING or ifname in self.ignore:
                continue
            parsed = parse_udp6(pkt)
            if parsed is None:
                continue
            src, _dst, sport, dport, payload = parsed
            if dport != RESPONDD_PORT or sport == RESPONDD_PORT:
                continue
            try:
                self.answer(ifname, src, sport, payload)
            except Exception:  # eine kaputte Anfrage darf den Dienst nicht beenden
                logger.exception("Fehler beim Beantworten von [%s]:%d", src, sport)


def main():
    logging.basicConfig(
        level=logging.INFO, format="%(levelname)s %(name)s: %(message)s", stream=sys.stderr
    )
    set_default_request_timeout(backends.REQUEST_TIMEOUT)
    raw = config.load_config()
    Responder(config.Config.from_dict(raw), raw).run()


if __name__ == "__main__":
    main()
PYEOF
}

write_init() {
	cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
# unified_respondd: meldet die APs des WLAN-Controllers per respondd an yanic
USE_PROCD=1
START=95
STOP=01
RULE_PRIO=14000

# Controller-IPs aus der Config (auch mehrere unter controllers:), ohne https:// und Port
controller_ips() {
	sed -n 's#^[[:space:]-]*controller_url:[[:space:]]*["'"'"']*\(https\{0,1\}://\)\{0,1\}\([0-9.]*\).*#\2#p' "$CONFIG" |
		grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\$'
}

# Parker (und neuere Gluon-Versionen) routen über "main" in den Tunnel; das
# Heimnetz steht nur in Tabelle 1 (WAN). Der Controller muss über das WAN.
wan_rules() {
	for ip in \$(controller_ips); do
		while ip -4 rule del to "\$ip/32" lookup 1 priority \$RULE_PRIO 2>/dev/null; do :; done
		if [ "\$1" = add ]; then
			ip -4 rule add to "\$ip/32" lookup 1 priority \$RULE_PRIO
		fi
	done
	return 0
}

stop_service() {
	[ -f "$CONFIG" ] && wan_rules del
}

start_service() {
	if [ ! -x "$WRAPPER" ] || ! command -v python3 >/dev/null 2>&1; then
		# nach einem Firmware-Update fehlt Python: im Hintergrund neu installieren
		procd_open_instance reinstall
		procd_set_param command /bin/sh "$SELF" --auto
		procd_set_param stdout 1
		procd_set_param stderr 1
		procd_close_instance
		return 0
	fi
	[ -f "$CONFIG" ] || { echo "unified-respondd: $CONFIG fehlt" >&2; return 1; }
	if grep -q CHANGE_ME "$CONFIG"; then
		echo "unified-respondd: $CONFIG noch nicht fertig (CHANGE_ME)" >&2
		return 1
	fi
	wan_rules add
	procd_open_instance
	procd_set_param command "$WRAPPER"
	procd_set_param respawn 3600 30 0
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_set_param file "$CONFIG"
	procd_close_instance
}
EOF
	chmod 755 "$INIT"
}

# Lauscht auf bat0 nach den respondd-Anfragen von yanic (Multicast an Port 1001)
# und gibt Absender-Adresse und -Port aus. Port 1001 hat Gluons respondd belegt,
# deshalb ein Packet-Socket statt eines normalen UDP-Sockets.
find_yanic() {
	secs="${1:-75}"
	log "suche yanic auf bat0 (bis zu ${secs} s, yanic fragt einmal pro Minute) ..."
	python3 - "$secs" <<'PY'
import socket, struct, sys, time
secs = int(sys.argv[1])
s = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.htons(0x86DD))
s.bind(("bat0", 0))
s.settimeout(1)
seen = {}
end = time.time() + secs
while time.time() < end:
    try:
        pkt = s.recv(4096)
    except socket.timeout:
        continue
    if len(pkt) < 48:
        continue
    nh, off = pkt[6], 40
    while nh in (0, 43, 60) and len(pkt) >= off + 8:   # Extension-Header überspringen
        nh, off = pkt[off], off + (pkt[off + 1] + 1) * 8
    if nh != 17 or len(pkt) < off + 8:
        continue
    sport, dport = struct.unpack("!HH", pkt[off:off + 4])
    if dport != 1001 or pkt[24] != 0xFF:               # nur Multicast-Anfragen an 1001
        continue
    src = socket.inet_ntop(socket.AF_INET6, pkt[8:24])
    seen[(src, sport)] = seen.get((src, sport), 0) + 1
    if sport == 45124:                                  # yanic-Port bei FFMUC: reicht
        break
for (src, sport), n in seen.items():
    print(f"{src} {sport}")
PY
}

write_config_template() {
	mac=$(cat /lib/gluon/core/sysconfig/primary_mac 2>/dev/null || echo 00:00:00:00:00:00)
	site=$(lua -e 'print(require("gluon.site").site_code())' 2>/dev/null || echo ffmuc)
	domain=$(uci -q get gluon.core.domain || echo CHANGE_ME)
	cat >"$CONFIG" <<EOF
# unified_respondd – Konfiguration (Doku: https://github.com/freifunkMUC/unified_respondd)
backend: unifi
controller_url: 192.168.1.1       # IP des UniFi Cloud Gateways (IP statt Name, DNS läuft übers Mesh)
controller_port: 443
version: UDMP-unifiOS             # UniFi OS (Cloud Gateway / UDM); eigener Controller: v5 + Port 8443
username: respondd                # lokaler Account ohne 2FA, Lesezugriff reicht
password: CHANGE_ME
ssl_verify: false                 # Gateway hat ein selbstsigniertes Zertifikat
ssid_regex: .*freifunk.*          # muss auf die Freifunk-SSID passen

offloader_mac:
    Default: $mac    # UniFi-Site-Name (wie im Controller angezeigt) -> Primär-MAC dieses Knotens
nodelist: https://gw04.ext.ffmuc.net/meshviewer.json
fallback_domain: ${site}_${domain}

# Port 1001 gehört Gluons eigenem respondd -> nur Unicast direkt an yanic auf gw04
multicast_enabled: false
multicast_address: ff05::2:1001
multicast_port: 1001
unicast_address: fe80::CHANGE_ME  # Link-Local von gw04 im Mesh: sh $SELF --find-yanic
unicast_port: 45124               # yanic-Port auf den FFMUC-Gateways (br-<domain>)
interface: bat0

unknown_location: omit            # APs ohne SNMP-Location: in der Liste, nicht auf der Karte
verbose: false
EOF
	chmod 600 "$CONFIG"

	if is_parker; then
		# Parker: keine Unicast-Ziele nötig, parker_responder.py antwortet polld.
		# Die Schlüssel muss unified_respondd trotzdem lesen können.
		sed -i \
			-e 's/^# Port 1001 gehört.*/# Parker: polld fragt den Knoten ab, parker_responder.py antwortet (unicast_* und interface ungenutzt)/' \
			-e 's/^unicast_address: .*/unicast_address: "::1"/' \
			-e 's/^unicast_port: .*/unicast_port: 1001/' \
			-e 's/^interface: bat0/interface: lo\nresponder_ignore_interfaces: [br-wan, lo]/' \
			"$CONFIG"
		log "Parker-Knoten erkannt: antworte auf die Abfragen von polld"
		return 0
	fi

	found=$(find_yanic 75 | awk '$2 == 45124 {print $1; exit}') || true
	if [ -n "$found" ]; then
		sed -i "s/^unicast_address: fe80::CHANGE_ME/unicast_address: $found/" "$CONFIG"
		log "yanic gefunden: $found Port 45124 (in die Config eingetragen)"
	else
		log "yanic nicht gefunden – später: sh $SELF --find-yanic"
	fi
}

keep_on_upgrade() {
	for f in "$CONFIG" "$SELF" "$INIT" /etc/rc.d/S95unified-respondd /etc/rc.d/K01unified-respondd; do
		grep -qxF "$f" /etc/sysupgrade.conf 2>/dev/null || echo "$f" >>/etc/sysupgrade.conf
	done
}

install_all() {
	free_mb=$(df -m /overlay 2>/dev/null | awk 'NR==2 {print $4}')
	if [ -n "${free_mb:-}" ] && [ "$free_mb" -lt "$MIN_FREE_MB" ]; then
		die "nur ${free_mb} MB frei auf /overlay, mindestens ${MIN_FREE_MB} MB nötig"
	fi

	if python_ok; then
		log "Python ist schon da"
	else
		log "installiere $SYS_PKGS"
		pkg_install
		python_ok || die "Python >= 3.10 mit yaml/requests/ssl nicht verfügbar"
	fi

	log "installiere unified_respondd nach $PREFIX"
	pip_install
	write_responder
	write_wrapper

	# sich selbst ablegen, damit es nach einem Firmware-Update wieder da ist
	if [ "$(readlink -f "$0" 2>/dev/null || echo "$0")" != "$SELF" ]; then
		cp "$0" "$SELF" 2>/dev/null || true
	fi
	write_init
	"$INIT" enable
	keep_on_upgrade
}

case "${1:-}" in
--uninstall)
	"$INIT" stop 2>/dev/null || true
	"$INIT" disable 2>/dev/null || true
	rm -rf "$PREFIX" "$WRAPPER" "$INIT"
	sed -i '\#unified.respondd#d' /etc/sysupgrade.conf 2>/dev/null || true
	log "entfernt (Config $CONFIG und $SELF bleiben liegen)"
	exit 0
	;;
--find-yanic)
	python_ok || die "erst installieren"
	r=$(find_yanic 75)
	[ -n "$r" ] || die "keine respondd-Anfragen auf bat0 gesehen"
	echo "$r" | while read -r a p; do echo "Absender: $a  Port: $p"; done
	echo "-> in $CONFIG: unicast_address = Adresse mit Port 45124, dann /etc/init.d/unified-respondd restart"
	exit 0
	;;
--auto)
	# nach Firmware-Update: bis zu 30 Minuten aufs Netz warten
	i=0
	until install_all; do
		i=$((i + 1))
		[ "$i" -ge 30 ] && die "Neuinstallation nach Firmware-Update fehlgeschlagen"
		log "noch kein Netz? neuer Versuch in 60 s ($i/30)"
		sleep 60
	done
	log "nach Firmware-Update neu installiert, starte Dienst"
	# eigenen Neustart entkoppeln, sonst beendet procd diesen Prozess mittendrin
	( sleep 2; "$INIT" restart ) </dev/null >/dev/null 2>&1 &
	exit 0
	;;
"") ;;
*) die "unbekannte Option: $1" ;;
esac

install_all

if [ ! -f "$CONFIG" ]; then
	write_config_template
	log "Vorlage geschrieben: $CONFIG"
	log "-> anpassen, dann testen: unified-respondd --dry-run"
	log "-> und starten:           /etc/init.d/unified-respondd start"
	exit 0
fi

if grep -q CHANGE_ME "$CONFIG"; then
	log "$CONFIG enthält noch CHANGE_ME – bitte anpassen, Dienst nicht gestartet"
	exit 0
fi

log "starte Dienst neu"
"$INIT" restart
log "fertig. Logs: logread -e unified -f   |   Test: unified-respondd --dry-run"
