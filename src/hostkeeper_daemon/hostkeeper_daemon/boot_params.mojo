# =============================================================================
# boot_params.mojo -- the release `current` names, and the params of a `boot` step.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/boot.rs `current_version` and `boot_params`
# (lines 483-525). A leaf: `uninstall_resume`, `run_units` and `boot_rebuild` import it,
# it imports none of `ctx`, `executor` or `boot`.
#
# Deviations from the Rust: the `String` error of both functions is `BootText`;
# `Params::parse_declared(&manifest.params.to_string())` (a re-serialise and re-read) is a
# walk of the manifest's `[params]` table into komira's `Params` with `Params.insert`
# (`Params.validate` is not called: it judges only the reserved `updater.` keys, which the walk has refused by then), with the
# same result: a value that is not a scalar
# is refused as `params key "<key>" is not a scalar (a dotted key must be quoted)` and a key in the
# `updater.` namespace as `params key "<key>" is in the namespace `updater.`, which only the
# updater writes`. (The manifest already refuses both, so neither is reached from a manifest the
# daemon accepted; the Rust's finer checks of the reserved keys' values, which read the text
# of a params file, have no counterpart for a table that holds no reserved key.)
# Path components are judged by the same rule as `Path::components`.
# `declared` is public: the maintenance launch reads a manifest's `[params]` the same way (`Params::parse_declared`).
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.manifest import Manifest
from hostkeeper_config.names import Version
from hostkeeper_hook import STAGED_RELEASE_KEY, TARGET_VERSION_KEY, Params, Scalar

from hostkeeper_steps._sys import IoError, join, readlink

from toml import TomlError, TomlKind, TomlValue

comptime _CURRENT = "current"
"""The link to the release a service runs, in its package directory (`installed::CURRENT`)."""


struct BootText(Copyable, Movable, Writable):
    """The text of what went wrong: the `String` error of `current_version` and `boot_params`."""

    var text: String
    """What went wrong."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _components(target: String) -> List[String]:
    """The components of `target` as `Path::components` reads them: a root is the component `/`, empty names are dropped, `.`
    stays only as the first component of a path with no root, and `..` and names are kept."""
    var out = List[String]()
    var bytes = target.as_bytes()
    var rooted = len(bytes) > 0 and bytes[0] == UInt8(ord("/"))
    if rooted:
        out.append("/")
    var start = 0
    var seen = False
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == UInt8(ord("/")):
            var part = String(target[byte=start:i])
            start = i + 1
            if part.byte_length() == 0:
                continue
            var skipped = part == "." and (seen or rooted)
            seen = True
            if not skipped:
                out.append(part^)
    return out^


def current_version(dir: String) raises BootText -> Optional[Version]:
    """The version `current` names in the package directory `dir`: none when there is no `current`. A `current` that is not
    a link, or not a link to a version directory beside it (one plain name that is a version), is refused: its tree is
    never run."""
    var target = String()
    var found = True
    try:
        target = readlink(join(dir, _CURRENT))
    except error:
        if error.kind != IoError.NOT_FOUND:
            raise BootText("`current` is not a link: " + String(error))
        found = False
    if not found:
        return Optional[Version]()
    var parts = _components(target)
    if len(parts) != 1 or parts[0] == "/" or parts[0] == "." or parts[0] == "..":
        raise BootText("`current` links to " + target + ", not to a version directory beside it")
    try:
        return Optional[Version](Version.parse(parts[0]))
    except bad:
        raise BootText(String(bad))


def _scalar(value: TomlValue) raises TomlError -> Optional[Scalar]:
    """`value` as a params scalar, none when it is not a boolean, an integer, a float or a string."""
    var kind = value.kind()
    if kind == TomlKind.BOOLEAN:
        return Optional[Scalar](Scalar.boolean(value.as_bool()))
    if kind == TomlKind.INTEGER:
        return Optional[Scalar](Scalar.integer(value.as_int()))
    if kind == TomlKind.FLOAT:
        return Optional[Scalar](Scalar.float(value.as_float()))
    if kind == TomlKind.STRING:
        return Optional[Scalar](Scalar.text(value.as_string()))
    return Optional[Scalar]()


def _scalars(table: TomlValue, keys: List[String]) raises TomlError -> List[Optional[Scalar]]:
    """The scalar of each of `keys` in `table`, none for a value that is not one."""
    var out = List[Optional[Scalar]]()
    for i in range(len(keys)):
        out.append(_scalar(table.get(keys[i])))
    return out^


def declared(table: TomlValue) raises BootText -> Params:
    """The manifest's own `[params]` table as `Params`: scalars only, no `updater.*` key (`Params::parse_declared`)."""
    var keys = List[String]()
    var scalars = List[Optional[Scalar]]()
    try:
        keys = table.keys()
        # Rust's table is a `BTreeMap`: the first fault is the first in byte order.
        for i in range(1, len(keys)):
            var at = i
            while at > 0 and keys[at] < keys[at - 1]:
                var held = keys[at].copy()
                keys[at] = keys[at - 1].copy()
                keys[at - 1] = held^
                at -= 1
        scalars = _scalars(table, keys)
    except e:
        raise BootText(String(e))
    var params = Params()
    for i in range(len(keys)):
        if not scalars[i]:
            raise BootText(
                "params key " + debug_str(keys[i]) + " is not a scalar (a dotted key must be quoted)"
            )
        params.insert(keys[i], scalars[i].value())
    for i in range(len(keys)):
        if keys[i].startswith("updater."):
            raise BootText(
                "params key " + debug_str(keys[i]) + " is in the namespace `updater.`, which only the updater writes"
            )
    return params^


def boot_params(manifest: Manifest, dir: String, version: Version) raises BootText -> Params:
    """The params of a `boot` step: the manifest's `[params]` and the release it runs from (`dir`, the package directory) and
    the version it is."""
    var params = declared(manifest.params)
    params.insert(STAGED_RELEASE_KEY, Scalar.text(dir.copy()))
    params.insert(TARGET_VERSION_KEY, Scalar.text(version.as_str()))
    return params^
