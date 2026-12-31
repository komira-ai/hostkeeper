# =============================================================================
# fakes_web.mojo -- a `Web` that answers from a script, for the tests of
# `PublicReleases`.
# =============================================================================
#
# The port of `Scripted` of crates/xtask/src/coordinator_update/public_tests.rs.
# Each GET takes the next scripted answer, in order, and is recorded with its
# `Get` and the file it was to write. A 200's body goes to the new file
# `to_file` when one is given (the contract of the `Web` port), else into the
# answer; the body of any other status goes nowhere. Rust's fake panics when
# its script is empty; this one raises, which fails the test the same way.
# =============================================================================

from hostkeeper_coordinator_update.files import write_new
from hostkeeper_coordinator_update.ports import Answer, Get, Head, PortError, Web


def head_of(
    status: Int,
    etag: String = "",
    remaining: String = "",
    reset: String = "",
    retry_after: String = "",
) -> Head:
    """An answer's head of `status`; a header given as the empty text is not
    sent."""
    return Head(
        status,
        _some(etag),
        _some(remaining),
        _some(reset),
        _some(retry_after),
    )


def _some(text: String) -> Optional[String]:
    if text.byte_length() == 0:
        return Optional[String]()
    return Optional[String](text.copy())


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


@fieldwise_init
struct FakeAnswer(Copyable, Movable):
    """One scripted answer: a head and the body of a 200, or a request that
    got no answer."""

    var failure: Optional[String]
    """Why the request got no answer, when it got none."""
    var head: Head
    """The status and the headers."""
    var body: List[UInt8]
    """The body of a 200."""


struct FakeWeb(Web, Movable):
    """A `Web` that answers from a script, in order, and records each GET."""

    var answers: List[FakeAnswer]
    """The script."""
    var used: Int
    """How many answers have been given."""
    var seen: List[Get]
    """Each GET, in order."""
    var targets: List[Optional[String]]
    """The `to_file` of each GET, in order."""

    def __init__(out self):
        self.answers = List[FakeAnswer]()
        self.used = 0
        self.seen = List[Get]()
        self.targets = List[Optional[String]]()

    def then(var self, head: Head, body: String) -> Self:
        """Scripts an answer of `head` with `body`."""
        self.answers.append(FakeAnswer(Optional[String](), head.copy(), _bytes_of(body)))
        return self^

    def fails(var self, why: String) -> Self:
        """Scripts a request that got no answer: `GET: <why>`."""
        self.answers.append(FakeAnswer(Optional[String](why.copy()), Head.of(0), List[UInt8]()))
        return self^

    def get(mut self, get: Get, to_file: Optional[String]) raises PortError -> Answer:
        self.seen.append(get.copy())
        self.targets.append(to_file.copy())
        if self.used >= len(self.answers):
            raise PortError("GET", "no scripted answer is left")
        var step = self.answers[self.used].copy()
        self.used += 1
        if step.failure:
            raise PortError("GET", step.failure.value())
        if step.head.status != 200:
            return Answer(step.head.copy(), List[UInt8]())
        if to_file:
            var path = to_file.value()
            try:
                write_new(path, Span(step.body), "write " + path)
            except e:
                raise PortError(e.what, e.why)
            return Answer(step.head.copy(), List[UInt8]())
        return Answer(step.head.copy(), step.body.copy())
