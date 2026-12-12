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
if [[ -z "$LOCAL_SUBNET" && -n "$LOCAL_IPV4" ]]; then
  LOCAL_SUBNET="$(ip -4 -o addr show dev "$PRIMARY_IFACE" scope global | awk '{print $4; exit}')"
  LOCAL_SUBNET="${LOCAL_SUBNET:-${LOCAL_IPV4}/32}"
fi
if [[ -z "$LOCAL_IPV4" || -z "$LOCAL_SUBNET" ]]; then
  echo "Error: Could not detect host IPv4 or subnet." >&2
  exit 1
fi

LOCAL_IPV6="$(ip -6 addr show dev "$PRIMARY_IFACE" scope global 2>/dev/null | awk '/inet6/ {sub(/\/.*/, "", $2); print $2; exit}')"
COTURN_EXT_IPV6=""
if [[ -n "$PUBLIC_IPV6" && -n "$LOCAL_IPV6" ]]; then
  COTURN_EXT_IPV6="external-ip=${PUBLIC_IPV6}/${LOCAL_IPV6}"
elif [[ -n "$PUBLIC_IPV6" ]]; then
  COTURN_EXT_IPV6="external-ip=${PUBLIC_IPV6}"
fi

CERT_DOMAINS=(-d "$SIP_DOMAIN" -d "$TURN_DOMAIN" -d "alerts-${DEFAULT_LINE:-personal}.${SIP_DOMAIN}")
for alias_val in "${LINE_ALIASES[@]}"; do
  CERT_DOMAINS+=(-d "${alias_val}.${SIP_DOMAIN}" -d "asterisk-${alias_val}.${SIP_DOMAIN}" -d "sms-${alias_val}.${SIP_DOMAIN}")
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
local st = require "util.stanza";
local uuid = require "util.uuid";

local host = module:get_host();
local role = module:get_option_string("unified_role");
local peer_host = module:get_option_string("unified_peer_host");
local allowed_user = module:get_option_string("unified_target_jid");

if not role or not peer_host or not allowed_user then
    module:log("warn", "mod_unified_pstn missing unified_role, unified_peer_host, or unified_target_jid; disabled");
    return;
end

