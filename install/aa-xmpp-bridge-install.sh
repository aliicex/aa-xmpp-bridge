#!/usr/bin/env bash

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Prosody, coturn, Certbot, Docker, and Base Tools"
$STD apt-get install -y \
  prosody \
  coturn \
  certbot \
  python3-certbot-dns-cloudflare \
  dnsutils \
  docker.io \
  curl \
  gnupg \
  openssl \
  ca-certificates
systemctl enable -q --now docker
msg_ok "Installed Core Packages"

msg_info "Installing uv"
curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="/usr/local/bin" sh >/dev/null 2>&1
msg_ok "Installed uv"

msg_info "Installing cloudflared"
mkdir -p /usr/share/keyrings
chmod 0755 /usr/share/keyrings
curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" >/etc/apt/sources.list.d/cloudflared.list
$STD apt-get update
$STD apt-get install -y cloudflared
msg_ok "Installed cloudflared"

msg_info "Deploying SMS-XMPP-Bridge"
fetch_and_deploy_gh_release "aa-xmpp-bridge" "aliicex/aa-xmpp-bridge" "tarball"
cd /opt/aa-xmpp-bridge || exit
$STD uv venv .venv
$STD uv pip install --python .venv/bin/python slixmpp aiohttp python-dotenv phonenumbers
mkdir -p /var/lib/sms-xmpp-bridge
chmod 700 /var/lib/sms-xmpp-bridge
msg_ok "Deployed SMS-XMPP-Bridge"

msg_info "Configuring Unified Secrets Template"
mkdir -p /etc/aa-xmpp-bridge
chmod 700 /etc/aa-xmpp-bridge

SIP_COMP_SECRET=$(random_password 32)
ASTERISK_COMP_SECRET=$(random_password 32)
SMS_COMP_SECRET=$(random_password 32)
TURN_SHARED_SECRET=$(random_password 32)
GENERATED_WEBHOOK_TOKEN=$(random_password 32)

cat <<EOF >/etc/aa-xmpp-bridge/secrets.env
# Base Subdomain for Your Unified Gateway
# Voice registers as <alias>.<SIP_DOMAIN>, SMS component as sms-<alias>.<SIP_DOMAIN>
SIP_DOMAIN=

# Primary XMPP JID (your existing Cheogram account)
TARGET_USER_JID=

# Email for Let's Encrypt TLS certificate expiry notices
LETSENCRYPT_EMAIL=

# Optional: Cloudflare API Token (Zone:DNS:Edit) for automated DNS-01 TLS certs
# Leave blank to use standalone HTTP-01 on port 80 instead
CF_DNS_API_TOKEN=

# Default Outbound SMS Line Alias (fallback for unmatched inbound numbers)
DEFAULT_LINE=personal

# AAISP Credentials — Line 1 (Shared Voice SIP + SMS API)
AA_LINE_1_ALIAS=personal
AA_LINE_1_HOST=voiceless.aa.net.uk
AA_LINE_1_USERNAME=
AA_LINE_1_PASSWORD=
AA_LINE_1_NUMBER=
AA_LINE_1_ORIGINATOR=

# AAISP Credentials — Line 2 (Presentation Number or Second Trunk)
# AA_LINE_2_ALIAS=work
# AA_LINE_2_HOST=voiceless.aa.net.uk
# AA_LINE_2_USERNAME=
# AA_LINE_2_PASSWORD=
# AA_LINE_2_NUMBER=
# AA_LINE_2_ORIGINATOR=

# Local Prosody XEP-0114 Connection (co-located in this container)
COMPONENT_HOST=127.0.0.1
COMPONENT_PORT=5347

# Auto-generated internal component, TURN, and webhook secrets (do not share)
SIP_COMPONENT_SECRET=$SIP_COMP_SECRET
ASTERISK_COMPONENT_SECRET=$ASTERISK_COMP_SECRET
SMS_COMPONENT_SECRET=$SMS_COMP_SECRET
TURN_SECRET=$TURN_SHARED_SECRET
WEBHOOK_TOKEN=$GENERATED_WEBHOOK_TOKEN
EOF
chmod 600 /etc/aa-xmpp-bridge/secrets.env
msg_ok "Configured Unified Secrets Template"

