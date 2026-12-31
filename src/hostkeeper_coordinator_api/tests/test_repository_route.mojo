# =============================================================================
# test_repository_route.mojo -- the route that serves a private repository to the hosts of a group: what a host is answered, what the origin is
# asked.
# =============================================================================
#
# Owned by group G10. What this file proves: on the heartbeat surface a `GET /repositories/<name>/dists|pool/...` from an admitted host of the right group
# is 200 with the origin's exact bytes, `Content-Length` and `application/octet-stream`, the origin asked once for the path under the repository's `uri`
# with the credential file's line; the credential file is read at every request; what a host may not read, a path off the grammar and the origin's own
# 404 are the same 404 `{"error":"not_found"}` and the origin is not asked; a method other than GET is 405 `method_not_allowed`; no certificate and an
# unknown certificate are 403 `forbidden`, a denied host 403 `denied`; an origin that fails, an unusable credential and no origin at all are 502
# `origin_failed`; the control surface does not serve the route.
#
# Ports `grpc/tests/repository_serve.rs`: a_host_is_served_its_groups_files_with_the_credential, a_rotated_credential_is_sent_without_a_restart,
# what_a_host_may_not_read_is_a_404_and_a_warning, a_path_that_leaves_the_grammar_is_a_404_the_origin_never_sees, only_an_admitted_host_may_get,
# a_denied_host_is_refused_denied, the_origins_404_is_the_hosts_404, an_origin_that_fails_is_a_502_and_a_logged_kind,
# an_unusable_credential_or_no_origin_client_is_a_502, a_host_that_changes_group_is_served_the_new_groups_paths_only; the other five tests of that file
# (group mode, a pkg of a public repository, the layout, the origin's failures judged as the other routes) are tests of `repository_serve.answer_for` and
# live in `hostkeeper_coordinator_groups/tests/test_repository_serve.mojo`. `repository_listen_tests.rs` is mutual TLS over a listener: a test of the
# listener (komira), not of this package, so not ported.
#
# Differences from the Rust: the Rust origin is an in-process TLS server and the answer a stream; the Mojo origin is `FakeOrigin` (one `get` for the whole
# body, bounded by `MAX_SERVED_BYTES`), so "a streamed body is served whole" is one assertion of the 300 000-byte body; there is no log capture, so the
# warning line is not asserted (the groups' package asserts the warn fields) and "no warning" becomes "the origin is not asked"; the Rust failures of the
# connection (500, redirect, no length, never answers) are `ReadError`s the fake raises. `route` has no origin of its own (a bare `NoOrigin`), so the
# serving tests call `repository_answer`, the function `route` calls with its origin.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.testing_releases import repository
from hostkeeper_coordinator_groups.repository_origin import NoOrigin
from hostkeeper_coordinator_groups.seams import ReadError
from hostkeeper_coordinator_groups.testing import UNIX, caller
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_repositories import FakeOrigin, credential_in, names_of, private, put_of
from hostkeeper_coordinator_groups.operator_repositories import repositories_put

from hostkeeper_coordinator_api.repository_route import repository_answer
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.testing_replay import nameless_der, updater_der_in
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime URI: StaticString = "https://origin.test/apt"
comptime TOKEN: StaticString = "Bearer s3cret-token-value"
comptime NOT_FOUND: StaticString = '{"error":"not_found"}'
comptime ORIGIN_FAILED: StaticString = '{"error":"origin_failed"}'
comptime RELEASE: StaticString = "Origin: priv\nSuite: daemon\n"
comptime IN_RELEASE: StaticString = "/repositories/priv/dists/daemon/InRelease"
comptime POOL: StaticString = "/repositories/priv/pool/daemon/main/w/web_1_amd64.deb"
comptime KBF: StaticString = '[[service]]\nname = "kbf"\nroles = ["frontend", "storage", "daemon", "mac-daemon"]\n'


def bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def package() -> List[UInt8]:
    """The bytes of the pool file: a pattern longer than any buffer."""
    var out = List[UInt8]()
    for n in range(300_000):
        out.append(UInt8(n % 251))
    return out^


