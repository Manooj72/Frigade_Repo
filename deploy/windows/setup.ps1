<#
Sets up MindZen VMS (this Frigate fork) and Home Assistant on a Windows PC, inside WSL2 (Ubuntu 24.04).
The guide is deploy/windows/README.md.

  powershell -ExecutionPolicy Bypass -File setup.ps1                 install, continue after a reboot, or update
  powershell -ExecutionPolicy Bypass -File setup.ps1 -Check          only test whether this PC is suitable
  powershell -ExecutionPolicy Bypass -File setup.ps1 -AllowNetwork   also let other devices open ports 8971 and 8123

Run it from PowerShell "as administrator", in the Windows account that will stay signed in on this PC
(WSL belongs to one Windows account). Safe to run again at any time.
#>
param(
    [switch]$Check,
    [switch]$AllowNetwork,
    [string]$Distro = 'Ubuntu-24.04',
    [string]$RepoUrl = 'https://github.com/Manooj72/Frigade_Repo.git'
)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'
$TaskName = 'MindZen VMS (WSL)'

function Write-Step($Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Stop-Setup($Text) { Write-Host "`nSTOPPED: $Text" -ForegroundColor Red; exit 1 }
function Assert-Ok($Text) { if ($LASTEXITCODE -ne 0) { Stop-Setup $Text } }

# ------------------------------------------------------------------ is this PC suitable?
Write-Step 'Checking this PC'
$computer = Get-CimInstance Win32_ComputerSystem
$build = [Environment]::OSVersion.Version.Build
$ram = [math]::Round($computer.TotalPhysicalMemory / 1GB)
$free = [math]::Round((Get-PSDrive ($env:SystemDrive[0])).Free / 1GB)
# Windows reports the firmware flag as False while a hypervisor is already running, so test both
$virtual = $computer.HypervisorPresent -or ((Get-CimInstance Win32_Processor | Select-Object -First 1).VirtualizationFirmwareEnabled)
$mirrored = $build -ge 22621
$problems = @()
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { $problems += "a 64-bit Intel or AMD processor is needed (found $env:PROCESSOR_ARCHITECTURE)" }
if ($build -lt 19041) { $problems += 'Windows is too old, WSL2 needs Windows 10 version 2004 or newer' }
if (-not $virtual) { $problems += 'virtualization is off: enable Intel VT-x / AMD-V (SVM) in the BIOS/UEFI' }
if ($ram -lt 7) { $problems += "8 GB RAM is the minimum (found $ram GB)" }
# only for a new install: an update needs little space, and the install itself has used most of the 40 GB
$isNew = @(wsl.exe --list --quiet) -notcontains $Distro
if ($isNew -and $free -lt 40) { $problems += "40 GB free on $env:SystemDrive is the minimum, plus room for recordings (found $free GB)" }
Write-Host "Windows build $build, $ram GB RAM, $free GB free, virtualization: $virtual"
if ($ram -lt 15) { Write-Host 'NOTE: under 16 GB RAM, see "Slow PC" in deploy/windows/README.md' -ForegroundColor Yellow }
if (-not $mirrored) { Write-Host 'NOTE: before Windows 11 22H2 the pages only open on this PC itself, not from other devices' -ForegroundColor Yellow }
if ($problems) { Stop-Setup ("this PC is not suitable:`n  - " + ($problems -join "`n  - ")) }
if ($Check) { Write-Host 'This PC is suitable.' -ForegroundColor Green; exit 0 }

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Setup 'open PowerShell with "Run as administrator" and start this again'
}

# ------------------------------------------------------------------ WSL
Write-Step 'WSL'
wsl.exe --status | Out-Null
if ($LASTEXITCODE -ne 0) {
    wsl.exe --install --no-distribution
    Assert-Ok 'WSL could not be installed (see above)'
    Write-Host "`nRESTART this PC now, then run the same command again to continue." -ForegroundColor Yellow
    exit 0
}
$wslConfig = Join-Path $env:USERPROFILE '.wslconfig'
if (Test-Path $wslConfig) {
    Write-Host "kept the existing $wslConfig"
    if ($mirrored -and -not (Select-String -Path $wslConfig -Pattern '^\s*networkingMode\s*=\s*mirrored' -Quiet)) {
        Write-Host 'NOTE: it has no "networkingMode=mirrored" under [wsl2]; other devices cannot open the pages without it' -ForegroundColor Yellow
    }
} else {
    # WSL only takes half of the RAM by default, too little for Frigate on an 8 GB PC
    $lines = @('[wsl2]', "memory=$([math]::Floor($ram * 0.7))GB", 'swap=8GB')
    if ($mirrored) { $lines += 'networkingMode=mirrored' }
    $lines += @('', '[general]', 'instanceIdleTimeout=-1', '')
    [IO.File]::WriteAllText($wslConfig, ($lines -join "`r`n"))
    Write-Host "wrote $wslConfig"
    Read-Host 'WSL has to restart to use it; this closes other Linux windows on this PC. Press Enter to continue'
    wsl.exe --shutdown
}

