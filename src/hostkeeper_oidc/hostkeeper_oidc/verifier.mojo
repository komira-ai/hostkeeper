# =============================================================================
# verifier.mojo -- checks a GitHub Actions OIDC token against an allow-list.
# =============================================================================
#
# The port of `Verifier` of crates/hostkeeper-oidc/src/lib.rs (see docs/design/host-updates.md). One rule set, in this
# order (RFC 8725): the token's shape and header (`jwt`: `alg` is `RS256` by fiat, no key-locating headers), the key by
# `kid` and the signature (`keys`), `iss`, `aud`, the times (`exp`, `nbf`, `iat` with a 60 s leeway, and a limit on
# `exp - iat`), `repository_id`, `job_workflow_ref`, `ref` and `environment`, `event_name`, `runner_environment`, and last
# the `jti`, which is remembered until the token's `exp` so a second use is refused. Nothing in a token is read before
# its signature holds. The spent `jti`s are kept by the caller's `SpentJtis` too, so that a restart of the caller opens
# no window to replay a token: an id is recorded there before the token is accepted, and one that cannot be recorded
# refuses the token. `sub` is not matched: it is a string of several parts that GitHub can change the form of;
# `repository_id` and `job_workflow_ref` say the same exactly.
#
# Synchronous: `verify` takes `mut self`, and whoever shares a verifier across threads serializes the calls (step H11).
# A number claim is read as Rust's `as_i64`: an integer literal that fits an i64 (no fraction, no exponent, not a
# string). The Rust error log of an id that cannot be recorded is the caller's: it has the `SpentError`.
# =============================================================================

from json import JsonValue

from hostkeeper_oidc.config import AllowList, LEEWAY_SECS, OidcConfig
from hostkeeper_oidc.jwt import parse, signature_holds
from hostkeeper_oidc.keys import KeyCache, KeySource
from hostkeeper_oidc.refusal import Refusal
from hostkeeper_oidc.spent import Clock, RunJudge, SpentError, SpentJtis, Verified

comptime MAX_REMEMBERED_JTIS: Int = 10000
"""The most `jti`s remembered. A full cache refuses new tokens rather than forget one."""

comptime _MAX_JTI_BYTES = 256
comptime _I64_MAX: Int64 = 9223372036854775807  # a clock past i64::MAX reads as it, as in the Rust crate


def _text(claims: JsonValue, name: String) raises Refusal -> String:
    """The string claim `name`."""
    var out = Optional[String]()
    try:
        var value = claims.get(name)
        if value.is_string():
            out = Optional[String](value.as_string())
    except:
        pass
    if not out:
        raise Refusal.missing_claim(name)
    return out.take()


def _whole(claims: JsonValue, name: String) raises Refusal -> Int64:
    """The number claim `name`, which must be an integer literal that fits an i64."""
    var out = Optional[Int64]()
    try:
        var value = claims.get(name)
        if value.is_number():
            out = Optional[Int64](value.as_int64())
    except:
        pass
    if not out:
        raise Refusal.missing_claim(name)
    return out.value()


def _is_one_of(list: List[String], value: String) -> Bool:
    return value in list


def _audience_is(claims: JsonValue, want: String) raises Refusal -> Bool:
    """`aud` is one string equal to `want`, or an array of exactly that one string."""
    var present = False
    var matches = False
    try:
        var value = claims.get("aud")
        if value.is_string():
            present = True
            matches = value.as_string() == want
        elif value.is_array():
            present = True
            if value.array_len() == 1:
                var only = value.element_at(0)
                matches = only.is_string() and only.as_string() == want
    except:
        pass
    if not present:
        raise Refusal.missing_claim("aud")
    return matches


def _check_run(c: OidcConfig, claims: JsonValue) raises Refusal:
    """The rules of an entry that do not name who the run is: `event_name` and `runner_environment`."""
    if not _is_one_of(c.event_names, _text(claims, "event_name")):
        raise Refusal(Refusal.EVENT)
    if _text(claims, "runner_environment") != c.runner_environment:
        raise Refusal(Refusal.RUNNER)


