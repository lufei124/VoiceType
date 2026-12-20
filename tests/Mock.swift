import Foundation
import AVFoundation

private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    guard condition() else { fatalError("FAILED: " + name) }
}

private func buffer(_ n: Int, _ rate: Double = 16000, channels: AVAudioChannelCount = 1) -> AVAudioPCMBuffer {
    let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(n))!
    b.frameLength = AVAudioFrameCount(n)
    for ch in 0..<Int(channels) {
        for i in 0..<n { b.floatChannelData![ch][i] = i == n-1 ? 0.8 : 0.01 }
    }
    return b
}

private final class Mock: SpeechSocket {
    let registered = DispatchSemaphore(value: 0)
    let sent = DispatchSemaphore(value: 0)
    let closed = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var frames: [Data] = []
    var reader: ((Data?) -> Void)?
    var blockSend = false
    var held: ((Bool) -> Void)?
    var rejectSend = false
    func send(_ data: Data, completion: @escaping (Bool) -> Void) {
        if data[1] == 0x10 {
            check(data[2] == 0x11, "JSON gzip header")
            completion(true)
            return
        }
        lock.lock()
        frames.append(data)
        if blockSend { held = completion }
        lock.unlock()
        sent.signal()
        if !blockSend { completion(!rejectSend) }
    }
    func receive(_ completion: @escaping (Data?) -> Void) {
        lock.lock()
        reader = completion
        lock.unlock()
        registered.signal()
    }
    func push(_ data: Data?) {
        check(registered.wait(timeout: .now()+2) == .success, "reader registered")
        lock.lock()
        let cb = reader
        reader = nil
        lock.unlock()
        cb?(data)
    }
    func reply(_ text: String? = nil, last: Bool = false) {
        let obj = text.map { ["result": ["text": $0]] } ?? [:]
        let payload = try! JSONSerialization.data(withJSONObject: obj)
        push(DoubaoASR.frame(type: 9, flags: last ? 2 : 0, payload: payload))
    }
    func close() { closed.signal() }
    func ended() { check(closed.wait(timeout: .now()+2) == .success, "closed") }
    func packet() { check(sent.wait(timeout: .now()+2) == .success, "sent") }
    func verify(_ count: Int) {
        check(frames.count == (count+3199)/3200, "packet count")
        var all = Data()
        for (i, frame) in frames.enumerated() {
            let last = i == frames.count - 1
            check(frame[1] == (last ? 0x22 : 0x20), "unique end")
            let data = DoubaoASR.gunzip(Data(frame.dropFirst(8)))!
            check(last ? (1...6400).contains(data.count) : data.count == 6400, "packet length")
            all.append(data)
        }
        check(all.count == count*2, "sample count")
        check(all.suffix(2).withUnsafeBytes { $0.loadUnaligned(as: Int16.self) } > 20000, "last sample")
    }
}

private final class Fixture {
    let socket = Mock()
    let terminal = DispatchSemaphore(value: 0)
    let updated = DispatchSemaphore(value: 0)
    var captions: [String] = []
    var results: [String] = []
    lazy var stream = AudioStream(tailTimeout: 0.35, makeSocket: { [socket] in socket }) { [weak self] event in
        guard let self else { return }
        switch event {
        case .preview(let t): captions.append(t); updated.signal(); return
        case .final(let t): results.append(t)
        case .empty: results.append("empty")
        case .failed: results.append("failed")
        }
        terminal.signal()
    }
    init() { stream.start() }
    func expect(_ value: String) {
        check(terminal.wait(timeout: .now()+2) == .success, "terminal event")
        socket.ended()
        check(results == [value], "only expected result")
    }
}

