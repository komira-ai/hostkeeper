# =============================================================================
# test_repository_serve.mojo -- what the route that serves a repository to a host asks of the registry and the origin.
# =============================================================================
#
# Tests of crates/hostkeeper-coordinator/src/repository_serve.rs at the function level (`answer_for`, `group_of`, `Wanted.of`,
# `is_pkg_of`), in the cases of crates/hostkeeper-coordinator/src/grpc/tests/repository_serve.rs that are not transport:
# a_host_is_served_its_groups_files_with_the_credential, a_rotated_credential_is_sent_without_a_restart,
# what_a_host_may_not_read_is_a_404_and_a_warning, a_path_that_leaves_the_grammar_is_a_404_the_origin_never_sees,
# the_origins_404_is_the_hosts_404, an_origin_that_fails_is_a_502_and_a_logged_kind,
# an_unusable_credential_or_no_origin_client_is_a_502,
# a_host_that_changes_group_is_served_the_new_groups_paths_only, a_group_the_repository_does_not_list_is_not_served,
# in_group_mode_a_host_is_served_the_group_its_record_holds, a_host_is_served_a_pkg_of_a_public_repository,
# the_origins_failures_and_the_callers_are_judged_as_the_other_routes (its origin statuses; its callers are the route's, below)
# and what_is_outside_the_layout_is_a_404.
#
# Not ported (the route and its transport are step H11's, and its tests with it): the same file's only_an_admitted_host_may_get,
# a_denied_host_is_refused_denied and the 403 and 405 answers, the streamed body and its Content-Length, the HTTP status and the
# `error` body of each answer, the warning line the route logs (no log capture), and crates/hostkeeper-coordinator/src/
# repository_listen_tests.rs (mutual TLS over the listener).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat

from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.repository_origin import NoOrigin
from hostkeeper_coordinator_groups.repository_serve import (
    PREFIX,
    Served,
    Wanted,
    answer_for,
    group_of,
    is_pkg_of,
    macos_format,
)
from hostkeeper_coordinator_fleet.testing_releases import repository
from hostkeeper_coordinator_groups.seams import ReadError
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_host_groups import World, packages_of
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_repositories import (
    FakeOrigin,
    SECRET,
    credential_in,
    fingerprint,
    names_of,
    private,
    put,
    rig_on,
    seeded_fake,
)

comptime URI: StaticString = "https://origin.example.com/apt"
comptime POOL: StaticString = "/repositories/priv/pool/daemon/main/w/web_1.deb"


def apt_only_descriptor_bytes(print: String) -> List[UInt8]:
    return _bytes(
        String('{"version":1,"name":"plain","channels":["stable"],"key":{"keyring":"k.gpg","fingerprints":["')
        + print
        + '"]},"formats":{"apt":{"path":"apt","components":["main"]}}}'
    )


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


struct Serving(Movable):
    """A rig, the origin it reads, and the path of the credential file."""

    var rig: GroupsRig
    var origin: FakeOrigin
    var file: String

    def __init__(out self, var rig: GroupsRig, var origin: FakeOrigin, var file: String):
        self.rig = rig^
        self.origin = origin^
        self.file = file^


def _serving(mut scratch: Scratch) raises -> Serving:
    """A rig whose registry holds the private repository `priv` for the groups `daemon` and `storage`, an origin that serves one
    pool file of the group `daemon`, and the credential file."""
    var rig = rig_on(seeded_fake())
    var file = credential_in(scratch, "credential", String(SECRET) + "\n")
    var entry = private("priv", URI, names_of("daemon", "storage"), 1, file)
    _ = put(rig, entry^)
    var origin = FakeOrigin()
    origin.serve("/apt/pool/daemon/main/w/web_1.deb", _bytes("package bytes"))
    return Serving(rig^, origin^, file^)


def _answer(rig: GroupsRig, mut origin: FakeOrigin, group: String, path: String) raises -> Served:
    return answer_for(rig.c, origin, HostId.parse("d1"), group, path)


