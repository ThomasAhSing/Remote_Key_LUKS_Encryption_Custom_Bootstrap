Existing VM shortcut (updated to read the image name from a local file):

sudo env BOOTSTRAP_MAX_ATTEMPTS=2 BOOTSTRAP_RETRY_DELAY=2 \
  sh ./bootstrap.sh unlock \
    ./image-name.txt "$remote_test_loop" "$remote_test_mapping"

printf 'Controller exit code: %s\n' "$?"
sudo cryptsetup status "$remote_test_mapping"

Persistent virtual-disk deployment (selected layout)
===================================================
Follow VIRTUAL_VOLUME_SETUP.txt for the full VM/device deployment. The new
volume.sh manages persistent backing-file attachment, verified unlocking,
mounting and safe shutdown. setup-volume.sh provisions NEW storage explicitly;
install-volume.sh installs normal-system boot and application dependencies.
bootstrap.sh remains the read-name/fetch/decode/cryptsetup retry controller.
No provider adapter, root encryption or initramfs integration is involved.

Lower-level controller: an existing encrypted data block device
==============================================================
Debian boots normally from its unencrypted OS partition. bootstrap.sh then
coordinates this sequence for an EXISTING LUKS2 data partition:

  read local image-name file -> authenticated Dropbox fetch -> decode -> cryptsetup

This does not encrypt or mount the OS root. A physical encrypted partition and
a LUKS disk-image file attached to a loop device both expose a block device the
controller can unlock. A loop-backed image remains useful for disposable testing;
it is not the same storage layout as a separate physical partition.

The controller does not repartition, format disks/filesystems, mount them, rotate
keys, or start applications. Mount the unlocked filesystem before storing sensitive
data. Application/service mounting and normal-boot startup policy are described
in VIRTUAL_VOLUME_SETUP.txt. The deleted option 1 initramfs hooks/tests are not required.
Existing modules retain their standalone interfaces. No provider adapter is used.

Image-name file
---------------
The first controller argument is NOW A LOCAL TEXT FILE PATH, not an image name:

  cp image-name.txt.example image-name.txt
  chmod 600 image-name.txt
  # Edit image-name.txt to contain your Dropbox PNG basename.

Example contents (the file must be outside the encrypted data volume):

  cute_dog_3.png

The file is never sourced/evaluated. read-image-name.sh reads a bounded snapshot
and returns one validated basename. Allowed format: one line, 1..1024 total bytes,
optional final LF or CRLF (UTF-8 without BOM). Spaces within a name are supported;
leading/trailing whitespace, multiple lines (even an extra blank line), NUL/control
bytes, slashes, backslashes, URLs and non-PNG extensions are rejected. Missing,
unreadable, empty, oversized, non-regular or symlink files fail the attempt.

The actual image-name.txt is ignored by Git; image-name.txt.example is tracked
and contains only an example. If you use a different selector filename, arrange
its ignore/deployment rules yourself. Recommend a root-owned mode-600 selector
and a root-owned private parent directory for unattended root operation.

On EVERY attempt the controller clears its previous name, rereads this file,
initializes/checks networking if configured, fetches fresh image bytes, decodes
and validates the result, then attempts unlock. A read failure never falls back
to a previously read name or cached image/key and does not call fetch/cryptsetup.
Changes or deletion are observed at the NEXT read. An already-running attempt
may finish using its snapshot; deletion does not cancel it or close an open volume.

To update atomically in a deployed Linux directory (avoids partially edited text):

  replacement=$(mktemp ./image-name.update.XXXXXXXXXX)
  printf '%s\n' 'another_test_image.png' > "$replacement"
  chmod 600 "$replacement"
  mv "$replacement" ./image-name.txt

Use sudo/root ownership when updating a root-managed deployed selector. Do not
store the selector inside the data filesystem whose key it helps retrieve.

Interfaces
----------
Independent selector validation (outputs a basename, not a credential):
  sh ./read-image-name.sh ./image-name.txt

Independent authenticated download (unchanged):
  sh ./fetch.sh 'cute_dog_3.png'

Controller dummy-data validation, never calls cryptsetup:
  sh ./bootstrap.sh test ./image-name.txt EXPECTED_SHA256

Controller data-volume unlocking (the volume manager calls this automatically):
  sudo sh ./bootstrap.sh unlock /etc/bootstrap-data/image-name.txt \
    /dev/disk/by-uuid/LUKS_DATA_UUID protected_data

Internal provisioning interface (called by setup-volume.sh):
  bootstrap.sh prepare-key NAME_FILE EMPTY_PRIVATE_FILE

This mode requires root and an already-created empty root-owned mode-600,
single-link regular output file. It runs the same selector/fetch/decode retry
pipeline, writes the exact 64 ASCII bytes to that file and never to stdout,
and empties the output on failure. The setup caller places it in a private
tmpfs workspace and deletes it after provisioning. Do not use a persistent
plaintext output file or treat this as LUKS raw volume-key generation.

