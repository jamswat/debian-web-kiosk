#!/usr/bin/env bash
# Install and configure a touchscreen kiosk on a dedicated Debian 13 system.
# Run ./kiosk-setup.sh --help for options. See README.md for recovery and operations.

set -Eeuo pipefail
# Word splitting only: list variables are deliberately space-separated, so
# unquoted $VAR must not expand globs (e.g. an --allow-url entry like "*").
set -f
umask 022

readonly LOG_FILE=/var/log/kiosk-setup.log
readonly CONF_DIR=/etc/kiosk
readonly CONF=$CONF_DIR/kiosk.conf
readonly LIB_DIR=/usr/local/lib/kiosk
readonly SHARE_DIR=/usr/local/share/kiosk
readonly KIOSK_USER=kiosk
readonly KIOSK_HOME=/home/kiosk

readonly URL_RE='^https?://[][A-Za-z0-9._~:/?#@!&*+,=%-]+$'
readonly FILTER_RE='^[A-Za-z0-9._~:/?#@!&*+,=%-]+$'
readonly FLAGS_RE='^[A-Za-z0-9 ._=,:/@%+*-]*$'

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'printf "ERROR: line %s: command failed: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

# defaults
KIOSK_URL=""
ALLOWED_URLS=""
DISPLAY_ROTATE=normal
IDLE_RESET_SECONDS=0
PERSISTENT_PROFILE=no
BROWSER_EXTRA_FLAGS=""
SQUEEKBOARD_EXTRA_LAYOUTS=""
SQUEEKBOARD_SCALE=1.0
SQUEEKBOARD_THEME=default

ADMIN_USER=""
SSH_ENABLE=yes
SSH_PASSWORD_AUTH=yes
SSH_PORT=22
SSH_ALLOW_FROM=""
REBOOT_TIME="04:00"
DAILY_REBOOT=yes
BLOCK_USB_STORAGE=yes
WATCHDOG=yes
USE_CHRONY=no
NTP_SERVERS=""

SSH_PUBKEY=""
GRUB_PASSWORD_HASH=""
DO_REBOOT=no
FORCE=no

usage() {
  cat <<'EOF'
Usage: sudo ./kiosk-setup.sh --url URL [options]

Kiosk:
  --url URL               Page to display (http:// or https://; required on first run)
  --allow-url FILTER      Extra URL the browser may navigate to (repeatable),
                          e.g. https://login.example.com  (needed for SSO etc).
                          Entries without a scheme are matched against any
                          scheme, so http→https redirects keep working.
                          Add destinations used by sign-in, redirects or embedded pages.
  --rotate DIR            normal | left | right | inverted   (default: normal)
  --idle-reset SECONDS    Restart browser after this much inactivity (0 = off)
  --persistent-profile    Keep cookies/logins across restarts (default: wiped)
  --no-persistent-profile Wipe the profile on each start (inverse of --persistent-profile)
  --browser-flags "..."   Extra Chromium flags, e.g. "--disable-gpu"
  --keyboard-layout ID    Add a Squeekboard layout (repeatable), e.g. de or fr.
                          Use Squeekboard's XKB IDs (layout or layout+variant).
                          US (us) is selected at every session start.
  --clear-keyboard-layouts
                          Clear saved extra layouts. Later flags can add new ones.
  --keyboard-scale FACTOR Set keyboard height multiplier, 0.50 to 2.00 (default: 1.0).
  --keyboard-theme THEME  default | dark | high-contrast (default: default)

Admin access:
  --admin-user USER       Maintenance user (default: sudo caller, then UID 1000)
  --ssh-key "KEY"         Public key to install for the admin user (optional)
  --ssh-key-file FILE     Same, read from a file
  --ssh-password-auth     Allow SSH password login for the admin user (default)
  --ssh-key-only          Disable SSH password login; keys only
  --ssh-port N            SSH port (default 22)
  --ssh-allow-from CIDR   Allow SSH from this IPv4 address or network (repeatable)
  --ssh                   Re-enable SSH (inverse of --no-ssh)
  --no-ssh                Disable SSH and enable password login on tty2 (Ctrl+Alt+F2).
                          The admin must have a local password and kioskctl access.

Time sync:
  --chrony                Use chrony (replaces systemd-timesyncd / other NTP daemons)
  --no-chrony             Clear extra NTP servers and use the existing time daemon
  --ntp-server HOST       Extra NTP server for chrony, in addition to Debian's pool
                          (repeatable; hostname or IP; implies --chrony)

Maintenance & hardening:
  --reboot-time HH:MM     Daily reboot / update-reboot time (default 04:00)
  --daily-reboot         Enable the daily scheduled reboot (inverse of --no-daily-reboot)
  --no-daily-reboot       Reboot only when updates require it
  --allow-usb-storage     Do not blacklist USB mass-storage drivers
  --block-usb-storage     Re-enable USB mass-storage blocking (inverse of --allow-usb-storage)
  --watchdog             Re-enable the systemd hardware watchdog (inverse of --no-watchdog)
  --no-watchdog           Do not enable the systemd hardware watchdog
  --grub-password-hash H  PBKDF2 hash from `grub-mkpasswd-pbkdf2` (locks GRUB editing)
  --reboot                Reboot when finished
  --force                 Skip the Debian 13 version check
  -h, --help              This help
EOF
}

need_val() { (( $# >= 2 )) || die "option $1 requires a value"; }

parse_args() {
  while (( $# )); do
    case $1 in
      --url)               need_val "$@"; KIOSK_URL=$2; shift 2 ;;
      --allow-url)         need_val "$@"; ALLOWED_URLS+="${ALLOWED_URLS:+ }$2"; shift 2 ;;
      --rotate)            need_val "$@"; DISPLAY_ROTATE=$2; shift 2 ;;
      --idle-reset)        need_val "$@"; IDLE_RESET_SECONDS=$2; shift 2 ;;
      --persistent-profile) PERSISTENT_PROFILE=yes; shift ;;
      --no-persistent-profile) PERSISTENT_PROFILE=no; shift ;;
      --browser-flags)     need_val "$@"; BROWSER_EXTRA_FLAGS=$2; shift 2 ;;
      --keyboard-layout)   need_val "$@"
                           [[ $2 =~ ^[a-z][a-z0-9_-]*(\+[A-Za-z0-9_-]+)?$ ]] \
                             || die "invalid --keyboard-layout ID: $2"
                           SQUEEKBOARD_EXTRA_LAYOUTS+=" $2"; shift 2 ;;
      --clear-keyboard-layouts) SQUEEKBOARD_EXTRA_LAYOUTS=""; shift ;;
      --keyboard-scale)     need_val "$@"; SQUEEKBOARD_SCALE=$2; shift 2 ;;
      --keyboard-theme)     need_val "$@"; SQUEEKBOARD_THEME=$2; shift 2 ;;
      --admin-user)        need_val "$@"; ADMIN_USER=$2; shift 2 ;;
      --ssh-key)           need_val "$@"; SSH_PUBKEY=$2; shift 2 ;;
      --ssh-key-file)      need_val "$@"; [[ -r $2 ]] || die "cannot read $2"
                           SSH_PUBKEY=$(head -n1 "$2"); shift 2 ;;
      --ssh-password-auth) SSH_PASSWORD_AUTH=yes; shift ;;
      --ssh-key-only)      SSH_PASSWORD_AUTH=no; shift ;;
      --ssh-port)          need_val "$@"; SSH_PORT=$2; shift 2 ;;
      --ssh-allow-from)    need_val "$@"; SSH_ALLOW_FROM+="${SSH_ALLOW_FROM:+ }$2"; shift 2 ;;
      --ssh)               SSH_ENABLE=yes; shift ;;
      --no-ssh)            SSH_ENABLE=no; shift ;;
      --chrony)            USE_CHRONY=yes; shift ;;
      --no-chrony)         USE_CHRONY=no; NTP_SERVERS=""; shift ;;
      --ntp-server)        need_val "$@"; USE_CHRONY=yes
                           NTP_SERVERS+="${NTP_SERVERS:+ }$2"; shift 2 ;;
      --reboot-time)       need_val "$@"; REBOOT_TIME=$2; shift 2 ;;
      --daily-reboot)      DAILY_REBOOT=yes; shift ;;
      --no-daily-reboot)   DAILY_REBOOT=no; shift ;;
      --allow-usb-storage) BLOCK_USB_STORAGE=no; shift ;;
      --block-usb-storage) BLOCK_USB_STORAGE=yes; shift ;;
      --no-watchdog)       WATCHDOG=no; shift ;;
      --watchdog)         WATCHDOG=yes; shift ;;
      --grub-password-hash) need_val "$@"; GRUB_PASSWORD_HASH=$2; shift 2 ;;
      --reboot)            DO_REBOOT=yes; shift ;;
      --force)             FORCE=yes; shift ;;
      -h|--help)           usage; exit 0 ;;
      *)                   usage >&2; die "unknown option: $1" ;;
    esac
  done
}

