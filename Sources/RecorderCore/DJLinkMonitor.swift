import Darwin
import Foundation

/// Watches the players on the network. It only listens until `setJoined(true)`; then it
/// takes a free player number so the players will say what they have loaded. It never
/// sends anything that controls playback.
public final class DJLinkMonitor {
    public struct Ports {
        public var announce: UInt16 = 50000, status: UInt16 = 50002, database: UInt16 = 12523
        public init() {}
    }

    public enum Problem: Equatable {
        case portsInUse
        case noFreeNumber
        /// Players are there, but none has said what it's doing since we joined.
        case noAnswer
        /// They say what's loaded, but every request for its name fails.
        case noNames
    }

    public struct Snapshot: Equatable {
        /// Player numbers heard from in the last few seconds.
        public var players: [Int] = []
        public var joinedAs: Int?
        public var playing: [Int: TrackID] = [:]
        /// The beat each playing player is on.
        public var beats: [Int: Int] = [:]
        public var tracks: [TrackID: TrackInfo] = [:]
        public var problem: Problem?
        public init() {}
    }

    struct Interface {
        let address, mask, broadcast: UInt32 // host byte order
        let mac: [UInt8]
        /// The system's number for it. Everything sent names it: Wi-Fi can own the route to
        /// the addresses players give themselves (169.254.x.x), and would swallow the packets.
        let index: UInt32
    }

    /// Players report several times a second once they've noticed us.
    static let patience = 10.0

    private let ports: Ports
    private let interfaces: () -> [Interface]
    private let lock = NSLock() // guards everything below
    private var running = true
    private var wantsListen = true
    private var wantsJoin = false
    private var state = Snapshot()
    private var pending: Set<TrackID> = []
    private var failedLookups = 0 // in a row

    private let finished = DispatchSemaphore(value: 0)
    private let lookups = DispatchQueue(label: "djlink.lookups", qos: .utility)

    public convenience init(ports: Ports = Ports()) {
        self.init(ports: ports, interfaces: DJLinkMonitor.systemInterfaces)
    }

    init(ports: Ports, interfaces: @escaping () -> [Interface]) {
        self.ports = ports
        self.interfaces = interfaces
        let t = Thread { [self] in run(); finished.signal() }
        t.qualityOfService = .utility
        t.start()
    }

    /// A monitor on this Mac only, for tests.
    public static func loopback(ports: Ports) -> DJLinkMonitor {
        DJLinkMonitor(ports: ports) {
            [Interface(address: 0x7f00_0001, mask: 0xff00_0000, broadcast: 0x7f00_0001, mac: [2, 0, 0, 0, 0, 1],
                       index: if_nametoindex("lo0"))]
        }
    }

    public func setListening(_ listen: Bool) {
        lock.lock(); wantsListen = listen; lock.unlock()
    }

    public func setJoined(_ join: Bool) {
        lock.lock(); wantsJoin = join; lock.unlock()
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// Safe to call more than once.
    public func shutdown() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning {
            finished.wait()
            lookups.sync {} // a lookup in flight ends within its timeout
        }
    }

    // MARK: - Network thread

