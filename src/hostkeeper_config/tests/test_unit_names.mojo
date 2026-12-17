# =============================================================================
# test_unit_names.mojo -- the units of a service, their instances, templates
# and ports, and the launchd labels. The second half of
# crates/hostkeeper-config/tests/names.rs (the service-name, version and path
# grammars are in test_names.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import (
    HostkeeperVersion,
    MAX_INSTANCE,
    MAX_NAME,
    MAX_UNIT_NAME,
    UnitError,
    UnitName,
    Version,
    is_service_name,
    launchd_label,
    plist_label,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _unit_refusal(service: String, unit: String, template: Bool) raises -> UnitError:
    """The error `unit` is refused with; raises when it is a unit of the service."""
    var caught = Optional[UnitError]()
    try:
        _ = UnitName.of(service, unit, template)
    except e:
        caught = Optional[UnitError](e)
    if not caught:
        raise Error(String("the unit was taken: ") + unit)
    return caught.take()


def _label_refusal(service: String, label: String) raises -> UnitError:
    var caught = Optional[UnitError]()
    try:
        _ = launchd_label(service, label)
    except e:
        caught = Optional[UnitError](e)
    if not caught:
        raise Error(String("the label was taken: ") + label)
    return caught.take()


def _plist_refusal(service: String, file: String) raises -> UnitError:
    var caught = Optional[UnitError]()
    try:
        _ = plist_label(service, file)
    except e:
        caught = Optional[UnitError](e)
    if not caught:
        raise Error(String("the plist file was taken: ") + file)
    return caught.take()


comptime NOT_A_UNIT_TEXT = "is not a unit of a kind a package may carry (`.service`, `.socket`, `.timer`)"
comptime NOT_THE_SERVICES_TEXT = "does not begin with the service name, alone or followed by `-`"
comptime BAD_INSTANCE_TEXT = "has an instance outside `A-Za-z0-9_.-`, 1 to 64 bytes"
comptime TOO_LONG_TEXT = "is longer than 255 bytes, the most systemd takes for a unit name"
comptime NEITHER = "is not a launchd label of the service: it is neither the service name nor the service name, `.` and more"


