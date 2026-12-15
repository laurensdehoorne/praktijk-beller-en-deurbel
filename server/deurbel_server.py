#!/usr/bin/env python3
"""
Praktijk Beller & Deurbel — SIP-server (Docker)
===============================================

Zelfstandige dienst die het SIP-werk doet dat vroeger ha-sip in Home Assistant
deed, zodat deurbel en beller-popup blijven werken als HA plat ligt.

Deurbel (toestel SIP_USER):
  1. Registreert als SIP-toestel op de telefooncentrale (3CX).
  2. Belt de deurbel (beller uit DOORBELL_CALLERS) naar dit toestel, dan
     krijgen alle verbonden Mac-apps meteen een "ring"-bericht via WebSocket.
  3. POST /api/open: neemt de lopende oproep aan (zodat de andere toestellen
     stoppen met rinkelen), schakelt het deurrelais via HTTP en hangt op —
     precies wat script.deurbel_open_praktijkdeur in HA deed.

Beller (optioneel, tweede toestel SIP2_USER):
  4. Rinkelt mee bij elk binnenkomend gesprek maar neemt nooit aan. De Macs
     krijgen "phone_ring" met het nummer, en — als DentAdmin ingesteld is —
     even later "phone_caller" met de patiënt en de volgende afspraak.
     Neemt iemand op of haakt de beller in: "phone_ended".

HTTP-API (poort HTTP_PORT, standaard 8099):
  GET  /api/health      zonder token; 200 als SIP geregistreerd is, anders 503
  GET  /api/events      WebSocket met de meldingen (Bearer-token vereist)
  POST /api/open        deur openen (+ oproep aannemen/ophangen)
  POST /api/test-ring   test-oproep naar alle Macs (geen SIP); met
                        ?type=phone&number=0478… een test-telefoongesprek
                        (inclusief DentAdmin-opzoeking)

Configuratie via omgevingsvariabelen; zie .env.example.

`python deurbel_server.py --self-test` start alleen de SIP-stack (zonder te
registreren) en stopt weer: zo controleert de image-build dat pjsua2 werkt.
"""

import asyncio
import concurrent.futures
import hmac
import logging
import os
import queue
import re
import sys
import threading
import time
from dataclasses import dataclass, field
from datetime import datetime
from zoneinfo import ZoneInfo

from aiohttp import BasicAuth, ClientSession, ClientTimeout, WSMsgType, web

log = logging.getLogger("deurbel")


# ---------------------------------------------------------------------------
# Configuratie
# ---------------------------------------------------------------------------
class ConfigError(Exception):
    pass


def _env(name: str, default: str = "") -> str:
    return os.environ.get(name, default).strip()


def _env_float(name: str, default: float) -> float:
    raw = _env(name)
    if not raw:
        return default
    try:
        return float(raw)
    except ValueError:
        raise ConfigError(f"{name} moet een getal zijn, niet {raw!r}")


def _env_int(name: str, default: int) -> int:
    raw = _env(name)
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        raise ConfigError(f"{name} moet een geheel getal zijn, niet {raw!r}")


