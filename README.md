# 98_Moonraker.pm

FHEM-Modul für **Klipper-3D-Drucker** – verbindet sich über die Websocket-Schnittstelle von [Moonraker](https://github.com/Arksine/moonraker) direkt mit dem Drucker, ohne Home Assistant, ohne MQTT-Broker und ohne Polling.

> Entwickelt für: **Anycubic 4Max mit Klipper** (Moonraker v0.11, Mainsail), sollte mit jedem Klipper/Moonraker-Drucker funktionieren  
> **Status:** Version 1.1.1. Status-Readings, Restzeit, Schicht und Kamerabild laufen im Praxistest am echten Drucker. Die **Steuerbefehle** (Pause, Abbrechen, Temperaturen …) sind **noch nicht am echten Drucker getestet**. Rückmeldungen per Issue sind willkommen.

---

## Inhalt

- [Funktionsweise](#funktionsweise)
- [Voraussetzungen](#voraussetzungen)
- [Installation](#installation)
- [Einrichtung](#einrichtung)
- [Attribute](#attribute)
- [Set-Befehle](#set-befehle)
- [Get-Befehle](#get-befehle)
- [Internals](#internals)
- [Readings](#readings)
- [Beispiel-Konfiguration](#beispiel-konfiguration)
- [Webapp](#webapp)
- [Tipp: exakte Schichtanzeige mit OrcaSlicer](#tipp-exakte-schichtanzeige-mit-orcaslicer)
- [Hintergrund: Protokoll](#hintergrund-protokoll)

---

## Funktionsweise

Das Modul baut eine dauerhafte, nicht-blockierende Websocket-Verbindung zu Moonraker auf (FHEM-`DevIo`, Standardport 7125) und spricht dort JSON-RPC.

```
ws://<host>:7125/websocket → server.info → printer.objects.list → printer.objects.subscribe → Readings
```

Moonraker schickt danach jede Änderung von selbst (`notify_status_update`). Das Modul fasst die Änderungen zusammen und schreibt die Readings höchstens alle `updateInterval` Sekunden (Standard 5). Statuswechsel wie *Druck gestartet*, *pausiert* oder *fertig* kommen sofort.

- **Restzeit und Ende** werden aus der Slicer-Schätzung der Datei (`server.files.metadata`) berechnet und mit zunehmendem Fortschritt mit der tatsächlichen Druckgeschwindigkeit gemischt.
- **Schicht**: kommt von Klipper, wenn der Slicer `SET_PRINT_STATS_INFO` sendet. Sonst schätzt das Modul sie aus der Z-Höhe (alle 5 s abgefragt, mit Filter gegen Z-Hops).
- **Klipper-Neustarts** und Verbindungsabbrüche werden erkannt, das Modul verbindet sich und abonniert selbstständig neu.
- **Kamerabild**: von einer beliebigen HTTP-Adresse, die ein JPEG liefert (z. B. eine IP-Kamera mit Basic-Login). Ohne eigene Adresse nimmt das Modul die erste in Moonraker eingetragene Webcam. Kamera und Drucker dürfen also aus verschiedenen Quellen kommen.

---

## Voraussetzungen

- FHEM ab Version 6.x
- Perl-Module: `JSON` oder `JSON::PP` (`JSON::PP` ist Standard-Perl)
- `DevIo`, `HttpUtils` (FHEM-intern, immer vorhanden)
- Klipper mit Moonraker im lokalen Netzwerk
- Moonraker muss den FHEM-Rechner zulassen: entweder über `trusted_clients` in `moonraker.conf` (Abschnitt `[authorization]`) oder mit einem API-Key (`set <name> apiKey …`)

---

## Installation

1. `98_Moonraker.pm` in das FHEM-Modulverzeichnis kopieren:

```bash
cp FHEM/98_Moonraker.pm /opt/fhem/FHEM/
```

2. FHEM neu starten oder das Modul laden:

```
reload 98_Moonraker
```

3. *(Optional)* Webapp installieren:

```bash
cp -r www/moonraker /opt/fhem/www/
```

---

## Einrichtung

### 1. Device anlegen

IP-Adresse oder Hostname des Rechners, auf dem Moonraker läuft (z. B. Raspberry Pi), optional mit Port:

```
define Drucker Moonraker 192.168.1.50
define Drucker Moonraker klipper.local:7125
```

Das Reading `connection` zeigt `connected`, sobald die Verbindung steht, `klippyState` zeigt den Zustand von Klipper.

### 2. *(Optional)* API-Key

Nur nötig, wenn Moonraker den FHEM-Rechner nicht über `trusted_clients` zulässt. Der Key wird im internen FHEM-Schlüsselspeicher abgelegt und erscheint **nicht** in der Konfigurationsdatei:

```
set Drucker apiKey 0123456789abcdef0123456789abcdef
```

### 3. *(Optional)* Kamera

```
attr Drucker snapshotUrl http://192.168.1.60/axis-cgi/jpg/image.cgi?resolution=1280x720
set Drucker snapshotAuth benutzer:passwort
```

Die Anmeldung (HTTP Basic) wird ebenfalls im Schlüsselspeicher abgelegt. Ohne `snapshotUrl` nimmt das Modul die Webcam aus Moonraker (Internal `WEBCAM_SNAPSHOT`).

---

## Attribute

| Attribut | Standard | Beschreibung |
|---|---|---|
| `updateInterval` | `5` | Readings höchstens alle n Sekunden aktualisieren (1–300), Statuswechsel immer sofort |
| `hostReadings` | `1` | `0` = keine Readings zu CPU-Temperatur und -Last des Moonraker-Rechners |
| `snapshotUrl` | Webcam aus Moonraker | HTTP-Adresse eines JPEG-Bildes |
| `snapshotPath` | `<modpath>/www/snapshots` | Verzeichnis für Kamerabilder |
| `snapshotInterval` | `0` | Während eines Drucks alle n Sekunden ein Kamerabild speichern (min. 10) |
| `snapshotOnFinish` | `0` | `1` = Kamerabild, wenn ein Druck fertig ist, abgebrochen wird oder fehlschlägt |
| `disable` | `0` | `1` = Verbindung trennen und deaktivieren |
| `event-min-interval` | – | Empfohlen für Temperaturen, Heizleistung und Lüfter, um DbLog zu entlasten |

---

## Set-Befehle

| Befehl | Beschreibung |
|---|---|
| `set <name> pause` / `resume` / `cancel` | Laufenden Druck pausieren, fortsetzen, abbrechen |
| `set <name> emergencyStop` | Not-Aus (`M112`), danach ist `firmwareRestart` nötig |
| `set <name> bedTemp <°C>` / `nozzleTemp <°C>` | Solltemperaturen (`M140`/`M104`), Grenzen aus `printer.cfg` |
| `set <name> fanPart <0–100>` | Bauteillüfter in Prozent |
| `set <name> speedPercent <10–300>` | Geschwindigkeitsfaktor (`M220`) |
| `set <name> flowPercent <50–150>` | Flussfaktor (`M221`) |
| `set <name> home` / `motorsOff` | Referenzfahrt (`G28`) / Motoren aus (`M84`), nicht während eines Drucks |
| `set <name> gcode <G-Code>` | Beliebigen G-Code senden, mehrere Zeilen mit `\n` trennen |
| `set <name> macro <Name>` | Klipper-Makro ausführen (Auswahlliste, Makros mit `_` am Anfang werden ausgeblendet) |
| `set <name> startPrint <Datei>` | Datei aus dem `gcodes`-Ordner drucken |
| `set <name> firmwareRestart` / `restart` | Klipper `FIRMWARE_RESTART` / `RESTART` |
| `set <name> snapshot` | Kamerabild speichern |
| `set <name> snapshotAuth <benutzer:passwort>\|<Base64>\|-` | Kamera-Anmeldung speichern (`-` löscht) |
| `set <name> apiKey <Key>\|-` | Moonraker-API-Key speichern (`-` löscht) |
| `set <name> refresh` | Neu abonnieren (vollständiger Status) |
| `set <name> reconnect` | Verbindung neu aufbauen |

> Fehler von G-Code-Befehlen stehen im Reading `lastGcodeError`.

---

## Get-Befehle

| Befehl | Beschreibung |
|---|---|
| `get <name> status` | Abonnierter Druckerstatus als JSON (zur Fehlersuche) |
| `get <name> metadata` | Slicer-Metadaten der aktuellen Datei als JSON |

---

## Internals

| Internal | Beschreibung |
|---|---|
| `HOST` / `PORT` | Moonraker-Rechner |
| `DeviceName` | `ws:<HOST>:<PORT>/websocket` |
| `MOONRAKER_VERSION` | Version von Moonraker |
| `MACROS` | Verfügbare Klipper-Makros (für die Webapp) |
| `WEBCAM_SNAPSHOT` | Snapshot-Adresse der ersten Webcam aus Moonraker |
| `VERSION` | Modulversion |

---

## Readings

### Druckauftrag

| Reading | Einheit | Beschreibung |
|---|---|---|
| `state` | – | z. B. `printing 64%`, `paused 64%`, `standby`, `complete`, `klippy shutdown`, `disconnected` |
| `printState` | – | Klipper-Status: `standby`, `printing`, `paused`, `complete`, `cancelled`, `error` |
| `klippyState` / `klippyMessage` | – | `ready`, `startup`, `shutdown`, `error`, `disconnected` und Meldung von Klipper |
| `connection` | – | `connected` / `disconnected` |
| `progress` | % | Fortschritt (M73 des Slicers, sonst Dateiposition) |
| `remainingTime` / `remainingTimeHHMM` | min / h:mm | Restzeit |
| `endTime` | HH:MM | Voraussichtliches Ende |
| `estimatedTime` | min | Schätzung des Slicers |
| `layer` / `totalLayers` | – | Aktuelle Schicht / Schichten gesamt |
| `printName` / `gcodeFile` | – | Name des Auftrags / Datei |
| `startTime` | – | Start des Auftrags |
| `printDuration` | min | Reine Druckzeit (ohne Aufheizen und Pausen) |
| `filamentUsed` / `filamentWeight` | m / g | Verbrauch bisher / Gewicht laut Slicer |
| `displayMessage` / `printMessage` | – | Displaytext (`M117`) / Fehlermeldung des Auftrags |
| `lastPrintName` / `lastPrintResult` / `lastPrintDuration` / `lastPrintEnd` | – | Letzter beendeter Druck |

### Temperaturen, Lüfter, Geschwindigkeit

| Reading | Einheit | Beschreibung |
|---|---|---|
| `nozzleTemp` / `nozzleTarget` / `nozzlePower` | °C / °C / % | Düse Ist / Soll / Heizleistung |
| `bedTemp` / `bedTarget` / `bedPower` | °C / °C / % | Druckbett Ist / Soll / Heizleistung |
| `temp_<sensor>` | °C | Weitere `temperature_sensor` / `temperature_fan` aus `printer.cfg` |
| `fanPart` | % | Bauteillüfter |
| `speedPercent` / `flowPercent` | % | Geschwindigkeits- und Flussfaktor |

### Sonstiges

| Reading | Beschreibung |
|---|---|
| `filamentSensor` | `detected`, `empty`, `disabled` (weitere Sensoren: `filamentSensor_<name>`) |
| `homedAxes` | Referenzierte Achsen, z. B. `xyz` oder `none` |
| `idleState` | `Idle`, `Ready`, `Printing` (idle_timeout) |
| `hostCpuTemp` / `hostCpuUsage` | CPU-Temperatur und -Last des Moonraker-Rechners |
| `snapshotFile` / `snapshotTime` / `snapshotSize` / `snapshotState` | Letztes Kamerabild |
| `lastGcodeError` | Letzte Fehlermeldung von Klipper (`!! …`) |
| `lastError` | Letzter Verbindungsfehler |

---

## Beispiel-Konfiguration

```perl
define Werkstatt_4Max Moonraker 192.168.1.50
attr Werkstatt_4Max alias Anycubic 4Max
attr Werkstatt_4Max icon it_printer
attr Werkstatt_4Max snapshotUrl http://192.168.1.60/axis-cgi/jpg/image.cgi?resolution=1280x720
attr Werkstatt_4Max snapshotInterval 300
attr Werkstatt_4Max snapshotOnFinish 1
attr Werkstatt_4Max event-min-interval nozzleTemp:60,bedTemp:60,nozzlePower:60,bedPower:60,fanPart:60,hostCpuTemp:300,hostCpuUsage:300,filamentUsed:60
attr Werkstatt_4Max DbLogExclude .*
attr Werkstatt_4Max DbLogInclude printState,progress,nozzleTemp,bedTemp,layer

# Kamera-Anmeldung einmalig setzen – erscheint NICHT in fhem.cfg:
# set Werkstatt_4Max snapshotAuth benutzer:passwort

# Pushover-Meldung mit Kamerabild, wenn ein Druck endet
define Meldung_4Max_Druckende notify Werkstatt_4Max:printState:.(complete|cancelled|error) {\
  my $res = $EVTPART1;;\
  InternalTimer(gettimeofday() + 15, sub {\
    my $file = ReadingsVal('Werkstatt_4Max', 'snapshotFile', '');;\
    my $txt  = $res eq 'complete' ? 'Der Druck ist fertig.' : "Der Druck wurde beendet ($res).";;\
    fhem("set pushmsg msg title=\"3D-Drucker\" $txt attachment=\"$file\"");;\
  }, undef);;\
}
```

---

## Webapp

Unter `www/moonraker/index.html` liegt eine Single-File-Webapp (gleicher Aufbau wie die Webapp von [FHEM-BambuLab](https://github.com/eckonator/FHEM-BambuLab)) mit:

- **Fortschrittsring** mit Restzeit, voraussichtlichem Ende, Schicht und Filamentverbrauch
- **Steuerung**: Pause/Fortsetzen, Abbrechen und Not-Aus (jeweils mit Rückfrage), Geschwindigkeits- und Flussfaktor
- **Kamera**: letztes Kamerabild, neues Bild auf Knopfdruck
- **Temperaturen** mit Plus/Minus und Voreinstellungen (Heizung aus, PLA, PETG), zusätzliche Temperatursensoren
- **Lüfter** als Regler
- **Werkzeuge**: Referenzfahrt, Motoren aus und die Klipper-Makros aus `printer.cfg` als Knöpfe (nicht während eines Drucks)
- **Meldungen**: Klipper-Fehler, G-Code-Fehler, Filamentsensor; Knopf für `FIRMWARE_RESTART`, wenn Klipper abgeschaltet ist
- **Letzter Druck** und Geräteinfos (Moonraker-Version, Host-CPU)
- **Verlaufs-Charts** (Tab): Temperaturen und Fortschritt über 6 h / 24 h / 7 Tage aus DbLog

<img src="screenshots/webapp-live.png" width="48%" alt="Webapp Screenshot Live"> <img src="screenshots/webapp-verlauf.png" width="48%" alt="Webapp Screenshot Verlauf">

### Webapp installieren

```bash
cp -r www/moonraker /opt/fhem/www/
```

Aufruf im Browser:

```
http://<fhem-ip>:8083/fhem/moonraker/index.html
```

Mit FHEM-Login sucht die Webapp das erste Moonraker-Device selbst. Sonst über das Einstellungs-Icon (⚙) konfigurieren:
- **FHEM URL**: z. B. `/fhem` (selber Host) oder `http://192.168.1.x:8083/fhem`
- **FHEM Device-Name**: Name des Moonraker-Devices
- **DbLog Device-Name**: `DBLOG` (für den Verlaufs-Tab)

Die Einstellungen werden im Browser-`localStorage` gespeichert. Hinter einem Reverse-Proxy mit Zugangsschlüssel im Pfad (`/<schlüssel>/fhem/moonraker/…`) erkennt die Webapp das selbst. Liefert der Proxy den Header `X-App-Mode: ro`, blendet sie alle Steuerelemente aus.

---

## Tipp: exakte Schichtanzeige mit OrcaSlicer

Damit Klipper die Schicht selbst kennt, in OrcaSlicer im Druckerprofil unter *Maschinen-G-Code* eintragen:

- **Start-G-Code** (am Anfang): `SET_PRINT_STATS_INFO TOTAL_LAYER=[total_layer_count]`
- **G-Code beim Schichtwechsel**: `SET_PRINT_STATS_INFO CURRENT_LAYER={layer_num + 1}`

Dafür muss das Makro `SET_PRINT_STATS_INFO` in Klipper vorhanden sein (Mainsail- bzw. Fluidd-Konfiguration bringt es mit).

---

## Hintergrund: Protokoll

Moonraker-API: [moonraker.readthedocs.io/en/latest/web_api](https://moonraker.readthedocs.io/en/latest/web_api/)

```
Verbindung:  ws://<host>:7125/websocket (optional Header X-Api-Key)
Anmelden:    {"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"FHEM",...},"id":1}
Abonnieren:  {"method":"printer.objects.subscribe","params":{"objects":{"print_stats":null,"extruder":["temperature","target","power"],...}}}
Änderungen:  {"method":"notify_status_update","params":[{"extruder":{"temperature":215.3}}, <eventtime>]}
Klipper:     notify_klippy_ready / notify_klippy_shutdown / notify_klippy_disconnected
Befehle:     printer.print.pause|resume|cancel|start, printer.gcode.script, printer.emergency_stop
Metadaten:   server.files.metadata {"filename": "..."} → estimated_time, layer_height, object_height ...
```

---

## Lizenz

GPL v2 – siehe [LICENSE](LICENSE)

## Autor

Markus Eckert · [github.com/eckonator](https://github.com/eckonator)

---

## Verwandte Module / Links

- [FHEM-BambuLab](https://github.com/eckonator/FHEM-BambuLab) – FHEM-Modul für Bambu Lab 3D-Drucker
- [Moonraker](https://github.com/Arksine/moonraker) – API-Server für Klipper
- [Klipper](https://www.klipper3d.org/) – 3D-Drucker-Firmware
