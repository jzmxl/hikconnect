import Foundation

struct NetAddress: Hashable {
    var host: String
    var port: UInt16
}

/// Finds a recorder by its UID through Reolink's servers, then keeps a reliable
/// stream of bytes going to and from it. It does no networking itself: packets
/// and the time go in, and packets to send come out.
///
/// A server says who's in charge of the recorder (lookup), that server
/// introduces us (register), and then we reach the recorder directly if the
/// networks between allow it, or by way of Reolink's relay if not.
struct ReolinkRoute {
    enum Event: Equatable {
        case send([UInt8], to: NetAddress)
        case open
        case bytes([UInt8])
        case failed(StreamFailure)
    }

    enum Way: String { case local, map, relay }

    /// Tried a few at a time, the likeliest first.
    static let servers = [
        ["p2pm-abr.reolink.com", "p2pm-ali.reolink.com", "p2p.reolink.com"],
        (1...11).map { "p2p\($0).reolink.com" },
        ["p2p.reolink.com.cn"] + (1...9).map { "p2p\($0).reolink.com.cn" },
    ].map { $0.map { NetAddress(host: $0, port: 9999) } }

    private struct Answer: Equatable { var registrar, relay: NetAddress }
    private struct Peer { var way: Way; var did: Int32; var address: NetAddress; var tid: UInt32 }

    private enum Stage {
        case idle
        case lookup
        case register(Answer)
        case reach(sid: Int, dev: NetAddress?, dmap: NetAddress?, relay: NetAddress?)
        case open
        case over
    }

    private let uid: String
    private let own: NetAddress
    private let relayOnly: Bool
    private let servers: [[NetAddress]]
    private let cid = Int32.random(in: 1...Int32.max)
    private let tid = UInt32.random(in: 1...UInt32(Int32.max)), relayTid = UInt32.random(in: 1...UInt32(Int32.max))

    private var stage = Stage.idle
    private var startedAt = 0.0
    private var stageBegan = 0.0
    private var askedAt = 0.0
    private var answers: [Answer] = []
    private var wasAnswered = false // by any server, usefully or not
    private var registrar: NetAddress?
    private var sid = 0
    /// The recorder reached out to us and is waiting for us to accept.
    private var offers: [Peer] = []

    // Once open
    private var peer: Peer?
    private var silence = Silence(since: 0), beatAt = 0.0, ackedAt = 0.0, acceptedAt = 0.0, blockedSince: Double?
    private var confirmations = 0, confirmedAt = 0.0
    private var hasNews = false // something arrived since our last ack
    private var nextIn: UInt32 = 0, nextOut: UInt32 = 0
    private var early: [UInt32: [UInt8]] = [:]
    private var unacknowledged: [UInt32: (packet: [UInt8], sentAt: Double)] = [:]

    /// What happened and when, without anything private in it.
    private(set) var trace: [String] = []
    var isOpen: Bool { if case .open = stage { true } else { false } }
    var way: Way? { peer?.way }

    private static let again = 0.5, relayAfter = 0.7

    /// `own` is this phone's address, for a recorder on the same network.
    init(uid: String, own: NetAddress, relayOnly: Bool = false, servers: [[NetAddress]] = Self.servers) {
        (self.uid, self.own, self.relayOnly, self.servers) = (uid, own, relayOnly, servers)
    }

    mutating func start(now: Double) -> [Event] {
        startedAt = now
        begin(.lookup, now)
        return ask(now)
    }

    /// Says goodbye. There's no more to come.
    mutating func close() -> [Event] {
        defer { stage = .over }
        guard isOpen, let peer else { return [] }
        return [hello(peer.tid, "<C2D_DISC><cid>\(cid)</cid><did>\(peer.did)</did></C2D_DISC>", to: peer.address)]
    }

    mutating func note(_ text: String, now: Double) {
        guard trace.count < 60 else { return }
        trace.append(String(format: "%.1fs ", now - startedAt) + text)
    }

    // MARK: Sending

