# =============================================================================
# test_env_edges.mojo -- the host of one repository-installer test (`fakes_env`) where the installer tests do not reach it: the
# helpers that expect a step to be refused and say so when it is not, the readers of the host's files over a path that cannot be
# looked at, and the snapshot of what a host holds.
# =============================================================================
#
# New in the Mojo port (the Rust fakes, tests/support, are not measured and have no test of their own): these hold the fakes to
# the behaviour the ported tests rely on, so a fake that drifts fails here and not in a test about the installer.
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.fakes_env import (
    PACKAGE,
    REMOVE_SECS,
    RUN1,
    RUN3,
    SERVICE,
    V1,
    Env,
    exists,
    index_of,
    is_link,
    listing,
    mdm_deb,
    mode_of,
    order,
    service,
    write,
)


def _taken(said: String, wanted: String) raises:
    assert_equal(said, wanted)


# Proves each refusal helper says so when the step it was asked to refuse succeeds: the stage, the read of a pin, the activate,
# the remove, the retire and the drift check. Catches a helper that returns a failure it never saw, or none.
def test_a_refusal_helper_given_a_step_that_succeeds_says_so() raises:
    var env = Env("edge-env-taken")
    var planned = env.staged(mdm_deb(V1), RUN3())
    var said = String()
    try:
        _ = env.stage_into_refusal(planned.order, env.staging())
    except e:
        said = String(e)
    _taken(said, "taken: the stage succeeded")
    try:
        _ = env.pin_of_refusal(planned.order)
    except e:
        said = String(e)
    _taken(said, "taken: the pin was read")
    try:
        _ = env.activate_refusal(planned.order, planned.dir)
    except e:
        said = String(e)
    _taken(said, "taken: the activate succeeded")
    try:
        _ = env.drift_refusal(service(SERVICE), PACKAGE, 5)
    except e:
        said = String(e)
    _taken(said, "taken: the drift was read")
    try:
        _ = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    except e:
        said = String(e)
    _taken(said, "taken: the remove succeeded")
    try:
        _ = env.retire_refusal(planned.dir)
    except e:
        said = String(e)
    _taken(said, "taken: the retire succeeded")


# Proves a stage result says which of its two ends it is: the staged version of one refused is an error that carries the failure,
# and the refusal of one that staged is an error. Catches a result that answers the end it does not have.
def test_a_stage_result_answers_only_the_end_it_has() raises:
    var env = Env("edge-env-result")
    var good = env.stage(env.publish(mdm_deb(V1)))
    _ = good.ok()
    var said = String()
    try:
        _ = good.refusal()
    except e:
        said = String(e)
    assert_equal(said, "taken: the version staged")
    var bad = env.stage(order(mdm_deb("9.9.9-1"), RUN1()))
    _ = bad.refusal()
    try:
        _ = bad.ok()
    except e:
        said = String(e)
    assert_true(said.startswith("the version does not stage: "), said)


# Proves the readers of the host's files answer a path below a file as nothing there, and a listing of a directory that is not
# there as empty; and that a mode or a log line that is not there is an error. Catches a reader that raises where the Rust reads
# nothing, or answers where there is nothing.
def test_the_hosts_readers_answer_a_path_that_cannot_be_looked_at() raises:
    var dir = scratch(test_tmpdir(), "edge-env-readers")
    write(join(dir, "plain"), "x")
    assert_false(exists(join(dir, "plain/below")))
    assert_false(is_link(join(dir, "plain/below")))
    assert_equal(len(listing(join(dir, "absent"))), 0)
    var said = String()
    try:
        _ = mode_of(join(dir, "absent"))
    except e:
        said = String(e)
    assert_equal(said, join(dir, "absent") + ": No such file or directory (os error 2)")
    var log: List[String] = ["a", "b"]
    assert_equal(index_of(log, "b"), 1)
    try:
        _ = index_of(log, "c")
    except e:
        said = String(e)
    assert_equal(said, "not in the log: c")


# Proves two snapshots of a host are equal only when the packages, the root and each record are, and that a record of a service
# is found in a snapshot or is none. Catches an equality that ignores a record, or a lookup that answers another service's.
def test_snapshots_differ_by_packages_root_and_records() raises:
    var env = Env("edge-env-snapshot")
    var empty = env.snapshot()
    assert_true(empty == env.snapshot())
    assert_false(Bool(empty.record_of(SERVICE)))
    _ = env.installed(mdm_deb(V1), RUN3())
    var after = env.snapshot()
    assert_true(after != empty)
    assert_true(after.record_of(SERVICE).value().package == PACKAGE)
    assert_false(Bool(after.record_of("other")))
    write(join(env.dirs.root, "extra"), "x")
    assert_true(env.snapshot() != after)
    var again = env.snapshot()
    assert_true(again == env.snapshot())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
