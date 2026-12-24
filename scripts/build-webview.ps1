# Build cl-stack-webview.dll and cl-stack-webview-helper.exe into lib\windows-amd64\.
#
# Inputs (the only two things downloaded; each is checked by size and SHA-256
# before use, and nothing downloaded is executed):
#   webview/webview 0.12.0 source          (compiled)
#   Microsoft.Web.WebView2 1.0.4402.50 SDK (headers + WebView2LoaderStatic.lib, linked)
#
# Requires: Visual Studio Build Tools with the x64 C++ tools (found with vswhere).
# Usage: .\scripts\build-webview.ps1 [-FetchOnly]
# Env:   DEST_DIR (optional output directory)
param([switch]$FetchOnly)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Os = "windows"
$Arch = "amd64"
$Platform = "$Os-$Arch"
$Out = if ($env:DEST_DIR) { $env:DEST_DIR } else { Join-Path $Root "lib\$Platform" }
$BuildRoot = Join-Path $Root "build"

$WebviewVersion = "0.12.0"
$WebviewUrl = "https://github.com/webview/webview/archive/refs/tags/0.12.0.tar.gz"
$WebviewSize = 165487
$WebviewSha256 = "e2c8d0bed3fcd13e624074448b7d3b1d0b0d03546a15839f17ee0013f2cba1db"

$SdkVersion = "1.0.4402.50"
$SdkUrl = "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.4402.50/microsoft.web.webview2.1.0.4402.50.nupkg"
$SdkSize = 9837338
$SdkSha256 = "ce932a5fc2e49a050839434eec3d31f8ff0b7cb8e2ffcc79cb541b256f4b1f2b"

