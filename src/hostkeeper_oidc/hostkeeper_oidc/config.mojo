# =============================================================================
# config.mojo -- the allow-list: who may present an OIDC token and what its claims must say.
# =============================================================================
#
# The port of crates/hostkeeper-oidc/src/config.rs. The `[remote_operator]` table of a TOML text (which may be
# `coordinator.toml` itself) is one entry, and several `[[remote_operator]]` tables are one entry each; a text never has
# both forms (TOML itself refuses that). Every value that decides who is let in is required: there is no default
# issuer, audience, repository or workflow. An entry may also name the `services` its token may set (absent: the
# coordinator's legacy service alone) and the `host_groups` it may deploy to (absent: any group that lists the
# service). The text is read with komira's `toml`, refusing what serde's `deny_unknown_fields` refuses: a key the table
# does not have and a value of the wrong type are `ConfigError.PARSE`; a value that is missing or unusable is
# `ConfigError.INVALID`. Reading the file itself (`from_file`) waits for komira's trusted open (step K57): the caller
# reads the text.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

comptime DEFAULT_MAX_LIFETIME_SECS: UInt64 = 600
"""The most a token's `exp - iat` may be, unless the file lowers or raises it."""

comptime MAX_LIFETIME_CEILING_SECS: UInt64 = 3600
"""The most the file may raise the limit to."""

comptime LEEWAY_SECS: UInt64 = 60
"""How far `exp`, `nbf` and `iat` may be off this host's clock."""


struct ConfigError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why the allow-list is refused."""

    comptime PARSE: Int = 0
    """The text is not TOML this table can come from."""
    comptime INVALID: Int = 1
    """A value is missing or unusable."""

    var kind: Int
    """`PARSE` or `INVALID`."""
    var message: String
    """What is wrong, after the `remote_operator: ` every text starts with."""

    def __init__(out self, kind: Int, message: String):
        self.kind = kind
        self.message = message

    @staticmethod
    def parse(message: String) -> Self:
        """The text is not TOML this table can come from."""
        return Self(Self.PARSE, message)

    @staticmethod
    def invalid(message: String) -> Self:
        """A value is missing or unusable."""
        return Self(Self.INVALID, message)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error("remote_operator: {0}")]` text."""
        writer.write("remote_operator: ", self.message)


def _same_list(a: Optional[List[String]], b: Optional[List[String]]) -> Bool:
    """Whether two optional lists are both absent or both present and equal."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


@fieldwise_init
struct OidcConfig(Copyable, Equatable, Movable):
    """What a token's claims must equal. Built only by `OidcConfig.parse` (or `AllowList.parse`), so a value of this type
    has every required field."""

    var issuer: String
    """The token's `iss`, exactly; also where the keys are discovered."""
    var audience: String
    """The token's `aud`, exactly."""
    var repository_id: String
    """The token's `repository_id`."""
    var repository: Optional[String]
    """The token's `repository`, if the file names it too."""
    var job_workflow_refs: List[String]
    """The token's `job_workflow_ref`: one of these, exactly (each ends in `@<ref>`)."""
    var refs: List[String]
    """The token's `ref`, if the file lists any: one of these."""
    var environments: List[String]
    """The token's `environment`, if the file lists any: one of these. When both this and `refs` are listed, both must
    match."""
    var event_names: List[String]
    """The token's `event_name`: one of these (`push` and `workflow_dispatch` by default)."""
    var runner_environment: String
    """The token's `runner_environment` (`github-hosted` by default)."""
    var max_lifetime_secs: UInt64
    """The most `exp - iat` may be."""
    var services: Optional[List[String]]
    """The services a token of this entry may set the desired version of; absent when the entry has no `services` key,
    which the caller (the coordinator) reads as its legacy service. Present and empty (`services = []`) names no service:
    a token of the entry may set none."""
    var host_groups: Optional[List[String]]
    """The host groups a token of this entry may deploy to; absent when the entry has no `host_groups` key, so the token
    may deploy its services to any group that lists them. Present and empty names no group. That each is a host group
    name is the coordinator's check, at start, since the grammar of a group's name is the coordinator's."""

    @staticmethod
    def parse(text: String) raises ConfigError -> OidcConfig:
        """The allow-list of the one `[remote_operator]` table in `text`: `issuer` (https, no trailing slash),
        `audience`, `repository_id` (digits), `job_workflow_ref` (at least one) and at least one of `refs` and
        `environments` are required. Several `[[remote_operator]]` entries are refused here: read them with
        `AllowList.parse`."""
        var entries = _entries_of(text)
        if len(entries) == 1:
            return entries[0].copy()
        raise ConfigError.invalid("several [[remote_operator]] entries: read the file as an allow-list")

    def __eq__(self, other: Self) -> Bool:
        return (
            self.issuer == other.issuer
            and self.audience == other.audience
            and self.repository_id == other.repository_id
            and Bool(self.repository) == Bool(other.repository)
            and _or(self.repository, "") == _or(other.repository, "")
            and self.job_workflow_refs == other.job_workflow_refs
            and self.refs == other.refs
            and self.environments == other.environments
            and self.event_names == other.event_names
            and self.runner_environment == other.runner_environment
            and self.max_lifetime_secs == other.max_lifetime_secs
            and _same_list(self.services, other.services)
            and _same_list(self.host_groups, other.host_groups)
        )


