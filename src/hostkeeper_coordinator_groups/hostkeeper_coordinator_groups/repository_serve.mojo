# =============================================================================
# repository_serve.mojo -- what a read of a repository through the coordinator's route is judged to be, and what the origin gives.
# =============================================================================
#
# The port of the part of crates/hostkeeper-coordinator/src/repository_serve.rs that is not transport (docs/design/
# hostgroups.md, section 6.6): `GET /repositories/<name>/dists/<group>/<rest>` and `GET /repositories/<name>/pool/<group>/<rest>`
# serve a private repository to the hosts of one group, and `GET /repositories/<name>/pkg/<dir>/<version>/<file>` serves a Mac
# the `.pkg` a release names by version from a public repository whose descriptor has a `macos-pkg` format. The route (the
# listeners, the client certificate that names a host, the 403 and 405 answers, the streamed 200, the 404 and 502 answers) is
# step H11's; this module is what the route asks of the registry and the origin once it has a host and a path:
#
# - `Wanted.of` reads a path (a name and a rest that pass their grammar, `dists`, `pool` or `pkg`);
# - `group_of` is the group whose paths a host may read: in group mode the group of its enrollment record, empty for a host in
#   none (it reads nothing); else its certificate's role (`host_group` of repository_push.mojo);
# - `answer_for` answers a path for a host of `group`: `NOT_FOUND` for everything the host may not read (a name that is not a
#   private repository of the registry, a group that is not the host's own or not one of the repository's suites, a rest that
#   fails the grammar, and a `.pkg` the descriptor does not name), the origin's bytes when the read succeeds, `ORIGIN_FAILED`
#   (with the text of the failure, which names the kind and never the credential) for any other status, a failed connection, an
#   answer with no length, an unusable credential file and a coordinator with no origin client.
#
# Differences from the Rust: the origin's 200 is the whole file here (the seam answers bytes); the streamed body is step H11's.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.release import Repository

from hostkeeper_wire import HostId

from hostkeeper_release.descriptor import MacosPkg, check_descriptor
from hostkeeper_release.grammar import check_locator, is_package_version, is_repository_name
from hostkeeper_release.registry import is_private

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.repository_credential import read_credential
from hostkeeper_coordinator_groups.repository_origin import FileError, read_file
from hostkeeper_coordinator_groups.seams import EnrolledHosts, Origin

comptime PREFIX: StaticString = "/repositories/"
"""The path every route of this module is under."""

comptime PKG: StaticString = "pkg"
"""The kind of the path that serves a Mac's `.pkg`."""

comptime MAX_SERVED_BYTES: Int = 1 << 30
"""The most bytes of a file the route reads from an origin."""

comptime READ_SECS: Int = 30
"""The time the origin has to answer a read."""


def host_group(id: HostId, role: String) -> String:
    """The group of the host `id`, whose certificate names `role`: the role. A coordinator that holds host groups judges a
    request by `group_of` instead."""
    return role.copy()


def group_of[
    B: Backend, E: EnrolledHosts
](c: Coordinator[B], enrolled: E, id: HostId, role: String) -> String:
    """The group whose paths the host `id`, whose certificate names `role`, may read: in group mode the group of its enrollment
    record, empty for a host in none (it reads nothing); else its certificate's role (`host_group`). It is the group the host's
    repository set names the suite of."""
    if not c.core.in_group_mode():
        return host_group(id, role)
    try:
        var found = enrolled.enrolled_host(id.as_str())
        if found:
            return found.value().host_group.copy()
    except:
        pass
    return String()


struct Wanted(Copyable, Movable):
    """What a path under `PREFIX` asks for."""

    var name: String
    var kind: String
    """`dists`, `pool` or `pkg` (where `group` is the package's directory and `rest` is `<version>/<file>`)."""
    var group: String
    var rest: String

    def __init__(out self, name: String, kind: String, group: String, rest: String):
        self.name = name.copy()
        self.kind = kind.copy()
        self.group = group.copy()
        self.rest = rest.copy()

    @staticmethod
    def of(path: String) -> Optional[Self]:
        """The ask in `path`, if it is `<name>/<dists|pool|pkg>/<group>/<rest>` with a name and a rest that pass their grammar."""
        if not path.startswith(PREFIX):
            return Optional[Self]()
        var tail = String(path[byte = PREFIX.byte_length() :])
        var parts = List[String]()
        var at = 0
        var bytes = tail.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] == 47 and len(parts) < 3:
                parts.append(String(tail[byte=at:i]))
                at = i + 1
        if len(parts) < 3:
            return Optional[Self]()
        parts.append(String(tail[byte=at:]))
        var kind = parts[1].copy()
        if not is_repository_name(parts[0]) or not (kind == "dists" or kind == "pool" or kind == PKG):
            return Optional[Self]()
        try:
            check_locator(parts[3])
        except:
            return Optional[Self]()
        return Optional[Self](Self(parts[0], parts[1], parts[2], parts[3]))

    def under_uri(self) -> String:
        """The path under the repository's `uri`."""
        return self.kind + "/" + self.group + "/" + self.rest


struct Served(Copyable, Movable):
    """What the route answers for a path."""

    comptime NOT_FOUND: UInt8 = 0
    """404: the path does not exist for the host, or the origin has no such file."""
    comptime FOUND: UInt8 = 1
    """200: `body` is the file."""
    comptime ORIGIN_FAILED: UInt8 = 2
    """502: the origin failed: `why` says how."""

    var kind: UInt8
    var body: List[UInt8]
    var why: String

    def __init__(out self, kind: UInt8, var body: List[UInt8], why: String):
        self.kind = kind
        self.body = body^
        self.why = why.copy()


