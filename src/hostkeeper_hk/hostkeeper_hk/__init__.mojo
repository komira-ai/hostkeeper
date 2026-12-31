# =============================================================================
# hostkeeper_hk -- `hk`, the operator's command line for hostkeeper's
# coordinator, in Mojo (docs/design/mojo-hostkeeper.md, step H28).
# =============================================================================
#
# The port of the gateway calls of crates/hostkeeper-hk: every command of the
# table (one per RPC the coordinator's JSON gateway serves) is
# `hk <service> <method> [flags]`, one POST of the request the flags make,
# with the exit code of the gateway's answer; and `hk settings`. By module:
# `command` (the shapes of the table), `commands` and `fixture_commands` (the
# tables, written by the Rust generator), `table`, `encode`, `args`, `body`,
# `send`, `call`, `help` and `help_text`, `home` and `settings`, `world` (the
# `World` and the `Stop`), `dispatch` (the command line and `run`) and
# `version`. The verbs of the Rust `hk` that are not gateway calls (ssh, the
# Xcode verbs, `tailnet-wait`, `releases wait`) are refused by name.
# =============================================================================

from hostkeeper_hk.call import is_endpoint
from hostkeeper_hk.command import Command, EnumValue, Field, FieldKind, Input, Label
from hostkeeper_hk.commands import commands
from hostkeeper_hk.dispatch import run
from hostkeeper_hk.encode import json_string
from hostkeeper_hk.fixture_commands import fixture_commands
from hostkeeper_hk.help import command_help, service_help, top_help
from hostkeeper_hk.version import VERSION
from hostkeeper_hk.world import PROGRAM, Stop, World
