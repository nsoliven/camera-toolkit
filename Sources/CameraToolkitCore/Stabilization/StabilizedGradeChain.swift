import Foundation

/// Stabilize, then grade: one final `Edited/Rec709/<name>_709.mov`.
///
/// The clip is stabilized first, while it is still log (Gyroflow warps the
/// picture and leaves its values alone, written as 10-bit ProRes 422 HQ),
/// and the grade is drawn from that. The stabilized ProRes is an
/// intermediate: it is written into the graded folder's temporary folder
/// (same volume, skipped by Sync and the edit-tag scan), the graded copy
/// reads it, and it is deleted once the graded copy is in place — or on
/// Stop or failure. Only the graded copy was asked for, so only it is kept;
/// a stabilized-only copy is its own request (`Stabilizer.render`).
///
/// When the copy goes to a network share, the intermediate is written to
/// this Mac's own disk instead (`localIntermediateFolder`): at UHD it is
/// several times the size of the graded copy, and writing it over the
/// network and reading it back was the whole render's speed limit.
public enum StabilizedGradeChain {
    /// The local folder intermediates go to for copies on a network share.
    public static let localIntermediateFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("CameraToolkit-Stabilizer", isDirectory: true)
        .appendingPathComponent("Intermediates", isDirectory: true)

    /// Where the intermediate for a copy in `outputFolder` goes: `local`
    /// when the copy is on a network share and `local` has room for the
    /// intermediate plus `margin`; otherwise nil (beside the copy, as
    /// before). An unknown size or volume keeps the old place.
    public static func intermediateFolder(
        outputFolder: URL,
        intermediateBytes: Int64?,
        margin: Int64,
        local: URL = localIntermediateFolder,
        isLocalVolume: (URL) -> Bool? = { volumeIsLocal(near: $0) },
        availableBytes: (URL) -> Int64? = { GradedVideoExporter.availableBytes(near: $0) }
    ) -> URL? {
        guard isLocalVolume(outputFolder) == false,
              let need = intermediateBytes, need > 0,
              let free = availableBytes(local), free >= need + margin else { return nil }
        return local
    }

    /// Whether `url` (or its nearest existing folder) is on a local disk.
    public static func volumeIsLocal(near url: URL) -> Bool? {
        var folder = url
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
        }
        return (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal
    }

    public struct Prepared: Sendable {
        /// Reads its frames from the intermediate.
        public var request: GradedRenderRequest
        public var intermediate: URL
    }

    /// Makes the intermediate for `request` (which must carry
    /// `stabilization`) and returns the request pointed at it.
    public static func prepare(
        _ request: GradedRenderRequest,
        stabilizer: Stabilizer?,
        intermediateFolder: URL? = nil,
        rangeOf: (URL) -> VideoSignalRange? = { _ in nil },
        progress: @escaping @Sendable (Stabilizer.Progress) -> Void = { _ in },
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws -> Prepared {
        guard let stabilization = request.stabilization else {
            throw ToolkitError.commandFailed("Nothing to stabilize for \(request.source.lastPathComponent).")
        }
        guard let stabilizer else {
            throw Stabilizer.Failure.unavailable(StabilizerAvailability.notInstalled.problem ?? "Needs Gyroflow.")
        }
        let folder = intermediateFolder ?? request.outputFolder
        StabilizedRenderNaming.removeStalePartials(in: folder)
        let intermediate = try stabilizer.stabilize(
            source: request.source,
            settings: stabilization.settings,
            into: folder,
            codec: .proResHQ,
            comment: StabilizedRenderNaming.tag(sourceKey: request.sourceKey, settings: stabilization.settings),
            progress: progress,
            isCancelled: isCancelled
        )
        var chained = request
        chained.decodeSource = intermediate
        // The copy's tags keep the original's recipe; the picture is drawn
        // with the range the intermediate was written in.
        // Gyroflow writes video range; when the intermediate does not say,
        // that is what it is — never the original's (often full) range.
        chained.decodeRange = rangeOf(intermediate) ?? .video
        return Prepared(request: chained, intermediate: intermediate)
    }

    /// Deletes the intermediate (only a stabilizer partial, by name).
    public static func cleanUp(_ prepared: Prepared?) {
        if let prepared { Stabilizer.removePartial(prepared.intermediate) }
    }
}