@dataclass
class Config:
    # SIP-account (een toestel op de 3CX)
    sip_server: str = ""
    sip_user: str = ""            # toestelnummer, komt in sip:<user>@<server>
    sip_auth_id: str = ""         # 3CX "Authentication ID" (vaak ≠ toestelnummer)
    sip_password: str = ""
    sip_realm: str = "*"
    sip_port: int = 5060          # poort van de centrale
    sip_transport: str = "udp"    # udp | tcp | tls
    sip_local_port: int = 5060    # lokale SIP-poort van deze container
    sip_proxy: str = ""           # optionele outbound proxy, bv. sip:host;lr
    pj_log_level: int = 2

    # Deurbel
    doorbell_callers: frozenset = field(default_factory=lambda: frozenset({"04", "01"}))
    door_open_url: str = ""
    door_open_method: str = "GET"
    door_open_user: str = ""
    door_open_password: str = ""
    answer_delay: float = 0.8     # pauze na aannemen, vóór het relais
    hangup_delay: float = 0.5     # pauze na het relais, vóór ophangen

    # Beller: tweede SIP-account (optioneel; leeg = uit)
    sip2_user: str = ""
    sip2_auth_id: str = ""
    sip2_password: str = ""

    # DentAdmin (optioneel; leeg = geen patiënt-opzoeking)
    sql_server: str = ""
    sql_port: int = 1433
    sql_user: str = ""
    sql_password: str = ""
    sql_database: str = "DentAdmin"
    phone_column: str = ""        # kolom in vw_patient; leeg = automatisch
    timezone: str = "Europe/Brussels"

    # API
    api_token: str = ""
    http_port: int = 8099
    ha_webhook_url: str = ""      # optioneel: HA ook verwittigen

    @classmethod
    def from_env(cls) -> "Config":
        callers = _env("DOORBELL_CALLERS", "04,01")
        cfg = cls(
            sip_server=_env("SIP_SERVER"),
            sip_user=_env("SIP_USER"),
            sip_auth_id=_env("SIP_AUTH_ID"),
            sip_password=_env("SIP_PASSWORD"),
            sip_realm=_env("SIP_REALM", "*"),
            sip_port=_env_int("SIP_PORT", 5060),
            sip_transport=_env("SIP_TRANSPORT", "udp").lower(),
            sip_local_port=_env_int("SIP_LOCAL_PORT", 5060),
            sip_proxy=_env("SIP_PROXY"),
            pj_log_level=_env_int("PJSIP_LOG_LEVEL", 2),
            doorbell_callers=frozenset(c.strip() for c in callers.split(",") if c.strip()),
            door_open_url=_env("DOOR_OPEN_URL"),
            door_open_method=_env("DOOR_OPEN_METHOD", "GET").upper(),
            door_open_user=_env("DOOR_OPEN_USER"),
            door_open_password=_env("DOOR_OPEN_PASSWORD"),
            answer_delay=_env_float("ANSWER_DELAY", 0.8),
            hangup_delay=_env_float("HANGUP_DELAY", 0.5),
            api_token=_env("API_TOKEN"),
            http_port=_env_int("HTTP_PORT", 8099),
            ha_webhook_url=_env("HA_WEBHOOK_URL"),
            sip2_user=_env("SIP2_USER"),
            sip2_auth_id=_env("SIP2_AUTH_ID"),
            sip2_password=_env("SIP2_PASSWORD"),
            sql_server=_env("DENTADMIN_SQL_SERVER"),
            sql_port=_env_int("DENTADMIN_SQL_PORT", 1433),
            sql_user=_env("DENTADMIN_SQL_USER"),
            sql_password=_env("DENTADMIN_SQL_PASSWORD"),
            sql_database=_env("DENTADMIN_SQL_DATABASE", "DentAdmin"),
            phone_column=_env("DENTADMIN_PHONE_COLUMN"),
            timezone=_env("TZ", "Europe/Brussels"),
        )
        cfg.validate()
        return cfg

    def validate(self) -> None:
        missing = [name for name, value in (
            ("SIP_SERVER", self.sip_server),
            ("SIP_USER", self.sip_user),
            ("SIP_PASSWORD", self.sip_password),
            ("DOOR_OPEN_URL", self.door_open_url),
            ("API_TOKEN", self.api_token),
        ) if not value]
        if missing:
            raise ConfigError("ontbrekende instellingen: " + ", ".join(missing))
        if len(self.api_token) < 16:
            # Dit token opent de voordeur: geen "1234".
            raise ConfigError("API_TOKEN moet minstens 16 tekens lang zijn")
        if self.sip_transport not in ("udp", "tcp", "tls"):
            raise ConfigError("SIP_TRANSPORT moet udp, tcp of tls zijn")
        if not self.doorbell_callers:
            raise ConfigError("DOORBELL_CALLERS is leeg")
        if self.sip2_user and not self.sip2_password:
            raise ConfigError("SIP2_USER is ingevuld maar SIP2_PASSWORD niet")
        if self.sip2_user == self.sip_user:
            raise ConfigError("SIP2_USER moet een ander toestel zijn dan SIP_USER")
        if self.sql_server and not (self.sql_user and self.sql_password):
            raise ConfigError("DENTADMIN_SQL_SERVER vereist ook "
                              "DENTADMIN_SQL_USER en DENTADMIN_SQL_PASSWORD")
        try:
            ZoneInfo(self.timezone)
        except Exception:
            raise ConfigError(f"onbekende tijdzone TZ={self.timezone!r}")

    @property
    def phone_enabled(self) -> bool:
        return bool(self.sip2_user)

    @property
    def lookup_enabled(self) -> bool:
        return bool(self.sql_server)

    def sql_config(self) -> dict:
        return {"server": self.sql_server, "port": self.sql_port,
                "user": self.sql_user, "password": self.sql_password,
                "database": self.sql_database}


