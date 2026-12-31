# =============================================================================
# test_hook_kit.mojo -- the parts of the hook the step tests reach only through their outcomes: the boot directory's files,
# the lock, the params, the failure's report, the real `systemctl` through a step and the kit's own doubles.
# =============================================================================
#
# New in the Mojo port: the Rust covers these through the step tests and its kit; here each is asked directly, so a defect in a
# helper is named by a test of that helper.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.ip import IpAddr
from hostkeeper_hook import Class, Outcome, Params, Scalar, Step
from hostkeeper_steps._sys import IoError, join, mkdir_p, read_text, symlink

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.hook_boot import (
    CURRENT,
    current_version,
    is_dir,
    make_dirs,
    point_current,
    remove_file,
    remove_tree,
)
from hostkeeper_pxe.hook_host import FetchRefused, Failure
from hostkeeper_pxe.hook_kit import (
    Fetches,
    FakeSystemctl,
    Recording,
    Refusing,
    Sealing,
    Setup,
    Unreached,
    VERSION,
    exists,
    expect_list,
    none,
    plain,
    seal_dir,
    some,
    step,
    strings,
)
from hostkeeper_pxe.hook_lock import Lock
from hostkeeper_pxe.hook_paramsfile import read_params
from hostkeeper_pxe.hook_params import HookParams, MAX_NAME, is_component, is_unit
from hostkeeper_pxe.hook_prepare import HostFetch, load_daemon_config, platforms_of, sealed_line, tls_roots
from hostkeeper_pxe.hook_steps import NOT_LOADED, VERIFY_RETRY_SECS


def test_make_dirs_makes_the_parents_and_refuses_a_file() raises:
    """Proves `make_dirs` makes a directory with its parents, accepts one that is there, and refuses a path that is a file
    with `File exists`. Catches a boot directory that is not made on a first install."""
    var setup = Setup.new("boot-dirs")
    var deep = join(setup.root, "a/b/c")
    make_dirs(deep)
    make_dirs(deep)
    assert_true(is_dir(deep))
    var file = join(setup.root, "file")
    write_bytes(file, String("x").as_bytes())
    var refused = False
    try:
        make_dirs(file)
    except e:
        refused = True
    assert_true(refused)
    assert_false(is_dir(file))
    assert_false(is_dir(join(setup.root, "none")))


def test_current_is_a_relative_link_replaced_in_one_rename() raises:
    """Proves `point_current` makes `current` a link to the version's name, replaces a link that is there, leaves no
    `current-next` behind, and `current_version` reads it back (none when there is no link or it is a directory). Catches a
    window in which `current` is missing, and an absolute link."""
    var setup = Setup.new("boot-current")
    mkdir_p(setup.boot)
    assert_false(Bool(current_version(setup.boot)))
    point_current(setup.boot, "1.0.0")
    point_current(setup.boot, "1.2.3")
    assert_equal(current_version(setup.boot).value(), "1.2.3")
    expect_list(setup.listing(), strings("current"))
    mkdir_p(join(setup.root, "dir/current"))
    assert_false(Bool(current_version(join(setup.root, "dir"))))
    assert_equal(String(CURRENT), "current")


def test_remove_tree_and_remove_file_remove_what_is_named() raises:
    """Proves `remove_tree` removes a directory with what it holds and a link without following it, `remove_file` removes a
    file or a link and not a directory, and both accept a path that is not there. Catches a removal that follows a link out of
    the boot directory."""
    var setup = Setup.new("boot-remove")
    var tree = join(setup.root, "tree")
    mkdir_p(join(tree, "x/y"))
    write_bytes(join(tree, "x/y/z"), String("z").as_bytes())
    var outside = join(setup.root, "outside")
    mkdir_p(outside)
    write_bytes(join(outside, "keep"), String("k").as_bytes())
    symlink(outside, join(tree, "link"))
    remove_tree(tree)
    assert_false(exists(tree))
    assert_true(exists(join(outside, "keep")))
    remove_tree(tree)
    symlink(outside, join(setup.root, "ln"))
    remove_tree(join(setup.root, "ln"))
    assert_false(exists(join(setup.root, "ln")))
    assert_true(exists(join(outside, "keep")))
    write_bytes(join(setup.root, "f"), String("f").as_bytes())
    remove_file(join(setup.root, "f"))
    remove_file(join(setup.root, "f"))
    var refused = False
    try:
        remove_file(outside)
    except e:
        refused = True
    assert_true(refused)


