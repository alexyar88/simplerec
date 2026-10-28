import XCTest
@testable import SimpleRecCore

final class RecordingOptionsTests: XCTestCase {
    func testCropStaysInsideSourceAndDoesNotUpscale() {
        for aspect in VideoAspect.allCases {
            for zoom in [1.0, 1.5, 2.0] {
                for x in [0.0, 0.5, 1.0] {
                    var options = RecordingOptions()
                    options.aspect = aspect; options.zoom = zoom; options.cropX = x; options.cropY = 1 - x
                    let source = CGSize(width: 1920, height: 1080)
                    let geometry = CropGeometry(source: source, options: options)
                    XCTAssertTrue(CGRect(origin: .zero, size: source).contains(geometry.crop))
                    XCTAssertLessThanOrEqual(geometry.output.width, geometry.crop.width)
                    XCTAssertLessThanOrEqual(geometry.output.height, geometry.crop.height)
                    XCTAssertEqual(geometry.output.width / geometry.output.height, aspect.ratio, accuracy: 0.000001)
                    XCTAssertEqual(Int(geometry.output.width) % 2, 0)
                    XCTAssertEqual(Int(geometry.output.height) % 2, 0)
                }
            }
        }
    }
    func testNoForcedPortraitUpscaling() {
        let geometry = CropGeometry(source: CGSize(width: 1920, height: 1080), options: RecordingOptions())
        XCTAssertLessThan(geometry.output.width, 1080)
        XCTAssertLessThanOrEqual(geometry.output.height, 1080)
    }
    func testSizeEstimateIncludesAudio() {
        XCTAssertEqual(VideoQuality.compact.estimatedBytes(minutes: 30), 928_800_000)
        XCTAssertEqual(VideoQuality.balanced.estimatedBytes(minutes: 40), 1_838_400_000)
        XCTAssertEqual(VideoQuality.compact.estimatedBytes(minutes: -1), 0)
    }
}
