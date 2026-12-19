# ============================================================
#  sync-ai-skills.ps1
#  在两台 Windows 电脑之间同步 / 安装 Claude Code 全局 skills：
#    - anatomy          (wheresryan22/anatomy)
#    - motion-educator  (zeative/motion-educator)
#
#  方式一（慢网络推荐）：本机打包，离线迁移
#    本机:   powershell -ExecutionPolicy Bypass -File .\sync-ai-skills.ps1 -Action Export
#    新电脑: 解压后用包内同一脚本
#           powershell -ExecutionPolicy Bypass -File .\sync-ai-skills.ps1 -Action Import
#
#  方式二：新电脑联网一键安装
#    powershell -ExecutionPolicy Bypass -File .\sync-ai-skills.ps1 -Action Online
#
#  前提（目标电脑）：Node.js >= 20、Git、FFmpeg、Python 3 + numpy；
#  其余（npm 依赖、Chromium、音效库）由脚本自动处理。
#  skills 安装到 %USERPROFILE%\.claude\skills，
#  Playwright 浏览器缓存放到 %LOCALAPPDATA%\ms-playwright。
# ============================================================
param(
  [ValidateSet('Online', 'Export', 'Import')]
  [string]$Action = 'Online',

  # Export: 输出目录（默认桌面 ai-skills-bundle）
  [string]$OutDir = '',

  # Import: 离线包目录或 zip 路径（默认脚本所在目录）
  [string]$BundlePath = '',

  # 可选覆盖目标位置（一般不用改）
  [string]$SkillsDir = '',
  [string]$BrowsersDir = '',

  [switch]$SkipBrowsers,
  [switch]$NoZip
)

$ErrorActionPreference = 'Stop'

# Playwright 版本与浏览器修订号必须配套（更新时三处一起改）
$PlaywrightVersion = '1.66.1'
$ChromiumRevision  = '1260'
$ChromiumVersion   = '161.0.8219.4'
$FfmpegRevision    = '1013'

$RepoAnatomy = 'https://github.com/wheresryan22/anatomy.git'
$RepoMotion  = 'https://github.com/zeative/motion-educator.git'
$MirrorBase  = 'https://cdn.npmmirror.com/binaries'

if (-not $SkillsDir)   { $SkillsDir   = Join-Path $env:USERPROFILE '.claude\skills' }
if (-not $BrowsersDir) { $BrowsersDir = Join-Path $env:LOCALAPPDATA 'ms-playwright' }

$script:TarExe  = 'tar.exe'
$script:CurlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
if (-not (Test-Path $script:CurlExe)) {
  $c = Get-Command curl.exe -ErrorAction SilentlyContinue
  if ($c) { $script:CurlExe = $c.Source }
}

function Write-Step([string]$text) { Write-Host "`n[$text]" -ForegroundColor Cyan }
function Write-Info([string]$text) { Write-Host "  $text" }
function Write-Ok([string]$text)   { Write-Host "  [ok] $text" -ForegroundColor Green }
function Write-Warn2([string]$text) { Write-Host "  [warn] $text" -ForegroundColor Yellow }
function Die([string]$text)        { Write-Host "  [fail] $text" -ForegroundColor Red; exit 1 }

function Test-Cmd([string]$name) {
  return [bool](Get-Command $name -ErrorAction SilentlyContinue)
}

function Find-Python {
  foreach ($name in @('python3', 'python', 'py')) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if (-not $cmd -or -not $cmd.Source) { continue }
    & $cmd.Source -c 'import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)' 2>$null
    if ($LASTEXITCODE -eq 0) { return $cmd.Source }
  }
  return $null
}

