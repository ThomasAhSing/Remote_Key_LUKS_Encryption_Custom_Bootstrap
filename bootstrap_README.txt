sudo env BOOTSTRAP_MAX_ATTEMPTS=2 BOOTSTRAP_RETRY_DELAY=2 \
  sh ./bootstrap.sh unlock \
    'cute_dog_3.png' "$remote_test_loop" "$remote_test_mapping"

printf 'Controller exit code: %s\n' "$?"
sudo cryptsetup status "$remote_test_mapping"



Bootstrap controller: direct authenticated image pipeline
========================================================

bootstrap.sh directly coordinates fetch.sh -> decode.sh -> cryptsetup.
It reuses the existing modules and does not implement PNG decoding, OAuth or
cryptography. fetch.sh accepts a Dropbox FILENAME, not a shared URL.
There is no external provider executable. Old provider-based unlock commands
and image-test-provider.sh are no longer needed by this controller.

Interfaces
----------
  sh ./bootstrap.sh test cute_dog_3.png EXPECTED_SHA256

Test mode fetches a fresh image using authenticated Dropbox access, decodes it,
validates exactly 64 ASCII hex characters and compares their SHA-256 digest to
EXPECTED_SHA256. It never calls cryptsetup. Use a known dummy image for this mode.

  sudo sh ./bootstrap.sh unlock cute_dog_3.png /dev/disk/by-uuid/LUKS_UUID root_crypt

NOTE THE NEW ARGUMENT ORDER: unlock FILENAME DEVICE MAPPING.
Unlock mode verifies the target is an available LUKS2 block device, calls fetch.sh,
calls decode.sh, validates exactly 64 ASCII hex characters and passes those exact
bytes to cryptsetup open --type luks2 --key-file. No newline is added and hex text
is NOT converted into 32 binary bytes. Authentication is performed by fetch.sh
using the .env beside it. LUKS verifies whether the extracted credential is valid.

Both modes use one shared fetch/decode/format-validation function, so no duplicate
retrieval implementation is introduced. Unlock mode does not require an expected
credential hash or sha256sum. The key never goes into a shell variable or command
argument; it is kept briefly in a private temporary file and removed on each
failed attempt, before sleeping, and after success. Diagnostics contain only
component/failure categories. Child diagnostics and decoded text are suppressed.

Successful unlock requires cryptsetup to return success, status to succeed, and
the mapper block node to exist. Existing mappings are refused, not assumed to
be this controller's authorized success. Use one controller per mapping and avoid
competing crypttab/password/token handlers. The controller never formats a disk,
rotates a keyslot, mounts a filesystem, or implements encryption itself.

Retry, temporary storage and networking
--------------------------------------
Environment variables:
  BOOTSTRAP_RETRY_DELAY=15       integer seconds, 1..999999
  BOOTSTRAP_MAX_ATTEMPTS=0       0 means unlimited; otherwise 1..999999
  BOOTSTRAP_NETWORK_HOOK=        optional absolute executable path
  TMPDIR=/tmp                   absolute writable directory; use writable
                                RAM-backed /run or /tmp in initramfs
  LSB_DECODER=                   optional existing decode.sh executable override

The network hook, when set, is called before each attempt and must configure/check
the intended network, return 0 when ready, be idempotent and bound its runtime.
Without it, networking must already be initialized. DNS/network/TLS availability
is tested by the real fetch request rather than ping or an extra internet call.
No new networking utility is imposed; the selected network setup has its own
dependencies. fetch.sh itself has bounded requests and no internal retry loop.

Every failed unlock attempt causes a fresh download and decode on the next try.
There is no cached credential/image fallback. Old files are removed before retries
and before sleeping. Changing/replacing the remote file is a manual test operation;
none of these scripts modify Dropbox. An unavailable file/service or wrong key
causes delayed retries, with a log message only when the failure category changes.

Exit 0: mode succeeded; stdout is empty. Exit 1: finite attempts exhausted.
Exit 2: invalid configuration, missing dependencies, or local cleanup/setup failure.
HUP/INT/TERM return 129/130/143 with cleanup. SIGKILL/power loss cannot be trapped.
Signal handling may wait for a running child; fetch requests have bounded timeouts
and a custom network hook must bound its own time. Cleanup errors stop retries.
An authorized mapping opened before a later cleanup/verification error is not
automatically closed; the nonzero result must block boot continuation and be
investigated. Existing mappings are never closed by this script.

