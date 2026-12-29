#!/bin/sh
set -eu
umask 077
export PATH=/sbin:/bin:/usr/sbin:/usr/bin
exec </dev/null >/dev/console 2>&1

# COM1 is a one-way status channel. Never use it as a console or log sink.
# Only allow already defined frames, never command output, parameters or input.
status() {
    case "$1" in
        READY|DOWN|'WAIT DHCP'|'BLOCKED OFFLINE_DEMO'|'BLOCKED MODULES'|\
        'BLOCKED FIREWALL'|'BLOCKED WAN'|'BLOCKED LAN'|'BLOCKED POLICY'|\
        'BLOCKED CONFIG'|'BLOCKED DHCP_SERVER'|'BLOCKED DHCP_CLIENT'|\
        'BLOCKED SUBNET_CONFLICT'|'BLOCKED TUNNEL_ROUTE'|'BLOCKED INTERNAL') ;;
        *) return 1 ;;
    esac
    [ -c /dev/ttyS0 ] && printf 'HVI1 %s\n' "$1" >/dev/ttyS0
}
shutdown_path() {
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    echo 0 >/proc/sys/net/ipv4/ip_forward || ip link set lan0 down
    echo "ISOLATION BLOCKED $1"
    while :; do
        status "BLOCKED $1"
        sleep 4
    done
}
trap 'shutdown_path INTERNAL' EXIT HUP INT TERM
echo "ISOLATION START"
echo 0 >/proc/sys/net/ipv4/ip_forward
# Disable terminal echo, flow control and all input/output translation.
[ -c /dev/ttyS0 ] && stty -F /dev/ttyS0 115200 raw -echo clocal cs8 -parenb -cstopb -crtscts || shutdown_path INTERNAL
[ ! -f /etc/offline-demo ] || shutdown_path OFFLINE_DEMO
ip link set lo up
modprobe hv_utils 2>/dev/null || :
for mod in tun nf_tables nf_conntrack nft_ct; do
    modprobe "$mod" || shutdown_path MODULES
