import Foundation

struct RideGroup: Codable, Equatable, Identifiable, Sendable {
    var id: String { joinCode }

    var name: String
    let joinCode: String
    let createdAt: Date
    var memberIDs: [RidePeerID]

    init(
        name: String,
        joinCode: String = RideGroup.makeJoinCode(),
        createdAt: Date = Date(),
        memberIDs: [RidePeerID] = []
    ) {
        self.name = RideGroup.normalizedName(name)
        self.joinCode = RideGroup.normalizedCode(joinCode)
        self.createdAt = createdAt
        self.memberIDs = memberIDs
    }

    var invitePayload: String {
        RideGroupInvite(groupName: name, joinCode: joinCode).payload
    }

    static func normalizedCode(_ code: String) -> String {
        String(code.filter { $0.isNumber }.prefix(6))
    }

    static func normalizedName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "ツーリンググループ" : String(trimmed.prefix(24))
    }

    static func makeJoinCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }
}

struct RideGroupInvite: Codable, Equatable, Sendable {
    static let protocolVersion: UInt8 = 1
    static let prefix = "ridetalk://group/"

    let version: UInt8
    let groupName: String
    let joinCode: String

    init(groupName: String, joinCode: String) {
        self.version = Self.protocolVersion
        self.groupName = RideGroup.normalizedName(groupName)
        self.joinCode = RideGroup.normalizedCode(joinCode)
    }

    var payload: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        let base64URL = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Self.prefix + base64URL
    }

    init?(payload: String) {
        guard payload.hasPrefix(Self.prefix) else { return nil }
        var encoded = String(payload.dropFirst(Self.prefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = encoded.count % 4
        if remainder != 0 {
            encoded += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: encoded),
              let decoded = try? JSONDecoder().decode(Self.self, from: data),
              decoded.version == Self.protocolVersion,
              RideGroup.normalizedCode(decoded.joinCode).count == 6 else {
            return nil
        }
        self = decoded
    }
}

enum RideGroupError: LocalizedError {
    case invalidJoinCode
    case invalidInvite

    var errorDescription: String? {
        switch self {
        case .invalidJoinCode:
            "参加コードは6桁の数字で入力してください"
        case .invalidInvite:
            "RideTalkの有効なQRコードではありません"
        }
    }
}