if role == "voice" then
    local jmi_ns = "urn:xmpp:jingle-message:0";
    local jingle_ns = "urn:xmpp:jingle:1";
    local receipts_ns = "urn:xmpp:receipts";
    local stanza_err_ns = "urn:ietf:params:xml:ns:xmpp-stanzas";

    -- Track pending outbound call stanzas: id -> { caller_bare, ts }
    local pending_calls = {};
    -- Deduplicate alerts per caller within a 20s window: caller_bare -> ts
    local recent_alerts = {};

    local function cleanup_state()
        local now = os.time();
        for id, info in pairs(pending_calls) do
            if (now - info.ts) > 120 then
                pending_calls[id] = nil;
            end
        end
        for caller, ts in pairs(recent_alerts) do
            if (now - ts) > 20 then
                recent_alerts[caller] = nil;
            end
        end
    end

    local function send_missed_call_alert(caller_bare)
        cleanup_state();
        local now = os.time();
        if recent_alerts[caller_bare] and (now - recent_alerts[caller_bare]) <= 20 then
            module:log("debug", "Suppressing duplicate missed-call alert for %s", caller_bare);
            return;
        end
        recent_alerts[caller_bare] = now;

        local msg = st.message({
            id = uuid.generate(),
            type = "chat",
            from = caller_bare,
            to = allowed_user
        }):tag("body"):text("Missed call"):up();

        module:log("info", "Synthesizing missed-call alert from %s to %s", caller_bare, allowed_user);
        module:send(msg);
    end

    local function is_offline_error(stanza)
        local err = stanza:get_child("error");
        if not err then
            return false;
        end
        return err:get_child("service-unavailable", stanza_err_ns) ~= nil
            or err:get_child("item-not-found", stanza_err_ns) ~= nil
            or err:get_child("recipient-unavailable", stanza_err_ns) ~= nil;
    end

    -- 1. Track outbound Jingle session-initiate IQs and JMI propose/retract messages
    local function track_outbound_call(event)
        local stanza = event.stanza;
        if jid.bare(stanza.attr.to) ~= allowed_user then
            return;
        end

        if stanza.name == "message" then
            local retract = stanza:get_child("retract", jmi_ns);
            if retract then
                local jmi_id = retract.attr.id;
                local info = (jmi_id and pending_calls[jmi_id]) or (stanza.attr.id and pending_calls[stanza.attr.id]);
                if info then
                    pending_calls[jmi_id or ""] = nil;
                    pending_calls[stanza.attr.id or ""] = nil;
                    if info.had_offline_error and (os.time() - info.ts) <= 2 then
                        send_missed_call_alert(info.caller_bare);
                    end
                end
                return;
            end
        end

        local jmi_id = nil;
        local is_call_init = false;
        if stanza.name == "iq" and stanza.attr.type == "set" then
            local jingle = stanza:get_child("jingle", jingle_ns);
            if jingle and jingle.attr.action == "session-initiate" then
                is_call_init = true;
            end
        elseif stanza.name == "message" then
            local propose = stanza:get_child("propose", jmi_ns);
            if propose then
                is_call_init = true;
                jmi_id = propose.attr.id;
            end
        end

        if is_call_init and (stanza.attr.id or jmi_id) then
            cleanup_state();
            local caller_bare = jid.bare(stanza.attr.from);
            local info = {
                caller_bare = caller_bare,
                ts = os.time(),
                had_offline_error = false
            };
            if stanza.attr.id then
                pending_calls[stanza.attr.id] = info;
            end
            if jmi_id then
                pending_calls[jmi_id] = info;
            end
            module:log("debug", "Tracking outbound call stanza %s from %s", tostring(jmi_id or stanza.attr.id), caller_bare);
        end
    end

    local function clear_pending_for_caller(caller_bare, call_id)
        if call_id and pending_calls[call_id] then
            pending_calls[call_id] = nil;
        end
        for id, info in pairs(pending_calls) do
            if info.caller_bare == caller_bare then
                pending_calls[id] = nil;
            end
        end
    end

    -- 2. Record offline error responses so immediate retracts trigger a missed-call alert
    local function handle_inbound_error(event)
        local stanza = event.stanza;
        if stanza.attr.type ~= "error" or not stanza.attr.id then
            return;
        end
        if jid.bare(stanza.attr.from) ~= allowed_user then
            return;
        end

        local call_info = pending_calls[stanza.attr.id];
        if not call_info then
            return;
        end

        if is_offline_error(stanza) then
            call_info.had_offline_error = true;
        else
            pending_calls[stanza.attr.id] = nil;
        end
    end

    -- 3. Route outbound SMS/chat messages AND XEP-0184 delivery receipts to SMS component
    local function route_outbound(event)
        local stanza = event.stanza;
        if stanza.name ~= "message" then
            return;
        end

        for _, name in ipairs({
            "propose", "proceed", "accept", "reject",
            "retract", "finish", "ringing", "left"
        }) do
            local jmi = stanza:get_child(name, jmi_ns);
            if jmi then
                if jid.bare(stanza.attr.from) == allowed_user then
                    clear_pending_for_caller(jid.bare(stanza.attr.to), jmi.attr.id or stanza.attr.id);
                end
                return;
            end
        end

        if jid.bare(stanza.attr.from) ~= allowed_user then
            return;
        end

        local node, to_host, resource = jid.split(stanza.attr.to);
        if to_host == host then
            local is_receipt = stanza:get_child("received", receipts_ns) ~= nil;
            if not is_receipt and not stanza:get_child("body") then
                return;
            end

            local sms_host = prosody.hosts[peer_host];
            local comp = sms_host and sms_host.modules and sms_host.modules.component;
            if comp and comp.session then
                local to_jid = jid.join(node, peer_host, resource);
                local fwd = st.message({
                    id = stanza.attr.id,
                    type = stanza.attr.type or "chat",
                    from = stanza.attr.from,
                    to = to_jid
                });
                local rec = stanza:get_child("received", receipts_ns);
                if rec then
                    fwd:tag("received", { xmlns = receipts_ns, id = rec.attr.id }):up();
                end
                local body = stanza:get_child_text("body");
                if body then
                    fwd:tag("body"):text(body):up();
                end
                comp.session.send(fwd);
                return true;
            end
        end
    end

    -- 4. Mirror online/offline presence from allowed_user to SMS component so it can flush queued SMS
    local function mirror_presence(event)
        local stanza = event.stanza;
        if jid.bare(stanza.attr.from) ~= allowed_user then
            return;
        end
        local ptype = stanza.attr.type;
        if ptype == nil or ptype == "available" or ptype == "unavailable" then
            local node, to_host, resource = jid.split(stanza.attr.to);
            if to_host == host then
                local sms_host = prosody.hosts[peer_host];
                if sms_host then
                    local clone = st.clone(stanza);
                    clone.attr.to = jid.join(node, peer_host, resource);
                    local hook_name = not node and "presence/host" or (resource and "presence/full" or "presence/bare");
                    sms_host.events.fire_event(hook_name, { origin = event.origin, stanza = clone });
                    return true;
                end
            end
        end
    end

    module:hook("route/remote", track_outbound_call, 100);

    module:hook("iq/bare", handle_inbound_error, 100);
    module:hook("iq/full", handle_inbound_error, 100);
    module:hook("message/bare", handle_inbound_error, 200);
    module:hook("message/full", handle_inbound_error, 200);

    module:hook("route/remote", route_outbound, 250);
    module:hook("message/bare", route_outbound, 100);
    module:hook("message/full", route_outbound, 100);
    module:hook("message/host", route_outbound, 100);

    module:hook("presence/bare", mirror_presence, 100);
    module:hook("presence/full", mirror_presence, 100);
    module:hook("presence/host", mirror_presence, 100);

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
pidfile = "/run/prosody/prosody.pid"

