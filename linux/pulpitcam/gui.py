"""gui.py -- the windows a volunteer sees: the main window and the first-run setup wizard (port of src/Gui.psm1).

DESIGN RULE: this file is a THIN layer. Every decision that matters (is the camera reachable,
what happens when it drops, where files go, what the big button should say) is made by a
function in another module that is unit-tested. Here we only draw widgets and call those
functions.

WHY TKINTER: it is Python's standard toolkit, it needs no compiler and no pip, and every
distribution packages it (python3-tk / python3-tkinter / tk). It is plain-looking, but this
app has one big button and a few lines of text, and "nothing else to install" matters more on
a church PC than a modern look.

THREADING RULE: Tk is not thread-safe, so every widget is touched only from the main thread.
The camera check (up to ~40 seconds against an unreachable camera) runs on a worker thread so
the window stays responsive; the worker only returns a result, which the main thread picks up
with after() polling. ffmpeg for recording is always started from the main thread (see
system.die_with_parent for why that matters).

ERROR RULE: Tk calls report_callback_exception for any exception in a click handler or timer.
We replace it (see _install_error_handler) so the error is logged and the volunteer sees one
plain sentence instead of a traceback; the recording itself is a separate ffmpeg process and
keeps going. This replaces the Windows version's Invoke-UiAction wrapper around every handler.
"""

import os
import signal
import tempfile
import threading
import tkinter as tk
import tkinter.font as tkfont
from tkinter import filedialog, messagebox

from . import camera, cloud_folders, ffmpeg_tools, mover, paths, secrets_store, settings as settings_mod, system, ui_logic
from .applog import get_log_file, write_log
from .recorder import ACTIVE_STATES, CAMERA_LOST, RECORDING, STOPPED, STOPPING, RecorderSession

WHITE = "#FFFFFF"
WARN_COLOR = "#EF6C00"
OK_COLOR = "#2E7D32"

# Where the camera check's still picture goes. It is per-user (the temp folder plus the uid) so two
# accounts on one PC never overwrite each other's picture.
STILL_PATH = os.path.join(tempfile.gettempdir(), "pulpitcam-check-{}.png".format(os.getuid()))


# ------------------------------------------------------------------------------------------
# Small helpers shared by both windows
# ------------------------------------------------------------------------------------------
def _fonts(root):
    """Builds the three fonts the windows use, from the desktop's own default font family.

    Big text matters for volunteers and for old monitors, so the base size is 12 points and
    the big button is 22. Using the desktop's family (instead of naming one) avoids Tk
    falling back to an ugly bitmap font on a distribution that lacks the named font.
    """
    family = tkfont.nametofont("TkDefaultFont").actual("family")
    return {
        "normal": tkfont.Font(root=root, family=family, size=12),
        "bold": tkfont.Font(root=root, family=family, size=14, weight="bold"),
        "big": tkfont.Font(root=root, family=family, size=22, weight="bold"),
        "banner": tkfont.Font(root=root, family=family, size=16, weight="bold"),
    }


def _install_error_handler(root, owner_getter):
    """Turns any uncaught exception in a Tk callback into a log entry plus a friendly message."""
    def handler(exc_type, exc, tb):
        import traceback
        write_log("Unhandled error in the window: {}".format("".join(traceback.format_exception(exc_type, exc, tb))), "Error")
        try:
            messagebox.showerror("PulpitCam", "Sorry, PulpitCam could not do that.\n\n{}".format(exc), parent=owner_getter())
        except Exception:
            pass
    root.report_callback_exception = handler


def run_in_background(root, work, on_done, poll_ms=150):
    """Runs work() on a worker thread and then calls on_done(result) on the Tk main thread.

    Tk widgets must only be touched from the main thread, so the worker never calls on_done
    itself: the main thread polls a shared slot with after() until the result is there.
    An exception inside work() is delivered to on_done as the result, so it can be reported.
    """
    box = {}

    def worker():
        try:
            box["result"] = work()
        except Exception as e:  # handed to on_done on the main thread
            box["result"] = e

    threading.Thread(target=worker, name="pulpitcam-worker", daemon=True).start()

    def poll():
        if "result" in box:
            on_done(box["result"])
        else:
            root.after(poll_ms, poll)
    root.after(poll_ms, poll)


def check_camera_async(root, cam_settings, password, ffmpeg_path, on_done):
    """Runs the camera check in the background; on_done(CameraResult) is called on the main thread.

    A failure to even run the check (an unexpected exception) becomes a normal failed result
    with a plain message, so the caller has only one kind of answer to handle.
    """
    url = settings_mod.get_camera_url(cam_settings, password)

    def done(result):
        if isinstance(result, Exception):
            write_log("Camera check failed to run: {}".format(result), "Error")
            result = camera.CameraResult(False, "Unknown", "PulpitCam could not run the camera check. "
                                         "Check the camera address and try again.", "", 0, 0, False, "")
        on_done(result)

    run_in_background(root, lambda: camera.test_camera_stream(ffmpeg_path, url, STILL_PATH, timeout_sec=20), done)


def resolve_ffmpeg(app_dir, current_settings):
    return ffmpeg_tools.find_ffmpeg(app_dir, current_settings.get("FfmpegPath", ""))


