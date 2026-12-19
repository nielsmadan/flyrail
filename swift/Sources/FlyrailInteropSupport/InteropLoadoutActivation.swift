import Flyrail
import Foundation

enum InteropLoadoutActivation {
    private struct Request: Decodable {
        struct Location: Decodable {
            let root: String
            let profile: String
            let sourceName: String
            let sourcePath: String
        }

        struct Token: Decodable {
            let bundleId: String
            let contextDigest: String
            let activationId: String
        }

        let action: String
        let bundleId: String
        let location: Location
        let store: String
        let home: String
        let bundle: String?
        let token: Token?
        let fault: String?

        func plan(location: LoadoutLocation, store: any StateStore) throws -> LoadoutPreview {
            guard let bundle, case let .available(setup) = try discoverLoadout(home: ResourcePath(home)) else {
                throw FlyrailValueError("invalid activation source request")
            }
            let source = try FlyrailBundle(directory: ResourcePath(bundle))
            let destination = try setup.select(source: location.sourceName, harnesses: [.claude])
            guard source.identity.id == bundleId, destination.location == location else {
                throw FlyrailValueError("activation source does not match request")
            }
            return try previewLoadout(bundle: source, destination: destination, store: store,
                                      options: LoadoutOptions(platform: .macOS))
        }
    }

    static func run(_ input: Data) throws -> Data {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let request = try decoder.decode(Request.self, from: input)
        let location = try LoadoutLocation(root: ResourcePath(request.location.root), profile: request.location.profile,
                                           sourceName: request.location.sourceName,
                                           sourcePath: ResourcePath(request.location.sourcePath))
        let store = try ActivationFaultStore(path: ResourcePath(request.store), fault: request.fault)
        let result: InstallationResult?
        let activation: LoadoutActivationObservation?
        switch request.action {
        case "apply":
            result = try applyLoadout(request.plan(location: location, store: store)).lifecycle
            activation = nil
        case "remove":
            result = try applyLoadout(previewLoadoutRemoval(bundleID: request.bundleId, location: location,
                                                            store: store)).lifecycle
            activation = nil
        case "recover":
            result = try recoverLoadout(bundleID: request.bundleId, location: location, store: store).lifecycle
            activation = nil
        case "confirm":
            guard let fields = request.token else { throw FlyrailValueError("missing activation token") }
            let token = try LoadoutActivationToken(bundleID: fields.bundleId, contextDigest: fields.contextDigest,
                                                   activationID: fields.activationId)
            let confirmed = try applyLoadoutConfirmation(previewLoadoutConfirmation(token: token, location: location,
                                                                                    store: store))
            result = confirmed.lifecycle
            activation = confirmed.activation
        case "inspect":
            result = nil
            activation = nil
        default: throw FlyrailValueError("unknown activation action")
        }
        let source = try result?.observation ?? inspectLoadout(bundleID: request.bundleId, location: location,
                                                               store: store)
        let observed = try activation ?? inspectLoadoutActivation(bundleID: request.bundleId, location: location,
                                                                  store: store)
        return try StateCodec.encodeRecord(.object([
            ("status", result.map { .string($0.status.rawValue) } ?? .null),
            ("error", errorValue(result?.error)),
            ("source", .object([
                ("current", .boolean(source.isCurrent)),
                ("pending", .boolean(source.pending)),
                ("version", source.version.map(JSONValue.string) ?? .null),
            ])),
            ("activation", .object([
                ("phase", .string(observed.phase.rawValue)),
                ("token", observed.token.map(tokenValue) ?? .null),
                ("retained_assets", .array(observed.retainedAssets.map { .string($0.displayString) })),
                ("error", errorValue(observed.error)),
            ])),
        ]))
    }

    private static func tokenValue(_ token: LoadoutActivationToken) -> JSONValue {
        .object([
            ("bundle_id", .string(token.bundleID)),
            ("context_digest", .string(token.contextDigest)),
            ("activation_id", .string(token.activationID)),
        ])
    }

    private static func errorValue(_ error: TargetError?) -> JSONValue {
        guard let error else { return .null }
        return .object([
            ("code", .string(error.code.rawValue)),
            ("message", .string(error.message)),
            ("path", error.path.map { .string($0.displayString) } ?? .null),
            ("errno", error.errno.map { .number(String($0)) } ?? .null),
        ])
    }
}

private final class ActivationFaultStore: StateStore, @unchecked Sendable {
    private let store: DirectoryStore
    private let fault: String?
    private let lock = NSLock()
    private var retirements = 0

    init(path: ResourcePath, fault: String?) throws {
        store = try DirectoryStore(path)
        self.fault = fault
    }

    var location: ResourcePath? {
        store.location
    }

    var stagingDirectory: ResourcePath? {
        store.stagingDirectory
    }

    func read(_ key: String) throws -> Data? {
        try store.read(key)
    }

    func delete(_ key: String, expected: Data) throws -> Bool {
        try store.delete(key, expected: expected)
    }

    func keys(prefix: String) throws -> [String] {
        try store.keys(prefix: prefix)
    }

    func lock(_ name: String, timeout: Duration) throws -> StoreLock {
        try store.lock(name, timeout: timeout)
    }

    func write(_ key: String, value: Data, expected: Data?) throws -> Bool {
        if fault == "final-index", key.hasPrefix("index/"),
           let record = try StateCodec.decode(value, as: IndexRecord.self).activation,
           !InstallationIndex.isPending(record.index), record.phase == .pending || record.phase == .confirmed
        {
            return false
        }
        if fault == "second-retirement", key.hasSuffix("/preparation"), lock.withLock({
            retirements += 1
            return retirements == 2
        }) {
            return false
        }
        return try store.write(key, value: value, expected: expected)
    }
}