    mutating func write(_ bytes: [UInt8], now: Double) -> [Event] {
        guard isOpen, let peer else { return [] }
        return stride(from: 0, to: bytes.count, by: ReolinkPacket.mostData).map { start in
            let part = Array(bytes[start..<min(start + ReolinkPacket.mostData, bytes.count)])
            let packet = ReolinkPacket.data(connection: peer.did, id: nextOut, part).bytes
            unacknowledged[nextOut] = (packet, now)
            nextOut += 1
            return .send(packet, to: peer.address)
        }
    }

    /// Call every 10 ms or so.
    mutating func tick(now: Double) -> [Event] {
        let waited = now - stageBegan
        switch stage {
        case .idle, .over: return []
        case .lookup:
            if waited > 12 {
                return fail(wasAnswered ? .unknownRecorder : .noServers, "no server knew the recorder", now)
            }
        case .register(let answer):
            // The next server's answer, if the first led nowhere
            if waited > 5 { return tryAnother(than: answer, or: .serverSilent, now) }
        case .reach:
            if waited > 12 { return fail(.recorderSilent, "the recorder never answered", now) }
        case .open: return keepOpen(now)
        }
        return now - askedAt >= Self.again ? ask(now) : []
    }

    private mutating func begin(_ next: Stage, _ now: Double) {
        (stage, stageBegan) = (next, now)
    }

    private mutating func fail(_ failure: StreamFailure, _ why: String, _ now: Double) -> [Event] {
        note(why, now: now)
        stage = .over
        return [.failed(failure)]
    }

    private func hello(_ tid: UInt32, _ xml: String, to address: NetAddress) -> Event {
        .send(ReolinkPacket.hello(tid: tid, xml: "<P2P>\(xml)</P2P>").bytes, to: address)
    }

    /// Puts the current stage's question. Asked again until it's answered.
    private mutating func ask(_ now: Double) -> [Event] {
        askedAt = now
        switch stage {
        case .lookup:
            let groups = now - stageBegan < 1.4 ? 1 : now - stageBegan < 5 ? 2 : servers.count
            let xml = "<C2M_Q><uid>\(Tags.escaped(uid))</uid><p>MAC</p></C2M_Q>"
            return servers.prefix(groups).joined().map { hello(tid, xml, to: $0) }
        case .register(let answer):
            let xml = "<C2R_C><uid>\(Tags.escaped(uid))</uid><cli><ip>\(own.host)</ip><port>\(own.port)</port></cli>"
                + "<relay><ip>\(answer.relay.host)</ip><port>\(answer.relay.port)</port></relay><cid>\(cid)</cid>"
                + "<debug>false</debug><family>4</family><p>MAC</p><r>3</r></C2R_C>"
            return [hello(tid, xml, to: answer.registrar)]
        case .reach(_, let dev, let dmap, let relay):
            func touch(_ way: Way) -> String { "<C2D_T><sid>\(sid)</sid><conn>\(way.rawValue)</conn><cid>\(cid)</cid><mtu>\(ReolinkPacket.mtu)</mtu></C2D_T>" }
            var events = offers.map(accept)
            if !relayOnly {
                if let dev { events.append(hello(tid, touch(.local), to: dev)) }
                // Means nothing to the recorder, but opens our own router to its reply.
                if let dmap { events.append(.send([0, 0, 0, 0], to: dmap)) }
            }
            if let relay, relayOnly || now - stageBegan >= Self.relayAfter || (dev == nil && dmap == nil) {
                events.append(hello(relayTid, touch(.relay), to: relay))
            }
            return events
        default: return []
        }
    }

    private func accept(_ offer: Peer) -> Event {
        hello(offer.tid, "<C2D_A><sid>\(sid)</sid><conn>\(offer.way.rawValue)</conn><cid>\(cid)</cid><did>\(offer.did)</did><mtu>\(ReolinkPacket.mtu)</mtu></C2D_A>",
              to: offer.address)
    }