    private func run() {
        var announce: Int32 = -1, status: Int32 = -1
        defer { if announce >= 0 { close(announce) }; if status >= 0 { close(status) } }
        var players: [UInt8: (address: UInt32, heard: Date)] = [:]
        var statuses: [UInt8: (status: DJLink.Status, heard: Date)] = [:]
        var number: UInt8?
        var unanswered: Date? // since when we've been joined without hearing a status
        var lastSent = Date.distantPast, lastFailure = Date.distantPast
        var known: [Interface] = [], lastLooked = Date.distantPast
        /// The interface whose network `address` is on. Anything from elsewhere is ignored.
        func local(_ address: UInt32) -> Interface? {
            known.first { address & $0.mask == $0.address & $0.mask }
        }

        while true {
            lock.lock()
            let alive = running, listen = wantsListen, join = wantsJoin && wantsListen
            lock.unlock()
            if !alive { return }

            if -lastLooked.timeIntervalSinceNow > 1 { known = interfaces(); lastLooked = Date() }
            if !listen, announce >= 0 { close(announce); announce = -1; players = [:] }
            if listen, announce < 0, -lastFailure.timeIntervalSinceNow > 3 {
                announce = udpSocket(port: ports.announce)
                if announce < 0 { lastFailure = Date(); setProblem(.portsInUse) }
            }
            if !join { number = nil; if status >= 0 { close(status); status = -1; statuses = [:] } }

            var fds = [announce, status].filter { $0 >= 0 }.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            if fds.isEmpty { usleep(200_000) } else { poll(&fds, nfds_t(fds.count), 200) }

            for f in fds where f.revents & Int16(POLLIN) != 0 {
                guard let (data, from) = receive(f.fd), local(from) != nil else { continue }
                if f.fd == announce, let a = DJLink.announcement(data) {
                    if a.player >= 1, a.player <= 4, a.name != "SetRecorder" { players[a.player] = (from, Date()) }
                } else if f.fd == status, let s = DJLink.status(data), players[s.player] != nil {
                    statuses[s.player] = (s, Date())
                }
            }

            players = players.filter { -$0.value.heard.timeIntervalSinceNow < 5 }
            statuses = statuses.filter { -$0.value.heard.timeIntervalSinceNow < 3 && players[$0.key] != nil }
            var problem: Problem? = listen && announce < 0 ? .portsInUse : nil

            // A real player that turns up with our number gets it back.
            if let n = number, players[n] != nil { number = nil }
            if join, let first = players.values.first, let interface = local(first.address) {
                if status < 0 { status = udpSocket(port: ports.status) }
                if status < 0 { problem = .portsInUse }
                if number == nil { number = [4, 3, 2, 1].first { players[$0] == nil } }
                if number == nil { problem = .noFreeNumber }
                if let n = number, status >= 0, -lastSent.timeIntervalSinceNow > 1.5 {
                    let ip = withUnsafeBytes(of: interface.address.bigEndian) { Array($0) }
                    send(announce, DJLink.keepAlive(player: n, mac: interface.mac, ip: ip), to: interface.broadcast,
                         port: ports.announce, through: interface.index)
                    lastSent = Date()
                }
            }
            if number == nil || players.isEmpty || !statuses.isEmpty { unanswered = nil }
            else if unanswered == nil { unanswered = Date() }
            if let since = unanswered, problem == nil, -since.timeIntervalSinceNow > DJLinkMonitor.patience { problem = .noAnswer }

            lock.lock()
            state.players = players.keys.map(Int.init).sorted()
            state.joinedAs = number.map(Int.init)
            state.problem = problem
            state.playing = [:]
            state.beats = [:]
            // Forget what's no longer loaded, so a swapped USB stick is read afresh.
            let loaded = Set(statuses.values.compactMap(\.status.track))
            state.tracks = state.tracks.filter { loaded.contains($0.key) }
            if loaded.allSatisfy({ state.tracks[$0] != nil }) { failedLookups = 0 }
            // One failure is common while a track is loading.
            if problem == nil, failedLookups >= 3 { state.problem = .noNames }
            for (player, s) in statuses {
                guard let track = s.status.track else { continue }
                if s.status.playing {
                    state.playing[Int(player)] = track
                    state.beats[Int(player)] = s.status.beat
                }
                // Look up every loaded track once, so it's ready before it's needed.
                if let n = number, state.tracks[track] == nil, !pending.contains(track), pending.count < 8,
                   let source = players[track.sourcePlayer]?.address, let interface = local(source) {
                    pending.insert(track)
                    lookups.async { [weak self] in self?.lookUp(track, at: source, through: interface.index, asking: n) }
                }
            }
            lock.unlock()
        }
    }

    private func lookUp(_ track: TrackID, at address: UInt32, through interface: UInt32, asking: UInt8) {
        lock.lock(); let alive = running; lock.unlock()
        let info = alive ? try? fetch(track, at: address, through: interface, asking: asking) : nil
        if info == nil && alive { usleep(3_000_000) } // don't hammer a player that won't answer
        lock.lock(); defer { lock.unlock() }
        pending.remove(track)
        if let info {
            state.tracks[track] = info
            failedLookups = 0
        } else if alive { failedLookups += 1 }
    }

    private func fetch(_ track: TrackID, at address: UInt32, through interface: UInt32, asking: UInt8) throws -> TrackInfo {
        let deadline = Date().addingTimeInterval(5) // for the whole exchange, so quitting is never held up
        let query = try connectTCP(address, ports.database, through: interface)
        var port: UInt16 = 0
        do {
            defer { close(query) }
            try sendAll(query, [0, 0, 0, 15] + Array("RemoteDBServer".utf8) + [0])
            let answer = try receiveExactly(query, 2, by: deadline)
            port = UInt16(answer[0]) << 8 | UInt16(answer[1])
        }
        let s = try connectTCP(address, port, through: interface)
        defer { close(s) }
        return try DBServer.metadata(for: track, asking: asking, send: { try sendAll(s, $0) }, receive: { try receiveExactly(s, $0, by: deadline) })
    }

