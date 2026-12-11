import Foundation

enum AuthMode: String, CaseIterable, Identifiable {
    case sshKey = "SSH Key"
    case password = "Password"
    var id: String { rawValue }
}

enum DNSResolver: String, CaseIterable, Identifiable {
    case cloudflare = "1.1.1.1"
    case google = "8.8.8.8"
    var id: String { rawValue }
}

enum NodeProtocol: String, CaseIterable, Identifiable {
    case hysteria2 = "hysteria2"
    case vless = "vless"
    var id: String { rawValue }
    var displayLabel: String {
        switch self {
        case .hysteria2: return "Hysteria2"
        case .vless: return "VLESS"
        }
    }
}

struct ServerStatusInfo: Codable {
    var ip: String = ""
    var isp: String = ""
    var ipType: String = ""
    var location: String = ""
    var ptr: String = ""
    var vnstatUpGiB: Double = 0
    var vnstatDownGiB: Double = 0
    var vnstatTotalGiB: Double = 800
    var subFilePath: String = ""

    var vnstatUsedGiB: Double { vnstatUpGiB + vnstatDownGiB }
    var vnstatSummary: String {
        String(format: "%.2f GiB (↑ %.2f + ↓ %.2f) / %.0f GiB",
               vnstatUsedGiB, vnstatUpGiB, vnstatDownGiB, vnstatTotalGiB)
    }
    var vnstatProgress: Double {
        guard vnstatTotalGiB > 0 else { return 0 }
        return min(max(vnstatUsedGiB / vnstatTotalGiB, 0), 1)
    }
}

struct SubEntry: Identifiable, Codable, Equatable {
    var id: Int               // Original line index in the subscription file
    var proto: String         // "hysteria2" or "vless"
    var tag: String           // Outbound / user tag (e.g. "node1", "node2")
    var baseURI: String       // Everything before '#'
    var displayName: String   // URL-decoded fragment after '#'
}

struct TargetNode: Identifiable, Codable, Equatable {
    var id: String            // Target key (resolved IP or tag)
    var index: Int            // 1-based Node #x
    var targetHost: String    // DDNS or static IP
    var ip: String
    var isp: String
    var ipType: String
    var location: String
    var hasHysteria2: Bool
    var hasVless: Bool
    var entries: [SubEntry]   // Protocols pointing to this target IP
}

struct RemoteFetchPayload: Codable {
    var server: ServerStatusInfo
    var nodes: [TargetNode]
    var totalLines: Int
}
