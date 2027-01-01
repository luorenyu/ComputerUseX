import Foundation
import CoreGraphics

public struct PiPSessionDescriptor: Equatable, Sendable {
    public var sessionKey: String
    public var bounds: ScreenRect

    public init(sessionKey: String, bounds: ScreenRect) {
        self.sessionKey = sessionKey
        self.bounds = bounds
    }
}

public struct PiPStackedCardFrame: Equatable, Sendable {
    public var sessionKey: String
    public var frame: CGRect
    public var size: CGSize

    public init(sessionKey: String, frame: CGRect, size: CGSize) {
        self.sessionKey = sessionKey
        self.frame = frame
        self.size = size
    }
}

public struct PiPStackedLayoutResult: Equatable, Sendable {
    public var cards: [PiPStackedCardFrame]
    public var overflowCount: Int
    public var totalHeight: Double

    public init(cards: [PiPStackedCardFrame], overflowCount: Int, totalHeight: Double) {
        self.cards = cards
        self.overflowCount = overflowCount
        self.totalHeight = totalHeight
    }
}

public struct PiPTabbedLayoutResult: Equatable, Sendable {
    public var frame: CGRect
    public var contentSize: CGSize
    public var tabBarHeight: Double

    public init(frame: CGRect, contentSize: CGSize, tabBarHeight: Double) {
        self.frame = frame
        self.contentSize = contentSize
        self.tabBarHeight = tabBarHeight
    }
}

public struct PiPGridCellPlacement: Equatable, Sendable {
    public var sessionKey: String
    public var row: Int
    public var column: Int
    public var size: CGSize

    public init(sessionKey: String, row: Int, column: Int, size: CGSize) {
        self.sessionKey = sessionKey
        self.row = row
        self.column = column
        self.size = size
    }
}

public struct PiPGridLayoutResult: Equatable, Sendable {
    public var frame: CGRect
    public var columns: Int
    public var rows: Int
    public var cellSize: CGSize
    public var cells: [PiPGridCellPlacement]
    public var overflowCount: Int

    public init(
        frame: CGRect,
        columns: Int,
        rows: Int,
        cellSize: CGSize,
        cells: [PiPGridCellPlacement],
        overflowCount: Int
    ) {
        self.frame = frame
        self.columns = columns
        self.rows = rows
        self.cellSize = cellSize
        self.cells = cells
        self.overflowCount = overflowCount
    }
}

/// Pure, testable geometry helpers for Mini PiP aspect-ratio framing,
/// transparent-margin-aware coordinate mapping, and multi-agent layout modes.
public enum PiPLayoutGeometry {
    public static func computeSinglePanelSize(
        for bounds: ScreenRect,
        preferredWidth: Double
    ) -> CGSize {
        let clampedEdge = OCUSecurityConfig.clampPiPWindowWidth(preferredWidth)
        let minEdge = max(120.0, (clampedEdge * 0.5).rounded())
        let w = max(80.0, bounds.width)
        let h = max(80.0, bounds.height)
        let aspect = max(0.38, min(2.6, w / h))
        let targetW: Double
        let targetH: Double
        if aspect >= 1.0 {
            targetW = clampedEdge
            targetH = max(minEdge, (clampedEdge / aspect).rounded())
        } else {
            targetH = clampedEdge
            targetW = max(minEdge, (clampedEdge * aspect).rounded())
        }
        return CGSize(width: targetW, height: targetH)
    }

    /// Computes the centered aspect-fit rectangle of `contentSize` inside `containerSize`.
    public static func computeAspectFittedRect(contentSize: CGSize, in containerSize: CGSize) -> CGRect {
        let cw = max(1.0, Double(contentSize.width))
        let ch = max(1.0, Double(contentSize.height))
        let bw = max(1.0, Double(containerSize.width))
        let bh = max(1.0, Double(containerSize.height))

        let scale = min(bw / cw, bh / ch)
        let fitW = cw * scale
        let fitH = ch * scale
        let originX = (bw - fitW) / 2.0
        let originY = (bh - fitH) / 2.0
        return CGRect(x: originX, y: originY, width: fitW, height: fitH)
    }

