"""`hostkeeper_coordinator_console`: the coordinator's console in Mojo (docs/design/mojo-hostkeeper.md, step H13). The port of the
module `console` of the coordinator crate: the calls of `Console` (open, list, close, power, set boot device, probe), the
attach of a stream to a session and the stream's run over a `PollStream`, the sweep, the drain and the start line, the process
that runs `ipmitool`, and the dial of a Mac's Screen Sharing. Import each name from the module that defines it.
"""
