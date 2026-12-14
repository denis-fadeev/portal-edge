// Run from the project root on macOS:
// xcrun swiftc PortalFilePublication.swift iOS/PortalFileLibrary.swift Tests/PortalFileOrderTests.swift -o /tmp/portal-order-test && /tmp/portal-order-test
import Foundation

@main
struct PortalFileOrderTests {
    // The plist produced by releases before the shared insertion order.
    private struct LegacyReference: Codable {
        let id: UUID
        let addedAt: Date
        let bookmark: Data
        let sourceFingerprint: Data
        let name: String
        let size: Int
        let type: String
        let modifiedAt: Date
    }

    static func main() async throws {
        let fm = FileManager.default
        // The same in-container access check is used by the iOS document picker.
        let root = URL.cachesDirectory.appending(path: "PortalFileOrderTests-\(UUID())", directoryHint: .isDirectory)
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let store = root.appending(path: "index.plist")
        func reopen() -> PortalFileLibrary {
            PortalFileLibrary(documents: documents, referenceStore: store, transferDirectory: root.appending(path: "Transfers"))
        }

        let old = Date(timeIntervalSince1970: 978307200)
        let later = old.addingTimeInterval(86_400)
        func create(_ url: URL, date: Date) throws -> URL {
            // Minimal, valid empty ZIP.
            try (Data([0x50, 0x4b, 0x05, 0x06]) + Data(repeating: 0, count: 18)).write(to: url)
            try fm.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
            return url
        }
        func names(_ library: PortalFileLibrary) async throws -> [String] {
            try await library.files().map(\.name)
        }
        func check(_ actual: [String], _ expected: [String]) {
            precondition(actual == expected, "Expected \(expected), got \(actual)")
        }

        _ = try create(documents.appending(path: "Z-before.zip"), date: old)
        _ = try create(documents.appending(path: "A-after.zip"), date: later)
        let legacy = try create(root.appending(path: "Legacy reference.zip"), date: old)
        let bookmark = try legacy.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let previous = LegacyReference(id: UUID(), addedAt: old.addingTimeInterval(3600), bookmark: bookmark,
                                       sourceFingerprint: Data(), name: legacy.lastPathComponent, size: 22, type: "public.zip-archive", modifiedAt: old)
        try PropertyListEncoder().encode([previous]).write(to: store)
        func legacyRead() throws -> [LegacyReference] {
            try PropertyListDecoder().decode([LegacyReference].self, from: Data(contentsOf: store))
        }
        let library = reopen()
        var expected = ["Z-before.zip", "Legacy reference.zip", "A-after.zip"]
        check(try await names(library), expected)

        let migrated = try legacyRead()
        precondition(migrated.map(\.id) == [previous.id])
        let archival = old.addingTimeInterval(-86400 * 365)
        let own = try create(documents.appending(path: "Old local ZIP.zip"), date: archival)
        let ownEntry = try await library.register(own)
        expected.append(own.lastPathComponent)
        check(try await names(library), expected)
        let external = try create(root.appending(path: "Older external ZIP.zip"), date: archival)
        let picked = try await library.register(external)
        expected.append(external.lastPathComponent)
        check(try await names(library), expected)

        for offset in 0..<3 {
            let staged = try create(root.appending(path: "stage"), date: archival.addingTimeInterval(Double(-offset)))
            let url = try await library.publishIncoming(staged, named: "Batch.zip")
            let wanted = offset == 0 ? "Batch.zip" : "Batch (\(offset + 1)).zip"
            precondition(url.lastPathComponent == wanted)
            expected.append(wanted)
            check(try await names(library), expected)
        }

        let again = try await library.register(external)
        let sameOwn = try await library.register(own)
        precondition(again.id == picked.id && sameOwn.id == ownEntry.id)
        check(try await names(library), expected)
        let exported = try await library.prepareTransfer(picked.id)
        let originalMetadata = try external.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        let exportMetadata = try exported.url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        let originalBytes = try Data(contentsOf: external)
        let exportedBytes = try Data(contentsOf: exported.url)
        precondition(originalBytes == exportedBytes && originalMetadata.contentModificationDate == archival)
        precondition(originalMetadata.creationDate == archival && exportMetadata.contentModificationDate == archival)

        // The exclusive rename fails after reserving the row. Reopening must drop it.
        do {
            _ = try await library.publishIncoming(root.appending(path: "absent-stage"), named: "Interrupted.zip")
            preconditionFailure("Published an absent file")
        } catch {}
        let restarted = reopen()
        check(try await names(restarted), expected)
        _ = try create(documents.appending(path: "Direct addition.zip"), date: archival)
        expected.append("Direct addition.zip")
        check(try await names(restarted), expected)
        let resumed = try create(root.appending(path: "retry"), date: archival)
        _ = try await restarted.publishIncoming(resumed, named: "Interrupted.zip")
        expected.append("Interrupted.zip")

        let staged = try (0..<12).map { try create(root.appending(path: "concurrent-stage-\($0)"), date: old) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for url in staged {
                group.addTask { _ = try await restarted.publishIncoming(url, named: "Concurrent.zip") }
                group.addTask { _ = try await restarted.files() }
            }
            try await group.waitForAll()
        }
        let concurrent = ["Concurrent.zip"] + (2...12).map { "Concurrent (\($0)).zip" }
        expected += concurrent
        check(try await names(restarted), expected)
        check(try await names(reopen()), expected)
        // A rollback can open all existing bookmarks and add another one without
        // updating the sidecar. Re-upgrading must discover that bookmark at the end.
        var rolledBack = try legacyRead()
        precondition(rolledBack.count == 2 && rolledBack.first?.id == previous.id)
        for record in rolledBack {
            var stale = false
            let resolved = try URL(resolvingBookmarkData: record.bookmark, options: .withoutUI,
                                   relativeTo: nil, bookmarkDataIsStale: &stale)
            precondition(resolved.lastPathComponent == record.name && fm.fileExists(atPath: resolved.path))
        }
        let addedDuringRollback = try create(root.appending(path: "Rollback addition.zip"), date: archival)
        let rollbackBookmark = try addedDuringRollback.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        rolledBack.append(LegacyReference(id: UUID(), addedAt: Date(), bookmark: rollbackBookmark, sourceFingerprint: Data(),
                                          name: addedDuringRollback.lastPathComponent, size: 22, type: "public.zip-archive", modifiedAt: archival))
        try PropertyListEncoder().encode(rolledBack).write(to: store, options: .atomic)
        let upgraded = reopen()
        expected.append(addedDuringRollback.lastPathComponent)
        check(try await names(upgraded), expected)
        check(try await names(reopen()), expected)

        // Interrupt between the order reservation and the legacy bookmark write.
        let backup = root.appending(path: "saved-legacy.plist")
        try fm.moveItem(at: store, to: backup)
        try fm.createDirectory(at: store, withIntermediateDirectories: false)
        let blocked = try create(root.appending(path: "Blocked bookmark.zip"), date: old)
        do {
            _ = try await upgraded.register(blocked)
            preconditionFailure("A failed bookmark save reported success")
        } catch {}
        try fm.removeItem(at: store)
        try fm.moveItem(at: backup, to: store)
        check(try await names(upgraded), expected)
        let intact = try legacyRead()
        precondition(intact.map(\.id) == rolledBack.map(\.id))

        // A legacy installation can still display and open its actual files even
        // when the volume lets it read the bookmarks but cannot save a new sidecar.
        let locked = root.appending(path: "read-only-index", directoryHint: .isDirectory)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        let lockedStore = locked.appending(path: "legacy.plist")
        try fm.copyItem(at: store, to: lockedStore)
        let originalPlist = try Data(contentsOf: lockedStore)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let readOnly = PortalFileLibrary(documents: documents, referenceStore: lockedStore, transferDirectory: root.appending(path: "ReadOnlyTransfers"))
        let visible = try await names(readOnly)
        precondition(Set(visible) == Set(expected))
        _ = try await readOnly.access(picked.id)
        let unchangedPlist = try Data(contentsOf: lockedStore)
        precondition(originalPlist == unchangedPlist)
        let lockedSidecar = lockedStore.deletingPathExtension().appendingPathExtension("order.plist")
        precondition(!fm.fileExists(atPath: lockedSidecar.path))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        check(try await names(readOnly), visible)
        precondition(fm.fileExists(atPath: lockedSidecar.path))

        // Trigger cancellation exactly after reserving the row and before rename.
        let cancelledStage = try create(root.appending(path: "cancelled-stage"), date: archival)
        let cancelled = Task {
            try PortalFilePublication.publish(cancelledStage, named: "Cancel then retry.zip", in: documents) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await cancelled.value; preconditionFailure("Published a cancelled incoming file") }
        catch is CancellationError {}
        precondition(fm.fileExists(atPath: cancelledStage.path))
        let retried = try await upgraded.publishIncoming(cancelledStage, named: "Cancel then retry.zip")
        precondition(retried.lastPathComponent == "Cancel then retry.zip")
        expected.append(retried.lastPathComponent)
        check(try await names(reopen()), expected)
        print("Passed migration, picker imports, source metadata, incoming batch, concurrency, rollback/read-back, interrupted writes, read-only index and cancel/retry.")
    }
}
