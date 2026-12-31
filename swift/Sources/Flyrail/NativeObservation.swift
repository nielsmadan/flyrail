import Darwin
import Foundation

package struct NativeResourceSnapshot: Sendable, Equatable {
    package let revision: Revision
    package let ancestors: [Ancestor]
    package let stamps: [NativeStamp]
}

package struct NativeContainerSnapshot: Sendable, Equatable {
    package let revision: Revision
    package let occupied: Set<String>
}

package enum NativeObservation {
    package static func snapshot(
        _ path: ResourcePath, limits: NativeLimits = .default,
    ) throws -> NativeResourceSnapshot {
        if String(bytes: path.platformBytes, encoding: .utf8) == nil {
            throw nativeFailure(.unsafePath, "nonportable resource path", path)
        }
        guard let parent = try NativeFilesystem.parent(path) else {
            let before = try ancestors(path)
            guard try NativeFilesystem.parent(path) == nil, try ancestors(path) == before else {
                throw nativeFailure(.concurrentChange, "resource ancestor changed", path)
            }
            return try NativeResourceSnapshot(revision: Revision(), ancestors: before, stamps: [])
        }
        let walker = NativeRevisionWalk(limits: limits)
        _ = try walker.walk(parent.descriptor, name: parent.name, path: path, relative: "", depth: 0)
        try walker.finish(parent.descriptor)
        try parent.validate()
        if walker.nodes.isEmpty,
           try NativeFilesystem.metadata(parent.descriptor.raw, name: parent.name, path: path) != nil
        {
            throw nativeFailure(.concurrentChange, "path changed during inspection", path)
        }
        let ordered = walker.nodes.indices.sorted { utf8Less(walker.nodes[$0].path, walker.nodes[$1].path) }
        return try NativeResourceSnapshot(
            revision: Revision(nodes: ordered.map { walker.nodes[$0] }),
            ancestors: parent.ancestors, stamps: ordered.map { walker.bindings[$0].stamp },
        )
    }

    package static func container(
        _ root: ResourcePath, selectors: [String], limits: NativeLimits = .default,
    ) throws -> NativeContainerSnapshot {
        let selected = outermost(selectors)
        try requireOneSpelling(selected, in: root)
        guard let parent = try NativeFilesystem.parent(root) else {
            return try NativeContainerSnapshot(revision: snapshot(root, limits: limits).revision, occupied: [])
        }
        let walker = NativeRevisionWalk(limits: limits)
        _ = try walker.container(
            parent.descriptor, name: parent.name, path: root, relative: "", selected: selected,
        )
        try walker.finish(parent.descriptor)
        try parent.validate()
        if walker.nodes.isEmpty,
           try NativeFilesystem.metadata(parent.descriptor.raw, name: parent.name, path: root) != nil
        {
            throw nativeFailure(.concurrentChange, "path changed during inspection", root)
        }
        return try NativeContainerSnapshot(
            revision: Revision(nodes: walker.nodes.sorted { utf8Less($0.path, $1.path) }), occupied: walker.occupied,
        )
    }

    private static func requireOneSpelling(_ selectors: [String], in root: ResourcePath) throws {
        var spellings: [String: String] = [:]
        for path in selectors.flatMap(Flyrail.ancestors) {
            guard exactTextEqual(spellings[portablePathKey(path), default: path], path) else {
                throw try nativeFailure(.unsafePath, "managed directory spelling mismatch", appendPath(root, path))
            }
            spellings[portablePathKey(path)] = path
        }
    }

    package static func resource(_ resource: ResourceRef, selectors: [String]) throws -> NativeContainerSnapshot {
        guard resource.kind == .skillContainer else {
            return try NativeContainerSnapshot(revision: snapshot(resource.destination).revision, occupied: [])
        }
        return try container(resource.destination, selectors: selectors)
    }

    package static func directory(_ parent: NativeParent, relative: String) throws -> Node? {
        let walker = NativeRevisionWalk(limits: .default)
        _ = try walker.container(
            parent.descriptor, name: parent.name, path: parent.path, relative: "", selected: [],
        )
        try walker.finish(parent.descriptor)
        return try walker.nodes.first?.moved(to: relative)
    }

    package static func ancestors(_ path: ResourcePath) throws -> [Ancestor] {
        var selected = path
        while true {
            if let parent = try NativeFilesystem.parent(selected) {
                try parent.validate()
                return parent.ancestors
            }
            let parts = try NativeFilesystem.components(selected)
            selected = try ResourcePath(platformBytes: [47] + parts.dropLast().joined(separator: [47]))
        }
    }

    package static func require(_ path: ResourcePath, _ expected: NativeResourceSnapshot) throws {
        guard try snapshot(path) == expected else {
            throw nativeFailure(.concurrentChange, "complete resource revision changed", path)
        }
    }

    package static func requireRevision(_ path: ResourcePath, _ revision: Revision) throws {
        guard try snapshot(path).revision == revision else {
            throw nativeFailure(.concurrentChange, "complete resource revision changed", path)
        }
    }

    package static func requireResource(
        _ resource: ResourceRef, selectors: [String], revision: Revision,
    ) throws {
        guard try self.resource(resource, selectors: selectors).revision == revision else {
            throw nativeFailure(.concurrentChange, "complete resource revision changed", resource.destination)
        }
    }
}

