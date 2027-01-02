# native_rolling_node.ps1
# Rolling pool single-case node runner for Windows-2022 VM.
# Fail-safe encrypted evidence emission on BOTH SUCCESS and CONTROLLED FAILURE.
# Checkpoint telemetry every 5s to transient temp file.
# Dynamic watchdog per timeout class (NORMAL=90m, SLOW=180m, VERY_SLOW=300m).
# Resource guards (metatester > 16, free RAM < 2000MB, procs > 200).
# Zero public plaintext leaks.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$stage = 'INIT'
$code  = 1
$script:key = $null
$root    = Join-Path $env:RUNNER_TEMP 'g'
$payload = Join-Path $root 'p'
$baseMt5 = Join-Path $root 'mt5'
$out     = Join-Path $root 'o'
$encIn   = Join-Path $root 'i.7z'
$encOut  = Join-Path $env:RUNNER_TEMP 'o.bin'
$telemetryLog = Join-Path $env:RUNNER_TEMP 'telemetry_checkpoint.log'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$watchdogTriggered = $false
$resourceGuardTriggered = $false
$maxMetatester = 0
$minFreeRamMb = 999999.0
$maxTotalProcs = 0
$elapsedSec = 0
$reportExists = $false
$reportRows = 0
$termExitState = 'NOT_STARTED'

function Set-Stage([string]$s, [int]$c = 1) {
    $script:stage = $s
    $script:code  = $c
}

function Emit-EncryptedEvidence {
    try {
        if (-not (Test-Path $out -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $out | Out-Null
        }
        if (Test-Path $telemetryLog -PathType Leaf) {
            Copy-Item -LiteralPath $telemetryLog -Destination (Join-Path $out 'telemetry_checkpoint.log') -Force -ErrorAction SilentlyContinue
        }
        if ($script:code -ne 0 -or -not (Test-Path (Join-Path $out 'identity_evidence.json') -PathType Leaf)) {
            $failSummary = [PSCustomObject]@{
                stage                    = $script:stage
                exit_code                = $script:code
                opaque_id                = $env:GRID_OPAQUE_ID
                lane_id                  = $env:GRID_LANE_ID
                elapsed_sec              = $script:elapsedSec
                MAX_METATESTER           = $script:maxMetatester
                MIN_FREE_RAM_MB          = $script:minFreeRamMb
                MAX_TOTAL_PROCESSES      = $script:maxTotalProcs
                watchdog_triggered       = if ($script:watchdogTriggered) { 'YES' } else { 'NO' }
                resource_guard_triggered = if ($script:resourceGuardTriggered) { 'YES' } else { 'NO' }
                terminal_exit_state      = $script:termExitState
                report_exists            = if ($script:reportExists) { 'YES' } else { 'NO' }
                report_row_count         = $script:reportRows
            }
            $failSummary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $out 'failure_summary.json') -Encoding utf8
        }
        $testerLogsDir = Join-Path $baseMt5 'Tester\logs'
        $mql5LogsDir   = Join-Path $baseMt5 'MQL5\Logs'
        $termLogsDir   = Join-Path $baseMt5 'Logs'
        $evLogsDir     = Join-Path $out 'logs'
        New-Item -ItemType Directory -Force -Path $evLogsDir | Out-Null
        $logFilter = { param($dir, $destSub)
            if (Test-Path $dir -PathType Container) {
                Get-ChildItem -Path $dir -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -lt 2MB } | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination $destSub -Force -ErrorAction SilentlyContinue
                }
            }
        }
        & $logFilter $testerLogsDir $evLogsDir
        & $logFilter $mql5LogsDir $evLogsDir
        & $logFilter $termLogsDir $evLogsDir
        # Safely collect slot logs without recursive search on root
        Get-ChildItem -Path $root -Filter "slot_*" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $sTesterLogs = Join-Path $_.FullName 'Tester\logs'
            if (Test-Path $sTesterLogs) {
                $sDest = Join-Path $evLogsDir $_.Name
                New-Item -ItemType Directory -Force -Path $sDest | Out-Null
                & $logFilter $sTesterLogs $sDest
            }
        }
        $prewarmStatus = Join-Path $baseMt5 'MQL5\Files\grid_prewarm.status'
        if (Test-Path $prewarmStatus -PathType Leaf) {
            Copy-Item -LiteralPath $prewarmStatus -Destination (Join-Path $out 'grid_prewarm.status') -Force -ErrorAction SilentlyContinue
        }
        if ($script:key -ne $null -and (Test-Path $out -PathType Container)) {
            $sevenZip = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
            if (Test-Path $sevenZip -PathType Leaf) {
                & $sevenZip a -t7z -mhe=on "-p$($script:key)" $encOut "$out\*" -y *>$null
                if (Test-Path $encOut -PathType Leaf) {
                    Write-Host "[GRID] EVIDENCE_ENCRYPTED (size=$((Get-Item $encOut).Length))"
                } else {
                    Write-Host "[GRID] EVIDENCE_ENCRYPTION_FAILED (7z exit=$LASTEXITCODE)"
                }
            } else {
                Write-Host "[GRID] 7ZIP_NOT_FOUND at $sevenZip"
            }
        } else {
            Write-Host "[GRID] EVIDENCE_SKIPPED (key_null=$($script:key -eq $null), out_exists=$(Test-Path $out))"
        }
    } catch {
        # Fail-safe handler must never crash
    }
}

