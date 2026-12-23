function Write-VmAutostartLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $LogDirectory,

        [Parameter(Mandatory = $true)]
        [string] $EntryPoint,

        [Parameter(Mandatory = $true)]
        [string] $Message
    )

    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    }

    $now = Get-Date
    $logPath = Join-Path $LogDirectory ($now.ToString('yyyy-MM-dd') + '.log')
    Add-Content -LiteralPath $logPath -Value ('{0:o} [{1}] {2}' -f $now, $EntryPoint, $Message)
}

function Import-VmAutostartRuntime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $SourceRoot
    )

    Import-Module (Join-Path $SourceRoot 'VmAutostart.psm1') -Force
    Import-PowerShellDataFile -LiteralPath (Join-Path $SourceRoot 'config.psd1')
}

# Writes one record of VMs that did not stop cleanly, which the next startup reads. It throws
# when it can't write, and each caller decides what that means.
function Write-VmAutostartStopRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $PendingDirectory,

        # In UTC: the file name always ends in Z.
        [Parameter(Mandatory = $true)]
        [DateTime] $StoppedAt,

        [Parameter(Mandatory = $true)]
        [object[]] $Vms
    )

    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $record = @{
        StoppedAt = $StoppedAt.ToString('o', $invariant)
        Vms       = [object[]] @($Vms | ForEach-Object {
                @{
                    VmName         = $_.VmName
                    Action         = $_.Action
                    ElapsedSeconds = $_.ElapsedSeconds
                    Error          = $_.Error
                }
            })
    }
    $json = ConvertTo-Json -InputObject $record -Depth 5
    New-Item -ItemType Directory -Path $PendingDirectory -Force -ErrorAction Stop | Out-Null
    $path = Join-Path $PendingDirectory ('stop-{0}Z.json' -f $StoppedAt.ToString('yyyyMMddTHHmmssfff', $invariant))
    [IO.File]::WriteAllText("$path.tmp", $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath "$path.tmp" -Destination $path -Force -ErrorAction Stop
}