# ------------------------------------------------------------------ Ubuntu
Write-Step $Distro
if (@(wsl.exe --list --quiet) -notcontains $Distro) {
    wsl.exe --install -d $Distro --no-launch
    Assert-Ok "$Distro could not be installed (see above)"
}
function Get-LinuxUid { [string](wsl.exe -d $Distro -- id -u) }
if ((Get-LinuxUid) -eq '0') {
    Write-Host 'Ubuntu now asks for a new user name (lowercase) and a password.' -ForegroundColor Yellow
    Write-Host 'When you then see a prompt ending in $, type: exit' -ForegroundColor Yellow
    wsl.exe -d $Distro
}
if ((Get-LinuxUid) -in '', '0') { Stop-Setup "$Distro has no normal user yet. Run: wsl -d $Distro   create the user, then start this again" }
$user = [string](wsl.exe -d $Distro -- whoami)
$repo = "/home/$user/frigate"
wsl.exe -d $Distro -- test -d /run/systemd/system
Assert-Ok "systemd is off in ${Distro}: add [boot] and systemd=true to /etc/wsl.conf, run wsl --shutdown, then start this again"
Write-Host "Linux user: $user"

# ------------------------------------------------------------------ code from Git + settings
Write-Step "Code from Git ($repo)"
wsl.exe -d $Distro -- test -d "$repo/.git"
if ($LASTEXITCODE -eq 0) {
    wsl.exe -d $Distro --cd $repo -- git pull --ff-only
    Assert-Ok 'git pull failed (see above)'
} else {
    wsl.exe -d $Distro -u root -- apt-get update -q
    wsl.exe -d $Distro -u root -- apt-get install -y -q git nano
    Assert-Ok 'git could not be installed in Ubuntu'
    wsl.exe -d $Distro -- git clone $RepoUrl $repo
    Assert-Ok 'git clone failed (see above)'
}
$settings = "$repo/deploy/server/server.env"
wsl.exe -d $Distro -- test -f $settings
if ($LASTEXITCODE -ne 0) { wsl.exe -d $Distro -- cp "$settings.example" $settings }
wsl.exe -d $Distro -- chmod 600 $settings
wsl.exe -d $Distro -- grep -q change-me $settings
if ($LASTEXITCODE -eq 0) {
    Read-Host 'Next: fill in the NVR address, user and password. Save with Ctrl+O, Enter; close with Ctrl+X. Press Enter to start'
    wsl.exe -d $Distro -- nano $settings
    wsl.exe -d $Distro -- grep -q change-me $settings
    if ($LASTEXITCODE -eq 0) { Stop-Setup 'NVR_PASSWORD is still "change-me". Run this again and fill it in' }
}

# ------------------------------------------------------------------ Frigate + Home Assistant
Write-Step 'Frigate and Home Assistant (the first time takes 30 to 60 minutes)'
# A clean PATH: WSL appends the Windows folders, where a Windows copy of npm or git could be picked up
$linuxPath = 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/wsl/lib'
wsl.exe -d $Distro -u root --cd $repo -- env "SUDO_USER=$user" $linuxPath bash deploy/server/install.sh
Assert-Ok 'the installer stopped (see the last lines above). Fix that and run this again'

# ------------------------------------------------------------------ keep it running
Write-Step 'Start automatically when this Windows account signs in'
# WSL stops a distro that no Windows program uses; this hidden process keeps it, and its services, running
$action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless wsl.exe -d $Distro --exec /bin/sleep infinity"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
$principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive
$options = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $options -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
powercfg.exe /change standby-timeout-ac 0
Write-Host "task `"$TaskName`" created; sleep is off while on mains power"

if ($AllowNetwork) {
    Write-Step 'Firewall: let other devices open ports 8971 and 8123'
    if (-not $mirrored) {
        Write-Host 'skipped: needs Windows 11 22H2 or newer' -ForegroundColor Yellow
    } elseif (Get-NetFirewallHyperVRule -Name 'MindZenVMS' -ErrorAction SilentlyContinue) {
        Write-Host 'already allowed'
    } else {
        # this id is the fixed one Windows uses for WSL
        New-NetFirewallHyperVRule -Name 'MindZenVMS' -DisplayName 'MindZen VMS and Home Assistant' -Direction Inbound `
            -VMCreatorId '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' -Protocol TCP -LocalPorts 8971, 8123 -Action Allow | Out-Null
        Write-Host 'allowed'
    }
}

Write-Host "`nDone. On this PC open:" -ForegroundColor Green
Write-Host '  Cameras:         http://localhost:8971   (user admin, password: see the installer output above)'
Write-Host '  Home Assistant:  http://localhost:8123   (create the owner account now)'
