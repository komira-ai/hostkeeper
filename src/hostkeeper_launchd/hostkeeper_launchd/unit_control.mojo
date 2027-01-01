# =============================================================================
# unit_control.mojo -- the linking side's `UnitControl` over `launchctl`.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/unit_control.rs. The plists hostkeeper placed are the entries of the unit directory named
# `<label>.plist` that are symbolic links (placed paths are links into `current`); `daemon_reload` never reads or touches a regular
# file there. `stop_unit` and `start_unit` act on the label they are given, whatever its plist is.
#
# `daemon_reload` has no launchd counterpart, so the control keeps a snapshot of those links, each with the device and inode of the
# file it resolves to, and acts on what differs from the snapshot of the last successful reload: a job whose link is new or
# re-pointed is booted out when it is loaded and then bootstrapped from its link, and a loaded job whose link is gone is booted
# out. The snapshot is replaced only when every action succeeded, so a failed reload is tried again. The first snapshot is taken
# at construction: a link that was there before the daemon started is taken to have been loaded by launchd at boot.
#
# A stop returns only once launchd no longer holds the job. `launchctl bootout` can exit 0 while launchd still drains the job, so
# after a bootout the job is printed right away and then every `UNLOAD_POLL_SECS` on the control's clock until it is not
# loaded, for at most the wait's bound; a job still loaded then is an error naming the label and its last printed state. The stop
# never kickstarts or kills the job itself.
#
# Deviations from the Rust: the control is a handle over a `Launchctl` and a `StepClock` type parameter, its snapshot behind a
# lock shared by its copies; the labels of a reload are taken in the order of their names; a link is resolved with `real_path` and
# `lstat`, and a name read from the directory that is not a label is an `IoError` of kind `INVALID_DATA`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import (
    JobState,
    JobStatus,
    Launchctl,
    LaunchctlOutput,
    StopError,
    bootout_args,
    bootstrap_args,
    kickstart_args,
    print_args,
    print_job,
)
from hostkeeper_placed.unit_control import UnitControl, UnitControlError
from hostkeeper_steps._sys import IoError, join, list_names, lstat, real_path
from hostkeeper_steps.clock import StepClock
from libc.path_calls import FileKind

comptime PLIST_SUFFIX = ".plist"
comptime PLIST_SUFFIX_LEN = 6
comptime UNLOAD_POLL_SECS: UInt64 = 1
"""How often a job that was booted out is printed while launchd unloads it, in seconds of the wait's clock."""


struct _Link(Copyable, Movable):
    """One link of the unit directory: its label and the file it resolves to."""

    var label: String
    var device: UInt64
    var inode: UInt64

    def __init__(out self, label: String, device: UInt64, inode: UInt64):
        self.label = label.copy()
        self.device = device
        self.inode = inode


struct _Seen(Movable):
    var lock: SpinMutex
    var links: List[_Link]

    def __init__(out self, var links: List[_Link]):
        self.lock = SpinMutex()
        self.links = links^


def _find(links: List[_Link], label: String) -> Int:
    for i in range(len(links)):
        if links[i].label == label:
            return i
    return -1


def _snapshot(unit_dir: String) raises IoError -> List[_Link]:
    """The links of `unit_dir` named `<label>.plist` and what each resolves to. A link that does not resolve is left out; a name
    that is not a label is an error."""
    var found = List[_Link]()
    var names = list_names(unit_dir)
    for i in range(len(names)):
        var name = names[i].copy()
        if not name.endswith(PLIST_SUFFIX):
            continue
        var path = join(unit_dir, name)
        var facts = lstat(path)
        if not facts or facts.value().kind != FileKind.SYMLINK:
            continue
        var stem = String(name[byte = 0 : name.byte_length() - PLIST_SUFFIX_LEN])
        try:
            _ = Label.parse(stem)
        except e:
            raise IoError.own(IoError.INVALID_DATA, path + ": " + String(e))
        try:
            var target = lstat(real_path(path))
            if target:
                found.append(_Link(stem, UInt64(target.value().device), UInt64(target.value().inode)))
        except:
            pass
    return found^


def _failure(args: List[String], why: String) -> UnitControlError:
    """The error of the command `launchctl <args>`."""
    return UnitControlError("launchctl " + " ".join(args), why)


