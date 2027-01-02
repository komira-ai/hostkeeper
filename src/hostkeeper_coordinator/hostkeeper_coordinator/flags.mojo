# =============================================================================
# flags.mojo -- the command line of `hostkeeper-coordinator`: the program, and the flags of `ssh-ca` and `check-ca`.
# =============================================================================
#
# The port of `Cli` and `Command` of crates/hostkeeper-coordinator/src/config.rs, of `SshCa` of ssh_ca.rs and of `CheckCa` of
# ca_check.rs, over komira's `cli_flags` where the Rust has clap. `program()` is the command `hostkeeper-coordinator` with its
# `--version` and the verbs `serve`, `ssh-ca` (`init`, `sign`) and `check-ca` (`enrollment`, `ssh`), in the Rust's order. `serve`'s
# flags are in flags_serve.mojo (`ServeFlags`, `serve_command`, `serve_flags`, re-exported here) and flags_groups.mojo; the two
# other verbs' are read into `SshCaCall` and `CheckCaCall` here.
#
# Differences from the Rust, stated:
# - The verbs `backup`, `restore` and `export` are not declared: they belong to the file store, which stays with the Rust release.
#   `cli.main_with` refuses them by name before the parse.
# - `SshCaCall.ttl_s` and the flags' values are read after the whole command line was parsed, as flags_serve.mojo says.
# =============================================================================

from cli_flags import CliError, Command, Flag, Parsed

from hostkeeper_coordinator.flags_groups import SocketAddr, bounded, parse_socket_addr
from hostkeeper_coordinator.flags_serve import ServeFlags, serve_command, serve_flags
from hostkeeper_coordinator.version import COMMIT, PROGRAM, VERSION, version_text

comptime VERB_INIT = "init"
comptime VERB_SIGN = "sign"
comptime VERB_ENROLLMENT = "enrollment"
comptime VERB_SSH = "ssh"
comptime MAX_TTL_SECS: UInt64 = 28800
"""The longest validity `ssh-ca sign` gives, in seconds (`MAX_TTL_SECS` of ssh_ca.rs)."""
comptime MIN_TTL_SECS: UInt64 = 60
comptime DEFAULT_TTL_SECS = "3600"


def ssh_ca_command() -> Command:
    """The verb `ssh-ca` and its two: `init` (`--out`) and `sign` (`--ca-key-file`, `--public-key-file`, `--host-id`, `--operator`,
    `--ttl-s`)."""
    return (
        Command("ssh-ca", "Make the SSH user CA's key (`init`), or sign a certificate with it offline (`sign`).")
        .requires_subcommand()
        .subcommand(
            Command(
                VERB_INIT,
                "Make an SSH user CA key, once: the private key file goes into `--out`, mode 0600, and the public key is printed.",
            ).flag(
                Flag.string(
                    "out", "The directory the private key file `ssh_user_ca` is written into; made, mode 0700, when it is not there."
                ).required()
            )
        )
        .subcommand(
            Command(
                VERB_SIGN,
                "Sign a user certificate for one host with a CA key file, as the coordinator does, and print it.",
            )
            .flag(
                Flag.string(
                    "ca-key-file", "The CA key file `init` wrote, mode 0600 or 0400, owned by the caller; its first key signs."
                ).required()
            )
            .flag(Flag.string("public-key-file", "The operator's public key, a file in `authorized_keys` syntax (`id_ed25519.pub`).").required())
            .flag(Flag.string("host-id", "The host id the certificate is for: its one principal is `hk-host-<host id>`.").required())
            .flag(
                Flag.string(
                    "operator", "The operator's name, 1 to 32 bytes of a-z, 0-9 and -, in the certificate's key id."
                ).required()
            )
            .flag(Flag.unsigned("ttl-s", "How long the certificate is valid, in seconds, 60 to 28800.").default(DEFAULT_TTL_SECS))
        )
    )


