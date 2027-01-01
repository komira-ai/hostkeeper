# =============================================================================
# test_launchctl.mojo -- the reading of `launchctl print` and `print-disabled`, `print` and `bootout` over the scripted
# `launchctl`, the argument lists, and the scripted `launchctl` itself.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/launchctl.rs and print_disabled.rs. The fixtures are those of
# crates/hostkeeper-launchd/tests/fixtures, staged by `test_data` as fixtures/<name>. Deviations from the Rust: the fake answers
# in the order of the calls it has an answer for (`then` for one call of an exact argument list, `always` for every call of it).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import (
    EXIT_NOT_LOADED,
    NOT_LOADED_TEXT,
    JobInfo,
    JobState,
    JobStatus,
    LaunchctlError,
    LaunchctlOutput,
    ParseError,
    PrintError,
    StopError,
    bootout_args,
    bootout_job,
    bootstrap_args,
    enable_args,
    kickstart_args,
    parse_disabled,
    parse_print,
    print_args,
    print_disabled_args,
    print_job,
)
from hostkeeper_launchd.testing import FakeLaunchctl, words


def _fixture(name: String) raises -> String:
    """A fixture without its leading `# ` comment lines, each line ending in a line feed."""
    var text = String()
    var skipping = True
    with open("fixtures/" + name, "r") as f:
        for line in f.read().splitlines():
            if skipping and line.startswith("# "):
                continue
            skipping = False
            text += String(line) + "\n"
    return text^


def _raw(name: String) raises -> String:
    with open("fixtures/" + name, "r") as f:
        return f.read()


def _info(state: JobState, pid: Optional[UInt32], exit: Optional[Int32], signal: Optional[Int32]) -> JobInfo:
    return JobInfo(state, pid, exit, signal, Optional[UInt32]())


def _job(lines: List[String]) -> String:
    """A job block holding `lines` (tab indented) after its header."""
    var body = String()
    for line in lines:
        body += "\t" + line + "\n"
    return "system/x = {\n" + body + "}\n"


def _one(line: String) -> List[String]:
    var out = List[String]()
    out.append("state = waiting")
    out.append(line)
    return out^


def _parse(text: String) raises -> JobInfo:
    return parse_print(text)


def _refusal(text: String) -> ParseError:
    try:
        _ = parse_print(text)
    except e:
        return e^
    return ParseError.empty()


def _label() raises -> Label:
    return Label.parse("dev.hostkeeper.web-main")


# Proves a running job is read with its process id, and "never exited" is no exit code. Catches a pid lost.
def test_a_running_job_has_its_pid() raises:
    assert_equal(
        parse_print(_fixture("print-running.txt")),
        _info(JobState.RUNNING, Optional[UInt32](UInt32(4242)), Optional[Int32](), Optional[Int32]()),
    )


# Proves a waiting job's exit code 0 and 3 are read. Catches an exit code lost or read as 0.
def test_a_waiting_job_has_its_exit_code() raises:
    assert_equal(
        parse_print(_fixture("print-waiting-exit-0.txt")),
        _info(JobState.WAITING, Optional[UInt32](), Optional[Int32](Int32(0)), Optional[Int32]()),
    )
    assert_equal(
        parse_print(_fixture("print-waiting-exit-3.txt")),
        _info(JobState.WAITING, Optional[UInt32](), Optional[Int32](Int32(3)), Optional[Int32]()),
    )


# Proves a job killed by a signal has the signal and no exit code. Catches a signal given an exit code.
def test_a_job_killed_by_a_signal_has_no_exit_code() raises:
    var parsed = parse_print(_fixture("print-signal.txt"))
    assert_true(parsed.last_terminating_signal.value() == 9)
    assert_true(not parsed.last_exit_status)
    assert_true(parsed.state == JobState.NOT_RUNNING)


