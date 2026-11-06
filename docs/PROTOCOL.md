# SecondScreen wire protocol, version 1

This document specifies how a host (the Mac whose screen is extended) talks to a display (an Intel Mac or an Android tablet).
The Swift implementation lives in `Sources/SecondScreenKit/Protocol`, the Kotlin one in `android/app/src/main/java/app/secondscreen/android/Protocol.kt`.

## Transports

| Transport | Used by | Security |
| --- | --- | --- |
| TCP, discovered with Bonjour service type `_secondscreen._tcp` | Mac displays (Wi-Fi, Thunderbolt Bridge, Ethernet) and Android displays (Wi-Fi) | Noise XX, then numeric-comparison pairing (or keys exchanged over USB) |
| Android Open Accessory bulk endpoints | Android displays over USB | Physical connection plus a one-time approval on the host |
| TCP on loopback port 47800 | Android emulator and `adb reverse` (developers) | Opt-in on the host plus a one-time approval |

The host's Bonjour TXT record carries `id` (the host's device id), `v` (protocol version) and `model`.

A display opens one connection per physical path to the host (Thunderbolt Bridge and Wi-Fi for a Mac; USB and Wi-Fi for a tablet) and tells the host which one carries video.
All paths of one display share its device id, so the host treats them as one screen.

## Framing

Every message is:

```
u8  type
u32 length      (big endian, at most 32 MiB)
u8  payload[length]
```

Mac displays skip messages of unknown type.
Android displays treat an unknown type as a framing error, because on USB that is how they notice they lost their place in the byte stream.
A host therefore sends optional messages (audio) only to displays that advertised support for them in DISPLAY_INFO.
JSON payloads are UTF-8 objects; unknown fields must be ignored.

### Android sync marker

On Android connections the host first writes the 16 raw bytes `SECONDSCREENSYNC`, then its HELLO, and repeats this greeting every second until the display's HELLO arrives.
A tablet that (re)opens the accessory may start reading in the middle of an earlier message, so it discards bytes until it has seen the marker.
At a message boundary the first byte `S` (0x53) is never a message type, so a display can recognize a greeting at any time.

## Encryption (network connections)

TCP connections from Macs and tablets run `Noise_XX_25519_AESGCM_SHA256` with the prologue `SecondScreen/1`.
The display is the initiator.
Each device has a long-term X25519 key; its device id is the first 16 bytes of SHA-256 of the public key, as lowercase hex.

Noise messages are framed as `u16 length (big endian) + body`.
The first three bodies are the handshake messages with empty payloads.
After the handshake, every body is a transport message carrying up to 65 519 bytes of the framed message stream.

## Messages

| Type | Name | Direction | Payload |
| --- | --- | --- | --- |
| 0x01 | HELLO | both | JSON |
| 0x02 | PAIR | both | JSON |
| 0x03 | SESSION_STATE | host to display | JSON |
| 0x10 | DISPLAY_INFO | display to host | JSON |
| 0x11 | STREAM_START | host to display | JSON |
| 0x12 | STREAM_STOP | host to display | JSON |
| 0x20 | VIDEO_FRAME | host to display | binary |
| 0x21 | FRAME_ACK | display to host | binary |
| 0x22 | KEYFRAME_REQUEST | display to host | JSON |
| 0x30 | PING | both | binary |
| 0x31 | PONG | both | binary |
| 0x32 | STATS | display to host | JSON |
| 0x40 | ACTIVATE | display to host | JSON |
| 0x41 | BYE | both | JSON |
| 0x50 | AUDIO_START | host to display | JSON |
| 0x51 | AUDIO_FRAME | host to display | binary |
| 0x52 | AUDIO_STOP | host to display | JSON |

### HELLO

```json
{"protocolVersion": 1, "appVersion": "1.0.0", "deviceId": "3f9a…", "name": "Kams' HONOR MagicPad2",
 "model": "HONOR ROD2-W09", "platform": "android", "role": "display", "session": "…", "replyTo": "…"}
```

On encrypted connections `deviceId` must equal the id of the Noise static key, otherwise the connection is closed.
Tablets use the id of their Noise static key on every transport.

Over USB both sides add `"publicKey"`, the base64 X25519 static public key whose id is `deviceId`.
Once the host has approved the tablet (session state `ready`), each side stores the other's key as paired: the cable is a trusted channel, so the tablet can later connect over Wi-Fi without a pairing code.
Android displays send a fresh `session` token with every HELLO.
The host's greeting carries `replyTo` with that token when it answers it; a greeting without the current token during a session means the host restarted, and the display sends HELLO again.

### SESSION_STATE

`{"state": "pairing" | "awaitingApproval" | "ready" | "denied", "message": "…"}`

After the HELLOs, a known display gets `ready`.
An unknown Mac display gets `pairing`; an unknown Android device on the loopback transport gets `awaitingApproval`.

### PAIR

Numeric comparison bound to the Noise handshake hash `h`:

