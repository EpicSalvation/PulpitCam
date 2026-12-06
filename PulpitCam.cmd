@echo off
rem PulpitCam.cmd -- double-click this (or a shortcut to it) to start PulpitCam.
rem
rem WHY A .cmd FILE: Windows will not run a .ps1 by double-click (it opens it in Notepad), and a
rem volunteer should never have to open a terminal. This one-line launcher is the front door.
rem
rem What each flag is for:
rem   -NoProfile                 ignore the user's personal PowerShell startup script, so
rem                              nothing unexpected runs and startup is faster
rem   -ExecutionPolicy Bypass    Windows normally blocks unsigned scripts; this lets THIS run
rem                              of THIS script start, without changing the PC's policy
rem   -WindowStyle Hidden        hide the black console window; only PulpitCam's own window shows
rem   -STA                       Windows Forms windows require a single-threaded apartment
rem   -File "%~dp0PulpitCam.ps1" run the script that sits next to this file (%~dp0 = this folder),
rem                              so it works wherever the folder was copied to
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "%~dp0PulpitCam.ps1"
