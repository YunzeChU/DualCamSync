import Foundation

/// 三键和视频画布只在这里定位。画布坐标从左上角起算，写入器仍使用归一化构图。
struct CaptureControlLayout: Equatable {
    static let shutterDiameter: CGFloat = 84
    static let shutterRingSize: CGFloat = 68
    static let shutterStroke: CGFloat = 4
    static let shutterOuterRadius = (shutterRingSize + shutterStroke) / 2
    static let buttonDiameter: CGFloat = 48
    static let targetHalfSize: CGFloat = 22
    static func bottomOffset(_ inset: CGFloat) -> CGFloat { max(46, inset + 12) }
    static func sideOffset(_ inset: CGFloat) -> CGFloat { max(18, inset) }

    let landscape: Bool
    let canvas: CGRect
    let shutter: CGPoint
    let function: CGPoint
    let settings: CGPoint

    init(size: CGSize, bottomInset: CGFloat = 0, rightInset: CGFloat = 0) {
        landscape = size.width > size.height
        let ratio: CGFloat = landscape ? 16 / 9 : 9 / 16
        let width = min(size.width, size.height * ratio)
        let height = width / ratio
        canvas = CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                        width: width, height: height)
        let radius = Self.shutterDiameter / 2
        if landscape {
            let x = size.width - Self.sideOffset(rightInset) - radius
            let y = max(28, bottomInset + 4) + Self.buttonDiameter / 2
            shutter = CGPoint(x: x, y: size.height / 2)
            function = CGPoint(x: x, y: y)
            settings = CGPoint(x: x, y: size.height - y)
        } else {
            let y = size.height - Self.bottomOffset(bottomInset) - radius
            let delta = radius + 40 + Self.buttonDiameter / 2
            shutter = CGPoint(x: size.width / 2, y: y)
            function = CGPoint(x: size.width / 2 - delta, y: y)
            settings = CGPoint(x: size.width / 2 + delta, y: y)
        }
    }

    func center(of framing: PiPFraming) -> CGPoint {
        CGPoint(x: canvas.minX + framing.composition.center.x * canvas.width,
                y: canvas.minY + framing.composition.center.y * canvas.height)
    }

    /// 拖动期间不做避让。松手、换方向、应用预设和开录时，给小窗中心留下 44 × 44 pt，
    /// 不缩小窗口，不改主副顺序。隐藏侧键后仍采用原边界，避免显隐控件使成片跳动。
    func settled(_ proposed: PiPFraming) -> PiPFraming {
        guard proposed.isValid, canvas.width.isFinite, canvas.height.isFinite,
              canvas.width > 0, canvas.height > 0 else { return proposed }
        var result = proposed.clamped(in: canvas.size)
        let initial = center(of: result)
        // u 沿着三键连线，v 垂直于它。三键共线，其避让区域的并集在每个 u 上都是一个区间。
        func along(_ p: CGPoint) -> CGFloat { landscape ? p.y : p.x }
        func across(_ p: CGPoint) -> CGFloat { landscape ? p.x : p.y }
        let u0 = along(initial)
        let v0 = across(initial)
        let row = across(shutter)
        let half = Self.targetHalfSize
        let window = result.composition.rect(in: canvas.size)
        // 先保护所有按钮的触控区。小窗接近快门时，再按真实轮廓留出 8 pt 的视觉距离。
        // 超过一个快门直径后逐渐回到仅保护中心的规则，避免大窗牺牲构图空间。
        let shutterRadius = Self.shutterDiameter / 2 + 1
        let sideRadius = Self.buttonDiameter / 2 + 1
        var zones: [(position: CGFloat, radius: CGFloat, halfU: CGFloat, halfV: CGFloat)] = [
            (along(shutter), shutterRadius, half, half),
            (along(function), sideRadius, half, half),
            (along(settings), sideRadius, half, half)
        ]
        let longest = max(window.width, window.height)
        let weight = min(1, max(0, (Self.shutterDiameter + 16 - longest) / 16))
        if weight > 0 {
            let corner = result.composition.cornerRadius(for: window.size)
            let halfU = (landscape ? window.height : window.width) / 2 - corner
            let halfV = (landscape ? window.width : window.height) / 2 - corner
            let radius = Self.shutterOuterRadius + 8 + corner
            zones.append((along(shutter), shutterRadius + weight * (radius - shutterRadius),
                          half + weight * (halfU - half), half + weight * (halfV - half)))
        }

        // 将按钮半径外扩 1 pt 留出误差，再计算圆与 44 pt 操作方框相切的精确位置。
        func exclusion(at u: CGFloat) -> CGFloat {
            var span: CGFloat = 0
            for (position, radius, halfU, halfV) in zones {
                let dx = max(0, abs(u - position) - halfU)
                if dx < radius - 0.000001 {
                    span = max(span, halfV + sqrt(radius * radius - dx * dx))
                }
            }
            return span
        }
        guard abs(v0 - row) + 0.000001 < exclusion(at: u0) else { return result }

        let marginX = min(canvas.width / 2, window.width / 2 + PiPComposition.edgeInset)
        let marginY = min(canvas.height / 2, window.height / 2 + PiPComposition.edgeInset)
        let low = CGPoint(x: canvas.minX + marginX, y: canvas.minY + marginY)
        let high = CGPoint(x: canvas.maxX - marginX, y: canvas.maxY - marginY)
        let minU = along(low), maxU = along(high)
        let minV = across(low), maxV = across(high)
        var bestDistance = CGFloat.infinity
        var best = initial

        func consider(_ u: CGFloat) {
            guard u >= minU, u <= maxU, abs(u - u0) < bestDistance else { return }
            let span = exclusion(at: u)
            func candidate(_ v: CGFloat) {
                guard v >= minV, v <= maxV else { return }
                let distance = hypot(u - u0, v - v0)
                if distance + 0.000001 < bestDistance {
                    bestDistance = distance
                    best = landscape ? CGPoint(x: v, y: u) : CGPoint(x: u, y: v)
                }
            }
            if abs(v0 - row) >= span {
                candidate(v0)
            } else {
                candidate(row - span)
                candidate(row + span)
            }
        }

        // 先试正向、画布边界及按钮两侧的切点，再在剩余可能更近的范围按半点搜索。
        // 正常位置在上面的 guard 直接返回，拖动帧和视频合成均不执行这段搜索。
        consider(u0)
        consider(minU)
        consider(maxU)
        for (position, radius, halfU, _) in zones {
            consider(position - radius - halfU)
            consider(position + radius + halfU)
        }
        let lower = max(minU, u0 - bestDistance)
        let upper = min(maxU, u0 + bestDistance)
        for u in stride(from: lower, through: upper, by: 0.5) { consider(u) }
        guard bestDistance.isFinite else { return result }
        result.composition.center = CGPoint(x: (best.x - canvas.minX) / canvas.width,
                                             y: (best.y - canvas.minY) / canvas.height)
        return result.clamped(in: canvas.size)
    }

    /// 仅映射当前屏幕使用的副本。预设存储仍保留原构图，换回原方向可以重新应用。
    func adapted(_ item: ShootingPreset) -> ShootingPreset {
        let c = item.configuration
        guard c.layout == .pictureInPicture, c.isValid else { return item }
        let adjusted = settled(c.framing)
        guard adjusted != c.framing else { return item }
        let configuration = ShootingConfiguration(cameraAID: c.cameraAID, cameraBID: c.cameraBID,
            preset: c.preset, layout: c.layout, mode: c.mode, hdr: c.hdr, spatialAudio: c.spatialAudio,
            stabilizeA: c.stabilizeA, stabilizeB: c.stabilizeB, framing: adjusted)
        return ShootingPreset(id: item.id, name: item.name, configuration: configuration)
    }
}
