//! `cargo xtask <verb>`: the CI steps of this repository, as Rust with tests, so a workflow step
//! is one command.
//!
//! - `install-tool`: check a downloaded tool against its pinned SHA-256 and install it
//!   (`install`).
//! - `farm-workers` and `farm-table`: the farm lane's two checks that are not builds: buck2 has
//!   the farm's workers, and the generated build table is fresh (a stale one is handed over as a
//!   patch) (`farm`).
//! - `mac-farm`: one Cargo command of this workspace on a Mac of the build farm, from a Linux
//!   runner, as one Remote Execution action whose inputs are the checkout, the crates of
//!   `Cargo.lock` and the pinned Rust toolchain; the files it names with `--output` are written
//!   back into the checkout (`mac_farm`, docs/design/mac-farm.md).
//! - `release <verb>`: the release steps: the version of a commit, the release plan, the check
//!   and publication of a release's assets, the native packages of the services and the
//!   `targets` that deploy them (`release`).
//! - `advisories`: the security advisories against the dependencies in `Cargo.lock`, kept in
//!   one GitHub issue that it opens, rewrites and closes (`advisories`).
//! - `trusted-root`: the Sigstore trusted root every package of a release carries, held against
//!   the live one, with the difference kept in one GitHub issue that it opens, rewrites and
//!   closes (`trusted_root`).
//! - `netinstall-report`: the measurement of network install (item N11 of
//!   `docs/design/network-install.md`): one machine's events from power-on to serving and the
//!   intervals between them, from the times `hostkeeper-pxe` and the coordinator recorded
//!   (`netinstall_report`). The end-to-end job `net-install` runs it; an operator
//!   runs it once on the first real machine (`docs/operations/network-install.md`).
//! - `channels <verb>`: a release's Linux packages (deb and rpm, the daemon's and the
//!   coordinator's) and its macOS installer (signed by the release, not notarized) reaching the repositories at
//!   `packages.komira.ai`: testing first, the install checks, then the decision to promote and
//!   the promotion. Copied from komira-ai/tierstore (`channels`).
//! - `repository check <base-url-or-dir>`: the conformance check of the hostkeeper repository
//!   format (`docs/deploy/package-repositories.md`): the descriptor, the keyring and the layout
//!   of a repository, judged by the rules a coordinator adds it by, so a publisher can test a
//!   tree before publishing it (`repository`).
//! - `debs`: the Debian packages a CI job installs with `dpkg`, pinned by version and SHA-256 in a
//!   file of `.github/debs/`, kept from the actions cache or fetched from the pinned mirrors in
//!   turn (`debs`), so that no job runs `apt-get`.
//! - `deb-gzip`: a Debian package with its zstd members written again as gzip, for buildrules'
//!   black-box runner, which refuses zstd; the guest packages of the service-manager contract's
//!   VM tests go through it (`deb_gzip`).
//! - `netboot-iso`: the Ubuntu ISO of a network-install job, by its pin in
//!   `packaging/netboot/pins.toml`, from the pinned URL or the mirrors given in turn
//!   (`netboot_iso`).
//! - `pack-deb`: a `.deb` of the files and directories a build names, for the guest of a
//!   black-box test, written by the release's own `.deb` writer (`pack_deb`).
//! - `db-backup`: one dump of the coordinator's database into a directory of dumps, keeping the
//!   newest of them (`db_backup`). Not a CI step: the backup timer of the compose deployment runs
//!   it (`docs/deploy/coordinator/`).
//!
//! The crate also builds one shipped program, `hostkeeper-coordinator-update`
//! ([`coordinator_update_main`]): the machine that runs the coordinator's container installs the
//! newest attested release by itself and replaces the container, with a rollback to the old one
//! when the new one is not ready (`coordinator_update`). It is no CI step: the update timer of
//! that machine runs it (`docs/deploy/coordinator-update.md`), and each release ships it as an
//! attested tarball for the two Linux platforms, so nothing is built on that machine.
//!
//! The workflows that call them are in `.github/workflows`; `tests/workflows` holds each of
//! them to the rules of this repository. The crate's exports are [`main`], the entry point of
//! `xtask`, and [`coordinator_update_main`], the entry point of `hostkeeper-coordinator-update`;
//! with the feature `test-support`, which only this crate's own tests turn on, it also exports
//! `test_support`, what its integration tests need of its internals.

