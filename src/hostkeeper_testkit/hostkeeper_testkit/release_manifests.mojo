"""Valid releases to break one rule at a time: a manifest and an entry for every installer, each passing every
check, so a test changes one field and sees exactly that field refused.

The port of `crates/hostkeeper-release/tests/manifest/support.rs`, with the same names and the same values. The
installer of a fixture is given by its spelling (`"apt"`, `"macos-pkg"`): this package cannot import
`hostkeeper_release`, whose tests it serves.
"""

from proto_codec import encode_proto

from hostkeeper_config import HostkeeperVersion, Platform, ServiceName
from hostkeeper_proto.release import (
    Blob,
    Container,
    Hook,
    InstallerBounds,
    Location,
    Manifest,
    Param,
    Place,
    Port,
    StepBounds,
    Target,
    TargetList,
    Volume,
)

comptime _APT = "apt"
comptime _MACOS_PKG = "macos-pkg"


def web() raises -> ServiceName:
    """The service every fixture is of."""
    return ServiceName.parse("web")


def platform_of(installer: String) -> Platform:
    """The platform each fixture is built for: macOS for `macos-pkg`, whose units are launchd labels, Linux for the
    others."""
    if installer == _MACOS_PKG:
        return Platform.MACOS_ARM64
    return Platform.LINUX_X86_64


def LINUX() -> Platform:
    """The platform of the Linux fixtures."""
    return Platform.LINUX_X86_64


def version(text: String) raises -> HostkeeperVersion:
    """A hostkeeper version read from `text`."""
    return HostkeeperVersion.parse(text)


def digest(c: String) -> String:
    """A digest of 64 copies of the character `c` (lower-case hex for a hex digit)."""
    var out = String()
    for _ in range(64):
        out += c
    return out^


def hook() -> Hook:
    """A hook with a program and every bound set, the deadline exactly `verify` plus `rollback`."""
    var command = List[String]()
    command.append("bin/web")
    command.append("update-hook")
    return Hook(
        command^,
        Optional[String]("restore"),
        Optional[StepBounds](
            StepBounds(
                UInt64(0),
                UInt64(10),
                UInt64(20),
                UInt64(30),
                UInt64(40),
                Optional[UInt64](UInt64(5)),
            )
        ),
        UInt64(50),
        Optional[UInt64](UInt64(3600)),
        Optional[UInt32](UInt32(3)),
        Optional[String](),
        Optional[String](),
        Optional[UInt64](UInt64(960)),
    )


def bounds() -> InstallerBounds:
    """The installer bounds every fixture manifest sets."""
    return InstallerBounds(UInt64(60), UInt64(120), UInt64(3600))


def text(value: String) -> Param:
    """A text param."""
    return Param(
        1,
        Optional[String](value),
        Optional[Int64](),
        Optional[Float64](),
        Optional[Bool](),
    )


def _integer(value: Int64) -> Param:
    return Param(
        2,
        Optional[String](),
        Optional[Int64](value),
        Optional[Float64](),
        Optional[Bool](),
    )


def _float(value: Float64) -> Param:
    return Param(
        3,
        Optional[String](),
        Optional[Int64](),
        Optional[Float64](value),
        Optional[Bool](),
    )


def _flag(value: Bool) -> Param:
    return Param(
        4,
        Optional[String](),
        Optional[Int64](),
        Optional[Float64](),
        Optional[Bool](value),
    )


def place(kind: String, source: String, path: String) -> Place:
    """A `place` entry."""
    return Place(kind, source, path)


def container() -> Container:
    """A container with a port and a volume."""
    var args = List[String]()
    args.append("--port")
    args.append("8080")
    var ports = List[Port]()
    ports.append(Port(UInt32(8080), UInt32(8080), True))
    var volumes = List[Volume]()
    volumes.append(Volume("/var/lib/web/data", "/data", False))
    return Container("web-api.service", args^, ports^, volumes^)


def native_hook() -> Hook:
    """The hook of a native entry: a program the package installs, by its absolute path, and a boot step."""
    var out = hook()
    var command = List[String]()
    command.append("/usr/bin/web")
    command.append("update-hook")
    out.command = command^
    return out^


def _base_manifest() -> Manifest:
    """The fields every fixture manifest shares: the hook's bounds, the health URL and the params."""
    var params = Dict[String, Param]()
    # The keys go in sorted order, the order a protobuf map is written in.
    params["debug"] = _flag(False)
    params["listen"] = text("8080")
    params["ratio"] = _float(0.5)
    params["workers"] = _integer(Int64(4))
    return Manifest(
        Optional[String](),
        Optional[Hook](hook()),
        List[String](),
        Optional[String]("http://127.0.0.1:8080/healthz"),
        List[Place](),
        params^,
        "0.4.0",
        List[Container](),
        Optional[InstallerBounds](bounds()),
        None,
    )


def manifest(installer: String) raises -> Manifest:
    """A manifest `installer` takes, with every field it allows set."""
    var out = _base_manifest()
    out.hook = Optional[Hook](native_hook())
    var run = List[String]()
    if installer == _MACOS_PKG:
        out.package = Optional[String]("dev.web.server")
        run.append("web")
        run.append("web.worker")
    elif installer == _APT:
        out.package = Optional[String]("web")
        run.append("web.service")
        run.append("web-cache.timer")
    else:
        raise Error(String("no fixture manifest for the installer ") + installer)
    out.run = run^
    return out^


