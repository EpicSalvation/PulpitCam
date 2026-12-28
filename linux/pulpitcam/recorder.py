"""recorder.py -- the headless recorder: starts, supervises and stops one ffmpeg recording (port of src/Recorder.psm1).

WHY IT EXISTS: this is the part that must not fail on a Sunday morning. It has NO window code
on purpose: the window (gui.py) only calls the methods here. That keeps the important logic
testable without clicking anything, and lets a future version run scheduled recordings with no
window at all (design section 6).

HOW IT IS SHAPED: a RecorderSession holds the state (State, events, the ffmpeg process...).
Supervision has NO threads of its own: the window calls tick() about once a second and
everything -- noticing a dropped camera, restarting, moving finished files, checking disk space
-- happens in that call, on the window's thread. One thread doing the deciding means no race
conditions. The single exception is StderrPump, a tiny reader thread that ONLY follows ffmpeg's
message file (see its docstring for why it is a file and why a thread).

WHAT ffmpeg DOES: it copies the camera's already-compressed video and audio straight into MKV
files ("-c copy"), so there is no re-encoding and almost no CPU use. Files are cut into
numbered parts by ffmpeg's "segment" muxer.

TIME: every interval (stall watchdog, retry timer, "camera lost" clock) uses time.monotonic(),
not the wall clock. A church PC that boots with a wrong clock and gets corrected by network
time mid-sermon would otherwise jump hours at once and trigger (or suppress) the watchdogs.
The wall clock is used only for the file name and the log.
"""

import os
import re
import subprocess
import threading
import time
from collections import deque, namedtuple
from datetime import datetime

from . import mover
from .applog import write_log
from .system import die_with_parent, get_free_gb

# States, in the same words the Windows version and the UI logic use.
IDLE, RECORDING, RECONNECTING, CAMERA_LOST, STOPPING, STOPPED = (
    "Idle", "Recording", "Reconnecting", "CameraLost", "Stopping", "Stopped")
ACTIVE_STATES = (RECORDING, RECONNECTING, CAMERA_LOST)

Event = namedtuple("Event", "time kind text")
Status = namedtuple("Status", "state elapsed current_file part_count banner warnings")
Sample = namedtuple("Sample", "time length")

TOO_OLD_BANNER = "This ffmpeg is too old - open Setup and install a newer ffmpeg"
LOST_BANNER = "CAMERA LOST - NOT RECORDING"
DISK_FULL_BANNER = "Disk full - recording stopped"


