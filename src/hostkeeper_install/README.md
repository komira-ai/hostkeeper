# hostkeeper_install

The host daemon's installers, in Mojo: the port of the Rust crate `hostkeeper-install` (`crates/hostkeeper-install`), its
`macos-pkg` installer and `mac_verify` included, steps H17 and H29 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate
stays the one a release ships; this package is built and tested beside it, and the switch is a later step. Every module is
imported by its path (`from hostkeeper_install.apt import Apt`).

An installer puts a release's files on the host: the version directory the core walks, seals and publishes
(`stage_filled`), a package a native package manager installs (the repository installer, with `apt`), and the registry of
what a build ships. The tools a native installer runs are a port (`Tools`), run as transient units by `repository_launcher`
and scripted by the tests (`fakes_apt`).

## Modules

- `outcome`, `tools`, `lock`, `installer`, `host`, `program`, `announce`: how an installer step fails, the tools of an
  installer and the port they run behind, the host-wide installer lock, the registry of installers and the order a native
  installer is given, the host's file system under a root, the hook program of a native entry resolved in its tree, and which
  installers a daemon announces.
- `version`, `version_error`, `version_fill`, `version_fs`, `version_publish`, `version_seal`, `version_service`: the
  version directory of a package on the host: a staging directory the caller filled, sealed and published in one piece.
- `repository`: the repository installer's order (`Order`), its bounds, its directories, its answers (`Staged`, `Activated`,
  `Removed`, `Drift`) and the work directory.
- `repository_stage`, `repository_activate`, `repository_remove`, `repository_wait`: its steps over the ports (`Ports`):
  `stage` (index, stanza, dependency check, download, checks, kept copy), `activate` (install from the kept copy, hold,
  enable, record), `remove` (release, purge, links, record) with the drift check, and the wait for the package manager's lock.
- `repository_installer`: `RepositoryInstaller`, the struct the steps are called on, and `NoMirror`.
- `repository_config`, `repository_outcome`, `repository_tools`, `repository_record`, `repository_lock`, `repository_tree`,
  `repository_enable`, `repository_loaded`, `repository_policy`, `repository_mirror`, `repository_announce`,
  `repository_launcher`, `repository_backend`: the entries of the host's repository configuration, a step's failure, the
  tools and their port, the service's record, the lock, the package's unit files and their enablement, the check that systemd
  loads the package's unit, the `policy-rc.d` file, the mirror port, when a daemon announces the installer, the port over
  the step launcher, and the values a backend reads.
- `apt`, `apt_parse`, `apt_version`: the `apt` backend (its options, its commands, its copy of the index), what it reads of
  its tools' output, and dpkg's grammars and order of versions.
- `fakes`, `fakes_apt`, `fakes_apt_model`, `fakes_apt_verbs`, `fakes_env`: what the tests stand on: the version rig with
  its faulty file system, and the scripted package manager (`FakeHost`, a model of apt, dpkg and dpkg-deb that writes the files
  they would write) with the host of one test (`Env`).
- `_sys`, `_path`, `_text`: the package's file layer over komira's `libc` (the one owner of its external calls), what Rust's
  `Path` and `BTreeSet` have that Mojo's `String` and `List` have not, and Rust's `str` helpers.

## The `macos-pkg` installer (step H29)

- `macos_pkg`: `MacosInstaller`, the facade (`stage`, `activate`, `enable`, `remove`, `retire`) over `MacosPorts` of `macos_ports`.
- `macos_stage`, `macos_activate`, `macos_remove`, `macos_drift`: its steps over the ports, and the observer's drift check.
- `macos_order`, `macos_own`, `macos_record`, `macos_tree`: the order of a step, hostkeeper's own package, the service's record
  (`PkgRecord`, the port `PkgRecords`) and the sorted tree of a payload.
