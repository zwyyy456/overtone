import CloudKit
import Foundation

enum CloudRecordCodec {
    static let type = "OvertoneLibraryRecord"

    static func make(_ upload: CloudUpload, zoneID: CKRecordZone.ID) throws -> CKRecord {
        let id = CKRecord.ID(recordName: upload.record.key.name, zoneID: zoneID)
        let record: CKRecord
        if let systemFields = upload.systemFields {
            let decoder = try NSKeyedUnarchiver(forReadingFrom: systemFields)
            decoder.requiresSecureCoding = true
            defer { decoder.finishDecoding() }
            guard let existing = CKRecord(coder: decoder), existing.recordID == id, existing.recordType == type else {
                throw CloudStoreError.invalidRecord
            }
            record = existing
        } else {
            record = CKRecord(recordType: type, recordID: id)
        }
        record["payload"] = try JSONEncoder().encode(upload.record)
        record["revision"] = NSNumber(value: upload.revision)
        return record
    }

    static func payload(_ record: CKRecord, zoneID: CKRecordZone.ID) throws -> CloudRecord? {
        guard record.recordID.zoneID == zoneID, record.recordType == type else { return nil }
        guard let data = record["payload"] as? Data else { throw CloudStoreError.invalidRecord }
        let payload = try JSONDecoder().decode(CloudRecord.self, from: data)
        guard payload.key.name == record.recordID.recordName else { throw CloudStoreError.invalidRecord }
        return payload
    }

    static func systemFields(_ record: CKRecord) -> Data {
        let encoder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: encoder)
        encoder.finishEncoding()
        return encoder.encodedData
    }
}
