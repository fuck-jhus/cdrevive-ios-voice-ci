import AVFoundation
import CryptoKit
import Foundation
import Network
import UIKit

private let sampleRate = 48_000
private let frameSamples = 960
private let maxAudioPayload = 512

// Team room ("t:" / "b:") and, in battle royale rounds, the proximity room ("p:") of the same grant, like the
// Android app (com.cubex.cdrevive.voice): the relay sends proximity audio as 0x08 uid gain payload.
private struct VoiceGrant: Decodable {
    struct Lease: Decodable {
        let first: UInt64
        let end: UInt64
    }

    struct Proximity: Decodable {
        let room: String
        let token: String
        let key: String
    }

    let schema: Int
    let pid: Int32
    let uid: UInt64
    let room: String?
    let host: String
    let port: UInt16
    let token: String?
    let key: String?
    let prox: Proximity?
    let received: TimeInterval
    let mic: Bool
    let speaker: Bool
    let micRevision: Int
    let sequence: Lease?
    // 5750.64, the CDRevive voice panel of the Android app: volume 0-200 %, players muted for you, push to talk
    // (talk is false while the TALK button is up). All optional: older game scripts leave them out.
    let volume: Int?
    let muted: [UInt64]?
    let talk: Bool?

    private enum CodingKeys: String, CodingKey {
        case schema, pid, uid, room, host, port, token, key, prox, received, mic, speaker, sequence, volume, muted, talk
        case micRevision = "mic_revision"
    }

    var gain: Float { Float(max(0, min(200, volume ?? 100))) / 100 }

    /** the rooms this grant can join: (room, token, key, proximity) */
    var rooms: [(String, String, String, Bool)] {
        var out: [(String, String, String, Bool)] = []
        if let room, let token, let key, room.hasPrefix("t:") || room.hasPrefix("b:"),
           !token.isEmpty, token.utf8.count < 512 {
            out.append((room, token, key, false))
        }
        if let prox, prox.room.hasPrefix("p:"), !prox.token.isEmpty, prox.token.utf8.count < 512 {
            out.append((prox.room, prox.token, prox.key, true))
        }
        return out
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
    var heard: TimeInterval = 0

    init?(node: AVAudioPlayerNode) {
        var status: Int32 = 0
        guard let decoder = opus_decoder_create(Int32(sampleRate), 1, &status), status == 0 else { return nil }
        self.node = node
        self.decoder = decoder
    }

    deinit { opus_decoder_destroy(decoder) }
}

/** One relay session: the team room or the proximity room (own UDP socket, so each join answer is unambiguous). */
@MainActor
private final class Link {
    let room: String
    let host: String
    let port: UInt16
    let keyText: String
    let key: SymmetricKey
    let proximity: Bool
    var token: String
    private var connection: NWConnection?
    private var endpointReady = false
    private(set) var session: Data?
    private var lastJoin: TimeInterval = 0
    private var lastPing: TimeInterval = 0
    private var lastReply: TimeInterval = 0
    private var sentToken: String?
    private let audio: @MainActor (Data, Int, UInt64, UInt64, Float, SymmetricKey) -> Void
    private let failed: @MainActor (Link) -> Void

    init?(room: String, host: String, port: UInt16, token: String, keyText: String, proximity: Bool,
          audio: @escaping @MainActor (Data, Int, UInt64, UInt64, Float, SymmetricKey) -> Void,
          failed: @escaping @MainActor (Link) -> Void) {
        guard let bytes = Data(base64Encoded: keyText), bytes.count == 32,
              let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
        self.room = room
        self.host = host
        self.port = port
        self.keyText = keyText
        self.key = SymmetricKey(data: bytes)
        self.proximity = proximity
        self.token = token
        self.audio = audio
        self.failed = failed
        let wire = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .udp)
        connection = wire
        wire.stateUpdateHandler = { [weak self, weak wire] state in
            DispatchQueue.main.async {
                guard let self, let wire, self.connection === wire else { return }
                switch state {
                case .ready:
                    self.endpointReady = true
                    self.receive(wire)
                case .failed:
                    self.failed(self)
                default:
                    break
                }
            }
        }
        wire.start(queue: .main)
    }

