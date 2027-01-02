# =============================================================================
# files.mojo -- the console's three files, read at start and again on the reload tick.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/console/files.rs (decisions D5, D8 and D9 of the console broker's design). The
# operators file grants access, and needs the BMC credential file beside it (the flags say so): with no operators file, nobody has
# console access and the other two are not read. The targets file is optional: without it no address is configured, and every BMC
# is reached at the address its host's daemon reports (`address.mojo`). A file that breaks a rule refuses the start; on a later
# tick it is logged as a warning, naming its flag, and the one read before stays in use. A token revoked from the tokens file
# loses console access with it, since every call is made by a valid token's name.
#
# Differences from the Rust: copies of a `ConsoleFiles` share what was read (an `ArcPointer`), as the Rust clones share their
# `Arc`; a `Grant` holds a copy of the targets and shares the credential.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, info, warn

from hostkeeper_console.credential import BmcCredential, CredentialError
from hostkeeper_console.operators import Denied, Need, Operators, OperatorsError
from hostkeeper_console.targets import Targets, TargetsError


struct ConsoleFilesError(Copyable, Equatable, Movable, Writable):
    """Why a console file is refused. The text is the file's own error, which names its flag and never its path or, for the
    credential, any of its text."""

    comptime OPERATORS = 0
    """`--console-operators-file`."""
    comptime TARGETS = 1
    """`--console-targets-file`."""
    comptime CREDENTIAL = 2
    """`--console-bmc-credential-file`."""

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Paths(Copyable, Equatable, Movable):
    """Where the three files are: given together, or not at all."""

    var operators: String
    """`--console-operators-file`."""
    var targets: Optional[String]
    """`--console-targets-file`, if given."""
    var credential: String
    """`--console-bmc-credential-file`."""

    def __init__(out self, operators: String, targets: Optional[String], credential: String):
        self.operators = operators.copy()
        self.targets = targets.copy()
        self.credential = credential.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operators == other.operators and self.targets == other.targets and self.credential == other.credential
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Grant(Copyable, Movable):
    """What a call may use once its operator is granted access: the targets and the credential as read last."""

    var targets: Targets
    """The address of each device the targets file names, by MAC; none without the file."""
    var credential: ArcPointer[BmcCredential]
    """The one BMC credential."""

    def __init__(out self, targets: Targets, credential: ArcPointer[BmcCredential]):
        self.targets = targets.copy()
        self.credential = credential


struct _Loaded(Movable):
    var given: Bool
    var paths: Paths
    var operators: Operators
    var targets: Targets
    var credential: Optional[ArcPointer[BmcCredential]]

    def __init__(out self):
        self.given = False
        self.paths = Paths(String(), Optional[String](), String())
        self.operators = Operators.nobody()
        self.targets = Targets()
        self.credential = Optional[ArcPointer[BmcCredential]]()


def _read_targets(path: Optional[String]) raises TargetsError -> Targets:
    """The targets of the file at `path`; none without one."""
    if not path:
        return Targets()
    return Targets.read(path.value())


struct ConsoleFiles(Copyable, Movable):
    """The console's files, shared by the calls and the reload tick. The default has none: nobody has console access."""

    var _loaded: ArcPointer[_Loaded]

    def __init__(out self):
        """No files."""
        self._loaded = ArcPointer[_Loaded](_Loaded())

    @staticmethod
    def read(paths: Paths) raises ConsoleFilesError -> Self:
        """The files at `paths`, each read now (the targets, the credential, then the operators: the error of the first that is
        refused)."""
        var files = Self()
        var targets: Targets
        try:
            targets = _read_targets(paths.targets)
        except why:
            raise ConsoleFilesError(ConsoleFilesError.TARGETS, String(why))
        var credential: BmcCredential
        try:
            credential = BmcCredential.read(paths.credential)
        except why:
            raise ConsoleFilesError(ConsoleFilesError.CREDENTIAL, String(why))
        var operators: Operators
        try:
            operators = Operators.read(paths.operators)
        except why:
            raise ConsoleFilesError(ConsoleFilesError.OPERATORS, String(why))
        files._loaded[].given = True
        files._loaded[].paths = paths.copy()
        files._loaded[].operators = operators^
        files._loaded[].targets = targets^
        files._loaded[].credential = Optional[ArcPointer[BmcCredential]](ArcPointer[BmcCredential](credential^))
        return files^

    def reload(self):
        """Reads the files again. Each one read and accepted replaces the one in use; a refused one is logged and the one in use
        stays."""
        if not self._loaded[].given:
            return
        var paths = self._loaded[].paths.copy()
        try:
            var operators = Operators.read(paths.operators)
            if operators != self._loaded[].operators:
                self._loaded[].operators = operators^
                info[
                    "the console operators file changed: its operators are in use", "hostkeeper_coordinator_console.files"
                ]()
        except why:
            warn["the console operators file was not read again", "hostkeeper_coordinator_console.files"](
                Field("why", ArgStr(String(why)))
            )
        try:
            var targets = _read_targets(paths.targets)
            if targets != self._loaded[].targets:
                self._loaded[].targets = targets^
                info["the console targets file changed: its targets are in use", "hostkeeper_coordinator_console.files"]()
        except why:
            warn["the console targets file was not read again", "hostkeeper_coordinator_console.files"](
                Field("why", ArgStr(String(why)))
            )
        try:
            var credential = BmcCredential.read(paths.credential)
            self._loaded[].credential = Optional[ArcPointer[BmcCredential]](ArcPointer[BmcCredential](credential^))
        except why:
            warn["the BMC credential file was not read again", "hostkeeper_coordinator_console.files"](
                Field("why", ArgStr(String(why)))
            )

    def devices(self) -> Optional[Grant]:
        """The targets and the credential as read last, whoever asks: for the coordinator's own clean-up after a stream, which
        runs even when its operator lost access. None with no files."""
        if not self._loaded[].given:
            return Optional[Grant]()
        return Optional[Grant](Grant(self._loaded[].targets, self._loaded[].credential.value()))

    def given(self) -> Bool:
        """Whether the files are given: without them nobody has console access."""
        return self._loaded[].given

    def grant(self, name: String, need: Need) raises Denied -> Grant:
        """What the operator `name` may use for a call that needs `need`. Raises `Denied`: no operators file, the name is not in
        it, or the call needs power and its entry does not allow it."""
        if not self._loaded[].given:
            raise Denied.NO_CONSOLE_ACCESS
        var refused = self._loaded[].operators.check(name, need)
        if refused:
            raise refused.value()
        return Grant(self._loaded[].targets, self._loaded[].credential.value())