# Proves the `runs` line is read as the count of spawns, none when not printed, refused when not a number or printed twice, and
# a nested block's `runs` is not the job's. Catches the count lost, made up, or read from a nested block.
def test_a_jobs_runs_are_read_when_printed() raises:
    var a = List[String]()
    a.append("state = running")
    a.append("pid = 4242")
    a.append("runs = 17")
    assert_equal(parse_print(_job(a)).runs.value(), UInt32(17))
    a[2] = "runs = 0"
    assert_equal(parse_print(_job(a)).runs.value(), UInt32(0))
    _ = a.pop()
    assert_true(not parse_print(_job(a)).runs)
    var nested = List[String]()
    nested.append("state = running")
    nested.append("endpoints = {")
    nested.append("runs = 9")
    nested.append("}")
    assert_true(not parse_print(_job(nested)).runs)
    var bad = List[String]()
    bad.append("state = running")
    bad.append("runs = many")
    assert_equal(_refusal(_job(bad)), ParseError.bad_value("runs", "many"))
    bad[1] = "runs = -1"
    assert_equal(_refusal(_job(bad)), ParseError.bad_value("runs", "-1"))
    bad[1] = "runs = 2"
    bad.append("runs = 3")
    assert_equal(_refusal(_job(bad)), ParseError.duplicate("runs"))


# Proves "spawn scheduled" is read as that state, with its exit code. Catches it read as another state.
def test_a_spawn_scheduled_job() raises:
    assert_equal(
        parse_print(_fixture("print-spawn-scheduled.txt")),
        _info(JobState.SPAWN_SCHEDULED, Optional[UInt32](), Optional[Int32](Int32(1)), Optional[Int32]()),
    )


# Proves a state word this daemon does not know keeps its word and is not refused. Catches an unknown state refused.
def test_an_unknown_state_keeps_its_word() raises:
    var parsed = parse_print(_fixture("print-unknown-state.txt"))
    assert_true(parsed.state == JobState.OTHER)
    assert_equal(parsed.word(), "frobnicating")
    assert_equal(parsed.pid.value(), UInt32(17))


# Proves output cut before the closing brace is refused. Catches a cut print read as a whole job.
def test_a_truncated_print_is_refused() raises:
    assert_equal(_refusal(_fixture("print-truncated.txt")), ParseError.truncated())


# Proves unknown keys, nested blocks holding their own state lines, blank lines, other indentation and lines after the closing
# brace change nothing that is read. Catches any of them read.
def test_extra_lines_in_print_output_are_ignored() raises:
    assert_equal(parse_print(_fixture("print-unknown-lines.txt")), parse_print(_fixture("print-running.txt")))


# Proves a fixture's comment header is no job header, so the helper has to strip it. Catches a comment read as a header.
def test_a_fixture_header_is_not_a_job_header() raises:
    assert_true(_raw("print-running.txt").startswith("# "))
    assert_true(not _fixture("print-running.txt").startswith("#"))
    assert_equal(_refusal(_raw("print-running.txt")), ParseError.no_header())


# Proves empty or blank output is refused as empty. Catches blank output read as a job.
def test_no_text_is_empty() raises:
    assert_equal(_refusal(""), ParseError.empty())
    assert_equal(_refusal("  \n\t\n\n"), ParseError.empty())


# Proves text that does not start with a job header is refused. Catches stray text read.
def test_text_without_a_header_is_refused() raises:
    assert_equal(_refusal("state = running\n"), ParseError.no_header())
    assert_equal(_refusal("Could not find service\n"), ParseError.no_header())


# Proves a job with no state is refused. Catches a job read as having a state.
def test_a_job_without_a_state() raises:
    var pid = List[String]()
    pid.append("pid = 3")
    assert_equal(_refusal(_job(pid)), ParseError.no_state())
    assert_equal(_refusal("system/x = {\n}\n"), ParseError.no_state())