# helpers
require_root() { [[ $EUID -eq 0 ]] || die "run as root (sudo)"; }

check_os() {
  local os
  [[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
  os=$(. /etc/os-release && echo "${ID:-}:${VERSION_ID:-}")
  if [[ $os != debian:13 ]]; then
    [[ $FORCE == yes ]] || die "this script targets Debian 13 (found '$os'); use --force to override"
    warn "continuing on '$os' because of --force"
  fi
  command -v systemctl >/dev/null || die "systemd is required"
  [[ -d /run/systemd/system ]] || die "systemd is not the running init (chroot/container?)"
}

# put MODE PATH  — atomically write stdin to PATH (root:root)
put() {
  local mode=$1 path=$2 tmp
  mkdir -p "$(dirname "$path")"
  tmp=$(mktemp "${path}.XXXXXX")
  cat >"$tmp"
  chmod "$mode" "$tmp"
  chown root:root "$tmp"
  mv -Tf -- "$tmp" "$path"
}

backup_once() {
  if [[ -e $1 && ! -e $1.kiosk-bak ]]; then
    cp -a -- "$1" "$1.kiosk-bak"
  fi
}

# dedupe "a b a c" -> "a b c"  (lists accumulate across re-runs of the installer)
dedupe() {
  local seen=" " out="" w
  for w in $1; do
    if [[ $seen != *" $w "* ]]; then seen+="$w "; out+="${out:+ }$w"; fi
  done
  printf '%s' "$out"
}

# hostname / IPv4 / IPv6 literal, no leading dash, nothing that could break a config line
valid_ntp_host() {
  (( ${#1} <= 253 )) || return 1
  [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ || $1 =~ ^[0-9A-Fa-f]*:[0-9A-Fa-f:]+$ ]]
}

pkg_available() {
  local cand
  cand=$(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ {print $2}')
  [[ -n $cand && $cand != "(none)" ]]
}

apt_install() {
  apt-get install -y --no-install-recommends \
    -o Acquire::Retries=3 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

validate_inputs() {
  ALLOWED_URLS=$(dedupe "$ALLOWED_URLS")
  SSH_ALLOW_FROM=$(dedupe "$SSH_ALLOW_FROM")
  NTP_SERVERS=$(dedupe "$NTP_SERVERS")

  [[ -n $KIOSK_URL ]] || { usage >&2; die "--url is required"; }
  [[ $KIOSK_URL =~ $URL_RE ]] || die "invalid --url (http/https, no spaces or quotes/\$/;/()): $KIOSK_URL"

  local f
  for f in $ALLOWED_URLS; do
    [[ $f =~ $FILTER_RE ]] || die "invalid --allow-url: $f"
  done
  case $DISPLAY_ROTATE in normal|left|right|inverted) ;; *) die "--rotate must be normal|left|right|inverted" ;; esac
  [[ $IDLE_RESET_SECONDS =~ ^[0-9]{1,9}$ ]] || die "--idle-reset requires 1 to 9 decimal digits"
  IDLE_RESET_SECONDS=$((10#$IDLE_RESET_SECONDS))
  [[ $BROWSER_EXTRA_FLAGS =~ $FLAGS_RE ]] || die "--browser-flags contains unsupported characters"
  local layout extras=""
  for layout in $(dedupe "$SQUEEKBOARD_EXTRA_LAYOUTS"); do
    [[ $layout =~ ^[a-z][a-z0-9_-]*(\+[A-Za-z0-9_-]+)?$ ]] \
      || die "invalid Squeekboard layout ID: $layout"
    case ${layout%%+*} in
      emoji|terminal) die "Squeekboard's $layout layout is disabled in this kiosk" ;;
    esac
    [[ $layout == us ]] || extras+="${extras:+ }$layout"
  done
  SQUEEKBOARD_EXTRA_LAYOUTS=$extras
  [[ $SQUEEKBOARD_SCALE =~ ^(0\.[5-9][0-9]*|1(\.[0-9]+)?|2(\.0+)?)$ ]] \
    || die "--keyboard-scale must be between 0.50 and 2.00"
  case $SQUEEKBOARD_THEME in
    default|dark|high-contrast) ;;
    *) die "--keyboard-theme must be default, dark, or high-contrast" ;;
  esac
  [[ $REBOOT_TIME =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--reboot-time must be HH:MM"
  local setting
  for setting in PERSISTENT_PROFILE SSH_ENABLE SSH_PASSWORD_AUTH DAILY_REBOOT BLOCK_USB_STORAGE WATCHDOG USE_CHRONY; do
    case ${!setting} in
      yes|no) ;;
      *) die "$setting must be yes or no" ;;
    esac
  done
  local h
  for h in $NTP_SERVERS; do
    valid_ntp_host "$h" || die "invalid --ntp-server (hostname or IP expected): $h"
  done
  [[ -z $NTP_SERVERS || $USE_CHRONY == yes ]] || die "NTP_SERVERS requires USE_CHRONY=yes"
  [[ $SSH_PORT =~ ^[0-9]{1,5}$ ]] || die "invalid --ssh-port"
  SSH_PORT=$((10#$SSH_PORT))
  (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "invalid --ssh-port"
  local cidr_re='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})(/(0|[1-9][0-9]?))?$'
  for f in $SSH_ALLOW_FROM; do
    if [[ ! $f =~ $cidr_re ]] ||
       (( BASH_REMATCH[1] > 255 || BASH_REMATCH[2] > 255 ||
          BASH_REMATCH[3] > 255 || BASH_REMATCH[4] > 255 ||
          ${BASH_REMATCH[6]:-32} > 32 )); then
      die "--ssh-allow-from requires an IPv4 address or CIDR, got: $f"
    fi
  done

  if [[ -z $ADMIN_USER ]]; then
    if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
      ADMIN_USER=$SUDO_USER
    else
      ADMIN_USER=$(getent passwd 1000 | cut -d: -f1 || true)
    fi
  fi
  [[ -n $ADMIN_USER ]] || die "cannot determine admin user; pass --admin-user"
  [[ $ADMIN_USER =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*\$?$ ]] || die "invalid admin username: $ADMIN_USER"
  id -- "$ADMIN_USER" >/dev/null 2>&1 || die "admin user '$ADMIN_USER' does not exist"
  [[ $ADMIN_USER != root && $ADMIN_USER != "$KIOSK_USER" ]] || die "admin user must not be root or '$KIOSK_USER'"
  id -nG "$ADMIN_USER" | tr ' ' '\n' | grep -qx sudo \
    || warn "'$ADMIN_USER' is not in the 'sudo' group; you may be unable to administer the box"

  if [[ -n $SSH_PUBKEY ]]; then
    [[ $SSH_PUBKEY =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] \
      || die "that does not look like an SSH public key"
  fi
  if [[ $SSH_ENABLE == yes ]]; then
    local home have_key=no have_pw=no
    home=$(getent passwd "$ADMIN_USER" | cut -d: -f6)
    if [[ -n $SSH_PUBKEY || -s $home/.ssh/authorized_keys ]]; then have_key=yes; fi
    if [[ $(passwd -S "$ADMIN_USER" 2>/dev/null | awk '{print $2}') == P ]]; then have_pw=yes; fi
    if [[ $SSH_PASSWORD_AUTH == yes ]]; then
      if [[ $have_pw == no && $have_key == no ]]; then
        die "SSH is enabled but '$ADMIN_USER' has neither a usable password (set one: sudo passwd $ADMIN_USER) nor an SSH key. Refusing, to avoid locking you out."
      fi
      [[ $have_pw == yes ]] || warn "'$ADMIN_USER' has no usable password, so SSH password login will not work for it (key login will)."
    elif [[ $have_key == no ]]; then
      die "--ssh-key-only needs a key: '$ADMIN_USER' has no authorized_keys and no --ssh-key was given. Refusing, to avoid locking you out."
    fi
  else
    [[ -c /dev/tty0 && -c /dev/tty2 ]] || die "--no-ssh requires the local tty2 recovery console"
    [[ $(passwd -S "$ADMIN_USER" 2>/dev/null | awk '{print $2}') == P ]] \
      || die "--no-ssh requires a local password for '$ADMIN_USER'; set one with sudo passwd $ADMIN_USER"
    command -v sudo >/dev/null || die "--no-ssh requires sudo for the local recovery console"
  fi
  if [[ -n $GRUB_PASSWORD_HASH && ! $GRUB_PASSWORD_HASH =~ ^grub\.pbkdf2\.sha512\.[0-9]+\.[0-9A-Fa-f]+\.[0-9A-Fa-f]+$ ]]; then
    die "--grub-password-hash is not a valid grub.pbkdf2.sha512 hash"
  fi
}

# packages
step_packages() {
  log "Installing packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -o Acquire::Retries=3

  local -a core=(
    sway swaybg swayidle squeekboard chromium libgl1-mesa-dri
    dconf-cli dconf-gsettings-backend gsettings-desktop-schemas libglib2.0-bin
    dbus dbus-user-session libpam-systemd python3
    fonts-dejavu-core fonts-liberation
    unattended-upgrades ca-certificates
  )
  # Avoid upgrading an installed nftables package during setup. Some versions
  # restart the stock service on upgrade, which flushes the active ruleset.
  if [[ $(dpkg-query -W -f='${db:Status-Status}' nftables 2>/dev/null || true) != installed ]]; then
    core+=(nftables)
  fi
  local -a optional=(chromium-sandbox fonts-noto-color-emoji)
  local -a missing=()
  local p
  for p in "${core[@]}"; do pkg_available "$p" || missing+=("$p"); done
  (( ${#missing[@]} == 0 )) || die "required packages unavailable: ${missing[*]} (is 'main' enabled in /etc/apt/sources.list.d/?)"

  apt_install "${core[@]}"
  for p in "${optional[@]}"; do
    if pkg_available "$p"; then apt_install "$p"; else warn "optional package not available: $p"; fi
  done
  [[ $SSH_ENABLE == yes ]] && apt_install openssh-server

  # chrony and systemd-timesyncd conflict through the time-daemon package.
  local other
  if [[ $USE_CHRONY == yes ]]; then
    pkg_available chrony || die "chrony is not available from your apt sources"
    apt_install chrony
  else
    local ntp_present=no
    for other in chrony ntpsec ntp openntpd; do
      if [[ $(dpkg-query -W -f='${db:Status-Status}' "$other" 2>/dev/null || true) == installed ]]; then
        ntp_present=yes
        break
      fi
    done
    if [[ $ntp_present == no ]] && pkg_available systemd-timesyncd; then
      apt_install systemd-timesyncd
      systemctl enable systemd-timesyncd.service >/dev/null 2>&1 || true
    fi
  fi

  local cmd
  for cmd in sway swaymsg swayidle squeekboard chromium gsettings nft; do
    command -v "$cmd" >/dev/null || die "$cmd not found after install"
  done
  gresource extract "$(command -v squeekboard)" /sm/puri/squeekboard/popover.ui >/dev/null \
    || die "the installed Squeekboard package does not expose the expected layout menu"
}

# time
step_time() {
  if [[ $USE_CHRONY == no ]]; then
    if [[ -e /etc/chrony/conf.d/kiosk.conf || -e /etc/chrony/sources.d/kiosk.sources ]]; then
      rm -f /etc/chrony/conf.d/kiosk.conf /etc/chrony/sources.d/kiosk.sources
      if systemctl is-active --quiet chrony.service; then
        systemctl restart chrony.service
      fi
    fi
    return 0
  fi
  log "Time sync: chrony${NTP_SERVERS:+ (extra servers: $NTP_SERVERS)}"

  local conf=/etc/chrony/chrony.conf s
  [[ -f $conf ]] || die "$conf not found after installing chrony"
  backup_once "$conf"

  # Debian's stock config already includes these two directories; make sure they are active.
  mkdir -p /etc/chrony/conf.d /etc/chrony/sources.d
  grep -Eq '^[[:space:]]*confdir[[:space:]]+/etc/chrony/conf\.d' "$conf" \
    || echo 'confdir /etc/chrony/conf.d' >>"$conf"
  grep -Eq '^[[:space:]]*sourcedir[[:space:]]+/etc/chrony/sources\.d' "$conf" \
    || echo 'sourcedir /etc/chrony/sources.d' >>"$conf"

  put 0644 /etc/chrony/conf.d/kiosk.conf <<'EOF'
# Added by kiosk-setup.sh: client only. The kiosk serves time to nobody, so do not
# open the NTP server port at all (the firewall would drop it anyway).
port 0
EOF

  if [[ -n $NTP_SERVERS ]]; then
    {
      echo "# Extra NTP servers added by kiosk-setup.sh (in addition to the distribution's defaults)"
      for s in $NTP_SERVERS; do echo "server $s iburst"; done
    } | put 0644 /etc/chrony/sources.d/kiosk.sources
  else
    rm -f /etc/chrony/sources.d/kiosk.sources
  fi

  # Never leave chrony with a config it cannot parse: validate offline, roll back on error.
  # chronyd -p: test the config without starting the daemon (Debian 13+).
  local chrony_err
  if ! chrony_err=$(chronyd -p -f "$conf" 2>&1); then
    rm -f /etc/chrony/conf.d/kiosk.conf /etc/chrony/sources.d/kiosk.sources
    warn "chronyd rejected the generated configuration (${chrony_err:-unknown error}); removed our additions (Debian's default pool is still used). If chronyd does not support -p, confirm with: chronyd -p"
    return 0
  fi

  systemctl enable chrony.service >/dev/null 2>&1 || true
  systemctl restart chrony.service || warn "could not (re)start chrony.service"
  sleep 3
  chronyc -n sources 2>/dev/null | sed 's/^/  /' || true
}

# user
step_user() {
  log "Creating locked-down '$KIOSK_USER' user"
  if ! id "$KIOSK_USER" >/dev/null 2>&1; then
    useradd --create-home --home-dir "$KIOSK_HOME" --shell /usr/sbin/nologin --user-group "$KIOSK_USER"
  fi
  usermod --shell /usr/sbin/nologin "$KIOSK_USER"
  passwd -l "$KIOSK_USER" >/dev/null
  local g
  for g in video render; do
    if getent group "$g" >/dev/null; then usermod -aG "$g" "$KIOSK_USER"; fi
  done
  install -d -m 700 -o "$KIOSK_USER" -g "$KIOSK_USER" \
    "$KIOSK_HOME" "$KIOSK_HOME/.config"
}

# config files
step_config() {
  log "Writing /etc/kiosk/kiosk.conf"
  install -d -m 755 "$CONF_DIR"
  put 0644 "$CONF" <<EOF
# /etc/kiosk/kiosk.conf — edit, then run:  sudo kioskctl apply && sudo kioskctl restart
# (Values must not contain quotes, backslashes or \$)

# ---- Browser / session -------------------------------------------------------
KIOSK_URL="${KIOSK_URL}"
# Extra URLs the browser may navigate to (space separated), e.g. SSO / payment hosts
ALLOWED_URLS="${ALLOWED_URLS}"
DISPLAY_ROTATE="${DISPLAY_ROTATE}"
# Restart the browser after this many idle seconds (0 = disabled)
IDLE_RESET_SECONDS="${IDLE_RESET_SECONDS}"
# yes = keep cookies/logins across restarts; no = fresh tmpfs profile each start
PERSISTENT_PROFILE="${PERSISTENT_PROFILE}"
BROWSER_EXTRA_FLAGS="${BROWSER_EXTRA_FLAGS}"
# Space-separated extra on-screen layouts. US is always first at session start.
SQUEEKBOARD_EXTRA_LAYOUTS="${SQUEEKBOARD_EXTRA_LAYOUTS}"
SQUEEKBOARD_SCALE="${SQUEEKBOARD_SCALE}"
SQUEEKBOARD_THEME="${SQUEEKBOARD_THEME}"

# Installer settings: edit these and rerun kiosk-setup.sh to apply changes.
ADMIN_USER="${ADMIN_USER}"
SSH_ENABLE="${SSH_ENABLE}"
SSH_PASSWORD_AUTH="${SSH_PASSWORD_AUTH}"
SSH_PORT="${SSH_PORT}"
SSH_ALLOW_FROM="${SSH_ALLOW_FROM}"
REBOOT_TIME="${REBOOT_TIME}"
DAILY_REBOOT="${DAILY_REBOOT}"
BLOCK_USB_STORAGE="${BLOCK_USB_STORAGE}"
WATCHDOG="${WATCHDOG}"
USE_CHRONY="${USE_CHRONY}"
NTP_SERVERS="${NTP_SERVERS}"
EOF

  {
    cat <<'EOF'
# Dedicated Sway configuration. No system config, bar, launcher or shell bindings.
xwayland disable
default_border none
default_floating_border none
output * bg #000000 solid_color
include /etc/kiosk/sway-output.conf

seat seat0 hide_cursor 1000
seat seat0 shortcuts_inhibitor disable

# Keep common browser-window and desktop shortcuts out of the kiosk.
bindsym Alt+F4 nop
bindsym Alt+F10 nop
bindsym F10 nop
bindsym F11 nop
bindsym Control+l nop
bindsym Control+n nop
bindsym Control+t nop
bindsym Control+w nop
bindsym Control+Shift+n nop
bindsym Control+Shift+t nop
bindsym Control+Shift+w nop
bindsym Control+Shift+Escape nop

exec /usr/local/lib/kiosk/session-inner
EOF
    local vt
    if [[ $SSH_ENABLE == yes ]]; then
      printf '%s\n' 'input type:keyboard xkb_options srvrkeys:none'
    fi
    for vt in {1..12}; do
      # In local recovery mode, let Sway's built-in Ctrl+Alt+F2 reach logind.
      if [[ $SSH_ENABLE == no && $vt == 2 ]]; then continue; fi
      printf 'bindsym XF86Switch_VT_%s nop\n' "$vt"
    done
  } | put 0644 "$CONF_DIR/sway.conf"
}

# session scripts
step_session() {
  log "Installing session scripts, kioskctl, Chromium policy"
  install -d -m 755 "$LIB_DIR" "$SHARE_DIR"

  # Squeekboard prepends the configured languages to this GTK menu at runtime.
  # The kiosk starts with an empty model to omit its built-in overlays and
  # desktop settings launcher. The system package remains intact.
  put 0644 "$CONF_DIR/squeekboard/popover.ui" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<interface>
  <menu id="app-menu"/>
</interface>
EOF

  put 0755 "$LIB_DIR/session" <<'EOF'
#!/bin/sh
set -eu
: "${XDG_RUNTIME_DIR:?kiosk.service needs a logind runtime directory}"
export DCONF_PROFILE=kiosk
export GDK_BACKEND=wayland
export LIBSEAT_BACKEND=logind
exec dbus-run-session -- sway --config /etc/kiosk/sway.conf
EOF

  # --- session supervisor -----------------------------------------------------
  put 0755 "$LIB_DIR/session-inner" <<'EOF'
#!/usr/bin/env bash
# Sway starts this supervisor after opening the Wayland socket.
set -u
set -f

: "${XDG_RUNTIME_DIR:?missing logind runtime directory}"
BROWSER_PIDFILE="$XDG_RUNTIME_DIR/kiosk-browser.pid"

log() { echo "kiosk-session: $*" >&2; }

# swayidle calls this once per idle period, even if the browser restarts.
if [[ ${1:-} == --reset-browser ]]; then
  if [[ -r $BROWSER_PIDFILE ]] && pid=$(cat "$BROWSER_PIDFILE" 2>/dev/null); then
    if [[ $pid =~ ^[1-9][0-9]*$ ]] && kill "$pid" 2>/dev/null; then
      log "idle timeout reached; restarting Chromium"
    fi
  fi
  exit 0
fi

cleanup() {
  rm -f "$BROWSER_PIDFILE"
  # End the compositor if any supervised component exits unexpectedly.
  swaymsg exit >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 0' TERM INT HUP

CONF=/etc/kiosk/kiosk.conf
IDLE_RESET_SECONDS=0
PERSISTENT_PROFILE=no
BROWSER_EXTRA_FLAGS=""
SQUEEKBOARD_EXTRA_LAYOUTS=""
SQUEEKBOARD_SCALE=1.0
SQUEEKBOARD_THEME=default
# shellcheck source=/dev/null
. "$CONF" || exit 1

gsettings set sm.puri.Squeekboard scale-in-horizontal-screen-orientation "$SQUEEKBOARD_SCALE" || exit 1
gsettings set sm.puri.Squeekboard scale-in-vertical-screen-orientation "$SQUEEKBOARD_SCALE" || exit 1

sources="[('xkb', 'us')"
seen=" us "
for layout in $SQUEEKBOARD_EXTRA_LAYOUTS; do
  if [[ ! $layout =~ ^[a-z][a-z0-9_-]*(\+[A-Za-z0-9_-]+)?$ ]]; then
    log "invalid layout in $CONF: $layout"
    exit 1
  fi
  case ${layout%%+*} in
    emoji|terminal) log "ignoring disabled Squeekboard layout: $layout"; continue ;;
  esac
  if [[ $seen != *" $layout "* ]]; then
    sources+=", ('xkb', '$layout')"
    seen+="$layout "
  fi
done
# Squeekboard rewrites this list when the user picks a layout. Reset it once
# per Sway session and keep it writable.
gsettings set org.gnome.desktop.input-sources sources "$sources]" || exit 1
log "Squeekboard layouts: ${seen# } (starts with US)"

(
  export G_RESOURCE_OVERLAYS=/sm/puri/squeekboard=/etc/kiosk/squeekboard
  case $SQUEEKBOARD_THEME in
    default) unset GTK_THEME ;;
    dark) export GTK_THEME=Adwaita:dark ;;
    high-contrast) export GTK_THEME=HighContrast ;;
    *) log "invalid SQUEEKBOARD_THEME in $CONF: $SQUEEKBOARD_THEME"; exit 1 ;;
  esac
  fast=0
  while :; do
    started=$SECONDS
    squeekboard
    if (( SECONDS - started < 15 )); then fast=$(( fast + 1 )); else fast=0; fi
    if (( fast >= 5 )); then
      log "Squeekboard is crash-looping"
      exit 1
    fi
    log "Squeekboard exited; restarting in 2s"
    sleep 2
  done
) &

if [[ $IDLE_RESET_SECONDS =~ ^[1-9][0-9]*$ ]]; then
  swayidle -C /dev/null timeout "$IDLE_RESET_SECONDS" \
    '/usr/local/lib/kiosk/session-inner --reset-browser' &
fi

# ---- browser -----------------------------------------------------------------
PROFILE=""
prepare_profile() {
  if [[ ${PERSISTENT_PROFILE:-no} == yes ]]; then
    PROFILE="$HOME/browser-profile"
  else
    PROFILE="$XDG_RUNTIME_DIR/browser-profile"
    rm -rf "$PROFILE" || return 1
  fi
  mkdir -p "$PROFILE" && chmod 700 "$PROFILE" &&
    rm -f "$PROFILE"/SingletonLock "$PROFILE"/SingletonCookie "$PROFILE"/SingletonSocket || return 1
  if [[ -f $PROFILE/Default/Preferences ]]; then   # silence "restore pages?" after a crash
    sed -i -E 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[^"]*"/"exit_type":"Normal"/' \
      "$PROFILE/Default/Preferences" || true
  fi
}

SPLASH="file:///usr/local/share/kiosk/splash.html"
(
  fast=0
  while :; do
    prepare_profile || exit 1
    extra=()
    read -ra extra <<<"${BROWSER_EXTRA_FLAGS:-}"
    flags=(
      --no-first-run --no-default-browser-check --disable-search-engine-choice-screen
      --noerrdialogs --disable-infobars --hide-crash-restore-bubble --disable-session-crashed-bubble
      --password-store=basic
      --touch-events=enabled --disable-pinch --overscroll-history-navigation=0
      "--disable-features=Translate,TranslateUI,MediaRouter,GlobalMediaControls"
      --disk-cache-size=67108864 --media-cache-size=33554432
      "${extra[@]}"
      --user-data-dir="$PROFILE"
      --app="$SPLASH"
      --ozone-platform=wayland --enable-wayland-ime --wayland-text-input-version=3
    )

    started=$(date +%s)
    chromium "${flags[@]}" &
    bpid=$!
    echo "$bpid" >"$BROWSER_PIDFILE"
    wait "$bpid"
    rc=$?
    rm -f "$BROWSER_PIDFILE"
    now=$(date +%s)
    log "browser exited (rc=$rc) after $(( now - started ))s"

    if (( now - started < 15 )); then fast=$(( fast + 1 )); else fast=0; fi
    if (( fast >= 5 )); then
      log "browser is crash-looping; ending session so systemd can recover"
      exit 1
    fi
    sleep 1
  done
) &

wait -n
log "a session component stopped; restarting the Wayland session"
exit 1
EOF

  # --- scheduled reboot helper -------------------------------------------------
  put 0755 "$LIB_DIR/maintenance-reboot" <<'EOF'
#!/usr/bin/env bash
# Wait up to 40 minutes for both apt's frontend lock and dpkg's lock.
dpkg_idle() {
  python3 - <<'PY'
import fcntl
import sys

with open('/var/lib/dpkg/lock-frontend', 'a+') as frontend, open('/var/lib/dpkg/lock', 'a+') as backend:
    for lock in (frontend, backend):
        try:
            fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit(1)
PY
}
for _ in $(seq 1 80); do
  if dpkg_idle; then exec systemctl reboot; fi
  sleep 30
done
echo "Package locks did not become available; skipping the scheduled reboot" >&2
exit 1
EOF

  # --- kioskctl ------------------------------------------------------------------
  put 0755 /usr/local/sbin/kioskctl <<'KIOSKCTL_EOF'
#!/usr/bin/env bash
# kioskctl — administer the kiosk
set -Eeuo pipefail
# Word splitting only: list variables are deliberately space-separated, so
# unquoted $VAR must not expand globs (e.g. an --allow-url entry like "*").
set -f

CONF=/etc/kiosk/kiosk.conf
POLICY=/etc/chromium/policies/managed/kiosk.json
SPLASH=/usr/local/share/kiosk/splash.html
FLAG_MAINT=/etc/kiosk/maintenance
URL_RE='^https?://[][A-Za-z0-9._~:/?#@!&*+,=%-]+$'
FILTER_RE='^[A-Za-z0-9._~:/?#@!&*+,=%-]+$'

die() { echo "kioskctl: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run as root (sudo kioskctl ...)"

put() {
  local mode=$1 path=$2 tmp
  mkdir -p "$(dirname "$path")"
  tmp=$(mktemp "${path}.XXXXXX")
  cat >"$tmp"; chmod "$mode" "$tmp"; chown root:root "$tmp"
  mv -f "$tmp" "$path"
}

conf_set() {  # conf_set KEY VALUE
  local k=$1 v=$2
  { grep -v "^${k}=" "$CONF" || true; printf '%s="%s"\n' "$k" "$v"; } >"$CONF.new"
  chmod 644 "$CONF.new"; mv -f "$CONF.new" "$CONF"
}

load_conf() {
  KIOSK_URL=""; ALLOWED_URLS=""; DISPLAY_ROTATE=normal
  [[ -r $CONF ]] || die "missing $CONF"
  # shellcheck source=/dev/null
  . "$CONF"
  [[ $KIOSK_URL =~ $URL_RE ]] || die "KIOSK_URL in $CONF is missing or invalid"
}

apply() {
  load_conf
  local origin f items="" host apex transform
  case $DISPLAY_ROTATE in
    normal)   transform=normal ;;
    left)     transform=270 ;;
    right)    transform=90 ;;
    inverted) transform=180 ;;
    *) die "invalid DISPLAY_ROTATE in $CONF" ;;
  esac
  printf 'output * transform %s\n' "$transform" | put 0644 /etc/kiosk/sway-output.conf
  local -a allow
  origin=$(sed -E 's|^(https?://[^/?#]+).*|\1|' <<<"$KIOSK_URL")
  allow=("$origin" "file:///usr/local/share/kiosk/splash.html")
  # Also allow the bare host (no scheme): a scheme-less allowlist entry matches
  # any scheme, so http→https redirects and www→apex redirects are not blocked.
  host=${origin#*://}
  host=${host%%[/?#]*}
  allow+=("$host")
  apex=${host#www.}
  [[ $apex != "$host" ]] && allow+=("$apex")
  for f in $ALLOWED_URLS; do
    [[ $f =~ $FILTER_RE ]] || die "invalid entry in ALLOWED_URLS: $f"
    allow+=("$f")
  done
  for f in "${allow[@]}"; do items+="\"$f\","; done
  items=${items%,}

  put 0644 "$POLICY" <<EOF
{
  "HomepageLocation": "${KIOSK_URL}",
  "HomepageIsNewTabPage": false,
  "NewTabPageLocation": "${KIOSK_URL}",
  "ShowHomeButton": false,

  "URLBlocklist": ["*"],
  "URLAllowlist": [${items}],

  "DeveloperToolsAvailability": 2,
  "FullscreenAllowed": false,
  "IncognitoModeAvailability": 1,
  "BrowserGuestModeEnabled": false,
  "BrowserAddPersonEnabled": false,
  "BrowserSignin": 0,
  "SyncDisabled": true,
  "BookmarkBarEnabled": false,
  "EditBookmarksEnabled": false,
  "PasswordManagerEnabled": false,
  "AutofillAddressEnabled": false,
  "AutofillCreditCardEnabled": false,
  "TranslateEnabled": false,
  "SpellcheckEnabled": false,
  "SearchSuggestEnabled": false,
  "DefaultSearchProviderEnabled": false,
  "PrintingEnabled": false,
  "DownloadRestrictions": 3,
  "AllowFileSelectionDialogs": false,
  "DefaultBrowserSettingEnabled": false,
  "MetricsReportingEnabled": false,
  "UrlKeyedAnonymizedDataCollectionEnabled": false,
  "SafeBrowsingProtectionLevel": 1,
  "BackgroundModeEnabled": false,
  "PromotionalTabsEnabled": false,
  "ShoppingListEnabled": false,
  "BrowserLabsEnabled": false,
  "AutoplayAllowed": true,
  "TaskManagerEndProcessEnabled": false,
  "RemoteDebuggingAllowed": false,
  "CommandLineFlagSecurityWarningsEnabled": false,
  "ExtensionInstallBlocklist": ["*"],
  "NativeMessagingBlocklist": ["*"],

  "DefaultPopupsSetting": 2,
  "DefaultNotificationsSetting": 2,
  "DefaultGeolocationSetting": 2,
  "DefaultWebBluetoothGuardSetting": 2,
  "DefaultWebUsbGuardSetting": 2,
  "DefaultSerialGuardSetting": 2,
  "DefaultFileSystemReadGuardSetting": 2,
  "DefaultFileSystemWriteGuardSetting": 2
}
EOF

  # Navigate when the target responds or after a 60-second timeout.
  put 0644 "$SPLASH" <<EOF
<!doctype html>
<html><head><meta charset="utf-8"><title>Starting</title>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
html,body{height:100%;margin:0;background:#000;color:#8a9;font:22px sans-serif}
body{display:flex;align-items:center;justify-content:center}
</style></head>
<body><div id="m">Starting&hellip;</div>
<script>
var target = "${KIOSK_URL}";
var deadline = Date.now() + 60000;
function go(){ location.replace(target); }
function probe(){
  var remaining = deadline - Date.now();
  if (remaining <= 0) { go(); return; }
  var c = new AbortController();
  var t = setTimeout(function(){ c.abort(); }, Math.min(8000, remaining));
  fetch(target, {mode: "no-cors", cache: "no-store", signal: c.signal})
    .then(function(){ clearTimeout(t); go(); })
    .catch(function(){
      clearTimeout(t);
      document.getElementById("m").textContent = "Waiting for network\u2026";
      setTimeout(probe, Math.max(0, Math.min(3000, deadline - Date.now())));
    });
}
probe();
</script></body></html>
EOF
  echo "kioskctl: policy and splash page regenerated for $KIOSK_URL"
}

usage() {
  cat <<'EOF'
kioskctl <command>
  status            Service state, update timers, reboot-required flag
  logs              Follow the kiosk journal
  restart           Restart the kiosk session
  apply             Regenerate Chromium policy, splash and display settings
  set-url URL       Change the kiosk URL (applies + restarts)
  update            Run unattended-upgrade now
  maintenance       Stop the kiosk and give tty1 a login prompt (persists across reboots)
  resume            Leave maintenance mode and start the kiosk again
EOF
}

case ${1:-help} in
  status)
    systemctl --no-pager --lines=0 status kiosk.service || true
    echo; systemctl --no-pager list-timers 'apt-daily*' 'kiosk-reboot*' || true
    echo
    if [[ -e /var/run/reboot-required ]]; then echo "Reboot required: YES"; else echo "Reboot required: no"; fi
    if [[ -e $FLAG_MAINT ]]; then echo "Maintenance mode: ON"; else echo "Maintenance mode: off"; fi
    echo; echo "Clock synchronized: $(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
    if command -v chronyc >/dev/null 2>&1; then chronyc -n sources 2>/dev/null | head -n 10 || true; fi
    echo; echo "Last unattended-upgrades log lines:"
    tail -n 12 /var/log/unattended-upgrades/unattended-upgrades.log 2>/dev/null || true
    ;;
  logs)      exec journalctl -u kiosk.service -b -f ;;
  restart)   systemctl reset-failed kiosk.service 2>/dev/null || true
             systemctl restart kiosk.service ;;
  apply)     apply ;;
  set-url)   [[ -n ${2:-} ]] || die "usage: kioskctl set-url URL"
             [[ $2 =~ $URL_RE ]] || die "invalid URL"
             conf_set KIOSK_URL "$2"; apply
             systemctl reset-failed kiosk.service 2>/dev/null || true
             systemctl restart kiosk.service ;;
  update)    exec unattended-upgrade -v ;;
  maintenance)
    touch "$FLAG_MAINT"
    systemctl stop kiosk.service || true
    systemctl start getty@tty1.service
    echo "Maintenance mode on: log in on tty1 (needs a keyboard). 'kioskctl resume' to go back."
    ;;
  resume)
    rm -f "$FLAG_MAINT"
    systemctl reset-failed kiosk.service 2>/dev/null || true
    systemctl start kiosk.service
    echo "Kiosk resumed."
    ;;
  help|-h|--help) usage ;;
  *) usage >&2; exit 1 ;;