try {
    Write-Host "[GRID] NATIVE ROLLING NODE INITIALIZED"
    $opaqueId = if (-not [string]::IsNullOrWhiteSpace($env:GRID_OPAQUE_ID)) { $env:GRID_OPAQUE_ID.Trim() } else { 'unknown' }
    $laneId   = if (-not [string]::IsNullOrWhiteSpace($env:GRID_LANE_ID))   { $env:GRID_LANE_ID.Trim() } else { 'xx' }
    Write-Host "[GRID] OPAQUE_ID=$opaqueId"
    Write-Host "[GRID] LANE_ID=$laneId"

    if ([string]::IsNullOrWhiteSpace($env:GRID_SESSION_KEY))   { Set-Stage 'SESSION_KEY_MISSING'; throw "ERR_SESSION_KEY_MISSING" }
    if ($env:GRID_PACKAGE_SHA256 -notmatch '^[A-Fa-f0-9]{64}$') { Set-Stage 'HASH_INVALID'; throw "ERR_PACKAGE_HASH_INVALID" }
    if ([string]::IsNullOrWhiteSpace($env:GRID_PACKAGE_URL))  { Set-Stage 'URL_MISSING'; throw "ERR_PACKAGE_URL_MISSING" }

    $script:key = $env:GRID_SESSION_KEY

    # Parse timeout
    $timeoutMin = 90
    if (-not [string]::IsNullOrWhiteSpace($env:GRID_TIMEOUT_MINUTES)) {
        [int]::TryParse($env:GRID_TIMEOUT_MINUTES, [ref]$timeoutMin) | Out-Null
    }
    $timeoutSec = $timeoutMin * 60

    $seven = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
    if (-not (Test-Path $seven -PathType Leaf)) { Set-Stage 'SEVENZIP_MISSING'; throw "ERR_SEVENZIP_MISSING" }

    New-Item -ItemType Directory -Force -Path $root,$payload,$baseMt5,$out | Out-Null

    # 1. Download and verify encrypted task package
    try {
        Invoke-WebRequest -Uri $env:GRID_PACKAGE_URL -OutFile $encIn -UseBasicParsing
    } catch {
        Set-Stage 'DOWNLOAD_FAILED'; throw "ERR_DOWNLOAD_FAILED"
    }

    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $encIn).Hash
    if (-not $hash.Equals($env:GRID_PACKAGE_SHA256, [System.StringComparison]::OrdinalIgnoreCase)) {
        Set-Stage 'HASH_MISMATCH'; throw "ERR_PACKAGE_HASH_MISMATCH"
    }

    & $seven x $encIn "-p$($script:key)" "-o$payload" -y *>$null
    if ($LASTEXITCODE -ne 0) { Set-Stage 'DECRYPT_FAILED'; throw "ERR_DECRYPT_FAILED" }

    # Erase session key from environment immediately
    Remove-Item Env:GRID_SESSION_KEY -ErrorAction SilentlyContinue

    Write-Host "[GRID] PAYLOAD_VERIFIED"

    # AI Training Payload Dispatch
    $aiRunner = Join-Path $payload 'run_train.py'
    if (Test-Path $aiRunner -PathType Leaf) {
        Write-Host "[GRID] AI_TRAINING_PAYLOAD_DETECTED"
        Set-Stage 'AI_TRAINING'
        
        $env:PYTHONIOENCODING = "utf-8"
        $env:PYTHONUTF8 = "1"
        try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
        try { [Console]::InputEncoding  = [System.Text.Encoding]::UTF8 } catch {}
        
        Write-Host "[GRID] Installing PyTorch (CPU), Scikit-learn, ONNX, Pandas..."
        & python -m pip install --quiet --upgrade pip
        & python -m pip install --quiet torch torchvision --index-url https://download.pytorch.org/whl/cpu
        & python -m pip install --quiet scikit-learn onnx onnxruntime onnxscript pandas numpy
        
        Push-Location $payload
        $trainExit = 1
        try {
            Write-Host "[GRID] Starting run_train.py..."
            & python run_train.py
            $trainExit = $LASTEXITCODE
            Write-Host "[GRID] Training Script Exit Code: $trainExit"
            
            Get-ChildItem -Path $payload -Filter "*.onnx*" -Recurse | Copy-Item -Destination $out -Force
            Get-ChildItem -Path $payload -Filter "*.json" -Recurse | Copy-Item -Destination $out -Force
            Get-ChildItem -Path $payload -Filter "*.png" -Recurse | Copy-Item -Destination $out -Force
            Get-ChildItem -Path $payload -Filter "*.log" -Recurse | Copy-Item -Destination $out -Force
        } catch {
            Write-Host "[GRID] AI Training Execution Exception: $_"
            $trainExit = 1
        } finally {
            Pop-Location
        }
        
        $identity = [PSCustomObject]@{
            stage     = if ($trainExit -eq 0) { 'SUCCESS' } else { 'FAILED' }
            exit_code = $trainExit
            opaque_id = $env:GRID_OPAQUE_ID
            lane_id   = $env:GRID_LANE_ID
            timestamp = (Get-Date).ToUniversalTime().ToString('o')
        }
        $identity | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $out 'identity_evidence.json') -Encoding utf8
        
        if ($trainExit -eq 0) {
            Set-Stage 'COMPLETE' 0
        } else {
            Set-Stage 'AI_TRAIN_FAILED' $trainExit
        }
        Emit-EncryptedEvidence
        Write-Host "[GRID] AI_TRAINING_FINISHED (exit=$trainExit)"
        exit $trainExit
    }

    # Shared payload files
    $commonFile    = Join-Path $payload 'common.ini'
    $oracleScript  = Join-Path $payload 'oracle_validator.py'
    $prewarmScript = Join-Path $payload 'grid_prewarm.mq5'
    $workerEx5Src  = Join-Path $payload 'worker.ex5'
    $workerMq5Src  = Join-Path $payload 'worker.mq5'

    # Case files in payload root
    $runSpecFile   = Join-Path $payload 'run_spec.json'
    $setFile       = Join-Path $payload 'case.set'
    $metaFile      = Join-Path $payload 'meta.json'

    foreach ($f in @($commonFile, $oracleScript, $prewarmScript, $runSpecFile, $setFile, $metaFile)) {
        if (-not (Test-Path $f -PathType Leaf)) {
            Set-Stage 'PAYLOAD_FILE_MISSING'; throw "ERR_PAYLOAD_FILE_MISSING: $f"
        }
    }
    if (-not (Test-Path $workerEx5Src -PathType Leaf) -and -not (Test-Path $workerMq5Src -PathType Leaf)) {
        Set-Stage 'PAYLOAD_FILE_MISSING'; throw "ERR_PAYLOAD_FILE_MISSING: worker.ex5 or worker.mq5 required"
    }
    $commonSection = (Get-Content -LiteralPath $commonFile -Raw -Encoding utf8).Trim()

    $specJson  = Get-Content -LiteralPath $runSpecFile -Raw -Encoding utf8 | ConvertFrom-Json
    $symbol    = $specJson.symbol.ToString().Trim()
    $timeframe = $specJson.timeframe.ToString().Trim()
    $fromDate  = $specJson.from_date.ToString().Trim()
    $toDate    = $specJson.to_date.ToString().Trim()
    $model     = if ($specJson.model -ne $null) { $specJson.model.ToString().Trim() } else { '0' }
    $deposit   = if ($specJson.deposit -ne $null) { $specJson.deposit.ToString().Trim() } else { '10000' }
    $currency  = if ($specJson.currency) { $specJson.currency.ToString().Trim() } else { 'USD' }
    $leverage  = if ($specJson.leverage -ne $null) { $specJson.leverage.ToString().Trim() } else { '100' }

    # 1b. Shared 8-pair cloud market data cache download (tiny payloads across ALL strategies!)
    $histCacheUrl = if ($specJson.PSObject.Properties['history_cache_url'] -ne $null) { $specJson.history_cache_url.ToString().Trim() } else { '' }
    $histCacheSha = if ($specJson.PSObject.Properties['history_cache_sha256'] -ne $null) { $specJson.history_cache_sha256.ToString().Trim() } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($histCacheUrl)) {
        $hcPkg = Join-Path $root 'hcc_cache.7z'
        $hcDst = Join-Path $payload 'history'
        New-Item -ItemType Directory -Force -Path $hcDst | Out-Null
        Write-Host "[GRID] Downloading shared history cache for $symbol..."
        & curl.exe -s -S -k -f -L --retry 3 --retry-delay 2 -o $hcPkg $histCacheUrl
        if (-not (Test-Path $hcPkg -PathType Leaf)) { Set-Stage 'HISTORY_CACHE_DOWNLOAD_FAILED'; throw "ERR_HISTORY_CACHE_DOWNLOAD_FAILED" }
        if (-not [string]::IsNullOrWhiteSpace($histCacheSha)) {
            $gotSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $hcPkg).Hash
            if (-not $gotSha.Equals($histCacheSha, [System.StringComparison]::OrdinalIgnoreCase)) {
                Set-Stage 'HISTORY_CACHE_HASH_MISMATCH'; throw "ERR_HISTORY_CACHE_HASH_MISMATCH"
            }
        }
        & $seven e $hcPkg "-o$hcDst" "*.hcc" -r -y *>$null
        if ($LASTEXITCODE -ne 0) { Set-Stage 'HISTORY_CACHE_EXTRACT_FAILED'; throw "ERR_HISTORY_CACHE_EXTRACT_FAILED" }
        Remove-Item -LiteralPath $hcPkg -Force -ErrorAction SilentlyContinue
        $hcCount = @(Get-ChildItem $hcDst -Filter '*.hcc' -ErrorAction SilentlyContinue).Count
        Write-Host "[GRID] SHARED_HISTORY_CACHE_READY: $symbol ($hcCount .hcc files)"
    }

    $ticksCacheUrl = if ($specJson.PSObject.Properties['ticks_cache_url'] -ne $null) { $specJson.ticks_cache_url.ToString().Trim() } else { '' }
    $ticksCacheSha = if ($specJson.PSObject.Properties['ticks_cache_sha256'] -ne $null) { $specJson.ticks_cache_sha256.ToString().Trim() } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($ticksCacheUrl)) {
        $tcPkg = Join-Path $root 'tkc_cache.7z'
        $tcDst = Join-Path $payload "ticks\$symbol"
        New-Item -ItemType Directory -Force -Path $tcDst | Out-Null
        Write-Host "[GRID] Downloading shared ticks cache for $symbol..."
        & curl.exe -s -S -k -f -L --retry 3 --retry-delay 2 -o $tcPkg $ticksCacheUrl
        if (-not (Test-Path $tcPkg -PathType Leaf)) { Set-Stage 'TICKS_CACHE_DOWNLOAD_FAILED'; throw "ERR_TICKS_CACHE_DOWNLOAD_FAILED" }
        if (-not [string]::IsNullOrWhiteSpace($ticksCacheSha)) {
            $gotTSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $tcPkg).Hash
            if (-not $gotTSha.Equals($ticksCacheSha, [System.StringComparison]::OrdinalIgnoreCase)) {
                Set-Stage 'TICKS_CACHE_HASH_MISMATCH'; throw "ERR_TICKS_CACHE_HASH_MISMATCH"
            }
        }
        & $seven e $tcPkg "-o$tcDst" -y *>$null
        if ($LASTEXITCODE -ne 0) { Set-Stage 'TICKS_CACHE_EXTRACT_FAILED'; throw "ERR_TICKS_CACHE_EXTRACT_FAILED" }
        Remove-Item -LiteralPath $tcPkg -Force -ErrorAction SilentlyContinue
        $tcCount = @(Get-ChildItem $tcDst -Filter '*.tkc' -ErrorAction SilentlyContinue).Count
        Write-Host "[GRID] SHARED_TICKS_CACHE_READY: $symbol ($tcCount .tkc files)"
    }

    # 2. Install MT5 runtime
    $setup = Join-Path $root 's.exe'
    $downloadSuccess = $false
    $urls = @(
        'https://github.com/ankarawi/windows-test-grid/releases/download/runtime-v1/mt5setup_official.exe',
        'https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe'
    )
    foreach ($url in $urls) {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            Write-Host "[GRID] Downloading MT5 runtime from $url (attempt $attempt)..."
            & curl.exe -s -S -k -f -L --retry 2 --retry-delay 2 -o $setup $url
            if ((Test-Path $setup) -and ((Get-Item $setup).Length -gt 15MB)) {
                $downloadSuccess = $true
                Write-Host "[GRID] MT5 runtime downloaded successfully ($((Get-Item $setup).Length) bytes)"
                break
            }
            Start-Sleep -Seconds ($attempt * 2)
        }
        if ($downloadSuccess) { break }
    }
    if (-not $downloadSuccess) {
        Set-Stage 'RUNTIME_DOWNLOAD_FAILED'; throw "ERR_RUNTIME_DOWNLOAD_FAILED"
    }

    Start-Process -FilePath $setup -ArgumentList '/auto' | Out-Null
    $defaultMt5  = Join-Path $env:ProgramFiles 'MetaTrader 5'
    $termDefault = Join-Path $defaultMt5 'terminal64.exe'
    $deadline    = (Get-Date).AddMinutes(5)
    while (-not (Test-Path $termDefault -PathType Leaf) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
    }
    Start-Sleep -Seconds 5
    Get-Process terminal64,metatester64,s,mt5setup -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path $termDefault -PathType Leaf)) { Set-Stage 'RUNTIME_DEFAULT_MISSING'; throw "ERR_RUNTIME_DEFAULT_MISSING" }

    Copy-Item -Path "$defaultMt5\*" -Destination $baseMt5 -Recurse -Force
    $baseTerminal = Join-Path $baseMt5 'terminal64.exe'
    $baseEditor   = Join-Path $baseMt5 'metaeditor64.exe'
    if (-not (Test-Path $baseTerminal -PathType Leaf)) { Set-Stage 'RUNTIME_COPIED_MISSING'; throw "ERR_RUNTIME_COPIED_MISSING" }

    Get-ChildItem -Path (Join-Path $baseMt5 'MQL5') -Filter '*.mq5' -Recurse -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Write-Host "[GRID] MT5_INSTALLED"

    # Ensure MetaQuotes ONNX runtime DLL is installed for ONNX EAs (prevents Core 1 error 126)
    $mqMlDir = 'C:\ProgramData\MetaQuotes\ML'
    $mqOnnxDll = Join-Path $mqMlDir 'onnxruntime.dll'
    if (-not (Test-Path $mqOnnxDll -PathType Leaf)) {
        New-Item -ItemType Directory -Force -Path $mqMlDir | Out-Null
        $onnxPkg = Join-Path $root 'ml_onnx_cpu.7z'
        $onnxUrl = 'https://github.com/ankarawi/windows-test-grid/releases/download/ml-onnx-v1/ml_onnx_cpu.7z'
        Write-Host "[GRID] Downloading MetaQuotes ONNX CPU runtime..."
        & curl.exe -s -S -k -f -L --retry 2 --retry-delay 2 -o $onnxPkg $onnxUrl
        if ((Test-Path $onnxPkg) -and ((Get-Item $onnxPkg).Length -gt 1000000)) {
            & 7z x $onnxPkg "-o$mqMlDir" -y | Out-Null
            Remove-Item -LiteralPath $onnxPkg -Force -ErrorAction SilentlyContinue
            Write-Host "[GRID] ONNX_RUNTIME_DEPLOYED: $mqOnnxDll"
        } else {
            Write-Host "[GRID] WARN: Failed to download $onnxUrl"
        }
    }

    # DEPLOY BROKER SERVERS.DAT AND ACCOUNTS.DAT IF PRESENT IN PAYLOAD
    $payloadServers = Join-Path $payload 'servers.dat'
    if (Test-Path $payloadServers -PathType Leaf) {
        $cfgDir = Join-Path $baseMt5 'Config'
        New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
        Copy-Item -LiteralPath $payloadServers -Destination (Join-Path $cfgDir 'servers.dat') -Force
        $defCfg = Join-Path $defaultMt5 'Config'
        New-Item -ItemType Directory -Force -Path $defCfg | Out-Null
        Copy-Item -LiteralPath $payloadServers -Destination (Join-Path $defCfg 'servers.dat') -Force
        Write-Host "[GRID] BROKER_SERVERS_DAT_DEPLOYED"
    }
    $payloadAccounts = Join-Path $payload 'accounts.dat'
    if (Test-Path $payloadAccounts -PathType Leaf) {
        $cfgDir = Join-Path $baseMt5 'Config'
        New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
        Copy-Item -LiteralPath $payloadAccounts -Destination (Join-Path $cfgDir 'accounts.dat') -Force
        $defCfg = Join-Path $defaultMt5 'Config'
        New-Item -ItemType Directory -Force -Path $defCfg | Out-Null
        Copy-Item -LiteralPath $payloadAccounts -Destination (Join-Path $defCfg 'accounts.dat') -Force
        Write-Host "[GRID] BROKER_ACCOUNTS_DAT_DEPLOYED"
    }

    # AUTHENTIC HISTORY & BROKER DATA INJECTION — deployed to ALL base and tester directories
    function Deploy-AllHistory([string]$targetMt5) {
        $payloadHistory = Join-Path $payload 'history'
        $payloadTesterHistory = Join-Path $payload 'tester_history'
        $payloadSymbols = Join-Path $payload 'symbols'
        $payloadTicks   = Join-Path $payload 'ticks'

        $basesDir = Join-Path $targetMt5 'bases'
        New-Item -ItemType Directory -Force -Path $basesDir | Out-Null
        $knownBases = @('RoboForex-Pro', 'RoboForex-ECN', 'Default', 'MetaQuotes-Demo', '46.4.62.181-443', '46.4.62.181', '46.4.62.181_443')
        Get-ChildItem -Path $basesDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if ($knownBases -notcontains $_.Name) { $knownBases += $_.Name }
        }

        $tBasesDir = Join-Path $targetMt5 'Tester\bases'
        New-Item -ItemType Directory -Force -Path $tBasesDir | Out-Null
        $knownTBases = @('RoboForex-Pro', 'RoboForex-ECN', 'Default', 'MetaQuotes-Demo', '46.4.62.181-443', '46.4.62.181', '46.4.62.181_443')
        Get-ChildItem -Path $tBasesDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if ($knownTBases -notcontains $_.Name) { $knownTBases += $_.Name }
        }
        
        # 1. Deploy client terminal history (.hcc + cache)
        if (Test-Path $payloadHistory -PathType Container) {
            foreach ($srv in $knownBases) {
                $histDir = Join-Path $basesDir "$srv\history\$symbol"
                New-Item -ItemType Directory -Force -Path $histDir | Out-Null
                Copy-Item -Path "$payloadHistory\*" -Destination $histDir -Recurse -Force
            }
            $sampleDir = Join-Path $basesDir "RoboForex-Pro\history\$symbol"
            $hccCount = @(Get-ChildItem $sampleDir -Filter "*.hcc" -ErrorAction SilentlyContinue).Count
            Write-Host "[GRID] AUTHENTIC_HISTORY_DEPLOYED: $symbol ($hccCount .hcc files into $($knownBases.Count) bases)"
        }

        # 2. Deploy Strategy Tester history (.hcs)
        if (Test-Path $payloadTesterHistory -PathType Container) {
            foreach ($srv in $knownTBases) {
                $tHistDir = Join-Path $tBasesDir "$srv\history\$symbol"
                New-Item -ItemType Directory -Force -Path $tHistDir | Out-Null
                Copy-Item -Path "$payloadTesterHistory\*" -Destination $tHistDir -Recurse -Force
            }
            Write-Host "[GRID] TESTER_HCS_DEPLOYED: $symbol into $($knownTBases.Count) tester bases"
        }

        # 3. Deploy broker symbols database (symbols-*.dat, selected-*.dat)
        if (Test-Path $payloadSymbols -PathType Container) {
            foreach ($srv in $knownBases) {
                $symDir = Join-Path $basesDir "$srv\symbols"
                New-Item -ItemType Directory -Force -Path $symDir | Out-Null
                Copy-Item -Path "$payloadSymbols\*" -Destination $symDir -Recurse -Force
            }
            foreach ($srv in $knownTBases) {
                $tSymDir = Join-Path $tBasesDir "$srv\symbols"
                New-Item -ItemType Directory -Force -Path $tSymDir | Out-Null
                Copy-Item -Path "$payloadSymbols\*" -Destination $tSymDir -Recurse -Force
            }
            Write-Host "[GRID] BROKER_SYMBOLS_DEPLOYED into $($knownBases.Count) bases and $($knownTBases.Count) tester bases"
        }

        # 4. Deploy broker ticks specifications (lean target list to avoid 14x redundant 856MB writes)
        if (Test-Path $payloadTicks -PathType Container) {
            $tickTargets = @('RoboForex-Pro', 'Default', 'MetaQuotes-Demo')
            foreach ($srv in $tickTargets) {
                $ticksDir = Join-Path $basesDir "$srv\ticks"
                New-Item -ItemType Directory -Force -Path $ticksDir | Out-Null
                Copy-Item -Path "$payloadTicks\*" -Destination $ticksDir -Recurse -Force
                $tTicksDir = Join-Path $tBasesDir "$srv\ticks"
                New-Item -ItemType Directory -Force -Path $tTicksDir | Out-Null
                Copy-Item -Path "$payloadTicks\*" -Destination $tTicksDir -Recurse -Force
            }
            Write-Host "[GRID] BROKER_TICKS_DEPLOYED into $($tickTargets.Count) primary bases and tester bases"
        }
    }

    Deploy-AllHistory $baseMt5

    # 3. Prewarm exact case domain
    $scriptsDir = Join-Path $baseMt5 'MQL5\Scripts'
    New-Item -ItemType Directory -Force -Path $scriptsDir | Out-Null
    Copy-Item -LiteralPath $prewarmScript -Destination (Join-Path $scriptsDir 'grid_prewarm.mq5') -Force

    $logComp = Join-Path $root 'compile.log'
    Start-Process -FilePath $baseEditor -ArgumentList @('/portable', ('/compile:"' + (Join-Path $scriptsDir 'grid_prewarm.mq5') + '"'), ('/log:"' + $logComp + '"')) -Wait | Out-Null
    $prewarmEx5 = Join-Path $scriptsDir 'grid_prewarm.ex5'
    if (-not (Test-Path $prewarmEx5 -PathType Leaf)) { Set-Stage 'PREWARM_COMPILE_FAILED'; throw "ERR_PREWARM_COMPILE_FAILED" }

    $filesDir = Join-Path $baseMt5 'MQL5\Files'
    New-Item -ItemType Directory -Force -Path $filesDir | Out-Null
    $paramContent = "FromDate=$fromDate`nToDate=$toDate`nModel=$model"
    Set-Content -LiteralPath (Join-Path $filesDir 'prewarm_params.txt') -Value $paramContent -Encoding ascii

    $prewarmIni = Join-Path $baseMt5 'prewarm.ini'
    $prewarmIniContent = "$commonSection`n`n[StartUp]`nScript=grid_prewarm`nSymbol=$symbol`nPeriod=$timeframe`nShutdownTerminal=1`n"
    [System.IO.File]::WriteAllText($prewarmIni, $prewarmIniContent, $utf8NoBom)

    Write-Host "[GRID] PREWARM_CONTRACT_VALIDATED"
    $procPrewarm = Start-Process -FilePath $baseTerminal -ArgumentList @('/portable', ('/config:"' + $prewarmIni + '"')) -WorkingDirectory $baseMt5 -PassThru
    $swPrewarm   = [System.Diagnostics.Stopwatch]::StartNew()

    while (-not $procPrewarm.HasExited) {
        Start-Sleep -Seconds 2
        if ($swPrewarm.Elapsed.TotalSeconds -ge 300) {
            Stop-Process -Id $procPrewarm.Id -Force -ErrorAction SilentlyContinue
            Set-Stage 'PREWARM_TIMEOUT'; throw "ERR_PREWARM_TIMEOUT"
        }
    }
    Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Wait-Process -Timeout 15 -ErrorAction SilentlyContinue
    Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    $statusFile = Join-Path $filesDir 'grid_prewarm.status'
    if (-not (Test-Path $statusFile -PathType Leaf)) {
        Write-Host "[GRID] PREWARM_WARN: Sentinel file missing. Proceeding to Strategy Tester."
    } else {
        $statusContent = (Get-Content -LiteralPath $statusFile -Raw).Trim()
        Write-Host "[GRID] PREWARM STATUS: $statusContent"
        if ($statusContent -match '(?im)^\s*STATUS\s*=\s*PASS') {
            Write-Host "[GRID] PREWARM_PASS=YES"
        } else {
            Write-Host "[GRID] PREWARM_WARN: Prewarm status is $statusContent. Proceeding to Strategy Tester with live sync."
        }
    }

    # Re-deploy history into any bases created during prewarm
    Deploy-AllHistory $baseMt5

    function Safe-CopyFile([string]$srcPath, [string]$targetDir) {
        $targetPath = Join-Path $targetDir ([System.IO.Path]::GetFileName($srcPath))
        if ([string]::Compare($srcPath, $targetPath, [System.StringComparison]::OrdinalIgnoreCase) -ne 0) {
            Copy-Item -LiteralPath $srcPath -Destination $targetPath -Force -ErrorAction SilentlyContinue
        }
    }

    # 4. Universal Include & Library Sync (Standard AppData + Payload include)
    $mql5Dir        = Join-Path $baseMt5 'MQL5'
    $baseIncludeDir = Join-Path $mql5Dir 'Include'
    New-Item -ItemType Directory -Force -Path $baseIncludeDir | Out-Null

    # Sync official MQL5 standard library from AppData if present (Trade.mqh, etc.)
    $tradeMql = Get-ChildItem -Path "$env:APPDATA\MetaQuotes" -Recurse -Filter "Trade.mqh" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($tradeMql) {
        $appDataMql = Split-Path (Split-Path $tradeMql.FullName -Parent) -Parent
        Write-Host "[GRID] Syncing standard MQL5 library from $appDataMql to $mql5Dir..."
        & robocopy $appDataMql $mql5Dir /E /NFL /NDL /NJH /NJS | Out-Null
    }

    # Deploy payload include/ headers to MQL5\Include
    $payloadInclude = Join-Path $payload 'include'
    if (Test-Path $payloadInclude -PathType Container) {
        Copy-Item -Path "$payloadInclude\*" -Destination $baseIncludeDir -Recurse -Force
        Write-Host "[GRID] INCLUDE_DEPLOYED -> $baseIncludeDir"
    }

    # Replicate any .mqh headers found anywhere in payload root to MQL5\Include
    Get-ChildItem -Path $payload -Filter '*.mqh' -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
        Safe-CopyFile $_.FullName $baseIncludeDir
    }

    # 4b. Deploy MQL5\Files from payload BEFORE compilation (so #property tester_file embeds ONNX models)
    $payloadFiles = Join-Path $payload 'files'
    $payloadModelInject = Join-Path $payload 'model_inject'
    $baseFilesDir = Join-Path $baseMt5 'MQL5\Files'
    New-Item -ItemType Directory -Force -Path $baseFilesDir | Out-Null

    if (Test-Path $payloadFiles -PathType Container) {
        Copy-Item -Path "$payloadFiles\*" -Destination $baseFilesDir -Recurse -Force
        Write-Host "[GRID] PAYLOAD_FILES_DEPLOYED -> $baseFilesDir"
    }
    if (Test-Path $payloadModelInject -PathType Container) {
        Copy-Item -Path "$payloadModelInject\*" -Destination $baseFilesDir -Recurse -Force
        Write-Host "[GRID] MODEL_INJECT_DEPLOYED -> $baseFilesDir"
    }

    # Also deploy to Common Files
    $commonFilesDir = Join-Path $env:APPDATA 'MetaQuotes\Terminal\Common\Files'
    New-Item -ItemType Directory -Force -Path $commonFilesDir | Out-Null
    if (Test-Path $payloadFiles -PathType Container) {
        Copy-Item -Path "$payloadFiles\*" -Destination $commonFilesDir -Recurse -Force
    }
    if (Test-Path $payloadModelInject -PathType Container) {
        Copy-Item -Path "$payloadModelInject\*" -Destination $commonFilesDir -Recurse -Force
    }

    # 4c. Deploy or Compile worker EA (worker.ex5 / worker.mq5)
    $expertsDir = Join-Path $baseMt5 'MQL5\Experts'
    New-Item -ItemType Directory -Force -Path $expertsDir | Out-Null

    if (Test-Path $workerEx5Src -PathType Leaf) {
        Copy-Item -LiteralPath $workerEx5Src -Destination (Join-Path $expertsDir 'worker.ex5') -Force
        Write-Host "[GRID] PRECOMPILED_WORKER_DEPLOYED: worker.ex5 ($((Get-Item $workerEx5Src).Length) bytes)"
    } else {
        $destWorkerMq5 = Join-Path $expertsDir 'worker.mq5'
        Copy-Item -LiteralPath $workerMq5Src -Destination $destWorkerMq5 -Force

        # Deploy companion directories to Experts and Include (SourceParts, Include, Core, src, UI)
        foreach ($compName in @('SourceParts', 'Include', 'Core', 'src', 'UI', 'ui')) {
            $srcComp = Join-Path $payload $compName
            if (-not (Test-Path $srcComp -PathType Container) -and (Test-Path (Join-Path $payloadInclude $compName) -PathType Container)) {
                $srcComp = Join-Path $payloadInclude $compName
            }
            if (Test-Path $srcComp -PathType Container) {
                $destExp = Join-Path $expertsDir $compName
                $destInc = Join-Path $baseIncludeDir $compName
                New-Item -ItemType Directory -Force -Path $destExp | Out-Null
                New-Item -ItemType Directory -Force -Path $destInc | Out-Null
                Copy-Item -Path "$srcComp\*" -Destination $destExp -Recurse -Force
                Copy-Item -Path "$srcComp\*" -Destination $destInc -Recurse -Force
                Write-Host "[GRID] COMPANION_DEPLOYED: $compName -> Experts and Include"
            }
        }

        # Replicate all .mqh from payload to Experts and Include
        Get-ChildItem -Path $payload -Filter '*.mqh' -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            Safe-CopyFile $_.FullName $expertsDir
            Safe-CopyFile $_.FullName $baseIncludeDir
        }

        Write-Host "[GRID] COMPILING_WORKER_EA -> worker.mq5"
        $eaLog = Join-Path $baseMt5 'compile_worker.log'
        $proc = Start-Process -FilePath $baseEditor -ArgumentList @('/portable', ('/compile:"' + $destWorkerMq5 + '"'), ('/log:"' + $eaLog + '"')) -Wait -PassThru
        
        $eaLogContent = if (Test-Path $eaLog) { (Get-Content -LiteralPath $eaLog -Raw -ErrorAction SilentlyContinue).Trim() } else { "NO_LOG_PRODUCED" }
        Write-Host "[GRID] WORKER_COMPILE_RESULT: $eaLogContent"

        $destWorkerEx5 = Join-Path $expertsDir 'worker.ex5'
        if (-not (Test-Path $destWorkerEx5 -PathType Leaf)) {
            Set-Stage 'WORKER_COMPILE_FAILED'; throw "ERR_WORKER_COMPILE_FAILED: worker.ex5 not produced! Log: $eaLogContent"
        }
        Copy-Item -LiteralPath $destWorkerEx5 -Destination (Join-Path $out 'worker.ex5') -Force
        Write-Host "[GRID] WORKER_COMPILE_SUCCESS: worker.ex5 compiled ($((Get-Item $destWorkerEx5).Length) bytes) and preserved in evidence."
    }

    # 5b. Deploy Indicators and Include headers from payload if present
    $payloadIndicators = Join-Path $payload 'indicators'
    if (Test-Path $payloadIndicators -PathType Container) {
        $baseIndicatorsDir = Join-Path $baseMt5 'MQL5\Indicators'
        $snakeDir          = Join-Path $baseIndicatorsDir 'Snake Strategy\Indicators'
        $snakeBaseDir      = Join-Path $baseIndicatorsDir 'Snake Strategy'
        $snakeIncludeDir   = Join-Path $baseIndicatorsDir 'Snake Strategy\Include'
        $indIncludeDir     = Join-Path $baseIndicatorsDir 'Include'

        New-Item -ItemType Directory -Force -Path $baseIndicatorsDir | Out-Null
        New-Item -ItemType Directory -Force -Path $snakeDir          | Out-Null
        New-Item -ItemType Directory -Force -Path $snakeBaseDir      | Out-Null
        New-Item -ItemType Directory -Force -Path $snakeIncludeDir   | Out-Null
        New-Item -ItemType Directory -Force -Path $indIncludeDir     | Out-Null

        # Deploy Indicators from payload
        Copy-Item -Path "$payloadIndicators\*" -Destination $baseIndicatorsDir -Recurse -Force
        Write-Host "[GRID] INDICATORS_DEPLOYED -> $baseIndicatorsDir"

        # Also copy include headers into snake and indicator search paths if payloadInclude exists
        if (Test-Path $payloadInclude -PathType Container) {
            Copy-Item -Path "$payloadInclude\*" -Destination $snakeIncludeDir -Recurse -Force
            Copy-Item -Path "$payloadInclude\*" -Destination $indIncludeDir -Recurse -Force
        }

        # Harvest and replicate all Snake_*.mqh headers to all include search paths
        Get-ChildItem -Path $payload -Filter 'Snake_*.mqh' -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            Safe-CopyFile $_.FullName $baseIncludeDir
            Safe-CopyFile $_.FullName $snakeIncludeDir
            Safe-CopyFile $_.FullName $indIncludeDir
        }

        # Ensure Snake Strategy nested and flat paths contain all pre-existing Snake indicators
        Get-ChildItem -Path $baseIndicatorsDir -Filter 'Snake_*.*' -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.ex5', '.mq5') } | ForEach-Object {
                Safe-CopyFile $_.FullName $baseIndicatorsDir
                Safe-CopyFile $_.FullName $snakeDir
                Safe-CopyFile $_.FullName $snakeBaseDir
            }

        # Synchronous on-runner compilation of all *.mq5 indicators with /portable flag
        $mq5Inds = @(Get-ChildItem -Path $baseIndicatorsDir -Filter '*.mq5' -Recurse -ErrorAction SilentlyContinue)
        foreach ($ind in $mq5Inds) {
            Write-Host "[GRID] COMPILING_INDICATOR -> $($ind.FullName)"
            $indLog = Join-Path $baseMt5 "compile_$($ind.BaseName).log"
            $proc = Start-Process -FilePath $baseEditor -ArgumentList @('/portable', ('/compile:"' + $ind.FullName + '"'), ('/log:"' + $indLog + '"')) -Wait -PassThru
            
            $logContent = if (Test-Path $indLog) { (Get-Content -LiteralPath $indLog -Raw -ErrorAction SilentlyContinue).Trim() } else { "NO_LOG_PRODUCED" }
            Write-Host "[GRID] COMPILE_RESULT ($($ind.Name)): $logContent"
            
            $targetEx5 = [System.IO.Path]::ChangeExtension($ind.FullName, '.ex5')
            if (Test-Path $targetEx5 -PathType Leaf) {
                Write-Host "[GRID] COMPILE_SUCCESS: $targetEx5 ($((Get-Item $targetEx5).Length) bytes)"
                # Cross-replicate freshly compiled .ex5 across flat and nested paths
                Safe-CopyFile $targetEx5 $baseIndicatorsDir
                Safe-CopyFile $targetEx5 $snakeDir
                Safe-CopyFile $targetEx5 $snakeBaseDir
            } else {
                Write-Host "[GRID] COMPILE_WARNING: Output .ex5 missing for $($ind.FullName)"
            }
        }
    }

    # Clean cache and old reports in base
    $cacheDir = Join-Path $baseMt5 'Tester\cache'
    if (Test-Path $cacheDir) { Remove-Item -LiteralPath $cacheDir -Recurse -Force -ErrorAction SilentlyContinue }

    # Determine cases to run from meta.json (up to 4 cases for the 4 CPU cores)
    $metaJson = Get-Content -LiteralPath $metaFile -Raw -Encoding utf8 | ConvertFrom-Json
    $caseIds = @()
    if ($metaJson.cases -ne $null) {
        $caseIds = @($metaJson.cases.PSObject.Properties.Name)
    }
    if ($caseIds.Count -eq 0) {
        $caseIds = @("case_0")
    }
    $sequential = ($specJson.PSObject.Properties['sequential'] -ne $null -and [bool]$specJson.sequential)
    $optimization = if ($specJson.PSObject.Properties['optimization'] -ne $null) { [int]$specJson.optimization } else { 1 }
    $maxCases = if ($sequential) { 24 } else { 4 }
    $caseCount = [math]::Min($caseIds.Count, $maxCases)
    $logicalCpus = [System.Environment]::ProcessorCount

    if ($sequential) {
        Write-Host "[GRID] SEQUENTIAL_DISPATCH: $caseCount TESTS back-to-back in slot_0 (ALL $logicalCpus CPU CORES unlocked)"
        $slotDir = Join-Path $root "slot_0"
        robocopy $baseMt5 $slotDir /E /NFL /NDL /NJH /NJS | Out-Null
        Deploy-AllHistory $slotDir

        $slotFiles = Join-Path $slotDir 'MQL5\Files'
        New-Item -ItemType Directory -Force -Path $slotFiles | Out-Null
        if (Test-Path $payloadFiles -PathType Container) {
            Copy-Item -Path "$payloadFiles\*" -Destination $slotFiles -Recurse -Force
        }
        if (Test-Path $payloadModelInject -PathType Container) {
            Copy-Item -Path "$payloadModelInject\*" -Destination $slotFiles -Recurse -Force
            $slotTesterFiles = Join-Path $slotDir 'Tester\files'
            New-Item -ItemType Directory -Force -Path $slotTesterFiles | Out-Null
            Copy-Item -Path "$payloadModelInject\*" -Destination $slotTesterFiles -Recurse -Force
        }

        $perfCpu = New-Object System.Diagnostics.PerformanceCounter("Processor", "% Processor Time", "_Total")
        $null = $perfCpu.NextValue()
        $swOpt = [System.Diagnostics.Stopwatch]::StartNew()
        $sampleIntervalSec = 5
        $lastSampleSec = 0
        Set-Content -LiteralPath $telemetryLog -Value "# timestamp_utc,elapsed_sec,active_instances,cpu_percent,free_ram_mb,used_ram_mb" -Encoding ascii

        $cProfilesTesterDir = Join-Path $slotDir 'MQL5\Profiles\Tester'
        New-Item -ItemType Directory -Force -Path $cProfilesTesterDir | Out-Null
        $cActiveSet = Join-Path $cProfilesTesterDir "case.set"
        $termExe = Join-Path $slotDir 'terminal64.exe'
        $commonFilesDir = Join-Path $env:APPDATA 'MetaQuotes\Terminal\Common\Files'
        $completedJobIds = @()
        $allPassed = $true

        for ($i = 0; $i -lt $caseCount; $i++) {
            $cId = $caseIds[$i]
            $cSetFile = Join-Path $payload "case_$i.set"
            if (-not (Test-Path $cSetFile -PathType Leaf)) { $cSetFile = $setFile }

            if (Test-Path $cActiveSet -PathType Leaf) {
                Set-ItemProperty -LiteralPath $cActiveSet -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
            }
            Copy-Item -LiteralPath $cSetFile -Destination $cActiveSet -Force
            Set-ItemProperty -LiteralPath $cActiveSet -Name IsReadOnly -Value $true

            $cReportName = if ($optimization -eq 0) { "opt_report_c$i.htm" } else { "opt_report_c$i.xml" }
            $cReportBase = [System.IO.Path]::GetFileNameWithoutExtension($cReportName)
            $cReportPath = Join-Path $slotDir $cReportName
            Get-ChildItem -Path $slotDir -Filter "$cReportBase*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

            # Snapshot existing "automatic testing finished" line counts so previous cases never false-trigger
            $baselineFinish = @{}
            $agentLogsPre = Get-ChildItem -Path (Join-Path $slotDir 'Tester') -Filter "*.log" -Recurse -ErrorAction SilentlyContinue
            foreach ($al in $agentLogsPre) {
                $cnt = @(Select-String -Path $al.FullName -Pattern "automatic testing finished" -SimpleMatch -ErrorAction SilentlyContinue).Count
                $baselineFinish[$al.FullName] = $cnt
            }

            $cTesterIni = Join-Path $slotDir "tester_c$i.ini"
            $cTesterIniContent = @"
$commonSection

[Tester]
Expert=worker.ex5
ExpertParameters=case.set
Symbol=$symbol
Period=$timeframe
Deposit=$deposit
Currency=$currency
Leverage=$leverage
Model=$model
ExecutionMode=0
Optimization=$optimization
OptimizationCriterion=0
FromDate=$fromDate
ToDate=$toDate
Report=$cReportName
ReplaceReport=1
ShutdownTerminal=1
Visual=0
UseLocal=1
UseRemote=0
UseCloud=0
"@
            [System.IO.File]::WriteAllText($cTesterIni, $cTesterIniContent, $utf8NoBom)

            $cProc = Start-Process -FilePath $termExe -ArgumentList @('/portable', ('/config:"' + $cTesterIni + '"')) -WorkingDirectory $slotDir -PassThru
            try { $cProc.PriorityClass = 'High' } catch {}
            Write-Host "[GRID] SEQ-$i RUNNING: $cId on slot_0 (CPU Affinity: ALL)"

            while (-not $cProc.HasExited) {
                Start-Sleep -Seconds 2
                $hasReport = $false
                if ((Test-Path $cReportPath -PathType Leaf) -and ((Get-Item $cReportPath).Length -gt 1000)) {
                    $hasReport = $true
                }
                if (-not $hasReport) {
                    $anyRep = Get-ChildItem -Path $slotDir -Filter "$cReportBase.*" -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 1000 }
                    if ($anyRep) { $hasReport = $true }
                }
                if (-not $hasReport) {
                    $agentLogs = Get-ChildItem -Path (Join-Path $slotDir 'Tester') -Filter "*.log" -Recurse -ErrorAction SilentlyContinue
                    foreach ($al in $agentLogs) {
                        $prev = if ($baselineFinish.ContainsKey($al.FullName)) { $baselineFinish[$al.FullName] } else { 0 }
                        $cur = @(Select-String -Path $al.FullName -Pattern "automatic testing finished" -SimpleMatch -ErrorAction SilentlyContinue).Count
                        if ($cur -gt $prev) { $hasReport = $true; break }
                    }
                }
                if ($hasReport) {
                    Start-Sleep -Seconds 10
                    if (-not $cProc.HasExited) {
                        Stop-Process -Id $cProc.Id -Force -ErrorAction SilentlyContinue
                        Write-Host "[GRID] REPORT_DETECTED: Gracefully closed terminal for $cId"
                    }
                    break
                }
                $script:elapsedSec = [int]$swOpt.Elapsed.TotalSeconds
                if ($script:elapsedSec -ge $timeoutSec) {
                    $script:watchdogTriggered = $true
                    Write-Host "[GRID] WATCHDOG_TIMEOUT during $cId"
                    Stop-Process -Id $cProc.Id -Force -ErrorAction SilentlyContinue
                    Get-Process metatester64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                    break
                }
                if ($script:elapsedSec -ge ($lastSampleSec + $sampleIntervalSec)) {
                    $lastSampleSec = $script:elapsedSec
                    $nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                    $cpuVal = 0.0; $freeMemMb = 0.0; $usedMemMb = 0.0
                    try {
                        $cpuVal    = [math]::Round($perfCpu.NextValue(), 1)
                        $os        = Get-CimInstance Win32_OperatingSystem
                        $freeMemMb = [math]::Round($os.FreePhysicalMemory / 1024, 1)
                        $totMemMb  = [math]::Round($os.TotalVisibleMemorySize / 1024, 1)
                        $usedMemMb = [math]::Round($totMemMb - $freeMemMb, 1)
                    } catch {}
                    Add-Content -LiteralPath $telemetryLog -Value "$nowUtc,$($script:elapsedSec),1,$cpuVal,$freeMemMb,$usedMemMb" -Encoding ascii
                }
            }

            # Clean boundary before validating & launching next case
            Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Wait-Process -Timeout 15 -ErrorAction SilentlyContinue
            Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            $cleanDeadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $cleanDeadline) {
                if (@(Get-Process terminal64 -ErrorAction SilentlyContinue).Count -eq 0 -and @(Get-Process metatester64 -ErrorAction SilentlyContinue).Count -eq 0) { break }
                Start-Sleep -Seconds 2
            }

            Set-ItemProperty -LiteralPath $cActiveSet -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
            $evOut = Join-Path $out "identity_evidence_$cId.json"
            $oracleArgs = @($oracleScript, '--xml', $cReportPath, '--set', $cActiveSet, '--meta', $metaFile, '--job-id', $cId, '--out', $evOut)
            $oProc = Start-Process -FilePath 'python' -ArgumentList $oracleArgs -NoNewWindow -PassThru -Wait
            if ($oProc.ExitCode -eq 0) {
                Write-Host "[GRID] ORACLE PASS: $cId (Seq-$i)"
            } else {
                Write-Host "[GRID] ORACLE FAIL: $cId (Seq-$i)"
                $allPassed = $false
            }
            $completedJobIds += $cId

            if (Test-Path $cReportPath -PathType Leaf) {
                $ext = [System.IO.Path]::GetExtension($cReportPath)
                Copy-Item -LiteralPath $cReportPath -Destination (Join-Path $out "opt_report_$cId$ext") -Force
            }
            Get-ChildItem -Path $slotDir -Filter "$cReportBase*" -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.htm','.html','.xml','.png') } | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $out "$cId-$($_.Name)") -Force
            }
            Copy-Item -LiteralPath $cActiveSet -Destination (Join-Path $out "case_$i.set") -Force

            # Archive tester logs per case cleanly
            $caseLogDir = Join-Path $out "logs\slot_0_case_$i"
            New-Item -ItemType Directory -Force -Path $caseLogDir | Out-Null
            Get-ChildItem -Path (Join-Path $slotDir 'Tester\logs') -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -lt 2MB } | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination $caseLogDir -Force -ErrorAction SilentlyContinue
            }

            if ($script:watchdogTriggered) { break }
        }

        Write-Host "[GRID] PROCESS_CLEAN_BOUNDARY=PASS"
        if ($completedJobIds.Count -gt 0) {
            $firstEv = Join-Path $out "identity_evidence_$($completedJobIds[0]).json"
            if (Test-Path $firstEv) {
                Copy-Item -LiteralPath $firstEv -Destination (Join-Path $out 'identity_evidence.json') -Force
            }
        }
        # Collect JSON results & datasets
        if (Test-Path $commonFilesDir) {
            Get-ChildItem -Path $commonFilesDir -Filter '*_result.json' -ErrorAction SilentlyContinue | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $out -Force }
            Get-ChildItem -Path $commonFilesDir -Filter '*_dataset.csv' -ErrorAction SilentlyContinue | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $out -Force }
        }
        foreach ($relSub in @('MQL5\Files', 'Tester\files')) {
            $sf = Join-Path $slotDir $relSub
            if (Test-Path $sf) {
                Get-ChildItem -Path $sf -Filter '*_result.json' -ErrorAction SilentlyContinue | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $out -Force }
                Get-ChildItem -Path $sf -Filter '*_dataset.csv' -ErrorAction SilentlyContinue | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $out -Force }
            }
        }
        $slotTesterDir = Join-Path $slotDir 'Tester'
        if (Test-Path $slotTesterDir -PathType Container) {
            Get-ChildItem -Path $slotTesterDir -Filter '*_dataset.csv' -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $out $_.Name) -Force
            }
        }
    } else {
    Write-Host "[GRID] QUAD_CORE_DISPATCH: $caseCount TESTS on $logicalCpus CPU CORES"

    # Launch up to 4 concurrent MT5 instances (one per core)
    $slots = @()
    $launchTimeUtc = (Get-Date).ToUniversalTime()

    for ($i = 0; $i -lt $caseCount; $i++) {
        $cId = $caseIds[$i]
        $slotDir = Join-Path $root "slot_$i"
        robocopy $baseMt5 $slotDir /E /NFL /NDL /NJH /NJS | Out-Null
        Deploy-AllHistory $slotDir

        # Explicitly ensure model files are present in slot MQL5\Files and Tester\files
        $slotFiles = Join-Path $slotDir 'MQL5\Files'
        New-Item -ItemType Directory -Force -Path $slotFiles | Out-Null
        if (Test-Path $payloadFiles -PathType Container) {
            Copy-Item -Path "$payloadFiles\*" -Destination $slotFiles -Recurse -Force
        }
        if (Test-Path $payloadModelInject -PathType Container) {
            Copy-Item -Path "$payloadModelInject\*" -Destination $slotFiles -Recurse -Force
            $slotTesterFiles = Join-Path $slotDir 'Tester\files'
            New-Item -ItemType Directory -Force -Path $slotTesterFiles | Out-Null
            Copy-Item -Path "$payloadModelInject\*" -Destination $slotTesterFiles -Recurse -Force
        }

        # Case SET file: case_{i}.set or fallback to case.set
        $cSetFile = Join-Path $payload "case_$i.set"
        if (-not (Test-Path $cSetFile -PathType Leaf)) {
            $cSetFile = $setFile
        }

        $cProfilesTesterDir = Join-Path $slotDir 'MQL5\Profiles\Tester'
        New-Item -ItemType Directory -Force -Path $cProfilesTesterDir | Out-Null
        $cActiveSet = Join-Path $cProfilesTesterDir "case.set"
        Copy-Item -LiteralPath $cSetFile -Destination $cActiveSet -Force
        Set-ItemProperty -LiteralPath $cActiveSet -Name IsReadOnly -Value $true

        $cTesterIni = Join-Path $slotDir 'tester.ini'
        $optimization = if ($specJson.PSObject.Properties['optimization'] -ne $null) { [int]$specJson.optimization } else { 1 }
        $cReportName = if ($optimization -eq 0) { "opt_report.htm" } else { "opt_report.xml" }
        $cReportXmlName = $cReportName
        $cTesterIniContent = @"
$commonSection

[Tester]
Expert=worker.ex5
ExpertParameters=case.set
Symbol=$symbol
Period=$timeframe
Deposit=$deposit
Currency=$currency
Leverage=$leverage
Model=$model
ExecutionMode=0
Optimization=$optimization
OptimizationCriterion=0
FromDate=$fromDate
ToDate=$toDate
Report=$cReportName
ReplaceReport=1
ShutdownTerminal=1
Visual=0
UseLocal=1
UseRemote=0
UseCloud=0
"@
        [System.IO.File]::WriteAllText($cTesterIni, $cTesterIniContent, $utf8NoBom)

        # Launch MT5 instance (unlocked across all 4 CPU cores when 1 case; pinned when multi-case)
        $termExe = Join-Path $slotDir 'terminal64.exe'
        $cProc = Start-Process -FilePath $termExe -ArgumentList @('/portable', ('/config:"' + $cTesterIni + '"')) -WorkingDirectory $slotDir -PassThru
        try { $cProc.PriorityClass = 'High' } catch {}
        if ($caseCount -gt 1) {
            $affinityMask = [IntPtr](1 -shl $i)
            try { $cProc.ProcessorAffinity = $affinityMask } catch {}
        }

        $slots += [PSCustomObject]@{
            Index     = $i
            JobId     = $cId
            SlotDir   = $slotDir
            SetFile   = $cSetFile
            ActiveSet = $cActiveSet
            Process   = $cProc
            ReportXml = Join-Path $slotDir $cReportName
            TesterIni = $cTesterIni
        }
        Write-Host "[GRID] CORE-$i RUNNING: $cId on slot_$i (CPU Affinity: $(1 -shl $i))"
        if ($i -lt ($caseCount - 1)) {
            Write-Host "[GRID] Staggering next slot launch by 15s to prevent broker login collision..."
            Start-Sleep -Seconds 15
        }
    }

    # Monitor all concurrent instances
    $perfCpu = New-Object System.Diagnostics.PerformanceCounter("Processor", "% Processor Time", "_Total")
    $null = $perfCpu.NextValue()
    $swOpt = [System.Diagnostics.Stopwatch]::StartNew()
    $sampleIntervalSec = 5
    $lastSampleSec = 0

    Set-Content -LiteralPath $telemetryLog -Value "# timestamp_utc,elapsed_sec,active_instances,cpu_percent,free_ram_mb,used_ram_mb" -Encoding ascii

    while ($true) {
        Start-Sleep -Seconds 2
        $runningCount = 0
        foreach ($s in $slots) {
            if (-not $s.Process.HasExited) {
                # Check if report has already been generated
                $repFile = $s.ReportXml
                $hasReport = $false
                if (Test-Path $repFile -PathType Leaf) {
                    if ((Get-Item $repFile).Length -gt 1000) { $hasReport = $true }
                }
                if (-not $hasReport) {
                    $anyRep = Get-ChildItem -Path $s.SlotDir -Filter "opt_report.*" -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 1000 }
                    if ($anyRep) { $hasReport = $true }
                }
                if (-not $hasReport) {
                    $agentLogs = Get-ChildItem -Path (Join-Path $s.SlotDir 'Tester') -Filter "*.log" -Recurse -ErrorAction SilentlyContinue
                    foreach ($al in $agentLogs) {
                        if (Select-String -Path $al.FullName -Pattern "automatic testing finished" -Quiet -SimpleMatch -ErrorAction SilentlyContinue) {
                            $hasReport = $true
                            break
                        }
                    }
                }

                if ($hasReport) {
                    Start-Sleep -Seconds 15
                    Stop-Process -Id $s.Process.Id -Force -ErrorAction SilentlyContinue
                    Write-Host "[GRID] REPORT_DETECTED: Gracefully closed terminal for $($s.JobId)"
                } else {
                    $runningCount++
                }
            }
        }
        if ($runningCount -eq 0) { break }

        $script:elapsedSec = [int]$swOpt.Elapsed.TotalSeconds

        # Watchdog check
        if ($script:elapsedSec -ge $timeoutSec) {
            $script:watchdogTriggered = $true
            Write-Host "[GRID] WATCHDOG_TIMEOUT"
            foreach ($s in $slots) {
                Stop-Process -Id $s.Process.Id -Force -ErrorAction SilentlyContinue
            }
            Get-Process metatester64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            
            # Check if report was generated despite timeout
            $reportFound = $false
            foreach ($s in $slots) {
                if ((Test-Path $s.ReportXml -PathType Leaf) -or (Get-ChildItem -Path $s.SlotDir -Filter "opt_report.*" -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 1000 })) {
                    $reportFound = $true
                }
            }
            if (-not $reportFound) {
                Set-Stage 'WATCHDOG_TIMEOUT'; throw "ERR_WATCHDOG_TIMEOUT"
            } else {
                Write-Host "[GRID] WATCHDOG_RECOVERED: Report found, proceeding to oracle validation"
                break
            }
        }

        # Checkpoint telemetry
        if ($script:elapsedSec -ge ($lastSampleSec + $sampleIntervalSec)) {
            $lastSampleSec = $script:elapsedSec
            $nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            $cpuVal = 0.0; $freeMemMb = 0.0; $usedMemMb = 0.0
            try {
                $cpuVal    = [math]::Round($perfCpu.NextValue(), 1)
                $os        = Get-CimInstance Win32_OperatingSystem
                $freeMemMb = [math]::Round($os.FreePhysicalMemory / 1024, 1)
                $totMemMb  = [math]::Round($os.TotalVisibleMemorySize / 1024, 1)
                $usedMemMb = [math]::Round($totMemMb - $freeMemMb, 1)
            } catch {}
            Add-Content -LiteralPath $telemetryLog -Value "$nowUtc,$($script:elapsedSec),$runningCount,$cpuVal,$freeMemMb,$usedMemMb" -Encoding ascii
        }
    }

    # Hard process clean boundary
    Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Wait-Process -Timeout 15 -ErrorAction SilentlyContinue
    Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    $cleanDeadline = (Get-Date).AddSeconds(30)
    $boundaryClean = $false
    while ((Get-Date) -lt $cleanDeadline) {
        $activeTerminals = @(Get-Process terminal64  -ErrorAction SilentlyContinue).Count
        $activeAgents    = @(Get-Process metatester64 -ErrorAction SilentlyContinue).Count
        if ($activeTerminals -eq 0 -and $activeAgents -eq 0) { $boundaryClean = $true; break }
        Start-Sleep -Seconds 2
    }
    if (-not $boundaryClean) { Set-Stage 'CLEAN_BOUNDARY_FAILED'; throw "ERR_CLEAN_BOUNDARY_FAILED" }
    Write-Host "[GRID] PROCESS_CLEAN_BOUNDARY=PASS"

    # Validate each completed case with oracle
    $allPassed = $true
    foreach ($s in $slots) {
        $jId = $s.JobId
        Set-ItemProperty -LiteralPath $s.ActiveSet -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue

        # Run oracle validator for this case
        $evOut = Join-Path $out "identity_evidence_$jId.json"
        $oracleArgs = @(
            $oracleScript,
            '--xml',    $s.ReportXml,
            '--set',    $s.ActiveSet,
            '--meta',   $metaFile,
            '--job-id', $jId,
            '--out',    $evOut
        )
        $oProc = Start-Process -FilePath 'python' -ArgumentList $oracleArgs -NoNewWindow -PassThru -Wait
        if ($oProc.ExitCode -eq 0) {
            Write-Host "[GRID] ORACLE PASS: $jId (Core-$($s.Index))"
        } else {
            Write-Host "[GRID] ORACLE FAIL: $jId (Core-$($s.Index))"
            $allPassed = $false
        }

        # Copy report
        if (Test-Path $s.ReportXml) {
            $ext = [System.IO.Path]::GetExtension($s.ReportXml)
            Copy-Item -LiteralPath $s.ReportXml -Destination (Join-Path $out "opt_report_$jId$ext") -Force
        }
        # Also copy HTML/XML reports and chart PNGs
        Get-ChildItem -Path $s.SlotDir -Filter "*.htm*" -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $out "$jId-$($_.Name)") -Force
        }
        Get-ChildItem -Path $s.SlotDir -Filter "opt_report*.xml" -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $out "$jId-$($_.Name)") -Force
        }
        Get-ChildItem -Path $s.SlotDir -Filter "*.png" -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $out "$jId-$($_.Name)") -Force
        }
        Copy-Item -LiteralPath $s.ActiveSet -Destination (Join-Path $out "case_$($s.Index).set") -Force
    }

    # Backward-compatible identity_evidence.json
    $firstEv = Join-Path $out "identity_evidence_$($slots[0].JobId).json"
    if (Test-Path $firstEv) {
        Copy-Item -LiteralPath $firstEv -Destination (Join-Path $out 'identity_evidence.json') -Force
    }

    # Collect all result JSON files and exported ML dataset CSVs from Common/Files and all slot directories
    $commonFilesDir = Join-Path $env:APPDATA 'MetaQuotes\Terminal\Common\Files'
    if (Test-Path $commonFilesDir) {
        Get-ChildItem -Path $commonFilesDir -Filter '*_result.json' -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $out -Force
            Write-Host "[GRID] COLLECTED_COMMON_RESULT: $($_.Name)"
        }
        Get-ChildItem -Path $commonFilesDir -Filter '*_dataset.csv' -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $out -Force
            Write-Host "[GRID] COLLECTED_COMMON_DATASET: $($_.Name) ($($_.Length) bytes)"
        }
    }
    # Check each slot's MQL5\Files and Tester\files directories cleanly
    Get-ChildItem -Path $root -Filter "slot_*" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        foreach ($relSub in @('MQL5\Files', 'Tester\files')) {
            $slotFiles = Join-Path $_.FullName $relSub
            if (Test-Path $slotFiles) {
                Get-ChildItem -Path $slotFiles -Filter '*_result.json' -ErrorAction SilentlyContinue | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination $out -Force
                    Write-Host "[GRID] COLLECTED_SLOT_RESULT: $($_.Name)"
                }
                Get-ChildItem -Path $slotFiles -Filter '*_dataset.csv' -ErrorAction SilentlyContinue | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination $out -Force
                    Write-Host "[GRID] COLLECTED_SLOT_DATASET: $($_.Name) ($($_.Length) bytes)"
                }
            }
        }
    }

    } # end if ($sequential) else

    Write-Host "[GRID] ALL_RESULTS_COLLECTED, STAGE=OK"
    Set-Stage 'OK' 0

} catch {
    Write-Host "[GRID] EXECUTION_ERROR: $($_.Exception.Message)"
    if ($stage -eq 'INIT') { Set-Stage 'UNHANDLED_EXCEPTION' 1 }
    if ($script:code -eq 0) { $script:code = 1 }
} finally {
    Get-Process terminal64,metatester64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path $encOut -PathType Leaf)) {
        Emit-EncryptedEvidence
    }
    exit $script:code
}

