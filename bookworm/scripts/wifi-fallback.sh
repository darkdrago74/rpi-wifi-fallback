#!/bin/bash

# WiFi Fallback Script v1.4 - Smart Reconnect + self-healing dependencies/webserver
# v1.4 (adds to v1.3 fixes):
#  - ensure_dependencies(): installs any missing package (hostapd, dnsmasq, lighttpd,
#    lighttpd-mod-cgi, iptables, iw, ...) via apt - no manual install needed
#  - ensure_webserver(): installs lighttpd if missing, pins server.port to WEB_PORT
#    (8088 - port 80 belongs to the printer UI), enables+starts it, restores the web
#    files from /usr/local/share/wifi-fallback if missing, and VERIFIES with an HTTP
#    curl that the config page actually answers; repairs and re-verifies if not
#  - ensure_configs(): recreates /etc/hostapd/hostapd.conf, /etc/dnsmasq.conf and
#    /etc/wifi-fallback.conf with sane defaults if missing (adaptable to fresh machines)
#  - selfcheck(): logs a one-line health summary at startup and every loop
#  - standalone mode: `sudo wifi-fallback.sh --check` repairs everything and prints SELFCHECK
# Fixes (2026-11-17, debugged on voron02rpi):
#  - FORCE_DISCONNECT is now truly one-shot (variable was persisting in memory after the
#    sed removed it from the file -> re-triggered every loop)
#  - wpa_supplicant psk: 64-hex PMK must be UNQUOTED, passphrase quoted
#  - faster fallback: MAX_RETRIES 4->2, shorter wpa/dhclient timeouts
#  - setup_nat is idempotent and re-applied every loop while hotspot is active, so an
#    ethernet cable plugged AFTER hotspot start still gets internet sharing
#  - lighttpd web UI stays on fixed port 8088 (port 80 is owned by nginx/Mainsail on a
#    printer; the old port flip-flop made lighttpd crash with "Address already in use")
#  - NetworkManager availability is re-checked every loop (boot race with NM)
#  - hotspot -> wifi auto-switch does ONE quick attempt, then restores the hotspot
#    immediately (no more multi-minute AP outage every WIFI_CHECK_INTERVAL)

# Configuration
WIFI_INTERFACE="wlan0"
HOTSPOT_SSID="$(hostname)-hotspot"
HOTSPOT_PASSWORD="raspberry"
HOTSPOT_IP="192.168.66.66"
CHECK_INTERVAL=20
MAX_RETRIES=2
WIFI_CHECK_INTERVAL=300  # Check for WiFi availability every 5 minutes when in hotspot mode
CONFIG_FILE="/etc/wifi-fallback.conf"
LOG_FILE="/var/log/wifi-fallback.log"
WEB_PORT=8088             # fixed; do NOT use 80, the printer UI (nginx/Mainsail) owns it

# State variables
hotspot_active=false
wifi_connected=false
last_force_state=""
connection_attempts=0
last_wifi_check_time=0
nm_available=false
last_main_ssid=""
last_backup_ssid=""
pending_wifi_switch=false

nm_check() {
    if command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager; then
        nm_available=true
    else
        nm_available=false
    fi
}
nm_check

# ---------------------------------------------------------------------------
# Enhanced logging
log_message() {
    local level="$1"
    shift
    local message="$*"
    echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $message" | tee -a "$LOG_FILE"
    logger -t wifi-fallback "[$level] $message"
}

log_info() { log_message "INFO" "$@"; }
log_warn() { log_message "WARN" "$@"; }
log_error() { log_message "ERROR" "$@"; }
log_debug() { log_message "DEBUG" "$@"; }

# --- Self-healing: dependencies, configs, web server --------------------------
REQUIRED_PKGS=(hostapd dnsmasq lighttpd iptables-persistent netfilter-persistent iw wireless-tools net-tools curl wpasupplicant)
# lighttpd-mod-cgi only exists on newer Debian (trixie+); on bookworm mod_cgi ships
# inside the main lighttpd package - only require it if apt actually has it
if [ "$(apt-cache policy lighttpd-mod-cgi 2>/dev/null | awk '/Candidate:/ {print $2}')" != "(none)" ] && [ -n "$(apt-cache policy lighttpd-mod-cgi 2>/dev/null | awk '/Candidate:/ {print $2}')" ]; then
    REQUIRED_PKGS+=(lighttpd-mod-cgi)
