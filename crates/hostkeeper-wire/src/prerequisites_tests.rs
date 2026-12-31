use super::*;

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|name| (*name).to_owned()).collect()
}

/// Proves every known prerequisite is read back from its own name, and that the Command Line Tools
/// apply to macOS and not to Linux.
#[test]
fn every_known_prerequisite_is_read_from_its_name() {
    for known in KNOWN {
        assert_eq!(Prerequisite::parse(known.name()), Some(known));
        assert!(is_name(known.name()));
    }
    let clt = Prerequisite::XcodeCommandLineTools;
    assert_eq!(clt.name(), "xcode-command-line-tools");
    assert!(clt.on_macos());
    assert!(!clt.on_linux());
    assert_eq!(Prerequisite::parse("xcode-command-line-tool"), None);
    assert_eq!(Prerequisite::parse(""), None);
}

/// The Linux prerequisites by their names on the wire, each the name of its distribution package.
const LINUX: [(&str, Prerequisite); 6] = [
    ("crun", Prerequisite::Crun),
    ("fuse3", Prerequisite::Fuse3),
    ("ipmitool", Prerequisite::Ipmitool),
    ("nftables", Prerequisite::Nftables),
    ("uidmap", Prerequisite::Uidmap),
    ("xfsprogs", Prerequisite::Xfsprogs),
];

/// Proves each Linux prerequisite is read from its package's name and named by it again, keeps the
/// grammar of a name, applies to Linux and not to macOS, and is known; and that a name one letter
/// off is not one.
///
/// Catches: a new name left out of `KNOWN` (the coordinator would refuse it), or one that a Mac
/// would try to install.
#[test]
fn each_linux_prerequisite_is_its_package_name_and_applies_to_linux_only() {
    for (name, prerequisite) in LINUX {
        assert_eq!(Prerequisite::parse(name), Some(prerequisite), "{name}");
        assert_eq!(prerequisite.name(), name);
        assert!(is_name(name), "{name}");
        assert!(prerequisite.on_linux(), "{name}");
        assert!(!prerequisite.on_macos(), "{name}");
        assert!(KNOWN.contains(&prerequisite), "{name}");
    }
    assert_eq!(Prerequisite::parse("crun3"), None);
    assert_eq!(Prerequisite::parse("fuse"), None);
}

/// Proves `KNOWN` lists every prerequisite once, in the order of their names, and fits in one set.
///
/// Catches: a name added out of order or twice, or a vocabulary larger than a set may hold.
#[test]
fn known_is_in_the_order_of_the_names_and_fits_a_set() {
    let names: Vec<&str> = KNOWN.iter().map(|known| known.name()).collect();
    let mut sorted = names.clone();
    sorted.sort_unstable();
    sorted.dedup();
    assert_eq!(names, sorted);
    assert_eq!(
        names,
        [
            "crun",
            "fuse3",
            "ipmitool",
            "nftables",
            "uidmap",
            "xcode-command-line-tools",
            "xfsprogs",
        ]
    );
    let owned: Vec<String> = names.iter().map(|name| (*name).to_owned()).collect();
    assert_eq!(check_set(&owned), Ok(()));
}

/// Proves the grammar of a name at each of its edges.
#[test]
fn a_name_keeps_the_grammar() {
    assert!(is_name("a"));
    assert!(is_name("a-1"));
    assert!(is_name(&"a".repeat(MAX_NAME_BYTES)));
    for bad in [
        "",
        "1a",
        "-a",
        "a-",
        "a--b",
        "A",
        "a_b",
        "a b",
        "é",
        &"a".repeat(MAX_NAME_BYTES + 1),
    ] {
        assert!(!is_name(bad), "{bad:?} is no name");
    }
}

/// Proves a set is refused for too many names, a name out of the grammar or one twice, each
/// naming the place, and that the empty set, a full set and an unknown well-formed name pass.
#[test]
fn a_set_keeps_the_rules_of_a_set() {
    assert_eq!(check_set(&[]), Ok(()));
    assert_eq!(
        check_set(&names(&["xcode-command-line-tools", "later-thing"])),
        Ok(())
    );
    let full: Vec<String> = (0..MAX_PREREQUISITES).map(|n| format!("p{n}")).collect();
    assert_eq!(check_set(&full), Ok(()));
    let mut over = full.clone();
    over.push("p-over".to_owned());
    assert_eq!(
        check_set(&over),
        Err(PrerequisiteSetError::TooMany {
            count: MAX_PREREQUISITES + 1
        })
    );
    assert_eq!(
        check_set(&names(&["a", "B"])),
        Err(PrerequisiteSetError::Name { place: 2 })
    );
    assert_eq!(
        check_set(&names(&["a", "b", "a"])),
        Err(PrerequisiteSetError::Twice { place: 3, first: 1 })
    );
    assert_eq!(
        PrerequisiteSetError::Twice { place: 3, first: 1 }.to_string(),
        "prerequisite 3 is prerequisite 1 again"
    );
    assert_eq!(
        PrerequisiteSetError::TooMany { count: 17 }.to_string(),
        "17 prerequisites, more than the 16 a set may hold"
    );
    assert_eq!(
        PrerequisiteSetError::Name { place: 2 }.to_string(),
        "prerequisite 2 is not a prerequisite name (1 to 64 bytes of a-z, 0-9 and -, starting with a letter, not ending with - or holding --)"
    );
}

/// Proves the digest is the SHA-256 of the names each followed by a newline, so that the order
/// counts and the empty set has the digest of no bytes.
#[test]
fn the_digest_is_of_the_names_in_order() {
    assert_eq!(
        digest(&[]),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    // printf 'xcode-command-line-tools\n' | sha256sum
    assert_eq!(
        digest(&names(&["xcode-command-line-tools"])),
        "b8bd30efc075831d9224f57d243e12171dd8df33329d22baed4034dab09a4ca3"
    );
    assert_ne!(digest(&names(&["a", "b"])), digest(&names(&["b", "a"])));
    assert_eq!(digest(&names(&["a"])).len(), 64);
}