Test mode checks the SHA-256 of the exact extracted 64 ASCII hex characters,
without a newline. Unlock mode passes those same 64 ASCII bytes to LUKS2 without
converting them into 32 binary bytes. The LUKS keyslot verifies the credential;
unlock mode does not require an expected hash. Keys are not put in shell variables,
command arguments or logs. stdout is empty in both controller modes; diagnostic
messages identify the component/category on stderr without printing the image name
or decoded data. Child diagnostics are suppressed. Empty stdout alone is not
success: always check the exit code.

Before reporting successful unlock, cryptsetup open must succeed, status must
succeed and the mapper block node must exist. Existing mappings are refused;
the controller does not treat an unrelated pre-existing mapping as authorized.
Close the intended test mapping before repeating a complete test. Use one
controller per mapping and avoid competing automatic crypttab unlock handlers.

Retry configuration and cleanup
-------------------------------
Environment variables:
  BOOTSTRAP_RETRY_DELAY=15       1..999999 seconds between failed attempts
  BOOTSTRAP_MAX_ATTEMPTS=0       0 = unlimited; otherwise 1..999999 attempts
  BOOTSTRAP_NETWORK_HOOK=        optional absolute executable path
  TMPDIR=/tmp                   absolute writable directory; prefer writable tmpfs
  LSB_DECODER=                   optional native-decoder path override

Missing/bad selector, network/service failure, failed download, corrupted image,
bad extraction, wrong test hash and wrong LUKS credential are retryable. A failed
attempt discards its data BEFORE sleeping; the next attempt starts at the selector.
Repeated identical failures are logged only when the category changes. Debian's
normal network manager supplies networking; the optional hook is only needed for
custom setups and must bound its runtime. Actual curl operations detect network,
DNS and TLS errors; the controller does not ping an unrelated internet host.

Missing executables/modules, invalid CLI/configuration, unavailable temporary
workspace or cleanup failure exit 2. Retry exhaustion exits 1. Success exits 0.
HUP/INT/TERM exit 129/130/143 and clean up. SIGKILL/power loss cannot be trapped;
use RAM-backed storage and clean abandoned directories if testing forced kills.
Signal handling may wait for a bounded child operation. An authorized mapping
opened before a later local cleanup/verification error is not automatically closed;
investigate the nonzero result and do not mount it based only on node existence.

Security scope
---------------
The selector is configuration/indirection, not authentication or encryption.
Deleting it does not guarantee the name is undiscoverable (examples, history,
backups, process arguments, or earlier copies can reveal it). Nor can deleting
or changing it invalidate a downloaded credential, stop an in-flight attempt,
close a mounted volume, or revoke a LUKS keyslot. There is no monitoring/relocking
daemon in this change. Never use removal of the selector as a remote wipe scheme.

The unencrypted OS also contains .env authentication material. Mode 600 controls
normal Linux access, not offline access to the storage. LUKS covers only the
encrypted data volume: keep sensitive application logs/cache/temp files and swap
out of plaintext storage as required by your threat model. Applications must not
silently write sensitive files into the unmounted plaintext mountpoint.

Testing
-------
See VIRTUAL_VOLUME_SETUP.txt for the selected persistent VM/device deployment.
OPTION2_SETUP.txt retains lower-level manual partition/disposable-image tests.
These include a normally booted Debian VM, a disposable LUKS image,
mounting, wrong-key tests and selector removal/change/recovery. The automated
tests in tests/bootstrap-checks.sh use dummy account data and generated PNGs;
they do not require your real .env or perform real disk I/O. Full acceptance
requires the real service and disposable LUKS test, then Debian ARM64/Pi testing.

Dependencies
------------
See BUNDLE_DEPENDENCIES.txt. The only new runtime utility for the selector module
is head -c (provided by coreutils/BusyBox). No Python/Pillow/Bash is required.
No initramfs, early-DHCP, boot blocking hook, custom cryptography or provider is used.

https://manpages.debian.org/trixie/cryptsetup-bin/cryptsetup-open.8.en.html

Verification for the selector change
------------------------------------
Passed tests/bootstrap-checks.sh under dash and BusyBox ash on x86-64 Ubuntu WSL.
Used a strict static build of the existing decode.c, generated dummy-key PNGs,
actual fetch.sh/decode.sh, mocked Dropbox/cryptsetup and temporary mock block nodes
with no real device I/O. Verified LF/CRLF/no-final-newline, literal shell-looking
names (no eval), invalid/oversized/NUL/BOM/missing/symlink/FIFO/read-error rejection,
selector-first retries, deletion after a failed fetch without stale-name reuse,
restoration and name-change recovery, test-mode isolation, secret-safe output and
cleanup. Live Dropbox, actual partition/mount and Debian ARM64/Pi acceptance are
separate target tests. The test never loads the project's real .env or selector.
