[CmdletBinding(DefaultParameterSetName = 'Generate')]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('generate', 'run', 'validate')]
    [string]$Mode,

    [string]$ProjectRoot = (Split-Path -Parent $PSCommandPath),
    [string]$ProjectScope = '',
    [string]$VpsHost = 'vps',
    [string]$VpsProjectRoot = '',
    [int]$PortStart = 5005,
    [int]$RcloneTimeoutSeconds = 30,

    # run-mode details (typically populated by generated run configuration)
    [ValidateSet('', 'java', 'jar', 'gradle')]
    [string]$RunType = '',
    [string]$MainClass = '',
    [string]$JarPath = '',
    [string]$ProgramArgs = '',
    [string]$VmArgs = '',
    [string]$WorkingDir = '',
    [string]$GradleTasks = '',
    [int]$DebugPort = 0,
    [string]$ConfigName = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RemoteFolderName = '🚀 REMOTE-VPS'
$RemotePrefix = '🚀 [VPS] '
$DebugPrefix = '🐞 [VPS DBG] '
$CompoundPrefix = '🚀 [VPS+Debug] '

if ([string]::IsNullOrWhiteSpace($ProjectScope)) {
    $ProjectScope = Split-Path -Leaf $ProjectRoot
}
if ([string]::IsNullOrWhiteSpace($VpsProjectRoot)) {
    $VpsProjectRoot = "/root/$ProjectScope"
}

$RunConfigDir = Join-Path $ProjectRoot '.idea\runConfigurations'
$LocalWrapperPath = Join-Path $ProjectRoot '.scripts\remote_wrapper.sh'
$RemoteWrapperPath = "$VpsProjectRoot/.scripts/remote_wrapper.sh"

function Escape-XmlValue {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) { return '' }
    return [Security.SecurityElement]::Escape($Value)
}

function Escape-ForBashSingleQuote {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) { return '' }
    $replacement = @'
'"'"'
'@
    return ($Value -replace "'", $replacement.Trim())
}

function Split-CommandLine {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return @()
    }

    # Basic tokenizer for IntelliJ options; keeps quoted blocks intact.
    $tokens = New-Object System.Collections.Generic.List[string]
    $current = New-Object System.Text.StringBuilder
    $inSingle = $false
    $inDouble = $false

    for ($i = 0; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($ch -eq '"' -and -not $inSingle) {
            $inDouble = -not $inDouble
            continue
        }
        if ($ch -eq "'" -and -not $inDouble) {
            $inSingle = -not $inSingle
            continue
        }

        if ([char]::IsWhiteSpace($ch) -and -not $inSingle -and -not $inDouble) {
            if ($current.Length -gt 0) {
                $tokens.Add($current.ToString())
                $null = $current.Clear()
            }
            continue
        }

        if ($ch -eq '\\' -and $i + 1 -lt $Text.Length -and -not $inSingle) {
            $next = $Text[$i + 1]
            if ($next -eq '"' -or [char]::IsWhiteSpace($next)) {
                $null = $current.Append($next)
                $i++
                continue
            }
        }

        $null = $current.Append($ch)
    }

    if ($current.Length -gt 0) {
        $tokens.Add($current.ToString())
    }

    return $tokens.ToArray()
}

function Get-FreeLocalPort {
    param([int]$StartPort = 5005, [int[]]$Reserved = @())

    $port = $StartPort
    while ($port -le 65535) {
        if ($Reserved -contains $port) {
            $port++
            continue
        }

        try {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
            $listener.Start()
            $listener.Stop()
            return $port
        }
        catch {
            $port++
        }
    }

    throw "No free local port found starting at $StartPort."
}