class StderrPump:
    """Follows ffmpeg's stderr (written to a FILE, see below) and keeps track of recording progress.

    WHY A FILE AND NOT A PIPE: if PulpitCam dies, the kernel asks the orphaned ffmpeg to finish
    with SIGINT (system.die_with_parent). A pipe whose reader has died makes every later write by
    ffmpeg fail with EPIPE/SIGPIPE, and how a given ffmpeg build reacts to that while it is shutting
    down is not something we control. A file can always be written, so that question never arises.
    A file also can never fill up and block ffmpeg, which is the other danger of a pipe nobody
    reads. Cost: a few megabytes of progress text per hour in staging, deleted once read.

    WHY A THREAD: reading the file once a second from the tick would also work, but a thread
    keeps the latest error lines and progress up to date between ticks for almost no cost. It
    shares exactly two things with the window thread -- an int and a bounded deque -- and both
    are safe to share under CPython's GIL (int assignment and deque.append are atomic), so no
    lock is needed.

    WHY "out_time" AND NOT THE FILE SIZE: the MKV muxer holds a whole cluster in memory before
    writing it, so the recording on disk can sit at 0 bytes for many seconds while recording is
    perfectly healthy. The "-progress" counter only advances when packets really arrive from the
    camera, so the stall watchdog and "is it recording?" use it instead.
    """

    # The "-progress" output is a block of key=value lines. They are not messages for a human,
    # so they are consumed here and kept out of the error history.
    _PROGRESS_KEYS = ("frame=", "fps=", "stream_", "bitrate=", "total_size=", "out_time_us=", "out_time_ms=",
                      "out_time=", "dup_frames=", "drop_frames=", "speed=", "progress=")

    def __init__(self, path, process):
        self.lines = deque(maxlen=500)   # bounded: a camera failing in a loop could print forever
        self._out_time_us = -1           # how much has been recorded, in microseconds (-1 = nothing yet)
        self._thread = threading.Thread(target=self._run, args=(path, process), name="ffmpeg-stderr", daemon=True)
        self._thread.start()

    def _handle(self, line):
        if line.startswith(self._PROGRESS_KEYS):
            # out_time_ms is (despite its name) also in microseconds; ffmpeg older than 4.2 only
            # prints that one, so both are accepted.
            if line.startswith(("out_time_us=", "out_time_ms=")):
                try:
                    v = int(line.split("=", 1)[1])
                    if v > 0:
                        self._out_time_us = v
                except ValueError:
                    pass  # "N/A" before the first packet
            return
        if line:
            self.lines.append(line)

    def _run(self, path, process):
        """Reads new lines as they are appended ("tail -f"), until ffmpeg has exited and all is read."""
        pending = b""
        try:
            with open(path, "rb") as f:
                while True:
                    chunk = f.read(65536)
                    if chunk:
                        pending += chunk
                        # Only complete lines are handled; a line ffmpeg is half-way through
                        # writing stays in `pending` until its newline arrives.
                        *complete, pending = pending.split(b"\n")
                        for raw in complete:
                            self._handle(raw.decode("utf-8", "replace").rstrip("\r"))
                        continue
                    if process.poll() is not None:
                        # Exited. One more read catches anything written just before the exit.
                        rest = f.read()
                        for raw in (pending + rest).split(b"\n"):
                            self._handle(raw.decode("utf-8", "replace").rstrip("\r"))
                        return
                    time.sleep(0.2)
        except Exception:
            pass  # a vanished log file only costs us progress information; the watchdog copes

    def out_time_us(self):
        return self._out_time_us

    def join(self, timeout):
        """Waits until everything ffmpeg printed before exiting has been read (its last error lines)."""
        self._thread.join(timeout)


def new_ffmpeg_arguments(url, staging_dir, prefix, split_minutes=30, start_part=1, input_arguments=(),
                         segment_seconds_override=0):
    """Builds the ffmpeg argument LIST for one recording run.

    "Do not split" (split_minutes = 0) uses a 12-hour segment time, so there is only one code
    path whether or not the user wants splitting. -segment_start_number lets a restart after a
    dropped connection carry on numbering (part03, part04...) instead of overwriting part01.

    DIFFERENCE FROM WINDOWS: no "-stats_period 1". That option only exists in ffmpeg 4.4+, and
    without it ffmpeg still prints progress about twice a second, which is all the watchdog
    needs. Leaving it out lets the ffmpeg 4.2 in Ubuntu 20.04 / Debian 11 work.
    """
    if segment_seconds_override > 0:
        seconds = segment_seconds_override       # tests only: split every few seconds
    elif split_minutes > 0:
        seconds = split_minutes * 60
    else:
        seconds = 43200

    # -progress pipe:2 = machine-readable progress on stderr (read by StderrPump).
    a = ["-hide_banner", "-nostats", "-loglevel", "warning", "-progress", "pipe:2"]
    # TCP is far more dependable than UDP on busy church Wi-Fi; the option only applies to rtsp:// inputs.
    if url.startswith("rtsp://"):
        a += ["-rtsp_transport", "tcp"]
    a += list(input_arguments)
    a += ["-i", url,
          "-map", "0",                       # keep every stream (video and audio)
          "-c", "copy",                      # no re-encoding: this is what keeps CPU use tiny
          "-f", "segment",
          "-segment_format", "matroska",     # MKV survives a crash or a cut-off stream; MP4 does not
          "-reset_timestamps", "1",          # every part starts at time zero, so each plays on its own
          "-segment_start_number", str(start_part),
          "-segment_time", str(seconds),
          os.path.join(staging_dir, prefix + "_part%02d.mkv")]
    return a


