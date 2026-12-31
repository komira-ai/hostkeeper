# =============================================================================
# test_local_args_equality.mojo -- the equality of the flags of `activate`, `pin` and `unpin`: two sets are equal when every flag
# is, and differ in any one.
# =============================================================================
#
# Rust derives `PartialEq` for these; the Mojo structs write it, so each field of it is asserted.
#
# Not ported: none.
#
# Deviations from the Rust: none beyond the written `__eq__`.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_config.names import ServiceName, Version

from hostkeeper_daemon.local_args import ActivateArgs, PinArgs, UnpinArgs


def _activate(config: String, state: String, packages: String, service: String, version: String, pin: Bool) raises -> ActivateArgs:
    return ActivateArgs(config, state, packages, ServiceName.parse(service), Version.parse(version), pin)


def _pin(state: String, packages: String, service: String, version: String) raises -> PinArgs:
    return PinArgs(state, packages, ServiceName.parse(service), Version.parse(version))


# Proves two `activate` flag sets are equal when each flag is equal and differ when any one differs. Catches an equality that leaves
# a flag out.
def test_activate_flags_are_equal_when_each_flag_is() raises:
    var base = _activate("c", "s", "p", "web", "1.0.0", False)
    assert_true(base == _activate("c", "s", "p", "web", "1.0.0", False))
    assert_false(base != _activate("c", "s", "p", "web", "1.0.0", False))
    assert_true(base != _activate("d", "s", "p", "web", "1.0.0", False))
    assert_true(base != _activate("c", "t", "p", "web", "1.0.0", False))
    assert_true(base != _activate("c", "s", "q", "web", "1.0.0", False))
    assert_true(base != _activate("c", "s", "p", "app", "1.0.0", False))
    assert_true(base != _activate("c", "s", "p", "web", "2.0.0", False))
    assert_true(base != _activate("c", "s", "p", "web", "1.0.0", True))


# Proves two `pin` flag sets are equal when each flag is equal and differ when any one differs. Catches an equality that leaves a
# flag out.
def test_pin_flags_are_equal_when_each_flag_is() raises:
    var base = _pin("s", "p", "web", "1.0.0")
    assert_true(base == _pin("s", "p", "web", "1.0.0"))
    assert_false(base != _pin("s", "p", "web", "1.0.0"))
    assert_true(base != _pin("t", "p", "web", "1.0.0"))
    assert_true(base != _pin("s", "q", "web", "1.0.0"))
    assert_true(base != _pin("s", "p", "app", "1.0.0"))
    assert_true(base != _pin("s", "p", "web", "2.0.0"))


# Proves two `unpin` flag sets are equal when the state directory and the service are, and differ when either differs. Catches an
# equality that leaves a flag out.
def test_unpin_flags_are_equal_when_each_flag_is() raises:
    var base = UnpinArgs("s", ServiceName.parse("web"))
    assert_true(base == UnpinArgs("s", ServiceName.parse("web")))
    assert_false(base != UnpinArgs("s", ServiceName.parse("web")))
    assert_true(base != UnpinArgs("t", ServiceName.parse("web")))
    assert_true(base != UnpinArgs("s", ServiceName.parse("app")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
