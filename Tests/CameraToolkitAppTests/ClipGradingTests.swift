@testable import CameraToolkitApp
import CameraToolkitCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// The app side of grading: blanket apply and its Undo, copy/paste, the
/// default look for new log clips, and the graded thumbnail cache key.
@MainActor
final class ClipGradingTests: XCTestCase {
    private let sidecar = """
    <NonRealTimeMeta><Group name="CameraUnitMetadataSet">
    <Item name="CaptureGammaEquation" value="s-log3-cine"/>
    <Item name="CaptureColorPrimaries" value="s-gamut3-cine"/>
    </Group></NonRealTimeMeta>
    """

    private func withSandbox(_ body: (URL, DashboardModel, EventsWorkspace) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CameraToolkitGrading-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = AppConfiguration(
            demoRootPath: root.appendingPathComponent("Safety Test").path,
            importSourcePath: root.appendingPathComponent("Card").path,
            archivePath: root.appendingPathComponent("Library/Originals").path,
            bufferPath: root.appendingPathComponent("Drive/Camera Buffer").path,
            cameraLibraryRootPath: root.appendingPathComponent("Library").path,
            catalogDatabasePath: root.appendingPathComponent("catalog.sqlite").path,
            activityLogPath: root.appendingPathComponent("activity.jsonl").path,
            selectedDeviceID: "sony-a7v"
        )
        let model = DashboardModel(jobs: [], configuration: configuration, configurationStore: ConfigurationStore(url: root.appendingPathComponent("config.json")))
        let workspace = EventsWorkspace(model: model, supportFolder: root.appendingPathComponent("Support", isDirectory: true))
        workspace.grading = ClipGrading(workspace: workspace, library: LUTLibrary(folder: root.appendingPathComponent("LUTs")))
        try await body(root, model, workspace)
    }

