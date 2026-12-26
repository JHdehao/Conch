import Foundation

/// Tailnet host entries written to the guest's `/etc/hosts` so short names and
/// MagicDNS names resolve inside Linux when Conch's built-in Tailscale is on.
enum LinuxTailnet {
    @MainActor
    static func hostsLines(for peers: [Tailscale.Peer]) -> String {
        var lines: [String] = []
        for peer in peers {
            guard let ipv4 = peer.ipv4, !ipv4.isEmpty else { continue }
            var names: [String] = []
            let short = peer.shortName.trimmingCharacters(in: .whitespaces)
            let dns = peer.dnsName.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if !short.isEmpty { names.append(short) }
            if !dns.isEmpty, dns.caseInsensitiveCompare(short) != .orderedSame {
                names.append(dns)
            }
            guard !names.isEmpty else { continue }
            lines.append("\(ipv4)\t\(names.joined(separator: " "))")
        }
        return lines.joined(separator: "\n")
    }
}
