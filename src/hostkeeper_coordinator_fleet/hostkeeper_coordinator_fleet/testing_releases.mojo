# =============================================================================
# testing_releases.mojo -- the releases and the repositories the tests of the releases and the picks share.
# =============================================================================
#
# Builders, in the library as testing.mojo is, since a test file cannot import a sibling test file: the entries and the targets
# of crates/hostkeeper-coordinator/src/releases_tests.rs (`entry`, `apt_entry`, `targets`, `archive_targets`,
# `repository_entry`, `repository_targets`, `list`, `hex`) and the repositories of repositories_support.rs (`keyring`,
# `repository`, `komira`, `komira_descriptor`, `komira_added`, `repository_entry`, `macos_entry`). The keyring is one packet, as
# the store's tests build it, whose fingerprint `keyring_keys` reads.
# =============================================================================

from hostkeeper_config import ServiceName
from hostkeeper_proto.release import (
    Blob,
    Container,
    Hook,
    InstallerBounds,
    Location,
    Manifest,
    Param,
    Place,
    Readiness,
    Repository,
    StepBounds,
    Target,
    TargetList,
)
from hostkeeper_release.keyring import keyring_keys


def hex(c: String) -> String:
    """A digest of 64 lower-case hex characters, all `c`."""
    var out = String()
    for _ in range(64):
        out += c
    return out^


def location(locator: String) -> Location:
    """A location in the store `github`."""
    return Location(String("github"), locator)


def _bounds() -> StepBounds:
    return StepBounds(UInt64(0), UInt64(10), UInt64(20), UInt64(30), UInt64(40), Optional[UInt64]())


def _installer_bounds() -> InstallerBounds:
    return InstallerBounds(UInt64(60), UInt64(120), UInt64(300))


def manifest(service: String, installer: String) -> Manifest:
    """A manifest that passes every rule a manifest keeps, for `service` on Linux."""
    if installer == "hostkeeper-archive":
        return Manifest(
            Optional[String](),
            Optional[Hook](),
            List[String](),
            Optional[String](),
            List[Place](),
            Dict[String, Param](),
            "0.4.0",
            List[Container](),
            Optional[InstallerBounds](),
            Optional[Readiness](),
        )
    var command = List[String]()
    command.append(String("bin/", service))
    command.append("update-hook")
    var run = List[String]()
    run.append(String(service, ".service"))
    var package = Optional[String]()
    if installer == "deb" or installer == "rpm":
        package = Optional[String](service)
    return Manifest(
        package^,
        Optional[Hook](
            Hook(
                command^,
                Optional[String](),
                Optional[StepBounds](_bounds()),
                UInt64(50),
                Optional[UInt64](),
                Optional[UInt32](),
                Optional[String](),
                Optional[String](),
                Optional[UInt64](),
            )
        ),
        run^,
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        "0.4.0",
        List[Container](),
        Optional[InstallerBounds](_installer_bounds()),
        Optional[Readiness](),
    )


def entry(service: String, installer: String, c: String, bytes: UInt64) -> Target:
    """An entry of `installer` for `service` whose artifact's digest is all `c` and whose size is `bytes`."""
    var locations = List[Location]()
    locations.append(location(String("example-org/", service, "/releases/download/v2.0/", service, "-", installer)))
    var attested = List[Location]()
    attested.append(location(String("example-org/", service, "/releases/download/v2.0/", service, ".sigstore.json")))
    return Target(
        installer,
        locations^,
        hex(c),
        bytes,
        Optional[Blob](Blob(hex("e"), UInt64(7311), attested^)),
        Optional[Manifest](manifest(service, installer)),
        Optional[String](),
        Optional[String](),
    )


def apt_entry(service: String, digest_text: String, version: String) -> Target:
    """An `apt` entry of `service` from the repository `komira-testing`, pinned by `digest_text`, as a release lists it: no
    location, no size and no attestation, and its hook the package's own program."""
    var one = manifest(service, "apt")
    one.package = Optional[String](service)
    var hook = one.hook.value().copy()
    hook.command = List[String]()
    one.hook = Optional[Hook](hook^)
    return Target(
        String("apt"),
        List[Location](),
        digest_text,
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](one^),
        Optional[String]("komira-testing"),
        Optional[String](version),
    )


def list_of(var entries: List[Target]) -> TargetList:
    """The list of `entries`."""
    return TargetList(entries^)


def targets(service: String) -> Dict[String, TargetList]:
    """Targets of `service`: on `linux-x86_64` a `deb` and a `tarball`, on `macos-arm64` a `tarball`."""
    var out = Dict[String, TargetList]()
    var linux = List[Target]()
    linux.append(entry(service, "deb", "a", 4000))
    linux.append(entry(service, "tarball", "c", 3000))
    out["linux-x86_64"] = list_of(linux^)
    var mac = List[Target]()
    mac.append(entry(service, "tarball", "d", 2000))
    out["macos-arm64"] = list_of(mac^)
    return out^


