import AppKit
import CallRecorderCore
import SwiftUI

/// The colours a voice is drawn in.
///
/// One colour follows one voice across the surfaces that show it: the bar on the timeline, the chip
/// that names the row, and the card that names the voice. Eight hues cover the voices a call holds
/// and a ninth row starts the list again, from a colour that has been off the screen for seven rows.
enum SpeakerPalette {
    static let colors: [Color] = [
        Color(red: 0.23, green: 0.51, blue: 0.96),
        Color(red: 0.87, green: 0.40, blue: 0.20),
        Color(red: 0.13, green: 0.70, blue: 0.36),
        Color(red: 0.85, green: 0.58, blue: 0.09),
        Color(red: 0.90, green: 0.30, blue: 0.60),
        Color(red: 0.10, green: 0.55, blue: 0.35),
        Color(red: 0.55, green: 0.36, blue: 0.93),
        Color(red: 0.85, green: 0.26, blue: 0.28),
    ]

    static func color(at index: Int) -> Color {
        guard !colors.isEmpty else { return .accentColor }
        let wrapped = ((index % colors.count) + colors.count) % colors.count
        return colors[wrapped]
    }
}

/// One call's voices drawn against its recording, with the recording under them.
///
/// Naming a voice is a listening task, and the picture is what makes it a short one: a row per
/// voice, a bar for every stretch it spoke, and a click that plays the bar. The rows carry the same
/// colours as the cards below, so the voice being named is the voice that was heard.
struct SpeakerTimelineView: View {
    let timeline: SpeakerTimeline
    var audioURL: URL?
    /// The player the window shares with the cards below.
    ///
    /// One recording, one player: pressing play on a sample has to move the playhead on the picture
    /// the user is looking at, and two players over the same audio would answer with two voices.
    /// A render passes nothing and gets a player of its own that is never started.
    var playback: CallPlayback?
    /// The voice whose card the window has opened below the picture.
    var selectedClusterID: SpeakerClusterID?
    /// The screen photographs this call kept, placed on the same clock as its voices.
    var screenshots: [CallScreenshot] = []
    /// Called when a row or one of its bars is clicked, with the voice behind it.
    var onSelect: ((SpeakerClusterID) -> Void)?

    @State private var ownPlayback = CallPlayback()
    @State private var zoom: Double = 1
    @State private var follows = true
    @State private var pinchStart: Double?
    @State private var scroll = ScrollPosition()
    @State private var containerWidth: CGFloat = 0
    @State private var offsetX: CGFloat = 0
    @State private var selectedScreenshotID: String?
    @State private var presentedScreenshot: CallScreenshot?

    private let laneHeight: CGFloat = 22
    private let laneGap: CGFloat = 4
    private let rulerHeight: CGFloat = 18
    private let labelWidth: CGFloat = 112
    private let overviewHeight: CGFloat = 26
    private let screenshotLaneHeight: CGFloat = 34
    /// How many rows are on screen at once. Every voice has a row: a call with more voices than
    /// this scrolls, where it used to draw the first eight and leave the rest off the picture
    /// entirely, which on 2026-09-24 hid two voices that were waiting to be named.
    private let maximumVisibleRows = 12

    var body: some View {
        VStack(alignment: .leading, spacing: CR.Space.item) {
            playerRow
            if selectedScreenshot != nil { screenshotPreview }
            timelineHeader
            lanes
        }
        .padding(CR.Space.item)
        .crSurface(.rounded(CR.Radius.large))
        .task(id: audioURL) {
            player.load(audioURL)
        }
        .onDisappear { player.pause() }
        .onChange(of: player.positionMs) { _, position in
            followPlayhead()
            // The small window follows the recording, so the picture on screen belongs to the
            // moment being heard rather than to whatever was chosen before playback started.
            guard !screenshots.isEmpty else { return }
            let nearest = ScreenshotSelection.nearest(to: position, among: screenshots)?.id
            if nearest != selectedScreenshotID { selectedScreenshotID = nearest }
        }
        .task(id: screenshots) {
            guard !screenshots.isEmpty else {
                selectedScreenshotID = nil
                return
            }
            if let selectedScreenshotID,
                screenshots.contains(where: { $0.id == selectedScreenshotID })
            {
                return
            }
            selectedScreenshotID = ScreenshotSelection.nearest(
                to: player.positionMs,
                among: screenshots
            )?.id
        }
        .sheet(item: $presentedScreenshot) { screenshot in
            ScreenshotViewer(screenshot: screenshot)
        }
    }

