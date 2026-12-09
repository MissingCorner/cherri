import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// Sound for a shared meeting. The host mixes what its speaker plays — the
/// meeting and the dubbed translation — with its own microphone, encodes
/// that as Opus and sends it down the same links as the transcript
/// (`MeetingShare`); a viewer decodes and plays it.
///
/// Audio frames are binary and travel beside the JSON ones. They are never
/// queued behind a slow link: a frame that can't go out now is dropped, so
/// a viewer falls silent for a moment instead of drifting behind.

// MARK: - Wire format

enum ShareAudioWire {
    /// First byte of an audio frame. Everything else on a link is JSON,
    /// which starts with "{".
    static let marker: UInt8 = 0x01
    /// Opus, 48 kHz mono, 20 ms packets.
    static let opus: UInt8 = 1

    static let sampleRate = 48000.0
    static let packetSamples = 960
    /// 60 ms of sound per frame: few enough messages for the relay, short
    /// enough to stay conversational.
    static let packetsPerFrame = 3
    static let bitRate = 32000

    static func isAudio(_ data: Data) -> Bool { data.first == marker }

    /// marker, codec, then each packet behind its 16-bit length.
    static func pack(_ packets: [Data]) -> Data {
        var frame = Data([marker, opus])
        for packet in packets {
            frame.append(UInt8(packet.count >> 8))
            frame.append(UInt8(packet.count & 0xff))
            frame.append(packet)
        }
        return frame
    }

    /// Empty for anything that isn't a well-formed frame of a known codec.
    static func unpack(_ frame: Data) -> [Data] {
        let bytes = [UInt8](frame)
        guard bytes.count > 2, bytes[0] == marker, bytes[1] == opus else { return [] }
        var packets: [Data] = []
        var at = 2
        while at + 2 <= bytes.count {
            let length = Int(bytes[at]) << 8 | Int(bytes[at + 1])
            at += 2
            guard length > 0, at + length <= bytes.count else { return [] }
            packets.append(Data(bytes[at..<at + length]))
            at += length
        }
        // Anything left over means the frame was cut short.
        return at == bytes.count ? packets : []
    }
}

// MARK: - Opus

private func opusFormats() -> (pcm: AVAudioFormat, opus: AVAudioFormat)? {
    var description = AudioStreamBasicDescription(
        mSampleRate: ShareAudioWire.sampleRate,
        mFormatID: kAudioFormatOpus,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: UInt32(ShareAudioWire.packetSamples),
        mBytesPerFrame: 0,
        mChannelsPerFrame: 1,
        mBitsPerChannel: 0,
        mReserved: 0)
    guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: ShareAudioWire.sampleRate,
                                  channels: 1, interleaved: false),
          let opus = AVAudioFormat(streamDescription: &description) else { return nil }
    return (pcm, opus)
}

/// Mono 48 kHz float in, Opus packets out. Not thread-safe.
final class OpusEncoder {
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let opus: AVAudioFormat

    init?() {
        guard let formats = opusFormats(),
              let converter = AVAudioConverter(from: formats.pcm, to: formats.opus),
              let input = AVAudioPCMBuffer(pcmFormat: formats.pcm,
                                           frameCapacity: AVAudioFrameCount(ShareAudioWire.packetSamples)) else {
            return nil
        }
        converter.bitRate = ShareAudioWire.bitRate
        self.converter = converter
        self.input = input
        opus = formats.opus
    }

    /// Encodes exactly `ShareAudioWire.packetSamples` samples.
    func encode(_ samples: UnsafePointer<Float>) -> [Data] {
        guard let channel = input.floatChannelData?[0] else { return [] }
        channel.update(from: samples, count: ShareAudioWire.packetSamples)
        input.frameLength = AVAudioFrameCount(ShareAudioWire.packetSamples)

        let output = AVAudioCompressedBuffer(format: opus, packetCapacity: 4,
                                             maximumPacketSize: converter.maximumOutputPacketSize)
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { [input] _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, output.packetCount > 0, let descriptions = output.packetDescriptions else { return [] }
        return (0..<Int(output.packetCount)).map { index in
            let packet = descriptions[index]
            return Data(bytes: output.data + Int(packet.mStartOffset), count: Int(packet.mDataByteSize))
        }
    }
}

/// Opus packets in, mono 48 kHz float out. Not thread-safe.
final class OpusDecoder {
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private let opus: AVAudioFormat

