//! The release contract: every name and format a consumer of a hostkeeper release relies on, in
//! one module. A consumer checks a release's provenance before it trusts anything in it (design
//! section 4.5), so these are a public interface and change additively only:
//!
//! - the version `X.Y.Z` ([`Version`]) and the tag `v<X.Y.Z>` ([`Version::tag`]);
//! - the text a shipped binary prints for `--version`, `hostkeeper X.Y.Z+<12 hex>`
//!   ([`stamp_string`]), `hostkeeper-coordinator X.Y.Z+<12 hex>` and
//!   `hostkeeper-coordinator-update X.Y.Z+<12 hex>` and `hk X.Y.Z+<12 hex>` ([`stamp_of`]), and
//!   [`RELEASE_COMMIT`], the build-time input that carries the commit;
//! - the identity that signs every attestation: [`SIGNER_WORKFLOW`] on [`SIGNER_REF`] of
//!   [`REPO`], on a hosted runner;
//! - the asset names of a release ([`asset_names`], the one function that lists them; the
//!   committed baseline `crates/xtask/tests/release/asset_names.baseline` holds them).
//!
//! There are exactly three platforms, linux-x86_64, linux-arm64 and macos-arm64
//! ([`Platform::RELEASED`]): one package per OS and CPU family. A release ships every one of them,
//! and a release missing one is refused. macos-arm64 also ships the
//! installer pkg of a Mac's first install ([`installer_name`]); the two Linux platforms also ship
//! the coordinator ([`COORDINATOR`]) and the coordinator
//! updater's ([`COORDINATOR_UPDATE`]); all three ship the operator's command line ([`HK`]). A release carries four
//! kinds of package ([`Package`]): hostkeeper's own, `hello`, the example service of
//! `examples/hello`, hello's failing build, and `pxe`, the boot server of network install, a `.deb` for the
//! two Linux platforms; each is a native package ([`Package::native_name`]) and the
//! failing build has none. It also carries `netboot.json` ([`NETBOOT`]), the boot sets of network install for the two Linux
//! platforms. The command line is a tarball `hk-<version>-<platform>.tar.gz` of the program `hk`, its one member.

use std::fmt;
use std::str::FromStr;

use hostkeeper_config::daemon::TrustedSigners;

/// The repository a release is cut from and attested by.
pub(crate) const REPO: &str = "komira-ai/hostkeeper";

/// The branch every released commit is on.
pub(crate) const MAIN: &str = "main";

/// The ref every attestation names as its source.
pub(crate) const SIGNER_REF: &str = "refs/heads/main";

/// The one workflow whose runs sign: the attested signer workflow of every asset.
pub(crate) const SIGNER_WORKFLOW: &str = "komira-ai/hostkeeper/.github/workflows/artifacts.yml";

/// The workflow file that builds and signs the assets (the file of [`SIGNER_WORKFLOW`]).
pub(crate) const ARTIFACTS_WORKFLOW: &str = "artifacts.yml";

/// The workflow file that lints and tests.
pub(crate) const CI_WORKFLOW: &str = "ci.yml";

/// The workflow file that tests the black-box suites on the build farm (`buck2 test
/// //:blackbox`: the contract tests of the coordinator's wire and the daemon's heartbeat, and,
/// where the farm books VMs, the Mojo hello under the real daemon in a VM; in its farm-down mode, for a farm outage only, the
/// contract tests alone on a hosted runner, `//:blackbox_contract`), on every push to main.
pub(crate) const BLACKBOX_WORKFLOW: &str = "blackbox.yml";

/// The workflow file that runs the privileged tests (real systemd, root). No release waits for
/// it: a red run of it on [`MAIN`] opens a `RELEASE-RED` issue (`release red`).
pub(crate) const PRIVILEGED_WORKFLOW: &str = "privileged.yml";

/// The workflow file that releases (`release.yml`), whose runs `release plan` reads to resume a
/// release whose deploy did not succeed.
pub(crate) const RELEASE_WORKFLOW: &str = "release.yml";

