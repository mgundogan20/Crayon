# Shared helpers for the Verilator test runners in this folder. Dot-source it:
#   . (Join-Path $PSScriptRoot "verilator_common.ps1")
# Works with a native Verilator on PATH or the MSYS2 UCRT64 package at D:\msys64.

$ErrorActionPreference = "Stop"

$script:FpgaDir = Split-Path -Parent $PSScriptRoot
$script:RepoRoot = Split-Path -Parent $script:FpgaDir
$script:RtlDir = Join-Path $script:FpgaDir "FPGA.srcs\sources_1\new"

# All RTL files, from FPGA/rtl_files.txt (paths relative to sources_1/new)
function Get-RtlFileList {
    return Get-Content -LiteralPath (Join-Path $script:FpgaDir "rtl_files.txt") |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" -and -not $_.StartsWith("#") }
}

# Full path of an RTL file given its file name (e.g. "rt_recip.v"), wherever it sits in the tree
function Get-RtlPath([string] $Name) {
    $match = Get-RtlFileList | Where-Object { (Split-Path -Leaf $_) -eq $Name } | Select-Object -First 1
    if ($null -eq $match) { throw "RTL source $Name is not listed in FPGA/rtl_files.txt" }
    $path = Join-Path $script:RtlDir $match
    if (-not (Test-Path -LiteralPath $path)) { throw "Required RTL source not found: $path" }
    return $path
}

# Every RTL file of the accelerator below rt_system (everything except top.v and the UART PHY)
function Get-AcceleratorSources {
    return Get-RtlFileList | Where-Object { $_ -notin @("top.v", "system/uart_rx.v", "system/uart_tx.v") } |
        ForEach-Object { Get-RtlPath (Split-Path -Leaf $_) }
}

function Get-Verilator {
    $verilator = Get-Command verilator -ErrorAction SilentlyContinue
    if ($null -ne $verilator) { return $verilator.Source }
    $known = "D:\msys64\ucrt64\bin\verilator"
    if (Test-Path -LiteralPath $known) { return $known }
    throw "Verilator was not found on PATH or at $known. Install Verilator and a supported C++ toolchain first."
}

function Get-Dotnet {
    $dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($null -eq $dotnet) { throw ".NET SDK was not found on PATH; it is required to generate the C# references." }
    return $dotnet.Source
}

function New-BuildDir([string] $Name) {
    $dir = Join-Path $PSScriptRoot ("build\" + $Name + "-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}

function ConvertTo-MsysPath([string] $Path) {
    $full = [IO.Path]::GetFullPath($Path).Replace("\", "/")
    if ($full -notmatch '^([A-Za-z]):/(.*)$') { throw "Cannot convert path to MSYS format: $full" }
    return "/" + $Matches[1].ToLowerInvariant() + "/" + $Matches[2]
}

function Format-BashArgument([string] $Value) {
    return "'" + $Value.Replace("'", "'\''") + "'"
}

function Get-MsysBash([string] $Verilator) {
    $msysRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $Verilator))
    $bash = Join-Path $msysRoot "usr\bin\bash.exe"
    if (-not (Test-Path -LiteralPath $bash)) {
        throw "The Verilator command appears to be an MSYS2 wrapper, but bash.exe was not found at $bash."
    }
    return $bash
}

# Runs `dotnet run` on a project in this folder; throws on failure
function Invoke-DotnetTool([string] $Project, [string[]] $Arguments) {
    $ErrorActionPreference = "Continue"   # native stderr is not an error; exit codes are checked
    $dotnet = Get-Dotnet
    $projectPath = Join-Path $PSScriptRoot $Project
    & $dotnet run --project $projectPath -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "dotnet run $Project failed with exit code $LASTEXITCODE" }
}

