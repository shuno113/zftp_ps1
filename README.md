# zftp_ps1 — z/OS FTP ダウンロードツール

z/OS ホストからデータセットを一括ダウンロードし、文字コードを変換する PowerShell スクリプト。

---

## ディレクトリ構成

```
zftp_ps1/
├── ftp.ps1           # メインスクリプト（クラスベース設計）
├── ftp.bat           # ftp.ps1 を起動するバッチラッパー
├── README.md         # 本ドキュメント
├── in.txt.example    # 入力ファイルのサンプル（in.txt にコピーして使用）
└── config.json.example # config.json のサンプル（config.json にコピーして使用）
```

---

## 動作概要

1. 入力ファイルから DSN（データセット名）リストを読み込む（CSV 形式対応）
2. DSN の文字バリデーションを実施
3. FTP で z/OS ホストに接続し、各 DSN のメタ情報（RECFM / LRECL / DSORG）を取得
4. PO（PDS）データセットの場合はメンバー一覧を取得（メンバー指定時はスキップ）
5. ローカルに DSN 名に対応したディレクトリ構造を作成
6. 全データセット／メンバーをダウンロード（SBCS をファイルごとに切り替え）
7. ダウンロードしたファイルに拡張子を自動付与
8. 文字コード変換（IBM 私用領域 → 正規 Unicode、CP932 → UTF-8）

エラー発生時は即時中断し、詳細をコンソールとログファイルに出力する。
ダウンロードエラーは個別ファイル単位で追跡し、一部失敗時も残りのファイルは処理を継続する。

---

## 使い方

### バッチから起動（推奨）

```bat
ftp.bat [パラメータ...]
```

### PowerShell から直接起動

```powershell
# IP アドレス直接指定
.\ftp.ps1 -IpAddr "192.0.2.10" [-UserID <ID>] [-Password <PW>] [-InputFile <path>] [-OutputPath <path>] [-Kana]

# ホスト名指定（config.json から解決）
.\ftp.ps1 -HostName "LPAR1" [-InputFile <path>] [-OutputPath <path>] [-Eisu]
```

### ドライラン

```powershell
.\ftp.ps1 -IpAddr "192.0.2.10" -WhatIf      # ダウンロード対象一覧を表示（実行しない）
.\ftp.ps1 -IpAddr "192.0.2.10" -Confirm      # 各操作前に確認を求める
```

### 主なパラメータ

| パラメータ | 既定値 | 説明 |
|---|---|---|
| `-IpAddr` | — | 接続先 z/OS ホストの IP アドレス（`-HostName` と排他） |
| `-HostName` | — | config.json に定義されたホスト名（`-IpAddr` と排他） |
| `-UserID` | — | FTP ログイン UID |
| `-Password` | — | FTP ログインパスワード |
| `-InputFile` | `in.txt` | ダウンロード対象 DSN リストファイルのパス |
| `-OutputPath` | `.\out\yyyyMMdd_HHmmss` | ダウンロード先ディレクトリ |
| `-ConfigFile` | `config.json` | config.json のパス |
| `-SBCS` | — | z/OS の SBCS コードページ（930: カナ拡張、939: 英字拡張）。省略時は 930 |
| `-Eisu` | — | `-SBCS 939` のショートカット |
| `-Kana` | — | `-SBCS 930` のショートカット |
| `-WhatIf` | — | ドライラン（ダウンロードせず対象一覧を表示） |
| `-Force` | — | 出力先非空の確認・ファイル名競合時の上書き確認をスキップ |
| `-Tree` | — | 出力ディレクトリを DSN の修飾子ごとに階層化する |
| `-Timeout` | `300` | FTP セッションのタイムアウト秒数（既定: 300秒、0: 無効、30以上: 有効） |
| `-Confirm` | — | 実行前にユーザー確認を求める |

`-IpAddr` と `-HostName` はいずれか一方を必ず指定してください（排他）。
`-SBCS`、`-Eisu`、`-Kana` は排他です。同時指定するとエラーになります。

### 認証情報の解決順序（上が優先）