@main enum Tests {
    static func main() {
        for n in [1, 800, 3199, 3200, 3201, 6400, 8901, 32000] {
            let f = Fixture()
            f.stream.append(buffer(n))
            f.stream.endAudio()
            f.stream.endAudio()
            f.socket.reply()
            for _ in 0..<((n+3199)/3200) { f.socket.packet() }
            f.socket.reply("finished", last: true)
            f.expect("finished")
            f.socket.verify(n)
        }
        print("PASS preconnect buffer, short press, exact/remainder, one final, last sample")
        do {
            let f = Fixture()
            f.stream.endAudio()
            f.expect("empty")
            check(f.socket.frames.isEmpty, "no empty transcription")
        }
        for rate in [16000, 44100, 48000] {
            let n = rate * 61 + 719
            let c = PCMConverter(buffer(1, Double(rate), channels: 2).format)!
            var remaining = n
            var bytes = 0
            while remaining > 0 {
                let len = min(1024, remaining)
                bytes += c.convert(buffer(len, Double(rate), channels: 2))!.count
                remaining -= len
            }
            bytes += c.convert(nil)!.count
            let delta = bytes/2 - Int((Double(n)*16000/Double(rate)).rounded())
            print("rate=\(rate) stereo 61s drift_samples=\(delta)")
            check(abs(delta) <= 1, "resampling drift")
        }
        print("PASS long continuous conversion")
        do {
            let f = Fixture()
            f.socket.blockSend = true
            f.socket.reply()
            f.stream.append(buffer(3800))
            f.socket.packet()
            f.socket.reply("draft")
            f.socket.reply("revision")
            for _ in 0..<2 { check(f.updated.wait(timeout: .now()+1) == .success, "parallel revision") }
            check(f.captions == ["draft","revision"], "full snapshots")
            f.stream.cancel()
            f.socket.ended()
            f.socket.held?(true)
            f.socket.reply("stale", last: true)
            check(f.terminal.wait(timeout: .now()+0.05) == .timedOut, "no canceled result")
            check(f.socket.frames.count == 1, "stop sending")
        }
        print("PASS concurrent preview, revisions, cancel during send and late result")
        for failure in ["disconnect","timeout","invalid","emptyFinal","missingFinal","cancel","send","earlyFinal"] {
            let f = Fixture()
            f.socket.rejectSend = failure == "send"
            f.socket.reply()
            f.socket.reply("partial")
            check(f.updated.wait(timeout:.now()+1) == .success, "preview")
            if failure == "earlyFinal" { f.socket.reply("early",last:true); f.expect("failed"); continue }
            f.stream.append(buffer(1500))
            f.stream.endAudio()
            f.socket.packet()
            switch failure {
            case "disconnect": f.socket.push(nil)
            case "invalid": f.socket.push(Data([0x11,0xf0,0,0,0,0,0,0]))
            case "emptyFinal": f.socket.reply("",last:true)
            case "missingFinal": f.socket.reply(nil,last:true)
            case "cancel":
                f.stream.cancel()
                f.socket.ended()
                f.socket.reply("late",last:true)
                check(f.terminal.wait(timeout:.now()+0.05) == .timedOut, "tail cancel")
                continue
            default: break
            }
            f.expect(failure == "emptyFinal" ? "empty" : "failed")
        }
        print("PASS disconnect, timeout, send and protocol error, partial never final, tail cancellation")
        do {
            let f = Fixture()
            f.stream.append(buffer(16000*9))
            f.expect("failed")
            check(f.socket.frames.isEmpty, "bounded backlog")
        }
        var gate = DeliveryGate()
        let a = gate.begin()
        check(!gate.claim(a,sameFocus:true), "no live paste")
        gate.release()
        let b = gate.begin()
        gate.release()
        check(!gate.claim(a,sameFocus:true), "old generation")
        check(!gate.claim(b,sameFocus:false), "focus moved")
        check(!gate.claim(b,sameFocus:true), "late refocus")
        let c = gate.begin()
        gate.release()
        check(gate.claim(c,sameFocus:true) && !gate.claim(c,sameFocus:true), "at most once")
        let d = gate.begin()
        gate.release()
        gate.cancel()
        check(!gate.claim(d,sameFocus:true), "cancel")
        print("PASS bounded backlog, session replacement, focus change, exactly once, canceled delivery")
    }
}