# Builds a --binary --timing simulation of $Top from $Sources into $BuildDir, then runs it with
# $PlusArgs. Throws if the build or the simulation fails. With -Reuse, an existing executable in
# $BuildDir is run without rebuilding when it is newer than every source file.
# -ExtraFlags: more Verilator options, e.g. "-DRECORD_TRAV"
function Invoke-VerilatorTest([string] $Top, [string[]] $Sources, [string] $BuildDir, [string[]] $PlusArgs = @(),
                              [switch] $Reuse, [string[]] $ExtraFlags = @()) {
    $ErrorActionPreference = "Continue"   # compilers write progress to stderr; exit codes are checked
    $verilator = Get-Verilator
    $mdir = Join-Path $BuildDir "verilator"
    New-Item -ItemType Directory -Force -Path $mdir | Out-Null
    $flags = @("--binary", "--timing", "-Wno-fatal", "-Wno-WIDTH", "-Wno-UNUSED", "-Wno-DECLFILENAME", "-O2",
               "--top-module", $Top) + $ExtraFlags

    $built = Join-Path $mdir "V$Top.exe"
    if ($Reuse -and (Test-Path -LiteralPath $built)) {
        $exeTime = (Get-Item -LiteralPath $built).LastWriteTimeUtc
        $newest = ($Sources | ForEach-Object { (Get-Item -LiteralPath $_).LastWriteTimeUtc } | Measure-Object -Maximum).Maximum
        if ($exeTime -gt $newest) {
            Write-Host "Reusing the simulation built in $mdir (no RTL changes since)"
            if ([IO.Path]::GetExtension($verilator) -eq "") {
                $bash = Get-MsysBash $verilator
                $run = 'export PATH=/ucrt64/bin:/usr/bin:$PATH; ' + (Format-BashArgument (ConvertTo-MsysPath $built)) + ' ' +
                       (($PlusArgs | ForEach-Object { Format-BashArgument $_ }) -join " ")
                & $bash -lc $run
            } else {
                & $built @PlusArgs
            }
            if ($LASTEXITCODE -ne 0) { throw "Simulation $Top failed with exit code $LASTEXITCODE" }
            return
        }
    }

    if ([IO.Path]::GetExtension($verilator) -eq "") {
        # MSYS2 package: run inside its shell; the UCRT64 toolchain needs the legacy string ABI
        $bash = Get-MsysBash $verilator
        & $bash -lc 'export PATH=/ucrt64/bin:/usr/bin:$PATH; command -v python3' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "MSYS2 Python 3 is required by Verilator's build step." }
        $vargs = @($flags) + @("-CFLAGS", "'-D_GLIBCXX_USE_CXX11_ABI=0'", "--Mdir", (Format-BashArgument (ConvertTo-MsysPath $mdir))) +
                @($Sources | ForEach-Object { Format-BashArgument (ConvertTo-MsysPath $_) })
        $command = 'export PATH=/ucrt64/bin:/usr/bin:$PATH; cd ' + (Format-BashArgument (ConvertTo-MsysPath $script:RepoRoot)) +
                   ' && verilator ' + ($vargs -join " ")
        & $bash -lc $command
        if ($LASTEXITCODE -ne 0) { throw "Verilator build of $Top failed" }
        $exe = ConvertTo-MsysPath (Join-Path $mdir "V$Top.exe")
        $run = 'export PATH=/ucrt64/bin:/usr/bin:$PATH; ' + (Format-BashArgument $exe) + ' ' +
               (($PlusArgs | ForEach-Object { Format-BashArgument $_ }) -join " ")
        & $bash -lc $run
    } else {
        Push-Location $script:RepoRoot
        try {
            & $verilator @flags --Mdir $mdir @Sources
            if ($LASTEXITCODE -ne 0) { throw "Verilator build of $Top failed" }
            $exe = Join-Path $mdir "V$Top.exe"
            if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $mdir "V$Top" }
            & $exe @PlusArgs
        } finally {
            Pop-Location
        }
    }
    if ($LASTEXITCODE -ne 0) { throw "Simulation $Top failed with exit code $LASTEXITCODE" }
}

# On MSYS2, simulation plus-args with paths must use the MSYS form
function Format-SimPath([string] $Path) {
    if ([IO.Path]::GetExtension((Get-Verilator)) -eq "") { return ConvertTo-MsysPath $Path }
    return [IO.Path]::GetFullPath($Path)
}
