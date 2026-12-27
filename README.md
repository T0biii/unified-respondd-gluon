# unified-respondd-gluon

Bringt die Access Points eines WLAN-Controllers (UniFi, Omada, UISP) auf die Freifunk-Karte. Dazu läuft [unified_respondd](https://github.com/freifunkMUC/unified_respondd) direkt auf dem Gluon-Offloader im selben Netz wie der Controller.

Entwickelt und getestet auf einem NanoPi R2S mit FFMUC-Gluon (Parker, OpenWrt 25.12, `apk`). Auf Knoten mit batman-Domäne und `opkg` sollte es auch laufen, dort ist es aber nicht getestet.

## Schnellstart

Per SSH auf dem Offloader (als root):

```sh
wget -O /root/install-unified-respondd.sh https://raw.githubusercontent.com/T0biii/unified-respondd-gluon/main/install-unified-respondd.sh && sh /root/install-unified-respondd.sh
```

Falls `wget` kein HTTPS kann: vorher `apk add libustream-mbedtls` bzw. `opkg install libustream-mbedtls`.

Beim ersten Lauf legt das Skript die Vorlage `/etc/unified_respondd.yaml` an. Die MAC des Knotens, die Domäne und die Nodelist trägt es selbst ein. Danach:

```sh
vi /etc/unified_respondd.yaml             # controller_url, username, password, ssid_regex
unified-respondd --dry-run                # Controller einmal abfragen, JSON ausgeben, nichts senden
sh /root/install-unified-respondd.sh      # startet den Dienst, sobald kein CHANGE_ME mehr drin steht
logread -e unified -f                     # Logs
```

Läuft alles, steht im Log etwa jede Minute eine Zeile wie `5 APs an [2001:db8::1]:43210 (wg_...) gesendet`. Ein paar Minuten später erscheinen die APs auf der Karte als Nachbarn des Offloaders.

## Was das Skript macht

1. installiert Python 3 (`python3`, `python3-pip`, `python3-yaml`, `python3-requests`, `ca-bundle`) per `apk` oder `opkg`,
2. installiert unified_respondd und seine reinen Python-Abhängigkeiten in fest gepinnten Versionen nach `/opt/unified-respondd`, ohne Compiler,
3. erkennt den Modus, *Parker* oder *batman*, und legt den Wrapper `/usr/sbin/unified-respondd` an,
4. richtet den procd-Dienst `/etc/init.d/unified-respondd` ein und aktiviert ihn,
5. trägt Config, Skript und Dienst in `/etc/sysupgrade.conf` ein, damit sie Firmware-Updates überstehen.

Das Skript lässt sich beliebig oft ausführen. Deine Config bleibt dabei unverändert.

| Aufruf | Wirkung |
|---|---|
| `sh install-unified-respondd.sh` | installieren / aktualisieren / Dienst neu starten |
| `sh install-unified-respondd.sh --find-yanic` | nur batman: yanic-Adresse im Mesh suchen |
| `sh install-unified-respondd.sh --install-cleanup` | nur UniFi: alte Freifunk-Clients im Controller vergessen (siehe unten) |
| `sh install-unified-respondd.sh --uninstall` | alles entfernen, Config bleibt liegen |

## Aktualisieren

Das Skript neu laden und ausführen (derselbe Befehl wie im Schnellstart). Es installiert die gepinnte Version, derzeit unified_respondd 0.3.1, und startet den Dienst neu. Die Config bleibt unverändert.

Beim Wechsel von 0.2.0 auf [0.3.0](https://github.com/freifunkMUC/unified_respondd/releases/tag/v0.3.0) beachten:

- `ssl_verify` muss `true`, `false` oder der Pfad einer CA-Datei sein. Leere Werte, `0` und `1` lehnt unified_respondd jetzt ab, der Dienst startet dann nicht.
- Offloader, die in der Nodelist stehen, werden automatisch erkannt. `offloader_mac` hat weiter Vorrang. Abschalten geht mit `offloader_autodetect: false`, für einzelne Offloader mit `offloader_exclude` (Liste von MACs).
- APs, die nicht verbunden sind, werden strenger aussortiert.
- UISP-Geräte melden keinen Traffic mehr.

Beim Wechsel von 0.3.0 auf [0.3.1](https://github.com/freifunkMUC/unified_respondd/releases/tag/v0.3.1):

- Ist die Nodelist kurz nicht erreichbar, gilt die letzte bis zu 15 Minuten weiter. Die Verknüpfung zum Offloader bleibt so erhalten.
- Nur Omada: Der Site-Name muss als ganzes Wort im Hostnamen des Offloaders stehen (`sitename-offloader`, nicht `sitenameoffloader`). Sonst den Offloader umbenennen oder `offloader_mac` setzen.

## Nach Firmware-Updates

Python und `/opt` überstehen ein Update nicht, Config und Dienst schon. Beim ersten Start nach dem Update merkt der Dienst, dass Python fehlt. Er ruft dann `install-unified-respondd.sh --auto` auf. Das wartet bis zu 30 Minuten aufs Netz, installiert alles neu und startet den Dienst.

## Wie es funktioniert

### Parker

Erkannt wird Parker am Paket `ffbs-mesh-vpn-parker`. Ein `bat0` kann es trotzdem geben.

- Der Knoten sendet nichts von sich aus. **polld** auf jedem Parker-Gateway fragt jeden Knoten per Unicast an `<Präfix>::1`, UDP 1001, ab, und zwar von einem zufälligen Port aus. Jede Antwort reicht polld an yanic weiter.
- Port 1001 gehört Gluons respondd. Deshalb liest `parker_responder.py` die Anfragen nur mit (Packet-Socket) und schickt die AP-Daten an Adresse und Port der jeweiligen Anfrage. Startet polld neu oder fragen mehrere Gateways, passt es sich von selbst an.
- Pro Absender gibt es höchstens alle 10 s eine Antwort (`responder_min_interval`). Anfragen über `br-wan` und `lo` werden ignoriert (`responder_ignore_interfaces`).
- `unicast_*`, `interface` und `multicast_*` aus der Config werden im Parker-Modus nicht verwendet. `multicast_enabled` muss `false` bleiben.

### batman

- unified_respondd sendet im Unicast-Modus jede Minute an yanic, und zwar an dessen Link-Local auf `br-<domain>`, UDP 45124, über `bat0`. Bei FFMUC lassen die Gateways Port 45124 aus dem Mesh durch.
- Beim ersten Lauf lauscht das Skript bis zu 75 s auf `bat0`, bis yanic seine Minutenabfrage schickt, und trägt dessen Adresse ein. Später geht das mit `--find-yanic`.

### Controller über das WAN

Gluon bzw. Parker schickt den Verkehr des Knotens über `main` in den Tunnel. Das Heimnetz steht nur in Routing-Tabelle 1 (WAN). Der Dienst legt deshalb beim Start für jede `controller_url` mit IP eine Regel `to <IP>/32 lookup 1 priority 14000` an und entfernt sie beim Stoppen wieder. Trag in der Config die **IP** des Controllers ein, keinen Namen, denn DNS läuft auf dem Knoten über das Mesh.

## Controller vorbereiten

- Lokalen Benutzer ohne 2FA anlegen, nur lesend (UniFi: *View Only*, Omada: *Viewer*, UISP: Read-only-Token).
- Bei jedem AP unter *Settings → SNMP*: **Location** = `48.1351, 11.5820`, **Contact** = Kontakt für die Karte. APs ohne Standort stehen mit `unknown_location: omit` in der Liste, aber nicht auf der Karte.
- Die Freifunk-SSID muss auf `ssid_regex` passen.
- `offloader_mac`: Der Schlüssel ist der Site-Name, wie der Controller ihn anzeigt (meist `Default`), der Wert die Primär-MAC des Offloaders. Fehlt eine Site, sucht unified_respondd den Offloader selbst: bei UniFi über das Standard-Gateway des AP, bei Omada über den Site-Namen als ganzes Wort im Hostnamen.

## Alte Clients aufräumen (UniFi)

UniFi merkt sich jeden Client, der jemals verbunden war. Mit einer offenen Freifunk-SSID stehen so schnell Hunderte nicht verbundene Geräte im Controller, samt MAC, Hostname und Zeitpunkten. unified_respondd selbst legt keine Einträge an, es liest nur die aktiven Clients.

`unified-respondd-cleanup` vergisst (wie *Forget* in der Oberfläche) alle bekannten Clients, die

- zuletzt im Freifunk-Netz verbunden waren (`network`: Name des Netzes, oder `vlan`: VLAN-ID). Nennt der Controller kein Netz, was bei älteren WLAN-Clients oft so ist, zählt das Netz des WLANs, in dem sie zuletzt waren,
- gerade nicht verbunden sind,
- seit mindestens `min_offline_hours` nicht mehr gesehen wurden,
- weder einen Namen, eine Notiz, eine feste IP noch eine Sperre haben.

Clients aus anderen Netzen und solche, bei denen der Controller kein Netz angibt, bleiben unangetastet.

Einrichten:

1. Im Controller einen **zweiten** lokalen Account ohne 2FA mit Schreibrechten anlegen (Network: *Site Admin*). Der Account für respondd bleibt *View Only*.
2. `sh /root/install-unified-respondd.sh --install-cleanup` hängt den Abschnitt `cleanup:` an die Config an.
3. Dort `username`, `password` und `network` (oder `vlan`) eintragen.
4. Probelauf, ändert nichts und listet die betroffenen Clients: `unified-respondd-cleanup`
5. Passt die Liste: `enabled: true` setzen und `/etc/init.d/unified-respondd restart`. Der Dienst räumt dann alle `interval_minutes` auf. Einmalig von Hand geht es mit `unified-respondd-cleanup --apply -v`.

Controller, Port, Version und `ssl_verify` kommen aus dem oberen Teil der Config, außer sie stehen auch im Abschnitt `cleanup:`. Ein Client, der wiederkommt, taucht im Controller einfach neu auf.

## Fehlersuche

| Meldung / Symptom | Ursache |
|---|---|
| `Connection to <IP> timed out` | Controller nicht über das WAN erreichbar: `ip -4 rule \| grep 14000` und `ping <IP>` prüfen. |
| `[Errno 98] Address in use` | `multicast_enabled: true` in der Config, oder falscher Modus (siehe `head -4 /usr/sbin/unified-respondd`). |
| `Using unicast method` im Log auf einem Parker-Knoten | Wrapper im batman-Modus: Skript neu ausführen, in der Ausgabe muss `Modus: parker` stehen. |
| Cleanup: `kein Netz ... gefunden` | `network` muss genau wie in *Settings → Networks* heißen, oder `vlan` nutzen. |
| Cleanup: `Login failed` / `NoPermission` | Account für cleanup braucht Schreibrechte und darf kein 2FA haben. |
| `ssl_verify must be true, false or the path of a CA file` | Seit 0.3.0 sind leere Werte, `0` und `1` nicht mehr erlaubt: `true` oder `false` eintragen. |
| `InsecureRequestWarning` | harmlos, kommt von `ssl_verify: false` (selbstsigniertes Zertifikat). |
| Neue Version wird nicht geladen | `raw.githubusercontent.com` cacht einige Minuten: statt `main` die Commit-ID in die URL schreiben. |

## Hinweise

- FFMUC empfiehlt im Wiki ([knb:unified-respondd](https://ffmuc.net/wiki/knb:unified-respondd)) eigentlich die zentrale Instanz. Die erreicht einen Controller im Heimnetz aber nicht. Stimm den Betrieb am Offloader kurz mit den Admins ab.
- Python mit Abhängigkeiten braucht rund 40 MB auf `/overlay`. Auf Geräten mit SD-Karte ist das kein Problem, auf kleinen Routern schon.
