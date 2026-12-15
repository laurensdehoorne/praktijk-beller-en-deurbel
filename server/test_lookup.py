"""Offline tests voor de nummer-normalisatie en kolomdetectie (geen DB nodig)."""

from __future__ import annotations

import os
import sys

import pytest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import patient_lookup as pl  # noqa: E402


@pytest.fixture(autouse=True)
def _fresh_label_cache(monkeypatch):
    """Elke test begint met een lege labelcache."""
    monkeypatch.setattr(pl, "_label_cache", pl._LabelCache())


def test_normalize_strips_country_code_and_separators():
    # alle schrijfwijzen van hetzelfde gsm-nummer -> zelfde NSN
    for raw in ("+32 478 12 34 56", "0478/12.34.56", "0478123456",
                "0032478123456", "+32 (478) 123-456"):
        assert pl.normalize_number(raw) == "478123456"


def test_normalize_landline():
    for raw in ("02 123 45 67", "+3221234567", "0021234567"):
        assert pl.normalize_number(raw) == "21234567"


def test_caller_number_strips_sip_uri():
    # ha-sip kan een volledige URI leveren; host/schema mogen niet meetellen
    assert pl.caller_number("sip:0478123456@192.168.86.9") == "0478123456"
    assert pl.caller_number('"Jan" <sip:+32478123456@pbx.local>') == "+32478123456"
    assert pl.caller_number("sip:0478123456@pbx;user=phone") == "0478123456"
    assert pl.caller_number("tel:+32478123456") == "+32478123456"
    # kale nummers blijven ongewijzigd
    assert pl.caller_number("0478/12.34.56") == "0478/12.34.56"
    assert pl.caller_number("04") == "04"
    assert pl.caller_number(None) == ""


def test_normalize_sip_uri_ignores_host_digits():
    # zonder URI-stripping werd dit '478123456192168869' -> nooit een match
    for raw in ("sip:0478123456@192.168.86.9",
                '"Jan" <sip:+32478123456@192.168.86.9>',
                "sip:0032478123456@pbx.local"):
        assert pl.normalize_number(raw) == "478123456"


def test_normalize_empty_and_garbage():
    assert pl.normalize_number("") == ""
    assert pl.normalize_number(None) == ""
    assert pl.normalize_number("abc") == ""


def test_pick_phone_columns_priority_and_case():
    available = ["PatientID", "Naam", "Telefoonnummer", "GSM"]
    assert pl.pick_phone_columns(available) == ["GSM", "Telefoonnummer"]


def test_pick_phone_columns_dentadmin_vw_patient():
    available = ["PatientID", "Naam", "Telefoonnummer", "Telefoonnummerwerk",
                 "Faxnummer", "Gsmnummer", "Emailadres"]
    assert pl.pick_phone_columns(available) == [
        "Gsmnummer", "Telefoonnummer", "Telefoonnummerwerk"]


def test_pick_phone_columns_none():
    assert pl.pick_phone_columns(["PatientID", "Naam"]) == []


def test_strip_expr_nests_replaces_and_is_injection_safe():
    expr = pl.strip_expr("Gsmnummer")
    assert expr.startswith("REPLACE(") and "ISNULL(Gsmnummer, '')" in expr
    # elk te strippen teken komt voor in de expressie
    for ch in (" ", "/", ".", "-", "+", "(", ")"):
        assert f"'{ch}'" in expr


# --- meerdere nummers / tekst in één telefoonveld --------------------------

def test_field_matches_two_numbers_in_one_field():
    field = "0478 12 34 56 / 09 123 45 67"
    assert pl.field_matches(field, "478123456")
    assert pl.field_matches(field, "91234567")


def test_field_matches_text_and_formats():
    assert pl.field_matches("0478.12.34.56 (mama)", "478123456")
    assert pl.field_matches("0478/12.34.56", "478123456")
    assert pl.field_matches("+32 478 12 34 56", "478123456")
    assert pl.field_matches("gsm 0478123456 of 02 123 45 67", "21234567")


def test_field_matches_rejects_other_numbers():
    assert not pl.field_matches("0478 12 34 57", "478123456")
    assert not pl.field_matches(None, "478123456")
    assert not pl.field_matches("", "478123456")
    # het NSN midden in een ander nummer is geen match
    assert not pl.field_matches("0478123456 9", "478123456")


# --- datum in de afspraak-query ---------------------------------------------

def test_sql_datetime_is_language_independent_iso():
    import datetime as dt
    tz = dt.timezone(dt.timedelta(hours=1))
    assert pl.sql_datetime(dt.datetime(2026, 12, 15, 14, 5, 7, 123, tzinfo=tz)) \
        == "2026-12-15T14:05:07"


class _FakeCursor:
    def __init__(self, conn):
        self.conn = conn

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def execute(self, sql, params=None):
        self.conn.executed.append((sql, params))
        if self.conn.fail:
            raise RuntimeError("boom")

    def fetchone(self):
        return self.conn.rows[0] if self.conn.rows else None

    def fetchall(self):
        return list(self.conn.rows)


