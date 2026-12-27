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


class ReportingSocket(socket.socket):
    """Remembers the last send error: ResponddClient only logs it (since 0.3.0)."""

    error = None

    def sendto(self, *args):
        try:
            return super().sendto(*args)
        except OSError as exc:
            self.error = exc
            raise


class Responder:
    def __init__(self, cfg, raw):
        self.client = ResponddClient(cfg)
        self.client._sock.close()
        self.client._sock = ReportingSocket(socket.AF_INET6, socket.SOCK_DGRAM)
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
        self.client._sock.error = None
        self.client.sendStruct(dest, structs, multi)
        if self.client._sock.error is not None:
            logger.warning(
                "Antwort an [%s]:%d fehlgeschlagen: %s", src, sport, self.client._sock.error
            )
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
