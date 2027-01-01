# =============================================================================
# host_tools.mojo -- the Mac's own tools, run for real: `Tools` over `hostkeeper_launchd`'s bounded child-process runner.
# =============================================================================
#
# The port of the `impl Tools for HostTools` of crates/hostkeeper-install/src/tools.rs.
#
# Deviations from the Rust: the deadline of a run is whole seconds, passed to the runner as milliseconds; `LaunchctlOutput` and
# `LaunchctlError` are converted to `ToolOutput` and `ToolError`, which the Rust has as aliases of them.
# =============================================================================

from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlProcess

from hostkeeper_install.tools import Tool, ToolError, ToolOutput, Tools


struct HostTools(Copyable, Movable, Tools):
    """The Mac's tools, each run by its absolute path with an empty environment and no standard input."""

    def __init__(out self):
        pass

    def run(self, tool: Tool, args: List[String], deadline_secs: UInt64) raises ToolError -> ToolOutput:
        """Runs `tool` with `args` and waits for it at most `deadline_secs` seconds."""
        var process = LaunchctlProcess(tool.path(), deadline_secs * 1000)
        try:
            var out = process.run(args)
            return ToolOutput(out.code.copy(), out.stdout.copy(), out.stderr.copy())
        except e:
            if e.kind == LaunchctlError.SPAWN:
                raise ToolError.spawn(e.args, e.why)
            raise ToolError.timed_out(e.args)
