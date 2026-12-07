use super::*;
use crate::release::doc_tests::{DOC, documented_names};

const BASELINE: &str = include_str!("../../../tests/release/asset_names.baseline");

/// What stands for the version in the baseline.
const PLACEHOLDER: &str = "<version>";

/// The asset names a release once held and no longer does, `<version>` standing for X.Y.Z, each
/// with why it left. A name leaves the list of `asset_names` only by being added here (and
/// marked `withdrawn: ` in the baseline) in the same pull request: consumers fetch
/// assets by name, so a name is withdrawn only when nothing fetches it.
const WITHDRAWN: [(&str, &str); 54] = [
    ("hostkeeper-<version>-1-aarch64.pkg.tar.zst", ARCH_WITHDRAWN),
    (
        "hostkeeper-<version>-1-aarch64.pkg.tar.zst.sigstore.json",
        ARCH_WITHDRAWN,
    ),
    ("hostkeeper-<version>-1-x86_64.pkg.tar.zst", ARCH_WITHDRAWN),
    (
        "hostkeeper-<version>-1-x86_64.pkg.tar.zst.sigstore.json",
        ARCH_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-linux-arm64.tar.zst",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-linux-arm64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-linux-arm64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-linux-x86_64.tar.zst",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-linux-x86_64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-linux-x86_64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-macos-arm64.tar.zst",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-macos-arm64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-fail-ready-macos-arm64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    ("hello-<version>-linux-arm64.tar.zst", ARCHIVE_WITHDRAWN),
    (
        "hello-<version>-linux-arm64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-linux-arm64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    ("hello-<version>-linux-x86_64.tar.zst", ARCHIVE_WITHDRAWN),
    (
        "hello-<version>-linux-x86_64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-linux-x86_64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    ("hello-<version>-macos-arm64.tar.zst", ARCHIVE_WITHDRAWN),
    (
        "hello-<version>-macos-arm64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hello-<version>-macos-arm64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    ("hello-fail-ready-index.json", INDEX_WITHDRAWN),
    ("hello-index.json", INDEX_WITHDRAWN),
    (
        "hostkeeper-<version>-linux-arm64.tar.zst",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-linux-arm64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-linux-arm64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-linux-x86_64.tar.zst",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-linux-x86_64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-linux-x86_64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-macos-arm64.tar.zst",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-macos-arm64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "hostkeeper-<version>-macos-arm64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    ("index.json", INDEX_WITHDRAWN),
    ("mdm-<version>-linux-x86_64.tar.zst", ARCHIVE_WITHDRAWN),
    (
        "mdm-<version>-linux-x86_64.tar.zst.sha256",
        ARCHIVE_WITHDRAWN,
    ),
    (
        "mdm-<version>-linux-x86_64.tar.zst.sigstore.json",
        ARCHIVE_WITHDRAWN,
    ),
    ("mdm-index.json", INDEX_WITHDRAWN),
    (
        "hostkeeper-mdm-<version>-linux-arm64.cdx.json",
        MDM_WITHDRAWN,
    ),
    ("hostkeeper-mdm-<version>-linux-arm64.tar.gz", MDM_WITHDRAWN),
    (
        "hostkeeper-mdm-<version>-linux-arm64.tar.gz.sigstore.json",
        MDM_WITHDRAWN,
    ),
    (
        "hostkeeper-mdm-<version>-linux-x86_64.cdx.json",
        MDM_WITHDRAWN,
    ),
    (
        "hostkeeper-mdm-<version>-linux-x86_64.tar.gz",
        MDM_WITHDRAWN,
    ),
    (
        "hostkeeper-mdm-<version>-linux-x86_64.tar.gz.sigstore.json",
        MDM_WITHDRAWN,
    ),
    ("mdm_<version>_amd64.deb", MDM_WITHDRAWN),
    ("mdm_<version>_amd64.deb.sigstore.json", MDM_WITHDRAWN),
    ("hkctl-<version>", HKCTL_WITHDRAWN),
    ("hkctl-<version>.sigstore.json", HKCTL_WITHDRAWN),
    ("hkssh-<version>-linux-arm64.cdx.json", HKSSH_WITHDRAWN),
    ("hkssh-<version>-linux-arm64.tar.gz", HKSSH_WITHDRAWN),
    (
        "hkssh-<version>-linux-arm64.tar.gz.sigstore.json",
        HKSSH_WITHDRAWN,
    ),
    ("hkssh-<version>-linux-x86_64.cdx.json", HKSSH_WITHDRAWN),
    ("hkssh-<version>-linux-x86_64.tar.gz", HKSSH_WITHDRAWN),
    (
        "hkssh-<version>-linux-x86_64.tar.gz.sigstore.json",
        HKSSH_WITHDRAWN,
    ),
];

/// Why the `hkctl` script and its bundle left the release.
const HKCTL_WITHDRAWN: &str = "the bash script hkctl is withdrawn: `hk-<version>-<platform>.tar.gz` carries the command line as a binary (docs/operator-cli.md)";

/// Why the SSH client's tarballs left the release.
const HKSSH_WITHDRAWN: &str = "the SSH client hkssh is withdrawn: its tunnel is built into `hk` (`hk ssh`, `hk ssh-proxy`), shipped in `hk-<version>-<platform>.tar.gz` (docs/operator-cli.md)";

/// Why the Arch Linux package and its bundle left the release.
const ARCH_WITHDRAWN: &str = "the Arch package is withdrawn (no daemon ever listed the arch installer, docs/design/packages-repositories.md section 0)";

/// Why the archive packages (`.tar.zst`), their digest files and their bundles left the release.
const ARCHIVE_WITHDRAWN: &str = "hostkeeper's own archive package is withdrawn: a host installs the .deb from the project's repository and the release sets native entries alone (docs/design/packages-native.md, item A28)";

/// Why the release indexes left the release.
const INDEX_WITHDRAWN: &str = "the release indexes are withdrawn with the archive packages they listed and the release channel that served them (docs/design/packages-native.md, item A28)";

/// Why the MDM kit's binary and the mdm package left the release.
const MDM_WITHDRAWN: &str = "the MDM is withdrawn: Macs enroll through Apple Business device management and the bootstrap package (docs/design/mac-bootstrap.md), and nothing fetches the MDM kit or its package";

/// What marks a withdrawn name in the baseline.
const WITHDRAWN_MARK: &str = "withdrawn: ";

fn commit(text: &str) -> Commit {
    text.parse().expect("a commit")
}

fn version(text: &str) -> Version {
    text.parse().expect("a version")
}

/// The names of the baseline, with `version` in place of the placeholder, sorted.
fn baseline_for(version: &Version) -> Vec<String> {
    let mut names: Vec<String> = BASELINE
        .lines()
        .filter(|l| !l.starts_with('#') & !l.trim().is_empty() & !l.starts_with(WITHDRAWN_MARK))
        .map(|l| l.replace(PLACEHOLDER, &version.to_string()))
        .collect();
    names.sort();
    names
}

/// The names the baseline marks withdrawn, with `version` in place of the placeholder, sorted.
fn withdrawn_in_baseline(version: &Version) -> Vec<String> {
    let mut names: Vec<String> = BASELINE
        .lines()
        .filter_map(|l| l.strip_prefix(WITHDRAWN_MARK))
        .map(|l| l.replace(PLACEHOLDER, &version.to_string()))
        .collect();
    names.sort();
    names
}

/// The names of [`WITHDRAWN`], with `version` in place of the placeholder, sorted.
fn withdrawn_for(version: &Version) -> Vec<String> {
    let mut names: Vec<String> = WITHDRAWN
        .iter()
        .map(|(n, _)| n.replace(PLACEHOLDER, &version.to_string()))
        .collect();
    names.sort();
    names
}

/// The names of `baseline` that `current` does not hold.
fn missing_from(baseline: &[String], current: &[String]) -> Vec<String> {
    baseline
        .iter()
        .filter(|n| !current.contains(n))
        .cloned()
        .collect()
}

#[test]
fn asset_names_are_the_documented_contract() {
    // Catches: a name added, removed or renamed in `asset_names` without the baseline file and
    // the list of every name in docs/deploy/verify-a-release.md changing with it, or either of
    // those two changing alone, or a platform added or dropped.
    let v = version("7.8.9");
    let names = asset_names(&v, &Platform::RELEASED);
    assert_eq!(names, baseline_for(&v));
    assert_eq!(names.len(), 73);
    assert_eq!(documented_names(DOC, &v), Ok(names.clone()));
    // The document changed alone: a name dropped, or one renamed.
    let image = "hostkeeper-coordinator-<version>-<linux-platform>.image.tar\n";
    for to in [
        "",
        "hostkeeper-coordinator-<version>-<linux-platform>.oci.tar\n",
    ] {
        assert_eq!(DOC.matches(image).count(), 1);
        let doc = DOC.replacen(image, to, 1);
        assert_ne!(documented_names(&doc, &v), Ok(names.clone()), "{to:?}");
    }
}

#[test]
fn asset_name_list_only_grows_but_for_the_withdrawn_names() {
    // Catches: a released name that the current list no longer holds, unless it is withdrawn
    // with its reason; a withdrawn name shipped again, or withdrawn in the baseline and not in
    // WITHDRAWN (or the other way round); adding a name is allowed.
    let v = version("0.1.4");
    let current = asset_names(&v, &Platform::RELEASED);
    assert_eq!(
        missing_from(&baseline_for(&v), &current),
        Vec::<String>::new()
    );
    let withdrawn = withdrawn_for(&v);
    assert_eq!(withdrawn_in_baseline(&v), withdrawn);
    assert!(
        withdrawn.iter().all(|n| !current.contains(n)),
        "{withdrawn:?}"
    );
    assert!(WITHDRAWN.iter().all(|(_, why)| !why.is_empty()));
    // A name whose removal is not in WITHDRAWN is reported: the Arch package of the baseline
    // before its withdrawal, against the current list.
    let mut before = baseline_for(&v);
    before.extend(withdrawn.iter().cloned());
    let unexplained: Vec<String> = missing_from(&before, &current)
        .into_iter()
        .filter(|n| !withdrawn.contains(n))
        .collect();
    assert_eq!(unexplained, Vec::<String>::new());
    assert_eq!(missing_from(&before, &current), withdrawn);
    // The check itself: a removed name and a renamed one are both reported, an added one is not.
    let mut changed = current.clone();
    changed.retain(|n| n != SUMS);
    changed.push("hostkeeper-0.1.4-linux-riscv64.tar.gz".to_owned());
    let renamed = "hostkeeper_0.1.4_amd64.deb";
    changed.retain(|n| n != renamed);
    changed.push("hostkeeper-0.1.4-amd64.deb".to_owned());
    assert_eq!(
        missing_from(&baseline_for(&v), &changed),
        vec![SUMS.to_owned(), renamed.to_owned()]
    );
}

#[test]
fn tag_and_version_string_formats_are_pinned() {
    // Catches: a tag that is not `v<X.Y.Z>`, a `--version` text other than
    // `hostkeeper X.Y.Z+<12 hex>` (`hostkeeper-coordinator ...` and
    // `hostkeeper-coordinator-update ...` and `hk ...` for the other shipped binaries), a shipped binary dropped, or a change of the signer identity.
    let v = version("0.1.27");
    let c = commit("0123456789abcdef0123456789abcdef01234567");
    assert_eq!(v.tag(), "v0.1.27");
    assert_eq!(Version::of_tag("v0.1.27"), Some(v));
    assert_eq!(stamp_string(&v, &c), "hostkeeper 0.1.27+0123456789ab");
    assert_eq!(
        STAMPED.map(|p| stamp_of(p, &v, &c)),
        [
            "hostkeeper 0.1.27+0123456789ab",
            "hostkeeper-coordinator 0.1.27+0123456789ab",
            "hostkeeper-coordinator-update 0.1.27+0123456789ab",
            "hk 0.1.27+0123456789ab",
        ]
    );
    assert_eq!(RELEASE_COMMIT, "RELEASE_COMMIT");
    assert_eq!(
        SIGNER_WORKFLOW,
        "komira-ai/hostkeeper/.github/workflows/artifacts.yml"
    );
    assert_eq!(SIGNER_REF, "refs/heads/main");
    assert_eq!(REPO, "komira-ai/hostkeeper");
    assert_eq!(
        format!("{REPO}/.github/workflows/{ARTIFACTS_WORKFLOW}"),
        SIGNER_WORKFLOW
    );
}

#[test]
fn a_tag_names_a_version_only_in_the_exact_form() {
    // Catches: a tag with a prefix other than `v`, a leading zero, a suffix or a part too many
    // read as a release version.
    for tag in [
        "0.1.2",
        "v0.1",
        "v0.1.2.3",
        "v01.1.2",
        "V0.1.2",
        "v0.1.2-rc1",
        "v",
    ] {
        assert_eq!(Version::of_tag(tag), None, "{tag}");
    }
    assert_eq!(Version::of_tag("v0.0.0"), Some(version("0.0.0")));
}

#[test]
fn versions_parse_in_the_exact_form_and_order_by_number() {
    // Catches: a malformed or overflowing version accepted, or versions ordered as text.
    for bad in [
        "",
        "1",
        "1.2",
        "1.2.3.4.5",
        "1.02.3",
        "1.2.x",
        "1..3",
        " 1.2.3",
        "1.2.3\n",
    ] {
        assert_eq!(
            bad.parse::<Version>(),
            Err(BadValue::Version(bad.to_owned()))
        );
    }
    assert!(version("0.1.10") > version("0.1.9"));
    assert!(version("1.0.0") > version("0.99.99"));
    assert_eq!(version("10.20.30").to_string(), "10.20.30");
    assert_eq!(
        "18446744073709551616.0.0".parse::<Version>(),
        Err(BadValue::Version("18446744073709551616.0.0".to_owned()))
    );
}

#[test]
fn the_version_file_is_major_and_minor_with_one_optional_line_break() {
    // Catches: a version file with a patch, a prefix, spaces or extra lines accepted as `X.Y`.
    assert_eq!("0.1".parse::<Base>(), Ok(Base { major: 0, minor: 1 }));
    assert_eq!(
        "2.13\n".parse::<Base>(),
        Ok(Base {
            major: 2,
            minor: 13
        })
    );
    for bad in [
        "0.1\n\n", "0.1.0", "v0.1", " 0.1", "0.1 \n", "", "01.1", "0",
    ] {
        assert_eq!(bad.parse::<Base>(), Err(BadValue::Base(bad.to_owned())));
    }
    let base: Base = "3.4".parse().expect("base");
    assert_eq!(base.with_patch(5), version("3.4.5"));
}

#[test]
fn a_commit_is_forty_lowercase_hex_digits() {
    // Catches: a short, uppercase, non-hex or overlong commit accepted, or a stamp prefix that
    // is not its first 12 digits.
    let full = "abcdef0123456789abcdef0123456789abcdef01";
    assert_eq!(commit(full).as_str(), full);
    assert_eq!(commit(full).short(), "abcdef012345");
    assert_eq!(commit(full).to_string(), full);
    for bad in [
        "abcdef012345",
        "ABCDEF0123456789ABCDEF0123456789ABCDEF01",
        "abcdef0123456789abcdef0123456789abcdef0g",
        "abcdef0123456789abcdef0123456789abcdef012",
    ] {
        assert_eq!(bad.parse::<Commit>(), Err(BadValue::Commit(bad.to_owned())));
    }
}

#[test]
fn a_repository_is_owner_slash_name() {
    // Catches: a repository without an owner, a name, or with a part too many accepted.
    let repo: Repo = "komira-ai/hostkeeper".parse().expect("repo");
    assert_eq!(repo.as_str(), "komira-ai/hostkeeper");
    assert_eq!(repo.to_string(), "komira-ai/hostkeeper");
    for bad in [
        "hostkeeper",
        "/hostkeeper",
        "komira-ai/",
        "a/b/c",
        "a b/c",
        "",
    ] {
        assert_eq!(bad.parse::<Repo>(), Err(BadValue::Repo(bad.to_owned())));
    }
}

#[test]
fn the_attested_and_summed_names_partition_the_assets() {
    // Catches: a bundle listed in the sums, an attested asset without its bundle, or the sums
    // listing themselves.
    let v = version("0.1.3");
    let attested = attested_names(&v);
    let summed = summed_names(&v);
    assert_eq!(attested.len(), 31);
    assert_eq!(summed.len(), 41);
    // The boot sets of network install are summed and attested, with a bundle of their own.
    assert!(summed.contains(&NETBOOT.to_owned()) & attested.contains(&NETBOOT.to_owned()));
    assert!(attested.iter().all(|a| summed.contains(a)));
    assert!(!summed.iter().any(|n| is_bundle(n) | (n == SUMS)));
    // The pxe package is attested for both Linux platforms and is no asset for macOS.
    for deb in ["pxe_0.1.3_amd64.deb", "pxe_0.1.3_arm64.deb"] {
        assert!(attested.contains(&deb.to_owned()) & summed.contains(&deb.to_owned()));
    }
    assert_eq!(Package::Pxe.native_name(&v, Platform::MacosArm64), None);
    assert!(attested.contains(&installer_name(&v)));
    assert!(attested.contains(&bootstrap_installer_name(&v)));
    assert_eq!(bundle_of("a.deb"), "a.deb.sigstore.json");
}

#[test]
fn there_are_exactly_three_platforms_and_a_release_ships_all_three() {
    // Catches: a fourth platform, a name read loosely, or a release that leaves one out (macOS
    // dropped from the release while its assets are still built).
    assert_eq!(
        Platform::RELEASED.map(Platform::name),
        ["linux-x86_64", "linux-arm64", "macos-arm64"]
    );
    assert_eq!(
        Platform::RELEASED,
        [
            Platform::LinuxX86_64,
            Platform::LinuxArm64,
            Platform::MacosArm64
        ]
    );
}

#[test]
fn a_macos_platform_has_a_binary_a_package_an_installer_and_an_sbom_but_no_linux_assets() {
    // Catches: a deb, an rpm, a coordinator or an image named
    // for macOS, the archive packages or release
    // indexes back in the list, or its installer pkg or hello's `.pkg` missing or not attested.
    let v = version("0.2.1");
    assert_eq!(
        asset_names(&v, &[Platform::MacosArm64]),
        [
            "SHA256SUMS",
            "hello-0.2.1-macos-arm64.pkg",
            "hello-0.2.1-macos-arm64.pkg.sigstore.json",
            "hk-0.2.1-macos-arm64.cdx.json",
            "hk-0.2.1-macos-arm64.tar.gz",
            "hk-0.2.1-macos-arm64.tar.gz.sigstore.json",
            "hostkeeper-0.2.1-macos-arm64.cdx.json",
            "hostkeeper-0.2.1-macos-arm64.pkg",
            "hostkeeper-0.2.1-macos-arm64.pkg.sigstore.json",
            "hostkeeper-0.2.1-macos-arm64.tar.gz",
            "hostkeeper-0.2.1-macos-arm64.tar.gz.sigstore.json",
            "hostkeeper-bootstrap-0.2.1-macos-arm64.pkg",
            "hostkeeper-bootstrap-0.2.1-macos-arm64.pkg.sigstore.json",
            "netboot.json",
            "netboot.json.sigstore.json",
        ]
    );
}

#[test]
fn the_native_packages_are_hostkeepers_and_hellos_on_every_platform_and_pxes_on_linux_each_attested()
 {
    // Catches: a native package named other than the one `release deb`, `release macos-pkg` and
    // nfpm write, one shipped for a platform its package is not built for (pxe on
    // macOS), hostkeeper's own native packages named other than the daemon's `.deb` and the
    // installer the release ships (its entry would pin a file the release does not have), hello's
    // failing build given a macOS `.pkg` (none is released) or a `.deb` named by its Debian
    // version `X.Y.Z~fail.ready` (an asset name carries the service version), a native package without its bundle or with a `.sha256` it does not have,
    // and an asset listed twice.
    let v = version("0.2.1");
    let names = |package: Package| -> Vec<Option<String>> {
        Platform::RELEASED
            .iter()
            .map(|p| package.native_name(&v, *p))
            .collect()
    };
    assert_eq!(
        names(Package::Hello),
        [
            Some("hello_0.2.1_amd64.deb".to_owned()),
            Some("hello_0.2.1_arm64.deb".to_owned()),
            Some("hello-0.2.1-macos-arm64.pkg".to_owned()),
        ]
    );
    assert_eq!(
        names(Package::Pxe),
        [
            Some("pxe_0.2.1_amd64.deb".to_owned()),
            Some("pxe_0.2.1_arm64.deb".to_owned()),
            None
        ]
    );
    assert_eq!(
        names(Package::Hostkeeper),
        [
            Some("hostkeeper_0.2.1_amd64.deb".to_owned()),
            Some("hostkeeper_0.2.1_arm64.deb".to_owned()),
            Some(installer_name(&v)),
        ]
    );
    assert_eq!(installer_name(&v), "hostkeeper-0.2.1-macos-arm64.pkg");
    assert_eq!(
        names(Package::HelloFailReady),
        [
            Some("hello_0.2.1-fail-ready_amd64.deb".to_owned()),
            Some("hello_0.2.1-fail-ready_arm64.deb".to_owned()),
            None
        ]
    );
    let all = asset_names(&v, &Platform::RELEASED);
    let mut once = all.clone();
    once.dedup();
    assert_eq!(once, all, "every asset is listed once");
    let attested = attested_names(&v);
    for native in [
        "hostkeeper_0.2.1_amd64.deb",
        "hostkeeper_0.2.1_arm64.deb",
        "hostkeeper-0.2.1-macos-arm64.pkg",
        "hello_0.2.1_amd64.deb",
        "hello_0.2.1_arm64.deb",
        "hello-0.2.1-macos-arm64.pkg",
        "hello_0.2.1-fail-ready_amd64.deb",
        "hello_0.2.1-fail-ready_arm64.deb",
        "pxe_0.2.1_amd64.deb",
        "pxe_0.2.1_arm64.deb",
    ] {
        assert!(attested.contains(&native.to_owned()), "{native}");
        assert!(summed_names(&v).contains(&native.to_owned()), "{native}");
        assert!(!all.contains(&format!("{native}.sha256")), "{native}");
    }
}

#[test]
fn no_platform_ships_an_mdm_asset() {
    // Catches: the MDM kit's binary, its SBOM, its bundle or the mdm package's `.deb` back in the
    // list of a release for any platform: they are withdrawn (WITHDRAWN) with the MDM.
    let v = version("0.2.1");
    for platform in Platform::RELEASED {
        let names = asset_names(&v, &[platform]);
        let mdm: Vec<&String> = names
            .iter()
            .filter(|n| n.starts_with("hostkeeper-mdm-") | n.starts_with("mdm_"))
            .collect();
        assert!(mdm.is_empty(), "{}: {mdm:?}", platform.name());
    }
    assert!(
        withdrawn_for(&v).contains(&"hostkeeper-mdm-0.2.1-linux-x86_64.tar.gz".to_owned()),
        "the kit's tarball is a withdrawn name"
    );
    assert!(
        withdrawn_for(&v).contains(&"mdm_0.2.1_amd64.deb.sigstore.json".to_owned()),
        "the mdm package's bundle is a withdrawn name"
    );
}

#[test]
fn a_linux_platform_ships_the_coordinator_updater_attested_with_its_sbom() {
    // Catches: the coordinator updater's binary missing from a Linux platform (so the machine of
    // the coordinator's container would have to build it), named other than
    // `hostkeeper-coordinator-update-<v>-<p>.tar.gz`, shipped without its bundle (so neither
    // verified offline nor held to the signer), or without its SBOM, an SBOM given a bundle of its
    // own, or a macOS one.
    let v = version("0.2.1");
    for platform in [Platform::LinuxX86_64, Platform::LinuxArm64] {
        let p = platform.name();
        let names = asset_names(&v, &[platform]);
        let updater: Vec<&str> = names
            .iter()
            .map(String::as_str)
            .filter(|n| n.starts_with("hostkeeper-coordinator-update-"))
            .collect();
        assert_eq!(
            updater,
            [
                format!("hostkeeper-coordinator-update-0.2.1-{p}.cdx.json"),
                format!("hostkeeper-coordinator-update-0.2.1-{p}.tar.gz"),
                format!("hostkeeper-coordinator-update-0.2.1-{p}.tar.gz.sigstore.json"),
            ],
            "{p}"
        );
    }
    let attested = attested_names(&v);
    let summed = summed_names(&v);
    for p in ["linux-x86_64", "linux-arm64"] {
        let tarball = format!("hostkeeper-coordinator-update-0.2.1-{p}.tar.gz");
        let sbom = format!("hostkeeper-coordinator-update-0.2.1-{p}.cdx.json");
        assert!(attested.contains(&tarball), "{tarball} is attested");
        assert!(!attested.contains(&sbom), "{sbom} has no bundle");
        assert!(summed.contains(&tarball) & summed.contains(&sbom), "{p}");
    }
    let macos = asset_names(&v, &[Platform::MacosArm64]);
    assert!(
        !macos
            .iter()
            .any(|n| n.starts_with("hostkeeper-coordinator-update-")),
        "{macos:?}"
    );
}

#[test]
fn every_platform_ships_the_command_line_attested_with_its_sbom() {
    // Catches: the operator's command line missing from a platform, named other than
    // `hk-<v>-<p>.tar.gz`, shipped without its bundle or its SBOM, an SBOM given a bundle of its
    // own, or the withdrawn `hkctl` script or `hkssh` tarballs shipped again.
    let v = version("0.2.1");
    for platform in Platform::RELEASED {
        let p = platform.name();
        let names = asset_names(&v, &[platform]);
        let client: Vec<&str> = names
            .iter()
            .map(String::as_str)
            .filter(|n| n.starts_with("hk-") | n.starts_with("hkctl") | n.starts_with("hkssh"))
            .collect();
        assert_eq!(
            client,
            [
                format!("hk-0.2.1-{p}.cdx.json"),
                format!("hk-0.2.1-{p}.tar.gz"),
                format!("hk-0.2.1-{p}.tar.gz.sigstore.json"),
            ],
            "{p}"
        );
    }
    let attested = attested_names(&v);
    let summed = summed_names(&v);
    for p in ["linux-x86_64", "linux-arm64", "macos-arm64"] {
        let tarball = format!("hk-0.2.1-{p}.tar.gz");
        let sbom = format!("hk-0.2.1-{p}.cdx.json");
        assert!(attested.contains(&tarball), "{tarball} is attested");
        assert!(!attested.contains(&sbom), "{sbom} has no bundle");
        assert!(summed.contains(&tarball) & summed.contains(&sbom), "{p}");
    }
}

#[test]
fn no_platform_ships_the_withdrawn_arch_package() {
    // Catches: the Arch package (or its bundle) shipped again on any platform after its
    // withdrawal, attested or summed.
    let v = version("0.2.1");
    for platform in Platform::RELEASED {
        let names = asset_names(&v, &[platform]);
        assert!(
            !names.iter().any(|n| n.contains(".pkg.tar.zst")),
            "{platform:?}: {names:?}"
        );
    }
    assert!(
        !attested_names(&v)
            .iter()
            .any(|n| n.contains(".pkg.tar.zst"))
    );
    assert!(!summed_names(&v).iter().any(|n| n.contains(".pkg.tar.zst")));
}

#[test]
fn the_services_and_packages_name_their_services_and_versions() {
    // Catches: a hello package named as a hostkeeper one, a failing build whose version is not
    // the documented one, or a default service other than hostkeeper (which every existing
    // invocation relies on).
    let v = version("1.2.3");
    assert_eq!(Service::default(), Service::Hostkeeper);
    assert_eq!(Service::Hostkeeper.name(), "hostkeeper");
    assert_eq!(Service::Hello.name(), "hello");
    assert_eq!(Service::Pxe.name(), "pxe");
    assert_eq!(
        Package::ALL,
        [
            Package::Hostkeeper,
            Package::Hello,
            Package::HelloFailReady,
            Package::Pxe
        ]
    );
    assert_eq!(
        Package::ALL.map(|p| p.service().name()),
        ["hostkeeper", "hello", "hello", "pxe"]
    );
    assert_eq!(
        Package::ALL.map(|p| p.version_text(&v)),
        ["1.2.3", "1.2.3", "1.2.3-fail-ready", "1.2.3"]
    );
}

#[test]
fn a_package_is_chosen_by_service_and_fail_ready_and_hostkeeper_has_no_failing_build() {
    // Catches: a failing build of hostkeeper that exists, or `--fail-ready` ignored for hello.
    assert_eq!(
        Package::of(Service::Hostkeeper, false),
        Some(Package::Hostkeeper)
    );
    assert_eq!(Package::of(Service::Hello, false), Some(Package::Hello));
    assert_eq!(
        Package::of(Service::Hello, true),
        Some(Package::HelloFailReady)
    );
    assert_eq!(Package::of(Service::Hostkeeper, true), None);
    assert_eq!(Package::of(Service::Pxe, false), Some(Package::Pxe));
    assert_eq!(Package::of(Service::Pxe, true), None);
}

#[test]
fn hostkeepers_and_hellos_packages_are_released_for_every_platform() {
    // Catches: a package losing a platform, which a release would then be refused for lacking.
    for package in [Package::Hostkeeper, Package::Hello, Package::HelloFailReady] {
        assert_eq!(package.platforms(), Platform::RELEASED);
    }
}

#[test]
fn the_pxe_package_is_released_for_both_linux_platforms_and_no_mac() {
    // Catches: a pxe package asked for on macOS, which has no .pkg of it (a release would then
    // be refused for lacking it), or dropped from linux-arm64.
    assert_eq!(
        Package::Pxe.platforms(),
        [Platform::LinuxX86_64, Platform::LinuxArm64]
    );
}

#[test]
fn hostkeepers_signer_is_the_contracts() {
    // Catches: a signer of hostkeeper's that drifts from the contract's constants.
    let hostkeeper = Signer::hostkeeper();
    assert_eq!(hostkeeper.repo, REPO);
    assert_eq!(hostkeeper.workflow, SIGNER_WORKFLOW);
    assert_eq!(
        format!("{}/{}", REPO, hostkeeper.signers.workflow),
        SIGNER_WORKFLOW
    );
    assert_eq!(hostkeeper.signers.organisation, "komira-ai");
    assert_eq!(hostkeeper.exact_ref(), Some(SIGNER_REF));
    assert!(hostkeeper.signers.hosted_runner);
}

#[test]
fn a_signer_has_an_exact_ref_only_for_one_ref_that_is_not_a_glob() {
    // Catches: a glob passed to `gh --source-ref`, which matches it literally and refuses every
    // real ref, or one of several refs passed as if it were the only one.
    let with = |refs: &[&str]| {
        let mut signer = Signer::hostkeeper();
        signer.signers.refs = refs.iter().map(|r| (*r).to_owned()).collect();
        signer
    };
    assert_eq!(
        with(&["refs/heads/main"]).exact_ref(),
        Some("refs/heads/main")
    );
    assert_eq!(with(&["refs/tags/*"]).exact_ref(), None);
    let two = with(&["refs/heads/main", "refs/tags/v1"]);
    assert_eq!(two.exact_ref(), None);
    assert_eq!(two.refs_text(), "refs/heads/main or refs/tags/v1");
}

#[test]
fn a_repository_is_two_parts_of_letters_digits_dash_underscore_and_dot() {
    // Catches: a part with another character, an empty part, a part too many, or an owner and a
    // name run together, accepted as a repository.
    for good in ["komira-ai/tierstore", "a.b/c_d", "A9/-._"] {
        assert_eq!(
            good.parse::<Repo>().map(|r| r.to_string()),
            Ok(good.to_owned())
        );
    }
    for bad in [
        "x", "a/b/c", "a/", "/b", "a b/c", "a/b c", "a/b\n", "é/b", "a/b+",
    ] {
        assert_eq!(
            bad.parse::<Repo>(),
            Err(BadValue::Repo(bad.to_owned())),
            "{bad}"
        );
    }
}

#[test]
fn a_release_waits_for_ci_artifacts_and_the_black_box_suites_only() {
    // Catches: the black-box suites on the farm (blackbox.yml) dropped from the runs a release
    // waits for, so a red contract test no longer holds a release; one of the unit tests or the
    // build dropped; or a suite added that runs beside the release and holds none, such as
    // privileged.yml (the device tests as root) or net-install.yml (an emulated install that
    // takes hours). The artifacts run is second: `release locate` answers with its id.
    assert_eq!(
        REQUIRED_WORKFLOWS,
        ["ci.yml", "artifacts.yml", "blackbox.yml"]
    );
    assert_eq!(BLACKBOX_WORKFLOW, "blackbox.yml");
}

#[test]
fn the_failing_builds_debian_version_sorts_below_the_release_and_the_others_are_the_releases() {
    // Catches: a failing build whose `.deb` carries the service version (a Debian revision that
    // sorts above the release), or another package given a suffix.
    let v = version("0.2.1");
    assert_eq!(Package::Hostkeeper.deb_version(&v), "0.2.1");
    assert_eq!(Package::Hello.deb_version(&v), "0.2.1");
    assert_eq!(Package::Pxe.deb_version(&v), "0.2.1");
    assert_eq!(Package::HelloFailReady.deb_version(&v), "0.2.1~fail.ready");
    assert_eq!(FAIL_READY_DEB_SUFFIX, "~fail.ready");
    // The service version of the failing build allows no `~`; its asset name does not carry one.
    assert_eq!(Package::HelloFailReady.version_text(&v), "0.2.1-fail-ready");
    for platform in Platform::RELEASED {
        if let Some(name) = Package::HelloFailReady.native_name(&v, platform) {
            assert!(!name.contains('~'), "{name}");
        }
    }
}

#[test]
fn only_the_failing_build_names_the_testing_fail_repository_entry() {
    // Catches: the failing build's apt entry naming the repository entry of the release's suite
    // (its host would then take it from `testing`), or a release naming the failing suite.
    assert_eq!(Package::Hostkeeper.repository_entry(), "komira-testing");
    assert_eq!(Package::Hello.repository_entry(), "komira-testing");
    assert_eq!(Package::Pxe.repository_entry(), "komira-testing");
    assert_eq!(
        Package::HelloFailReady.repository_entry(),
        "komira-testing-fail"
    );
    assert_eq!(TESTING_ENTRY, "komira-testing");
    assert_eq!(TESTING_FAIL_ENTRY, "komira-testing-fail");
}

/// The `needs` of each job of `release.yml`, as the file lists them (every job's `needs` is one
/// flow sequence on its line).
fn release_needs() -> std::collections::BTreeMap<String, Vec<String>> {
    let text = include_str!("../../../../../.github/workflows/release.yml");
    let jobs = text.split_once("\njobs:\n").expect("a jobs map").1;
    let mut needs = std::collections::BTreeMap::new();
    let mut job: Option<String> = None;
    for line in jobs.lines() {
        let header = line.strip_prefix("  ").and_then(|l| l.strip_suffix(':'));
        if let Some(name) = header.filter(|n| !n.starts_with([' ', '#'])) {
            needs.insert(name.to_owned(), Vec::new());
            job = Some(name.to_owned());
        }
        if let (Some(job), Some(list)) = (&job, line.strip_prefix("    needs: [")) {
            let list = list.strip_suffix(']').expect("needs on one line");
            needs.insert(
                job.clone(),
                list.split(", ").map(str::to_owned).collect::<Vec<String>>(),
            );
        }
    }
    needs
}

#[test]
fn the_deploy_jobs_are_set_desired_and_every_job_it_waits_for() {
    // Catches: a job the deploy waits for left out of DEPLOY_JOBS (a failure of it would not
    // release the release again), or a job after the deploy (the Mac's beta stage, an install
    // check, the promotion to stable) listed, so that its failure deploys the release again.
    let needs = release_needs();
    assert!(needs.contains_key("macos-test") && needs.contains_key("stable-apt-write"));
    let mut deploy = std::collections::BTreeSet::new();
    let mut next = vec!["set-desired".to_owned()];
    while let Some(job) = next.pop() {
        if deploy.insert(job.clone()) {
            next.extend(needs[&job].iter().cloned());
        }
    }
    let listed: std::collections::BTreeSet<String> =
        DEPLOY_JOBS.iter().map(|j| (*j).to_owned()).collect();
    assert_eq!(listed, deploy);
}
