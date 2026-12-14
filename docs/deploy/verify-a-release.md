# Verify a release

Every push to `main` of `komira-ai/hostkeeper` that changes code becomes a GitHub release
`v<X.Y.Z>`. X.Y is the content of the `VERSION` file at the root. Z is the number of first-parent
commits on `main` since the commit that last changed `VERSION`, that commit counting as 1. This
page is how a consumer proves that the files of a release are the ones this repository built,
before it uses them.

## The identity

| Part | Value |
|---|---|
| Repository | `komira-ai/hostkeeper` |
| Signer workflow | `komira-ai/hostkeeper/.github/workflows/artifacts.yml` |
| Source ref | `refs/heads/main` |
| Tag | `v<X.Y.Z>` |
| `--version` output | `hostkeeper X.Y.Z+<first 12 hex digits of the commit>`; the coordinator's `hostkeeper-coordinator X.Y.Z+<first 12 hex digits of the commit>`; the coordinator updater's `hostkeeper-coordinator-update X.Y.Z+<first 12 hex digits of the commit>`; the command line's `hk X.Y.Z+<first 12 hex digits of the commit>`; `pxe X.Y.Z`, with no commit |

The workflow `artifacts.yml` builds the assets on a push to `refs/heads/main`, writes one
`SHA256SUMS`, and signs build-provenance attestations (sigstore) for every summed asset, plus SBOM
attestations. The workflow `release.yml` publishes those exact files; it never rebuilds or attests a release file
(its package-channel jobs sign only the indexes of the apt and rpm repositories and the signature header of the
rpm packages they put there, [Package repositories](package-repositories.md)).
The signer is therefore `artifacts.yml` on `refs/heads/main`, not the release workflow and not a
tag. A `[trusted_signers]` entry in a daemon config must name `artifacts.yml` on `refs/heads/main`.

## The assets

`<version>` is X.Y.Z. `<platform>` is `linux-x86_64`, `linux-arm64` or `macos-arm64`;
`<linux-platform>` is `linux-x86_64` or `linux-arm64`; `<deb-arch>` is `amd64` or `arm64`;
`<rpm-arch>` is `x86_64` or `aarch64`. The debs, the rpms, the coordinator,
the coordinator updater's binary are for the two Linux platforms; the installer pkg is for `macos-arm64`.

