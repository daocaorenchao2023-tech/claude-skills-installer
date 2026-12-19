# Claude Skills Installer (Windows)

One-click remote installer for Claude Code global skills:

- [anatomy](https://github.com/wheresryan22/anatomy)
- [motion-educator](https://github.com/zeative/motion-educator)

This repository contains only the installer script. No personal data.

## Install

Open Windows PowerShell and run:

```powershell
$u='https://raw.githubusercontent.com/daocaorenchao2023-tech/claude-skills-installer/main/sync-ai-skills.ps1'
$f="$env:TEMP\sync-ai-skills.ps1"
Invoke-WebRequest $u -OutFile $f -UseBasicParsing
powershell -NoProfile -ExecutionPolicy Bypass -File $f -Action Online
```

Prerequisites: Node.js >= 20, Git, FFmpeg, Python 3 + numpy.

CDN fallback: `https://cdn.jsdelivr.net/gh/daocaorenchao2023-tech/claude-skills-installer@main/sync-ai-skills.ps1`

## Offline transfer

The same script also supports `-Action Export` / `-Action Import` to move the installed skills and Playwright browser cache between computers without re-downloading.
