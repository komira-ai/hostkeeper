# hostkeeper_release

What a release says and the package repositories it names, checked in Mojo: the port of the Rust crate
`crates/hostkeeper-release`, in the order of the steps of [the design page](../../docs/design/mojo-hostkeeper.md)
(section 6.2). It is a pure package: it reads no clock, opens no socket and no file. A message goes in and the first
rule it breaks comes out, with the Rust crate's text word for word.

- `target`, `target_error`: `check_targets` (the targets of a set, one list per platform) and `check_entry` (one entry:
  its size, installer, digests, locations, attestation and manifest), refusing with `TargetError` and `EntryError`.
- `manifest`, `manifest_error`, `readiness`, `limits`: the rules every manifest keeps (`check_manifest`) and those its
  installer adds (`check_manifest_for`, `check_hook_of`), refusing with `ManifestError`.
- `receipt`, `staged`: what the daemon checks of an entry on receipt (`check_receipt`) and of the tree its installer
  staged (`check_staged`, over a `StagedTree` the caller implements: the Rust crate takes a closure from a path to
  what is there, which a Mojo public function takes as a trait).
- `installer`, `grammar`: `Installer` and the grammars of digests, stores, repository and package names and locators.
- `keyring`, `registry`, `registry_files`, `descriptor`: the fingerprints of an OpenPGP keyring, a repository's rules
  (`check_repository`, `check_repository_set`), the files a host holds for a set and their digest (`render`,
  `repositories_digest`), and the repository descriptor (`check_descriptor`).

Every error is a struct with a `kind` constant and the Rust `Display` text (`String(e)`), but one: a descriptor that
is not JSON is refused with komira `json`'s message after the Rust crate's prefix, where the Rust crate gives
`serde_json`'s. A quoted input is written by `hostkeeper_config.debug_str` (see that package's README for the
characters it writes as themselves where Rust escapes them). The public functions take and
return owned values only; no pointers. The hashes are komira's `crypto`.

## Examples

A manifest whose `min_hostkeeper` is no version, refused by the first rule it breaks:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_config import Platform, ServiceName
from hostkeeper_proto.release import Container, InstallerBounds, Manifest, Param, Place
from hostkeeper_release import ManifestError, check_manifest

var manifest = Manifest(
    Optional[String](),
    None,
    List[String](),
    Optional[String](),
    List[Place](),
    Dict[String, Param](),
    "latest",
    List[Container](),
    Optional[InstallerBounds](),
    None,
)
var service = ServiceName.parse("web")
var kind = -1
var text = String()
try:
    check_manifest(service, Platform.LINUX_X86_64, manifest)
except e:
    kind = e.kind
    text = String(e)
assert_equal(kind, ManifestError.MIN_HOSTKEEPER)
assert_equal(
    text,
    'min_hostkeeper "latest" is not major.minor.patch: three whole numbers without leading zeros or a suffix',
)
```

The keys of a keyring and their fingerprints, SHA-1 over a version 4 key's packet:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_release import keyring_keys

var packet: List[UInt8] = [0xC6, 9, 4, 0, 0, 0, 1, 1, 0, 1, 1]
var keys = keyring_keys(packet)
assert_equal(len(keys), 1)
assert_equal(keys[0].fingerprint, "F17B098B37BD748A5AF679E392BD49EA23FF2137")
assert_equal(len(keys[0].subkeys), 0)

var refusal = String()
try:
    _ = keyring_keys(List[UInt8]())
except e:
    refusal = String(e)
assert_equal(refusal, "the first packet is not a public key")
```

The digest of a repository set does not depend on the order of its entries, and a different set has another digest:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_proto.release import Repository
from hostkeeper_release import repositories_digest

def entry(name: String) -> Repository:
    var keyring: List[UInt8] = [0xC6, 9, 4, 0, 0, 0, 1, 1, 0, 1, 1]
    return Repository(
        name,
        "apt",
        "https://repo.example.com/debian",
        ["stable"],
        ["main"],
        ["F17B098B37BD748A5AF679E392BD49EA23FF2137"],
        keyring^,
        "",
        "",
        List[UInt8](),
        "",
    )

var forward: List[Repository] = [entry("komira"), entry("other")]
var backward: List[Repository] = [entry("other"), entry("komira")]
var alone: List[Repository] = [entry("komira")]
assert_equal(len(repositories_digest(forward).as_bytes()), 64)
assert_equal(repositories_digest(forward), repositories_digest(backward))
assert_true(repositories_digest(forward) != repositories_digest(alone))
```

An installer read from its name, and the refusal of one the daemon does not know:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_release import Installer

assert_true(Installer.parse("apt") == Installer.APT)
assert_true(Installer.APT.is_native())
var refusal = String()
try:
    _ = Installer.parse("snap")
except e:
    refusal = String(e)
assert_equal(refusal, "\"snap\" is not an installer this daemon knows")
```

## Build files

`BUCK` builds the package with komira's `mojo_library`. `buck2 build //src/hostkeeper_release:hostkeeper_release` runs
every test of `tests/` and the examples above, and makes the package only once they all pass; the fixtures the tests
share come from `//src/hostkeeper_testkit`, named in `test_deps`. `coverage_held` holds the package's line coverage at
komira's 99%.
