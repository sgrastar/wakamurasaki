import AppKit
import Foundation

/// Generates:
/// 1. `Resources/wakamurasakiTemplate.tiff` (1x + 2x Retina template pill with punched-out "若")
/// 2. `Resources/wakamurasakiEnTemplate.tiff` (1x + 2x Retina template pill with punched-out "英" / "A")
/// 3. `Resources/AppIcon.icns` (macOS app bundle icon in Wakamurasaki purple with white "若")
func makeMenuTemplateRep(label: String, pointSize: NSSize, scale: Int, fontSize: CGFloat, yOffset: CGFloat) -> NSBitmapImageRep {
    let pxW = Int(pointSize.width) * scale
    let pxH = Int(pointSize.height) * scale
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = pointSize

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx

    // Clear canvas to transparent
    NSColor.clear.setFill()
    NSRect(origin: .zero, size: pointSize).fill(using: .copy)

    // Pill geometry matching macOS native [あ] and [A] badges (20 x 14.5 inside 22 x 16)
    let pillRect = NSRect(x: 1.0, y: 0.75, width: pointSize.width - 2.0, height: pointSize.height - 1.5)
    let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 3.8, yRadius: 3.8)
    NSColor.black.setFill()
    pillPath.fill()

    // Punch out the character (`alpha = 0`) using `.destinationOut` so macOS template rendering
    // shows the glyph crisply in both unselected and blue-selected states!
    ctx.compositingOperation = .destinationOut

    let para = NSMutableParagraphStyle()
    para.alignment = .center

    let font = NSFont(name: "HiraginoSans-W7", size: fontSize)
        ?? NSFont.systemFont(ofSize: fontSize, weight: .heavy)

    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,
        .paragraphStyle: para
    ]
    let attrStr = NSAttributedString(string: label, attributes: attrs)
    let strSize = attrStr.size()
    let textRect = NSRect(
        x: 0,
        y: (pointSize.height - strSize.height) / 2.0 + yOffset,
        width: pointSize.width,
        height: strSize.height
    )
    attrStr.draw(in: textRect)

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func writeMultiRepTIFF(label: String, fontSize: CGFloat, yOffset: CGFloat, outPath: String) throws {
    let ptSize = NSSize(width: 22, height: 16)
    let rep1x = makeMenuTemplateRep(label: label, pointSize: ptSize, scale: 1, fontSize: fontSize, yOffset: yOffset)
    let rep2x = makeMenuTemplateRep(label: label, pointSize: ptSize, scale: 2, fontSize: fontSize, yOffset: yOffset)

    let image = NSImage(size: ptSize)
    image.addRepresentation(rep1x)
    image.addRepresentation(rep2x)
    image.isTemplate = true

    guard let tiffData = image.tiffRepresentation else {
        throw NSError(domain: "IconGen", code: 1)
    }
    try tiffData.write(to: URL(fileURLWithPath: outPath))
}

func renderPreviewPNG(outPath: String) throws {
    let size = NSSize(width: 240, height: 90)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 480,
        pixelsHigh: 180,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx

    // Simulate dark macOS menu background + blue selected row
    NSColor(calibratedWhite: 0.16, alpha: 1.0).setFill()
    NSRect(origin: .zero, size: size).fill()

    let highlight = NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 224, height: 34), xRadius: 6, yRadius: 6)
    NSColor(calibratedRed: 0.04, green: 0.48, blue: 1.0, alpha: 1.0).setFill()
    highlight.fill()

    let maskRep = makeMenuTemplateRep(label: "若", pointSize: NSSize(width: 22, height: 16), scale: 2, fontSize: 11.2, yOffset: -0.2)
    let maskImg = NSImage(size: NSSize(width: 22, height: 16))
    maskImg.addRepresentation(maskRep)

    // Draw unselected light-gray tinted template at top row
    let topBadge = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { rect in
        maskImg.draw(in: rect)
        NSColor(calibratedWhite: 0.85, alpha: 1.0).setFill()
        rect.fill(using: .sourceIn)
        return true
    }
    topBadge.draw(in: NSRect(x: 24, y: 56, width: 22, height: 16))

    // Draw selected white tinted template on blue row
    let selBadge = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { rect in
        maskImg.draw(in: rect)
        NSColor.white.setFill()
        rect.fill(using: .sourceIn)
        return true
    }
    selBadge.draw(in: NSRect(x: 24, y: 17, width: 22, height: 16))

    let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor.white
    ]
    NSAttributedString(string: "若紫 (日本語) - 未選択", attributes: labelAttrs).draw(at: NSPoint(x: 56, y: 55))
    NSAttributedString(string: "若紫 (日本語) - 選択中", attributes: labelAttrs).draw(at: NSPoint(x: 56, y: 16))

    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
}

func makeAppIconPNGData(pxSize: Int) throws -> Data {
    let pt = CGFloat(pxSize)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxSize,
        pixelsHigh: pxSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: pt, height: pt)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: pt, height: pt).fill(using: .copy)

    let inset = pt * 0.08
    let cardRect = NSRect(x: inset, y: inset, width: pt - inset * 2, height: pt - inset * 2)
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: pt * 0.22, yRadius: pt * 0.22)
    let grad = NSGradient(
        starting: NSColor(calibratedRed: 0.56, green: 0.38, blue: 0.78, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.34, green: 0.19, blue: 0.56, alpha: 1.0)
    )!
    grad.draw(in: cardPath, angle: -90)

    let para = NSMutableParagraphStyle()
    para.alignment = .center
    let font = NSFont(name: "HiraginoSans-W7", size: pt * 0.50)
        ?? NSFont.systemFont(ofSize: pt * 0.50, weight: .bold)
    let str = NSAttributedString(
        string: "若",
        attributes: [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: para
        ]
    )
    let sSize = str.size()
    str.draw(in: NSRect(x: 0, y: (pt - sSize.height) / 2.0, width: pt, height: sSize.height))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func writeICNS(outPath: String) throws {
    let chunks: [(String, Int)] = [
        ("icp4", 16),
        ("icp5", 32),
        ("icp6", 64),
        ("ic07", 128),
        ("ic08", 256),
        ("ic09", 512)
    ]
    var body = Data()
    for (ostype, px) in chunks {
        let png = try makeAppIconPNGData(pxSize: px)
        body.append(contentsOf: ostype.utf8)
        var chunkLenBE = UInt32(png.count + 8).bigEndian
        withUnsafeBytes(of: &chunkLenBE) { body.append(contentsOf: $0) }
        body.append(png)
    }
    var icns = Data()
    icns.append(contentsOf: "icns".utf8)
    var totalLenBE = UInt32(body.count + 8).bigEndian
    withUnsafeBytes(of: &totalLenBE) { icns.append(contentsOf: $0) }
    icns.append(body)
    try icns.write(to: URL(fileURLWithPath: outPath))
}

let root = "/Users/yuta/Documents/MyIME/Resources"
try writeMultiRepTIFF(label: "若", fontSize: 11.2, yOffset: -0.2, outPath: "\(root)/wakamurasakiTemplate.tiff")
try writeMultiRepTIFF(label: "A", fontSize: 11.5, yOffset: -0.3, outPath: "\(root)/wakamurasakiEnTemplate.tiff")
try writeICNS(outPath: "\(root)/AppIcon.icns")
try renderPreviewPNG(outPath: "/tmp/wakamurasaki_menu_preview.png")
print("Generated TIFF templates, AppIcon.icns, and preview PNG")
