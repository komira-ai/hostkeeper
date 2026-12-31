# =============================================================================
# engine tests: the exact command lines `coordinator-update` gives `curl` for
# the Docker Engine API and for the coordinator's version route, and how each
# answer is read.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/tests_engine.rs. The `Exec` is
# a script (`FakeExec`); no program runs. Each of its tests ports but the one
# that refuses a docker socket path that is not UTF-8 does not apply, because a
# Mojo `String` is always text. Where Rust's test names the text of an io error
# or of serde_json's parse error, this port names Rust's prefix and checks that
# the library's own text follows.
# =============================================================================

from json import JsonValue, parse_json_value
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_update.contract import Version
from hostkeeper_coordinator_update.engine import CurlEngine, CurlProbe
from hostkeeper_coordinator_update.fakes_exec import FakeExec, FakeReply, bytes_of
from hostkeeper_coordinator_update.files import join, make_dirs, path_exists
from hostkeeper_coordinator_update.ports import Probed

comptime Engine = CurlEngine[FakeExec]
comptime Probing = CurlProbe[FakeExec]

comptime SOCKET = "/run/docker.sock"


def _scratch(name: String) raises -> String:
    """A scratch directory of the test `name`."""
    var dir = test_tmpdir() + "/engine-" + name
    make_dirs(dir, "make " + dir)
    return dir


def _engine_args(method: String, tail: List[String]) -> List[String]:
    """The arguments every Engine API call starts with, then `tail`."""
    var args = List[String]()
    args.append("-q")
    args.append("--silent")
    args.append("--show-error")
    args.append("--unix-socket")
    args.append(SOCKET)
    args.append("-X")
    args.append(method)
    args.extend(tail.copy())
    return args^


def _last(args: List[String]) -> String:
    return args[len(args) - 1]


def _same_args(got: List[String], want: List[String]) raises:
    """Asserts the two argument lists are equal, element by element."""
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _raw(values: List[Int]) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _container_error(mut engine: Engine, name: String) -> String:
    """The text of the error `engine.container(name)` raises."""
    try:
        _ = engine.container(name)
    except e:
        return String(e)
    return "no error"


def _load_error(mut engine: Engine, tar: String) -> String:
    try:
        engine.load(tar)
    except e:
        return String(e)
    return "no error"


def _create_error(mut engine: Engine, body: JsonValue) -> String:
    try:
        _ = engine.create("n", body)
    except e:
        return String(e)
    return "no error"


def _logs_error(mut engine: Engine) -> String:
    try:
        _ = engine.logs("abc", 50)
    except e:
        return String(e)
    return "no error"


# Proves: an inspect is a GET through the unix socket with the exact argument list, a 200 is the answer's JSON and a 404 is none; the container and image paths and the program name are as given.
# Catches: a wrong argument order, a missing `--unix-socket`, a 404 raised as an error, or an image inspected at a container path.
def test_an_inspect_is_a_get_through_the_unix_socket_and_a_404_is_none() raises:
    var dir = _scratch("inspect")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(200, '{"Id":"abc"}'))
    replies.append(FakeReply.says(404, '{"message":"No such container"}'))
    replies.append(FakeReply.says(200, '{"Id":"img"}'))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    var first = engine.container("hostkeeper-coordinator")
    assert_true(Bool(first))
    assert_equal(first.value().serialize(), '{"Id":"abc"}')
    var second = engine.container("gone")
    assert_false(Bool(second))
    var third = engine.image("sha256:abc")
    assert_true(Bool(third))
    assert_equal(third.value().serialize(), '{"Id":"img"}')
    var calls = exec.calls()
    var tail = List[String]()
    tail.append("--write-out")
    tail.append("\n%{http_code}")
    tail.append("http://localhost/v1.43/containers/hostkeeper-coordinator/json")
    var want = _engine_args("GET", tail)
    var got = List[String]()
    got.extend(calls[0][1:])
    _same_args(got, want)
    assert_equal(_last(calls[1]), "http://localhost/v1.43/containers/gone/json")
    assert_equal(_last(calls[2]), "http://localhost/v1.43/images/sha256:abc/json")
    assert_equal(calls[0][0], "curl")


