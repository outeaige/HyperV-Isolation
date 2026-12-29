#!/bin/sh
set -eu
[ "$interface" = wan0 ] || exit 1
# Never keep forwarding after a NAK, invalid renewal or a failed route change.
withdraw() {
    echo 0 >/proc/sys/net/ipv4/ip_forward
    rm -f /run/wan-ready
    ip -4 addr flush dev wan0
}
case "$1" in
    bound|renew)
        trap withdraw EXIT
        via=$(printf '%s\n' "$router" | cut -d' ' -f1)
        [ -n "$via" ] || exit 1
        bits=$(ipcalc -p "$ip" "$subnet" | cut -d= -f2)
        [ "$bits" -ge 1 ] && [ "$bits" -le 32 ] || exit 1
        # Compare using the shorter of the WAN and private prefixes.
        mask=$subnet
        [ "$bits" -le 24 ] || mask=255.255.255.0
        tun_mask=$subnet
        [ "$bits" -le 30 ] || tun_mask=255.255.255.252
        if [ "$(ipcalc -n "$ip" "$mask")" = "$(ipcalc -n @GATEWAY@ "$mask")" ] ||
           [ "$(ipcalc -n "$ip" "$tun_mask")" = "$(ipcalc -n @TUN@ "$tun_mask")" ]; then
            touch /run/subnet-conflict
            exit 1
        fi
        if ! ip -o -4 addr show dev wan0 | grep -Fq " $ip/$bits "; then
            withdraw
            ip addr add "$ip/$bits" dev wan0
        fi
        ip route replace default via "$via" dev wan0
        touch /run/wan-ready
        trap - EXIT
        ;;
    deconfig|nak) withdraw ;;
esac