    func matches(room: String, host: String, port: UInt16, keyText: String) -> Bool {
        self.room == room && self.host == host && self.port == port && self.keyText == keyText
    }

    func tick(_ now: TimeInterval) {
        guard endpointReady else { return }
        if session != nil && now - lastReply > 12 {
            session = nil
            sentToken = nil
        }
        if (session == nil || sentToken != token) && now - lastJoin >= 2 {
            send(Data([1]) + Data(token.utf8))
            lastJoin = now
            sentToken = token
        }
        if let session, now - lastPing >= 3 {
            send(Data([5]) + session)
            lastPing = now
        }
    }

    func sendAudio(uid: UInt64, sequence: UInt64, opus: Data) {
        guard let session, let iv = try? nonce(uid: uid, sequence: sequence),
              let sealed = try? ChaChaPoly.seal(opus, using: key, nonce: iv) else { return }
        send(Data([3]) + session + littleEndian(sequence, count: 4) + sealed.ciphertext + sealed.tag)
    }

    func close() {
        if let session { send(Data([7]) + session) }
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        endpointReady = false
        session = nil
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
                else { self.failed(self) }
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
        case 4 where !proximity && (30...(9 + maxAudioPayload)).contains(packet.count):
            guard session != nil else { return }
            audio(packet, 13, word(packet, offset: 1, count: 8), word(packet, offset: 9, count: 4), 1, key)
        case 8 where proximity && (31...(10 + maxAudioPayload)).contains(packet.count):
            guard session != nil else { return }
            let gain = Float(packet[packet.startIndex + 9]) / 255
            guard gain > 0 else { return }
            audio(packet, 14, word(packet, offset: 1, count: 8), word(packet, offset: 10, count: 4), gain, key)
        default:
            break
        }
    }
}

@MainActor
private final class TeamVoice {
    static let shared = TeamVoice()
    private var timer: Timer?
    private var grant: VoiceGrant?
    private var links: [Link] = []
    private var sequenceUID: UInt64?
    private var nextSequence: UInt64 = 0
    private var leaseEnd: UInt64 = 0
    private var statusWritten: Data?
    private var lastSent: TimeInterval = 0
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