    /// Clips on a card: `log` of them with an S-Log3 sidecar, then `flat`
    /// without one, then a photo.
    private func makeItems(in root: URL, log: Int, flat: Int) throws -> [OrganizeItem] {
        let folder = root.appendingPathComponent("Card/M4ROOT/CLIP", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var items: [OrganizeItem] = []
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        for index in 0..<(log + flat) {
            let name = String(format: "C%04d", index + 1)
            let clip = folder.appendingPathComponent("\(name).MP4")
            try Data(repeating: UInt8(index), count: 64 + index).write(to: clip)
            var companions: [OrganizeFile] = []
            if index < log {
                let xml = folder.appendingPathComponent("\(name)M01.XML")
                try Data(sidecar.utf8).write(to: xml)
                companions.append(OrganizeFile(path: xml.path, size: Int64(sidecar.utf8.count), modifiedAt: date))
            }
            let file = OrganizeFile(path: clip.path, size: Int64(64 + index), modifiedAt: date)
            items.append(OrganizeItem(primary: file, companions: companions, kind: .video, captureDate: date, hasCameraDate: true))
        }
        let photo = folder.appendingPathComponent("DSC00001.JPG")
        try Data([0xFF]).write(to: photo)
        items.append(OrganizeItem(primary: OrganizeFile(path: photo.path, size: 1, modifiedAt: date), kind: .photo, captureDate: date, hasCameraDate: true))
        return items
    }

    func testBlanketApplyGradesOnlyLogClipsAndUndoesInOneStep() async throws {
        try await withSandbox { root, model, workspace in
            let grading = workspace.grading
            let items = try makeItems(in: root, log: 3, flat: 2)
            await grading.ensureDetected(items)
            XCTAssertEqual(items.filter { grading.profile(for: $0) != nil }.count, 3)
            // S-Log3 is converted out of the box (the Sony conversion).
            guard case .graded(let converted) = grading.tileMark(for: OrganizeStack(items: [items[0]])) else {
                return XCTFail("a log clip is drawn converted")
            }
            XCTAssertEqual(converted.conversion, .builtIn)
            XCTAssertEqual(converted.grade.look, GradeLook.none)
            XCTAssertNil(grading.tileMark(for: OrganizeStack(items: [items[3]])), "not log: no marker")
            // With the conversion off, a log clip is flat and wears the marker.
            grading.setDefaultConversion(.off, for: .sLog3SGamut3Cine)
            XCTAssertEqual(grading.tileMark(for: OrganizeStack(items: [items[0]])), .flatLog(.sLog3SGamut3Cine), "log and flat: the quiet marker")
            grading.setDefaultConversion(.auto, for: .sLog3SGamut3Cine)

            // One clip already has its own exposure; it keeps it.
            grading.setGrade(ClipGrade(look: .none, exposure: 0.5), for: [items[1]], undoTitle: "Adjust Grade")
            let applied = grading.applyLook(.builtIn(.softFilm), intensity: 0.8, toLogClipsIn: items)
            XCTAssertEqual(applied, 3)
            let grades = model.configuration.colorGrades
            XCTAssertEqual(grades.count, 3, "the flat clips and the photo are left alone")
            XCTAssertEqual(grades[ClipGrading.fileKey(items[0].primary)], ClipGrade(look: .builtIn(.softFilm), intensity: 0.8))
            XCTAssertEqual(grades[ClipGrading.fileKey(items[1].primary)]?.exposure, 0.5)
            XCTAssertEqual(grades[ClipGrading.fileKey(items[1].primary)]?.look, .builtIn(.softFilm))
            guard case .graded(let recipe) = grading.tileMark(for: OrganizeStack(items: [items[0]])) else {
                return XCTFail("a graded tile draws the graded picture")
            }
            XCTAssertEqual(recipe.profile, .sLog3SGamut3Cine)
            XCTAssertEqual(recipe.range, .full)
            XCTAssertEqual(recipe.conversion, .builtIn, "the look sits on the conversion")
            XCTAssertTrue(workspace.undoMenuTitle?.contains("Apply Soft Film") == true, workspace.undoMenuTitle ?? "nil")

            // ⌘Z takes the whole blanket back; the earlier own grade remains.
            workspace.undo()
            XCTAssertEqual(model.configuration.colorGrades, [ClipGrading.fileKey(items[1].primary): ClipGrade(look: .none, exposure: 0.5)])
            workspace.redo()
            XCTAssertEqual(model.configuration.colorGrades.count, 3)
            // No file was touched.
            for item in items { XCTAssertTrue(FileManager.default.fileExists(atPath: item.primary.path)) }
        }
    }

    func testCopyPasteAndRemoveGrade() async throws {
        try await withSandbox { root, model, workspace in
            let grading = workspace.grading
            let items = try makeItems(in: root, log: 2, flat: 1)
            await grading.ensureDetected(items)
            var warm = ClipGrade(look: .builtIn(.tealOrange), intensity: 0.7)
            warm.temperature = 25
            grading.setGrade(warm, for: [items[0]], undoTitle: "Adjust Grade")
            grading.copyGrade(from: items[0])
            grading.markProfile(.marked(.djiDLogM), for: [items[2]])
            grading.pasteGrade(to: [items[1], items[2]])
            XCTAssertEqual(model.configuration.colorGrades[ClipGrading.fileKey(items[1].primary)], warm)
            XCTAssertEqual(model.configuration.colorGrades[ClipGrading.fileKey(items[2].primary)]?.profileMark, .marked(.djiDLogM), "a pasted grade keeps the clip's own profile label")
            XCTAssertEqual(model.configuration.colorGrades[ClipGrading.fileKey(items[2].primary)]?.temperature, 25)
            grading.removeGrade(from: [items[1]])
            XCTAssertNil(model.configuration.colorGrades[ClipGrading.fileKey(items[1].primary)])
            workspace.undo()
            XCTAssertEqual(model.configuration.colorGrades[ClipGrading.fileKey(items[1].primary)], warm)
        }
    }

    func testDefaultLookAppliesToLogClipsWithoutTheirOwnGrade() async throws {
        try await withSandbox { root, model, workspace in
            let grading = workspace.grading
            let items = try makeItems(in: root, log: 1, flat: 1)
            await grading.ensureDetected(items)
            XCTAssertEqual(grading.effectiveGrade(for: items[0])?.look, GradeLook.none)
            grading.setDefaultLook(.builtIn(.brightAiry), for: .sLog3SGamut3Cine)
            XCTAssertEqual(grading.effectiveGrade(for: items[0])?.look, .builtIn(.brightAiry), "new log clips get the default look")
            XCTAssertEqual(grading.effectiveGrade(for: items[0])?.intensity, BuiltInLook.brightAiry.defaultIntensity)
            XCTAssertEqual(grading.effectiveGrade(for: items[1])?.look, GradeLook.none, "not log: no default look")
            XCTAssertTrue(model.configuration.colorGrades.isEmpty, "nothing is written per clip")
            // A clip's own choice of no look wins over the default.
            grading.setGrade(ClipGrade(look: .none, exposure: 0.3), for: [items[0]], undoTitle: "Adjust Grade")
            XCTAssertEqual(grading.effectiveGrade(for: items[0])?.look, GradeLook.none)
        }
    }

    /// With render-before-sync on, the Sync is its own queued job right
    /// behind the render: it keeps its place, and still runs when the render
    /// is taken off the queue (or fails, or is stopped).
    func testSyncIsQueuedBehindTheRenderAndSurvivesItsCancellation() async throws {
        try await withSandbox { root, model, workspace in
            let grading = workspace.grading
            let event = SavedCameraEvent(name: "Beach Day", eventDate: Date(timeIntervalSince1970: 1_780_000_000))
            let date = Date(timeIntervalSince1970: 1_780_000_100)
            model.updateConfiguration { configuration in
                configuration.savedEvents = [event]
                configuration.photoEventAssignments = [PhotoEventAssignment(
                    sourceRootPath: root.appendingPathComponent("Card").path, relativePath: "C0001.MP4",
                    fileSize: 64, modifiedAt: date, eventID: event.id, deviceID: "sony-a7v"
                )]
                configuration.gradeDefaults.setLook(.builtIn(.softFilm), for: .sLog3SGamut3Cine)
                configuration.renderGradedCopiesBeforeSync = true
            }
            let assignment = model.configuration.photoEventAssignments[0]
            let clip = try XCTUnwrap(workspace.locations.driveURL(for: assignment, event: event, policy: .buffer))
            try FileManager.default.createDirectory(at: clip.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 64).write(to: clip)
            try Data(sidecar.utf8).write(to: clip.deletingLastPathComponent().appendingPathComponent("C0001M01.XML"))

            var asked: [ClipGrading.RenderBeforeSyncSummary] = []
            grading.confirmRenderBeforeSync = { summary in
                asked.append(summary)
                return .renderThenSync
            }
            UserDefaults.standard.removeObject(forKey: ClipGrading.renderBeforeSyncConfirmedKey)
            defer { UserDefaults.standard.removeObject(forKey: ClipGrading.renderBeforeSyncConfirmedKey) }
            // Another job holds the gate, so both wait in the queue.
            model.isBusy = true
            var syncedNow = false
            var queuedSyncStarts: [UUID] = []
            grading.renderBeforeSyncIfWanted(
                events: [event], syncTitle: "Beach Day",
                syncNow: { syncedNow = true },
                queueSync: { queuedSyncStarts.append($0) }
            )
            let deadline = ContinuousClock.now + .seconds(20)
            while model.queuedFileJobs.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(asked.count, 1, "the first run asks")
            XCTAssertEqual(asked.first?.count, 1)
            XCTAssertTrue(asked.first?.isFirstRun == true)
            XCTAssertFalse(syncedNow)
            XCTAssertEqual(model.queuedFileJobs.map(\.action), [.gradeRender, .syncBuffer], "the sync waits right behind the render")

            // Taking the render off the queue leaves the sync queued.
            model.cancelQueuedFileJob(id: model.queuedFileJobs[0].id)
            XCTAssertEqual(model.queuedFileJobs.map(\.action), [.syncBuffer])
            let syncID = model.queuedFileJobs[0].id
            model.isBusy = false
            model.startNextQueuedFileJobIfPossible()
            XCTAssertEqual(queuedSyncStarts, [syncID], "the sync starts with its own queued row")
        }
    }

    /// The pre-sync check runs clips side by side within one time budget,
    /// reports progress, and leaves clips a sleeping NAS did not answer for
    /// as unchecked instead of waiting for each in turn.
    func testPreSyncSurveyIsConcurrentBudgetedAndReportsProgress() throws {
        let requests = (1...12).map { index in
            GradedRenderRequest(
                source: URL(fileURLWithPath: "/Volumes/Buffer/2026/Trip/Originals/A7V/C\(String(format: "%04d", index)).MP4"),
                recipe: GradeRecipe(grade: .converted, profile: .sLog3SGamut3Cine),
                sourceKey: "C\(index)|1|1", sourceModifiedAt: Date(),
                outputFolder: URL(fileURLWithPath: "/Volumes/Buffer/2026/Trip/Edited/Rec709")
            )
        }
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var calls: [Int] = []
            func add(_ value: Int) { lock.withLock { calls.append(value) } }
        }
        let progress = Counter()
        var started = Date()
        let quick = ClipGrading.survey(
            requests, renderer: GradeRenderer(), budget: 20,
            check: { request, _ in
                Thread.sleep(forTimeInterval: 0.4)
                return request.sourceKey == "C3|1|1" ? .found(URL(fileURLWithPath: "/x")) : .none
            },
            estimate: { _ in 1_000 },
            progress: { done, _ in progress.add(done) }
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "twelve 0.4 s checks run side by side")
        XCTAssertEqual(quick.alreadyThere, 1)
        XCTAssertEqual(quick.pending.count, 11)
        XCTAssertEqual(quick.estimatedBytes, 11_000)
        XCTAssertEqual(quick.unchecked, 0)
        XCTAssertEqual(progress.calls.count, 12, "progress for every clip")

        started = Date()
        let asleep = ClipGrading.survey(
            requests, renderer: GradeRenderer(), budget: 1,
            check: { _, _ in Thread.sleep(forTimeInterval: 2.5); return .unknown },
            estimate: { _ in 1_000 }
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 4.5, "bounded by the budget, not 12 × the read timeout")
        XCTAssertEqual(asleep.unchecked, 12)
        XCTAssertEqual(asleep.pending.count, 12, "unchecked clips stay in the plan; their render looks again")
        XCTAssertEqual(asleep.alreadyThere, 0)
    }

