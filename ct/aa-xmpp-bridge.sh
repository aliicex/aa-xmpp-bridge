#!/usr/bin/env bash
_CS_DEFAULT_URL="https://raw.githubusercontent.com/aliicex/aa-xmpp-bridge/main"
source <(curl -fsSL https://raw.githubusercontent.com/community-scripts/core/main/core/build.func)

APP="AA-XMPP-Bridge"
var_tags="${var_tags:-voice;sms;xmpp;sip;cheogram}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-1536}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/aa-xmpp-bridge/secrets.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 233
  fi

  msg_info "Updating OS Packages"
  $STD apt-get update
  $STD apt-get upgrade -y
  msg_ok "Updated OS Packages"

  msg_info "Updating aa-bridge-apply Helper"
  TMP_INSTALL=$(mktemp)
  TMP_HELPER=$(mktemp)
  curl -fsSL "${_CS_DEFAULT_URL}/install/aa-xmpp-bridge-install.sh?$(date +%s)" -o "$TMP_INSTALL"
  sed -n "/^cat <<'EOF' >\/usr\/local\/bin\/aa-bridge-apply$/,/^EOF$/p" "$TMP_INSTALL" | sed '1d;$d' >"$TMP_HELPER"
  if [[ -s "$TMP_HELPER" ]]; then
    install -m 0755 "$TMP_HELPER" /usr/local/bin/aa-bridge-apply
    msg_ok "Updated aa-bridge-apply Helper"
  else
    msg_error "Failed to extract aa-bridge-apply from install script"
    rm -f "$TMP_INSTALL" "$TMP_HELPER"
    exit 1
  fi
  rm -f "$TMP_INSTALL" "$TMP_HELPER"

  if check_for_gh_release "aa-xmpp-bridge" "aliicex/aa-xmpp-bridge"; then
    msg_info "Stopping SMS Bridge Service"
    systemctl stop sms-xmpp-bridge
    msg_ok "Stopped SMS Bridge Service"

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "aa-xmpp-bridge" "aliicex/aa-xmpp-bridge" "tarball"

    msg_info "Updating SMS Bridge Dependencies"
    cd /opt/aa-xmpp-bridge || exit
    $STD uv venv --clear .venv
    $STD uv pip install --python .venv/bin/python slixmpp aiohttp python-dotenv phonenumbers
    msg_ok "Updated SMS Bridge Dependencies"
  fi

  msg_info "Pulling Latest cheogram-sip Image"
  $STD docker pull singpolyma/cheogram-sip:latest
  msg_ok "Pulled Latest Image"

  msg_info "Reapplying Configuration & Restarting All Services"
  if [[ -f /opt/aa-xmpp-bridge/scripts/aa-bridge-apply.sh ]]; then
    install -m 0755 /opt/aa-xmpp-bridge/scripts/aa-bridge-apply.sh /usr/local/bin/aa-bridge-apply
  fi
  /usr/local/bin/aa-bridge-apply --skip-certbot
  msg_ok "Restarted Services"

  printf "#!/usr/bin/env bash\nbash -c \"\$(curl -fsSL %s/ct/aa-xmpp-bridge.sh)\"\n" "${_CS_DEFAULT_URL}" >/usr/bin/update
  chmod +x /usr/bin/update

  msg_ok "Updated successfully!"
  exit
}

start
build_container
pct set "$CTID" -features nesting=1
pct reboot "$CTID"
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} SMS Webhook endpoint is listening at:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1 (via Cloudflare Tunnel)${CL}"
echo -e "${INFO}${YW} Next steps inside the container (pct enter ${CTID}):${CL}"
echo -e "${TAB}${BGN}1. Edit /etc/aa-xmpp-bridge/secrets.env with your domain, JID, SIP, and SMS credentials${CL}"
echo -e "${TAB}${BGN}2. Run: aa-bridge-apply${CL}"
