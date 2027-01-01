import Darwin
import Foundation

package enum NativeTransactionDirectory {
    private static let maximumLinks = 40

    package static func physicalLocation(_ path: ResourcePath) throws -> ResourcePath {
        var existing = try resolve(NativeAuthority.absolute(path).platformBytes)
        var missing: [[UInt8]] = []
        while !isDirectory(existing), let slash = existing.lastIndex(of: 47), existing != [47] {
            missing.insert(Array(existing[(slash + 1)...]), at: 0)
            existing = slash == 0 ? [47] : Array(existing[..<slash])
        }
        let directory = try ResourcePath(platformBytes: existing)
        let raw = try NativeFilesystem.withName(existing) {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard raw >= 0 else { throw nativeIO(errno, path: directory) }
        let descriptor = NativeDescriptor(raw)
        let opened = try NativeFilesystem.stat(descriptor, path: directory)
        var physical = try NativeFilesystem.physicalPath(descriptor, path: directory)
        var current = stat()
        guard try NativeFilesystem.withName(physical.platformBytes, { lstat($0, &current) }) == 0 else {
            throw nativeIO(errno, path: physical)
        }
        guard opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            throw nativeFailure(.unsafePath, "resource parent changed during canonicalization", directory)
        }
        for (index, name) in missing.enumerated() {
            let spelled = index == 0 ? try aliasedName(descriptor, parent: physical, name: name) : name
            physical = try NativeFilesystem.child(physical, spelled)
        }
        return physical
    }

    private static func aliasedName(
        _ descriptor: NativeDescriptor, parent: ResourcePath, name: [UInt8],
    ) throws -> [UInt8] {
        guard !name.contains(0), let text = String(bytes: name, encoding: .utf8),
              let stored = try? NativeAuthority.matchingNames(descriptor, parent: parent, name: text),
              stored.count == 1, stored[0] != name
        else { return name }
        let candidate = try NativeFilesystem.child(parent, name)
        let actual = try NativeFilesystem.child(parent, stored[0])
        var alias = stat()
        var opened = stat()
        guard try NativeFilesystem.withName(candidate.platformBytes, { lstat($0, &alias) }) == 0,
              try NativeFilesystem.withName(actual.platformBytes, { lstat($0, &opened) }) == 0,
              alias.st_dev == opened.st_dev, alias.st_ino == opened.st_ino
        else { return name }
        return stored[0]
    }

    package static func storePaths(_ store: any StateStore) throws -> [ResourcePath] {
        try [store.location, store.stagingDirectory].compactMap(\.self).map(physicalLocation)
    }

    package static func createParents(of path: ResourcePath) throws -> [Ancestor] {
        let parts = try NativeFilesystem.components(path)
        var created: [Ancestor] = []
        for count in stride(from: 1, to: parts.count, by: 1) {
            let ancestor = try ResourcePath(platformBytes: [47] + parts.prefix(count).joined(separator: [47]))
            guard let parent = try NativeFilesystem.parent(ancestor) else { throw nativeIO(ENOENT, path: ancestor) }
            if try NativeFilesystem.metadata(parent.descriptor.raw, name: parent.name, path: ancestor) != nil {
                continue
            }
            let result = try NativeFilesystem.withName(parent.name) { mkdirat(parent.descriptor.raw, $0, 0o700) }
            if result != 0 {
                let code = errno
                guard code == EEXIST else { throw nativeIO(code, path: ancestor) }
                continue
            }
            let directory = try NativeFilesystem.open(
                parent.descriptor.raw, name: parent.name, directory: true, path: ancestor,
            )
            try created.append(NativeFilesystem.ancestor(directory, path: ancestor))
        }
        return created
    }

    package static func createStoreParents(_ store: any StateStore) throws -> [Ancestor] {
        var created: [Ancestor] = []
        if let location = store.location {
            created += try createParents(of: physicalLocation(location))
        }
        if let staging = store.stagingDirectory {
            created += try createParents(of: appendPath(physicalLocation(staging), "transaction"))
        }
        return created
    }

    package static func isTransactionName(_ name: String) -> Bool {
        let folded = portablePathKey(name)
        return folded.hasPrefix(".flyrail-") && folded.hasSuffix(".txn")
    }

    package static func sameMount(_ first: ResourcePath, _ second: ResourcePath) -> Bool {
        guard let left = device(first.platformBytes), let right = device(second.platformBytes) else { return false }
        return left == right
    }

    package static func staged(store: any StateStore, destination: ResourcePath,
                               transactionID: String) -> ResourcePath?
    {
        guard let staging = store.stagingDirectory,
              let root = try? physicalLocation(staging),
              let key = try? StateKey.destination(destination)
        else { return nil }
        return try? NativeFilesystem.child(root, Array("\(key)-\(transactionID)".utf8))
    }

    package static func choose(
        store: any StateStore, destination: ResourcePath, transactionID: String,
    ) throws -> ResourcePath {
        let fallback: ResourcePath
        do {
            fallback = try transactionPath(destination: destination, transactionID: transactionID)
        } catch let error as FlyrailValueError {
            throw TargetError(code: .invalidState, message: error.message)
        }
        guard let selected = staged(store: store, destination: destination, transactionID: transactionID),
              let left = parentPath(selected), let right = parentPath(destination), sameMount(left, right)
        else { return fallback }
        return selected
    }

    package static func recognized(
        store: any StateStore, destination: ResourcePath, transactionID: String, directory: ResourcePath,
    ) -> Bool {
        if (try? transactionPath(destination: destination, transactionID: transactionID)) == directory {
            return true
        }
        return staged(store: store, destination: destination, transactionID: transactionID) == directory
    }

    package static func entries(inside destination: ResourcePath) throws -> [ResourcePath] {
        guard let parent = try NativeFilesystem.parent(destination), let metadata = try NativeFilesystem.metadata(
            parent.descriptor.raw,
            name: parent.name,
            path: destination,
        )
        else { throw nativeIO(ENOENT, path: destination) }
        try NativeAuthority.safe(metadata, path: destination)
        guard metadata.st_mode & S_IFMT == S_IFDIR else {
            throw nativeFailure(.unsafePath, "whole-tree resource must be a directory", destination)
        }
        let descriptor = try NativeFilesystem.open(
            parent.descriptor.raw, name: parent.name, directory: true, path: destination,
        )
        return try entries(descriptor, path: destination, depth: 0)
    }

    package static func entries(inside root: ResourcePath, subtrees: [String]) throws -> [ResourcePath] {
        let directories = Set(subtrees.flatMap { ancestors($0).dropLast() }).sorted(by: utf8Less)
        var found: [ResourcePath] = []
        for directory in try [root] + directories.map({ try appendPath(root, $0) }) {
            guard let parent = try NativeFilesystem.parent(directory), let metadata = try NativeFilesystem.metadata(
                parent.descriptor.raw, name: parent.name, path: directory,
            )
            else { continue }
            try NativeAuthority.safe(metadata, path: directory)
            guard metadata.st_mode & S_IFMT == S_IFDIR else {
                throw nativeFailure(.unsafePath, "skill container path must be a directory", directory)
            }
            let descriptor = try NativeFilesystem.open(
                parent.descriptor.raw, name: parent.name, directory: true, path: directory,
            )
            found += try NativeFilesystem.names(descriptor, path: directory, limit: .max)
                .filter { isTransactionName(String(decoding: $0, as: UTF8.self)) }
                .map { try NativeFilesystem.child(directory, $0) }
        }
        for subtree in try subtrees.map({ try appendPath(root, $0) }) {
            guard let metadata = try NativeFilesystem.metadata(subtree) else { continue }
            try NativeAuthority.safe(metadata, path: subtree)
            if metadata.st_mode & S_IFMT == S_IFDIR {
                found += try entries(inside: subtree)
            }
        }
        return found
    }

    private static func entries(
        _ descriptor: NativeDescriptor, path: ResourcePath, depth: Int,
    ) throws -> [ResourcePath] {
        guard depth <= NativeLimits.default.maximumDepth else {
            throw nativeIO(ENOTSUP, message: "resource exceeds the node limit", path: path)
        }
        let names = try NativeFilesystem.names(descriptor, path: path)
        var found: [ResourcePath] = []
        for name in names {
            let child = try NativeFilesystem.child(path, name)
            if isTransactionName(String(decoding: name, as: UTF8.self)) {
                found.append(child)
                continue
            }
            guard let metadata = try NativeFilesystem.metadata(descriptor.raw, name: name, path: child) else {
                throw nativeIO(ENOENT, path: child)
            }
            try NativeAuthority.safe(metadata, path: child)
            guard metadata.st_mode & S_IFMT == S_IFDIR else { continue }
            let opened: NativeDescriptor
            do {
                opened = try NativeFilesystem.open(descriptor.raw, name: name, directory: true, path: child)
            } catch let error as TargetError where error.message == "file disappeared while opening" {
                throw nativeIO(ENOENT, path: child)
            }
            found += try entries(opened, path: child, depth: depth + 1)
            guard try NativeFilesystem.identity(descriptor.raw, name: name, descriptor: opened, path: child) else {
                throw nativeFailure(.concurrentChange, "resource changed during inspection", child)
            }
        }
        guard try NativeFilesystem.names(descriptor, path: path) == names else {
            throw nativeFailure(.concurrentChange, "directory entries changed", path)
        }
        return found
    }

    private static func device(_ bytes: [UInt8]) -> dev_t? {
        var candidate = bytes
        while true {
            var metadata = stat()
            guard let status = try? NativeFilesystem.withName(candidate, { fstatat(AT_FDCWD, $0, &metadata, 0) }) else {
                return nil
            }
            if status == 0 {
                return metadata.st_dev
            }
            guard errno == ENOENT, let slash = candidate.lastIndex(of: 47), candidate != [47] else { return nil }
            candidate = slash == 0 ? [47] : Array(candidate[..<slash])
        }
    }

    private static func components(_ bytes: [UInt8]) -> [[UInt8]?] {
        let names: [[UInt8]?] = bytes.split(separator: 47).map(Array.init).filter { $0 != [46] }
        return bytes.first == 47 ? [nil] + names : names
    }

    private static func resolve(_ bytes: [UInt8]) -> [UInt8] {
        var pending = components(bytes)
        var links = 0
        var resolved: [UInt8] = [47]
        while !pending.isEmpty {
            guard let name = pending.removeFirst() else {
                resolved = [47]
                continue
            }
            if name == [46, 46] {
                if let slash = resolved.lastIndex(of: 47) {
                    resolved = slash == 0 ? [47] : Array(resolved[..<slash])
                }
                continue
            }
            let candidate = resolved == [47] ? resolved + name : resolved + [47] + name
            if links < maximumLinks, let target = link(candidate) {
                links += 1
                pending.insert(contentsOf: components(target), at: 0)
            } else {
                resolved = candidate
            }
        }
        return resolved
    }

    private static func link(_ path: [UInt8]) -> [UInt8]? {
        var metadata = stat()
        guard (try? NativeFilesystem.withName(path, { lstat($0, &metadata) })) == 0,
              metadata.st_mode & S_IFMT == S_IFLNK,
              let resolved = try? ResourcePath(platformBytes: path)
        else { return nil }
        return try? NativeFilesystem.readlink(AT_FDCWD, name: path, path: resolved)
    }

    private static func isDirectory(_ path: [UInt8]) -> Bool {
        var metadata = stat()
        return (try? NativeFilesystem.withName(path) { fstatat(AT_FDCWD, $0, &metadata, 0) }) == 0 &&
            metadata.st_mode & S_IFMT == S_IFDIR
    }
}
