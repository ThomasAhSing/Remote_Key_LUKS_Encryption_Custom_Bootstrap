#!/bin/sh
# Install integration files inside the Debian test VM; never repartition disks.
set +x
set -eu
umask 077
PATH=/usr/sbin:/sbin:/usr/bin:/bin
export PATH
[ "$(id -u)" = 0 ] || { printf 'Run this installer as root inside the Debian VM.\n' >&2; exit 1; }
[ "$#" -eq 0 ] || { printf 'Usage: sudo sh initramfs/install.sh\n' >&2; exit 2; }
source_dir=$(CDPATH= cd -P "${0%/*}" && pwd)
project_dir=$(CDPATH= cd -P "$source_dir/.." && pwd)
[ -f /etc/debian_version ] && [ -r /usr/share/initramfs-tools/hook-functions ] || {
    printf 'Debian with initramfs-tools is required.\n' >&2; exit 1;
}
# Match the binary to the VM now; never deploy a WSL x86 binary to ARM64.
"$project_dir/decode_lsb_native" --help >/dev/null || {
    printf 'Build decode.c for this VM before installing.\n' >&2; exit 1;
}
install -d -m 700 /usr/lib/bootstrap-remote /etc/bootstrap-remote
for script in bootstrap.sh fetch.sh decode.sh decode_lsb_native; do
    install -m 755 "$project_dir/$script" "/usr/lib/bootstrap-remote/$script"
done
for script in initramfs-lib.sh bootstrap-network.sh bootstrap-dhcp.sh bootstrap-boot.sh; do
    install -m 755 "$source_dir/$script" "/usr/lib/bootstrap-remote/$script"
done
# Preserve previously provisioned settings/secrets; never read the project .env.
if [ ! -e /etc/bootstrap-remote/bootstrap.conf ]; then
    install -m 600 "$source_dir/bootstrap.conf.example" /etc/bootstrap-remote/bootstrap.conf
fi
if [ ! -e /usr/lib/bootstrap-remote/.env ]; then
    install -m 600 "$project_dir/.env.example" /usr/lib/bootstrap-remote/.env
fi
install -d /etc/initramfs-tools/hooks /etc/initramfs-tools/scripts/init-premount
install -m 755 "$source_dir/hooks/bootstrap-remote" /etc/initramfs-tools/hooks/bootstrap-remote
install -m 755 "$source_dir/scripts/init-premount/bootstrap-remote" /etc/initramfs-tools/scripts/init-premount/bootstrap-remote
printf '%s\n' \
    'Installed, initially disabled unless configuration was already enabled.' \
    'No disks, crypttab, fstab, GRUB or initramfs images were modified.' \
    'Configure /etc/bootstrap-remote/bootstrap.conf and /usr/lib/bootstrap-remote/.env.' \
    'Read INITRAMFS_VM_SETUP.txt before running update-initramfs or rebooting.'
