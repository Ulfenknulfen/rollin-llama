// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// The page's languages. English is the source: the texts stand in index.html
// and app.js, and the tables here are keyed by the English text. A text
// without an entry shows in English, so a changed one never shows an outdated
// translation. tools/flasher_i18n_check.mjs reports both cases.
//
// In index.html: data-i18n translates an element's content, data-i18n-title
// its tooltip. In app.js: tr('text {name}', { name }) gives a text that is
// turned into a string only when it is shown, and setText() / setTitle()
// remember it, so a language switch also changes what is on the page already
// and never needs a reload (which would drop the connection to the board).

export const DE = {
  "Flash firmware releases and upload your own ROM dumps to the Rollin' Llama wavetable board — entirely in the browser. ROM files are verified and converted locally; nothing is uploaded anywhere.":
    "Firmware-Releases flashen und eigene ROM-Dumps auf das Wavetable-Board Rollin' Llama laden – komplett im Browser. ROM-Dateien werden lokal geprüft und umgewandelt; nichts wird ins Internet hochgeladen.",
  'This page needs WebMIDI and WebUSB — use Chrome or a Chromium-based browser.':
    'Diese Seite braucht WebMIDI und WebUSB – bitte Chrome oder einen Chromium-basierten Browser verwenden.',
  'Connect': 'Verbinden',
  'Put board in BOOTSEL mode': 'Board in den BOOTSEL-Modus versetzen',
  'Connect to board': 'Mit dem Board verbinden',
  'Verifying ROMs…': 'ROMs werden geprüft …',
  'Plug the board in over USB, then press the button.':
    'Board per USB anschließen, dann den Knopf drücken.',
  'On Windows, the browser needs a one-time driver step before it can talk to the board — <a href="#" id="win-help">how to set that up</a>.':
    'Unter Windows muss einmalig ein Treiber eingerichtet werden, bevor der Browser mit dem Board sprechen kann – <a href="#" id="win-help">so geht das</a>.',
  'Persona': 'Persona',
  'Switches persona live while the board is in normal (MIDI) mode, the same as the button on the board. The board starts the last persona again on the next power-up.':
    'Wechselt die Persona im laufenden Betrieb, solange das Board im normalen Modus (MIDI) ist – genau wie der Taster auf dem Board. Beim nächsten Einschalten startet das Board wieder die letzte Persona.',
  'Display': 'Display',
  'What the synth shows on its front panel, live from the board. The CM-32L has no panel, but its firmware writes to one all the same.':
    'Was der Synth auf seiner Frontanzeige zeigt, kommt live vom Board. Der CM-32L hat keine Anzeige, seine Firmware schreibt aber trotzdem auf eine.',
  'This synth has no original front panel, so this one is made up: the 16 MIDI channels as the board receives them. Click a channel for its instrument and settings.':
    'Dieser Synth hat keine originale Frontanzeige, diese hier ist erfunden: die 16 MIDI-Kanäle, wie das Board sie empfängt. Ein Klick auf einen Kanal zeigt sein Instrument und seine Einstellungen.',
  'Modelled on the display of the Yamaha MU2000, whose samples this synth plays. No Yamaha firmware runs here: the picture is made from the MIDI messages the board receives. Click a channel for its instrument and settings.':
    'Dem Display des Yamaha MU2000 nachempfunden, dessen Samples dieser Synth spielt. Hier läuft keine Yamaha-Firmware: Das Bild entsteht aus den MIDI-Nachrichten, die das Board empfängt. Ein Klick auf einen Kanal zeigt sein Instrument und seine Einstellungen.',
  'Click a part in the level meter for its instrument and settings, again for the original panel. These values come from the MIDI messages the board receives, with the General MIDI names.':
    'Ein Klick auf einen Part in der Pegelanzeige zeigt sein Instrument und seine Einstellungen, ein zweiter wieder die originale Anzeige. Diese Werte stammen aus den MIDI-Nachrichten, die das Board empfängt, mit den Namen von General MIDI.',
  'Part': 'Part',
  'Show text messages cleanly': 'Texte sauber anzeigen',
  'Every text a game or MIDI file sends stays for at least 5 seconds, with no old characters behind it, even if the synth overwrites or ignores it. Off: exactly what the synth shows.':
    'Jeder Text, den ein Spiel oder eine MIDI-Datei schickt, bleibt mindestens 5 Sekunden stehen, ohne alte Zeichen dahinter, auch wenn der Synth ihn überschreibt oder ignoriert. Aus: genau das, was der Synth zeigt.',
  'MIDI channel': 'MIDI-Kanal',
  'BeepBlaster: Beep mode': 'BeepBlaster: Beep-Modus',
  'The board\'s mode jumper: off = Beeptable mode (BTS), on = BeepBlaster mode. The BeepBlaster starts in BTS mode unless its start mode under "Synth defaults" is Beep. A long press (1 s) on the board\'s button switches it too.':
    'Der Modus-Jumper des Boards: aus = Beeptable-Modus (BTS), an = BeepBlaster-Modus. Der BeepBlaster startet im BTS-Modus, außer sein Startmodus unter „Synth-Startwerte“ steht auf Beep. Ein langer Druck (1 s) auf den Taster des Boards schaltet ebenfalls um.',
  'OPL3: instrument set': 'OPL3: Instrumenten-Set',
  'Switches live, without a restart. Own sets are loaded in BOOTSEL mode, under "OPL3 instrument sets". The OPL3 starts with the SB16 Windows Instruments (the Windows 9x Sound Blaster 16 FM driver\'s) unless "Synth defaults" says otherwise. A long press (1 s) on the board\'s button goes to the next set. <a href="https://github.com/sneakernets/DMXOPL" target="_blank" rel="noopener">DMXOPL</a> is by Sneakernets.':
    'Schaltet sofort um, ohne Neustart. Eigene Sets lädst du im BOOTSEL-Modus unter „OPL3-Instrumenten-Sets“. Der OPL3 startet mit den SB16 Windows Instruments (die des FM-Treibers der Sound Blaster 16 unter Windows 9x), außer unter „Synth-Startwerte“ steht etwas anderes. Ein langer Druck (1 s) auf den Taster des Boards wechselt zum nächsten Set. <a href="https://github.com/sneakernets/DMXOPL" target="_blank" rel="noopener">DMXOPL</a> stammt von Sneakernets.',
  'Synth defaults': 'Synth-Startwerte',
  'The starting values of each synth, for the parameters the originals take over MIDI. The board sends them after the persona starts and again after every reset a game or MIDI file sends (GS Reset, GM System On, an MT-32 reset); anything the music sets afterwards still wins. "Original" leaves the synth\'s own value. Changes apply live while the persona runs; the board keeps them only when you press "Save" (until then a power-off forgets them, and trying values out costs no flash writes). "Default" next to a parameter and "Restore defaults" set it back to original and send that value at once. For the BeepBlaster and the OPL3 it sets the mode they start in; their switches still flip it while they run. The vintage output stage is a switch of its own for each of the MT-32, CM-32L, SC-55 mk1 and SC-55 mk2: no MIDI message, and off by default (flat, bit-exact). "Export CSV" and "Import CSV" keep presets as a spreadsheet file; an import is checked first and needs "Save" like any edit.':
    'Die Startwerte jedes Synths, für die Parameter, die die Originale per MIDI annehmen. Das Board sendet sie nach dem Start der Persona und erneut nach jedem Reset, den ein Spiel oder eine MIDI-Datei schickt (GS Reset, GM System On, ein MT-32-Reset); was die Musik danach einstellt, hat weiterhin Vorrang. „Original“ belässt den eigenen Wert des Synths. Änderungen wirken sofort, solange die Persona läuft; dauerhaft behält das Board sie erst mit „Speichern“ (bis dahin sind sie nach dem Ausschalten weg, und Ausprobieren kostet keine Flash-Schreibzyklen). „Standard“ neben einem Parameter und „Alles zurücksetzen“ stellen den Originalwert wieder her und senden ihn sofort. Bei BeepBlaster und OPL3 legt der Startwert fest, in welchem Modus sie starten; ihre Schalter wechseln ihn im Betrieb weiterhin. Die Vintage-Ausgangsstufe hat für MT-32, CM-32L, SC-55 mk1 und SC-55 mk2 je einen eigenen Schalter: keine MIDI-Nachricht, standardmäßig aus (linear, bitgenau). „CSV exportieren“ und „CSV importieren“ sichern Einstellungen als Tabellendatei; ein Import wird zuerst geprüft und braucht wie jede Änderung „Speichern“.',
  'Save': 'Speichern',
  'Restore defaults': 'Alles zurücksetzen',
  'Export CSV': 'CSV exportieren',
  'Import CSV': 'CSV importieren',
  'Volume': 'Lautstärke',
  'Headphone / line-out level, set live while the board is in normal (MIDI) mode. The board stores the value a few seconds after the last change and restores it on power-up.':
    'Pegel des Kopfhörer-/Line-Ausgangs, sofort wirksam, solange das Board im normalen Modus (MIDI) ist. Das Board speichert den Wert ein paar Sekunden nach der letzten Änderung und stellt ihn beim Einschalten wieder her.',
  'Set': 'Setzen',
  'Voice bank': 'Klangbank',
  'Voice': 'Klang',
  'Octave': 'Oktave',
  'Detune': 'Verstimmung',
  'Pan': 'Panorama',
  'Left': 'Links',
  'Centre': 'Mitte',
  'Right': 'Rechts',
  'Setup': 'Setup',
  'Portamento': 'Portamento',
  'Pitch bend range': 'Pitch-Bend-Bereich',
  'Playing mode': 'Spielweise',
  'Poly': 'Poly',
  'Mono': 'Mono',
  'Instrument 1': 'Instrument 1',
  'Instrument 2': 'Instrument 2',
  'Single': 'Single',
  'from the setup': 'vom Setup',
  'from the voice': 'vom Klang',
  'Single: 8 notes': 'Single: 8 Noten',
  'Mono 8: 8 channels, 1 note each': 'Mono 8: 8 Kanäle, je 1 Note',
  'Dual: 2 voices layered, 4 notes': 'Dual: 2 Klänge übereinander, 4 Noten',
  'Split: 2 voices, split at C': 'Split: 2 Klänge, geteilt bei C',
  'The FB-01\'s own configurations 17 to 20.': 'Die eigenen Konfigurationen 17 bis 20 des FB-01.',
  'Plays in every setup but Single.': 'Spielt in jedem Setup außer Single.',
  'Vintage output stage': 'Vintage-Ausgangsstufe',
  'Output': 'Ausgang',
  'LED': 'LED',
  'MIDI LED': 'MIDI-LED',
  'Brightness of this LED': 'Helligkeit dieser LED',
  'Only for the LED on this page.': 'Nur für die LED auf dieser Seite.',
  'Without MIDI': 'Ohne MIDI',
  'Breathe': 'Atmen',
  'Blink': 'Blinken',
  'Colour': 'Farbe',
  'The LED on the board and the one in the Display card. It flashes with every MIDI message while it breathes or blinks. Dark colours make it dimmer. The one in the Display card has its own brightness and off: click it.':
    'Die LED auf dem Board und die in der Display-Karte. Solange sie atmet oder blinkt, blitzt sie bei jeder MIDI-Nachricht. Dunkle Farben machen sie schwächer. Helligkeit und Aus hat die in der Display-Karte für sich: einfach anklicken.',
  'Back to idle after': 'Zurück in Ruhe nach',
  'Seconds after the last MIDI message until the LED breathes or blinks again.':
    'Sekunden nach der letzten MIDI-Nachricht, bis die LED wieder atmet oder blinkt.',
  'Brightness': 'Helligkeit',
  'Battery': 'Batterie',
  'The board keeps the FB-01\'s memory (its setups, voices and settings) like the original\'s battery: it stores it when you switch to another persona, and 10 seconds after SysEx went to the FB-01 once no MIDI comes. The next start begins with it. Not while the PC takes the board\'s USB audio: the flash write would interrupt it (Windows then crackles until playback restarts). Then use \u201cStore now\u201d once the music has stopped.':
    'Das Board behält den Speicher des FB-01 (seine Setups, Voices und Einstellungen) wie die Batterie des Originals: Es speichert ihn, wenn du auf eine andere Persona wechselst, und 10 Sekunden nachdem SysEx an den FB-01 ging, sobald kein MIDI mehr kommt. Der nächste Start beginnt damit. Nicht, solange der PC das USB-Audio des Boards abnimmt: Das Schreiben in den Flash würde es unterbrechen (Windows knarzt danach, bis die Wiedergabe neu startet). Dann „Jetzt speichern“ benutzen, wenn die Musik steht.',
  'A memory is stored.': 'Ein Speicherstand ist gesichert.',
  'Nothing stored: it starts as with a dead battery.': 'Nichts gesichert: Er startet wie mit leerer Batterie.',
  'Store now': 'Jetzt speichern',
  'Remove battery': 'Batterie entfernen',
  'Forget the FB-01\'s stored memory? Its next start is as after a dead battery.': 'Den gesicherten Speicher des FB-01 vergessen? Der nächste Start ist dann wie mit leerer Batterie.',
  'The FB-01 does not run.': 'Der FB-01 läuft gerade nicht.',
  'That failed.': 'Das hat nicht geklappt.',
  'Stored.': 'Gespeichert.',
  'Removed.': 'Entfernt.',
  'Blinking, it shows the instrument set it plays: once for SB16, twice for DMXOPL, three to six times for own sets 1 to 4.':
    'Beim Blinken zeigt sie das Instrumentenset: einmal für SB16, zweimal für DMXOPL, drei- bis sechsmal für eigene Sets 1 bis 4.',
  'The frequency response of the original\'s DAC and analog output. Presence lift: +4 to +5 dB around 12 kHz, then a steep roll-off. Clearly audible. Analog output and USB audio alike.':
    'Der Frequenzgang von DAC und analogem Ausgang des Originals. Präsenzanhebung: +4 bis +5 dB um 12 kHz, darüber steiler Abfall. Deutlich hörbar. Analoger Ausgang und USB-Audio gleichermaßen.',
  'The frequency response of the original\'s DAC and analog output. Gentle droop: −1 dB at 8 kHz, −2 dB at 12 kHz. Subtle. Analog output and USB audio alike.':
    'Der Frequenzgang von DAC und analogem Ausgang des Originals. Sanfter Höhenabfall: −1 dB bei 8 kHz, −2 dB bei 12 kHz. Dezent. Analoger Ausgang und USB-Audio gleichermaßen.',
  'Firmware': 'Firmware',
  'Currently installed firmware:': 'Installierte Firmware:',
  'reading…': 'wird gelesen …',
  'Firmware check:': 'Firmware-Prüfung:',
  'Board revision:': 'Board-Revision:',
  'Load firmware (.uf2)': 'Firmware laden (.uf2)',
  'ROMs': 'ROMs',
  'Supply dumps from your own units. Each file is checked against the reference SHA-1 before anything is written.':
    'Dumps aus den eigenen Geräten bereitstellen. Jede Datei wird mit der Referenz-SHA-1 verglichen, bevor etwas geschrieben wird.',
  'Upload from zip…': 'Aus Zip hochladen …',
  'Pick a zip of ROM dumps: every file inside whose SHA-1 matches a ROM above is uploaded, whatever it is called; the rest is ignored.':
    'Eine Zip-Datei mit ROM-Dumps auswählen: Jede enthaltene Datei, deren SHA-1 zu einem ROM oben passt, wird hochgeladen, egal wie sie heißt; der Rest wird ignoriert.',
  'Erase all ROMs…': 'Alle ROMs löschen …',
  'Wipes every uploaded ROM from the board. Firmware and settings are kept.':
    'Löscht alle hochgeladenen ROMs vom Board. Firmware und Einstellungen bleiben erhalten.',
  'OPL3 instrument sets': 'OPL3-Instrumenten-Sets',
  'Four places for sets of your own, beside the two built-in ones. Load a <code>.op2</code> file, or the WAD of your Doom, Heretic, Hexen or Strife: the set is taken out of it here in the browser. Firmware updates keep them, the full recovery image erases them.':
    'Vier Plätze für eigene Sets, zusätzlich zu den zwei eingebauten. Lade eine <code>.op2</code>-Datei oder die WAD deines Doom, Heretic, Hexen oder Strife: Das Set wird hier im Browser herausgeholt. Firmware-Updates lassen sie stehen, das vollständige Recovery-Image löscht sie.',
  'Own set {n}': 'Eigenes Set {n}',
  'Own set {n} (empty)': 'Eigenes Set {n} (leer)',
  'Own set {n} (damaged)': 'Eigenes Set {n} (beschädigt)',
  'Own set 1': 'Eigenes Set 1',
  'Own set 2': 'Eigenes Set 2',
  'Own set 3': 'Eigenes Set 3',
  'Own set 4': 'Eigenes Set 4',
  'The installed firmware does not know own sets yet: update it to play them.':
    'Die installierte Firmware kennt noch keine eigenen Sets: Aktualisiere sie, um sie zu spielen.',
  'Load…': 'Laden …',
  'Load': 'Laden',
  'Remove': 'Entfernen',
  'Removed.': 'Entfernt.',
  'Remove this set?': 'Dieses Set entfernen?',
  '<p><b>{name}</b> is erased from the board.</p>': '<p><b>{name}</b> wird vom Board gelöscht.</p>',
  '<p>A read or write operation is in progress. Wait for it to finish and try again.</p>':
    '<p>Das Board liest oder schreibt gerade. Warte, bis es fertig ist, und versuche es noch einmal.</p>',
  '{name} is on the board. Pick it in MIDI mode, with the OPL3 running.':
    '{name} ist auf dem Board. Wähle es im MIDI-Modus aus, während der OPL3 läuft.',
  '{name} is on the board, but the installed firmware does not know own sets yet: update it to play them.':
    '{name} ist auf dem Board, aber die installierte Firmware kennt noch keine eigenen Sets: Aktualisiere sie, um es zu spielen.',
  'Writing the set failed: {e}': 'Das Set konnte nicht geschrieben werden: {e}',
  'No instrument set found': 'Kein Instrumenten-Set gefunden',
  '<p><b>{file}</b> holds no OPL instrument set in the DMX format. It takes a <code>.op2</code> file, or the WAD of Doom, Heretic, Hexen or Strife (a WAD only if it has a GENMIDI entry). Nothing was written.</p>':
    '<p><b>{file}</b> enthält kein OPL-Instrumenten-Set im DMX-Format. Passend sind eine <code>.op2</code>-Datei oder die WAD von Doom, Heretic, Hexen oder Strife (eine WAD nur, wenn sie einen GENMIDI-Eintrag hat). Es wurde nichts geschrieben.</p>',
  'Load instrument set': 'Instrumenten-Set laden',
  'Name': 'Name',
  '175 instruments from {file}, for own set {n}.': '175 Instrumente aus {file}, für eigenes Set {n}.',
  '<p>It replaces <b>{old}</b>.</p>': '<p>Es ersetzt <b>{old}</b>.</p>',
  'Settings': 'Einstellungen',
  'Which USB interfaces the board presents, and how the output sounds. Changes take effect on the next boot.':
    'Welche USB-Schnittstellen das Board anbietet und wie der Ausgang klingt. Änderungen gelten ab dem nächsten Start.',
  'USB Audio Capture Interface': 'USB-Audio-Aufnahmeschnittstelle',
  '(bit-exact stream for capturing and debugging)': '(bitgenauer Datenstrom für Aufnahme und Fehlersuche)',
  'USB Audio Interface': 'USB-Audio-Schnittstelle',
  '(48 kHz resampled audio for listening on a computer)':
    '(auf 48 kHz umgerechneter Ton zum Anhören am Computer)',
  'Save settings': 'Einstellungen speichern',
  'Releases': 'Releases',
  'Firmware releases live on the <a href="https://github.com/eivindbohler/rollin-llama/releases">GitHub releases page</a>. Download a <code>.uf2</code> there, then flash it above.':
    'Firmware-Releases liegen auf der <a href="https://github.com/eivindbohler/rollin-llama/releases">Releases-Seite bei GitHub</a>. Dort eine <code>.uf2</code> herunterladen und oben flashen.',
  'File not accepted': 'Datei nicht akzeptiert',
  'Cancel': 'Abbrechen',
  'Firmware & ROM flasher': 'Flasher für Firmware und ROMs',
  'Dark mode': 'Dunkler Modus',
  'Light mode': 'Heller Modus',
  'Requesting MIDI access — if nothing happens, look for a permission icon at the right end of the address bar.':
    'MIDI-Zugriff wird angefragt – falls nichts passiert, rechts in der Adressleiste nach einem Berechtigungssymbol schauen.',
  'Board busy': 'Board beschäftigt',
  '<p>A read or write operation is in progress — wait for it to finish before leaving BOOTSEL mode.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann den BOOTSEL-Modus verlassen.</p>',
  'No "{name}" MIDI device found. If the board is already in BOOTSEL mode, just press Connect.':
    'Kein MIDI-Gerät „{name}“ gefunden. Falls das Board schon im BOOTSEL-Modus ist, einfach auf „Mit dem Board verbinden“ drücken.',
  'BOOTSEL request sent — the board is re-enumerating. Press Connect and pick "RP2 Boot" in the browser popup.':
    'BOOTSEL-Anforderung gesendet – das Board meldet sich neu am USB an. Auf „Mit dem Board verbinden“ drücken und im Browser-Fenster „RP2 Boot“ auswählen.',
  'MIDI access failed: {e}': 'MIDI-Zugriff fehlgeschlagen: {e}',
  'Connecting over PICOBOOT…': 'Verbindung über PICOBOOT wird aufgebaut …',
  'Connected (BOOTSEL / PICOBOOT).': 'Verbunden (BOOTSEL / PICOBOOT).',
  'Put board in MIDI mode': 'Board in den MIDI-Modus versetzen',
  'Connected, but the board’s flash did not answer as expected — what this page reads from it may be wrong. Unplug the board, put it back in BOOTSEL mode and connect again.':
    'Verbunden, aber der Flash des Boards hat nicht wie erwartet geantwortet – was diese Seite daraus liest, kann falsch sein. Board abziehen, wieder in den BOOTSEL-Modus versetzen und neu verbinden.',
  'The board answered, but this computer would not hand over the PICOBOOT interface — see the driver note.':
    'Das Board hat geantwortet, aber dieser Computer gibt die PICOBOOT-Schnittstelle nicht frei – siehe Treiberhinweis.',
  'Windows needs a driver for this board': 'Windows braucht einen Treiber für dieses Board',
  'Connect failed: {e}': 'Verbindung fehlgeschlagen: {e}',
  '<p>The board is in BOOTSEL mode and answering, but Windows will not let the browser use its <b>PICOBOOT</b> interface. Windows attaches no driver to that interface by itself. This is a one-time setup, per computer.</p><p><b>The quick route:</b> install <a href="https://zadig.akeo.ie/">Zadig</a>, run it as administrator, tick <i>Options &rarr; List All Devices</i>, choose <b>RP2 Boot (Interface 1)</b> in the dropdown — interface 1, not 0, which is the drive — then pick <b>WinUSB</b> and install.</p><p><b>If Zadig fails</b> — it ships no ARM64 driver package, so it cannot install on ARM versions of Windows — use Device Manager instead: right-click <b>RP2 Boot</b>, <i>Update driver &rarr; Browse &rarr; Let me pick</i>, choose <i>Universal Serial Bus devices</i>, then <b>WinUsb Device</b>. That attaches the driver but not the device interface GUID an application needs, so also run these two lines in an <b>administrator</b> PowerShell:</p>{shell}<p>Then replug the board in BOOTSEL mode, close every Chrome window, and connect again. Flashing firmware by dragging a <code>.uf2</code> onto the RPI-RP2 drive needs none of this — only ROM uploads and settings go through PICOBOOT.</p>':
    '<p>Das Board ist im BOOTSEL-Modus und antwortet, aber Windows lässt den Browser nicht an die <b>PICOBOOT</b>-Schnittstelle. Windows weist dieser Schnittstelle von sich aus keinen Treiber zu. Das muss pro Computer nur einmal eingerichtet werden.</p><p><b>Der schnelle Weg:</b> <a href="https://zadig.akeo.ie/">Zadig</a> laden, als Administrator starten, <i>Options &rarr; List All Devices</i> anhaken, in der Liste <b>RP2 Boot (Interface 1)</b> auswählen – Interface 1, nicht 0, das ist das Laufwerk –, dann <b>WinUSB</b> wählen und installieren.</p><p><b>Falls Zadig scheitert</b> – es bringt kein ARM64-Treiberpaket mit und kann daher auf ARM-Versionen von Windows nichts installieren –, geht es über den Geräte-Manager: Rechtsklick auf <b>RP2 Boot</b>, <i>Treiber aktualisieren &rarr; Auf meinem Computer nach Treibern suchen &rarr; Aus einer Liste auswählen</i>, dort <i>USB-Geräte (Universal Serial Bus devices)</i> und dann <b>WinUSB-Gerät (WinUsb Device)</b> wählen. Das weist den Treiber zu, aber nicht die Geräteschnittstellen-GUID, die eine Anwendung braucht; deshalb zusätzlich diese zwei Zeilen in einer PowerShell als <b>Administrator</b> ausführen:</p>{shell}<p>Danach das Board im BOOTSEL-Modus neu anstecken, alle Chrome-Fenster schließen und erneut verbinden. Wer Firmware flasht, indem er eine <code>.uf2</code> auf das Laufwerk RPI-RP2 zieht, braucht nichts davon – nur ROM-Uploads und Einstellungen laufen über PICOBOOT.</p>',
  'Board rebooted into normal (MIDI) mode.': 'Board im normalen Modus (MIDI) neu gestartet.',
  'Board disconnected — plug it back in and start over.':
    'Board getrennt – wieder anstecken und von vorn beginnen.',
  'A board in BOOTSEL mode is already authorized — press Connect.':
    'Ein Board im BOOTSEL-Modus ist bereits freigegeben – auf „Mit dem Board verbinden“ drücken.',
  'unknown': 'unbekannt',
  'unknown (flash id {id})': 'unbekannt (Flash-ID {id})',
  'not determined: {e}': 'nicht ermittelt: {e}',
  'none (blank or pre-release image)': 'keine (leer oder Vorabversion)',
  'read failed: {e}': 'Lesen fehlgeschlagen: {e}',
  'checking…': 'wird geprüft …',
  'verified ({n} bytes, CRC-32 {crc})': 'in Ordnung ({n} Bytes, CRC-32 {crc})',
  'CORRUPT — reflash the firmware (expected {want}, computed {got})':
    'BESCHÄDIGT – Firmware neu flashen (erwartet {want}, berechnet {got})',
  'not available (this firmware predates the self-check)':
    'nicht verfügbar (diese Firmware hat noch keinen Selbsttest)',
  'Stored volume: {v} — set it live from the Volume card once the board is back in MIDI mode; saving here keeps it.':
    'Gespeicherte Lautstärke: {v} – sofort ändern lässt sie sich unter „Lautstärke“, sobald das Board wieder im MIDI-Modus ist; beim Speichern hier bleibt sie erhalten.',
  '<p>A read or write operation is in progress — wait for it to finish before saving settings.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann die Einstellungen speichern.</p>',
  'Saved — takes effect when the board leaves BOOTSEL mode.':
    'Gespeichert – gilt, sobald das Board den BOOTSEL-Modus verlässt.',
  'Save failed: {e}': 'Speichern fehlgeschlagen: {e}',
  'BB_BTS (Beep mode)': 'BB_BTS (Beep-Modus)',
  'Starting {name}…': '{name} startet …',
  '{name} is running.': '{name} läuft.',
  '{name} did not start. Its ROMs may be missing. Check them in BOOTSEL mode, or pick another persona.':
    '{name} ist nicht gestartet. Möglicherweise fehlen die ROMs. Im BOOTSEL-Modus nachsehen oder eine andere Persona wählen.',
  '{name} did not start. Its sound engine may be missing from the installed firmware: update it, or pick another persona.':
    '{name} ist nicht gestartet. Möglicherweise fehlt die Klangerzeugung in der installierten Firmware: Firmware aktualisieren oder eine andere Persona wählen.',
  'The board cannot start a persona. Put it in BOOTSEL mode and check the firmware.':
    'Das Board kann keine Persona starten. In den BOOTSEL-Modus versetzen und die Firmware prüfen.',
  'No "{name}" MIDI device found. The board must be plugged in and in normal (MIDI) mode, not BOOTSEL.':
    'Kein MIDI-Gerät „{name}“ gefunden. Das Board muss angesteckt und im normalen Modus (MIDI) sein, nicht im BOOTSEL-Modus.',
  'No "{name}" MIDI device found. The board must be in normal (MIDI) mode.':
    'Kein MIDI-Gerät „{name}“ gefunden. Das Board muss im normalen Modus (MIDI) sein.',
  'Save (unsaved changes)': 'Speichern (nicht gespeichert)',
  'Original': 'Original',
  'Default': 'Standard',
  'Default ({v})': 'Standard ({v})',
  'Back to the original value, {v}, live': 'Sofort zurück zum Originalwert {v}',
  '{name}: applies the next time it starts (power-up, or switched to from another persona).':
    '{name}: gilt ab dem nächsten Start (beim Einschalten oder beim Wechsel von einer anderen Persona).',
  '{name}: every parameter original. Save keeps it.':
    '{name}: alle Parameter wieder original. „Speichern“ macht das dauerhaft.',
  'Exported the values the board holds now (including unsaved changes).':
    'Die aktuellen Werte des Boards wurden exportiert (einschließlich ungespeicherter Änderungen).',
  'Exported the values the board holds now.': 'Die aktuellen Werte des Boards wurden exportiert.',
  'Export failed: {e}': 'Export fehlgeschlagen: {e}',
  'Imported {n} values from {file}. Press Save to keep them on the board.':
    '{n} Werte aus {file} importiert. Mit „Speichern“ bleiben sie auf dem Board erhalten.',
  'Import failed: {e}': 'Import fehlgeschlagen: {e}',
  'Which synths should take the values from <b>{file}</b>?': 'Welche Synths sollen die Werte aus <b>{file}</b> übernehmen?',
  '1 value': '1 Wert',
  '{n} values': '{n} Werte',
  'The others keep what the board holds now.': 'Die anderen behalten, was das Board gerade hat.',
  'Import': 'Importieren',
  'Import cancelled: nothing changed.': 'Import abgebrochen: nichts geändert.',
  'Saved on the board.': 'Auf dem Board gespeichert.',
  '0 · mute': '0 · stumm',
  '{v} (not read)': '{v} (nicht gelesen)',
  'Reading the current level…': 'Aktueller Pegel wird gelesen …',
  'No answer from the board — its firmware may predate the volume control.':
    'Keine Antwort vom Board – seine Firmware kennt die Lautstärkeregelung möglicherweise noch nicht.',
  'No answer from the board. Check that it is plugged in and in normal (MIDI) mode.':
    'Keine Antwort vom Board. Ist es angesteckt und im normalen Modus (MIDI)?',
  'Volume {v} sent — the board stores it after a few idle seconds.':
    'Lautstärke {v} gesendet – das Board speichert sie nach ein paar Sekunden Ruhe.',
  '<p>A read or write operation is in progress — wait for it to finish before flashing firmware.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann die Firmware flashen.</p>',
  'This file cannot be flashed': 'Diese Datei kann nicht geflasht werden',
  '<p><b>{file}</b> writes outside the part of the flash a firmware file can reach. Nothing was written. Use a release file.</p>':
    '<p><b>{file}</b> schreibt außerhalb des Flash-Bereichs, den eine Firmware-Datei erreichen kann. Es wurde nichts geschrieben. Bitte eine Release-Datei verwenden.</p>',
  'Refused — the file writes outside the firmware area.':
    'Abgelehnt – die Datei schreibt außerhalb des Firmware-Bereichs.',
  'This file is damaged': 'Diese Datei ist beschädigt',
  '<p>The firmware inside <b>{file}</b> fails its integrity check (expected CRC-32 {want}, computed {got}).</p><p>Nothing was written. Download the release file again.</p>':
    '<p>Die Firmware in <b>{file}</b> besteht die Integritätsprüfung nicht (erwartet CRC-32 {want}, berechnet {got}).</p><p>Es wurde nichts geschrieben. Bitte die Release-Datei noch einmal herunterladen.</p>',
  'Refused — the file is damaged.': 'Abgelehnt – die Datei ist beschädigt.',
  'This image does not fit this board': 'Dieses Image passt nicht zu diesem Board',
  '<p><b>{file}</b> needs board revision {need} or newer. This board is revision {rev} ({desc}).</p><p>Nothing was written. Use a release made for your board revision.</p>':
    '<p><b>{file}</b> braucht Board-Revision {need} oder neuer. Dieses Board hat Revision {rev} ({desc}).</p><p>Es wurde nichts geschrieben. Bitte ein Release für die eigene Board-Revision verwenden.</p>',
  'Refused — image needs a newer board revision.':
    'Abgelehnt – das Image braucht eine neuere Board-Revision.',
  'Installed now': 'Derzeit installiert',
  'In this file': 'In dieser Datei',
  'no version block': 'keine Versionsangabe',
  'File check': 'Dateiprüfung',
  'firmware verified (CRC-32 {crc})': 'Firmware in Ordnung (CRC-32 {crc})',
  'Needs board': 'Benötigtes Board',
  ' — this board: {rev}': ' – dieses Board: {rev}',
  'This is the full recovery image': 'Das ist das vollständige Recovery-Image',
  '<p><b>{file}</b> rewrites the whole flash, not just the firmware.</p>':
    '<p><b>{file}</b> überschreibt den gesamten Flash, nicht nur die Firmware.</p>',
  '<p><b>Every ROM you have uploaded will be erased</b> and has to be uploaded again afterwards.</p>':
    '<p><b>Alle hochgeladenen ROMs werden gelöscht</b> und müssen danach neu hochgeladen werden.</p>',
  '<p>Settings — USB interfaces, volume, the remembered mode — go back to their defaults.</p>':
    '<p>Die Einstellungen – USB-Schnittstellen, Lautstärke, der gemerkte Modus – werden auf ihre Standardwerte zurückgesetzt.</p>',
  '<p>The normal update file (without <code>-full</code>) keeps ROMs and settings. Only use this one for a card in an unknown state.</p>':
    '<p>Die normale Update-Datei (ohne <code>-full</code>) lässt ROMs und Einstellungen unangetastet. Diese hier nur für ein Board in unklarem Zustand verwenden.</p>',
  'Flash the full image': 'Vollständiges Image flashen',
  'Flash this firmware?': 'Diese Firmware flashen?',
  '<p><b>{file}</b> updates the firmware and the sound engines. Your uploaded ROMs and your settings are kept.</p>':
    '<p><b>{file}</b> aktualisiert die Firmware und die Klangerzeuger. Hochgeladene ROMs und Einstellungen bleiben erhalten.</p>',
  '<p>The board reboots when the flash has been verified.</p>':
    '<p>Das Board startet neu, sobald der Flash geprüft ist.</p>',
  'Flash': 'Flashen',
  'Cancelled — nothing was written.': 'Abgebrochen – es wurde nichts geschrieben.',
  '{file}: {n} region(s), {bytes} flash bytes': '{file}: {n} Bereich(e), {bytes} Bytes im Flash',
  '{what}… {p}%': '{what} … {p} %',
  'Flashed and verified — rebooting the board.': 'Geflasht und geprüft – das Board startet neu.',
  'Flash failed: {e}': 'Flashen fehlgeschlagen: {e}',
  'Deployed from commit {sha}': 'Veröffentlicht aus Commit {sha}',
  'Flasher build': 'Flasher-Build',
  'could not read the board’s ROM layout: {e}':
    'Das ROM-Layout des Boards konnte nicht gelesen werden: {e}',
  'Verifying ROMs… {p}%': 'ROMs werden geprüft … {p} %',
  'Verification aborted: {e}': 'Prüfung abgebrochen: {e}',
  'not supported by the installed firmware': 'von der installierten Firmware nicht unterstützt',
  'ROMs missing — upload below': 'ROMs fehlen – unten hochladen',
  'verifying…': 'wird geprüft …',
  'verifying… {p}%': 'wird geprüft … {p} %',
  'First half in place (shared with the MT-32 PCM ROM). Upload this ROM for the rest.':
    'Erste Hälfte vorhanden (gemeinsam mit dem PCM ROM des MT-32). Für den Rest dieses ROM hochladen.',
  '{n}/{all} verified': '{n}/{all} in Ordnung',
  'Nothing was erased': 'Es wurde nichts gelöscht',
  '<p>The ROM areas on this board could not be told apart from the rest: {e}.</p>':
    '<p>Die ROM-Bereiche auf diesem Board ließen sich nicht sicher vom Rest unterscheiden: {e}.</p>',
  'Erase all ROMs?': 'Alle ROMs löschen?',
  '<p>This erases <b>every ROM uploaded to the board</b>{which}. No persona will start until its ROMs are uploaded again.</p><p>Firmware, the sound engines and your settings are kept.</p>':
    '<p>Das löscht <b>alle auf das Board hochgeladenen ROMs</b>{which}. Keine ROM-basierte Persona startet mehr, bis ihre ROMs wieder hochgeladen sind.</p><p>Firmware, Klangerzeuger und Einstellungen bleiben erhalten.</p>',
  'Erase all ROMs': 'Alle ROMs löschen',
  'Cancelled — nothing was erased.': 'Abgebrochen – es wurde nichts gelöscht.',
  'erasing…': 'wird gelöscht …',
  'Erasing ROMs… {p}%': 'ROMs werden gelöscht … {p} %',
  'All ROMs erased.': 'Alle ROMs gelöscht.',
  'Erase failed: {e} — the ROM area may be partly erased; upload the ROMs again.':
    'Löschen fehlgeschlagen: {e} – der ROM-Bereich ist möglicherweise teilweise gelöscht; die ROMs neu hochladen.',
  '<p>A read or write operation is in progress — wait for it to finish before uploading ROMs.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann ROMs hochladen.</p>',
  'Not connected': 'Nicht verbunden',
  '<p>The board is not connected (or has no firmware yet — flash firmware first). Nothing was written.</p>':
    '<p>Das Board ist nicht verbunden (oder hat noch keine Firmware – dann zuerst die Firmware flashen). Es wurde nichts geschrieben.</p>',
  'Reading {file}…': '{file} wird gelesen …',
  'Reading {file}… {n} candidate file(s) hashed': '{file} wird gelesen … {n} passende Datei(en) geprüft',
  'Could not read the zip': 'Die Zip-Datei konnte nicht gelesen werden',
  'upload {roms}': 'wird hochgeladen: {roms}',
  'nothing to upload': 'nichts hochzuladen',
  ' · already on the board: {roms}': ' · schon auf dem Board: {roms}',
  ' · added earlier: {roms}': ' · bereits hinzugefügt: {roms}',
  ' · not in the zip: {roms}': ' · nicht in der Zip-Datei: {roms}',
  ' — the MU2000 ROMs are written together, once all six are here':
    ' – die MU2000-ROMs werden gemeinsam geschrieben, sobald alle sechs da sind',
  'Skipped: {files}': 'Übersprungen: {files}',
  'Nothing to upload': 'Nichts hochzuladen',
  'No ROMs found in the zip': 'Keine ROMs in der Zip-Datei gefunden',
  '<b>{file}</b>: {n} of {all} reference ROMs matched, all of them already on the board.':
    '<b>{file}</b>: {n} von {all} Referenz-ROMs gefunden, alle schon auf dem Board.',
  '<b>{file}</b>: {n} of {all} reference ROMs matched — no file inside has a matching SHA-1.':
    '<b>{file}</b>: {n} von {all} Referenz-ROMs gefunden – keine Datei darin hat eine passende SHA-1.',
  'Upload {n} ROMs from the zip?': '{n} ROMs aus der Zip-Datei hochladen?',
  'Upload 1 ROM from the zip?': '1 ROM aus der Zip-Datei hochladen?',
  '<p><b>{file}</b> holds {n} of the {all} reference ROMs (matched by SHA-1, file names do not matter).</p>':
    '<p><b>{file}</b> enthält {n} der {all} Referenz-ROMs (Vergleich per SHA-1, die Dateinamen spielen keine Rolle).</p>',
  'Upload {n} ROMs': '{n} ROMs hochladen',
  'Upload 1 ROM': '1 ROM hochladen',
  'Uploading {i}/{n}: {rom}…': 'Hochladen {i}/{n}: {rom} …',
  'Writing the MU2000 ROMs…': 'MU2000-ROMs werden geschrieben …',
  ' from {file}': ' aus {file}',
  '{n} MU2000 ROMs{from} kept in this browser tab — still needed: {roms}.':
    '{n} MU2000-ROMs{from} in diesem Browser-Tab gemerkt – es fehlen noch: {roms}.',
  '{n} MU2000 ROM{from} kept in this browser tab — still needed: {roms}.':
    '{n} MU2000-ROM{from} in diesem Browser-Tab gemerkt – es fehlen noch: {roms}.',
  '{n}/{all} ROMs uploaded from {file}; failed: {roms}.':
    '{n}/{all} ROMs aus {file} hochgeladen; fehlgeschlagen: {roms}.',
  '1 ROM uploaded from {file}.': '1 ROM aus {file} hochgeladen.',
  '{n} ROMs uploaded from {file}.': '{n} ROMs aus {file} hochgeladen.',
  "<p><b>{file}</b> is not the supported {rom} dump for {persona}. The board's boot-time integrity check is keyed to the reference dump, so a different one would fail to boot. Nothing was written.</p>":
    '<p><b>{file}</b> ist nicht der unterstützte Dump „{rom}“ für {persona}. Die Integritätsprüfung beim Start des Boards ist auf den Referenz-Dump ausgelegt, mit einem anderen würde die Persona nicht starten. Es wurde nichts geschrieben.</p>',
  'expected: {n} bytes, SHA-1 {sha}': 'erwartet: {n} Bytes, SHA-1 {sha}',
  'got: &nbsp;&nbsp;&nbsp;&nbsp; {n} bytes, SHA-1 {sha}': 'erhalten: &nbsp;{n} Bytes, SHA-1 {sha}',
  '<p>A read or write operation is in progress — wait for it to finish before uploading a ROM.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann ein ROM hochladen.</p>',
  'erasing… {p}%': 'wird gelöscht … {p} %',
  'writing… {p}%': 'wird geschrieben … {p} %',
  'Verification failed': 'Prüfung fehlgeschlagen',
  '<p>The ROM was written, but reading it back did not reproduce the file. Try the upload again.</p>':
    '<p>Das ROM wurde geschrieben, aber beim Zurücklesen kam nicht die Datei heraus. Bitte noch einmal hochladen.</p>',
  'Upload failed': 'Hochladen fehlgeschlagen',
  '<p>The ROM’s flash area may be partially written — upload it again before rebooting the board.</p>':
    '<p>Der Flash-Bereich dieses ROMs ist möglicherweise nur teilweise beschrieben – vor dem Neustart des Boards noch einmal hochladen.</p>',
  'Added — kept in this browser tab and written together with the others once all six MU2000 ROMs are here.':
    'Hinzugefügt – in diesem Browser-Tab gemerkt; wird mit den anderen geschrieben, sobald alle sechs MU2000-ROMs da sind.',
  'All six ROMs are here, kept in this browser tab. <button data-gs2k-write>Write to board</button>':
    'Alle sechs ROMs sind da, in diesem Browser-Tab gemerkt. <button data-gs2k-write>Auf das Board schreiben</button>',
  'The six MU2000 ROMs are combined on this page and written to the board together, once all six are here.':
    'Die sechs MU2000-ROMs werden auf dieser Seite kombiniert und gemeinsam auf das Board geschrieben, sobald alle sechs da sind.',
  '{n} of {all} ROMs added — still needed: {roms}. The ones added so far are kept in this browser tab; all six are written together.':
    '{n} von {all} ROMs hinzugefügt – es fehlen noch: {roms}. Die bisherigen sind in diesem Browser-Tab gemerkt; alle sechs werden gemeinsam geschrieben.',
  'incomplete — upload below': 'unvollständig – unten hochladen',
  'not verified — upload below': 'Prüfung nicht bestanden – unten hochladen',
  '<p>The board is not connected. Nothing was written.</p>':
    '<p>Das Board ist nicht verbunden. Es wurde nichts geschrieben.</p>',
  'GS2K not supported yet': 'GS2K wird noch nicht unterstützt',
  '<p>The firmware installed on this board has no GS2K persona. Flash a newer firmware release first, then upload the MU2000 ROMs. Nothing was written.</p>':
    '<p>Die auf diesem Board installierte Firmware hat keine GS2K-Persona. Zuerst ein neueres Firmware-Release flashen, dann die MU2000-ROMs hochladen. Es wurde nichts geschrieben.</p>',
  '<p>A read or write operation is in progress — wait for it to finish before writing the MU2000 ROMs.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann die MU2000-ROMs schreiben.</p>',
  'converting…': 'wird umgewandelt …',
  'checking… {p}%': 'wird geprüft … {p} %',
  'writing…': 'wird geschrieben …',
  'not verified — write again': 'Prüfung nicht bestanden – neu schreiben',
  '<p>The GS2K data was written, but reading it back did not match. Write it again with the Write to board button under GS2K.</p>':
    '<p>Die GS2K-Daten wurden geschrieben, stimmten beim Zurücklesen aber nicht überein. Bitte mit dem Knopf „Auf das Board schreiben“ unter GS2K noch einmal schreiben.</p>',
  '<p>The GS2K data on the board may be partly written — write it again before rebooting the board.</p>':
    '<p>Die GS2K-Daten auf dem Board sind möglicherweise nur teilweise geschrieben – vor dem Neustart des Boards noch einmal schreiben.</p>',
  'Size': 'Größe',
  'Reference SHA-1': 'Referenz-SHA-1',
  'Upload…': 'Laden …',
  'System': 'System',
  'Master tune': 'Grundstimmung',
  'Master volume': 'Gesamtlautstärke',
  'Reverb': 'Reverb',
  'Reverb mode': 'Reverb-Modus',
  'Reverb time': 'Reverb-Zeit',
  'Reverb level': 'Reverb-Pegel',
  'Transpose': 'Transponierung',
  'Master pan': 'Gesamtpanorama',
  'Reverb type': 'Reverb-Typ',
  'Character': 'Charakter',
  'Pre-LPF': 'Pre-LPF',
  'Level': 'Pegel',
  'Time': 'Zeit',
  'Delay feedback': 'Delay-Feedback',
  'Send, all parts': 'Send, alle Parts',
  'AWE32: {n} file(s) kept in this browser tab — still needed: {roms}.': 'AWE32: {n} Datei(en) in diesem Browser-Tab gemerkt – es fehlt noch: {roms}.',
  'Bank': 'Bank',
  'Which of the two banks of the Creative driver the AWE32 plays. Switching restarts the driver: the notes that sound stop.': 'Welche der beiden Bänke des Creative-Treibers der AWE32 spielt. Umschalten startet den Treiber neu: klingende Noten verstummen.',
  'Equalizer': 'Equalizer',
  'Bass': 'Bass',
  'Treble': 'Höhen',
  'AWE32': 'AWE32',
  'GS (SYNTHGS.SBK)': 'GS (SYNTHGS.SBK)',
  'GM (SYNTHGM.SBK)': 'GM (SYNTHGM.SBK)',
  'Chorus': 'Chorus',
  'Chorus type': 'Chorus-Typ',
  'Feedback': 'Feedback',
  'Delay': 'Delay',
  'Rate': 'Rate',
  'Depth': 'Tiefe',
  'Send to reverb': 'Send zum Reverb',
  'Start': 'Start',
  'Starts in': 'Startet im',
  'Starts with': 'Startet mit',
  'SB16 output filter': 'SB16-Ausgangsfilter',
  'Off': 'Aus',
  'On': 'An',
  'Room': 'Room',
  'Hall': 'Hall',
  'Plate': 'Plate',
  'Tap delay': 'Tap-Delay',
  'Room 1': 'Room 1',
  'Room 2': 'Room 2',
  'Room 3': 'Room 3',
  'Hall 1': 'Hall 1',
  'Hall 2': 'Hall 2',
  'MU50': 'MU50',
  'Stage 1': 'Stage 1',
  'Stage 2': 'Stage 2',
  'Celeste 1': 'Celeste 1',
  'Celeste 2': 'Celeste 2',
  'Celeste 3': 'Celeste 3',
  'Flanger 1': 'Flanger 1',
  'Flanger 2': 'Flanger 2',
  'Return': 'Return-Pegel',
  'dropped by the board: {n}': 'vom Board verworfen: {n}',
  'link errors: {e}': 'Übertragungsfehler: {e}',
  'Core: {r} frames/s · without sound: {g} frames (longest {x}) · MIDI bytes lost: {m} · program fetches: {f}/s':
    'Kern: {r} Frames/s · ohne Ton: {g} Frames (längstes {x}) · MIDI-Bytes verloren: {m} · Programm-Nachladen: {f}/s',
  'Mode': 'Modus',
  'XG': 'XG',
  'TG300B': 'TG300B',
  'C/M': 'C/M',
  'DOC': 'DOC',
  'PERFORM': 'PERFORM',
  'The MU50\'s sound module mode, set at the start and at once when you change it. XG and TG300B (its GS mode) by message, C/M (MT-32 sounds), DOC (Disk Orchestra) and PERFORM (performances) by its MODE and VALUE keys, which the board presses itself. The music can switch it again (GS Reset, XG System On; not out of C/M).':
    'Der Klangmodus des MU50, gesetzt beim Start und sofort beim Ändern. XG und TG300B (sein GS-Modus) per Nachricht, C/M (MT-32-Klänge), DOC (Disk Orchestra) und PERFORM (Performances) über seine Tasten MODE und VALUE, die das Board selbst drückt. Die Musik kann ihn wieder umschalten (GS Reset, XG System On; nicht aus C/M heraus).',
  'Panning delay': 'Panning-Delay',
  'Chorus 1': 'Chorus 1',
  'Chorus 2': 'Chorus 2',
  'Chorus 3': 'Chorus 3',
  'Chorus 4': 'Chorus 4',
  'Feedback chorus': 'Feedback-Chorus',
  'Flanger': 'Flanger',
  'Short delay': 'Short Delay',
  'Short delay (FB)': 'Short Delay (FB)',
  'BTS mode': 'BTS-Modus',
  'Beep mode': 'Beep-Modus',
  'Also the first half of the CM-32L PCM ROM — uploading either fills it.':
    'Auch die erste Hälfte des PCM ROM der CM-32L – einer der beiden Uploads genügt dafür.',
  'Its first half is the MT-32 PCM ROM, shared with the MT-32.':
    'Die erste Hälfte ist das PCM ROM des MT-32, beide nutzen sie gemeinsam.',
  'erasing': 'Löschen',
  'writing': 'Schreiben',
  'verifying': 'Prüfen',
  'done': 'Fertig',
  '128 Mbit flash, 64 Mbit SDRAM': '128 Mbit Flash, 64 Mbit SDRAM',
  '256 Mbit flash, 2 x 64 Mbit PSRAM': '256 Mbit Flash, 2 x 64 Mbit PSRAM',
  'centre': 'Mitte',
  // the AWE32's files, combined on the page as the MU2000's
  'Added — kept in this browser tab and written together with the others once all three AWE32 files are here.':
    'Hinzugefügt – in diesem Browser-Tab gemerkt; wird mit den anderen geschrieben, sobald alle drei AWE32-Dateien da sind.',
  'All three AWE32 files are here, kept in this browser tab. <button data-awe32-write>Write to board</button>':
    'Alle drei AWE32-Dateien sind da, in diesem Browser-Tab gemerkt. <button data-awe32-write>Auf das Board schreiben</button>',
  'The sound ROM and the two banks are converted on this page and written to the board together, once all three are here.':
    'Sound-ROM und die beiden Bänke werden auf dieser Seite umgewandelt und gemeinsam auf das Board geschrieben, sobald alle drei da sind.',
  '{n} of {all} AWE32 files added — still needed: {roms}. The ones added so far are kept in this browser tab; all three are written together.':
    '{n} von {all} AWE32-Dateien hinzugefügt – es fehlen noch: {roms}. Die bisherigen sind in diesem Browser-Tab gemerkt; alle drei werden gemeinsam geschrieben.',
  'Writing the AWE32 data…': 'AWE32-Daten werden geschrieben …',
  'AWE32 not supported yet': 'AWE32 wird noch nicht unterstützt',
  '<p>The firmware installed on this board has no AWE32 persona. Flash a newer firmware release first, then upload the AWE32 files. Nothing was written.</p>':
    '<p>Die auf diesem Board installierte Firmware hat keine AWE32-Persona. Zuerst ein neueres Firmware-Release flashen, dann die AWE32-Dateien hochladen. Es wurde nichts geschrieben.</p>',
  '<p>A read or write operation is in progress — wait for it to finish before writing the AWE32 data.</p>':
    '<p>Gerade läuft ein Lese- oder Schreibvorgang – bitte warten, bis er fertig ist, und erst dann die AWE32-Daten schreiben.</p>',
  '<p>The AWE32 data was written, but reading it back did not match. Write it again with the Write to board button under AWE32.</p>':
    '<p>Die AWE32-Daten wurden geschrieben, stimmten beim Zurücklesen aber nicht überein. Bitte mit dem Knopf „Auf das Board schreiben“ unter AWE32 noch einmal schreiben.</p>',
  '<p>The AWE32 data on the board may be partly written — write it again before rebooting the board.</p>':
    '<p>Die AWE32-Daten auf dem Board sind möglicherweise nur teilweise geschrieben – vor dem Neustart des Boards noch einmal schreiben.</p>',
};

