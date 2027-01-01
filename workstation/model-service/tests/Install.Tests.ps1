BeforeAll {
$script:FakeTailscaleLogs = [Collections.Generic.HashSet[string]]::new()
$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'install.ps1'

function New-ModelFixture {
    param([string] $CaseRoot)
    $destination = Join-Path $CaseRoot 'destination'
    $models = Join-Path $CaseRoot 'models'
    $cache = Join-Path $CaseRoot 'cache'
    New-Item -ItemType Directory -Path $models, $cache -Force | Out-Null
    $downloads = @{
        WinSW = @{ Name = 'WinSW-x64.exe'; Url = 'https://example.invalid/winsw'; Version = 'v2.14.0'; Content = 'winsw-v2.14.0' }
        Swap = @{ Name = 'llama-swap_276_windows_amd64.zip'; Url = 'https://example.invalid/swap'; Version = 'v276'; Content = 'swap-v276' }
        Llama = @{ Name = 'llama-b12451-bin-win-cuda-13.5-x64.zip'; Url = 'https://example.invalid/llama'; Version = 'b12451'; Content = 'llama-b12451' }
        Cudart = @{ Name = 'cudart-llama-bin-win-cuda-13.5-x64.zip'; Url = 'https://example.invalid/cudart'; Version = 'b12451'; Content = 'cudart-b12451' }
        Python = @{ Name = 'cpython-3.12.16+20261215-x86_64-pc-windows-msvc-install_only.tar.gz'; Url = 'https://example.invalid/python'; Version = '3.12.16'; Content = 'python-3.12.16' }
    }
    $modelData = @{
        embed = @{ Name = 'Qwen3-Embedding-0.6B-Q8_0.gguf'; Url = 'https://example.invalid/embed'; Context = 2048; Flags = '--embedding --pooling last'; Content = 'embed-model' }
        rerank = @{ Name = 'qwen3-reranker-0.6b-q8_0.gguf'; Url = 'https://example.invalid/rerank'; Context = 2048; Flags = '--rerank'; Content = 'rerank-model' }
        gen = @{ Name = 'Qwen3-4B-Q4_K_M.gguf'; Url = 'https://example.invalid/gen'; Context = 4096; Flags = ''; Content = 'gen-model' }
    }
    foreach ($pin in $downloads.Values) {
        $path = Join-Path $cache $pin.Name
        [IO.File]::WriteAllText($path, $pin.Content)
        $pin.Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $null = $pin.Remove('Content')
    }
    foreach ($model in $modelData.Values) {
        $path = Join-Path $models $model.Name
        [IO.File]::WriteAllText($path, $model.Content)
        $model.Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $null = $model.Remove('Content')
        $model.Ttl = 600
        $model.ConcurrencyLimit = 10
        $model.Device = if ($model.Name -like '*Embedding*') { 'processor' } else { 'card' }
        $model.Check = if ($model.Name -like '*Embedding*') { 'embedding' } elseif ($model.Name -like '*reranker*') { 'rerank' } else { 'chat' }
    }
    $pyRoot = Join-Path $CaseRoot 'py'
    $hfRoot = Join-Path $CaseRoot 'hf'
    $nltkRoot = Join-Path $CaseRoot 'nltk'
    $servicesSource = Join-Path $CaseRoot 'services-src'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/wms_services') -Destination $servicesSource -Recurse
    New-Item -ItemType Directory -Path (Join-Path $CaseRoot 'requirements') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $CaseRoot 'requirements/gliner.txt'), "gliner==0.2.26 \`n    --hash=sha256:aaaa`n")
    [IO.File]::WriteAllText((Join-Path $CaseRoot 'requirements/minicheck.txt'), "transformers==4.57.6 \`n    --hash=sha256:bbbb`n")
    $pythonPin = $downloads.Python
    $pythonPin.Size = (Get-Item -LiteralPath (Join-Path $cache $pythonPin.Name)).Length
    $dataStore = @{}
    $nltk = New-DataPin $dataStore 'https://example.invalid/punkt_tab.zip' 'punkt-tab-zip'
    $nltk.Name = 'punkt_tab.zip'
    $services = [ordered]@{
        gliner = @{ Lock = 'requirements/gliner.txt'; Ttl = 600; ConcurrencyLimit = 10; HfFiles = @(
                (New-HfFile $dataStore 'urchade/gliner_multi-v2.1' '443d26d654e0324125a96bebd8e796c14ff2efe6' 'gliner_config.json'),
                (New-HfFile $dataStore 'urchade/gliner_multi-v2.1' '443d26d654e0324125a96bebd8e796c14ff2efe6' 'model.safetensors'),
                (New-HfFile $dataStore 'microsoft/mdeberta-v3-base' 'a0484667b22365f84929a935b5e50a51f71f159d' 'config.json')) }
        minicheck = @{ Lock = 'requirements/minicheck.txt'; Ttl = 600; ConcurrencyLimit = 10; HfFiles = @(
                (New-HfFile $dataStore 'lytang/MiniCheck-Flan-T5-Large' 'c3f6482d13e7cc81748e853723befc286f29d949' 'model.safetensors'),
                (New-HfFile $dataStore 'lytang/MiniCheck-Flan-T5-Large' 'c3f6482d13e7cc81748e853723befc286f29d949' 'config.json'))
            Sources = @((New-SourceFile $dataStore '__init__.py'), (New-SourceFile $dataStore 'inference.py'), (New-SourceFile $dataStore 'utils.py')); Nltk = $nltk }
    }
    $config = @{ Downloads = $downloads; Models = $modelData; Groups = @{ card = @{ Swap = $true; Exclusive = $false; Persistent = $false; Members = @('rerank', 'gen', 'gliner', 'minicheck') }; processor = @{ Swap = $false; Exclusive = $false; Persistent = $true; Members = @('embed') } }; Services = $services; HealthCheckTimeout = 300; ListenPort = 8410; StartPort = 5800 }
    $configPath = Join-Path $CaseRoot 'config.psd1'
    Write-FixtureConfig $configPath $config
    $state = @{ Events = [Collections.Generic.List[string]]::new(); ManifestPath = (Join-Path $destination 'install-manifest.json'); LlamaRoot = (Join-Path $destination 'bin/llama.cpp'); FoldersAtEmbed = @(); Service = 'Absent'; FailEmbed = $false; BadVector = $false; FailValidate = $false; FailVersion = $false; FailRestoreVersion = $false; RenameFailures = @{}; EmbedCalls = 0; EmbedResponses = [Collections.Generic.Queue[object]]::new(); RoleResponses = @{}; RoleCalls = [Collections.Generic.List[object]]::new(); Downloaded = @(); DownloadPaths = @(); ServeResponses = [Collections.Generic.Queue[object]]::new(); Destination = $destination; DataStore = $dataStore; DataDownloaded = @(); WrongContent = @{}; FailPip = $false; FailPyVersion = $false; FailPrecheck = $false; ServiceCheckFailures = @{}; PrecheckArgs = @{}; RulesByPath = @{}; PreviousAtStop = [Collections.Generic.List[string]]::new(); ServiceCheckCalls = [Collections.Generic.List[string]]::new(); XmlAtStart = [Collections.Generic.List[string]]::new() }
    $global:state = $state
    $actions = @{
        DestinationRoot = $destination; ModelRoot = $models; CacheRoot = $cache; ConfigPath = $configPath
        PyRoot = $pyRoot; HfRoot = $hfRoot; NltkRoot = $nltkRoot; ServicesSource = $servicesSource
        AdministratorCheck = { $true }
        DownloadAction = { param($url, $path) $state.Events.Add("download:$url"); if ($state.DataStore.ContainsKey($url)) { $state.DataDownloaded += $url; $content = if ($state.WrongContent.ContainsKey($url)) { $state.WrongContent[$url] } else { $state.DataStore[$url] }; [IO.File]::WriteAllText($path, $content); return }; $state.Downloaded += $url; $state.DownloadPaths += $path; [IO.File]::WriteAllText($path, 'downloaded-wrong') }
        HashAction = { param($path) $state.Events.Add("hash:$(Split-Path -Leaf $path)"); (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
        ExtractAction = {
            param($source, $target)
            $state.Events.Add("extract:$(Split-Path -Leaf $source):$target")
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            switch -Wildcard (Split-Path -Leaf $source) {
                'llama-swap*' { [IO.File]::WriteAllText((Join-Path $target 'llama-swap.exe'), 'swap-exe') }
                'llama-b*' { [IO.File]::WriteAllText((Join-Path $target 'llama-server.exe'), [IO.File]::ReadAllText($source)) }
                'cpython-*' { $python = Join-Path $target 'python'; New-Item -ItemType Directory -Path $python -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $python 'python.exe'), [IO.File]::ReadAllText($source)); [IO.File]::WriteAllText((Join-Path $python 'python312.dll'), 'python-dll') }
                'punkt_tab*' { $english = Join-Path $target 'punkt_tab/english'; New-Item -ItemType Directory -Path $english -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $english 'collocations.tab'), 'punkt') }
                'cudart-*' { foreach ($name in @('cudart64_13.dll', 'cublas64_13.dll', 'cublasLt64_13.dll')) { [IO.File]::WriteAllText((Join-Path $target $name), $name) } }
            }
        }
        ValidateAction = { param($binary, $path) $state.Events.Add('validate'); if (-not (Test-Path -LiteralPath $binary)) { throw 'validation binary missing' }; if ($state.FailValidate) { throw 'config invalid' }; 'config is valid: 3 model(s), 0 peer(s)' }
        ServiceQueryAction = { param($name) $state.Events.Add("query:$name"); $state.Service }
        RegisterAction = { param($name, $path) $state.Events.Add("register:$name"); $state.Service = 'Stopped' }
        StartAction = { param($name) $state.Events.Add("start:$name"); $xml = Join-Path $state.Destination 'wms-llama-swap.xml'; $state.XmlAtStart.Add($(if (Test-Path -LiteralPath $xml) { [IO.File]::ReadAllText($xml) } else { '<none>' })); $state.Service = 'Running' }
        StopAction = { param($name) $state.Events.Add("stop:$name"); $previous = Join-Path $state.Destination 'config.yaml.previous'; $state.PreviousAtStop.Add($(if (Test-Path -LiteralPath $previous) { [IO.File]::ReadAllText($previous) } else { '<none>' })); $manifestState = if (Test-Path $state.ManifestPath) { (Get-Content $state.ManifestPath -Raw | ConvertFrom-Json).State } else { 'missing' }; $state.Events.Add("manifest-at-stop:$manifestState"); $state.Service = 'Stopped' }
        RemoveAction = { param($name) $state.Events.Add("remove:$name"); $state.Service = 'Absent' }
        ProcessQueryAction = { param($path) @() }
        VersionAction = { param($path) $state.Events.Add("version:$path"); if ($state.FailVersion) { throw 'version failed' }; $content = [IO.File]::ReadAllText($path); if ($state.FailRestoreVersion -and $path -like '*current*' -and $content -eq 'llama-b12451') { throw 'restored version failed' }; $build = if ($content -match 'b(\d+)') { $Matches[1] } else { '12451' }; @{ ExitCode = 0; StandardError = "version: 1.0.0-dev (build $build, commit test)" } }
        EmbedCheckAction = { param($uri, $timeout) $state.Events.Add('embed'); $state.FoldersAtEmbed = @(Get-ChildItem $state.LlamaRoot -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name); $state.EmbedCalls++; if ($state.EmbedResponses.Count) { return $state.EmbedResponses.Dequeue() }; if ($state.FailEmbed) { return @{ StatusCode = 503; Vector = @() } }; if ($state.BadVector) { return @{ StatusCode = 200; Vector = @(1, 2) } }; @{ StatusCode = 200; Vector = @(1..1024) } }
        RoleCheckAction = { param($uri, $body, $timeout) $request = $body | ConvertFrom-Json -AsHashtable; $state.Events.Add("role:$($request.model)"); $state.RoleCalls.Add(@{ Uri = $uri; Body = $request; Timeout = $timeout }); if ($state.RoleResponses.ContainsKey($request.model)) { return $state.RoleResponses[$request.model] }; $content = if ($uri -like '*/embeddings') { @{ data = @(@{ embedding = @(1..1024) }) } } elseif ($uri -like '*/rerank') { @{ results = @(@{ index = 1; relevance_score = 0.9 }, @{ index = 0; relevance_score = 0.1 }) } } else { @{ choices = @(@{ message = @{ content = 'ready' } }) } }; @{ StatusCode = 200; Content = ($content | ConvertTo-Json -Depth 8 -Compress) } }
        PermissionsAction = { param($path, $rules) $state.Events.Add("permissions:$path"); $state.Rules = $rules; $state.RulesByPath[$path] = $rules }
        RenameAction = { param($from, $to) $key = "$(Split-Path -Leaf $from)>$(Split-Path -Leaf $to)"; $state.Events.Add("rename:$key"); $manifestState = if (Test-Path $state.ManifestPath) { (Get-Content $state.ManifestPath -Raw | ConvertFrom-Json).State } else { 'missing' }; $state.Events.Add("manifest-at-rename:$manifestState"); if (Test-Path -LiteralPath (Join-Path $from '.complete')) { $state.Events.Add("complete-before-rename:$key") }; if ($state.RenameFailures.ContainsKey($key) -and $state.RenameFailures[$key] -gt 0) { $state.RenameFailures[$key]--; throw "rename $key blocked" }; Move-Item -LiteralPath $from -Destination $to }
        SleepAction = { param($seconds) $state.Events.Add("sleep:$seconds") }
        CopyAction = { param($from, $to) $state.Events.Add('copy:winsw'); Copy-Item -LiteralPath $from -Destination $to -Force }
        ServeStatusAction = { $state.Events.Add('serve:status'); if ($state.ServeResponses.Count) { $next = $state.ServeResponses.Dequeue(); if ($next -is [string]) { throw $next }; return $next }; @{ Installed = $true; Config = @{}; DnsName = 'wsopticon1.tail4cf2f3.ts.net' } }
        ServeSetAction = { param($port, $path, $target) $state.Events.Add($(if ($path -ceq '/') { "serve:set:${port}:$target" } else { "serve:set:${port}:${path}:$target" })); $state.Events.Add("serve:manifest:$((Get-Content $state.ManifestPath -Raw | ConvertFrom-Json).State)") }
        ServeOffAction = { param($port) $state.Events.Add("serve:off:$port") }
        PipAction = { param($python, [string[]] $arguments) $state.Events.Add("pip:$($arguments -join ' ')"); if ($state.FailPip) { throw 'pip failed' }; $index = [Array]::IndexOf($arguments, '--target'); if ($index -ge 0) { New-Item -ItemType Directory -Path $arguments[$index + 1] -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $arguments[$index + 1] 'installed.txt'), 'packages') } }
        PythonCheckAction = {
            param($python, [string[]] $arguments)
            if ($arguments -contains '--check') {
                $service = $arguments[[Array]::IndexOf($arguments, '--service') + 1]
                $state.Events.Add("precheck:$service"); $state.PrecheckArgs[$service] = @($python) + $arguments
                if ($state.FailPrecheck) { return @{ ExitCode = 3; Output = 'load failed' } }
                return @{ ExitCode = 0; Output = 'ok' }
            }
            $state.Events.Add("pyversion:$(Split-Path -Leaf (Split-Path -Parent $python))")
            if ($state.FailPyVersion) { return @{ ExitCode = 1; Output = 'broken' } }
            @{ ExitCode = 0; Output = ([IO.File]::ReadAllText($python) -replace '^python-', '') }
        }
        ServiceCheckAction = { param($name, $baseUrl, $timeout, $once) $state.Events.Add("servicecheck:$name"); $state.ServiceCheckCalls.Add("${name}:${timeout}:$([bool] $once)"); if ($state.ServiceCheckFailures[$name] -gt 0) { $state.ServiceCheckFailures[$name]--; throw "service check $name failed" } }
    }
    @{ Config = $config; ConfigPath = $configPath; Params = $actions; State = $state; Destination = $destination; Models = $models; Cache = $cache; CaseRoot = $CaseRoot; PyRoot = $pyRoot; HfRoot = $hfRoot; NltkRoot = $nltkRoot; ServicesSource = $servicesSource }
}