def new_recording_prefix(staging_dir, now=None):
    """Returns the date-and-time file name prefix for a new recording, e.g. 2026-12-01_0930.

    If a file with that prefix is already in staging (Start pressed twice in the same minute, or
    a crash left files behind) a letter is added -- 2026-12-01_0930b -- so a new recording can
    never overwrite an older one.
    """
    base = (now or datetime.now()).strftime("%Y-%m-%d_%H%M")

    def taken(prefix):
        try:
            return any(n.startswith(prefix + "_part") for n in os.listdir(staging_dir))
        except OSError:
            return False

    candidate = base
    for letter in "bcdefghijklmnopqrstuvwxyz":
        if not taken(candidate):
            break
        candidate = base + letter
    return candidate


def test_part_stalled(samples, now, stall_seconds=15):
    """True when the recorded amount has not grown for stall_seconds.

    samples is the history of Sample(time, length). A camera that is still "connected" but sends
    nothing (Wi-Fi dropped without closing the socket) leaves ffmpeg waiting forever; this is how
    the recorder notices and restarts it. We look at the run of identical values at the END of
    the history, so one burst of growth resets the clock.
    """
    if not samples:
        return False
    last = samples[-1]
    since = last.time
    for s in reversed(samples[:-1]):
        if s.length != last.length:
            break
        since = s.time
    return (now - since) >= stall_seconds


