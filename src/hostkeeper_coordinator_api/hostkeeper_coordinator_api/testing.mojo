# =============================================================================
# testing.mojo -- the rig the tests of this package share: an `Api` on the fake store and the manual clock.
# =============================================================================
#
# The api's counterpart of `hostkeeper_coordinator_groups.testing`: a `TestApi` (an `Api` over the fake backend, the groups'
# `FakeEnrolled` as the enrollment, the oidc package's `FakeKeys`, `SpentInMemory` and `SettableClock` as the CI verifier's parts)
# whose coordinator is the groups' (`_started` of hostkeeper_coordinator_groups.testing: the fleet's `Core` over one `Fake`, the
# layout store over the same fake, the manual clock reading 1000 when it starts, the wall clock `UNIX + 1000`), and the requests a
# test makes of it. It is a public module, since a test file cannot import a sibling test file. It does not depend on the testkit
# (a test that mints CI's tokens imports `hostkeeper_testkit.oidc_issuer` itself and passes the allow-list and the keys in a
# `RigSetup`).
#
# The coordinator's clock and the CI verifier's are two: `at(secs)` moves the first (and the wall clock of the stores with it),
# `ci_clock.set(unix)` moves the second, as a test of a token's expiry needs. The coordinator's own clock only moves forward; the wall
# clock (`rig.unix`, read by `Api.unix_now()`: sessions, the limiter, the accounts' stamps) moves both ways, `rig.unix.set(unix)`.
#
# Two rigs: `ApiRig` (an `Api` over `FakeEnrolling`, the groups' fake enrollment) for the tests of the routes, and `BareRig` (an `Api` over
# `NoEnrolling`: no enrollment at all) for the frozen routes, whose Rust rig builds a coordinator with no enrollment, so that a farm-CA
# updater's certificate is identified from its SAN prefixes alone and every heartbeat is admitted.
# =============================================================================

from std.builtin.swap import swap
from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_decide.services import Services
from hostkeeper_oidc import AllowList, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_wire.identity import SanPrefixes
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission, Identity
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost
from hostkeeper_coordinator_groups.testing import FakeEnrolled, UNIX, _started
from hostkeeper_coordinator_groups.testing_ci import allow_list_text
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_enrollment.store_running import RunningReport

from hostkeeper_coordinator_api.account_store import AccountStore
from hostkeeper_coordinator_api.api import Api, ApiConfig
from hostkeeper_coordinator_api.enrolling import Enrolling, NoEnrolling
from hostkeeper_coordinator_api.health import Serving
from hostkeeper_coordinator_api.login_limiter import LoginLimiter
from hostkeeper_coordinator_api.operator_keys import OperatorKeys
from hostkeeper_coordinator_api.passwords import HashSlots, PasswordSettings, Passwords, StoredHash
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.sessions import Sessions
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime NO_KEYS: StaticString = '{"keys":[]}'
"""A key set with no key: no token verifies."""


struct FakeEnrolling(Enrolling, Copyable, Movable):
    """The groups' `FakeEnrolled` as an `Enrolling`: the host groups' questions are its own, the agent service's calls are not
    answered (`call` raises the internal error), no certificate is a host's, the marks of a heartbeat are not kept, and `admission`
    reads the fake's deny rows (`deny_host` makes a host `DENIED` and retiring, `retire` makes it final). Tests of
    the agent service's enrollment calls use the `EnrollmentPort` (enrollment_port.mojo) over the enrollment package's rig."""

    var hosts: FakeEnrolled
    """The fake itself: a test enrolls hosts in it, and reads what the groups' calls wrote."""

    def __init__(out self):
        self.hosts = FakeEnrolled()

    def has_enrollment(self) -> Bool:
        return self.hosts.has_enrollment()

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        return self.hosts.enrolled_hosts()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        return self.hosts.enrolled_host(node_id)

    def held(self, node_id: String) raises EnrolledError -> Int:
        return self.hosts.held(node_id)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        return self.hosts.set_membership(node_id, group, moving_from^)

    def forget_updating(mut self, node_id: String, service: String):
        self.hosts.forget_updating(node_id, service)

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        return self.hosts.deny_host(node_id)

    def retire(mut self, node_id: String):
        self.hosts.retire(node_id)

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        self.hosts.approve_matching(host_id, records)

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        raise RpcError.internal()

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        return Admission.unknown()

    def admission(mut self, host: HostId) -> Admission:
        """The fake's deny rows as the Rust `admission_of` reads them: a host `deny_host` denied is `DENIED` and `retiring` (its final
        report is read) until `retire` makes the deny final; every other host is `ADMITTED`."""
        var id = host.as_str()
        if not self.hosts.is_denied(id):
            return Admission(Admission.ADMITTED, Optional[Identity](), False)
        return Admission(Admission.DENIED, Optional[Identity](), self.hosts.is_retiring(id))

    def is_duplicate(mut self, host: HostId) -> Bool:
        return False

    def report_live(mut self, host: HostId, machine_id: String):
        pass

    def note_heartbeat(mut self, host: HostId):
        pass

    def note_serving(mut self, host: HostId):
        pass

    def note_running(mut self, host: HostId, running: RunningReport):
        pass

    def retire_host(mut self, host: HostId):
        pass

    def note_bmc(mut self, host: HostId, ip: String, mac: String):
        self.hosts.keep_bmc(host.as_str(), ip, mac, UInt64(0))


