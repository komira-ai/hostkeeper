# =============================================================================
# hostkeeper_coordinator_e2e -- the program `hostkeeper-coordinator` as a process
# =============================================================================
#
# Test-only: the harness (harness.mojo) that starts the built `hostkeeper-coordinator` program
# as a child process, for the tests of tests/ (each file's header says what
# it proves).
"""The built `hostkeeper-coordinator` run as a child process."""

from .harness import Ran, coordinator_path, run_coordinator
