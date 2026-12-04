import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public enum ImagePreprocessError: Error, Equatable, Sendable {
    case invalidImage
    case cropFailed
    case backgroundRemovalUnavailable
    case noForegroundDetected
    case encodeFailed
}

public enum PreprocessBackground: Equatable, Hashable, Sendable {
    case auto
    case white
    case black
    case custom(r: UInt8, g: UInt8, b: UInt8)
}

public struct ImagePreprocessOptions: Equatable, Sendable {
    public var normalizedCrop: CGRect?
    public var quarterTurns: Int
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    public var removeBackgroundWithVision: Bool
    public var background: PreprocessBackground

    public var isIdentity: Bool {
        normalizedCrop == nil
            && (quarterTurns % 4) == 0
            && !flipHorizontal
            && !flipVertical
            && !removeBackgroundWithVision
            && background == .auto
    }

    public init(
        normalizedCrop: CGRect? = nil,
        quarterTurns: Int = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        removeBackgroundWithVision: Bool = false,
        background: PreprocessBackground = .auto
    ) {
        self.normalizedCrop = normalizedCrop
        self.quarterTurns = quarterTurns
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.removeBackgroundWithVision = removeBackgroundWithVision
        self.background = background
    }
}

public struct PreprocessedImage: @unchecked Sendable {
    public let pngData: Data
    public let preview: CGImage
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let resolvedAlphaBackground: (r: UInt8, g: UInt8, b: UInt8)
    public let hasTransparency: Bool

    public init(
        pngData: Data,
        preview: CGImage,
        pixelWidth: Int,
        pixelHeight: Int,
        resolvedAlphaBackground: (r: UInt8, g: UInt8, b: UInt8),
        hasTransparency: Bool
    ) {
        self.pngData = pngData
        self.preview = preview
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.resolvedAlphaBackground = resolvedAlphaBackground
        self.hasTransparency = hasTransparency
    }
}

public enum ImagePreprocessor {
    private static let maxInputBytes = 32 * 1024 * 1024
    private static let maxPixelCount = 64_000_000

    public static func process(
        _ imageData: Data,
        options: ImagePreprocessOptions = ImagePreprocessOptions()
    ) throws -> PreprocessedImage {
        try Task.checkCancellation()
        var image = try decodeAndOrient(imageData)

        if let normalizedCrop = options.normalizedCrop {
            try Task.checkCancellation()
            image = try applyCrop(image, normalizedCrop: normalizedCrop)
        }

        try Task.checkCancellation()
        image = try applyTransform(
            image,
            quarterTurns: options.quarterTurns,
            flipHorizontal: options.flipHorizontal,
            flipVertical: options.flipVertical
        )

        if options.removeBackgroundWithVision {
            try Task.checkCancellation()
            image = try removeBackground(image)
        }

        try Task.checkCancellation()
        let analysis = try inspectAndNormalize(image, background: options.background)
        let pngData = try encodePNG(analysis.image)

        return PreprocessedImage(
            pngData: pngData,
            preview: analysis.image,
            pixelWidth: analysis.image.width,
            pixelHeight: analysis.image.height,
            resolvedAlphaBackground: analysis.resolvedBackground,
            hasTransparency: analysis.hasTransparency
        )
    }

    private static func srgbColorSpace() throws -> CGColorSpace {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() as CGColorSpace? else {
            throw ImagePreprocessError.invalidImage
        }
        return space
    }

