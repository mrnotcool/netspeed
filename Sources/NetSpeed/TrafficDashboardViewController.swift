import AppKit

private enum DashboardMetrics {
    static let width: CGFloat = 304
    static let height: CGFloat = 516
    static let panelSize = NSSize(width: width, height: height)
    static let outerHorizontalInset: CGFloat = 10
    static let contentWidth: CGFloat = width - outerHorizontalInset * 2   // 284pt (includes 4pt hover bleed)
    static let innerHorizontalInset: CGFloat = 4                         // aligns text/icons/chart to 14pt outer margin
    static let innerContentWidth: CGFloat = contentWidth - innerHorizontalInset * 2 // 276pt

    // Unified row metrics shared by ranking & realtime sections
    static let rowHeight: CGFloat = 28
    static let rowSpacing: CGFloat = 2                                   // uniform 30pt pitch everywhere
    static let rowIconSize: CGFloat = 20
    static let rowIconCornerRadius: CGFloat = 5

    static let todayRankingLimit = 5
    static let monthRankingLimit = 11
    static let realtimeLimit = 5

    static let chartHeight: CGFloat = 84
    static let cornerRadius: CGFloat = 22                                // macOS 26 Liquid Glass popover radius
    static let rowHoverCornerRadius: CGFloat = 10                        // concentric: ~22 - 12pt
    static let accent = NSColor(calibratedRed: 0.02, green: 0.72, blue: 0.84, alpha: 1)
    static let accentTop = NSColor(calibratedRed: 0.14, green: 0.82, blue: 0.93, alpha: 1)
    static let accentBottom = NSColor(calibratedRed: 0.00, green: 0.65, blue: 0.79, alpha: 1)
}

private enum DashboardPalette {
    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func barTrack(_ appearance: NSAppearance) -> NSColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.11)
            : NSColor.black.withAlphaComponent(0.065)
    }

    static func barFill(_ appearance: NSAppearance, isTop: Bool) -> NSColor {
        if isTop {
            return DashboardMetrics.accent.withAlphaComponent(isDark(appearance) ? 0.92 : 0.84)
        }
        return DashboardMetrics.accent.withAlphaComponent(isDark(appearance) ? 0.56 : 0.50)
    }

    static func rowHover(_ appearance: NSAppearance) -> NSColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.10)
            : NSColor.black.withAlphaComponent(0.055)
    }

    static func hairline(_ appearance: NSAppearance) -> NSColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.12)
            : NSColor.black.withAlphaComponent(0.085)
    }

    static func chartGridLine(_ appearance: NSAppearance) -> NSColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.10)
    }

    static func chartAxisLabel(_ appearance: NSAppearance) -> NSColor {
        isDark(appearance)
            ? NSColor.white.withAlphaComponent(0.46)
            : NSColor.black.withAlphaComponent(0.38)
    }

    static func chartEmptyDot(_ appearance: NSAppearance) -> NSColor {
        DashboardMetrics.accent.withAlphaComponent(isDark(appearance) ? 0.25 : 0.24)
    }
}

final class TrafficDashboardViewController: NSViewController {
    static let panelSize = DashboardMetrics.panelSize

    private let monitor: AppNetworkMonitor
    private var selectedRange: TrafficRange = .today

    private let rankingRows = (0..<DashboardMetrics.monthRankingLimit).map { _ in TrafficRankingRowView() }
    private let realtimeRows = (0..<DashboardMetrics.realtimeLimit).map { _ in RealtimeTrafficRowView() }
    private let chartView = TrafficBarChartView()
    private let rankingTotalLabel = NSTextField(labelWithString: "")
    private let realtimeDivider = SoftDividerView()
    private let realtimeHeaderView = NSView()
    private let realtimeStack = NSStackView()
    private let rankingStack = NSStackView()

    private let detailPopover = NSPopover()
    private let detailViewController = ProcessBreakdownPopoverViewController()
    private var selectedDetailTarget: (isRealtime: Bool, id: String, row: NSView)?
    private var latestRealtime: [AppSpeedInfo] = []
    private var latestRanking: [AppTrafficInfo] = []

    private lazy var rangeControl = SurgeSegmentedControl(labels: ["今日", "本月"], selectedSegment: 0)

    init(monitor: AppNetworkMonitor = .shared) {
        self.monitor = monitor
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let surface = NativeLiquidGlassSurface.make(
            frame: NSRect(origin: .zero, size: DashboardMetrics.panelSize),
            cornerRadius: DashboardMetrics.cornerRadius
        )
        view = surface.rootView
        buildInterface(in: surface.contentView)
    }

