"""
Reverse-lookup: telefoonnummer -> patiënt uit DentAdmin (read-only).

Spiegelt de aanpak van dentadmin-gcal-sync: er wordt UITSLUITEND uit de
vw_-views gelezen (vw_patient, vw_Agenda), nooit geschreven. De zware logica
(nummer-normalisatie, kolomdetectie, SQL-fragment) is pure Python en daardoor
offline testbaar; pymssql wordt pas geïmporteerd bij echte DB-toegang.
"""

from __future__ import annotations

import datetime as dt
import logging
import re
import time

log = logging.getLogger("deurbel.lookup")

# Kandidaat-kolommen voor het telefoonnummer in vw_patient (volgorde = voorkeur),
# overgenomen uit dentadmin-gcal-sync. Gsm vooraan: een inkomend gesprek is
# meestal mobiel. We matchen case-insensitief op de kolommen die bestaan.
_PHONE_CANDIDATES = (
    "gsmnummer", "gsm", "mobiel", "mobile",
    "telefoonnummer", "telefoon", "telefoon1", "tel",
    "telefoonnummerwerk", "telnr", "phone", "telephone")

# Tekens die in opgeslagen nummers kunnen staan en die we in SQL wegstrippen.
_SQL_STRIP_CHARS = (" ", "/", ".", "-", "+", "(", ")")

# Geldige SQL-identifier (voor de optionele handmatige kolom-override).
_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")

# Onder dit aantal cijfers is een match te onbetrouwbaar (bv. deur-codes "04").
_MIN_DIGITS = 6

# Zonder deze grenzen blijft een onbereikbare SQL-server ~60s hangen (en een
# hangende query onbeperkt) — veel langer dan de popup blijft staan.
SQL_LOGIN_TIMEOUT = 5   # seconden om te verbinden
SQL_QUERY_TIMEOUT = 15  # seconden per query

# Display-naam tussen punthaken: '"Jan" <sip:0478123456@pbx>'.
_ANGLE_RE = re.compile(r"<([^>]*)>")


def caller_number(raw: str) -> str:
    """
    Haalt het eigenlijke nummer uit wat ha-sip aanlevert. De sensor kan een kale
    string geven ('0478123456') of een volledige SIP-URI; in dat laatste geval
    moeten schema en host eraf, anders lopen de cijfers van bv. een IP-adres mee:
        'sip:0478123456@192.168.86.9'      ->  '0478123456'
        '"Jan" <sip:+32478123456@pbx.be>'  ->  '+32478123456'
        '0478/12.34.56'                    ->  '0478/12.34.56'  (ongewijzigd)
    """
    s = (raw or "").strip()
    m = _ANGLE_RE.search(s)
    if m:
        s = m.group(1).strip()
    s = s.split("@", 1)[0]          # host/domein weg
    s = s.split(";", 1)[0]          # uri-parameters weg (;user=phone)
    if ":" in s:
        s = s.rsplit(":", 1)[-1]    # schema weg (sip:/sips:/tel:)
    return s.strip()


def normalize_number(raw: str) -> str:
    """
    Reduceert een telefoonnummer tot het 'nationaal significante nummer' zonder
    landcode en leidende nullen, zodat formaten matchen:
        '+32 478 12 34 56' / '0478/12.34.56' / '0478123456'  ->  '478123456'
        '+32 2 123 45 67'  / '02 123 45 67'                   ->  '21234567'
    Een SIP-URI wordt eerst tot het nummer herleid (zie caller_number).
    """
    d = re.sub(r"\D", "", caller_number(raw))
    if d.startswith("0032"):
        d = d[4:]
    elif d.startswith("32"):
        d = d[2:]
    return d.lstrip("0")


def pick_phone_columns(available: list[str]) -> list[str]:
    """Kiest, in voorkeursvolgorde, de bestaande telefoonkolommen (case-insensitief)."""
    low = {c.lower(): c for c in available}
    return [low[cand] for cand in _PHONE_CANDIDATES if cand in low]


def strip_expr(column: str) -> str:
    """
    Bouwt een SQL-expressie die de scheidingstekens uit een kolom str-ipt, zodat
    er op kale cijfers vergeleken kan worden. De kolomnaam moet een geldige
    identifier zijn (gevalideerd door de aanroeper) — geen injectie mogelijk.
    """
    expr = f"ISNULL({column}, '')"
    for ch in _SQL_STRIP_CHARS:
        expr = f"REPLACE({expr}, '{ch}', '')"
    return expr


