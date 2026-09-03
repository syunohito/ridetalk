import SwiftUI

struct GroupManagementView: View {
    @EnvironmentObject private var model: RideAppModel
    @State private var showingCreate = false
    @State private var showingJoin = false
    @State private var invitationGroup: RideGroup?

    var body: some View {
        ZStack {
            RideBackground()

            if model.groups.isEmpty {
                ContentUnavailableView {
                    Label("グループがありません", systemImage: "person.3")
                } description: {
                    Text("新しく作成するか、QRコードまたは6桁の参加コードで参加してください。")
                } actions: {
                    Button("グループを作成") { showingCreate = true }
                        .buttonStyle(RidePrimaryButtonStyle())
                    Button("グループに参加") { showingJoin = true }
                        .buttonStyle(.bordered)
                }
                .padding(24)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(model.groups) { group in
                            groupCard(group)
                        }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("グループ")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("新しく作成", systemImage: "plus") { showingCreate = true }
                    Button("コードで参加", systemImage: "qrcode.viewfinder") { showingJoin = true }
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
            }
        }
        .sheet(isPresented: $showingCreate) {
            CreateGroupView().environmentObject(model)
        }
        .sheet(isPresented: $showingJoin) {
            JoinGroupView().environmentObject(model)
        }
        .sheet(item: $invitationGroup) { group in
            GroupInviteView(group: group)
        }
    }

    private func groupCard(_ group: RideGroup) -> some View {
        let isSelected = model.selectedGroupCode == group.joinCode

        return VStack(alignment: .leading, spacing: 14) {
            Button {
                model.selectGroup(code: group.joinCode)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(isSelected ? .mint : .secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.name)
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("参加コード  \(group.joinCode)")
                            .font(.system(.subheadline, design: .monospaced).weight(.bold))
                            .foregroundStyle(.cyan)
                    }
                    Spacer()
                    Text("\(group.memberIDs.count)台登録")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            HStack {
                Button("QRを表示", systemImage: "qrcode") {
                    invitationGroup = group
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)

                Spacer()

                Button("削除", systemImage: "trash", role: .destructive) {
                    model.deleteGroup(code: group.joinCode)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(18)
        .background(.white.opacity(isSelected ? 0.10 : 0.06), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(isSelected ? .mint.opacity(0.6) : .white.opacity(0.08), lineWidth: 1.5)
        }
    }
}

private struct CreateGroupView: View {
    @EnvironmentObject private var model: RideAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var groupName = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("グループ名") {
                    TextField("例: 日曜ツーリング", text: $groupName)
                }
                Section {
                    Text("作成後にQRコードまたは6桁コードを仲間へ見せます。通信はインターネットを使いません。")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("グループを作成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("作成") {
                        _ = model.createGroup(name: groupName)
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct JoinGroupView: View {
    @EnvironmentObject private var model: RideAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var joinCode = ""
    @State private var errorMessage: String?
    @State private var showingScanner = false

    var body: some View {
        NavigationStack {
            Form {
                Section("6桁の参加コード") {
                    TextField("000000", text: $joinCode)
                        .keyboardType(.numberPad)
                        .font(.system(.title2, design: .monospaced).weight(.bold))
                        .onChange(of: joinCode) { _, newValue in
                            joinCode = RideGroup.normalizedCode(newValue)
                        }
                    Button("コードで参加", systemImage: "person.badge.plus") {
                        joinUsingCode()
                    }
                    .disabled(joinCode.count != 6)
                }

                Section("QRコード") {
                    Button("カメラで読み取る", systemImage: "qrcode.viewfinder") {
                        showingScanner = true
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("グループに参加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .sheet(isPresented: $showingScanner) {
                NavigationStack {
                    GroupQRScannerView { payload in
                        do {
                            _ = try model.joinGroup(invitePayload: payload)
                            showingScanner = false
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                            showingScanner = false
                        }
                    }
                    .navigationTitle("QRコードを読み取る")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("キャンセル") { showingScanner = false }
                        }
                    }
                }
            }
        }
    }

    private func joinUsingCode() {
        do {
            _ = try model.joinGroup(code: joinCode)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct GroupInviteView: View {
    @Environment(\.dismiss) private var dismiss
    let group: RideGroup

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text(group.name)
                    .font(.title2.weight(.bold))
                RideQRCodeImage(payload: group.invitePayload)
                    .frame(width: 280, height: 280)
                    .padding(18)
                    .background(.white, in: RoundedRectangle(cornerRadius: 24))
                VStack(spacing: 5) {
                    Text("参加コード")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(group.joinCode)
                        .font(.system(size: 34, weight: .black, design: .monospaced))
                        .tracking(5)
                }
                Text("仲間のRideTalkで読み取るか、6桁コードを入力してください。初回だけ、その後に端末ペアリングも行います。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                ShareLink(item: group.invitePayload) {
                    Label("招待を共有", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }
            .padding(24)
            .navigationTitle("グループ招待")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}
