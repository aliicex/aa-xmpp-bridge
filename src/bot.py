import asyncio
import hmac
import logging
import math
import os
import re
import signal
import sqlite3
import sys
import time
from dataclasses import dataclass

import aiohttp
import phonenumbers
from aiohttp import web
from dotenv import load_dotenv
from phonenumbers import NumberParseException, PhoneNumberFormat
from slixmpp.componentxmpp import ComponentXMPP
from slixmpp.jid import JID

# Load secrets if running manually outside systemd (systemd loads EnvironmentFile automatically)
load_dotenv('/etc/aa-xmpp-bridge/secrets.env')

COMPONENT_HOST = os.getenv('COMPONENT_HOST', '127.0.0.1').strip()
COMPONENT_PORT = int(os.getenv('COMPONENT_PORT', '5347').strip())
SIP_DOMAIN = os.getenv('SIP_DOMAIN', '').strip().lower()
SMS_COMPONENT_SECRET = os.getenv('SMS_COMPONENT_SECRET', '').strip()
WEBHOOK_TOKEN = os.getenv('WEBHOOK_TOKEN', '').strip()
TARGET_USER_JID = os.getenv("TARGET_USER_JID", "").strip()
DEFAULT_LINE_ALIAS = os.getenv("DEFAULT_LINE", "").strip().lower()
AA_API_URL = "https://sms.aa.net.uk/sms.cgi"

CONFIRM_TIMEOUT_SECONDS = 60      # 60 seconds to confirm outbound SMS
MAX_SMS_PARTS = 4                 # Hard cap per outbound SMS
MAX_SMS_PER_HOUR = 30             # Hourly outbound rate limit
COST_PER_PART_PENCE = 3.6         # AAISP standard UK outbound SMS tariff
RATE_DB_PATH = os.getenv(
    "RATE_DB_PATH",
    "/var/lib/sms-xmpp-bridge/rate-limit.sqlite3",
)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s"
)
logger = logging.getLogger("SMSBridge")

# Valid line alias: 1-20 lowercase alphanumeric characters or hyphens (starting with alphanumeric)
LINE_ALIAS_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,19}$")

# Standard GSM-7 basic + extended character sets (avoids costly UCS-2 Unicode encoding)
GSM7_BASIC = set(
    "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\x1bÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?"
    "¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
)
GSM7_EXTENDED = set("^{}\\[~]|€")

SMART_PUNCTUATION_MAP = str.maketrans({
    "\u2018": "'",    # ‘
    "\u2019": "'",    # ’
    "\u201c": '"',    # “
    "\u201d": '"',    # ”
    "\u2013": "-",    # – (en dash)
    "\u2014": "-",    # — (em dash)
    "\u2026": "...",  # … (ellipsis)
    "\u00a0": " ",    # non-breaking space
})


@dataclass(frozen=True)
class AALine:
    alias: str
    number: str
    username: str
    password: str
    originator: str = ""

    @property
    def component_domain(self) -> str:
        return f"sms-{self.alias}.{SIP_DOMAIN}"

    @property
    def display_label(self) -> str:
        return f"{self.alias} ({self.number})"


@dataclass
class PendingSMS:
    line: AALine
    number: str
    text: str
    parts: int
    is_unicode: bool
    created_at: float
    timer_task: asyncio.Task | None = None


LINES_BY_ALIAS: dict[str, AALine] = {}
LINES_BY_NUMBER: dict[str, AALine] = {}
DEFAULT_LINE: AALine | None = None


def normalise_smart_punctuation(text: str) -> str:
    """Replaces mobile-keyboard curly quotes/dashes with GSM-7 equivalents."""
    return text.translate(SMART_PUNCTUATION_MAP)


def calculate_sms_parts(text: str) -> tuple[int, bool]:
    """
    Calculate SMS segment count and whether Unicode (UCS-2) encoding is triggered.

    GSM-7: 160 units for one part, 153 units per part for multipart.
    GSM-7 extended characters count as 2 units.
    UCS-2: 70 units for one part, 67 units per part for multipart.
    """
    gsm_units = 0
    is_unicode = False

    for ch in text:
        if ch in GSM7_BASIC:
            gsm_units += 1
        elif ch in GSM7_EXTENDED:
            gsm_units += 2
        else:
            is_unicode = True
            break

    if is_unicode:
        unicode_units = len(text.encode("utf-16-be")) // 2
        if unicode_units <= 70:
            return 1, True
        return math.ceil(unicode_units / 67), True

    if gsm_units <= 160:
        return 1, False
    return math.ceil(gsm_units / 153), False