fi
SHARE_DIR="/usr/local/share/wifi-fallback"   # backup copies of web files made by install.sh
APT_LOCK="/run/wifi-fallback-apt.lock"

ensure_dependencies() {
    local missing=()
    local pkg
    for pkg in "${REQUIRED_PKGS[@]}"; do
        dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        log_warn "Missing packages: ${missing[*]} - installing via apt..."
        # flock so the service loop and a manual --check never run apt concurrently
        if flock -n "$APT_LOCK" sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq 2>/dev/null; then
            if flock -n "$APT_LOCK" sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"; then
                log_info "Installed: ${missing[*]}"
            else
                log_error "Failed to install: ${missing[*]}"
            fi
        else
            log_debug "apt lock busy (another check running) - will retry next loop"
        fi
    fi
}

ensure_configs() {
    if [ ! -f "$CONFIG_FILE" ]; then
        log_warn "$CONFIG_FILE missing - creating default (hotspot on first boot)"
        sudo tee "$CONFIG_FILE" > /dev/null <<EOF
MAIN_SSID=""
MAIN_PASSWORD=""
BACKUP_SSID=""
BACKUP_PASSWORD=""
FORCE_HOTSPOT=true
EOF
        sudo chmod 600 "$CONFIG_FILE"
    fi
    if [ ! -f /etc/hostapd/hostapd.conf ] || ! grep -q '^interface=' /etc/hostapd/hostapd.conf; then
        log_warn "hostapd.conf missing/invalid - writing default"
        sudo tee /etc/hostapd/hostapd.conf > /dev/null <<EOF
interface=$WIFI_INTERFACE
driver=nl80211
ssid=$HOTSPOT_SSID
hw_mode=g
channel=7
wmm_enabled=0
macaddr_acl=0
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=$HOTSPOT_PASSWORD
wpa_key_mgmt=WPA-PSK
wpa_pairwise=TKIP
rsn_pairwise=CCMP
EOF
    fi
    if [ ! -f /etc/dnsmasq.conf ] || ! grep -q '192.168.66.66' /etc/dnsmasq.conf; then
        log_warn "dnsmasq.conf missing/invalid - writing default"
        sudo tee /etc/dnsmasq.conf > /dev/null <<EOF
interface=$WIFI_INTERFACE
bind-interfaces
listen-address=$HOTSPOT_IP
dhcp-range=192.168.66.10,192.168.66.50,255.255.255.0,24h
dhcp-option=3,$HOTSPOT_IP
dhcp-option=6,8.8.8.8,8.8.4.4
server=8.8.8.8
server=8.8.4.4
no-resolv
except-interface=eth0
except-interface=lo
cache-size=150
no-negcache
EOF
    fi
    # let this script own wlan0 (NetworkManager must not fight it) - needed on fresh machines
    if command -v nmcli >/dev/null 2>&1 && [ ! -f /etc/NetworkManager/conf.d/99-unmanaged-devices.conf ]; then
        printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$WIFI_INTERFACE" | sudo tee /etc/NetworkManager/conf.d/99-unmanaged-devices.conf > /dev/null
        nmcli general reload 2>/dev/null || true
        log_info "Set $WIFI_INTERFACE unmanaged in NetworkManager"
    fi
    # persistent IP forwarding (needed for hotspot internet sharing)
    if [ ! -f /etc/sysctl.d/99-wifi-fallback.conf ]; then
        echo 'net.ipv4.ip_forward=1' | sudo tee /etc/sysctl.d/99-wifi-fallback.conf > /dev/null
        sudo sysctl -p /etc/sysctl.d/99-wifi-fallback.conf > /dev/null 2>&1
        log_info "Enabled persistent ip_forward"
    fi
    # hostapd/dnsmasq are started/stopped by this script on demand - they must
    # NEVER autostart at boot, otherwise they fight over wlan0 with the script
    if systemctl is-enabled --quiet hostapd 2>/dev/null; then
        sudo systemctl disable hostapd 2>/dev/null || true
        log_info "Disabled hostapd boot autostart (this script controls it)"
    fi
    if systemctl is-enabled --quiet dnsmasq 2>/dev/null; then
        sudo systemctl disable dnsmasq 2>/dev/null || true
        log_info "Disabled dnsmasq boot autostart (this script controls it)"
    fi
}

