Bootstrap controller
====================

bootstrap.sh coordinates existing components; it does not implement PNG, OAuth
or cryptography. Existing fetch.sh, decode.sh and decode.c are unchanged.
IMPORTANT: fetch.sh currently takes a filename, not a shared URL. Its authenticated
Dropbox root-file interface was introduced in the earlier engineering change.

Two strictly separate modes
--------------------------
  sh ./bootstrap.sh test cute_dog_3.png EXPECTED_SHA256

Test mode calls fetch.sh, passes its returned current-attempt image to decode.sh,
validates exactly 64 ASCII hex bytes, and compares their SHA-256 digest against
the expected dummy data digest supplied by the caller. It never runs cryptsetup,
never prints extracted data, and deletes both the image and extracted test data.
Use dummy images only. This test is not production credential authorization.

  sudo sh ./bootstrap.sh unlock /dev/disk/by-uuid/LUKS_UUID root_crypt /absolute/auth-provider

Unlock mode never calls fetch.sh or decode.sh. It calls a separately provisioned,
trusted authenticated credential provider, then uses standard cryptsetup open
--type luks2 --key-file to open the device. It does not generate volume keys,
rotate keyslots, format disks, or implement custom cryptography. No extracted
public-image data enters this path. Existing mappings are refused, not assumed
authorized. After cryptsetup succeeds, status and the mapper block node must
exist before the controller reports success.

Authenticated provider contract (external, not implemented here)
---------------------------------------------------------------
  Executable absolute path, invoked without arguments.
  It must authenticate/authorize the remote request, validate HTTPS, and retrieve
  the exact raw bytes of an already authorized LUKS passphrase/keyfile.
  stdout: 1..4096 credential bytes, with no extra newline, JSON or diagnostics.
  exit 0 only for authorized, complete retrieval; nonzero for any failure.
  It must bound response size and network/service timeouts itself; the controller
  checks final size but cannot bound a provider that hangs or fills the filesystem.
  It must not reuse a stale credential after failed authorization.
  Authentication configuration and all dependencies must be available pre-unlock.
  Never log secrets or pass them as command-line arguments.

No service URL/authentication API contract has been supplied, so no production
provider is fabricated. Its implementation/deployment is still required. Do not
substitute the public image test pipeline for it. Controller diagnostics suppress
child stderr/stdout except for their explicitly captured outputs; only component
names and failure categories are logged. Credentials stay in private temporary
files and are never stored in shell variables or emitted on the command line.

Retries, networking and return values
------------------------------------
Environment configuration:
  BOOTSTRAP_RETRY_DELAY=15       seconds; integer 1..999999
  BOOTSTRAP_MAX_ATTEMPTS=0       0 = unlimited; otherwise 1..999999
  BOOTSTRAP_NETWORK_HOOK=        optional absolute executable path
  TMPDIR=/tmp                   writable absolute directory; use RAM-backed
                                /run or /tmp inside initramfs
  LSB_DECODER=                   existing decode.sh override, image tests only

Default behavior retries temporary service/network/decode/unlock failures forever,
with a delay. A repeated failure category is logged only when it changes; no
secret-bearing child output is forwarded. Every attempt uses a fresh private
directory. All previous files are removed before retry and before sleeping.
Missing executables, invalid configuration, or cleanup failures stop with exit 2.
Finite exhaustion exits 1. Success exits 0, with no stdout data. HUP/INT/TERM exit
129/130/143 and trigger cleanup. SIGKILL/power loss cannot be cleaned up in shell.
Shell signal handling can wait for a running child; providers/hooks must be bounded.

The optional network hook is called before each attempt. It must initialize/check
the intended interface, IP address, routes and DNS, and exit 0 when ready; nonzero
causes a delayed retry. Its stdout/stderr is suppressed. It must be idempotent and
bound its own runtime. Without a hook, use networking already configured by early
boot. Transport availability is determined by the actual fetch/provider operation,
not ping or an extra internet request. No new network utility is imposed by the
controller; the chosen network hook has its own dependencies.

