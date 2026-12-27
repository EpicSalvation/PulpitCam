"""ui_logic.py -- the window's decisions, kept free of any widget code so they can be unit-tested.

WHY A SEPARATE FILE: Tkinter needs a display to even import cleanly on some systems, and
widget code is hard to test. Everything the window DECIDES (what the big button says and does,
what the status line reads, whether the typed port is valid, what the wizard summary says)
lives here as plain functions; gui.py only copies the answers onto widgets. This mirrors the
Windows version, where Get-ButtonState is the one tested piece of Gui.psm1.
"""

from collections import namedtuple

from . import settings as settings_mod
from .recorder import ACTIVE_STATES, CAMERA_LOST, RECONNECTING, RECORDING, STOPPED, STOPPING

ButtonState = namedtuple("ButtonState", "text color action enabled")
AdvancedResult = namedtuple("AdvancedResult", "ok port path message")

# Colours are the Windows version's, so both look the same to a church with both kinds of PC.
BLUE, GREEN, RED, ORANGE, GREY = "#1565C0", "#2E7D32", "#C62828", "#EF6C00", "#757575"


def get_button_state(ffmpeg_present, setup_done, camera_checked, recorder_state):
    """Decides the big button's text, colour, action and enabled state from the app's state.

    The volunteer's whole job is this one button changing: blue "Check camera", then green
    "Start recording", then red "Stop recording", then back to blue. Order matters: "recording
    in progress" is tested FIRST so that nothing (a missing setting, say) can ever turn the Stop
    button into something else while a sermon is being recorded.
    """
    rec = str(recorder_state or "")
    if rec in ACTIVE_STATES:
        return ButtonState("Stop recording", RED, "Stop", True)
    if rec == STOPPING:
        return ButtonState("Stopping...", GREY, "Busy", False)
    if not ffmpeg_present:
        return ButtonState("Set up ffmpeg", ORANGE, "Setup", True)
    if not setup_done:
        return ButtonState("Finish setup", ORANGE, "Setup", True)
    # "Stopped" deliberately ignores an old successful check: the camera may have been switched
    # off since, so the next recording starts with a fresh check.
    if camera_checked and rec != STOPPED:
        return ButtonState("Start recording", GREEN, "Start", True)
    return ButtonState("Check camera", BLUE, "Check", True)


def read_advanced_camera_boxes(port_text, path_text):
    """Checks the Advanced "Port" and "Path" boxes and returns the cleaned-up values.

    Shared by the main window and the setup wizard so both treat these boxes the same way.
    ok=False comes with a plain-language message when the port is not a number 1-65535.
    """
    port = settings_mod.to_camera_port(port_text)
    if not port:
        return AdvancedResult(False, 0, "", "The port must be a number from 1 to 65535 (most cameras use 554). "
                                            "Check the Advanced settings.")
    return AdvancedResult(True, port, settings_mod.to_camera_path(path_text), "")


def format_elapsed(seconds):
    """'Elapsed: HH:MM:SS' -- hours keep counting past 24 rather than wrapping to a day count."""
    s = int(max(0, seconds))
    return "Elapsed: {:02d}:{:02d}:{:02d}".format(s // 3600, (s // 60) % 60, s % 60)


def recording_status_line(state):
    """The sentence under the big button while a recording session is active."""
    if state == RECORDING:
        return "Recording."
    if state == RECONNECTING:
        return "Connection lost - trying to reconnect. Still saving what was recorded."
    if state == CAMERA_LOST:
        return "The camera cannot be reached. NOT recording. Check that it is switched on."
    return ""


def wizard_summary(settings, save_path):
    """The plain-language summary shown on the last setup step."""
    minutes = int(settings.get("SplitMinutes") or 0)
    split = "one file for the whole recording" if minutes == 0 else "a new file every {} minutes".format(minutes)
    return ("Camera address: {} (port {}, {})\n"
            "Save to: {}\n"
            "Splitting: {}\n\n"
            "Click Finish to save these choices.").format(
        settings.get("CameraHost", ""), settings.get("CameraPort", ""), settings.get("CameraPath", ""), save_path, split)