| Asset | Content |
|---|---|
| `hostkeeper-<version>-<platform>.tar.gz` | the daemon binary |
| `hostkeeper-<version>-<platform>.cdx.json` | its CycloneDX SBOM |
| `hk-<version>-<platform>.tar.gz` | the command line of the coordinator ([docs/operator-cli.md](../operator-cli.md)), a static program generated from the protobuf services, with the ssh tunnel of `hk ssh` built in: the tarball holds the one file `hk`. No host package carries it |
| `hk-<version>-<platform>.cdx.json` | its CycloneDX SBOM |
| `hello_<version>_<deb-arch>.deb` | hello's native package (docs/design/packages-native.md section 10.2): the program at `/usr/lib/hello/hello`, which the release entry's hook command names (`/usr/lib/hello/hello update-hook`), and the two slots' units `hello@a.service` and `hello@b.service` in `/usr/lib/systemd/system/`; it has no maintainer script and no dependency. The release publishes it to the `testing` suite of the project's apt repository ([package-repositories.md](package-repositories.md)) |
| `hello_<version>-fail-ready_<deb-arch>.deb` | the `.deb` of hello's failing build, for the Linux platforms: the hello package above with the service version `<version>-fail-ready` and the units started with `--fail-ready`. Its file name carries the service version; the `Version` of its `control` is the Debian version `<version>~fail.ready`, which sorts below `<version>`, so apt never takes it for the release. The release publishes it to the `testing-fail` suite of the project's apt repository, which lists it alone. It has no `.pkg` |
| `hello-<version>-macos-arm64.pkg` | hello's native package for macOS: one component with no script, the program (which the entry's hook command names, `/Library/Application Support/hello/bin/hello update-hook`) under `/Library/Application Support/hello/`, and the two slots' jobs `hello.a` and `hello.b` in `/Library/LaunchDaemons/`; signed by the Developer ID Installer identity `Developer ID Installer: Komira AI, Inc. (U7RTX4XD3X)` with a trusted timestamp, as the installer is, not notarized, attested. The release puts it in the `testing` directory of the installers, `pkg/hostkeeper/<version>/` |
| `pxe_<version>_<deb-arch>.deb` | the native package of the boot server of network install (docs/design/network-install.md), for the Linux platforms: its program at `/usr/lib/pxe/pxe`, which the entry's hook command names (`/usr/lib/pxe/pxe update-hook`), and its unit `pxe.service` in `/usr/lib/systemd/system/`; it has no maintainer script, no conffile and no dependency. Published to the `testing` suite like hello's. It has no `.pkg`, and no release sets it as any host's desired release: an operator runs `cargo xtask release targets --service pxe` and sets the desired targets ([docs/operations/network-install.md](../operations/network-install.md)) |
| `hostkeeper_<version>_<deb-arch>.deb` | the deb package: the daemon, its unit, its tmpfiles rules, its config template, the pinned `gh` and Sigstore trusted root it checks packages with, and the link `/etc/issue.d/hostkeeper.issue` to the console's issue file the daemon writes while it waits for its enrollment. Also hostkeeper's native package on Linux: the release publishes it to the `testing` suite and its targets list it (docs/design/packages-native.md) |
| `hostkeeper-<version>-1.<rpm-arch>.rpm` | the rpm package, with the same files and link |
| `hostkeeper-coordinator-<version>-<linux-platform>.tar.gz` | the coordinator binary |
| `hostkeeper-coordinator-<version>-<linux-platform>.cdx.json` | its CycloneDX SBOM |
| `hostkeeper-coordinator-<version>-<linux-platform>.image.tar` | the coordinator's container image `hostkeeper-coordinator:<version>`: a tarball that is an OCI image layout and that `docker load` also reads |
| `hostkeeper-coordinator-<version>.image.json` | the OCI image index of the two images above (linux/amd64, then linux/arm64), made of them by `cargo xtask release image-index`: its SHA-256 is the digest of the multi-platform image `ghcr.io/komira-ai/hostkeeper-coordinator@sha256:<digest>` |
| `hostkeeper-coordinator_<version>_<deb-arch>.deb` | the coordinator's deb package: the static coordinator, its unit (as the user `hostkeeper-coordinator`, with the flags of `/etc/hostkeeper-coordinator/serve.toml`), its sysusers.d entry, its tmpfiles rules, the template of `serve.toml` and the operator web app ([coordinator/package.md](coordinator/package.md)) |
| `hostkeeper-coordinator-<version>-1.<rpm-arch>.rpm` | the coordinator's rpm package, with the same files |
| `hostkeeper-coordinator-update-<version>-<linux-platform>.tar.gz` | the coordinator updater's binary, `hostkeeper-coordinator-update`, which the machine that runs the coordinator's container runs from a timer to roll the container forward to each attested release ([coordinator-update.md](coordinator-update.md)); in every release from v0.1.234 on, none before |
| `hostkeeper-coordinator-update-<version>-<linux-platform>.cdx.json` | its CycloneDX SBOM |
| `hostkeeper-<version>-macos-arm64.pkg` | the installer of a Mac's first install: `/usr/local/bin/hostkeeper` (0755), `/Library/LaunchDaemons/dev.hostkeeper.hostkeeper.plist` (0644), the log directory `/var/log/hostkeeper` (0755) and its rotation `/etc/newsyslog.d/hostkeeper.conf` (0644), the pinned `gh` at `/usr/local/lib/hostkeeper/gh` (0755) and the Sigstore trusted root at `/usr/local/lib/hostkeeper/trusted_root.json` (0644), owned by root and wheel; a distribution pkg (`productbuild` around the component pkg); the component's one script, a `postinstall`, enables and loads the daemon's job when launchd does not have it loaded (a job marked disabled is not loaded by `launchctl bootstrap`, so `launchctl enable` comes first) and leaves a loaded one alone, so that an install the daemon itself runs never stops it (the plist's program is `/usr/local/bin/hostkeeper daemon`, which at each start points `/var/lib/updater/state/hostkeeper/bin/current` at itself when that starts nothing, writes `/etc/hostkeeper/hostkeeper.toml` from the MDM's managed preferences unless that file exists, and runs `current`); signed by the Developer ID Installer identity `Developer ID Installer: Komira AI, Inc. (U7RTX4XD3X)` with a trusted timestamp, not notarized, attested. Also hostkeeper's native package on macOS: the release puts it in the `testing` directory of the installers |
| `hostkeeper-bootstrap-<version>-macos-arm64.pkg` | the bootstrap pkg that Apple Business installs on a new Mac (docs/design/mac-bootstrap.md): `/usr/local/lib/hostkeeper-bootstrap/hostkeeper-bootstrap` (0755) and `/Library/LaunchDaemons/dev.hostkeeper.bootstrap.plist` (0644), owned by root and wheel; a distribution pkg whose one script, a `postinstall`, loads the bootstrap's job when launchd does not have it loaded. It carries no config and no secret: it installs hostkeeper's own pkg from the repository, checked against its Team ID. Signed by the Developer ID Installer identity `Developer ID Installer: Komira AI, Inc. (U7RTX4XD3X)` with a trusted timestamp, not notarized, attested. The release puts it beside the installer in `pkg/hostkeeper/<version>/` |
| `netboot.json` | the boot sets of network install (docs/design/network-install.md, section 5): for each Linux platform the Ubuntu live-server ISO, the shim, the signed network GRUB, the kernel and the initrd a bare machine boots, each with the name it is served as, its size, its SHA-256 and where it comes from, rendered from `packaging/netboot/pins.toml` (`cargo xtask release netboot`) |
| `SHA256SUMS` | the SHA-256 of every asset except itself and the bundles |
| `<asset>.sigstore.json` | the attestation bundle of each `.tar.gz`, `.deb` (the services' native ones included), `.rpm`, `.image.tar` and `.pkg` (hello's included), of `netboot.json`, and of the image index `hostkeeper-coordinator-<version>.image.json` |

