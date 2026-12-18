#!/bin/sh
# EXPLICIT one-time provisioning of a NEW file-backed volume. Never run at boot.
set +x
set +v
set -u
LC_ALL=C
export LC_ALL
umask 077
case "$0" in */*) module_dir=${0%/*}; module_dir=${module_dir:-/} ;; *) module_dir=. ;; esac
module_dir=$(CDPATH= cd -P "$module_dir" && pwd) || exit 2
. "$module_dir/volume-lib.sh"
[ "$#" -ge 1 ] && [ "$#" -le 2 ] && [ "$1" = --create ] ||
    pv_die 'Usage: setup-volume.sh --create [CONFIG]. Creates NEW storage only.'
pv_load "${2:-/etc/protected-volume/volume.conf}"
for tool in fallocate mkfs.ext4 sync wc mv; do pv_need "$tool"; done
pv_lock
pv_traps
[ ! -e "$IMAGE_FILE" ] && [ ! -L "$IMAGE_FILE" ] || pv_die 'Backing path already exists; provisioning NEVER overwrites it.'
[ ! -e "$identity" ] && [ ! -L "$identity" ] || pv_die 'Volume identity already exists; refusing to reprovision.'
! pv_mapping_exists && [ ! -e "$mapper" ] || pv_die 'Mapping name is already in use.'
mkdir -p -m700 "${IMAGE_FILE%/*}" || pv_die 'Cannot create image directory.'
pv_parents "${IMAGE_FILE%/*}"
[ "$(findmnt -n -T "${IMAGE_FILE%/*}" -o FSTYPE)" = ext4 ] || pv_die 'Initial deployment supports a local ext4 backing filesystem.'
pv_mountpoint_prepare
work_dir=$(mktemp -d "$RUNTIME_DIR/setup.XXXXXXXXXX") || pv_die 'Cannot create private provisioning workspace.'
: > "$work_dir/key" || pv_die 'Cannot create provisioning credential file.'
TMPDIR=$RUNTIME_DIR BOOTSTRAP_RETRY_DELAY=$UNLOCK_RETRY_DELAY BOOTSTRAP_MAX_ATTEMPTS=$UNLOCK_MAX_ATTEMPTS \
    sh "$module_dir/bootstrap.sh" prepare-key "$SELECTOR_FILE" "$work_dir/key" &
child=$!
if wait "$child"; then child=; else result=$?; child=; exit "$result"; fi
[ "$(wc -c < "$work_dir/key")" -eq 64 ] || pv_die 'Provisioning credential is incomplete.'

# Exclusive creation plus a root-controlled canonical parent prevents accidental
# overwrite. Any failed partial image is left for deliberate administrator review.
(set -C; : > "$IMAGE_FILE") || pv_die 'Exclusive backing-file creation failed.'
fallocate -l "$((IMAGE_SIZE_MIB * 1024 * 1024))" "$IMAGE_FILE" || pv_die 'Preallocation failed; partial new image retained.'
pv_attach
cryptsetup luksFormat --type luks2 --batch-mode --key-file "$work_dir/key" "$loop" >/dev/null 2>&1 || pv_die 'LUKS provisioning failed; new image retained for inspection.'
expected_luks=$(cryptsetup luksUUID "$loop") || pv_die 'Cannot read new LUKS UUID.'
pv_uuid "$expected_luks" || pv_die 'Invalid new LUKS UUID.'
new_mapping=yes
cryptsetup open --type luks2 --batch-mode --disable-external-tokens --key-file "$work_dir/key" \
    "$loop" "$MAPPING" >/dev/null 2>&1 || pv_die 'Cannot open newly created LUKS container.'
pv_mapping_check || pv_die 'New mapping identity failed.'
mkfs.ext4 -q -m 0 "$mapper" >/dev/null 2>&1 || pv_die 'Filesystem creation failed; image retained.'
expected_fs=$(blkid -p -s UUID -o value "$mapper") || pv_die 'Cannot read new filesystem UUID.'
pv_uuid "$expected_fs" || pv_die 'Invalid new filesystem UUID.'
new_mount=yes
mount -t ext4 -o nodev,nosuid "$mapper" "$MOUNTPOINT" || pv_die 'Cannot mount new filesystem.'
pv_mount_check || pv_die 'New filesystem mount identity failed.'
chown "$DATA_UID:$DATA_GID" "$MOUNTPOINT" && chmod 700 "$MOUNTPOINT" || pv_die 'Cannot set filesystem root permissions.'
umount "$MOUNTPOINT" || pv_die 'Cannot unmount new filesystem.'
new_mount=no
chmod 000 "$MOUNTPOINT" || pv_die 'Cannot protect underlying mountpoint.'
cryptsetup close "$MAPPING" >/dev/null 2>&1 || pv_die 'Cannot close new mapping.'
new_mapping=no
losetup -d "$loop" || pv_die 'Cannot detach new image.'
loop= new_loop=no
sync -f "$IMAGE_FILE" || pv_die 'Cannot synchronize new image.'
identity_tmp=$(mktemp "$config_dir/identity.XXXXXXXXXX") || pv_die 'Cannot create identity metadata.'
printf '%s\n%s\n' "$expected_luks" "$expected_fs" > "$identity_tmp" || pv_die 'Cannot write identity metadata.'
sync -f "$identity_tmp" && mv "$identity_tmp" "$identity" && sync -f "$config_dir" || pv_die 'Cannot commit identity metadata.'
identity_tmp=
keep_resources=yes
pv_error 'New volume provisioned, closed and detached. Use volume.sh start to unlock and mount it.'
