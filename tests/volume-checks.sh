#!/bin/sh
# End-to-end lifecycle checks. Default mocks kernel storage; --real uses a NEW
# disposable file/loop/LUKS/filesystem only, on a normally booted Linux test VM.
# Dropbox transport is mocked in both modes; the decoder/controller are real.
set -eu
umask 077
[ "$(id -u)" = 0 ] || { printf 'Run on a test machine using sudo.\n' >&2; exit 2; }
real=no
case "${1:-}" in '') ;; --real) real=yes ;; *) exit 2 ;; esac
case "${PV_TEST_SHELL:-dash}" in dash|ash) ;; *) exit 2 ;; esac
if [ "$real" = yes ]; then
    for tool in cryptsetup losetup mount umount mkfs.ext4; do
        command -v "$tool" >/dev/null || { printf 'Real integration test requires: %s\n' "$tool" >&2; exit 2; }
    done
fi
project=$(CDPATH= cd -P "${0%/*}/.." && pwd)
test_work=$(mktemp -d /var/tmp/protected-volume-check.XXXXXXXXXX)
runtime=/dev/shm/protected-volume-check.${test_work##*.}
config=$test_work/config/volume.conf
mapper=volume_check_${test_work##*.}
module=$test_work/modules
test_loop_node= created_mapper_dir=no holder=
cleanup() {
    code=$?
    trap - 0
    if [ "$code" -ne 0 ] && [ -f "$test_work/err" ]; then tail -n 20 "$test_work/err" >&2; fi
    if [ -n "$holder" ]; then kill "$holder" 2>/dev/null || :; wait "$holder" 2>/dev/null || :; fi
    if [ -f "$test_work/config/volume.identity" ]; then
        /bin/sh "$module/volume.sh" stop "$config" >/dev/null 2>&1 || {
            printf 'Test storage could not be closed. Retained: %s\n' "$test_work" >&2
            exit 1
        }
    fi
    if [ -f "$test_work/storage/data.luks" ] && [ -n "$(losetup -j "$test_work/storage/data.luks" -n -O NAME 2>/dev/null)" ]; then
        printf 'Test image still attached; retained for inspection: %s\n' "$test_work" >&2
        exit 1
    fi
    [ -z "$test_loop_node" ] || rm -f "$test_loop_node"
    [ "$created_mapper_dir" = no ] || rmdir /dev/mapper 2>/dev/null || :
    rm -rf "$test_work" "$runtime"
    exit "$code"
}
trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$module" "$test_work/config" "$test_work/storage" "$test_work/tools"
if command -v busybox >/dev/null 2>&1; then bb=$(command -v busybox); else
    # Match the controller suite: unpack a test-only BusyBox when not installed.
    (cd "$test_work"; apt download busybox > download.log 2>&1) || { cat "$test_work/download.log" >&2; exit 2; }
    for package in "$test_work/"*.deb; do dpkg-deb -x "$package" "$test_work/packages"; done
    bb=$(find "$test_work/packages" -type f -name busybox -executable | head -n1)
    [ -n "$bb" ] || exit 2
fi
for file in bootstrap.sh read-image-name.sh fetch.sh decode.sh volume.sh volume-lib.sh setup-volume.sh render-volume-units.sh; do
    cp "$project/$file" "$module/$file"
done
cc -std=c99 -Os -Wall -Wextra -Werror -o "$module/decode_lsb_native" "$project/decode.c" -lpng -lz -lm
cat > "$module/.env" <<'ENV'
DROPBOX_APP_KEY='dummy-key'
DROPBOX_APP_SECRET='dummy-secret'
DROPBOX_REFRESH_TOKEN='dummy-refresh'
ENV
chmod 600 "$module/.env"
cat > "$config" <<EOF
IMAGE_FILE='$test_work/storage/data.luks'
IMAGE_SIZE_MIB='128'
MOUNTPOINT='$test_work/mounted'
MAPPING='$mapper'
SELECTOR_FILE='$test_work/config/image-name.txt'
RUNTIME_DIR='$runtime'
DATA_UID='0'
DATA_GID='0'
UNLOCK_RETRY_DELAY='1'
UNLOCK_MAX_ATTEMPTS='2'
EOF
chmod 600 "$config"
printf 'good.png\n' > "$test_work/config/image-name.txt"
cat > "$test_work/encode.c" <<'C'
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
cc -o "$test_work/encode" "$test_work/encode.c" -lpng
"$test_work/encode" "$test_work/good.png" a
"$test_work/encode" "$test_work/wrong.png" b
printf '%064d' 0 | tr 0 a > "$test_work/key"
export PVTEST="$test_work" PVTEST_MAPPER="/dev/mapper/$mapper" PVTEST_RUNTIME="$runtime"
export PVTEST_FINDMNT=$(command -v findmnt)
cat > "$test_work/tools/curl" <<'CURL'
#!/bin/sh
while [ "$#" -gt 0 ]; do
 case "$1" in --url) url=$2; shift ;; --output) output=$2; shift ;; --header) header=${2#@}; shift ;; esac
 shift
done
printf 'request\n' >> "$PVTEST/requests"
if [ "$url" = https://api.dropboxapi.com/oauth2/token ]; then
 printf '%s' '{"access_token":"dummy-access","token_type":"bearer"}' > "$output"
else
 name=$(sed -n 's/^Dropbox-API-Arg: //p' "$header" | jq -r .path)
 case "$name" in /good.png) cp "$PVTEST/good.png" "$output" ;; /wrong.png) cp "$PVTEST/wrong.png" "$output" ;; *) exit 22 ;; esac
