# =============================================================================
# test_close.mojo -- the close codes and reason tokens of a console stream (close.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/close_tests.rs): each_cause_has_its_code_and_token.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_console.bmc_types import BmcError, Step
from hostkeeper_console.close import Close


# Proves: every cause has its own code, 4001 to 4013 in order, and its own token, as the design's section 12 lists them (4013
# `bmc_failed` beside them); each BMC error closes with its cause, and the token of the error is the token of its cause.
# Catches: a code renumbered or two causes sharing one, which a page would show as the wrong reason, and a BMC error closing with
# another's code.
def test_each_cause_has_its_code_and_token() raises:
    var tokens = List[String]()
    tokens.append("device_unreachable")
    tokens.append("bmc_sol_busy")
    tokens.append("bmc_busy")
    tokens.append("bmc_auth_failed")
    tokens.append("idle")
    tokens.append("total_limit")
    tokens.append("closed_by_operator")
    tokens.append("token_revoked")
    tokens.append("address_mismatch")
    tokens.append("coordinator_stopping")
    tokens.append("mac_screen_sharing_off")
    tokens.append("mac_unreachable_or_asleep")
    tokens.append("bmc_failed")
    var all = Close.all()
    assert_equal(len(all), 13)
    for i in range(13):
        assert_equal(all[i].code(), 4001 + i)
        assert_equal(all[i].token(), tokens[i])
        assert_equal(String(all[i]), tokens[i])
    assert_true(Close.COORDINATOR_STOPPING.code() == 4010)

    var errors = List[BmcError]()
    errors.append(BmcError(BmcError.UNREACHABLE))
    errors.append(BmcError(BmcError.SOL_BUSY))
    errors.append(BmcError(BmcError.BUSY))
    errors.append(BmcError(BmcError.AUTH_FAILED))
    errors.append(BmcError(BmcError.ADDRESS_MISMATCH))
    errors.append(BmcError.failed(Step.PAYLOAD_STATUS))
    var causes = List[Close]()
    causes.append(Close.DEVICE_UNREACHABLE)
    causes.append(Close.BMC_SOL_BUSY)
    causes.append(Close.BMC_BUSY)
    causes.append(Close.BMC_AUTH_FAILED)
    causes.append(Close.ADDRESS_MISMATCH)
    causes.append(Close.BMC_FAILED)
    for i in range(len(errors)):
        assert_true(Close.of_bmc(errors[i]) == causes[i])
        assert_true(String(errors[i]).startswith(Close.of_bmc(errors[i]).token()), String(errors[i]))
    assert_true(Close.IDLE != Close.TOTAL_LIMIT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
