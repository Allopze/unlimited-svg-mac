import AppKit
import CoreGraphics
import Foundation

struct VisualRaster {
    let width: Int
    let height: Int
    let rgba: [UInt8]

    static func source(_ prepared: Canvas.Prepared, viewport: CGRect, width: Int, height: Int) throws -> Self {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            try Task.checkCancellation()
            let y0 = Int(viewport.minY) + y * Int(viewport.height) / height
            let y1 = Int(viewport.minY) + (y + 1) * Int(viewport.height) / height
            for x in 0..<width {
                let x0 = Int(viewport.minX) + x * Int(viewport.width) / width
                let x1 = Int(viewport.minX) + (x + 1) * Int(viewport.width) / width
                var red = 0, green = 0, blue = 0
                for row in y0..<y1 {
                    for column in x0..<x1 {
                        let i = (row * Canvas.edge + column) * 3
                        red += Int(prepared.pixels[i])
                        green += Int(prepared.pixels[i + 1])
                        blue += Int(prepared.pixels[i + 2])
                    }
                }
                let area = (x1 - x0) * (y1 - y0)
                let i = (y * width + x) * 4
                pixels[i] = UInt8(red / area)
                pixels[i + 1] = UInt8(green / area)
                pixels[i + 2] = UInt8(blue / area)
            }
        }
        return Self(width: width, height: height, rgba: pixels)
    }

    static func render(_ document: SVGDocument, width: Int, height: Int) -> Self? {
        autoreleasepool {
            guard let source = SVGComposition.rasterSource(document, width: width, height: height),
                  let image = NSImage(data: Data(source.utf8)) else { return nil }
            var rect = CGRect(x: 0, y: 0, width: width, height: height)
            guard let frame = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                              | CGBitmapInfo.byteOrder32Big.rawValue),
                  let data = context.data else { return nil }
            context.setBlendMode(.copy)
            context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            return Self(width: width, height: height,
                        rgba: Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
                                                       count: width * height * 4)))
        }
    }

    func color(at pixel: Int) -> SIMD3<Double> {
        let i = pixel * 4
        let white = 255 - Double(rgba[i + 3])
        return SIMD3((Double(rgba[i]) + white) / 255, (Double(rgba[i + 1]) + white) / 255,
                     (Double(rgba[i + 2]) + white) / 255)
    }
}

struct VisualQuality {
    private static let tile = 16
    let width: Int
    let height: Int
    private let columns: Int
    private let rows: Int
    private let tiles: [Double]
    private let pixelErrors: [Double]
    let meanError: Double
    var similarity: Double { 1 - meanError }

    init(reference: VisualRaster, output: VisualRaster) throws {
        width = reference.width
        height = reference.height
        columns = (width + Self.tile - 1) / Self.tile
        rows = (height + Self.tile - 1) / Self.tile
        var tiles = [Double](repeating: 0, count: columns * rows)
        var pixels = [Double](repeating: 0, count: width * height)
        var error = 0.0
        for ty in 0..<rows {
            try Task.checkCancellation()
            for tx in 0..<columns {
                let xs = tx * Self.tile..<min(width, (tx + 1) * Self.tile)
                let ys = ty * Self.tile..<min(height, (ty + 1) * Self.tile)
                var sum = SIMD2<Double>.zero
                var squares = SIMD2<Double>.zero
                var cross = 0.0
                var localError = 0.0
                for y in ys {
                    for x in xs {
                        let i = y * width + x
                        let src = reference.color(at: i), svg = output.color(at: i)
                        let luma = SIMD2(Self.luma(src), Self.luma(svg))
                        sum += luma
                        squares += luma * luma
                        cross += luma.x * luma.y
                        let rgb = (abs(src.x - svg.x) + abs(src.y - svg.y) + abs(src.z - svg.z)) / 3
                        let right = x + 1 < width ? i + 1 : i
                        let down = y + 1 < height ? i + width : i
                        let dx = (Self.luma(reference.color(at: right)) - luma.x)
                            - (Self.luma(output.color(at: right)) - luma.y)
                        let dy = (Self.luma(reference.color(at: down)) - luma.x)
                            - (Self.luma(output.color(at: down)) - luma.y)
                        let pixel = 0.60 * rgb + 0.15 * min(1, (abs(dx) + abs(dy)) / 2)
                        pixels[i] = pixel
                        localError += pixel
                    }
                }
                let n = Double(xs.count * ys.count)
                let mean = sum / n
                let variance = squares / n - mean * mean
                let covariance = cross / n - mean.x * mean.y
                let luminance = (2 * mean.x * mean.y + 0.0001) / (mean.x * mean.x + mean.y * mean.y + 0.0001)
                let structure = (2 * covariance + 0.0009) / (variance.x + variance.y + 0.0009)
                let tileError = localError / n + 0.25 * (1 - min(1, max(0, luminance * structure)))
                tiles[ty * columns + tx] = tileError
                error += tileError * n
            }
        }
        self.tiles = tiles
        pixelErrors = pixels
        meanError = error / Double(width * height)
    }