_CALLER_RE = re.compile(r"sips?:([^@>;:]+)@", re.IGNORECASE)


def parse_caller(remote_uri: str) -> str:
    """'"Deur:Deurbel" <sip:04@jouwpraktijk.my3cx.be>' -> '04'."""
    m = _CALLER_RE.search(remote_uri or "")
    return m.group(1) if m else ""


_DISPLAY_RE = re.compile(r'^\s*"?([^"<]*?)"?\s*<')
_NUMBER_TYPE_RE = re.compile(r":[A-Za-z][\w ]*$")


def parse_display_name(remote_uri: str) -> str:
    """'"Jan Peeters" <sip:0478…@pbx>' -> 'Jan Peeters' (leeg als er geen is)."""
    m = _DISPLAY_RE.match(remote_uri or "")
    if not m:
        return ""
    # De 3CX plakt het soort nummer achter de naam: "Peeters, Jan:Tel", "0478…:Mobile".
    name = _NUMBER_TYPE_RE.sub("", m.group(1)).strip()
    # Kent de 3CX de beller niet, dan is de "naam" gewoon het nummer: niets aan.
    if re.fullmatch(r"[+\d\s./()-]*", name):
        return ""
    return name


_NL_DAYS = ["ma", "di", "wo", "do", "vr", "za", "zo"]


def format_appointment(start, caption: str = "", now: datetime = None) -> str:
    """'wo 02/07 09:30 — Controle' (jaar erbij als het een ander jaar is)."""
    if not start:
        return ""
    now = now or datetime.now()
    datum = start.strftime("%d/%m") if start.year == now.year else start.strftime("%d/%m/%Y")
    text = f"{_NL_DAYS[start.weekday()]} {datum} {start.strftime('%H:%M')}"
    return text + (f" — {caption}" if caption else "")


