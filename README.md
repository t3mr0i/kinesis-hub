# Kinesis Hub

Den Mac mit dem Meta Neural Band steuern. Basis ist [callbacked/kinesis](https://github.com/callbacked/kinesis) mit seiner Oberfläche. Dazu kommen Anpassungen aus anderen Forks und eigene Gesten pro App. Alle Projekte, auf denen das hier aufbaut, stehen unter [Was woher kommt](#was-woher-kommt).

Ein privates Bastelprojekt, nicht von Meta und nicht mit Meta verbunden.

## Starten

```sh
./scripts/build.sh
open dist/Kinesis.app
```

Braucht macOS 14 und Xcode mit Swift 6. Vor dem Neubauen die App beenden.

## Band koppeln

Das Band hat immer nur einen Besitzer. Beim Koppeln wird der Mac der Besitzer, danach geht das Band an Brille und Handy erst wieder nach einem Zurücksetzen und neuem Einrichten in der Meta-App.

1. Bluetooth am Handy und an der Brille ausschalten, falls das Band dort eingerichtet war.
2. Band auf Werkseinstellungen setzen: Taste etwa 16 Sekunden halten. Einen alten Eintrag unter Systemeinstellungen › Bluetooth entfernen.
3. Kopplungsmodus: Taste 3 Sekunden halten, bis das Licht blinkt.
4. In der App auf **pair band** klicken, bei Meta anmelden und die Bluetooth-Anfrage von macOS annehmen.
5. Bedienungshilfen für **Kinesis Hub** erlauben, dann **enable controls**.

## Band aktualisieren

Unter **band** steht, welche Firmware auf dem Band läuft. **check for updates…** fragt bei Meta nach, was es für dieses Band gibt. Erst dieser Klick schickt eine Anfrage, und installiert wird nur nach einer eigenen Bestätigung.

Die App lädt das Paket von Meta, prüft es, schickt es ans Band und lässt das Band selbst Metas Signatur prüfen. Danach installiert das Band, startet neu, und die App vergleicht die Version. Das Senden dauert etwa 20 Minuten. Bis zur Installation lässt es sich abbrechen, und das Band bleibt, wie es ist.

**Risiko:** Geht die Installation schief, kann das Band dauerhaft unbrauchbar sein. Zurück auf die alte Version geht es nicht. Bisher hat diese App ein echtes Band aktualisiert (auf Build 75, im zweiten Anlauf), alles andere ist nur mit einem simulierten Band geprüft.

Im **developer mode** gibt es dazu **rehearse**: Das Band empfängt und prüft alles und verwirft es dann. Nur der Schlüssel für das Paket bleibt auf dem Band.

## Gesten

| Geste | Voreinstellung |
| --- | --- |
| Daumen links / rechts | voriger / nächster Schreibtisch |
| Daumen hoch | Mission Control |
| Daumen runter | Escape |
| Zeigefinger doppelt | Wiedergabe / Pause |
| Mittelfinger doppelt | Ton aus / an |
| Zeigefinger halten und Handgelenk drehen | Lautstärke |

Alles lässt sich unter **gestures** ändern. Mit **add app** bekommt eine App eigene Gesten, die nur gelten, solange sie vorne ist. Was dort nicht gesetzt ist, bleibt wie überall. Browser, Keynote, PowerPoint, Musik-Apps und Vorschau bekommen beim Hinzufügen passende Vorschläge.

**fit to you** unter **gestures** passt die Erkennung an dich an: Du machst jede Geste viermal vor, die App vergleicht, was das Band meldet, und korrigiert vertauschte Gesten, Nachzügler und die Empfindlichkeit beim Drehen. Gespeichert wird das je Band und Handgelenk. Die Erkennung im Band selbst ändert sich dabei nicht.

**cursor** bewegt den Mauszeiger mit dem Arm, **write** schreibt Text mit dem Finger auf einer Fläche. Beides ist experimentell. Schreiben braucht ein Band, auf dem Metas Handschriftmodell liegt, und erkennt nur Englisch.

## Experimente

Unter **experiments** liegen Spiele, die mit den Messwerten des Bands arbeiten. Solange eines offen ist, gehen die Gesten ans Spiel und nicht an den Mac. Das erste ist **air cello**: Arm heben für höhere Töne, Zeigefinger an den Daumen zum Spielen, fester drücken für lauter, Handgelenk drehen für heller. Ohne Band spielst du es mit der Maus. Ein neues Spiel braucht einen Eintrag in `Experiment` ([ExperimentsPage.swift](Sources/Kinesis/ExperimentsPage.swift)) und eine eigene Ansicht.

## Was woher kommt

| Teil | Quelle |
| --- | --- |
| App, Oberfläche, Protokoll, Kopplung, Cursor, Schreiben | [callbacked/kinesis](https://github.com/callbacked/kinesis) |
| Vorarbeit zum Protokoll, Vorlage für die Hand | [callbacked/neural-band-poc](https://github.com/callbacked/neural-band-poc) |
| Neuere Band-Firmware (PSM 129, Verschlüsselung 26) | [PR 13](https://github.com/callbacked/kinesis/pull/13) von [hariDasu](https://github.com/hariDasu/kinesis), nach [band-core](https://gitlab.com/896kb/band-core) |
| Wiederverbinden nach der Kopplung | [PR 15](https://github.com/callbacked/kinesis/pull/15) von [dardevelin](https://github.com/dardevelin/kinesis) |
| Eigene Tastenkürzel, Halten, Drehen pro Finger | [darushimo/kinesis](https://github.com/darushimo/kinesis) |
| Schreiben auf neuerer Firmware, Build für Xcode 27 | [matthewnau/kinesis](https://github.com/matthewnau/kinesis) |
| Firmware-Update des Bands | [air-gestures-android](https://github.com/896kb/air-gestures-android) und [band-core](https://gitlab.com/896kb/band-core) von 896kb (MIT) |
| Idee der Profile pro App | [Shlok-Bhakta/bandit](https://github.com/Shlok-Bhakta/bandit) |

Verwandte Projekte, aus denen hier kein Code steckt: [896kb/air-gestures](https://github.com/896kb/air-gestures) steuert Linux mit dem Band, [jlcjak/neurband](https://github.com/jlcjak/neurband) ist ein offenes Armband zum Selberbauen.

Neues aus dem Original holen:

```sh
git remote add upstream https://github.com/callbacked/kinesis.git
git fetch upstream && git merge upstream/main
```

Der Protokollteil liegt getrennt in `Sources/KinesisCore` und benutzt keine Mac-Oberfläche. Er ist der Teil, den eine iPhone-App später übernehmen kann.

Weitere Notizen: [Bedienung](docs/usage.md), [Protokoll](docs/protocol.md), [Anmeldung bei Meta](docs/enrollment.md).

## Lizenz

[MIT](LICENSE), wie das Original. Hinweise zu übernommenen Teilen: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Das Handmodell steht unter [MIT von Amazon](Sources/Kinesis/Resources/Hand-LICENSE.txt). Das Produktbild des Bands gehört Meta und fällt [nicht unter die MIT-Lizenz](Sources/Kinesis/Resources/Band-image-source.txt).
