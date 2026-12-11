BeforeAll {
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
        $model.Group = 'on-demand'
    }
    $config = @{ Downloads = $downloads; Models = $modelData; Groups = @{ 'on-demand' = @{ Swap = $false; Exclusive = $false; Persistent = $false; Members = @('embed', 'rerank', 'gen') } }; HealthCheckTimeout = 120; ListenPort = 8410; StartPort = 5800 }
    $configPath = Join-Path $CaseRoot 'config.psd1'
    Write-FixtureConfig $configPath $config
    $state = @{ Events = [Collections.Generic.List[string]]::new(); ManifestPath = (Join-Path $destination 'install-manifest.json'); LlamaRoot = (Join-Path $destination 'bin/llama.cpp'); FoldersAtEmbed = @(); Service = 'Absent'; FailEmbed = $false; BadVector = $false; FailValidate = $false; FailVersion = $false; FailRestoreVersion = $false; RenameFailures = @{}; EmbedCalls = 0; EmbedResponses = [Collections.Generic.Queue[object]]::new(); Downloaded = @(); DownloadPaths = @() }
    $global:state = $state
    $actions = @{
        DestinationRoot = $destination; ModelRoot = $models; CacheRoot = $cache; ConfigPath = $configPath
        AdministratorCheck = { $true }
        DownloadAction = { param($url, $path) $state.Events.Add("download:$url"); $state.Downloaded += $url; $state.DownloadPaths += $path; [IO.File]::WriteAllText($path, 'downloaded-wrong') }
        HashAction = { param($path) $state.Events.Add("hash:$(Split-Path -Leaf $path)"); (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
        ExtractAction = {
            param($source, $target)
            $state.Events.Add("extract:$(Split-Path -Leaf $source):$target")
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            switch -Wildcard (Split-Path -Leaf $source) {
                'llama-swap*' { [IO.File]::WriteAllText((Join-Path $target 'llama-swap.exe'), 'swap-exe') }
                'llama-b*' { [IO.File]::WriteAllText((Join-Path $target 'llama-server.exe'), [IO.File]::ReadAllText($source)) }
                'cudart-*' { foreach ($name in @('cudart64_13.dll', 'cublas64_13.dll', 'cublasLt64_13.dll')) { [IO.File]::WriteAllText((Join-Path $target $name), $name) } }
            }
        }
        ValidateAction = { param($binary, $path) $state.Events.Add('validate'); if (-not (Test-Path -LiteralPath $binary)) { throw 'validation binary missing' }; if ($state.FailValidate) { throw 'config invalid' }; 'config is valid: 3 model(s), 0 peer(s)' }
        ServiceQueryAction = { param($name) $state.Events.Add("query:$name"); $state.Service }
        RegisterAction = { param($name, $path) $state.Events.Add("register:$name"); $state.Service = 'Stopped' }
        StartAction = { param($name) $state.Events.Add("start:$name"); $state.Service = 'Running' }
        StopAction = { param($name) $state.Events.Add("stop:$name"); $manifestState = if (Test-Path $state.ManifestPath) { (Get-Content $state.ManifestPath -Raw | ConvertFrom-Json).State } else { 'missing' }; $state.Events.Add("manifest-at-stop:$manifestState"); $state.Service = 'Stopped' }
        RemoveAction = { param($name) $state.Events.Add("remove:$name"); $state.Service = 'Absent' }
        ProcessQueryAction = { param($path) @() }
        VersionAction = { param($path) $state.Events.Add("version:$path"); if ($state.FailVersion) { throw 'version failed' }; $content = [IO.File]::ReadAllText($path); if ($state.FailRestoreVersion -and $path -like '*current*' -and $content -eq 'llama-b12451') { throw 'restored version failed' }; $build = if ($content -match 'b(\d+)') { $Matches[1] } else { '12451' }; @{ ExitCode = 0; StandardError = "version: 1.0.0-dev (build $build, commit test)" } }
        EmbedCheckAction = { param($uri, $timeout) $state.Events.Add('embed'); $state.FoldersAtEmbed = @(Get-ChildItem $state.LlamaRoot -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name); $state.EmbedCalls++; if ($state.EmbedResponses.Count) { return $state.EmbedResponses.Dequeue() }; if ($state.FailEmbed) { return @{ StatusCode = 503; Vector = @() } }; if ($state.BadVector) { return @{ StatusCode = 200; Vector = @(1, 2) } }; @{ StatusCode = 200; Vector = @(1..1024) } }
        PermissionsAction = { param($path, $rules) $state.Events.Add('permissions'); $state.Rules = $rules }
        RenameAction = { param($from, $to) $key = "$(Split-Path -Leaf $from)>$(Split-Path -Leaf $to)"; $state.Events.Add("rename:$key"); $manifestState = if (Test-Path $state.ManifestPath) { (Get-Content $state.ManifestPath -Raw | ConvertFrom-Json).State } else { 'missing' }; $state.Events.Add("manifest-at-rename:$manifestState"); if ($state.RenameFailures.ContainsKey($key) -and $state.RenameFailures[$key] -gt 0) { $state.RenameFailures[$key]--; throw "rename $key blocked" }; Move-Item -LiteralPath $from -Destination $to }
        SleepAction = { param($seconds) $state.Events.Add("sleep:$seconds") }
        CopyAction = { param($from, $to) $state.Events.Add('copy:winsw'); Copy-Item -LiteralPath $from -Destination $to -Force }
    }
    @{ Config = $config; ConfigPath = $configPath; Params = $actions; State = $state; Destination = $destination; Models = $models; Cache = $cache }
}

function Write-FixtureConfig {
    param($Path, $Config)
    # ConvertTo-Json is a literal-compatible fixture format only; the installer reads .psd1.
    $literal = "@{ Downloads = @{ "
    foreach ($key in @('WinSW', 'Swap', 'Llama', 'Cudart')) { $p = $Config.Downloads[$key]; $literal += "$key = @{ Name = '$($p.Name)'; Url = '$($p.Url)'; Version = '$($p.Version)'; Hash = '$($p.Hash)' }; " }
    $literal += "}; Models = @{ "
    foreach ($key in @('embed', 'rerank', 'gen')) { $p = $Config.Models[$key]; $literal += "$key = @{ Name = '$($p.Name)'; Url = '$($p.Url)'; Hash = '$($p.Hash)'; Context = $($p.Context); Ttl = $($p.Ttl); ConcurrencyLimit = $($p.ConcurrencyLimit); Group = '$($p.Group)'; Flags = '$($p.Flags)' }; " }
    $group = $Config.Groups['on-demand']
    $literal += "}; Groups = @{ 'on-demand' = @{ Swap = `$$($group.Swap.ToString().ToLowerInvariant()); Exclusive = `$$($group.Exclusive.ToString().ToLowerInvariant()); Persistent = `$$($group.Persistent.ToString().ToLowerInvariant()); Members = @('embed','rerank','gen') } }; HealthCheckTimeout = $($Config.HealthCheckTimeout); ListenPort = $($Config.ListenPort); StartPort = $($Config.StartPort) }"
    [IO.File]::WriteAllText($Path, $literal)
}

function Invoke-Install { param($Fixture, [switch] $Uninstall) $testArgs = $Fixture.Params; & $installer @testArgs -Uninstall:$Uninstall }
function Get-Manifest { param($Fixture) Get-Content -LiteralPath (Join-Path $Fixture.Destination 'install-manifest.json') -Raw | ConvertFrom-Json }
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
        ($events | Where-Object { $_ -eq 'permissions' }).Count | Should -Be 1
        ($events | Where-Object { $_ -eq 'validate' }).Count | Should -Be 1
        ($events | Where-Object { $_ -eq 'register:wms-llama-swap' }).Count | Should -Be 1
        ($events | Where-Object { $_ -eq 'start:wms-llama-swap' }).Count | Should -Be 1
        ($events.IndexOf('permissions') -gt $events.IndexOf('hash:Qwen3-4B-Q4_K_M.gguf')) | Should -BeTrue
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
        @($yaml.models.Keys | Sort-Object) | Should -Be @('embed', 'gen', 'rerank')
        @($yaml.groups.Keys) | Should -Be @('on-demand')
        $yaml.groups['on-demand'].swap | Should -BeFalse
        $yaml.groups['on-demand'].exclusive | Should -BeFalse
        $yaml.groups['on-demand'].persistent | Should -BeFalse
        @($yaml.groups['on-demand'].members | Sort-Object) | Should -Be @('embed', 'gen', 'rerank')
        $yaml.healthCheckTimeout | Should -Be 120
        foreach ($role in @('embed', 'rerank', 'gen')) {
            $model = $yaml.models[$role]
            $model.ttl | Should -Be 600
            $model.concurrencyLimit | Should -Be 10
            $model.ContainsKey('preload') | Should -BeFalse
            $model.cmd | Should -Match 'bin/llama.cpp/current/llama-server.exe'
            $model.cmd | Should -Match '--host 127.0.0.1 --port \$\{PORT\}'
            $model.cmd | Should -Match '-np 1 --fit on'
            $model.cmd | Should -Match "--ctx-size $($f.Config.Models[$role].Context)"
            $model.cmd | Should -Match ([regex]::Escape((Join-Path $f.Models $f.Config.Models[$role].Name).Replace('\', '/')))
            if ($role -eq 'embed') { $model.cmd | Should -Match '--embedding --pooling last' }
            if ($role -eq 'rerank') { $model.cmd | Should -Match '--rerank' }
            if ($role -eq 'gen') { $model.cmd | Should -Not -Match '(--embedding|--pooling|--rerank)' }
            $model.cmd | Should -Not -Match '(\\|-ngl|--gpu-layers|--n-gpu-layers|b12451)'
        }
        $f.Config.Models.embed.Ttl = 300; $f.Config.Models.embed.ConcurrencyLimit = 4
        $f.Config.Groups['on-demand'].Exclusive = $true
        Write-FixtureConfig $f.ConfigPath $f.Config
        Invoke-Install $f
        $changed = Get-Content (Join-Path $f.Destination 'config.yaml') -Raw | ConvertFrom-Yaml
        $changed.models.embed.ttl | Should -Be 300
        $changed.models.embed.concurrencyLimit | Should -Be 4
        $changed.groups['on-demand'].exclusive | Should -BeTrue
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
        { Invoke-Install $f } | Should -Throw '*restored build did not serve*'
        Test-Path (Join-Path $f.Destination 'bin/llama.cpp/current') | Should -BeTrue
        @(Get-ChildItem (Join-Path $f.Destination 'bin/llama.cpp') -Directory).Count | Should -BeGreaterThan 1
    }

    It 'P7d refuses a restored build whose version check fails before deleting folders' {
        Assert-InitialInstall $f
        Set-NewLlamaPin $f
        $f.State.EmbedResponses.Enqueue(@{ StatusCode = 503; Vector = @() })
        $f.State.FailRestoreVersion = $true
        { Invoke-Install $f } | Should -Throw '*restored build did not serve*restored version failed*'
        @(Get-ChildItem (Join-Path $f.Destination 'bin/llama.cpp') -Directory).Count | Should -BeGreaterThan 1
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
        if ($Scenario -ne 'previous-only') { $f.State.FoldersAtEmbed.Count | Should -BeGreaterThan 1 }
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
        ($f.State.Events.IndexOf('permissions') -lt @($f.State.Events | Where-Object { $_ -like 'extract:*' } | ForEach-Object { $f.State.Events.IndexOf($_) } | Measure-Object -Minimum).Minimum) | Should -BeTrue
    }
}