private enum NativeEntries: Equatable {
    case complete([[UInt8]])
    case selected(keys: Set<String>, matches: [String: [[UInt8]]])
}

private struct NativeNodeBinding {
    let name: [UInt8]
    let path: ResourcePath
    let stamp: NativeStamp
    let security: Data
    let entries: NativeEntries?
    var children: [Int] = []
}

private final class NativeRevisionWalk {
    let limits: NativeLimits
    var totalBytes = 0
    var nodes: [Node] = []
    var bindings: [NativeNodeBinding] = []
    var occupied: Set<String> = []

    init(limits: NativeLimits) {
        self.limits = limits
    }

    func walk(
        _ parent: NativeDescriptor, name: [UInt8], path: ResourcePath, relative: String, depth: Int,
    ) throws -> Int? {
        guard nodes.count < limits.maximumNodes, depth <= limits.maximumDepth else {
            throw nativeIO(ENOTSUP, message: "resource exceeds the node limit", path: path)
        }
        guard let before = try NativeFilesystem.metadata(parent.raw, name: name, path: path) else {
            if depth > 0 {
                throw nativeFailure(.concurrentChange, "listed path disappeared during inspection", path)
            }
            return nil
        }
        try NativeFilesystem.ordinary(before, path: path)
        try NativeFilesystem.resourceMode(before.st_mode, path: path)
        let isDirectory = before.st_mode & S_IFMT == S_IFDIR
        let descriptor = try NativeFilesystem.open(parent.raw, name: name, directory: isDirectory, path: path)
        let opened = try NativeFilesystem.stat(descriptor, path: path)
        guard NativeStamp(before) == NativeStamp(opened) else {
            throw nativeFailure(.concurrentChange, "file changed while opening", path)
        }
        let security = try NativeSecurity.capture(descriptor.raw, path: path)
        let data = try isDirectory ? nil : NativeFilesystem.read(
            descriptor, path: path, maximumBytes: min(limits.maximumFileBytes, limits.maximumTotalBytes - totalBytes),
        )
        totalBytes += data?.count ?? 0
        let names = try isDirectory
            ? NativeFilesystem.portableNames(descriptor, path: path, limit: limits.maximumNodes) : nil
        try record(before, path: path, relative: relative, data: data, security: security)
        let index = bindings.count
        bindings.append(NativeNodeBinding(
            name: name, path: path, stamp: NativeStamp(opened),
            security: security, entries: names.map(NativeEntries.complete),
        ))
        var children: [Int] = []
        for child in names ?? [] {
            guard let text = String(bytes: child, encoding: .utf8) else {
                throw try nativeFailure(.unsafePath, "nonportable resource path", NativeFilesystem.child(path, child))
            }
            if let childIndex = try walk(
                descriptor, name: child, path: NativeFilesystem.child(path, child),
                relative: relative.isEmpty ? text : "\(relative)/\(text)", depth: depth + 1,
            ) {
                children.append(childIndex)
            }
        }
        bindings[index].children = children
        try validate(bindings[index], parent: parent, descriptor: descriptor)
        return index
    }

