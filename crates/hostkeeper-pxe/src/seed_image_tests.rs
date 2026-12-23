//! `seed-image` end to end: through its own command line, over a sealed directory, a settings
//! file and the files it names in a scratch directory, reading the fake coordinator over TLS on
//! loopback (the kit of `serve`'s tests). Each image is read back by the crate's ISO 9660 reader.

use std::ffi::OsString;
use std::fs::File;
use std::io::Read as _;
use std::net::{Ipv4Addr, SocketAddrV4};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use clap::Parser as _;
use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_pxe_seed::inputs::{
    BootServer, DaemonConfigText, LinuxPlatform, Record, RepositoryFiles,
};
use hostkeeper_pxe_seed::kernel::{KernelParameter, KernelParameters};
use hostkeeper_pxe_seed::keys::AuthorizedKeys;
use hostkeeper_pxe_seed::menu::{Install, MenuChoice, MenuRequest, Mode as MenuMode};
use hostkeeper_pxe_seed::partitions::{ExtraPartition, ExtraPartitions};
use hostkeeper_pxe_seed::seed::{DebSource, Seed, SeedInputs, seed};
use tonic::Code;

use super::*;
use crate::cli::{Cli, Verb};
use crate::iso::Iso;
use crate::serve::tests::fake;
use crate::serve::tests::kit::{DAEMON_CONFIG, ENROLLED, Kit, RECORDED, content};
use crate::serve::tests::repositories::{KEYRING, directory, stanza};
use crate::testing::sha256_hex;