    private func buildInterface(in hostView: NSView) {
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 0
        content.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(content)

        // 1. 流量图表模块
        let trafficHeader = makeInsetContainer(height: 24)
        let trafficTitle = makeHeaderTitle("流量")
        rangeControl.translatesAutoresizingMaskIntoConstraints = false
        rangeControl.target = self
        rangeControl.action = #selector(rangeDidChange)

        trafficHeader.addSubview(trafficTitle)
        trafficHeader.addSubview(rangeControl)
        NSLayoutConstraint.activate([
            trafficTitle.leadingAnchor.constraint(equalTo: trafficHeader.leadingAnchor, constant: DashboardMetrics.innerHorizontalInset),
            trafficTitle.centerYAnchor.constraint(equalTo: trafficHeader.centerYAnchor),
            rangeControl.trailingAnchor.constraint(equalTo: trafficHeader.trailingAnchor, constant: -DashboardMetrics.innerHorizontalInset),
            rangeControl.centerYAnchor.constraint(equalTo: trafficHeader.centerYAnchor),
            rangeControl.widthAnchor.constraint(equalToConstant: 96),
            rangeControl.heightAnchor.constraint(equalToConstant: 22),
        ])
        content.addArrangedSubview(trafficHeader)
        content.setCustomSpacing(8, after: trafficHeader)

        let chartContainer = makeInsetContainer(height: DashboardMetrics.chartHeight)
        chartView.translatesAutoresizingMaskIntoConstraints = false
        chartContainer.addSubview(chartView)
        NSLayoutConstraint.activate([
            chartView.leadingAnchor.constraint(equalTo: chartContainer.leadingAnchor, constant: DashboardMetrics.innerHorizontalInset),
            chartView.trailingAnchor.constraint(equalTo: chartContainer.trailingAnchor, constant: -DashboardMetrics.innerHorizontalInset),
            chartView.topAnchor.constraint(equalTo: chartContainer.topAnchor),
            chartView.bottomAnchor.constraint(equalTo: chartContainer.bottomAnchor),
        ])
        content.addArrangedSubview(chartContainer)
        content.setCustomSpacing(16, after: chartContainer)

        // 2. 进程与应用（今日 Top 5 / 本月 Top 11）
        let rankingHeader = makeInsetContainer(height: 15)
        let rankingTitle = makeSectionTitle("进程与应用")
        rankingTotalLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        rankingTotalLabel.textColor = .secondaryLabelColor
        rankingTotalLabel.alignment = .right
        rankingTotalLabel.translatesAutoresizingMaskIntoConstraints = false

        rankingHeader.addSubview(rankingTitle)
        rankingHeader.addSubview(rankingTotalLabel)
        NSLayoutConstraint.activate([
            rankingTitle.leadingAnchor.constraint(equalTo: rankingHeader.leadingAnchor, constant: DashboardMetrics.innerHorizontalInset),
            rankingTitle.centerYAnchor.constraint(equalTo: rankingHeader.centerYAnchor),
            rankingTotalLabel.trailingAnchor.constraint(equalTo: rankingHeader.trailingAnchor, constant: -DashboardMetrics.innerHorizontalInset),
            rankingTotalLabel.centerYAnchor.constraint(equalTo: rankingHeader.centerYAnchor),
        ])
        content.addArrangedSubview(rankingHeader)
        content.setCustomSpacing(6, after: rankingHeader)

        rankingStack.orientation = .vertical
        rankingStack.alignment = .leading
        rankingStack.spacing = DashboardMetrics.rowSpacing
        rankingStack.translatesAutoresizingMaskIntoConstraints = false
        for row in rankingRows {
            rankingStack.addArrangedSubview(row)
            row.onClick = { [weak self, weak row] info in
                guard let self, let row, let info else { return }
                self.toggleDetailPopover(forID: info.id, isRealtime: false, anchorView: row)
            }
        }
        content.addArrangedSubview(rankingStack)
        content.setCustomSpacing(8, after: rankingStack)

        // 3. 分割线 + 实时进程（仅在“今日”模式显示）
        let dividerContainer = makeInsetContainer(height: 1)
        realtimeDivider.translatesAutoresizingMaskIntoConstraints = false
        dividerContainer.addSubview(realtimeDivider)
        NSLayoutConstraint.activate([
            realtimeDivider.leadingAnchor.constraint(equalTo: dividerContainer.leadingAnchor, constant: DashboardMetrics.innerHorizontalInset),
            realtimeDivider.trailingAnchor.constraint(equalTo: dividerContainer.trailingAnchor, constant: -DashboardMetrics.innerHorizontalInset),
            realtimeDivider.centerYAnchor.constraint(equalTo: dividerContainer.centerYAnchor),
            realtimeDivider.heightAnchor.constraint(equalToConstant: 0.5),
        ])
        content.addArrangedSubview(dividerContainer)
        content.setCustomSpacing(9, after: dividerContainer)
        realtimeDivider.superview?.isHidden = false

        realtimeHeaderView.translatesAutoresizingMaskIntoConstraints = false
        let realtimeTitle = makeSectionTitle("实时进程")
        realtimeHeaderView.addSubview(realtimeTitle)
        NSLayoutConstraint.activate([
            realtimeHeaderView.widthAnchor.constraint(equalToConstant: DashboardMetrics.contentWidth),
            realtimeHeaderView.heightAnchor.constraint(equalToConstant: 15),
            realtimeTitle.leadingAnchor.constraint(equalTo: realtimeHeaderView.leadingAnchor, constant: DashboardMetrics.innerHorizontalInset),
            realtimeTitle.centerYAnchor.constraint(equalTo: realtimeHeaderView.centerYAnchor),
        ])
        content.addArrangedSubview(realtimeHeaderView)
        content.setCustomSpacing(6, after: realtimeHeaderView)

        realtimeStack.orientation = .vertical
        realtimeStack.alignment = .leading
        realtimeStack.spacing = DashboardMetrics.rowSpacing
        realtimeStack.translatesAutoresizingMaskIntoConstraints = false
        for row in realtimeRows {
            realtimeStack.addArrangedSubview(row)
            row.onClick = { [weak self, weak row] info in
                guard let self, let row, let info else { return }
                self.toggleDetailPopover(forID: info.id, isRealtime: true, anchorView: row)
            }
        }
        content.addArrangedSubview(realtimeStack)

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: hostView.leadingAnchor, constant: DashboardMetrics.outerHorizontalInset),
            content.trailingAnchor.constraint(equalTo: hostView.trailingAnchor, constant: -DashboardMetrics.outerHorizontalInset),
            content.topAnchor.constraint(equalTo: hostView.topAnchor, constant: 16),
            content.bottomAnchor.constraint(lessThanOrEqualTo: hostView.bottomAnchor, constant: -12),
        ])

        detailPopover.behavior = .semitransient
        detailPopover.contentViewController = detailViewController
        detailPopover.animates = true

        updateContent()
    }

    func dismissDetailPopover() {
        if detailPopover.isShown {
            detailPopover.performClose(nil)
        }
        selectedDetailTarget = nil
    }

    func ownsWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return detailPopover.isShown && detailPopover.contentViewController?.view.window === window
    }

    private func toggleDetailPopover(forID id: String, isRealtime: Bool, anchorView: NSView) {
        if detailPopover.isShown,
           let target = selectedDetailTarget,
           target.id == id,
           target.isRealtime == isRealtime {
            dismissDetailPopover()
            return
        }

        guard hasInspectableDetails(id: id, isRealtime: isRealtime) else {
            dismissDetailPopover()
            return
        }

        selectedDetailTarget = (isRealtime: isRealtime, id: id, row: anchorView)
        refreshDetailPopoverContent()
        detailPopover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxX)
    }

    private func hasInspectableDetails(id: String, isRealtime: Bool) -> Bool {
        if isRealtime {
            guard let info = latestRealtime.first(where: { $0.id == id }) else { return false }
            return Self.shouldShowBreakdown(parentName: info.name, childNames: info.children.map(\.name))
        }
        guard let info = latestRanking.first(where: { $0.id == id }) else { return false }
        return Self.shouldShowBreakdown(parentName: info.name, childNames: info.children.map(\.name))
    }

    private func refreshDetailPopoverContent() {
        guard let target = selectedDetailTarget else { return }
        if target.isRealtime {
            guard let info = latestRealtime.first(where: { $0.id == target.id }) else {
                dismissDetailPopover()
                return
            }
            let items = info.children.map { ($0.name, ByteFormatter.speed($0.bytesPerSec)) }
            detailViewController.update(title: info.name, icon: info.icon, items: items)
        } else {
            guard let info = latestRanking.first(where: { $0.id == target.id }) else {
                dismissDetailPopover()
                return
            }
            let total = Double(max(info.totalBytes, 1))
            let items = info.children.map { child -> (String, String) in
                let share = Double(child.totalBytes) / total
                let formatted = ByteFormatter.bytes(child.totalBytes)
                if info.children.count > 1 && share >= 0.01 {
                    return (child.name, String(format: "%@  %.0f%%", formatted, share * 100))
                }
                return (child.name, formatted)
            }
            detailViewController.update(title: info.name, icon: info.icon, items: items)
        }
    }

    static func shouldShowBreakdown(parentName: String, childNames: [String]) -> Bool {
        if childNames.count > 1 { return true }
        guard let only = childNames.first else { return false }
        return only.caseInsensitiveCompare(parentName) != .orderedSame
    }

    func updateContent() {
        guard isViewLoaded else { return }

        let isMonth = selectedRange == .month
        let rankingLimit = isMonth ? DashboardMetrics.monthRankingLimit : DashboardMetrics.todayRankingLimit

        // Month mode hides realtime section completely and expands ranking list.
        realtimeDivider.superview?.isHidden = isMonth
        realtimeHeaderView.isHidden = isMonth
        realtimeStack.isHidden = isMonth

        let totalBytes = monitor.totalTraffic(range: selectedRange)
        rankingTotalLabel.stringValue = totalBytes > 0 ? ByteFormatter.bytes(totalBytes) : ""

        let ranking = monitor.topTrafficApps(range: selectedRange, limit: rankingLimit)
        latestRanking = ranking
        let maximum = ranking.first?.totalBytes ?? 0
        for (index, row) in rankingRows.enumerated() {
            if index < ranking.count {
                row.isHidden = false
                row.update(info: ranking[index], maximumBytes: maximum, isTop: index == 0)
            } else if index < rankingLimit && !isMonth {
                row.isHidden = false
                row.update(info: nil, maximumBytes: 0, isTop: false)
            } else {
                row.isHidden = true
                row.update(info: nil, maximumBytes: 0, isTop: false)
            }
        }

        if !isMonth {
            let realtime = monitor.topRealtimeApps(limit: DashboardMetrics.realtimeLimit)
            latestRealtime = realtime
            for (index, row) in realtimeRows.enumerated() {
                row.update(info: index < realtime.count ? realtime[index] : nil)
            }
        } else {
            latestRealtime = []
        }

        chartView.update(points: monitor.trafficChartPoints(range: selectedRange), range: selectedRange)

        if detailPopover.isShown {
            refreshDetailPopoverContent()
        }
    }

    @objc private func rangeDidChange() {
        selectedRange = rangeControl.selectedSegment == 0 ? .today : .month
        dismissDetailPopover()
        updateContent()
    }

    private func makeInsetContainer(height: CGFloat) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: DashboardMetrics.contentWidth),
            container.heightAnchor.constraint(equalToConstant: height),
        ])
        return container
    }

    private func makeHeaderTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func makeSectionTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }
}