    init?() {
        guard let formats = opusFormats(),
              let converter = AVAudioConverter(from: formats.opus, to: formats.pcm),
              let output = AVAudioPCMBuffer(pcmFormat: formats.pcm, frameCapacity: 4096) else { return nil }
        self.converter = converter
        self.output = output
        opus = formats.opus
    }

    func decode(_ packet: Data) -> [Float] {
        guard !packet.isEmpty else { return [] }
        let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))

        output.frameLength = 0
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

// MARK: - Host: mix, encode, send

/// Collects the host's two sound sources from their audio threads and
/// turns them into audio frames on its own queue.
///
/// The speaker feed is the clock: it runs for as long as a session does.
/// The microphone is mixed in as it arrives, behind a small cushion that
/// absorbs the two devices not ticking together.
final class ShareAudioSender: @unchecked Sendable {
    /// A frame ready for the viewers. Called on the sender's own queue; set
    /// once, before the first `setActive(true)`.
    var onFrame: ((Data) -> Void)?

    private let queue = DispatchQueue(label: "cherri.share.audio.send", qos: .userInitiated)
    private let program = FloatRingBuffer(capacity: 192_000)
    private let voice = FloatRingBuffer(capacity: 192_000)

    private var lock = os_unfair_lock_s()
    private var active = false
    private var programRate = ShareAudioWire.sampleRate
    private var voiceRate = ShareAudioWire.sampleRate

    // Owned by `queue`.
    private var timer: DispatchSourceTimer?
    private var encoder: OpusEncoder?
    private var programResampler: (rate: Double, resampler: StreamResampler)?
    private var voiceResampler: (rate: Double, resampler: StreamResampler)?
    private var scratch = [Float](repeating: 0, count: 48_000)
    private var voiceQueue: [Float] = []
    private var voicePrimed = false
    private var mix: [Float] = []
    private var packets: [Data] = []
    private var idleTicks = 0

    /// Microphone held back before mixing, and the most allowed to pile up.
    private static let voiceCushion = Int(ShareAudioWire.sampleRate * 0.04)
    private static let voiceLimit = Int(ShareAudioWire.sampleRate * 0.25)

    /// On while there is someone to send to. Off costs the audio threads
    /// one lock each.
    func setActive(_ on: Bool) {
        os_unfair_lock_lock(&lock)
        let was = active
        active = on
        os_unfair_lock_unlock(&lock)
        guard was != on else { return }
        queue.async { [self] in
            if on { begin() } else { end() }
        }
    }

    /// What the host's speaker is playing. Called on its audio thread.
    func pushProgram(_ samples: UnsafePointer<Float>, count: Int, rate: Double) {
        os_unfair_lock_lock(&lock)
        let on = active
        if on { programRate = rate }
        os_unfair_lock_unlock(&lock)
        if on { program.write(samples, count: count) }
    }

    /// The host's microphone. Called on its audio thread.
    func pushVoice(_ samples: UnsafePointer<Float>, count: Int, rate: Double) {
        os_unfair_lock_lock(&lock)
        let on = active
        if on { voiceRate = rate }
        os_unfair_lock_unlock(&lock)
        if on { voice.write(samples, count: count) }
    }

    private func begin() {
        clear()
        encoder = OpusEncoder()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.pump() }
        self.timer?.cancel()
        self.timer = timer
        timer.resume()
    }

    private func end() {
        timer?.cancel()
        timer = nil
        encoder = nil
        clear()
    }

    private func clear() {
        program.reset()
        voice.reset()
        programResampler = nil
        voiceResampler = nil
        voiceQueue.removeAll()
        voicePrimed = false
        mix.removeAll()
        packets.removeAll()
        idleTicks = 0
    }

