# HybridRemoteDev

Framework to run IntelliJ configurations (Gradle, Java, JAR) on a Linux VPS while keeping the project local on Windows.

## Quick Install

1. Place `setup.ps1` at the root of your IntelliJ project.
2. Run the script in PowerShell:

```powershell
.\setup.ps1 -GitHubUser "YOUR_USER"
```

3. Open or reload IntelliJ: `🚀 [VPS] ...` configurations are generated automatically.

## How It Works

- `setup.ps1` downloads required scripts into `.scripts/`.
- `vps_orchestrator.ps1` reads IntelliJ run configs and creates VPS + debug clones.
- `remote_wrapper.sh` runs Java/Gradle commands on the VPS over SSH, with Windows-to-Linux path mapping.


