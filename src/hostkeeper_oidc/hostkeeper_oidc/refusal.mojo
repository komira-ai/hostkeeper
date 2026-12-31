# =============================================================================
# refusal.mojo -- why a token is refused.
# =============================================================================
#
# The port of `Refusal` of crates/hostkeeper-oidc/src/lib.rs. One struct with a `kind` (the Rust variant, numbered in
# the order the Rust enum declares them) and the one payload two variants carry (`Malformed`'s reason and
# `MissingClaim`'s claim name, in `detail`). `name()` is what the caller is told and what a metric is keyed by; the text
# is word for word the Rust `#[error(...)]` text. A claim's value is never repeated back.
# =============================================================================


struct Refusal(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a token is refused. `name()` is what the caller is told; the claim values are never repeated back."""

    comptime MALFORMED: Int = 0
    """Not a well formed compact JWS; `detail` is the reason."""
    comptime ALGORITHM: Int = 1
    """The header's `alg` is not `RS256`."""
    comptime HEADER_PARAMETER: Int = 2
    """The header names a key location or is critical."""
    comptime UNKNOWN_KEY: Int = 3
    """No key has this `kid`."""
    comptime KEYS_UNAVAILABLE: Int = 4
    """The issuer's keys could not be fetched and none are held."""
    comptime BAD_SIGNATURE: Int = 5
    """The signature does not hold."""
    comptime MISSING_CLAIM: Int = 6
    """A required claim is absent or of the wrong type; `detail` is its name."""
    comptime ISSUER: Int = 7
    """`iss` is not the configured issuer."""
    comptime AUDIENCE: Int = 8
    """`aud` is not the configured audience."""
    comptime EXPIRED: Int = 9
    """`exp` is past."""
    comptime NOT_YET_VALID: Int = 10
    """`nbf` is in the future."""
    comptime ISSUED_IN_FUTURE: Int = 11
    """`iat` is in the future."""
    comptime LIFETIME: Int = 12
    """`exp - iat` is over the limit, or `exp` is not after `iat`."""
    comptime REPOSITORY: Int = 13
    """`repository_id` or `repository` does not match."""
    comptime WORKFLOW: Int = 14
    """`job_workflow_ref` is not an allowed workflow at an allowed ref."""
    comptime REF: Int = 15
    """`ref` is not an allowed ref."""
    comptime ENVIRONMENT: Int = 16
    """`environment` is not an allowed environment."""
    comptime EVENT: Int = 17
    """`event_name` is not an allowed event."""
    comptime RUNNER: Int = 18
    """`runner_environment` does not match."""
    comptime REPLAYED: Int = 19
    """The `jti` was seen."""
    comptime REPLAY_CACHE_FULL: Int = 20
    """The replay cache is full of live entries."""
    comptime REPLAY_CACHE_UNAVAILABLE: Int = 21
    """The `jti` could not be recorded as spent."""

    var kind: Int
    """One of the constants above."""
    var detail: String
    """The reason (MALFORMED) or the claim's name (MISSING_CLAIM); empty for every other kind."""

    def __init__(out self, kind: Int, detail: String = ""):
        """A refusal of `kind`; `detail` only for the two kinds that carry one."""
        self.kind = kind
        self.detail = detail

    @staticmethod
    def malformed(reason: String) -> Self:
        """The token is not a well formed compact JWS, for `reason`."""
        return Self(Self.MALFORMED, reason)

    @staticmethod
    def missing_claim(name: String) -> Self:
        """The claim `name` is absent or has the wrong type."""
        return Self(Self.MISSING_CLAIM, name)

    def name(self) -> String:
        """A short stable name for the answer and for metrics."""
        var names: List[String] = [
            "malformed",
            "algorithm",
            "header_parameter",
            "unknown_key",
            "keys_unavailable",
            "signature",
            "missing_claim",
            "issuer",
            "audience",
            "expired",
            "not_yet_valid",
            "issued_in_future",
            "lifetime",
            "repository",
            "workflow",
            "ref",
            "environment",
            "event",
            "runner",
            "replayed",
            "replay_cache_full",
            "replay_cache_unavailable",
        ]
        return names[self.kind]

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        var texts: List[String] = [
            "malformed token: ",
            "the algorithm is not RS256",
            "the header carries a key-locating or critical parameter",
            "no signing key has this kid",
            "the issuer's keys are unavailable",
            "the signature does not hold",
            "claim ",
            "iss does not match",
            "aud does not match",
            "the token has expired",
            "the token is not valid yet",
            "the token was issued in the future",
            "the token's lifetime is not within the limit",
            "repository does not match",
            "job_workflow_ref does not match",
            "ref does not match",
            "environment does not match",
            "event_name does not match",
            "runner_environment does not match",
            "the token was already used",
            "too many live tokens",
            "the spent token ids cannot be recorded",
        ]
        writer.write(texts[self.kind])
        if self.kind == Self.MALFORMED:
            writer.write(self.detail)
        elif self.kind == Self.MISSING_CLAIM:
            writer.write(self.detail, " is absent or has the wrong type")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.detail == other.detail