    private static func makeSRGBContext(width: Int, height: Int) throws -> (CGContext, UnsafeMutablePointer<UInt8>) {
        let space = try srgbColorSpace()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: space,
                  bitmapInfo: bitmapInfo
              ),
              let pointer = context.data else {
            throw ImagePreprocessError.invalidImage
        }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        return (context, pointer.assumingMemoryBound(to: UInt8.self))
    }

    private static func decodeAndOrient(_ imageData: Data) throws -> CGImage {
        guard !imageData.isEmpty,
              imageData.count <= maxInputBytes,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let rawImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImagePreprocessError.invalidImage
        }

        let width = rawImage.width
        let height = rawImage.height
        guard width > 0, height > 0, width <= maxPixelCount / height else {
            throw ImagePreprocessError.invalidImage
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapAxes = (5...8).contains(orientation)
        let outWidth = swapAxes ? height : width
        let outHeight = swapAxes ? width : height

        let w = CGFloat(width)
        let h = CGFloat(height)
        let transform: CGAffineTransform = switch orientation {
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: .identity
        }

        let (context, _) = try makeSRGBContext(width: outWidth, height: outHeight)
        if !transform.isIdentity {
            context.concatenate(transform)
        }
        context.draw(rawImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let upright = context.makeImage() else {
            throw ImagePreprocessError.invalidImage
        }
        return upright
    }

    private static func applyCrop(_ image: CGImage, normalizedCrop: CGRect) throws -> CGImage {
        guard normalizedCrop.minX.isFinite,
              normalizedCrop.minY.isFinite,
              normalizedCrop.width.isFinite,
              normalizedCrop.height.isFinite,
              normalizedCrop.width > 0,
              normalizedCrop.height > 0 else {
            throw ImagePreprocessError.cropFailed
        }

        let minX = max(0, min(1, normalizedCrop.minX))
        let minY = max(0, min(1, normalizedCrop.minY))
        let maxX = max(0, min(1, normalizedCrop.maxX))
        let maxY = max(0, min(1, normalizedCrop.maxY))
        guard maxX > minX, maxY > minY else {
            throw ImagePreprocessError.cropFailed
        }

        let width = image.width
        let height = image.height
        let x0 = max(0, min(width - 1, Int((minX * CGFloat(width)).rounded(.toNearestOrEven))))
        let y0 = max(0, min(height - 1, Int((minY * CGFloat(height)).rounded(.toNearestOrEven))))
        let x1 = max(0, min(width, Int((maxX * CGFloat(width)).rounded(.toNearestOrEven))))
        let y1 = max(0, min(height, Int((maxY * CGFloat(height)).rounded(.toNearestOrEven))))
        let cropWidth = x1 - x0
        let cropHeight = y1 - y0
        guard cropWidth >= 2, cropHeight >= 2 else {
            throw ImagePreprocessError.cropFailed
        }

        let cropRect = CGRect(x: x0, y: y0, width: cropWidth, height: cropHeight)
        guard let cropped = image.cropping(to: cropRect) else {
            throw ImagePreprocessError.cropFailed
        }
        return cropped
    }

    private static func applyTransform(
        _ image: CGImage,
        quarterTurns: Int,
        flipHorizontal: Bool,
        flipVertical: Bool
    ) throws -> CGImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        if turns == 0 && !flipHorizontal && !flipVertical {
            return image
        }

        let width = image.width
        let height = image.height
        let outWidth = (turns % 2 == 1) ? height : width
        let outHeight = (turns % 2 == 1) ? width : height

        let w = CGFloat(width)
        let h = CGFloat(height)
        let ow = CGFloat(outWidth)
        let oh = CGFloat(outHeight)

        var transform: CGAffineTransform = switch turns {
        case 1: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 3: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: .identity
        }

        if flipHorizontal {
            transform = transform.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: ow, ty: 0))
        }
        if flipVertical {
            transform = transform.concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: oh))
        }

        let (context, _) = try makeSRGBContext(width: outWidth, height: outHeight)
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let transformed = context.makeImage() else {
            throw ImagePreprocessError.invalidImage
        }
        return transformed
    }

    private static func removeBackground(_ image: CGImage) throws -> CGImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw ImagePreprocessError.backgroundRemovalUnavailable
        }

        guard let results = request.results,
              !results.isEmpty,
              let observation = results.first,
              !observation.allInstances.isEmpty else {
            throw ImagePreprocessError.noForegroundDetected
        }

        let maskBuffer: CVPixelBuffer
        do {
            maskBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )
        } catch {
            throw ImagePreprocessError.backgroundRemovalUnavailable
        }

        let inputCI = CIImage(cgImage: image)
        let maskCI = CIImage(cvPixelBuffer: maskBuffer)
        let blend = CIFilter.blendWithMask()
        blend.inputImage = inputCI
        blend.backgroundImage = CIImage.empty()
        blend.maskImage = maskCI

        guard let outputCI = blend.outputImage else {
            throw ImagePreprocessError.backgroundRemovalUnavailable
        }

        let space = try srgbColorSpace()
        let ciContext = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space])
        guard let masked = ciContext.createCGImage(
            outputCI,
            from: inputCI.extent,
            format: .RGBA8,
            colorSpace: space
        ) else {
            throw ImagePreprocessError.backgroundRemovalUnavailable
        }
        return masked
    }

    private static func inspectAndNormalize(
        _ image: CGImage,
        background: PreprocessBackground
    ) throws -> (image: CGImage, hasTransparency: Bool, resolvedBackground: (r: UInt8, g: UInt8, b: UInt8)) {
        let width = image.width
        let height = image.height
        let (context, pointer) = try makeSRGBContext(width: width, height: height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let pixelCount = width * height
        let buffer = UnsafeBufferPointer(start: pointer, count: pixelCount * 4)

        var hasTransparency = false
        var visibleCount = 0
        var lumaSum = 0.0
        let needsLuma = background == .auto

        for index in 0..<pixelCount {
            if index & 0xFFFF == 0 {
                try Task.checkCancellation()
            }
            let offset = index * 4
            let alpha = Int(buffer[offset + 3])
            if alpha < 255 {
                hasTransparency = true
                if !needsLuma { break }
            }
            if needsLuma, alpha >= 128 {
                let r: Int
                let g: Int
                let b: Int
                if alpha == 255 {
                    r = Int(buffer[offset])
                    g = Int(buffer[offset + 1])
                    b = Int(buffer[offset + 2])
                } else {
                    let half = alpha / 2
                    r = min(255, (Int(buffer[offset]) * 255 + half) / alpha)
                    g = min(255, (Int(buffer[offset + 1]) * 255 + half) / alpha)
                    b = min(255, (Int(buffer[offset + 2]) * 255 + half) / alpha)
                }
                lumaSum += Double(2126 * r + 7152 * g + 722 * b)
                visibleCount += 1
            }
        }

        let resolved: (r: UInt8, g: UInt8, b: UInt8)
        switch background {
        case .white:
            resolved = (255, 255, 255)
        case .black:
            resolved = (0, 0, 0)
        case .custom(let r, let g, let b):
            resolved = (r, g, b)
        case .auto:
            if !hasTransparency || visibleCount == 0 {
                resolved = (255, 255, 255)
            } else {
                let meanLuminance = lumaSum / (Double(visibleCount) * 2_550_000.0)
                resolved = meanLuminance > 0.72 ? (28, 28, 32) : (255, 255, 255)
            }
        }

        guard let normalized = context.makeImage() else {
            throw ImagePreprocessError.invalidImage
        }
        return (normalized, hasTransparency, resolved)
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ImagePreprocessError.encodeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ImagePreprocessError.encodeFailed
        }
        return data as Data
    }
}
