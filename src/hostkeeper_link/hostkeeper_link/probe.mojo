# =============================================================================
# probe.mojo -- the Remote Login probe a Mac's daemon reports in its heartbeats, as plain data.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/probe.rs: the Remote Login probe a Mac's daemon runs once at its start, as every gRPC
# heartbeat after it reports it (`HeartbeatRequest.remote_login_probe` of `hostkeeper.agent.v1`): the steps it ran, in order,
# each with its exit code and its output. The daemon makes it (`hostkeeper_daemon_mac.remote_login_probe`); this package only
# carries it. `RemoteLoginProbeSource` is the port the loop reads it through.
#
# Deviations from the Rust:
#   * `to_json` gives the compact text of the object with its keys in byte order (what `serde_json::Value::to_string` writes),
#     where the Rust gives a `Value`.
#   * An exit code is an `Int`, where the Rust's is an `i32`.
#
# Not ported: nothing. The probe is not yet a fact of `Heartbeat` (`beat`) and is not mapped by `proto_map`: the heartbeat's
# optional reports of the daemon's other cut ports go in together (see README.md, "Not ported").
# =============================================================================

from hostkeeper_link._json_out import JsonObject, array_of, strings_array


struct ProbeStep(Copyable, Equatable, Movable, Writable):
    """One step of the probe: a command it ran, or a file or socket it read."""

    var name: String
    """What the step is (`remote_login_set_on`)."""
    var argv: List[String]
    """The program and its arguments as run, or what the step read."""
    var exit_code: Optional[Int]
    """The exit status; none when nothing ran, or it could not be started, timed out or was ended by a signal."""
    var stdout: String
    """What it wrote to its standard output, or what the step read."""
    var stderr: String
    """What it wrote to its standard error."""
    var error: String
    """Why the step could not be done; empty when it was done."""
    var truncated: Bool
    """Whether `stdout` or `stderr` was cut."""

    def __init__(out self, name: String):
        """A step of `name` that ran nothing and read nothing."""
        self = Self(name, List[String]())

    def __init__(out self, name: String, var argv: List[String]):
        """A step of `name` that ran or read `argv`, with nothing known of its outcome."""
        self.name = name.copy()
        self.argv = argv^
        self.exit_code = None
        self.stdout = String()
        self.stderr = String()
        self.error = String()
        self.truncated = False

    def to_json(self) -> String:
        """The step as JSON with the wire's names."""
        var json = JsonObject()
        json.put_string("name", self.name)
        json.put("argv", strings_array(self.argv))
        if self.exit_code:
            json.put("exit_code", String(self.exit_code.value()))
        else:
            json.put("exit_code", String("null"))
        json.put_string("stdout", self.stdout)
        json.put_string("stderr", self.stderr)
        json.put_string("error", self.error)
        json.put_bool("truncated", self.truncated)
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.argv == other.argv
            and self.exit_code == other.exit_code
            and self.stdout == other.stdout
            and self.stderr == other.stderr
            and self.error == other.error
            and self.truncated == other.truncated
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_json())


struct RemoteLoginProbe(Copyable, Equatable, Movable, Writable):
    """One run of the probe."""

    var started_unix: UInt64
    """The host's unix clock when the probe started."""
    var steps: List[ProbeStep]
    """Each step, in the order it ran."""

    def __init__(out self, started_unix: UInt64):
        self = Self(started_unix, List[ProbeStep]())

    def __init__(out self, started_unix: UInt64, var steps: List[ProbeStep]):
        self.started_unix = started_unix
        self.steps = steps^

    def to_json(self) -> String:
        """The probe as JSON with the wire's names: what a heartbeat's bound counts of it."""
        var steps = List[String]()
        for i in range(len(self.steps)):
            steps.append(self.steps[i].to_json())
        var json = JsonObject()
        json.put_u64("started_unix", self.started_unix)
        json.put("steps", array_of(steps))
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return self.started_unix == other.started_unix and self.steps == other.steps

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_json())


trait RemoteLoginProbeSource(Deinitable, Movable):
    """The probe the daemon ran, which every heartbeat after it carries."""

    def remote_login_probe(self) -> Optional[RemoteLoginProbe]:
        """The probe once it is done; none while it runs, and on a host that runs none."""
        ...