# ------------------------------------------------------------------------------------------
# MAIN WINDOW
# ------------------------------------------------------------------------------------------
class MainWindow:
    """One big button, the picture from the last camera check, status lines, and a red emergency banner.

    A 1-second after() timer drives everything (supervising the recorder and refreshing the
    labels). Tk timers run on the main thread, so supervision and screen updates never run at
    the same time and no locks are needed.
    """

    def __init__(self, root, app_dir):
        self.root = root
        self.app_dir = app_dir
        self.settings_path = paths.settings_path()
        self.settings = settings_mod.get_settings(self.settings_path)
        self.ffmpeg_path = resolve_ffmpeg(app_dir, self.settings)
        self.session = None
        self.camera_checked = False
        self.checking = False          # a camera check is running on a worker thread
        self.alert_played = False
        self.message = ""
        self.info = ""
        self.warning = ""
        self.show_address = False
        self.photo = None              # keep a reference, or Tk's PhotoImage is garbage-collected and vanishes
        self.keep_awake = system.KeepAwake()
        self.quit_requested = False    # set by SIGTERM/SIGHUP (logout, shutdown); handled in the timer
        self.fonts = _fonts(root)
        self._build()

    # --- layout ------------------------------------------------------------------------------
    def _build(self):
        r = self.root
        f = self.fonts
        r.title("PulpitCam")
        r.resizable(False, False)
        r.columnconfigure(0, minsize=540)
        pad = {"padx": 20, "sticky": "we"}

        # Red emergency banner across the top, blank unless something needs attention NOW. Its
        # space is ALWAYS reserved (it is blanked, never removed): if it appeared by pushing the
        # window down, the big button would jump away from under a volunteer's mouse just as
        # they reach for Stop.
        self.normal_bg = r.cget("bg")
        self.banner = tk.Label(r, bg=self.normal_bg, fg=WHITE, font=f["banner"], height=2, wraplength=500)
        self.banner.grid(row=0, column=0, sticky="we")
        # The one big button. tk.Button (not ttk) because only it honours a background colour on every theme.
        self.button = tk.Button(r, font=f["big"], fg=WHITE, activeforeground=WHITE, disabledforeground="#EEEEEE",
                                relief="flat", height=2, command=self._on_big_button)
        self.button.grid(row=1, column=0, pady=(12, 6), **pad)
        # The status line sits directly under the button: the first thing a volunteer reads after a click.
        self.status = tk.Label(r, font=f["normal"], wraplength=490, justify="left", anchor="w")
        self.status.grid(row=2, column=0, **pad)
        self.elapsed = tk.Label(r, font=f["normal"], anchor="w")
        self.elapsed.grid(row=3, column=0, **pad)
        self.file = tk.Label(r, font=f["normal"], anchor="w")
        self.file.grid(row=4, column=0, **pad)
        self.warnings = tk.Label(r, font=f["normal"], fg=WARN_COLOR, wraplength=490, justify="left", anchor="w")
        self.warnings.grid(row=5, column=0, **pad)

        # Address box: only visible after a failed check. "Advanced..." reveals the stream port and
        # path (for cameras other than the VM33); hidden by default so volunteers never see them.
        self.address_panel = tk.Frame(r)
        self.address_panel.grid(row=6, column=0, pady=(6, 0), **pad)
        tk.Label(self.address_panel, text="Camera address (IP):", font=f["normal"]).grid(row=0, column=0, columnspan=2, sticky="w")
        self.address_box = tk.Entry(self.address_panel, font=f["normal"], width=24)
        self.address_box.grid(row=1, column=0, sticky="w")
        tk.Button(self.address_panel, text="Advanced...", font=f["normal"],
                  command=self._toggle_advanced).grid(row=1, column=1, padx=(10, 0), sticky="w")
        self.advanced_panel = tk.Frame(self.address_panel)
        self.advanced_panel.grid(row=2, column=0, columnspan=2, sticky="w", pady=(6, 0))
        tk.Label(self.advanced_panel, text="Port:", font=f["normal"]).grid(row=0, column=0, sticky="w")
        self.port_box = tk.Entry(self.advanced_panel, font=f["normal"], width=7)
        self.port_box.grid(row=0, column=1, sticky="w")
        tk.Label(self.advanced_panel, text="Path:", font=f["normal"]).grid(row=0, column=2, padx=(14, 0), sticky="w")
        self.path_box = tk.Entry(self.advanced_panel, font=f["normal"], width=22)
        self.path_box.grid(row=0, column=3, sticky="w")
        tk.Label(self.advanced_panel, text="The VM33 uses port 554 and path /live/mainstream.",
                 font=f["normal"]).grid(row=1, column=0, columnspan=4, sticky="w")
        self.advanced_panel.grid_remove()
        self._fill_address_boxes()

        self.picture = tk.Label(r, relief="solid", borderwidth=1)
        self.picture.grid(row=7, column=0, padx=20, pady=(10, 0), sticky="w")
        self.info_label = tk.Label(r, font=f["normal"], anchor="w")
        self.info_label.grid(row=8, column=0, **pad)

        bottom = tk.Frame(r)
        bottom.grid(row=9, column=0, padx=20, pady=(14, 16), sticky="w")
        self.setup_button = tk.Button(bottom, text="Setup...", font=f["normal"], command=self._on_setup)
        self.setup_button.pack(side="left")
        tk.Button(bottom, text="Open recordings folder", font=f["normal"],
                  command=self._on_open_folder).pack(side="left", padx=(10, 0))

        # Closing the window is the other way a recording could be lost by accident, so it gets
        # the same protection as the Stop button (see _on_close).
        r.protocol("WM_DELETE_WINDOW", self._on_close)
        _install_error_handler(r, lambda: self.root)
        # A logout or shutdown sends SIGTERM, a closed terminal SIGHUP, Ctrl+C in a terminal
        # SIGINT. Python runs the handler between Tk callbacks; it only sets a flag, and the
        # timer then stops the recording cleanly (no confirmation: the session is ending either
        # way). ffmpeg receives the same signal from the session and finishes its file too.
        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            try:
                signal.signal(sig, lambda *_: setattr(self, "quit_requested", True))
            except (ValueError, OSError):
                pass

    def _fill_address_boxes(self):
        for box, value in ((self.address_box, self.settings.get("CameraHost", "")),
                           (self.port_box, self.settings.get("CameraPort", 554)),
                           (self.path_box, self.settings.get("CameraPath", ""))):
            box.delete(0, "end")
            box.insert(0, str(value))

    def start(self):
        """Shows the window, offers leftover recordings, and starts the 1-second heartbeat."""
        self.update()
        self.root.deiconify()
        self.root.after(300, self._offer_leftovers)
        self.root.after(1000, self._timer_tick)

    # --- refreshing --------------------------------------------------------------------------
    def _rec_state(self):
        return self.session.state if self.session else "Idle"

    def update(self):
        """Refreshes every label, the big button and the banner from the current state.

        Called after every click and every timer tick. It only READS state and sets widget
        options, so calling it too often is harmless.
        """
        rec = self._rec_state()
        b = ui_logic.get_button_state(bool(self.ffmpeg_path), bool(self.settings.get("SetupDone")),
                                      self.camera_checked, rec)
        enabled = b.enabled and not self.checking
        text = "Checking..." if self.checking else b.text
        self.button.config(text=text, bg=b.color, activebackground=b.color, state="normal" if enabled else "disabled")
        self.button_action = b.action

        status = self.session.status() if self.session else None
        banner = status.banner if status else ""
        self.banner.config(text=banner, bg="#C62828" if banner else self.normal_bg)

        line, elapsed, file_text = self.message, "", ""
        if status and rec in ACTIVE_STATES:
            elapsed = ui_logic.format_elapsed(status.elapsed)
            if status.current_file:
                file_text = "File: {}  (part {})".format(status.current_file, status.part_count)
            line = ui_logic.recording_status_line(rec)
        self.status.config(text=line)
        self.elapsed.config(text=elapsed)
        self.file.config(text=file_text)
        self.warnings.config(text="  ".join(status.warnings) if status and status.warnings else self.warning)
        self.info_label.config(text=self.info)
        if self.photo:
            self.picture.config(image=self.photo)
            self.picture.grid()
        else:
            self.picture.grid_remove()
        # The address box appears only after a failed check, exactly as the volunteer flow requires.
        if self.show_address:
            self.address_panel.grid()
        else:
            self.address_panel.grid_remove()
        self.setup_button.config(state="disabled" if rec in ACTIVE_STATES + (STOPPING,) else "normal")

    def _set_picture(self, path):
        """Shows the camera check's still picture (PNG, already scaled by ffmpeg), or clears it."""
        self.photo = None
        self.picture.config(image="")
        if path and os.path.isfile(path):
            try:
                self.photo = tk.PhotoImage(file=path)
            except tk.TclError as e:
                write_log("Could not show the camera picture: {}".format(e), "Warn")

    # --- the big button ----------------------------------------------------------------------
    def _on_big_button(self):
        """One handler for all four jobs of the big button.

        It looks at the action decided by get_button_state (stored by update()) instead of
        keeping its own idea of the state, so what the button SAYS and what it DOES can never
        disagree.
        """
        action = getattr(self, "button_action", "")
        if action == "Setup":
            self._on_setup()
        elif action == "Check":
            self._check_camera()
        elif action == "Start":
            self._start_recording()
        elif action == "Stop":
            self._stop_recording(confirm=True)
        self.update()

    def _toggle_advanced(self):
        if self.advanced_panel.winfo_ismapped():
            self.advanced_panel.grid_remove()
        else:
            self.advanced_panel.grid()

    def _check_camera(self):
        """Tests the camera and shows a picture, or explains what to fix and shows the address box.

        If the address box is showing (a previous check failed) its contents are saved first, so
        typing a corrected address and pressing the same big button is all that is needed.
        """
        if self.show_address:
            typed = settings_mod.to_camera_host(self.address_box.get())
            if typed:
                self.settings["CameraHost"] = typed
            adv = ui_logic.read_advanced_camera_boxes(self.port_box.get(), self.path_box.get())
            if not adv.ok:
                self.advanced_panel.grid()
                self.message = adv.message
                return
            self.settings["CameraPort"] = adv.port
            self.settings["CameraPath"] = adv.path
            self.path_box.delete(0, "end")
            self.path_box.insert(0, adv.path)
            settings_mod.save_settings(self.settings_path, self.settings)
        if not self.settings.get("CameraHost"):
            self.show_address = True
            self.message = "Type the camera's address (its IP, like 192.168.1.50), then click Check camera."
            return
        self.message = "Checking the camera... (this can take up to 40 seconds)"
        self.info = ""
        self.checking = True
        self.root.config(cursor="watch")
        check_camera_async(self.root, dict(self.settings), secrets_store.load_password(), self.ffmpeg_path,
                           self._check_done)

    def _check_done(self, r):
        self.checking = False
        self.root.config(cursor="")
        if r.ok:
            self.camera_checked = True
            self.show_address = False
            self.message = "Camera is working. Click Start recording when ready."
            self.info = camera.format_stream_info(r)
            self._set_picture(r.still_path)
        else:
            self.camera_checked = False
            self.show_address = True
            self._fill_address_boxes()
            self.message = r.message
            self.info = ""
            self._set_picture("")
        self.update()

    def _start_recording(self):
        """Builds a recorder session and starts it.

        Recording starts even when the save folder cannot be reached right now: files are kept
        safely in staging and moved when the folder is back. Losing a sermon because a network
        share was offline would be far worse than a warning.
        """
        s = self.settings
        self.warning = ""
        try:
            os.makedirs(s["SaveFolder"], exist_ok=True)
        except (OSError, KeyError, TypeError) as e:
            self.warning = "The save folder cannot be reached. Recording anyway; files are kept on this PC and will be moved later."
            write_log("Save folder unavailable at start: {}".format(e), "Warn")
        self.session = RecorderSession({
            "ffmpeg_path": self.ffmpeg_path,
            "url": settings_mod.get_camera_url(s, secrets_store.load_password()),
            "staging_dir": paths.staging_dir(),
            "destination_dir": s.get("SaveFolder", ""),
            "split_minutes": int(s.get("SplitMinutes") or 0),
        })
        self.session.start()
        self.alert_played = False
        self.message = ""
        self.keep_awake.set(True)

    def _stop_recording(self, confirm):
        """Confirms (one accidental click would end a sermon), stops cleanly and reports what was saved."""
        if confirm and not messagebox.askyesno("PulpitCam", "Stop recording?", parent=self.root):
            return
        self.button.config(state="disabled", text="Stopping...")
        self.root.update_idletasks()   # show "Stopping..." during the few seconds the stop takes
        self.session.stop()
        self.keep_awake.set(False)
        self.camera_checked = False
        self.info = ""
        self._set_picture("")
        self.message = "Recording saved ({} file(s) in {}).".format(self.session.moved_count, self.settings.get("SaveFolder"))
        if any("could not be moved" in e.text for e in self.session.events):
            self.warning = "Some files could not be copied to the save folder and are kept in {}.".format(paths.staging_dir())

    # --- heartbeat -----------------------------------------------------------------------------
    def _timer_tick(self):
        """Once a second: supervise the recorder, play the alarm once when the camera is lost, refresh.

        Rescheduled in `finally` so that even an unexpected error here can never stop the
        heartbeat (which would silently stop supervising the recording).
        """
        try:
            if self.quit_requested:
                self._shutdown(stop_without_asking=True)
                return
            if self.session and self.session.state in ACTIVE_STATES:
                state = self.session.tick()
                if state == CAMERA_LOST and not self.alert_played:
                    system.play_alert_sound(self.root.bell)
                    self.alert_played = True
                if state == RECORDING:
                    self.alert_played = False      # re-arm for a later loss
                if state == STOPPED:
                    # The recorder stopped itself (disk full). Release keep-awake and reset the button.
                    self.keep_awake.set(False)
                    self.camera_checked = False
                    self.message = "Recording stopped automatically."
            self.update()
        except Exception as e:
            write_log("Timer error: {}".format(e), "Error")
        finally:
            if not self.quit_requested:
                self.root.after(1000, self._timer_tick)

    # --- other buttons ---------------------------------------------------------------------------
    def _on_setup(self):
        """Re-opens the wizard (for example when the camera's IP changed).

        The old camera check is thrown away afterwards because the settings it was based on may
        have changed.
        """
        if SetupWizard(self.root, self.app_dir, self.fonts).show():
            self.settings = settings_mod.get_settings(self.settings_path)
            self.ffmpeg_path = resolve_ffmpeg(self.app_dir, self.settings)
            self.camera_checked = False
            self.show_address = False
            self.message = ""
            self._fill_address_boxes()
        else:
            # Even a cancelled wizard may have found ffmpeg (installed while it was open).
            self.ffmpeg_path = resolve_ffmpeg(self.app_dir, self.settings)
        self.update()

    def _on_open_folder(self):
        d = self.settings.get("SaveFolder")
        if d and os.path.isdir(d):
            if not system.open_folder(d):
                messagebox.showinfo("PulpitCam", "Recordings are saved in:\n{}".format(d), parent=self.root)
        else:
            messagebox.showinfo("PulpitCam", "The save folder does not exist yet. It is created when you start recording.",
                                parent=self.root)

    def _offer_leftovers(self):
        """Offers to move recordings left in staging by an earlier run (crash, power cut, folder offline).

        Nothing is ever deleted; the volunteer is only asked whether to move them now.
        """
        save = self.settings.get("SaveFolder")
        if not save:
            return
        left = mover.get_leftover_parts(paths.staging_dir())
        if not left:
            return
        if not messagebox.askyesno("PulpitCam", "Found {} recording file(s) from earlier that were never copied to your "
                                   "save folder.\n\nMove them there now?".format(len(left)), parent=self.root):
            return
        results = mover.move_finished_parts(paths.staging_dir(), save)
        failed = [x for x in results if not x.moved]
        if failed:
            messagebox.showwarning("PulpitCam", "{} file(s) could not be moved yet. They are safe in {}.".format(
                len(failed), paths.staging_dir()), parent=self.root)
        else:
            messagebox.showinfo("PulpitCam", "All earlier recordings were moved.", parent=self.root)

    def _on_close(self):
        """Closing while recording asks first, then stops cleanly so the last file is finished."""
        if self.session and self.session.state in ACTIVE_STATES:
            if not messagebox.askyesno("PulpitCam", "A recording is in progress.\n\nStop recording and close PulpitCam?",
                                       icon="warning", parent=self.root):
                return
        self._shutdown(stop_without_asking=True)

    def _shutdown(self, stop_without_asking):
        if self.session and self.session.state in ACTIVE_STATES and stop_without_asking:
            try:
                self.session.stop()
            except Exception as e:
                write_log("Stop on close failed: {}".format(e), "Error")
        self.keep_awake.set(False)
        self.root.destroy()