    private var connected: Bool { links.contains { $0.session != nil } }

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
        guard let raw = try? file.read(upToCount: 16385), raw.count <= 16384,
              let value = try? JSONDecoder().decode(VoiceGrant.self, from: raw) else { return nil }
        let age = Date().timeIntervalSince1970 - value.received
        guard value.schema == 1, value.pid == ProcessInfo.processInfo.processIdentifier,
              value.uid > 0, value.port > 0, !value.host.isEmpty, value.host.utf8.count <= 253,
              !value.rooms.isEmpty, age >= -1, age <= 34, value.mic || value.speaker else { return nil }
        return value
    }

    /** keep one link per room of the grant; a room that changed (or went away) is left */
    private func syncLinks(_ current: VoiceGrant) {
        let wanted = current.rooms
        var kept: [Link] = []
        for link in links {
            if let room = wanted.first(where: { link.matches(room: $0.0, host: current.host, port: current.port, keyText: $0.2) }) {
                link.token = room.1
                kept.append(link)
            } else {
                link.close()
            }
        }
        for room in wanted where !kept.contains(where: { $0.room == room.0 }) {
            let link = Link(room: room.0, host: current.host, port: current.port, token: room.1, keyText: room.2,
                            proximity: room.3,
                            audio: { packet, offset, uid, sequence, gain, key in
                                TeamVoice.shared.play(packet, offset: offset, uid: uid, sequence: sequence, gain: gain, key: key)
                            },
                            failed: { link in TeamVoice.shared.drop(link) })
            if let link { kept.append(link) }
        }
        links = kept
    }

    private func drop(_ link: Link) {
        link.close()
        links.removeAll { $0 === link }
    }

    private func tick() {
        guard UIApplication.shared.applicationState == .active else { return }
        guard let current = readGrant() else {
            if !links.isEmpty || audio != nil { leave() }
            setStatus(false, now: ProcessInfo.processInfo.systemUptime)
            return
        }
        if grant?.uid != current.uid { leave() }
        syncLinks(current)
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
        let now = ProcessInfo.processInfo.systemUptime
        setStatus(wantMicrophone && leaseEnd < nextSequence + 1100, now: now)
        for link in links { link.tick(now) }

        if wantMicrophone && connected { askForMicrophone(revision: current.micRevision) }
        let capture = wantMicrophone && permissionGranted && connected && nextSequence < leaseEnd
        let playing = current.speaker && connected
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

    /** status.json for the game script: sequence lease request, plus the voice panel's state (who is speaking) */
    private func setStatus(_ needSequence: Bool, now: TimeInterval) {
        let speaking = speakers.filter { now - $0.value.heard < 0.5 }.map { String($0.key) }.sorted()
        let contents: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "need_sequence": needSequence,
                                       "connected": connected, "nearby": links.contains { $0.proximity && $0.session != nil },
                                       "transmitting": now - lastSent < 0.5, "speaking": speaking,
                                       "microphone": permissionGranted || permissionPending || requestedMicRevision < 0]
        guard let data = try? JSONSerialization.data(withJSONObject: contents, options: .sortedKeys),
              data != statusWritten else { return }
        do {
            try data.write(to: folder.appendingPathComponent("status.json"), options: .atomic)
            statusWritten = data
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

    /** a speaker for this player: a free player node, else the one that has been quiet the longest (> 1 s) */
    private func speaker(for uid: UInt64, now: TimeInterval) -> Speaker? {
        if let known = speakers[uid] { return known }
        if speakers.count < players.count, let new = Speaker(node: players[speakers.count]) {
            speakers[uid] = new
            return new
        }
        guard let oldest = speakers.min(by: { $0.value.heard < $1.value.heard }), now - oldest.value.heard > 1,
              let new = Speaker(node: oldest.value.node) else { return nil }
        let old = oldest.value
        speakers[oldest.key] = nil
        old.node.stop()
        old.node.play()
        speakers[uid] = new
        return new
    }

    private func play(_ packet: Data, offset: Int, uid: UInt64, sequence: UInt64, gain: Float, key: SymmetricKey) {
        guard let grant, grant.speaker, uid > 0, uid != grant.uid, !(grant.muted ?? []).contains(uid),
              let format = outputFormat,
              let iv = try? nonce(uid: uid, sequence: sequence),
              let box = try? ChaChaPoly.SealedBox(nonce: iv, ciphertext: packet.dropFirst(offset).dropLast(16),
                                                  tag: packet.suffix(16)),
              let clear = try? ChaChaPoly.open(box, using: key) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let speaker = speaker(for: uid, now: now) else { return }
        guard speaker.queued < 6, speaker.lastSequence.map({ sequence > $0 }) ?? true,
              let frame = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 5760),
              let pcm = frame.floatChannelData?[0] else { return }
        let written: Int32 = clear.withUnsafeBytes { bytes in
            guard let data = bytes.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return opus_decode_float(speaker.decoder, data, Int32(clear.count), pcm, 5760, 0)
        }
        guard written > 0 else { return }
        let level = gain * grant.gain
        if level != 1 {
            for index in 0..<Int(written) { pcm[index] = max(-1, min(1, pcm[index] * level)) }
        }
        frame.frameLength = AVAudioFrameCount(written)
        speaker.lastSequence = sequence
        speaker.heard = now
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
        players = (0..<10).map { _ in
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
              let encoder, connected, nextSequence < leaseEnd else { return }
        guard grant.talk != false else {
            pcm.removeAll(keepingCapacity: true)    // push to talk: TALK is up
            return
        }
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
            // one sequence number for both rooms: each room has its own key, so no nonce repeats under one key
            let opus = Data(encoded.prefix(Int(written)))
            for link in links { link.sendAudio(uid: grant.uid, sequence: sequence, opus: opus) }
            lastSent = ProcessInfo.processInfo.systemUptime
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
        for link in links { link.close() }
        links.removeAll()
        grant = nil
        stopAudio()
    }
}

@_cdecl("CDRTeamVoiceStart")
public func cdrTeamVoiceStart() {
    DispatchQueue.main.async { TeamVoice.shared.start() }
}
