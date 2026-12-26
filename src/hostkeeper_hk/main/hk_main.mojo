# =============================================================================
# hk_main.mojo -- the program `hk`: forwards to `run` of the package.
# =============================================================================
#
# The world of the process: the real command table, standard input, output
# and error, `$HOME`, the effective user id, and the GitHub Actions runner's
# token request. HOME is the operator's home, and the two
# ACTIONS_ID_TOKEN_REQUEST variables are set by the runner for the job:
# secret material and a platform-set value, which AGENTS.md S2 allows. The
# runner's token request trusts komira's bundled public roots.
# =============================================================================

from std.os import getenv
from std.sys import argv, exit

from libc.process_calls import geteuid

from hostkeeper_hk import VERSION, World, commands, run


def main():
    var args = argv()
    # The program's own name, whatever file it is run as, is `hk`.
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    var world = World(
        commands(),
        String(VERSION),
        "/dev/stdin",
        Int32(1),
        Int32(2),
        getenv("HOME"),
        geteuid(),
        getenv("ACTIONS_ID_TOKEN_REQUEST_URL"),
        getenv("ACTIONS_ID_TOKEN_REQUEST_TOKEN"),
        String(),
    )
    exit(run(world, rest))
