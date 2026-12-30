import CryptoKit
import Foundation

/// An opaque identity for a matched pad. Only the digest survives construction.
struct PadFingerprint: Hashable, Sendable {
    fileprivate let digest: Data

    init?(product: Int?, serial: String?) {
        guard let product, let model = UInt16(exactly: product), model > 0,
              let serial, (1...256).contains(serial.utf8.count),
              serial == serial.trimmingCharacters(in: .whitespacesAndNewlines),
              serial.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var hash = SHA256()
        hash.update(data: Data("sh.trav.beckon.pad-fingerprint.v1\0".utf8))
        var modelBytes = model.bigEndian
        withUnsafeBytes(of: &modelBytes) { hash.update(bufferPointer: $0) }
        hash.update(data: Data(serial.utf8))
        digest = Data(hash.finalize())
    }
}

/// Records approval for the exact configuration reviewed with this pad and profile.
struct LocalApproval: Hashable, Sendable {
    fileprivate let digest: Data

    private struct Configuration: Encodable {
        let profile: Int
        let layoutRevision: String
        let preferences: PadPreferenceDocument
        let integrations: IntegrationSettings?
    }

    init?(pad: PadFingerprint, profile: Int, layout: InputLayout, preferences: PadPreferences,
          integrations: IntegrationSettings = .init()) {
        guard layout.profiles.indices.contains(profile), !layout.profiles[profile].isEmpty,
              (try? preferences.validate()) != nil else { return nil }
        let configuration = Configuration(profile: profile, layoutRevision: layout.revision,
                                          preferences: PadPreferenceDocument(preferences),
                                          integrations: integrations == .init() ? nil : integrations)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(configuration) else { return nil }
        var hash = SHA256()
        // v2 requires a fresh review before using a saved global shortcut without
        // the old companion checks. A v1 approval cannot carry over to this build.
        hash.update(data: Data("sh.trav.beckon.local-approval.v2\0".utf8))
        hash.update(data: pad.digest)
        hash.update(data: bytes)
        digest = Data(hash.finalize())
    }

    fileprivate init?(storedDigest: Data) {
        guard storedDigest.count == SHA256.byteCount else { return nil }
        digest = storedDigest
    }
}

@MainActor
struct LocalApprovalStore {
    static let key = "localApprovalReceipt.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    var current: LocalApproval? {
        get { defaults.data(forKey: Self.key).flatMap(LocalApproval.init(storedDigest:)) }
        nonmutating set {
            if let newValue {
                defaults.set(newValue.digest, forKey: Self.key)
            } else {
                defaults.removeObject(forKey: Self.key)
            }
        }
    }
}