def _times(c: OidcConfig, claims: JsonValue, now: UInt64) raises Refusal -> Int64:
    """`exp`, `nbf` and `iat` against `now`; returns `exp`."""
    var leeway = Int64(LEEWAY_SECS)
    var at = Int64(now) if now <= UInt64(_I64_MAX) else _I64_MAX
    # `at + leeway`, saturating at i64::MAX as Rust's `saturating_add`; `at - leeway` cannot pass below i64::MIN.
    var latest = at + leeway if at <= _I64_MAX - leeway else _I64_MAX
    var exp = _whole(claims, "exp")
    var iat = _whole(claims, "iat")
    if at - leeway >= exp:
        raise Refusal(Refusal.EXPIRED)
    if claims.has("nbf"):
        if _whole(claims, "nbf") > latest:
            raise Refusal(Refusal.NOT_YET_VALID)
    if iat > latest:
        raise Refusal(Refusal.ISSUED_IN_FUTURE)
    if exp <= iat:
        raise Refusal(Refusal.LIFETIME)
    # `exp` is above `iat`, so their difference fits a u64 whatever their signs: the wrapped difference is exact.
    var lifetime = exp.cast[DType.uint64]() - iat.cast[DType.uint64]()
    if lifetime > c.max_lifetime_secs:
        raise Refusal(Refusal.LIFETIME)
    return exp


@fieldwise_init
struct _Found(Copyable, Movable):
    """What one entry takes from a token it admits."""

    var exp: Int64
    var workflow: String


def _check(c: OidcConfig, claims: JsonValue, now: UInt64, open: Bool) raises Refusal -> _Found:
    """The claims against one entry; returns `exp` and the workflow."""
    if _text(claims, "iss") != c.issuer:
        raise Refusal(Refusal.ISSUER)
    if not _audience_is(claims, c.audience):
        raise Refusal(Refusal.AUDIENCE)
    var exp = _times(c, claims, now)
    if open:
        var workflow = _text(claims, "job_workflow_ref")
        _check_run(c, claims)
        return _Found(exp, workflow^)
    var repository_mismatch = _text(claims, "repository_id") != c.repository_id
    if not repository_mismatch and c.repository:
        var named = Optional[String]()
        try:
            named = Optional[String](_text(claims, "repository"))
        except:
            pass
        repository_mismatch = not named or named.value() != c.repository.value()
    if repository_mismatch:
        raise Refusal(Refusal.REPOSITORY)
    var workflow = _text(claims, "job_workflow_ref")
    if not _is_one_of(c.job_workflow_refs, workflow):
        raise Refusal(Refusal.WORKFLOW)
    if len(c.refs) > 0 and not _is_one_of(c.refs, _text(claims, "ref")):
        raise Refusal(Refusal.REF)
    if len(c.environments) > 0 and not _is_one_of(c.environments, _text(claims, "environment")):
        raise Refusal(Refusal.ENVIRONMENT)
    _check_run(c, claims)
    return _Found(exp, workflow^)


def _own(claims: JsonValue, name: String) -> Optional[String]:
    """The string claim `name`, if the token has it."""
    try:
        return Optional[String](_text(claims, name))
    except:
        return None


def _own_or_empty(claims: JsonValue, name: String) -> String:
    """The string claim `name`, or the empty text when the token has none."""
    try:
        return _text(claims, name)
    except:
        return String()


@fieldwise_init
struct _Admitted(Copyable, Movable):
    """A token every rule but the `jti`'s admits."""

    var verified: Verified
    var exp: Int64
    var now: UInt64