Use one unlock controller per mapping and avoid competing crypttab handlers.
Unsuccessful credentials do not open a mapping. An authorized mapping successfully
opened before a later cleanup failure is NOT automatically closed; the caller
must treat the nonzero exit as failure to continue boot and investigate. The
controller does not close pre-existing mappings or mount anything.

Dependencies to bundle
----------------------
Common: /bin/sh (dash or BusyBox ash), mktemp -d, mkdir, rm -rf, sleep, wc -c.
Shell builtins provide printf, read/test/command, cd/pwd, trap and arithmetic.
Test mode additionally uses tr and sha256sum, and requires:
  - fetch.sh, decode.sh, ARM64 decode_lsb_native beside the controller.
  - mode-600 .env beside fetch.sh, with the existing three Dropbox entries.
  - curl, jq, stat, mv, rmdir, od, tail, tr; trusted CA bundle; DNS/NSS config.
Unlock mode additionally requires cryptsetup (LUKS2 support), id -u, the trusted
provider and all its configuration/executable/library dependencies. Test-mode
Dropbox tooling is NOT required for an unlock-only deployment.

Utilities can be BusyBox applets enabled and linked in PATH. For dynamic binaries
include their ARM64 loader, transitive libraries, symlink targets and any dlopen
modules/configuration. For cryptsetup these depend on the Debian build (libcryptsetup,
crypto/Argon2/device-mapper and other linked libraries). Inspect the actual target
binary closure rather than assuming a library list. Static decode_lsb_native
requires no separate runtime libpng/zlib. Its compiler/development libraries are
build-time only. Python/Pillow/Bash are not used.
See BUNDLE_DEPENDENCIES.txt for the existing image-module inventory.

Normally booted Debian 13 tests
------------------------------
Use the Linux filesystem, not /mnt/c where the current mount reports .env as 777.
Copy bootstrap.sh, fetch.sh, decode.sh and the native decoder into the same private
Linux directory. Populate only a dedicated dummy-test Dropbox app's .env; chmod
600 .env. Install curl, ca-certificates, jq, busybox and coreutils as needed.

Generate the digest of the exact known 64-character embedded dummy hex text:

  expected=$(printf '%s' 'YOUR_64_CHARACTER_DUMMY_HEX_TEXT' | sha256sum)
  expected=${expected%% *}
  BOOTSTRAP_MAX_ATTEMPTS=3 BOOTSTRAP_RETRY_DELAY=2 \
    dash ./bootstrap.sh test cute_dog_3.png "$expected"

No newline must be included when hashing. Repeat with busybox ash. A mismatching
digest, bad PNG or missing file must fail after 3 attempts and leave no temporary
files or stdout. Test a temporary outage, then restore the dummy service/file:
with unlimited attempts the controller should recover automatically. Do not modify
production resources. An unreachable local HTTPS proxy can simulate networking:

  HTTPS_PROXY=http://127.0.0.1:1 ALL_PROXY= NO_PROXY= \
    BOOTSTRAP_MAX_ATTEMPTS=2 BOOTSTRAP_RETRY_DELAY=1 \
    dash ./bootstrap.sh test cute_dog_3.png "$expected"

Test bad DNS/TLS via an isolated test setup; test missing dependencies using an
isolated PATH; test unavailable TMPDIR and TERM interruption. Assert stdout is
empty and stderr contains no dummy credentials. The network hook can be a dummy
executable that returns nonzero once then succeeds, to verify delayed recovery.

Independent LUKS2 test: DISPOSABLE VIRTUAL DISK ONLY
--------------------------------------------------
On a normally booted Debian test machine with loop/device-mapper support, install
cryptsetup-bin and util-linux. The following creates a new disposable image; never
substitute a real SSD or an existing device. Run sequentially and keep the variables
in the same shell. These test tools are not all controller runtime dependencies.

  scratch=$(mktemp -d)
  chmod 700 "$scratch"
  (umask 077; printf '%s' 'dummy-test-passphrase-only' > "$scratch/key")
  truncate -s 128M "$scratch/disk.img"
  loop=$(sudo losetup --find --show "$scratch/disk.img")
  sudo cryptsetup luksFormat --type luks2 --batch-mode --key-file "$scratch/key" "$loop"
  sudo cryptsetup open --type luks2 --key-file "$scratch/key" "$loop" bootstrap_dummy
  sudo cryptsetup status bootstrap_dummy
  sudo cryptsetup close bootstrap_dummy

