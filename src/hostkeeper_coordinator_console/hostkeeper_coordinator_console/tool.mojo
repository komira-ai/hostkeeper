"""The BMC tool the coordinator holds (`Arc<dyn Tool>` of the Rust `Console`): a closed set of two, the scripted tool of the
library (in process, for tests) and the real `ipmitool` process."""

from hostkeeper_console.ipmi import Activation, Invocation, Shell, ShellError, Tool, ToolText, DeviceError
from hostkeeper_console.scripted import Scripted, ScriptedActivation, ScriptedShell

from hostkeeper_coordinator_console.ipmitool import Ipmitool, IpmitoolActivation, IpmitoolShell


struct AnyShell(Movable, Shell):
    """An open session of either tool."""

    var _scripted: Optional[ScriptedShell]
    var _process: Optional[IpmitoolShell]

    def __init__(out self, var shell: ScriptedShell):
        self._scripted = Optional[ScriptedShell](shell^)
        self._process = Optional[IpmitoolShell]()

    def __init__(out self, var shell: IpmitoolShell):
        self._scripted = Optional[ScriptedShell]()
        self._process = Optional[IpmitoolShell](shell^)

    def ask(mut self, command: String) raises ShellError -> String:
        if self._scripted:
            return self._scripted.value().ask(command)
        return self._process.value().ask(command)

    def close(mut self):
        if self._scripted:
            self._scripted.value().close()
        else:
            self._process.value().close()


struct AnyActivation(Activation, Movable):
    """A run of either tool handed over as its raw streams."""

    var _scripted: Optional[ScriptedActivation]
    var _process: Optional[IpmitoolActivation]

    def __init__(out self, var run: ScriptedActivation):
        self._scripted = Optional[ScriptedActivation](run^)
        self._process = Optional[IpmitoolActivation]()

    def __init__(out self, var run: IpmitoolActivation):
        self._scripted = Optional[ScriptedActivation]()
        self._process = Optional[IpmitoolActivation](run^)

    def write_some(mut self, data: Span[UInt8, _]) raises DeviceError -> Int:
        if self._scripted:
            return self._scripted.value().write_some(data)
        return self._process.value().write_some(data)

    def read_some(mut self, mut dst: List[UInt8], max: Int) raises DeviceError -> Int:
        if self._scripted:
            return self._scripted.value().read_some(dst, max)
        return self._process.value().read_some(dst, max)

    def end(mut self) -> ToolText:
        if self._scripted:
            return self._scripted.value().end()
        return self._process.value().end()


struct AnyTool(Copyable, Movable, Tool):
    """The tool of a coordinator: `Scripted` or `Ipmitool`."""

    comptime ShellT = AnyShell
    comptime ActivationT = AnyActivation

    var _scripted: Optional[Scripted]
    var _process: Optional[Ipmitool]

    def __init__(out self, var tool: Scripted):
        self._scripted = Optional[Scripted](tool^)
        self._process = Optional[Ipmitool]()

    def __init__(out self, var tool: Ipmitool):
        self._scripted = Optional[Scripted]()
        self._process = Optional[Ipmitool](tool^)

    def open(self, invocation: Invocation) raises ShellError -> AnyShell:
        if self._scripted:
            return AnyShell(self._scripted.value().open(invocation))
        return AnyShell(self._process.value().open(invocation))

    def activate(self, invocation: Invocation) raises ShellError -> AnyActivation:
        if self._scripted:
            return AnyActivation(self._scripted.value().activate(invocation))
        return AnyActivation(self._process.value().activate(invocation))