ensure_webserver() {
    # 1. lighttpd installed? (cgi module = package lighttpd-mod-cgi on trixie,
    #    or built into lighttpd on bookworm as /usr/lib/lighttpd/mod_cgi.so)
    local cgi_ok=false
    dpkg -s lighttpd-mod-cgi >/dev/null 2>&1 && cgi_ok=true
    [ -f /usr/lib/lighttpd/mod_cgi.so ] && cgi_ok=true
    if ! command -v lighttpd >/dev/null 2>&1 || ! $cgi_ok; then
        log_warn "lighttpd/cgi missing - installing..."
        local pkgs=(lighttpd)
        if [ "$(apt-cache policy lighttpd-mod-cgi 2>/dev/null | awk '/Candidate:/ {print $2}')" != "(none)" ] && [ -n "$(apt-cache policy lighttpd-mod-cgi 2>/dev/null | awk '/Candidate:/ {print $2}')" ]; then
            pkgs+=(lighttpd-mod-cgi)
        fi
        if flock -n "$APT_LOCK" sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq 2>/dev/null; then
            flock -n "$APT_LOCK" sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" \
                || { log_error "cannot install lighttpd"; return 1; }
        fi
    fi
    # 1b. make sure the cgi module is enabled in lighttpd (bookworm: conf-enabled symlink)
    if [ -f /usr/lib/lighttpd/mod_cgi.so ] && [ ! -e /etc/lighttpd/conf-enabled/10-cgi.conf ] && [ -f /etc/lighttpd/conf-available/10-cgi.conf ]; then
        sudo ln -sf /etc/lighttpd/conf-available/10-cgi.conf /etc/lighttpd/conf-enabled/10-cgi.conf
        log_info "Enabled lighttpd cgi module (10-cgi.conf)"
    fi
    # 2. correct fixed port? (port 80 belongs to the printer UI - nginx/Mainsail)
    if [ -f /etc/lighttpd/lighttpd.conf ] && ! grep -q "^server\.port *= *$WEB_PORT" /etc/lighttpd/lighttpd.conf; then
        log_info "Fixing lighttpd port -> $WEB_PORT"
        sudo sed -i "s/^server\.port.*/server.port = $WEB_PORT/" /etc/lighttpd/lighttpd.conf
        grep -q "^server\.port *= *$WEB_PORT" /etc/lighttpd/lighttpd.conf || \
            echo "server.port = $WEB_PORT" | sudo tee -a /etc/lighttpd/lighttpd.conf > /dev/null
    fi
    # 3. CGI module + enable
    if command -v lighty-enable-mod >/dev/null 2>&1; then
        sudo lighty-enable-mod cgi >/dev/null 2>&1 || true
    fi
    sudo systemctl enable lighttpd >/dev/null 2>&1 || true
    # 4. web files present? restore from backup copy if not
    if [ -f "$SHARE_DIR/index.html" ] && [ ! -f /var/www/html/index.html ]; then
        log_warn "web root index.html missing - restoring from $SHARE_DIR"
        sudo cp "$SHARE_DIR/index.html" /var/www/html/
    fi
    if [ -f "$SHARE_DIR/wifi-config.cgi" ] && [ ! -f /usr/lib/cgi-bin/wifi-config.cgi ]; then
        log_warn "wifi-config.cgi missing - restoring from $SHARE_DIR"
        sudo cp "$SHARE_DIR/wifi-config.cgi" /usr/lib/cgi-bin/wifi-config.cgi
        sudo chmod +x /usr/lib/cgi-bin/wifi-config.cgi
        sudo chown www-data:www-data /usr/lib/cgi-bin/wifi-config.cgi 2>/dev/null || true
    fi
    # 5. running? then VERIFY it answers HTTP on WEB_PORT; repair if not
    if ! systemctl is-active --quiet lighttpd; then
        log_info "lighttpd not active - starting..."
        sudo systemctl restart lighttpd 2>/dev/null || sudo systemctl start lighttpd
        sleep 2
    fi
    if ! curl -s -o /dev/null --connect-timeout 3 "http://127.0.0.1:$WEB_PORT/"; then
        log_warn "lighttpd not answering on port $WEB_PORT - restarting and re-verifying"
        sudo systemctl restart lighttpd
        sleep 2
        if curl -s -o /dev/null --connect-timeout 3 "http://127.0.0.1:$WEB_PORT/"; then
            log_info "lighttpd verified OK on port $WEB_PORT"
        else
            log_error "lighttpd STILL not answering on port $WEB_PORT (check /var/log/lighttpd/error.log)"
        fi
    fi
}

