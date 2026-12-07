//! The packages of the contract's fixtures, as the daemon and apt install every package: `.deb`s
//! built at run time with the VM's `dpkg-deb`, in a repository on the VM's disk with the suite
//! [`SUITE`] and its one component `main`, `InRelease` clear-signed by a key made for the case with
//! the VM's `gpg`, and the host's `file:` entry of it with that key as its `Signed-By`; and the one
//! `apt` entry an order carries for a version of a service (the shape of the device tests'
//! `tests/shared/aptrepo.rs`, which this program cannot include: its key's home comes from
//! `hostkeeper-testkit`, a dev-dependency only).

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use hostkeeper_proto::hostkeeper::release::v1::{
    Hook, InstallerBounds, Manifest, StepBounds, Target,
};
use sha2::{Digest, Sha256};

use crate::rig::{dir, file, run_ok};

/// The suite of the repository.
pub const SUITE: &str = "hk";
/// The `Origin` and `Label` of its `Release`.
pub const ORIGIN: &str = "hkcontract";
/// The `min_hostkeeper` of an entry's manifest: below every version a case runs.
const MIN_HOSTKEEPER: &str = "0.1.0";

/// The VM's dpkg architecture.
pub fn architecture() -> String {
    run_ok("dpkg", &["--print-architecture"]).trim().to_owned()
}