msg_info "Creating SMS-XMPP-Bridge Systemd Service"
cat <<'EOF' >/etc/systemd/system/sms-xmpp-bridge.service
[Unit]
Description=SMS to XMPP Bridge Bot
After=network-online.target prosody.service
Wants=network-online.target prosody.service

[Service]
Type=simple
WorkingDirectory=/opt/aa-xmpp-bridge
EnvironmentFile=/etc/aa-xmpp-bridge/secrets.env
ExecStart=/opt/aa-xmpp-bridge/.venv/bin/python /opt/aa-xmpp-bridge/src/bot.py
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/var/lib/sms-xmpp-bridge

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q sms-xmpp-bridge
msg_ok "Created SMS-XMPP-Bridge Systemd Service"

msg_info "Installing aa-bridge-apply Helper"
cat <<'EOF' >/usr/local/bin/aa-bridge-apply
#!/usr/bin/env bash
set -euo pipefail

SECRETS_FILE="/etc/aa-xmpp-bridge/secrets.env"
if [[ ! -f "$SECRETS_FILE" ]]; then
  echo "Error: $SECRETS_FILE not found." >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "$SECRETS_FILE"
set +a

for var in SIP_DOMAIN TARGET_USER_JID LETSENCRYPT_EMAIL SIP_COMPONENT_SECRET ASTERISK_COMPONENT_SECRET SMS_COMPONENT_SECRET TURN_SECRET WEBHOOK_TOKEN; do
  if [[ -z "${!var:-}" ]]; then
    echo "Error: $var is empty in $SECRETS_FILE" >&2
    exit 1
  fi
done

mapfile -t LINE_INDICES < <(
  compgen -v | sed -nE 's/^AA_LINE_([0-9]+)_(ALIAS|HOST|USERNAME|PASSWORD)$/\1/p' | sort -nu
)

