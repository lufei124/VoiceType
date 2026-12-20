import AVFoundation
import Foundation
import os

// One stateful converter per utterance. Keep filter history across tap boundaries.
final class PCMConverter {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat
    init?(_ format: AVAudioFormat) {
        guard let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let c = AVAudioConverter(from: format, to: out) else { return nil }
        converter = c
        target = out
    }

    func convert(_ input: AVAudioPCMBuffer?) -> Data? {
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else { return nil }
        var supplied = false
        var data = Data()
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, flag in
                guard let input else { flag.pointee = .endOfStream; return nil }
                guard !supplied else { flag.pointee = .noDataNow; return nil }
                supplied = true
                flag.pointee = .haveData
                return input
            }
            guard error == nil, status != .error, let samples = output.int16ChannelData else { return nil }
            data.append(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
            if status != .haveData || output.frameLength == 0 { return data }
        }
    }
}

enum StreamEvent {
    case preview(String), final(String), failed, empty
}

// Only this queue mutates protocol state. Network operations never block it.
// The session owner additionally rejects callbacks from retired sessions on the main queue.
final class AudioStream {
    private let queue = DispatchQueue(label: "voicetype.stream", qos: .userInitiated)
    // Cancellation is visible immediately, including to work already ahead of close() in the queue.
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let slots = DispatchSemaphore(value: 64)
    private let makeSocket: () -> SpeechSocket?
    private let event: (StreamEvent) -> Void
    private let tailTimeout: TimeInterval
    private var socket: SpeechSocket?
    private var converter: PCMConverter?
    private var pcm = Data()
    private var ready = false
    private var sending = false
    private var released = false
    private var sentLast = false
    private var closed = false
    private var sendAfter: DispatchTime = .now()
    private var waiting = false
    private static let packet = 6400
    private static let limit = 8 * 32000

    init(tailTimeout: TimeInterval = 6, makeSocket: @escaping () -> SpeechSocket? = {
        guard let key = APIKeyStore.load() else { return nil }
        return DoubaoSocket(apiKey: key)
    }, event: @escaping (StreamEvent) -> Void) {
        self.makeSocket = makeSocket
        self.event = event
        self.tailTimeout = tailTimeout
    }

    func start() {
        queue.async { [self] in
            guard !self.stopped.withLock({ $0 }), self.socket == nil else { return }
            guard let socket = self.makeSocket(), let config = DoubaoASR.configuration() else {
                self.finish(.failed); return
            }
            guard !stopped.withLock({ $0 }) else { socket.close(); return }
            self.socket = socket
            socket.send(config) { [weak self] ok in
                self?.enqueue { stream in
                    guard ok else { stream.finish(.failed); return }
                    stream.readNext()
                }
            }
            self.queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, !self.ready else { return }
                self.finish(.failed)
            }
        }
    }

    private func enqueue(_ action: @escaping (AudioStream) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            action(self)
        }
    }

    // Tap buffers belong to AVAudioEngine. Copy only live samples and never wait on the audio thread.
    func append(_ input: AVAudioPCMBuffer) {
        guard input.frameLength > 0, !stopped.withLock({ $0 }) else { return }
        guard slots.wait(timeout: .now()) == .success else { enqueue { $0.finish(.failed) }; return }
        guard let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else {
            slots.signal(); enqueue { $0.finish(.failed) }; return
        }
        copy.frameLength = input.frameLength
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input.audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for i in src.indices {
            guard let from = src[i].mData, let to = dst[i].mData, src[i].mDataByteSize <= dst[i].mDataByteSize else {
                slots.signal(); enqueue { $0.finish(.failed) }; return
            }
            memcpy(to, from, Int(src[i].mDataByteSize))
        }
        queue.async {
            defer { self.slots.signal() }
            guard !self.stopped.withLock({ $0 }), !self.released else { return }
            if self.converter == nil { self.converter = PCMConverter(copy.format) }
            guard let bytes = self.converter?.convert(copy) else { self.finish(.failed); return }
            self.pcm.append(bytes)
            self.pump()
        }
    }

    func endAudio() {
        enqueue { s in
            guard !s.released else { return }
            s.released = true
            if let converter = s.converter {
                guard let tail = converter.convert(nil) else { s.finish(.failed); return }
                s.pcm.append(tail)
                s.converter = nil
            }
            guard !s.pcm.isEmpty else { s.finish(.empty); return }
            s.pump()
            s.queue.asyncAfter(deadline: .now() + s.tailTimeout) { [weak s] in s?.finish(.failed) }
        }
    }

    func cancel() {
        stopped.withLock { $0 = true }
        queue.async { self.finish(nil) }
    }

    private func readNext() {
        socket?.receive { [weak self] data in
            self?.enqueue { s in
                guard let data, let msg = DoubaoASR.parse(data) else { s.finish(.failed); return }
                if msg.last {
                    guard s.sentLast else { s.finish(.failed); return }
                    guard let text = msg.text?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                        s.finish(.failed); return
                    }
                    s.finish(text.isEmpty ? .empty : .final(text))
                    return
                }
                if let text = msg.text { s.event(.preview(text)) }
                s.ready = true
                s.readNext()
                s.pump()
            }
        }
    }

    private func pump() {
        guard pcm.count <= Self.limit else { finish(.failed); return }
        guard !stopped.withLock({ $0 }), ready, !sending, !sentLast, let socket else { return }
        // Keep a nonempty tail even at an exact packet boundary. The next tap releases a full packet.
        guard released || pcm.count > Self.packet else { return }
        if !released, DispatchTime.now() < sendAfter {
            if !waiting {
                waiting = true
                queue.asyncAfter(deadline: sendAfter) { [weak self] in
                    self?.waiting = false
                    self?.pump()
                }
            }
            return
        }
        let count = min(pcm.count, Self.packet)
        let chunk = Data(pcm.prefix(count))
        pcm.removeFirst(count)
        sentLast = released && pcm.isEmpty
        sending = true
        // Input normally supplies 200 ms per packet. Catch up gradually after a slow handshake.
        sendAfter = .now() + .milliseconds(100)
        socket.send(DoubaoASR.frame(type: 2, flags: sentLast ? 2 : 0, payload: chunk)) { [weak self] ok in
            self?.enqueue { s in
                guard ok else { s.finish(.failed); return }
                s.sending = false
                s.pump()
            }
        }
    }

    private func finish(_ result: StreamEvent?) {
        guard !closed else { return }
        closed = true
        let cancelled = stopped.withLock { value in
            let previous = value
            value = true
            return previous
        }
        socket?.close()
        socket = nil
        converter = nil
        pcm = Data()
        if !cancelled, let result { event(result) }
    }
}
