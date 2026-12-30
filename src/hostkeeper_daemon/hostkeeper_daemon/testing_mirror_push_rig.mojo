# =============================================================================
# testing_mirror_push_rig.mojo -- the harness of the tests of `repository_push`: keyrings, entries and sets built by hand, and a
# rig of a managed host in a scratch directory.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/src/repository_push_tests.rs (`keyring`, `entry`, `set_of`, `komira`,
# `Rig`, `private`, `mirrored`).
#
# Deviations from the Rust:
#   * The rig's ports are a value the push holds a copy of (see `repository_push`): what a test changes of `ports` is given to
#     a new push with `Rig.push_over`. The entries in use are shared by the copies, as the Rust `Arc` shares them.
#   * The Rust `Rig::with(name, native, shape)` takes a closure; here `shape` is one of the `SHAPE_` constants.
# =============================================================================

from hostkeeper_install.announce import Announcement
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner
from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_release.installer import Installer
from hostkeeper_release.keyring import keyring_keys
from hostkeeper_release.registry_files import HostFile, repositories_digest
from hostkeeper_steps._sys import chmod, join, list_names, lstat, mkdir_p, write_private
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.link_seam import PushedSet
from hostkeeper_daemon.repository_ports import RepositoryPorts, beside, parent_path
from hostkeeper_daemon.repository_push import RepositoryPush
from hostkeeper_daemon.repository_shared import Managed, STAGING
from hostkeeper_daemon.testing_mirror_push import put_file
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime SHAPE_NONE: Int = 0
"""The live directory and its parent are not there."""
comptime SHAPE_ETC_FILE: Int = 1
"""A file is where the live directory's grandparent belongs, so its parent cannot be made."""
comptime SHAPE_LIVE_FILE: Int = 2
"""A file is where the live directory belongs, in a parent that is there."""

def komira_files() -> List[String]:
    """The files a set for `komira` is written as."""
    var out = List[String]()
    out.append("komira-stable.sources")
    out.append("komira-testing.sources")
    out.append("komira.gpg")
    return out^


struct Key(Copyable, Movable):
    """A binary keyring of one public key and the key's fingerprint."""

    var bytes: List[UInt8]
    var fingerprint: String

    def __init__(out self, var bytes: List[UInt8], fingerprint: String):
        self.bytes = bytes^
        self.fingerprint = fingerprint.copy()


def keyring(seed: UInt8) raises -> Key:
    """A binary keyring of one public key (a v4 key packet of 14 bytes of body, which `seed` makes its own) and its
    fingerprint."""
    var body = List[UInt8]()
    for b in [4, 0, 0, 0, Int(seed), 1, 0, 8, 0xAA, 0xBB, 0xCC, Int(seed), 0xDD, 0xEE]:
        body.append(UInt8(b))
    var bytes = List[UInt8]()
    bytes.append(UInt8(0x99))
    bytes.append(UInt8(0))
    bytes.append(UInt8(len(body)))
    bytes.extend(body^)
    return key_of(bytes^)


def key_of(var bytes: List[UInt8]) raises -> Key:
    """The key of the binary keyring `bytes`, with its fingerprint; a keyring the loader's parser refuses is an error of the test."""
    try:
        var found = keyring_keys(bytes)
        return Key(bytes^, found[0].fingerprint)
    except e:
        raise Error("a keyring: " + String(e))


def entry(name: String, suites: List[String], seed: UInt8) raises -> RepositoryEntry:
    """A public entry of `name` with the suites `suites` and the keyring `seed` makes."""
    var key = keyring(seed)
    var components = List[String]()
    components.append("main")
    var fingerprints = List[String]()
    fingerprints.append(key.fingerprint)
    return RepositoryEntry(
        name,
        "apt",
        "https://repo.example.com/debian",
        suites.copy(),
        components^,
        fingerprints^,
        key.bytes.copy(),
        "",
        "",
        List[UInt8](),
        "",
    )


def private(name: String, suite: String, seed: UInt8) raises -> RepositoryEntry:
    """A private entry of the host's group `suite`: the origin's URI, no credential (the host is never sent one)."""
    var suites = List[String]()
    suites.append(suite)
    var made = entry(name, suites, seed)
    made.access = "hosts"
    return made^


