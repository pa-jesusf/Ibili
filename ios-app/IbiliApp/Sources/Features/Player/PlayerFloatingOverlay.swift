import AVFoundation
import SwiftUI

/// Only this overlay observes changes in ownership. Playback events never
/// invalidate the tab hierarchy, and the same AVPlayer survives navigation.
struct PlayerFloatingOverlay: View {
    @ObservedObject private var runtime = PlayerRuntimeCoordinator.shared

    var body: some View {
        if let model = runtime.floatingPlayer, let player = model.player {
            FloatingPlayerCard(model: model, player: player, coordinator: model.pictureInPicture)
                .id(model.currentSessionID)
        }
    }
}

private struct FloatingPlayerCard: View {
    let model: PlayerViewModel
    let player: AVPlayer
    @ObservedObject var coordinator: PlayerPictureInPictureCoordinator
    @State private var playing = false
    @State private var trailing = true
    @State private var bottom = true
    @GestureState private var drag = CGSize.zero

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let width = min(260, size.width * 0.62, size.height * 1.1)
            let height = width * 9 / 16
            let leadingX = width / 2 + 12
            let trailingX = max(leadingX, size.width - leadingX)
            let topY = height / 2 + 12
            let bottomY = max(topY, size.height - height / 2 - 70)
            let x = trailing ? trailingX : leadingX
            let y = bottom ? bottomY : topY
            card
                .frame(width: width, height: height)
                .background(.black)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        trailing = x + value.predictedEndTranslation.width > size.width / 2
                        bottom = y + value.predictedEndTranslation.height > size.height / 2
                    })
                .position(x: min(trailingX, max(leadingX, x + drag.width)),
                          y: min(bottomY, max(topY, y + drag.height)))
                .animation(.spring(response: 0.3, dampingFraction: 0.86), value: drag == .zero)
        }
        .onReceive(player.publisher(for: \.rate).receive(on: DispatchQueue.main)) { playing = $0 > 0 }
    }

    private var card: some View {
        ZStack {
            if coordinator.isCasting {
                VStack(spacing: 6) {
                    Label("正在投屏", systemImage: "airplayvideo")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(model.currentFeedItem?.title ?? "视频")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 36)
            } else if coordinator.isFloating {
                FloatingVideoSurface(player: player)
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
            }
            VStack {
                Spacer(minLength: 0)
                HStack {
                    Button { coordinator.closeFloating() } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("关闭小窗并暂停")
                    Spacer()
                    if coordinator.isCasting {
                        Button { skip(by: -10) } label: {
                            Image(systemName: "gobackward.10").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("后退 10 秒")
                        Spacer()
                    }
                    Button { model.handleRemotePlaybackIntent(playing ? .pause : .play) } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(playing ? "暂停" : "播放")
                    Spacer()
                    if coordinator.isCasting {
                        Button { skip(by: 10) } label: {
                            Image(systemName: "goforward.10").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("前进 10 秒")
                        Spacer()
                    }
                    Button { coordinator.restoreAndStop() } label: {
                        Image(systemName: "pip.exit").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("返回视频播放")
                }
                .font(.body.weight(.semibold))
                .padding(.horizontal, 6)
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }

    private func skip(by seconds: TimeInterval) {
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        _ = model.handleRemoteSeek(to: max(0, current + seconds))
    }
}

private struct FloatingVideoSurface: UIViewRepresentable {
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    let player: AVPlayer
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.player = player
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.playerLayer.player = nil
    }
}
