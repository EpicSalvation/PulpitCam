"""PulpitCam for Linux -- one-click sermon recording from an RTSP camera.

WHY THIS PACKAGE EXISTS: the original PulpitCam (the .ps1/.psm1 files at the top of the
repository) is built on Windows Forms and Windows-only APIs (DPAPI, SetThreadExecutionState,
named mutexes). None of those exist on Linux, and PowerShell on Linux has no window toolkit
at all. Rather than bolt Linux branches onto every Windows module, this is a parallel
implementation in Python 3 + Tkinter, which ship with (or are one package away on) every
mainstream Linux distribution.

HOW IT MAPS TO THE WINDOWS VERSION: each module here mirrors one .psm1 in ../../src, with the
same responsibilities, the same behaviour and, wherever possible, the same function names in
snake_case. If you fix a bug in one version, look for the same spot in the other:

    src/Logging.psm1       ->  applog.py
    src/Settings.psm1      ->  settings.py  (+ secrets_store.py for the camera password)
    src/Windows.psm1       ->  system.py    (keep-awake, single instance, sound, disk space)
    src/Proc.psm1          ->  proc.py
    src/Ffmpeg.psm1        ->  ffmpeg_tools.py
    src/Camera.psm1        ->  camera.py
    src/Mover.psm1         ->  mover.py
    src/Recorder.psm1      ->  recorder.py
    src/CloudFolders.psm1  ->  cloud_folders.py
    src/Gui.psm1           ->  ui_logic.py (pure, testable decisions) + gui.py (Tk widgets)

DESIGN RULE carried over unchanged: everything that matters is decided in a module with no
window code, so it can be unit-tested; gui.py only draws widgets and calls those modules.

Compatibility target: Python 3.8+ (Ubuntu 20.04 / Debian 11 era), standard library only.
"""

# Shown in the log at startup, so a log file says which build produced it.
__version__ = "1.0.0-linux"
