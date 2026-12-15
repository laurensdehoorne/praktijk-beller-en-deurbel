"""Tests voor de deurbel-logica zonder echte SIP (pytest + pytest-aiohttp)."""

import asyncio

import pytest
from aiohttp import web

from datetime import datetime

from deurbel_server import (Config, ConfigError, DoorbellService, format_appointment,
                            parse_caller, parse_display_name)

TOKEN = "x" * 24
AUTH = {"Authorization": f"Bearer {TOKEN}"}


class FakeSip:
    def __init__(self, answer_ok=True):
        self.on_event = None
        self.ops = []
        self.answer_ok = answer_ok

    def start(self, on_event):
        self.on_event = on_event

    async def answer(self, call_id):
        self.ops.append(("answer", call_id))
        return self.answer_ok

    async def hangup(self, call_id):
        self.ops.append(("hangup", call_id))
        return True

    def emit(self, kind, data):
        self.on_event(kind, data)


async def _door(aiohttp_server, status=200):
    hits = []

    async def handler(request):
        hits.append(request.method)
        return web.Response(status=status, text="ok")

    app = web.Application()
    app.router.add_route("*", "/relay", handler)
    server = await aiohttp_server(app)
    return str(server.make_url("/relay")), hits


def _cfg(door_url, **kw):
    cfg = Config(sip_server="pbx", sip_user="99", sip_password="pw",
                 door_open_url=door_url, api_token=TOKEN,
                 answer_delay=0, hangup_delay=0)
    for k, v in kw.items():
        setattr(cfg, k, v)
    return cfg


async def _setup(aiohttp_client, aiohttp_server, door_status=200, **kw):
    door_url, hits = await _door(aiohttp_server, door_status)
    sip = FakeSip(**kw)
    service = DoorbellService(_cfg(door_url), sip)
    client = await aiohttp_client(service.make_app())
    return client, service, sip, hits


async def _next(ws, type_):
    while True:
        msg = await asyncio.wait_for(ws.receive_json(), timeout=2)
        if msg["type"] == type_:
            return msg


def test_parse_caller():
    assert parse_caller('"Deur:Deurbel" <sip:04@jouwpraktijk.my3cx.be>') == "04"
    assert parse_caller("sip:01@pbx;transport=udp") == "01"
    assert parse_caller("<sips:1234@host>") == "1234"
    assert parse_caller("") == ""


def test_config_validation(monkeypatch):
    for k in ("SIP_SERVER", "SIP_USER", "SIP_PASSWORD", "DOOR_OPEN_URL", "API_TOKEN"):
        monkeypatch.delenv(k, raising=False)
    with pytest.raises(ConfigError, match="SIP_SERVER"):
        Config.from_env()
    monkeypatch.setenv("SIP_SERVER", "pbx")
    monkeypatch.setenv("SIP_USER", "99")
    monkeypatch.setenv("SIP_PASSWORD", "pw")
    monkeypatch.setenv("DOOR_OPEN_URL", "http://door/relay")
    monkeypatch.setenv("API_TOKEN", "kort")
    with pytest.raises(ConfigError, match="16"):
        Config.from_env()
    monkeypatch.setenv("API_TOKEN", TOKEN)
    monkeypatch.setenv("DOORBELL_CALLERS", " 04 , 01,")
    assert Config.from_env().doorbell_callers == {"04", "01"}


async def test_auth_required(aiohttp_client, aiohttp_server):
    client, *_ = await _setup(aiohttp_client, aiohttp_server)
    assert (await client.post("/api/open")).status == 401
    bad = {"Authorization": "Bearer " + "y" * 24}
    assert (await client.post("/api/open", headers=bad)).status == 401
    assert (await client.get("/api/events")).status == 401


