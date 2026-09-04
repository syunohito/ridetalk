import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: RideAppModel

    var body: some View {
        Group {
            if model.isActive {
                RideView()
            } else {
                NavigationStack {
                    HomeView()
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct HomeView: View {
    @EnvironmentObject private var model: RideAppModel
    @State private var isStarting = false

    var body: some View {
        ZStack {
            RideBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    readinessCard
                    riderCard
                    groupLink
                    pairingLink
                    startButton
                    safetyNote
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
            }
        }
        .navigationTitle("RideTalk")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            StatusPill(
                text: "完全オフライン",
                icon: "network.slash",
                color: .mint
            )
            Text("圏外でも、\n仲間の声はつながる。")
                .font(.system(size: 38, weight: .black, design: .rounded))
                .tracking(-1.2)
            Text("基本4人、最大6人。Android親機のローカルWi-Fiを使い、iPhoneとAndroidが携帯回線なしで通話します。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var readinessCard: some View {
        VStack(spacing: 14) {
            ReadinessRow(
                icon: "antenna.radiowaves.left.and.right",
                title: "端末間通信",
                value: model.localNetworkSupported ? "利用可能" : "非対応",
                ready: model.localNetworkSupported
            )
            Divider().overlay(.white.opacity(0.08))
            ReadinessRow(
                icon: "headphones",
                title: "音声出力",
                value: model.audioRoute,
                ready: model.audioRoute != "音声出力なし"
            )
        }
        .padding(18)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(.white.opacity(0.08), lineWidth: 1)
        }
        .onAppear { model.refreshAudioRoute() }
    }

    private var riderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("表示名")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("ライダー", text: $model.displayName)
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
                .onSubmit { model.saveDisplayName() }
                .font(.title3.weight(.semibold))
                .padding(14)
                .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var pairingLink: some View {
        NavigationLink {
            PairingView()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundStyle(.cyan)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text("端末をペアリング")
                        .font(.headline)
                    Text("初回のみ・全員が停止中に設定")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
            .padding(18)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
    }

    private var groupLink: some View {
        NavigationLink {
            GroupManagementView()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "person.3.fill")
                    .font(.title2)
                    .foregroundStyle(.mint)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.selectedGroup?.name ?? "グループを作成・参加")
                        .font(.headline)
                    if let group = model.selectedGroup {
                        Text("参加コード \(group.joinCode) · \(group.memberIDs.count)台登録")
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("QRコードまたは6桁コードで参加")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
            .padding(18)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
    }

    private var startButton: some View {
        Button {
            isStarting = true
            Task {
                await model.startRide()
                isStarting = false
            }
        } label: {
            HStack {
                if isStarting {
                    ProgressView().tint(.black)
                } else {
                    Image(systemName: "play.fill")
                }
                Text(isStarting ? "開始しています" : "オフライン通話を開始")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(RidePrimaryButtonStyle())
        .disabled(!model.localNetworkSupported || model.selectedGroup == nil || isStarting)
    }

    private var safetyNote: some View {
        Label(
            "ペアリングと音声確認は必ず出発前に完了してください。走行中は画面を操作しないでください。",
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(.footnote)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ReadinessRow: View {
    let icon: String
    let title: String
    let value: String
    let ready: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(ready ? .mint : .orange)
                .frame(width: 24)
            Text(title)
                .font(.subheadline.weight(.medium))
            Spacer()
            Text(value)
                .font(.caption.weight(.bold))
                .foregroundStyle(ready ? .mint : .orange)
                .lineLimit(1)
        }
    }
}

struct RideBackground: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(red: 0.035, green: 0.055, blue: 0.08),
                Color(red: 0.06, green: 0.10, blue: 0.13),
                Color.black
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}

struct StatusPill: View {
    let text: String
    let icon: String
    let color: Color

    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(color.opacity(0.14), in: Capsule())
            .overlay { Capsule().stroke(color.opacity(0.35), lineWidth: 1) }
    }
}

struct RidePrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline.weight(.bold))
            .foregroundStyle(.black)
            .padding(.vertical, 17)
            .background(
                configuration.isPressed ? Color.mint.opacity(0.72) : Color.mint,
                in: RoundedRectangle(cornerRadius: 18)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