# ---------------------------------------------------------------------------
# SIP-laag (pjsua2) — draait volledig in één eigen thread
# ---------------------------------------------------------------------------
class PjsipBackend:
    """Alle pjsua2-aanroepen gebeuren in één thread (pjsua2 is niet
    thread-safe vanuit Python). De asyncio-kant stuurt opdrachten via een
    queue en krijgt gebeurtenissen terug via on_event(kind, data), dat in
    deze SIP-thread wordt aangeroepen.

    Crasht de SIP-thread, dan stopt het hele proces zodat Docker
    (restart: unless-stopped) de container opnieuw start.
    """

    def __init__(self, cfg: Config):
        self.cfg = cfg
        self._cmds: "queue.Queue" = queue.Queue()
        self._on_event = None
        self._calls = {}        # call_id -> Call-object (referentie houden!)
        self._dead = []         # afgelopen calls, opruimen in de volgende lus
        self._thread = None

    # -- publieke kant (asyncio) ---------------------------------------------
    def start(self, on_event) -> None:
        self._on_event = on_event
        self._thread = threading.Thread(target=self._run_guarded, name="sip", daemon=True)
        self._thread.start()

    async def answer(self, call_id: int) -> bool:
        return await self._submit("answer", call_id)

    async def hangup(self, call_id: int) -> bool:
        return await self._submit("hangup", call_id)

    async def _submit(self, op: str, call_id: int) -> bool:
        fut: concurrent.futures.Future = concurrent.futures.Future()
        self._cmds.put((op, call_id, fut))
        try:
            return await asyncio.wait_for(asyncio.wrap_future(fut), timeout=5)
        except asyncio.TimeoutError:
            log.error("SIP-opdracht %s(%s) kreeg geen antwoord", op, call_id)
            return False

    # -- SIP-thread ----------------------------------------------------------
    def _emit(self, kind: str, data: dict) -> None:
        try:
            self._on_event(kind, data)
        except Exception:
            log.exception("fout bij doorgeven van %s", kind)

    def _run_guarded(self) -> None:
        try:
            self._run()
        except BaseException:
            log.exception("SIP-thread gecrasht — proces stopt zodat Docker herstart")
            logging.shutdown()
            os._exit(1)

    def _run(self) -> None:
        import pjsua2 as pj

        self.pj = pj
        cfg = self.cfg
        ep = create_endpoint(pj, cfg.pj_log_level, cfg.sip_local_port, cfg.sip_transport)
        Account, _ = _make_classes(pj, self)

        registrar = f"sip:{cfg.sip_server}:{cfg.sip_port}"
        if cfg.sip_transport != "udp":
            registrar += f";transport={cfg.sip_transport}"

        def account(role, user, auth_id, password):
            acfg = pj.AccountConfig()
            acfg.idUri = f"sip:{user}@{cfg.sip_server}"
            acfg.regConfig.registrarUri = registrar
            acfg.regConfig.retryIntervalSec = 30
            acfg.sipConfig.authCreds.append(pj.AuthCredInfo(
                "digest", cfg.sip_realm, auth_id or user, 0, password,
            ))
            if cfg.sip_proxy:
                acfg.sipConfig.proxies.append(cfg.sip_proxy)
            acc = Account(role)
            acc.create(acfg)
            log.info("SIP: %s registreert als %s via %s", role, acfg.idUri, registrar)
            return acc

        self._ep = ep   # referenties houden
        self._accounts = [account("door", cfg.sip_user, cfg.sip_auth_id, cfg.sip_password)]
        if cfg.phone_enabled:
            self._accounts.append(
                account("phone", cfg.sip2_user, cfg.sip2_auth_id, cfg.sip2_password))

        while True:
            ep.libHandleEvents(20)
            self._drain_commands()
            # Afgelopen calls pas hier loslaten, niet in hun eigen callback.
            if self._dead:
                for call_id in self._dead:
                    self._calls.pop(call_id, None)
                self._dead.clear()

    def _drain_commands(self) -> None:
        pj = self.pj
        while True:
            try:
                op, call_id, fut = self._cmds.get_nowait()
            except queue.Empty:
                return
            # Na 5 s geeft _submit het op en annuleert de future. Zo'n verlopen
            # opdracht niet meer uitvoeren; set_result zou hier ook een fout
            # geven die de SIP-thread (en dus de server) doet stoppen.
            if not fut.set_running_or_notify_cancel():
                continue
            call = self._calls.get(call_id)
            if call is None:
                fut.set_result(False)
                continue
            try:
                prm = pj.CallOpParam()
                if op == "answer":
                    prm.statusCode = 200
                    call.answer(prm)
                else:
                    prm.statusCode = 603   # enkel gebruikt als nog niet aangenomen
                    call.hangup(prm)
                fut.set_result(True)
            except Exception as e:   # pj.Error
                log.warning("SIP %s(%s) mislukt: %s", op, call_id, _pj_error(e))
                fut.set_result(False)


def _pj_error(e) -> str:
    try:
        return e.info()
    except Exception:
        return str(e)


def create_endpoint(pj, log_level: int, local_port: int, transport: str):
    """Maak en start een pjsua2-Endpoint zonder geluidskaart."""
    ep = pj.Endpoint()
    ep.libCreate()
    ep_cfg = pj.EpConfig()
    ep_cfg.uaConfig.threadCnt = 0          # events verwerken we zelf in onze lus
    ep_cfg.uaConfig.mainThreadOnly = False
    ep_cfg.uaConfig.userAgent = "praktijk-deurbel"
    ep_cfg.logConfig.level = log_level
    ep_cfg.logConfig.consoleLevel = log_level
    ep.libInit(ep_cfg)
    tp = pj.TransportConfig()
    tp.port = local_port
    ttype = {
        "udp": pj.PJSIP_TRANSPORT_UDP,
        "tcp": pj.PJSIP_TRANSPORT_TCP,
        "tls": pj.PJSIP_TRANSPORT_TLS,
    }[transport]
    ep.transportCreate(ttype, tp)
    ep.libStart()
    ep.audDevManager().setNullDev()        # geen audio-hardware in de container
    return ep


