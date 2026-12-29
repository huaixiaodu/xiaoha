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
/// 再用 CoreGraphics 在空闲区画「双卡分段条」版式（方案 B）：
/// 上卡 = 竖电池图标 + 大数字 + 10 格电量分段条；下卡 = 大数字 + 输出/回收胶囊 + 12 格中心对称功率条。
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

    // MARK: - 调色板（与效果图 hud-opt-b-cards 一致）

    private enum Palette {
        static let outerBG = rgb(8, 8, 10)
        static let cardTop = rgb(29, 33, 39)        // #1d2127
        static let cardBottom = rgb(17, 19, 23)     // #111317
        static let cardStroke = rgb(255, 255, 255, 0.09)
        static let track = rgb(40, 43, 49)          // #282b31
        static let sub = rgb(152, 152, 160)         // #9898a0
        static let dim = rgb(108, 108, 116)         // #6c6c74
        static let white = rgb(255, 255, 255)
        static let iconBody = rgb(255, 255, 255, 0.03)
        // 水平渐变（进度条 / 分段条）
        static let green = (start: rgb(43, 210, 74), end: rgb(123, 240, 141))
        static let amber = (start: rgb(255, 195, 0), end: rgb(255, 230, 109))
        static let red = (start: rgb(255, 59, 48), end: rgb(255, 128, 120))
        static let cyan = (start: rgb(76, 201, 255), end: rgb(159, 228, 255))
        // 竖向渐变（电池液位：底暗顶亮）
        static let greenV = (bottom: rgb(31, 174, 60), top: rgb(110, 232, 131))
        static let amberV = (bottom: rgb(224, 168, 0), top: rgb(255, 224, 102))
        static let redV = (bottom: rgb(224, 45, 36), top: rgb(255, 122, 114))
        // 文字 / 胶囊用的纯色
        static let greenSolid = rgb(50, 215, 75)    // #32d74b
        static let amberSolid = rgb(255, 214, 10)   // #ffd60a
        static let redSolid = rgb(255, 69, 58)      // #ff453a
        static let cyanSolid = rgb(100, 210, 255)   // #64d2ff

        static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(red: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
        }
    }

    /// 电量阈值档位（>40 绿 / 21–40 黄 / ≤20 红 / 无数据灰）。
    private enum BatteryTone {
        case green, amber, red, none

        init(percent: Int?) {
            guard let percent else { self = .none; return }
            if percent <= 20 { self = .red } else if percent <= 40 { self = .amber } else { self = .green }
        }

        var solid: CGColor {
            switch self {
            case .green: return Palette.greenSolid
            case .amber: return Palette.amberSolid
            case .red: return Palette.redSolid
            case .none: return Palette.dim
            }
        }

        var word: String {
            switch self {
            case .green: return "充足"
            case .amber: return "偏低"
            case .red: return "低电"
            case .none: return "无数据"
            }
        }
    }

    /// 功率档位（正=输出黄 / 负=回收青 / |P|≤20 W 待机白 / 无数据灰）。
    private enum PowerTone {
        case output, regen, idle, none

        init(watts: Double?) {
            guard let watts else { self = .none; return }
            if watts < -20 { self = .regen } else if watts > 20 { self = .output } else { self = .idle }
        }

        var solid: CGColor {
            switch self {
            case .output: return Palette.amberSolid
            case .regen: return Palette.cyanSolid
            case .idle: return Palette.white
            case .none: return Palette.dim
            }
        }

        var word: String {
            switch self {
            case .output: return "输出"
            case .regen: return "回收"
            case .idle: return "待机"
            case .none: return "--"
            }
        }
    }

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
        // 底色先铺满整个空闲区（含内容等比缩放后两侧/上下的余量），避免露出 CarPlay 帧的黑底。
        ctx.saveGState()
        ctx.setFillColor(Palette.outerBG)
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

        drawBatteryCard(in: ctx, percent: snapshot.vehicleBatteryPercent)
        drawPowerCard(in: ctx, watts: snapshot.vehiclePowerWatts)

        ctx.restoreGState()
    }

    /// 上卡（电量）：竖电池图标 + 34px 大数字 + 状态词 + 10 格分段条（每格 10%）。
    private func drawBatteryCard(in ctx: CGContext, percent: Int?) {
        fillCard(in: ctx, rect: CGRect(x: 6, y: 6, width: 194, height: 99))
        let tone = BatteryTone(percent: percent)

        // 竖电池图标：正极帽 + 外壳 + 内部液位（从底部按百分比填充）
        fillRounded(in: ctx, rect: CGRect(x: 31, y: 22, width: 10, height: 5.5), radius: 2, color: Palette.dim)
        let body = CGRect(x: 22, y: 28, width: 28, height: 46)
        fillRounded(in: ctx, rect: body, radius: 7, color: Palette.iconBody)
        strokeRounded(in: ctx, rect: body, radius: 7, color: Palette.dim, lineWidth: 2)
        if let percent, percent > 0 {
            // 内腔 38px 高（32..70），留出上下 4px 与外壳描边的间隙
            let fillHeight = 38.0 * CGFloat(min(percent, 100)) / 100.0
            let liquid = CGRect(x: 26, y: 70 - fillHeight, width: 20, height: fillHeight)
            let vertical: (bottom: CGColor, top: CGColor)
            switch tone {
            case .green: vertical = Palette.greenV
            case .amber: vertical = Palette.amberV
            case .red: vertical = Palette.redV
            case .none: vertical = Palette.greenV
            }
            fillRoundedGradient(
                in: ctx, rect: liquid, radius: 3.5,
                colors: [vertical.bottom, vertical.top],
                start: CGPoint(x: liquid.midX, y: liquid.maxY),
                end: CGPoint(x: liquid.midX, y: liquid.minY)
            )
        }

        // 标签 / 数字 / 状态词
        drawText("电量", in: ctx, x: 62, baseline: 40, size: 12, bold: false, color: Palette.sub)
        if let percent {
            let numberWidth = drawText("\(percent)", in: ctx, x: 62, baseline: 74, size: 34, bold: true, color: Palette.white)
            _ = drawText("%", in: ctx, x: 62 + numberWidth + 1, baseline: 74, size: 14, bold: true, color: Palette.sub)
        } else {
            _ = drawText("--", in: ctx, x: 62, baseline: 74, size: 34, bold: true, color: Palette.dim)
        }
        let wordWidth = textWidth(tone.word, size: 12, bold: true)
        _ = drawText(tone.word, in: ctx, x: 184 - wordWidth, baseline: 40, size: 12, bold: true, color: tone.solid)

        // 10 格分段条：每格 10%，低电时只剩 1–2 格更醒目
        let lit: Int
        if let percent {
            lit = max(percent > 0 ? 1 : 0, min(10, Int((CGFloat(percent) / 10.0).rounded())))
        } else {
            lit = 0
        }
        let pair: (start: CGColor, end: CGColor)
        switch tone {
        case .green: pair = Palette.green
        case .amber: pair = Palette.amber
        case .red: pair = Palette.red
        case .none: pair = Palette.green
        }
        for i in 0..<10 {
            let seg = CGRect(x: 20 + CGFloat(i) * 17, y: 82, width: 13, height: 10)
            if i < lit {
                fillRoundedGradient(
                    in: ctx, rect: seg, radius: 3, colors: [pair.start, pair.end],
                    start: CGPoint(x: seg.minX, y: seg.midY), end: CGPoint(x: seg.maxX, y: seg.midY)
                )
            } else {
                fillRounded(in: ctx, rect: seg, radius: 3, color: Palette.track)
            }
        }
    }

    /// 下卡（功率）：大数字 + 输出/回收胶囊 + 12 格中心对称分段条（每格 320 W，满量程 ±1920 W）。
    private func drawPowerCard(in ctx: CGContext, watts: Double?) {
        fillCard(in: ctx, rect: CGRect(x: 6, y: 113, width: 194, height: 101))
        let tone = PowerTone(watts: watts)

        drawText("功率", in: ctx, x: 20, baseline: 141, size: 12, bold: false, color: Palette.sub)
        if watts != nil {
            drawPill(in: ctx, x: 148, y: 126, width: 38, height: 19, text: tone.word, color: tone.solid)
        }

        let text: String
        if let watts {
            let rounded = Int(watts.rounded())
            text = rounded > 0 ? "+\(rounded)" : "\(rounded)"
        } else {
            text = "--"
        }
        let numberWidth = drawText(text, in: ctx, x: 20, baseline: 181, size: 36, bold: true, color: tone.solid)
        if watts != nil {
            _ = drawText("W", in: ctx, x: 20 + numberWidth + 4, baseline: 181, size: 15, bold: true, color: Palette.sub)
        }

        // 12 格中心对称分段条：索引 0..5 在零点左侧（回收），6..11 在右侧（输出）
        let segWidth = (166.0 - 11.0 * 3.5) / 12.0   // 10.625
        let gap: CGFloat = 3.5
        let lit: Int
        if let watts, abs(watts) > 20 {
            lit = max(1, min(6, Int((abs(watts) / 320.0).rounded())))
        } else {
            lit = 0
        }
        for i in 0..<12 {
            let seg = CGRect(x: 20 + CGFloat(i) * (segWidth + gap), y: 191, width: segWidth, height: 9)
            switch tone {
            case .output where i >= 6 && i < 6 + lit:
                fillRoundedGradient(
                    in: ctx, rect: seg, radius: 3, colors: [Palette.amber.start, Palette.amber.end],
                    start: CGPoint(x: seg.minX, y: seg.midY), end: CGPoint(x: seg.maxX, y: seg.midY)
                )
            case .regen where i <= 5 && i > 5 - lit:
                fillRoundedGradient(
                    in: ctx, rect: seg, radius: 3, colors: [Palette.cyan.start, Palette.cyan.end],
                    start: CGPoint(x: seg.minX, y: seg.midY), end: CGPoint(x: seg.maxX, y: seg.midY)
                )
            case .idle where i == 5 || i == 6:
                fillRounded(in: ctx, rect: seg, radius: 3, color: Palette.rgb(255, 255, 255, 0.55))
            default:
                fillRounded(in: ctx, rect: seg, radius: 3, color: Palette.track)
            }
        }
    }

    // MARK: - 基础图元

    /// 圆角卡片：竖向渐变底 + 1px 细描边。
    private func fillCard(in ctx: CGContext, rect: CGRect) {
        fillRoundedGradient(
            in: ctx, rect: rect, radius: 18,
            colors: [Palette.cardTop, Palette.cardBottom],
            start: CGPoint(x: rect.midX, y: rect.minY),
            end: CGPoint(x: rect.midX, y: rect.maxY)
        )
        strokeRounded(in: ctx, rect: rect, radius: 18, color: Palette.cardStroke, lineWidth: 1)
    }

    /// 「输出 / 回收 / 待机」胶囊：16% 同色底 + 35% 同色描边 + 同色文字。
    private func drawPill(in ctx: CGContext, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                          text: String, color: CGColor) {
        let rect = CGRect(x: x, y: y, width: width, height: height)
        let radius = height / 2
        fillRounded(in: ctx, rect: rect, radius: radius, color: color.copy(alpha: 0.16) ?? color)
        strokeRounded(in: ctx, rect: rect, radius: radius, color: color.copy(alpha: 0.35) ?? color, lineWidth: 1)
        let tw = textWidth(text, size: 11, bold: true)
        _ = drawText(text, in: ctx, x: x + (width - tw) / 2, baseline: y + height / 2 + 4, size: 11, bold: true, color: color)
    }

    private func fillRounded(in ctx: CGContext, rect: CGRect, radius: CGFloat, color: CGColor) {
        ctx.saveGState()
        ctx.setFillColor(color)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func strokeRounded(in ctx: CGContext, rect: CGRect, radius: CGFloat, color: CGColor, lineWidth: CGFloat) {
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func fillRoundedGradient(in ctx: CGContext, rect: CGRect, radius: CGFloat,
                                     colors: [CGColor], start: CGPoint, end: CGPoint) {
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
        }
        ctx.restoreGState()
    }

    // MARK: - 文字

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

    private func textWidth(_ text: String, size: CGFloat, bold: Bool) -> CGFloat {
        let font = Self.font(size: size, bold: bold)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func font(size: CGFloat, bold: Bool) -> CTFont {
        let uiType: CTFontUIFontType = bold ? .emphasizedSystem : .system
        if let ui = CTFontCreateUIFontForLanguage(uiType, size, "zh-Hans" as CFString) { return ui }
        let name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
        return CTFontCreateWithName(name as CFString, size, nil)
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
