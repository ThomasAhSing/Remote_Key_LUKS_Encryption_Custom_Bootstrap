#!/bin/sh
# Read one local selector file as data. stdout: validated Dropbox basename only.
set +x
set +v
set -eu
LC_ALL=C
export LC_ALL
umask 077
work_dir=

fail() { printf 'image-name: %s\n' "$1" >&2; exit 1; }
finish() {
    status=$?
    trap - 0
    if [ -n "$work_dir" ] && ! rm -rf "$work_dir"; then
        printf 'image-name: Temporary cleanup failed.\n' >&2
        status=1
    fi
    exit "$status"
}
trap finish 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

[ "$#" -eq 1 ] || { printf 'Usage: sh %s IMAGE_NAME_FILE\n' "$0" >&2; exit 2; }
for utility in head mktemp rm wc tr; do
    command -v "$utility" >/dev/null 2>&1 || fail "Required utility unavailable: $utility"
done
[ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] || fail 'Selector must be a readable regular file, not a symlink.'
temp_root=${TMPDIR:-/tmp}
case "$temp_root" in *[[:cntrl:]]*) fail 'Invalid TMPDIR.' ;; /*) ;; *) fail 'TMPDIR must be absolute.' ;; esac
work_dir=$(mktemp -d "$temp_root/image-name.XXXXXXXXXX") || fail 'Cannot create temporary snapshot.'
# Bounded read: an oversized file is rejected without reading it all into RAM.
head -c 1025 -- "$1" > "$work_dir/snapshot" || fail 'Cannot read selector.'
bytes=$(wc -c < "$work_dir/snapshot") || fail 'Cannot inspect selector.'
[ "$bytes" -gt 0 ] && [ "$bytes" -le 1024 ] || fail 'Selector must contain 1..1024 bytes.'
# POSIX shells can silently drop NUL bytes; reject them before shell parsing.
tr -d '\000' < "$work_dir/snapshot" > "$work_dir/nonul" || fail 'Cannot validate selector.'
clean_bytes=$(wc -c < "$work_dir/nonul") || fail 'Cannot inspect selector.'
[ "$bytes" -eq "$clean_bytes" ] || fail 'Selector contains NUL bytes.'

exec 3< "$work_dir/snapshot"
filename=
IFS= read -r filename <&3 || [ -n "$filename" ] || fail 'Selector is empty.'
extra=
if IFS= read -r extra <&3 || [ -n "$extra" ]; then fail 'Selector must contain exactly one line.'; fi
exec 3<&-
cr=$(printf '\r')
filename=${filename%"$cr"}
bom=$(printf '\357\273\277')
case "$filename" in
    "$bom"*) fail 'Save the selector as UTF-8 without a BOM.' ;;
    ''|*/*|*\\*|*[[:cntrl:]]*|[[:space:]]*|*[[:space:]]) fail 'Invalid image basename.' ;;
esac
case "$filename" in *.[pP][nN][gG]) ;; *) fail 'Expected a .png filename.' ;; esac
# Never source/eval the text or expose it in diagnostics.
printf '%s\n' "$filename"