fi
printf 200
CURL
chmod +x "$test_work/tools/curl"

if [ "$real" = no ]; then
    if [ ! -d /dev/mapper ]; then mkdir /dev/mapper; created_mapper_dir=yes; fi
    test_loop_node=/dev/loop900000$$
    [ ! -e "$test_loop_node" ] && [ ! -e "$PVTEST_MAPPER" ]
    export PVTEST_LOOP="$test_loop_node"
    cat > "$test_work/tools/losetup" <<'LOOP'
#!/bin/sh
case "$1" in
 -j) [ ! -f "$PVTEST/attached" ] || printf '%s\n' "$PVTEST_LOOP" ;;
 --find) mknod "$PVTEST_LOOP" b 7 240; : > "$PVTEST/attached"; printf '%s\n' "$PVTEST_LOOP" ;;
 -d) rm -f "$PVTEST_LOOP" "$PVTEST/attached" ;;
 *) exit 99 ;;
esac
LOOP
    cat > "$test_work/tools/cryptsetup" <<'CRYPT'
#!/bin/sh
case "$1" in
 isLuks) [ -f "$PVTEST/header" ] ;;
 luksUUID) printf '11111111-2222-3333-4444-555555555555\n' ;;
 luksFormat) : > "$PVTEST/header" ;;
 status)
  [ -b "$PVTEST_MAPPER" ] || exit 1
  printf 'type: LUKS2\ndevice: %s\n' "$PVTEST_LOOP" ;;
 open)
  shift
  while [ "$#" -gt 0 ]; do case "$1" in --key-file) key=$2; shift ;; esac; shift; done
  cmp "$key" "$PVTEST/key" >/dev/null 2>&1 || exit 2
  mknod "$PVTEST_MAPPER" b 253 241 ;;
 close) [ ! -f "$PVTEST/is-mounted" ] || exit 1; rm -f "$PVTEST_MAPPER" ;;
 *) exit 99 ;;
esac
CRYPT
    cat > "$test_work/tools/blkid" <<'BLKID'
#!/bin/sh
case "$*" in *'-s TYPE'*) printf 'ext4\n' ;; *) printf 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n' ;; esac
BLKID
    cat > "$test_work/tools/lsblk" <<'LSBLK'
#!/bin/sh
printf '253:241\n'
LSBLK
    cat > "$test_work/tools/findmnt" <<'FINDMNT'
#!/bin/sh
case "$*" in
 *' -T '*)
  case "$*" in *"$PVTEST_RUNTIME"*) printf 'tmpfs\n' ;; *) printf 'ext4\n' ;; esac ;;
 *' -M '*)
  [ -f "$PVTEST/is-mounted" ] || exit 1
  case "$*" in *MAJ:MIN*) printf '253:241\n' ;; *FSTYPE*) printf 'ext4\n' ;; *) printf 'mounted\n' ;; esac ;;
 *)
  if [ -f "$PVTEST/is-mounted" ]; then printf '253:241 %s/mounted\n' "$PVTEST";
  else printf '8:1 /\n'; fi ;;
esac
FINDMNT
    cat > "$test_work/tools/mount" <<'MOUNT'
#!/bin/sh
: > "$PVTEST/is-mounted"
MOUNT
    cat > "$test_work/tools/mountpoint" <<'MOUNTPOINT'
#!/bin/sh
[ -f "$PVTEST/is-mounted" ] && exit 0
exit 32
MOUNTPOINT
    cat > "$test_work/tools/umount" <<'UMOUNT'
#!/bin/sh
[ ! -f "$PVTEST/busy" ] || exit 1
rm -f "$PVTEST/is-mounted"
UMOUNT
    cat > "$test_work/tools/mkfs.ext4" <<'MKFS'
#!/bin/sh
printf 'mkfs\n' >> "$PVTEST/mkfs-calls"
MKFS
    chmod +x "$test_work/tools/"*
else
    [ "$(findmnt -n -T "$test_work" -o FSTYPE)" = ext4 ] || { printf '%s\n' '--real needs a local ext4 test directory under /var/tmp.' >&2; exit 2; }
