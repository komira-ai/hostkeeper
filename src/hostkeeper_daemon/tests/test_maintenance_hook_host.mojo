# =============================================================================
# test_maintenance_hook_host.mojo -- `hook_main_on`, what `hostkeeper maintenance-hook` does on a host of a given platform: where the
# parameters and the run record come from, which kinds and which reboot the platform has, the boot id the cutover reads, and the
# descriptor that standard input is read from.
# =============================================================================
#
# The port of the host wiring of crates/hostkeeper-daemon/src/maintenance_hook.rs lines 240 to 358 (`registry_for`, `unwired_record`'s
# use, `host_main`) as `hook_main_on` runs it, over a platform, a version text, a standard input and a boot id the tests give. The
# steps themselves (`run_step`, `main_with`) are tested in `hostkeeper_daemon_maintenance`; the checked Linux kinds in
# `test_maintenance_hook_registry` and `test_maintenance_hook_cli_linux`. Everything here that runs a kind runs either the Mac's kinds over an order that stops them before any program runs, or the stub
# kinds (a Linux build whose version is no version), so no program of the host is run and no reboot is asked for.
#
# Tests:
#   * test_a_params_file_beside_a_record_is_read_and_reported_through_a_macos_platform: a `cutover` of `macos` over a parameters
#     file with a run record beside it fails `macos_path_not_built` (the order names no macOS path, so no program is run) as the one line
#     of standard output, exit 1, and leaves the record as it was; the input given is not read for a file. Catches parameters read from
#     standard input when a file is named, a record looked for anywhere but beside the file, and a Mac whose `macos` kind is not the
#     real one.
#   * test_params_on_standard_input_are_read_through_the_given_input: with `-` the parameters come from the input given: a `prepare`
#     of `reboot` on a Mac is `unsupported_kind`, a `verify` of `linux` is `not_applied` (no record is kept), and an input that fails
#     is `params_invalid` naming why. Catches an input that is not the one given and a `-` read as a file name.
#   * test_an_unknown_step_word_is_said_on_standard_error_and_exits_1: a step word that is none of the three says
#     `hostkeeper maintenance-hook: unknown step <word>` on standard error, nothing on standard output, exit 1, before any
#     parameter is read. Catches an unknown word run as a step or exiting 0.
#   * test_the_three_step_words_run_their_steps: over a record holding `xcode` pending, `prepare` and `cutover` fail
#     `unsupported_kind` and `verify` fails `not_applied`; over the record holding it applied, `prepare` still fails
#     `unsupported_kind`, `cutover` is done (exit 0) and `verify` fails `unsupported_kind`. Catches a word mapped to another step.
#   * test_a_version_that_is_not_a_version_holds_the_unchecked_kinds: on a systemd and on an OpenRC platform, a daemon whose own
#     version is "0.1", "" or no version at all holds `linux` with a `verify` that answers `unsupported_kind` once the record holds
#     it applied, and `not_applied` first while it does not. Catches a host that cannot be checked made to look checked.
#   * test_the_boot_id_given_is_the_one_the_cutover_reads: a `reboot` kind under way in boot A asked in boot A is asked for again
#     (no reboot is wired on a Mac: `reboot_failed`), and asked in boot B is taken to have rebooted (`after_reboot`, which a Mac has
#     no work for: `unsupported_kind`). Catches a boot id read from the host and not the one given.
#   * test_fd_input_reads_the_bytes_of_a_descriptor_up_to_the_limit_and_names_a_bad_descriptor: `FdInput` over a scratch file's
#     descriptor gives its bytes up to the limit and nothing for a limit of 0; descriptor 0 is `FdInput.stdin()`; descriptor -1 is an
#     `IoError` of EBADF. Catches a read past the limit, a descriptor read from its end, and a read error dropped as an empty input.
#   * test_the_run_dir_is_the_directory_of_the_params_file: the directory a Mac's kinds keep their files in is the parameters file's.
#     Catches a plan kept where the next step cannot find it.
#   * test_the_rebooter_of_each_platform: a systemd host reboots with `systemctl reboot`, an OpenRC host with `reboot`, a Mac has
#     none and says `RebootError.not_wired()`; no program is run. Catches a platform given another's reboot.
#
# Deviations from the Rust: `host_main` is `hook_main_on` over a platform, a version text, an input and a boot id; the Mac's kinds are
# `hook_mac_host`'s, whose `xcode` kind reads the store through the `UnusableStore` of this build; the report goes to a buffer stream.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, open_nofollow, write_private
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_rig import kinds_of, record
from hostkeeper_steps.maintenance_store import MaintenanceStore

