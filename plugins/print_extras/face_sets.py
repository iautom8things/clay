"""Saved face archives stay under the project root without following links."""

import os
import stat
from contextlib import ExitStack, contextmanager
from pathlib import Path

import clay_plugin as cp


@contextmanager
def open_face_set(project_dir, relative):
    """Open each component relative to a directory descriptor, rejecting symlink substitutions."""
    unsafe = f"The face set {relative} must stay inside the project without symlinks: run print_extras again."
    if not isinstance(relative, str) or not relative or Path(relative).is_absolute() or ".." in Path(relative).parts:
        raise cp.UserError(unsafe)
    try:
        root = Path(os.path.abspath(project_dir))
        root = root.parent.resolve(strict=True) / root.name
        parts = Path(relative).parts
        if not parts:
            raise cp.UserError(unsafe)
        with ExitStack() as stack:
            directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            stack.callback(os.close, directory)
            for part in parts[:-1]:
                directory = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
                stack.callback(os.close, directory)
            fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
            stream = stack.enter_context(os.fdopen(fd, "rb"))
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise cp.UserError(unsafe)
            yield stream
    except FileNotFoundError:
        raise cp.UserError(f"The face set {relative} is gone: run print_extras on the part again.") from None
    except OSError:
        raise cp.UserError(unsafe) from None