# Proves: a host of the group `daemon` is answered its group's pool file with the origin's exact bytes, read with the credential's
# line as `Authorization` from the repository's `uri`; the credential file is read again at every request (a line written after the
# first is sent next); and the same host asking for another group's path is a path that does not exist, the origin not asked.
# Catches: a credential read once and kept, a file served from another group's path, a read with no credential.
def test_a_host_is_served_its_groups_files_with_the_credential() raises:
    var scratch = Scratch()
    var made = _serving(scratch)
    ref rig = made.rig
    ref origin = made.origin
    var answer = _answer(rig, origin, "daemon", String(POOL))
    assert_equal(answer.kind, Served.FOUND)
    assert_true(answer.body == _bytes("package bytes"))
    assert_equal(origin.heard[0], "origin.example.com/apt/pool/daemon/main/w/web_1.deb")
    assert_equal(origin.credentials[0].value(), String(SECRET))
    _ = scratch.write("credential", "Bearer rotated\n")
    var again = _answer(rig, origin, "daemon", String(POOL))
    assert_equal(again.kind, Served.FOUND)
    assert_equal(origin.credentials[1].value(), "Bearer rotated")
    var other = _answer(rig, origin, "daemon", "/repositories/priv/pool/storage/main/w/web_1.deb")
    assert_equal(other.kind, Served.NOT_FOUND)
    assert_equal(len(origin.heard), 2)
    scratch.finish()


# Proves: what a host may not read is a path that does not exist and the origin is not asked: another group's path, a repository
# that is public, one the registry does not hold, and a group the repository does not list (`frontend`); a host that changes group
# is served the new group's paths only.
# Catches: a private repository served to a host that is not in its group, or to a path the host's group does not name.
def test_what_a_host_may_not_read_is_not_found_and_the_origin_is_not_asked() raises:
    var scratch = Scratch()
    var made = _serving(scratch)
    ref rig = made.rig
    ref origin = made.origin
    for path in names_of(
        "/repositories/priv/pool/storage/main/w/web_1.deb",
        "/repositories/komira/pool/daemon/main/w/web_1.deb",
        "/repositories/absent/pool/daemon/main/w/web_1.deb",
    ):
        assert_equal(_answer(rig, origin, "daemon", path).kind, Served.NOT_FOUND)
    assert_equal(_answer(rig, origin, "frontend", "/repositories/priv/pool/frontend/main/w/web_1.deb").kind, Served.NOT_FOUND)
    assert_equal(len(origin.heard), 0)
    assert_equal(_answer(rig, origin, "storage", "/repositories/priv/pool/daemon/main/w/web_1.deb").kind, Served.NOT_FOUND)
    assert_equal(len(origin.heard), 0)
    scratch.finish()


# Proves: a path that breaks the locator grammar (`..`, `.`, an empty segment, a `%`, more than 1024 bytes), a name that is no
# repository name, a kind that is neither `dists`, `pool` nor `pkg`, and a path with fewer parts than the route has is a path that
# does not exist, and the origin never sees it.
# Catches: a path that leaves the repository's directory read from the origin with the credential.
def test_a_path_that_leaves_the_grammar_is_not_found_and_the_origin_never_sees_it() raises:
    var scratch = Scratch()
    var made = _serving(scratch)
    ref rig = made.rig
    ref origin = made.origin
    var paths = names_of(
        "/repositories/priv/pool/daemon/main/../x",
        "/repositories/priv/pool/daemon/./x",
        "/repositories/priv/pool/daemon/main//x",
        "/repositories/priv/pool/daemon/main/%2e%2e/x",
        "/repositories/priv/pool/daemon/" + "a" * 1025,
        "/repositories/Bad Name/pool/daemon/main/x",
        "/repositories/priv/other/daemon/main/x",
        "/repositories/priv/pool/daemon",
        "/repositories/priv",
        "/other/priv/pool/daemon/main/x",
    )
    for i in range(len(paths)):
        assert_equal(_answer(rig, origin, "daemon", paths[i]).kind, Served.NOT_FOUND)
    assert_equal(len(origin.heard), 0)
    assert_false(Bool(Wanted.of("/repositories/priv/pool/daemon")))
    var wanted = Wanted.of(String(POOL)).value().copy()
    assert_equal(wanted.name, "priv")
    assert_equal(wanted.kind, "pool")
    assert_equal(wanted.group, "daemon")
    assert_equal(wanted.rest, "main/w/web_1.deb")
    assert_equal(wanted.under_uri(), "pool/daemon/main/w/web_1.deb")
    assert_true(String(POOL).startswith(PREFIX))
    scratch.finish()