class RecorderSession:
    """One recording, from Start to Stop, including every automatic restart in between.

    config keys: ffmpeg_path, url, staging_dir, destination_dir, split_minutes, input_arguments,
    and optional tuning (stall_seconds, retry_seconds, lost_banner_seconds, stop_wait_seconds,
    warn_gb, stop_gb, get_free_gb, segment_seconds_override). Missing tuning values get the
    design defaults: 15 s stall watchdog, retry every 5 s, banner after 30 s, 10 s clean-stop
    wait, warn under 5 GB free and stop under 1 GB.
    """

    def __init__(self, config):
        cfg = {
            "split_minutes": 30, "input_arguments": (), "segment_seconds_override": 0,
            "stall_seconds": 15, "retry_seconds": 5, "lost_banner_seconds": 30, "stop_wait_seconds": 10,
            "warn_gb": 5, "stop_gb": 1, "get_free_gb": get_free_gb,
        }
        cfg.update(config)
        self.config = cfg
        self.state = IDLE
        self.events = []
        self.process = None
        self.pump = None
        self.pump_log = None
        self.launch_count = 0
        self.prefix = ""
        self.next_part = 1
        self.moved_count = 0
        self.started_at = None            # monotonic, for the elapsed-time display
        self.stopped_at = None
        self.banner = ""
        self.warnings = []
        self.samples = []                 # progress history used by the stall watchdog
        self.lost_since = None            # when the camera was last known to be delivering (start of the "lost" clock)
        self.last_launch_at = None
        self.last_disk_check_at = None
        self.last_growth_at = None
        self.max_part_seen = 0            # part numbering must survive moves and restarts
        self.next_move_at = None
        self.warned_low_disk = False

    # --------------------------------------------------------------------------------------
    def add_event(self, kind, text):
        """Records something that happened, and writes it to the log.

        Events are how the window learns what happened and how tests check what the recorder
        did, without reading the log file. Kept bounded so a day-long outage cannot grow it forever.
        """
        self.events.append(Event(datetime.now(), kind, text))
        del self.events[:-1000]
        write_log(text, kind)

    def _set_state(self, state, text):
        """Changes state and logs it ONLY when it really changed.

        The tick runs every second; without this check the log would fill with one identical
        "Reconnecting" line per second during an outage.
        """
        if self.state != state:
            self.state = state
            if text:
                self.add_event("Info", text)

    def _launch_ffmpeg(self):
        """Starts ffmpeg (first start and every restart).

        stdin is a pipe so we can send "q" for a clean stop; stderr is drained by StderrPump so
        ffmpeg can never block on a full pipe; stdout is unused. die_with_parent makes sure an
        orphaned ffmpeg cannot keep recording unsupervised if PulpitCam itself dies.
        """
        c = self.config
        args = new_ffmpeg_arguments(c["url"], c["staging_dir"], self.prefix, int(c["split_minutes"]),
                                    self.next_part, c["input_arguments"], c["segment_seconds_override"])
        self.last_launch_at = time.monotonic()   # set first: a failed launch still waits retry_seconds
        # ffmpeg's messages go to a hidden file in staging (not .mkv, so the mover ignores it);
        # see StderrPump for why this must not be a pipe. One file per launch, deleted once read.
        self.launch_count += 1
        log_path = os.path.join(c["staging_dir"], ".ffmpeg-{}-{}.log".format(self.prefix, self.launch_count))
        with open(log_path, "wb") as log:
            # The child gets its own copy of the file descriptor, so closing ours right after
            # the launch is correct; ffmpeg keeps writing to it.
            proc = subprocess.Popen([c["ffmpeg_path"]] + args, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                    stderr=log, preexec_fn=die_with_parent)
        self.pump = StderrPump(log_path, proc)
        self.pump_log = log_path
        self.process = proc
        self.samples = []

    # --------------------------------------------------------------------------------------
    def start(self):
        """Starts recording.

        Creates the staging folder, picks a file name prefix, and launches ffmpeg. If ffmpeg
        cannot even be launched the session goes to Reconnecting rather than raising, so the
        normal retry logic in tick() keeps trying and the volunteer sees a status instead of an
        error box.
        """
        c = self.config
        os.makedirs(c["staging_dir"], exist_ok=True)
        # ffmpeg message files left by a crash are of no further use (unlike recordings, which are
        # never deleted). Only our own hidden .ffmpeg-*.log names are touched.
        for n in os.listdir(c["staging_dir"]):
            if n.startswith(".ffmpeg-") and n.endswith(".log"):
                try:
                    os.remove(os.path.join(c["staging_dir"], n))
                except OSError:
                    pass
        self.prefix = new_recording_prefix(c["staging_dir"])
        self.started_at = time.monotonic()
        try:
            self._launch_ffmpeg()
            self.state = RECORDING
            self.add_event("Info", "Recording started ({})".format(self.prefix))
        except Exception as e:
            self.state = RECONNECTING
            self.lost_since = time.monotonic()
            self.add_event("Error", "Could not start ffmpeg: {}".format(e))

    def stop(self, banner=""):
        """Stops recording cleanly and moves every recorded part to the destination folder.

        Sends "q" to ffmpeg so it finishes the current file properly, waits up to
        stop_wait_seconds, and only then kills it as a last resort (an MKV cut off that way still
        plays). Works in any state, including CameraLost, and returns promptly: a hung camera
        must not be able to hang the Stop button.
        """
        c = self.config
        self.state = STOPPING
        p = self.process
        if p:
            try:
                if p.poll() is None:
                    p.stdin.write(b"q")
                    p.stdin.flush()
                    try:
                        p.wait(timeout=c["stop_wait_seconds"])
                    except subprocess.TimeoutExpired:
                        self.add_event("Warn", "ffmpeg did not stop in time; ending it.")
                        p.kill()
                        p.wait(timeout=5)
            except Exception:
                # Writing to a process that has just exited raises BrokenPipeError; it is gone,
                # which is what we wanted. Make sure, then carry on.
                try:
                    if p.poll() is None:
                        p.kill()
                        p.wait(timeout=5)
                except Exception:
                    pass
            self._close_process()
        # Everything is finished now, so nothing is excluded from the final move.
        results = mover.move_finished_parts(c["staging_dir"], c["destination_dir"])
        self.moved_count += sum(1 for r in results if r.moved)
        # Count what is still in staging rather than only the failed moves: with no save folder
        # set at all nothing is even attempted, and the volunteer must still be told.
        left = [p for p in mover.get_leftover_parts(c["staging_dir"])
                if self.prefix and os.path.basename(p).startswith(self.prefix + "_part")]
        if left:
            self.add_event("Warn", "{} file(s) could not be moved and were kept in {}.".format(len(left), c["staging_dir"]))
        self.stopped_at = time.monotonic()
        self.state = STOPPED
        # A normal stop clears the banner; an automatic stop (disk full) passes its message so the
        # volunteer still sees WHY recording ended.
        self.banner = banner
        self.add_event("Info", "Recording stopped.")

    def _close_process(self):
        """Releases the finished ffmpeg's pipes and forgets it."""
        p = self.process
        if p:
            try:
                p.stdin.close()
            except Exception:
                pass
            if self.pump:
                self.pump.join(2)
            # Its messages have been read (and anything important logged), so the file can go.
            try:
                os.remove(self.pump_log)
            except (OSError, TypeError):
                pass
        self.process = None

    # --------------------------------------------------------------------------------------
    def part_files(self):
        """This session's part files still in staging, as (number, path), sorted by number.

        Part numbers come from the file names (<prefix>_partNN.mkv). Files already moved to the
        destination are not listed, which is why the session also remembers max_part_seen.
        """
        c = self.config
        if not self.prefix:
            return []
        try:
            names = os.listdir(c["staging_dir"])
        except OSError:
            return []
        pattern = re.compile(re.escape(self.prefix) + r"_part(\d+)\.mkv$")
        out = []
        for n in names:
            m = pattern.match(n)
            if m:
                out.append((int(m.group(1)), os.path.join(c["staging_dir"], n)))
        return sorted(out)

    def status(self):
        """A read-only snapshot for the window: state, elapsed seconds, current file, parts, banner, warnings."""
        parts = self.part_files()
        end = self.stopped_at if self.stopped_at else time.monotonic()
        elapsed = (end - self.started_at) if self.started_at else 0.0
        banner = self.banner
        if not banner and self.state == CAMERA_LOST:
            banner = LOST_BANNER
        return Status(self.state, elapsed, os.path.basename(parts[-1][1]) if parts else "",
                      len(parts) + self.moved_count, banner, list(self.warnings))

    # --------------------------------------------------------------------------------------
    def tick(self, now=None):
        """One supervision step; the window calls this about once a second. Returns the new state.

        Each tick: (1) notice that ffmpeg exited or stalled, (2) restart it every retry_seconds
        (continuing part numbers), (3) decide Recording / Reconnecting / CameraLost, (4) move
        finished parts to the save folder, (5) check free disk space.

        It NEVER raises: an exception in a timer callback would put an error box in front of a
        volunteer mid-service, so everything is caught, logged, and the next tick tries again.
        `now` is a time.monotonic() value; tests pass their own to control time.
        """
        now = time.monotonic() if now is None else now
        try:
            if self.state not in ACTIVE_STATES:
                return self.state
            c = self.config

            # Remember the highest part number ever seen so restarts never reuse a number, even
            # after earlier parts were moved out of staging.
            parts = self.part_files()
            if parts:
                self.max_part_seen = max(self.max_part_seen, parts[-1][0])

            # --- (1) is ffmpeg alive, and is it still receiving video? -----------------------
            p = self.process
            if p and p.poll() is None:
                length = self.pump.out_time_us() if self.pump else -1
                prev = self.samples[-1].length if self.samples else None
                if length > 0 and prev != length:
                    self.last_growth_at = now
                self.samples.append(Sample(now, length))
                del self.samples[:-120]
                if test_part_stalled(self.samples, now, c["stall_seconds"]):
                    self.add_event("Warn", "No new video for {} seconds; restarting the recorder.".format(c["stall_seconds"]))
                    try:
                        p.kill()
                        p.wait(timeout=3)
                    except Exception:
                        pass
            p = self.process
            if p and p.poll() is not None:
                if self.pump:
                    self.pump.join(2)   # make sure ffmpeg's last words have been read
                tail = " | ".join(list(self.pump.lines)[-2:]) if self.pump else ""
                self.add_event("Warn", "ffmpeg stopped (code {}). {}".format(p.returncode, tail))
                # An ffmpeg that rejects our options quits instantly every time. Left alone that
                # would look exactly like a lost camera, and a volunteer could never work out why.
                if re.search(r"Unrecognized option|Option not found", tail):
                    self.banner = TOO_OLD_BANNER
                    self.add_event("Error", "ffmpeg rejected our options; it is too old.")
                self._close_process()
                if self.lost_since is None:
                    self.lost_since = self.last_growth_at if self.last_growth_at is not None else now

            # --- (2) restart, retrying every retry_seconds -----------------------------------
            if not self.process:
                due = self.last_launch_at is None or (now - self.last_launch_at) >= c["retry_seconds"]
                if due:
                    self.next_part = max(self.max_part_seen, 0) + 1
                    try:
                        self._launch_ffmpeg()
                    except Exception as e:
                        self.add_event("Error", "Could not start ffmpeg: {}".format(e))

            # --- (3) decide the state ----------------------------------------------------------
            alive = bool(self.process) and self.process.poll() is None
            # Flowing = ffmpeg is running AND has received some video since this launch.
            flowing = alive and self.pump is not None and self.pump.out_time_us() > 0
            if flowing:
                if self.state != RECORDING:
                    self.add_event("Info", "Camera is back; recording.")
                self.state = RECORDING
                self.lost_since = None
            elif (self.state == RECORDING and alive and self.lost_since is None and self.last_launch_at is not None
                  and (now - self.last_launch_at) < 10):
                # Startup grace: ffmpeg needs a few seconds to connect before the first packet,
                # and showing "Reconnecting" for a healthy start would alarm the volunteer. It
                # applies only to a FIRST launch: any exit or stall sets lost_since above, so a
                # restart is always reported honestly as Reconnecting.
                pass
            else:
                if self.lost_since is None:
                    self.lost_since = self.last_growth_at if self.last_growth_at is not None else now
                if (now - self.lost_since) >= c["lost_banner_seconds"]:
                    self._set_state(CAMERA_LOST, "Camera not found; NOT recording.")
                else:
                    self._set_state(RECONNECTING, "Connection lost; trying to reconnect.")

            # --- (4) move finished parts ---------------------------------------------------------
            if self.next_move_at is None or now >= self.next_move_at:
                # Never touch the part ffmpeg is writing (the highest number while it is alive), and
                # never touch files from other sessions: those are offered to the user at startup.
                exclude = set()
                try:
                    exclude.update(n for n in os.listdir(c["staging_dir"])
                                   if n.endswith(".mkv") and not n.startswith(self.prefix + "_part"))
                except OSError:
                    pass
                if alive and parts:
                    exclude.add(os.path.basename(parts[-1][1]))
                results = mover.move_finished_parts(c["staging_dir"], c["destination_dir"], exclude)
                self.moved_count += sum(1 for r in results if r.moved)
                failed = [r for r in results if not r.moved]
                if failed:
                    self.add_event("Warn", "{} finished file(s) could not be moved yet: {}".format(len(failed), failed[0].error))
                    self.next_move_at = now + 30      # back off so a broken folder does not stall every tick
                else:
                    self.next_move_at = now + 5

            # --- (5) disk space ------------------------------------------------------------------
            if self.last_disk_check_at is None or (now - self.last_disk_check_at) >= 10:
                self.last_disk_check_at = now
                free = float(c["get_free_gb"](c["staging_dir"]))
                if free < c["stop_gb"]:
                    self.add_event("Error", "Disk almost full ({:.1f} GB free); stopping.".format(free))
                    self.stop(banner=DISK_FULL_BANNER)
                elif free < c["warn_gb"] and not self.warned_low_disk:
                    self.warned_low_disk = True
                    self.warnings.append("Low disk space: {:.1f} GB free".format(free))
                    self.add_event("Warn", "Low disk space: {:.1f} GB free".format(free))
        except Exception as e:
            # A tick must never raise (see docstring). Log it and let the next tick retry.
            try:
                self.add_event("Error", "Supervisor error: {}".format(e))
            except Exception:
                pass
        return self.state