// Error messages of app.js and the modules, {placeholders} where they vary.
export const DE_ERRORS = {
  'the set did not read back as written': 'das Set ließ sich nicht so zurücklesen, wie es geschrieben wurde',
  'no response from the permission prompt. Check the address-bar icon, or allow MIDI for this site under chrome://settings/content/midiDevices':
    'keine Antwort auf die Berechtigungsabfrage. Das Symbol in der Adressleiste prüfen oder MIDI für diese Seite unter chrome://settings/content/midiDevices erlauben',
  'verify failed': 'Prüfung fehlgeschlagen',
  'verify failed @{addr}': 'Prüfung fehlgeschlagen bei {addr}',
  'the board did not answer for every synth': 'das Board hat nicht für jeden Synth geantwortet',
  '{synth}: unknown parameter index {i}': '{synth}: unbekannter Parameter-Index {i}',
  '{what}: {v} is outside {range}': '{what}: {v} liegt außerhalb von {range}',
  'no synth rows found': 'keine Synth-Zeilen gefunden',
  'the installed firmware has no place for this ROM':
    'die installierte Firmware hat keinen Platz für dieses ROM',
  'The GS2K data converted from the MU2000 ROMs does not match what the firmware on this board expects. Update the firmware, then try again. Nothing was written.':
    'Die aus den MU2000-ROMs umgewandelten GS2K-Daten passen nicht zu dem, was die Firmware auf diesem Board erwartet. Firmware aktualisieren und noch einmal versuchen. Es wurde nichts geschrieben.',
  'a ROM area overlaps a sound engine on this board':
    'ein ROM-Bereich überschneidet sich mit einem Klangerzeuger',

  'the PICOBOOT interface could not be claimed': 'die PICOBOOT-Schnittstelle konnte nicht belegt werden',
  'PICOBOOT interface not found (is this an RP2 in BOOTSEL mode?)':
    'PICOBOOT-Schnittstelle nicht gefunden (ist das ein RP2 im BOOTSEL-Modus?)',
  '{what} timed out after {ms} ms': 'Zeitüberschreitung nach {ms} ms: {what}',
  '{what} timed out — board unplugged?': 'Zeitüberschreitung ({what}) – Board abgezogen?',
  'opening the board': 'Öffnen des Boards',
  'configuring the board': 'Konfigurieren des Boards',
  'claiming the interface': 'Belegen der Schnittstelle',
  'resetting the interface': 'Zurücksetzen der Schnittstelle',
  'command': 'Befehl',
  'read': 'Lesen',
  'write': 'Schreiben',
  'ack': 'Bestätigung',
  'cmd {id} rejected (ack {status})': 'Befehl {id} abgelehnt (Bestätigung: {status})',
  'cmd {id}: {status}': 'Befehl {id}: {status}',
  'read data phase: {status}': 'Datenphase beim Lesen: {status}',
  'write data phase: {status}': 'Datenphase beim Schreiben: {status}',
  'UF2 size is not a multiple of 512': 'die UF2-Größe ist kein Vielfaches von 512',
  'block {i}: bad magic': 'Block {i}: falsche Kennung',
  'block {i}: not an RP2040 UF2': 'Block {i}: keine UF2 für den RP2040',
  'block {i}: bad page': 'Block {i}: fehlerhafte Seite',

  'the board-revision stub did not report back':
    'der Stub für die Board-Revision hat sich nicht zurückgemeldet',
  'the hash stub did not report back': 'der Hash-Stub hat sich nicht zurückgemeldet',
  'the erase stub did not report back': 'der Lösch-Stub hat sich nicht zurückgemeldet',
  'the LED stub did not report back': 'der LED-Stub hat sich nicht zurückgemeldet',
  'the upper-flash stub did not report back':
    'der Stub für den oberen Flash-Bereich hat sich nicht zurückgemeldet',
  'upper flash: {what}': 'oberer Flash-Bereich: {what}',
  'misaligned erase': 'Löschbereich nicht ausgerichtet',
  'flash busy timeout': 'Flash bleibt beschäftigt (Zeitüberschreitung)',
  'extended address register stuck': 'erweitertes Adressregister hängt',

  'not a zip file (no end-of-central-directory record)':
    'keine Zip-Datei (Endeintrag des Verzeichnisses fehlt)',
  'zip64 archives are not supported': 'Zip64-Archive werden nicht unterstützt',
  'damaged zip: central directory entry {i}': 'beschädigte Zip-Datei: Verzeichniseintrag {i}',
  'damaged zip: local header of {name}': 'beschädigte Zip-Datei: lokaler Header von {name}',
  'unsupported compression method {m} in {name}': 'nicht unterstützte Komprimierungsmethode {m} in {name}',
  'compression method {m}': 'Komprimierungsmethode {m}',
  'encrypted': 'verschlüsselt',
  'The AWE32 data converted from these files does not match what the firmware on this board expects. Update the firmware, then try again. Nothing was written.':
    'Die aus diesen Dateien umgewandelten AWE32-Daten passen nicht zu dem, was die Firmware auf diesem Board erwartet. Firmware aktualisieren und noch einmal versuchen. Es wurde nichts geschrieben.',
};

