$ErrorActionPreference = "Stop"

$AppDir = Join-Path $env:LOCALAPPDATA "WA-HQ-PTT"
$ConfigPath = Join-Path $AppDir "config.json"
$WajsPath = Join-Path $AppDir "wppconnect-wa.js"
$UiPath = Join-Path $AppDir "ui.js"
$LogDir = Join-Path $AppDir "logs"
$LogPath = Join-Path $LogDir "helper.log"
$PidPath = Join-Path $AppDir "helper.pid"
$LockPath = Join-Path $AppDir "helper.lock"

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

if (Test-Path $LogPath) {
    try {
        if ((Get-Item $LogPath).Length -gt 2MB) {
            $Prev = Join-Path $LogDir "helper.prev.log"
            Remove-Item $Prev -Force -ErrorAction SilentlyContinue
            Move-Item $LogPath $Prev -Force
        }
    } catch {}
}

function Write-Log([string]$Message) {
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"), $Message
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
}

try {
    $lockStream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
} catch {
    exit 0
}

Set-Content -Path $PidPath -Value $PID -Encoding ASCII

$script:ws = $null
$script:nextId = 1
$script:uploads = @{}
$script:isInitializing = $false
$script:ffmpeg = $null

function Find-FFmpeg {
    $cmd = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $roots = @(
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"),
        "C:\ffmpeg",
        "C:\Program Files\ffmpeg"
    ) | Where-Object { $_ -and (Test-Path $_) }

    foreach ($root in $roots) {
        try {
            $hit = Get-ChildItem -Path $root -Filter ffmpeg.exe -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        } catch {}
    }

    return $null
}

function Download-Wajs {
    $tmp = "$WajsPath.download"
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $urls = @(
        "https://cdn.jsdelivr.net/npm/@wppconnect/wa-js@latest/dist/wppconnect-wa.js",
        "https://github.com/wppconnect-team/wa-js/releases/download/nightly/wppconnect-wa.js"
    )

    foreach ($url in $urls) {
        try {
            Write-Log "Downloading WA-JS from $url"
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $tmp -TimeoutSec 45
            if ((Test-Path $tmp) -and (Get-Item $tmp).Length -gt 100000) {
                Move-Item $tmp $WajsPath -Force
                Write-Log "WA-JS downloaded successfully"
                return $true
            }
        } catch {
            Write-Log "WA-JS download failed: $($_.Exception.Message)"
        }
    }

    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    return $false
}