def placed_manifest() -> Manifest:
    """A manifest of the shared rules alone, with the fields only a withdrawn installer used set: a hook with a
    program, `place` entries and no package. No installer of this package takes it, and an entry of an unlisted
    installer carries it."""
    var out = _base_manifest()
    var run = List[String]()
    run.append("web.service")
    out.run = run^
    var places = List[Place]()
    places.append(place("unit", "units/web.service", "web.service"))
    places.append(place("unit", "units/web@.service", "web@.service"))
    places.append(place("file", "files/web.conf", "/etc/web/web.conf"))
    places.append(place("file", "files/share", "/opt/web/share"))
    out.place = places^
    return out^


def container_manifest() -> Manifest:
    """A manifest of the shared rules alone with a container and no hook program, as a withdrawn image installer's
    was."""
    var out = _base_manifest()
    var bare = hook()
    bare.command = List[String]()
    bare.boot = Optional[String]()
    out.hook = Optional[Hook](bare^)
    var run = List[String]()
    run.append("web-api.service")
    out.run = run^
    var containers = List[Container]()
    containers.append(container())
    out.containers = containers^
    return out^


def bare_manifest() -> Manifest:
    """A manifest holding `min_hostkeeper` alone, as an archive entry's was."""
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
        None,
    )


def location(store: String, locator: String) -> Location:
    """A location of an artifact."""
    return Location(store, locator)


def attested_artifact(installer: String, var manifest: Manifest) -> Target:
    """An artifact entry named `installer`, which may be none of this package's, with `manifest`, its artifact's
    locations and digest, and an attestation."""
    var locations = List[Location]()
    locations.append(location("lan", "releases/web/1.6.0/web.bin"))
    locations.append(location("github", "example-org/web/releases/download/v1.6.0/web.bin"))
    var attestation_locations = List[Location]()
    attestation_locations.append(
        location("github", "example-org/web/releases/download/v1.6.0/web.bin.sigstore.json")
    )
    return Target(
        installer,
        locations^,
        digest("a"),
        UInt64(48_812_032),
        Optional[Blob](Blob(digest("b"), UInt64(7311), attestation_locations^)),
        Optional[Manifest](manifest^),
        Optional[String](),
        Optional[String](),
    )


def entry(installer: String) raises -> Target:
    """An entry of `installer` with its manifest: a repository entry (`repository_entry`) for a backend of the
    repository installer, an artifact entry for any other, with an attestation but for `macos-pkg`, whose entry
    carries none."""
    if installer == _APT:
        var out = repository_entry()
        out.installer = installer
        return out^
    var attested = attested_artifact(installer, manifest(installer))
    if installer == _MACOS_PKG:
        attested.attestation = Optional[Blob]()
    return attested^


def unlisted(name: String) -> Target:
    """An artifact entry of a withdrawn installer's name (`tarball`, `hostkeeper-archive`, `deb`), with a manifest
    of the shared rules alone (`placed_manifest`)."""
    return attested_artifact(name, placed_manifest())


def repository_entry() raises -> Target:
    """A repository entry as CI sends it (packages-repositories.md section 1): `apt`, the repository, the package
    version, the pin, and a manifest naming the package; no location, no size and no attestation."""
    return Target(
        _APT,
        List[Location](),
        digest("d"),
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](manifest(_APT)),
        Optional[String]("komira-testing"),
        Optional[String]("1:1.6.0-1"),
    )


def named(name: String) raises -> Target:
    """An artifact entry of the installer `name`, which may be one no daemon lists (a withdrawn `deb` or `rpm`, or
    any other of the grammar), with a manifest naming a package and a hook program, as such an entry had before the
    installers were withdrawn."""
    var shared = manifest(_APT)
    shared.hook = Optional[Hook](hook())
    return attested_artifact(name, shared^)


def named_list(names: List[String]) raises -> TargetList:
    """A list of the artifact entries of the installers `names` (`named`), in that order."""
    var entries = List[Target]()
    for name in names:
        entries.append(named(name))
    return TargetList(entries^)


def list_of(installers: List[String]) raises -> TargetList:
    """A list of the entries of `installers`, in that order (Rust `list`)."""
    var entries = List[Target]()
    for installer in installers:
        entries.append(entry(installer))
    return TargetList(entries^)


def targets(keys: List[String], lists: List[TargetList]) raises -> Dict[String, TargetList]:
    """Targets keyed by platform spelling: `keys[i]` holds `lists[i]`."""
    if len(keys) != len(lists):
        raise Error("targets: one key for each list")
    var out = Dict[String, TargetList]()
    for i in range(len(keys)):
        out[keys[i]] = lists[i].copy()
    return out^


def pad_manifest_to(mut manifest: Manifest, bytes: Int) raises:
    """Pads the text param `pad` of `manifest` so the manifest encodes to exactly `bytes` bytes."""
    manifest.params["pad"] = text("")
    var fill = bytes - len(encode_proto(manifest))
    if fill < 0:
        fill = 0
    # A longer string can take a longer length prefix; settle on the exact size.
    while True:
        var padding = String()
        for _ in range(fill):
            padding += "x"
        manifest.params["pad"] = text(padding)
        var now = len(encode_proto(manifest))
        if now == bytes:
            return
        if now < bytes or now - bytes > fill:
            raise Error("a pad only grows the encoding")
        fill -= now - bytes