def _need(value: Optional[String], name: String) raises ConfigError -> String:
    """`value`, which must be present, not empty and without surrounding whitespace."""
    if not value:
        raise ConfigError.invalid(name + " is required")
    var text = String(value.value())
    if text.byte_length() == 0 or String(text.strip()) != text:
        raise ConfigError.invalid(name + " is empty or has surrounding whitespace")
    return text^


def _or(ref value: Optional[String], default: String) -> String:
    """The text `value` holds, or `default`."""
    if value:
        return value.value().copy()
    return default.copy()


def _list_or(ref value: Optional[List[String]], var default: List[String]) -> List[String]:
    """The list `value` holds, or `default`."""
    if value:
        return value.value().copy()
    return default^


def _default_events() -> List[String]:
    """The events a deploy may run on when the table names none."""
    var events: List[String] = ["push", "workflow_dispatch"]
    return events^


def _clean_list(var list: List[String], name: String) raises ConfigError -> List[String]:
    """`list`, none of whose entries is empty or has surrounding whitespace."""
    for i in range(len(list)):
        if list[i].byte_length() == 0 or String(list[i].strip()) != list[i]:
            raise ConfigError.invalid(name + " holds an empty entry or one with surrounding whitespace")
    return list^


def _text(table: TomlValue, key: String) raises ConfigError -> Optional[String]:
    """The string `key` holds, if it is there; a value of another type is refused."""
    if not table.has(key):
        return Optional[String]()
    try:
        return Optional[String](table.get(key).as_string())
    except e:
        raise ConfigError.parse(String(key, ": ", e))


def _texts(table: TomlValue, key: String) raises ConfigError -> Optional[List[String]]:
    """The list of strings `key` holds, if it is there; a value that is not a list of strings is refused."""
    if not table.has(key):
        return Optional[List[String]]()
    var out = List[String]()
    var is_array = False
    try:
        var value = table.get(key).copy()
        is_array = value.kind() == TomlKind.ARRAY
        for i in range(len(value)):
            out.append(value.at(i).as_string())
    except e:
        raise ConfigError.parse(String(key, ": ", e))
    if not is_array:
        raise ConfigError.parse(String(key, ": invalid type, expected a sequence of strings"))
    return Optional[List[String]](out^)


def _seconds(table: TomlValue, key: String) raises ConfigError -> Optional[UInt64]:
    """The non-negative integer `key` holds, if it is there; any other value is refused."""
    if not table.has(key):
        return Optional[UInt64]()
    var number = Int64(-1)
    try:
        number = table.get(key).as_int()
    except e:
        raise ConfigError.parse(String(key, ": ", e))
    if number < 0:
        raise ConfigError.parse(String(key, ": invalid value, expected an unsigned integer"))
    return Optional[UInt64](UInt64(number))


def _entry_of(table: TomlValue) raises ConfigError -> OidcConfig:
    """The entry the table `table` is: its keys and the types of its values are read as serde reads `Raw`, then every
    rule of `OidcConfig::from_raw` is held to, in its order."""
    var keys = List[String]()
    try:
        keys = table.keys()
    except e:
        raise ConfigError.parse(String(e))
    var known: List[String] = [
        "issuer",
        "audience",
        "repository_id",
        "repository",
        "job_workflow_ref",
        "refs",
        "environments",
        "event_names",
        "runner_environment",
        "max_token_lifetime_secs",
        "services",
        "host_groups",
    ]
    for i in range(len(keys)):
        if keys[i] not in known:
            raise ConfigError.parse(String("unknown field `", keys[i], "`"))
    var raw_issuer = _text(table, "issuer")
    var raw_audience = _text(table, "audience")
    var raw_repository_id = _text(table, "repository_id")
    var raw_repository = _text(table, "repository")
    var raw_workflows = _texts(table, "job_workflow_ref")
    var raw_refs = _texts(table, "refs")
    var raw_environments = _texts(table, "environments")
    var raw_events = _texts(table, "event_names")
    var raw_runner = _text(table, "runner_environment")
    var raw_lifetime = _seconds(table, "max_token_lifetime_secs")
    var raw_services = _texts(table, "services")
    var raw_groups = _texts(table, "host_groups")

    var issuer = _need(raw_issuer, "issuer")
    if (
        not issuer.startswith("https://")
        or issuer.endswith("/")
        or issuer.find("?").or_else(-1) >= 0
        or issuer.find("#").or_else(-1) >= 0
    ):
        raise ConfigError.invalid("issuer must be an https:// URL with no trailing slash, query or fragment")
    var audience = _need(raw_audience, "audience")
    var repository_id = _need(raw_repository_id, "repository_id")
    for b in repository_id.as_bytes():
        if b < 48 or b > 57:
            raise ConfigError.invalid("repository_id is the repository's numeric id, as a string of digits")
    var repository = Optional[String]()
    if raw_repository:
        repository = Optional[String](_need(raw_repository, "repository"))
    var workflows = _clean_list(_list_or(raw_workflows, List[String]()), "job_workflow_ref")
    if len(workflows) == 0:
        raise ConfigError.invalid("job_workflow_ref is required")
    var refs = _clean_list(_list_or(raw_refs, List[String]()), "refs")
    var environments = _clean_list(_list_or(raw_environments, List[String]()), "environments")
    if len(refs) == 0 and len(environments) == 0:
        raise ConfigError.invalid(
            "refs or environments is required: name the branch or the protected environment a deploy runs from"
        )
    var events = _clean_list(
        _list_or(raw_events, _default_events()),
        "event_names",
    )
    if len(events) == 0:
        raise ConfigError.invalid("event_names must be non-empty and never a pull_request event")
    for i in range(len(events)):
        if events[i].startswith("pull_request"):
            raise ConfigError.invalid("event_names must be non-empty and never a pull_request event")
    var lifetime = raw_lifetime.or_else(DEFAULT_MAX_LIFETIME_SECS)
    if lifetime == 0 or lifetime > MAX_LIFETIME_CEILING_SECS:
        raise ConfigError.invalid(String("max_token_lifetime_secs is 1 to ", MAX_LIFETIME_CEILING_SECS))
    var services = Optional[List[String]]()
    if raw_services:
        services = Optional[List[String]](_clean_list(raw_services.value().copy(), "services"))
    var host_groups = Optional[List[String]]()
    if raw_groups:
        host_groups = Optional[List[String]](_clean_list(raw_groups.value().copy(), "host_groups"))
    var runner = _need(Optional[String](_or(raw_runner, "github-hosted")), "runner_environment")
    return OidcConfig(
        issuer^,
        audience^,
        repository_id^,
        repository^,
        workflows^,
        refs^,
        environments^,
        events^,
        runner^,
        lifetime,
        services^,
        host_groups^,
    )


