# Bedrohungsmodell

## Schützenswerte Werte

Sixora schützt OTP-Geheimnisse, private Schlüssel von Passkeys, Master- und
Wiederherstellungsschlüssel, Benutzer- und Tresorschlüssel, Sitzungen sowie
die Verfügbarkeit und Vollständigkeit verschlüsselter Tresordaten.

## Vertrauensgrenzen

- **Client:** Ent- und verschlüsselt Inhalte. Ein entsperrter, kompromittierter
  Client kann alle für dieses Konto sichtbaren Codes auslesen.
- **Betriebssystem:** Schlüsselbund, Biometrie, Zwischenablage, Kamera,
  Dateiauswahl und Autofill sind Teil der vertrauenswürdigen Plattform.
- **Server:** Darf neugierig oder fehlerhaft sein. Er soll keine Klartextdaten
  erhalten und verschlüsselte Einträge nicht unbemerkt vertauschen können.
  Er kann Verfügbarkeit verweigern, alte verschlüsselte Daten ausliefern und
  Metadaten beobachten.
- **Transport und Reverse-Proxy:** TLS schützt Daten und Sitzungstoken auf dem
  Weg. Ein falsch konfigurierter vertrauenswürdiger Proxy kann IP-basierte
  Grenzen umgehen oder falsche Adressen protokollieren.
- **Browser-Erweiterung:** Hat ein eigenes Schlüsselpaar in ihrem lokalen
  Browser-Speicher. Eine neue Erweiterung muss in der Desktop-App anhand eines
  übereinstimmenden Codes bestätigt werden; danach bekommt sie den
  Kontoschlüssel nur versiegelt für diesen öffentlichen Schlüssel. Sie darf die
  Zwischenablage lesen, um einen kopierten Code nach 30 Sekunden nur dann zu
  entfernen, wenn dort noch derselbe steht.
- **Websites bei eingeschalteten Passkeys:** Nicht vertrauenswürdig. Das
  Skript in der Seite hält keine Schlüssel. Die Herkunft einer Anfrage stammt
  vom Browser; eine Seite erreicht nur Passkeys ihrer eigenen Domain, deren
  übergeordneter Domains oder einer Website, die sie in ihrer
  `/.well-known/webauthn` ausdrücklich freigibt. Sie kann nicht erfahren, ob für
  andere Websites welche existieren. Am Vorschlag im Anmeldefeld kann sie
  erkennen, dass für sie selbst einer gespeichert ist. Jede Nutzung braucht eine
  Bestätigung in einem Fenster der Erweiterung, das die vom Browser genannte
  Adresse zeigt.
- **Aufrufer von Passkeys unter Android:** Nicht vertrauenswürdig. Jede App kann
  eine Website-Adresse behaupten. Sixora glaubt sie nur Browsern, deren Paketname
  und Release-Zertifikat auf der mitgelieferten Liste stehen. Andere Apps müssen
  von der Website per Digital Asset Links freigegeben sein. Jede Nutzung verlangt
  Biometrie oder das Master-Passwort.
- **Autofill unter Android:** Eine Website gilt nur, wenn ein Browser fragt,
  dessen Signaturzertifikat auf Googles Liste für Passkey-Anbieter steht.
  Eine App gilt nie allein wegen ihres Paketnamens als passend: Das erste
  Einsetzen eines Kontos in eine App verlangt eine Rückfrage, danach merkt
  sich das Gerät Konto und Paketnamen. Das Zertifikat der App kann Sixora
  ohne die Berechtigung, alle Apps zu sehen, nicht lesen. Eine App, die
  später unter demselben Namen mit anderer Signatur installiert wird, erbt
  diese Bestätigung deshalb.
- **AutoFill unter iOS:** Die AutoFill-Erweiterung erreicht den Tresor nicht.
  Solange Sixora in den iOS-Einstellungen als Anbieter eingeschaltet ist, legt
  die entsperrte App eine Kopie der Passkeys und zeitbasierten Konten in die
  App-Gruppe. Diese Kopie ist an einen Schlüssel im Secure Enclave
  verschlüsselt, den nur Face ID, Touch ID oder der Gerätecode freigibt und der
  das Gerät nicht verlassen kann. Ausgeschaltet oder abgemeldet, wird sie
  gelöscht. Jede Nutzung verlangt diese Bestätigung. Für die Vorschläge in der
  Leiste über der Tastatur kennt iOS Website und Benutzername jedes Passkeys
  im Klartext, nicht aber seine Schlüssel. In der Erweiterung angelegte
  Passkeys warten in einem eigenen Eingang, an einen Secure-Enclave-Schlüssel
  ohne Abfrage verschlüsselt, bis die App sie in den Tresor lädt.
