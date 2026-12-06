# 0.9.4 iPhone gameplay test preparation
The 0.9.3 public preflight passed. It did not build the private game.
Build the authorized private 0.9.4 target on a trusted Mac using the
private build guide, with matching local generated sources and original
2011 PC inputs. Sign it locally through Xcode. Import the original
installation into Documents/SkyrimImport using Files. No game-derived
binary or input record may be uploaded to public CI.

On a physical iPhone, test main menu, starting a game and loading a
world, movement and camera, interaction, sound, save and reload,
background and resume, and a ten-minute session without unexpected exit.
Stop if the device reports a thermal warning or the app becomes unstable.
Record the actual iPhone model, iOS version, build version and profile.
Do not mark untested items as successful.

The local Documents/SkyrimPort/gameplay-events.tsv records startup phases,
device creation, first successful Present call, totals, lifecycle events
and normal runtime return. It is overwritten per session and contains
no original game files. Copy it locally before relaunching. Collect
startup-result.txt, startup.log and d3d9.log if available. A successful
Present is not proof of visible frames or gameplay; inspect the screen.
The startup fixture never enables private telemetry and cannot start
a real game.

Copy ios/tests/device-checklist.json to a local working directory and
set fields to true only after actual observation. Run:
```sh
python3 ios/tools/gameplay_report.py /local/gameplay-events.tsv --checklist /local/device-checklist.json
```
Review-ready is an evidence checklist, not automatic certification.
CI tests the telemetry implementation with synthetic events and compiles
the existing fail-closed startup fixture with device SDK. It does not
run a real game or install an app on an iPhone. The next release is
blocked until real private build and gameplay evidence exist.
