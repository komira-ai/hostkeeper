# =============================================================================
# hostkeeper_hk_e2e -- the program `hk` as a process
# =============================================================================
#
# Test-only: the harness (harness.mojo) that starts the built `hk` program
# as a child process, for the tests of tests/ (each file's header says what
# it proves).
"""The built `hk` run as a child process."""

from .harness import Ran, hk_path, run_hk
