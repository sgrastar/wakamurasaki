import AppKit
import WakamurasakiCore

/// Non-activating floating candidate window styled with a subtle Heian wisteria ("若紫") accent.
@MainActor
public final class CandidatePanel {
    public static let shared = CandidatePanel()

    public var onSelectCandidate: ((Int) -> Void)?

    private let panel: NSPanel
    private let effectView: NSVisualEffectView
    private let stackView: NSStackView
    private let maxVisibleCandidates = 9

    // Classical Wakamurasaki (young wisteria purple) accent color
    private let accentColor = NSColor(calibratedRed: 0.49, green: 0.35, blue: 0.72, alpha: 0.92)

    private init() {
        let initialRect = NSRect(x: 0, y: 0, width: 240, height: 180)
        panel = NSPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        effectView = NSVisualEffectView(frame: initialRect)
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 10
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.layer?.borderColor = NSColor.separatorColor.cgColor

        stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 2
        stackView.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: effectView.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            stackView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor)
        ])

        panel.contentView = effectView
    }

    public func hide() {
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    public func show(
        candidates: [ZenzCandidate],
        selectedIndex: Int,
        cursorRect: NSRect
    ) {
        guard !candidates.isEmpty else {
            hide()
            return
        }

        // Page window of up to 9 candidates centered/paged around selectedIndex
        let pageSize = maxVisibleCandidates
        let pageStart = (selectedIndex / pageSize) * pageSize
        let pageEnd = min(candidates.count, pageStart + pageSize)

        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        var maxRowWidth: CGFloat = 160

        for idx in pageStart..<pageEnd {
            let candidate = candidates[idx]
            let isSelected = (idx == selectedIndex)
            let displayNumber = (idx - pageStart) + 1
            let row = makeCandidateRow(
                index: idx,
                number: displayNumber,
                candidate: candidate,
                isSelected: isSelected
            )
            stackView.addArrangedSubview(row)
            let fitting = row.fittingSize
            if fitting.width > maxRowWidth {
                maxRowWidth = fitting.width
            }
        }

        let targetWidth = min(max(maxRowWidth + 16, 170), 460)
        for view in stackView.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: targetWidth - 12).isActive = true
        }

        effectView.layoutSubtreeIfNeeded()
        let fittingSize = stackView.fittingSize
        let panelSize = NSSize(width: targetWidth, height: max(fittingSize.height, 34))

        let origin = computeScreenClampedOrigin(cursorRect: cursorRect, panelSize: panelSize)
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func makeCandidateRow(
        index: Int,
        number: Int,
        candidate: ZenzCandidate,
        isSelected: Bool
    ) -> NSView {
        let container = ClickableRowView(candidateIndex: index) { [weak self] clickedIdx in
            self?.onSelectCandidate?(clickedIdx)
        }
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 6
        if isSelected {
            container.layer?.backgroundColor = accentColor.cgColor
        }

        let numLabel = NSTextField(labelWithString: "\(number)")
        numLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        numLabel.textColor = isSelected ? NSColor.white.withAlphaComponent(0.85) : NSColor.secondaryLabelColor
        numLabel.alignment = .right
        numLabel.translatesAutoresizingMaskIntoConstraints = false

        let surfaceLabel = NSTextField(labelWithString: candidate.surface)
        surfaceLabel.font = NSFont.systemFont(ofSize: 14, weight: isSelected ? .semibold : .regular)
        surfaceLabel.textColor = isSelected ? .white : .labelColor
        surfaceLabel.lineBreakMode = .byTruncatingTail
        surfaceLabel.translatesAutoresizingMaskIntoConstraints = false

        let badgeText: String
        switch candidate.source {
        case .userDictionary:
            badgeText = "辞"
        case .history:
            badgeText = "履"
        case .typoRescue:
            badgeText = "補"
        case .systemDictionary, .neural, .fallback:
            badgeText = ""
        }

        let badgeLabel = NSTextField(labelWithString: badgeText)
        badgeLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        badgeLabel.textColor = isSelected ? NSColor.white.withAlphaComponent(0.8) : NSColor.tertiaryLabelColor
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(numLabel)
        container.addSubview(surfaceLabel)
        container.addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 26),
            numLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            numLabel.widthAnchor.constraint(equalToConstant: 14),
            numLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            surfaceLabel.leadingAnchor.constraint(equalTo: numLabel.trailingAnchor, constant: 8),
            surfaceLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            badgeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: surfaceLabel.trailingAnchor, constant: 8),
            badgeLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            badgeLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        return container
    }

    private func computeScreenClampedOrigin(cursorRect: NSRect, panelSize: NSSize) -> NSPoint {
        let fallbackPoint = NSEvent.mouseLocation
        let anchorPoint = (cursorRect == .zero) ? fallbackPoint : cursorRect.origin
        let screen = NSScreen.screens.first(where: { NSMouseInRect(anchorPoint, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        var x = anchorPoint.x
        var y = anchorPoint.y - panelSize.height - 6

        if let visible = screen?.visibleFrame {
            // If below the bottom of the screen, place above the cursor line instead
            if y < visible.minY {
                y = anchorPoint.y + max(cursorRect.height, 20) + 6
            }
            if x + panelSize.width > visible.maxX {
                x = visible.maxX - panelSize.width - 8
            }
            if x < visible.minX {
                x = visible.minX + 8
            }
        }
        return NSPoint(x: x, y: y)
    }
}

private final class ClickableRowView: NSView {
    private let candidateIndex: Int
    private let onClick: (Int) -> Void

    init(candidateIndex: Int, onClick: @escaping (Int) -> Void) {
        self.candidateIndex = candidateIndex
        self.onClick = onClick
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        onClick(candidateIndex)
    }
}
