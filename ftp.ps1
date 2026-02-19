<#
.SYNOPSIS
FTPダウンロードツール

.DESCRIPTION
z/OS ホストからデータセットを一括ダウンロードし、文字コードを変換する。

.PARAMETER UserID
ホストのログオンユーザID（省略時は config.json → 環境変数 ZFTP_USERID → 対話入力の順で解決）

.PARAMETER Password
ホストのログオンパスワード（省略時は config.json → 環境変数 ZFTP_PASSWORD → 対話入力の順で解決）

.PARAMETER IpAddr
ホストのIPアドレス（-HostName と排他）

.PARAMETER HostName
config.json に定義されたホスト名（-IpAddr と排他）

.PARAMETER InputFile
ダウンロードするDSNのリスト（CSV形式対応）

.PARAMETER OutputPath
ダウンロード先のフォルダ

.PARAMETER ConfigFile
config.json のパス（既定: config.json）

.PARAMETER SBCS
SBCSコードページ（930: 日本語カナ拡張、939: 日本語英字拡張）

.PARAMETER Eisu
-SBCS 939 のショートカット

.PARAMETER Kana
-SBCS 930 のショートカット

.PARAMETER Force
出力先ディレクトリの非空確認やファイル名競合時の上書き確認をスキップする

.PARAMETER Tree
出力ディレクトリを DSN の修飾子ごとに階層化する

