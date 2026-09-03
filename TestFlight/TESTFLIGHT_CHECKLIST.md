# RideTalk TestFlight配布チェックリスト

## 事前条件

- Apple Developer Programへ加入済み
- App Store Connectで契約・税務・銀行情報の必要項目が有効
- iOS 26 SDKを含むXcode 26以降をインストールしたMac
- Apple Developer Teamに属する固有Bundle ID
- App Store Connectに同じBundle IDのAppレコードを作成済み
- Wi-Fi Awareのentitlementが署名プロファイルで有効

## Xcodeから初回アップロード

1. `RideTalk.xcodeproj`を開き、RideTalkターゲットのSigning & CapabilitiesでTeamを選びます。
2. `com.example.RideTalk`を所有する固有Bundle IDへ変更します。
3. Versionが`0.3.0`、Buildが未使用の番号であることを確認します。
4. 実機向けの`Any iOS Device (arm64)`を選び、Product → Archiveを実行します。
5. OrganizerでValidate Appを実行し、警告・エラーを解消します。
6. Distribute App → App Store Connect → Uploadを選びます。
7. App Store Connectで処理完了後、TestFlightの内部テスターグループへビルドを追加します。
8. `BETA_APP_DESCRIPTION_JA.txt`と`WHAT_TO_TEST_JA.txt`を登録し、フィードバック用メールアドレスを設定します。

## コマンドでアーカイブ・アップロード

Xcodeで一度Teamと署名を確認した後、macOSのTerminalで次を実行できます。

```bash
chmod +x scripts/archive-testflight.sh
RIDETALK_TEAM_ID=ABCDE12345 \
RIDETALK_BUNDLE_ID=jp.example.ridetalk \
RIDETALK_BUILD_NUMBER=1 \
./scripts/archive-testflight.sh
```

Build番号はアップロードごとに増やします。スクリプトは`build/TestFlight`へArchiveを作成し、そのままApp Store Connectへアップロードします。

## テスター展開順

1. 開発者を含む内部テスター2人で卓上試験
2. 内部テスター4人で基本構成と30分の画面ロック試験
3. 内部テスター6人で接続上限と4台中継試験
4. 問題修正後、必要なら外部テスターへ提出（最初の外部ビルドはBeta App Review対象）

TestFlightビルドはアップロード後90日間テストできます。内部テスターはApp Store Connectユーザー最大100人、外部テスターは最大10,000人です。
