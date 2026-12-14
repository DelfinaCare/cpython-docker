# CPython from source

A multi-stage Docker build that compiles CPython **and every C library it
links against** from source. Compilation happens on `debian:trixie-slim`;
the result ships on `gcr.io/distroless/base-nossl-debian13`, which has glibc
and a few files in `/etc`, but no shell, no package manager and no OpenSSL.
Both bases are digest-pinned. It supports CPython 3.14 and newer, on
`linux/amd64` and `linux/arm64`, as the default build and as the
[free-threaded build](#free-threaded-builds) (`--disable-gil`, PEP 703).

Tcl/Tk (`tkinter`, IDLE, `turtle`), `_ios_support` and the CPython test
suite are left out.
Every other stdlib extension module is built; the build fails if one of them
can't be.

## Build

```bash
# Single image, native platform, default CPython (3.14)
docker buildx build -t python-from-source:3.14 .

# All CPython versions in docker-bake.hcl, amd64 + arm64
IMAGE=registry.example.com/python docker buildx bake --push

# Smoke tests (native platform, every CPython version and build)
docker buildx bake test

# Free-threaded build (python3.14t, no GIL)
docker buildx build --build-arg PYTHON_FREETHREADED=true -t python-from-source:3.14-ft .
docker buildx bake python-3_14-ft

# Fast iteration: skip PGO + LTO (several times faster to build, slower interpreter)
docker buildx build --build-arg PYTHON_OPTIMIZE=false .
```

Building for the other architecture runs under QEMU emulation
(`docker run --privileged --rm tonistiigi/binfmt --install arm64`). That
works, but a PGO build of CPython under emulation is very slow. For CI,
build each platform on a native runner and merge the manifests, or use a
multi-node buildx builder (`docker buildx create --append` with an arm64
node).

## What's built

| Library   | Build arg(s)                 | Provides                         |
|-----------|------------------------------|----------------------------------|
| OpenSSL   | `OPENSSL_*`                  | `ssl`, `hashlib`                 |
| zlib      | `ZLIB_*`                     | `zlib`, `gzip`, `zipfile`        |
| bzip2     | `BZIP2_*`                    | `bz2`                            |
| xz        | `XZ_*`                       | `lzma`                           |
| zstd      | `ZSTD_*`                     | `compression.zstd`               |
| libffi    | `LIBFFI_*`                   | `ctypes`                         |
| SQLite    | `SQLITE_*`                   | `sqlite3`, `dbm.sqlite3`         |
| expat     | `EXPAT_*`                    | `xml.parsers.expat`, `xml.etree` |
| mpdecimal | `MPDECIMAL_*`                | `decimal` (C accelerator)        |
| ncurses   | `NCURSES_*`                  | `curses`, `curses.panel`         |
| readline  | `READLINE_*`                 | `readline` (REPL line editing)   |
| gdbm      | `GDBM_*`                     | `dbm.gnu`, `dbm.ndbm`            |
| libuuid   | `UTIL_LINUX_*`               | `uuid` (C accelerator)           |
| pip       | `PIP_*`                      | installed from the upstream wheel|
| CA certs  | `CACERT_*`                   | Mozilla bundle from curl.se      |
| Runtime base | `RUNTIME_IMAGE` (digest-pinned) | glibc (distroless)        |
| Build base   | `BUILD_IMAGE` (digest-pinned)   | compiler toolchain; also the source of `libgcc_s`, `libstdc++`, `ldconfig` and the `C.UTF-8` locale (see below) |

`PYTHON_VERSION` / `PYTHON_SHA256` select the CPython release, and
`PYTHON_FREETHREADED` the default or free-threaded build.

Notes:

* OpenSSL is the 3.5 LTS line (supported until 2030).
* zlib is the full build, including its `gz*` file API and
  `compress()`/`uncompress()`, so anything else that links this
  `libz.so.1` (such as a manylinux wheel, which PEP 600 allows to use the
  system libz) gets the complete API.
* Only the shared libraries go into the final image. No headers, static
  libraries or CLI tools from the dependencies are included. CPython's own
  headers and `python3-config` are kept so a C compiler is the only thing
  needed to build extensions with pip.
* Everything is linked with an rpath of `/usr/local/lib`, so library
  loading never depends on the linker cache. `tests/check_libs.py` enforces
  this.
* Four things are copied unchanged from the Debian build image, because
  distroless `base-nossl` doesn't have them:
  * `libgcc_s.so.1` and `libstdc++.so.6`. The manylinux policy treats both
    as system libraries that wheels link against but must not bundle, so
    C/C++ wheels from PyPI (numpy, pyarrow, ...) won't import without them.
  * `ldconfig` (statically linked), with Debian's `/etc/ld.so.conf`, which
    lists `/usr/local/lib`. The last step of the runtime stage,
    `RUN ["/sbin/ldconfig"]`, builds `/etc/ld.so.cache`.
    `ctypes.util.find_library()` runs `/sbin/ldconfig -p` directly, not
    through a shell, so this is all it needs.
  * The compiled `C.UTF-8` locale (`/usr/lib/locale/C.utf8`, also part of
    `libc-bin`), which the image's `LANG=C.UTF-8` refers to. glibc doesn't
    build it in, so without it `setlocale()` fails and C code (readline,
    curses, `strcoll`, ...) runs in the ASCII `C` locale.

  These have no version `ARG`s of their own; they're updated by bumping the
  `BUILD_IMAGE` digest.
* The CA bundle replaces the one distroless ships at
  `/etc/ssl/certs/ca-certificates.crt`, which is where the image's
  `SSL_CERT_FILE` points. That leaves one bundle in the image, versioned
  here.
* Each library is compiled with `-fstack-protector-strong`,
  `-fstack-clash-protection`, `_FORTIFY_SOURCE=2` and full RELRO.
* **linux/amd64 targets x86-64-v3** (`-march=x86-64-v3`): AVX2, BMI2, FMA
  and MOVBE, i.e. Intel Haswell (2013) / AMD Zen 1 and newer. The image
  won't run on older x86 CPUs, some low-end Atom/Celeron/Pentium parts, or
  emulators and VMs that hide AVX2; there it dies with "Illegal
  instruction". Every binary also carries the `x86-64-v3` ISA marker
  (`-Wl,-z,x86-64-v3`, shown by `readelf -n` as "x86 ISA needed"). Don't
  rely on it to fail cleanly: with AVX2 masked via `GLIBC_TUNABLES`, Debian's
  glibc 2.41 still loaded the binaries. Its use here is to prove that
  `LDFLAGS` reached every link (see Tests). CPython records the flag in
  `sysconfig`, so C extensions pip compiles in this image target v3 too.
  arm64 builds are unaffected. To change it, override both build args, e.g.
  `--build-arg X86_64_CFLAGS=-march=x86-64-v2 --build-arg X86_64_LDFLAGS=-Wl,-z,x86-64-v2`,
  or set both to `""` for the plain x86-64 baseline.

## Updating a dependency

### With the updater

```bash
pip install --require-hashes -r scripts/requirements.txt   # sigstore, to verify CPython

scripts/update-deps.py                  # update everything that's out of date
scripts/update-deps.py --check          # report only; exits 1 if anything is outdated
scripts/update-deps.py --verify-pins    # re-verify everything currently pinned (CI)
scripts/update-deps.py --refresh-keys   # re-fetch the pinned signing keys
scripts/update-deps.py --only openssl,zlib
scripts/update-deps.py --skip python-3.15
```

It needs Python 3.9+ and `git`, plus `gpg`/`gpgv` and the `sigstore`
package (in the same Python that runs the script) for signature checks. For
each dependency it finds the newest stable upstream release, downloads it,
verifies it, and rewrites the `ARG`s in the `Dockerfile` (and CPython's
entries in `docker-bake.hcl`). Then review `git diff` and run
`docker buildx bake test`.

| Dependency | Where versions come from | Signature (signer pinned) | Checksum published upstream |
|------------|--------------------------|---------------------------|-----------------------------|
| OpenSSL | GitHub tags, **same major.minor line** (3.5 LTS); newer lines are reported, not adopted | GPG, OpenSSL release key | `.sha256` |
| zlib | GitHub tags | GPG, Mark Adler | zlib.net |
| bzip2 | sourceware.org listing | GPG, Mark Wielaard | — |
| xz | GitHub tags | GPG, Lasse Collin | — |
| zstd | GitHub tags | GPG, Zstandard release key | `.sha256` |
| expat | GitHub tags | GPG, Sebastian Pipping | — |
| ncurses | ftp.gnu.org | GPG, Thomas E. Dickey | — |
| readline (and its patches) | ftp.gnu.org | GPG, Chet Ramey | — |
| gdbm | ftp.gnu.org | GPG, Sergey Poznyakoff | — |
| util-linux | kernel.org listing | GPG, Karel Zak (over the uncompressed tar) | `sha256sums.asc` |
| CPython | python.org API, **within each minor** in `docker-bake.hcl`; a new final minor is reported, not added | Sigstore, the release manager's identity | python.org API |
| SQLite | sqlite.org download page | — | SHA3-256 on the download page |
| mpdecimal | bytereef.org download page | — | download page |
| pip | PyPI | — | PyPI |
| CA bundle | curl.se | — | `.sha256` |
| libffi | GitHub tags | — | — (only the pinned sha256: trust on first download) |
| base images | registry | — | the digest itself |

Any mismatch or bad signature is an error: that dependency is left
untouched and the script exits 2.

#### How signers are pinned

`keys/trust.json` is the trust policy. For each GPG-signed project it lists
the primary-key fingerprints allowed to sign it, where the key is published,
and how the fingerprint was cross-checked. For each CPython minor it lists
the release manager's Sigstore identity and OIDC issuer, as published at
<https://www.python.org/downloads/metadata/sigstore/>. The key material
itself is checked in as `keys/<project>.asc`.

* A signature is accepted only if `gpgv`, given **only that project's key**,
  reports a good signature whose primary key is one of that project's
  pinned fingerprints. A signature from any other key fails, including
  another project's maintainer or a subkey added under a different primary
  key. So does an expired or revoked key.
* CPython's `.sigstore` bundle must verify with `sigstore verify identity`
  for the pinned identity and issuer.
* Checksums are still checked when upstream publishes them. They come from
  the same server as the download, so they catch corruption, while the
  signatures catch a compromised server.

Changing `trust.json` is a trust decision and belongs in a reviewed PR:
cross-check a new fingerprint against at least two independent sources (the
maintainer's site, the project's repository, release announcements, or
Debian's `debian/upstream/signing-key.asc`) and record them in `checked`.
That's what makes a change of signer visible. The xz backdoor in 2024
shipped in releases signed by a newly added maintainer, and a pin on the
previous signer would have stopped the update for review.

`--refresh-keys` re-fetches every key from its `key_source` and rewrites
`keys/<project>.asc` (keeping only the pinned primary keys), printing what
changed: new subkeys, new expiry dates, revocations, user IDs. It never
changes the fingerprints; it fails if a source no longer contains a pinned
key. It also compares the CPython identities in `trust.json` with
python.org's table. Run it when a key is about to expire or a signature
check fails because of expiry. The expat key currently expires 2026-12-28
and the xz key 2027-02-10.

#### In CI

* `--verify-pins` re-downloads everything currently pinned. It checks the
  bytes against the pinned sha256 and every signature and checksum above,
  plus the readline patches' signatures, that the base-image digests still
  resolve, and that they carry the same glibc. It exits 1 on any failure, **including a signature it
  couldn't check** because `gpg`/`gpgv` or `sigstore` is missing. Run it on
  every PR that touches the `Dockerfile`, `docker-bake.hcl`, `patches/` or
  `keys/`: it catches a version or sha256 edited by hand without the
  updater.
* `--check` exits 1 when something is out of date. Run it on a schedule to
  open an issue or PR.
* Docker Hub rate-limits anonymous registry requests per IP. On shared CI
  runners, set `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` (a read-only
  access token).

#### Also kept in sync

* **readline patches.** GNU ships readline fixes as numbered patches
  (`readline83-001`, ...), not as new tarballs. The updater mirrors the
  patches for the pinned version into `patches/readline/`, checking each
  one's signature against the readline key, and removes those for other
  versions; the readline stage applies them in order. 8.3 has six so far,
  fixing crashes in redisplay and signal handling.

Limits: util-linux's first release of a series (`2.43`, without a third
number) is skipped with a note, because the Dockerfile derives the download
directory from an `x.y.z` version. ncurses only publishes full releases; its
weekly development patches aren't tracked. libffi publishes no signature or
checksum.

### By hand

Each dependency is a pair of `ARG`s at the top of the `Dockerfile`:

```dockerfile
ARG OPENSSL_VERSION=3.5.9
ARG OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
```

Change both values and rebuild. Downloads use `ADD --checksum`, so a wrong
hash fails the build. To compute the hash:

```bash
curl -fsSL <url> | sha256sum
```

Where upstream publishes a checksum, compare against it (OpenSSL and zstd
publish `.sha256` files; SQLite lists SHA3-256 on its download page). You
can also override a version for a one-off build without editing the file:

```bash
docker buildx build \
  --build-arg OPENSSL_VERSION=3.5.10 \
  --build-arg OPENSSL_SHA256=<sha256> .
```

Rules of thumb for each library:

* **SQLite**: `SQLITE_VERSION` is the encoded form (3.54.1 → `3540100`).
  `SQLITE_YEAR` is the directory on sqlite.org it was released under.
* **expat**: the GitHub tag (`R_2_9_0`) is derived from `EXPAT_VERSION`.
* **util-linux**: use the full `x.y.z` version; the `vx.y` directory is
  derived from it.
* **CPython**: final releases only. Also bump the matching entry in
  `docker-bake.hcl`. To add a new minor version, add an entry there.
* **Adding a new library**: call `package-metadata` at the end of its
  stage with its NVD CPE (look it up at
  <https://nvd.nist.gov/products/cpe/search>), and add it to `EXPECTED` in
  `tests/check_metadata.py`.
* **Base images**: `docker buildx imagetools inspect <image>` prints the
  current index digest. Keep `BUILD_IMAGE` and `RUNTIME_IMAGE` on the same
  Debian release: the binaries are compiled against the build image's glibc,
  so the runtime image's glibc can't be older. Beyond that, both digests
  must carry the same Debian glibc build: `libc6` comes from `RUNTIME_IMAGE`
  but `libc-bin` (ldconfig, the C.UTF-8 locale) comes from `BUILD_IMAGE`,
  and `tests/check_metadata.py` fails if their versions differ. distroless
  rebuilds as soon as Debian publishes a glibc fix, while `debian:trixie-slim`
  can take days to follow. `scripts/update-deps.py` therefore updates the two
  together: `BUILD_IMAGE` moves to the newest digest, and `RUNTIME_IMAGE` to
  the newest distroless build whose `libc6` matches it on every platform
  (it reads both images' dpkg databases from the registry). A newer
  `RUNTIME_IMAGE` waits, with a note in the report, until `debian:trixie-slim`
  catches up, and a pin that doesn't match is moved back to one that does.
  `--verify-pins` (and so CI) fails if the pinned digests' glibc differ.
  (`base-nossl` without a
  suffix currently points at `base-nossl-debian13`; the explicit tag keeps
  it from silently moving to a new release.)

## CI/CD (GitHub Actions)

| Workflow | Trigger | What it does |
|----------|---------|--------------|
| `.github/workflows/test.yml` | pull requests, pushes to `main` | `update-deps.py --verify-pins`, then builds and tests every CPython version and build (default and free-threaded) on every platform, with aggressive caching |
| `.github/workflows/release.yml` | Mondays 9:02 AM Pacific, or by hand on `main` | unless `main` is already released: builds from scratch on native runners, pushes multi-arch images to GHCR, publishes a GitHub release with SBOMs |
| `.github/workflows/cleanup.yml` | Tuesdays 9:02 AM Pacific, or by hand (dry run by default) | deletes the images of failed release attempts once they're a week old |
| `.github/workflows/update-deps.yml` | daily, or by hand | runs the updater and opens a PR; refreshes the pinned signing keys in a separate PR |
| `.github/dependabot.yml` | weekly | updates the actions used by the workflows |

Every action is pinned to a full commit SHA, with its version in a comment;
Dependabot updates both. The CPython versions, builds and platforms come
from the `python` group in `docker-bake.hcl` (`.github/scripts/plan.sh`), so
adding a version there adds it, in both builds, to CI and releases.

### Releasing

The Release workflow runs every Monday at 9:02 AM Pacific time. To release
sooner, run it on `main`: **Actions > Release > Run workflow**, or

```bash
gh workflow run release.yml --ref main
```

Don't push tags by hand: a release's tag is created when the release is
published. Every run does the same thing, so it's always safe to run it
again, and a Monday with nothing new to release does nothing:

1. If the commit already has a published release, it skips to `promote`
   (below).
2. It deletes the draft releases of earlier attempts that never published.
   Drafts have no git tag, so no tag is ever deleted.
3. It makes a draft release for the commit, named after the current date in
   UTC: `v2026.10.29`. If that day already has a release it adds a suffix:
   `v2026.10.29-1`, `v2026.10.29-2`, and so on.

So to retry a failed release, run the workflow again. Only one release runs
at a time.

The repository should have **release immutability** turned on (Settings >
General > Releases). Publishing then locks the release's tag and assets:
the tag can't be moved or deleted, and its name can't be reused. The
`release` job warns if a release it published isn't immutable.

For each CPython version in `docker-bake.hcl` and each platform, a job on a
native runner (`ubuntu-24.04` for amd64, `ubuntu-24.04-arm` for arm64; no
QEMU) does the following, first for the default build and then for the
free-threaded build:

1. Builds the runtime image with `--no-cache --pull` and no cache import
   (the free-threaded build instead reuses the layers the default build just
   produced in this job, and nothing else, so only its CPython and pip stages
   are built), and pushes it **by digest only** to a staging package,
   `ghcr.io/<owner>/<repo>-staging`. It carries BuildKit provenance (`mode=max`)
   and SBOM attestations.
2. Builds the `-shell` image in the same job, on top of the layers step 1
   just built, and pushes it by digest too. It then checks that the `-shell`
   image's layers are the release image's plus exactly one. (The build isn't
   bit-for-bit reproducible, so a separate build would not share them.)
3. Runs the `test` stage on top of each. That reuses the layers just built,
   in the same job, and nothing older, so it tests exactly what was pushed.
4. Generates SPDX and CycloneDX SBOMs of both pushed images with Syft
   (`+sbom-cataloger`, so the per-library SBOMs embedded in the image are
   included).

Finally it checks that the two builds' release images have the same layers
below CPython's: every C library layer is the same blob in the default and
`-ft` images. (The steps for one build are in
`.github/actions/build-flavor`.)

Once every platform of a version and build has passed, `merge` combines the
per-platform images into one multi-arch image in the staging package,
tagged with the release. Nothing reaches the real package until every
image has passed: `release` copies them there, with the same digests, just
before publishing. The tags that move are only moved by `promote`, once the
GitHub release is published:

| Tag | Meaning |
|-----|---------|
| `ghcr.io/<owner>/<repo>:3.14.10-2026.10.29` | this release; never reused once the release is published (for an extra guarantee, pin the digest from the release notes) |
| `ghcr.io/<owner>/<repo>:3.14.10` | latest release of 3.14.10 (moves) |
| `ghcr.io/<owner>/<repo>:3.14` | latest release of 3.14 (moves) |

Each version is also published as a `-shell` image (the `runtime-shell`
target): the release image plus one layer with Debian's `dash` as `/bin/sh`,
taken from the build image with its dpkg record so scanners see it. dash
needs only libc. It is just a shell: `cd`, `echo`, `test` and the other
builtins work, but there is no `ls`, `cp`, `rm` or other coreutils. Every
other layer is shared with the release image:

| Tag | Meaning |
|-----|---------|
| `ghcr.io/<owner>/<repo>:3.14.10-shell-2026.10.29` | this release; never reused once the release is published |
| `ghcr.io/<owner>/<repo>:3.14.10-shell` | latest release of 3.14.10 (moves) |
| `ghcr.io/<owner>/<repo>:3.14-shell` | latest release of 3.14 (moves) |

Each version is also built [free-threaded](#free-threaded-builds), in the same
job and on the same dependency layers, and published with `-ft` after the
version, in both variants:

| Tag | Meaning |
|-----|---------|
| `ghcr.io/<owner>/<repo>:3.14.10-ft-2026.10.29` | this release, free-threaded; never reused once the release is published |
| `ghcr.io/<owner>/<repo>:3.14.10-ft`, `:3.14-ft` | latest free-threaded release of 3.14.10 / 3.14 (move) |
| `ghcr.io/<owner>/<repo>:3.14.10-ft-shell-2026.10.29` | this release, free-threaded, with `/bin/sh` |
| `ghcr.io/<owner>/<repo>:3.14.10-ft-shell`, `:3.14-ft-shell` | latest free-threaded `-shell` release of 3.14.10 / 3.14 (move) |

The `-shell` images contain Debian's `dash` package, taken unchanged from the
build image. It has its own CVEs, which scanners will report against these
images; Debian's tracker has the current list:
<https://security-tracker.debian.org/tracker/source-package/dash>. Fixes
arrive when `BUILD_IMAGE` is bumped to a Debian image that contains them. If
you need the smallest scan surface, use the release image, which has no shell.

Then `release` copies every image from staging to the real package under
its release tag, checking each keeps its digest. It collects every job's
SBOMs, the `vex/` statements and a `SHA256SUMS` file, uploads them to the
draft release, and only then publishes it, which creates the tag at the commit that was built. Immutable
releases need it in that order: a published release can't gain or change
assets. The release notes list the image digests and every pinned version.
A failed attempt's draft is deleted by the next run, which may reuse its
name and overwrite its staging images. **Re-run failed jobs** also
works: it fills the same draft.

The Cleanup workflow deletes a failed attempt's images every Tuesday, once
they're a week old, so there's a week to inspect them first. It deletes
every staging image older than a week (a published release's images are
already in the real package), and real-package images whose only tags
belong to a release that was never published, like `3.14.10-2026.11.21`
when there's no `v2026.11.21`. Their platform images and attestations go
too, unless a kept image still refers to them. Run by hand, it only lists
what it would delete unless **Dry run** is unchecked.

Finally, `promote` points `3.14.10` and `3.14` (and their `-shell`, `-ft`
and `-ft-shell` tags) at the published release's images, keeping the same
digest. It also runs when the commit was already released, so if it fails,
the next run (at the latest, the next Monday) fixes it.

### PR caching

The Test workflow caches in the GitHub Actions cache, with one scope per
CPython version, build, platform and variant (`mode=max`, so every
intermediate stage is cached). Each job also reads the other scopes for its
platform, because the dependency stages are shared by every version and
build. Pushes to `main` run it too, which keeps PRs warm, since a PR can
read its base branch's caches. With a warm cache, a PR that touches nothing
in the build is mostly cache hits. A dependency bump rebuilds that library
and CPython (with PGO, once per build), as a local build would. The
`ccache` and apt cache mounts aren't persisted between runs. Repositories
get 10 GB of Actions cache by default, and old entries are evicted beyond
that; the free-threaded builds roughly double what the scopes hold.

### The updater's Python dependencies

`scripts/requirements.txt` is a hash-pinned lock (all 29 packages) of
`scripts/requirements.in`, which CI installs with `--require-hashes`. To
update it, edit `requirements.in` and regenerate with Python 3.13 (the
version CI uses):

```bash
pip install pip-tools
cd scripts && pip-compile --generate-hashes --allow-unsafe --strip-extras \
  --no-emit-index-url --output-file requirements.txt requirements.in
```

## Caching

* Every dependency is its own stage, built from a shared `builder` stage.
  BuildKit builds them in parallel. A version bump invalidates only that
  stage, any stage that links against it (only `readline` depends on
  `ncurses`), and the CPython stage.
* Downloads are content-addressed (`ADD --checksum`), so they're reused
  across builds, stages and branches.
* The CPython source is unpacked before the dependencies are copied in, so a
  dependency bump doesn't redo that step either.
* In the final image, each library is a separate `COPY --link` layer. A
  bump replaces only that library's layer and the CPython layer; registries
  and clients reuse the rest. `--link` layers don't depend on the base, so a
  base-image digest bump doesn't force them to rebuild.
* pip is installed from the upstream wheel in its own stage, and lands in
  its own final layer, so a pip bump doesn't rebuild CPython.
* The runtime stage is the base plus one `COPY --link` layer per
  component. Its only `RUN` is the exec-form `ldconfig` at the end, since
  distroless has no shell. That few-KB `/etc/ld.so.cache` layer is rebuilt
  whenever anything changes.
* Compilation uses a `ccache` cache mount, which speeds up rebuilds when a
  stage is invalidated but most of its sources haven't changed (for
  example, CPython after a dependency bump).
* In CI, persist the BuildKit cache between runs, e.g.
  `--cache-to type=registry,ref=<repo>:buildcache,mode=max` and
  `--cache-from type=registry,ref=<repo>:buildcache`. `mode=max` matters:
  it exports the intermediate dependency stages too. Cache mounts (ccache,
  apt) are not exported; they only help on persistent builders.

## Optimization

* **CPython** is built with PGO and LTO (`--enable-optimizations --with-lto`),
  which is CPython's documented recommendation for best performance. With
  GCC, configure then also adds `-fno-semantic-interposition`, which matters
  because libpython is a shared library here. CPython compiles at its own
  `-O3`. The builder's `CFLAGS` carry `-O2`, which is dropped for CPython
  because a later `-O` would override CPython's. `tests/check_metadata.py`
  checks the effective level and, for optimized builds, that PGO and LTO
  were really used.
* **Libraries** build at their upstream's chosen level: `-O3` for OpenSSL,
  zlib, zstd and libffi; `-O2` (the autoconf default) for the rest. Setting
  `CFLAGS` replaces those defaults, so the builder passes `-O2` and the
  `-O3` projects' stages raise it.
* Not used: `--enable-bolt` (documented as experimental) and
  `--with-tail-call-interp`, which needs Clang 19+ while everything here
  builds with Debian's GCC.

### Image compression

Release images are pushed with **zstd level 3** layer compression
(`compression=zstd,compression-level=3,force-compression=true`, with OCI
media types). That's set in `release.yml`, and in `docker-bake.hcl` for
`bake --push`. `force-compression` re-compresses the distroless base layers
too, so every layer is zstd. For linux/amd64 that makes the image about
21% smaller than with gzip (28.7 MB vs 36.1 MB compressed), and zstd is
generally faster to decompress. To pull them you need Docker Engine 23+ or containerd
1.5+ (and a recent Podman, Kubernetes runtime or scanner). Older clients
can't pull the image.

## Build args for CPython and the CPU baseline

| Arg                      | Default | Meaning                                  |
|--------------------------|---------|------------------------------------------|
| `PYTHON_OPTIMIZE`        | `true`  | `--enable-optimizations --with-lto`      |
| `PYTHON_FREETHREADED`    | `false` | `true`: the free-threaded build (`--disable-gil`); see [Free-threaded builds](#free-threaded-builds) |
| `PYTHON_CONFIGURE_EXTRA` | empty   | extra `./configure` flags                |
| `X86_64_CFLAGS`          | `-march=x86-64-v3` | extra compiler flags for linux/amd64 (all libraries and CPython) |
| `X86_64_LDFLAGS`         | `-Wl,-z,x86-64-v3` | extra linker flags for linux/amd64; marks the required ISA level |

## Tests

The `test` stage runs on top of the runtime image:

* `tests/check_libs.py` runs the dynamic loader's `--list` mode (what
  `ldd` wraps) on every ELF file under `/usr/local`, plus `libgcc_s` and
  `libstdc++`. It fails if any
  dependency is missing, or if a library we built resolves from outside
  `/usr/local/lib`.
* `tests/smoke_test.py`:
  * imports every module in `sys.stdlib_module_names`, except Windows/macOS
    modules, and checks that the parts left out on purpose are absent;
  * checks that each library's runtime-reported version matches its pinned
    build arg, and that it was mapped from `/usr/local/lib`;
  * exercises each library: a TLS context loads the CA bundle, compression
    round-trips, SQLite FTS5, ctypes calls, the three dbm backends, uuid1,
    curses terminfo, and pip;
  * checks that `ctypes.util.find_library()` works and that `libgcc_s` and
    `libstdc++` load, and exercises the paths where glibc uses `libgcc_s`:
    daemon threads at interpreter exit and `faulthandler` C-stack dumps;
  * checks that the interpreter is the build `PYTHON_FREETHREADED` asked for
    (`Py_GIL_DISABLED`, `sys.abiflags`), that `python`, `python3` and
    `python3.X` (and `python3.Xt`) all run it, and, in the free-threaded
    build, that the GIL is still off after importing the whole stdlib.

* `tests/check_metadata.py` checks that every ELF file under `/usr/local`
  carries a package note at the pinned version, that there's one SBOM file
  per component with matching versions, and that the copied Debian files
  have dpkg records (see "Scanning and SBOMs"), with every package built
  from Debian's `glibc` source at the runtime's `libc6` version. On x86_64
  it also checks
  that every one of those files carries the ISA marker from
  `X86_64_LDFLAGS`, which catches any build system that ignores `LDFLAGS`.

The tests use `RUN ["python3", ...]` exec form, since there's no shell.

## Scanning and SBOMs

Without help, scanners only see the distroless Debian packages and pip.
CPython and the libraries built here aren't Debian packages, so the image
records them three ways:

| Metadata | Where | Read by |
|----------|-------|---------|
| ELF package notes ([systemd spec](https://systemd.io/ELF_PACKAGE_METADATA/)): name, version, license, NVD CPE | a `.note.package` section in every `.so`/executable | Syft and Grype, **by default** |
| One CycloneDX SBOM per component: purl, exact NVD CPE, license, source URL and sha256 | `/usr/local/share/sbom/<name>.cdx.json` | Syft with `--select-catalogers +sbom-cataloger` |
| dpkg records for `libgcc-s1`, `libstdc++6`, `libc-bin` (they really are Debian packages) | `/var/lib/dpkg/status.d/` | Trivy, Syft, Grype, by default |

Every stage records its own metadata through the `package-metadata` helper
in the `builder` stage, so it lives in that component's layer and changes
only when that component does.

What each tool gets:

* **Grype, most accurate**: generate the SBOM with Syft's SBOM reader on,
  then scan it:

  ```bash
  syft scan <image> --select-catalogers +sbom-cataloger -o syft-json > sbom.json
  grype sbom:sbom.json --vex vex/util-linux.openvex.json --vex vex/sqlite.openvex.json
  ```

  Every library is matched on its exact NVD CPE. Each source-built library
  shows up twice in that SBOM, once from its ELF note and once from its
  SBOM file; that's expected. The SBOM reader also picks up the SBOMs pip
  ships for its vendored packages.
* **`grype <image>` / `syft <image>` with defaults**: every component is
  listed, from the ELF notes. Syft builds CPEs from the package name and
  ignores the note's `appCpe`, so vulnerability matching only works where
  the name equals NVD's vendor and product: openssl, zlib, sqlite, python
  and util-linux. xz (`tukaani:xz`), expat (`libexpat_project:libexpat`),
  zstd (`facebook:zstandard`), bzip2, libffi, ncurses and readline need the
  SBOM route above to be matched.
* **Trivy** only sees the dpkg records. It reads embedded CycloneDX files,
  but drops components that aren't in an ecosystem it has advisories for,
  and it deliberately doesn't do NVD CPE matching. So no metadata can make
  Trivy report CVEs in libraries built from source. Use Grype for those.
* gdbm and mpdecimal aren't in NVD's CPE dictionary at all; they're listed
  but have no CPE.
* Distroless's dpkg record for `ca-certificates` stays in the image, even
  though the bundle file itself is ours. Scanners report Debian's version
  for it; `/usr/local/share/sbom/cacert.cdx.json` records the real one.

### VEX: CVEs that don't apply

Scanners match on name and version, so they can't tell when a build leaves
out the vulnerable code. `vex/` holds [OpenVEX](https://openvex.dev)
statements for those cases; pass them to Grype with `--vex` (repeat the
flag for several files). Matching findings are hidden, or shown
as "suppressed by VEX" with `--show-suppressed`.

| File | CVE | Why it doesn't apply |
|------|-----|----------------------|
| `vex/util-linux.openvex.json` | CVE-2026-3184 (`login -h` hostname canonicalization) | only libuuid is built from util-linux; `login` is neither compiled nor shipped |
| `vex/util-linux.openvex.json` | CVE-2026-53613 (restricted `mount` target race, legacy `mount(2)` path) | only libuuid is built from util-linux; neither `mount`/`umount` nor libmount is compiled or shipped, and the base image has none |
| `vex/sqlite.openvex.json` | CVE-2026-119586 (`.recover` output in the `sqlite3` shell carries injected dot-commands) | only `libsqlite3.so.0` is shipped; the `sqlite3` shell is not, and the library doesn't contain the recover extension |

Rules for adding one:

* Only use `not_affected` when something in this repo guarantees it, and
  add a test that fails if that ever stops being true. For util-linux,
  the build stage fails if it compiles anything other than libuuid, and `tests/check_metadata.py` checks that libuuid is the only
  file it ships and that no `login`, `mount`, `umount` or libmount exists
  anywhere in the image. For SQLite, `tests/check_metadata.py` checks that
  `libsqlite3.so.*` is the only file it ships, that no `sqlite3` executable
  exists, and that the library exports no `sqlite3_recover_*` symbols.
* Use the component's purl without a version as the product
  (`pkg:generic/sqlite`), so the statement survives version bumps. Grype
  matches it against both the ELF-note and SBOM entries. Grype didn't match
  a statement with the image as the product and the library nested under it,
  because that depends on the image's exact name.
* Trivy also takes `--vex`, but it doesn't see the libraries built here, so
  this only matters there for statements about Debian packages.

## Free-threaded builds

Every version is also built with `PYTHON_FREETHREADED=true`, which configures
CPython with `--disable-gil` (PEP 703; officially supported since 3.14, PEP
779), and published with `-ft` in its tags (`3.14-ft`, `3.14-ft-shell`, ...).
It's the same image otherwise: the same C libraries, the same layers for
each of them, PGO + LTO, the same tests. Only the CPython and pip layers
differ.

* The interpreter is `python3.14t`, with `python3.14`, `python3` and `python`
  pointing at it. Its stdlib is in `/usr/local/lib/python3.14t`, its library
  is `libpython3.14t.so`, and `sys.abiflags` is `t`.
* Wheels must be built for the free-threaded ABI (`cp314t`). pip picks those
  automatically; a package that doesn't publish them is built from source,
  which needs a compiler (not in the image).
* Importing an extension module that doesn't declare free-threading support
  turns the GIL back on for the whole process, with a `RuntimeWarning`.
  `PYTHON_GIL=0` (or `-X gil=0`) keeps it off regardless; check with
  `sys._is_gil_enabled()`.
* Single-threaded code runs somewhat slower than on the default build.
  Prefer the default images unless the workload uses threads for CPU-bound
  work.

## Running on distroless

* There's no shell, so `docker run image sh` doesn't work, and neither
  does anything that calls `subprocess` with `shell=True` or `os.system()`.
  Use the `-shell` image (`3.14-shell`, etc.) to inspect or debug: it is the
  same image plus `/bin/sh` (`docker run -it --entrypoint sh <image>-shell`).
  Prefer the release image in production. Build it locally with
  `docker buildx bake python-3_14-shell` (or `--target runtime-shell`).
* manylinux wheels work. Tested by installing numpy and pyarrow, and
  raising a C++ exception through pyarrow. On plain `base-nossl`, both fail
  to import with `libstdc++.so.6: cannot open shared object file`.
  `distroless/cc-debian13` would also provide these libraries, but it
  brings Debian's `libssl3` with them, which is the second OpenSSL that
  `base-nossl` avoids.
* If you add shared libraries in a derived image outside `/usr/local/lib`
  or the Debian multiarch directory, rerun `RUN ["/sbin/ldconfig"]` so
  `find_library()` can see them.
* The image runs as root, as distroless does by default. Add
  `USER 65532` (distroless's `nonroot` user) in a derived image to drop it.

## License

Copyright 2026 Delfina.

This repository's own files (the Dockerfile, scripts, tests, workflows,
VEX statements and documentation) are licensed under the
[Apache License 2.0](LICENSE); see also [NOTICE](NOTICE).

Third-party material in the repository keeps its own license:

* `patches/readline/`: official GNU readline patches, GPL-3.0-or-later,
  copyright the Free Software Foundation.
* `keys/*.asc`: the public signing keys of each project's maintainers,
  redistributed unmodified for signature verification.

The images contain software under many licenses: GPL-3.0-or-later
(readline, gdbm), Apache-2.0 (OpenSSL), PSF-2.0 (CPython), MIT, BSD, zlib,
public domain (SQLite), MPL-2.0 (the CA bundle), and the Debian packages of
the distroless base. Each image carries them:

* `/usr/local/share/licenses/<component>/`: every source-built component's
  license text(s), plus a `SOURCE` file with the exact upstream archive it
  was built from (URL and SHA-256). `readline/patches/` holds the patches
  applied to readline.
* `/usr/local/share/licenses/README`: an overview, including the repository
  and commit the image was built from, which provide the build scripts.
* `/usr/share/doc/<package>/copyright`: the Debian packages' licenses (from
  distroless, plus `libgcc-s1`, `libstdc++6` and `libc-bin`, copied from
  the build image).

For the GPL components, those `SOURCE` files, the patches and the build
scripts at the recorded commit are the directions to the Corresponding
Source (GPLv3 section 6(d)). The archives themselves stay on their upstream
servers (ftp.gnu.org), which keep old releases.
