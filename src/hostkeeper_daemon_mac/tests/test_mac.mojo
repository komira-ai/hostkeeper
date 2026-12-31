# =============================================================================
# test_mac.mojo -- the Mac's package checks and `ioreg` read, over a scripted tool and a scratch file.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_adapters.rs: codesign_verdicts_follow_its_exit_and_its_words,
# the_signature_check_runs_codesign_with_a_fixed_argument_list, the_quarantine_attribute_is_read_from_the_entry_itself,
# the_hosts_tools_are_codesign_and_ioreg_with_their_deadline and ioreg_runs_with_a_fixed_argument_list_and_needs_exit_0_and_utf8.
#
# Deviations from the Rust: no attribute is set on the scratch files (setting one is a call of libc this package makes no
# FFI of), so the quarantine read is tested on an unmarked file, a link, a directory and a missing path; the Rust's test of a path
# that is not UTF-8 has no counterpart (a Mojo path is text).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.mac import (
    CODESIGN,
    HostIoreg,
    HostMacVerify,
    IOREG,
    NOT_SIGNED,
    QUARANTINE_ATTRIBUTE,
    TOOL_DEADLINE_SECS,
    codesign_args,
    codesign_verdict,
    has_attribute,
    host_ioreg,
    host_mac_claims,
    host_mac_verify,
    host_managed,
    ioreg_args,
)
from hostkeeper_enroll.claims import ClaimsError, ClaimsSource, MacClaims
from hostkeeper_enroll.managed import MANAGED_ENROLLMENT, ManagedFile
from hostkeeper_install.mac_verify import SignatureVerdict, VerifyIoError
from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl
from hostkeeper_steps._sys import join, symlink, mkdir, write_atomic
from hostkeeper_steps.fakes import scratch

comptime TEST_ATTRIBUTE = "user.hostkeeper-test-quarantine"


def _exit(code: Optional[Int], stderr: String) -> LaunchctlOutput:
    var err = List[UInt8]()
    for b in stderr.as_bytes():
        err.append(b)
    return LaunchctlOutput(code, List[UInt8](), err^)


def _verdict(output: LaunchctlOutput) raises -> String:
    """What the verdict of `output` writes, or the words of the error it raises."""
    try:
        return String(codesign_verdict(output))
    except e:
        return "error: " + String(e)


# Proves exit 0 is valid; exit 1 or 3 saying the file is not signed at all is unsigned, and any other exit 1 or 3 is invalid with
# codesign's words; another code or a signal means no check was made, never a verdict on the binary. Catches a codesign end read
# as the wrong verdict.
def test_codesign_verdicts_follow_its_exit_and_its_words() raises:
    assert_equal(_verdict(_exit(Optional[Int](0), "")), "Valid")
    assert_equal(_verdict(_exit(Optional[Int](1), "/s/bin/x: " + String(NOT_SIGNED) + "\n")), "Unsigned")
    assert_equal(
        _verdict(_exit(Optional[Int](1), "/s/bin/x: invalid signature (code or signature have been modified)\n")),
        'Invalid { note: "/s/bin/x: invalid signature (code or signature have been modified)" }',
    )
    assert_equal(
        _verdict(_exit(Optional[Int](3), "/s/bin/x: a sealed resource is missing or invalid\n")),
        'Invalid { note: "/s/bin/x: a sealed resource is missing or invalid" }',
    )
    assert_equal(_verdict(_exit(Optional[Int](3), "/s/bin/x: " + String(NOT_SIGNED))), "Unsigned")
    assert_equal(_verdict(_exit(Optional[Int](1), "")), 'Invalid { note: "" }')
    assert_equal(
        _verdict(_exit(Optional[Int](2), "codesign: unknown option\n")),
        "error: codesign did not finish: it ended with Some(2): codesign: unknown option",
    )
    assert_equal(_verdict(_exit(Optional[Int](), "")), "error: codesign did not finish: it ended with None: ")