selfcheck() {
    local pkgs_ok=yes
    local pkg
    for pkg in "${REQUIRED_PKGS[@]}"; do
        dpkg -s "$pkg" >/dev/null 2>&1 || pkgs_ok=no
    done
    local web_ok=no
    if systemctl is-active --quiet lighttpd && curl -s -o /dev/null --connect-timeout 3 "http://127.0.0.1:$WEB_PORT/"; then
        web_ok=yes
    fi
    local conf_ok=no;  [ -f "$CONFIG_FILE" ] && conf_ok=yes
    local hostapd_ok=no; [ -f /etc/hostapd/hostapd.conf ] && hostapd_ok=yes
    local dnsmasq_ok=no; [ -f /etc/dnsmasq.conf ] && dnsmasq_ok=yes
    local mode="transitioning"
    if [ "$FORCE_HOTSPOT" = "true" ]; then mode="forced-hotspot"
    elif is_wifi_connected; then mode="wifi"
    elif is_hotspot_active; then mode="hotspot"
    fi
    log_info "SELFCHECK: packages=$pkgs_ok web=$web_ok(port $WEB_PORT) conf=$conf_ok hostapd_conf=$hostapd_ok dnsmasq_conf=$dnsmasq_ok mode=$mode"
}

# One-call self-heal used at startup and every main-loop iteration
self_heal() {
    ensure_dependencies
    ensure_configs
    ensure_webserver
    selfcheck
}

# Get hotspot client count
get_hotspot_clients() {
    if pgrep hostapd >/dev/null; then
        local count=$(arp -an | grep -c "192.168.66" 2>/dev/null || echo "0")
        echo "$count"
    else
        echo "0"
    fi
}

# Check if WiFi network is available (scanning)
wifi_network_available() {
    local ssid="$1"
    [ -z "$ssid" ] && return 1

    log_debug "Scanning for WiFi network: $ssid"
    if [ "$nm_available" = true ]; then
        nmcli device wifi rescan 2>/dev/null || true
        sleep 2
        if nmcli device wifi list 2>/dev/null | grep -qF "$ssid"; then
            log_debug "Network $ssid found in scan"
            return 0
        fi
    fi
    if command -v iw >/dev/null 2>&1; then
        if sudo iw dev "$WIFI_INTERFACE" scan 2>/dev/null | grep -qF "SSID: $ssid"; then
            return 0
        fi
    elif command -v iwlist >/dev/null 2>&1; then
        if sudo iwlist "$WIFI_INTERFACE" scan 2>/dev/null | grep -q "ESSID:\"$ssid\""; then
            return 0
        fi
    fi
    log_debug "Network $ssid not found in scan"
    return 1
}

# Check if WiFi is connected
is_wifi_connected() {
    if [ "$nm_available" = true ]; then
        if nmcli device status 2>/dev/null | grep -q "^$WIFI_INTERFACE.*connected"; then
            if ip addr show "$WIFI_INTERFACE" | grep -q "inet .*scope global"; then
                return 0
            fi
        fi
    fi
    if command -v iwgetid >/dev/null 2>&1 && iwgetid "$WIFI_INTERFACE" >/dev/null 2>&1; then
        local ssid=$(iwgetid "$WIFI_INTERFACE" -r)
        if [ -n "$ssid" ] && ip addr show "$WIFI_INTERFACE" | grep -q "inet .*scope global"; then
            local gateway=$(ip route | grep default | grep "$WIFI_INTERFACE" | awk '{print $3}' | head -1)
            if [ -n "$gateway" ] && ping -c 1 -W 2 "$gateway" >/dev/null 2>&1; then
                return 0
            fi
        fi
    fi
    return 1
}

# Check if hotspot is running
is_hotspot_active() {
    if pgrep hostapd >/dev/null && ip addr show "$WIFI_INTERFACE" | grep -q "$HOTSPOT_IP"; then
        return 0
    fi
    return 1
}