# Scheiding tussen meerdere nummers in één veld ('0478… / 09…', '… of …').
# De '/' staat er ook in, terwijl die ook BINNEN één nummer kan staan
# ('0478/12.34.56'); daarom wordt naast elk deel ook het hele veld getest.
_FIELD_SPLIT_RE = re.compile(r"[/,;|&]|\b(?:en|of|or|and)\b", re.IGNORECASE)
# Soms staat er enkel een spatie vóór het volgende nummer. Die kan ook binnen
# een nummer staan ('0478 05 12 34'), dus dit splitst enkel bijkomend.
_SPACE_SPLIT_RE = re.compile(r"\s+(?=[0+])")

# Wat er vóór het nationale nummer mag staan: niets, de 0, of een landcode
# (ook '+32 (0)478…'); '00' voor een buitenlands nummer.
_NUMBER_PREFIXES = {"", "0", "00", "32", "320", "0032", "00320"}

# Hoeveel ruwe kandidaten SQL mag teruggeven vóór de exacte controle in Python.
_SQL_CANDIDATES = 20
_MAX_RESULTS = 5


def field_matches(value, nsn: str) -> bool:
    """
    Komt het (genormaliseerde) beller-nummer voor in dit telefoonveld? Het veld
    mag meerdere nummers en tekst bevatten:
        '0478 12 34 56 / 09 123 45 67'   bevat 478123456 én 91234567
        '0478.12.34.56 (mama)'           bevat 478123456
    Een nummer telt enkel als match als het HELEMAAL klopt, op de landcode en
    de leidende nul na. Alleen het einde vergelijken is niet genoeg: de vaste
    lijn 09/123 45 67 is ook het einde van de gsm 0491 23 45 67.
    """
    if value is None or not nsn:
        return False
    text = str(value)
    if _is_number(text, nsn):
        return True
    parts = _FIELD_SPLIT_RE.split(text)
    parts += [p for part in parts for p in _SPACE_SPLIT_RE.split(part)]
    for part in parts:
        # Een deel zonder 0 of + kan ook de staart van één nummer zijn
        # ('04/91234567'): dan is het geen volledig nummer.
        if part.strip().startswith("+") or not re.sub(r"\D", "", part).startswith(nsn):
            if _is_number(part, nsn):
                return True
    return False


def _is_number(text: str, nsn: str) -> bool:
    digits = re.sub(r"\D", "", text)
    return digits.endswith(nsn) and digits[:-len(nsn)] in _NUMBER_PREFIXES


def _resolve_columns(conn, phone_column: str) -> list[str]:
    """
    Bepaalt de telefoonkolommen. Een fout hier wordt NIET stil opgevangen: met
    een lege lijst zou elke oproep als 'Onbekende beller' verschijnen, terwijl
    eigenlijk de configuratie niet klopt.
    """
    override = (phone_column or "").strip()
    if override:
        if not _IDENT_RE.match(override):
            raise ValueError(f"ongeldige telefoonkolom in config: {override!r}")
        return [override]
    with conn.cursor() as cur:
        cur.execute("SELECT COLUMN_NAME FROM INFORMATION_SCHEMA.COLUMNS "
                    "WHERE TABLE_NAME = 'vw_patient'")
        available = [row[0] for row in cur.fetchall()]
    cols = [c for c in pick_phone_columns(available) if _IDENT_RE.match(c)]
    if not cols:
        raise RuntimeError("geen telefoonkolom gevonden in vw_patient "
                           "(stel 'phone_column' in de config in)")
    return cols


def sql_datetime(value: dt.datetime) -> str:
    """
    Datum/tijd als ISO 8601-tekst met 'T' ('2026-12-15T14:05:00'). Dit is het
    enige tekstformaat dat SQL Server voor DATETIME altijd hetzelfde leest; met
    een spatie ('2026-12-15 14:05:00', wat pymssql van een datetime maakt) hangt
    de volgorde dag/maand af van de taal van de SQL-login (nl/fr -> ydm).
    """
    return value.replace(microsecond=0, tzinfo=None).strftime("%Y-%m-%dT%H:%M:%S")


def _view_columns(conn, view: str) -> list[str]:
    """Kolommen van een view (hoofdletterongevoelig); leeg bij fout of geen rechten."""
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT COLUMN_NAME FROM INFORMATION_SCHEMA.COLUMNS "
                        "WHERE UPPER(TABLE_NAME) = UPPER(%s)", (view,))
            return [row[0] for row in cur.fetchall()]
    except Exception as e:
        log.warning(f"kolommen van {view} niet gelezen: {e}")
        return []


