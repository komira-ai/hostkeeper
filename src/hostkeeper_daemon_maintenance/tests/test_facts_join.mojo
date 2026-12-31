# =============================================================================
# test_facts_join.mojo -- how the sections of a look join into the report: the host texts, the Xcodes, the Mac's facts field by
# field, the unparsed lines and the due items ordered and capped.
# =============================================================================
#
# Port of the join tests of crates/hostkeeper-daemon/src/maintenance_facts_tests.rs, run through the sink (a look over scripted
# collectors) as the Rust runs them, and the helpers `join`, `fill_host`, `fill_mac` and `order_due` called directly for their
# boundaries, which the Rust reaches only through the sink.
#
#  * the_sections_join_in_order_with_the_due_items_ordered_and_capped -- the first section that has a host text or a boot time
#    wins, each text is kept to its bound, the Mac facts join, the Xcodes and the unparsed lines (saturating) add up, and the due
#    items are the reboots first (a reboot named twice kept once, the first), then the security updates, then the rest, each
#    group in the order found, at most 12 with the count of the rest, an item's texts kept to their bounds; the log counts the
#    kept and the left out. Catches a later section that overrides an earlier one, a text past its bound, an unparsed count
#    that wraps, a reboot listed twice, a wrong group order, and a count of items that forgets those left out.
#  * the_mac_facts_join_field_by_field_from_the_first_section_that_gives_each -- each Mac fact is the first section's that gives
#    it (a FileVault state that is set, `authrestart_supported` true, a free size, an update account, Command Line Tools), a
#    later one never overrides, and the conflicts are joined in order, each once. Catches a Mac fact taken from the last
#    section, a conflict listed twice and a fact that is lost because another is set.
#  * sections_without_mac_facts_give_a_report_without_them -- no section with Mac facts gives a report with none. Catches a
#    Mac that is invented for a Linux host.
#  * no_sections_give_a_report_with_an_empty_host_and_the_second_it_started -- the join of nothing is a report whose host is
#    present and empty, whose Mac is absent, at the second given. Catches a report with no host.
#  * order_due_keeps_twelve_and_counts_the_rest -- 13 due items keep 12 and leave 1 out, 12 keep all and leave none, a reboot
#    named twice keeps its first, and the reboot found last is first. Catches an off-by-one at the cap and a reboot that is
#    not moved to the front.
#  * fill_host_takes_only_what_is_missing -- a host text that is held stays, an empty one is filled, and a boot time of zero is
#    filled while a held one stays. Catches a fill that overwrites.
#  * fill_mac_keeps_what_is_set_and_adds_what_is_missing -- a held FileVault state, free size, account and tools stay, empty
#    ones are filled, `authrestart_supported` is true when either is, and a conflict held is not added twice. Catches a fill
#    that overwrites or repeats.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MaintenanceKind

from hostkeeper_daemon_maintenance.collect import Section, linux_item, reboot_item
from hostkeeper_daemon_maintenance.collect_proto import new_due, new_host, new_mac, new_report, new_xcode
from hostkeeper_daemon_maintenance.facts_join import fill_host, fill_mac, join, order_due
from hostkeeper_daemon_maintenance.testing_collectors import ScriptedCollector, ScriptedSet, calls_notes, simple
from hostkeeper_daemon_maintenance.testing_look import (
    START,
    dues_eq,
    expect_report,
    host_eq,
    mac_eq,
    mac_facts,
    mac_section,
    new_account,
    new_tools,
    repeat,
)


