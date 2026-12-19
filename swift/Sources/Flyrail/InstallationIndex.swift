import Foundation

package enum InstallationIndex {
    package static func key(bundleID: String, target: InstallationTarget) throws -> String {
        try StateKey.index(bundleID: bundleID, contextDigest: target.contextDigest)
    }

    package static func read(bundleID: String, target: InstallationTarget) throws -> Index? {
        try readRecord(bundleID: bundleID, target: target)?.index
    }

    package static func readRecord(bundleID: String, target: InstallationTarget) throws -> IndexRecord? {
        let loadout = target.context.contains { $0.0 == "destination" && $0.1 == "loadout" }
        return try readRecord(target.store, key: key(bundleID: bundleID, target: target), loadout: loadout)
    }

    package static func readRecord(_ store: any StateStore, key: String, loadout: Bool = false) throws -> IndexRecord? {
        guard let raw = try StateRecords.raw(store, key: key) else { return nil }
        let record: IndexRecord
        do {
            record = try StateCodec.decodeMetadata(
                raw,
                as: IndexRecord.self,
                tag: "Index",
                alternateTag: "LoadoutIndex",
            )
            if record.activation == nil, try StateCodec.encode(record) != raw {
                throw FlyrailValueError("record is not canonical")
            }
        } catch let error as FlyrailValueError {
            if loadout || StateCodec.recordTag(raw) == "LoadoutIndex" {
                throw invalidLoadoutIndex(store)
            }
            let message = error.message == "metadata record has the wrong type" ? "record has the wrong type" :
                error.message
            throw StateRecords.failure(store, .invalidState, "\(key): \(message)")
        }
        if key != StateKey.index(bundleID: record.index.bundleID, contextDigest: record.index.contextDigest) {
            if loadout || record.activation != nil {
                throw invalidLoadoutIndex(store)
            }
            throw TargetError(
                code: .invalidState, message: "installation index context disagrees", path: store.location,
            )
        }
        return record
    }

    private static func invalidLoadoutIndex(_ store: any StateStore) -> TargetError {
        StateRecords.failure(store, .invalidState, "Loadout activation index is invalid")
    }

    package static func expectsReceipt(_ record: IndexRecord?, resource: ResourceRef) -> Bool {
        let index = record?.index
        return record?.activation?.retained.contains(where: { $0.resource == resource }) == true ||
            [index?.current, index?.previous].compactMap(\.self).contains { generation in
                generation.membership.contains { $0.resource == resource }
            }
    }

    package static func isPending(_ index: Index?) -> Bool {
        guard let index else { return false }
        return index.pending != nil || index.previous != nil || !index.residual.isEmpty
    }
}
