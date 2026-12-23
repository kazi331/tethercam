// SPDX-License-Identifier: MIT
import CoreVideo
import Foundation
import Metal
import XCTest
@testable import TetherCamCore

final class EnhancementTests: XCTestCase {

    func testDisabledByDefaultAndSettingsSurviveARoundTrip() throws {
        var s = EnhancementSettings()
        XCTAssertFalse(s.isEnabled)
        s.edit(\.exposure, 0.5)
        s.select(.studio)
        s.select(.custom)
        XCTAssertEqual(s.adjustments.exposure, 0.5, "custom values survive a preset switch")
        let back = try JSONDecoder().decode(EnhancementSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
    }

    func testProcessingSizeNeverUpscales() {
        XCTAssertTrue(ProcessingResolution.p720.size(forSource: 1920, 1080) == (1280, 720))
        XCTAssertTrue(ProcessingResolution.p1080.size(forSource: 1280, 720) == (1280, 720))
    }

    func testPacerHalves60To30AndLeaves30Alone() {
        var pacer = FramePacer()
        let fast = (0..<60).filter { pacer.accept(ptsUs: Int64($0) * 16_667, target: .fps30) }
        XCTAssertEqual(fast.count, 30)
        var other = FramePacer()
        let slow = (0..<30).filter { other.accept(ptsUs: Int64($0) * 33_333, target: .fps60) }
        XCTAssertEqual(slow.count, 30)
    }

    /// Compiles the real shader and runs it: grey must stay grey.
    func testGPURoundTripKeepsGreyAndGeometry() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no Metal device")
        for resolution in [ProcessingResolution.matchSource, .p720] {
            var s = EnhancementSettings()
            s.edit(\.saturation, 1.2)
            s.resolution = resolution
            let engine = try EnhancementEngine(settings: s)
            let input = makeGrey()
            let done = expectation(description: "delivered")
            var result: CVPixelBuffer?
            engine.process(input, capturePtsUs: 0) { result = $0; done.fulfill() }
            wait(for: [done], timeout: 5)
            let out = try XCTUnwrap(result)
            XCTAssertFalse(out === input)
            XCTAssertEqual(CVPixelBufferGetWidth(out), 1920)
            XCTAssertEqual(CVPixelBufferGetHeight(out), 1080)
            XCTAssertEqual(Double(sample(out, plane: 0)), 126, accuracy: 3)
            XCTAssertEqual(Double(sample(out, plane: 1)), 128, accuracy: 2)
            XCTAssertEqual(engine.snapshot().failedFrames, 0)
        }
    }

    func testNeutralSettingsPassTheSameBufferThrough() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no Metal device")
        var s = EnhancementSettings()
        s.edit(\.noiseReduction, .off)
        s.edit(\.highlights, 0)
        s.edit(\.contrast, 1)
        s.edit(\.saturation, 1)
        s.edit(\.sharpness, 0)
        let engine = try EnhancementEngine(settings: s)
        let input = makeGrey()
        var result: CVPixelBuffer?
        engine.process(input, capturePtsUs: 0) { result = $0 }
        XCTAssertTrue(result === input)
    }

    private func makeGrey() -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           attrs as CFDictionary, &pb), kCVReturnSuccess)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        for (plane, value) in [(0, Int32(126)), (1, Int32(128))] {
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!, value,
                   CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                       * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func sample(_ buffer: CVPixelBuffer, plane: Int) -> UInt8 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        return CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.load(as: UInt8.self)
    }
}