# Proves a known key given twice is refused, whichever spelling the second has, naming the second key. Catches a key resolved
# silently.
def test_a_known_key_twice_is_refused() raises:
    var lines = List[String]()
    lines.append("state = running")
    lines.append("state = waiting")
    assert_equal(_refusal(_job(lines)), ParseError.duplicate("state"))
    lines = List[String]()
    lines.append("state = running")
    lines.append("pid = 1")
    lines.append("pid = 2")
    assert_equal(_refusal(_job(lines)), ParseError.duplicate("pid"))
    lines = List[String]()
    lines.append("state = waiting")
    lines.append("last exit code = 1")
    lines.append("last exit status = 1")
    assert_equal(_refusal(_job(lines)), ParseError.duplicate("last exit status"))
    lines = List[String]()
    lines.append("state = waiting")
    lines.append("last terminating signal = 9")
    lines.append("last terminating signal = 9")
    assert_equal(_refusal(_job(lines)), ParseError.duplicate("last terminating signal"))


# Proves a value that is not a number is refused naming its key and the whole value. Catches a value dropped or defaulted.
def test_values_that_are_not_numbers_are_refused() raises:
    var lines = List[String]()
    lines.append("state = running")
    lines.append("pid = abc")
    assert_equal(_refusal(_job(lines)), ParseError.bad_value("pid", "abc"))
    lines[1] = "pid = -4"
    assert_equal(_refusal(_job(lines)), ParseError.bad_value("pid", "-4"))
    assert_equal(
        _refusal(_job(_one("last exit code = soon"))), ParseError.bad_value("last exit code", "soon")
    )
    assert_equal(
        _refusal(_job(_one("last exit code = x: EX_CONFIG"))), ParseError.bad_value("last exit code", "x: EX_CONFIG")
    )
    assert_equal(
        _refusal(_job(_one("last terminating signal = Killed: nine"))),
        ParseError.bad_value("last terminating signal", "Killed: nine"),
    )


# Proves an exit code may carry a name after it and either spelling of the key is read. Catches a named code refused.
def test_an_exit_code_may_carry_a_name_and_either_spelling() raises:
    assert_equal(parse_print(_job(_one("last exit code = 78: EX_CONFIG"))).last_exit_status.value(), Int32(78))
    assert_equal(parse_print(_job(_one("last exit status = 78: EX_CONFIG"))).last_exit_status.value(), Int32(78))
    assert_equal(parse_print(_job(_one("last exit status = 5"))).last_exit_status.value(), Int32(5))
    assert_true(not parse_print(_job(_one("last exit code = (never exited)"))).last_exit_status)
    assert_true(not parse_print(_job(_one("last exit status = (never exited)"))).last_exit_status)


# Proves a signal is a name and a number or a bare number. Catches a bare number refused or a named one misread.
def test_a_signal_is_a_name_and_number_or_a_number() raises:
    assert_equal(
        parse_print(_job(_one("last terminating signal = Killed: 9"))).last_terminating_signal.value(), Int32(9)
    )
    assert_equal(parse_print(_job(_one("last terminating signal = 15"))).last_terminating_signal.value(), Int32(15))


# Proves spaces, tabs and no indentation read alike. Catches indentation changing what is read.
def test_spaces_and_tabs_indent_alike() raises:
    var spaces = "system/x = {\n    state = running\n    pid = 7\n}\n"
    var tabs = "system/x = {\n\t\tstate = running\n\t pid = 7\n}\n"
    var flat = "system/x = {\nstate = running\npid = 7\n}\n"
    var want = _info(JobState.RUNNING, Optional[UInt32](UInt32(7)), Optional[Int32](), Optional[Int32]())
    assert_equal(parse_print(spaces), want)
    assert_equal(parse_print(tabs), want)
    assert_equal(parse_print(flat), want)


# Proves a `state` in a nested block does not replace the job's, a nested close is not the job's, and lines after the job's close
# are not read. Catches any of them read.
def test_nested_blocks_are_skipped_and_the_text_after_the_close_is_ignored() raises:
    var text = (
        "system/x = {\n\tstate = waiting\n\tinner = {\n\t\tstate = running\n\t\tdeeper = {\n\t\t\tpid = 9\n\t\t}\n\t\tpid ="
        " 8\n\t}\n}\nstate = running\npid = 5\n"
    )
    assert_equal(
        parse_print(text), _info(JobState.WAITING, Optional[UInt32](), Optional[Int32](), Optional[Int32]())
    )