    /// Everything waiting in `ring`, at 48 kHz.
    private func drain(_ ring: FloatRingBuffer, rate: Double,
                       through held: inout (rate: Double, resampler: StreamResampler)?) -> [Float] {
        var samples: [Float] = []
        while true {
            let count = min(ring.availableToRead, scratch.count)
            guard count > 0 else { break }
            scratch.withUnsafeMutableBufferPointer { buffer in
                let got = ring.read(into: buffer.baseAddress!, count: count)
                samples.append(contentsOf: UnsafeBufferPointer(start: buffer.baseAddress!, count: got))
            }
        }
        guard !samples.isEmpty, rate != ShareAudioWire.sampleRate else { return samples }
        if held?.rate != rate {
            held = (rate, StreamResampler(sourceRate: rate, targetRate: ShareAudioWire.sampleRate))
        }
        return held?.resampler.process(samples) ?? samples
    }

    private func pump() {
        guard let encoder else { return }
        os_unfair_lock_lock(&lock)
        let programRate = programRate
        let voiceRate = voiceRate
        os_unfair_lock_unlock(&lock)

        var heard = drain(program, rate: programRate, through: &programResampler)
        voiceQueue.append(contentsOf: drain(voice, rate: voiceRate, through: &voiceResampler))

        guard !heard.isEmpty else {
            // The session stopped: send what is left, then start clean.
            idleTicks += 1
            if idleTicks == 10 {
                emit()
                voiceQueue.removeAll()
                voicePrimed = false
                mix.removeAll()
            }
            return
        }
        idleTicks = 0

        if !voicePrimed, voiceQueue.count >= Self.voiceCushion { voicePrimed = true }
        if voicePrimed {
            let count = min(heard.count, voiceQueue.count)
            for index in 0..<count { heard[index] += voiceQueue[index] }
            voiceQueue.removeFirst(count)
            // Ran dry (muted, or the mic fell behind): build the cushion again.
            if count < heard.count { voicePrimed = false }
        }
        if voiceQueue.count > Self.voiceLimit {
            voiceQueue.removeFirst(voiceQueue.count - Self.voiceCushion)
        }
        for index in heard.indices { heard[index] = max(-1, min(1, heard[index])) }
        mix.append(contentsOf: heard)

        var used = 0
        mix.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while used + ShareAudioWire.packetSamples <= buffer.count {
                packets.append(contentsOf: encoder.encode(base + used))
                used += ShareAudioWire.packetSamples
                if packets.count >= ShareAudioWire.packetsPerFrame { emit() }
            }
        }
        mix.removeFirst(used)
    }

    private func emit() {
        guard !packets.isEmpty else { return }
        onFrame?(ShareAudioWire.pack(packets))
        packets.removeAll(keepingCapacity: true)
    }
}

// MARK: - Viewer: decode, buffer, play

/// Sound waiting to be played. It arrives in bursts over a network, so
/// playback runs a little behind — and further behind after the link
/// stutters. `write` and `render` may be called from different threads;
/// `reset` only while nothing is rendering.
final class PlayoutBuffer {
    private let ring = FloatRingBuffer(capacity: 384_000)

    // Owned by the rendering thread between resets.
    private var rate = ShareAudioWire.sampleRate
    private var playing = false
    private var hasPlayed = false
    private var silentSamples = 0
    private var target = 0

    /// Held before playing: to start with, each step up, and at most.
    private static let startDelay = 0.15
    private static let delayStep = 0.06
    private static let longestDelay = 0.5
    /// This far past the target, playback skips ahead.
    private static let slack = 0.5

    /// Seconds of sound held back before playing, as of now.
    var delay: Double { Double(target) / rate }

    func reset(rate: Double) {
        ring.reset()
        self.rate = rate
        target = Int(rate * Self.startDelay)
        playing = false
        hasPlayed = false
        silentSamples = 0
    }

    func clear() {
        ring.reset()
    }

    func write(_ samples: [Float]) {
        ring.write(samples)
    }

    /// Fills `out` with the next `frames` samples, or silence while
    /// (re)filling.
    func render(_ out: UnsafeMutablePointer<Float>, _ frames: Int) {
        let available = ring.availableToRead
        if !playing {
            guard available >= target else {
                silentSamples += frames
                out.update(repeating: 0, count: frames)
                return
            }
            // Back within a second: the network stuttered rather than the
            // host going quiet, so keep more in hand from now on.
            if hasPlayed, silentSamples < Int(rate) {
                target = min(target + Int(rate * Self.delayStep), Int(rate * Self.longestDelay))
            }
            playing = true
            hasPlayed = true
        }
        // A burst after a stall would leave us permanently late: skip ahead.
        if available > target + Int(rate * Self.slack) {
            ring.discard(available - target)
        }
        if ring.read(into: out, count: frames) < frames {
            playing = false
            silentSamples = 0
        }
    }
}

