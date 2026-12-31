# Debian Touchscreen Kiosk

`kiosk-setup.sh` turns a Debian 13 machine into a touchscreen kiosk that shows one website full screen, with an on-screen keyboard. It also sets up automatic updates, a firewall, and basic hardening.
It is based on Chromium, Squeekboard, and sway.

> **Use a dedicated machine.** The script changes the login console, network access, and boot settings. Have physical access and a bootable USB stick ready in case you need to recover.

## Before you start

You need:

- **Debian 13 (trixie)** with working network and APT sources. No desktop environment is needed.
- **A normal user with `sudo` access** to administer the kiosk. (In the Debian installer, leaving the root password blank gives the first user `sudo`.)
- **A password or SSH key** for that user, so you can sign in over SSH.

## Quick start

Install Debian 13 to a machine
Setup a user (don't name it kiosk as the script creates a user named that for actually running the kiosk)
Don't install a desktop environment, all the packages you need will be installed by the script
Copy `kiosk-setup.sh` to the machine, then for a simple default install run:

```sh
chmod +x kiosk-setup.sh
sudo ./kiosk-setup.sh --url 'https://kiosk.example.org'
sudo systemctl reboot
```

After the reboot, check that the page loads, touch and the keyboard work, and you can sign in to administer the machine.

## Common options

Add these to the install command as needed:

| Option | What it does |
| --- | --- |
| `--allow-url URL` | Let the browser visit another address, such as a login or payment site. Repeatable. |
| `--rotate DIR` | Rotate the screen: `normal`, `left`, `right`, or `inverted`. |
| `--keyboard-layout ID` | Add a keyboard layout, such as `de` or `us+intl`. US is always the starting layout. Repeatable. |
| `--idle-reset SECONDS` | Restart the browser after this much inactivity. `0` (default) turns it off. |
| `--persistent-profile` | Keep cookies and logins across browser restarts. By default they are wiped. |

For example, a rotated screen with a separate login site, reset after 5 idle minutes:

```sh
sudo ./kiosk-setup.sh --url 'https://kiosk.example.org' \
  --allow-url 'https://login.example.com' \
  --rotate left --idle-reset 300
```

The browser blocks any address that isn't allowed. If a page or login doesn't load, you probably need another `--allow-url`.

## Post-install kioskctl commands

Run these over SSH:

| Command | What it does |
| --- | --- |
| `sudo kioskctl status` | Show the kiosk's health, timers, and recent updates. |
| `sudo kioskctl logs` | Follow the live log. |
| `sudo kioskctl restart` | Restart the kiosk session. |
| `sudo kioskctl set-url URL` | Change the page and restart. |
| `sudo kioskctl update` | Install updates now. |
| `sudo kioskctl maintenance` | Stop the kiosk and show a login prompt on its screen. Stays on after reboot. |
| `sudo kioskctl resume` | Start the kiosk again. |

By default, the machine installs Debian updates automatically and reboots daily at 04:00.

## Changing settings

**Browser, screen, and keyboard settings:** edit `/etc/kiosk/kiosk.conf`, then run:

```sh
sudo kioskctl apply && sudo kioskctl restart
```

**Everything else** (SSH, firewall, reboot schedule, time sync, hardening): run the installer again with the new options. It remembers your previous settings, so you don't need `--url` again.

Options that can be repeated *add* to the saved list. To remove an entry, edit `ALLOWED_URLS` or `SSH_ALLOW_FROM` in `kiosk.conf`, then apply as above (for allowed URLs) or rerun the installer (for SSH sources).

## Troubleshooting and recovery

- **Installation failed:** check `/var/log/kiosk-setup.log`. Earlier steps may already have taken effect.
- **Kiosk not working:** check `sudo kioskctl status` and `sudo kioskctl logs`. With SSH enabled, repeated session failures reboot the machine.
- **No SSH (installed with `--no-ssh`):** connect a keyboard, press **Ctrl+Alt+F2**, sign in, and run `sudo kioskctl maintenance`. Press **Alt+F1** to return to the first screen.
- **Machine won't boot:** use the firmware boot menu and your recovery USB. The normal GRUB menu and recovery entries are disabled.

## Advanced options

Run `./kiosk-setup.sh --help` for the built-in summary.

### Browser and keyboard

| Option | What it does |
| --- | --- |
| `--browser-flags "FLAGS"` | Pass extra flags to Chromium, such as `"--disable-gpu"`. |
| `--keyboard-scale FACTOR` | Keyboard height, `0.50` to `2.00` (default `1.0`). |
| `--keyboard-theme THEME` | `default`, `dark`, or `high-contrast`. |
| `--clear-keyboard-layouts` | Remove saved extra layouts. |
| `--no-persistent-profile` | Go back to wiping the profile (default). |

### Administrator access

| Option | What it does |
| --- | --- |
| `--admin-user USER` | Choose the admin account. Defaults to the user running `sudo`, or UID 1000. |
| `--ssh-key "KEY"` | Add a public SSH key for the admin. |
| `--ssh-key-file FILE` | Add the key from the first line of a file. |
| `--ssh-key-only` | Disable SSH password login. Recommended once you have a key. |
| `--ssh-password-auth` | Allow password and key login (default). |
| `--ssh-port N` | Change the SSH port (default `22`). |
| `--ssh-allow-from CIDR` | Accept SSH only from this IPv4 address or network. Repeatable. Also blocks IPv6 SSH. |
| `--no-ssh` | Disable SSH and recover locally on tty2. Requires a local password and keyboard. |
| `--ssh` | Turn SSH back on (default). |

If the machine already has its own nftables filtering rules, the kiosk only adds SSH rules. Make sure your existing rules allow your SSH port.

### Updates and time

| Option | What it does |
| --- | --- |
| `--reboot-time HH:MM` | Time for daily and update reboots (default `04:00`). Updates are scheduled around 01:30–02:45. |
| `--no-daily-reboot` | Reboot only when updates require it. |
| `--daily-reboot` | Turn daily reboots back on (default). |
| `--chrony` | Use chrony for time sync. |
| `--ntp-server HOST` | Add a time server (enables chrony). Repeatable. |
| `--no-chrony` | Remove extra time servers and use the existing time service. |

### Hardware, boot, and installer

| Option | What it does |
| --- | --- |
| `--allow-usb-storage` | Allow USB storage devices. |
| `--block-usb-storage` | Block USB storage (default; skipped if Debian runs from USB). |
| `--no-watchdog` | Disable the hardware watchdog. |
| `--watchdog` | Enable the hardware watchdog (default). |
| `--grub-password-hash HASH` | Password-protect GRUB editing (user `kioskadmin`). Create the hash with `grub-mkpasswd-pbkdf2`. |
| `--reboot` | Reboot automatically after a successful install. |
| `--force` | Skip the Debian 13 version check. |

### Important files

| Path | Purpose |
| --- | --- |
| `/etc/kiosk/kiosk.conf` | Saved settings. Keep it owned by root. |
| `/etc/chromium/policies/managed/kiosk.json` | Browser restrictions (generated). |
| `/etc/systemd/system/kiosk.service` | Kiosk service. |
| `/var/log/kiosk-setup.log` | Installer log. |
| `/etc/default/grub.kiosk-bak` | Backup of the original GRUB settings. |
