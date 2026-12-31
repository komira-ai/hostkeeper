# =============================================================================
# test_testing_look.mojo -- the support the look tests stand on: the scratch files, the log, the own packages, the equality of
# the generated messages, the makers, and the collectors, the set and the rig of testing_collectors.
# =============================================================================
#
# New in the Mojo port, with no Rust test: the Rust tests compare messages with `PartialEq` and build a rig inline. The helpers
# count toward the package's coverage, and a helper that is wrong makes every test that uses it wrong in the same direction, so
# each has a test of its own.
#
#  * put_and_mkdir_make_what_they_say_below_the_root -- `put` writes the file with its parents (a leading slash of the host
#    path is ignored), `put_empty` an empty one, `mkdir` a directory with its parents, and `scratch` again with the same name
#    empties what an earlier use left. Catches a file written outside the root, and a scratch that keeps old files.
#  * fixed_own_gives_a_sorted_set_none_or_its_failure -- `of` is the names sorted and once each, `none` is empty, `failing`
#    raises its text. Catches an own package set that is not a set.
#  * a_report_is_equal_to_itself_and_not_to_one_that_differs_in_presence -- `host = None` and `host = Some(default)` differ,
#    as the Rust `PartialEq` does; reports equal field for field are equal. Catches a comparison that ignores presence.
#  * sections_dues_hosts_and_macs_compare_field_by_field -- `section_eq`, `dues_eq`, `due_eq`, `host_eq` and `mac_eq` are false
#    for a difference in each field and in each length, and true for equals. Catches a comparison that skips a field.
#  * describe_names_the_fields_of_a_report -- the text of a default report, of a full one, of a due item and of a host, by exact
#    equality. Catches a failure message that leaves out what differs.
#  * the_makers_give_what_their_names_say -- `due_section`, `mac_section`, `new_account`, `new_tools`, `mac_facts`,
#    `labels_of`, `repeat` and `RecordingLog` (copies share the lines). Catches a maker whose default is not the Rust's.
#  * a_scripted_collector_answers_fails_updates_and_counts_its_calls -- `answering`, `failing`, `succeed`/`fail` through a copy,
#    `updating` (filtered by the look's scope and own packages), `slow` (moves its clock then fails) and `calls_made`. Catches
#    a collector whose copies do not share the answer.
#  * a_scripted_set_gives_its_collectors_in_order_and_refuses_one_past_the_end -- `count`, `name_at`, `collect_at`, and the
#    text of an index past the end. Catches a set that is not in order.
#  * a_rig_that_started_no_look_cannot_run_one -- `Rig.run_look` raises `no look was started` when nothing was started. Catches
#    a rig that passes a test that never started its look.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, list_names, read_text

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MaintenanceKind

from hostkeeper_daemon_maintenance.collect import Look, Section, linux_item
from hostkeeper_daemon_maintenance.collect_proto import new_due, new_host, new_mac, new_report, new_xcode
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.testing_collectors import (
    Found,
    ScriptedCollector,
    ScriptedSet,
    calls_notes,
    simple,
)
from hostkeeper_daemon_maintenance.testing_look import (
    FixedOwn,
    RecordingLog,
    START,
    describe,
    describe_due,
    describe_host,
    due_eq,
    due_section,
    dues_eq,
    host_eq,
    labels_of,
    mac_eq,
    mac_facts,
    mac_section,
    mkdir,
    new_account,
    new_tools,
    put,
    put_empty,
    repeat,
    report_eq,
    scratch,
    section_eq,
)
from hostkeeper_daemon_maintenance.unix_source import UnixSource


