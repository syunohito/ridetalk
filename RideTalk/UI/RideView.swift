import SwiftUI

struct RideView: View {
    @EnvironmentObject private var model: RideAppModel
    @State private var showDiagnostics = false
    @State private var showAudioControls = false
    @State private var isStopping = false

    var body: some View {
        ZStack {
            RideBackground()

            VStack(spacing: 20) {
                topBar
                connectionBanner
                peerGrid
                Spacer(minLength: 8)
                controls
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showAudioControls) {
            AudioControlsView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
        }
    }

    private var topBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("RIDETALK")
                    .font(.caption.weight(.black))
                    .tracking(2.4)
                    .foregroundStyle(.mint)
                Text(model.selectedGroup?.name ?? "オフライン通話")
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                Text("\(model.peers.count + 1) / \(RideLimits.maximumParticipantCount) 接続")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    showAudioControls = true
                } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.title3.weight(.semibold))
                        .frame(width: 46, height: 46)
                        .background(.white.opacity(0.09), in: Circle())
                }
                Button {
                    showDiagnostics = true
                } label: {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title3.weight(.semibold))
                        .frame(width: 46, height: 46)
                        .background(.white.opacity(0.09), in: Circle())
                }
            }
            .foregroundStyle(.white)
        }
    }

    private var connectionBanner: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .shadow(color: statusColor, radius: 6)
            Text(model.statusText)
                .font(.footnote.weight(.semibold))
                .lineLimit(2)
            Spacer()
            Image(systemName: "network.slash")
                .foregroundStyle(.mint)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.black.opacity(0.3), in: Capsule())
    }

    private var peerGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 12
        ) {
            localCard
            ForEach(model.peers) { peer in
                PeerCard(
                    peer: peer,
                    volume: model.volume(for: peer.id),
                    isMuted: model.mutedPeerIDs.contains(peer.id)
                )
            }
            ForEach(0..<emptySlotCount, id: \.self) { _ in
                emptyCard
            }
        }
    }

    private var emptySlotCount: Int {
        let participantCount = model.peers.count + 1
        let visibleCapacity = participantCount <= RideLimits.preferredParticipantCount
            ? RideLimits.preferredParticipantCount
            : RideLimits.maximumParticipantCount
        return max(0, visibleCapacity - participantCount)
    }

    private var localCard: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(model.isMuted ? Color.orange.opacity(0.2) : Color.mint.opacity(0.18))
                    .frame(width: 62, height: 62)
                Image(systemName: model.isMuted ? "mic.slash.fill" : "person.fill")
                    .font(.title2)
                    .foregroundStyle(model.isMuted ? .orange : .mint)
            }
            Text(model.displayName)
                .font(.headline)
                .lineLimit(1)
            Text(model.isMuted ? "ミュート中" : "自分")
                .font(.caption.weight(.semibold))
                .foregroundStyle(model.isMuted ? .orange : .secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 140)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(model.isMuted ? .orange.opacity(0.5) : .mint.opacity(0.35), lineWidth: 1.5)
        }
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 42))
                .foregroundStyle(.white.opacity(0.25))
            Text("接続待ち")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 140)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(.white.opacity(0.08), style: StrokeStyle(lineWidth: 1, dash: [6]))
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Button {
                model.isMuted.toggle()
            } label: {
                VStack(spacing: 7) {
                    Image(systemName: model.isMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.title2)
                    Text(model.isMuted ? "解除" : "ミュート")
                        .font(.caption.weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 76)
                .background(
                    model.isMuted ? Color.orange : Color.white.opacity(0.11),
                    in: RoundedRectangle(cornerRadius: 20)
                )
            }
            .foregroundStyle(model.isMuted ? .black : .white)

            Button {
                isStopping = true
                Task {
                    await model.stopRide()
                    isStopping = false
                }
            } label: {
                VStack(spacing: 7) {
                    if isStopping {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "phone.down.fill")
                            .font(.title2)
                    }
                    Text("終了")
                        .font(.caption.weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 76)
                .background(.red, in: RoundedRectangle(cornerRadius: 20))
            }
            .foregroundStyle(.white)
            .disabled(isStopping)
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .riding: .mint
        case .degraded, .connecting: .orange
        case .failed: .red
        default: .secondary
        }
    }
}

