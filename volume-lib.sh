#!/bin/sh
# Shared lifecycle/identity checks. Loaded by volume.sh and setup-volume.sh.
pv_error() { printf 'protected-volume: %s\n' "$1" >&2; }
pv_die() { pv_error "$1"; exit 2; }
pv_need() { command -v "$1" >/dev/null 2>&1 || pv_die "Required executable missing: $1"; }
pv_integer() { case "$1" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac; [ "${#1}" -le 9 ]; }
pv_uuid() {
    case "$1" in ????????-????-????-????-????????????) ;; *) return 1 ;; esac
    case "$1" in *[!0-9a-f-]*) return 1 ;; esac
}
pv_path() {
    case "$1" in /*) ;; *) pv_die 'Configuration paths must be absolute.' ;; esac
    case "$1" in /|*[!A-Za-z0-9_./+-]*) pv_die 'Unsafe or unsupported path characters.' ;; esac
    [ "$(realpath -m -- "$1")" = "$1" ] || pv_die 'Paths must be canonical and have no symlink components.'
}
pv_parents() {
    pv_parent=$1
    while :; do
        [ -d "$pv_parent" ] && [ ! -L "$pv_parent" ] || pv_die 'Required parent directory is missing or a symlink.'
        [ "$(stat -c %u "$pv_parent")" = 0 ] || pv_die 'Storage/configuration parents must be root-owned.'
        pv_mode=$(stat -c %a "$pv_parent") || pv_die 'Cannot inspect parent permissions.'
        # Root-owned sticky /tmp-style ancestors are safe for root-owned children.
        if [ "$((0$pv_mode & 0022))" -ne 0 ] && [ "$((0$pv_mode & 01000))" -eq 0 ]; then
            pv_die 'Storage/configuration parents must not be group/world writable.'
        fi
        [ "$pv_parent" != / ] || break
        pv_parent=${pv_parent%/*}; pv_parent=${pv_parent:-/}
    done
}
pv_private_file() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u:%a:%h' "$1")" = 0:600:1 ] ||
        pv_die 'Expected a single-link, root-owned regular file with mode 600.'
}
pv_load() {
    config=$1
    [ "$(id -u)" = 0 ] || pv_die 'Root privileges are required.'
    for pv_tool in stat realpath dirname flock mkdir chmod chown rm rmdir mktemp find \
        losetup cryptsetup blkid lsblk findmnt mountpoint mount umount awk cat; do pv_need "$pv_tool"; done
    pv_path "$config"; pv_parents "${config%/*}"; pv_private_file "$config"
    config_dir=${config%/*}
    IMAGE_FILE= IMAGE_SIZE_MIB= MOUNTPOINT= MAPPING= SELECTOR_FILE= RUNTIME_DIR=
    DATA_UID=0 DATA_GID=0 UNLOCK_RETRY_DELAY=15 UNLOCK_MAX_ATTEMPTS=0
    # This is trusted administrator configuration, not an image-name data file.
    . "$config"
    for pv_value in "$IMAGE_FILE" "$MOUNTPOINT" "$SELECTOR_FILE" "$RUNTIME_DIR"; do pv_path "$pv_value"; done
    case "$MAPPING" in ''|-*|*[!A-Za-z0-9_+-]*) pv_die 'Invalid mapping name.' ;; esac
    [ "${#MAPPING}" -le 127 ] || pv_die 'Mapping name is too long.'
    for pv_value in "$IMAGE_SIZE_MIB" "$DATA_UID" "$DATA_GID" "$UNLOCK_RETRY_DELAY" "$UNLOCK_MAX_ATTEMPTS"; do
        pv_integer "$pv_value" || pv_die 'Invalid numeric configuration.'
    done
    [ "$IMAGE_SIZE_MIB" -ge 128 ] && [ "$IMAGE_SIZE_MIB" -le 1048576 ] || pv_die 'Image size must be 128..1048576 MiB.'
    [ "$UNLOCK_RETRY_DELAY" -ge 1 ] && [ "$UNLOCK_RETRY_DELAY" -le 999999 ] &&
        [ "$UNLOCK_MAX_ATTEMPTS" -le 999999 ] || pv_die 'Invalid retry limits.'
    for pv_value in "$IMAGE_FILE" "$SELECTOR_FILE" "$RUNTIME_DIR" "$config_dir" "$module_dir"; do
        case "$pv_value/" in "$MOUNTPOINT/"*) pv_die 'Bootstrap files/configuration cannot be inside the protected mount.' ;; esac
    done
    case "$MOUNTPOINT" in /|/boot|/dev|/etc|/home|/proc|/run|/srv|/sys|/tmp|/usr|/var|/var/lib) pv_die 'Choose a dedicated mountpoint subdirectory.' ;; esac
    mapper=/dev/mapper/$MAPPING
    identity=$config_dir/volume.identity
    loop= new_loop=no new_mapping=no new_mount=no keep_resources=no work_dir= child=
    expected_luks= expected_fs= identity_tmp=
}
pv_lock() {
    pv_parents "${RUNTIME_DIR%/*}"
    if [ ! -e "$RUNTIME_DIR" ]; then mkdir -m700 "$RUNTIME_DIR" || pv_die 'Cannot create runtime directory.'; fi
    [ ! -L "$RUNTIME_DIR" ] && [ "$(stat -c '%u:%a' "$RUNTIME_DIR")" = 0:700 ] || pv_die 'Runtime directory must be root-owned mode 700.'
    [ "$(findmnt -n -T "$RUNTIME_DIR" -o FSTYPE)" = tmpfs ] || pv_die 'Runtime directory must be on tmpfs.'
    # One host-wide lock serializes all configurations managed by these scripts.
    # The stable lock inode is never unlinked during normal operations.
    lockfile=/run/protected-volume.lock
    if [ ! -e "$lockfile" ]; then (set -C; : > "$lockfile") 2>/dev/null || :; fi
    pv_private_file "$lockfile"
    exec 9>> "$lockfile"
    flock -n 9 || { pv_error 'Another volume operation is running.'; exit 75; }
}
pv_read_identity() {
    pv_private_file "$identity"
    exec 3< "$identity"
    IFS= read -r expected_luks <&3 && IFS= read -r expected_fs <&3 || pv_die 'Incomplete identity file.'
    pv_extra=
    if IFS= read -r pv_extra <&3 || [ -n "$pv_extra" ]; then pv_die 'Invalid identity file.'; fi
    exec 3<&-
    pv_uuid "$expected_luks" && pv_uuid "$expected_fs" || pv_die 'Invalid stored UUIDs.'
}
pv_image_check() {
    pv_parents "${IMAGE_FILE%/*}"; pv_private_file "$IMAGE_FILE"
    [ "$(findmnt -n -T "$IMAGE_FILE" -o FSTYPE)" = ext4 ] || pv_die 'Backing image must reside on local ext4 storage.'
    [ "$(stat -c %s "$IMAGE_FILE")" -eq "$((IMAGE_SIZE_MIB * 1024 * 1024))" ] || pv_die 'Backing image size changed.'
    cryptsetup isLuks --type luks2 "$IMAGE_FILE" >/dev/null 2>&1 || pv_die 'Backing file is not LUKS2.'
    [ "$(cryptsetup luksUUID "$IMAGE_FILE" 2>/dev/null)" = "$expected_luks" ] || pv_die 'Backing image LUKS UUID does not match its identity.'
}
pv_find_loop() {
    pv_loops=$(losetup -j "$IMAGE_FILE" -n -O NAME) || pv_die 'Cannot inspect loop associations.'
    case "$pv_loops" in '') loop=; return 0 ;; *'
'*) pv_die 'Multiple loop associations found; manual inspection required.' ;; esac
    case "$pv_loops" in /dev/loop*) pv_digits=${pv_loops#/dev/loop} ;; *) pv_die 'Unexpected loop device.' ;; esac
    case "$pv_digits" in ''|*[!0-9]*) pv_die 'Unexpected loop device.' ;; esac
    loop=$pv_loops
    [ -b "$loop" ] || pv_die 'Associated loop block node is unavailable.'
}
pv_attach() {
    pv_find_loop
    if [ -z "$loop" ]; then
        loop=$(losetup --find --show --nooverlap "$IMAGE_FILE") || pv_die 'Cannot attach backing image.'
        new_loop=yes
        pv_attached=$loop
        pv_find_loop
        [ "$loop" = "$pv_attached" ] || pv_die 'Loop association verification failed.'
    fi
}
pv_mapping_exists() { cryptsetup status "$MAPPING" >/dev/null 2>&1; }
pv_mapping_check() {
    [ -n "$loop" ] && [ -b "$mapper" ] || return 1
    pv_status=$(cryptsetup status "$MAPPING" 2>/dev/null) || return 1
    pv_type=$(printf '%s\n' "$pv_status" | awk '$1=="type:"{print $2}')
    pv_underlying=$(printf '%s\n' "$pv_status" | awk '$1=="device:"{print $2}')
    [ "$pv_type" = LUKS2 ] && [ -b "$pv_underlying" ] || return 1
    [ "$(stat -Lc '%t:%T' "$pv_underlying")" = "$(stat -Lc '%t:%T' "$loop")" ]
}
pv_filesystem_check() {
    [ "$(blkid -p -s TYPE -o value "$mapper" 2>/dev/null)" = ext4 ] &&
        [ "$(blkid -p -s UUID -o value "$mapper" 2>/dev/null)" = "$expected_fs" ]
}
pv_is_mounted() {
    if mountpoint -q -- "$MOUNTPOINT"; then return 0; else pv_mount_status=$?; fi
    [ "$pv_mount_status" = 32 ] || pv_die 'Cannot determine mountpoint state safely (util-linux mountpoint required).'
    return 1
}
pv_mount_check() {
    pv_mapping_check && pv_filesystem_check || return 1
    pv_mm=$(lsblk -dn -o MAJ:MIN "$mapper") || return 1
    [ "$(findmnt -rn -M "$MOUNTPOINT" -o MAJ:MIN)" = "$pv_mm" ] &&
        [ "$(findmnt -rn -M "$MOUNTPOINT" -o FSTYPE)" = ext4 ]
}
pv_mountpoint_prepare() {
    pv_parents "${MOUNTPOINT%/*}"
    [ -e "$MOUNTPOINT" ] || mkdir -m000 "$MOUNTPOINT" || pv_die 'Cannot create mountpoint.'
    [ -d "$MOUNTPOINT" ] && [ ! -L "$MOUNTPOINT" ] || pv_die 'Mountpoint must be a real directory.'
    pv_is_mounted && pv_die 'Mountpoint already contains a mounted filesystem.'
    [ "$(stat -c %u "$MOUNTPOINT")" = 0 ] || pv_die 'Unmounted mountpoint must be root-owned.'
    pv_entry=$(find "$MOUNTPOINT" -mindepth 1 -maxdepth 1 -print -quit) || pv_die 'Cannot inspect unmounted mountpoint.'
    [ -z "$pv_entry" ] || pv_die 'Unmounted mountpoint is not empty; refusing to hide plaintext files.'
    chmod 000 "$MOUNTPOINT" || pv_die 'Cannot protect unmounted mountpoint.'
}
pv_other_mounts() {
    pv_mm=$(lsblk -dn -o MAJ:MIN "$mapper") || pv_die 'Cannot inspect mapper mount identity.'
    pv_mounts=$(findmnt -rn -o MAJ:MIN,TARGET) || pv_die 'Cannot inspect existing mounts safely.'
    printf '%s\n' "$pv_mounts" | awk -v mm="$pv_mm" -v target="$MOUNTPOINT" '$1==mm && $2!=target {found=1} END{exit !found}'
}
pv_cleanup() {
    pv_result=$?
    trap - 0
    if [ -n "$child" ]; then kill -TERM "$child" 2>/dev/null || :; wait "$child" 2>/dev/null || :; fi
    # Erase provisioning credentials even if subsequent kernel-state checks fail.
    if [ -n "$work_dir" ]; then rm -rf "$work_dir" || pv_result=2; fi
    if [ -n "$identity_tmp" ]; then rm -f "$identity_tmp" || pv_result=2; fi
    if [ "$keep_resources" != yes ]; then
        if [ "$new_mount" = yes ] && pv_is_mounted; then
            if pv_mount_check; then umount "$MOUNTPOINT" || { pv_error 'Cleanup cannot unmount a busy filesystem; resources retained.'; pv_result=2; }; fi
        fi
        if [ "$new_mapping" = yes ] && pv_mapping_exists; then
            if pv_mapping_check; then
                cryptsetup close "$MAPPING" >/dev/null 2>&1 || { pv_error 'Cleanup cannot close mapping; resources retained.'; pv_result=2; }
            fi
        fi
        if [ "$new_loop" = yes ] && [ -n "$loop" ] && [ ! -e "$mapper" ] && ! pv_mapping_exists; then
            losetup -d "$loop" || { pv_error 'Cleanup could not detach loop.'; pv_result=2; }
        fi
    fi
    exit "$pv_result"
}
pv_traps() {
    trap pv_cleanup 0
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}
pv_unlock() {
    if pv_mapping_exists; then
        pv_mapping_check || pv_die 'Existing mapping belongs to different storage.'
    else
        # Mark possible ownership before invoking the child, so a signal after
        # open succeeds still attempts safe identity-checked cleanup.
        new_mapping=yes
        TMPDIR=$RUNTIME_DIR BOOTSTRAP_RETRY_DELAY=$UNLOCK_RETRY_DELAY BOOTSTRAP_MAX_ATTEMPTS=$UNLOCK_MAX_ATTEMPTS \
            sh "$module_dir/bootstrap.sh" unlock "$SELECTOR_FILE" "$loop" "$MAPPING" &
        child=$!
        if wait "$child"; then child=; else pv_exit=$?; child=; return "$pv_exit"; fi
        pv_mapping_check || pv_die 'New mapping verification failed.'
    fi
    pv_filesystem_check || pv_die 'Filesystem type/UUID differs from the configured volume.'
}