private enum NativeLiquidGlassSurface {
    struct Result {
        let rootView: NSView
        let contentView: NSView
    }

    /// Uses macOS 26+ native `NSGlassEffectView` at runtime when available (keeping
    /// compatibility with older SDKs and macOS 11–15 via a continuous-squircle fallback).
    static func make(frame: NSRect, cornerRadius: CGFloat) -> Result {
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
           let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            let glassView = glassClass.init(frame: frame)
            glassView.wantsLayer = true
            glassView.autoresizingMask = [.width, .height]

            if glassView.responds(to: NSSelectorFromString("setCornerRadius:")) {
                glassView.setValue(cornerRadius, forKey: "cornerRadius")
            }
            if glassView.responds(to: NSSelectorFromString("setStyle:")) {
                glassView.setValue(0, forKey: "style")
            }

            let contentContainer = NSView(frame: glassView.bounds)
            contentContainer.autoresizingMask = [.width, .height]
            contentContainer.wantsLayer = true
            if glassView.responds(to: NSSelectorFromString("setContentView:")) {
                glassView.setValue(contentContainer, forKey: "contentView")
                return Result(rootView: glassView, contentView: contentContainer)
            }
            glassView.addSubview(contentContainer)
            return Result(rootView: glassView, contentView: contentContainer)
        }