Dependencies to bundle
----------------------
Both modes require:
  - POSIX /bin/sh (dash or BusyBox ash).
  - bootstrap.sh, fetch.sh, decode.sh and ARM64 decode_lsb_native together,
    or an appropriate LSB_DECODER absolute path.
  - .env beside fetch.sh, regular/readable/non-symlink, mode exactly 600;
    configured DROPBOX_APP_KEY, DROPBOX_APP_SECRET, DROPBOX_REFRESH_TOKEN.
    The app needs files.content.read and an authorized user refresh token.
  - curl with HTTPS and its trusted CA bundle; jq.
  - mktemp -d, mkdir, rm -rf/-f, sleep, wc -c, stat -c '%a', mv, rmdir,
    od -An -tx1 -N8, tail -c, tr (BusyBox applets may supply these).
Test mode additionally requires sha256sum. Unlock additionally requires id -u,
root privileges, cryptsetup with LUKS2 support and kernel device-mapper/dm-crypt.
No new runtime dependency is introduced by this refactor.

Bundle each dynamic executable's ARM64 ELF loader, transitive libraries, symlink
targets and runtime-loaded modules. curl needs its libcurl/TLS/resolver stack;
jq needs its JSON/regex libraries; cryptsetup needs its linked libcryptsetup,
crypto/Argon2/device-mapper/etc. Determine exact files from the selected Debian
ARM64 binaries rather than assuming WSL's x86-64 library list. Include CA and
TLS configuration, DNS/NSS configuration and modules required by that build.
A static ARM64 decoder needs no separate runtime libpng/zlib. Its C compiler,
libpng/zlib/libc development files and static archives are build-time only.
No Python, Pillow or Bash is required. See BUNDLE_DEPENDENCIES.txt too.

Tests in a normally booted Debian VM
-----------------------------------
Stage the scripts in a private Linux directory (not a Windows share reporting
.env as mode 777), configure a dedicated test Dropbox app, and chmod 600 .env.
Compile decode.c for the VM architecture. Keep the same terminal for variables.
Use only disposable images/disks in these instructions.

Test fetch/decode without any disk:

  expected=$(printf '%s' 'YOUR_KNOWN_64_CHARACTER_DUMMY_HEX_TEXT' | sha256sum)
  expected=${expected%% *}
  BOOTSTRAP_MAX_ATTEMPTS=3 BOOTSTRAP_RETRY_DELAY=2 \
    dash ./bootstrap.sh test cute_dog_3.png "$expected"

Repeat with busybox ash. Expected: completion diagnostic, exit 0, empty stdout,
and no remaining controller/fetch temporary directories. Use a wrong expected
hash, missing file, corrupted PNG and invalid/empty credentials to check failures.
Use an isolated PATH for missing-utility tests and an unavailable TMPDIR for
temporary-creation failure. Confirm no keys appear in captured stdout/stderr.
For a connection failure without changing host networking:

  HTTPS_PROXY=http://127.0.0.1:1 ALL_PROXY= NO_PROXY= \
    BOOTSTRAP_MAX_ATTEMPTS=2 BOOTSTRAP_RETRY_DELAY=1 \
    sh ./bootstrap.sh test cute_dog_3.png "$expected"

Direct remote-image -> LUKS2 test: disposable image file only
-----------------------------------------------------------
Requires cryptsetup-bin, util-linux, loop/device-mapper support and root via sudo.
Start with a Dropbox test PNG containing a known 64-character hex TEST key.
The initial keyfile below must contain exactly that text, without a newline.
Never substitute an existing disk or the VM boot disk for this new image file.

  scratch=$(mktemp -d "$HOME/image-luks-test.XXXXXXXXXX")
  chmod 700 "$scratch"
  (umask 077; printf '%s' 'YOUR_KNOWN_64_CHARACTER_DUMMY_HEX_TEXT' > "$scratch/key")
  wc -c < "$scratch/key"