if ((${#LINE_INDICES[@]} == 0)); then
  echo "Error: No AA_LINE_1_* entries found in $SECRETS_FILE" >&2
  exit 1
fi

declare -a LINE_ALIASES=()
declare -a LINE_HOSTS=()
declare -a LINE_USERS=()
declare -a LINE_PASSWORDS=()

for idx in "${LINE_INDICES[@]}"; do
  alias_var="AA_LINE_${idx}_ALIAS"
  host_var="AA_LINE_${idx}_HOST"
  user_var="AA_LINE_${idx}_USERNAME"
  pass_var="AA_LINE_${idx}_PASSWORD"

  alias_val="${!alias_var:-}"
  host_val="${!host_var:-voiceless.aa.net.uk}"
  user_val="${!user_var:-}"
  pass_val="${!pass_var:-}"

  if [[ -z "$alias_val" || -z "$user_val" || -z "$pass_val" ]]; then
    echo "Error: AA_LINE_${idx}_* must define ALIAS, USERNAME, and PASSWORD" >&2
    exit 1
  fi
  if [[ ! "$alias_val" =~ ^[a-z0-9][a-z0-9-]{0,19}$ ]]; then
    echo "Error: Invalid line alias '$alias_val'" >&2
    exit 1
  fi

  LINE_ALIASES+=("$alias_val")
  LINE_HOSTS+=("$host_val")
  LINE_USERS+=("$user_val")
  LINE_PASSWORDS+=("$pass_val")
done

TURN_DOMAIN="turn.${SIP_DOMAIN}"

PUBLIC_IPV4="$(dig +short A "$SIP_DOMAIN" | awk '/^[0-9.]+$/ { print; exit }')"
if [[ -z "$PUBLIC_IPV4" ]]; then
  echo "Error: Could not resolve an IPv4 A record for $SIP_DOMAIN" >&2
  exit 1
fi

PUBLIC_IPV6="$(dig +short AAAA "$SIP_DOMAIN" | awk '/:/ { print; exit }')"
if [[ -n "$PUBLIC_IPV6" ]]; then
  EXTERNAL_ADDRESSES="{ \"${PUBLIC_IPV4}\", \"${PUBLIC_IPV6}\" }"
else
  echo "No IPv6 AAAA record for $SIP_DOMAIN; using IPv4 only."
  EXTERNAL_ADDRESSES="{ \"${PUBLIC_IPV4}\" }"
fi

PRIMARY_IFACE="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')"
LOCAL_IPV4="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')"
LOCAL_SUBNET="$(ip -4 route show dev "$PRIMARY_IFACE" proto kernel scope link | awk '{print $1; exit}')"
if [[ -z "$LOCAL_IPV4" || -z "$LOCAL_SUBNET" ]]; then
  echo "Error: Could not detect LXC LAN IPv4 or subnet." >&2
  exit 1
fi

LOCAL_IPV6="$(ip -6 addr show dev "$PRIMARY_IFACE" scope global 2>/dev/null | awk '/inet6/ {sub(/\/.*/, "", $2); print $2; exit}')"
COTURN_EXT_IPV6=""
if [[ -n "$PUBLIC_IPV6" && -n "$LOCAL_IPV6" ]]; then
  COTURN_EXT_IPV6="external-ip=${PUBLIC_IPV6}/${LOCAL_IPV6}"
elif [[ -n "$PUBLIC_IPV6" ]]; then
  COTURN_EXT_IPV6="external-ip=${PUBLIC_IPV6}"
fi

CERT_DOMAINS=(-d "$SIP_DOMAIN" -d "$TURN_DOMAIN")
for alias_val in "${LINE_ALIASES[@]}"; do
  CERT_DOMAINS+=(-d "${alias_val}.${SIP_DOMAIN}" -d "asterisk-${alias_val}.${SIP_DOMAIN}")
done

if [[ "${1:-}" != "--skip-certbot" ]]; then
  echo "==> Obtaining/renewing TLS certificates..."
  if [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
    CF_INI="/etc/aa-xmpp-bridge/cloudflare.ini"
    printf 'dns_cloudflare_api_token = %s\n' "$CF_DNS_API_TOKEN" >"$CF_INI"
    chmod 600 "$CF_INI"
    PYTHONWARNINGS="ignore::PendingDeprecationWarning" certbot certonly --non-interactive --agree-tos --expand \
      --email "$LETSENCRYPT_EMAIL" \
      --dns-cloudflare \
      --dns-cloudflare-credentials "$CF_INI" \
      --dns-cloudflare-propagation-seconds 20 \
      "${CERT_DOMAINS[@]}"
  else
    certbot certonly --non-interactive --agree-tos --expand \
      --email "$LETSENCRYPT_EMAIL" \
      --standalone \
      "${CERT_DOMAINS[@]}"
  fi
fi

echo "==> Installing Prosody unified SMS+Voice routing module..."
mkdir -p /usr/local/lib/prosody-modules
cat <<'LUA' >/usr/local/lib/prosody-modules/mod_unified_pstn.lua
local jid = require "util.jid";

local host = module:get_host();
local role = module:get_option_string("unified_role");
local peer_host = module:get_option_string("unified_peer_host");
local allowed_user = module:get_option_string("unified_target_jid");

if not role or not peer_host or not allowed_user then
    module:log("warn", "mod_unified_pstn missing unified_role, unified_peer_host, or unified_target_jid; disabled");
    return;
end

if role == "voice" then
    local function route_outbound(event)
        local stanza = event.stanza;

        local jmi_ns = "urn:xmpp:jingle-message:0";
        for _, name in ipairs({
            "propose", "proceed", "accept", "reject",
            "retract", "finish", "ringing", "left"
        }) do
            if stanza:get_child(name, jmi_ns) then
                return;
            end
        end

        if jid.bare(stanza.attr.from) ~= allowed_user then
            return;
        end
        local node, to_host, resource = jid.split(stanza.attr.to);
        if to_host == host then
            stanza.attr.to = jid.join(node, peer_host, resource);
            module:send(stanza);
            return true;
        end
    end

    module:hook("message/bare", route_outbound, 100);
    module:hook("message/full", route_outbound, 100);
    module:hook("message/host", route_outbound, 100);
elseif role == "sms" then
    local function route_inbound(event)
        local stanza = event.stanza;
        local node, from_host, resource = jid.split(stanza.attr.from);
        if from_host == host or not from_host then
            stanza.attr.from = jid.join(node, peer_host, resource);
            local voice_env = prosody.hosts[peer_host];
            if voice_env then
                voice_env.send(stanza);
                return true;
            end
        end
    end

    module:hook("route/remote", route_inbound, 200);
end
LUA

echo "==> Writing Prosody configuration for ${#LINE_ALIASES[@]} line(s)..."
cat <<PROSODY >/etc/prosody/prosody.cfg.lua
admins = { "${TARGET_USER_JID}" }

plugin_paths = { "/usr/local/lib/prosody-modules" }

modules_enabled = {
    "roster"; "saslauth"; "tls"; "dialback"; "disco";
    "carbons"; "pep"; "private"; "blocklist"; "vcard4";
    "version"; "uptime"; "time"; "ping"; "register";
    "admin_adhoc"; "s2s"; "external_services";
}

c2s_require_encryption = true
s2s_require_encryption = true
s2s_secure_auth = true

-- Both voice and SMS components run locally inside this LXC
component_ports = { 5347 }
component_interfaces = { "127.0.0.1", "::1" }

external_services = {
    {
        type = "stun";
        host = "${TURN_DOMAIN}";
        port = 3478;
    };
    {
        type = "turn";
        host = "${TURN_DOMAIN}";
        port = 3478;
        transport = "udp";
        secret = "${TURN_SECRET}";
        ttl = 86400;
    };
    {
        type = "turns";
        host = "${TURN_DOMAIN}";
        port = 5349;
        transport = "tcp";
        secret = "${TURN_SECRET}";
        ttl = 86400;
    };
}

external_addresses = ${EXTERNAL_ADDRESSES}

VirtualHost "${SIP_DOMAIN}"
    allow_registration = false

Component "alerts-${DEFAULT_LINE:-personal}.${SIP_DOMAIN}"
    component_secret = "${SMS_COMPONENT_SECRET}"
    modules_enabled = { "unified_pstn" }
    unified_role = "sms"
    unified_peer_host = "${DEFAULT_LINE:-personal}.${SIP_DOMAIN}"
    unified_target_jid = "${TARGET_USER_JID}"
PROSODY

for alias_val in "${LINE_ALIASES[@]}"; do
  cat <<COMP >>/etc/prosody/prosody.cfg.lua

Component "${alias_val}.${SIP_DOMAIN}"
    component_secret = "${SIP_COMPONENT_SECRET}"
    modules_enabled = { "unified_pstn" }
    unified_role = "voice"
    unified_peer_host = "sms-${alias_val}.${SIP_DOMAIN}"
    unified_target_jid = "${TARGET_USER_JID}"

Component "asterisk-${alias_val}.${SIP_DOMAIN}"
    component_secret = "${ASTERISK_COMPONENT_SECRET}"
    validate_from_addresses = false

Component "sms-${alias_val}.${SIP_DOMAIN}"
    component_secret = "${SMS_COMPONENT_SECRET}"
    modules_enabled = { "unified_pstn" }
    unified_role = "sms"
    unified_peer_host = "${alias_val}.${SIP_DOMAIN}"
    unified_target_jid = "${TARGET_USER_JID}"
COMP
done

prosodyctl --root cert import /etc/letsencrypt/live
systemctl enable -q --now prosody
systemctl restart prosody

echo "==> Writing coturn configuration..."
sed -i 's/^#*TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn || echo "TURNSERVER_ENABLED=1" >>/etc/default/coturn

mkdir -p /etc/coturn/certs
cp "/etc/letsencrypt/live/${SIP_DOMAIN}/fullchain.pem" /etc/coturn/certs/fullchain.pem
cp "/etc/letsencrypt/live/${SIP_DOMAIN}/privkey.pem" /etc/coturn/certs/privkey.pem
chown -R turnserver:turnserver /etc/coturn/certs
chmod 600 /etc/coturn/certs/privkey.pem

cat <<COTURN >/etc/turnserver.conf
listening-port=3478
tls-listening-port=5349
fingerprint
use-auth-secret
static-auth-secret=${TURN_SECRET}
realm=${TURN_DOMAIN}
external-ip=${PUBLIC_IPV4}/${LOCAL_IPV4}
${COTURN_EXT_IPV6}
cert=/etc/coturn/certs/fullchain.pem
pkey=/etc/coturn/certs/privkey.pem
min-port=20000
max-port=25000
no-multicast-peers
no-loopback-peers
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
COTURN

systemctl enable -q --now coturn
systemctl restart coturn

echo "==> Recreating cheogram-sip containers..."
docker ps -a --filter "name=^cheogram-sip-" -q | xargs -r docker rm -f >/dev/null
docker rm -f cheogram-sip >/dev/null 2>&1 || true
docker network rm voice-bridge-net >/dev/null 2>&1 || true

for i in "${!LINE_ALIASES[@]}"; do
  alias_val="${LINE_ALIASES[$i]}"
  host_val="${LINE_HOSTS[$i]}"
  user_val="${LINE_USERS[$i]}"
  pass_val="${LINE_PASSWORDS[$i]}"
  container_name="cheogram-sip-${alias_val}"
  loopback_ip="127.0.0.$((i + 1))"
  sip_port=$((5060 + i * 2))
  iax_port=$((4569 + i))
  rtp_start=$((10000 + i * 1000))
  rtp_end=$((10999 + i * 1000))

  echo "   -> Starting ${container_name} (${alias_val}.${SIP_DOMAIN} -> ${user_val}, SIP:${sip_port}, RTP:${rtp_start}-${rtp_end})"
  docker run -d \
    --name "$container_name" \
    --restart unless-stopped \
    --network host \
    --entrypoint /bin/sh \
    -e CONNECT_IP="127.0.0.1" \
    -e CONNECT_PORT=5347 \
    -e COMPONENT_DOMAIN="${alias_val}.${SIP_DOMAIN}" \
    -e COMPONENT_SECRET="$SIP_COMPONENT_SECRET" \
    -e ASTERISK_COMPONENT_DOMAIN="asterisk-${alias_val}.${SIP_DOMAIN}" \
    -e ASTERISK_COMPONENT_SECRET="$ASTERISK_COMPONENT_SECRET" \
    -e SIP_HOST="$host_val" \
    -e SIP_USER="$user_val" \
    -e SIP_PASSWORD="$pass_val" \
    -e SIP_JID="$TARGET_USER_JID" \
    -e LINE_LOOPBACK_IP="$loopback_ip" \
    -e LINE_SIP_PORT="$sip_port" \
    -e LINE_IAX_PORT="$iax_port" \
    -e LINE_RTP_START="$rtp_start" \
    -e LINE_RTP_END="$rtp_end" \
    -e PUBLIC_IPV4="$PUBLIC_IPV4" \
    -e STUN_SERVER="${STUN_SERVER:-stun.nextcloud.com:443}" \
    -e LOCAL_SUBNET="$LOCAL_SUBNET" \
    singpolyma/cheogram-sip:latest \
    -c '
      sed -i "s/^bindaddr.*/bindaddr = $LINE_LOOPBACK_IP/" /etc/asterisk/manager.conf
      sed -i "s/^udpbindaddr=.*/udpbindaddr=0.0.0.0:$LINE_SIP_PORT/" /etc/asterisk/sip.conf
      sed -i "s/^tcpbindaddr=.*/tcpbindaddr=0.0.0.0:$LINE_SIP_PORT/" /etc/asterisk/sip.conf
      sed -i '\''s/^allowoverlap=no/allowoverlap=no\nallowguest=no\nqualify=yes/'\'' /etc/asterisk/sip.conf
      sed -i "s/^;bindport=.*/bindport=$LINE_IAX_PORT/; s/^bindport=.*/bindport=$LINE_IAX_PORT/" /etc/asterisk/iax.conf
      grep -q "^keepalive=" /etc/asterisk/xmpp.conf || sed -i "/^\[asterisk\]/a keepalive=yes" /etc/asterisk/xmpp.conf
      awk -v jid="$SIP_JID" '\''
        /if not extension:match\("\[\^0-9\]"\) then/ {
          print "                        if not extension:match(\"[^0-9+]\") then"
          print "                                extension = \"" jid "\""
          print "                        end"
          skip=1; depth=1; next
        }
        skip {
          if ($0 ~ /if .* then/) depth++
          if ($0 ~ /^[[:space:]]*end[[:space:]]*$/) { depth--; if (depth==0) skip=0 }
          next
        }
        { print }
      '\'' /etc/asterisk/extensions.lua > /tmp/ext.lua && mv /tmp/ext.lua /etc/asterisk/extensions.lua
      if [ "$LINE_LOOPBACK_IP" != "127.0.0.1" ]; then
        sed -i "s/127\.0\.0\.1/$LINE_LOOPBACK_IP/g" /bin/cheogram-sip
      fi

      # Wait for entrypoint.sh to finish generating configs and booting Asterisk, then apply NAT/RTP settings
      (
        for _ in $(seq 1 30); do
          if asterisk -rx "core show uptime" >/dev/null 2>&1; then
            break
          fi
          sleep 1
        done

        sed -i "/^externaddr=/d; /^localnet=/d; /^nat=/d; /^icesupport=/d; /^keepalive=/d; /^defaultexpiry=/d" /etc/asterisk/sip.conf
        sed -i "/^\[general\]/a externaddr=$PUBLIC_IPV4\nlocalnet=$LOCAL_SUBNET\nlocalnet=172.17.0.0/255.255.0.0\nlocalnet=127.0.0.0/255.255.0.0\nnat=force_rport,comedia\nicesupport=yes\nkeepalive=30\ndefaultexpiry=120" /etc/asterisk/sip.conf
        sed -i -E 's|^(register => ([^:]+):.*)/.*|\1/\2|' /etc/asterisk/sip.conf
        grep -q "^qualify=yes" /etc/asterisk/sip.conf || echo "qualify=yes" >> /etc/asterisk/sip.conf

        STUN_CFG="${STUN_SERVER}"
        [ -z "$STUN_CFG" ] && STUN_CFG="stun.nextcloud.com:443"
        STUN_FQDN="${STUN_CFG%:*}"
        STUN_PORT="${STUN_CFG##*:}"
        [ "$STUN_PORT" = "$STUN_CFG" ] && STUN_PORT="443"
        STUN_HOST="$(getent ahostsv4 "$STUN_FQDN" 2>/dev/null | cut -d" " -f1 | head -n1)"
        STUN_HOST="${STUN_HOST:-$STUN_FQDN}"
        printf "[general]\nrtpstart=%s\nrtpend=%s\nicesupport=true\nstunaddr=%s:%s\n" "$LINE_RTP_START" "$LINE_RTP_END" "$STUN_HOST" "$STUN_PORT" > /etc/asterisk/rtp.conf


        asterisk -rx "core restart now" >/dev/null 2>&1
      ) &

      exec /bin/entrypoint.sh
    ' >/dev/null
done

echo "==> Restarting SMS-XMPP-Bridge service..."
systemctl restart sms-xmpp-bridge

echo "==> Installing healthcheck & XMPP alerting timer..."
cat <<'HEALTH' >/usr/local/bin/aa-bridge-healthcheck
#!/usr/bin/env bash
set -euo pipefail

SECRETS_FILE="/etc/aa-xmpp-bridge/secrets.env"
STATE_FILE="/run/aa-bridge-health.state"
COUNT_FILE="/run/aa-bridge-health.counts"
FAIL_THRESHOLD=2

[[ -f "$SECRETS_FILE" ]] || exit 0

set -a
# shellcheck disable=SC1090
source "$SECRETS_FILE"
set +a

DEFAULT_ALIAS="${DEFAULT_LINE:-personal}"
SENDER_JID="alerts-${DEFAULT_ALIAS}.${SIP_DOMAIN}"
COMP_SECRET="${SMS_COMPONENT_SECRET}"

send_xmpp_alert() {
  local body="$1"
  /opt/aa-xmpp-bridge/.venv/bin/python - "$SENDER_JID" "$COMP_SECRET" "$TARGET_USER_JID" "$body" <<'PY'
import asyncio, sys
from slixmpp.componentxmpp import ComponentXMPP

sender, secret, target, msg = sys.argv[1:5]

class AlertComp(ComponentXMPP):
    def __init__(self):
        super().__init__(sender, secret, "127.0.0.1", 5347)
        self.add_event_handler("session_start", self.on_start)

    async def on_start(self, _):
        self.send_message(mto=target, mfrom=sender, mbody=msg, mtype="chat")
        await asyncio.sleep(1)
        self.disconnect()

async def main():
    comp = AlertComp()
    comp.connect()
    await asyncio.wait_for(comp.disconnected, timeout=10)

asyncio.run(main())
PY
}

# Load previous consecutive failure counts
declare -A PREV_COUNTS=()
if [[ -f "$COUNT_FILE" ]]; then
  while IFS=$'\t' read -r k v; do
    [[ -n "$k" && "$v" =~ ^[0-9]+$ ]] && PREV_COUNTS["$k"]="$v"
  done < "$COUNT_FILE"
fi

declare -A NEW_COUNTS=()
CONFIRMED_ISSUES=()

record_failure() {
  local key="$1"
  local msg="$2"
  local count=$(( ${PREV_COUNTS["$key"]:-0} + 1 ))
  NEW_COUNTS["$key"]="$count"
  if (( count >= FAIL_THRESHOLD )); then
    CONFIRMED_ISSUES+=("$msg")
  fi
}

for svc in prosody coturn sms-xmpp-bridge; do
  if ! systemctl is-active --quiet "$svc"; then
    record_failure "svc:${svc}" "Service down: $svc"
  fi
done

if systemctl list-unit-files cloudflared.service | grep -q enabled; then
  if ! systemctl is-active --quiet cloudflared; then
    record_failure "svc:cloudflared" "Service down: cloudflared"
  fi
fi

mapfile -t ALIASES < <(compgen -v | sed -nE 's/^AA_LINE_[0-9]+_ALIAS$/&/p' | while read -r v; do echo "${!v}"; done)
for alias in "${ALIASES[@]}"; do
  cname="cheogram-sip-${alias}"
  if ! docker ps --format '{{.Names}}' | grep -qx "$cname"; then
    record_failure "container:${cname}" "Container down: $cname"
    continue
  fi
  if ! docker exec "$cname" asterisk -rx "sip show registry" 2>/dev/null | grep -q "Registered"; then
    record_failure "sip:${cname}" "SIP trunk unregistered on $cname"
  fi
  if ! docker exec "$cname" asterisk -rx "xmpp show connections" 2>/dev/null | grep -q "Connected"; then
    record_failure "xmpp:${cname}" "XMPP component disconnected on $cname"
  fi
done

# Check root disk usage (alert at >= 85%)
DISK_PCT=$(df -P / | awk 'NR==2 {gsub(/%/,"",$5); print $5}')
if [[ -n "$DISK_PCT" ]] && (( DISK_PCT >= 85 )); then
  record_failure "disk:root" "High disk usage on /: ${DISK_PCT}%"
fi

# Check Let's Encrypt certificate expiry (alert if expiring within 14 days)
CERT_FILE="/etc/letsencrypt/live/${SIP_DOMAIN}/fullchain.pem"
if [[ -f "$CERT_FILE" ]]; then
  if ! openssl x509 -checkend 1209600 -noout -in "$CERT_FILE" >/dev/null 2>&1; then
    EXPIRY_DATE=$(openssl x509 -enddate -noout -in "$CERT_FILE" 2>/dev/null | cut -d= -f2)
    record_failure "cert:${SIP_DOMAIN}" "TLS certificate expiring soon (${EXPIRY_DATE:-unknown})"
  fi
else
  record_failure "cert:${SIP_DOMAIN}" "TLS certificate missing: $CERT_FILE"
fi

# Persist updated failure counts (clears any check that passed this run)
: > "$COUNT_FILE"
for k in "${!NEW_COUNTS[@]}"; do
  printf "%s\t%s\n" "$k" "${NEW_COUNTS[$k]}" >> "$COUNT_FILE"
done

if ((${#CONFIRMED_ISSUES[@]} > 0)); then
  REPORT=$(printf "• %s\n" "${CONFIRMED_ISSUES[@]}")
  PREV_REPORT=""
  [[ -f "$STATE_FILE" ]] && PREV_REPORT=$(cat "$STATE_FILE")
  if [[ "$REPORT" != "$PREV_REPORT" ]]; then
    printf "%s" "$REPORT" >"$STATE_FILE"
    send_xmpp_alert $'⚠️ aa-xmpp-bridge Alert:\n'"$REPORT" || true
  fi
else
  if [[ -f "$STATE_FILE" ]]; then
    rm -f "$STATE_FILE"
    send_xmpp_alert "✅ aa-xmpp-bridge Recovered: All SIP, XMPP, and bridge services are healthy." || true
  fi
fi
HEALTH
chmod +x /usr/local/bin/aa-bridge-healthcheck

cat <<'UNIT' >/etc/systemd/system/aa-bridge-healthcheck.service
[Unit]
Description=aa-xmpp-bridge Health Check & XMPP Alerter
After=network-online.target prosody.service docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/aa-bridge-healthcheck
UNIT

cat <<'TIMER' >/etc/systemd/system/aa-bridge-healthcheck.timer
[Unit]
Description=Run aa-xmpp-bridge healthcheck every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Unit=aa-bridge-healthcheck.service

[Install]
WantedBy=timers.target
TIMER

systemctl daemon-reload
systemctl enable -q --now aa-bridge-healthcheck.timer

echo "==> Done! Unified SMS + Voice gateway JIDs for Cheogram:"
for alias_val in "${LINE_ALIASES[@]}"; do
  echo "   • ${alias_val}.${SIP_DOMAIN}  (Voice + SMS unified)"
done
EOF
chmod +x /usr/local/bin/aa-bridge-apply

mkdir -p /etc/letsencrypt/renewal-hooks/deploy
cat <<'HOOK' >/etc/letsencrypt/renewal-hooks/deploy/reload-aa-bridge.sh
#!/usr/bin/env bash
set -euo pipefail
source /etc/aa-xmpp-bridge/secrets.env

prosodyctl --root cert import /etc/letsencrypt/live
systemctl reload prosody || systemctl restart prosody

if [[ -n "${SIP_DOMAIN:-}" && -d "/etc/letsencrypt/live/${SIP_DOMAIN}" ]]; then
  mkdir -p /etc/coturn/certs
  cp "/etc/letsencrypt/live/${SIP_DOMAIN}/fullchain.pem" /etc/coturn/certs/fullchain.pem
  cp "/etc/letsencrypt/live/${SIP_DOMAIN}/privkey.pem" /etc/coturn/certs/privkey.pem
  chown -R turnserver:turnserver /etc/coturn/certs
  chmod 600 /etc/coturn/certs/privkey.pem
fi
systemctl restart coturn
HOOK
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-aa-bridge.sh
msg_ok "Installed aa-bridge-apply Helper"

read -r -p "${TAB3}Enter your Cloudflare Tunnel token for SMS webhook (or press Enter to skip): " CF_TOKEN </dev/tty || true
if [[ -n "${CF_TOKEN:-}" ]]; then
  msg_info "Installing Cloudflare Tunnel Service"
  $STD cloudflared service install "$CF_TOKEN"
  msg_ok "Installed Cloudflare Tunnel Service"
fi

motd_ssh
customize
cleanup_lxc
