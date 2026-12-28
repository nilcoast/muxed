import Foundation
import Network

/// Resolves hostnames via Apple's Network.framework (`NWConnection`) so iOS Local Network
/// permission prompts, mDNS (`.local`), and Tailscale MagicDNS search domains work reliably
/// before handing a concrete IP address to Rust's POSIX `getaddrinfo`/`TcpStream`.
enum HostResolver {
    private actor Cache {
        private var entries: [String: (ip: String, expiresAt: Date)] = [:]

        func get(_ key: String) -> String? {
            guard let entry = entries[key], entry.expiresAt > Date() else {
                entries.removeValue(forKey: key)
                return nil
            }
            return entry.ip
        }

        func set(_ key: String, ip: String, ttl: TimeInterval = 300) {
            entries[key] = (ip, Date().addingTimeInterval(ttl))
        }

        func clear(_ key: String) {
            entries.removeValue(forKey: key)
        }

        func clearAll() {
            entries.removeAll()
        }
    }

    private static let cache = Cache()

    static func clearCache() async {
        await cache.clearAll()
    }

    static func invalidate(host: String, port: UInt16) async {
        await cache.clear("\(host):\(port)")
    }

    enum LinkKind: String, Hashable {
        case tailscale = "Tailscale"
        case lan = "LAN"
        case direct = "Direct"
    }

    struct Outcome {
        let resolvedHost: String
        let lastResolvedIP: String?
        let diagnostic: String?

        var linkKind: LinkKind? {
            guard let ip = lastResolvedIP else { return nil }
            return HostResolver.classifyIP(ip)
        }
    }