def strip_number_chars(raw_number: str) -> str:
    return re.sub(r"[\s\-()]", "", raw_number).strip()


def normalise_uk_any_number(raw_number: str) -> str:
    """normalises any UK number (01/02/03/07/08) to +44... for inbound line matching."""
    cleaned = strip_number_chars(raw_number)
    if cleaned.startswith("0044"):
        return "+44" + cleaned[4:]
    if cleaned.startswith("+44"):
        return cleaned
    if cleaned.startswith("0") and len(cleaned) >= 10:
        return "+44" + cleaned[1:]
    if cleaned.startswith("7") and len(cleaned) == 10:
        return "+44" + cleaned
    return cleaned


def normalise_uk_number(raw_number: str) -> tuple[str | None, str | None]:
    """
    Normalises valid UK numbers (geographic, mobile, 03, 080, 084, 087) to E.164 (+44...).
    Blocks non-UK numbers and 09 premium-rate numbers.
    Returns (normalised_e164_number, error_message).
    """
    cleaned = strip_number_chars(raw_number)

    if cleaned.startswith("+") and not cleaned.startswith("+44"):
        return None, "Only UK numbers supported."
    if cleaned.startswith("00") and not cleaned.startswith("0044"):
        return None, "Only UK numbers supported."

    try:
        parsed = phonenumbers.parse(cleaned, "GB")
    except NumberParseException:
        return None, f"Invalid UK number '{cleaned}'."

    if parsed.country_code != 44:
        return None, "Only UK numbers supported."

    if not phonenumbers.is_possible_number(parsed):
        return None, f"Invalid UK number '{cleaned}'."

    national_num = str(parsed.national_number)

    if national_num.startswith("9"):
        return None, f"Premium-rate numbers are not supported ('{cleaned}')."

    if national_num.startswith("2") and not national_num.startswith(
        ("20", "23", "24", "28", "29")
    ):
        return None, f"Invalid UK number '{cleaned}'."
    if len(national_num) != 10 and not national_num.startswith(("1", "800", "808")):
        return None, f"Invalid UK number '{cleaned}'."

    normalised = phonenumbers.format_number(parsed, PhoneNumberFormat.E164)
    return normalised, None