/// The settings of the node the image test writes: its install disk, serial console, one extra
/// partition and one kernel parameter.
const NODE: &str = "\
install-disk = \"serial=S4EV*\"
serial-console = \"ttyS1\"
extra-partition = [\"tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime\"]
kernel-parameter = [\"fuse.enable_uring=1\"]
";

/// A run's files: the kit of `serve`'s tests, a settings file beside them and the directory the
/// image is written to.
pub(crate) struct Setup {
    pub(crate) kit: Kit,
    pub(crate) settings: PathBuf,
    pub(crate) images: PathBuf,
    pub(crate) output: PathBuf,
}

impl Setup {
    /// The setup named `name` sealing both platforms, whose `[serve]` table ends with `extra`.
    pub(crate) fn new(name: &str, extra: &str) -> Setup {
        Setup::with(name, &LinuxPlatform::ALL, extra)
    }

    /// The setup of [`Setup::new`] sealing `platforms`.
    pub(crate) fn with(name: &str, platforms: &[LinuxPlatform], extra: &str) -> Setup {
        let kit = Kit::with(name, platforms);
        let root = kit.scratch.path().to_owned();
        let settings = root.join("pxe.toml");
        let images = root.join("images");
        std::fs::create_dir(&images).expect("the images directory");
        let setup = Setup {
            output: images.join("new-1.iso"),
            kit,
            settings,
            images,
        };
        setup.write_settings(extra);
        setup
    }

    /// Writes the settings file, whose `[serve]` table ends with `extra`.
    pub(crate) fn write_settings(&self, extra: &str) {
        let path = |p: &Path| format!("\"{}\"", p.display());
        let text = format!(
            "[serve]
mode = \"proxy\"
address = \"192.0.2.10\"
coordinator = \"{}\"
ca-file = {}
token-file = {}
daemon-config = {}
ssh-authorized-keys = {}
user-id = 65534
group-id = 65534
{extra}",
            self.kit.coordinator.endpoint(),
            path(&self.kit.ca),
            path(&self.kit.token),
            path(&self.kit.config),
            path(&self.kit.keys),
        );
        std::fs::write(&self.settings, text).expect("the settings file");
        std::fs::set_permissions(&self.settings, std::fs::Permissions::from_mode(0o644))
            .expect("chmod");
    }

    /// The command line of an image of `host` and `mac` to `--output`, with `extra` after it.
    pub(crate) fn args(&self, host: &str, mac: &str, extra: &[&str]) -> Vec<OsString> {
        let mut args: Vec<OsString> = vec!["pxe".into(), "seed-image".into()];
        for (flag, value) in [
            ("--settings", self.settings.as_os_str()),
            ("--dir", self.kit.dir.as_os_str()),
            ("--host-id", host.as_ref()),
            ("--mac", mac.as_ref()),
            ("--output", self.output.as_os_str()),
        ] {
            args.push(flag.into());
            args.push(value.into());
        }
        args.extend(extra.iter().map(OsString::from));
        args
    }

    /// Runs `seed-image` for `host` and `mac` with `extra`, as the test's own user.
    pub(crate) fn run(&self, host: &str, mac: &str, extra: &[&str]) -> Result<String, String> {
        let cli = Cli::try_parse_from(self.args(host, mac, extra)).map_err(|e| e.to_string())?;
        let Verb::SeedImage(flags) = cli.verb else {
            panic!("not seed-image");
        };
        seed_image(&flags, rustix::process::getuid().as_raw())
    }

    /// The names in the images directory, in order: the image alone after a success, nothing
    /// after a refusal.
    pub(crate) fn listed(&self) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(&self.images)
            .expect("the images directory")
            .map(|entry| {
                entry
                    .expect("an entry")
                    .file_name()
                    .to_string_lossy()
                    .into_owned()
            })
            .collect();
        names.sort();
        names
    }

    /// Sets the platform of the record of `host_id` to `platform`.
    fn set_platform(&self, host_id: &str, platform: agent::Platform) {
        self.kit.fake().set(|s| {
            for record in &mut s.records {
                if record.host_id == host_id {
                    record.platform = platform.into();
                }
            }
        });
    }
}

/// The file `name` of the image at `path`.
fn file_of(path: &Path, name: &str) -> Vec<u8> {
    let iso = Iso::open(File::open(path).expect("the image")).expect("an ISO 9660 image");
    let extent = iso.find(name).expect(name);
    let mut bytes = Vec::new();
    iso.reader(extent)
        .expect("a reader")
        .read_to_end(&mut bytes)
        .expect("read");
    bytes
}

/// The install `serve` chooses for the record of `new-1` (no role, no platform) when the GRUB of
/// `platform` asks for the menu of [`RECORDED`] in proxy mode.
fn install(platform: LinuxPlatform) -> Install {
    let record = Record {
        host_id: "new-1".parse().expect("a host id"),
        role: None,
        platform: None,
    };
    let path = format!("grub/hostkeeper/{}/{RECORDED}", platform.grub_cpu());
    match MenuRequest::parse(&path)
        .expect("a menu path")
        .choose(MenuMode::Proxy, &|_| Some(&record))
    {
        MenuChoice::Install(install) => install,
        MenuChoice::LocalDisk(reason) => panic!("not an install: {reason}"),
    }
}

/// The seed of the node of [`NODE`] with the kit's files and the repository directory of the
/// repositories test, the boot server 192.0.2.10 on port 80, the deb from `source`.
fn node_seed(kit: &Kit, source: DebSource) -> Seed {
    let config = DaemonConfigText::parse(DAEMON_CONFIG).expect("a config");
    let keys = AuthorizedKeys::parse(&std::fs::read_to_string(&kit.keys).expect("the keys"))
        .expect("keys");
    let repositories = RepositoryFiles::new(vec![
        ("a.sources".to_owned(), stanza("k.gpg").into_bytes()),
        ("k.gpg".to_owned(), KEYRING.to_vec()),
    ])
    .expect("two files");
    let partition: ExtraPartition = "tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime"
        .parse()
        .expect("a partition");
    let parameter: KernelParameter = "fuse.enable_uring=1".parse().expect("a parameter");
    seed(&SeedInputs {
        install: &install(LinuxPlatform::X86_64),
        server: BootServer::new(SocketAddrV4::new(Ipv4Addr::new(192, 0, 2, 10), 80))
            .expect("a boot server"),
        deb_source: source,
        daemon_config: &config,
        keys: &keys,
        install_disk: &"serial=S4EV*".parse().expect("a disk"),
        serial_console: Some(&"ttyS1".parse().expect("a port")),
        repositories: Some(&repositories),
        extra_partitions: &ExtraPartitions::new(vec![partition]).expect("one partition"),
        kernel_parameters: &KernelParameters::new(vec![parameter]).expect("one parameter"),
    })
}

/// The image of a recorded machine that `serve` would install holds, by their Rock Ridge
/// names: the volume seed of that machine, made from every input of the settings file's
/// `[serve]` table (install disk, serial console, extra partition, kernel parameter, repository
/// directory, daemon config, SSH keys, the boot server's address and HTTP port); a `user-data`
/// that is the network seed's for the same machine but for the one line of the deb's source; the
/// network seed's `meta-data`; and the sealed deb, byte for byte. The image is mode 0600, the one
/// file in its directory, and the line says what was written.
///
/// Catches a seed input of `serve` that the image leaves out or reads otherwise, a volume seed
/// that still fetches the deb from the boot server, a `meta-data` that differs, another
/// platform's deb or a deb not from the sealed directory, an image others can read, and a
/// staging file left beside it.
#[test]
fn the_image_holds_the_volume_seed_of_the_machine_serve_would_install() {
    let setup = Setup::new("seed-image-holds", "");
    let repositories = directory(&setup.kit);
    setup.write_settings(&format!(
        "{NODE}repositories = \"{}\"\n",
        repositories.display()
    ));
    let line = setup
        .run("new-1", RECORDED, &["--platform", "linux-x86_64"])
        .expect("the image is written");
    let image = std::fs::read(&setup.output).expect("the image");
    let user_data = String::from_utf8(file_of(&setup.output, "user-data")).expect("UTF-8");
    let meta_data = String::from_utf8(file_of(&setup.output, "meta-data")).expect("UTF-8");
    let deb = file_of(&setup.output, "hostkeeper.deb");
    let network = node_seed(&setup.kit, DebSource::BootServer);
    assert_eq!(
        user_data,
        node_seed(&setup.kit, DebSource::Volume).user_data
    );
    let differing: Vec<(&str, &str)> = network
        .user_data
        .lines()
        .zip(user_data.lines())
        .filter(|(n, v)| n != v)
        .collect();
    assert_eq!(network.user_data.lines().count(), user_data.lines().count());
    assert_eq!(
        differing,
        [(
            "    - \"curl --fail --silent --show-error --output /target/var/tmp/hostkeeper.deb http://192.0.2.10/deb/hostkeeper_amd64.deb\"",
            "    - \"mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/CIDATA /run/hostkeeper-cidata && cp /run/hostkeeper-cidata/hostkeeper.deb /target/var/tmp/hostkeeper.deb && umount /run/hostkeeper-cidata\"",
        )]
    );
    assert_eq!(meta_data, network.meta_data);
    assert_eq!(deb, content(LinuxPlatform::X86_64, "deb", 300));
    assert_eq!(
        line,
        format!(
            "wrote {}: the seed volume CIDATA of host new-1 (52:54:00:00:00:01, linux-x86_64), {} bytes, with the deb of hostkeeper 1.2.3 (SHA-256 {})",
            setup.output.display(),
            image.len(),
            sha256_hex(&deb)
        )
    );
    let mode = std::fs::metadata(&setup.output)
        .expect("the image")
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
    assert_eq!(setup.listed(), ["new-1.iso"]);
}

/// The image written for a machine is a volume labelled `CIDATA`: the volume identifier of its
/// primary volume descriptor is `CIDATA` and spaces. With no `--platform`, the record's platform
/// (arm64 here) is installed: the arm64 deb is on the volume.
///
/// Catches an image a NoCloud datasource would not find by its label, and a record's platform
/// not taken when `--platform` is not given.
#[test]
fn the_volume_label_is_cidata() {
    let setup = Setup::new("seed-image-label", "");
    setup.set_platform("new-1", agent::Platform::LinuxArm64);
    setup
        .run("new-1", RECORDED, &[])
        .expect("the image is written");
    let image = std::fs::read(&setup.output).expect("the image");
    assert_eq!(&image[16 * 2048 + 1..16 * 2048 + 6], b"CD001");
    assert_eq!(
        &image[16 * 2048 + 40..16 * 2048 + 72],
        b"CIDATA                          "
    );
    assert_eq!(
        file_of(&setup.output, "hostkeeper.deb"),
        content(LinuxPlatform::Arm64, "deb", 300)
    );
}

/// A machine the inventory does not hold is refused, naming its host id and MAC: a host id no
/// record has, and a MAC the record of the host id does not hold (one another record holds, and
/// one no record holds). No image, and no part of one, is written.
///
/// Catches an image written for a machine nobody recorded, or for one record's host id with
/// another record's MAC.
#[test]
fn a_machine_the_inventory_does_not_hold_is_refused() {
    let setup = Setup::new("seed-image-unknown", "");
    let cases = [
        (
            "nobody-1",
            RECORDED,
            "host nobody-1, MAC 52:54:00:00:00:01: no inventory record has that host id",
        ),
        (
            "new-1",
            ENROLLED,
            "host new-1, MAC 52:54:00:00:00:02: the record of host new-1 does not hold that MAC",
        ),
        (
            "new-1",
            "52:54:00:00:00:99",
            "host new-1, MAC 52:54:00:00:00:99: the record of host new-1 does not hold that MAC",
        ),
    ];
    for (host, mac, why) in cases {
        assert_eq!(
            setup.run(host, mac, &["--platform", "linux-x86_64"]),
            Err(why.to_owned()),
            "{host} {mac}"
        );
        assert!(setup.listed().is_empty(), "{host} {mac}");
    }
}

/// A deb whose bytes differ from the seal's (its size kept, so only the digest tells) is
/// refused as `serve` refuses it at its start, naming the file and both digests; no image is
/// written.
///
/// Catches a deb copied onto the volume without the seal check, or one checked by its size
/// alone.
#[test]
fn a_deb_whose_digest_differs_from_the_seal_is_refused() {
    let setup = Setup::new("seed-image-digest", "");
    let deb = setup.kit.dir.join("deb/hostkeeper_amd64.deb");
    let sealed = sha256_hex(&std::fs::read(&deb).expect("the deb"));
    let other = vec![b'x'; 300];
    std::fs::write(&deb, &other).expect("another deb");
    assert_eq!(
        setup.run("new-1", RECORDED, &["--platform", "linux-x86_64"]),
        Err(format!(
            "{}: deb/hostkeeper_amd64.deb: its SHA-256 is {}, and the seal says {sealed}",
            setup.kit.dir.display(),
            sha256_hex(&other)
        ))
    );
    assert!(setup.listed().is_empty());
}

/// A deb changed in place after the seal check, while it is copied, is refused once copied: its
/// digest as copied is not the seal's. A deb cut short after the check is refused by the read.
/// Either way the staging file is removed and no image is written.
///
/// Catches a deb copied from the file's current bytes without a second look at the digest, and
/// a failed run that leaves its staging file behind.
#[test]
fn a_deb_changed_after_the_seal_check_leaves_no_image() {
    let setup = Setup::new("seed-image-changed", "");
    let sealed = Sealed::open(&setup.kit.dir).expect("the sealed directory");
    let deb = sealed.file("deb/hostkeeper_amd64.deb").expect("the deb");
    let other = vec![b'y'; 300];
    std::fs::write(setup.kit.dir.join("deb/hostkeeper_amd64.deb"), &other).expect("in place");
    let volume = Volume {
        user_data: "u\n",
        meta_data: "m\n",
        deb: &deb,
    };
    assert_eq!(
        write_image(&setup.output, &volume),
        Err(format!(
            "deb/hostkeeper_amd64.deb: its SHA-256 as copied onto the volume is {}, and the seal says {}: the deb changed after the seal was checked",
            sha256_hex(&other),
            deb.sha256()
        ))
    );
    assert!(setup.listed().is_empty());
    std::fs::write(setup.kit.dir.join("deb/hostkeeper_amd64.deb"), b"cut").expect("cut short");
    assert_eq!(
        write_image(&setup.output, &volume),
        Err(format!(
            "{}: failed to fill whole buffer",
            setup.output.display()
        ))
    );
    assert!(setup.listed().is_empty());
}

/// The answer set's rules against a wrong or repeated install, each refusing the image with the
/// reason `serve` logs, naming the host id and MAC: a host enrolled against the record, a host
/// id held as retired, an approval window closed, a pending request matching the record, a MAC
/// two records hold, a record whose platform is not one this server installs, and a record whose
/// platform has no boot set. Then the volume's own: a `--platform` that disagrees with the
/// record's, a record with no platform and no `--platform`, and a `--platform` with no boot set.
/// No image is written in any of those; a `--platform` that agrees with the record's writes one.
///
/// Catches a volume that installs a machine `serve` would not, a second install of a live host,
/// and an install of another platform than the record's.
#[test]
fn the_answer_set_rules_refuse_a_wrong_or_repeated_install() {
    let machine = "host new-1, MAC 52:54:00:00:00:01";
    type Change = fn(&mut fake::State);
    let x86 = ["--platform", "linux-x86_64"];
    let x86_reinstalled = ["--platform", "linux-x86_64", "--reinstall", "new-1"];
    let cases: [(Change, &[&str], String); 7] = [
        (
            |s| s.records[0] = fake::record("new-1", &[RECORDED], true),
            &x86,
            format!(
                "{machine}: not installed: the record of host new-1: a host is enrolled against it"
            ),
        ),
        (
            |s| s.records[0].host_held = proto::HostHeld::Retired.into(),
            &x86,
            format!("{machine}: not installed: the record of host new-1: that id is retired"),
        ),
        (
            |s| s.records[0].state = proto::RecordState::Closed.into(),
            &x86,
            format!(
                "{machine}: not installed: the record of host new-1: its approval window is closed"
            ),
        ),
        (
            |s| s.pending = vec![fake::pending("req-1", "new-1")],
            &x86,
            format!(
                "{machine}: not installed: the record of host new-1: the pending request req-1 matches it"
            ),
        ),
        (
            |s| s.records.push(fake::record("dup-1", &[RECORDED], false)),
            &x86_reinstalled,
            format!(
                "{machine}: not installed: the records of hosts new-1, dup-1 hold the same MAC"
            ),
        ),
        (
            |s| s.records[0].platform = agent::Platform::DarwinArm64.into(),
            &x86_reinstalled,
            format!(
                "{machine}: not installed: the record of host new-1 states the platform PLATFORM_DARWIN_ARM64, which is not installed"
            ),
        ),
        (
            |s| s.records[0].platform = agent::Platform::LinuxArm64.into(),
            &[],
            format!(
                "{machine}: not installed: the record of host new-1 is linux-arm64, which has no boot set here"
            ),
        ),
    ];
    for (n, (change, args, why)) in cases.into_iter().enumerate() {
        let setup = Setup::with(
            &format!("seed-image-rule-{n}"),
            &[LinuxPlatform::X86_64],
            "",
        );
        setup.kit.fake().set(change);
        assert_eq!(setup.run("new-1", RECORDED, args), Err(why), "case {n}");
        assert!(setup.listed().is_empty(), "case {n}");
    }
    let disagrees = Setup::new("seed-image-disagrees", "");
    disagrees.set_platform("new-1", agent::Platform::LinuxArm64);
    assert_eq!(
        disagrees.run("new-1", RECORDED, &x86),
        Err(format!(
            "{machine}: the record's platform is linux-arm64, and --platform says linux-x86_64"
        ))
    );
    let x86_only = Setup::with("seed-image-x86-only", &[LinuxPlatform::X86_64], "");
    assert_eq!(
        x86_only.run("new-1", RECORDED, &[]),
        Err(format!(
            "{machine}: the record states no platform: give --platform linux-x86_64 or linux-arm64"
        ))
    );
    assert_eq!(
        x86_only.run("new-1", RECORDED, &["--platform", "linux-arm64"]),
        Err(format!(
            "{machine}: linux-arm64 has no boot set in {}",
            x86_only.kit.dir.display()
        ))
    );
    assert!(disagrees.listed().is_empty());
    assert!(x86_only.listed().is_empty());
    disagrees
        .run("new-1", RECORDED, &["--platform", "linux-arm64"])
        .expect("a --platform that agrees with the record's");
    assert_eq!(disagrees.listed(), ["new-1.iso"]);
}

/// `--reinstall`, on the command line or in the settings file's `reinstall`, sets aside for its
/// host id the rules that a host or a pending request keeps a record out, as `serve`'s does: a
/// record a pending request matches gets its image, and the enrolled host `old-1` gets its image
/// either way. One that names no record refuses the image,
/// as it refuses `serve`'s start. The settings file's mode, router here, does not keep out a
/// record with no platform given one by `--platform`: the volume is not the router's boot file.
///
/// Catches a `--reinstall` that is ignored, one read from only one of the two places, one that
/// names nothing and is taken, and a router-mode rule applied to a volume.
#[test]
fn reinstall_sets_aside_the_held_rules_as_serves_does() {
    let setup = Setup::new("seed-image-reinstall", "");
    setup.kit.fake().set(|s| {
        s.records[1].platform = agent::Platform::LinuxX8664.into();
        s.pending = vec![fake::pending("req-1", "new-1")];
    });
    setup
        .run(
            "new-1",
            RECORDED,
            &["--platform", "linux-x86_64", "--reinstall", "new-1"],
        )
        .expect("written with --reinstall over the pending request");
    std::fs::remove_file(&setup.output).expect("remove the image");
    setup.kit.fake().set(|s| s.pending.clear());
    setup
        .run("old-1", ENROLLED, &["--reinstall", "old-1"])
        .expect("written with --reinstall");
    assert_eq!(setup.listed(), ["new-1.iso"]);
    std::fs::remove_file(&setup.output).expect("remove the image");
    setup.write_settings("reinstall = [\"old-1\"]\n");
    setup
        .run("old-1", ENROLLED, &[])
        .expect("written with the table's reinstall");
    std::fs::remove_file(&setup.output).expect("remove the image");
    assert_eq!(
        setup.run(
            "new-1",
            RECORDED,
            &["--platform", "linux-x86_64", "--reinstall", "nobody-1"]
        ),
        Err("--reinstall nobody-1: no inventory record has that host id".to_owned())
    );
    setup.write_settings("");
    let content = std::fs::read_to_string(&setup.settings).expect("the settings");
    std::fs::write(&setup.settings, content.replace("\"proxy\"", "\"router\"")).expect("router");
    setup
        .run("new-1", RECORDED, &["--platform", "linux-x86_64"])
        .expect("router mode's rule is not the volume's");
    assert_eq!(setup.listed(), ["new-1.iso"]);
}

/// Nothing is written over what is at `--output`: a file (left as it was), or a link that leads
/// nowhere. A file put there after the check is not replaced either: the rename refuses, the
/// file is as it was, and the staging file is removed.
///
/// Catches an image written over a file, through a link, or over a file made while the image was
/// being written.
#[test]
fn nothing_is_written_over_what_is_at_the_output() {
    let setup = Setup::new("seed-image-exists", "");
    std::fs::write(&setup.output, b"keep").expect("a file");
    let refused = format!(
        "{}: something is there already: name a new file",
        setup.output.display()
    );
    assert_eq!(
        setup.run("new-1", RECORDED, &["--platform", "linux-x86_64"]),
        Err(refused.clone())
    );
    assert_eq!(std::fs::read(&setup.output).expect("the file"), b"keep");
    std::fs::remove_file(&setup.output).expect("remove");
    std::os::unix::fs::symlink("/nonexistent-target", &setup.output).expect("a link");
    assert_eq!(
        setup.run("new-1", RECORDED, &["--platform", "linux-x86_64"]),
        Err(refused)
    );
    std::fs::remove_file(&setup.output).expect("remove the link");
    let sealed = Sealed::open(&setup.kit.dir).expect("the sealed directory");
    let deb = sealed.file("deb/hostkeeper_amd64.deb").expect("the deb");
    std::fs::write(&setup.output, b"keep").expect("a file made meanwhile");
    let volume = Volume {
        user_data: "u\n",
        meta_data: "m\n",
        deb: &deb,
    };
    assert_eq!(
        write_image(&setup.output, &volume),
        Err(format!(
            "{}: File exists (os error 17)",
            setup.output.display()
        ))
    );
    assert_eq!(std::fs::read(&setup.output).expect("the file"), b"keep");
    assert_eq!(setup.listed(), ["new-1.iso"]);
}

/// Each refusal before the image says why on one line and writes nothing: a settings file that
/// is not there, a `[serve]` table without a flag `serve` needs, a coordinator that refuses the
/// token, a coordinator that is not an https URL, a CA file that is not there, a token file
/// others can read, a boot server address that names no host, an HTTP port of 0, a directory
/// with no seal, an output that names no file, and an output in a directory that is not there.
///
/// Catches a refusal that writes a part of an image, or one that does not say what to fix.
#[test]
fn a_refusal_before_the_image_says_why_and_writes_nothing() {
    let setup = Setup::new("seed-image-refusals", "");
    let run = || setup.run("new-1", RECORDED, &["--platform", "linux-x86_64"]);
    let text = std::fs::read_to_string(&setup.settings).expect("the settings");
    std::fs::remove_file(&setup.settings).expect("remove");
    let why = run().expect_err("no settings file");
    assert!(
        why.starts_with(&format!("{}: ", setup.settings.display())),
        "{why}"
    );
    std::fs::write(&setup.settings, text.replace("mode = \"proxy\"\n", "")).expect("write");
    let why = run().expect_err("no mode");
    assert!(why.contains("--mode <MODE>"), "{why}");
    setup.write_settings("");
    setup
        .kit
        .fake()
        .set(|s| s.refuse = Some((Code::Unauthenticated, "unauthorized".to_owned())));
    assert_eq!(
        run(),
        Err("the coordinator could not be read: Enrollment.ListRecords: Unauthenticated: unauthorized".to_owned())
    );
    setup.kit.fake().set(|s| s.refuse = None);
    let text = std::fs::read_to_string(&setup.settings).expect("the settings");
    let endpoint = setup.kit.coordinator.endpoint();
    std::fs::write(
        &setup.settings,
        text.replace(&endpoint, &endpoint.replace("https://", "http://")),
    )
    .expect("write");
    assert_eq!(
        run(),
        Err(format!(
            "--coordinator \"{}\" is not https://<host>[:<port>]",
            endpoint.replace("https://", "http://")
        ))
    );
    setup.write_settings("");
    let ca = std::fs::read(&setup.kit.ca).expect("the CA");
    std::fs::remove_file(&setup.kit.ca).expect("remove the CA");
    let why = run().expect_err("no CA");
    assert!(
        why.starts_with(&format!("{}: ", setup.kit.ca.display())),
        "{why}"
    );
    std::fs::write(&setup.kit.ca, ca).expect("the CA again");
    std::fs::set_permissions(&setup.kit.token, std::fs::Permissions::from_mode(0o644))
        .expect("chmod");
    let why = run().expect_err("a token others can read");
    assert!(why.starts_with("--token-file: "), "{why}");
    std::fs::set_permissions(&setup.kit.token, std::fs::Permissions::from_mode(0o600))
        .expect("chmod");
    setup.write_settings("http-listen = \"0.0.0.0:0\"\n");
    assert_eq!(
        run(),
        Err("--address 192.0.2.10: the boot server's HTTP port is 0".to_owned())
    );
    let text = std::fs::read_to_string(&setup.settings).expect("the settings");
    std::fs::write(
        &setup.settings,
        text.replace("192.0.2.10", "0.0.0.0")
            .replace("http-listen = \"0.0.0.0:0\"\n", ""),
    )
    .expect("write");
    assert_eq!(
        run(),
        Err("--address 0.0.0.0: the boot server's address 0.0.0.0 names no one host".to_owned())
    );
    setup.write_settings("");
    std::fs::remove_file(setup.kit.dir.join("seal.json")).expect("remove the seal");
    let why = run().expect_err("no seal");
    assert!(
        why.starts_with(&format!(
            "{}: seal.json cannot be read",
            setup.kit.dir.display()
        )),
        "{why}"
    );
    assert!(setup.listed().is_empty());
    let sealed_again = Setup::new("seed-image-outputs", "");
    let mut args = sealed_again.args("new-1", RECORDED, &["--platform", "linux-x86_64"]);
    let missing = sealed_again.kit.scratch.path().join("missing");
    for (output, why) in [
        (
            missing.join(".."),
            format!("{}: names no file", missing.join("..").display()),
        ),
        (
            missing.join("new-1.iso"),
            format!(
                "{}: No such file or directory (os error 2)",
                missing
                    .join(format!(".new-1.iso.{}.partial", std::process::id()))
                    .display()
            ),
        ),
    ] {
        let at = args.iter().position(|a| a == "--output").expect("--output") + 1;
        args[at] = output.clone().into();
        let cli = Cli::try_parse_from(args.clone()).expect("parses");
        let Verb::SeedImage(flags) = cli.verb else {
            panic!("not seed-image");
        };
        assert_eq!(
            seed_image(&flags, rustix::process::getuid().as_raw()),
            Err(why),
            "{}",
            output.display()
        );
    }
    assert!(sealed_again.listed().is_empty());
}
