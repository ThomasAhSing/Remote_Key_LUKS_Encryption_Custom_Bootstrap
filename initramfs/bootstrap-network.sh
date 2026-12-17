#!/bin/sh
# One bounded wired-DHCP attempt; bootstrap.sh owns retry delays.
set +x
set -eu
PATH=/usr/sbin:/sbin:/usr/bin:/bin
export PATH
. /lib/bootstrap/initramfs-lib.sh
br_load_config /etc/bootstrap-remote/bootstrap.conf
[ "$BOOTSTRAP_ENABLED" = yes ] || exit 1

interface=
for net_path in /sys/class/net/*; do
    candidate=${net_path##*/}
    [ "$candidate" != lo ] || continue
    [ -f "$net_path/address" ] || continue
    if [ -n "$BOOTSTRAP_NET_MAC" ]; then
        IFS= read -r candidate_mac < "$net_path/address"
        [ "$candidate_mac" = "$BOOTSTRAP_NET_MAC" ] || continue
    elif [ "$BOOTSTRAP_NET_INTERFACE" != auto ]; then
        [ "$candidate" = "$BOOTSTRAP_NET_INTERFACE" ] || continue
    fi
    [ -z "$interface" ] || { br_error 'More than one matching NIC; configure its MAC.'; exit 1; }
    interface=$candidate
done
[ -n "$interface" ] || { br_error 'Network interface is not present yet.'; exit 1; }

mkdir -p /run/bootstrap-network
chmod 700 /run/bootstrap-network
rm -f /run/bootstrap-network/ready
/bin/busybox ip link set dev "$interface" up
BOOTSTRAP_DHCP_INTERFACE=$interface
export BOOTSTRAP_DHCP_INTERFACE
if ! /bin/busybox timeout -s TERM "$BOOTSTRAP_DHCP_TIMEOUT" \
    /bin/busybox udhcpc -f -n -q -t 3 -T 3 -i "$interface" \
    -s /lib/bootstrap/bootstrap-dhcp.sh >/dev/null 2>&1; then
    br_error 'DHCP failed or timed out.'
    exit 1
fi
[ -s /run/bootstrap-network/ready ] && [ -s /etc/resolv.conf ] || {
    br_error 'DHCP did not install an address and DNS configuration.'; exit 1;
}
IFS= read -r ready_interface < /run/bootstrap-network/ready
[ "$ready_interface" = "$interface" ]
