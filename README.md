# SecondScreen

SecondScreen turns another Mac or an Android phone or tablet into an extra display for your main Mac.
It is free and open source (MIT license). Website and downloads: **[ayushsoftware.com/second-screen](https://ayushsoftware.com/second-screen/)**.

| Second screen | Over a cable | Over Wi-Fi |
| --- | --- | --- |
| Another Mac (Intel or Apple silicon) | Thunderbolt USB-C cable | Same Wi-Fi network |
| Android phone or tablet | Any USB-C data cable (also charges it) | Same Wi-Fi network |

You can use the cable and Wi-Fi at the same time.
The picture then uses the cable, switches to Wi-Fi the moment you unplug it, and moves back when you plug it in again.
Your windows stay where they are.
A Mac and a tablet can also be second screens at the same time.

The main Mac gets a real extra display: it appears in **System Settings > Displays**, you arrange it like any monitor, and macOS remembers where it is.
The picture is encoded in hardware at the second screen's native resolution, so text stays sharp.
You can also move the main Mac's sound to the second screen, or keep it on the Mac.

**Contents**

- [Words used in this guide](#words-used-in-this-guide)
- [What you need](#what-you-need)
- [Install on the main Mac](#install-on-the-main-mac)
- [Mac to Mac over Wi-Fi](#mac-to-mac-over-wi-fi)
- [Mac to Mac over a cable](#mac-to-mac-over-a-cable)
- [Mac to Android over USB](#mac-to-android-over-usb)
- [Mac to Android over Wi-Fi](#mac-to-android-over-wi-fi)
- [Switching between cable and Wi-Fi](#switching-between-cable-and-wi-fi)
- [Playing sound on the second screen](#playing-sound-on-the-second-screen)
- [Everyday use](#everyday-use)
- [Troubleshooting](#troubleshooting)
- [Privacy and security](#privacy-and-security)
- [Uninstall](#uninstall)
- [For developers](#for-developers)

## Words used in this guide

- **Main Mac:** the Mac whose desktop you want to extend.
  It runs SecondScreen in **Share this Mac's screen** mode and lives in the menu bar.
- **Second screen:** the Mac or Android device that shows the extra desktop.
- **Tablet:** this guide says "tablet" for the Android device; an Android phone works the same way.
- **Pairing:** a one-time step in which both devices show the same six-digit code and you confirm it.
  After that they recognize each other automatically.

## What you need

| Device | Requirement |
| --- | --- |
| Main Mac | macOS 14 Sonoma or later |
| Second Mac | macOS 14 Sonoma or later, Intel or Apple silicon |
| Android phone or tablet | Android 10 or later |

Downloads, from the [website](https://ayushsoftware.com/second-screen/#download) or the [Releases](https://github.com/Ayush-Software-Pvt-Ltd/SecondScreen/releases) page:

- [`SecondScreen.dmg`](https://github.com/Ayush-Software-Pvt-Ltd/SecondScreen/releases/latest/download/SecondScreen.dmg) contains **SecondScreen.app** for both Macs (one app for Apple silicon and Intel).
- [`SecondScreen.apk`](https://github.com/Ayush-Software-Pvt-Ltd/SecondScreen/releases/latest/download/SecondScreen.apk) is the Android app.

About cables:

- **Mac to Mac** needs a **Thunderbolt 3 or 4 cable** (look for the lightning-bolt logo on the plug).
  The two Macs talk over Thunderbolt Bridge networking, which a plain USB cable cannot carry.
  The white charging cable that comes with a MacBook is USB 2.0 only and does not work.
- **Mac to Android** works with **any USB-C data cable**.
  The cable also charges the tablet, with up to 15 W from the Mac's port.
  That limit is built into the Mac's ports; for 20 W or more, use a powered USB-C hub whose downstream data port delivers at least 20 W.

## Install on the main Mac

1. Open `SecondScreen.dmg` and drag **SecondScreen** onto the **Applications** folder in the window that appears.
2. Open SecondScreen from Applications (Finder or Launchpad).
3. Choose **Share this Mac's screen** and click **Continue**.
4. Allow the permissions macOS asks for:
   - **Screen Recording.**
     SecondScreen shows a short guide; click **Open System Settings**, turn on SecondScreen under **Screen & System Audio Recording**, and choose **Quit & Reopen** if macOS asks.
     SecondScreen only captures its own virtual display; nothing is recorded or saved.
   - **Local Network** ("SecondScreen would like to find and connect to devices on your local network"): click **Allow**.
     This is needed for Wi-Fi and Thunderbolt connections.
5. A SecondScreen icon (two overlapping rectangles) appears in the menu bar.
   Click it to see connected screens, the connection each one uses, and live statistics.

SecondScreen starts at login, so second screens reconnect on their own after a restart.
The switch at the top of the menu bar window turns sharing off and on.
To quit, click **Quit SecondScreen** at the bottom of the menu bar window, press **⌘Q** while it is open, or right-click the menu bar icon and choose **Quit SecondScreen**.

If the app does not open because it "cannot be verified" (it is not signed by an Apple developer account), use the same steps as for the second Mac in [step 2 below](#mac-to-mac-over-wi-fi).

## Mac to Mac over Wi-Fi

Both Macs must be on the **same Wi-Fi network**.
Guest networks often keep devices apart; use your normal home or office network.

**On the second Mac (first time only):**

1. Copy `SecondScreen.dmg` to the second Mac (AirDrop works), open it, and drag **SecondScreen** onto **Applications**.
2. Open it.
   Because the app is not signed by an Apple developer account, macOS blocks the first launch:
   - **macOS Sequoia (15) or later:** click **Done**, open **System Settings > Privacy & Security**, scroll down, click **Open Anyway** next to SecondScreen, and confirm.
   - **macOS Sonoma (14):** right-click the app in Applications, choose **Open**, then click **Open** again.
   - Or, in Terminal: `xattr -dr com.apple.quarantine /Applications/SecondScreen.app`
3. Choose **Be a second screen** and click **Continue**.
4. Click **Allow** when macOS asks to find devices on your local network.

**Pair (first time only):**

1. Make sure SecondScreen runs on the main Mac with sharing switched on.
2. On the second Mac, your main Mac appears under **Macs nearby** with a **Wi-Fi** badge.
   Click **Pair**.
3. Both Macs now show the same six-digit code, for example `482 913`.
   - On the second Mac, click **Codes Match**.
   - On the main Mac, a window asks **Pair with "…"?**; click **Pair**.
4. The second Mac switches to full screen and shows the extra desktop.

If the codes are different, click **Cancel** on both: another device may be trying to listen in.

**From then on:** whenever both Macs are on and on the same Wi-Fi, the second Mac connects by itself and goes full screen.

**While it is showing the extra desktop:**

- Move the mouse on the second Mac to show a status bar with the connection, frame rate, delay, and a **Disconnect** button.
- The second Mac's own keyboard and trackpad do not control the main Mac; use the main Mac's keyboard and trackpad, and move the pointer onto the extra display.
- By default the second Mac temporarily switches its own display to its native resolution so that every pixel is shown exactly (**Pixel-perfect mode** in Settings).
  Your normal resolution comes back when you disconnect.

## Mac to Mac over a cable

The cable connection is faster and steadier than Wi-Fi.
It runs over **Thunderbolt Bridge**, a network connection macOS creates when two Macs are joined by a Thunderbolt cable.

1. Set up and pair the two Macs as described in [Mac to Mac over Wi-Fi](#mac-to-mac-over-wi-fi).
   Pairing also works over the cable alone, with Wi-Fi switched off.
2. Connect a **Thunderbolt 3 or 4 cable** between the two Macs.
3. Within a few seconds the connection badge on both Macs changes to **Thunderbolt**.
   If Wi-Fi is also available, it shows as **Wi-Fi standby**: it stays connected so that unplugging the cable does not interrupt the picture.

If the badge stays on Wi-Fi, check Thunderbolt Bridge on **both** Macs:

1. Open **System Settings > Network**.
2. Select **Thunderbolt Bridge**.
   With the cable connected it should say **Connected** and show a self-assigned address starting with `169.254`.
3. If it says **Inactive**, click the **⋯** menu and choose **Make Service Active**.
   If Thunderbolt Bridge is missing, click **⋯ > Add Service…**, choose **Thunderbolt Bridge** as the interface, and click **Create**.
4. Try a different cable.
   Short passive USB-C cables sometimes work for Thunderbolt; the lightning-bolt logo is the reliable sign.

## Mac to Android over USB

**Install the app on the tablet (first time only):**

1. Get `SecondScreen.apk` onto the tablet: scan the QR code on the [website](https://ayushsoftware.com/second-screen/#download) with the tablet's camera, open the download link in its browser, or send the file with a messaging or cloud storage app.
2. Open the file on the tablet and tap **Install**.
   If Android asks, allow the app you opened it from to **install unknown apps**.
3. Developers can also use `adb install SecondScreen.apk`; USB debugging is not needed otherwise.

**Connect:**

1. Make sure SecondScreen runs on the main Mac with sharing switched on.
2. Connect the tablet to the main Mac with a USB-C cable.
3. **First time only, on the Mac:** a window asks **Use "…" as a second screen?**.
   Click **Use as Second Screen**.
   (On some Macs, macOS first asks **Allow accessory to connect?**; click **Allow**.)
4. **First time only, on the tablet:** Android asks **Allow the app SecondScreen to access the USB accessory?**.
   Tick **Use by default for this USB accessory** and tap **OK**.
5. SecondScreen opens on the tablet by itself and shows the extra desktop full screen.

**From then on:** plug in the cable and the tablet shows the extra desktop within about a second, with no questions.

**While it is showing the extra desktop:**

- The tablet charges from the Mac.
- Tap the screen to show a status bar with the connection, frame rate, delay, and a **Disconnect** button.
- Rotate the tablet and the extra display switches between landscape and portrait.
- Touching the screen does not control the Mac; it only shows the status bar.
- While the tablet is a second screen over USB, its USB file transfer mode is unavailable.
  Unplug the cable to get it back.

Connecting over USB also introduces the tablet to the Mac for Wi-Fi, so it can connect over Wi-Fi later without a code.

## Mac to Android over Wi-Fi

The tablet and the main Mac must be on the **same Wi-Fi network**.

**First time: introduce the tablet to the Mac.**
Choose one of these:

- **With the cable (easiest, no code):**
  connect the tablet once over USB as described in [Mac to Android over USB](#mac-to-android-over-usb).
  The two devices exchange keys over the cable, so from then on Wi-Fi works without pairing.
  You can unplug as soon as the tablet shows the extra desktop.
- **Without a cable (six-digit code):**
  1. Open SecondScreen on the tablet.
  2. Under **Macs on this Wi-Fi**, tap **Pair** next to your Mac.
  3. Both screens show the same six-digit code.
     On the tablet, tap **Codes Match**; on the Mac, click **Pair**.

**Every time after that:**

1. Make sure SecondScreen runs on the main Mac with sharing switched on.
2. Open **SecondScreen** on the tablet.
3. Within a couple of seconds the tablet shows the extra desktop.
   Tap the screen: the status bar says **Wi-Fi**.

Good to know:

- Over Wi-Fi the tablet runs on its battery.
- The tablet only works as a second screen while SecondScreen is open and in front.
  If you switch to another app or close it, the Mac removes the extra display after about 10 seconds, and windows on it move back to the main screen.
- For the steadiest picture, use 5 GHz Wi-Fi near the router.
  The picture adapts when the network is busy, and text sharpens again as soon as the screen stops changing.
- If you also plug in the cable, the picture moves to the cable and Wi-Fi stays connected on standby.

## Switching between cable and Wi-Fi

When a second screen is connected both ways, the **cable carries the picture** and **Wi-Fi waits on standby**.
The menu bar window on the main Mac shows this, for example **USB** plus **Wi-Fi standby**.

- **Unplug the cable:** the picture moves to Wi-Fi straight away.
  On a tablet this took about 0.1 seconds in testing, with no visible break.
- **Plug the cable back in:** the picture moves back to the cable within about a second, and a tablet starts charging again.
- **Lose all connections:** the main Mac keeps the extra display for 10 to 20 seconds, so a short drop does not rearrange your windows.

Typical delay from a change on the main Mac until it shows on a tablet, measured with a HONOR MagicPad 2: about 30 ms over USB and 35 to 40 ms over Wi-Fi, plus the display's own refresh.

## Playing sound on the second screen

By default, sound keeps playing on the main Mac.
You can move it to a second screen instead, for example to watch a video on the tablet with its speakers.

1. Click the SecondScreen icon in the menu bar of the main Mac.
2. On the card of the connected second screen, turn on **Play this Mac's sound here**.
3. **First time only:** macOS asks whether SecondScreen may record this computer's audio.
   Click **Allow**.
   (If you clicked **Don't Allow** earlier, the menu bar window explains how to turn it on in **System Settings > Privacy & Security > Screen & System Audio Recording**, under **System Audio Recording Only**.)

While the switch is on:

- The main Mac's speakers stay silent and the sound plays on the second screen, a few hundredths of a second behind the Mac, in step with the picture.
- Use the second screen's volume controls (the volume buttons on a tablet).
- Only one second screen plays sound at a time; turning it on for one turns it off for the other.
- If the second screen disconnects, the sound comes back to the main Mac at once, and it moves back when the second screen reconnects.
- SecondScreen remembers your choice for that device.

Turn the switch off to bring the sound back to the main Mac.
A second screen with an older version of SecondScreen shows **Update SecondScreen on this tablet (or Mac) to play sound on it** instead of the switch.

## Everyday use

**On the main Mac:**

- **Arrange the screens:** System Settings > Displays > **Arrange…**, then drag the extra display to the side where the second screen sits.
- **Make text larger or smaller:** select the extra display in System Settings > Displays and pick a size.
  **Default** shows one pixel of the extra display per pixel of the second screen, which is the sharpest.
- **Quality:** the menu bar window offers **Balanced** (default), **Sharpest** (highest quality, slightly more delay), and **Fastest** (lowest delay, softer during motion).
- **Turn sharing off:** the switch at the top of the menu bar window.
  Clicking **Stop** in macOS's own screen-recording indicator in the menu bar turns sharing off too.
- **Sound:** **Play this Mac's sound here** on a connected screen's card, see [Playing sound on the second screen](#playing-sound-on-the-second-screen).
- **Quit:** **Quit SecondScreen** in the menu bar window, **⌘Q** while it is open, or right-click the menu bar icon.
- **Settings** (menu bar window > **Settings…**):
  - **Paired devices:** Macs and tablets that may connect over Wi-Fi or Thunderbolt; **Forget** removes one.
  - **Allowed on USB:** tablets you allowed or declined on USB; **Forget** makes the Mac ask again next time.
  - **Open at login**, **Change role**, and **Show Log File** for troubleshooting.

**On a second Mac:**

- **Disconnect:** move the mouse and click **Disconnect**, or use the SecondScreen menu bar icon.
  Click **Resume** to reconnect.
- **Settings:** Pixel-perfect mode, the paired Mac (with **Forget**), and Open at login.

**On the tablet:**

- **Disconnect:** tap the screen and tap **Disconnect**.
  Tap the SecondScreen card to reconnect.

## Troubleshooting

| Problem | What to do |
| --- | --- |
| The second Mac or tablet does not find the main Mac on Wi-Fi | Check that both are on the same Wi-Fi network (not a guest network), that sharing is switched on in the menu bar window, and that SecondScreen is allowed in **System Settings > Privacy & Security > Local Network** on every Mac. |
| A Mac shows "SecondScreen needs permission to find your Mac on the local network" | Click **Open Settings** and turn on SecondScreen under Local Network, then reopen SecondScreen. |
| The cable is connected but the badge still says Wi-Fi (Mac to Mac) | The cable must be Thunderbolt-capable, and Thunderbolt Bridge must be active on both Macs. See [Mac to Mac over a cable](#mac-to-mac-over-a-cable). |
| The main Mac says Screen Recording is needed | Turn on SecondScreen in **System Settings > Privacy & Security > Screen & System Audio Recording**, then choose **Quit & Reopen**. |
| "… remembers this Mac, but this Mac does not remember it" | One side was reset or reinstalled. On the main Mac, open Settings, **Forget** the device under Paired devices, then pair again (or connect a tablet once over USB). |
| The tablet shows **Pair** next to the Mac even though you used it before | The tablet or the Mac app was reinstalled. Connect the cable once, or tap **Pair** and confirm the code. |
| The tablet stays on "Waiting for your Mac" with the cable connected | Check that sharing is on, and that the tablet is not declined under **Allowed on USB** in the Mac's Settings. Unplug the cable, wait two seconds, and plug it in again. |
| The tablet's picture stutters on Wi-Fi | Move closer to the router, use 5 GHz Wi-Fi, choose **Fastest** quality, or plug in the cable. |
| The second Mac does not open ("cannot be verified") | Follow step 2 of [Mac to Mac over Wi-Fi](#mac-to-mac-over-wi-fi). |
| The tablet's file transfer mode disappeared | It returns when you unplug the cable; while connected, the tablet's USB port is used for the picture. |
| No sound on the second screen | Check that **Play this Mac's sound here** is on for that screen, that its volume is up, and that SecondScreen is allowed under **System Audio Recording Only** in **System Settings > Privacy & Security > Screen & System Audio Recording**. |
| The switch for sound is missing on a card | The second screen runs an older SecondScreen: update its app. |

Log files help when something goes wrong:

- Mac: menu bar window > **Settings…** > **Show Log File** (`~/Library/Logs/SecondScreen/SecondScreen.log`).
- Tablet (debug builds): `adb shell run-as app.secondscreen.android cat files/secondscreen.log`.

## Privacy and security

- The main Mac captures only SecondScreen's own virtual display, never your other screens, and nothing is recorded or stored.
- Sound is captured only while **Play this Mac's sound here** is on and that second screen is connected, and it is sent only to that screen.
  It is not recorded or stored.
- Wi-Fi and Thunderbolt connections are end-to-end encrypted with the Noise protocol (`Noise_XX_25519_AESGCM_SHA256`), the same family of protocol used by WireGuard.
- A device can only connect after you paired it (the six-digit codes must match on both screens) or allowed it on the cable.
  The pairing scheme is built so that a device in the middle cannot make the two codes match.
- Each device's key is stored in a file only your user account can read, in `~/Library/Application Support/SecondScreen` on a Mac and in the app's private storage on Android.
- USB connections are not encrypted: the cable itself is the trusted link, and the Mac asks before using a new tablet.

## Uninstall

**Mac:**

1. Click the menu bar icon and choose **Quit SecondScreen**.
2. In **System Settings > General > Login Items**, remove SecondScreen if it is listed.
3. Move **SecondScreen.app** from Applications to the Trash.
4. Optionally delete `~/Library/Application Support/SecondScreen` and `~/Library/Logs/SecondScreen`, and remove SecondScreen under Screen & System Audio Recording and Local Network in Privacy & Security.

**Android:** touch and hold the SecondScreen icon and choose **Uninstall**.

## For developers

### How it works

```
Main Mac                                                         Second screen
virtual display ─▶ ScreenCaptureKit ─▶ HEVC encoder ─┐
(CGVirtualDisplay)    (native size, 60 fps)          │  Noise-encrypted TCP over Wi-Fi / Thunderbolt Bridge
                                                     ├────────────────────────────────▶ Mac: VideoToolbox ─▶ Metal
                                                     ├────────────────────────────────▶ Tablet (Wi-Fi): MediaCodec ─▶ OpenGL
                                                     │  Android Open Accessory over USB
                                                     └────────────────────────────────▶ Tablet (USB): MediaCodec ─▶ OpenGL
```

- **Virtual display:** the private CoreGraphics `CGVirtualDisplay` API, resolved at runtime so a missing class can never stop the app from launching.
  Display modes are generated from the second screen's panel, with the native Retina size first.
- **Video:** ScreenCaptureKit captures only when something changes, scaled to the receiver's native pixels, as 4:2:0 full-range BT.709.
  VideoToolbox encodes HEVC in real-time mode with keyframes only on request; after the screen settles, the last frame is encoded twice more to sharpen static text.
  At most 2 to 4 unacknowledged frames are in flight, and the bitrate adapts when a path gets congested.
- **Paths:** every receiver opens one connection per physical path and activates the best one (USB or Thunderbolt before Wi-Fi); the others stay connected for instant failover.
  Frame ids increase across paths, so late frames from an old path are discarded.
- **Security:** Bonjour discovery, `Noise_XX_25519_AESGCM_SHA256` with Swift (CryptoKit) and Kotlin implementations, both verified against the cacophony test vectors.
  Pairing is a numeric comparison with a commitment; tablets also exchange keys over USB.
- **Android rendering:** decoded frames go through OpenGL with exact texel addressing, so fine detail stays pixel-exact even when the compositor rotates the picture.
- **Sound:** a Core Audio process tap (macOS 14.2 or later) captures everything except SecondScreen and mutes it on the Mac while the tap is read, so macOS restores the Mac's speakers on its own when capture stops.
  The sound travels as 48 kHz 16-bit stereo PCM on the video path (about 1.5 Mbit/s).
  Receivers keep a playout buffer of about 30 ms on a cable and 50 ms on Wi-Fi that grows after a dropout, absorb clock drift by resampling packets by one frame, and skip a backlog after a stall instead of playing late.

The wire protocol is specified in [docs/PROTOCOL.md](docs/PROTOCOL.md).

### Building

Requirements: Xcode 16 or later (Swift 6); for Android, the Android SDK (platform 37) and JDK 21.

```sh
make test        # Swift tests and Android unit tests
make mac         # dist/SecondScreen.app, dist/SecondScreen-<version>.zip and dist/SecondScreen-<version>.dmg (universal binary)
make android     # dist/SecondScreen-Android-<version>.apk
make mac-debug   # dist/debug/SecondScreen.app with development flags
```

Signing keys live outside the repository in `~/.secondscreen-signing`:

- `build.keychain-db` holds the self-signed **SecondScreen Local Signing** identity; a stable signature lets macOS keep the Screen Recording permission across updates.
  The build keychain is added to your keychain search list so `codesign` can find it; `original-search-list.txt` records the list from before.
- `android-release.jks` is the Android release key, created on the first release build.
  Keep it: Android only installs updates signed with the same key.

### Development flags (debug builds)

| Flag | Effect |
| --- | --- |
| `--profile <name>` | Separate identity, settings and logs, for several instances on one Mac |
| `--role host` / `--role display` | Skip the role picker |
| `--windowed` | Show the received picture in a window instead of full screen |
| `--connect 127.0.0.1:<port>` | Connect directly, skipping Bonjour |
| `--port <port>` | Listen on a fixed port |
| `--all-paths` | Keep every network path even when the host is the same Mac |
| `--local-tcp` | Accept the Android app over loopback (emulator `10.0.2.2:47800`, or `adb reverse tcp:47800 tcp:47800`) |
| `--test-pattern` | Show a test pattern on each virtual display |
| `--dump-frames <dir>` | Write the shown frame and statistics every second |
| `--auto-accept` | Accept pairing and approvals automatically |
| `--verbose` | Per-second pipeline statistics in the log |
| `--preview popover/settings/roles/permission` | Open a window for UI review |
| `--audio-tap-pid <pid>` | Host: capture (and mute) only this process instead of all sound |
| `--audio-dump <file.wav>` | Second Mac: write received sound to a file at real-time pace instead of playing it |

In debug builds, `kill -USR1 <pid>` on a second Mac drops its active path, to exercise failover.

End-to-end test on one Mac:

```sh
make mac-debug
open -n dist/debug/SecondScreen.app --args --profile host --role host --test-pattern --auto-accept --verbose --port 47801
open -n dist/debug/SecondScreen.app --args --profile display --role display --windowed --auto-accept --verbose --connect 127.0.0.1:47801
```

The Android app can connect to the emulator's host loopback (debug builds):

```sh
adb shell am start -n app.secondscreen.android/.MainActivity --es tcp_host 10.0.2.2 --ei tcp_port 47800
```

## License

MIT. See [LICENSE](LICENSE).
