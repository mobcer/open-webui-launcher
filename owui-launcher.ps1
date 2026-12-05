#Requires -Version 5.1
<#
  Open WebUI launcher
  Menu:   .\owui-launcher.ps1
  Direct: .\owui-launcher.ps1 -Mode normal|kick|debug|safe|quick|status|stuck|tail|stop|network|profile
#>
param([ValidateSet('','normal','kick','debug','safe','quick','status','stuck','tail','stop','network','profile')]
      [string]$Mode = '')

# Install folder: $env:OWUI_ROOT if set, otherwise an "open-webui" folder next to this script
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { $PWD.Path }
$Root      = if ($env:OWUI_ROOT) { $env:OWUI_ROOT } else { Join-Path $ScriptDir 'open-webui' }

$Venv     = "$Root\venv\Scripts\Activate.ps1"
$LogDir   = "$Root\logs"
$KeyFile  = "$Root\.apikey"
$MainPort = 8080
$SafePort = 8081
$MainData = "$Root\data"
$SafeData = "$Root\data-safe"
New-Item -ItemType Directory -Force $LogDir | Out-Null

# RAG profiles: pick by VRAM tier. Values are starting points, not measured limits.
$RagProfiles = @(
    @{ Name='Small  (4 GB VRAM)';   MaxGB=4;   Batch=4;  Conc=1; Chunk=800;  Overlap=100; TopK=4; Hybrid=$false }
    @{ Name='Medium (8 GB VRAM)';   MaxGB=8;   Batch=8;  Conc=1; Chunk=1000; Overlap=150; TopK=5; Hybrid=$false }
    @{ Name='Large  (12 GB VRAM)';  MaxGB=12;  Batch=16; Conc=2; Chunk=1000; Overlap=150; TopK=6; Hybrid=$false }
    @{ Name='XL     (16+ GB VRAM)'; MaxGB=999; Batch=32; Conc=2; Chunk=1200; Overlap=200; TopK=8; Hybrid=$true  }
)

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

    $log     = "$LogDir\owui-$Name-$(Get-Date -Format yyyyMMdd-HHmmss).log"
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

function Get-HardwareInfo {
    $ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
    $vramGB = $null
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        $mb = [int](& nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits | Select-Object -First 1)
        $vramGB = [math]::Round($mb / 1024)
    }
    [pscustomobject]@{ RAM_GB = $ramGB; VRAM_GB = $vramGB }
}

function Set-RagProfile {
    $hw = Get-HardwareInfo
    $vramText = if ($hw.VRAM_GB) { "$($hw.VRAM_GB) GB" } else { 'unknown (no nvidia-smi)' }
    "Detected: RAM $($hw.RAM_GB) GB, VRAM $vramText"

    $recommended = $null
    if ($hw.VRAM_GB) { $recommended = $RagProfiles | Where-Object { $hw.VRAM_GB -le $_.MaxGB } | Select-Object -First 1 }

    for ($i = 0; $i -lt $RagProfiles.Count; $i++) {
        $mark = if ($RagProfiles[$i] -eq $recommended) { ' (recommended)' } else { '' }
        "  $($i + 1)  $($RagProfiles[$i].Name)$mark"
    }
    $pick = Read-Host 'Choose a profile number (blank = cancel)'
    if (-not $pick) { return 'Cancelled' }
    $index = 0
    if (-not [int]::TryParse($pick, [ref]$index) -or $index -lt 1 -or $index -gt $RagProfiles.Count) {
        return 'Invalid choice, nothing changed'
    }
    $p = $RagProfiles[$index - 1]

    # Chunking and retrieval settings
    $c = Api '/api/v1/retrieval/config'
    $c.TEXT_SPLITTER            = 'token'
    $c.CHUNK_SIZE               = $p.Chunk
    $c.CHUNK_OVERLAP            = $p.Overlap
    $c.TOP_K                    = $p.TopK
    $c.ENABLE_RAG_HYBRID_SEARCH = $p.Hybrid
    Api '/api/v1/retrieval/config/update' -Method Post -Body $c | Out-Null

    # Embedding throughput (this endpoint needs the full embedding object)
    $e = Api '/api/v1/retrieval/embedding'
    $e.RAG_EMBEDDING_BATCH_SIZE          = $p.Batch
    $e.RAG_EMBEDDING_CONCURRENT_REQUESTS = $p.Conc
    Api '/api/v1/retrieval/embedding/update' -Method Post -Body $e | Out-Null

    "Applied $($p.Name). Restart the server (option 5) so it takes effect."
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
        'profile' { Set-RagProfile }
    }
}

function Show-Menu {
    Clear-Host
    $o = Get-PortOwner $MainPort
    $state = 'stopped'
    if (Test-Up $MainPort) { $state = 'RUNNING' } elseif ($o) { $state = "port busy: $($o.ProcessName)" }
    Write-Host ''
    Write-Host '  OPEN WEBUI LAUNCHER' -ForegroundColor Cyan
    Write-Host "  install  $Root"
    Write-Host "  main     http://localhost:$MainPort   [$state]"
    Write-Host "  safe     http://localhost:$SafePort   (separate, empty data folder)"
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
    Write-Host '  11  Apply RAG profile (detects RAM and VRAM)'
    Write-Host ''
    Write-Host '   0  Exit'
    Write-Host ''
    Read-Host '  Choose'
}

$map = @{ '1'='normal'; '2'='kick'; '3'='debug'; '4'='safe'; '5'='quick'; '6'='status'
          '7'='stuck'; '8'='tail'; '9'='stop'; '10'='network'; '11'='profile' }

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
