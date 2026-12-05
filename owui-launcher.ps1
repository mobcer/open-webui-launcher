#Requires -Version 5.1
<#
  Open WebUI launcher
  Menu:   .\owui-launcher.ps1
  Direct: .\owui-launcher.ps1 -Mode normal|kick|debug|safe|quick|status|stuck|tail|stop|network|rag
#>
param([ValidateSet('','normal','kick','debug','safe','quick','status','stuck','tail','stop','network','rag')]
      [string]$Mode = '')

$Root     = 'F:\llm\open-webui'
$Venv     = "$Root\venv\Scripts\Activate.ps1"
$LogDir   = "$Root\logs"
$KeyFile  = "$Root\.apikey"
$MainPort = 8080
$SafePort = 8081
$MainData = "$Root\data"
$SafeData = "$Root\data-safe"
New-Item -ItemType Directory -Force $LogDir | Out-Null

function Get-ApiKey {
    if (Test-Path $KeyFile) { return (Get-Content $KeyFile -Raw).Trim() }
    return $env:OWUI_API_KEY
}

function Api {
    param($Path, [string]$Method = 'Get', $Body = $null, [int]$Port = $MainPort)
    $p = @{ Uri = "http://localhost:$Port$Path"; Method = $Method
            Headers = @{ Authorization = "Bearer $(Get-ApiKey)" } }
    if ($Body) { $p.ContentType = 'application/json'; $p.Body = ($Body | ConvertTo-Json -Depth 10) }
    Invoke-RestMethod @p
}

function Get-PortOwner([int]$Port) {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue }
}

function Test-Up([int]$Port) {
    try { Invoke-RestMethod "http://localhost:$Port/api/config" -TimeoutSec 3 | Out-Null; $true }
    catch { $false }
}

