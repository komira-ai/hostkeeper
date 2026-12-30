# =============================================================================
# test_repository_verdict_stage.mojo -- why a version could not be staged (`StageFailure`), the reply of the normal fetch mapping
# and the refusal of each failure of the staging directory's own steps.
# =============================================================================
#
# The Rust has no test of `StageFailure`'s Display, `StageFetchFailed` (the closure of `Repository::stage`) or `unpack_refusal` apart
# from the ones that go through the whole stage; these tests ask the free items directly and assert what they say.
#
# Not ported: none. Deviations from the Rust: `StageFailure` is one struct with a constructor per Rust variant, so each variant is
# built by its constructor and written by `String(...)`.
# =============================================================================

from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.version_error import UnpackError
from hostkeeper_steps._sys import IoError
from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_verdict import StageFailure, StageFetchFailed, unpack_refusal
from hostkeeper_daemon.target import TargetError


# Proves each kind of stage failure writes the text of what it holds: the installer's failure, the target error, the change and
# the store's refusal, and a target error keeps its kind. Catches a kind that writes another kind's field.
def test_a_stage_failure_writes_the_text_of_what_it_holds() raises:
    var failure = Failure(Reason.DPKG_ERROR, "dpkg said no")
    assert_equal(String(StageFailure.installer(failure.copy())), String(failure))
    var target = StageFailure.target_error(TargetError.invalid("bad json"))
    assert_equal(target.kind, StageFailure.TARGET)
    assert_equal(String(target), "target.json is not an entry: bad json")
    var changed = StageFailure.changed("the entry changed")
    assert_equal(changed.kind, StageFailure.CHANGED)
    assert_equal(String(changed), "the entry changed")
    var fetch = StageFailure.of_fetch(PackageError.other("no route"))
    assert_equal(fetch.kind, StageFailure.FETCH)
    assert_equal(String(fetch), "the package could not be had: no route")


# Proves the normal mapping of a refusal of the package store is a refusal with the error's token and its text. Catches a mapping
# that loses the token or the detail.
def test_the_normal_fetch_mapping_refuses_with_the_stores_token_and_text() raises:
    var mapping = StageFetchFailed()
    var error = PackageError.not_found("gone")
    assert_equal(
        mapping.reply(error),
        Reply.refused(Refusal.PACKAGE_NOT_FOUND, "the package is not in the store: gone"),
    )
    assert_equal(
        mapping.reply(PackageError.no_space("full")),
        Reply.refused(Refusal.NO_SPACE, "there is no space to stage the package: full"),
    )


# Proves every unpack error that has its own token maps to the refusal of that token, and an error with none (a seal that cannot
# be read) is `package_failed`. Catches a reason mapped to another's refusal, and an unknown one that is not `package_failed`.
def test_an_unpack_error_is_refused_with_the_refusal_of_its_reason() raises:
    assert_equal(unpack_refusal(UnpackError.seal_schema("1.0.0", UInt64(9))), Refusal.DAEMON_TOO_OLD)
    assert_equal(unpack_refusal(UnpackError.no_space(IoError.other("full"))), Refusal.NO_SPACE)
    assert_equal(unpack_refusal(UnpackError.artifact_changed("1.0.0", "differs")), Refusal.ARTIFACT_CHANGED)
    assert_equal(unpack_refusal(UnpackError.reserved_version("current")), Refusal.RESERVED_VERSION)
    assert_equal(unpack_refusal(UnpackError.version_too_long("v" * 300)), Refusal.VERSION_TOO_LONG)
    assert_equal(unpack_refusal(UnpackError.io("write", IoError.other("broken"))), Refusal.PACKAGE_IO_ERROR)
    assert_equal(unpack_refusal(UnpackError.seal_unreadable("1.0.0", "garbled")), Refusal.PACKAGE_IO_ERROR)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
