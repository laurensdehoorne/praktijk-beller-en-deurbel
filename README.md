# Praktijk Beller en Deurbel

Eén server en één Mac-app voor twee dingen:

- **Deurbel** — belt er iemand aan de praktijkdeur, dan verschijnt een popup
  met het live camerabeeld en een knop **"Open deur"**. Die neemt de oproep
  aan (de telefoons stoppen met rinkelen), opent de deur en hangt op.
- **Beller** — belt iemand naar de praktijk, dan toont de popup wie het is:
  de patiënt uit DentAdmin en de volgende afspraak.

Per Mac kies je wat hij toont: bv. de balie beide, een behandelkamer enkel de
deurbel.

| Onderdeel | Map | Wat het doet |
|-----------|-----|--------------|
| **Server** | [`server/`](server/) | Docker-container met twee SIP-toestellen op de 3CX (deurbel en beller), de DentAdmin-opzoeking en de API voor de Macs. |
| **Mac-app** | [`mac/`](mac/) | Menubalk-app in Swift. Toont de popups. |

Home Assistant is niet nodig: alles blijft werken als HA plat ligt.

```
 Deurbel (toestel 04) ──┐            ┌──► telefoons (rinkelen mee)
 Patiënt belt ──────────┴─► 3CX ─────┤
                                     └──► Server (Docker)
                                           ├─ toestel A (deurbel): "ring"
                                           ├─ toestel B (beller):  "phone_ring"
                                           │     └─ DentAdmin ──► "phone_caller"
                                           └─ WebSocket ──► Mac-apps (popups)
            Mac "Open deur" ──► POST /api/open ──► aannemen → relais → ophangen
```

---

## 1. Server (Docker)

### Vereisten

- Een Linux-machine met Docker (bv. een Proxmox-LXC of -VM) **in het
  praktijk-VLAN**: de server moet de 3CX, de deurbel (relais) en de SQL Server
  van DentAdmin kunnen bereiken. De container gebruikt het host-netwerk.
- **Twee toestellen op de 3CX** (toestelnummer, Authentication ID en
  -wachtwoord):
  - *deurbel*: in de belgroep die de deurbel-oproep krijgt;
  - *beller* (optioneel): in de belgroep van de gewone inkomende gesprekken.
    Dit toestel rinkelt mee maar **neemt nooit op**.
- Bij voorkeur registreren beide toestellen **via de 3CX-SBC** van de praktijk
  (`SIP_PROXY=sip:<sbc-ip>:5060;lr`), net als de telefoons.
- De **URL waarmee het deurrelais opengaat** — dezelfde als
  `rest_command.open_praktijkdeur` in Home Assistant.
- Optioneel een **enkel-lezen SQL-login** op DentAdmin (leest `vw_patient` en
  `vw_Agenda`, schrijft nooit). Voor de naam van het agendalabel heeft de login
  ook `SELECT` nodig op `VW_AgendaLabelColor` en `VW_AgendaLabelColorText`;
  zonder die rechten toont de popup enkel het gekleurde bolletje.

### Installeren

```bash
cd server
cp .env.example .env
```

Vul `.env` in (uitleg staat in het bestand). Maak een API-token met:

```bash
openssl rand -hex 24
```

Start de container:

```bash
docker compose up -d --build
```

De eerste build compileert PJSIP en duurt enkele minuten. Kant-en-klare images
bouwt GitHub Actions ([`server-image.yml`](.github/workflows/server-image.yml))
naar `ghcr.io/laurensdehoorne/praktijk-beller-en-deurbel-server`; zet dan in
`docker-compose.yml` de `image:`-regel aan in plaats van `build:`. Het
repository is privé, dus eerst `docker login ghcr.io` met een token met
`read:packages`.

### Controleren

```bash
curl http://<server>:8099/api/health
```

HTTP 200 zodra beide toestellen geregistreerd zijn; anders 503 met de status
per toestel. Logs:

```bash
docker compose logs -f
```

Test de popups op alle verbonden Macs zonder echt te bellen. De deurbel:

```bash
curl -X POST -H "Authorization: Bearer <API_TOKEN>" http://<server>:8099/api/test-ring
```

De beller, met een echte opzoeking in DentAdmin:

```bash
curl -X POST -H "Authorization: Bearer <API_TOKEN>" "http://<server>:8099/api/test-ring?type=phone&number=0478123456"
```

### API

| Methode | Pad | Token | Omschrijving |
|---------|-----|-------|--------------|
| GET  | `/api/health`    | nee | 200 als alle toestellen geregistreerd zijn, anders 503 |
| GET  | `/api/events`    | ja  | WebSocket (zie hieronder) |
| POST | `/api/open`      | ja  | deur openen (+ lopende deurbel-oproep aannemen/ophangen) |
| POST | `/api/test-ring` | ja  | test-deurbel; `?type=phone&number=…` test-telefoongesprek |