def validate_config():
    global DEFAULT_LINE

    missing = [
        name for name, val in [
            ("COMPONENT_HOST", COMPONENT_HOST),
            ("SIP_DOMAIN", SIP_DOMAIN),
            ("SMS_COMPONENT_SECRET", SMS_COMPONENT_SECRET),
            ("WEBHOOK_TOKEN", WEBHOOK_TOKEN),
            ("TARGET_USER_JID", TARGET_USER_JID),
        ]
        if not val
    ]
    if missing:
        logger.error(f"Missing required environment variables in secrets.env: {', '.join(missing)}")
        sys.exit(1)

    if "/" in TARGET_USER_JID or "@" not in TARGET_USER_JID:
        logger.error("TARGET_USER_JID must be a bare account JID, such as user@example.org")
        sys.exit(1)

    # Discover numbered AA_LINE_<N>_* entries sorted numerically (1, 2, 3...)
    line_indices = sorted({
        int(match.group(1))
        for key in os.environ
        if (match := re.match(r"^AA_LINE_(\d+)_(?:ALIAS|USER|PASSWORD|NUMBER|USERNAME)$", key))
    })

    reserved_words = {"help", "status", "lines", "message", "y", "yes", "n", "no", "cancel"}

    for idx in line_indices:
        prefix = f"AA_LINE_{idx}_"
        alias = os.getenv(f"{prefix}ALIAS", "").strip().lower()
        shared_user = os.getenv(f"{prefix}USER", "").strip()
        raw_num = os.getenv(f"{prefix}NUMBER", "").strip() or shared_user
        username = os.getenv(f"{prefix}USERNAME", "").strip() or shared_user
        password = os.getenv(f"{prefix}PASSWORD", "").strip()
        originator = os.getenv(f"{prefix}ORIGINATOR", "").strip()

        if not alias or not LINE_ALIAS_RE.match(alias) or alias in reserved_words:
            logger.error(f"{prefix}ALIAS has invalid or reserved value '{alias}'")
            sys.exit(1)
        if not raw_num or not username or not password:
            logger.error(f"{prefix}* ('{alias}') must define USER and PASSWORD")
            sys.exit(1)

        norm_num = normalise_uk_any_number(raw_num)
        if alias in LINES_BY_ALIAS:
            logger.error(f"Duplicate line alias '{alias}' in {prefix}ALIAS")
            sys.exit(1)
        if norm_num in LINES_BY_NUMBER:
            logger.error(f"Duplicate phone number '{norm_num}' in {prefix}USER")
            sys.exit(1)

        line = AALine(
            alias=alias,
            number=norm_num,
            username=username,
            password=password,
            originator=originator,
        )
        LINES_BY_ALIAS[alias] = line
        LINES_BY_NUMBER[norm_num] = line

    if not LINES_BY_ALIAS:
        logger.error("No AAISP lines configured. Define AA_LINE_1_* variables in secrets.env.")
        sys.exit(1)

    if DEFAULT_LINE_ALIAS:
        if DEFAULT_LINE_ALIAS not in LINES_BY_ALIAS:
            logger.error(f"DEFAULT_LINE '{DEFAULT_LINE_ALIAS}' not found in configured line aliases")
            sys.exit(1)
        DEFAULT_LINE = LINES_BY_ALIAS[DEFAULT_LINE_ALIAS]
    else:
        DEFAULT_LINE = next(iter(LINES_BY_ALIAS.values()))

    logger.info(
        f"Loaded {len(LINES_BY_ALIAS)} AAISP line(s): {', '.join(LINES_BY_ALIAS.keys())} "
        f"(default: {DEFAULT_LINE.alias})"
    )


def init_rate_db() -> None:
    db_dir = os.path.dirname(RATE_DB_PATH)
    if db_dir:
        os.makedirs(db_dir, exist_ok=True)

    with sqlite3.connect(RATE_DB_PATH, timeout=5) as conn:
        conn.execute("""
            CREATE TABLE IF NOT EXISTS sms_rate_slots (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                reserved_at REAL NOT NULL
            )
        """)


def reserve_hourly_slot() -> int | None:
    now = time.time()
    cutoff = now - 3600

    with sqlite3.connect(RATE_DB_PATH, timeout=5) as conn:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute(
            "DELETE FROM sms_rate_slots WHERE reserved_at <= ?",
            (cutoff,),
        )

        row = conn.execute(
            "SELECT COUNT(*) FROM sms_rate_slots"
        ).fetchone()
        count = row[0] if row else 0

        if count >= MAX_SMS_PER_HOUR:
            return None

        cursor = conn.execute(
            "INSERT INTO sms_rate_slots (reserved_at) VALUES (?)",
            (now,),
        )
        return cursor.lastrowid


def finish_hourly_slot(reservation_id: int, sent: bool) -> None:
    with sqlite3.connect(RATE_DB_PATH, timeout=5) as conn:
        if sent:
            return
        conn.execute(
            "DELETE FROM sms_rate_slots WHERE id = ?",
            (reservation_id,),
        )


def has_available_hourly_slot() -> bool:
    cutoff = time.time() - 3600
    with sqlite3.connect(RATE_DB_PATH, timeout=5) as conn:
        row = conn.execute(
            "SELECT COUNT(*) FROM sms_rate_slots WHERE reserved_at > ?",
            (cutoff,),
        ).fetchone()
        count = row[0] if row else 0
    return count < MAX_SMS_PER_HOUR


def _is_encrypted_stanza(msg) -> bool:
    xml = getattr(msg, "xml", None)
    if xml is None:
        return False
    for elem in xml:
        tag = elem.tag
        if "urn:xmpp:omemo" in tag or "eu.siacs.conversations.axolotl" in tag or "jabber:x:encrypted" in tag:
            return True
    return False


