// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreText
import CoreVideo
import Darwin
import Foundation

#if canImport(NinebotDashCore)
import NinebotDashCore
#endif

/// 在 CarPlay 解码帧的右下空闲区（九号原生悬浮卡正下方、CarPlay 画布之外）叠一张「电量 + 功率」HUD。
///
/// 帧是 32BGRA `CVPixelBuffer`（`TailingH264Decoder` 输出）。这里把整帧拷进一份池化缓冲，
/// 再用 CoreGraphics 在空闲区画字和条；调用方把合成后的帧交给推流器和预览即可。
/// 只在渲染队列（`DashboardController.tickOnQueue`）上调用，内部不加锁。
final class CarPlayTelemetryHUD {
    struct Rect {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    /// 各屏型「仪表原生悬浮卡下方、CarPlay 画布之外」的空闲矩形（整帧像素，左上原点）。
    /// 5 寸：悬浮框 642..844 × 44..260 → 其下 642..848 × 260..480 = 206×220；
    /// 7 寸：悬浮框 744..1020 × 58..332 → 其下 744..1024 × 332..600 = 280×268；
    /// 4.3 寸：画布放大到 564×320，悬浮框约 408..562 × 33..179 → 其下 408..564 × 180..320 = 156×140。
    static func hudRect(for model: NinebotDashboardModel) -> Rect? {
        switch model {
        case .fiveInch: return Rect(x: 642, y: 260, width: 206, height: 220)
        case .sevenInch: return Rect(x: 744, y: 332, width: 280, height: 268)
        case .fourThreeInch: return Rect(x: 408, y: 180, width: 156, height: 140)
        default: return nil  // 极核等无原生遮挡的屏型整屏都是 CarPlay，没有空闲区
        }
    }

    // 版面按 206×220 设计，其他屏型整体等比缩放并居中。
    private static let baseWidth: CGFloat = 206
    private static let baseHeight: CGFloat = 220

    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    /// 把 `frame` 拷一份并叠上 HUD；任何一步失败都返回 nil，调用方退回原帧。
    func compose(frame: CVPixelBuffer, snapshot: TelemetrySnapshot, rect: Rect) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        guard rect.x >= 0, rect.y >= 0, rect.x + rect.width <= width, rect.y + rect.height <= height else { return nil }
        guard let out = leasePixelBuffer(width: width, height: height) else { return nil }

        CVPixelBufferLockBaseAddress(frame, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(out, [])
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        }
        guard let src = CVPixelBufferGetBaseAddress(frame), let dst = CVPixelBufferGetBaseAddress(out) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(frame)
        let dstStride = CVPixelBufferGetBytesPerRow(out)
        let rowBytes = width * 4
        guard srcStride >= rowBytes, dstStride >= rowBytes else { return nil }
        for y in 0..<height {
            memcpy(dst.advanced(by: y * dstStride), src.advanced(by: y * srcStride), rowBytes)
        }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: dst,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: dstStride,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        // 翻成左上原点，和整帧像素坐标一致（与 DashboardRenderer.renderPixelBuffer 同一套约定）。
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        drawHUD(in: ctx, rect: rect, snapshot: snapshot)
        return out
    }

    // MARK: - Drawing

