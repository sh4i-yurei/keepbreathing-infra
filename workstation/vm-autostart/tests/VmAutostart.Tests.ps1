$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourceRoot = Split-Path -Parent $here
$modulePath = Join-Path $sourceRoot 'VmAutostart.psm1'
$configPath = Join-Path $sourceRoot 'config.psd1'
$fakeVBoxManage = Join-Path $here 'FakeVBoxManage.ps1'

Import-Module $modulePath -Force

Describe 'VM autostart module' {
    BeforeEach {
        $script:config = Import-PowerShellDataFile -LiteralPath $configPath
        $script:fakeRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:fakeRoot | Out-Null
        $env:VM_AUTOSTART_FAKE_DIR = $script:fakeRoot
        $env:VM_AUTOSTART_SCENARIO = ''
    }

    AfterEach {
        Remove-Item Env:VM_AUTOSTART_FAKE_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:VM_AUTOSTART_SCENARIO -ErrorAction SilentlyContinue
        Remove-Item Env:VM_AUTOSTART_DELAY_LOG -ErrorAction SilentlyContinue
        Remove-Item Env:VM_AUTOSTART_PEERS -ErrorAction SilentlyContinue
        Remove-Item Env:VM_AUTOSTART_SAVE_FAIL -ErrorAction SilentlyContinue
        Remove-Item Env:VM_AUTOSTART_STATE_AFTER_SAVE -ErrorAction SilentlyContinue
    }

    It 'stops every configured running VM through the ACPI power button' {
        $result = Stop-ManagedVms -Config $script:config -VBoxManagePath $fakeVBoxManage -DelayAction {}

        @($result).Count | Should Be (@($script:config.ManagedVms).Count)
        foreach ($vmName in $script:config.ManagedVms) {
            $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot "$vmName.log"))
            @($log | Where-Object { $_ -eq "controlvm $vmName acpipowerbutton" }).Count | Should Be 1
            ($log -join "`n") | Should Not Match 'savestate'
            ($result | Where-Object VmName -eq $vmName).Action | Should Be 'PoweredOff'
        }
    }

    It 'leaves a powered-off VM alone during Stop and starts it during Start' {
        $env:VM_AUTOSTART_SCENARIO = 'state-poweroff'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')

        $stopResult = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}
        $startResult = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -like 'controlvm*' }).Count | Should Be 0
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 1
        $stopResult.Action | Should Be 'AlreadyPoweredOff'
        $startResult.Action | Should Be 'Started'
    }

    It 'leaves a saved VM alone during Stop and resumes it during Start' {
        $env:VM_AUTOSTART_SCENARIO = 'state-saved'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')

        $stopResult = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}
        $startResult = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -like 'controlvm*' }).Count | Should Be 0
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 1
        $stopResult.Action | Should Be 'AlreadySaved'
        $startResult.Action | Should Be 'Started'
    }

    It 'leaves an aborted VM alone during Stop and starts it during Start' {
        $env:VM_AUTOSTART_SCENARIO = 'state-aborted'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')

        $stopResult = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}
        $startResult = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -like 'controlvm*' }).Count | Should Be 0
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 1
        $stopResult.Action | Should Be 'AlreadyAborted'
        $startResult.Action | Should Be 'Started'
    }

    It 'resumes a paused VM before Stop and leaves it paused during Start' {
        $env:VM_AUTOSTART_SCENARIO = 'state-paused'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')

        $stopResult = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}
        Remove-Item -LiteralPath (Join-Path $script:fakeRoot 'hub.acpi')
        Remove-Item -LiteralPath (Join-Path $script:fakeRoot 'hub.resume')
        $startResult = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'controlvm hub resume' }).Count | Should Be 1
        @($log | Where-Object { $_ -eq 'controlvm hub acpipowerbutton' }).Count | Should Be 1
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 0
        $stopResult.Action | Should Be 'PoweredOff'
        $startResult.Action | Should Be 'Paused'
    }

    It 'skips a running VM during Start and logs that state in the result' {
        $env:VM_AUTOSTART_SCENARIO = 'state-running'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')

        $result = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 0
        $result.Action | Should Be 'AlreadyRunning'
        $result.Attempts | Should Be 0
    }

    It 'waits on an unusual state during Stop and then saves it' {
        $env:VM_AUTOSTART_SCENARIO = 'stop-unknown'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 10
        $delays = New-Object System.Collections.Generic.List[double]
        $delayAction = { param($Seconds) $delays.Add($Seconds) }.GetNewClosure()

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction

        (($delays | Measure-Object -Sum).Sum) | Should Be 10
        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'controlvm hub acpipowerbutton' }).Count | Should Be 0
        @($log | Where-Object { $_ -eq 'controlvm hub savestate' }).Count | Should Be 1
        $result.Action | Should Be 'SavedState'
    }

    It 'waits on an unusual state during Start and starts it once it becomes startable' {
        $env:VM_AUTOSTART_SCENARIO = 'start-unknown'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $delays = New-Object System.Collections.Generic.List[double]
        $delayAction = { param($Seconds) $delays.Add($Seconds) }.GetNewClosure()

        $result = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction

        (($delays | Measure-Object -Sum).Sum) | Should Be 10
        $result.Action | Should Be 'Started'
        $result.Attempts | Should Be 1
    }

    It 'saves a VM that is still running after the 120-second stop budget' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $delayLog = Join-Path $script:fakeRoot 'delays.log'
        $env:VM_AUTOSTART_DELAY_LOG = $delayLog
        $delayAction = { param($Seconds) Add-Content -LiteralPath $env:VM_AUTOSTART_DELAY_LOG -Value $Seconds }

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction

        ((Get-Content -LiteralPath $delayLog | Measure-Object -Sum).Sum) | Should Be 120
        $result.Action | Should Be 'SavedState'
        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'controlvm hub acpipowerbutton' }).Count | Should Be 1
        @($log | Where-Object { $_ -eq 'controlvm hub savestate' }).Count | Should Be 1
    }

    It 'retries an already-locked start every five seconds until it succeeds' {
        $env:VM_AUTOSTART_SCENARIO = 'start-locked'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $delays = New-Object System.Collections.Generic.List[double]
        $delayAction = { param($Seconds) $delays.Add($Seconds) }.GetNewClosure()

        $result = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction

        $hubLog = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($hubLog | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 3
        @($delays).Count | Should Be 2
        (($delays | Measure-Object -Sum).Sum) | Should Be 10
        $result.Attempts | Should Be 3
    }

    It 'retries an unready bridged adapter every five seconds until it starts' {
        $env:VM_AUTOSTART_SCENARIO = 'start-adapter-unready'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $delays = New-Object System.Collections.Generic.List[double]
        $delayAction = { param($Seconds) $delays.Add($Seconds) }.GetNewClosure()

        $result = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 3
        @($delays).Count | Should Be 2
        (($delays | Measure-Object -Sum).Sum) | Should Be 10
        $result.Action | Should Be 'Started'
        $result.Attempts | Should Be 3
    }

    It 'keeps retrying another VM after one permanent start failure' {
        $env:VM_AUTOSTART_SCENARIO = 'start-one-permanent'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub', 'VaultServ')
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} | Out-Null }
        catch { $message = $_.Exception.Message }

        $hubLog = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        $vaultLog = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'VaultServ.log'))
        @($hubLog | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 1
        @($vaultLog | Where-Object { $_ -eq 'startvm VaultServ --type headless' }).Count | Should Be 3
        (Test-Path -LiteralPath (Join-Path $script:fakeRoot 'VaultServ.started')) | Should Be $true
        $message | Should Match 'hub.*Fake permanent failure for ''hub'''
        $message | Should Not Match 'VaultServ'
    }

    It 'reports both permanent start failures' {
        $env:VM_AUTOSTART_SCENARIO = 'start-two-permanent'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub', 'AlmaServ')
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} | Out-Null }
        catch { $message = $_.Exception.Message }

        $message | Should Match 'hub.*Fake permanent failure for ''hub'''
        $message | Should Match 'AlmaServ.*Fake permanent failure for ''AlmaServ'''
    }

    It 'fails immediately after one permanent start failure' {
        $env:VM_AUTOSTART_SCENARIO = 'start-permanent'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $delays = New-Object System.Collections.Generic.List[double]
        $delayAction = { param($Seconds) $delays.Add($Seconds) }.GetNewClosure()
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction | Out-Null }
        catch { $message = $_.Exception.Message }

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 1
        @($delays).Count | Should Be 0
        $message | Should Match 'Fake permanent failure for ''hub'''
    }

    It 'reports the last adapter error at the start budget' {
        $env:VM_AUTOSTART_SCENARIO = 'start-adapter-stuck'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StartTimeoutSeconds = 10
        $delays = New-Object System.Collections.Generic.List[double]
        $delayAction = { param($Seconds) $delays.Add($Seconds) }.GetNewClosure()
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction $delayAction -ElapsedSecondsAction { 0 } | Out-Null }
        catch { $message = $_.Exception.Message }

        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 2
        @($delays).Count | Should Be 2
        (($delays | Measure-Object -Sum).Sum) | Should Be 10
        $message | Should Match 'VBoxManage could not start within 10 seconds: hub'
        $message | Should Match 'Nonexistent host networking interface'
    }

    It 'ships a five-minute start budget and a five-second retry interval' {
        $script:config.StartTimeoutSeconds | Should Be 300
        $script:config.RetryIntervalSeconds | Should Be 5
    }

    It 'continues starting another VM after one start call times out' {
        $env:VM_AUTOSTART_SCENARIO = 'hung-start'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub', 'AlmaServ')
        $single.StartCallTimeoutSeconds = 3
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} | Out-Null }
        catch { $message = $_.Exception.Message }

        $hubLog = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($hubLog | Where-Object { $_ -eq 'startvm hub --type headless' }).Count | Should Be 1
        (@(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.attempts.count') -ErrorAction SilentlyContinue) -join '') | Should Be '1'
        (Test-Path -LiteralPath (Join-Path $script:fakeRoot 'AlmaServ.started')) | Should Be $true
        $message | Should Match 'VBoxManage could not start: hub'
        $message | Should Match 'hub.*timed out'
    }

    It 'reports a permanent failure and an adapter that never becomes ready together' {
        $env:VM_AUTOSTART_SCENARIO = 'start-mixed'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub', 'VaultServ')
        $single.StartTimeoutSeconds = 10
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} -ElapsedSecondsAction { 0 } | Out-Null }
        catch { $message = $_.Exception.Message }

        $message | Should Match 'hub.*Fake permanent failure for ''hub'''
        $message | Should Match 'VaultServ.*Nonexistent host networking interface'
    }

    It 'lets the injected clock decide the start budget' {
        $env:VM_AUTOSTART_SCENARIO = 'state-poweroff'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StartTimeoutSeconds = 10
        $message = $null

        try { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} -ElapsedSecondsAction { 10 } | Out-Null }
        catch { $message = $_.Exception.Message }

        (Test-Path -LiteralPath (Join-Path $script:fakeRoot 'hub.log')) | Should Be $false
        $message | Should Match 'VBoxManage could not start within 10 seconds: hub'
    }

    It 'treats a timed-out status check as still running and falls through to save' {
        $env:VM_AUTOSTART_SCENARIO = 'hung-status'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $single.StopTimeoutSeconds = 0; $single.StatusCallTimeoutSeconds = 0.2

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should Be 'SavedState'
        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'controlvm hub acpipowerbutton' }).Count | Should Be 1
        @($log | Where-Object { $_ -eq 'controlvm hub savestate' }).Count | Should Be 1
    }

    It 'does not save a VM found powered off in the final status check' {
        $env:VM_AUTOSTART_SCENARIO = 'final-off'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should Be 'AlreadyPoweredOff'
        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($log | Where-Object { $_ -eq 'controlvm hub savestate' }).Count | Should Be 0
    }

    It 'uses the configured status, control, start and save call limits' {
        $script:config.StatusCallTimeoutSeconds | Should Be 30
        $script:config.ControlCallTimeoutSeconds | Should Be 30
        $script:config.StartCallTimeoutSeconds | Should Be 30
        $script:config.SaveStateCallTimeoutSeconds | Should Be 600
    }

    It 'enforces the control-call limit' {
        $env:VM_AUTOSTART_SCENARIO = 'hung-control'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $single.StopTimeoutSeconds = 0; $single.ControlCallTimeoutSeconds = 0.2

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should Be 'SavedState'
        $result.Error | Should Match 'timed out.*acpipowerbutton|acpipowerbutton.*timed out'
    }

    It 'M2: reports a save that outlives its limit as SaveTimedOut and reads the state afterwards' {
        $env:VM_AUTOSTART_SCENARIO = 'hung-save'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $single.StopTimeoutSeconds = 0; $single.SaveStateCallTimeoutSeconds = 0.2

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SaveTimedOut'
        $result.Error | Should Match '^VBoxManage controlvm hub savestate timed out for ''hub'' after [0-9.]+ seconds\.; State after savestate: teleporting\.$'
    }

    It 'continues other VMs through shutdown and saves the VM whose ACPI request failed' {
        $env:VM_AUTOSTART_SCENARIO = 'one-control-failure'
        $single = $script:config.Clone(); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        ($result | Where-Object VmName -eq 'hub').Action | Should Be 'SavedState'
        ($result | Where-Object VmName -eq 'hub').Error | Should Match 'Fake ACPI failure'
        @($result | Where-Object Action -eq 'PoweredOff').Count | Should Be (@($single.ManagedVms | Where-Object { $_ -ne 'hub' }).Count)
        foreach ($vmName in $single.ManagedVms) {
            $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot "$vmName.log"))
            @($log | Where-Object { $_ -eq "controlvm $vmName acpipowerbutton" }).Count | Should Be 1
        }
        $hubLog = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        @($hubLog | Where-Object { $_ -eq 'controlvm hub savestate' }).Count | Should Be 1
    }

    It 'records a repeated status error only once for a VM' {
        $env:VM_AUTOSTART_SCENARIO = 'repeated-status-error'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 10

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should Be 'SavedState'
        ([regex]::Matches($result.Error, "Fake repeated status failure for 'hub'\.")).Count | Should Be 1
    }

    It 'enforces the start-call limit' {
        $env:VM_AUTOSTART_SCENARIO = 'hung-start'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StartCallTimeoutSeconds = 0.2

        { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} } | Should Throw
    }

    It 'keeps a slow state check and start call inside the overall start budget' {
        $env:VM_AUTOSTART_SCENARIO = 'slow-status-start'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $single.StartTimeoutSeconds = 1.5; $single.StartCallTimeoutSeconds = 30
        $stopwatch = [Diagnostics.Stopwatch]::StartNew()

        { Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {} } | Should Throw
        $stopwatch.Stop()

        $stopwatch.Elapsed.TotalSeconds | Should BeLessThan 2.2
    }

    It 'dispatches stop and start commands concurrently' {
        $env:VM_AUTOSTART_PEERS = @($script:config.ManagedVms).Count
        $env:VM_AUTOSTART_SCENARIO = 'parallel-stop'
        Stop-ManagedVms -Config $script:config -VBoxManagePath $fakeVBoxManage -DelayAction {} | Out-Null
        $env:VM_AUTOSTART_SCENARIO = 'parallel-start'
        Start-ManagedVms -Config $script:config -VBoxManagePath $fakeVBoxManage -DelayAction {} | Out-Null

        @(Get-ChildItem -LiteralPath $script:fakeRoot -Filter 'stop-*.ready').Count | Should Be (@($script:config.ManagedVms).Count)
        @(Get-ChildItem -LiteralPath $script:fakeRoot -Filter 'start-*.ready').Count | Should Be (@($script:config.ManagedVms).Count)
    }

    It 'drains large VBoxManage output without deadlocking' {
        $env:VM_AUTOSTART_SCENARIO = 'large-output'

        $result = Stop-ManagedVms -Config $script:config -VBoxManagePath $fakeVBoxManage -DelayAction {}

        @($result).Count | Should Be (@($script:config.ManagedVms).Count)
        @($result | Where-Object Action -eq 'AlreadyPoweredOff').Count | Should Be (@($script:config.ManagedVms).Count)
    }

    It 'M1: reports a failed save as SaveFailed, with the state read once afterwards' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=running'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SaveFailed'
        $result.Error | Should BeExactly "VBoxManage controlvm hub savestate failed for 'hub' with exit code 1: VBoxManage.exe: error: Code E_FAIL (0x80004005) (extended info not available); State after savestate: running."
        $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot 'hub.log'))
        $saveIndex = [array]::IndexOf($log, 'controlvm hub savestate')
        $saveIndex | Should BeGreaterThan -1
        @($log[($saveIndex + 1)..($log.Count - 1)] | Where-Object { $_ -eq 'showvminfo hub --machinereadable' }).Count | Should Be 1
    }

    It 'M3: counts a failed save as SavedState when the VM is saved after all' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=saved'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SavedState'
        $result.Error | Should Match '; State after savestate: saved\.$'
    }

    It 'M4: counts a failed save as PoweredOff when the VM is powered off after all' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=poweroff'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'PoweredOff'
        $result.Error | Should Match '; State after savestate: poweroff\.$'
    }

    It 'M5: keeps SaveFailed when the VM is aborted after the save' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=aborted'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SaveFailed'
        $result.Error | Should Match '; State after savestate: aborted\.$'
    }

    It 'M6: counts a timed-out save as SavedState when the VM is saved after all' {
        $env:VM_AUTOSTART_SCENARIO = 'hung-save'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=saved'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')
        $single.StopTimeoutSeconds = 0; $single.SaveStateCallTimeoutSeconds = 3

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SavedState'
        $result.Error | Should Match '^VBoxManage controlvm hub savestate timed out for ''hub'' after [0-9.]+ seconds\.'
    }

    It 'M7: keeps SaveFailed and records the read error when the state read fails' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=error'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SaveFailed'
        $result.Error | Should Match '^VBoxManage controlvm hub savestate failed for .*; VBoxManage showvminfo hub --machinereadable failed for ''hub'' with exit code 1: [\s\S]*LockMachine\(a->session, LockType_Shared\)'
    }

    It 'M8: reads the state with the status limit, not the save limit' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=hang'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 0
        $single.StatusCallTimeoutSeconds = 0.2; $single.SaveStateCallTimeoutSeconds = 30

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SaveFailed'
        $result.Error | Should Match '; State check after savestate timed out for ''hub'' after 0\.2 seconds\.$'
    }

    It 'M9: reads again only the VM whose save failed' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=running'
        $three = $script:config.Clone(); $three.ManagedVms = @('AlmaServ', 'hub', 'VaultServ'); $three.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $three -VBoxManagePath $fakeVBoxManage -DelayAction {}

        ($result | Where-Object VmName -eq 'AlmaServ').Action | Should BeExactly 'SavedState'
        ($result | Where-Object VmName -eq 'VaultServ').Action | Should BeExactly 'SavedState'
        ($result | Where-Object VmName -eq 'hub').Action | Should BeExactly 'SaveFailed'
        foreach ($vmName in @('AlmaServ', 'VaultServ', 'hub')) {
            $log = @(Get-Content -LiteralPath (Join-Path $script:fakeRoot "$vmName.log"))
            $saveIndex = [array]::IndexOf($log, "controlvm $vmName savestate")
            $saveIndex | Should BeGreaterThan -1
            $after = @(if ($saveIndex + 1 -lt $log.Count) { $log[($saveIndex + 1)..($log.Count - 1)] } else { @() })
            $reads = @($after | Where-Object { $_ -eq "showvminfo $vmName --machinereadable" }).Count
            $reads | Should Be $(if ($vmName -eq 'hub') { 1 } else { 0 })
        }
    }

    It 'M12: tells two failed saves apart by their own state' {
        $env:VM_AUTOSTART_SCENARIO = 'running-ignore-acpi'
        $env:VM_AUTOSTART_SAVE_FAIL = 'AlmaServ,hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'AlmaServ=saved,hub=aborted'
        $two = $script:config.Clone(); $two.ManagedVms = @('AlmaServ', 'hub'); $two.StopTimeoutSeconds = 0

        $result = Stop-ManagedVms -Config $two -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $alma = $result | Where-Object VmName -eq 'AlmaServ'
        $hub = $result | Where-Object VmName -eq 'hub'
        $alma.Action | Should BeExactly 'SavedState'
        $alma.Error | Should Match '; State after savestate: saved\.$'
        $hub.Action | Should BeExactly 'SaveFailed'
        $hub.Error | Should Match '; State after savestate: aborted\.$'
    }

    It 'M13: records a repeated status error once and still reads the state after a failed save' {
        $env:VM_AUTOSTART_SCENARIO = 'repeated-status-error'
        $env:VM_AUTOSTART_SAVE_FAIL = 'hub'
        $env:VM_AUTOSTART_STATE_AFTER_SAVE = 'hub=running'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub'); $single.StopTimeoutSeconds = 10

        $result = Stop-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.Action | Should BeExactly 'SaveFailed'
        ([regex]::Matches($result.Error, "Fake repeated status failure for 'hub'\.")).Count | Should Be 1
        $result.Error | Should Match '; State after savestate: running\.$'
    }

    It 'M1: records the state each VM was in before Start touched it' {
        $cases = @(
            @{ Scenario = 'state-aborted'; Before = 'aborted'; Action = 'Started' }
            @{ Scenario = 'state-saved'; Before = 'saved'; Action = 'Started' }
            @{ Scenario = 'state-poweroff'; Before = 'poweroff'; Action = 'Started' }
            @{ Scenario = ''; Before = 'running'; Action = 'AlreadyRunning' }
        )
        foreach ($case in $cases) {
            $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            New-Item -ItemType Directory -Path $caseRoot | Out-Null
            $env:VM_AUTOSTART_FAKE_DIR = $caseRoot
            $env:VM_AUTOSTART_SCENARIO = $case.Scenario
            $single = $script:config.Clone(); $single.ManagedVms = @('hub')

            $result = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

            $result.StateBefore | Should BeExactly $case.Before
            $result.Action | Should BeExactly $case.Action
        }
    }

    It 'M2: records the first state read, not the last, when a VM has to be waited for' {
        $env:VM_AUTOSTART_SCENARIO = 'start-unknown'
        $single = $script:config.Clone(); $single.ManagedVms = @('hub')

        $result = Start-ManagedVms -Config $single -VBoxManagePath $fakeVBoxManage -DelayAction {}

        $result.StateBefore | Should BeExactly 'teleporting'
        $result.Action | Should BeExactly 'Started'
    }
}
