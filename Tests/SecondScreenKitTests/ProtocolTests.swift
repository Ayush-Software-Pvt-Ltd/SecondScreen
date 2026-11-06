import Foundation
import Testing
@testable import SecondScreenKit

struct FramerTests {
    @Test func reassemblesMessagesFromArbitraryChunks() throws {
        let messages: [(MessageType, Data)] = [
            (.ping, PingMessage(sentAt: 42).serialized()),
            (.hello, Data(repeating: 7, count: 70_000)),
            (.bye, Data()),
        ]
        var stream = Data()
        for (type, payload) in messages { stream.append(Framer.encode(type, payload)) }

        for chunkSize in [1, 3, 5, 4096, stream.count] {
            var decoder = FrameDecoder()
            var decoded: [WireMessage] = []
            var offset = 0
            while offset < stream.count {
                let end = min(offset + chunkSize, stream.count)
                decoder.append(stream.subdata(in: offset..<end))
                while let message = try decoder.next() { decoded.append(message) }
                offset = end
            }
            #expect(decoded.map(\.type) == messages.map(\.0), "chunk size \(chunkSize)")
            #expect(decoded.map(\.payload) == messages.map(\.1), "chunk size \(chunkSize)")
            #expect(decoder.bufferedByteCount == 0)
        }
    }

    @Test func skipsUnknownMessageTypes() throws {
        var stream = Data([0x7E, 0, 0, 0, 2, 9, 9])
        stream.append(Framer.encode(.bye, Data("x".utf8)))
        var decoder = FrameDecoder()
        decoder.append(stream)
        #expect(try decoder.next()?.type == .bye)
    }

    @Test func rejectsOversizedPayloads() {
        var decoder = FrameDecoder()
        decoder.append(Data([MessageType.hello.rawValue, 0x7F, 0xFF, 0xFF, 0xFF]))
        #expect(throws: WireError.self) { try decoder.next() }
    }
}

struct MessageTests {
    @Test func videoFramePacketRoundTrip() throws {
        let packet = VideoFramePacket(
            streamId: 7,
            frameId: 1234,
            captureTimeNanos: 99_000,
            isKeyframe: true,
            parameterSets: [Data([0x40, 0x01, 0x0C]), Data([0x42, 0x01])],
            nalUnits: Data([0, 0, 0, 3, 0x26, 0x01, 0x7F, 0, 0, 0, 2, 0x02, 0x03])
        )
        let bytes = packet.serialized()
        // Byte layout shared with the Android ProtocolTest.parsesVideoFramePacket.
        #expect(Array(bytes.prefix(22)) == [0, 0, 0, 7, 0, 0, 0, 0, 0, 0, 4, 0xD2, 0, 0, 0, 0, 0, 1, 0x82, 0xB8, 1, 2])
        #expect(try VideoFramePacket.parse(bytes) == packet)
    }

    @Test func annexBConversionKeepsSize() throws {
        let input = Data([0, 0, 0, 3, 0x26, 0x01, 0x7F, 0, 0, 0, 2, 0x02, 0x03])
        let output = try NALUnits.annexB(fromLengthPrefixed: input)
        #expect(output == Data([0, 0, 0, 1, 0x26, 0x01, 0x7F, 0, 0, 0, 1, 0x02, 0x03]))
        #expect(try NALUnits.split(lengthPrefixed: input) == [Data([0x26, 0x01, 0x7F]), Data([0x02, 0x03])])
    }

    @Test func rejectsCorruptNalLengths() {
        #expect(throws: WireError.self) { try NALUnits.annexB(fromLengthPrefixed: Data([0, 0, 0, 9, 1])) }
    }

    @Test func helloIsBackwardCompatibleWithoutOptionalFields() throws {
        // Android sends HELLO without replyTo; older peers may omit session too.
        let json = #"{"protocolVersion":1,"appVersion":"1.0","deviceId":"abc","name":"Tab","model":"X","platform":"android","role":"display"}"#
        let hello = try JSONCoding.decode(HelloMessage.self, from: Data(json.utf8))
        #expect(hello.session == nil && hello.replyTo == nil && hello.role == .display)
    }