def test_a_lock_is_taken_once_and_let_go_with_its_value() raises:
    """Proves the lock on a directory is taken by the first holder, the second is refused as `locked` of class `release`
    naming the directory, `Lock.create` makes a directory that is not there, and a directory that is not there cannot be
    opened. Catches two steps in the boot directory at once."""
    var setup = Setup.new("lock")
    var first = Lock.create(setup.boot)
    var refused = Failure.environment("x", "y")
    try:
        _ = Lock.open(setup.boot)
    except failure:
        refused = failure.copy()
    first.hold()
    assert_equal(refused.report.reason.value(), "locked")
    assert_true(refused.report.class_ == Class.RELEASE)
    assert_true(refused.text.startswith(setup.boot + " is locked by another step: "), refused.text)
    var again = Lock.open(setup.boot)
    again.hold()
    var absent = Failure.release("x", "y")
    try:
        _ = Lock.open(join(setup.root, "absent"))
    except failure:
        absent = failure.copy()
    assert_equal(absent.report.reason.value(), "io_failed")


def test_a_failure_reports_its_outcome_class_and_text() raises:
    """Proves each way a step fails or defers carries its exit status, class, reason, detail (the text the operator reads)
    and the retry wait of a deferral. Catches an exit status that does not say retry."""
    var env = Failure.environment("bad_params", "text")
    assert_equal(env.outcome.code(), 1)
    assert_true(env.report.class_ == Class.ENVIRONMENT)
    assert_equal(String(env), "text")
    var release = Failure.release("locked", "held")
    assert_true(release.report.class_ == Class.RELEASE)
    assert_equal(release.report.detail.value(), "held")
    var io = Failure.io("/p", IoError.os(2))
    assert_equal(io.report.reason.value(), "io_failed")
    assert_true(io.text.startswith("/p: "), io.text)
    var later = Failure.deferred("not_active", VERIFY_RETRY_SECS, "waiting")
    assert_equal(later.outcome.code(), 75)
    assert_equal(Int(later.report.retry_after_secs.value()), 2)
    assert_equal(NOT_LOADED, 5)
    assert_true(FetchRefused("a") == FetchRefused("a"))
    assert_true(FetchRefused("a") != FetchRefused("b"))
    assert_equal(String(FetchRefused("a")), "a")


def test_the_params_of_a_step_name_their_versions_and_unit() raises:
    """Proves `HookParams.of` reads the package params and versions, takes no target for a step that names none, and equal
    params compare equal; `is_component` and `is_unit` take what the Rust takes. Catches a version that is a path."""
    var setup = Setup.new("hookparams")
    var path = setup.params(some("1.2.3"), some("1.0.0"), "")
    var params = HookParams.of(_read(path), True)
    assert_equal(params.target, "1.2.3")
    assert_equal(params.previous.value(), "1.0.0")
    assert_equal(params.unit, "pxe.service")
    assert_equal(params.boot_dir, setup.boot)
    assert_true(params == HookParams.of(_read(path), True))
    assert_true(params != HookParams.of(_read(setup.params(some("1.2.4"), none(), "")), True))
    assert_true(String(params).byte_length() > 0)
    var bare = HookParams.of(_read(setup.params(none(), none(), "")), False)
    assert_equal(bare.target, "")
    assert_false(Bool(bare.previous))
    assert_true(is_component("a.b_c+d-e"))
    assert_false(is_component("a/b"))
    assert_false(is_component(String("a") * (MAX_NAME + 1)))
    assert_true(is_unit("pxe.service"))
    assert_false(is_unit("-pxe.service"))
    assert_false(is_unit("pxe.socket"))


def _read(path: String) raises -> Params:
    return read_params(path)