        let fallback = LegacyGlassBackgroundView(frame: frame, cornerRadius: cornerRadius)
        return Result(rootView: fallback, contentView: fallback)
    }
}

private final class LegacyGlassBackgroundView: NSVisualEffectView {
    private let cornerRadius: CGFloat
    private let borderLayer = CALayer()

    init(frame frameRect: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frameRect)
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        material = reduceTransparency ? .windowBackground : .popover
        blendingMode = reduceTransparency ? .withinWindow : .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        borderLayer.cornerRadius = cornerRadius
        borderLayer.cornerCurve = .continuous
        borderLayer.borderWidth = 0.5
        layer?.addSublayer(borderLayer)
        updateBorderAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        borderLayer.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderAppearance()
    }

    private func updateBorderAppearance() {
        let isDark = DashboardPalette.isDark(effectiveAppearance)
        let color = isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.10)
        borderLayer.borderColor = color.cgColor
    }
}

private final class SoftDividerView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DashboardPalette.hairline(effectiveAppearance).setFill()
        NSBezierPath(rect: bounds).fill()
    }
}

private final class SurgeSegmentedControl: NSControl {
    private let labels: [String]
    private let trackLayer = CALayer()
    private let thumbLayer = CALayer()
    private var labelFields: [NSTextField] = []

