# =============================================================================
# runnable.mojo -- a version of the binary directory that is a runnable directory
# (docs/design/mojo-hostkeeper.md, step H33).
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/runnable.rs: its two constants, `check_runnable` and the
# names of the libraries (`lib_names`). The methods the Rust file adds to `Layout`
# (`stage_runnable`, `program_path`, `holds`, `rename_in`) are in `layout.mojo`, where `Layout` is: Mojo
# has no impl block of another module's type.
#
# A program built as a runnable directory (the program, and `lib/` beside it holding the shared
# libraries it loads through its one run path, `@loader_path/lib` on macOS and `$ORIGIN/lib` on Linux)
# cannot run from a copy of its file alone. So the binary directory (a `Layout` of binaries) holds a version either
# as one executable file, as every release before this one staged it, or as a directory:
#
#     <dir>/versions/<version>                 one executable (a program of one file)
#     <dir>/versions/<version>/                a runnable directory, mode 0755, holding only:
#     <dir>/versions/<version>/hostkeeper      the program (`PROGRAM`), mode 0755
#     <dir>/versions/<version>/lib/<name>      its libraries (`LIBS`), regular files, mode 0755
#
# The links `current`, `previous` and `next` name `versions/<version>` either way, and a switch between
# the two kinds is a switch like any other. What runs of a version is its program (`Layout.program_path`):
# the file itself, or `versions/<version>/hostkeeper`. The daemon runs it by that path, never through a
# link. A release holds a runnable directory when its tree has `lib/` beside the binary
# (`Staged.check_libs`); the follow-on of the updater's own update then stages it with
# `Layout.stage_runnable`, and stages a file with `Layout.stage` otherwise. A release before this one knows
# only files: it refuses a directory version as not an executable file, and never stages one, so a release
# whose program is a runnable directory declares this one as its floor.
#
# Deviations from the Rust: a path is a `String`; the libraries are a `List[String]`; a library name that is
# not UTF-8 is not possible here.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, join, list_entries, list_names, lstat

comptime PROGRAM = "hostkeeper"
"""The program's name in a runnable directory version."""
comptime LIBS = "lib"
"""The directory of a runnable directory that holds the program's libraries."""
comptime MODE: Int = 0o755
"""The mode of the program, of each library and of the directories of a runnable directory."""


def _bad(version: String) -> IoError:
    return IoError.own(
        IoError.INVALID_DATA,
        "versions/"
        + version
        + " is a directory but not a runnable directory: it holds the executable file "
        + PROGRAM
        + " and the directory "
        + LIBS
        + "/ of regular files, and nothing else",
    )


def check_runnable(dir: String, version: String) raises IoError:
    """A runnable directory version `dir` (`versions/<version>`) starts: it holds the program, an executable regular file,
    and `lib/`, a real directory of regular files, and nothing else. `InvalidData` otherwise; an I/O error as it came."""
    var names = list_names(dir)
    if len(names) != 2 or names[0] != PROGRAM or names[1] != LIBS:
        raise _bad(version)
    var program = lstat(join(dir, PROGRAM))
    var lib = lstat(join(dir, LIBS))
    if not program or not lib:
        raise IoError.os(2)
    var p = program.value()
    if p.kind != FileKind.REGULAR or (p.mode & 0o111) == 0 or lib.value().kind != FileKind.DIRECTORY:
        raise _bad(version)
    for entry in list_entries(join(dir, LIBS)):
        if entry.stat.kind != FileKind.REGULAR:
            raise _bad(version)


def _file_name(path: String) -> String:
    """The last part of `path`, trailing slashes left out; empty when it has none."""
    var end = path.byte_length()
    while end > 0 and path.as_bytes()[end - 1] == UInt8(ord("/")):
        end -= 1
    var start = end
    while start > 0 and path.as_bytes()[start - 1] != UInt8(ord("/")):
        start -= 1
    return String(path[byte=start:end])


def lib_names(libs: List[String]) raises IoError -> List[String]:
    """The file names of `libs`, in their order: at least one, each a plain file name, none twice (`InvalidInput`
    otherwise)."""
    if len(libs) == 0:
        raise IoError.own(IoError.INVALID_INPUT, "a runnable directory holds at least one library")
    var names = List[String]()
    for lib in libs:
        var name = _file_name(lib)
        if name == "" or name.startswith("."):
            raise IoError.own(IoError.INVALID_INPUT, "a library is named by a plain file name")
        for seen in names:
            if seen == name:
                raise IoError.own(
                    IoError.INVALID_INPUT, "two libraries of a runnable directory have one name"
                )
        names.append(name^)
    return names^