def _one(first: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    return out^


def _two(first: String, second: String) -> List[String]:
    var out = _one(first)
    out.append(second.copy())
    return out^


def _linux(package: String, security: Bool = False, kernel: Bool = False) -> DueItem:
    return linux_item(package, "1", "2", security, kernel)


def test_the_sections_join_in_order_with_the_due_items_ordered_and_capped() raises:
    var calls = calls_notes()
    var xcode = new_xcode(version="15.4")
    var first_xcodes = List[InstalledXcode]()
    first_xcodes.append(xcode.copy())
    var first_due = List[DueItem]()
    first_due.append(_linux("other-1"))
    first_due.append(reboot_item("kernel", "6.8.0-1"))
    first_due.append(_linux("sec-1", True))
    var first = Section(
        new_host(os_name="ubuntu", running_kernel="6.8.0-1"),
        first_xcodes^,
        Optional(new_mac()),
        first_due^,
        2,
    )
    var second_due = List[DueItem]()
    second_due.append(reboot_item("kernel", "6.8.0-9"))
    second_due.append(reboot_item("reboot-required", ""))
    second_due.append(_linux("sec-2", True, True))
    var second = Section(
        new_host(
            os_name="debian",
            os_version="12",
            hardware_serial=repeat("s", 40),
            newest_kernel="6.8.0-2",
            boot_id=repeat("b", 70),
            boot_unix=77,
        ),
        List[InstalledXcode](),
        Optional(mac_facts(authrestart_supported=True)),
        second_due^,
        3,
    )
    var rest = List[DueItem]()
    rest.append(
        new_due(
            MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX),
            repeat("f", 40),
            repeat("t", 40),
            False,
            repeat("l", 70),
            False,
        )
    )
    for n in range(9):
        rest.append(_linux("pkg-" + String(n)))
    var third = Section(new_host(), List[InstalledXcode](), None, rest^, UInt32.max)
    var r = simple(
        ScriptedSet.of3(
            ScriptedCollector.answering("first", first^, calls),
            ScriptedCollector.answering("second", second^, calls),
            ScriptedCollector.answering("third", third^, calls),
        )
    )
    _ = r.sink.report()
    r.run_look()

    var due = List[DueItem]()
    due.append(reboot_item("kernel", "6.8.0-1"))
    due.append(reboot_item("reboot-required", ""))
    due.append(_linux("sec-1", True))
    due.append(_linux("sec-2", True, True))
    due.append(_linux("other-1"))
    due.append(
        new_due(
            MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX),
            repeat("f", 32),
            repeat("t", 32),
            False,
            repeat("l", 64),
            False,
        )
    )
    for n in range(6):
        due.append(_linux("pkg-" + String(n)))
    var expected = new_report()
    expected.host = Optional(
        new_host(
            os_name="ubuntu",
            os_version="12",
            hardware_serial=repeat("s", 32),
            running_kernel="6.8.0-1",
            newest_kernel="6.8.0-2",
            boot_id=repeat("b", 64),
            boot_unix=77,
        )
    )
    expected.xcodes.append(xcode.copy())
    expected.mac = Optional(mac_facts(authrestart_supported=True))
    expected.due = due^
    expected.due_left_out = 3
    expected.looked_unix = START
    expected.unparsed_lines = UInt32.max
    expect_report(r.sink.report(), expected)
    assert_equal(r.log.lines(), _one("maintenance: looked: 15 due, 4294967295 unparsed lines"))


def test_the_mac_facts_join_field_by_field_from_the_first_section_that_gives_each() raises:
    var calls = calls_notes()
    var tools = new_tools(True, True, "16.1")
    var first = ScriptedCollector.answering(
        "first",
        mac_section(Optional(mac_facts(filevault=2, mdm_conflicts=_one("Deferrals")))),
        calls,
    )
    var second = ScriptedCollector.answering(
        "second",
        mac_section(
            Optional(
                mac_facts(
                    data_free_bytes=Optional(UInt64(4096)),
                    update_account=Optional(new_account(True)),
                    command_line_tools=Optional(tools.copy()),
                    mdm_conflicts=_two("Deferrals", "CatalogURL"),
                )
            )
        ),
        calls,
    )
    var third = ScriptedCollector.answering(
        "third",
        mac_section(
            Optional(
                mac_facts(
                    filevault=1,
                    authrestart_supported=True,
                    data_free_bytes=Optional(UInt64(1)),
                    update_account=Optional(new_account(False)),
                    command_line_tools=Optional(new_tools(version="15.0")),
                    mdm_conflicts=_one("CatalogURL"),
                )
            )
        ),
        calls,
    )
    var r = simple(ScriptedSet.of3(first, second, third))
    _ = r.sink.report()
    r.run_look()
    var expected = mac_facts(
        filevault=2,
        authrestart_supported=True,
        data_free_bytes=Optional(UInt64(4096)),
        update_account=Optional(new_account(True)),
        command_line_tools=Optional(tools.copy()),
        mdm_conflicts=_two("Deferrals", "CatalogURL"),
    )
    assert_true(mac_eq(r.sink.report().mac, Optional(expected^)))