# ------------------------------------------------------------------------------------------
# SETUP WIZARD (5 steps)
# ------------------------------------------------------------------------------------------
class SetupWizard:
    """The guided setup: ffmpeg, camera, save location, splitting, finish. show() returns True if finished.

    Built for a tech person doing it once. Nothing is written to disk until Finish, so Cancel is
    always safe and leaves the old settings alone.
    """

    NAMES = ("ffmpeg", "Camera", "Save location", "Splitting", "Finish")

    def __init__(self, root, app_dir, fonts):
        self.root = root
        self.app_dir = app_dir
        self.fonts = fonts
        self.settings_path = paths.settings_path()
        self.settings = settings_mod.get_settings(self.settings_path)
        self.ffmpeg_path = resolve_ffmpeg(app_dir, self.settings)
        self.user_ffmpeg = bool(self.settings.get("FfmpegPath")) and self.ffmpeg_path == self.settings.get("FfmpegPath")
        self.new_password = None         # None = keep the saved one; text = replace it at Finish
        self.check_ok = False
        self.checking = False
        # Re-opening setup (for example to change the camera IP) keeps the current save folder
        # instead of forcing the tech person to choose it again.
        self.save_path = self.settings.get("SaveFolder") or ""
        self.index = 0
        self.result = False

    def show(self):
        """Builds the wizard window, waits until it is closed, and returns True if Finish succeeded."""
        f = self.fonts
        w = self.win = tk.Toplevel(self.root)
        w.title("PulpitCam setup")
        w.resizable(False, False)
        # transient() ties the wizard to the main window so it stays on top of it. At first run
        # the main window is still hidden, and some window managers then hide the wizard too,
        # so only do it when the main window is actually on screen.
        if self.root.winfo_viewable():
            w.transient(self.root)
        w.protocol("WM_DELETE_WINDOW", w.destroy)
        _install_error_handler(self.root, lambda: w)

        self.title = tk.Label(w, font=f["bold"], anchor="w")
        self.title.grid(row=0, column=0, columnspan=4, padx=20, pady=(14, 8), sticky="we")
        holder = tk.Frame(w, width=560, height=360)
        holder.grid(row=1, column=0, columnspan=4, padx=20, sticky="nwe")
        holder.grid_propagate(False)   # fixed page area: pages are swapped without the window jumping
        holder.columnconfigure(0, weight=1)
        self.pages = []
        for _ in self.NAMES:
            page = tk.Frame(holder)
            page.grid(row=0, column=0, sticky="nsew")
            self.pages.append(page)
        self._build_ffmpeg_page(self.pages[0])
        self._build_camera_page(self.pages[1])
        self._build_save_page(self.pages[2])
        self._build_split_page(self.pages[3])
        self.summary = tk.Label(self.pages[4], font=f["normal"], justify="left", anchor="nw", wraplength=540)
        self.summary.pack(fill="both", expand=True)

        nav = tk.Frame(w)
        nav.grid(row=2, column=0, columnspan=4, padx=20, pady=(8, 16), sticky="e")
        self.back = tk.Button(nav, text="< Back", font=f["normal"], width=8, command=lambda: self._select(self.index - 1))
        self.next = tk.Button(nav, text="Next >", font=f["normal"], width=8, command=self._on_next)
        self.cancel = tk.Button(nav, text="Cancel", font=f["normal"], width=8, command=w.destroy)
        for b in (self.back, self.next, self.cancel):
            b.pack(side="left", padx=(8, 0))

        self._update_ffmpeg_page()
        self._select(0)
        # Modal: the main window cannot be clicked while setup is open. wait_visibility first,
        # because grab_set on a window that is not yet mapped fails on X11.
        w.wait_visibility()
        w.grab_set()
        w.focus_set()
        self.root.wait_window(w)
        _install_error_handler(self.root, lambda: self.root)
        return self.result

    # --- page 1: ffmpeg ------------------------------------------------------------------------
    def _build_ffmpeg_page(self, p):
        f = self.fonts
        self.ffmpeg_label = tk.Label(p, font=f["normal"], justify="left", anchor="w", wraplength=540)
        self.ffmpeg_label.pack(fill="x")
        # The install command is shown in a read-only Entry, not a Label, so it can be selected
        # and pasted into a terminal instead of retyped.
        self.ffmpeg_hint = tk.Entry(p, font=f["normal"], relief="flat", readonlybackground="#F0F0F0")
        self.ffmpeg_buttons = tk.Frame(p)
        tk.Button(self.ffmpeg_buttons, text="Check again", font=f["normal"],
                  command=self._recheck_ffmpeg).pack(side="left")
        tk.Button(self.ffmpeg_buttons, text="Choose ffmpeg program...", font=f["normal"],
                  command=self._browse_ffmpeg).pack(side="left", padx=(10, 0))
        self.ffmpeg_version_label = tk.Label(p, font=f["normal"], fg=WARN_COLOR, justify="left", anchor="w", wraplength=540)

    def _update_ffmpeg_page(self):
        """Shows "ffmpeg found" in green, or the install command plus Check again / Choose buttons."""
        have = bool(self.ffmpeg_path)
        self.ffmpeg_hint.pack_forget()
        self.ffmpeg_buttons.pack_forget()
        self.ffmpeg_version_label.pack_forget()
        if have:
            self.ffmpeg_label.config(text="ffmpeg found:\n{}".format(self.ffmpeg_path), fg=OK_COLOR)
            version = ffmpeg_tools.get_ffmpeg_version(self.ffmpeg_path)
            if ffmpeg_tools.is_version_too_old(version):
                self.ffmpeg_version_label.config(text="This ffmpeg is version {}.{}, which is too old. Install ffmpeg {}.{} or newer."
                                                 .format(version[0], version[1], *ffmpeg_tools.MIN_VERSION))
                self.ffmpeg_version_label.pack(fill="x", pady=(10, 0))
        else:
            self.ffmpeg_label.config(fg="black", text="PulpitCam needs a free video tool called ffmpeg. It is not on this PC yet.\n\n"
                                     "Open a terminal and run this command (it asks for your password), then click Check again:")
            self.ffmpeg_hint.config(state="normal")
            self.ffmpeg_hint.delete(0, "end")
            self.ffmpeg_hint.insert(0, ffmpeg_tools.install_hint())
            self.ffmpeg_hint.config(state="readonly")
            self.ffmpeg_hint.pack(fill="x", pady=(10, 10))
            self.ffmpeg_buttons.pack(anchor="w")
        if self.index == 0 and hasattr(self, "next"):
            self.next.config(state="normal" if have else "disabled")

    def _recheck_ffmpeg(self):
        self.ffmpeg_path = ffmpeg_tools.find_ffmpeg(self.app_dir, self.settings.get("FfmpegPath", ""))
        self.user_ffmpeg = False
        self._update_ffmpeg_page()

    def _browse_ffmpeg(self):
        path = filedialog.askopenfilename(parent=self.win, title="Choose the ffmpeg program")
        if path:
            if not os.access(path, os.X_OK):
                messagebox.showwarning("PulpitCam", "That file is not a program PulpitCam can run.", parent=self.win)
                return
            self.ffmpeg_path = path
            self.user_ffmpeg = True
            self._update_ffmpeg_page()

    # --- page 2: camera --------------------------------------------------------------------------
    def _build_camera_page(self, p):
        f = self.fonts
        s = self.settings
        tk.Label(p, text="Camera address (the IP shown in the NearStream app):", font=f["normal"]).grid(row=0, column=0, columnspan=2, sticky="w")
        self.host_box = tk.Entry(p, font=f["normal"], width=26)
        self.host_box.insert(0, s.get("CameraHost", ""))
        self.host_box.grid(row=1, column=0, columnspan=2, sticky="w", pady=(2, 10))
        tk.Label(p, text="Camera login (leave empty if the camera has none):", font=f["normal"]).grid(row=2, column=0, columnspan=2, sticky="w")
        self.user_box = tk.Entry(p, font=f["normal"], width=20)
        self.user_box.insert(0, s.get("Username", ""))
        self.user_box.grid(row=3, column=0, sticky="w", pady=(2, 0))
        # The password box is masked. Left empty it keeps the saved password (shown as a hint).
        self.pass_box = tk.Entry(p, font=f["normal"], width=20, show="*")
        self.pass_box.grid(row=3, column=1, sticky="w", padx=(10, 0), pady=(2, 0))
        hint = "(a password is saved; leave empty to keep it)" if secrets_store.has_password() else "(user name, password)"
        tk.Label(p, text=hint, font=f["normal"], fg="#555555").grid(row=4, column=0, columnspan=2, sticky="w")
        buttons = tk.Frame(p)
        buttons.grid(row=5, column=0, columnspan=2, sticky="w", pady=(10, 6))
        self.check_button = tk.Button(buttons, text="Check camera", font=f["normal"], command=self._check_camera)
        self.check_button.pack(side="left")
        # Advanced settings (stream port and path) stay hidden: the VM33 defaults are right for the
        # camera PulpitCam is tested with. Other RTSP cameras may need different values.
        tk.Button(buttons, text="Advanced settings...", font=f["normal"],
                  command=lambda: self._show_advanced(not self.advanced.winfo_ismapped())).pack(side="left", padx=(10, 0))
        self.advanced = tk.Frame(p)
        self.advanced.grid(row=6, column=0, columnspan=2, sticky="w")
        tk.Label(self.advanced, text="Port:", font=f["normal"]).grid(row=0, column=0, sticky="w")
        self.port_box = tk.Entry(self.advanced, font=f["normal"], width=7)
        self.port_box.insert(0, str(s.get("CameraPort", 554)))
        self.port_box.grid(row=0, column=1, sticky="w")
        tk.Label(self.advanced, text="Path:", font=f["normal"]).grid(row=0, column=2, sticky="w", padx=(14, 0))
        self.path_box = tk.Entry(self.advanced, font=f["normal"], width=24)
        self.path_box.insert(0, s.get("CameraPath", ""))
        self.path_box.grid(row=0, column=3, sticky="w")
        tk.Label(self.advanced, text="The VM33 uses port 554 and path /live/mainstream. Other cameras: see the camera "
                 "manual for its RTSP address.", font=f["normal"], wraplength=540, justify="left").grid(row=1, column=0, columnspan=4, sticky="w")
        self.advanced.grid_remove()
        self.check_result = tk.Label(p, font=f["normal"], justify="left", anchor="w", wraplength=540)
        self.check_result.grid(row=7, column=0, columnspan=2, sticky="w", pady=(6, 0))

    def _show_advanced(self, show):
        if show:
            self.advanced.grid()
        else:
            self.advanced.grid_remove()

    def _apply_advanced(self):
        """Copies the port/path boxes into the wizard's settings; False (and says why) if the port is invalid."""
        adv = ui_logic.read_advanced_camera_boxes(self.port_box.get(), self.path_box.get())
        if not adv.ok:
            self._show_advanced(True)
            self.check_result.config(text=adv.message, fg=WARN_COLOR)
            return False
        self.settings["CameraPort"] = adv.port
        self.settings["CameraPath"] = adv.path
        self.path_box.delete(0, "end")
        self.path_box.insert(0, adv.path)
        return True

    def _apply_camera_boxes(self):
        """Copies host, login and the Advanced boxes into the wizard's (unsaved) settings."""
        typed = settings_mod.to_camera_host(self.host_box.get())
        if typed:
            self.settings["CameraHost"] = typed
        self.settings["Username"] = self.user_box.get().strip()
        if self.pass_box.get():
            self.new_password = self.pass_box.get()
        return self._apply_advanced()

    def _password_for_check(self):
        if not self.settings.get("Username"):
            return ""
        return self.new_password if self.new_password is not None else secrets_store.load_password()

    def _check_camera(self):
        if not settings_mod.to_camera_host(self.host_box.get()):
            self.check_result.config(text="Please type the camera address first.", fg="black")
            return
        if not self._apply_camera_boxes():
            return
        if not self.ffmpeg_path:
            self.check_result.config(text="ffmpeg is needed first (step 1).", fg=WARN_COLOR)
            return
        self.check_ok = False
        self.checking = True
        self.check_button.config(state="disabled")
        self.next.config(state="disabled")
        self.check_result.config(text="Checking... (this can take up to 40 seconds)", fg="black")
        self.win.config(cursor="watch")
        check_camera_async(self.root, dict(self.settings), self._password_for_check(), self.ffmpeg_path, self._check_done)

    def _check_done(self, r):
        self.checking = False
        try:
            self.win.config(cursor="")
            self.check_button.config(state="normal")
            if self.index == 1:
                self.next.config(state="normal")
        except tk.TclError:
            return  # the wizard was closed while the check ran
        self.check_ok = r.ok
        if r.ok:
            self.check_result.config(text="Camera is working.\n" + camera.format_stream_info(r), fg=OK_COLOR)
        else:
            self.check_result.config(text=r.message, fg=WARN_COLOR)

    # --- page 3: save location --------------------------------------------------------------------
    def _build_save_page(self, p):
        """One choice per cloud folder found, plus "This PC only" and "Choose a folder...".

        Recordings always go into a "Sermons" subfolder so they never mix with the church's
        other files.
        """
        f = self.fonts
        tk.Label(p, text="Where should recordings be saved?", font=f["normal"]).pack(anchor="w", pady=(0, 6))
        self.save_choice = tk.StringVar(value="")
        videos = paths.videos_dir()
        found = cloud_folders.get_cloud_folders()
        choices = ["{}  ({})".format(name, path) for name, path in found]
        bases = [path for _, path in found]
        choices.append("This PC only  ({})".format(os.path.join(videos, "PulpitCam")))
        bases.append(os.path.join(videos, "PulpitCam"))
        for text, base in zip(choices, bases):
            tk.Radiobutton(p, text=text, value=base, variable=self.save_choice, font=f["normal"], anchor="w",
                           wraplength=530, justify="left", command=self._on_save_choice).pack(fill="x")
        # The empty value means "ask with a folder dialog".
        tk.Radiobutton(p, text="Choose a folder...", value="*choose*", variable=self.save_choice, font=f["normal"],
                       anchor="w", command=self._on_save_choice).pack(fill="x")
        self.save_note = tk.Label(p, font=f["normal"], justify="left", anchor="w", wraplength=540)
        self.save_note.pack(fill="x", pady=(12, 0))
        if self.save_path:
            self.save_note.config(text="Recordings are currently saved in:\n{}\n\nChoose another location above to change it."
                                  .format(self.save_path))

    def _on_save_choice(self):
        base = self.save_choice.get()
        if base == "*choose*":
            base = filedialog.askdirectory(parent=self.win, title="Choose where recordings should be saved", mustexist=True)
            if not base:
                self.save_choice.set("")   # cancelled: undo the selection rather than leave it half-chosen
                return
        self.save_path = os.path.join(base, "Sermons")
        self.save_note.config(text="Recordings will be saved in:\n{}".format(self.save_path))
        self.next.config(state="normal")

    # --- page 4: splitting --------------------------------------------------------------------------
    def _build_split_page(self, p):
        """Splitting keeps each file a manageable size to upload and edit, and limits the damage if
        one file is ever damaged. 30 minutes is the default; the saved choice is pre-selected."""
        f = self.fonts
        tk.Label(p, text="Split long recordings into smaller files?", font=f["normal"]).pack(anchor="w", pady=(0, 6))
        current = int(self.settings.get("SplitMinutes") or 0)
        options = (("Do not split", 0), ("Every 15 minutes", 15), ("Every 30 minutes (recommended)", 30), ("Every 60 minutes", 60))
        self.split_choice = tk.IntVar(value=current if current in [o[1] for o in options] else 30)
        for text, minutes in options:
            tk.Radiobutton(p, text=text, value=minutes, variable=self.split_choice, font=f["normal"], anchor="w").pack(fill="x")

    # --- navigation -----------------------------------------------------------------------------------
    def _select(self, index):
        """Shows page `index` and sets Back/Next for it (ffmpeg and a save folder are required)."""
        self.index = index
        self.pages[index].tkraise()
        self.title.config(text="Step {} of 5: {}".format(index + 1, self.NAMES[index]))
        self.back.config(state="normal" if index > 0 else "disabled")
        self.next.config(text="Finish" if index == 4 else "Next >", state="normal")
        if index == 0 and not self.ffmpeg_path:
            self.next.config(state="disabled")
        if index == 1 and self.checking:
            self.next.config(state="disabled")
        if index == 2 and not self.save_path:
            self.next.config(state="disabled")
        if index == 4:
            self.summary.config(text=ui_logic.wizard_summary(self.settings, self.save_path))

    def _on_next(self):
        if self.index == 1:
            if not self.check_ok:
                if not messagebox.askyesno("PulpitCam", "The camera has not been checked successfully. Continue anyway?",
                                           parent=self.win):
                    return
            if not self._apply_camera_boxes():
                return   # keep the person on this page until the port is valid
        if self.index == 3:
            self.settings["SplitMinutes"] = int(self.split_choice.get())
        if self.index == 4:
            if self._finish():
                self.result = True
                self.win.destroy()
            return
        self._select(self.index + 1)

    def _finish(self):
        """Saves the wizard's choices; True on success.

        Creates the Sermons folder now so a problem (read-only drive, unmounted network share) is
        found during setup by the tech person, not on Sunday by a volunteer.
        """
        try:
            os.makedirs(self.save_path, exist_ok=True)
        except OSError as e:
            messagebox.showwarning("PulpitCam", "Could not create the save folder:\n{}\n\n{}\n\nGo back and choose another location."
                                   .format(self.save_path, e), parent=self.win)
            return False
        self.settings["SaveFolder"] = self.save_path
        self.settings["SetupDone"] = True
        self.settings["FfmpegPath"] = self.ffmpeg_path if self.user_ffmpeg else ""
        # The password lives in its own owner-only file (secrets_store.py), never in settings.json.
        if not self.settings.get("Username"):
            secrets_store.clear_password()
        elif self.new_password is not None:
            secrets_store.save_password(self.new_password)
        settings_mod.save_settings(self.settings_path, self.settings)
        write_log("Setup finished.")
        return True


# ------------------------------------------------------------------------------------------
# Entry point used by ../pulpitcam.py
# ------------------------------------------------------------------------------------------
def run(app_dir):
    """Creates the Tk root, runs first-time setup if needed, then shows the main window.

    The root window starts hidden (withdraw) so that at first run the volunteer sees only the
    wizard, not an empty main window behind it. Returns the process exit code.
    """
    root = tk.Tk()
    root.withdraw()
    root.option_add("*Dialog.msg.wrapLength", "30c")   # wider message boxes; long paths otherwise wrap badly
    _install_error_handler(root, lambda: root)
    current = settings_mod.get_settings(paths.settings_path())
    if not current.get("SetupDone"):
        if not SetupWizard(root, app_dir, _fonts(root)).show():
            write_log("Setup was cancelled.")
            root.destroy()
            return 0
    window = MainWindow(root, app_dir)
    window.start()
    root.mainloop()
    write_log("PulpitCam closed normally. Log: {}".format(get_log_file()))
    return 0
