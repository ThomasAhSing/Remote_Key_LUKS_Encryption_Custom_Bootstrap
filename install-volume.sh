#!/bin/sh
# Explicit deployment inside the Debian VM/device. Does not create/format storage
# or enable/start services. Re-run 'services' after changing mounted paths/names.
set +x
set +v
set -eu
umask 077
LC_ALL=C
export LC_ALL
[ "$(id -u)" = 0 ] || { printf 'Use sudo sh install-volume.sh install|services|gate SERVICE\n' >&2; exit 2; }
case "$0" in */*) source_dir=${0%/*}; source_dir=${source_dir:-/} ;; *) source_dir=. ;; esac
source_dir=$(CDPATH= cd -P "$source_dir" && pwd)
installed=/usr/local/lib/protected-volume
configuration=/etc/protected-volume/volume.conf
action=${1:-install}
case "$action" in install|services) [ "$#" -le 1 ] ;; gate) [ "$#" -eq 2 ] ;; *) false ;; esac || exit 2
for unit in protected-volume.timer protected-volume.target protected-volume.service; do
    state=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null || :)
    case "$state" in active|activating|deactivating)
        printf 'Stop protected-volume.timer and protected-volume.target before installing/changing units.\n' >&2; exit 2 ;;
    esac
done

if [ "$action" = install ]; then
    "$source_dir/decode_lsb_native" --help >/dev/null || { printf 'Build decode.c locally first.\n' >&2; exit 2; }
    install -d -m700 "$installed" /etc/protected-volume
    for file in bootstrap.sh read-image-name.sh fetch.sh decode.sh decode_lsb_native volume.sh volume-lib.sh setup-volume.sh render-volume-units.sh; do
        install -o root -g root -m755 "$source_dir/$file" "$installed/$file"
    done
    if [ ! -e "$configuration" ] && [ ! -L "$configuration" ]; then
        install -o root -g root -m600 "$source_dir/volume.conf.example" "$configuration"
    fi
    if [ ! -e "$installed/.env" ] && [ ! -L "$installed/.env" ]; then
        install -o root -g root -m600 "$source_dir/.env.example" "$installed/.env"
    fi
    if [ ! -e /etc/protected-volume/image-name.txt ] && [ ! -L /etc/protected-volume/image-name.txt ]; then
        install -o root -g root -m600 "$source_dir/image-name.txt.example" /etc/protected-volume/image-name.txt
    fi
    printf '%s\n' 'Installed scripts/templates; existing configuration and credentials preserved.' \
        'Configure volume.conf, installed .env and selector, then run setup-volume.sh --create.' \
        'After provisioning, run install-volume.sh services. Nothing was enabled or formatted.'
    exit 0
fi

module_dir=$installed
. "$installed/volume-lib.sh"
pv_load "$configuration"
pv_lock
pv_traps
pv_read_identity
pv_image_check
keep_resources=yes
mount_unit=$(systemd-escape --path --suffix=mount "$MOUNTPOINT")
device_unit=$(systemd-escape --path --suffix=device "/dev/mapper/$MAPPING")
unit_dir=/etc/systemd/system
work_dir=$(mktemp -d "$RUNTIME_DIR/units.XXXXXXXXXX")

if [ "$action" = gate ]; then
    service=$2
    case "$service" in *.service) ;; *) pv_die 'Specify an existing workload .service name.' ;; esac
    case "$service" in *[!A-Za-z0-9_.@:-]*|protected-volume.service) pv_die 'Invalid workload service.' ;; esac
    systemctl cat "$service" >/dev/null 2>&1 || pv_die 'Install the actual application service first.'
    workload_user=$(systemctl show -p User --value "$service")
    [ -n "$workload_user" ] && [ "$workload_user" != root ] && [ "$workload_user" != 0 ] || pv_die 'Protected workloads must use a dedicated non-root User=.'
    case "$(systemctl is-enabled "$service" 2>/dev/null || :)" in enabled|enabled-runtime)
        pv_die 'Disable the workload normal boot activation first; it will be started by protected-volume.target.' ;;
    esac
    cat > "$work_dir/gate.conf" <<EOF
[Unit]
Requires=protected-volume.service $mount_unit
After=protected-volume.service $mount_unit
BindsTo=$mount_unit
PartOf=protected-volume.target

[Service]
# '+' runs only this identity-check guard as root; the workload keeps its User=.
ExecStartPre=+/bin/sh $installed/volume.sh verify $configuration
EOF
    install -d "$unit_dir/$service.d"
    install -m644 "$work_dir/gate.conf" "$unit_dir/$service.d/protected-volume.conf"
    systemctl daemon-reload
    systemctl add-wants protected-volume.target "$service"
    printf 'Workload is gated on the verified mount; no service was started.\n'
    exit 0
fi

sh "$installed/render-volume-units.sh" "$configuration" "$work_dir" "$installed"
for unit in protected-volume.service "$mount_unit" protected-volume.target protected-volume.timer; do
    install -o root -g root -m644 "$work_dir/$unit" "$unit_dir/$unit"
done
install -d "$unit_dir/$device_unit.d"
install -m644 "$work_dir/$device_unit.d/protected-volume.conf" "$unit_dir/$device_unit.d/protected-volume.conf"
systemctl daemon-reload
systemd-analyze verify "$unit_dir/protected-volume.service" "$unit_dir/$mount_unit" \
    "$unit_dir/protected-volume.target" "$unit_dir/protected-volume.timer"
printf '%s\n' 'Units installed/verified but not enabled.' \
    'Start manually: systemctl start protected-volume.target' \
    'Automatic boot: systemctl enable --now protected-volume.timer' \
    'Stop workloads, mount and mapping: systemctl stop protected-volume.target'