async def test_health_follows_registration(aiohttp_client, aiohttp_server):
    client, service, sip, _ = await _setup(aiohttp_client, aiohttp_server)
    assert (await client.get("/api/health")).status == 503
    sip.emit("registration", {"registered": True, "text": "200 OK"})
    await asyncio.sleep(0.05)
    r = await client.get("/api/health")
    assert r.status == 200
    assert (await r.json())["sip_registered"] is True


async def test_ring_open_hangup_flow(aiohttp_client, aiohttp_server):
    client, service, sip, hits = await _setup(aiohttp_client, aiohttp_server)
    ws = await client.ws_connect("/api/events", headers=AUTH)
    hello = await _next(ws, "status")
    assert hello["ringing"] is None

    sip.emit("registration", {"registered": True, "text": "200 OK"})
    assert (await _next(ws, "status"))["sip_registered"] is True

    sip.emit("ring", {"call_id": 7, "caller": "04"})
    assert (await _next(ws, "ring"))["caller"] == "04"

    r = await client.post("/api/open", headers=AUTH)
    body = await r.json()
    assert r.status == 200, body
    assert body == {"ok": True, "detail": "relais HTTP 200", "had_call": True,
                    "answered": True, "hung_up": True}
    assert sip.ops == [("answer", 7), ("hangup", 7)]
    assert hits == ["GET"]

    sip.emit("ended", {"call_id": 7, "caller": "04"})
    assert (await _next(ws, "call_ended"))["caller"] == "04"
    assert service.current is None
    await ws.close()


async def test_open_without_call_only_triggers_relay(aiohttp_client, aiohttp_server):
    client, service, sip, hits = await _setup(aiohttp_client, aiohttp_server)
    r = await client.post("/api/open", headers=AUTH)
    body = await r.json()
    assert r.status == 200 and body["had_call"] is False
    assert sip.ops == [] and hits == ["GET"]


async def test_relay_failure_still_hangs_up(aiohttp_client, aiohttp_server):
    client, service, sip, hits = await _setup(aiohttp_client, aiohttp_server, door_status=500)
    sip.emit("ring", {"call_id": 3, "caller": "01"})
    await asyncio.sleep(0.05)
    r = await client.post("/api/open", headers=AUTH)
    body = await r.json()
    assert r.status == 502 and body["ok"] is False
    assert "500" in body["detail"]
    assert sip.ops == [("answer", 3), ("hangup", 3)]


async def test_call_gone_before_answer(aiohttp_client, aiohttp_server):
    # Bezoeker haakte al in: aannemen faalt, deur gaat toch open, niet ophangen.
    client, service, sip, hits = await _setup(aiohttp_client, aiohttp_server, answer_ok=False)
    sip.emit("ring", {"call_id": 5, "caller": "04"})
    await asyncio.sleep(0.05)
    body = await (await client.post("/api/open", headers=AUTH)).json()
    assert body["ok"] is True and body["answered"] is False and body["hung_up"] is False
    assert sip.ops == [("answer", 5)] and hits == ["GET"]


async def test_relay_unreachable(aiohttp_client, aiohttp_server):
    sip = FakeSip()
    service = DoorbellService(_cfg("http://127.0.0.1:9/relay"), sip)
    client = await aiohttp_client(service.make_app())
    r = await client.post("/api/open", headers=AUTH)
    assert r.status == 502
    assert "onbereikbaar" in (await r.json())["detail"]


async def test_test_ring_reaches_clients(aiohttp_client, aiohttp_server):
    client, *_ = await _setup(aiohttp_client, aiohttp_server)
    ws = await client.ws_connect("/api/events", headers=AUTH)
    await _next(ws, "status")
    r = await client.post("/api/test-ring", headers=AUTH)
    assert (await r.json())["clients"] == 1
    msg = await _next(ws, "ring")
    assert msg["test"] is True
    await ws.close()


async def test_stale_ended_event_is_ignored(aiohttp_client, aiohttp_server):
    client, service, sip, _ = await _setup(aiohttp_client, aiohttp_server)
    sip.emit("ring", {"call_id": 1, "caller": "04"})
    sip.emit("ended", {"call_id": 99, "caller": "x"})
    await asyncio.sleep(0.05)
    assert service.current["call_id"] == 1