def _make_classes(pj, backend: PjsipBackend):
    """pjsua2-subklassen; pas te definiëren nadat pjsua2 geïmporteerd is."""

    class Call(pj.Call):
        def __init__(self, acc, call_id, role):
            super().__init__(acc, call_id)
            self.caller = ""
            self.role = role     # door | phone | ignored

        def onCallState(self, prm):
            ci = self.getInfo()
            log.info("SIP: %s-oproep %s van %s: %s", self.role, ci.id, self.caller,
                     ci.stateText)
            if ci.state == pj.PJSIP_INV_STATE_DISCONNECTED:
                backend._dead.append(ci.id)
                if self.role != "ignored":
                    backend._emit("ended", {"call_id": ci.id, "caller": self.caller,
                                            "role": self.role})

        def onCallMediaState(self, prm):
            pass   # geen audio nodig: we nemen enkel aan om het rinkelen te stoppen

    class Account(pj.Account):
        def __init__(self, role):
            super().__init__()
            self.role = role     # door | phone

        def onRegState(self, prm):
            ai = self.getInfo()
            ok = bool(ai.regIsActive)
            log.info("SIP: registratie %s %s (%s %s)", self.role,
                     "actief" if ok else "NIET actief", ai.regStatus, ai.regStatusText)
            backend._emit("registration", {
                "role": self.role,
                "registered": ok,
                "text": f"{ai.regStatus} {ai.regStatusText}".strip(),
            })

        def onIncomingCall(self, prm):
            if self.role == "phone":
                return self._incoming_phone(prm)
            call = Call(self, prm.callId, "door")
            ci = call.getInfo()
            caller = parse_caller(ci.remoteUri)
            call.caller = caller
            backend._calls[ci.id] = call
            op = pj.CallOpParam()
            if caller in backend.cfg.doorbell_callers:
                log.info("SIP: deurbel! oproep %s van %s (%s)", ci.id, caller, ci.remoteUri)
                op.statusCode = 180   # Ringing; aannemen gebeurt pas bij "open"
                call.answer(op)
                backend._emit("ring", {"call_id": ci.id, "caller": caller})
            else:
                log.info("SIP: oproep van onbekende beller %r geweigerd", ci.remoteUri)
                op.statusCode = 486   # Busy Here
                call.hangup(op)

        def _incoming_phone(self, prm):
            # Beller-toestel: rinkelt mee maar neemt NOOIT aan. Neemt iemand
            # anders op of haakt de beller in, dan stuurt de 3CX een CANCEL
            # en volgt DISCONNECTED -> "ended".
            call = Call(self, prm.callId, "phone")
            ci = call.getInfo()
            caller = parse_caller(ci.remoteUri)
            call.caller = caller
            backend._calls[ci.id] = call
            op = pj.CallOpParam()
            op.statusCode = 180
            call.answer(op)
            if caller in backend.cfg.doorbell_callers:
                call.role = "ignored"   # de deurbel heeft een eigen popup
                return
            log.info("SIP: telefoon! oproep %s van %s", ci.id, ci.remoteUri)
            backend._emit("ring", {"call_id": ci.id, "caller": caller, "role": "phone",
                                   "name": parse_display_name(ci.remoteUri)})

    return Account, Call


def patient_lookup_possible(caller: str) -> bool:
    """Interne toestellen en anonieme bellers niet opzoeken (te kort)."""
    return sum(ch.isdigit() for ch in caller or "") >= 6


