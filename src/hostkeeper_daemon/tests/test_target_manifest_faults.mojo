# =============================================================================
# test_target_manifest_faults.mojo -- the reads of a manifest that fail: a version directory below a file, a float that is no float,
# a param the table lacks, a params table that is not a table, and the previous version whose manifest is refused.
# =============================================================================
#
# The Rust crates/hostkeeper-daemon/src/target_tests.rs runs `hook_command`, `scalar` and `previous_hook` on the paths a manifest
# takes; it has no test for the failures of the reads below, which the Rust gets from `symlink_metadata`, `toml::Value::try_from` and
# the `?` of `manifest`. These tests are written for the Mojo port (the coverage gate of the package).
#
# Not ported: none (nothing here is a port of a Rust test).
#
# Deviations from the Rust: `float_value`, `param_value` and `put_param` are the parts of `scalar` and `_params` that the port has
# apart (see the header of target_manifest.mojo), so that the test gives them a text that is no float, a param the dictionary does not
# hold and a value that is not a table; the error text of the dictionary and of the table is compared with the text a direct call
# gives.
# =============================================================================

from hostkeeper_config import HostkeeperVersion, ManifestRefusal, ServiceName, Version
from hostkeeper_install.repository_stage import TREE
from hostkeeper_proto.release import Container, Hook, Location, Manifest, Param, Place, StepBounds, Target
from hostkeeper_steps._sys import mkdir_p
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from toml import TomlKind, TomlValue

from hostkeeper_daemon.target import write
from hostkeeper_daemon.target_manifest import float_value, hook_command, param_value, previous_hook, put_param, scalar
from hostkeeper_daemon_health.testing_scratch import Scratch


def _own() -> HostkeeperVersion:
    return HostkeeperVersion(UInt64(0), UInt64(1), UInt64(70))


def _bounds() -> StepBounds:
    return StepBounds(UInt64(60), UInt64(61), UInt64(62), UInt64(63), UInt64(64), Optional[UInt64](UInt64(65)))


# The hook of an entry whose manifest every rule accepts, its program the one of `command`.
def _hook(command: List[String]) -> Hook:
    return Hook(
        command.copy(),
        Optional[String](),
        Optional[StepBounds](_bounds()),
        UInt64(300),
        Optional[UInt64](),
        Optional[UInt32](),
        Optional[String](),
        Optional[String](),
        Optional[UInt64](),
    )


# An apt entry that names the hook `command` and requires hostkeeper `min_hostkeeper`.
def _entry(command: List[String], min_hostkeeper: String) -> Target:
    var run: List[String] = ["web.service"]
    var manifest = Manifest(
        Optional[String]("web"),
        Optional[Hook](_hook(command)),
        run^,
        Optional[String]("http://127.0.0.1:8080/healthz"),
        List[Place](),
        Dict[String, Param](),
        min_hostkeeper,
        List[Container](),
        None,
        None,
    )
    return Target(
        "apt",
        List[Location](),
        _hex64(),
        UInt64(0),
        None,
        Optional[Manifest](manifest^),
        Optional[String]("main"),
        Optional[String]("1.0.0-1"),
    )


# A 64-digit hex digest.
def _hex64() -> String:
    var out = String()
    for _ in range(32):
        out += "ab"
    return out^


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Proves a version directory that cannot be looked into (it is a file, so the paths below it are "not a directory") has no older
# fixed-path hook: an empty command gives no hook, and the same command in a directory that holds the old hook's file and no
# `manifest-hook` gives that file. Catches a directory that cannot be looked at taken as one that holds the old hook, or as an
# error that stops the read.
def test_a_version_directory_that_cannot_be_looked_into_has_no_old_hook() raises:
    var scratch = Scratch.new("target_manifest_below_file")
    var file = scratch.join("a-file")
    _put(file, "not a directory")
    var none = hook_command(file, Optional[String]("web"), List[String]())
    assert_equal(len(none), 0)

    var dir = scratch.join("version")
    mkdir_p(scratch.join("version/" + String(TREE) + "/usr/lib/web"))
    _put(scratch.join("version/" + String(TREE) + "/usr/lib/web/hostkeeper-hook"), "#!/bin/sh\n")
    var found = hook_command(dir, Optional[String]("web"), List[String]())
    assert_equal(len(found), 1)
    assert_equal(found[0], String(TREE) + "/usr/lib/web/hostkeeper-hook")
    _ = scratch^