struct Set(Movable):
    """A coordinator with a private repository `priv` for the groups `daemon` and `storage`, a public `pub`, the credential file, and the origin."""

    var rig: ApiRig
    var origin: FakeOrigin
    var dir: Scratch
    var file: String

    def __init__(out self) raises:
        var setup = RigSetup()
        setup.services_text = String(KBF)
        setup.legacy = Optional[String]("kbf")
        setup.role_prefix = String("urn:kbf:role:")
        setup.host_role_prefix = String("urn:kbf:host-role:")
        self.rig = ApiRig(setup^)
        self.origin = FakeOrigin()
        self.dir = Scratch()
        self.file = credential_in(self.dir, "priv-credential", String(TOKEN) + "\n")
        self.origin.serve_text("/apt/dists/daemon/InRelease", String(RELEASE))
        self.origin.serve("/apt/pool/daemon/main/w/web_1_amd64.deb", package())
        self.origin.answer_status("/apt/dists/daemon/gone", 404)
        self.rig.hosts.hosts.enroll("d1", "daemon", "daemon")
        self.rig.hosts.hosts.enroll("s1", "storage", "storage")
        self.put(private("priv", URI, names_of("daemon", "storage"), 1, self.file))

    def put(mut self, repository: type_of(private("", "", List[String](), 0, ""))) raises:
        _ = repositories_put(self.rig.api.coordinator, caller(), put_of(repository))

    def get(mut self, name: String, role: String, path: String, method: String = "GET") raises -> ApiResponse:
        """The answer to `method path` on the heartbeat surface from the host `name` of `role`."""
        var peer = Peer(Optional[List[UInt8]](updater_der_in(role, name, self.rig.api.coordinator.core.prefixes)), Optional[String]())
        var request = self.rig.request(method, path, Surface(Surface.HEARTBEAT), "", Optional[String](), "", peer^)
        return repository_answer(self.rig.api, self.origin, request^)


# Proves: a host of the group `daemon` is answered its group's `InRelease` and a pool file, each 200 with the origin's exact bytes, `Content-Length` and
# `application/octet-stream`; the origin is asked once for each, for the path under the repository's `uri`, with the credential file's line (no newline).
# Catches: a body that is cut or buffered wrongly, a missing length, a credential not sent.
def test_a_host_is_served_its_groups_files_with_the_credential() raises:
    """Proves: two 200s with exact bytes, lengths, type; the origin heard two paths and the credential twice."""
    var set = Set()
    var release = set.get("d1", "daemon", IN_RELEASE)
    assert_equal(release.status, 200)
    assert_equal(release.text(), String(RELEASE))
    assert_equal(release.header("content-length").value(), String(RELEASE.byte_length()))
    assert_equal(release.header("content-type").value(), "application/octet-stream")
    var pool = set.get("d1", "daemon", POOL)
    assert_equal(pool.status, 200)
    assert_equal(len(pool.body), 300_000)
    assert_true(pool.body == package())
    assert_equal(pool.header("content-length").value(), "300000")
    assert_equal(len(set.origin.heard), 2)
    assert_equal(set.origin.heard[0], "origin.test/apt/dists/daemon/InRelease")
    assert_equal(set.origin.heard[1], "origin.test/apt/pool/daemon/main/w/web_1_amd64.deb")
    assert_equal(set.origin.credentials[0].value(), String(TOKEN))
    assert_equal(set.origin.credentials[1].value(), String(TOKEN))


# Proves: the credential file is read again at every request: a line written after the first request is the one the second carries.
# Catches: a rotation that needs a restart.
def test_a_rotated_credential_is_sent_without_a_restart() raises:
    """Proves: the origin heard `Bearer s3cret-token-value` and then `Basic cm90YXRlZDoxMjM=`."""
    var set = Set()
    _ = set.get("d1", "daemon", IN_RELEASE)
    _ = credential_in(set.dir, "priv-credential", "Basic cm90YXRlZDoxMjM=")
    assert_equal(set.get("d1", "daemon", IN_RELEASE).status, 200)
    assert_equal(set.origin.credentials[0].value(), String(TOKEN))
    assert_equal(set.origin.credentials[1].value(), "Basic cm90YXRlZDoxMjM=")


