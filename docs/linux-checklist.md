# Linux checklist

The automatic tests (`python3 -m unittest discover -s linux/tests`) cover the recorder, the
camera check, file moving, settings and the window's decisions, against a synthetic video. They
cannot exercise a real camera, the desktop launcher, keep-awake, real sync clients or the look
of the window on your desktop. Run this list **once on the real Linux PC with a VM33 camera**
before relying on PulpitCam, and again after changing `gui.py`, `system.py`, `settings.py`,
`secrets_store.py` or `cloud_folders.py`.

Start PulpitCam from the desktop icon for everything below (that is how volunteers will start
it). Tick each line; note what you saw if it fails. Logs: `~/.local/share/pulpitcam/logs`.

## Install and launch
- [ ] `linux/install.sh` reports no missing packages, and the PulpitCam icon appears in the
      applications menu and on the desktop. Double-clicking the desktop icon starts it (after
      "Allow Launching" once on GNOME/Ubuntu).
- [ ] Double-clicking the icon a second time says PulpitCam is already open.
- [ ] With ffmpeg uninstalled (or renamed), wizard step 1 shows the right install command for
      this distribution; after installing, **Check again** finds it.

## Setup
- [ ] Wrong camera IP: **Check camera** fails with a readable message, and the window stays
      responsive while it waits. On the main window the address box appears, and correcting it
      then clicking the same big button works.
- [ ] A camera password containing `@ : / # %` still connects. `~/.config/pulpitcam/camera-password`
      has permissions `-rw-------` (`ls -l`), and `settings.json` does not contain the password.
- [ ] Every sync client installed on this PC appears in step 3. **Choose a folder...** works,
      and cancelling it leaves nothing selected. A folder name with spaces and accents works.
- [ ] Finish creates the `Sermons` folder; reopening Setup keeps every setting, including the
      save folder.
- [ ] **Advanced settings...** shows port 554 and path /live/mainstream; a port of `abc` is
      refused with a message; a path typed without a leading `/` gets one.

## Recording
- [ ] Check camera shows a picture of the right scene and "with sound".
- [ ] Start, wait 2 minutes, Stop: "Stop recording?" is asked; the file appears in the save
      folder, plays in VLC/Videos **with sound**, and the sync client uploads it.
- [ ] With splitting at 15 minutes, a 35-minute test gives three parts, and parts 1 and 2 reach
      the save folder **while** recording continues.
- [ ] Turn the camera off for 10 seconds, then on: status shows "Connection lost - trying to
      reconnect", then "Recording" again, and a new part number continues.
- [ ] Turn the camera off for 45 seconds: the red **CAMERA LOST - NOT RECORDING** banner shows,
      a sound plays, and the big button does not move. Stop still works.
- [ ] While recording, `systemd-inhibit --list` shows PulpitCam blocking sleep; after Stop it is
      gone. If this is a laptop: closing the lid while recording does not suspend it (if the
      list shows only `sleep:idle`, the lid is not covered on this system: leave the lid open).
- [ ] Closing the window while recording asks first, then stops cleanly (the last file plays).
- [ ] Logging out while recording keeps the recording (it is in the save folder, or offered for
      moving at the next start).
- [ ] Unplug the network to the save folder (or sign the sync client out) before Start: a warning
      says files are kept on this PC; after Stop and reconnecting, the next start offers to move
      them.
- [ ] Open recordings folder opens the save folder in the file manager.
