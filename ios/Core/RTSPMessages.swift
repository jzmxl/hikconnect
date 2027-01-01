import Foundation

struct RTSPResponse: Equatable {
    var status: Int
    var headers: [(name: String, value: String)]
    var body: String

    func all(_ name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
    subscript(_ name: String) -> String? { all(name).first }

    static func == (a: Self, b: Self) -> Bool {
        a.status == b.status && a.body == b.body && a.headers.elementsEqual(b.headers, by: ==)
    }
}

/// Splits what arrives on an RTSP connection into replies and media packets.
struct RTSPParser {
    enum Message: Equatable {
        case response(RTSPResponse)
        case packet(channel: UInt8, [UInt8])
    }

    /// How replies begin. HTTP's are the same but for that.
    private let scheme: String
    private var buffer: [UInt8] = []
    private var at = 0
    private static let maxHeader = 64 * 1024
    private static let blankLine: [UInt8] = [13, 10, 13, 10]

    init(scheme: String = "RTSP/") { self.scheme = scheme }

    mutating func append(_ data: some Sequence<UInt8>) {
        if at > 0 {
            buffer.removeFirst(at)
            at = 0
        }
        buffer.append(contentsOf: data)
    }

    mutating func next() throws -> Message? {
        while at < buffer.count, buffer[at] == 13 || buffer[at] == 10 { at += 1 }
        guard at < buffer.count else { return nil }

        if buffer[at] == UInt8(ascii: "$") {
            guard buffer.count - at >= 4 else { return nil }
            let end = at + 4 + Int(buffer[at + 2]) << 8 + Int(buffer[at + 3])
            guard buffer.count >= end else { return nil }
            defer { at = end }
            return .packet(channel: buffer[at + 1], Array(buffer[(at + 4)..<end]))
        }

        guard let headerEnd = endOfHeader() else {
            if buffer.count - at > Self.maxHeader { throw RTSPError.confused }
            return nil
        }
        let lines = String(decoding: buffer[at..<headerEnd], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ", maxSplits: 2)
        guard first.count >= 2, first[0].hasPrefix(scheme), let status = Int(first[1]) else {
            throw RTSPError.confused
        }
        let headers = lines.dropFirst().compactMap { line -> (name: String, value: String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                    String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
        var response = RTSPResponse(status: status, headers: headers, body: "")
        let length = Int(response["Content-Length"] ?? "0") ?? 0
        guard (0...(1 << 20)).contains(length) else { throw RTSPError.confused }
        let bodyStart = headerEnd + 4
        guard buffer.count >= bodyStart + length else { return nil }
        response.body = String(decoding: buffer[bodyStart..<(bodyStart + length)], as: UTF8.self)
        at = bodyStart + length
        return .response(response)
    }

    private func endOfHeader() -> Int? {
        guard buffer.count - at >= 4 else { return nil }
        return (at...(buffer.count - 4)).first { buffer[$0] == 13 && buffer[$0..<($0 + 4)].elementsEqual(Self.blankLine) }
    }
}
