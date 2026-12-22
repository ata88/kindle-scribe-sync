# Scribe Sync ✍️ → 🖥

Eine native Mac-App, die deine **Kindle-Scribe-Notizbücher automatisch** auf den Mac holt. Die Handschrift wird **lokal mit KI** in Drucktext umgewandelt. Dazu ist weder Export noch Kabel noch ein Terminal nötig.

- **Eigene App mit drei Spalten wie Mail und Notizen:** intelligente Listen (Alle, Zuletzt geändert, Aufgaben, Zu prüfen), deine Scribe-Ordner und eine ruhige Leseansicht mit dem Originalscan als Inspektor.
- **Korrigieren wie in Word:** Rechtschreibfehler sind rot unterstrichelt, unsichere Stellen gelb markiert. Ein Doppelklick bearbeitet die Seite. Korrekturen gehen nach Apple Notes und bleiben erhalten, wenn du die Seite später auf dem Scribe ergänzt.
- **Lernt aus deinen Korrekturen:** Was du zweimal gleich korrigierst, wird künftig automatisch richtig gemacht. Die KI kennt deine Namen und Begriffe und weiß, welche Buchstaben sie bei dir verwechselt. Alles ist nachvollziehbar und lässt sich zurücknehmen.
- **Apple Notes:** Jedes Notizbuch ist genau *eine* Notiz, die bei Änderungen aktualisiert wird – über iCloud auch auf dem iPhone.
- **Skizzen** werden als echtes Bild des jeweiligen Seitenbereichs eingebettet, an ihrer ursprünglichen Position.
- **Aufgaben:** Checkboxen aus allen Notizbüchern an einem Ort, direkt abhakbar.
- **KI direkt auf dem Mac:** Qwen 3.5 (9B) über Apple MLX. Kein Cloud-Dienst, keine Kosten. Das Modell ist nur im Arbeitsspeicher, während neue Seiten erkannt werden. Mit Live-Vorschau des gerade gelesenen Texts.
- **Predigten aus Logos:** Die zuletzt bearbeiteten Predigten aus dem Predigteditor kommen automatisch als Scribe-PDF auf den Kindle. Du schreibst direkt in den Entwurf. Nach „Teilen › Google Drive“ liest die App deine Handschrift und zeigt jede Notiz an ihrer Stelle in der Predigt.
- **Kindle-Bibliothek:** sehen, was auf dem Kindle liegt; Dokumente löschen und umbenennen.
- **An Kindle senden:** EPUB, PDF, Word, Text oder Bilder in die App ziehen, auf das Dock-Symbol ziehen oder mit *Öffnen mit › Scribe Sync* öffnen. Sie landen drahtlos auf dem Kindle. PDFs bleiben im Original-Layout, auf dem Scribe kannst du darauf schreiben.
- **Spotlight, Mitteilungen, Export als Markdown** (mit den Skizzen als Bilddateien), Deutsch und Englisch umschaltbar.

## Installation