# Proves a text that is no TOML float is no value, and a float's own text is the float. Catches a text that does not read taken for
# a float, or a float that is read as another kind.
def test_a_text_that_is_no_float_is_no_value() raises:
    assert_false(Bool(float_value("not a float")))
    var one_and_a_half = float_value("1.5")
    assert_true(Bool(one_and_a_half))
    assert_true(one_and_a_half.value().kind() == TomlKind.FLOAT)
    assert_equal(one_and_a_half.value().as_float(), Float64(1.5))


# Proves a param the table does not hold is refused naming `params` with the text of the lookup's error, and a param the table does
# hold is its scalar. Catches a missing key that stops the daemon or reads as another param's value.
def test_a_param_the_table_lacks_is_refused_naming_params() raises:
    var params = Dict[String, Param]()
    params["text"] = Param(1, Optional[String]("hi"), Optional[Int64](), Optional[Float64](), Optional[Bool]())
    assert_equal(param_value(params, "text").as_string(), "hi")
    var want = String()
    try:
        _ = scalar(params["missing"])
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the lookup fails")
    var refused = Optional[ManifestRefusal]()
    try:
        _ = param_value(params, "missing")
    except e:
        refused = Optional[ManifestRefusal](e)
    assert_true(Bool(refused), "the param is refused")
    assert_true(refused.value() == ManifestRefusal.invalid("params", want))


# Proves a param put into a value that is not a table is refused naming `params` with the text of the table's refusal, and one put
# into a table is held under its key. Catches a param lost without a word.
def test_a_param_put_into_a_value_that_is_not_a_table_is_refused() raises:
    var table = TomlValue(TomlKind.TABLE)
    put_param(table, "k", TomlValue(integer=Int64(1)))
    assert_equal(table.get("k").as_int(), Int64(1))

    var not_a_table = TomlValue(string="a string")
    var want = String()
    try:
        var other = TomlValue(string="a string")
        other.set("k", TomlValue(integer=Int64(1)))
    except e:
        want = String(e)
    assert_true(want.byte_length() > 0, "the table refuses")
    var refused = Optional[ManifestRefusal]()
    try:
        put_param(not_a_table, "k", TomlValue(integer=Int64(1)))
    except e:
        refused = Optional[ManifestRefusal](e)
    assert_true(Bool(refused), "the param is refused")
    assert_true(refused.value() == ManifestRefusal.invalid("params", want))


# Proves the previous version's hook is none when its sealed `target.json` reads but its manifest is refused (it requires a newer
# hostkeeper than the daemon), where the same entry with a version the daemon has gives its hook. Catches a refused manifest
# whose hook the rollback runs anyway.
def test_the_previous_hook_is_none_when_the_manifest_is_refused() raises:
    var service = ServiceName.parse("web")
    var version = Version.parse("1.0.0")
    var command: List[String] = ["/opt/web/bin/web", "hook"]

    var accepted = Scratch.new("target_manifest_previous_ok")
    write(accepted.path, _entry(command, "0.1.0"))
    var found = previous_hook(accepted.path, service, version, _own())
    assert_true(Bool(found), "the manifest is accepted")
    assert_equal(found.value().binary, String(TREE) + "/opt/web/bin/web")
    assert_equal(len(found.value().args), 1)
    assert_equal(found.value().args[0], "hook")

    var refused = Scratch.new("target_manifest_previous_refused")
    write(refused.path, _entry(command, "9.0.0"))
    assert_false(Bool(previous_hook(refused.path, service, version, _own())), "the manifest is refused")
    _ = accepted^
    _ = refused^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
