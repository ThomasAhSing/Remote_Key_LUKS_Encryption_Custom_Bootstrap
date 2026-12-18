Authenticated Dropbox PNG download by filename
=============================================

For the option 2 controller, put the desired basename in a LOCAL selector text
file and pass that file's path to bootstrap.sh. read-image-name.sh validates it
on every attempt; fetch.sh itself still accepts a filename for standalone use.
See bootstrap_README.txt and OPTION2_SETUP.txt. This is normal-Linux data-volume
unlocking; no initramfs or encrypted-root integration is required.

Scope: standalone download on a normally running Linux machine. The controller
coordinates selector reading, decoding, retries and unlocking around this module.
The downloader performs one token exchange and one image download per invocation.
No Python, Pillow or Bash is used.

Configuration
-------------
The .env beside fetch.sh contains exactly these entries, initially empty:

  DROPBOX_APP_KEY=''
  DROPBOX_APP_SECRET=''
  DROPBOX_REFRESH_TOKEN=''

Populate them manually with the app credentials and a user OAuth refresh token.
Use single-quoted, single-line literal values, without leading whitespace,
export prefixes, inline comments or shell escapes. Blank lines and lines
beginning with # are accepted. LF and CRLF files are accepted. Unknown keys,
duplicates, embedded quotes, control characters and empty credentials fail.
This file is parsed as data, never sourced or evaluated as shell code.
Environment variables do not override it. Never paste real credentials in chat.

  chmod 600 .env

The script requires .env mode 600 and rejects symlinks. .gitignore excludes .env;
.env.example is the safe, empty template to commit. Do not commit a populated
.env.example, token responses, or temporary authentication files.

IMPORTANT FOR THIS WINDOWS WORKSPACE: the current /mnt/c mount reports .env
mode 777 even after chmod 600, so this checkout is not ready for real secrets.
Move/copy the scripts into a private directory on the Ubuntu filesystem first:

  mkdir -p "$HOME/dropbox-fetch"
  chmod 700 "$HOME/dropbox-fetch"
  cp ./fetch.sh ./fetch_README.txt ./.env.example "$HOME/dropbox-fetch/"
  cd "$HOME/dropbox-fetch"
  (umask 077; cp .env.example .env)
  chmod 600 .env
  stat -c '%a' .env
  # Must print 600. Populate this Linux copy manually with your editor.

The project .env remains an empty placeholder. chmod cannot enforce POSIX mode
600 on a Windows mount without compatible metadata support. Do not relax the
script's permission check to work around that limitation.

Dropbox app setup and permissions
--------------------------------
Create a scoped Dropbox API app and enable files.content.read. This downloader
uses /2/files/download directly: it does not need files.metadata.read, search,
listing, shared-link permissions or write permissions.

Prefer App Folder access for an isolated test. Place cute_dog_3.png directly in
Dropbox's Apps/<your app folder>/ directory. Its API path is /cute_dog_3.png;
do NOT include Apps/<app folder> in the filename argument. For a Full Dropbox
app, the same argument addresses a file directly in the user's accessible root.
This script supports user tokens, not team-space selection/admin headers.

Authorize the app for the user with response_type=code, token_access_type=offline
and the files.content.read scope, then exchange the authorization code according
to the official OAuth guide. Save the resulting refresh_token in .env. The
Developer Console's generated short-lived access token is not a refresh token.
If permissions change, reauthorize as necessary. Token provisioning is manual;
this script does not run an interactive authorization flow or modify credentials.

Each invocation exchanges the configured refresh token once at
https://api.dropboxapi.com/oauth2/token, then performs one POST download from
https://content.dropboxapi.com/2/files/download. There is no retry or polling loop.
The access token is not cached between invocations. Fresh lookup by path means
replacing the file at the same path returns its current contents. Deleted files
fail; no old local file or cached ID is used as a fallback.

Filename conventions and output
-------------------------------
  image=$(sh ./fetch.sh 'cute_dog_3.png')

Input is a single basename ending in .png (case-insensitive extension). No path,
slash, backslash, control character, URL or directory search is accepted. Spaces,
quotes and Unicode in a basename are JSON-escaped using jq; quote shell arguments.
Dropbox resolves paths according to its own case-insensitive path semantics.

Success: exit 0, stdout is only an absolute image filepath plus newline. The
image remains in a private TMPDIR/fetch.*/image.png directory (default /tmp).
The caller owns cleanup. TMPDIR must be an absolute, writable directory and may
point to tmpfs, such as an appropriately writable /run directory.

