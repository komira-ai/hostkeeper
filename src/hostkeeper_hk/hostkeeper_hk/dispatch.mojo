# =============================================================================
# dispatch.mojo -- a command line at its three levels, and the program.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/dispatch.rs and of `run` of its
# lib.rs: `hk [global flags] <service> [global flags] <method> [flags]`.
# Global flags are taken at each level; the service and the method are words
# of the command table; `--help` at each level prints that level's help.
#
# The verbs of the Rust `hk` that are not gateway calls are not in this
# build: the ssh commands (`ssh-proxy`, `ssh-revoke`, `ssh-status`,
# `ssh-known-host`, and `ssh <host-id>`), `xcode-push`, `tailnet-wait`, and
# the hand-written methods `releases wait`, `xcode add` and `xcode verify`.
# Each is refused by name, exit 1, after its global flags are checked; its
# `--help` prints the Rust `hk`'s help where that is a text of `help.rs`.
# `hk settings` is in it.
# =============================================================================

from hostkeeper_hk.args import Given, Globals, value_of
from hostkeeper_hk.call import call
from hostkeeper_hk.command import Command
from hostkeeper_hk.help import command_help, service_help, top_help
from hostkeeper_hk.help_text import (
    SSH_HELP,
    TAILNET_WAIT_HELP,
    XCODE_ADD_HELP,
    XCODE_PUSH_HELP,
    XCODE_VERIFY_HELP,
)
from hostkeeper_hk.settings import fill, settings
from hostkeeper_hk.table import is_served
from hostkeeper_hk.text import flag_of, starts_with
from hostkeeper_hk.world import PROGRAM, Stop, World


def _served(w: World) -> List[Command]:
    """The served commands, in the table's order."""
    var out = List[Command]()
    for c in w.table:
        if is_served(c):
            out.append(c.copy())
    return out^


def _methods_of(w: World, service: String) -> List[Command]:
    """The served commands of the service `service`, in the table's
    order."""
    var out = List[Command]()
    for c in w.table:
        if is_served(c) and c.service_command == service:
            out.append(c.copy())
    return out^


def _take_global(mut globals: Globals, args: List[String], at: Int) raises Stop -> Int:
    """Takes the global flag at `args[at]`: how many arguments it took, or
    the usage error that the flag is none."""
    var took = globals.take(args, at)
    if took == 0:
        raise Stop.usage("unknown flag " + flag_of(args[at]))
    return took


def _rest(args: List[String], start: Int) -> List[String]:
    """`args` from `start` on."""
    var out = List[String]()
    for i in range(start, len(args)):
        out.append(args[i])
    return out^


def dispatch(w: World, args: List[String]) raises Stop:
    """Runs a command line (the arguments after the program's name)."""
    var globals = Globals()
    var at = 0
    while at < len(args):
        var arg = args[at]
        if arg == "--help" or arg == "-h":
            w.out(top_help(_served(w), w.stamp) + "\n")
            return
        if arg == "--version":
            w.out(String(PROGRAM) + " " + w.stamp + "\n")
            return
        if not starts_with(arg, "-"):
            break
        at += _take_global(globals, args, at)
    if at >= len(args):
        w.err(top_help(_served(w), w.stamp) + "\n")
        raise Stop.exit(2)
    var service = args[at]
    var tail = _rest(args, at + 1)
    if service == "ssh-proxy" or service == "ssh-revoke" or service == "ssh-status":
        _not_here(w, globals^, service, tail, SSH_HELP)
        return
    if service == "xcode-push":
        _not_here(w, globals^, service, tail, XCODE_PUSH_HELP)
        return
    if service == "tailnet-wait":
        _not_here(w, globals^, service, tail, TAILNET_WAIT_HELP)
        return
    if service == "settings":
        settings(w, globals^, tail)
        return
    if service == "ssh-known-host":
        if len(tail) == 0:
            raise Stop.usage("ssh-known-host needs <pins-file> %H %t %K %f")
        raise Stop.fail("ssh-known-host is not in this build of " + String(PROGRAM))
    var methods = _methods_of(w, service)
    if len(methods) == 0:
        raise Stop.usage(
            "no service " + service + "; '" + String(PROGRAM) + " --help' lists them"
        )
    at = 0
    while at < len(tail):
        var arg = tail[at]
        if arg == "--help" or arg == "-h":
            w.out(service_help(methods) + "\n")
            return
        if not starts_with(arg, "-"):
            break
        at += _take_global(globals, tail, at)
    if at >= len(tail):
        w.err(service_help(methods) + "\n")
        raise Stop.exit(2)
    var method = tail[at]
    var after = _rest(tail, at + 1)
    for i in range(len(methods)):
        if methods[i].method_command == method:
            _run_method(w, globals^, methods[i], after)
            return
    var help = Optional[String](None)
    if service == "xcode" and method == "add":
        help = String(XCODE_ADD_HELP)
    elif service == "xcode" and method == "verify":
        help = String(XCODE_VERIFY_HELP)
    elif service == "releases" and method == "wait":
        help = String()
    if help:
        _not_here(w, globals^, service + " " + method, after, help.value())
        return
    if service == "ssh":
        # Not a method of the service `ssh`: a host id.
        _not_here(w, globals^, service, _rest(tail, at), SSH_HELP)
        return
    raise Stop.usage(
        "the service "
        + service
        + " has no method "
        + method
        + "; '"
        + String(PROGRAM)
        + " "
        + service
        + " --help' lists them"
    )


def _not_here(
    w: World, var globals: Globals, verb: String, args: List[String], help: String
) raises Stop:
    """A verb of the Rust `hk` that this build does not have: its `--help`
    (until a `--`) when it has one, and its global flags checked; then the
    refusal, by name. It always raises."""
    var at = 0
    while at < len(args):
        var arg = args[at]
        if arg == "--":
            break
        if (arg == "--help" or arg == "-h") and help.byte_length() > 0:
            w.out(help + "\n")
            raise Stop.exit(0)
        var took = globals.take(args, at)
        at += took if took > 0 else 1
    raise Stop.fail(
        String(PROGRAM) + " " + verb + " is not in this build of " + String(PROGRAM)
    )


def _run_method(
    w: World, var globals: Globals, command: Command, args: List[String]
) raises Stop:
    """The flags of the method `command`, then its call."""
    var given = Given(command.fields)
    var request = Optional[String](None)
    var at = 0
    while at < len(args):
        var flag = flag_of(args[at])
        if flag == "--help" or flag == "-h":
            w.out(command_help(command) + "\n")
            return
        if flag == "--request":
            var got = value_of(args, at)
            if request:
                raise Stop.usage("--request is given twice")
            request = got[0]
            if got[0] == "-":
                globals.claim_stdin(flag)
            at += got[1]
            continue
        if not starts_with(flag, "--"):
            raise Stop.usage(
                command.service_command
                + " "
                + command.method_command
                + " takes no argument; it has flags only"
            )
        var took = given.take(globals, args, at)
        if took == 0:
            took = globals.take(args, at)
        if took == 0:
            raise Stop.usage(
                command.service_command
                + " "
                + command.method_command
                + " has no flag "
                + flag
            )
        at += took
    fill(w, globals)
    call(w, globals, command, given, request)


def run(w: World, args: List[String]) -> Int:
    """Runs the command line `args` (what follows the program's name) in
    `w`; the exit code."""
    try:
        dispatch(w, args)
        return 0
    except stop:
        if stop.kind != Stop.EXIT:
            w.err(String(PROGRAM) + ": " + stop.message + "\n")
        return stop.code
