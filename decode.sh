#!/bin/sh
# Runtime: POSIX sh and decode_lsb_native built for the target Linux device.
# A static decoder needs no Python, Pillow, or separate shared libraries.
# Optional: wslpath, only for Windows drive paths under WSL.
set -eu

usage() {
    printf 'Usage: sh %s [--include-alpha] IMAGE_PATH\n' "$0"
}

find_decoder() {
    # Override permits a different install location or a dummy executable.
    if [ -n "${LSB_DECODER:-}" ]; then
        decoder=$LSB_DECODER
    else
        case "$0" in
            */*) script_dir=${0%/*}; script_dir=${script_dir:-/} ;;
            *) script_dir=. ;;
        esac
        script_dir=$(CDPATH= cd -P "$script_dir" && pwd) || return 1
        decoder=$script_dir/decode_lsb_native
    fi
    if [ ! -f "$decoder" ] || [ ! -x "$decoder" ]; then
        printf 'Error: decoder is missing or not executable: %s\n' "$decoder" >&2
        printf 'Build decode_lsb.c for the target device; see decode_lsb_BUILD.txt.\n' >&2
        return 1
    fi
}

main() {
    include_alpha=false
    if [ "$#" -gt 0 ] && [ "$1" = '--include-alpha' ]; then
        include_alpha=true
        shift
    fi
    if [ "$#" -eq 1 ]; then
        case "$1" in
            -h|--help) usage; return 0 ;;
        esac
    fi
    if [ "$#" -ne 1 ]; then
        usage >&2
        return 2
    fi

    image_path=$1
    case "$image_path" in
        [A-Za-z]:/*|[A-Za-z]:\\*)
            if command -v wslpath >/dev/null 2>&1; then
                image_path=$(wslpath -u "$image_path") || return 1
            fi
            ;;
    esac

    find_decoder || return 1
    if [ "$include_alpha" = true ]; then
        exec "$decoder" --include-alpha "$image_path"
    fi
    exec "$decoder" "$image_path"
}

main "$@"