/// The workflows a commit needs a successful push run of on [`MAIN`] to be released: the unit
/// tests, the build, and the black-box suites on the build farm. There is no way past them: a
/// commit whose run of one of them failed is released only once a run of it for that commit
/// succeeds. The other suites (the privileged tests, the Mac's beta stage, the package channels'
/// install checks) run beside or after the deploy and hold no release; the Linux tests on native
/// arm64 run in the release's own run and hold its deploy ([`DEPLOY_JOBS`]), not its files.
pub(crate) const REQUIRED_WORKFLOWS: [&str; 3] =
    [CI_WORKFLOW, ARTIFACTS_WORKFLOW, BLACKBOX_WORKFLOW];

/// The jobs of `release.yml` that deploy a release: the files checked and published, the
/// coordinator's image pushed and deployed, the Linux tests on native arm64 the package channels
/// wait for, the package channels the hosts install from, and the desired version set. A release run counts as failed for `release plan` (which releases it
/// again) only when one of these did not succeed; a failure of any other job of the run (the
/// Mac's beta stage, the install checks, the promotion to stable) is reported by `release red`
/// and releases nothing again. A job is named here by the name before its matrix values
/// (`publish (0.1.2, v0.1.2, <commit>)`) or its called workflow's job (`cp-deploy / deploy`).
/// They are exactly `set-desired` and every job it waits for, at any depth (a test reads
/// `release.yml` and holds the two the same).
pub(crate) const DEPLOY_JOBS: &[&str] = &[
    "plan",
    "verify",
    "publish",
    "image",
    "targets",
    "newest",
    "linux-arm64-test",
    "cp-deploy-digest",
    "cp-deploy",
    "coordinator",
    "testing-apt-read",
    "testing-apt-index",
    "testing-apt-write",
    "testing-apt-read-2",
    "testing-apt-index-2",
    "testing-apt-write-2",
    "testing-apt-read-3",
    "testing-apt-index-3",
    "testing-apt-write-3",
    "testing-pkg-upload",
    "no-downgrade",
    "set-desired",
];

/// The name of the build-time input that carries the full commit into a shipped binary, which
/// prints its first [`SHORT_COMMIT`] digits in [`stamp_string`]. The release notes name it.
pub(crate) const RELEASE_COMMIT: &str = "RELEASE_COMMIT";

/// The program name a shipped binary prints first for `--version`.
pub(crate) const PROGRAM: &str = "hostkeeper";

/// The name of the example service, `examples/hello`: its package name and binary.
pub(crate) const HELLO: &str = "hello";

/// The coordinator's asset stem, and the name of its binary.
pub(crate) const COORDINATOR: &str = "hostkeeper-coordinator";

/// The asset stem of the coordinator updater's binary, and the name of that binary: the machine
/// that runs the coordinator's container runs it from a timer (docs/deploy/coordinator-update.md),
/// installed from this asset, never built there. Released for the two Linux platforms only, as a
/// tarball with its SBOM.
pub(crate) const COORDINATOR_UPDATE: &str = "hostkeeper-coordinator-update";

/// The asset stem of the operator's command line, and the name of its binary: `hk`, the command
/// line of the coordinator with the SSH tunnel built in. Released for every platform as a
/// tarball with its SBOM; the tarball holds the one file `hk`.
pub(crate) const HK: &str = "hk";

/// The name of the boot server's service package (docs/design/two-programs.md section 6.1): its
/// package name and its program `pxe`, which prints `pxe X.Y.Z` for `--version` (no commit
/// stamp). Built for both Linux platforms, as a `.deb` alone.
pub(crate) const PXE_SERVICE: &str = "pxe";

/// Where the coordinator's container image holds the operator web app (`ui/` of the commit):
/// the destination of the Dockerfile's `COPY ui`, and the default UI directory of the
/// coordinator's `serve` (`hostkeeper_coordinator::config::DEFAULT_UI_DIR`).
pub(crate) const IMAGE_UI_DIR: &str = "/usr/share/hostkeeper-coordinator/ui";

