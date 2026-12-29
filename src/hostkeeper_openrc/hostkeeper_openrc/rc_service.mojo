# =============================================================================
# rc_service.mojo -- `RcService`, the unit control of an OpenRC host, and the name of an OpenRC service, as `rc-service` takes it.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/src/rc_service.rs: `RC_SERVICE`, `MAX_SERVICE_NAME`, `NotAServiceName`, `service_name` and
# `RcService[L]`, the `UnitControl` of an OpenRC host: one `rc-service` command per call, run through a `CommandLauncher` the
# daemon gives it, as hostkeeper_placed's `Systemctl` runs `systemctl`.
#
# - `daemon_reload` runs nothing: OpenRC reads an init script each time it runs it.
# - `stop_unit` is `rc-service <service> stop`; a service that is stopped already exits 0.
# - `start_unit` is `rc-service <service> start`; a service that is started already exits 0.
# - `is_active` is `rc-service <service> status`: exit 0 is started. Any other end, a command that could not run included, reads
#   as not active, as for `Systemctl`.
#
# The service is the init script's name, which `rc-service` takes as a word of its command line with no `--` to end its options:
# a name that is not one `service_name` accepts is refused before anything runs.
#
# Deviations from the Rust: a launcher is a handle (`Copyable`; its copies share what it holds), so `launcher()` gives a copy
# of it, not a reference.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_placed.unit_control import CommandLauncher, UnitControl, UnitControlError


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


struct RcService[L: CommandLauncher](UnitControl, Copyable, Movable):
    """`UnitControl` by `rc-service`, each call one command through the launcher."""

    var _launcher: Self.L

    def __init__(out self, launcher: Self.L):
        self._launcher = launcher.copy()

    def launcher(self) -> Self.L:
        """The launcher the commands run through (a handle: it shares what the one inside holds)."""
        return self._launcher.copy()

    def _run(self, unit: String, verb: String) raises UnitControlError:
        """Runs `rc-service <unit> <verb>`, refusing a unit that is no service name."""
        var argv = List[String]()
        argv.append(RC_SERVICE)
        argv.append(unit)
        argv.append(verb)
        try:
            _ = service_name(unit)
        except e:
            raise UnitControlError(" ".join(argv), String(e))
        try:
            self._launcher.run(argv)
        except e:
            raise UnitControlError(" ".join(argv), String(e))

    def daemon_reload(self) raises UnitControlError:
        """Nothing to run: OpenRC has no unit cache to reload."""
        pass

    def stop_unit(self, unit: String) raises UnitControlError:
        """`rc-service <unit> stop`."""
        self._run(unit, "stop")

    def start_unit(self, unit: String) raises UnitControlError:
        """`rc-service <unit> start`."""
        self._run(unit, "start")

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        """`rc-service <unit> status`: exit 0 is started; anything else is not active."""
        try:
            self._run(unit, "status")
        except:
            return False
        return True
