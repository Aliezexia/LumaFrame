import UIKit

/// Bundled procedural illustration: explicitly labelled demo, never treated as a camera measurement.
enum DemoScene {
    static let image: UIImage = {
        let size = CGSize(width: 900, height: 1200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let c = renderer.cgContext
            let colors = [UIColor(red: 0.56, green: 0.69, blue: 0.68, alpha: 1).cgColor,
                          UIColor(red: 0.9, green: 0.85, blue: 0.7, alpha: 1).cgColor] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 900), options: [])
            UIColor(red: 0.98, green: 0.87, blue: 0.58, alpha: 1).setFill()
            c.fillEllipse(in: CGRect(x: 600, y: 230, width: 140, height: 140))
            func mountain(_ points: [CGPoint], color: UIColor) {
                c.beginPath(); c.move(to: points[0])
                for p in points.dropFirst() { c.addLine(to: p) }
                c.closePath(); c.setFillColor(color.cgColor); c.fillPath()
            }
            mountain([CGPoint(x: 0,y: 730),CGPoint(x: 0,y: 590),CGPoint(x: 220,y: 370),CGPoint(x: 440,y: 620),CGPoint(x: 650,y: 450),CGPoint(x: 900,y: 630),CGPoint(x: 900,y: 730)],
                     color: UIColor(red: 0.40, green: 0.54, blue: 0.52, alpha: 1))
            mountain([CGPoint(x: 0,y: 840),CGPoint(x: 0,y: 780),CGPoint(x: 340,y: 540),CGPoint(x: 620,y: 800),CGPoint(x: 900,y: 590),CGPoint(x: 900,y: 840)],
                     color: UIColor(red: 0.22, green: 0.39, blue: 0.38, alpha: 1))
            c.setFillColor(UIColor(red: 0.46, green: 0.63, blue: 0.61, alpha: 1).cgColor)
            c.fill(CGRect(x: 0,y: 835,width: 900,height: 365))
            c.setStrokeColor(UIColor.white.withAlphaComponent(0.24).cgColor)
            c.setLineWidth(2)
            for row in 0..<18 {
                let y = CGFloat(855 + row * 18)
                c.move(to: CGPoint(x: 40 + (row % 3) * 42, y: Int(y)))
                c.addLine(to: CGPoint(x: 850 - (row % 4) * 37, y: Int(y)))
            }
            c.strokePath()
            mountain([CGPoint(x: 0,y: 1200),CGPoint(x: 0,y: 1010),CGPoint(x: 220,y: 960),CGPoint(x: 470,y: 1130),CGPoint(x: 900,y: 1080),CGPoint(x: 900,y: 1200)],
                     color: UIColor(red: 0.13, green: 0.25, blue: 0.25, alpha: 1))
            for i in 0..<5 {
                let x = CGFloat(40 + i * 49), y = CGFloat(930 + (i % 3) * 25), h = CGFloat(210 - i * 17)
                mountain([CGPoint(x:x,y:y-h),CGPoint(x:x-48,y:y),CGPoint(x:x+48,y:y)],
                         color: UIColor(red: 0.13, green: 0.27, blue: 0.26, alpha: 1))
            }
        }
    }()
    static func preview(zoom: Double, aspect: CGFloat) -> UIImage {
        let cropped = crop(image, aspect: aspect)
        let factor = max(1, zoom)
        let size = cropped.size
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            cropped.draw(in: CGRect(x: size.width * (1 - factor) / 2, y: size.height * (1 - factor) / 2,
                                    width: size.width * factor, height: size.height * factor))
        }
    }

    /// Immutable 48×64 grids. Cache this value for the lifetime of a preview image.
    struct DemoAnalysis {
        let luminances: [Double]
        let highlights: [Double]
        let shadows: [Double]
        let aspectRatio: Double

        func offset(mode: MeteringMode, point: MeteringPoint) -> Double {
            guard let selected = SpatialMetering.correction(luminances: luminances, columns: 48, rows: 64,
                      mode: mode, point: point, aspectRatio: aspectRatio),
                  let matrix = SpatialMetering.correction(luminances: luminances, columns: 48, rows: 64,
                      mode: .matrix, aspectRatio: aspectRatio) else { return 0 }
            return selected - matrix
        }

        func clipping(mode: MeteringMode, point: MeteringPoint) -> ClippingAssessment {
            ClippingAssessment.assess(highlights: highlights, shadows: shadows, columns: 48, rows: 64,
                mode: mode, point: point, aspectRatio: aspectRatio) ?? .none
        }
    }

    /// Raster work happens only when constructing the analysis, never when moving the spot.
    /// Preserve the existing demo offset's 48×64 sRGB resampling and original-pixel
    /// clipping classification; changing to linear full-resolution averaging would alter EV.
    static func analysis(image: UIImage) -> DemoAnalysis? {
        let columns = 48, rows = 64
        var pixels = [UInt8](repeating: 0, count: columns * rows * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: columns, height: rows,
                bitsPerComponent: 8, bytesPerRow: columns * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let cgImage = image.cgImage else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        guard rendered else { return nil }
        func linear(_ byte: UInt8) -> Double {
            let v = Double(byte) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let values = stride(from: 0, to: pixels.count, by: 4).map { i in
            0.2126 * linear(pixels[i]) + 0.7152 * linear(pixels[i + 1]) + 0.0722 * linear(pixels[i + 2])
        }
        guard let source = image.cgImage else { return nil }
        let width = source.width, height = source.height
        guard width >= 48, height >= 64 else { return nil }
        var fullPixels = [UInt8](repeating: 0, count: width * height * 4)
        return fullPixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
                  let base = bytes.baseAddress else { return nil }
            // Use the same bitmap orientation as meteringOffset above.
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let grid = LuminanceSampler.clippingGrid(
                bgra: UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: bytes.count),
                width: width, height: height, bytesPerRow: width * 4,
                crop: PixelCrop(x: 0, y: 0, width: width, height: height), columns: 48, rows: 64) else { return nil }
            return DemoAnalysis(luminances: values, highlights: grid.highlights, shadows: grid.shadows,
                                aspectRatio: Double(image.size.width / image.size.height))
        }
    }

    static func meteringOffset(image: UIImage, mode: MeteringMode, point: MeteringPoint) -> Double {
        analysis(image: image)?.offset(mode: mode, point: point) ?? 0
    }

    static func clipping(image: UIImage, mode: MeteringMode, point: MeteringPoint) -> ClippingAssessment {
        analysis(image: image)?.clipping(mode: mode, point: point) ?? .none
    }

    static func crop(_ image: UIImage, aspect: CGFloat) -> UIImage {
        let original = image.size
        let width = min(original.width, original.height * aspect)
        let height = min(original.height, original.width / aspect)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in
            image.draw(at: CGPoint(x: -(original.width-width)/2, y: -(original.height-height)/2))
        }
    }
}