/// The binaries a release ships, by file name: each prints `<name> X.Y.Z+<12 hex>` for
/// `--version` ([`stamp_of`]).
pub(crate) const PROGRAMS: [&str; 4] = [PROGRAM, COORDINATOR, COORDINATOR_UPDATE, HK];

/// The binaries `release check-binary` holds to their stamp ([`stamp_of`]): the shipped binaries
/// of [`PROGRAMS`].
pub(crate) const STAMPED: [&str; 4] = PROGRAMS;

/// The file listing the SHA-256 of every asset but itself and the bundles.
pub(crate) const SUMS: &str = "SHA256SUMS";

/// The boot sets of network install: for each Linux platform the Ubuntu ISO, shim, network
/// GRUB, kernel and initrd a bare machine boots, each with its size and SHA-256 (see `netboot`).
/// Attested, with a bundle of its own.
pub(crate) const NETBOOT: &str = "netboot.json";

/// What a provenance bundle's file name adds to its asset's.
pub(crate) const BUNDLE_SUFFIX: &str = ".sigstore.json";

/// What the file name of the macOS installer ends in: a flat installer package.
pub(crate) const INSTALLER_SUFFIX: &str = ".pkg";

/// How many hex digits of the commit a binary prints in [`stamp_string`].
pub(crate) const SHORT_COMMIT: usize = 12;

/// Why a text is not one of the values of this module.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub(crate) enum BadValue {
    #[error("not a commit: {0:?} (expected 40 lowercase hex digits)")]
    Commit(String),
    #[error("not a version: {0:?} (expected X.Y.Z, decimal numbers without a leading zero)")]
    Version(String),
    #[error("not a base version: {0:?} (expected X.Y, decimal numbers without a leading zero)")]
    Base(String),
    #[error("not a repository: {0:?} (expected <owner>/<name>)")]
    Repo(String),
}

/// A full commit id: 40 lowercase hex digits.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) struct Commit(String);

impl Commit {
    /// The first [`SHORT_COMMIT`] digits.
    pub(crate) fn short(&self) -> &str {
        &self.0[..SHORT_COMMIT]
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

impl FromStr for Commit {
    type Err = BadValue;

    fn from_str(text: &str) -> Result<Commit, BadValue> {
        let hex = text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        if (text.len() == 40) & hex {
            Ok(Commit(text.to_owned()))
        } else {
            Err(BadValue::Commit(text.to_owned()))
        }
    }
}

impl fmt::Display for Commit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// One number of a version: decimal digits, and no leading zero but in `0` itself.
fn number(part: &str) -> Option<u64> {
    let digits = !part.is_empty() & part.bytes().all(|b| b.is_ascii_digit());
    let no_leading_zero = (part.len() == 1) | !part.starts_with('0');
    (digits & no_leading_zero)
        .then(|| part.parse().ok())
        .flatten()
}

/// `text` as exactly `N` dot-separated [`number`]s.
fn numbers<const N: usize>(text: &str) -> Option<[u64; N]> {
    let parts: Vec<Option<u64>> = text.split('.').map(number).collect();
    let all: Option<Vec<u64>> = parts.into_iter().collect();
    all.and_then(|all| <[u64; N]>::try_from(all).ok())
}

/// A release version, `X.Y.Z`: `X.Y` from the `VERSION` file, `Z` from the history (see
/// `version`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) struct Version {
    pub(crate) major: u64,
    pub(crate) minor: u64,
    pub(crate) patch: u64,
}

impl Version {
    /// The release tag of this version: `v<X.Y.Z>`.
    pub(crate) fn tag(&self) -> String {
        format!("v{self}")
    }

    /// The version a release tag names, none for anything that is not `v<X.Y.Z>`.
    pub(crate) fn of_tag(tag: &str) -> Option<Version> {
        tag.strip_prefix('v').and_then(|v| v.parse().ok())
    }
}

impl FromStr for Version {
    type Err = BadValue;

