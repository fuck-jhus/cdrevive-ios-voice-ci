import AVFoundation
import CryptoKit
import Foundation
import Network
import UIKit

private let sampleRate = 48_000
private let frameSamples = 960
private let maxAudioPayload = 512

private struct VoiceGrant: Decodable {
    struct Lease: Decodable {
        let first: UInt64
        let end: UInt64
    }

    let schema: Int
    let pid: Int32
    let uid: UInt64
    let room: String
    let host: String
    let port: UInt16
    let token: String
    let key: String
    let received: TimeInterval
    let mic: Bool
    let speaker: Bool
    let micRevision: Int
    let sequence: Lease?

    private enum CodingKeys: String, CodingKey {
        case schema, pid, uid, room, host, port, token, key, received, mic, speaker, sequence
        case micRevision = "mic_revision"
    }
}

private func littleEndian(_ value: UInt64, count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
}

private func word(_ data: Data, offset: Int, count: Int) -> UInt64 {
    data.dropFirst(offset).prefix(count).enumerated().reduce(0) { partial, byte in
        partial | (UInt64(byte.element) << (byte.offset * 8))
    }
}

private func nonce(uid: UInt64, sequence: UInt64) throws -> ChaChaPoly.Nonce {
    try ChaChaPoly.Nonce(data: littleEndian(uid, count: 8) + littleEndian(sequence, count: 4))
}

private final class MicrophoneConverter {
    // Used only by the audio tap. Copy the PCM samples before crossing to the main queue.
    let converter: AVAudioConverter
    let outputFormat: AVAudioFormat

    init?(from input: AVAudioFormat, to output: AVAudioFormat) {
        guard input.sampleRate > 0, let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.converter = converter
        self.outputFormat = output
        converter.primeMethod = .none
    }

    func samples(_ input: AVAudioPCMBuffer) -> [Float] {
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio) + 32)
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var delivered = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, status in
            if delivered {
                status.pointee = .noDataNow
                return nil
            }
            delivered = true
            status.pointee = .haveData
            return input
        }
        guard status != .error, let channel = converted.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }
}

@MainActor
private final class Speaker {
    let node: AVAudioPlayerNode
    let decoder: OpaquePointer
    var lastSequence: UInt64?
    var queued = 0

    init?(node: AVAudioPlayerNode) {
        var status: Int32 = 0
        guard let decoder = opus_decoder_create(Int32(sampleRate), 1, &status), status == 0 else { return nil }
        self.node = node
        self.decoder = decoder
    }

    deinit { opus_decoder_destroy(decoder) }
}

@MainActor
private final class TeamVoice {
    static let shared = TeamVoice()
    private var timer: Timer?
    private var grant: VoiceGrant?
    private var connection: NWConnection?
    private var endpointReady = false
    private var session: Data?
    private var key: SymmetricKey?
    private var lastJoin: TimeInterval = 0
    private var lastPing: TimeInterval = 0
    private var lastReply: TimeInterval = 0
    private var sentToken: String?
    private var sequenceUID: UInt64?
    private var nextSequence: UInt64 = 0
    private var leaseEnd: UInt64 = 0
    private var statusRequest: Bool?
    private var blockedMicRevision = -1
    private var requireFreshMicrophoneTap = false
    private var requestedMicRevision = -1
    private var permissionGranted = false
    private var permissionPending = false

    private var audio: AVAudioEngine?
    private var inputTap = false
    private var audioGeneration = 0
    private var originalCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var outputFormat: AVAudioFormat?
    private var encoder: OpaquePointer?
    private var pcm: [Float] = []
    private var players: [AVAudioPlayerNode] = []
    private var speakers: [UInt64: Speaker] = [:]
    private var audioRetryAt: TimeInterval = 0

    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("cdrevive_team_voice", isDirectory: true)

