# =============================================================================
# start_error.mojo -- why `serve` did not start, for the operator.
# =============================================================================
#
# The port of `StartError` of crates/hostkeeper-coordinator/src/config_error.rs: a kind and the text the Rust `Display` writes,
# word for word. A variant of the Rust that wraps another error and is `#[error(transparent)]` carries that error's text here
# (the constructor takes it); a variant with its own words (`--operator-token-file: {0}`, `--ui-dir: {0}`, ...) is worded by its
# constructor. The program prints `hostkeeper-coordinator: <text>` and exits with `EXIT_START` (1).
#
# Differences from the Rust, stated:
# - Only the variants this build can raise have a constructor. The file store's (`Desired`, `Ops`, `Locked`, `Lock`,
#   `ChangesUnwritten`, `RestoreUnfinished`, `MigrateUnfinished`, `Jti`, `Verdicts`, `Accounts`, `Layout`, `XcodeDir`,
#   `DatabaseAndFileFlag`) are not here: this build keeps its state in the database, and a flag of the file store is refused by
#   name when the command line is read (flags_serve.mojo).
# - `keys`, `origin_tls` and `other` are added for what the start raises that the Rust wraps in an error of another crate.
# =============================================================================

from hostkeeper_config import debug_str

comptime EXIT_START: Int = 1
"""The exit status of a coordinator that did not start."""


