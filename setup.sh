#!/usr/bin/env bash
# =============================================================================
# SwitchOffline - isolated Wi-Fi hotspot for a Switch 2 on a Raspberry Pi
# Target: fresh Raspberry Pi OS Lite (Trixie / Bookworm, NetworkManager)
#
# What it does:
#   1. Creates a Wi-Fi hotspot ($SSID) on wlan0 (password from file)
#   2. Blocks all forwarding from the hotspot -> no internet for clients
#   3. Resolves every DNS name to the Pi (10.42.0.1)
#   4. Runs a tiny HTTP responder that answers Nintendo's connection test
#      (ctest.cdn.nintendo.net / ctest.p01.ctest.srv.nintendo.net) with 200 OK
#
# Usage:
#   echo 'MySecretPass' > hotspot_password.txt
#   sudo ./setup.sh
#
# Override the password file location with:
#   sudo PASS_FILE=/path/to/file ./setup.sh
#
# NOTE: wlan0 can't be a Wi-Fi client and a hotspot at the same time.
#       If you're SSH'd in over Wi-Fi, the connection will drop at the last
#       step. Reconnect by joining the hotspot and: ssh <user>@10.42.0.1
# =============================================================================
set -euo pipefail

SSID="Switch2Offline"
CON_NAME="Hotspot"
IFACE="wlan0"
HOTSPOT_IP="10.42.0.1"   # pinned below via ipv4.addresses (any private /24 works)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS_FILE="${PASS_FILE:-$SCRIPT_DIR/hotspot_password.txt}"

log() { sync; echo -e "\n\033[1;32m==> $*\033[0m"; }   # sync: keep the log on the SD card even if power is pulled
die() { echo -e "\033[1;31mERROR: $*\033[0m" >&2; exit 1; }

# Save all output next to the script (on /boot/firmware this is the SD card's
# "bootfs" partition, so the log can be read on a Mac/PC - handy when headless)
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/setup.log}"
if touch "$LOG_FILE" 2>/dev/null; then
  exec > >(tee -a "$LOG_FILE") 2>&1
fi
echo "===== setup.sh started $(date) ====="
trap 'rc=$?; echo "===== setup.sh finished $(date), exit code $rc ====="; sync' EXIT

# ---------------------------------------------------------------------------
# 0. Pre-flight checks
# ---------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run with sudo: sudo $0"
[[ -f "$PASS_FILE" ]] || die "Password file not found: $PASS_FILE"

