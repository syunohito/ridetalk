import SwiftUI

struct PairingView: View {
    @EnvironmentObject private var model: RideAppModel

    var body: some View {
        ZStack {
            RideBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text("iPhoneとAndroidを混在させるため、Android 1台をローカルWi-Fi親機として使います。携帯回線やインターネットは不要です。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    stepCard(
                        number: "1",
                        title: "Androidで親機を開始",
                        detail: "Android版RideTalkで同じ6桁の参加コードを設定し、「親機になる」を押します。"
                    )

                    stepCard(
                        number: "2",
                        title: "親機のWi-Fiへ接続",
                        detail: "Androidに表示されたWi-Fi QRをiPhoneのカメラで読み取るか、SSIDとパスワードを設定アプリへ入力します。"
                    )

                    VStack(alignment: .leading, spacing: 12) {
                        Label("親機IPアドレス", systemImage: "network")
                            .font(.headline)
                        TextField("空欄なら自動検索（例 192.168.43.1）", text: $model.lanHostAddress)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .padding(14)
                            .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 14))
                        Text("通常は空欄のままBonjourで自動検索します。見つからない場合だけAndroid画面の親機IPを入力してください。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))

                    stepCard(
                        number: "3",
                        title: "全員が通話を開始",
                        detail: "同じ参加コードを使い、停車中に音声とヘッドセットを確認してから出発してください。"
                    )

                    Button("接続情報を保存") {
                        model.pairingDidChange()
                    }
                    .buttonStyle(RidePrimaryButtonStyle())
                }
                .padding(20)
            }
        }
        .navigationTitle("Android親機へ接続")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func stepCard(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.headline.weight(.black))
                .foregroundStyle(.black)
                .frame(width: 30, height: 30)
                .background(.mint, in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(.white.opacity(0.08), lineWidth: 1)
        }
    }
}
