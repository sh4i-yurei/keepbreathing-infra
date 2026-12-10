[CmdletBinding()]
param(
    [scriptblock] $StopAction,
    [string] $LogDirectory,
    [string] $PendingDirectory
)

. (Join-Path $PSScriptRoot 'EntryPoint.Common.ps1')
if (-not $LogDirectory) { $LogDirectory = Join-Path $PSScriptRoot 'logs' }
if (-not $PendingDirectory) { $PendingDirectory = Join-Path $PSScriptRoot 'pending-pushes' }

try {
    if (-not $StopAction) {
        $config = Import-VmAutostartRuntime -SourceRoot $PSScriptRoot
        $StopAction = { Stop-ManagedVms -Config $config }
    }

    Write-VmAutostartLog -LogDirectory $LogDirectory -EntryPoint 'stop' -Message 'Stopping managed VMs.'
    $results = @(& $StopAction)
    foreach ($result in $results) {
        $prefix = if ($result.Action -in @('SaveFailed', 'SaveTimedOut')) {
            'Failure: '
        }
        elseif ($result.Action -eq 'SavedState' -or $result.Error) {
            'Warning: '
        }
        else { '' }
        $detail = if ($result.Error) { " Detail: $($result.Error)" } else { '' }
        Write-VmAutostartLog -LogDirectory $LogDirectory -EntryPoint 'stop' -Message (
            "${prefix}VM '$($result.VmName)' stop result: $($result.Action) after $($result.ElapsedSeconds) seconds.${detail}"
        )
    }
    Write-VmAutostartLog -LogDirectory $LogDirectory -EntryPoint 'stop' -Message (
        'Stop completed for {0} managed VMs.' -f $results.Count
    )
    $uncleanVms = @($results | Where-Object { $_.Action -notin @('PoweredOff', 'AlreadyPoweredOff') })
    if ($uncleanVms.Count -gt 0) {
        # The next startup reads this record and sends one push about it. A failed write is
        # logged and never changes the outcome of the stop.
        try {
            $stoppedAt = [DateTime]::UtcNow
            $record = @{
                StoppedAt = $stoppedAt.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                Vms       = [object[]] @($uncleanVms | ForEach-Object {
                        @{
                            VmName         = $_.VmName
                            Action         = $_.Action
                            ElapsedSeconds = $_.ElapsedSeconds
                            Error          = $_.Error
                        }
                    })
            }
            $recordJson = ConvertTo-Json -InputObject $record -Depth 5
            New-Item -ItemType Directory -Path $PendingDirectory -Force -ErrorAction Stop | Out-Null
            $recordName = 'stop-{0}Z.json' -f $stoppedAt.ToString('yyyyMMddTHHmmssfff', [Globalization.CultureInfo]::InvariantCulture)
            $recordPath = Join-Path $PendingDirectory $recordName
            $temporaryPath = "$recordPath.tmp"
            [IO.File]::WriteAllText($temporaryPath, $recordJson, (New-Object Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $temporaryPath -Destination $recordPath -Force -ErrorAction Stop
        }
        catch {
            Write-VmAutostartLog -LogDirectory $LogDirectory -EntryPoint 'stop' -Message (
                'Warning: Could not write the stop record: {0}' -f $_.Exception.Message
            )
        }
    }
    $failedVms = @($results | Where-Object { $_.Action -in @('SaveFailed', 'SaveTimedOut') })
    if ($failedVms.Count -gt 0) {
        throw 'Stop failed for: {0}.' -f (($failedVms | ForEach-Object { $_.VmName }) -join ', ')
    }
    $results
}
catch {
    Write-VmAutostartLog -LogDirectory $LogDirectory -EntryPoint 'stop' -Message ("Failed: {0}" -f $_.Exception.Message)
    throw
}