def parse_message_command(body: str) -> tuple[str | None, str]:
    """
    Extracts (raw_number, message_text) from 'message <UK number> [text]'.
    Supports spaces/dashes/parentheses inside the phone number (e.g. '020 7946 0000').
    """
    rest = body[len("message") :].strip()
    if not rest:
        return None, ""

    # Consume phone-number characters until we have a complete UK number (10-13 digits) or hit text
    num_chars: list[str] = []
    digit_count = 0
    idx = 0
    while idx < len(rest):
        ch = rest[idx]
        if ch.isdigit():
            num_chars.append(ch)
            digit_count += 1
        elif ch in "+-()" or (ch == " " and digit_count < 11):
            # Allow spaces inside the number up to standard UK national length (11 digits with leading 0)
            if ch == " " and digit_count >= 10:
                # Check if the candidate so far is already a valid UK number followed by text
                candidate = "".join(num_chars).strip()
                norm, err = normalise_uk_number(candidate)
                if norm and not err:
                    break
            num_chars.append(ch)
        else:
            break
        idx += 1

    raw_number = "".join(num_chars).strip()
    message_text = rest[idx:].strip()
    return (raw_number or None), message_text

class SMSComponentBot(ComponentXMPP):
    def __init__(self, line: AALine, secret: str, host: str, port: int):
        super().__init__(line.component_domain, secret, host, port)
        self.line = line
        self.http_session: aiohttp.ClientSession | None = None
        # Per-contact pending confirmations keyed by normalised E.164 recipient (+447...)
        self.pending_by_number: dict[str, PendingSMS] = {}

        self.add_event_handler("session_start", self.start)
        self.add_event_handler("message", self.handle_message)
        self.add_event_handler("presence_subscribe", self.handle_presence_subscribe)
        self.add_event_handler("presence_probe", self.handle_presence_probe)

    async def start(self, event):
        logger.info(f"XMPP Component '{self.line.component_domain}' connected to {COMPONENT_HOST}:{COMPONENT_PORT}")
        self.send_presence(pfrom=self.line.component_domain, pto=TARGET_USER_JID)

    def handle_presence_subscribe(self, presence):
        sender = presence['from'].bare
        recipient = presence['to']
        if sender == TARGET_USER_JID:
            self.send_presence(pfrom=recipient, pto=sender, ptype='subscribed')
            self.send_presence(pfrom=recipient, pto=sender)
            logger.info(f"Approved presence subscription from {sender} to {recipient}")
        else:
            self.send_presence(pfrom=recipient, pto=sender, ptype='unsubscribed')
            logger.warning(f"Rejected unauthorised presence subscription from {sender}")

    def handle_presence_probe(self, presence):
        sender = presence['from'].bare
        recipient = presence['to']
        if sender == TARGET_USER_JID:
            self.send_presence(pfrom=recipient, pto=sender)

    def _cancel_timer(self, task: asyncio.Task | None):
        if task is not None and not task.done():
            task.cancel()

    def _clear_pending_sms(self, number: str):
        pending = self.pending_by_number.pop(number, None)
        if pending is not None:
            self._cancel_timer(pending.timer_task)

    def _log_task_exception(self, task: asyncio.Task) -> None:
        if task.cancelled():
            return
        exc = task.exception()
        if exc is not None:
            logger.error("Unhandled exception in background SMS task", exc_info=exc)

    def _send_from_contact(self, contact_node: str | None, body: str):
        sender_jid = (
            JID(f"{contact_node}@{self.line.component_domain}")
            if contact_node
            else JID(self.line.component_domain)
        )
        self.send_message(mfrom=sender_jid, mto=TARGET_USER_JID, mbody=body, mtype='chat')

    async def _confirm_expiry_worker(self, pending: PendingSMS):
        try:
            await asyncio.sleep(CONFIRM_TIMEOUT_SECONDS)
            if self.pending_by_number.get(pending.number) is pending:
                self.pending_by_number.pop(pending.number, None)
                self._send_from_contact(
                    pending.number,
                    f"⏰ Confirmation timed out ({CONFIRM_TIMEOUT_SECONDS}s) — "
                    f"message to {pending.number} via {self.line.alias} was not sent.",
                )
        except asyncio.CancelledError:
            pass

    def _stage_outbound_sms(self, target: str, raw_body: str) -> None:
        """Normalises text, checks rate/part limits, stages PendingSMS, and sends confirmation prompt."""
        text = normalise_smart_punctuation(raw_body).strip()
        if not text:
            self._send_from_contact(target, "Error: Message text cannot be empty.")
            return

        if not has_available_hourly_slot():
            self._send_from_contact(
                target,
                f"🛑 Hourly rate limit reached ({MAX_SMS_PER_HOUR} SMS/hour). "
                "Message blocked to protect your balance.",
            )
            return

        parts, is_unicode = calculate_sms_parts(text)
        if parts > MAX_SMS_PARTS:
            self._send_from_contact(
                target,
                f"🛑 Message too long ({parts} SMS parts; max allowed is {MAX_SMS_PARTS}). "
                "Please shorten your message (emojis/special characters reduce each part to 67 chars).",
            )
            return

        est_cost = parts * COST_PER_PART_PENCE
        encoding_note = " — Unicode/emoji detected" if is_unicode else ""
        part_label = "part" if parts == 1 else "parts"

        staged = PendingSMS(
            line=self.line,
            number=target,
            text=text,
            parts=parts,
            is_unicode=is_unicode,
            created_at=time.monotonic(),
        )
        try:
            loop = asyncio.get_running_loop()
            staged.timer_task = loop.create_task(self._confirm_expiry_worker(staged))
        except RuntimeError:
            staged.timer_task = None

        self.pending_by_number[target] = staged
        self._send_from_contact(
            target,
            f"⚠️ Send via {self.line.display_label} ({parts} {part_label}, ~{est_cost:.1f}p{encoding_note})?\n"
            f"\"{text}\"\n\n"
            f"Reply y to confirm or n to cancel (expires in {CONFIRM_TIMEOUT_SECONDS}s).",
        )

    def handle_message(self, msg):
        if msg['type'] not in ('chat', 'normal'):
            return

        # Security: Only allow the configured owner JID to interact with the bridge
        if msg['from'].bare != TARGET_USER_JID:
            logger.warning(f"Ignored unauthorised XMPP message from {msg['from'].bare}")
            return

        to_jid = msg['to']
        contact_node = (to_jid.local or '').strip()

        if _is_encrypted_stanza(msg):
            self._send_from_contact(
                contact_node or None,
                "🔒 Encrypted XMPP message detected (OMEMO/PGP). "
                "Please disable encryption for this chat — standard SMS is unencrypted.",
            )
            return

        body = (msg['body'] or '').strip()
        if not body:
            return

        lower_body = body.lower()

        # Utility commands sent to the root gateway JID (no localpart)
        if not contact_node:
            if lower_body == "help":
                self._send_from_contact(
                    None,
                    f"📱 Unified SMS + Voice Line ({self.line.display_label}):\n"
                    "• Get a chat link: message <UK number>\n"
                    "• Quick-stage an SMS: message <UK number> <text>\n"
                    "• Confirm / Cancel pending SMS: Reply y or n within 60s\n"
                    "• List lines: lines | Check pending: status",
                )
            elif lower_body == "lines":
                lines_desc = [
                    f"• {line.alias}: {line.number} -> {line.alias}.{SIP_DOMAIN}"
                    for line in LINES_BY_ALIAS.values()
                ]
                self._send_from_contact(
                    None, "📞 Configured Lines:\n" + "\n".join(lines_desc)
                )
            elif lower_body == "status":
                if not self.pending_by_number:
                    self._send_from_contact(
                        None,
                        f"ℹ️ Line {self.line.display_label}: No pending SMS"
                        " confirmations.",
                    )
                else:
                    pending_list = ", ".join(self.pending_by_number.keys())
                    self._send_from_contact(
                        None,
                        f"⏳ Pending SMS confirmations on {self.line.alias}:"
                        f" {pending_list}",
                    )
            elif lower_body == "message" or lower_body.startswith("message "):
                raw_num, msg_text = parse_message_command(body)
                if not raw_num:
                    self._send_from_contact(
                        None,
                        "Usage:\n"
                        "• message <UK number> (get a chat link)\n"
                        "• message <UK number> <text> (stage an SMS directly)\n"
                        "Example: message 020 7946 0000 Running 5 mins late",
                    )
                    return

                target, err = normalise_uk_number(raw_num)
                if err or not target:
                    self._send_from_contact(
                        None,
                        err or "Invalid UK number.",
                    )
                    return

                jid = f"{target}@{self.line.alias}.{SIP_DOMAIN}"
                link = f"xmpp:{jid}"

                if msg_text:
                    self._clear_pending_sms(target)
                    self._stage_outbound_sms(target, msg_text)
                    if target in self.pending_by_number:
                        self._send_from_contact(
                            None,
                            f"💬 Staged SMS to {target}. Tap link below to open chat"
                            f" and reply y/n:\n👉 {link}",
                        )
                else:
                    self._send_from_contact(
                        None,
                        f"💬 Tap link below to open chat with {target}:\n"
                        f"👉 {link}\n\n"
                        f"(Or copy JID: {jid})",
                    )
            else:
                self._send_from_contact(
                    None,
                    "To send an SMS, open a chat with"
                    f" +447700900000@{self.line.alias}.{SIP_DOMAIN} (or send"
                    " 'help' here for commands, or 'message <UK number> [text]').",
                )
            return

        # Normalise the contact's localpart (+447... or 07...)
        target, err = normalise_uk_number(contact_node)
        if err or not target:
            self._send_from_contact(contact_node, err or "Invalid UK number.")
            return

        # 1. Check if the user is confirming or cancelling a pending SMS for this contact
        pending = self.pending_by_number.get(target)
        if pending is not None:
            is_expired = (time.monotonic() - pending.created_at) > CONFIRM_TIMEOUT_SECONDS
            if is_expired:
                self._clear_pending_sms(target)
                if lower_body in ("y", "yes", "n", "no", "cancel"):
                    self._send_from_contact(
                        target,
                        "Confirmation expired (60s limit) — message was not sent. Please resend your text.",
                    )
                    return
            elif lower_body in ("y", "yes"):
                self._clear_pending_sms(target)
                reservation_id = reserve_hourly_slot()
                if reservation_id is None:
                    self._send_from_contact(
                        target,
                        f"🛑 Hourly rate limit reached ({MAX_SMS_PER_HOUR} SMS/hour). "
                        "Please wait before sending more messages.",
                    )
                    return

                task = asyncio.create_task(
                    send_sms(self, pending.number, pending.text, reservation_id=reservation_id)
                )
                task.add_done_callback(self._log_task_exception)
                return
            elif lower_body in ("n", "no", "cancel"):
                self._clear_pending_sms(target)
                self._send_from_contact(target, "❌ Cancelled.")
                return
            else:
                self._clear_pending_sms(target)

        # 2. Bill protection: normalise smart punctuation, check rate limit & segment cost
        self._stage_outbound_sms(target, body)