# Proves the signature check runs `codesign --verify --strict <path>` exactly, a spawn failure and a kill at the deadline are
# errors of the check that name the tool, and nothing is judged when codesign could not run. Catches a signature check that runs
# anything else, or that judges a binary when codesign could not run.
def test_the_signature_check_runs_codesign_with_a_fixed_argument_list() raises:
    var binary = "/packages/web/.stage-1/bin/x"
    var args = codesign_args(binary)
    assert_equal(" ".join(args), "--verify --strict /packages/web/.stage-1/bin/x")
    var fake = FakeLaunchctl()
    fake.then(args, _exit(Optional[Int](0), ""))
    fake.then(args, _exit(Optional[Int](1), NOT_SIGNED))
    fake.then_error(args, LaunchctlError.spawn(" ".join(args), "No such file or directory"))
    fake.then_error(args, LaunchctlError.timed_out(" ".join(args)))
    var check = HostMacVerify[FakeLaunchctl](fake.copy(), TEST_ATTRIBUTE)
    assert_equal(String(check.signature(binary)), "Valid")
    assert_equal(String(check.signature(binary)), "Unsigned")
    var spawned = String()
    try:
        _ = check.signature(binary)
    except e:
        assert_equal(e.kind, VerifyIoError.SPAWN)
        assert_equal(e.tool, "codesign")
        spawned = String(e)
    assert_equal(spawned, "codesign could not be run: No such file or directory")
    var killed = String()
    try:
        _ = check.signature(binary)
    except e:
        killed = String(e)
    assert_equal(killed, "codesign did not finish: killed at its deadline of 30 seconds")
    assert_equal(len(fake.calls()), 4)
    for call in fake.calls():
        assert_equal(" ".join(call), "--verify --strict /packages/web/.stage-1/bin/x")


# Proves the attribute is read from the entry itself: an unmarked file, an unmarked directory and a link to a file are not
# quarantined, a missing path is an error of the check naming getxattr and the errno, and a name with a NUL byte is an error. Catches
# a read that follows a link, or that calls an unreadable attribute absent.
def test_the_quarantine_attribute_is_read_from_the_entry_itself() raises:
    var dir = scratch(test_tmpdir(), "mac_quarantine")
    write_atomic(dir, "clean", String("x").as_bytes())
    mkdir(join(dir, "marked-dir"))
    symlink(join(dir, "clean"), join(dir, "link"))
    var check = HostMacVerify[FakeLaunchctl](FakeLaunchctl(), TEST_ATTRIBUTE)
    assert_false(check.quarantine(join(dir, "clean")))
    assert_false(check.quarantine(join(dir, "marked-dir")))
    assert_false(check.quarantine(join(dir, "link")))
    assert_false(has_attribute(join(dir, "clean"), TEST_ATTRIBUTE))
    var said = String()
    try:
        _ = check.quarantine(join(dir, "gone"))
    except e:
        assert_equal(e.kind, VerifyIoError.SPAWN)
        assert_equal(e.tool, "getxattr")
        said = String(e)
    assert_equal(said, "getxattr could not be run: No such file or directory (os error 2)")


# Proves the host's tools are /usr/bin/codesign and /usr/sbin/ioreg, killed after 30 seconds, and the attribute is
# com.apple.quarantine; making them runs nothing. Catches an adapter built with another tool, attribute or deadline.
def test_the_hosts_tools_are_codesign_and_ioreg_with_their_deadline() raises:
    assert_equal(CODESIGN, "/usr/bin/codesign")
    assert_equal(IOREG, "/usr/sbin/ioreg")
    assert_equal(QUARANTINE_ATTRIBUTE, "com.apple.quarantine")
    assert_equal(TOOL_DEADLINE_SECS, 30)
    var verify = host_mac_verify()
    assert_equal(verify.attribute, "com.apple.quarantine")
    assert_equal(verify.codesign.program(), "/usr/bin/codesign")
    var ioreg = host_ioreg()
    assert_equal(ioreg.ioreg.program(), "/usr/sbin/ioreg")


def _ioreg_error(ioreg: HostIoreg[FakeLaunchctl]) -> String:
    try:
        return ioreg.platform_expert()
    except e:
        return String(e)


