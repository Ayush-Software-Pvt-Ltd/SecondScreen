# SecondScreen

SecondScreen turns another Mac or an Android tablet into an extra display for your main Mac.

- **Intel MacBook as a second screen**, over Wi-Fi or a Thunderbolt (USB-C) cable.
  Both connections can be up at the same time; video moves to the cable when it is plugged in and falls back to Wi-Fi when it is unplugged, without your windows jumping around.
- **Android tablet as a second screen** over a USB-C cable (which also charges it) or the same Wi-Fi network.
  With both, the picture uses the cable and moves to Wi-Fi when you unplug it, and back when you plug it in again.
- Both at once, as two extra displays.

The main Mac gets a real virtual display: it appears in System Settings > Displays, you arrange it like a monitor, and macOS remembers its position and resolution.
The picture is encoded with the hardware HEVC encoder at the receiving panel's native resolution, so text is shown pixel for pixel.

## What you need

| Device | Requirement |
| --- | --- |
| Main Mac | macOS 14 Sonoma or later (developed on an M3 Max with macOS 26) |
| Intel MacBook | macOS 14 Sonoma or later; Wi-Fi, or a Thunderbolt 3/4 cable for the cable connection |
| Android tablet | Android 10 or later with a hardware HEVC or H.264 decoder (developed on a HONOR MagicPad 2, Android 16) |

About cables:

- **Mac to Mac:** the cable connection runs over Thunderbolt Bridge networking, which needs a Thunderbolt-capable cable.
  The white charging cable that comes with a MacBook is USB 2.0 only and does not work for this.
- **Mac to tablet:** any USB-C data cable works.
  A Mac's USB-C port supplies at most 15 W (5 V, 3 A) to a connected device; that limit is in the port hardware, so no app can raise it.
  For 20 W or more, use a powered USB-C hub whose downstream data port delivers at least 20 W.

## Install

### Main Mac

1. Unzip `SecondScreen-<version>.zip` and move **SecondScreen.app** to **Applications**.
2. Open it and choose **Share this Mac's screen**.
3. When asked, allow **Screen Recording** (System Settings > Privacy & Security > Screen & System Audio Recording) and **Local Network**.
   SecondScreen only captures its own virtual display; nothing is recorded or stored.

SecondScreen lives in the menu bar.
It starts at login, so the second screen reconnects by itself.

### Intel MacBook

1. Copy the same `SecondScreen-<version>.zip` to the Intel Mac (AirDrop works), unzip it, and move **SecondScreen.app** to **Applications**.
2. The app is signed with a local certificate rather than an Apple Developer ID, so macOS blocks the first launch.
   - On **Sequoia or later**, open it once, then go to System Settings > Privacy & Security and click **Open Anyway**.
   - On **Sonoma**, right-click the app, choose **Open**, then **Open** again.
   - Alternatively, run `xattr -dr com.apple.quarantine /Applications/SecondScreen.app` in Terminal.
3. Choose **Be a second screen** and allow **Local Network** access.
4. Click **Pair** next to your main Mac.
   Both Macs show the same six-digit code; confirm it on both.
   You only pair once.

From then on the Intel Mac connects automatically and switches to full screen when it receives the picture.
Move the mouse on the Intel Mac to show the status bar with a **Disconnect** button.

### Android tablet

1. Copy `SecondScreen-Android-<version>.apk` to the tablet and open it to install (allow installing from that source if Android asks).
   With USB debugging enabled you can also run `adb install SecondScreen-Android-<version>.apk`.
2. Connect the tablet to the main Mac with a USB-C cable.
3. On the Mac, click **Use as Second Screen** the first time this tablet is connected.
4. On the tablet, allow SecondScreen to use the USB accessory if Android asks.

The app opens by itself whenever the cable is connected and the Mac shares its screen.
After the first USB connection the tablet also works over Wi-Fi without any pairing: open SecondScreen on the tablet while it is on the same Wi-Fi network as the Mac.
A tablet that was never connected by cable lists the Macs on its Wi-Fi; tap **Pair** and confirm the six-digit code on both screens.
Rotate the tablet and the virtual display switches between landscape and portrait.
Tap the screen to show the status bar with a **Disconnect** button.
USB debugging is not needed.

## Daily use

- **Arrange the screens:** System Settings > Displays > Arrange.
- **Change the resolution:** pick the virtual display in System Settings > Displays.
  The default maps one virtual pixel to one pixel of the receiving panel; the larger and smaller options trade sharpness for space, like on a built-in display.
- **Quality:** the menu bar popover offers Balanced (default), Sharpest and Fastest.
- **Pixel-perfect mode** (Intel Mac, on by default): while showing the main Mac, the Intel Mac switches its own display to its native resolution so the picture is not rescaled; your resolution comes back when you disconnect.
- **Forget a device:** Settings > Paired Macs or Tablets.

## Troubleshooting