/// Plays the host's audio frames on an output device.
final class ShareAudioPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cherri.share.audio.play", qos: .userInitiated)
    private let buffer = PlayoutBuffer()

    private var lock = os_unfair_lock_s()
    private var listening = false
    private var preferredUID = ""

    // Owned by `queue`.
    private var decoder: OpusDecoder?
    private var unit: PlaybackUnit?
    private var unitDevice: AudioDeviceID = 0
    private var resampler: StreamResampler?
    private var lastFrame = Date.distantPast
    private var retryAfter = Date.distantPast
    private var watchdog: DispatchSourceTimer?

    /// With nothing arriving for this long, the output device is let go.
    private static let idleLimit: TimeInterval = 3

    /// Whether to play what arrives. Off stops the output at once.
    func setListening(_ on: Bool) {
        os_unfair_lock_lock(&lock)
        let was = listening
        listening = on
        os_unfair_lock_unlock(&lock)
        guard was != on, !on else { return }
        queue.async { [self] in stopUnit() }
    }

    /// Where to play, by device UID; empty for the system's default output.
    func setOutputDevice(uid: String) {
        os_unfair_lock_lock(&lock)
        preferredUID = uid
        os_unfair_lock_unlock(&lock)
    }

    /// An audio frame from the host. Safe from any thread.
    func receive(_ frame: Data) {
        guard isListening else { return }
        queue.async { [self] in play(frame) }
    }

    private var isListening: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return listening
    }

    private func outputDevice() -> AudioDeviceID? {
        os_unfair_lock_lock(&lock)
        let preferred = preferredUID
        os_unfair_lock_unlock(&lock)
        if !preferred.isEmpty, let device = AudioDevices.deviceID(forUID: preferred) { return device }
        // Never Cherri's own virtual devices: that would feed a meeting app.
        guard let fallback = AudioDevices.defaultDevice(input: false),
              AudioDevices.info(for: fallback)?.isVirtualInterpreter != true else { return nil }
        return fallback
    }

    private func play(_ frame: Data) {
        guard isListening else { return }
        let packets = ShareAudioWire.unpack(frame)
        guard !packets.isEmpty else { return }
        lastFrame = Date()
        if unit == nil { startUnit() }
        guard unit != nil, let decoder else { return }
        for packet in packets {
            let samples = decoder.decode(packet)
            guard !samples.isEmpty else { continue }
            buffer.write(resampler?.process(samples) ?? samples)
        }
    }

    private func startUnit() {
        guard Date() >= retryAfter, let device = outputDevice(), let decoder = OpusDecoder() else { return }
        let unit = PlaybackUnit(deviceID: device)
        let deviceRate = AudioDevices.nominalSampleRate(device)
        buffer.reset(rate: deviceRate)
        unit.renderMono = { [buffer] out, frames in buffer.render(out, frames) }
        do {
            try unit.start()
        } catch {
            unit.stop()
            // Don't hammer a device that won't open.
            retryAfter = Date().addingTimeInterval(5)
            return
        }
        self.unit = unit
        self.decoder = decoder
        unitDevice = device
        resampler = deviceRate == ShareAudioWire.sampleRate
            ? nil : StreamResampler(sourceRate: ShareAudioWire.sampleRate, targetRate: deviceRate)

        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { [weak self] in self?.check() }
        self.watchdog = watchdog
        watchdog.resume()
    }

    private func stopUnit() {
        watchdog?.cancel()
        watchdog = nil
        unit?.stop()
        unit = nil
        decoder = nil
        resampler = nil
        buffer.clear()
    }

    /// Lets the output go when the host falls silent, and follows a change
    /// of output device.
    private func check() {
        guard unit != nil else { return }
        if Date().timeIntervalSince(lastFrame) > Self.idleLimit {
            stopUnit()
        } else if let device = outputDevice(), device != unitDevice {
            stopUnit()
            startUnit()
        }
    }
}