    fn from_str(text: &str) -> Result<Version, BadValue> {
        let [major, minor, patch] =
            numbers::<3>(text).ok_or_else(|| BadValue::Version(text.to_owned()))?;
        Ok(Version {
            major,
            minor,
            patch,
        })
    }
}

impl fmt::Display for Version {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)
    }
}

/// The text of the `VERSION` file: `X.Y`, with one optional line break after it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Base {
    pub(crate) major: u64,
    pub(crate) minor: u64,
}

impl Base {
    /// The version with this base and `patch`.
    pub(crate) fn with_patch(self, patch: u64) -> Version {
        Version {
            major: self.major,
            minor: self.minor,
            patch,
        }
    }
}

impl FromStr for Base {
    type Err = BadValue;

    fn from_str(text: &str) -> Result<Base, BadValue> {
        let line = text.strip_suffix('\n').unwrap_or(text);
        let [major, minor] = numbers::<2>(line).ok_or_else(|| BadValue::Base(text.to_owned()))?;
        Ok(Base { major, minor })
    }
}

/// A GitHub repository, `<owner>/<name>`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Repo(String);

impl Repo {
    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }

    /// This repository, [`REPO`].
    pub(crate) fn hostkeeper() -> Repo {
        Repo(REPO.to_owned())
    }
}

impl FromStr for Repo {
    type Err = BadValue;

    /// `<owner>/<name>`, each part 1 or more of A-Z, a-z, 0-9, `-`, `_`, `.`.
    fn from_str(text: &str) -> Result<Repo, BadValue> {
        let part = |p: &str| {
            !p.is_empty()
                & p.bytes()
                    .all(|b| b.is_ascii_alphanumeric() | matches!(b, b'-' | b'_' | b'.'))
        };
        text.split_once('/')
            .filter(|(owner, name)| part(owner) & part(name))
            .map(|_| Repo(text.to_owned()))
            .ok_or_else(|| BadValue::Repo(text.to_owned()))
    }
}

impl fmt::Display for Repo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// The identity whose attestations a repository's release is checked against: a workflow of the
/// repository, on the refs and runners of a [`TrustedSigners`], the daemon config's type.
/// Hostkeeper's own is [`Signer::hostkeeper`], the [`SIGNER_WORKFLOW`] of [`REPO`] on
/// [`SIGNER_REF`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Signer {
    /// The repository whose attestations count.
    pub(crate) repo: String,
    /// The workflow that signs, `<owner>/<repo>/<path>`.
    pub(crate) workflow: String,
    /// The workflow's path in the repository, the refs it may run on (globs), and whether it must
    /// run on a hosted runner; `organisation` is the repository's owner.
    pub(crate) signers: TrustedSigners,
}

impl Signer {
    /// The signer of hostkeeper's own releases: [`SIGNER_WORKFLOW`] of [`REPO`] on
    /// [`SIGNER_REF`], on a hosted runner.
    pub(crate) fn hostkeeper() -> Signer {
        Signer {
            repo: REPO.to_owned(),
            workflow: SIGNER_WORKFLOW.to_owned(),
            signers: TrustedSigners {
                organisation: REPO.split('/').next().unwrap_or_default().to_owned(),
                workflow: format!(".github/workflows/{ARTIFACTS_WORKFLOW}"),
                refs: vec![SIGNER_REF.to_owned()],
                hosted_runner: true,
            },
        }
    }

    /// The one ref the signing run must have run on, when the signer allows exactly one and it
    /// is not a glob: what `gh attestation verify --source-ref` is given. Otherwise the ref is
    /// matched against the globs after the verifier answers (`check::judge`).
    pub(crate) fn exact_ref(&self) -> Option<&str> {
        match self.signers.refs.as_slice() {
            [one] if !one.contains('*') => Some(one),
            _ => None,
        }
    }

    /// The refs the signer allows, for a message: `a`, or `a or b`.
    pub(crate) fn refs_text(&self) -> String {
        self.signers.refs.join(" or ")
    }
}

