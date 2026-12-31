# =============================================================================
# tokens.mojo -- the operator's tokens: the file's, as digests.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/tokens.rs. FOUNDATION SHELL: the types and constructors below are the contract the
# `Api` is built over (api.mojo); the tokens work of this step adds `TokensError`, `Bearer`, `parse_tokens`, `read_tokens`,
# `from_file`, `single`, `name_of_among`, `names`, `has_name`, `has_digest` and `reload`, and keeps every name here. A copy of
# `OperatorTokens` shares the tokens (the Rust `Arc`).
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


struct Token(Copyable, Movable):
    """One token of the file: its name, and the SHA-256 of the token as 64 lower hex digits."""

    var name: String
    var sha256: String

    def __init__(out self, name: String, sha256: String):
        self.name = name.copy()
        self.sha256 = sha256.copy()


struct TokensCell(Movable):
    """What the copies of an `OperatorTokens` share."""

    var mutex: SpinMutex
    var tokens: List[Token]
    var source: Optional[String]
    """The path the tokens were read from, read again by `reload`; none for tokens given on the command line."""

    def __init__(out self, var tokens: List[Token], var source: Optional[String]):
        self.mutex = SpinMutex()
        self.tokens = tokens^
        self.source = source^


struct OperatorTokens(Copyable, Movable):
    """The operator's tokens, shared by the calls that check a bearer and the reload that replaces them."""

    var _cell: ArcPointer[TokensCell]

    def __init__(out self):
        """No tokens and no file (`OperatorTokens::none`: a coordinator started with an initial admin alone)."""
        self._cell = ArcPointer[TokensCell](TokensCell(List[Token](), Optional[String]()))

    def __init__(out self, var tokens: List[Token], var source: Optional[String]):
        self._cell = ArcPointer[TokensCell](TokensCell(tokens^, source^))
