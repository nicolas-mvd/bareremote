import BareRemoteCore
import Foundation

/// One connection attempt may browse once after its saved address fails. This
/// only establishes a session: it never sends, stores or retries a user action.
enum TVConnectionRecovery {
    static let initialTimeout: TimeInterval = 3
    static let scanTimeout: TimeInterval = 3
    static let candidateTimeout: TimeInterval = 2
    static let totalTimeout: TimeInterval = 10
    static let maximumCandidates = 4

    struct Result<Session> {
        let host: String
        let session: Session
        /// nil when the current pin matched, otherwise the index of the earlier
        /// TV whose exact pin matched. Only the caller may commit that TV.
        let earlier: Int?

        init(host: String, session: Session, earlier: Int? = nil) {
            self.host = host
            self.session = session
            self.earlier = earlier
        }
    }

    /// `connect` must enforce the exact pin it is given for every address: nil
    /// is the current saved pin, an index names one of `earlierHosts`' pins.
    /// A Bonjour name is deliberately absent from this interface.
    static func connect<Session>(host: String, earlierHosts: [String] = [], recover: Bool,
                                 cancelled: () -> Bool,
                                 now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                 open: (Session) -> Bool,
                                 close: (Session) -> Void,
                                 connect: (String, Int?, TimeInterval) throws -> Session,
                                 scan: () -> TVRecoveryCandidates) throws -> Result<Session> {
        let end = now() + totalTimeout
        // Each exact (address, pin) pair is verified at most once per attempt.
        var attempted: Set<String> = []
        func checked(_ address: String, pin: Int?, timeout: TimeInterval) throws -> Result<Session> {
            guard !cancelled() else { throw TVProtocolError.cancelled }
            guard timeout > 0 else { throw TVProtocolError.timedOut }
            attempted.insert("\(address)#\(pin.map(String.init) ?? "current")")
            let session = try connect(address, pin, timeout)
            guard !cancelled() else { close(session); throw TVProtocolError.cancelled }
            guard now() < end, open(session) else { close(session); throw TVProtocolError.closed }
            return Result(host: address, session: session, earlier: pin)
        }
        /// The given pins in order, but only while a TV answers and presents a
        /// different certificate: an unreachable address will not answer to
        /// another pin either. Throws the first failure.
        func checkedPins(_ address: String, _ pins: [Int?], timeout: TimeInterval) throws -> Result<Session> {
            var first: Error?
            for pin in pins where !attempted.contains("\(address)#\(pin.map(String.init) ?? "current")") {
                let limit = first == nil ? timeout : min(candidateTimeout, end - now())
                do { return try checked(address, pin: pin, timeout: limit) }
                catch {
                    if first == nil { first = error }
                    guard case TVProtocolError.identityChanged = error, !cancelled() else { throw first! }
                }
            }
            throw first ?? TVProtocolError.identityChanged
        }
        let allPins: [Int?] = [nil] + earlierHosts.indices.map { Optional($0) }
        do { return try checkedPins(host, allPins, timeout: initialTimeout) }
        catch {
            if cancelled() { throw TVProtocolError.cancelled }
            if !recover { throw error }
            switch error {
            case TVProtocolError.cancelled, TVProtocolError.localNetworkDenied: throw error
            default: break
            }
        }
        guard now() < end else { throw TVProtocolError.timedOut }
        let candidates = scan()
        defer { candidates.stop() }
        let scanEnd = min(end, now() + scanTimeout)
        var addresses = Set([host])
        // Back at a TV paired earlier (home after a hotel): its last address and
        // exact pin are tried while the scan runs. No code is requested.
        for (index, address) in earlierHosts.enumerated() where now() < end {
            guard !cancelled() else { throw TVProtocolError.cancelled }
            do { return try checkedPins(address, [index], timeout: min(candidateTimeout, end - now())) }
            catch {
                if cancelled() { throw TVProtocolError.cancelled }
                if case TVProtocolError.localNetworkDenied = error { throw error }
            }
        }
        var verified = 0
        while verified < maximumCandidates, now() < end {
            guard !cancelled() else { throw TVProtocolError.cancelled }
            guard let address = try candidates.next(until: scanEnd, cancelled: cancelled, now: now) else { break }
            guard addresses.insert(address).inserted else { continue }
            verified += 1
            do { return try checkedPins(address, allPins, timeout: min(candidateTimeout, end - now())) }
            catch {
                if cancelled() { throw TVProtocolError.cancelled }
                switch error {
                case TVProtocolError.cancelled, TVProtocolError.localNetworkDenied: throw error
                default: continue // An advertised label is never trust; only an exact saved pin is.
                }
            }
        }
        guard !cancelled() else { throw TVProtocolError.cancelled }
        throw TVProtocolError.connection("Could not find your paired TV after a quick network scan. Keep the TV on and on the same network, then try Sync again.")
    }
}

/// A small bridge from main-thread Bonjour callbacks to the serial connection
/// worker. Cancellation wakes the wait; late results are ignored after stop.
final class TVRecoveryCandidates: @unchecked Sendable {
    private let condition = NSCondition()
    private var hosts: [String] = []
    private var seen: Set<String> = []
    private var finished = false
    private var stopped = false
    private var onStop: (() -> Void)?

    init(onStop: (() -> Void)? = nil) { self.onStop = onStop }

    func offer(_ host: String) {
        condition.lock(); defer { condition.unlock() }
        guard !finished, !stopped, seen.count < 32,
              Self.validAddress(host), seen.insert(host).inserted else { return }
        hosts.append(host)
        condition.broadcast()
    }

    func finish() {
        condition.lock(); finished = true; condition.broadcast(); condition.unlock()
    }

    func stop() {
        condition.lock()
        stopped = true; finished = true; hosts.removeAll()
        let action = onStop; onStop = nil
        condition.broadcast(); condition.unlock()
        action?()
    }

    func next(until deadline: TimeInterval, cancelled: () -> Bool,
              now: () -> TimeInterval) throws -> String? {
        condition.lock(); defer { condition.unlock() }
        while true {
            guard !cancelled(), !stopped else { throw TVProtocolError.cancelled }
            // Already discovered candidates remain usable after browsing ends,
            // but the caller still caps verification by its outer deadline.
            if !hosts.isEmpty { return hosts.removeFirst() }
            let remaining = deadline - now()
            guard !finished, remaining > 0 else { return nil }
            condition.wait(until: Date(timeIntervalSinceNow: min(0.1, remaining)))
        }
    }

    private static func validAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy {
            guard let number = UInt8($0) else { return false }
            return String(number) == $0
        }
    }
}