    var selectedSegment: Int {
        didSet { updateSelection(animated: true) }
    }

    init(labels: [String], selectedSegment: Int) {
        self.labels = labels
        self.selectedSegment = selectedSegment
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityRole(.radioGroup)

        trackLayer.cornerCurve = .continuous
        trackLayer.borderWidth = 0.5
        layer?.addSublayer(trackLayer)

        thumbLayer.cornerCurve = .continuous
        thumbLayer.borderWidth = 0.5
        layer?.addSublayer(thumbLayer)

        for title in labels {
            let field = NSTextField(labelWithString: title)
            field.alignment = .center
            field.font = .systemFont(ofSize: 11, weight: .medium)
            field.isSelectable = false
            field.isEditable = false
            field.isBezeled = false
            field.drawsBackground = false
            addSubview(field)
            labelFields.append(field)
        }

        updateAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func layout() {
        super.layout()
        guard !labels.isEmpty else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = bounds
        trackLayer.cornerRadius = bounds.height / 2
        updateThumbFrame()
        CATransaction.commit()

        let segmentWidth = bounds.width / CGFloat(labels.count)
        for (index, field) in labelFields.enumerated() {
            let textHeight = ceil(field.intrinsicContentSize.height)
            field.frame = NSRect(
                x: CGFloat(index) * segmentWidth,
                y: (bounds.height - textHeight) / 2,
                width: segmentWidth,
                height: textHeight
            )
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !labels.isEmpty else { return }
        let location = convert(event.locationInWindow, from: nil)
        let segmentWidth = bounds.width / CGFloat(labels.count)
        let segment = min(max(Int(location.x / segmentWidth), 0), labels.count - 1)
        guard segment != selectedSegment else { return }
        selectedSegment = segment
        sendAction(action, to: target)
    }

    private func updateSelection(animated: Bool) {
        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.18)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            updateThumbFrame()
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateThumbFrame()
            CATransaction.commit()
        }
        updateLabelColors()
    }

    private func updateThumbFrame() {
        guard labels.indices.contains(selectedSegment) else { return }
        let segmentWidth = bounds.width / CGFloat(labels.count)
        let inset: CGFloat = 2
        let thumbRect = NSRect(
            x: CGFloat(selectedSegment) * segmentWidth + inset,
            y: inset,
            width: segmentWidth - inset * 2,
            height: max(bounds.height - inset * 2, 0)
        )
        thumbLayer.frame = thumbRect
        thumbLayer.cornerRadius = thumbRect.height / 2
    }

    private func updateAppearance() {
        let isDark = DashboardPalette.isDark(effectiveAppearance)
        trackLayer.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.055)).cgColor
        trackLayer.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.08)).cgColor

        thumbLayer.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.24)
            : NSColor.white.withAlphaComponent(0.92)).cgColor
        thumbLayer.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.06)).cgColor
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = isDark ? 0.16 : 0.08
        thumbLayer.shadowRadius = 2.5
        thumbLayer.shadowOffset = NSSize(width: 0, height: -0.5)

        updateLabelColors()
    }

    private func updateLabelColors() {
        let isDark = DashboardPalette.isDark(effectiveAppearance)
        for (index, field) in labelFields.enumerated() {
            let isSelected = index == selectedSegment
            field.font = .systemFont(ofSize: 11, weight: isSelected ? .semibold : .medium)
            field.textColor = isSelected ? (isDark ? .white : .labelColor) : .secondaryLabelColor
        }
    }
}

// MARK: - Shared Row Base

private class InteractiveRowView: NSView {
    let iconView = NSImageView()
    let nameLabel = NSTextField(labelWithString: "-")
    let chevronView = NSImageView()
    let valueLabel = NSTextField(labelWithString: "")

    var isInspectable = false {
        didSet {
            guard oldValue != isInspectable else { return }
            chevronView.isHidden = !isInspectable
            window?.invalidateCursorRects(for: self)
            updateHoverAppearance()
        }
    }

