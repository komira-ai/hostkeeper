# =============================================================================
# bootstrap_main.mojo -- the program `hostkeeper-bootstrap`: forwards to `main_program` of the package.
# =============================================================================

from std.sys import argv, exit

from hostkeeper_bootstrap.cli import main_program


def main():
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    exit(main_program(rest))