`netboot.json` is attested with a bundle of its own: it is the trust anchor of
the boot files it pins, which come from Canonical, not from this release. the prepare step of `pxe`
(`pxe update-hook prepare`, docs/design/network-install.md, `crates/hostkeeper-pxe`) verifies that attestation
before it reads a pin in it.

The coordinator's image runs `/usr/bin/hostkeeper-coordinator` as its entrypoint, as the
distroless `nonroot` user, configured by its flags alone (`packaging/container/Dockerfile`). It
also holds the operator web app (`ui/` of the commit) at `/usr/share/hostkeeper-coordinator/ui`,
owned by root, which the coordinator serves under `/ui/` when given no `--ui-dir`; `cargo xtask
release check-image-ui` refuses an image that does not hold it file for file. It is
built twice from clean contexts and released only when the two builds are byte for byte equal, so
anyone can rebuild it from the commit and compare; before it is released it is also loaded and run
through its entrypoint with `--version`, which must print the coordinator's stamp.

The same two images are also in the registry, as one multi-platform image: the release workflow
pushes the blobs and manifests of the two tarballs and the image index, byte for byte (`skopeo copy
--all --preserve-digests`, through `cargo xtask release push-image`, which reads the image index
back by its digest and tries a failed attempt again), tagged `<version>`. Pull it by digest, the
SHA-256 of the image index, which the release notes name:

```text
docker pull ghcr.io/komira-ai/hostkeeper-coordinator@sha256:<digest>
gh attestation verify oci://ghcr.io/komira-ai/hostkeeper-coordinator@sha256:<digest> \
  --repo komira-ai/hostkeeper --signer-workflow komira-ai/hostkeeper/.github/workflows/artifacts.yml --source-ref refs/heads/main
```

The attestation is the one of the asset `hostkeeper-coordinator-<version>.image.json`, whose
SHA-256 is that digest; each platform's manifest is the one of its `.image.tar`, at the same
digest. A tag can be moved; a digest cannot, so a deployment pins the digest.

A release holds the assets of all three platforms; `cargo xtask release check` refuses one that
lacks any of them. Each pkg, the installer and hello's, carries an installer signature
by the Developer ID Installer identity `Developer ID Installer: Komira AI, Inc. (U7RTX4XD3X)`,
under Apple's Developer ID Certification Authority and Apple Root CA, with a trusted timestamp;
the release signs it before it sums and attests it, so `SHA256SUMS` and the attestation name the
signed bytes. Verify it by its attestation, steps 3 and 4, like any other asset, and on a Mac
also by its signature: `pkgutil --check-signature hostkeeper-<version>-macos-arm64.pkg` (or
`hello-<version>-macos-arm64.pkg`) prints
`Status: signed by a developer certificate issued by Apple for distribution`, a `Signed with a
trusted timestamp on:` line and that chain of three. Neither pkg is notarized: the
installer is installed by the bootstrap package of a Mac's device management
(docs/operations/mac-bootstrap.md) or by `sudo installer -pkg`, and a host's `macos-pkg` installer stages
hello's, and neither asks for notarization; a double click on a downloaded copy is refused by
Gatekeeper, so install the installer by the bootstrap package or with `sudo installer -pkg`.
Names are added, never renamed, so a consumer ignores assets it does not know. A name is removed only when its asset is
withdrawn: the Arch Linux package (`hostkeeper-<version>-1-<rpm-arch>.pkg.tar.zst`) is no longer
built, by the maintainers' ruling that the Linux packages are deb and rpm; hostkeeper's own archive
packages (`.tar.zst`, with their `.sha256` and attestation bundles) and the four release indexes
(`index.json`, `hello-index.json`, `hello-fail-ready-index.json`, `mdm-index.json`) are no longer
built, because every package is a native one. The MDM's assets are withdrawn as well:
`hostkeeper-mdm-<version>-<linux-platform>.tar.gz`, its `.cdx.json` and bundle, and
`mdm_<version>_amd64.deb` and its bundle; Macs enroll through the bootstrap package, and nothing
fetches them. The command line's bash script `hkctl-<version>` and its bundle, and the SSH client's
`hkssh-<version>-<linux-platform>.tar.gz`, `.cdx.json` and bundle, are withdrawn as well: `hk` replaces
them both (`hk-<version>-<platform>.tar.gz` holds it).