```
display -> host    {"step":"commit", "value": base64(SHA256("SecondScreen pairing commit v1" || h || Nd))}
host    -> display {"step":"nonce",  "value": base64(Nh)}
display -> host    {"step":"reveal", "value": base64(Nd)}     host verifies the commitment
both: code = big-endian u64 of the first 8 bytes of SHA256("SecondScreen pairing code v1" || h || Nd || Nh), mod 1 000 000
both -> {"step":"confirm", "accepted": true | false}          after the user compared the codes
```

`Nd` and `Nh` are 32 random bytes.
Because the display commits before it sees `Nh`, an attacker relaying two Noise sessions (with different `h`) cannot search for matching codes; each attempt succeeds with probability 10⁻⁶.
Pairing completes when both sides accepted; both store the other's static public key.

### DISPLAY_INFO

```json
{"pixelWidth": 3000, "pixelHeight": 1920, "widthMillimeters": 262.5, "heightMillimeters": 168,
 "refreshRate": 60, "codecs": ["hevc", "h264"], "maxDecodeWidth": 7680, "maxDecodeHeight": 4320,
 "orientation": "landscape", "audio": ["pcm_s16le"]}
```

Pixel sizes describe the full panel in its current orientation.
`audio` lists the audio formats the display can play; displays from before version 1.1 omit it and never receive audio messages.
The display sends it after `ready` and whenever the orientation or panel changes; the host then reconfigures the virtual display and starts a new stream.

### ACTIVATE

`{"active": true}` makes the connection it arrives on the video path.
The host answers with STREAM_START (if a stream exists) and a keyframe.

### STREAM_START / STREAM_STOP

```json
{"streamId": 1, "codec": "hevc", "width": 3000, "height": 1920, "fps": 60,
 "colorSpace": "sRGB", "matrix": "bt709", "fullRange": true}
```

`colorSpace` is `displayP3` (Mac displays) or `sRGB` (Android); both use the sRGB transfer curve.
A new `streamId` means new dimensions or codec: reset the decoder and wait for a keyframe.
The same STREAM_START is repeated when the video path changes.

### VIDEO_FRAME

```
u32 streamId
u64 frameId            increases across streams and paths; drop frames not newer than the last one decoded
u64 captureTimeNanos   host monotonic clock
u8  flags              bit 0: keyframe
u8  parameterSetCount  VPS/SPS/PPS (HEVC) or SPS/PPS (H.264), keyframes only
    repeated: u16 length, raw NAL unit (no start code)
    rest: NAL units, each with a 4-byte big-endian length prefix
```

### FRAME_ACK

`u32 streamId, u64 frameId`, sent when the frame was decoded.
The host keeps at most 2 to 4 unacknowledged frames (by quality preset) and encodes the newest capture when the window opens.

### KEYFRAME_REQUEST

`{"streamId": 1, "reason": "…"}` after a decode error or while waiting for a keyframe; at most every 400 ms.

### PING / PONG

PING: `u64 sentAt` (sender clock).
PONG: `u64 pingSentAt, u64 respondedAt` (responder clock).
Both sides ping every 500 ms on every connection.
A connection without any received data for 2.5 s (cable and loopback) or 4 s (Wi-Fi) is considered dead.
Clock offsets are estimated from the round trip with the smallest delay in the last 20 s.

### STATS

```json
{"fps": 60, "latencyMs": 28.2, "decodeMs": 3.1, "droppedFrames": 0,
 "batteryPercent": 70, "charging": true, "chargingWatts": 5.1}
```

Sent by the display once per second.
`latencyMs` is the median time from capture to the frame being handed to the display.

### AUDIO_START / AUDIO_FRAME / AUDIO_STOP

When the user moves the host's sound to a display, the host captures everything the Mac plays and mutes it on the Mac while capturing.
Only one display plays sound at a time.

AUDIO_START: `{"streamId": 1, "codec": "pcm_s16le", "sampleRate": 48000, "channels": 2}`.
A new `streamId` means capture restarted: drop anything buffered.
The host repeats the current AUDIO_START when the video path changes; audio always travels on the video path.

AUDIO_FRAME:

```
u32 streamId
u64 captureTimeNanos   host monotonic clock
    rest: interleaved samples, signed 16-bit little endian, 48 kHz stereo (4 bytes per frame)
```

Frames usually carry about 10 ms of audio.
The display keeps a small playout buffer (about 30 ms on a cable, 50 ms on Wi-Fi), grows it after the output runs dry, absorbs clock drift by resampling packets by one frame, and skips a backlog after a stall instead of playing late.

AUDIO_STOP: `{"streamId": 1}` when the user turns sound off or capture stops.
The display also stops playing when its stream ends.

### BYE

`{"reason": "…"}` before an orderly close.

## USB details

The host identifies itself with the AOA strings manufacturer `SecondScreen`, model `SecondScreen Display`, version `1`, and its device id as serial.
The tablet reads in 16 KiB requests.
The host splits bulk OUT transfers so that every transfer either fills whole 16 KiB blocks or ends with a short packet, which makes each tablet read complete without waiting for more data.
The host reads one max-size packet per transfer for the same reason in the other direction.
