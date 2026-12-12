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
  sqlite3 \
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
install -m 0755 /opt/aa-xmpp-bridge/scripts/aa-bridge-apply.sh /usr/local/bin/aa-bridge-apply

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