def test_sections_without_mac_facts_give_a_report_without_them() raises:
    var calls = calls_notes()
    var first = ScriptedCollector.answering("first", mac_section(None), calls)
    var second = ScriptedCollector.answering("second", Section.empty(), calls)
    var r = simple(ScriptedSet.of2(first, second))
    _ = r.sink.report()
    r.run_look()
    assert_false(Bool(r.sink.report().mac))


def test_no_sections_give_a_report_with_an_empty_host_and_the_second_it_started() raises:
    var report = join(List[Section](), START)
    var expected = new_report()
    expected.host = Optional(new_host())
    expected.looked_unix = START
    expect_report(report, expected)


def test_order_due_keeps_twelve_and_counts_the_rest() raises:
    var many = List[DueItem]()
    for n in range(13):
        many.append(_linux("pkg-" + String(n)))
    var kept = order_due(many^)
    assert_equal(len(kept[0]), 12)
    assert_equal(kept[1], 1)
    assert_equal(kept[0][11].label, "pkg-11")

    var twelve = List[DueItem]()
    for n in range(12):
        twelve.append(_linux("pkg-" + String(n)))
    var all = order_due(twelve^)
    assert_equal(len(all[0]), 12)
    assert_equal(all[1], 0)

    var mixed = List[DueItem]()
    mixed.append(_linux("a"))
    mixed.append(_linux("b", True))
    mixed.append(reboot_item("kernel", "1"))
    mixed.append(reboot_item("kernel", "2"))
    var ordered = order_due(mixed^)
    var expected = List[DueItem]()
    expected.append(reboot_item("kernel", "1"))
    expected.append(_linux("b", True))
    expected.append(_linux("a"))
    assert_true(dues_eq(ordered[0], expected))
    assert_equal(ordered[1], 0)


def test_fill_host_takes_only_what_is_missing() raises:
    var into = new_host(os_name="a", boot_unix=5)
    fill_host(
        into,
        new_host(
            os_name="b",
            os_version="v",
            os_build="x",
            hardware_serial="s",
            running_kernel="r",
            newest_kernel="n",
            boot_id="i",
            boot_unix=9,
        ),
    )
    assert_true(
        host_eq(
            into,
            new_host(
                os_name="a",
                os_version="v",
                os_build="x",
                hardware_serial="s",
                running_kernel="r",
                newest_kernel="n",
                boot_id="i",
                boot_unix=5,
            ),
        )
    )
    var empty = new_host()
    fill_host(empty, new_host(boot_unix=9))
    assert_equal(empty.boot_unix, 9)


def test_fill_mac_keeps_what_is_set_and_adds_what_is_missing() raises:
    var held = mac_facts(
        filevault=2,
        data_free_bytes=Optional(UInt64(7)),
        update_account=Optional(new_account(True)),
        command_line_tools=Optional(new_tools(version="16.1")),
        mdm_conflicts=_one("Deferrals"),
    )
    fill_mac(
        held,
        mac_facts(
            filevault=1,
            authrestart_supported=True,
            data_free_bytes=Optional(UInt64(1)),
            update_account=Optional(new_account(False)),
            command_line_tools=Optional(new_tools(version="15.0")),
            mdm_conflicts=_two("Deferrals", "CatalogURL"),
        ),
    )
    assert_true(
        mac_eq(
            Optional(held^),
            Optional(
                mac_facts(
                    filevault=2,
                    authrestart_supported=True,
                    data_free_bytes=Optional(UInt64(7)),
                    update_account=Optional(new_account(True)),
                    command_line_tools=Optional(new_tools(version="16.1")),
                    mdm_conflicts=_two("Deferrals", "CatalogURL"),
                )
            ),
        )
    )
    var empty = new_mac()
    fill_mac(
        empty,
        mac_facts(
            filevault=1,
            data_free_bytes=Optional(UInt64(3)),
            update_account=Optional(new_account(False)),
            command_line_tools=Optional(new_tools(files=True)),
        ),
    )
    assert_true(
        mac_eq(
            Optional(empty^),
            Optional(
                mac_facts(
                    filevault=1,
                    data_free_bytes=Optional(UInt64(3)),
                    update_account=Optional(new_account(False)),
                    command_line_tools=Optional(new_tools(files=True)),
                )
            ),
        )
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
