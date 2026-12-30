import CoreGraphics
import Foundation
import ImageIO

/// The pixels of a piece that the app shows, which go over the block `index`.
struct Piece {
    let index: Int
    let width: Int
    let height: Int
    /// RGBA, with the alpha already in the colours, as Flutter hands them.
    let pixels: Data
}

/// Draws the blocks that Dart read, and nothing else, and makes a JPEG of them. Only in the plugin's queue. The canvas is
/// one, used again for each picture and never written anywhere.
final class Painter {
    // image_rules in contract/device_replay.json. iOS has no encoder for WebP
    private static let maxSide = 2400
    private static let maxBytes = 160 * 1024
    private static let quality = 0.10
    /// For a picture that does not fit.
    private static let lowQuality = 0.03
    /// For each block: the four sides, the colour, and whether its corners are round.
    private static let each = 6

    private var canvas: CGContext?
    private var last: Int?

    /// The file of the picture; `nil` when it is like the last one and `always` is false, or when it could not be made.
    func paint(width: Int, height: Int, blocks: [Int32], pieces: [Piece], always: Bool) -> Data? {
        let now = Painter.sum(width, height, blocks, pieces)
        if now == last, !always { return nil }
        guard let canvas = canvas(width, height) else { return nil }
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for number in 0..<blocks.count / Painter.each { draw(number, of: blocks, pieces, on: canvas) }
        guard let image = canvas.makeImage() else { return nil }
        for quality in [Painter.quality, Painter.lowQuality] {
            guard let file = Painter.jpeg(image, quality) else { return nil }
            if file.count <= Painter.maxBytes {
                last = now
                return file
            }
        }
        return nil
    }

    private static func sum(_ width: Int, _ height: Int, _ blocks: [Int32], _ pieces: [Piece]) -> Int {
        var hasher = Hasher()
        hasher.combine(width)
        hasher.combine(height)
        hasher.combine(blocks)
        for piece in pieces {
            hasher.combine(piece.index)
            // all of it: a Data only looks at its beginning
            piece.pixels.withUnsafeBytes { hasher.combine(bytes: $0) }
        }
        return hasher.finalize()
    }

    private func canvas(_ width: Int, _ height: Int) -> CGContext? {
        if let canvas, canvas.width == width, canvas.height == height { return canvas }
        guard (1...Painter.maxSide).contains(width), (1...Painter.maxSide).contains(height) else { return nil }
        canvas = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        return canvas
    }

    private func draw(_ number: Int, of blocks: [Int32], _ pieces: [Piece], on canvas: CGContext) {
        let at = number * Painter.each
        let left = Int(blocks[at])
        let top = Int(blocks[at + 1])
        let width = Int(blocks[at + 2]) - left
        let height = Int(blocks[at + 3]) - top
        guard width > 0, height > 0 else { return }
        // Core Graphics counts from the bottom
        let place = CGRect(x: left, y: canvas.height - top - height, width: width, height: height)
        let colour = UInt32(bitPattern: blocks[at + 4])
        let tone = { (shift: UInt32) in CGFloat(colour >> shift & 0xFF) / 255 }
        canvas.setFillColor(red: tone(16), green: tone(8), blue: tone(0), alpha: tone(24))
        if blocks[at + 5] == 1 {
            // never more than half of a side, which Core Graphics does not take
            let round = min(6, place.height / 4, place.width / 4)
            canvas.addPath(CGPath(roundedRect: place, cornerWidth: round, cornerHeight: round, transform: nil))
            canvas.fillPath()
        } else {
            canvas.fill(place)
        }
        for piece in pieces where piece.index == number {
            if let image = Painter.image(piece) { canvas.draw(image, in: place) }
        }
    }

    private static func image(_ piece: Piece) -> CGImage? {
        guard piece.width > 0, piece.height > 0, piece.pixels.count == piece.width * piece.height * 4,
            let provider = CGDataProvider(data: piece.pixels as CFData)
        else { return nil }
        return CGImage(
            width: piece.width, height: piece.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: piece.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func jpeg(_ image: CGImage, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }
}
