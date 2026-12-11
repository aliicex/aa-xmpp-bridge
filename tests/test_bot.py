import asyncio
import sqlite3
import time
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest
from aiohttp.test_utils import make_mocked_request
from slixmpp.jid import JID
from slixmpp.xmlstream import ET

import src.bot as bot_module
from src.bot import (
    MAX_SMS_PER_HOUR,
    QUEUE_MAX_AGE_SECONDS,
    RECEIPTS_NS,
    AALine,
    SMSComponentBot,
    ack_inbound_sms,
    calculate_sms_parts,
    count_queued_sms,
    enqueue_inbound_sms,
    handle_inbound_sms,
    has_available_hourly_slot,
    init_db,
    purge_expired_inbound_sms,
    reserve_hourly_slot,
    send_sms,
    validate_config,
)

PERSONAL_LINE = AALine(
    alias="personal",
    number="+447700900001",
    username="+447700900001",
    password="test-pass-personal",
    originator="",
)

WORK_LINE = AALine(
    alias="work",
    number="+447700900002",
    username="+447700900001",
    password="test-pass-work",
    originator="+447700900002",
)


class MockXMPPMessage:
    """Mocks the slixmpp Message stanza object for ComponentXMPP handlers."""

    def __init__(
        self,
        body: str,
        to_jid: str = "+447700900000@sms-personal.sip.test.im",
        sender: str = "owner@test.im",
        msg_type: str = "chat",
        xml: list | None = None,
    ) -> None:
        self._data: dict[str, object] = {
            "body": body,
            "type": msg_type,
            "from": JID(sender),
            "to": JID(to_jid),
        }
        self.xml = xml or []

    def __getitem__(self, key: str):
        return self._data[key]


def make_test_bot(line: AALine = PERSONAL_LINE) -> SMSComponentBot:
    bot = SMSComponentBot(line, "component-secret", "127.0.0.1", 5347)
    bot.send_message = MagicMock()
    bot.send_presence = MagicMock()
    return bot


def last_sent_body(bot: SMSComponentBot) -> str | None:
    if not bot.send_message.called:
        return None
    return bot.send_message.call_args.kwargs["mbody"]


def last_sent_from(bot: SMSComponentBot) -> str | None:
    if not bot.send_message.called:
        return None
    return str(bot.send_message.call_args.kwargs["mfrom"])