def archive_targets(service: String) -> Dict[String, TargetList]:
    """Targets of `service` with a `hostkeeper-archive` entry on `linux-x86_64` (after a `deb`; digest all `1`, 1111 bytes) and
    on `macos-arm64` (digest all `2`, 2222 bytes)."""
    var out = Dict[String, TargetList]()
    var linux = List[Target]()
    linux.append(entry(service, "deb", "a", 4000))
    linux.append(entry(service, "hostkeeper-archive", "1", 1111))
    out["linux-x86_64"] = list_of(linux^)
    var mac = List[Target]()
    mac.append(entry(service, "hostkeeper-archive", "2", 2222))
    out["macos-arm64"] = list_of(mac^)
    return out^


def repository_entry(service: String, repository: String) -> Target:
    """A repository entry of `service` that passes every rule of the release: `apt` from the entry `repository` of the registry
    at `1:1.6.0-1`, pinned by the digest all `a`, its manifest naming the package `service`."""
    var one = manifest(service, "apt")
    one.package = Optional[String](service)
    var hook = one.hook.value().copy()
    hook.command = List[String]()
    one.hook = Optional[Hook](hook^)
    return Target(
        String("apt"),
        List[Location](),
        hex("a"),
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](one^),
        Optional[String](repository),
        Optional[String]("1:1.6.0-1"),
    )


def macos_entry(service: String, channel: String, version: String) -> Target:
    """A named-version entry of a Mac's `.pkg` of `service` from `channel` at `version`: `macos-pkg`, 1000 bytes, the package
    `dev.<service>.server`."""
    var out = repository_entry(service, channel)
    out.installer = "macos-pkg"
    out.package_version = Optional[String](version)
    out.bytes = 1000
    var one = out.manifest.value().copy()
    one.package = Optional[String](String("dev.", service, ".server"))
    var run = List[String]()
    run.append(service)
    one.run = run^
    out.manifest = Optional[Manifest](one^)
    return out^


def repository_targets(service: String) -> Dict[String, TargetList]:
    """Targets of `service` with a repository entry then a tarball on `linux-x86_64`."""
    var out = Dict[String, TargetList]()
    var linux = List[Target]()
    var repo = manifest(service, "apt")
    repo.package = Optional[String](service)
    linux.append(
        Target(
            String("apt"),
            List[Location](),
            hex("a"),
            UInt64(0),
            Optional[Blob](),
            Optional[Manifest](repo^),
            Optional[String]("komira-testing"),
            Optional[String]("1:1.6.0-1"),
        )
    )
    linux.append(entry(service, "tarball", "c", 3000))
    out["linux-x86_64"] = list_of(linux^)
    return out^


def service_name(text: String) raises -> ServiceName:
    """The service name `text`."""
    return ServiceName.parse(text)


def _keyring(seed: UInt8) -> List[UInt8]:
    """A keyring of one public key whose body is made from `seed`: one packet, tag 6, of a version 4 key."""
    var out = List[UInt8]()
    out.append(0xC6)
    out.append(14)
    out.append(4)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(22)
    for _ in range(8):
        out.append(seed)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def repository(name: String, uri: String, suites: List[String], seed: UInt8) raises -> Repository:
    """A public apt repository `name` at `uri` with `suites`, signed by the key of `seed`."""
    var keyring = _keyring(seed)
    var fingerprints = List[String]()
    fingerprints.append(keyring_keys(keyring)[0].fingerprint)
    var components = List[String]()
    components.append("main")
    return Repository(
        name, "apt", uri, suites.copy(), components^, fingerprints^, keyring^, "", "", List[UInt8](), ""
    )


def komira(seed: UInt8) raises -> Repository:
    """The repository `komira`, with the suites `testing` and `stable`, signed by the key of `seed`."""
    var suites = List[String]()
    suites.append("testing")
    suites.append("stable")
    return repository("komira", "https://packages.example.com/apt", suites^, seed)


def komira_descriptor(keyring: List[UInt8]) raises -> List[UInt8]:
    """The descriptor of the repository `komira` of the tests: the channels `testing` and `stable`, an apt format, and a macOS
    format whose packages are `hostkeeper` and `hello` (hello's installer is in hostkeeper's directory)."""
    var text = (
        String('{"version":1,"name":"komira","channels":["testing","stable"],"key":{"keyring":"k.gpg","fingerprints":["')
        + keyring_keys(keyring)[0].fingerprint
        + '"]},"formats":{"apt":{"path":"apt","components":["main"]},"macos-pkg":{"path":"pkg",'
        + '"platforms":["macos-arm64"],"packages":{"hostkeeper":{"dir":"hostkeeper"},"hello":{"dir":"hostkeeper"}}}}}'
    )
    return _bytes(text)


def komira_added(seed: UInt8) raises -> Repository:
    """`komira` as `Repositories.Add` keeps it: with the descriptor of `komira_descriptor` and its base URL."""
    var out = komira(seed)
    out.base_uri = "https://packages.example.com"
    out.descriptor = komira_descriptor(out.keyring)
    return out^