    private func drawHUD(in ctx: CGContext, rect: Rect, snapshot: TelemetrySnapshot) {
        let bg = CGColor(red: 0.078, green: 0.078, blue: 0.086, alpha: 1)          // #141416
        let labelColor = CGColor(red: 0.557, green: 0.557, blue: 0.576, alpha: 1)  // #8e8e93
        let trackColor = CGColor(red: 0.173, green: 0.173, blue: 0.180, alpha: 1)  // #2c2c2e
        let green = CGColor(red: 0.188, green: 0.820, blue: 0.345, alpha: 1)       // #30d158
        let amber = CGColor(red: 1.0, green: 0.839, blue: 0.039, alpha: 1)         // #ffd60a
        let red = CGColor(red: 1.0, green: 0.271, blue: 0.227, alpha: 1)           // #ff453a
        let cyan = CGColor(red: 0.392, green: 0.824, blue: 1.0, alpha: 1)          // #64d2ff
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

        // 底色先铺满整个空闲区（含内容等比缩放后两侧/上下的余量），避免露出 CarPlay 帧的黑底。
        ctx.saveGState()
        ctx.setFillColor(bg)
        ctx.fill(CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
        ctx.restoreGState()

        let baseW = Self.baseWidth, baseH = Self.baseHeight
        let scale = min(CGFloat(rect.width) / baseW, CGFloat(rect.height) / baseH)
        guard scale > 0 else { return }
        let originX = CGFloat(rect.x) + (CGFloat(rect.width) - baseW * scale) * 0.5
        let originY = CGFloat(rect.y) + (CGFloat(rect.height) - baseH * scale) * 0.5

        ctx.saveGState()
        ctx.translateBy(x: originX, y: originY)
        ctx.scaleBy(x: scale, y: scale)
        ctx.clip(to: CGRect(x: 0, y: 0, width: baseW, height: baseH))
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        // ---- 电量（车辆 BLE / 小哈电池百分比，不是手机电量）----
        drawText("电量", in: ctx, x: 14, baseline: 30, size: 14, bold: false, color: labelColor)
        let percent = snapshot.vehicleBatteryPercent
        let batteryColor: CGColor
        if let percent {
            batteryColor = percent <= 20 ? red : (percent <= 40 ? amber : white)
        } else {
            batteryColor = labelColor
        }
        let batteryText = percent.map { "\($0)" } ?? "--"
        let batteryWidth = drawText(batteryText, in: ctx, x: 14, baseline: 84, size: 46, bold: true, color: batteryColor)
        if percent != nil {
            _ = drawText("%", in: ctx, x: 14 + batteryWidth + 2, baseline: 84, size: 22, bold: true, color: batteryColor)
        }
        fillRoundedBar(
            in: ctx, x: 14, y: 94, width: 178, height: 14, radius: 4,
            fraction: percent.map { CGFloat(min(max($0, 0), 100)) / 100 } ?? 0,
            fill: percent.map { $0 <= 20 ? red : ($0 <= 40 ? amber : green) } ?? green,
            track: trackColor
        )

        // 分隔线
        ctx.setFillColor(trackColor)
        ctx.fill(CGRect(x: 14, y: 116, width: 178, height: 1.5))

        // ---- 功率（正=输出，负=回收）----
        drawText("功率", in: ctx, x: 14, baseline: 144, size: 14, bold: false, color: labelColor)
        let watts = snapshot.vehiclePowerWatts
        let powerColor: CGColor
        if let watts {
            if watts < -20 { powerColor = cyan } else if watts > 20 { powerColor = amber } else { powerColor = white }
        } else {
            powerColor = labelColor
        }
        let powerText: String
        if let watts {
            let rounded = Int(watts.rounded())
            powerText = rounded > 0 ? "+\(rounded)" : "\(rounded)"
        } else {
            powerText = "--"
        }
        let powerWidth = drawText(powerText, in: ctx, x: 14, baseline: 192, size: 42, bold: true, color: powerColor)
        if watts != nil {
            _ = drawText("W", in: ctx, x: 14 + powerWidth + 4, baseline: 192, size: 18, bold: true, color: labelColor)
        }
        let peak = max(snapshot.peakPowerWatts, 1000)
        fillRoundedBar(
            in: ctx, x: 14, y: 202, width: 178, height: 12, radius: 4,
            fraction: watts.map { CGFloat(min(abs($0) / peak, 1)) } ?? 0,
            fill: powerColor, track: trackColor
        )

        ctx.restoreGState()
    }

    /// 画一行文字，基线在 (x, baseline)；返回排版宽度（用于紧跟单位）。
    @discardableResult
    private func drawText(_ text: String, in ctx: CGContext, x: CGFloat, baseline: CGFloat,
                          size: CGFloat, bold: Bool, color: CGColor) -> CGFloat {
        let font = Self.font(size: size, bold: bold)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.saveGState()
        ctx.textMatrix = .identity
        // 外层已翻成 y 向下，这里再翻一次让字形正立，基线落在 (x, baseline)。
        ctx.translateBy(x: x, y: baseline)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return width
    }

    private static func font(size: CGFloat, bold: Bool) -> CTFont {
        let uiType: CTFontUIFontType = bold ? .emphasizedSystem : .system
        if let ui = CTFontCreateUIFontForLanguage(uiType, size, "zh-Hans" as CFString) { return ui }
        let name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
        return CTFontCreateWithName(name as CFString, size, nil)
    }

    private func fillRoundedBar(in ctx: CGContext, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                                radius: CGFloat, fraction: CGFloat, fill: CGColor, track: CGColor) {
        ctx.setFillColor(track)
        ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
                           cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0 else { return }
        // 有读数就至少露出一个圆角块，避免 1% 时完全看不见。
        let fillWidth = min(width, max(height, width * clamped))
        ctx.setFillColor(fill)
        ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: fillWidth, height: height),
                           cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
    }

    // MARK: - Pool

    private func leasePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height {
            let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 4]
            let bufferAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &created)
            pool = created
            poolWidth = width
            poolHeight = height
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }
}
