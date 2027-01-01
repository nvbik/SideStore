//
//  DirectLockdownManager.swift
//  SideStore
//
//  Independent Swift implementation of VPN-less local lockdownd probing and
//  interface discovery via dual-stack AF_INET6 socket bound to lo0
//  (IPV6_V6ONLY = 0, IPV6_BOUND_IF = lo0 -> ::ffff:<local_ipv4>:62078).
//

import Foundation
import Darwin

public struct DirectLockdownCandidate: Identifiable, Equatable, Sendable {
    public var id: String { "\(interfaceName):\(ip)" }
    public let interfaceName: String
    public let ip: String
    public let isHotspot: Bool

    public var roleLabel: String {
        isHotspot ? "Điểm truy cập cá nhân (Hotspot)" : "Wi-Fi"
    }
}

public struct DirectLockdownProbeResult: Equatable, Sendable {
    public let reachable: Bool
    public let candidate: DirectLockdownCandidate?
    public let queryType: String?
    public let latencyMs: Int?
    public let errorMessage: String?
}

public enum DirectLockdownError: LocalizedError {
    case noLocalInterface
    case loopbackInterfaceMissing
    case invalidIPv4Address(String)
    case socketCreationFailed(Int32)
    case socketOptionFailed(String, Int32)
    case connectFailed(Int32)
    case connectTimeout
    case ioFailed(String)
    case invalidPlistResponse

    public var errorDescription: String? {
        switch self {
        case .noLocalInterface:
            return "Không tìm thấy giao diện Wi-Fi (en0) hoặc Điểm truy cập cá nhân (bridge100) đang hoạt động."
        case .loopbackInterfaceMissing:
            return "Không tìm thấy giao diện loopback lo0."
        case .invalidIPv4Address(let ip):
            return "Địa chỉ IPv4 không hợp lệ: \(ip)."
        case .socketCreationFailed(let code):
            return "Không thể tạo socket AF_INET6 (errno \(code): \(String(cString: strerror(code))))."
        case .socketOptionFailed(let opt, let code):
            return "Thiết lập \(opt) thất bại (errno \(code): \(String(cString: strerror(code))))."
        case .connectFailed(let code):
            return "Kết nối trực tiếp tới lockdownd thất bại (errno \(code): \(String(cString: strerror(code))))."
        case .connectTimeout:
            return "Hết thời gian chờ khi kết nối tới lockdownd (cổng 62078)."
        case .ioFailed(let detail):
            return "Lỗi đọc/ghi lockdownd: \(detail)."
        case .invalidPlistResponse:
            return "Phản hồi QueryType từ lockdownd không hợp lệ."
        }
    }
}

public final class DirectLockdownManager: @unchecked Sendable {
    public static let shared = DirectLockdownManager()

    private init() {}

    /// Discovers active local IPv4 interfaces suitable for direct lockdownd access:
    /// prioritizes Wi-Fi (`en0`, then other `en*`) and Personal Hotspot (`bridge100`, then other `bridge*`).
    public func discoverCandidates() -> [DirectLockdownCandidate] {
        var addrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrsPointer) == 0, let firstAddr = addrsPointer else {
            return []
        }
        defer { freeifaddrs(addrsPointer) }

        var results: [DirectLockdownCandidate] = []
        var seen = Set<String>()
        var current: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let ptr = current {
            let iface = ptr.pointee
            current = iface.ifa_next

            guard let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let flags = Int32(iface.ifa_flags)
            let requiredFlags = IFF_UP | IFF_RUNNING
            guard (flags & requiredFlags) == requiredFlags else { continue }
            guard (flags & (IFF_LOOPBACK | IFF_POINTOPOINT)) == 0 else { continue }

            let name = String(cString: iface.ifa_name)
            let isWifi = name.hasPrefix("en")
            let isHotspot = name.hasPrefix("bridge")
            guard isWifi || isHotspot else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard status == 0 else { continue }

            let ip = String(cString: hostBuffer)
            guard !ip.isEmpty,
                  !ip.hasPrefix("127."),
                  !ip.hasPrefix("169.254."),
                  ip != "0.0.0.0" else {
                continue
            }

            let key = "\(name):\(ip)"
            if seen.insert(key).inserted {
                results.append(DirectLockdownCandidate(interfaceName: name, ip: ip, isHotspot: isHotspot))
            }
        }