function Invoke-Robocopy([string]$source, [string]$dest, [switch]$ExcludeGit) {
  if (-not (Test-Path $source)) { Die "missing source: $source" }
  New-Item -ItemType Directory -Force -Path $dest | Out-Null
  $rcArgs = @($source, $dest, '/E', '/R:1', '/W:1', '/XJ', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
  if ($ExcludeGit) { $rcArgs += '/XD'; $rcArgs += '.git' }
  & robocopy.exe @rcArgs | Out-Null
  $code = $LASTEXITCODE
  if ($code -ge 8) { Die "robocopy failed: $source -> $dest (exit $code)" }
}

function ConvertTo-UnixPath([string]$path) {
  $p = $path -replace '\', '/'
  if ($p -match '^([A-Za-z]):') {
    return '/' + $Matches[1].ToLower() + $p.Substring(2)
  }
  return $p
}

function Find-GitBash {
  $candidates = @()
  if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Git\bin\bash.exe') }
  if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\bin\bash.exe') }
  if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Programs\Git\bin\bash.exe') }
  foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
  if (Test-Cmd 'git') {
    try {
      $exec = (& git --exec-path) -join ''
      $root = Split-Path (Split-Path (Split-Path $exec -Parent) -Parent) -Parent
      $c = Join-Path $root 'bin\bash.exe'
      if (Test-Path $c) { return $c }
    } catch { }
  }
  return $null
}

function Assert-OnlinePrereqs {
  Write-Step '1/5 preflight'
  if (-not (Test-Cmd 'node')) { Die 'Node.js not found. Install Node.js >= 20 first.' }
  $nodeVersion = ((& node -v) -join '') -replace '^v', ''
  $nodeMajor = [int]($nodeVersion.Split('.')[0])
  Write-Info "node $nodeVersion"
  if ($nodeMajor -lt 20) { Die "Node.js >= 20 required, found $nodeVersion" }
  if (-not (Test-Cmd 'npm')) { Die 'npm not found (comes with Node.js).' }
  if (-not (Test-Cmd 'git')) { Die 'git not found. Install Git for Windows first: winget install -e --id Git.Git' }
  if (-not (Test-Cmd 'ffmpeg')) { Die 'ffmpeg not found. Example: winget install -e --id Gyan.FFmpeg' }
  Write-Ok 'ffmpeg'
  if (-not (Test-Path $script:CurlExe)) { Die 'curl.exe not found (Windows 10+ ships it in System32).' }
  if (-not (Test-Cmd $script:TarExe)) { Die 'tar.exe not found (Windows 10+ ships it).' }

  $python = Find-Python
  if (-not $python) { Die 'Python 3 not found. Example: winget install -e --id Python.Python.3.12' }
  & $python -c 'import numpy' 2>$null
  if ($LASTEXITCODE -ne 0) {
    Write-Warn2 'numpy missing, installing with pip...'
    & $python -m pip install numpy --quiet
    if ($LASTEXITCODE -ne 0) { Die 'pip install numpy failed.' }
  }
  Write-Ok 'python + numpy'
}

function Install-PlaywrightBrowsers {
  Write-Step '4/5 playwright browsers'
  $items = @(
    @{
      Name  = 'chromium'
      Dir   = (Join-Path $BrowsersDir ("chromium-" + $ChromiumRevision))
      Url   = "$MirrorBase/chrome-for-testing/$ChromiumVersion/win64/chrome-win64.zip"
      Check = 'chrome-win64\chrome.exe'
    },
    @{
      Name  = 'chromium-headless-shell'
      Dir   = (Join-Path $BrowsersDir ("chromium_headless_shell-" + $ChromiumRevision))
      Url   = "$MirrorBase/chrome-for-testing/$ChromiumVersion/win64/chrome-headless-shell-win64.zip"
      Check = 'chrome-headless-shell-win64\chrome-headless-shell.exe'
    },
    @{
      Name  = 'ffmpeg'
      Dir   = (Join-Path $BrowsersDir ("ffmpeg-" + $FfmpegRevision))
      Url   = "$MirrorBase/playwright/builds/ffmpeg/$FfmpegRevision/ffmpeg-win64.zip"
      Check = 'ffmpeg-win64.exe'
    }
  )

  foreach ($item in $items) {
    $exe = Join-Path $item.Dir $item.Check
    if ((Test-Path $exe) -and (Test-Path (Join-Path $item.Dir 'INSTALLATION_COMPLETE'))) {
      Write-Ok "$($item.Name) already present"
      continue
    }
    $zip = Join-Path $env:TEMP ('playwright-' + $item.Name + '.zip')
    if (Test-Path $zip) { Remove-Item $zip -Force }
    Write-Info "downloading $($item.Name)..."
    & $script:CurlExe -L --fail --retry 3 --noproxy '*' -o $zip $item.Url
    if ($LASTEXITCODE -ne 0) {
      Write-Warn2 'npmmirror direct failed, retrying through system proxy...'
      & $script:CurlExe -L --fail --retry 3 -o $zip $item.Url
    }
    if ($LASTEXITCODE -ne 0) { Die "download failed: $($item.Url)" }
    New-Item -ItemType Directory -Force -Path $item.Dir | Out-Null
    Write-Info "extracting $($item.Name)..."
    & $script:TarExe -xf $zip -C $item.Dir
    if ($LASTEXITCODE -ne 0) { Die "extract failed: $zip" }
    New-Item -ItemType File -Force -Path (Join-Path $item.Dir 'INSTALLATION_COMPLETE') | Out-Null
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    Write-Ok "$($item.Name) ready"
  }
}

function Update-AudioLibrary([string]$motionDir) {
  Write-Step '5/5 audio library'
  $bash = Find-GitBash
  if (-not $bash) { Write-Warn2 'Git Bash not found; audio download skipped. Install Git and rerun.'; return }
  $python = Find-Python
  if (-not $python) { Write-Warn2 'python not found; audio download skipped.'; return }

  $env:ME_DIR_UNIX  = ConvertTo-UnixPath $motionDir
  $env:REAL_PY_UNIX = ConvertTo-UnixPath $python
  $script = @'
set -e
if ! command -v python3 >/dev/null 2>&1; then
  tmpd=$(mktemp -d)
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$REAL_PY_UNIX" > "$tmpd/python3"
  chmod +x "$tmpd/python3"
  export PATH="$tmpd:$PATH"
fi
cd "$ME_DIR_UNIX"
sed -i 's/\r$//' kit/audio/checksums.sha256 2>/dev/null || true
bash kit/audio/fetch.sh
'@
  & $bash -lc $script
  if ($LASTEXITCODE -ne 0) {
    Write-Warn2 "audio fetch failed (exit $LASTEXITCODE). Film still works without some sounds."
  } else {
    Write-Ok 'audio library ready'
  }
  Remove-Item Env:\ME_DIR_UNIX  -ErrorAction SilentlyContinue
  Remove-Item Env:\REAL_PY_UNIX -ErrorAction SilentlyContinue
}

function Invoke-Doctor([string]$motionDir) {
  Write-Step 'doctor'
  Push-Location $motionDir
  try {
    & node 'kit/tools/doctor.mjs'
    if ($LASTEXITCODE -ne 0) {
      Write-Warn2 'doctor reported problems. See output above.'
    } else {
      Write-Ok 'doctor passed'
    }
  } finally { Pop-Location }
}

function Do-Online {
  Assert-OnlinePrereqs
  New-Item -ItemType Directory -Force -Path $SkillsDir | Out-Null

  Write-Step '2/5 clone skills'
  $anatomyDir = Join-Path $SkillsDir 'anatomy'
  if (Test-Path (Join-Path $anatomyDir 'SKILL.md')) {
    Write-Ok 'anatomy already installed, skip clone'
  } else {
    & git clone --depth 1 $RepoAnatomy $anatomyDir
    if ($LASTEXITCODE -ne 0) { Die 'git clone anatomy failed' }
    Write-Ok 'anatomy cloned'
  }

  $motionDir = Join-Path $SkillsDir 'motion-educator'
  if (Test-Path (Join-Path $motionDir 'SKILL.md')) {
    Write-Ok 'motion-educator already installed, skip clone'
  } else {
    & git clone --depth 1 $RepoMotion $motionDir
    if ($LASTEXITCODE -ne 0) { Die 'git clone motion-educator failed' }
    Write-Ok 'motion-educator cloned'
  }

  Write-Step '3/5 npm packages'
  Push-Location $motionDir
  try {
    & npm install --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { Die 'npm install failed' }
    & npm install -D ("playwright@" + $PlaywrightVersion) --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { Die 'npm install playwright failed' }
  } finally { Pop-Location }
  Write-Ok 'npm packages ready'

  if (-not $SkipBrowsers) { Install-PlaywrightBrowsers } else { Write-Warn2 'browsers skipped (-SkipBrowsers)' }
  Update-AudioLibrary $motionDir
  Invoke-Doctor $motionDir

  Write-Host "`nDone. Restart Claude Code / Obsidian to load the skills." -ForegroundColor Green
}

function Do-Export {
  Write-Step 'export skills bundle'
  $anatomyDir = Join-Path $SkillsDir 'anatomy'
  $motionDir  = Join-Path $SkillsDir 'motion-educator'
  if (-not (Test-Path (Join-Path $anatomyDir 'SKILL.md'))) { Die "anatomy not found at $anatomyDir" }
  if (-not (Test-Path (Join-Path $motionDir 'SKILL.md'))) { Die "motion-educator not found at $motionDir" }

  if (-not $OutDir) { $OutDir = Join-Path ([Environment]::GetFolderPath('Desktop')) 'ai-skills-bundle' }
  if (Test-Path $OutDir) { $OutDir = "$OutDir-" + (Get-Date -Format 'yyyyMMdd-HHmmss') }
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  $bundleSkills = Join-Path $OutDir '.claude\skills'

  Write-Info 'copying anatomy...'
  Invoke-Robocopy $anatomyDir (Join-Path $bundleSkills 'anatomy') -ExcludeGit
  Write-Info 'copying motion-educator (without .git)...'
  Invoke-Robocopy $motionDir (Join-Path $bundleSkills 'motion-educator') -ExcludeGit

  if (-not $SkipBrowsers) {
    if (Test-Path $BrowsersDir) {
      Write-Info 'copying Playwright browser cache...'
      Invoke-Robocopy $BrowsersDir (Join-Path $OutDir 'ms-playwright')
    } else {
      Write-Warn2 "browser cache not found: $BrowsersDir"
    }
  }

  Copy-Item -Path $PSCommandPath -Destination (Join-Path $OutDir 'sync-ai-skills.ps1') -Force

  $readme = @"
AI Skills 离线迁移包（anatomy + motion-educator）
生成时间: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')

在另一台 Windows 电脑上：
  1. 解压到任意目录（例如 D:\ai-skills-bundle）
  2. 安装前提：Node.js >= 20、Git、FFmpeg、Python 3 + numpy
  3. 在该目录打开 PowerShell，执行：
       powershell -ExecutionPolicy Bypass -File .\sync-ai-skills.ps1 -Action Import
  4. 重启 Obsidian / Claude Code，让 skill 生效

如果两台电脑在同一局域网，也可以不打包，直接在新电脑上执行：
  powershell -ExecutionPolicy Bypass -File sync-ai-skills.ps1 -Action Import -BundlePath "\\源电脑名\共享目录\ai-skills-bundle"

包内结构：
  .claude\skills\anatomy            -> 复制到 %USERPROFILE%\.claude\skills\anatomy
  .claude\skills\motion-educator    -> 复制到 %USERPROFILE%\.claude\skills\motion-educator
  ms-playwright\                    -> 复制到 %LOCALAPPDATA%\ms-playwright

说明：
  - 已省略 .git 目录；以后更新请重新 clone 或重新导出。
  - 声音库已包含在 motion-educator\kit\audio\lib 中，无需联网下载。
  - 如果目标电脑已有同名 skill，脚本会先重命名为 *.bak-时间戳，再放入新版本。
"@
  [IO.File]::WriteAllText((Join-Path $OutDir 'README.txt'), $readme, (New-Object System.Text.UTF8Encoding($true)))

  if (-not $NoZip) {
    Write-Info 'creating zip...'
    $zip = "$OutDir.zip"
    if (Test-Path $zip) { Remove-Item $zip -Force }
    & $script:TarExe -a -cf $zip -C $OutDir .
    if ($LASTEXITCODE -ne 0) {
      Write-Warn2 "zip creation failed; use the folder $OutDir instead"
    } else {
      $mb = [math]::Round((Get-Item $zip).Length / 1MB, 1)
      Write-Ok "zip ready: $zip ($mb MB)"
    }
  }

  Write-Ok "bundle ready: $OutDir"
  Write-Info 'transfer the zip/folder by USB or LAN share, then run Action=Import on the other PC.'
}

function Do-Import {
  Write-Step 'import skills bundle'
  $root = $BundlePath
  if (-not $root) { $root = $PSScriptRoot }
  if (-not $root) { Die 'BundlePath is required' }
  if (-not (Test-Path $root)) { Die "bundle not found: $root" }

  $tempRoot = $null
  if ((Get-Item $root).PSIsContainer -eq $false) {
    Write-Info "extracting $root ..."
    $tempRoot = Join-Path $env:TEMP ('ai-skills-bundle-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    & $script:TarExe -xf $root -C $tempRoot
    if ($LASTEXITCODE -ne 0) { Die "extract failed: $root" }
    $root = $tempRoot
  }

  if (-not (Test-Path (Join-Path $root '.claude'))) {
    $inner = @(Get-ChildItem -Force $root | Where-Object { $_.PSIsContainer })
    if ($inner.Count -eq 1) { $root = $inner[0].FullName }
  }

  $srcSkills = Join-Path $root '.claude\skills'
  if (-not (Test-Path $srcSkills)) { Die "invalid bundle: .claude\skills not found under $root" }

  New-Item -ItemType Directory -Force -Path $SkillsDir | Out-Null
  foreach ($name in @('anatomy', 'motion-educator')) {
    $src = Join-Path $srcSkills $name
    if (-not (Test-Path $src)) { Write-Warn2 "bundle has no $name, skip"; continue }
    $dst = Join-Path $SkillsDir $name
    if (Test-Path $dst) {
      $bak = "$dst.bak-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
      Move-Item -Path $dst -Destination $bak
      Write-Warn2 "existing $name moved to $bak"
    }
    Write-Info "installing $name..."
    Invoke-Robocopy $src $dst
    Write-Ok "$name installed"
  }

  if (-not $SkipBrowsers) {
    $srcBrowsers = Join-Path $root 'ms-playwright'
    if (Test-Path $srcBrowsers) {
      Write-Info 'installing Playwright browser cache...'
      New-Item -ItemType Directory -Force -Path $BrowsersDir | Out-Null
      Invoke-Robocopy $srcBrowsers $BrowsersDir
      Write-Ok 'browser cache installed'
    } else {
      Write-Warn2 'bundle has no ms-playwright; browser render may fail.'
    }
  }

  if ($tempRoot) { Remove-Item -Recurse -Force $tempRoot -ErrorAction SilentlyContinue }

  $motionDir = Join-Path $SkillsDir 'motion-educator'
  if ((Test-Cmd 'node') -and (Test-Path (Join-Path $motionDir 'kit\tools\doctor.mjs'))) {
    Invoke-Doctor $motionDir
  } else {
    Write-Warn2 'node not found or doctor missing; skipped doctor. Install Node.js >= 20, FFmpeg and Python+numpy first.'
  }

  Write-Host "`nDone. Restart Claude Code / Obsidian to load the skills." -ForegroundColor Green
}

Write-Host '======================================================' -ForegroundColor Cyan
Write-Host "  sync-ai-skills  action=$Action" -ForegroundColor Cyan
Write-Host "  skills  : $SkillsDir" -ForegroundColor Cyan
Write-Host "  browsers: $BrowsersDir" -ForegroundColor Cyan
Write-Host '======================================================' -ForegroundColor Cyan

switch ($Action) {
  'Online' { Do-Online }
  'Export' { Do-Export }
  'Import' { Do-Import }
}