    private mutating func keepOpen(_ now: Double) -> [Event] {
        guard let peer else { return [] }
        if silence.length(at: now, every: 0.01) > 8 { return fail(.lost, "the recorder went quiet", now) }
        if let blockedSince, now - blockedSince > 6 { return fail(.lost, "a packet never arrived", now) }
        var events: [Event] = []
        // Reolink's own app does so every 10 ms. With nothing new it can wait.
        if now - ackedAt >= (hasNews ? 0.009 : 0.1) {
            (ackedAt, hasNews) = (now, false)
            events.append(acknowledgement(peer))
        }
        if now - beatAt >= 1 {
            beatAt = now
            events.append(heartbeat(peer))
        }
        for (id, item) in unacknowledged where now - item.sentAt >= Self.again {
            unacknowledged[id]?.sentAt = now
            events.append(.send(item.packet, to: peer.address))
        }
        if confirmations < 5, now - confirmedAt >= Self.again, let registrar {
            confirmations += 1
            confirmedAt = now
            events.append(hello(.random(in: 1...UInt32(Int32.max)),
                                "<C2R_CFM><sid>\(sid)</sid><conn>\(peer.way.rawValue)</conn><rsp>0</rsp><cid>\(cid)</cid><did>\(peer.did)</did></C2R_CFM>",
                                to: registrar))
        }
        return events
    }

    private func heartbeat(_ peer: Peer) -> Event {
        hello(peer.tid, "<C2D_HB><cid>\(cid)</cid><did>\(peer.did)</did></C2D_HB>", to: peer.address)
    }

    private func acknowledgement(_ peer: Peer) -> Event {
        guard nextIn > 0 else {
            return .send(ReolinkPacket.ack(connection: peer.did, upTo: ReolinkPacket.nothingYet, more: []).bytes, to: peer.address)
        }
        // Recorders hang up if this list gets much longer than 200.
        let last = min(early.keys.max() ?? 0, nextIn + 199)
        let more = early.isEmpty || last < nextIn ? [] : (nextIn...last).map { early[$0] == nil ? 0 : 1 as UInt8 }
        return .send(ReolinkPacket.ack(connection: peer.did, upTo: nextIn - 1, more: more).bytes, to: peer.address)
    }

    // MARK: Receiving

    mutating func receive(_ packet: [UInt8], from: NetAddress, now: Double) -> [Event] {
        switch ReolinkPacket(packet) {
        case .hello(let tid, let xml): return receive(Tags(xml), tid, from, now)
        case .ack(cid, let upTo, let more):
            guard isOpen else { return [] }
            heard(from, now)
            guard upTo != ReolinkPacket.nothingYet else { return [] }
            for id in unacknowledged.keys where id <= upTo || (Int(id - upTo) <= more.count && more[Int(id - upTo) - 1] != 0) {
                unacknowledged[id] = nil
            }
            return []
        case .data(cid, let id, let body):
            guard isOpen else { return [] }
            heard(from, now)
            hasNews = true
            guard id >= nextIn, id - nextIn < 20_000 else { return [] }
            early[id] = body
            var whole: [UInt8] = []
            while let next = early.removeValue(forKey: nextIn) {
                whole += next
                nextIn += 1
            }
            blockedSince = early.isEmpty ? nil : whole.isEmpty ? blockedSince ?? now : now
            return whole.isEmpty ? [] : [.bytes(whole)]
        default: return []
        }
    }

    private mutating func heard(_ from: NetAddress, _ now: Double) {
        silence.heard(at: now)
        // Packets may come from a different port than the greeting did.
        peer?.address = from
    }