1. Unter [Releases](https://github.com/ata88/kindle-scribe-sync/releases/latest) `ScribeSync-x.y.z.zip` laden und die App in den Ordner **Programme** ziehen.
2. Die App öffnen. Beim allerersten Start meldet macOS, dass die App nicht überprüft werden kann. Dann:
   **Systemeinstellungen › Datenschutz & Sicherheit › „Scribe Sync" wurde blockiert › Trotzdem öffnen**.
   Das ist nur einmal nötig. Der Grund: Die App ist mit einem eigenen Zertifikat signiert, nicht mit einem kostenpflichtigen Apple-Entwicklerkonto.
3. Die Einrichtung in der App folgt drei Schritten:
   1. **Bei Amazon anmelden.** Normale Zugangsdaten, auch für amazon.de-Konten.
   2. **KI-Modell laden.** Einmalig ca. 6 GB.
   3. Beim ersten Schreiben nach Notizen fragt macOS: „Scribe Sync möchte Notizen steuern" → **OK**.

Updates kommen danach automatisch: Die App fragt nach, zeigt, was neu ist, und installiert mit einem Klick.

**Voraussetzungen:**
- Mac mit Apple-Chip (M1 oder neuer)
- macOS 14 oder neuer
- 16 GB RAM empfohlen (für 8 GB gibt es ein kleineres Modell)

## So arbeitet die App

| | |
|---|---|
| **Wann gleicht sie ab?** | Alle 5 Minuten (einstellbar), solange die App läuft – auch mit geschlossenem Fenster. Außerdem nach dem Aufwachen und beim Anschließen ans Netzteil. |
| **Am Netzteil** | Die App gleicht zuverlässig im Hintergrund ab und hält den Mac auf Wunsch wach (Bildschirm darf ausgehen), damit neue Notizen über iCloud auch unterwegs aufs iPhone kommen. Mit zugeklapptem Deckel schläft ein MacBook trotzdem. |
| **Weckt sie den Mac?** | Nie. Im Akkubetrieb wird der Mac weder geweckt noch wach gehalten. |
| **Akkubetrieb** | Einstellbar: normal weiterarbeiten (Texterkennung erst ab x % Akku), nur abrufen und am Netzteil erkennen, oder pausieren. Im Stromsparmodus wartet die Erkennung immer. |
| **Nicht lesbare Seiten** | Eine Seite, die die KI nicht lesen kann, wird dreimal automatisch erneut versucht, danach nur noch auf Wunsch (*Erneut versuchen*). So wird das Modell nicht ständig umsonst geladen. |
| **Arbeitsspeicher** | Das KI-Modell (ca. 6 GB) wird nur geladen, wenn neue oder geänderte Seiten da sind, und danach sofort freigegeben. |
| **Fenster schließen** | Die App läuft weiter, das Symbol in der Menüleiste zeigt den Status. |
| **Beenden** | Über die Menüleiste oder das Dock. Danach läuft nichts mehr: keine Hintergrunddienste, keine Helfer-Prozesse. |
| **Diagnose** | Menü *Abgleich › Diagnose* (⌥⌘D) zeigt Zeitplan, Modell-Speicher, Energie, Amazon-Sitzung, Apple Notes und das komplette Aktivitätsprotokoll. |

### Korrekturen

Ein Doppelklick auf eine Seite öffnet sie zum Bearbeiten, **⌘S** (oder ⌘↩) sichert. Die Notiz in Apple Notes wird sofort aktualisiert. Unter dem Menü *…* einer Seite lassen sich Korrekturen auch wieder zurücksetzen.

Schreibst du auf dem Scribe später weiter auf derselben Seite, liest die KI die Seite neu. Deine Korrekturen werden dabei per Drei-Wege-Abgleich auf Wortebene übernommen. Nur Wörter, die du korrigiert hast und die sich gleichzeitig im neuen Text geändert haben, behalten deine Fassung.

### Lernen aus Korrekturen

Jede gespeicherte Korrektur vergleicht die App mit dem, was die KI gelesen hat. Daraus entstehen:

- **Korrekturregeln:** Gelernt wird nur, was du beim Sichern selbst geändert hast, nicht was beim Zusammenführen einer ergänzten Seite entsteht.
  - Ein falsch gelesenes Wort, das du bei zwei Gelegenheiten gleich korrigiert hast, wird in neuen Seiten sofort korrigiert, solange du dasselbe Wort nicht anderswo so gelassen hast.
  - Ist das gelesene Wort selbst ein gültiges Wort (z. B. „Rad“ → „Rat“), wird es nie automatisch geändert. Die App schlägt es nur vor, wo die Nachbarwörter passen. Das prüft die Rechtschreibprüfung von macOS.
  - Zahlen, Uhrzeiten und umformulierte Sätze werden nie zur Regel.
- **Wörterbuch:** Namen und Begriffe, die du eintippen musstest und die kein Wörterbuch kennt, bekommt die KI beim Lesen als Hinweis. Ähnlich gelesene Wörter schlägt die App zur Korrektur vor.
- **Handschrift:** Buchstaben, die die KI bei dir verwechselt, zum Beispiel u/ü, werden ihr genannt.
- **Vorlieben:** Ab dem dritten Mal übernimmt die App zum Beispiel Aufzählung → Checkbox.

Automatisch korrigierte Seiten tragen die Marke *gelernt*. Darüber lässt sich jede Korrektur einzeln zurücknehmen. Wird eine Regel aktiv, sagt die App das sofort. Eine falsch gelernte Regel lässt sich mit *Vergessen* samt Belegen löschen. Korrigierst du ein Wort, das auch auf anderen Seiten falsch steht, bietet die App *Überall korrigieren* an.

Im Bereich *Lernen* der Seitenleiste findest du:
- die Statistik mit Wochenverlauf;
- alle Regeln, das Wörterbuch und die Vorlieben (zum Bearbeiten);
- *Auf vorhandene Seiten anwenden*;
- Export und Import für einen anderen Mac;
- den Export von Trainingsdaten zum Feinabstimmen eines eigenen Modells.

Bitte nicht direkt in Apple Notes korrigieren: Die Notiz wird bei der nächsten Änderung neu geschrieben.

### Predigten aus Logos

Läuft Logos Bible Software (oder Verbum) auf dem Mac, erscheint in der Seitenleiste *Logos › Predigten*.

- **Lesen:** Scribe Sync liest die Predigten aus dem Predigteditor nur. Sie liegen in `~/Library/Application Support/Logos4/Documents/<Profil>/Documents/Sermon/Sermon.db`. In Logos ändert die App nie etwas.
- **Auswahl:** Standardmäßig hält die App die **3 zuletzt bearbeiteten** Predigten auf dem Scribe aktuell. Einzelne Predigten lassen sich auf *Immer* oder *Nie* stellen.
- **Versand:** Eine neue Fassung geht erst los, wenn du eine Weile nicht mehr daran geschrieben hast (Standard: 10 Minuten). Vor dem allerersten Versand fragt die App einmal nach.
- **Notizen direkt im Entwurf (Standard):** Schreib auf dem Scribe in den Entwurf und wähle dann im Dokument *Teilen › Google Drive* (oder OneDrive). Scribe Sync findet das PDF im Drive-Ordner auf dem Mac. Es vergleicht jede Seite mit dem gesendeten Original, liest deine Handschrift mit der lokalen KI und zeigt jede Notiz mit Seite, Abschnitt und Stelle.
  - Danach legt die App das PDF aus Google Drive in den Papierkorb. Das lässt sich abschalten.
  - Fassungen mit deiner Handschrift entfernt die App nie selbst.
- **Notizen in einem eigenen Notizbuch:** Lege auf dem Scribe ein Notizbuch mit dem Namen der Predigt an. Die App ordnet es zu und ersetzt die Lesekopie bei Änderungen automatisch. Dafür muss die Kindle-Bibliothek verbunden sein.
- **Fehler und Updates:** Ein unbekanntes Logos-Format nach einem Update meldet die App, statt zu raten. Unter *Diagnose* siehst du, was sie gelesen hat.

### Bibelstellen

Bibelstellen in deinen Notizen erkennt die App, zum Beispiel „Joh 10,11-14“, „1. Kor 13“, „Ps 23“ oder „John 3:16“. Sie werden zu Links: Mit Logos öffnet sich die Stelle dort, sonst auf ref.ly. Das gilt auch in Apple Notes.

- An jeder Seite zeigt eine Marke ihre Stellen. Darüber erreichst du auch Predigten über denselben Text.
- Bei jeder Predigt sammelt die Karte *Notizen zu diesen Bibelstellen* alles, was du zu ihren Texten geschrieben hast.
- ⌘K mit einer Stelle („Joh 10“) findet alle Seiten und Predigten dazu.

### Leseliste: Webseiten auf dem Scribe

*Kindle › Leseliste* schickt Artikel aus dem Web als ruhiges PDF ohne Rand an den Scribe. [Mozilla Readability](https://github.com/mozilla/readability) (Apache-2.0, in der App enthalten) findet den Artikel und lässt Werbung und Menüs weg.

- **Links hinzufügen:** Link ins Adressfeld einfügen oder auf *Leseliste* ziehen. Alternativ das Lesezeichen „Auf dem Scribe lesen“ im Browser antippen (`scribesync://read?url=…`) oder *Dienste › Auf dem Scribe lesen* wählen.
- **Aufräumen:** Nach 14 Tagen entfernt die App die Seite wieder vom Kindle (7/14/30 Tage oder nie). *Behalten* nimmt eine Seite davon aus. Gelöscht wird nur, was die Leseliste gesendet hat, erkannt am genauen Titel und am Autor „Leseliste“. Dafür muss die Kindle-Bibliothek verbunden sein.
- **Sammlung:** Amazon erlaubt keine Sammlungen von außen. Alle Seiten tragen deshalb den Autor „Leseliste“ und stehen auf dem Kindle nach Autor sortiert zusammen.
- **Laden:** Die Seite lädt in einer privaten Sitzung ohne deine Cookies. Bezahlartikel kommen daher meist nur als Anriss an.

### An Kindle senden

Bereich *Kindle › An Kindle senden* in der Seitenleiste. Es gibt zwei Wege, die Datei zu übertragen:

| | |
|---|---|
| **Direkt** (Standard) | Die App meldet sich einmal auf Amazons Anmeldeseite an, so wie Amazons eigene App „Send to Kindle für Mac“. Danach wählst du das Gerät, zum Beispiel deinen Scribe. Erlaubt sind EPUB, PDF, DOC(X), TXT, RTF, HTML und Bilder bis 200 MB. Titel und Autor liest die App aus der Datei. |
| **Per E-Mail** (Ausweichweg) | Die Datei geht als Anhang über die App Mail an deine persönliche `…@kindle.com`-Adresse, höchstens 50 MB. Deine Absenderadresse muss bei Amazon unter *Inhalte und Geräte › Einstellungen › Persönliche Dokumente* als genehmigt eingetragen sein. |

Dateien, die noch nicht gesendet sind, bleiben in der Warteschlange, auch über einen Neustart hinweg. Ein fehlgeschlagener Versand lässt sich mit *Erneut senden* wiederholen.

### Kindle-Bibliothek

*Kindle › Kindle-Bibliothek* zeigt, was in deiner Kindle-Bibliothek liegt: persönliche Dokumente und gekaufte Bücher, mit Suche. Die Daten kommen von Amazons Seite „Inhalte und Geräte verwalten“. Dafür meldest du dich einmal an und wählst den Amazon-Shop, bei dem dein Kindle registriert ist, etwa amazon.de.

- **Löschen** entfernt ein Dokument aus der Bibliothek und von allen Geräten. Gekaufte Bücher löscht die App bewusst nicht, denn das würde den Kauf endgültig entfernen.
- **Umbenennen:** Amazon kann Dokumente nicht umbenennen. Die App sendet das Dokument deshalb unter dem neuen Titel erneut und löscht danach die alte Fassung. Bei Dateien, die mit Scribe Sync gesendet wurden, nimmt sie dafür das aufbewahrte Original. Bei anderen fragt sie einmal nach der Originaldatei.

### Wie kommen die Notizen vom Scribe?

Der Scribe synchronisiert seine Notizbücher selbst in die Amazon-Cloud. Für alle Länder liegen sie auf `read.amazon.com`. Die App nutzt die interne Schnittstelle von Kindle for Web:

| Endpunkt | Zweck |
|---|---|
| `GET /kindle-notebook/api/notes` | Ordner und Notizbücher |
| `GET /openNotebook?notebookId=…&marketplaceId=…` | Seitenzahl, Änderungszeit, Render-Token |
| `GET /renderPage?startPage=…` | Seiten als PNG |

Das ist eine **inoffizielle Schnittstelle**. Wenn Amazon sie ändert, zeigt die Diagnose den Fehler, und die App muss angepasst werden.

Daten verlassen deinen Mac nur zu Amazon (Notizbücher abrufen, Dateien an den Kindle senden) und zu Hugging Face (einmaliger Modell-Download). Dazu kommen die Webseiten, die du selbst auf die Leseliste setzt. Bibelstellen öffnen ref.ly nur, wenn du ohne Logos darauf klickst. Die Amazon-Anmeldung liegt verschlüsselt im Datenordner der App. Den Schlüssel dazu verwahrt die Secure Enclave deines Macs, auf einem anderen Computer ist die Datei wertlos.

## Entwicklung

Der Code ist zweigeteilt:
- **`Sources/KSSCore`**: plattformunabhängige Logik (Amazon, Sync-Engine, Korrektur-Abgleich, Notes-HTML), getestet auf Linux und macOS mit `swift test`.
- **`App/`**: die SwiftUI-App (XcodeGen-Projekt), mit MLX für das Modell, Sparkle für Updates und AppleScript für Notizen.

Die App bauen (Xcode 26+, Apple-Chip):

```bash
brew install xcodegen
```

```bash
scripts/build-app.sh
```

Ein Release erstellen: Release-Notes als `docs/releases/<version>.md` nach `main` bringen. Der Workflow `.github/workflows/release.yml` baut, signiert, legt den Tag `v<version>` an und veröffentlicht App und Update-Feed. Er braucht die Repository-Secrets `SPARKLE_PRIVATE_KEY` und `SIGNING_CERT_P12`.

Den Umstieg vom früheren Kommandozeilen-Tool `kss` beschreibt [docs/MIGRATION.md](docs/MIGRATION.md).

Lizenz: MIT