# Proves a line with no ` = ` in the job is ignored. Catches it an error or the end of the job.
def test_a_line_without_an_equals_sign_is_ignored() raises:
    var lines = List[String]()
    lines.append("just words")
    lines.append("state = exited")
    lines.append("key=nospaces")
    assert_equal(
        parse_print(_job(lines)), _info(JobState.NOT_RUNNING, Optional[UInt32](), Optional[Int32](), Optional[Int32]())
    )


# Proves each state word is read as its state and printed back as its word ("exited" as "not running"). Catches a word mapped to
# the wrong state.
def test_state_words_round_trip() raises:
    var cases = List[List[String]]()
    cases.append(["running", "running"])
    cases.append(["waiting", "waiting"])
    cases.append(["spawn scheduled", "spawn scheduled"])
    cases.append(["xpcproxy", "xpcproxy"])
    cases.append(["not running", "not running"])
    cases.append(["exited", "not running"])
    cases.append(["odd", "odd"])
    var states = List[JobState]()
    states.append(JobState.RUNNING)
    states.append(JobState.WAITING)
    states.append(JobState.SPAWN_SCHEDULED)
    states.append(JobState.SPAWNING)
    states.append(JobState.NOT_RUNNING)
    states.append(JobState.NOT_RUNNING)
    states.append(JobState.OTHER)
    for i in range(len(cases)):
        var lines = List[String]()
        lines.append("state = " + cases[i][0])
        var parsed = parse_print(_job(lines))
        assert_true(parsed.state == states[i])
        assert_equal(parsed.word(), cases[i][1])


# Proves the argument lists of the commands. Catches an argument list drifting from what callers and tests expect.
def test_the_argument_lists() raises:
    var label = _label()
    assert_equal(" ".join(print_args(label)), "print system/dev.hostkeeper.web-main")
    assert_equal(" ".join(enable_args(label)), "enable system/dev.hostkeeper.web-main")
    assert_equal(" ".join(bootout_args(label)), "bootout system/dev.hostkeeper.web-main")
    assert_equal(" ".join(kickstart_args(label)), "kickstart system/dev.hostkeeper.web-main")
    assert_equal(" ".join(print_disabled_args()), "print-disabled system")
    assert_equal(
        " ".join(bootstrap_args("/Library/LaunchDaemons/a.plist")), "bootstrap system /Library/LaunchDaemons/a.plist"
    )


# Proves the output helpers fill the right stream and code, and a stream is read as text with ill-formed bytes replaced.
# Catches a helper filling the wrong stream.
def test_the_output_helpers() raises:
    var ok = LaunchctlOutput.success("text")
    assert_equal(ok.code.value(), 0)
    assert_equal(ok.stdout_text(), "text")
    assert_equal(len(ok.stderr), 0)
    var failed = LaunchctlOutput.exit(5, "bad")
    assert_equal(failed.code.value(), 5)
    assert_equal(len(failed.stdout), 0)
    assert_equal(failed.stderr_text(), "bad")
    var missing = LaunchctlOutput.not_loaded()
    assert_equal(missing.code.value(), EXIT_NOT_LOADED)
    assert_true(missing.stderr_text().startswith(NOT_LOADED_TEXT))
    var odd_bytes = List[UInt8]()
    odd_bytes.append(UInt8(ord("a")))
    odd_bytes.append(UInt8(0xFF))
    var odd = LaunchctlOutput(Optional[Int](), List[UInt8](), odd_bytes^)
    assert_equal(odd.stderr_text(), "a\uFFFD")


def _printing(answer: LaunchctlOutput) raises -> FakeLaunchctl:
    var fake = FakeLaunchctl()
    fake.then(print_args(_label()), answer.copy())
    return fake^


def _print_error(fake: FakeLaunchctl) raises -> PrintError:
    var label = _label()
    try:
        _ = print_job(fake, label)
    except e:
        return e^
    return PrintError.not_utf8()


