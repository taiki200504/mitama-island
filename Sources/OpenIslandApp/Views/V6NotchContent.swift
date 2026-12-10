import AppKit
import SwiftUI
import OpenIslandCore

/// Per-cell state for the closed-island agents grid. Drives tile rendering:
/// running = full color, idle = dim, waiting = opacity pulse.
enum AgentGridCellState: Equatable {
    case running
    case idle
    case waiting
}

/// One cell in the closed-island agents grid. `.session` carries the agent
/// tool's brand color and its current state. `.overflow` is a single trailing
/// cell shown when there are more sessions than the grid can display.
enum AgentGridCell: Equatable {
    case session(color: Color, state: AgentGridCellState)
    case overflow(Int)
}

/// Concrete payload for the closed island's right slot. The `AppModel`
/// computes one of these from live session state according to the user's
/// `islandRightSlot` preference; the view side is agnostic to which
/// setting produced it.
enum IslandRightSlotContent: Equatable {
    case count(Int)              // "×N" badge
    case agents([AgentGridCell]) // balanced grid, one tile per session
}

// MARK: - Right-slot renderers

struct V6RightSlotView: View {
    let content: IslandRightSlotContent

    var body: some View {
        switch content {
        case .count(let n):
            Text("×\(n)")
                .font(.islandMono(size: 11, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(V6Palette.paper.opacity(0.72))
        case .agents(let cells):
            AgentsGridBody(cells: cells)
        }
    }

    /// Intrinsic width used by the fluid-layout math. Values are slightly
    /// padded beyond the raw text measurement so the pill always reserves
    /// enough room for the `.fixedSize()` content to render on one line,
    /// without HStack compression forcing a wrap.
    static func intrinsicWidth(of content: IslandRightSlotContent) -> CGFloat {
        switch content {
        case .count(let n):
            let digits = Double(max(1, String(n).count))
            // "×" + digits at 11pt mono ≈ 7.2pt/char.
            return CGFloat(14.4 + max(0.0, digits - 1.0) * 7.2)
        case .agents(let cells):
            let n = cells.count
            guard n > 0 else { return 0 }
            let rows = balancedRows(n)
            let maxRow = rows.max() ?? 0
            let geom = cellGeometry(rowCount: rows.count)
            return CGFloat(maxRow) * geom.cell + CGFloat(max(0, maxRow - 1)) * geom.gap
        }
    }

    // MARK: Balanced layout algorithm
    //
    // For each n from 1 to 9, we hand-tune the per-row cell counts so the
    // matrix reads as a deliberate shape instead of a wrap-at-4-columns grid.
    // For n >= 10 the AppModel caps the list at 7 sessions + 1 overflow cell,
    // which lays out as [4,4] — so balancedRows(8) is what actually renders
    // for all high-count cases in production.
    static func balancedRows(_ n: Int) -> [Int] {
        switch n {
        case ..<1: return []
        case 1: return [1]
        case 2: return [2]
        case 3: return [3]
        case 4: return [2, 2]
        case 5: return [3, 2]
        case 6: return [3, 3]
        case 7: return [4, 3]
        case 8: return [4, 4]
        case 9: return [3, 3, 3]
        default: return [4, 4]
        }
    }

    /// Cell size shrinks when the matrix has 3 rows so total height still
    /// fits inside the pill's internal vertical budget (~20pt).
    static func cellGeometry(rowCount: Int) -> (cell: CGFloat, gap: CGFloat, radius: CGFloat) {
        if rowCount >= 3 { return (cell: 6, gap: 1.5, radius: 1.0) }
        return (cell: 8, gap: 2, radius: 1.5)
    }

    static func splitIntoRows(_ cells: [AgentGridCell], rowSizes: [Int]) -> [[AgentGridCell]] {
        var out: [[AgentGridCell]] = []
        var idx = 0
        for size in rowSizes {
            let end = min(idx + size, cells.count)
            out.append(Array(cells[idx..<end]))
            idx = end
            if idx >= cells.count { break }
        }
        return out
    }
}

// MARK: - Agents grid body

/// V1a Dense Grid renderer. 2D matrix of 8×8 rounded squares (6×6 when 3 rows),
/// each row horizontally centered around the widest row. Running = full color,
/// idle = 22% alpha, waiting = opacity 0.35 ↔ 1 breathing pulse.
private struct AgentsGridBody: View {
    let cells: [AgentGridCell]

    var body: some View {
        let rowSizes = V6RightSlotView.balancedRows(cells.count)
        let geom = V6RightSlotView.cellGeometry(rowCount: rowSizes.count)
        let rows = V6RightSlotView.splitIntoRows(cells, rowSizes: rowSizes)

        VStack(spacing: geom.gap) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: geom.gap) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        AgentsGridTileView(cell: cell, size: geom.cell, radius: geom.radius)
                    }
                }
            }
        }
        .fixedSize()
    }
}

private struct AgentsGridTileView: View {
    let cell: AgentGridCell
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        switch cell {
        case .session(let color, let state):
            switch state {
            case .running:
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(color)
                    .frame(width: size, height: size)
            case .idle:
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(color.opacity(0.22))
                    .frame(width: size, height: size)
            case .waiting:
                AgentsGridWaitingTile(color: color, size: size, radius: radius)
            }
        case .overflow(let n):
            ZStack {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(V6Palette.paper.opacity(0.14))
                Text("+\(n)")
                    .font(.islandMono(size: max(5, size * 0.55), weight: .bold))
                    .foregroundStyle(V6Palette.paper)
            }
            .frame(width: size, height: size)
        }
    }
}