function Wait-Up([int]$Port, [int]$Seconds = 90) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    while ($t.Elapsed.TotalSeconds -lt $Seconds) {
        if (Test-Up $Port) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Get-LatestLog {
    Get-ChildItem "$LogDir\*.log", "$Root\owui.log" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

function Start-Server {
    param([string]$Name, [int]$Port, [string]$Level = 'INFO', [string]$Data = $MainData,
          [hashtable]$Extra = @{}, [switch]$Quiet, [switch]$Browser)

    $owner = Get-PortOwner $Port
    if ($owner) {
        Write-Warning "Port $Port is in use by $($owner.ProcessName) (PID $($owner.Id)). Stop it first (option 9) or use quick restart (5)."
        return
    }

    $log    = "$LogDir\owui-$Name-$(Get-Date -Format yyyyMMdd-HHmmss).log"
    $runFile = "$LogDir\run-$Name.ps1"
    $lines = @(
        ". '$Venv'",
        "`$env:PORT = '$Port'",
        "`$env:GLOBAL_LOG_LEVEL = '$Level'",
        "`$env:DATA_DIR = '$Data'",
        "`$env:PYTHONUNBUFFERED = '1'"
    )
    foreach ($k in $Extra.Keys) { $lines += "`$env:$k = '$($Extra[$k])'" }
    $lines += "Write-Host 'Open WebUI [$Name] port $Port   log: $log' -ForegroundColor Cyan"
    if ($Quiet) {
        $lines += "Write-Host 'Quiet mode: output goes to the log file only. Use option 8 to watch it.'"
        $lines += "open-webui serve > '$log' 2>&1"
    } else {
        $lines += "open-webui serve 2>&1 | Tee-Object -FilePath '$log'"
    }
    Set-Content -Path $runFile -Value $lines -Encoding UTF8

    Start-Process powershell -ArgumentList '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$runFile`""
    Write-Host "Starting [$Name] on port $Port ..."
    if (Wait-Up $Port) {
        Write-Host "UP: http://localhost:$Port" -ForegroundColor Green
        if ($Browser) { Start-Process "http://localhost:$Port" }
    } else {
        Write-Warning "Not responding after 90 s. Check the new server window for errors."
    }
}

function Show-Status {
    if (Test-Up $MainPort) {
        "Main server version: $((Api '/api/version').version)"
    } else { 'Main server is not responding' }

    try { $files = (Api '/api/v1/files/').items }
    catch { Write-Warning "File query failed: $($_.Exception.Message)"; return }

    $files | ForEach-Object {
        [pscustomobject]@{
            File   = $_.filename
            Status = $_.data.status
            AgeMin = [int]((Get-Date) - [DateTimeOffset]::FromUnixTimeSeconds($_.created_at).LocalDateTime).TotalMinutes
        }
    } | Format-Table -AutoSize

    $log = Get-LatestLog
    if ($log) {
        $ocr = (Select-String -Path $log.FullName -Pattern 'text detection result is empty').Count
        "Latest log: $($log.Name)   OCR-empty warnings so far: $ocr"
        Select-String -Path $log.FullName -Pattern 'embeddings generated|Traceback|ERROR' |
            Select-Object -Last 3 | ForEach-Object { $_.Line }
    }
}

function Clear-Stuck {
    $min  = Read-Host 'Delete processing items older than how many minutes? [60]'
    if (-not $min) { $min = 60 }
    $keep = Read-Host 'Filename to KEEP running (blank = none)'
    foreach ($f in (Api '/api/v1/files/').items) {
        if ($f.data.status -ne 'processing') { continue }
        $age = ((Get-Date) - [DateTimeOffset]::FromUnixTimeSeconds($f.created_at).LocalDateTime).TotalMinutes
        if ($age -lt [double]$min) { continue }
        if ($keep -and $f.filename -eq $keep) { continue }
        Api "/api/v1/files/$($f.id)" -Method Delete | Out-Null
        "deleted $($f.filename)"
    }
}

function Open-Tail {
    $log = Get-LatestLog
    if (-not $log) { 'No log found'; return }
    $tailFile = "$LogDir\tail.ps1"
    Set-Content $tailFile -Encoding UTF8 -Value @(
        "Get-Content '$($log.FullName)' -Wait -Tail 50 |",
        "  Where-Object { `$_ -notmatch 'aiosqlite|httpcore|files/pending|version.json' }"
    )
    Start-Process powershell -ArgumentList '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$tailFile`""
    "Filtered log opened in a new window: $($log.Name)"
}

function Test-Network {
    $targets = @(
        'https://openaipublic.blob.core.windows.net/encodings/cl100k_base.tiktoken',
        'https://huggingface.co/api/models/BAAI/bge-reranker-v2-m3',
        'https://duckduckgo.com'
    )
    foreach ($t in $targets) {
        try   { $r = Invoke-WebRequest $t -UseBasicParsing -Method Head -TimeoutSec 15; "OK    $($r.StatusCode)  $t" }
        catch { "FAIL  $t  ($($_.Exception.Message))" }
    }
}

function Set-RagRecommended {
    $c   = Api '/api/v1/retrieval/config'
    $ocr = Read-Host 'Run OCR on images inside PDFs? (slow on big manuals) [y/N]'
    $c.PDF_EXTRACT_IMAGES                    = ($ocr -eq 'y')
    $c.TEXT_SPLITTER                         = 'token'
    $c.CHUNK_SIZE                            = 1000
    $c.CHUNK_OVERLAP                         = 150
    $c.ENABLE_MARKDOWN_HEADER_TEXT_SPLITTER  = $true
    $c.ENABLE_RAG_HYBRID_SEARCH              = $false
    $c.TOP_K                                 = 5
    Api '/api/v1/retrieval/config/update' -Method Post -Body $c | Out-Null
    'RAG settings saved. Restart the server (option 5) so they apply everywhere.'
}

function Invoke-Choice([string]$Choice) {
    switch ($Choice) {
        'normal'  { Start-Server -Name main -Port $MainPort }
        'kick'    { Start-Server -Name main -Port $MainPort -Browser }
        'debug'   { Start-Server -Name debug -Port $MainPort -Level DEBUG -Quiet -Extra @{ ENV = 'dev' } -Browser }
        'safe'    { Start-Server -Name safe -Port $SafePort -Data $SafeData -Browser }
        'quick'   {
            $o = Get-PortOwner $MainPort
            if ($o -and $o.ProcessName -match 'python|open-webui') { Stop-Process -Id $o.Id -Force; Start-Sleep -Seconds 2 }
            Start-Server -Name main -Port $MainPort -Browser
        }
        'status'  { Show-Status }
        'stuck'   { Clear-Stuck }
        'tail'    { Open-Tail }
        'stop'    {
            $o = Get-PortOwner $MainPort
            if ($o) { Stop-Process -Id $o.Id -Force; 'Main server stopped' } else { 'Nothing is listening on the main port' }
        }
        'network' { Test-Network }
        'rag'     { Set-RagRecommended }
    }
}

function Show-Menu {
    Clear-Host
    $o = Get-PortOwner $MainPort
    $state = 'stopped'
    if (Test-Up $MainPort) { $state = 'RUNNING' } elseif ($o) { $state = "port busy: $($o.ProcessName)" }
    Write-Host ''
    Write-Host '  OPEN WEBUI LAUNCHER' -ForegroundColor Cyan
    Write-Host "  main  http://localhost:$MainPort   [$state]"
    Write-Host "  safe  http://localhost:$SafePort   (separate, empty data folder)"
    Write-Host ''
    Write-Host '  START'
    Write-Host '   1  Normal start'
    Write-Host '   2  Kick start (start and open browser)'
    Write-Host '   3  Debug start (full DEBUG log to file, API docs at /docs)'
    Write-Host '   4  Safe test instance (port 8081, fresh data, leaves main alone)'
    Write-Host '   5  Quick restart (stop main if it is python, then start)'
    Write-Host ''
    Write-Host '  MAINTAIN'
    Write-Host '   6  Status (server, file queue, latest log)'
    Write-Host '   7  Clear stuck uploads'
    Write-Host '   8  Watch log (filtered, new window)'
    Write-Host '   9  Stop main server'
    Write-Host '  10  Network check (tokenizer, HF, search)'
    Write-Host '  11  Apply recommended RAG settings'
    Write-Host ''
    Write-Host '   0  Exit'
    Write-Host ''
    Read-Host '  Choose'
}

$map = @{ '1'='normal'; '2'='kick'; '3'='debug'; '4'='safe'; '5'='quick'; '6'='status'
          '7'='stuck'; '8'='tail'; '9'='stop'; '10'='network'; '11'='rag' }

if ($Mode) {
    Invoke-Choice $Mode
    return
}

do {
    $c = Show-Menu
    if ($c -eq '0') { break }
    if ($map.ContainsKey($c)) { Invoke-Choice $map[$c] } else { 'Unknown choice' }
    Read-Host "`nPress Enter"
} while ($true)
