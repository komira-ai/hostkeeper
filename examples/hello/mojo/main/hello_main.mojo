# =============================================================================
# hello_main.mojo -- the program `hello`: forwards to `run` of the package.
# =============================================================================

from std.sys import argv, exit

from hello import run


def main():
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    exit(run(rest))