    func container(
        _ parent: NativeDescriptor, name: [UInt8], path: ResourcePath, relative: String, selected: [String],
    ) throws -> Int? {
        let depth = relative.isEmpty ? 0 : ancestors(relative).count
        guard nodes.count < limits.maximumNodes, depth <= limits.maximumDepth else {
            throw nativeIO(ENOTSUP, message: "resource exceeds the node limit", path: path)
        }
        guard let before = try NativeFilesystem.metadata(parent.raw, name: name, path: path) else {
            if depth > 0 {
                throw nativeFailure(.concurrentChange, "listed path disappeared during inspection", path)
            }
            return nil
        }
        try NativeFilesystem.ordinary(before, path: path)
        guard before.st_mode & S_IFMT == S_IFDIR else {
            guard relative.isEmpty else { throw nativeFailure(.unsafePath, "expected a directory", path) }
            return try walk(parent, name: name, path: path, relative: relative, depth: depth)
        }
        try NativeFilesystem.resourceMode(before.st_mode, path: path)
        let descriptor = try NativeFilesystem.open(parent.raw, name: name, directory: true, path: path)
        let stamp = NativeStamp(before)
        guard try stamp.sameDirectory(as: NativeStamp(NativeFilesystem.stat(descriptor, path: path))) else {
            throw nativeFailure(.concurrentChange, "file changed while opening", path)
        }
        let security = try NativeSecurity.capture(descriptor.raw, path: path)
        try record(before, path: path, relative: relative, data: nil, security: security)
        let names = Set(selected.map { String($0.prefix(while: { $0 != "/" })) })
        let listed = try NativeFilesystem.names(descriptor, path: path, limit: .max)
        let keys = Set(names.map(portablePathKey))
        let matches = matching(listed, keys: keys)
        let index = bindings.count
        bindings.append(NativeNodeBinding(
            name: name, path: path, stamp: stamp, security: security,
            entries: .selected(keys: keys, matches: matches),
        ))
        var children: [Int] = []
        for name in names.sorted(by: utf8Less) {
            guard let found = matches[portablePathKey(name)], let first = found.first else { continue }
            let child = try NativeFilesystem.child(path, Array(name.utf8))
            guard found.count == 1 else { throw nativeFailure(.unsafePath, "portable filename collision", child) }
            guard first == Array(name.utf8) else {
                throw nativeFailure(.unsafePath, "managed directory spelling mismatch", child)
            }
            let inner = relative.isEmpty ? name : "\(relative)/\(name)"
            let selection = selected.filter { isBelow($0, name) }.map {
                String(decoding: $0.utf8.dropFirst(name.utf8.count + 1), as: UTF8.self)
            }
            let childIndex = selected.contains(where: { exactTextEqual($0, name) })
                ? try walk(descriptor, name: first, path: child, relative: inner, depth: depth + 1)
                : try container(descriptor, name: first, path: child, relative: inner, selected: selection)
            if let childIndex {
                children.append(childIndex)
            }
        }
        if !Set(listed).isSubset(of: names.map { Array($0.utf8) }) {
            occupied.insert(relative)
        }
        bindings[index].children = children
        try validate(bindings[index], parent: parent, descriptor: descriptor)
        return index
    }

    private func matching(_ listed: [[UInt8]], keys: Set<String>) -> [String: [[UInt8]]] {
        listed.reduce(into: [:]) { matches, bytes in
            guard let key = String(bytes: bytes, encoding: .utf8).map(portablePathKey), keys.contains(key) else {
                return
            }
            matches[key, default: []].append(bytes)
        }
    }

    private func record(
        _ metadata: stat, path: ResourcePath, relative: String, data: Data?, security: Data,
    ) throws {
        do {
            try nodes.append(Node(
                path: relative, data: data, mode: Count(UInt64(metadata.st_mode & 0o777)),
                uid: Count(UInt64(metadata.st_uid)), gid: Count(UInt64(metadata.st_gid)),
                device: Count(UInt64(UInt32(bitPattern: metadata.st_dev))), inode: Count(metadata.st_ino),
                security: security,
            ))
        } catch let error as FlyrailValueError {
            throw nativeFailure(.unsafePath, error.message, path)
        }
    }

    func finish(_ parent: NativeDescriptor, index: Int = 0) throws {
        guard !bindings.isEmpty else { return }
        let binding = bindings[index]
        let descriptor = try NativeFilesystem.open(
            parent.raw, name: binding.name, directory: binding.entries != nil, path: binding.path,
        )
        try validate(binding, parent: parent, descriptor: descriptor)
        for child in binding.children {
            try finish(descriptor, index: child)
        }
        try validate(binding, parent: parent, descriptor: descriptor)
    }

    private func validate(
        _ binding: NativeNodeBinding, parent: NativeDescriptor, descriptor: NativeDescriptor,
    ) throws {
        let path = binding.path
        let stamp = try NativeStamp(NativeFilesystem.stat(descriptor, path: path))
        let unchanged = if case .selected = binding.entries {
            stamp.sameDirectory(as: binding.stamp)
        } else {
            stamp == binding.stamp
        }
        guard try NativeFilesystem.identity(
            parent.raw, name: binding.name, descriptor: descriptor, path: path,
        ), unchanged else {
            throw nativeFailure(.concurrentChange, "path changed during inspection", path)
        }
        guard try NativeSecurity.capture(descriptor.raw, path: path) == binding.security else {
            throw nativeFailure(.concurrentChange, "security metadata changed", path)
        }
        switch binding.entries {
        case nil: break
        case let .complete(names):
            guard try NativeFilesystem.portableNames(
                descriptor, path: path, limit: limits.maximumNodes,
            ) == names else {
                throw nativeFailure(.concurrentChange, "directory entries changed", path)
            }
        case let .selected(keys, matches):
            let current = try NativeFilesystem.names(descriptor, path: path, limit: .max)
            guard matching(current, keys: keys) == matches else {
                throw nativeFailure(.concurrentChange, "selected directory entries changed", path)
            }
        }
    }
}
