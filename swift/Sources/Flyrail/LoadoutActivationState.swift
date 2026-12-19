import Foundation

public enum LoadoutActivationPhase: String, Sendable, Hashable {
    case untracked
    case pending
    case cleanupPending = "cleanup-pending"
    case confirmed
}

public struct LoadoutActivationToken: Sendable, Hashable {
    public let bundleID: String
    public let contextDigest: String
    public let activationID: String

    public init(bundleID: String, contextDigest: String, activationID: String) throws {
        try validateIdentifier(bundleID, label: "bundle id")
        try hexadecimalIdentity(contextDigest)
        try hexadecimalIdentity(activationID, length: 32)
        self.bundleID = bundleID
        self.contextDigest = contextDigest
        self.activationID = activationID
    }
}

public struct LoadoutActivationObservation: Sendable, Hashable {
    public let phase: LoadoutActivationPhase
    public let token: LoadoutActivationToken?
    public let retainedAssets: [ResourcePath]
    public let error: TargetError?
}

public struct LoadoutConfirmationPreview: Sendable, Hashable {
    public let location: LoadoutLocation
    public let token: LoadoutActivationToken
    public let lifecycle: LifecyclePreview

    public var applicable: Bool {
        lifecycle.applicable
    }
}

public struct LoadoutConfirmationResult: Sendable, Hashable {
    public let location: LoadoutLocation
    public let lifecycle: InstallationResult
    public let activation: LoadoutActivationObservation
}

package struct LoadoutIndex: Sendable, Hashable, StateCodable {
    package let index: Index
    package let activationID: String
    package let phase: LoadoutActivationPhase
    package let retained: [GenerationMember]

    package init(
        index: Index,
        activationID: String,
        phase: LoadoutActivationPhase,
        retained: [GenerationMember],
    ) throws {
        try hexadecimalIdentity(activationID, length: 32)
        guard phase != .untracked else { throw FlyrailValueError("untracked is not a persisted phase") }
        guard phase == .pending || !InstallationIndex.isPending(index) else {
            throw FlyrailValueError("Loadout cleanup requires settled source state")
        }
        guard phase != .confirmed || retained.isEmpty else {
            throw FlyrailValueError("confirmed Loadout index has retained claims")
        }
        let refs = retained.map(\.resource)
        guard refs == destinationOrder(refs), Set(refs.map(\.destination)).count == refs.count else {
            throw FlyrailValueError("retained destinations must be unique and ordered")
        }
        guard retained.allSatisfy({ !$0.claimIDs.isEmpty && $0.claimIDs == $0.claimIDs.sorted(by: utf8Less) }) else {
            throw FlyrailValueError("retained claims must be nonempty and ordered")
        }
        let ids = retained.flatMap(\.claimIDs)
        guard Set(ids).count == ids.count else { throw FlyrailValueError("duplicate retained claim") }
        self.index = index
        self.activationID = activationID
        self.phase = phase
        self.retained = retained
        guard Set(resources.map(\.destination)).count == resources.count else {
            throw FlyrailValueError("Loadout index has conflicting resource kinds")
        }
    }

    package var resources: [ResourceRef] {
        destinationOrder(Array(Set(index.resources + retained.map(\.resource))))
    }

    package var token: LoadoutActivationToken {
        get throws {
            try LoadoutActivationToken(bundleID: index.bundleID, contextDigest: index.contextDigest,
                                       activationID: activationID)
        }
    }

    package func stateRecord() throws -> JSONValue {
        try StateCodec.record("LoadoutIndex", [
            ("index", index.stateRecord()),
            ("activation_id", .string(activationID)),
            ("phase", phase.stateRecord()),
            ("retained", StateCodec.sequence(retained)),
            ("schema_version", .number("1")),
        ])
    }

    package static func fromState(_ value: JSONValue) throws -> Self {
        let fields = try StateFields(value, tag: "LoadoutIndex", names: [
            "index", "activation_id", "phase", "retained", "schema_version",
        ])
        guard try fields.raw("schema_version").signedInteger == 1 else {
            throw FlyrailValueError("Loadout index schema must be 1")
        }
        return try Self(index: fields.decode("index"), activationID: fields.text("activation_id"),
                        phase: fields.decode("phase"), retained: fields.sequence("retained"))
    }
}

extension LoadoutActivationPhase: StateEnumeration {
    package static let stateTag = "LoadoutActivationPhase"
}

package enum IndexRecord: Sendable, Hashable, StateCodable {
    case installation(Index)
    case loadout(LoadoutIndex)

    package var index: Index {
        switch self {
        case let .installation(index): index
        case let .loadout(envelope): envelope.index
        }
    }

    package var activation: LoadoutIndex? {
        if case let .loadout(envelope) = self {
            return envelope
        }
        return nil
    }

    package var resources: [ResourceRef] {
        activation?.resources ?? index.resources
    }

    package func stateRecord() throws -> JSONValue {
        switch self {
        case let .installation(index): try index.stateRecord()
        case let .loadout(envelope): try envelope.stateRecord()
        }
    }

    package static func fromState(_ value: JSONValue) throws -> Self {
        if case let .object(items) = value,
           items.contains(where: { $0.0 == "type" && $0.1 == .string("LoadoutIndex") })
        {
            return try .loadout(LoadoutIndex.fromState(value))
        }
        return try .installation(Index.fromState(value))
    }
}