# Proves: the origin's 404 is the host's not found; any other status, a redirect, a connection that fails, an answer with no length,
# a credential file that cannot be used (gone, readable by others) and a coordinator with no origin client are an origin failure,
# whose text names the kind and carries no byte of the credential.
# Catches: a failure answered as a file, a credential in the text of a failure, or a failure answered as not found.
def test_the_origins_failures_are_judged_as_the_route_judges_them() raises:
    var scratch = Scratch()
    var made = _serving(scratch)
    ref rig = made.rig
    var target = String("/apt/pool/daemon/main/w/web_1.deb")
    var origin = FakeOrigin()
    origin.answer_status(target, 404)
    assert_equal(_answer(rig, origin, "daemon", String(POOL)).kind, Served.NOT_FOUND)
    for which in range(5):
        var failing = FakeOrigin()
        if which == 0:
            failing.answer_status(target, 500)
        elif which == 1:
            failing.answer_status(target, 302)
        elif which == 2:
            failing.fail_with(target, ReadError(ReadError.CONNECT))
        elif which == 3:
            failing.fail_with(target, ReadError(ReadError.NO_LENGTH))
        else:
            failing.fail_with(target, ReadError(ReadError.TIMED_OUT))
        var answer = _answer(rig, failing, "daemon", String(POOL))
        assert_equal(answer.kind, Served.ORIGIN_FAILED)
        assert_false("s3cret" in answer.why)
    var texts = names_of("the origin answered 500", "the origin answered 302", "the connection failed", "the origin gave no Content-Length", "the connection timed out")
    for which in range(5):
        var failing = FakeOrigin()
        if which == 0:
            failing.answer_status(target, 500)
        elif which == 1:
            failing.answer_status(target, 302)
        elif which == 2:
            failing.fail_with(target, ReadError(ReadError.CONNECT))
        elif which == 3:
            failing.fail_with(target, ReadError(ReadError.NO_LENGTH))
        else:
            failing.fail_with(target, ReadError(ReadError.TIMED_OUT))
        assert_equal(_answer(rig, failing, "daemon", String(POOL)).why, texts[which])
    # An unusable credential file: the origin is not asked.
    var unread = FakeOrigin()
    unread.serve("/apt/pool/daemon/main/w/web_1.deb", _bytes("x"))
    var credential = made.file.copy()
    fchmodat(at_cwd(), credential, 0o644)
    assert_equal(_answer(rig, unread, "daemon", String(POOL)).kind, Served.ORIGIN_FAILED)
    assert_equal(len(unread.heard), 0)
    scratch.delete("credential")
    assert_equal(_answer(rig, unread, "daemon", String(POOL)).kind, Served.ORIGIN_FAILED)
    assert_equal(len(unread.heard), 0)
    # A coordinator with no origin client (the credential file is usable again, so that its answer is the one asked for).
    _ = credential_in(scratch, "credential", String(SECRET) + "\n")
    var none = NoOrigin()
    var answer = answer_for(rig.c, none, HostId.parse("d1"), "daemon", String(POOL))
    assert_equal(answer.kind, Served.ORIGIN_FAILED)
    assert_equal(answer.why, "the coordinator has no origin client")
    scratch.finish()


# Proves: the group a host is served is its certificate's role when the store holds no host group, and the group of its enrollment
# record once it holds one (empty for a host in none: it is served nothing); a host that changes role is served the new group's
# paths only.
# Catches: a host served the paths of its certificate's role after the lab moved to host groups.
def test_the_group_of_a_host_is_its_role_or_the_group_its_record_holds() raises:
    var world = World()
    world.enrolled.enroll("m1", "storage", "alpha")
    world.enrolled.enroll("m2", "storage", "")
    var m1 = HostId.parse("m1")
    var m2 = HostId.parse("m2")
    assert_equal(group_of(world.rig.c, world.enrolled, m1, "daemon"), "daemon")
    assert_equal(group_of(world.rig.c, world.enrolled, m1, "storage"), "storage")
    _ = world.put("alpha", packages_of("hostkeeper"))
    assert_equal(group_of(world.rig.c, world.enrolled, m1, "daemon"), "alpha")
    assert_equal(group_of(world.rig.c, world.enrolled, m2, "daemon"), "")
    assert_equal(group_of(world.rig.c, world.enrolled, HostId.parse("m3"), "daemon"), "")