    /// The recording this picture plays, whichever player the window handed over.
    private var player: CallPlayback { playback ?? ownPlayback }

    // MARK: - Derived

    /// The length the picture covers. The recording answers when it is longer than the words: a
    /// call that ends with four minutes of silence is drawn with that silence.
    private var durationMs: Int {
        // A call whose audio was cleaned up still has its pictures, and the ruler has to reach the
        // last of them or every mark would sit past the right edge of the track.
        let lastScreenshot = screenshots.last?.offsetMs ?? 0
        return max(1, max(timeline.durationMs, max(player.durationMs, lastScreenshot + 1_000)))
    }

    private var rows: [SpeakerTimeline.Lane] { timeline.lanes }

    private var contentWidth: CGFloat { max(containerWidth, 1) * zoom }

    private var lanesHeight: CGFloat {
        max(0, CGFloat(rows.count) * (laneHeight + laneGap) - laneGap)
    }

    private var screenshotTrackHeight: CGFloat {
        screenshots.isEmpty ? 0 : screenshotLaneHeight + laneGap
    }

    /// How much of the rows is on screen before the rest is scrolled to.
    private var visibleLanesHeight: CGFloat {
        let visibleRows =
            rows.count > maximumVisibleRows
            ? CGFloat(maximumVisibleRows) * (laneHeight + laneGap) - laneGap
            : lanesHeight
        return visibleRows + screenshotTrackHeight
    }

    private var tickStepMs: Int { TimelineTicks.step(durationMs: durationMs, width: contentWidth) }

    private func contentX(ofMs milliseconds: Int) -> CGFloat {
        CGFloat(milliseconds) / CGFloat(durationMs) * contentWidth
    }

    private func milliseconds(at x: CGFloat) -> Int {
        guard contentWidth > 0 else { return 0 }
        let ratio = min(max(0, x / contentWidth), 1)
        return Int(ratio * CGFloat(durationMs))
    }

    private var selectedScreenshot: CallScreenshot? {
        if let selectedScreenshotID,
            let selected = screenshots.first(where: { $0.id == selectedScreenshotID })
        {
            return selected
        }
        return screenshots.first
    }

    // MARK: - Player

    private var playerRow: some View {
        HStack(spacing: CR.Space.item) {
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: CR.Icon.circle, height: CR.Icon.circle)
                    .background(CR.Tone.working.color, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(player.url == nil || player.durationMs == 0)
            // Space is what a player answers to, and the timeline is a listening surface: the
            // pointer stays on the rows while the recording runs, so the keyboard is the one way
            // to stop and start it without aiming. The shortcut belongs to the window, and a
            // popover over it keeps its own keys.
            .keyboardShortcut(.space, modifiers: [])
            .help(player.isPlaying ? "Pause" : "Play the recording")
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Text(timelineClock(player.positionMs))
                .font(CR.Font.caption.monospacedDigit())
                .foregroundStyle(CR.Ink.readable)

            positionTrack

            Text(timelineClock(durationMs))
                .font(CR.Font.caption.monospacedDigit())
                .foregroundStyle(CR.Ink.readable)

            if player.failure != nil {
                CRStatusChip(tone: .failed, text: "Recording unavailable")
                    .help("The audio file beside this call could not be opened. The words are safe.")
            }
        }
    }