# Proves a unit of the service is taken, and every other is refused for its own
# reason with its full text: a system unit, a unit of another service whose name
# merely begins the same, a bad instance, a kind a package may not carry; and a
# template taken only where a template is asked for. Catches a unit that is not
# the service's own being taken.
def test_units_belong_to_the_service() raises:
    var good = List[String]()
    good.append("tierstore.service")
    good.append("tierstore@9301.service")
    good.append("tierstore-extra.service")
    good.append("tierstore-extra@a_b.c-d.service")
    good.append("tierstore-X.service")
    good.append("tierstore.socket")
    good.append("tierstore-gc.timer")
    for i in range(len(good)):
        _ = UnitName.of("tierstore", good[i], False)
    var units = List[String]()
    var kinds = List[Int]()
    var texts = List[String]()
    units.append("tierstore")
    kinds.append(UnitError.NOT_A_UNIT)
    texts.append(NOT_A_UNIT_TEXT)
    units.append("tierstore.mount")
    kinds.append(UnitError.NOT_A_UNIT)
    texts.append(NOT_A_UNIT_TEXT)
    units.append("sshd.service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append("tierstorex.service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append("tier.service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append("tierstore_x.service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append("tierstore-a b.service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append("xtierstore.service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append(".service")
    kinds.append(UnitError.NOT_THE_SERVICES)
    texts.append(NOT_THE_SERVICES_TEXT)
    units.append("tierstore@a b.service")
    kinds.append(UnitError.BAD_INSTANCE)
    texts.append(BAD_INSTANCE_TEXT)
    units.append("tierstore@a/b.service")
    kinds.append(UnitError.BAD_INSTANCE)
    texts.append(BAD_INSTANCE_TEXT)
    units.append("tierstore@%i.service")
    kinds.append(UnitError.BAD_INSTANCE)
    texts.append(BAD_INSTANCE_TEXT)
    units.append("tierstore@.service")
    kinds.append(UnitError.BAD_INSTANCE)
    texts.append(BAD_INSTANCE_TEXT)
    for i in range(len(units)):
        var refused = _unit_refusal("tierstore", units[i], False)
        assert_equal(refused.kind, kinds[i], units[i])
        assert_equal(String(refused), texts[i], units[i])
    # Built from its parts: the name written whole reads as a host name.
    var target = String("tierstore") + "." + "target"
    var not_a_unit = _unit_refusal("tierstore", target, False)
    assert_equal(not_a_unit.kind, UnitError.NOT_A_UNIT)
    assert_equal(String(not_a_unit), NOT_A_UNIT_TEXT)
    var template = UnitName.of("tierstore", "tierstore@.service", True)
    assert_true(template.is_template())
    assert_false(Bool(template.template()))
    var long = String("tierstore@") + _repeat("a", MAX_INSTANCE + 1) + ".service"
    var too_long = _unit_refusal("tierstore", long, True)
    assert_equal(too_long.kind, UnitError.BAD_INSTANCE)
    assert_equal(String(too_long), BAD_INSTANCE_TEXT)
    var longest = String("tierstore@") + _repeat("a", MAX_INSTANCE) + ".service"
    _ = UnitName.of("tierstore", longest, False)


# Proves a unit name longer than systemd takes is refused with its own error: a
# service name of 247 bytes still has its `<service>.service` of 255 and one of
# 248 bytes, or 255, is refused; an instance unit of 256 bytes is refused too.
# Catches a unit name systemd cannot load passing for a service whose name keeps
# its rule.
def test_a_unit_name_longer_than_systemd_takes_is_refused() raises:
    assert_equal(MAX_UNIT_NAME, 255)
    var fits = _repeat("a", 247)
    var unit = fits + ".service"
    assert_equal(len(unit.as_bytes()), 255)
    _ = UnitName.of(fits, unit, False)
    var services = List[String]()
    services.append(_repeat("a", 248))
    services.append(_repeat("a", MAX_NAME))
    for i in range(len(services)):
        assert_true(is_service_name(services[i]))
        var name = services[i] + ".service"
        var refused = _unit_refusal(services[i], name, False)
        assert_equal(refused.kind, UnitError.TOO_LONG, String(len(name.as_bytes())))
        assert_equal(String(refused), TOO_LONG_TEXT)
    var instance = String("tierstore-") + _repeat("a", 236) + "@1.service"
    assert_equal(len(instance.as_bytes()), 256)
    var refused = _unit_refusal("tierstore", instance, False)
    assert_equal(refused.kind, UnitError.TOO_LONG)
    assert_equal(String(refused), TOO_LONG_TEXT)
    assert_equal(
        String(UnitError.too_long()),
        "is longer than 255 bytes, the most systemd takes for a unit name",
    )


# Proves an instance, its template and its port are read as the unit says: an
# instance named by a number is a port, a name with a dot, a sign, zero or a
# number past 65535 is not, and the template of an instance keeps its base and
# suffix. Catches an instance read as a port when it is not one, and the
# template of an instance named wrongly.
def test_instances_templates_and_ports() raises:
    var instance = UnitName.of("tierstore", "tierstore@9301.service", False)
    assert_equal(instance.base, "tierstore")
    assert_equal(instance.instance.value(), "9301")
    assert_equal(instance.suffix, ".service")
    assert_true(instance == UnitName.of("tierstore", "tierstore@9301.service", False))
    assert_false(instance.is_template())
    assert_equal(instance.template().value(), "tierstore@.service")
    assert_equal(Int(instance.port().value()), 9301)
    var socket = UnitName.of("tierstore", "tierstore-a@x.socket", False)
    assert_equal(socket.template().value(), "tierstore-a@.socket")
    assert_false(Bool(socket.port()))
    var plain = UnitName.of("tierstore", "tierstore.service", False)
    assert_false(Bool(plain.template()))
    assert_false(Bool(plain.port()))
    var not_ports = List[String]()
    not_ports.append("0")
    not_ports.append("65536")
    not_ports.append("99999999")
    not_ports.append("1.2")
    not_ports.append("-1")
    for i in range(len(not_ports)):
        var unit = String("tierstore@") + not_ports[i] + ".service"
        var name = UnitName.of("tierstore", unit, False)
        assert_false(Bool(name.port()), unit)
    var top = UnitName.of("tierstore", "tierstore@65535.service", False)
    assert_equal(Int(top.port().value()), 65535)


# Proves every unit refusal says why in words, with the exact text of each.
# Catches an error that reads as nothing.
def test_unit_errors_read_as_sentences() raises:
    var all = List[UnitError]()
    all.append(UnitError.not_a_unit())
    all.append(UnitError.not_the_services())
    all.append(UnitError.bad_instance())
    all.append(UnitError.too_long())
    all.append(UnitError.bad_label("it is empty"))
    all.append(UnitError.mixed_kinds())
    var texts = List[String]()
    texts.append(NOT_A_UNIT_TEXT)
    texts.append(NOT_THE_SERVICES_TEXT)
    texts.append(BAD_INSTANCE_TEXT)
    texts.append(TOO_LONG_TEXT)
    texts.append("is not a launchd label of the service: it is empty")
    texts.append("is a launchd plist, and units/ also holds systemd units")
    var kinds = List[Int]()
    kinds.append(UnitError.NOT_A_UNIT)
    kinds.append(UnitError.NOT_THE_SERVICES)
    kinds.append(UnitError.BAD_INSTANCE)
    kinds.append(UnitError.TOO_LONG)
    kinds.append(UnitError.BAD_LABEL)
    kinds.append(UnitError.MIXED_KINDS)
    for i in range(len(all)):
        assert_true(len(String(all[i]).as_bytes()) > 0)
        assert_equal(String(all[i]), texts[i])
        assert_equal(all[i].kind, kinds[i])
    assert_equal(all[4].reason, "it is empty")


# Proves the conversion keeps major.minor.patch as written, the largest numbers
# included, and that the result is a version the grammar takes. Catches a
# hostkeeper version that the heartbeat names in another spelling, or that the
# version grammar would refuse.
def test_a_hostkeeper_version_is_the_version_of_its_own_text() raises:
    var owns = List[HostkeeperVersion]()
    owns.append(HostkeeperVersion(UInt64(0), UInt64(1), UInt64(0)))
    owns.append(
        HostkeeperVersion(
            UInt64(18446744073709551615),
            UInt64(18446744073709551615),
            UInt64(18446744073709551615),
        )
    )
    for i in range(len(owns)):
        var version = Version.of(owns[i])
        assert_equal(version.as_str(), String(owns[i]))
        assert_true(Version.parse(version.as_str()) == version)
    assert_equal(Version.of(owns[0]).as_str(), "0.1.0")
    assert_equal(
        Version.of(owns[1]).as_str(),
        "18446744073709551615.18446744073709551615.18446744073709551615",
    )


# Proves a launchd label is taken when it is the service name alone, or the
# service name, a `.` and more; and refused for its own reason when it is
# another service's, has nothing after the dot, has the service name as a bare
# prefix, holds a bad character, is empty or is over 255 bytes, with the length
# edge exact. Catches a label accepted that is not the service's, or one refused
# that is.
def test_a_launchd_label_is_the_service_name_or_the_service_name_a_dot_and_more() raises:
    var good = List[String]()
    good.append("web")
    good.append("web.cache")
    good.append("web.a.b")
    good.append("web.A-1_2")
    for i in range(len(good)):
        assert_equal(launchd_label("web", good[i]), good[i])
    var bad = List[String]()
    bad.append("api")
    bad.append("api.cache")
    bad.append("web.")
    bad.append("webx")
    bad.append("webx.cache")
    for i in range(len(bad)):
        var refused = _label_refusal("web", bad[i])
        assert_equal(refused.kind, UnitError.BAD_LABEL, bad[i])
        assert_equal(refused.reason, "it is neither the service name nor the service name, `.` and more")
        assert_equal(String(refused), NEITHER, bad[i])
    var spaced = _label_refusal("web", "web.c ache")
    assert_equal(spaced.kind, UnitError.BAD_LABEL)
    assert_equal(
        String(spaced),
        "is not a launchd label of the service: it has a character outside `A-Za-z0-9._-`",
    )
    var empty = _label_refusal("web", "")
    assert_equal(empty.kind, UnitError.BAD_LABEL)
    assert_equal(String(empty), "is not a launchd label of the service: it is empty")
    var longest = String("web.") + _repeat("a", MAX_UNIT_NAME - 4)
    assert_equal(launchd_label("web", longest), longest)
    var over = longest + "a"
    var too_long = _label_refusal("web", over)
    assert_equal(too_long.kind, UnitError.BAD_LABEL)
    assert_equal(
        String(too_long),
        "is not a launchd label of the service: it is longer than 255 bytes",
    )


# Proves a plist file gives its label when it is named `<label>.plist`, and a
# file with another suffix or a label of another service is refused with its
# full text. Catches a plist file taken for a label that is not named
# `<label>.plist`, or its label judged otherwise than by launchd_label.
def test_a_plist_file_is_a_launchd_label_and_the_plist_suffix() raises:
    assert_equal(plist_label("web", "web.cache.plist"), "web.cache")
    var suffix = _plist_refusal("web", "web.cache")
    assert_equal(suffix.kind, UnitError.BAD_LABEL)
    assert_equal(
        String(suffix),
        "is not a launchd label of the service: a plist file is named `<label>.plist`",
    )
    var other = _plist_refusal("web", "api.plist")
    assert_equal(other.kind, UnitError.BAD_LABEL)
    assert_equal(String(other), NEITHER)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
