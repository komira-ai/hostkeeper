# =============================================================================
# test_own_package_errors.mojo -- the reads of hostkeeper's own package that fail: a `target.json` that does not read, a version
# directory below a file, a `current` that is not a link, a step record that cannot be read, and the adoption's three reads.
# =============================================================================
#
# The Rust tests of crates/hostkeeper-daemon (tests/own_package_faults.rs and src/own_package_tests.rs) run the paths of
# src/own_package.rs that the order and the start reach; they have no test for the errors of the reads below, which the Rust returns as `Err(String)` and
# `io::Error::other`. These tests are written for the Mojo port (the coverage gate of the package), each against a host of the
# native rig (`NativeRig`) whose files are made unreadable.
#
# Not ported: none (nothing here is a port of a Rust test).
#
# Deviations from the Rust: the error of a read is compared with the text the same read gives when it is made directly
# (`read_target`, `placer().current`, `placer().store().load`, `ServiceName.parse`, `has_version`), so the test names the cause and
# not the wording of the file system. `adopt_service` is the adoption of a name that is not hostkeeper's (a name `adopt` never
# gives it), to reach the refusal of a name that is not a service name.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_steps._sys import join, mkdir_p, read_text
from hostkeeper_steps.record import RECORD_FILE
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.own_package import activate_pending, adopt, adopt_service, deferred_at, needs_activate
from hostkeeper_daemon.own_package_rules import has_version
from hostkeeper_daemon.target import read as read_target
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_native import NativeRig, V1, V2


# Writes the file `path` with `text`.
def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Proves `deferred_at` of a version directory whose `target.json` does not read is an error that carries the text of the read, and
# nothing is answered. Catches an unreadable `target.json` taken for a version with no entry, which would leave the switch to the old
# binary.
def test_a_target_json_that_does_not_read_is_an_error_of_the_deferral() raises:
    var nr = NativeRig.new("own-errors-target")
    var dir = nr.version_dir(V2)
    mkdir_p(dir)
    _put(join(dir, "target.json"), "{")
    var daemon = nr.daemon_at(V2)
    var want = String()
    try:
        _ = read_target(dir)
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the file does not read")
    var got = Optional[String]()
    try:
        _ = deferred_at(daemon.ctx, dir)
    except e:
        got = Optional[String](String(e))
    assert_true(Bool(got), "the deferral is an error")
    assert_equal(got.value(), want)


# Proves a version that is staged below a file where its service directory goes is not an own package to activate: `needs_activate`
# answers false and no error. Catches a path that cannot be looked at taken for a directory, or raised.
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def test_a_version_directory_below_a_file_needs_no_activate() raises:
    var nr = NativeRig.new("own-errors-below-file")
    _put(join(nr.rig.packages_dir, String(SELF_SERVICE)), "a file, not a service directory")
    var daemon = nr.daemon_at(V2)
    assert_false(needs_activate(daemon.ctx, V2))


# Proves `needs_activate` of a staged version whose `current` is not a link (a directory is there) is an error of kind other that
# carries the text of the placer's read of `current`. Catches a `current` that cannot be read taken for "names no version", which
# would activate over a link the host does not own.
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def test_a_current_that_is_not_a_link_is_an_error_of_needs_activate() raises:
    var nr = NativeRig.new("own-errors-current")
    var service_dir = join(nr.rig.packages_dir, String(SELF_SERVICE))
    mkdir_p(join(service_dir, V2))
    mkdir_p(join(service_dir, "current"))
    var daemon = nr.daemon_at(V2)
    var want = String()
    try:
        _ = daemon.ctx.placer().current(String(SELF_SERVICE))
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the read of current fails")
    var got = Optional[String]()
    try:
        _ = needs_activate(daemon.ctx, V2)
    except e:
        got = Optional[String](String(e))
    assert_true(Bool(got), "needs_activate is an error")
    assert_equal(got.value(), want)


# Proves the `activate` the record waits for is not run when the record cannot be read: `activate_pending` answers none and leaves
# the record as it is (the order path and the start say why). Catches an unreadable record taken for a record that waits, or
# rewritten.
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def test_an_activate_with_an_unreadable_record_is_none_and_leaves_the_record() raises:
    var nr = NativeRig.new("own-errors-record")
    var dir = join(nr.rig.state, String(SELF_SERVICE))
    mkdir_p(dir)
    var path = join(dir, String(RECORD_FILE))
    _put(path, "{")
    var daemon = nr.daemon_at(V2)
    var ended = activate_pending(daemon.ctx, name(String(SELF_SERVICE)))
    assert_false(Bool(ended))
    assert_equal(read_text(path), "{")


# Proves the adoption of a host whose `placed.json` cannot be read is an error that carries the text of the store's read, and
# adopts nothing. Catches an adoption that goes on over a record it could not read.
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def test_an_adoption_with_an_unreadable_placed_json_is_an_error() raises:
    var nr = NativeRig.new("own-errors-placed")
    _put(nr.rig.placed_record_path(), "{")
    var daemon = nr.daemon_at(V1)
    var want = String()
    try:
        _ = daemon.ctx.placer().store().load()
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the record does not read")
    var got = Optional[String]()
    try:
        _ = adopt(daemon.ctx)
    except e:
        got = Optional[String](String(e))
    assert_true(Bool(got), "the adoption is an error")
    assert_equal(got.value(), want)


# Proves the adoption of a name that is not a service name is an error carrying the text of the name's refusal. Catches a name
# that cannot be parsed passed on to the installer.
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def test_an_adoption_of_a_name_that_is_not_a_service_name_is_an_error() raises:
    var nr = NativeRig.new("own-errors-name")
    var daemon = nr.daemon_at(V1)
    var bad = String("Not A Service")
    var want = String()
    try:
        _ = ServiceName.parse(bad)
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the name is refused")
    var got = Optional[String]()
    try:
        _ = adopt_service(daemon.ctx, bad)
    except e:
        got = Optional[String](String(e))
    assert_true(Bool(got), "the adoption is an error")
    assert_equal(got.value(), want)


# Proves the adoption of a host whose packages directory of hostkeeper is a file (it cannot be listed for a version) is an error
# carrying the text of the listing's failure. Catches a directory that cannot be listed taken for one with no version, which would
# adopt a package over a host it cannot account for.
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def test_an_adoption_with_an_unlistable_package_directory_is_an_error() raises:
    var nr = NativeRig.new("own-errors-listing")
    var packaged = join(nr.rig.packages_dir, String(SELF_SERVICE))
    _put(packaged, "a file, not a directory")
    var daemon = nr.daemon_at(V1)
    var want = String()
    try:
        _ = has_version(packaged)
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the listing fails")
    var got = Optional[String]()
    try:
        _ = adopt(daemon.ctx)
    except e:
        got = Optional[String](String(e))
    assert_true(Bool(got), "the adoption is an error")
    assert_equal(got.value(), want)
    assert_true(nr.root().byte_length() > 0, "the host is kept until here")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
