$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceRoot = Split-Path -Parent $here
$startupScript = Join-Path $sourceRoot 'startup.ps1'
$stopScript = Join-Path $sourceRoot 'stop.ps1'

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

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "VM 'first' stop result: PoweredOff after 12.3 seconds"
        $log | Should Match "Warning: VM 'second' stop result: SavedState after 120 seconds"
        $log | Should Match 'Stop completed for 2 managed VMs'
    }

    It 'logs a stop failure before returning the error' {
        $caught = $false
        try { & $stopScript -StopAction { throw 'fake stop failure' } -LogDirectory $script:logRoot }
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

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot }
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

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot }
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

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot }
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

        try { & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot }
        catch { $caught = $true; $thrown = $_.Exception.Message }

        $caught | Should Be $true
        $thrown | Should BeExactly 'Stop failed for: AlmaServ, VaultServ.'
    }

    It 'E4: gives a saved VM that carries an error a Warning prefix and does not fail the stop' {
        $stopAction = { @([pscustomobject]@{ VmName = 'hub'; Action = 'SavedState'; ElapsedSeconds = 120; Error = 'State after savestate: saved.' }) }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "Warning: VM 'hub' stop result: SavedState"
        $log | Should Not Match 'Failure: '
    }

    It 'E5: gives a powered-off VM that carries an error a Warning prefix and does not fail the stop' {
        $stopAction = { @([pscustomobject]@{ VmName = 'hub'; Action = 'PoweredOff'; ElapsedSeconds = 12; Error = 'State after savestate: poweroff.' }) }

        & $stopScript -StopAction $stopAction -LogDirectory $script:logRoot | Out-Null

        $log = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:logRoot -Filter '*.log').FullName -Raw
        $log | Should Match "Warning: VM 'hub' stop result: PoweredOff"
        $log | Should Not Match 'Failure: '
    }
}
