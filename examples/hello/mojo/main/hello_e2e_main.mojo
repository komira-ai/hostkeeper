# =============================================================================
# hello_e2e_main.mojo -- the test build `hello-e2e`: forwards to `run_packaged`
# of the package (hello/packaged.mojo), which serves the version its package's
# file says. A program of the tests, not shipped.
# =============================================================================

from std.sys import argv, exit

from hello import run_packaged


def main():
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    exit(run_packaged(rest))