    private let hoverLayer = CALayer()

    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            updateHoverAppearance()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        hoverLayer.cornerRadius = DashboardMetrics.rowHoverCornerRadius
        hoverLayer.cornerCurve = .continuous
        hoverLayer.opacity = 0
        layer?.addSublayer(hoverLayer)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = DashboardMetrics.rowIconCornerRadius
        iconView.layer?.cornerCurve = .continuous

        nameLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 11.0, *),
           let symbol = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) {
            chevronView.image = symbol.withSymbolConfiguration(.init(pointSize: 8.5, weight: .semibold))
        }
        chevronView.contentTintColor = .tertiaryLabelColor
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.isHidden = true
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(nameLabel)
        addSubview(chevronView)
        addSubview(valueLabel)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: DashboardMetrics.contentWidth),
            heightAnchor.constraint(equalToConstant: DashboardMetrics.rowHeight),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DashboardMetrics.innerHorizontalInset),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: DashboardMetrics.rowIconSize),
            iconView.heightAnchor.constraint(equalToConstant: DashboardMetrics.rowIconSize),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            chevronView.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 3),
            chevronView.widthAnchor.constraint(equalToConstant: 8),
            chevronView.heightAnchor.constraint(equalToConstant: 10),
            chevronView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor, constant: 0.25),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DashboardMetrics.innerHorizontalInset),
            valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: chevronView.trailingAnchor, constant: 4),
        ])

        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverAppearance()
    }

    private func updateHoverAppearance() {
        hoverLayer.backgroundColor = DashboardPalette.rowHover(effectiveAppearance).cgColor
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        hoverLayer.opacity = (isHovered && isInspectable) ? 1 : 0
        CATransaction.commit()
    }

    override func resetCursorRects() {
        if isInspectable {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }
}

private final class RealtimeTrafficRowView: InteractiveRowView {
    private var currentInfo: AppSpeedInfo?
    var onClick: ((AppSpeedInfo?) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        NSLayoutConstraint.activate([
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        if isInspectable {
            onClick?(currentInfo)
        } else {
            super.mouseDown(with: event)
        }
    }

    func update(info: AppSpeedInfo?) {
        currentInfo = info
        nameLabel.stringValue = info?.name ?? "-"
        nameLabel.textColor = info == nil ? .tertiaryLabelColor : .labelColor
        iconView.image = info?.icon
        iconView.isHidden = info == nil

        let speed = info?.bytesPerSec ?? 0
        valueLabel.stringValue = ByteFormatter.speed(speed)
        valueLabel.textColor = speed >= 1 ? .labelColor : .tertiaryLabelColor

        let inspectable = info.map {
            TrafficDashboardViewController.shouldShowBreakdown(
                parentName: $0.name,
                childNames: $0.children.map(\.name)
            )
        } ?? false
        isInspectable = inspectable

        if let info, inspectable {
            let lines = info.children.prefix(8).map { "\($0.name)  ·  \(ByteFormatter.speed($0.bytesPerSec))" }
            toolTip = ([info.name] + lines).joined(separator: "\n")
        } else {
            toolTip = info?.name
        }
    }
}

private final class TrafficRankingRowView: InteractiveRowView {
    private let progressView = RelativeTrafficBarView()
    private var currentInfo: AppTrafficInfo?
    var onClick: ((AppTrafficInfo?) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        progressView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progressView)

        NSLayoutConstraint.activate([
            nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            valueLabel.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            progressView.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DashboardMetrics.innerHorizontalInset),
            progressView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3.5),
            progressView.heightAnchor.constraint(equalToConstant: 3),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        if isInspectable {
            onClick?(currentInfo)
        } else {
            super.mouseDown(with: event)
        }
    }

    func update(info: AppTrafficInfo?, maximumBytes: UInt64, isTop: Bool) {
        currentInfo = info
        nameLabel.stringValue = info?.name ?? "-"
        nameLabel.textColor = info == nil ? .tertiaryLabelColor : .labelColor
        iconView.image = info?.icon
        iconView.isHidden = info == nil

        let bytes = info?.totalBytes ?? 0
        valueLabel.stringValue = ByteFormatter.bytes(bytes)
        valueLabel.textColor = bytes > 0 ? .secondaryLabelColor : .tertiaryLabelColor
        progressView.isTop = isTop
        progressView.progress = maximumBytes > 0 ? CGFloat(Double(bytes) / Double(maximumBytes)) : 0

        let inspectable = info.map {
            TrafficDashboardViewController.shouldShowBreakdown(
                parentName: $0.name,
                childNames: $0.children.map(\.name)
            )
        } ?? false
        isInspectable = inspectable

        if let info, inspectable {
            let lines = info.children.prefix(8).map { "\($0.name)  ·  \(ByteFormatter.bytes($0.totalBytes))" }
            toolTip = ([info.name] + lines).joined(separator: "\n")
        } else {
            toolTip = info?.name
        }
    }
}

private final class RelativeTrafficBarView: NSView {
    var isTop = false
    var progress: CGFloat = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard progress > 0 else { return }

