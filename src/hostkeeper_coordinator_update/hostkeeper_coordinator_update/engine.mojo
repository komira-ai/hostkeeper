# =============================================================================
# engine.mojo -- what the updater asks of Docker and of the coordinator, through
# `curl`: the Engine API over its unix socket, and `GET /v1/version` over HTTPS.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/engine.rs (the adapters
# `CurlEngine` and `CurlProbe`; the traits `Engine` and `Probe` and the value
# `Probed` are in ports.mojo). Each adapter runs `curl` through an `Exec`, so a
# test checks the exact command line against a fake one and nothing reaches
# Docker or the network.
#
# Where only a library's own text differs from Rust's, the Rust prefix is kept
# and the Mojo library's text follows: the text of a JSON parse error (komira's
# `json`), and the reason a request body file could not be written (the
# message of `files.write_private`). Rust's refusal of a socket path that is not
# UTF-8 does not apply: a Mojo `String` is always text.
# =============================================================================

from json import JsonValue, parse_json_bytes, parse_json_value

from hostkeeper_config import debug_str

from hostkeeper_coordinator_update.contract import Version
from hostkeeper_coordinator_update.files import join, remove_if_there, write_private
from hostkeeper_coordinator_update.ports import Engine, Exec, PortError, Probe, Probed, Ran

comptime ENGINE_API = "v1.43"
"""The Engine API version every request names."""

comptime REQUEST_BODY = "engine-request.json"
"""The file in the download directory a request body is written to (mode 0600)
and removed from."""

comptime CURL_LIMIT_MS: Int = 30 * 60 * 1000
"""How long the machine's `Exec` lets one curl run, in milliseconds."""

comptime CURL_MAX_OUTPUT: Int = 64 << 20
"""How many bytes of output the machine's `Exec` keeps of one curl run."""

comptime _NO_BODY: Int = 0
comptime _JSON_BODY: Int = 1
comptime _TAR_BODY: Int = 2


@fieldwise_init
struct Reply(Copyable, Movable):
    """What curl printed: the status and the body."""

    var status: Int
    """The HTTP status."""
    var body: List[UInt8]
    """The body, without the line break `--write-out` adds."""


def _text(bytes: List[UInt8]) -> String:
    """`bytes` as text, as Rust's `from_utf8_lossy` reads them: what is not
    UTF-8 becomes U+FFFD."""
    return String(from_utf8_lossy=Span(bytes))


def _status(digits: Span[UInt8, _]) -> Optional[Int]:
    """The status a `u16` parse of `digits` gives: decimal digits with an
    optional leading `+`, at most 65535."""
    var at = 0
    var n = len(digits)
    if n > 0 and digits[0] == 43:
        at = 1
    if at >= n:
        return Optional[Int]()
    var value = 0
    while at < n:
        var b = digits[at]
        if b < 48 or b > 57:
            return Optional[Int]()
        value = value * 10 + Int(b - 48)
        if value > 65535:
            return Optional[Int]()
        at += 1
    return Optional[Int](value)


def split_reply(stdout: List[UInt8]) -> Optional[Reply]:
    """Splits what curl printed with `--write-out '\\n%{http_code}'`: the
    body, a line break, the status. None when there is no such tail."""
    var cut = -1
    var i = len(stdout) - 1
    while i >= 0:
        if stdout[i] == 10:
            cut = i
            break
        i -= 1
    if cut < 0:
        return Optional[Reply]()
    var status = _status(Span(stdout)[cut + 1 : len(stdout)])
    if not status:
        return Optional[Reply]()
    var body = List[UInt8]()
    body.extend(Span(stdout)[0:cut])
    return Optional[Reply](Reply(status.value(), body^))


def _curl[X: Exec](mut exec: X, program: String, args: List[String], what: String) raises PortError -> Reply:
    """Runs `curl` with `args`; the reply, or why there is none."""
    var ran = Ran(False, List[UInt8](), List[UInt8]())
    try:
        ran = exec.spawn(program, args)
    except e:
        raise PortError(what, program + " could not be started: " + String(e))
    if not ran.success:
        var said = _text(ran.stderr)
        raise PortError(what, "curl failed: " + String(said.strip()))
    var reply = split_reply(ran.stdout)
    if not reply:
        raise PortError(what, "curl printed no HTTP status")
    return reply.value().copy()


def _said(reply: Reply) -> String:
    """The text of a reply body, trimmed, for an error."""
    return String(_text(reply.body).strip())


def _data(content_type: String, path: String) -> List[String]:
    """The arguments that send the file `path` as the request body of type
    `content_type`."""
    var args = List[String]()
    args.append("--header")
    args.append("Content-Type: " + content_type)
    args.append("--data-binary")
    args.append("@" + path)
    return args^


def _write_body(file: String, json: JsonValue) raises PortError:
    """Writes `json` to `file`, which is made new with mode 0600."""
    try:
        remove_if_there(file, "remove " + file)
    except:
        pass
    var text = json.serialize()
    try:
        write_private(file, text.as_bytes(), "write " + file)
    except e:
        # Rust's text is `write <file>: <io error>`; the reason is the Mojo
        # library's.
        raise PortError("", String(e))


