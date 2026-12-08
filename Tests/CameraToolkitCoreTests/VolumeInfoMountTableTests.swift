@testable import CameraToolkitCore
import Foundation
import XCTest

/// The mounted-volume list comes from the kernel's mount table and agrees
/// with what FileManager reports, without touching any mounted filesystem.
final class VolumeInfoMountTableTests: XCTestCase {
    func testTheMountTableListsTheRootAndEveryFileManagerVolume() {
        let mounted = VolumeInfo.mountedVolumePaths()
        XCTAssertTrue(mounted.contains("/"), "\(mounted)")
        let fromFileManager = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [])
            .map(\.path)
            .filter { $0.hasPrefix("/Volumes/") }
        for path in fromFileManager {
            XCTAssertTrue(mounted.contains(path), "\(path) is missing from \(mounted)")
        }
    }

    func testAPathOnAnUnmountedVolumeIsNotAvailable() {
        let away = URL(fileURLWithPath: "/Volumes/NoSuchDrive-\(UUID().uuidString)/Events", isDirectory: true)
        XCTAssertFalse(VolumeInfo.isAvailable(away))
        XCTAssertTrue(VolumeInfo.isAvailable(URL(fileURLWithPath: NSTemporaryDirectory())))
    }
}
