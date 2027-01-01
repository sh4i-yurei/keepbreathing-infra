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
    [scriptblock] $EmbedCheckAction, [scriptblock] $RoleCheckAction, [scriptblock] $PermissionsAction, [scriptblock] $RenameAction,
    [scriptblock] $SleepAction, [scriptblock] $CopyAction,
    [scriptblock] $ServeStatusAction, [scriptblock] $ServeSetAction, [scriptblock] $ServeOffAction,
    [string] $PyRoot = 'D:\model-service\py',
    [string] $HfRoot = 'D:\model-service\hf',
    [string] $NltkRoot = 'D:\model-service\nltk',
    [string] $ServicesSource = (Join-Path $PSScriptRoot '..\wms_services'),
    [scriptblock] $PipAction, [scriptblock] $PythonCheckAction, [scriptblock] $ServiceCheckAction,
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
if (-not $ExtractAction) { $ExtractAction = { param($source, $target) if ($source -like '*.tar.gz') { New-Item -ItemType Directory -Path $target -Force | Out-Null; & tar.exe -xzf $source -C $target; if ($LASTEXITCODE -ne 0) { throw "tar.exe could not extract $source (exit $LASTEXITCODE)" } } else { Expand-Archive -LiteralPath $source -DestinationPath $target -Force } } }
if (-not $ValidateAction) { $ValidateAction = { param($binary, $path) $output = & $binary -validate -config $path 2>&1; if ($LASTEXITCODE -ne 0) { throw ($output | Out-String) }; $output } }
if (-not $ServiceQueryAction) { $ServiceQueryAction = { param($name) $s = Get-Service -Name $name -ErrorAction SilentlyContinue; if ($s) { $s.Status.ToString() } else { 'Absent' } } }
if (-not $RegisterAction) { $RegisterAction = { param($name, $path) & $path install; if ($LASTEXITCODE -ne 0) { throw "Could not register $name" } } }
if (-not $StartAction) { $StartAction = { param($name) Start-Service -Name $name } }
if (-not $StopAction) { $StopAction = { param($name) Stop-Service -Name $name; (Get-Service -Name $name).WaitForStatus('Stopped', [timespan]::FromSeconds(120)) } }
if (-not $RemoveAction) { $RemoveAction = { param($name) & (Join-Path $DestinationRoot "$name.exe") uninstall; if ($LASTEXITCODE -ne 0) { throw "Could not remove $name" } } }
if (-not $ProcessQueryAction) { $ProcessQueryAction = { param($path) @(Get-CimInstance Win32_Process -Filter "name = 'llama-server.exe'" | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($path, [StringComparison]::OrdinalIgnoreCase) }) } }
if (-not $VersionAction) { $VersionAction = { param($path) $output = & $path --version 2>&1; @{ ExitCode = $LASTEXITCODE; StandardError = ($output | Out-String) } } }
if (-not $EmbedCheckAction) { $EmbedCheckAction = { param($uri, $timeout) $body = @{ model = 'embed'; input = 'installation check' } | ConvertTo-Json; $response = Invoke-WebRequest -Uri $uri -Method Post -ContentType 'application/json' -Body $body -TimeoutSec $timeout; $data = $response.Content | ConvertFrom-Json; @{ StatusCode = [int] $response.StatusCode; Vector = @($data.data[0].embedding) } } }
if (-not $RoleCheckAction) { $RoleCheckAction = { param($uri, $body, $timeout) $response = Invoke-WebRequest -Uri $uri -Method Post -ContentType 'application/json' -Body $body -TimeoutSec $timeout -SkipHttpErrorCheck; @{ StatusCode = [int] $response.StatusCode; Content = [string] $response.Content } } }
if (-not $PermissionsAction) { $PermissionsAction = { param($path, $rules) $acl = Get-Acl -LiteralPath $path; $acl.SetAccessRuleProtection($true, $false); foreach ($existing in @($acl.Access)) { $acl.RemoveAccessRuleAll($existing) }; foreach ($rule in @(@('SYSTEM', 'FullControl'), @('BUILTIN\Administrators', 'FullControl'), @('BUILTIN\Users', 'ReadAndExecute'))) { $access = [Security.AccessControl.FileSystemAccessRule]::new($rule[0], $rule[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow'); $acl.SetAccessRule($access) }; Set-Acl -LiteralPath $path -AclObject $acl } }
if (-not $RenameAction) { $RenameAction = { param($from, $to) Move-Item -LiteralPath $from -Destination $to } }
if (-not $SleepAction) { $SleepAction = { param($seconds) Start-Sleep -Seconds $seconds } }
if (-not $CopyAction) { $CopyAction = { param($from, $to) Copy-Item -LiteralPath $from -Destination $to -Force } }
if (-not $PipAction) { $PipAction = { param($python, $arguments) $output = & $python -I -m pip @arguments 2>&1; if ($LASTEXITCODE -ne 0) { throw "pip $($arguments[0]) failed with exit ${LASTEXITCODE}: $($output | Out-String)" } } }
if (-not $PythonCheckAction) { $PythonCheckAction = { param($python, $arguments) $output = & $python @arguments 2>&1; @{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String).Trim() } } }
if (-not $ServiceCheckAction) { $ServiceCheckAction = { param($name, $baseUrl, $timeout, $once) Invoke-ServiceCheck -Name $name -BaseUrl $baseUrl -TimeoutSeconds $timeout -Wait $SleepAction -Once:([bool] $once) } }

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
if (-not $ServeSetAction) {
    $ServeSetAction = {
        param($port, $path, $target)
        $words = @('serve', '--bg', '--yes', "--https=$port")
        if ($path -cne '/') { $words += "--set-path=$path" }
        $null = Invoke-Tailscale ($words + $target)
    }
}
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
# $wanted maps each mount path to its full target.
function Get-ServePortState($status, [int] $port, [Collections.IDictionary] $wanted) {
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
    if ($mounts.Count -eq 0) { return 'other' }
    foreach ($mount in $mounts) {
        # Paths are told apart by their letters' case, which a PowerShell table's own lookup is not.
        if (@($wanted.Keys) -cnotcontains $mount) { return 'other' }
        $handler = Get-ServeField $handlers $mount
        if ((Get-ServeField $handler 'Proxy') -cne $wanted[$mount] -or (Get-ServeField $handler 'Path') -or (Get-ServeField $handler 'Text')) { return 'other' }
    }
    if ((Get-ServeField (Get-ServeField $cfg 'AllowFunnel') $hostKey) -eq $true) { return 'other' }
    if ($mounts.Count -lt $wanted.Count) { return 'partial' }
    'ours'
}
function Get-ServeMounts($status, [int] $port) {
    $web = Get-ServeField $status.Config 'Web'
    foreach ($key in @(Get-ServeKeys $web | Where-Object { $_.EndsWith(":$port", [StringComparison]::OrdinalIgnoreCase) })) {
        Get-ServeKeys (Get-ServeField (Get-ServeField $web $key) 'Handlers')
    }
}
function Sync-Serve([switch] $ForUninstall) {
    $publish = Get-ServeField $config 'Publish'
    $enabled = -not $ForUninstall -and (Get-ServeField $publish 'Enabled') -eq $true
    $portValue = Get-ServeField $publish 'HttpsPort'
    $port = if ($portValue) { [int] $portValue } else { 443 }
    $target = "http://127.0.0.1:$($config.ListenPort)"
    # The root comes first, then the other paths in one order on every run.
    $wanted = [ordered]@{ '/' = $target }
    $paths = Get-ServeField $publish 'Paths'
    foreach ($path in @(Get-ServeKeys $paths | Sort-Object)) { $wanted[$path] = $target + (Get-ServeField $paths $path) }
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
    $portState = Get-ServePortState $status $port $wanted
    if ($ForUninstall) {
        if ($portState -in @('ours', 'partial')) {
            try {
                & $ServeOffAction $port
                $after = & $ServeStatusAction
                if (-not $after.Installed -or (Get-ServePortState $after $port $wanted) -ne 'none') { throw "Tailscale Serve may still publish port $port." }
            } catch { "Warning: Tailscale Serve may still publish port $port; remove it with: tailscale serve --yes --https=$port off" }
        }
        return
    }
    if ($enabled) {
        if ($portState -eq 'ours') { "Tailscale Serve already publishes $target on port $port."; return }
        if ($portState -eq 'other') { throw "Port $port is already served by Tailscale Serve for something else; not changing it. Status: $($status.Config | ConvertTo-Json -Depth 20 -Compress)" }
        $served = @(Get-ServeMounts $status $port)
        foreach ($path in $wanted.Keys) { if ($served -cnotcontains $path) { & $ServeSetAction $port $path $wanted[$path] } }
        $after = & $ServeStatusAction
        if (-not $after.Installed -or (Get-ServePortState $after $port $wanted) -ne 'ours') { throw "Tailscale Serve did not publish $target on port $port." }
        "Published $target at https port $port."
    } elseif ($portState -in @('ours', 'partial')) {
        & $ServeOffAction $port
        $after = & $ServeStatusAction
        if (-not $after.Installed -or (Get-ServePortState $after $port $wanted) -ne 'none') { throw "Tailscale Serve may still publish port $port." }
    }
}

function Get-Hash([string] $path) { [string] (& $HashAction $path) }
function Get-TextSha([string] $text) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant() }
function Save-Manifest($value) { $value | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $manifestPath -Encoding utf8 }
function Set-Field($object, [string] $name, $value) {
    if ($object.PSObject.Properties[$name]) { $object.$name = $value } else { $object | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}
function Get-BuildHash([string] $folder, [string[]] $binaries) {
    # One binary is hashed alone, so a llama.cpp folder keeps the hash slice 1 recorded; several are hashed as their joined hashes.
    foreach ($binary in $binaries) { if (-not (Test-Path -LiteralPath (Join-Path $folder $binary))) { return 'missing' } }
    $hashes = @(foreach ($binary in $binaries) { Get-Hash (Join-Path $folder $binary) })
    if ($hashes.Count -eq 1) { $hashes[0] } else { Get-TextSha ($hashes -join "`n") }
}
function Test-Version([string] $path, [string] $pin) {
    $result = & $VersionAction $path
    if ($result.ExitCode -ne 0 -or $result.StandardError -notmatch '\(build (\d+),') { throw "Version check failed for $path" }
    if ($Matches[1] -ne ($pin -replace '^b', '')) { throw "Version mismatch for $path; expected $pin" }
}
function Test-PythonVersion([string] $python, [string] $version) {
    $result = & $PythonCheckAction $python @('-I', '-c', 'import sys; print(sys.version.split()[0])')
    $actual = ([string] $result.Output).Trim()
    if ($result.ExitCode -ne 0 -or $actual -ne $version) { throw "Python version check failed for ${python}: expected $version, got $actual" }
}
function Test-Embedding {
    $result = & $EmbedCheckAction 'http://127.0.0.1:8410/v1/embeddings' ([int] $config.HealthCheckTimeout + 30)
    if ($result.StatusCode -ne 200 -or @($result.Vector).Count -ne 1024) { throw 'The embeddings check failed.' }
    foreach ($n in $result.Vector) { if ($n -isnot [ValueType]) { throw 'The embeddings check returned a nonnumeric vector.' } }
}
function Test-Role([string] $role) {
    $kind = $config.Models[$role].Check
    $body = @{ model = $role }
    switch ($kind) {
        'embedding' { $path = '/v1/embeddings'; $body.input = 'installation check' }
        'rerank' { $path = '/v1/rerank'; $body.query = 'Which port does the web server use?'; $body.documents = @('The cat sleeps on the sofa.', 'The web server listens on port 8080.') }
        'chat' { $path = '/v1/chat/completions'; $body.messages = @(@{ role = 'user'; content = 'Reply with the word ready.' }); $body.temperature = 0; $body.max_tokens = 60; $body.chat_template_kwargs = @{ enable_thinking = $false } }
    }
    $result = $null
    try {
        $result = & $RoleCheckAction "http://127.0.0.1:$($config.ListenPort)$path" ($body | ConvertTo-Json -Depth 8 -Compress) ([int] $config.HealthCheckTimeout + 30)
        if ($result.StatusCode -ne 200) { throw 'HTTP status' }
        $answer = ConvertFrom-Json -InputObject $result.Content -AsHashtable
        switch ($kind) {
            'embedding' {
                $vector = $answer.data[0].embedding
                if (@($vector).Count -ne 1024) { throw 'embedding length' }
                foreach ($number in $vector) { if ($number -isnot [ValueType] -or $number -is [bool]) { throw 'embedding value' } }
            }
            'rerank' {
                $scores = @{}
                foreach ($item in $answer.results) {
                    if ($item.index -in @(0, 1) -and $item.relevance_score -is [ValueType] -and $item.relevance_score -isnot [bool]) {
                        if ($scores.ContainsKey([int] $item.index)) { throw 'duplicate index' }
                        $scores[[int] $item.index] = [double] $item.relevance_score
                    }
                }
                if ($scores.Count -ne 2 -or $scores[1] -le $scores[0]) { throw 'rerank scores' }
            }
            'chat' {
                if ([string]::IsNullOrWhiteSpace([string] $answer.choices[0].message.content)) { throw 'blank message' }
            }
        }
    } catch {
        $detail = "The $role check failed: $($_.Exception.Message)"
        if ($result) {
            $content = [string] $result.Content
            $detail += ". Status $($result.StatusCode). Answer: $($content.Substring(0, [Math]::Min(200, $content.Length)))"
        }
        Write-Warning $detail
        throw "The $role check failed."
    }
}
function Invoke-ServiceCheck {
    param([string] $Name, [string] $BaseUrl, [int] $TimeoutSeconds, [scriptblock] $Wait, [switch] $Once)
    if ($Name -eq 'gliner') {
        $path = '/upstream/gliner/predict'
        $body = @{ text = 'Alice met Bob in Paris.'; labels = @('person', 'location') }
    } elseif ($Name -eq 'minicheck') {
        $path = '/upstream/minicheck/score'
        $body = @{ docs = @('The nightly backup started at 02:00 and finished in 14 minutes.'); claims = @('The backup finished in 14 minutes.') }
    } else { throw "There is no service check for $Name" }
    $json = $body | ConvertTo-Json -Compress -Depth 5
    $busyRetries = 0; $gatewayRetried = $false
    while ($true) {
        $response = Invoke-WebRequest -Uri ($BaseUrl.TrimEnd('/') + $path) -Method Post -ContentType 'application/json' -Body $json -TimeoutSec $TimeoutSeconds -SkipHttpErrorCheck
        $status = [int] $response.StatusCode
        $content = [string] $response.Content
        if ($Once) { break }
        if (($status -eq 429 -or $status -eq 503) -and $busyRetries -lt 3) {
            # The card may be busy or a cold start slow: wait as the answer asks, 5 seconds when it does not say, never more than 30.
            $busyRetries++
            $seconds = 5
            $header = $response.Headers['Retry-After']
            $parsed = 0
            if ($header -and [int]::TryParse([string] @($header)[0], [ref] $parsed)) { $seconds = [Math]::Max(0, $parsed) }
            & $Wait ([Math]::Min($seconds, 30))
            continue
        }
        if (($status -eq 502 -or $status -eq 504) -and -not $gatewayRetried) { $gatewayRetried = $true; continue }
        break
    }
    if ($status -ne 200) { throw "Service check $Name failed with status ${status}: $content" }
    try { $answer = $content | ConvertFrom-Json } catch { throw "Service check $Name returned a body that is not JSON: $content" }
    if ($Name -eq 'gliner') {
        if (@($answer.entities | Where-Object { $null -ne $_ }).Count -lt 1) { throw 'gliner service check found no entities' }
    } else {
        $labels = @(foreach ($result in $answer.results) { $result.label })
        if ($labels.Count -lt 1 -or @($labels | Where-Object { $_ -ne 1 }).Count) { throw "minicheck service check returned label $($labels -join ', '), expected 1" }
    }
}
function Stop-ManagedService([string] $processRoot) {
    # A service that is already stopped is not stopped again, so a repair's stop and the main run's stop count once.
    if ((& $ServiceQueryAction $service) -notin @('Absent', 'Stopped')) { & $StopAction $service }
    if (@(& $ProcessQueryAction $processRoot).Count -gt 0) { throw "llama-server.exe is still running under $processRoot" }
}
function Move-Retry([string] $from, [string] $to) {
    for ($i = 1; $i -le 5; $i++) {
        try { & $RenameAction $from $to; return }
        catch { if ($i -eq 5) { throw "Rename $from to $to failed after five attempts: $_" }; & $SleepAction 2 }
    }
}
function Restore-Folder([string] $root, [string[]] $binaries, [string] $hash, [string] $label) {
    # Puts the folder whose build hash matches the manifest at current and deletes the rest; starting and checking are the caller's.
    $folders = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object @{ Expression = { if ($_.Name -eq 'current') { 0 } elseif ($_.Name -eq 'previous') { 1 } elseif ($_.Name -eq 'staging') { 2 } else { 3 } } }, Name)
    $found = $null; $listed = @()
    foreach ($folder in $folders) {
        $actual = Get-BuildHash $folder.FullName $binaries
        $listed += "$($folder.Name):$actual"
        if (-not $found -and $actual -eq $hash) { $found = $folder }
    }
    if (-not $found) { throw "No folder matches manifest ${label}: $($listed -join ', ')" }
    $current = Join-Path $root 'current'
    if ($found.Name -ne 'current') {
        if (Test-Path -LiteralPath $current) { Move-Retry $current (Join-Path $root "failed-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff'))") }
        Move-Retry $found.FullName $current
    }
    foreach ($folder in @(Get-ChildItem -LiteralPath $root -Directory)) { if ($folder.Name -ne 'current') { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } }
}
function Test-PinFile([hashtable] $pin, [string] $path) {
    # The size is checked first, because it is free and a multi-gigabyte hash is not.
    if ($null -ne $pin.Size) {
        $length = (Get-Item -LiteralPath $path).Length
        if ($length -ne [long] $pin.Size) { throw "Size mismatch for $($pin.Name): expected $($pin.Size), actual $length" }
    }
    $actual = Get-Hash $path
    if ($actual -ne $pin.Hash) { throw "Checksum mismatch for $($pin.Name): expected $($pin.Hash), actual $actual" }
}
function Get-Pin([hashtable] $pin, [string] $root) {
    $path = Join-Path $root $pin.Name; $part = "$path.part"
    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    if (Test-Path -LiteralPath $path) { Test-PinFile $pin $path }
    else {
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
        try {
            & $DownloadAction $pin.Url $part
            Test-PinFile $pin $part
            Move-Item -LiteralPath $part -Destination $path
        } catch { if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }; throw }
    }
    $path
}
function Make-Yaml {
    $lines = @("healthCheckTimeout: $($config.HealthCheckTimeout)", "startPort: $($config.StartPort)", 'models:')
    foreach ($role in $modelRoles) {
        $model = $config.Models[$role]
        $serverPath = (Join-Path $llamaRoot 'current/llama-server.exe').Replace('\', '/')
        $modelPath = (Join-Path $ModelRoot $model.Name).Replace('\', '/')
        $flags = if ($model.Flags) { " $($model.Flags)" } else { '' }
        $placement = if ($model.Device -eq 'card') { '-ngl 99 --fit off' } else { '--device none -ngl 0' }
        $cmd = "$serverPath --host 127.0.0.1 --port `${PORT} --model $modelPath --ctx-size $($model.Context) -np 1 $placement$flags"
        $lines += "  ${role}:"; $lines += "    cmd: '$cmd'"; $lines += "    ttl: $($model.Ttl)"; $lines += "    concurrencyLimit: $($model.ConcurrencyLimit)"
    }
    foreach ($name in @($config.Services.Keys | Sort-Object)) {
        $definition = $config.Services[$name]
        $python = (Join-Path $pythonRoot 'current/python.exe').Replace('\', '/')
        $main = (Join-Path $servicesFolder 'workstation/wms_services/__main__.py').Replace('\', '/')
        $packages = (Join-Path $PyRoot $envNames[$name]).Replace('\', '/')
        $cmd = "$python -B -I $main --service $name --packages $packages --hf-home $($HfRoot.Replace('\', '/')) --nltk-data $($NltkRoot.Replace('\', '/')) --port `${PORT}"
        $lines += "  ${name}:"; $lines += "    cmd: '$cmd'"; $lines += '    proxy: http://127.0.0.1:${PORT}'; $lines += "    ttl: $($definition.Ttl)"; $lines += "    concurrencyLimit: $($definition.ConcurrencyLimit)"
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

$separator = [IO.Path]::DirectorySeparatorChar
$DestinationRoot = [IO.Path]::GetFullPath($DestinationRoot).TrimEnd($separator)
$ModelRoot = [IO.Path]::GetFullPath($ModelRoot).TrimEnd($separator)
$CacheRoot = [IO.Path]::GetFullPath($CacheRoot).TrimEnd($separator)
$PyRoot = [IO.Path]::GetFullPath($PyRoot).TrimEnd($separator)
$HfRoot = [IO.Path]::GetFullPath($HfRoot).TrimEnd($separator)
$NltkRoot = [IO.Path]::GetFullPath($NltkRoot).TrimEnd($separator)
$ServicesSource = [IO.Path]::GetFullPath($ServicesSource).TrimEnd($separator)
# These roots go into the single-quoted cmd lines of config.yaml, which llama-swap splits on spaces, so a space or a quote would break a command.
foreach ($name in @('DestinationRoot', 'PyRoot', 'HfRoot', 'NltkRoot')) {
    $value = Get-Variable -Name $name -ValueOnly
    if ($value -match '[\s''"]') { throw "$name must not contain a space or a quote: $value" }
}
$manifestPath = Join-Path $DestinationRoot 'install-manifest.json'
$llamaRoot = Join-Path $DestinationRoot 'bin/llama.cpp'
$pythonRoot = Join-Path $DestinationRoot 'bin/python'
$servicesRoot = Join-Path $DestinationRoot 'services'
$pythonBinaries = @('python.exe', 'python312.dll')
$config = Import-PowerShellDataFile -LiteralPath $ConfigPath
$modelRoles = @($config.Models.Keys | Sort-Object)
$serviceNames = @($config.Services.Keys | Sort-Object)
if ($Uninstall) {
    $dest = $DestinationRoot + $separator
    foreach ($root in @($ModelRoot, $CacheRoot, $PyRoot, $HfRoot, $NltkRoot)) {
        $protected = $root + $separator
        if ($DestinationRoot -eq $root -or $dest.StartsWith($protected, [StringComparison]::OrdinalIgnoreCase) -or $protected.StartsWith($dest, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe uninstall destination: $DestinationRoot" }
    }
    if ($DestinationRoot -eq [IO.Path]::GetPathRoot($DestinationRoot) -or -not (Test-Path -LiteralPath $manifestPath)) { throw "Unsafe uninstall destination: $DestinationRoot" }
    Sync-Serve -ForUninstall
    if ((& $ServiceQueryAction $service) -ne 'Absent') { Stop-ManagedService $llamaRoot; & $RemoveAction $service }
    Remove-Item -LiteralPath $DestinationRoot -Recurse -Force
    return
}

foreach ($role in $modelRoles) {
    $device = [string] $config.Models[$role].Device
    if ($device -cnotin @('card', 'processor')) { throw "Models.$role.Device must be card or processor: $device" }
    $check = [string] $config.Models[$role].Check
    if ($check -cnotin @('embedding', 'rerank', 'chat')) { throw "Models.$role.Check must be embedding, rerank or chat: $check" }
}
$memberCounts = @{}
foreach ($name in @($modelRoles) + @($serviceNames)) { $memberCounts[$name] = 0 }
foreach ($groupName in @($config.Groups.Keys | Sort-Object)) {
    foreach ($name in $config.Groups[$groupName].Members) {
        if (-not $memberCounts.ContainsKey($name)) { throw "$groupName lists $name, which is no model or service" }
        $memberCounts[$name]++
    }
}
foreach ($name in @($memberCounts.Keys | Sort-Object)) {
    if ($memberCounts[$name] -ne 1) { throw "$name must be in exactly one group" }
}

# Every download is fetched and checked before anything is built, so a bad pin changes nothing on disk outside the cache and the data roots.
$pinPaths = @{}
foreach ($name in @('WinSW', 'Swap', 'Llama', 'Cudart', 'Python')) { $pinPaths[$name] = Get-Pin $config.Downloads[$name] $CacheRoot }
$dataHashes = @{}
$sourcePaths = [ordered]@{}
$nltkPaths = [ordered]@{}
foreach ($name in $serviceNames) {
    $definition = $config.Services[$name]
    $hashes = @()
    # foreach over a missing list runs no times, where @(...) of it would run once with nothing.
    foreach ($file in $definition.HfFiles) {
        $repo = Join-Path $HfRoot "hub/models--$($file.Repo.Replace('/', '--'))"
        $snapshot = Join-Path $repo "snapshots/$($file.Commit)"
        $null = Get-Pin @{ Name = $file.Path; Url = "https://huggingface.co/$($file.Repo)/resolve/$($file.Commit)/$($file.Path)"; Size = $file.Size; Hash = $file.Hash } $snapshot
        # refs\main names the snapshot the libraries load when they run offline.
        $ref = Join-Path $repo 'refs/main'
        if (-not (Test-Path -LiteralPath $ref) -or [IO.File]::ReadAllText($ref) -ne $file.Commit) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $ref) -Force | Out-Null
            [IO.File]::WriteAllText($ref, $file.Commit, [Text.UTF8Encoding]::new($false))
        }
        $hashes += $file.Hash
    }
    foreach ($source in $definition.Sources) {
        $sourcePaths["$name/$($source.Name)"] = Get-Pin $source (Join-Path $CacheRoot $name)
        $hashes += $source.Hash
    }
    if ($definition.Nltk) {
        $nltkPaths[$name] = Get-Pin $definition.Nltk $CacheRoot
        $hashes += $definition.Nltk.Hash
    }
    $dataHashes[$name] = Get-TextSha ($hashes -join "`n")
}
foreach ($role in $modelRoles) {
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
$liveYaml = Join-Path $DestinationRoot 'config.yaml'
$liveXml = Join-Path $DestinationRoot "$service.xml"
$previousYaml = "$liveYaml.previous"
$previousXml = "$liveXml.previous"
if ($manifest) {
    # A run that stopped part way leaves folders and files the manifest does not describe; they are put back before anything new is built.
    $llamaFolders = @(Get-ChildItem -LiteralPath $llamaRoot -Directory -ErrorAction SilentlyContinue)
    $pythonFolders = @(Get-ChildItem -LiteralPath $pythonRoot -Directory -ErrorAction SilentlyContinue)
    $wipeLlama = -not $manifest.LlamaServerHash -and $llamaFolders.Count -gt 0
    $repairLlama = [bool] $manifest.LlamaServerHash -and $llamaFolders.Count -gt 0 -and (-not (Test-Path -LiteralPath (Join-Path $llamaRoot 'current')) -or @($llamaFolders | Where-Object Name -ne 'current').Count -gt 0)
    $wipePython = -not $manifest.PythonHash -and $pythonFolders.Count -gt 0
    $repairPython = [bool] $manifest.PythonHash -and $pythonFolders.Count -gt 0 -and (-not (Test-Path -LiteralPath (Join-Path $pythonRoot 'current')) -or @($pythonFolders | Where-Object Name -ne 'current').Count -gt 0)
    $repairConfig = $manifest.State -ne 'complete' -and (Test-Path -LiteralPath $previousYaml)
    if ($wipeLlama -or $repairLlama -or $wipePython -or $repairPython -or $repairConfig) {
        Stop-ManagedService $llamaRoot
        if ($wipeLlama) { foreach ($folder in $llamaFolders) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } }
        if ($wipePython) { foreach ($folder in $pythonFolders) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } }
        if ($repairLlama) { Restore-Folder $llamaRoot @('llama-server.exe') $manifest.LlamaServerHash "build $($manifest.LlamaBuild)" }
        if ($repairPython) { Restore-Folder $pythonRoot $pythonBinaries $manifest.PythonHash "Python $($manifest.PythonVersion)" }
        if ($repairConfig) {
            Copy-Item -LiteralPath $previousYaml -Destination $liveYaml -Force
            if (Test-Path -LiteralPath $previousXml) { Copy-Item -LiteralPath $previousXml -Destination $liveXml -Force }
        }
        if ($repairLlama -or $repairPython -or $repairConfig) {
            & $StartAction $service
            try {
                if ($repairLlama) { Test-Version (Join-Path $llamaRoot 'current/llama-server.exe') $manifest.LlamaBuild }
                if ($repairLlama -or $repairConfig) { Test-Embedding }
                if ($repairPython) { Test-PythonVersion (Join-Path $pythonRoot 'current/python.exe') $manifest.PythonVersion }
                if ($repairConfig -and $manifest.ServicesHash) {
                    foreach ($name in $serviceNames) { & $ServiceCheckAction $name "http://127.0.0.1:$($config.ListenPort)" ([int] $config.HealthCheckTimeout + 30) $true }
                }
            } catch { throw "The restored build did not serve: $_" }
        }
    }
}

# The services folder is named by a hash of every file it holds, each with its path and length, so any change to the code or to MiniCheck's sources makes a new folder.
$serviceFiles = [Collections.Generic.List[object]]::new()
foreach ($file in @(Get-ChildItem -LiteralPath $ServicesSource -Recurse -File)) {
    $relative = [IO.Path]::GetRelativePath($ServicesSource, $file.FullName).Replace('\', '/')
    # Bytecode caches are not part of the code; they are neither hashed nor copied.
    if (@($relative.Split('/')) -contains '__pycache__') { continue }
    $serviceFiles.Add([pscustomobject]@{ Relative = "workstation/wms_services/$relative"; Path = $file.FullName })
}
foreach ($key in $sourcePaths.Keys) { $serviceFiles.Add([pscustomobject]@{ Relative = $key; Path = $sourcePaths[$key] }) }
# Ordinal order is the same on every machine and in every culture, so the hash is too.
$sortedFiles = $serviceFiles.ToArray()
[Array]::Sort([string[]] @($sortedFiles | ForEach-Object Relative), $sortedFiles, [StringComparer]::Ordinal)
$incremental = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
foreach ($entry in $sortedFiles) {
    $bytes = [IO.File]::ReadAllBytes($entry.Path)
    $incremental.AppendData([Text.Encoding]::UTF8.GetBytes("$($entry.Relative)`n$($bytes.Length)`n"))
    $incremental.AppendData($bytes)
}
$servicesHash = [Convert]::ToHexString($incremental.GetHashAndReset()).ToLowerInvariant().Substring(0, 12)
$incremental.Dispose()
$servicesFolder = Join-Path $servicesRoot $servicesHash

# Each environment is named by its lock file and the Python build, so either change builds a new one beside the old.
$envNames = [ordered]@{}
$locks = @{}
foreach ($name in $serviceNames) {
    $locks[$name] = Join-Path (Split-Path -Parent $ConfigPath) ($config.Services[$name].Lock -replace '[\\/]', $separator)
    $lockText = [IO.File]::ReadAllText($locks[$name]).Replace("`r`n", "`n")
    $envNames[$name] = "$name-$((Get-TextSha ($lockText + $config.Downloads.Python.Hash)).Substring(0, 12))"
}

$yaml = Make-Yaml; $xml = Make-Xml
$yamlHash = Get-TextSha $yaml
$xmlHash = Get-TextSha $xml
$pins = @{}
foreach ($key in @('WinSW', 'Swap', 'Llama', 'Cudart', 'Python')) { $pins[$key] = @{ Name = $config.Downloads[$key].Name; Hash = $config.Downloads[$key].Hash } }
foreach ($key in $modelRoles) { $pins[$key] = @{ Name = $config.Models[$key].Name; Hash = $config.Models[$key].Hash } }
foreach ($name in $serviceNames) { $pins["$name-data"] = @{ Name = "$name-data"; Hash = $dataHashes[$name] } }
$currentPath = Join-Path $llamaRoot 'current'
$pythonCurrent = Join-Path $pythonRoot 'current'
$newLlama = -not $manifest -or -not $manifest.LlamaServerHash -or $manifest.Pins.Llama.Hash -ne $pins.Llama.Hash
$newPython = -not $manifest -or -not $manifest.PythonHash -or $manifest.Pins.Python.Hash -ne $pins.Python.Hash -or -not (Test-Path -LiteralPath (Join-Path $pythonCurrent 'python.exe'))
$newSwap = -not $manifest -or $manifest.Pins.Swap.Hash -ne $pins.Swap.Hash
$newWinSW = -not $manifest -or $manifest.Pins.WinSW.Hash -ne $pins.WinSW.Hash
$newConfig = -not $manifest -or $manifest.ConfigHash -ne $yamlHash -or -not (Test-Path -LiteralPath $liveYaml) -or (Get-Hash $liveYaml) -ne $yamlHash
$newXml = -not $manifest -or $manifest.XmlHash -ne $xmlHash -or -not (Test-Path -LiteralPath $liveXml) -or (Get-Hash $liveXml) -ne $xmlHash
$pinChange = -not $manifest -or @($pins.Keys | Where-Object { $manifest.Pins.$_.Hash -ne $pins[$_].Hash }).Count -gt 0
$envBuild = @($serviceNames | Where-Object { -not (Test-Path -LiteralPath (Join-Path (Join-Path $PyRoot $envNames[$_]) '.complete')) }).Count -gt 0
$servicesBuild = -not (Test-Path -LiteralPath (Join-Path $servicesFolder '.complete'))
$nltkMissing = @($nltkPaths.Keys | Where-Object { -not (Test-Path -LiteralPath (Join-Path $NltkRoot "tokenizers/$([IO.Path]::GetFileNameWithoutExtension($config.Services[$_].Nltk.Name))")) }).Count -gt 0
$envChange = -not $manifest -or @($serviceNames | Where-Object { $manifest.Envs.$_ -ne $envNames[$_] }).Count -gt 0
$dataChange = -not $manifest -or @($serviceNames | Where-Object { $manifest.Pins."$_-data".Hash -ne $pins["$_-data"].Hash }).Count -gt 0
# The services are checked over HTTP whenever anything they load changed: Python, their code, an environment or a model file.
$runRoleChecks = $newLlama -or $newConfig
$runServiceChecks = $runRoleChecks -or $newPython -or $manifest.ServicesHash -ne $servicesHash -or $envChange -or $dataChange -or $envBuild -or $servicesBuild
if ($manifest -and $manifest.State -eq 'complete' -and -not ($pinChange -or $newConfig -or $newXml -or $newPython -or $runServiceChecks -or $nltkMissing)) { Sync-Serve; 'No changes required.'; return }

foreach ($root in @($DestinationRoot, $PyRoot, $HfRoot, $NltkRoot)) {
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    & $PermissionsAction $root @('SYSTEM:FullControl', 'Administrators:FullControl', 'Users:Read', 'Inheritance:Disabled')
}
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
$stagedPythonHash = $null
$pythonStaging = Join-Path $pythonRoot 'staging'
if ($newPython) {
    # The install_only archive holds a top-level python folder, which becomes bin\python\staging.
    $extractFolder = Join-Path $pythonRoot 'staging.extract'
    foreach ($folder in @($pythonStaging, $extractFolder)) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force } }
    & $ExtractAction $pinPaths.Python $extractFolder
    if (-not (Test-Path -LiteralPath (Join-Path $extractFolder 'python/python.exe'))) { throw 'Missing staged file python.exe' }
    Move-Item -LiteralPath (Join-Path $extractFolder 'python') -Destination $pythonStaging
    Remove-Item -LiteralPath $extractFolder -Recurse -Force
    Test-PythonVersion (Join-Path $pythonStaging 'python.exe') $config.Downloads.Python.Version
    $stagedPythonHash = Get-BuildHash $pythonStaging $pythonBinaries
}
$pythonExe = if ($newPython) { Join-Path $pythonStaging 'python.exe' } else { Join-Path $pythonCurrent 'python.exe' }
$wheels = Join-Path $CacheRoot 'wheels'
foreach ($name in $serviceNames) {
    $final = Join-Path $PyRoot $envNames[$name]
    if (Test-Path -LiteralPath (Join-Path $final '.complete')) { continue }
    $partial = "$final.partial"
    foreach ($folder in @($final, $partial)) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force } }
    & $PipAction $pythonExe @('download', '--only-binary', ':all:', '--require-hashes', '--no-deps', '-r', $locks[$name], '-d', $wheels, '--extra-index-url', 'https://download.pytorch.org/whl/cu128')
    & $PipAction $pythonExe @('install', '--no-index', '--find-links', $wheels, '--require-hashes', '--no-deps', '--only-binary', ':all:', '--target', $partial, '-r', $locks[$name])
    [IO.File]::WriteAllText((Join-Path $partial '.complete'), '')
    Move-Retry $partial $final
}
if ($servicesBuild) {
    $partial = "$servicesFolder.partial"
    foreach ($folder in @($servicesFolder, $partial)) { if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force } }
    foreach ($entry in $sortedFiles) {
        $target = Join-Path $partial ($entry.Relative -replace '/', $separator)
        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
        Copy-Item -LiteralPath $entry.Path -Destination $target -Force
    }
    [IO.File]::WriteAllText((Join-Path $partial '.complete'), '')
    Move-Retry $partial $servicesFolder
}
$tokenizers = Join-Path $NltkRoot 'tokenizers'
foreach ($name in $nltkPaths.Keys) {
    $package = [IO.Path]::GetFileNameWithoutExtension($config.Services[$name].Nltk.Name)
    $packagePath = Join-Path $tokenizers $package
    if (-not (Test-Path -LiteralPath $packagePath)) {
        # The archive holds a top-level folder of the package's name, so it is unpacked beside its final place and moved in whole.
        $extractFolder = Join-Path $tokenizers ".$package.partial"
        if (Test-Path -LiteralPath $extractFolder) { Remove-Item -LiteralPath $extractFolder -Recurse -Force }
        & $ExtractAction $nltkPaths[$name] $extractFolder
        if (-not (Test-Path -LiteralPath (Join-Path $extractFolder $package))) { throw "Missing $package in $($config.Services[$name].Nltk.Name)" }
        Move-Item -LiteralPath (Join-Path $extractFolder $package) -Destination $packagePath
        Remove-Item -LiteralPath $extractFolder -Recurse -Force
    }
    # MiniCheck looks for tokenizers\punkt and downloads it when missing; an empty folder satisfies the lookup, and punkt_tab is what is read.
    New-Item -ItemType Directory -Path (Join-Path $tokenizers 'punkt') -Force | Out-Null
}
foreach ($name in $serviceNames) {
    $arguments = @('-B', '-I', (Join-Path $servicesFolder 'workstation/wms_services/__main__.py'), '--service', $name, '--packages', (Join-Path $PyRoot $envNames[$name]), '--hf-home', $HfRoot, '--nltk-data', $NltkRoot, '--check')
    $result = & $PythonCheckAction $pythonExe $arguments
    if ($result.ExitCode -ne 0) { throw "The --check of $name failed with exit $($result.ExitCode): $($result.Output)" }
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
# The working configuration is kept only from a complete install, so a run that failed earlier never overwrites the last good copy.
if ($manifest -and $manifest.State -eq 'complete' -and (Test-Path -LiteralPath $liveYaml) -and (Test-Path -LiteralPath $liveXml)) {
    Copy-Item -LiteralPath $liveYaml -Destination $previousYaml -Force
    Copy-Item -LiteralPath $liveXml -Destination $previousXml -Force
}
if (-not $manifest) { $manifest = [pscustomobject]@{ State = 'partial'; Pins = @{}; LlamaBuild = $null; LlamaServerHash = $null; StagedServerHash = $stagedHash; SwapFolder = $null; XmlHash = $null; ConfigHash = $null } }
$manifest.State = 'partial'; Set-Field $manifest 'StagedServerHash' $stagedHash; Set-Field $manifest 'StagedPythonHash' $stagedPythonHash
Save-Manifest $manifest
$registered = (& $ServiceQueryAction $service) -ne 'Absent'
$stopped = $false; $llamaSwapped = $false; $pythonSwapped = $false
$baseUrl = "http://127.0.0.1:$($config.ListenPort)"
$checkTimeout = [int] $config.HealthCheckTimeout + 30
try {
    if ($registered) { Stop-ManagedService $llamaRoot; $stopped = $true }
    if ($newLlama) {
        $llamaSwapped = $true
        $previous = Join-Path $llamaRoot 'previous'
        if (Test-Path -LiteralPath $currentPath) { Move-Retry $currentPath $previous }
        Move-Retry (Join-Path $llamaRoot 'staging') $currentPath
    }
    if ($newPython) {
        $pythonSwapped = $true
        $previous = Join-Path $pythonRoot 'previous'
        if (Test-Path -LiteralPath $pythonCurrent) { Move-Retry $pythonCurrent $previous }
        Move-Retry $pythonStaging $pythonCurrent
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
    if ($newLlama) { Test-Version (Join-Path $currentPath 'llama-server.exe') $config.Downloads.Llama.Version }
    if ($runRoleChecks) {
        Test-Embedding
        foreach ($role in $modelRoles) { if ($role -ne 'embed') { Test-Role $role } }
    }
    if ($runServiceChecks) { foreach ($name in $serviceNames) { & $ServiceCheckAction $name $baseUrl $checkTimeout $false } }
} catch {
    $failure = $_
    if ($stopped) {
        # The service was running before this run, so the last good install is put back and must serve again.
        try {
            Stop-ManagedService $llamaRoot
            if ($llamaSwapped -and $manifest.LlamaServerHash) { Restore-Folder $llamaRoot @('llama-server.exe') $manifest.LlamaServerHash "build $($manifest.LlamaBuild)" }
            if ($pythonSwapped -and $manifest.PythonHash) { Restore-Folder $pythonRoot $pythonBinaries $manifest.PythonHash "Python $($manifest.PythonVersion)" }
            if ((Test-Path -LiteralPath $previousYaml) -and (Test-Path -LiteralPath $previousXml)) {
                Copy-Item -LiteralPath $previousYaml -Destination $liveYaml -Force
                Copy-Item -LiteralPath $previousXml -Destination $liveXml -Force
            }
            & $StartAction $service
            Test-Embedding
            if ($manifest.ServicesHash) { foreach ($name in $serviceNames) { & $ServiceCheckAction $name $baseUrl $checkTimeout $true } }
        } catch { throw "The restored install did not serve: $_" }
    }
    throw $failure
}
$manifest.Pins = $pins
if ($newLlama) { $manifest.LlamaBuild = $config.Downloads.Llama.Version; $manifest.LlamaServerHash = $stagedHash }
if ($newPython) { Set-Field $manifest 'PythonVersion' $config.Downloads.Python.Version; Set-Field $manifest 'PythonHash' $stagedPythonHash }
$manifest.StagedServerHash = $null; $manifest.StagedPythonHash = $null; $manifest.SwapFolder = "bin/llama-swap/$($config.Downloads.Swap.Version)"
Set-Field $manifest 'ServicesHash' $servicesHash; Set-Field $manifest 'Envs' $envNames
$manifest.XmlHash = $xmlHash; $manifest.ConfigHash = $yamlHash; $manifest.State = 'complete'
Save-Manifest $manifest
foreach ($path in @((Join-Path $llamaRoot 'previous'), (Join-Path $pythonRoot 'previous'))) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
foreach ($path in @($previousYaml, $previousXml)) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force } }
# Only folders with the installer's own names are cleaned up, so anything else placed in these roots is left alone.
$envPattern = '^(' + (@($serviceNames | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')-[0-9a-f]{12}(\.partial)?$'
foreach ($folder in @(Get-ChildItem -LiteralPath $PyRoot -Directory)) { if ($folder.Name -cmatch $envPattern -and $folder.Name -notin @($envNames.Values)) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } }
foreach ($folder in @(Get-ChildItem -LiteralPath $servicesRoot -Directory)) { if ($folder.Name -cmatch '^[0-9a-f]{12}(\.partial)?$' -and $folder.Name -ne $servicesHash) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } }
if ($newSwap) { foreach ($folder in @(Get-ChildItem -LiteralPath (Join-Path $DestinationRoot 'bin/llama-swap') -Directory)) { if ($folder.Name -ne $config.Downloads.Swap.Version) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force } } }
Sync-Serve