For controller testing, create a dummy executable provider that prints only the
exact dummy passphrase with printf '%s', then run:

  cat > "$scratch/dummy-provider" <<'PROVIDER'
  #!/bin/sh
  printf '%s' 'dummy-test-passphrase-only'
  PROVIDER
  chmod 700 "$scratch/dummy-provider"
  sudo env BOOTSTRAP_MAX_ATTEMPTS=2 BOOTSTRAP_RETRY_DELAY=1 \
    sh ./bootstrap.sh unlock "$loop" bootstrap_dummy "$scratch/dummy-provider"

When copying the heredoc, remove this document's two-space indentation from all
its lines (especially #!/bin/sh and the terminating PROVIDER).

Verify status, close the dummy mapping, then try a provider with wrong bytes:
controller must exit nonzero and cryptsetup status bootstrap_dummy must fail.
Try a provider failing once then succeeding, and one that always fails. A zero-byte
provider must never cause an interactive password prompt. Do not print real keys.
After ALL tests close bootstrap_dummy if opened, then detach only the loop created
above with sudo losetup -d "$loop". Remove the known scratch files and directory.
If any step fails, inspect/clean up before continuing; do not blindly run later steps.

Remaining initramfs integration and acceptance
---------------------------------------------
Build decoder/dependencies for Debian ARM64. Include network drivers/firmware,
kernel dm-crypt/device-mapper and needed crypto modules, entropy devices, usable
system time, CA/DNS configuration, /dev, /proc, /sys, /run and writable RAM-backed
TMPDIR. LUKS2 PBKDF memory needs must fit the Pi. Configure an authenticated provider.

Install an initramfs-tools build hook to copy actual binaries/library closure and
configuration, and an ordered boot hook before root mounting. Do not assume that
a local-top script's nonzero exit automatically prevents boot: the integrating
hook must explicitly block/fail safely when controller unlock mode returns nonzero,
and continue only on its exit 0 with the intended mapping. Set the kernel root
and mapping name consistently. Disable conflicting automatic/password fallback
paths if policy requires remote authorization exclusively. Do not invoke test mode
as an unlock boot hook. The controller itself does not call switch_root or init;
successful unlock returns control to the existing boot sequence.

Actual Debian 13 ARM64, initramfs, provider authorization and normal boot continuation
require target-system tests. They cannot be established by x86-64 WSL mock tests.
No boot configuration or real encrypted disk is modified by this deliverable.

Verification performed for this change
---------------------------------------
Tested under Debian dash and a temporarily unpacked BusyBox ash on x86-64 Ubuntu
WSL, with BusyBox applets in PATH for the ash run. Used existing fetch.sh and
decode.sh, a strict static build of the existing decode.c, a generated PNG encoding
64 dummy hex characters, and a mocked Dropbox transport with dummy credentials.
Passed: successful end-to-end image test, one failed authentication request then
automatic recovery, persistent network failure/exhaustion, corrupt downloaded
content, expected-data mismatch, invalid retry settings, temporary cleanup, and
empty stdout. No actual credentials were read, and no packages were installed.
Additional dash checks with isolated dummy modules passed network-hook recovery,
TERM exit/cleanup and failure to create a temporary workspace.
Real cryptsetup mapping/disposable-loop tests and initramfs/ARM64 boot tests were
not executed here; use the target-machine instructions above.

References
----------
https://manpages.debian.org/trixie/cryptsetup-bin/cryptsetup-open.8.en.html
https://manpages.debian.org/trixie/cryptsetup-bin/cryptsetup-isLuks.8.en.html
https://manpages.debian.org/trixie/initramfs-tools-core/initramfs-tools.7.en.html