    /// The position bar: a click or a drag moves the recording, as the system's own player does.
    private var positionTrack: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let fraction = Double(player.positionMs) / Double(durationMs)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: 5)
                Capsule()
                    .fill(CR.Tone.working.color)
                    .frame(width: width * min(max(fraction, 0), 1), height: 5)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5))
                    .frame(width: 11, height: 11)
                    .offset(x: min(max(width * min(max(fraction, 0), 1) - 5.5, 0), width - 11))
            }
            .frame(height: 12)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let ratio = min(max(0, value.location.x / width), 1)
                        player.seek(toMs: Int(ratio * Double(durationMs)))
                    }
            )
        }
        .frame(height: 12)
        .frame(maxWidth: .infinity)
        .help("Drag to move through the recording")
    }

    // MARK: - Header

    private var timelineHeader: some View {
        HStack(spacing: CR.Space.snug) {
            Text("Timeline")
                .font(CR.Font.headline)
            Text("\(timelineClock(player.positionMs)) / \(timelineClock(durationMs))")
                .font(CR.Font.caption.monospacedDigit())
                .foregroundStyle(CR.Ink.readable)
            Spacer(minLength: CR.Space.inner)
            Toggle("Follow", isOn: $follows)
                .toggleStyle(.checkbox)
                .font(CR.Font.caption)
                .help("Keep the playhead on screen while the recording plays")
            CRIconButton(icon: "minus", label: "Zoom out", alwaysVisible: true) {
                setZoom(zoom / 1.6)
            }
            .disabled(zoom <= 1)
            Text(String(format: "%.1f×", zoom))
                .font(CR.Font.caption.monospacedDigit())
                .foregroundStyle(CR.Ink.readable)
                .frame(width: 36)
            CRIconButton(icon: "plus", label: "Zoom in", alwaysVisible: true) {
                setZoom(zoom * 1.6)
            }
            CRButton(title: "Fit", help: "Show the whole recording") {
                setZoom(1)
                scroll.scrollTo(x: 0)
            }
        }
    }

    // MARK: - Lanes

    private var lanes: some View {
        VStack(alignment: .leading, spacing: CR.Space.inner) {
            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: CR.Space.inner) {
                    labelColumn
                    laneScroller
                }
            }
            .frame(height: rulerHeight + visibleLanesHeight)
            .scrollIndicators(rows.count > maximumVisibleRows ? .automatic : .hidden)
            overview
            hint
        }
    }

    private var labelColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The ruler sits above the first row, and the labels line up with the rows it rules.
            Color.clear.frame(width: labelWidth, height: rulerHeight)
            if !screenshots.isEmpty { screenshotLaneChip }
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, lane in
                if index > 0 || !screenshots.isEmpty {
                    Color.clear.frame(width: labelWidth, height: laneGap)
                }
                laneChip(lane, color: SpeakerPalette.color(at: index))
            }
        }
        .frame(width: labelWidth, alignment: .leading)
    }

    private var screenshotLaneChip: some View {
        HStack(spacing: CR.Space.snug) {
            Image(systemName: "camera")
                .font(.system(size: 10, weight: .semibold))
            Text("Screens")
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                // The row also holds a count and a spacer, and a compressible label loses that
                // contest: the chip read "Scree…" while the room for the whole word was there.
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            // Written without the locale's thousands separator: "3.190" beside a 112 point label
            // took the room the word "Screens" needed and left the chip reading "Scre…".
            Text(verbatim: String(screenshots.count))
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(CR.Ink.readable)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, CR.Space.snug)
        .frame(width: labelWidth, height: screenshotLaneHeight)
        .background(
            Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .help(
            "\(screenshots.count) screen photograph\(screenshots.count == 1 ? "" : "s")"
                + " · click the track to preview one"
        )
    }

    /// One row's name, and the control that opens the row's card below the picture.
    ///
    /// The chip is a button whenever the window can name the voice, which is whenever the voice
    /// has a cluster behind it: clicking a row is how somebody who hears the wrong name reaches the
    /// one place that can change it.
    @ViewBuilder
    private func laneChip(_ lane: SpeakerTimeline.Lane, color: Color) -> some View {
        let isSelected = lane.clusterID != nil && lane.clusterID == selectedClusterID
        let chip = laneChipBody(lane, color: color)
            .frame(width: labelWidth, height: laneHeight, alignment: .leading)
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(CR.Ink.action, lineWidth: isSelected ? 2 : 0)
                    .padding(-2)
            )
            .help(
                onSelect != nil && lane.clusterID != nil
                    ? "\(lane.label) spoke for \(timelineSpoken(lane.speakingMilliseconds)) · click to name or rename"
                    : "\(lane.label) spoke for \(timelineSpoken(lane.speakingMilliseconds))"
            )
        if let onSelect, let clusterID = lane.clusterID {
            Button {
                onSelect(clusterID)
            } label: {
                chip
            }
            .buttonStyle(.plain)
        } else {
            chip
        }
    }

    private func laneChipBody(_ lane: SpeakerTimeline.Lane, color: Color) -> some View {
        let speaking = lane.holds(player.positionMs)
        return HStack(spacing: CR.Space.snug) {
            Text(lane.label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .padding(.horizontal, CR.Space.snug)
                .frame(height: laneHeight)
                .background(color.opacity(speaking ? 1 : 0.85), in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(speaking ? 0.9 : 0), lineWidth: 1.5)
                )
            Spacer(minLength: 0)
            Text(timelineSpoken(lane.speakingMilliseconds))
                .font(.system(size: 9))
                .foregroundStyle(CR.Ink.readable)
                .lineLimit(1)
        }
    }

    private var laneScroller: some View {
        ScrollView(.horizontal) {
            TimelineLanes(
                timeline: timeline,
                rows: rows,
                screenshots: screenshots,
                selectedScreenshotID: selectedScreenshot?.id,
                durationMs: durationMs,
                positionMs: player.positionMs,
                rulerHeight: rulerHeight,
                laneHeight: laneHeight,
                laneGap: laneGap,
                screenshotLaneHeight: screenshotLaneHeight,
                tickStepMs: tickStepMs
            )
            .frame(width: contentWidth, height: rulerHeight + lanesHeight + screenshotTrackHeight)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                seek(to: location)
            }
        }
        .frame(height: rulerHeight + lanesHeight + screenshotTrackHeight)
        .scrollIndicators(.hidden)
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.x
        } action: { _, offset in
            offsetX = offset
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.containerSize.width
        } action: { _, width in
            containerWidth = width
        }
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let start = pinchStart ?? zoom
                    pinchStart = start
                    setZoom(start * value.magnification)
                }
                .onEnded { _ in pinchStart = nil }
        )
        .onHover { hovering in
            guard hovering else {
                NSCursor.arrow.set()
                return
            }
            NSCursor.pointingHand.set()
        }
    }

    /// The whole recording in miniature, with the part on screen drawn on it.
    private var overview: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            Canvas { context, size in
                TimelineOverview.draw(
                    in: &context,
                    size: size,
                    timeline: timeline,
                    durationMs: durationMs,
                    positionMs: player.positionMs,
                    visible: CGRect(
                        x: offsetX / max(contentWidth, 1) * width,
                        y: 0,
                        width: containerWidth / max(contentWidth, 1) * width,
                        height: size.height
                    )
                )
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let ratio = min(max(0, value.location.x / width), 1)
                        let centre = contentX(ofMs: Int(ratio * CGFloat(durationMs)))
                        scroll.scrollTo(
                            x: min(max(0, centre - containerWidth / 2), max(0, contentWidth - containerWidth))
                        )
                    }
            )
            .help("Drag to move the part of the recording on screen")
        }
        .frame(height: overviewHeight)
    }

    /// The small window onto the photograph currently chosen on the screenshot track.
    private var screenshotPreview: some View {
        HStack(spacing: CR.Space.inner) {
            if let screenshot = selectedScreenshot {
                Button {
                    presentedScreenshot = screenshot
                } label: {
                    LocalScreenshotImage(url: screenshot.url)
                        .frame(width: 128, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Open this screenshot larger")
                .accessibilityLabel("Open screenshot at \(timelineClock(screenshot.offsetMs))")
                VStack(alignment: .leading, spacing: CR.Space.tight) {
                    Text("Screenshot · \(timelineClock(screenshot.offsetMs))")
                        .font(CR.Font.callout.weight(.semibold))
                    Text("Click the picture to open it larger.")
                        .font(CR.Font.caption)
                        .foregroundStyle(CR.Ink.readable)
                }
                Spacer(minLength: CR.Space.inner)
                CRIconButton(icon: "chevron.left", label: "Previous screenshot", alwaysVisible: true) {
                    moveScreenshot(by: -1)
                }
                CRIconButton(icon: "chevron.right", label: "Next screenshot", alwaysVisible: true) {
                    moveScreenshot(by: 1)
                }
                CRButton(title: "Open", icon: "arrow.up.left.and.arrow.down.right") {
                    presentedScreenshot = screenshot
                }
            }
        }
    }

    private var hint: some View {
        Text(
            "Click a name to open its samples · click a bar to jump there · scroll to pan "
                + "· click the screenshot track to preview · pinch or − and + to zoom"
        )
            .font(CR.Font.caption)
            .foregroundStyle(CR.Ink.readable)
    }

    // MARK: - Actions

    /// Zooms about the middle of what is on screen, so zooming in does not lose the place.
    private func setZoom(_ value: Double) {
        let clamped = min(max(1, value), 40)
        guard abs(clamped - zoom) > 0.001 else { return }
        let centreMs = milliseconds(at: offsetX + containerWidth / 2)
        zoom = clamped
        let x = contentX(ofMs: centreMs) - containerWidth / 2
        scroll.scrollTo(x: min(max(0, x), max(0, contentWidth - containerWidth)))
    }

    /// Clicking a bar plays that bar; clicking anywhere else moves the recording there.
    private func seek(to location: CGPoint) {
        let scale = contentWidth / CGFloat(durationMs)
        guard scale > 0 else { return }
        let milliseconds = Int(location.x / scale)
        if !screenshots.isEmpty,
            location.y >= rulerHeight,
            location.y < rulerHeight + screenshotLaneHeight
        {
            selectScreenshot(at: milliseconds)
            player.seek(toMs: milliseconds)
            return
        }
        let row = Int(
            (location.y - rulerHeight - screenshotTrackHeight) / (laneHeight + laneGap)
        )
        if row >= 0, row < rows.count,
            let run = rows[row].runs.last(where: { $0.startMs <= milliseconds }),
            run.holds(milliseconds)
        {
            select(rows[row])
            player.play(fromMs: run.startMs)
            return
        }
        player.seek(toMs: milliseconds)
    }

    private func selectScreenshot(at milliseconds: Int) {
        selectedScreenshotID = ScreenshotSelection.nearest(to: milliseconds, among: screenshots)?.id
    }

    private func moveScreenshot(by step: Int) {
        guard let current = selectedScreenshot,
            let index = screenshots.firstIndex(where: { $0.id == current.id })
        else { return }
        let next = min(max(0, index + step), screenshots.count - 1)
        selectedScreenshotID = screenshots[next].id
        player.seek(toMs: screenshots[next].offsetMs)
    }

    /// Tells the window which voice was clicked, when the row has one behind it.
    private func select(_ lane: SpeakerTimeline.Lane) {
        guard let onSelect, let clusterID = lane.clusterID else { return }
        onSelect(clusterID)
    }

    /// Keeps the playhead where it can be seen, once the user asked for that.
    ///
    /// A scroll of their own turns the follow switch off, which is the same rule the live
    /// transcript follows: a view that pulls itself back while somebody is reading is worse than
    /// one that stops moving.
    private func followPlayhead() {
        guard follows, player.isPlaying, containerWidth > 0 else { return }
        let x = contentX(ofMs: player.positionMs)
        let margin = containerWidth * 0.2
        guard x < offsetX + margin || x > offsetX + containerWidth - margin else { return }
        scroll.scrollTo(x: min(max(0, x - containerWidth / 2), max(0, contentWidth - containerWidth)))
    }
}

/// The ruler and the bars, drawn in one canvas so a row and its label line up exactly.
private struct TimelineLanes: View {
    let timeline: SpeakerTimeline
    let rows: [SpeakerTimeline.Lane]
    let screenshots: [CallScreenshot]
    let selectedScreenshotID: String?
    let durationMs: Int
    let positionMs: Int
    let rulerHeight: CGFloat
    let laneHeight: CGFloat
    let laneGap: CGFloat
    let screenshotLaneHeight: CGFloat
    let tickStepMs: Int

    private var screenshotTrackHeight: CGFloat {
        screenshots.isEmpty ? 0 : screenshotLaneHeight + laneGap
    }

    var body: some View {
        Canvas { context, size in
            let scale = size.width / CGFloat(max(1, durationMs))
            drawGrid(in: &context, size: size, scale: scale)
            drawRuler(in: &context, size: size, scale: scale)
            drawRows(in: &context, size: size, scale: scale)
            drawScreenshots(in: &context, size: size, scale: scale)
            drawPlayhead(in: &context, size: size, scale: scale)
        }
    }

    private func drawGrid(in context: inout GraphicsContext, size: CGSize, scale: CGFloat) {
        var x: CGFloat = 0
        while x <= size.width {
            let line = Path { path in
                path.move(to: CGPoint(x: x, y: rulerHeight))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            context.stroke(line, with: .color(Color.primary.opacity(0.10)), lineWidth: 1)
            x += CGFloat(tickStepMs) * scale
        }
    }

    private func drawRuler(in context: inout GraphicsContext, size: CGSize, scale: CGFloat) {
        var milliseconds = 0
        while CGFloat(milliseconds) * scale <= size.width {
            let label = Text(timelineClock(milliseconds))
                .font(.system(size: 9))
                .foregroundStyle(Color.secondary)
            let resolved = context.resolve(label)
            let labelWidth = resolved.measure(in: CGSize(width: .infinity, height: rulerHeight)).width
            let x = CGFloat(milliseconds) * scale
            // The last tick sits on the right edge, where a label drawn to its right was clipped to
            // one character. It turns around there and is drawn to the left of its own mark.
            let fits = x + 4 + labelWidth <= size.width
            context.draw(
                resolved,
                at: CGPoint(x: fits ? x + 4 : x - 4, y: rulerHeight / 2),
                anchor: fits ? .leading : .trailing
            )
            milliseconds += tickStepMs
        }
    }

    private func drawRows(in context: inout GraphicsContext, size: CGSize, scale: CGFloat) {
        for (index, lane) in rows.enumerated() {
            let y =
                rulerHeight
                + screenshotTrackHeight
                + CGFloat(index) * (laneHeight + laneGap)
            let strip = Path(
                roundedRect: CGRect(x: 0, y: y, width: size.width, height: laneHeight),
                cornerRadius: 4
            )
            context.fill(strip, with: .color(Color.primary.opacity(0.06)))
            let color = SpeakerPalette.color(at: index)
            for run in lane.runs {
                let bar = CGRect(
                    x: CGFloat(run.startMs) * scale,
                    y: y,
                    width: max(2, CGFloat(run.durationMs) * scale),
                    height: laneHeight
                )
                let path = Path(roundedRect: bar, cornerRadius: 4)
                context.fill(path, with: .color(color))
                if run.holds(positionMs) {
                    context.stroke(path, with: .color(.white.opacity(0.95)), lineWidth: 2)
                }
            }
        }
    }

    private func drawScreenshots(in context: inout GraphicsContext, size: CGSize, scale: CGFloat) {
        guard !screenshots.isEmpty else { return }
        let y = rulerHeight
        let strip = Path(
            roundedRect: CGRect(x: 0, y: y, width: size.width, height: screenshotLaneHeight),
            cornerRadius: 4
        )
        context.fill(strip, with: .color(CR.Tone.working.color.opacity(0.08)))
        // Every photograph is a mark, even when an hour makes them one pixel apart. The selected
        // mark is the one the small preview under the timeline names.
        for screenshot in screenshots {
            let x = CGFloat(screenshot.offsetMs) * scale
            let selected = screenshot.id == selectedScreenshotID
            let mark = CGRect(
                x: x - (selected ? 1.5 : 0.5),
                y: y + 4,
                width: selected ? 3 : 1,
                height: screenshotLaneHeight - 8
            )
            context.fill(
                Path(roundedRect: mark, cornerRadius: 1),
                with: .color(CR.Tone.working.color.opacity(selected ? 1 : 0.55))
            )
        }
    }

    private func drawPlayhead(in context: inout GraphicsContext, size: CGSize, scale: CGFloat) {
        let x = CGFloat(positionMs) * scale
        let line = Path { path in
            path.move(to: CGPoint(x: x, y: rulerHeight - 4))
            path.addLine(to: CGPoint(x: x, y: size.height))
        }
        context.stroke(line, with: .color(Color.primary.opacity(0.75)), lineWidth: 1.5)
        let knob = Path { path in
            path.move(to: CGPoint(x: x, y: rulerHeight - 4))
            path.addLine(to: CGPoint(x: x - 4, y: rulerHeight - 10))
            path.addLine(to: CGPoint(x: x + 4, y: rulerHeight - 10))
            path.closeSubpath()
        }
        context.fill(knob, with: .color(Color.primary.opacity(0.75)))
    }
}

/// The whole recording in miniature.
private enum TimelineOverview {
    static func draw(
        in context: inout GraphicsContext,
        size: CGSize,
        timeline: SpeakerTimeline,
        durationMs: Int,
        positionMs: Int,
        visible: CGRect
    ) {
        let scale = size.width / CGFloat(max(1, durationMs))
        let lanes = timeline.lanes
        guard !lanes.isEmpty else { return }
        let rowHeight = max(1.5, (size.height - 2) / CGFloat(lanes.count))
        for (index, lane) in lanes.enumerated() {
            let y = 1 + CGFloat(index) * rowHeight
            let color = SpeakerPalette.color(at: index)
            for run in lane.runs {
                let bar = CGRect(
                    x: CGFloat(run.startMs) * scale,
                    y: y,
                    width: max(1, CGFloat(run.durationMs) * scale),
                    height: max(1, rowHeight - 0.8)
                )
                context.fill(Path(bar), with: .color(color))
            }
        }
        // What is off screen is dimmed, so the window onto the recording reads at a glance.
        let outside = Color.primary.opacity(0.35)
        let left = CGRect(x: 0, y: 0, width: max(0, visible.minX), height: size.height)
        let right = CGRect(
            x: min(size.width, visible.maxX),
            y: 0,
            width: max(0, size.width - visible.maxX),
            height: size.height
        )
        context.fill(Path(left), with: .color(outside))
        context.fill(Path(right), with: .color(outside))
        let window = Path(
            roundedRect: visible.intersection(CGRect(origin: .zero, size: size)).insetBy(dx: 0.5, dy: 0.5),
            cornerRadius: 3
        )
        context.stroke(window, with: .color(Color.primary.opacity(0.6)), lineWidth: 1)
        let playhead = CGRect(x: CGFloat(positionMs) * scale - 0.5, y: 0, width: 1.5, height: size.height)
        context.fill(Path(playhead), with: .color(Color.primary.opacity(0.8)))
    }
}

/// How far apart the ruler's marks are, given how wide the recording is drawn.
enum TimelineTicks {
    static let steps = [
        1_000, 2_000, 5_000, 10_000, 15_000, 30_000,
        60_000, 120_000, 300_000, 600_000, 900_000, 1_800_000,
    ]

    static func step(durationMs: Int, width: CGFloat) -> Int {
        let minimumSpacing: CGFloat = 72
        for step in steps where CGFloat(step) / CGFloat(max(1, durationMs)) * width >= minimumSpacing {
            return step
        }
        return steps.last ?? 60_000
    }
}

/// A time as a person reads it, in the length the recording needs.
func timelineClock(_ milliseconds: Int) -> String {
    let total = max(0, milliseconds / 1_000)
    let hours = total / 3_600
    let minutes = (total % 3_600) / 60
    let seconds = total % 60
    return hours > 0
        ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
        : String(format: "%d:%02d", minutes, seconds)
}

/// A voice's speaking time, as the number of minutes a reader wants.
func timelineSpoken(_ milliseconds: Int) -> String {
    let seconds = max(0, milliseconds / 1_000)
    if seconds < 60 { return "\(seconds)s" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes)m" }
    return "\(minutes / 60)h \(minutes % 60)m"
}

/// A photograph from the call's own folder, loaded once for the view that draws it.
private struct LocalScreenshotImage: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "camera")
                    .foregroundStyle(CR.Ink.readable)
            }
        }
        .task(id: url) {
            image = NSImage(contentsOf: url)
        }
    }
}

/// The full-size view of one screen photograph.
private struct ScreenshotViewer: View {
    let screenshot: CallScreenshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: CR.Space.item) {
            HStack(alignment: .firstTextBaseline, spacing: CR.Space.inner) {
                VStack(alignment: .leading, spacing: CR.Space.tight) {
                    Text("Screenshot · \(timelineClock(screenshot.offsetMs))")
                        .font(CR.Font.headline)
                    Text(screenshot.url.lastPathComponent)
                        .font(CR.Font.caption)
                        .foregroundStyle(CR.Ink.readable)
                }
                Spacer(minLength: CR.Space.item)
                CRButton(title: "Open in Preview", icon: "arrow.up.forward.app") {
                    NSWorkspace.shared.open(screenshot.url)
                }
                CRButton(title: "Close", kind: .primary) { dismiss() }
            }
            LocalScreenshotImage(url: screenshot.url)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(CR.Space.screen)
        .frame(minWidth: 900, minHeight: 620)
    }
}