    private func setProblem(_ p: Problem) {
        lock.lock(); state.problem = p; lock.unlock()
    }

    // MARK: - Sockets

    private func socketAddress(_ address: UInt32, _ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = address.bigEndian
        return a
    }

    private func udpSocket(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return -1 }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var a = socketAddress(0, port)
        let bound = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if bound != 0 { close(fd); return -1 }
        return fd
    }

    private func receive(_ fd: Int32) -> ([UInt8], UInt32)? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        var from = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
        }
        return n > 0 ? (Array(buffer[0..<n]), UInt32(bigEndian: from.sin_addr.s_addr)) : nil
    }

    /// Names the interface per packet. Tying the socket to it would stop it hearing the others.
    private func send(_ fd: Int32, _ data: [UInt8], to address: UInt32, port: UInt16, through interface: UInt32) {
        guard fd >= 0 else { return }
        var a = socketAddress(address, port), data = data
        // One control message: a header, then the interface. Both are multiples of 4 bytes long.
        let header = MemoryLayout<cmsghdr>.size, length = header + MemoryLayout<in_pktinfo>.size
        var control = [UInt32](repeating: 0, count: length / 4)
        control.withUnsafeMutableBytes { c in
            c.storeBytes(of: cmsghdr(cmsg_len: socklen_t(length), cmsg_level: IPPROTO_IP, cmsg_type: IP_PKTINFO), as: cmsghdr.self)
            c.storeBytes(of: in_pktinfo(ipi_ifindex: interface, ipi_spec_dst: in_addr(), ipi_addr: in_addr()),
                         toByteOffset: header, as: in_pktinfo.self)
        }
        withUnsafeMutablePointer(to: &a) { a in
            data.withUnsafeMutableBytes { d in
                control.withUnsafeMutableBytes { c in
                    var part = iovec(iov_base: d.baseAddress, iov_len: d.count)
                    withUnsafeMutablePointer(to: &part) { part in
                        var message = msghdr(msg_name: a, msg_namelen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                             msg_iov: part, msg_iovlen: 1, msg_control: c.baseAddress,
                                             msg_controllen: socklen_t(length), msg_flags: 0)
                        _ = sendmsg(fd, &message, 0)
                    }
                }
            }
        }
    }

    private func connectTCP(_ address: UInt32, _ port: UInt16, through interface: UInt32) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DBServer.ProtocolError() }
        var timeout = timeval(tv_sec: 2, tv_usec: 0), on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &timeout.tv_sec, socklen_t(MemoryLayout<Int32>.size))
        var index = interface
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            close(fd); throw DBServer.ProtocolError()
        }
        var a = socketAddress(address, port)
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if ok != 0 { close(fd); throw DBServer.ProtocolError() }
        return fd
    }

    private func sendAll(_ fd: Int32, _ data: [UInt8]) throws {
        var done = 0
        while done < data.count {
            let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + done, data.count - done, 0) }
            if n <= 0 { throw DBServer.ProtocolError() }
            done += n
        }
    }

    /// The socket has a receive timeout; a player that trickles is cut off too.
    private func receiveExactly(_ fd: Int32, _ count: Int, by deadline: Date) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count), done = 0
        while done < count {
            let n = out.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + done, count - done, 0) }
            if n <= 0 || Date() > deadline { throw DBServer.ProtocolError() }
            done += n
        }
        return out
    }

    static func systemInterfaces() -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var macs: [String: [UInt8]] = [:]
        var found: [(name: String, address: UInt32, mask: UInt32)] = []
        func ipv4(_ p: UnsafeMutablePointer<sockaddr>) -> UInt32 {
            p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        }
        for p in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let i = p?.pointee, let address = i.ifa_addr else { continue }
            let name = String(cString: i.ifa_name), flags = Int32(i.ifa_flags)
            if Int32(address.pointee.sa_family) == AF_LINK {
                address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { link in
                    guard link.pointee.sdl_alen == 6 else { return }
                    let start = UnsafeRawPointer(link) + 8 + Int(link.pointee.sdl_nlen) // 8: offset of sdl_data
                    macs[name] = Array(UnsafeRawBufferPointer(start: start, count: 6))
                }
            } else if Int32(address.pointee.sa_family) == AF_INET, let mask = i.ifa_netmask,
                      flags & IFF_UP != 0, flags & IFF_BROADCAST != 0 {
                found.append((name, ipv4(address), ipv4(mask)))
            }
        }
        return found.compactMap { f in
            macs[f.name].map { Interface(address: f.address, mask: f.mask, broadcast: f.address | ~f.mask, mac: $0,
                                                index: if_nametoindex(f.name)) }
        }
    }
}