comptime TestApi = Api[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock]
"""The `Api` of the tests of the routes."""

comptime BareApi = Api[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
"""The `Api` of a coordinator with no enrollment: the frozen routes' (`BareRig`)."""


struct RigSetup(Copyable, Movable):
    """What a test says of the coordinator it builds; the default is a coordinator with no service, no legacy service, the default
    certificate namespaces, no CI token that verifies, and the default password and login limits at the cheapest cost."""

    var services_text: String
    """The rollout file's text (`--rollout-file`); empty: no service."""
    var legacy: Optional[String]
    """The legacy service (`--legacy-service`)."""
    var role_prefix: String
    var host_role_prefix: String
    """The certificate namespaces; both empty: the defaults."""
    var commit: String
    """The commit the coordinator names; empty: `unknown`."""
    var allow_text: String
    """CI's allow-list (`[remote_operator]` TOML); the groups' `allow_list_text()` when empty."""
    var jwks_text: String
    """The keys the verifier reads; `NO_KEYS` when empty."""
    var ci_now: UInt64
    """What the CI verifier's clock reads at the start."""
    var keeps_records: Bool
    """Whether the rig's store keeps write records (`Fake.keeping_records`, as Postgres does): a set's `if_generation` and write id
    are honoured and its answer carries the service's record. False: `Fake()`, which keeps none."""
    var passwords: PasswordSettings
    """The cost of a hash: `m=8, t=1, p=1`, minimum length 12, so a test hashes in milliseconds."""
    var random: ApiRandom
    """The source of session ids, CSRF tokens, API tokens and temporary passwords: `ApiRandom.counting()`; a test sets a failing one
    (`failing_from(2)`: the id is drawn, the CSRF token is not) and reads its `draws()`. A restart keeps it (copies share its count)."""

    def __init__(out self):
        self.services_text = String()
        self.legacy = Optional[String]()
        self.role_prefix = String()
        self.host_role_prefix = String()
        self.commit = String()
        self.allow_text = String()
        self.jwks_text = String()
        self.ci_now = UNIX + 1000
        self.keeps_records = False
        self.passwords = PasswordSettings(8, 1, 1, 12)
        self.random = ApiRandom.counting()


def built_with[
    E: Enrolling
](
    fake: Fake, time: Time, unix: UnixClock, var enrolled: E, ci_clock: SettableClock, setup: RigSetup
) raises -> Api[Fake, E, FakeKeys, SpentInMemory, SettableClock]:
    """An `Api` over what `fake` holds, started now, whose enrollment is `enrolled`: the coordinator of the groups' rig (with
    `setup`'s services, legacy service, namespaces and commit), a CI verifier over `setup`'s allow-list and keys, no tokens, no keys,
    no accounts, no sessions and no failed logins. A restart builds it again over the same fake and the same clocks."""
    var coordinator = _started(fake, time, unix)
    if setup.services_text != "":
        coordinator.core = coordinator.core^.with_services(Services.parse(setup.services_text))
    if setup.legacy:
        coordinator.core = coordinator.core^.with_legacy_service(setup.legacy.copy())
    if setup.role_prefix != "":
        coordinator.core = coordinator.core^.with_prefixes(SanPrefixes.new(setup.role_prefix, setup.host_role_prefix))
    if setup.commit != "":
        coordinator.core = coordinator.core^.with_commit(setup.commit)
    var allow = setup.allow_text.copy()
    if allow == "":
        allow = allow_list_text()
    else:
        # The Rust rig's `with_allow_list`: the packages' publishers are, until the state holds its own, the allow-list's.
        coordinator.listed_publishers = import_allow_list(AllowList.parse(allow), setup.legacy.copy())
    var jwks = setup.jwks_text.copy()
    if jwks == "":
        jwks = String(NO_KEYS)
    var ci = Verifier[FakeKeys, SpentInMemory, SettableClock](
        AllowList.parse(allow), FakeKeys.always(jwks), 30, ci_clock.copy(), SpentInMemory()
    )
    return Api[Fake, E, FakeKeys, SpentInMemory, SettableClock](
        coordinator^,
        enrolled^,
        ci^,
        ApiConfig("0.0.0-test"),
        OperatorTokens(),
        OperatorKeys(),
        AccountStore[Fake](fake.copy(), _no_accounts()),
        Passwords(setup.passwords.copy(), StoredHash(String())),
        HashSlots(4),
        Sessions(),
        LoginLimiter(),
        Serving(),
        setup.random.copy(),
    )


def built(
    fake: Fake, time: Time, unix: UnixClock, hosts: FakeEnrolling, ci_clock: SettableClock, setup: RigSetup
) raises -> TestApi:
    """`built_with` the groups' fake enrollment (`hosts`, shared with the caller)."""
    return built_with(fake, time, unix, hosts.copy(), ci_clock, setup)


def built_bare(
    fake: Fake, time: Time, unix: UnixClock, ci_clock: SettableClock, setup: RigSetup
) raises -> BareApi:
    """`built_with` `NoEnrolling`: a coordinator with no enrollment directory."""
    return built_with(fake, time, unix, NoEnrolling(), ci_clock, setup)


def make_request(
    method: String,
    path: String,
    surface: Surface,
    body: String = "",
    bearer: Optional[String] = Optional[String](),
    query: String = "",
    var peer: Peer = Peer(),
) -> ApiRequest:
    """A request of `method` for `path` on `surface` whose body is the text `body`, with `authorization: Bearer <bearer>` when there
    is one; a body is sent as JSON (`content-type: application/json`)."""
    var headers = List[Header]()
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    if body != "":
        headers.append(Header("content-type", "application/json"))
    return ApiRequest(method, path, surface, List[UInt8](body.as_bytes()), headers^, query, peer^, False)


struct ApiRig(Movable):
    """A `TestApi` on the manual clock over one fake backend, and what a test drives it with."""

    var api: TestApi
    var fake: Fake
    var time: Time
    var unix: UnixClock
    var ci_clock: SettableClock
    var hosts: FakeEnrolling
    var setup: RigSetup

    def __init__(out self, var setup: RigSetup = RigSetup()) raises:
        """A rig whose clocks read 1000 (the wall clock `UNIX + 1000`) and whose store is empty."""
        if setup.keeps_records:
            self.fake = Fake.keeping_records()
        else:
            self.fake = Fake()
        self.time = Time.manual(UNIX)
        self.time.advance_secs(1000)
        self.unix = UnixClock.fixed(UNIX + 1000)
        self.ci_clock = SettableClock(setup.ci_now)
        self.hosts = FakeEnrolling()
        self.api = built(self.fake, self.time, self.unix, self.hosts, self.ci_clock, setup)
        self.setup = setup^

    def at(self, secs: Int):
        """Moves the coordinator's clock to `secs`; the wall clock of its stores moves with it. The CI verifier's clock stays."""
        self.time.advance_secs(secs - self.time.elapsed_secs())
        self.unix.set(UNIX + UInt64(secs))

    def restart(mut self) raises:
        """A coordinator and an `Api` over what the fake holds, started now: sessions, failed logins and spent token ids are gone."""
        self.api = built(self.fake, self.time, self.unix, self.hosts, self.ci_clock, self.setup)

    def take_api(mut self) raises -> TestApi:
        """The rig's `Api`, for a test that hands it to another owner (a lane, a shared handle); the rig keeps a new one over what the fake holds, as
        `restart` makes it, so its fake, clocks and hosts stay the test's."""
        var api = built(self.fake, self.time, self.unix, self.hosts, self.ci_clock, self.setup)
        swap(api, self.api)
        return api^

    def request(
        self,
        method: String,
        path: String,
        surface: Surface,
        body: String = "",
        bearer: Optional[String] = Optional[String](),
        query: String = "",
        var peer: Peer = Peer(),
    ) -> ApiRequest:
        """A request of `method` for `path` on `surface` whose body is the text `body`, with `authorization: Bearer <bearer>` when
        there is one; a body is sent as JSON."""
        return make_request(method, path, surface, body, bearer, query, peer^)


struct BareRig(Movable):
    """A `BareApi` (no enrollment) on the manual clock over one fake backend: the rig of the frozen routes. Its methods are `ApiRig`'s;
    it has no `hosts`."""

    var api: BareApi
    var fake: Fake
    var time: Time
    var unix: UnixClock
    var ci_clock: SettableClock
    var setup: RigSetup

    def __init__(out self, var setup: RigSetup = RigSetup()) raises:
        """A rig whose clocks read 1000 (the wall clock `UNIX + 1000`) and whose store is empty."""
        self.fake = Fake()
        self.time = Time.manual(UNIX)
        self.time.advance_secs(1000)
        self.unix = UnixClock.fixed(UNIX + 1000)
        self.ci_clock = SettableClock(setup.ci_now)
        self.api = built_bare(self.fake, self.time, self.unix, self.ci_clock, setup)
        self.setup = setup^

    def at(self, secs: Int):
        """Moves the coordinator's clock forward to `secs`; the wall clock of its stores is set to `UNIX + secs`. The CI clock stays."""
        self.time.advance_secs(secs - self.time.elapsed_secs())
        self.unix.set(UNIX + UInt64(secs))

    def restart(mut self) raises:
        """A coordinator and an `Api` over what the fake holds, started now: sessions, failed logins and spent token ids are gone."""
        self.api = built_bare(self.fake, self.time, self.unix, self.ci_clock, self.setup)

    def request(
        self,
        method: String,
        path: String,
        surface: Surface,
        body: String = "",
        bearer: Optional[String] = Optional[String](),
        query: String = "",
        var peer: Peer = Peer(),
    ) -> ApiRequest:
        """`make_request`."""
        return make_request(method, path, surface, body, bearer, query, peer^)


def _no_accounts() -> Accounts:
    return Accounts()