struct Verifier[K: KeySource, S: SpentJtis, C: Clock](Movable, Deinitable):
    """Checks tokens against one allow-list."""

    var config: AllowList
    """The allow-list."""
    var cache: KeyCache[Self.K]
    """The issuer's keys."""
    var spent: Self.S
    """The caller's record of the spent `jti`s."""
    var clock: Self.C
    """The caller's clock."""
    var _jtis: List[String]
    var _untils: List[UInt64]

    def __init__(
        out self,
        var config: AllowList,
        var source: Self.K,
        refetch_interval_secs: UInt64,
        var clock: Self.C,
        var spent: Self.S,
    ):
        """A verifier for `config` that reads keys from `source`, refetching for an unknown `kid` at most once per
        `refetch_interval_secs`, reads time from `clock`, and keeps the spent `jti`s in `spent` as well as in memory. The
        ids `spent` holds are refused from the start, but for those already expired by `clock`, which are dropped; none
        is dropped to make room, so a cache loaded full refuses new tokens."""
        var now = clock.now_unix()
        self._jtis = List[String]()
        self._untils = List[UInt64]()
        var held = spent.load()
        for i in range(len(held)):
            if held[i].until > now:
                self._jtis.append(held[i].jti)
                self._untils.append(held[i].until)
        self.config = config^
        self.cache = KeyCache[Self.K](source^, refetch_interval_secs)
        self.spent = spent^
        self.clock = clock^

    def remembered(self) -> Int:
        """How many spent `jti`s are held in memory."""
        return len(self._jtis)

    def verify(mut self, token: String) raises Refusal -> Verified:
        """Checks `token`. On success the `jti` is spent: the same token is refused next time. Raises the first
        `Refusal` in the rule set's order."""
        var admitted = self._admit(token, False)
        self._spend(admitted.verified.jti, admitted.exp, admitted.now)
        return admitted.verified.copy()

    def verify_open[J: RunJudge](mut self, token: String, mut judge: J) raises Refusal -> Verified:
        """`verify` for a caller that judges who the token's run is itself: the allow-list's `repository_id`,
        `repository`, `job_workflow_ref`, `refs` and `environments` are not matched (what they say is the caller's to
        import), and every other rule is, against the first entry whose `iss`, `aud`, times, `event_name` and
        `runner_environment` rules the token meets. Before the `jti` is spent, `judge` is asked about the token's run
        (`Verified.repository`, `Verified.workflow_ref` and the rest); the refusal it raises (`Refusal.REPOSITORY`,
        `Refusal.WORKFLOW`, `Refusal.REF` or `Refusal.ENVIRONMENT`, as the file's own rules would) refuses the token
        before it is spent, so a token minted by a stranger for this audience leaves no trace."""
        var admitted = self._admit(token, True)
        judge.admits(admitted.verified)
        self._spend(admitted.verified.jti, admitted.exp, admitted.now)
        return admitted.verified.copy()

    def _admit(mut self, token: String, open: Bool) raises Refusal -> _Admitted:
        """Every rule but the spending of the `jti`."""
        var parsed = parse(token)
        var key = self.cache.key(parsed.kid, self.clock.now_unix())
        # Read after the keys are in hand: a fetch can take long, and the times are judged, and the `jti` spent, at the
        # moment of the decision.
        var now = self.clock.now_unix()
        if not signature_holds(key.n, key.e, parsed.signing_input, parsed.signature):
            raise Refusal(Refusal.BAD_SIGNATURE)
        var entries = self.config.entries()
        # The first entry that admits the token wins; when none does, the refusal is the first entry's, which for a
        # one-entry list is the entry's own.
        var first_refusal = Refusal(Refusal.REPOSITORY)
        var admitted = -1
        var found = _Found(0, String())
        for i in range(len(entries)):
            try:
                found = _check(entries[i], parsed.claims, now, open)
                admitted = i
            except refusal:
                if i == 0:
                    first_refusal = refusal
            if admitted >= 0:
                break
        if admitted < 0:
            raise first_refusal
        var jti = _text(parsed.claims, "jti")
        if jti.byte_length() == 0 or jti.byte_length() > _MAX_JTI_BYTES:
            raise Refusal.missing_claim("jti")
        var entry = entries[admitted].copy()
        var services = Optional[List[String]]()
        var host_groups = Optional[List[String]]()
        if not open:
            services = entry.services.copy()
            host_groups = entry.host_groups.copy()
        var verified = Verified(
            jti^,
            found.workflow.copy(),
            _own(parsed.claims, "ref"),
            _own(parsed.claims, "sha"),
            _own(parsed.claims, "repository"),
            _own_or_empty(parsed.claims, "repository_id"),
            _own(parsed.claims, "workflow_ref"),
            _own(parsed.claims, "environment"),
            admitted,
            services^,
            host_groups^,
        )
        return _Admitted(verified^, found.exp, now)

    def _spend(mut self, jti: String, exp: Int64, now: UInt64) raises Refusal:
        """Remembers `jti` until `exp` (plus the leeway the token is still accepted for): recorded in `SpentJtis` first,
        and in memory only once it is recorded there, or once the records answer that it was spent already (through
        another verifier on the same records)."""
        var until = (UInt64(exp) if exp > 0 else UInt64(0)) + LEEWAY_SECS
        var live_jtis = List[String]()
        var live_untils = List[UInt64]()
        for i in range(len(self._jtis)):
            if self._untils[i] > now:
                live_jtis.append(self._jtis[i])
                live_untils.append(self._untils[i])
        self._jtis = live_jtis^
        self._untils = live_untils^
        if jti in self._jtis:
            raise Refusal(Refusal.REPLAYED)
        if len(self._jtis) >= MAX_REMEMBERED_JTIS:
            raise Refusal(Refusal.REPLAY_CACHE_FULL)
        try:
            self.spent.record(jti, until)
        except why:
            if why.kind == SpentError.ALREADY_EXISTS:
                self._jtis.append(jti)
                self._untils.append(until)
                raise Refusal(Refusal.REPLAYED)
            raise Refusal(Refusal.REPLAY_CACHE_UNAVAILABLE)
        self._jtis.append(jti)
        self._untils.append(until)
