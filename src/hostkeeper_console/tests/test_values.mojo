# =============================================================================
# test_values.mojo -- the equality and printed forms of the package's small value types.
# =============================================================================
#
# Ports: nothing by name. The Rust types derive `PartialEq` and `Debug`, so their tests compare them freely; the Mojo ones write
# these by hand, and each comparison that differs and each printed form is tested here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.secret import SecretError

from hostkeeper_console.bmc_types import BmcError, BootDevice, BootFlags, Step
from hostkeeper_console.credential import CredentialError
from hostkeeper_console.ipmi import DeviceError
from hostkeeper_console.operators import OperatorsError
from hostkeeper_console.read_error import ReadError
from hostkeeper_console.session import Attachment, AttachRefused, Kind, Session, SessionId
from hostkeeper_console.targets import TargetsError


def _io() -> ReadError:
    return ReadError.io(String("--f"), String("entity not found"))


def _session(attachment: Optional[Attachment]) -> Session:
    return Session(SessionId.filled(1), "node-01", Kind.SERIAL, "alice", 1000, 5, "boot order", attachment)


# Proves: every step of a failed BMC call prints as the Rust name of the step, and a failure at one step is not a failure at
# another, nor a failure of another kind.
# Catches: a failure reported at the wrong step, which sends the operator to the wrong command.
def test_a_failed_step_prints_its_name_and_differs_from_another() raises:
    var names = String("Start MacRead PowerStatus PowerCommand BootDevice BootFlags PayloadStatus").split(" ")
    var steps = List[Step]()
    steps.append(Step.START)
    steps.append(Step.MAC_READ)
    steps.append(Step.POWER_STATUS)
    steps.append(Step.POWER_COMMAND)
    steps.append(Step.BOOT_DEVICE)
    steps.append(Step.BOOT_FLAGS)
    steps.append(Step.PAYLOAD_STATUS)
    for i in range(len(steps)):
        assert_equal(String(steps[i]), String(names[i]))
        assert_equal(String(BmcError.failed(steps[i])), String("bmc_failed at ", names[i]))
    assert_true(BmcError.failed(Step.START) != BmcError.failed(Step.MAC_READ))
    assert_true(BmcError.failed(Step.START) != BmcError(BmcError.BUSY))
    assert_true(BmcError(BmcError.BUSY) == BmcError(BmcError.BUSY))


# Proves: boot flags differ by the device, the bits and whether a device is named at all.
# Catches: flags that compare equal when the device differs, so a wrong boot device would pass as the asked one.
def test_boot_flags_differ_by_each_part() raises:
    var disk = BootFlags(Optional[BootDevice](BootDevice.DISK), True, False)
    assert_true(disk == BootFlags(Optional[BootDevice](BootDevice.DISK), True, False))
    assert_true(disk != BootFlags(Optional[BootDevice](BootDevice.PXE), True, False))
    assert_true(disk != BootFlags(Optional[BootDevice](), True, False))
    assert_true(disk != BootFlags(Optional[BootDevice](BootDevice.DISK), False, False))
    assert_true(disk != BootFlags(Optional[BootDevice](BootDevice.DISK), True, True))


# Proves: a device error prints as its cause, and the errors of the console files are equal only when their kind, text and cause
# are; a file error with a cause is not one without.
# Catches: two errors of different files or causes compared equal, which a test of the coordinator's start would not notice.
def test_file_errors_are_equal_only_when_every_part_is() raises:
    assert_equal(String(DeviceError("broken pipe")), "broken pipe")
    assert_true(OperatorsError.repeated("a") == OperatorsError.repeated("a"))
    assert_true(OperatorsError.repeated("a") != OperatorsError.repeated("b"))
    assert_true(OperatorsError.repeated("a") != OperatorsError.parse("a"))
    assert_true(OperatorsError.of_read(_io()) == OperatorsError.of_read(_io()))
    assert_true(
        OperatorsError(OperatorsError.READ, "t") != OperatorsError(OperatorsError.READ, "t", Optional[ReadError](_io()))
    )
    assert_true(OperatorsError.of_read(_io()) != OperatorsError.of_read(ReadError.not_text(String("--f"))))
    assert_true(TargetsError.of_read(_io()) == TargetsError.of_read(_io()))
    assert_true(TargetsError.of_read(_io()) != TargetsError.of_read(ReadError.not_text(String("--f"))))
    assert_true(TargetsError(TargetsError.READ, "t") != TargetsError(TargetsError.READ, "t", Optional[ReadError](_io())))
    assert_true(TargetsError(TargetsError.PARSE, "t") == TargetsError(TargetsError.PARSE, "t"))
    assert_true(TargetsError(TargetsError.PARSE, "t") != TargetsError(TargetsError.PARSE, "u"))
    var plain = CredentialError(CredentialError.PARSE, "t")
    assert_true(plain == CredentialError(CredentialError.PARSE, "t"))
    assert_true(plain != CredentialError(CredentialError.USER, "t"))
    assert_true(plain != CredentialError(CredentialError.PARSE, "u"))
    assert_true(plain != CredentialError(CredentialError.PARSE, "t", Optional[SecretError](), Optional[ReadError](_io())))
    assert_true(
        CredentialError(CredentialError.READ, "t", Optional[SecretError](), Optional[ReadError](_io()))
        != CredentialError(CredentialError.READ, "t", Optional[SecretError](), Optional[ReadError](ReadError.not_text(String("--f"))))
    )
    assert_true(CredentialError.of_read(_io()) == CredentialError.of_read(_io()))


# Proves: an attachment and a session are equal only when every part is, an attached session is not an unattached one, and the
# refusals of an attach print as their Rust names.
# Catches: sessions compared equal across an attachment, which a test of the attach rules would not notice.
def test_sessions_and_attachments_are_equal_only_when_every_part_is() raises:
    assert_true(Attachment(1, 2, 3) == Attachment(1, 2, 3))
    assert_true(Attachment(1, 2, 3) != Attachment(1, 2, 4))
    assert_true(Attachment(1, 2, 3) != Attachment(0, 2, 3))
    var plain = _session(Optional[Attachment]())
    assert_true(plain == _session(Optional[Attachment]()))
    assert_true(plain != _session(Optional[Attachment](Attachment(1, 2, 3))))
    assert_true(_session(Optional[Attachment](Attachment(1, 2, 3))) != plain)
    assert_true(
        _session(Optional[Attachment](Attachment(1, 2, 3))) != _session(Optional[Attachment](Attachment(1, 2, 4)))
    )
    assert_true(
        _session(Optional[Attachment](Attachment(1, 2, 3))) == _session(Optional[Attachment](Attachment(1, 2, 3)))
    )
    assert_equal(String(AttachRefused.NO_SESSION), "NoSession")
    assert_equal(String(AttachRefused.NOT_OPENER), "NotOpener")
    assert_equal(String(AttachRefused.ATTACHED), "Attached")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