/// The SHA-256 of `bytes`, lower-case hex.
fn sha256(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// One file of a package: its path relative to the root, its bytes and its mode.
pub struct File {
    pub path: String,
    pub bytes: Vec<u8>,
    pub mode: u32,
}

impl File {
    pub fn new(path: &str, bytes: impl Into<Vec<u8>>, mode: u32) -> File {
        File {
            path: path.to_owned(),
            bytes: bytes.into(),
            mode,
        }
    }
}

/// A package the repository lists: its name, version and the `.deb`'s SHA-256, the pin of its
/// entry.
pub struct Published {
    pub package: String,
    pub version: String,
    pub sha256: String,
}

/// A signed repository in a directory of the case's.
pub struct Repo {
    dir: PathBuf,
    trees: PathBuf,
    /// The key's gpg home, mode 0700, and the key's fingerprint.
    home: PathBuf,
    fingerprint: String,
    /// The index's stanzas so far.
    stanzas: Vec<String>,
}

impl Repo {
    /// The repository `name` below `base` (a directory apt can read), with a new key.
    pub fn new(base: &Path, name: &str) -> Repo {
        let dir_of = |sub: &str, mode: u32| {
            let path = base.join(format!("{name}-{sub}"));
            dir(&path, mode);
            path
        };
        let repo = Repo {
            dir: dir_of("repo", 0o755),
            trees: dir_of("trees", 0o755),
            home: dir_of("gpg", 0o700),
            fingerprint: String::new(),
            stanzas: Vec::new(),
        };
        repo.gpg(&[
            "--pinentry-mode",
            "loopback",
            "--passphrase",
            "",
            "--quick-gen-key",
            &format!("{name} <{name}@example.invalid>"),
            "default",
            "default",
            "never",
        ]);
        let listing = repo.gpg(&["--with-colons", "--list-keys"]);
        let fingerprint = listing
            .lines()
            .find_map(|line| line.strip_prefix("fpr:"))
            .and_then(|rest| rest.split(':').nth(8))
            .expect("the key's fingerprint")
            .to_owned();
        Repo {
            fingerprint,
            ..repo
        }
    }

    /// `gpg` in the key's home with `args`, which must exit 0; its standard output.
    fn gpg(&self, args: &[&str]) -> String {
        let home = self.home.to_str().expect("a UTF-8 path");
        let mut all = vec!["--batch", "--no-tty", "--homedir", home];
        all.extend_from_slice(args);
        run_ok("gpg", &all)
    }

    /// Builds `package` at `version` of `files`, adds it to the index and signs the suite again.
    pub fn publish(&mut self, package: &str, version: &str, files: &[File]) -> Published {
        let architecture = architecture();
        let tree = self.trees.join(format!("{package}-{version}"));
        for one in files {
            let path = tree.join(&one.path);
            dir(path.parent().expect("a parent"), 0o755);
            file(&path, &one.bytes, one.mode);
        }
        let control = format!(
            "Package: {package}\nVersion: {version}\nArchitecture: {architecture}\n\
             Maintainer: hostkeeper tests <tests@example.invalid>\n\
             Description: a fixture package of the service-manager contract\n"
        );
        dir(&tree.join("DEBIAN"), 0o755);
        file(&tree.join("DEBIAN/control"), control.as_bytes(), 0o644);
        let pool = self.dir.join("pool/main");
        dir(&pool, 0o755);
        let name = format!("{package}_{version}_{architecture}.deb");
        let deb = pool.join(&name);
        let (tree_arg, deb_arg) = (
            tree.to_str().expect("a UTF-8 path"),
            deb.to_str().expect("a UTF-8 path"),
        );
        run_ok(
            "dpkg-deb",
            &[
                "--root-owner-group",
                "-Zgzip",
                "-z1",
                "--build",
                tree_arg,
                deb_arg,
            ],
        );
        let bytes = fs::read(&deb).expect("read the package");
        let digest = sha256(&bytes);
        self.stanzas.push(format!(
            "{control}Filename: pool/main/{name}\nSize: {}\nSHA256: {digest}\n\n",
            bytes.len()
        ));
        self.sign(&architecture);
        Published {
            package: package.to_owned(),
            version: version.to_owned(),
            sha256: digest,
        }
    }

    /// Writes the index and the suite's `Release`, and clear-signs it into `InRelease`.
    fn sign(&self, architecture: &str) {
        let packages = self.stanzas.concat();
        let binary = format!("main/binary-{architecture}");
        let suite = self.dir.join("dists").join(SUITE);
        dir(&suite.join(&binary), 0o755);
        file(
            &suite.join(&binary).join("Packages"),
            packages.as_bytes(),
            0o644,
        );
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("the clock is after the epoch")
            .as_secs();
        let date = run_ok(
            "date",
            &["-u", "-d", &format!("@{now}"), "+%a, %d %b %Y %H:%M:%S UTC"],
        );
        let release = format!(
            "Origin: {ORIGIN}\nLabel: {ORIGIN}\nSuite: {SUITE}\nCodename: {SUITE}\nDate: {}\n\
             Architectures: {architecture}\nComponents: main\n\
             Description: the fixture repository of the service-manager contract\nSHA256:\n \
             {} {} {binary}/Packages\n",
            date.trim(),
            sha256(packages.as_bytes()),
            packages.len(),
        );
        let release_file = suite.join("Release");
        file(&release_file, release.as_bytes(), 0o644);
        let in_release = suite.join("InRelease");
        self.gpg(&[
            "--pinentry-mode",
            "loopback",
            "--passphrase",
            "",
            "--local-user",
            &self.fingerprint,
            "--yes",
            "--clearsign",
            "--output",
            in_release.to_str().expect("a UTF-8 path"),
            release_file.to_str().expect("a UTF-8 path"),
        ]);
        fs::set_permissions(&in_release, fs::Permissions::from_mode(0o644)).expect("its mode");
    }

    /// The public key, binary, into `path` (mode 0644): the keyring a `Signed-By` names.
    pub fn export_keyring(&self, path: &Path) {
        let home = self.home.to_str().expect("a UTF-8 path");
        let out = Command::new("gpg")
            .args([
                "--batch",
                "--no-tty",
                "--homedir",
                home,
                "--export",
                &self.fingerprint,
            ])
            .output()
            .expect("run gpg --export");
        assert!(
            out.status.success() && !out.stdout.is_empty(),
            "gpg --export: {out:?}"
        );
        file(path, &out.stdout, 0o644);
    }

    /// The host's `file:` entry of this repository, `Signed-By` the keyring `keyring`.
    pub fn sources_text(&self, keyring: &Path) -> String {
        format!(
            "Types: deb\nURIs: file:{}\nSuites: {SUITE}\nComponents: main\nSigned-By: {}\n",
            self.dir.display(),
            keyring.display()
        )
    }

    /// The entry `<name>.sources` and its keyring `<name>.gpg` in the directory `config`, the
    /// repositories directory of a daemon driven without a coordinator.
    pub fn install_entry_in(&self, config: &Path, name: &str) {
        dir(config, 0o755);
        let keyring = config.join(format!("{name}.gpg"));
        self.export_keyring(&keyring);
        let sources = self.sources_text(&keyring);
        file(
            &config.join(format!("{name}.sources")),
            sources.as_bytes(),
            0o644,
        );
    }
}

/// What the manifest of a service's entry says besides its package.
pub struct Service {
    /// The name of the host's repository entry.
    pub repository: String,
    /// The units the service runs.
    pub run: Vec<String>,
    /// The hook's program and its leading arguments.
    pub hook_command: Vec<String>,
    /// The hook's boot step.
    pub boot: Option<String>,
    /// The bound of each step of the hook.
    pub steps: StepBounds,
    /// How long `verify` may keep deferring.
    pub verify_deadline_secs: u64,
}

/// The `apt` entry of `published` for `service`: the one `release targets` writes for a package
/// (the repository's name, the package version, the `.deb`'s SHA-256 as the pin, and the
/// manifest).
pub fn entry(service: &Service, published: &Published) -> Target {
    Target {
        installer: "apt".to_owned(),
        digest: published.sha256.clone(),
        manifest: Some(Manifest {
            min_hostkeeper: MIN_HOSTKEEPER.to_owned(),
            package: Some(published.package.clone()),
            run: service.run.clone(),
            hook: Some(Hook {
                command: service.hook_command.clone(),
                boot: service.boot.clone(),
                timeout_secs: Some(service.steps),
                verify_deadline_secs: service.verify_deadline_secs,
                ..Hook::default()
            }),
            installer_bounds: Some(InstallerBounds {
                stage_secs: 300,
                activate_secs: 300,
                remove_secs: 300,
            }),
            ..Manifest::default()
        }),
        repository: Some(service.repository.clone()),
        package_version: Some(published.version.clone()),
        ..Target::default()
    }
}
