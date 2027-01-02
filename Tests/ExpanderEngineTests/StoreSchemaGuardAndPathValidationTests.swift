import Foundation
import XCTest
@testable import ExpanderEngine

/// Regression tests for targeted schema guards and path validation across:
/// - `SnippetStore` pre-migration backup on v1/v2 -> v3 upgrades
/// - `LibraryDirectoryFormat.readDirectory` `formatVersion` and path traversal validation
/// - `SyncedPreferencesStore` newer-schema write guard
/// - `UsageStatsStore` newer-schema write guard
final class StoreSchemaGuardAndPathValidationTests: XCTestCase {

    private var root: URL!
    private var support: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var previousActiveLibraryDirectory: URL?

    override func setUpWithError() throws {
        previousActiveLibraryDirectory = SnippetStore.activeLibraryDirectory
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-schema-guards-\(UUID().uuidString)", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defaultsSuite = "devtype.schemaguards.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        SnippetStore.setActiveLibraryDirectory(previousActiveLibraryDirectory)
        defaults.removePersistentDomain(forName: defaultsSuite)
        if let walker = FileManager.default.enumerator(atPath: root.path) {
            for case let relative as String in walker {
                try? FilePermissions.setPOSIX(root.appendingPathComponent(relative), 0o700)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func makeSubdir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(at url: URL, supportDirectory: URL? = nil, expectsExisting: Bool = false) -> SnippetStore {
        SnippetStore(
            location: .init(fileURL: url, expectsExistingLibrary: expectsExisting),
            deviceDefaults: defaults,
            localSupportDirectory: supportDirectory ?? support,
            watcherFactory: { _ in nil }
        )
    }

    private func backupsDirectory(_ supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent("Backups", isDirectory: true)
    }

    private func backupFiles(_ supportDirectory: URL) -> [URL] {
        let directory = backupsDirectory(supportDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().map { directory.appendingPathComponent($0) }
    }

    private func blockBackups(_ supportDirectory: URL) throws {
        let directory = backupsDirectory(supportDirectory)
        try? FileManager.default.removeItem(at: directory)
        try Data("not a directory".utf8).write(to: directory)
    }

    // MARK: - 1. Pre-migration backup on v1 / v2 -> v3 upgrade

    func testSavingV2MonolithicLibraryCreatesPreMigrationBackupOfPreUpgradeBytes() throws {
        let localSupport = try makeSubdir("v2-upgrade-support")
        let libraryURL = localSupport.appendingPathComponent("snippets.json")
        let originalSnippet = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello v2")
        let originalGroup = SnippetGroup(name: "General", snippets: [originalSnippet])

        struct V2Envelope: Encodable {
            let schemaVersion = 2
            let groups: [SnippetGroup]
        }
        let preUpgradeBytes = try JSONEncoder().encode(V2Envelope(groups: [originalGroup]))
        try preUpgradeBytes.write(to: libraryURL, options: .atomic)

        let store = makeStore(at: libraryURL, supportDirectory: localSupport)
        var editedGroups = store.loadGroups()
        XCTAssertEqual(editedGroups.count, 1)
        editedGroups[0].snippets.append(
            SnippetModel(title: "Bye", triggerKeyword: ":bye", replacementText: "Goodbye v3")
        )

        let outcome = store.saveGroups(editedGroups)
        XCTAssertEqual(outcome, .saved)

        let backups = backupFiles(localSupport)
        let preMigrationBackups = backups.filter { $0.lastPathComponent.contains("pre-migration") }
        XCTAssertEqual(preMigrationBackups.count, 1, "Expected a pre-migration backup on v2 -> v3 upgrade; got \(backups)")
        if let backupURL = preMigrationBackups.first {
            XCTAssertEqual(try Data(contentsOf: backupURL), preUpgradeBytes)
        }

        let upgradedDoc = try SnippetStore.decodeDocument(from: Data(contentsOf: libraryURL))
        XCTAssertEqual(upgradedDoc.schemaVersion, SnippetDocument.currentSchemaVersion)
        XCTAssertEqual(upgradedDoc.snippets.count, 2)
    }

    func testSavingV1MonolithicLibraryRefusesUpgradeWhenPreMigrationBackupFails() throws {
        let localSupport = try makeSubdir("v1-blocked-backup-support")
        let libraryURL = localSupport.appendingPathComponent("snippets.json")
        let originalSnippet = SnippetModel(title: "Legacy", triggerKeyword: ":old", replacementText: "Hello v1")

        struct V1Envelope: Encodable {
            let schemaVersion = 1
            let snippets: [SnippetModel]
        }
        let preUpgradeBytes = try JSONEncoder().encode(V1Envelope(snippets: [originalSnippet]))
        try preUpgradeBytes.write(to: libraryURL, options: .atomic)
        try blockBackups(localSupport)

        let store = makeStore(at: libraryURL, supportDirectory: localSupport)
        var editedGroups = store.loadGroups()
        XCTAssertEqual(editedGroups.count, 1)
        editedGroups[0].snippets.append(
            SnippetModel(title: "New", triggerKeyword: ":new", replacementText: "Blocked")
        )

        let outcome = store.saveGroups(editedGroups)
        XCTAssertFalse(outcome.didSave, "Upgrade save must fail when pre-migration backup cannot be written")
        guard case .failed = outcome else {
            return XCTFail("Expected .failed outcome when backup is blocked, got \(outcome)")
        }

        // Original v1 bytes remain intact on disk.
        XCTAssertEqual(try Data(contentsOf: libraryURL), preUpgradeBytes)
    }

    // MARK: - 2. Directory manifest formatVersion validation

    func testDirectoryLibraryNewerFormatVersionBlocksSavesAndNonPositiveFormatVersionFailsLoad() throws {
        let group = SnippetGroup(name: "Engineering", snippets: [
            SnippetModel(title: "LGTM", triggerKeyword: ":lgtm", replacementText: "Looks good to me!")
        ])
        let groupFileName = LibraryDirectoryFormat.fileName(for: group)

        // Newer formatVersion (> currentFormatVersion): readable in memory, saves blocked with .blockedByNewerSchema.
        let newerDir = try makeSubdir("dir-newer-format")
        let newerGroupsDir = LibraryDirectoryFormat.groupsDirectoryURL(in: newerDir)
        try FileManager.default.createDirectory(at: newerGroupsDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(group).write(
            to: newerGroupsDir.appendingPathComponent(groupFileName),
            options: .atomic
        )
        let newerManifest = LibraryDirectoryManifest(
            schemaVersion: SnippetDocument.currentSchemaVersion,
            formatVersion: LibraryDirectoryManifest.currentFormatVersion + 1,
            groups: [LibraryDirectoryManifest.GroupFileEntry(id: group.id, fileName: groupFileName)]
        )
        let newerManifestData = try JSONEncoder().encode(newerManifest)
        let newerManifestURL = LibraryDirectoryFormat.manifestURL(in: newerDir)
        try newerManifestData.write(to: newerManifestURL, options: .atomic)

        let newerStore = makeStore(at: newerDir, expectsExisting: true)
        XCTAssertFalse(newerStore.isLibraryReadFailed)
        XCTAssertEqual(newerStore.loadGroups().map(\.name), ["Engineering"])

        var updated = newerStore.loadGroups()
        updated[0].snippets.append(
            SnippetModel(title: "Ship", triggerKeyword: ":ship", replacementText: "Ship it")
        )
        XCTAssertEqual(newerStore.saveGroups(updated), .blockedByNewerSchema)
        XCTAssertEqual(try Data(contentsOf: newerManifestURL), newerManifestData)

        // Invalid formatVersion (<= 0): rejected as a manifest failure during load.
        for badVersion in [0, -1] {
            let badDir = try makeSubdir("dir-bad-format-\(badVersion)")
            let badGroupsDir = LibraryDirectoryFormat.groupsDirectoryURL(in: badDir)
            try FileManager.default.createDirectory(at: badGroupsDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(group).write(
                to: badGroupsDir.appendingPathComponent(groupFileName),
                options: .atomic
            )
            let badManifest = LibraryDirectoryManifest(
                schemaVersion: SnippetDocument.currentSchemaVersion,
                formatVersion: badVersion,
                groups: [LibraryDirectoryManifest.GroupFileEntry(id: group.id, fileName: groupFileName)]
            )
            try JSONEncoder().encode(badManifest).write(
                to: LibraryDirectoryFormat.manifestURL(in: badDir),
                options: .atomic
            )

            let read = LibraryDirectoryFormat.readDirectory(at: badDir)
            XCTAssertNil(read.document, "formatVersion \(badVersion) must fail to produce a document")
            XCTAssertTrue(read.hasPartialOrUnreadableFiles)
            XCTAssertTrue(
                read.failures.contains { $0.relativePath == LibraryDirectoryFormat.manifestFileName },
                "formatVersion \(badVersion) must record a manifest failure"
            )

            let badStore = makeStore(at: badDir, expectsExisting: true)
            XCTAssertTrue(badStore.isLibraryReadFailed, "formatVersion \(badVersion) must fail to load")
            XCTAssertFalse(badStore.saveGroups([group]).didSave)
        }
    }

    // MARK: - 3. Directory manifest path traversal validation

    func testReadDirectoryRejectsManifestPathTraversalWithoutReadingOutsideGroups() throws {
        let dir = try makeSubdir("dir-traversal")
        let groupsDir = LibraryDirectoryFormat.groupsDirectoryURL(in: dir)
        try FileManager.default.createDirectory(at: groupsDir, withIntermediateDirectories: true)

        // Place valid SnippetGroup JSON files outside `groups/` so an unguarded reader would succeed.
        let secretGroup = SnippetGroup(name: "Outside", snippets: [
            SnippetModel(title: "Leaked", triggerKeyword: ":leak", replacementText: "should-not-be-read")
        ])
        let outsideRelative = dir.appendingPathComponent("outside.json")
        try JSONEncoder().encode(secretGroup).write(to: outsideRelative, options: .atomic)

        let outsideTmp = URL(fileURLWithPath: "/tmp/outside.json")
        let createdTmpOutside: Bool
        if !FileManager.default.fileExists(atPath: outsideTmp.path) {
            try JSONEncoder().encode(secretGroup).write(to: outsideTmp, options: .atomic)
            createdTmpOutside = true
        } else {
            createdTmpOutside = false
        }
        defer {
            if createdTmpOutside {
                try? FileManager.default.removeItem(at: outsideTmp)
            }
        }

        let manifest = LibraryDirectoryManifest(
            schemaVersion: SnippetDocument.currentSchemaVersion,
            formatVersion: LibraryDirectoryManifest.currentFormatVersion,
            groups: [
                LibraryDirectoryManifest.GroupFileEntry(id: UUID(), fileName: "../outside.json"),
                LibraryDirectoryManifest.GroupFileEntry(id: UUID(), fileName: "/tmp/outside.json"),
                LibraryDirectoryManifest.GroupFileEntry(id: UUID(), fileName: ".hidden.json"),
                LibraryDirectoryManifest.GroupFileEntry(id: UUID(), fileName: "nested\\escape.json"),
                LibraryDirectoryManifest.GroupFileEntry(id: UUID(), fileName: "plain.txt"),
                LibraryDirectoryManifest.GroupFileEntry(id: UUID(), fileName: "")
            ]
        )
        try JSONEncoder().encode(manifest).write(
            to: LibraryDirectoryFormat.manifestURL(in: dir),
            options: .atomic
        )

        var readURLs: [URL] = []
        let canonicalGroupsDir = groupsDir.standardizedFileURL
        let manifestURL = LibraryDirectoryFormat.manifestURL(in: dir).standardizedFileURL
        let result = LibraryDirectoryFormat.readDirectory(
            at: dir,
            includeUnlistedGroupFiles: false,
            readFileOverride: { url in
                readURLs.append(url.standardizedFileURL)
                return try Data(contentsOf: url)
            }
        )

        XCTAssertNil(result.document)
        XCTAssertTrue(result.hasPartialOrUnreadableFiles)
        XCTAssertEqual(result.failures.count, 6)
        XCTAssertEqual(readURLs, [manifestURL], "readDirectory must never attempt to read any file outside groups/")
        for url in readURLs where url != manifestURL {
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, canonicalGroupsDir)
        }
    }

    // MARK: - 4. SyncedPreferencesStore newer-schema write guard

    func testSyncedPreferencesStoreBlocksDiskWritesForNewerSchemaAndClearsOnReloadOrSwitch() throws {
        let pkg = try makeSubdir("NewerPrefs.devtype")
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let prefsURL = LibraryPackage.preferencesFileURL(in: pkg)

        let futureJSON = """
        {
          "appLanguageRawValue" : "en",
          "expansionUndoEnabled" : false,
          "futureOnlySetting" : "preserve-me",
          "schemaVersion" : 99,
          "updatedAt" : "2027-01-01T00:00:00Z"
        }
        """
        let originalBytes = Data(futureJSON.utf8)
        try originalBytes.write(to: prefsURL, options: .atomic)

        let localDir = try makeSubdir("prefs-local")
        let counterStore = MacroCounterStore(defaults: defaults)
        let store = SyncedPreferencesStore(
            defaults: defaults,
            localDirectory: localDir,
            counterStore: counterStore
        )

        // Linking an existing package with schemaVersion 99 applies readable keys in memory and latches the write guard.
        store.adoptLibraryDirectory(pkg, migrateExisting: false)
        XCTAssertTrue(store.isBlockedByNewerSchema)
        XCTAssertEqual(defaults.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey) as? Bool, false)

        // Mutating local preferences, calling saveSnapshot, posting change notifications, and calling
        // adoptLibraryDirectory(migrateExisting: true) on the same package must leave disk bytes untouched.
        defaults.set(true, forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        store.saveSnapshot(store.currentSnapshot())
        store.adoptLibraryDirectory(pkg, migrateExisting: true)

        XCTAssertEqual(try Data(contentsOf: prefsURL), originalBytes)
        XCTAssertEqual(defaults.bool(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey), true)

        // Switching to a different directory clears the latch and allows writes to the new directory.
        let otherPkg = try makeSubdir("SupportedPrefs.devtype")
        try LibraryPackage.ensurePackageStructure(at: otherPkg)
        store.adoptLibraryDirectory(otherPkg, migrateExisting: true)
        XCTAssertFalse(store.isBlockedByNewerSchema)
        XCTAssertTrue(FileManager.default.fileExists(atPath: LibraryPackage.preferencesFileURL(in: otherPkg).path))
        XCTAssertEqual(try Data(contentsOf: prefsURL), originalBytes)

        // Explicit-file store also latches on init and clears when reloading a supported schema.
        let explicitStore = SyncedPreferencesStore(
            fileURL: prefsURL,
            defaults: defaults,
            localDirectory: localDir,
            counterStore: counterStore
        )
        XCTAssertTrue(explicitStore.isBlockedByNewerSchema)
        explicitStore.saveSnapshot(explicitStore.currentSnapshot())
        XCTAssertEqual(try Data(contentsOf: prefsURL), originalBytes)

        let v1Bytes = try SyncedPreferencesStore.encodeSnapshot(
            SyncedPreferencesSnapshot(expansionUndoEnabled: true)
        )
        try v1Bytes.write(to: prefsURL, options: .atomic)
        explicitStore.reloadFromDisk()
        XCTAssertFalse(explicitStore.isBlockedByNewerSchema)

        explicitStore.saveSnapshot(SyncedPreferencesSnapshot(expansionUndoEnabled: false))
        let persisted = try SyncedPreferencesStore.decodeSnapshot(from: Data(contentsOf: prefsURL))
        XCTAssertEqual(persisted.expansionUndoEnabled, false)
    }

    // MARK: - 5. UsageStatsStore newer-schema write guard

    func testUsageStatsStorePreservesNewerSchemaFileWhileIncrementingInMemoryCounters() throws {
        let dir = try makeSubdir("usage-stats-newer")
        let fileURL = dir.appendingPathComponent(UsageStatsStore.fileName)
        let snippetID = UUID()

        let futureJSON = """
        {
          "futureMetadata" : { "version" : 99 },
          "schemaVersion" : 99,
          "stats" : {
            "\(snippetID.uuidString)" : {
              "buckets" : [],
              "usageCount" : 5
            }
          }
        }
        """
        let originalBytes = Data(futureJSON.utf8)
        try originalBytes.write(to: fileURL, options: .atomic)

        let store = UsageStatsStore(fileURL: fileURL, flushInterval: 0, flushRetryDelay: 0.05)
        XCTAssertTrue(store.isBlockedByNewerSchema)
        XCTAssertEqual(store.usageCount(for: snippetID), 5)

        let attemptLock = NSLock()
        var writeAttempts = 0
        store.writeInterceptor = { _ in
            attemptLock.lock()
            writeAttempts += 1
            attemptLock.unlock()
            XCTFail("writeInterceptor must never be called when UsageStatsStore is blocked by a newer schema")
        }

        store.recordUsage(for: snippetID)
        store.recordUsage(for: snippetID)
        store.flush()
        Thread.sleep(forTimeInterval: 0.2)

        XCTAssertEqual(store.usageCount(for: snippetID), 7)
        XCTAssertEqual(try Data(contentsOf: fileURL), originalBytes)
        attemptLock.lock()
        let recordedAttempts = writeAttempts
        attemptLock.unlock()
        XCTAssertEqual(recordedAttempts, 0)
    }
}
