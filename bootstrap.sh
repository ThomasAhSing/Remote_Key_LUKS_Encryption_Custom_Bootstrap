#!/bin/sh
# Data-volume controller: local image-name file -> authenticated fetch -> decode -> LUKS2.
set +x
set +v
set -u
LC_ALL=C
export LC_ALL
umask 077
session_dir=
last_failure=
key_output=

log() { printf 'bootstrap: %s\n' "$1" >&2; }
fatal() { log "$1"; exit 2; }
require() { command -v "$1" >/dev/null 2>&1 || fatal "Missing runtime dependency: $1"; }

finish() {
    finish_status=$?
    trap - 0
    if [ -n "$session_dir" ]; then
        # This path is assigned only by mktemp below, never by a child module.
        if ! rm -rf "$session_dir"; then
            log 'Temporary cleanup failed.'
            finish_status=2
        fi
    fi
    if [ "$finish_status" -ne 0 ] && [ -n "$key_output" ]; then
        : > "$key_output" || finish_status=2
    fi
    exit "$finish_status"
}

positive_integer() {
    case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac
    [ "${#1}" -le 6 ]
}

fetch_and_decode() {
    if ! image=$(TMPDIR="$attempt_dir" sh "$module_dir/fetch.sh" "$filename" 2>/dev/null); then
        failure='fetch: download/authentication/network failure'
        return 1
    fi
    # Accept only the current fetch module's output within this attempt.
    case "$image" in "$attempt_dir"/fetch.*/image.png) ;; *)
        failure='fetch: invalid output path'; return 1 ;; esac
    relative=${image#"$attempt_dir"/}
    fetched_dir=${relative%/image.png}
    case "$fetched_dir" in */*|*[[:cntrl:]]*) failure='fetch: invalid output path'; return 1 ;; esac
    if [ ! -f "$image" ] || [ -L "$image" ] || [ -L "$attempt_dir/$fetched_dir" ]; then
        failure='fetch: output image is unavailable'; return 1
    fi
    if ! sh "$module_dir/decode.sh" "$image" > "$attempt_dir/data" 2>/dev/null; then
        failure='decode: corrupt image or extraction failure'; return 1
    fi
    byte_count=$(wc -c < "$attempt_dir/data") || { failure='validation: cannot read output'; return 1; }
    if [ "$byte_count" -ne 64 ]; then
        failure='validation: expected 64 ASCII hex bytes'; return 1
    fi
    if ! tr -d '0-9a-fA-F' < "$attempt_dir/data" > "$attempt_dir/nonhex"; then
        failure='validation: cannot inspect output'; return 1
    fi
    if [ -s "$attempt_dir/nonhex" ]; then
        failure='validation: extracted data is not hexadecimal'; return 1
    fi
    return 0
}

read_image_name() {
    filename=
    if ! filename=$(TMPDIR="$attempt_dir" sh "$module_dir/read-image-name.sh" "$image_name_file" 2>/dev/null); then
        filename=
        failure='image-name: selector unavailable, unreadable or invalid'
        return 1
    fi
    return 0
}

image_attempt() {
    fetch_and_decode || return 1
    digest=$(sha256sum "$attempt_dir/data") || { failure='validation: cannot hash output'; return 1; }
    if [ "${digest%% *}" != "$expected_hash" ]; then
        failure='validation: dummy data hash mismatch'; return 1
    fi
    return 0
}

prepare_key_attempt() {
    fetch_and_decode || return 1
    # Provisioning only: copy to a caller-created empty private file, never stdout.
    cat "$attempt_dir/data" > "$key_output" || fatal 'Cannot write provisioning credential file.'
}

unlock_attempt() {
    # Never treat a mapping created by another process as our authorized success.
    if cryptsetup status "$mapping" >/dev/null 2>&1; then
        fatal 'Mapping already exists; refusing to reuse it.'
    fi
    if [ ! -b "$device" ] || ! cryptsetup isLuks --type luks2 "$device" >/dev/null 2>&1; then
        failure='cryptsetup: device unavailable or not LUKS2'; return 1
    fi
    # Fetch a fresh authenticated Dropbox image and validate its decoded bytes.
    # The key is exactly 64 ASCII hex characters, not 32 hex-decoded bytes.
    fetch_and_decode || return 1
    if ! cryptsetup open --type luks2 --batch-mode --tries 1 \
        --disable-external-tokens --key-file "$attempt_dir/data" \
        "$device" "$mapping" >/dev/null 2>&1; then
        failure='cryptsetup: unlock failed'; return 1
    fi
    if ! cryptsetup status "$mapping" >/dev/null 2>&1 || [ ! -b "/dev/mapper/$mapping" ]; then
        fatal 'cryptsetup returned success but mapping verification failed.'
    fi
    return 0
}

main() {
    case "$0" in */*) module_dir=${0%/*}; module_dir=${module_dir:-/} ;; *) module_dir=. ;; esac
    module_dir=$(CDPATH= cd -P "$module_dir" && pwd) || fatal 'Cannot locate modules.'
    if [ "$#" -lt 1 ]; then
        log 'Usage: bootstrap.sh test NAME_FILE HASH | unlock NAME_FILE DEVICE MAPPING | prepare-key NAME_FILE EMPTY_PRIVATE_FILE'
        exit 2
    fi
    mode=$1; shift
    retry_delay=${BOOTSTRAP_RETRY_DELAY:-15}
    max_attempts=${BOOTSTRAP_MAX_ATTEMPTS:-0}
    positive_integer "$retry_delay" || fatal 'Retry delay must be an integer from 1 to 999999 seconds.'
    if [ "$max_attempts" != 0 ]; then
        positive_integer "$max_attempts" || fatal 'Max attempts must be 0 (unlimited) or 1..999999.'
    fi
    for utility in sh mktemp mkdir rm sleep wc; do require "$utility"; done
    network_hook=${BOOTSTRAP_NETWORK_HOOK:-}
    if [ -n "$network_hook" ]; then
        case "$network_hook" in /*) ;; *) fatal 'Network hook must be an absolute executable path.' ;; esac
        [ -f "$network_hook" ] && [ -x "$network_hook" ] || fatal 'Network hook is not executable.'
    fi
    case "$mode" in
        test)
            [ "$#" -eq 2 ] || fatal 'Test mode requires IMAGE_NAME_FILE and EXPECTED_SHA256.'
            image_name_file=$1
            [ "${#2}" -eq 64 ] || fatal 'Expected a 64-character SHA-256 digest.'
            case "$2" in *[!0-9a-fA-F]*) fatal 'Invalid SHA-256 digest.' ;; esac
            require tr
            require sha256sum
            expected_hash=$(printf '%s' "$2" | tr A-F a-f) || fatal 'Cannot normalize expected digest.'
            ;;
        unlock)
            [ "$#" -eq 3 ] || fatal 'Unlock mode requires IMAGE_NAME_FILE DEVICE MAPPING.'
            image_name_file=$1; device=$2; mapping=$3
            case "$device" in /dev/*) ;; *) fatal 'Device must be an absolute /dev path.' ;; esac
            case "$mapping" in ''|-*|*[!A-Za-z0-9_+-]*) fatal 'Invalid mapping name.' ;; esac
            [ "${#mapping}" -le 127 ] || fatal 'Mapping name is too long.'
            require cryptsetup
            require id
            [ "$(id -u)" = 0 ] || fatal 'Unlock mode requires root.'
            ;;
        prepare-key)
            [ "$#" -eq 2 ] || fatal 'prepare-key requires NAME_FILE and an empty private output file.'
            image_name_file=$1
            require id; require stat; require cat
            [ "$(id -u)" = 0 ] || fatal 'Provisioning requires root.'
            [ -f "$2" ] && [ ! -L "$2" ] && [ ! -s "$2" ] &&
                [ "$(stat -c '%u:%a:%h' "$2")" = 0:600:1 ] || fatal 'Output must be an empty, single-link root-owned mode-600 regular file.'
            key_output=$2
            ;;
        *) fatal 'Unknown mode; use test, unlock or prepare-key.' ;;
    esac
    # Absence/invalid CONTENTS of the selector are retryable, not startup errors.
    case "$image_name_file" in ''|*[[:cntrl:]]*) fatal 'Invalid selector file path.' ;; esac
    for utility in curl jq stat mv rmdir od tail tr head; do require "$utility"; done
    [ -r "$module_dir/read-image-name.sh" ] && [ -r "$module_dir/fetch.sh" ] &&
        [ -r "$module_dir/decode.sh" ] || fatal 'Image modules unavailable.'
    decoder=${LSB_DECODER:-$module_dir/decode_lsb_native}
    [ -f "$decoder" ] && [ -x "$decoder" ] || fatal 'Native decoder unavailable.'
    [ -f "$module_dir/.env" ] && [ -r "$module_dir/.env" ] && [ ! -L "$module_dir/.env" ] || fatal 'fetch .env unavailable.'
    env_mode=$(stat -c '%a' "$module_dir/.env") || fatal 'Cannot inspect fetch configuration.'
    [ "$env_mode" = 600 ] || fatal 'fetch .env requires Linux mode 600.'
    temp_root=${TMPDIR:-/tmp}
    case "$temp_root" in *[[:cntrl:]]*) fatal 'Invalid TMPDIR.' ;; /*) ;; *) fatal 'TMPDIR must be absolute.' ;; esac
    session_dir=$(mktemp -d "$temp_root/bootstrap.XXXXXXXXXX") || fatal 'Cannot create temporary workspace.'
    attempt_dir=$session_dir/attempt
    attempt=0
    while :; do
        # Delete the entire previous attempt before fetching anything new.
        rm -rf "$attempt_dir" || fatal 'Cannot clean previous attempt.'
        mkdir "$attempt_dir" || fatal 'Cannot create attempt directory.'
        failure=
        if ! read_image_name; then
            : # read_image_name sets the failure category; no network/crypto call.
        elif [ -n "$network_hook" ] && ! "$network_hook" >/dev/null 2>&1; then
            failure='network: initialization unavailable'
        else
            case "$mode" in test) image_attempt ;; unlock) unlock_attempt ;; prepare-key) prepare_key_attempt ;; esac
            attempt_status=$?
            if [ "$attempt_status" -eq 0 ]; then
                # Cleanup must succeed before reporting success to the caller.
                rm -rf "$attempt_dir" || fatal 'Cleanup failed after successful operation.'
                log "$mode completed successfully."
                return 0
            fi
        fi
        # Remove credentials/images before sleeping, not just before next retry.
        rm -rf "$attempt_dir" || fatal 'Cleanup failed; stopping retries.'
        attempt=$((attempt + 1))
        if [ "$failure" != "$last_failure" ]; then
            log "$failure; retry delay ${retry_delay}s."
            last_failure=$failure
        fi
        if [ "$max_attempts" -ne 0 ] && [ "$attempt" -ge "$max_attempts" ]; then
            log 'Attempt limit reached; operation did not succeed.'
            return 1
        fi
        sleep "$retry_delay" || fatal 'Retry delay was interrupted.'
    done
}

trap finish 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
main "$@"