    public static func mapNormalizedPoint(normX: Double, normY: Double, into fittedRect: CGRect) -> CGPoint {
        let clampedX = max(0.0, min(1.0, normX))
        let clampedY = max(0.0, min(1.0, normY))
        return CGPoint(
            x: fittedRect.minX + clampedX * fittedRect.width,
            y: fittedRect.minY + clampedY * fittedRect.height
        )
    }

    public static func mapNormalizedRect(_ normRect: CGRect, into fittedRect: CGRect) -> CGRect {
        let x = fittedRect.minX + normRect.minX * fittedRect.width
        let y = fittedRect.minY + normRect.minY * fittedRect.height
        let w = normRect.width * fittedRect.width
        let h = normRect.height * fittedRect.height
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Bottom-right vertical stack (growing upward) with fixed gap, capped at `maxVisible` cards.
    public static func computeStackedLayout(
        sessions: [PiPSessionDescriptor],
        preferredWidth: Double,
        visibleScreenFrame: CGRect,
        maxVisible: Int = 3,
        margin: Double = 18.0,
        spacing: Double = 12.0
    ) -> PiPStackedLayoutResult {
        guard !sessions.isEmpty else {
            return PiPStackedLayoutResult(cards: [], overflowCount: 0, totalHeight: 0)
        }
        let capped = Array(sessions.prefix(max(1, maxVisible)))
        let overflow = max(0, sessions.count - capped.count)

        var cards: [PiPStackedCardFrame] = []
        var cursorY = Double(visibleScreenFrame.minY) + margin
        for (idx, desc) in capped.enumerated() {
            let sz = computeSinglePanelSize(for: desc.bounds, preferredWidth: preferredWidth)
            let originX = Double(visibleScreenFrame.maxX) - Double(sz.width) - margin
            let frame = CGRect(x: originX, y: cursorY, width: Double(sz.width), height: Double(sz.height))
            cards.append(PiPStackedCardFrame(sessionKey: desc.sessionKey, frame: frame, size: sz))
            cursorY += Double(sz.height)
            if idx + 1 < capped.count {
                cursorY += spacing
            }
        }
        let totalHeight = cursorY - (Double(visibleScreenFrame.minY) + margin)
        return PiPStackedLayoutResult(cards: cards, overflowCount: overflow, totalHeight: totalHeight)
    }

    /// Single bottom-right window with optional top tab strip when multiple sessions are active.
    public static func computeTabbedLayout(
        selectedBounds: ScreenRect,
        sessionCount: Int,
        preferredWidth: Double,
        visibleScreenFrame: CGRect,
        margin: Double = 18.0
    ) -> PiPTabbedLayoutResult {
        let contentSize = computeSinglePanelSize(for: selectedBounds, preferredWidth: preferredWidth)
        let tabBarHeight = sessionCount > 1 ? 30.0 : 0.0
        let totalW = Double(contentSize.width)
        let totalH = Double(contentSize.height) + tabBarHeight
        let originX = Double(visibleScreenFrame.maxX) - totalW - margin
        let originY = Double(visibleScreenFrame.minY) + margin
        return PiPTabbedLayoutResult(
            frame: CGRect(x: originX, y: originY, width: totalW, height: totalH),
            contentSize: contentSize,
            tabBarHeight: tabBarHeight
        )
    }

    /// 1 cell -> single card; 2 cells -> 1x2 side-by-side; 3..4 cells -> 2x2 grid.
    public static func computeGrid2x2Layout(
        sessions: [PiPSessionDescriptor],
        preferredWidth: Double,
        visibleScreenFrame: CGRect,
        margin: Double = 18.0,
        gap: Double = 8.0,
        outerPadding: Double = 8.0
    ) -> PiPGridLayoutResult {
        guard !sessions.isEmpty else {
            return PiPGridLayoutResult(
                frame: .zero,
                columns: 0,
                rows: 0,
                cellSize: .zero,
                cells: [],
                overflowCount: 0
            )
        }
        let visible = Array(sessions.prefix(4))
        let overflow = max(0, sessions.count - visible.count)

        if visible.count == 1 {
            let sz = computeSinglePanelSize(for: visible[0].bounds, preferredWidth: preferredWidth)
            let originX = Double(visibleScreenFrame.maxX) - Double(sz.width) - margin
            let originY = Double(visibleScreenFrame.minY) + margin
            return PiPGridLayoutResult(
                frame: CGRect(x: originX, y: originY, width: Double(sz.width), height: Double(sz.height)),
                columns: 1,
                rows: 1,
                cellSize: sz,
                cells: [PiPGridCellPlacement(sessionKey: visible[0].sessionKey, row: 0, column: 0, size: sz)],
                overflowCount: 0
            )
        }

        let columns = 2
        let rows = visible.count <= 2 ? 1 : 2
        let clampedPref = OCUSecurityConfig.clampPiPWindowWidth(preferredWidth)
        let maxAvailW = max(240.0, Double(visibleScreenFrame.width) - margin * 2.0 - outerPadding * 2.0 - gap)
        let maxAvailH = max(200.0, Double(visibleScreenFrame.height) - margin * 2.0 - outerPadding * 2.0 - (rows > 1 ? gap : 0.0))

        // Compute cell size proportional to preferredWidth while staying comfortably on-screen.
        let baseCellW = min(clampedPref, (maxAvailW / Double(columns)).rounded())
        let avgAspect = visible.reduce(0.0) { acc, desc in
            let w = max(80.0, desc.bounds.width)
            let h = max(80.0, desc.bounds.height)
            return acc + max(0.65, min(1.85, w / h))
        } / Double(visible.count)
        let rawCellH = max(130.0, (baseCellW / max(0.75, min(1.75, avgAspect))).rounded())
        let cellH = min(rawCellH, (maxAvailH / Double(rows)).rounded())
        let cellW = max(160.0, baseCellW)
        let cellSize = CGSize(width: cellW, height: cellH)

        let totalW = outerPadding * 2.0 + Double(columns) * cellW + Double(columns - 1) * gap
        let totalH = outerPadding * 2.0 + Double(rows) * cellH + Double(rows - 1) * gap
        let originX = Double(visibleScreenFrame.maxX) - totalW - margin
        let originY = Double(visibleScreenFrame.minY) + margin

        let cells = visible.enumerated().map { idx, desc in
            PiPGridCellPlacement(
                sessionKey: desc.sessionKey,
                row: idx / columns,
                column: idx % columns,
                size: cellSize
            )
        }

        return PiPGridLayoutResult(
            frame: CGRect(x: originX, y: originY, width: totalW, height: totalH),
            columns: columns,
            rows: rows,
            cellSize: cellSize,
            cells: cells,
            overflowCount: overflow
        )
    }
}

/// Pure multi-session state machine for Mini PiP windows and tabs.
public struct PiPSessionManagerState: Equatable, Sendable {
    public private(set) var orderedKeys: [String] = []
    public private(set) var selectedKey: String? = nil
    public private(set) var pinnedKey: String? = nil

    public init() {}

    public var shouldHideAll: Bool {
        orderedKeys.isEmpty
    }

    public mutating func activate(sessionKey: String) {
        if !orderedKeys.contains(sessionKey) {
            orderedKeys.append(sessionKey)
        }
        if selectedKey == nil || (pinnedKey == nil && !orderedKeys.contains(selectedKey!)) {
            selectedKey = sessionKey
        }
    }

    public mutating func selectTab(sessionKey: String, pinned: Bool = true) {
        guard orderedKeys.contains(sessionKey) else { return }
        selectedKey = sessionKey
        pinnedKey = pinned ? sessionKey : nil
    }

    public mutating func remove(sessionKey: String) {
        orderedKeys.removeAll { $0 == sessionKey }
        if pinnedKey == sessionKey {
            pinnedKey = nil
        }
        if selectedKey == sessionKey {
            selectedKey = orderedKeys.first
        }
    }
}