mod advisories;
mod channels;
mod coordinator_update;
mod db_backup;
mod deb_gzip;
mod debs;
mod farm;
mod install;
mod mac_farm;
mod mirrored;
mod netboot_iso;
mod netinstall_report;
mod pack_deb;
mod release;
mod repository;
mod stamp;
mod trusted_root;

#[cfg(feature = "test-support")]
pub use release::test_support;

#[cfg(test)]
mod testdir;

use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand};

use coordinator_update::public::{self, UreqWeb};

/// Why a verb failed.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
enum Error {
    #[error(transparent)]
    Install(#[from] install::Error),
    /// Flags that do not fit together (exit status 2, like a clap error).
    #[error(transparent)]
    Usage(#[from] install::UnpackFlags),
    #[error(transparent)]
    Release(#[from] release::Error),
    #[error(transparent)]
    Advisories(#[from] advisories::Error),
    #[error(transparent)]
    TrustedRoot(#[from] trusted_root::Error),
    #[error(transparent)]
    NetinstallReport(#[from] netinstall_report::Error),
    #[error(transparent)]
    DbBackup(#[from] db_backup::Error),
    #[error(transparent)]
    Channels(#[from] channels::Error),
    #[error(transparent)]
    DebGzip(#[from] deb_gzip::Error),
    #[error(transparent)]
    Debs(#[from] debs::Error),
    #[error(transparent)]
    NetbootIso(#[from] netboot_iso::Error),
    #[error(transparent)]
    PackDeb(#[from] pack_deb::Error),
    #[error(transparent)]
    Farm(#[from] farm::Error),
    #[error(transparent)]
    MacFarm(#[from] mac_farm::Error),
    /// The roots of `--ca-bundle` could not be read.
    #[error(transparent)]
    CaBundle(#[from] release::ports::PortError),
}

#[derive(Parser)]
#[command(name = "cargo xtask", about = "The CI steps of this repository")]
struct Cli {
    #[command(subcommand)]
    verb: Verb,
}

#[derive(Subcommand)]
enum Verb {
    /// Check a downloaded file against its pinned SHA-256 and install it (mode 0755).
    InstallTool {
        /// The downloaded file (the workflow's `curl --proto =https` step wrote it, or the
        /// actions cache restored it).
        #[arg(long)]
        download: PathBuf,
        /// The SHA-256 of the download (before unpacking), 64 lowercase hex digits.
        #[arg(long)]
        sha256: install::Sha256,
        /// The file to install; its directory is created when missing.
        #[arg(long)]
        out: PathBuf,
        /// How the download is packed (default: it is the file).
        #[arg(long, value_enum)]
        extract: Option<install::Format>,
        /// The file to take out of a tar (`--extract tar.gz`): its path inside the archive.
        #[arg(long)]
        member: Option<PathBuf>,
    },
    /// The farm lane's check that buck2 has the farm's worker property set, before anything is
    /// built (docs/farm.md); it builds nothing.
    FarmWorkers {
        /// The buck2 program (the workflow installed the pinned release there).
        #[arg(long)]
        buck2: PathBuf,
    },
    /// The farm lane's check that the generated build table is fresh, by the `buildrules` command
    /// line the step before built; a stale table's fix is written as a patch and told in the job
    /// summary, and the check fails (docs/farm.md).
    FarmTable {
        /// The buck2 program, which `buildrules sync` is given.
        #[arg(long)]
        buck2: PathBuf,
        /// The `buildrules` command line (the step before built it on the farm, to this file).
        #[arg(long)]
        buildrules: PathBuf,
        /// Where a stale table's fix, the patch of `buildrules sync`, is written.
        #[arg(long)]
        patch: PathBuf,
        /// The job summary: a stale table's fix is told there.
        #[arg(long)]
        summary: PathBuf,
        /// The repository of the run (`owner/name`), for the command that applies the patch.
        #[arg(long)]
        repo: String,
        /// The run's id, for the same command.
        #[arg(long)]
        run_id: u64,
    },
    /// One Cargo command of this workspace on a Mac of the build farm, as one Remote Execution
    /// action from this machine (docs/design/mac-farm.md): the checkout, the crates of
    /// `Cargo.lock` for aarch64-apple-darwin and the pinned Rust toolchain are its inputs, its
    /// stdout and stderr are printed, and each `--output` is written back into the checkout.
    /// Ends 0 only when the command exited 0 and every output was written; prints a notice and
    /// ends 0 when `--address` is empty.
    MacFarm(mac_farm::Args),
    /// The release steps: version, package, plan, check and publish.
    Release {
        #[command(subcommand)]
        verb: release::Verb,
    },
    /// Run `cargo deny check advisories` and keep its findings in one issue: open it, rewrite
    /// its body, or comment and close it when none remain. Exits 0 whatever it finds.
    Advisories {
        /// The repository of the issue, `<owner>/<repo>` (on Actions, `github.repository`).
        #[arg(long)]
        repo: release::contract::Repo,
    },
    /// Compare the Sigstore trusted root every package of a release carries with the live one
    /// and keep the difference in one issue: open it, rewrite its body, or comment and close it
    /// when they are the same again. Exits 0 whatever it finds.
    TrustedRoot {
        /// The repository of the issue, `<owner>/<repo>` (on Actions, `github.repository`).
        #[arg(long)]
        repo: release::contract::Repo,
        /// The committed root (`packaging/sigstore/trusted_root.json`).
        #[arg(long)]
        committed: PathBuf,
        /// The live root, as `gh attestation trusted-root` printed it.
        #[arg(long)]
        live: PathBuf,
    },
    /// The measurement of network install: one machine's events from power-on to serving and
    /// the intervals between them, with the person's wait apart from the machine's time, from
    /// the log of `pxe serve` and the operator API's answers about its request and
    /// host, as canonical JSON. Reads no clock.
    NetinstallReport(netinstall_report::Flags),
    /// A `.deb` of the files (`--file <dest>=<src>`) and directories (`--tree <dest>=<dir>`) a
    /// build names, for the guest of a black-box test: owned by root, dated 0, the same bytes for
    /// the same inputs.
    PackDeb(pack_deb::Flags),
    /// One backup of the coordinator's database: run the dump command after `--` with its
    /// output into a new numbered file of `--into` (mode 0600), and keep the newest `--keep`
    /// dumps. A dump that fails or writes nothing is not kept, and removes no older one.
    DbBackup(db_backup::Flags),
    /// A release's Linux packages and macOS installer reaching `packages.komira.ai`: the settings
    /// gate of those jobs, the job's AWS role, the read, merge, sign and write of each
    /// repository, the installer's upload and promotion, the install checks, and the decision to
    /// promote.
    Channels {
        #[command(subcommand)]
        verb: channels::Verb,
    },
    /// Write the Debian package `--deb` to `--out` with each zstd member (`data.tar.zst`,
    /// `control.tar.zst`) as gzip, every other member as it is: a package buildrules' black-box
    /// runner unpacks. One line saying what it renamed.
    DebGzip {
        /// The package.
        #[arg(long)]
        deb: PathBuf,
        /// The file the package is written to.
        #[arg(long)]
        out: PathBuf,
    },
    /// Make `--dir` hold exactly the Debian packages the pins file pins for this host's
    /// architecture: keep each file already there whose SHA-256 is its pin's, fetch each missing
    /// one from the pinned mirrors in turn (three rounds), and refuse a file of other bytes or
    /// one no pin names. One line per package.
    Debs {
        /// The pins file (`.github/debs/<set>.toml`).
        #[arg(long)]
        pins: PathBuf,
        /// The directory the actions cache restores and saves; created when missing.
        #[arg(long)]
        dir: PathBuf,
        /// The roots a download trusts: every certificate of this PEM file.
        #[arg(long, default_value = coordinator_update::public::CA_BUNDLE)]
        ca_bundle: PathBuf,
    },
    /// The conformance check of the hostkeeper repository format
    /// (`docs/deploy/package-repositories.md`): the descriptor, the keyring and the layout of a
    /// repository judged by the rules a coordinator adds it by, for a publisher to run before
    /// publishing.
    Repository {
        #[command(subcommand)]
        verb: repository::Verb,
    },
    /// Fetch the ISO of a boot set of network install into `--dir`, by its pin in the pins
    /// file: from the pinned URL, then each `--mirror` in turn (three rounds), its size and
    /// SHA-256 checked. A file of its name and pin already there is kept.
    NetbootIso {
        /// The pins of the boot sets (`packaging/netboot/pins.toml`).
        #[arg(long)]
        pins: PathBuf,
        /// The platform whose ISO is fetched (`linux-x86_64`, `linux-arm64`).
        #[arg(long)]
        platform: String,
        /// The directory the ISO is written into, under the file name of its URL.
        #[arg(long)]
        dir: PathBuf,
        /// A base URL that stands for the pinned URL's `https://<host>`, tried after it.
        #[arg(long)]
        mirror: Vec<String>,
        /// The roots a download trusts: every certificate of this PEM file.
        #[arg(long, default_value = coordinator_update::public::CA_BUNDLE)]
        ca_bundle: PathBuf,
    },
}

fn run(cli: Cli) -> Result<Vec<String>, Error> {
    match cli.verb {
        Verb::InstallTool {
            download,
            sha256,
            out,
            extract,
            member,
        } => {
            let unpack = install::Unpack::new(extract, member)?;
            Ok(vec![install::install_tool(
                &download, &sha256, &unpack, &out,
            )?])
        }
        Verb::FarmWorkers { buck2 } => Ok(vec![farm::workers(&buck2)?]),
        Verb::FarmTable {
            buck2,
            buildrules,
            patch,
            summary,
            repo,
            run_id,
        } => {
            let handoff = farm::Handoff {
                patch,
                summary,
                repo,
                run_id,
            };
            Ok(vec![farm::fresh_table(
                &buildrules,
                &buck2,
                &handoff,
                &mut std::io::stderr(),
            )?])
        }
        Verb::MacFarm(args) => Ok(mac_farm::run(&args)?),
        Verb::Release { verb } => Ok(release::run(verb, release::real::connect)?),
        Verb::Advisories { repo } => {
            let adapters = release::real::connect();
            let ports = release::ports::Adapters::ports(&adapters);
            Ok(advisories::sync(ports.advisories, ports.runs, &repo)?)
        }
        Verb::TrustedRoot {
            repo,
            committed,
            live,
        } => {
            let adapters = release::real::connect();
            let ports = release::ports::Adapters::ports(&adapters);
            Ok(trusted_root::sync(&committed, &live, ports.runs, &repo)?)
        }
        Verb::NetinstallReport(flags) => Ok(netinstall_report::run(&flags)?),
        Verb::PackDeb(flags) => Ok(pack_deb::run(&flags)?),
        Verb::DbBackup(flags) => Ok(db_backup::run(&flags)?),
        Verb::Channels { verb } => Ok(channels::run(verb, &release::real::exec())?),
        Verb::Repository { verb } => Ok(repository::run(
            verb,
            &channels::host::ExecHost(&release::real::exec()),
        )?),
        Verb::DebGzip { deb, out } => Ok(vec![deb_gzip::run(&deb, &out)?]),
        Verb::Debs {
            pins,
            dir,
            ca_bundle,
        } => {
            let arch = debs::Arch::of(std::env::consts::ARCH)?;
            let web = UreqWeb::new(&public::roots(&ca_bundle)?);
            Ok(vec![debs::run(
                &pins,
                arch,
                &dir,
                &web,
                &std::thread::sleep,
            )?])
        }
        Verb::NetbootIso {
            pins,
            platform,
            dir,
            mirror,
            ca_bundle,
        } => {
            let web = UreqWeb::new(&public::roots(&ca_bundle)?);
            Ok(vec![netboot_iso::run(
                &pins,
                &platform,
                &mirror,
                &dir,
                &web,
                &std::thread::sleep,
            )?])
        }
    }
}

/// The entry point of the `xtask` binary.
pub fn main() -> ExitCode {
    match run(Cli::parse()) {
        Ok(lines) => {
            for line in lines {
                println!("{line}");
            }
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("xtask: {e}");
            match e {
                Error::Usage(_)
                | Error::Channels(channels::Error::Usage(_))
                | Error::MacFarm(mac_farm::Error::Usage(_)) => ExitCode::from(2),
                Error::Install(_)
                | Error::Release(_)
                | Error::Advisories(_)
                | Error::TrustedRoot(_)
                | Error::NetinstallReport(_)
                | Error::DbBackup(_)
                | Error::Channels(_)
                | Error::DebGzip(_)
                | Error::Debs(_)
                | Error::NetbootIso(_)
                | Error::PackDeb(_)
                | Error::Farm(_)
                | Error::MacFarm(_)
                | Error::CaBundle(_) => ExitCode::FAILURE,
            }
        }
    }
}

/// The command line of `hostkeeper-coordinator-update`: the flags of one run, and `--version`.
#[derive(Parser)]
#[command(
    name = "hostkeeper-coordinator-update",
    version = stamp::version(),
    about = "Roll the coordinator's container forward to the newest published release, on the \
             machine that runs it: download the release's image tarball from GitHub's public \
             URLs (no token), check its sum and its attestation offline with the pinned gh, \
             load it, check what docker loaded, create the new container with the old one's \
             command line, mounts and volumes, and replace the old one once the new one is \
             ready; when it is not, the old one is started again and the version is marked \
             failed. Changes nothing when the running version is at least the target, or when \
             GitHub's limit of requests without a token is used up."
)]
struct UpdateCli {
    #[command(flatten)]
    flags: coordinator_update::Flags,
}

/// One run of `hostkeeper-coordinator-update` with its flags, against GitHub's public URLs, the
/// pinned `gh` offline, `curl` and docker.
fn run_update(cli: &UpdateCli) -> Result<Vec<String>, coordinator_update::Error> {
    use coordinator_update::{offline, public};
    let flags = &cli.flags;
    let roots = public::roots(&flags.ca_bundle)?;
    let web = public::UreqWeb::new(&roots);
    let releases = public::PublicReleases {
        web: &web,
        api: &flags.github_api_url,
        site: &flags.github_url,
        cache: &flags.download_dir,
    };
    let exec = release::real::exec();
    let trust = offline::OwnedByRootOr {
        uid: rustix::process::geteuid().as_raw(),
    };
    let verifier = offline::OfflineGh {
        gh: &flags.gh,
        trusted_root: &flags.trusted_root,
        home: &flags.download_dir.join(coordinator_update::GH_HOME),
        exec: &exec,
        trust: &trust,
    };
    coordinator_update::run(flags, &releases, &verifier, &exec)
}

/// The entry point of the `hostkeeper-coordinator-update` binary: the report lines on stdout and
/// exit 0, or the reason on stderr and exit 1 (2 for flags clap refuses).
pub fn coordinator_update_main() -> ExitCode {
    match run_update(&UpdateCli::parse()) {
        Ok(lines) => {
            for line in lines {
                println!("{line}");
            }
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("hostkeeper-coordinator-update: {e}");
            ExitCode::FAILURE
        }
    }
}
