# 若紫 (Wakamurasaki)

`Miwa-Keita/zenz-v3.5-xsmall` を専用の Swift + `Accelerate` 推論エンジンで駆動し、Mozc オープンソース辞書と組み合わせた macOS・USキーボード向けの完全オフライン日本語 IME です。

## 特徴

- **リアルタイム・ライブ変換 ＆ 候補ウィンドウ常時プレビュー（ON/OFF 切替対応）**
  ローマ字を打っている最中からプレフィックス KV キャッシュを活用して数ミリ秒でインライン変換し、同時に候補ウィンドウも常時表示します。そのまま `Enter` で確定でき、第2候補以降に変えたいときは `Space` / `Tab` / `↓` 1回で即座に次の候補へ移動します（メニューバーの `[若]` → **「ライブ変換」** からいつでも通常変換モードへ切り替え可能）。
- **外部依存ゼロ・Swift 特化ニューラル推論エンジン**
  `zenz-v3.5-xsmall`（4ストリーム残差 HC4・第2層 Engram 3段ハッシュメモリ・Grouped Query Attention・第4/6/8層 8-Expert Top-1 MoE）を Apple 標準の `Accelerate` フレームワーク（BLAS / vDSP）のみで実装。Engram テーブルは `mmap` によるゼロコピー BF16 参照、KV キャッシュはプレフィックス再利用に対応しています。
- **Mozc OSS システム辞書（約48万読み・66万語）＋ `zenz-v3.5` ハイブリッド変換**
  Google日本語入力のオープンソース版（Mozc）辞書と単漢字辞書を `mmap` 専用のバイナリ辞書（`system_dictionary.bin`、ヒープ消費ゼロ・数マイクロ秒検索）にコンパイルして内蔵。`こころざし → 志`、`そご → 齟齬`、`はんよう → 汎用` などの語彙網羅性と、`お椀と + はし → 箸` / `川に架かる + はし → 橋` のような文脈リランキング、さらに長文中でひらがなのまま残った自立語の自動漢字補完（`たかいこころざしをもつ → 高い志を持つ`）を両立しています。
- **人名（姓・名）に強いユーザー辞書（GUI ＆ TSV ホットリロード）**
  メニューバーの `[若]` → **「ユーザー辞書を編集…」** から単語を登録可能。「姓」と「名」を分けて登録しておくと、フルネーム自動連結（`たかなし` + `ゆうた` → `小鳥遊悠太`）や敬称・助詞つきの文（`たかなしゆうたさんにれんらくする` → `小鳥遊悠太さんに連絡する`）も `zenz-v3.5` と文脈合成して一発変換します。
- **Shift + 左右矢印での変換範囲変更と部分確定**
  変換中に `Shift + ← / →` で注目文節の長さを伸縮でき、`Enter` または `→` で注目文節だけを確定して残りの読みの変換へ連続遷移します。
- **LZFSE 圧縮つきの自動履歴学習**
  確定した変換履歴（直前文脈バイグラム・ユニグラム）と範囲指定変換した語を Apple 標準の LZFSE 圧縮で軽量保存し、次回から優先表示します。
- **ローマ字の途中編集・前後逆転＆タイポ補正**
  生ローマ字バッファを保持し、`← / →`（かな単位）や `Option + ← / → / Backspace`（ローマ字1文字単位）で戻って編集すると前後の子音と母音が自動で再接続されます。さらに `ot → と`・`ak → か`・`ok → こ`・`deus → です`・`ykou → きょう` のようなキー入力順の逆転（`oto → 音` や `otsukare → お疲れ` を壊さない非破壊補正）や、`shimbun → しんぶん`・`deshta → でした`・`annai → 案内` などの高速入力タイポも自動補正します。3文字以下の短い語では変換候補の2位・3位にひらがな・カタカナを優先配置し、`->`（`ー>`）で `→, ↑, ↓, ←` の矢印候補もまとめて表示します。

## 動作環境

- macOS 14.0 以降（Apple Silicon 推奨）
- Xcode または Command Line Tools（Swift 5.10 以降）
- Python 3（初回ビルド時のシステム辞書バイナリ生成に使用）

## ビルドとインストール

```bash
# モデル取得・システム辞書生成・リリースビルド・~/Library/Input Methods へのインストール
make install
```

初回のみ Hugging Face から `zenz-v3.5-xsmall` の重みファイルを取得し、Mozc OSS 辞書から `system_dictionary.bin` を自動生成します。インストール完了後は完全オフラインで動作します。

### macOS での有効化手順

1. **システム設定 > キーボード > テキスト入力（入力ソース） > 編集…** を開きます。
2. 左下の **「＋」** から **日本語 > 若紫** を選択して追加します（一覧に表示されない場合は一度ログアウト／再ログインすると認識されます）。