PASSWORD="$(head -n1 "$PASS_FILE" | tr -d '\r\n')"
(( ${#PASSWORD} >= 8 && ${#PASSWORD} <= 63 )) \
  || die "Password must be 8-63 characters (WPA2 requirement)"

command -v nmcli >/dev/null || die "NetworkManager (nmcli) not found"

# HOTSPOT_IP must be a valid IPv4 address, and its /24 must not already be
# used by another interface (e.g. eth0 on a 10.42.0.x network)
[[ "$HOTSPOT_IP" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] \
  || die "HOTSPOT_IP '$HOTSPOT_IP' is not a valid IPv4 address"
HOTSPOT_NET="${HOTSPOT_IP%.*}."
CONFLICT="$(ip -4 -o addr show | awk -v ifc="$IFACE" -v net="$HOTSPOT_NET" \
  '$2 != ifc && index($4, net) == 1 {print $2 " (" $4 ")"}')"
[[ -z "$CONFLICT" ]] \
  || die "Subnet ${HOTSPOT_NET}0/24 is already used by: $CONFLICT
       Pick another HOTSPOT_IP at the top of this script (e.g. 192.168.50.1)"

# ---------------------------------------------------------------------------
# 1. Packages (done first, while the Pi may still have internet)
# ---------------------------------------------------------------------------
PACKAGES=(nftables dnsmasq-base python3 curl)
MISSING=()
for p in "${PACKAGES[@]}"; do
  dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || MISSING+=("$p")
done

if (( ${#MISSING[@]} == 0 )); then
  log "Required packages already installed - skipping internet wait and apt"
else
  # On first boot the home Wi-Fi may still be connecting, so wait for it
  log "Missing packages: ${MISSING[*]} - waiting for internet (up to 2 min)"
  for i in $(seq 1 60); do
    if getent hosts deb.debian.org >/dev/null 2>&1; then
      echo "Internet is up"
      break
    fi
    (( i == 60 )) && echo "No internet after 2 min - will try with what's installed"
    sleep 2
  done

  log "Installing: ${MISSING[*]}"
  if apt-get update -qq && apt-get install -y -qq "${MISSING[@]}"; then
    :
  else
    echo "apt failed (no internet?) - continuing with what's installed"
  fi
fi
command -v nft >/dev/null     || die "nft (nftables) is missing"
command -v python3 >/dev/null || die "python3 is missing"

# ---------------------------------------------------------------------------
# 2. Firewall: block forwarding out of the hotspot (NM dispatcher hook)
#    NetworkManager re-adds its own NAT/forward rules every time the hotspot
#    comes up, so we re-apply our drop rule (priority -10 = runs before NM's).
# ---------------------------------------------------------------------------
log "Installing hotspot isolation firewall hook"
cat > /etc/NetworkManager/dispatcher.d/99-isolate-hotspot <<EOF
#!/bin/bash
IFACE="\$1"
ACTION="\$2"

if [ "\$IFACE" = "$IFACE" ] && [ "\$ACTION" = "up" ]; then
    /usr/sbin/nft add table inet switch_isolate 2>/dev/null
    /usr/sbin/nft flush table inet switch_isolate
    /usr/sbin/nft add chain inet switch_isolate forward '{ type filter hook forward priority -10; policy accept; }'
    /usr/sbin/nft add rule inet switch_isolate forward iifname "$IFACE" drop
fi
EOF
chmod 755 /etc/NetworkManager/dispatcher.d/99-isolate-hotspot

# ---------------------------------------------------------------------------
# 3. DNS: resolve every hostname to the Pi (NM's internal dnsmasq)
# ---------------------------------------------------------------------------
log "Configuring DNS redirect -> $HOTSPOT_IP"
mkdir -p /etc/NetworkManager/dnsmasq-shared.d
echo "address=/#/$HOTSPOT_IP" > /etc/NetworkManager/dnsmasq-shared.d/switch2.conf

# ---------------------------------------------------------------------------
# 4. Connection-test responder (Switch 1 + Switch 2 hostnames)
# ---------------------------------------------------------------------------
log "Installing connection-test responder"
cat > /usr/local/bin/ctest_server.py <<'EOF'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def _reply(self, with_body):
        host = self.headers.get("Host", "")
        print(f"{self.command} http://{host}{self.path}", flush=True)
        if "ctest" in host:
            self.send_response(200)
            self.send_header("X-Organization", "Nintendo")
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", "2")
            self.end_headers()
            if with_body:
                self.wfile.write(b"ok")
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()

    def do_GET(self):
        self._reply(True)

    def do_HEAD(self):
        self._reply(False)

    def log_message(self, *args):
        pass  # we print our own one-line log above


ThreadingHTTPServer(("0.0.0.0", 80), Handler).serve_forever()
EOF
chmod 644 /usr/local/bin/ctest_server.py

cat > /etc/systemd/system/ctest-spoof.service <<'EOF'
[Unit]
Description=Nintendo Connectivity Check Local Responder
After=network.target

[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/ctest_server.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable ctest-spoof.service
systemctl reset-failed ctest-spoof.service 2>/dev/null || true
systemctl restart ctest-spoof.service

# ---------------------------------------------------------------------------
# 4b. Optional Wi-Fi debug log (headless troubleshooting)
#     Only runs if the flag file /boot/firmware/wifi-debug exists. Then all
#     Wi-Fi / hotspot events (incl. clients failing to join) are appended to
#     /boot/firmware/wifi-debug.log, readable from the SD card on a Mac/PC.
# ---------------------------------------------------------------------------
log "Installing optional Wi-Fi debug logger"
cat > /usr/local/bin/wifi-debug-log.sh <<'EOF'
#!/bin/bash
LOG=/boot/firmware/wifi-debug.log
{
  echo "===== boot $(date) ====="
  nmcli -f NAME,TYPE,DEVICE,STATE connection show
  nmcli -f 802-11-wireless.mode,802-11-wireless.band,802-11-wireless.channel,802-11-wireless-security.key-mgmt,802-11-wireless-security.proto,802-11-wireless-security.pairwise,802-11-wireless-security.group,802-11-wireless-security.pmf connection show Hotspot
  iw dev 2>/dev/null
} >> "$LOG" 2>&1
sync
journalctl -f -n 200 -o short-iso 2>&1 \
  | grep --line-buffered -E 'wlan0|brcmf|wpa|WPA|Hotspot|dnsmasq|AP-STA|EAPOL|4-Way|assoc|auth|deauth' \
  | while IFS= read -r line; do echo "$line" >> "$LOG"; sync; done
EOF
chmod 755 /usr/local/bin/wifi-debug-log.sh

cat > /etc/systemd/system/wifi-debug.service <<'EOF'
[Unit]
Description=Log Wi-Fi/hotspot events to /boot/firmware/wifi-debug.log
ConditionPathExists=/boot/firmware/wifi-debug
After=NetworkManager.service

[Service]
ExecStart=/usr/local/bin/wifi-debug-log.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable wifi-debug.service
systemctl restart wifi-debug.service 2>/dev/null || true

# ---------------------------------------------------------------------------
# 5. Hotspot (last, because it takes over wlan0 and drops any Wi-Fi SSH)
# ---------------------------------------------------------------------------
log "Creating hotspot '$SSID' on $IFACE"
# With no Wi-Fi configured in Imager, Raspberry Pi OS leaves the radio
# blocked/off - unblock it and wait until NetworkManager can use wlan0
rfkill unblock wifi 2>/dev/null || true
nmcli radio wifi on 2>/dev/null || true
nmcli device set "$IFACE" managed yes 2>/dev/null || true
for i in $(seq 1 30); do
  STATE="$(nmcli -t -f DEVICE,STATE device 2>/dev/null | awk -F: -v d="$IFACE" '$1 == d {print $2}')"
  case "$STATE" in
    ""|unavailable|unmanaged) ;;
    *) echo "$IFACE is ready ($STATE)"; break ;;
  esac
  (( i == 30 )) && echo "WARNING: $IFACE still '${STATE:-missing}' after 30s - trying anyway"
  sleep 1
done
nmcli connection delete "$CON_NAME" >/dev/null 2>&1 || true

nmcli device wifi hotspot ifname "$IFACE" con-name "$CON_NAME" \
  ssid "$SSID" password "$PASSWORD"

# Persist across reboots, keep shared mode (DHCP), disable IPv6,
# force plain WPA2-PSK/CCMP with PMF off (Pi Wi-Fi chip + WPA3/PMF = clients fail)
nmcli connection modify "$CON_NAME" \
  connection.autoconnect yes \
  connection.autoconnect-priority 100 \
  ipv4.method shared \
  ipv4.addresses "$HOTSPOT_IP/24" \
  ipv6.method disabled \
  802-11-wireless-security.key-mgmt wpa-psk \
  802-11-wireless-security.proto rsn \
  802-11-wireless-security.pairwise ccmp \
  802-11-wireless-security.group ccmp \
  802-11-wireless-security.pmf disable

# Restart once so the dispatcher hook + DNS config are applied
nmcli connection down "$CON_NAME" >/dev/null 2>&1 || true
nmcli connection up "$CON_NAME"

# ---------------------------------------------------------------------------
# 6. Verify
# ---------------------------------------------------------------------------
log "Verifying"
echo "--- Hotspot IP ---"
ACTUAL_IP=""
for _ in $(seq 1 15); do
  ACTUAL_IP="$(ip -4 -o addr show dev "$IFACE" | awk '{split($4, a, "/"); print a[1]; exit}')"
  [[ -n "$ACTUAL_IP" ]] && break
  sleep 1
done
if [[ "$ACTUAL_IP" == "$HOTSPOT_IP" ]]; then
  echo "OK: $IFACE has $ACTUAL_IP"
else
  die "$IFACE has '${ACTUAL_IP:-no IPv4 address}', expected $HOTSPOT_IP.
       DNS redirect and connection test point at $HOTSPOT_IP and won't work.
       Check: nmcli connection show $CON_NAME | grep ipv4"
fi
echo "--- Switch 2 connection test ---"
curl -s -i -H "Host: ctest.p01.ctest.srv.nintendo.net" "http://$HOTSPOT_IP/" | head -n 5 || true
echo "--- Firewall ---"
nft list table inet switch_isolate 2>/dev/null || echo "WARNING: isolation table not loaded"
echo "--- Hotspot Wi-Fi security ---"
nmcli -f 802-11-wireless.band,802-11-wireless.channel,802-11-wireless-security.key-mgmt,802-11-wireless-security.proto,802-11-wireless-security.pairwise,802-11-wireless-security.group,802-11-wireless-security.pmf \
  connection show "$CON_NAME" || true

log "Done!"
cat <<EOF
  Wi-Fi SSID : $SSID
  Pi address : $HOTSPOT_IP   (ssh <user>@$HOTSPOT_IP)

  Connected devices / IPs : cat /var/lib/NetworkManager/dnsmasq-$IFACE.leases
  Live connection tests   : sudo journalctl -u ctest-spoof.service -f

  On the Switch 2: delete all other saved Wi-Fi networks, then join $SSID.
  ("Test Connection" may still fail at the HTTPS speed-test step - that's normal.)
EOF