Confirm 64 bytes before continuing, then run one command at a time. Stop on errors:

  truncate -s 128M "$scratch/disk.img"
  sudo cryptsetup luksFormat --type luks2 --batch-mode \
    --key-file "$scratch/key" "$scratch/disk.img"
  loop=$(sudo losetup --find --show "$scratch/disk.img")

Optional independent baseline, followed by close before using the controller:

  sudo cryptsetup open --type luks2 --key-file "$scratch/key" "$loop" image_remote_test
  sudo cryptsetup status image_remote_test
  sudo cryptsetup close image_remote_test

Controller end-to-end test (no provider script):

  sudo env BOOTSTRAP_MAX_ATTEMPTS=2 BOOTSTRAP_RETRY_DELAY=2 \
    sh ./bootstrap.sh unlock cute_dog_3.png "$loop" image_remote_test
  printf 'Controller exit: %s\n' "$?"
  sudo cryptsetup status image_remote_test

Expected exit 0 and active mapping. Close it before testing a different image:

  sudo cryptsetup close image_remote_test

Replace the remote test file with a PNG containing a different, valid 64-character
hex key, keeping its name/location. Do NOT reformat the disk. Repeat the controller
command: expect exit 1 and inactive mapping. A malformed PNG should fail earlier
at fetch/decode; non-hex or incorrectly sized extracted data must not reach open.

To test recovery, start with the wrong-key PNG and use MAX_ATTEMPTS=10 and
RETRY_DELAY=5. While it retries, manually restore the correct PNG. A subsequent
fresh download should unlock. Test network/service restoration similarly. Check
that credentials are not printed, attempts have delays, and temporary files are
removed. After a successful run, close image_remote_test again.

Once the mapping is inactive, detach ONLY the loop created above and clean up:

  sudo losetup -d "$loop"
  rm -f "$scratch/key" "$scratch/disk.img"
  rmdir "$scratch"

Public/dummy image experiments should use their own app/data/disposable disk.
Authenticated downloading is not revocation of bytes already downloaded: deleting
or replacing a remote image cannot invalidate an existing copy of the credential.

Remaining initramfs work
-----------------------
Build/test all binaries on Debian ARM64. Supply Pi network drivers/firmware,
IP/routes/DNS, system time for TLS, CA/NSS/TLS configuration, entropy and /dev,
/proc, /sys, /run plus writable RAM-backed TMPDIR. Account for LUKS2 PBKDF memory,
up to 64 MiB download, up to 64 MiB decoder pixels, and other process overhead.
Provision Dropbox authentication material accessible before unlocking root.

The new initramfs/ integration provides build hooks and an early boot entry;
install/configure them using INITRAMFS_VM_SETUP.txt. A nonzero local-top script exit alone is not a
guarantee boot stops: the hook must explicitly block/fail safely on a nonzero
controller result and continue only after verified unlock success. Configure the
kernel root/mapping consistently and avoid conflicting unlock/fallback handlers.
Never run test mode as an unlocking boot hook. The controller returns to the
existing boot sequence; it does not mount root or call switch_root/init.
Actual Pi ARM64/initramfs boot continuation remains target-system acceptance work.

Verification for this refactor
-----------------------------
Passed under dash and BusyBox ash on x86-64 Ubuntu WSL with the real existing
fetch/decode scripts and a strict static build of decode.c. Tests generated
dummy-key PNGs, mocked Dropbox transport and mocked cryptsetup (using temporary
mock block nodes, with no real block I/O). Verified test mode never opens a disk;
unlock passes the exact decoded bytes to cryptsetup; wrong keys fail; fetch/bad-PNG
failures never call open; a fresh wrong-then-correct image recovers on retry;
existing mappings are refused; temporary files are cleaned; stdout stays empty;
and failure logs do not contain dummy keys/tokens. No actual account credentials
were read. Real cryptsetup/LUKS and VM/Pi/initramfs tests remain to be performed.

References
----------
https://manpages.debian.org/trixie/cryptsetup-bin/cryptsetup-open.8.en.html
https://manpages.debian.org/trixie/initramfs-tools-core/initramfs-tools.7.en.html

Encrypted-root VM integration is now provided in initramfs/. See
INITRAMFS_VM_SETUP.txt for the new hooks, installation/configuration steps,
credential-exposure boundary and required cold-boot acceptance tests. The existing
controller interfaces remain unchanged; no provider adapter has been added.