function Stop-ZombieSshTunnel {
    param([int]$LocalPort)

    try {
        $connections = Get-NetTCPConnection -LocalPort $LocalPort -ErrorAction SilentlyContinue
        if ($null -eq $connections) {
            return
        }

        $pids = $connections |
            Select-Object -ExpandProperty OwningProcess -Unique |
            Where-Object { $_ -gt 0 }

        foreach ($pid in $pids) {
            $proc = Get-Process -Id $pid -ErrorAction SilentlyContinue
            if ($null -ne $proc -and $proc.ProcessName -ieq 'ssh') {
                Write-Host "Stopping stale ssh tunnel pid=$pid on port $LocalPort"
                Stop-Process -Id $pid -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch {
        Write-Warning "Could not inspect/stop zombie ssh tunnel on port ${LocalPort}: $($_.Exception.Message)"
    }
}

function Get-OptionValue {
    param($ConfigurationNode, [string]$Name)

    $nodes = @($ConfigurationNode.option)
    foreach ($node in $nodes) {
        if ($node.name -eq $Name) {
            return [string]$node.value
        }
    }

    return ''
}

function Parse-GradleTaskNames {
    param($ConfigurationNode)

    $taskList = New-Object System.Collections.Generic.List[string]
    $extSettings = $ConfigurationNode.ExternalSystemSettings
    if ($null -eq $extSettings) {
        return ''
    }

    foreach ($opt in @($extSettings.option)) {
        if ($opt.name -eq 'taskNames') {
            foreach ($entry in @($opt.list.option)) {
                if (-not [string]::IsNullOrWhiteSpace($entry.value)) {
                    $taskList.Add([string]$entry.value)
                }
            }
        }
    }

    return ($taskList -join ' ')
}

function Get-RunConfigurations {
    param([string]$Directory)

    if (-not (Test-Path -LiteralPath $Directory)) {
        return @()
    }

    $items = New-Object System.Collections.Generic.List[object]
    $files = Get-ChildItem -LiteralPath $Directory -Filter '*.xml' -File | Sort-Object Name

    foreach ($file in $files) {
        [xml]$doc = Get-Content -LiteralPath $file.FullName -Raw
        $component = $doc.component
        if ($null -eq $component) { continue }

        foreach ($cfg in @($component.configuration)) {
            if ($null -eq $cfg) { continue }

            $name = [string]$cfg.name
            if ([string]::IsNullOrWhiteSpace($name)) { continue }

            if ($name.StartsWith($RemotePrefix) -or $name.StartsWith($DebugPrefix) -or $name.StartsWith($CompoundPrefix)) {
                continue
            }

            $type = [string]$cfg.type
            $factory = [string]$cfg.factoryName
            $supported = $false
            $mode = ''
            $mainClass = ''
            $jarPath = ''
            $programArgs = ''
            $vmArgs = ''
            $workingDir = ''
            $gradleTasks = ''

            switch -Regex ($type) {
                '^Application$' {
                    $supported = $true
                    $mode = 'java'
                    $mainClass = Get-OptionValue -ConfigurationNode $cfg -Name 'MAIN_CLASS_NAME'
                    $programArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'PROGRAM_PARAMETERS'
                    $vmArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'VM_PARAMETERS'
                    $workingDir = Get-OptionValue -ConfigurationNode $cfg -Name 'WORKING_DIRECTORY'
                }
                '^JarApplication$' {
                    $supported = $true
                    $mode = 'jar'
                    $jarPath = Get-OptionValue -ConfigurationNode $cfg -Name 'JAR_PATH'
                    $programArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'PROGRAM_PARAMETERS'
                    $vmArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'VM_PARAMETERS'
                    $workingDir = Get-OptionValue -ConfigurationNode $cfg -Name 'WORKING_DIRECTORY'
                }
                '^GradleRunConfiguration$' {
                    $supported = $true
                    $mode = 'gradle'
                    $gradleTasks = Parse-GradleTaskNames -ConfigurationNode $cfg
                    $workingDir = ''
                    $extSettings = $cfg.ExternalSystemSettings
                    if ($null -ne $extSettings) {
                        foreach ($opt in @($extSettings.option)) {
                            if ($opt.name -eq 'externalProjectPath') {
                                $workingDir = [string]$opt.value
                            }
                        }
                    }
                }
                default {
                    if ($factory -eq 'Application') {
                        $supported = $true
                        $mode = 'java'
                        $mainClass = Get-OptionValue -ConfigurationNode $cfg -Name 'MAIN_CLASS_NAME'
                        $programArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'PROGRAM_PARAMETERS'
                        $vmArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'VM_PARAMETERS'
                        $workingDir = Get-OptionValue -ConfigurationNode $cfg -Name 'WORKING_DIRECTORY'
                    }
                    elseif ($factory -eq 'JAR Application') {
                        $supported = $true
                        $mode = 'jar'
                        $jarPath = Get-OptionValue -ConfigurationNode $cfg -Name 'JAR_PATH'
                        $programArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'PROGRAM_PARAMETERS'
                        $vmArgs = Get-OptionValue -ConfigurationNode $cfg -Name 'VM_PARAMETERS'
                        $workingDir = Get-OptionValue -ConfigurationNode $cfg -Name 'WORKING_DIRECTORY'
                    }
                    elseif ($factory -eq 'Gradle') {
                        $supported = $true
                        $mode = 'gradle'
                        $gradleTasks = Parse-GradleTaskNames -ConfigurationNode $cfg
                    }
                }
            }

            if (-not $supported) {
                continue
            }

            if ($mode -eq 'java' -and [string]::IsNullOrWhiteSpace($mainClass)) {
                Write-Warning "Skipping '$name' because MAIN_CLASS_NAME is empty."
                continue
            }
            if ($mode -eq 'jar' -and [string]::IsNullOrWhiteSpace($jarPath)) {
                Write-Warning "Skipping '$name' because JAR_PATH is empty."
                continue
            }
            if ($mode -eq 'gradle' -and [string]::IsNullOrWhiteSpace($gradleTasks)) {
                Write-Warning "Skipping '$name' because no Gradle tasks were found."
                continue
            }

            $items.Add([pscustomobject]@{
                SourceFile   = $file.FullName
                Name         = $name
                Mode         = $mode
                MainClass    = $mainClass
                JarPath      = $jarPath
                ProgramArgs  = $programArgs
                VmArgs       = $vmArgs
                WorkingDir   = $workingDir
                GradleTasks  = $gradleTasks
            })
        }
    }

    return $items.ToArray()
}

function Get-ManagedFileName {
    param([string]$Prefix, [string]$ConfigName)

    $slug = ($ConfigName -replace '[^a-zA-Z0-9._-]+', '_').Trim('_')
    if ([string]::IsNullOrWhiteSpace($slug)) {
        $slug = [Guid]::NewGuid().ToString('N')
    }

    return "${Prefix}_${slug}.xml"
}

function New-ShellRunConfigXml {
    param(
        [string]$Name,
        [string]$ScriptText
    )

    $escapedName = Escape-XmlValue $Name
    $escapedFolder = Escape-XmlValue $RemoteFolderName
    $escapedScriptText = Escape-XmlValue $ScriptText

    return @"
<component name="ProjectRunConfigurationManager">
  <configuration default="false" name="$escapedName" type="ShConfigurationType" folderName="$escapedFolder">
    <option name="SCRIPT_TEXT" value="$escapedScriptText" />
    <option name="INDEPENDENT_SCRIPT_PATH" value="true" />
    <option name="SCRIPT_PATH" value="" />
    <option name="SCRIPT_OPTIONS" value="" />
    <option name="INDEPENDENT_SCRIPT_WORKING_DIRECTORY" value="true" />
    <option name="SCRIPT_WORKING_DIRECTORY" value="`$PROJECT_DIR`$" />
    <option name="EXECUTE_IN_TERMINAL" value="true" />
    <method v="2" />
  </configuration>
</component>
"@
}

function New-RemoteDebugConfigXml {
    param(
        [string]$Name,
        [int]$Port
    )

    $escapedName = Escape-XmlValue $Name
    $escapedFolder = Escape-XmlValue $RemoteFolderName

    return @"
<component name="ProjectRunConfigurationManager">
  <configuration default="false" name="$escapedName" type="Remote" factoryName="Remote JVM Debug" folderName="$escapedFolder">
    <option name="USE_SOCKET_TRANSPORT" value="true" />
    <option name="SERVER_MODE" value="false" />
    <option name="HOST" value="localhost" />
    <option name="PORT" value="$Port" />
    <method v="2" />
  </configuration>
</component>
"@
}

function New-CompoundConfigXml {
    param(
        [string]$Name,
        [string]$VpsConfigName,
        [string]$DebugConfigName
    )

    $escapedName = Escape-XmlValue $Name
    $escapedFolder = Escape-XmlValue $RemoteFolderName
    $escapedVps = Escape-XmlValue $VpsConfigName
    $escapedDbg = Escape-XmlValue $DebugConfigName

    return @"
<component name="ProjectRunConfigurationManager">
  <configuration default="false" name="$escapedName" type="CompoundRunConfigurationType" factoryName="Compound" folderName="$escapedFolder">
    <toRun name="$escapedVps" type="ShConfigurationType" />
    <toRun name="$escapedDbg" type="Remote" />
    <method v="2" />
  </configuration>
</component>
"@
}

function Wait-ScopedRcloneUploads {
    param(
        [string]$Scope,
        [int]$TimeoutSeconds = 30
    )

    $uri = 'http://localhost:5572/vfs/stats'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        try {
            $stats = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 2

            $pending = 0
            $uploads = $stats.uploadsInProgress

            if ($uploads -is [System.Collections.IEnumerable] -and -not ($uploads -is [string])) {
                foreach ($item in $uploads) {
                    $text = ($item | ConvertTo-Json -Compress)
                    if ($text -match [regex]::Escape($Scope)) {
                        $pending++
                    }
                }
            }
            elseif ($uploads -is [int] -or $uploads -is [long]) {
                # Fallback when rclone only exposes a numeric count.
                $pending = [int]$uploads
            }

            if ($pending -le 0) {
                return
            }

            Start-Sleep -Milliseconds 200
        }
        catch {
            Write-Warning "rclone stats endpoint unavailable, skipping wait: $($_.Exception.Message)"
            return
        }
    }

    throw "Timed out waiting for rclone uploads for scope '$Scope'."
}

function Build-OrchestratorRunScript {
    param(
        [pscustomobject]$Config,
        [int]$Port
    )

    $orchestratorPath = '`$PROJECT_DIR`$\.scripts\vps_orchestrator.ps1'
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add('powershell.exe -NoProfile -ExecutionPolicy Bypass -File')
    $parts.Add(('"{0}"' -f $orchestratorPath))
    $parts.Add('-Mode run')
    $parts.Add(('-ProjectRoot "`$PROJECT_DIR`$"'))
    $parts.Add(('-ProjectScope "{0}"' -f $ProjectScope))
    $parts.Add(('-VpsHost "{0}"' -f $VpsHost))
    $parts.Add(('-VpsProjectRoot "{0}"' -f $VpsProjectRoot))
    $parts.Add(('-RunType "{0}"' -f $Config.Mode))
    $parts.Add(('-ConfigName "{0}"' -f $Config.Name))
    $parts.Add(('-DebugPort {0}' -f $Port))

    if (-not [string]::IsNullOrWhiteSpace($Config.MainClass)) {
        $parts.Add(('-MainClass "{0}"' -f $Config.MainClass))
    }
    if (-not [string]::IsNullOrWhiteSpace($Config.JarPath)) {
        $parts.Add(('-JarPath "{0}"' -f $Config.JarPath))
    }
    if (-not [string]::IsNullOrWhiteSpace($Config.ProgramArgs)) {
        $parts.Add(('-ProgramArgs "{0}"' -f $Config.ProgramArgs))
    }
    if (-not [string]::IsNullOrWhiteSpace($Config.VmArgs)) {
        $parts.Add(('-VmArgs "{0}"' -f $Config.VmArgs))
    }
    if (-not [string]::IsNullOrWhiteSpace($Config.WorkingDir)) {
        $parts.Add(('-WorkingDir "{0}"' -f $Config.WorkingDir))
    }
    if (-not [string]::IsNullOrWhiteSpace($Config.GradleTasks)) {
        $parts.Add(('-GradleTasks "{0}"' -f $Config.GradleTasks))
    }

    return ($parts -join ' ')
}

function Build-RemoteWrapperCommand {
    param(
        [string]$RunMode,
        [string]$Main,
        [string]$Jar,
        [string]$Program,
        [string]$Vm,
        [string]$Gradle,
        [string]$WorkDir,
        [int]$Port,
        [string]$VpsRoot,
        [string]$Scope,
        [string]$LocalRoot,
        [string]$WrapperPath
    )

    $args = New-Object System.Collections.Generic.List[string]
    $args.Add('--mode')
    $args.Add($RunMode)
    $args.Add('--vps-path')
    $args.Add($VpsRoot)
    $args.Add('--project-scope')
    $args.Add($Scope)
    $args.Add('--local-project-root')
    $args.Add($LocalRoot)
    $args.Add('--debug-port')
    $args.Add([string]$Port)

    if (-not [string]::IsNullOrWhiteSpace($Main)) {
        $args.Add('--main-class')
        $args.Add($Main)
    }
    if (-not [string]::IsNullOrWhiteSpace($Jar)) {
        $args.Add('--jar-path')
        $args.Add($Jar)
    }
    if (-not [string]::IsNullOrWhiteSpace($Program)) {
        $args.Add('--program-args')
        $args.Add($Program)
    }
    if (-not [string]::IsNullOrWhiteSpace($Vm)) {
        $args.Add('--vm-args')
        $args.Add($Vm)
    }
    if (-not [string]::IsNullOrWhiteSpace($Gradle)) {
        $args.Add('--gradle-tasks')
        $args.Add($Gradle)
    }
    if (-not [string]::IsNullOrWhiteSpace($WorkDir)) {
        $args.Add('--working-dir')
        $args.Add($WorkDir)
    }

    $quotedArgs = $args | ForEach-Object { "'$(Escape-ForBashSingleQuote $_)'" }
    $joined = $quotedArgs -join ' '

    return "bash '$WrapperPath' $joined"
}

function Invoke-RunMode {
    if ([string]::IsNullOrWhiteSpace($RunType)) {
        throw 'run mode requires -RunType'
    }

    if (-not (Test-Path -LiteralPath $LocalWrapperPath)) {
        throw "Missing local wrapper at '$LocalWrapperPath'. Run setup.ps1 first."
    }

    if ($DebugPort -le 0) {
        $DebugPort = Get-FreeLocalPort -StartPort $PortStart
    }

    Wait-ScopedRcloneUploads -Scope $ProjectScope -TimeoutSeconds $RcloneTimeoutSeconds
    Stop-ZombieSshTunnel -LocalPort $DebugPort

    $label = if ([string]::IsNullOrWhiteSpace($ConfigName)) { $RunType } else { $ConfigName }
    Write-Host "Launching '$label' on VPS with debug port $DebugPort"

    $tunnelArgs = @('-nNT', '-L', "$DebugPort`:localhost:$DebugPort", $VpsHost)
    $tunnelProcess = Start-Process -FilePath 'ssh' -ArgumentList $tunnelArgs -WindowStyle Hidden -PassThru

    try {
        Start-Sleep -Milliseconds 200
        $remoteCommand = Build-RemoteWrapperCommand `
            -RunMode $RunType `
            -Main $MainClass `
            -Jar $JarPath `
            -Program $ProgramArgs `
            -Vm $VmArgs `
            -Gradle $GradleTasks `
            -WorkDir $WorkingDir `
            -Port $DebugPort `
            -VpsRoot $VpsProjectRoot `
            -Scope $ProjectScope `
            -LocalRoot $ProjectRoot `
            -WrapperPath $RemoteWrapperPath

        & ssh $VpsHost $remoteCommand
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0) {
            throw "Remote command failed with exit code $exitCode"
        }
    }
    finally {
        if ($null -ne $tunnelProcess) {
            try {
                if (-not $tunnelProcess.HasExited) {
                    Stop-Process -Id $tunnelProcess.Id -Force -ErrorAction SilentlyContinue
                }
            }
            catch {
                Write-Warning "Failed to stop tunnel process $($tunnelProcess.Id): $($_.Exception.Message)"
            }
        }
    }
}

function Invoke-GenerateMode {
    if (-not (Test-Path -LiteralPath $RunConfigDir)) {
        New-Item -ItemType Directory -Path $RunConfigDir | Out-Null
    }

    $configs = @(Get-RunConfigurations -Directory $RunConfigDir)
    if ($configs.Count -eq 0) {
        Write-Warning "No supported run configurations found in '$RunConfigDir'."
        return
    }

    $reservedPorts = New-Object System.Collections.Generic.List[int]

    foreach ($cfg in $configs) {
        $port = Get-FreeLocalPort -StartPort $PortStart -Reserved $reservedPorts.ToArray()
        $reservedPorts.Add($port)

        $remoteName = "$RemotePrefix$($cfg.Name)"
        $debugName = "$DebugPrefix$($cfg.Name)"
        $compoundName = "$CompoundPrefix$($cfg.Name)"

        $runScript = Build-OrchestratorRunScript -Config $cfg -Port $port

        $remoteXml = New-ShellRunConfigXml -Name $remoteName -ScriptText $runScript
        $debugXml = New-RemoteDebugConfigXml -Name $debugName -Port $port
        $compoundXml = New-CompoundConfigXml -Name $compoundName -VpsConfigName $remoteName -DebugConfigName $debugName

        $remoteFile = Join-Path $RunConfigDir (Get-ManagedFileName -Prefix 'vps_remote' -ConfigName $cfg.Name)
        $debugFile = Join-Path $RunConfigDir (Get-ManagedFileName -Prefix 'vps_debug' -ConfigName $cfg.Name)
        $compoundFile = Join-Path $RunConfigDir (Get-ManagedFileName -Prefix 'vps_compound' -ConfigName $cfg.Name)

        Set-Content -LiteralPath $remoteFile -Value $remoteXml -Encoding UTF8
        Set-Content -LiteralPath $debugFile -Value $debugXml -Encoding UTF8
        Set-Content -LiteralPath $compoundFile -Value $compoundXml -Encoding UTF8

        Write-Host "Generated: $remoteName"
        Write-Host "Generated: $debugName"
        Write-Host "Generated: $compoundName"
    }
}

function Invoke-ValidateMode {
    $errors = New-Object System.Collections.Generic.List[string]

    if (-not (Test-Path -LiteralPath $RunConfigDir)) {
        $errors.Add("Missing run configuration directory: $RunConfigDir")
    }

    if (-not (Test-Path -LiteralPath $LocalWrapperPath)) {
        $errors.Add("Missing wrapper script: $LocalWrapperPath")
    }

    try {
        $null = Get-FreeLocalPort -StartPort $PortStart
    }
    catch {
        $errors.Add($_.Exception.Message)
    }

    if ($errors.Count -gt 0) {
        foreach ($err in $errors) { Write-Error $err }
        throw 'Validation failed.'
    }

    Write-Host 'Validation successful.'
}

switch ($Mode) {
    'generate' { Invoke-GenerateMode }
    'run' { Invoke-RunMode }
    'validate' { Invoke-ValidateMode }
    default { throw "Unsupported mode: $Mode" }
}