private struct AgentsGridWaitingTile: View {
    let color: Color
    let size: CGFloat
    let radius: CGFloat
    @State private var pulse = false
    @State private var settled = false

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(color)
            .frame(width: size, height: size)
            .opacity(settled || pulse ? 1.0 : 0.35)
            .cappedPulse($pulse, settled: $settled, isActive: true, period: 0.7, restartOn: 0)
    }
}

// MARK: - Center label renderer

struct V6CenterLabelView: View {
    let text: String
    /// Caps how wide the label may render. `nil` leaves it at its natural
    /// width (via `.fixedSize`) the way it always has — passing a value
    /// trades that for `.lineLimit`'s own truncation once the label doesn't
    /// fit in `maxWidth`, which is what lets `V6ClosedPill.externalBody`
    /// shrink an arbitrarily long session title down to a capped pill
    /// instead of letting it overflow the capsule.
    var maxWidth: CGFloat?

    var body: some View {
        let styledText = Text(text)
            .font(.islandMono(size: 11.5, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(V6Palette.paper)

        if let maxWidth {
            styledText
                .truncationMode(.tail)
                .frame(maxWidth: maxWidth, alignment: .leading)
        } else {
            styledText.fixedSize(horizontal: true, vertical: false)
        }
    }

    static func intrinsicWidth(of text: String) -> CGFloat {
        CGFloat(Double(text.count) * 7.3 + 10)
    }
}

// MARK: - Closed-pill layouts

/// The canonical v6 closed-island pill rendered inside a fixed-height frame.
/// Pure view — takes all parameters explicitly so it can be reused for the
/// live settings preview and the real island.
struct V6ClosedPill: View {
    var mode: UnifiedBars.Mode
    var label: String?          // suppressed automatically in MacBook layout
    var rightSlot: IslandRightSlotContent?
    /// The arbiter's one body + one trailing accessory. Non-nil body widens
    /// the pill the same way the old peek band did; the island is otherwise
    /// the same size it always was.
    var content: IslandClosedContent?
    /// A temporary message that overrides the body for a few seconds — the
    /// timer finished, the track changed. Empty text keeps the pop's old
    /// scale-only behaviour: nothing else about the pill changes.
    var sneakPeek: IslandSneakPeek?
    var layout: V6ClosedLayout
    var height: CGFloat = 32

    /// MacBook mode only — width of the physical notch cutout to wrap.
    var physicalNotchWidth: CGFloat = 0

    /// External mode only — minimum pill width (locked). Defaults to the
    /// floating capsule's minimum width.
    var minWidth: CGFloat = IslandChromeMetrics.floatingPillMinWidth

    /// External mode only — the pill never grows past this, however long
    /// the label or waiting-agent body gets. `nil` leaves it unbounded
    /// (used by the settings-tab preview, which never renders live,
    /// arbitrary-length content). The center label truncates instead of
    /// overflowing once its own share of the pill is squeezed below what it
    /// would otherwise want.
    var maxWidth: CGFloat?

    /// Bumped by `AppModel` when Reduce Motion is toggled, so the band
    /// animation below re-evaluates immediately instead of waiting for
    /// `label`/`rightSlot`/`mode`/`peek` to change on their own.
    var motionRevision: Int = 0

    /// How far past the notch's own bleed the pill may widen before the
    /// accessory has to give way. Matches `OverlayPanelController.closedPillSideBleed`
    /// on both sides.
    private static let accessoryDropBleed: CGFloat = 33

    private var showsSneakPeek: Bool {
        guard let sneakPeek else { return false }
        return !sneakPeek.text.isEmpty
    }

    nonisolated static func notchedMaxWidth(physicalNotchWidth: CGFloat) -> CGFloat {
        max(360, physicalNotchWidth + accessoryDropBleed * 2)
    }

    /// Width left for the compact peek readout beside the 12pt status bars in
    /// the MacBook split layout — the same number `macbookBody` frames the
    /// leading block with, minus the bars and their inner gap.
    nonisolated static func macbookSplitLeadingPeekWidth(
        outerWidth: CGFloat,
        physicalNotchWidth: CGFloat
    ) -> CGFloat {
        max(0, (outerWidth - physicalNotchWidth) / 2 - 12 - 3)
    }

    /// The pill's real outer width in macbook layout, and which accessory
    /// (if any) survives once that width is checked against the notch's own
    /// bleed budget. Pure and static — a test can call it directly, and
    /// `macbookBody` has no way to compute a different number than what this
    /// says, because it's the only place either number comes from: the
    /// accessory-drop decision and the rendered width share one formula
    /// (previously the drop check compared only body-plus-accessory width
    /// against the budget, leaving out the leading glyph, the padding, and
    /// the gaps the real pill also spends width on).
    ///
    /// Long body text is reduced to its status icon once its intrinsic width
    /// would cross the closed pill's ceiling. The physical notch plus bleed
    /// remains the minimum ceiling on wider notch displays.
    @MainActor
    static func macbookLayout(
        content: IslandClosedContent?,
        sneakPeek: IslandSneakPeek?,
        rightSlot: IslandRightSlotContent?,
        physicalNotchWidth: CGFloat,
        pad: CGFloat,
        configuredMaxWidth: CGFloat? = nil
    ) -> (accessory: IslandClosedAccessory?, outerWidth: CGFloat, compactBody: Bool) {
        let showsSneakPeek = sneakPeek.map { !$0.text.isEmpty } ?? false
        let hasBody = content?.body != nil
        let showsPeekArea = showsSneakPeek || hasBody
        // No title here: the physical notch sits in the middle of exactly
        // the space an event title would need on this layout.
        let peekWidth = showsSneakPeek ? (sneakPeek?.intrinsicWidth() ?? 0) : (hasBody ? (content?.bodyWidth(showsEventTitle: false) ?? 0) : 0)

        let leftContent = 24 + (showsPeekArea ? Self.innerGap + peekWidth : 0)
        let rightSlotWidth = rightSlot.map { V6RightSlotView.intrinsicWidth(of: $0) } ?? 0

        let rawAccessory = showsSneakPeek ? nil : content?.accessory
        let accessoryWidth = rawAccessory.map { IslandClosedAccessoryView.intrinsicWidth(of: $0) } ?? 0
        // The accessory sits after the flexible Spacer, ahead of the right
        // slot — so it's the right side's own leading block, the same way
        // the glyph is the left side's.
        let rightContentWithAccessory = rawAccessory == nil
            ? rightSlotWidth
            : accessoryWidth + (rightSlot == nil ? 0 : Self.innerGap + rightSlotWidth)

        func outerWidth(rightContent: CGFloat) -> CGFloat {
            let halfReserve = max(44, pad + max(leftContent, rightContent) + Self.innerGap)
            return halfReserve + physicalNotchWidth + halfReserve
        }

        let outerWithoutAccessory = outerWidth(rightContent: rightSlotWidth)
        let outerWithAccessory = outerWidth(rightContent: rightContentWithAccessory)
        let notchBudget = physicalNotchWidth + Self.accessoryDropBleed * 2
        let maxWidth = min(Self.notchedMaxWidth(physicalNotchWidth: physicalNotchWidth), max(notchBudget, configuredMaxWidth ?? 360))
        let halfWidth = (maxWidth - physicalNotchWidth) / 2
        let budget = max(notchBudget, outerWithoutAccessory)
        let accessoryFits = rawAccessory != nil && outerWithAccessory <= budget
            && pad + rightContentWithAccessory + Self.innerGap <= halfWidth
        let resolvedAccessory = accessoryFits ? rawAccessory : nil
        return (resolvedAccessory,
                min(accessoryFits ? outerWithAccessory : outerWithoutAccessory, maxWidth),
                outerWithoutAccessory > maxWidth)
    }

    /// The external (non-notched) layout's intrinsic content width, before
    /// `minWidth` is applied. Pure and static for the same reason
    /// `macbookLayout` is: `externalBody` and `OverlayPanelController`'s
    /// hit-area width both need this exact number, so it can't live only
    /// inline in the view body.
    @MainActor
    static func externalIntrinsicWidth(
        label: String?,
        rightSlot: IslandRightSlotContent?,
        content: IslandClosedContent?,
        sneakPeek: IslandSneakPeek?,
        height: CGFloat
    ) -> CGFloat {
        let pad = height / 2
        let glyphW: CGFloat = 24
        let showsSneakPeek = sneakPeek.map { !$0.text.isEmpty } ?? false
        let hasBody = content?.body != nil
        // External layout has room to show the event title next to the HUD
        // readout — the MacBook layout never does (see `macbookLayout`).
        let peekW = showsSneakPeek
            ? (sneakPeek?.intrinsicWidth() ?? 0)
            : (hasBody ? (content?.bodyWidth(showsEventTitle: true) ?? 0) : 0)
        let showsPeekArea = showsSneakPeek || hasBody
        let showsLabel = label != nil && !showsPeekArea
        let labelW = showsLabel ? V6CenterLabelView.intrinsicWidth(of: label ?? "") : 0
        let rightW = rightSlot.map { V6RightSlotView.intrinsicWidth(of: $0) } ?? 0
        let accessory = showsSneakPeek ? nil : content?.accessory
        let accessoryW = accessory.map { IslandClosedAccessoryView.intrinsicWidth(of: $0) } ?? 0

        let labelBlock = showsLabel ? 6 + labelW : 0
        let peekBlock = showsPeekArea ? Self.innerGap + peekW : 0
        let accessoryBlock = accessory == nil ? 0 : Self.innerGap + accessoryW
        let rightBlock = rightSlot == nil ? 0 : Self.innerGap + rightW
        return pad * 2 + glyphW + labelBlock + peekBlock + accessoryBlock + rightBlock
    }

    /// The closed-width setting and the available screen space cap the pill.
    /// Shared by rendering and the controller's hit-area/intrinsic width calculation.
    nonisolated static func externalMaxWidth(
        configuredMaxClosedIslandWidth: CGFloat,
        visibleWidth: CGFloat
    ) -> CGFloat {
        min(360, configuredMaxClosedIslandWidth, visibleWidth * 0.6)
    }

    var body: some View {
        switch layout {
        case .external: externalBody
        case .macbook:  macbookBody
        }
    }

    // Horizontal edge padding is identical left/right — canonical v6 pill
    // has r = h/2 semicircular bottoms, so edge inset = r keeps content
    // clear of the curve.
    private var pad: CGFloat { height / 2 }

    // Minimum breathing room between the center label (or glyph, when no
    // label) and the right-slot content so they never touch at small widths.
    private static let innerGap: CGFloat = 6

    // MARK: External (fluid)

    private var externalBody: some View {
        let glyphW: CGFloat = 24
        let hasBody = content?.body != nil
        let showsPeekArea = showsSneakPeek || hasBody
        // The peek area replaces the session-name label while something is
        // showing. Both would fit here, but reading a session title next to
        // "who is waiting and for how long" buries the second in the first.
        let showsLabel = label != nil && !showsPeekArea
        // No physical notch to overflow here — the pill is fluid and just
        // grows to fit, so the accessory is never dropped on this layout.
        let rawAccessory = showsSneakPeek ? nil : content?.accessory

        let intrinsic = Self.externalIntrinsicWidth(
            label: label,
            rightSlot: rightSlot,
            content: content,
            sneakPeek: sneakPeek,
            height: height
        )
        let uncappedWidth = max(minWidth, intrinsic)
        let width = maxWidth.map { min(uncappedWidth, $0) } ?? uncappedWidth
        let compact = intrinsic > width && (showsPeekArea || !showsLabel)
        let accessory = compact ? nil : rawAccessory

        // Everything else in the pill is a fixed-size icon or a short,
        // fixed-vocabulary string (the glyph, the waiting-agent gauge, the
        // accessory, the right slot) — the center label is the one thing
        // carrying arbitrary-length text, so it's the one that gives way
        // once `maxWidth` has squeezed the pill below what `intrinsic`
        // wanted.
        let labelW = showsLabel ? V6CenterLabelView.intrinsicWidth(of: label ?? "") : 0
        let nonLabelWidth = intrinsic - (showsLabel ? 6 + labelW : 0)
        let labelMaxWidth: CGFloat? = showsLabel ? max(0, width - nonLabelWidth - 6) : nil

        return ZStack {
            // A full capsule rather than `V6ClosedPillShape`'s flat-top
            // silhouette — this pill floats below the menu bar instead of
            // sitting flush against the physical top edge, so both ends
            // round the same way.
            Capsule()
                .fill(V6Palette.ink)

            HStack(spacing: 0) {
                UnifiedBars(mode: mode, size: 24)
                    .frame(width: glyphW, height: 24)
                    .layoutPriority(1)

                if showsSneakPeek, let sneakPeek {
                    if compact {
                        Image(systemName: sneakPeek.icon).font(.system(size: 8))
                            .padding(.leading, Self.innerGap)
                    } else {
                        SAOSneakPeekView(peek: sneakPeek)
                            .padding(.leading, Self.innerGap)
                    }
                } else if hasBody, let content {
                    SAOPeekGaugeView(content: content, showsEventTitle: true, compact: compact)
                        .padding(.leading, Self.innerGap)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }

                if showsLabel, let label {
                    V6CenterLabelView(text: label, maxWidth: labelMaxWidth)
                        .padding(.leading, 6)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }

                Spacer(minLength: Self.innerGap)

                if let accessory {
                    IslandClosedAccessoryView(accessory: accessory)
                        .padding(.trailing, Self.innerGap)
                }

                if let content, case .waiting(let peek)? = content.body {
                    if compact {
                        SAOPeekMacBookCompactTail(islandBody: .waiting(peek))
                    }
                } else if compact, case .count(let count)? = rightSlot {
                    compactCount(count)
                } else if let rightSlot {
                    V6RightSlotView(content: rightSlot)
                        .fixedSize()
                        .layoutPriority(1)
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                }
            }
            .padding(.horizontal, pad)
        }
        .frame(width: width, height: height)
        .animation(
            IslandMotion.resolved(IslandMotion.bandChange),
            value: AnyHashable([
                AnyHashable(label ?? ""),
                AnyHashable(rightSlot.map(RightSlotKey.init) ?? .none),
                AnyHashable(mode),
                AnyHashable(content),
                AnyHashable(sneakPeek),
                AnyHashable(motionRevision),
            ])
        )
    }

    private func compactCount(_ count: Int) -> some View {
        Text(count > 99 ? "99+" : "×\(count)")
            .font(.islandMono(size: 8, weight: .semibold))
            .foregroundStyle(V6Palette.paper)
            .fixedSize()
    }

    // MARK: MacBook (outer width locked)

    private var macbookBody: some View {
        // The two sides stay the same width so the physical cutout keeps
        // sitting in the middle of the pill. Widening only the side that needs
        // the room would slide the hardware notch off-centre, which reads as a
        // rendering bug rather than as new information.
        let hasBody = content?.body != nil
        // The single source of truth for both "does the accessory fit" and
        // "how wide is the pill" — computed with the exact geometry this view
        // renders with, so the two questions can never disagree.
        let layoutResult = Self.macbookLayout(
            content: content,
            sneakPeek: sneakPeek,
            rightSlot: rightSlot,
            physicalNotchWidth: physicalNotchWidth,
            pad: pad,
            configuredMaxWidth: maxWidth
        )
        let accessory = layoutResult.accessory
        let outer = layoutResult.outerWidth
        let sideBudget = (outer - physicalNotchWidth) / 2
        let usesSplitLayout = layoutResult.compactBody || sideBudget < 44
        let splitLeadingPeekWidth = Self.macbookSplitLeadingPeekWidth(
            outerWidth: outer,
            physicalNotchWidth: physicalNotchWidth
        )

        return ZStack {
            V6ClosedPillShape()
                .fill(V6Palette.ink)

            HStack(spacing: 0) {
                if usesSplitLayout {
                    HStack(spacing: 3) {
                        UnifiedBars(mode: mode, size: 12).frame(width: 12, height: 12)
                        if let content {
                            SAOPeekGaugeView(
                                content: content,
                                compact: true,
                                narrowNotchSide: true,
                                leadingMaxWidth: splitLeadingPeekWidth
                            )
                        } else if let sneakPeek, showsSneakPeek {
                            Image(systemName: sneakPeek.icon).font(.system(size: 6))
                        }
                    }
                    .frame(width: sideBudget)
                    Spacer(minLength: physicalNotchWidth).frame(width: physicalNotchWidth)
                    Group {
                        if let content, let islandBody = content.body,
                           SAOPeekGauge.isPeekWaitingBody(islandBody) {
                            SAOPeekMacBookCompactTail(islandBody: islandBody)
                        } else if case .count(let count)? = rightSlot {
                            compactCount(count)
                        } else if let rightSlot {
                            V6RightSlotView(content: rightSlot).scaleEffect(0.65)
                        }
                    }
                    .frame(width: sideBudget)
                } else {
                UnifiedBars(mode: mode, size: 24)
                    .frame(width: 24, height: 24)

                if showsSneakPeek, let sneakPeek {
                    if layoutResult.compactBody {
                        Image(systemName: sneakPeek.icon)
                            .font(.islandMono(size: 10))
                            .padding(.leading, Self.innerGap)
                    } else {
                        SAOSneakPeekView(peek: sneakPeek)
                            .padding(.leading, Self.innerGap)
                            .transition(.opacity.combined(with: .move(edge: .leading)))
                    }
                } else if hasBody, let content {
                    SAOPeekGaugeView(content: content)
                        .padding(.leading, Self.innerGap)
                        .transition(.opacity.combined(with: .move(edge: .leading)))
                }

                Spacer(minLength: 0)

                if let accessory {
                    IslandClosedAccessoryView(accessory: accessory)
                        .padding(.trailing, Self.innerGap)
                }

                if let rightSlot {
                    if case .waiting? = content?.body, case .count = rightSlot {
                        EmptyView()
                    } else {
                        V6RightSlotView(content: rightSlot)
                    }
                }
                }
            }
            .padding(.horizontal, usesSplitLayout ? 0 : pad)
        }
        .frame(width: outer, height: height)
        .animation(
            IslandThemes.current.animationProfile.open,
            value: AnyHashable([AnyHashable(content), AnyHashable(sneakPeek), AnyHashable(mode)])
        )
    }
}

// MARK: - Peek gauge

/// The closed island's answer to "is anything waiting on me".
///
/// Everything it needs is already decided by `IslandClosedArbiter`; this only
/// draws it. Fixed-English throughout — the same choice the old peek band
/// made for the agent name — because this is a HUD readout in the
/// crystal-HUD grammar's own display face, and Rajdhani has no glyphs to
/// localize it into.
struct SAOPeekGaugeView: View {
    let content: IslandClosedContent
    /// Whether there's room to show a just-started meeting's title next to
    /// the HUD readout. False on the MacBook layout, where the physical
    /// notch sits in exactly the space it would need.
    var showsEventTitle: Bool = false
    var compact = false
    /// MacBook split layout or an otherwise tight side beside the physical
    /// notch — urgent rows drop the agent name and approval rows must
    /// truncate on one line.
    var narrowNotchSide = false
    var leadingMaxWidth: CGFloat?

    @State private var urgentPulse = false
    @State private var urgentSettled = false

    var body: some View {
        if let islandBody = content.body {
            let level = SAOPeekGauge.gaugeLevel(for: islandBody)
            let urgent = SAOPeekGauge.isUrgent(islandBody)
            let others = SAOPeekGauge.othersCount(for: islandBody)
            let isAgentWaiting = if case .waiting = islandBody { true } else { false }

            if compact {
                let warning = narrowNotchSide ? SAOPeekGauge.compactShortWarningLabel(for: islandBody) : nil
                HStack(spacing: 3) {
                    Image(systemName: "diamond.fill")
                        .font(.system(size: 6, weight: .bold))
                        .foregroundStyle(SAOPeekGauge.subjectTint(for: islandBody))
                    if let kind = warning ?? SAOPeekGauge.subjectKind(for: islandBody).map({ SAOPeekGauge.visibleSubjectKind($0) }) {
                        Text(kind)
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(SAOPeekGauge.subjectTint(for: islandBody))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                    }
                    if warning == nil {
                        Text(SAOPeekGauge.label(for: islandBody))
                            .saoCaps(size: 8)
                            .foregroundStyle(V6Palette.paper.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: leadingMaxWidth, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(SAOPeekGauge.accessibilityLabel(for: islandBody))
            } else {
            HStack(spacing: 5) {
                Image(systemName: "diamond.fill")
                    .font(.system(size: 6, weight: .bold))
                    .foregroundStyle(SAOPeekGauge.subjectTint(for: islandBody))

                Text(SAOPeekGauge.label(for: islandBody))
                    .saoCaps(size: 11)
                    .foregroundStyle(V6Palette.paper.opacity(0.92))

                if let kind = SAOPeekGauge.subjectKind(for: islandBody) {
                    Text(SAOPeekGauge.visibleSubjectKind(kind))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(SAOPeekGauge.subjectTint(for: islandBody).opacity(0.9))
                }

                if !isAgentWaiting {
                    ZStack(alignment: .leading) {
                        SAOGaugeShape(fraction: 1, isTrack: true)
                            .fill(V6Palette.paper.opacity(0.14))
                        SAOGaugeShape(fraction: level.fraction)
                            .fill(level.tint)
                            .opacity(urgent && !urgentSettled ? (urgentPulse ? 1 : 0.4) : 1)
                            .cappedPulse($urgentPulse, settled: $urgentSettled, isActive: urgent, period: 0.9, restartOn: SAOPeekGauge.label(for: islandBody))
                    }
                    .frame(width: 44, height: 6)

                }

                Text(SAOPeekGauge.displayedElapsed(for: islandBody))
                    .font(.islandMono(size: 11))
                    .foregroundStyle(V6Palette.paper.opacity(0.62))

                if showsEventTitle, let eventTitle = SAOPeekGauge.eventTitle(for: islandBody) {
                    Text(eventTitle)
                        .font(.islandText(size: 11))
                        .foregroundStyle(V6Palette.paper.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: IslandClosedContent.peekEventTitleMaxWidth, alignment: .leading)
                } else if showsEventTitle, let sessionTitle = SAOPeekGauge.sessionTitle(for: islandBody) {
                    Text(sessionTitle)
                        .font(.islandText(size: 11))
                        .foregroundStyle(V6Palette.paper.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: IslandClosedContent.peekSessionTitleMaxWidth, alignment: .leading)
                }

                if !isAgentWaiting, others > 0 {
                    SAOPeekTailStrip(count: others, isWaiting: SAOPeekGauge.tailIsWaiting(for: islandBody))
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(SAOPeekGauge.accessibilityLabel(for: islandBody))
            }
        }
    }
}

private struct SAOPeekMacBookCompactTail: View {
    let islandBody: IslandClosedBody

    var body: some View {
        HStack(spacing: 3) {
            Text(SAOPeekGauge.displayedElapsed(for: islandBody))
                .font(.islandMono(size: 8, weight: .semibold))
                .foregroundStyle(V6Palette.paper.opacity(0.85))
                .fixedSize()
            let others = SAOPeekGauge.othersCount(for: islandBody)
            if SAOPeekGauge.isUrgent(islandBody), others > 0 {
                Text("+\(others)")
                    .font(.islandMono(size: 8, weight: .semibold))
                    .foregroundStyle(V6Palette.paper.opacity(0.62))
                    .fixedSize()
            }
        }
        .accessibilityHidden(true)
    }
}

/// The trailing "+N" count, redrawn as a strip of blocks instead of a number:
/// still-waiting things breathe statusYellow, everything else (calendar
/// entries further ahead) sits dim and still.
private struct SAOPeekTailStrip: View {
    let count: Int
    let isWaiting: Bool
    @State private var breathe = false
    @State private var settled = false

    var body: some View {
        SAOBlockStrip(
            cells: count,
            cellSize: CGSize(width: 8, height: 8),
            gap: 2,
            color: isWaiting ? SAOGrammar.Palette.statusYellow : V6Palette.paper.opacity(0.22)
        )
        .opacity(isWaiting && !settled ? (breathe ? 1 : 0.55) : 1)
        .cappedPulse($breathe, settled: $settled, isActive: isWaiting, period: 0.7, restartOn: count)
    }
}

/// A temporary closed-island message — the timer finished, the track
/// changed — drawn in place of the peek gauge for as long as it lives.
struct SAOSneakPeekView: View {
    let peek: IslandSneakPeek

    var body: some View {
        switch peek.kind {
        case .lockScan:
            LockScanPeekView(peek: peek)
        case .hudGauge:
            HUDGaugePeekView(peek: peek)
        default:
            HStack(spacing: 5) {
                Image(systemName: peek.icon)
                    .font(.islandMono(size: 10, weight: .semibold))
                    .foregroundStyle(V6Palette.paper.opacity(0.92))

                Text(peek.text)
                    .font(.islandMono(size: 11))
                    .foregroundStyle(V6Palette.paper.opacity(0.92))

                if let gauge = peek.gauge {
                    ZStack(alignment: .leading) {
                        SAOGaugeShape(fraction: 1, isTrack: true)
                            .fill(V6Palette.paper.opacity(0.14))
                        SAOGaugeShape(fraction: gauge)
                            .fill(SAOGrammar.Palette.hpLimeEnd)
                    }
                    .frame(width: 44, height: 6)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// A system HUD gauge — volume, brightness, or the keyboard backlight —
/// drawn as `HUDStepper`'s 16 discrete blocks rather than the continuous
/// fill the generic sneak-peek gauge above uses. Matches the stepped feel of
/// the key presses driving it: each plain press moves exactly one block.
private struct HUDGaugePeekView: View {
    let peek: IslandSneakPeek
    private static let totalSegments = 16
    private static let segmentWidth: CGFloat = 2
    private static let segmentGap: CGFloat = 1.5

    private var litSegments: Int {
        HUDStepper.segments(level: peek.gauge ?? 0)
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: peek.icon)
                .font(.islandMono(size: 10, weight: .semibold))
                .foregroundStyle(V6Palette.paper.opacity(0.92))

            HStack(spacing: Self.segmentGap) {
                ForEach(0..<Self.totalSegments, id: \.self) { index in
                    SAOGaugeShape(fraction: 1, isTrack: true)
                        .fill(index < litSegments ? SAOGrammar.Palette.hpLimeEnd : V6Palette.paper.opacity(0.16))
                        .frame(width: Self.segmentWidth, height: 6)
                }
            }

            Text(peek.text)
                .font(.islandMono(size: 11))
                .foregroundStyle(V6Palette.paper.opacity(0.92))
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// The width `IslandSneakPeek.intrinsicWidth()` reserves for this layout.
    static var reservedWidth: CGFloat {
        CGFloat(totalSegments) * segmentWidth + CGFloat(totalSegments - 1) * segmentGap
    }
}

/// The unlock greeting: a small ring that resolves into a check (or, if the
/// camera saw a face early enough, a face glyph) sitting beside the name.
///
/// `elapsed` is derived from `peek.until` and `LockScanSequence.duration`
/// rather than carried as a field on the peek itself — the sequence's own
/// timing is the only clock this needs, and `TimelineView` supplies the
/// ticks to read it against.
private struct LockScanPeekView: View {
    let peek: IslandSneakPeek

    private var startedAt: Date {
        peek.until.addingTimeInterval(-LockScanSequence.duration)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { context in
            let elapsed = context.date.timeIntervalSince(startedAt)
            let hasLanded = LockScanSequence.phase(at: elapsed) != .scanning

            HStack(spacing: 5) {
                ZStack {
                    SAORingView(
                        progress: LockScanSequence.ringProgress(at: elapsed),
                        count: 1,
                        tint: hasLanded ? SAOGrammar.Palette.hpLimeEnd : SAOGrammar.Palette.systemCyan,
                        lineWidth: 1.5
                    )
                    if hasLanded {
                        // `peek.icon` doubles as the camera's answer here: the
                        // greeting is presented again with a face glyph the
                        // moment a face is seen early enough, in place of the
                        // "person.crop.circle" placeholder it started with.
                        Image(systemName: peek.icon == "face.smiling" ? "face.smiling" : "checkmark")
                            .font(.islandMono(size: 8, weight: .bold))
                            .foregroundStyle(SAOGrammar.Palette.hpLimeEnd)
                    }
                }
                .frame(width: 16, height: 16)

                Text(peek.text)
                    .saoCaps(size: 11, text: peek.text)
                    .foregroundStyle(V6Palette.paper.opacity(0.92))
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Trailing accessory

/// The one thing the closed island shows besides the body: a timer, what's
/// playing, that the camera is watching, or that the shelf has something on
/// it. Never more than one at a time — `IslandClosedArbiter` already decided
/// which.
struct IslandClosedAccessoryView: View {
    let accessory: IslandClosedAccessory

    var body: some View {
        Group {
            switch accessory {
            case .meetingRecording(let minutes):
                // Red, always: a recorder that is running must read as running
                // at a glance, whatever else the island is showing.
                HStack(spacing: 3) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .shadow(color: Color.red.opacity(0.7), radius: 3)
                    Text("\(minutes)m")
                        .font(.islandMono(size: 11, weight: .semibold))
                        .foregroundStyle(V6Palette.paper.opacity(0.85))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(LanguageManager.shared.t("meeting.recording"))
            case .timer(let remainingMinutes, _):
                Text("\(remainingMinutes)m")
                    .font(.islandMono(size: 11, weight: .semibold))
                    .foregroundStyle(V6Palette.paper.opacity(0.85))
            case .nowPlaying(let isPlaying, let artworkThumbnailPNG):
                HStack(spacing: 4) {
                    if let artworkThumbnailPNG, let image = NSImage(data: artworkThumbnailPNG) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 14, height: 14)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    }
                    NowPlayingVisualiser(isPlaying: isPlaying)
                }
            case .automation:
                // mitama Browser is driving a page — show a small automation lamp
                Image(systemName: "bolt.circle.fill")
                    .font(.islandMono(size: 9, weight: .semibold))
                    .foregroundStyle(IslandThemes.current.statusTints.running.opacity(0.92))
                    // 字のないランプは読み上げにも、撮った絵の検査にも
                    // 出てこない。名前を付けておく。
                    .accessibilityLabel(LanguageManager.shared.t("island.signal.automation"))
            case .cameraWatching:
                // The same glyph the peek band used to draw for this — macOS
                // lights its own camera indicator for as long as the device
                // runs, and this is the island's only way to say why.
                Image(systemName: "hand.raised.fill")
                    .font(.islandMono(size: 9, weight: .semibold))
                    .foregroundStyle(IslandThemes.current.statusTints.waitingForAnswer.opacity(0.92))
                    .accessibilityLabel(LanguageManager.shared.t("island.signal.camera"))
            case .shelf(let count):
                HStack(spacing: 3) {
                    Image(systemName: "tray.full")
                        .font(.islandMono(size: 9, weight: .semibold))
                        .foregroundStyle(V6Palette.paper.opacity(0.7))
                    Text("\(count)")
                        .font(.islandMono(size: 11))
                        .foregroundStyle(V6Palette.paper.opacity(0.7))
                }
            case .heldInterruption:
                // Dimmer than the rest: everything else here is happening, and
                // this one is only a place being kept.
                Image(systemName: "bookmark.fill")
                    .font(.islandMono(size: 9, weight: .semibold))
                    .foregroundStyle(V6Palette.paper.opacity(0.55))
                    .accessibilityLabel(LanguageManager.shared.t("focusCard.title"))
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Reserved width for `accessory` alone — no leading gap; the caller adds
    /// that when it decides the accessory fits.
    static func intrinsicWidth(of accessory: IslandClosedAccessory) -> CGFloat {
        let charWidth: CGFloat = 7.2
        switch accessory {
        case .meetingRecording(let minutes):
            return 7 + 3 + CGFloat("\(minutes)m".count) * charWidth
        case .timer(let remainingMinutes, _):
            return CGFloat("\(remainingMinutes)m".count) * charWidth
        case .nowPlaying(_, let artworkThumbnailPNG):
            return artworkThumbnailPNG != nil ? 14 + 4 + 14 : 14
        case .automation:
            return 11
        case .cameraWatching:
            return 11
        case .shelf(let count):
            return 11 + CGFloat("\(count)".count) * charWidth
        case .heldInterruption:
            return 11
        }
    }
}

/// A 3-bar pseudo visualiser: bars only move while something is actually
/// playing, so a paused track reads as at-rest rather than as broken.
private struct NowPlayingVisualiser: View {
    let isPlaying: Bool
    @State private var animate = false
    @State private var settled = false

    private static let barHeights: [CGFloat] = [4, 8, 5]

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(Self.barHeights.enumerated()), id: \.offset) { _, height in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(V6Palette.paper.opacity(0.85))
                    .frame(width: 2, height: isPlaying && (animate || settled) ? height : height * 0.4)
            }
        }
        .frame(width: 14, height: 8, alignment: .bottom)
        .cappedPulse($animate, settled: $settled, isActive: isPlaying, period: 0.5, restartOn: isPlaying)
    }
}

// MARK: - Closed content sizing

@MainActor
extension IslandClosedContent {
    private static let peekCharWidth: CGFloat = 7.2   // Departure Mono at 11pt
    private static let peekDotWidth: CGFloat = 6 + 5
    private static let peekGaugeWidth: CGFloat = 44
    private static let peekInnerGap: CGFloat = 5
    private static let peekTailCell: CGFloat = 8
    private static let peekTailGap: CGFloat = 2
    /// Room reserved for a just-started meeting's title, on layouts that show
    /// one — kept in sync with the `.frame(maxWidth:)` `SAOPeekGaugeView`
    /// actually draws it at, so the two can never disagree.
    fileprivate static let peekEventTitleMaxWidth: CGFloat = 90
    fileprivate static let peekSessionTitleMaxWidth: CGFloat = 56

    private func tailStripWidth(cells: Int) -> CGFloat {
        guard cells > 0 else { return 0 }
        return CGFloat(cells) * Self.peekTailCell + CGFloat(max(0, cells - 1)) * Self.peekTailGap
    }

    /// The body/peek-area's own width — the glyph, gaps, padding, and any
    /// accessory are the pill's job, not this content's. Combining them here
    /// used to double-count the accessory (once through this method, again
    /// through the pill's own accessory block) and left the accessory-drop
    /// decision blind to the glyph/padding/gaps that actually eat into the
    /// same budget — see `V6ClosedPill.macbookLayout(...)`, the single place
    /// that now owns the full-width math.
    ///
    /// `showsEventTitle` mirrors whichever layout is asking: the MacBook
    /// layout never reserves room for a title, because the physical notch
    /// sits in exactly the space it would need.
    fileprivate func bodyWidth(showsEventTitle: Bool) -> CGFloat {
        guard let body else { return 0 }
        let label = SAOPeekGauge.label(for: body)
        let elapsed = SAOPeekGauge.displayedElapsed(for: body)
        let others = SAOPeekGauge.othersCount(for: body)
        let isAgentWaiting = if case .waiting = body { true } else { false }

        var width = Self.peekDotWidth
        width += CGFloat(label.count) * Self.peekCharWidth + Self.peekInnerGap
        if let kind = SAOPeekGauge.subjectKind(for: body) {
            let text = SAOPeekGauge.visibleSubjectKind(kind)
            width += Self.peekInnerGap + CGFloat(text.count) * 10
        }
        if !isAgentWaiting {
            width += Self.peekGaugeWidth + Self.peekInnerGap
        }
        width += Self.peekInnerGap + CGFloat(elapsed.count) * (isAgentWaiting ? 10 : Self.peekCharWidth)
        if showsEventTitle, SAOPeekGauge.eventTitle(for: body) != nil {
            width += Self.peekInnerGap + Self.peekEventTitleMaxWidth
        } else if showsEventTitle, SAOPeekGauge.sessionTitle(for: body) != nil {
            width += Self.peekInnerGap + Self.peekSessionTitleMaxWidth
        }
        if !isAgentWaiting, others > 0 {
            width += Self.peekInnerGap + tailStripWidth(cells: others)
        }
        return width
    }
}

extension IslandSneakPeek {
    /// Width the pill must reserve to show this sneak peek's icon, text, and
    /// optional gauge. Only meaningful when `text` isn't empty — the empty-text
    /// "shelf pop" draws nothing extra and asks for none.
    func intrinsicWidth() -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let charWidth: CGFloat = 7.2
        let textWidth = CGFloat(text.count) * charWidth
        if kind == .lockScan {
            // The 16pt ring in place of the usual small icon.
            return 16 + 5 + textWidth
        }
        let icon: CGFloat = 10 + 5
        if kind == .hudGauge {
            return icon + HUDGaugePeekView.reservedWidth + 5 + textWidth
        }
        let gaugeWidth: CGFloat = gauge != nil ? 44 + 5 : 0
        return icon + textWidth + gaugeWidth
    }
}

enum V6ClosedLayout: Equatable {
    case external
    case macbook
}

private enum RightSlotKey: Hashable {
    case count(Int)
    case agents(Int)

    init(_ content: IslandRightSlotContent) {
        switch content {
        case .count(let n):    self = .count(n)
        case .agents(let cs):  self = .agents(cs.count)
        }
    }
}