### Every name

The whole list. A line with placeholders stands for one name per value of them, the placeholders
of one line taken together in the order the sentence above gives their values: a `<platform>`
line for each of the three platforms, a `<linux-platform>`, `<deb-arch>` or `<rpm-arch>` line for
each Linux platform. The release tooling produces exactly these names (`cargo xtask release
check` refuses a directory that holds any other), and a test keeps this list equal to them.

```text
SHA256SUMS
netboot.json
netboot.json.sigstore.json
hk-<version>-<platform>.tar.gz
hk-<version>-<platform>.tar.gz.sigstore.json
hk-<version>-<platform>.cdx.json
hostkeeper-<version>-<platform>.tar.gz
hostkeeper-<version>-<platform>.tar.gz.sigstore.json
hostkeeper-<version>-<platform>.cdx.json
hostkeeper_<version>_<deb-arch>.deb
hostkeeper_<version>_<deb-arch>.deb.sigstore.json
hostkeeper-<version>-1.<rpm-arch>.rpm
hostkeeper-<version>-1.<rpm-arch>.rpm.sigstore.json
hostkeeper-coordinator-<version>-<linux-platform>.tar.gz
hostkeeper-coordinator-<version>-<linux-platform>.tar.gz.sigstore.json
hostkeeper-coordinator-<version>-<linux-platform>.cdx.json
hostkeeper-coordinator-<version>-<linux-platform>.image.tar
hostkeeper-coordinator-<version>-<linux-platform>.image.tar.sigstore.json
hostkeeper-coordinator-<version>.image.json
hostkeeper-coordinator-<version>.image.json.sigstore.json
hostkeeper-coordinator_<version>_<deb-arch>.deb
hostkeeper-coordinator_<version>_<deb-arch>.deb.sigstore.json
hostkeeper-coordinator-<version>-1.<rpm-arch>.rpm
hostkeeper-coordinator-<version>-1.<rpm-arch>.rpm.sigstore.json
hostkeeper-coordinator-update-<version>-<linux-platform>.tar.gz
hostkeeper-coordinator-update-<version>-<linux-platform>.tar.gz.sigstore.json
hostkeeper-coordinator-update-<version>-<linux-platform>.cdx.json
hostkeeper-<version>-macos-arm64.pkg
hostkeeper-<version>-macos-arm64.pkg.sigstore.json
hostkeeper-bootstrap-<version>-macos-arm64.pkg
hostkeeper-bootstrap-<version>-macos-arm64.pkg.sigstore.json
hello_<version>_<deb-arch>.deb
hello_<version>_<deb-arch>.deb.sigstore.json
hello_<version>-fail-ready_<deb-arch>.deb
hello_<version>-fail-ready_<deb-arch>.deb.sigstore.json
hello-<version>-macos-arm64.pkg
hello-<version>-macos-arm64.pkg.sigstore.json
pxe_<version>_<deb-arch>.deb
pxe_<version>_<deb-arch>.deb.sigstore.json
```

## What the Linux packages check packages with

A host checks the attestation of every package before it installs it, its first deploy of a
service included, with `gh attestation verify` run offline (the commands of step 4). The deb and the
rpm carry the two files that check runs on, at the paths the daemon reads
(`crates/hostkeeper-daemon/src/cli.rs`, `GH_BINARY` and `SIGSTORE_TRUSTED_ROOT`):

| path | mode | what |
|---|---|---|
| `/usr/lib/hostkeeper/gh` | 0755 | `gh` of the version of the workflow-level `GH_VERSION` of `.github/workflows/artifacts.yml` (the macOS job pins its own), for the package's architecture, taken from cli/cli's release archive `gh_<version>_linux_<deb-arch>.tar.gz` |
| `/usr/lib/hostkeeper/trusted_root.json` | 0644 | the Sigstore trusted root the release's commit holds at `packaging/sigstore/trusted_root.json`, as `gh attestation trusted-root` printed it: one JSON line for the Sigstore public-good instance and one for GitHub's |

Both are owned by root. The distribution's own `gh` will not do: Ubuntu 24.04 ships gh 2.46.0,
which has no `gh attestation`. A host without these two files cannot check any package, and every
check ends `attestation_unavailable`.

