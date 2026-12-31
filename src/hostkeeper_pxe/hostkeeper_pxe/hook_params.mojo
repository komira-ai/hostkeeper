# =============================================================================
# hook_params.mojo -- the params of a step: the package's `[params]` (`release`, `settings`, `boot_dir`, `unit`) and the
# updater's `updater.target_version` and `updater.previous_version`, each checked. The port of
# crates/hostkeeper-pxe/src/hook/params.rs.
# =============================================================================
#
# Every refusal is a `Failure` of class `environment` and reason `bad_params` that names the param. A path is text.
# =============================================================================

from hostkeeper_hook import PREVIOUS_VERSION_KEY, TARGET_VERSION_KEY, Params

from hostkeeper_pxe.hook_flags import FlagsRefused, release_url
from hostkeeper_pxe.hook_host import Failure

comptime MAX_NAME: Int = 255
"""The most bytes of a version used as a directory name, and of a unit name."""


struct HookParams(Copyable, Equatable, Movable, Writable):
    """The params of a step, checked."""

    var release: String
    """The `https://` URL of the release's assets."""
    var settings: String
    """The settings file."""
    var boot_dir: String
    """The directory of the boot sets."""
    var unit: String
    """The unit that runs `serve`."""
    var target: String
    """The version being installed: `updater.target_version` for the steps that name a boot set (the boot step `reconcile`
    among them), empty for `verify` and `uninstall`, which use none."""
    var previous: Optional[String]
    """The version it replaces, when there is one."""

    def __init__(
        out self,
        release: String,
        settings: String,
        boot_dir: String,
        unit: String,
        target: String,
        var previous: Optional[String],
    ):
        self.release = release.copy()
        self.settings = settings.copy()
        self.boot_dir = boot_dir.copy()
        self.unit = unit.copy()
        self.target = target.copy()
        self.previous = previous^

    @staticmethod
    def of(params: Params, needs_target: Bool) raises Failure -> HookParams:
        """The params of a step in `params`; `updater.target_version` is required when `needs_target`, as by the steps that
        name a boot set. Raises class `environment`, reason `bad_params`, naming the param."""
        var unit = _text(params, "unit")
        if not is_unit(unit):
            raise _bad("param unit must be a plain unit name ending .service")
        var target = String()
        var named = _reserved_text(params, TARGET_VERSION_KEY)
        if named:
            target = _version("updater.target_version", named.value())
        elif needs_target:
            raise _bad("updater.target_version is missing")
        var release = String()
        var named_release = _text(params, "release")
        try:
            release = release_url(named_release)
        except refused:
            raise _bad("param release: " + String(refused))
        var settings = _path(params, "settings")
        var boot_dir = _path(params, "boot_dir")
        var previous = Optional[String]()
        var prior = _reserved_text(params, PREVIOUS_VERSION_KEY)
        if prior:
            previous = Optional[String](_version("updater.previous_version", prior.value()))
        return HookParams(release, settings, boot_dir, unit, target, previous^)

    def __eq__(self, other: Self) -> Bool:
        var same_previous = (not self.previous and not other.previous) or (
            Bool(self.previous) and Bool(other.previous) and self.previous.value() == other.previous.value()
        )
        return (
            self.release == other.release
            and self.settings == other.settings
            and self.boot_dir == other.boot_dir
            and self.unit == other.unit
            and self.target == other.target
            and same_previous
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "HookParams { release: ", self.release, ", settings: ", self.settings, ", boot_dir: ", self.boot_dir,
            ", unit: ", self.unit, ", target: ", self.target, " }",
        )


def _bad(text: String) -> Failure:
    return Failure.environment("bad_params", text)


def _text(params: Params, key: String) raises Failure -> String:
    """The package param `key`, which must be there and be text."""
    var found = params.get(key)
    if not found:
        raise _bad("param " + key + " is missing")
    var text = found.value().as_text()
    if not text:
        raise _bad("param " + key + " must be text")
    return text.take()


def _path(params: Params, key: String) raises Failure -> String:
    """The package param `key`, an absolute path."""
    var value = _text(params, key)
    if value.startswith("/"):
        return value^
    raise _bad("param " + key + " must be an absolute path")


def _reserved_text(params: Params, key: String) -> Optional[String]:
    """The text of the reserved key `key`, none when it is not there (a value that is not text is refused when the file is
    read)."""
    var found = params.get(key)
    if found:
        return found.value().as_text()
    return None


def _version(key: String, value: String) raises Failure -> String:
    """The version `value` of `key`, which must be one path component."""
    if is_component(value):
        return value.copy()
    raise _bad(key + " must be one path component of letters, digits and . _ + -")


def _is_alnum(b: UInt8) -> Bool:
    return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)


def is_component(text: String) -> Bool:
    """Whether `text` is one path component of letters, digits and `. _ + -`, 1 to 255 bytes, and neither `.` nor `..`."""
    var length = text.byte_length()
    if length < 1 or length > MAX_NAME or text == "." or text == "..":
        return False
    for b in text.as_bytes():
        if not (_is_alnum(b) or b == 46 or b == 95 or b == 43 or b == 45):
            return False
    return True


def is_unit(text: String) -> Bool:
    """Whether `text` is a plain unit name: a component that starts with a letter or digit and ends in `.service`."""
    if not text.endswith(".service") or not is_component(text):
        return False
    return _is_alnum(text.as_bytes()[0])
