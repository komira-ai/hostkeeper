# =============================================================================
# probe_main.mojo -- the program `runnable_probe`: prints one line and exits 0.
# =============================================================================
#
# What tests/test_runnable_versions.mojo runs from a runnable directory version of the binary
# directory (docs/design/mojo-hostkeeper.md, step H33). It is a Mojo program with no dependency, so it
# needs the Mojo runtime libraries of its `lib/` (its one run path, `$ORIGIN/lib` on Linux and
# `@loader_path/lib` on macOS) and nothing else: it starts when that `lib/` is found and not otherwise.
# =============================================================================


def main():
    print("runnable probe")
