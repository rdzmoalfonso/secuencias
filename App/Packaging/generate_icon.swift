import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Generador nativo de icono original `AppIcon.icns` para Secuencias usando solo CoreGraphics e ImageIO.
func renderIconPNG(size: Int) -> Data? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        return nil
    }

    let s = CGFloat(size)
    let margin = s * 0.08
    let rect = CGRect(x: margin, y: margin, width: s - margin * 2, height: s - margin * 2)
    let cornerRadius = rect.width * 0.22

    // Fondo oscuro redondeado con degradado sutil
    let bgPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let bgColors = [
        CGColor(red: 0.09, green: 0.11, blue: 0.15, alpha: 1.0),
        CGColor(red: 0.04, green: 0.05, blue: 0.075, alpha: 1.0)
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    // Borde sutil metálico
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.0, s * 0.015))
    ctx.strokePath()
    ctx.restoreGState()

    // Barras multipista simétricas con degradado cian -> verde esmeralda (identidad propia)
    let barHeights: [CGFloat] = [0.22, 0.42, 0.68, 0.88, 0.54, 0.78, 0.36]
    let count = barHeights.count
    let contentWidth = rect.width * 0.66
    let startX = rect.midX - contentWidth * 0.5
    let slotWidth = contentWidth / CGFloat(count)
    let barWidth = slotWidth * 0.56
    let maxBarHeight = rect.height * 0.58

    let barColors = [
        CGColor(red: 0.18, green: 0.78, blue: 0.94, alpha: 1.0),
        CGColor(red: 0.14, green: 0.80, blue: 0.46, alpha: 1.0)
    ] as CFArray
    let barGradient = CGGradient(colorsSpace: colorSpace, colors: barColors, locations: [0.0, 1.0])

    for (idx, relH) in barHeights.enumerated() {
        let h = maxBarHeight * relH
        let x = startX + CGFloat(idx) * slotWidth + (slotWidth - barWidth) * 0.5
        let y = rect.midY - h * 0.5
        let barRect = CGRect(x: x, y: y, width: barWidth, height: h)
        let barPath = CGPath(
            roundedRect: barRect,
            cornerWidth: barWidth * 0.48,
            cornerHeight: barWidth * 0.48,
            transform: nil
        )
        ctx.saveGState()
        ctx.addPath(barPath)
        ctx.clip()
        if let barGradient {
            ctx.drawLinearGradient(
                barGradient,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.maxX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()
    }

    guard let image = ctx.makeImage() else { return nil }
    let mutableData = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        mutableData,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        return nil
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return mutableData as Data
}

func appendBigEndian(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Uso: generate_icon.swift <ruta-salida.icns>\n", stderr)
    exit(1)
}

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
let specs: [(fourCC: String, size: Int)] = [
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024)
]

var chunks = Data()
for spec in specs {
    guard let png = renderIconPNG(size: spec.size) else {
        fputs("No se pudo generar icono de \(spec.size)px\n", stderr)
        exit(1)
    }
    chunks.append(contentsOf: spec.fourCC.utf8)
    appendBigEndian(UInt32(8 + png.count), to: &chunks)
    chunks.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendBigEndian(UInt32(8 + chunks.count), to: &icns)
icns.append(chunks)

try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
try icns.write(to: outputURL)
print("Icono generado: \(outputURL.path) (\(icns.count) bytes)")
