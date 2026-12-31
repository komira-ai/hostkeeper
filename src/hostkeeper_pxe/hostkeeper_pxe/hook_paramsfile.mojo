# =============================================================================
# hook_paramsfile.mojo -- reading a params file: `Params::read` and `Params::parse` of crates/hostkeeper-hook/src/params.rs,
# which komira's `hostkeeper_hook` has no counterpart of (its `Params` is the updater's side: built, validated, written).
# =============================================================================
#
# The file is a flat TOML table of scalars (`"updater.target_version" = "1.2.3"`: a dotted key is quoted). It is refused when
# it cannot be read, is not TOML, holds a value that is not a scalar (a dotted key written bare makes a table), or holds a
# reserved value of the wrong type: the promotion ceiling and the drain deadline are whole numbers of seconds, not negative,
# `updater.after_force` is a boolean, and the reserved keys that name a text (the digest, the staged and previous releases,
# the target and previous versions, the service and the run id) are text. Then `Params.validate` of komira's library: the
# previous release and version go together, the digest has its shape, the staged and previous releases are absolute.
#
# Deviations from the Rust: the syntax message of a file that is not TOML is komira `toml`'s, not the Rust `toml` crate's; a
# file that is not UTF-8 is a syntax error (the Rust reads it as text first, and refuses it as an unreadable file); the
# error is one struct that holds the text the Rust `ParamsError` writes.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import debug_str
from hostkeeper_hook import (
    AFTER_FORCE_KEY,
    ARTIFACT_DIGEST_KEY,
    DRAIN_DEADLINE_KEY,
    PREVIOUS_RELEASE_KEY,
    PREVIOUS_VERSION_KEY,
    PROMOTION_CEILING_KEY,
    RUN_ID_KEY,
    SERVICE_KEY,
    STAGED_RELEASE_KEY,
    TARGET_VERSION_KEY,
    Params,
    Scalar,
)
from hostkeeper_steps._sys import IoError, read_text


struct ParamsFileError(Copyable, Equatable, Movable, Writable):
    """Why a params file was refused: the text of the Rust `ParamsError`."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _sorted_keys(table: TomlValue) -> List[String]:
    """The keys of the table, in byte order."""
    var keys = List[String]()
    try:
        keys = table.keys()
    except:
        return List[String]()
    for i in range(1, len(keys)):
        var key = keys[i].copy()
        var j = i
        while j > 0 and key < keys[j - 1]:
            keys[j] = keys[j - 1].copy()
            j -= 1
        keys[j] = key^
    return keys^


def _scalar_of(table: TomlValue, key: String) -> Optional[Scalar]:
    """The scalar the member `key` of the table is, none for a value that is not one."""
    try:
        var member = table.get(key).copy()
        var kind = member.kind()
        if kind == TomlKind.BOOLEAN:
            return Optional[Scalar](Scalar.boolean(member.as_bool()))
        if kind == TomlKind.INTEGER:
            return Optional[Scalar](Scalar.integer(member.as_int()))
        if kind == TomlKind.FLOAT:
            return Optional[Scalar](Scalar.float(member.as_float()))
        if kind == TomlKind.STRING:
            return Optional[Scalar](Scalar.text(member.as_string()))
    except:
        pass
    return None


def _is_whole(params: Params, key: String) -> Bool:
    """Whether `key` is a whole number, not negative."""
    var found = params.get(key)
    if not found:
        return False
    var number = found.value().as_integer()
    return Bool(number) and number.value() >= 0


def parse_params(text: String) raises ParamsFileError -> Params:
    """The params table the text of a params file holds."""
    var table: TomlValue
    try:
        table = parse_toml(text.as_bytes())
    except e:
        raise ParamsFileError("the params file is not a TOML table: " + e.message)
    var params = Params()
    var keys = _sorted_keys(table)
    for key in keys:
        var scalar = _scalar_of(table, key)
        if not scalar:
            raise ParamsFileError("params key " + debug_str(key) + " is not a scalar (a dotted key must be quoted)")
        params.insert(key, scalar.take())
    if params.get(PROMOTION_CEILING_KEY) and not _is_whole(params, PROMOTION_CEILING_KEY):
        raise ParamsFileError(PROMOTION_CEILING_KEY + " must be a whole number of seconds, not negative")
    if params.get(DRAIN_DEADLINE_KEY) and not _is_whole(params, DRAIN_DEADLINE_KEY):
        raise ParamsFileError(
            DRAIN_DEADLINE_KEY + " must be a whole number of seconds since the Unix epoch, not negative"
        )
    var forced = params.get(AFTER_FORCE_KEY)
    if forced and not forced.value().as_bool():
        raise ParamsFileError(AFTER_FORCE_KEY + " must be a boolean")
    var text_keys = List[String]()
    text_keys.append(ARTIFACT_DIGEST_KEY)
    text_keys.append(STAGED_RELEASE_KEY)
    text_keys.append(PREVIOUS_RELEASE_KEY)
    text_keys.append(TARGET_VERSION_KEY)
    text_keys.append(PREVIOUS_VERSION_KEY)
    text_keys.append(SERVICE_KEY)
    text_keys.append(RUN_ID_KEY)
    for key in text_keys:
        var found = params.get(key)
        if found and not found.value().as_text():
            raise ParamsFileError("reserved key " + debug_str(key) + " must be text")
    try:
        params.validate()
    except e:
        raise ParamsFileError(String(e))
    return params^


def read_params(path: String) raises ParamsFileError -> Params:
    """Reads a params file."""
    var text: String
    try:
        text = read_text(path)
    except e:
        raise ParamsFileError("cannot read the params file: " + String(e))
    return parse_params(text)
