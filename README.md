# AAISP Voice & SMS to XMPP Bridge (`aa-xmpp-bridge`)

A [`community-scripts`](https://github.com/community-scripts)-compatible installer (supporting both **Proxmox VE LXC containers** and **standalone Debian/Ubuntu VPS or bare-metal servers**) that deploys a self-hosted **multi-line XMPP/Jingle-to-SIP voice and SMS gateway** for **Andrews & Arnold (AAISP)** VoIP lines.

By combining a sidecar **Prosody** XMPP federation server, **coturn** STUN/TURN relay, **[`cheogram-sip`](https://sip.cheogram.com/)** (Asterisk Jingle-to-SIP bridge), an asynchronous Python SMS bridge (`slixmpp`, `aiohttp`, `phonenumbers`), and **`cloudflared`** on a single Debian 13 (or Debian 12 / Ubuntu 24.04+) host, each UK contact gets a **single unified chat thread** in **Cheogram** (for example, `+447700900000@personal.sip.example.co.uk` or `+442079460000@personal.sip.example.co.uk`). You can send and receive SMS messages as well as make and receive native phone calls inside the exact same conversation, without migrating your primary XMPP account or keeping a separate SIP app installed.

---

## Screenshots

| Unified SMS + Voice Thread | Gateway Bot Commands (1) |
| :---: | :---: |
| <img src="docs/images/cheogram-unified-chat.png" alt="Unified SMS and Voice conversation thread in Cheogram" width="250"> | <img src="docs/images/cheogram-bot-commands-1.png" alt="Cheogram gateway bot command responses (1)" width="250"> |

| Gateway Bot Commands (2) | Healthcheck with XMPP alerts |
| :---: | :---: |
| <img src="docs/images/cheogram-bot-commands-2.png" alt="Cheogram gateway bot command responses (2)" width="250"> | <img src="docs/images/cheogram-health-alerts.png" alt="Healthcheck with XMPP alerts" width="250"> |


---

## How It Works

```text
┌───────────────────┐   Jingle & XMPP Chat    ┌───────────────────────────────────────────────┐
│  Android Phone    │ ◄─────────────────────► │  Your Primary XMPP Server                     │
│  (Cheogram App)   │   (via coturn TURN)     │  (hosts TARGET_USER_JID)                      │
└───────────────────┘                         └───────────────────────┬───────────────────────┘
                                                                      │ XMPP Federation (s2s:5269)
                                                                      ▼
┌───────────────────┐   SIP / RTP (UDP)       ┌───────────────────────────────────────────────┐
│  AAISP VoIP       │ ◄─────────────────────► │  Host / Proxmox LXC (aa-xmpp-bridge)          │
│  voiceless.aa.    │                         │  • Prosody (<alias>.<SIP_DOMAIN>)             │
│  net.uk           │                         │    └─ mod_unified_pstn (routes voice & SMS)    │
└───────────────────┘                         │  • cheogram-sip-<alias> (1 container/line)    │
                                              │  • coturn (STUN/TURN media relay)             │
┌───────────────────┐   HTTPS API & Webhook   │  • sms-xmpp-bridge (Python XMPP component)    │
│  AAISP SMS API    │ ◄─────────────────────► │  • cloudflared (inbound SMS tunnel)           │
│  sms.aa.net.uk    │   (via Cloudflare)      └───────────────────────────────────────────────┘
└───────────────────┘
```

* **Keep your existing XMPP identity:** Stay logged into Cheogram with your current XMPP account (`TARGET_USER_JID`). Prosody runs purely as a federated gateway domain.
* **Unified SMS and voice threads:** Prosody's `mod_unified_pstn` module routes Jingle call signalling to `cheogram-sip` and text messages to the local `sms-<alias>.<SIP_DOMAIN>` component, presenting both under a single contact JID (`+44...@<alias>.<SIP_DOMAIN>`).
* **Offline SMS queuing and delivery receipts:** Incoming SMS webhooks are persisted in a local SQLite queue and sent with XEP-0184 delivery receipt requests (`urn:xmpp:receipts`). If all XMPP clients are offline or a public home server rejects messages from unsubscribed numbers while offline, the bridge holds the SMS and flushes the queue automatically as soon as your client reconnects (auto-expiring unacknowledged entries after 14 days).
* **Multi-line support:** Each configured line (`personal`, `work`, etc.) registers as its own XMPP gateway (`<alias>.<SIP_DOMAIN>`) and appears as a separate selectable Calling Account in Android's native dialer.
* **Built-in NAT traversal:** `coturn` runs locally on port `3478` and is advertised via XEP-0215 (`external_services`) so your phone can relay audio across 4G/5G carrier NATs, while Asterisk uses an external STUN server on port `443` (`stun.nextcloud.com`, least likely to be firewall-blocked) to discover its public IP without conflicting with `coturn` on `3478`.
* **Spending and premium-rate controls:** Before sending an SMS, the bridge previews the sending line, destination number, number of SMS parts and estimated cost (3.6p per part), warns about Unicode and emoji encoding, converts supported smart punctuation to GSM-7, accepts valid UK numbers (`01`, `02`, `03`, `07`, `080`, `084`, `087`) while blocking non-UK and `09` premium-rate numbers, limits messages to four parts and caps sending at 30 SMS per hour.
* **Security:** Secrets are stored in a root-only environment file (`/etc/aa-xmpp-bridge/secrets.env`). Webhook tokens are checked in constant time, presence subscriptions and commands are restricted to `TARGET_USER_JID`, and OMEMO-encrypted stanzas receive a plain-text warning.
* **Automated health monitoring and XMPP alerts:** A `systemd` timer (`aa-bridge-healthcheck.timer`) runs every 5 minutes to verify Prosody, `coturn`, `sms-xmpp-bridge`, `cloudflared`, and all `cheogram-sip-<alias>` containers. It also monitors AAISP SIP trunk registrations, Asterisk XMPP component links, offline SMS queue depth (> 25 messages), root disk usage (≥ 85%), and TLS certificate expiry (< 14 days). Once any check fails **two consecutive times**, the bridge sends deduplicated failure and recovery alerts straight to your Cheogram gateway thread.

---

## Prerequisites

### 1. AAISP VoIP and SMS Credentials
From your [AAISP Control Pages](https://control.aa.net.uk/), retrieve the credentials for each VoIP line you want to connect:
* **SIP Host:** `voiceless.aa.net.uk`
* **User / Number:** Your number in `+44...` format (for example, `+441344400999` or `+447700900000`)
* **Password:** Your VoIP line password (ensure an outgoing SMS password is enabled on the line's control page; if your SIP and SMS passwords match, a single `AA_LINE_<N>_PASSWORD` covers both)

### 2. DNS Records
Choose a base subdomain for your gateway (for example, `sip.example.co.uk`) and create the following DNS records pointing to your public IPv4 (and optional IPv6) address:

| Type | Name | Value / Target | Purpose |
| :--- | :--- | :--- | :--- |
| `A` | `sip.example.co.uk` | `<Your Public IPv4>` | Primary gateway host |
| `CNAME` | `*.sip.example.co.uk` | `sip.example.co.uk` | Covers `<alias>.*`, `asterisk-<alias>.*`, and `turn.*` |
| `SRV` | `_xmpp-server._tcp.personal.sip.example.co.uk` | `0 5 5269 sip.example.co.uk.` | XMPP federation for Line 1 (`personal`) |
| `SRV` | `_xmpp-server._tcp.asterisk-personal.sip.example.co.uk` | `0 5 5269 sip.example.co.uk.` | Jingle media federation for Line 1 (`personal`) |
| `SRV` | `_xmpp-server._tcp.work.sip.example.co.uk` | `0 5 5269 sip.example.co.uk.` | XMPP federation for Line 2 (`work`, if used) |
| `SRV` | `_xmpp-server._tcp.asterisk-work.sip.example.co.uk` | `0 5 5269 sip.example.co.uk.` | Jingle media federation for Line 2 (`work`, if used) |

*(Note: Ensure Cloudflare proxy / "orange cloud" is **disabled / DNS-only** on the `A` and `CNAME` records. Cloudflare's HTTP proxy will block XMPP `5269` and UDP voice traffic.)*

### 3. Router Port Forwarding & Firewall Hardening
Forward the following ports on your router (or allow them in your VPS cloud firewall / `ufw`) to your Proxmox LXC container's LAN IP or VPS public interface:

| Port(s) | Protocol | Source IP Restriction | Service |
| :--- | :--- | :--- | :--- |
| `5060`, `5062`, ... | UDP | **AAISP SIP Ranges only** *(see below)* | Asterisk SIP signalling (`5060` for Line 1, incrementing by `+2` per additional line) |
| `5269` | TCP | Any | Prosody XMPP server-to-server (s2s) federation |
| `3478` | TCP & UDP | Any | `coturn` STUN / TURN |
| `5349` | TCP | Any | `coturn` TURNS (TLS) |
| `10000–19999` | UDP | Any | Asterisk RTP / SRTP voice media (`1,000` ports per configured line, up to 10 lines) |
| `20000–25000` | UDP | Any | `coturn` TURN media relay range |
| `80` | TCP | Any | Let's Encrypt HTTP-01 challenge *(not needed if using `CF_DNS_API_TOKEN`)* |

> **Multi-Line Port Allocation:**
> Each configured `AA_LINE_<N>` container binds to dedicated sequential ports:
> * **SIP Signalling (UDP):** Starts at `5060` for Line 1 (`personal`) and increments by **2** for each additional line (`5060`, `5062`, `5064`, etc.). Forward/allow each active SIP port individually rather than opening a range.
> * **RTP Media (UDP):** Allocates **1,000 ports** per line starting at `10000` (`10000–10999` for Line 1, `11000–11999` for Line 2, etc.). Allowing `10000–19999` covers up to 10 lines.
>
> **Router & Firewall Best Practices:**
> * **Disable SIP ALG / SIP Conntrack:** If behind NAT, turn off SIP ALG (or SIP conntrack modules on UniFi gateways) so your router does not rewrite SIP `Contact` headers or drop inbound `INVITE` packets.
> * **Restrict SIP Ports (`5060`, `5062`, ...) to AAISP:** To block automated SIP scanners while allowing all AAISP VoIP gateways, restrict the source IP on your SIP rules to the official [AAISP VoIP Firewall](https://support.aa.net.uk/VoIP_Firewall) ranges, which are currently:
>   * **IPv4:** `81.187.30.0/24` (`81.187.30.110–81.187.30.119`), `90.155.3.0/24`, and `90.155.103.0/24`
>   * **IPv6** *(if enabled)*: `2001:8b0:0:30::5060:0/112` and `2001:8b0:5060::/48`
> * **Optional — Lock Outbound Registration IP:** If you only ever register from a single static public IP (and never connect remote SIP handsets or mobile SIP apps directly to `voiceless.aa.net.uk`), you can restrict each SIP login's **IP access list** in the AAISP Control Pages (`https://control.aa.net.uk/`) to that static IP (see [AAISP VoIP Security](https://support.aa.net.uk/VoIP_Security)). Leave this unset if you want to register backup SIP clients from other networks or mobile data.

### 4. Cloudflare Tunnel (for Inbound SMS Webhooks)
Because `cloudflared` runs locally and binds the SMS webhook to `127.0.0.1:8080`, you do not need to expose port `8080` publicly:
1. Sign in to the [Cloudflare Zero Trust Dashboard](https://dash.cloudflare.com/) and go to **Networks** > **Tunnels**.
2. Select **Create a tunnel**, choose **Cloudflared** and name it (for example, `aa-xmpp-bridge`).
3. Copy the connector token shown on the installation page to enter during setup.
4. Add a **Published application** route:
   * **Subdomain:** `sms`
   * **Domain:** `example.co.uk`
   * **Path:** `webhook` (recommended, so only `/webhook` is routed to the service)
   * **Service type:** `HTTP`
   * **URL:** `http://127.0.0.1:8080`

Do not place a Cloudflare Access login policy in front of `https://sms.example.co.uk/webhook`, as AAISP's automated webhook requests cannot complete interactive authentication.

---

## Installation

You can deploy **AA-XMPP-Bridge** either as an isolated **Proxmox VE LXC container** or directly onto a **Debian / Ubuntu VPS or bare-metal server**.

### Option 1: Proxmox VE (LXC Container)

Run the following command in your **Proxmox VE host shell** to create and provision a Debian 13 LXC container:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/aliicex/aa-xmpp-bridge/main/ct/aa-xmpp-bridge.sh)"
```

#### Container Specifications
* **OS:** Debian 13 (unprivileged LXC with `nesting=1` enabled for Docker)
* **Resources:** 2 vCPU, 1536 MB RAM, 10 GB Disk

### Option 2: VPS / Bare Metal (Debian or Ubuntu)

Run the following command as `root` on a fresh **Debian 13** (or Debian 12 / Ubuntu 24.04+) server:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/aliicex/aa-xmpp-bridge/main/standalone.sh)"
```

### What Happens During Installation
* Random internal secrets (`SIP_COMPONENT_SECRET`, `ASTERISK_COMPONENT_SECRET`, `SMS_COMPONENT_SECRET`, `TURN_SECRET`, and `WEBHOOK_TOKEN`) are generated and saved to `/etc/aa-xmpp-bridge/secrets.env`.
* You will be prompted for your Cloudflare Tunnel token. Press **Enter** to skip this step and run `cloudflared service install <TOKEN>` later if preferred.

---

## Post-Install Configuration

1. **Access the environment:**
   * **Proxmox VE:** Enter the newly created container from your Proxmox host:
     ```bash
     pct enter <CTID>
     ```
   * **VPS / Bare Metal:** You are already in the target shell.

2. **Edit `/etc/aa-xmpp-bridge/secrets.env`:**
   ```bash
   nano /etc/aa-xmpp-bridge/secrets.env
   ```
   Fill in your base subdomain, primary XMPP account, and one or more AAISP lines (`AA_LINE_1_*`, `AA_LINE_2_*`, etc.). See `.env.example` for the full reference:
   ```dotenv
   SIP_DOMAIN=sip.example.co.uk
   TARGET_USER_JID=user@yourserver.im
   LETSENCRYPT_EMAIL=you@example.co.uk

   # Optional: Cloudflare API token (Zone:DNS:Edit) for automated DNS-01 TLS certs
   CF_DNS_API_TOKEN=

   # Public STUN server (host:port) for Asterisk Jingle ICE discovery
   # Fallback: stun.l.google.com:19302
   STUN_SERVER=stun.nextcloud.com:443

   # Default outbound SMS line alias (fallback for unmatched inbound numbers)
   DEFAULT_LINE=personal

   # Line 1 (Shared Voice SIP + SMS API)
   AA_LINE_1_ALIAS=personal
   AA_LINE_1_HOST=voiceless.aa.net.uk
   AA_LINE_1_USERNAME=+44XXXXXXXXXX
   AA_LINE_1_PASSWORD=your_aa_password
   AA_LINE_1_NUMBER=+44XXXXXXXXXX
   AA_LINE_1_ORIGINATOR=

   # Line 2 (Optional; add AA_LINE_3_*, etc. as needed)
   # AA_LINE_2_ALIAS=work
   # AA_LINE_2_HOST=voiceless.aa.net.uk
   # AA_LINE_2_USERNAME=+44YYYYYYYYYY
   # AA_LINE_2_PASSWORD=your_second_aa_password
   # AA_LINE_2_NUMBER=+44YYYYYYYYYY
   # AA_LINE_2_ORIGINATOR=
   ```

   *(Note: `STUN_SERVER` intentionally avoids port `3478` so Asterisk's Jingle ICE discovery never conflicts with your local `coturn` service listening on `3478` on the same host. `stun.nextcloud.com:443` is preferred because port `443` is least likely to be blocked by restrictive ISP or corporate firewalls; if you need an alternative, browse the [Always Online STUN server list](https://github.com/pradt2/always-online-stun) and choose an entry that does not use port `3478`.)*

3. **Apply the configuration and issue TLS certificates:**
   ```bash
   aa-bridge-apply
   ```
   This obtains Let's Encrypt SAN certificates for all configured lines, configures Prosody and `coturn`, imports TLS certificates, starts an isolated `cheogram-sip-<alias>` container per line, and restarts `sms-xmpp-bridge`.

4. **Configure the AAISP Control Pages:**
   Sign in to the [AAISP Control Pages](https://control.aa.net.uk) and open the VoIP settings for each configured number:
   * Set the **Inbound SMS Target** to:
     ```text
     https://sms.example.co.uk/webhook?token=YOUR_WEBHOOK_TOKEN
     ```
     Replace `YOUR_WEBHOOK_TOKEN` with the `WEBHOOK_TOKEN` value in `/etc/aa-xmpp-bridge/secrets.env`.
   * Set a monthly outbound call and SMS spending limit on each number as an account-level backstop alongside the bridge's built-in limits.

---

## Setting Up Cheogram and Daily Usage

### 1. Register the Gateway in Cheogram (Android)
1. Open **Cheogram** on your Android device.
2. Start a new chat with each configured gateway JID (for example, `personal.sip.example.co.uk` and `work.sip.example.co.uk`) and accept the presence subscription request.
3. Cheogram will detect each gateway's `jabber:iq:gateway` capability and prompt you to **enable Calling Account / Phone integration**.
4. Open Android's **Phone app > Settings > Calling accounts** (or follow Cheogram's prompt) and toggle your new gateway accounts **ON**.

### 2. Making and Receiving Calls
* **From Android's native Phone keypad:** Dial any UK number (for example, `07700900000` or `+447700900000`) and select your Cheogram line (`personal.sip.example.co.uk` or `work.sip.example.co.uk`) when prompted.
* **Directly inside Cheogram:** Open a chat thread with `+447700900000@personal.sip.example.co.uk` and tap the **Phone (Call)** icon in the top-right toolbar.
* **Inbound calls:** Incoming calls to any configured AAISP number ring your Android device natively through Cheogram, including over 4G/5G mobile data.

### 3. Sending and Receiving SMS
* **Direct contact chat:** Open **Cheogram** (or another XMPP client) and send a message to `<UK-number>@<alias>.<SIP_DOMAIN>` (for example, `+447700900000@personal.sip.example.co.uk` or `02079460000@personal.sip.example.co.uk`). Turn off OMEMO or PGP encryption for SMS contact chats, as standard SMS is unencrypted.
* **One-step root command:** Send `message <UK number> <text>` directly to the root gateway JID (`<alias>.<SIP_DOMAIN>`), such as:
  ```text
  message 020 7946 0000 Running 5 mins late
  ```
  The bridge stages the SMS in that contact's thread and replies with a tappable `xmpp:` link to open the chat and confirm.
* **Confirmation and bill protection:** Non-UK numbers and `09` premium-rate numbers are blocked. Before sending, the bridge displays the sending line, destination number, SMS part count, estimated cost (3.6p per part) and any Unicode or emoji warning. Reply `y` within 60 seconds to confirm, or `n` to cancel.
* **Inbound SMS:** Incoming texts arrive straight inside that sender's unified chat thread (`+44...@<alias>.<SIP_DOMAIN>` or `<senderID>@<alias>.<SIP_DOMAIN>`).

### 4. Gateway Commands
Send any of these commands directly to the root gateway JID (`<alias>.<SIP_DOMAIN>`, such as `personal.sip.example.co.uk`):
* `message <UK number>`: Get a tappable `xmpp:` link to start a chat with that UK number.
* `message <UK number> <text>`: Stage an outbound SMS directly in that contact's thread and get a tappable `xmpp:` link to confirm it.
* `lines`: List all configured phone lines, their numbers and their unified gateway JIDs.
* `status`: Check whether any per-contact SMS confirmations are currently pending.
* `help`: Display a summary of usage and commands.

---

## Adding Additional Lines (Multi-Line Setup)

You can host multiple AAISP lines (`personal`, `work`, etc.) on the same host:

1. **Add DNS SRV records** for the new alias (for example, `work`):
   * `_xmpp-server._tcp.work.sip.example.co.uk` -> `0 5 5269 sip.example.co.uk.`
   * `_xmpp-server._tcp.asterisk-work.sip.example.co.uk` -> `0 5 5269 sip.example.co.uk.`
   *(Your existing `*.sip.example.co.uk` wildcard `CNAME` already covers the hostnames.)*
2. **Uncomment `AA_LINE_2_*`** (or add `AA_LINE_3_*`, etc.) in `/etc/aa-xmpp-bridge/secrets.env`:
   ```dotenv
   AA_LINE_2_ALIAS=work
   AA_LINE_2_HOST=voiceless.aa.net.uk
   AA_LINE_2_USERNAME=+44YYYYYYYYYY
   AA_LINE_2_PASSWORD=your_second_aa_password
   AA_LINE_2_NUMBER=+44YYYYYYYYYY
   AA_LINE_2_ORIGINATOR=
   ```
   *(If the second number is a presentation number sharing the same AAISP VoIP login as Line 1, enter Line 1's `USERNAME` and `PASSWORD` and set `AA_LINE_2_ORIGINATOR` to the second number.)*
3. **Reapply the configuration** to expand the TLS certificate, update Prosody, start the additional `cheogram-sip-<alias>` container and reload the SMS bridge:
   ```bash
   aa-bridge-apply
   ```
4. **Configure the AAISP Control Pages:** Set the new number's **Inbound SMS Target** to the same `https://sms.example.co.uk/webhook?token=YOUR_WEBHOOK_TOKEN` URL.
5. **Register in Cheogram:** Start a new chat with `work.sip.example.co.uk` and enable its Calling Account in Android's Phone settings.

---

## Maintenance, Updates and Diagnostics

* **Update OS packages, pull latest `cheogram-sip` image and deploy latest SMS bridge release:**
  * **Proxmox VE (LXC):** Run `update` inside the container shell (or via Proxmox VE's update command), which executes `update_script` in `ct/aa-xmpp-bridge.sh`.
  * **VPS / Bare Metal:** Run `aa-bridge-update` as `root` (or re-run `standalone.sh`).
* **Reapply changes after editing `secrets.env`:**
  ```bash
  aa-bridge-apply
  ```
  *(Pass `--skip-certbot` if you have not added or renamed any line aliases.)*
* **Run or inspect the automated healthcheck:**
  ```bash
  /usr/local/bin/aa-bridge-healthcheck
  systemctl status aa-bridge-healthcheck.timer
  journalctl -u aa-bridge-healthcheck -n 20
  ```
* **Inspect service logs:**
  ```bash
  journalctl -u sms-xmpp-bridge -f
  journalctl -u prosody -u coturn -f
  docker logs -f cheogram-sip-<alias>
  ```
  *(Security note: Webhook request URLs include your webhook token. Redact tokens from HTTP logs before sharing.)*
* **Asterisk CLI diagnostics:**
  ```bash
  docker exec cheogram-sip-<alias> asterisk -rx "sip show registry"
  docker exec cheogram-sip-<alias> asterisk -rx "xmpp show connections"
  docker exec cheogram-sip-<alias> asterisk -rx "sip show peers"
  docker exec cheogram-sip-<alias> asterisk -rx "sip show settings" | grep -E "Externaddr|Localnet|NAT"
  docker exec cheogram-sip-<alias> cat /etc/asterisk/rtp.conf
  docker exec cheogram-sip-<alias> asterisk -rx "core show channels"
  ```
* **Inspect or clear the offline inbound SMS queue:**
  ```bash
  sqlite3 /var/lib/sms-xmpp-bridge/bridge.sqlite3 "SELECT stanza_id, line_alias, sender_node, datetime(received_at, 'unixepoch') FROM inbound_sms_queue;"
  sqlite3 /var/lib/sms-xmpp-bridge/bridge.sqlite3 "DELETE FROM inbound_sms_queue;"
```

---

## Related Projects
* [`singpolyma/cheogram-sip`](https://sip.cheogram.com/) : Upstream mobile-friendly XMPP/Jingle-to-SIP gateway powering JMP.chat.
* [`Cheogram`](https://cheogram.com) : Extensible XMPP client with native Android phone dialer integration.
