#!/bin/sh
# Dummy-only integration tests for option 2. No real device I/O/cloud credentials.
set -eu
[ "$(id -u)" = 0 ] || { printf 'Use sudo sh tests/bootstrap-checks.sh on a Linux test machine.\n' >&2; exit 1; }
project=$(CDPATH= cd -P "${0%/*}/.." && pwd)
test_work=$(mktemp -d /tmp/bootstrap-selector-test.XXXXXXXXXX)
test_devdir= test_mapper= created_mapper_dir=no
cleanup() {
    result=$?
    [ -z "$test_mapper" ] || rm -f "$test_mapper"
    if [ -n "$test_devdir" ]; then rm -f "$test_devdir/disk"; rmdir "$test_devdir"; fi
    [ "$created_mapper_dir" = no ] || rmdir /dev/mapper 2>/dev/null || :
    rm -rf "$test_work"
    exit "$result"
}
trap cleanup 0
mkdir "$test_work/tools" "$test_work/modules" "$test_work/files" "$test_work/failtools"
for script in bootstrap.sh read-image-name.sh fetch.sh decode.sh; do cp "$project/$script" "$test_work/modules/"; done
cc -std=c99 -Os -Wall -Wextra -Werror -static -o "$test_work/modules/decode_lsb_native" "$project/decode.c" -lpng -lz -lm
if command -v busybox >/dev/null 2>&1; then bb=$(command -v busybox); else
    cd "$test_work"
    apt download busybox > download.log 2>&1 || { cat download.log >&2; exit 1; }
    for package in ./*.deb; do dpkg-deb -x "$package" packages; done
    bb=$(find "$test_work/packages" -type f -name busybox -executable | head -n1)
fi
cat > "$test_work/modules/.env" <<'ENV'
DROPBOX_APP_KEY='dummy-key'
DROPBOX_APP_SECRET='dummy-secret'
DROPBOX_REFRESH_TOKEN='dummy-refresh'
ENV
chmod 600 "$test_work/modules/.env"
cd "$test_work"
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
./encode good.png a
./encode wrong.png b
printf '%064d' 0 | tr 0 a > expected-key
expected=$(sha256sum expected-key); expected=${expected%% *}
test_devdir=$(mktemp -d /dev/bootstrap-selector.XXXXXXXXXX)
mknod "$test_devdir/disk" b 7 255
mapping=bootstrap_selector_${test_devdir##*.}
if [ ! -d /dev/mapper ]; then mkdir /dev/mapper; created_mapper_dir=yes; fi
[ ! -e "/dev/mapper/$mapping" ] && [ ! -L "/dev/mapper/$mapping" ]
test_mapper=/dev/mapper/$mapping
export TEST_STATE="$test_work" TEST_MAPPER="$test_mapper" TEST_SELECTOR="$test_work/selector.txt"
cat > tools/cryptsetup <<'CRYPTO'
#!/bin/sh
case "$1" in
 status) [ -b "$TEST_MAPPER" ] ;;
 isLuks) exit 0 ;;
 open)
  printf 'open\n' >> "$TEST_STATE/open-calls"
  shift
  while [ "$#" -gt 0 ]; do case "$1" in --key-file) key=$2; shift ;; esac; shift; done
  cmp "$key" "$TEST_STATE/expected-key" >/dev/null 2>&1 || exit 2
  mknod "$TEST_MAPPER" b 7 255 ;;
 *) exit 99 ;;
esac
CRYPTO
cat > tools/curl <<'CURL'
#!/bin/sh
while [ "$#" -gt 0 ]; do
 case "$1" in --output) output=$2; shift ;; --url) url=$2; shift ;; --header) header=${2#@}; shift ;; esac
 shift
done
printf 'request\n' >> "$TEST_STATE/api-calls"
if [ "$url" = https://api.dropboxapi.com/oauth2/token ]; then
 [ "${SCENARIO:-ok}" != network ] || exit 6
 printf '%s' '{"access_token":"dummy-token","token_type":"bearer"}' > "$output"
else
 name=$(sed -n 's/^Dropbox-API-Arg: //p' "$header" | jq -r .path)
 printf '%s\n' "$name" >> "$TEST_STATE/requested-names"
 if [ "${SCENARIO:-ok}" = delete-after-fetch ]; then rm -f "$TEST_SELECTOR"; exit 28; fi
 if [ "${SCENARIO:-ok}" = badpng ]; then printf invalid > "$output"; printf 200; exit 0; fi
 case "$name" in
  /good.png) cp "$TEST_STATE/good.png" "$output" ;;
  /wrong.png) cp "$TEST_STATE/wrong.png" "$output" ;;
  *) exit 22 ;;
 esac
fi
printf 200
CURL
printf '#!/bin/sh\nexit 1\n' > failtools/head
chmod +x tools/curl tools/cryptsetup failtools/head
export PATH="$test_work/tools:$PATH" TMPDIR="$test_work/files"

for engine in dash ash; do
    if [ "$engine" = ash ]; then "$bb" --install -s "$test_work/tools"; fi
    run_selector() {
        if [ "$engine" = dash ]; then /bin/dash "$test_work/modules/read-image-name.sh" "$@";
        else "$bb" ash "$test_work/modules/read-image-name.sh" "$@"; fi
    }
    run_controller() {
        if [ "$engine" = dash ]; then /bin/dash "$test_work/modules/bootstrap.sh" "$@";
        else "$bb" ash "$test_work/modules/bootstrap.sh" "$@"; fi
    }
    expect_bad_selector() {
        if run_selector "$TEST_SELECTOR" > out 2> err; then exit 1; fi
        [ ! -s out ] && [ -s err ]
        [ -z "$(ls -A "$TMPDIR")" ]
    }
    for script in "$test_work"/modules/*.sh; do
        /bin/dash -n "$script"; "$bb" ash -n "$script"
    done
    printf 'good.png\n' > "$TEST_SELECTOR"
    [ "$(run_selector "$TEST_SELECTOR")" = good.png ]
    printf 'good.png\r\n' > "$TEST_SELECTOR"
    [ "$(run_selector "$TEST_SELECTOR")" = good.png ]
    printf 'dog with spaces.png' > "$TEST_SELECTOR"
    [ "$(run_selector "$TEST_SELECTOR")" = 'dog with spaces.png' ]
    printf '%s\n' '$(touch EXECUTED).png' > "$TEST_SELECTOR"
    [ "$(run_selector "$TEST_SELECTOR")" = '$(touch EXECUTED).png' ]
    [ ! -e EXECUTED ]
    for text in '' '../dog.png' 'https://dropbox.com/x.png' 'dog.jpg' ' dog.png' 'dog.png '; do
        printf '%s\n' "$text" > "$TEST_SELECTOR"; expect_bad_selector
    done
    printf 'good.png\n\n' > "$TEST_SELECTOR"; expect_bad_selector
    printf 'good.png\nwrong.png' > "$TEST_SELECTOR"; expect_bad_selector
    printf 'dog\000.png\n' > "$TEST_SELECTOR"; expect_bad_selector
    printf '\357\273\277good.png\n' > "$TEST_SELECTOR"; expect_bad_selector
    awk 'BEGIN {for(i=0;i<1025;i++)printf "a"}' > "$TEST_SELECTOR"; expect_bad_selector
    rm "$TEST_SELECTOR"
    expect_bad_selector
    mkdir "$TEST_SELECTOR"; expect_bad_selector; rmdir "$TEST_SELECTOR"
    ln -s "$test_work/good.png" "$TEST_SELECTOR"; expect_bad_selector; rm "$TEST_SELECTOR"
    mkfifo "$TEST_SELECTOR"; expect_bad_selector; rm "$TEST_SELECTOR"
    printf 'good.png\n' > "$TEST_SELECTOR"
    if PATH="$test_work/failtools:$PATH" run_selector "$TEST_SELECTOR" > out 2> err; then exit 1; fi
    [ ! -s out ] && [ -s err ]
    printf 'PASS %s: selector LF/CRLF/EOF, spaces, no eval, invalid/oversized/NUL/BOM/missing/symlink/FIFO/read-error rejection\n' "$engine"

    rm -f api-calls open-calls requested-names
    BOOTSTRAP_MAX_ATTEMPTS=1 run_controller test "$TEST_SELECTOR" "$expected" > out 2> err
    [ ! -s out ] && [ ! -e open-calls ]
    BOOTSTRAP_MAX_ATTEMPTS=1 run_controller unlock "$TEST_SELECTOR" "$test_devdir/disk" "$mapping" > out 2> err
    [ -b "$test_mapper" ] && [ ! -s out ] && [ -z "$(ls -A "$TMPDIR")" ]
    rm "$test_mapper"
    # Deletion after a failed fetch must not reuse the previous filename/key.
    rm -f api-calls open-calls requested-names
    if SCENARIO=delete-after-fetch BOOTSTRAP_MAX_ATTEMPTS=3 BOOTSTRAP_RETRY_DELAY=1 \
        run_controller unlock "$TEST_SELECTOR" "$test_devdir/disk" "$mapping" > out 2> err; then exit 1; fi
    [ "$(wc -l < api-calls)" -eq 2 ] && [ ! -e open-calls ] && [ ! -s out ]
    [ ! -b "$test_mapper" ] && [ -z "$(ls -A "$TMPDIR")" ]
    # Missing selector may be restored during retries without restarting controller.
    (sleep 2; printf 'good.png\n' > "$TEST_SELECTOR") & writer=$!
    BOOTSTRAP_MAX_ATTEMPTS=5 BOOTSTRAP_RETRY_DELAY=1 run_controller unlock "$TEST_SELECTOR" "$test_devdir/disk" "$mapping" > out 2> err
    wait "$writer"
    [ -b "$test_mapper" ]; rm "$test_mapper"
    # A different name is observed on the next retry, not cached at startup.
    printf 'wrong.png\n' > "$TEST_SELECTOR"
    rm -f requested-names
    (sleep 2; printf 'good.png\n' > "$test_work/new-selector"; mv "$test_work/new-selector" "$TEST_SELECTOR") & writer=$!
    BOOTSTRAP_MAX_ATTEMPTS=5 BOOTSTRAP_RETRY_DELAY=1 run_controller unlock "$TEST_SELECTOR" "$test_devdir/disk" "$mapping" > out 2> err
    wait "$writer"
    grep -q '^/wrong.png$' requested-names && grep -q '^/good.png$' requested-names
    [ -b "$test_mapper" ]; rm "$test_mapper"
    for scenario in network badpng; do
        rm -f open-calls
        if SCENARIO="$scenario" BOOTSTRAP_MAX_ATTEMPTS=1 run_controller unlock "$TEST_SELECTOR" "$test_devdir/disk" "$mapping" > out 2> err; then exit 1; fi
        [ ! -e open-calls ] && [ ! -b "$test_mapper" ] && [ ! -s out ]
    done
    [ -z "$(ls -A "$TMPDIR")" ]
    if grep -E 'aaaaaaaaaaaaaaaa|dummy-(secret|refresh|token)|good.png|wrong.png' err; then exit 1; fi
    printf 'PASS %s: actual fetch/decode + mocked LUKS, selector-first retries, deletion blocks stale reuse, restoration/name-change recovery, network/corrupt failure, cleanup and safe logs\n' "$engine"
done
