#!/usr/bin/env python3
"""Vergisst alte Clients aus dem Freifunk-Netz im UniFi-Controller.

Der Controller merkt sich jeden Client, der jemals verbunden war. Mit einer
offenen Freifunk-SSID sammeln sich so schnell Hunderte Einträge (MAC,
Hostname, Zeitpunkte) an. Dieses Programm vergisst (forget-sta) alle bekannten
Clients, die
  - zuletzt im Freifunk-Netz (Name oder VLAN) verbunden waren,
  - gerade nicht verbunden sind,
  - seit mindestens min_offline_hours nicht mehr gesehen wurden und
  - weder Namen noch Notiz, feste IP oder Sperre haben.

Aufruf:
  unifi_cleanup.py            nur anzeigen, was vergessen würde (Probelauf)
  unifi_cleanup.py --apply    einmal wirklich vergessen
  unifi_cleanup.py --daemon   als Dienst: alle interval_minutes vergessen

Konfiguration: Abschnitt cleanup: in derselben YAML wie unified_respondd.
Controller, Port, Version und ssl_verify kommen von oben, wenn sie im
Abschnitt fehlen. Benutzer und Passwort müssen eigene sein, denn der
Respondd-Benutzer darf nur lesen.

  cleanup:
    enabled: false              # true: der Dienst räumt regelmäßig auf
    username: respondd-cleanup  # lokaler Account mit Schreibrechten, ohne 2FA
    password: ""
    network: Freifunk           # Name des Netzes im Controller ...
    # vlan: 10                  # ... oder seine VLAN-ID
    min_offline_hours: 24
    interval_minutes: 60
    # sites: [default]          # nur diese Sites (Name oder Beschreibung)
"""

import argparse
import logging
import os
import sys
import time

import yaml

CONFIG_FILE = "/etc/unified_respondd.yaml"
REQUEST_TIMEOUT = 30
BATCH = 100
HISTORY_HOURS = 24 * 365 * 5  # so weit zurück fragt stat/alluser

logger = logging.getLogger("unifi_cleanup")


class ConfigError(Exception):
    pass


def load_settings(path):
    with open(path, encoding="utf-8") as f:
        raw = yaml.safe_load(f) or {}
    sec = raw.get("cleanup")
    if not isinstance(sec, dict):
        raise ConfigError(f"kein Abschnitt cleanup: in {path}")
    if raw.get("backend", "unifi") != "unifi" and "controller_url" not in sec:
        raise ConfigError("Aufräumen gibt es nur für UniFi")

    s = {}
    for key, default in (
        ("controller_url", None),
        ("controller_port", 443),
        ("version", "v5"),
        ("ssl_verify", True),
    ):
        s[key] = sec.get(key, raw.get(key, default))
    s["username"] = sec.get("username") or ""
    s["password"] = str(sec.get("password") or "")
    s["network"] = sec.get("network")
    s["vlan"] = sec.get("vlan")
    s["enabled"] = bool(sec.get("enabled", False))
    s["min_offline_hours"] = float(sec.get("min_offline_hours", 24))
    s["interval_minutes"] = float(sec.get("interval_minutes", 60))
    s["sites"] = sec.get("sites") or []

    if not s["controller_url"]:
        raise ConfigError("controller_url fehlt")
    if not s["username"] or not s["password"]:
        raise ConfigError("cleanup: username und password eintragen (Account mit Schreibrechten)")
    if s["username"] == raw.get("username"):
        logger.warning("cleanup nutzt denselben Benutzer wie respondd, der sollte nur lesen dürfen")
    if not s["network"] and s["vlan"] is None:
        raise ConfigError("cleanup: network (Name) oder vlan angeben")
    if s["min_offline_hours"] < 1:
        raise ConfigError("cleanup: min_offline_hours muss mindestens 1 sein")
    if s["interval_minutes"] < 5:
        raise ConfigError("cleanup: interval_minutes muss mindestens 5 sein")
    return s


def find_networks(networks, name, vlan):
    """Returns {id: name} of the networks matching name or VLAN."""
    found = {}
    for net in networks:
        if name is not None and str(net.get("name", "")).lower() == str(name).lower():
            found[net["_id"]] = net.get("name", "")
        elif vlan is not None and str(net.get("vlan", "")) == str(vlan) and net.get("vlan_enabled", True):
            found[net["_id"]] = net.get("name", "")
    return found


def network_of(user):
    """Returns (network id, network name) the client was last connected to."""
    return (
        user.get("last_connection_network_id") or user.get("network_id"),
        user.get("last_connection_network_name") or user.get("network"),
    )


def last_seen(user):
    """Seconds since the epoch; the v2 API partly returns milliseconds."""
    seen = user.get("last_seen") or 0
    return seen / 1000 if seen > 10**11 else seen


def is_stale(user, net_ids, net_names, active, now, min_offline_hours):
    """True if the client may be forgotten."""
    mac = str(user.get("mac", "")).lower()
    if not mac or mac in active:
        return False
    net_id, net_name = network_of(user)
    if net_id not in net_ids and (net_id or net_name not in net_names):
        return False  # anderes Netz oder unbekannt: nicht anfassen
    if user.get("name") or user.get("note") or user.get("noted"):
        return False  # von Hand benannt
    if user.get("use_fixedip") or user.get("fixed_ip") or user.get("blocked"):
        return False
    return now - last_seen(user) >= min_offline_hours * 3600