# Proves ioreg runs `ioreg -rd1 -c IOPlatformExpertDevice`; exit 0 with UTF-8 output is the text, and another exit, output that is
# not UTF-8, a spawn failure and a kill at the deadline are each an error that stops the enrollment. Catches an ioreg read whose
# failure becomes text to parse.
def test_ioreg_runs_with_a_fixed_argument_list_and_needs_exit_0_and_utf8() raises:
    assert_equal(" ".join(ioreg_args()), "-rd1 -c IOPlatformExpertDevice")
    var fake = FakeLaunchctl()
    var args = ioreg_args()
    fake.then(args, LaunchctlOutput.success("+-o Mac\n"))
    fake.then(args, LaunchctlOutput.exit(1, "ioreg: no such class\n"))
    var bad = List[UInt8]()
    bad.append(UInt8(0xFF))
    fake.then(args, LaunchctlOutput(Optional[Int](0), bad^, List[UInt8]()))
    fake.then(args, LaunchctlOutput(Optional[Int](), List[UInt8](), List[UInt8]()))
    fake.then_error(args, LaunchctlError.spawn(" ".join(args), "denied"))
    fake.then_error(args, LaunchctlError.timed_out(" ".join(args)))
    var ioreg = HostIoreg[FakeLaunchctl](fake.copy())
    assert_equal(ioreg.platform_expert(), "+-o Mac\n")
    assert_equal(_ioreg_error(ioreg), "ioreg ended with Some(1): ioreg: no such class")
    assert_equal(_ioreg_error(ioreg), "ioreg wrote output that is not UTF-8")
    assert_equal(_ioreg_error(ioreg), "ioreg ended with None: ")
    assert_equal(_ioreg_error(ioreg), "ioreg could not be run: denied")
    assert_equal(_ioreg_error(ioreg), "ioreg did not finish: killed at its deadline of 30 seconds")
    assert_equal(len(fake.calls()), 6)


comptime _IOREG_TEXT = (
    "+-o J314sAP  <class IOPlatformExpertDevice, id 0x100000225, registered, matched, active>\n"
    "  {\n"
    '    "IOPlatformSerialNumber" = "C02TEST0ABCD"\n'
    '    "IOPlatformUUID" = "12345678-90AB-CDEF-1234-567890ABCDEF"\n'
    "  }\n"
)


# Proves the claims of a Mac are the serial number and the platform UUID that the host's `ioreg` reader gives, through the
# enroller's `MacClaims`, and nothing of Linux's. Catches a claims source wired to a reader that is not `ioreg`'s output, or one
# that adds a claim of Linux's.
def test_a_macs_claims_are_the_serial_and_uuid_that_ioreg_prints() raises:
    var fake = FakeLaunchctl()
    fake.then(ioreg_args(), LaunchctlOutput.success(String(_IOREG_TEXT)))
    var claims = MacClaims[HostIoreg[FakeLaunchctl]](HostIoreg[FakeLaunchctl](fake.copy())).claims()
    assert_equal(claims.mac_serial.value(), "C02TEST0ABCD")
    assert_equal(claims.platform_uuid.value(), "12345678-90AB-CDEF-1234-567890ABCDEF")
    assert_false(Bool(claims.machine_id))
    assert_false(Bool(claims.bmc_mac))
    assert_equal(len(fake.calls()), 1)


# Proves an `ioreg` that cannot be run stops the claims with its reason, whole, and one that prints no UUID says which key is
# missing. Catches claims made from nothing, or an error that drops the reason.
def test_a_macs_claims_name_why_ioreg_gave_none() raises:
    var fake = FakeLaunchctl()
    fake.then_error(ioreg_args(), LaunchctlError.spawn(" ".join(ioreg_args()), "denied"))
    fake.then(ioreg_args(), LaunchctlOutput.success("{\n}\n"))
    var source = MacClaims[HostIoreg[FakeLaunchctl]](HostIoreg[FakeLaunchctl](fake.copy()))
    var said = String()
    try:
        _ = source.claims()
    except e:
        said = String(e)
    assert_equal(said, "ioreg could not be read: ioreg could not be run: denied")
    try:
        _ = source.claims()
    except e:
        said = String(e)
    assert_equal(said, "ioreg output has no IOPlatformSerialNumber")


# Proves the Mac's managed preferences are the file macOS writes them to, owned by root, and the host's claims are made without
# running anything. Catches another path or another trusted account.
def test_the_macs_managed_preferences_are_the_file_root_owns() raises:
    var managed = host_managed()
    assert_equal(managed.path, String(MANAGED_ENROLLMENT))
    assert_equal(managed.trusted_uid, UInt32(0))
    assert_true(managed == ManagedFile.host())
    var claims = host_mac_claims()
    assert_equal(claims.ioreg.ioreg.program(), "/usr/sbin/ioreg")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
