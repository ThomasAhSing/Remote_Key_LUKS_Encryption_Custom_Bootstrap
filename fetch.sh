#!/bin/sh
# Download one PNG by name from the authenticated Dropbox root.
# Runtime dependencies and independent checks: fetch_README.txt.
set +x
set +v
set -eu
LC_ALL=C
export LC_ALL
umask 077

work_dir=
keep_file=false

fail() {
    printf 'fetch: %s\n' "$1" >&2
    exit 1
}

cleanup() {
    if [ -n "$work_dir" ]; then
        rm -f "$work_dir/app-key" "$work_dir/app-secret" \
            "$work_dir/refresh-token" "$work_dir/oauth.json" "$work_dir/headers" || :
    fi
    if [ "$keep_file" = false ] && [ -n "$work_dir" ]; then
        # Delete only files owned by this invocation; never recursively delete.
        rm -f "$work_dir/image.part" "$work_dir/image.png" || :
        rmdir "$work_dir" || :
    fi
}

load_credentials() {
    case "$0" in
        */*) script_dir=${0%/*}; script_dir=${script_dir:-/} ;;
        *) script_dir=. ;;
    esac
    script_dir=$(CDPATH= cd -P "$script_dir" && pwd) || fail 'Cannot locate configuration.'
    env_file=$script_dir/.env
    [ -f "$env_file" ] && [ -r "$env_file" ] && [ ! -L "$env_file" ] ||
        fail 'A readable, regular .env file is required beside fetch.sh.'
    env_mode=$(stat -c '%a' "$env_file" 2>/dev/null) || fail 'Cannot inspect .env permissions.'
    [ "$env_mode" = 600 ] || fail '.env must have Linux permissions 600 (chmod 600 .env).'

    # Parse data, never source/eval it. Accept only KEY='literal value' entries.
    # Unset first so inherited exported variables cannot override configuration
    # or cause these credentials to be exported to child processes.
    unset DROPBOX_APP_KEY DROPBOX_APP_SECRET DROPBOX_REFRESH_TOKEN
    DROPBOX_APP_KEY= DROPBOX_APP_SECRET= DROPBOX_REFRESH_TOKEN=
    seen_key= seen_secret= seen_refresh=
    cr=$(printf '\r')
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%"$cr"}
        case "$line" in ''|'#'*) continue ;; esac
        case "$line" in
            DROPBOX_APP_KEY=*|DROPBOX_APP_SECRET=*|DROPBOX_REFRESH_TOKEN=*) ;;
            *) fail 'Invalid .env entry; use the .env.example format.' ;;
        esac
        name=${line%%=*}
        value=${line#*=}
        case "$value" in
            \'*\') value=${value#\'}; value=${value%\'} ;;
            *) fail '.env values must be single-quoted literals.' ;;
        esac
        case "$value" in *\'*|*[[:cntrl:]]*) fail 'Invalid credential format in .env.' ;; esac
        case "$name" in
            DROPBOX_APP_KEY)
                [ -z "$seen_key" ] || fail 'Duplicate .env entry.'
                DROPBOX_APP_KEY=$value; seen_key=yes ;;
            DROPBOX_APP_SECRET)
                [ -z "$seen_secret" ] || fail 'Duplicate .env entry.'
                DROPBOX_APP_SECRET=$value; seen_secret=yes ;;
            DROPBOX_REFRESH_TOKEN)
                [ -z "$seen_refresh" ] || fail 'Duplicate .env entry.'
                DROPBOX_REFRESH_TOKEN=$value; seen_refresh=yes ;;
        esac
    done < "$env_file"
    [ -n "$DROPBOX_APP_KEY" ] && [ -n "$DROPBOX_APP_SECRET" ] &&
        [ -n "$DROPBOX_REFRESH_TOKEN" ] || fail 'Dropbox credentials are missing from .env.'
    unset value line
}

get_access_token() {
    printf '%s' "$DROPBOX_APP_KEY" > "$work_dir/app-key"
    printf '%s' "$DROPBOX_APP_SECRET" > "$work_dir/app-secret"
    printf '%s' "$DROPBOX_REFRESH_TOKEN" > "$work_dir/refresh-token"
    unset DROPBOX_APP_KEY DROPBOX_APP_SECRET DROPBOX_REFRESH_TOKEN
    # Only protected file paths appear in argv, never credential values.
    if http_code=$(curl --disable --silent --fail --globoff \
        --proto '=https' --tlsv1.2 --retry 0 --connect-timeout 10 --max-time 120 \
        --max-filesize 65536 --request POST \
        --data-urlencode 'grant_type=refresh_token' \
        --data-urlencode "client_id@$work_dir/app-key" \
        --data-urlencode "client_secret@$work_dir/app-secret" \
        --data-urlencode "refresh_token@$work_dir/refresh-token" \
        --output "$work_dir/oauth.json" --write-out '%{http_code}' \
        --url 'https://api.dropboxapi.com/oauth2/token' 2>/dev/null); then
        [ "$http_code" = 200 ] || fail 'Dropbox authentication returned an unexpected HTTP status.'
    else
        curl_status=$?
        fail "Dropbox authentication failed (curl exit $curl_status)."
    fi
    access_token=$(jq -er '
        select((.token_type | ascii_downcase) == "bearer") |
        .access_token | select(type == "string" and length > 0) |
        select(test("^[A-Za-z0-9._~+/-]+=*$"))
        ' "$work_dir/oauth.json" 2>/dev/null) || fail 'Invalid Dropbox token response.'
    printf 'Authorization: Bearer %s\nDropbox-API-Arg: %s\n' \
        "$access_token" "$api_argument" > "$work_dir/headers"
    unset access_token
    rm -f "$work_dir/app-key" "$work_dir/app-secret" \
        "$work_dir/refresh-token" "$work_dir/oauth.json" || fail 'Cannot remove temporary authentication data.'
}

check_png_envelope() {
    # Only identify PNG and detect a missing/truncated ending. Full PNG/CRC
    # validation belongs to the image decoder, not this download module.
    signature=$(od -An -tx1 -N8 "$1" | tr -d '[:space:]')
    ending=$(tail -c 12 "$1" | od -An -tx1 | tr -d '[:space:]')
    [ "$signature" = 89504e470d0a1a0a ] &&
        [ "$ending" = 0000000049454e44ae426082 ]
}

main() {
    if [ "$#" -ne 1 ]; then
        printf 'Usage: sh %s IMAGE_FILENAME\n' "$0" >&2
        exit 2
    fi
    case "$1" in
        ''|*/*|*\\*|*[[:cntrl:]]*) fail 'Expected a PNG filename without directories or control characters.' ;;
        *.[pP][nN][gG]) ;;
        *) fail 'Expected a filename ending in .png.' ;;
    esac

    for utility in curl jq stat mktemp mv rm rmdir od tail tr; do
        command -v "$utility" >/dev/null 2>&1 || fail "Required utility unavailable: $utility"
    done
    load_credentials
    api_argument=$(jq -acn --arg path "/$1" '{path: $path}') || fail 'Cannot encode Dropbox filename.'
    temp_root=${TMPDIR:-/tmp}
    case "$temp_root" in
        *[[:cntrl:]]*) fail 'TMPDIR must not contain control characters.' ;;
        /*) ;;
        *) fail 'TMPDIR must be an absolute directory path.' ;;
    esac
    [ -d "$temp_root" ] && [ -w "$temp_root" ] || fail 'Temporary directory is unavailable or not writable.'
    work_dir=$(mktemp -d "$temp_root/fetch.XXXXXXXXXX") || fail 'Cannot create a private temporary directory.'

    get_access_token
    # Fixed API endpoint, no redirects (do not forward authentication elsewhere).
    # Raw response bodies and curl diagnostics are never logged.
    if http_code=$(curl --disable --silent --fail --request POST \
        --globoff --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --retry 0 --connect-timeout 10 --max-time 120 \
        --header "@$work_dir/headers" \
        --max-filesize 67108864 --output "$work_dir/image.part" \
        --write-out '%{http_code}' \
        --url 'https://content.dropboxapi.com/2/files/download' 2>/dev/null); then
        [ "$http_code" = 200 ] || fail 'Expected a complete HTTP 200 response.'
    else
        curl_status=$?
        fail "Download failed (curl exit $curl_status); no image was returned."
    fi

    rm -f "$work_dir/headers" || fail 'Cannot remove temporary authentication data.'
    check_png_envelope "$work_dir/image.part" || fail 'Response is not a PNG or has an incomplete PNG ending.'
    mv "$work_dir/image.part" "$work_dir/image.png" || fail 'Cannot finalize downloaded file.'
    printf '%s\n' "$work_dir/image.png" || fail 'Cannot return downloaded filepath.'
    keep_file=true
}

trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
main "$@"