let LANG = document.documentElement.lang === 'de' ? 'de' : 'en';

// A text rendered when it is used as a string, in the language of that moment.
export const lazy = f => ({ toString: f });

const fill = (s, vars) => vars ? s.replace(/\{(\w+)\}/g, (m, n) => n in vars ? String(vars[n]) : m) : s;
const german = key => Object.hasOwn(DE, key) ? DE[key] : key;
export const tr = (key, vars) => lazy(() => fill(LANG === 'de' ? german(String(key)) : String(key), vars));

// Numbers: thousands separators, and the decimal comma in a finished text.
export const num = n => lazy(() => n.toLocaleString(LANG === 'de' ? 'de-DE' : undefined));
export const dec = s => lazy(() => LANG === 'de' ? String(s).replace(/(\d)\.(?=\d)/g, '$1,') : String(s));

// Errors keep their English message (the console shows it); this translates
// it for the page. The browser's own messages pass through unchanged.
const ERROR_RULES = Object.entries(DE_ERRORS).map(([en, de]) => {
  const names = [];
  const re = en.split(/(\{\w+\})/).map(p => /^\{\w+\}$/.test(p)
    ? (names.push(p.slice(1, -1)), '(.*?)') : p.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('');
  return { re: new RegExp(`^${re}$`), names, de };
});
function germanError(msg) {
  for (const { re, names, de } of ERROR_RULES) {
    const m = re.exec(msg);
    if (m) return fill(de, Object.fromEntries(names.map((n, i) => [n, germanError(m[i + 1])])));
  }
  return msg;
}
export const errText = e => lazy(() => LANG === 'de' ? germanError(String(e.message)) : String(e.message));

// ---- texts on the page --------------------------------------------------------
const texts = new Map(), titles = new Map();     // element -> tr() text
const markup = new Map();                        // element -> its English HTML (data-i18n)

export function setText(el, msg) {
  markup.delete(el);
  if (typeof msg === 'object') texts.set(el, msg); else texts.delete(el);
  el.textContent = msg;
}
export function setTitle(el, msg) {
  if (typeof msg === 'object') titles.set(el, msg); else titles.delete(el);
  el.title = msg;
}
// What an element shows, for setText() to put back later.
export const textOf = el => texts.get(el) ?? el.textContent;

// Take over the data-i18n elements below `root`.
export function translate(root) {
  for (const el of root.querySelectorAll('[data-i18n]')) {
    markup.set(el, el.innerHTML.replace(/\s+/g, ' ').trim());
    if (LANG !== 'en') el.innerHTML = tr(markup.get(el));
  }
  for (const el of root.querySelectorAll('[data-i18n-title]')) setTitle(el, tr(el.title));
}

const listeners = [];
export const onLanguage = f => listeners.push(f);

export function setLanguage(lang) {
  LANG = lang;
  document.documentElement.lang = lang;
  for (const [el, en] of markup) el.innerHTML = tr(en);
  for (const [el, msg] of texts) el.textContent = msg;
  for (const [el, msg] of titles) el.title = msg;
  listeners.forEach(f => f());
  markSwitch();
}

const buttons = document.querySelectorAll('[data-set-lang]');
function markSwitch() {
  for (const b of buttons) {
    const on = b.dataset.setLang === LANG;
    b.classList.toggle('active', on);
    b.setAttribute('aria-pressed', on ? 'true' : 'false');
  }
}
for (const b of buttons) b.addEventListener('click', () => {
  try { localStorage.setItem('lang', b.dataset.setLang); } catch (e) { /* private mode */ }
  setLanguage(b.dataset.setLang);
});

translate(document);
markSwitch();
document.documentElement.classList.remove('i18n-wait');