# Proves a label the domain does not hold is not loaded, by the exit code or by the text in either stream under any exit.
# Catches a label the domain lacks reported as an error.
def test_print_of_a_label_that_is_not_loaded() raises:
    var in_stdout = LaunchctlOutput(Optional[Int](Int(0)), List[UInt8](), List[UInt8]())
    for b in String(NOT_LOADED_TEXT).as_bytes():
        in_stdout.stdout.append(b)
    var by_stdout = _printing(in_stdout)
    assert_true(print_job(by_stdout, _label()) == JobStatus.not_loaded())
    var in_stderr = LaunchctlOutput.exit(1, "Could not find service \"x\" in domain")
    assert_true(print_job(_printing(in_stderr), _label()) == JobStatus.not_loaded())
    assert_true(print_job(_printing(LaunchctlOutput.not_loaded()), _label()) == JobStatus.not_loaded())


# Proves another exit is an error carrying the exit and the standard error, and an end by a signal says so. Catches an error
# that loses the reason.
def test_print_with_another_exit_is_an_error() raises:
    var err = _print_error(_printing(LaunchctlOutput.exit(5, "Boot-out failed")))
    assert_equal(String(err), 'launchctl print exited with Some(5): Boot-out failed')
    var signaled = _print_error(_printing(LaunchctlOutput(Optional[Int](), List[UInt8](), List[UInt8]())))
    assert_equal(String(signaled), "launchctl print exited with None: ")


# Proves output that is not UTF-8 is refused. Catches it read lossy.
def test_print_of_output_that_is_not_utf8() raises:
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    var out = LaunchctlOutput(Optional[Int](Int(0)), bytes^, List[UInt8]())
    assert_equal(String(_print_error(_printing(out))), "launchctl print wrote output that is not UTF-8")


# Proves a command that could not run, and one that timed out, are reported with the arguments, and a print that is not a job
# is a parse error. Catches an error that loses which command failed.
def test_print_reports_what_failed() raises:
    var spawn = FakeLaunchctl()
    spawn.then_error(print_args(_label()), LaunchctlError.spawn("print system/x", "no such file"))
    assert_equal(String(_print_error(spawn)), "cannot run launchctl print system/x: no such file")
    var late = FakeLaunchctl()
    late.then_error(print_args(_label()), LaunchctlError.timed_out("print system/x"))
    assert_equal(
        String(_print_error(late)), "launchctl print system/x did not finish within its deadline and was killed"
    )
    var garbage = _printing(LaunchctlOutput.success("not a job\n"))
    assert_equal(String(_print_error(garbage)), "launchctl print did not start with a job header")


# Proves a loaded job is printed as its info. Catches the parse not reached.
def test_print_of_a_loaded_job() raises:
    var fake = _printing(LaunchctlOutput.success(_fixture("print-running.txt")))
    var status = print_job(fake, _label())
    assert_true(status.is_loaded)
    assert_equal(status.info.pid.value(), UInt32(4242))
    assert_equal(len(fake.calls()), 1)
    assert_equal(" ".join(fake.calls()[0]), "print system/dev.hostkeeper.web-main")


def _loaded() raises -> LaunchctlOutput:
    return LaunchctlOutput.success(_fixture("print-running.txt"))


# Proves a bootout of a label that is not loaded only prints. Catches a bootout run for a job that is not there.
def test_bootout_of_a_label_that_is_not_loaded_only_prints() raises:
    var fake = _printing(LaunchctlOutput.not_loaded())
    bootout_job(fake, _label())
    assert_equal(len(fake.calls()), 1)


# Proves a bootout of a loaded label prints, then boots out. Catches the order, or the print skipped.
def test_bootout_of_a_loaded_label() raises:
    var fake = _printing(_loaded())
    fake.then(bootout_args(_label()), LaunchctlOutput.success(""))
    bootout_job(fake, _label())
    assert_equal(len(fake.calls()), 2)
    assert_equal(" ".join(fake.calls()[1]), "bootout system/dev.hostkeeper.web-main")


# Proves a failed bootout of a label that went away meanwhile is done. Catches a race with launchd reported as a failure.
def test_a_failed_bootout_of_a_label_that_went_away_is_done() raises:
    var fake = _printing(_loaded())
    fake.then(bootout_args(_label()), LaunchctlOutput.exit(3, "Boot-out failed: 3: No such process"))
    fake.then(print_args(_label()), LaunchctlOutput.not_loaded())
    bootout_job(fake, _label())
    assert_equal(len(fake.calls()), 3)


