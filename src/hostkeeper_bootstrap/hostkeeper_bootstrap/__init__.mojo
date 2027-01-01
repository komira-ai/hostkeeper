"""hostkeeper_bootstrap: the Mac's first install, a port of crates/hostkeeper-bootstrap.

- `settings`: the farm values and every tunable, from the managed preferences of `dev.hostkeeper.config`, else a fallback file.
- `update_account`: the update account's four keys and the text of the update-account file.
- `package`: the descriptor and the pointer that name the pkg, and the download held to them.
- `signer`: `pkgutil --check-signature` pinned to a Team ID.
- `files`: a config written only when it is absent.
- `run`: the steps, the bounded wait and the ports.
- `cli`: the flags, the host's ports and the program's entry.
- `testing`: the fakes and the fixtures of the tests.
"""
