# =============================================================================
# rc_service.mojo -- the name of an OpenRC service, as `rc-service` takes it.
# =============================================================================
#
# The port of `RC_SERVICE`, `MAX_SERVICE_NAME`, `NotAServiceName` and `service_name` of
# crates/hostkeeper-openrc/src/rc_service.rs. The service is the init script's name, which `rc-service` takes as a word of its
# command line with no `--` to end its options: a name that is not one `service_name` accepts is refused before anything runs.
#
# Not ported in this step: `RcService`, the unit control over `rc-service`. It is built on `UnitControl` and `CommandLauncher`,
# which are the placement port's (step H17) and come with the daemon's adapters (step H20).
# =============================================================================

from hostkeeper_config import debug_str


comptime RC_SERVICE = "/sbin/rc-service"
"""Where `rc-service` is on an OpenRC host."""
comptime MAX_SERVICE_NAME: Int = 255
"""The longest service name: an init script's file name."""


struct NotAServiceName(Copyable, Equatable, Movable, Writable):
    """A unit that is not the name of an OpenRC service (`service_name`)."""

    var name: String
    """The refused name."""

    def __init__(out self, name: String):
        self.name = name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(debug_str(self.name), " is not the name of an OpenRC service")


def _is_alnum(b: UInt8) -> Bool:
    """Whether `b` is an ASCII letter or digit."""
    var n = Int(b)
    return (n >= 48 and n <= 57) or (n >= 65 and n <= 90) or (n >= 97 and n <= 122)


def service_name(unit: String) raises NotAServiceName -> String:
    """`unit` when it is a name of an init script that `rc-service` reads as a service and never as an option or a path: 1 to
    `MAX_SERVICE_NAME` bytes of ASCII letters, digits, `.`, `_` and `-`, the first a letter or a digit."""
    var bytes = unit.as_bytes()
    var good = len(bytes) > 0 and len(bytes) <= MAX_SERVICE_NAME and _is_alnum(bytes[0])
    if good:
        for i in range(len(bytes)):
            var b = bytes[i]
            if not (_is_alnum(b) or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))):
                good = False
                break
    if not good:
        raise NotAServiceName(unit)
    return unit.copy()