done
# Check the actual installed table without writing addresses to the console.
guard_ready() {
    [ "$(nft -nn list table inet isolation 2>/dev/null | grep -c 'policy drop;')" = 3 ]
}
nft -f /etc/guard.nft >/run/firewall.log 2>&1 && guard_ready || shutdown_path FIREWALL
echo "ISOLATION FIREWALL OK"
rename_link() {
    count=0
    while [ "$count" -lt 50 ]; do
        for device in /sys/class/net/*; do
            [ "$(cat "$device/address")" = "$1" ] || continue
            ip link set "$(basename "$device")" name "$2" || return 1
            return 0
        done
        count=$((count+1))
        sleep 1
    done
    return 1
}
rename_link @WAN_MAC@ wan0 || shutdown_path WAN
rename_link @LAN_MAC@ lan0 || shutdown_path LAN
ip link set wan0 up || shutdown_path WAN
ip link set lan0 up || shutdown_path LAN
ip addr add @GATEWAY@/24 dev lan0 || shutdown_path LAN
ip -4 route add unreachable default metric 900 table 172 || shutdown_path POLICY
ip -4 rule add pref 110 iif lan0 lookup 172 || shutdown_path POLICY
ip -4 rule add pref 120 iif lan0 unreachable || shutdown_path POLICY
echo 0 >/proc/sys/net/ipv4/conf/all/rp_filter
echo 0 >/proc/sys/net/ipv4/conf/default/rp_filter
echo 0 >/proc/sys/net/ipv4/conf/all/send_redirects
echo 0 >/proc/sys/net/ipv4/conf/lan0/send_redirects
/usr/bin/sing-box check -c /etc/node.json >/run/syntax.log 2>&1 || shutdown_path CONFIG
echo "ISOLATION CONFIG OK"
/sbin/udhcpc -f -i wan0 -s /lease -t 4 -T 3 -A 4 -R -x hostname:gateway >/run/wan.log 2>&1 &
dhcpc=$!
dnsmasq --keep-in-foreground --conf-file=/dev/null --bind-interfaces --interface=lan0 \
    --except-interface=lo --port=0 --no-resolv --no-hosts --user=nobody --group=nobody \
    --dhcp-authoritative --dhcp-range=@NETWORK@,static,255.255.255.0,1h \
    --dhcp-host=@CLIENT_MAC@,@CLIENT@ --dhcp-ignore='tag:!known' --no-ping \
    --dhcp-option=3,@GATEWAY@ --dhcp-option=6,1.1.1.1,9.9.9.9 --dhcp-option=26,1500 \
    --dhcp-leasefile=/run/leases --log-facility=- >/run/lan.log 2>&1 &
dhcpd=$!

check_dhcp() {
    kill -0 "$dhcpd" 2>/dev/null || shutdown_path DHCP_SERVER
    kill -0 "$dhcpc" 2>/dev/null || shutdown_path DHCP_CLIENT
    [ ! -f /run/subnet-conflict ] || shutdown_path SUBNET_CONFLICT
}
lan_ready() {
    # Require the UDP/67 socket and LAN address, not an actual client lease.
    # Windows starts only AFTER this status, so there may be no peer yet.
    grep -Eq '^[[:space:]]*[0-9]+:[[:space:]]+[0-9A-Fa-f]+:0043[[:space:]]' /proc/net/udp &&
        ip -o -4 addr show dev lan0 | grep -Fq ' @GATEWAY@/24 '
}
wan_ready() {
    [ -f /run/wan-ready ] && [ "$(cat /sys/class/net/wan0/carrier)" = 1 ] &&
        ip -4 addr show dev wan0 | grep -q 'inet ' &&
        ip -4 route show default dev wan0 | grep -q '^default via '
}
tun_ready() {
    kill -0 "$engine" 2>/dev/null &&
        ip -4 addr show dev tunnel0 up 2>/dev/null | grep -q 'inet '
}
paths_ready() {
    check_dhcp
    lan_ready || shutdown_path DHCP_SERVER
    guard_ready || shutdown_path FIREWALL
    wan_ready && tun_ready || return 1
    ip -4 route show table 172 | grep -q '^default dev tunnel0 ' || shutdown_path TUNNEL_ROUTE
    ip -4 route show table 172 | grep -q '^unreachable default ' || shutdown_path POLICY
    ip -4 rule show | grep -Eq '^110:.* iif lan0 lookup 172([[:space:]]|$)' || shutdown_path POLICY
    ip -4 rule show | grep -Eq '^120:.* iif lan0 unreachable([[:space:]]|$)' || shutdown_path POLICY
}
heartbeat() {
    paths_ready || return 1
    # A fast lease replacement may clear forwarding between two samples.
    # Rebuild the tunnel on this path, never signal readiness prematurely.
    [ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] || return 1
    status READY || shutdown_path INTERNAL
}
count=0
while ! lan_ready; do
    check_dhcp
    count=$((count+1))
    [ "$count" -le 15 ] || shutdown_path DHCP_SERVER
    sleep 1
done
while :; do
    echo "ISOLATION WAIT WAN DHCP"
    while ! wan_ready; do
        check_dhcp
        status 'WAIT DHCP'
        sleep 4
    done
    check_dhcp
    /usr/bin/sing-box run -c /etc/node.json >/run/engine.log 2>&1 &
    engine=$!
    count=0
    while ! tun_ready; do
        count=$((count+1))
        if ! kill -0 "$engine" 2>/dev/null || [ "$count" -gt 30 ]; then
            break
        fi
        if [ "$((count % 4))" = 0 ]; then status DOWN; fi
        sleep 1
    done
    if tun_ready; then
        echo 0 >/proc/sys/net/ipv4/conf/tunnel0/rp_filter
        ip route replace default dev tunnel0 metric 10 table 172 || shutdown_path TUNNEL_ROUTE
        if paths_ready; then
            echo 1 >/proc/sys/net/ipv4/ip_forward
            echo "ISOLATION TUN READY"
            while heartbeat; do sleep 4; done
        fi
    fi
    echo 0 >/proc/sys/net/ipv4/ip_forward
    echo "ISOLATION TUN DOWN"
    status DOWN
    kill "$engine" 2>/dev/null || :
    wait "$engine" || :
    sleep 4
done