ssl = {
    certificate = "/etc/letsencrypt/live/${SIP_DOMAIN}/fullchain.pem";
    key = "/etc/letsencrypt/live/${SIP_DOMAIN}/privkey.pem";
}

plugin_paths = { "/usr/local/lib/prosody-modules" }

modules_enabled = {
    "roster"; "saslauth"; "tls"; "dialback"; "disco";
    "carbons"; "pep"; "private"; "blocklist"; "vcard4";
    "version"; "uptime"; "time"; "ping"; "register";
    "admin_adhoc"; "s2s"; "external_services"; "posix";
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
chgrp -R prosody /etc/letsencrypt/live /etc/letsencrypt/archive
chmod 750 /etc/letsencrypt/live /etc/letsencrypt/archive
find /etc/letsencrypt/archive -name 'privkey*.pem' -exec chmod 640 {} +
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
        sed -i -E "s|^(register => ([^:]+):.*)/.*|\\1/\\2|" /etc/asterisk/sip.conf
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

# Check offline inbound SMS queue depth (alert only on large backlog > 25)
SMS_DB="/var/lib/sms-xmpp-bridge/bridge.sqlite3"
if [[ -f "$SMS_DB" ]]; then
  QUEUED_SMS=$(/opt/aa-xmpp-bridge/.venv/bin/python - "$SMS_DB" <<'PY' 2>/dev/null || echo "-1"
import sqlite3, sys
uri = f"file:{sys.argv[1]}?mode=ro"
with sqlite3.connect(uri, uri=True, timeout=2.0) as conn:
    print(conn.execute("SELECT COUNT(*) FROM inbound_sms_queue;").fetchone()[0])
PY
)
  if [[ "$QUEUED_SMS" =~ ^[0-9]+$ ]] && (( QUEUED_SMS > 25 )); then
    record_failure "sms:queue_backlog" "Inbound SMS queue backlog (> 25 messages queued)"
  fi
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
