import Foundation
import Security
import zlib

protocol SpeechSocket: AnyObject {
    func send(_ data: Data, completion: @escaping (Bool) -> Void)
    func receive(_ completion: @escaping (Data?) -> Void)
    func close()
}

final class DoubaoSocket: SpeechSocket {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask

    init(apiKey: String) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
        var request = URLRequest(url: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!)
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue("volc.seedasr.sauc.duration", forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")
        request.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")
        socket = session.webSocketTask(with: request)
        socket.resume()
    }

    func send(_ data: Data, completion: @escaping (Bool) -> Void) {
        socket.send(.data(data)) { completion($0 == nil) }
    }

    func receive(_ completion: @escaping (Data?) -> Void) {
        socket.receive { outcome in
            guard case .success(.data(let data)) = outcome else { completion(nil); return }
            completion(data)
        }
    }

    func close() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

enum DoubaoASR {
    static func configuration() -> Data? {
        let payload: [String: Any] = [
            "user": ["uid": "voicetype"],
            "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1],
            "request": ["model_name": "bigmodel", "enable_itn": true, "enable_punc": true,
                        "result_type": "full", "show_utterances": true],
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return frame(type: 1, flags: 0, payload: json)
    }

    static func frame(type: UInt8, flags: UInt8, payload: Data) -> Data {
        let compressed = gzip(payload)
        let body = compressed ?? payload
        let encoding: UInt8 = (type == 2 ? 0 : 0x10) | (compressed == nil ? 0 : 1)
        var out = Data([0x11, (type << 4) | flags, encoding, 0])
        var size = UInt32(body.count).bigEndian
        out.append(Data(bytes: &size, count: 4))
        out.append(body)
        return out
    }

    struct Message {
        let text: String?
        let last: Bool
    }

    static func parse(_ data: Data) -> Message? {
        guard data.count >= 8, data[0] == 0x11, data[1] >> 4 == 9 else { return nil }
        let flags = data[1] & 15
        var offset = 4
        var seq: Int32 = 0
        if flags & 1 != 0 {
            seq = Int32(bitPattern: readU32(data, offset))
            offset += 4
        }
        // An optional event number follows the sequence when bit 3 is set.
        if flags & 8 != 0 { offset += 4 }
        guard data.count >= offset + 4 else { return nil }
        let size = Int(readU32(data, offset))
        offset += 4
        guard data.count == offset + size else { return nil }
        var payload = data.subdata(in: offset..<data.count)
        if data[2] & 15 == 1 {
            guard let plain = gunzip(payload) else { return nil }
            payload = plain
        }
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              (obj["error"] == nil), [0, 1000, 20000000].contains(obj["code"] as? Int ?? 0) else { return nil }
        let result = obj["result"] as? [String: Any]
        return Message(text: result?["text"] as? String, last: (flags & 2) != 0 || seq < 0)
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
    }

    private static func gzip(_ data: Data) -> Data? { deflate(data, window: 15 + 16) }
    static func gunzip(_ data: Data) -> Data? { inflate(data, window: 15 + 16) }

    private static func deflate(_ data: Data, window: Int32) -> Data? {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, window, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        return process(data, stream: &stream, finish: true) { strm, flush in zlib.deflate(strm, flush) }
    }

    private static func inflate(_ data: Data, window: Int32) -> Data? {
        var stream = z_stream()
        guard inflateInit2_(&stream, window, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        return process(data, stream: &stream, finish: false) { strm, _ in zlib.inflate(strm, Z_NO_FLUSH) }
    }

    private static func process(_ data: Data, stream: inout z_stream, finish: Bool, step: (UnsafeMutablePointer<z_stream>, Int32) -> Int32) -> Data? {
        var output = Data()
        let chunk = 16_384
        var status: Int32 = Z_OK
        data.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            var buffer = [UInt8](repeating: 0, count: chunk)
            repeat {
                let produced: Int = buffer.withUnsafeMutableBytes { buf in
                    stream.next_out = buf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunk)
                    status = step(&stream, finish ? Z_FINISH : Z_NO_FLUSH)
                    return chunk - Int(stream.avail_out)
                }
                if output.count + produced > 8 * 1024 * 1024 { status = Z_DATA_ERROR; break }
                if produced > 0 { output.append(buffer, count: produced) }
            } while status == Z_OK
        }
        return (status == Z_STREAM_END || (!finish && status == Z_OK)) ? output : nil
    }
}

enum APIKeyStore {
    private static let service = "io.github.lufei124.VoiceType"
    private static let account = "doubao"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else { return nil }
        return key
    }

    static func save(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status != errSecItemNotFound { return status == errSecSuccess }
        var add = query
        add[kSecValueData as String] = data
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
