# =============================================================================
# hello -- the example service of hostkeeper, in Mojo: an HTTP server on
# loopback and its update hook (docs/design/mojo-hostkeeper.md, step H5).
# =============================================================================
#
# The port of examples/hello, module by module: `cli` (the command line),
# `server` (the answers and the serve loop), `hook` (the update hook and its
# six steps), `record` (the hook's files), `settings` (the params file),
# `ports` (the commands and the probe the hook runs through), `failure` (the
# report of a step that failed), `version`, `program` (the whole program,
# which the binary's `main` forwards to), and `packaged` (the test build
# `hello-e2e`, which serves the version of its package's file).
# =============================================================================

from hello.packaged import run_packaged
from hello.program import run
from hello.version import FAIL_READY_SUFFIX, VERSION, served_version