/// The text the hostkeeper binary prints for `--version`: `hostkeeper X.Y.Z+<12 hex>`, the
/// release version and the first [`SHORT_COMMIT`] digits of the commit it was built from.
pub(crate) fn stamp_string(version: &Version, commit: &Commit) -> String {
    stamp_of(PROGRAM, version, commit)
}

/// The text the shipped binary `program` (one of [`STAMPED`]) prints for `--version`:
/// `<program> X.Y.Z+<12 hex>`. The coordinator's is `hostkeeper-coordinator X.Y.Z+<12 hex>`, the coordinator updater's
/// `hostkeeper-coordinator-update X.Y.Z+<12 hex>`, the command line's `hk X.Y.Z+<12 hex>`.
pub(crate) fn stamp_of(program: &str, version: &Version, commit: &Commit) -> String {
    format!("{program} {version}+{}", commit.short())
}

/// A platform: an OS and CPU family. The set is closed; the daemon knows its own from the target
/// it was compiled for. The instruction-set levels inside a family are the build's business, held
/// inside one package.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, clap::ValueEnum)]
pub(crate) enum Platform {
    #[value(name = "linux-x86_64")]
    LinuxX86_64,
    #[value(name = "linux-arm64")]
    LinuxArm64,
    #[value(name = "macos-arm64")]
    MacosArm64,
}

impl Platform {
    /// The platforms a release ships: all three. A release that lacks the assets of one of them
    /// is refused (`check`).
    pub(crate) const RELEASED: [Platform; 3] = [
        Platform::LinuxX86_64,
        Platform::LinuxArm64,
        Platform::MacosArm64,
    ];

    /// The platform's name, in asset names and a manifest.
    pub(crate) fn name(self) -> &'static str {
        match self {
            Platform::LinuxX86_64 => "linux-x86_64",
            Platform::LinuxArm64 => "linux-arm64",
            Platform::MacosArm64 => "macos-arm64",
        }
    }

    /// The architecture as a deb and as an rpm name it, for a Linux platform; none for macOS,
    /// which has neither.
    pub(crate) fn linux_arches(self) -> Option<(&'static str, &'static str)> {
        match self {
            Platform::LinuxX86_64 => Some(("amd64", "x86_64")),
            Platform::LinuxArm64 => Some(("arm64", "aarch64")),
            Platform::MacosArm64 => None,
        }
    }
}

/// A service whose package a release builds. Hostkeeper is the
/// default of every verb that takes one, so a verb given no service does what it did before there
/// were two.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, clap::ValueEnum)]
pub(crate) enum Service {
    /// The daemon's own package, for its self-update.
    #[default]
    #[value(name = "hostkeeper")]
    Hostkeeper,
    /// The example service of `examples/hello`.
    #[value(name = "hello")]
    Hello,
    /// The boot server of network install (`crates/hostkeeper-pxe`).
    #[value(name = "pxe")]
    Pxe,
}

impl Service {
    /// The service's name: its package name and its binary.
    pub(crate) fn name(self) -> &'static str {
        match self {
            Service::Hostkeeper => PROGRAM,
            Service::Hello => HELLO,
            Service::Pxe => PXE_SERVICE,
        }
    }
}

/// What a version is followed by in the version of the failing build of hello.
pub(crate) const FAIL_READY_SUFFIX: &str = "-fail-ready";

/// What a version is followed by in the Debian version of the failing build's `.deb`
/// ([`Package::deb_version`]): `X.Y.Z~fail.ready`. A `~` sorts before everything, the end of the
/// version included, so dpkg and apt order the failing build below the release `X.Y.Z` it is built
/// from; never above it, as `X.Y.Z-fail-ready` (a Debian revision `ready` of `X.Y.Z-fail`) would.
/// The service version stays [`FAIL_READY_SUFFIX`]'s: a service version allows no `~`.
pub(crate) const FAIL_READY_DEB_SUFFIX: &str = "~fail.ready";

