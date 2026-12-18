#!/bin/sh
# Shared renderer used by the installer and unit-file validation tests.
set -eu
umask 077
[ "$#" -eq 3 ] || exit 2
case "$0" in */*) source_dir=${0%/*}; source_dir=${source_dir:-/} ;; *) source_dir=. ;; esac
source_dir=$(CDPATH= cd -P "$source_dir" && pwd)
. "$source_dir/volume-lib.sh"
module_dir=$3
pv_load "$1"
output=$2
pv_path "$module_dir"; pv_path "$output"
[ -d "$output" ] && [ ! -L "$output" ] && [ "$(stat -c '%u:%a' "$output")" = 0:700 ] &&
    [ -z "$(find "$output" -mindepth 1 -maxdepth 1 -print -quit)" ] || pv_die 'Unit output must be an empty root-owned mode-700 directory.'
mount_unit=$(systemd-escape --path --suffix=mount "$MOUNTPOINT")
device_unit=$(systemd-escape --path --suffix=device "/dev/mapper/$MAPPING")
mkdir -m700 "$output/$device_unit.d"
cat > "$output/$device_unit.d/protected-volume.conf" <<'EOF'
[Unit]
# The key service can be offline longer than systemd's normal device timeout.
JobTimeoutSec=infinity
JobRunningTimeoutSec=infinity
EOF
cat > "$output/protected-volume.service" <<EOF
[Unit]
Description=Unlock the protected file-backed data volume
Wants=network-online.target
After=network-online.target
RequiresMountsFor=${IMAGE_FILE%/*} $config_dir
PartOf=protected-volume.target
StopWhenUnneeded=yes

[Service]
Type=oneshot
RemainAfterExit=yes
UMask=0077
ExecStart=/bin/sh $module_dir/volume.sh open $config
ExecStop=/bin/sh $module_dir/volume.sh stop $config
TimeoutStartSec=infinity
TimeoutStopSec=300
KillMode=control-group
EOF
cat > "$output/$mount_unit" <<EOF
[Unit]
Description=Mount the unlocked protected data filesystem
DefaultDependencies=no
Requires=protected-volume.service
After=protected-volume.service
Before=umount.target
Conflicts=umount.target
PartOf=protected-volume.target

[Mount]
What=/dev/mapper/$MAPPING
Where=$MOUNTPOINT
Type=ext4
Options=nodev,nosuid
TimeoutSec=60
EOF
cat > "$output/protected-volume.target" <<EOF
[Unit]
Description=Protected data volume and its dependent workloads
Requires=$mount_unit
After=$mount_unit
EOF
cat > "$output/protected-volume.timer" <<'EOF'
[Unit]
Description=Start protected storage independently of normal boot completion

[Timer]
OnBootSec=15s
Unit=protected-volume.target
RemainAfterElapse=yes

[Install]
WantedBy=timers.target
EOF