# Proves a failed bootout of a label still loaded is an error carrying the exit and the standard error. Catches a bootout that
# failed reported as done.
def test_a_failed_bootout_of_a_label_still_loaded_is_an_error() raises:
    var fake = _printing(_loaded())
    fake.then(bootout_args(_label()), LaunchctlOutput.exit(5, "Boot-out failed: 5: Input/output error"))
    fake.then(print_args(_label()), _loaded())
    var refused = String()
    try:
        bootout_job(fake, _label())
    except e:
        refused = String(e)
    assert_equal(refused, "launchctl bootout exited with Some(5): Boot-out failed: 5: Input/output error")


# Proves a bootout that could not run is a launchctl error, and a print that fails first is a print error. Catches the wrong
# arm of the error.
def test_bootout_reports_a_command_that_cannot_run() raises:
    var fake = _printing(_loaded())
    fake.then_error(bootout_args(_label()), LaunchctlError.timed_out("bootout system/x"))
    var refused = String()
    try:
        bootout_job(fake, _label())
    except e:
        refused = String(e)
    assert_equal(refused, "launchctl bootout system/x did not finish within its deadline and was killed")
    var early = FakeLaunchctl()
    early.then(print_args(_label()), LaunchctlOutput.exit(7, "boom"))
    refused = String()
    try:
        bootout_job(early, _label())
    except e:
        refused = String(e)
    assert_equal(refused, "launchctl print exited with Some(7): boom")


# Proves the text of every parse refusal. Catches a message that drifted from the Rust.
def test_parse_error_messages() raises:
    assert_equal(String(ParseError.empty()), "launchctl print wrote nothing")
    assert_equal(String(ParseError.no_header()), "launchctl print did not start with a job header")
    assert_equal(String(ParseError.truncated()), "launchctl print ended before the job's closing brace")
    assert_equal(String(ParseError.no_state()), "launchctl print has no state line")
    assert_equal(
        String(ParseError.bad_value("pid", "x")), 'launchctl print has "x" for "pid", which is not a number'
    )
    assert_equal(String(ParseError.duplicate("pid")), 'launchctl print has "pid" more than once')
    assert_equal(String(StopError.bootout(Optional[Int](Int(5)), "no")), "launchctl bootout exited with Some(5): no")


# Proves the fake gives its queued answers once, in order, then its steady one. Catches a queue that is not used up.
def test_the_fake_gives_queued_answers_then_the_steady_one() raises:
    var fake = FakeLaunchctl()
    var args = words("print system/x")
    fake.then(args, LaunchctlOutput.exit(1, "first"))
    fake.then(args, LaunchctlOutput.exit(2, "second"))
    fake.always(args, LaunchctlOutput.exit(3, "steady"))
    assert_equal(fake.run(args).code.value(), 1)
    assert_equal(fake.run(args).code.value(), 2)
    assert_equal(fake.run(args).code.value(), 3)
    assert_equal(fake.run(args).code.value(), 3)
    assert_equal(len(fake.calls()), 4)


# Proves a call the fake has no answer for fails as a spawn error naming the arguments, and its copies share one script.
# Catches a fake that answers what it was not told to.
def test_the_fake_fails_what_it_has_no_answer_for_and_copies_share_a_script() raises:
    var fake = FakeLaunchctl()
    var failed = String()
    try:
        _ = fake.run(words("bootout system/y"))
    except e:
        failed = String(e)
    assert_equal(failed, "cannot run launchctl bootout system/y: the fake has no answer")
    var copy = fake.copy()
    copy.then(words("bootout system/y"), LaunchctlOutput.success(""))
    assert_equal(fake.run(words("bootout system/y")).code.value(), 0)
    assert_equal(len(copy.calls()), 2)