def check_ca_command() -> Command:
    """The verb `check-ca` and its two: `enrollment` (`--key-file`, `--certificate-file`, `--ca-sha256`) and `ssh` (`--key-file`,
    `--public-file`)."""
    return (
        Command("check-ca", "Check, reading only, that a copy of a CA's files is the CA the fleet trusts.")
        .requires_subcommand()
        .subcommand(
            Command(
                VERB_ENROLLMENT,
                "Check a copy of the enrollment CA: the key is the certificate's, and the certificate is the one the daemons pin.",
            )
            .flag(Flag.string("key-file", "The CA key: PKCS#8 DER, a regular file of this user closed to group and others.").required())
            .flag(Flag.string("certificate-file", "The CA certificate, DER (the coordinator's `<key>.cert`).").required())
            .flag(Flag.string("ca-sha256", "The `ca_sha256` of a daemon config: 64 hex digits.").required())
        )
        .subcommand(
            Command(VERB_SSH, "Check a copy of an SSH user CA key: every key in the file is one the hosts trust.")
            .flag(
                Flag.string(
                    "key-file", "The CA's private key file: one OpenSSH key, or two one after the other, a regular file of this user with mode 0600 or 0400."
                ).required()
            )
            .flag(Flag.string("public-file", "The public keys the hosts trust, one `authorized_keys` line each.").required())
        )
    )


def program() -> Command:
    """The command `hostkeeper-coordinator`, with its `--version` and the verbs `serve`, `ssh-ca` and `check-ca`, in the Rust's order.
    A command line with no verb is refused."""
    return (
        Command(
            String(PROGRAM),
            "Tells each host's updater which version to run, each service by its update plan, one service's rollout at a time.",
        )
        .with_version(version_text(String(VERSION), String(COMMIT)))
        .requires_subcommand()
        .subcommand(serve_command())
        .subcommand(ssh_ca_command())
        .subcommand(check_ca_command())
    )


struct SshCaCall(Copyable, Movable):
    """The flags of the verb `ssh-ca`: `verb` is `init` or `sign`; `out_dir` is `init`'s; the rest are `sign`'s, empty for `init`."""

    var verb: String
    var out_dir: String
    var ca_key_file: String
    var public_key_file: String
    var host_id: String
    var operator: String
    var ttl_s: UInt64
    """Seconds, 60 to 28800 (3600 by default)."""

    def __init__(out self):
        self.verb = String()
        self.out_dir = String()
        self.ca_key_file = String()
        self.public_key_file = String()
        self.host_id = String()
        self.operator = String()
        self.ttl_s = 0

    @staticmethod
    def from_parsed(parsed: Parsed) raises CliError -> SshCaCall:
        """The call `parsed` (the flags of `ssh-ca`, with its subcommand inside) holds; the ttl is checked as the Rust's range."""
        var call = SshCaCall()
        call.verb = parsed.subcommand_name()
        var sub = parsed.subcommand().copy()
        if call.verb == VERB_INIT:
            call.out_dir = sub.string("out")
            return call^
        call.ca_key_file = sub.string("ca-key-file")
        call.public_key_file = sub.string("public-key-file")
        call.host_id = sub.string("host-id")
        call.operator = sub.string("operator")
        call.ttl_s = bounded(sub, "ttl-s", MIN_TTL_SECS, MAX_TTL_SECS)
        return call^


struct CheckCaCall(Copyable, Movable):
    """The flags of the verb `check-ca`: `verb` is `enrollment` or `ssh`; `certificate_file` and `ca_sha256` are `enrollment`'s,
    `public_file` is `ssh`'s; empty where the verb has no such flag."""

    var verb: String
    var key_file: String
    var certificate_file: String
    var ca_sha256: String
    var public_file: String

    def __init__(out self):
        self.verb = String()
        self.key_file = String()
        self.certificate_file = String()
        self.ca_sha256 = String()
        self.public_file = String()

    @staticmethod
    def from_parsed(parsed: Parsed) raises CliError -> CheckCaCall:
        """The call `parsed` (the flags of `check-ca`, with its subcommand inside) holds."""
        var call = CheckCaCall()
        call.verb = parsed.subcommand_name()
        var sub = parsed.subcommand().copy()
        call.key_file = sub.string("key-file")
        if call.verb == VERB_ENROLLMENT:
            call.certificate_file = sub.string("certificate-file")
            call.ca_sha256 = sub.string("ca-sha256")
        else:
            call.public_file = sub.string("public-file")
        return call^