function ConvertTo-Psd1Literal {
    param($Value)
    if ($null -eq $Value) { return '$null' }
    if ($Value -is [bool]) { return "`$$($Value.ToString().ToLowerInvariant())" }
    if ($Value -is [int] -or $Value -is [long]) { return "$Value" }
    if ($Value -is [string]) { return "'$($Value.Replace("'", "''"))'" }
    if ($Value -is [Collections.IDictionary]) { return '@{ ' + (@(foreach ($key in $Value.Keys) { "'$key' = $(ConvertTo-Psd1Literal $Value[$key])" }) -join '; ') + ' }' }
    if ($Value -is [Collections.IEnumerable]) { return '@(' + (@(foreach ($item in $Value) { ConvertTo-Psd1Literal $item }) -join ', ') + ')' }
    throw "Unsupported fixture value: $Value"
}

function Write-FixtureConfig {
    param($Path, $Config)
    # The installer reads .psd1, so the fixture writes its configuration as a PowerShell data literal.
    [IO.File]::WriteAllText($Path, (ConvertTo-Psd1Literal $Config))
}

function Get-TextHash { param([string] $Text) ([BitConverter]::ToString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-').ToLowerInvariant() }
function New-DataPin { param($Store, [string] $Url, [string] $Content) $Store[$Url] = $Content; @{ Url = $Url; Size = [Text.Encoding]::UTF8.GetByteCount($Content); Hash = (Get-TextHash $Content) } }
function New-HfFile { param($Store, [string] $Repo, [string] $Commit, [string] $Path) $pin = New-DataPin $Store "https://huggingface.co/$Repo/resolve/$Commit/$Path" "hf:$Repo/$Path"; $pin.Remove('Url'); $pin.Repo = $Repo; $pin.Commit = $Commit; $pin.Path = $Path; $pin }
function New-SourceFile { param($Store, [string] $Name) $pin = New-DataPin $Store "https://example.invalid/minicheck/$Name" "source:$Name"; $pin.Name = $Name; $pin }
function Get-FileText { param([string] $Path) [IO.File]::ReadAllText($Path) }
function Get-Bytes64 { param([string] $Path) [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path)) }
function Get-Yaml { param($Fixture) Get-Content -LiteralPath (Join-Path $Fixture.Destination 'config.yaml') -Raw | ConvertFrom-Yaml }
function Get-EventCount { param($Fixture, [string] $Pattern) @($Fixture.State.Events | Where-Object { $_ -like $Pattern }).Count }
function Get-EventsAfterLastStop { param($Fixture) $events = $Fixture.State.Events.ToArray(); $last = [Array]::LastIndexOf($events, 'stop:wms-llama-swap'); if ($last -lt 0 -or $last -eq $events.Count - 1) { return @() }; $events[($last + 1)..($events.Count - 1)] }
function Get-RepairEvents {
    param($Fixture)
    # The start-of-run repair ends where the main run first sets folder permissions, or with the run when nothing changes.
    $events = @($Fixture.State.Events)
    $end = -1
    for ($i = 0; $i -lt $events.Count; $i++) { if ($events[$i] -like 'permissions:*') { $end = $i; break } }
    if ($end -lt 0) { return $events }
    if ($end -eq 0) { return @() }
    $events[0..($end - 1)]
}
function Get-PythonHash { param([string] $Folder) Get-TextHash ((Get-FileHash -LiteralPath (Join-Path $Folder 'python.exe') -Algorithm SHA256).Hash.ToLowerInvariant() + "`n" + (Get-FileHash -LiteralPath (Join-Path $Folder 'python312.dll') -Algorithm SHA256).Hash.ToLowerInvariant()) }
function Get-EnvKey { param($Fixture, [string] $Service) $lock = (Get-FileText (Join-Path $Fixture.CaseRoot $Fixture.Config.Services[$Service].Lock)).Replace("`r`n", "`n"); (Get-TextHash ($lock + $Fixture.Config.Downloads.Python.Hash)).Substring(0, 12) }
function Set-PythonFolder { param($Fixture, [string] $Name, [string] $Content) $dir = Join-Path $Fixture.Destination "bin/python/$Name"; New-Item -ItemType Directory -Path $dir -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $dir 'python.exe'), $Content); [IO.File]::WriteAllText((Join-Path $dir 'python312.dll'), 'python-dll') }
function Save-TestManifest { param($Fixture, $Manifest) $Manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $Fixture.Destination 'install-manifest.json') }
function Set-NewPythonPin {
    param($Fixture, [string] $Version = '3.12.17')
    $pin = $Fixture.Config.Downloads.Python
    $pin.Name = "cpython-$Version+20261215-x86_64-pc-windows-msvc-install_only.tar.gz"
    $pin.Version = $Version
    $path = Join-Path $Fixture.Cache $pin.Name
    [IO.File]::WriteAllText($path, "python-$Version")
    $pin.Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    $pin.Size = (Get-Item -LiteralPath $path).Length
    Write-FixtureConfig $Fixture.ConfigPath $Fixture.Config
}
function Get-InstallerFunction {
    param([string] $Name)
    $ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref] $null, [ref] $null)
    $function = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true)
    if (-not $function) { throw "install.ps1 has no function $Name" }
    $function.Extent.Text
}
function Start-StubServer {
    param([object[]] $Responses)
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $listener = [Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$port/")
    $listener.Start()
    $requests = [Collections.Concurrent.ConcurrentQueue[object]]::new()
    $job = Start-ThreadJob -ArgumentList $listener, $Responses, $requests -ScriptBlock {
        param($listener, $responses, $requests)
        foreach ($response in $responses) {
            $context = $listener.GetContext()
            $body = [IO.StreamReader]::new($context.Request.InputStream).ReadToEnd()
            $requests.Enqueue(@{ Path = $context.Request.Url.AbsolutePath; Body = $body })
            $context.Response.StatusCode = $response.Status
            if ($response.RetryAfter) { $context.Response.AddHeader('Retry-After', [string] $response.RetryAfter) }
            $bytes = [Text.Encoding]::UTF8.GetBytes($response.Body)
            $context.Response.ContentType = 'application/json'
            $context.Response.ContentLength64 = $bytes.Length
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        }
    }
    @{ BaseUrl = "http://127.0.0.1:$port"; Requests = $requests; Job = $job; Listener = $listener }
}
function Stop-StubServer { param($Stub) $Stub.Listener.Stop(); $Stub.Listener.Close(); $null = $Stub.Job | Wait-Job -Timeout 5; $Stub.Job | Remove-Job -Force }


function Invoke-Install { param($Fixture, [switch] $Uninstall) $testArgs = $Fixture.Params; & $installer @testArgs -Uninstall:$Uninstall }
function Get-Manifest { param($Fixture) Get-Content -LiteralPath (Join-Path $Fixture.Destination 'install-manifest.json') -Raw | ConvertFrom-Json }
function Set-Publish { param($Fixture, [bool] $Enabled, [int] $Port = 443) $Fixture.Config.Publish = @{ Enabled = $Enabled; HttpsPort = $Port }; Write-FixtureConfig $Fixture.ConfigPath $Fixture.Config }
function New-ServeStatus {
    param([string] $Target = 'http://127.0.0.1:8410', [int] $Port = 443, [string] $HostName = 'wsopticon1.tail4cf2f3.ts.net', [switch] $Absent)
    if ($Absent) { return @{ Installed = $false; Config = $null; DnsName = $HostName } }
    $key = "${HostName}:$Port"
    @{ Installed = $true; DnsName = $HostName; Config = @{ TCP = @{ "$Port" = @{ HTTPS = $true } }; Web = @{ $key = @{ Handlers = @{ '/' = @{ Proxy = $Target } } } } } }
}
function Add-ServeResponse { param($Fixture, $Config, [bool] $Installed = $true) $Fixture.State.ServeResponses.Enqueue(@{ Installed = $Installed; Config = $Config; DnsName = 'wsopticon1.tail4cf2f3.ts.net' }) }
$script:Models = '/bulk/v1/models'
$script:Embeddings = '/bulk/v1/embeddings'
$script:SetRoot = 'serve:set:443:http://127.0.0.1:8410'
$script:SetModels = 'serve:set:443:/bulk/v1/models:http://127.0.0.1:8410/v1/models'
$script:SetEmbeddings = 'serve:set:443:/bulk/v1/embeddings:http://127.0.0.1:8410/upstream/embed-bulk/v1/embeddings'
function Set-Paths {
    param($Fixture, [bool] $Enabled = $true)
    $Fixture.Config.Publish = @{ Enabled = $Enabled; HttpsPort = 443; Paths = @{ '/bulk/v1/models' = '/v1/models'; '/bulk/v1/embeddings' = '/upstream/embed-bulk/v1/embeddings' } }
    Write-FixtureConfig $Fixture.ConfigPath $Fixture.Config
}
function New-PathStatus {
    param([string[]] $Mounts = @('/', '/bulk/v1/models', '/bulk/v1/embeddings'))
    $targets = @{ '/' = 'http://127.0.0.1:8410'; '/bulk/v1/models' = 'http://127.0.0.1:8410/v1/models'; '/bulk/v1/embeddings' = 'http://127.0.0.1:8410/upstream/embed-bulk/v1/embeddings' }
    $status = New-ServeStatus
    $handlers = @{}
    foreach ($mount in $Mounts) { $handlers[$mount] = @{ Proxy = $targets[$mount] } }
    $status.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers = $handlers
    $status
}
function Get-ServeChanges { param($Fixture) @($Fixture.State.Events | Where-Object { $_ -match '^serve:(set|off):' }) }
function Use-DefaultServeActions { param($Fixture) foreach ($key in @('ServeStatusAction', 'ServeSetAction', 'ServeOffAction')) { $Fixture.Params.Remove($key) } }
function New-FakeTailscale {
    param($Fixture)
    $dir = Join-Path (Split-Path $Fixture.ConfigPath) 'fake-tailscale'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $script = @'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_TAILSCALE_DIR/calls"
if [ "$1" = status ]; then
  printf '%s\n' '{"Self":{"DNSName":"wsopticon1.tail4cf2f3.ts.net."}}'
  exit 0
fi
n=0
if [ -f "$FAKE_TAILSCALE_DIR/count" ]; then n=$(cat "$FAKE_TAILSCALE_DIR/count"); fi
n=$((n + 1))
printf '%s\n' "$n" > "$FAKE_TAILSCALE_DIR/count"
if [ -f "$FAKE_TAILSCALE_DIR/sleep.$n" ]; then sleep 30 & child=$!; printf '%s\n' "$child" > "$FAKE_TAILSCALE_DIR/child.$n"; wait; fi
if [ -f "$FAKE_TAILSCALE_DIR/resp.$n" ]; then cat "$FAKE_TAILSCALE_DIR/resp.$n"; fi
if [ -f "$FAKE_TAILSCALE_DIR/err.$n" ]; then cat "$FAKE_TAILSCALE_DIR/err.$n" >&2; fi
if [ -f "$FAKE_TAILSCALE_DIR/exit.$n" ]; then exit "$(cat "$FAKE_TAILSCALE_DIR/exit.$n")"; fi
exit 0
'@
    [IO.File]::WriteAllText((Join-Path $dir 'tailscale'), $script)
    & chmod +x (Join-Path $dir 'tailscale')
    $env:FAKE_TAILSCALE_DIR = $dir
    $env:PATH = "$dir$([IO.Path]::PathSeparator)$env:PATH"
    $null = $script:FakeTailscaleLogs.Add((Join-Path $dir 'calls'))
    Use-DefaultServeActions $Fixture
    $dir
}
function Set-FakeResponse {
    param([string] $Dir, [int] $Number, [string] $Stdout = '', [string] $Stderr = '', [int] $ExitCode = 0)
    [IO.File]::WriteAllText((Join-Path $Dir "resp.$Number"), $Stdout)
    if ($Stderr) { [IO.File]::WriteAllText((Join-Path $Dir "err.$Number"), $Stderr) }
    if ($ExitCode) { [IO.File]::WriteAllText((Join-Path $Dir "exit.$Number"), "$ExitCode") }
}
function Get-FakeCalls { param([string] $Dir) @(Get-Content (Join-Path $Dir 'calls')) }
function Set-NewLlamaPin {
    param($Fixture)
    $pin = $Fixture.Config.Downloads.Llama
    $pin.Version = 'b12452'; $pin.Name = 'llama-b12452-bin-win-cuda-13.5-x64.zip'
    $path = Join-Path $Fixture.Cache $pin.Name
    [IO.File]::WriteAllText($path, 'llama-b12452')
    $pin.Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-FixtureConfig $Fixture.ConfigPath $Fixture.Config
}
function Assert-InitialInstall {
    param($Fixture)
    Invoke-Install $Fixture
    Test-Path (Join-Path $Fixture.Destination 'install-manifest.json') | Should -BeTrue
    $Fixture.State.Events.Clear()
    $Fixture.State.ServiceCheckCalls.Clear()
    $Fixture.State.XmlAtStart.Clear()
    $Fixture.State.EmbedCalls = 0
}
function Set-RecoveryFolders {
    param($Fixture, [string] $Scenario)
    $root = Join-Path $Fixture.Destination 'bin/llama.cpp'
    $old = Join-Path $root 'current/llama-server.exe'
    $oldContent = [IO.File]::ReadAllText($old)
    Remove-Item -LiteralPath $root -Recurse -Force
    $layout = switch ($Scenario) {
        'leftover-staging' { @{ current = $oldContent; staging = 'llama-b12452' } }
        'previous-only' { @{ previous = $oldContent } }
        'previous-and-current' { @{ previous = $oldContent; current = 'llama-b12452' } }
        'previous-and-staging' { @{ previous = $oldContent; staging = 'llama-b12452' } }
        'staging-and-current' { @{ staging = $oldContent; current = 'llama-b12452' } }
        'current-and-previous' { @{ current = $oldContent; previous = 'llama-b12452' } }
        'both-match' { @{ current = $oldContent; previous = $oldContent } }
        'leftover-failed' { @{ current = $oldContent; 'failed-20261211' = 'llama-b12452' } }
        'none-match' { @{ current = 'llama-b12452'; previous = 'llama-b12453' } }
    }
    foreach ($folder in $layout.Keys) {
        $path = Join-Path $root $folder
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $path 'llama-server.exe'), $layout[$folder])
    }
    $manifest = Get-Manifest $Fixture
    $manifest.State = 'partial'
    $manifest | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $Fixture.Destination 'install-manifest.json')
    $Fixture.State.Events.Clear()
    $oldContent
}
}