- **Lokale Verbindung zur Desktop-App:** Die App lauscht auf 127.0.0.1; jedes
  Programm des Rechners, auch anderer Benutzerkonten, kann sie erreichen. Sie
  verrät dort weder Server noch Konto (nur ein Prüfwert wird verglichen),
  fragt nach einer abgelehnten Kopplung eine Minute lang nicht erneut und
  gibt den Kontoschlüssel nur an bestätigte Schlüssel heraus. Solange die App
  entsperrt ist, bekommt eine verbundene Erweiterung ihn ohne weitere
  Bestätigung. Ein Programm desselben Benutzers kann den Schlüssel einer
  Erweiterung aus dem Browser-Profil lesen, kommt damit bei entsperrter App
  an den Kontoschlüssel und fällt unter „kompromittiertes Gerät“. Passkeys
  verlangen trotzdem bei jeder Nutzung eine Bestätigung, soweit die Website
  sie nicht abwählt. Umgekehrt öffnet eine mit dem Master-Passwort entsperrte
  Erweiterung die gesperrte App: Sie schickt den Kontoschlüssel versiegelt an
  einen Schlüssel der App, den sie nur mit einem Nachweis annimmt, der den
  Kontoschlüssel voraussetzt. Ein Programm, das sich als App ausgibt, erhält
  ihn so nicht. Die App nimmt nur einen Schlüssel an, der das Konto öffnet.
  Wer den hat, kann den Tresor ohnehin lesen.
- **Sicherungen:** Enthalten verschlüsselte Codes und brauchen ein eigenes
  Passwort. Verlust des Sicherungspassworts oder Wiederherstellungsschlüssels
  ist nicht rückgängig zu machen.

## Schutzmaßnahmen

- Argon2id begrenzt Offline-Passwortversuche; Mindest- und Höchstwerte
  verhindern absichtlich schwache oder speichererschöpfende Parameter.
- HKDF trennt Anmeldung und Schlüsselverschlüsselung.
- XChaCha20-Poly1305 bindet Einträge über zusätzliche authentifizierte Daten
  an Tresor und Eintragskennung.
- X25519 versiegelt jeden Tresorschlüssel getrennt für seine Mitglieder.
- Der Server speichert Sitzungs- und Anmeldeschlüssel nur gehasht, begrenzt
  Anmeldeversuche und antwortet bei unbekannten Konten mit stabilen
  Scheinparametern.
- Schlüssel werden beim Sperren aus den verwalteten Puffern überschrieben.
- Papierkorb, Schlüsselrotation, atomare lokale Schreibvorgänge und geprüfte
  Datenbankkopien schützen vor Bedien- und Speicherfehlern.

## Nicht vollständig lösbare Risiken

- Ein zuvor berechtigtes Mitglied kann bereits gelesene OTP-Geheimnisse und
  Passkeys behalten. Nach einem Ausschluss müssen die betroffenen Dienste neue
  Geheimnisse ausstellen bzw. den Passkey widerrufen.
- Synchronisierte Passkeys haben keinen Signaturzähler. Eine Website kann eine
  Kopie des Schlüssels daran nicht erkennen.
- Ein kompromittiertes entsperrtes Gerät, manipuliertes Betriebssystem oder
  eine bösartige Bildschirm-/Eingabehilfe liegt außerhalb der kryptografischen
  Schutzgrenze.
- Der Server sieht die in `PRIVACY.md` aufgeführten Metadaten und kann den
  Dienst blockieren oder Daten löschen. Sicherungen schützen die
  Verfügbarkeit, nicht die Metadaten.
- Selbst gehostete TLS-, Proxy-, Firewall- und Sicherungskonfigurationen sind
  Teil der Verantwortung des Betreibers.
- Das Design und seine Implementierung wurden nicht unabhängig formal
  verifiziert. Tests und Codeprüfung ersetzen kein externes Kryptografieaudit.
