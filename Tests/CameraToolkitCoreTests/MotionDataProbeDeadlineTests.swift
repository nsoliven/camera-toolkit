import CameraToolkitCore
import Foundation
import XCTest

/// A stalled network share can block a read for minutes; the probe must
/// give up at its deadline instead of leaving a sheet spinning.
final class MotionDataProbeDeadlineTests: XCTestCase {
    func testAStalledReadGivesUpAtTheDeadlineAndKeepsTheOthers() {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let urls = ["fast-a.mp4", "stuck.mp4", "fast-b.mp4"].map { URL(fileURLWithPath: "/tmp/\($0)") }
        let started = Date()
        let answers = MotionDataProbe.probe(urls, timeout: 0.5) { url in
            if url.lastPathComponent == "stuck.mp4" {
                _ = release.wait(timeout: .now() + 30)
                return .present(.sony)
            }
            return .present(.dji)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(answers, [.present(.dji), .unknown(MotionDataProbe.notAnsweringReason), .present(.dji)])
        XCTAssertTrue(answers[1].isNotAnswering)
        XCTAssertFalse(answers[0].isNotAnswering)
    }

    func testAnswersKeepTheirOrderWhenEveryReadFinishes() {
        let urls = (0..<10).map { URL(fileURLWithPath: "/tmp/clip\($0).mp4") }
        let answers = MotionDataProbe.probe(urls, timeout: 10) { url in
            url.lastPathComponent.hasPrefix("clip3") ? .absent : .present(.gopro)
        }
        XCTAssertEqual(answers.count, 10)
        XCTAssertEqual(answers[3], .absent)
        XCTAssertEqual(answers.filter { $0 == .present(.gopro) }.count, 9)
    }

    func testNoClipsIsNoWait() {
        XCTAssertEqual(MotionDataProbe.probe([URL](), timeout: 10), [])
    }
}
