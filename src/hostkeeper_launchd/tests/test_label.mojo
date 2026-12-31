# =============================================================================
# test_label.mojo -- the launchd labels of the daemon and of each step job, and the names a unit is read from.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/label.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step

from hostkeeper_launchd.label import Label, LabelError, MAX_LABEL, REVERSE_DNS_PREFIX


def _rep(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _refused(text: String) -> LabelError:
    try:
        _ = Label.parse(text)
    except e:
        return e^
    return LabelError.empty()


# Proves the label of the daemon's own job is the reverse-DNS prefix and `hostkeeper`. Catches a prefix that drifted from the
# one the packaged plist carries.
def test_the_daemon_label_is_the_prefix_and_hostkeeper() raises:
    assert_equal(REVERSE_DNS_PREFIX, "dev.hostkeeper")
    assert_equal(Label.daemon().as_str(), "dev.hostkeeper.hostkeeper")
    assert_equal(String(Label.daemon()), "dev.hostkeeper.hostkeeper")


# Proves the label of a step job is `<prefix>.hostkeeper.step.<service>.<step>.<generation>`. Catches a field in the wrong place.
def test_a_step_label_names_the_service_the_step_and_the_generation() raises:
    var label = Label.step("web", Step.CUTOVER, 7)
    assert_equal(label.as_str(), "dev.hostkeeper.hostkeeper.step.web.cutover.7")


# Proves a label of letters, digits, dot, underscore and hyphen is taken, at 255 bytes, and refused at 256, empty, and with
# any other byte; the first bad byte is the one reported. Catches a limit off by one, and a byte class that is too wide.
def test_a_label_is_one_to_255_bytes_of_the_allowed_class() raises:
    assert_equal(Label.parse("a.b_c-D9").as_str(), "a.b_c-D9")
    assert_equal(Label.parse(_rep("a", MAX_LABEL)).as_str(), _rep("a", 255))
    assert_equal(_refused(_rep("a", 256)), LabelError.too_long(256))
    assert_equal(_refused(""), LabelError.empty())
    assert_equal(_refused("a b/c"), LabelError.bad_character("a b/c", 0x20))
    assert_equal(_refused("tab\there"), LabelError.bad_character("tab\there", 9))


# Proves the text of each refusal and its short reason. Catches a message that drifted from the Rust.
def test_each_refusal_has_its_text_and_reason() raises:
    assert_equal(String(LabelError.empty()), "a launchd label may not be empty")
    assert_equal(LabelError.empty().reason(), "label_empty")
    assert_equal(String(LabelError.too_long(300)), "a launchd label is at most 255 bytes, this one is 300")
    assert_equal(LabelError.too_long(300).reason(), "label_too_long")
    assert_equal(
        String(LabelError.bad_character("a b", 0x20)),
        'launchd label "a b" holds the byte 0x20, which a label may not',
    )
    assert_equal(LabelError.bad_character("a b", 0x20).reason(), "label_bad_character")
    assert_equal(
        String(LabelError.not_a_step_unit("web")),
        '"web" is not the name of a step unit (updater-<service>-<step>-<generation>)',
    )
    assert_equal(LabelError.not_a_step_unit("web").reason(), "label_not_a_step_unit")


# Proves a unit name `updater-<service>-<step>-<generation>` gives the label of the step job for every step, and a service name
# with dashes is read from the right. Catches a unit read from the left.
def test_a_unit_name_gives_its_step_label_for_every_step() raises:
    var steps = Step.all()
    steps.append(Step.UNINSTALL)
    steps.append(Step.DRAIN)
    steps.append(Step.RESUME)
    for step in steps:
        var unit = "updater-web-" + String(step.name()) + "-12"
        assert_equal(Label.from_unit(unit).as_str(), "dev.hostkeeper.hostkeeper.step." + "web." + String(step.name()) + ".12")
    assert_equal(
        Label.from_unit("updater-my-web-app-verify-3").as_str(), "dev.hostkeeper.hostkeeper.step.my-web-app.verify.3"
    )
    assert_equal(
        Label.step("my-web-app", Step.VERIFY, 3).as_str(), Label.from_unit("updater-my-web-app-verify-3").as_str()
    )


# Proves the unit of a `[hook] boot` step, `updater-<service>-boot-<generation>`, has the label with the word `boot`. Catches a
# boot unit refused as no step unit.
def test_a_boot_unit_has_the_boot_label() raises:
    assert_equal(Label.from_unit("updater-web-boot-4").as_str(), "dev.hostkeeper.hostkeeper.step.web.boot.4")


# Proves a name that is not `updater-<service>-<step>-<generation>` is refused as no step unit: no prefix, no generation, a
# generation that is not digits or does not fit 64 bits, an unknown word, an empty service. Catches a looser reading.
def test_a_malformed_unit_name_is_refused() raises:
    var names = List[String]()
    names.append("web-cutover-1")
    names.append("updater-web-cutover")
    names.append("updater-web-cutover-x")
    names.append("updater-web-cutover-")
    names.append("updater-web-cutover-99999999999999999999")
    names.append("updater-web-explode-1")
    names.append("updater--cutover-1")
    names.append("updater-web")
    names.append("updater-cutover-1")
    names.append("")
    for name in names:
        var refused = False
        try:
            _ = Label.from_unit(name)
        except e:
            refused = e == LabelError.not_a_step_unit(name)
        assert_true(refused)


# Proves a unit whose label would not be a label (a service holding a byte outside the class) is refused with the label's own
# error. Catches a unit that reaches launchctl with a byte it may not hold.
def test_a_unit_with_a_bad_service_byte_is_refused_as_a_label() raises:
    var refused = False
    try:
        _ = Label.from_unit("updater-a b-cutover-1")
    except e:
        refused = e.reason() == "label_bad_character"
    assert_true(refused)


# Proves labels order by their text. Catches an order that is not the text's.
def test_labels_order_by_text() raises:
    assert_true(Label.parse("a.a") < Label.parse("a.b"))
    assert_true(not (Label.parse("a.b") < Label.parse("a.a")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