1. コマンドライン引数（`-UserID` / `-Password`）
2. config.json（`-HostName` で指定したホストの値）
3. 環境変数（`ZFTP_USERID` / `ZFTP_PASSWORD`）
4. 対話プロンプト（Password は SecureString で入力）

### 実行前の準備

```powershell
# 入力ファイルの準備（初回のみ）
Copy-Item in.txt.example in.txt
# in.txt を編集し、ダウンロード対象の DSN を記述する

# 実行ポリシーを変更（初回のみ）
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

# 環境変数の設定（任意）
$env:ZFTP_USERID = "YOUR_USERID"
$env:ZFTP_PASSWORD = "YOUR_PASSWORD"
```

---

## config.json

接続先ホストの管理と拡張子マッピングを行う設定ファイル。存在しない場合はエラーにならず動作する。

```json
{
  "hosts": {
    "LPAR1": {
      "ipAddr": "192.0.2.10",
      "userID": "MYUSER",
      "password": "MYPASS"
    },
    "LPAR2": {
      "ipAddr": "192.0.2.11"
    }
  },
  "extensionMap": {
    "JCLLIB$": "jcl",
    "SOURCE$": "cbl",
    "COPY$": "cpy",
    "MACLIB$": "hlasm",
    ".*\\.CPRT\\..*SOURCE$": "cbl"
  }
}
```

### hosts

- ホスト名をキーに IP アドレス、ユーザ ID、パスワードを管理
- `userID` / `password` は省略可（環境変数やプロンプトにフォールバック）

> **⚠ セキュリティに関する注意:**
> `password` を平文で保存する場合は、`.gitignore` に `config.json` が登録されていることを必ず確認してください（本リポジトリでは登録済み）。
> セキュリティ上、環境変数（`ZFTP_PASSWORD`）または対話プロンプトによるパスワード入力を推奨します。

### extensionMap

- キーは DSN 全体に対する正規表現（大小文字不問）
- 値は拡張子（ドットなし）
- 複数パターンがマッチした場合はより具体的な（長い）パターンを優先し、警告を出力

---

## 入力ファイル形式

CSV 形式で DSN を列挙する。カンマなしの行は DSN のみとして扱う（後方互換）。

```
# DSN[,拡張子,SBCS]
# 拡張子: 省略可（例: cbl, jcl）。ドット不要
# SBCS: 省略可（930 or 939）。省略時はグローバル値
MYPROJ.MUSR.RELEASE.JCLLIB
MYPROJ.OUSR.RELEASE.SOURCE,cbl,930
MYPROJ.OUSR.RELEASE.MACLIB,,939
MYPROJ.OUSR.RELEASE.DATA,dat

# メンバー指定: 特定メンバーのみ取得（FTP ls をスキップ）
MYPROJ.OUSR.RELEASE.SOURCE(MYPROG),cbl,930
MYPROJ.OUSR.RELEASE.SOURCE(MYPROG,SUB01,SUB02),cbl
```

| 列 | 必須 | 説明 |
|---|---|---|
| 1 | 必須 | DSN（データセット名）。`DSN(MEM1,MEM2,...)` でメンバー指定可 |
| 2 | 省略可 | 拡張子（ドットなし、英小文字・数字のみ、最大10文字） |
| 3 | 省略可 | SBCS（930 or 939） |

- `#` で始まる行はコメント
- 空行は無視
- DSN は自動的に大文字に変換される
- DSN に使用可能な文字: `A-Z` `0-9` `@` `#` `$` `.` `%` `*`

### メンバー指定

PO（PDS）データセットに対して、ダウンロードするメンバーを明示的に指定できる。

- `DSN(MEM1)` — 単一メンバーのみ取得
- `DSN(MEM1,MEM2,SUB01)` — 複数メンバーを取得
- メンバー指定なし — 従来どおり全メンバーをダウンロード

メンバー名ルール: 英大文字・数字・国別文字（`@` `#` `$`）、最大8文字。

メンバーを明示指定した PO は FTP ls（メンバー一覧取得）をスキップするため、大量メンバーを持つ PDS から少数だけ取得する場合に効率的。

### SBCS の解決順序

