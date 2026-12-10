"""Read a checked regular file through directory descriptors on Unix."""

import errno
import os
import signal
import stat
import sys


class Refusal(Exception):
    pass


def identity(info: os.stat_result) -> tuple[int, int]:
    return info.st_dev, info.st_ino


def _read_verified_file(file: int, expected_file: tuple[int, int], limit: int) -> bytes:
    info = os.fstat(file)
    if not stat.S_ISREG(info.st_mode):
        raise Refusal("not_regular")
    if identity(info) != expected_file:
        raise Refusal("outside_root")
    if info.st_size > limit:
        raise Refusal("too_large")
    contents = bytearray()
    while len(contents) <= limit:
        chunk = os.read(file, min(65536, limit + 1 - len(contents)))
        if not chunk:
            return contents.take_bytes()
        contents.extend(chunk)
    raise Refusal("too_large")


def read_checked(
    root: str,
    target: str,
    expected_root: tuple[int, int],
    expected_file: tuple[int, int],
    limit: int,
) -> bytes:
    relative = os.path.relpath(target, root).split("/")
    if any(part in ("", ".", "..") for part in relative):
        raise Refusal("outside_root")

    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    # Traversing a directory requires search permission, even when it cannot be listed.
    search = getattr(os, "O_SEARCH", getattr(os, "O_PATH", os.O_RDONLY))
    directories = os.O_DIRECTORY | os.O_NOFOLLOW | search
    directory = os.open("/", directories)
    try:
        for part in root.split("/")[1:]:
            if part:
                opened = os.open(part, directories, dir_fd=directory)
                os.close(directory)
                directory = opened
        if identity(os.fstat(directory)) != expected_root:
            raise Refusal("outside_root")
        for part in relative[:-1]:
            opened = os.open(part, directories, dir_fd=directory)
            os.close(directory)
            directory = opened
        file = os.open(relative[-1], flags, dir_fd=directory)
        try:
            return _read_verified_file(file, expected_file, limit)
        finally:
            os.close(file)
    finally:
        os.close(directory)


def main() -> None:
    root, target, root_dev, root_ino, file_dev, file_ino, limit, wait = sys.argv[1:]
    signal.setitimer(signal.ITIMER_REAL, int(wait) / 1000)
    try:
        contents = read_checked(
            root,
            target,
            (int(root_dev), int(root_ino)),
            (int(file_dev), int(file_ino)),
            int(limit),
        )
    except Refusal as error:
        sys.stdout.buffer.write(b"E" + str(error).encode("ascii"))
    except OSError as error:
        name = errno.errorcode.get(error.errno or 0, "EIO")
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            name = "outside_root"
        sys.stdout.buffer.write(b"E" + name.lower().encode("ascii"))
    else:
        sys.stdout.buffer.write(b"B")
        sys.stdout.buffer.write(contents)


if __name__ == "__main__":
    main()