Failure: nonzero exit, diagnostic on stderr, no filepath on stdout. Missing
arguments exit 2; configuration/transport/content failures exit 1; caught HUP,
INT and TERM exit 129/130/143. Partial images and temporary authentication files
are removed on normal failure and catchable signals. SIGKILL/power loss cannot
be trapped; stale private directories may remain in that case.

Credentials are passed to curl through mode-600 files in the mode-700 temporary
directory, not command-line values. curl response bodies/errors are not logged;
diagnostics expose only the failing stage or numeric curl exit code. Authentication
files are deleted as soon as possible, including on success. Shell tracing is
disabled internally. Do not trace the calling shell or run untrusted executables
through PATH. Local root can still inspect process memory and private files.

HTTPS certificate validation remains enabled. curl's startup config is disabled;
normal proxy and CA environment settings still apply. Fixed API endpoints must
return HTTP 200; redirects are rejected rather than forwarding bearer headers.
Per HTTP request: connection timeout 10 seconds, total timeout 120 seconds, no
automatic retries. Image limit 64 MiB; token-response limit 64 KiB. Authentication
and download have separate deadlines, so a complete invocation may take longer
than 120 seconds. HTTP 206, expired/revoked/invalid auth, missing scopes, absent
files, DNS/network/TLS failures and filesystem errors all fail without a path.

PNG signature and IEND checks, and atomic image.part -> image.png rename, are
preserved. These reject HTML/empty responses and obvious truncation. They do
not validate every chunk, CRC or pixel; full PNG validation belongs to a decoder.

Runtime dependencies
--------------------
POSIX /bin/sh (Debian dash or BusyBox ash); curl with HTTPS, trusted CA bundle and
its loader/libraries; jq for JSON construction/parsing; stat (-c %a); mktemp -d;
mv, rm, rmdir, od (-An -tx1 -N8), tail (-c), tr. Utilities except jq/curl may be
provided by BusyBox with the appropriate applets enabled. Use Debian 13's curl
(8.14.x+) for enforcing the transfer-size limit during streaming. DNS, network
routes and correct system time for TLS must already be available.

  sudo apt update
  sudo apt install curl ca-certificates jq busybox

Standalone tests with ordinary dummy images
------------------------------------------
Configure an authorized test account/app and upload cute_dog_3.png as described
above. Run from the Linux directory containing fetch.sh and mode-600 .env:

  if image=$(dash ./fetch.sh 'cute_dog_3.png'); then
    printf 'Saved image: %s\n' "$image"
    sha256sum "$image" /path/to/original-test-image.png
    # Hashes should match. cmp can also check exact bytes:
    cmp "$image" /path/to/original-test-image.png
    rm -f "$image"
    rmdir "${image%/*}"
  else
    printf 'Download failed\n' >&2
  fi

Repeat with busybox ash in place of dash. Replace the remote file with a different
ordinary PNG of the same name and repeat: its new hash should match the replacement.
Delete the test file and repeat: it must fail with no stdout path. These remote
changes are manual test steps; fetch.sh never modifies or deletes Dropbox content.

Other tests, using only dummy app credentials where appropriate:
  - Leave .env placeholders empty: fail before any request.
  - Set dummy invalid/revoked credentials: token exchange fails, no path.
  - Set .env mode 644: fail; restore chmod 600 afterwards.
  - Put ordinary non-PNG content at the configured .png path: reject it.
  - Set TMPDIR=/nonexistent: fail without downloading.
  - Simulate network failure without changing system networking:
      HTTPS_PROXY=http://127.0.0.1:1 ALL_PROXY= NO_PROXY= \
        dash ./fetch.sh 'cute_dog_3.png'
  - Interrupt a slow download with TERM: no success path; its private temporary
    directory should be removed. Do this only with dummy test files.

Capture stdout/stderr separately when checking that failures expose no credentials.
Live acceptance requires your own manually provisioned app and test image. A
mocked success is not verification of a real app's scope, token or file placement.
Real Debian ARM64/Pi acceptance still requires target-system testing.

Official references
-------------------
For the full persistent encrypted virtual-disk deployment, see
VIRTUAL_VOLUME_SETUP.txt and BUNDLE_DEPENDENCIES.txt. The new volume manager
calls bootstrap.sh, which rereads a local image-name selector each attempt;
fetch.sh itself still takes a basename and performs one authenticated download.
No initramfs installation is used in this selected layout.

https://developers.dropbox.com/oauth-guide
https://www.dropbox.com/developers/documentation/http/documentation#files-download
https://docs.dropboxapi.com/dropbox-api/api-reference/user-endpoints/files/download
