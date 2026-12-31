"""`hostkeeper_daemon_mac` is the Mac's side of the hostkeeper daemon in Mojo (docs/design/mojo-hostkeeper.md, step H29): the
macOS modules of the Rust crate `hostkeeper-daemon`, each imported by its path (`from hostkeeper_daemon_mac.mac import
codesign_verdict`). The modules:

- `say`: `Say`, where a start says what it did (`StderrSay`, and `KeptSay` for a test).
- `launchd_plist`: `plist_program`, the executable a launchd plist starts, read as text.
- `mac`: `HostMacVerify` (the quarantine attribute and `codesign --verify --strict`), `HostIoreg` (`ioreg`, the reader behind `host_mac_claims()`, the enrollment claims of a Mac) and `host_managed()` (the managed-enrollment preferences' file).
- `xcode_clt`: the Command Line Tools: the look and the install a Mac's prerequisite uses.
- `remote_login_probe`: the Remote Login probe (`run`, `start`, `ProbeSlot`) and its bounded `pmset -g log` reader; `testing_probe` holds its fakes.
- `auto_install`, `keep_awake`: the two settings a Mac's start turns off or on (`defaults`, `pmset`).
- `full_disk_access`: the heartbeat's full-disk-access state, from a listing of the TCC directory.
- `update_account`: the reader of the file that names the account the Mac updates itself as (`UpdateAccount.read(...)`).
- `mac_config`, `mac_files`: the config, stores and signers files a Mac's managed preferences are rendered to.
- `mac_render`, `mac_write`: the plist-to-TOML text, and the writing of a rendered file (a new file by hard link, a changed one by rename).
- `tool_text`, `_numbers`, `testing`: how a tool's end is written down, numbers as Rust parses them, and the tests' rig.
"""
