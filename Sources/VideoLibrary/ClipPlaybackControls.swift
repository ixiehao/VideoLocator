import AppKit
import AVFoundation
import MediaPlayback
import SwiftUI

enum ClipTimelineAction {
    case preview(Double)
    case release(Double)
    case cancel
    case seek(Double, resumePlayback: Bool)
}

@MainActor
struct ClipPlaybackControls: View {
    let player: AVPlayer?
    let duration: Double?
    let selectedTime: Double?
    let seeking: Bool
    let perform: (ClipTimelineAction) -> Void
    var sharedPosition: Double? = nil
    var toggleNativePlayback: (() -> Void)? = nil
    var stepNativePlayback: ((Int) -> Void)? = nil

    @StateObject private var clock = ClipPlaybackClock()
    @State private var drag: ClipTimelineDrag?
    @GestureState private var trackingTimeline = false
    @State private var showAudio = false
    @FocusState private var timelineFocused: Bool

    private var length: Double { duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0 }
    private var position: Double {
        let time = drag?.seconds ?? sharedPosition ?? (seeking || player == nil ? selectedTime : nil) ?? clock.seconds
        return min(length > 0 ? length : time, max(0, time))
    }

    var body: some View {
        VStack(spacing: 0) {
            if length > 0 { timeline }
            HStack(spacing: 2) {
                control("chevron-left", VL("后退一帧")) { step(-1) }
                    .disabled(length == 0 || seeking)
                if let player {
                    control(clock.playing ? "player-pause" : "player-play", clock.playing ? VL("暂停") : VL("播放")) {
                        togglePlayback(player)
                    }
                    .accessibilityIdentifier("clip-play-toggle")
                    .disabled(seeking)
                }
                control("chevron-right", VL("前进一帧")) { step(1) }
                    .disabled(length == 0 || seeking)
                Spacer(minLength: 5)
                Text(PlaybackTime.timecode(position))
                    .font(.system(.caption, design: .monospaced, weight: .semibold))
                    .foregroundStyle(drag == nil ? .primary : LibraryPalette.accent)
                    .accessibilityIdentifier("clip-current-time")
                Text("/ \(videoTime(length > 0 ? length : nil))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 5)
                if let player {
                    let silent = clock.muted || clock.volume == 0
                    control(silent ? "volume-off" : "volume", VL("音量")) { showAudio.toggle() }
                        .popover(isPresented: $showAudio, arrowEdge: .bottom) { audioSettings(player) }
                        .accessibilityValue(clock.muted ? VL("已静音") : clock.volume.formatted(.percent.precision(.fractionLength(0))))
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.bottom, 3)
        .background(LibraryPalette.canvas)
        .onChange(of: player, initial: true) { _, next in clock.attach(next) }
        .onDisappear {
            cancelDrag()
            clock.attach(nil)
        }
    }

    private var timeline: some View {
        GeometryReader { proxy in
            let track = max(1, proxy.size.width - 14)
            let fill = track * position / length
            let thumb = RoundedRectangle(cornerRadius: 5)
            HStack(spacing: 0) {
                Capsule().fill(LibraryPalette.rule)
                    .frame(height: 5)
                    .overlay(alignment: .leading) {
                        Capsule().fill(LibraryPalette.accent)
                            .frame(width: fill)
                    }
                    .overlay(alignment: .leading) {
                        thumb
                            .fill(LibraryPalette.surface)
                            .overlay(thumb.strokeBorder(LibraryPalette.accent, lineWidth: 2))
                            .frame(width: 12, height: drag == nil ? 13 : 17)
                            .offset(x: fill - 6)
                    }
                    .frame(height: 22)
            }
            .padding(.horizontal, 7)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($trackingTimeline) { _, tracking, _ in
                tracking = true
            }.onChanged { value in
                let x = value.location.x - 7
                let next: ClipTimelineDrag
                if let current = drag {
                    next = current.moving(to: x, width: track, duration: length, fine: NSEvent.modifierFlags.contains(.option))
                } else {
                    timelineFocused = true
                    next = ClipTimelineDrag(start: x, width: track, duration: length)
                }
                drag = next
                perform(.preview(next.seconds))
            }.onEnded { value in
                let x = value.location.x - 7
                let target = drag?.moving(to: x, width: track, duration: length,
                                          fine: NSEvent.modifierFlags.contains(.option)).seconds
                    ?? ClipTimelineDrag(start: x, width: track, duration: length).seconds
                drag = nil
                perform(.release(target))
            })
        }
        .frame(height: 23)
        .overlay {
            if timelineFocused {
                RoundedRectangle(cornerRadius: 5).strokeBorder(LibraryPalette.accent.opacity(0.55))
                    .allowsHitTesting(false)
            }
        }
        .focusable()
        .focused($timelineFocused)
        .onChange(of: trackingTimeline) { _, tracking in
            guard !tracking else { return }
            Task { @MainActor in
                if !trackingTimeline { cancelDrag() }
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { key in
            step(key.key == .leftArrow ? -1 : 1)
            return .handled
        }
        .onKeyPress(.space) {
            if let player { togglePlayback(player); return .handled }
            return .ignored
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { position }, set: { perform(.seek($0, resumePlayback: false)) }), in: 0...length) {
                Text(VL("视频进度"))
            }
            .accessibilityIdentifier("clip-timeline")
            .accessibilityValue(PlaybackTime.timecode(position))
        }
        .help(VL("单击或拖动定位，按住 Option 可细调，方向键逐帧"))
    }

    private func control(_ icon: String, _ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Tabler(name: icon, size: 14)
                .frame(width: 27, height: 25)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func audioSettings(_ player: AVPlayer) -> some View {
        VStack(spacing: 10) {
            Toggle(VL("静音"), isOn: $clock.muted)
                .onChange(of: clock.muted) { _, muted in player.isMuted = muted }
            Slider(value: $clock.volume, in: 0...1) { Text(VL("音量")) }
                .onChange(of: clock.volume) { _, volume in player.volume = Float(volume) }
        }
        .frame(width: 140)
        .padding(12)
    }

    private func togglePlayback(_ player: AVPlayer) {
        guard drag == nil, !seeking else { return }
        if let toggleNativePlayback { toggleNativePlayback(); return }
        if player.rate != 0 { player.pause() }
        else if length > 0, position >= length - 0.025 { perform(.seek(0, resumePlayback: true)) }
        else { player.play() }
    }

    private func step(_ direction: Int) {
        guard length > 0, !seeking, drag == nil else { return }
        if let stepNativePlayback { stepNativePlayback(direction); return }
        player?.pause()
        if let item = player?.currentItem, direction > 0 ? item.canStepForward : item.canStepBackward {
            item.step(byCount: direction)
        } else {
            let seconds = max(0, min(length, position + Double(direction) / 30))
            perform(.seek(seconds, resumePlayback: false))
        }
    }

    private func cancelDrag() {
        guard drag != nil else { return }
        drag = nil
        perform(.cancel)
    }
}

struct ClipTimelineDrag {
    private let x: CGFloat
    let seconds: Double

    init(start: CGFloat, width: CGFloat, duration: Double) {
        x = min(width, max(0, start))
        seconds = Double(x / width) * duration
    }

    private init(x: CGFloat, seconds: Double) {
        self.x = x
        self.seconds = seconds
    }

    func moving(to position: CGFloat, width: CGFloat, duration: Double, fine: Bool) -> Self {
        let bounded = min(width, max(0, position))
        let delta = Double((bounded - x) / width) * duration
        let target = seconds + delta * (fine ? 0.1 : 1)
        return Self(x: bounded, seconds: max(0, min(duration, target)))
    }
}

@MainActor
private final class ClipPlaybackClock: ObservableObject {
    @Published private(set) var seconds: Double = 0
    @Published private(set) var playing = false
    @Published var muted = false
    @Published var volume = 1.0

    private var player: AVPlayer?
    private var timeToken: Any?
    private var rateToken: NSKeyValueObservation?

    func attach(_ next: AVPlayer?) {
        if let timeToken { player?.removeTimeObserver(timeToken) }
        timeToken = nil
        rateToken = nil
        player = next
        seconds = finiteTime(next?.currentTime().seconds ?? 0)
        playing = next.map { $0.rate != 0 } ?? false
        muted = next?.isMuted ?? false
        volume = Double(next?.volume ?? 1)
        guard let next else { return }
        timeToken = next.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 24), queue: .main) { [weak self, weak next] time in
            MainActor.assumeIsolated {
                guard let self, self.player === next else { return }
                self.seconds = self.finiteTime(time.seconds)
            }
        }
        rateToken = next.observe(\.rate, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.player === player else { return }
                self.playing = player.rate != 0
            }
        }
    }

    private func finiteTime(_ value: Double) -> Double { value.isFinite && value >= 0 ? value : 0 }
}
