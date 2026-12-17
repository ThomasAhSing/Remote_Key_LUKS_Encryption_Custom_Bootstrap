#!/bin/sh
# Shared trusted configuration handling; no Dropbox secrets are sourced here.
br_error() { printf 'bootstrap-initramfs: %s\n' "$1" >&2; }

br_positive() {
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 6 ]
}

br_load_config() {
    br_config=$1
    [ -f "$br_config" ] && [ ! -L "$br_config" ] || { br_error 'Configuration is missing or a symlink.'; return 1; }
    [ "$(stat -c '%u:%a' "$br_config" 2>/dev/null)" = 0:600 ] || {
        br_error 'Configuration must be root-owned with mode 600.'; return 1;
    }
    BOOTSTRAP_ENABLED=no
    BOOTSTRAP_ROOT_UUID= BOOTSTRAP_MAPPING= BOOTSTRAP_IMAGE_FILENAME=
    BOOTSTRAP_RETRY_DELAY=15 BOOTSTRAP_NET_INTERFACE=auto BOOTSTRAP_NET_MAC=
    BOOTSTRAP_DHCP_TIMEOUT=20 BOOTSTRAP_NET_MODULES=
    # This is deliberately a trusted root-owned shell config, unlike .env.
    . "$br_config"
    case "$BOOTSTRAP_ENABLED" in no) return 0 ;; yes) ;; *) br_error 'ENABLED must be yes or no.'; return 1 ;; esac
    case "$BOOTSTRAP_ROOT_UUID" in
        ????????-????-????-????-????????????) ;;
        *) br_error 'A LUKS UUID is required.'; return 1 ;;
    esac
    case "$BOOTSTRAP_ROOT_UUID" in *[!0-9a-fA-F-]*) br_error 'Invalid LUKS UUID.'; return 1 ;; esac
    case "$BOOTSTRAP_MAPPING" in ''|-*|*[!A-Za-z0-9_+-]*) br_error 'Invalid mapping name.'; return 1 ;; esac
    [ "${#BOOTSTRAP_MAPPING}" -le 127 ] || return 1
    case "$BOOTSTRAP_IMAGE_FILENAME" in ''|*/*|*\\*|*[[:cntrl:]]*) br_error 'Invalid PNG filename.'; return 1 ;; esac
    case "$BOOTSTRAP_IMAGE_FILENAME" in *.[pP][nN][gG]) ;; *) br_error 'Expected a .png filename.'; return 1 ;; esac
    br_positive "$BOOTSTRAP_RETRY_DELAY" && br_positive "$BOOTSTRAP_DHCP_TIMEOUT" || {
        br_error 'Retry/DHCP timeouts must be integers 1..999999.'; return 1;
    }
    case "$BOOTSTRAP_NET_INTERFACE" in ''|*[!A-Za-z0-9_.:-]*) br_error 'Invalid network interface.'; return 1 ;; esac
    if [ -n "$BOOTSTRAP_NET_MAC" ]; then
        case "$BOOTSTRAP_NET_MAC" in ??:??:??:??:??:??) ;; *) br_error 'Invalid NIC MAC.'; return 1 ;; esac
        case "$BOOTSTRAP_NET_MAC" in *[!0-9a-f:]* ) br_error 'Use a lowercase NIC MAC.'; return 1 ;; esac
    fi
    [ -n "$BOOTSTRAP_NET_MODULES" ] || { br_error 'Specify the NIC kernel driver module(s).'; return 1; }
    case "$BOOTSTRAP_NET_MODULES" in *[!A-Za-z0-9_' '-]*) br_error 'Invalid NIC module list.'; return 1 ;; esac
    return 0
}

br_block_boot() {
    br_error "$1 Boot is blocked; use the VM console to reboot into recovery."
    trap '' HUP INT TERM
    # initramfs-tools does not automatically stop on a boot-script failure.
    # Never return to its root-mount sequence on an error.
    while :; do sleep 30; done
}
