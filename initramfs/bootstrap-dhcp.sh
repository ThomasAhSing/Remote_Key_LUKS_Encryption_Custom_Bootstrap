#!/bin/sh
# BusyBox udhcpc event handler. Treat DHCP-provided fields as data, never shell.
set -eu
set -f
umask 077
PATH=/usr/sbin:/sbin:/usr/bin:/bin
export PATH

ipv4() {
    # No leading-zero/octal ambiguity or shell evaluation of network input.
    ipv4_rest=$1
    ipv4_count=0
    while :; do
        case "$ipv4_rest" in
            *.*) ipv4_part=${ipv4_rest%%.*}; ipv4_rest=${ipv4_rest#*.}; ipv4_more=yes ;;
            *) ipv4_part=$ipv4_rest; ipv4_more=no ;;
        esac
        case "$ipv4_part" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
        [ "${#ipv4_part}" -le 3 ] && [ "$ipv4_part" -le 255 ] || return 1
        ipv4_count=$((ipv4_count + 1))
        [ "$ipv4_more" = yes ] || break
        [ "$ipv4_count" -lt 4 ] || return 1
    done
    [ "$ipv4_count" -eq 4 ]
}

[ -n "${BOOTSTRAP_DHCP_INTERFACE:-}" ] &&
    [ "${interface:-}" = "$BOOTSTRAP_DHCP_INTERFACE" ] || exit 1
case "${1:-}" in
    deconfig)
        rm -f /run/bootstrap-network/ready
        /bin/busybox ifconfig "$interface" 0.0.0.0
        ;;
    bound|renew)
        ipv4 "${ip:-}" && ipv4 "${subnet:-}" || exit 1
        gateway=
        for address in ${router:-}; do
            ipv4 "$address" || exit 1
            [ -n "$gateway" ] || gateway=$address
        done
        [ -n "$gateway" ] && [ -n "${dns:-}" ] || exit 1
        for address in $dns; do ipv4 "$address" || exit 1; done
        /bin/busybox ifconfig "$interface" "$ip" netmask "$subnet" up
        /bin/busybox route del default dev "$interface" 2>/dev/null || :
        /bin/busybox route add default gw "$gateway" dev "$interface"
        # Ignore DHCP search/domain strings; only validated IPv4 DNS addresses.
        : > /etc/resolv.conf.bootstrap
        for address in $dns; do
            printf 'nameserver %s\n' "$address" >> /etc/resolv.conf.bootstrap
        done
        mv /etc/resolv.conf.bootstrap /etc/resolv.conf
        printf '%s\n' "$interface" > /run/bootstrap-network/ready
        ;;
    *) exit 0 ;;
esac
