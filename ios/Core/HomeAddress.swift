/// Whether an address only means something in somebody's home, or in their
/// Tailscale account, so that a private route may be needed to get there.
func isHomeAddress(_ host: String) -> Bool {
    let host = host.lowercased()
    let numbers = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
    if numbers.count == 4, let a = numbers[0], let b = numbers[1], numbers[2] != nil, numbers[3] != nil {
        return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 100 && (64...127).contains(b))
    }
    return !host.contains(".") || host.hasSuffix(".ts.net") || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa")
}

/// Whether one of these networks, like 192.168.1.0/24, has an address in it.
func leads(_ networks: [String], to host: String) -> Bool {
    func number(_ text: Substring) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, !parts.contains(nil) else { return nil }
        return parts.reduce(0) { $0 << 8 | UInt32($1!) }
    }
    guard let address = number(host[...]) else { return true } // a name, which only the network knows
    if address >> 22 == 100 << 2 | 1 { return true } // in the account itself
    return networks.contains { network in
        let parts = network.split(separator: "/")
        guard parts.count == 2, let start = number(parts[0]), let bits = UInt32(parts[1]), (1...32).contains(bits) else { return false }
        return (start ^ address) >> (32 - bits) == 0
    }
}
