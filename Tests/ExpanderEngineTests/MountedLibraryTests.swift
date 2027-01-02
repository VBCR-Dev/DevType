import XCTest
@testable import ExpanderEngine

final class MountedLibraryTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-MountedLibraryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makePrimaryAndCoordinator() throws -> (
        primary: SnippetStore,
        coordinator: LibraryMountCoordinator,
        registryURL: URL
    ) {
        let primaryDir = tempRoot.appendingPathComponent("Primary", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        let primaryFile = primaryDir.appendingPathComponent("snippets.json")
        let primary = SnippetStore(
            location: SnippetStore.Location(fileURL: primaryFile, expectsExistingLibrary: false),
            localSupportDirectory: tempRoot.appendingPathComponent("PrimarySupport", isDirectory: true),
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            secretPurgeEnabled: false
        )
        let registryURL = tempRoot.appendingPathComponent("mounted-libraries.json")
        let registry = MountedLibraryRegistry(fileURL: registryURL)
        let coordinator = LibraryMountCoordinator(
            registry: registry,
            supportRoot: tempRoot.appendingPathComponent("MountSupport", isDirectory: true),
            watcherFactory: { _ in nil }
        )
        primary.attachMountCoordinator(coordinator)
        return (primary, coordinator, registryURL)
    }

    private func writePerGroupDirectory(at dir: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = SnippetDocument(groups: groups)
        try LibraryDirectoryFormat.writeDirectory(at: dir, document: doc)
    }

    private func writeSingleJSON(at fileURL: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let doc = SnippetDocument(groups: groups)
        let data = try JSONEncoder().encode(doc)
        try data.write(to: fileURL, options: .atomic)
    }

    private func writeDevTypePackage(at packageURL: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        let doc = SnippetDocument(groups: groups)
        try LibraryDirectoryFormat.writeDirectory(at: packageURL, document: doc)
    }

    // MARK: - Tests

    func testRegistryPersistenceRoundTrip() throws {
        let registryURL = tempRoot.appendingPathComponent("mounted-libraries.json")
        let folderA = tempRoot.appendingPathComponent("TeamSnippets", isDirectory: true)
        let folderB = tempRoot.appendingPathComponent("Playbooks.devtype", isDirectory: true)

        let registry = MountedLibraryRegistry(fileURL: registryURL)
        let (recA, insertedA) = try registry.add(
            MountedLibraryRecord(url: folderA, displayName: "Team", accessMode: .readOnly, isEnabled: true)
        )
        XCTAssertTrue(insertedA)

        // Adding the same path again deduplicates instead of creating a second record.
        let (dupA, insertedDup) = try registry.add(
            MountedLibraryRecord(url: folderA, displayName: "Team Again", accessMode: .readWrite, isEnabled: true)
        )
        XCTAssertFalse(insertedDup)
        XCTAssertEqual(dupA.id, recA.id)

        let (recB, insertedB) = try registry.add(
            MountedLibraryRecord(url: folderB, displayName: "Playbooks", accessMode: .readWrite, isEnabled: false)
        )
        XCTAssertTrue(insertedB)

        // Reload from disk in a fresh registry instance.
        let reloaded = MountedLibraryRegistry(fileURL: registryURL)
        let all = reloaded.records()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].id, recA.id)
        XCTAssertEqual(all[0].accessMode, .readOnly)
        XCTAssertTrue(all[0].isEnabled)
        XCTAssertEqual(all[1].id, recB.id)
        XCTAssertEqual(all[1].accessMode, .readWrite)
        XCTAssertFalse(all[1].isEnabled)

        var updatedA = recA
        updatedA.accessMode = .readWrite
        try reloaded.update(updatedA)
        XCTAssertEqual(reloaded.record(id: recA.id)?.accessMode, .readWrite)

        let removed = try reloaded.remove(id: recB.id)
        XCTAssertNotNil(removed)
        XCTAssertEqual(reloaded.records().count, 1)
    }

    func testMountAllThreeFormatsAndTransientMountOrigin() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let personalSnippet = SnippetModel(triggerKeyword: ";me", replacementText: "Personal")
        let personalGroup = SnippetGroup(name: "Personal", snippets: [personalSnippet])
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)

        let dirURL = tempRoot.appendingPathComponent("TeamDir", isDirectory: true)
        let dirSnippet = SnippetModel(triggerKeyword: ";dir", replacementText: "FromDir")
        try writePerGroupDirectory(at: dirURL, groups: [SnippetGroup(name: "Team Dir", snippets: [dirSnippet])])

        let jsonURL = tempRoot.appendingPathComponent("Standalone/team.json")
        let jsonSnippet = SnippetModel(triggerKeyword: ";json", replacementText: "FromJSON")
        try writeSingleJSON(at: jsonURL, groups: [SnippetGroup(name: "Team JSON", snippets: [jsonSnippet])])

        let pkgURL = tempRoot.appendingPathComponent("Shared.devtype", isDirectory: true)
        let pkgSnippet = SnippetModel(triggerKeyword: ";pkg", replacementText: "FromPkg")
        try writeDevTypePackage(at: pkgURL, groups: [SnippetGroup(name: "Team Pkg", snippets: [pkgSnippet])])

        let recDir = try coordinator.mount(url: dirURL, displayName: "Dir Mount", accessMode: .readOnly)
        let recJSON = try coordinator.mount(url: jsonURL, displayName: "JSON Mount", accessMode: .readOnly)
        let recPkg = try coordinator.mount(url: pkgURL, displayName: "Pkg Mount", accessMode: .readWrite)

        let merged = primary.loadGroups()
        XCTAssertEqual(merged.count, 4)

        let loadedPersonal = try XCTUnwrap(merged.first(where: { $0.name == "Personal" }))
        XCTAssertFalse(loadedPersonal.isMounted)
        XCTAssertNil(loadedPersonal.mountOrigin)

        let loadedDir = try XCTUnwrap(merged.first(where: { $0.name == "Team Dir" }))
        XCTAssertTrue(loadedDir.isMounted)
        XCTAssertTrue(loadedDir.isReadOnly)
        XCTAssertEqual(loadedDir.mountID, recDir.id)
        XCTAssertEqual(loadedDir.snippets.first?.mountOrigin?.mountID, recDir.id)

        let loadedJSON = try XCTUnwrap(merged.first(where: { $0.name == "Team JSON" }))
        XCTAssertEqual(loadedJSON.mountID, recJSON.id)
        XCTAssertTrue(loadedJSON.isReadOnly)

        let loadedPkg = try XCTUnwrap(merged.first(where: { $0.name == "Team Pkg" }))
        XCTAssertEqual(loadedPkg.mountID, recPkg.id)
        XCTAssertFalse(loadedPkg.isReadOnly)

        // Expandable snippets include all four triggers with mountOrigin preserved.
        let expandable = SnippetStore.expandableSnippets(in: merged)
        XCTAssertEqual(Set(expandable.map(\.triggerKeyword)), [";me", ";dir", ";json", ";pkg"])

        // Runtime-only mountOrigin must never be serialized to JSON.
        let encoded = try JSONEncoder().encode(loadedDir)
        let jsonString = try XCTUnwrap(String(bytes: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("mountOrigin"))
    }

    func testReadOnlyMountRejectsMutations() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let personalGroup = SnippetGroup(
            name: "Personal",
            snippets: [SnippetModel(triggerKeyword: ";me", replacementText: "Mine")]
        )
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)

        let roDir = tempRoot.appendingPathComponent("ReadOnlyTeam", isDirectory: true)
        let roGroup = SnippetGroup(
            name: "Subscribed",
            snippets: [SnippetModel(triggerKeyword: ";sub", replacementText: "Original")]
        )
        try writePerGroupDirectory(at: roDir, groups: [roGroup])
        _ = try coordinator.mount(url: roDir, displayName: "Subscribed Team", accessMode: .readOnly)

        let result = primary.mutateGroups { groups in
            guard let gi = groups.firstIndex(where: { $0.name == "Subscribed" }) else { return false }
            groups[gi].snippets[0].replacementText = "Tampered"
            return true
        }

        if case .refused(.failed(let message)) = result {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected .refused(.failed) for read-only mount edit, got \(result)")
        }

        // Disk contents of the read-only mount remain unchanged.
        let reloadedDoc = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: roDir).document)
        XCTAssertEqual(reloadedDoc.groups.first?.snippets.first?.replacementText, "Original")
    }

    func testReadWriteMountRoutesMutationsToOwningStoreOnly() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let personalGroup = SnippetGroup(
            name: "Personal",
            snippets: [SnippetModel(triggerKeyword: ";me", replacementText: "Mine")]
        )
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)
        let primaryDigestBefore = SnippetStore.currentDigest(at: primary.fileURL)

        let rwDir = tempRoot.appendingPathComponent("SharedTeam", isDirectory: true)
        let rwGroup = SnippetGroup(
            name: "Shared",
            snippets: [SnippetModel(triggerKeyword: ";team", replacementText: "Before")]
        )
        try writePerGroupDirectory(at: rwDir, groups: [rwGroup])
        _ = try coordinator.mount(url: rwDir, displayName: "Shared Team", accessMode: .readWrite)

        let result = primary.mutateGroups { groups in
            guard let gi = groups.firstIndex(where: { $0.name == "Shared" }) else { return false }
            groups[gi].snippets[0].replacementText = "After"
            return true
        }
        guard case .saved = result else {
            XCTFail("Expected .saved for read-write mount edit, got \(result)")
            return
        }

        // Mounted folder on disk received the edit.
        let reloadedDoc = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: rwDir).document)
        XCTAssertEqual(reloadedDoc.groups.first?.snippets.first?.replacementText, "After")

        // Primary store on disk was not rewritten.
        let primaryDigestAfter = SnippetStore.currentDigest(at: primary.fileURL)
        XCTAssertEqual(primaryDigestBefore, primaryDigestAfter)
    }

    func testSecretIsolationInMountedFolders() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([
            SnippetGroup(name: "Personal", snippets: [SnippetModel(triggerKeyword: ";ok", replacementText: "Hi")])
        ]).didSave)

        let rwDir = tempRoot.appendingPathComponent("SecretsTest", isDirectory: true)
        let normal = SnippetModel(triggerKeyword: ";pub", replacementText: "Public")
        let secret = SnippetModel(triggerKeyword: ";sec", replacementText: "", isSecret: true)
        try writePerGroupDirectory(at: rwDir, groups: [SnippetGroup(name: "Shared", snippets: [normal, secret])])

        let rec = try coordinator.mount(url: rwDir, displayName: "Shared", accessMode: .readWrite)
        let mounted = coordinator.mountedGroups()
        let sharedGroup = try XCTUnwrap(mounted.first(where: { $0.mountID == rec.id }))
        XCTAssertEqual(sharedGroup.snippets.map(\.triggerKeyword), [";pub"])
        XCTAssertFalse(sharedGroup.snippets.contains(where: \.isSecret))

        // Refuses writing a secret snippet into a read-write mount.
        let result = primary.mutateGroups { groups in
            guard let gi = groups.firstIndex(where: { $0.mountID == rec.id }) else { return false }
            groups[gi].snippets.append(SnippetModel(triggerKeyword: ";leak", replacementText: "", isSecret: true))
            return true
        }
        guard case .refused(.failed) = result else {
            XCTFail("Expected .refused(.failed) when saving a secret into a mount, got \(result)")
            return
        }
    }

    func testCrossMountTriggerCollisionsAndResolution() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let personalSnippet = SnippetModel(triggerKeyword: ";dup", replacementText: "Personal")
        XCTAssertTrue(primary.saveGroups([SnippetGroup(name: "Personal", snippets: [personalSnippet])]).didSave)

        let roDir = tempRoot.appendingPathComponent("CollisionRO", isDirectory: true)
        let mountedSnippet = SnippetModel(triggerKeyword: ";dup", replacementText: "Mounted")
        try writePerGroupDirectory(at: roDir, groups: [SnippetGroup(name: "Subscribed", snippets: [mountedSnippet])])
        _ = try coordinator.mount(url: roDir, displayName: "Subscribed", accessMode: .readOnly)

        let conflicts = SnippetStore.triggerConflicts(in: primary.loadGroups())
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts[0].kind, .duplicateTrigger)
        XCTAssertEqual(conflicts[0].trigger, ";dup")

        // Resolving against the read-only mounted snippet is refused.
        let roOutcome = primary.resolveTriggerConflict(snippetID: mountedSnippet.id, action: .disable)
        guard case .refused(.failed) = roOutcome else {
            XCTFail("Expected .refused(.failed) when resolving conflict on read-only mount, got \(roOutcome)")
            return
        }

        // Resolving against the personal snippet succeeds.
        let personalOutcome = primary.resolveTriggerConflict(snippetID: personalSnippet.id, action: .disable)
        XCTAssertEqual(personalOutcome, .persisted)
        XCTAssertTrue(SnippetStore.triggerConflicts(in: primary.loadGroups()).isEmpty)
    }

    func testOfflineAndCorruptedMountIsolation() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([
            SnippetGroup(name: "Personal", snippets: [SnippetModel(triggerKeyword: ";p", replacementText: "1")])
        ]).didSave)

        let offlineDir = tempRoot.appendingPathComponent("MissingFolder", isDirectory: true)
        let offlineRec = try coordinator.mount(url: offlineDir, displayName: "Offline", accessMode: .readOnly)

        let corruptFile = tempRoot.appendingPathComponent("corrupt.json")
        try Data("{not valid json".utf8).write(to: corruptFile)
        let corruptRec = try coordinator.mount(url: corruptFile, displayName: "Corrupt", accessMode: .readOnly)

        let states = coordinator.mountStates()
        let offlineState = try XCTUnwrap(states.first(where: { $0.record.id == offlineRec.id }))
        let corruptState = try XCTUnwrap(states.first(where: { $0.record.id == corruptRec.id }))
        XCTAssertTrue(offlineState.status.hasWarning)
        XCTAssertTrue(corruptState.status.hasWarning)

        // Primary library saves remain completely unaffected.
        let saveResult = primary.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "2"
            return true
        }
        guard case .saved = saveResult else {
            XCTFail("Primary save should succeed despite unhealthy mounts, got \(saveResult)")
            return
        }

        // Re-materializing the offline folder and reloading brings it back online.
        try writePerGroupDirectory(
            at: offlineDir,
            groups: [SnippetGroup(name: "BackOnline", snippets: [SnippetModel(triggerKeyword: ";back", replacementText: "OK")])]
        )
        coordinator.reloadMount(id: offlineRec.id)
        let refreshed = try XCTUnwrap(coordinator.mountStates().first(where: { $0.record.id == offlineRec.id }))
        XCTAssertEqual(refreshed.status, .available)
        XCTAssertEqual(refreshed.snippetCount, 1)
    }

    func testPublishGroupOmitsSecretsCopiesAttachmentsAndMounts() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let primaryImagesDir = primary.fileURL.deletingLastPathComponent().appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryImagesDir, withIntermediateDirectories: true)
        let primaryImageStore = ImageAttachmentStore(directory: primaryImagesDir)
        let sampleImageName = "logo.png"
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: primaryImagesDir.appendingPathComponent(sampleImageName))

        let keepGroup = SnippetGroup(
            name: "Keep",
            snippets: [SnippetModel(triggerKeyword: ";keep", replacementText: "Stay")]
        )
        let publishGroup = SnippetGroup(
            name: "Engineering",
            snippets: [
                SnippetModel(triggerKeyword: ";eng", replacementText: "Shared"),
                SnippetModel(triggerKeyword: ";img", replacementText: "", imagePath: sampleImageName),
                SnippetModel(triggerKeyword: ";tok", replacementText: "", isSecret: true)
            ]
        )
        XCTAssertTrue(primary.saveGroups([keepGroup, publishGroup]).didSave)

        let destDir = tempRoot.appendingPathComponent("PublishedEngineering", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true,
            imageStore: primaryImageStore
        )

        XCTAssertTrue(result.success)
        XCTAssertNotNil(result.backupURL)
        XCTAssertNotNil(result.record)
        XCTAssertEqual(result.omittedSecretCount, 1)

        // Published folder contains the per-group directory without the secret, and has the copied image.
        let exportedDoc = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: destDir).document)
        XCTAssertEqual(exportedDoc.groups.count, 1)
        XCTAssertEqual(exportedDoc.groups[0].snippets.count, 2)
        XCTAssertFalse(exportedDoc.groups[0].snippets.contains(where: \.isSecret))

        let copiedImage = LibraryLocation.directory(destDir).effectiveImagesDirectory
            .appendingPathComponent(sampleImageName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedImage.path))

        // Original group removed from primary, but still visible in merged view via the mount.
        // The omitted secret is not destroyed: it stays local in the reserved secrets projection.
        let userGroups: ([SnippetGroup]) -> [String] = { groups in
            groups.filter { $0.id != SnippetDocument.secretGroupID }.map(\.name)
        }
        XCTAssertEqual(userGroups(primary.loadPrimaryGroups()), ["Keep"])
        XCTAssertEqual(Set(userGroups(primary.loadGroups())), ["Keep", "Engineering"])
        let retainedSecrets = primary.loadPrimaryGroups()
            .filter { $0.id == SnippetDocument.secretGroupID }
            .flatMap(\.snippets)
        let originalSecretID = try XCTUnwrap(publishGroup.snippets.last).id
        XCTAssertEqual(retainedSecrets.map(\.id), [originalSecretID])
        XCTAssertEqual(primary.loadGroups().flatMap(\.snippets).filter(\.isSecret).count, 1)
    }

    func testPerMountAttachmentResolution() throws {
        let mountDir = tempRoot.appendingPathComponent("MountAttachments.devtype", isDirectory: true)
        let location = LibraryLocation.package(packageURL: mountDir)
        try FileManager.default.createDirectory(at: location.effectiveImagesDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: location.effectiveRichTextDirectory, withIntermediateDirectories: true)

        let imgFile = location.effectiveImagesDirectory.appendingPathComponent("banner.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgFile)

        let rtfdPkg = location.effectiveRichTextDirectory.appendingPathComponent("note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: rtfdPkg, withIntermediateDirectories: true)
        try Data("{\\rtf1 hello}".utf8).write(to: rtfdPkg.appendingPathComponent("TXT.rtf"))

        let resolvedImg = ImageAttachmentStore.shared.resolvedURL(
            forImagePath: "banner.png",
            in: location.effectiveImagesDirectory
        )
        XCTAssertEqual(resolvedImg?.standardizedFileURL, imgFile.resolvingSymlinksInPath().standardizedFileURL)

        let resolvedRTFD = RichTextDocumentStore.shared.resolvedPackageURL(
            forRTFDPath: "note.rtfd",
            in: location.effectiveRichTextDirectory
        )
        XCTAssertEqual(resolvedRTFD?.standardizedFileURL, rtfdPkg.resolvingSymlinksInPath().standardizedFileURL)
    }

    func testCrossStoreMoveMountWriteFailurePreservesPrimaryAndDoesNotNotify() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let movingSnippet = SnippetModel(triggerKeyword: ";move", replacementText: "Important")
        let personalGroup = SnippetGroup(name: "Personal", snippets: [movingSnippet])
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)

        let rwDir = tempRoot.appendingPathComponent("FailingMount", isDirectory: true)
        let mountGroup = SnippetGroup(
            name: "Shared",
            snippets: [SnippetModel(triggerKeyword: ";shared", replacementText: "Initial")]
        )
        try writePerGroupDirectory(at: rwDir, groups: [mountGroup])
        let mountRecord = try coordinator.mount(url: rwDir, displayName: "Shared", accessMode: .readWrite)

        // Mutate the mounted directory externally on disk so the mount store's save fails
        // deterministically with `.blockedByRemoteChange` without depending on POSIX permissions.
        try writePerGroupDirectory(
            at: rwDir,
            groups: [SnippetGroup(
                id: mountGroup.id,
                name: "Shared",
                snippets: [SnippetModel(triggerKeyword: ";shared", replacementText: "ExternalUpdate")]
            )]
        )

        var didFinishRegistering = false
        var localMutationNotifications = 0
        var observedMissingPrimarySnippet = false
        let token = primary.addGroupListener { groups in
            guard didFinishRegistering else { return }
            if primary.currentGroupNotificationOrigin == .localMutation {
                localMutationNotifications += 1
            }
            let primarySnippets = groups.filter { !$0.isMounted }.flatMap(\.snippets)
            if !primarySnippets.contains(where: { $0.id == movingSnippet.id }) {
                observedMissingPrimarySnippet = true
            }
        }
        didFinishRegistering = true
        defer { primary.removeListener(token: token) }

        let result = primary.mutateGroups { groups in
            guard let personalIdx = groups.firstIndex(where: { !$0.isMounted && $0.name == "Personal" }),
                  let mountIdx = groups.firstIndex(where: { $0.mountID == mountRecord.id }),
                  let snippetIdx = groups[personalIdx].snippets.firstIndex(where: { $0.id == movingSnippet.id }) else {
                return false
            }
            let snippet = groups[personalIdx].snippets.remove(at: snippetIdx)
            groups[mountIdx].snippets.append(snippet)
            return true
        }

        guard case .refused = result else {
            XCTFail("Expected .refused when mount write fails during cross-store move, got \(result)")
            return
        }

        // Primary library still has the snippet intact, and no primary local-mutation notification fired.
        let primarySnippets = primary.loadPrimaryGroups().flatMap(\.snippets)
        XCTAssertTrue(primarySnippets.contains(where: { $0.id == movingSnippet.id }))
        XCTAssertEqual(localMutationNotifications, 0)
        XCTAssertFalse(observedMissingPrimarySnippet)
    }

    func testCrossStoreMoveRollsBackEarlierMountWhenLaterMountOrPrimaryFails() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let personalSnippet = SnippetModel(triggerKeyword: ";me", replacementText: "Personal")
        let personalGroup = SnippetGroup(name: "Personal", snippets: [personalSnippet])
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)

        let rwDirA = tempRoot.appendingPathComponent("SharedA", isDirectory: true)
        let groupA = SnippetGroup(
            name: "Shared A",
            snippets: [SnippetModel(triggerKeyword: ";a", replacementText: "OriginalA")]
        )
        try writePerGroupDirectory(at: rwDirA, groups: [groupA])
        let recA = try coordinator.mount(url: rwDirA, displayName: "Shared A", accessMode: .readWrite)

        let rwDirB = tempRoot.appendingPathComponent("SharedB", isDirectory: true)
        let groupB = SnippetGroup(
            name: "Shared B",
            snippets: [SnippetModel(triggerKeyword: ";b", replacementText: "OriginalB")]
        )
        try writePerGroupDirectory(at: rwDirB, groups: [groupB])
        let recB = try coordinator.mount(url: rwDirB, displayName: "Shared B", accessMode: .readWrite)

        // Part 1: Cause mount B to fail on save; mount A must roll back to OriginalA and primary stays untouched.
        try writePerGroupDirectory(
            at: rwDirB,
            groups: [SnippetGroup(
                id: groupB.id,
                name: "Shared B",
                snippets: [SnippetModel(triggerKeyword: ";b", replacementText: "RemoteB")]
            )]
        )

        let multiMountResult = primary.mutateGroups { groups in
            guard let pIdx = groups.firstIndex(where: { !$0.isMounted && $0.name == "Personal" }),
                  let aIdx = groups.firstIndex(where: { $0.mountID == recA.id }),
                  let bIdx = groups.firstIndex(where: { $0.mountID == recB.id }) else {
                return false
            }
            groups[pIdx].snippets[0].replacementText = "ChangedPrimary"
            groups[aIdx].snippets[0].replacementText = "ChangedA"
            groups[bIdx].snippets[0].replacementText = "ChangedB"
            return true
        }
        guard case .refused = multiMountResult else {
            XCTFail("Expected .refused when second mount save fails, got \(multiMountResult)")
            return
        }

        let reloadedA1 = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: rwDirA).document)
        XCTAssertEqual(reloadedA1.groups.first?.snippets.first?.replacementText, "OriginalA")
        XCTAssertEqual(primary.loadPrimaryGroups().first?.snippets.first?.replacementText, "Personal")

        // Part 2: Cause primary commit to fail after mount A succeeds; mount A must roll back to OriginalA.
        try writeSingleJSON(
            at: primary.fileURL,
            groups: [SnippetGroup(
                id: personalGroup.id,
                name: "Personal",
                snippets: [SnippetModel(id: personalSnippet.id, title: ";me", triggerKeyword: ";me", replacementText: "RemotePrimary")]
            )]
        )

        let primaryFailResult = primary.mutateGroups { groups in
            guard let pIdx = groups.firstIndex(where: { !$0.isMounted && $0.name == "Personal" }),
                  let aIdx = groups.firstIndex(where: { $0.mountID == recA.id }) else {
                return false
            }
            let moved = groups[pIdx].snippets.remove(at: 0)
            groups[aIdx].snippets.append(moved)
            return true
        }
        guard case .refused = primaryFailResult else {
            XCTFail("Expected .refused when primary commit fails, got \(primaryFailResult)")
            return
        }

        let reloadedA2 = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: rwDirA).document)
        XCTAssertEqual(reloadedA2.groups.first?.snippets.map(\.triggerKeyword), [";a"])
        XCTAssertEqual(reloadedA2.groups.first?.snippets.first?.replacementText, "OriginalA")
        XCTAssertEqual(primary.loadPrimaryGroups().first?.snippets.map(\.triggerKeyword), [";me"])
    }

    func testPublishGroupMountFailurePreservesPrimaryGroup() throws {
        let (primary, coordinator, registryURL) = try makePrimaryAndCoordinator()

        let publishGroup = SnippetGroup(
            name: "Design",
            snippets: [SnippetModel(triggerKeyword: ";des", replacementText: "Shared Design")]
        )
        XCTAssertTrue(primary.saveGroups([publishGroup]).didSave)

        // Replace the registry file path with a non-empty directory so `registry.add` throws
        // during `coordinator.mount(...)`.
        try FileManager.default.createDirectory(at: registryURL, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: registryURL.appendingPathComponent("blocker.txt"))

        let destDir = tempRoot.appendingPathComponent("PublishedDesign", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true
        )

        XCTAssertFalse(result.success)
        XCTAssertNil(result.record)
        XCTAssertNotNil(result.message)

        let remainingPrimary = primary.loadPrimaryGroups().filter { $0.id != SnippetDocument.secretGroupID }
        XCTAssertEqual(remainingPrimary.map(\.id), [publishGroup.id])
        XCTAssertTrue(coordinator.mountStates().isEmpty)
    }

    func testPublishGroupPrimaryRemovalFailureRollsBackMount() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let publishGroup = SnippetGroup(
            name: "Ops",
            snippets: [SnippetModel(triggerKeyword: ";ops", replacementText: "Runbook")]
        )
        XCTAssertTrue(primary.saveGroups([publishGroup]).didSave)

        // Externally modify `primary.fileURL` so `mutatePrimaryGroupsOnly` returns
        // `.refused(.blockedByRemoteChange)` after mounting succeeds.
        try writeSingleJSON(
            at: primary.fileURL,
            groups: [SnippetGroup(
                id: publishGroup.id,
                name: "Ops",
                snippets: [SnippetModel(triggerKeyword: ";ops", replacementText: "ExternalEdit")]
            )]
        )

        let destDir = tempRoot.appendingPathComponent("PublishedOps", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true
        )

        XCTAssertFalse(result.success)
        XCTAssertNil(result.record)
        XCTAssertNotNil(result.message)
        XCTAssertTrue(coordinator.mountStates().isEmpty)

        let remainingPrimary = primary.loadPrimaryGroups().filter { $0.id != SnippetDocument.secretGroupID }
        XCTAssertEqual(remainingPrimary.map(\.id), [publishGroup.id])
    }

    func testPublishGroupDefersNotificationsUntilPrimaryRemovalCompletes() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let keepGroup = SnippetGroup(
            name: "Keep",
            snippets: [SnippetModel(triggerKeyword: ";keep", replacementText: "Stay")]
        )
        let publishGroup = SnippetGroup(
            name: "Frontend",
            snippets: [SnippetModel(triggerKeyword: ";fe", replacementText: "UI")]
        )
        XCTAssertTrue(primary.saveGroups([keepGroup, publishGroup]).didSave)

        var didFinishRegistering = false
        var observedDuplicateGroupID = false
        let primaryToken = primary.addGroupListener { groups in
            guard didFinishRegistering else { return }
            let ids = groups.map(\.id)
            if Set(ids).count != ids.count {
                observedDuplicateGroupID = true
            }
        }
        didFinishRegistering = true
        defer { primary.removeListener(token: primaryToken) }

        let coordToken = coordinator.addChangeListener {
            let ids = primary.loadGroups().map(\.id)
            if Set(ids).count != ids.count {
                observedDuplicateGroupID = true
            }
        }
        defer { coordinator.removeChangeListener(token: coordToken) }

        let destDir = tempRoot.appendingPathComponent("PublishedFrontend", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true
        )

        XCTAssertTrue(result.success)
        XCTAssertFalse(observedDuplicateGroupID)
    }

    func testPublishGroupFailsClosedOnMissingImageAttachment() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let primaryImagesDir = primary.fileURL.deletingLastPathComponent().appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryImagesDir, withIntermediateDirectories: true)
        let primaryImageStore = ImageAttachmentStore(directory: primaryImagesDir)

        let publishGroup = SnippetGroup(
            name: "MissingAssets",
            snippets: [SnippetModel(triggerKeyword: ";img", replacementText: "", imagePath: "missing.png")]
        )
        XCTAssertTrue(primary.saveGroups([publishGroup]).didSave)

        let destDir = tempRoot.appendingPathComponent("PublishedMissingImage", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true,
            imageStore: primaryImageStore
        )

        XCTAssertFalse(result.success)
        XCTAssertNil(result.record)
        XCTAssertTrue(result.message?.contains("missing.png") == true)
        XCTAssertTrue(coordinator.mountStates().isEmpty)

        let remainingPrimary = primary.loadPrimaryGroups().filter { $0.id != SnippetDocument.secretGroupID }
        XCTAssertEqual(remainingPrimary.map(\.id), [publishGroup.id])
    }

    func testPublishGroupFailsClosedAndPrefetchesEvictedImageAttachment() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let primaryImagesDir = primary.fileURL.deletingLastPathComponent().appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryImagesDir, withIntermediateDirectories: true)
        let primaryImageStore = ImageAttachmentStore(directory: primaryImagesDir)

        // Create a valid local image alongside an evicted `.icloud` placeholder to verify no partial files remain.
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: primaryImagesDir.appendingPathComponent("present.png"))
        let evictedPlaceholder = primaryImagesDir.appendingPathComponent(".cloud-logo.png.icloud")
        try Data("icloud-placeholder".utf8).write(to: evictedPlaceholder)

        let originalDownload = ImageAttachmentStore.startUbiquitousDownload
        let originalTimeout = ImageAttachmentStore.ubiquitousDownloadTimeout
        var requestedDownloads: [URL] = []
        ImageAttachmentStore.ubiquitousDownloadTimeout = 0
        ImageAttachmentStore.startUbiquitousDownload = { url in
            requestedDownloads.append(url)
        }
        defer {
            ImageAttachmentStore.startUbiquitousDownload = originalDownload
            ImageAttachmentStore.ubiquitousDownloadTimeout = originalTimeout
        }

        let publishGroup = SnippetGroup(
            name: "CloudImages",
            snippets: [
                SnippetModel(triggerKeyword: ";ok", replacementText: "", imagePath: "present.png"),
                SnippetModel(triggerKeyword: ";evicted", replacementText: "", imagePath: "cloud-logo.png")
            ]
        )
        XCTAssertTrue(primary.saveGroups([publishGroup]).didSave)

        let destDir = tempRoot.appendingPathComponent("PublishedEvictedImage", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true,
            imageStore: primaryImageStore
        )

        XCTAssertFalse(result.success)
        XCTAssertNil(result.record)
        XCTAssertTrue(result.message?.contains("cloud-logo.png") == true)
        XCTAssertTrue(requestedDownloads.contains(where: { $0.lastPathComponent == "cloud-logo.png" }))
        XCTAssertTrue(coordinator.mountStates().isEmpty)

        let remainingPrimary = primary.loadPrimaryGroups().filter { $0.id != SnippetDocument.secretGroupID }
        XCTAssertEqual(remainingPrimary.map(\.id), [publishGroup.id])
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: LibraryLocation.directory(destDir)
                    .effectiveImagesDirectory
                    .appendingPathComponent("present.png")
                    .path
            )
        )
    }

    func testPublishGroupFailsClosedAndPrefetchesEvictedRTFDPackageAndMember() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let primaryRichTextDir = primary.fileURL.deletingLastPathComponent().appendingPathComponent("RichText", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryRichTextDir, withIntermediateDirectories: true)
        let primaryRichTextStore = RichTextDocumentStore(directory: primaryRichTextDir)

        // Case 1: Package-level evicted `.rtfd` placeholder.
        let evictedPackagePlaceholder = primaryRichTextDir.appendingPathComponent(".cloud-note.rtfd.icloud")
        try Data("icloud-placeholder".utf8).write(to: evictedPackagePlaceholder)

        // Case 2: Materialized `.rtfd` package directory containing an evicted member placeholder.
        let memberEvictedPkg = primaryRichTextDir.appendingPathComponent("member-evicted.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: memberEvictedPkg, withIntermediateDirectories: true)
        try Data("icloud-placeholder".utf8).write(to: memberEvictedPkg.appendingPathComponent(".TXT.rtf.icloud"))

        let originalDownload = RichTextDocumentStore.startUbiquitousDownload
        let originalTimeout = RichTextDocumentStore.ubiquitousDownloadTimeout
        var requestedDownloads: [URL] = []
        RichTextDocumentStore.ubiquitousDownloadTimeout = 0
        RichTextDocumentStore.startUbiquitousDownload = { url in
            requestedDownloads.append(url)
        }
        defer {
            RichTextDocumentStore.startUbiquitousDownload = originalDownload
            RichTextDocumentStore.ubiquitousDownloadTimeout = originalTimeout
        }

        let packageGroup = SnippetGroup(
            name: "CloudRTFDPackage",
            snippets: [SnippetModel(triggerKeyword: ";pkg", replacementText: "Fallback", rtfdPath: "cloud-note.rtfd")]
        )
        let memberGroup = SnippetGroup(
            name: "CloudRTFDMember",
            snippets: [SnippetModel(triggerKeyword: ";mem", replacementText: "Fallback", rtfdPath: "member-evicted.rtfd")]
        )
        XCTAssertTrue(primary.saveGroups([packageGroup, memberGroup]).didSave)

        let destPkgDir = tempRoot.appendingPathComponent("PublishedEvictedRTFD", isDirectory: true)
        let pkgResult = coordinator.publishGroup(
            packageGroup,
            toDirectory: destPkgDir,
            primaryStore: primary,
            removeFromPrimary: true,
            richTextStore: primaryRichTextStore
        )
        XCTAssertFalse(pkgResult.success)
        XCTAssertNil(pkgResult.record)
        XCTAssertTrue(pkgResult.message?.contains("cloud-note.rtfd") == true)
        XCTAssertTrue(requestedDownloads.contains(where: { $0.lastPathComponent == "cloud-note.rtfd" }))
        XCTAssertTrue(coordinator.mountStates().isEmpty)

        requestedDownloads.removeAll()
        let destMemberDir = tempRoot.appendingPathComponent("PublishedEvictedRTFDMember", isDirectory: true)
        let memberResult = coordinator.publishGroup(
            memberGroup,
            toDirectory: destMemberDir,
            primaryStore: primary,
            removeFromPrimary: true,
            richTextStore: primaryRichTextStore
        )
        XCTAssertFalse(memberResult.success)
        XCTAssertNil(memberResult.record)
        XCTAssertTrue(memberResult.message?.contains("member-evicted.rtfd") == true)
        XCTAssertTrue(requestedDownloads.contains(where: { $0.lastPathComponent == "TXT.rtf" }))
        XCTAssertTrue(coordinator.mountStates().isEmpty)

        let remainingPrimaryIDs = Set(
            primary.loadPrimaryGroups()
                .filter { $0.id != SnippetDocument.secretGroupID }
                .map(\.id)
        )
        XCTAssertEqual(remainingPrimaryIDs, [packageGroup.id, memberGroup.id])
    }
}

private extension SnippetModel {
    /// Test-local convenience: the tests identify snippets by trigger, so the required `title`
    /// mirrors it.
    init(
        triggerKeyword: String,
        replacementText: String,
        imagePath: String = "",
        rtfdPath: String = "",
        isSecret: Bool = false
    ) {
        self.init(
            title: triggerKeyword,
            triggerKeyword: triggerKeyword,
            replacementText: replacementText,
            imagePath: imagePath,
            rtfdPath: rtfdPath,
            isSecret: isSecret
        )
    }
}
