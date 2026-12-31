# =============================================================================
# operator_keys.mojo -- the SSH public keys of the operators, read from a file and announced to the hosts.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/operator_keys.rs, in the shape of hostkeeper_coordinator_groups.prerequisites.
# FOUNDATION SHELL: the types and constructors below are the contract the `Api` is built over (api.mojo); the tokens work
# of this step adds `OperatorKeysError`, `from_file`, `reload`, `kept`, `holds`, `announces`, `hear_operator_keys`,
# `operator_keys_for`, and keeps every name here. A copy of `OperatorKeys` shares the keys.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


struct KeysCell(Movable):
    """What the copies of an `OperatorKeys` share."""

    var mutex: SpinMutex
    var lines: List[String]
    """The key lines of the file in use, in file order."""
    var source: Optional[String]
    """The path read again by `reload`; none for no file."""

    def __init__(out self, var lines: List[String], var source: Optional[String]):
        self.mutex = SpinMutex()
        self.lines = lines^
        self.source = source^


struct OperatorKeys(Copyable, Movable):
    """The operator keys in use."""

    var _cell: ArcPointer[KeysCell]

    def __init__(out self):
        """No keys and no file: a coordinator that does not announce the feature."""
        self._cell = ArcPointer[KeysCell](KeysCell(List[String](), Optional[String]()))

    def __init__(out self, var lines: List[String], var source: Optional[String]):
        self._cell = ArcPointer[KeysCell](KeysCell(lines^, source^))
