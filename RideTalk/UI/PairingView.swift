import DeviceDiscoveryUI
import SwiftUI
import WiFiAware

struct PairingView: View {
    @EnvironmentObject private var model: RideAppModel

    var body: some View {
        ZStack {
            RideBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("全員のiPhoneを近くに置き、2台ずつペアリングします。基本は4台、必要な時だけ最大6台で使えます。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    stepCard(
                        number: "1",
                        title: "この端末を見つけてもらう",
                        detail: "相手のiPhoneで「近くの端末を探す」を開いてください。"
                    ) {
                        DevicePairingView(
                            .wifiAware(
                                .connecting(to: .rideTalkAudio, from: .userSpecifiedDevices)
                            )
                        ) {
                            PairingActionLabel(
                                title: "受信待機を開く",
                                icon: "dot.radiowaves.left.and.right"
                            )
                        } fallback: {
                            PairingUnavailableLabel()
                        }
                    }

                    stepCard(
                        number: "2",
                        title: "近くの端末を探す",
                        detail: "一覧から相手を選び、両方のiPhoneで許可します。"
                    ) {
                        DevicePicker(
                            .wifiAware(
                                .connecting(to: .userSpecifiedDevices, from: .rideTalkAudio)
                            )
                        ) { _ in
                            model.pairingDidChange()
                        } label: {
                            PairingActionLabel(
                                title: "端末を検索",
                                icon: "magnifyingglass"
                            )
                        } fallback: {
                            PairingUnavailableLabel()
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Label("完全メッシュの組み合わせ", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.headline)
                        Text("4台: 最大6組 / 6台: 最大15組")
                            .font(.system(.body, design: .rounded).weight(.bold))
                            .foregroundStyle(.cyan)
                        Text("同じ仲間とは初回だけ設定します。6台では全組を登録すると安定性が上がりますが、隊列で隣り合う端末同士だけでも中継できます。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))

                    Button("ペアリング完了") {
                        model.pairingDidChange()
                    }
                    .buttonStyle(RidePrimaryButtonStyle())
                }
                .padding(20)
            }
        }
        .navigationTitle("端末ペアリング")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func stepCard<Content: View>(
        number: String,
        title: String,
        detail: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Text(number)
                    .font(.headline.weight(.black))
                    .foregroundStyle(.black)
                    .frame(width: 30, height: 30)
                    .background(.mint, in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            content()
        }
        .padding(18)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(.white.opacity(0.08), lineWidth: 1)
        }
    }
}

private struct PairingActionLabel: View {
    let title: String
    let icon: String

    var body: some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(.cyan, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PairingUnavailableLabel: View {
    var body: some View {
        Label("Wi-Fi Awareを利用できません", systemImage: "exclamationmark.triangle.fill")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
    }
}