        DashboardPalette.barTrack(effectiveAppearance).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()

        let clamped = min(max(progress, 0), 1)
        let width = max(bounds.height, bounds.width * clamped)
        DashboardPalette.barFill(effectiveAppearance, isTop: isTop).setFill()
        NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height),
            xRadius: bounds.height / 2,
            yRadius: bounds.height / 2
        ).fill()
    }
}

// MARK: - Detail Popover

private final class ProcessBreakdownPopoverViewController: NSViewController {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let divider = SoftDividerView()
    private let stackView = NSStackView()
    private var heightConstraint: NSLayoutConstraint?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 276, height: 120))
        root.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 4.5
        iconView.layer?.cornerCurve = .continuous

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        divider.translatesAutoresizingMaskIntoConstraints = false

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 4
        stackView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(iconView)
        root.addSubview(titleLabel)
        root.addSubview(divider)
        root.addSubview(stackView)

        let widthConstraint = root.widthAnchor.constraint(equalToConstant: 276)
        let height = root.heightAnchor.constraint(equalToConstant: 80)
        heightConstraint = height

        NSLayoutConstraint.activate([
            widthConstraint,
            height,
            iconView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            iconView.topAnchor.constraint(equalTo: root.topAnchor, constant: 11),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            titleLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            divider.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 8),
            divider.heightAnchor.constraint(equalToConstant: 0.5),
            stackView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stackView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stackView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 8),
        ])

        view = root
    }

    func update(title: String, icon: NSImage?, items: [(String, String)]) {
        _ = view
        titleLabel.stringValue = title
        iconView.image = icon

        for arranged in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }

        let visibleItems = Array(items.prefix(12))
        for (name, value) in visibleItems {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let nameLabel = NSTextField(labelWithString: name)
            nameLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
            nameLabel.lineBreakMode = .byTruncatingMiddle
            nameLabel.translatesAutoresizingMaskIntoConstraints = false
            nameLabel.toolTip = name

            let valueLabel = NSTextField(labelWithString: value)
            valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            valueLabel.textColor = .secondaryLabelColor
            valueLabel.alignment = .right
            valueLabel.translatesAutoresizingMaskIntoConstraints = false
            valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            row.addSubview(nameLabel)
            row.addSubview(valueLabel)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: 252),
                row.heightAnchor.constraint(equalToConstant: 18),
                nameLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                nameLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: 10),
                valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                valueLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            stackView.addArrangedSubview(row)
        }

        let rowCount = max(visibleItems.count, 1)
        let computedHeight = CGFloat(56 + rowCount * 18 + max(rowCount - 1, 0) * 4)
        heightConstraint?.constant = computedHeight
        preferredContentSize = NSSize(width: 276, height: computedHeight)
    }
}

// MARK: - Chart

private final class TrafficBarChartView: NSView {
    private var points: [TrafficChartPoint] = []
    private var range: TrafficRange = .today

    func update(points: [TrafficChartPoint], range: TrafficRange) {
        self.points = points
        self.range = range
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !points.isEmpty else { return }

        let axisLabelGutter: CGFloat = 46
        let plotRect = NSRect(x: 0, y: 18, width: bounds.width - axisLabelGutter, height: bounds.height - 23)
        let rawMaximum = points.map(\.totalBytes).max() ?? 0
        let maximum = niceMaximum(max(rawMaximum, 1))

        drawGridLine(y: plotRect.maxY, label: ByteFormatter.axis(maximum), in: plotRect)
        drawGridLine(y: plotRect.midY, label: ByteFormatter.axis(maximum / 2), in: plotRect)

        let slotWidth = plotRect.width / CGFloat(points.count)
        let barWidth = range == .today ? min(6, slotWidth * 0.5) : min(4.8, slotWidth * 0.56)
        let firstCenter = plotRect.minX + barWidth / 2
        let lastCenter = plotRect.maxX - barWidth / 2

        let barGradient = NSGradient(
            starting: DashboardMetrics.accentBottom,
            ending: DashboardMetrics.accentTop
        )
        let emptyColor = DashboardPalette.chartEmptyDot(effectiveAppearance)

        for (index, point) in points.enumerated() {
            let centerX: CGFloat
            if points.count == 1 {
                centerX = plotRect.midX
            } else {
                centerX = firstCenter
                    + (lastCenter - firstCenter) * CGFloat(index) / CGFloat(points.count - 1)
            }
            let ratio = CGFloat(Double(point.totalBytes) / Double(maximum))
            let isEmpty = point.totalBytes == 0
            let height = isEmpty ? 4 : max(5, plotRect.height * ratio)
            let rect = NSRect(x: centerX - barWidth / 2, y: plotRect.minY, width: barWidth, height: height)
            let path = NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2)
            if isEmpty {
                emptyColor.setFill()
                path.fill()
            } else if let barGradient {
                barGradient.draw(in: path, angle: 90)
            } else {
                DashboardMetrics.accent.setFill()
                path.fill()
            }
        }

