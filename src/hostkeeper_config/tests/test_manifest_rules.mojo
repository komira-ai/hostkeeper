# =============================================================================
# test_manifest_rules.mojo -- what a manifest's reader and the release checks
# share: the daemon's version floor, the class and reason of each refusal, the
# name of a boot step, the health URL and the paths a package may not place a
# file at. The port of crates/hostkeeper-config/tests/manifest.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import (
    BadHostkeeperVersion,
    Class,
    DRAIN_STEP,
    HealthUrlError,
    Hook,
    HostkeeperVersion,
    MAX_BOOT_NAME,
    ManifestRefusal,
    RESUME_STEP,
    Timeouts,
    check_health_url,
    is_boot_step,
    is_drain_step,
    is_resume_step,
    is_within,
    refused_prefixes,
    step_names,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _version(text: String) raises -> HostkeeperVersion:
    return HostkeeperVersion.parse(text)


def _bad_version(text: String) raises -> BadHostkeeperVersion:
    """The error `text` is refused with; raises when it is a version."""
    var caught = Optional[BadHostkeeperVersion]()
    try:
        _ = HostkeeperVersion.parse(text)
    except e:
        caught = Optional[BadHostkeeperVersion](e)
    if not caught:
        raise Error(String("read as a hostkeeper version: ") + text)
    return caught.take()


def _health_refusal(
    run: List[String], url: String
) raises -> HealthUrlError:
    """The error the health URL `url` is refused with; raises when it passes."""
    var caught = Optional[HealthUrlError]()
    try:
        check_health_url("tierstore", run, url)
    except e:
        caught = Optional[HealthUrlError](e)
    if not caught:
        raise Error(String("the health URL passed: ") + url)
    return caught.take()


def _no_units() -> List[String]:
    return List[String]()


# Proves each of the three numbers is kept and the text prints back as it came.
# Catches a version read other than as three whole numbers.
def test_a_hostkeeper_version_is_three_whole_numbers_and_prints_as_it_came() raises:
    var texts = List[String]()
    texts.append("0.4.0")
    texts.append("1.2.3")
    texts.append("0.0.0")
    texts.append("10.20.30")
    for i in range(len(texts)):
        assert_equal(String(_version(texts[i])), texts[i])
    var v = _version("1.20.300")
    assert_true(v == HostkeeperVersion(UInt64(1), UInt64(20), UInt64(300)))
    assert_equal(v.major, UInt64(1))
    assert_equal(v.minor, UInt64(20))
    assert_equal(v.patch, UInt64(300))


# Proves versions compare by the numbers in turn, so 0.10.0 is above 0.9.99
# and a patch only decides between two equal minors. Catches versions ordered
# as text.
def test_hostkeeper_versions_are_ordered_by_the_three_numbers_in_turn() raises:
    assert_true(_version("0.10.0") > _version("0.9.99"))
    assert_true(_version("1.0.0") > _version("0.99.99"))
    assert_true(_version("0.4.1") > _version("0.4.0"))
    assert_true(_version("0.4.0") == _version("0.4.0"))
    assert_true(_version("0.9.99") < _version("0.10.0"))
    assert_true(_version("0.4.0") <= _version("0.4.0"))
    assert_true(_version("0.4.0") >= _version("0.4.0"))
    assert_false(_version("0.4.0") > _version("0.4.0"))
    assert_false(_version("0.4.0") < _version("0.4.0"))


# Proves a pre-release, a build suffix, two or four numbers, a leading zero, an
# empty part or a number past 64 bits is refused, naming the text, with the
# rule in the message. Catches a malformed floor read as a version.
def test_a_malformed_hostkeeper_version_is_refused_naming_the_text() raises:
    var texts = List[String]()
    texts.append("9.0.0-rc.1")
    texts.append("9.0.0+build")
    texts.append("9.0")
    texts.append("192.0.2.4")
    texts.append("192.0.2.1.5")
    texts.append("09.0.0")
    texts.append("v9.0.0")
    texts.append("")
    texts.append("9..0")
    texts.append("99999999999999999999.0.0")
    texts.append("-1.0.0")
    texts.append("1.2.x")
    for i in range(len(texts)):
        var refused = _bad_version(texts[i])
        assert_equal(refused.kind, BadHostkeeperVersion.BAD)
        assert_equal(
            String(refused),
            String('"')
            + texts[i]
            + '" is not major.minor.patch: three whole numbers without leading zeros or a suffix',
        )
        assert_true("major.minor.patch" in String(refused))
        assert_equal(refused.text, texts[i])


