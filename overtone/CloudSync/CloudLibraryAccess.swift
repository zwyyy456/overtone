import CloudKit
import Foundation
import OvertoneCore

struct CloudLibraryAccess {
    let identifier: String

    static func configured(in bundle: Bundle = .main) -> Self? {
        guard let id = bundle.object(forInfoDictionaryKey: "OvertoneCloudContainer") as? String,
              id.hasPrefix("iCloud."), id.count > 7 else { return nil }
        return Self(identifier: id)
    }

    var rememberedScope: UUID? {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(UUID.init(uuidString:))
    }

    var prefersLocal: Bool { UserDefaults.standard.string(forKey: preferenceKey) == "local" }

    func rememberLocal() { UserDefaults.standard.set("local", forKey: preferenceKey) }

    func remember(_ scope: UUID) {
        UserDefaults.standard.set(scope.uuidString, forKey: preferenceKey)
    }

    func scope(for account: CKRecord.ID) -> UUID {
        SourceItemRef.stableUUID(Data("\(identifier):\(account.recordName)".utf8))
    }

    func directory(in base: URL, scope: UUID?) -> URL {
        guard let scope else { return base }
        return base.appending(path: "CloudSpaces/\(scope.uuidString)", directoryHint: .isDirectory)
    }

    private var preferenceKey: String { "cloud.librarySpace." + identifier }
}