# Proves: a failing call says what curl or docker said: an HTTP status with the trimmed body, curl's trimmed stderr, a program that could not start (named as configured), a reply with no status line, a body that is not JSON, an empty body, and a line break with a status that is not a number.
# Catches: an error text that drops the status or the trimming, a started-program error that names `curl` instead of the configured path, or a body parsed when the status was not 200 or 404.
def test_a_call_that_fails_says_what_curl_or_docker_said() raises:
    var dir = _scratch("errors")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(500, "  boom \n"))
    replies.append(FakeReply.ended(False, List[UInt8](), bytes_of("curl: (7) Couldn't connect\n")))
    replies.append(FakeReply.cannot("no such program"))
    replies.append(FakeReply.ended(True, bytes_of("no status here"), List[UInt8]()))
    replies.append(FakeReply.says(200, "not json"))
    replies.append(FakeReply.says(204, ""))
    replies.append(FakeReply.ended(True, bytes_of("\nabc"), List[UInt8]()))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "/opt/curl", SOCKET, dir)
    var head = "docker GET /containers/a/json: "
    assert_equal(_container_error(engine, "a"), head + "HTTP 500: boom")
    assert_equal(_container_error(engine, "a"), head + "curl failed: curl: (7) Couldn't connect")
    assert_equal(_container_error(engine, "a"), head + "/opt/curl could not be started: no such program")
    assert_equal(_container_error(engine, "a"), head + "curl printed no HTTP status")
    # Rust's text ends with serde_json's message; here komira json's follows.
    var not_json = _container_error(engine, "a")
    assert_true(not_json.startswith(head + "not JSON: "), not_json)
    assert_true(not_json.byte_length() > (head + "not JSON: ").byte_length(), not_json)
    assert_equal(_container_error(engine, "a"), head + "HTTP 204: ")
    assert_equal(_container_error(engine, "a"), head + "curl printed no HTTP status")
    assert_equal(exec.calls()[2][0], "/opt/curl")


# Proves: a load sends the tarball as an application/x-tar --data-binary file with the exact argument list, accepts a stream whose lines are progress, text that is not JSON or JSON that is not an object, and fails on a line with an `error` (its text when a string, its JSON when not) and on a non-200 status.
# Catches: a load that ignores an error line in a 200 stream, an error object printed as a bare word, or a wrong content type or body flag.
def test_a_load_sends_the_tarball_and_reads_the_error_lines_of_the_stream() raises:
    var dir = _scratch("load")
    var tar = join(dir, "image.tar")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(200, '{"stream":"Loaded image: x"}\nnot json\n[1]\n'))
    replies.append(
        FakeReply.says(
            200, '{"stream":"a"}\n{"error":"unexpected EOF","errorDetail":{"message":"unexpected EOF"}}\n'
        )
    )
    replies.append(FakeReply.says(200, '{"error":{"code":3}}\n'))
    replies.append(FakeReply.says(500, "daemon unavailable"))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    engine.load(tar)
    var tail = List[String]()
    tail.append("--header")
    tail.append("Content-Type: application/x-tar")
    tail.append("--data-binary")
    tail.append("@" + tar)
    tail.append("--write-out")
    tail.append("\n%{http_code}")
    tail.append("http://localhost/v1.43/images/load")
    var got = List[String]()
    got.extend(exec.calls()[0][1:])
    _same_args(got, _engine_args("POST", tail))
    assert_equal(_load_error(engine, tar), "docker POST /images/load: unexpected EOF")
    assert_equal(_load_error(engine, tar), 'docker POST /images/load: {"code":3}')
    assert_equal(_load_error(engine, tar), "docker POST /images/load: HTTP 500: daemon unavailable")


