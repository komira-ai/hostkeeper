# =============================================================================
# test_model.mojo -- the plain-data model the decision reads: the rollout file, the plan, the fleet.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health

from hostkeeper_wire import Version

from hostkeeper_decide._text import debug_str
from hostkeeper_decide.book import OrderBook
from hostkeeper_decide.ordered import pair_first, pair_key, pair_second
from hostkeeper_decide.plan import Plan
from hostkeeper_decide.services import Services
from hostkeeper_decide.settings import BadGroupName, FailedHosts
from hostkeeper_decide.testing import (
    KBF_ENTRY,
    LEGACY,
    TIERSTORE_ENTRY,
    HostSpec,
    beat,
    fleet,
    id,
    kbf_def,
)


def test_recorded_entries_are_the_fixtures() raises:
    assert_equal(Path("fixtures/kbf.services.toml").read_text(), String(KBF_ENTRY))
    assert_equal(Path("fixtures/tierstore.services.toml").read_text(), String(TIERSTORE_ENTRY))


def test_kbf_entry_parses() raises:
    var kbf = kbf_def()
    assert_equal(kbf.name, String(LEGACY))
    assert_equal(len(kbf.roles), 4)
    assert_equal(len(kbf.plan.defs()), 4)
    var both = Services.parse(String(KBF_ENTRY) + "\n" + String(TIERSTORE_ENTRY))
    assert_equal(len(both), 2)


def test_plan_stages_over_eight_hosts() raises:
    var stages = Plan().stages(8)
    assert_equal(len(stages), 3)
    assert_equal(stages[0].hosts, 1)
    assert_equal(stages[0].through, 2)
    assert_equal(stages[1].hosts, 4)
    assert_equal(stages[2].hosts, 8)


def test_a_recorded_beat_reads_back() raises:
    var hosts = List[HostSpec]()
    hosts.append(HostSpec("host-a", "storage", beat("1.0.0")))
    var f = fleet(100, hosts)
    var found = f.get_in(String(LEGACY), id("host-a"))
    assert_true(Bool(found))
    assert_equal(found.value().beat.version.as_str(), "1.0.0")
    assert_true(found.value().beat.health == Health.HEALTHY)
    assert_equal(found.value().seen, 100)
    assert_equal(len(f.hosts_of(String(LEGACY))), 1)
    assert_false(Bool(f.get_in(String(LEGACY), id("host-b"))))


def test_a_debug_text_escapes_as_rust_does() raises:
    assert_equal(debug_str("a\"b\\c\n\t\r"), String('"a\\"b\\\\c\\n\\t\\r"'))
    assert_equal(debug_str(String("a") + chr(0) + chr(1) + chr(0x7F)), String('"a\\0\\u{1}\\u{7f}"'))
    assert_equal(debug_str(String("a") + chr(0x200B) + chr(0x300) + chr(0xA0)), String('"a\\u{200b}\\u{300}\\u{a0}"'))
    assert_equal(debug_str("caf" + chr(0xE9)), String('"caf' + chr(0xE9) + '"'))


def test_a_pair_key_keeps_non_ascii_text() raises:
    var key = pair_key("h" + chr(0xE9), "1.0" + chr(0xFF))
    assert_equal(pair_first(key), "h" + chr(0xE9))
    assert_equal(pair_second(key), "1.0" + chr(0xFF))


def test_a_try_stops_at_the_largest() raises:
    var book = OrderBook()
    book.hear("k", UInt64.max)
    assert_true(book.next_try("k") == UInt64.max)
    assert_true(book.order_try("k", Version.parse("1.0"), False, 0) == UInt64.max)


def test_a_failed_hosts_policy_defaults_to_continue() raises:
    assert_true(FailedHosts.default() == FailedHosts.CONTINUE)


def test_a_bad_group_name_reads_as_rust_says() raises:
    assert_equal(
        String(BadGroupName()),
        "not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