function Send-CdpObject($Object) {
    if (-not $script:ws -or $script:ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
        throw "CDP WebSocket is not open"
    }

    $json = $Object | ConvertTo-Json -Compress -Depth 12
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $segment = [System.ArraySegment[byte]]::new($bytes)
    $script:ws.SendAsync($segment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()
}

function Receive-CdpObject {
    if (-not $script:ws) { return $null }

    $buffer = New-Object byte[] 65536
    $ms = New-Object System.IO.MemoryStream
    try {
        do {
            $segment = [System.ArraySegment[byte]]::new($buffer)
            $result = $script:ws.ReceiveAsync($segment, [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()

            if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                return $null
            }

            if ($result.Count -gt 0) {
                $ms.Write($buffer, 0, $result.Count)
            }
        } while (-not $result.EndOfMessage)

        $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
        if (-not $text) { return $null }
        return $text | ConvertFrom-Json
    } finally {
        $ms.Dispose()
    }
}

function Send-CdpNoWait([string]$Method, $Params) {
    $id = $script:nextId
    $script:nextId++
    Send-CdpObject @{ id = $id; method = $Method; params = $Params }
    return $id
}

function Handle-CdpEvent($Message) {
    if (-not $Message -or -not $Message.method) { return }

    if ($Message.method -eq "Runtime.bindingCalled" -and $Message.params.name -eq "waHQBridge") {
        Handle-BridgePayload $Message.params.payload
        return
    }

    if ($Message.method -eq "Runtime.executionContextsCleared") {
        if (-not $script:isInitializing) {
            Write-Log "Execution contexts cleared; reinjecting"
            Start-Sleep -Seconds 3
            try { Initialize-Page } catch { Write-Log "Reinject failed: $($_.Exception.Message)" }
        }
    }
}

function Send-CdpWait([string]$Method, $Params) {
    $id = $script:nextId
    $script:nextId++
    Send-CdpObject @{ id = $id; method = $Method; params = $Params }

    while ($true) {
        $msg = Receive-CdpObject
        if ($null -eq $msg) { throw "CDP connection closed" }
        if ($msg.id -eq $id) { return $msg }
        Handle-CdpEvent $msg
    }
}

function Invoke-JsNoWait([string]$Expression) {
    Send-CdpNoWait "Runtime.evaluate" @{
        expression = $Expression
        awaitPromise = $false
        returnByValue = $false
        userGesture = $true
    } | Out-Null
}

function Js-String([string]$Value) {
    if ($null -eq $Value) { return "null" }
    return ($Value | ConvertTo-Json -Compress)
}

function Set-NativeStatus([string]$Mode, [string]$Text) {
    $m = Js-String $Mode
    $t = Js-String $Text
    Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.setStatus($m,$t);"
}

function Fail-Native([string]$Text) {
    Write-Log "Native failure: $Text"
    $t = Js-String $Text
    Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.nativeFail($t);"
}

function Convert-And-Send($Upload) {
    try {
        if ($Upload.Stream) {
            $Upload.Stream.Flush()
            $Upload.Stream.Dispose()
            $Upload.Stream = $null
        }

        Set-NativeStatus "processing" "Conversione M4A..."
        Write-Log "Converting $($Upload.WebmPath) -> $($Upload.M4aPath)"

        $args = @(
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-i", $Upload.WebmPath,
            "-vn",
            "-c:a", "aac",
            "-b:a", [string]$script:config.AacBitrate,
            "-ar", [string]$script:config.SampleRate,
            "-movflags", "+faststart",
            $Upload.M4aPath
        )

        $output = & $script:ffmpeg @args 2>&1
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0 -or -not (Test-Path $Upload.M4aPath)) {
            throw "FFmpeg exit $exitCode - $($output -join ' ')"
        }

        $bytes = [System.IO.File]::ReadAllBytes($Upload.M4aPath)
        if (-not $bytes -or $bytes.Length -lt 100) { throw "Converted M4A is empty" }

        Write-Log "M4A ready: $($bytes.Length) bytes"
        Set-NativeStatus "sending" "Invio vocale HQ..."

        $sessionJs = Js-String $Upload.Session
        $chatJs = Js-String $Upload.ChatId
        Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.nativeStart($sessionJs);"

        $chunkSize = 180 * 1024
        for ($offset = 0; $offset -lt $bytes.Length; $offset += $chunkSize) {
            $count = [Math]::Min($chunkSize, $bytes.Length - $offset)
            $part = New-Object byte[] $count
            [Array]::Copy($bytes, $offset, $part, 0, $count)
            $b64 = [Convert]::ToBase64String($part)
            $b64Js = Js-String $b64
            Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.nativeChunk($sessionJs,$b64Js);"
        }

        Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.nativeFinish($sessionJs,$chatJs);"
        Write-Log "M4A transferred back to page for WPP send"
    } catch {
        Fail-Native $_.Exception.Message
    } finally {
        try { if ($Upload.Stream) { $Upload.Stream.Dispose() } } catch {}
        Remove-Item $Upload.WebmPath -Force -ErrorAction SilentlyContinue
        Remove-Item $Upload.M4aPath -Force -ErrorAction SilentlyContinue
        $script:uploads.Remove($Upload.Session)
    }
}

function Handle-BridgePayload([string]$Payload) {
    try {
        $p = $Payload | ConvertFrom-Json
        if (-not $p.action) { return }

        switch ([string]$p.action) {
            "client-log" {
                $level = [string]$p.level
                $message = [string]$p.message
                Write-Log "CLIENT[$level] $message"
            }
            "ensure-wpp" {
                Ensure-Wajs
            }
            "cleanup-wpp" {
                Write-Log "Reloading WhatsApp page to remove WA-JS after HQ send"
                Invoke-JsNoWait "setTimeout(() => location.reload(), 250);"
            }
            "upload-start" {
                $session = [string]$p.session
                if (-not $session) { throw "Missing session" }

                if ($script:uploads.ContainsKey($session)) {
                    try { $script:uploads[$session].Stream.Dispose() } catch {}
                    $script:uploads.Remove($session)
                }

                $tempBase = Join-Path $env:TEMP ("WAHQ-" + $session)
                $webm = $tempBase + ".webm"
                $m4a = $tempBase + ".m4a"
                Remove-Item $webm, $m4a -Force -ErrorAction SilentlyContinue

                $fs = [System.IO.File]::Open($webm, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                $upload = [pscustomobject]@{
                    Session = $session
                    ChatId = [string]$p.chatId
                    MimeType = [string]$p.mimeType
                    WebmPath = $webm
                    M4aPath = $m4a
                    Stream = $fs
                    ReceivedBytes = [int64]0
                    Chunks = 0
                }
                $script:uploads[$session] = $upload
                Write-Log "Upload start session=$session chat=$($upload.ChatId) expected=$($p.totalBytes)"
            }

            "upload-chunk" {
                $session = [string]$p.session
                if (-not $script:uploads.ContainsKey($session)) { throw "Unknown upload session" }
                $upload = $script:uploads[$session]
                $bytes = [Convert]::FromBase64String([string]$p.data)
                $upload.Stream.Write($bytes, 0, $bytes.Length)
                $upload.ReceivedBytes += $bytes.Length
                $upload.Chunks++
            }

            "upload-finish" {
                $session = [string]$p.session
                if (-not $script:uploads.ContainsKey($session)) { throw "Unknown upload session" }
                $upload = $script:uploads[$session]
                Write-Log "Upload finish session=$session received=$($upload.ReceivedBytes) chunks=$($upload.Chunks)"
                Convert-And-Send $upload
            }
        }
    } catch {
        Fail-Native $_.Exception.Message
    }
}

function Ensure-Wajs {
    try {
        $probe = Send-CdpWait "Runtime.evaluate" @{
            expression = "typeof WPP"
            returnByValue = $true
        }
        if ($probe.result.result.value -ne "object") {
            if (-not (Test-Path $WajsPath)) {
                if (-not (Download-Wajs)) { throw "WA-JS bundle missing and download failed" }
            }
            Write-Log "Lazy-injecting WA-JS bundle"
            $wajs = [System.IO.File]::ReadAllText($WajsPath, [System.Text.Encoding]::UTF8)
            Send-CdpWait "Runtime.evaluate" @{
                expression = $wajs
                awaitPromise = $false
                returnByValue = $false
                userGesture = $true
            } | Out-Null
            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Milliseconds 500
                $probe = Send-CdpWait "Runtime.evaluate" @{
                    expression = "typeof WPP"
                    returnByValue = $true
                }
                if ($probe.result.result.value -eq "object") { break }
            }
            if ($probe.result.result.value -ne "object") { throw "WA-JS did not expose WPP" }
        }
        Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.wppReady(true,'');"
    } catch {
        Write-Log "Lazy WA-JS injection failed: $($_.Exception.Message)"
        $msg = Js-String $_.Exception.Message
        Invoke-JsNoWait "window.__WAHQ && window.__WAHQ.wppReady(false,$msg);"
    }
}
function Initialize-Page {
    if ($script:isInitializing) { return }
    $script:isInitializing = $true
    try {
        Write-Log "Initializing WhatsApp page"

        Send-CdpWait "Runtime.enable" @{} | Out-Null
        Send-CdpWait "Runtime.addBinding" @{ name = "waHQBridge" } | Out-Null

        $configJson = $script:config | ConvertTo-Json -Compress -Depth 5
        $configExpr = "window.__WAHQ_CONFIG__ = $configJson;"
        Send-CdpWait "Runtime.evaluate" @{
            expression = $configExpr
            returnByValue = $false
        } | Out-Null

        $ui = [System.IO.File]::ReadAllText($UiPath, [System.Text.Encoding]::UTF8)
        Send-CdpWait "Runtime.evaluate" @{
            expression = $ui
            awaitPromise = $false
            returnByValue = $false
            userGesture = $true
        } | Out-Null

        Write-Log "WA HQ UI injected"
    } finally {
        $script:isInitializing = $false
    }
}

function Get-WhatsAppTarget([int]$Port) {
    try {
        $targets = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/list" -TimeoutSec 2
        $target = $targets | Where-Object {
            $_.type -eq "page" -and $_.url -like "https://web.whatsapp.com*" -and $_.webSocketDebuggerUrl
        } | Select-Object -First 1
        return $target
    } catch {
        return $null
    }
}

try {
    if (-not (Test-Path $ConfigPath)) { throw "Missing config.json" }
    if (-not (Test-Path $UiPath)) { throw "Missing ui.js" }

    $script:config = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
    $script:ffmpeg = Find-FFmpeg
    if (-not $script:ffmpeg) { throw "ffmpeg.exe not found. Run INSTALLA.cmd again." }
    Write-Log "Helper started pid=$PID ffmpeg=$script:ffmpeg"

    if (-not (Test-Path $WajsPath)) {
        if (-not (Download-Wajs)) { throw "Unable to download WA-JS" }
    }

    while ($true) {
        $target = $null
        while (-not $target) {
            $target = Get-WhatsAppTarget ([int]$script:config.DebugPort)
            if (-not $target) { Start-Sleep -Seconds 2 }
        }

        Write-Log "WhatsApp CDP target found: $($target.url)"
        $script:ws = [System.Net.WebSockets.ClientWebSocket]::new()

        try {
            $uri = [Uri]$target.webSocketDebuggerUrl
            $script:ws.ConnectAsync($uri, [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()
            Write-Log "CDP WebSocket connected"
            Initialize-Page

            while ($script:ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $msg = Receive-CdpObject
                if ($null -eq $msg) { break }
                Handle-CdpEvent $msg
            }
        } catch {
            Write-Log "CDP session error: $($_.Exception.Message)"
        } finally {
            foreach ($key in @($script:uploads.Keys)) {
                try { $script:uploads[$key].Stream.Dispose() } catch {}
                try { Remove-Item $script:uploads[$key].WebmPath -Force -ErrorAction SilentlyContinue } catch {}
                try { Remove-Item $script:uploads[$key].M4aPath -Force -ErrorAction SilentlyContinue } catch {}
            }
            $script:uploads = @{}
            try { $script:ws.Dispose() } catch {}
            $script:ws = $null
        }

        Start-Sleep -Seconds 2
    }
} catch {
    Write-Log "FATAL: $($_.Exception.Message)"
} finally {
    Remove-Item $PidPath -Force -ErrorAction SilentlyContinue
    try { $lockStream.Dispose() } catch {}
}
