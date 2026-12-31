import UIKit

/// 画布、快门及模式栏共用窗口坐标。快门在画内、模式栏在画外，显隐控件不改变取景。
struct CaptureControlLayout: Equatable {
    static let shutterDiameter: CGFloat = 84
    static let shutterRingSize: CGFloat = 77
    static let shutterStroke: CGFloat = 3
    static let shutterOuterRadius = (shutterRingSize + shutterStroke) / 2
    static let shutterGap: CGFloat = 16
    static let buttonDiameter: CGFloat = 48
    static let barDepth: CGFloat = 60
    static let targetHalfSize: CGFloat = 22

    let landscape: Bool
    let canvas: CGRect
    let shutter: CGPoint
    let controlsFrame: CGRect
    let function: CGPoint
    let modeFrame: CGRect
    let swap: CGPoint

    init(size: CGSize, insets: UIEdgeInsets) {
        self.init(size: size, bottomInset: insets.bottom, rightInset: insets.right,
                  topInset: insets.top, leftInset: insets.left)
    }

    init(size: CGSize, bottomInset: CGFloat = 0, rightInset: CGFloat = 0,
         topInset: CGFloat = 0, leftInset: CGFloat = 0) {
        func length(_ value: CGFloat) -> CGFloat { value.isFinite ? max(0, value) : 0 }
        let width = length(size.width), height = length(size.height)
        let x = min(width, length(leftInset)), y = min(height, length(topInset))
        let safe = CGRect(x: x, y: y, width: max(0, width - x - length(rightInset)),
                          height: max(0, height - y - length(bottomInset)))
        let horizontal = width > height
        landscape = horizontal
        let cross = horizontal ? safe.height : safe.width
        let axis = horizontal ? safe.width : safe.height
        let depth = min(Self.barDepth, axis)
        let long = min(axis - depth, cross * 16 / 9)
        let short = long * 9 / 16
        let start = (axis - depth - long) / 2
        let centerInset = min(long / 2, Self.shutterOuterRadius + Self.shutterGap)
        // 横竖屏仅交换长短轴；不对称刘海或灵动岛安全区也只从各自边缘扣一次。
        func frame(_ u: CGFloat, _ v: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            horizontal ? CGRect(x: x + v, y: y + u, width: h, height: w)
                       : CGRect(x: x + u, y: y + v, width: w, height: h)
        }
        func point(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            horizontal ? CGPoint(x: x + v, y: y + u) : CGPoint(x: x + u, y: y + v)
        }
        canvas = frame((cross - short) / 2, start, short, long)
        shutter = point(cross / 2, start + long - centerInset)
        controlsFrame = frame(0, start + long, cross, depth)
        let side = Self.buttonDiameter
        let inset = min(32, max(8, (cross - 304) / 2))
        let row = start + long + depth / 2
        let margin = min(cross / 2, side / 2 + inset)
        function = point(margin, row)
        swap = point(cross - margin, row)
        let span = min(horizontal ? 120 : 188, max(0, cross - 2 * (inset + side + 8)))
        modeFrame = frame((cross - span) / 2, row - side / 2, span, side)
    }

    func overlay(avoiding framing: PiPFraming?, recording: Bool, pending: Bool) -> CaptureOverlayLayout {
        CaptureOverlayLayout(controls: self, framing: framing, recording: recording, hasPending: pending)
    }

    func center(of framing: PiPFraming) -> CGPoint {
        CGPoint(x: canvas.minX + framing.composition.center.x * canvas.width,
                y: canvas.minY + framing.composition.center.y * canvas.height)
    }