struct LaunchdUnitControl[L: Launchctl, C: StepClock](UnitControl, Copyable, Movable):
    """`UnitControl` by `launchctl`."""

    var _launchctl: Self.L
    var _unit_dir: String
    var _seen: ArcPointer[_Seen]
    var _clock: Self.C
    var _bound_secs: UInt64

    def __init__(out self, launchctl: Self.L, unit_dir: String, clock: Self.C, bound_secs: UInt64) raises IoError:
        """A control over `launchctl` for the plists in `unit_dir`, with the links there now as its first snapshot, whose stops
        wait on `clock` for launchd to unload a job, for `bound_secs` at most. An unreadable directory, or a link whose name is not a label, is an
        error."""
        var links = _snapshot(unit_dir)
        self._launchctl = launchctl.copy()
        self._unit_dir = unit_dir.copy()
        self._seen = ArcPointer[_Seen](_Seen(links^))
        self._clock = clock.copy()
        self._bound_secs = bound_secs

    def _label(self, unit: String, verb: String) raises UnitControlError -> Label:
        try:
            return Label.parse(unit)
        except e:
            var args = List[String]()
            args.append(verb.copy())
            args.append("system/" + unit)
            raise _failure(args, String(e))

    def _plist_path(self, label: Label) -> String:
        return join(self._unit_dir, label.as_str() + PLIST_SUFFIX)

    def _status(self, label: Label) raises UnitControlError -> JobStatus:
        try:
            return print_job(self._launchctl, label)
        except e:
            raise _failure(print_args(label), String(e))

    def _run(self, args: List[String]) raises UnitControlError:
        """Runs one command that must exit 0."""
        var output: LaunchctlOutput
        try:
            output = self._launchctl.run(args)
        except e:
            raise _failure(args, String(e))
        if output.code and output.code.value() == 0:
            return
        var how = "ended by a signal" if not output.code else "exit " + String(output.code.value())
        raise _failure(args, how + ": " + output.stderr_text())

    def _bootstrap(self, label: Label) raises UnitControlError:
        self._run(bootstrap_args(self._plist_path(label)))

    def _stop(self, label: Label) raises UnitControlError:
        """Stops the job `label` and returns once launchd no longer holds it; every error names the bootout."""
        var args = bootout_args(label)
        if not self._printed(label, args).is_loaded:
            return
        var out: LaunchctlOutput
        try:
            out = self._launchctl.run(args)
        except e:
            raise _failure(args, String(e))
        var bound = self._bound_secs
        var began = self._clock.mono_secs()
        while True:
            var status = self._printed(label, args)
            if not status.is_loaded:
                return
            if not out.code or out.code.value() != 0:
                raise _failure(args, String(StopError.bootout(out.code, out.stderr_text())))
            var now = self._clock.mono_secs()
            var spent = now - began if now > began else UInt64(0)
            if spent >= bound:
                raise _failure(
                    args,
                    "launchd still holds the job "
                    + String(bound)
                    + " s after the bootout exited 0; its last printed state is "
                    + status.info.word(),
                )
            self._clock.sleep_secs(UNLOAD_POLL_SECS)

    def _printed(self, label: Label, args: List[String]) raises UnitControlError -> JobStatus:
        """The print of `label` inside a stop, whose errors name the bootout."""
        try:
            return print_job(self._launchctl, label)
        except e:
            raise _failure(args, String(e))

    def _reload_one(self, label: Label, relink: Bool) raises UnitControlError:
        """Loads `label` from its link when `relink` is set, booting it out first when it is loaded; when `relink` is not set only
        boots it out, if it is loaded."""
        if self._status(label).is_loaded:
            self._stop(label)
        if relink:
            self._bootstrap(label)

    def daemon_reload(self) raises UnitControlError:
        """Acts on the links that are new, re-pointed or gone since the last successful reload."""
        var now: List[_Link]
        try:
            now = _snapshot(self._unit_dir)
        except e:
            raise UnitControlError("read " + self._unit_dir, String(e))
        self._seen[].lock.lock()
        try:
            self._apply(now)
        except e:
            self._seen[].lock.unlock()
            raise e^
        self._seen[].links = now^
        self._seen[].lock.unlock()

    def _apply(self, now: List[_Link]) raises UnitControlError:
        """Acts on each label whose link differs between the snapshot and `now`, in the order of the labels."""
        var labels = List[String]()
        for i in range(len(self._seen[].links)):
            labels.append(self._seen[].links[i].label.copy())
        for i in range(len(now)):
            if now[i].label not in labels:
                labels.append(now[i].label.copy())
        _sort(labels)
        for i in range(len(labels)):
            var before = _find(self._seen[].links, labels[i])
            var after = _find(now, labels[i])
            var changed = (before < 0) != (after < 0)
            if before >= 0 and after >= 0:
                changed = (
                    self._seen[].links[before].device != now[after].device
                    or self._seen[].links[before].inode != now[after].inode
                )
            if changed:
                self._reload_one(self._label(labels[i], "print"), after >= 0)

    def stop_unit(self, unit: String) raises UnitControlError:
        """`launchctl bootout system/<unit>`, returning once launchd no longer holds the job; a job that is not loaded is stopped
        already."""
        self._stop(self._label(unit, "bootout"))

    def start_unit(self, unit: String) raises UnitControlError:
        """Bootstraps the plist when the job is not loaded, kickstarts it when it is loaded and not running, and does nothing
        when it is running."""
        var label = self._label(unit, "kickstart")
        var status = self._status(label)
        if not status.is_loaded:
            self._bootstrap(label)
        elif status.info.state != JobState.RUNNING:
            self._run(kickstart_args(label))

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        """Whether the job is loaded and running; a job that is not loaded is not active."""
        var label = self._label(unit, "print")
        var status = self._status(label)
        return status.is_loaded and status.info.state == JobState.RUNNING


def _sort(mut items: List[String]):
    """Sorts `items` by byte order (insertion sort: a handful of labels)."""
    for i in range(1, len(items)):
        var j = i
        while j > 0 and items[j] < items[j - 1]:
            var held = items[j].copy()
            items[j] = items[j - 1].copy()
            items[j - 1] = held^
            j -= 1