Where they come from. The build job of `artifacts.yml` downloads the `gh` archive of each
architecture and checks it against its pinned SHA-256 (`gh-sha256` in the job's matrix, the digest
cli/cli publishes in `gh_<version>_checksums.txt`) before anything is unpacked. The trusted root is the committed
`packaging/sigstore/trusted_root.json` of the release's commit, the same bytes every package of
the release carries, the Mac's installer included ([Refreshing the trusted
root](#refreshing-the-trusted-root)). `cargo xtask release
nfpm-stage` takes `gh` out of the same archive, checks the archive against the pin again, refuses a
`gh` that is not a program of the package's architecture and a trusted root with a line that is
not one, and writes both into `target/nfpm/`, where `packaging/linux/nfpm.yaml` takes them from.
A missing file or a digest that differs from the pin fails the build, and no deb or rpm is
made. After nfpm has built them, `cargo xtask release check-linux-pkg` reads the deb
and the rpm back (the deb's `data.tar.gz`; the rpm's header and payload) and fails the build unless each installs
both files at these paths, a regular file of exactly this mode, owned by root and group root,
with the bytes staged, and installs `/etc/issue.d/hostkeeper.issue` as a link to
`/run/hostkeeper/enrollment.issue`, the console's issue file the daemon writes. It also checks that
`/usr/bin/hostkeeper` is a regular file of mode 0755, owned by root and group root, with the bytes
staged.

The packages' program, `hostkeeper`, is the static build: it is built for
`x86_64-unknown-linux-musl` or `aarch64-unknown-linux-musl`, so it uses no shared library of the
host and runs on any Linux distribution (`pxe`, the program of the pxe `.deb`, is built the same
way, and `release deb --service pxe` refuses a program that is not a static ELF file for the platform; `check-linux-pkg --service` does not apply this rule to a service's `.deb`). `check-linux-pkg` refuses a package that holds an ELF
file with an interpreter (`PT_INTERP`) or a needed library (`DT_NEEDED`), and a package that
declares a dependency (a deb's `Depends` or `Pre-Depends`, an rpm's requirement other than
`rpmlib(...)`). The build job also runs it, without `--staged`, on
the binary tarball `hostkeeper-<version>-<platform>.tar.gz`, so it does not hold a dynamically linked program.

Bumping the pin: set the workflow-level `GH_VERSION` in `artifacts.yml` to the new release and both `gh-sha256`
values of the build job's matrix to the SHA-256s of `gh_<version>_linux_amd64.tar.gz` and
`gh_<version>_linux_arm64.tar.gz` from that release's `gh_<version>_checksums.txt`, in one commit.

Each deb and rpm, and the Mac's installer pkg, carries the trusted root committed at the release's
commit, so a release never fetches a root of its own and every platform's package of a release
holds the same bytes. hostkeeper's self-update does not replace these files, but hostkeeper's own
package carries the committed root too, and the daemon uses whichever copy was written last (see
[The trusted root on a host](#the-trusted-root-on-a-host)). A stale trusted root keeps verifying
bundles signed under the keys it holds. When Sigstore starts signing with a certificate authority
or a log key the host's trusted root does not hold, every bundle signed after that is refused on
that host, as not attested by the trusted signer, until a newer root reaches it: an update of
hostkeeper made while the old root still verifies it, a newer deb or rpm, or a copy by hand.

## Steps

`$PIN` is the full 40-hex commit the consumer pinned. Run the steps in order; any refusal stops
the consumer from using the release.

### 1. Download

```text
gh release download v<X.Y.Z> --repo komira-ai/hostkeeper --dir release
```

To fetch only what is needed, add `--pattern <asset>` for each asset and `--pattern SHA256SUMS`.

What it proves: nothing. The release channel is not trusted; the next steps decide.

Refuse when: the download fails or `SHA256SUMS` is absent.

### 2. Checksums

```sh no_run
cd release && sha256sum --check --strict --ignore-missing SHA256SUMS
```

`--ignore-missing` is only for a partial download, where `SHA256SUMS` lists files that were not
fetched. After a full download, drop it, so that a missing file is an error.

What it proves: each downloaded file has the bytes that `SHA256SUMS` lists.

Refuse when: any file fails its checksum, or a line of `SHA256SUMS` is malformed (`--strict`).
`SHA256SUMS` is not itself attested, so this step is a transport check only: it proves the files
are the ones the list names, not that the list came from this repository. Step 3 is what ties
each file to this repository.

### 3. Attestation, online

Run once per asset you use: every asset `SHA256SUMS` lists is a subject of the release's
provenance attestation.

```text
gh attestation verify release/<asset> \
  --repo komira-ai/hostkeeper \
  --signer-workflow komira-ai/hostkeeper/.github/workflows/artifacts.yml \
  --source-ref refs/heads/main \
  --source-digest "$PIN" \
  --deny-self-hosted-runners
```

- `--repo` requires that the attested repository is `komira-ai/hostkeeper`.
- `--signer-workflow` requires that the signing workflow is `artifacts.yml`, so a different
  workflow in the same repository cannot sign an asset.
- `--source-ref` requires `refs/heads/main`, so a tag, another branch or a pull request cannot.
- `--source-digest` requires that the attested commit equals the pin.
- `--deny-self-hosted-runners` requires that the build ran on a GitHub-hosted runner.

What it proves: a build of commit `$PIN` on `main` of this repository, by `artifacts.yml` on a
hosted runner, produced a file with this digest.

Refuse when: no attestation exists; the signer workflow, the ref, the repository or the commit
differs; the runner is self-hosted.

### 4. Attestation, offline

For a host without access to the GitHub API. Once, on a host that has it:

```sh no_run
gh attestation trusted-root > trusted_root.jsonl
```

This saved root is only for checking a release by hand. A hostkeeper host needs no such step: its
root ships in the packages (see [The trusted root on a host](#the-trusted-root-on-a-host)).

Then, for each `.tar.gz`, `.deb`, `.rpm`, `.image.tar` and `.pkg`, and `netboot.json`,
you use, with the bundle released next to it (the other assets have no bundle and are verified online, step 3):

```text
gh attestation verify release/<asset> \
  --bundle release/<asset>.sigstore.json \
  --custom-trusted-root trusted_root.jsonl \
  --repo komira-ai/hostkeeper \
  --signer-workflow komira-ai/hostkeeper/.github/workflows/artifacts.yml \
  --source-ref refs/heads/main \
  --source-digest "$PIN" \
  --deny-self-hosted-runners
```

What it proves: the same as step 3, checked against the saved trusted root and the bundle instead
of the API.

Refuse when: the same as step 3, or the bundle is absent.

### 5. SBOM attestation (optional)

The SBOM is attested as well. Verify the binary tarball (the daemon's, the coordinator's
`hostkeeper-coordinator-<version>-<linux-platform>.tar.gz`, or the coordinator updater's
`hostkeeper-coordinator-update-<version>-<linux-platform>.tar.gz`, or the command line's
`hk-<version>-<platform>.tar.gz`) with the same identity flags as step 3 and
with `--predicate-type` set to the CycloneDX predicate type that `attest-sbom` records:

```text
gh attestation verify release/hostkeeper-<version>-<platform>.tar.gz \
  --predicate-type <the CycloneDX predicate type> \
  --repo komira-ai/hostkeeper \
  --signer-workflow komira-ai/hostkeeper/.github/workflows/artifacts.yml \
  --source-ref refs/heads/main \
  --source-digest "$PIN" \
  --deny-self-hosted-runners
```

What it proves: the `.cdx.json` listing was produced for that file by the same signer.

Refuse when: as step 3.

### 6. The binary says its version and commit

```text
tar -xzf release/hostkeeper-<version>-<platform>.tar.gz
./hostkeeper --version
```

Expected output, exactly: `hostkeeper <X.Y.Z>+<first 12 hex digits of $PIN>`.

For the coordinator, unpack `hostkeeper-coordinator-<version>-<linux-platform>.tar.gz` and run
`./hostkeeper-coordinator --version`; its output is, exactly,
`hostkeeper-coordinator <X.Y.Z>+<first 12 hex digits of $PIN>`.

For the coordinator updater, unpack `hostkeeper-coordinator-update-<version>-<linux-platform>.tar.gz`
and run `./hostkeeper-coordinator-update --version`; its output is, exactly,
`hostkeeper-coordinator-update <X.Y.Z>+<first 12 hex digits of $PIN>`.

A release of a commit from before the updater was a release asset (v0.1.233 and older) has none of
its files, and the release workflow runs the updater only in a release whose build made its tarball.
The same holds for `hk`: a release of a commit from before it was an asset has none of its files,
and the release workflow runs it only in a release whose build made its tarball.

For the command line, unpack `hk-<version>-<platform>.tar.gz`, which holds `hk`, and run `hk`:

```text
tar -xzf release/hk-<version>-<platform>.tar.gz
./hk --version
```

Expected output, exactly: `hk <X.Y.Z>+<first 12 hex digits of $PIN>`.

What it proves: the binary was built from the pinned commit and reports the version of the tag.

Refuse when: the output differs in any character.

### 7. A macOS program's signature (macOS only)

The Mach-O programs of the macos-arm64 release (`hostkeeper`, `hk`, `hello` and the bootstrap
program) are signed with the Developer ID Application identity `Developer ID Application: Komira AI,
Inc. (U7RTX4XD3X)`, under a stable identifier, with the hardened runtime and a trusted timestamp
(docs/macos.md, "The programs' signature"); `gh` inside the installer pkg is GitHub's, signed as
GitHub shipped it. On a Mac, after unpacking `hostkeeper` from its tarball (or from the pkg's
payload, `pkgutil --expand-full <pkg> <dir>`):

```sh no_run
codesign --verify --strict --verbose=2 ./hostkeeper
codesign --display --verbose=2 ./hostkeeper
codesign --display --requirements - ./hostkeeper
```

Expected: the first exits 0; the second shows `Identifier=dev.hostkeeper.hostkeeper`,
`TeamIdentifier=U7RTX4XD3X`, the `Authority=` lines `Developer ID Application: Komira AI, Inc.
(U7RTX4XD3X)`, `Developer ID Certification Authority` and `Apple Root CA` in that order, a
`Timestamp=` line, and `flags=0x10000(runtime)` on the `CodeDirectory` line; the third prints,
exactly, the line

```text
designated => identifier "dev.hostkeeper.hostkeeper" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = U7RTX4XD3X
```

The identifiers of the other programs are `dev.hostkeeper.hk`, `dev.hostkeeper.hello` and
`dev.hostkeeper.bootstrap`; each requirement is the same text with its identifier. The release runs
the same reading, `cargo xtask release check-code-signature <binary> --program <name>`, on the
programs of its tarballs and pkgs before it publishes them. The programs are not notarized.

What it proves: the program was signed by the release's Team ID under the identifier a privacy
profile names it by, and the requirement pins no hash of one build.

Refuse when: a command exits other than 0, the signature is ad hoc, or any line differs.

## What the release workflow runs

Before anything is published, the `verify` job of `release.yml`, on the files of the commit's
`artifacts.yml` run:

- runs step 2 as `sha256sum --check --strict SHA256SUMS`: the download is whole, so without
  `--ignore-missing`;
- runs `cargo xtask release check`, which holds the files to the names above, and for every
  attested file runs the command of step 3 and the command of step 4 with `$PIN` the commit
  released. Step 4 runs without `--custom-trusted-root`: the runner fetches the trusted root
  itself. Each command gets `--format json` added, so that the attestations it verified are read
  back, and each must name this commit and the file's SHA-256. The commands run side by side,
  each `gh` with a cache directory of its own (`XDG_CACHE_HOME`): every `gh` writes the Sigstore
  TUF metadata it fetches into its cache, and two writing one cache at once fail each other;
- runs step 6 on the linux-x86_64 binaries, the daemon's, the coordinator's,
  the coordinator updater's and the command line's
  (`cargo xtask release check-binary`); `cargo xtask release check` holds each
  `hk-<version>-<platform>.tar.gz` to exactly one member, the file `hk`,
  without running it.

The test `verify_a_release_commands_match_the_ones_the_verify_job_runs`
(`cargo test -p xtask`, in `crates/xtask/src/release/doc_tests.rs`) keeps these commands equal to
the ones written here, and `asset_names_are_the_documented_contract` keeps the list of every name
equal to the names the tooling produces.

The CI client, `.github/workflows/set-desired.yml` ([The CI client](ci-client.md)), runs steps 2
and 3 and the `--version` check of `hk` in step 6 as written here, on
`hk-<version>-linux-x86_64.tar.gz` (unpacked). The workflow
lint (`cargo test -p xtask --test workflows`) refuses a change to those commands, to the tag or to
the asset name of `hk` in this document that the workflow does not follow, and the reverse.

After the release is published, the same job file puts the deb and rpm packages and the macOS
installer into the package repositories of `packages.komira.ai`, `testing` first and `stable` after
install checks ([Package repositories](package-repositories.md)). Those jobs run the same checks as
`publish`, the sums and `cargo xtask release check`, on the files they download, before they sign an
index or write anything; the files they upload are the verified ones, byte for byte, and the macOS
installer in them is the signed asset.

## The trusted root on a host

The daemon checks every package's attestation offline, as step 4 does, against a Sigstore
trusted root on the host. Nobody runs the command of step 4 on a host. The root comes with the
packages:

- The release commits the root, as `gh attestation trusted-root` prints it, at
  `packaging/sigstore/trusted_root.json`.
- hostkeeper's native packages install it: at `/usr/lib/hostkeeper/trusted_root.json` on Linux,
  where the `.deb` and the `.rpm` put it ([What the Linux packages check packages with](#what-the-linux-packages-check-packages-with)),
  and at `/usr/local/lib/hostkeeper/trusted_root.json` on a Mac, where the installer pkg puts it.
  Each update of hostkeeper's package brings the root of its release, and this is also the place
  to copy a root by hand.
- Legacy: a host that ran hostkeeper from its own archive package, before the move to native
  packages, may still hold that archive's copy, `files/trusted_root.json`, at
  `/var/lib/hostkeeper/packages/hostkeeper/current/files/trusted_root.json`, and the daemon still
  reads it there. No release builds that package any more (docs/design/packages-native.md,
  section 10.7).

When both files are present, the daemon uses the one written last; a tie in the same second goes
to the archive's copy. A root an operator copies after a rotation therefore takes over from the
one an older archive carried. The choice goes by when each file reached the host, not by what
it holds. A later update or rollback of hostkeeper to a version that carries an older root
brings that root back into use, and so does a copy that keeps its source's time (`cp -p`,
`rsync -t`). Copy with plain `cp` or `install`, and copy again after such a rollback. When
neither file is present, `gh` is given the host's path and the check fails there.

A key that Sigstore rotates reaches the hosts with the next release made after the committed root
changes. That release is checked against the root the hosts already hold, so the update has to
land while the old root still verifies it. The scheduled workflow `trusted-root.yml` fetches
the live root once a day, and `cargo xtask trusted-root` compares its bytes with the committed
file: when they differ it opens the issue "The committed Sigstore trusted root is not the live
one" (the two SHA-256s and the lines that differ), keeps it up to date, and closes it once they
are the same again. The run is green either way, keeps the live root as its artifact
`trusted-root` and prints the `gh` version; the comparison is of bytes, so a change in how the
runner's `gh` writes the same root opens the issue too, and the fix is the same.

### Refreshing the trusted root

The open issue is the notice; a pull request is the fix. No release waits for it: releases go on
with the committed root until it merges.

1. Fetch the root with a `gh` of the pinned version (the `GH_VERSION` of `artifacts.yml`), which
   fetches both roots through their TUF repositories and checks them against the TUF root built
   into `gh`; never take a root from anywhere else:
   `gh attestation trusted-root > packaging/sigstore/trusted_root.json`. Its SHA-256 is the
   issue's live one, or the live root moved again since the issue was written.
2. Say in the pull request what changed, line by line (line 1 is Sigstore's public-good
   instance, line 2 GitHub's): which certificate authorities, timestamp authorities and log keys
   were added, and which validity windows were given an end.
3. Say whether hosts need the new root before they can verify a release signed after the
   change. A release of this public repository is signed through the public-good instance (a
   Fulcio certificate of `sigstore.dev` and a Rekor entry), so a change of line 2 alone needs
   nothing first. A change of line 1 that ends the authority or log key the hosts' root holds
   does: a release that carries the new root has to reach the hosts while the old root still
   verifies it.

`hk hosts get` reports the root the daemon uses, from every gRPC heartbeat:

- `trusted_root_age_secs`: the seconds since that file was last written on the host (the format
  has no field for when the root was made). It is absent when there is no file.
- `trusted_root_reason`: one token, or empty when the root needs no attention:

| reason | when |
|---|---|
| `trusted_root_stale` | the root is older than `--trusted-root-max-age-days` (default 90): the host has not taken an update of hostkeeper in that time |
| `trusted_root_missing` | neither file is present |
| `trusted_root_unparseable` | the file cannot be read, or is not one or more JSON trusted roots; this wins over `trusted_root_stale` |

Every heartbeat on the gRPC route says the same of the root, as `trusted_root_age_secs` and
`trusted_root_reason` (`TRUSTED_ROOT_REASON_NONE`, `_STALE`, `_MISSING` or `_UNPARSEABLE`); the
frozen JSON route does not. The coordinator keeps what each host's last heartbeat said:
`hk hosts get --node-id <id>` answers it in the host's `trusted_root_age_secs` and
`trusted_root_reason`, the Host page of the operator web app shows it with a warning while the
reason is stale, missing or unparseable, and `Alerts.List` holds a `trusted_root` alert (a
warning, logged with `alert=trusted_root`) of each such host. A host whose last heartbeat said
nothing of its root (an older daemon, or one that came by the JSON route) is unknown there:
the reason is unspecified, no age is answered, and no alert is raised.

The reason is a signal only. A stale root does not stop a package check: the check goes on with
the root there is, and fails only if that root no longer verifies the package.

## Refuse

Do not use a release when any of these holds:

- a checksum is wrong;
- an attestation is missing;
- the signer workflow is not `artifacts.yml`;
- the ref is not `refs/heads/main` (a tag, a branch, a pull request);
- the source commit differs from the pin;
- the build ran on a self-hosted runner;
- the binary's `--version` differs from `hostkeeper <X.Y.Z>+<first 12 hex digits of $PIN>`
  (`hostkeeper-coordinator <X.Y.Z>+<first 12 hex digits of $PIN>` for the coordinator,
  `hostkeeper-coordinator-update <X.Y.Z>+<first 12 hex digits of $PIN>` for the coordinator
  updater, `hk <X.Y.Z>+<first 12 hex digits of $PIN>` for the command line).