        return results.sorted { lhs, rhs in
            Self.interfacePriority(lhs.interfaceName) < Self.interfacePriority(rhs.interfaceName)
        }
    }

    public func preferredCandidate() -> DirectLockdownCandidate? {
        discoverCandidates().first
    }

    private static func interfacePriority(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name.hasPrefix("en") { return 1 }
        if name == "bridge100" { return 2 }
        if name.hasPrefix("bridge") { return 3 }
        return 10
    }

    /// Opens a dual-stack AF_INET6 TCP socket bound to `lo0` and connects to `::ffff:<ipv4>:<port>`.
    public func openDirectSocket(
        to ipv4: String,
        port: UInt16 = AppConstants.Minimuxer.lockdowndPort,
        timeoutMs: Int32 = 2500
    ) -> Result<Int32, DirectLockdownError> {
        var ipv4Addr = in_addr()
        guard ipv4.withCString({ inet_pton(AF_INET, $0, &ipv4Addr) }) == 1 else {
            return .failure(.invalidIPv4Address(ipv4))
        }

        let loIndex = if_nametoindex("lo0")
        guard loIndex != 0 else {
            return .failure(.loopbackInterfaceMissing)
        }

        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            return .failure(.socketCreationFailed(errno))
        }

        var closedOnError = false
        func fail(_ err: DirectLockdownError) -> Result<Int32, DirectLockdownError> {
            if !closedOnError {
                Darwin.close(fd)
                closedOnError = true
            }
            return .failure(err)
        }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var v6Only: Int32 = 0
        if setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            return fail(.socketOptionFailed("IPV6_V6ONLY", errno))
        }

        var boundIf = loIndex
        if setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &boundIf, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
            return fail(.socketOptionFailed("IPV6_BOUND_IF(lo0)", errno))
        }

        // Build IPv4-mapped IPv6 address ::ffff:a.b.c.d
        let mappedString = "::ffff:\(ipv4)"
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        guard mappedString.withCString({ inet_pton(AF_INET6, $0, &sin6.sin6_addr) }) == 1 else {
            return fail(.invalidIPv4Address(ipv4))
        }

        let origFlags = fcntl(fd, F_GETFL, 0)
        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        }

        let connectResult: Int32 = withUnsafePointer(to: &sin6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }

        if connectResult != 0 {
            let err = errno
            if err != EINPROGRESS {
                return fail(.connectFailed(err))
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pollRes = poll(&pfd, 1, timeoutMs)
            if pollRes == 0 {
                return fail(.connectTimeout)
            } else if pollRes < 0 {
                return fail(.connectFailed(errno))
            }

            var soError: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) != 0 {
                return fail(.connectFailed(errno))
            }
            if soError != 0 {
                return fail(.connectFailed(soError))
            }
        }

        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags)
        }

        var tv = timeval(tv_sec: Int(timeoutMs / 1000), tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        return .success(fd)
    }

    /// Probes local `lockdownd` over the VPN-less dual-stack loopback socket by sending a `QueryType` plist.
    public func probeDirectLockdown(
        port: UInt16 = AppConstants.Minimuxer.lockdowndPort,
        timeoutMs: Int32 = 2500
    ) async -> DirectLockdownProbeResult {
        let result: DirectLockdownProbeResult = await Task.detached(priority: .userInitiated) {
            let candidates = self.discoverCandidates()
            guard !candidates.isEmpty else {
                return DirectLockdownProbeResult(
                    reachable: false,
                    candidate: nil,
                    queryType: nil,
                    latencyMs: nil,
                    errorMessage: DirectLockdownError.noLocalInterface.localizedDescription
                )
            }

            var lastError: String = DirectLockdownError.connectTimeout.localizedDescription
            var lastCandidate: DirectLockdownCandidate? = candidates.first

            for candidate in candidates {
                lastCandidate = candidate
                let startTime = Date()

                switch self.openDirectSocket(to: candidate.ip, port: port, timeoutMs: timeoutMs) {
                case .failure(let error):
                    lastError = error.localizedDescription
                    continue
                case .success(let fd):
                    defer { Darwin.close(fd) }
                    do {
                        let queryType = try self.performQueryTypeHandshake(fd: fd)
                        let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
                        return DirectLockdownProbeResult(
                            reachable: true,
                            candidate: candidate,
                            queryType: queryType,
                            latencyMs: elapsedMs,
                            errorMessage: nil
                        )
                    } catch {
                        lastError = error.localizedDescription
                    }
                }
            }

            return DirectLockdownProbeResult(
                reachable: false,
                candidate: lastCandidate,
                queryType: nil,
                latencyMs: nil,
                errorMessage: lastError
            )
        }.value

        await MainActor.run {
            let config = ConnectionConfig.shared
            config.directLockdownInterface = result.candidate?.interfaceName
            config.directLockdownIp = result.candidate?.ip
            config.directLockdownReachable = result.reachable
        }

        return result
    }

    private func performQueryTypeHandshake(fd: Int32) throws -> String {
        let requestDict: [String: Any] = [
            "Label": "SideStore",
            "Request": "QueryType"
        ]
        let payload = try PropertyListSerialization.data(fromPropertyList: requestDict, format: .xml, options: 0)
        var lengthBE = UInt32(payload.count).bigEndian
        var framed = Data(bytes: &lengthBE, count: 4)
        framed.append(payload)

        try sendAll(fd: fd, data: framed)

        let header = try recvExact(fd: fd, count: 4)
        let responseLength = header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        guard responseLength > 0 && responseLength <= 65_536 else {
            throw DirectLockdownError.invalidPlistResponse
        }

        let responseData = try recvExact(fd: fd, count: Int(responseLength))
        guard let plist = try PropertyListSerialization.propertyList(from: responseData, options: [], format: nil) as? [String: Any],
              let typeValue = plist["Type"] as? String,
              !typeValue.isEmpty else {
            throw DirectLockdownError.invalidPlistResponse
        }
        return typeValue
    }

    private func sendAll(fd: Int32, data: Data) throws {
        var totalSent = 0
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while totalSent < data.count {
                let n = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw DirectLockdownError.ioFailed("send errno \(errno)")
                }
                if n == 0 {
                    throw DirectLockdownError.ioFailed("kết nối bị đóng khi gửi")
                }
                totalSent += n
            }
        }
    }

    private func recvExact(fd: Int32, count: Int) throws -> Data {
        var buffer = Data(count: count)
        var totalRead = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while totalRead < count {
                let n = Darwin.recv(fd, base.advanced(by: totalRead), count - totalRead, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw DirectLockdownError.ioFailed("recv errno \(errno)")
                }
                if n == 0 {
                    throw DirectLockdownError.ioFailed("lockdownd đóng kết nối sớm")
                }
                totalRead += n
            }
        }
        return buffer
    }
}