def agenda_filter_sql(agenda_cols: list[str]) -> str:
    """
    Extra WHERE-voorwaarden zodat enkel echte, geplande patiëntafspraken als
    'volgende afspraak' tellen — dezelfde filter als dentadmin-whatsapp en
    dentadmin-gcal-sync:
      - EventType 0 = gewone afspraak (1 = terugkerend patroon, 3 = verwijder-
        marker, 4 = blokkade/vakantie);
      - ParentID IS NULL: geen kinderen van een terugkerende reeks;
      - Geannuleerd = 0, maar enkel als die kolom in deze DentAdmin-versie
        bestaat (de kolomnaam komt uit INFORMATION_SCHEMA: injectie-veilig).
    """
    sql = " AND a.EventType = 0 AND a.ParentID IS NULL"
    low = {c.lower(): c for c in agenda_cols}
    if "geannuleerd" in low:
        sql += f" AND ISNULL(a.[{low['geannuleerd']}], 0) = 0"
    return sql


def color_hex(color) -> str:
    """
    DentAdmin bewaart een labelkleur als Delphi-TColor: een int in BGR-volgorde.
    Geeft '#rrggbb', of '' voor een systeemkleur (negatief of >= 2^24) of rommel.
    """
    try:
        c = int(color)
    except (TypeError, ValueError):
        return ""
    if not 0 <= c < 0x1000000:
        return ""
    return f"#{c & 0xFF:02x}{(c >> 8) & 0xFF:02x}{(c >> 16) & 0xFF:02x}"


def label_names_by_color(rows: list[dict]) -> dict[int, str]:
    """
    Labelkleur -> labelnaam uit VW_AgendaLabelColor + VW_AgendaLabelColorText.
    Een afspraak bewaart enkel de kleur, dus die is de sleutel. Per label is er een
    tekst per taal; de laagste TaalId wint, zodat alle namen in één taal staan.
    Delen meerdere labels een kleur, dan is niet te weten welk label bedoeld is:
    toon ze allemaal ('Plaatsing / Afname') in plaats van er één te gokken.
    """
    langs = sorted({r["taal"] for r in rows if r.get("name") and r.get("taal") is not None})
    lang = langs[0] if langs else None
    by_id: dict[int, tuple[int, str]] = {}
    for r in rows:
        name = " ".join(str(r.get("name") or "").split())
        if not name or r.get("color") is None:
            continue
        if r["label_id"] not in by_id or r.get("taal") == lang:
            by_id[r["label_id"]] = (int(r["color"]), name)
    out: dict[int, list[str]] = {}
    for _, (color, name) in sorted(by_id.items()):
        names = out.setdefault(color, [])
        if name not in names:
            names.append(name)
    return {color: " / ".join(names) for color, names in out.items()}


def _label_names(conn) -> dict[int, str]:
    """Labelnamen per kleur; leeg als de views ontbreken of de login er niet bij mag."""
    lc = {c.lower(): c for c in _view_columns(conn, "VW_AgendaLabelColor")}
    lt = {c.lower(): c for c in _view_columns(conn, "VW_AgendaLabelColorText")}
    if not ({"agendalabelcolorid", "color"} <= lc.keys()
            and {"agendalabelcolorid", "label"} <= lt.keys()):
        return {}
    taal = f"t.[{lt['taalid']}]" if "taalid" in lt else "0"
    not_deleted = f"ISNULL(c.[{lc['deleted']}], 0) = 0" if "deleted" in lc else "1 = 1"
    t_not_deleted = f" AND ISNULL(t.[{lt['deleted']}], 0) = 0" if "deleted" in lt else ""
    with conn.cursor(as_dict=True) as cur:
        cur.execute(
            f"SELECT c.[{lc['agendalabelcolorid']}] AS label_id, "
            f"c.[{lc['color']}] AS color, {taal} AS taal, "
            f"CAST(t.[{lt['label']}] AS nvarchar(200)) AS name "
            f"FROM VW_AgendaLabelColor c LEFT JOIN VW_AgendaLabelColorText t "
            f"ON t.[{lt['agendalabelcolorid']}] = c.[{lc['agendalabelcolorid']}]"
            f"{t_not_deleted} WHERE {not_deleted}")
        return label_names_by_color(cur.fetchall())


# Labels wijzigen zelden; zonder cache kost elke afspraak met een label drie
# extra queries. Een mislukte of lege opzoeking proberen we sneller opnieuw.
LABEL_CACHE_SECONDS = 3600
LABEL_RETRY_SECONDS = 300