async def send_sms(
    bot: SMSComponentBot,
    number: str,
    text: str,
    reservation_id: int | None = None,
):
    if bot.http_session is None:
        logger.error("HTTP session not initialised; cannot send SMS")
        bot._send_from_contact(number, f"Error sending SMS to {number}: HTTP client unavailable.")
        if reservation_id is not None:
            finish_hourly_slot(reservation_id=reservation_id, sent=False)
        return

    payload = {
        'username': bot.line.username,
        'password': bot.line.password,
        'da': number,
        'ud': text,
    }
    if bot.line.originator:
        payload['oa'] = bot.line.originator

    success = False
    outcome_unknown = False

    try:
        async with bot.http_session.post(AA_API_URL, data=payload, timeout=15) as resp:
            resp_text = (await resp.text()).strip()
            # AAISP returns HTTP 200 even on API errors, prefixing body with "ERR:"
            if resp.status == 200 and not resp_text.upper().startswith("ERR"):
                success = True
                logger.info(f"Outbound SMS dispatched successfully via line '{bot.line.alias}' to {number}")
                bot._send_from_contact(number, f"✓ Sent via {bot.line.alias}")
            else:
                logger.error(f"AAISP rejected SMS via '{bot.line.alias}' (HTTP {resp.status}): {resp_text}")
                bot._send_from_contact(
                    number,
                    f"Failed to send SMS via {bot.line.alias}: {resp_text or f'HTTP {resp.status}'}",
                )
    except Exception as e:
        outcome_unknown = True
        logger.error(f"Network error sending SMS via '{bot.line.alias}': {e}")
        bot._send_from_contact(number, f"Error sending SMS via {bot.line.alias}: {e}")
    finally:
        if reservation_id is not None and not outcome_unknown:
            finish_hourly_slot(
                reservation_id=reservation_id,
                sent=success,
            )


