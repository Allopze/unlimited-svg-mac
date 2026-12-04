import CoreGraphics
import Foundation
import ImageIO

enum Canvas {
    static let edge = ModelConfiguration.canvas
    private static let coefficientBits = 22

    static func pixels(
        from data: Data,
        alphaBackground: (r: UInt8, g: UInt8, b: UInt8) = (255, 255, 255)
    ) throws -> [UInt8] {
        try prepare(data, alphaBackground: alphaBackground).pixels
    }

    static func contentRect(width: Int, height: Int) -> CGRect {
        let scale = Double(edge) / Double(max(width, height))
        let w = max(1, Int((Double(width) * scale).rounded(.toNearestOrEven)))
        let h = max(1, Int((Double(height) * scale).rounded(.toNearestOrEven)))
        let x = Int((Double(edge - w) / 2).rounded(.toNearestOrEven))
        let y = Int((Double(edge - h) / 2).rounded(.toNearestOrEven))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    struct Prepared {
        let pixels: [UInt8]
        let content: CGRect

        func crop(_ square: CGRect) throws -> [UInt8] {
            let side = Int(square.width)
            precondition(side > 0 && square.width == square.height
                         && CGRect(x: 0, y: 0, width: edge, height: edge).contains(square))
            var rgb: [UInt8] = []
            rgb.reserveCapacity(side * side * 3)
            for y in Int(square.minY)..<Int(square.maxY) {
                try Task.checkCancellation()
                let start = (y * edge + Int(square.minX)) * 3
                rgb.append(contentsOf: pixels[start..<(start + side * 3)])
            }
            return try resize(rgb, width: side, height: side, toWidth: edge, toHeight: edge)
        }
    }

    static func prepare(
        _ data: Data,
        alphaBackground: (r: UInt8, g: UInt8, b: UInt8) = (255, 255, 255)
    ) throws -> Prepared {
        guard data.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == width, image.height == height else {
            throw InferenceError.invalidImage
        }
        let raster = try decode(image, alphaBackground: alphaBackground)
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let swapAxes = (5...8).contains(orientation)
        let w = swapAxes ? height : width
        let h = swapAxes ? width : height
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        try raster.bytes.withUnsafeBytes { buffer in
            let source = buffer.bindMemory(to: UInt8.self)
            for y in 0..<h {
                try Task.checkCancellation()
                for x in 0..<w {
                    let (sx, sy): (Int, Int) = switch orientation {
                    case 2: (width - 1 - x, y)
                    case 3: (width - 1 - x, height - 1 - y)
                    case 4: (x, height - 1 - y)
                    case 5: (y, x)
                    case 6: (y, height - 1 - x)
                    case 7: (width - 1 - y, height - 1 - x)
                    case 8: (width - 1 - y, x)
                    default: (x, y)
                    }
                    let a = sy * raster.rowBytes + sx * raster.stride
                    let b = (y * w + x) * 3
                    if raster.straightAlpha {
                        let alpha = Int(source[a + 3])
                        let inv = 255 - alpha
                        let bgR = Int(alphaBackground.r) * inv
                        let bgG = Int(alphaBackground.g) * inv
                        let bgB = Int(alphaBackground.b) * inv
                        rgb[b] = UInt8((Int(source[a]) * alpha + bgR + 127) / 255)
                        rgb[b + 1] = UInt8((Int(source[a + 1]) * alpha + bgG + 127) / 255)
                        rgb[b + 2] = UInt8((Int(source[a + 2]) * alpha + bgB + 127) / 255)
                    } else {
                        rgb[b] = source[a]
                        rgb[b + 1] = source[a + 1]
                        rgb[b + 2] = source[a + 2]
                    }
                }
            }
        }
        let frame = contentRect(width: w, height: h)
        let dw = Int(frame.width), dh = Int(frame.height)
        let fitted = try resize(rgb, width: w, height: h, toWidth: dw, toHeight: dh)
        if dw == edge && dh == edge { return Prepared(pixels: fitted, content: frame) }
        let x = Int(frame.minX), y = Int(frame.minY)
        var canvas = [UInt8](repeating: 127, count: edge * edge * 3)
        for row in 0..<dh {
            let start = ((row + y) * edge + x) * 3
            let fittedStart = row * dw * 3
            canvas.replaceSubrange(start..<(start + dw * 3), with: fitted[fittedStart..<(fittedStart + dw * 3)])
        }
        return Prepared(pixels: canvas, content: frame)
    }

    struct Raster {
        let bytes: Data
        let rowBytes: Int
        let stride: Int
        let straightAlpha: Bool
    }

    static func decode(
        _ image: CGImage,
        alphaBackground: (r: UInt8, g: UInt8, b: UInt8) = (255, 255, 255)
    ) throws -> Raster {
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let rgb24 = image.bitsPerPixel == 24 && image.alphaInfo == .none
        let rgb32 = image.bitsPerPixel == 32 && (image.alphaInfo == .last || image.alphaInfo == .noneSkipLast)
        if image.bitsPerComponent == 8, image.colorSpace?.model == .rgb, rgb24 || rgb32,
           order == .byteOrderDefault || order == .byteOrder32Big,
           let bytes = image.dataProvider?.data as Data?,
           bytes.count >= image.height * image.bytesPerRow {
            return Raster(bytes: bytes, rowBytes: image.bytesPerRow, stride: image.bitsPerPixel / 8,
                          straightAlpha: image.alphaInfo == .last)
        }

        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let width = image.width, height = image.height
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else {
            throw InferenceError.insufficientMemory
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(
            red: CGFloat(alphaBackground.r) / 255,
            green: CGFloat(alphaBackground.g) / 255,
            blue: CGFloat(alphaBackground.b) / 255,
            alpha: 1
        )
        ctx.fill(rect)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: rect)
        return Raster(bytes: Data(bytes: data, count: height * ctx.bytesPerRow), rowBytes: ctx.bytesPerRow,
                      stride: 4, straightAlpha: false)
    }

    private static func cubic(_ x: Double) -> Double {
        let x = abs(x)
        if x < 1 { return ((1.5 * x - 2.5) * x) * x + 1 }
        if x < 2 { return ((-0.5 * x + 2.5) * x - 4) * x + 2 }
        return 0
    }

    private struct Contributions {
        let start: Int
        let weights: [Int]
    }

    private static func contributions(from input: Int, to output: Int) -> [Contributions] {
        let scale = Double(input) / Double(output)
        let filter = max(scale, 1)
        let support = 2 * filter
        return (0..<output).map { j in
            let center = (Double(j) + 0.5) * scale
            let start = max(0, Int(center - support + 0.5))
            let end = min(input, Int(center + support + 0.5))
            let weights = (start..<end).map { cubic((Double($0) - center + 0.5) * (1 / filter)) }
            let total = weights.reduce(0, +)
            let fixed = weights.map { Int(($0 / total * Double(1 << coefficientBits)).rounded()) }
            return Contributions(start: start, weights: fixed)
        }
    }

    private static func resize(_ input: [UInt8], width: Int, height: Int, toWidth: Int, toHeight: Int) throws -> [UInt8] {
        let rounding = 1 << (coefficientBits - 1)
        var horizontal = input
        if width != toWidth {
            let kernels = contributions(from: width, to: toWidth)
            horizontal = [UInt8](repeating: 0, count: height * toWidth * 3)
            for y in 0..<height {
                try Task.checkCancellation()
                for (x, kernel) in kernels.enumerated() {
                    let base = (y * width + kernel.start) * 3
                    let out = (y * toWidth + x) * 3
                    for c in 0..<3 {
                        var total = rounding
                        for (i, weight) in kernel.weights.enumerated() {
                            total += Int(input[base + i * 3 + c]) * weight
                        }
                        horizontal[out + c] = UInt8(clamping: total >> coefficientBits)
                    }
                }
            }
        }
        if height == toHeight { return horizontal }
        let kernels = contributions(from: height, to: toHeight)
        let row = toWidth * 3
        var output = [UInt8](repeating: 0, count: toHeight * row)
        for (y, kernel) in kernels.enumerated() {
            try Task.checkCancellation()
            for x in 0..<row {
                var total = rounding
                for (i, weight) in kernel.weights.enumerated() {
                    total += Int(horizontal[(kernel.start + i) * row + x]) * weight
                }
                output[y * row + x] = UInt8(clamping: total >> coefficientBits)
            }
        }
        return output
    }
}