class _LabelCache:
    """
    Labelnamen in het geheugen. Opzoekingen lopen in meerdere threads; de
    inhoud wordt in één toewijzing vervangen, dus hoogstens vragen twee
    gelijktijdige gesprekken de namen allebei op.
    """

    def __init__(self):
        self._state: tuple[float, dict[int, str]] = (float("-inf"), {})   # (geldig tot, namen)

    def get(self, conn) -> dict[int, str]:
        valid_until, names = self._state
        now = time.monotonic()
        if now < valid_until:
            return names
        try:
            fresh = _label_names(conn)
            if not fresh:
                log.warning("geen agendalabels gevonden; heeft de SQL-login SELECT op "
                            "VW_AgendaLabelColor en VW_AgendaLabelColorText?")
        except Exception as e:
            # de kleur tonen kan ook zonder naam
            log.warning(f"labelnamen ophalen mislukt: {e}")
            fresh = {}
        ttl = LABEL_CACHE_SECONDS if fresh else LABEL_RETRY_SECONDS
        names = fresh or names      # bij een fout: de vorige namen blijven gelden
        self._state = (now + ttl, names)
        return names


_label_cache = _LabelCache()


def _attach_next_appointment(conn, patient: dict, tz, agenda_cols=()) -> None:
    """Zet de eerstvolgende toekomstige afspraak op het patiënt-dict (best-effort)."""
    now = dt.datetime.now(tz) if tz else dt.datetime.now()
    has_label = any(c.lower() == "labelcolor" for c in agenda_cols)
    label_sel = ", a.LabelColor" if has_label else ""
    try:
        with conn.cursor(as_dict=True) as cur:
            cur.execute(
                f"SELECT TOP 1 a.Start, a.Caption{label_sel} FROM vw_Agenda a "
                "WHERE a.PatientID = %s AND ISNULL(a.Deleted, 0) = 0"
                f"{agenda_filter_sql(list(agenda_cols))} "
                "AND a.Start >= %s ORDER BY a.Start",
                (patient["patient_id"], sql_datetime(now)))
            row = cur.fetchone()
        if row:
            patient["next_start"] = row["Start"]
            patient["next_caption"] = (row.get("Caption") or "").strip()
            hexcol = color_hex(row.get("LabelColor"))
            if hexcol:
                patient["next_label_color"] = hexcol
                patient["next_label"] = _label_cache.get(conn).get(int(row["LabelColor"]), "")
    except Exception as e:
        # afspraak-info is optioneel; de naam tonen is het belangrijkst. Wel
        # loggen, anders valt een kapotte query nooit op.
        log.warning(f"afspraak ophalen mislukt voor patiënt "
                    f"{patient.get('patient_id')!r}: {e}")


def lookup(sql_cfg: dict, number: str, *, phone_column: str = "", tz=None) -> list[dict]:
    """
    Zoekt patiënt(en) bij een inkomend nummer. Geeft een lijst dicts terug
    (meestal 0 of 1; meer bij een gedeeld gezinsnummer):
        {patient_id, naam, voornaam, next_start, next_caption,
         next_label_color ('#rrggbb'), next_label (naam)}  # laatste twee enkel met label
    Read-only. pymssql wordt hier lazy geïmporteerd.

    SQL zoekt ruim (het NSN komt ergens in het gestripte veld voor), daarna
    controleert field_matches() per nummer in het veld of het echt klopt.
    """
    import pymssql

    nsn = normalize_number(number)
    if len(nsn) < _MIN_DIGITS:
        return []

    cfg = {"login_timeout": SQL_LOGIN_TIMEOUT,
           "timeout": SQL_QUERY_TIMEOUT, **sql_cfg}
    with pymssql.connect(**cfg) as conn:
        cols = _resolve_columns(conn, phone_column)
        where = " OR ".join(f"CHARINDEX(%s, {strip_expr(c)}) > 0" for c in cols)
        phone_sel = "".join(f", p.{c} AS ph{i}" for i, c in enumerate(cols))
        params = tuple([nsn] * len(cols))
        with conn.cursor(as_dict=True) as cur:
            cur.execute(
                f"SELECT TOP {_SQL_CANDIDATES} p.PatientID, "
                f"ISNULL(p.naam, '') AS naam, "
                f"ISNULL(p.voornaam, '') AS voornaam{phone_sel} "
                f"FROM vw_patient p WHERE {where}", params)
            rows = cur.fetchall()

        rows = [r for r in rows
                if any(field_matches(r.get(f"ph{i}"), nsn) for i in range(len(cols)))]

        agenda_cols = _view_columns(conn, "vw_Agenda") if rows else []
        results = []
        for r in rows[:_MAX_RESULTS]:
            patient = {
                "patient_id": r["PatientID"],
                "naam": (r["naam"] or "").strip(),
                "voornaam": (r["voornaam"] or "").strip(),
                "next_start": None,
                "next_caption": "",
            }
            _attach_next_appointment(conn, patient, tz, agenda_cols)
            results.append(patient)
        return results
