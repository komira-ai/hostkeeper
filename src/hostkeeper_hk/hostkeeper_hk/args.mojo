# =============================================================================
# args.mojo -- the words of a command line as flags.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/args.rs: the global flags, taken before
# the service, between the service and the method, and among a method's
# flags; and a method's field flags. A flag's value is `--flag=value` or
# `--flag value`; a value that starts with `--` is given only as
# `--flag=value`.
# =============================================================================

from hostkeeper_hk.command import Field, Input, Label
from hostkeeper_hk.encode import encode, json_string, seconds
from hostkeeper_hk.table import DEFAULT_TIMEOUT_SECS
from hostkeeper_hk.text import find_byte, flag_of, slice_text, starts_with
from hostkeeper_hk.world import Stop


def value_of(args: List[String], at: Int) raises Stop -> Tuple[String, Int]:
    """The value of the flag at `args[at]`, and how many arguments it took:
    the text after the first `=` of `--flag=value`, or the next argument,
    which must not start with `--`."""
    var first = args[at]
    if starts_with(first, "--"):
        var eq = find_byte(first, UInt8(ord("=")))
        if eq >= 0:
            return (slice_text(first, eq + 1, first.byte_length()), 1)
    if at + 1 < len(args) and not starts_with(args[at + 1], "--"):
        return (args[at + 1], 2)
    raise Stop.usage(flag_of(first) + " needs a value")


def _switch(arg: String) raises Stop -> Int:
    """Refuses a value given to the switch `arg`; the switch is one
    argument."""
    if find_byte(arg, UInt8(ord("="))) >= 0:
        raise Stop.usage(flag_of(arg) + " takes no value")
    return 1


struct Globals(Copyable, Movable):
    """The global flags a command line has given so far."""

    var endpoint: Optional[String]
    var ca_file: Optional[String]
    var token_file: Optional[String]
    var token_stdin: Bool
    var audience: Optional[String]
    var response_file: Optional[String]
    var timeout: Int
    """`--timeout-secs`; 0 when not given."""
    var stdin_by: Optional[String]
    """The flag that reads stdin, when one does."""

    def __init__(out self):
        self.endpoint = None
        self.ca_file = None
        self.token_file = None
        self.token_stdin = False
        self.audience = None
        self.response_file = None
        self.timeout = 0
        self.stdin_by = None

    def timeout_secs(self) -> Int:
        """`--timeout-secs`, in seconds."""
        if self.timeout == 0:
            return DEFAULT_TIMEOUT_SECS
        return self.timeout

    def claim_stdin(mut self, flag: String) raises Stop:
        """Records that `flag` reads stdin, or says another input does."""
        if self.stdin_by:
            raise Stop.usage(
                self.stdin_by.value()
                + " and "
                + flag
                + " both read stdin; at most one input may"
            )
        self.stdin_by = flag

    def take(mut self, args: List[String], at: Int) raises Stop -> Int:
        """Takes the global flag at `args[at]`, with its value; how many
        arguments it took, or 0 when it is not one."""
        var flag = flag_of(args[at])
        if flag == "--token-stdin":
            var took = _switch(args[at])
            if self.token_stdin:
                raise Stop.usage(flag + " is given twice")
            self.token_stdin = True
            self.claim_stdin(flag)
            return took
        if flag == "--timeout-secs":
            var got = value_of(args, at)
            if self.timeout != 0:
                raise Stop.usage(flag + " is given twice")
            var secs = seconds(got[0])
            if secs == 0:
                raise Stop.usage(
                    flag + " takes a whole number of seconds, 1 to 999999"
                )
            self.timeout = secs
            return got[1]
        if (
            flag != "--endpoint"
            and flag != "--ca-file"
            and flag != "--token-file"
            and flag != "--github-oidc-audience"
            and flag != "--response-file"
        ):
            return 0
        var got = value_of(args, at)
        var twice = Stop.usage(flag + " is given twice")
        if flag == "--endpoint":
            if self.endpoint:
                raise twice^
            self.endpoint = got[0]
        elif flag == "--ca-file":
            if self.ca_file:
                raise twice^
            self.ca_file = got[0]
        elif flag == "--token-file":
            if self.token_file:
                raise twice^
            self.token_file = got[0]
        elif flag == "--github-oidc-audience":
            if self.audience:
                raise twice^
            self.audience = got[0]
        else:
            if self.response_file:
                raise twice^
            self.response_file = got[0]
        return got[1]


