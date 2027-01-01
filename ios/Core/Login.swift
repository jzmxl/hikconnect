import Foundation

/// Answers a server's request to log in (RFC 2617 digest, or basic).
struct LoginChallenge: Equatable {
    var isDigest: Bool
    var realm = ""
    var nonce = ""
    var opaque: String?
    var usesQop = false
    var isStale = false

    /// Picks the best of the offered schemes: MD5 digest, then basic.
    static func best(of headers: [String]) -> LoginChallenge? {
        let all = headers.compactMap(LoginChallenge.init(header:))
        return all.first(where: \.isDigest) ?? all.first
    }

    init?(header: String) {
        let parts = header.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
        guard let scheme = parts.first?.lowercased() else { return nil }
        let fields = parts.count > 1 ? Self.fields(String(parts[1])) : [:]
        realm = fields["realm"] ?? ""
        switch scheme {
        case "basic":
            isDigest = false
        case "digest":
            guard let nonce = fields["nonce"], (fields["algorithm"] ?? "MD5").uppercased() == "MD5" else { return nil }
            isDigest = true
            self.nonce = nonce
            opaque = fields["opaque"]
            usesQop = (fields["qop"] ?? "").split(separator: ",")
                .contains { $0.trimmingCharacters(in: .whitespaces) == "auth" }
            isStale = fields["stale"]?.lowercased() == "true"
        default:
            return nil
        }
    }

    func authorization(user: String, password: String, method: String, uri: String, count: Int, cnonce: String) -> String {
        guard isDigest else {
            return "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        }
        let who = md5Hex("\(user):\(realm):\(password)")
        let what = md5Hex("\(method):\(uri)")
        var header = "Digest username=\"\(user)\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(uri)\""
        if usesQop {
            let nc = String(format: "%08x", count)
            let response = md5Hex("\(who):\(nonce):\(nc):\(cnonce):auth:\(what)")
            header += ", qop=auth, nc=\(nc), cnonce=\"\(cnonce)\", response=\"\(response)\""
        } else {
            header += ", response=\"\(md5Hex("\(who):\(nonce):\(what)"))\""
        }
        if let opaque { header += ", opaque=\"\(opaque)\"" }
        return header
    }

    /// Splits `a="x, y", b=z`, minding commas inside quotes.
    private static func fields(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var inValue = false
        var quoted = false
        func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }
        for ch in text + "," {
            switch ch {
            case "\"" where inValue: quoted.toggle()
            case "," where !quoted:
                if inValue { result[trimmed(key).lowercased()] = trimmed(value) }
                (key, value, inValue) = ("", "", false)
            case "=" where !inValue: inValue = true
            default: if inValue { value.append(ch) } else { key.append(ch) }
            }
        }
        return result
    }
}