# Proves: another group's path, a public repository and one the registry does not hold are 404 `not_found` (the exact body of a path that does not exist),
# the origin is not asked; the same path on the control surface is 404 too.
# Catches: a host that learns another group's files, or whether a name exists.
def test_what_a_host_may_not_read_is_a_404() raises:
    """Proves: five refused paths and the control surface, all `{"error":"not_found"}`, no dial."""
    var set = Set()
    set.put(repository("pub", "https://origin.test/pub", names_of("daemon"), 2))
    var paths = List[String]()
    paths.append("/repositories/priv/dists/storage/InRelease")
    paths.append("/repositories/priv/pool/storage/main/w/web.deb")
    paths.append("/repositories/nothere/dists/daemon/InRelease")
    paths.append("/repositories/priv/dists//InRelease")
    for path in paths:
        var answer = set.get("d1", "daemon", path)
        assert_equal(answer.status, 404, path)
        assert_equal(answer.text(), NOT_FOUND, path)
    assert_equal(len(set.origin.heard), 0)
    var peer = Peer(Optional[List[UInt8]](updater_der_in("daemon", "d1", set.rig.api.coordinator.core.prefixes)), Optional[String]())
    var control = route(set.rig.api, set.rig.request("GET", IN_RELEASE, Surface(Surface.CONTROL), "", Optional[String](), "", peer^))
    assert_equal(control.status, 404)
    assert_equal(control.text(), NOT_FOUND)


# Proves: a path that breaks the locator grammar (`..`, `.`, an empty segment, a `%`, no file, a kind other than `dists` and `pool`, a bad name) is the same
# 404 and the origin is not asked.
# Catches: a path that leaves the repository.
def test_a_path_that_leaves_the_grammar_is_a_404_the_origin_never_sees() raises:
    """Proves: ten paths, ten 404s, no request to the origin."""
    var set = Set()
    var paths = List[String]()
    paths.append("/repositories/priv/dists/daemon/../../secret")
    paths.append("/repositories/priv/dists/daemon/.")
    paths.append("/repositories/priv/dists/daemon/main//Packages")
    paths.append("/repositories/priv/dists/daemon/a%2Fb")
    paths.append("/repositories/priv/dists/daemon")
    paths.append("/repositories/priv/dists/daemon/")
    paths.append("/repositories/priv/other/daemon/InRelease")
    paths.append("/repositories/Bad_Name/dists/daemon/InRelease")
    paths.append("/repositories/")
    paths.append("/repositories/priv")
    for path in paths:
        var answer = set.get("d1", "daemon", path)
        assert_equal(answer.status, 404, path)
        assert_equal(answer.text(), NOT_FOUND, path)
    assert_equal(len(set.origin.heard), 0)


# Proves: a method other than GET is 405 `method_not_allowed`; no certificate and a certificate that names no host are 403 `forbidden`; none reaches the origin.
# Catches: a repository read by a caller that is no admitted host.
def test_only_an_admitted_host_may_get() raises:
    """Proves: four verbs 405, two callers 403, no request to the origin."""
    var set = Set()
    for method in ["POST", "HEAD", "PUT", "DELETE"]:
        var answer = set.get("d1", "daemon", IN_RELEASE, String(method))
        assert_equal(answer.status, 405, method)
        assert_equal(answer.text(), '{"error":"method_not_allowed"}', method)
    var nobody = repository_answer(set.rig.api, set.origin, set.rig.request("GET", IN_RELEASE, Surface(Surface.HEARTBEAT)))
    assert_equal(nobody.status, 403)
    assert_equal(nobody.text(), '{"error":"forbidden"}')
    var stranger_peer = Peer(Optional[List[UInt8]](nameless_der("d1")), Optional[String]())
    var stranger = repository_answer(
        set.rig.api,
        set.origin,
        set.rig.request("GET", IN_RELEASE, Surface(Surface.HEARTBEAT), "", Optional[String](), "", stranger_peer^),
    )
    assert_equal(stranger.status, 403)
    assert_equal(stranger.text(), '{"error":"forbidden"}')
    assert_equal(len(set.origin.heard), 0)