fi
if [ "${PV_TEST_SHELL:-dash}" = ash ]; then
    printf '#!/bin/sh\nexec %s ash "$@"\n' "$bb" > "$test_work/tools/sh"
    chmod +x "$test_work/tools/sh"
fi
export PATH="$test_work/tools:$PATH"
for file in "$module"/*.sh "$project/install-volume.sh"; do
    dash -n "$file"
    "$bb" ash -n "$file"
done

# Selector outage must not allocate an image or leave a provisioning key.
mv "$test_work/config/image-name.txt" "$test_work/saved-selector"
if sh "$module/setup-volume.sh" --create "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
[ ! -e "$test_work/storage/data.luks" ] && [ ! -e "$test_work/config/volume.identity" ]
mv "$test_work/saved-selector" "$test_work/config/image-name.txt"
sh "$module/setup-volume.sh" --create "$config" > "$test_work/out" 2> "$test_work/err"
[ -f "$test_work/config/volume.identity" ] && [ ! -s "$test_work/out" ]
if sh "$module/setup-volume.sh" --create "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
if [ "$real" = no ]; then [ "$(wc -l < "$test_work/mkfs-calls")" -eq 1 ]; fi
sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"
[ "$(sh "$module/volume.sh" status "$config")" = mounted ]
sh "$module/volume.sh" verify "$config"
requests=$(wc -l < "$test_work/requests")
sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"
[ "$(wc -l < "$test_work/requests")" = "$requests" ]
if [ "$real" = yes ]; then
    printf 'persistent test data\n' > "$test_work/mounted/persistence.txt"
    (cd "$test_work/mounted"; sleep 60) & holder=$!
else : > "$test_work/busy"; fi
if sh "$module/volume.sh" stop "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
sh "$module/volume.sh" verify "$config"
if [ -n "$holder" ]; then kill "$holder"; wait "$holder" 2>/dev/null || :; holder=; else rm "$test_work/busy"; fi
sh "$module/volume.sh" stop "$config"
sh "$module/volume.sh" stop "$config"
if [ "$real" = no ]; then
    # Never adopt/delete a conflicting mapper when this backing file is closed.
    mknod "$PVTEST_MAPPER" b 253 241
    if sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
    [ -b "$PVTEST_MAPPER" ] && [ ! -f "$test_work/attached" ]
    if sh "$module/volume.sh" stop "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
    [ -b "$PVTEST_MAPPER" ]
    rm -f "$PVTEST_MAPPER"
fi
# The stable global lock prevents concurrent lifecycle operations.
(exec 8>> /run/protected-volume.lock; flock 8; : > "$test_work/lock-ready"; exec sleep 30) & holder=$!
while [ ! -f "$test_work/lock-ready" ]; do sleep 0.1; done
if sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; else result=$?; fi
[ "$result" -eq 75 ]
kill "$holder"; wait "$holder" 2>/dev/null || :; holder=
printf 'wrong.png\n' > "$test_work/config/image-name.txt"
if sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
[ ! -b "$PVTEST_MAPPER" ]
if [ "$real" = no ]; then [ ! -f "$test_work/attached" ]; fi
printf 'good.png\n' > "$test_work/config/image-name.txt"
sh "$module/volume.sh" start "$config"
if [ "$real" = yes ]; then grep -q '^persistent test data$' "$test_work/mounted/persistence.txt"; fi
sh "$module/volume.sh" stop "$config"
# Wrong stored identity must never be silently adopted or reformatted.
cp "$test_work/config/volume.identity" "$test_work/identity.good"
printf '99999999-2222-3333-4444-555555555555\naaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n' > "$test_work/config/volume.identity"
if sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
cp "$test_work/identity.good" "$test_work/config/volume.identity"
# Nonempty plaintext mountpoints must be rejected rather than hidden.
chmod 700 "$test_work/mounted"; : > "$test_work/mounted/plaintext"
if sh "$module/volume.sh" start "$config" > "$test_work/out" 2> "$test_work/err"; then exit 1; fi
rm "$test_work/mounted/plaintext"; chmod 000 "$test_work/mounted"
mkdir -m700 "$test_work/units"
sh "$module/render-volume-units.sh" "$config" "$test_work/units" "$module"
systemd-analyze verify "$test_work/units/"*.service "$test_work/units/"*.mount \
    "$test_work/units/"*.target "$test_work/units/"*.timer > "$test_work/unit.out" 2>&1 || { cat "$test_work/unit.out" >&2; exit 1; }
grep -q '^JobRunningTimeoutSec=infinity$' "$test_work/units/"*.device.d/protected-volume.conf
if grep -E 'aaaaaaaaaaaaaaaa|dummy-(secret|refresh|access)' "$test_work/err"; then exit 1; fi
printf 'PASS (%s, %s): provision, overwrite refusal, start/idempotence, busy-stop/conflict refusal, wrong-key cleanup, reopen, UUID/plaintext conflicts, systemd unit validation\n' "$real" "${PV_TEST_SHELL:-dash}"