# ---------------------------------------------------------------------------
# Deurbel-logica + HTTP/WebSocket-API
# ---------------------------------------------------------------------------
class DoorbellService:
    def __init__(self, cfg: Config, sip):
        self.cfg = cfg
        self.sip = sip
        self.clients: set = set()
        self.current = None            # lopende deurbel-oproep: {call_id, caller, since}
        self.sip_registered = False
        self.sip_status = "nog niet geregistreerd"
        self.phone_registered = False
        self.phone_status = "nog niet geregistreerd" if cfg.phone_enabled else "uit"
        self.phone_calls: dict = {}    # call_id -> {id, caller, name, since}
        self._phone_seq = 0
        self._lookup = None            # vervangbaar in tests
        self._open_lock = asyncio.Lock()
        self._tasks: set = set()
        self._http: ClientSession = None

    # -- levenscyclus --------------------------------------------------------
    async def startup(self, app=None) -> None:
        self._http = ClientSession(timeout=ClientTimeout(total=5))
        loop = asyncio.get_running_loop()
        self.sip.start(lambda kind, data: loop.call_soon_threadsafe(self.on_sip_event, kind, data))

    async def cleanup(self, app=None) -> None:
        for ws in list(self.clients):
            await ws.close()
        if self._http:
            await self._http.close()

    def _spawn(self, coro) -> None:
        task = asyncio.ensure_future(coro)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    # -- SIP-gebeurtenissen (in de event loop) -------------------------------
    def on_sip_event(self, kind: str, data: dict) -> None:
        role = data.get("role", "door")
        if kind == "registration" and role == "phone":
            changed = data["registered"] != self.phone_registered
            self.phone_registered = data["registered"]
            self.phone_status = data["text"]
            if changed:
                self._spawn(self.broadcast(self.status_message()))
        elif kind == "registration":
            changed = data["registered"] != self.sip_registered
            self.sip_registered = data["registered"]
            self.sip_status = data["text"]
            if changed:
                self._spawn(self.broadcast(self.status_message()))
        elif kind == "ring" and role == "phone":
            self.phone_ring(data["call_id"], data["caller"], data.get("name", ""))
        elif kind == "ended" and role == "phone":
            info = self.phone_calls.pop(data["call_id"], None)
            if info:
                self._spawn(self.broadcast({"type": "phone_ended", "id": info["id"],
                                            "caller": info["caller"]}))
        elif kind == "ring":
            self.current = {"call_id": data["call_id"], "caller": data["caller"],
                            "since": time.time()}
            self._spawn(self.broadcast({"type": "ring", "caller": data["caller"]}))
            self._spawn(self.notify_ha("ring", data["caller"]))
        elif kind == "ended":
            if self.current and self.current["call_id"] == data["call_id"]:
                self.current = None
                self._spawn(self.broadcast({"type": "call_ended", "caller": data["caller"]}))
                self._spawn(self.notify_ha("call_ended", data["caller"]))

    def status_message(self) -> dict:
        return {
            "type": "status",
            "sip_registered": self.sip_registered,
            "sip_status": self.sip_status,
            "ringing": self.current["caller"] if self.current else None,
            "phone_enabled": self.cfg.phone_enabled,
            "phone_registered": self.phone_registered,
            "phone_status": self.phone_status,
            "lookup_enabled": self.cfg.lookup_enabled,
        }

    @property
    def healthy(self) -> bool:
        return self.sip_registered and (self.phone_registered or not self.cfg.phone_enabled)

    # -- telefoon (beller) ---------------------------------------------------
    def phone_ring(self, call_id, caller: str, name: str = "") -> int:
        """Meld een binnenkomend gesprek en zoek daarna de patiënt op. De
        popup verschijnt meteen met het nummer; de naam volgt als de
        opzoeking klaar is (die mag de melding nooit ophouden)."""
        self._phone_seq += 1
        ring_id = self._phone_seq
        if call_id is not None:
            self.phone_calls[call_id] = {"id": ring_id, "caller": caller, "name": name,
                                         "since": time.time()}
        lookup = self.cfg.lookup_enabled and patient_lookup_possible(caller)
        self._spawn(self.broadcast({"type": "phone_ring", "id": ring_id, "caller": caller,
                                    "name": name, "lookup": lookup}))
        if lookup:
            self._spawn(self._lookup_and_broadcast(ring_id, caller))
        return ring_id

    async def _lookup_and_broadcast(self, ring_id: int, caller: str) -> None:
        msg = {"type": "phone_caller", "id": ring_id, "caller": caller,
               "matches": [], "error": None}
        try:
            matches = await asyncio.wait_for(
                asyncio.get_running_loop().run_in_executor(None, self._run_lookup, caller),
                timeout=25)
            now = datetime.now(ZoneInfo(self.cfg.timezone)).replace(tzinfo=None)
            msg["matches"] = [{
                "patient_id": m.get("patient_id"),
                "naam": m.get("naam", ""),
                "voornaam": m.get("voornaam", ""),
                "next_appointment": format_appointment(
                    m.get("next_start"), m.get("next_caption", ""), now),
                # agendalabel van die afspraak: kleur '#rrggbb' + naam, of leeg
                "label_color": m.get("next_label_color", ""),
                "label": m.get("next_label", ""),
            } for m in matches]
        except asyncio.TimeoutError:
            msg["error"] = "DentAdmin antwoordt niet"
        except Exception as e:
            log.warning("opzoeking mislukt: %s", e)
            # pymssql.OperationalError = verbinden/inloggen mislukt
            msg["error"] = ("DentAdmin onbereikbaar" if e.__class__.__name__ == "OperationalError"
                            else f"DentAdmin-fout: {e.__class__.__name__}")
        log.info("opzoeking gesprek %s: %d treffer(s)%s", ring_id, len(msg["matches"]),
                 f", fout: {msg['error']}" if msg["error"] else "")
        await self.broadcast(msg)

    def _run_lookup(self, caller: str) -> list:
        if self._lookup:
            return self._lookup(caller)
        import patient_lookup
        return patient_lookup.lookup(self.cfg.sql_config(), caller,
                                     phone_column=self.cfg.phone_column,
                                     tz=ZoneInfo(self.cfg.timezone))

    async def broadcast(self, msg: dict) -> None:
        # Geen patiëntgegevens in de log: enkel type en aantal treffers.
        shown = ({k: v for k, v in msg.items() if k != "matches"}
                 | {"matches": len(msg["matches"])}) if "matches" in msg else msg
        log.info("→ %d Mac(s): %s", len(self.clients), shown)
        for ws in list(self.clients):
            try:
                await ws.send_json(msg)
            except Exception as e:
                log.warning("melding naar client mislukt: %s", e)
                self.clients.discard(ws)

    async def notify_ha(self, event: str, caller: str) -> None:
        if not self.cfg.ha_webhook_url:
            return
        try:
            async with self._http.post(self.cfg.ha_webhook_url,
                                       json={"event": event, "caller": caller}) as r:
                if r.status >= 400:
                    log.warning("HA-webhook gaf HTTP %s", r.status)
        except Exception as e:
            # HA is optioneel: een fout hier mag de deurbel nooit hinderen.
            log.warning("HA-webhook mislukt: %s", e)

    # -- deur openen ---------------------------------------------------------
    async def open_door(self) -> dict:
        async with self._open_lock:
            call = self.current
            answered = hung_up = False
            if call:
                # Aannemen zodat de andere toestellen stoppen met rinkelen.
                answered = await self.sip.answer(call["call_id"])
                if answered:
                    await asyncio.sleep(self.cfg.answer_delay)
            ok, detail = await self.trigger_relay()
            if answered:
                # Altijd ophangen, ook als het relais faalde: anders blijft de
                # (stille) verbinding open tot de maximale gespreksduur.
                await asyncio.sleep(self.cfg.hangup_delay)
                hung_up = await self.sip.hangup(call["call_id"])
            result = {"ok": ok, "detail": detail, "had_call": bool(call),
                      "answered": answered, "hung_up": hung_up}
            log.info("deur openen: %s", result)
            return result

    async def trigger_relay(self):
        cfg = self.cfg
        auth = (BasicAuth(cfg.door_open_user, cfg.door_open_password)
                if cfg.door_open_user else None)
        try:
            async with self._http.request(cfg.door_open_method, cfg.door_open_url,
                                          auth=auth) as r:
                await r.read()
                if r.status < 400:
                    return True, f"relais HTTP {r.status}"
                return False, f"relais gaf HTTP {r.status}"
        except Exception as e:
            return False, f"relais onbereikbaar: {e.__class__.__name__}: {e}"

    # -- HTTP-handlers -------------------------------------------------------
    def _authorized(self, request: web.Request) -> bool:
        header = request.headers.get("Authorization", "")
        token = header[7:] if header.startswith("Bearer ") else ""
        return bool(token) and hmac.compare_digest(token.encode(), self.cfg.api_token.encode())

    async def handle_health(self, request: web.Request) -> web.Response:
        body = self.status_message()
        body.update(ok=self.healthy, clients=len(self.clients))
        body.pop("type")
        return web.json_response(body, status=200 if self.healthy else 503)

    async def handle_events(self, request: web.Request):
        if not self._authorized(request):
            raise web.HTTPUnauthorized()
        ws = web.WebSocketResponse(heartbeat=20)
        await ws.prepare(request)
        self.clients.add(ws)
        log.info("Mac verbonden: %s (%d totaal)", request.remote, len(self.clients))
        try:
            await ws.send_json(self.status_message())
            async for msg in ws:
                if msg.type == WSMsgType.ERROR:
                    break
        finally:
            self.clients.discard(ws)
            log.info("Mac weg: %s (%d totaal)", request.remote, len(self.clients))
        return ws

    async def handle_open(self, request: web.Request) -> web.Response:
        if not self._authorized(request):
            raise web.HTTPUnauthorized()
        result = await self.open_door()
        return web.json_response(result, status=200 if result["ok"] else 502)

    async def handle_test_ring(self, request: web.Request) -> web.Response:
        if not self._authorized(request):
            raise web.HTTPUnauthorized()
        if request.query.get("type") == "phone":
            number = request.query.get("number", "").strip() or "0470000000"
            ring_id = self.phone_ring(None, number, "Testgesprek")
            asyncio.get_running_loop().call_later(
                20, lambda: self._spawn(self.broadcast(
                    {"type": "phone_ended", "id": ring_id, "caller": number})))
            return web.json_response({"ok": True, "clients": len(self.clients),
                                      "id": ring_id})
        await self.broadcast({"type": "ring", "caller": "test", "test": True})
        return web.json_response({"ok": True, "clients": len(self.clients)})

    def make_app(self) -> web.Application:
        app = web.Application()
        app.on_startup.append(self.startup)
        app.on_cleanup.append(self.cleanup)
        app.router.add_get("/api/health", self.handle_health)
        app.router.add_get("/api/events", self.handle_events)
        app.router.add_post("/api/open", self.handle_open)
        app.router.add_post("/api/test-ring", self.handle_test_ring)
        return app


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def self_test() -> int:
    """Start de SIP-stack zonder account en stop hem weer (voor de build)."""
    import pjsua2 as pj

    ep = create_endpoint(pj, 3, 0, "udp")
    print("pjsua2", ep.libVersion().full, "OK")
    ep.libDestroy()
    print("parse_caller:", parse_caller('"Deur:Deurbel" <sip:04@jouwpraktijk.my3cx.be>'))
    import patient_lookup  # noqa: F401
    import pymssql
    print("pymssql", pymssql.__version__, "OK;", "tijdzone", ZoneInfo("Europe/Brussels"))
    return 0


def main() -> int:
    logging.basicConfig(
        level=logging.INFO, stream=sys.stdout,
        format="%(asctime)s %(levelname)s %(message)s",
    )
    if "--self-test" in sys.argv:
        return self_test()
    try:
        cfg = Config.from_env()
    except ConfigError as e:
        log.error("configuratiefout: %s", e)
        return 2
    service = DoorbellService(cfg, PjsipBackend(cfg))
    log.info("Server start op poort %s (deurbel-bellers: %s; beller: %s; DentAdmin: %s)",
             cfg.http_port, ", ".join(sorted(cfg.doorbell_callers)),
             f"toestel {cfg.sip2_user}" if cfg.phone_enabled else "uit",
             cfg.sql_server if cfg.lookup_enabled else "uit")
    web.run_app(service.make_app(), port=cfg.http_port, print=None)
    return 0


if __name__ == "__main__":
    sys.exit(main())