# --- beller (tweede SIP-account) ---------------------------------------------

async def _phone_setup(aiohttp_client, aiohttp_server, lookup=None, **cfg_kw):
    door_url, _ = await _door(aiohttp_server)
    sip = FakeSip()
    cfg = _cfg(door_url, sip2_user="98", sip2_password="pw2", **cfg_kw)
    service = DoorbellService(cfg, sip)
    service._lookup = lookup
    client = await aiohttp_client(service.make_app())
    return client, service, sip


def test_parse_display_name():
    assert parse_display_name('"Jan Peeters" <sip:0478123456@pbx>') == "Jan Peeters"
    assert parse_display_name("Jan <sip:1@pbx>") == "Jan"
    assert parse_display_name("<sip:0478123456@pbx>") == ""
    assert parse_display_name("sip:0478123456@pbx") == ""
    # 3CX: soort nummer achter de naam, en het nummer als "naam"
    assert parse_display_name('"Dehoorne, Laurens:Tel" <sip:0479@pbx>') == "Dehoorne, Laurens"
    assert parse_display_name('"0471982312:Tel" <sip:0471982312@pbx>') == ""
    assert parse_display_name('"+32 471 98 23 12" <sip:0471982312@pbx>') == ""


def test_format_appointment():
    now = datetime(2026, 12, 2, 8, 0)
    assert format_appointment(datetime(2026, 12, 9, 9, 30), "Controle", now) == \
        "wo 09/12 09:30 — Controle"
    assert format_appointment(datetime(2027, 1, 4, 14, 0), "", now) == "ma 04/01/2027 14:00"
    assert format_appointment(None) == ""


def test_config_phone_validation():
    cfg = _cfg("http://x", sip2_user="98")
    with pytest.raises(ConfigError):
        cfg.validate()                     # wachtwoord ontbreekt
    cfg = _cfg("http://x", sip2_user="99", sip2_password="p")
    with pytest.raises(ConfigError):
        cfg.validate()                     # zelfde toestel als de deurbel
    cfg = _cfg("http://x", sql_server="sql")
    with pytest.raises(ConfigError):
        cfg.validate()                     # SQL zonder login


async def test_phone_ring_without_lookup(aiohttp_client, aiohttp_server):
    client, service, sip = await _phone_setup(aiohttp_client, aiohttp_server)
    ws = await client.ws_connect("/api/events", headers=AUTH)
    status = await _next(ws, "status")
    assert status["phone_enabled"] is True and status["lookup_enabled"] is False

    sip.emit("registration", {"role": "phone", "registered": True, "text": "200 OK"})
    status = await _next(ws, "status")
    assert status["phone_registered"] is True and status["sip_registered"] is False

    sip.emit("ring", {"role": "phone", "call_id": 3, "caller": "0478123456", "name": "Jan"})
    ring = await _next(ws, "phone_ring")
    assert ring["caller"] == "0478123456" and ring["name"] == "Jan"
    assert ring["lookup"] is False

    sip.emit("ended", {"role": "phone", "call_id": 3, "caller": "0478123456"})
    ended = await _next(ws, "phone_ended")
    assert ended["id"] == ring["id"]
    assert service.phone_calls == {}
    # de deurbel-toestand bleef ongemoeid
    assert service.current is None
    await ws.close()