# Proves DaemonTooOld alone is the Environment class with `daemon_too_old`,
# every refusal of the package itself is Release with `manifest_mismatch`, and
# each prints what was wrong. Catches a refusal of another class or reason.
def test_each_refusal_has_its_class_and_reason_token_and_says_what_was_wrong() raises:
    var refusals = List[ManifestRefusal]()
    refusals.append(ManifestRefusal.unreadable("it is not UTF-8 text"))
    refusals.append(ManifestRefusal.invalid("hook.timeout_secs.verify", "is 0"))
    refusals.append(
        ManifestRefusal.daemon_too_old(_version("9.0.0"), _version("0.4.0"))
    )
    var kinds = List[Int]()
    kinds.append(ManifestRefusal.UNREADABLE)
    kinds.append(ManifestRefusal.INVALID)
    kinds.append(ManifestRefusal.DAEMON_TOO_OLD)
    var classes = List[Class]()
    classes.append(Class.RELEASE)
    classes.append(Class.RELEASE)
    classes.append(Class.ENVIRONMENT)
    var reasons = List[String]()
    reasons.append("manifest_mismatch")
    reasons.append("manifest_mismatch")
    reasons.append("daemon_too_old")
    var texts = List[String]()
    texts.append("the manifest cannot be read: it is not UTF-8 text")
    texts.append("the manifest's hook.timeout_secs.verify is 0")
    texts.append("the package needs hostkeeper 9.0.0; this daemon is 0.4.0")
    for i in range(len(refusals)):
        assert_equal(refusals[i].kind, kinds[i])
        assert_true(refusals[i].class_() == classes[i])
        assert_equal(refusals[i].reason(), reasons[i])
        assert_equal(String(refusals[i]), texts[i])
    assert_equal(String(Class.RELEASE), "Release")
    assert_equal(String(Class.ENVIRONMENT), "Environment")