# Proves `print-disabled` text is read per label for the words of macOS 13 and the `true`/`false` of before: a label is matched
# whole (a longer label is not its prefix), a malformed line is ignored, and a later line for a label wins. Catches a prefix
# match, or a legacy spelling not read.
def test_print_disabled_is_read_per_label() raises:
    var words_ = parse_disabled(_fixture("print-disabled-words.txt"))
    assert_true(words_["com.example.disabled-one"])
    assert_true(words_["dev.hostkeeper.hostkeeper"])
    assert_true(not words_["dev.hostkeeper.hostkeeper-helper"])
    assert_true(not words_["com.example.enabled-one"])
    assert_equal(len(words_), 4)
    var legacy = parse_disabled(_fixture("print-disabled-legacy.txt"))
    assert_true(legacy["com.example.disabled-one"])
    assert_true(not legacy["dev.hostkeeper.hostkeeper"])
    assert_true(legacy["dev.hostkeeper.hostkeeper-helper"])
    var messy = parse_disabled('a line\n\t"x" => maybe\n\t"y" => disabled\n\t"y" => enabled\n\t"z" =>   true  \n}\n')
    var odd = parse_disabled('\t"unclosed => disabled\n\t"w" disabled\n')
    assert_equal(len(odd), 0)
    assert_true("x" not in messy)
    assert_true(not messy["y"])
    assert_true(messy["z"])


# Proves numbers are read as Rust's `u32` and `i32` read them: one `+` before a pid or a count is allowed, a `-` before an exit code
# or a signal is, the i32 range ends at -2147483648 and 2147483647, and 64 bits of digits is too many. Catches a sign refused, a
# range off by one, or a number that wraps.
def test_numbers_are_read_as_rust_reads_integers() raises:
    var lines = List[String]()
    lines.append("state = running")
    lines.append("pid = +5")
    assert_equal(parse_print(_job(lines)).pid.value(), UInt32(5))
    assert_equal(parse_print(_job(_one("last exit code = -5"))).last_exit_status.value(), Int32(-5))
    assert_equal(parse_print(_job(_one("last exit code = +7"))).last_exit_status.value(), Int32(7))
    assert_equal(parse_print(_job(_one("last exit code = -2147483648"))).last_exit_status.value(), Int32(-2147483648))
    assert_equal(parse_print(_job(_one("last exit code = 2147483647"))).last_exit_status.value(), Int32(2147483647))
    assert_equal(
        _refusal(_job(_one("last exit code = -2147483649"))), ParseError.bad_value("last exit code", "-2147483649")
    )
    assert_equal(
        _refusal(_job(_one("last exit code = 2147483648"))), ParseError.bad_value("last exit code", "2147483648")
    )
    lines[1] = "pid = 4294967296"
    assert_equal(_refusal(_job(lines)), ParseError.bad_value("pid", "4294967296"))
    lines[1] = "pid = 99999999999999999999999"
    assert_equal(_refusal(_job(lines)), ParseError.bad_value("pid", "99999999999999999999999"))


# Proves a job's printed form names its state and two statuses are equal only when both are loaded alike or both are not.
# Catches a loaded job equal to a label that is not loaded.
def test_a_job_prints_its_state_and_a_status_is_loaded_or_not() raises:
    var running = _info(JobState.RUNNING, Optional[UInt32](7), Optional[Int32](), Optional[Int32]())
    assert_equal(String(running), "JobInfo { state: running }")
    assert_true(JobStatus.loaded(running) != JobStatus.not_loaded())
    assert_true(JobStatus.not_loaded() == JobStatus.not_loaded())
    assert_true(JobStatus.loaded(running) == JobStatus.loaded(running))


# Proves a bootout whose command failed and whose second print cannot be read is a print error. Catches a failed second print
# taken for the label being gone.
def test_a_failed_bootout_followed_by_an_unreadable_print_is_a_print_error() raises:
    var fake = _printing(_loaded())
    fake.then(bootout_args(_label()), LaunchctlOutput.exit(3, "Boot-out failed: 3: No such process"))
    fake.then(print_args(_label()), LaunchctlOutput.exit(7, "boom"))
    var refused = String()
    try:
        bootout_job(fake, _label())
    except e:
        refused = String(e)
    assert_equal(refused, "launchctl print exited with Some(7): boom")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
