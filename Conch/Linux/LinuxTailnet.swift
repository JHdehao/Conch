import Foundation

/// Tailnet host entries written to the guest's `/etc/hosts` so short names and
/// MagicDNS names resolve inside Linux when Conch's built-in Tailscale is on.
enum LinuxTailnet {
    @MainActor
    static func hostsLines(for peers: [Tailscale.Peer]) -> String {
        var lines: [String] = []
        for peer in peers {
            guard let ipv4 = peer.ipv4, isValidIPv4(ipv4) else { continue }
            var names: [String] = []
            let short = peer.shortName.trimmingCharacters(in: .whitespaces)
            let dns = peer.dnsName.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if !short.isEmpty {
                guard isValidHostname(short) else { continue }
                names.append(short)
            }
            if !dns.isEmpty, dns.caseInsensitiveCompare(short) != .orderedSame {
                guard isValidHostname(dns) else { continue }
                names.append(dns)
            }
            guard !names.isEmpty else { continue }
            lines.append("\(ipv4)\t\(names.joined(separator: " "))")
        }
        return lines.joined(separator: "\n")
    }

    private static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part), number >= 0, number <= 255 else { return false }
        }
        return true
    }

    private static func isValidHostname(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 253 else { return false }
        let bytes = Array(value.utf8)
        guard let first = bytes.first, first != UInt8(ascii: "-") else { return false }
        return bytes.allSatisfy { byte in
            (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ||
            (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) ||
            (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) ||
            byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-")
        }
    }
}
