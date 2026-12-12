import AppKit
import CoreImage

enum QRGenerator {
    static func matrix(for string: String) -> [[Bool]]? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")

        guard let outputImage = filter.outputImage else {
            return nil
        }

        let extent = outputImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else {
            return nil
        }

        let softwareContext = CIContext(options: [.useSoftwareRenderer: true])
        let resolvedCGImage =
            softwareContext.createCGImage(outputImage, from: extent) ??
            CIContext(options: nil).createCGImage(outputImage, from: extent) ??
            outputImage.cgImage

        guard let cgImage = resolvedCGImage else {
            return nil
        }

        let bytesPerRow = width
        var pixels = [UInt8](repeating: 255, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let bitmap = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        bitmap.interpolationQuality = .none
        bitmap.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var grid: [[Bool]] = []
        grid.reserveCapacity(height)
        for y in 0..<height {
            var row: [Bool] = []
            row.reserveCapacity(width)
            for x in 0..<width {
                let value = pixels[y * bytesPerRow + x]
                row.append(value < 128)
            }
            grid.append(row)
        }
        return grid
    }

    static func nsImage(for string: String, scale: CGFloat = 8) -> NSImage? {
        guard let grid = matrix(for: string), !grid.isEmpty else {
            return nil
        }

        let moduleCount = grid.count
        let scaleInt = max(1, Int(scale.rounded()))
        let pixelSize = moduleCount * scaleInt

        var pixels = [UInt8](repeating: 255, count: pixelSize * pixelSize)
        for row in 0..<moduleCount {
            for col in 0..<moduleCount where grid[row][col] {
                let startY = row * scaleInt
                let startX = col * scaleInt
                for dy in 0..<scaleInt {
                    let rowOffset = (startY + dy) * pixelSize + startX
                    for dx in 0..<scaleInt {
                        pixels[rowOffset + dx] = 0
                    }
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: pixelSize,
                  height: pixelSize,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: pixelSize,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        return NSImage(cgImage: cgImage, size: NSSize(width: pixelSize, height: pixelSize))
    }

    static func terminalQR(for string: String, quietZone: Int = 2) -> String {
        guard let grid = matrix(for: string), !grid.isEmpty else {
            return ""
        }
        let qz = max(0, quietZone)
        let innerHeight = grid.count
        let innerWidth = grid[0].count
        let totalWidth = innerWidth + 2 * qz
        let totalHeight = innerHeight + 2 * qz

        func isDark(row: Int, col: Int) -> Bool {
            let r = row - qz
            let c = col - qz
            guard r >= 0, r < innerHeight, c >= 0, c < innerWidth else {
                return false
            }
            return grid[r][c]
        }

        var lines: [String] = []
        var r = 0
        while r < totalHeight {
            var line = ""
            line.reserveCapacity(totalWidth)
            for c in 0..<totalWidth {
                let top = isDark(row: r, col: c)
                let bottom = (r + 1 < totalHeight) ? isDark(row: r + 1, col: c) : false
                switch (top, bottom) {
                case (true, true):
                    line.append("█")
                case (true, false):
                    line.append("▀")
                case (false, true):
                    line.append("▄")
                case (false, false):
                    line.append(" ")
                }
            }
            lines.append(line)
            r += 2
        }
        return lines.joined(separator: "\n")
    }
}