def _error_line(line: String) -> Optional[String]:
    """The error of one line of docker's load stream: a JSON object with an
    `error`, its text when a string, else its JSON."""
    try:
        var v = parse_json_value(line)
        if not v.is_object() or not v.has("error"):
            return Optional[String]()
        var why = v.get("error")
        if why.is_string():
            return Optional[String](why.as_string())
        return Optional[String](why.serialize())
    except:
        return Optional[String]()


def _id_of(made: JsonValue) -> Optional[String]:
    """`made["Id"]` when it is a string."""
    try:
        if not made.is_object() or not made.has("Id"):
            return Optional[String]()
        var id = made.get("Id")
        if not id.is_string():
            return Optional[String]()
        return Optional[String](id.as_string())
    except:
        return Optional[String]()


struct CurlEngine[X: Exec & Copyable](Engine, Movable):
    """The Engine API through `curl --unix-socket`."""

    var exec: Self.X
    """What starts curl (public: a test reads its fake's record)."""
    var curl: String
    """The program that is run, `curl` or a path."""
    var socket: String
    """The docker socket."""
    var scratch: String
    """The directory a JSON body is written to for the length of a request."""

    def __init__(out self, exec: Self.X, curl: String, socket: String, scratch: String):
        """An engine that runs `curl` through `exec`, over the docker socket
        `socket`, writing request bodies in `scratch`."""
        self.exec = exec.copy()
        self.curl = curl.copy()
        self.socket = socket.copy()
        self.scratch = scratch.copy()

    def _request(
        mut self, method: String, path: String, kind: Int, json: JsonValue, tar: String
    ) raises PortError -> Reply:
        """One request; the reply, whatever its status."""
        var what = "docker " + method + " " + path
        var args = List[String]()
        args.append("-q")
        args.append("--silent")
        args.append("--show-error")
        args.append("--unix-socket")
        args.append(self.socket)
        args.append("-X")
        args.append(method)
        var file = join(self.scratch, REQUEST_BODY)
        if kind == _JSON_BODY:
            args.extend(_data("application/json", file))
        elif kind == _TAR_BODY:
            args.extend(_data("application/x-tar", tar))
        args.append("--write-out")
        args.append("\n%{http_code}")
        args.append("http://localhost/" + ENGINE_API + path)
        if kind == _JSON_BODY:
            try:
                _write_body(file, json)
            except e:
                raise PortError(what, e.why)
        var failure = Optional[PortError]()
        var got = Optional[Reply]()
        try:
            got = Optional[Reply](_curl(self.exec, self.curl, args, what))
        except e:
            failure = Optional[PortError](e.copy())
        if kind == _JSON_BODY:
            # A body that cannot be removed is replaced by the next request's.
            try:
                remove_if_there(file, "remove " + file)
            except:
                pass
        if failure:
            raise failure.value().copy()
        return got.value().copy()

    def _expect(
        mut self, method: String, path: String, kind: Int, json: JsonValue, tar: String, ok: List[Int]
    ) raises PortError -> Reply:
        """A request that must answer one of `ok`; the reply."""
        var reply = self._request(method, path, kind, json, tar)
        for i in range(len(ok)):
            if ok[i] == reply.status:
                return reply^
        raise PortError("docker " + method + " " + path, "HTTP " + String(reply.status) + ": " + _said(reply))

    def _inspect(mut self, path: String) raises PortError -> Optional[JsonValue]:
        """An inspect: the JSON, none for a 404."""
        var reply = self._expect("GET", path, _NO_BODY, JsonValue.null(), "", [200, 404])
        if reply.status == 404:
            return Optional[JsonValue]()
        try:
            return Optional[JsonValue](parse_json_bytes(reply.body))
        except e:
            raise PortError("docker GET " + path, "not JSON: " + String(e))

    def container(mut self, name_or_id: String) raises PortError -> Optional[JsonValue]:
        """The inspect JSON of the container `name_or_id`."""
        return self._inspect("/containers/" + name_or_id + "/json")

    def image(mut self, reference: String) raises PortError -> Optional[JsonValue]:
        """The inspect JSON of the image `reference` (a tag or an id)."""
        return self._inspect("/images/" + reference + "/json")

    def load(mut self, tar: String) raises PortError:
        """Loads the image tarball `tar`; an error line in docker's stream is
        an error."""
        var reply = self._expect("POST", "/images/load", _TAR_BODY, JsonValue.null(), tar, [200])
        # The answer is a stream of JSON lines; one with an `error` is a load that failed.
        var lines = _text(reply.body).split("\n")
        for i in range(len(lines)):
            var line = String(lines[i])
            if line.endswith("\r"):
                var cut = String(line[byte=: line.byte_length() - 1])
                line = cut^
            var why = _error_line(line)
            if why:
                raise PortError("docker POST /images/load", why.value())

    def create(mut self, name: String, body: JsonValue) raises PortError -> String:
        """Creates the container `name` from `body`; its id."""
        var path = "/containers/create?name=" + name
        var what = "docker POST " + path
        var reply = self._expect("POST", path, _JSON_BODY, body, "", [201])
        var made = JsonValue.null()
        try:
            made = parse_json_bytes(reply.body)
        except e:
            raise PortError(what, "not JSON: " + String(e))
        var id = _id_of(made)
        if not id:
            raise PortError(what, "the answer has no Id")
        return id.value()

    def stop(mut self, id: String, timeout_secs: UInt64) raises PortError:
        """Stops the container, SIGKILL after `timeout_secs`."""
        var path = "/containers/" + id + "/stop?t=" + String(timeout_secs)
        _ = self._expect("POST", path, _NO_BODY, JsonValue.null(), "", [204, 304])

    def start(mut self, id: String) raises PortError:
        """Starts the container."""
        var path = "/containers/" + id + "/start"
        _ = self._expect("POST", path, _NO_BODY, JsonValue.null(), "", [204, 304])

    def remove(mut self, id: String) raises PortError:
        """Deletes the container; its volumes are kept."""
        var path = "/containers/" + id
        _ = self._expect("DELETE", path, _NO_BODY, JsonValue.null(), "", [204])

    def rename(mut self, id: String, name: String) raises PortError:
        """Renames the container."""
        var path = "/containers/" + id + "/rename?name=" + name
        _ = self._expect("POST", path, _NO_BODY, JsonValue.null(), "", [204])

    def logs(mut self, id: String, tail: UInt32) raises PortError -> String:
        """The last `tail` lines the container wrote, standard output and
        error together."""
        var path = "/containers/" + id + "/logs?stdout=1&stderr=1&tail=" + String(tail)
        var reply = self._expect("GET", path, _NO_BODY, JsonValue.null(), "", [200])
        return demultiplex(reply.body)