Describe 'model service installer' {
    BeforeEach {
        $script:f = New-ModelFixture (Join-Path $TestDrive ([guid]::NewGuid().ToString()))
    }

    It 'P1 rejects a cached llama.cpp checksum mismatch before changing the destination' {
        $path = Join-Path $f.Cache $f.Config.Downloads.Llama.Name
        [IO.File]::WriteAllText($path, 'corrupt')
        $actual = (Get-FileHash $path -Algorithm SHA256).Hash.ToLowerInvariant()
        { Invoke-Install $f } | Should -Throw "*$($f.Config.Downloads.Llama.Name)*$($f.Config.Downloads.Llama.Hash)*$actual*"
        Test-Path $path | Should -BeTrue
        @($f.State.Events | Where-Object { $_ -match '^(stop|extract|register|copy):' }).Count | Should -Be 0
    }

    It 'P2 downloads a missing model once and deletes a mismatching download' {
        Remove-Item (Join-Path $f.Models $f.Config.Models.embed.Name)
        { Invoke-Install $f } | Should -Throw '*Qwen3-Embedding-0.6B-Q8_0.gguf*'
        @($f.State.Downloaded) | Should -Be @($f.Config.Models.embed.Url)
        $f.State.DownloadPaths[0] | Should -BeLike "$($f.Cache)/*"
        Test-Path (Join-Path $f.Models $f.Config.Models.embed.Name) | Should -BeFalse
    }

    It 'P3 verifies inputs before staging and installs the fixed file layout' {
        Invoke-Install $f
        $events = @($f.State.Events)
        ($events | Where-Object { $_ -eq "permissions:$($f.Destination)" }).Count | Should -Be 1
        ($events | Where-Object { $_ -eq 'validate' }).Count | Should -Be 1
        ($events | Where-Object { $_ -eq 'register:wms-llama-swap' }).Count | Should -Be 1
        ($events | Where-Object { $_ -eq 'start:wms-llama-swap' }).Count | Should -Be 1
        ($events.IndexOf("permissions:$($f.Destination)") -gt $events.IndexOf('hash:Qwen3-4B-Q4_K_M.gguf')) | Should -BeTrue
        ($events.IndexOf('register:wms-llama-swap') -gt $events.IndexOf('validate')) | Should -BeTrue
        $events | Should -Contain 'manifest-at-rename:partial'
        foreach ($name in @('llama-server.exe', 'cudart64_13.dll', 'cublas64_13.dll', 'cublasLt64_13.dll')) { Test-Path (Join-Path $f.Destination "bin/llama.cpp/current/$name") | Should -BeTrue }
        Test-Path (Join-Path $f.Destination 'bin/llama-swap/v276/llama-swap.exe') | Should -BeTrue
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        (Get-Manifest $f).LlamaBuild | Should -BeExactly 'b12451'
    }

    It 'P4 generates parsed YAML from every configured role and group value' {
        Invoke-Install $f
        $yaml = Get-Content (Join-Path $f.Destination 'config.yaml') -Raw | ConvertFrom-Yaml
        @($yaml.models.Keys | Sort-Object) | Should -Be @(@($f.Config.Models.Keys) + @($f.Config.Services.Keys) | Sort-Object)
        @($yaml.groups.Keys | Sort-Object) | Should -Be @('card', 'processor')
        $yaml.groups.card.swap | Should -BeTrue
        $yaml.groups.card.exclusive | Should -BeFalse
        $yaml.groups.card.persistent | Should -BeFalse
        $yaml.groups.processor.swap | Should -BeFalse
        $yaml.groups.processor.exclusive | Should -BeFalse
        $yaml.groups.processor.persistent | Should -BeTrue
        @($yaml.groups.card.members | Sort-Object) | Should -Be @('gen', 'gliner', 'minicheck', 'rerank')
        @($yaml.groups.processor.members) | Should -Be @('embed')
        $yaml.healthCheckTimeout | Should -Be $f.Config.HealthCheckTimeout
        foreach ($role in @($f.Config.Models.Keys)) {
            $model = $yaml.models[$role]
            $model.ttl | Should -Be 600
            $model.concurrencyLimit | Should -Be 10
            $model.ContainsKey('preload') | Should -BeFalse
            $model.cmd | Should -Match 'bin/llama.cpp/current/llama-server.exe'
            $model.cmd | Should -Match '--host 127.0.0.1 --port \$\{PORT\}'
            if ($f.Config.Models[$role].Device -eq 'card') { $model.cmd | Should -Match '-np 1 -ngl 99 --fit off'; $model.cmd | Should -Not -Match '(--fit on|--device)' }
            else { $model.cmd | Should -Match '-np 1 --device none -ngl 0'; $model.cmd | Should -Not -Match '(--fit|-ngl 99)' }
            $model.cmd | Should -Match "--ctx-size $($f.Config.Models[$role].Context)"
            $model.cmd | Should -Match ([regex]::Escape((Join-Path $f.Models $f.Config.Models[$role].Name).Replace('\', '/')))
            if ($role -eq 'embed') { $model.cmd | Should -Match '--embedding --pooling last' }
            if ($role -eq 'rerank') { $model.cmd | Should -Match '--rerank' }
            if ($role -eq 'gen') { $model.cmd | Should -Not -Match '(--embedding|--pooling|--rerank)' }
            $model.cmd | Should -Not -Match '(\\|--gpu-layers|--n-gpu-layers|b12451)'
        }
        $f.Config.Models.embed.Ttl = 300; $f.Config.Models.embed.ConcurrencyLimit = 4
        $f.Config.Groups.card.Exclusive = $true
        Write-FixtureConfig $f.ConfigPath $f.Config
        Invoke-Install $f
        $changed = Get-Content (Join-Path $f.Destination 'config.yaml') -Raw | ConvertFrom-Yaml
        $changed.models.embed.ttl | Should -Be 300
        $changed.models.embed.concurrencyLimit | Should -Be 4
        $changed.groups.card.exclusive | Should -BeTrue
    }

    It 'P5 generates the exact service identity and localhost listener' {
        Invoke-Install $f
        [xml] $xml = Get-Content (Join-Path $f.Destination 'wms-llama-swap.xml') -Raw
        $xml.service.id | Should -BeExactly 'wms-llama-swap'
        $xml.service.arguments | Should -Match '-listen 127\.0\.0\.1:8410'
        $xml.service.startmode | Should -BeExactly 'Automatic'
        $xml.service.preshutdown | Should -BeExactly 'true'
        $xml.service.onfailure.action | Should -BeExactly 'restart'
        $xml.service.onfailure.delay | Should -BeExactly '10 sec'
        $xml.service.workingdirectory | Should -BeExactly $f.Destination
        $xml.OuterXml | Should -Not -Match '0\.0\.0\.0'
    }

    It 'P6 changes nothing on a second run' {
        Invoke-Install $f
        $f.State.Events.Clear()
        $output = @(Invoke-Install $f)
        $output | Should -Be @('No changes required.')
        @($f.State.Events | Where-Object { $_ -match '^(stop|extract|register|start|validate|permissions|rename):' }).Count | Should -Be 0
    }

    It 'P7 swaps a new llama.cpp pin only after staging and checks an embedding before deleting previous' {
        Invoke-Install $f
        $oldYaml = Get-Content (Join-Path $f.Destination 'config.yaml') -Raw
        Set-NewLlamaPin $f
        $f.State.Events.Clear()
        $f.State.EmbedCalls = 0
        Invoke-Install $f
        $events = @($f.State.Events)
        ($events | Where-Object { $_ -like 'version:*staging*' }).Count | Should -Be 1
        ($events.IndexOf('validate') -lt $events.IndexOf('stop:wms-llama-swap')) | Should -BeTrue
        ($events.IndexOf('stop:wms-llama-swap') -lt $events.IndexOf('rename:current>previous')) | Should -BeTrue
        ($events.IndexOf('rename:staging>current') -lt $events.IndexOf('start:wms-llama-swap')) | Should -BeTrue
        ($events.IndexOf('start:wms-llama-swap') -lt $events.IndexOf('embed')) | Should -BeTrue
        $events | Should -Contain 'manifest-at-stop:partial'
        @($events | Where-Object { $_ -eq 'manifest-at-rename:partial' }).Count | Should -Be 2
        @($events | Where-Object { $_ -eq 'copy:winsw' }).Count | Should -Be 0
        @($events | Where-Object { $_ -like 'extract:llama-swap*' }).Count | Should -Be 0
        $f.State.EmbedCalls | Should -Be 1
        (Get-Manifest $f).LlamaBuild | Should -BeExactly 'b12452'
        Test-Path (Join-Path $f.Destination 'bin/llama.cpp/previous') | Should -BeFalse
        (Get-Content (Join-Path $f.Destination 'config.yaml') -Raw) | Should -BeExactly $oldYaml
    }

    It 'P7d restores the old build when the new build answers non-200' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 503; Vector = @() })
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 200; Vector = @(1..1024) })
        { Invoke-Install $f } | Should -Throw '*embeddings*'
        [IO.File]::ReadAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe')) | Should -BeExactly 'llama-b12451'
        (Get-Manifest $f).LlamaBuild | Should -BeExactly 'b12451'
        $f.State.EmbedCalls | Should -Be 2
        @((Get-ChildItem (Join-Path $f.Destination 'bin/llama.cpp') -Directory).Name) | Should -Be @('current')
    }

    It 'P7d restores the old build when a 200 has the wrong vector length' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 200; Vector = @(1, 2) })
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 200; Vector = @(1..1024) })
        { Invoke-Install $f } | Should -Throw '*embeddings*'
        (Get-Manifest $f).LlamaBuild | Should -BeExactly 'b12451'
        $f.State.EmbedCalls | Should -Be 2
    }

    It 'P7d leaves the old build running when the first rename fails five times' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.RenameFailures['current>previous'] = 5
        { Invoke-Install $f } | Should -Throw '*current*previous*'
        [IO.File]::ReadAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe')) | Should -BeExactly 'llama-b12451'
        @($f.State.Events | Where-Object { $_ -eq 'rename:current>previous' }).Count | Should -Be 5
        $f.State.Service | Should -BeExactly 'Running'
    }

    It 'P7d restores previous when the second rename fails five times' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.RenameFailures['staging>current'] = 5
        { Invoke-Install $f } | Should -Throw '*staging*current*'
        [IO.File]::ReadAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe')) | Should -BeExactly 'llama-b12451'
        $f.State.Service | Should -BeExactly 'Running'
    }

    It 'P7d retries a rename once and completes the swap' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.RenameFailures['staging>current'] = 1
        Invoke-Install $f
        @($f.State.Events | Where-Object { $_ -eq 'rename:staging>current' }).Count | Should -Be 2
        (Get-Manifest $f).LlamaBuild | Should -BeExactly 'b12452'
    }

    It 'P7d keeps all folders and names a failed restore rename' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 503; Vector = @() })
        $f.State.RenameFailures['previous>current'] = 5
        { Invoke-Install $f } | Should -Throw '*previous*current*'
        Test-Path (Join-Path $f.Destination 'bin/llama.cpp/previous') | Should -BeTrue
        @($f.State.Events | Where-Object { $_ -eq 'rename:previous>current' }).Count | Should -Be 5
    }

    It 'P7d keeps both builds if the restored one also fails its embeddings check' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.FailEmbed = $true
        { Invoke-Install $f } | Should -Throw '*The restored install did not serve:*'
        @(Get-ChildItem (Join-Path $f.Destination 'bin/llama.cpp') -Directory | Select-Object -ExpandProperty Name) | Should -Be @('current')
        Get-FileText (Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe') | Should -BeExactly 'llama-b12451'
    }

    It 'P7d puts the old build back without a version check and throws the original failure' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 503; Vector = @() })
        $f.State.FailRestoreVersion = $true
        { Invoke-Install $f } | Should -Throw 'The embeddings check failed.'
        @($f.State.Events | Where-Object { $_ -like 'version:*current*' }).Count | Should -Be 1
        Get-FileText (Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe') | Should -BeExactly 'llama-b12451'
    }

    It 'P7d refuses a staged version failure without stopping the service' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.FailVersion = $true
        $f.State.Events.Clear()
        { Invoke-Install $f } | Should -Throw '*version*'
        $f.State.Events.Contains('stop:wms-llama-swap') | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe')) | Should -BeExactly 'llama-b12451'
    }

    It 'P7e restores the manifest build from each interrupted folder layout' -ForEach @(
        @{ Scenario = 'leftover-staging' }, @{ Scenario = 'previous-only' }, @{ Scenario = 'previous-and-current' },
        @{ Scenario = 'previous-and-staging' }, @{ Scenario = 'staging-and-current' }, @{ Scenario = 'current-and-previous' },
        @{ Scenario = 'both-match' }, @{ Scenario = 'leftover-failed' }
    ) {
        Assert-InitialInstall $f
        $oldContent = Set-RecoveryFolders $f $Scenario
        Invoke-Install $f
        [IO.File]::ReadAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe')) | Should -BeExactly $oldContent
        @((Get-ChildItem (Join-Path $f.Destination 'bin/llama.cpp') -Directory).Name) | Should -Be @('current')
        $f.State.Events.Contains('stop:wms-llama-swap') | Should -BeTrue
        $f.State.Events.Contains('start:wms-llama-swap') | Should -BeTrue
        $f.State.Events.Contains('embed') | Should -BeTrue
        $events = @($f.State.Events)
        foreach ($event in @($events | Where-Object { $_ -like 'rename:*' })) { $events.IndexOf('stop:wms-llama-swap') | Should -BeLessThan $events.IndexOf($event) }
        @($f.State.FoldersAtEmbed) | Should -Be @('current')
    }

    It 'P7e refuses an interrupted tree with no matching build and lists its hashes' {
        Assert-InitialInstall $f
        $oldContent = Set-RecoveryFolders $f 'none-match'
        { Invoke-Install $f } | Should -Throw '*no folder matches*'
        $f.State.Service | Should -BeExactly 'Stopped'
        @((Get-ChildItem (Join-Path $f.Destination 'bin/llama.cpp') -Directory).Name | Sort-Object) | Should -Be @('current', 'previous')
        $f.State.Events.Contains('embed') | Should -BeFalse
    }

    It 'P7a changes only the versioned swap folder or stops before replacing WinSW' {
        Invoke-Install $f
        $f.Config.Downloads.Swap.Version = 'v277'; $f.Config.Downloads.Swap.Name = 'llama-swap_277_windows_amd64.zip'
        $p = Join-Path $f.Cache $f.Config.Downloads.Swap.Name; [IO.File]::WriteAllText($p, 'swap-v277')
        $f.Config.Downloads.Swap.Hash = (Get-FileHash $p -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.Events.Clear(); Invoke-Install $f
        Test-Path (Join-Path $f.Destination 'bin/llama-swap/v277/llama-swap.exe') | Should -BeTrue
        Test-Path (Join-Path $f.Destination 'bin/llama-swap/v276') | Should -BeFalse
        @($f.State.Events | Where-Object { $_ -like 'extract:llama-b*' }).Count | Should -Be 0
        @($f.State.Events | Where-Object { $_ -eq 'copy:winsw' }).Count | Should -Be 0
        @($f.State.Events | Where-Object { $_ -eq 'start:wms-llama-swap' }).Count | Should -Be 1
        ([xml](Get-Content (Join-Path $f.Destination 'wms-llama-swap.xml') -Raw)).service.executable | Should -Match 'llama-swap/v277/llama-swap.exe'
        $f.Config.Downloads.WinSW.Version = 'v2.15.0'; $f.Config.Downloads.WinSW.Name = 'WinSW-x64-new.exe'
        $p = Join-Path $f.Cache $f.Config.Downloads.WinSW.Name; [IO.File]::WriteAllText($p, 'winsw-new')
        $f.Config.Downloads.WinSW.Hash = (Get-FileHash $p -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.Events.Clear(); Invoke-Install $f
        $events = @($f.State.Events)
        ($events.IndexOf('stop:wms-llama-swap') -lt $events.IndexOf('copy:winsw')) | Should -BeTrue
    }

    It 'P7b applies a changed config and repairs a hand-edited live config' {
        Invoke-Install $f
        $f.Config.Models.embed.Ttl = 300; Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.Events.Clear(); Invoke-Install $f
        $f.State.Events.Contains('validate') | Should -BeTrue
        @($f.State.Events | Where-Object { $_ -eq 'stop:wms-llama-swap' }).Count | Should -Be 1
        @($f.State.Events | Where-Object { $_ -eq 'start:wms-llama-swap' }).Count | Should -Be 1
        (Get-Content (Join-Path $f.Destination 'config.yaml') -Raw | ConvertFrom-Yaml).models.embed.ttl | Should -Be 300
        [IO.File]::WriteAllText((Join-Path $f.Destination 'config.yaml'), 'tampered')
        $f.State.Events.Clear(); Invoke-Install $f
        @($f.State.Events | Where-Object { $_ -eq 'stop:wms-llama-swap' }).Count | Should -Be 1
        (Get-Content (Join-Path $f.Destination 'config.yaml') -Raw | ConvertFrom-Yaml).models.embed.ttl | Should -Be 300
    }

    It 'P7b repairs a hand-edited WinSW XML from the manifest fingerprint' {
        Invoke-Install $f
        $path = Join-Path $f.Destination 'wms-llama-swap.xml'
        $original = Get-Content -LiteralPath $path -Raw
        [IO.File]::WriteAllText($path, '<service>tampered</service>')
        $f.State.Events.Clear()
        Invoke-Install $f
        (Get-Content -LiteralPath $path -Raw) | Should -BeExactly $original
        $f.State.Events.Contains('stop:wms-llama-swap') | Should -BeTrue
    }

    It 'P7c resumes a partial registered install without registering twice and can uninstall it' {
        Assert-InitialInstall $f
        $manifest = Get-Manifest $f; $manifest.State = 'partial'; $manifest | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $f.Destination 'install-manifest.json')
        $f.State.Events.Clear(); Invoke-Install $f
        @($f.State.Events | Where-Object { $_ -eq 'register:wms-llama-swap' }).Count | Should -Be 0
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        $manifest = Get-Manifest $f; $manifest.State = 'partial'; $manifest | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $f.Destination 'install-manifest.json')
        Invoke-Install $f -Uninstall
        Test-Path $f.Destination | Should -BeFalse
    }

    It 'P7c resumes an interrupted first install with staging and no served build' {
        $root = Join-Path $f.Destination 'bin/llama.cpp/staging'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $root 'llama-server.exe'), 'incomplete')
        @{ State = 'partial'; LlamaBuild = $null; LlamaServerHash = $null; StagedServerHash = 'unused'; SwapFolder = $null; XmlHash = $null; ConfigHash = $null; Pins = @{ Llama = @{ Hash = 'old' } } } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $f.Destination 'install-manifest.json')
        Invoke-Install $f
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        [IO.File]::ReadAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe')) | Should -BeExactly 'llama-b12451'
    }

    It 'P7c retries a real failed first install until an embedding succeeds' {
        $f.State.FailEmbed = $true
        { Invoke-Install $f } | Should -Throw '*embeddings*'
        $first = Get-Manifest $f
        $first.State | Should -BeExactly 'partial'
        $first.LlamaServerHash | Should -BeNullOrEmpty
        $f.State.Events.Clear()
        { Invoke-Install $f } | Should -Throw '*embeddings*'
        (Get-Manifest $f).State | Should -BeExactly 'partial'
        $f.State.Events.Contains('embed') | Should -BeTrue
        $f.State.FailEmbed = $false
        Invoke-Install $f
        $last = Get-Manifest $f
        $last.State | Should -BeExactly 'complete'
        $last.LlamaBuild | Should -BeExactly 'b12451'
        $last.LlamaServerHash | Should -Not -BeNullOrEmpty
    }

    It 'P8 acts on no service except wms-llama-swap and never restarts the computer' {
        Invoke-Install $f
        $f.State.Events.Contains('register:wms-llama-swap') | Should -BeTrue
        Set-NewLlamaPin $f; Invoke-Install $f
        Invoke-Install $f -Uninstall
        @($f.State.Events | Where-Object { $_ -match '^(register|start|stop|remove|query):' -and $_ -notmatch ':wms-llama-swap$' }).Count | Should -Be 0
        @($f.State.Events | Where-Object { $_ -match 'restart.*computer' }).Count | Should -Be 0
    }

    It 'P9 refuses a non-elevated session before any action' {
        $f.Params.AdministratorCheck = { $false }
        { Invoke-Install $f } | Should -Throw '*elevated*'
        $f.State.Events.Count | Should -Be 0
    }

    It 'P10 uninstalls its destination, including swap residue, without touching models or cache' {
        Invoke-Install $f
        foreach ($folder in @('staging', 'previous', 'failed-20261211')) { New-Item -ItemType Directory -Path (Join-Path $f.Destination "bin/llama.cpp/$folder") | Out-Null }
        Invoke-Install $f -Uninstall
        Test-Path $f.Destination | Should -BeFalse
        Test-Path (Join-Path $f.Models $f.Config.Models.embed.Name) | Should -BeTrue
        Test-Path (Join-Path $f.Cache $f.Config.Downloads.Llama.Name) | Should -BeTrue
        $f.State.Events.Contains('remove:wms-llama-swap') | Should -BeTrue
    }

    It 'P10a refuses unsafe uninstall roots before touching a service' {
        foreach ($path in @($f.Destination, $f.Models, $f.Cache, (Join-Path $f.Models 'child'), (Split-Path -Parent $f.Models), '/')) {
            $f.Params.DestinationRoot = $path; $f.State.Events.Clear()
            { Invoke-Install $f -Uninstall } | Should -Throw
            @($f.State.Events | Where-Object { $_ -match '^(stop|remove):' }).Count | Should -Be 0
        }
    }

    It 'P11 removes an incomplete download and never keeps a bad fresh file under its pin' {
        $pin = $f.Config.Downloads.Llama
        Remove-Item (Join-Path $f.Cache $pin.Name)
        [IO.File]::WriteAllText((Join-Path $f.Cache "$($pin.Name).part"), 'cut-off')
        { Invoke-Install $f } | Should -Throw "*$($pin.Name)*"
        @($f.State.Downloaded) | Should -Be @($pin.Url)
        Test-Path (Join-Path $f.Cache $pin.Name) | Should -BeFalse
        Test-Path (Join-Path $f.Cache "$($pin.Name).part") | Should -BeFalse
    }

    It 'P12 rejects invalid staged config without replacing the live config or stopping service' {
        Invoke-Install $f
        $old = Get-Content (Join-Path $f.Destination 'config.yaml') -Raw
        $f.Config.Models.embed.Ttl = 300; Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.FailValidate = $true; $f.State.Events.Clear()
        { Invoke-Install $f } | Should -Throw '*config invalid*'
        (Get-Content (Join-Path $f.Destination 'config.yaml') -Raw) | Should -BeExactly $old
        @($f.State.Events | Where-Object { $_ -match '^(stop|register|start):' }).Count | Should -Be 0
    }

    It 'P13 sets the exact destination permissions before extraction' {
        Invoke-Install $f
        $f.State.Rules | Should -Be @('SYSTEM:FullControl', 'Administrators:FullControl', 'Users:Read', 'Inheritance:Disabled')
        ($f.State.Events.IndexOf("permissions:$($f.Destination)") -lt @($f.State.Events | Where-Object { $_ -like 'extract:*' } | ForEach-Object { $f.State.Events.IndexOf($_) } | Measure-Object -Minimum).Minimum) | Should -BeTrue
    }
}

