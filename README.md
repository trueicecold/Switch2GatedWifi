# GatedWifi: an offline Wi-Fi hotspot for Nintendo Switch 2

GatedWifi turns a Raspberry Pi into a Wi-Fi hotspot that has **no internet access**. A Nintendo Switch 2 can still join it and treats it as a working connection. Your PC and the Switch end up on the same local network, so you can send payloads and transfer files over FTP. The console never reaches Nintendo's servers, so it gets no updates, telemetry or server checks.

```
 ┌──────────┐      Wi-Fi       ┌──────────────────────┐
 │ Switch 2 │ ───────────────► │   Raspberry Pi       │      ✗ no internet
 └──────────┘                  │   hotspot 10.42.0.1  │ ───────────────────►
 ┌──────────┐      Wi-Fi       │   DNS → itself       │
 │    PC    │ ───────────────► │   fake ctest server  │
 └──────────┘                  └──────────────────────┘
```

## How it works

`setup.sh` configures a fresh Raspberry Pi OS install in one go:

1. **Creates a hotspot.** It starts a Wi-Fi hotspot on `wlan0` with NetworkManager. The password comes from a file, not from the script. The hotspot is forced to plain WPA2 with protected management frames (PMF) turned off. Without that, many devices fail to join a Pi hotspot with "Connection failed", even with the right password.
2. **Blocks the internet.** An `nftables` rule drops all traffic forwarded from the hotspot. A NetworkManager hook re-applies the rule every time the hotspot starts.
3. **Redirects DNS.** Every hostname resolves to the Pi itself.
4. **Answers the connection test.** A small Python service replies `200 OK` to Nintendo's connection test, at `ctest.cdn.nintendo.net` (Switch 1) and `ctest.p01.ctest.srv.nintendo.net` (Switch 2). The console then believes it's online.

After the first run, everything starts automatically on every boot.

## Requirements

- **A Raspberry Pi with built-in Wi-Fi**, such as the Pi Zero 2 W, Zero W, 3, 4, 400, 5 or 500. The Pi Zero 2 W is the best fit. A Raspberry **Pico** won't work, because it's a microcontroller and can't run Linux.
- **Raspberry Pi OS Lite, Trixie** (Debian 13). The first-boot steps below depend on Trixie's cloud-init. `setup.sh` itself also runs on Bookworm if you start it by hand.
- **No internet needed.** Raspberry Pi OS Lite already includes everything the script uses (`nftables`, `dnsmasq-base`, `python3`, `curl`). Internet is only needed on other operating systems where one of these is missing. The script installs it then.

## Setup (headless, no keyboard or monitor)

### 1. Flash the SD card