def demultiplex(stream: List[UInt8]) -> String:
    """The text of a multiplexed log stream: frames of an 8-byte header (the
    stream, three zero bytes, the payload's length as a big-endian u32) and the
    payload. A stream that does not parse as frames (a container with a
    terminal writes plain text) is returned as it is."""
    var text = List[UInt8]()
    var n = len(stream)
    var at = 0
    while at < n:
        if n - at < 8:
            return _text(stream)
        if stream[at] > 2 or stream[at + 1] != 0 or stream[at + 2] != 0 or stream[at + 3] != 0:
            return _text(stream)
        var size = (
            (Int(stream[at + 4]) << 24)
            | (Int(stream[at + 5]) << 16)
            | (Int(stream[at + 6]) << 8)
            | Int(stream[at + 7])
        )
        if n - at - 8 < size:
            return _text(stream)
        text.extend(Span(stream)[at + 8 : at + 8 + size])
        at += 8 + size
    return _text(text)


def _version_of(body: List[UInt8]) -> Optional[Version]:
    """`body["version"]` as a version, when it is one."""
    var text = String()
    try:
        var v = parse_json_bytes(body)
        if not v.is_object() or not v.has("version"):
            return Optional[Version]()
        var field = v.get("version")
        if not field.is_string():
            return Optional[Version]()
        text = field.as_string()
    except:
        return Optional[Version]()
    try:
        return Optional[Version](Version.parse(text))
    except:
        return Optional[Version]()


struct CurlProbe[X: Exec & Copyable](Probe, Movable):
    """The coordinator's version route through `curl` over HTTPS, trusting the
    CA file alone."""

    var exec: Self.X
    """What starts curl (public: a test reads its fake's record)."""
    var curl: String
    """The program that is run, `curl` or a path."""
    var url: String
    """`https://<host>[:<port>]`."""
    var ca_file: String
    """The one file of certificates that are trusted."""

    def __init__(out self, exec: Self.X, curl: String, url: String, ca_file: String):
        """A probe that runs `curl` through `exec` against `url`, trusting the
        certificates of `ca_file` alone."""
        self.exec = exec.copy()
        self.curl = curl.copy()
        self.url = url.copy()
        self.ca_file = ca_file.copy()

    def version(mut self, at_least: Optional[Version]) -> Probed:
        """`GET /v1/version`, with `?at_least=` when given."""
        var query = String()
        if at_least:
            query = "?at_least=" + String(at_least.value())
        var url = self.url + "/v1/version" + query
        var what = "GET " + url
        var args = List[String]()
        args.append("-q")
        args.append("--silent")
        args.append("--show-error")
        args.append("--proto")
        args.append("=https")
        args.append("--tlsv1.2")
        args.append("--max-redirs")
        args.append("0")
        args.append("--cacert")
        args.append(self.ca_file)
        args.append("--max-time")
        args.append("10")
        args.append("--write-out")
        args.append("\n%{http_code}")
        args.append("--url")
        args.append(url)
        var reply = Reply(0, List[UInt8]())
        try:
            reply = _curl(self.exec, self.curl, args, what)
        except e:
            return Probed.failed(String(e))
        if reply.status == 200:
            var version = _version_of(reply.body)
            if version:
                return Probed.running(version.value())
            return Probed.failed(what + ": no version in " + debug_str(_said(reply)))
        if reply.status == 409:
            return Probed.older()
        if reply.status == 404:
            return Probed.not_found()
        return Probed.failed(what + ": HTTP " + String(reply.status))
