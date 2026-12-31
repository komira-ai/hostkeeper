# =============================================================================
# repositories.mojo -- the repository files `--repositories` names (packages-repositories.md sections 3.1 and 3.2), read at the
# start of `serve` as the starting user (root on a host), before any socket or seed.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/repositories.rs. The directory is judged by the daemon's own loader,
# `load_with_keyrings`, as the host will see it at `REPOSITORIES_DIR`: a `Signed-By` that names another directory, a key that
# turns off a check of apt's, a stray file, a link, a file another user owns or the group may write, a keyring apt cannot read
# at its name, all refuse the start, as the daemon would refuse its first start on such a host. A directory that is missing or
# holds no entry is refused too: the flag then names nothing an install could use.
#
# The seeds carry the files as the loader read them: each `.sources` file's text, and each keyring named by an entry, which
# the loader opened without following a link, judged on the open file, read up to `MAX_KEYRING_BYTES` (1 MiB: every byte of a
# keyring is carried in every seed as base64, so a larger file is a mistake to refuse at the start) and refused when it is not
# what apt reads at its name (armor for `.asc`, a binary keyring otherwise). A keyring is not parsed further here: apt reads
# it on the host.
# =============================================================================

from hostkeeper_install.repository_config import Loaded, REPOSITORIES_DIR, SOURCES_SUFFIX, load_with_keyrings
from hostkeeper_pxe_seed.inputs import RepositoryFile, RepositoryFiles

from hostkeeper_pxe.serve_text import Why, find_last_byte, tail


def read(dir: String, owner: UInt32) raises Why -> RepositoryFiles:
    """The files of `dir`, owned by `owner`: each `.sources` file and keyring, once the loader accepts the directory as the
    host's `REPOSITORIES_DIR`. Raises the line the command prints after its name: `<path>: <reason>`, naming the file of a
    refusal, a directory that is missing or holds no entry, or a file name a seed cannot carry."""
    var loaded: Loaded
    try:
        loaded = load_with_keyrings(dir, String(REPOSITORIES_DIR), owner)
    except e:
        raise Why(String(e))
    if loaded.repositories.is_empty():
        raise Why(String(dir, ": the directory is missing or holds no repository entry (a .sources file)"))
    var files = List[RepositoryFile]()
    var names = loaded.repositories.names()
    for i in range(len(names)):
        var entry = loaded.repositories.get(names[i])
        if entry:
            files.append(RepositoryFile(String(entry.value().name, SOURCES_SUFFIX), List[UInt8](entry.value().text.as_bytes())))
    for i in range(len(loaded.keyrings)):
        var path = loaded.keyrings[i].path.copy()
        var slash = find_last_byte(path, 47)
        files.append(RepositoryFile(tail(path, slash + 1), loaded.keyrings[i].bytes.copy()))
    try:
        return RepositoryFiles.new(files)
    except e:
        raise Why(String(dir, ": ", e))
