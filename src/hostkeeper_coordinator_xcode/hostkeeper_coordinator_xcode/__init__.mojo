"""`hostkeeper_coordinator_xcode`: the coordinator's Xcode releases in Mojo (docs/design/mojo-hostkeeper.md, step H12). The port
of the list of Xcode releases the coordinator reads once a day, the release the alerts wait for, the checks of the flags that name
them, and the private store of the archives and of the partial uploads (`xcode_store`, `xcode_partial`, over the file calls of
`xcode_fs`). Import each name from the module that defines it.
"""