1. 行指定の SBCS（最優先）
2. グローバルパラメータ（`-SBCS` / `-Eisu` / `-Kana`）
3. デフォルト 930

`in/` 配下のファイルは用途別のサンプル。`-InputFile` パラメータで切り替えて使用する。

```bat
ftp.bat -IpAddr "192.0.2.10" -InputFile in\in_cprt.txt
ftp.bat -HostName "LPAR1" -InputFile in\in_rlscdl.txt
```

---

## 拡張子の自動判定

ダウンロードしたファイルに拡張子を自動付与する。判定優先順序:

1. 入力ファイル CSV 列の明示指定
2. config.json の `extensionMap` 正規表現マッチ
3. ファイル内容からの自動判定
4. 判定不能時は `.txt`

### 内容判定テーブル

| 順序 | 種別 | 判定条件 | 拡張子 |
|---|---|---|---|
| 1 | JCL | 先頭の非空行が `//` で始まる | .jcl |
| 2 | REXX | 先頭行が `/*` ... `REXX` にマッチ（アスタリスク装飾を許容） | .rexx |
| 3 | COBOL | `IDENTIFICATION DIVISION` または `ID DIVISION` を含む | .cbl |
| 4 | PL/I | ラベル付き `PROC`/`PROCEDURE` + `;` | .pli |
| 5 | EASYTRIEVE | `FILE`/`JOB`/`SORT`/`REPORT` が行頭に複数 | .ezt |
| 6 | CLIST | `PROC` + 数字/`&` + `WRITE`/`SET &`/`GOTO` | .clist |
| 7 | HLASM | `CSECT`/`DSECT`/`USING`/`MACRO` がカラム10付近 | .hlasm |
| 8 | PL/I INCLUDE | `DCL`/`DECLARE` + `;` で `PROCEDURE` なし | .plinc |
| 9 | COBOL COPY | レベル番号 + `PIC` で `DIVISION` なし | .cpy |
| 10 | 判定不能 | 上記いずれにもマッチしない | .txt |

---

## 出力

`-OutputPath` 配下にファイルが保存される。
PO（PDS）データセットは DSN 名のサブディレクトリにメンバーが格納され、
PS（非PDS）データセットは OutputPath 直下にファイルとして保存される。
ダウンロード後、拡張子の自動付与と文字コード変換（CP932 → UTF-8 BOM）が自動適用される。

```
out\20260217_143000\
├── MYPROJ.MUSR.RELEASE.JCLLIB\        ← PO（PDS）: サブディレクトリにメンバー格納
│   ├── MEMBER1.jcl
│   ├── MEMBER2.jcl
│   └── ...
└── MYPROJ.OUSR.RELEASE.DATA.dat       ← PS（非PDS）: 直下にファイル保存
```

`-Tree` スイッチを指定すると、DSN の修飾子ごとにディレクトリを階層化する:

```
out\20260217_143000\
├── MYPROJ\
│   ├── MUSR\
│   │   └── RELEASE\
│   │       └── JCLLIB\            ← PO: 末端ディレクトリにメンバー格納
│   │           ├── MEMBER1.jcl
│   │           └── ...
│   └── OUSR\
│       └── RELEASE\
│           └── DATA.dat           ← PS: 末端がファイル
```

---

## ログ

実行ごとに `log/` ディレクトリに2種類のログが生成される。

| ファイル | 内容 |
|---|---|
| `<timestamp>.log` | 構造化ログ（コンソール出力と同等） |
| `<timestamp>_raw.log` | FTP 生出力（調査・デバッグ用） |

> **注意:** `*_raw.log` には FTP サーバーの応答がそのまま記録されるため、
> ユーザID 等の認証情報が含まれます。ログファイルの共有・保管時は取り扱いに注意してください。

### コンソール出力例

