#if os(iOS)
import CoreGraphics
import Foundation
import ImageIO

/// The pixels of a piece the app shows.
struct Pixels: @unchecked Sendable {
    let image: CGImage

    init(_ image: CGImage) {
        self.image = image
    }

    var shown: Shown {
        Shown(image: self) {
            var hasher = Hasher()
            if let data = image.dataProvider?.data { (data as Data).withUnsafeBytes { hasher.combine(bytes: $0) } }
            return hasher.finalize()
        }
    }
}

/// Draws the blocks and nothing else, and makes a JPEG of them. Only in the recording's queue. The canvas is one, used again
/// for each picture and never written anywhere.
final class Press: @unchecked Sendable {
    private var canvas: CGContext?

    func print(_ drawing: Drawing, _ shown: [Int: Shown], _ quality: Double) -> Data? {
        guard let canvas = canvas(drawing.width, drawing.height) else { return nil }
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: drawing.width, height: drawing.height))
        for piece in drawing.pieces { draw(piece, on: canvas, shown) }
        return canvas.makeImage().flatMap { jpeg($0, quality) }
    }

    private func canvas(_ width: Int, _ height: Int) -> CGContext? {
        if let canvas, canvas.width == width, canvas.height == height { return canvas }
        canvas = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        return canvas
    }

    private func draw(_ piece: Drawing.Piece, on canvas: CGContext, _ shown: [Int: Shown]) {
        // Core Graphics counts from the bottom
        let place = CGRect(x: piece.left, y: Double(canvas.height) - piece.top - piece.height, width: piece.width, height: piece.height)
        let tone = { (shift: UInt32) in CGFloat(piece.colour >> shift & 0xFF) / 255 }
        canvas.setFillColor(red: tone(16), green: tone(8), blue: tone(0), alpha: tone(24))
        if piece.round > 0 {
            canvas.addPath(CGPath(roundedRect: place, cornerWidth: piece.round, cornerHeight: piece.round, transform: nil))
            canvas.fillPath()
        } else {
            canvas.fill(place)
        }
        if let number = piece.shown, let pixels = shown[number]?.image as? Pixels { canvas.draw(pixels.image, in: place) }
    }

    private func jpeg(_ image: CGImage, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }
}
#endif
