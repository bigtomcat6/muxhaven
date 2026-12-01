"""No-follow filesystem operations shared by the kit and its copied collector."""
import json
import os
from pathlib import Path
import stat


def open_directory(path, private=False):
    path = Path(path)
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError("An absolute, non-traversing path is required")
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in path.parts[1:]:
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
        info = os.fstat(fd)
        if private and (info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700):
            raise ValueError("Capture directory must be owned by this user and mode 0700")
        return fd
    except BaseException:
        os.close(fd)
        raise


def check_file(fd, private=False):
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
        raise ValueError("Expected a user-owned regular file with no hard links")
    if private and stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("Capture file must have mode 0600")


def open_private(path, *, append=False, replace=False):
    path = Path(path)
    parent = open_directory(path.parent, private=True)
    try:
        flags = os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK | (os.O_APPEND if append else 0)
        try:
            # Separate creation from reopening: concurrent O_CREAT|O_NOFOLLOW
            # appends can spuriously fail ENOENT on macOS during first creation.
            fd = os.open(path.name, flags | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=parent)
        except FileExistsError:
            if not (append or replace):
                raise
            fd = os.open(path.name, flags, dir_fd=parent)
    finally:
        os.close(parent)
    try:
        check_file(fd, private=True)
        if replace and not append:
            os.ftruncate(fd, 0)
        return os.fdopen(fd, "ab" if append else "wb", buffering=0)
    except BaseException:
        os.close(fd)
        raise


def read_regular(path, limit=16 * 1024 * 1024, private=False):
    path = Path(path)
    parent = open_directory(path.parent, private=private)
    try:
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "rb") as file:
        check_file(file.fileno(), private=private)
        data = file.read(limit + 1)
        if len(data) > limit:
            raise ValueError("File exceeds the bounded read limit")
        return data


def write_json(path, value, replace=False):
    with open_private(path, replace=replace) as file:
        file.write((json.dumps(value, ensure_ascii=True, indent=2) + "\n").encode())