esac
KIOSKCTL_EOF

  /usr/local/sbin/kioskctl apply

  # Use an isolated writable database. Lock keyboard enablement only.
  put 0644 /etc/dconf/profile/kiosk <<'EOF'
user-db:kiosk
system-db:kiosk
EOF
  put 0644 /etc/dconf/db/kiosk.d/00-kiosk <<'EOF'
[org/gnome/desktop/a11y/applications]
screen-keyboard-enabled=true
EOF
  put 0644 /etc/dconf/db/kiosk.d/locks/00-kiosk <<'EOF'
/org/gnome/desktop/a11y/applications/screen-keyboard-enabled
EOF
  dconf update

  # --- PAM stack for the service's logind session -----------------------------------
  put 0644 /etc/pam.d/kiosk <<'EOF'
# Used by kiosk.service (PAMName=kiosk). Only account/session/setcred run; there is no login.
auth     required pam_permit.so
account  required pam_permit.so
password required pam_deny.so
session  required pam_limits.so
session  required pam_env.so readenv=1 user_readenv=0
session  optional pam_systemd.so
EOF

  # Install an explicit login dependency because automatic VTs are disabled.
  local recovery_dropin=/etc/systemd/system/getty.target.d/60-kiosk-recovery.conf
  local start_limit_action=reboot
  if [[ $SSH_ENABLE == no ]]; then
    sudo -l -U "$ADMIN_USER" -- /usr/local/sbin/kioskctl maintenance >/dev/null \
      && sudo -l -U "$ADMIN_USER" -- /usr/local/sbin/kioskctl resume >/dev/null \
      || die "'$ADMIN_USER' needs sudo access to kioskctl maintenance and resume for --no-ssh"
    put 0644 "$recovery_dropin" <<'EOF'
