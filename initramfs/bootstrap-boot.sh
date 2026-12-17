#!/bin/sh
set +x
set +v
set -u
PATH=/usr/sbin:/sbin:/usr/bin:/bin
LC_ALL=C
export PATH LC_ALL
umask 077
. /lib/bootstrap/initramfs-lib.sh
trap 'br_block_boot "Unlock boot entry was interrupted."' HUP INT TERM
br_load_config /etc/bootstrap-remote/bootstrap.conf || br_block_boot 'Invalid configuration.'
[ "$BOOTSTRAP_ENABLED" = yes ] || br_block_boot 'Enabled image has disabled configuration.'

# /run must be memory-backed; never stage an unlock key on the root disk.
run_is_tmpfs=no
while read -r mount_source mount_target mount_type mount_options mount_rest; do
    if [ "$mount_target" = /run ] && [ "$mount_type" = tmpfs ]; then run_is_tmpfs=yes; fi
done < /proc/mounts
[ "$run_is_tmpfs" = yes ] || br_block_boot '/run is not mounted as tmpfs.'
mkdir -p /run/bootstrap-private || br_block_boot 'Cannot create private workspace.'
chmod 700 /run/bootstrap-private || br_block_boot 'Cannot protect private workspace.'

# VM RTC normally provides valid time. Never bypass TLS validation for a bad clock.
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY
unset LSB_DECODER BOOTSTRAP_MAX_ATTEMPTS
CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
TMPDIR=/run/bootstrap-private
BOOTSTRAP_MAX_ATTEMPTS=0
BOOTSTRAP_NETWORK_HOOK=/lib/bootstrap/bootstrap-network.sh
export CURL_CA_BUNDLE TMPDIR BOOTSTRAP_MAX_ATTEMPTS BOOTSTRAP_NETWORK_HOOK BOOTSTRAP_RETRY_DELAY

br_error 'Waiting for the configured LUKS2 root device.'
while :; do
    device=$(blkid -U "$BOOTSTRAP_ROOT_UUID" 2>/dev/null) || device=
    case "$device" in
        /dev/*)
            if [ -b "$device" ]; then break; fi
            ;;
    esac
    sleep "$BOOTSTRAP_RETRY_DELAY" || br_block_boot 'Device wait failed.'
done
# blkid found the volume by UUID; ensure it is a real LUKS2 header too.
cryptsetup isLuks --type luks2 "$device" >/dev/null 2>&1 || br_block_boot 'Configured root device is not LUKS2.'
if ! sh /lib/bootstrap/bootstrap.sh unlock "$BOOTSTRAP_IMAGE_FILENAME" "$device" "$BOOTSTRAP_MAPPING"; then
    br_block_boot 'Remote root unlock failed.'
fi
cryptsetup status "$BOOTSTRAP_MAPPING" >/dev/null 2>&1 &&
    [ -b "/dev/mapper/$BOOTSTRAP_MAPPING" ] || br_block_boot 'Root mapping is unavailable.'
br_error 'Root unlocked; returning to Debian root mounting.'