```
[INFO ] 開始: 2026-02-17 14:30:00
[INFO ] 接続先: 192.0.2.10
[INFO ] SBCS: 930 (カナ)
[INFO ] 入力: in.txt (2件)

[INFO ] --- DS情報取得 ---
[OK   ] FTP接続完了
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB (PO, RECFM=FB, LRECL=80)
[OK   ] MYPROJ.OUSR.RELEASE.JCLLIB (PO, RECFM=FB, LRECL=80)

[INFO ] --- メンバー一覧取得 ---
[OK   ] FTP接続完了
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB: 23メンバー
[OK   ] MYPROJ.OUSR.RELEASE.JCLLIB: 12メンバー

[INFO ] --- ダウンロード (35 ファイル) ---
[OK   ] FTP接続完了
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB(MEMBER01)
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB(MEMBER02)
...

[INFO ] --- 拡張子判定・文字コード変換 ---
[INFO ]   MYPROJ.MUSR.RELEASE.JCLLIB/MEMBER01 -> .jcl
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB/MEMBER01.jcl
[INFO ]   MYPROJ.MUSR.RELEASE.JCLLIB/MEMBER02 -> .jcl
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB/MEMBER02.jcl
...

[INFO ] --- 完了 ---
[OK   ] 35 ファイル ダウンロード完了
[INFO ] 出力先: .\out\20260217_143000
[INFO ] ログ: .\log\20260217_143000.log
[INFO ] FTP生ログ: .\log\20260217_143000_raw.log
```

一部失敗時:

```
[INFO ] --- ダウンロード (35 ファイル) ---
[OK   ] FTP接続完了
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB(MEMBER01)
[ERROR] MYPROJ.MUSR.RELEASE.JCLLIB(MEMBER02): 550 member not found
[OK   ] MYPROJ.MUSR.RELEASE.JCLLIB(MEMBER03)
...
[WARN ] 1 ファイルのダウンロードに失敗しました

[INFO ] --- 完了 ---
[WARN ] 34/35 ファイル成功、1 ファイル失敗
[INFO ] 出力先（不完全）: .\out\20260217_143000
```

---

## 実行環境

| 項目 | 要件 |
|---|---|
| OS | Windows 10 / Server 2016 以降 |
| PowerShell | 5.1 |
| .NET Framework | 4.6.2+ |
| 外部依存 | なし（OS 標準の `ftp.exe` を使用） |

---

## 設計

### 設計方針

PowerShell 5.1 の `class` 構文を使用し、責務ごとにクラスを分離する。
PS 5.1 は前方参照不可のため、依存関係の順序でファイル内に配置する。

適用しているデザインパターン:

- **Builder パターン** — FTP コマンドの組み立てルールを Builder クラスに集約
- **Dispose パターン** — `try/finally` で一時ファイル・StreamWriter のライフサイクルを管理
- **`-WhatIf` / `-Confirm`** — `SupportsShouldProcess` によるドライラン・確認モード
- **PowerShell 標準ストリーム統合** — `Write-Verbose` / `Write-Warning` / `Write-Error` との連携
- **パラメータバリデーション属性** — `ValidatePattern` / `ValidateScript` / `ValidateSet` による入力検証

### FTP セッション構成

`ftp.exe -s:` はコマンドファイルを事前に用意する必要があり、前のコマンドの結果に基づいて
次のコマンドを動的に組み立てることができない。そのため以下の3セッション構成とする。

| セッション | 目的 | SBCS |
|---|---|---|
| 1 | `dir` — DS 情報取得（RECFM / LRECL / DSORG） | 939 固定（DSN は英数字） |
| 2 | `ls` — PDS メンバー一覧取得（メンバー指定時はスキップ） | 939 固定（メンバー名は英数字） |
| 3 | `get` — ダウンロード | ファイルごとに切り替え |

### エラーハンドリング

- **セッション 1, 2（dir/ls）**: 厳格モード。550 等のエラーで即時中断
- **セッション 3（get）**: 非厳格モード。致命的エラー（接続/認証）のみ中断。個別ファイルのエラーは記録して継続
- `ftp.exe` は終了コードで成否を返さないため、出力テキストのパターンマッチで検知する
- エラーは PowerShell の例外としてスローし、呼び出し元で捕捉する

### 文字コード変換

