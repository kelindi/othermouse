import AppKit
import Testing
import TCUProtocol
@testable import TCUActions

struct WindowInkTests {
    let geometry = InkGeometry(frame: CGRect(x: -800, y: -300, width: 500, height: 200), scale: 2)

    func validate(_ marks: String, ms: Int = 5000) throws {
        let data = Data("{\"app\":\"Demo\",\"durationMs\":\(ms),\"marks\":[\(marks)]}".utf8)
        try geometry.validate(JSONDecoder().decode(TCUAnnotationRequest.self, from: data))
    }

    @Test func handlesSecondaryDisplayAndRetina() throws {
        #expect(geometry.panelFrame(mainHeight: 900) == CGRect(x: -800, y: 1000, width: 500, height: 200))
        try validate(#"{"kind":"underline","x":0,"y":0,"x2":1000,"y2":400}"#)
        try validate(#"{"kind":"arrow","x":55,"y":20,"x2":0,"y2":20}"#)
        try validate(#"{"kind":"label","x":5,"y":5,"x2":80,"y2":40,"text":"Next"}"#)
        try validate("")
    }

    @Test func refusesBadFramesAndLabels() {
        for mark in [
            #"{"kind":"box","x":0,"y":0,"x2":1001,"y2":99}"#,
            #"{"kind":"ellipse","x":0,"y":0,"x2":0,"y2":99}"#,
            #"{"kind":"arrow","x":0,"y":0,"x2":0,"y2":0}"#,
            #"{"kind":"label","x":0,"y":0,"x2":70,"y2":20}"#,
            #"{"kind":"label","x":0,"y":0,"x2":70,"y2":20,"text":"a\nb"}"#,
        ] {
            #expect(throws: ServiceError.self) { try validate(mark) }
        }
        #expect(throws: ServiceError.self) { try validate("", ms: 15001) }
    }

    @Test @MainActor func rendersScreenshotCoordinatesOffscreen() throws {
        let marks = try JSONDecoder().decode([TCUAnnotationRequest.Mark].self, from: Data("""
        [
          {"kind":"box","x":40,"y":40,"x2":220,"y2":160},
          {"kind":"ellipse","x":270,"y":40,"x2":450,"y2":160,"color":"green"},
          {"kind":"arrow","x":620,"y":100,"x2":480,"y2":100,"color":"orange"},
          {"kind":"label","x":650,"y":80,"x2":975,"y2":145,"text":"Choose this option"},
          {"kind":"underline","x":650,"y":80,"x2":925,"y2":135,"color":"red"}
        ]
        """.utf8))
        let width = 1000, height = 400
        let bitmap = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: geometry.scale, y: -geometry.scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        InkRenderer.draw(marks, scale: geometry.scale)
        bitmap.flush()

        // Probe interiors of strokes, avoiding antialiased edges and font-specific glyphs.
        let bytes = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }
        #expect(alpha(40, 90) > 200 && alpha(100, 90) == 0)
        #expect(alpha(360, 40) > 200 && alpha(360, 90) == 0 && alpha(275, 45) == 0)
        #expect(alpha(540, 100) > 200 && alpha(496, 109) > 200 && alpha(605, 109) == 0)
        #expect(alpha(730, 135) > 200 && alpha(730, 150) == 0)
        #expect((80..<120).contains { alpha(690, $0) > 200 })
        #expect(alpha(40, 310) == 0)

        if let path = ProcessInfo.processInfo.environment["TCU_INK_PREVIEW"] {
            let image = NSBitmapImageRep(cgImage: try #require(bitmap.makeImage()))
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