[Unit]
Wants=getty@tty2.service
EOF
    start_limit_action=none
  else
    rm -f "$recovery_dropin"
  fi

  # --- systemd units ----------------------------------------------------------------
  put 0644 /etc/systemd/system/kiosk.service <<EOF
[Unit]
Description=Touch kiosk (Sway + Chromium + Squeekboard)
After=systemd-user-sessions.service systemd-logind.service getty@tty1.service plymouth-quit-wait.service
Wants=dbus.socket systemd-logind.service
Conflicts=getty@tty1.service
ConditionPathExists=/dev/tty0
ConditionPathExists=!/etc/kiosk/maintenance
# Leave tty2 available after repeated failures on a kiosk with no SSH.
StartLimitIntervalSec=600
StartLimitBurst=8
StartLimitAction=${start_limit_action}

[Service]
Type=simple
User=${KIOSK_USER}
Group=${KIOSK_USER}
PAMName=kiosk
Environment=XDG_SESSION_TYPE=wayland XDG_SESSION_CLASS=user XDG_SEAT=seat0 XDG_VTNR=1
UtmpIdentifier=tty1
UtmpMode=user
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
TTYVTDisallocate=yes
StandardInput=tty-fail
StandardOutput=journal
StandardError=journal
WorkingDirectory=~
ExecStart=${LIB_DIR}/session
Restart=always
RestartSec=3
TimeoutStopSec=15
NoNewPrivileges=yes