# Proves: a create sends its JSON body from a private (0600) file named engine-request.json in the scratch directory, with the exact argument list; the file holds the JSON during the call and is gone after, also after a failed call; the answer's Id is returned; a 409, an answer with no Id and an answer that is not JSON are errors with their texts.
# Catches: a body readable by other users, a body file left behind, a create that returns the wrong field, or a conflict that is taken for success.
def test_a_create_sends_its_body_from_a_private_file_that_is_removed_after() raises:
    var dir = _scratch("create")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(201, '{"Id":"newid","Warnings":[]}'))
    replies.append(FakeReply.says(409, '{"message":"name in use"}'))
    replies.append(FakeReply.says(201, "{}"))
    replies.append(FakeReply.says(201, "nope"))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    var body = parse_json_value('{"Image":"sha256:abc","Cmd":["serve"]}')
    assert_equal(engine.create("hostkeeper-coordinator-next", body), "newid")
    var file = join(dir, "engine-request.json")
    var tail = List[String]()
    tail.append("--header")
    tail.append("Content-Type: application/json")
    tail.append("--data-binary")
    tail.append("@" + file)
    tail.append("--write-out")
    tail.append("\n%{http_code}")
    tail.append("http://localhost/v1.43/containers/create?name=hostkeeper-coordinator-next")
    var got = List[String]()
    got.extend(exec.calls()[0][1:])
    _same_args(got, _engine_args("POST", tail))
    assert_equal(parse_json_value(exec.bodies()[0]).serialize(), body.serialize())
    assert_equal(exec.body_modes()[0], 0o600)
    assert_false(path_exists(file))

    var head = "docker POST /containers/create?name=n: "
    assert_equal(_create_error(engine, body), head + 'HTTP 409: {"message":"name in use"}')
    assert_equal(_create_error(engine, body), head + "the answer has no Id")
    # Rust's text ends with serde_json's message; here komira json's follows.
    var not_json = _create_error(engine, body)
    assert_true(not_json.startswith(head + "not JSON: "), not_json)
    assert_true(not_json.byte_length() > (head + "not JSON: ").byte_length(), not_json)
    assert_false(path_exists(file))
    var modes = exec.body_modes()
    for i in range(1, 4):
        assert_equal(modes[i], 0o600)


# Proves: a body that cannot be written (the scratch directory is not there) is an error that names the docker call and `write <file>: <why>`, and nothing is run.
# Catches: a create that runs curl anyway with a body file that does not exist, or an error that does not name the file.
def test_a_body_that_cannot_be_written_is_an_error_and_runs_nothing() raises:
    var dir = _scratch("nowrite")
    var missing = join(dir, "missing")
    var exec = FakeExec.answering(List[FakeReply]())
    var engine = Engine(exec.copy(), "curl", SOCKET, missing)
    var err = _create_error(engine, JsonValue.empty_object())
    # Rust's text ends with the io error `No such file or directory (os error 2)`; here the
    # library's reason follows.
    var want = "docker POST /containers/create?name=n: write " + join(missing, "engine-request.json") + ": "
    assert_true(err.startswith(want), err)
    assert_true(err.byte_length() > want.byte_length(), err)
    assert_equal(len(exec.calls()), 0)


