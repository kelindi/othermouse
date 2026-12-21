import CoreGraphics
import Foundation
import ImageIO
import TCUProtocol
import UniformTypeIdentifiers

extension LiveFrame {
    /// Crop the authorized window sample only. Never request a display screenshot.
    public func previews(for displays: [LiveDisplay]) throws -> [LivePreview] {
        let unavailable = ServiceError(.accessibilityError, "Window previews unavailable. Observe the window again.")
        guard let image, let data = Data(base64Encoded: image),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let bounds, !bounds.isEmpty, (1...8).contains(displays.count),
              abs(CGFloat(frame.width) - bounds.width * CGFloat(frame.height) / bounds.height)
                <= max(2, 2 * bounds.width / bounds.height) else { throw unavailable }
        return try displays.map { display in
            let rect = CGRect(x: display.x * Double(frame.width), y: display.y * Double(frame.height),
                              width: display.width * Double(frame.width), height: display.height * Double(frame.height))
            guard let piece = frame.cropping(to: rect.integral) else { throw unavailable }
            let shrink = min(1, 384 / Double(max(piece.width, piece.height)))
            let width = max(1, Int(Double(piece.width) * shrink))
            let height = max(1, Int(Double(piece.height) * shrink))
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw unavailable }
            ctx.interpolationQuality = .high
            ctx.draw(piece, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = NSMutableData()
            guard let thumbnail = ctx.makeImage(),
                  let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw unavailable }
            CGImageDestinationAddImage(dest, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw unavailable }
            return LivePreview(display: display, jpeg: (bytes as Data).base64EncodedString())
        }
    }
}