def resolve_inbound_line(raw_recipient: str) -> AALine | None:
    norm_recipient = normalise_uk_any_number(raw_recipient)
    return LINES_BY_NUMBER.get(norm_recipient)


async def handle_inbound_sms(request: web.Request) -> web.Response:
    token = request.query.get("token", "")
    if not WEBHOOK_TOKEN or not hmac.compare_digest(token, WEBHOOK_TOKEN):
        logger.warning("Rejected unauthorised webhook request")
        return web.Response(status=403, text="Forbidden")

    if request.content_type not in {
        "application/x-www-form-urlencoded",
        "multipart/form-data",
    }:
        return web.Response(status=415, text="Unsupported Media Type")

    try:
        data = await request.post()
    except (ValueError, web.HTTPBadRequest):
        return web.Response(status=400, text="Invalid form data")

    sender = data.get("oa")
    recipient = data.get("da")
    message = data.get("ud")

    if not all(isinstance(value, str) for value in (sender, recipient, message)):
        return web.Response(status=400, text="Missing or invalid fields")

    sender = sender.strip()
    recipient = recipient.strip()

    if not sender or not recipient or not message:
        return web.Response(status=400, text="Missing or invalid fields")

    if len(sender) > 64 or len(recipient) > 64 or len(message) > 4096:
        return web.Response(status=400, text="Field too long")

    bots_by_alias: dict[str, SMSComponentBot] = request.app["bots"]
    matched_line = resolve_inbound_line(recipient)

    norm_sender, err = normalise_uk_number(sender)
    sender_node = norm_sender if not err and norm_sender else strip_number_chars(sender)

    if matched_line is not None and matched_line.alias in bots_by_alias:
        target_bot = bots_by_alias[matched_line.alias]
        # Deliver directly from +447...@sms-<alias>.<SIP_DOMAIN> (Prosody rewrites to +447...@<alias>.<SIP_DOMAIN>)
        target_bot._send_from_contact(sender_node, message)
        logger.info(
            f"Delivered inbound SMS into unified thread (from={sender_node}, line={matched_line.alias})"
        )
    else:
        fallback_bot = bots_by_alias[DEFAULT_LINE.alias]
        fallback_bot._send_from_contact(
            sender_node,
            f"[To unmatched line {recipient}]\n{message}",
        )
        logger.warning(
            f"Delivered inbound SMS from unmatched recipient {recipient} via fallback line '{DEFAULT_LINE.alias}'"
        )

    return web.Response(text="OK")


async def main():
    validate_config()
    init_rate_db()

    bots: dict[str, SMSComponentBot] = {}
    for alias, line in LINES_BY_ALIAS.items():
        bots[alias] = SMSComponentBot(line, SMS_COMPONENT_SECRET, COMPONENT_HOST, COMPONENT_PORT)

    loop = asyncio.get_running_loop()

    def shutdown_all():
        for bot in bots.values():
            bot.disconnect()

    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, shutdown_all)

    async with aiohttp.ClientSession() as session:
        for bot in bots.values():
            bot.http_session = session

        app = web.Application(client_max_size=16 * 1024)
        app['bots'] = bots
        app.router.add_post('/webhook', handle_inbound_sms)

        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, '127.0.0.1', 8080)
        await site.start()
        logger.info("HTTP Webhook server started on port 8080")

        for bot in bots.values():
            bot.connect()

        await asyncio.gather(*(bot.disconnected for bot in bots.values()))
        await runner.cleanup()


if __name__ == "__main__":
    asyncio.run(main())
