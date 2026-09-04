# RideTalk クロスプラットフォーム計画

更新日: 2026-09-04

## 必須要件

- iPhone 13〜16（iOS 26）とAndroid 16を同じ通話グループへ混在できること
- モバイル通信、インターネット、クラウドサーバーを通話に使わないこと
- 基本4台、最大6台の常時双方向通話
- グループ作成・端末内保存、6桁参加コード、QR招待
- 全体音量、個別音量、個別ミュート
- Opus、DTX、インバンドFEC、PLC、ノイズゲート
- 可能な限り低遅延で、画面ロック中も通話を継続すること

## 現在の接続方式

Android 1台を親機にし、AndroidのLocalOnlyHotspotへ全端末を接続する。親機はUDPポート42424を開き、Bonjour/NSDの`_ridetalk._udp`として公開し、最大5台の子機のパケットを中継する。

```text
iPhone ─┐
Android ┼─ Android親機（ローカルWi-Fi + UDP中継）
iPhone ─┤
Android ┘              合計最大6台
```

この方式はApple固有のWi-Fi Aware権限に依存せず、iOSとAndroidで同じ通信方式を使える。親機のホットスポットにインターネット接続はなく、RideTalkは携帯回線へフォールバックしない。

## 共通音声プロトコル

- UDP、JSONプロトコルversion 1
- 16 kHz、モノラル、20 msフレーム
- Opus 24 kbit/s、DTX、インバンドFEC、PLC
- 各パケットにグループコード、送信者UUID、連番、送信時刻を格納
- 親機は自分の音声も子機へ配信し、子機間の音声は一度だけ中継
- 通常は即時再生。欠落時だけFEC/PLCを利用し、固定ジッターバッファは置かない

## 実装済み

- iOS/Android共通のグループコードとQR形式
- AndroidローカルWi-Fi親機、SSID/パスワード/IP表示、Wi-Fi QR
- Bonjour/NSDによる自動発見とiOSの手動IPフォールバック
- 最大6台制限
- Opus送受信、DTX、FEC、PLC、ノイズゲート
- 全体音量、参加者別音量、個別ミュート
- Bluetooth/有線通話デバイス優先
- Android foreground serviceとiOS background audio
- GitHub ActionsでAPKとSideStore/AltStore用IPAを生成

## 未完了・実機で確認が必要

- iPhoneとAndroidを含む2台、4台、6台の実通話試験
- Android機種ごとのLocalOnlyHotspot、Bluetoothヘッドセット、画面ロック継続性
- 遅延、パケット損失、バッテリー、発熱、実用距離の測定
- ホットスポット切断後の自動再接続改善
- AndroidでのグループQR読み取り
- QR共有鍵による音声ペイロードのアプリ内暗号化
- 必要な場合だけ20 ms単位の小さな適応ジッターバッファ

## PoC合格基準

| 項目 | 目標 |
|---|---|
| 参加人数 | iPhone/Android混在で2〜4台、上限6台 |
| 音声遅延 | 同一ホットスポット内の中央値200 ms以下 |
| 一時損失 | 10%程度の短時間パケット損失でも内容を理解可能 |
| 画面ロック | 4台で2時間継続 |
| 安定性 | 2時間×20セッションでクラッシュ0件 |
| 操作 | 出発後は画面操作なし |

最初は公道へ出ず、2台の卓上試験、iPhone 2台＋Android 2台の静止試験、6台上限試験、閉鎖環境での低速試験の順に進める。Android親機が隊列から離れると全体が切断されるため、親機は中央付近のライダーが担当する。