# Clean interface
cleanup_interface() {
    log_info "Cleaning up interface $WIFI_INTERFACE..."
    local processes=("wpa_supplicant" "hostapd" "dnsmasq" "dhclient" "dhcpcd")
    for proc in "${processes[@]}"; do
        if pgrep "$proc" >/dev/null; then
            sudo killall -9 "$proc" 2>/dev/null || true
        fi
    done
    sleep 2
    sudo ip addr flush dev "$WIFI_INTERFACE" 2>/dev/null || true
    sudo ip link set "$WIFI_INTERFACE" down
    sleep 1
    sudo ip link set "$WIFI_INTERFACE" up
    sleep 1
}

# Connect using NetworkManager
connect_wifi_nm() {
    local ssid="$1"
    local password="$2"

    log_info "Connecting to $ssid using NetworkManager..."

    nmcli device set "$WIFI_INTERFACE" managed yes 2>/dev/null || true
    nmcli general reload 2>/dev/null || true

    # Wait for wlan0 to leave "unmanaged" state (up to 10s)
    local i=0
    while [ $i -lt 10 ]; do
        local state
        state=$(nmcli -t -f GENERAL.STATE device show "$WIFI_INTERFACE" 2>/dev/null)
        case "$state" in *unmanaged*) sleep 1; i=$((i+1)); continue ;; esac
        break
    done

    nmcli device wifi rescan 2>/dev/null || true
    sleep 2
    nmcli connection delete "$ssid" 2>/dev/null || true

    local ok=1
    if [ -n "$password" ]; then
        nmcli device wifi connect "$ssid" password "$password" ifname "$WIFI_INTERFACE" 2>/dev/null || ok=0
    else
        nmcli device wifi connect "$ssid" ifname "$WIFI_INTERFACE" 2>/dev/null || ok=0
    fi
    if [ $ok -eq 0 ]; then
        nmcli device set "$WIFI_INTERFACE" managed no 2>/dev/null || true
        return 1
    fi
    sleep 4
    if is_wifi_connected; then
        log_info "Successfully connected to $ssid via NetworkManager"
        return 0
    fi
    nmcli device set "$WIFI_INTERFACE" managed no 2>/dev/null || true
    return 1
}