    private mutating func receive(_ xml: Tags, _ replyTid: UInt32, _ from: NetAddress, _ now: Double) -> [Event] {
        if let reply = xml["M2C_Q_R"] {
            wasAnswered = true
            guard let registrar = reply.address("reg"), let relay = reply.address("relay") else { return [] }
            let answer = Answer(registrar: registrar, relay: relay)
            if !answers.contains(answer) { answers.append(answer) }
            guard case .lookup = stage else { return [] }
            note("a server knows the recorder", now: now)
            begin(.register(answer), now)
            return ask(now)
        }
        if let reply = xml["R2C_C_R"] {
            guard case .register(let answer) = stage, replyTid == tid, let result = reply.int("rsp") else { return [] }
            if result == -1 || result == -3 {
                note("the server turned us down (\(result))", now: now)
                return tryAnother(than: answer, or: .unknownRecorder, now)
            }
            let ways = ["dev", "dmap", "relay"].map { reply.address($0, defaultPort: from.port) }
            guard let sid = reply.int("sid"), ways.contains(where: { $0 != nil }) else { return [] }
            self.sid = sid
            registrar = answer.registrar
            note("introduced, with" + (ways[0] == nil ? "" : " local") + (ways[1] == nil ? "" : " direct") + (ways[2] == nil ? "" : " relay"), now: now)
            begin(.reach(sid: sid, dev: ways[0], dmap: ways[1], relay: ways[2]), now)
            return ask(now)
        }
        // The rest comes from the recorder.
        if let offer = xml["D2C_T"] {
            guard offer.int("cid") == Int(cid), let did = offer.int("did").flatMap(Int32.init(exactly:)),
                  let way = Way(rawValue: offer["conn"]?.value ?? "local") else { return [] }
            let made = Peer(way: way, did: did, address: from, tid: replyTid)
            if case .reach = stage, offer.int("sid") == sid, !relayOnly || way == .relay {
                if !offers.contains(where: { $0.way == way }) {
                    note("the recorder called (\(way.rawValue))", now: now)
                    offers.append(made)
                }
                return [accept(made)]
            }
            // Unanswered, it would hang up after a few seconds.
            if isOpen, let peer, peer.did == did, peer.way == way, now - acceptedAt > 0.75 {
                acceptedAt = now
                heard(from, now)
                return [accept(made)]
            }
            return []
        }
        if let confirmed = xml["D2C_CFM"] {
            guard case .reach = stage, confirmed.int("cid") == Int(cid), confirmed.int("sid") == sid,
                  let did = confirmed.int("did").flatMap(Int32.init(exactly:)) else { return [] }
            let way = confirmed["conn"].flatMap { Way(rawValue: $0.value) } ?? .local
            guard !relayOnly || way == .relay else { return [] }
            let offer = offers.first { $0.way == way && $0.did == did }
            peer = Peer(way: way, did: did, address: from, tid: offer?.tid ?? (way == .relay ? relayTid : tid))
            silence = Silence(since: now)
            note("reached the recorder (\(way.rawValue))", now: now)
            begin(.open, now)
            return [.open] + keepOpen(now)
        }
        guard isOpen, let peer else { return [] }
        if let beat = xml["D2C_HB"], beat.int("cid") == Int(cid), beat.int("did") == Int(peer.did) {
            heard(from, now)
            return [heartbeat(self.peer ?? peer)]
        }
        if let end = xml["D2C_DISC"], end.int("cid") == Int(cid), end.int("did") == Int(peer.did) {
            return fail(.lost, "the recorder hung up", now)
        }
        return []
    }

    private mutating func tryAnother(than answer: Answer, or failure: StreamFailure, _ now: Double) -> [Event] {
        guard let i = answers.firstIndex(of: answer), i + 1 < answers.count else {
            return fail(failure, "no other server to ask", now)
        }
        note("asking another server", now: now)
        begin(.register(answers[i + 1]), now)
        return ask(now)
    }
}

private extension Tags {
    func address(_ name: String, defaultPort: UInt16? = nil) -> NetAddress? {
        guard let tag = self[name], let host = tag["ip"]?.value, !host.isEmpty, host != "0.0.0.0",
              let port = tag.int("port").flatMap(UInt16.init(exactly:)) else { return nil }
        guard port != 0 else { return defaultPort.map { NetAddress(host: host, port: $0) } }
        return NetAddress(host: host, port: port)
    }
}
