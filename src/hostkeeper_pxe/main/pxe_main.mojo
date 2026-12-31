# =============================================================================
# pxe_main.mojo -- the program `pxe`: forwards to `main_process` of the package.
# =============================================================================
#
# It holds nothing of its own (AGENTS.md T4): the arguments after the program's name go to the library, which reads the
# process's standard streams and systemd's `NOTIFY_SOCKET`, and its exit status is the process's.
# =============================================================================

from std.sys import argv, exit

from hostkeeper_pxe.cli import main_process


def main():
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    exit(main_process(rest))
