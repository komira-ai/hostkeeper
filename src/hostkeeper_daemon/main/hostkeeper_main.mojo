# =============================================================================
# hostkeeper_main.mojo -- the program `hostkeeper`: forwards to `host_main` of the package.
# =============================================================================

from std.sys import exit

from hostkeeper_daemon.program import host_main


def main():
    exit(Int(host_main()))