- `macos_shape`, `macos_payload`, `macos_receipt`, `macos_signature`, `macos_signers`, `macos_xml`: what is read of a package
  (its Distribution and PackageInfo, its bill of materials, `pkgutil`'s answers, `pkgutil --check-signature` and the signers file).
- `mac_verify`: the port `MacVerify` of the checks of a package's files and the three verdicts of a signature.
- `host_tools`: `HostTools`, the `Tools` of the Mac, run through `hostkeeper_launchd`'s `LaunchctlProcess`.
- `fakes_mac`, `fakes_mac_rig`: the scripted Mac (`FakeMac`, a model of pkgutil, installer, lsbom and launchctl that writes the
  files an installation would write) and the rig of a test (`Rig`).

It differs from the Rust in these ways:

- The steps are free functions of `MacosPorts[T, R]` and `MacosInstaller` calls them, as the repository installer does.
- A `BTreeMap` of paths is `Tree`, a sorted list; a `BTreeSet` is a sorted `List[String]`.
- `Activated` is two fields (`drifted`, `drift_version`), not an `Option` of an `Option`.
- The drift check's `Seen` is parallel lists, not a map.
- The scripted Mac's faults are data kinds (`Fault`), not closures.
- No crypto is written here: the signers' fingerprints are text compared as the Rust compares them.
- The tests' `every_macos_pkg_failure_reads_as_the_repository_failure_of_its_token` is `test_a_pkg_failure_is_this_installers_with_the_same_token_and_detail`
  of `test_repo_outcome`: the conversion is `Failure.from_pkg` of `repository_outcome`.
- Tests with no Rust counterpart hold the measured code to behaviour: `test_text_path` (`_text`, `_path`), `test_sys_errors` (`_sys`),
  `test_macos_edges`, `test_repo_edges`, and, for the fakes that are measured library code, `test_fakes_edges`,
  `test_env_edges` and `test_apt_verb_edges`. `test_macos_jobs` and `test_macos_host_errors` are the ports of the Rust `jobs.rs` and
  `host_errors.rs`; the two stage cases that need a path that is not UTF-8 are not ported, since a Mojo `String` holds only UTF-8.
- `mac_verify` has no `xattr` or `codesign` implementation: the Rust has none off the Mac either; only the trait and its types.

## Decisions of the port

- A port is a type parameter, as in `hostkeeper_steps`: `Tools`, `Records`, `Pause` and `Mirror` are traits, the host's own
  are `Ports[T, R, P, M]` of `repository_wait` and the struct `RepositoryInstaller[T, R, P, M]` over it. A port is a handle:
  its copies share what it keeps (`ArcPointer`), as the Rust references do.
- There is one backend, `Apt`, and the Rust trait `Backend` is its own methods; the steps are free functions of `Ports` that
  the struct's methods call, so no module needs another's struct, and a method of a struct cannot be split over modules.
- The errors are one struct with a kind and the Rust `Display` text (`Failure`, `MirrorError`, `ToolError`), and an `io::Error`
  is `IoError` written as `<strerror> (os error N)`. That `IoError` is `hostkeeper_steps`' own, imported from its module
  `_sys`, because the ports this package shares with `hostkeeper_steps` raise it; the package's modules use no other
  name of it (its tests use its file helpers, as the README of `hostkeeper_steps` does).
- A set is a `List[String]` sorted by bytes, each text once; a `BTreeMap` is read in the byte order of its keys.
- The scripted package manager is in `fakes_apt`, apart from the version rig of `fakes`, so that a `Call` of the two do not
  share a name; the package models of one test are unique by random digits where the Rust counts builds.

## Examples

The options every apt run passes, their lock timeout the only one that differs between runs:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_install.apt import options

var wait = options("/var/lib/hostkeeper/apt/web", 30)
var none = options("/var/lib/hostkeeper/apt/web", 0)
assert_equal(wait[0], "-o")
assert_equal(wait[1], "Dir::Etc::SourceList=/dev/null")
assert_equal(wait[2 * 2 + 1], "Dir::Etc::Trusted=/dev/null")
var differing = 0
for i in range(len(wait)):
    if wait[i] != none[i]:
        differing += 1
        assert_equal(wait[i], "DPkg::Lock::Timeout=30")
assert_equal(differing, 1)
```

A package's name and version are checked against dpkg's grammars before anything runs:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_install.apt import Apt

var apt = Apt()
assert_false(Bool(apt.check_names("mdm", "1.4.0-1")))
assert_equal(apt.check_names("Mdm", "1.4.0-1").value(), 'the package "Mdm" is not a dpkg package name')
assert_equal(apt.check_names("mdm", "x 1").value(), 'the package version "x 1" is not a dpkg version')
```

A service's record is kept as serde_json writes it, compactly, its links a sorted set:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_install.repository_record import PackageRecord

var links = List[String]()
links.append("/etc/systemd/system/multi-user.target.wants/mdm.service")
var record = PackageRecord("apt", "mdm", "1.4.0-1", "main", links, True)
var text = record.to_json()
assert_equal(
    text,
    '{"installer":"apt","package":"mdm","version":"1.4.0-1","repository":"main",'
    '"links":["/etc/systemd/system/multi-user.target.wants/mdm.service"],"pending":true}',
)
assert_true(PackageRecord.from_json(text) == record)
```

A payload's paths are kept in the byte order of the Rust `BTreeMap`, so `Z` sorts before `a`:

<!-- mojo-hidden from std.testing import assert_true, assert_false -->
```mojo
from hostkeeper_install.macos_tree import less

assert_true(less("Z", "a"))
assert_true(less("a", "ab"))
assert_false(less("ab", "ab"))
```