# Proves a boot step is 1 to 64 bytes of a-z, 0-9 and _, and none of the step
# names an update has. Catches a boot step named outside the grammar.
def test_a_boot_step_is_a_reason_token_that_is_none_of_the_steps() raises:
    var good = List[String]()
    good.append("restore")
    good.append("a")
    good.append("step_2")
    good.append("0")
    good.append(_repeat("a", MAX_BOOT_NAME))
    for i in range(len(good)):
        assert_true(is_boot_step(good[i]), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("Restore")
    bad.append("re-store")
    bad.append("re store")
    bad.append("restore\n")
    bad.append(_repeat("a", MAX_BOOT_NAME + 1))
    for i in range(len(bad)):
        assert_false(is_boot_step(bad[i]), bad[i])
    var steps = step_names()
    for i in range(len(steps)):
        assert_false(is_boot_step(steps[i]), steps[i])
    assert_equal(len(steps), 8)
    assert_equal(MAX_BOOT_NAME, 64)


# Proves `boot` may name neither drain nor resume, both being words of the
# contract. Catches a boot step that every start of the daemon would run as a
# cordon, or as the lifting of an operator's cordon.
def test_a_boot_step_may_not_be_drain_or_resume() raises:
    var steps = step_names()
    assert_true("drain" in steps and "resume" in steps)
    assert_equal(DRAIN_STEP, "drain")
    assert_equal(RESUME_STEP, "resume")
    assert_false(is_boot_step("drain"))
    assert_false(is_boot_step("resume"))
    # A longer name is no step's word.
    assert_true(is_boot_step("drained"))


# Proves drain and resume each take their own word or any name boot may take,
# and no other step's word, the other's included. Catches a name outside the
# grammar, or one naming another step of the contract, being accepted.
def test_drain_and_resume_take_their_own_word_or_a_boot_name() raises:
    var drain_good = List[String]()
    drain_good.append("drain")
    drain_good.append("quiesce")
    drain_good.append("step_2")
    drain_good.append(_repeat("a", MAX_BOOT_NAME))
    for i in range(len(drain_good)):
        assert_true(is_drain_step(drain_good[i]), drain_good[i])
    var resume_good = List[String]()
    resume_good.append("resume")
    resume_good.append("unquiesce")
    resume_good.append("step_2")
    resume_good.append(_repeat("a", MAX_BOOT_NAME))
    for i in range(len(resume_good)):
        assert_true(is_resume_step(resume_good[i]), resume_good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("Drain")
    bad.append("dr-ain")
    bad.append(_repeat("a", MAX_BOOT_NAME + 1))
    for i in range(len(bad)):
        assert_false(is_drain_step(bad[i]), bad[i])
        assert_false(is_resume_step(bad[i]), bad[i])
    var steps = step_names()
    for i in range(len(steps)):
        if steps[i] != "drain":
            assert_false(is_drain_step(steps[i]), String("drain = ") + steps[i])
        if steps[i] != "resume":
            assert_false(is_resume_step(steps[i]), String("resume = ") + steps[i])


# Proves the IPv4 loopback and ::1 in any spelling pass, with a port or a path.
# Catches a loopback health URL being refused.
def test_a_health_url_to_a_loopback_literal_passes() raises:
    var urls = List[String]()
    urls.append("http://127.0.0.1/healthz")
    urls.append("http://127.0.0.1:8080/healthz")
    urls.append("http://[::1]:8080")
    urls.append("http://[::1]:{port}/")
    urls.append("http://[0:0:0:0:0:0:0:1]:{port}/healthz")
    urls.append("http://[0::1]:{port}/")
    for i in range(len(urls)):
        check_health_url("tierstore", _no_units(), urls[i])


# Proves another scheme or host is refused for the loopback rule, a loose URL
# is refused for the URL grammar, and both texts read as the Rust ones. Catches
# a non-loopback or malformed health URL being passed.
def test_a_health_url_that_is_not_http_to_a_loopback_literal_is_refused() raises:
    var not_loopback = List[String]()
    not_loopback.append("https://127.0.0.1:{port}/healthz")
    not_loopback.append("http://localhost:{port}/healthz")
    not_loopback.append("http://127.0.0.2:{port}/healthz")
    not_loopback.append("http://[::2]:{port}/")
    not_loopback.append("http://192.0.2.1:{port}/healthz")
    not_loopback.append("http://[2001:db8::1]:{port}/")
    not_loopback.append("http://[::ffff:127.0.0.1]:{port}/")
    not_loopback.append("http://[::]:{port}/")
    not_loopback.append("http://0.0.0.0:{port}/")
    for i in range(len(not_loopback)):
        var refused = _health_refusal(_no_units(), not_loopback[i])
        assert_equal(refused.kind, HealthUrlError.NOT_LOOPBACK)
        assert_equal(
            String(refused),
            "is not an http:// URL to a loopback address (127.0.0.1 or [::1])",
        )
    var loose = List[String]()
    loose.append("http://[::1:{port}/")
    loose.append("http://127.0.0.1:{port}/{port}")
    loose.append("http://127.0.0.1:{port}/a?b")
    loose.append("127.0.0.1:{port}")
    loose.append("http://127.0.0.1:0/")
    loose.append("")
    for i in range(len(loose)):
        var refused = _health_refusal(_no_units(), loose[i])
        assert_equal(refused.kind, HealthUrlError.SYNTAX)
    var syntax = _health_refusal(_no_units(), "127.0.0.1")
    assert_equal(syntax.kind, HealthUrlError.SYNTAX)
    assert_equal(String(syntax), "has no `://`")
    assert_equal(
        String(HealthUrlError.not_loopback()),
        "is not an http:// URL to a loopback address (127.0.0.1 or [::1])",
    )


# Proves a {port} URL is refused naming the first run unit that is not an
# instance named by its port, and passes when every unit is such an instance or
# nothing runs. Catches a {port} URL passed with a run unit that has no port.
def test_a_port_placeholder_needs_every_run_unit_to_be_an_instance_named_by_its_port() raises:
    var url = String("http://127.0.0.1:{port}/healthz")
    var both = List[String]()
    both.append("tierstore@9301.service")
    both.append("tierstore@9302.service")
    check_health_url("tierstore", both, url)
    check_health_url("tierstore", _no_units(), url)
    var units = List[String]()
    units.append("tierstore-cache.service")
    units.append("tierstore-a@main.service")
    units.append("tierstore@0.service")
    units.append("tierstore.service")
    for i in range(len(units)):
        var run = List[String]()
        run.append("tierstore@9301.service")
        run.append(units[i])
        var refused = _health_refusal(run, url)
        assert_equal(refused.kind, HealthUrlError.PORT_WITHOUT_INSTANCE)
        assert_equal(refused.unit, units[i])
        assert_equal(
            String(refused),
            String('has {port}, but the run unit "')
            + units[i]
            + '" is not an instance with a port number',
        )
    assert_equal(
        String(HealthUrlError.port_without_instance("tierstore.service")),
        'has {port}, but the run unit "tierstore.service" is not an instance with a port number',
    )
    var plain = List[String]()
    plain.append("tierstore.service")
    check_health_url("tierstore", plain, "http://127.0.0.1:8080/healthz")


# Proves every refused prefix refuses itself and what lies below it and no
# sibling whose name only starts the same, and that hostkeeper's own, the
# updater's, the unit directory and the system's are all listed. Catches a
# prefix list that lets a package place a file in those directories.
def test_the_refused_prefixes_cover_the_directories_a_package_may_not_place_a_file_in() raises:
    var prefixes = refused_prefixes()
    for i in range(len(prefixes)):
        var prefix = prefixes[i]
        assert_true(is_within(prefix, prefix), prefix)
        assert_true(is_within(prefix + "/x/y", prefix), prefix)
        assert_false(is_within(prefix + "x", prefix), prefix)
    var own = List[String]()
    own.append("/etc/hostkeeper")
    own.append("/var/lib/hostkeeper")
    own.append("/etc/systemd/system")
    own.append("/usr")
    own.append("/boot")
    own.append("/var/lib")
    for i in range(len(own)):
        assert_true(own[i] in prefixes, own[i])
    assert_equal(len(prefixes), 8)
    assert_equal(prefixes[0], "/etc/hostkeeper")
    assert_equal(prefixes[1], "/etc/updater")
    assert_equal(prefixes[2], "/var/lib/hostkeeper")
    assert_equal(prefixes[3], "/var/lib/updater")
    assert_equal(prefixes[4], "/etc/systemd/system")
    assert_equal(prefixes[5], "/usr")
    assert_equal(prefixes[6], "/boot")
    assert_equal(prefixes[7], "/var/lib")


def _hook_with(rollback_defer: Optional[UInt64]) -> Hook:
    var command = List[String]()
    command.append("hook")
    return Hook(
        command^,
        Optional[String](),  # boot
        Optional[String](),  # drain
        Optional[String](),  # resume
        UInt64(2500),  # verify_deadline_secs
        Optional[UInt64](),  # promotion_ceiling_secs
        UInt32(3),  # cleanup_retries
        Timeouts(
            Optional[UInt64](),  # prepare
            UInt64(300),  # cutover
            UInt64(600),  # verify
            UInt64(1500),  # rollback
            UInt64(1300),  # cleanup
            Optional[UInt64](),  # uninstall
        ),
        rollback_defer,
    )


# Proves a hook that declares no rollback window has the bound of its
# `rollback`, and one that declares a window has it. Catches a window taken
# from a constant, or a declared one not used.
def test_a_rollback_window_is_declared_or_the_bound_of_rollback() raises:
    var hook = _hook_with(Optional[UInt64]())
    assert_equal(hook.rollback_defer_secs(), UInt64(1500))
    var declared = _hook_with(Optional[UInt64](UInt64(960)))
    assert_equal(declared.rollback_defer_secs(), UInt64(960))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