struct StartError(Copyable, Equatable, Movable, Writable):
    """Why `serve` did not start: `kind` is one of the constants below and `text` is what the program prints after
    `hostkeeper-coordinator: `."""

    comptime PRIVATE_LISTEN: Int = 0
    comptime LAN_LISTEN: Int = 1
    comptime LAN_ADDRESS: Int = 2
    comptime LAN_NAME: Int = 3
    comptime HEALTH_LISTEN: Int = 4
    comptime TOKEN_FLAGS: Int = 5
    comptime NO_TOKEN_FLAG: Int = 6
    comptime ROLLOUT_FILE_RETIRED: Int = 7
    comptime QUIET_BELOW_FLOOR: Int = 8
    comptime RECORD_WINDOW: Int = 9
    comptime OIDC_ENTRY_UNNAMED: Int = 10
    comptime OIDC_ENTRY_HOST_GROUP: Int = 11
    comptime PREFIXES: Int = 12
    comptime UI_DIR: Int = 13
    comptime IO: Int = 14
    comptime DATABASE: Int = 15
    comptime ENROLLMENT: Int = 16
    comptime TLS: Int = 17
    comptime TOKENS: Int = 18
    comptime OPERATOR_TOKEN: Int = 19
    comptime OPERATOR_KEYS: Int = 20
    comptime PREREQUISITES: Int = 21
    comptime CONSOLE: Int = 22
    comptime PASSWORD: Int = 23
    comptime INITIAL_ADMIN: Int = 24
    comptime OIDC: Int = 25
    comptime SSH: Int = 26
    comptime HALT_WRITE_UNFINISHED: Int = 27
    comptime NO_ENROLLMENT_STORE: Int = 28
    comptime KEYS: Int = 29
    comptime ORIGIN_TLS: Int = 30
    comptime OTHER: Int = 31

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, var text: String):
        self.kind = kind
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)

    @staticmethod
    def private_listen(addr: String) -> StartError:
        """`--private-listen` is a wildcard address and `--private-listen-wildcard` is not given."""
        return StartError(
            Self.PRIVATE_LISTEN,
            String(
                "--private-listen: ",
                addr,
                " is a wildcard address; the private listener takes CI's calls and the operator's, so name the address of one"
                " interface, or give --private-listen-wildcard in a network namespace whose interfaces are loopback and one"
                " private network",
            ),
        )

    @staticmethod
    def lan_listen(addr: String) -> StartError:
        """`--lan-listen` is a wildcard address."""
        return StartError(
            Self.LAN_LISTEN,
            String(
                "--lan-listen: ",
                addr,
                " is a wildcard address; the LAN listener's address is named in the server certificate, so name the address of"
                " one interface, or give --lan-listen-wildcard and --lan-address where the port is published on the host",
            ),
        )

    @staticmethod
    def lan_address(ip: String) -> StartError:
        """`--lan-address` is a wildcard address."""
        return StartError(
            Self.LAN_ADDRESS,
            String(
                "--lan-address: ",
                ip,
                " is a wildcard address; it is the address daemons dial and the server certificate names, so name the address"
                " of one interface of the LAN",
            ),
        )

    @staticmethod
    def lan_name(name: String, reason: String) -> StartError:
        """A `--lan-name` is no DNS name the server certificate can name."""
        return StartError(Self.LAN_NAME, String("--lan-name ", debug_str(name), ": ", reason))

    @staticmethod
    def health_listen(addr: String) -> StartError:
        """`--health-listen` is a wildcard address, and `--health-listen-wildcard` is not given."""
        return StartError(
            Self.HEALTH_LISTEN,
            String(
                "--health-listen: ",
                addr,
                " is a wildcard address; the health listener answers with no token and no TLS, so name a loopback address or"
                " the address of one interface, or give --health-listen-wildcard in a network namespace whose interfaces are"
                " loopback and one private network",
            ),
        )

    @staticmethod
    def token_flags() -> StartError:
        """`--tokens-file` and `--operator-token-file` are both given."""
        return StartError(
            Self.TOKEN_FLAGS,
            String("--tokens-file and --operator-token-file are both given: name the operator's tokens one way"),
        )

    @staticmethod
    def no_token_flag() -> StartError:
        """None of `--tokens-file`, `--operator-token-file` and `--initial-admin-file` is given."""
        return StartError(
            Self.NO_TOKEN_FLAG,
            String("one of --tokens-file, --operator-token-file and --initial-admin-file is required"),
        )

    @staticmethod
    def rollout_file_retired() -> StartError:
        """`--rollout-file` is given: `serve` does not read it, and the operator API places the hosts."""
        return StartError(
            Self.ROLLOUT_FILE_RETIRED,
            String(
                "--rollout-file is not read by serve: start serve without it and place hosts with the operator API:"
                " HostGroups.Put each group, HostGroups.Move each host, Services.SetRepository and Services.SetMinVersion"
                " where needed, Releases.SetDesired per group (docs/operations/hostgroups.md)"
            ),
        )

    @staticmethod
    def quiet_below_floor(secs: UInt64, floor: UInt64) -> StartError:
        """`--quiet-secs` is below two heartbeat intervals."""
        return StartError(
            Self.QUIET_BELOW_FLOOR,
            String(
                "--quiet-secs: ",
                secs,
                " is below ",
                floor,
                ", two heartbeat intervals: a restarted coordinator would order before it has heard the fleet",
            ),
        )

    @staticmethod
    def record_window(text: String) -> StartError:
        """`--record-approve-for` is longer than `--record-approve-max` (the text of the window error, as it is)."""
        return StartError(Self.RECORD_WINDOW, text.copy())

    @staticmethod
    def oidc_entry_unnamed(entry: Int) -> StartError:
        """An allow-list entry names no services and there is no legacy service for it to stand for."""
        return StartError(
            Self.OIDC_ENTRY_UNNAMED,
            String("--oidc-config: entry ", entry, " names no services and --legacy-service is not set"),
        )

    @staticmethod
    def oidc_entry_host_group(entry: Int, name: String) -> StartError:
        """An allow-list entry's `host_groups` holds a name that is not a host group name."""
        return StartError(
            Self.OIDC_ENTRY_HOST_GROUP,
            String(
                "--oidc-config: entry ",
                entry,
                " names the host group ",
                debug_str(name),
                ", which is not a host group name (1 to 32 bytes of a-z, 0-9 and -, starting with a letter, not ending with -"
                " or holding --)",
            ),
        )

    @staticmethod
    def prefixes(text: String) -> StartError:
        """The two certificate URI prefixes are refused."""
        return StartError(Self.PREFIXES, String("--role-uri-prefix and --host-role-uri-prefix: ", text))

    @staticmethod
    def ui_dir(text: String) -> StartError:
        """`--ui-dir` does not name a directory."""
        return StartError(Self.UI_DIR, String("--ui-dir: ", text))

    @staticmethod
    def io(text: String) -> StartError:
        """A socket, the runtime or the signal handlers failed (the error's text, as it is)."""
        return StartError(Self.IO, text.copy())

    @staticmethod
    def database(text: String) -> StartError:
        """The database could not be opened, or holds what this build refuses (the error's text, as it is)."""
        return StartError(Self.DATABASE, text.copy())

    @staticmethod
    def enrollment(text: String) -> StartError:
        """Enrollment did not start: its CA, its store or the server certificate (the error's text, as it is)."""
        return StartError(Self.ENROLLMENT, text.copy())

    @staticmethod
    def tls(text: String) -> StartError:
        """A TLS file is refused (the error's text, as it is)."""
        return StartError(Self.TLS, text.copy())

    @staticmethod
    def tokens(text: String) -> StartError:
        """The tokens file is refused (the error's text, as it is)."""
        return StartError(Self.TOKENS, text.copy())

    @staticmethod
    def operator_token(text: String) -> StartError:
        """The operator token file is refused."""
        return StartError(Self.OPERATOR_TOKEN, String("--operator-token-file: ", text))

    @staticmethod
    def operator_keys(text: String) -> StartError:
        """The operator keys file is refused (the error's text, as it is)."""
        return StartError(Self.OPERATOR_KEYS, text.copy())

    @staticmethod
    def prerequisites(text: String) -> StartError:
        """The host prerequisites file is refused (the error's text, as it is)."""
        return StartError(Self.PREREQUISITES, text.copy())

    @staticmethod
    def console(text: String) -> StartError:
        """A console file is refused (the error's text, as it is)."""
        return StartError(Self.CONSOLE, text.copy())

    @staticmethod
    def password(text: String) -> StartError:
        """The password hash parameters of the login flags are outside what Argon2id takes (the error's text, as it is)."""
        return StartError(Self.PASSWORD, text.copy())

    @staticmethod
    def initial_admin(text: String) -> StartError:
        """The initial-admin file is refused, or its passwords cannot be set up (the error's text, as it is)."""
        return StartError(Self.INITIAL_ADMIN, text.copy())

    @staticmethod
    def oidc(text: String) -> StartError:
        """The allow-list of CI's OIDC token is refused (the error's text, as it is)."""
        return StartError(Self.OIDC, text.copy())

    @staticmethod
    def ssh(text: String) -> StartError:
        """The SSH user CA's flags or files are refused (the error's text, as it is)."""
        return StartError(Self.SSH, text.copy())

    @staticmethod
    def halt_write_unfinished(path: String) -> StartError:
        """A halt was being written when the coordinator stopped, and may not have landed."""
        return StartError(
            Self.HALT_WRITE_UNFINISHED,
            String(
                path,
                ": a halt was being written to the ops file when the coordinator stopped and may be lost; read the halts file,"
                " settle it by hand, and remove this file to start",
            ),
        )

    @staticmethod
    def no_enrollment_store() -> StartError:
        """`--ca-key-file` is given without a store for the enrollment records."""
        return StartError(
            Self.NO_ENROLLMENT_STORE,
            String("--ca-key-file needs --enrollment-dir, or --database-dsn-file, to keep the enrollment store"),
        )

    @staticmethod
    def keys(text: String) -> StartError:
        """The OIDC key fetcher could not be made."""
        return StartError(Self.KEYS, String("the issuer's keys: ", text))

    @staticmethod
    def origin_tls(text: String) -> StartError:
        """The TLS client for the repository origins could not be made."""
        return StartError(Self.ORIGIN_TLS, String("repository origins: ", text))

    @staticmethod
    def other(text: String) -> StartError:
        """Any other reason the start gives, its text as it is."""
        return StartError(Self.OTHER, text.copy())