    @Test func clockSyncUsesLowestRoundTrip() {
        var clock = ClockSync()
        clock.add(pingSentAt: 1_000, remoteRespondedAt: 10_600, receivedAt: 2_000)
        clock.add(pingSentAt: 5_000, remoteRespondedAt: 14_150, receivedAt: 5_100)
        #expect(clock.offsetNanos == 9_100)
        #expect(clock.localTime(fromRemote: 14_100) == 5_000)
    }
}

struct PairingTests {
    private func runPairing(displayHash: Data, hostHash: Data) -> (displayCode: String?, hostCode: String?, hostFailed: Bool) {
        let display = PairingSession(role: .display, handshakeHash: displayHash)
        let host = PairingSession(role: .host, handshakeHash: hostHash)
        var toHost = display.start().compactMap { if case .send(let m) = $0 { m } else { nil } }
        var hostFailed = false
        while !toHost.isEmpty {
            var toDisplay: [PairMessage] = []
            for message in toHost {
                for event in host.handle(message) {
                    if case .send(let reply) = event { toDisplay.append(reply) }
                    if case .failed = event { hostFailed = true }
                }
            }
            toHost = []
            for message in toDisplay {
                for event in display.handle(message) {
                    if case .send(let reply) = event { toHost.append(reply) }
                }
            }
        }
        return (display.code, host.code, hostFailed)
    }

    @Test func bothSidesComputeTheSameCode() {
        let hash = Data(repeating: 0xAB, count: 32)
        let result = runPairing(displayHash: hash, hostHash: hash)
        #expect(result.displayCode != nil)
        #expect(result.displayCode == result.hostCode)
        #expect(result.displayCode?.count == 6)
    }

    @Test func manInTheMiddleSeesDifferentCodes() {
        // A relaying attacker has two different Noise sessions, so each side hashes a different transcript.
        let result = runPairing(displayHash: Data(repeating: 1, count: 32), hostHash: Data(repeating: 2, count: 32))
        // The commitment is bound to the display's transcript, so the host rejects the reveal outright.
        #expect(result.hostFailed)
        #expect(result.hostCode == nil)
    }

    @Test func completesOnlyAfterBothUsersConfirm() {
        let hash = Data(repeating: 9, count: 32)
        let display = PairingSession(role: .display, handshakeHash: hash)
        let host = PairingSession(role: .host, handshakeHash: hash)
        func messages(_ events: [PairingSession.Event]) -> [PairMessage] { events.compactMap { if case .send(let m) = $0 { m } else { nil } } }
        let commit = messages(display.start())
        let nonce = messages(host.handle(commit[0]))
        let reveal = messages(display.handle(nonce[0]))
        _ = host.handle(reveal[0])
        let hostConfirm = host.userResponded(accepted: true)
        #expect(!hostConfirm.contains(.paired))
        let displayEvents = display.handle(messages(hostConfirm)[0])
        #expect(!displayEvents.contains(.paired))
        let displayConfirm = display.userResponded(accepted: true)
        #expect(displayConfirm.contains(.paired))
        #expect(host.handle(messages(displayConfirm)[0]).contains(.paired))
    }

    @Test func rejectionOnEitherSideFails() {
        let hash = Data(repeating: 3, count: 32)
        let display = PairingSession(role: .display, handshakeHash: hash)
        let host = PairingSession(role: .host, handshakeHash: hash)
        func messages(_ events: [PairingSession.Event]) -> [PairMessage] { events.compactMap { if case .send(let m) = $0 { m } else { nil } } }
        let nonce = messages(host.handle(messages(display.start())[0]))
        _ = host.handle(messages(display.handle(nonce[0]))[0])
        let rejection = messages(host.userResponded(accepted: false))
        let events = display.handle(rejection[0])
        #expect(events.contains { if case .failed = $0 { true } else { false } })
    }

    /// Shared with the Android PairingTest so both implementations provably derive the same code.
    @Test func crossPlatformVector() {
        let h = Data(repeating: 0x11, count: 32), nd = Data(repeating: 0x22, count: 32), nh = Data(repeating: 0x33, count: 32)
        #expect(PairingCrypto.code(handshakeHash: h, displayNonce: nd, hostNonce: nh) == "991976")
        #expect(PairingCrypto.commitment(handshakeHash: h, displayNonce: nd).hexString == "159f6416d2d5163fe3d825fbc282aa8b0336dd54ceb8957fd316503cf406c62f")
    }

