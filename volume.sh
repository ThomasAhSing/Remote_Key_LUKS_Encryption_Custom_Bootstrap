#!/bin/sh
# Normal-Linux persistent file-backed LUKS2 volume lifecycle.
set +x
set +v
set -u
LC_ALL=C
export LC_ALL
umask 077
case "$0" in */*) module_dir=${0%/*}; module_dir=${module_dir:-/} ;; *) module_dir=. ;; esac
module_dir=$(CDPATH= cd -P "$module_dir" && pwd) || exit 2
. "$module_dir/volume-lib.sh"
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || pv_die 'Usage: volume.sh start|open|stop|status|verify [CONFIG]'
action=$1
case "$action" in start|open|stop|status|verify) ;; *) pv_die 'Unknown operation.' ;; esac
pv_load "${2:-/etc/protected-volume/volume.conf}"
pv_lock
pv_traps
pv_read_identity
pv_image_check
pv_find_loop

case "$action" in
    start|open)
        if pv_is_mounted; then
            pv_mount_check || pv_die 'Mountpoint contains a different filesystem or mapping.'
            keep_resources=yes
            pv_error 'Verified volume is already mounted; no new credential retrieval performed.'
            exit 0
        fi
        if pv_mapping_exists; then pv_mapping_check || pv_die 'Existing mapping belongs to different storage.';
        elif [ -e "$mapper" ] || [ -L "$mapper" ]; then pv_die 'Mapper node exists without a verifiable LUKS mapping.'; fi
        pv_mountpoint_prepare
        pv_attach
        pv_unlock || exit "$?"
        if [ "$action" = start ]; then
            pv_other_mounts && pv_die 'Volume is mounted elsewhere; refusing a second mount.'
            new_mount=yes
            mount -t ext4 -o nodev,nosuid "$mapper" "$MOUNTPOINT" || pv_die 'Mount failed.'
            pv_mount_check || pv_die 'Mounted-volume verification failed.'
        fi
        keep_resources=yes
        pv_error "$action completed successfully."
        ;;
    stop)
        if pv_is_mounted; then
            pv_mount_check || pv_die 'Refusing to unmount unrelated storage.'
            pv_other_mounts && pv_die 'Additional mounts exist; unmount them first.'
            umount "$MOUNTPOINT" || pv_die 'Volume is busy; stop workloads first. No forced unmount performed.'
            chmod 000 "$MOUNTPOINT" || pv_die 'Cannot protect underlying mountpoint.'
        fi
        if pv_mapping_exists; then
            pv_mapping_check || pv_die 'Refusing to close an unrelated mapping.'
            pv_other_mounts && pv_die 'Volume is still mounted elsewhere.'
            cryptsetup close "$MAPPING" >/dev/null 2>&1 || pv_die 'Mapping is still in use; not detached.'
        elif [ -e "$mapper" ] || [ -L "$mapper" ]; then
            pv_die 'Cannot verify existing mapper node; resources retained.'
        fi
        if [ -n "$loop" ]; then losetup -d "$loop" || pv_die 'Loop detach failed.'; fi
        keep_resources=yes
        pv_error 'Volume is closed and detached.'
        ;;
    verify)
        pv_is_mounted && pv_mount_check || exit 1
        keep_resources=yes
        ;;
    status)
        keep_resources=yes
        if pv_is_mounted; then pv_mount_check || pv_die 'Foreign/inconsistent mount.'; printf 'mounted\n';
        elif pv_mapping_exists; then pv_mapping_check && pv_filesystem_check || pv_die 'Foreign/inconsistent mapping.'; printf 'unlocked\n'; exit 1;
        elif [ -e "$mapper" ] || [ -L "$mapper" ]; then pv_die 'Unverifiable mapper node exists.';
        elif [ -n "$loop" ]; then printf 'attached\n'; exit 1;
        else printf 'closed\n'; exit 1; fi
        ;;
esac