# Proves: stop, start, remove and rename are a POST, a POST, a DELETE and a POST with the exact paths (the stop timeout, the new name; no volumes flag), each with the 10 arguments of a body-less request; 204 and 304 are accepted for stop and start; a 404 on rename is an error with the docker text.
# Catches: a delete that removes volumes, a stop without its timeout, a 304 refused, or a wrong method.
def test_stop_start_remove_and_rename_are_posts_and_a_delete_without_the_volumes_flag() raises:
    var dir = _scratch("verbs")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(204, ""))
    replies.append(FakeReply.says(304, ""))
    replies.append(FakeReply.says(204, ""))
    replies.append(FakeReply.says(304, ""))
    replies.append(FakeReply.says(204, ""))
    replies.append(FakeReply.says(204, ""))
    replies.append(FakeReply.says(404, '{"message":"no such container"}'))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    engine.stop("abc", 30)
    engine.stop("abc", 30)
    engine.start("abc")
    engine.start("abc")
    engine.remove("abc")
    engine.rename("abc", "hostkeeper-coordinator")
    var calls = exec.calls()
    # calls[n][0] is the program: the method is the seventh argument, the url the last.
    assert_equal(calls[0][7], "POST")
    assert_equal(_last(calls[0]), "http://localhost/v1.43/containers/abc/stop?t=30")
    assert_equal(len(calls[0]) - 1, 10)
    assert_equal(calls[2][7], "POST")
    assert_equal(_last(calls[2]), "http://localhost/v1.43/containers/abc/start")
    assert_equal(len(calls[2]) - 1, 10)
    assert_equal(calls[4][7], "DELETE")
    assert_equal(_last(calls[4]), "http://localhost/v1.43/containers/abc")
    assert_equal(len(calls[4]) - 1, 10)
    assert_equal(calls[5][7], "POST")
    assert_equal(_last(calls[5]), "http://localhost/v1.43/containers/abc/rename?name=hostkeeper-coordinator")
    assert_equal(len(calls[5]) - 1, 10)
    var failed = String()
    try:
        engine.rename("abc", "n")
    except e:
        failed = String(e)
    assert_equal(
        failed,
        'docker POST /containers/abc/rename?name=n: HTTP 404: {"message":"no such container"}',
    )


def _frame(stream: UInt8, text: String) -> List[UInt8]:
    """A frame of Docker's multiplexed stream."""
    var n = text.byte_length()
    var out = List[UInt8]()
    out.append(stream)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))
    out.extend(Span(text.as_bytes()))
    return out^


def _lossy(bytes: List[UInt8]) -> String:
    return String(from_utf8_lossy=Span(bytes))


# Proves: logs are read without the frame headers of the multiplexed stream (both streams, in order); a plain-text stream, a truncated frame, a frame of an unknown stream and a frame longer than the stream come back as they are; an empty stream is empty; a 404 is an error with the docker text; the path carries stdout, stderr and the tail.
# Catches: frame headers left in the text, a stream that does not parse being dropped or cut, a frame length read past the end, or a missing tail.
def test_logs_are_read_without_the_frame_headers_of_the_multiplexed_stream() raises:
    var dir = _scratch("logs")
    var framed = _frame(1, "line one\n")
    framed.extend(_frame(2, "line two\n"))
    var truncated = _frame(1, "ok\n")
    truncated.extend(_raw([1, 0, 0, 0, 0, 0, 0, 9, 97]))
    var bad_stream = _frame(1, "ok\n")
    bad_stream.extend(_frame(7, "x"))
    var huge = _raw([1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 97])
    var replies = List[FakeReply]()
    replies.append(FakeReply.says_bytes(200, framed))
    replies.append(FakeReply.says(200, "plain text from a terminal\n"))
    replies.append(FakeReply.says_bytes(200, truncated))
    replies.append(FakeReply.says_bytes(200, bad_stream))
    replies.append(FakeReply.says(200, ""))
    replies.append(FakeReply.says_bytes(200, huge))
    replies.append(FakeReply.says(404, '{"message":"gone"}'))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    assert_equal(engine.logs("abc", 50), "line one\nline two\n")
    assert_equal(
        _last(exec.calls()[0]),
        "http://localhost/v1.43/containers/abc/logs?stdout=1&stderr=1&tail=50",
    )
    assert_equal(engine.logs("abc", 50), "plain text from a terminal\n")
    assert_equal(engine.logs("abc", 50), _lossy(truncated))
    assert_equal(engine.logs("abc", 50), _lossy(bad_stream))
    assert_equal(engine.logs("abc", 50), "")
    assert_equal(engine.logs("abc", 50), _lossy(huge))
    assert_equal(
        _logs_error(engine),
        'docker GET /containers/abc/logs?stdout=1&stderr=1&tail=50: HTTP 404: {"message":"gone"}',
    )