from hostkeeper_daemon.local_args import HookArgs
from hostkeeper_daemon.maintenance_hook_host import FdInput, UNKNOWN_STEP, _rebooter, hook_main_on, run_dir_of
from hostkeeper_daemon.platform import HostPlatform, PlatformKind
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_maintenance.hook_input import BytesInput
from hostkeeper_daemon_maintenance.hook_ports import RebootError
from hostkeeper_daemon_maintenance.linux_rebooter import REBOOT, SYSTEMCTL
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, BOOT_B, BrokenInput, FakeBootId, done, failed


struct Ran(Movable):
    """What one run of the hook left: its exit status and what it put on each stream."""

    var code: Int
    var out: String
    var err: String

    def __init__(out self, code: Int, var out_: String, var err: String):
        self.code = code
        self.out = out_^
        self.err = err^


# The names of the services of the records these tests write.
def _names() -> List[String]:
    var names = List[String]()
    names.append("a")
    return names^


# The items as a list.
def _words(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# The parameters of run `run-1` over `kind` (a wire name such as MAINTENANCE_KIND_XCODE).
def _text(kind: String) -> String:
    return '{"runId":"run-1","kinds":["' + kind + '"]}'


# The parameters of `kind` written as `params.json` in `scratch`, and a record of run `run-1` beside it holding `kind`: applied
# when `applied`, else pending.
def _beside(scratch: Scratch, wire: String, kind: RecordKind, applied: Bool) raises -> String:
    var file = scratch.join("params.json")
    write_private(file, _text(wire).as_bytes())
    var rec = record(kinds_of(kind), _names())
    rec.kinds[0].applied = applied
    MaintenanceStore(scratch.path).save(rec)
    return file^


# The step `step` over the parameters file `file` on `platform` for a daemon of version `own` in boot `boot`; the input given for
# standard input fails when read, so a file that is read as `-` shows.
def _on_file(step: String, file: String, platform: HostPlatform, own: String, boot: String) -> Ran:
    var streams = Streams.captured()
    var code = hook_main_on(HookArgs(step, file, 300), streams, platform, own, BrokenInput(), FakeBootId(boot))
    return Ran(Int(code), streams.out.text(), streams.err.text())


# The step `step` over parameters `text` given on standard input.
def _on_input(step: String, text: String, platform: HostPlatform) -> Ran:
    var streams = Streams.captured()
    var code = hook_main_on(
        HookArgs(step, "-", 300), streams, platform, "0.1.0", BytesInput.of_text(text), FakeBootId(BOOT_A)
    )
    return Ran(Int(code), streams.out.text(), streams.err.text())


# Checks `ran` failed with exactly the report line of `reason` and `detail` and said nothing on standard error.
def _failed(ran: Ran, reason: String, detail: String) raises:
    assert_equal(ran.code, EXIT_FAILED)
    assert_equal(ran.out, failed(reason, detail).line + "\n")
    assert_equal(ran.err, "")


# Proves a `cutover` over a parameters file with a run record beside it is read from the file (the input given is never read),
# run over the Mac's kinds and reported as the one line of standard output: the order names no macOS path, so the `macos` kind's
# cutover fails `macos_path_not_built` before it runs any program, exit 1; the record beside the file is as it was, the kind still pending. Catches parameters
# read from standard input when a file is named, a record looked for anywhere but beside the file, and a Mac whose `macos` kind is
# not the real one.
def test_a_params_file_beside_a_record_is_read_and_reported_through_a_macos_platform() raises:
    var scratch = Scratch.new("hook-host-macos-file")
    var file = _beside(scratch, "MAINTENANCE_KIND_MACOS", RecordKind.macos(), False)
    var ran = _on_file("cutover", file, HostPlatform.macos(), "0.1.0", BOOT_A)
    _failed(
        ran,
        "macos_path_not_built",
        "the order's macOS path is unspecified, and this hostkeeper installs a macOS update only on the path install",
    )
    var loaded = MaintenanceStore(scratch.path).load()
    assert_true(Bool(loaded.record))
    assert_false(loaded.record.value().kinds[0].applied)
    assert_false(Bool(loaded.record.value().kinds[0].reboot_under_way))
    _ = scratch.path  # the directory goes with the last use of the Scratch: keep it until here
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here


# Proves parameters given as `-` come from the input the hook is given and not from a file: a `prepare` of `reboot` on a Mac is
# `unsupported_kind` ("reboot is not supported on this host"), a `verify` of `linux` is `not_applied` ("linux is not recorded
# applied": a hook with parameters on standard input keeps no run record, so nothing is applied), and an input whose read fails is
# `params_invalid` with the reason ("the parameters could not be read: the pipe broke"). Catches an input that is not the one given
# and a `-` read as the name of a file.
def test_params_on_standard_input_are_read_through_the_given_input() raises:
    var reboot = _text("MAINTENANCE_KIND_REBOOT")
    _failed(_on_input("prepare", reboot, HostPlatform.macos()), "unsupported_kind", "reboot is not supported on this host")
    var linux = _text("MAINTENANCE_KIND_LINUX")
    _failed(_on_input("verify", linux, HostPlatform.macos()), "not_applied", "linux is not recorded applied")
    var broken = Streams.captured()
    var code = hook_main_on(
        HookArgs("prepare", "-", 300), broken, HostPlatform.macos(), "0.1.0", BrokenInput(), FakeBootId(BOOT_A)
    )
    assert_equal(Int(code), EXIT_FAILED)
    assert_equal(
        broken.out.text(), failed("params_invalid", "the parameters could not be read: the pipe broke").line + "\n"
    )
    assert_equal(broken.err.text(), "")


# Proves a step word that is none of `prepare`, `cutover` and `verify` (which the command line refuses, so only a direct call gives
# it) is said on standard error as "hostkeeper maintenance-hook: unknown step <word>", exit 1, with nothing on standard output, and
# that the parameters are not read first (the input given fails when read). Catches an unknown word run
# as a step, one that exits 0, and a report on standard output that the daemon would read as the step's.
def test_an_unknown_step_word_is_said_on_standard_error_and_exits_1() raises:
    for word in _words("rollback", "", "Prepare"):
        var streams = Streams.captured()
        var code = hook_main_on(
            HookArgs(word, "-", 300), streams, HostPlatform.linux(), "0.1.0", BrokenInput(), FakeBootId(BOOT_A)
        )
        assert_equal(Int(code), EXIT_FAILED, word)
        assert_equal(streams.err.text(), String(UNKNOWN_STEP) + word + "\n")
        assert_equal(streams.out.text(), "", word)
    assert_equal(String(UNKNOWN_STEP), "hostkeeper maintenance-hook: unknown step ")


# Proves the three words run the three steps: with `reboot` pending in the record beside the file, `prepare` and `cutover` fail
# `unsupported_kind` ("reboot is not supported on this host": a Mac has no reboot kind) and `verify` fails `not_applied` ("reboot is
# not recorded applied"); with it applied, `prepare` still fails `unsupported_kind`, `cutover` skips the applied kind and is done
# (exit 0, the report of class release with no reason) and `verify` reaches the kind and fails `unsupported_kind`. Catches a step
# word mapped to another step.
def test_the_three_step_words_run_their_steps() raises:
    var unsupported = "reboot is not supported on this host"
    var pending = Scratch.new("hook-host-words-pending")
    var file = _beside(pending, "MAINTENANCE_KIND_REBOOT", RecordKind.reboot(), False)
    _failed(_on_file("prepare", file, HostPlatform.macos(), "0.1.0", BOOT_A), "unsupported_kind", unsupported)
    _failed(_on_file("cutover", file, HostPlatform.macos(), "0.1.0", BOOT_A), "unsupported_kind", unsupported)
    _failed(
        _on_file("verify", file, HostPlatform.macos(), "0.1.0", BOOT_A), "not_applied", "reboot is not recorded applied"
    )
    var applied = Scratch.new("hook-host-words-applied")
    var kept = _beside(applied, "MAINTENANCE_KIND_REBOOT", RecordKind.reboot(), True)
    _failed(_on_file("prepare", kept, HostPlatform.macos(), "0.1.0", BOOT_A), "unsupported_kind", unsupported)
    var cutover = _on_file("cutover", kept, HostPlatform.macos(), "0.1.0", BOOT_A)
    assert_equal(cutover.code, 0)
    assert_equal(cutover.out, done().line + "\n")
    assert_equal(cutover.err, "")
    _failed(_on_file("verify", kept, HostPlatform.macos(), "0.1.0", BOOT_A), "unsupported_kind", unsupported)
    _ = pending.path  # the directory goes with the last use of the Scratch: keep it until here
    _ = applied.path
    _ = pending.path  # the scratch directory goes with the last use: keep it until here
    _ = applied.path  # the scratch directory goes with the last use: keep it until here
    _ = pending.path  # the scratch directory goes with the last use: keep it until here
    _ = applied.path  # the scratch directory goes with the last use: keep it until here


# Proves a daemon whose own version is not `major.minor.patch` ("0.1", "", a word) cannot check its Linux host, on systemd and on
# OpenRC alike: the registry holds the `linux` kind with a `verify` that answers `unsupported_kind` ("linux is not supported on
# this host") once the record beside the file holds it applied, and `not_applied` while it does not. No program of the host is
# run. Catches a host that cannot be checked made to look checked, and a record that is not asked first.
def test_a_version_that_is_not_a_version_holds_the_unchecked_kinds() raises:
    var applied = Scratch.new("hook-host-unchecked-applied")
    var kept = _beside(applied, "MAINTENANCE_KIND_LINUX", RecordKind.linux(), True)
    var pending = Scratch.new("hook-host-unchecked-pending")
    var waiting = _beside(pending, "MAINTENANCE_KIND_LINUX", RecordKind.linux(), False)
    var platforms = List[HostPlatform]()
    platforms.append(HostPlatform.linux())
    platforms.append(HostPlatform.openrc())
    var versions = _words("0.1", "", "one.two.three")
    for platform in platforms:
        for own in versions:
            _failed(_on_file("verify", kept, platform, own, BOOT_A), "unsupported_kind", "linux is not supported on this host")
            _failed(_on_file("verify", waiting, platform, own, BOOT_A), "not_applied", "linux is not recorded applied")
    _ = applied.path  # the directory goes with the last use of the Scratch: keep it until here
    _ = pending.path
    _ = applied.path  # the scratch directory goes with the last use: keep it until here
    _ = pending.path  # the scratch directory goes with the last use: keep it until here
    _ = applied.path  # the scratch directory goes with the last use: keep it until here
    _ = pending.path  # the scratch directory goes with the last use: keep it until here


# Proves the cutover reads the boot id it is given: a `reboot` kind recorded under way in boot A, asked in boot A, is asked for again
# and a Mac has no reboot wired (`reboot_failed`, "this host has no reboot wired yet"); asked in boot B, the host is taken to have
# rebooted and the kind's `after_reboot` is asked, which a Mac has no work for (`unsupported_kind`, "reboot is not supported on this
# host"). Neither run changes the record. Catches a boot id read from the host and not the one given, and a reboot asked for again in
# the boot after it.
def test_the_boot_id_given_is_the_one_the_cutover_reads() raises:
    var scratch = Scratch.new("hook-host-boot")
    var file = scratch.join("params.json")
    write_private(file, _text("MAINTENANCE_KIND_REBOOT").as_bytes())
    var rec = record(kinds_of(RecordKind.reboot()), _names())
    rec.kinds[0].reboot_under_way = Optional[BootId](BootId.uuid("a test", BOOT_A))
    MaintenanceStore(scratch.path).save(rec)
    _failed(
        _on_file("cutover", file, HostPlatform.macos(), "0.1.0", BOOT_A),
        "reboot_failed",
        "this host has no reboot wired yet",
    )
    _failed(
        _on_file("cutover", file, HostPlatform.macos(), "0.1.0", BOOT_B),
        "unsupported_kind",
        "reboot is not supported on this host",
    )
    var loaded = MaintenanceStore(scratch.path).load()
    assert_true(Bool(loaded.record))
    assert_false(loaded.record.value().kinds[0].applied)
    assert_equal(loaded.record.value().kinds[0].reboot_under_way.value().as_str(), BOOT_A)
    _ = scratch.path  # the directory goes with the last use of the Scratch: keep it until here
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here


# Proves `FdInput` reads a descriptor: a scratch file's five bytes come whole for a limit above them, the first three for a limit of
# 3, none for a limit of 0; `FdInput.stdin()` is descriptor 0; descriptor -1 is the `IoError` of EBADF. Catches a read past the
# limit, and a read error taken for an empty input (which would run a step over parameters nobody read).
def test_fd_input_reads_the_bytes_of_a_descriptor_up_to_the_limit_and_names_a_bad_descriptor() raises:
    var scratch = Scratch.new("hook-host-fd")
    var file = scratch.join("input")
    write_private(file, "hello".as_bytes())
    var whole = open_nofollow(file, False)
    var got = FdInput(whole.raw()).read_at_most(100)
    assert_equal(len(got), 5)
    var want = "hello".as_bytes()
    for i in range(5):
        assert_equal(got[i], want[i])
    assert_true(whole.raw() >= 0)
    var part = open_nofollow(file, False)
    var first = FdInput(part.raw()).read_at_most(3)
    assert_equal(len(first), 3)
    for i in range(3):
        assert_equal(first[i], want[i])
    assert_true(part.raw() >= 0)
    var none = open_nofollow(file, False)
    assert_equal(len(FdInput(none.raw()).read_at_most(0)), 0)
    assert_true(none.raw() >= 0)
    assert_equal(Int(FdInput.stdin().fd), 0)
    var raised = False
    try:
        _ = FdInput(Int32(-1)).read_at_most(10)
    except e:
        raised = True
        assert_equal(e, IoError.os(9))
    assert_true(raised)
    _ = scratch.path  # the directory goes with the last use of the Scratch: keep it until here
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here


# Proves the reboot each platform has: a systemd host reboots with `systemctl reboot` (the program, its one argument and the step's
# name), an OpenRC host with `reboot` and no argument, and a Mac has none, which says `RebootError.not_wired()` when asked. Nothing is
# run: the rebooters are only built. Catches a platform given another's reboot, and a Mac that would shut down a host it cannot
# reboot.
def test_the_rebooter_of_each_platform() raises:
    var systemd = _rebooter(PlatformKind.LINUX)
    assert_true(Bool(systemd.inner))
    assert_equal(String(systemd.inner.value().program), String(SYSTEMCTL))
    assert_equal(systemd.inner.value().what, "systemctl reboot")
    assert_equal(len(systemd.inner.value().args), 1)
    assert_equal(systemd.inner.value().args[0], "reboot")
    var openrc = _rebooter(PlatformKind.OPENRC)
    assert_true(Bool(openrc.inner))
    assert_equal(String(openrc.inner.value().program), String(REBOOT))
    assert_equal(openrc.inner.value().what, "reboot")
    assert_equal(len(openrc.inner.value().args), 0)
    var mac = _rebooter(PlatformKind.MACOS)
    assert_false(Bool(mac.inner))
    var raised = False
    try:
        mac.reboot()
    except e:
        raised = True
        assert_equal(e, RebootError.not_wired())
    assert_true(raised)


# Proves the Mac's run directory is the directory of the parameters file ("." for a bare name) and none for `-`, "" and "/". Catches
# a plan kept in the working directory, or in a directory of its own, so that the install's step cannot find what the cutover wrote.
def test_the_run_dir_is_the_directory_of_the_params_file() raises:
    assert_equal(run_dir_of("/run/hk/params.json").value(), "/run/hk")
    assert_equal(run_dir_of("params.json").value(), ".")
    assert_false(Bool(run_dir_of("-")))
    assert_false(Bool(run_dir_of("")))
    assert_false(Bool(run_dir_of("/")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
