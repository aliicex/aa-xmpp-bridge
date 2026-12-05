#!/usr/bin/env bash
# Standalone VPS / Bare-Metal Installer & Updater for AA-XMPP-Bridge
set -euo pipefail

REPO_URL="https://raw.githubusercontent.com/aliicex/aa-xmpp-bridge/main"
CORE_URL="https://raw.githubusercontent.com/community-scripts/core/main"
FORCE_UPDATE=0
[[ "${1:-}" == "--update" ]] && FORCE_UPDATE=1

if [[ $EUID -ne 0 ]]; then
  echo "Error: Please run this script as root (sudo bash standalone.sh)."
  exit 1
fi

if command -v pct >/dev/null 2>&1; then
  echo "Proxmox host detected! Use the Proxmox LXC script instead:"
  echo "bash -c \"\$(curl -fsSL ${REPO_URL}/ct/aa-xmpp-bridge.sh)\""
  exit 1
fi

# 1. Detect OS and Version
if [[ -r /etc/os-release ]]; then
  source /etc/os-release
  export PCT_OSTYPE="${ID}"
  export PCT_OSVERSION="${VERSION_ID:-}"
else
  echo "Error: Cannot detect OS from /etc/os-release."
  exit 1
fi

if [[ "$PCT_OSTYPE" != "debian" && "$PCT_OSTYPE" != "ubuntu" ]]; then
  echo "Warning: This script targets Debian (12/13) or Ubuntu (24.04+). Detected: ${PCT_OSTYPE} ${PCT_OSVERSION}."
  if [[ -r /dev/tty ]]; then
    read -rp "Continue anyway? [y/N]: " confirm </dev/tty || true
    [[ "${confirm,,}" == "y" ]] || exit 1
  else
    exit 1
  fi
fi

# 2. If already installed, run the update routine instead
if [[ -f /etc/aa-xmpp-bridge/secrets.env ]]; then
  run_upd="y"
  if [[ "$FORCE_UPDATE" -eq 0 && -r /dev/tty ]]; then
    echo "Existing installation found at /etc/aa-xmpp-bridge/secrets.env."
    read -rp "Run update instead? [Y/n]: " run_upd </dev/tty || run_upd="y"
  fi

  if [[ "${run_upd,,}" != "n" ]]; then
    export APP="AA-XMPP-Bridge"
    export APPLICATION="AA-XMPP-Bridge"
    export app="aa-xmpp-bridge"
    export STD="silent"

    source <(curl -fsSL "${CORE_URL}/core/core.func")
    source <(curl -fsSL "${CORE_URL}/lib/tools.func")
    color

    # Neutralize LXC-only functions invoked dynamically by eval'd update_script()
    # shellcheck disable=SC2329
    header_info() { echo -e "${BL}Updating ${APP}...${CL}"; }
    # shellcheck disable=SC2329
    check_container_storage() { :; }
    # shellcheck disable=SC2329
    check_container_resources() { :; }

    # Extract update_script() from ct/aa-xmpp-bridge.sh and strip /usr/bin/update creation
    UPDATE_FN="$(curl -fsSL "${REPO_URL}/ct/aa-xmpp-bridge.sh" \
      | sed -n '/^function update_script()/,/^}/p' \
      | sed '/\/usr\/bin\/update/d')"
    eval "$UPDATE_FN"
    update_script
    exit 0
  fi
fi

# 3. Install base utilities expected by community-scripts/core
apt-get update -qq
apt-get install -y -qq curl sudo mc gnupg2 jq ca-certificates

# 4. Export variables normally injected by build.func / pve/backend.func
export APP="AA-XMPP-Bridge"
export APPLICATION="AA-XMPP-Bridge"
export app="aa-xmpp-bridge"
export MODE="default"
export VERBOSE="yes"
export SSH_ROOT="no"
export CTTYPE="1"
export var_os="${PCT_OSTYPE}"
export var_version="${PCT_OSVERSION}"
export _CS_DEFAULT_URL="${REPO_URL}"
export COMMUNITY_SCRIPTS_URL="${REPO_URL}"
export COMMUNITY_SCRIPTS_CORE_URL="${CORE_URL}"

# 5. Load lxc/install.func and neutralize LXC-only steps on bare metal/VPS
FUNCTIONS_CONTENT="$(curl -fsSL "${CORE_URL}/lxc/install.func")"
FUNCTIONS_CONTENT+=$'\n'
FUNCTIONS_CONTENT+='setting_up_container() { :; }'
FUNCTIONS_CONTENT+=$'\n'
FUNCTIONS_CONTENT+='motd_ssh() { msg_ok "Skipped LXC SSH/MOTD overrides (standalone host)"; }'
FUNCTIONS_CONTENT+=$'\n'
# shellcheck disable=SC2016
FUNCTIONS_CONTENT+='customize() {
  printf "#!/usr/bin/env bash\nbash -c \"\$(curl -fsSL %s/standalone.sh)\" -- --update\n" "'"${REPO_URL}"'" >/usr/local/bin/aa-bridge-update
  chmod +x /usr/local/bin/aa-bridge-update
  msg_ok "Created /usr/local/bin/aa-bridge-update helper"
}'

export FUNCTIONS_FILE_PATH="${FUNCTIONS_CONTENT}"

# 6. Execute your existing install script
echo "Starting ${APPLICATION} installation on ${PCT_OSTYPE} ${PCT_OSVERSION}..."
bash <(curl -fsSL "${REPO_URL}/install/aa-xmpp-bridge-install.sh")

echo ""
echo "============================================================"
echo " ${APPLICATION} standalone installation complete!"
echo " Next steps:"
echo " 1. Edit /etc/aa-xmpp-bridge/secrets.env with your domain, JID, SIP, and SMS credentials"
echo " 2. Run: aa-bridge-apply"
echo " To update in the future, run: aa-bridge-update"
echo "============================================================"