[Install]
WantedBy=graphical.target
EOF

  put 0644 /etc/systemd/system/kiosk-reboot.service <<'EOF'
[Unit]
Description=Scheduled kiosk reboot (waits for package operations to finish)

[Service]
Type=oneshot
TimeoutStartSec=50min
ExecStart=/usr/local/lib/kiosk/maintenance-reboot
EOF
  put 0644 /etc/systemd/system/kiosk-reboot.timer <<EOF
[Unit]
Description=Daily kiosk reboot

[Timer]
OnCalendar=*-*-* ${REBOOT_TIME}:00
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl set-default graphical.target >/dev/null 2>&1

  # Another display manager would fight over tty1.
  local dm
  dm=$(basename "$(readlink -f /etc/systemd/system/display-manager.service 2>/dev/null || true)")
  if [[ $dm && $dm != display-manager.service && $dm != kiosk.service ]]; then
    warn "disabling existing display manager: $dm"
    systemctl disable "$dm" >/dev/null 2>&1 || true
  fi

  systemctl enable kiosk.service >/dev/null 2>&1
  if [[ $SSH_ENABLE == no ]]; then
    systemctl start getty@tty2.service
    systemctl is-active --quiet getty@tty2.service || die "tty2 recovery console did not start"
  fi
  if [[ $DAILY_REBOOT == yes ]]; then
    systemctl enable kiosk-reboot.timer >/dev/null 2>&1
    systemctl restart kiosk-reboot.timer
  else
    systemctl disable --now kiosk-reboot.timer >/dev/null 2>&1
  fi
}