        drawXAxis(in: plotRect)
    }

    private func drawGridLine(y: CGFloat, label: String, in plotRect: NSRect) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: plotRect.minX, y: y))
        path.line(to: NSPoint(x: plotRect.maxX, y: y))
        path.lineWidth = 0.5
        path.setLineDash([2, 3], count: 2, phase: 0)
        DashboardPalette.chartGridLine(effectiveAppearance).setStroke()
        path.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: DashboardPalette.chartAxisLabel(effectiveAppearance),
        ]
        let labelSize = (label as NSString).size(withAttributes: attributes)
        let labelPoint = NSPoint(x: bounds.maxX - labelSize.width, y: y - labelSize.height / 2)
        (label as NSString).draw(at: labelPoint, withAttributes: attributes)
    }

    private func drawXAxis(in plotRect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: DashboardPalette.chartAxisLabel(effectiveAppearance),
        ]

        let labels: [(Int, String)]
        if range == .today {
            labels = [(0, "12AM"), (6, "6AM"), (12, "12PM"), (18, "6PM")]
        } else {
            let last = max(points.count - 1, 0)
            labels = [(0, "1"), (min(7, last), "8"), (min(14, last), "15"), (min(21, last), "22"), (last, "\(last + 1)")]
        }

        for (index, text) in labels {
            let denominator = CGFloat(max(points.count - 1, 1))
            let centerX = plotRect.minX + plotRect.width * CGFloat(index) / denominator
            let size = (text as NSString).size(withAttributes: attributes)
            let idealX = centerX - size.width / 2
            let clampedX = min(max(idealX, plotRect.minX), plotRect.maxX - size.width)
            (text as NSString).draw(at: NSPoint(x: clampedX, y: 1), withAttributes: attributes)
        }
    }

    private func niceMaximum(_ value: UInt64) -> UInt64 {
        let raw = Double(value)
        let magnitude = pow(10, floor(log10(raw)))
        let normalized = raw / magnitude
        let ceiling: Double
        if normalized <= 1 { ceiling = 1 }
        else if normalized <= 2 { ceiling = 2 }
        else if normalized <= 5 { ceiling = 5 }
        else { ceiling = 10 }
        return UInt64(ceiling * magnitude)
    }
}

enum ByteFormatter {
    static func speed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_000_000_000 {
            return String(format: "%.2f GB/s", bytesPerSecond / 1_000_000_000)
        }
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        }
        if bytesPerSecond >= 1_000 {
            return String(format: "%.0f KB/s", bytesPerSecond / 1_000)
        }
        return String(format: "%.0f B/s", bytesPerSecond)
    }

    static func bytes(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if bytes >= 1_000_000_000_000 { return String(format: "%.2f TB", value / 1_000_000_000_000) }
        if bytes >= 1_000_000_000 { return String(format: "%.2f GB", value / 1_000_000_000) }
        if bytes >= 1_000_000 { return String(format: "%.1f MB", value / 1_000_000) }
        if bytes >= 1_000 { return String(format: "%.0f KB", value / 1_000) }
        return "\(bytes) B"
    }

    static func axis(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if bytes >= 1_000_000_000_000 {
            return formattedAxis(value / 1_000_000_000_000, unit: "TB")
        }
        if bytes >= 1_000_000_000 {
            return formattedAxis(value / 1_000_000_000, unit: "GB")
        }
        if bytes >= 1_000_000 {
            return formattedAxis(value / 1_000_000, unit: "MB")
        }
        if bytes >= 1_000 {
            return formattedAxis(value / 1_000, unit: "KB")
        }
        return "\(bytes) B"
    }

    private static func formattedAxis(_ value: Double, unit: String) -> String {
        let format = value.rounded() == value || value >= 10 ? "%.0f %@" : "%.1f %@"
        return String(format: format, value, unit)
    }
}
