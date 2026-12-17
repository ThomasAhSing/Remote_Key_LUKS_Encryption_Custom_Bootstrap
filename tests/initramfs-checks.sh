#!/bin/sh
# Isolated integration tests. Root is needed only for chroot/mock device nodes.
# No real network interfaces, block devices, boot files or credentials are used.
set -eu
[ "$(id -u)" = 0 ] || { printf 'Run as root on a Linux test machine.\n' >&2; exit 1; }
project=$(CDPATH= cd -P "${0%/*}/.." && pwd)
test_work=$(mktemp -d /tmp/bootstrap-initramfs-check.XXXXXXXXXX)
runtime=
stop_runtime() {
    [ -n "$runtime" ] || return 0
    # timeout can leave grandchildren after a deliberately blocked boot entry.
    # Kill only processes rooted in this exact disposable chroot, never by name.
    for pass in 1 2; do
        for proc_root in /proc/[0-9]*/root; do
            [ "$(readlink "$proc_root" 2>/dev/null)" = "$runtime" ] || continue
            proc_pid=${proc_root#/proc/}; proc_pid=${proc_pid%/root}
            kill -KILL "$proc_pid" 2>/dev/null || :
        done
    done
}
test_cleanup() {
    test_status=$?
    stop_runtime
    if [ "${BOOTSTRAP_TEST_KEEP:-0}" = 1 ]; then
        printf 'Retained isolated test files: %s\n' "$test_work" >&2
    else
        rm -rf "$test_work"
    fi
    exit "$test_status"
}
trap test_cleanup 0
test_root=$test_work/buildroot
mkdir -p "$test_root/usr/bin" "$test_root/usr/sbin" "$test_root/usr/lib" "$test_root/usr/lib64" \
    "$test_root/bin" "$test_root/sbin" "$test_root/lib" "$test_root/lib64" \
    "$test_root/project/initramfs" "$test_root/dev" "$test_root/proc" "$test_root/etc" "$test_root/output/conf"
put_binary() {
    test_binary=$(command -v "$1")
    install -D -m755 "$(readlink -f "$test_binary")" "$test_root$test_binary"
    for test_library in $(ldd "$test_binary" 2>/dev/null | awk '/=> \// {print $3} /^[ \t]*\// {print $1}' | sort -u); do
        [ ! -f "$test_library" ] || install -D -m755 "$(readlink -f "$test_library")" "$test_root$test_library"
    done
}
# Bash is only for the host's ldd build helper, not the packaged runtime scripts.
for tool in dash bash curl jq stat mktemp mv rm rmdir od tail tr id blkid chmod install mkdir \
    cp ln readlink realpath ldd env sed awk grep find head cat uname sleep wc; do put_binary "$tool"; done
ln -s /usr/bin/dash "$test_root/bin/sh"
ln -s /usr/bin/bash "$test_root/bin/bash"
cd "$test_work"
if command -v busybox >/dev/null 2>&1; then test_bb=$(command -v busybox); else
    apt download busybox > package.log 2>&1 || { cat package.log >&2; exit 1; }
    for package in ./*.deb; do dpkg-deb -x "$package" bb; done
    test_bb=$(find "$test_work/bb" -type f -name busybox -executable | head -n1)
fi
install -m755 "$test_bb" "$test_root/bin/busybox"
for test_library in $(ldd "$test_bb" 2>/dev/null | awk '/=> \// {print $3} /^[ \t]*\// {print $1}'); do
    [ ! -f "$test_library" ] || install -D -m755 "$(readlink -f "$test_library")" "$test_root$test_library"
done
for script in "$project"/initramfs/*.sh "$project"/initramfs/hooks/* "$project"/initramfs/scripts/init-premount/*; do
    dash -n "$script"
    "$test_bb" ash -n "$script"
done
mkdir -p "$test_root/usr/share/initramfs-tools" "$test_root/etc/initramfs-tools"
if [ -n "${INITRAMFS_HOOK_FUNCTIONS:-}" ]; then
    cp "$INITRAMFS_HOOK_FUNCTIONS" "$test_root/usr/share/initramfs-tools/hook-functions"
else
    curl -fsSL -o core.deb https://deb.debian.org/debian/pool/main/i/initramfs-tools/initramfs-tools-core_0.148.4_all.deb
    dpkg-deb -x core.deb debian
    cp debian/usr/share/initramfs-tools/hook-functions "$test_root/usr/share/initramfs-tools/"
fi
printf '13\n' > "$test_root/etc/debian_version"
for script in bootstrap.sh fetch.sh decode.sh .env.example; do cp "$project/$script" "$test_root/project/$script"; done
cp -r "$project/initramfs/." "$test_root/project/initramfs/"
cc -std=c99 -Os -Wall -Wextra -Werror -static -o "$test_root/project/decode_lsb_native" "$project/decode.c" -lpng -lz -lm
# A regular null sink avoids WSL device-cgroup restrictions on new character nodes.
: > "$test_root/dev/null"
chmod 666 "$test_root/dev/null"
mknod "$test_root/dev/testdisk" b 7 255
chroot "$test_root" /bin/sh /project/initramfs/install.sh > install.out
printf '\n# preserve-me\n' >> "$test_root/etc/bootstrap-remote/bootstrap.conf"
chroot "$test_root" /bin/sh /project/initramfs/install.sh >> install.out
grep -q preserve-me "$test_root/etc/bootstrap-remote/bootstrap.conf"
chroot "$test_root" /usr/bin/env DESTDIR=/output verbose=n version=test CONFDIR=/etc/initramfs-tools __MODULES_TO_ADD=/modules.list \
    /bin/sh /etc/initramfs-tools/hooks/bootstrap-remote
[ ! -e "$test_root/output/conf/bootstrap-remote.enabled" ]
[ ! -e "$test_root/output/lib/bootstrap/.env" ]
cat > "$test_root/etc/bootstrap-remote/bootstrap.conf" <<'CFG'
BOOTSTRAP_ENABLED='yes'
BOOTSTRAP_ROOT_UUID='11111111-2222-3333-4444-555555555555'
BOOTSTRAP_MAPPING='cryptroot'
BOOTSTRAP_IMAGE_FILENAME='dummy.png'
BOOTSTRAP_RETRY_DELAY='1'
BOOTSTRAP_NET_INTERFACE='auto'
BOOTSTRAP_NET_MAC='02:00:00:00:00:01'
BOOTSTRAP_DHCP_TIMEOUT='3'
BOOTSTRAP_NET_MODULES='virtio_net'
CFG
chmod 600 "$test_root/etc/bootstrap-remote/bootstrap.conf"
cat > "$test_root/usr/lib/bootstrap-remote/.env" <<'ENV'
DROPBOX_APP_KEY='dummy-app-key'
DROPBOX_APP_SECRET='dummy-app-secret'
DROPBOX_REFRESH_TOKEN='dummy-refresh-token'
ENV
chmod 600 "$test_root/usr/lib/bootstrap-remote/.env"
printf 'cryptroot UUID=11111111-2222-3333-4444-555555555555 none luks\n' > "$test_root/etc/crypttab"
for tool in findmnt lsblk blkid cryptsetup modprobe modinfo; do
    case "$tool" in
        findmnt) response="printf '/dev/testroot\\n'" ;;
        lsblk) response="printf '11111111-2222-3333-4444-555555555555\\n'" ;;
        blkid) response="printf '/dev/testdisk\\n'" ;;
        cryptsetup) response='[ "$1" = isLuks ]' ;;
        modprobe|modinfo) response='exit 0' ;;
    esac
    case "$tool" in blkid|cryptsetup|modprobe|modinfo) tool_dir=usr/sbin ;; *) tool_dir=usr/bin ;; esac
    printf '#!/bin/sh\n%s\n' "$response" > "$test_root/$tool_dir/$tool"
    chmod +x "$test_root/$tool_dir/$tool"
done
mkdir -p "$test_root/etc/ssl/certs" "$test_root/lib/modules/test/kernel"
cp /etc/ssl/certs/ca-certificates.crt "$test_root/etc/ssl/certs/"
for pair in bin:usr/bin sbin:usr/sbin lib:usr/lib lib64:usr/lib64; do
    mkdir -p "$test_root/output/${pair#*:}"
    ln -s "${pair#*:}" "$test_root/output/${pair%%:*}"
done
if ! chroot "$test_root" /usr/bin/env DESTDIR=/output verbose=n version=test CONFDIR=/etc/initramfs-tools __MODULES_TO_ADD=/modules.list \
    /bin/sh /etc/initramfs-tools/hooks/bootstrap-remote > build.out 2> build.err; then
    cat build.out build.err >&2; exit 1
fi
runtime=$test_root/output
[ -f "$runtime/conf/bootstrap-remote.enabled" ]
[ "$(stat -c %a "$runtime/lib/bootstrap/.env")" = 600 ]
chroot "$runtime" /bin/sh -c 'curl --version; jq --version; /lib/bootstrap/decode_lsb_native --help' > closure.out
cp "$test_root/usr/bin/lsblk" good-lsblk
printf '#!/bin/sh\nprintf "wrong-root-uuid\\n"\n' > "$test_root/usr/bin/lsblk"
mkdir "$test_root/reject-output"
if chroot "$test_root" /usr/bin/env DESTDIR=/reject-output verbose=n version=test CONFDIR=/etc/initramfs-tools __MODULES_TO_ADD=/modules.list \
    /bin/sh /etc/initramfs-tools/hooks/bootstrap-remote > reject.out 2> reject.err; then exit 1; fi
[ ! -e "$test_root/reject-output/conf/bootstrap-remote.enabled" ]
grep -q 'not an ancestor' reject.err
cp good-lsblk "$test_root/usr/bin/lsblk"
printf 'PASS: ash/dash syntax, isolated installer, config preservation, disabled builds omit secrets, root UUID mismatch rejected, Debian ELF dependency closure\n'

# Runtime networking and full boot wrapper, with explicit mocks for all network
# and block operations. No fake device is ever opened by the kernel.
mkdir -p "$runtime/dev/mapper" "$runtime/run" "$runtime/proc" "$runtime/sys/class/net/eth0" "$runtime/scripts/init-premount"
: > "$runtime/dev/null"; chmod 666 "$runtime/dev/null"
mknod "$runtime/dev/testdisk" b 7 255
printf 'tmpfs /run tmpfs rw 0 0\n' > "$runtime/proc/mounts"
printf '02:00:00:00:00:01\n' > "$runtime/sys/class/net/eth0/address"
cp "$project/initramfs/scripts/init-premount/bootstrap-remote" "$runtime/scripts/init-premount/"
mv "$runtime/bin/busybox" "$runtime/bin/busybox.real"
cat > "$runtime/bin/busybox" <<'BB'
#!/bin/sh
action=$1; shift
case "$action" in
 ip|ifconfig|route) exit 0 ;;
 timeout) shift 3; exec "$@" ;;
 udhcpc)
  [ ! -f /run/network-fail ] || exit 1
  interface=eth0 ip=10.0.2.15 subnet=255.255.255.0 router=10.0.2.2 dns=10.0.2.3
  if [ -f /run/invalid-dns ]; then dns='10.0.2.3;bad'; fi
  export interface ip subnet router dns
  /bin/sh /lib/bootstrap/bootstrap-dhcp.sh deconfig || exit 1
  exec /bin/sh /lib/bootstrap/bootstrap-dhcp.sh bound ;;
 *) exec /bin/busybox.real "$action" "$@" ;;
esac
BB
chmod +x "$runtime/bin/busybox"
cat > "$runtime/usr/sbin/cryptsetup" <<'CRYPTO'
#!/bin/sh
printf 'mock command: %s\n' "$1" >> /run/crypto-events
case "$1" in
 isLuks) exit 0 ;;
 status) [ -b /dev/mapper/cryptroot ] ;;
 open)
  printf 'open\n' >> /run/open-calls
  shift
  while [ "$#" -gt 0 ]; do case "$1" in --key-file) key=$2; shift ;; esac; shift; done
  /bin/busybox.real cmp "$key" /expected-key >/dev/null 2>&1 || exit 2
  /bin/busybox.real mknod /dev/mapper/cryptroot b 7 255
  result=$?
  printf 'mock mknod result: %s\n' "$result" >> /run/crypto-events
  exit "$result" ;;
 *) exit 1 ;;
esac
CRYPTO
chmod +x "$runtime/usr/sbin/cryptsetup"
cat > encode.c <<'C'
#include <png.h>
#include <stdio.h>
int main(int n,char **a) {
 unsigned char pixels[513]; unsigned int i; png_bytep row=pixels;
 FILE *f; png_structp p; png_infop info;
 if(n!=3)return 1;
 f=fopen(a[1],"wb");p=png_create_write_struct(PNG_LIBPNG_VER_STRING,0,0,0);info=png_create_info_struct(p);
 if(!f||!p||!info)return 1;if(setjmp(png_jmpbuf(p)))return 1;
 for(i=0;i<513;i++)pixels[i]=(unsigned char)(128u|(((unsigned int)a[2][0]>>(7u-i%8u))&1u));
 png_init_io(p,f);png_set_IHDR(p,info,171,1,8,PNG_COLOR_TYPE_RGB,0,0,0);png_set_rows(p,info,&row);
 png_write_png(p,info,0,0);png_destroy_write_struct(&p,&info);fclose(f);return 0;
}
C
cc -o encode encode.c -lpng
./encode "$runtime/good.png" a
./encode "$runtime/wrong.png" b
printf '%064d' 0 | tr 0 a > "$runtime/expected-key"
cat > "$runtime/usr/bin/curl" <<'CURL'
#!/bin/sh
while [ "$#" -gt 0 ]; do
 case "$1" in --url) url=$2; shift ;; --output) output=$2; shift ;; esac
 shift
done
if [ "$url" = https://api.dropboxapi.com/oauth2/token ]; then
 printf '%s' '{"access_token":"dummy-access-token","token_type":"bearer"}' > "$output"
else
 if [ -f /run/recover ] && [ ! -f /run/fetched-once ]; then fixture=/wrong.png; else fixture=/good.png; fi
 : > /run/fetched-once
 /bin/busybox.real cp "$fixture" "$output"
fi
printf 200
CURL
chmod +x "$runtime/usr/bin/curl"
chroot "$runtime" /bin/sh /lib/bootstrap/bootstrap-network.sh
grep -q '^nameserver 10.0.2.3$' "$runtime/etc/resolv.conf"
: > "$runtime/run/invalid-dns"
if chroot "$runtime" /bin/sh /lib/bootstrap/bootstrap-network.sh >/dev/null 2>&1; then exit 1; fi
[ ! -e "$runtime/run/bootstrap-network/ready" ]
rm "$runtime/run/invalid-dns"
printf 'PASS: network selection, DHCP address/DNS install, malicious DNS data rejection\n'
for engine in dash ash; do
    if [ "$engine" = ash ]; then
        rm "$runtime/bin/sh"
        ln -s busybox.real "$runtime/bin/sh"
    fi
    : > "$runtime/run/recover"
    rm -f "$runtime/run/fetched-once" "$runtime/dev/mapper/cryptroot"
    if ! timeout -s KILL 15 chroot "$runtime" /bin/sh /scripts/init-premount/bootstrap-remote > boot.out 2> boot.err; then
        cat boot.err >&2
        [ ! -f "$runtime/run/crypto-events" ] || cat "$runtime/run/crypto-events" >&2
        # Fixture credentials are always dummy; expose the module's error stage.
        chroot "$runtime" /usr/bin/env TMPDIR=/run /bin/sh /lib/bootstrap/fetch.sh dummy.png > fetch-diagnostic.out 2> fetch-diagnostic.err || :
        cat fetch-diagnostic.err >&2
        exit 1
    fi
    [ -b "$runtime/dev/mapper/cryptroot" ]
    [ ! -s boot.out ]
    grep -q 'Root unlocked' boot.err
    if grep -E 'aaaaaaaaaaaaaaaa|dummy-(access-token|app-secret|refresh-token)' boot.err; then exit 1; fi
    [ -z "$(ls -A "$runtime/run/bootstrap-private")" ]
    rm "$runtime/dev/mapper/cryptroot"
    : > "$runtime/run/network-fail"
    if timeout -s KILL 3 chroot "$runtime" /bin/sh /scripts/init-premount/bootstrap-remote > boot.out 2> boot.err; then exit 1; fi
    stop_runtime
    [ ! -b "$runtime/dev/mapper/cryptroot" ]
    ! grep -q 'Root unlocked' boot.err
    rm "$runtime/run/network-fail"
    # This simulation used SIGKILL; it cannot run shell cleanup traps. A real
    # reboot gets a fresh tmpfs, so reset the simulated RAM workspace as well.
    rm -rf "$runtime/run/bootstrap-private"
    printf 'PASS %s: boot entry -> real controller/fetch/decode -> mocked unlock, wrong-image retry recovery, no credential output, cleanup; network outage blocks startup\n' "$engine"
done
# Configuration errors must block, not return to cryptroot/password fallback.
chmod 644 "$runtime/etc/bootstrap-remote/bootstrap.conf"
rm -f "$runtime/run/open-calls"
if timeout -s KILL 2 chroot "$runtime" /bin/sh /scripts/init-premount/bootstrap-remote > blocked.out 2> blocked.err; then exit 1; fi
stop_runtime
[ ! -b "$runtime/dev/mapper/cryptroot" ]
[ ! -f "$runtime/run/open-calls" ]
grep -q 'Boot is blocked' blocked.err
chmod 600 "$runtime/etc/bootstrap-remote/bootstrap.conf"
mv "$runtime/conf/bootstrap-remote.enabled" "$runtime/conf/disabled"
chroot "$runtime" /bin/sh /scripts/init-premount/bootstrap-remote > disabled.out 2> disabled.err
[ ! -s disabled.out ] && [ ! -s disabled.err ]
printf 'PASS: invalid configuration blocks startup before crypto; disabled entry leaves normal Debian startup alone\n'