    @Test func codeFormatting() {
        #expect(PairingCrypto.formatted("482913") == "482 913")
    }
}

struct DisplayModePlannerTests {
    private func info(_ width: Int, _ height: Int, mm: (Double, Double)) -> DisplayInfoMessage {
        DisplayInfoMessage(pixelWidth: width, pixelHeight: height, widthMillimeters: mm.0, heightMillimeters: mm.1, refreshRate: 60, codecs: ["hevc"])
    }

    @Test func intelMacBookPro15() {
        let layout = DisplayModePlanner.layout(for: info(2880, 1800, mm: (331, 207)))
        #expect(layout.modes.first == .init(width: 1440, height: 900))
        #expect(layout.streamWidth == 2880 && layout.streamHeight == 1800)
        #expect(layout.modes.allSatisfy { $0.width * 1800 == $0.height * 2880 }, "all modes keep the exact 16:10 aspect")
        #expect(layout.maxPixels >= layout.modes.map { max($0.width, $0.height) * 2 }.max()!)
    }

    @Test func magicPad2LandscapeAndPortrait() {
        let landscape = DisplayModePlanner.layout(for: info(3000, 1920, mm: (262.5, 168)))
        #expect(landscape.modes.first == .init(width: 1500, height: 960))
        #expect(landscape.streamWidth == 3000)
        let portrait = DisplayModePlanner.layout(for: info(1920, 3000, mm: (168, 262.5)))
        #expect(portrait.modes.first == .init(width: 960, height: 1500))
        #expect(portrait.modes.allSatisfy { $0.height > $0.width })
        // One display must fit both orientations without being recreated.
        #expect(landscape.maxPixels == portrait.maxPixels)
    }

    @Test func respectsDecoderLimits() {
        var panel = info(3840, 2400, mm: (300, 190))
        panel.maxDecodeWidth = 3840
        panel.maxDecodeHeight = 2160
        let layout = DisplayModePlanner.layout(for: panel)
        #expect(layout.streamHeight <= 2160)
        #expect(layout.streamWidth % 2 == 0 && layout.streamHeight % 2 == 0)
    }
}

struct RateControlTests {
    @Test func flowControllerBoundsFramesInFlight() {
        var flow = FlowController(maxInFlight: 2)
        flow.didSubmit(frameId: 1, at: 0)
        flow.didSubmit(frameId: 2, at: 0)
        #expect(!flow.canSubmit)
        #expect(flow.didAcknowledge(frameId: 2, at: 5_000_000) == 5_000_000)
        #expect(flow.count == 0, "acknowledging a frame retires the older ones too")
        #expect(flow.canSubmit)
    }

    @Test func flowControllerExpiresLostFrames() {
        var flow = FlowController(maxInFlight: 3)
        flow.didSubmit(frameId: 1, at: 0)
        flow.expire(olderThan: 1_000, now: 5_000)
        #expect(flow.count == 0)
    }

    @Test func bitrateBacksOffAndRecovers() {
        var controller = BitrateController(initial: 40_000_000, range: 6_000_000...60_000_000)
        #expect(controller.evaluate(congested: true) == 30_000_000)
        // Holds for two intervals after congestion, then needs three clean intervals before probing upwards.
        for _ in 0..<4 { #expect(controller.evaluate(congested: false) == nil) }
        #expect(controller.evaluate(congested: false) == 33_000_000)
        for _ in 0..<40 { _ = controller.evaluate(congested: true) }
        #expect(controller.bitrate == 6_000_000)
    }

    @Test func wifiStartsBelowItsCeiling() {
        let wifi = QualityPreset.balanced.initialBitrate(link: .wifi, width: 2880, height: 1800, fps: 60)
        let cable = QualityPreset.balanced.initialBitrate(link: .thunderbolt, width: 2880, height: 1800, fps: 60)
        #expect(wifi < cable)
        #expect(QualityPreset.balanced.bitrateRange(link: .wifi, width: 2880, height: 1800, fps: 60).upperBound <= 60_000_000)
    }
}