def _one(first: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    return out^


def _two(first: String, second: String) -> List[String]:
    var out = _one(first)
    out.append(second.copy())
    return out^


def _due(label: String) -> List[DueItem]:
    var out = List[DueItem]()
    out.append(linux_item(label, "1", "2", True, False))
    return out^


def _labels_of_section(section: Section) -> List[String]:
    var out = List[String]()
    for i in range(len(section.due)):
        out.append(section.due[i].label.copy())
    return out^


def test_put_and_mkdir_make_what_they_say_below_the_root() raises:
    var root = scratch("testing-look-files")
    put(root, "/etc/os-release", "ID=x\n")
    assert_equal(read_text(join(root, "etc/os-release")), "ID=x\n")
    put(root, "plain", "p")
    assert_equal(read_text(join(root, "plain")), "p")
    put_empty(root, "/a/b/empty")
    assert_equal(read_text(join(root, "a/b/empty")), "")
    mkdir(root, "/lib/modules/k")
    assert_equal(len(list_names(join(root, "lib/modules/k"))), 0)
    assert_equal(list_names(join(root, "lib/modules")), _one("k"))
    var again = scratch("testing-look-files")
    assert_equal(again, root)
    assert_equal(len(list_names(again)), 0)


def test_fixed_own_gives_a_sorted_set_none_or_its_failure() raises:
    var names = _two("zeta", "alpha")
    names.append("alpha")
    assert_equal(FixedOwn.of(names).names(), _two("alpha", "zeta"))
    assert_equal(len(FixedOwn.none().names()), 0)
    var reason = String()
    try:
        _ = FixedOwn.failing("placed.json is damaged").names()
    except e:
        reason = e
    assert_equal(reason, "placed.json is damaged")


def test_a_report_is_equal_to_itself_and_not_to_one_that_differs_in_presence() raises:
    assert_true(report_eq(new_report(), new_report()))
    var with_host = new_report()
    with_host.host = Optional(new_host())
    assert_false(report_eq(new_report(), with_host))
    assert_false(report_eq(with_host, new_report()))
    assert_true(report_eq(with_host, with_host))
    var other = new_report()
    other.look_failed = "x"
    assert_false(report_eq(new_report(), other))


def test_sections_dues_hosts_and_macs_compare_field_by_field() raises:
    var item = linux_item("openssl", "1", "2", True, False)
    var same = linux_item("openssl", "1", "2", True, False)
    var other = linux_item("openssl", "1", "3", True, False)
    assert_true(due_eq(item, same))
    assert_false(due_eq(item, other))
    var left = List[DueItem]()
    left.append(item.copy())
    var right = List[DueItem]()
    right.append(same.copy())
    assert_true(dues_eq(left, right))
    right.append(other.copy())
    assert_false(dues_eq(left, right))
    var changed = List[DueItem]()
    changed.append(other.copy())
    assert_false(dues_eq(left, changed))

    assert_true(host_eq(new_host(os_name="a"), new_host(os_name="a")))
    assert_false(host_eq(new_host(os_name="a"), new_host(os_name="b")))

    assert_true(mac_eq(None, None))
    assert_false(mac_eq(None, Optional(new_mac())))
    assert_false(mac_eq(Optional(new_mac()), None))
    assert_true(mac_eq(Optional(new_mac()), Optional(new_mac())))
    assert_false(mac_eq(Optional(new_mac()), Optional(mac_facts(authrestart_supported=True))))

    var base = Section.empty()
    assert_true(section_eq(base, Section.empty()))
    var by_host = Section.empty()
    by_host.host = new_host(os_name="a")
    assert_false(section_eq(base, by_host))
    var by_xcodes = Section.empty()
    by_xcodes.xcodes.append(new_xcode(version="15"))
    assert_false(section_eq(base, by_xcodes))
    var more_xcodes = Section.empty()
    more_xcodes.xcodes.append(new_xcode(version="16"))
    assert_false(section_eq(by_xcodes, more_xcodes))
    var by_mac = mac_section(Optional(new_mac()))
    assert_false(section_eq(base, by_mac))
    var by_due = due_section(left.copy())
    assert_false(section_eq(base, by_due))
    var by_unparsed = Section.empty()
    by_unparsed.unparsed = 1
    assert_false(section_eq(base, by_unparsed))
    assert_true(section_eq(by_due, due_section(left.copy())))


def test_describe_names_the_fields_of_a_report() raises:
    assert_equal(
        describe(new_report()),
        'looked_unix=0 look_failed="" unparsed=0 due_left_out=0 host=none due=[] mac=absent',
    )
    var report = new_report()
    report.looked_unix = START
    report.look_failed = "boom"
    report.unparsed_lines = 3
    report.due_left_out = 2
    report.host = Optional(new_host(os_name="ubuntu", os_version="24.04", running_kernel="6.8"))
    report.due.append(linux_item("openssl", "1", "2", True, False))
    report.due.append(linux_item("curl", "3", "4", False, False))
    report.mac = Optional(new_mac())
    assert_equal(
        describe(report),
        'looked_unix=2000000000 look_failed="boom" unparsed=3 due_left_out=2'
        + " host=os=ubuntu 24.04 build= serial= running=6.8 newest= boot_id= boot_unix=0"
        + " due=[MAINTENANCE_KIND_LINUX 1->2 openssl sec=true reboot=false;"
        + " MAINTENANCE_KIND_LINUX 3->4 curl sec=false reboot=false] mac=present",
    )
    assert_equal(
        describe_due(
            new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REBOOT), "a", "b", True, "kernel", False)
        ),
        "MAINTENANCE_KIND_REBOOT a->b kernel sec=false reboot=true",
    )
    assert_equal(
        describe_host(
            new_host(
                os_name="n",
                os_version="v",
                os_build="b",
                hardware_serial="s",
                running_kernel="r",
                newest_kernel="w",
                boot_id="i",
                boot_unix=9,
            )
        ),
        "os=n v build=b serial=s running=r newest=w boot_id=i boot_unix=9",
    )


