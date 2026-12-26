# The heartbeat JSON fixtures

`wire_json.txt` holds the JSON of the wire (heartbeats, answers, replies) as bytes both implementations of it must agree on: the Rust crate
(`tests/json_fixtures.rs`) and the Mojo package `src/hostkeeper_wire` (`tests/test_wire_fixtures.mojo`) read the same file and hold
themselves to every entry. An expected line is what `serde_json` writes for the Rust type after it reads the input: the fields in the
order of the struct, a field that `skip_serializing_if` skips left out, `last_update` and `updating` written as `null` when none, maps
sorted by key bytes, numbers as integers, strings escaped as serde_json escapes them (`\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t`, the
other bytes below 0x20 as `\u00xx` in lower case, everything else as it is). A change to the wire that moves one of these bytes
moves this file in the same pull request, and both tests.

## Format

Plain UTF-8 text, lines ended by `\n` alone (a reader splits on `\n` and on nothing else: a line may hold U+2028 or U+007F). An entry is a
block of lines, and blocks are separated by a blank line. A line that starts with `#` is a comment. Every other line is
`key: value`: the key is what comes before the first `: ` and the value is the rest of the line, as it is.

| key | in | value |
|---|---|---|
| `entry` | every entry, first | a name, unique in the file; a test reports it |
| `kind` | every entry | `heartbeat`, `answer`, `reply` or `service_reply` |
| `legacy` | a `heartbeat`, optional | the legacy service name given to `read_heartbeat`; without it none is |
| `input` | every entry | the JSON text to read, on one line |
| `output` | every entry | `refused`, or the compact JSON the type writes after reading `input` |
| `strict` | a `heartbeat` that is not `refused` | `yes` when the strict read (`Heartbeat` read as it is, without `read_heartbeat`) takes the input, `no` when only `read_heartbeat` does |
| `services_dropped` | a `heartbeat` that is not `refused` | `yes` when `read_heartbeat` dropped the `services` list (a bad list, or one that names the legacy service), else `no` |
| `dropped` | a `heartbeat` that is not `refused` | the names of the optional facts `read_heartbeat` dropped (`extras_dropped_facts`), sorted and separated by `,`, or `none` |

## What each kind is held to

- `heartbeat`: `read_heartbeat(input, legacy)` refuses the input (`output: refused`, and then the strict read refuses it too), or reads it to
  a heartbeat that is written as `output`, whose `services_dropped` and `dropped` are the entry's, and whose strict read is `strict`.
  The `output` read strictly again is written as the same bytes.
- `answer`, `reply`, `service_reply`: the `Answer`, `Reply` or `ServiceReply` reader refuses the input, or reads it to a value
  written as `output`; the `output` read again is written as the same bytes.

The expected values were derived from the Rust source (`wire.rs`, `wire_report.rs`) and are held by the Rust test in CI. Where a
JSON object names a key twice, serde refuses it when it reads a struct itself (a heartbeat, a step, an agent, a service entry, an
update result) and keeps the last value inside a field that is read leniently (`local_halt`, `deferrals`) and inside a map (`step_secs`, `halts`);
`read_heartbeat` reads the optional facts of a heartbeat that the strict read refused as such lenient values, so a key named twice inside
one of them is the last value there when another fact was dropped, and is a refusal when nothing was dropped. serde also reads a struct from a JSON
array of its fields in their declared order, and a unit variant from an object of its name alone whose value is `null`
(`{"healthy":null}`); the entries after the comments that say so hold those spellings.

The recorded sequences of `crates/hostkeeper-coordinator/tests/fixtures/recorded` and the two goldens of `.../fixtures/api` are read by the
Mojo test `test_recorded_json.mojo` too (the Rust coordinator's own tests replay them).
