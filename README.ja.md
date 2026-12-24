# Video Locator

[English](README.md) · [简体中文](README.zh-CN.md) · [Français](README.fr.md) · [Русский](README.ru.md) · [Español](README.es.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

<img src="website/assets/share-find-videos-ja.png" width="820" alt="Video Locator — タグや場面から動画を検索し、該当時刻に移動。" />

[公式サイト](https://ixiehao.github.io/VideoLocator/ja/) · [ダウンロードとリリースノート](https://github.com/ixiehao/VideoLocator/releases/latest)

**覚えているあの場面は、どの動画にあった？** Video Locator は Mac 上の個人用動画ライブラリを整理するツールです。大切な場面に自分でタグを付けたり、インデックスを作成済みの動画で場面の自動認識を使ったりできます。タグや場面の説明から検索し、結果を選ぶと元動画の該当時刻へ移動します。

複数の動画の見どころを一目で確認するなら、[ShotMap](https://ixiehao.github.io/ShotMap/ja/) で選んだコマを動画ごとに一枚の一覧画像にまとめられます。タイムコードも付けられます。

## インストール

リリースページでお使いの Mac に合った **Apple シリコン版**または **Intel 版**の DMG を選びます。いずれも macOS 14 以降が必要です。DMG を開き、Video Locator を「アプリケーション」へドラッグしてください。リリースページに SHA-256 チェックサムを掲載しています。アプリはアドホック署名済みで、Apple の公証は受けていません。

## スクロールでシーク・微調整

動画の上でマウスホイールやトラックパッドを使ってスクロールすると、前後の場面へ移動します。**Option (⌥)** キーを押しながら操作すると、移動幅を小さくできます。通常のプレビューと拡大プレーヤーの両方で使えます。サムネイル上ではサムネイル一覧がスクロールします。

## ライブラリ、タグ付け、検索

フォルダを追加し、動画を選んで目的のフレームにタグを付けます。ファイル名とタグによる検索は両方のビルドで利用できます。オプションの場面検索は Apple シリコンが必要です。Python 3.14 を用意し、「モデルと推論ライブラリ」でモデルを選んでフレームのインデックスを作成します。SigLIP 2 は英語と中国語の検索に対応します。タグとインデックスは素材フォルダに保存されます。

[ビルドガイド](docs/BUILDING.md) · [ライセンス MIT](LICENSE)
