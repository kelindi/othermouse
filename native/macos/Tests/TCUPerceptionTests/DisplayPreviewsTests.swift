import CoreGraphics
import Foundation
import ImageIO
import Testing
import TCUProtocol
@testable import TCUPerception

@Test func displayPreviewCropsTopLeftAndScalesDown() throws {
    let space = CGColorSpaceCreateDeviceRGB()
    let bitmap = CGImageAlphaInfo.noneSkipLast.rawValue
    let context = try #require(CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8,
        bytesPerRow: 0, space: space, bitmapInfo: bitmap))
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 400)
    context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    context.fill(bounds)
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 200, width: 400, height: 200))
    let image = try #require(context.makeImage())
    let bytes = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
    let frame = LiveFrame(windowID: 1, revision: "a", fingerprint: "b", options: [],
                          image: (bytes as Data).base64EncodedString(), bounds: bounds)
    let screens = try [0, 1].map { n in
        try #require(LiveDisplay(id: UInt32(n), window: bounds,
            display: CGRect(x: n * 400, y: n * 200, width: 400, height: 200), scale: Double(n+1)))
    }
    let previews = try frame.previews(for: screens)
    #expect(previews.count == 2)
    for preview in previews {
        let jpeg = try #require(Data(base64Encoded: preview.jpeg))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let crop = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(crop.width == 384 && crop.height == 192)
        let probe = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: space, bitmapInfo: bitmap))
        probe.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixels = try #require(probe.data).assumingMemoryBound(to: UInt8.self)
        #expect(preview.display.id == 0 ? pixels[0] > 220 : pixels[2] > 220)
    }
    #expect(throws: (any Error).self) { try frame.previews(for: []) }
    #expect(throws: (any Error).self) { try frame.previews(for: Array(repeating: screens[0], count: 9)) }
}
