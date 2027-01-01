import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct Camera: Codable, Equatable, Identifiable {
    var channel: Int
    var name: String
    /// The camera's true shape. Small streams are often squashed.
    var aspect: Double?

    var id: Int { channel }

    /// What a camera is called until its name is known. Reolink counts them from 0,
    /// and the others from 1.
    static func unnamed(_ channel: Int, from first: Int = 0) -> String { "Camera \(channel - first + 1)" }
}

enum Quality: Int {
    case full = 1, small = 2
}

struct NVRAddress: Codable, Equatable {
    var host: String
    var rtspPort = 554
    var httpPort = 80

    /// Accepts `192.168.1.50`, `192.168.1.50:8554` or a pasted web address.
    init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var typedPortIsRTSP = true
        if let scheme = text.range(of: "://") {
            typedPortIsRTSP = text[..<scheme.lowerBound].lowercased() == "rtsp"
            text = String(text[scheme.upperBound...])
        }
        text = String(text.prefix { $0 != "/" })
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let host = parts.first, !host.isEmpty,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
        else { return nil }
        self.host = String(host)
        if parts.count == 2 {
            guard let port = Int(parts[1]), (1...65535).contains(port) else { return nil }
            if typedPortIsRTSP { rtspPort = port } else { httpPort = port }
        }
    }

    func rtspURL(channel: Int, _ quality: Quality) -> String {
        "rtsp://\(host):\(rtspPort)/Streaming/Channels/\(channel)0\(quality.rawValue)"
    }

    /// Asks the NVR for a whole picture now, rather than at the next interval.
    func keyframeURL(channel: Int, _ quality: Quality) -> URL {
        URL(string: "http://\(host):\(httpPort)/ISAPI/Streaming/channels/\(channel)0\(quality.rawValue)/requestKeyFrame")!
    }

    var channelListURL: URL { URL(string: "http://\(host):\(httpPort)/ISAPI/ContentMgmt/InputProxy/channels")! }
}

/// Reads the NVR's own list of cameras and their names.
func parseChannelList(_ xml: Data) -> [Camera] {
    final class Reader: NSObject, XMLParserDelegate {
        var cameras: [Camera] = []
        var path: [String] = []
        var text = ""
        var id: Int?
        var name = ""

        func parser(_: XMLParser, didStartElement element: String, namespaceURI _: String?, qualifiedName _: String?,
                    attributes _: [String: String] = [:]) {
            path.append(element)
            text = ""
            if element == "InputProxyChannel" { (id, name) = (nil, "") }
        }
        func parser(_: XMLParser, foundCharacters string: String) { text += string }
        func parser(_: XMLParser, didEndElement element: String, namespaceURI _: String?, qualifiedName _: String?) {
            path.removeLast()
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.last == "InputProxyChannel" {
                if element == "id" { id = Int(value) }
                if element == "name" { name = value }
            }
            if element == "InputProxyChannel", let id, id > 0 {
                cameras.append(Camera(channel: id, name: name.isEmpty ? "Camera \(id)" : name))
            }
        }
    }
    let reader = Reader()
    let parser = XMLParser(data: xml)
    parser.delegate = reader
    return parser.parse() ? reader.cameras.sorted { $0.channel < $1.channel } : []
}