Token: header `Authorization: Bearer <API_TOKEN>`.

Meldingen op de WebSocket:

| `type` | Wanneer |
|--------|---------|
| `status` | bij verbinden en als een registratie verandert |
| `ring` / `call_ended` | deurbel belt / oproep voorbij |
| `phone_ring` | telefoongesprek komt binnen (`id`, `caller`, `name`, `lookup`) |
| `phone_caller` | resultaat van de DentAdmin-opzoeking voor `id` (`matches`, `error`) |
| `phone_ended` | gesprek `id` opgenomen of ingehaakt |

De opzoeking houdt de melding nooit op: `phone_ring` gaat meteen weg, de naam
volgt. Interne toestellen (korter dan 6 cijfers) en de deurbel worden niet
opgezocht.

Optioneel verwittigt de server ook Home Assistant over de deurbel (bv. voor
NSPanels) via `HA_WEBHOOK_URL`; een fout daar hindert de deurbel nooit.

### Tests

```bash
cd server
pip install aiohttp pytest pytest-aiohttp
python -m pytest -q
```

---

## 2. Mac-app

macOS 13 of nieuwer, Apple Silicon en Intel.

### Optie A — kant-en-klare download

1. Download de nieuwste zip bij de
   **[Releases](https://github.com/laurensdehoorne/praktijk-beller-en-deurbel/releases)**.
2. Pak 'm uit en sleep **Praktijk Beller en Deurbel.app** naar `/Applications`.
3. **Eerste keer openen** (niet door Apple ondertekend). macOS weigert de app
   eerst ("kan niet worden geopend" of "is beschadigd"). Zo los je dat op:
   - **Systeeminstellingen › Privacy en beveiliging**, onderaan bij
     "Praktijk Beller en Deurbel": **Open toch** (vraagt je wachtwoord).
   - Of in Terminal:
     ```bash
     xattr -dr com.apple.quarantine "/Applications/Praktijk Beller en Deurbel.app"
     ```
   De app heeft geen Dock-icoon: ze verschijnt als **belletje in de menubalk**.

### Optie B — zelf bouwen

Enkel de Command Line Tools zijn nodig (`xcode-select --install`), geen Xcode:

```bash
mac/build_app.sh
```

Dit maakt een universele **`mac/dist/Praktijk Beller en Deurbel.app`**. Tests:

```bash
mac/test.sh
```

### Instellen

Bij de eerste start opent het instellingen-venster:

- **Server**: adres (`http://<server>:8099`) en API-token.
- **Deurbel op deze Mac**: aan/uit, camera-URL, sluittijd, geluid.
- **Beller op deze Mac**: aan/uit, als macOS-melding of als popup (met sluittijd), geluid.
- **Open bij inloggen**.

Het token staat in de macOS-Keychain; de rest in de app-voorkeuren.
Wijzigingen gelden meteen.

Omgevingsvariabelen (handig bij testen) winnen van de instellingen:
`DEURBEL_SERVER`, `DEURBEL_TOKEN`, `CAMERA_SNAPSHOT`, en `DEURBEL_SOUND`
(pad naar een eigen deurbelgeluid).

### Gebruik

- **Belletje in de menubalk**: 🟢 alles in orde · 🟠 server bereikbaar maar een
  toestel dat deze Mac gebruikt is niet geregistreerd · 🔴 server onbereikbaar
  of token geweigerd · ⚪ verbinden.
- **Linksklik** op het belletje: live camerabeeld aan/uit (zonder deurbel: menu).
  **Rechtsklik**: menu met status, **Beller-popup testen**, instellingen en
  afsluiten.
- Popups verschijnen **zonder de toetsenbordfocus te stelen** (typen in
  DentAdmin gaat gewoon door), ook boven schermvullende apps.
- **Deurbel**: mislukt "Open deur", dan blijft de popup staan met de reden en
  kun je opnieuw proberen — ze sluit nooit stil.
- **Beller**: standaard een **macOS-melding** met de patiënt (of "Onbekende
  beller") en de volgende afspraak; ze blijft in het Berichtencentrum staan.
  De app wacht tot 2,5 s op DentAdmin, zodat de melding meteen de naam heeft;
  duurt het langer, dan komt eerst het nummer en vervangt de naam die later.
  Kies in **Systeeminstellingen › Berichtgeving › Praktijk Beller en Deurbel**
  de stijl **Waarschuwingen** om de melding te laten staan tot je ze wegklikt.
  Het Berichtencentrum houdt enkel de laatste 5 beller-meldingen van vandaag
  bij; **Beller-meldingen wissen** in het menu wist ze allemaal.
  Meldingen werken enkel als de app in `/Applications` staat; geeft macOS geen
  toestemming, dan verschijnt de popup.

### Logbestand

```bash
tail -f ~/Library/Application\ Support/Praktijk\ Beller\ en\ Deurbel/app.log
```

Roteert bij 1 MB (één oude kopie: `app.log.old`). Er komen geen
patiëntnamen of telefoonnummers in.

### Updates

De app werkt zichzelf bij vanuit de GitHub Releases van deze repository:

- Ze kijkt ±20 s na het opstarten en daarna 1× per dag naar
  `api.github.com/repos/<owner>/<repo>/releases/latest`. Welke repository dat
  is, zet `build_app.sh` in de app (`PraktijkUpdateRepository` in Info.plist),
  afgeleid uit `git remote get-url origin`; overschrijven kan met
  `UPDATE_REPO=owner/repo ./build_app.sh 1.2.3`.
- Is er een nieuwere versie, dan staat in het menu (rechtsklik op het
  belletje) **Update naar X.Y.Z installeren…**. Met **Zoek naar updates** kijk
  je meteen. Er wordt nooit vanzelf geïnstalleerd.
- Installeren: de zip wordt gedownload, uitgepakt met `ditto`, gecontroleerd
  (zelfde bundle-ID, verwachte versie, geldige handtekening), de
  quarantaine-vlag gaat eraf, en de nieuwe bundel wordt in één stap verwisseld
  met de oude op dezelfde plek (bv. `/Applications`). Een klein hulpscript
  start de app daarna opnieuw.
- Staat de deurbel-popup open, dan wacht de update tot die dicht is.
- Instellingen (UserDefaults) en het API-token (Keychain, via
  `/usr/bin/security`) blijven bewaard; macOS vraagt niets opnieuw. Ook
  "Open bij inloggen" blijft staan.
- Lokale builds (`0.0.0-dev`) zoeken niet naar updates.
- Lukt het niet (geen schrijfrechten in de map, app gestart vanuit de
  Downloads-map zodat macOS ze afschermt, netwerkfout), dan zegt de app dat en
  blijft de huidige versie gewoon werken. Mag de gebruiker niet schrijven in
  `/Applications`, dan opent de app de downloadpagina.

**Waarom geen Sparkle?** Sparkle is het standaardpakket voor Mac-updates, maar
past hier slecht: het moet als framework (met eigen XPC-hulpprogramma's) in de
bundel worden ingebed en ondertekend, wat `build_app.sh` met enkel SwiftPM en
de Command Line Tools fors ingewikkelder maakt; het vraagt een EdDSA-sleutel
als geheim in CI plus een appcast-feed die bij elke release bijgewerkt moet
worden; en zijn grootste meerwaarde — handtekeningcontrole met Developer ID —
hebben we niet, want de app is ad-hoc ondertekend. De eigen updater is ±300
regels, gebruikt de bestaande Releases als feed en vertrouwt op HTTPS van
GitHub plus de controles hierboven.

### Een nieuwe versie publiceren

```bash
git tag v1.0.0
git push origin v1.0.0
```

[`release.yml`](.github/workflows/release.yml) bouwt de universele app en maakt
de Release; [`server-image.yml`](.github/workflows/server-image.yml) zet de
server-image met dezelfde versie op GHCR.

---

## Problemen oplossen

- **Belletje oranje** — een toestel is niet geregistreerd op de 3CX; het menu zegt
  welk. Controleer `SIP_*` of `SIP2_*` in `.env` en `docker compose logs`;
  zet eventueel `PJSIP_LOG_LEVEL=4` voor de volledige SIP-berichten.
- **Belletje rood, "token geweigerd"** — het token in de app verschilt van
  `API_TOKEN` in `.env`.
- **Deurbel-popup verschijnt niet** — staat "Deurbel op deze Mac" aan? Komt de
  oproep binnen (`SIP: deurbel! oproep …` in de serverlog)? Belt de deurbel
  met een ander nummer, pas dan `DOORBELL_CALLERS` aan.
- **Beller-popup verschijnt niet** — staat "Beller op deze Mac" aan? Zit het
  beller-toestel in de belgroep van de inkomende gesprekken?
- **"DentAdmin onbereikbaar"** — kan de server de SQL Server bereiken (VLAN,
  firewall, poort 1433)? Test met `?type=phone&number=…` hierboven.
- **"Onbekende beller" terwijl de patiënt bestaat** — staat het nummer in een
  andere kolom? Zet `DENTADMIN_PHONE_COLUMN`.
- **Wel een gekleurd bolletje, geen labelnaam** — de SQL-login mag de
  labelviews niet lezen (zie Vereisten); de serverlog meldt dat ook. De server
  onthoudt de labelnamen een uur: een hernoemd label verschijnt dus later, of
  meteen na een herstart van de container.
- **Deur gaat niet open** — de popup toont de reden. Controleer `DOOR_OPEN_URL`
  met `curl` vanaf de server.
- **Geen camerabeeld** — test de snapshot-URL:
  ```bash
  curl -o /tmp/snap.jpg "http://192.168.4.10/video.jpg" && open /tmp/snap.jpg
  ```