    static func classifyIP(_ ip: String) -> LinkKind {
        // Tailscale CGNAT IPv4 (100.64.0.0/10) or Tailscale IPv6 ULA (fd7a:115c:a1e0::/48)
        let lower = ip.lowercased()
        if lower.hasPrefix("fd7a:115c:a1e0:") {
            return .tailscale
        }
        let parts = ip.split(separator: ".")
        if parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]) {
            if a == 100 && (64...127).contains(b) {
                return .tailscale
            }
            if a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) {
                return .lan
            }
        }
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fd") || lower.hasPrefix("fc") || lower == "::1" {
            return .lan
        }
        return .direct
    }

    /// Races candidate endpoints concurrently via `NWConnection` (bare + `.local` for single-label
    /// hostnames so MagicDNS and LAN mDNS never serialize behind each other).
    static func resolveWithDiagnostics(
        host: String,
        port: UInt16,
        forceRefresh: Bool = false
    ) async -> Outcome {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Outcome(resolvedHost: trimmed, lastResolvedIP: nil, diagnostic: nil)
        }
        if isIPAddress(trimmed) {
            return Outcome(resolvedHost: trimmed, lastResolvedIP: trimmed, diagnostic: nil)
        }

        let cacheKey = "\(trimmed):\(port)"
        if !forceRefresh, let cached = await cache.get(cacheKey) {
            return Outcome(resolvedHost: cached, lastResolvedIP: cached, diagnostic: nil)
        }

        let candidates: [String]
        let timeoutSeconds: TimeInterval
        if !trimmed.contains(".") {
            candidates = [trimmed, "\(trimmed).local"]
            timeoutSeconds = 3.0
        } else {
            candidates = [trimmed]
            timeoutSeconds = 4.0
        }

        enum RaceResult {
            case resolved(String)
            case failed(String, String)
        }

        var failures: [String] = []
        let winner: String? = await withTaskGroup(of: RaceResult.self) { group in
            for candidate in candidates {
                group.addTask {
                    switch await probeWithNWConnection(
                        host: candidate,
                        port: port,
                        timeoutSeconds: timeoutSeconds
                    ) {
                    case .resolved(let ip):
                        return .resolved(ip)
                    case .failed(let reason):
                        return .failed(candidate, reason)
                    }
                }
            }
            for await result in group {
                switch result {
                case .resolved(let ip):
                    group.cancelAll()
                    return ip
                case .failed(let candidate, let reason):
                    failures.append("\(candidate): \(reason)")
                }
            }
            return nil
        }

        if let ip = winner {
            await cache.set(cacheKey, ip: ip)
            return Outcome(resolvedHost: ip, lastResolvedIP: ip, diagnostic: nil)
        }

        let diag = failures.isEmpty ? nil : "NWConnection: " + failures.joined(separator: "; ")
        return Outcome(resolvedHost: trimmed, lastResolvedIP: nil, diagnostic: diag)
    }

    static func resolve(host: String, port: UInt16, forceRefresh: Bool = false) async -> String {
        await resolveWithDiagnostics(host: host, port: port, forceRefresh: forceRefresh).resolvedHost
    }

    private enum ProbeResult {
        case resolved(String)
        case failed(String)
    }

    private static func isIPAddress(_ value: String) -> Bool {
        guard !value.contains("%") else { return false }
        return IPv4Address(value) != nil || IPv6Address(value) != nil
    }

    private static func probeWithNWConnection(
        host: String,
        port: UInt16,
        timeoutSeconds: TimeInterval
    ) async -> ProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return .failed("invalid port \(port)")
        }
        final class ConnBox: @unchecked Sendable {
            let lock = NSLock()
            var conn: NWConnection?
            var finished = false
            var timeoutItem: DispatchWorkItem?
            var lastWaiting: String?
            var continuation: CheckedContinuation<ProbeResult, Never>?

            func finish(_ result: ProbeResult) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let item = timeoutItem
                timeoutItem = nil
                let c = conn
                conn = nil
                let cont = continuation
                continuation = nil
                lock.unlock()

                item?.cancel()
                c?.stateUpdateHandler = nil
                c?.cancel()
                cont?.resume(returning: result)
            }
        }

        let box = ConnBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queue = DispatchQueue(label: "com.nilcoast.muxed.resolve.\(UUID().uuidString)")
                let params = NWParameters.tcp
                if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                    ipOpts.version = .any
                }
                let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

                box.lock.lock()
                if box.finished {
                    box.lock.unlock()
                    conn.cancel()
                    continuation.resume(returning: .failed("cancelled"))
                    return
                }
                box.conn = conn
                box.continuation = continuation
                let timeoutItem = DispatchWorkItem {
                    box.lock.lock()
                    let waiting = box.lastWaiting
                    box.lock.unlock()
                    if let waiting {
                        box.finish(.failed("timed out while waiting (\(waiting))"))
                    } else {
                        box.finish(.failed("timed out after \(Int(timeoutSeconds))s"))
                    }
                }
                box.timeoutItem = timeoutItem
                box.lock.unlock()

                queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

                conn.stateUpdateHandler = { connState in
                    switch connState {
                    case .ready:
                        if let resolved = conn.currentPath?.remoteEndpoint.flatMap(formatIP) {
                            box.finish(.resolved(resolved))
                        } else {
                            box.finish(.failed("ready without remote IP"))
                        }
                    case .waiting(let err):
                        box.lock.lock()
                        box.lastWaiting = "\(err)"
                        box.lock.unlock()
                    case .failed(let err):
                        box.finish(.failed("\(err)"))
                    case .cancelled:
                        box.finish(.failed("cancelled"))
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: {
            box.finish(.failed("cancelled"))
        }
    }

    private static func formatIPv4(_ v4: IPv4Address) -> String? {
        guard v4.rawValue.count == MemoryLayout<in_addr>.size else { return nil }
        var addr = in_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dst in
            v4.rawValue.copyBytes(to: dst)
        }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buf)
    }

    private static func formatIP(_ ep: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = ep else { return nil }
        switch host {
        case .ipv4(let v4):
            return formatIPv4(v4)
        case .ipv6(let v6):
            if let mapped = v6.asIPv4 {
                return formatIPv4(mapped)
            }
            guard v6.rawValue.count == MemoryLayout<in6_addr>.size else { return nil }
            var addr = in6_addr()
            _ = withUnsafeMutableBytes(of: &addr) { dst in
                v6.rawValue.copyBytes(to: dst)
            }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buf)
        case .name:
            return nil
        @unknown default:
            return nil
        }
    }
}