def set_of(generation: UInt64, var entries: List[RepositoryEntry]) -> PushedSet:
    """The set of `entries`, its digest the registry's."""
    var digest = repositories_digest(entries)
    return PushedSet(generation, digest, entries^)


def komira(generation: UInt64, seed: UInt8) raises -> PushedSet:
    """The komira set: stable and testing of one repository."""
    var suites = List[String]()
    suites.append("stable")
    suites.append("testing")
    var entries = List[RepositoryEntry]()
    entries.append(entry("komira", suites, seed))
    return set_of(generation, entries^)


def sink_over(ports: RepositoryPorts, log: Notes) raises -> RepositoryPush[AlertSink]:
    """The push over `ports`, writing to `log`; ports with no repository directory (a host that is not managed) are an error of the
    test."""
    var made = RepositoryPush[AlertSink].new(ports, Announcement(), AlertSink.into(log))
    if not made:
        raise Error("a managed host has a sink")
    return made.take()


struct Rig(Movable):
    """A managed host in a scratch directory, owned by the test's own user as the loader's rule asks, with no real `/etc`."""

    var scratch: Scratch
    var base: String
    var live: String
    var ports: RepositoryPorts
    var log: Notes
    var push: RepositoryPush[AlertSink]

    def __init__(
        out self,
        var scratch: Scratch,
        base: String,
        live: String,
        var ports: RepositoryPorts,
        log: Notes,
        var push: RepositoryPush[AlertSink],
    ):
        self.scratch = scratch^
        self.base = base.copy()
        self.live = live.copy()
        self.ports = ports^
        self.log = log.copy()
        self.push = push^

    @staticmethod
    def new(name: String) raises -> Self:
        """A rig whose live directory, `<base>/etc/hostkeeper/repositories`, and its parent are not there."""
        return Self.shaped(name, SHAPE_NONE)

    @staticmethod
    def shaped(name: String, shape: Int) raises -> Self:
        """A rig whose live directory is `<base>/etc/hostkeeper/repositories`, set up as `shape` says."""
        var scratch = Scratch.new(name)
        var base = scratch.path.copy()
        mkdir_p(join(base, "state/packages"))
        var live = join(base, "etc/hostkeeper/repositories")
        if shape == SHAPE_ETC_FILE:
            put_file(join(base, "etc"), "a file in the way")
        elif shape == SHAPE_LIVE_FILE:
            put_file(join(base, "etc/hostkeeper/repositories"), "x")
        var owner = lstat(base).value().uid
        var ports = RepositoryPorts(join(base, "state/packages"), base, Repositories(), Owner(owner, UInt32(0))).with_managed(
            Managed(live, owner, Optional[Installer](Installer.APT))
        )
        var log = Notes()
        var made = sink_over(ports, log)
        return Self(scratch^, base, live, ports^, log^, made^)

    def push_over(self, ports: RepositoryPorts) -> Optional[RepositoryPush[AlertSink]]:
        """A push over `ports`, writing to this rig's log; none when `ports` has no repository directory."""
        return RepositoryPush[AlertSink].new(ports, Announcement(), AlertSink.into(self.log))

    def mirror(self) -> String:
        """The mirrors' parent of the host, as the sets are rendered for it."""
        return self.ports.dirs.mirror.copy()

    def staging(self) -> String:
        """The directory a set is staged in."""
        return beside(parent_path(self.live), STAGING)

    def place(self, files: List[HostFile]) raises:
        """Places `files` as host setup would: the directory at 0755, each file at 0644."""
        mkdir_p(self.live)
        chmod(self.live, 0o755)
        for file in files:
            var path = join(self.live, file.name)
            write_private(path, Span(file.bytes))
            chmod(path, 0o644)

    def names(self) raises -> List[String]:
        """The names in the live directory."""
        return list_names(self.live)

    def in_use(self) -> List[String]:
        """The names of the entries in use."""
        return self.ports.repositories.snapshot().names()

    def mirrored(self, path: String) raises:
        """Makes the file `path` below the host's mirror root, with its directories."""
        put_file(join(self.ports.dirs.mirror, path), "x")
