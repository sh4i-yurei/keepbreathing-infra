$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceRoot = Split-Path -Parent $here
$startupScript = Join-Path $sourceRoot 'startup.ps1'
$stopScript = Join-Path $sourceRoot 'stop.ps1'

function Get-LogText {
    param([Parameter(Mandatory = $true)][string] $LogRoot)
    (@(Get-ChildItem -LiteralPath $LogRoot -Filter '*.log' | ForEach-Object {
                Get-Content -LiteralPath $_.FullName -Raw
            })) -join "`n"
}

function Get-PendingFiles {
    param([Parameter(Mandatory = $true)][string] $Directory)
    @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction SilentlyContinue)
}

function Read-PendingRecord {
    param([Parameter(Mandatory = $true)][string] $Path)
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

function Write-PendingRecordFile {
    param(
        [Parameter(Mandatory = $true)][string] $Directory,
        [Parameter(Mandatory = $true)][string] $Name,
        [Parameter(Mandatory = $true)][string] $StoppedAt,
        [Parameter(Mandatory = $true)][object[]] $Vms
    )
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $record = @{ StoppedAt = $StoppedAt; Vms = [object[]] $Vms }
    $json = ConvertTo-Json -InputObject $record -Depth 5
    [IO.File]::WriteAllText((Join-Path $Directory $Name), $json)
}

function New-PushHarness {
    param([object[]] $Responses = @(200))
    $harness = @{
        Pushes = New-Object System.Collections.ArrayList
        Delays = New-Object System.Collections.ArrayList
        Calls  = 0
    }
    $harness.PushAction = {
        param($Uri, $Headers, $Body)
        $index = $harness.Calls
        $harness.Calls++
        [void] $harness.Pushes.Add(@{ Uri = $Uri; Headers = $Headers; Body = $Body })
        $response = $Responses[[Math]::Min($index, $Responses.Count - 1)]
        if ($response -is [string]) { throw $response }
        $response
    }.GetNewClosure()
    $harness.DelayAction = {
        param($Seconds)
        [void] $harness.Delays.Add($Seconds)
    }.GetNewClosure()
    $harness
}

function New-StartStub {
    param([hashtable] $StatesBefore = @{})
    $vmNames = @('AlmaServ', 'VaultServ', 'hub', 'EngineServ')
    {
        $vmNames | ForEach-Object {
            $before = if ($StatesBefore.ContainsKey($_)) { $StatesBefore[$_] } else { 'poweroff' }
            [pscustomobject]@{ VmName = $_; Action = 'Started'; Attempts = 1; StateBefore = $before }
        }
    }.GetNewClosure()
}

function Invoke-StartupWithPush {
    param(
        [Parameter(Mandatory = $true)][string] $Root,
        [Parameter(Mandatory = $true)][scriptblock] $StartAction,
        [Parameter(Mandatory = $true)][hashtable] $Harness,
        [string] $Token = 'tk_fixture',
        [switch] $NoTokenFile
    )
    $tokenPath = Join-Path $Root 'ntfy-token'
    if (-not $NoTokenFile) { [IO.File]::WriteAllText($tokenPath, $Token) }
    $config = @{
        NtfyBaseUrl              = 'https://ntfy.example.test'
        PushRetryIntervalSeconds = 15
        PushTimeoutSeconds       = 900
    }
    & $startupScript -StartAction $StartAction -LogDirectory (Join-Path $Root 'logs') `
        -PendingDirectory (Join-Path $Root 'pending') -NtfyTokenPath $tokenPath `
        -PushAction $Harness.PushAction -DelayAction $Harness.DelayAction -Config $config
}

Describe 'VM autostart entry scripts' {
    BeforeEach {
        $script:caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:logRoot = Join-Path $script:caseRoot 'logs'
        New-Item -ItemType Directory -Path $script:caseRoot | Out-Null
    }

    It 'logs the actual result and attempt count for every managed VM' {
        $startAction = {
            @(
                [pscustomobject]@{ VmName = 'first'; Action = 'Started'; Attempts = 2 }
                [pscustomobject]@{ VmName = 'second'; Action = 'AlreadyRunning'; Attempts = 0 }
                [pscustomobject]@{ VmName = 'third'; Action = 'Paused'; Attempts = 0 }
            )
        }

        & $startupScript -StartAction $startAction -LogDirectory $script:logRoot | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "VM 'first' start result: Started after 2 attempt"
        $log | Should Match "VM 'second' start result: AlreadyRunning after 0 attempt"
        $log | Should Match "VM 'third' start result: Paused after 0 attempt"
        $log | Should Match 'Processed 3 managed VMs'
    }

    It 'logs an action failure before returning the error' {
        $caught = $false
        try {
            & $startupScript -StartAction { throw 'fake start failure' } -LogDirectory $script:logRoot
        }
        catch { $caught = $true }

        $caught | Should Be $true
        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match 'Failed: fake start failure'
    }

    It 'logs a malformed configuration file as a runtime load failure' {
        $runtimeRoot = Join-Path $script:caseRoot 'runtime'
        New-Item -ItemType Directory -Path $runtimeRoot | Out-Null
        foreach ($fileName in @('startup.ps1', 'EntryPoint.Common.ps1', 'VmAutostart.psm1')) {
            Copy-Item -LiteralPath (Join-Path $sourceRoot $fileName) -Destination $runtimeRoot
        }
        Set-Content -LiteralPath (Join-Path $runtimeRoot 'config.psd1') -Value '@{ broken = '
        $runtimeStartup = Join-Path $runtimeRoot 'startup.ps1'
        $caught = $false

        try { & $runtimeStartup -LogDirectory $script:logRoot }
        catch { $caught = $true }

        $caught | Should Be $true
        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match '\[startup\] Failed:'
    }

    It 'logs every stop result and calls out a save fallback' {
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'first'; Action = 'PoweredOff'; ElapsedSeconds = 12.3 }
                [pscustomobject]@{ VmName = 'second'; Action = 'SavedState'; ElapsedSeconds = 120 }
            )
        }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "VM 'first' stop result: PoweredOff after 12.3 seconds"
        $log | Should Match "Warning: VM 'second' stop result: SavedState after 120 seconds"
        $log | Should Match 'Stop completed for 2 managed VMs'
    }

    It 'logs a stop failure before returning the error' {
        $caught = $false
        try { & $stopScript -StopAction { throw 'fake stop failure' } -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') }
        catch { $caught = $true }

        $caught | Should Be $true
        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match 'Failed: fake stop failure'
    }

    It 'logs every module result before failing a stop with a failed VM' {
        $caught = $false
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'first'; Action = 'PoweredOff'; ElapsedSeconds = 10; Error = $null }
                [pscustomobject]@{ VmName = 'second'; Action = 'SaveFailed'; ElapsedSeconds = 12; Error = 'fake save failure' }
            )
        }

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') }
        catch { $caught = $true }

        $caught | Should Be $true
        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "VM 'first' stop result: PoweredOff"
        $log | Should Match "Failure: VM 'second' stop result: SaveFailed"
        $log | Should Match 'Detail: fake save failure'
        $log | Should Match 'Failed: Stop failed for: second'
    }

    It 'E1: prefixes a failed save with Failure and fails the stop' {
        $caught = $false
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'AlmaServ'; Action = 'PoweredOff'; ElapsedSeconds = 5.3; Error = $null }
                [pscustomobject]@{ VmName = 'EngineServ'; Action = 'SaveFailed'; ElapsedSeconds = 119.8; Error = "VBoxManage controlvm EngineServ savestate failed for 'EngineServ' with exit code 1: VBoxManage.exe: error: Code E_FAIL (0x80004005) (extended info not available); State after savestate: running." }
                [pscustomobject]@{ VmName = 'hub'; Action = 'PoweredOff'; ElapsedSeconds = 11.7; Error = $null }
            )
        }

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') }
        catch { $caught = $true }

        $caught | Should Be $true
        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "Failure: VM 'EngineServ' stop result: SaveFailed after 119.8 seconds"
        $log | Should Match "\[stop\] VM 'hub' stop result: PoweredOff after 11.7 seconds"
        $log | Should Match 'Stop completed for 3 managed VMs\.'
        $log | Should Match 'Failed: Stop failed for: EngineServ\.'
    }

    It 'E2: prefixes a timed-out save with Failure and fails the stop' {
        $caught = $false
        $thrown = $null
        $stopAction = { @([pscustomobject]@{ VmName = 'hub'; Action = 'SaveTimedOut'; ElapsedSeconds = 600.2; Error = $null }) }

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') }
        catch { $caught = $true; $thrown = $_.Exception.Message }

        $caught | Should Be $true
        $thrown | Should BeExactly 'Stop failed for: hub.'
        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "Failure: VM 'hub' stop result: SaveTimedOut after 600.2 seconds"
    }

    It 'E3: names every failed or timed-out save, and only those' {
        $caught = $false
        $thrown = $null
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'AlmaServ'; Action = 'SaveFailed'; ElapsedSeconds = 10; Error = 'x' }
                [pscustomobject]@{ VmName = 'hub'; Action = 'PoweredOff'; ElapsedSeconds = 10; Error = $null }
                [pscustomobject]@{ VmName = 'VaultServ'; Action = 'SaveTimedOut'; ElapsedSeconds = 10; Error = 'y' }
            )
        }

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') }
        catch { $caught = $true; $thrown = $_.Exception.Message }

        $caught | Should Be $true
        $thrown | Should BeExactly 'Stop failed for: AlmaServ, VaultServ.'
    }

    It 'E4: gives a saved VM that carries an error a Warning prefix and does not fail the stop' {
        $stopAction = { @([pscustomobject]@{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 120; Error = 'State after savestate: saved.' }) }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "Warning: VM 'hub' stop result: SavedState"
        $log | Should Not Match 'Failure: '
    }

    It 'E5: gives a powered-off VM that carries an error a Warning prefix and does not fail the stop' {
        $stopAction = { @([pscustomobject]@{ VmName = 'hub'; Action = 'PoweredOff'; ElapsedSeconds = 12; Error = 'State after savestate: poweroff.' }) }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory (Join-Path $script:caseRoot 'pending') | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "Warning: VM 'hub' stop result: PoweredOff"
        $log | Should Not Match 'Failure: '
    }

    It 'S1: writes one record holding only the VM that did not stop cleanly' {
        $pending = Join-Path $script:caseRoot 'pending'
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'AlmaServ'; Action = 'PoweredOff'; ElapsedSeconds = 5.3 }
                [pscustomobject]@{ VmName = 'EngineServ'; Action = 'SavedState'; ElapsedSeconds = 41.2 }
                [pscustomobject]@{ VmName = 'hub'; Action = 'AlreadyPoweredOff'; ElapsedSeconds = 0.4 }
            )
        }
        $started = [DateTime]::UtcNow

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory $pending | Out-Null
        $ended = [DateTime]::UtcNow

        $files = @(Get-PendingFiles -Directory $pending)
        $files.Count | Should Be 1
        $files[0].Name | Should Match '^stop-\d{8}T\d{9}Z\.json$'
        @($files | Where-Object { $_.Extension -eq '.tmp' }).Count | Should Be 0
        $record = Read-PendingRecord -Path $files[0].FullName
        $stoppedAt = [DateTime]::Parse([string] $record.StoppedAt,
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        $stoppedAt.Kind | Should Be 'Utc'
        ($stoppedAt -ge $started) | Should Be $true
        ($stoppedAt -le $ended) | Should Be $true
        @($record.Vms).Count | Should Be 1
        $record.Vms[0].VmName | Should BeExactly 'EngineServ'
        $record.Vms[0].Action | Should BeExactly 'SavedState'
        $record.Vms[0].ElapsedSeconds | Should Be 41.2
        ($record.Vms[0].PSObject.Properties.Name -contains 'Error') | Should Be $true
        $record.Vms[0].Error | Should BeNullOrEmpty
    }

    It 'S2: writes nothing when every VM stopped cleanly' {
        $pending = Join-Path $script:caseRoot 'pending'
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'AlmaServ'; Action = 'PoweredOff'; ElapsedSeconds = 5.3 }
                [pscustomobject]@{ VmName = 'hub'; Action = 'AlreadyPoweredOff'; ElapsedSeconds = 0.4 }
            )
        }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory $pending | Out-Null

        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
    }

    It 'S3: records a failed and a timed-out save, and still fails the stop' {
        $pending = Join-Path $script:caseRoot 'pending'
        $failure = "VBoxManage controlvm EngineServ savestate failed for 'EngineServ' with exit code 1: VBoxManage.exe: error: Code E_FAIL (0x80004005) (extended info not available); State after savestate: running."
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'EngineServ'; Action = 'SaveFailed'; ElapsedSeconds = 119.8; Error = $failure }
                [pscustomobject]@{ VmName = 'hub'; Action = 'SaveTimedOut'; ElapsedSeconds = 600.2; Error = $null }
            )
        }.GetNewClosure()
        $caught = $false
        $thrown = $null

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory $pending }
        catch { $caught = $true; $thrown = $_.Exception.Message }

        $caught | Should Be $true
        $thrown | Should BeExactly 'Stop failed for: EngineServ, hub.'
        $files = @(Get-PendingFiles -Directory $pending)
        $files.Count | Should Be 1
        $record = Read-PendingRecord -Path $files[0].FullName
        @($record.Vms).Count | Should Be 2
        $record.Vms[0].VmName | Should BeExactly 'EngineServ'
        $record.Vms[0].Action | Should BeExactly 'SaveFailed'
        $record.Vms[0].ElapsedSeconds | Should Be 119.8
        $record.Vms[0].Error | Should BeExactly $failure
        $record.Vms[1].VmName | Should BeExactly 'hub'
        $record.Vms[1].Action | Should BeExactly 'SaveTimedOut'
        $record.Vms[1].ElapsedSeconds | Should Be 600.2
        $record.Vms[1].Error | Should BeNullOrEmpty
    }

    It 'S4: treats an already aborted and an already saved VM as unclean' {
        $pending = Join-Path $script:caseRoot 'pending'
        $stopAction = {
            @(
                [pscustomobject]@{ VmName = 'AlmaServ'; Action = 'AlreadyAborted'; ElapsedSeconds = 0.2 }
                [pscustomobject]@{ VmName = 'VaultServ'; Action = 'AlreadySaved'; ElapsedSeconds = 0.1 }
            )
        }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot -PendingDirectory $pending | Out-Null

        $files = @(Get-PendingFiles -Directory $pending)
        $files.Count | Should Be 1
        $record = Read-PendingRecord -Path $files[0].FullName
        @($record.Vms).Count | Should Be 2
        $record.Vms[0].VmName | Should BeExactly 'AlmaServ'
        $record.Vms[0].Action | Should BeExactly 'AlreadyAborted'
        $record.Vms[1].VmName | Should BeExactly 'VaultServ'
        $record.Vms[1].Action | Should BeExactly 'AlreadySaved'
    }

    It 'S5: logs a record that could not be written and leaves the stop outcome as it was' {
        $blocker = Join-Path $script:caseRoot 'blocker'
        Set-Content -LiteralPath $blocker -Value 'a file, not a folder'
        $pending = Join-Path $blocker 'pending'
        $savedLogs = Join-Path $script:caseRoot 'saved-logs'
        $failedLogs = Join-Path $script:caseRoot 'failed-logs'
        $savedStop = { @([pscustomobject]@{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 120 }) }
        $failedStop = { @([pscustomobject]@{ VmName = 'hub'; Action = 'SaveFailed'; ElapsedSeconds = 120; Error = 'x' }) }
        $savedCaught = $false
        $failedCaught = $false
        $failedMessage = $null

        try { & $stopScript -StopAction $savedStop -LogDirectory $savedLogs -PendingDirectory $pending | Out-Null }
        catch { $savedCaught = $true }
        try { & $stopScript -StopAction $failedStop -LogDirectory $failedLogs -PendingDirectory $pending | Out-Null }
        catch { $failedCaught = $true; $failedMessage = $_.Exception.Message }

        $savedCaught | Should Be $false
        (Get-LogText -LogRoot $savedLogs) | Should Match '\[stop\] Warning: Could not write the stop record: '
        $failedCaught | Should Be $true
        $failedMessage | Should BeExactly 'Stop failed for: hub.'
        (Get-LogText -LogRoot $failedLogs) | Should Match '\[stop\] Warning: Could not write the stop record: '
    }

    It 'P1: sends one low-priority push to tickets for a VM that was only left saved' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'EngineServ'; Action = 'SavedState'; ElapsedSeconds = 41.2; Error = $null })
        $harness = New-PushHarness -Responses @(200)
        $start = New-StartStub -StatesBefore @{ EngineServ = 'saved'; hub = 'poweroff' }

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction $start -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 1
        $push = $harness.Pushes[0]
        $push.Uri | Should BeExactly 'https://ntfy.example.test/tickets'
        $push.Headers.Authorization | Should BeExactly 'Bearer tk_fixture'
        $push.Headers.Priority | Should BeExactly 'low'
        $push.Headers.Title | Should BeExactly 'Workstation VMs left saved'
        $push.Body | Should BeExactly 'EngineServ: SavedState after 41.2 seconds when Windows stopped at 2026-12-09T08:41:02.0000000Z.'
        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
        $log = Get-LogText -LogRoot (Join-Path $script:caseRoot 'logs')
        $log | Should Match 'Sent the stop push to tickets for 1 line\(s\)\.'
        $log | Should Not Match 'tk_fixture'
        $log | Should Match "VM 'hub' start result: Started after 1 attempt"
        $log | Should Match 'Processed 4 managed VMs'
    }

    It 'P2: sends a failed save to pages at high priority, in record order, with its detail' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'EngineServ'; Action = 'SaveFailed'; ElapsedSeconds = 119.8; Error = 'E' }
            @{ VmName = 'VaultServ'; Action = 'SavedState'; ElapsedSeconds = 38.0; Error = $null })
        $harness = New-PushHarness -Responses @(200)

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 1
        $push = $harness.Pushes[0]
        $push.Uri | Should BeExactly 'https://ntfy.example.test/pages'
        $push.Headers.Priority | Should BeExactly 'high'
        $push.Headers.Title | Should BeExactly 'Workstation VM stop failed'
        $lines = @($push.Body -split "\r?\n")
        $lines.Count | Should Be 2
        $lines[0] | Should BeExactly 'EngineServ: SaveFailed after 119.8 seconds when Windows stopped at 2026-12-09T08:41:02.0000000Z. Detail: E'
        $lines[1] | Should BeExactly 'VaultServ: SavedState after 38 seconds when Windows stopped at 2026-12-09T08:41:02.0000000Z.'
    }

    It 'P3: pages for a VM found aborted when no stop ran' {
        $pending = Join-Path $script:caseRoot 'pending'
        $harness = New-PushHarness -Responses @(200)
        $start = New-StartStub -StatesBefore @{ AlmaServ = 'aborted'; hub = 'poweroff' }

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction $start -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 1
        $harness.Pushes[0].Uri | Should BeExactly 'https://ntfy.example.test/pages'
        $harness.Pushes[0].Headers.Priority | Should BeExactly 'high'
        $harness.Pushes[0].Headers.Title | Should BeExactly 'Workstation VM stop failed'
        $harness.Pushes[0].Body | Should BeExactly 'AlmaServ: found aborted at startup; the last stop did not save or power it off.'
    }

    It 'P4: names a VM once when the record and the startup state both say aborted' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'AlmaServ'; Action = 'AlreadyAborted'; ElapsedSeconds = 0.2; Error = $null })
        $harness = New-PushHarness -Responses @(200)
        $start = New-StartStub -StatesBefore @{ AlmaServ = 'aborted' }

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction $start -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 1
        ([regex]::Matches($harness.Pushes[0].Body, 'AlmaServ')).Count | Should Be 1
        $harness.Pushes[0].Body | Should Match '^AlmaServ: AlreadyAborted after 0\.2 seconds when Windows stopped at '
    }

    It 'P5: sends one push for two records, oldest stop first, and deletes both files' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-b.json' -StoppedAt '2026-12-09T08:00:00.0000000Z' -Vms @(
            @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
        Write-PendingRecordFile -Directory $pending -Name 'stop-a.json' -StoppedAt '2026-12-09T09:00:00.0000000Z' -Vms @(
            @{ VmName = 'EngineServ'; Action = 'SaveTimedOut'; ElapsedSeconds = 600.2; Error = $null })
        $harness = New-PushHarness -Responses @(200)

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 1
        $harness.Pushes[0].Uri | Should BeExactly 'https://ntfy.example.test/pages'
        $harness.Pushes[0].Headers.Priority | Should BeExactly 'high'
        $lines = @($harness.Pushes[0].Body -split "\r?\n")
        $lines.Count | Should Be 2
        $lines[0] | Should Match '^hub: SavedState after 10 seconds'
        $lines[1] | Should Match '^EngineServ: SaveTimedOut after 600\.2 seconds'
        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
    }

    It 'P6: sends nothing, reads no token and logs no warning when there is nothing to report' {
        $harness = New-PushHarness -Responses @(200)

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness -NoTokenFile | Out-Null

        $harness.Pushes.Count | Should Be 0
        $harness.Delays.Count | Should Be 0
        (Get-LogText -LogRoot (Join-Path $script:caseRoot 'logs')) | Should Not Match 'Warning:'
    }

    It 'P7: retries a push that could not connect until it is accepted' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
        $unreachable = 'Unable to connect to the remote server'
        $harness = New-PushHarness -Responses @($unreachable, $unreachable, $unreachable, $unreachable, 200)

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 5
        $harness.Delays.Count | Should Be 4
        @($harness.Delays | Where-Object { $_ -ne 15 }).Count | Should Be 0
        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
    }

    It 'P8: gives up after 61 tries and 60 waits, keeps the record and does not fail startup' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
        $harness = New-PushHarness -Responses @('Unable to connect to the remote server')

        $result = @(Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness)

        $harness.Pushes.Count | Should Be 61
        $harness.Delays.Count | Should Be 60
        @($harness.Delays | Where-Object { $_ -ne 15 }).Count | Should Be 0
        @(Get-PendingFiles -Directory $pending).Count | Should Be 1
        $log = Get-LogText -LogRoot (Join-Path $script:caseRoot 'logs')
        $log | Should Match '\[startup\] Warning: Could not send the stop push after 61 attempt\(s\): .*Unable to connect.* Records kept for the next boot\.'
        $result.Count | Should Be 4
    }

    It 'P9: stops at once on 401 and on 403 and keeps the record' {
        foreach ($status in @(401, 403)) {
            $root = Join-Path $script:caseRoot "status-$status"
            $pending = Join-Path $root 'pending'
            New-Item -ItemType Directory -Path $root | Out-Null
            Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
                @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
            $harness = New-PushHarness -Responses @($status)

            Invoke-StartupWithPush -Root $root -StartAction (New-StartStub) -Harness $harness | Out-Null

            $harness.Pushes.Count | Should Be 1
            $harness.Delays.Count | Should Be 0
            @(Get-PendingFiles -Directory $pending).Count | Should Be 1
            (Get-LogText -LogRoot (Join-Path $root 'logs')) | Should Match "\[startup\] Warning: .*$status"
        }
    }

    It 'P10: retries a 502 and accepts the next 200' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
        $harness = New-PushHarness -Responses @(502, 502, 200)

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 3
        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
    }

    It 'P11: sends nothing and keeps the record when the token file is missing or blank' {
        $cases = @(
            @{ Name = 'missing'; Content = $null }
            @{ Name = 'blank'; Content = "  `r`n" }
        )
        foreach ($case in $cases) {
            $root = Join-Path $script:caseRoot $case.Name
            $pending = Join-Path $root 'pending'
            New-Item -ItemType Directory -Path $root | Out-Null
            Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
                @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
            $harness = New-PushHarness -Responses @(200)
            $tokenPath = Join-Path $root 'ntfy-token'
            if ($null -ne $case.Content) { [IO.File]::WriteAllText($tokenPath, $case.Content) }
            $config = @{ NtfyBaseUrl = 'https://ntfy.example.test'; PushRetryIntervalSeconds = 15; PushTimeoutSeconds = 900 }

            & $startupScript -StartAction (New-StartStub) -LogDirectory (Join-Path $root 'logs') `
                -PendingDirectory $pending -NtfyTokenPath $tokenPath -PushAction $harness.PushAction `
                -DelayAction $harness.DelayAction -Config $config | Out-Null

            $harness.Pushes.Count | Should Be 0
            @(Get-PendingFiles -Directory $pending).Count | Should Be 1
            $expected = 'Warning: No ntfy token at ' + [regex]::Escape($tokenPath) + '\. Records kept for the next boot\.'
            (Get-LogText -LogRoot (Join-Path $root 'logs')) | Should Match $expected
        }
    }

    It 'P12: keeps a VM found aborted for the next boot when the push is rejected' {
        $pending = Join-Path $script:caseRoot 'pending'
        $rejected = New-PushHarness -Responses @(401)
        $aborted = New-StartStub -StatesBefore @{ AlmaServ = 'aborted' }

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction $aborted -Harness $rejected | Out-Null

        $files = @(Get-PendingFiles -Directory $pending)
        $files.Count | Should Be 1
        $record = Read-PendingRecord -Path $files[0].FullName
        @($record.Vms).Count | Should Be 1
        $record.Vms[0].VmName | Should BeExactly 'AlmaServ'
        $record.Vms[0].Action | Should BeExactly 'AbortedAtStartup'

        $accepted = New-PushHarness -Responses @(200)
        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $accepted | Out-Null

        $accepted.Pushes.Count | Should Be 1
        $accepted.Pushes[0].Uri | Should BeExactly 'https://ntfy.example.test/pages'
        $accepted.Pushes[0].Body | Should BeExactly 'AlmaServ: found aborted at startup; the last stop did not save or power it off.'
        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
    }

    It 'P13: still sends the push when the start fails, then fails as before' {
        $pending = Join-Path $script:caseRoot 'pending'
        Write-PendingRecordFile -Directory $pending -Name 'stop-1.json' -StoppedAt '2026-12-09T08:41:02.0000000Z' -Vms @(
            @{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 10; Error = $null })
        $harness = New-PushHarness -Responses @(200)
        $caught = $false
        $thrown = $null

        try { Invoke-StartupWithPush -Root $script:caseRoot -StartAction { throw 'fake start failure' } -Harness $harness | Out-Null }
        catch { $caught = $true; $thrown = $_.Exception.Message }

        $caught | Should Be $true
        $thrown | Should BeExactly 'fake start failure'
        $harness.Pushes.Count | Should Be 1
        $harness.Pushes[0].Uri | Should BeExactly 'https://ntfy.example.test/tickets'
        @(Get-PendingFiles -Directory $pending).Count | Should Be 0
        (Get-LogText -LogRoot (Join-Path $script:caseRoot 'logs')) | Should Match '\[startup\] Failed: fake start failure'
    }

    It 'P14: reports an unreadable record, deletes it once sent, and leaves a half-written tmp file alone' {
        $pending = Join-Path $script:caseRoot 'pending'
        New-Item -ItemType Directory -Path $pending | Out-Null
        [IO.File]::WriteAllText((Join-Path $pending 'stop-bad.json'), '{not json')
        [IO.File]::WriteAllText((Join-Path $pending 'stop-half.json.tmp'), '{"StoppedAt"')
        $harness = New-PushHarness -Responses @(200)

        Invoke-StartupWithPush -Root $script:caseRoot -StartAction (New-StartStub) -Harness $harness | Out-Null

        $harness.Pushes.Count | Should Be 1
        $harness.Pushes[0].Uri | Should BeExactly 'https://ntfy.example.test/pages'
        $harness.Pushes[0].Body | Should Match '^Unreadable stop record stop-bad\.json: '
        Test-Path -LiteralPath (Join-Path $pending 'stop-bad.json') | Should Be $false
        Test-Path -LiteralPath (Join-Path $pending 'stop-half.json.tmp') | Should Be $true
    }

    It 'P15: logs a record that could not be written at startup and leaves the start outcome as it was' {
        [IO.File]::WriteAllText((Join-Path $script:caseRoot 'pending'), 'a file, not a folder')
        $rejected = New-PushHarness -Responses @(401)
        $aborted = New-StartStub -StatesBefore @{ AlmaServ = 'aborted' }
        $caught = $false
        $results = @()

        try { $results = @(Invoke-StartupWithPush -Root $script:caseRoot -StartAction $aborted -Harness $rejected) }
        catch { $caught = $true }

        $caught | Should Be $false
        $results.Count | Should Be 4
        $rejected.Pushes.Count | Should Be 1
        (Get-LogText -LogRoot $script:logRoot) | Should Match '\[startup\] Warning: The stop push step failed: '
    }

    It 'P16: writes the aborted record in the same format as the stop record' {
        $pending = Join-Path $script:caseRoot 'pending'
        $rejected = New-PushHarness -Responses @(401)
        $aborted = New-StartStub -StatesBefore @{ AlmaServ = 'aborted'; hub = 'aborted' }
        $started = [DateTime]::UtcNow

        $results = @(Invoke-StartupWithPush -Root $script:caseRoot -StartAction $aborted -Harness $rejected)
        $ended = [DateTime]::UtcNow

        $results.Count | Should Be 4
        $files = @(Get-PendingFiles -Directory $pending)
        $files.Count | Should Be 1
        $files[0].Name | Should Match '^stop-\d{8}T\d{9}Z\.json$'
        [IO.File]::ReadAllBytes($files[0].FullName)[0] | Should Be 0x7B
        $record = Read-PendingRecord -Path $files[0].FullName
        $stoppedAt = [DateTime]::Parse([string] $record.StoppedAt,
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        $stoppedAt.Kind | Should Be 'Utc'
        ($stoppedAt -ge $started) | Should Be $true
        ($stoppedAt -le $ended) | Should Be $true
        (@($record.Vms | ForEach-Object { $_.VmName }) -join ',') | Should BeExactly 'AlmaServ,hub'
        foreach ($vm in $record.Vms) {
            (@($vm.PSObject.Properties.Name | Sort-Object) -join ',') | Should BeExactly 'Action,ElapsedSeconds,Error,VmName'
            $vm.Action | Should BeExactly 'AbortedAtStartup'
            ($vm.ElapsedSeconds -is [int]) | Should Be $true
            $vm.ElapsedSeconds | Should Be 0
            ($null -eq $vm.Error) | Should Be $true
        }
    }

    It 'R1: the shared writer names the file and fills the record from what it is given' {
        . (Join-Path $sourceRoot 'EntryPoint.Common.ps1')
        $pending = Join-Path $script:caseRoot 'new\pending'
        $stoppedAt = [DateTime]::new(2026, 12, 10, 22, 22, 1, 234, [DateTimeKind]::Utc)
        $errorText = 'caf' + [char] 0x00E9 + ' ' + [char] 0x2192 + ' E_FAIL'
        $vms = @([pscustomobject]@{ VmName = 'hub'; Action = 'SaveFailed'; ElapsedSeconds = 41.2; Error = $errorText; Extra = 'x' })

        $output = Write-VmAutostartStopRecord -PendingDirectory $pending -StoppedAt $stoppedAt -Vms $vms

        ($null -eq $output) | Should Be $true
        $files = @(Get-PendingFiles -Directory $pending)
        $files.Count | Should Be 1
        $files[0].Name | Should BeExactly 'stop-20261210T222201234Z.json'
        [IO.File]::ReadAllBytes($files[0].FullName)[0] | Should Be 0x7B
        $text = [IO.File]::ReadAllText($files[0].FullName)
        $text | Should Match '"StoppedAt":\s*"2026-12-10T22:22:01\.2340000Z"'
        $text | Should Match '"Vms":\s*\['
        $record = $text | ConvertFrom-Json
        @($record.Vms).Count | Should Be 1
        (@($record.Vms[0].PSObject.Properties.Name | Sort-Object) -join ',') | Should BeExactly 'Action,ElapsedSeconds,Error,VmName'
        $record.Vms[0].VmName | Should BeExactly 'hub'
        $record.Vms[0].Action | Should BeExactly 'SaveFailed'
        $record.Vms[0].ElapsedSeconds | Should Be 41.2
        $record.Vms[0].Error | Should BeExactly $errorText
    }

    It 'R2: the shared writer throws and leaves no record when its temporary file cannot be written' {
        . (Join-Path $sourceRoot 'EntryPoint.Common.ps1')
        $pending = Join-Path $script:caseRoot 'pending'
        New-Item -ItemType Directory -Path (Join-Path $pending 'stop-20261210T222201234Z.json.tmp') -Force | Out-Null
        $stoppedAt = [DateTime]::new(2026, 12, 10, 22, 22, 1, 234, [DateTimeKind]::Utc)
        $vms = @([pscustomobject]@{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 1; Error = $null })
        $thrown = $null

        try { Write-VmAutostartStopRecord -PendingDirectory $pending -StoppedAt $stoppedAt -Vms $vms }
        catch { $thrown = $_.Exception }

        ($null -ne $thrown) | Should Be $true
        ($thrown -is [Management.Automation.CommandNotFoundException]) | Should Be $false
        @(Get-ChildItem -LiteralPath $pending -File -Force).Count | Should Be 0
    }

    It 'R3: the shared writer names the file the same way under a Buddhist calendar' {
        . (Join-Path $sourceRoot 'EntryPoint.Common.ps1')
        $pending = Join-Path $script:caseRoot 'pending'
        $stoppedAt = [DateTime]::new(2026, 12, 10, 22, 22, 1, 234, [DateTimeKind]::Utc)
        $vms = @([pscustomobject]@{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 1; Error = $null })
        $thread = [Threading.Thread]::CurrentThread
        $before = $thread.CurrentCulture

        try {
            $thread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('th-TH')
            Write-VmAutostartStopRecord -PendingDirectory $pending -StoppedAt $stoppedAt -Vms $vms
        }
        finally { $thread.CurrentCulture = $before }

        @(Get-PendingFiles -Directory $pending)[0].Name | Should BeExactly 'stop-20261210T222201234Z.json'
    }

    It 'R4: the shared writer throws when the finished record cannot be renamed into place' {
        . (Join-Path $sourceRoot 'EntryPoint.Common.ps1')
        $pending = Join-Path $script:caseRoot 'pending'
        New-Item -ItemType Directory -Path $pending -Force | Out-Null
        $stoppedAt = [DateTime]::new(2026, 12, 10, 22, 22, 1, 234, [DateTimeKind]::Utc)
        $vms = @([pscustomobject]@{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 1; Error = $null })
        $thrown = $null
        $held = [IO.File]::Open((Join-Path $pending 'stop-20261210T222201234Z.json'), 'Create', 'Write', 'None')

        try { Write-VmAutostartStopRecord -PendingDirectory $pending -StoppedAt $stoppedAt -Vms $vms }
        catch { $thrown = $_.Exception }
        finally { $held.Dispose() }

        ($null -ne $thrown) | Should Be $true
        ($thrown -is [Management.Automation.CommandNotFoundException]) | Should Be $false
    }
}
