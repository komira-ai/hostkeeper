# =============================================================================
# testing_launcher_maintain.mojo -- what the maintenance tests hang on the scripted launcher, and read back from it.
# =============================================================================
#
# The port of `reboot_on_cutover`, `launched` and `params_of` of crates/hostkeeper-daemon/tests/support_maintain/mod.rs and of the
# closures `during_additive` takes in tests/maintain_*.rs, as free functions over `ScriptedLauncher[H]` (the launcher's own file is
# near its size bound): each builds an `Effect` of `testing_launcher_script` (data, not a closure) and sets it.
# Deviations from the Rust: one effect at a time, as before (a later one replaces it); `launched` joins service and step with a SPACE
# (`hostkeeper prepare`), where `ScriptedLauncher.additive_runs` joins with a colon.
# =============================================================================

from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_maintenance.hook_params import Kind as HookKind

from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher import AdditiveFault, LauncherHook, ScriptedLauncher
from hostkeeper_daemon.testing_launcher_script import Effect


def during_additive_record_step[H: LauncherHook](launcher: ScriptedLauncher[H], state_dir: String) -> Notes:
    """Every additive run adds the run state's step of the record beside `state_dir` to the returned log (`-1` when it does not
    read); the step is the number of the proto `MaintenanceStep`, as text."""
    var seen = Notes()
    launcher.during_additive_effect(Effect.record_step(state_dir, seen))
    return seen^


def during_additive_reboot_on_cutover[H: LauncherHook](launcher: ScriptedLauncher[H], clock: TestClock, kind: HookKind):
    """The hook's `cutover` of `kind` acts as a kind that needs a reboot: it writes the reboot under way into the run record beside
    its params file, with the boot id `clock` reads; every other additive step does nothing."""
    launcher.during_additive_effect(Effect.reboot_on_cutover(clock, kind, kind.wire().json_name()))


def during_additive_fault_on_step[H: LauncherHook](
    launcher: ScriptedLauncher[H], service: String, step: String, fault: AdditiveFault
):
    """At a run of `step`, the next additive run of `service` goes wrong as `fault` says."""
    launcher.during_additive_effect(Effect.fault_on_step(service, step, fault.number()))


def during_additive_advance_by[H: LauncherHook](
    launcher: ScriptedLauncher[H], clock: TestClock, service: String, step: String, secs: UInt64
):
    """At a run of `step` of `service` the clock moves `secs` forward."""
    launcher.during_additive_effect(Effect.advance_by(service, step, secs, clock))


def during_additive_damage_record[H: LauncherHook](launcher: ScriptedLauncher[H], step: String, path: String):
    """At a run of `step` the file `path` is overwritten with `garbage`."""
    launcher.during_additive_effect(Effect.damage_record_on_step(step, path))


def launched[H: LauncherHook](launcher: ScriptedLauncher[H]) -> List[String]:
    """Every additive step launched, as `<service> <step>`, in order."""
    var out = List[String]()
    var all = launcher.additive_ran()
    for i in range(len(all)):
        out.append(all[i].service + " " + all[i].step)
    return out^


def params_of[H: LauncherHook](launcher: ScriptedLauncher[H], n: Int) -> String:
    """The params file's text of the `n`-th additive step launched (from 0)."""
    return launcher.additive_ran()[n].params.copy()


def kinds_in_params(text: String) -> List[String]:
    """The proto names of the kinds the params file `text` (proto3 JSON) names, sorted: `MAINTENANCE_KIND_LINUX`, ... (the
    `kinds_of` of maintain_run.rs; a kind is named when its quoted name is in the text)."""
    var out = List[String]()
    for name in [
        "MAINTENANCE_KIND_LINUX",
        "MAINTENANCE_KIND_MACOS",
        "MAINTENANCE_KIND_PROBE",
        "MAINTENANCE_KIND_REBOOT",
        "MAINTENANCE_KIND_REPAIR",
        "MAINTENANCE_KIND_XCODE",
    ]:
        if ('"' + String(name) + '"') in text:
            out.append(String(name))
    return out^


def params_integer(text: String, key: String) -> Optional[UInt64]:
    """The whole number `key` holds in the text of a params file (`"key" = 123`), if it holds one."""
    var head = '"' + key + '" = '
    var lines = text.split("\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        if not line.startswith(head):
            continue
        var rest = line.as_bytes()[head.byte_length() :]
        if len(rest) == 0:
            return None
        var value = UInt64(0)
        for digit in rest:
            if digit < 0x30 or digit > 0x39:
                return None
            value = value * 10 + UInt64(digit - 0x30)
        return Optional[UInt64](value)
    return None