async def test_phone_ring_with_lookup(aiohttp_client, aiohttp_server):
    seen = []

    def lookup(number):
        seen.append(number)
        return [{"patient_id": 7, "naam": "Peeters", "voornaam": "Jan",
                 "next_start": datetime(2030, 3, 4, 9, 30), "next_caption": "Controle",
                 "next_label_color": "#6be941", "next_label": "Nog bevestigen"}]

    client, service, sip = await _phone_setup(
        aiohttp_client, aiohttp_server, lookup=lookup,
        sql_server="sql", sql_user="u", sql_password="p")
    ws = await client.ws_connect("/api/events", headers=AUTH)
    sip.emit("ring", {"role": "phone", "call_id": 5, "caller": "+32478123456", "name": ""})
    ring = await _next(ws, "phone_ring")
    assert ring["lookup"] is True
    caller = await _next(ws, "phone_caller")
    assert caller["id"] == ring["id"] and caller["error"] is None
    assert caller["matches"][0]["naam"] == "Peeters"
    assert caller["matches"][0]["next_appointment"] == "ma 04/03/2030 09:30 — Controle"
    assert caller["matches"][0]["label_color"] == "#6be941"
    assert caller["matches"][0]["label"] == "Nog bevestigen"
    assert seen == ["+32478123456"]
    await ws.close()


async def test_phone_lookup_failure_still_rings(aiohttp_client, aiohttp_server):
    def lookup(number):
        raise OSError("server weg")

    client, service, sip = await _phone_setup(
        aiohttp_client, aiohttp_server, lookup=lookup,
        sql_server="sql", sql_user="u", sql_password="p")
    ws = await client.ws_connect("/api/events", headers=AUTH)
    sip.emit("ring", {"role": "phone", "call_id": 5, "caller": "0478123456"})
    await _next(ws, "phone_ring")
    caller = await _next(ws, "phone_caller")
    assert caller["matches"] == [] and "OSError" in caller["error"]
    await ws.close()


async def test_short_numbers_not_looked_up(aiohttp_client, aiohttp_server):
    def lookup(number):
        raise AssertionError("intern toestel mag niet opgezocht worden")

    client, service, sip = await _phone_setup(
        aiohttp_client, aiohttp_server, lookup=lookup,
        sql_server="sql", sql_user="u", sql_password="p")
    ws = await client.ws_connect("/api/events", headers=AUTH)
    sip.emit("ring", {"role": "phone", "call_id": 1, "caller": "12"})
    ring = await _next(ws, "phone_ring")
    assert ring["lookup"] is False
    await ws.close()


async def test_health_needs_both_accounts(aiohttp_client, aiohttp_server):
    client, service, sip = await _phone_setup(aiohttp_client, aiohttp_server)
    sip.emit("registration", {"registered": True, "text": "200 OK"})
    await asyncio.sleep(0)
    assert (await client.get("/api/health")).status == 503
    sip.emit("registration", {"role": "phone", "registered": True, "text": "200 OK"})
    await asyncio.sleep(0)
    assert (await client.get("/api/health")).status == 200


async def test_test_ring_phone(aiohttp_client, aiohttp_server):
    client, service, sip = await _phone_setup(aiohttp_client, aiohttp_server)
    ws = await client.ws_connect("/api/events", headers=AUTH)
    r = await client.post("/api/test-ring?type=phone&number=0478123456", headers=AUTH)
    assert r.status == 200
    ring = await _next(ws, "phone_ring")
    assert ring["caller"] == "0478123456" and ring["name"] == "Testgesprek"
    await ws.close()


def test_expired_sip_command_is_skipped():
    """Een geannuleerde opdracht (timeout) mag de SIP-thread niet laten crashen."""
    import concurrent.futures
    import types

    from deurbel_server import Config, PjsipBackend

    answered = []
    backend = PjsipBackend(Config())
    backend.pj = types.SimpleNamespace(CallOpParam=types.SimpleNamespace)
    backend._calls[1] = types.SimpleNamespace(answer=answered.append)
    expired, fresh = concurrent.futures.Future(), concurrent.futures.Future()
    expired.cancel()
    backend._cmds.put(("answer", 1, expired))
    backend._cmds.put(("answer", 1, fresh))
    backend._drain_commands()
    assert fresh.result(timeout=0) is True
    assert len(answered) == 1
