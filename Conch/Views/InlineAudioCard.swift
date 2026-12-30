import AVFoundation
import SwiftUI

/// 一段音频（agent 生成的音乐、语音等）在聊天气泡里直接播放。
/// 文件还在电脑上时先经 SFTP 下载并缓存，之后从本地播放。
struct InlineAudioCard: View {
    let attachment: Attachment
    /// 取一份本地副本（历史里的音频只在电脑上）。
    var fetch: ((Attachment) async throws -> URL)?

    @State private var player: AVPlayer?
    @State private var isPlaying = false
    @State private var isLoading = true
    @State private var failure: String?
    @State private var current: Double = 0
    @State private var duration: Double = 0
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggle) {
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.15))
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.tint)
                    }
                }
                .frame(width: 42, height: 42)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(player == nil)

            VStack(alignment: .leading, spacing: 4) {
                Text(attachment.name)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let failure {
                    Text(failure).font(.caption2).foregroundStyle(.orange)
                } else {
                    Slider(value: $current, in: 0...max(duration, 0.01)) { editing in
                        if !editing {
                            player?.seek(to: CMTime(seconds: current, preferredTimescale: 600),
                                         toleranceBefore: .zero, toleranceAfter: .zero)
                        }
                    }
                    .tint(.accentColor)
                }
                HStack(spacing: 6) {
                    Text(Self.clock(current))
                    Spacer(minLength: 0)
                    Text(Self.clock(duration))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: attachment.id) { await load() }
        .onDisappear { teardown() }
    }

    private func load() async {
        teardown()
        player = nil
        isPlaying = false
        current = 0
        duration = 0
        failure = nil
        isLoading = true
        var url = attachment.localURL
        if url == nil, let fetch {
            url = try? await fetch(attachment)
        }
        guard !Task.isCancelled else { return }
        guard let url else {
            failure = String(localized: "音频下载失败")
            isLoading = false
            return
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        self.player = player

        if let seconds = try? await item.asset.load(.duration).seconds, seconds.isFinite, seconds > 0 {
            duration = seconds
        }
        guard !Task.isCancelled else {
            teardown()
            return
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak player] time in
            let seconds = time.seconds
            guard seconds.isFinite else { return }
            current = seconds
            if duration <= 0, let itemDuration = player?.currentItem?.duration.seconds,
               itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak player] _ in
            isPlaying = false
            current = 0
            player?.seek(to: .zero)
        }
        isLoading = false
    }

    private func toggle() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            #if os(iOS)
            // 静音拨片打开也能出声，和系统播放器一致。
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
            #endif
            if duration > 0, current >= duration - 0.05 {
                player.seek(to: .zero)
                current = 0
            }
            player.play()
            isPlaying = true
        }
    }

    private func teardown() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
        isLoading = false
    }

    private static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let minutes = total / 60
        let rest = total % 60
        if minutes >= 60 {
            return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, rest)
        }
        return String(format: "%d:%02d", minutes, rest)
    }
}