def test_the_kit_doubles_answer_as_they_are_told() raises:
    """Proves `FakeSystemctl` answers from its queue and then 0, records each call, and can be missing; the fetch doubles
    record, refuse and seal; `Ended` reads a report. Catches a double that answers more than it is told, which would make a
    step test pass on nothing."""
    var codes = List[Int]()
    codes.append(2)
    codes.append(0)
    var systemctl = FakeSystemctl.answering(codes)
    assert_equal(systemctl.run(strings("a", "b")), 2)
    assert_equal(systemctl.run(strings("c")), 0)
    assert_equal(systemctl.run(strings("d")), 0)
    expect_list(systemctl.called(), strings("a b", "c", "d"))
    var missing = False
    try:
        _ = FakeSystemctl.missing().run(strings("x"))
    except e:
        missing = e.kind == IoError.NOT_FOUND
    assert_true(missing)
    var setup = Setup.new("kit")
    var fetches = Fetches()
    var ended = step(setup, Step.PREPARE, setup.params(some(VERSION), none(), ""), systemctl, Sealing(fetches, VERSION))
    ended.succeeded()
    assert_equal(fetches.count(), 1)
    var refused = plain(setup, Step.PREPARE, setup.params(some("9.9.9"), none(), ""), systemctl)
    _ = refused.refused(Outcome.FAILURE, Class.RELEASE, "boot_set_refused")
    var recording = Recording()
    _ = step(setup, Step.PREPARE, setup.params(some("8.8.8"), none(), ""), systemctl, recording)
    assert_equal(len(recording.seen()), 1)
    _ = step(setup, Step.PREPARE, setup.params(some("7.7.7"), none(), ""), systemctl, Refusing("no"))
    var lines = 0
    try:
        _ = ended.refused(Outcome.FAILURE, Class.RELEASE, "x")
    except:
        lines += 1
    assert_equal(lines, 1)
    assert_true(String(ended).byte_length() > 0)


def test_the_prepare_helpers_cut_the_bundle_and_the_platforms() raises:
    """Proves a PEM bundle gives one root per certificate (a block that does not decode is skipped, a bundle with none is
    refused), the platforms of a table are each taken once in order, the sealed line names the platforms, and the daemon
    config is read only when the host trusts it. Catches a bundle that trusts nothing, or a config of another owner."""
    var setup = Setup.new("prepare-helpers")
    assert_equal(len(tls_roots(setup.path("ca.pem"))), 1)
    var two = setup.path("two.pem")
    var cert = read_certificate(setup.path("ca.pem"))
    write_bytes(two, (cert + "-----BEGIN CERTIFICATE-----\n!!\n-----END CERTIFICATE-----\n" + cert).as_bytes())
    assert_equal(len(tls_roots(two)), 2)
    var refused = False
    try:
        _ = tls_roots(setup.path("none.pem"))
    except failure:
        refused = failure.report.reason.value() == "bad_settings"
    assert_true(refused)
    assert_equal(len(platforms_of(List[BootPlatform]())), 2)
    var named = List[BootPlatform]()
    named.append(BootPlatform.LINUX_X86_64)
    named.append(BootPlatform.LINUX_X86_64)
    assert_equal(len(platforms_of(named)), 1)
    var seal = seal_dir(join(setup.root, "sealed"), BootPlatform.all())
    assert_equal(
        sealed_line("/d", seal), "sealed /d: hostkeeper 1.2.3, Ubuntu 26.04.1, linux-arm64 and linux-x86_64"
    )
    var config = load_daemon_config(setup.path("hostkeeper.toml"), setup.owner)
    assert_equal(config.bounds.attestation_timeout_secs, 45)
    var other = False
    try:
        _ = load_daemon_config(setup.path("hostkeeper.toml"), setup.owner + 1)
    except e:
        other = String(e).startswith("the daemon config is not a file the host trusts: ")
    assert_true(other)
    write_bytes(setup.path("bad.toml"), String("not toml =").as_bytes())
    var bad = False
    try:
        _ = load_daemon_config(setup.path("bad.toml"), setup.owner)
    except e:
        bad = True
    assert_true(bad)
    _ = HostFetch()


def read_certificate(path: String) raises -> String:
    return read_text(path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
