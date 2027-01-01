# =============================================================================
# repository_discover.mojo -- the coordinator's read of a repository's descriptor and key.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/repository_discover.rs (docs/deploy/package-repositories.md, "hostkeeper
# repository format, version 1"), for `Discover` and `Add` of `Repositories`: two GETs of the repository's origin,
# `<base_uri>/hostkeeper-repository.json` and the keyring the descriptor names, over HTTPS to the roots the coordinator is built
# with, by the client private repositories are read with (repository_origin.mojo): no redirect, a `Content-Length` and the
# descriptor's bound before a byte of the body is read, and a deadline over each read.
#
# Nothing here trusts the repository: the descriptor is judged by `check_descriptor`, the keyring by `keyring_keys`, the
# fingerprints the operator is shown are computed from the keyring's bytes, and the descriptor's own list is only compared with
# them. What the read finds is the operator's to confirm (the trust a key has is the operator's word, as it is when they choose a
# key file), and `Add` reads it again and refuses a descriptor or a key that is not the one confirmed.
#
# A failure's text names its kind and never the URL or the credential: a private repository's read carries one.
#
# Differences from the Rust: the read is a free function over the `Origin` seam and the `Limits` the coordinator holds
# (`read_repository`), so that this module does not need the `Coordinator`; the refusal is raised as its number of
# `RepositoriesRefusal`; the bound of the deadline is the `Origin` seam's (repository_origin.mojo).
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.repositories import RepositoriesRefusal

from hostkeeper_release.descriptor import Descriptor, DescriptorError, MAX_DESCRIPTOR_BYTES, check_descriptor
from hostkeeper_release.keyring import KeyringError, keyring_keys, keyring_sha256, keyring_user_ids
from hostkeeper_release.registry import MAX_KEYRING, is_base_uri

from hostkeeper_coordinator_groups.repository_origin import FileError, read_file
from hostkeeper_coordinator_groups.seams import Origin

comptime DISCOVER_SECS: Int = 20
"""The default of `--repository-discover-secs`."""

comptime DESCRIPTOR_MAX_BYTES: Int = MAX_DESCRIPTOR_BYTES
"""The default of `--repository-descriptor-max-bytes`, and its ceiling: the descriptor's own."""

comptime DESCRIPTOR_FILE: StaticString = "hostkeeper-repository.json"
"""The descriptor's file under the repository's base."""


struct Limits(Copyable, Equatable, Movable):
    """The bounds of a read."""

    var timeout_secs: Int
    """The time each of the two reads may take."""
    var descriptor_max_bytes: Int
    """The most bytes of a descriptor."""

    def __init__(out self):
        """The defaults: `DISCOVER_SECS` and `DESCRIPTOR_MAX_BYTES`."""
        self.timeout_secs = DISCOVER_SECS
        self.descriptor_max_bytes = DESCRIPTOR_MAX_BYTES

    def __init__(out self, timeout_secs: Int, descriptor_max_bytes: Int):
        self.timeout_secs = timeout_secs
        self.descriptor_max_bytes = descriptor_max_bytes

    def __eq__(self, other: Self) -> Bool:
        return self.timeout_secs == other.timeout_secs and self.descriptor_max_bytes == other.descriptor_max_bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Found(Copyable, Movable):
    """What a read of a repository found."""

    var descriptor_bytes: List[UInt8]
    """The descriptor, as read."""
    var descriptor: Descriptor
    """The descriptor, parsed."""
    var keyring: List[UInt8]
    """The keyring, as read."""
    var fingerprints: List[String]
    """The fingerprints of the keyring's keys, computed: each primary key, then its subkeys."""
    var user_ids: List[String]
    """The keyring's user ids."""
    var descriptor_sha256: String
    """The SHA-256 of the descriptor, lower-case hex."""
    var keyring_sha256: String
    """The SHA-256 of the keyring, lower-case hex."""

    def __init__(
        out self,
        var descriptor_bytes: List[UInt8],
        var descriptor: Descriptor,
        var keyring: List[UInt8],
        var fingerprints: List[String],
        var user_ids: List[String],
        var descriptor_sha256: String,
        var keyring_sha256: String,
    ):
        self.descriptor_bytes = descriptor_bytes^
        self.descriptor = descriptor^
        self.keyring = keyring^
        self.fingerprints = fingerprints^
        self.user_ids = user_ids^
        self.descriptor_sha256 = descriptor_sha256^
        self.keyring_sha256 = keyring_sha256^


