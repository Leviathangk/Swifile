@preconcurrency import AppKit
import Foundation
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// 图标的不可变包装，允许在并发域之间传递 AppKit 图片对象。
final class IconBox: @unchecked Sendable {
    let image: NSImage

    init(_ image: NSImage) {
        self.image = image
    }
}

/// 图标缓存键：路径 + 像素尺寸 + 文件版本（修改时间/大小）。
/// 文件内容被原地覆盖时，路径不变但版本变化，缩略图必须重新生成。
struct IconCacheKey: Hashable, Sendable {
    let path: String
    let pixelSize: Int
    let version: TimeInterval?
    /// 同 mtime 覆盖时文件大小通常还会变化；放进 key 能多覆盖一类外部替换。
    let fileSize: Int64?
}

/// 线程安全的图标缓存。
///
/// 主线程可同步读取，避免每个单元格都跨越 actor 边界等待调度；
/// 目录切换、滚动、焦点补图标都会命中这条热路径。
final class IconCacheStore: @unchecked Sendable {
    private let lock = NSLock()
    private var images: [IconCacheKey: IconBox] = [:]
    private var recency: [IconCacheKey] = []
    private let maximumEntryCount = 512

    func image(for key: IconCacheKey) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let box = images[key] else { return nil }
        recency.removeAll { $0 == key }
        recency.append(key)
        return box.image
    }

    func insert(_ box: IconBox, for key: IconCacheKey) {
        lock.lock()
        defer { lock.unlock() }
        images[key] = box
        recency.removeAll { $0 == key }
        recency.append(key)
        while images.count > maximumEntryCount, let oldest = recency.first {
            recency.removeFirst()
            images.removeValue(forKey: oldest)
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        images.removeAll(keepingCapacity: true)
        recency.removeAll(keepingCapacity: true)
    }

    /// 删除指定路径及其子路径的图标。FSEvents 报的是真实路径，
    /// 这里同时按“路径本身”和“路径前缀”匹配，目录被改名/替换时也能清干净。
    func remove(paths: Set<String>) {
        let prefixes = Set(paths.map(Self.trimTrailingSlash))
        guard !prefixes.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let removedKeys = images.keys.filter { key in
            let path = Self.trimTrailingSlash(key.path)
            return prefixes.contains(path) || prefixes.contains { prefix in
                prefix == "/" || path.hasPrefix(prefix + "/")
            }
        }
        for key in removedKeys {
            images.removeValue(forKey: key)
        }
        if !removedKeys.isEmpty {
            let removed = Set(removedKeys)
            recency.removeAll { removed.contains($0) }
        }
    }

    fileprivate static func trimTrailingSlash(_ path: String) -> String {
        let normalized = path.precomposedStringWithCanonicalMapping
        guard normalized.count > 1, normalized.hasSuffix("/") else { return normalized }
        return String(normalized.dropLast())
    }
}