class _FakeConn:
    def __init__(self, rows=(), fail=False):
        self.rows, self.fail, self.executed = list(rows), fail, []

    def cursor(self, as_dict=False):
        return _FakeCursor(self)


def test_attach_next_appointment_sends_iso_string():
    conn = _FakeConn(rows=[{"Start": "x", "Caption": " Controle "}])
    patient = {"patient_id": 7}
    pl._attach_next_appointment(conn, patient, None)
    _, params = conn.executed[0]
    assert params[0] == 7
    assert isinstance(params[1], str) and "T" in params[1]
    assert patient["next_caption"] == "Controle"


def test_attach_next_appointment_logs_failure(caplog):
    patient = {"patient_id": 7}
    pl._attach_next_appointment(_FakeConn(fail=True), patient, None)
    assert "afspraak ophalen mislukt" in caplog.text
    assert "next_start" not in patient


# --- verkeerde configuratie geeft een fout, geen 'Onbekende beller' -----------

def test_resolve_columns_invalid_override_raises():
    import pytest
    with pytest.raises(ValueError):
        pl._resolve_columns(_FakeConn(), "gsm; DROP TABLE x")


def test_resolve_columns_none_found_raises():
    import pytest
    with pytest.raises(RuntimeError):
        pl._resolve_columns(_FakeConn(rows=[("PatientID",), ("Naam",)]), "")


def test_resolve_columns_found():
    conn = _FakeConn(rows=[("PatientID",), ("Gsmnummer",), ("Telefoonnummer",)])
    assert pl._resolve_columns(conn, "") == ["Gsmnummer", "Telefoonnummer"]


def test_lookup_filters_sql_candidates(monkeypatch):
    """SQL zoekt ruim (CHARINDEX); Python houdt alleen echte matches over."""
    import types

    class Conn(_FakeConn):
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

    rows = [
        {"PatientID": 1, "naam": "Peeters", "voornaam": "An",
         "ph0": "0478 12 34 56 / 09 123 45 67", "Start": None},
        # bevat het NSN, maar als stuk van een langer nummer -> geen match
        {"PatientID": 2, "naam": "Janssens", "voornaam": "Bo",
         "ph0": "04781234569", "Start": None},
    ]
    conn = Conn(rows=rows)
    fake = types.SimpleNamespace(connect=lambda **kw: conn)
    monkeypatch.setitem(sys.modules, "pymssql", fake)

    res = pl.lookup({}, "+32 9 123 45 67", phone_column="Telefoon")
    assert [p["patient_id"] for p in res] == [1]
    sql, params = conn.executed[0]
    assert "CHARINDEX(%s," in sql and "p.Telefoon AS ph0" in sql
    assert params == ("91234567",)


# --- enkel echte, geplande afspraken als 'volgende afspraak' -----------------

def test_agenda_filter_without_geannuleerd_column():
    sql = pl.agenda_filter_sql(["AgendaID", "Start", "EventType", "ParentID"])
    assert "a.EventType = 0" in sql and "a.ParentID IS NULL" in sql
    assert "eannuleerd" not in sql


def test_agenda_filter_with_geannuleerd_column_any_case():
    sql = pl.agenda_filter_sql(["AgendaID", "GEANNULEERD"])
    assert "ISNULL(a.[GEANNULEERD], 0) = 0" in sql


def test_attach_next_appointment_uses_filters():
    conn = _FakeConn(rows=[{"Start": "x", "Caption": ""}])
    pl._attach_next_appointment(conn, {"patient_id": 7}, None,
                                ["Geannuleerd", "EventType"])
    sql, _ = conn.executed[0]
    assert "a.EventType = 0" in sql and "a.ParentID IS NULL" in sql
    assert "ISNULL(a.[Geannuleerd], 0) = 0" in sql
    assert "ISNULL(a.Deleted, 0) = 0" in sql


# --- agendalabel (kleurcode) van de volgende afspraak --------------------------

def test_color_hex_converts_delphi_bgr():
    assert pl.color_hex(0x0000FF) == "#ff0000"      # Delphi: rood = $0000FF
    assert pl.color_hex(0xFF0000) == "#0000ff"
    assert pl.color_hex(4319595) == "#6be941"       # 'Nog bevestigen'
    assert pl.color_hex(-16777211) == ""            # systeemkleur
    assert pl.color_hex(None) == ""


def test_label_names_take_lowest_language():
    rows = [
        {"label_id": 1, "color": 5, "taal": 2, "name": "A confirmer"},
        {"label_id": 1, "color": 5, "taal": 1, "name": " Nog  bevestigen "},
        {"label_id": 2, "color": 6, "taal": None, "name": None},
    ]
    assert pl.label_names_by_color(rows) == {5: "Nog bevestigen"}