function Test-Pinned([string]$File, [long]$Size, [string]$Sha256) {
  if (-not (Test-Path -LiteralPath $File)) { return $false }
  if ((Get-Item -LiteralPath $File).Length -ne $Size) { return $false }
  return ((Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant() -eq $Sha256)
}

# Download URL into DIR\NAME unless a verified copy is there. Stop on a mismatch.
function Get-Pinned([string]$Url, [string]$Dir, [string]$Name, [long]$Size, [string]$Sha256) {
  $file = Join-Path $Dir $Name
  if (Test-Pinned $file $Size $Sha256) {
    Write-Host "==> verified (already present): $Name"
    return $file
  }
  if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  Write-Host "==> download $Url"
  Invoke-WebRequest -Uri $Url -OutFile $file -UseBasicParsing
  $length = (Get-Item -LiteralPath $file).Length
  $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($length -ne $Size -or $hash -ne $Sha256) {
    Remove-Item -LiteralPath $file -Force
    throw "pin mismatch for ${Name}: got $length bytes, sha256 $hash; expected $Size bytes, sha256 $Sha256"
  }
  Write-Host "==> verified: $Name ($length bytes, sha256 $hash)"
  return $file
}

New-Item -ItemType Directory -Force -Path $BuildRoot | Out-Null

# 1. webview/webview source
$WebviewDir = Join-Path $BuildRoot "webview-$WebviewVersion"
$WebviewTgz = Get-Pinned $WebviewUrl $WebviewDir "webview-$WebviewVersion.tar.gz" $WebviewSize $WebviewSha256
$WebviewSrc = Join-Path $WebviewDir "src"
if (Test-Path -LiteralPath $WebviewSrc) { Remove-Item -LiteralPath $WebviewSrc -Recurse -Force }
New-Item -ItemType Directory -Force -Path $WebviewSrc | Out-Null
& "$env:SystemRoot\System32\tar.exe" -xzf $WebviewTgz -C $WebviewSrc --strip-components=1
if ($LASTEXITCODE -ne 0) { throw "tar failed on $WebviewTgz" }

# 2. WebView2 SDK (a .nupkg is a zip; only the headers and the static loader are taken)
$SdkDir = Join-Path $BuildRoot "webview2-$SdkVersion"
$SdkPkg = Get-Pinned $SdkUrl $SdkDir "microsoft.web.webview2.$SdkVersion.nupkg" $SdkSize $SdkSha256
$SdkSrc = Join-Path $SdkDir "pkg"
if (Test-Path -LiteralPath $SdkSrc) { Remove-Item -LiteralPath $SdkSrc -Recurse -Force }
New-Item -ItemType Directory -Force -Path $SdkSrc | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($SdkPkg)
try {
  foreach ($entry in $zip.Entries) {
    $name = $entry.FullName.Replace('\', '/')
    $wanted = $name -eq "LICENSE.txt" -or
              $name -like "build/native/include/*.h" -or
              $name -eq "build/native/x64/WebView2LoaderStatic.lib"
    if (-not $wanted) { continue }
    $target = Join-Path $SdkSrc ($name.Replace('/', '\'))
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
  }
} finally {
  $zip.Dispose()
}
$SdkInclude = Join-Path $SdkSrc "build\native\include"
$SdkLoader = Join-Path $SdkSrc "build\native\x64\WebView2LoaderStatic.lib"
foreach ($needed in @((Join-Path $SdkInclude "WebView2.h"), $SdkLoader)) {
  if (-not (Test-Path -LiteralPath $needed)) { throw "missing in the WebView2 SDK package: $needed" }
}

if ($FetchOnly) {
  Write-Host "OK: inputs verified and expanded under $BuildRoot"
  return
}

# 3. MSVC x64 environment
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path -LiteralPath $vswhere)) { throw "vswhere not found: install Visual Studio Build Tools (C++ x64)" }
$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsPath) { throw "no Visual Studio installation with the x64 C++ tools" }
$devCmd = Join-Path $vsPath "Common7\Tools\VsDevCmd.bat"
if (-not (Test-Path -LiteralPath $devCmd)) { throw "VsDevCmd.bat not found under $vsPath" }
Write-Host "==> enter VS x64 env via VsDevCmd.bat"
cmd /c "`"$devCmd`" -no_logo -arch=amd64 -host_arch=amd64 2>nul && set" | ForEach-Object {
  if ($_ -match '^(.*?)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}
# The MSVC tools by full path: another cl, link or gcc on PATH is never picked up.
$ToolDir = Join-Path $env:VCToolsInstallDir "bin\Hostx64\x64"
$Cl = Join-Path $ToolDir "cl.exe"
$Link = Join-Path $ToolDir "link.exe"
$Dumpbin = Join-Path $ToolDir "dumpbin.exe"
foreach ($tool in @($Cl, $Link, $Dumpbin)) {
  if (-not (Test-Path -LiteralPath $tool)) { throw "MSVC tool not found: $tool" }
}

function Invoke-Tool([string]$Exe, [string[]]$Arguments) {
  & $Exe @Arguments
  if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $Exe) failed with exit code $LASTEXITCODE" }
}

# 4. Compile
$Obj = Join-Path $BuildRoot "obj-$Platform"
if (Test-Path -LiteralPath $Obj) { Remove-Item -LiteralPath $Obj -Recurse -Force }
New-Item -ItemType Directory -Force -Path $Obj | Out-Null
New-Item -ItemType Directory -Force -Path $Out | Out-Null

$Common = @("/nologo", "/c", "/std:c++17", "/EHsc", "/MT", "/O2", "/W3", "/utf-8",
            "/DUNICODE", "/D_UNICODE", "/DNOMINMAX", "/D_CRT_SECURE_NO_WARNINGS")
$C = Join-Path $Root "c"

Write-Host "==> compile the shim with webview $WebviewVersion"
Invoke-Tool $Cl ($Common + @(
  "/DWEBVIEW_STATIC", "/DWEBVIEW_MSWEBVIEW2_BUILTIN_IMPL=0", "/DWEBVIEW_MSWEBVIEW2_EXPLICIT_LINK=0",
  "/DCLSW_BUILD",
  "/I", (Join-Path $WebviewSrc "core\include"), "/I", $SdkInclude, "/I", $C,
  "/Fo$Obj\cl_stack_webview.obj", (Join-Path $C "cl_stack_webview.cc")))

Write-Host "==> compile the helper"
Invoke-Tool $Cl ($Common + @(
  "/I", $C,
  "/Fo$Obj\cl_stack_webview_helper.obj", (Join-Path $C "cl_stack_webview_helper.cc")))

# 5. Link. The static loader is Microsoft's; no WebView2Loader.dll is produced or shipped.
$Dll = Join-Path $Out "cl-stack-webview.dll"
$Exe = Join-Path $Out "cl-stack-webview-helper.exe"
$ImportLib = Join-Path $Obj "cl-stack-webview.lib"
Write-Host "==> link $Dll"
Invoke-Tool $Link @(
  "/nologo", "/DLL", "/OPT:REF", "/OPT:ICF", "/OUT:$Dll", "/IMPLIB:$ImportLib",
  (Join-Path $Obj "cl_stack_webview.obj"), $SdkLoader,
  "advapi32.lib", "ole32.lib", "shell32.lib", "shlwapi.lib", "user32.lib", "version.lib")
Write-Host "==> link $Exe"
Invoke-Tool $Link @(
  "/nologo", "/SUBSYSTEM:CONSOLE", "/OPT:REF", "/OPT:ICF", "/OUT:$Exe",
  (Join-Path $Obj "cl_stack_webview_helper.obj"), $ImportLib, "shell32.lib")

# 6. The library exports the clsw_ functions of the header and nothing else.
$exports = & $Dumpbin /nologo /exports $Dll |
  ForEach-Object { if ($_ -match '^\s+\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]+\s+(\S+)') { $matches[1] } }
$declared = Select-String -LiteralPath (Join-Path $C "cl_stack_webview.h") -Pattern '\b(clsw_[a-z0-9_]+)\s*\(' -AllMatches -CaseSensitive |
  ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
$extra = @($exports | Where-Object { $declared -notcontains $_ })
$absent = @($declared | Where-Object { $exports -notcontains $_ })
if ($extra.Count -gt 0) { throw "the library exports names that are not in the header: $($extra -join ', ')" }
if ($absent.Count -gt 0) { throw "the library does not export: $($absent -join ', ')" }
Write-Host "==> exports: $(@($exports).Count) clsw_ functions, nothing else"

Write-Host "==> staged:"
Get-ChildItem $Out | Format-Table Name, Length
Write-Host "OK: webview $WebviewVersion -> $Os/$Arch"