    func testRenderJobStopsOnStopAndBeforeRunningOutOfSpace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GradeStop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let requests = (1...3).map { index in
            GradedRenderRequest(
                source: folder.appendingPathComponent("C000\(index).MP4"),
                recipe: GradeRecipe(grade: .converted, profile: .sLog3SGamut3Cine),
                sourceKey: "C000\(index)|1|1", sourceModifiedAt: Date(),
                outputFolder: folder.appendingPathComponent("Edited/Rec709", isDirectory: true)
            )
        }
        let stopped = try ClipGrading.runRender(requests, isStopped: { true }, progress: { _ in })
        XCTAssertTrue(stopped.rendered.isEmpty)
        XCTAssertEqual(stopped.stoppedReason, "Stopped after 0 of 3.")

        let full = try ClipGrading.runRender(
            requests,
            availableBytes: { _ in 6 * 1_024 * 1_024 * 1_024 },
            estimatedBytes: { _ in 2 * 1_024 * 1_024 * 1_024 },
            progress: { _ in }
        )
        XCTAssertTrue(full.rendered.isEmpty, "nothing is started that would eat the last of the space")
        XCTAssertTrue(full.stoppedReason?.hasPrefix("Stopped before C0001.MP4") == true, full.stoppedReason ?? "nil")
        XCTAssertTrue(ClipGrading.summary(full, refusals: []).contains("kept free"))
    }

    func testGradedThumbnailsAreCachedUnderTheirOwnKey() async throws {
        try await withSandbox { root, _, _ in
            let url = root.appendingPathComponent("frame.png")
            try writeGradient(to: url)
            let loader = TileImageLoader(purgesOnMemoryPressure: false)
            let warm = GradeRecipe(grade: ClipGrade(temperature: 60), profile: nil, range: .full)
            var cool = warm
            cool.grade.temperature = -60

            XCTAssertNotEqual(TileImageLoader.gradedKeySuffix(warm), TileImageLoader.gradedKeySuffix(cool))
            XCTAssertEqual(TileImageLoader.gradedKeySuffix(warm), TileImageLoader.gradedKeySuffix(GradeRecipe(grade: ClipGrade(temperature: 60), profile: nil, range: .full)))

            let graded = try await XCTUnwrapAsync(await loader.image(for: url, maximumPixelSize: 384, orientation: nil, grade: warm))
            XCTAssertNotNil(loader.cachedImage(for: url, maximumPixelSize: 384, orientation: nil, grade: warm))
            XCTAssertNil(loader.cachedImage(for: url, maximumPixelSize: 384, orientation: nil, grade: cool), "a changed grade is a different picture")
            let plain = try XCTUnwrap(loader.cachedImage(for: url, maximumPixelSize: 384, orientation: nil, grade: nil), "the plain decode is shared and kept")
            XCTAssertTrue(loader.cachedImage(for: url, maximumPixelSize: 384, orientation: nil, grade: GradeRecipe(grade: ClipGrade(), profile: nil)) === plain, "an identity grade is the plain picture")
            XCTAssertNotEqual(redBlueBalance(graded), redBlueBalance(plain), accuracy: 0.02, "the graded tile really is graded")
            XCTAssertGreaterThan(redBlueBalance(graded), redBlueBalance(plain), "warmer")
        }
    }

    private func writeGradient(to url: URL) throws {
        let w = 64, h = 36
        let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for x in 0..<w {
            let v = CGFloat(x) / CGFloat(w)
            context.setFillColor(red: 0.3 + v * 0.4, green: 0.4, blue: 0.5, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: h))
        }
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func redBlueBalance(_ image: CGImage) -> Double {
        let w = 16, h = 9
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var red = 0.0, blue = 0.0
        for i in stride(from: 0, to: data.count, by: 4) {
            red += Double(data[i])
            blue += Double(data[i + 2])
        }
        return (red - blue) / Double(w * h * 255)
    }

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }

    /// A Gyroflow line that arrives after the grade began is stale: it
    /// moves neither the job's frame counter nor the step shown.
    func testALateStabilizeReportAfterTheGradeBeganIsDropped() throws {
        let tally = RenderFrameTally()
        let steps = [RenderFrameTally.stabilize, RenderFrameTally.grade]
        XCTAssertEqual(tally.idleTelemetry(step: RenderFrameTally.stabilize, steps: steps, clip: 1, of: 1).frames?.framesDone, 0)
        tally.beginStep(RenderFrameTally.stabilize)
        XCTAssertEqual(tally.telemetry(step: RenderFrameTally.stabilize, steps: steps, frame: 290, totalFrames: 300, videoFrameRate: 30, clip: 1, of: 1)?.frames?.framesDone, 290)
        XCTAssertEqual(tally.endStep(), 300, "the step's own total is the grade's frame count")
        tally.beginStep(RenderFrameTally.grade)
        XCTAssertNotNil(tally.telemetry(step: RenderFrameTally.grade, steps: steps, frame: 30, totalFrames: 300, videoFrameRate: 30, clip: 1, of: 1))
        XCTAssertNil(tally.telemetry(step: RenderFrameTally.stabilize, steps: steps, frame: 300, totalFrames: 300, videoFrameRate: 30, clip: 1, of: 1), "dropped")
        let next = try XCTUnwrap(tally.telemetry(step: RenderFrameTally.grade, steps: steps, frame: 60, totalFrames: 300, videoFrameRate: 30, clip: 1, of: 1)?.frames)
        XCTAssertEqual(next.step, RenderFrameTally.grade)
        XCTAssertEqual(next.framesDone, 350, "290 stabilized + 60 graded; the late line added nothing")
        tally.endStep()
        XCTAssertNil(tally.telemetry(step: RenderFrameTally.grade, steps: steps, frame: 300, totalFrames: 300, videoFrameRate: 30, clip: 1, of: 1), "nothing counts between steps")
    }
    // MARK: Failed renders on the tile

    func testAFailedRenderLeavesARenderFailedMarkUntilQueuedAgain() async throws {
        try await withSandbox { root, _, workspace in
            let grading = try XCTUnwrap(workspace.grading)
            let items = try makeItems(in: root, log: 2, flat: 0)
            let keys = items.map { ClipGrading.fileKey($0.primary) }
            let marks = grading.trackRenderJob(keys: keys)
            marks.started()
            let clips = items.map { (key: ClipGrading.fileKey($0.primary), name: $0.primary.name) }
            let outcome = try marks.failures.watching(clips: clips, failures: { $0 }) {
                ["\(items[1].primary.name): Reading \(items[1].primary.name) failed: stalled."]
            }
            XCTAssertEqual(outcome.count, 1)
            marks.ended()
            XCTAssertNil(grading.renderState(for: OrganizeStack(items: [items[0]])), "the clip that rendered has no mark")
            XCTAssertEqual(
                grading.renderState(for: OrganizeStack(items: [items[1]])),
                .failed("Reading \(items[1].primary.name) failed: stalled.")
            )

            // Queued again: the failure gives way to Queued; a clean end clears it.
            let again = grading.trackRenderJob(keys: [keys[1]])
            XCTAssertEqual(grading.renderState(for: OrganizeStack(items: [items[1]])), .queued)
            again.ended()
            XCTAssertNil(grading.renderState(for: OrganizeStack(items: [items[1]])))
        }
    }

    func testAJobThatThrowsMarksEveryNamedClipFailed() async throws {
        try await withSandbox { root, _, workspace in
            let grading = try XCTUnwrap(workspace.grading)
            let items = try makeItems(in: root, log: 1, flat: 0)
            let key = ClipGrading.fileKey(items[0].primary)
            let marks = grading.trackRenderJob(keys: [key])
            XCTAssertThrowsError(try marks.failures.watching(clips: [(key: key, name: items[0].primary.name)], failures: { (_: Int) in [] }) {
                throw ToolkitError.commandFailed("No graded copy was made. \(items[0].primary.name): Reading it failed.")
            })
            marks.ended()
            XCTAssertEqual(grading.renderState(for: OrganizeStack(items: items)), .failed("Reading it failed."))
        }
    }

    func testAStoppedJobLeavesNoFailureMark() async throws {
        try await withSandbox { root, _, workspace in
            let grading = try XCTUnwrap(workspace.grading)
            let items = try makeItems(in: root, log: 1, flat: 0)
            let key = ClipGrading.fileKey(items[0].primary)
            let marks = grading.trackRenderJob(keys: [key])
            XCTAssertThrowsError(try marks.failures.watching(clips: [(key: key, name: items[0].primary.name)], failures: { (_: Int) in [] }) {
                throw CancellationError()
            })
            marks.ended()
            XCTAssertNil(grading.renderState(for: OrganizeStack(items: items)))
        }
    }
}
