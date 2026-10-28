import XCTest
import CoreImage
@testable import SimpleRecCore

final class CameraRotationTests: XCTestCase {
    func testOldSettingsDecodeWithoutResettingOptions() throws {
        let legacy = Data(#"{"aspect":"landscape","quality":10,"cropX":0.2,"cropY":0.8,"zoom":1.5,"mirrorOutput":true,"includeAudio":false}"#.utf8)
        let options = try JSONDecoder().decode(RecordingOptions.self, from: legacy)
        XCTAssertEqual(options.rotation, .none)
        XCTAssertEqual(options.aspect, .landscape)
        XCTAssertEqual(options.quality, .detailed)
        XCTAssertEqual(options.cropX, 0.2)
        XCTAssertEqual(options.cropY, 0.8)
        XCTAssertEqual(options.zoom, 1.5)
        XCTAssertTrue(options.mirrorOutput)
        XCTAssertFalse(options.includeAudio)
    }

    func testVerticalMountUsesFull1080By1920Frame() {
        for rotation in [CameraRotation.clockwise90, .clockwise270] {
            var options = RecordingOptions()
            options.rotation = rotation
            let geometry = CropGeometry(source: CGSize(width: 1920, height: 1080), options: options)
            XCTAssertEqual(geometry.crop, CGRect(x: 0, y: 0, width: 1080, height: 1920))
            XCTAssertEqual(geometry.output, CGSize(width: 1080, height: 1920))
        }
    }

    func testRotatedCropsFitAndNeverUpscale() {
        for source in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920)] {
            for rotation in CameraRotation.allCases {
                for aspect in VideoAspect.allCases {
                    for zoom in [1.0, 1.5, 2.0] {
                        var options = RecordingOptions()
                        options.rotation = rotation; options.aspect = aspect; options.zoom = zoom
                        options.cropX = 0.1; options.cropY = 0.9
                        let geometry = CropGeometry(source: source, options: options)
                        XCTAssertTrue(CGRect(origin: .zero, size: rotation.orientedSize(source)).contains(geometry.crop))
                        XCTAssertLessThanOrEqual(geometry.output.width, geometry.crop.width)
                        XCTAssertLessThanOrEqual(geometry.output.height, geometry.crop.height)
                    }
                }
            }
        }
    }

    func testPixelsRotateClockwiseThenMirrorInFinalCoordinates() {
        let source = CGSize(width: 160, height: 90)
        // Bottom left, bottom right, top left, top right in the original camera image.
        let colors: [CIColor] = [.red, .green, .blue, .yellow]
        var image = CIImage.empty()
        for (index, color) in colors.enumerated() {
            let rect = CGRect(x: index % 2 * 80, y: index / 2 * 45, width: 80, height: 45)
            image = CIImage(color: color).cropped(to: rect).composited(over: image)
        }
        let expected: [CameraRotation: [Int]] = [.none: [0, 1, 2, 3], .clockwise90: [1, 3, 0, 2], .halfTurn: [3, 2, 1, 0], .clockwise270: [2, 0, 3, 1]]
        let context = CIContext()
        for rotation in CameraRotation.allCases {
            var options = RecordingOptions()
            options.rotation = rotation
            options.aspect = rotation.rawValue % 180 == 0 ? .landscape : .portrait
            let geometry = CropGeometry(source: source, options: options)
            for mirrored in [false, true] {
                let output = RecordingWriter.processedImage(image, geometry: geometry, mirrored: mirrored)
                for index in 0..<4 {
                    let x = geometry.output.width * (index % 2 == 0 ? 0.25 : 0.75)
                    let y = geometry.output.height * (index / 2 == 0 ? 0.25 : 0.75)
                    var pixel = [UInt8](repeating: 0, count: 4)
                    context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                    let color = colors[expected[rotation]![mirrored ? index ^ 1 : index]]
                    for (channel, value) in [color.red, color.green, color.blue].enumerated() {
                        XCTAssertEqual(Double(pixel[channel]), Double(value * 255), accuracy: 2, "rotation=\(rotation), mirror=\(mirrored), corner=\(index)")
                    }
                    XCTAssertEqual(pixel[3], 255)
                }
            }
        }
    }
}