Describe 'model turns and post-start checks' {
    BeforeEach { $script:f = New-ModelFixture (Join-Path $TestDrive ([guid]::NewGuid().ToString())) }

    It 'T3 rejects an unknown or missing Device before download or service change' {
        foreach ($value in @('gpu', $null)) {
            if ($null -eq $value) { $f.Config.Models.gen.Remove('Device') } else { $f.Config.Models.gen.Device = $value }
            Write-FixtureConfig $f.ConfigPath $f.Config
            { Invoke-Install $f } | Should -Throw "Models.gen.Device must be card or processor: $value"
            @($f.State.Events | Where-Object { $_ -match '^(download|stop|start|permissions|copy):' }).Count | Should -Be 0
            Test-Path $f.Destination | Should -BeFalse
        }
    }

    It 'T4 downloads, pins and writes a fourth configured model' {
        $content = 'fourth model'
        $url = 'https://example.invalid/fourth'
        $f.State.DataStore[$url] = $content
        $f.Config.Models.fourth = @{ Name = 'fourth.gguf'; Url = $url; Hash = (Get-TextHash $content); Device = 'card'; Check = 'chat'; Context = 2048; Ttl = 1800; ConcurrencyLimit = 10; Flags = '' }
        $f.Config.Groups.card.Members += 'fourth'
        Write-FixtureConfig $f.ConfigPath $f.Config
        Invoke-Install $f
        $f.State.Events | Should -Contain "download:$url"
        (Get-FileText (Join-Path $f.Models 'fourth.gguf')) | Should -BeExactly $content
        (Get-Yaml $f).models.Keys | Should -Contain 'fourth'
        (Get-Manifest $f).Pins.fourth.Hash | Should -BeExactly $f.Config.Models.fourth.Hash
        $f.State.Events | Should -Contain 'role:fourth'
    }

    It 'T5 pins the real embedder and the card layout in the repository configuration' {
        $real = Import-PowerShellDataFile (Join-Path (Split-Path $PSScriptRoot) 'config.psd1')
        $real.Models.embed.Name | Should -BeExactly 'Qwen3-Embedding-0.6B-f16.gguf'
        $real.Models.embed.Hash | Should -BeExactly '421a27e58d165478cc7acb984a688c2aa41404968b0203e7cd743ece44c54340'
        $real.Models.embed.Size | Should -Be 1197629632
        $real.Models.embed.Device | Should -BeExactly 'processor'
        $real.Models.embed.Context | Should -Be 8192
        $real.Models.embed.Ttl | Should -Be 0
        $real.Models.embed.Flags | Should -BeExactly '--embedding --pooling last -b 8192 -ub 8192 -t 6'
        $real.Models.'embed-bulk'.Device | Should -BeExactly 'card'
        $real.Models.'embed-bulk'.Check | Should -BeExactly 'embedding'
        $real.Models.'embed-bulk'.Name | Should -BeExactly 'Qwen3-Embedding-0.6B-Q8_0.gguf'
        $real.Models.'embed-bulk'.Hash | Should -BeExactly '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439'
        $real.Models.'embed-bulk'.Context | Should -Be 8192
        $real.Models.'embed-bulk'.Flags | Should -BeExactly '--embedding --pooling last -b 8192 -ub 8192'
        @($real.Groups.card.Members | Sort-Object) | Should -Be @('embed-bulk', 'gen', 'gliner', 'minicheck', 'rerank')
        @($real.Groups.processor.Members) | Should -Be @('embed')
        $real.Groups.card.Swap | Should -BeTrue
        $real.Groups.card.Exclusive | Should -BeFalse
        $real.Groups.processor.Swap | Should -BeFalse
        $real.Groups.processor.Exclusive | Should -BeFalse
        $real.Groups.processor.Persistent | Should -BeTrue
        $real.HealthCheckTimeout | Should -Be 900
        $real.Models.embed.Check | Should -BeExactly 'embedding'
        $real.Models.rerank.Check | Should -BeExactly 'rerank'
        $real.Models.gen.Check | Should -BeExactly 'chat'
        foreach ($name in @('embed-bulk', 'rerank', 'gen')) { $real.Models[$name].Ttl | Should -Be 1800 }
        foreach ($name in @('gliner', 'minicheck')) { $real.Services[$name].Ttl | Should -Be 1800 }

        # Write the YAML from the repository's layout, with fixture downloads in place of the real files.
        foreach ($role in @($real.Models.Keys)) {
            $model = $real.Models[$role].Clone()
            $null = $model.Remove('Size')
            $model.Url = "https://example.invalid/real/$role"
            $model.Hash = Get-TextHash "real $role"
            [IO.File]::WriteAllText((Join-Path $f.Models $model.Name), "real $role")
            $f.Config.Models[$role] = $model
        }
        foreach ($name in @($real.Services.Keys)) {
            foreach ($key in @('Ttl', 'ConcurrencyLimit')) { $f.Config.Services[$name][$key] = $real.Services[$name][$key] }
        }
        $f.Config.Groups = $real.Groups
        $f.Config.HealthCheckTimeout = $real.HealthCheckTimeout
        Write-FixtureConfig $f.ConfigPath $f.Config
        Invoke-Install $f
        $yaml = Get-Yaml $f
        $yaml.healthCheckTimeout | Should -Be 900
        @($yaml.groups.Keys | Sort-Object) | Should -Be @('card', 'processor')
        $yaml.groups.processor.persistent | Should -BeTrue
        $yaml.groups.processor.swap | Should -BeFalse
        $yaml.groups.processor.exclusive | Should -BeFalse
        @($yaml.groups.processor.members) | Should -Be @('embed')
        $yaml.groups.card.persistent | Should -BeFalse
        $yaml.groups.card.swap | Should -BeTrue
        $yaml.groups.card.exclusive | Should -BeFalse
        @($yaml.groups.card.members | Sort-Object) | Should -Be @('embed-bulk', 'gen', 'gliner', 'minicheck', 'rerank')
        $yaml.models.embed.ttl | Should -Be 0
        $yaml.models.embed.cmd | Should -Match 'Qwen3-Embedding-0\.6B-f16\.gguf --ctx-size 8192 '
        foreach ($name in @('embed-bulk', 'rerank', 'gen', 'gliner', 'minicheck')) { $yaml.models[$name].ttl | Should -Be 1800 }
    }

    It 'T6 requires every model and service in exactly one group before download' {
        $f.Config.Groups.processor.Members = @()
        Write-FixtureConfig $f.ConfigPath $f.Config
        { Invoke-Install $f } | Should -Throw 'embed must be in exactly one group'
        $f.Config.Groups.processor.Members = @('embed', 'gliner')
        Write-FixtureConfig $f.ConfigPath $f.Config
        { Invoke-Install $f } | Should -Throw 'gliner must be in exactly one group'
        @($f.State.Events | Where-Object { $_ -match '^(download|stop|start|permissions):' }).Count | Should -Be 0
    }

    It 'T7 checks all models and services once after a config-only change, then T9 skips checks on no change' {
        Assert-InitialInstall $f
        $f.Config.Models.gen.Ttl = 1800; Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.Events.Clear(); $f.State.RoleCalls.Clear(); $f.State.ServiceCheckCalls.Clear(); $f.State.EmbedCalls = 0
        Invoke-Install $f
        $events = @($f.State.Events)
        $events.IndexOf('start:wms-llama-swap') | Should -BeLessThan $events.IndexOf('embed')
        $f.State.EmbedCalls | Should -Be 1
        @($f.State.RoleCalls | ForEach-Object { $_.Body.model }) | Should -Be @('gen', 'rerank')
        @($f.State.RoleCalls | ForEach-Object { $_.Timeout }) | Should -Be @(330, 330)
        @($f.State.ServiceCheckCalls) | Should -Be @('gliner:330:False', 'minicheck:330:False')
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        $f.State.Events.Clear()
        @(Invoke-Install $f) | Should -Be @('No changes required.')
        @($f.State.Events | Where-Object { $_ -match '^(embed|role:|servicecheck:)' }).Count | Should -Be 0
    }

    It 'T8 restores the old YAML and leaves a partial manifest after a middle role fails' {
        Assert-InitialInstall $f
        $old = Get-FileText (Join-Path $f.Destination 'config.yaml')
        $f.Config.Models.gen.Ttl = 1800; Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.RoleResponses.gen = @{ StatusCode = 500; Content = '{}' }
        $f.State.Events.Clear()
        { Invoke-Install $f } | Should -Throw 'The gen check failed.'
        (Get-FileText (Join-Path $f.Destination 'config.yaml')) | Should -BeExactly $old
        $f.State.Service | Should -BeExactly 'Running'
        (Get-Manifest $f).State | Should -BeExactly 'partial'
        @($f.State.Events | Where-Object { $_ -eq 'embed' }).Count | Should -Be 2
    }

    It 'T8 restores the old YAML when a service check fails' {
        Assert-InitialInstall $f
        $old = Get-FileText (Join-Path $f.Destination 'config.yaml')
        $f.Config.Models.gen.Ttl = 1800; Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.ServiceCheckFailures.gliner = 1
        { Invoke-Install $f } | Should -Throw '*service check gliner failed*'
        (Get-FileText (Join-Path $f.Destination 'config.yaml')) | Should -BeExactly $old
        $f.State.Service | Should -BeExactly 'Running'
        (Get-Manifest $f).State | Should -BeExactly 'partial'
    }

    It 'T8a judges rerank scores by index, whatever the result order' {
        # The right document wins although it stands second in the results.
        $f.State.RoleResponses.rerank = @{ StatusCode = 200; Content = '{"results":[{"index":0,"relevance_score":0.1},{"index":1,"relevance_score":0.9}]}' }
        Invoke-Install $f
        $call = @($f.State.RoleCalls | Where-Object { $_.Body.model -eq 'rerank' })[0]
        $call.Uri | Should -BeLike '*/v1/rerank'
        $call.Body.query | Should -BeExactly 'Which port does the web server use?'
        $call.Body.documents | Should -Be @('The cat sleeps on the sofa.', 'The web server listens on port 8080.')
        foreach ($scores in @('{"results":[{"index":0,"relevance_score":0.5},{"index":1,"relevance_score":0.5}]}', '{"results":[{"index":0,"relevance_score":0.9},{"index":1,"relevance_score":0.1}]}')) {
            $f.Config.Models.gen.Ttl++; Write-FixtureConfig $f.ConfigPath $f.Config
            $f.State.RoleResponses.rerank = @{ StatusCode = 200; Content = $scores }
            { Invoke-Install $f } | Should -Throw 'The rerank check failed.'
        }
    }

    It 'T8a refuses an error status even when its body would pass' {
        $f.State.RoleResponses.gen = @{ StatusCode = 500; Content = '{"choices":[{"message":{"content":"ready"}}]}' }
        { Invoke-Install $f } | Should -Throw 'The gen check failed.'
    }

    It 'T8a sends the bulk embedding body and rejects a short vector' {
        $content = 'bulk model'
        $name = 'bulk.gguf'
        [IO.File]::WriteAllText((Join-Path $f.Models $name), $content)
        $f.Config.Models.bulk = @{ Name = $name; Url = 'https://example.invalid/bulk'; Hash = (Get-TextHash $content); Device = 'card'; Check = 'embedding'; Context = 8192; Ttl = 1800; ConcurrencyLimit = 10; Flags = '--embedding --pooling last' }
        $f.Config.Groups.card.Members += 'bulk'
        Write-FixtureConfig $f.ConfigPath $f.Config
        Invoke-Install $f
        $call = @($f.State.RoleCalls | Where-Object { $_.Body.model -eq 'bulk' })[0]
        $call.Uri | Should -BeLike '*/v1/embeddings'
        $call.Body.input | Should -BeExactly 'installation check'
        $call.Body.model | Should -BeExactly 'bulk'
        $f.Config.Models.bulk.Ttl++; Write-FixtureConfig $f.ConfigPath $f.Config
        $f.State.RoleResponses.bulk = @{ StatusCode = 200; Content = '{"data":[{"embedding":[1,2]}]}' }
        { Invoke-Install $f } | Should -Throw 'The bulk check failed.'
    }

    It 'T8a refuses a blank chat answer and sends the specified body' {
        $f.State.RoleResponses.gen = @{ StatusCode = 200; Content = '{"choices":[{"message":{"content":"  "}}]}' }
        { Invoke-Install $f } | Should -Throw 'The gen check failed.'
        $call = @($f.State.RoleCalls | Where-Object { $_.Body.model -eq 'gen' })[0]
        $call.Uri | Should -BeLike '*/v1/chat/completions'
        $call.Body.messages[0].content | Should -BeExactly 'Reply with the word ready.'
        $call.Body.temperature | Should -Be 0
        $call.Body.max_tokens | Should -Be 60
        $call.Body.chat_template_kwargs.enable_thinking | Should -BeFalse
    }

    It 'T8 says why a check failed before it throws: <Name>' -TestCases @(
        @{ Name = 'status and answer'; Action = { @{ StatusCode = 500; Content = 'no room on the card' } }; Holds = @('gen', '500', 'no room on the card') },
        @{ Name = 'request failure'; Action = { throw 'timed out' }; Holds = @('gen', 'timed out') }
    ) {
        param($Name, $Action, $Holds)
        $f.Params.RoleCheckAction = $Action
        $seen = @{ Error = '' }
        $warnings = @(& { try { Invoke-Install $f } catch { $seen.Error = "$_" } } 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $seen.Error | Should -BeExactly 'The gen check failed.'
        $warnings.Count | Should -Be 1
        foreach ($text in $Holds) { "$($warnings[0])" | Should -BeLike "*$text*" }
    }

    It 'T8 puts only the first 200 characters of a long answer in the warning' {
        $f.State.RoleResponses.gen = @{ StatusCode = 500; Content = ('a' * 200) + ('b' * 4800) }
        $warnings = @(& { try { Invoke-Install $f } catch { } } 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $warnings.Count | Should -Be 1
        "$($warnings[0])" | Should -BeLike "*$('a' * 200)"
        "$($warnings[0])" | Should -Not -BeLike '*ab*'
    }

    It 'T8 gives no warning when every check passes' {
        $warnings = @(Invoke-Install $f 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        $warnings.Count | Should -Be 0
        @($f.State.RoleCalls).Count | Should -BeGreaterThan 0
    }

    It 'T8b rejects an unknown Check and an unknown group member before download' {
        $f.Config.Models.gen.Check = 'ping'; Write-FixtureConfig $f.ConfigPath $f.Config
        { Invoke-Install $f } | Should -Throw 'Models.gen.Check must be embedding, rerank or chat: ping'
        $f.Config.Models.gen.Remove('Check'); Write-FixtureConfig $f.ConfigPath $f.Config
        { Invoke-Install $f } | Should -Throw 'Models.gen.Check must be embedding, rerank or chat: '
        $f.Config.Models.gen.Check = 'chat'; $f.Config.Groups.card.Members += 'ghost'
        Write-FixtureConfig $f.ConfigPath $f.Config
        { Invoke-Install $f } | Should -Throw 'card lists ghost, which is no model or service'
        @($f.State.Events | Where-Object { $_ -match '^(download|stop|start|permissions):' }).Count | Should -Be 0
    }
}

Describe 'Tailscale Serve publishing' {
    BeforeEach { $script:OriginalPath = $env:PATH; $script:f = New-ModelFixture (Join-Path $TestDrive ([guid]::NewGuid().ToString())) }
    AfterEach { $env:PATH = $script:OriginalPath; Remove-Item Env:FAKE_TAILSCALE_DIR -ErrorAction SilentlyContinue }

    It 'T1 sets all three mounts on an empty port and reads them back' {
        Set-Paths $f
        Add-ServeResponse $f @{}; $f.State.ServeResponses.Enqueue((New-PathStatus))
        $output = @(Invoke-Install $f)
        Get-ServeChanges $f | Should -Be @($SetRoot, $SetEmbeddings, $SetModels)
        $output | Should -Contain 'Published http://127.0.0.1:8410 at https port 443.'
    }

    It 'T2 adds only what is missing: <Name>' -TestCases @(
        @{ Name = 'only the root is there'; Mounts = @('/'); Missing = @('embeddings', 'models') },
        @{ Name = 'the root and the embeddings path are there'; Mounts = @('/', '/bulk/v1/embeddings'); Missing = @('models') },
        @{ Name = 'the root is missing'; Mounts = @('/bulk/v1/models', '/bulk/v1/embeddings'); Missing = @('root') }
    ) {
        param($Name, $Mounts, $Missing)
        Set-Paths $f
        $f.State.ServeResponses.Enqueue((New-PathStatus $Mounts)); $f.State.ServeResponses.Enqueue((New-PathStatus))
        Invoke-Install $f
        $words = @{ root = $SetRoot; models = $SetModels; embeddings = $SetEmbeddings }
        Get-ServeChanges $f | Should -Be @($Missing | ForEach-Object { $words[$_] })
    }

    It 'T3 refuses a port that holds something else and sets nothing: <Name>' -TestCases @(
        @{ Name = 'a foreign mount beside ours'; Change = { param($h) $h['/other'] = @{ Proxy = 'http://127.0.0.1:3000' } } },
        @{ Name = 'one of our paths with another target'; Change = { param($h) $h['/bulk/v1/models'] = @{ Proxy = 'http://127.0.0.1:8410/v1/embeddings' } } },
        @{ Name = 'one of our targets in other letters'; Change = { param($h) $h['/bulk/v1/models'] = @{ Proxy = 'http://127.0.0.1:8410/V1/Models' } } },
        @{ Name = 'a path that serves a folder'; Change = { param($h) $h['/bulk/v1/models'] = @{ Path = 'C:\share' } } },
        @{ Name = 'a path in other letters'; Change = { param($h) $value = $h['/bulk/v1/models']; $h.Remove('/bulk/v1/models'); $h['/Bulk/v1/models'] = $value } }
    ) {
        param($Name, $Change)
        Set-Paths $f
        $status = New-PathStatus
        & $Change $status.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers
        $f.State.ServeResponses.Enqueue($status)
        { Invoke-Install $f } | Should -Throw '*Port 443 is already served by Tailscale Serve for something else*'
        @(Get-ServeChanges $f).Count | Should -Be 0
    }

    It 'T3 leaves a funnelled port that is only partly ours: <Name>' -TestCases @(
        @{ Name = 'only the root'; Mounts = @('/') },
        @{ Name = 'one path missing'; Mounts = @('/', '/bulk/v1/models') }
    ) {
        param($Name, $Mounts)
        $funnelled = { $status = New-PathStatus $Mounts; $status.Config.AllowFunnel = @{ 'wsopticon1.tail4cf2f3.ts.net:443' = $true }; $status }
        Assert-InitialInstall $f; Set-Paths $f
        $f.State.ServeResponses.Enqueue((& $funnelled))
        { Invoke-Install $f } | Should -Throw '*Port 443 is already served by Tailscale Serve for something else*'
        Set-Paths $f $false; $f.State.ServeResponses.Enqueue((& $funnelled))
        Invoke-Install $f
        $f.State.ServeResponses.Enqueue((& $funnelled))
        Invoke-Install $f -Uninstall
        $f.State.Events | Should -Contain 'remove:wms-llama-swap'
        @(Get-ServeChanges $f).Count | Should -Be 0
    }

    It 'T3 treats a listener without any handler as something else' {
        Set-Paths $f
        $f.State.ServeResponses.Enqueue((New-PathStatus @()))
        { Invoke-Install $f } | Should -Throw '*Port 443 is already served by Tailscale Serve for something else*'
        Set-Paths $f $false; $f.State.ServeResponses.Enqueue((New-PathStatus @()))
        Invoke-Install $f
        @(Get-ServeChanges $f).Count | Should -Be 0
    }

    It 'T6 reports a port that still holds a mount after it was turned off' {
        Assert-InitialInstall $f; Set-Paths $f $false
        $f.State.ServeResponses.Enqueue((New-PathStatus)); $f.State.ServeResponses.Enqueue((New-PathStatus @('/')))
        { Invoke-Install $f } | Should -Throw '*Tailscale Serve may still publish port 443.*'
        $f.State.ServeResponses.Enqueue((New-PathStatus)); $f.State.ServeResponses.Enqueue((New-PathStatus @('/bulk/v1/models')))
        $output = @(Invoke-Install $f -Uninstall)
        ($output -join ' ') | Should -Match 'Warning: Tailscale Serve may still publish port 443'
        @($f.State.Events | Where-Object { $_ -eq 'serve:off:443' }).Count | Should -Be 2
    }

    It 'T4 changes nothing when all three are ours' {
        Set-Paths $f
        $f.State.ServeResponses.Enqueue((New-PathStatus))
        $output = @(Invoke-Install $f)
        ($output -join ' ') | Should -Match 'Tailscale Serve already publishes'
        @(Get-ServeChanges $f).Count | Should -Be 0
    }

    It 'T5 throws when the status afterwards lacks a path' {
        Set-Paths $f
        Add-ServeResponse $f @{}; $f.State.ServeResponses.Enqueue((New-PathStatus @('/', '/bulk/v1/models')))
        { Invoke-Install $f } | Should -Throw '*Tailscale Serve did not publish http://127.0.0.1:8410 on port 443.*'
    }

    It 'T6 turns off a port that is all or partly ours, and leaves a foreign one: <Name>' -TestCases @(
        @{ Name = 'all ours'; Mounts = @('/', '/bulk/v1/models', '/bulk/v1/embeddings'); Foreign = $false; Off = 1 },
        @{ Name = 'only the root'; Mounts = @('/'); Foreign = $false; Off = 1 },
        @{ Name = 'only a path'; Mounts = @('/bulk/v1/models'); Foreign = $false; Off = 1 },
        @{ Name = 'one foreign mount'; Mounts = @('/'); Foreign = $true; Off = 0 }
    ) {
        param($Name, $Mounts, $Foreign, $Off)
        foreach ($uninstall in @($false, $true)) {
            $case = New-ModelFixture (Join-Path $TestDrive ([guid]::NewGuid().ToString()))
            Assert-InitialInstall $case; Set-Paths $case $uninstall
            $status = New-PathStatus $Mounts
            if ($Foreign) { $status.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/other'] = @{ Proxy = 'http://127.0.0.1:3000' } }
            $case.State.ServeResponses.Enqueue($status); Add-ServeResponse $case @{}
            Invoke-Install $case -Uninstall:$uninstall
            @($case.State.Events | Where-Object { $_ -eq 'serve:off:443' }).Count | Should -Be $Off
            @($case.State.Events | Where-Object { $_ -like 'serve:set:*' }).Count | Should -Be 0
        }
    }

    It 'T7 runs the exact words for the root and for each path' {
        Set-Paths $f; $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 '{}'
        Set-FakeResponse $dir 5 ((New-PathStatus).Config | ConvertTo-Json -Depth 10 -Compress)
        Invoke-Install $f
        @((Get-FakeCalls $dir) | Where-Object { $_ -ne 'status --json --peers=false' }) | Should -Be @(
            'serve status --json',
            'serve --bg --yes --https=443 http://127.0.0.1:8410',
            'serve --bg --yes --https=443 --set-path=/bulk/v1/embeddings http://127.0.0.1:8410/upstream/embed-bulk/v1/embeddings',
            'serve --bg --yes --https=443 --set-path=/bulk/v1/models http://127.0.0.1:8410/v1/models',
            'serve status --json')
    }

    It 'publishes the two bulk paths in the repository configuration' {
        $real = Import-PowerShellDataFile (Join-Path (Split-Path $PSScriptRoot) 'config.psd1')
        @($real.Publish.Paths.Keys | Sort-Object) | Should -Be @('/bulk/v1/embeddings', '/bulk/v1/models')
        $real.Publish.Paths['/bulk/v1/models'] | Should -BeExactly '/v1/models'
        $real.Publish.Paths['/bulk/v1/embeddings'] | Should -BeExactly '/upstream/embed-bulk/v1/embeddings'
    }
    It 'P1 publishes only after a fresh install is complete' {
        Set-Publish $f $true
        Add-ServeResponse $f @{}
        $f.State.ServeResponses.Enqueue((New-ServeStatus))
        $output = @(Invoke-Install $f)
        $f.State.Events | Should -Contain 'serve:set:443:http://127.0.0.1:8410'
        $f.State.Events | Should -Contain 'serve:manifest:complete'
        $output | Should -Contain 'Published http://127.0.0.1:8410 at https port 443.'
    }

    It 'P2 keeps an already published no-change install' {
        Assert-InitialInstall $f; Set-Publish $f $true
        $f.State.ServeResponses.Enqueue((New-ServeStatus))
        $output = @(Invoke-Install $f)
        ($output -join ' ') | Should -Match 'Tailscale Serve already publishes'
        $output | Should -Contain 'No changes required.'
        @($f.State.Events | Where-Object { $_ -match '^serve:(set|off):' }).Count | Should -Be 0
    }

    It 'P3 reaches publishing on the no-change path' {
        Assert-InitialInstall $f; Set-Publish $f $true
        Add-ServeResponse $f @{}; $f.State.ServeResponses.Enqueue((New-ServeStatus))
        $output = @(Invoke-Install $f)
        $output | Should -Contain 'No changes required.'
        $f.State.Events | Should -Contain 'serve:set:443:http://127.0.0.1:8410'
    }

    It 'P4 refuses every foreign or unsafe port shape: <Name>' -TestCases @(
        @{ Name = 'other target'; Change = { param($s) $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/'].Proxy = 'http://127.0.0.1:3000' }; Detail = 'http://127.0.0.1:3000' },
        @{ Name = 'TCP forward'; Change = { param($s) $s.Config.TCP['443'] = @{ TCPForward = '127.0.0.1:22' }; $s.Config.Web.Clear() }; Detail = '127.0.0.1:22' },
        @{ Name = 'plain HTTP'; Change = { param($s) $s.Config.TCP['443'].HTTP = $true }; Detail = 'HTTP' },
        @{ Name = 'second mount'; Change = { param($s) $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/foo'] = @{ Proxy = 'http://127.0.0.1:3000' } }; Detail = '/foo' },
        @{ Name = 'Funnel'; Change = { param($s) $s.Config.AllowFunnel = @{ 'wsopticon1.tail4cf2f3.ts.net:443' = $true } }; Detail = 'Funnel' },
        @{ Name = 'Funnel with case variation'; Change = { param($s) $s.Config.AllowFunnel = @{ 'WSOPTICON1.tail4cf2f3.ts.net:443' = $true } }; Detail = 'Funnel' },
        @{ Name = 'other host'; Change = { param($s) $s.Config.Web['other.tail4cf2f3.ts.net:443'] = $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443']; $s.Config.Web.Remove('wsopticon1.tail4cf2f3.ts.net:443') }; Detail = 'other.tail4cf2f3.ts.net' }
    ) {
        param($Name, $Change, $Detail)
        Set-Publish $f $true
        $status = New-ServeStatus; & $Change $status
        $f.State.ServeResponses.Enqueue($status)
        { Invoke-Install $f } | Should -Throw "*Port 443 is already served*$Detail*"
        @($f.State.Events | Where-Object { $_ -match '^serve:(set|off):' }).Count | Should -Be 0
    }

    It 'P5 refuses an unconfirmed set while keeping the installed manifest complete' {
        Set-Publish $f $true; Add-ServeResponse $f @{}; Add-ServeResponse $f @{}
        { Invoke-Install $f } | Should -Throw '*Tailscale Serve did not publish http://127.0.0.1:8410 on port 443.*'
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P6 removes our mapping and confirms its absence' {
        $f.State.ServeResponses.Enqueue((New-ServeStatus)); Add-ServeResponse $f @{}
        Invoke-Install $f
        $f.State.Events | Should -Contain 'serve:off:443'
    }
    It 'P6 refuses an unconfirmed off' {
        $f.State.ServeResponses.Enqueue((New-ServeStatus)); $f.State.ServeResponses.Enqueue((New-ServeStatus))
        { Invoke-Install $f } | Should -Throw '*still*443*'
    }

    It 'P7 leaves foreign and empty mappings alone: <Name>' -TestCases @(
        @{ Name = 'other target'; Change = { param($s) $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/'].Proxy = 'http://127.0.0.1:3000' } },
        @{ Name = 'second mount'; Change = { param($s) $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/foo'] = @{ Proxy = 'http://127.0.0.1:3000' } } },
        @{ Name = 'Funnel'; Change = { param($s) $s.Config.AllowFunnel = @{ 'wsopticon1.tail4cf2f3.ts.net:443' = $true } } },
        @{ Name = 'Funnel with case variation'; Change = { param($s) $s.Config.AllowFunnel = @{ 'WSOPTICON1.tail4cf2f3.ts.net:443' = $true } } },
        @{ Name = 'empty'; Change = { param($s) $s.Config = @{} } }
    ) {
        param($Name, $Change)
        $status = New-ServeStatus; & $Change $status; $f.State.ServeResponses.Enqueue($status)
        Invoke-Install $f
        @($f.State.Events | Where-Object { $_ -match '^serve:(set|off):' }).Count | Should -Be 0
        $f.State.Events | Should -Contain 'serve:status'
    }

    It 'P8 ignores missing Tailscale when disabled and refuses it when enabled' {
        $f.State.ServeResponses.Enqueue((New-ServeStatus -Absent)); Invoke-Install $f
        @($f.State.Events | Where-Object { $_ -match '^serve:(set|off):' }).Count | Should -Be 0
        Set-Publish $f $true; $f.State.ServeResponses.Enqueue((New-ServeStatus -Absent))
        { Invoke-Install $f } | Should -Throw '*Tailscale is not installed; Publish.Enabled needs it.*'
    }
    It 'P8a warns on a disabled initial status outage but throws when enabled' {
        $f.State.ServeResponses.Enqueue('failed to connect to local tailscaled')
        $output = @(Invoke-Install $f)
        ($output -join ' ') | Should -Match 'Warning: could not read Tailscale Serve status.*failed to connect to local tailscaled'
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        Set-Publish $f $true; $f.State.ServeResponses.Enqueue('failed to connect to local tailscaled')
        { Invoke-Install $f } | Should -Throw '*failed to connect to local tailscaled*'
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }
    It 'P8a throws on a failed readback after off' {
        $f.State.ServeResponses.Enqueue((New-ServeStatus)); $f.State.ServeResponses.Enqueue('failed to connect to local tailscaled')
        { Invoke-Install $f } | Should -Throw '*failed to connect to local tailscaled*'
    }
    It 'P9 treats absent Publish as disabled' {
        $f.Config.ContainsKey('Publish') | Should -BeFalse
        $f.State.ServeResponses.Enqueue((New-ServeStatus)); Add-ServeResponse $f @{}
        Invoke-Install $f
        $f.State.Events | Should -Contain 'serve:off:443'
    }
    It 'P10 uses the configured HTTPS port' {
        Set-Publish $f $true 8443
        $f.State.ServeResponses.Enqueue((New-ServeStatus)); $f.State.ServeResponses.Enqueue((New-ServeStatus -Port 8443))
        Invoke-Install $f
        $f.State.Events | Should -Contain 'serve:set:8443:http://127.0.0.1:8410'
    }

    It 'P11 removes our mapping before stopping and removing the service' {
        Assert-InitialInstall $f; $f.State.ServeResponses.Enqueue((New-ServeStatus))
        Invoke-Install $f -Uninstall
        $events = @($f.State.Events)
        $events | Should -Contain 'serve:off:443'
        $events.IndexOf('serve:off:443') | Should -BeLessThan $events.IndexOf('stop:wms-llama-swap')
        $events.IndexOf('serve:off:443') | Should -BeLessThan $events.IndexOf('remove:wms-llama-swap')
    }
    It 'P11 leaves foreign or unavailable Serve alone on uninstall: <Name>' -TestCases @(
        @{ Name = 'other target'; Change = { param($s) $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/'].Proxy = 'http://127.0.0.1:3000' } },
        @{ Name = 'second mount'; Change = { param($s) $s.Config.Web['wsopticon1.tail4cf2f3.ts.net:443'].Handlers['/foo'] = @{ Proxy = 'http://127.0.0.1:3000' } } },
        @{ Name = 'not installed'; Change = { param($s) $s.Installed = $false } }
    ) {
        param($Name, $Change)
        Assert-InitialInstall $f
        $status = New-ServeStatus; & $Change $status; $f.State.ServeResponses.Enqueue($status)
        Invoke-Install $f -Uninstall
        $f.State.Events | Should -Not -Contain 'serve:off:443'
        $f.State.Events | Should -Contain 'stop:wms-llama-swap'
        $f.State.Events | Should -Contain 'remove:wms-llama-swap'
    }
    It 'P11 warns and continues uninstall after a status failure' {
        Assert-InitialInstall $f; $f.State.ServeResponses.Enqueue('failed to connect to local tailscaled')
        $output = @(Invoke-Install $f -Uninstall)
        ($output -join ' ') | Should -Match 'Warning: Tailscale Serve may still publish port 443.*tailscale serve --yes --https=443 off'
        $f.State.Events | Should -Contain 'stop:wms-llama-swap'
        $f.State.Events | Should -Contain 'remove:wms-llama-swap'
    }
    It 'P11 warns and continues uninstall after an off failure' {
        Assert-InitialInstall $f; $f.State.ServeResponses.Enqueue((New-ServeStatus))
        $f.Params.ServeOffAction = { param($port) throw 'handler does not exist' }
        $output = @(Invoke-Install $f -Uninstall)
        ($output -join ' ') | Should -Match 'Warning: Tailscale Serve may still publish port 443.*tailscale serve --yes --https=443 off'
        $f.State.Events | Should -Contain 'stop:wms-llama-swap'
        $f.State.Events | Should -Contain 'remove:wms-llama-swap'
    }

    It 'P12 invokes exactly the background Serve words and reads DNS name' {
        Set-Publish $f $true; $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 '{}'
        Set-FakeResponse $dir 3 ((New-ServeStatus).Config | ConvertTo-Json -Depth 10 -Compress)
        Invoke-Install $f
        $calls = Get-FakeCalls $dir
        @($calls | Where-Object { $_ -ne 'status --json --peers=false' }) | Should -Be @('serve status --json', 'serve --bg --yes --https=443 http://127.0.0.1:8410', 'serve status --json')
        $calls | Should -Contain 'status --json --peers=false'
    }
    It 'P13 invokes exactly the port off words between two status reads' {
        $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 ((New-ServeStatus).Config | ConvertTo-Json -Depth 10 -Compress)
        Set-FakeResponse $dir 3 '{}'
        Invoke-Install $f
        @((Get-FakeCalls $dir) | Where-Object { $_ -ne 'status --json --peers=false' }) | Should -Be @('serve status --json', 'serve --yes --https=443 off', 'serve status --json')
    }
    It 'P14 propagates command failures: <Name>' -TestCases @(
        @{ Name = 'status'; Enabled = $true; First = ''; Second = ''; ErrorText = 'failed to connect to local tailscaled'; ErrorAt = 1 },
        @{ Name = 'set'; Enabled = $true; First = '{}'; Second = ''; ErrorText = 'serve config denied'; ErrorAt = 2 },
        @{ Name = 'off'; Enabled = $false; First = '{"TCP":{"443":{"HTTPS":true}},"Web":{"wsopticon1.tail4cf2f3.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8410"}}}}}'; Second = ''; ErrorText = 'handler does not exist'; ErrorAt = 2 }
    ) {
        param($Name, $Enabled, $First, $Second, $ErrorText, $ErrorAt)
        Set-Publish $f $Enabled; $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 $First $(if ($ErrorAt -eq 1) { $ErrorText }) $(if ($ErrorAt -eq 1) { 1 } else { 0 })
        if ($ErrorAt -eq 2) { Set-FakeResponse $dir 2 $Second $ErrorText 1 }
        { Invoke-Install $f } | Should -Throw "*$ErrorText*"
    }
    It 'P15 treats a missing tailscale binary as not installed when disabled' {
        $empty = Join-Path (Split-Path $f.ConfigPath) 'empty-path'; New-Item -ItemType Directory -Path $empty | Out-Null
        Use-DefaultServeActions $f; $env:PATH = $empty
        { Invoke-Install $f } | Should -Not -Throw
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        Set-Publish $f $true
        { Invoke-Install $f } | Should -Throw '*Tailscale is not installed; Publish.Enabled needs it.*'
    }
    It 'P17 reads null as no Serve config when enabled and disabled' {
        Set-Publish $f $true; $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 'null'
        Set-FakeResponse $dir 3 ((New-ServeStatus).Config | ConvertTo-Json -Depth 10 -Compress)
        Invoke-Install $f
        (Get-FakeCalls $dir) | Should -Contain 'serve --bg --yes --https=443 http://127.0.0.1:8410'
        Set-Publish $f $false
        $dir2 = New-FakeTailscale $f; Remove-Item (Join-Path $dir2 'count') -ErrorAction SilentlyContinue
        Set-FakeResponse $dir2 1 'null'
        $output = @(Invoke-Install $f)
        ($output -join ' ') | Should -Not -Match 'Warning'
        (Get-FakeCalls $dir2) | Should -Not -Contain 'serve --yes --https=443 off'
    }
    It 'P17 accepts null as the confirmed result of off' {
        $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 ((New-ServeStatus).Config | ConvertTo-Json -Depth 10 -Compress)
        Set-FakeResponse $dir 3 'null'
        { Invoke-Install $f } | Should -Not -Throw
    }
    It 'P18 parses stdout JSON despite a stderr warning' {
        $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 '{}' 'Warning: client version differs'
        $output = @(Invoke-Install $f)
        ($output -join ' ') | Should -Not -Match 'Warning:'
        (Get-FakeCalls $dir) | Should -Contain 'serve status --json'
    }
    It 'P18 publishes with a stderr warning on the first status call' {
        Set-Publish $f $true; $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 '{}' 'Warning: client version differs'
        Set-FakeResponse $dir 3 ((New-ServeStatus).Config | ConvertTo-Json -Depth 10 -Compress)
        $output = @(Invoke-Install $f)
        $output | Should -Contain 'Published http://127.0.0.1:8410 at https port 443.'
        (Get-FakeCalls $dir) | Should -Contain 'serve --bg --yes --https=443 http://127.0.0.1:8410'
    }
    It 'P19 kills a hung Serve command tree within the requested timeout' {
        Set-Publish $f $true; $dir = New-FakeTailscale $f
        Set-FakeResponse $dir 1 '{}'; [IO.File]::WriteAllText((Join-Path $dir 'sleep.2'), '1')
        $f.Params.ServeTimeoutSeconds = 2
        $clock = [Diagnostics.Stopwatch]::StartNew()
        { Invoke-Install $f } | Should -Throw '*did not finish within 2 seconds*'
        $childPid = [int] (Get-Content (Join-Path $dir 'child.2') -Raw)
        $stopped = $false
        for ($i = 0; $i -lt 20; $i++) {
            $procFile = "/proc/$childPid/stat"
            if (-not (Test-Path $procFile) -or (Get-Content $procFile -Raw).Split(' ')[2] -eq 'Z') { $stopped = $true; break }
            Start-Sleep -Milliseconds 100
        }
        try { $stopped | Should -BeTrue }
        finally { if (-not $stopped) { Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue } }
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 10
    }
    It 'P16 never invokes Tailscale reset, clear, up or down in any fake call log' {
        $script:FakeTailscaleLogs.Count | Should -BeGreaterThan 0
        $forbidden = @()
        foreach ($log in $script:FakeTailscaleLogs) {
            foreach ($call in (Get-Content $log)) {
                $words = @($call -split ' ' | Where-Object { $_ -and -not $_.StartsWith('-') })
                $forbidden += @($words | Where-Object { $_ -in @('reset', 'clear', 'up', 'down') })
            }
        }
        $forbidden.Count | Should -Be 0
    }
}

Describe 'python services' {
    BeforeEach {
        $script:f = New-ModelFixture (Join-Path $TestDrive ([guid]::NewGuid().ToString()))
        $script:services = @('gliner', 'minicheck')
        $script:rules = @('SYSTEM:FullControl', 'Administrators:FullControl', 'Users:Read', 'Inheritance:Disabled')
    }

    It 'P1 places Python, model data, sources and punkt_tab, builds both environments and checks them before the start' {
        Invoke-Install $f
        $events = @($f.State.Events)
        $m = Get-Manifest $f
        $m.State | Should -BeExactly 'complete'
        $current = Join-Path $f.Destination 'bin/python/current'
        Get-FileText (Join-Path $current 'python.exe') | Should -BeExactly 'python-3.12.16'
        $m.PythonHash | Should -BeExactly (Get-PythonHash $current)
        $m.PythonVersion | Should -BeExactly '3.12.16'
        foreach ($service in $services) {
            foreach ($file in $f.Config.Services[$service].HfFiles) {
                $repo = Join-Path $f.HfRoot "hub/models--$($file.Repo.Replace('/', '--'))"
                Get-FileText (Join-Path $repo "snapshots/$($file.Commit)/$($file.Path)") | Should -BeExactly "hf:$($file.Repo)/$($file.Path)"
                Get-FileText (Join-Path $repo 'refs/main') | Should -BeExactly $file.Commit
            }
        }
        $servicesRoot = Join-Path $f.Destination "services/$($m.ServicesHash)"
        foreach ($source in $f.Config.Services.minicheck.Sources) { Get-FileText (Join-Path $servicesRoot "minicheck/$($source.Name)") | Should -BeExactly "source:$($source.Name)" }
        Get-FileText (Join-Path $servicesRoot 'workstation/wms_services/__main__.py') | Should -BeExactly (Get-FileText (Join-Path $f.ServicesSource '__main__.py'))
        Get-FileText (Join-Path $f.NltkRoot 'tokenizers/punkt_tab/english/collocations.tab') | Should -BeExactly 'punkt'
        Test-Path -LiteralPath (Join-Path $f.NltkRoot 'tokenizers/punkt') -PathType Container | Should -BeTrue
        @(Get-ChildItem -LiteralPath (Join-Path $f.NltkRoot 'tokenizers/punkt') -Force).Count | Should -Be 0
        $wheels = Join-Path $f.Cache 'wheels'
        foreach ($service in $services) {
            $lock = Join-Path $f.CaseRoot $f.Config.Services[$service].Lock
            $envName = "$service-$(Get-EnvKey $f $service)"
            $environment = Join-Path $f.PyRoot $envName
            $download = "pip:download --only-binary :all: --require-hashes --no-deps -r $lock -d $wheels --extra-index-url https://download.pytorch.org/whl/cu128"
            $install = "pip:install --no-index --find-links $wheels --require-hashes --no-deps --only-binary :all: --target $environment.partial -r $lock"
            $events | Should -Contain $download
            $events | Should -Contain $install
            $events.IndexOf($download) | Should -BeLessThan $events.IndexOf($install)
            Test-Path -LiteralPath (Join-Path $environment '.complete') | Should -BeTrue
            $m.Envs.$service | Should -BeExactly $envName
            $events.IndexOf("precheck:$service") | Should -BeLessThan $events.IndexOf('start:wms-llama-swap')
            $f.State.PrecheckArgs[$service] | Should -Be @((Join-Path $f.Destination 'bin/python/staging/python.exe'), '-B', '-I', (Join-Path $servicesRoot 'workstation/wms_services/__main__.py'), '--service', $service, '--packages', $environment, '--hf-home', $f.HfRoot, '--nltk-data', $f.NltkRoot, '--check')
        }
    }

    It 'P2 writes each service entry with the exact command and five group members' {
        Invoke-Install $f
        $yaml = Get-Yaml $f
        $m = Get-Manifest $f
        $dest = $f.Destination.Replace('\', '/')
        @($yaml.models.Keys | Sort-Object) | Should -Be @('embed', 'gen', 'gliner', 'minicheck', 'rerank')
        foreach ($service in $services) {
            $entry = $yaml.models[$service]
            $entry.cmd | Should -BeExactly "$dest/bin/python/current/python.exe -B -I $dest/services/$($m.ServicesHash)/workstation/wms_services/__main__.py --service $service --packages $($f.PyRoot)/$service-$(Get-EnvKey $f $service) --hf-home $($f.HfRoot) --nltk-data $($f.NltkRoot) --port `${PORT}"
            $entry.cmd | Should -Not -Match '\\'
            $entry.proxy | Should -BeExactly 'http://127.0.0.1:${PORT}'
            $entry.ttl | Should -Be 600
            $entry.concurrencyLimit | Should -Be 10
        }
        @($yaml.groups.card.members | Sort-Object) | Should -Be @('gen', 'gliner', 'minicheck', 'rerank')
        $yaml.healthCheckTimeout | Should -Be 300
    }

    It 'P2 refuses a space or quote in <Root> before any download' -ForEach @(
        @{ Root = 'PyRoot'; Leaf = 'py root' }
        @{ Root = 'HfRoot'; Leaf = "hf'root" }
        @{ Root = 'NltkRoot'; Leaf = 'nltk"root' }
        @{ Root = 'DestinationRoot'; Leaf = 'dest root' }
    ) {
        $f.Params[$Root] = Join-Path $f.CaseRoot $Leaf
        { Invoke-Install $f } | Should -Throw "*$Root*"
        @($f.State.Events | Where-Object { $_ -like 'download:*' }).Count | Should -Be 0
        Test-Path -LiteralPath $f.Destination | Should -BeFalse
    }

    It 'P3 checks each service once after the start and changes nothing on a rerun' {
        Invoke-Install $f
        $events = @($f.State.Events)
        foreach ($service in $services) {
            Get-EventCount $f "servicecheck:$service" | Should -Be 1
            $events.IndexOf("servicecheck:$service") | Should -BeGreaterThan $events.IndexOf('start:wms-llama-swap')
        }
        # The check gets the configured health-check timeout plus 30 seconds and waits through a busy service.
        ($f.State.ServiceCheckCalls -join ',') | Should -BeExactly 'gliner:330:False,minicheck:330:False'
        $f.State.Events.Clear()
        @(Invoke-Install $f) | Should -Be @('No changes required.')
        @($f.State.Events | Where-Object { $_ -match '^(pip|pyversion|precheck|servicecheck|stop|start):' }).Count | Should -Be 0
    }

    It 'P4 rebuilds only the environment whose lock changed and removes the old folder' {
        Assert-InitialInstall $f
        $oldKey = Get-EnvKey $f 'gliner'
        $miniKey = Get-EnvKey $f 'minicheck'
        [IO.File]::AppendAllText((Join-Path $f.CaseRoot 'requirements/gliner.txt'), "regex==2026.11.1 \`n    --hash=sha256:cccc`n")
        Invoke-Install $f
        $newKey = Get-EnvKey $f 'gliner'
        $newKey | Should -Not -Be $oldKey
        $installs = @($f.State.Events | Where-Object { $_ -like 'pip:install*' })
        $installs.Count | Should -Be 1
        $installs[0] | Should -BeLike "*gliner-$newKey.partial*"
        (Get-Yaml $f).models.gliner.cmd | Should -BeLike "*--packages $($f.PyRoot)/gliner-$newKey *"
        foreach ($service in $services) { Get-EventCount $f "servicecheck:$service" | Should -Be 1 }
        Test-Path -LiteralPath (Join-Path $f.PyRoot "gliner-$oldKey") | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.PyRoot "gliner-$newKey/.complete") | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $f.PyRoot "minicheck-$miniKey/.complete") | Should -BeTrue
        (Get-Manifest $f).Envs.gliner | Should -BeExactly "gliner-$newKey"
    }

    It 'P5 copies changed service code to a new services folder and removes the old one' {
        Assert-InitialInstall $f
        $old = (Get-Manifest $f).ServicesHash
        [IO.File]::AppendAllText((Join-Path $f.ServicesSource 'cli.py'), "# changed`n")
        Invoke-Install $f
        $new = (Get-Manifest $f).ServicesHash
        $new | Should -Match '^[0-9a-f]{12}$'
        $new | Should -Not -Be $old
        Test-Path -LiteralPath (Join-Path $f.Destination "services/$new/.complete") | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $f.Destination "services/$old") | Should -BeFalse
        (Get-Yaml $f).models.minicheck.cmd | Should -BeLike "*/services/$new/workstation/*"
        foreach ($service in $services) { Get-EventCount $f "servicecheck:$service" | Should -Be 1 }
        Get-EventCount $f 'pip:*' | Should -Be 0
        Test-Path -LiteralPath (Join-Path $f.Destination 'config.yaml.previous') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.Destination 'wms-llama-swap.xml.previous') | Should -BeFalse
    }

    It 'P6 stages a new Python pin, rebuilds both environments and swaps through previous' {
        Assert-InitialInstall $f
        $oldHash = (Get-Manifest $f).PythonHash
        Set-NewPythonPin $f
        Invoke-Install $f
        $events = @($f.State.Events)
        $stop = $events.IndexOf('stop:wms-llama-swap')
        $events.IndexOf('pyversion:staging') | Should -BeLessThan $stop
        Get-EventCount $f 'pip:install*' | Should -Be 2
        $events.IndexOf('rename:current>previous') | Should -BeGreaterThan $stop
        $events.IndexOf('rename:staging>current') | Should -BeGreaterThan $events.IndexOf('rename:current>previous')
        $current = Join-Path $f.Destination 'bin/python/current'
        Get-FileText (Join-Path $current 'python.exe') | Should -BeExactly 'python-3.12.17'
        $m = Get-Manifest $f
        $m.PythonVersion | Should -BeExactly '3.12.17'
        $m.PythonHash | Should -BeExactly (Get-PythonHash $current)
        $m.PythonHash | Should -Not -Be $oldHash
        $m.StagedPythonHash | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath (Join-Path $f.Destination 'bin/python') -Directory | Select-Object -ExpandProperty Name) | Should -Be @('current')
        @(Get-ChildItem -LiteralPath $f.PyRoot -Directory | Select-Object -ExpandProperty Name | Sort-Object) | Should -Be @("gliner-$(Get-EnvKey $f 'gliner')", "minicheck-$(Get-EnvKey $f 'minicheck')")
    }

    It 'P7 rebuilds an environment whose .complete marker is missing' {
        Assert-InitialInstall $f
        $key = Get-EnvKey $f 'gliner'
        Remove-Item -Force -LiteralPath (Join-Path $f.PyRoot "gliner-$key/.complete")
        $output = @(Invoke-Install $f)
        $output | Should -Not -Contain 'No changes required.'
        $installs = @($f.State.Events | Where-Object { $_ -like 'pip:install*' })
        $installs.Count | Should -Be 1
        $installs[0] | Should -BeLike "*gliner-$key.partial*"
        Test-Path -LiteralPath (Join-Path $f.PyRoot "gliner-$key/.complete") | Should -BeTrue
    }

    It 'P8 throws before the stop when <Name> fails' -ForEach @(
        @{ Name = 'pip'; Flag = 'FailPip'; Message = '*pip failed*' }
        @{ Name = 'the Python version check'; Flag = 'FailPyVersion'; Message = '*Python version*3.12.17*' }
        @{ Name = 'the service --check'; Flag = 'FailPrecheck'; Message = '*gliner*exit 3*' }
    ) {
        Assert-InitialInstall $f
        $manifest = Get-FileText (Join-Path $f.Destination 'install-manifest.json')
        Set-NewPythonPin $f
        $f.State[$Flag] = $true
        { Invoke-Install $f } | Should -Throw $Message
        $f.State.Events | Should -Not -Contain 'stop:wms-llama-swap'
        Get-FileText (Join-Path $f.Destination 'bin/python/current/python.exe') | Should -BeExactly 'python-3.12.16'
        Get-FileText (Join-Path $f.Destination 'install-manifest.json') | Should -BeExactly $manifest
        if ($Flag -ne 'FailPrecheck') { @($f.State.Events | Where-Object { $_ -like 'rename:*.partial>*' }).Count | Should -Be 0 }
    }

    It 'P9 keeps the old folders and the live config when a service check fails after the start' {
        Assert-InitialInstall $f
        $live = Get-Bytes64 (Join-Path $f.Destination 'config.yaml')
        $oldKey = Get-EnvKey $f 'gliner'
        $oldServices = (Get-Manifest $f).ServicesHash
        [IO.File]::AppendAllText((Join-Path $f.CaseRoot 'requirements/gliner.txt'), "regex==2026.11.1 \`n    --hash=sha256:cccc`n")
        [IO.File]::AppendAllText((Join-Path $f.ServicesSource 'cli.py'), "# changed`n")
        $f.State.ServiceCheckFailures['gliner'] = 1
        { Invoke-Install $f } | Should -Throw '*service check gliner failed*'
        (Get-Manifest $f).State | Should -BeExactly 'partial'
        Get-Bytes64 (Join-Path $f.Destination 'config.yaml') | Should -BeExactly $live
        Test-Path -LiteralPath (Join-Path $f.PyRoot "gliner-$oldKey") | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $f.Destination "services/$oldServices") | Should -BeTrue
        Invoke-Install $f
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        Test-Path -LiteralPath (Join-Path $f.PyRoot "gliner-$oldKey") | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.Destination "services/$oldServices") | Should -BeFalse
    }

    It 'P10 puts back both binaries and both files when a llama check fails after a Python and llama change' {
        Assert-InitialInstall $f
        $before = Get-Manifest $f
        $config = Get-Bytes64 (Join-Path $f.Destination 'config.yaml')
        $xml = Get-Bytes64 (Join-Path $f.Destination 'wms-llama-swap.xml')
        Set-NewPythonPin $f
        Set-NewLlamaPin $f
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 503; Vector = @() })
        { Invoke-Install $f } | Should -Throw 'The embeddings check failed.'
        Get-EventCount $f 'stop:wms-llama-swap' | Should -Be 2
        Get-PythonHash (Join-Path $f.Destination 'bin/python/current') | Should -BeExactly $before.PythonHash
        Get-FileText (Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe') | Should -BeExactly 'llama-b12451'
        Get-Bytes64 (Join-Path $f.Destination 'config.yaml') | Should -BeExactly $config
        Get-Bytes64 (Join-Path $f.Destination 'wms-llama-swap.xml') | Should -BeExactly $xml
        $after = @(Get-EventsAfterLastStop $f)
        $after | Should -Contain 'start:wms-llama-swap'
        $after | Should -Contain 'embed'
        $m = Get-Manifest $f
        $m.State | Should -BeExactly 'partial'
        $m.PythonHash | Should -BeExactly $before.PythonHash
        $m.LlamaServerHash | Should -BeExactly $before.LlamaServerHash
    }

    It 'P11 refuses a wrong <Name> download and keeps nothing at its final path' -ForEach @(
        @{ Name = 'model file'; Kind = 'hf'; Wrong = 'short' }
        @{ Name = 'model file hash'; Kind = 'hf'; Wrong = 'same' }
        @{ Name = 'MiniCheck source'; Kind = 'source'; Wrong = 'short' }
        @{ Name = 'punkt_tab archive'; Kind = 'nltk'; Wrong = 'same' }
    ) {
        switch ($Kind) {
            'hf' { $pin = $f.Config.Services.gliner.HfFiles[0]; $url = "https://huggingface.co/$($pin.Repo)/resolve/$($pin.Commit)/$($pin.Path)"; $final = Join-Path $f.HfRoot "hub/models--urchade--gliner_multi-v2.1/snapshots/$($pin.Commit)/$($pin.Path)"; $label = $pin.Path }
            'source' { $pin = $f.Config.Services.minicheck.Sources[2]; $url = $pin.Url; $final = Join-Path $f.Cache "minicheck/$($pin.Name)"; $label = $pin.Name }
            'nltk' { $pin = $f.Config.Services.minicheck.Nltk; $url = $pin.Url; $final = Join-Path $f.Cache $pin.Name; $label = $pin.Name }
        }
        $f.State.WrongContent[$url] = if ($Wrong -eq 'short') { 'x' } else { 'x' * $pin.Size }
        { Invoke-Install $f } | Should -Throw "*$label*"
        Test-Path -LiteralPath $final | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.Destination 'services') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.NltkRoot 'tokenizers/punkt_tab') | Should -BeFalse
    }

    It 'P11 refuses a file whose size differs from its pin even when the content is right' {
        $f.Config.Services.minicheck.Sources[0].Size = 999
        Write-FixtureConfig $f.ConfigPath $f.Config
        { Invoke-Install $f } | Should -Throw '*Size mismatch for __init__.py*999*'
        Test-Path -LiteralPath (Join-Path $f.Cache 'minicheck/__init__.py') | Should -BeFalse
    }

    It 'P12 extracts tar.gz archives with tar.exe and zip archives with Expand-Archive' {
        $ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref] $null, [ref] $null)
        $assignment = $ast.Find({ param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$ExtractAction' }, $true)
        $extract = & ([scriptblock]::Create($assignment.Right.Extent.Text))
        $bin = Join-Path $f.CaseRoot 'fake-bin'
        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        $log = Join-Path $bin 'tar.log'
        [IO.File]::WriteAllText((Join-Path $bin 'tar.exe'), "#!/bin/sh`nprintf '%s\n' `"`$*`" >> '$log'`n")
        chmod +x (Join-Path $bin 'tar.exe')
        $oldPath = $env:PATH
        try {
            $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
            $tarball = Join-Path $f.CaseRoot 'x.tar.gz'
            [IO.File]::WriteAllText($tarball, 'tarball')
            $tarTarget = Join-Path $f.CaseRoot 'tar-out'
            & $extract $tarball $tarTarget
            @(Get-Content -LiteralPath $log) | Should -Be @("-xzf $tarball -C $tarTarget")
            $payload = Join-Path $f.CaseRoot 'payload.txt'
            [IO.File]::WriteAllText($payload, 'zipped')
            $zip = Join-Path $f.CaseRoot 'x.zip'
            Compress-Archive -LiteralPath $payload -DestinationPath $zip
            $zipTarget = Join-Path $f.CaseRoot 'zip-out'
            & $extract $zip $zipTarget
            Get-FileText (Join-Path $zipTarget 'payload.txt') | Should -BeExactly 'zipped'
            @(Get-Content -LiteralPath $log).Count | Should -Be 1
        } finally { $env:PATH = $oldPath }
    }

    It 'P13 keeps the data roots on uninstall' {
        Invoke-Install $f
        Invoke-Install $f -Uninstall
        Test-Path -LiteralPath $f.Destination | Should -BeFalse
        foreach ($root in @($f.PyRoot, $f.HfRoot, $f.NltkRoot)) { Test-Path -LiteralPath $root | Should -BeTrue }
    }

    It 'P13 refuses to uninstall a destination equal to or containing <Root>' -ForEach @(
        @{ Root = 'PyRoot' }
        @{ Root = 'HfRoot' }
        @{ Root = 'NltkRoot' }
    ) {
        Invoke-Install $f
        $outer = Join-Path $f.CaseRoot 'outer'
        foreach ($destination in @((Join-Path $outer 'data'), $outer)) {
            $f.Params[$Root] = Join-Path $outer 'data'
            $f.Params.DestinationRoot = $destination
            New-Item -ItemType Directory -Path $destination -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $f.Destination 'install-manifest.json') -Destination $destination
            $f.State.Events.Clear()
            { Invoke-Install $f -Uninstall } | Should -Throw '*Unsafe uninstall destination*'
            @($f.State.Events | Where-Object { $_ -like 'stop:*' -or $_ -like 'remove:*' }).Count | Should -Be 0
        }
    }

    It 'P14 asserts the model keys from the configuration' {
        Invoke-Install $f
        $expected = @(@($f.Config.Models.Keys) + @($f.Config.Services.Keys) | Sort-Object)
        $expected.Count | Should -Be 5
        @((Get-Yaml $f).models.Keys | Sort-Object) | Should -Be $expected
    }

    It 'P15 puts Python and the files back when the minicheck check fails after a Python change' {
        Assert-InitialInstall $f
        $before = Get-Manifest $f
        $config = Get-Bytes64 (Join-Path $f.Destination 'config.yaml')
        $xml = Get-Bytes64 (Join-Path $f.Destination 'wms-llama-swap.xml')
        Set-NewPythonPin $f
        $f.State.ServiceCheckFailures['minicheck'] = 1
        { Invoke-Install $f } | Should -Throw '*service check minicheck failed*'
        Get-Bytes64 (Join-Path $f.Destination 'config.yaml') | Should -BeExactly $config
        Get-Bytes64 (Join-Path $f.Destination 'wms-llama-swap.xml') | Should -BeExactly $xml
        Get-PythonHash (Join-Path $f.Destination 'bin/python/current') | Should -BeExactly $before.PythonHash
        $after = @(Get-EventsAfterLastStop $f)
        foreach ($event in @('start:wms-llama-swap', 'embed', 'servicecheck:gliner', 'servicecheck:minicheck')) { @($after | Where-Object { $_ -eq $event }).Count | Should -Be 1 }
        # The new install's checks wait through a busy service; the restored install's checks ask once.
        ($f.State.ServiceCheckCalls -join ',') | Should -BeExactly 'gliner:330:False,minicheck:330:False,gliner:330:True,minicheck:330:True'
        $m = Get-Manifest $f
        $m.State | Should -BeExactly 'partial'
        $m.PythonHash | Should -BeExactly $before.PythonHash
        $m.ServicesHash | Should -BeExactly $before.ServicesHash
        $m.Envs.gliner | Should -BeExactly $before.Envs.gliner
        $m.Envs.minicheck | Should -BeExactly $before.Envs.minicheck
    }

    It 'P15 says the restored install did not serve when its checks also fail' {
        Assert-InitialInstall $f
        Set-NewPythonPin $f
        $f.State.ServiceCheckFailures['minicheck'] = 2
        { Invoke-Install $f } | Should -Throw '*The restored install did not serve:*service check minicheck failed*'
    }

    It 'P16 restores a slice 3 install with embed only and restages Python on a passing rerun' {
        Assert-InitialInstall $f
        $liveYaml = Join-Path $f.Destination 'config.yaml'
        $liveXml = Join-Path $f.Destination 'wms-llama-swap.xml'
        [IO.File]::WriteAllText($liveYaml, 'three-model-config')
        [IO.File]::WriteAllText($liveXml, 'three-model-xml')
        $m = Get-Manifest $f
        foreach ($name in @('PythonHash', 'PythonVersion', 'StagedPythonHash', 'ServicesHash', 'Envs')) { $m.PSObject.Properties.Remove($name) }
        $m.Pins.PSObject.Properties.Remove('Python')
        $m.ConfigHash = (Get-FileHash -LiteralPath $liveYaml -Algorithm SHA256).Hash.ToLowerInvariant()
        $m.XmlHash = (Get-FileHash -LiteralPath $liveXml -Algorithm SHA256).Hash.ToLowerInvariant()
        Save-TestManifest $f $m
        $f.State.ServiceCheckFailures['gliner'] = 1
        { Invoke-Install $f } | Should -Throw '*service check gliner failed*'
        Get-FileText $liveYaml | Should -BeExactly 'three-model-config'
        Get-FileText $liveXml | Should -BeExactly 'three-model-xml'
        $after = @(Get-EventsAfterLastStop $f)
        @($after | Where-Object { $_ -eq 'embed' }).Count | Should -Be 1
        @($after | Where-Object { $_ -like 'servicecheck:*' }).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $f.Destination 'bin/python') | Should -BeTrue
        (Get-Manifest $f).State | Should -BeExactly 'partial'
        $f.State.Events.Clear()
        Invoke-Install $f
        $f.State.Events | Should -Contain 'pyversion:staging'
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        @(Get-ChildItem -LiteralPath (Join-Path $f.Destination 'bin/python') -Directory | Select-Object -ExpandProperty Name) | Should -Be @('current')
    }

    It 'P17 does not stop or restore after a failed first install, and a rerun completes' {
        $f.State.ServiceCheckFailures['gliner'] = 1
        { Invoke-Install $f } | Should -Throw '*service check gliner failed*'
        Get-EventCount $f 'stop:*' | Should -Be 0
        Get-EventCount $f 'embed' | Should -Be 1
        (Get-Manifest $f).State | Should -BeExactly 'partial'
        Invoke-Install $f
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P18 deletes a leftover .partial and a final folder without .complete, and marks .complete before the rename' {
        Assert-InitialInstall $f
        $gliner = "gliner-$(Get-EnvKey $f 'gliner')"
        $minicheck = "minicheck-$(Get-EnvKey $f 'minicheck')"
        $hash = (Get-Manifest $f).ServicesHash
        Move-Item -LiteralPath (Join-Path $f.PyRoot $gliner) -Destination (Join-Path $f.PyRoot "$gliner.partial")
        [IO.File]::WriteAllText((Join-Path $f.PyRoot "$gliner.partial/stale.txt"), 'stale')
        Remove-Item -Force -LiteralPath (Join-Path $f.PyRoot "$minicheck/.complete")
        [IO.File]::WriteAllText((Join-Path $f.PyRoot "$minicheck/stale.txt"), 'stale')
        $servicesRoot = Join-Path $f.Destination 'services'
        Move-Item -LiteralPath (Join-Path $servicesRoot $hash) -Destination (Join-Path $servicesRoot "$hash.partial")
        [IO.File]::WriteAllText((Join-Path $servicesRoot "$hash.partial/stale.txt"), 'stale')
        Invoke-Install $f
        foreach ($folder in @((Join-Path $f.PyRoot $gliner), (Join-Path $f.PyRoot $minicheck), (Join-Path $servicesRoot $hash))) {
            Test-Path -LiteralPath (Join-Path $folder '.complete') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $folder 'stale.txt') | Should -BeFalse
            Test-Path -LiteralPath "$folder.partial" | Should -BeFalse
        }
        foreach ($key in @("$gliner.partial>$gliner", "$minicheck.partial>$minicheck", "$hash.partial>$hash")) { $f.State.Events | Should -Contain "complete-before-rename:$key" }
    }

    It 'P19 removes only unused environment and services folders with the installer''s names' {
        foreach ($name in @('notes', 'gliner-old', 'gliner-0123456789ab', 'minicheck-0123456789ab.partial')) { New-Item -ItemType Directory -Path (Join-Path $f.PyRoot $name) -Force | Out-Null }
        foreach ($name in @('keep-me', '0123456789ab')) { New-Item -ItemType Directory -Path (Join-Path $f.Destination "services/$name") -Force | Out-Null }
        Invoke-Install $f
        Test-Path -LiteralPath (Join-Path $f.PyRoot 'notes') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $f.PyRoot 'gliner-old') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $f.PyRoot 'gliner-0123456789ab') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.PyRoot 'minicheck-0123456789ab.partial') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.Destination 'services/keep-me') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $f.Destination 'services/0123456789ab') | Should -BeFalse
    }

    It 'P20 sets the destination''s permissions on each data root' {
        Invoke-Install $f
        foreach ($root in @($f.Destination, $f.PyRoot, $f.HfRoot, $f.NltkRoot)) { $f.State.RulesByPath[$root] | Should -Be $rules }
    }

    It 'P21 checks <Name> through the real service check' -ForEach @(
        @{ Name = 'a gliner answer with entities'; Service = 'gliner'; Responses = @(@{ Status = 200; Body = '{"entities":[{"start":0,"end":5,"text":"Alice","label":"person","score":0.9}]}' }); Throws = $null; Waits = @(); Once = $false }
        @{ Name = 'a supported minicheck pair'; Service = 'minicheck'; Responses = @(@{ Status = 200; Body = '{"results":[{"label":1,"support_prob":0.93}]}' }); Throws = $null; Waits = @(); Once = $false }
        @{ Name = 'a minicheck label 0'; Service = 'minicheck'; Responses = @(@{ Status = 200; Body = '{"results":[{"label":0,"support_prob":0.1}]}' }); Throws = '*minicheck*label*'; Waits = @(); Once = $false }
        @{ Name = 'a gliner answer with no entities'; Service = 'gliner'; Responses = @(@{ Status = 200; Body = '{"entities":[]}' }); Throws = '*gliner*entit*'; Waits = @(); Once = $false }
        @{ Name = 'two 429 answers before a 200'; Service = 'gliner'; Responses = @(@{ Status = 429; Body = '{}'; RetryAfter = 1 }, @{ Status = 429; Body = '{}'; RetryAfter = 1 }, @{ Status = 200; Body = '{"entities":[{"start":0,"end":5,"text":"Alice","label":"person","score":0.9}]}' }); Throws = $null; Waits = @(1, 1); Once = $false }
        @{ Name = 'a long Retry-After capped at 30'; Service = 'gliner'; Responses = @(@{ Status = 429; Body = '{}'; RetryAfter = 90 }, @{ Status = 200; Body = '{"entities":[{"start":0,"end":5,"text":"Alice","label":"person","score":0.9}]}' }); Throws = $null; Waits = @(30); Once = $false }
        @{ Name = 'four 503 answers'; Service = 'minicheck'; Responses = @(@{ Status = 503; Body = 'busy' }, @{ Status = 503; Body = 'busy' }, @{ Status = 503; Body = 'busy' }, @{ Status = 503; Body = 'busy' }); Throws = '*503*busy*'; Waits = @(5, 5, 5); Once = $false }
        @{ Name = 'a 502 before a 200'; Service = 'minicheck'; Responses = @(@{ Status = 502; Body = 'bad gateway' }, @{ Status = 200; Body = '{"results":[{"label":1,"support_prob":0.93}]}' }); Throws = $null; Waits = @(); Once = $false }
        @{ Name = 'a 500 at once'; Service = 'gliner'; Responses = @(@{ Status = 500; Body = 'boom' }); Throws = '*500*boom*'; Waits = @(); Once = $false }
        @{ Name = 'a 504 before a 200'; Service = 'minicheck'; Responses = @(@{ Status = 504; Body = 'gateway timeout' }, @{ Status = 200; Body = '{"results":[{"label":1,"support_prob":0.93}]}' }); Throws = $null; Waits = @(); Once = $false }
        @{ Name = 'a 503 checked once'; Service = 'minicheck'; Responses = @(@{ Status = 503; Body = 'busy' }, @{ Status = 200; Body = '{"results":[{"label":1,"support_prob":0.93}]}' }); Throws = '*503*busy*'; Waits = @(); Once = $true }
        @{ Name = 'a 429 checked once'; Service = 'gliner'; Responses = @(@{ Status = 429; Body = 'slow down'; RetryAfter = 1 }, @{ Status = 200; Body = '{"entities":[{"start":0,"end":5,"text":"Alice","label":"person","score":0.9}]}' }); Throws = '*429*slow down*'; Waits = @(); Once = $true }
        @{ Name = 'a body that is not JSON'; Service = 'gliner'; Responses = @(@{ Status = 200; Body = 'plain text' }); Throws = '*body that is not JSON*plain text*'; Waits = @(); Once = $false }
    ) {
        . ([scriptblock]::Create((Get-InstallerFunction 'Invoke-ServiceCheck')))
        $stub = Start-StubServer $Responses
        # The case table's Waits and Once are the expected values; the waits the check asks for are collected apart from them.
        $seen = [Collections.Generic.List[int]]::new()
        try {
            $check = { Invoke-ServiceCheck -Name $Service -BaseUrl $stub.BaseUrl -TimeoutSeconds 30 -Wait { param($seconds) $seen.Add($seconds) } -Once:$Once }
            if ($Throws) { $check | Should -Throw $Throws } else { & $check }
            # The stub records a request before it answers, so every real request is in by now. Stopping the
            # listener while it still waits for one more request makes it record a request nobody sent.
            $requests = @($stub.Requests.ToArray())
        } finally { Stop-StubServer $stub }
        ($seen -join ',') | Should -BeExactly ($Waits -join ',')
        $requests.Count | Should -Be $(if ($Once) { 1 } else { $Responses.Count })
        $body = $requests[0].Body | ConvertFrom-Json
        if ($Service -eq 'gliner') {
            $requests[0].Path | Should -BeExactly '/upstream/gliner/predict'
            $body.text | Should -Not -BeNullOrEmpty
            @($body.labels).Count | Should -BeGreaterThan 0
        } else {
            $requests[0].Path | Should -BeExactly '/upstream/minicheck/score'
            @($body.claims) | Should -Be @('The backup finished in 14 minutes.')
            @($body.docs).Count | Should -Be 1
        }
    }

    It 'P22 gives a CRLF lock the same key as its LF text' {
        Invoke-Install $f
        $before = (Get-Manifest $f).Envs.gliner
        $lock = Join-Path $f.CaseRoot 'requirements/gliner.txt'
        [IO.File]::WriteAllText($lock, (Get-FileText $lock).Replace("`n", "`r`n"))
        $f.State.Events.Clear()
        @(Invoke-Install $f) | Should -Be @('No changes required.')
        (Get-Manifest $f).Envs.gliner | Should -BeExactly $before
        Get-EventCount $f 'pip:*' | Should -Be 0
    }

    It 'P23 repairs bin\python from <Name> with <Stops> stop and <Starts> start' -ForEach @(
        @{ Name = 'an empty folder'; Folders = @(); Stops = 0; Starts = 0; Remains = @('current') }
        @{ Name = 'a matching current'; Folders = @('current=python-3.12.16'); Stops = 0; Starts = 0; Remains = @('current') }
        @{ Name = 'current and previous'; Folders = @('current=python-3.12.16', 'previous=python-3.12.15'); Stops = 1; Starts = 1; Remains = @('current') }
        @{ Name = 'a new current and a matching previous'; Folders = @('current=python-3.12.17', 'previous=python-3.12.16'); Stops = 1; Starts = 1; Remains = @('current') }
        @{ Name = 'previous only'; Folders = @('previous=python-3.12.16'); Stops = 1; Starts = 1; Remains = @('current') }
        @{ Name = 'previous and staging'; Folders = @('previous=python-3.12.16', 'staging=python-3.12.17'); Stops = 1; Starts = 1; Remains = @('current') }
        @{ Name = 'current and an old failed folder'; Folders = @('current=python-3.12.16', 'failed-20261201T000000=python-3.12.17'); Stops = 1; Starts = 1; Remains = @('current') }
        @{ Name = 'current and staging'; Folders = @('current=python-3.12.16', 'staging=python-3.12.17'); Stops = 1; Starts = 1; Remains = @('current') }
    ) {
        Assert-InitialInstall $f
        $hash = (Get-Manifest $f).PythonHash
        Remove-Item -LiteralPath (Join-Path $f.Destination 'bin/python') -Recurse -Force
        New-Item -ItemType Directory -Path (Join-Path $f.Destination 'bin/python') -Force | Out-Null
        foreach ($folder in $Folders) { $name, $content = $folder -split '=', 2; Set-PythonFolder $f $name $content }
        $null = Invoke-Install $f
        $repair = @(Get-RepairEvents $f)
        @($repair | Where-Object { $_ -eq 'stop:wms-llama-swap' }).Count | Should -Be $Stops
        @($repair | Where-Object { $_ -eq 'start:wms-llama-swap' }).Count | Should -Be $Starts
        if ($Stops) { @($repair | Where-Object { $_ -eq 'pyversion:current' }).Count | Should -Be 1 }
        @(Get-ChildItem -LiteralPath (Join-Path $f.Destination 'bin/python') -Directory | Select-Object -ExpandProperty Name) | Should -Be $Remains
        Get-PythonHash (Join-Path $f.Destination 'bin/python/current') | Should -BeExactly $hash
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P23 deletes every Python folder once when the manifest has no PythonHash' {
        Assert-InitialInstall $f
        $m = Get-Manifest $f
        $m.PSObject.Properties.Remove('PythonHash')
        Save-TestManifest $f $m
        Set-PythonFolder $f 'previous' 'python-3.12.15'
        $null = Invoke-Install $f
        Get-EventCount $f 'stop:wms-llama-swap' | Should -Be 1
        Get-EventCount $f 'start:wms-llama-swap' | Should -Be 1
        $f.State.Events | Should -Contain 'pyversion:staging'
        $f.State.Events | Should -Not -Contain 'rename:current>previous'
        @(Get-ChildItem -LiteralPath (Join-Path $f.Destination 'bin/python') -Directory | Select-Object -ExpandProperty Name) | Should -Be @('current')
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P23 throws when no Python folder matches the manifest, after one stop and no start' {
        Assert-InitialInstall $f
        Remove-Item -LiteralPath (Join-Path $f.Destination 'bin/python') -Recurse -Force
        Set-PythonFolder $f 'staging' 'python-3.12.17'
        $staged = Get-PythonHash (Join-Path $f.Destination 'bin/python/staging')
        { Invoke-Install $f } | Should -Throw "No folder matches manifest Python 3.12.16: staging:$staged"
        Get-EventCount $f 'stop:wms-llama-swap' | Should -Be 1
        Get-EventCount $f 'start:wms-llama-swap' | Should -Be 0
    }

    It 'P23 repairs llama.cpp and Python together with one stop and one start' {
        Assert-InitialInstall $f
        $null = Set-RecoveryFolders $f 'previous-only'
        Remove-Item -LiteralPath (Join-Path $f.Destination 'bin/python') -Recurse -Force
        Set-PythonFolder $f 'previous' 'python-3.12.16'
        $null = Invoke-Install $f
        $repair = @(Get-RepairEvents $f)
        @($repair | Where-Object { $_ -eq 'stop:wms-llama-swap' }).Count | Should -Be 1
        @($repair | Where-Object { $_ -eq 'start:wms-llama-swap' }).Count | Should -Be 1
        @($repair | Where-Object { $_ -eq 'embed' }).Count | Should -Be 1
        @($repair | Where-Object { $_ -eq 'pyversion:current' }).Count | Should -Be 1
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P24 never overwrites .previous files with the live files while the manifest is partial' {
        Assert-InitialInstall $f
        $m = Get-Manifest $f
        $m.State = 'partial'
        Save-TestManifest $f $m
        [IO.File]::WriteAllText((Join-Path $f.Destination 'config.yaml.previous'), 'previous-config')
        [IO.File]::WriteAllText((Join-Path $f.Destination 'wms-llama-swap.xml.previous'), 'previous-xml')
        Set-NewPythonPin $f
        $f.State.FailPip = $true
        { Invoke-Install $f } | Should -Throw '*pip failed*'
        Get-FileText (Join-Path $f.Destination 'config.yaml.previous') | Should -BeExactly 'previous-config'
        Get-FileText (Join-Path $f.Destination 'wms-llama-swap.xml.previous') | Should -BeExactly 'previous-xml'
        $f.State.FailPip = $false
        $f.State.PreviousAtStop.Clear()
        Invoke-Install $f
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        $f.State.PreviousAtStop.Count | Should -BeGreaterThan 0
        foreach ($text in $f.State.PreviousAtStop) { $text | Should -BeExactly 'previous-config' }
    }

    It 'P25 repairs a crash after the swap with one stop, one start and each check once' {
        Assert-InitialInstall $f
        $before = Get-Manifest $f
        $config = Get-Bytes64 (Join-Path $f.Destination 'config.yaml')
        foreach ($tool in @('llama.cpp', 'python')) { Copy-Item -LiteralPath (Join-Path $f.Destination "bin/$tool/current") -Destination (Join-Path $f.Destination "bin/$tool/previous") -Recurse }
        [IO.File]::WriteAllText((Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe'), 'llama-b12452')
        [IO.File]::WriteAllText((Join-Path $f.Destination 'bin/python/current/python.exe'), 'python-3.12.17')
        foreach ($file in @('config.yaml', 'wms-llama-swap.xml')) { Copy-Item -LiteralPath (Join-Path $f.Destination $file) -Destination (Join-Path $f.Destination "$file.previous") }
        [IO.File]::WriteAllText((Join-Path $f.Destination 'config.yaml'), 'new-config')
        [IO.File]::WriteAllText((Join-Path $f.Destination 'wms-llama-swap.xml'), 'new-xml')
        $m = Get-Manifest $f
        $m.State = 'partial'
        Save-TestManifest $f $m
        $null = Invoke-Install $f
        $repair = @(Get-RepairEvents $f)
        foreach ($event in @('stop:wms-llama-swap', 'start:wms-llama-swap', 'embed', 'pyversion:current', 'servicecheck:gliner', 'servicecheck:minicheck')) { @($repair | Where-Object { $_ -eq $event }).Count | Should -Be 1 }
        @($repair | Where-Object { $_ -like 'version:*' }).Count | Should -Be 1
        ($f.State.ServiceCheckCalls -join ',') | Should -BeExactly 'gliner:330:True,minicheck:330:True'
        Get-PythonHash (Join-Path $f.Destination 'bin/python/current') | Should -BeExactly $before.PythonHash
        Get-FileText (Join-Path $f.Destination 'bin/llama.cpp/current/llama-server.exe') | Should -BeExactly 'llama-b12451'
        Get-Bytes64 (Join-Path $f.Destination 'config.yaml') | Should -BeExactly $config
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P26 puts previous back when the staging rename fails, and checks the restored install' {
        Assert-InitialInstall $f
        $before = Get-Manifest $f
        $config = Get-Bytes64 (Join-Path $f.Destination 'config.yaml')
        Set-NewPythonPin $f
        $f.State.RenameFailures['staging>current'] = 5
        { Invoke-Install $f } | Should -Throw '*staging*current*'
        Get-PythonHash (Join-Path $f.Destination 'bin/python/current') | Should -BeExactly $before.PythonHash
        $f.State.Events | Should -Contain 'rename:previous>current'
        Get-Bytes64 (Join-Path $f.Destination 'config.yaml') | Should -BeExactly $config
        $after = @(Get-EventsAfterLastStop $f)
        foreach ($event in @('start:wms-llama-swap', 'embed', 'servicecheck:gliner', 'servicecheck:minicheck')) { $after | Should -Contain $event }
    }

    It 'P26 finds current in place when the first rename fails' {
        Assert-InitialInstall $f
        $before = Get-Manifest $f
        Set-NewPythonPin $f
        $f.State.RenameFailures['current>previous'] = 5
        { Invoke-Install $f } | Should -Throw '*current*previous*'
        Get-PythonHash (Join-Path $f.Destination 'bin/python/current') | Should -BeExactly $before.PythonHash
        $f.State.Events | Should -Not -Contain 'rename:previous>current'
        $after = @(Get-EventsAfterLastStop $f)
        foreach ($event in @('start:wms-llama-swap', 'embed', 'servicecheck:gliner', 'servicecheck:minicheck')) { $after | Should -Contain $event }
    }

    It 'P25 repairs a crash after the files were written, with only the files changed' {
        Assert-InitialInstall $f
        $config = Get-FileText (Join-Path $f.Destination 'config.yaml')
        $xml = Get-FileText (Join-Path $f.Destination 'wms-llama-swap.xml')
        foreach ($file in @('config.yaml', 'wms-llama-swap.xml')) { Copy-Item -LiteralPath (Join-Path $f.Destination $file) -Destination (Join-Path $f.Destination "$file.previous") }
        [IO.File]::WriteAllText((Join-Path $f.Destination 'config.yaml'), 'new-config')
        [IO.File]::WriteAllText((Join-Path $f.Destination 'wms-llama-swap.xml'), 'new-xml')
        $m = Get-Manifest $f
        $m.State = 'partial'
        Save-TestManifest $f $m
        $null = Invoke-Install $f
        $repair = @(Get-RepairEvents $f)
        foreach ($event in @('stop:wms-llama-swap', 'start:wms-llama-swap', 'embed', 'servicecheck:gliner', 'servicecheck:minicheck')) { @($repair | Where-Object { $_ -eq $event }).Count | Should -Be 1 }
        # The service starts on the last good service file as well as the last good configuration.
        $f.State.XmlAtStart[0] | Should -BeExactly $xml
        ($f.State.ServiceCheckCalls -join ',') | Should -BeExactly 'gliner:330:True,minicheck:330:True'
        Get-FileText (Join-Path $f.Destination 'config.yaml') | Should -BeExactly $config
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P25 does not check the services after a files-only repair of an install that has none' {
        Assert-InitialInstall $f
        foreach ($file in @('config.yaml', 'wms-llama-swap.xml')) { Copy-Item -LiteralPath (Join-Path $f.Destination $file) -Destination (Join-Path $f.Destination "$file.previous") }
        [IO.File]::WriteAllText((Join-Path $f.Destination 'config.yaml'), 'new-config')
        $m = Get-Manifest $f
        $m.State = 'partial'
        $m.PSObject.Properties.Remove('ServicesHash')
        Save-TestManifest $f $m
        $null = Invoke-Install $f
        $repair = @(Get-RepairEvents $f)
        @($repair | Where-Object { $_ -eq 'embed' }).Count | Should -Be 1
        @($repair | Where-Object { $_ -like 'servicecheck:*' }).Count | Should -Be 0
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P3 checks both services again when only the <Name> changed' -ForEach @(
        @{ Name = 'model data pin'; Change = { param($m) $m.Pins.'gliner-data'.Hash = '0' } }
        @{ Name = 'environment name'; Change = { param($m) $m.Envs.gliner = 'gliner-000000000000' } }
        @{ Name = 'services folder name'; Change = { param($m) $m.ServicesHash = '000000000000' } }
    ) {
        Assert-InitialInstall $f
        $m = Get-Manifest $f
        & $Change $m
        Save-TestManifest $f $m
        @(Invoke-Install $f) | Should -Not -Contain 'No changes required.'
        ($f.State.ServiceCheckCalls -join ',') | Should -BeExactly 'gliner:330:False,minicheck:330:False'
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P1 places punkt_tab again when only it is missing' {
        Assert-InitialInstall $f
        Remove-Item -LiteralPath (Join-Path $f.NltkRoot 'tokenizers/punkt_tab') -Recurse -Force
        @(Invoke-Install $f) | Should -Not -Contain 'No changes required.'
        Get-FileText (Join-Path $f.NltkRoot 'tokenizers/punkt_tab/english/collocations.tab') | Should -BeExactly 'punkt'
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P24 keeps no .previous copy of the live files from a partial install that has none' {
        Assert-InitialInstall $f
        $m = Get-Manifest $f
        $m.State = 'partial'
        Save-TestManifest $f $m
        $f.State.PreviousAtStop.Clear()
        Invoke-Install $f
        (Get-Manifest $f).State | Should -BeExactly 'complete'
        $f.State.PreviousAtStop.Count | Should -BeGreaterThan 0
        foreach ($text in $f.State.PreviousAtStop) { $text | Should -BeExactly '<none>' }
    }

    It 'P23 deletes every llama.cpp folder once when the manifest has no LlamaServerHash' {
        Assert-InitialInstall $f
        $llama = Join-Path $f.Destination 'bin/llama.cpp'
        Copy-Item -LiteralPath (Join-Path $llama 'current') -Destination (Join-Path $llama 'previous') -Recurse
        $m = Get-Manifest $f
        # A run that stopped before its first llama.cpp swap leaves a partial manifest whose LlamaServerHash is null.
        $m.LlamaServerHash = $null
        $m.State = 'partial'
        Save-TestManifest $f $m
        $null = Invoke-Install $f
        $f.State.Events | Should -Not -Contain 'rename:current>previous'
        $f.State.Events | Should -Contain 'rename:staging>current'
        @(Get-ChildItem -LiteralPath $llama -Directory | Select-Object -ExpandProperty Name) | Should -Be @('current')
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P6 refuses a Python archive without python.exe before anything is swapped' {
        $extract = $f.Params.ExtractAction
        $f.Params.ExtractAction = { param($source, $target) & $extract $source $target; if ((Split-Path -Leaf $source) -like 'cpython-*') { Remove-Item -LiteralPath (Join-Path $target 'python/python.exe') -Force } }.GetNewClosure()
        { Invoke-Install $f } | Should -Throw 'Missing staged file python.exe'
        Get-EventCount $f 'pyversion:*' | Should -Be 0
    }

    It 'P6 extracts Python into an empty folder when an earlier extract was left behind' {
        $stale = Join-Path $f.Destination 'bin/python/staging.extract/python'
        New-Item -ItemType Directory -Path $stale -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $stale 'stale.txt'), 'stale')
        Invoke-Install $f
        Test-Path -LiteralPath (Join-Path $f.Destination 'bin/python/current/stale.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $f.Destination 'bin/python/staging.extract') | Should -BeFalse
        (Get-Manifest $f).State | Should -BeExactly 'complete'
    }

    It 'P5 ignores a bytecode cache in the service code' {
        Assert-InitialInstall $f
        $hash = (Get-Manifest $f).ServicesHash
        $cache = Join-Path $f.ServicesSource '__pycache__'
        New-Item -ItemType Directory -Path $cache -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $cache 'cli.cpython-312.pyc'), 'bytecode')
        @(Invoke-Install $f) | Should -Be @('No changes required.')
        (Get-Manifest $f).ServicesHash | Should -BeExactly $hash
    }

    It 'P5 tells apart two file sets whose names and contents run together the same way' {
        # Without each file's length in the hash, one file holding the next file's name reads the same as the two files.
        [IO.File]::WriteAllText((Join-Path $f.ServicesSource 'zz1.py'), "Xworkstation/wms_services/zz2.py`nY")
        Assert-InitialInstall $f
        $old = (Get-Manifest $f).ServicesHash
        [IO.File]::WriteAllText((Join-Path $f.ServicesSource 'zz1.py'), 'X')
        [IO.File]::WriteAllText((Join-Path $f.ServicesSource 'zz2.py'), 'Y')
        @(Invoke-Install $f) | Should -Not -Contain 'No changes required.'
        $new = (Get-Manifest $f).ServicesHash
        $new | Should -Not -Be $old
        Get-FileText (Join-Path $f.Destination "services/$new/workstation/wms_services/zz2.py") | Should -BeExactly 'Y'
    }
}