/// 异步文件图标服务，提供有界 LRU 缓存和相同请求合并。
actor IconService {
    static let shared = IconService()

    /// 图标请求的调度优先级。活动窗格优先于后台窗格，避免多窗格同时补图标时拖慢当前操作。
    enum RequestPriority: Sendable, Equatable {
        case foreground
        case background

        var taskPriority: TaskPriority {
            switch self {
            case .foreground: .userInitiated
            case .background: .utility
            }
        }
    }

    private nonisolated let store = IconCacheStore()
    /// Desktop Services 的图标查询开销较高；全局限制并发可避免多个窗格同时抢占系统服务。
    private let maximumConcurrentLoads = 2
    private struct InflightLoad {
        let token: UUID
        let task: Task<IconBox, Never>
    }
    private var inflight: [IconCacheKey: InflightLoad] = [:]
    private var activeLoadCount = 0
    private var foregroundWaiters: [CheckedContinuation<Void, Never>] = []
    private var backgroundWaiters: [CheckedContinuation<Void, Never>] = []

    nonisolated static func placeholder(isDirectory: Bool, size: CGFloat) -> NSImage {
        // 目录使用 AppKit 自带的真实文件夹资源，首帧即可显示与 Finder 一致的蓝色图标。
        let image: NSImage
        if isDirectory {
            image = NSImage(named: NSImage.Name("NSFolder"))
                ?? NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
                ?? NSImage(size: NSSize(width: size, height: size))
        } else {
            image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                ?? NSImage(size: NSSize(width: size, height: size))
        }
        image.size = NSSize(width: size, height: size)
        return image
    }

    /// 同步读取缓存。命中时调用方无需等待 actor 调度，可直接在主线程使用。
    nonisolated func cached(
        path: String,
        size: CGFloat,
        version: Date? = nil,
        fileSize: Int64? = nil
    ) -> NSImage? {
        store.image(for: Self.makeKey(
            path: path,
            size: size,
            version: version,
            fileSize: fileSize
        ))
    }

    func icon(
        for path: String,
        size: CGFloat,
        version: Date? = nil,
        fileSize: Int64? = nil,
        priority: RequestPriority = .background
    ) async -> NSImage {
        let key = Self.makeKey(
            path: path,
            size: size,
            version: version,
            fileSize: fileSize
        )
        if let image = store.image(for: key) {
            return image
        }
        if let load = inflight[key] {
            return await load.task.value.image
        }

        let token = UUID()
        let task = Task.detached(priority: priority.taskPriority) { [service = self] in
            await service.acquireLoadPermit(priority: priority)
            let box: IconBox
            if let thumbnail = await Self.quickLookThumbnail(path: path, size: size) {
                box = IconBox(thumbnail)
            } else {
                box = autoreleasepool {
                    let source = NSWorkspace.shared.icon(forFile: path)
                    let image = (source.copy() as? NSImage) ?? source
                    image.size = NSSize(width: size, height: size)
                    return IconBox(image)
                }
            }
            await service.releaseLoadPermit()
            return box
        }
        inflight[key] = InflightLoad(token: token, task: task)

        let box = await task.value
        // 如果等待期间发生了 invalidate/新版本请求，旧结果不能再写回缓存。
        if let current = inflight[key], current.token == token {
            inflight.removeValue(forKey: key)
            if !task.isCancelled {
                store.insert(box, for: key)
            }
        }
        return box.image
    }

    /// 文件/目录在外部变化后清掉对应图标缓存。
    func invalidate(paths: Set<String>) {
        let prefixes = Set(paths.map(IconCacheStore.trimTrailingSlash))
        guard !prefixes.isEmpty else { return }

        let removedKeys = inflight.keys.filter { key in
            Self.path(key.path, matches: prefixes)
        }
        for key in removedKeys {
            inflight[key]?.task.cancel()
            inflight.removeValue(forKey: key)
        }
        store.remove(paths: paths)
    }

    func removeAll() {
        for load in inflight.values {
            load.task.cancel()
        }
        inflight.removeAll(keepingCapacity: true)
        store.removeAll()
    }

    /// 图片、PDF、视频、音频、文本和办公文档都交给 QuickLook；
    /// 目录和包仍用系统图标。软链接/别名解析到目标后再出缩略图，
    /// 左下角叠加访达同款的「别名」角标（访达对图片替身显示的也是目标缩略图）。
    nonisolated private static func quickLookThumbnail(
        path: String,
        size: CGFloat
    ) async -> NSImage? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isPackageKey,
            .isSymbolicLinkKey,
            .isAliasFileKey,
            .contentTypeKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        if values.isDirectory == true { return nil }
        let isLink = values.isSymbolicLink == true || values.isAliasFile == true

        // 链接先解析到目标：QuickLook 缩略图展示目标内容。
        // 目录枚举不跟随链接，解析后是目录的话仍回退系统图标。
        var target = url
        if values.isSymbolicLink == true {
            target = url.resolvingSymlinksInPath()
        } else if values.isAliasFile == true {
            target = (try? URL(
                resolvingAliasFileAt: url,
                options: [.withoutUI, .withoutMounting]
            )) ?? url
        }
        if target.path(percentEncoded: false) != url.path(percentEncoded: false) {
            if (try? target.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                return nil
            }
        }

        let type = (try? target.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: target.pathExtension)
        guard let type, Self.supportsQuickLookThumbnail(type) else { return nil }

        let request = QLThumbnailGenerator.Request(
            fileAt: target,
            size: CGSize(width: size, height: size),
            scale: 2,
            representationTypes: .thumbnail
        )
        guard let representation = try? await QLThumbnailGenerator.shared
            .generateBestRepresentation(for: request) else {
            return nil
        }
        let base = Self.thumbnailImage(from: representation.cgImage, maxPointSize: size)
        guard isLink else { return base }
        // 位图合成必须在主线程（NSImage.lockFocus 的线程要求）
        return await MainActor.run { Self.aliasBadged(base, size: size) }
    }

    // MARK: - 「别名」角标合成（以系统文件夹软链接图标为唯一基准）

    /// 运行时从系统「文件夹软链接」图标提取的角标模板。
    ///
    /// 系统角标的真实构成是「浅灰白实心圆盘 + 盘内黑色弯箭头」；实测 CoreTypes 的
    /// AliasBadgeIcon.icns 只有「黑箭头 + 白描边」、没有圆盘（老式素材），直接缩放
    /// 会与系统角标明显不一致。因此按像素从系统图标原样提取：圆盘用几何圆重绘
    /// （颜色实测），箭头按「黑色-on-白色圆盘」的亮度关系反推 alpha 层，形状 100% 同款。
    /// 系统在不同图标尺寸下圆盘占比略有差异（实测 32px≈0.25、256px≈0.24），
    /// 所以按尺寸分别提取并缓存。
    @MainActor
    private struct AliasBadgeTemplate {
        /// 白圆盘在画布上的位置比例（y 向上）；整块像素模式下即覆盖层位置
        let discRect: NSRect
        /// 白圆盘实测颜色（浅灰白，约 RGB 229）
        let discColor: NSColor
        /// 覆盖层：整块像素模式为原样拷贝的系统角标像素（含圆盘与箭头）；
        /// 几何合成模式为「黑箭头 + 亮度反推 alpha」
        let overlayLayer: NSImage
        /// 覆盖层在画布上的位置比例（y 向上）
        let overlayRect: NSRect
        /// true = 整块像素模式（小尺寸专用：系统角标填满包围盒且不含文件夹像素，
        /// 原样拷贝即可与系统渲染逐像素一致，无需再画几何圆盘）
        let isFullPixel: Bool
    }

    /// 角标模板缓存（键为提取时的光栅边长）
    @MainActor
    private static var aliasBadgeTemplates: [Int: AliasBadgeTemplate] = [:]

    /// 系统「文件夹 + 别名角标」图标（首次合成时借临时软链接取得，随后复用）
    @MainActor
    private static var aliasBadgeSourceIcon: NSImage?

    /// 角标提取光栅边长下限，避免极小尺寸的测量噪声
    private static let minimumBadgeProbeSide = 16

    /// 兜底素材的基准位置：对 256pt 系统别名文件夹图标的白圆底实测值，
    /// 仅当运行时提取失败（系统行为变化等）时随 AliasBadgeIcon.icns 一起降级使用
    private static let aliasBadgeRect = NSRect(x: 0.023, y: 0.031, width: 0.238, height: 0.238)

    /// 兜底素材：CoreTypes 里的 AliasBadgeIcon.icns（无圆盘的老式箭头素材）
    @MainActor
    private struct AliasBadgeRenderer {
        let image: NSImage
        /// 素材可见部分在画布中的位置比例（运行时实测）
        let artworkRect: NSRect
    }

    @MainActor
    private static var aliasBadgeRenderer: AliasBadgeRenderer?

    /// 缩略图左下角贴「别名」角标：优先使用从系统文件夹软链接图标提取的同款角标，
    /// 与文件夹软链接的系统图标完全一致；提取失败时降级为 AliasBadgeIcon.icns 老式素材。
    @MainActor
    private static func aliasBadged(_ base: NSImage, size: CGFloat) -> NSImage {
        let composite = NSImage(size: NSSize(width: size, height: size))
        composite.lockFocus()
        base.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        let side = max(minimumBadgeProbeSide, Int(size.rounded()))
        if let template = aliasBadgeTemplate(for: side) {
            if template.isFullPixel {
                // 小尺寸：整块原样铺系统角标像素（含圆盘、箭头与原生边缘）
                template.overlayLayer.draw(in: NSRect(
                    x: template.overlayRect.origin.x * size,
                    y: template.overlayRect.origin.y * size,
                    width: template.overlayRect.width * size,
                    height: template.overlayRect.height * size
                ), from: .zero, operation: .sourceOver, fraction: 1)
            } else {
                // 白圆盘：几何圆 + 实测颜色。叠涂两次收紧抗锯齿边缘——系统角标的
                // 边缘是预渲染的硬边，单次填充会偏软一圈
                template.discColor.setFill()
                let discPath = NSBezierPath(ovalIn: NSRect(
                    x: template.discRect.origin.x * size,
                    y: template.discRect.origin.y * size,
                    width: template.discRect.width * size,
                    height: template.discRect.height * size
                ))
                discPath.fill()
                discPath.fill()
                // 黑色弯箭头：alpha 层按提取时的原位铺回
                template.overlayLayer.draw(in: NSRect(
                    x: template.overlayRect.origin.x * size,
                    y: template.overlayRect.origin.y * size,
                    width: template.overlayRect.width * size,
                    height: template.overlayRect.height * size
                ), from: .zero, operation: .sourceOver, fraction: 1)
            }
        } else {
            if aliasBadgeRenderer == nil {
                aliasBadgeRenderer = loadAliasBadgeRenderer()
            }
            guard let renderer = aliasBadgeRenderer else {
                composite.unlockFocus()
                return composite
            }
            // 兜底：老式素材等比缩放，可见圆底直径对齐基准直径、圆心对齐基准圆心
            let scale = aliasBadgeRect.width / renderer.artworkRect.width
            let drawSize = NSSize(width: size * scale, height: size * scale)
            let origin = NSPoint(
                x: aliasBadgeRect.midX * size - renderer.artworkRect.midX * drawSize.width,
                y: aliasBadgeRect.midY * size - renderer.artworkRect.midY * drawSize.height
            )
            renderer.image.draw(
                in: NSRect(origin: origin, size: drawSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        }
        composite.unlockFocus()
        return composite
    }

    /// 取指定边长下可用的角标模板；小尺寸像素太少提不出箭头时，用成倍放大的光栅
    /// 按比例换算（系统角标占比随尺寸变化平缓，小图标下该近似不可见）
    @MainActor
    private static func aliasBadgeTemplate(for side: Int) -> AliasBadgeTemplate? {
        if let cached = aliasBadgeTemplates[side] { return cached }
        if aliasBadgeSourceIcon == nil {
            aliasBadgeSourceIcon = loadAliasBadgeSourceIcon()
        }
        guard let icon = aliasBadgeSourceIcon else { return nil }
        var probeSide = side
        repeat {
            if let template = extractAliasBadgeTemplate(from: icon, side: probeSide) {
                aliasBadgeTemplates[side] = template
                return template
            }
            probeSide *= 2
        } while probeSide <= 64 && probeSide > side
        return nil
    }

    /// 借一个临时软链接取得系统的「文件夹 + 别名角标」图标（角标与目标内容无关）
    @MainActor
    private static func loadAliasBadgeSourceIcon() -> NSImage? {
        let manager = FileManager.default
        let link = manager.temporaryDirectory
            .appendingPathComponent("SwifileAliasBadgeProbe-\(UUID().uuidString)")
        do {
            try manager.createSymbolicLink(at: link, withDestinationURL: manager.temporaryDirectory)
        } catch {
            return nil
        }
        defer { try? manager.removeItem(at: link) }
        let icon = NSWorkspace.shared.icon(forFile: link.path)
        return (icon.copy() as? NSImage) ?? icon
    }

    /// 从系统文件夹软链接图标中提取角标：白盘几何参数 + 箭头 alpha 层
    @MainActor
    private static func extractAliasBadgeTemplate(from icon: NSImage, side: Int) -> AliasBadgeTemplate? {
        // 光栅化系统图标
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        guard let cg = rep.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let context else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 1) 白圆盘包围盒：左下区域内近中性的浅色像素（宽松阈值，含圆盘的渐变边缘）
        var minX = width, maxX = 0, minYTop = height, maxYTop = 0
        var found = false
        for yTop in height / 3..<height {
            for x in 0..<width / 2 {
                let i = (yTop * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2]), a = Int(pixels[i + 3])
                guard a > 200, r > 200, g > 200, b > 200, abs(r - b) < 60, abs(g - b) < 60 else { continue }
                found = true
                minX = min(minX, x); maxX = max(maxX, x)
                minYTop = min(minYTop, yTop); maxYTop = max(maxYTop, yTop)
            }
        }
        guard found else { return nil }
        let boxWidth = maxX - minX + 1
        let boxHeight = maxYTop - minYTop + 1
        // 圆盘宽高差过大说明检测被污染，放弃提取走兜底
        guard abs(boxWidth - boxHeight) < max(boxWidth, boxHeight) / 4 else { return nil }
        let centerX = Double(minX + maxX) / 2
        let centerYTop = Double(minYTop + maxYTop) / 2
        let radius = Double(boxWidth + boxHeight) / 4
        let radiusSquared = radius * radius

        // 2) 小尺寸下系统角标是填满包围盒的圆角小块：若包围盒内不含文件夹蓝色像素，
        //    整块原样拷贝系统像素（含原生抗锯齿边缘与箭头），与系统渲染逐像素一致
        var folderContaminated = false
        for yTop in minYTop...maxYTop {
            for x in minX...maxX {
                let i = (yTop * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2]), a = Int(pixels[i + 3])
                if a > 30, abs(r - b) >= 60 || abs(g - b) >= 60 {
                    folderContaminated = true
                    break
                }
            }
            if folderContaminated { break }
        }
        if !folderContaminated {
            var layer = [UInt8](repeating: 0, count: boxWidth * boxHeight * 4)
            for y in 0..<boxHeight {
                let sourceY = minYTop + y
                for x in 0..<boxWidth {
                    let si = (sourceY * width + minX + x) * 4
                    let di = (y * boxWidth + x) * 4
                    layer[di] = pixels[si]; layer[di + 1] = pixels[si + 1]
                    layer[di + 2] = pixels[si + 2]; layer[di + 3] = pixels[si + 3]
                }
            }
            if let layerContext = CGContext(
                data: &layer,
                width: boxWidth,
                height: boxHeight,
                bitsPerComponent: 8,
                bytesPerRow: boxWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let layerImage = layerContext.makeImage() {
                // 整块像素模式不画几何圆盘，盘色字段不参与绘制
                let rect = NSRect(
                    x: Double(minX) / Double(side),
                    y: Double(side - 1 - maxYTop) / Double(side),
                    width: Double(boxWidth) / Double(side),
                    height: Double(boxHeight) / Double(side)
                )
                return AliasBadgeTemplate(
                    discRect: rect,
                    discColor: NSColor(deviceRed: 229 / 255, green: 229 / 255, blue: 229 / 255, alpha: 1),
                    overlayLayer: NSImage(cgImage: layerImage, size: NSSize(width: boxWidth, height: boxHeight)),
                    overlayRect: rect,
                    isFullPixel: true
                )
            }
            // 建层失败则继续走几何合成
        }

        // 3) 统计盘色（避开箭头与边缘）与箭头核心亮度/颜色（箭头为中性深色像素）
        var discR = 0.0, discG = 0.0, discB = 0.0, discSamples = 0.0
        var darkPixels: [(lum: Int, r: Int, g: Int, b: Int)] = []
        for yTop in minYTop...maxYTop {
            for x in minX...maxX {
                let dx = Double(x) - centerX, dy = Double(yTop) - centerYTop
                guard dx * dx + dy * dy < radiusSquared * 0.96 else { continue }
                let i = (yTop * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                // 圆盘外的蓝色文件夹与其混合边缘不是中性色，借此排除
                guard abs(r - b) < 60, abs(g - b) < 60 else { continue }
                let lum = (r + g + b) / 3
                if lum < 160 {
                    darkPixels.append((lum, r, g, b))
                } else if lum > 210 {
                    discR += Double(r); discG += Double(g); discB += Double(b); discSamples += 1
                }
            }
        }
        // 16px 下箭头只剩两三个深色像素，守卫放宽到 2，保证小图标也用原尺寸提取
        guard darkPixels.count > 2, discSamples > 0 else { return nil }
        darkPixels.sort { $0.lum < $1.lum }
        let coreLum = Double(darkPixels[darkPixels.count / 20].lum)
        var arrowR = 0.0, arrowG = 0.0, arrowB = 0.0, arrowSamples = 0.0
        for pixel in darkPixels where Double(pixel.lum) <= coreLum + 10 {
            arrowR += Double(pixel.r); arrowG += Double(pixel.g); arrowB += Double(pixel.b)
            arrowSamples += 1
        }
        guard arrowSamples > 0 else { return nil }
        arrowR /= arrowSamples; arrowG /= arrowSamples; arrowB /= arrowSamples
        let whiteLum = (discR + discG + discB) / (3 * discSamples)
        let luminanceSpan = max(1, whiteLum - coreLum)

        // 4) 箭头 alpha 层：亮度越接近黑色越不透明（圆盘白色 → 全透明），覆盖盘 bbox 外扩 2px
        let margin = 2
        let layerX = max(0, minX - margin)
        let layerYTop = max(0, minYTop - margin)
        let layerWidth = min(width - layerX, boxWidth + margin * 2)
        let layerHeight = min(height - layerYTop, boxHeight + margin * 2)
        guard layerWidth > 0, layerHeight > 0 else { return nil }
        var layer = [UInt8](repeating: 0, count: layerWidth * layerHeight * 4)
        for y in 0..<layerHeight {
            let sourceY = layerYTop + y
            for x in 0..<layerWidth {
                let sourceX = layerX + x
                let dx = Double(sourceX) - centerX, dy = Double(sourceY) - centerYTop
                guard dx * dx + dy * dy < radiusSquared * 0.96 else { continue }
                let i = (sourceY * width + sourceX) * 4
                let r = Int(pixels[i]), b = Int(pixels[i + 2])
                guard abs(r - b) < 60, abs(Int(pixels[i + 1]) - b) < 60 else { continue }
                let lum = Double(r + Int(pixels[i + 1]) + b) / 3
                var alpha = (whiteLum - lum) / luminanceSpan
                alpha = min(1, max(0, alpha))
                guard alpha > 0.02 else { continue }
                let o = (y * layerWidth + x) * 4
                layer[o] = UInt8(arrowR); layer[o + 1] = UInt8(arrowG); layer[o + 2] = UInt8(arrowB)
                layer[o + 3] = UInt8(alpha * 255)
            }
        }
        guard let arrowContext = CGContext(
            data: &layer,
            width: layerWidth,
            height: layerHeight,
            bitsPerComponent: 8,
            bytesPerRow: layerWidth * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let arrowImage = arrowContext.makeImage() else { return nil }

        // 换算成画布比例（像素数组 y 向下 → NSImage y 向上）
        let sideDouble = Double(side)
        let discRect = NSRect(
            x: Double(minX) / sideDouble,
            y: Double(side - 1 - maxYTop) / sideDouble,
            width: Double(boxWidth) / sideDouble,
            height: Double(boxHeight) / sideDouble
        )
        let arrowRect = NSRect(
            x: Double(layerX) / sideDouble,
            y: Double(side - layerYTop - layerHeight) / sideDouble,
            width: Double(layerWidth) / sideDouble,
            height: Double(layerHeight) / sideDouble
        )
        return AliasBadgeTemplate(
            discRect: discRect,
            discColor: NSColor(deviceRed: discR / discSamples / 255,
                               green: discG / discSamples / 255,
                               blue: discB / discSamples / 255,
                               alpha: 1),
            overlayLayer: NSImage(cgImage: arrowImage, size: NSSize(width: layerWidth, height: layerHeight)),
            overlayRect: arrowRect,
            isFullPixel: false
        )
    }

    /// 加载官方角标素材并实测白圆底的位置
    @MainActor
    private static func loadAliasBadgeRenderer() -> AliasBadgeRenderer? {
        let bundle = URL(fileURLWithPath: "/System/Library/CoreServices/CoreTypes.bundle")
        guard let icns = Bundle(url: bundle)?.url(
            forResource: "AliasBadgeIcon",
            withExtension: "icns"
        ), let image = NSImage(contentsOfFile: icns.path) else {
            return nil
        }
        guard let artworkRect = measureWhiteCircle(of: image, at: 256) else { return nil }
        return AliasBadgeRenderer(image: image, artworkRect: artworkRect)
    }

    /// 渲染素材位图并返回白色圆底的包围盒（NSImage 坐标，y 向上）
    @MainActor
    private static func measureWhiteCircle(of image: NSImage, at side: CGFloat) -> NSRect? {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(side),
            pixelsHigh: Int(side),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        guard let cg = rep.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let context else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = width, maxX = 0, minY = height, maxY = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i + 3] > 240,
                   pixels[i] > 235, pixels[i + 1] > 235, pixels[i + 2] > 235 {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }
        guard maxX > minX, maxY > minY else { return nil }
        // 像素行自顶向下（y=0 是图顶部），换算成 NSImage 的 y 向上坐标
        return NSRect(
            x: Double(minX) / Double(width),
            y: 1 - Double(maxY) / Double(height),
            width: Double(maxX - minX) / Double(width),
            height: Double(maxY - minY) / Double(height)
        )
    }

    /// QuickLook 返回的位图保持原图比例。NSImage 的逻辑尺寸必须一起按比例设置，
    /// 否则 SwiftUI/NSImageView 会把缩略图横向或纵向拉满，和访达显示不一致。
    nonisolated static func thumbnailImage(
        from cgImage: CGImage,
        maxPointSize: CGFloat
    ) -> NSImage {
        let pixelWidth = CGFloat(cgImage.width)
        let pixelHeight = CGFloat(cgImage.height)
        guard pixelWidth > 0, pixelHeight > 0 else {
            return NSImage(cgImage: cgImage, size: NSSize(width: maxPointSize, height: maxPointSize))
        }
        let scale = min(maxPointSize / pixelWidth, maxPointSize / pixelHeight)
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: pixelWidth * scale, height: pixelHeight * scale)
        )
    }

    nonisolated private static func supportsQuickLookThumbnail(_ type: UTType) -> Bool {
        type.conforms(to: .image)
            || type.conforms(to: .pdf)
            || type.conforms(to: .movie)
            || type.conforms(to: .audio)
            || type.conforms(to: .text)
            || type.conforms(to: .spreadsheet)
            || type.conforms(to: .presentation)
            || type.conforms(to: .compositeContent)
    }

    nonisolated static func makeKey(
        path: String,
        size: CGFloat,
        version: Date? = nil,
        fileSize: Int64? = nil
    ) -> IconCacheKey {
        IconCacheKey(
            path: path.precomposedStringWithCanonicalMapping,
            pixelSize: Int((size * 2).rounded()),
            version: version?.timeIntervalSince1970,
            fileSize: fileSize
        )
    }

    nonisolated private static func path(_ path: String, matches prefixes: Set<String>) -> Bool {
        let normalized = IconCacheStore.trimTrailingSlash(path)
        return prefixes.contains(normalized) || prefixes.contains { prefix in
            prefix == "/" || normalized.hasPrefix(prefix + "/")
        }
    }

    /// 获取全局图标加载许可。许可交接不降低 activeLoadCount，保证并发上限恒定。
    private func acquireLoadPermit(priority: RequestPriority) async {
        if activeLoadCount < maximumConcurrentLoads {
            activeLoadCount += 1
            return
        }

        await withCheckedContinuation { continuation in
            switch priority {
            case .foreground:
                foregroundWaiters.append(continuation)
            case .background:
                backgroundWaiters.append(continuation)
            }
        }
    }

    private func releaseLoadPermit() {
        if !foregroundWaiters.isEmpty {
            // 最新交互产生的请求最有价值；旧窗格遗留请求放到队列尾部慢慢完成。
            foregroundWaiters.removeLast().resume()
        } else if !backgroundWaiters.isEmpty {
            backgroundWaiters.removeFirst().resume()
        } else {
            activeLoadCount -= 1
        }
    }
}