def _version(text: String) raises -> Version:
    return Version.parse(text)


# Proves: the version probe is a GET with the exact pinned argument list (https only, TLS 1.2, no redirects, the CA file alone, a 10 second limit, the url last), a 200 with a version is Running, and a 409 with `at_least` is Older and puts `?at_least=` on the url.
# Catches: a probe that trusts the system roots, follows a redirect or lets the TLS floor drop, a lost query, or a 409 read as running.
def test_the_version_probe_is_a_pinned_https_get_trusting_only_the_ca_file() raises:
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(200, '{"version":"0.1.219","commit":"0123456789ab"}'))
    replies.append(FakeReply.says(409, '{"error":"coordinator_older"}'))
    var exec = FakeExec.answering(replies^)
    var probe = Probing(exec.copy(), "curl", "https://c.example.com:8444", "/etc/hostkeeper/coordinator-ca.pem")
    assert_equal(probe.version(Optional[Version]()), Probed.running(_version("0.1.219")))
    var want = List[String]()
    for a in [
        "curl",
        "-q",
        "--silent",
        "--show-error",
        "--proto",
        "=https",
        "--tlsv1.2",
        "--max-redirs",
        "0",
        "--cacert",
        "/etc/hostkeeper/coordinator-ca.pem",
        "--max-time",
        "10",
        "--write-out",
        "\n%{http_code}",
        "--url",
        "https://c.example.com:8444/v1/version",
    ]:
        want.append(String(a))
    _same_args(exec.calls()[0], want)
    assert_equal(probe.version(Optional[Version](_version("0.1.220"))), Probed.older())
    assert_equal(_last(exec.calls()[1]), "https://c.example.com:8444/v1/version?at_least=0.1.220")


# Proves: the probe tells a missing route (404: NotFound) from trouble: a body that is not JSON, a version that is not a version, an unexpected status, a curl failure and a program that cannot start each fail with their exact text.
# Catches: a 404 reported as a failure, a bad body reported as running, or a failure text that loses the url or curl's message.
def test_the_version_probe_tells_a_missing_route_from_trouble() raises:
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(404, '{"error":"not_found"}'))
    replies.append(FakeReply.says(200, "<html>"))
    replies.append(FakeReply.says(200, '{"version":"x"}'))
    replies.append(FakeReply.says(503, ""))
    replies.append(FakeReply.ended(False, List[UInt8](), bytes_of("curl: (60) SSL certificate problem\n")))
    replies.append(FakeReply.cannot("no such program"))
    var exec = FakeExec.answering(replies^)
    var probe = Probing(exec.copy(), "curl", "https://c.example.com:8444", "/ca.pem")
    assert_equal(probe.version(Optional[Version]()), Probed.not_found())
    var url = "GET https://c.example.com:8444/v1/version"
    assert_equal(probe.version(Optional[Version]()), Probed.failed(url + ': no version in "<html>"'))
    assert_equal(
        probe.version(Optional[Version]()),
        Probed.failed(url + ': no version in "{\\"version\\":\\"x\\"}"'),
    )
    assert_equal(probe.version(Optional[Version]()), Probed.failed(url + ": HTTP 503"))
    assert_equal(
        probe.version(Optional[Version]()),
        Probed.failed(url + ": curl failed: curl: (60) SSL certificate problem"),
    )
    assert_equal(
        probe.version(Optional[Version]()),
        Probed.failed(url + ": curl could not be started: no such program"),
    )