    /// 拖动时原样跟手，结束后按小窗实际圆角轮廓与快门相切。侧键已在画外。
    /// 大窗也与快门外沿保持 8 pt 间距，且中心始终留出 44 × 44 pt 单指操作区。
    func settled(_ proposed: PiPFraming) -> PiPFraming {
        guard proposed.isValid, canvas.width > 0, canvas.height > 0 else { return proposed }
        var result = proposed.clamped(in: canvas.size)
        let initial = center(of: result)
        func along(_ p: CGPoint) -> CGFloat { landscape ? p.y : p.x }
        func across(_ p: CGPoint) -> CGFloat { landscape ? p.x : p.y }
        let u0 = along(initial)
        let v0 = across(initial)
        let row = across(shutter)
        let half = Self.targetHalfSize
        let window = result.composition.rect(in: canvas.size)
        let corner = result.composition.cornerRadius(for: window.size)
        let halfU = (landscape ? window.height : window.width) / 2 - corner
        let halfV = (landscape ? window.width : window.height) / 2 - corner
        let zones: [(position: CGFloat, radius: CGFloat, halfU: CGFloat, halfV: CGFloat)] = [
            (along(shutter), Self.shutterDiameter / 2 + 1, half, half),
            (along(shutter), Self.shutterOuterRadius + 8 + corner, halfU, halfV)
        ]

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

/// 只调整浮在画面上的控件。小窗位置始终来自实际构图，绝不为了腾出文字位置挪动成片。
struct CaptureOverlayLayout {
    let primary: CGRect
    let settings: CGRect
    let pending: CGRect
    let meter: CGRect
    let storage: CGRect

    init(controls: CaptureControlLayout, framing: PiPFraming?, recording: Bool, hasPending: Bool) {
        let canvas = controls.canvas
        let bounds = canvas.insetBy(dx: min(10, canvas.width / 2), dy: min(5, canvas.height / 2))
        let diameter = CaptureControlLayout.shutterDiameter
        let shutter = CGRect(x: controls.shutter.x - diameter / 2, y: controls.shutter.y - diameter / 2,
                             width: diameter, height: diameter)
        var occupied = [shutter]
        if let framing {
            let pip = framing.composition.rect(in: canvas.size)
            occupied.append(pip.offsetBy(dx: canvas.minX, dy: canvas.minY))
        }

        // 只检查相邻边和目标位置。优先留在原行，空间不够再换行。
        func place(_ width: CGFloat, _ height: CGFloat, minimum: CGFloat = 88,
                   x: CGFloat, y: CGFloat) -> CGRect {
            let h = min(height, bounds.height)
            var ys: [CGFloat] = [y, bounds.minY, bounds.maxY - h]
            for rect in occupied {
                ys.append(rect.maxY + 6)
                ys.append(rect.minY - h - 6)
            }
            let full = min(width, bounds.width)
            let narrow = min(full, minimum)
            for w in full == narrow ? [full] : [full, narrow] {
                let target = min(max(x + (width - w) / 2, bounds.minX), bounds.maxX - w)
                var xs: [CGFloat] = [target, bounds.minX, bounds.maxX - w]
                for rect in occupied {
                    xs.append(rect.maxX + 6)
                    xs.append(rect.minX - w - 6)
                }
                var nearest: CGRect?
                var distance = CGFloat.infinity
                for top in ys where top >= bounds.minY && top <= bounds.maxY - h {
                    for left in xs where left >= bounds.minX && left <= bounds.maxX - w {
                        let cost = abs(top - y) * 3 + abs(left - target)
                        guard cost < distance else { continue }
                        let candidate = CGRect(x: left, y: top, width: w, height: h)
                        let hit = candidate.insetBy(dx: -4, dy: -4)
                        guard !occupied.contains(where: { $0.intersects(hit) }) else { continue }
                        nearest = candidate
                        distance = cost
                    }
                }
                if let nearest {
                    occupied.append(nearest)
                    return nearest
                }
            }
            return .zero
        }

        let top = bounds.minY
        primary = place(112, 44, x: recording ? canvas.midX - 56 : bounds.minX, y: top)
        settings = place(44, 44, x: bounds.maxX - 44, y: top)
        let tray = hasPending ? place(112, 44, x: bounds.minX, y: top + 50) : .zero
        pending = hasPending && tray.isEmpty ? place(44, 44, x: bounds.minX, y: top + 50) : tray
        let audio = place(114, 52, x: bounds.maxX - 114, y: top + 50)
        meter = audio.isEmpty ? place(44, 44, x: bounds.maxX - 44, y: top + 50) : audio
        let bottom = controls.landscape ? bounds.maxY : shutter.minY - 6
        let full = place(142, 48, x: bounds.minX, y: bottom - 48)
        storage = full.isEmpty ? place(44, 30, x: bounds.minX, y: bottom - 30) : full
    }
}