    func start() {
        guard timer == nil else { return }
        let notifications = NotificationCenter.default
        notifications.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async { TeamVoice.shared.stopAudio() }
        }
        notifications.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async { TeamVoice.shared.backgrounded() }
        }
        notifications.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                reason == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue {
                DispatchQueue.main.async { self?.stopAudio() }
            }
        }
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            DispatchQueue.main.async { TeamVoice.shared.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func backgrounded() {
        blockedMicRevision = max(blockedMicRevision, grant?.micRevision ?? -1)
        requireFreshMicrophoneTap = true
        leave()
    }

    private func readGrant() -> VoiceGrant? {
        let url = folder.appendingPathComponent("control.json")
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let raw = try? file.read(upToCount: 8193), raw.count <= 8192,
              let value = try? JSONDecoder().decode(VoiceGrant.self, from: raw) else { return nil }
        let age = Date().timeIntervalSince1970 - value.received
        guard value.schema == 1, value.pid == ProcessInfo.processInfo.processIdentifier,
              value.uid > 0, value.port > 0, !value.host.isEmpty, value.host.utf8.count <= 253,
              value.token.utf8.count > 0, value.token.utf8.count < 512,
              (value.room.hasPrefix("t:") || value.room.hasPrefix("b:")),
              age >= -1, age <= 34, value.mic || value.speaker else { return nil }
        return value
    }

    private func tick() {
        guard UIApplication.shared.applicationState == .active else { return }
        guard let current = readGrant(), let bytes = Data(base64Encoded: current.key), bytes.count == 32 else {
            if connection != nil || audio != nil { leave() }
            return
        }
        if grant?.host != current.host || grant?.port != current.port || grant?.room != current.room ||
            grant?.key != current.key || grant?.uid != current.uid {
            leave()
            key = SymmetricKey(data: bytes)
            connect(to: current)
        }
        if sequenceUID != current.uid {
            sequenceUID = current.uid
            nextSequence = 0
            leaseEnd = 0
        }
        if let lease = current.sequence, lease.first < lease.end, lease.end <= UInt64(UInt32.max) + 1,
           lease.end > leaseEnd {
            nextSequence = max(nextSequence, lease.first)
            leaseEnd = lease.end
        }
        grant = current
        if requireFreshMicrophoneTap {
            requireFreshMicrophoneTap = false
            blockedMicRevision = max(blockedMicRevision, current.micRevision)
        }

        let wantMicrophone = current.mic && current.micRevision > blockedMicRevision
        setStatus(wantMicrophone && leaseEnd < nextSequence + 1100)
        let now = ProcessInfo.processInfo.systemUptime
        if endpointReady {
            if session != nil && now - lastReply > 12 {
                session = nil
                sentToken = nil
            }
            if (session == nil || sentToken != current.token) && now - lastJoin >= 2 {
                send(Data([1]) + Data(current.token.utf8))
                lastJoin = now
                sentToken = current.token
            }
            if let session, now - lastPing >= 3 {
                send(Data([5]) + session)
                lastPing = now
            }
        }

        if wantMicrophone && session != nil { askForMicrophone(revision: current.micRevision) }
        let capture = wantMicrophone && permissionGranted && session != nil && nextSequence < leaseEnd
        let playing = current.speaker && session != nil
        if !playing && !capture {
            if audio != nil { stopAudio() }
        } else if (audio == nil || inputTap != capture) && now >= audioRetryAt {
            stopAudio()
            do { try startAudio(capture: capture) }
            catch {
                stopAudio()
                audioRetryAt = now + 3
            }
        }
        for player in players { player.volume = playing ? 1 : 0 }
    }

    private func setStatus(_ needSequence: Bool) {
        guard statusRequest != needSequence else { return }
        let contents: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "need_sequence": needSequence]
        guard let data = try? JSONSerialization.data(withJSONObject: contents) else { return }
        do {
            try data.write(to: folder.appendingPathComponent("status.json"), options: .atomic)
            statusRequest = needSequence
        } catch { /* The next tick retries if login has not created the folder yet. */ }
    }

    private func askForMicrophone(revision: Int) {
        guard revision != requestedMicRevision, !permissionPending else { return }
        requestedMicRevision = revision
        permissionPending = true
        let completion: (Bool) -> Void = { allowed in
            DispatchQueue.main.async {
                let voice = TeamVoice.shared
                voice.permissionPending = false
                voice.permissionGranted = allowed
            }
        }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: completion)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(completion)
        }
    }

    private func connect(to current: VoiceGrant) {
        guard let port = NWEndpoint.Port(rawValue: current.port) else { return }
        let wire = NWConnection(host: NWEndpoint.Host(current.host), port: port, using: .udp)
        connection = wire
        wire.stateUpdateHandler = { [weak self, weak wire] state in
            DispatchQueue.main.async {
                guard let self, let wire, self.connection === wire else { return }
                switch state {
                case .ready:
                    self.endpointReady = true
                    self.receive(wire)
                case .failed:
                    self.leave()
                default:
                    break
                }
            }
        }
        wire.start(queue: .main)
    }

    private func send(_ packet: Data) {
        connection?.send(content: packet, completion: .contentProcessed { _ in })
    }

    private func receive(_ wire: NWConnection) {
        wire.receiveMessage { [weak self, weak wire] data, _, _, error in
            DispatchQueue.main.async {
                guard let self, let wire, self.connection === wire else { return }
                if let data { self.handle(data) }
                if error == nil { self.receive(wire) }
                else { self.leave() }
            }
        }
    }

    private func handle(_ packet: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        switch packet.first {
        case 2 where packet.count == 9:
            session = Data(packet.dropFirst())
            lastReply = now
        case 6 where packet.count == 1:
            lastReply = now
        case 10 where packet.count == 9 && Data(packet.dropFirst()) == session:
            session = nil
            sentToken = nil
            lastJoin = 0
        case 4 where (30...(9 + maxAudioPayload)).contains(packet.count):
            guard let grant, grant.speaker, session != nil else { return }
            let uid = word(packet, offset: 1, count: 8)
            let sequence = word(packet, offset: 9, count: 4)
            if uid > 0, uid != grant.uid { play(packet, uid: uid, sequence: sequence) }
        default:
            break
        }
    }

    private func play(_ packet: Data, uid: UInt64, sequence: UInt64) {
        guard let key, let format = outputFormat,
              let iv = try? nonce(uid: uid, sequence: sequence),
              let box = try? ChaChaPoly.SealedBox(nonce: iv, ciphertext: packet.dropFirst(13).dropLast(16),
                                                  tag: packet.suffix(16)),
              let clear = try? ChaChaPoly.open(box, using: key) else { return }
        let speaker: Speaker
        if let known = speakers[uid] {
            speaker = known
        } else if speakers.count < players.count, let new = Speaker(node: players[speakers.count]) {
            speakers[uid] = new
            speaker = new
        } else {
            return
        }
        guard speaker.queued < 6, speaker.lastSequence.map({ sequence > $0 }) ?? true,
              let frame = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 5760),
              let pcm = frame.floatChannelData?[0] else { return }
        let written: Int32 = clear.withUnsafeBytes { bytes in
            guard let data = bytes.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return opus_decode_float(speaker.decoder, data, Int32(clear.count), pcm, 5760, 0)
        }
        guard written > 0 else { return }
        frame.frameLength = AVAudioFrameCount(written)
        speaker.lastSequence = sequence
        speaker.queued += 1
        speaker.node.scheduleBuffer(frame, completionCallbackType: .dataPlayedBack) { [weak speaker] _ in
            DispatchQueue.main.async {
                if let speaker { speaker.queued = max(0, speaker.queued - 1) }
            }
        }
    }

    private func startAudio(capture: Bool) throws {
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1) else { return }
        audio = engine
        outputFormat = format
        if capture {
            let route = AVAudioSession.sharedInstance()
            originalCategory = (route.category, route.mode, route.categoryOptions)
            try route.setCategory(.playAndRecord, mode: .voiceChat, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
            try route.setActive(true)
            let input = engine.inputNode
            try? input.setVoiceProcessingEnabled(true)
            let source = input.outputFormat(forBus: 0)
            var error: Int32 = 0
            guard let converter = MicrophoneConverter(from: source, to: format),
                  let codec = opus_encoder_create(Int32(sampleRate), 1, OPUS_APPLICATION_VOIP, &error),
                  error == 0 else { throw NSError(domain: "TeamVoiceAudio", code: 1) }
            encoder = codec
            let generation = audioGeneration
            input.installTap(onBus: 0, bufferSize: 960, format: source) { [weak self] input, _ in
                let pcm = converter.samples(input)
                DispatchQueue.main.async { self?.record(pcm, generation: generation) }
            }
            inputTap = true
        }
        players = (0..<7).map { _ in
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            return node
        }
        engine.prepare()
        try engine.start()
        for node in players { node.play() }
    }

    private func record(_ samples: [Float], generation: Int) {
        guard generation == audioGeneration, UIApplication.shared.applicationState == .active,
              let grant, grant.mic, grant.micRevision > blockedMicRevision,
              let encoder, let session, let key, nextSequence < leaseEnd else { return }
        pcm.append(contentsOf: samples)
        while pcm.count >= frameSamples && nextSequence < leaseEnd {
            let input = Array(pcm.prefix(frameSamples))
            pcm.removeFirst(frameSamples)
            var encoded = [UInt8](repeating: 0, count: maxAudioPayload - 20)
            let written: Int32 = input.withUnsafeBufferPointer { samples in
                encoded.withUnsafeMutableBufferPointer { buffer in
                    guard let source = samples.baseAddress, let target = buffer.baseAddress else { return 0 }
                    return opus_encode_float(encoder, source, Int32(frameSamples), target, Int32(buffer.count))
                }
            }
            guard written > 0 else { continue }
            let sequence = nextSequence
            nextSequence += 1
            guard let iv = try? nonce(uid: grant.uid, sequence: sequence),
                  let sealed = try? ChaChaPoly.seal(Data(encoded.prefix(Int(written))), using: key, nonce: iv) else { continue }
            send(Data([3]) + session + littleEndian(sequence, count: 4) + sealed.ciphertext + sealed.tag)
        }
    }

    private func stopAudio() {
        audioGeneration += 1
        if inputTap { audio?.inputNode.removeTap(onBus: 0) }
        inputTap = false
        audio?.stop()
        for player in players { player.stop() }
        audio = nil
        players.removeAll()
        speakers.removeAll()
        outputFormat = nil
        pcm.removeAll(keepingCapacity: true)
        if let encoder { opus_encoder_destroy(encoder) }
        encoder = nil
        if let originalCategory {
            let route = AVAudioSession.sharedInstance()
            try? route.setCategory(originalCategory.0, mode: originalCategory.1, options: originalCategory.2)
            self.originalCategory = nil
        }
    }

    private func leave() {
        if let session { send(Data([7]) + session) }
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        endpointReady = false
        session = nil
        grant = nil
        key = nil
        sentToken = nil
        lastJoin = 0
        statusRequest = nil
        stopAudio()
    }
}

@_cdecl("CDRTeamVoiceStart")
public func cdrTeamVoiceStart() {
    DispatchQueue.main.async { TeamVoice.shared.start() }
}
