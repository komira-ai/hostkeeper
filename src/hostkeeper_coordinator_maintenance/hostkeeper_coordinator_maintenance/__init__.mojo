"""`hostkeeper_coordinator_maintenance`: the coordinator's maintenance runs in Mojo (docs/design/mojo-hostkeeper.md, step H12). The
port of the rows of the coordinator crate that concern a host's maintenance: a group's settings as a run reads them, the value of
`--macos-update-via`, the logic of the runs the store keeps, the report a host's daemon sends of what is due on it, and what a Mac
must report before it is ordered a macOS update, and the operator's calls over them: `Schedule`, `List`, `Get`, `Cancel`, `RetryHost` and
`PutBack`. Import each name from the module that defines it.
"""
