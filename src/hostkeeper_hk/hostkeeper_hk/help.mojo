# =============================================================================
# help.mojo -- the help texts written from the command table.
# =============================================================================
#
# The port of `top_help`, `service_help` and `command_help` of
# crates/hostkeeper-hk/src/help.rs: of `hk`, of a service and of a method. All
# of it says `hk`, whatever name the program is called by. The fixed texts are
# in `help_text`.
# =============================================================================

from hostkeeper_hk.command import Command, Input
from hostkeeper_hk.help_text import RULES, hand_methods
from hostkeeper_hk.table import field_flags, globals, meanings, shape
from hostkeeper_hk.text import join, one_line, strip_suffix
from hostkeeper_hk.world import PROGRAM


def top_help(commands: List[Command], stamp: String) -> String:
    """The top-level help of the served `commands`; `stamp` is the
    version."""
    var name = String(PROGRAM)
    var text = (
        name
        + " "
        + stamp
        + ": call one method of hostkeeper's coordinator through its JSON gateway.\n\nUsage: "
        + name
        + " [global flags] <service> <method> [flags]\n\n"
        + RULES
        + "\n\nGlobal flags:\n"
    )
    for g in globals():
        var flag = strip_suffix("--" + g.flag + " " + g.value, " ")
        text += "  " + flag + "\n      " + one_line(g.help) + "\n"
    text += "\nExit codes:\n"
    for m in meanings():
        text += "  " + String(m[0]) + "  " + one_line(m[1]) + "\n"
    text += "\nServices:\n"
    var last = String()
    for c in commands:
        if c.service_command != last:
            last = c.service_command
            text += "  " + c.service_command + "\n      " + one_line(c.service_doc) + "\n"
    text += (
        "\nRun '"
        + name
        + " <service> --help' for its methods, and '"
        + name
        + " <service> <method> --help' for a method's flags."
    )
    return text^


def service_help(methods: List[Command]) -> String:
    """The help of the service of `methods`, its served methods in the
    table's order (at least one)."""
    ref first = methods[0]
    var name = String(PROGRAM)
    var text = (
        name
        + " "
        + first.service_command
        + ": the service `"
        + first.service
        + "` of the package `"
        + first.package
        + "`. "
        + one_line(first.service_doc)
        + "\n\nUsage: "
        + name
        + " [global flags] "
        + first.service_command
        + " <method> [flags]\n\nMethods:\n"
    )
    for m in methods:
        text += "  " + m.method_command + "\n      " + one_line(m.doc) + "\n"
    for m in hand_methods():
        if m.service == first.service_command:
            text += "  " + m.method + "\n      " + one_line(m.doc) + "\n"
    return strip_suffix(text, "\n")


def command_help(command: Command) -> String:
    """The help of one method."""
    var name = String(PROGRAM)
    var text = (
        name
        + " "
        + command.service_command
        + " "
        + command.method_command
        + ": "
        + command.path
        + "\n\n"
        + one_line(command.doc)
        + "\n\nUsage: "
        + name
        + " [global flags] "
        + command.service_command
        + " "
        + command.method_command
        + " [flags]\n\nFlags:\n  --request FILE|-\n      The request as a JSON object, from a file or "
        "`-` for stdin; flags add to it.\n"
    )
    var file_only = List[String]()
    for field in command.fields:
        for flag in field_flags(field):
            text += "  " + flag[0] + "\n      " + flag[1] + "\n"
        if field.input == Input.REQUEST_FILE:
            file_only.append(field.name + " (" + shape(field) + ")")
    if len(file_only) > 0:
        text += "\nThrough --request only: " + join(file_only, ", ") + ".\n"
    text += "\nRun '" + name + " --help' for the global flags and the exit codes."
    return text^