    private static func luma(_ c: SIMD3<Double>) -> Double { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    func regions(in allowed: CGRect) -> [CGRect] {
        let cutoff = max(0.095, meanError * 1.18)
        var visited = [Bool](repeating: false, count: tiles.count)
        var regions: [(rect: CGRect, score: Double)] = []
        for start in tiles.indices where !visited[start] && tiles[start] >= cutoff {
            var pending = [start]
            visited[start] = true
            var bounds = CGRect.null
            var weight = 0.0
            while let index = pending.popLast() {
                let x = index % columns, y = index / columns
                let tile = CGRect(x: x * Self.tile, y: y * Self.tile, width: Self.tile, height: Self.tile)
                    .intersection(allowed)
                guard !tile.isNull, !tile.isEmpty else { continue }
                bounds = bounds.union(tile)
                weight += tiles[index]
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                    where nx >= 0 && nx < columns && ny >= 0 && ny < rows {
                    let neighbor = ny * columns + nx
                    if !visited[neighbor], tiles[neighbor] >= cutoff {
                        visited[neighbor] = true
                        pending.append(neighbor)
                    }
                }
            }
            guard !bounds.isNull else { continue }
            let expanded = bounds.insetBy(dx: -4, dy: -4).intersection(allowed)
            regions.append((expanded, weight))
        }
        var merged: [(rect: CGRect, score: Double)] = []
        for var region in regions {
            while let overlap = merged.firstIndex(where: { $0.rect.intersects(region.rect) }) {
                let previous = merged.remove(at: overlap)
                region = (region.rect.union(previous.rect), region.score + previous.score)
            }
            merged.append(region)
        }
        return merged.filter { $0.rect.width * $0.rect.height <= 0.30 * allowed.width * allowed.height }
            .sorted { $0.score > $1.score }.map(\.rect)
    }

    func improves(_ previous: Self, inside rect: CGRect, before: VisualRaster, after: VisualRaster) -> Bool {
        guard meanError <= previous.meanError - 0.001 else { return false }
        var localGain = 0.0, seamLoss = 0.0, outsideChange = 0.0
        var localCount = 0, seamCount = 0, outsideCount = 0
        let rim = rect.insetBy(dx: -2, dy: -2)
        let core = rect.insetBy(dx: 2, dy: 2)
        for y in 0..<height {
            for x in 0..<width {
                let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let i = y * width + x
                let gain = previous.pixelErrors[i] - pixelErrors[i]
                if rect.contains(p) { localGain += gain; localCount += 1 }
                if rim.contains(p), !core.contains(p) { seamLoss -= gain; seamCount += 1 }
                if !rim.contains(p) {
                    for c in 0..<4 {
                        outsideChange += Double(abs(Int(before.rgba[4 * i + c]) - Int(after.rgba[4 * i + c])))
                    }
                    outsideCount += 1
                }
            }
        }
        return localGain > 0.012 * Double(localCount)
            && seamLoss <= 0.018 * Double(seamCount)
            && outsideChange <= 0.003 * Double(outsideCount) * 4 * 255
    }
}