# Proves: a status tail that is a lone plus sign, empty, or above 65535 is no status, so the call fails with `curl printed no HTTP status`.
def test_a_status_tail_that_is_not_a_u16_is_no_status() raises:
    var dir = _scratch("badstatus")
    var replies = List[FakeReply]()
    replies.append(FakeReply.ended(True, bytes_of("x\n+"), List[UInt8]()))
    replies.append(FakeReply.ended(True, bytes_of("x\n"), List[UInt8]()))
    replies.append(FakeReply.ended(True, bytes_of("x\n70000"), List[UInt8]()))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    var head = "docker GET /containers/a/json: "
    assert_equal(_container_error(engine, "a"), head + "curl printed no HTTP status")
    assert_equal(_container_error(engine, "a"), head + "curl printed no HTTP status")
    assert_equal(_container_error(engine, "a"), head + "curl printed no HTTP status")


# Proves: a call after the script ran out is reported as a program that could not be started (`not scripted`).
def test_a_call_past_the_script_cannot_be_started() raises:
    var dir = _scratch("notscripted")
    var exec = FakeExec.answering(List[FakeReply]())
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    assert_equal(
        _container_error(engine, "a"),
        "docker GET /containers/a/json: curl could not be started: not scripted",
    )


# Proves: a request whose body file named `engine-request.json` cannot be read by the fake makes the program fail to start, and the engine reports it as such.
def test_a_body_file_that_cannot_be_read_fails_the_start() raises:
    var dir = _scratch("unreadable")
    var exec = FakeExec.answering(List[FakeReply]())
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    var tar = join(dir, "missing/engine-request.json")
    var err = _load_error(engine, tar)
    var want = "docker POST /images/load: curl could not be started: "
    assert_true(err.startswith(want), err)
    assert_true(err.byte_length() > want.byte_length(), err)


# Proves: a load stream with CRLF line ends still reports an `error` line, without the carriage return.
def test_a_load_stream_with_crlf_line_ends_reports_its_error_line() raises:
    var dir = _scratch("crlf")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(200, '{"stream":"a"}\r\n{"error":"bad layer"}\r\n'))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    assert_equal(_load_error(engine, join(dir, "image.tar")), "docker POST /images/load: bad layer")


# Proves: a create answer whose `Id` is not a string is an error saying the answer has no Id.
def test_a_create_answer_with_a_non_string_id_has_no_id() raises:
    var dir = _scratch("numid")
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(201, '{"Id":5}'))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    assert_equal(
        _create_error(engine, JsonValue.empty_object()),
        "docker POST /containers/create?name=n: the answer has no Id",
    )


# Proves: a log stream shorter than one frame header comes back as it is.
def test_a_log_stream_shorter_than_a_frame_header_comes_back_as_it_is() raises:
    var dir = _scratch("shortlogs")
    var short = _raw([1, 0, 0])
    var replies = List[FakeReply]()
    replies.append(FakeReply.says_bytes(200, short))
    var exec = FakeExec.answering(replies^)
    var engine = Engine(exec.copy(), "curl", SOCKET, dir)
    assert_equal(engine.logs("abc", 5), _lossy(short))


# Proves: a 200 answer of the version route whose body is not an object, has no `version`, or has a `version` that is not a string is a failure naming the body.
def test_the_version_probe_refuses_a_body_without_a_string_version() raises:
    var replies = List[FakeReply]()
    replies.append(FakeReply.says(200, "[1]"))
    replies.append(FakeReply.says(200, "{}"))
    replies.append(FakeReply.says(200, '{"version":1}'))
    var exec = FakeExec.answering(replies^)
    var probe = Probing(exec.copy(), "curl", "https://c.example.com:8444", "/ca.pem")
    var url = "GET https://c.example.com:8444/v1/version"
    assert_equal(probe.version(Optional[Version]()), Probed.failed(url + ': no version in "[1]"'))
    assert_equal(probe.version(Optional[Version]()), Probed.failed(url + ': no version in "{}"'))
    assert_equal(
        probe.version(Optional[Version]()),
        Probed.failed(url + ': no version in "{\\"version\\":1}"'),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