@pytest.fixture(autouse=True)
def configure_test_env(monkeypatch, tmp_path):
    monkeypatch.setattr(bot_module, "COMPONENT_HOST", "127.0.0.1")
    monkeypatch.setattr(bot_module, "COMPONENT_PORT", 5347)
    monkeypatch.setattr(bot_module, "SIP_DOMAIN", "sip.test.im")
    monkeypatch.setattr(bot_module, "SMS_COMPONENT_SECRET", "component-secret")
    monkeypatch.setattr(bot_module, "TARGET_USER_JID", "owner@test.im")
    monkeypatch.setattr(bot_module, "WEBHOOK_TOKEN", "super-secret-token")
    monkeypatch.setattr(bot_module, "BRIDGE_DB_PATH", str(tmp_path / "bridge.sqlite3"))
    monkeypatch.setattr(
        bot_module,
        "LINES_BY_ALIAS",
        {"personal": PERSONAL_LINE, "work": WORK_LINE},
    )
    monkeypatch.setattr(
        bot_module,
        "LINES_BY_NUMBER",
        {PERSONAL_LINE.number: PERSONAL_LINE, WORK_LINE.number: WORK_LINE},
    )
    monkeypatch.setattr(bot_module, "DEFAULT_LINE", PERSONAL_LINE)
    init_db()


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "contact_local,line,expected_num",
    [
        # UK Mobile numbers
        ("+447700900000", PERSONAL_LINE, "+447700900000"),
        ("07700900000", PERSONAL_LINE, "+447700900000"),
        ("00447700900000", PERSONAL_LINE, "+447700900000"),
        ("7700900000", PERSONAL_LINE, "+447700900000"),
        ("+447700900000", WORK_LINE, "+447700900000"),
        ("07700900000", WORK_LINE, "+447700900000"),
        # UK Geographic numbers (020 London, 01632 Ofcom drama range, +440 trunk prefix)
        ("02079460000", PERSONAL_LINE, "+442079460000"),
        ("+442079460000", PERSONAL_LINE, "+442079460000"),
        ("+4402079460000", PERSONAL_LINE, "+442079460000"),
        ("01632960000", WORK_LINE, "+441632960000"),
        # UK Non-geographic (03), Freephone (080), and Business/Shared-Cost (084/087)
        ("03333400222", PERSONAL_LINE, "+443333400222"),
        ("08081570192", PERSONAL_LINE, "+448081570192"),
        ("08454647000", WORK_LINE, "+448454647000"),
        ("08701234567", WORK_LINE, "+448701234567"),
    ],
)
async def test_uk_normalization_and_confirmation_flow(
    monkeypatch, contact_local, line, expected_num
):
    """Valid UK numbers (mobile, geographic, 03, 080, 084/087) normalize to +44... and stage confirmation."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(line)
    target_jid = f"{contact_local}@{line.component_domain}"

    draft_msg = MockXMPPMessage(
        "Hello from unified Cheogram!", to_jid=target_jid, sender="owner@test.im"
    )
    bot.handle_message(draft_msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    body = last_sent_body(bot)
    assert body is not None
    assert f"Send via {line.display_label} (1 part, ~3.6p)?" in body
    assert '"Hello from unified Cheogram!"' in body
    assert last_sent_from(bot) == f"{expected_num}@{line.component_domain}"

    confirm_msg = MockXMPPMessage("y", to_jid=target_jid, sender="owner@test.im")
    bot.handle_message(confirm_msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_called_once_with(
        bot,
        expected_num,
        "Hello from unified Cheogram!",
        reservation_id=1,
    )


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "non_uk_local",
    [
        "+14155550199",
        "+33612345678",
        "0014155550199",
    ],
)
async def test_rejects_non_uk_international_numbers(monkeypatch, non_uk_local):
    """Non-+44 international prefixes return 'Only UK numbers supported.'"""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    msg = MockXMPPMessage("Hello international", to_jid=f"{non_uk_local}@{PERSONAL_LINE.component_domain}")
    bot.handle_message(msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    assert last_sent_body(bot) == "Only UK numbers supported."


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "invalid_uk_local",
    [
        "02212345678",  # Unassigned UK 02x area code (01234 is Bedford!)
        "077009000",  # Too short
        "07700900000123",  # Too long
    ],
)
async def test_rejects_invalid_uk_numbers(monkeypatch, invalid_uk_local):
    """Malformed or unassigned UK numbers return a UK number validation message."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    msg = MockXMPPMessage(
        "Hello invalid",
        to_jid=f"{invalid_uk_local}@{PERSONAL_LINE.component_domain}",
    )
    bot.handle_message(msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    body = last_sent_body(bot)
    assert body is not None
    assert "Invalid UK number" in body


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "premium_uk_local",
    [
        "09012345678",
        "+449012345678",
        "09876543210",
    ],
)
async def test_rejects_uk_premium_rate_numbers(monkeypatch, premium_uk_local):
    """UK 09 premium-rate numbers are blocked while 084/087 remain allowed."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    msg = MockXMPPMessage(
        "Hello premium",
        to_jid=f"{premium_uk_local}@{PERSONAL_LINE.component_domain}",
    )
    bot.handle_message(msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    body = last_sent_body(bot)
    assert body is not None
    assert "Premium-rate numbers are not supported" in body

@pytest.mark.asyncio
async def test_cancel_pending_sms_for_contact(monkeypatch):
    """Replying 'n' cancels the staged SMS in that contact's thread."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(WORK_LINE)
    contact_jid = f"+447700900099@{WORK_LINE.component_domain}"

    bot.handle_message(MockXMPPMessage("Typo message", to_jid=contact_jid))
    bot.handle_message(MockXMPPMessage("n", to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    assert last_sent_body(bot) == "❌ Cancelled."
    assert "+447700900099" not in bot.pending_by_number


@pytest.mark.asyncio
async def test_confirmation_timeout_notifies_in_contact_thread(monkeypatch):
    """When confirmation times out, user is notified inside that contact's thread."""
    monkeypatch.setattr(bot_module, "CONFIRM_TIMEOUT_SECONDS", 0.05)
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(WORK_LINE)
    contact_jid = f"+447700900099@{WORK_LINE.component_domain}"

    bot.handle_message(MockXMPPMessage("On my way!", to_jid=contact_jid))
    await asyncio.sleep(0.12)

    mock_send_sms.assert_not_called()
    assert "+447700900099" not in bot.pending_by_number
    sent_body = last_sent_body(bot)
    assert sent_body is not None
    assert "Confirmation timed out" in sent_body
    assert "to +447700900099 via work" in sent_body


@pytest.mark.asyncio
async def test_late_confirmation_reply_enforces_monotonic_expiry(monkeypatch):
    """A 'y' reply arriving after CONFIRM_TIMEOUT_SECONDS is rejected via monotonic clock."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    contact_jid = f"+447700900000@{PERSONAL_LINE.component_domain}"

    bot.handle_message(MockXMPPMessage("Late message", to_jid=contact_jid))
    pending = bot.pending_by_number["+447700900000"]

    pending.created_at -= bot_module.CONFIRM_TIMEOUT_SECONDS + 1

    bot.handle_message(MockXMPPMessage("y", to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    assert "+447700900000" not in bot.pending_by_number
    assert "Confirmation expired" in (last_sent_body(bot) or "")


@pytest.mark.asyncio
async def test_duplicate_y_confirmation_sends_only_once(monkeypatch):
    """Rapid double-tap 'y' replies only trigger a single outbound SMS dispatch."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    contact_jid = f"+447700900000@{PERSONAL_LINE.component_domain}"

    bot.handle_message(MockXMPPMessage("Important text", to_jid=contact_jid))
    bot.handle_message(MockXMPPMessage("y", to_jid=contact_jid))
    bot.handle_message(MockXMPPMessage("y", to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_called_once_with(
        bot,
        "+447700900000",
        "Important text",
        reservation_id=1,
    )


def test_sms_part_and_unicode_calculation():
    """GSM-7 allows 160 chars in 1 part; emojis trigger Unicode (70 UTF-16 units/part)."""
    assert calculate_sms_parts("a" * 160) == (1, False)
    assert calculate_sms_parts("a" * 161) == (2, False)
    assert calculate_sms_parts("Hello 😊") == (1, True)
    assert calculate_sms_parts("😊" * 35) == (1, True)
    assert calculate_sms_parts("😊" * 36) == (2, True)
    assert calculate_sms_parts("😊" * 71) == (3, True)


@pytest.mark.asyncio
async def test_smart_punctuation_normalized_and_unicode_warned(monkeypatch):
    """Curly quotes normalize to GSM-7; emojis show a Unicode cost warning."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    contact_jid = f"+447700900000@{PERSONAL_LINE.component_domain}"

    bot.handle_message(MockXMPPMessage("It\u2019s great \u2014 really!", to_jid=contact_jid))
    smart_body = last_sent_body(bot)
    assert smart_body is not None
    assert "1 part, ~3.6p)?" in smart_body
    assert '"It\'s great - really!"' in smart_body

    bot.handle_message(MockXMPPMessage("Hey 🎉", to_jid=contact_jid))
    emoji_body = last_sent_body(bot)
    assert emoji_body is not None
    assert "Unicode/emoji detected" in emoji_body


@pytest.mark.asyncio
async def test_blocks_message_exceeding_max_parts(monkeypatch):
    """Messages exceeding MAX_SMS_PARTS are blocked to prevent accidental high charges."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    contact_jid = f"+447700900000@{PERSONAL_LINE.component_domain}"

    bot.handle_message(MockXMPPMessage("a" * 700, to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    body = last_sent_body(bot)
    assert body is not None
    assert "Message too long" in body


@pytest.mark.asyncio
async def test_blocks_when_hourly_rate_limit_reached(monkeypatch):
    """Outbound SMS is blocked once MAX_SMS_PER_HOUR slots are reserved in SQLite."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    for _ in range(MAX_SMS_PER_HOUR):
        assert reserve_hourly_slot() is not None
    assert reserve_hourly_slot() is None

    bot = make_test_bot(PERSONAL_LINE)
    contact_jid = f"+447700900000@{PERSONAL_LINE.component_domain}"
    bot.handle_message(MockXMPPMessage("Hello", to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    body = last_sent_body(bot)
    assert body is not None
    assert "Hourly rate limit reached" in body


@pytest.mark.asyncio
async def test_detects_omemo_encrypted_message(monkeypatch):
    """Encrypted XMPP stanzas prompt the user to disable OMEMO."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    contact_jid = f"+447700900000@{PERSONAL_LINE.component_domain}"

    omemo_elem = SimpleNamespace(tag="{eu.siacs.conversations.axolotl}encrypted")
    msg = MockXMPPMessage("Encrypted text", to_jid=contact_jid, xml=[omemo_elem])
    bot.handle_message(msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    body = last_sent_body(bot)
    assert body is not None
    assert "Encrypted XMPP message detected" in body

@pytest.mark.asyncio
async def test_status_lines_and_help_commands_on_root_jid():
    """Built-in 'help', 'lines', and 'status' commands on the root gateway JID work."""
    bot = make_test_bot(PERSONAL_LINE)
    root_jid = PERSONAL_LINE.component_domain

    bot.handle_message(MockXMPPMessage("help", to_jid=root_jid))
    assert "Unified SMS + Voice Line" in (last_sent_body(bot) or "")

    bot.handle_message(MockXMPPMessage("lines", to_jid=root_jid))
    lines_body = last_sent_body(bot) or ""
    assert "personal: +447700900001 -> personal.sip.test.im" in lines_body
    assert "work: +447700900002 -> work.sip.test.im" in lines_body

    bot.handle_message(MockXMPPMessage("status", to_jid=root_jid))
    assert "No pending SMS confirmations" in (last_sent_body(bot) or "")

    bot.handle_message(MockXMPPMessage("Hi", to_jid=f"+447700900099@{PERSONAL_LINE.component_domain}"))
    bot.handle_message(MockXMPPMessage("status", to_jid=root_jid))
    assert "Pending SMS confirmations on personal: +447700900099" in (last_sent_body(bot) or "")


@pytest.mark.asyncio
async def test_root_message_command_stages_sms_and_confirms(monkeypatch):
    """'message <UK number> <text>' stages confirmation in contact thread and sends link."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    root_jid = PERSONAL_LINE.component_domain
    contact_jid = f"+442079460000@{PERSONAL_LINE.component_domain}"

    bot.handle_message(
        MockXMPPMessage("message 02079460000 Running 5 mins late", to_jid=root_jid)
    )
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    assert "+442079460000" in bot.pending_by_number

    assert bot.send_message.call_count == 2
    first_call = bot.send_message.call_args_list[0].kwargs
    second_call = bot.send_message.call_args_list[1].kwargs

    assert str(first_call["mfrom"]) == contact_jid
    assert "Send via personal (+447700900001) (1 part, ~3.6p)?" in first_call["mbody"]
    assert '"Running 5 mins late"' in first_call["mbody"]

    assert str(second_call["mfrom"]) == root_jid
    assert "👉 xmpp:+442079460000@personal.sip.test.im" in second_call["mbody"]

    bot.handle_message(MockXMPPMessage("y", to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_called_once_with(
        bot,
        "+442079460000",
        "Running 5 mins late",
        reservation_id=1,
    )


@pytest.mark.asyncio
async def test_root_message_command_handles_spaced_and_formatted_numbers(monkeypatch):
    """'message' parses numbers containing spaces or '(0)' trunk notation cleanly."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    root_jid = PERSONAL_LINE.component_domain
    contact_jid = f"+442079460000@{PERSONAL_LINE.component_domain}"

    bot.handle_message(
        MockXMPPMessage(
            "message +44 (0) 20 7946 0000 Code 1234 is ready",
            to_jid=root_jid,
        )
    )
    await asyncio.sleep(0.02)

    assert "+442079460000" in bot.pending_by_number
    assert bot.pending_by_number["+442079460000"].text == "Code 1234 is ready"

    bot.handle_message(MockXMPPMessage("y", to_jid=contact_jid))
    await asyncio.sleep(0.02)

    mock_send_sms.assert_called_once_with(
        bot,
        "+442079460000",
        "Code 1234 is ready",
        reservation_id=1,
    )


@pytest.mark.asyncio
async def test_root_message_command_enforces_bill_protection(monkeypatch):
    """'message <UK number> <text>' blocks oversized texts before staging."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    root_jid = PERSONAL_LINE.component_domain

    bot.handle_message(
        MockXMPPMessage(f"message 02079460000 {'a' * 700}", to_jid=root_jid)
    )
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    assert "+442079460000" not in bot.pending_by_number

    assert bot.send_message.call_count == 1
    first_call = bot.send_message.call_args_list[0].kwargs
    assert "Message too long" in first_call["mbody"]

def test_presence_subscription_restricted_to_owner():
    """Only TARGET_USER_JID is approved for presence subscriptions."""
    bot = make_test_bot(PERSONAL_LINE)
    bot.send_presence = MagicMock()

    bot.handle_presence_subscribe({
        "from": SimpleNamespace(bare="owner@test.im"),
        "to": JID(PERSONAL_LINE.component_domain),
    })
    bot.send_presence.assert_any_call(
        pfrom=JID(PERSONAL_LINE.component_domain),
        pto="owner@test.im",
        ptype="subscribed",
    )

    bot.send_presence.reset_mock()
    bot.handle_presence_subscribe({
        "from": SimpleNamespace(bare="stranger@evil.im"),
        "to": JID(PERSONAL_LINE.component_domain),
    })
    bot.send_presence.assert_called_once_with(
        pfrom=JID(PERSONAL_LINE.component_domain),
        pto="stranger@evil.im",
        ptype="unsubscribed",
    )


@pytest.mark.asyncio
async def test_handle_message_unauthorized_sender(monkeypatch):
    """Messages from anyone other than TARGET_USER_JID must be ignored."""
    mock_send_sms = AsyncMock()
    monkeypatch.setattr(bot_module, "send_sms", mock_send_sms)

    bot = make_test_bot(PERSONAL_LINE)
    msg = MockXMPPMessage(
        "Free SMS!",
        to_jid=f"+447700900000@{PERSONAL_LINE.component_domain}",
        sender="stranger@evil.im",
    )
    bot.handle_message(msg)
    await asyncio.sleep(0.02)

    mock_send_sms.assert_not_called()
    bot.send_message.assert_not_called()


@pytest.mark.asyncio
async def test_send_sms_api_success_and_originator_payload():
    """HTTP 200 without ERR prefix dispatches SMS with line credentials and optional originator."""
    bot_personal = make_test_bot(PERSONAL_LINE)
    bot_work = make_test_bot(WORK_LINE)

    mock_response = AsyncMock()
    mock_response.status = 200
    mock_response.text = AsyncMock(return_value="OK: Message queued")

    mock_post_ctx = AsyncMock()
    mock_post_ctx.__aenter__.return_value = mock_response

    session = MagicMock()
    session.post.return_value = mock_post_ctx
    bot_personal.http_session = session
    bot_work.http_session = session

    await send_sms(bot_personal, "+447700900000", "Personal Msg")
    args, kwargs = session.post.call_args
    assert "sms.aa.net.uk/sms.cgi" in args[0]
    assert kwargs["data"]["username"] == PERSONAL_LINE.username
    assert kwargs["data"]["password"] == PERSONAL_LINE.password
    assert kwargs["data"]["da"] == "+447700900000"
    assert kwargs["data"]["ud"] == "Personal Msg"
    assert "oa" not in kwargs["data"]
    assert last_sent_body(bot_personal) == "✓ Sent via personal"

    await send_sms(bot_work, "+447700900000", "Work Msg")
    _, kwargs_work = session.post.call_args
    assert kwargs_work["data"]["password"] == WORK_LINE.password
    assert kwargs_work["data"]["oa"] == "+447700900002"
    assert last_sent_body(bot_work) == "✓ Sent via work"


@pytest.mark.asyncio
async def test_webhook_inbound_delivers_to_unified_contact_thread():
    """Valid webhook POST matches 'da' to configured line and delivers into sender's thread."""
    bot_personal = make_test_bot(PERSONAL_LINE)
    bot_work = make_test_bot(WORK_LINE)

    request = make_mocked_request(
        "POST",
        "/webhook?token=super-secret-token",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        app={"bots": {"personal": bot_personal, "work": bot_work}},
    )
    request.post = AsyncMock(
        return_value={
            "oa": "07700900099",
            "da": "+447700900002",
            "ud": "Hello work line!",
        }
    )

    response = await handle_inbound_sms(request)

    assert response.status == 200
    bot_work.send_message.assert_called_once()
    call_kwargs = bot_work.send_message.call_args.kwargs
    assert str(call_kwargs["mfrom"]) == f"+447700900099@{WORK_LINE.component_domain}"
    assert call_kwargs["mto"] == "owner@test.im"
    assert call_kwargs["mbody"] == "Hello work line!"


@pytest.mark.asyncio
async def test_webhook_inbound_alphanumeric_sender():
    """Alphanumeric sender IDs (e.g. Monzo) pass through into their own XMPP thread."""
    bot_personal = make_test_bot(PERSONAL_LINE)
    bot_work = make_test_bot(WORK_LINE)

    request = make_mocked_request(
        "POST",
        "/webhook?token=super-secret-token",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        app={"bots": {"personal": bot_personal, "work": bot_work}},
    )
    request.post = AsyncMock(
        return_value={
            "oa": "Monzo",
            "da": "+447700900001",
            "ud": "Your verification code is 123456",
        }
    )

    response = await handle_inbound_sms(request)

    assert response.status == 200
    bot_personal.send_message.assert_called_once()
    call_kwargs = bot_personal.send_message.call_args.kwargs
    assert str(call_kwargs["mfrom"]) == f"monzo@{PERSONAL_LINE.component_domain}"
    assert call_kwargs["mto"] == "owner@test.im"
    assert call_kwargs["mbody"] == "Your verification code is 123456"


@pytest.mark.asyncio
async def test_webhook_inbound_unconfigured_recipient_uses_default_fallback():
    """Inbound SMS to an unmatched 'da' delivers via DEFAULT_LINE with an unmatched-line banner."""
    bot_personal = make_test_bot(PERSONAL_LINE)
    bot_work = make_test_bot(WORK_LINE)

    request = make_mocked_request(
        "POST",
        "/webhook?token=super-secret-token",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        app={"bots": {"personal": bot_personal, "work": bot_work}},
    )
    request.post = AsyncMock(
        return_value={
            "oa": "07700900099",
            "da": "+447700999999",
            "ud": "Who is this?",
        }
    )

    response = await handle_inbound_sms(request)

    assert response.status == 200
    sent_body = last_sent_body(bot_personal) or ""
    assert "[To unmatched line +447700999999]" in sent_body
    assert "Who is this?" in sent_body


@pytest.mark.asyncio
async def test_webhook_inbound_invalid_token():
    """Invalid webhook token returns 403 Forbidden without forwarding."""
    bot_personal = make_test_bot(PERSONAL_LINE)
    request = make_mocked_request(
        "POST",
        "/webhook?token=wrong-token",
        app={"bots": {"personal": bot_personal}},
    )

    response = await handle_inbound_sms(request)
    assert response.status == 403
    bot_personal.send_message.assert_not_called()

@pytest.mark.asyncio
async def test_send_sms_retains_slot_on_success_and_releases_on_api_error():
    """Successful sends keep the hourly SQLite slot; AAISP ERR responses release it."""
    bot = make_test_bot(PERSONAL_LINE)

    err_resp = AsyncMock()
    err_resp.status = 200
    err_resp.text = AsyncMock(return_value="ERR: Invalid password")
    err_ctx = AsyncMock()
    err_ctx.__aenter__.return_value = err_resp

    session = MagicMock()
    session.post.return_value = err_ctx
    bot.http_session = session

    res_id_1 = reserve_hourly_slot()
    assert res_id_1 is not None
    await send_sms(bot, "+447700900000", "Fail test", reservation_id=res_id_1)
    assert has_available_hourly_slot()

    ok_resp = AsyncMock()
    ok_resp.status = 200
    ok_resp.text = AsyncMock(return_value="OK: Sent")
    ok_ctx = AsyncMock()
    ok_ctx.__aenter__.return_value = ok_resp
    session.post.return_value = ok_ctx

    for _ in range(MAX_SMS_PER_HOUR):
        rid = reserve_hourly_slot()
        assert rid is not None
        await send_sms(bot, "+447700900000", "Success test", reservation_id=rid)

    assert not has_available_hourly_slot()


@pytest.mark.asyncio
async def test_send_sms_retains_slot_on_network_error():
    """Network exceptions leave outcome unknown and keep the slot to protect balance."""
    bot = make_test_bot(PERSONAL_LINE)
    session = MagicMock()
    session.post.side_effect = RuntimeError("Connection reset")
    bot.http_session = session

    for _ in range(MAX_SMS_PER_HOUR):
        rid = reserve_hourly_slot()
        assert rid is not None
        await send_sms(bot, "+447700900000", "Timeout test", reservation_id=rid)

    assert not has_available_hourly_slot()
    assert "Error sending SMS" in (last_sent_body(bot) or "")


@pytest.mark.asyncio
async def test_webhook_rejects_unsupported_media_type():
    """Webhook rejects non-form Content-Type headers with HTTP 415."""
    bot_personal = make_test_bot(PERSONAL_LINE)
    request = make_mocked_request(
        "POST",
        "/webhook?token=super-secret-token",
        headers={"Content-Type": "application/json"},
        app={"bots": {"personal": bot_personal}},
    )

    response = await handle_inbound_sms(request)
    assert response.status == 415


def test_validate_config_parses_component_and_aa_line_env_vars(monkeypatch):
    """validate_config validates component settings and discovers AA_LINE_<N>_* variables."""
    monkeypatch.setattr(bot_module, "COMPONENT_HOST", "10.0.0.25")
    monkeypatch.setattr(bot_module, "SIP_DOMAIN", "sip.test.im")
    monkeypatch.setattr(bot_module, "SMS_COMPONENT_SECRET", "comp-secret")
    monkeypatch.setattr(bot_module, "WEBHOOK_TOKEN", "secret-token")
    monkeypatch.setattr(bot_module, "TARGET_USER_JID", "owner@test.im")
    monkeypatch.setattr(bot_module, "DEFAULT_LINE_ALIAS", "work")
    monkeypatch.setattr(bot_module, "LINES_BY_ALIAS", {})
    monkeypatch.setattr(bot_module, "LINES_BY_NUMBER", {})
    monkeypatch.setattr(bot_module, "DEFAULT_LINE", None)

    monkeypatch.setenv("AA_LINE_1_ALIAS", "personal")
    monkeypatch.setenv("AA_LINE_1_NUMBER", "07700900001")
    monkeypatch.setenv("AA_LINE_1_USERNAME", "+447700900001")
    monkeypatch.setenv("AA_LINE_1_PASSWORD", "pass1")

    monkeypatch.setenv("AA_LINE_2_ALIAS", "work")
    monkeypatch.setenv("AA_LINE_2_NUMBER", "+447700900002")
    monkeypatch.setenv("AA_LINE_2_USERNAME", "+447700900001")
    monkeypatch.setenv("AA_LINE_2_PASSWORD", "pass2")
    monkeypatch.setenv("AA_LINE_2_ORIGINATOR", "+447700900002")

    validate_config()

    assert set(bot_module.LINES_BY_ALIAS.keys()) == {"personal", "work"}
    assert bot_module.DEFAULT_LINE == bot_module.LINES_BY_ALIAS["work"]
    assert bot_module.LINES_BY_NUMBER["+447700900002"].originator == "+447700900002"
    assert bot_module.LINES_BY_ALIAS["personal"].component_domain == "sms-personal.sip.test.im"


def test_offline_queue_enqueue_and_ack_lifecycle():
    """Inbound SMS entries persist in SQLite until acknowledged via stanza ID."""
    assert count_queued_sms("personal") == 0

    stanza_id = enqueue_inbound_sms("personal", "+447700900123", "Hello offline world")
    assert stanza_id.startswith("sms-")
    assert count_queued_sms("personal") == 1

    assert ack_inbound_sms("sms-nonexistent") is False
    assert count_queued_sms("personal") == 1

    assert ack_inbound_sms(stanza_id) is True
    assert count_queued_sms("personal") == 0


def test_offline_queue_xep0184_receipt_clears_queue():
    """Receiving an XEP-0184 received stanza removes the SMS from SQLite."""
    bot = make_test_bot(PERSONAL_LINE)
    stanza_id = enqueue_inbound_sms("personal", "+447700900123", "Verify receipt ack")
    assert count_queued_sms("personal") == 1

    receipt_elem = ET.Element(f"{{{RECEIPTS_NS}}}received", {"id": stanza_id})
    msg = MockXMPPMessage(
        body="",
        to_jid=f"+447700900123@{PERSONAL_LINE.component_domain}",
        sender="owner@test.im",
        xml=[receipt_elem],
    )

    bot.handle_message(msg)
    assert count_queued_sms("personal") == 0


def test_offline_queue_presence_available_flushes_and_alerts():
    """Client reconnect triggers immediate flush with summary alert when >1 SMS is queued."""
    bot = make_test_bot(PERSONAL_LINE)

    enqueue_inbound_sms("personal", "+447700900111", "First message")
    enqueue_inbound_sms("personal", "+447700900222", "Second message")
    assert count_queued_sms("personal") == 2

    bot.handle_presence_available({"from": JID("owner@test.im/Cheogram.Android")})

    assert bot.send_message.call_count == 3
    sent_bodies = [call.kwargs["mbody"] for call in bot.send_message.call_args_list]
    assert "Delivering 2 queued SMS messages" in sent_bodies[0]
    assert sent_bodies[1] == "First message"
    assert sent_bodies[2] == "Second message"

    subscribe_calls = [
        call for call in bot.send_presence.call_args_list if call.kwargs.get("ptype") == "subscribe"
    ]
    assert len(subscribe_calls) == 2

    # Second resource coming online while already online should not duplicate flush
    bot.send_message.reset_mock()
    bot.handle_presence_available({"from": JID("owner@test.im/Desktop")})
    assert bot.send_message.call_count == 0


def test_offline_queue_delayed_sms_adds_timestamp():
    """Messages delayed more than 60s include their original arrival timestamp."""
    bot = make_test_bot(PERSONAL_LINE)
    stanza_id = enqueue_inbound_sms("personal", "+447700900333", "Delayed text")

    old_ts = time.time() - 300
    with sqlite3.connect(bot_module.BRIDGE_DB_PATH) as conn:
        conn.execute(
            "UPDATE inbound_sms_queue SET received_at = ? WHERE stanza_id = ?",
            (old_ts, stanza_id),
        )

    bot.flush_inbound_queue(force=True)
    assert bot.send_message.call_count == 1
    body = bot.send_message.call_args.kwargs["mbody"]
    assert body.startswith("[Received ")
    assert "Delayed text" in body


def test_offline_queue_14_day_ttl_purge():
    """Unacknowledged messages older than QUEUE_MAX_AGE_SECONDS are purged automatically."""
    old_id = enqueue_inbound_sms("personal", "+447700900444", "Expired SMS")
    fresh_id = enqueue_inbound_sms("personal", "+447700900555", "Recent SMS")

    expired_ts = time.time() - (QUEUE_MAX_AGE_SECONDS + 60)
    with sqlite3.connect(bot_module.BRIDGE_DB_PATH) as conn:
        conn.execute(
            "UPDATE inbound_sms_queue SET received_at = ? WHERE stanza_id = ?",
            (expired_ts, old_id),
        )

    purged = purge_expired_inbound_sms("personal")
    assert purged == 1
    assert count_queued_sms("personal") == 1
    assert ack_inbound_sms(fresh_id) is True


def test_status_command_includes_queued_inbound_count():
    """The 'status' command appends the queued inbound count when > 0."""
    bot = make_test_bot(PERSONAL_LINE)
    enqueue_inbound_sms("personal", "+447700900666", "Waiting for receipt")

    bot.handle_message(MockXMPPMessage("status", to_jid=PERSONAL_LINE.component_domain))

    assert bot.send_message.call_count == 1
    reply = bot.send_message.call_args.kwargs["mbody"]
    assert "Queued inbound SMS awaiting receipt: 1" in reply


def test_gateway_ack_prefix_clears_unknown_sender_queue(isolated_db):
    stanza_id = bot_module.enqueue_inbound_sms("personal", "+447700900999", "Unknown sender SMS")
    assert bot_module.count_queued_sms("personal") == 1
    assert bot_module.ack_inbound_sms(f"ack-{stanza_id}") is True
    assert bot_module.count_queued_sms("personal") == 0


def test_on_receipt_stanza_clears_queued_sms(isolated_db, monkeypatch):
    monkeypatch.setattr(bot_module, "TARGET_USER_JID", "user@example.org")
    line = bot_module.AALine("personal", "+447700900001", "user1", "pass1")
    bot = bot_module.SMSComponentBot(line, "secret", "127.0.0.1", 5347)

    stanza_id = bot_module.enqueue_inbound_sms("personal", "+447700900123", "Hello receipt")
    assert bot_module.count_queued_sms("personal") == 1

    msg = bot.make_message(mfrom="user@example.org/Cheogram", mto="+447700900123@sms-personal.example.org")
    rec = bot_module.ET.Element(f"{{{bot_module.RECEIPTS_NS}}}received")
    rec.attrib["id"] = stanza_id
    msg.xml.append(rec)

    bot._on_receipt_stanza(msg)
    assert bot_module.count_queued_sms("personal") == 0


def test_on_receipt_stanza_clears_gateway_ack_probe(isolated_db, monkeypatch):
    monkeypatch.setattr(bot_module, "TARGET_USER_JID", "user@example.org")
    line = bot_module.AALine("personal", "+447700900001", "user1", "pass1")
    bot = bot_module.SMSComponentBot(line, "secret", "127.0.0.1", 5347)

    stanza_id = bot_module.enqueue_inbound_sms("personal", "+447700900999", "Unknown sender")
    assert bot_module.count_queued_sms("personal") == 1

    msg = bot.make_message(mfrom="user@example.org/Cheogram", mto="sms-personal.example.org")
    rec = bot_module.ET.Element(f"{{{bot_module.RECEIPTS_NS}}}received")
    rec.attrib["id"] = f"ack-{stanza_id}"
    msg.xml.append(rec)

    bot._on_receipt_stanza(msg)
    assert bot_module.count_queued_sms("personal") == 0


def test_on_receipt_stanza_ignores_unauthorized_sender(isolated_db, monkeypatch):
    monkeypatch.setattr(bot_module, "TARGET_USER_JID", "user@example.org")
    line = bot_module.AALine("personal", "+447700900001", "user1", "pass1")
    bot = bot_module.SMSComponentBot(line, "secret", "127.0.0.1", 5347)

    stanza_id = bot_module.enqueue_inbound_sms("personal", "+447700900123", "Protected SMS")

    msg = bot.make_message(mfrom="attacker@evil.example.org/res", mto="+447700900123@sms-personal.example.org")
    rec = bot_module.ET.Element(f"{{{bot_module.RECEIPTS_NS}}}received")
    rec.attrib["id"] = stanza_id
    msg.xml.append(rec)

    bot._on_receipt_stanza(msg)
    assert bot_module.count_queued_sms("personal") == 1