/// The repository entry an apt entry of a release names (`/etc/hostkeeper/repositories/<name>.sources`
/// on a host): the shared repository's `testing` suite.
pub(crate) const TESTING_ENTRY: &str = "komira-testing";

/// The repository entry the apt entry of hello's failing build names: the suite `testing-fail` of
/// the same repository, which holds that build alone (docs/design/packages-native.md, section
/// 10.10).
pub(crate) const TESTING_FAIL_ENTRY: &str = "komira-testing-fail";

/// One kind of package a release carries: each has a native package per platform it is built for
/// ([`Package::platforms`]). The release carries hostkeeper's package, hello's and hello's failing
/// build, the same package started with `--fail-ready`, whose `.deb` alone is released, and
/// pxe's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Package {
    Hostkeeper,
    Hello,
    HelloFailReady,
    Pxe,
}

/// The platforms of the pxe package: both Linux platforms, no Mac.
const PXE_PLATFORMS: [Platform; 2] = [Platform::LinuxX86_64, Platform::LinuxArm64];

impl Package {
    /// Every package, hostkeeper's first.
    pub(crate) const ALL: [Package; 4] = [
        Package::Hostkeeper,
        Package::Hello,
        Package::HelloFailReady,
        Package::Pxe,
    ];

    /// The platforms a release ships the package for, in [`Platform::RELEASED`] order: every one,
    /// but the two Linux platforms for pxe.
    pub(crate) fn platforms(self) -> &'static [Platform] {
        match self {
            Package::Hostkeeper | Package::Hello | Package::HelloFailReady => &Platform::RELEASED,
            Package::Pxe => &PXE_PLATFORMS,
        }
    }

    /// The package `service` gives with or without `--fail-ready`; none for hostkeeper's failing
    /// build, which does not exist.
    pub(crate) fn of(service: Service, fail_ready: bool) -> Option<Package> {
        match (service, fail_ready) {
            (Service::Hostkeeper, false) => Some(Package::Hostkeeper),
            (Service::Hello, false) => Some(Package::Hello),
            (Service::Hello, true) => Some(Package::HelloFailReady),
            (Service::Pxe, false) => Some(Package::Pxe),
            (Service::Hostkeeper | Service::Pxe, true) => None,
        }
    }

    /// The service the package is of: its name is the package's and binary's.
    pub(crate) fn service(self) -> Service {
        match self {
            Package::Hostkeeper => Service::Hostkeeper,
            Package::Hello | Package::HelloFailReady => Service::Hello,
            Package::Pxe => Service::Pxe,
        }
    }

    /// The version the package and its manifest carry for the release `version`: the
    /// release's own, or for the failing build the release's followed by [`FAIL_READY_SUFFIX`].
    pub(crate) fn version_text(self, version: &Version) -> String {
        match self {
            Package::Hostkeeper | Package::Hello | Package::Pxe => version.to_string(),
            Package::HelloFailReady => format!("{version}{FAIL_READY_SUFFIX}"),
        }
    }

    /// The Debian version of the package's `.deb` for the release `version`: the release's own,
    /// or for the failing build the release's followed by [`FAIL_READY_DEB_SUFFIX`], which a
    /// service version cannot carry, so its `.deb` is never taken for the release's.
    pub(crate) fn deb_version(self, version: &Version) -> String {
        match self {
            Package::Hostkeeper | Package::Hello | Package::Pxe => version.to_string(),
            Package::HelloFailReady => format!("{version}{FAIL_READY_DEB_SUFFIX}"),
        }
    }

    /// The repository entry the package's apt entry names: [`TESTING_FAIL_ENTRY`] for the failing
    /// build, [`TESTING_ENTRY`] for every other.
    pub(crate) fn repository_entry(self) -> &'static str {
        match self {
            Package::Hostkeeper | Package::Hello | Package::Pxe => TESTING_ENTRY,
            Package::HelloFailReady => TESTING_FAIL_ENTRY,
        }
    }

    /// The file name of the native package of the release `version` for `platform` that the
    /// release ships as an asset and publishes to the repository (docs/design/packages-native.md,
    /// items A21 and A23): `<service>_<v>_<deb>.deb` on a Linux platform,
    /// `<service>-<v>-macos-arm64.pkg` on macOS, on the package's platforms. hostkeeper's are the
    /// daemon's `.deb` that nfpm builds and the installer ([`installer_name`]), which
    /// [`asset_names`] lists with the daemon's other packages. Hello's failing build has its
    /// `.deb` alone, `hello_<v>-fail-ready_<deb>.deb`, named by its service version: its Debian
    /// version ([`Package::deb_version`]) carries a `~`, which an asset name does not, and the
    /// suite `testing-fail` lists it under that version. Its `.pkg` is not released, so no Mac is
    /// ordered it.
    pub(crate) fn native_name(self, version: &Version, platform: Platform) -> Option<String> {
        if !self.platforms().contains(&platform) {
            return None;
        }
        let service = self.service().name();
        let text = self.version_text(version);
        match platform.linux_arches() {
            Some((deb, _)) => Some(format!("{service}_{text}_{deb}.deb")),
            None if self == Package::HelloFailReady => None,
            None => Some(format!(
                "{service}-{text}-{}{INSTALLER_SUFFIX}",
                platform.name()
            )),
        }
    }
}