private struct PeerCard: View {
    let peer: RidePeer
    let volume: Float
    let isMuted: Bool

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(peer.isSpeaking ? Color.cyan.opacity(0.28) : Color.white.opacity(0.08))
                    .frame(width: 62, height: 62)
                Image(systemName: peer.isSpeaking ? "waveform" : "person.fill")
                    .font(.title2)
                    .foregroundStyle(peer.isSpeaking ? .cyan : .white.opacity(0.75))
            }
            Text(peer.displayName)
                .font(.headline)
                .lineLimit(1)
            HStack(spacing: 8) {
                Label(metricText, systemImage: signalIcon)
                Spacer(minLength: 0)
                Label(
                    isMuted ? "消音" : "\(Int((volume * 100).rounded()))%",
                    systemImage: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
                )
                .foregroundStyle(isMuted ? .orange : .secondary)
            }
            .font(.caption.weight(.semibold))
        }
        .frame(maxWidth: .infinity, minHeight: 140)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(peer.isSpeaking ? .cyan : .white.opacity(0.08), lineWidth: peer.isSpeaking ? 2 : 1)
        }
        .animation(.easeOut(duration: 0.16), value: peer.isSpeaking)
    }

    private var connectionText: String {
        switch peer.connection {
        case .connecting: "接続中"
        case .direct: "直接接続"
        case .relayed(let hops): "\(hops)ホップ"
        case .disconnected: "切断"
        }
    }

    private var metricText: String {
        if let signal = peer.signalStrength {
            let percent = Int((signal * 100).rounded())
            if let latency = peer.transmitLatencyMilliseconds {
                return "\(percent)% · \(Int(latency.rounded()))ms"
            }
            return "\(percent)% · \(connectionText)"
        }
        return connectionText
    }

    private var signalIcon: String {
        guard let signal = peer.signalStrength else { return "link" }
        switch signal {
        case 0.7...: return "wifi"
        case 0.4...: return "wifi.exclamationmark"
        default: return "exclamationmark.triangle.fill"
        }
    }
}

private struct AudioControlsView: View {
    @EnvironmentObject private var model: RideAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                RideBackground()
                List {
                    Section("全体の受話音量") {
                        HStack(spacing: 12) {
                            Image(systemName: "speaker.fill")
                            Slider(value: $model.outputVolume, in: 0...1)
                            Text("\(Int((model.outputVolume * 100).rounded()))%")
                                .font(.caption.monospacedDigit().weight(.bold))
                                .frame(width: 44, alignment: .trailing)
                        }
                    }

                    Section("参加者ごとの音量") {
                        if model.peers.isEmpty {
                            Text("参加者が接続すると調整できます")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(model.peers) { peer in
                            peerVolumeRow(peer)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("音量と個別ミュート")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }
                }
            }
        }
    }

    private func peerVolumeRow(_ peer: RidePeer) -> some View {
        let isMuted = model.mutedPeerIDs.contains(peer.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(peer.displayName)
                    .font(.headline)
                Spacer()
                Button {
                    model.toggleMute(for: peer.id)
                } label: {
                    Label(
                        isMuted ? "解除" : "個別ミュート",
                        systemImage: isMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                    )
                }
                .buttonStyle(.bordered)
                .tint(isMuted ? .mint : .orange)
            }
            HStack(spacing: 12) {
                Image(systemName: "speaker.fill")
                Slider(
                    value: Binding(
                        get: { model.volume(for: peer.id) },
                        set: { model.setVolume($0, for: peer.id) }
                    ),
                    in: 0...1
                )
                .disabled(isMuted)
                Text("\(Int((model.volume(for: peer.id) * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.bold))
                    .frame(width: 44, alignment: .trailing)
            }
        }
        .padding(.vertical, 5)
    }
}

private struct DiagnosticsView: View {
    @EnvironmentObject private var model: RideAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                RideBackground()
                List {
                    Section("現在") {
                        LabeledContent("音声出力", value: model.audioRoute)
                        LabeledContent("接続人数", value: "\(model.peers.count + 1)人")
                        LabeledContent("端末ID", value: String(model.localPeerID.rawValue.uuidString.prefix(8)))
                        LabeledContent(
                            "端末の直接接続能力",
                            value: "最大\(model.deviceDirectParticipantCapacity)台"
                        )
                    }
                    Section("イベント") {
                        if model.eventLog.isEmpty {
                            Text("記録はまだありません")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(model.eventLog, id: \.self) { event in
                                Text(event)
                                    .font(.caption.monospaced())
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("接続診断")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}
