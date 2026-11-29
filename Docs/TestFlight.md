# TestFlight設定

GitHub Actionsの **iOS simulator build** はAppleのSecretsなしで実行できる。実機向けの **TestFlight** は main を対象に手動で実行する。

1. [Apple Developer Identifiers](https://developer.apple.com/account/resources/identifiers/list) で新アプリの明示的な App ID を登録する。例として `jp.localai.talkwithai` を使える。実際に登録した Bundle ID を GitHub の `APPLE_BUNDLE_ID` リポジトリ変数に設定する。
2. [App Store Connectのアプリ一覧](https://appstoreconnect.apple.com/apps) でiOSアプリを作成し、同じBundle IDを選択する。
3. [App Store ConnectのIntegrations](https://appstoreconnect.apple.com/access/integrations/api) の **App Store Connect API → Team Keys** で Issuer ID・Key ID・`.p8` を確認する。既存のチームキーに必要な権限があり `.p8` を保管していれば再利用できる。初回のAPIアクセス申請はAccount Holderが行う。
4. [GitHub Actions Secrets](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/settings/secrets/actions) と [Variables](https://github.com/Guch1120/Talk_with_ai_by_using_mobilePhone/settings/variables/actions) を開いて次の値を設定する。

| 種別 | 名前 | 値 |
| --- | --- | --- |
| Variable | `APPLE_BUNDLE_ID` | 手順1で登録したBundle ID |
| Secret | `APPLE_TEAM_ID` | [Apple Developer Membership](https://developer.apple.com/account#MembershipDetailsCard) のTeam ID |
| Secret | `APPSTORE_ISSUER_ID` | Team Keysに表示されるIssuer ID |
| Secret | `APPSTORE_API_KEY_ID` | Team KeyのKey ID |
| Secret | `APPSTORE_API_PRIVATE_KEY` | `.p8` の全内容。PEMのヘッダー・フッターと改行を含む |

署名は Xcode のクラウド管理方式を使う。キーにクラウド配布証明書の利用権限が必要。アップロード後はApp Store Connectで処理完了を確認し、対象アプリにアクセスできるユーザーを内部テスターグループに追加してビルドを割り当てる。メール招待の入口は [Users and Access](https://appstoreconnect.apple.com/access/users)。

[AppleのAPIキー手順](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api) · [クラウド管理証明書](https://developer.apple.com/help/account/certificates/cloud-managed-certificates/)