`ftp.exe` は出力エンコーディングを指定できず、常に CP932 で書き出す。
EBCDIC 上の一部文字（例: NOT SIGN `¬`）は CP932 で表現できず、
IBM 私用領域（U+F8xx）に退避される。これを正規の Unicode に復元し UTF-8 で保存する。

```
EBCDIC → CP932（ftp.exe） → U+00AC が U+F8F1 に化ける
         CP932 → UTF-8（後処理）で U+F8F1 → U+00AC に復元
```

エンコーディングは `[System.Text.Encoding]::GetEncoding(932)` で CP932 を明示指定する。

### クラス設計

```
ftp.ps1（エントリポイント）
  │
  ├─ ZFtpLogger            ログの責務
  ├─ ZFtpConfig            config.json の読み込み・解決
  ├─ ZFtpInputParser       入力ファイルのパース・バリデーション
  ├─ ZFtpCommandBuilder    FTP コマンド構築の責務
  ├─ ZFtpClient            FTP 実行の責務（厳格/非厳格モード）
  ├─ ZFtpExtensionDetector 拡張子判定
  ├─ ZFtpConverter         文字コード変換の責務
  └─ ZFtpDownloader        ワークフローの責務
```

| クラス | 責務 |
|---|---|
| ZFtpLogger | コンソール（色付き）・ファイル・PowerShell 標準ストリームへの三重出力。StreamWriter で I/O 最適化。Dispose パターン |
| ZFtpConfig | config.json の読み込み。ホスト解決と extensionMap の正規表現マッチ |
| ZFtpInputParser | 入力ファイルの CSV パース（メンバー指定の抽出を含む）、DSN・メンバー名バリデーション |
| ZFtpCommandBuilder | FTP コマンド列の構築（Builder パターン）。入力のホワイトリストバリデーション |
| ZFtpClient | `ftp.exe` の実行、タイムアウト管理、エラー検知。一時ファイルの Dispose パターン |
| ZFtpExtensionDetector | テキスト内容から10種のソース種別を判定し拡張子を返す |
| ZFtpConverter | 変換テーブルに基づく文字置換（IBM 私用領域 → 正規 Unicode） |
| ZFtpDownloader | ワークフロー全体を制御。FTP セッション管理、ダウンロード、拡張子判定・文字コード変換の単一パス処理 |

### データフロー

```
入力ファイル
  ↓ ZFtpInputParser.Parse()
PSCustomObject[] { DsName, Extension, Sbcs, Members, LineNumber }
  ↓ ZFtpInputParser.Validate()
  ↓ ZFtpDownloader.GetDatasetInfo()   [FTP dir — ワイルドカード紐づけ]
  ↓ ZFtpDownloader.GetMemberList()    [FTP ls]
  ↓ --- WhatIf チェック ---
  ↓ 出力先非空チェック / MakeDestination()
  ↓ ZFtpDownloader.Download()         [SBCS 都度切替、個別成否追跡]
  ↓ ZFtpDownloader.ProcessFiles()     [単一パスで拡張子判定・文字コード変換]
  │   各ファイル: Read(CP932) → Detect → Rename → ConvertText → Write(UTF-8 BOM)
  ↓ 完了
```

---

## 注意事項

- FTP 接続には z/OS ホストへのネットワーク到達性が必要
- コマンドライン引数で認証情報を渡す場合、プロセスリストに平文で表示されるため注意
- `config.json` に認証情報を保存する場合は、リポジトリへの誤コミットによる漏洩に注意（`.gitignore` への登録を確認し、環境変数または対話プロンプトの使用を推奨）
- SBCS コードページは接続先ホストの設定に合わせること（日本語環境は通常 930）
- `-IpAddr` または `-HostName` のいずれかを必ず指定すること
- `log/` ディレクトリの FTP 生ログ（`*_raw.log`）にはユーザID が記録される。`.gitignore` で除外済みだが、ログファイルの手動共有・転送時は注意

---

## 既知の制限事項

- `ftp.exe` は非推奨・廃止予定（Windows 11 の将来バージョンで削除の可能性）。実行環境が Windows Server 2016 のため当面は問題なし。代替候補: WinSCP (.NET assembly)、PSFTP 等