def macos_format[B: Backend](c: Coordinator[B], name: String) -> Optional[Tuple[MacosPkg, String]]:
    """The macOS format of the public repository `name` and its base URI: none for a name that is not one, a private one, an
    entry put with no descriptor and a descriptor with no `macos-pkg`."""
    var kept = c.core.desired.repositories().get(name)
    if not kept or is_private(kept.value().repository):
        return Optional[Tuple[MacosPkg, String]]()
    try:
        var descriptor = check_descriptor(kept.value().repository.descriptor)
        if not descriptor.macos_pkg:
            return Optional[Tuple[MacosPkg, String]]()
        return Optional[Tuple[MacosPkg, String]](
            (descriptor.macos_pkg.take(), kept.value().repository.base_uri.copy())
        )
    except:
        return Optional[Tuple[MacosPkg, String]]()


def is_package_dir_name(package: String) -> Bool:
    """Whether `package` is 1 to 64 bytes of `[a-z0-9-]`: a package name of the descriptor."""
    var bytes = package.as_bytes()
    if len(bytes) < 1 or len(bytes) > 64:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if not ((b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 45):
            return False
    return True


def is_pkg_of(format: MacosPkg, dir: String, version: String, file: String) -> Bool:
    """Whether `file` is `<package>-<version>-<platform>.pkg` for a platform of `format` and `dir` is the directory `format`
    gives the package."""
    if not file.endswith(".pkg"):
        return False
    var stem = String(file[byte = : file.byte_length() - 4])
    for i in range(len(format.platforms)):
        var platform = format.platforms[i].copy()
        if not stem.endswith(platform):
            continue
        var rest = String(stem[byte = : stem.byte_length() - platform.byte_length()])
        var middle = "-" + version + "-"
        if not rest.endswith(middle):
            continue
        var package = String(rest[byte = : rest.byte_length() - middle.byte_length()])
        if is_package_dir_name(package) and format.dir(package) == dir:
            return True
    return False


def _failed(why: String) -> Served:
    return Served(Served.ORIGIN_FAILED, List[UInt8](), why)


def _origin_read[
    O: Origin
](mut origin: O, uri: String, under: String, authorization: Optional[String], name: String) -> Served:
    try:
        var body = read_file(origin, uri, under, authorization, MAX_SERVED_BYTES, READ_SECS)
        return Served(Served.FOUND, body^, String())
    except why:
        if why.kind == FileError.NOT_FOUND:
            return Served(Served.NOT_FOUND, List[UInt8](), String())
        warn["the origin of a repository failed", "hostkeeper_coordinator_groups.repository_serve"](
            Field("repository", ArgStr(name.copy())), Field("path", ArgStr(under.copy())), Field("why", ArgStr(String(why)))
        )
        return _failed(String(why))


def answer_for[
    B: Backend, O: Origin
](c: Coordinator[B], mut origin: O, id: HostId, group: String, path: String) -> Served:
    """The answer for the host `id`, whose group is `group` (`group_of`), asking for `path`."""
    var wanted = Wanted.of(path)
    if not wanted:
        return Served(Served.NOT_FOUND, List[UInt8](), String())
    ref ask = wanted.value()
    if ask.kind == PKG:
        return _pkg(c, origin, ask)
    var kept = c.core.desired.repositories().get(ask.name)
    var held = False
    var uri = String()
    var credential_file = String()
    if kept:
        ref entry = kept.value().repository
        if is_private(entry) and ask.group == group and group in entry.suites:
            held = True
            uri = entry.uri.copy()
            credential_file = entry.credential_file.copy()
    if not held:
        warn[
            "refused a read of a repository: it is not a private repository of the host's group",
            "hostkeeper_coordinator_groups.repository_serve",
        ](Field("node_id", ArgStr(id.as_str())), Field("path", ArgStr(path.copy())))
        return Served(Served.NOT_FOUND, List[UInt8](), String())
    var line: String
    try:
        line = read_credential(credential_file)
    except why:
        warn["the origin of a private repository failed", "hostkeeper_coordinator_groups.repository_serve"](
            Field("repository", ArgStr(ask.name.copy())),
            Field("path", ArgStr(ask.under_uri())),
            Field("why", ArgStr(String(why))),
        )
        return _failed(String(why))
    return _origin_read(origin, uri, ask.under_uri(), Optional[String](line^), ask.name)


def _pkg[B: Backend, O: Origin](c: Coordinator[B], mut origin: O, ask: Wanted) -> Served:
    var split = -1
    var rest = ask.rest.as_bytes()
    for i in range(len(rest)):
        if rest[i] == 47:
            split = i
            break
    if split < 0:
        return Served(Served.NOT_FOUND, List[UInt8](), String())
    var version = String(ask.rest[byte=:split])
    var file = String(ask.rest[byte = split + 1 :])
    var found = macos_format(c, ask.name)
    if not found:
        return Served(Served.NOT_FOUND, List[UInt8](), String())
    ref format = found.value()[0]
    if "/" in file or not is_package_version(version) or not is_pkg_of(format, ask.group, version, file):
        return Served(Served.NOT_FOUND, List[UInt8](), String())
    var under = format.path + "/" + ask.group + "/" + version + "/" + file
    return _origin_read(origin, found.value()[1], under, Optional[String](), ask.name)
