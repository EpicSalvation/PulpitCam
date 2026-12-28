"""mover.py -- moves finished recordings from local staging into the chosen (cloud) folder (port of src/Mover.psm1).

WHY IT EXISTS (design section 7.4): the camera is recorded into a LOCAL staging folder, never
straight into Dropbox/Nextcloud/OneDrive. A sync app would start uploading a file while it is
still being written, wasting bandwidth and fighting over the file. Instead each part is moved
into the synced folder only once it is finished, so the sync app sees one complete file appear.

THE GOLDEN RULE: a recording is never lost. The staging copy is removed ONLY after the copy in
the destination is in place and verified to be the same size. If anything goes wrong (folder
missing, a network share offline, sync client signed out) the file simply stays in staging and
is tried again later, including on the next launch of the app.

LINUX IMPROVEMENT over the Windows version: when staging and the destination are on the same
filesystem (the usual case: both under /home), the file is HARD-LINKED into place instead of
copied. That is instant whatever the file size (so the window never pauses), atomic (the sync
client sees the whole file appear at once), and os.link() refuses to overwrite an existing
file, so it cannot clobber anything. Different filesystems (a USB disk, a network share, a
FUSE cloud mount) or filesystems without hard links (FAT/exFAT) fall back to the Windows
approach: copy to "<name>.partial", flush it to disk, verify the size, rename into place.
"""

import errno
import hashlib
import os
import shutil
import time
from collections import namedtuple

from .applog import write_log

# One result per file tried. Same fields as the Windows result object.
MoveResult = namedtuple("MoveResult", "name moved error destination")


def get_leftover_parts(staging_dir):
    """Lists the recording files (*.mkv) currently in the staging folder, sorted by name.

    At startup the app calls this to find parts that were never moved (a crash, a power cut, or
    a destination that was unavailable last time) so it can offer to move them.
    """
    try:
        names = sorted(n for n in os.listdir(staging_dir) if n.endswith(".mkv"))
    except OSError:
        return []
    return [os.path.join(staging_dir, n) for n in names if os.path.isfile(os.path.join(staging_dir, n))]


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def get_free_target_path(source, destination_dir):
    """Picks the destination path, never one that would overwrite a different file.

    Returns (path, already_there). already_there is True when an identical file is already at
    that name (an earlier move copied it but crashed before deleting the staging copy), so no
    copy is needed. A DIFFERENT file with the same name is never overwritten: the new one gets
    a "-1", "-2"... suffix. "Identical" is decided by size first and by SHA-256 only when the
    sizes match, because hashing a multi-gigabyte file is slow and this case is rare.
    """
    name = os.path.basename(source)
    stem, ext = os.path.splitext(name)
    candidate = os.path.join(destination_dir, name)
    n = 0
    while os.path.exists(candidate):
        if os.path.getsize(candidate) == os.path.getsize(source) and _sha256(candidate) == _sha256(source):
            return candidate, True
        n += 1
        candidate = os.path.join(destination_dir, "{}-{}{}".format(stem, n, ext))
    return candidate, False


def _copy_verified(source, target):
    """Copies source to target via "<target>.partial", flushed and size-checked.

    The ".partial" name keeps a half-copied file from ever looking like a finished recording
    to a person or a sync client. fsync makes sure the bytes are on the disk before we later
    delete the original: otherwise a power cut a moment after the move could lose both copies.
    """
    partial = target + ".partial"
    try:
        with open(source, "rb") as src, open(partial, "wb") as dst:
            shutil.copyfileobj(src, dst, 1024 * 1024)
            dst.flush()
            os.fsync(dst.fileno())
        if os.path.getsize(partial) != os.path.getsize(source):
            raise OSError("copy was not the same size as the original")
        # os.rename would silently replace a file that appeared at `target` in the meantime;
        # link-then-unlink refuses instead (EEXIST), keeping the no-overwrite promise. Some
        # filesystems (FAT, many FUSE mounts) have no links, so they use a checked rename.
        try:
            os.link(partial, target)
            os.remove(partial)
        except OSError as e:
            if e.errno == errno.EEXIST:
                raise
            if os.path.exists(target):
                raise OSError("a file appeared at {} during the copy".format(target))
            os.rename(partial, target)
    except BaseException:
        try:
            os.remove(partial)
        except OSError:
            pass
        raise


def move_one_part(path, destination_dir, retry_count=3, retry_delay_ms=500):
    """Moves one file with retries; returns a MoveResult. Never raises.

    A file that is briefly busy (a backup tool or a sync client reading it) is retried a few
    times before giving up for now.
    """
    name = os.path.basename(path)
    last_error = ""
    for attempt in range(1, max(1, retry_count) + 1):
        try:
            os.makedirs(destination_dir, exist_ok=True)
            target, already_there = get_free_target_path(path, destination_dir)
            if not already_there:
                try:
                    # Fast path: same filesystem -> instant, atomic hard link (see module docstring).
                    os.link(path, target)
                except OSError as e:
                    if e.errno == errno.EEXIST:
                        raise  # someone created that name since we checked; retry picks a new one
                    _copy_verified(path, target)
                if os.path.getsize(target) != os.path.getsize(path):
                    raise OSError("the file in the save folder is not the same size as the original")
            # Only now, with a verified copy in place, is it safe to let go of the staging file.
            os.remove(path)
            write_log("Moved {} to {}".format(name, target))
            return MoveResult(name, True, "", target)
        except Exception as e:
            last_error = str(e)
            if attempt < retry_count:
                time.sleep(retry_delay_ms / 1000.0)
    write_log("Could not move {}; it stays in staging. {}".format(name, last_error), "Warn")
    return MoveResult(name, False, last_error, "")


def move_finished_parts(staging_dir, destination_dir, exclude_names=(), retry_count=3, retry_delay_ms=500):
    """Moves every finished recording part from staging to the destination folder.

    exclude_names lists files that must not be touched yet (the part ffmpeg is still writing).
    Never raises: a destination that is missing, offline or unwritable just produces moved=False
    results and leaves the files safely in staging for the next attempt.
    """
    results = []
    if not destination_dir:
        return results  # no save folder chosen yet: nothing can be moved, nothing is lost
    for path in get_leftover_parts(staging_dir):
        if os.path.basename(path) in exclude_names:
            continue
        results.append(move_one_part(path, destination_dir, retry_count, retry_delay_ms))
    return results