.PARAMETER Timeout
FTP セッションのタイムアウト秒数（既定: 300秒、0: 無効、30以上: 有効）。タイムアウト時は ftp.exe を強制終了する
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = "Default")]
Param (
    [String] $UserID,
    [String] $Password,

    [ValidateNotNullOrEmpty()]
    [String] $InputFile = "in.txt",

    [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$')]
    [String] $IpAddr,

    [String] $HostName,

    [ValidateScript({ Test-Path $_ -IsValid })]
    [String] $OutputPath = (".\out\" + (Get-Date -Format "yyyyMMdd_HHmmss")),

    [String] $ConfigFile = "config.json",

    [Parameter(ParameterSetName = "BySBCS")]
    [ValidateSet(930, 939)]
    [int] $SBCS,

    [Parameter(ParameterSetName = "ByEisu")]
    [switch] $Eisu,

    [Parameter(ParameterSetName = "ByKana")]
    [switch] $Kana,

    [switch] $Force,

    [switch] $Tree,

    [ValidateScript({ $_ -eq 0 -or $_ -ge 30 })]
    [int] $Timeout = 300
)

# ============================================================================
# クラス定義
# ============================================================================

# ----------------------------------------------------------------------------
# ZFtpLogger — ログの責務
# ----------------------------------------------------------------------------
class ZFtpLogger {
    [string] $LogDir
    [string] $LogPath
    [string] $RawLogPath
    hidden [System.Management.Automation.PSCmdlet] $Cmdlet
    hidden [System.IO.StreamWriter] $LogWriter

    ZFtpLogger([string] $logDir, [System.Management.Automation.PSCmdlet] $psCmdlet) {
        $this.LogDir = $logDir
        $this.Cmdlet = $psCmdlet
        $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
        if (!(Test-Path $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
        $this.LogPath = Join-Path $logDir "${timestamp}.log"
        $this.RawLogPath = Join-Path $logDir "${timestamp}_raw.log"
        $this.LogWriter = [System.IO.StreamWriter]::new($this.LogPath, $true, [System.Text.UTF8Encoding]::new($false))
        $this.LogWriter.AutoFlush = $true
    }

    [void] Info([string] $message) {
        $line = "[INFO ] $message"
        Write-Host $line -ForegroundColor White
        $this.WriteLog($line)
        if ($this.Cmdlet) { $this.Cmdlet.WriteVerbose($message) }
    }

    [void] OK([string] $message) {
        $line = "[OK   ] $message"
        Write-Host $line -ForegroundColor Green
        $this.WriteLog($line)
        if ($this.Cmdlet) { $this.Cmdlet.WriteVerbose($message) }
    }

    [void] Warn([string] $message) {
        $line = "[WARN ] $message"
        Write-Host $line -ForegroundColor Yellow
        $this.WriteLog($line)
        if ($this.Cmdlet) { $this.Cmdlet.WriteWarning($message) }
    }

    [void] Error([string] $message) {
        $line = "[ERROR] $message"
        Write-Host $line -ForegroundColor Red
        $this.WriteLog($line)
        if ($this.Cmdlet) { $this.Cmdlet.WriteError([System.Management.Automation.ErrorRecord]::new([System.Exception]::new($message), "ZFtpError", [System.Management.Automation.ErrorCategory]::NotSpecified, $null)) }
    }

    [void] Alert([string[]] $messages) {
        $width = 60
        $border = "=" * $width
        Write-Host ""
        Write-Host $border -ForegroundColor Red
        foreach ($msg in $messages) {
            Write-Host $msg -ForegroundColor Red
        }
        Write-Host $border -ForegroundColor Red
        Write-Host ""
        # ログファイルにも記録
        $this.WriteLog("[ALERT] $border")
        foreach ($msg in $messages) {
            $this.WriteLog("[ALERT] $msg")
        }
        $this.WriteLog("[ALERT] $border")
    }

    [void] Debug([string] $message) {
        if ($this.Cmdlet) { $this.Cmdlet.WriteDebug($message) }
    }

    hidden [void] WriteLog([string] $line) {
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $this.LogWriter.WriteLine("${timestamp} ${line}")
    }

    [void] WriteRaw([string[]] $lines) {
        $lines | Out-File -Append -Encoding UTF8 $this.RawLogPath
    }

    [void] Dispose() {
        if ($this.LogWriter) {
            $this.LogWriter.Dispose()
            $this.LogWriter = $null
        }
    }
}

# ----------------------------------------------------------------------------
# ZFtpConfig — config.json の読み込み・解決
# ----------------------------------------------------------------------------
class ZFtpConfig {
    [bool] $Loaded
    hidden [hashtable] $Hosts
    hidden [hashtable] $ExtensionMap

    ZFtpConfig([string] $configPath) {
        $this.Hosts = @{}
        $this.ExtensionMap = @{}
        $this.Loaded = $false
        if (Test-Path $configPath) {
            $json = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($json.PSObject.Properties["hosts"]) {
                foreach ($prop in $json.hosts.PSObject.Properties) {
                    $this.Hosts[$prop.Name] = $prop.Value
                }
            }
            if ($json.PSObject.Properties["extensionMap"]) {
                foreach ($prop in $json.extensionMap.PSObject.Properties) {
                    $this.ExtensionMap[$prop.Name] = $prop.Value
                }
            }
            $this.Loaded = $true
        }
    }

    [PSObject] ResolveHost([string] $hostName) {
        if (-not $this.Loaded) {
            throw "config.json が見つかりません。-HostName を使用するには config.json が必要です"
        }
        if (-not $this.Hosts.ContainsKey($hostName)) {
            throw "config.json にホスト '$hostName' が定義されていません"
        }
        $hostInfo = $this.Hosts[$hostName]
        if (-not $hostInfo.PSObject.Properties["ipAddr"] -or -not $hostInfo.ipAddr) {
            throw "config.json のホスト '$hostName' に ipAddr が定義されていません"
        }
        return $hostInfo
    }

    [PSObject] ResolveExtension([string] $dsName) {
        if (-not $this.Loaded -or $this.ExtensionMap.Count -eq 0) {
            return [PSCustomObject]@{ Extension = $null; MatchCount = 0 }
        }
        $bestMatch = $null
        $bestLength = 0
        $matchCount = 0
        foreach ($pattern in $this.ExtensionMap.Keys) {
            if ($dsName -match $pattern) {
                $matchCount++
                if ($pattern.Length -gt $bestLength) {
                    $bestLength = $pattern.Length
                    $bestMatch = $this.ExtensionMap[$pattern]
                }
            }
        }
        return [PSCustomObject]@{ Extension = $bestMatch; MatchCount = $matchCount }
    }
}

# ----------------------------------------------------------------------------
# ZFtpInputParser — 入力ファイルのパース・バリデーション
# ----------------------------------------------------------------------------
class ZFtpInputParser {
    [PSObject[]] Parse([string] $path) {
        if (!(Test-Path $path)) {
            throw "入力ファイルが見つかりません: $path"
        }
        $rawLines = Get-Content $path -Encoding UTF8
        $results = [System.Collections.Generic.List[PSObject]]::new()
        $lineNum = 0
        foreach ($rawLine in $rawLines) {
            $lineNum++
            $line = $rawLine.Trim()
            if ($line -eq "" -or $line.StartsWith("#")) { continue }

            $parts = $line.Split(",")
            $dsName = $parts[0].Trim().ToUpper()
            $members = $null

            if ($dsName -match '^\s*([^(]+)\(([^)]+)\)\s*$') {
                $dsName = $Matches[1].Trim()
                $members = @($Matches[2] -split ',' | ForEach-Object { $_.Trim() })
            }

            $extension = $null
            $sbcs = $null

            if ($parts.Count -ge 2 -and $parts[1].Trim() -ne "") {
                $extension = $parts[1].Trim().ToLower()
                if ($extension -cnotmatch '^[a-z0-9]{1,10}$') {
                    throw "行${lineNum}: 拡張子は英数字のみ（最大10文字）で指定してください: $extension"
                }
            }
            if ($parts.Count -ge 3 -and $parts[2].Trim() -ne "") {
                $sbcsStr = $parts[2].Trim()
                if ($sbcsStr -ne "930" -and $sbcsStr -ne "939") {
                    throw "行${lineNum}: SBCS は 930 または 939 を指定してください: $sbcsStr"
                }
                $sbcs = [int]$sbcsStr
            }

            $results.Add([PSCustomObject]@{
                DsName     = $dsName
                Extension  = $extension
                Sbcs       = $sbcs
                Members    = $members
                LineNumber = $lineNum
            })
        }
        if ($results.Count -eq 0) {
            throw "入力ファイルが空です: $path"
        }
        return $results.ToArray()
    }

    # DSN 文字チェック（有効文字: A-Z 0-9 @ # $ . % *）
    [void] Validate([PSObject[]] $entries) {
        foreach ($entry in $entries) {
            if ($entry.DsName -cnotmatch '^[A-Z0-9@#$.*%]+$') {
                $chars = $entry.DsName.ToCharArray()
                $invalid = [System.Collections.Generic.List[string]]::new()
                foreach ($c in $chars) {
                    $s = [string]$c
                    if ($s -cnotmatch '[A-Z0-9@#$.*%]' -and -not $invalid.Contains($s)) {
                        $invalid.Add($s)
                    }
                }
                throw "行$($entry.LineNumber): DSN に不正な文字が含まれています: '$($entry.DsName)' (不正文字: $($invalid -join ', '))"
            }
            if ($entry.Members) {
                foreach ($m in $entry.Members) {
                    if ($m -cnotmatch '^[A-Z0-9@#$]{1,8}$') {
                        throw "行$($entry.LineNumber): メンバー名が不正です: '$m'"
                    }
                }
            }
        }
    }
}

# ----------------------------------------------------------------------------
# ZFtpCommandBuilder — FTP コマンド構築の責務（Builder パターン）
# ----------------------------------------------------------------------------
class ZFtpCommandBuilder {
    hidden [System.Collections.Generic.List[string]] $Commands

    ZFtpCommandBuilder([string] $ipAddr, [string] $userID, [string] $password) {
        # ホワイトリストバリデーション（FTPコマンドインジェクション防止）
        if ($ipAddr -cnotmatch '^[A-Za-z0-9.\-:]+$') {
            throw "IPアドレスに使用できない文字が含まれています: $ipAddr"
        }
        if ($userID -cnotmatch '^[A-Za-z0-9@#$]+$') {
            throw "UserID に使用できない文字が含まれています: $userID"
        }
        if ($password -cnotmatch '^[A-Za-z0-9@#$!%^&*()_+\-=.]+$') {
            throw "Password に使用できない文字が含まれています"
        }
        $this.Commands = [System.Collections.Generic.List[string]]::new()
        $this.Commands.Add("open $ipAddr")
        $this.Commands.Add($userID)
        $this.Commands.Add($password)
        $this.Commands.Add("prompt")
        $this.Commands.Add("verbose")
    }

    [ZFtpCommandBuilder] AddSite([string] $params) {
        $this.Commands.Add("li site $params")
        return $this
    }

    [ZFtpCommandBuilder] AddType([string] $params) {
        $this.Commands.Add("li type $params")
        return $this
    }

    [ZFtpCommandBuilder] AddDir([string] $dsn) {
        $this.Commands.Add("dir '$dsn'")
        return $this
    }

    [ZFtpCommandBuilder] AddLs([string] $dsn) {
        $this.Commands.Add("ls '$dsn'")
        return $this
    }

    [ZFtpCommandBuilder] AddGet([string] $remotePath, [string] $localPath) {
        $this.Commands.Add("get '$remotePath' $localPath")
        return $this
    }

    [string[]] Build() {
        $this.Commands.Add("bye")
        return $this.Commands.ToArray()
    }
}

# ----------------------------------------------------------------------------
# ZFtpClient — FTP 実行の責務（厳格/非厳格エラーモード）
# ----------------------------------------------------------------------------
class ZFtpClient {
    hidden [ZFtpLogger] $Logger
    hidden [string] $TempFile
    hidden [int] $Timeout
    hidden [string] $OutputFile

    ZFtpClient([ZFtpLogger] $logger) {
        $this.Logger = $logger
    }

    ZFtpClient([ZFtpLogger] $logger, [int] $timeout) {
        $this.Logger = $logger
        $this.Timeout = $timeout
    }

    # 厳格モード（dir/ls 用）: 550 等で throw
    [string[]] Execute([string[]] $commands) {
        return $this.ExecuteInternal($commands, $true)
    }

    # 非厳格モード（download 用）: 致命的エラー（接続/認証）のみ throw
    [string[]] Execute([string[]] $commands, [bool] $strictErrorCheck) {
        return $this.ExecuteInternal($commands, $strictErrorCheck)
    }

    hidden [string[]] ExecuteInternal([string[]] $commands, [bool] $strict) {
        $this.TempFile = [System.IO.Path]::GetTempFileName()
        try {
            $writer = [System.IO.StreamWriter]::new($this.TempFile)
            try {
                foreach ($cmd in $commands) {
                    $writer.WriteLine($cmd)
                }
            } finally {
                $writer.Close()
            }

            if ($this.Timeout -gt 0) {
                $output = $this.ExecuteWithTimeout()
            } else {
                $output = ftp.exe -s:$($this.TempFile) 2>&1 | ForEach-Object { [string]$_ }
            }
            $this.Logger.WriteRaw($output)

            $this.CheckOutput($output, $strict)

            return $output
        } finally {
            $this.Dispose()
        }
    }

    hidden [void] CheckOutput([string[]] $output, [bool] $strict) {
        foreach ($line in $output) {
            if ($line -match "Connection refused|Connection timed out|Unknown host|接続が拒否されました|接続がタイムアウトしました|不明なホスト|接続されていません") {
                throw "FTP接続エラー: $line"
            }
            if ($line -match "^530 ") { throw "FTP認証エラー: $line" }
            if ($strict) {
                if ($line -match "^550 ") { throw "FTP操作エラー: $line" }
                if ($line -match "^426 ") { throw "FTP転送エラー: $line" }
                if ($line -match "^451 ") { throw "FTP処理エラー: $line" }
            }
        }
    }

    hidden [string[]] ExecuteWithTimeout() {
        $this.OutputFile = [System.IO.Path]::GetTempFileName()
        $cmdArgs = "/c `"ftp.exe -s:$($this.TempFile) > `"$($this.OutputFile)`" 2>&1`""
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = "cmd.exe"
        $psi.Arguments = $cmdArgs
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $process = [System.Diagnostics.Process]::Start($psi)
        try {
            $exited = $process.WaitForExit($this.Timeout * 1000)
            if (-not $exited) {
                $this.KillProcessTree($process)
                # 部分出力があればログに記録
                if ((Test-Path $this.OutputFile) -and (Get-Item $this.OutputFile).Length -gt 0) {
                    $partialOutput = Get-Content -Path $this.OutputFile -Encoding Default
                    if ($partialOutput) {
                        $this.Logger.WriteRaw($partialOutput)
                    }
                }
                throw ("FTPタイムアウト: {0}秒以内に応答がありませんでした" -f $this.Timeout)
            }
            # 正常終了: 出力ファイルを読み込み
            if (Test-Path $this.OutputFile) {
                $result = @(Get-Content -Path $this.OutputFile -Encoding Default)
                return $result
            }
            return @()
        } finally {
            if (-not $process.HasExited) {
                $this.KillProcessTree($process)
            }
            $process.Dispose()
            if ($this.OutputFile -and (Test-Path $this.OutputFile)) {
                Remove-Item -Path $this.OutputFile -Force
                $this.OutputFile = $null
            }
        }
    }

    hidden [void] KillProcessTree([System.Diagnostics.Process] $process) {
        try {
            $pid = $process.Id
            & taskkill.exe /t /f /pid $pid 2>&1 | Out-Null
        } catch {
            $this.Logger.Warn("プロセス終了に失敗: $($_.Exception.Message)")
        }
    }

    [void] Dispose() {
        if ($this.TempFile -and (Test-Path $this.TempFile)) {
            Remove-Item -Path $this.TempFile -Force
            $this.TempFile = $null
        }
        if ($this.OutputFile -and (Test-Path $this.OutputFile)) {
            Remove-Item -Path $this.OutputFile -Force
            $this.OutputFile = $null
        }
    }
}

# ----------------------------------------------------------------------------
# ZFtpExtensionDetector — 拡張子判定
# ----------------------------------------------------------------------------
class ZFtpExtensionDetector {
    [string] Detect([string] $content) {
        $lines = $content -split "`r?`n"

        # 先頭の非空行を取得
        $firstNonEmpty = $null
        foreach ($l in $lines) {
            if ($l.Trim() -ne "") { $firstNonEmpty = $l; break }
        }
        if (-not $firstNonEmpty) { return "txt" }

        # 1. JCL: 先頭の非空行が // で始まる
        if ($firstNonEmpty -match '^//') { return "jcl" }

        # 2. REXX: 先頭行が /* REXX にマッチ（アスタリスク装飾を許容）
        if ($lines.Count -gt 0 -and $lines[0] -match '(?i)/\*[\s*]*REXX') { return "rexx" }

        # 3. COBOL: IDENTIFICATION DIVISION または ID DIVISION を含む
        if ($content -match '(?i)IDENTIFICATION\s+DIVISION|ID\s+DIVISION') { return "cbl" }

        # 4. PL/I: ラベル付き PROC/PROCEDURE + セミコロン
        if ($content -match '(?i)\w+\s*:\s*(PROC|PROCEDURE)\b' -and $content -match ';') { return "pli" }

        # 5. EASYTRIEVE: FILE/JOB/SORT/REPORT が行頭に複数存在
        $eztCount = 0
        foreach ($l in $lines) {
            if ($l -match '(?i)^\s*(FILE|JOB|SORT|REPORT)\b') { $eztCount++ }
        }
        if ($eztCount -ge 2) { return "ezt" }

        # 6. CLIST: PROC + 数字/& で始まり、WRITE/SET &/GOTO を含む
        $hasClistProc = $false
        foreach ($l in $lines) {
            if ($l -match '(?i)^\s*PROC\s+[0-9&]') { $hasClistProc = $true; break }
        }
        if ($hasClistProc -and ($content -match '(?i)\bWRITE\b|\bSET\s+&|\bGOTO\b')) { return "clist" }

        # 7. HLASM: CSECT/DSECT/USING/MACRO がカラム10付近に存在
        $hasHlasm = $false
        foreach ($l in $lines) {
            if ($l -match '^.{9,15}(CSECT|DSECT|USING|MACRO)\b') { $hasHlasm = $true; break }
        }
        if ($hasHlasm) { return "hlasm" }

        # 8. PL/I INCLUDE: DCL/DECLARE + ; があるが PROCEDURE/PROC がない
        $hasDcl = $content -match '(?i)\b(DCL|DECLARE)\b.*?;'
        $hasProc = $content -match '(?i)\b(PROCEDURE|PROC)\b'
        if ($hasDcl -and -not $hasProc) { return "plinc" }

        # 9. COBOL COPY: レベル番号 + PIC があるが DIVISION がない
        $hasLevelPic = $false
        foreach ($l in $lines) {
            if ($l -match '(?i)^\s*(01|05|10|15|20|25|30|35|40|45|50|55|60|65|70|75|77|88)\s+\S+\s+PIC') {
                $hasLevelPic = $true; break
            }
        }
        $hasDivision = $content -match '(?i)\bDIVISION\b'
        if ($hasLevelPic -and -not $hasDivision) { return "cpy" }

        # 10. 判定不能
        return "txt"
    }
}

# ----------------------------------------------------------------------------
# ZFtpConverter — 文字コード変換の責務（CP932 明示）
# ----------------------------------------------------------------------------
class ZFtpConverter {
    [hashtable] $ConversionTable
    hidden [ZFtpLogger] $Logger

    ZFtpConverter([ZFtpLogger] $logger) {
        $this.Logger = $logger
        $this.ConversionTable = @{
            [char]0xF8F1 = [char]0x00AC  # NOT SIGN
        }
    }

    [string] ConvertText([string] $text) {
        $result = $text
        foreach ($key in $this.ConversionTable.Keys) {
            $result = $result.Replace([string]$key, [string]$this.ConversionTable[$key])
        }
        return $result
    }

}

# ----------------------------------------------------------------------------
# ZFtpDownloader — ワークフローの責務
# ----------------------------------------------------------------------------
class ZFtpDownloader {
    hidden [ZFtpClient] $Client
    hidden [ZFtpConverter] $Converter
    hidden [ZFtpLogger] $Logger
    hidden [ZFtpConfig] $Config
    hidden [string] $IpAddr
    hidden [string] $UserID
    hidden [string] $Password
    hidden [string] $InputFile
    hidden [string] $OutputPath
    hidden [int] $Sbcs
    hidden [bool] $Force
    hidden [bool] $Tree
    hidden [System.Management.Automation.PSCmdlet] $Cmdlet

    ZFtpDownloader(
        [ZFtpClient] $client,
        [ZFtpConverter] $converter,
        [ZFtpLogger] $logger,
        [string] $ipAddr,
        [string] $userID,
        [string] $password,
        [string] $inputFile,
        [string] $outputPath,
        [int] $sbcs,
        [ZFtpConfig] $config,
        [bool] $force,
        [bool] $tree,
        [System.Management.Automation.PSCmdlet] $psCmdlet
    ) {
        $this.Client = $client
        $this.Converter = $converter
        $this.Logger = $logger
        $this.Config = $config
        $this.IpAddr = $ipAddr
        $this.UserID = $userID
        $this.Password = $password
        $this.InputFile = $inputFile
        $this.OutputPath = $outputPath
        $this.Sbcs = $sbcs
        $this.Force = $force
        $this.Tree = $tree
        $this.Cmdlet = $psCmdlet
    }

    hidden [string] ResolveDsPath([string] $basePath, [string] $dsName) {
        if ($this.Tree) {
            $parts = $dsName -split '\.'
            $result = $basePath
            foreach ($part in $parts) {
                $result = Join-Path $result $part
            }
            return $result
        }
        return Join-Path $basePath $dsName
    }

    [void] Run() {
        $sbcsLabel = if ($this.Sbcs -eq 939) { "英字" } else { "カナ" }
        $totalFiles = 0
        $failedFiles = 0
        $success = $false

        try {
            $this.Logger.Info("開始: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
            $this.Logger.Info("接続先: $($this.IpAddr)")
            $this.Logger.Info("SBCS: $($this.Sbcs) ($sbcsLabel)")

            # 1. 入力ファイルパース・バリデーション
            $parser = [ZFtpInputParser]::new()
            $entries = $parser.Parse($this.InputFile)
            $parser.Validate($entries)
            $this.Logger.Info("入力: $($this.InputFile) ($($entries.Count)件)")

            # 2. DS 情報取得
            $this.Logger.Info("--- DS情報取得 ---")
            $datasets = $this.GetDatasetInfo($entries)

            # 3. メンバー一覧取得（明示メンバー未指定の PO のみ）
            $poExplicit = @($datasets.Values | Where-Object { $_.DsOrg -eq "PO" -and $_.Members.Count -gt 0 })
            foreach ($ds in $poExplicit) {
                $this.Logger.OK("$($ds.DsName): メンバー指定 $($ds.Members.Count)件")
            }
            $poNeedListing = @($datasets.Values | Where-Object { $_.DsOrg -eq "PO" -and $_.Members.Count -eq 0 })
            if ($poNeedListing.Count -gt 0) {
                $this.Logger.Info("--- メンバー一覧取得 ---")
                $this.GetMemberList($datasets)
            }

            # 総ファイル数を計算
            foreach ($ds in $datasets.Values) {
                if ($ds.DsOrg -eq "PO") {
                    $totalFiles += $ds.Members.Count
                } else {
                    $totalFiles++
                }
            }

            # -WhatIf チェック
            if (-not $this.Cmdlet.ShouldProcess(
                "$totalFiles ファイルを $($this.OutputPath) にダウンロード",
                "ダウンロード実行")) {
                $this.Logger.Info("--- WhatIf: ダウンロード対象一覧 ---")
                foreach ($ds in $datasets.Values) {
                    $fileSbcs = if ($null -ne $ds.Sbcs) { $ds.Sbcs } else { $this.Sbcs }
                    $extInfo = if ($ds.Extension) { ", ext=$($ds.Extension)" } else { "" }
                    if ($ds.DsOrg -eq "PO") {
                        foreach ($member in $ds.Members) {
                            $this.Logger.Info("  $($ds.DsName)($member) [sbcs=$fileSbcs$extInfo]")
                        }
                    } else {
                        $this.Logger.Info("  $($ds.DsName) [sbcs=$fileSbcs$extInfo]")
                    }
                }
                return
            }

            # 4. 出力先ディレクトリの非空チェック
            if ((Test-Path $this.OutputPath) -and @(Get-ChildItem -Path $this.OutputPath -Recurse -File).Count -gt 0) {
                if (-not $this.Force) {
                    if (-not $this.Cmdlet.ShouldContinue(
                        "出力先 '$($this.OutputPath)' にファイルが存在します。処理を続行しますか？",
                        "出力先ディレクトリが空ではありません")) {
                        $this.Logger.Warn("ユーザーにより中断されました")
                        return
                    }
                } else {
                    $this.Logger.Warn("出力先にファイルが存在しますが、-Force が指定されているため続行します")
                }
            }

            # 5. ダウンロード先フォルダ作成
            $this.MakeDestination($this.OutputPath, $datasets)

            # 6. ダウンロード（SBCS都度切替、個別成否追跡）
            $this.Logger.Info("--- ダウンロード ($totalFiles ファイル) ---")
            $failedFiles = $this.Download($this.OutputPath, $this.Sbcs, $datasets)

            # 7. 拡張子判定・文字コード変換（単一パス）
            $doConvert = $this.Cmdlet.ShouldProcess($this.OutputPath, "文字コード変換")
            $this.Logger.Info("--- 拡張子判定・文字コード変換 ---")
            $this.ProcessFiles($this.OutputPath, $datasets, $doConvert)

            $success = $true
        } catch {
            $this.Logger.Error($_.Exception.Message)
            if ($_.Exception.Message -match "FTP認証エラー") {
                $this.Logger.Alert(@(
                    "!! 認証エラー — アカウントロック(REVOKE)に注意 !!"
                    ""
                    "z/OS (RACF等) では、ログオン失敗が連続すると"
                    "ユーザIDが REVOKE（ロック）される場合があります。"
                    ""
                    "再実行する前に以下を確認してください:"
                    "  - ユーザID/パスワードが正しいか"
                    "  - アカウントがロックされていないか（管理者に確認）"
                ))
            }
            $this.Logger.Error("処理を中断しました")
            throw
        } finally {
            if ($success) {
                $this.Logger.Info("--- 完了 ---")
                $succeeded = $totalFiles - $failedFiles
                if ($failedFiles -eq 0) {
                    $this.Logger.OK("$totalFiles ファイル ダウンロード完了")
                } else {
                    $this.Logger.Warn("$succeeded/$totalFiles ファイル成功、$failedFiles ファイル失敗")
                }
            }
            if (Test-Path $this.OutputPath) {
                $label = if ($success -and $failedFiles -eq 0) { "出力先" } else { "出力先（不完全）" }
                $this.Logger.Info("${label}: $($this.OutputPath)")
            }
            $this.Logger.Info("ログ: $($this.Logger.LogPath)")
            $this.Logger.Info("FTP生ログ: $($this.Logger.RawLogPath)")
        }
    }

    hidden [hashtable] GetDatasetInfo([PSObject[]] $entries) {
        $builder = [ZFtpCommandBuilder]::new($this.IpAddr, $this.UserID, $this.Password)
        $null = $builder.AddSite("sbd=(939,932)").AddType("b 1 s s")
        foreach ($entry in $entries) {
            $null = $builder.AddDir($entry.DsName)
        }
        $commands = $builder.Build()

        $output = $this.Client.Execute($commands)
        $this.Logger.OK("FTP接続完了")

        $datasets = @{}
        # 国別文字 @#$ を含む
        $pattern = [regex]"^[A-Z0-9]{6} 3390 .* (?<recfm>[A-Z]+) +(?<lrecl>[0-9]+) +[0-9]+ +(?<dsorg>[A-Z]+) +'(?<dsname>[A-Z0-9@#$.]+)'"

        $output | Select-String -Pattern $pattern -CaseSensitive | ForEach-Object {
            $m = $_.Matches[0]
            $dsName = $m.Groups["dsname"].Value

            # 入力エントリとの紐づけ（ワイルドカード対応）
            $matchedEntry = $null
            foreach ($entry in $entries) {
                $likePattern = $entry.DsName -replace '%', '?'
                if ($dsName -like $likePattern) {
                    $matchedEntry = $entry
                    break
                }
            }

            $props = @{
                DsName    = $dsName
                DsOrg     = $m.Groups["dsorg"].Value
                RecFm     = $m.Groups["recfm"].Value
                LRecL     = $m.Groups["lrecl"].Value
                Extension = if ($matchedEntry) { $matchedEntry.Extension } else { $null }
                Sbcs      = if ($matchedEntry -and $null -ne $matchedEntry.Sbcs) { $matchedEntry.Sbcs } else { $null }
            }
            if ($props["DsOrg"] -eq "PO") {
                $props["Members"] = [System.Collections.Generic.List[string]]::new()
                if ($matchedEntry -and $matchedEntry.Members) {
                    foreach ($m in $matchedEntry.Members) {
                        $props["Members"].Add($m)
                    }
                }
            }
            $datasets[$dsName] = New-Object PSObject -Property $props
            $orgInfo = "$($props['DsOrg']), RECFM=$($props['RecFm']), LRECL=$($props['LRecL'])"
            $this.Logger.OK("$dsName ($orgInfo)")
        }

        if ($datasets.Count -eq 0) {
            throw "一致するデータセットが見つかりませんでした"
        }
        return $datasets
    }

    hidden [void] GetMemberList([hashtable] $datasets) {
        $builder = [ZFtpCommandBuilder]::new($this.IpAddr, $this.UserID, $this.Password)
        $null = $builder.AddSite("sbd=(939,932)").AddType("b 1 s s")
        $poDatasets = @($datasets.Values | Where-Object { $_.DsOrg -eq "PO" -and $_.Members.Count -eq 0 })
        foreach ($ds in $poDatasets) {
            $null = $builder.AddLs("$($ds.DsName)(*)")
        }
        $commands = $builder.Build()

        $output = $this.Client.Execute($commands)
        $this.Logger.OK("FTP接続完了")

        # 国別文字 @#$ を含む
        $pattern = [regex]"'(?<dsname>[A-Z0-9@#$.]+)\((?<member>[^*]+)\)'"
        $output | Select-String -Pattern $pattern -CaseSensitive | ForEach-Object {
            $m = $_.Matches[0]
            $dsname = $m.Groups["dsname"].Value
            $member = $m.Groups["member"].Value
            $datasets[$dsname].Members.Add($member)
        }

        foreach ($ds in $poDatasets) {
            $this.Logger.OK("$($ds.DsName): $($ds.Members.Count)メンバー")
        }
    }

    hidden [void] MakeDestination([string] $path, [hashtable] $datasets) {
        if (!(Test-Path $path)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
        }
        foreach ($ds in $datasets.Values) {
            if ($ds.DsOrg -eq "PO") {
                $dsDir = $this.ResolveDsPath($path, $ds.DsName)
                if (!(Test-Path $dsDir)) {
                    New-Item -ItemType Directory -Path $dsDir -Force | Out-Null
                }
            } else {
                if ($this.Tree) {
                    $psPath = $this.ResolveDsPath($path, $ds.DsName)
                    $psDir = Split-Path $psPath
                    if (!(Test-Path $psDir)) {
                        New-Item -ItemType Directory -Path $psDir -Force | Out-Null
                    }
                }
            }
        }
    }

    # SBCS都度切替、個別成否追跡
    hidden [int] Download([string] $path, [int] $defaultSbcs, [hashtable] $datasets) {
        # ファイルリスト構築
        $fileList = [System.Collections.Generic.List[PSObject]]::new()
        foreach ($ds in $datasets.Values) {
            $fileSbcs = if ($null -ne $ds.Sbcs) { $ds.Sbcs } else { $defaultSbcs }
            if ($ds.DsOrg -eq "PO") {
                foreach ($member in $ds.Members) {
                    $remotePath = "$($ds.DsName)($member)"
                    $localPath = Join-Path ($this.ResolveDsPath($path, $ds.DsName)) $member
                    $fileList.Add([PSCustomObject]@{
                        RemotePath = $remotePath
                        LocalPath  = $localPath
                        Sbcs       = $fileSbcs
                    })
                }
            } else {
                $localPath = $this.ResolveDsPath($path, $ds.DsName)
                $fileList.Add([PSCustomObject]@{
                    RemotePath = $ds.DsName
                    LocalPath  = $localPath
                    Sbcs       = $fileSbcs
                })
            }
        }

        # SBCS でソートして切り替え回数を最小化
        $sortedFiles = @($fileList | Sort-Object Sbcs)

        # FTP コマンド構築（SBCS 都度切替）
        $builder = [ZFtpCommandBuilder]::new($this.IpAddr, $this.UserID, $this.Password)
        $null = $builder.AddType("b 1 s s")
        $currentSbcs = 0
        foreach ($file in $sortedFiles) {
            if ($file.Sbcs -ne $currentSbcs) {
                $null = $builder.AddSite("sbd=($($file.Sbcs),932)")
                $currentSbcs = $file.Sbcs
            }
            $null = $builder.AddGet($file.RemotePath, $file.LocalPath)
        }
        $commands = $builder.Build()

        # 非厳格モードで実行（個別ファイルエラーで中断しない）
        $output = $this.Client.Execute($commands, $false)
        $this.Logger.OK("FTP接続完了")

        # 個別成否追跡
        $failed = $this.TrackFileResults($output, $sortedFiles)
        return $failed
    }

    # FTP 出力から個別ファイルの成否を判定
    hidden [int] TrackFileResults([string[]] $output, [PSObject[]] $fileList) {
        $fileIndex = 0
        $failed = 0
        $total = $fileList.Count

        foreach ($line in $output) {
            if ($fileIndex -ge $total) { break }
            if ($line -match "^226 ") {
                $this.Logger.OK($fileList[$fileIndex].RemotePath)
                $fileIndex++
            }
            elseif ($line -match "^(550|426|451) ") {
                $this.Logger.Error("$($fileList[$fileIndex].RemotePath): $line")
                $fileIndex++
                $failed++
            }
            else { continue }
            # 共通: Write-Progress
            Write-Progress -Activity "ダウンロード" `
                -Status "($fileIndex/$total) $($fileList[$fileIndex - 1].RemotePath)" `
                -PercentComplete ([int]($fileIndex / $total * 100))
        }

        if ($total -gt 0) {
            Write-Progress -Activity "ダウンロード" -Completed
        }

        if ($failed -gt 0) {
            $this.Logger.Warn("$failed ファイルのダウンロードに失敗しました")
        }
        return $failed
    }

    # 拡張子判定・文字コード変換（単一パス）
    hidden [void] ProcessFiles([string] $path, [hashtable] $datasets, [bool] $convert) {
        $detector = [ZFtpExtensionDetector]::new()
        $cp932 = [System.Text.Encoding]::GetEncoding(932)
        $utf8Bom = [System.Text.UTF8Encoding]::new($true)

        # 実ファイル数を事前カウント
        $total = 0
        foreach ($ds in $datasets.Values) {
            if ($ds.DsOrg -eq "PO") {
                $dsDir = $this.ResolveDsPath($path, $ds.DsName)
                if (Test-Path $dsDir) {
                    $total += @(Get-ChildItem -Path $dsDir -File).Count
                }
            } else {
                $filePath = $this.ResolveDsPath($path, $ds.DsName)
                if (Test-Path $filePath) { $total++ }
            }
        }

        $current = 0
        foreach ($ds in $datasets.Values) {
            if ($ds.DsOrg -eq "PO") {
                $dsDir = $this.ResolveDsPath($path, $ds.DsName)
                if (!(Test-Path $dsDir)) { continue }
                $files = @(Get-ChildItem -Path $dsDir -File)
                foreach ($file in $files) {
                    $current++
                    Write-Progress -Activity "拡張子判定・文字コード変換" `
                        -Status "($current/$total) $($file.Name)" `
                        -PercentComplete ([int]($current / $total * 100))

                    # 1. 読み込み（1回のみ）
                    $content = [System.IO.File]::ReadAllText($file.FullName, $cp932)

                    # 2. 拡張子判定 + リネーム
                    $ext = $this.DetermineExtension($content, $ds, $detector)
                    $actualPath = $file.FullName
                    if ($ext) {
                        $actualPath = $this.RenameWithExtension($file.FullName, $ext, $ds.DsName, $file.Name)
                    }

                    # 3. 変換 + 書き出し
                    if ($convert) {
                        $converted = $this.Converter.ConvertText($content)
                        [System.IO.File]::WriteAllText($actualPath, $converted, $utf8Bom)
                        $this.Logger.OK("$($ds.DsName)/$([System.IO.Path]::GetFileName($actualPath))")
                    }
                }
            } else {
                $filePath = $this.ResolveDsPath($path, $ds.DsName)
                if (!(Test-Path $filePath)) { continue }
                $current++
                Write-Progress -Activity "拡張子判定・文字コード変換" `
                    -Status "($current/$total) $($ds.DsName)" `
                    -PercentComplete ([int]($current / $total * 100))

                # 1. 読み込み（1回のみ）
                $content = [System.IO.File]::ReadAllText($filePath, $cp932)

                # 2. 拡張子判定 + リネーム
                $ext = $this.DetermineExtension($content, $ds, $detector)
                $actualPath = $filePath
                if ($ext) {
                    $actualPath = $this.RenameWithExtension($filePath, $ext, $ds.DsName, $ds.DsName)
                }

                # 3. 変換 + 書き出し
                if ($convert) {
                    $converted = $this.Converter.ConvertText($content)
                    [System.IO.File]::WriteAllText($actualPath, $converted, $utf8Bom)
                    $this.Logger.OK([System.IO.Path]::GetFileName($actualPath))
                }
            }
        }

        if ($total -gt 0) {
            Write-Progress -Activity "拡張子判定・文字コード変換" -Completed
        }
    }

    # リネーム + 競合処理（戻り値: リネーム後の実パス）
    hidden [string] RenameWithExtension([string] $filePath, [string] $ext, [string] $dsName, [string] $fileName) {
        $newName = "$fileName.$ext"
        $newPath = Join-Path (Split-Path $filePath) $newName
        if (Test-Path $newPath) {
            if ($this.Force) {
                Remove-Item -Path $newPath -Force
                Rename-Item -Path $filePath -NewName $newName
                $this.Logger.Warn("  $dsName/$fileName -> .$ext（上書き）")
            } else {
                if ($this.Cmdlet.ShouldContinue(
                    "'$newName' は既に存在します。上書きしますか？",
                    "ファイル名の競合: $dsName/$fileName")) {
                    Remove-Item -Path $newPath -Force
                    Rename-Item -Path $filePath -NewName $newName
                    $this.Logger.Warn("  $dsName/$fileName -> .$ext（上書き）")
                } else {
                    $this.Logger.Warn("  $dsName/$fileName -> .$ext（スキップ）")
                    return $filePath
                }
            }
        } else {
            Rename-Item -Path $filePath -NewName $newName
            $this.Logger.Info("  $dsName/$fileName -> .$ext")
        }
        return $newPath
    }

    # 拡張子判定（優先: CSV明示 > extensionMap > 内容判定 > .txt）
    hidden [string] DetermineExtension([string] $content, [PSObject] $ds, [ZFtpExtensionDetector] $detector) {
        # 1. CSV 明示指定
        if ($ds.Extension) { return $ds.Extension }

        # 2. config.json extensionMap
        $mapResult = $this.Config.ResolveExtension($ds.DsName)
        if ($mapResult.Extension) {
            if ($mapResult.MatchCount -gt 1) {
                $this.Logger.Warn("$($ds.DsName): extensionMap で複数パターンがマッチ（最長パターンを採用）")
            }
            return $mapResult.Extension
        }

        # 3. 内容判定 → 4. 判定不能時は txt
        return $detector.Detect($content)
    }
}

# ============================================================================
# エントリポイント
# ============================================================================

# 現在のパス
$currentPath = Split-Path -Parent $MyInvocation.MyCommand.Path

# IpAddr/HostName 排他バリデーション
if ($IpAddr -and $HostName) {
    Write-Error "-IpAddr と -HostName は同時に指定できません"
    exit 1
}
if (-not $IpAddr -and -not $HostName) {
    Write-Error "-IpAddr または -HostName を指定してください"
    exit 1
}

# パス解決（絶対パス対応）
$resolvedInputFile = if ([System.IO.Path]::IsPathRooted($InputFile)) { $InputFile } else { Join-Path $currentPath $InputFile }
$resolvedOutputPath = if ([System.IO.Path]::IsPathRooted($OutputPath)) { $OutputPath } else { Join-Path $currentPath $OutputPath }
$resolvedLogDir = Join-Path $currentPath "log"
$resolvedConfigFile = if ([System.IO.Path]::IsPathRooted($ConfigFile)) { $ConfigFile } else { Join-Path $currentPath $ConfigFile }

# config.json 読み込み
$config = [ZFtpConfig]::new($resolvedConfigFile)

# HostName → IpAddr 解決
$hostInfo = $null
$resolvedIpAddr = $IpAddr
if ($HostName) {
    $hostInfo = $config.ResolveHost($HostName)
    $resolvedIpAddr = $hostInfo.ipAddr
}

# 認証解決順序: CLI > config.json > 環境変数 > プロンプト
$resolvedUserID = if ($PSBoundParameters.ContainsKey('UserID')) { $UserID } else { $null }
if ([string]::IsNullOrEmpty($resolvedUserID) -and $hostInfo) {
    if ($hostInfo.PSObject.Properties['userID'] -and $hostInfo.userID) {
        $resolvedUserID = $hostInfo.userID
    }
}
if ([string]::IsNullOrEmpty($resolvedUserID)) {
    $resolvedUserID = $env:ZFTP_USERID
}
if ([string]::IsNullOrEmpty($resolvedUserID)) {
    $resolvedUserID = Read-Host -Prompt "UserID"
}

$resolvedPassword = if ($PSBoundParameters.ContainsKey('Password')) { $Password } else { $null }
if ([string]::IsNullOrEmpty($resolvedPassword) -and $hostInfo) {
    if ($hostInfo.PSObject.Properties['password'] -and $hostInfo.password) {
        $resolvedPassword = $hostInfo.password
    }
}
if ([string]::IsNullOrEmpty($resolvedPassword)) {
    $resolvedPassword = $env:ZFTP_PASSWORD
}
if ([string]::IsNullOrEmpty($resolvedPassword)) {
    $securePassword = Read-Host -Prompt "Password" -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword)
    $resolvedPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
}

# SBCS コードページ解決
$sbcsValue = if ($Eisu) { 939 }
         elseif ($Kana) { 930 }
         elseif ($SBCS) { $SBCS }
         else           { 930 }

# インスタンス生成
$logger = [ZFtpLogger]::new($resolvedLogDir, $PSCmdlet)
$client = [ZFtpClient]::new($logger, $Timeout)
$converter = [ZFtpConverter]::new($logger)
$downloader = [ZFtpDownloader]::new(
    $client, $converter, $logger,
    $resolvedIpAddr, $resolvedUserID, $resolvedPassword,
    $resolvedInputFile,
    $resolvedOutputPath,
    $sbcsValue,
    $config,
    [bool]$Force,
    [bool]$Tree,
    $PSCmdlet
)

# 実行
try {
    $downloader.Run()
} catch {
    # ZFtpDownloader.Run() 内でログ出力済み
    exit 1
} finally {
    $logger.Dispose()
}
