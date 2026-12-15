import Foundation
import XCTest
@testable import CameraToolkitCore

/// Apply's "already on the NAS" answer lists only the NAS folders a verified
/// record points into: a file without one is never vouched for, so listing
/// its folder could not change the answer — and on a busy share each
/// listing can take seconds.
final class NASDirectApplyVouchingTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NASDirectApplyVouchingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A card file of `size` bytes, and its modification time as `vouches`
    /// reads it.
    private func cardFile(_ name: String, size: Int) throws -> (path: String, modifiedAt: Double) {
        let url = root.appendingPathComponent(name)
        try Data(repeating: 7, count: size).write(to: url)
        let entry = try XCTUnwrap(LayoutMigrationDisk.lstatEntry(url.path))
        return (url.path, entry.modifiedAt)
    }

    private func verified(_ mirrorPath: String, size: Int64, modifiedAt: Double) -> NASSyncRecord {
        NASSyncRecord(
            nasRoot: "/Volumes/nas_share", relativePath: mirrorPath, byteCount: size,
            sourceModifiedAt: modifiedAt, sha256: "abc", state: .verified,
            checkedAt: Date(timeIntervalSince1970: 1_000), verifiedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    func testOnlyFoldersAVerifiedRecordPointsIntoAreListed() throws {
        let synced = try cardFile("DSC00001.ARW", size: 10)
        let unsynced = try cardFile("DSC00002.ARW", size: 20)
        let candidates: [(sourcePath: String, mirrorPath: String, byteCount: Int64)] = [
            (synced.path, "Trip 2026/Sony/DSC00001.ARW", 10),
            (unsynced.path, "Beach Day/Sony/DSC00002.ARW", 20),
        ]
        let records = [
            NASSyncStore.pathKey("Trip 2026/Sony/DSC00001.ARW"): verified("Trip 2026/Sony/DSC00001.ARW", size: 10, modifiedAt: synced.modifiedAt),
        ]
        var listedFolders: [String] = []
        let list: (String) throws -> [DirectoryListingEntry] = { folder in
            listedFolders.append(folder)
            return [
                DirectoryListingEntry(name: "DSC00001.ARW", kind: .file, size: 10, modifiedAt: 0, fileID: 1),
                DirectoryListingEntry(name: "DSC00002.ARW", kind: .file, size: 20, modifiedAt: 0, fileID: 2),
            ]
        }

        let vouched = NASDirectApply.vouchedSources(candidates, records: records, nasRoot: "/Volumes/nas_share", nasUsable: true, list: list)

        XCTAssertEqual(listedFolders, ["/Volumes/nas_share/Trip 2026/Sony"], "the folder with no record is not listed")
        XCTAssertEqual(vouched, [EventStorageLocations.pathKey(synced.path)])
        // The same answer as listing every candidate's folder.
        let everyFolder = NASDirectApply.presentOnNAS(candidates.map { ($0.mirrorPath, $0.byteCount) }, nasRoot: "/Volumes/nas_share", list: list)
        XCTAssertEqual(vouched, NASDirectApply.vouchedSources(candidates, records: records, presentOnNAS: everyFolder))
    }

    func testACopyGoneFromTheNASIsNotVouchedForByItsRecord() throws {
        let synced = try cardFile("DSC00001.ARW", size: 10)
        let candidates: [(sourcePath: String, mirrorPath: String, byteCount: Int64)] = [(synced.path, "Trip 2026/Sony/DSC00001.ARW", 10)]
        let records = [
            NASSyncStore.pathKey("Trip 2026/Sony/DSC00001.ARW"): verified("Trip 2026/Sony/DSC00001.ARW", size: 10, modifiedAt: synced.modifiedAt),
        ]
        let empty = NASDirectApply.vouchedSources(candidates, records: records, nasRoot: "/Volumes/nas_share", nasUsable: true, list: { _ in [] })
        XCTAssertEqual(empty, [])
        let unlistable = NASDirectApply.vouchedSources(candidates, records: records, nasRoot: "/Volumes/nas_share", nasUsable: true, list: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertEqual(unlistable, [], "a folder that cannot be listed vouches for nothing")
    }

    func testWithTheNASAwayTheRecordAloneIsTheAnswerAndNothingIsListed() throws {
        let synced = try cardFile("DSC00001.ARW", size: 10)
        let candidates: [(sourcePath: String, mirrorPath: String, byteCount: Int64)] = [(synced.path, "Trip 2026/Sony/DSC00001.ARW", 10)]
        let records = [
            NASSyncStore.pathKey("Trip 2026/Sony/DSC00001.ARW"): verified("Trip 2026/Sony/DSC00001.ARW", size: 10, modifiedAt: synced.modifiedAt),
        ]
        var listed = 0
        let vouched = NASDirectApply.vouchedSources(candidates, records: records, nasRoot: "/Volumes/nas_share", nasUsable: false, list: { _ in
            listed += 1
            return []
        })
        XCTAssertEqual(vouched, [EventStorageLocations.pathKey(synced.path)])
        XCTAssertEqual(listed, 0)
    }

    func testNoRecordsMeansNoListing() throws {
        let card = try cardFile("DSC00003.ARW", size: 30)
        var listed = 0
        let vouched = NASDirectApply.vouchedSources(
            [(card.path, "Trip 2026/Sony/DSC00003.ARW", 30)], records: [:], nasRoot: "/Volumes/nas_share", nasUsable: true,
            list: { _ in
                listed += 1
                return []
            }
        )
        XCTAssertEqual(vouched, [])
        XCTAssertEqual(listed, 0)
    }
}
