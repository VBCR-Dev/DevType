import AppKit
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class UpdateFlowTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        DevTypeAlert.scrollablePresenterOverride = nil
        super.tearDown()
    }

    func testPresentSilentWhenNothingToReportSuppressesAlerts() {
        var alertPresented = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertPresented = true
        }
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, _, _, _, _, _ in
            alertPresented = true
        }

        let currentVersion = AppVersion("1.0.0")!
        let latestVersion = AppVersion("1.0.0")!
        let release = ReleaseInfo(
            version: latestVersion,
            tagName: "v1.0.0",
            name: "Release",
            notes: "Notes",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.0.0")!,
            publishedAt: Date()
        )

        UpdateFlow.present(.skipped(release), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)

        UpdateFlow.present(.upToDate(current: currentVersion, latest: latestVersion), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)

        UpdateFlow.present(.undeterminedLocalVersion(raw: "custom-build"), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)

        UpdateFlow.present(.failed(.timedOut), window: nil, silentWhenNothingToReport: true)
        XCTAssertFalse(alertPresented)
    }

    func testPresentUpdateAvailableWithNotesAndButtons() {
        let newerVersion = AppVersion("1.1.0")!
        let release = ReleaseInfo(
            version: newerVersion,
            tagName: "v1.1.0",
            name: "Release 1.1.0",
            notes: "Bug fixes and improvements",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.1.0")!,
            publishedAt: Date()
        )

        var scrollableCapturedTitle: String?
        var scrollableCapturedNotes: String?
        var scrollableCapturedButtons: [String]?
        var scrollableCallback: ((Int) -> Void)?

        DevTypeAlert.scrollablePresenterOverride = { title, _, _, notes, _, buttons, _, handler in
            scrollableCapturedTitle = title
            scrollableCapturedNotes = notes
            scrollableCapturedButtons = buttons
            scrollableCallback = handler
        }

        UpdateFlow.present(.updateAvailable(release), window: nil, silentWhenNothingToReport: false)

        XCTAssertNotNil(scrollableCapturedTitle)
        XCTAssertEqual(scrollableCapturedNotes, "Bug fixes and improvements")
        XCTAssertEqual(scrollableCapturedButtons?.count, 3)

        // Exercise skip button callback (index 1)
        scrollableCallback?(1)
        XCTAssertTrue(UpdatePreferences.isSkipped(release.version))

        // Reset skip for isolation
        UserDefaults.standard.removeObject(forKey: "DevTypeSkippedUpdateVersion")
    }

    func testPresentUpdateAvailableWithEmptyNotes() {
        let newerVersion = AppVersion("1.2.0")!
        let emptyNotesRelease = ReleaseInfo(
            version: newerVersion,
            tagName: "v1.2.0",
            name: nil,
            notes: "",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v1.2.0")!,
            publishedAt: nil
        )

        var scrollableCapturedNotes: String?
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, notes, _, _, _, _ in
            scrollableCapturedNotes = notes
        }

        UpdateFlow.present(.updateAvailable(emptyNotesRelease), window: nil, silentWhenNothingToReport: false)

        XCTAssertEqual(scrollableCapturedNotes, LocalizationManager.shared.s("updates.releaseNotes.empty"))
    }

    func testPresentUpToDateNormalAndDevBuild() {
        let currentVersion = AppVersion("1.0.0")!
        let latestVersion = AppVersion("1.0.0")!

        var capturedStyle: NSAlert.Style?
        var capturedMessage: String?

        DevTypeAlert.presenterOverride = { _, message, style, _, _, _ in
            capturedMessage = message
            capturedStyle = style
        }

        UpdateFlow.present(
            .upToDate(current: currentVersion, latest: latestVersion),
            window: nil,
            silentWhenNothingToReport: false
        )

        XCTAssertEqual(capturedStyle, .informational)
        XCTAssertTrue(capturedMessage?.contains("1.0.0") == true)

        // Development build ahead of release
        let devVersion = AppVersion("2.0.0-dev")!
        UpdateFlow.present(
            .upToDate(current: devVersion, latest: latestVersion),
            window: nil,
            silentWhenNothingToReport: false
        )

        XCTAssertEqual(capturedStyle, .informational)
        XCTAssertTrue(capturedMessage?.contains("2.0.0-dev") == true)
    }

    func testPresentUndeterminedLocalVersionAndFailed() {
        var capturedStyle: NSAlert.Style?
        DevTypeAlert.presenterOverride = { _, _, style, _, _, _ in
            capturedStyle = style
        }

        UpdateFlow.present(.undeterminedLocalVersion(raw: nil), window: nil, silentWhenNothingToReport: false)
        XCTAssertEqual(capturedStyle, .warning)

        UpdateFlow.present(.failed(.offline), window: nil, silentWhenNothingToReport: false)
        XCTAssertEqual(capturedStyle, .warning)
    }

    func testCheckAutomaticallyIfDueSuppressedWhenDisabled() {
        let original = UpdatePreferences.automaticCheckEnabled
        defer { UpdatePreferences.automaticCheckEnabled = original }

        UpdatePreferences.automaticCheckEnabled = false
        UpdateFlow.checkAutomaticallyIfDue()
        // No crash, returns immediately
    }

    func testCheckAutomaticallyIfDueWhenEnabled() {
        let original = UpdatePreferences.automaticCheckEnabled
        defer { UpdatePreferences.automaticCheckEnabled = original }

        UpdatePreferences.automaticCheckEnabled = true
        UpdateFlow.checkAutomaticallyIfDue()
    }

    func testCheckManuallyAndConcurrency() {
        // Hermetic: a stub checker on a private operation center. The default entry point asks
        // GitHub and presents its outcome whenever the request returns; with no window that is
        // an NSAlert.runModal, which, landing after this test's tearDown had cleared the
        // presenter override, blocked the main thread inside some later test until XCTest
        // aborted the whole DevTypeAppTests process.
        var alerts: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, _, _, _ in alerts.append(title) }
        let center = AsyncOperationCenter()
        let checks = Counter()
        let release = DispatchSemaphore(value: 0)
        let checker: @Sendable () async -> UpdateCheckOutcome = {
            checks.increment()
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = release.wait(timeout: .now() + 5)
                    resume.resume()
                }
            }
            return .upToDate(current: AppVersion("1.0.0")!, latest: AppVersion("1.0.0")!)
        }

        UpdateFlow.checkManually(window: nil, operationCenter: center, checker: checker)
        // A rapid second request while the first is in flight is rejected by single-flight.
        UpdateFlow.checkManually(window: nil, operationCenter: center, checker: checker)
        XCTAssertTrue(center.isRunning(.updateCheck))

        release.signal()
        let finished = expectation(description: "the manual check finishes and presents its outcome")
        let token = center.addObserver(deliverInitial: true) { ops in
            if !ops.contains(where: { $0.kind == .updateCheck }) { finished.fulfill() }
        }
        defer { center.removeObserver(token) }
        wait(for: [finished], timeout: 5)

        XCTAssertEqual(checks.value, 1, "the second request must not start another check")
        XCTAssertEqual(alerts.count, 1, "exactly one outcome alert")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    func testPresentUpdateAvailableDefaultButtonBranch() {
        let release = ReleaseInfo(
            version: AppVersion("2.0.0")!,
            tagName: "v2.0.0",
            name: "V2",
            notes: "Notes",
            releaseURL: URL(string: "https://github.com/bharathvbcr/DevType/releases/tag/v2.0.0")!,
            publishedAt: Date()
        )

        var callback: ((Int) -> Void)?
        DevTypeAlert.scrollablePresenterOverride = { _, _, _, _, _, _, _, handler in
            callback = handler
        }

        UpdateFlow.present(.updateAvailable(release), window: nil, silentWhenNothingToReport: false)
        callback?(2) // exercises default: break
    }

    func testBackgroundFailureRecordsPreferencesWithoutShowingModal() {
        UpdatePreferences.reset()
        defer { UpdatePreferences.reset() }

        var alertPresented = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertPresented = true
        }

        UpdateFlow.present(.failed(.offline), window: nil, silentWhenNothingToReport: true)

        XCTAssertFalse(alertPresented)
        XCTAssertEqual(
            UpdatePreferences.lastAutomaticCheckFailureMessage,
            UpdateCheckError.offline.userMessage
        )
        XCTAssertNotNil(UpdatePreferences.lastAutomaticCheckFailureDate)
    }

    func testPresentInstalledReleaseNotesShowsScrollableDialogOffline() {
        var capturedTitle: String?
        var capturedText: String?
        DevTypeAlert.scrollablePresenterOverride = { title, _, _, text, _, _, _, _ in
            capturedTitle = title
            capturedText = text
        }

        UpdateFlow.presentInstalledReleaseNotes(window: nil)

        XCTAssertNotNil(capturedTitle)
        XCTAssertNotNil(capturedText)
        XCTAssertFalse(capturedText?.isEmpty ?? true)
    }

    func testUpdateSchedulerTriggersOnWakeAndStopsAfterInvalidate() {
        let center = NotificationCenter()
        var triggerCount = 0
        let scheduler = UpdateScheduler(
            pollInterval: 3_600,
            workspaceCenter: center
        ) {
            triggerCount += 1
        }

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(triggerCount, 1)

        scheduler.invalidate()
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(triggerCount, 1)
    }

    func testRollbackToPreviousVersionReturnsEarlyWhenUpdateInstallIsRunning() throws {
        let center = AsyncOperationCenter()
        let activeID = try XCTUnwrap(center.begin(
            kind: .updateInstall,
            title: "Installing update",
            detail: nil,
            progress: .indeterminate,
            showsInFloatingHUD: true,
            blocksPreferencesLocalization: false,
            singleFlight: true,
            onCancel: nil
        ))
        defer { center.finish(id: activeID, outcome: .completed) }

        var presentedAlerts: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, _, _, _ in
            presentedAlerts.append(title)
        }

        let backup = PreviousBackupInfo(
            backupURL: URL(fileURLWithPath: "/tmp/DevType.app", isDirectory: true),
            version: "1.6.0",
            buildNumber: "100"
        )
        let targetApp = URL(fileURLWithPath: "/tmp/Target/DevType.app", isDirectory: true)

        UpdateFlow.rollbackToPreviousVersion(
            backup: backup,
            window: nil,
            operationCenter: center,
            installer: UpdateInstaller(runningAppURL: nil),
            targetAppURL: targetApp
        )

        XCTAssertTrue(presentedAlerts.isEmpty, "active .updateInstall must suppress rollback confirmation")
        XCTAssertTrue(center.isRunning(.updateInstall))
        XCTAssertEqual(center.operations.count, 1)
    }

    func testRollbackToPreviousVersionAcquiresSingleFlightLockBlocksOverlapAndFinishesOnError() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-updateflow-rollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let appName = "DevType-FlowRollback-\(UUID().uuidString).app"
        let targetApp = tempRoot.appendingPathComponent(appName, isDirectory: true)
        let backupURL = UpdateInstaller.previousBackupURL(for: targetApp)
        try? FileManager.default.removeItem(at: backupURL)
        defer { try? FileManager.default.removeItem(at: backupURL) }

        try makeFakeAppBundle(at: targetApp, version: "1.6.1")
        try makeFakeAppBundle(at: backupURL, version: "1.6.0")

        let center = AsyncOperationCenter()
        let invocations = Counter()
        let checkInvocations = Counter()
        let release = DispatchSemaphore(value: 0)
        var released = false
        defer {
            if !released {
                release.signal()
            }
        }

        let installer = UpdateInstaller(
            processRunner: { _, _ in
                invocations.increment()
                await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async {
                        _ = release.wait(timeout: .now() + 5)
                        resume.resume()
                    }
                }
                return UpdateProcessResult(exitCode: 1)
            },
            runningAppURL: nil
        )

        var alerts: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, buttons, _, handler in
            alerts.append(title)
            if buttons.count == 2 {
                handler?(0)
            }
        }

        let backup = PreviousBackupInfo(backupURL: backupURL, version: "1.6.0", buildNumber: "100")
        UpdateFlow.rollbackToPreviousVersion(
            backup: backup,
            window: nil,
            operationCenter: center,
            installer: installer,
            targetAppURL: targetApp
        )

        XCTAssertTrue(center.isRunning(.updateInstall))
        let opID = try XCTUnwrap(center.operation(ofKind: .updateInstall)?.id)

        // Overlapping rollback and manual update check must be blocked while rollback holds `.updateInstall`.
        UpdateFlow.rollbackToPreviousVersion(
            backup: backup,
            window: nil,
            operationCenter: center,
            installer: installer,
            targetAppURL: targetApp
        )
        UpdateFlow.checkManually(window: nil, operationCenter: center) {
            checkInvocations.increment()
            return .failed(.offline)
        }

        released = true
        release.signal()

        let finished = expectation(description: "rollback finishes and releases .updateInstall on error")
        let token = center.addObserver(deliverInitial: true) { ops in
            if !ops.contains(where: { $0.kind == .updateInstall }) {
                finished.fulfill()
            }
        }
        defer { center.removeObserver(token) }
        wait(for: [finished], timeout: 5)

        XCTAssertFalse(center.isRunning(.updateInstall))
        XCTAssertEqual(center.terminalOutcome(for: opID), .failed)
        XCTAssertEqual(invocations.value, 1, "overlapping rollback must not start a second swap")
        XCTAssertEqual(checkInvocations.value, 0, "manual update check must be blocked during rollback")
        XCTAssertEqual(alerts.count, 2, "expected confirmation alert followed by rollback failure alert")
    }

    func testRollbackConfirmationHandlerRejectsConcurrentInstallStartedWhileAlertWasOpen() throws {
        let center = AsyncOperationCenter()
        let invocations = Counter()
        let installer = UpdateInstaller(
            processRunner: { _, _ in
                invocations.increment()
                return UpdateProcessResult(exitCode: 1)
            },
            runningAppURL: nil
        )

        var confirmHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            confirmHandler = handler
        }

        let backup = PreviousBackupInfo(
            backupURL: URL(fileURLWithPath: "/tmp/DevType.app", isDirectory: true),
            version: "1.6.0",
            buildNumber: "100"
        )
        let targetApp = URL(fileURLWithPath: "/tmp/Target/DevType.app", isDirectory: true)

        UpdateFlow.rollbackToPreviousVersion(
            backup: backup,
            window: nil,
            operationCenter: center,
            installer: installer,
            targetAppURL: targetApp
        )
        let capturedHandler = try XCTUnwrap(confirmHandler)

        let activeID = try XCTUnwrap(center.begin(
            kind: .updateInstall,
            title: "Concurrent install",
            detail: nil,
            progress: .indeterminate,
            showsInFloatingHUD: true,
            blocksPreferencesLocalization: false,
            singleFlight: true,
            onCancel: nil
        ))
        defer { center.finish(id: activeID, outcome: .completed) }

        capturedHandler(0)

        XCTAssertEqual(center.operations.count, 1)
        XCTAssertEqual(invocations.value, 0, "single-flight begin must reject rollback after concurrent install starts")
    }

    private func makeFakeAppBundle(at url: URL, version: String) throws {
        let fm = FileManager.default
        let macOSDir = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": UpdateInstaller.expectedBundleIdentifier,
            "CFBundleExecutable": UpdateInstaller.expectedExecutableName,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "100"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: url.appendingPathComponent("Contents/Info.plist"))

        let exeURL = macOSDir.appendingPathComponent(UpdateInstaller.expectedExecutableName)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exeURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)
    }
}
