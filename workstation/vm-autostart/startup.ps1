[CmdletBinding()]
param(
    [scriptblock] $StartAction,

    [string] $LogDirectory,

    [string] $PendingDirectory,

    [string] $NtfyTokenPath,

    [scriptblock] $PushAction,

    [scriptblock] $DelayAction,

    [hashtable] $Config
)

. (Join-Path $PSScriptRoot 'EntryPoint.Common.ps1')
if (-not $LogDirectory) { $LogDirectory = Join-Path $PSScriptRoot 'logs' }
if (-not $PendingDirectory) { $PendingDirectory = Join-Path $PSScriptRoot 'pending-pushes' }
if (-not $NtfyTokenPath) { $NtfyTokenPath = Join-Path $PSScriptRoot 'ntfy-token' }
if (-not $PushAction) {
    $PushAction = {
        param($Uri, $Headers, $Body)
        try {
            [int] (Invoke-WebRequest -UseBasicParsing -Method Post -Uri $Uri -Headers $Headers `
                    -Body ([Text.Encoding]::UTF8.GetBytes($Body)) -TimeoutSec 15).StatusCode
        }
        catch {
            $response = $_.Exception.Response
            if ($null -ne $response) { [int] $response.StatusCode } else { throw }
        }
    }
}
if (-not $DelayAction) { $DelayAction = { param($Seconds) Start-Sleep -Seconds $Seconds } }

$invariant = [Globalization.CultureInfo]::InvariantCulture
$utf8NoBom = New-Object Text.UTF8Encoding($false)

function Write-StartupLog {
    param([string] $Message)
    Write-VmAutostartLog -LogDirectory $LogDirectory -EntryPoint 'startup' -Message $Message
}

# Reads the stop records and the VMs found aborted, and returns the lines of the push.
function Get-PushLines {
    param([object[]] $StartResults)

    $unreadable = [long]::MaxValue
    $records = New-Object System.Collections.Generic.List[object]
    $files = @()
    if (Test-Path -LiteralPath $PendingDirectory -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $PendingDirectory -File -Force |
                Where-Object { $_.Extension -eq '.json' })
    }
    foreach ($file in $files) {
        try {
            $parsed = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
            $stoppedAt = if ($parsed.StoppedAt -is [DateTime]) {
                ([DateTime] $parsed.StoppedAt).ToUniversalTime()
            }
            else {
                [DateTime]::Parse([string] $parsed.StoppedAt, $invariant,
                    [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            }
            if ($null -eq $parsed.Vms) { throw 'The record has no Vms.' }
            $records.Add([pscustomobject]@{
                    File       = $file
                    Key        = $stoppedAt.Ticks
                    StoppedAt  = $stoppedAt.ToString('o', $invariant)
                    Vms        = @($parsed.Vms)
                    ParseError = $null
                })
        }
        catch {
            $records.Add([pscustomobject]@{
                    File       = $file
                    Key        = $unreadable
                    StoppedAt  = $null
                    Vms        = @()
                    ParseError = $_.Exception.Message
                })
        }
    }

    $lines = New-Object System.Collections.Generic.List[object]
    $namedAborted = @{}
    foreach ($record in @($records | Sort-Object -Property Key, @{ Expression = { $_.File.Name } })) {
        if ($null -ne $record.ParseError) {
            $lines.Add([pscustomobject]@{
                    Text  = "Unreadable stop record $($record.File.Name): $($record.ParseError)"
                    Saved = $false
                })
            continue
        }
        foreach ($vm in $record.Vms) {
            if ($vm.Action -eq 'AbortedAtStartup') {
                $namedAborted[[string] $vm.VmName] = $true
                $lines.Add([pscustomobject]@{
                        Text  = "$($vm.VmName): found aborted at startup; the last stop did not save or power it off."
                        Saved = $false
                    })
                continue
            }
            if ($vm.Action -eq 'AlreadyAborted') { $namedAborted[[string] $vm.VmName] = $true }
            $elapsed = if ($vm.ElapsedSeconds -is [IConvertible]) {
                [Convert]::ToString($vm.ElapsedSeconds, $invariant)
            }
            else { [string] $vm.ElapsedSeconds }
            $text = "$($vm.VmName): $($vm.Action) after $elapsed seconds when Windows stopped at $($record.StoppedAt)."
            if ($vm.Error) { $text += " Detail: $($vm.Error)" }
            $lines.Add([pscustomobject]@{
                    Text  = $text
                    Saved = ($vm.Action -in @('SavedState', 'AlreadySaved'))
                })
        }
    }

    $abortedAtStartup = New-Object System.Collections.Generic.List[string]
    foreach ($startResult in $StartResults) {
        if ($null -eq $startResult -or -not $startResult.PSObject.Properties['StateBefore']) { continue }
        $vmName = [string] $startResult.VmName
        if ($startResult.StateBefore -eq 'aborted' -and -not $namedAborted.ContainsKey($vmName)) {
            $namedAborted[$vmName] = $true
            $abortedAtStartup.Add($vmName)
            $lines.Add([pscustomobject]@{
                    Text  = "${vmName}: found aborted at startup; the last stop did not save or power it off."
                    Saved = $false
                })
        }
    }

    [pscustomobject]@{
        Lines            = @($lines)
        Files            = @($records | ForEach-Object { $_.File })
        AbortedAtStartup = @($abortedAtStartup)
    }
}

function Write-AbortedRecord {
    param([string[]] $VmNames)

    $now = [DateTime]::UtcNow
    $record = @{
        StoppedAt = $now.ToString('o', $invariant)
        Vms       = [object[]] @($VmNames | ForEach-Object {
                @{ VmName = $_; Action = 'AbortedAtStartup'; ElapsedSeconds = 0; Error = $null }
            })
    }
    $json = ConvertTo-Json -InputObject $record -Depth 5
    New-Item -ItemType Directory -Path $PendingDirectory -Force -ErrorAction Stop | Out-Null
    $path = Join-Path $PendingDirectory ('stop-{0}Z.json' -f $now.ToString('yyyyMMddTHHmmssfff', $invariant))
    [IO.File]::WriteAllText("$path.tmp", $json, $utf8NoBom)
    Move-Item -LiteralPath "$path.tmp" -Destination $path -Force -ErrorAction Stop
}

# Sends one push about the pending stop records and the VMs found aborted. It never throws.
function Send-StopPush {
    param([object[]] $StartResults)

    $token = $null
    try {
        $gathered = Get-PushLines -StartResults $StartResults
        if ($gathered.Lines.Count -eq 0) { return }

        $accepted = $false
        $lastDescription = $null
        $attempts = 0
        $token = if (Test-Path -LiteralPath $NtfyTokenPath -PathType Leaf) {
            ([IO.File]::ReadAllText($NtfyTokenPath)).Trim()
        }
        else { '' }
        if ($token.Length -eq 0) {
            Write-StartupLog ("Warning: No ntfy token at {0}. Records kept for the next boot." -f $NtfyTokenPath)
        }
        else {
            if ([string]::IsNullOrWhiteSpace([string] $Config.NtfyBaseUrl)) {
                throw 'The configuration has no NtfyBaseUrl.'
            }
            $allSaved = @($gathered.Lines | Where-Object { -not $_.Saved }).Count -eq 0
            $topic = if ($allSaved) { 'tickets' } else { 'pages' }
            $priority = if ($allSaved) { 'low' } else { 'high' }
            $title = if ($allSaved) { 'Workstation VMs left saved' } else { 'Workstation VM stop failed' }
            $uri = '{0}/{1}' -f ([string] $Config.NtfyBaseUrl).TrimEnd('/'), $topic
            $headers = @{ Authorization = "Bearer $token"; Title = $title; Priority = $priority }
            $body = (@($gathered.Lines | ForEach-Object { $_.Text })) -join "`n"
            $interval = if ($Config.PushRetryIntervalSeconds) { [double] $Config.PushRetryIntervalSeconds } else { 15 }
            $timeout = if ($Config.PushTimeoutSeconds) { [double] $Config.PushTimeoutSeconds } else { 900 }

            $scheduled = 0.0
            $stopwatch = [Diagnostics.Stopwatch]::StartNew()
            while ($true) {
                $attempts++
                $status = $null
                try {
                    $status = [int] (& $PushAction $uri $headers $body)
                    $lastDescription = "HTTP $status"
                }
                catch {
                    $lastDescription = $_.Exception.Message
                }
                if ($null -ne $status -and $status -ge 200 -and $status -le 299) { $accepted = $true; break }
                if ($status -eq 401 -or $status -eq 403) { break }
                $elapsed = [Math]::Max($scheduled, $stopwatch.Elapsed.TotalSeconds)
                if ($interval -le 0 -or ($elapsed + $interval) -gt $timeout) { break }
                & $DelayAction $interval
                $scheduled += $interval
            }

            if ($accepted) {
                foreach ($file in $gathered.Files) {
                    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
                }
                Write-StartupLog ("Sent the stop push to {0} for {1} line(s)." -f $topic, $gathered.Lines.Count)
            }
            else {
                Write-StartupLog ("Warning: Could not send the stop push after {0} attempt(s): {1}. Records kept for the next boot." -f
                    $attempts, ([string] $lastDescription).Replace($token, '<token>'))
            }
        }

        if (-not $accepted -and $gathered.AbortedAtStartup.Count -gt 0) {
            Write-AbortedRecord -VmNames $gathered.AbortedAtStartup
        }
    }
    catch {
        $message = [string] $_.Exception.Message
        if ($token) { $message = $message.Replace($token, '<token>') }
        try { Write-StartupLog ("Warning: The stop push step failed: {0}" -f $message) } catch { }
    }
}

$startError = $null
$result = @()
try {
    if (-not $Config) {
        $Config = Import-VmAutostartRuntime -SourceRoot $PSScriptRoot
    }
    if (-not $StartAction) {
        $runtimeConfig = $Config
        $StartAction = { Start-ManagedVms -Config $runtimeConfig }
    }
    Write-StartupLog 'Starting managed VMs.'
    $result = @(& $StartAction)
    foreach ($vmResult in $result) {
        Write-StartupLog (
            "VM '$($vmResult.VmName)' start result: $($vmResult.Action) after $($vmResult.Attempts) attempt(s)."
        )
    }
    Write-StartupLog ("Processed {0} managed VMs." -f $result.Count)
}
catch {
    $startError = $_
}

Send-StopPush -StartResults $result

if ($null -ne $startError) {
    Write-StartupLog ("Failed: {0}" -f $startError.Exception.Message)
    throw $startError
}
$result