def known_clients(c, site):
    """All known clients of the site. Falls back to the v2 API, which newer
    controllers use for the client history, if stat/alluser has no network."""
    users = c._api_write(
        "stat/alluser", {"type": "all", "conn": "all", "within": HISTORY_HOURS}
    ) or []
    if any(network_of(u) != (None, None) for u in users):
        return users
    try:
        history = c._read(
            c.url + "v2/api/site/" + site + "/clients/history",
            {"onlyNonBlocked": "true", "includeUnifiDevices": "false", "withinHours": 0},
        )
    except Exception as ex:
        logger.debug("v2-Client-Historie nicht verfügbar: %s", ex)
        return users
    if isinstance(history, list) and history:
        logger.debug("nutze v2-Client-Historie (%d Einträge)", len(history))
        return history
    return users


def connect(s):
    from pyunifi.controller import Controller

    return Controller(
        host=s["controller_url"],
        username=s["username"],
        password=s["password"],
        port=s["controller_port"],
        version=s["version"],
        ssl_verify=s["ssl_verify"],
    )


def sites_of(c, s):
    for site in c.get_sites():
        if s["sites"] and site.get("name") not in s["sites"] and site.get("desc") not in s["sites"]:
            continue
        c.site_id = site["name"]
        yield site


def run_once(s, apply, verbose):
    """Returns the number of forgotten (or, without apply, stale) clients."""
    c = connect(s)
    total = 0
    for site in sites_of(c, s):
        label = site.get("desc") or site["name"]
        nets = find_networks(c._api_read("rest/networkconf") or [], s["network"], s["vlan"])
        if not nets:
            logger.warning("Site %s: kein Netz %s gefunden, übersprungen",
                           label, s["network"] if s["network"] else f"mit VLAN {s['vlan']}")
            continue
        active = {str(u.get("mac", "")).lower() for u in c.get_clients() or []}
        users = known_clients(c, site["name"])
        now = time.time()
        stale = [
            u for u in users
            if is_stale(u, set(nets), set(nets.values()), active, now, s["min_offline_hours"])
        ]
        nets_txt = ", ".join(sorted(nets.values()))
        if verbose:
            for u in sorted(stale, key=last_seen):
                seen = last_seen(u)
                print("  %s  %-24s zuletzt %s" % (
                    u["mac"], (u.get("hostname") or u.get("oui") or "-")[:24],
                    time.strftime("%Y-%m-%d %H:%M", time.localtime(seen)) if seen else "nie"))

        if not apply:
            logger.info("Site %s: %d von %d bekannten Clients aus %s würden vergessen (Probelauf)",
                        label, len(stale), len(users), nets_txt)
            total += len(stale)
            continue

        macs = [u["mac"] for u in stale]
        done = 0
        for i in range(0, len(macs), BATCH):
            c._run_command("forget-sta", {"macs": macs[i : i + BATCH]})
            done += len(macs[i : i + BATCH])
        if done or verbose:
            logger.info("Site %s: %d von %d bekannten Clients aus %s vergessen",
                        label, done, len(users), nets_txt)
        total += done
    return total


def set_default_request_timeout():
    try:
        from unified_respondd.timeouts import set_default_request_timeout as setter
    except ImportError:
        return
    setter(REQUEST_TIMEOUT)


def main(argv=None):
    p = argparse.ArgumentParser(description="Alte Freifunk-Clients im UniFi-Controller vergessen")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--apply", action="store_true", help="wirklich vergessen (sonst Probelauf)")
    g.add_argument("--daemon", action="store_true", help="regelmäßig vergessen (Dienst)")
    p.add_argument("--config", default=os.environ.get("UNIFIED_RESPONDD_CONFIG_FILE", CONFIG_FILE))
    p.add_argument("-v", "--verbose", action="store_true", help="betroffene Clients ausgeben")
    args = p.parse_args(argv)

    logging.basicConfig(
        level=logging.INFO, format="%(levelname)s %(name)s: %(message)s", stream=sys.stderr
    )
    set_default_request_timeout()
    try:
        s = load_settings(args.config)
    except (OSError, ConfigError, yaml.YAMLError) as ex:
        logger.error("%s", ex)
        return 2

    if not args.daemon:
        try:
            # Probelauf zeigt die Liste immer, --apply nur mit -v
            run_once(s, args.apply, args.verbose or not args.apply)
        except Exception as ex:
            logger.error("Fehler: %s", ex)
            return 1
        return 0

    if not s["enabled"]:
        logger.error("cleanup: enabled ist nicht true")
        return 2
    logger.info("räume alle %g Minuten auf (Clients ab %g h offline)",
                s["interval_minutes"], s["min_offline_hours"])
    while True:
        try:
            run_once(s, True, False)
        except Exception as ex:  # Controller weg o. Ä.: beim nächsten Mal wieder
            logger.error("Fehler: %s", ex)
        time.sleep(s["interval_minutes"] * 60)


if __name__ == "__main__":
    sys.exit(main())