| Symptom | What to do |
| --- | --- |
| The Intel Mac does not find the main Mac | Both Macs need Local Network permission (System Settings > Privacy & Security > Local Network) and the same Wi-Fi network, or a Thunderbolt cable. |
| The cable is plugged in but the badge still says Wi-Fi | Check that the cable is Thunderbolt-capable and that **Thunderbolt Bridge** is active in System Settings > Network on both Macs. |
| The main Mac says Screen Recording is needed | Turn on SecondScreen in System Settings > Privacy & Security > Screen & System Audio Recording, then choose Quit & Reopen. |
| "remembers this Mac, but this Mac does not remember it" | On the main Mac, forget the display in SecondScreen Settings, then pair again. |
| The tablet shows "Waiting for your Mac" | Check that the main Mac shares its screen (menu bar switch) and approved the tablet (Settings > Allowed on USB). For Wi-Fi, both need the same network. Unplug and replug the cable. |
| The tablet stutters on Wi-Fi | Use 5 GHz Wi-Fi close to the router, or plug in the cable; the picture moves to USB automatically. |
| The tablet's file transfer mode disappeared | While it is a second screen, the tablet runs in USB accessory mode. Unplug the cable to get normal USB modes back. |

Logs:

- Mac: Settings > Show Log File (`~/Library/Logs/SecondScreen/SecondScreen.log`).
- Android: `adb shell run-as app.secondscreen.android cat files/secondscreen.log` (debug builds).

## How it works

```
Main Mac                                                    Receiver
virtual display ─▶ ScreenCaptureKit ─▶ HEVC encoder ─┐
(CGVirtualDisplay)   (native panel size, 60 fps)     │  Noise-encrypted TCP (Wi-Fi / Thunderbolt Bridge)
                                                     ├──────────────────────────────▶ Intel Mac: VideoToolbox ─▶ Metal
                                                     │  Android Open Accessory (USB)
                                                     └──────────────────────────────▶ Tablet: MediaCodec ─▶ OpenGL
```

- **Virtual display:** the private CoreGraphics `CGVirtualDisplay` API, resolved at runtime so a missing class can never stop the app from launching.
  Modes are generated from the receiving panel (native Retina size first), and the display survives brief disconnects for 10 to 20 seconds.
- **Video:** ScreenCaptureKit captures only when something changes, scaled to the receiver's native pixels, as 4:2:0 full-range BT.709.
  VideoToolbox encodes HEVC in real-time mode with keyframes only on request; after the screen settles, the last frame is encoded twice more to sharpen static text.
  A window of at most 2 to 4 unacknowledged frames bounds latency, and the bitrate adapts when the path gets congested.
- **Mac to Mac:** Bonjour discovery, one TCP connection per physical path, encrypted with the Noise protocol (`Noise_XX_25519_AESGCM_SHA256`, verified against the official test vectors).
  Pairing is a six-digit numeric comparison with a commitment, so an attacker in the middle cannot make the codes match.
  Keys are stored as owner-only files in `~/Library/Application Support/SecondScreen`.
- **Mac to tablet:** over USB the Mac switches the tablet into Android Open Accessory mode over IOKit and streams over the bulk endpoints; over Wi-Fi the tablet finds the Mac with DNS-SD and uses the same Noise channel as a Mac (a Kotlin implementation checked against the same test vectors).
  Keys are exchanged over the cable on first use, so Wi-Fi needs no pairing code; the tablet holds a low-latency Wi-Fi lock while it shows the picture.
  The tablet renders through OpenGL with exact texel addressing, so fine detail stays pixel-exact even when the compositor rotates the picture.

The wire protocol is documented in [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Building from source

Requirements: Xcode 16 or later (Swift 6), and for Android the Android SDK (platform 37) and JDK 21.

```sh
make test        # Swift tests + Android unit tests
make mac         # dist/SecondScreen.app and dist/SecondScreen-<version>.zip (universal: Apple silicon + Intel)
make android     # dist/SecondScreen-Android-<version>.apk
make mac-debug   # dist/debug/SecondScreen.app with development flags
```

Signing keys live outside the repository in `~/.secondscreen-signing`:

- `build.keychain-db` holds the self-signed **SecondScreen Local Signing** code-signing identity.
  A stable signature lets macOS keep the Screen Recording permission across updates.
  The build keychain is on your keychain search list so `codesign` can find it; `original-search-list.txt` records the list from before.
- `android-release.jks` is the Android release key, created on the first release build.
  Keep it: Android only installs updates signed with the same key.

### Development flags (debug builds)

| Flag | Effect |
| --- | --- |
| `--profile <name>` | Separate identity, settings and logs, for running several instances on one Mac |
| `--role host` / `--role display` | Skip the role picker |
| `--windowed` | Receiver shows the stream in a window instead of full screen |
| `--connect 127.0.0.1:<port>` | Receiver connects directly, skipping Bonjour |
| `--port <port>` | Host listens on a fixed port |
| `--local-tcp` | Host accepts the Android app over loopback (emulator `10.0.2.2:47800`, or `adb reverse tcp:47800 tcp:47800`) |
| `--test-pattern` | Host shows a test pattern on each virtual display |
| `--dump-frames <dir>` | Receiver writes the shown frame and its statistics every second |
| `--auto-accept` | Accept pairing and approvals automatically (debug builds only) |
| `--verbose` | Per-second pipeline statistics in the log |
| `--preview popover/settings/roles/permission` | Open a window for UI review |

An end-to-end test on one Mac:

```sh
make mac-debug
open -n dist/debug/SecondScreen.app --args --profile host --role host --test-pattern --auto-accept --verbose --port 47801
open -n dist/debug/SecondScreen.app --args --profile display --role display --windowed --auto-accept --verbose --connect 127.0.0.1:47801
```

The Android app connects to the emulator's host loopback with:

```sh
adb shell am start -n app.secondscreen.android/.MainActivity --es tcp_host 10.0.2.2 --ei tcp_port 47800
```
