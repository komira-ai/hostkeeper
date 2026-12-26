# =============================================================================
# hostkeeper_coordinator_update_main.mojo -- the program
# `hostkeeper-coordinator-update`: forwards to `main_with` of the package.
# =============================================================================

from std.sys import argv, exit

from hostkeeper_coordinator_update.cli import main_with


def main():
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    exit(main_with(rest))
