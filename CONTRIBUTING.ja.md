# 貢献ガイド

[English](CONTRIBUTING.md) | [日本語](CONTRIBUTING.ja.md)

このプロジェクトは統一開発フローに従います。プルリクエストを
開く前に読んでください。

## 開発の流れ

1. **まず Issue を開く。** すべての変更は Issue から始まります
   (Issue テンプレートを使用)。目的・作業内容・完了条件を書きます。
2. **`main` からブランチを作る。** 名前は `<type>/<issue-number>-<slug>`
   (例: `feat/12-disk-check`, `fix/9-board-dup`, `docs/3-readme`)。
3. **実装とテスト。** ローカルで `./build.sh` を実行し、構文チェックと
   スタブテストがすべて通ることを確認します。
4. **プルリクエストを開く。** PR テンプレートを埋め、`Closes #<number>`
   で Issue とリンクします。
5. **"Rebase and merge" でマージ** して `main` の履歴を直線に保ち、
   ブランチを削除します。

## コミットメッセージ

コミットメッセージは **Conventional Commits (英語の subject)** です。

```
feat: add swap usage check
fix: stop duplicate recovery notices
docs: record the notice state machine in DESIGN.md
```

使用する type: `feat`, `fix`, `docs`, `test`, `chore`, `refactor`。

## リリース

リリースは `main` から切ります。バージョンを上げ、タグ `vX.Y.Z` を
付け、GitHub Release を公開します (ノートのみ、バイナリは添付しない)。

## 注意

- 秘密情報は絶対にコミットしない。Discord Webhook の URL は各サーバーの
  `webhook.txt` / `public_webhook.txt` (どちらも gitignore 済み・chmod 600)
  にだけ置きます。
- 通知文面は利用者・管理者どちら向けも「平易な文面」を原則とし、
  利用者向けお知らせには専門用語やエラーコードを出しません。
- 本番サーバーへの反映は、各サーバーの `/root/server-guard/` へ
  `guard.sh` を配置し直す手順で行います (README の「導入手順」参照)。

## イシューとプルリクエスト

- イシューは小さい話題ごとに一つ作成してください。大きな作業は
  小さい話題へ分けてイシューを切り、親イシューには子イシューへの
  リンクと全体像だけを残してください。
- 作業の節目ごとに、進捗・判断と理由・検証結果・残件をメモとして
  イシューへコメントでまとめて追加してください。イシューを閉じる前に
  結果（コミット、テスト・CI、未確認事項）をコメントし、イシューだけ
  読めば経緯が追える形にしてください。
- イシューテンプレート（バグ報告 / 機能要望 / 作業）を使ってください。
  ラベルは種類 `bug` / `enhancement` / `task` / `documentation`、
  優先度 `priority: high` / `priority: low`、
  状態 `blocked` / `needs decision` です。
- Pull Request は小さく、1イシューの範囲に絞り、`Closes #<番号>` で
  イシューと連携してください。検証結果を書き、CI が緑のときだけ
  マージしてください。
- コミットメッセージは英語の
  [Conventional Commits](https://www.conventionalcommits.org/) 形式で、
  コミットには GPG 署名を付けてください。
- 秘密情報や個人情報をイシュー・Pull Request に書かないでください。
  伏せてから貼ってください。