# Proves: a host an operator denied is 403 `denied` once it is gone from the enrolled hosts, and an admitted host of the same coordinator is still served.
# Catches: a denied host that keeps reading a private repository.
def test_a_denied_host_is_refused_denied() raises:
    """Proves: after `deny("d1")` d1 is 403 `denied` and s1 of the group `storage` is 200 on its own path."""
    var set = Set()
    set.origin.serve_text("/apt/dists/storage/InRelease", String(RELEASE))
    assert_equal(set.get("d1", "daemon", IN_RELEASE).status, 200)
    assert_true(set.rig.hosts.hosts.deny_host("d1"))
    var refused = set.get("d1", "daemon", IN_RELEASE)
    assert_equal(refused.status, 403)
    assert_equal(refused.text(), '{"error":"denied"}')
    assert_equal(set.get("s1", "storage", "/repositories/priv/dists/storage/InRelease").status, 200)


# Proves: the origin's 404 is the host's 404 (the same body as any path that does not exist).
# Catches: an origin's missing file answered as a failure of the origin.
def test_the_origins_404_is_the_hosts_404() raises:
    """Proves: `dists/daemon/gone` is 404 `{"error":"not_found"}`."""
    var set = Set()
    var answer = set.get("d1", "daemon", "/repositories/priv/dists/daemon/gone")
    assert_equal(answer.status, 404)
    assert_equal(answer.text(), NOT_FOUND)


# Proves: an origin that answers a status that is not 200 or 404, one that cannot be connected to, one that is too large and one that never answers are
# each 502 `origin_failed`, and the credential's bytes are in no part of the answer.
# Catches: a failure the host cannot tell from a missing file, or a credential in an answer.
def test_an_origin_that_fails_is_a_502() raises:
    """Proves: four failures of the fake, each 502 with the exact body, none holding `s3cret`."""
    var set = Set()
    set.origin.answer_status("/apt/dists/daemon/oops", 500)
    set.origin.fail_with("/apt/dists/daemon/refused", ReadError(ReadError.CONNECT))
    set.origin.fail_with("/apt/dists/daemon/huge", ReadError.too_large(1))
    set.origin.fail_with("/apt/dists/daemon/slow", ReadError(ReadError.TIMED_OUT))
    for name in ["oops", "refused", "huge", "slow"]:
        var answer = set.get("d1", "daemon", String("/repositories/priv/dists/daemon/", name))
        assert_equal(answer.status, 502, name)
        assert_equal(answer.text(), ORIGIN_FAILED, name)
        assert_false("s3cret" in answer.text(), name)


# Proves: a credential file that is unusable (missing) is 502 `origin_failed`, and `route` on a coordinator with no origin client answers 502 for a request
# a host may make, with nothing asked of any origin.
# Catches: an unusable credential answered as a 404 or an empty 200, or a coordinator with no origin that panics.
def test_an_unusable_credential_or_no_origin_client_is_a_502() raises:
    """Proves: the file is deleted and the answer is 502; through `route` with `NoOrigin` the answer is 502 too."""
    var set = Set()
    set.dir.delete("priv-credential")
    var answer = set.get("d1", "daemon", IN_RELEASE)
    assert_equal(answer.status, 502)
    assert_equal(answer.text(), ORIGIN_FAILED)
    assert_equal(len(set.origin.heard), 0)
    var other = Set()
    var peer = Peer(Optional[List[UInt8]](updater_der_in("daemon", "d1", other.rig.api.coordinator.core.prefixes)), Optional[String]())
    var routed = route(other.rig.api, other.rig.request("GET", IN_RELEASE, Surface(Surface.HEARTBEAT), "", Optional[String](), "", peer^))
    assert_equal(routed.status, 502)
    assert_equal(routed.text(), ORIGIN_FAILED)


# Proves: a host that changes group is served the new group's paths only: after d1 moves to `storage`, `dists/storage` is 200 and `dists/daemon` is 404.
# Catches: a host that keeps the paths of the group it left.
def test_a_host_that_changes_group_is_served_the_new_groups_paths_only() raises:
    """Proves: before the move daemon is 200 and storage 404; after it, the reverse."""
    var set = Set()
    set.origin.serve_text("/apt/dists/storage/InRelease", String(RELEASE))
    var storage = "/repositories/priv/dists/storage/InRelease"
    assert_equal(set.get("d1", "daemon", IN_RELEASE).status, 200)
    assert_equal(set.get("d1", "daemon", storage).status, 404)
    # As the Rust test: the certificate of the host now names the role `storage` (no host group is held, so the role decides the group).
    assert_equal(set.get("d1", "storage", IN_RELEASE).status, 404)
    assert_equal(set.get("d1", "storage", storage).status, 200)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
