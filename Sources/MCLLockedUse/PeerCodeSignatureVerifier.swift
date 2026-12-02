import Darwin
import Foundation
import Security

public protocol PeerVerifying: Sendable {
    func verify(socket: Int32) throws
}

public struct PeerCodeSignatureVerifier: PeerVerifying {
    public enum VerificationError: Error, Equatable {
        case invalidIdentity, invalidSocket, wrongUser, unavailableIdentity, invalidSignature
    }

    public let identifier: String
    public let teamID: String
    public let allowedUIDs: Set<uid_t>
    public let allowAdHocForDevelopment: Bool
    private let developmentCDHash: Data?

    public init(
        identifier: String, teamID: String, allowedUIDs: Set<uid_t>,
        allowAdHocForDevelopment: Bool = false, developmentCDHash: Data? = nil
    ) throws {
        guard !allowedUIDs.isEmpty,
            !allowAdHocForDevelopment || developmentCDHash?.count == 20
        else { throw VerificationError.invalidIdentity }
        _ = try Self.designatedRequirement(identifier: identifier, teamID: teamID)
        self.identifier = identifier
        self.teamID = teamID
        self.allowedUIDs = allowedUIDs
        self.allowAdHocForDevelopment = allowAdHocForDevelopment
        self.developmentCDHash = developmentCDHash
    }

    public static func designatedRequirement(identifier: String, teamID: String) throws -> SecRequirement {
        let idCharacters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-".utf8
        let teamCharacters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8
        guard (1...255).contains(identifier.utf8.count), identifier.utf8.allSatisfy(idCharacters.contains),
            teamID.utf8.count == 10, teamID.utf8.allSatisfy(teamCharacters.contains)
        else { throw VerificationError.invalidIdentity }
        let expression = """
            anchor apple generic and identifier "\(identifier)" and \
            certificate 1[field.1.2.840.113635.100.6.2.6] exists and \
            certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\(teamID)"
            """
        var result: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &result) == errSecSuccess, let result
        else { throw VerificationError.invalidIdentity }
        return result
    }

    public func verify(socket: Int32) throws {
        let descriptor = fcntl(socket, F_DUPFD_CLOEXEC, 0)
        guard descriptor >= 0 else { throw VerificationError.invalidSocket }
        defer { _ = close(descriptor) }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
            length == MemoryLayout.size(ofValue: token)
        else { throw VerificationError.invalidSocket }
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0, allowedUIDs.contains(user)
        else { throw VerificationError.wrongUser }
        let audit = withUnsafeBytes(of: token) { Data($0) }
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &guest) == errSecSuccess,
            let guest
        else { throw VerificationError.unavailableIdentity }
        let requirement = try Self.designatedRequirement(identifier: identifier, teamID: teamID)
        if SecCodeCheckValidity(guest, [], requirement) == errSecSuccess { return }
        guard allowAdHocForDevelopment, let developmentCDHash, user == geteuid(), user != 0,
            SecCodeCheckValidity(guest, [], nil) == errSecSuccess
        else { throw VerificationError.invalidSignature }
        let hashLiteral = developmentCDHash.map { String(format: "%02x", $0) }.joined()
        let expression = "identifier \"\(identifier)\" and cdhash H\"\(hashLiteral)\""
        var pinned: SecRequirement?
        var staticCode: SecStaticCode?
        var metadata: CFDictionary?
        guard SecRequirementCreateWithString(expression as CFString, [], &pinned) == errSecSuccess, let pinned,
            SecCodeCheckValidity(guest, [], pinned) == errSecSuccess,
            SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(staticCode, [], &metadata) == errSecSuccess,
            let information = metadata as? [String: Any],
            let flags = information[kSecCodeInfoFlags as String] as? NSNumber,
            SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc),
            information[kSecCodeInfoIdentifier as String] as? String == identifier,
            information[kSecCodeInfoUnique as String] as? Data == developmentCDHash
        else { throw VerificationError.invalidSignature }
    }
}