def _entries_of(text: String) raises ConfigError -> List[OidcConfig]:
    """The entries of `text`: the one `[remote_operator]` table, or each `[[remote_operator]]`."""
    var doc: TomlValue
    try:
        doc = parse_toml(text.as_bytes())
    except e:
        raise ConfigError.parse(String(e))
    var root: TomlValue
    try:
        root = doc.get("remote_operator").copy()
    except:
        raise ConfigError.invalid("the [remote_operator] table is absent")
    var tables = List[TomlValue]()
    if root.kind() == TomlKind.TABLE:
        tables.append(root^)
    elif root.kind() == TomlKind.ARRAY:
        try:
            for i in range(len(root)):
                tables.append(root.at(i).copy())
        except e:
            raise ConfigError.parse(String(e))
    else:
        raise ConfigError.invalid("remote_operator is a table or an array of tables")
    var entries = List[OidcConfig]()
    for i in range(len(tables)):
        entries.append(_entry_of(tables[i]))
    return entries^


struct AllowList(Copyable, Movable):
    """Every entry of the allow-list: a token is admitted by the entry it matches, and by no other. Built only by
    `AllowList.parse` or from one `OidcConfig`, so it holds at least one entry, all of one issuer (the keys are the
    issuer's), and no two entries for the same repository and workflow."""

    var _entries: List[OidcConfig]

    def __init__(out self, *, var _checked: List[OidcConfig]):
        """The allow-list of entries the caller has checked: only `of` and `parse` call this."""
        self._entries = _checked^

    @staticmethod
    def of(var entry: OidcConfig) -> AllowList:
        """The allow-list of the one entry `entry`."""
        var entries = List[OidcConfig]()
        entries.append(entry^)
        return AllowList(_checked=entries^)

    @staticmethod
    def parse(text: String) raises ConfigError -> AllowList:
        """The allow-list of `text`: one `[remote_operator]` table, or several `[[remote_operator]]` entries. Refused:
        any entry `OidcConfig.parse` refuses, an empty list, entries that name different issuers, and two entries that
        share a `repository_id` and a `job_workflow_ref`."""
        var entries = _entries_of(text)
        if len(entries) == 0:
            raise ConfigError.invalid("the [[remote_operator]] list is empty")
        for i in range(len(entries)):
            if entries[i].issuer != entries[0].issuer:
                raise ConfigError.invalid("entries name different issuers: the keys are one issuer's")
        for i in range(len(entries)):
            for j in range(i + 1, len(entries)):
                if entries[i].repository_id != entries[j].repository_id:
                    continue
                for w in range(len(entries[i].job_workflow_refs)):
                    if entries[i].job_workflow_refs[w] in entries[j].job_workflow_refs:
                        raise ConfigError.invalid(
                            String(
                                "two entries for repository_id ",
                                entries[i].repository_id,
                                " share a job_workflow_ref",
                            )
                        )
        return AllowList(_checked=entries^)

    def entries(self) -> List[OidcConfig]:
        """The entries, in file order."""
        return self._entries.copy()

    def issuer(self) -> String:
        """The issuer of every entry (the keys are its)."""
        return self._entries[0].issuer
