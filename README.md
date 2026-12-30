# KIOSK-SETUP(8)

## NAME

**kiosk-setup.sh** — configure a dedicated Debian 13 touchscreen kiosk  
**kioskctl** — administer an installed kiosk

## SYNOPSIS

```text
./kiosk-setup.sh --help
sudo ./kiosk-setup.sh --url URL [OPTION ...]
sudo ./kiosk-setup.sh [OPTION ...]
sudo kioskctl [COMMAND]
```

Supply `--url` on first install. Subsequent runs use the settings in
`/etc/kiosk/kiosk.conf` as defaults.

## DESCRIPTION

The installer configures Sway on the physical console and runs Chromium in an
app window with Squeekboard for text input. Chromium starts on a local splash
page, then opens the kiosk URL when the server responds or the startup wait
expires. Managed Chromium policies restrict navigation and disable developer
tools, downloads, and printing. The kiosk account has a locked password and a
nologin shell.

Systemd manages the kiosk session. Chromium and Squeekboard are restarted when
they exit. Repeated session failures trigger a reboot in SSH mode. In local
recovery mode the service stops retrying after its start limit is reached, and
the administrator can recover from tty2.

The installer also configures unattended Debian updates, time synchronization,
a dedicated nftables table, boot settings when GRUB is present, and host
hardening. GRUB is configured for immediate boot with recovery entries
disabled.

## REQUIREMENTS