# Connect using wpa_supplicant
connect_wifi_wpa() {
    local ssid="$1"
    local password="$2"

    log_info "Connecting to $ssid using wpa_supplicant..."

    # psk: 64-hex is a raw PMK and MUST be unquoted; anything else is a passphrase (quoted)
    local psk_line="key_mgmt=NONE"
    if [ -n "$password" ]; then
        if [ ${#password} -eq 64 ] && [[ "$password" =~ ^[0-9a-fA-F]{64}$ ]]; then
            psk_line="psk=$password"
        else
            psk_line="psk=\"$password\""
        fi
    fi

    cat > /tmp/wpa_temp.conf <<EOF
ctrl_interface=DIR=/var/run/wpa_supplicant GROUP=netdev
update_config=1
country=GB

network={
    ssid="$ssid"
    scan_ssid=1
    $psk_line
}
EOF

    sudo killall wpa_supplicant 2>/dev/null || true
    sudo wpa_supplicant -B -i "$WIFI_INTERFACE" -c /tmp/wpa_temp.conf -f /var/log/wpa_supplicant.log

    local attempts=0
    while [ $attempts -lt 12 ]; do
        if wpa_cli -i "$WIFI_INTERFACE" status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
            break
        fi
        sleep 1
        attempts=$((attempts + 1))
    done

    if [ $attempts -ge 12 ]; then
        log_warn "WPA authentication timeout"
        sudo killall wpa_supplicant 2>/dev/null || true
        return 1
    fi

    log_debug "Requesting DHCP..."
    sudo dhclient -r "$WIFI_INTERFACE" 2>/dev/null || true
    if sudo timeout 8 dhclient "$WIFI_INTERFACE" 2>/dev/null; then
        sleep 2
        if is_wifi_connected; then
            log_info "Successfully connected to $ssid via wpa_supplicant"
            return 0
        fi
    fi
    sudo killall wpa_supplicant 2>/dev/null || true
    return 1
}

# Main connection function
connect_to_wifi() {
    local ssid="$1"
    local password="$2"
    local network_name="$3"

    [ -z "$ssid" ] && return 1

    log_info "=== Starting connection attempt to $network_name network: $ssid ==="

    if is_hotspot_active; then
        stop_hotspot
        sleep 2
    fi

    cleanup_interface

    if [ "$nm_available" = true ]; then
        if connect_wifi_nm "$ssid" "$password"; then
            return 0
        fi
        log_warn "NetworkManager connection failed, trying wpa_supplicant..."
    fi

    if connect_wifi_wpa "$ssid" "$password"; then
        return 0
    fi

    log_error "Failed to connect to $ssid"
    return 1
}

# Setup NAT (idempotent; safe to call every loop while hotspot is active)
setup_nat() {
    echo 1 | sudo tee /proc/sys/net/ipv4/ip_forward > /dev/null

    # Generic masquerade for the hotspot subnet, works with any egress interface
    sudo iptables -t nat -C POSTROUTING -s 192.168.66.0/24 ! -d 192.168.66.0/24 -j MASQUERADE 2>/dev/null || \
        sudo iptables -t nat -A POSTROUTING -s 192.168.66.0/24 ! -d 192.168.66.0/24 -j MASQUERADE

    # Pick the external interface dynamically (must be UP *and* have an IPv4 address,
    # so a cable plugged in later is picked up on the next loop iteration)
    local ext_iface=""
    if ip link show eth0 2>/dev/null | grep -q "state UP" && ip -4 addr show eth0 | grep -q "inet "; then
        ext_iface="eth0"
    elif ip link show wlan1 2>/dev/null | grep -q "state UP" && ip -4 addr show wlan1 | grep -q "inet "; then
        ext_iface="wlan1"
    fi

    if [ -n "$ext_iface" ]; then
        sudo iptables -C FORWARD -i "$WIFI_INTERFACE" -o "$ext_iface" -j ACCEPT 2>/dev/null || \
            sudo iptables -A FORWARD -i "$WIFI_INTERFACE" -o "$ext_iface" -j ACCEPT
        sudo iptables -C FORWARD -i "$ext_iface" -o "$WIFI_INTERFACE" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
            sudo iptables -A FORWARD -i "$ext_iface" -o "$WIFI_INTERFACE" -m state --state ESTABLISHED,RELATED -j ACCEPT
        log_debug "NAT: hotspot clients share internet via $ext_iface"
    else
        # No external interface with an IP yet - allow forwarding out of wlan0 anyway
        sudo iptables -C FORWARD -i "$WIFI_INTERFACE" -j ACCEPT 2>/dev/null || \
            sudo iptables -A FORWARD -i "$WIFI_INTERFACE" -j ACCEPT
        sudo iptables -C FORWARD -o "$WIFI_INTERFACE" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
            sudo iptables -A FORWARD -o "$WIFI_INTERFACE" -m state --state ESTABLISHED,RELATED -j ACCEPT
        log_debug "NAT: no external interface with IP yet, generic forward rules only"
    fi
}

# Start hotspot
start_hotspot() {
    log_info "=== Starting hotspot mode ==="

    if [ "$nm_available" = true ]; then
        nmcli device set "$WIFI_INTERFACE" managed no 2>/dev/null || true
    fi

    cleanup_interface

    sudo ip addr add "$HOTSPOT_IP/24" dev "$WIFI_INTERFACE" 2>/dev/null || true

    log_info "Starting hostapd..."
    sudo systemctl start hostapd
    sleep 5

    if ! pgrep hostapd >/dev/null; then
        log_error "Failed to start hostapd"
        return 1
    fi

    log_info "Starting dnsmasq..."
    sudo systemctl start dnsmasq
    sleep 2

    if ! pgrep dnsmasq >/dev/null; then
        log_error "Failed to start dnsmasq"
        sudo systemctl stop hostapd
        return 1
    fi

    setup_nat

    if command -v iw >/dev/null 2>&1; then
        iw dev "$WIFI_INTERFACE" info 2>/dev/null | grep -q "type AP" \
            && log_info "wlan0 is in AP mode" \
            || log_warn "wlan0 not yet in AP mode (hostapd may still be settling)"
    fi

    log_info "✅ Hotspot started successfully"
    log_info "SSID: $HOTSPOT_SSID | Password: $HOTSPOT_PASSWORD"
    log_info "Config URL: http://$HOTSPOT_IP:$WEB_PORT"
    return 0
}

# Stop hotspot
stop_hotspot() {
    log_info "Stopping hotspot mode..."
    sudo systemctl stop hostapd 2>/dev/null || true
    sudo systemctl stop dnsmasq 2>/dev/null || true
    sudo iptables -t nat -D POSTROUTING -s 192.168.66.0/24 ! -d 192.168.66.0/24 -j MASQUERADE 2>/dev/null || true
    cleanup_interface
    log_info "Hotspot stopped"
}

# Standalone check/repair mode (safe to run anytime, even while the service runs):
#   sudo wifi-fallback.sh --check
# Installs missing packages, recreates missing configs, installs/repairs/verifies
# lighttpd on port $WEB_PORT, then prints a one-line SELFCHECK summary.
if [ "$1" = "--check" ]; then
    self_heal
    exit 0
fi

# Main loop
log_info "════════════════════════════════════════════════════════"
log_info "WiFi Fallback Service v1.4 starting..."
log_info "════════════════════════════════════════════════════════"

# Self-healing bootstrap: make sure we can run even on a fresh/partial install
ensure_dependencies
ensure_configs

# Load initial configuration
if [ -f "$CONFIG_FILE" ]; then
    source "$CONFIG_FILE"
    log_info "Configuration loaded from $CONFIG_FILE:"
    log_info "  Primary SSID: ${MAIN_SSID:-<none>}"
    log_info "  Backup SSID: ${BACKUP_SSID:-<none>}"
    log_info "  Force Hotspot: $FORCE_HOTSPOT"
    last_main_ssid="$MAIN_SSID"
    last_backup_ssid="$BACKUP_SSID"
else
    log_error "Configuration file not found at $CONFIG_FILE"
fi
last_force_state="$FORCE_HOTSPOT"

# Web server health: install/fix/verify lighttpd once at startup, then keep watching
ensure_webserver
selfcheck

while true; do
    current_time=$(date +%s)
    nm_check   # re-evaluate every loop (boot race fix)

    # Self-heal every loop (cheap when healthy: no apt unless something is missing,
    # no restart unless lighttpd is down or not answering)
    self_heal

    # Reload configuration
    if [ -f "$CONFIG_FILE" ]; then
        source "$CONFIG_FILE"

        # FORCE_DISCONNECT is a one-shot flag: consume it, remove it from the file AND
        # clear it from this shell's memory (source does not unset removed vars)
        if [ "$FORCE_DISCONNECT" = "true" ]; then
            log_info "⚠️ Force disconnect requested (Save & Connect Now)"
            sudo sed -i '/FORCE_DISCONNECT=/d' "$CONFIG_FILE"
            FORCE_DISCONNECT=""
            unset FORCE_DISCONNECT

            if is_hotspot_active; then
                clients=$(get_hotspot_clients)
                log_info "Forcing disconnect of $clients clients to switch to WiFi immediately"
                stop_hotspot
                hotspot_active=false
                connection_attempts=0
                pending_wifi_switch=false
                continue
            fi
        fi

        # Check if SSIDs changed
        if [ "$last_main_ssid" != "$MAIN_SSID" ] || [ "$last_backup_ssid" != "$BACKUP_SSID" ]; then
            log_info "Network configuration changed:"
            log_info "  Primary: $last_main_ssid -> $MAIN_SSID"
            log_info "  Backup: $last_backup_ssid -> $BACKUP_SSID"
            last_main_ssid="$MAIN_SSID"
            last_backup_ssid="$BACKUP_SSID"
            connection_attempts=0
        fi
    fi

    # Check if force hotspot state changed
    if [ "$last_force_state" != "$FORCE_HOTSPOT" ]; then
        log_info "Force hotspot changed from '$last_force_state' to '$FORCE_HOTSPOT'"
        last_force_state="$FORCE_HOTSPOT"

        if [ "$FORCE_HOTSPOT" = "true" ]; then
            if ! is_hotspot_active; then
                log_info "Force hotspot enabled - starting hotspot"
                start_hotspot && hotspot_active=true
                wifi_connected=false
                pending_wifi_switch=false
            fi
        else
            if is_hotspot_active; then
                log_info "Force hotspot disabled - marking for WiFi switch"
                pending_wifi_switch=true
            fi
        fi
    fi

    # Handle force hotspot mode
    if [ "$FORCE_HOTSPOT" = "true" ]; then
        if ! is_hotspot_active; then
            log_warn "Force hotspot enabled but hotspot not active - starting"
            start_hotspot && hotspot_active=true
            pending_wifi_switch=false
        else
            setup_nat   # keep NAT rules fresh (e.g. ethernet plugged in later)
        fi
    else
        # Normal mode - check current state
        wifi_connected=false
        hotspot_active=false

        if is_wifi_connected; then
            wifi_connected=true
            connection_attempts=0
            pending_wifi_switch=false
            # stale hostapd from a boot autostart would fight over wlan0 - kill it
            if pgrep hostapd >/dev/null && ! is_hotspot_active; then
                log_warn "hostapd running while on wifi - stopping it"
                sudo systemctl stop hostapd 2>/dev/null || sudo killall hostapd 2>/dev/null || true
            fi
        elif is_hotspot_active; then
            hotspot_active=true
            setup_nat   # keep NAT rules fresh while serving the hotspot

            if [ "$pending_wifi_switch" = true ]; then
                clients=$(get_hotspot_clients)
                if [ "$clients" -eq 0 ]; then
                    log_info "No clients connected - switching to WiFi as requested"
                    stop_hotspot
                    hotspot_active=false
                    connection_attempts=0
                    pending_wifi_switch=false
                    continue
                else
                    log_debug "Waiting for $clients clients to disconnect before switching (pending switch)"
                fi
            else
                # Periodic check for WiFi availability when in hotspot mode
                time_since_check=$((current_time - last_wifi_check_time))
                if [ $time_since_check -gt $WIFI_CHECK_INTERVAL ]; then
                    log_info "Periodic check: scanning for configured WiFi networks..."
                    last_wifi_check_time=$current_time

                    network_found=false
                    if [ -n "$MAIN_SSID" ] && wifi_network_available "$MAIN_SSID"; then
                        log_info "Primary network $MAIN_SSID is now available"
                        network_found=true
                    elif [ -n "$BACKUP_SSID" ] && wifi_network_available "$BACKUP_SSID"; then
                        log_info "Backup network $BACKUP_SSID is now available"
                        network_found=true
                    fi

                    if [ "$network_found" = true ]; then
                        clients=$(get_hotspot_clients)
                        if [ "$clients" -eq 0 ]; then
                            log_info "WiFi available and no clients - trying to switch (single attempt)"
                            stop_hotspot
                            if connect_to_wifi "$MAIN_SSID" "$MAIN_PASSWORD" "primary"; then
                                wifi_connected=true
                                connection_attempts=0
                            else
                                log_warn "WiFi switch failed - restoring hotspot immediately"
                                start_hotspot && hotspot_active=true
                                last_wifi_check_time=$(date +%s)
                            fi
                            continue
                        else
                            log_info "WiFi available but $clients clients connected - staying in hotspot"
                        fi
                    fi
                fi
            fi
        fi

        # Not connected to anything - try to connect
        if [ "$wifi_connected" = false ] && [ "$hotspot_active" = false ]; then
            connection_attempts=$((connection_attempts + 1))

            if [ -n "$MAIN_SSID" ] && [ $connection_attempts -le $MAX_RETRIES ]; then
                log_info "Connection attempt $connection_attempts/$MAX_RETRIES to primary network"
                if connect_to_wifi "$MAIN_SSID" "$MAIN_PASSWORD" "primary"; then
                    wifi_connected=true
                    connection_attempts=0
                    pending_wifi_switch=false
                fi
            elif [ -n "$BACKUP_SSID" ] && [ $connection_attempts -le $((MAX_RETRIES * 2)) ]; then
                log_info "Connection attempt $((connection_attempts - MAX_RETRIES))/$MAX_RETRIES to backup network"
                if connect_to_wifi "$BACKUP_SSID" "$BACKUP_PASSWORD" "backup"; then
                    wifi_connected=true
                    connection_attempts=0
                    pending_wifi_switch=false
                fi
            else
                log_info "All WiFi connection attempts failed - starting hotspot"
                if start_hotspot; then
                    hotspot_active=true
                    last_wifi_check_time=$current_time
                fi
                connection_attempts=0
            fi
        fi
    fi

    sleep $CHECK_INTERVAL
done
