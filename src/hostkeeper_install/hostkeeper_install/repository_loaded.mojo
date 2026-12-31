# =============================================================================
# repository_loaded.mojo -- the check that systemd loads a package's own unit (docs/design/packages-native.md, section
# 10.6).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/loaded.rs. After a native version is installed over an archive
# version, each unit of the archive's that the package also installs must be loaded from the package's file, not from a file
# or a link an earlier release left in `/etc/systemd/system/`, which would hide it.
#
# `systemctl show --property=LoadState,FragmentPath -- <unit>` prints one `Key=Value` line for each. The unit is the
# package's when `LoadState` is `loaded` and `FragmentPath` is the unit's file in one of the package's unit directories
# (`UNIT_DIRS`); anything else is `Reason.UNIT_NOT_LOADED`, naming what systemd loads instead. A unit the package does not
# install, and a template (`name@.service`, which has no `LoadState` of its own), is not checked.
#
# Deviations from the Rust: `check_units` is generic over the `Tools` port and raises a `Failure`.
# =============================================================================

from hostkeeper_install._text import lines, trim, utf8_lossy
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_tools import Run, Tool, ToolOutput, Tools
from hostkeeper_install.repository_tree import UNIT_DIRS, unit_file

comptime SHOW_PROPERTIES = "--property=LoadState,FragmentPath"
"""The properties the check reads."""


struct UnitLoad(Copyable, Equatable, Movable):
    """What systemd says of a unit: its `LoadState` and `FragmentPath`, empty when not printed."""

    var load_state: String
    var fragment_path: String

    def __init__(out self):
        self.load_state = String()
        self.fragment_path = String()

    def __init__(out self, load_state: String, fragment_path: String):
        self.load_state = load_state.copy()
        self.fragment_path = fragment_path.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.load_state == other.load_state and self.fragment_path == other.fragment_path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def parse_show(stdout: String) -> UnitLoad:
    """Reads the output of `systemctl show` `SHOW_PROPERTIES`: a line it does not know is skipped."""
    var load = UnitLoad()
    for line in lines(stdout):
        var cut = line.find("=").or_else(-1)
        if cut < 0:
            continue
        var key = String(line[byte=:cut])
        var value = String(line[byte = cut + 1 :])
        if key == "LoadState":
            load.load_state = value^
        elif key == "FragmentPath":
            load.fragment_path = value^
    return load^


def _package_file(unit: String, load: UnitLoad) -> Bool:
    """Whether `load` names `unit`'s file in one of `UNIT_DIRS`."""
    for dir in UNIT_DIRS():
        if load.fragment_path == "/" + dir + "/" + unit:
            return True
    return False


def _not_loaded(unit: String, load: UnitLoad) -> Optional[String]:
    """Why `load` is not `unit` loaded from the package's file: the package's file that systemd does not load, or what
    systemd loads instead of it; `None` when it is the package's unit."""
    var loaded = load.load_state == "loaded"
    if _package_file(unit, load):
        if loaded:
            return None
        return Optional[String](
            "systemd does not load the package's unit "
            + load.fragment_path
            + " (LoadState="
            + load.load_state
            + ")"
        )
    var from_where = load.fragment_path.copy()
    if from_where.byte_length() == 0:
        from_where = "no file"
    return Optional[String](
        "systemd loads "
        + unit
        + " from "
        + from_where
        + " (LoadState="
        + load.load_state
        + "), not from the package's unit in /"
        + UNIT_DIRS()[0]
        + "/: a unit left in /etc/systemd/system/ hides it"
    )


def check_units[
    T: Tools
](tools: T, tree: String, units: List[String], bound_secs: UInt64) raises Failure:
    """Checks each of `units` that the package's extracted `tree` installs, but a template: systemd loads it from the
    package's file (the module's rule). A `systemctl` that cannot be run, or that exits other than 0, is `Reason.IO_ERROR`:
    nothing was learnt of the unit."""
    for unit in units:
        if "@." in unit or not unit_file(tree, unit):
            continue
        var args = List[String]()
        args.append("show")
        args.append(SHOW_PROPERTIES)
        args.append("--")
        args.append(unit)
        var output: ToolOutput
        try:
            output = tools.run(Run.offline(Tool.SYSTEMCTL, args^, bound_secs))
        except e:
            raise Failure(Reason.IO_ERROR, "systemctl show " + unit + ": " + String(e))
        if not output.succeeded():
            raise Failure(
                Reason.IO_ERROR, "systemctl show " + unit + " failed: " + trim(output.text())
            )
        var load = parse_show(utf8_lossy(Span(output.stdout)))
        var why = _not_loaded(unit, load)
        if why:
            raise Failure(Reason.UNIT_NOT_LOADED, why.value())