struct Slot(Copyable, Movable):
    """What a method's flags have given for one field."""

    var set: Bool
    """Whether the field is set by a flag or a secret."""
    var vals: String
    """The JSON of the flag's values, joined by `,` for a repeated field or a
    map."""
    var source: String
    """Where a secret is read from: a path, or `-` for stdin."""
    var keys: List[String]
    """The JSON keys of a map, to refuse one twice."""

    def __init__(out self):
        self.set = False
        self.vals = String()
        self.source = String()
        self.keys = List[String]()

    def append(mut self, json: String):
        """Adds `json` to the values, after a `,` when there are some."""
        if self.set:
            self.vals += ","
        self.vals += json
        self.set = True


struct Given(Copyable, Movable):
    """What a method's flags have given: for each field, whether it is set and
    the JSON of its value, or where a secret is read from."""

    var fields: List[Field]
    var slots: List[Slot]
    """One slot for each of `fields`."""

    def __init__(out self, fields: List[Field]):
        self.fields = fields.copy()
        self.slots = List[Slot]()
        for _ in range(len(fields)):
            self.slots.append(Slot())

    def _put(mut self, at: Int, text: String) raises Stop:
        """One occurrence of the flag of the `at`th field, with `text` as its
        value."""
        ref field = self.fields[at]
        if field.label == Label.REPEATED:
            self.slots[at].append(encode(field, text))
        elif field.label == Label.MAP:
            var split = find_byte(text, UInt8(ord("=")))
            if split < 0:
                raise Stop.usage("--" + field.flag + " takes key=value")
            var key = json_string(slice_text(text, 0, split))
            for known in self.slots[at].keys:
                if known == key:
                    raise Stop.usage(
                        "--" + field.flag + " names the key " + key + " twice"
                    )
            self.slots[at].keys.append(key)
            self.slots[at].append(
                key
                + ":"
                + json_string(slice_text(text, split + 1, text.byte_length()))
            )
        else:
            if self.slots[at].set:
                raise Stop.usage("--" + field.flag + " is given twice")
            self.slots[at].vals = encode(field, text)
            self.slots[at].set = True

    def take(
        mut self, mut globals: Globals, args: List[String], at: Int
    ) raises Stop -> Int:
        """Takes the field flag at `args[at]`; how many arguments it took, or
        0 when it is not a flag of a field."""
        var flag = flag_of(args[at])
        for i in range(len(self.fields)):
            var input = self.fields[i].input
            var stem = "--" + self.fields[i].flag
            if input == Input.FLAG and flag == stem:
                var got = value_of(args, at)
                self._put(i, got[0])
                return got[1]
            if input == Input.SECRET_FILE:
                if flag == stem + "-file":
                    var got = value_of(args, at)
                    self._take_secret(i, got[0])
                    return got[1]
                if flag == stem + "-stdin":
                    var took = _switch(args[at])
                    if self.slots[i].set:
                        raise self._secret_twice(i)
                    globals.claim_stdin(flag)
                    self._take_secret(i, "-")
                    return took
        return 0

    def _secret_twice(self, at: Int) -> Stop:
        """The error for a secret given twice, by file and stdin or either
        one twice."""
        var flag = self.fields[at].flag
        return Stop.usage(
            "--" + flag + "-file and --" + flag + "-stdin: give one, once"
        )

    def _take_secret(mut self, at: Int, source: String) raises Stop:
        """Records where the secret of the `at`th field is read from; a
        secret is given once."""
        if self.slots[at].set:
            raise self._secret_twice(at)
        self.slots[at].source = source
        self.slots[at].set = True
