# The Mojo coordinator's container image (docs/design/mojo-hostkeeper.md, step H14). No release
# builds it yet: the release keeps building packaging/container/Dockerfile from the Rust binary
# until the Mojo coordinator replaces it. Its context holds the program `hostkeeper-coordinator`
# and `lib/` of its `[runnable]` directory (`//src/hostkeeper_coordinator:hostkeeper-coordinator`,
# the runtime libraries it loads, files 0644, directory 0755), and the operator web app `ui/` of the
# commit, and nothing else.
#
# It is the Rust image's file with one more copy. The base is the same distroless image pinned by
# the same digest (glibc and libgcc, no shell, no package manager). The program is the entrypoint
# at the same path and runs as distroless's `nonroot` user (65532), configured by its flags alone:
# no environment variable, no default arguments. Its run path is `$ORIGIN/lib`, which the loader
# expands from the program's own path, so the libraries are copied to /usr/bin/lib, beside it:
# no library path is set and no launcher runs first. They and the web app are copied without
# --chmod and keep the modes of the context. A test of the packaging
# (crates/xtask/tests/packaging/container.rs) holds this file to these rules.
FROM gcr.io/distroless/cc-debian13:nonroot@sha256:08476c244888bfb425bae1ae4dd7c17f093e972aab8426883d97f3c6f280f7c1
COPY --chmod=0555 hostkeeper-coordinator /usr/bin/hostkeeper-coordinator
COPY lib /usr/bin/lib
COPY ui /usr/share/hostkeeper-coordinator/ui
USER 65532:65532
ENTRYPOINT ["/usr/bin/hostkeeper-coordinator"]