# Proves: a host is served a `.pkg` of a public repository with a macOS format: the bytes under `<path>/<dir>/<version>/<file>` of
# the base URL, with no credential, for a file that is `<package>-<version>-<platform>.pkg` of a platform of the format in the
# directory the descriptor gives the package; and what is outside the layout (a file of another version or platform, a directory
# the package does not have, a nested file, a version that is no version, a repository with no macOS format or a private one) is a
# path that does not exist and the origin is not asked.
# Catches: a `.pkg` served from a directory the descriptor does not name, or one read with a credential.
def test_a_host_is_served_a_pkg_of_a_public_repository_and_nothing_outside_the_layout() raises:
    var rig = rig_on(seeded_fake())
    var origin = FakeOrigin()
    origin.serve("/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg", _bytes("pkg bytes"))
    origin.serve("/pkg/hostkeeper/1.2.3/hello-1.2.3-macos-arm64.pkg", _bytes("hello bytes"))
    var good = _answer(rig, origin, "daemon", "/repositories/komira/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg")
    assert_equal(good.kind, Served.FOUND)
    assert_true(good.body == _bytes("pkg bytes"))
    assert_equal(origin.heard[0], "packages.example.com/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg")
    assert_false(origin.sent_any_credential())
    # `hello`'s installer is in `hostkeeper`'s directory.
    assert_equal(
        _answer(rig, origin, "daemon", "/repositories/komira/pkg/hostkeeper/1.2.3/hello-1.2.3-macos-arm64.pkg").kind,
        Served.FOUND,
    )
    var asked = len(origin.heard)
    var outside = names_of(
        "/repositories/komira/pkg/hostkeeper/1.2.3/hostkeeper-1.2.4-macos-arm64.pkg",
        "/repositories/komira/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-x86.pkg",
        "/repositories/komira/pkg/hello/1.2.3/hello-1.2.3-macos-arm64.pkg",
        "/repositories/komira/pkg/hostkeeper/1.2.3/x/hostkeeper-1.2.3-macos-arm64.pkg",
        "/repositories/komira/pkg/hostkeeper/latest/hostkeeper-latest-macos-arm64.pkg",
        "/repositories/komira/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.deb",
        "/repositories/komira/pkg/hostkeeper/1.2.3",
        "/repositories/absent/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg",
    )
    for i in range(len(outside)):
        assert_equal(_answer(rig, origin, "daemon", outside[i]).kind, Served.NOT_FOUND)
    assert_equal(len(origin.heard), asked)
    # An origin that fails is an origin failure; its 404 is not found.
    var failing = FakeOrigin()
    failing.answer_status("/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg", 500)
    var path = "/repositories/komira/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg"
    assert_equal(_answer(rig, failing, "daemon", path).kind, Served.ORIGIN_FAILED)
    var empty = FakeOrigin()
    assert_equal(_answer(rig, empty, "daemon", path).kind, Served.NOT_FOUND)
    # A repository with no descriptor, and one whose descriptor has no macOS format, have no `.pkg` to serve.
    var plain = repository("plain", "https://plain.example.com/apt", names_of("stable"), 4)
    _ = put(rig, plain.copy())
    assert_false(Bool(macos_format(rig.c, "plain")))
    plain.base_uri = "https://plain.example.com"
    plain.descriptor = apt_only_descriptor_bytes(fingerprint(plain.keyring))
    _ = put(rig, plain^)
    assert_false(Bool(macos_format(rig.c, "plain")))
    assert_true(Bool(macos_format(rig.c, "komira")))
    assert_false(Bool(macos_format(rig.c, "absent")))
    var format = macos_format(rig.c, "komira").value()[0].copy()
    assert_true(is_pkg_of(format, "hostkeeper", "1.0", "hello-1.0-macos-arm64.pkg"))
    assert_false(is_pkg_of(format, "hostkeeper", "1.0", "Hello-1.0-macos-arm64.pkg"))
    assert_false(is_pkg_of(format, "hostkeeper", "1.0", "-1.0-macos-arm64.pkg"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
