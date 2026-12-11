[CmdletBinding()]
param(
    [switch] $Uninstall,
    [string] $DestinationRoot = 'C:\ProgramData\keepbreathing\model-service',
    [string] $ModelRoot = 'D:\model-service\models',
    [string] $CacheRoot = 'D:\model-service\dl',
    [string] $ConfigPath = (Join-Path $PSScriptRoot 'config.psd1'),
    [scriptblock] $AdministratorCheck, [scriptblock] $DownloadAction, [scriptblock] $HashAction,
    [scriptblock] $ExtractAction, [scriptblock] $ValidateAction, [scriptblock] $ServiceQueryAction,
    [scriptblock] $RegisterAction, [scriptblock] $StartAction, [scriptblock] $StopAction,
    [scriptblock] $RemoveAction, [scriptblock] $ProcessQueryAction, [scriptblock] $VersionAction,
    [scriptblock] $EmbedCheckAction, [scriptblock] $PermissionsAction, [scriptblock] $RenameAction,
    [scriptblock] $SleepAction, [scriptblock] $CopyAction,
    [scriptblock] $ServeStatusAction, [scriptblock] $ServeSetAction, [scriptblock] $ServeOffAction,
    [int] $ServeTimeoutSeconds = 90
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$service = 'wms-llama-swap'
if (-not $AdministratorCheck) { $AdministratorCheck = { $identity = [Security.Principal.WindowsIdentity]::GetCurrent(); ([Security.Principal.WindowsPrincipal] $identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } }
if (-not (& $AdministratorCheck)) { throw 'An elevated PowerShell 7 session is required.' }
if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'PowerShell 7 is required.' }
if (-not $DownloadAction) { $DownloadAction = { param($url, $path) Invoke-WebRequest -Uri $url -OutFile $path } }
if (-not $HashAction) { $HashAction = { param($path) (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() } }
if (-not $ExtractAction) { $ExtractAction = { param($source, $target) Expand-Archive -LiteralPath $source -DestinationPath $target -Force } }
if (-not $ValidateAction) { $ValidateAction = { param($binary, $path) $output = & $binary -validate -config $path 2>&1; if ($LASTEXITCODE -ne 0) { throw ($output | Out-String) }; $output } }
if (-not $ServiceQueryAction) { $ServiceQueryAction = { param($name) $s = Get-Service -Name $name -ErrorAction SilentlyContinue; if ($s) { $s.Status.ToString() } else { 'Absent' } } }
if (-not $RegisterAction) { $RegisterAction = { param($name, $path) & $path install; if ($LASTEXITCODE -ne 0) { throw "Could not register $name" } } }
if (-not $StartAction) { $StartAction = { param($name) Start-Service -Name $name } }
if (-not $StopAction) { $StopAction = { param($name) Stop-Service -Name $name; (Get-Service -Name $name).WaitForStatus('Stopped', [timespan]::FromSeconds(120)) } }
if (-not $RemoveAction) { $RemoveAction = { param($name) & (Join-Path $DestinationRoot "$name.exe") uninstall; if ($LASTEXITCODE -ne 0) { throw "Could not remove $name" } } }
if (-not $ProcessQueryAction) { $ProcessQueryAction = { param($path) @(Get-CimInstance Win32_Process -Filter "name = 'llama-server.exe'" | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($path, [StringComparison]::OrdinalIgnoreCase) }) } }
if (-not $VersionAction) { $VersionAction = { param($path) $output = & $path --version 2>&1; @{ ExitCode = $LASTEXITCODE; StandardError = ($output | Out-String) } } }
if (-not $EmbedCheckAction) { $EmbedCheckAction = { param($uri, $timeout) $body = @{ model = 'embed'; input = 'installation check' } | ConvertTo-Json; $response = Invoke-WebRequest -Uri $uri -Method Post -ContentType 'application/json' -Body $body -TimeoutSec $timeout; $data = $response.Content | ConvertFrom-Json; @{ StatusCode = [int] $response.StatusCode; Vector = @($data.data[0].embedding) } } }
if (-not $PermissionsAction) { $PermissionsAction = { param($path, $rules) $acl = Get-Acl -LiteralPath $path; $acl.SetAccessRuleProtection($true, $false); foreach ($existing in @($acl.Access)) { $acl.RemoveAccessRuleAll($existing) }; foreach ($rule in @(@('SYSTEM', 'FullControl'), @('BUILTIN\Administrators', 'FullControl'), @('BUILTIN\Users', 'ReadAndExecute'))) { $access = [Security.AccessControl.FileSystemAccessRule]::new($rule[0], $rule[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow'); $acl.SetAccessRule($access) }; Set-Acl -LiteralPath $path -AclObject $acl } }
if (-not $RenameAction) { $RenameAction = { param($from, $to) Move-Item -LiteralPath $from -Destination $to } }
if (-not $SleepAction) { $SleepAction = { param($seconds) Start-Sleep -Seconds $seconds } }
if (-not $CopyAction) { $CopyAction = { param($from, $to) Copy-Item -LiteralPath $from -Destination $to -Force } }

function Invoke-Tailscale([string[]] $words) {
    $command = Get-Command tailscale -ErrorAction SilentlyContinue
    if (-not $command) { throw 'Tailscale is not installed.' }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $command.Source
    foreach ($word in $words) { $null = $start.ArgumentList.Add($word) }
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        $null = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($ServeTimeoutSeconds * 1000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw "tailscale $($words -join ' ') did not finish within $ServeTimeoutSeconds seconds."
        }
        $out = $stdout.GetAwaiter().GetResult()
        $err = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw "tailscale $($words -join ' ') failed: $out $err" }
        @{ Stdout = $out; Stderr = $err }
    } finally { $process.Dispose() }
}
if (-not $ServeStatusAction) {
    $ServeStatusAction = {
        if (-not (Get-Command tailscale -ErrorAction SilentlyContinue)) { return @{ Installed = $false; Config = $null; DnsName = '' } }
        $served = Invoke-Tailscale @('serve', 'status', '--json')
        $rawConfig = $served.Stdout.Trim()
        $serveConfig = if ($rawConfig -and $rawConfig -ne 'null') { ConvertFrom-Json -InputObject $rawConfig -AsHashtable } else { @{} }
        if (-not $serveConfig) { $serveConfig = @{} }
        $status = Invoke-Tailscale @('status', '--json', '--peers=false')
        $node = ConvertFrom-Json -InputObject $status.Stdout -AsHashtable
        @{ Installed = $true; Config = $serveConfig; DnsName = ([string] $node.Self.DNSName).TrimEnd('.') }
    }
}
if (-not $ServeSetAction) { $ServeSetAction = { param($port, $target) $null = Invoke-Tailscale @('serve', '--bg', '--yes', "--https=$port", $target) } }
if (-not $ServeOffAction) { $ServeOffAction = { param($port) $null = Invoke-Tailscale @('serve', '--yes', "--https=$port", 'off') } }

function Get-ServeField($object, [string] $key) {
    if ($null -eq $object) { return $null }
    if ($object -is [Collections.IDictionary]) { return $object[$key] }
    $property = $object.PSObject.Properties[$key]
    if ($property) { return $property.Value }
    $null
}
function Get-ServeKeys($object) {
    if ($null -eq $object) { return @() }
    if ($object -is [Collections.IDictionary]) { return @($object.Keys) }
    @($object.PSObject.Properties.Name)
}
function Get-ServePortState($status, [int] $port, [string] $target) {
    $cfg = $status.Config
    $tcp = Get-ServeField (Get-ServeField $cfg 'TCP') "$port"
    $web = Get-ServeField $cfg 'Web'
    $keys = @(Get-ServeKeys $web | Where-Object { $_.EndsWith(":$port", [StringComparison]::OrdinalIgnoreCase) })
    if ($null -eq $tcp -and $keys.Count -eq 0) { return 'none' }
    if ($null -eq $tcp -or $keys.Count -ne 1) { return 'other' }
    $hostKey = [string] $keys[0]
    $servedHost = $hostKey.Substring(0, $hostKey.Length - ":$port".Length)
    if (-not $servedHost.Equals(([string] $status.DnsName).TrimEnd('.'), [StringComparison]::OrdinalIgnoreCase)) { return 'other' }
    if ((Get-ServeField $tcp 'HTTPS') -ne $true -or (Get-ServeField $tcp 'HTTP') -eq $true -or (Get-ServeField $tcp 'TCPForward')) { return 'other' }
    $handlers = Get-ServeField (Get-ServeField $web $hostKey) 'Handlers'
    $mounts = @(Get-ServeKeys $handlers)
    if ($mounts.Count -ne 1 -or $mounts[0] -ne '/') { return 'other' }
    $handler = Get-ServeField $handlers '/'
    if ((Get-ServeField $handler 'Proxy') -cne $target -or (Get-ServeField $handler 'Path') -or (Get-ServeField $handler 'Text')) { return 'other' }
    if ((Get-ServeField (Get-ServeField $cfg 'AllowFunnel') $hostKey) -eq $true) { return 'other' }
    'ours'
}
function Sync-Serve([switch] $ForUninstall) {
    $publish = Get-ServeField $config 'Publish'
    $enabled = -not $ForUninstall -and (Get-ServeField $publish 'Enabled') -eq $true
    $portValue = Get-ServeField $publish 'HttpsPort'
    $port = if ($portValue) { [int] $portValue } else { 443 }
    $target = "http://127.0.0.1:$($config.ListenPort)"
    try { $status = & $ServeStatusAction }
    catch {
        if ($ForUninstall) { "Warning: Tailscale Serve may still publish port $port; remove it with: tailscale serve --yes --https=$port off"; return }
        if (-not $enabled) { "Warning: could not read Tailscale Serve status: $_. Nothing changed."; return }
        throw
    }
    if (-not $status.Installed) {
        if ($enabled) { throw 'Tailscale is not installed; Publish.Enabled needs it.' }
        return
    }
    $portState = Get-ServePortState $status $port $target
    if ($ForUninstall) {
        if ($portState -eq 'ours') {
            try {
                & $ServeOffAction $port
                $after = & $ServeStatusAction
                if (-not $after.Installed -or (Get-ServePortState $after $port $target) -ne 'none') { throw "Tailscale Serve may still publish port $port." }
            } catch { "Warning: Tailscale Serve may still publish port $port; remove it with: tailscale serve --yes --https=$port off" }
        }
        return
    }
    if ($enabled) {
        if ($portState -eq 'ours') { "Tailscale Serve already publishes $target on port $port."; return }
        if ($portState -eq 'other') { throw "Port $port is already served by Tailscale Serve for something else; not changing it. Status: $($status.Config | ConvertTo-Json -Depth 20 -Compress)" }
        & $ServeSetAction $port $target
        $after = & $ServeStatusAction
        if (-not $after.Installed -or (Get-ServePortState $after $port $target) -ne 'ours') { throw "Tailscale Serve did not publish $target on port $port." }
        "Published $target at https port $port."
    } elseif ($portState -eq 'ours') {
        & $ServeOffAction $port
        $after = & $ServeStatusAction
        if (-not $after.Installed -or (Get-ServePortState $after $port $target) -ne 'none') { throw "Tailscale Serve may still publish port $port." }
    }
}

function Get-Hash([string] $path) { [string] (& $HashAction $path) }
function Save-Manifest($value) { $value | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $manifestPath -Encoding utf8 }
function Test-Version([string] $path, [string] $pin) {
    $result = & $VersionAction $path
    if ($result.ExitCode -ne 0 -or $result.StandardError -notmatch '\(build (\d+),') { throw "Version check failed for $path" }
    if ($Matches[1] -ne ($pin -replace '^b', '')) { throw "Version mismatch for $path; expected $pin" }
}
function Test-Embedding {
    $result = & $EmbedCheckAction 'http://127.0.0.1:8410/v1/embeddings' ([int] $config.HealthCheckTimeout + 30)
    if ($result.StatusCode -ne 200 -or @($result.Vector).Count -ne 1024) { throw 'The embeddings check failed.' }
    foreach ($n in $result.Vector) { if ($n -isnot [ValueType]) { throw 'The embeddings check returned a nonnumeric vector.' } }
}
function Stop-ManagedService([string] $processRoot) {
    if ((& $ServiceQueryAction $service) -ne 'Absent') { & $StopAction $service }
    if (@(& $ProcessQueryAction $processRoot).Count -gt 0) { throw "llama-server.exe is still running under $processRoot" }
}
function Move-Retry([string] $from, [string] $to) {
    for ($i = 1; $i -le 5; $i++) {
        try { & $RenameAction $from $to; return }
        catch { if ($i -eq 5) { throw "Rename $from to $to failed after five attempts: $_" }; & $SleepAction 2 }
    }
}
function Restore-Build {
    Stop-ManagedService $llamaRoot
    $folders = @(Get-ChildItem -LiteralPath $llamaRoot -Directory -ErrorAction SilentlyContinue | Sort-Object @{ Expression = { if ($_.Name -eq 'current') { 0 } elseif ($_.Name -eq 'previous') { 1 } elseif ($_.Name -eq 'staging') { 2 } else { 3 } } }, Name)
    $found = $null; $listed = @()
    foreach ($folder in $folders) {
        $binary = Join-Path $folder.FullName 'llama-server.exe'
        $hash = if (Test-Path -LiteralPath $binary) { Get-Hash $binary } else { 'missing' }
        $listed += "$($folder.Name):$hash"
        if (-not $found -and $hash -eq $manifest.LlamaServerHash) { $found = $folder }
    }
    if (-not $found) { throw "No folder matches manifest build $($manifest.LlamaBuild): $($listed -join ', ')" }
    if ($found.Name -ne 'current') {
        $current = Join-Path $llamaRoot 'current'
        if (Test-Path -LiteralPath $current) { Move-Retry $current (Join-Path $llamaRoot "failed-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff'))") }
        Move-Retry $found.FullName $current
    }
    try {
        & $StartAction $service
        Test-Version (Join-Path $llamaRoot 'current/llama-server.exe') $manifest.LlamaBuild
        Test-Embedding
    } catch { throw "The restored build did not serve: $_" }
    foreach ($folder in @(Get-ChildItem -LiteralPath $llamaRoot -Directory)) { if ($folder.Name -ne 'current') { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } }
    $manifest.StagedServerHash = $null
    Save-Manifest $manifest
}
function Get-Pin([hashtable] $pin, [string] $root) {
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $path = Join-Path $root $pin.Name; $part = "$path.part"
    if (Test-Path -LiteralPath $path) {
        $actual = Get-Hash $path
        if ($actual -ne $pin.Hash) { throw "Checksum mismatch for $($pin.Name): expected $($pin.Hash), actual $actual" }
    } else {
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
        try {
            & $DownloadAction $pin.Url $part
            $actual = Get-Hash $part
            if ($actual -ne $pin.Hash) { throw "Checksum mismatch for $($pin.Name): expected $($pin.Hash), actual $actual" }
            Move-Item -LiteralPath $part -Destination $path
        } catch { if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }; throw }
    }
    $path
}
function Make-Yaml {
    $lines = @("healthCheckTimeout: $($config.HealthCheckTimeout)", "startPort: $($config.StartPort)", 'models:')
    foreach ($role in @('embed', 'rerank', 'gen')) {
        $model = $config.Models[$role]
        $serverPath = (Join-Path $llamaRoot 'current/llama-server.exe').Replace('\', '/')
        $modelPath = (Join-Path $ModelRoot $model.Name).Replace('\', '/')
        $flags = if ($model.Flags) { " $($model.Flags)" } else { '' }
        $cmd = "$serverPath --host 127.0.0.1 --port `${PORT} --model $modelPath --ctx-size $($model.Context) -np 1 --fit on$flags"
        $lines += "  ${role}:"; $lines += "    cmd: '$cmd'"; $lines += "    ttl: $($model.Ttl)"; $lines += "    concurrencyLimit: $($model.ConcurrencyLimit)"
    }
    $lines += 'groups:'
    foreach ($name in @($config.Groups.Keys | Sort-Object)) {
        $group = $config.Groups[$name]; $lines += "  ${name}:"
        foreach ($key in @('Swap', 'Exclusive', 'Persistent')) { $lines += "    $($key.ToLowerInvariant()): $($group[$key].ToString().ToLowerInvariant())" }
        $lines += '    members:'
        foreach ($member in $group.Members) { $lines += "      - $member" }
    }
    ($lines -join "`n") + "`n"
}
function Make-Xml {
    $escapedRoot = [Security.SecurityElement]::Escape($DestinationRoot)
    $swapExe = [Security.SecurityElement]::Escape((Join-Path $DestinationRoot "bin/llama-swap/$($config.Downloads.Swap.Version)/llama-swap.exe"))
    $configFile = [Security.SecurityElement]::Escape((Join-Path $DestinationRoot 'config.yaml'))
    @"
<service>
  <id>wms-llama-swap</id>
  <name>Workstation model service (llama-swap)</name>
  <description>Local model roles served by llama-swap</description>
  <executable>$swapExe</executable>
  <arguments>-config &quot;$configFile&quot; -listen 127.0.0.1:$($config.ListenPort)</arguments>
  <workingdirectory>$escapedRoot</workingdirectory>
  <startmode>Automatic</startmode>
  <serviceaccount><username>LocalSystem</username></serviceaccount>
  <preshutdown>true</preshutdown>
  <onfailure action="restart" delay="10 sec" />
  <logpath>$escapedRoot\logs</logpath>
  <log mode="roll-by-size"><sizeThreshold>10240</sizeThreshold><keepFiles>5</keepFiles></log>
</service>
"@
}

$DestinationRoot = [IO.Path]::GetFullPath($DestinationRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
$ModelRoot = [IO.Path]::GetFullPath($ModelRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
$CacheRoot = [IO.Path]::GetFullPath($CacheRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
$manifestPath = Join-Path $DestinationRoot 'install-manifest.json'
$llamaRoot = Join-Path $DestinationRoot 'bin/llama.cpp'
$config = Import-PowerShellDataFile -LiteralPath $ConfigPath
if ($Uninstall) {
    $dest = $DestinationRoot + [IO.Path]::DirectorySeparatorChar
    foreach ($root in @($ModelRoot, $CacheRoot)) {
        $protected = $root + [IO.Path]::DirectorySeparatorChar
        if ($DestinationRoot -eq $root -or $dest.StartsWith($protected, [StringComparison]::OrdinalIgnoreCase) -or $protected.StartsWith($dest, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe uninstall destination: $DestinationRoot" }
    }
    if ($DestinationRoot -eq [IO.Path]::GetPathRoot($DestinationRoot) -or -not (Test-Path -LiteralPath $manifestPath)) { throw "Unsafe uninstall destination: $DestinationRoot" }
    Sync-Serve -ForUninstall
    if ((& $ServiceQueryAction $service) -ne 'Absent') { Stop-ManagedService $llamaRoot; & $RemoveAction $service }
    Remove-Item -LiteralPath $DestinationRoot -Recurse -Force
    return
}

$pinPaths = @{}
foreach ($name in @('WinSW', 'Swap', 'Llama', 'Cudart')) { $pinPaths[$name] = Get-Pin $config.Downloads[$name] $CacheRoot }
foreach ($role in @('embed', 'rerank', 'gen')) {
    $pin = $config.Models[$role]
    $modelPath = Join-Path $ModelRoot $pin.Name
    if (Test-Path -LiteralPath $modelPath) { $null = Get-Pin $pin $ModelRoot }
    else {
        $cached = Get-Pin $pin $CacheRoot
        New-Item -ItemType Directory -Path $ModelRoot -Force | Out-Null
        & $CopyAction $cached $modelPath
        $actual = Get-Hash $modelPath
        if ($actual -ne $pin.Hash) { Remove-Item -LiteralPath $modelPath -Force; throw "Checksum mismatch for $($pin.Name): expected $($pin.Hash), actual $actual" }
    }
}
$manifest = if (Test-Path -LiteralPath $manifestPath) { Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json } else { $null }
if ($manifest -and (Test-Path -LiteralPath $llamaRoot)) {
    $dirs = @(Get-ChildItem -LiteralPath $llamaRoot -Directory)
    if (-not $manifest.LlamaServerHash) {
        if ($dirs.Count) { Stop-ManagedService $llamaRoot }
        foreach ($dir in $dirs) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
    } elseif (-not (Test-Path -LiteralPath (Join-Path $llamaRoot 'current')) -or @($dirs | Where-Object Name -ne 'current').Count) { Restore-Build }
}
$yaml = Make-Yaml; $xml = Make-Xml
$yamlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($yaml))).ToLowerInvariant()
$xmlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($xml))).ToLowerInvariant()
$pins = @{}
foreach ($key in @('WinSW', 'Swap', 'Llama', 'Cudart')) { $pins[$key] = @{ Name = $config.Downloads[$key].Name; Hash = $config.Downloads[$key].Hash } }
foreach ($key in @('embed', 'rerank', 'gen')) { $pins[$key] = @{ Name = $config.Models[$key].Name; Hash = $config.Models[$key].Hash } }
$currentPath = Join-Path $llamaRoot 'current'
$newLlama = -not $manifest -or -not $manifest.LlamaServerHash -or $manifest.Pins.Llama.Hash -ne $pins.Llama.Hash
$newSwap = -not $manifest -or $manifest.Pins.Swap.Hash -ne $pins.Swap.Hash
$newWinSW = -not $manifest -or $manifest.Pins.WinSW.Hash -ne $pins.WinSW.Hash
$liveYaml = Join-Path $DestinationRoot 'config.yaml'
$newConfig = -not $manifest -or $manifest.ConfigHash -ne $yamlHash -or -not (Test-Path -LiteralPath $liveYaml) -or (Get-Hash $liveYaml) -ne $yamlHash
$liveXml = Join-Path $DestinationRoot "$service.xml"
$newXml = -not $manifest -or $manifest.XmlHash -ne $xmlHash -or -not (Test-Path -LiteralPath $liveXml) -or (Get-Hash $liveXml) -ne $xmlHash
$pinChange = -not $manifest -or @($pins.Keys | Where-Object { $manifest.Pins.$_.Hash -ne $pins[$_].Hash }).Count -gt 0
if ($manifest -and $manifest.State -eq 'complete' -and -not ($pinChange -or $newConfig -or $newXml)) { Sync-Serve; 'No changes required.'; return }

if (-not (Test-Path -LiteralPath $DestinationRoot)) { New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null }
& $PermissionsAction $DestinationRoot @('SYSTEM:FullControl', 'Administrators:FullControl', 'Users:Read', 'Inheritance:Disabled')
New-Item -ItemType Directory -Path (Join-Path $DestinationRoot 'logs') -Force | Out-Null
$stagedHash = $null
if ($newLlama) {
    $staging = Join-Path $llamaRoot 'staging'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    & $ExtractAction $pinPaths.Llama $staging; & $ExtractAction $pinPaths.Cudart $staging
    foreach ($name in @('llama-server.exe', 'cudart64_13.dll', 'cublas64_13.dll', 'cublasLt64_13.dll')) { if (-not (Test-Path -LiteralPath (Join-Path $staging $name))) { throw "Missing staged file $name" } }
    Test-Version (Join-Path $staging 'llama-server.exe') $config.Downloads.Llama.Version
    $stagedHash = Get-Hash (Join-Path $staging 'llama-server.exe')
}
$stagedConfig = Join-Path $DestinationRoot 'config.yaml.staging'
[IO.File]::WriteAllText($stagedConfig, $yaml, [Text.UTF8Encoding]::new($false))
$validationFolder = $null
if ($newSwap) {
    $validationFolder = Join-Path $CacheRoot '.llama-swap-validation'
    if (Test-Path -LiteralPath $validationFolder) { Remove-Item -LiteralPath $validationFolder -Recurse -Force }
    & $ExtractAction $pinPaths.Swap $validationFolder
    $validationBinary = Join-Path $validationFolder 'llama-swap.exe'
} else { $validationBinary = Join-Path $DestinationRoot "bin/llama-swap/$($config.Downloads.Swap.Version)/llama-swap.exe" }
try { $null = & $ValidateAction $validationBinary $stagedConfig }
catch { Remove-Item -LiteralPath $stagedConfig -Force; throw }
finally { if ($validationFolder -and (Test-Path -LiteralPath $validationFolder)) { Remove-Item -LiteralPath $validationFolder -Recurse -Force } }
if (-not $manifest) { $manifest = [pscustomobject]@{ State = 'partial'; Pins = @{}; LlamaBuild = $null; LlamaServerHash = $null; StagedServerHash = $stagedHash; SwapFolder = $null; XmlHash = $null; ConfigHash = $null } }
$manifest.State = 'partial'; $manifest.StagedServerHash = $stagedHash
Save-Manifest $manifest
$registered = (& $ServiceQueryAction $service) -ne 'Absent'
$stopped = $false
try {
    if ($registered) { Stop-ManagedService $llamaRoot; $stopped = $true }
    if ($newLlama) {
        $previous = Join-Path $llamaRoot 'previous'
        if (Test-Path -LiteralPath $currentPath) { Move-Retry $currentPath $previous }
        Move-Retry (Join-Path $llamaRoot 'staging') $currentPath
    }
    if ($newSwap) {
        $swapFolder = Join-Path $DestinationRoot "bin/llama-swap/$($config.Downloads.Swap.Version)"
        if (-not (Test-Path -LiteralPath $swapFolder)) { & $ExtractAction $pinPaths.Swap $swapFolder }
        if (-not (Test-Path -LiteralPath (Join-Path $swapFolder 'llama-swap.exe'))) { throw 'Missing llama-swap.exe' }
    }
    if ($newWinSW) { & $CopyAction $pinPaths.WinSW (Join-Path $DestinationRoot "$service.exe") }
    Move-Item -LiteralPath $stagedConfig -Destination $liveYaml -Force
    [IO.File]::WriteAllText($liveXml, $xml, [Text.UTF8Encoding]::new($false))
    if (-not $registered) { & $RegisterAction $service (Join-Path $DestinationRoot "$service.exe") }
    & $StartAction $service
    if ($newLlama) { Test-Version (Join-Path $currentPath 'llama-server.exe') $config.Downloads.Llama.Version; Test-Embedding }
} catch {
    $failure = $_
    if ($newLlama -and $stopped -and $manifest.LlamaServerHash) { Restore-Build }
    throw $failure
}
$manifest.Pins = $pins
if ($newLlama) { $manifest.LlamaBuild = $config.Downloads.Llama.Version; $manifest.LlamaServerHash = $stagedHash }
$manifest.StagedServerHash = $null; $manifest.SwapFolder = "bin/llama-swap/$($config.Downloads.Swap.Version)"
$manifest.XmlHash = $xmlHash; $manifest.ConfigHash = $yamlHash; $manifest.State = 'complete'
Save-Manifest $manifest
if (Test-Path -LiteralPath (Join-Path $llamaRoot 'previous')) { Remove-Item -LiteralPath (Join-Path $llamaRoot 'previous') -Recurse -Force }
if ($newSwap) { foreach ($folder in @(Get-ChildItem -LiteralPath (Join-Path $DestinationRoot 'bin/llama-swap') -Directory)) { if ($folder.Name -ne $config.Downloads.Swap.Version) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } } }
Sync-Serve