# updates
step_updates() {
  log "Configuring unattended upgrades"
  put 0644 /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
Acquire::Retries "3";
EOF

  {
    cat <<'EOF'
// Added by kiosk-setup.sh. Merges with the stock 50unattended-upgrades.
Unattended-Upgrade::Origins-Pattern {
        "origin=Debian,codename=${distro_codename},label=Debian";
        "origin=Debian,codename=${distro_codename}-updates,label=Debian";
        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::SyslogEnable "true";
EOF
    printf 'Unattended-Upgrade::Automatic-Reboot-Time "%s";\n' "$REBOOT_TIME"
  } | put 0644 /etc/apt/apt.conf.d/52kiosk-unattended-upgrades

  # Lists refresh ~01:30, upgrades ~02:30 → both well before the 04:00 reboot.
  put 0644 /etc/systemd/system/apt-daily.timer.d/kiosk.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 01:30
RandomizedDelaySec=15min
Persistent=true
EOF
  put 0644 /etc/systemd/system/apt-daily-upgrade.timer.d/kiosk.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 02:30
RandomizedDelaySec=15min
Persistent=true
EOF
  systemctl daemon-reload
  systemctl enable apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
  systemctl restart apt-daily.timer apt-daily-upgrade.timer
}

# hardening
step_hardening() {
  log "Applying system hardening"

  put 0644 /etc/sysctl.d/90-kiosk.conf <<'EOF'
# Added by kiosk-setup.sh
kernel.sysrq = 0
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.yama.ptrace_scope = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
vm.mmap_min_addr = 65536
net.ipv4.tcp_syncookies = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
# Resilience: reboot instead of hanging after a kernel panic/oops
kernel.panic = 10
kernel.panic_on_oops = 1
EOF
  sysctl --system >/dev/null 2>&1 || warn "sysctl --system reported errors (non-fatal)"

  # Kernel modules: rare protocols always; USB mass-storage unless root lives on USB.
  local block_usb=$BLOCK_USB_STORAGE
  if [[ $block_usb == yes ]]; then
    local rootsrc
    rootsrc=$(findmnt -n -o SOURCE / | sed 's/\[.*$//')
    if [[ -n $rootsrc ]] && lsblk -s -n -o TRAN "$rootsrc" 2>/dev/null | grep -qx usb; then
      warn "root filesystem is on a USB device – NOT blocking usb-storage (would prevent booting)"
      block_usb=no
    fi
  fi
  {
    echo "# Added by kiosk-setup.sh"
    echo "install dccp /bin/false"
    echo "install sctp /bin/false"
    echo "install rds /bin/false"
    echo "install tipc /bin/false"
    if [[ $block_usb == yes ]]; then
      echo "install usb-storage /bin/false"
      echo "install uas /bin/false"
    fi
  } | put 0644 /etc/modprobe.d/kiosk-hardening.conf

  # Disable automatic VTs. With --no-ssh, getty.target explicitly starts tty2.
  put 0644 /etc/systemd/logind.conf.d/kiosk.conf <<'EOF'
[Login]
NAutoVTs=0
ReserveVT=0
HandlePowerKey=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
  systemctl mask ctrl-alt-del.target sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true

  # Journal: persistent but bounded, fewer flash writes.
  put 0644 /etc/systemd/journald.conf.d/kiosk.conf <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=200M
RuntimeMaxUse=50M
MaxRetentionSec=1month
SyncIntervalSec=5m
Compress=yes
EOF

  if [[ $WATCHDOG == yes ]]; then
    put 0644 /etc/systemd/system.conf.d/kiosk-watchdog.conf <<'EOF'
[Manager]
RuntimeWatchdogSec=30s
RebootWatchdogSec=10min
DefaultTimeoutStopSec=30s
EOF
  else
    rm -f /etc/systemd/system.conf.d/kiosk-watchdog.conf
  fi

  # Services a kiosk does not need.
  local u
  for u in avahi-daemon.service avahi-daemon.socket cups.service cups.socket cups.path \
           cups-browsed.service bluetooth.service ModemManager.service \
           rpcbind.service rpcbind.socket exim4.service; do
    if systemctl list-unit-files "$u" 2>/dev/null | grep -q "^$u"; then
      systemctl disable --now "$u" >/dev/null 2>&1 || true
    fi
  done
  systemctl restart systemd-journald >/dev/null 2>&1 || true
}

# SSH
step_ssh() {
  if [[ $SSH_ENABLE != yes ]]; then
    log "SSH: disabling"
    local unit
    for unit in ssh.socket ssh.service; do
      case $(systemctl show -p LoadState --value "$unit") in
        not-found) ;;
        masked) systemctl stop "$unit" ;;
        *) systemctl disable --now "$unit" ;;
      esac
    done
    return 0
  fi
  log "SSH: access for '$ADMIN_USER' (password login: $SSH_PASSWORD_AUTH)"

  if [[ -n $SSH_PUBKEY ]]; then
    ssh-keygen -l -f /dev/stdin <<<"$SSH_PUBKEY" >/dev/null || die "ssh-keygen rejected the public key"
    # Write user-controlled paths with the admin account's permissions.
    runuser -u "$ADMIN_USER" -- bash -eu -c '
      umask 077
      mkdir -p -- "$HOME/.ssh"
      chmod 700 -- "$HOME/.ssh"
      file=$HOME/.ssh/authorized_keys
      touch -- "$file"
      grep -qxF -- "$1" "$file" || printf "%s\n" "$1" >>"$file"
      chmod 600 -- "$file"
    ' bash "$SSH_PUBKEY"
  fi

  local dropin=/etc/ssh/sshd_config.d/00-kiosk.conf backup=""
  local pw_auth=no auth_methods=publickey
  if [[ $SSH_PASSWORD_AUTH == yes ]]; then
    pw_auth=yes
    auth_methods="publickey password"
  fi

  # sshd -t needs the privilege separation directory.
  install -d -m 0755 /run/sshd
  if [[ -e $dropin || -L $dropin ]]; then
    backup=$(mktemp /etc/ssh/sshd_config.d/kiosk-backup.XXXXXX)
    cp -a --remove-destination "$dropin" "$backup"
  fi
  put 0644 "$dropin" <<EOF