def test_the_makers_give_what_their_names_say() raises:
    var section = due_section(List[DueItem]())
    assert_true(section_eq(section, Section.empty()))
    var account = new_account(False)
    assert_true(account.present and account.secure_token and account.hidden)
    assert_false(account.admin)
    assert_true(new_account(True).admin)
    var tools = new_tools()
    assert_false(tools.receipt or tools.files)
    assert_equal(tools.version, "")
    var set_tools = new_tools(True, True, "16.1")
    assert_true(set_tools.receipt and set_tools.files)
    assert_equal(set_tools.version, "16.1")
    var plain = mac_facts()
    assert_equal(plain.filevault.value, 0)
    assert_false(plain.authrestart_supported)
    assert_false(Bool(plain.data_free_bytes))
    assert_false(Bool(plain.update_account))
    assert_false(Bool(plain.command_line_tools))
    assert_equal(len(plain.mdm_conflicts), 0)
    var full = mac_facts(filevault=2, authrestart_supported=True, data_free_bytes=Optional(UInt64(5)))
    assert_equal(full.filevault.value, 2)
    assert_equal(full.data_free_bytes.value(), 5)
    var report = new_report()
    report.due.append(linux_item("a", "1", "2", False, False))
    report.due.append(linux_item("b", "1", "2", False, False))
    assert_equal(labels_of(report), _two("a", "b"))
    assert_equal(repeat("ab", 3), "ababab")
    assert_equal(repeat("ab", 0), "")
    var log = RecordingLog()
    var copy = log.copy()
    copy.line("one")
    log.line("two")
    assert_equal(log.lines(), _two("one", "two"))
    assert_equal(copy.lines(), _two("one", "two"))


def test_a_scripted_collector_answers_fails_updates_and_counts_its_calls() raises:
    var calls = calls_notes()
    var look = Look(LinuxScope(LinuxScope.SECURITY), _one("hostkeeper"))
    var answering = ScriptedCollector.answering("apt", due_section(_due("a")), calls)
    assert_equal(answering.name(), "apt")
    assert_equal(answering.calls_made(), 0)
    assert_equal(_labels_of_section(answering.collect(look)), _one("a"))
    assert_equal(answering.calls_made(), 1)
    var copy = answering.copy()
    copy.fail("boom")
    var reason = String()
    try:
        _ = answering.collect(look)
    except e:
        reason = e
    assert_equal(reason, "boom")
    copy.succeed(Section.empty())
    assert_equal(len(answering.collect(look).due), 0)
    assert_equal(answering.calls_made(), 3)

    var failing = ScriptedCollector.failing("dnf", "no", calls)
    var failed = String()
    try:
        _ = failing.collect(look)
    except e:
        failed = e
    assert_equal(failed, "no")
    assert_equal(failing.calls_made(), 1)

    var found = List[Found]()
    found.append(Found("nginx", True, False))
    found.append(Found("hostkeeper", True, False))
    found.append(Found("curl", False, False))
    var updating = ScriptedCollector.updating(found^, calls)
    assert_equal(updating.name(), "updating")
    assert_equal(_labels_of_section(updating.collect(look)), _one("nginx"))
    var all = Look(LinuxScope(LinuxScope.ALL), _one("hostkeeper"))
    assert_equal(_labels_of_section(updating.collect(all)), _two("nginx", "curl"))

    var clock = UnixSource.manual(START)
    var slow = ScriptedCollector.slow(clock, 200, calls)
    assert_equal(slow.name(), "slow")
    var slow_reason = String()
    try:
        _ = slow.collect(look)
    except e:
        slow_reason = e
    assert_equal(slow_reason, "the lock was held")
    assert_equal(clock.unix_secs(), START + 200)


def test_a_scripted_set_gives_its_collectors_in_order_and_refuses_one_past_the_end() raises:
    var calls = calls_notes()
    var set = ScriptedSet.of2(
        ScriptedCollector.answering("one", due_section(_due("a")), calls),
        ScriptedCollector.answering("two", Section.empty(), calls),
    )
    assert_equal(set.count(), 2)
    assert_equal(set.name_at(0), "one")
    assert_equal(set.name_at(1), "two")
    var look = Look(LinuxScope(LinuxScope.SECURITY), List[String]())
    assert_equal(_labels_of_section(set.collect_at(0, look)), _one("a"))
    var past = String()
    try:
        _ = set.collect_at(2, look)
    except e:
        past = e
    assert_equal(past, "no collector 2")
    var before = String()
    try:
        _ = set.collect_at(-1, look)
    except e:
        before = e
    assert_equal(before, "no collector -1")
    assert_equal(ScriptedSet().count(), 0)
    assert_equal(ScriptedSet.of(ScriptedCollector.answering("x", Section.empty(), calls)).count(), 1)


def test_a_rig_that_started_no_look_cannot_run_one() raises:
    var r = simple(ScriptedSet())
    var refused = String()
    try:
        r.run_look()
    except e:
        refused = e
    assert_equal(refused, "no look was started")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