- A dedicated Debian 13 (trixie) host with systemd, a local Linux virtual
  terminal, and hardware or a VM that can run Sway and Chromium.
  (You don't have to install a desktop during install - the script will do it)
- Root privileges, working Debian APT sources, and network access to those
  sources and the kiosk site.
- An existing non-root administrator with sudo access. SSH mode needs a usable
  password or SSH public key, depending on the authentication setting. Local
  recovery needs a local password, a keyboard, and permission to run
  `kioskctl maintenance` and `kioskctl resume` through sudo.
- Physical or out-of-band access during installation. The setup changes the
  login console, network access, and boot configuration. Keep a bootable
  recovery medium available and verify access on the target before deployment.

## INSTALLATION

Copy `kiosk-setup.sh` onto the Debian host, then run:

```sh
chmod +x kiosk-setup.sh
sudo ./kiosk-setup.sh --url 'https://kiosk.example.org'
sudo systemctl reboot
```


## OPTIONS

### Browser and display

| Option | Description |
| --- | --- |
| `--url URL` | Use an HTTP or HTTPS URL for the kiosk page. Quote it in the shell, especially if it contains a query string. |
| `--allow-url FILTER` | Add a Chromium URL allowlist filter. Repeat for sign-in, redirects, embedded pages, or other destinations the kiosk needs. Scheme-less entries can match multiple schemes. |
| `--rotate DIR` | Rotate every output. Values are `normal` (default), `left`, `right`, and `inverted`. |
| `--idle-reset SECONDS` | Restart Chromium after the specified idle period. The default `0` disables the idle restart. |
| `--persistent-profile` | Store the Chromium profile in `/home/kiosk/browser-profile` across restarts. |
| `--no-persistent-profile` | Use a fresh profile in the kiosk runtime directory on each Chromium start. This is the default. |
| `--browser-flags "FLAGS"` | Pass space-separated extra Chromium arguments. For example, `--browser-flags "--disable-gpu"`. |
| `--keyboard-layout ID` | Add a Squeekboard layout. Repeat as needed. Use an XKB layout or `layout+variant`, such as `de` or `us+intl`. Each session starts with US selected. The emoji and terminal layouts are disabled. |
| `--clear-keyboard-layouts` | Clear the saved extra layouts. Later layout options can add to the list. |
| `--keyboard-scale FACTOR` | Set the keyboard height multiplier from 0.50 to 2.00. The default is 1.0. |
| `--keyboard-theme THEME` | Select `default`, `dark`, or `high-contrast`. |

### Administrator access

| Option | Description |
| --- | --- |
| `--admin-user USER` | Choose an existing maintenance account. The default is the non-root sudo caller, or the account with UID 1000 when run directly as root. |
| `--ssh-key KEY` | Add an OpenSSH public key to the administrator's `authorized_keys`. |
| `--ssh-key-file FILE` | Read the key from the first line of a public-key file. |
| `--ssh-password-auth` | Allow password and public-key authentication. This is the default. |
| `--ssh-key-only` | Require public-key authentication. Supply a key or have one installed already. |
| `--ssh-port N` | Listen on TCP port `N` from 1 to 65535. The default is 22. |
| `--ssh-allow-from CIDR` | Restrict new SSH connections to an IPv4 address or network. Repeat to add networks. Setting this option also blocks new IPv6 SSH connections through the kiosk table. |
| `--ssh` | Enable SSH access for the selected administrator. This is the default. |
| `--no-ssh` | Disable SSH and enable the local tty2 login for recovery. |

### Clock, maintenance, and boot

| Option | Description |
| --- | --- |
| `--chrony` | Install and configure chrony as an NTP client. APT may replace another time daemon. |
| `--no-chrony` | Clear saved extra NTP servers and use the existing time daemon. The installer uses systemd-timesyncd when it finds no other installed client and the package is available. |
| `--ntp-server HOST` | Add a hostname or IP address as a chrony source alongside Debian's default sources. Repeat as needed. This option enables chrony. |
| `--reboot-time HH:MM` | Set the local time of the daily reboot and update-triggered reboots. The default is `04:00`. |
| `--daily-reboot` | Enable the daily reboot timer. This is the default. The timer's helper waits up to about 40 minutes for package locks. |
| `--no-daily-reboot` | Disable the daily reboot timer. Unattended upgrades can still schedule a required reboot. |
| `--block-usb-storage` | Block USB mass-storage modules. This is the default. The installer skips the block if it detects the root filesystem on USB. |
| `--allow-usb-storage` | Allow USB mass-storage modules. |
| `--watchdog` | Configure systemd's hardware watchdog on machines that support one. This is the default. |
| `--no-watchdog` | Remove the kiosk's systemd hardware watchdog settings. |
| `--grub-password-hash HASH` | Set the GRUB superuser password hash for `kioskadmin`. Use the PBKDF2 hash printed by `grub-mkpasswd-pbkdf2`. |
| `--reboot` | Reboot on successful completion, after a 10-second delay. |
| `--force` | Bypass the Debian release check. Systemd is still required. |
| `-h`, `--help` | Print installer help. |

## COMMANDS

Run these commands with `sudo kioskctl`.

| Command | Description |
| --- | --- |
| `status` | Show the kiosk service, update and reboot timers, clock synchronization, maintenance mode, and recent update log lines. |
| `logs` | Follow the kiosk journal for the current boot. |
| `restart` | Clear the service's failure state and restart the kiosk session. |
| `apply` | Regenerate the Chromium policy, splash page, and Sway output configuration. Run `restart` to reload the session. |
| `set-url URL` | Save a new URL, regenerate the configuration, and restart the session. |
| `update` | Run unattended-upgrade immediately. |
| `maintenance` | Stop the kiosk and start a login prompt on tty1. The setting persists across reboots. |
| `resume` | Leave maintenance mode and start the kiosk. |
| `help` | List commands. This is the default. |

## CONFIGURATION

To change browser or display settings, edit `/etc/kiosk/kiosk.conf` as root,
then run `sudo kioskctl apply && sudo kioskctl restart`. Keep the file
root-owned. It uses shell syntax and is read by the installer and the kiosk.
Use a fresh installer run to apply changes to SSH, firewall, update scheduling,
time sync, or other host settings.

Repeatable options add to the saved lists. To replace or clear an allowlist
or an SSH source restriction, edit `ALLOWED_URLS` or `SSH_ALLOW_FROM`
in the configuration file and apply the relevant changes. Use
`--clear-keyboard-layouts` to clear the saved keyboard list. Use
`--no-chrony` to clear the extra time sources before adding new ones.

The firewall uses default-drop input and forwarding on a standalone host. If
other nftables input or forward filtering is active during setup, the kiosk
table limits SSH and the other chains continue to govern traffic. Check that
existing firewall rules permit the selected SSH port and administrator source.

## RECOVERY

With SSH enabled, sign in remotely and run `sudo kioskctl maintenance` to get
a login prompt on tty1. Run `sudo kioskctl resume` from the remote session to
return to the kiosk.

With `--no-ssh`, connect a keyboard and press **Ctrl+Alt+F2** to reach tty2.
Sign in as the administrator and run `sudo kioskctl maintenance` or
`sudo kioskctl resume` as needed. Press **Alt+F1** from the text console to
return to tty1.

If the host cannot boot, use the firmware boot menu and recovery media.
For installations managed by an earlier experimental version, review existing
firewall and GRUB changes before using this installer.

## FILES

| Path | Purpose |
| --- | --- |
| `/etc/kiosk/kiosk.conf` | Saved settings. |
| `/etc/kiosk/maintenance` | Persistent maintenance-mode marker. |
| `/etc/kiosk/sway.conf`, `/etc/kiosk/sway-output.conf` | Kiosk compositor and output settings. |
| `/etc/chromium/policies/managed/kiosk.json` | Managed Chromium policy. |
| `/usr/local/share/kiosk/splash.html` | Generated startup page. |
| `/usr/local/sbin/kioskctl` | Administrator command. |
| `/etc/systemd/system/kiosk.service` | Kiosk service. |
| `/etc/systemd/system/kiosk-firewall.service` | Manager for the `inet kiosk` nftables table. |
| `/etc/systemd/system/kiosk-reboot.timer` | Daily reboot schedule. |
| `/var/log/kiosk-setup.log` | Installer log. |
| `/etc/default/grub.kiosk-bak`, `/etc/kiosk/grub-backups/10_linux` | Original GRUB files saved when GRUB is detected. |

## EXIT STATUS

`kiosk-setup.sh` returns **0** on success or when printing help and a nonzero
status on failure. Review the setup log after a failure. Changes made in
earlier steps may already be active.