struct DiscoverRefused(Copyable, Movable, Writable):
    """Why a read of a repository is refused: the number of the `RepositoriesRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def write_to(self, mut writer: Some[Writer]):
        writer.write("repositories refusal ", self.number)


def _descriptor_unread(why: FileError) -> DiscoverRefused:
    warn["discovery failed reading the descriptor", "hostkeeper_coordinator_groups.repository_discover"](
        Field("why", ArgStr(String(why)))
    )
    return DiscoverRefused(RepositoriesRefusal.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)


def _keyring_unread(why: FileError) -> DiscoverRefused:
    warn["discovery failed reading the keyring", "hostkeeper_coordinator_groups.repository_discover"](
        Field("why", ArgStr(String(why)))
    )
    return DiscoverRefused(RepositoriesRefusal.REPOSITORIES_REFUSAL_DISCOVERY_FAILED)


def _invalid(why: String) -> DiscoverRefused:
    warn["discovery refused the keyring", "hostkeeper_coordinator_groups.repository_discover"](Field("why", ArgStr(why.copy())))
    return DiscoverRefused(RepositoriesRefusal.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID)


def read_repository[
    O: Origin
](
    mut origin: O, limits: Limits, base_uri: String, authorization: Optional[String]
) raises DiscoverRefused -> Found:
    """Reads the descriptor and the keyring of the repository at `base_uri`, with `authorization` as the header of that name
    when there is one. Raises `invalid_request` (not a base URL), `discovery_failed` (an origin that cannot be read, or takes too
    long), `descriptor_invalid` (the descriptor, the keyring, or their disagreement)."""
    if not is_base_uri(base_uri):
        raise DiscoverRefused(RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var descriptor_bytes: List[UInt8]
    try:
        descriptor_bytes = read_file(
            origin,
            base_uri,
            String(DESCRIPTOR_FILE),
            authorization,
            limits.descriptor_max_bytes,
            limits.timeout_secs,
        )
    except why:
        raise _descriptor_unread(why)
    var parsed: Descriptor
    try:
        parsed = check_descriptor(descriptor_bytes)
    except why:
        warn["discovery refused the descriptor", "hostkeeper_coordinator_groups.repository_discover"](
            Field("why", ArgStr(String(why)))
        )
        raise DiscoverRefused(RepositoriesRefusal.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID)
    var keyring: List[UInt8]
    try:
        keyring = read_file(origin, base_uri, parsed.keyring, authorization, MAX_KEYRING, limits.timeout_secs)
    except why:
        raise _keyring_unread(why)
    var fingerprints = List[String]()
    var user_ids: List[String]
    try:
        var keys = keyring_keys(keyring)
        user_ids = keyring_user_ids(keyring)
        for i in range(len(keys)):
            fingerprints.append(keys[i].fingerprint.copy())
            for j in range(len(keys[i].subkeys)):
                fingerprints.append(keys[i].subkeys[j].copy())
    except why:
        raise _invalid(String(why))
    for i in range(len(parsed.fingerprints)):
        if parsed.fingerprints[i] not in fingerprints:
            raise _invalid(
                "the descriptor claims the fingerprint "
                + parsed.fingerprints[i]
                + ", which no key of the keyring has"
            )
    return Found(
        descriptor_bytes.copy(),
        parsed^,
        keyring.copy(),
        fingerprints^,
        user_ids^,
        keyring_sha256(descriptor_bytes),
        keyring_sha256(keyring),
    )