def test_label_names_shared_color_shows_all():
    rows = [
        {"label_id": 9, "color": 5, "taal": 1, "name": "Afname"},
        {"label_id": 4, "color": 5, "taal": 1, "name": "Plaatsing"},
        {"label_id": 4, "color": 5, "taal": 2, "name": "Placement"},
    ]
    assert pl.label_names_by_color(rows) == {5: "Plaatsing / Afname"}


def _count_label_queries(monkeypatch, results):
    """Vervangt _label_names; geeft telkens het volgende resultaat (of fout)."""
    calls, clock = [], [1000.0]

    def fake(conn):
        calls.append(clock[0])
        result = results[min(len(calls), len(results)) - 1]
        if isinstance(result, Exception):
            raise result
        return result

    monkeypatch.setattr(pl, "_label_names", fake)
    monkeypatch.setattr(pl.time, "monotonic", lambda: clock[0])
    return calls, clock


def test_label_cache_queries_once_until_expired(monkeypatch):
    calls, clock = _count_label_queries(monkeypatch, [{4319595: "Nog bevestigen"},
                                                      {4319595: "Te bevestigen"}])
    conn = _FakeConn(rows=[{"Start": "x", "Caption": "", "LabelColor": 4319595}])
    for pid in (1, 2, 3):
        patient = {"patient_id": pid}
        pl._attach_next_appointment(conn, patient, None, ["LabelColor"])
        assert patient["next_label"] == "Nog bevestigen"
    assert len(calls) == 1
    clock[0] += pl.LABEL_CACHE_SECONDS
    assert pl._label_cache.get(conn) == {4319595: "Te bevestigen"}
    assert len(calls) == 2


def test_label_cache_keeps_old_names_on_error(monkeypatch, caplog):
    calls, clock = _count_label_queries(monkeypatch, [{5: "A"}, RuntimeError("boom"), {5: "B"}])
    assert pl._label_cache.get(None) == {5: "A"}
    clock[0] += pl.LABEL_CACHE_SECONDS
    assert pl._label_cache.get(None) == {5: "A"}
    assert "labelnamen ophalen mislukt" in caplog.text
    clock[0] += pl.LABEL_RETRY_SECONDS      # na een fout sneller opnieuw
    assert pl._label_cache.get(None) == {5: "B"}


def test_label_cache_warns_without_rights(monkeypatch, caplog):
    calls, _ = _count_label_queries(monkeypatch, [{}])
    assert pl._label_cache.get(None) == {} and pl._label_cache.get(None) == {}
    assert len(calls) == 1                  # niet bij elk gesprek opnieuw
    assert "VW_AgendaLabelColor" in caplog.text


def test_attach_next_appointment_adds_label_color():
    conn = _FakeConn(rows=[{"Start": "x", "Caption": "", "LabelColor": 4319595}])
    patient = {"patient_id": 7}
    pl._attach_next_appointment(conn, patient, None, ["LabelColor"])
    assert "a.LabelColor" in conn.executed[0][0]
    assert patient["next_label_color"] == "#6be941"


def test_attach_next_appointment_without_label_column():
    conn = _FakeConn(rows=[{"Start": "x", "Caption": ""}])
    patient = {"patient_id": 7}
    pl._attach_next_appointment(conn, patient, None, [])
    assert "LabelColor" not in conn.executed[0][0]
    assert "next_label_color" not in patient


# --- een vast nummer mag geen gsm van iemand anders zijn -----------------------

@pytest.mark.parametrize("caller, stored", [
    ("+3291234567", "0491 23 45 67"),       # Gent 09 <-> gsm 0491
    ("055421234", "0455/42.12.34"),         # 055 <-> gsm 0455
    ("+3291234567", "04/91234567"),
    ("+3291234567", "0477 11 22 33 / 0491 23 45 67"),
])
def test_landline_does_not_match_mobile(caller, stored):
    assert not pl.field_matches(stored, pl.normalize_number(caller))


@pytest.mark.parametrize("stored", [
    "0478123456", "478123456", "+32 478 12 34 56", "0032478123456",
    "+32 (0)478 12 34 56", "0478/12.34.56", "0478.12.34.56 (mama)",
    "09 123 45 67 / 0478 12 34 56", "0478123456/091234567",
    "09 123 45 67 0478 12 34 56", "0478 12 34 56 09 123 45 67",
    "091234567 of +32478123456",
])
def test_number_notations_still_match(stored):
    assert pl.field_matches(stored, "478123456")


def test_space_before_zero_inside_number():
    assert pl.field_matches("0478 05 12 34 mama (Jan), 0499 90", "478051234")


def test_foreign_number_matches():
    nsn = pl.normalize_number("+31612345678")
    for stored in ("+31 6 12345678", "0031612345678", "0478123456 / +31612345678"):
        assert pl.field_matches(stored, nsn)
