# =============================================================================
# picks_release.mojo -- a release the store keeps, as the pick reads it.
# =============================================================================
#
# The store keeps the release a version was set with as the proto3 JSON of its targets (`releases.Release`); the pick of
# hostkeeper_decide reads the plain data of each entry (`picks_state.Release`: the installer, the digest, the channel of a
# repository entry or the stores of the locations of an artifact entry, and the readiness policy of the manifest). This
# is the port of what `Picks::keep_one` of crates/hostkeeper-coordinator/src/picks.rs reads off the typed `Release`: the
# entries of each platform's list in their order, and the digest of the release index set with them.
#
# Differences from the Rust: the typed `Targets` are read from the JSON the store keeps, in either spelling of a field
# (`restartAfterSecs` or `restart_after_secs`, a number or the string proto3 JSON writes a 64-bit number as); an entry that is no object
# is left out; each entry keeps its JSON text (`target_json`), which the order that carries the entry reads as a `Target`
# (orders.mojo); `pick_release_resolved` is `keep_one`'s read of a release after `macos_resolve::resolved`, which gives the
# named-version entries of a Mac the locations of the coordinator's own store.
# =============================================================================

from json import JsonValue

from hostkeeper_wire import PackageDigest

from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.releases import Release as Kept

from hostkeeper_decide.picks_state import EntryReadiness, PickEntry, Release

from hostkeeper_coordinator_fleet.macos_resolve import Source, resolved


def _member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of the object `obj`, when it is one and has it."""
    if not obj.is_object():
        return Optional[JsonValue]()
    for i in range(obj.num_members()):
        try:
            if obj.key_at(i) == key:
                return Optional[JsonValue](obj.value_at(i))
        except _:
            return Optional[JsonValue]()
    return Optional[JsonValue]()


def _text(obj: JsonValue, key: String) -> Optional[String]:
    var found = _member(obj, key)
    if found and found.value().is_string():
        return Optional[String](found.value().text)
    return Optional[String]()


def _number(obj: JsonValue, camel: String, snake: String) -> Optional[UInt64]:
    """The unsigned number of a member, as a JSON number or the string proto3 JSON writes a 64-bit number as."""
    var found = _member(obj, camel)
    if not found:
        found = _member(obj, snake)
    if not found:
        return Optional[UInt64]()
    var text = found.value().text
    if not (found.value().is_string() or found.value().is_number()) or len(text.as_bytes()) == 0:
        return Optional[UInt64]()
    var bytes = text.as_bytes()
    var total = UInt64(0)
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c < 48 or c > 57:
            return Optional[UInt64]()
        total = total * 10 + UInt64(c - 48)
    return Optional[UInt64](total)


def _readiness(manifest: JsonValue) -> Optional[EntryReadiness]:
    """The policy of a manifest's `readiness` as `readiness_of` reads it: 3 restarts an hour when it gives none, none when a
    number is 0."""
    var found = _member(manifest, String("readiness"))
    if not found:
        return Optional[EntryReadiness]()
    var after = _number(found.value(), String("restartAfterSecs"), String("restart_after_secs"))
    if not after or after.value() == 0:
        return Optional[EntryReadiness]()
    var most = UInt64(3)
    var given = _number(found.value(), String("maxRestartsPerHour"), String("max_restarts_per_hour"))
    if given:
        most = given.value()
    if most == 0 or most > UInt64(UInt32.MAX):
        return Optional[EntryReadiness]()
    return Optional[EntryReadiness](EntryReadiness(after.value(), UInt32(most)))


def _entry(value: JsonValue) -> Optional[PickEntry]:
    """The entry `value` is, or none when it is no object. A member proto3 JSON leaves out is the empty text."""
    if not value.is_object():
        return Optional[PickEntry]()
    var out = PickEntry(_text(value, String("installer")).or_else(String()), _text(value, String("digest")).or_else(String()))
    out.repository = _text(value, String("repository"))
    out.target_json = value.serialize()
    var locations = _member(value, String("locations"))
    if locations and locations.value().is_array():
        for i in range(locations.value().array_len()):
            try:
                var store = _text(locations.value().element_at(i), String("store"))
                if store:
                    out.stores.append(store.take())
            except _:
                pass
    var manifest = _member(value, String("manifest"))
    if manifest:
        out.readiness = _readiness(manifest.value())
    return Optional[PickEntry](out^)


def pick_release_of(kept: Kept) -> Release:
    """The release `kept` as the pick reads it: for each platform of its targets, its entries in order, and the digest of the
    release index set with them."""
    var out = Release()
    if kept.index_digest:
        out.index_digest = PackageDigest.parse(kept.index_digest.value().as_str())
    for i in range(kept.targets.num_members()):
        try:
            var platform = kept.targets.key_at(i)
            var list = kept.targets.value_at(i)
            var entries = List[PickEntry]()
            var found = _member(list, String("entries"))
            if found and found.value().is_array():
                for j in range(found.value().array_len()):
                    var one = _entry(found.value().element_at(j))
                    if one:
                        entries.append(one.take())
            out.targets.put(platform, entries^)
        except _:
            pass
    return out^


def pick_release_resolved(service: String, kept: Kept, sources: OrderedMap[Source]) -> Release:
    """The release `kept` of `service` as the pick reads it once the entries a Mac names by version are resolved against the
    repositories `sources` (`macos_resolve.resolved`): a release that names none is read as it is."""
    var found = resolved(service, kept, sources)
    if found:
        return pick_release_of(found.value())
    return pick_release_of(kept)
