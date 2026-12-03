import Darwin
import Foundation
import OSLog
import Security

enum MitamaStopSocket {
    private static let logger = Logger(subsystem: "dev.mitama.island", category: "island-stop")

    static func request(name: String, requirement: String) -> Bool {
        let path = NSHomeDirectory() + "/Library/Containers/app.mitama.os.mac/Data/" + name
        var address = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            path.withCString { strlcpy(bytes.baseAddress!.assumingMemoryBound(to: CChar.self), $0, bytes.count) }
        }
        let peer = socket(AF_UNIX, SOCK_STREAM, 0)
        guard peer >= 0 else { return false }
        defer { close(peer) }

        guard fcntl(peer, F_SETFD, FD_CLOEXEC) == 0 else { return false }

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var noSignal: Int32 = 1
        guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { return false }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(peer, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            logger.error("Could not connect to mitama recording socket: \(errno)")
            return false
        }
        guard verifiesPeer(peer, requirement: requirement) else { return false }

        var command: UInt8 = 1
        var reply: UInt8 = 0
        let stopped = send(peer, &command, 1, 0) == 1 && recv(peer, &reply, 1, 0) == 1 && reply == 1
        if !stopped { logger.error("The mitama recording socket did not confirm stop: \(errno)") }
        return stopped
    }

    private static func verifiesPeer(_ fd: Int32, requirement: String) -> Bool {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        var expected: SecRequirement?
        var guest: SecCode?
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              Int(length) == MemoryLayout<audit_token_t>.size,
              SecRequirementCreateWithString(requirement as CFString, [], &expected) == errSecSuccess,
              let expected else {
            logger.error("Could not identify mitama recording socket peer: \(errno)")
            return false
        }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: &token) { Data($0) }] as CFDictionary
        let lookup = SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest)
        guard lookup == errSecSuccess, let guest else {
            logger.error("Could not find mitama socket peer: \(lookup)")
            return false
        }
        let validity = SecCodeCheckValidity(guest, [], expected)
        if validity != errSecSuccess { logger.error("Mitama recording socket peer signature was rejected: \(validity)") }
        return validity == errSecSuccess
    }
}