/// The file name of the installer pkg of `version`, the first install of a Mac (design section
/// 5.9): `hostkeeper-<v>-macos-arm64.pkg`.
pub(crate) fn installer_name(version: &Version) -> String {
    format!(
        "{PROGRAM}-{version}-{}{INSTALLER_SUFFIX}",
        Platform::MacosArm64.name()
    )
}

/// The file name of the bootstrap pkg of `version`, the one-time install of a new Mac that Apple
/// Business runs (docs/design/mac-bootstrap.md): `hostkeeper-bootstrap-<v>-macos-arm64.pkg`.
pub(crate) fn bootstrap_installer_name(version: &Version) -> String {
    format!(
        "{PROGRAM}-bootstrap-{version}-{}{INSTALLER_SUFFIX}",
        Platform::MacosArm64.name()
    )
}

/// The file name of the bundle of the asset `name`.
pub(crate) fn bundle_of(name: &str) -> String {
    format!("{name}{BUNDLE_SUFFIX}")
}

/// Whether the file name `name` is a provenance bundle's.
pub(crate) fn is_bundle(name: &str) -> bool {
    name.ends_with(BUNDLE_SUFFIX)
}

/// Every asset of the release of `version` for `platforms`, sorted. This is the one list of
/// asset names; [`SUMS`] lists every one of them that is neither itself nor a bundle, and every
/// asset with a bundle (`<asset>.sigstore.json`) is attested. Per platform `<p>`:
///
/// - `hostkeeper-<v>-<p>.tar.gz`, the binary;
/// - `hostkeeper-<v>-<p>.cdx.json`, the SBOM;
/// - `hk-<v>-<p>.tar.gz`, the operator's command line (the one file `hk`), and
///   `hk-<v>-<p>.cdx.json`, its SBOM;
///
/// and on Linux, with the deb and rpm architecture `<deb>` and `<rpm>`:
///
/// - `hostkeeper-coordinator-<v>-<p>.tar.gz`, the coordinator's binary;
/// - `hostkeeper_<v>_<deb>.deb` and `hostkeeper-<v>-1.<rpm>.rpm`, the daemon's Linux packages, and
///   `hostkeeper-coordinator_<v>_<deb>.deb` and `hostkeeper-coordinator-<v>-1.<rpm>.rpm`, the
///   coordinator's (attested);
/// - `hostkeeper-coordinator-<v>-<p>.image.tar`, the coordinator's OCI image;
/// - `hostkeeper-coordinator-<v>-<p>.cdx.json`, its SBOM;
/// - `hostkeeper-coordinator-update-<v>-<p>.tar.gz`, the coordinator updater's binary, and
///   `hostkeeper-coordinator-update-<v>-<p>.cdx.json`, its SBOM;
///
/// and on macOS `hostkeeper-<v>-macos-arm64.pkg`, the installer ([`installer_name`]), and
/// `hostkeeper-bootstrap-<v>-macos-arm64.pkg`, the bootstrap pkg ([`bootstrap_installer_name`]);
///
/// and the native packages of the services ([`Package::native_name`]): `hello_<v>_<deb>.deb` and
/// the failing build's `hello_<v>-fail-ready_<deb>.deb` on each Linux platform,
/// `hello-<v>-macos-arm64.pkg` on macOS and
/// `pxe_<v>_<deb>.deb` on each Linux platform (attested);
/// hostkeeper's own are its `.deb` and its installer above, each listed once;
///
/// the bundle of each binary tarball (the four programs'), Linux package, installer, native
/// package and image; when both Linux platforms are given, once, the coordinator's image index
/// `hostkeeper-coordinator-<v>.image.json` ([`super::image_index`]) and its bundle; and once,
/// [`NETBOOT`] (the boot sets of network install) and its bundle, and `SHA256SUMS`.
pub(crate) fn asset_names(version: &Version, platforms: &[Platform]) -> Vec<String> {
    let mut names = vec![SUMS.to_owned(), NETBOOT.to_owned(), bundle_of(NETBOOT)];
    let linux = [Platform::LinuxX86_64, Platform::LinuxArm64];
    if linux.iter().all(|p| platforms.contains(p)) {
        let index = super::image_index::index_name(version);
        names.push(bundle_of(&index));
        names.push(index);
    }
    for &platform in platforms {
        let p = platform.name();
        let mut attested = vec![
            format!("{PROGRAM}-{version}-{p}.tar.gz"),
            format!("{HK}-{version}-{p}.tar.gz"),
        ];
        // hostkeeper's native packages are its `.deb` and its installer, listed below.
        for kind in Package::ALL.iter().filter(|k| **k != Package::Hostkeeper) {
            attested.extend(kind.native_name(version, platform));
        }
        names.push(format!("{PROGRAM}-{version}-{p}.cdx.json"));
        names.push(format!("{HK}-{version}-{p}.cdx.json"));
        if let Some((deb, rpm)) = platform.linux_arches() {
            attested.extend([
                format!("{COORDINATOR}-{version}-{p}.tar.gz"),
                format!("{PROGRAM}_{version}_{deb}.deb"),
                format!("{PROGRAM}-{version}-1.{rpm}.rpm"),
                format!("{COORDINATOR}_{version}_{deb}.deb"),
                format!("{COORDINATOR}-{version}-1.{rpm}.rpm"),
                format!("{COORDINATOR}-{version}-{p}.image.tar"),
                format!("{COORDINATOR_UPDATE}-{version}-{p}.tar.gz"),
            ]);
            names.push(format!("{COORDINATOR}-{version}-{p}.cdx.json"));
            names.push(format!("{COORDINATOR_UPDATE}-{version}-{p}.cdx.json"));
        }
        if platform == Platform::MacosArm64 {
            attested.push(installer_name(version));
            attested.push(bootstrap_installer_name(version));
        }
        names.extend(attested.iter().map(|a| bundle_of(a)));
        names.extend(attested);
    }
    names.sort();
    names
}

/// The assets of `version` that [`SUMS`] lists: all but itself and the bundles.
pub(crate) fn summed_names(version: &Version) -> Vec<String> {
    asset_names(version, &Platform::RELEASED)
        .into_iter()
        .filter(|n| (n != SUMS) & !is_bundle(n))
        .collect()
}

/// The assets of `version` that are attested: those with a bundle.
pub(crate) fn attested_names(version: &Version) -> Vec<String> {
    asset_names(version, &Platform::RELEASED)
        .iter()
        .filter_map(|n| n.strip_suffix(BUNDLE_SUFFIX))
        .map(str::to_owned)
        .collect()
}

#[cfg(test)]
mod tests;