# Added by kiosk-setup.sh. OpenSSH uses the first value for most settings.
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication ${pw_auth}
PermitEmptyPasswords no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods ${auth_methods}
AllowUsers ${ADMIN_USER}
LogLevel VERBOSE
MaxAuthTries 4
LoginGraceTime 30
MaxStartups 4:50:10
MaxSessions 4
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
AllowStreamLocalForwarding no
PermitTunnel no
PermitUserEnvironment no
PerSourcePenalties authfail:30s max:30m min:20s
EOF
  if ! sshd -t; then
    if [[ -n $backup ]]; then
      mv -Tf -- "$backup" "$dropin"
    else
      rm -f -- "$dropin"
    fi
    die "sshd configuration test failed; restored the previous configuration"
  fi
  if [[ -n $backup ]]; then rm -f -- "$backup"; fi
  systemctl enable ssh.service >/dev/null 2>&1
  systemctl restart ssh.service
}

# firewall
step_firewall() {
  log "Installing the kiosk nftables table"

  put 0755 "$LIB_DIR/firewall" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
set -f
. /etc/kiosk/kiosk.conf

# Treat an empty accept-policy chain (including Debian's stock scaffold) as
# unconfigured. An existing filtering policy stays in charge of all other traffic.
ruleset=$(nft -j -t list ruleset)
policy=$(python3 -c '
import json
import sys

objects = json.load(sys.stdin)["nftables"]
families = {"inet", "ip", "ip6"}
filtered_chains = {
    (rule["family"], rule["table"], rule["chain"])
    for item in objects if (rule := item.get("rule"))
}
for item in objects:
    table = item.get("table")
    if not table or (table["family"], table["name"]) != ("inet", "kiosk"):
        continue
    if table.get("comment") != "Managed by kiosk-setup.sh":
        sys.exit("inet kiosk is already in use by another firewall configuration")

for item in objects:
    chain = item.get("chain")
    if not chain or chain["family"] not in families or chain.get("hook") not in {"input", "forward"}:
        continue
    if (chain["family"], chain["table"]) == ("inet", "kiosk"):
        continue
    key = (chain["family"], chain["table"], chain["name"])
    if chain.get("policy") == "drop" or key in filtered_chains:
        print("accept")
        break
else:
    print("drop")
' <<<"$ruleset")

emit_rules() {
  cat <<RULES
destroy table inet kiosk
table inet kiosk {
  comment "Managed by kiosk-setup.sh"
  set ssh_v4 { type ipv4_addr; flags dynamic, timeout; timeout 1m; size 65535; }
  set ssh_v6 { type ipv6_addr; flags dynamic, timeout; timeout 1m; size 65535; }

  chain input {
    type filter hook input priority filter; policy $policy;
    iifname "lo" accept
    ct state { established, related } accept
RULES
  if [[ $policy == drop ]]; then
    cat <<'RULES'
    ct state invalid drop
    meta l4proto icmp icmp type { echo-request, destination-unreachable, time-exceeded, parameter-problem } limit rate 20/second accept
    meta l4proto ipv6-icmp icmpv6 type { echo-request, destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
    udp sport 67 udp dport 68 accept
    ip6 saddr fe80::/10 udp dport 546 accept
RULES
  fi

  if [[ $SSH_ENABLE == yes ]]; then
    local cidrs="" cidr
    if [[ -n $SSH_ALLOW_FROM ]]; then
      for cidr in $SSH_ALLOW_FROM; do cidrs+="${cidrs:+, }$cidr"; done
      printf '    ip saddr { %s } tcp dport %s ct state new add @ssh_v4 { ip saddr limit rate 6/minute burst 6 packets } accept\n' "$cidrs" "$SSH_PORT"
    else
      printf '    tcp dport %s ct state new add @ssh_v4 { ip saddr limit rate 6/minute burst 6 packets } accept\n' "$SSH_PORT"
      printf '    tcp dport %s ct state new add @ssh_v6 { ip6 saddr limit rate 6/minute burst 6 packets } accept\n' "$SSH_PORT"
    fi
    printf '    tcp dport %s drop\n' "$SSH_PORT"
  fi
  printf '  }\n'

  if [[ $policy == drop ]]; then
    cat <<'RULES'
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
RULES
  fi
  printf '}\n'
}

# A single nft transaction replaces only the kiosk table. A rejected
# transaction leaves the previous table and all the external tables active.
rules=$(emit_rules)
nft -f - <<<"$rules"
if [[ $policy == accept ]]; then
  echo "Existing nftables filtering policy found; kiosk rules are limited to SSH"
else
  echo "Standalone kiosk nftables policy is active"
fi
EOF

  put 0644 /etc/systemd/system/kiosk-firewall.service <<'EOF'
[Unit]
Description=Kiosk nftables rules
After=nftables.service firewalld.service ufw.service
Before=kiosk.service ssh.service
PartOf=nftables.service
ReloadPropagatedFrom=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/lib/kiosk/firewall
ExecReload=/usr/local/lib/kiosk/firewall

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl reload-or-restart kiosk-firewall.service
  systemctl enable kiosk-firewall.service >/dev/null
}

# boot
grub_set() {  # grub_set KEY VALUE
  if grep -qE "^${1}=" /etc/default/grub; then
    sed -i -E "s|^${1}=.*|${1}=${2}|" /etc/default/grub
  else
    echo "${1}=${2}" >> /etc/default/grub
  fi
}
grub_add_param() {
  local p=$1 key=${1%%=*}
  # already present (in either cmdline variable)?
  if grep -Eq "^GRUB_CMDLINE_LINUX(_DEFAULT)?=\"(.* )?${key}(=| |\")" /etc/default/grub; then return 0; fi
  if grep -Eq '^GRUB_CMDLINE_LINUX="' /etc/default/grub; then
    sed -i -E "s|^(GRUB_CMDLINE_LINUX=\"[^\"]*)\"|\1 ${p}\"|; s|^(GRUB_CMDLINE_LINUX=\") |\1|" /etc/default/grub
  else
    echo "GRUB_CMDLINE_LINUX=\"${p}\"" >> /etc/default/grub
  fi
}

step_boot() {
  log "Boot loader / kernel command line"
  if [[ ! -f /etc/default/grub ]] || ! command -v update-grub >/dev/null; then
    warn "GRUB not detected; add 'fsck.repair=yes panic=10 consoleblank=0' to your kernel command line manually."
    return 0
  fi

  local backup_dir=$CONF_DIR/grub-backups
  install -d -m 700 "$backup_dir"
  backup_once /etc/default/grub
  if [[ ! -e $backup_dir/10_linux && -f /etc/grub.d/10_linux ]]; then
    cp -a /etc/grub.d/10_linux "$backup_dir/10_linux"
  fi

  # Save the state from this run so a failed update can restore it exactly.
  local snapshot path
  local -a changed=(
    /etc/default/grub /etc/grub.d/10_linux /etc/grub.d/01_kiosk_auth
    /etc/grub.d/20_memtest86+ /etc/grub.d/30_uefi-firmware /etc/grub.d/30_os-prober
  )
  snapshot=$(mktemp -d "$backup_dir/rollback.XXXXXX")
  for path in "${changed[@]}"; do
    if [[ -e $path ]]; then cp -a --parents "$path" "$snapshot"; fi
  done

  # No boot menu at all: timeout 0 boots the default entry immediately (with a hidden
  # menu and a non-zero timeout, holding Shift/Esc would still open it). No recovery
  # entries, and no entries from the other generators (memtest, UEFI firmware setup,
  # os-prober). Disabling a generator = removing its execute bit (documented by GRUB).
  # NOTE: this also means there is no way into GRUB to repair a broken boot; use a
  # live USB / the firmware boot menu (and keep the firmware password-protected).
  grub_set GRUB_TIMEOUT 0
  grub_set GRUB_TIMEOUT_STYLE hidden
  grub_set GRUB_DISABLE_RECOVERY '"true"'
  grub_set GRUB_DISABLE_OS_PROBER true
  local gen
  for gen in /etc/grub.d/20_memtest86+ /etc/grub.d/30_uefi-firmware /etc/grub.d/30_os-prober; do
    if [[ -e $gen ]]; then chmod -x "$gen"; fi
  done
  local p
  for p in fsck.repair=yes panic=10 consoleblank=0 vt.global_cursor_default=0 quiet loglevel=3; do
    grub_add_param "$p"
  done

  local auth_file=/etc/grub.d/01_kiosk_auth
  if [[ -n $GRUB_PASSWORD_HASH ]]; then
    put 0700 "$auth_file" <<EOF
#!/bin/sh
cat <<'EOT'
set superusers="kioskadmin"
password_pbkdf2 kioskadmin ${GRUB_PASSWORD_HASH}
EOT
EOF
    # Debian's menu entries are "restricted" once superusers is set; mark the stock ones unrestricted
    # so the machine still boots unattended while editing/shell stay password-protected.
    if ! grep -q -- '--unrestricted' /etc/grub.d/10_linux; then
      sed -i -E 's/^(CLASS=".*--class os)"/\1 --unrestricted"/' /etc/grub.d/10_linux
    fi
    if ! grep -q -- '--unrestricted' /etc/grub.d/10_linux; then
      rm -f "$auth_file"
      warn "could not make default boot entries unrestricted in /etc/grub.d/10_linux; NOT enabling the GRUB password"
    fi
  fi

  if ! update-grub; then
    for path in "${changed[@]}"; do
      if [[ -e $snapshot$path ]]; then
        cp -a --remove-destination "$snapshot$path" "$path"
      else
        rm -f "$path"
      fi
    done
    rm -rf "$snapshot"
    update-grub || warn "could not regenerate GRUB after restoring its source files"
    die "update-grub failed; previous GRUB source files restored"
  fi
  rm -rf "$snapshot"
}

# summary
summary() {
  cat <<EOF

Kiosk configured for ${KIOSK_URL}
  Start after installation: sudo systemctl reboot
  Administration:           sudo kioskctl help
  Status and session logs:  sudo kioskctl status / sudo kioskctl logs
  Settings:                 ${CONF}
  Installer log:            ${LOG_FILE}
EOF
  if [[ $SSH_ENABLE == yes ]]; then
    printf '  SSH:                      ssh -p %s %s@HOST\n' "$SSH_PORT" "$ADMIN_USER"
  else
    printf '  Local recovery:           press Ctrl+Alt+F2 and sign in as %s\n' "$ADMIN_USER"
  fi
  printf '\nAfter reboot, test the touchscreen, keyboard and administrator access.\n'
}

# main
main() {
  if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    return 0
  fi
  require_root

  # Use saved settings as defaults. Command-line options take precedence.
  if [[ -e $CONF ]]; then
    [[ -r $CONF ]] || die "cannot read $CONF"
    # shellcheck source=/dev/null
    . "$CONF"
  fi
  parse_args "$@"

  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  log "kiosk-setup started $(date -Is)"
  check_os
  validate_inputs

  step_packages
  step_time
  step_user
  step_config
  step_session
  step_updates
  step_hardening
  if [[ $SSH_ENABLE == yes ]]; then
    step_ssh
  fi
  step_firewall
  if [[ $SSH_ENABLE == no ]]; then
    step_ssh
  fi
  step_boot

  # Apply session and keyboard settings immediately to a running kiosk.
  if systemctl is-active --quiet kiosk.service; then
    log "Restarting the running kiosk session to apply changes"
    systemctl restart kiosk.service || warn "could not restart kiosk.service; reboot to apply changes"
  fi

  summary

  if [[ $DO_REBOOT == yes ]]; then
    log "Rebooting in 10 seconds (Ctrl-C to cancel)"
    sleep 10
    systemctl reboot
  fi
}

main "$@"