### アンインストール

```bash
make uninstall
```

## キーバインド（US キーボード）

| 操作 | キー |
|---|---|
| 変換開始 / 次の候補（ライブ変換時は1回目で第2候補へ移動） | `Space` / `Tab` / `↓` (`Ctrl + N`) |
| 前の候補 | `Shift + Tab` / `↑` (`Ctrl + P`) |
| 番号で候補を直接確定（変換選択中、またはマウスクリック） | `1` 〜 `9` |
| 変換範囲を縮める / 広げる | `Shift + ←` / `Shift + →` |
| 確定（ライブ変換時は変換結果を確定、部分変換時は注目範囲のみ確定） | `Enter`（部分変換時は `→` でも可） |
| 変換をキャンセルして読み編集に戻る | `Esc` / `Backspace` |
| かな単位でカーソル移動 / 削除 | `←` / `→` / `Backspace` |
| ローマ字1文字単位でカーソル移動 / 削除（途中再接続用） | `Option + ←` / `Option + →` / `Option + Backspace` (`Ctrl + H`) |
| ひらがな確定 / カタカナ確定 / 原文英数確定 | `Ctrl + J` (`F6`) / `Ctrl + K` (`F7`) / `Ctrl + L` (`F10`) |
| インライン英単語入力（`Swift` や `LLM` など） | `Shift + 英字` で英字スパン開始（`Enter` で確定、`Ctrl + J` で同文節のままかな入力へ復帰） |
| 入力中・変換中に半角スペースを挿入して確定 | `Shift + Space`（未入力時の `Space` は直接半角スペース） |
| 日本語 / 英数モード切替 | `Ctrl + ;`（または英数キー `102` / かなキー `104`） |

## ユーザー辞書の使い方

1. **メニューバー GUI から登録**
   メニューバーの `[若]` → **「ユーザー辞書を編集…」** を開き、よみ・表記・カテゴリ（`姓` / `名` / `人名` / `固有名詞` / `一般`）を入力して追加できます。
2. **TSV ファイルを直接編集**
   `~/Library/Application Support/Wakamurasaki/user_dictionary.tsv`（メニューバーの **「辞書ファイル (TSV) を開く…」** から起動可能）を編集して保存すると、再起動不要で次の変換から即座に反映されます。Google日本語入力・macOS・ATOK 形式の TSV（`よみ<TAB>表記<TAB>品詞`）にも対応しています。
3. **CLI から登録・確認**
   ```bash
   ./.build/release/wakamurasaki-cli --dict-add たかなし 小鳥遊 姓
   ./.build/release/wakamurasaki-cli --dict-add ゆうた 悠太 名
   ./.build/release/wakamurasaki-cli --dict-list
   ```

## データの保存場所

- ユーザー辞書: `~/Library/Application Support/Wakamurasaki/user_dictionary.tsv`
- 変換学習履歴（LZFSE圧縮）: `~/Library/Application Support/Wakamurasaki/history.lzfse`

## 開発・テスト・CLI ベンチマーク

```bash
# 単体・結合テストの実行
make test

# CLI からの変換テスト・ベンチマーク
make cli
./.build/release/wakamurasaki-cli -c "お椀と" "ハシ"
```

## ディレクトリ構成

- `Sources/CWakamurasakiBLAS/`: `Accelerate` CBLAS ラッパー
- `Sources/WakamurasakiCore/`: Safetensors ローダー、BPE トークナイザ、`zenz-v3.5` 推論エンジン、ローマ字コンポーザ、システム辞書、ユーザー辞書、履歴学習、変換セッション
- `Sources/WakamurasakiIME/`: `InputMethodKit` サーバー・入力コントローラ・候補パネル・ユーザー辞書ウィンドウ
- `Sources/WakamurasakiCLI/`: 検証・ベンチマーク・辞書管理用 CLI
- `Scripts/`: Mozc システム辞書バイナリ生成スクリプト・メニューバーアイコン生成スクリプト
- `Tests/WakamurasakiTests/`: 単体・結合テストスイート

## クレジット・外部データのライセンス

`make` 実行時に取得・生成される外部モデルおよび辞書データはそれぞれのライセンスに従います（リポジトリ本体には同梱されません）：

- かな漢字変換モデル [`Miwa-Keita/zenz-v3.5-xsmall`](https://huggingface.co/Miwa-Keita/zenz-v3.5-xsmall): [CC-BY-SA-4.0](https://creativecommons.org/licenses/by-sa/4.0/)
- システム辞書データ [`google/mozc`](https://github.com/google/mozc) (`dictionary_oss` / `single_kanji`): BSD-3-Clause License
