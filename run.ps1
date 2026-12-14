#Requires -Version 5.1
<#
.SYNOPSIS
    Drives the benchmark: the database, the application under test, and the load generator.

.DESCRIPTION
    Everything runs through wslc on this host. The application container is pinned to one CPU and
    4 GiB, which is the instance size Laravel used for its own run. See README.md for what that
    does and does not make comparable.

.EXAMPLE
    ./run.ps1 seed
    ./run.ps1 up -Workers 4
    ./run.ps1 steady
    ./run.ps1 ramp -Workers 4
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('seed', 'up', 'down', 'steady', 'ramp', 'status', 'analyse')]
    [string] $Action = 'status',

    [int] $Workers = 4,

    [string] $Duration = ''
)

$ErrorActionPreference = 'Stop'

$wslc    = 'C:\Program Files\WSL\wslc.exe'
$root    = $PSScriptRoot
$app     = Join-Path $root 'app'
$ini     = Join-Path $app 'php-prod.ini'
$results = Join-Path $root 'results'
$network = 'app-net'
$phpImage = 'trueasync/php-true-async:1.1.3-php8.6'

function Invoke-Wslc {
    param([string[]] $Arguments)

    $result = Invoke-WslcText $Arguments
    if ($result.Code -ne 0) {
        throw "wslc $($Arguments -join ' ') exited $($result.Code): $($result.Output)"
    }
}

# wslc writes warnings ("memory limited without swap", "container not found") to stderr, which
# PowerShell turns into a terminating error under ErrorActionPreference = Stop. These calls are
# expected to be noisy, so their streams are dropped and their exit codes ignored; readiness is
# what the callers check instead.
function Invoke-WslcQuiet {
    param([string[]] $Arguments)

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $wslc @Arguments *> $null
    } finally {
        $ErrorActionPreference = $previous
    }
}

# A container that is running cannot be removed in one step, and a missing one is not an error.
function Remove-Container {
    param([string] $Name)

    Invoke-WslcQuiet @('stop', $Name)
    Invoke-WslcQuiet @('rm', '-f', $Name)
}

# Runs a noisy command and reports its exit code and output. mysql and mysqladmin warn on the
# command line password, and wslc warns about swap, so neither can run under a stopping preference.
function Invoke-WslcText {
    param([string[]] $Arguments, [string] $InputText = '')

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'SilentlyContinue'
    try {
        $output = if ($InputText -ne '') {
            $InputText | & $wslc @Arguments 2>&1
        } else {
            & $wslc @Arguments 2>&1
        }
    } finally {
        $ErrorActionPreference = $previous
    }

    return [pscustomobject]@{
        Code   = $LASTEXITCODE
        Output = ($output | Out-String).Trim()
    }
}

function Start-Database {
    Remove-Container 'bench-mysql'
    Invoke-Wslc @(
        'run', '-d', '--name', 'bench-mysql', '--network', $network,
        '--cpus=2', '--memory=4g',
        '-e', 'MYSQL_ROOT_PASSWORD=bench', '-e', 'MYSQL_DATABASE=bench',
        '-e', 'MYSQL_USER=bench', '-e', 'MYSQL_PASSWORD=bench',
        'mysql:8.4'
    ) | Out-Null

    Write-Host 'waiting for MySQL'
    for ($attempt = 1; $attempt -le 60; $attempt++) {
        $probe = Invoke-WslcText @('exec', 'bench-mysql', 'mysql', '-ubench', '-pbench', '-N', '-e', 'SELECT 1', 'bench')
        if ($probe.Code -eq 0) { return }
        Start-Sleep -Seconds 2
    }

    throw 'MySQL did not become ready'
}

function Seed-Database {
    $seed = Invoke-WslcText @('exec', '-i', 'bench-mysql', 'mysql', '-ubench', '-pbench', 'bench') (Get-Content (Join-Path $root 'seed.sql') -Raw)
    if ($seed.Code -ne 0) { throw "seeding failed: $($seed.Output)" }

    $count = Invoke-WslcText @('exec', 'bench-mysql', 'mysql', '-ubench', '-pbench', '-N', '-e', 'SELECT COUNT(*) FROM chirps', 'bench')
    $seedCount = ($count.Output -split "`n" | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
    Write-Host "seeded $seedCount chirps"
}

function Start-App {
    Remove-Container 'bench-app'

    $startArguments = @(
        'run', '-d', '--name', 'bench-app', '--network', $network,
        '--cpus=1', '--memory=4g', '-p', '127.0.0.1:8090:8090',
        '-e', 'BENCH_DB_HOST=bench-mysql', '-e', 'BENCH_DB_NAME=bench',
        '-e', 'BENCH_DB_USER=bench', '-e', 'BENCH_DB_PASSWORD=bench',
        '-v', "${app}:/app",
        '-v', "${ini}:/etc/php.d/zz-bench.ini:ro",
        '-w', '/app',
        $phpImage,
        'php', 'vendor/bin/webware', 'async:start', "--workers=$Workers", '--port=8090'
    )

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $startOutput = & $wslc @startArguments 2>&1
    } finally {
        $ErrorActionPreference = $previous
    }

    Write-Host "waiting for the app on 8090 with $Workers workers"
    for ($attempt = 1; $attempt -le 60; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri 'http://127.0.0.1:8090/api/v1/chirps' -UseBasicParsing -TimeoutSec 3
            if ($response.StatusCode -eq 200) { return }
        } catch {
            Start-Sleep -Seconds 1
        }
    }

    throw "The application did not answer. wslc said: $($startOutput -join ' ')"
}

function Invoke-Load {
    param([ValidateSet('steady', 'ramp')][string] $Profile)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $name  = "${stamp}-${Profile}-w${Workers}"

    $arguments = @(
        'run', '--rm', '--network', $network, '--cpus=8', '--memory=8g',
        '-v', "${root}:/bench", '-w', '/bench', 'grafana/k6',
        'run', '--quiet', '--no-color',
        "--summary-export=/bench/results/${name}.json",
        "--out", "json=/bench/results/${name}.json.gz",
        '-e', 'BASE_URL=http://bench-app:8090',
        '-e', "PROFILE=${Profile}"
    )

    if ($Duration -ne '') { $arguments += @('-e', "DURATION=${Duration}") }
    $arguments += 'k6/benchmark.js'

    Write-Host "running the ${Profile} profile as ${name}"
    Invoke-Wslc $arguments

    node (Join-Path $root 'analyse.js') (Join-Path $results "${name}.json.gz")
}

switch ($Action) {
    'seed' {
        Start-Database
        Seed-Database
    }
    'up' { Start-App }
    'down' {
        Remove-Container 'bench-app'
        Remove-Container 'bench-mysql'
    }
    'status' {
        (Invoke-WslcText @('ps')).Output -split "`n" | Where-Object { $_ -match 'bench-' }
    }
    'steady' { Invoke-Load -Profile steady }
    'ramp' { Invoke-Load -Profile ramp }
    'analyse' {
        Get-ChildItem $results -Filter '*.json.gz' |
            ForEach-Object { node (Join-Path $root 'analyse.js') $_.FullName }
    }
}