Use [Raspberry Pi Imager](https://www.raspberrypi.com/software/) and choose **Raspberry Pi OS Lite**. In Imager's settings (the "Edit settings" step), set:

- A username and password
- **SSH turned on**, so you can log in over the hotspot later
- Your home Wi-Fi is **optional**. The Pi switches its Wi-Fi to hotspot mode anyway.

### 2. Copy the files to the card

Re-insert the card. Only the `bootfs` partition shows up on your computer. Copy these two files to the top level of `bootfs`, next to `config.txt`:

- `setup.sh`
- `hotspot_password.txt`: rename `hotspot_password.txt.example` and replace its contents with your hotspot password (8–63 characters, on the first line)

### 3. Tell the Pi to run the script on first boot

Open `bootfs/user-data` in a text editor.

**If it has no `runcmd:` section**, add this at the end of the file:

```yaml
runcmd:
  - [bash, /boot/firmware/setup.sh]
```

**If it already has a `runcmd:` section**, add only the `- [bash, /boot/firmware/setup.sh]` line to it. Indent it the same way as the existing items. Don't add a second `runcmd:` key, because that makes the file invalid.

For example, if you didn't set up Wi-Fi in Imager, Imager adds its own `runcmd` to switch the Wi-Fi radio on. Add your line below Imager's two:

```yaml
runcmd:
  - [ rfkill, unblock, wifi ]
  - [ sh, -c, "for f in /var/lib/systemd/rfkill/*:wlan; do echo 0 > \"$f\"; done" ]
  - [bash, /boot/firmware/setup.sh]
```

> On the Pi, the `bootfs` partition appears at `/boot/firmware`.

### 4. Boot

**Safely eject the card** before removing it. Otherwise the copied files may never be written to the card. Then put it in the Pi and power it on. First boot takes **about 5 minutes**: the Pi expands the filesystem, applies your settings and then switches its Wi-Fi to hotspot mode. Don't unplug it early.

When the hotspot network appears, setup is done. The script's full output is saved to `bootfs/setup.log`.

## Using it

1. On the **Switch 2**, delete every other saved Wi-Fi network, then join the hotspot. Keeping only this network means the console can't fall back to a router that has internet.
2. Connect your **PC** to the same hotspot.
3. Find the Switch's IP address in **System Settings → Internet** on the console, or on the Pi:
   ```bash
   cat /var/lib/NetworkManager/dnsmasq-wlan0.leases
   ```
4. Send payloads and connect over FTP using that IP address.

> The full **Test Connection** in the Switch's settings may still fail at the later speed-test or NAT steps, because those use HTTPS. That's expected. What matters is that the console connects to the Wi-Fi and gets a `10.42.0.x` address.

### Logging in to the Pi

Join the hotspot, then run:

```bash
ssh <user>@10.42.0.1
```

### Useful commands

| What | Command |
|---|---|
| Watch connection-test requests live | `sudo journalctl -u ctest-spoof.service -f` |
| Test the fake connection-test server | `curl -i -H "Host: ctest.p01.ctest.srv.nintendo.net" http://10.42.0.1/` |
| Check the firewall rule is loaded | `sudo nft list table inet switch_isolate` |
| Restart the hotspot | `sudo nmcli connection down Hotspot && sudo nmcli connection up Hotspot` |

## Configuration

Edit the variables at the top of `setup.sh`:

| Variable | Default | Description |
|---|---|---|
| `SSID` | `SwitchOffline2` | Hotspot network name |
| `CON_NAME` | `Hotspot` | NetworkManager connection name |
| `IFACE` | `wlan0` | Wi-Fi interface. Change it for USB adapters or non-Pi devices; `nmcli device` lists the names |
| `HOTSPOT_IP` | `10.42.0.1` | The Pi's address on the hotspot. Any private `/24` address works |

The password file location can also be overridden:

```bash
sudo PASS_FILE=/path/to/password.txt bash setup.sh
```

## Running it manually

You don't have to use the first-boot method. On the Pi, run:

```bash
sudo bash setup.sh
```

The script is safe to run again: it recreates the hotspot and overwrites its own config files.

> If you're SSH'd in over Wi-Fi, your session **will drop** at the hotspot step, because `wlan0` can't be a client and a hotspot at the same time. Reconnect through the hotspot.

### Re-running from the SD card (no keyboard or SSH)

cloud-init only runs `runcmd` once for each *instance ID*. To make it run the script again (for example after copying an updated `setup.sh` to `bootfs`), give it a new ID in **both** of these files on `bootfs`:

1. `cmdline.txt`: change the value after `ds=nocloud;i=`, for example `i=rpi-imager-1234` → `i=rerun-1`. Keep the whole file on **one line**, and back it up first, because a broken `cmdline.txt` stops the Pi from booting.
2. `meta-data`: set the same value, for example `instance-id: rerun-1`.

On the next boot the script runs again and finishes in seconds.

## Troubleshooting

**The hotspot never appears**
Put the SD card back in your computer and open `bootfs/setup.log`. It has the script's full output, so you can see where it stopped. If there's **no** `setup.log`, the script never ran. Check the `runcmd` entry in `user-data`, and on a card that has already booted, see [Re-running from the SD card](#re-running-from-the-sd-card-no-keyboard-or-ssh). If the script failed before the hotspot step, the Pi is probably still on your home Wi-Fi, reachable as `ssh <user>@<hostname>.local`. cloud-init's own log is in `/var/log/cloud-init-output.log` on the Pi.

**The hotspot appears, but devices get "Connection failed"**
Check that `setup.log` shows `802-11-wireless-security.pmf: 1 (disable)` and `proto: rsn`. Then forget the network on the device and join again. If it still fails, turn on the Wi-Fi debug log:

1. Create an empty file named `wifi-debug` on `bootfs`.
2. Boot the Pi and try to connect.
3. Put the card back in your computer and read `bootfs/wifi-debug.log`. It records every Wi-Fi and hotspot event, including why a device was turned away.

Delete `wifi-debug` afterwards to turn the logging off and avoid needless writes to the SD card.

**The Switch says it can't connect to the internet**
- Run the `curl` test above. It should return `HTTP/1.0 200 OK` and `X-Organization: Nintendo`.
- Watch `journalctl -u ctest-spoof.service -f` while the Switch connects. You should see its `ctest` requests arrive.
- Make sure IPv6 is disabled in the Switch's network settings.

**"Subnet 10.42.0.0/24 is already used by…"**
Another network interface on the Pi is already using that address range. Change `HOTSPOT_IP` to a different one, for example `192.168.50.1`.

**"Password must be 8-63 characters"**
WPA2 requires a passphrase of 8 to 63 characters. Check the first line of `hotspot_password.txt`.

## Security notes

- `bootfs` is a FAT partition with no file permissions, so **anyone with the SD card can read `hotspot_password.txt`**. After setup, you can delete it:
  ```bash
  sudo rm /boot/firmware/hotspot_password.txt
  ```
  During setup, NetworkManager saves its own copy of the password in `/etc/NetworkManager/system-connections/Hotspot.nmconnection`, which only root can read, so the hotspot keeps working. You only need `hotspot_password.txt` again to re-run `setup.sh`, which stops if the file is missing.
- To **change the hotspot password** later, either update `hotspot_password.txt` and re-run `setup.sh`, or change it directly on the Pi:
  ```bash
  sudo nmcli connection modify Hotspot wifi-sec.psk 'NewPassword'
  sudo nmcli connection up Hotspot
  ```
  The password must be 8–63 characters.
- Never commit `hotspot_password.txt`, `user-data` or `network-config` to git. They contain your passwords and Wi-Fi credentials. A `.gitignore` is included.

## Disclaimer

This project isn't affiliated with or endorsed by Nintendo. It only creates an isolated local network. Use it at your own risk and follow the laws and terms of service that apply to you.
