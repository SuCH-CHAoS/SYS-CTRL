$ErrorActionPreference = 'Stop'

$script:AppVersion = [version]'2.1.0'
$script:AppName = ('SYS CTRL v{0}' -f $script:AppVersion)
$script:Author = 'Made By SuCH CHAoS'
$script:GitHubRepository = 'SuCH-CHAoS/SYS-CTRL'
$script:UpdateStatus = $null
$script:PowerRequested = $false
$script:RelaunchRequested = $false
$script:UpdateNotice = $null
$script:UpdateStage = $null
$script:UpdateProgress = $null
$script:LockLimit = 15
$script:LastPanel = $null
$script:CurrentScene = $null
$script:UseAnsi = $false
$script:UpdateRequest = $null
$script:OriginalConsoleMode = $null
$script:NextWorkFrame = [DateTime]::MinValue
$script:AnimationClock = [Diagnostics.Stopwatch]::StartNew()
$script:StyleCache = @{}
# Pure black, cyan command markers, green data, and yellow power controls.
# ConsoleColor names provide a readable fallback in older console hosts.
$script:Theme = @{
    Black = @(0, 0, 0); DarkBlue = @(20, 43, 76); DarkGreen = @(25, 93, 54)
    DarkCyan = @(47, 102, 119); DarkRed = @(127, 43, 48); DarkMagenta = @(104, 61, 132)
    DarkYellow = @(140, 112, 49); Gray = @(190, 199, 205); DarkGray = @(119, 132, 140)
    Blue = @(85, 156, 255); Green = @(84, 224, 139); Cyan = @(64, 211, 239)
    Red = @(255, 96, 105); Magenta = @(204, 123, 255); Yellow = @(255, 211, 92)
    White = @(236, 241, 244)
}
$script:SourceDirectory = if ($env:SYSCTRL_SCRIPT) { Split-Path -Parent $env:SYSCTRL_SCRIPT } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { $null }


function Format-Bytes {
    param([long]$Bytes)

    $prefix = if ($Bytes -lt 0) { '-' } else { '' }
    [double]$absoluteBytes = [math]::Abs([double]$Bytes)

    if ($absoluteBytes -ge 1TB) { return ('{0}{1:N2} TB' -f $prefix, ($absoluteBytes / 1TB)) }
    if ($absoluteBytes -ge 1GB) { return ('{0}{1:N2} GB' -f $prefix, ($absoluteBytes / 1GB)) }
    if ($absoluteBytes -ge 1MB) { return ('{0}{1:N2} MB' -f $prefix, ($absoluteBytes / 1MB)) }
    if ($absoluteBytes -ge 1KB) { return ('{0}{1:N1} KB' -f $prefix, ($absoluteBytes / 1KB)) }
    return ('{0}{1} B' -f $prefix, $absoluteBytes)
}

function Get-SystemDrive {
    $driveName = $env:SystemDrive -replace '[:\\]', ''
    return Get-PSDrive -Name $driveName -ErrorAction SilentlyContinue
}

function Get-SysCtrlFileVersion {
    param([string]$Path)
    $source = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true))
    $tokens = $null
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw 'The update contains invalid PowerShell source.' }
    if ($source -notmatch '(?m)^\$script:AppVersion\s*=\s*\[version\]''(?<Version>\d+\.\d+\.\d+(?:\.\d+)?)''\s*$') { throw 'The update has no valid SYS CTRL version.' }
    return [version]$Matches.Version
}

function Assert-UpdatePath {
    param([string]$Path, [switch]$Directory)
    $full = [IO.Path]::GetFullPath($Path)
    $current = $full
    while ($current) {
        if ([IO.File]::Exists($current) -or [IO.Directory]::Exists($current)) {
            $attributes = [IO.File]::GetAttributes($current)
            if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Automatic updates cannot replace linked files or folders.' }
            if ($current -eq $full) {
                $isDirectory = ($attributes -band [IO.FileAttributes]::Directory) -ne 0
                if ($isDirectory -ne $Directory.IsPresent) { throw 'An update path has the wrong file type.' }
            }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
}

function Get-UpdatePaths {
    if ([string]::IsNullOrWhiteSpace($script:SourceDirectory)) { throw 'The installation folder is unavailable.' }
    $root = [IO.Path]::GetFullPath($script:SourceDirectory).TrimEnd('\')
    if ($root -eq [IO.Path]::GetPathRoot($root).TrimEnd('\')) { throw 'Keep SYS CTRL in its own folder to receive automatic updates.' }
    Assert-UpdatePath -Path $root -Directory
    $backup = Join-Path $root '.sysctrl-backup'
    Assert-UpdatePath -Path $backup -Directory
    $paths = [pscustomobject]@{
        Root = $root; Backup = $backup; Journal = (Join-Path $backup 'pending.json')
        Lock = (Join-Path $root '.sysctrl-update.lock'); Files = @('SYS CTRL.bat', 'SystemControl.ps1', 'README.md')
    }
    Assert-UpdatePath -Path $paths.Journal
    Assert-UpdatePath -Path $paths.Lock
    foreach ($name in $paths.Files) {
        Assert-UpdatePath -Path (Join-Path $root $name)
        Assert-UpdatePath -Path (Join-Path $backup $name)
        Assert-UpdatePath -Path (Join-Path $backup ('.restore-' + $name))
    }
    return $paths
}

function Remove-UpdateStage {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [IO.Directory]::Exists($Path)) { return }
    try {
        $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
        $root = [IO.Path]::GetFullPath($script:SourceDirectory).TrimEnd('\')
        if ([IO.Path]::GetDirectoryName($full) -ne $root -or [IO.Path]::GetFileName($full) -notmatch '^\.sysctrl-update-[a-f0-9]{32}$') { return }
        Assert-UpdatePath -Path $full -Directory
        foreach ($name in @('release.zip', 'SYS CTRL.bat', 'SystemControl.ps1', 'README.md')) {
            $file = Join-Path $full $name
            Assert-UpdatePath -Path $file
            if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
        }
        [IO.Directory]::Delete($full, $false)
    } catch { }
}

function Get-GitHubUpdateStatus {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $headers = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = ('SYS-CTRL/{0}' -f $script:AppVersion) }
        $release = Invoke-RestMethod -Uri ('https://api.github.com/repos/{0}/releases/latest' -f $script:GitHubRepository) -Headers $headers -TimeoutSec 8 -ErrorAction Stop
        if ($release.draft -or $release.prerelease -or $release.tag_name -cnotmatch '^v(?<Version>\d+\.\d+\.\d+(?:\.\d+)?)$') { throw 'The latest release has no supported version tag.' }
        $latest = [version]$Matches.Version
        if ($latest -eq $script:AppVersion) {
            return [pscustomobject]@{ State = 'Current'; Text = ('SYS CTRL v{0} is current / automatic updates enabled' -f $latest); Color = [ConsoleColor]::Green }
        }
        if ($latest -lt $script:AppVersion) {
            return [pscustomobject]@{ State = 'LocalAhead'; Text = 'Local build / newer than the published release'; Color = [ConsoleColor]::DarkGray }
        }
        $name = 'SYS-CTRL-' + $release.tag_name + '.zip'
        $assets = @($release.assets | Where-Object { $_.name -ceq $name -and $_.state -eq 'uploaded' })
        if ($assets.Count -ne 1 -or $assets[0].digest -notmatch '^sha256:(?<Hash>[a-fA-F0-9]{64})$') { throw 'The new release has no verified update package.' }
        $digest = $Matches.Hash
        $asset = $assets[0]
        $expectedUrl = 'https://github.com/{0}/releases/download/{1}/{2}' -f $script:GitHubRepository, $release.tag_name, $name
        if ($asset.browser_download_url -cne $expectedUrl -or $asset.size -lt 100 -or $asset.size -gt 5MB) { throw 'The release package metadata is invalid.' }
        $paths = Get-UpdatePaths
        if ($null -ne $script:UpdateProgress) {
            $script:UpdateProgress.State = 'Downloading'
            $script:UpdateProgress.Text = 'Downloading SYS CTRL v' + $latest
        }
        Assert-UpdatePath -Path $script:UpdateStage -Directory
        [void][IO.Directory]::CreateDirectory($script:UpdateStage)
        $archivePath = Join-Path $script:UpdateStage 'release.zip'
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $expectedUrl -UseBasicParsing -OutFile $archivePath -TimeoutSec 40 -ErrorAction Stop
        if ((Get-Item -LiteralPath $archivePath).Length -ne $asset.size -or (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash -ne $digest) { throw 'The downloaded package failed SHA-256 verification.' }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipFile]::OpenRead($archivePath)
        $hashes = @{}
        try {
            if ($archive.Entries.Count -ne $paths.Files.Count) { throw 'The package has unexpected files.' }
            foreach ($fileName in $paths.Files) {
                $entries = @($archive.Entries | Where-Object { $_.FullName -ceq $fileName })
                if ($entries.Count -ne 1 -or $entries[0].Length -lt 1 -or $entries[0].Length -gt 2MB) { throw 'The package file list is invalid.' }
                $target = Join-Path $script:UpdateStage $fileName
                $output = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                $entryStream = $null
                try { $entryStream = $entries[0].Open(); $entryStream.CopyTo($output) }
                finally { if ($entryStream) { $entryStream.Dispose() }; $output.Dispose() }
                $hashes[$fileName] = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
            }
        } finally { $archive.Dispose() }
        if ((Get-SysCtrlFileVersion -Path (Join-Path $script:UpdateStage 'SystemControl.ps1')) -ne $latest) { throw 'The package version does not match its release.' }
        $launcher = [IO.File]::ReadAllText((Join-Path $script:UpdateStage 'SYS CTRL.bat'), [Text.Encoding]::UTF8)
        if ($launcher -notmatch '(?im)^@echo off' -or $launcher -notmatch 'SystemControl\.ps1' -or $launcher.Contains([string][char]0)) { throw 'The package launcher is invalid.' }
        return [pscustomobject]@{
            State = 'Ready'; Text = ('SYS CTRL v{0} downloaded / ready to install' -f $latest); Color = [ConsoleColor]::Green
            Package = [pscustomobject]@{ Version = $latest.ToString(); Stage = $script:UpdateStage; Hashes = $hashes }
        }
    } catch {
        Remove-UpdateStage -Path $script:UpdateStage
        return [pscustomobject]@{ State = 'Unavailable'; Text = ('Auto update unavailable: ' + $_.Exception.Message); Color = [ConsoleColor]::DarkGray }
    }
}

function Start-GitHubUpdateCheck {
    $script:UpdateStatus = [pscustomobject]@{ State = 'Pending'; Text = 'Checking GitHub for updates...'; Color = [ConsoleColor]::DarkGray }
    $worker = $null
    try {
        $worker = [PowerShell]::Create()
        $definitions = foreach ($name in @('Get-SysCtrlFileVersion', 'Assert-UpdatePath', 'Get-UpdatePaths', 'Remove-UpdateStage', 'Get-GitHubUpdateStatus')) {
            'function ' + $name + ' {' + (Get-Item ('Function:' + $name)).Definition + '}'
        }
        $code = 'param($Version, $Repository, $Root, $Stage, $ProgressState) $ErrorActionPreference = ''Stop''; $script:AppVersion = [version]$Version; $script:GitHubRepository = $Repository; $script:SourceDirectory = $Root; $script:UpdateStage = $Stage; $script:UpdateProgress = $ProgressState; ' + ($definitions -join [Environment]::NewLine) + '; Get-GitHubUpdateStatus'
        $stage = Join-Path $script:SourceDirectory ('.sysctrl-update-' + [guid]::NewGuid().ToString('N'))
        $progressState = [hashtable]::Synchronized(@{ State = 'Pending'; Text = 'Checking GitHub for updates...' })
        [void]$worker.AddScript($code).AddArgument($script:AppVersion.ToString()).AddArgument($script:GitHubRepository).AddArgument($script:SourceDirectory).AddArgument($stage).AddArgument($progressState)
        $script:UpdateRequest = [pscustomobject]@{ Worker = $worker; Handle = $worker.BeginInvoke(); Stage = $stage; Progress = $progressState }
    } catch {
        if ($worker) { $worker.Dispose() }
        $script:UpdateStatus = [pscustomobject]@{ State = 'Unavailable'; Text = 'Automatic update check unavailable'; Color = [ConsoleColor]::DarkGray }
    }
}

function Complete-GitHubUpdateCheck {
    if ($null -eq $script:UpdateRequest) { return }
    if (-not $script:UpdateRequest.Handle.IsCompleted) {
        if ($script:UpdateRequest.Progress.State -eq 'Downloading') {
            $script:UpdateStatus = [pscustomobject]@{ State = 'Downloading'; Text = $script:UpdateRequest.Progress.Text; Color = [ConsoleColor]::Cyan }
        }
        return
    }
    $request = $script:UpdateRequest
    try {
        $result = @($request.Worker.EndInvoke($request.Handle))
        if ($result.Count -eq 0) { throw 'The update check returned no result.' }
        $script:UpdateStatus = $result[-1]
        if ($script:UpdateStatus.State -ne 'Ready') { Remove-UpdateStage -Path $request.Stage }
    } catch {
        Remove-UpdateStage -Path $request.Stage
        $script:UpdateStatus = [pscustomobject]@{ State = 'Unavailable'; Text = 'Automatic update check unavailable'; Color = [ConsoleColor]::DarkGray }
    } finally {
        $request.Worker.Dispose()
        $script:UpdateRequest = $null
    }
}

function Write-UpdateJournal {
    param($Paths, $Journal)

    $temporary = Join-Path $Paths.Backup 'pending.tmp'
    Assert-UpdatePath -Path $temporary
    [IO.File]::WriteAllText($temporary, ($Journal | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($Paths.Journal)) { [IO.File]::Replace($temporary, $Paths.Journal, [NullString]::Value) }
    else { [IO.File]::Move($temporary, $Paths.Journal) }
}

function Restore-PreviousSysCtrl {
    param($Paths, $Journal)

    # Check every backup before changing any installed file.
    foreach ($name in $Paths.Files) {
        if ($Journal.HadOriginal.$name) {
            $backup = Join-Path $Paths.Backup $name
            if (-not [IO.File]::Exists($backup) -or (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash -ne $Journal.OldHashes.$name) {
                throw 'The previous version could not be verified. Keep the backup folder and reinstall SYS CTRL.'
            }
        }
    }
    foreach ($name in $Paths.Files) {
        $target = Join-Path $Paths.Root $name
        if ($Journal.HadOriginal.$name) {
            $temporary = Join-Path $Paths.Backup ('.restore-' + $name)
            [IO.File]::Copy((Join-Path $Paths.Backup $name), $temporary, $true)
            if ([IO.File]::Exists($target)) { [IO.File]::Replace($temporary, $target, [NullString]::Value, $true) }
            else { [IO.File]::Move($temporary, $target) }
        } elseif ([IO.File]::Exists($target)) {
            if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $Journal.NewHashes.$name) {
                throw 'An installed file changed during recovery. Keep the backup folder and reinstall SYS CTRL.'
            }
            [IO.File]::Delete($target)
        }
    }
    [IO.File]::Delete($Paths.Journal)
    Remove-UpdateStage -Path $Journal.Stage
}

function Repair-InterruptedSysCtrlUpdate {
    if (-not $script:SourceDirectory -or -not [IO.File]::Exists((Join-Path $script:SourceDirectory '.sysctrl-backup\pending.json'))) { return }
    $paths = Get-UpdatePaths
    if (-not [IO.File]::Exists($paths.Journal)) { return }
    $lock = $null
    try {
        for ($attempt = 0; $attempt -lt 20 -and $null -eq $lock; $attempt++) {
            try { $lock = [IO.File]::Open($paths.Lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
            catch [IO.IOException] { Start-Sleep -Milliseconds 100 }
        }
        if ($null -eq $lock) { throw 'Another SYS CTRL instance is installing an update. Reopen this copy when it finishes.' }
        if (-not [IO.File]::Exists($paths.Journal)) { return }
        $journal = [IO.File]::ReadAllText($paths.Journal, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($journal.State -notin @('Applying', 'Committed') -or
            $journal.FromVersion -notmatch '^\d+\.\d+\.\d+(?:\.\d+)?$' -or
            $journal.ToVersion -notmatch '^\d+\.\d+\.\d+(?:\.\d+)?$') { throw 'Update recovery information is invalid. Keep the backup folder and reinstall SYS CTRL.' }
        foreach ($name in $paths.Files) {
            if ($journal.NewHashes.$name -notmatch '^[a-fA-F0-9]{64}$' -or
                $journal.HadOriginal.$name -isnot [bool] -or
                ($journal.HadOriginal.$name -and $journal.OldHashes.$name -notmatch '^[a-fA-F0-9]{64}$')) {
                throw 'Update recovery information is incomplete. Keep the backup folder and reinstall SYS CTRL.'
            }
        }
        $committed = $journal.State -eq 'Committed'
        foreach ($name in $paths.Files) {
            $target = Join-Path $paths.Root $name
            if (-not [IO.File]::Exists($target) -or (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $journal.NewHashes.$name) { $committed = $false }
        }
        if ($committed) {
            if ($script:AppVersion -ne [version]$journal.ToVersion) { $script:RelaunchRequested = $true; return }
            $script:UpdateNotice = 'SYS CTRL v{0} downloaded and installed successfully.' -f $journal.ToVersion
            [IO.File]::Delete($paths.Journal)
            Remove-UpdateStage -Path $journal.Stage
        } else {
            Restore-PreviousSysCtrl -Paths $paths -Journal $journal
            $script:UpdateNotice = 'The interrupted update was rolled back. The previous version is ready.'
            if ($script:AppVersion -ne [version]$journal.FromVersion) { $script:RelaunchRequested = $true }
        }
    } finally { if ($lock) { $lock.Dispose() } }
}

function Install-SysCtrlUpdate {
    param($Package)

    $paths = Get-UpdatePaths
    $stage = [IO.Path]::GetFullPath($Package.Stage).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($stage) -ne $paths.Root -or [IO.Path]::GetFileName($stage) -notmatch '^\.sysctrl-update-[a-f0-9]{32}$') { throw 'The update staging location is invalid.' }
    Assert-UpdatePath -Path $stage -Directory
    $lock = $null
    $journal = $null
    try {
        $lock = [IO.File]::Open($paths.Lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $installedVersion = Get-SysCtrlFileVersion -Path (Join-Path $paths.Root 'SystemControl.ps1')
        if ($installedVersion -ge [version]$Package.Version) {
            Remove-UpdateStage -Path $stage
            return ($installedVersion -gt $script:AppVersion)
        }
        if ([version]$Package.Version -le $script:AppVersion) { throw 'Older versions cannot replace this copy.' }
        if ([IO.File]::Exists($paths.Journal)) { throw 'A previous update needs recovery. Reopen SYS CTRL before trying again.' }
        foreach ($name in $paths.Files) {
            $file = Join-Path $stage $name
            Assert-UpdatePath -Path $file
            if ($Package.Hashes[$name] -notmatch '^[a-fA-F0-9]{64}$' -or
                -not [IO.File]::Exists($file) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $Package.Hashes[$name]) {
                throw 'An update file changed after download. Nothing was installed.'
            }
        }
        if ((Get-SysCtrlFileVersion -Path (Join-Path $stage 'SystemControl.ps1')) -ne [version]$Package.Version) { throw 'The staged version does not match the update.' }
        [void][IO.Directory]::CreateDirectory($paths.Backup)
        $oldHashes = @{}
        $hadOriginal = @{}
        foreach ($name in $paths.Files) {
            $target = Join-Path $paths.Root $name
            $hadOriginal[$name] = [IO.File]::Exists($target)
            if ($hadOriginal[$name]) {
                $oldHashes[$name] = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
                [IO.File]::Copy($target, (Join-Path $paths.Backup $name), $true)
            }
        }
        $journal = [pscustomobject]@{
            State = 'Applying'; FromVersion = $installedVersion.ToString(); ToVersion = [string]$Package.Version
            Stage = $stage; HadOriginal = $hadOriginal; OldHashes = $oldHashes; NewHashes = $Package.Hashes
        }
        Write-UpdateJournal -Paths $paths -Journal $journal
        $index = 0
        foreach ($name in $paths.Files) {
            $source = Join-Path $stage $name
            $target = Join-Path $paths.Root $name
            if ([IO.File]::Exists($target)) { [IO.File]::Replace($source, $target, [NullString]::Value, $true) }
            else { [IO.File]::Move($source, $target) }
            $index++
            Write-RetroMeter -Label 'INSTALLING SYS CTRL' -Current $index -Total $paths.Files.Count
        }
        foreach ($name in $paths.Files) {
            if ((Get-FileHash -LiteralPath (Join-Path $paths.Root $name) -Algorithm SHA256).Hash -ne $Package.Hashes[$name]) { throw 'An installed update file failed verification.' }
        }
        $journal.State = 'Committed'
        Write-UpdateJournal -Paths $paths -Journal $journal
        Remove-UpdateStage -Path $stage
        return $true
    } catch {
        $failure = $_
        if ($null -ne $journal -and [IO.File]::Exists($paths.Journal)) {
            try { Restore-PreviousSysCtrl -Paths $paths -Journal $journal }
            catch { throw ('The update needs recovery on the next launch. ' + $_.Exception.Message) }
        }
        Remove-UpdateStage -Path $stage
        throw $failure
    } finally { if ($lock) { $lock.Dispose() } }
}

function Invoke-SysCtrlSelfUpdate {
    $package = $script:UpdateStatus.Package
    Show-ModulePanel -Title 'SYS CTRL UPDATE' -Lines @(
        ('[+] SYS CTRL v{0} downloaded and verified.' -f $package.Version),
        'Installing the update. The previous version is kept for recovery.',
        'SYS CTRL will restart automatically when installation finishes.'
    )
    try {
        $script:RelaunchRequested = Install-SysCtrlUpdate -Package $package
    } catch {
        $script:UpdateStatus = [pscustomobject]@{ State = 'InstallFailed'; Text = 'Update not installed / retry on the next launch'; Color = [ConsoleColor]::Yellow }
        Show-ModulePanel -Title 'SYS CTRL UPDATE / FAILED' -Lines @($_.Exception.Message, 'The previous files are kept in .sysctrl-backup.', 'Reopen SYS CTRL to retry the update.')
        Pause-SysCtrl
    }
}

function Get-TerminalRgb {
    param([int]$Slot)
    return $script:Theme[([ConsoleColor]$Slot).ToString()]
}

function Get-ConsoleInk {
    param([int]$Slot)
    return [ConsoleColor]$Slot
}

function Get-TerminalStyle {
    param($Color = 7, $Background = 0)

    if ($Color -is [string]) { $Color = [int][ConsoleColor]$Color }
    if ($Background -is [string]) { $Background = [int][ConsoleColor]$Background }
    $key = '{0}/{1}' -f $Color, $Background
    if ($script:StyleCache.ContainsKey($key)) { return $script:StyleCache[$key] }
    $ink = Get-TerminalRgb -Slot $Color
    $paper = Get-TerminalRgb -Slot $Background
    $escape = [char]27
    $style = '{0}[38;2;{1};{2};{3}m{0}[48;2;{4};{5};{6}m' -f $escape, $ink[0], $ink[1], $ink[2], $paper[0], $paper[1], $paper[2]
    $script:StyleCache[$key] = $style
    return $style
}

function Write-TerminalText {
    param([string]$Text = '', $Color = 7, $Background = 0, [switch]$NoNewline)

    if ($Color -is [string]) { $Color = [int][ConsoleColor]$Color }
    if ($Background -is [string]) { $Background = [int][ConsoleColor]$Background }
    if ($script:UseAnsi) {
        $output = (Get-TerminalStyle -Color $Color -Background $Background) + $Text
        if (-not $NoNewline) { $output += [Environment]::NewLine }
        [Console]::Write($output)
    } else {
        Write-Host $Text -ForegroundColor (Get-ConsoleInk $Color) -BackgroundColor (Get-ConsoleInk $Background) -NoNewline:$NoNewline
    }
}

function Initialize-TerminalTheme {
    try {
        if (-not ('SysCtrl.TerminalMode' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace SysCtrl {
    public static class TerminalMode {
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int handle);
        [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr handle, out uint mode);
        [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr handle, uint mode);
        public static bool Enable(out uint original) {
            IntPtr handle = GetStdHandle(-11);
            if (!GetConsoleMode(handle, out original)) return false;
            return SetConsoleMode(handle, original | 4);
        }
        public static void Restore(uint mode) { SetConsoleMode(GetStdHandle(-11), mode); }
    }
}
'@ -ErrorAction Stop
        }
        [uint32]$original = 0
        $script:UseAnsi = [SysCtrl.TerminalMode]::Enable([ref]$original)
        if ($script:UseAnsi) { $script:OriginalConsoleMode = $original }
        $Host.UI.RawUI.BackgroundColor = 'Black'
        $Host.UI.RawUI.ForegroundColor = 'Gray'
        $Host.UI.RawUI.WindowTitle = "$script:AppName - $script:Author"
        [Console]::CursorVisible = $false
        if ($script:UseAnsi) {
            [Console]::Write((Get-TerminalStyle) + [char]27 + '[2J' + [char]27 + '[H')
        } else {
            Clear-Host
        }
    } catch { }
}


function Get-ConsoleWidth {
    try {
        $consoleWidth = [int]$Host.UI.RawUI.WindowSize.Width
    } catch {
        $consoleWidth = 84
    }
    if ($consoleWidth -lt 1) { $consoleWidth = 84 }
    return $consoleWidth
}

function Get-RetroLayout {
    $consoleWidth = Get-ConsoleWidth
    $innerWidth = [int][math]::Max(1, [math]::Min(116, $consoleWidth - 4))
    return [pscustomobject]@{
        InnerWidth = $innerWidth
        Indent = [int][math]::Max(0, [math]::Floor(($consoleWidth - $innerWidth - 2) / 2))
    }
}

function Get-ConsoleHeight {
    try {
        $height = [int]$Host.UI.RawUI.WindowSize.Height
        if ($height -ge 1) { return $height }
    } catch { }
    return 30
}

function Split-RetroText {
    param([string]$Text = '', [int]$Width)

    $Width = [math]::Max(1, $Width)
    foreach ($paragraph in ($Text -split '\r?\n')) {
        $remaining = $paragraph
        while ($remaining.Length -gt $Width) {
            $breakAt = $remaining.LastIndexOf(' ', $Width - 1, $Width)
            if ($breakAt -le 0) { $breakAt = $Width }
            $remaining.Substring(0, $breakAt).TrimEnd()
            $remaining = $remaining.Substring($breakAt).TrimStart()
        }
        $remaining
    }
}

function New-TerminalCanvas {
    $width = [int][math]::Max(1, (Get-ConsoleWidth) - 1)
    $height = [int](Get-ConsoleHeight)
    return [pscustomobject]@{
        Width = $width; Height = $height
        Cells = [char[,]]::new($height, $width)
        Ink = [byte[,]]::new($height, $width)
        Paper = [byte[,]]::new($height, $width)
        Painted = [bool[,]]::new($height, $width)
        LastCells = [char[,]]::new($height, $width)
        LastInk = [byte[,]]::new($height, $width)
        LastPaper = [byte[,]]::new($height, $width)
    }
}

function Set-CanvasText {
    param($Canvas, [int]$X, [int]$Y, [string]$Text,
        $Color = 7, $Background = 0)

    if ($Color -is [string]) { $Color = [int][ConsoleColor]$Color }
    if ($Background -is [string]) { $Background = [int][ConsoleColor]$Background }
    if ($Y -lt 0 -or $Y -ge $Canvas.Height) { return }
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $column = $X + $i
        if ($column -lt 0 -or $column -ge $Canvas.Width) { continue }
        $Canvas.Cells[$Y, $column] = $Text[$i]
        $Canvas.Ink[$Y, $column] = [byte]$Color
        $Canvas.Paper[$Y, $column] = [byte]$Background
    }
}

function Set-CanvasRule {
    param($Canvas, [int]$X, [int]$Y, [int]$Width, [string]$Label = '')

    $text = if ($Label) { ' ' + $Label + ' ' } else { '' }
    Set-CanvasText -Canvas $Canvas -X $X -Y $Y -Text $text.PadRight([math]::Max($text.Length, $Width), '-') -Color DarkCyan
}

function Write-CanvasRegion {
    param($Canvas, [int]$X = 0, [int]$Y = 0, [int]$Width = 0, [int]$Height = 0)

    if ($Width -le 0) { $Width = $Canvas.Width }
    if ($Height -le 0) { $Height = $Canvas.Height }
    $left = [math]::Max(0, $X)
    $right = [math]::Min($Canvas.Width, $X + $Width)
    $bottom = [math]::Min($Canvas.Height, $Y + $Height)
    $buffer = New-Object Text.StringBuilder
    $lastInk = -1
    $lastPaper = -1
    for ($row = [math]::Max(0, $Y); $row -lt $bottom; $row++) {
        $firstChanged = $right
        $lastChanged = -1
        for ($column = $left; $column -lt $right; $column++) {
            if (-not $Canvas.Painted[$row, $column] -or
                $Canvas.Cells[$row, $column] -ne $Canvas.LastCells[$row, $column] -or
                $Canvas.Ink[$row, $column] -ne $Canvas.LastInk[$row, $column] -or
                $Canvas.Paper[$row, $column] -ne $Canvas.LastPaper[$row, $column]) {
                $firstChanged = [math]::Min($firstChanged, $column)
                $lastChanged = $column
            }
        }
        if ($lastChanged -lt $firstChanged) { continue }
        if ($script:UseAnsi) {
            [void]$buffer.Append(('{0}[{1};{2}H' -f [char]27, ($row + 1), ($firstChanged + 1)))
        } else {
            [Console]::SetCursorPosition($firstChanged, ([Console]::WindowTop + $row))
        }
        $fallback = New-Object Text.StringBuilder
        for ($column = $firstChanged; $column -le $lastChanged; $column++) {
            $ink = [int]$Canvas.Ink[$row, $column]
            $paper = [int]$Canvas.Paper[$row, $column]
            if ($ink -ne $lastInk -or $paper -ne $lastPaper) {
                if ($script:UseAnsi) {
                    [void]$buffer.Append((Get-TerminalStyle -Color $ink -Background $paper))
                } elseif ($fallback.Length -gt 0) {
                    Write-TerminalText -Text $fallback.ToString() -Color $lastInk -Background $lastPaper -NoNewline
                    [void]$fallback.Clear()
                }
                $lastInk = $ink
                $lastPaper = $paper
            }
            $character = $Canvas.Cells[$row, $column]
            $Canvas.Painted[$row, $column] = $true
            $Canvas.LastCells[$row, $column] = $character
            $Canvas.LastInk[$row, $column] = $ink
            $Canvas.LastPaper[$row, $column] = $paper
            if ([int]$character -eq 0) { $character = [char]' ' }
            if ($script:UseAnsi) { [void]$buffer.Append($character) } else { [void]$fallback.Append($character) }
        }
        if (-not $script:UseAnsi -and $fallback.Length -gt 0) {
            Write-TerminalText -Text $fallback.ToString() -Color $lastInk -Background $lastPaper -NoNewline
        }
        if ($script:UseAnsi -and $X -eq 0 -and $lastChanged -eq ($Canvas.Width - 1)) {
            [void]$buffer.Append(([string][char]27 + '[K'))
        }
    }
    if ($script:UseAnsi) {
        if ($buffer.Length -eq 0) { return }
        [void]$buffer.Append((Get-TerminalStyle))
        if ($null -ne $script:CurrentScene) {
            [void]$buffer.Append(('{0}[{1};{2}H' -f [char]27, ($script:CurrentScene.PromptY + 1), ($script:CurrentScene.Left + 1)))
        }
        [Console]::Write($buffer.ToString())
    } elseif ($null -ne $script:CurrentScene) {
        [Console]::SetCursorPosition($script:CurrentScene.Left, ([Console]::WindowTop + $script:CurrentScene.PromptY))
    }
}

function Get-WordmarkArt {
    param([ValidateSet('Wide', 'Compact', 'Tiny')][string]$Format = 'Wide')

    # Single-quoted strings preserve every dollar sign and backslash in the artwork.
    $sys = @(
        ' $$$$$$\ $$\     $$\  $$$$$$\',
        '$$  __$$\\$$\   $$  |$$  __$$\',
        '$$ /  \__|\$$\ $$  / $$ /  \__|',
        '\$$$$$$\   \$$$$  /  \$$$$$$\',
        ' \____$$\   \$$  /    \____$$\',
        '$$\   $$ |   $$ |    $$\   $$ |',
        '\$$$$$$  |   $$ |    \$$$$$$  |',
        ' \______/    \__|     \______/'
    )
    $ctrl = @(
        ' $$$$$$\ $$$$$$$$\ $$$$$$$\  $$\',
        '$$  __$$\\__$$  __|$$  __$$\ $$ |',
        '$$ /  \__|  $$ |   $$ |  $$ |$$ |',
        '$$ |        $$ |   $$$$$$$  |$$ |',
        '$$ |        $$ |   $$  __$$< $$ |',
        '$$ |  $$\   $$ |   $$ |  $$ |$$ |',
        '\$$$$$$  |  $$ |   $$ |  $$ |$$$$$$$$\',
        ' \______/   \__|   \__|  \__|\________|'
    )
    $rows = New-Object 'System.Collections.Generic.List[string]'
    if ($Format -eq 'Tiny') {
        $rows.Add(('SYS CTRL v{0}' -f $script:AppVersion))
    } elseif ($Format -eq 'Compact') {
        $glyphs = @{
            S = @('$$$', '$  ', '$$$', '  $', '$$$')
            Y = @('$ $', '$ $', ' $ ', ' $ ', ' $ ')
            C = @('$$$', '$  ', '$  ', '$  ', '$$$')
            T = @('$$$', ' $ ', ' $ ', ' $ ', ' $ ')
            R = @('$$ ', '$ $', '$$ ', '$ $', '$ $')
            L = @('$  ', '$  ', '$  ', '$  ', '$$$')
        }
        for ($row = 0; $row -lt 5; $row++) {
            $words = foreach ($word in @('SYS', 'CTRL')) {
                ($word.ToCharArray() | ForEach-Object { $glyphs[[string]$_][$row] }) -join ' '
            }
            $rows.Add(($words -join '   '))
        }
    } else {
        $sysWidth = ($sys | Measure-Object -Property Length -Maximum).Maximum
        for ($row = 0; $row -lt $sys.Count; $row++) {
            $rows.Add($sys[$row].PadRight($sysWidth) + '    ' + $ctrl[$row])
        }
    }
    $width = ($rows | Measure-Object -Property Length -Maximum).Maximum
    foreach ($line in $rows) {
        [pscustomobject]@{ Text = $line.PadRight($width) }
    }
}

function Add-SceneWordmark {
    param($Scene, [string]$Format, [int]$X, [int]$Y)

    $art = @(Get-WordmarkArt -Format $Format)
    for ($row = 0; $row -lt $art.Count; $row++) {
        Set-CanvasText -Canvas $Scene.Canvas -X $X -Y ($Y + $row) -Text $art[$row].Text -Color Cyan
    }
}

function Get-ReleaseLabel {
    $state = if ($null -ne $script:UpdateStatus) { $script:UpdateStatus.State } else { 'Pending' }
    if ($script:UpdateNotice -and $state -in @('Pending', 'Current', 'LocalAhead')) { return $script:UpdateNotice }
    if ($null -eq $script:UpdateStatus) { return 'GitHub: automatic update check pending' }
    if ($state -eq 'Ready') { return ($script:UpdateStatus.Text + ' / installing at the main menu') }
    return $script:UpdateStatus.Text
}

function Set-SceneReleaseLine {
    param($Scene)
    if ($Scene.StatusY -lt 0) { return }
    $text = Get-ReleaseLabel
    if ($script:UpdateNotice -and $text -eq $script:UpdateNotice -and $text.Length -gt $Scene.ContentWidth) {
        $text = '[+] SYS CTRL v{0} update installed.' -f $script:AppVersion
    }
    $text = $text.Substring(0, [math]::Min($text.Length, $Scene.ContentWidth))
    $ink = if ($script:UpdateNotice -and (Get-ReleaseLabel) -eq $script:UpdateNotice) { [ConsoleColor]::Green }
        elseif ($null -ne $script:UpdateStatus) { $script:UpdateStatus.Color } else { [ConsoleColor]::DarkGray }
    Set-CanvasText -Canvas $Scene.Canvas -X $Scene.Left -Y $Scene.StatusY -Text $text.PadRight($Scene.ContentWidth) -Color $ink
}

function New-TerminalScene {
    param([string]$Kind = 'Menu')

    $canvas = New-TerminalCanvas
    $layout = Get-RetroLayout
    return [pscustomobject]@{
        Canvas = $canvas; Kind = $Kind; Left = ($layout.Indent + 1); ContentWidth = $layout.InnerWidth
        PromptY = ($canvas.Height - 3); HintY = ($canvas.Height - 2); StatusY = -1
        SizeKey = (Get-ConsoleSizeKey); MenuRows = @(); Selected = ''
        LastRelease = ''; WorkLabel = ''; WorkProgress = -1.0; LastWorkFrame = -1
        Small = ($canvas.Width -lt 31 -or $canvas.Height -lt 18)
    }
}

function Update-TerminalAnimation {
    Complete-GitHubUpdateCheck
    $scene = $script:CurrentScene
    if ($null -eq $scene -or $scene.SizeKey -ne (Get-ConsoleSizeKey)) { return }
    $release = Get-ReleaseLabel
    if ($scene.StatusY -ge 0 -and $release -ne $scene.LastRelease) {
        Set-SceneReleaseLine -Scene $scene
        Write-CanvasRegion -Canvas $scene.Canvas -X $scene.Left -Y $scene.StatusY -Width $scene.ContentWidth -Height 1
        $scene.LastRelease = $release
    }
    if ($scene.WorkLabel) {
        $frame = [int][math]::Floor($script:AnimationClock.Elapsed.TotalMilliseconds / 75)
        if ($frame -ne $scene.LastWorkFrame) {
            $spinner = @('|', '/', '-', '\')[[int][math]::Floor($frame / 2) % 4]
            $label = $scene.WorkLabel
            $barWidth = [int][math]::Min(24, [math]::Max(4, $scene.ContentWidth - $label.Length - 16))
            if ($scene.WorkProgress -ge 0) {
                $bar = Get-TerminalBar -Width $barWidth -Progress $scene.WorkProgress
                $suffix = ' {0,3}%' -f [int]($scene.WorkProgress * 100)
            } else {
                $bar = Get-ActivityBar -Width $barWidth
                $suffix = ''
            }
            Write-RetroInline -Text ('[{0}] {1}  [{2}]{3}' -f $spinner, $label, $bar, $suffix) -Color Green
            $scene.LastWorkFrame = $frame
        }
    }
}

function Update-WorkAnimation {
    if ($null -eq $script:CurrentScene) { return }
    $now = [DateTime]::UtcNow
    if ($now -ge $script:NextWorkFrame) {
        Update-TerminalAnimation
        $script:NextWorkFrame = $now.AddMilliseconds(40)
    }
}

function Invoke-AnimationFrames {
    param([int]$DurationMs, [scriptblock]$Render)

    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $frameStart = $timer.Elapsed.TotalMilliseconds
        $progress = [math]::Min(1.0, $frameStart / [math]::Max(1, $DurationMs))
        & $Render $progress
        if ($progress -ge 1) { break }
        $wait = [int][math]::Max(1, 30 - ($timer.Elapsed.TotalMilliseconds - $frameStart))
        Start-Sleep -Milliseconds $wait
    } while ($true)
}

function Show-TerminalPrint {
    param($Scene, [int]$Top = 0, [int]$Bottom = -1, [int]$DurationMs = 180)

    $canvas = $Scene.Canvas
    if ($Bottom -lt 0) { $Bottom = $canvas.Height - 1 }
    $Top = [int][math]::Max(0, $Top)
    $Bottom = [int][math]::Min($canvas.Height - 1, $Bottom)
    if ($Bottom -lt $Top) { Write-CanvasRegion -Canvas $canvas; return }
    $savedCells = $canvas.Cells.Clone()
    $savedInk = $canvas.Ink.Clone()
    for ($row = $Top; $row -le $Bottom; $row++) {
        Set-CanvasText -Canvas $canvas -X 0 -Y $row -Text (' ' * $canvas.Width) -Color Black
    }
    Write-CanvasRegion -Canvas $canvas
    $state = @{ NextRow = $Top }
    $rowCount = $Bottom - $Top + 1
    Invoke-AnimationFrames -DurationMs $DurationMs -Render {
        param($progress)
        if ($Scene.SizeKey -ne (Get-ConsoleSizeKey)) { return }
        $endRow = $Top + [int][math]::Floor($progress * $rowCount) - 1
        $startRow = $state.NextRow
        while ($state.NextRow -le $endRow) {
            $row = $state.NextRow
            for ($column = 0; $column -lt $canvas.Width; $column++) {
                $canvas.Cells[$row, $column] = $savedCells[$row, $column]
                $canvas.Ink[$row, $column] = $savedInk[$row, $column]
            }
            $state.NextRow++
        }
        if ($state.NextRow -gt $startRow) {
            Write-CanvasRegion -Canvas $canvas -Y $startRow -Height ($state.NextRow - $startRow)
        }
    }
}

function Get-TerminalBar {
    param([int]$Width, [double]$Progress)

    $Width = [math]::Max(1, $Width)
    $progress = [math]::Max(0.0, [math]::Min(1.0, $Progress))
    $filled = [int][math]::Floor($Width * $progress)
    if ($filled -ge $Width) { return ('=' * $Width) }
    return (('=' * $filled) + '>' + ('.' * ($Width - $filled - 1)))
}

function Write-RetroInline {
    param([string]$Text, [ConsoleColor]$Color = [ConsoleColor]::Cyan)

    $layout = Get-RetroLayout
    $width = $layout.InnerWidth
    if ($Text.Length -gt $width) { $Text = $Text.Substring(0, $width) }
    if ($null -ne $script:CurrentScene -and $script:CurrentScene.SizeKey -eq (Get-ConsoleSizeKey)) {
        $scene = $script:CurrentScene
        Set-CanvasText -Canvas $scene.Canvas -X $scene.Left -Y $scene.PromptY -Text $Text.PadRight($width) -Color $Color
        Write-CanvasRegion -Canvas $scene.Canvas -X $scene.Left -Y $scene.PromptY -Width $width -Height 1
    } else {
        $padding = if ($null -eq $script:CurrentScene) { 2 } else { $layout.Indent + 1 }
        Write-TerminalText -Text ([char]13 + (' ' * $padding) + $Text.PadRight($width)) -Color $Color -NoNewline
    }
}

function Write-RetroBorder {
    param([ValidateSet('Top', 'Bottom')][string]$Position = 'Top')
    $layout = Get-RetroLayout
    Write-TerminalText -Text ('  ' + ('-' * $layout.InnerWidth)) -Color DarkCyan
}

function Write-RetroFrameLine {
    param([string]$Text = '', [ConsoleColor]$Color = [ConsoleColor]::Gray, [switch]$Center)

    $layout = Get-RetroLayout
    foreach ($part in @(Split-RetroText -Text $Text -Width $layout.InnerWidth)) {
        if ($Center) { $part = (' ' * [int][math]::Max(0, [math]::Floor(($layout.InnerWidth - $part.Length) / 2))) + $part }
        Write-TerminalText -Text ('  ' + $part) -Color $Color
    }
}

function Get-ActivityBar {
    param([int]$Width = 22)

    $Width = [math]::Max(4, $Width)
    $position = [int][math]::Floor($script:AnimationClock.Elapsed.TotalMilliseconds / 75) % ($Width + 4)
    $bar = [char[]]('.' * $Width)
    for ($index = 0; $index -lt $Width; $index++) {
        if ($index -eq $position) { $bar[$index] = '>' }
        elseif ($index -lt $position -and $index -ge ($position - 3)) { $bar[$index] = '=' }
    }
    return (-join $bar)
}

function Write-RetroMeter {
    param([string]$Label, [int]$Current, [int]$Total)

    $progress = [math]::Min(1.0, [math]::Max(0.0, $Current / [math]::Max(1, $Total)))
    if ($null -ne $script:CurrentScene) {
        $script:CurrentScene.WorkLabel = $Label
        $script:CurrentScene.WorkProgress = $progress
        $script:CurrentScene.LastWorkFrame = -1
        Update-TerminalAnimation
    } else {
        $width = [int][math]::Max(4, [math]::Min(26, (Get-RetroLayout).InnerWidth - $Label.Length - 12))
        Write-RetroInline -Text ('{0}  [{1}] {2,3}%' -f $Label, (Get-TerminalBar -Width $width -Progress $progress), [int]($progress * 100)) -Color Cyan
        if ($Current -ge $Total) { Write-TerminalText }
    }
}

function Set-MenuEntry {
    param($Scene, $Entry, [bool]$Selected = $false)

    $canvas = $Scene.Canvas
    Set-CanvasText -Canvas $canvas -X $Entry.X -Y $Entry.Y -Text (' ' * $Entry.Width)
    $branch = if ($Selected) { ' >>' } elseif ($Entry.Last) { ' \-' } else { ' |-' }
    Set-CanvasText -Canvas $canvas -X $Entry.X -Y $Entry.Y -Text $branch -Color $(if ($Selected) { $Entry.Accent } else { 'DarkGray' })
    Set-CanvasText -Canvas $canvas -X ($Entry.X + 4) -Y $Entry.Y -Text ('[{0}]' -f $Entry.Key) -Color $Entry.Accent
    $nameColor = if ($Selected) { $Entry.Accent } elseif ($Entry.Key -eq '0') { 'Gray' } else { 'White' }
    Set-CanvasText -Canvas $canvas -X ($Entry.X + 8) -Y $Entry.Y -Text $Entry.Name -Color $nameColor
    if ($Entry.DetailY -gt 0) {
        $description = $Entry.Description.Substring(0, [math]::Min($Entry.Description.Length, [math]::Max(1, $Entry.Width - 8)))
        Set-CanvasText -Canvas $canvas -X ($Entry.X + 8) -Y $Entry.DetailY -Text $description -Color DarkGray
    }
}

function New-MultitoolMenu {
    param([string]$Selection = '')

    $scene = New-TerminalScene -Kind Menu
    $canvas = $scene.Canvas
    $left = $scene.Left
    $width = $scene.ContentWidth
    $height = $canvas.Height
    if ($scene.Small) {
        Set-CanvasText -Canvas $canvas -X $left -Y 1 -Text 'SYS CTRL' -Color Blue
        Set-CanvasText -Canvas $canvas -X $left -Y 3 -Text 'Enlarge the terminal to see the tools.' -Color Gray
        Set-CanvasText -Canvas $canvas -X $left -Y 5 -Text '[0] Exit / number + Enter' -Color Cyan
        return $scene
    }

    $columns = $width -ge 66
    $wideArt = @(Get-WordmarkArt -Format Wide)
    $format = if ($columns -and $width -ge $wideArt[0].Text.Length -and $height -ge 25) { 'Wide' }
        elseif ($width -ge 29 -and (($columns -and $height -ge 22) -or (-not $columns -and $height -ge 24))) { 'Compact' }
        else { 'Tiny' }
    $art = @(Get-WordmarkArt -Format $format)
    $top = if ($columns -and $height -ge 36) { 2 } elseif ($columns -and $height -ge 29) { 1 } else { 0 }
    $artX = $left + [int][math]::Max(0, [math]::Floor(($width - $art[0].Text.Length) / 2))
    Add-SceneWordmark -Scene $scene -Format $format -X $artX -Y $top
    $metaY = if ($height -ge 22) { $top + $art.Count + 1 } else { -1 }
    if ($metaY -ge 0) {
        $meta = if ($width -ge 62) { 'v{0}   /   WINDOWS MULTITOOL   /   {1}' -f $script:AppVersion, $script:Author }
            elseif ($width -ge 39) { 'v{0} / {1}' -f $script:AppVersion, $script:Author }
            else { 'v{0} / WINDOWS MULTITOOL' -f $script:AppVersion }
        Set-CanvasText -Canvas $canvas -X ($left + [int][math]::Max(0, [math]::Floor(($width - $meta.Length) / 2))) -Y $metaY -Text $meta -Color DarkGray
    }
    $groupY = if ($metaY -ge 0) { $metaY + 2 } else { $top + $art.Count + 1 }
    $tools = @(
        @('1', 'TEMP SWEEP', 'User + Windows temp files', 'Cyan'),
        @('2', 'SPACE HUNTER', 'Choose a drive. Find what fills it.', 'Cyan'),
        @('3', 'WINDOWS REPAIR', 'DISM RestoreHealth, then SFC', 'Cyan'),
        @('4', 'APP UPDATE RUN', 'List upgrades, then Y / N', 'Cyan'),
        @('5', 'SHUT DOWN', 'Windows slide to shut down', 'Yellow'),
        @('6', 'RESTART', '5-second countdown / Esc cancels', 'Yellow'),
        @('7', 'BIOS / UEFI', 'Restart into firmware settings', 'Yellow'),
        @('0', 'EXIT', 'Close this terminal session', 'Magenta')
    )
    $details = if ($columns) { $height -ge 32 } else { $height -ge 43 }
    $stride = if ($details) { 3 } elseif ($columns -or $height -ge 34) { 2 } else { 1 }
    $entries = New-Object 'System.Collections.Generic.List[object]'
    $columnWidth = if ($columns) { [int][math]::Floor(($width - 6) / 2) } else { $width }
    $right = $left + $columnWidth + 6
    Set-CanvasRule -Canvas $canvas -X $left -Y $groupY -Width $columnWidth -Label 'MAINTENANCE'
    $startY = $groupY + $(if ($columns -or $stride -gt 1) { 2 } else { 1 })
    for ($index = 0; $index -lt 4; $index++) {
        $entry = [pscustomobject]@{
            Key = $tools[$index][0]; Name = $tools[$index][1]; Description = $tools[$index][2]; Accent = $tools[$index][3]
            X = $left; Y = ($startY + $index * $stride); Width = $columnWidth
            DetailY = $(if ($details) { $startY + $index * $stride + 1 } else { 0 }); Last = ($index -eq 3)
        }
        $entries.Add($entry)
    }
    $powerGroupY = if ($columns) { $groupY } else { $startY + 3 * $stride + $(if ($details) { 3 } else { 2 }) }
    $powerX = if ($columns) { $right } else { $left }
    Set-CanvasRule -Canvas $canvas -X $powerX -Y $powerGroupY -Width $columnWidth -Label 'POWER'
    $powerStart = if ($columns) { $startY } else { $powerGroupY + $(if ($stride -gt 1) { 2 } else { 1 }) }
    for ($index = 4; $index -lt 7; $index++) {
        $entry = [pscustomobject]@{
            Key = $tools[$index][0]; Name = $tools[$index][1]; Description = $tools[$index][2]; Accent = $tools[$index][3]
            X = $powerX; Y = ($powerStart + ($index - 4) * $stride); Width = $columnWidth
            DetailY = $(if ($details) { $powerStart + ($index - 4) * $stride + 1 } else { 0 }); Last = ($index -eq 6)
        }
        $entries.Add($entry)
    }
    $exitY = if ($columns) { $startY + 3 * $stride } else { $powerStart + 2 * $stride + $(if ($details) { 3 } else { 2 }) }
    $entries.Add([pscustomobject]@{
        Key = '0'; Name = 'EXIT'; Description = 'Close SYS CTRL'; Accent = 'Magenta'
        X = $powerX; Y = $exitY; Width = $columnWidth; DetailY = 0; Last = $true
    })
    $scene.MenuRows = $entries.ToArray()
    foreach ($entry in $scene.MenuRows) { Set-MenuEntry -Scene $scene -Entry $entry -Selected ($Selection -eq $entry.Key) }
    $bodyEnd = ($scene.MenuRows | Measure-Object -Property Y -Maximum).Maximum + $(if ($details) { 1 } else { 0 })
    $scene.PromptY = [int][math]::Min($height - 3, $bodyEnd + $(if ($columns) { 3 } else { 2 }))
    $scene.HintY = $scene.PromptY + 1
    $scene.StatusY = if (($scene.PromptY + 2) -lt $height) { $scene.PromptY + 2 } else { -1 }
    $hint = if ($width -ge 56) { 'Number + Enter to run  /  Backspace to change selection' } else { 'Number + Enter  /  Backspace to edit' }
    Set-CanvasText -Canvas $canvas -X $left -Y $scene.HintY -Text $hint -Color DarkGray
    Set-SceneReleaseLine -Scene $scene
    $scene.Selected = $Selection
    return $scene
}

function Show-MainMenu {
    param([string]$Selection = '')

    $script:LastPanel = $null
    $scene = New-MultitoolMenu -Selection $Selection
    $script:CurrentScene = $scene
    Write-CanvasRegion -Canvas $scene.Canvas
    Write-MainMenuPrompt -Selection $Selection
}

function Write-MainMenuPrompt {
    param([string]$Selection = '')

    $scene = $script:CurrentScene
    if ($null -eq $scene) { return }
    if ($scene.Selected -ne $Selection) {
        foreach ($entry in $scene.MenuRows) {
            if ($entry.Key -eq $Selection -or $entry.Key -eq $scene.Selected) {
                Set-MenuEntry -Scene $scene -Entry $entry -Selected ($entry.Key -eq $Selection)
                Write-CanvasRegion -Canvas $scene.Canvas -X $entry.X -Y $entry.Y -Width $entry.Width -Height 1
            }
        }
        $scene.Selected = $Selection
    }
    $cursor = if ([int][math]::Floor($script:AnimationClock.Elapsed.TotalMilliseconds / 550) % 2) { ' ' } else { '_' }
    Set-CanvasText -Canvas $scene.Canvas -X $scene.Left -Y $scene.PromptY -Text (' ' * $scene.ContentWidth)
    $prefix = '  SYS CTRL > '
    Set-CanvasText -Canvas $scene.Canvas -X $scene.Left -Y $scene.PromptY -Text $prefix -Color Cyan
    Set-CanvasText -Canvas $scene.Canvas -X ($scene.Left + $prefix.Length) -Y $scene.PromptY -Text ($Selection + $cursor) -Color White
    if ($Selection -and $scene.ContentWidth -ge 46) {
        $entry = $scene.MenuRows | Where-Object { $_.Key -eq $Selection } | Select-Object -First 1
        Set-CanvasText -Canvas $scene.Canvas -X ($scene.Left + 22) -Y $scene.PromptY -Text ('Enter: ' + $entry.Name) -Color DarkGray
    }
    Write-CanvasRegion -Canvas $scene.Canvas -X $scene.Left -Y $scene.PromptY -Width $scene.ContentWidth -Height 1
    Update-TerminalAnimation
}

function Get-ConsoleSizeKey {
    return ('{0}x{1}' -f (Get-ConsoleWidth), (Get-ConsoleHeight))
}

function Show-ModulePanel {
    param([string]$Title, [string[]]$Lines = @(), [int]$Page = 0, [switch]$PreserveOutput, [switch]$Stream)

    if ($PreserveOutput -or $Stream) {
        $script:CurrentScene = $null
        $script:LastPanel = [pscustomobject]@{ Title = $Title; Lines = $Lines; Page = 0; Stream = $true }
        if ($Stream) {
            if ($script:UseAnsi) { [Console]::Write((Get-TerminalStyle) + [char]27 + '[2J' + [char]27 + '[H') }
            else { Clear-Host }
        }
        Write-TerminalText
        Write-RetroFrameLine -Text ('SYS CTRL v{0}  /  {1}' -f $script:AppVersion, ($Title -replace '\s*//?\s*', ' / ')) -Color Blue
        Write-RetroBorder
        Write-TerminalText
        foreach ($line in $Lines) { Write-RetroFrameLine -Text $line -Color Gray }
        Write-TerminalText
        return
    }
    $scene = New-TerminalScene -Kind Report
    $canvas = $scene.Canvas
    $left = $scene.Left
    $width = $scene.ContentWidth
    $label = 'SYS CTRL v' + $script:AppVersion
    Set-CanvasText -Canvas $canvas -X $left -Y 1 -Text $label -Color Blue
    $titles = @(Split-RetroText -Text ($Title -replace '\s*//?\s*', ' / ') -Width $width)
    $titleInk = if ($Title -match '\bFAILED\b') { 'Red' } elseif ($Title -match '^POWER CONTROL') { 'Yellow' } else { 'White' }
    for ($index = 0; $index -lt $titles.Count; $index++) {
        Set-CanvasText -Canvas $canvas -X $left -Y (3 + $index) -Text $titles[$index] -Color $titleInk
    }
    $bodyTop = 5 + $titles.Count
    Set-CanvasRule -Canvas $canvas -X $left -Y ($bodyTop - 1) -Width $width
    $displayLines = New-Object 'System.Collections.Generic.List[object]'
    foreach ($line in $Lines) {
        $parts = @(Split-RetroText -Text $line -Width ([math]::Max(1, $width - 2)))
        for ($index = 0; $index -lt $parts.Count; $index++) {
            $ink = if ($line -match '^\[\s*(LIMITED|SKIP)|^SKIPPED:|^LOCK RESOLVER:') { 'Yellow' }
                elseif ($line -match '^\[\s*(READY|TOTAL)|^Removed:|^No .* (available|clearing)') { 'Green' }
                elseif ($line -match '^\[[A-Z]:\]|^\s*\[\d+\]|^\d+\s*[\).:]') { 'Cyan' }
                elseif ($line -cmatch '^[A-Z][A-Z 0-9: /+._-]+$') { 'Blue' }
                elseif ($line -match '^Exit:|^Elapsed:|^Status:|^Scan time:') { 'DarkGray' }
                else { 'Gray' }
            $text = if ($index -eq 0) { $parts[$index] } else { '  ' + $parts[$index] }
            $displayLines.Add([pscustomobject]@{ Text = $text; Ink = $ink })
        }
    }
    $pageSize = [int][math]::Max(1, $canvas.Height - $bodyTop - 5)
    $pageCount = [int][math]::Max(1, [math]::Ceiling($displayLines.Count / $pageSize))
    $Page = [int][math]::Max(0, [math]::Min($pageCount - 1, $Page))
    $pageLines = @($displayLines | Select-Object -Skip ($Page * $pageSize) -First $pageSize)
    for ($index = 0; $index -lt $pageLines.Count; $index++) {
        Set-CanvasText -Canvas $canvas -X $left -Y ($bodyTop + $index) -Text $pageLines[$index].Text -Color $pageLines[$index].Ink
    }
    $scene.PromptY = [int][math]::Min($canvas.Height - 3, $bodyTop + $pageLines.Count + 2)
    $scene.HintY = $scene.PromptY + 1
    if ($pageCount -gt 1) {
        $paging = 'Page {0}/{1}  /  Left + Right: browse' -f ($Page + 1), $pageCount
        Set-CanvasText -Canvas $canvas -X $left -Y ($scene.PromptY - 1) -Text $paging -Color Blue
    }
    if ($Title -match '\bSCANNING\b') {
        $scene.WorkLabel = 'SCANNING'
        $scene.WorkProgress = -1.0
    }
    $script:LastPanel = [pscustomobject]@{ Title = $Title; Lines = $Lines; Page = $Page; Stream = $false }
    $script:CurrentScene = $scene
    Write-CanvasRegion -Canvas $canvas
}

function Show-BootSequence {
    Start-GitHubUpdateCheck
    $scene = New-MultitoolMenu
    $script:CurrentScene = $scene
    Show-TerminalPrint -Scene $scene -Top 0 -Bottom $scene.PromptY -DurationMs 650
    Update-TerminalAnimation
}

function Show-PageTransition {
    param([string]$Text, [int]$DurationMs = 300)

    if ($null -ne $script:CurrentScene) { $script:CurrentScene.WorkLabel = '' }
    $available = (Get-RetroLayout).InnerWidth
    $barWidth = [int][math]::Min(14, [math]::Max(4, $available / 4))
    $labelWidth = [int][math]::Max(1, $available - $barWidth - 10)
    $label = $Text.Substring(0, [math]::Min($Text.Length, $labelWidth))
    Invoke-AnimationFrames -DurationMs $DurationMs -Render {
        param($progress)
        $letters = [int][math]::Min($label.Length, [math]::Ceiling($label.Length * [math]::Min(1.0, $progress * 2)))
        $typed = $label.Substring(0, $letters).PadRight($label.Length)
        $tag = if ($progress -ge 1) { '[+]' } else { '[>]' }
        Write-RetroInline -Text ('{0} {1} [{2}]' -f $tag, $typed, (Get-TerminalBar -Width $barWidth -Progress $progress)) -Color $(if ($progress -ge 1) { 'Green' } else { 'Cyan' })
        Update-TerminalAnimation
    }
    if ($null -eq $script:CurrentScene) { Write-TerminalText }
}

function Pause-SysCtrl {
    $lastSize = Get-ConsoleSizeKey
    if ($null -ne $script:CurrentScene) { $script:CurrentScene.WorkLabel = '' }
    $flow = $null -ne $script:LastPanel -and $script:LastPanel.Stream
    Write-RetroInline -Text '  [ Enter ] Main menu' -Color Cyan
    while ($true) {
        if ((Get-ConsoleSizeKey) -ne $lastSize) {
            if (-not $flow -and $null -ne $script:LastPanel) {
                Show-SavedPanel -Page $script:LastPanel.Page
                Write-RetroInline -Text '  [ Enter ] Main menu' -Color Cyan
            }
            $lastSize = Get-ConsoleSizeKey
        }
        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -in @('Enter', 'Escape')) { break }
            if (-not $flow -and $null -ne $script:LastPanel -and $key.Key -in @('LeftArrow', 'RightArrow', 'PageUp', 'PageDown')) {
                $change = if ($key.Key -in @('LeftArrow', 'PageUp')) { -1 } else { 1 }
                Show-PageTransition -Text 'REPORT PAGE' -DurationMs 180
                Show-SavedPanel -Page ($script:LastPanel.Page + $change) -Animate
                Write-RetroInline -Text '  [ Enter ] Main menu' -Color Cyan
            }
        }
        Update-TerminalAnimation
        Start-Sleep -Milliseconds 30
    }
    Show-PageTransition -Text 'MAIN MENU'
}

function Read-MainMenuChoice {
    $lastSize = Get-ConsoleSizeKey
    $selection = ''
    $nextPulse = [DateTime]::UtcNow

    while ($true) {
        $currentSize = Get-ConsoleSizeKey
        if ($currentSize -ne $lastSize) {
            Show-MainMenu -Selection $selection
            $lastSize = Get-ConsoleSizeKey
            continue
        }

        if (-not $selection -and $script:UpdateStatus.State -eq 'Ready') { return 'UPDATE' }

        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            $character = [string]$key.KeyChar

            if ($character -match '^[0-7]$') {
                if ($null -ne $script:CurrentScene -and $script:CurrentScene.Small -and $character -ne '0') { continue }
                $selection = $character
                Write-MainMenuPrompt -Selection $selection
                continue
            }

            if ($key.Key -eq 'Backspace' -and $selection) {
                $selection = ''
                Write-MainMenuPrompt -Selection $selection
                continue
            }

            if ($key.Key -eq 'Enter' -and $selection) {
                Write-Host ''
                return $selection
            }
        }

        if ([DateTime]::UtcNow -ge $nextPulse) {
            Write-MainMenuPrompt -Selection $selection
            $nextPulse = [DateTime]::UtcNow.AddMilliseconds(40)
        }

        Start-Sleep -Milliseconds 12
    }
}


function New-CleanupTarget {
    param(
        [string]$Name,
        [string[]]$Paths
    )

    $normalizedPaths = foreach ($path in $Paths) {
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        try {
            if (Test-Path -LiteralPath $path -PathType Container) {
                (Get-Item -LiteralPath $path -Force -ErrorAction Stop).FullName
            } else {
                $path
            }
        } catch {
            $path
        }
    }

    [pscustomobject]@{
        Name = $Name
        Paths = @($normalizedPaths | Select-Object -Unique)
    }
}

function Test-CleanupRoot {
    param([string]$Path)

    try {
        if (-not [IO.Path]::IsPathRooted($Path)) { return $false }
        $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
        if ($fullPath -eq [IO.Path]::GetPathRoot($fullPath).TrimEnd('\')) { return $false }
        $protectedPaths = @($env:windir, $env:USERPROFILE, $env:LOCALAPPDATA,
            $env:APPDATA, $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)},
            $script:SourceDirectory,
            (Join-Path $env:USERPROFILE 'Downloads'),
            [Environment]::GetFolderPath('DesktopDirectory'), [Environment]::GetFolderPath('MyDocuments'),
            [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyMusic'),
            [Environment]::GetFolderPath('MyVideos'))
        foreach ($protectedPath in $protectedPaths) {
            if ([string]::IsNullOrWhiteSpace($protectedPath)) { continue }
            $protectedPath = [IO.Path]::GetFullPath($protectedPath).TrimEnd('\')
            if ($protectedPath.Equals($fullPath, [StringComparison]::OrdinalIgnoreCase) -or
                $protectedPath.StartsWith($fullPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        }
        $directory = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
        while ($null -ne $directory) {
            if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
            $directory = $directory.Parent
        }
        return $true
    } catch { return $false }
}

function Test-CleanupPath {
    param([string]$Path, [string]$Root)

    try {
        if (-not (Test-CleanupRoot -Path $Root)) { return $false }
        $rootPath = [IO.Path]::GetFullPath($Root).TrimEnd('\')
        $fullPath = [IO.Path]::GetFullPath($Path)
        if (-not $fullPath.StartsWith($rootPath + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
        # Check every ancestor as a folder may have been replaced since the scan.
        $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
        while ($null -ne $item) {
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
            if ($item.PSIsContainer) { $item = $item.Parent } else { $item = $item.Directory }
        }
        return $true
    } catch { return $false }
}

function Get-SafeCleanupTargets {
    $localTemp = Join-Path $env:LOCALAPPDATA 'Temp'
    $werLocal = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER'
    $werMachine = Join-Path $env:ProgramData 'Microsoft\Windows\WER'
    $legacyWindowsTmp = Join-Path $env:windir 'Tmp'

    return @(
        (New-CleanupTarget -Name 'User temporary files' -Paths @($env:TEMP, $env:TMP, $localTemp)),
        (New-CleanupTarget -Name 'Windows temporary files' -Paths @(Join-Path $env:windir 'Temp')),
        (New-CleanupTarget -Name 'Windows legacy TMP files' -Paths @($legacyWindowsTmp)),
        (New-CleanupTarget -Name 'Windows error-report temporary files' -Paths @(
            (Join-Path $werLocal 'Temp'),
            (Join-Path $werMachine 'Temp')
        ))
    )
}

function Get-CleanupFiles {
    param($Target)

    $files = New-Object 'System.Collections.Generic.List[object]'
    $scanFailures = 0
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    foreach ($path in $Target.Paths) {
        try {
            if (-not (Test-CleanupRoot -Path $path)) { $scanFailures++; continue }
            if (-not (Test-Path -LiteralPath $path -PathType Container -ErrorAction Stop)) { continue }
            $root = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if (($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                $scanFailures++
                continue
            }

            $directories = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
            $directories.Push($root)
            while ($directories.Count -gt 0) {
                Update-WorkAnimation
                $directory = $directories.Pop()
                try {
                    $items = @(Get-ChildItem -LiteralPath $directory.FullName -Force -ErrorAction Stop)
                } catch {
                    $scanFailures++
                    continue
                }

                foreach ($item in $items) {
                    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    if ($item.PSIsContainer) {
                        $directories.Push($item)
                        continue
                    }

                    if ($seen.Add($item.FullName)) {
                        $files.Add([pscustomobject]@{ FullName = $item.FullName; Length = [long]$item.Length; Target = $Target.Name; Root = $root.FullName })
                    }
                }
            }
        } catch {
            $scanFailures++
        }
    }

    $skipped = if ($scanFailures -gt 0) { '{0} protected folder(s) skipped' -f $scanFailures } else { $null }
    return [pscustomobject]@{ Files = $files.ToArray(); Skipped = $skipped }
}

function Get-CleanupDirectories {
    param([string]$Path)

    $directories = New-Object 'System.Collections.Generic.List[System.IO.DirectoryInfo]'
    try {
        if (-not (Test-CleanupRoot -Path $Path)) { return @() }
        $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return @() }
    } catch {
        return @()
    }

    $pending = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $pending.Push($root)
    while ($pending.Count -gt 0) {
        Update-WorkAnimation
        $directory = $pending.Pop()
        try {
            $children = @(Get-ChildItem -LiteralPath $directory.FullName -Directory -Force -ErrorAction Stop)
        } catch {
            continue
        }

        foreach ($child in $children) {
            if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            $directories.Add($child)
            $pending.Push($child)
        }
    }

    return $directories.ToArray()
}

function Clear-EmptyCleanupDirectories {
    param([object[]]$Targets)

    $removed = 0
    foreach ($target in $Targets) {
        foreach ($path in $target.Paths) {
            if (-not (Test-Path -LiteralPath $path -PathType Container)) { continue }

            Get-CleanupDirectories -Path $path |
                Sort-Object { $_.FullName.Length } -Descending |
                ForEach-Object {
                    try {
                        if (Test-CleanupPath -Path $_.FullName -Root $path) {
                            # Nonrecursive removal never prompts to delete a populated folder.
                            [IO.Directory]::Delete($_.FullName, $false)
                            $removed++
                        }
                    } catch { }
                }
        }
    }
    return $removed
}

function Get-CleanupReport {
    param([switch]$ShowProgress)

    $targets = @(Get-SafeCleanupTargets)
    $report = New-Object 'System.Collections.Generic.List[object]'
    $index = 0
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($target in $targets) {
        $index++
        if ($ShowProgress) {
            Write-RetroMeter -Label 'SCANNING' -Current $index -Total $targets.Count
        }
        $result = Get-CleanupFiles -Target $target
        $uniqueFiles = @($result.Files | Where-Object { $seen.Add($_.FullName) })
        $bytes = [long](($uniqueFiles | Measure-Object -Property Length -Sum).Sum)
        $report.Add([pscustomobject]@{
            Name = $target.Name
            Files = $uniqueFiles
            Count = $uniqueFiles.Count
            Bytes = $bytes
            Skipped = $result.Skipped
        })
    }
    return $report.ToArray()
}

function Show-CleanupReport {
    param($Report)

    [long]$totalBytes = 0
    $totalFiles = 0
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($item in $Report) {
        $totalBytes += $item.Bytes
        $totalFiles += $item.Count
        if ($item.Skipped) {
            $lines.Add(('[ LIMITED ] {0} // {1}' -f $item.Name, $item.Skipped))
        }
        if ($item.Count -gt 0 -or -not $item.Skipped) {
            $lines.Add(('[ READY  ] {0} // {1} files // {2}' -f $item.Name, $item.Count, (Format-Bytes $item.Bytes)))
        }
    }
    $lines.Add(('[ TOTAL  ] {0} files // {1}' -f $totalFiles, (Format-Bytes $totalBytes)))
    Show-PageTransition -Text 'BUILDING TEMP MAP'
    Show-ModulePanel -Title 'TEMPORARY FILE MAP' -Lines ($lines.ToArray())
    return [pscustomobject]@{ Count = $totalFiles; Bytes = $totalBytes }
}

function Initialize-LockResolver {
    if ('SysCtrl.LockResolver' -as [type]) { return $true }
    $source = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace SysCtrl {
    public static class LockResolver {
        const int ERROR_MORE_DATA = 234;
        const int CCH_RM_SESSION_KEY = 32;
        const int CCH_RM_MAX_APP_NAME = 255;
        const int CCH_RM_MAX_SVC_NAME = 63;

        [StructLayout(LayoutKind.Sequential)]
        struct RM_UNIQUE_PROCESS {
            public int dwProcessId;
            public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct RM_PROCESS_INFO {
            public RM_UNIQUE_PROCESS Process;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = CCH_RM_MAX_APP_NAME + 1)] public string strAppName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = CCH_RM_MAX_SVC_NAME + 1)] public string strServiceShortName;
            public uint ApplicationType;
            public uint AppStatus;
            public uint TSSessionId;
            [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
        }

        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        static extern int RmStartSession(out uint sessionHandle, int sessionFlags, StringBuilder sessionKey);
        [DllImport("rstrtmgr.dll")]
        static extern int RmEndSession(uint sessionHandle);
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        static extern int RmRegisterResources(uint sessionHandle, uint fileCount, string[] fileNames, uint appCount, IntPtr apps, uint serviceCount, string[] serviceNames);
        [DllImport("rstrtmgr.dll")]
        static extern int RmGetList(uint sessionHandle, out uint needed, ref uint count, [In, Out] RM_PROCESS_INFO[] affectedApps, ref uint rebootReasons);

        public static string[] GetLockingProcesses(string[] fileNames) {
            if (fileNames == null || fileNames.Length == 0) return new string[0];
            uint handle = 0;
            StringBuilder key = new StringBuilder(CCH_RM_SESSION_KEY + 1);
            if (RmStartSession(out handle, 0, key) != 0) return new string[0];
            try {
                if (RmRegisterResources(handle, (uint)fileNames.Length, fileNames, 0, IntPtr.Zero, 0, null) != 0) return new string[0];
                uint needed = 0, count = 0, reasons = 0;
                int result = RmGetList(handle, out needed, ref count, null, ref reasons);
                if (result != ERROR_MORE_DATA || needed == 0) return new string[0];
                RM_PROCESS_INFO[] apps = new RM_PROCESS_INFO[needed];
                count = needed;
                result = RmGetList(handle, out needed, ref count, apps, ref reasons);
                if (result != 0) return new string[0];
                HashSet<string> names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < count; i++) {
                    try {
                        Process process = Process.GetProcessById(apps[i].Process.dwProcessId);
                        names.Add(process.ProcessName + " (PID " + process.Id + ")");
                    } catch { }
                }
                string[] output = new string[names.Count];
                names.CopyTo(output);
                return output;
            } finally { RmEndSession(handle); }
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $source -ErrorAction Stop
        return $true
    } catch { return $false }
}

function Get-LockResolverLines {
    param([object[]]$Failures)

    if (-not $Failures -or $Failures.Count -eq 0) { return }
    $sample = @($Failures | Select-Object -First $script:LockLimit)
    if (-not (Initialize-LockResolver)) {
        'Skipped files may be in use or protected; lock analysis is unavailable.'
        return
    }
    $names = [SysCtrl.LockResolver]::GetLockingProcesses(@($sample | ForEach-Object { $_.FullName }))
    if ($names.Count -gt 0) {
        'LOCK RESOLVER: ' + ($names -join ', ')
        'Close the listed app normally, then run TEMP SWEEP again.'
    } else {
        'Skipped files are in use, protected, or changed during cleanup.'
    }
}


function Remove-TempFile {
    param($File)

    $current = Get-Item -LiteralPath $File.FullName -Force -ErrorAction Stop
    if ($current.PSIsContainer -or ($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'The temporary file was replaced by a folder or link.'
    }
    if (-not (Test-CleanupPath -Path $File.FullName -Root $File.Root)) {
        throw 'The temporary file location changed or is no longer accessible.'
    }
    $length = [long]$current.Length
    $attributes = $current.Attributes
    $changedAttributes = ($attributes -band [IO.FileAttributes]::ReadOnly) -ne 0
    try {
        if ($changedAttributes) {
            [IO.File]::SetAttributes($current.FullName, ($attributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
        }
        [IO.File]::Delete($current.FullName)
    } catch {
        if ($changedAttributes -and (Test-CleanupPath -Path $current.FullName -Root $File.Root)) {
            try { [IO.File]::SetAttributes($current.FullName, $attributes) } catch { }
        }
        throw
    }
    return $length
}

function Invoke-TempSweep {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Show-ModulePanel -Title 'TEMP SWEEP' -Lines @(
        'Scanning user and Windows temporary-file folders, including hidden files.',
        'Files in use and linked locations are skipped.',
        'Browser caches, application caches and personal folders are excluded.'
    )
    $beforeDrive = Get-SystemDrive
    [long]$freeBefore = if ($beforeDrive) { $beforeDrive.Free } else { 0 }
    $report = @(Get-CleanupReport -ShowProgress)
    $summary = Show-CleanupReport -Report $report
    $limited = @($report | Where-Object { $_.Skipped }).Count
    $allFiles = @($report | ForEach-Object { $_.Files })
    $removed = 0
    $gone = 0
    $skipped = New-Object 'System.Collections.Generic.List[object]'
    [long]$bytesRemoved = 0
    $perLocation = @{}
    foreach ($location in $report) {
        $perLocation[$location.Name] = @{ Files = 0; Bytes = 0L; Skipped = 0 }
    }
    for ($index = 0; $index -lt $allFiles.Count; $index++) {
        $file = $allFiles[$index]
        if ($index -eq 0 -or (($index + 1) % 25) -eq 0 -or ($index + 1) -eq $allFiles.Count) {
            Write-RetroMeter -Label 'SWEEPING' -Current ($index + 1) -Total $allFiles.Count
        }
        try {
            $removedLength = Remove-TempFile -File $file
            $removed++
            $bytesRemoved += $removedLength
            $perLocation[$file.Target].Files++
            $perLocation[$file.Target].Bytes += $removedLength
        } catch {
            if ($_.CategoryInfo.Category -eq 'ObjectNotFound' -or $_.Exception -is [IO.FileNotFoundException]) {
                $gone++
                continue
            }
            $perLocation[$file.Target].Skipped++
            $skipped.Add([pscustomobject]@{ FullName = $file.FullName; Reason = $_.Exception.Message })
        }
    }
    if ($null -ne $script:CurrentScene) {
        $script:CurrentScene.WorkLabel = 'EMPTY TEMP FOLDERS'
        $script:CurrentScene.WorkProgress = -1.0
        $script:CurrentScene.LastWorkFrame = -1
        Update-TerminalAnimation
    }
    $emptyRemoved = Clear-EmptyCleanupDirectories -Targets @(Get-SafeCleanupTargets)
    $timer.Stop()
    $afterDrive = Get-SystemDrive
    [long]$freeAfter = if ($afterDrive) { $afterDrive.Free } else { 0 }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add(('Removed: {0:N0} files / {1}' -f $removed, (Format-Bytes $bytesRemoved)))
    $lines.Add(('Empty subfolders removed: {0:N0} / Files skipped: {1:N0}' -f $emptyRemoved, $skipped.Count))
    $lines.Add(('Already removed by another application: {0:N0}' -f $gone))
    $lines.Add(('Elapsed: {0:hh\:mm\:ss} / Locations with limited access: {1}' -f $timer.Elapsed, $limited))
    if ($beforeDrive -and $afterDrive) {
        $lines.Add(('System-drive free-space change: {0}' -f (Format-Bytes ($freeAfter - $freeBefore))))
        $lines.Add(('System-drive free space now: {0}' -f (Format-Bytes $freeAfter)))
    }
    $lines.Add('')
    foreach ($location in $report) {
        $result = $perLocation[$location.Name]
        $lines.Add(('{0}: {1:N0} files / {2} removed / {3:N0} skipped' -f $location.Name, $result.Files, (Format-Bytes $result.Bytes), $result.Skipped))
        if ($location.Skipped) { $lines.Add(('[ LIMITED ] ' + $location.Skipped)) }
    }
    if ($summary.Count -eq 0 -and $limited -eq 0) { $lines.Add('No temporary files needed clearing.') }
    foreach ($line in @(Get-LockResolverLines -Failures $skipped.ToArray())) { $lines.Add($line) }
    foreach ($failure in @($skipped | Select-Object -First 5)) {
        $lines.Add(('SKIPPED: {0}' -f $failure.FullName))
        $lines.Add($failure.Reason)
    }
    Show-PageTransition -Text 'BUILDING CLEANUP RESULTS'
    Show-ModulePanel -Title 'TEMP SWEEP / RESULTS' -Lines $lines.ToArray()
}

function Initialize-StorageScanner {
    if ('SysCtrl.StorageScan' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

namespace SysCtrl {
    public sealed class StorageFile {
        public string Path;
        public long Bytes;
        public DateTime Modified;
    }
    public sealed class StorageType {
        public string Extension;
        public long Bytes;
        public long Files;
    }
    public sealed class StorageFolder {
        public string Path;
        public string Name;
        public StorageFolder Parent;
        public readonly List<StorageFolder> Children = new List<StorageFolder>();
        public long Bytes, Files, Folders, DirectBytes, DirectFiles, Errors, Links, Cloud;
        public bool Scanned;
        public bool Limited;
        public StorageFile Largest;
    }
    public sealed class StorageFileOrder : IComparer<StorageFile> {
        public int Compare(StorageFile a, StorageFile b) {
            int result = a.Bytes.CompareTo(b.Bytes);
            return result != 0 ? result : StringComparer.OrdinalIgnoreCase.Compare(a.Path, b.Path);
        }
    }
    public sealed class StorageScan : IDisposable {
        public volatile bool Done;
        public volatile bool CancelRequested;
        public volatile string CurrentPath = "";
        public bool Cancelled;
        public string Error;
        public StorageFolder Root;
        public StorageFile[] LargestFiles = new StorageFile[0];
        public StorageType[] FileTypes = new StorageType[0];
        public readonly List<string> Issues = new List<string>();
        public long HiddenFiles, SystemFiles, OldFiles, OldBytes, PendingFolders;
        private long files, folders, bytes, errors, links, cloud;
        private Task worker;
        [StructLayout(LayoutKind.Sequential)]
        private struct NativeFileTime { public uint Low, High; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct FindData {
            public FileAttributes Attributes;
            public NativeFileTime Created, Accessed, Modified;
            public uint SizeHigh, SizeLow, Reserved0, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string AlternateName;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern IntPtr FindFirstFileExW(string pattern, int level, out FindData data,
            int operation, IntPtr filter, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern bool FindNextFileW(IntPtr handle, out FindData data);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FindClose(IntPtr handle);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern uint GetFileAttributesW(string path);
        public long Files { get { return Interlocked.Read(ref files); } }
        public long Folders { get { return Interlocked.Read(ref folders); } }
        public long Bytes { get { return Interlocked.Read(ref bytes); } }
        public long Errors { get { return Interlocked.Read(ref errors); } }
        public long Links { get { return Interlocked.Read(ref links); } }
        public long Cloud { get { return Interlocked.Read(ref cloud); } }

        public static StorageScan Begin(string path) {
            string root = System.IO.Path.GetFullPath(path);
            if (root.Length != 3 || root[1] != ':' || root[2] != '\\')
                throw new ArgumentException("Choose a drive root, such as C:\\.");
            StorageScan scan = new StorageScan();
            scan.worker = Task.Factory.StartNew(() => scan.Run(root),
                CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
            return scan;
        }
        private static string Extended(string path) {
            return path.StartsWith(@"\\?\", StringComparison.Ordinal) ? path : @"\\?\" + path;
        }
        private static IEnumerable<FindData> Entries(string path) {
            // Native metadata enumeration supports long paths without changing .NET host settings.
            string pattern = Extended(path).TrimEnd('\\') + @"\*";
            FindData data;
            IntPtr handle = FindFirstFileExW(pattern, 1, out data, 0, IntPtr.Zero, 2);
            if (handle == new IntPtr(-1)) {
                int error = Marshal.GetLastWin32Error();
                if (error == 87 || error == 50)
                    handle = FindFirstFileExW(pattern, 1, out data, 0, IntPtr.Zero, 0);
            }
            if (handle == new IntPtr(-1)) {
                int error = Marshal.GetLastWin32Error();
                if (error == 2 && GetFileAttributesW(Extended(path)) != UInt32.MaxValue) yield break;
                throw new Win32Exception(error);
            }
            try {
                do { yield return data; } while (FindNextFileW(handle, out data));
                int error = Marshal.GetLastWin32Error();
                if (error != 18) throw new Win32Exception(error);
            } finally { FindClose(handle); }
        }
        private void RecordIssue(StorageFolder folder, string path, Exception exception) {
            folder.Errors++;
            Interlocked.Increment(ref errors);
            if (Issues.Count < 15)
                Issues.Add(path + " / " + exception.Message.Replace('\r', ' ').Replace('\n', ' '));
        }
        private bool Skip(StorageFolder folder, FileAttributes attributes) {
            // Cloud placeholders and offline data are never opened or recalled.
            if (((int)attributes & (0x1000 | 0x40000 | 0x400000)) != 0) {
                folder.Cloud++;
                Interlocked.Increment(ref cloud);
                return true;
            }
            if ((attributes & FileAttributes.ReparsePoint) != 0) {
                folder.Links++;
                Interlocked.Increment(ref links);
                return true;
            }
            return false;
        }
        private void Run(string path) {
            try {
                Root = new StorageFolder { Path = path, Name = path };
                List<StorageFolder> nodes = new List<StorageFolder>();
                nodes.Add(Root);
                Stack<StorageFolder> pending = new Stack<StorageFolder>();
                pending.Push(Root);
                Dictionary<string, StorageType> types =
                    new Dictionary<string, StorageType>(StringComparer.OrdinalIgnoreCase);
                SortedSet<StorageFile> largest = new SortedSet<StorageFile>(new StorageFileOrder());
                DateTime oldCutoff = DateTime.UtcNow.AddDays(-365);

                while (pending.Count > 0 && !CancelRequested) {
                    StorageFolder folder = pending.Pop();
                    CurrentPath = folder.Path;
                    folder.Scanned = true;
                    Interlocked.Increment(ref folders);
                    try {
                        uint attributes = GetFileAttributesW(Extended(folder.Path));
                        if (attributes == UInt32.MaxValue) throw new Win32Exception(Marshal.GetLastWin32Error());
                        if (Skip(folder, (FileAttributes)attributes)) { folder.Limited = true; continue; }
                        foreach (FindData entry in Entries(folder.Path)) {
                            if (CancelRequested) { folder.Limited = true; break; }
                            if (String.IsNullOrEmpty(entry.Name) || entry.Name == "." || entry.Name == "..") continue;
                            string entryPath = folder.Path.TrimEnd('\\') + @"\" + entry.Name;
                            try {
                                if (!entryPath.StartsWith(path, StringComparison.OrdinalIgnoreCase))
                                    throw new IOException("Entry is outside the selected drive.");
                                FileAttributes entryAttributes = entry.Attributes;
                                if (Skip(folder, entryAttributes)) { continue; }
                                if ((entryAttributes & FileAttributes.Directory) != 0) {
                                    StorageFolder child = new StorageFolder {
                                        Path = entryPath, Name = entry.Name, Parent = folder
                                    };
                                    folder.Children.Add(child);
                                    nodes.Add(child);
                                    pending.Push(child);
                                    continue;
                                }
                                long length = ((long)entry.SizeHigh << 32) | entry.SizeLow;
                                DateTime modified = DateTime.FromFileTimeUtc(((long)entry.Modified.High << 32) | entry.Modified.Low);
                                folder.DirectBytes += length;
                                folder.DirectFiles++;
                                Interlocked.Increment(ref files);
                                Interlocked.Add(ref bytes, length);
                                if ((entryAttributes & FileAttributes.Hidden) != 0) HiddenFiles++;
                                if ((entryAttributes & FileAttributes.System) != 0) SystemFiles++;
                                if (modified < oldCutoff) { OldFiles++; OldBytes += length; }
                                string extension = System.IO.Path.GetExtension(entry.Name).ToLowerInvariant();
                                if (extension.Length == 0) extension = "[no extension]";
                                StorageType type;
                                if (!types.TryGetValue(extension, out type)) {
                                    type = new StorageType { Extension = extension };
                                    types.Add(extension, type);
                                }
                                type.Bytes += length;
                                type.Files++;
                                bool isLargest = folder.Largest == null || length > folder.Largest.Bytes;
                                bool isGlobal = largest.Count < 50 || length > largest.Min.Bytes;
                                if (isLargest || isGlobal) {
                                    StorageFile record = new StorageFile {
                                        Path = entryPath, Bytes = length, Modified = modified
                                    };
                                    if (isLargest) folder.Largest = record;
                                    if (isGlobal) {
                                        largest.Add(record);
                                        if (largest.Count > 50) largest.Remove(largest.Min);
                                    }
                                }
                            } catch (Exception exception) {
                                RecordIssue(folder, entryPath, exception);
                            }
                        }
                    } catch (Exception exception) {
                        RecordIssue(folder, folder.Path, exception);
                    }
                }

                Cancelled = CancelRequested;
                for (int index = nodes.Count - 1; index >= 0; index--) {
                    StorageFolder folder = nodes[index];
                    folder.Bytes += folder.DirectBytes;
                    folder.Files += folder.DirectFiles;
                    folder.Limited = folder.Limited || !folder.Scanned || folder.Errors > 0 || folder.Cloud > 0;
                    folder.Children.Sort((a, b) => {
                        int order = b.Bytes.CompareTo(a.Bytes);
                        return order != 0 ? order : StringComparer.OrdinalIgnoreCase.Compare(a.Name, b.Name);
                    });
                    if (!folder.Scanned) PendingFolders++;
                    StorageFolder parent = folder.Parent;
                    if (parent == null) continue;
                    parent.Bytes += folder.Bytes;
                    parent.Files += folder.Files;
                    parent.Folders += folder.Folders + 1;
                    parent.Errors += folder.Errors;
                    parent.Links += folder.Links;
                    parent.Cloud += folder.Cloud;
                    parent.Limited = parent.Limited || folder.Limited;
                    if (folder.Largest != null &&
                        (parent.Largest == null || folder.Largest.Bytes > parent.Largest.Bytes))
                        parent.Largest = folder.Largest;
                }
                LargestFiles = new StorageFile[largest.Count];
                largest.CopyTo(LargestFiles);
                Array.Reverse(LargestFiles);
                FileTypes = new StorageType[types.Count];
                types.Values.CopyTo(FileTypes, 0);
                Array.Sort(FileTypes, (a, b) => b.Bytes.CompareTo(a.Bytes));
            } catch (Exception exception) {
                Error = exception.Message;
            } finally {
                Done = true;
            }
        }
        public void Dispose() {
            CancelRequested = true;
            if (worker != null && worker.IsCompleted) worker.Dispose();
        }
    }
}
'@ -ErrorAction Stop
}

function Read-ModuleCommand {
    param([string]$Prompt, [string]$Pattern = '^[A-Za-z0-9:]$', [string]$Hint = '')

    $inputText = ''
    $size = Get-ConsoleSizeKey
    $nextFrame = [DateTime]::MinValue
    while ($true) {
        if ($size -ne (Get-ConsoleSizeKey)) {
            if ($null -ne $script:LastPanel) {
                Show-SavedPanel -Page $script:LastPanel.Page
            }
            $size = Get-ConsoleSizeKey
        }
        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq 'Escape') { return 'ESC' }
            if ($key.Key -eq 'F5') { return 'REFRESH' }
            if ($key.Key -in @('LeftArrow', 'RightArrow', 'PageUp', 'PageDown') -and $null -ne $script:LastPanel) {
                $change = if ($key.Key -in @('LeftArrow', 'PageUp')) { -1 } else { 1 }
                Show-PageTransition -Text 'REPORT PAGE' -DurationMs 180
                Show-SavedPanel -Page ($script:LastPanel.Page + $change) -Animate
            } elseif ($key.Key -eq 'Enter' -and $inputText) {
                if ($null -ne $script:CurrentScene -and $script:CurrentScene.Small -and $inputText -ne '0') {
                    $inputText = ''
                    continue
                }
                return $inputText.ToUpperInvariant()
            } elseif ($key.Key -eq 'Backspace' -and $inputText.Length) {
                $inputText = $inputText.Substring(0, $inputText.Length - 1)
            } elseif ([string]$key.KeyChar -match $Pattern -and $inputText.Length -lt 8) {
                $inputText += [string]$key.KeyChar
            }
        }
        if ([DateTime]::UtcNow -ge $nextFrame) {
            if ($Hint -and $null -ne $script:CurrentScene) {
                $scene = $script:CurrentScene
                $hintText = if ($scene.ContentWidth -ge $Hint.Length) { $Hint } else { 'ARROWS: Pages / ESC: Back' }
                $hintText = $hintText.PadRight($scene.ContentWidth).Substring(0, $scene.ContentWidth)
                Set-CanvasText -Canvas $scene.Canvas -X $scene.Left -Y $scene.HintY -Text $hintText -Color DarkGray
                Write-CanvasRegion -Canvas $scene.Canvas -X $scene.Left -Y $scene.HintY -Width $scene.ContentWidth -Height 1
            }
            $cursor = if ([int][math]::Floor($script:AnimationClock.Elapsed.TotalMilliseconds / 550) % 2) { ' ' } else { '_' }
            Write-RetroInline -Text ($Prompt + $inputText + $cursor) -Color Cyan
            Update-TerminalAnimation
            $nextFrame = [DateTime]::UtcNow.AddMilliseconds(40)
        }
        Start-Sleep -Milliseconds 12
    }
}

function Get-StorageTableLayout {
    param([int]$Width)

    $fields = New-Object 'System.Collections.Generic.List[object]'
    $fields.Add([pscustomobject]@{ Name = 'Key'; Label = 'ID'; Width = 4; Right = $false })
    $fields.Add([pscustomobject]@{ Name = 'Name'; Label = 'NAME'; Width = 0; Right = $false })
    $fields.Add([pscustomobject]@{ Name = 'Size'; Label = 'SIZE'; Width = $(if ($Width -ge 44) { 11 } else { 9 }); Right = $true })
    if ($Width -ge 58) { $fields.Add([pscustomobject]@{ Name = 'Share'; Label = 'SHARE'; Width = 7; Right = $true }) }
    if ($Width -ge 80) { $fields.Add([pscustomobject]@{ Name = 'Files'; Label = 'FILES'; Width = 10; Right = $true }) }
    if ($Width -ge 106) { $fields.Add([pscustomobject]@{ Name = 'Folders'; Label = 'DIRS'; Width = 8; Right = $true }) }
    $fixed = ($fields | Measure-Object -Property Width -Sum).Sum + 2 * ($fields.Count - 1)
    $fields[1].Width = [int][math]::Max(1, $Width - $fixed)
    $x = 0
    foreach ($field in $fields) {
        $field | Add-Member -NotePropertyName X -NotePropertyValue $x
        $x += $field.Width + 2
    }
    return $fields.ToArray()
}

function Format-StorageTableRow {
    param($Layout, [hashtable]$Values, [switch]$Heading)

    $parts = foreach ($field in $Layout) {
        $text = if ($Heading) { $field.Label } else { [string]$Values[$field.Name] }
        if ($text.Length -gt $field.Width) { $text = $text.Substring(0, [math]::Max(0, $field.Width - 1)) + '~' }
        if ($field.Right) { $text.PadLeft($field.Width) } else { $text.PadRight($field.Width) }
    }
    return ($parts -join '  ')
}

function Get-StorageScreenData {
    param($Model, [int]$Width)

    $layout = @(Get-StorageTableLayout -Width $Width)
    $header = New-Object 'System.Collections.Generic.List[string]'
    $blocks = New-Object 'System.Collections.Generic.List[object]'
    $columns = ''
    $caption = ''
    $commands = if ($Width -ge 50) { @('[letter] Scan drive   [F5] Refresh   [0] Main menu') }
        else { @('[letter] Scan drive / Enter', '[F5] Refresh  [0] Menu') }
    switch ($Model.View) {
        'DRIVES' {
            $header.Add('[target] Choose a drive letter, then press Enter.')
            foreach ($drive in $Model.Drives) {
                $label = if ($drive.Label) { $drive.Label } else { 'Unnamed volume' }
                $blocks.Add([string[]]@(
                    ('[{0}:] {1}  /  {2}  /  {3}' -f $drive.Letter, $label, $drive.Format, $drive.Type),
                    ('     FREE {0}  /  TOTAL {1}' -f (Format-Bytes $drive.Free), (Format-Bytes $drive.Total)),
                    ''
                ))
            }
            if (-not $Model.Drives.Count) { $blocks.Add([string[]]@('[!] No readable drives. Connect or unlock a drive, then press F5.')) }
        }
        'SCANNING' {
            $scan = $Model.Scan
            $header.Add(('[target] {0}  /  {1}' -f $Model.Drive.Root, $Model.Drive.Label))
            $header.Add(('[mode] {0}' -f $(if ($scan.CancelRequested) { 'Stopping; keeping partial results.' } else { 'Metadata scan / Escape stops the scan.' })))
            $blocks.Add([string[]]@(
                ('[files] {0:N0}    [dirs] {1:N0}' -f $scan.Files, $scan.Folders),
                ('[size]  {0}    [time] {1:hh\:mm\:ss}' -f (Format-Bytes $scan.Bytes), $Model.Elapsed),
                ('[skip]  {0:N0} unreadable entries' -f $scan.Errors),
                '',
                '[path] Current folder:',
                $scan.CurrentPath
            ))
            $commands = if ($Width -ge 50) { @('[Esc] Stop scan and keep partial results') } else { @('[Esc] Stop / keep partial results') }
            $caption = 'Links and cloud placeholders are skipped.'
        }
        default {
            $scan = $Model.Scan
            $node = $Model.Node
            $headerNode = if ($Model.View -in @('FILES', 'TYPES', 'ISSUES')) { $scan.Root } else { $node }
            $path = $headerNode.Path
            if ($path.Length -gt ($Width - 7)) {
                $path = '...' + $path.Substring([math]::Max(0, $path.Length - [math]::Max(1, $Width - 10)))
            }
            $header.Add(('[path] {0}' -f $path))
            if ($Width -ge 62) {
                $header.Add(('[size] {0}  /  {1:N0} files  /  {2:N0} dirs' -f (Format-Bytes $headerNode.Bytes), $headerNode.Files, $headerNode.Folders))
            } else {
                $header.Add(('[size] {0}' -f (Format-Bytes $headerNode.Bytes)))
                $header.Add(('[files] {0:N0}  [dirs] {1:N0}' -f $headerNode.Files, $headerNode.Folders))
            }
            if ($scan.Cancelled) { $header.Add('[!] Stopped / partial scan. I shows scan coverage.') }
            elseif ($headerNode.Limited -or $scan.Errors -or $scan.Cloud) { $header.Add('[!] Some entries were excluded. I shows scan coverage.') }
            $commands = @(
                '[S] Summary  [F] Files  [T] Types  [I] Issues',
                '[B] Up/back  [R] Rescan [D] Drives [0] Menu'
            )
            if ($Width -lt 50) {
                $commands = @('[S] Info  [F] Files  [T] Types', '[I] Issues [B] Up [R] Rescan', '[D] Drives [0] Menu')
            }
            switch ($Model.View) {
                'SUMMARY' {
                    $blocks.Add([string[]]@(Get-StorageSummaryLines -Drive $Model.Drive -Scan $scan -Elapsed $Model.Elapsed -Started $Model.Started))
                    $blocks.Add([string[]]@(
                        '',
                        'CURRENT FOLDER',
                        $node.Path,
                        ('[total] {0} / {1:N0} files / {2:N0} descendant folders' -f (Format-Bytes $node.Bytes), $node.Files, $node.Folders),
                        ('[here] {0} / {1:N0} files directly in this folder' -f (Format-Bytes $node.DirectBytes), $node.DirectFiles)
                    ))
                    if ($node.Largest) { $blocks.Add([string[]]@(('[largest] {0}' -f (Format-Bytes $node.Largest.Bytes)), $node.Largest.Path)) }
                    if ($node.Limited) { $blocks.Add([string[]]@('[!] Folder totals include unreadable, excluded or unvisited entries.')) }
                }
                'FILES' {
                    $columns = Format-StorageTableRow -Layout $layout -Heading
                    $caption = 'Largest 50 files across the selected drive / full paths below each row'
                    $rank = 0
                    foreach ($file in $scan.LargestFiles) {
                        $rank++
                        $share = if ($scan.Bytes -gt 0) { 100.0 * $file.Bytes / $scan.Bytes } else { 0.0 }
                        $row = Format-StorageTableRow -Layout $layout -Values @{
                            Key = ('#{0:00}' -f $rank); Name = $file.Path.Substring($file.Path.LastIndexOf('\') + 1)
                            Size = (Format-Bytes $file.Bytes); Share = ('{0:N1}%' -f $share); Files = '1'; Folders = '-'
                        }
                        $blocks.Add([string[]]@($row, ('     ' + $file.Path), ('     Modified ' + $file.Modified.ToLocalTime().ToString('yyyy-MM-dd HH:mm')), ''))
                    }
                    if (-not $scan.LargestFiles.Count) { $blocks.Add([string[]]@('No readable files were found.')) }
                }
                'TYPES' {
                    $columns = Format-StorageTableRow -Layout $layout -Heading
                    $caption = 'Largest 50 file types across the selected drive'
                    $rank = 0
                    foreach ($type in @($scan.FileTypes | Select-Object -First 50)) {
                        $rank++
                        $share = if ($scan.Bytes -gt 0) { 100.0 * $type.Bytes / $scan.Bytes } else { 0.0 }
                        $row = Format-StorageTableRow -Layout $layout -Values @{
                            Key = ('#{0:00}' -f $rank); Name = $type.Extension; Size = (Format-Bytes $type.Bytes)
                            Share = ('{0:N1}%' -f $share); Files = ('{0:N0}' -f $type.Files); Folders = '-'
                        }
                        $blocks.Add([string[]]@($row))
                    }
                    if (-not $rank) { $blocks.Add([string[]]@('No file types were found.')) }
                }
                'ISSUES' {
                    $blocks.Add([string[]]@(
                        ('[skip] {0:N0} unreadable or changed entries' -f $scan.Errors),
                        ('[skip] {0:N0} links / {1:N0} cloud or offline entries' -f $scan.Links, $scan.Cloud),
                        ''
                    ))
                    foreach ($issue in $scan.Issues) { $blocks.Add([string[]]@($issue, '')) }
                    if ($scan.Errors -gt $scan.Issues.Count) { $blocks.Add([string[]]@(('Showing {0} example errors.' -f $scan.Issues.Count))) }
                    $blocks.Add([string[]]@('Linked folders and mounted volumes are excluded to keep this scan on the chosen drive.'))
                    if ($scan.Cancelled) { $blocks.Add([string[]]@('[!] Stopped early. Unvisited folders have incomplete totals.')) }
                }
                default {
                    $columns = Format-StorageTableRow -Layout $layout -Heading
                    $caption = 'Largest folders first / number + Enter opens a folder / * partial / ~ shortened'
                    foreach ($child in $Model.Children) {
                        $rank = $blocks.Count + 1
                        $share = if ($node.Bytes -gt 0) { 100.0 * $child.Bytes / $node.Bytes } else { 0.0 }
                        $name = $(if ($child.Limited) { '*' } else { '' }) + $child.Name + '\'
                        $row = Format-StorageTableRow -Layout $layout -Values @{
                            Key = ('[{0:00}]' -f $rank); Name = $name; Size = (Format-Bytes $child.Bytes)
                            Share = ('{0:N1}%' -f $share); Files = ('{0:N0}' -f $child.Files); Folders = ('{0:N0}' -f $child.Folders)
                        }
                        $blocks.Add([string[]]@($row))
                    }
                    if (-not $Model.Children.Count) { $blocks.Add([string[]]@('No scanned subfolders here. S shows folder details.')) }
                }
            }
        }
    }
    if ($Model.Notice) { $header.Add('[!] ' + $Model.Notice) }
    return [pscustomobject]@{
        Header = $header.ToArray(); Blocks = $blocks.ToArray(); Columns = $columns
        Layout = $layout; Commands = $commands; Caption = $caption
    }
}

function Show-StorageTerminal {
    param($Model, [int]$Page = 0, [switch]$Animate)

    $scene = New-TerminalScene -Kind Storage
    $canvas = $scene.Canvas
    $left = $scene.Left
    $width = $scene.ContentWidth
    if ($width -lt 32 -or $canvas.Height -lt 18) {
        $scene.Small = $true
        Set-CanvasText -Canvas $canvas -X $left -Y 0 -Text 'SPACE HUNTER' -Color Cyan
        Set-CanvasText -Canvas $canvas -X $left -Y 2 -Text 'Enlarge this terminal to browse.' -Color Gray
        Set-CanvasText -Canvas $canvas -X $left -Y 4 -Text 'Escape returns to the menu.' -Color Yellow
        $script:LastPanel = [pscustomobject]@{ Kind = 'Storage'; Model = $Model; Page = $Page; Stream = $false }
        $script:CurrentScene = $scene
        Write-CanvasRegion -Canvas $canvas
        return
    }
    $data = Get-StorageScreenData -Model $Model -Width $width
    $heading = if ($width -ge 42) { 'SYS CTRL v{0} :: SPACE HUNTER' -f $script:AppVersion } else { 'SPACE HUNTER / v' + $script:AppVersion }
    Set-CanvasText -Canvas $canvas -X $left -Y 0 -Text $heading -Color Cyan
    Set-CanvasRule -Canvas $canvas -X $left -Y 2 -Width $width -Label $Model.View
    $row = if ($canvas.Height -le 22) { 3 } else { 4 }
    $headerLines = @($data.Header)
    if ($canvas.Height -le 22 -and $headerLines.Count -gt 2) {
        $warnings = @($headerLines | Where-Object { $_ -match '^\[!\]' })
        $headerLines = if ($warnings.Count) { @($headerLines[0], $warnings[-1]) } else { @($headerLines | Select-Object -First 2) }
    }
    foreach ($line in $headerLines) {
        # Long paths remain available in Summary; keep the command area in view.
        $text = $line.Substring(0, [math]::Min($line.Length, $width))
        $ink = if ($line -match '^\[!\]') { 'Yellow' } else { 'Gray' }
        Set-CanvasText -Canvas $canvas -X $left -Y $row -Text $text -Color $ink
        $row++
    }
    $row++
    if ($canvas.Height -ge 32 -and $data.Caption) {
        $captionText = $data.Caption.Substring(0, [math]::Min($data.Caption.Length, $width))
        Set-CanvasText -Canvas $canvas -X $left -Y $row -Text $captionText -Color DarkGray
        $row += 2
    }
    if ($data.Columns) {
        Set-CanvasText -Canvas $canvas -X $left -Y $row -Text $data.Columns -Color DarkGray
        $row++
        Set-CanvasRule -Canvas $canvas -X $left -Y $row -Width $width
        $row++
    }
    $bodyTop = $row
    $pageSize = [int][math]::Max(1, $canvas.Height - $bodyTop - $data.Commands.Count - 5)
    $pages = New-Object 'System.Collections.Generic.List[object]'
    $pageLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($block in $data.Blocks) {
        $wrapped = New-Object 'System.Collections.Generic.List[string]'
        foreach ($line in $block) {
            $parts = @(Split-RetroText -Text $line -Width $width)
            for ($index = 0; $index -lt $parts.Count; $index++) { $wrapped.Add($parts[$index]) }
        }
        if ($wrapped.Count -le $pageSize -and $pageLines.Count -gt 0 -and ($pageLines.Count + $wrapped.Count) -gt $pageSize) {
            $pages.Add($pageLines.ToArray())
            $pageLines.Clear()
        }
        foreach ($line in $wrapped) {
            if ($pageLines.Count -ge $pageSize) { $pages.Add($pageLines.ToArray()); $pageLines.Clear() }
            $pageLines.Add($line)
        }
    }
    if ($pageLines.Count -or -not $pages.Count) { $pages.Add($pageLines.ToArray()) }
    $Page = [int][math]::Max(0, [math]::Min($pages.Count - 1, $Page))
    $visible = @($pages[$Page])
    for ($index = 0; $index -lt $visible.Count; $index++) {
        $line = [string]$visible[$index]
        $ink = if ($line -match '^\[!\]|^\[skip\]') { 'Yellow' }
            elseif ($line -match '^\[(size|total|here|files)\]') { 'Green' }
            elseif ($line -match '^\[[A-Z]:\]|^\[path\]|^CURRENT FOLDER$') { 'Cyan' }
            elseif ($line -match '^\s{5}') { 'DarkGray' }
            else { 'Gray' }
        Set-CanvasText -Canvas $canvas -X $left -Y ($bodyTop + $index) -Text $line -Color $ink
        if ($data.Columns -and $line -match '^(?:\[\d+\]|#\d+)') {
            foreach ($field in $data.Layout) {
                $fieldInk = switch ($field.Name) {
                    'Key' { 'Cyan' }
                    'Name' { 'White' }
                    'Size' { 'Green' }
                    'Share' { 'Blue' }
                    default { 'DarkGray' }
                }
                $length = [math]::Min($field.Width, [math]::Max(0, $line.Length - $field.X))
                if ($length -gt 0) {
                    Set-CanvasText -Canvas $canvas -X ($left + $field.X) -Y ($bodyTop + $index) -Text $line.Substring($field.X, $length) -Color $fieldInk
                    if ($field.Name -eq 'Name' -and $line[$field.X] -eq '*') {
                        Set-CanvasText -Canvas $canvas -X ($left + $field.X) -Y ($bodyTop + $index) -Text '*' -Color Yellow
                    }
                }
            }
        } elseif ($line -match '^\[[A-Z]:\]') {
            Set-CanvasText -Canvas $canvas -X $left -Y ($bodyTop + $index) -Text $line.Substring(0, 4) -Color Cyan
        }
    }
    $footerY = [int][math]::Min($canvas.Height - $data.Commands.Count - 4, $bodyTop + $visible.Count + 1)
    foreach ($command in $data.Commands) {
        $text = $command.Substring(0, [math]::Min($width, $command.Length))
        Set-CanvasText -Canvas $canvas -X $left -Y $footerY -Text $text -Color Cyan
        $footerY++
    }
    $paging = '[< >] Page {0}/{1}' -f ($Page + 1), $pages.Count
    if ($Model.View -eq 'FOLDERS' -and $Model.FolderPages -gt 1) {
        if ($width -lt 50) { $paging = 'Pg {0}/{1} <> N/P set {2}/{3}' -f ($Page + 1), $pages.Count, ($Model.FolderPage + 1), $Model.FolderPages }
        else { $paging += '  [N/P] Folder set {0}/{1}' -f ($Model.FolderPage + 1), $Model.FolderPages }
    } elseif ($width -ge 70 -and $Model.View -eq 'FOLDERS') { $paging += '  [*] Partial  [~] Shortened  /  S: full details' }
    elseif ($Model.View -eq 'FOLDERS') { $paging = 'Pg {0}/{1} < >  *partial ~short' -f ($Page + 1), $pages.Count }
    Set-CanvasText -Canvas $canvas -X $left -Y $footerY -Text $paging -Color DarkGray
    $scene.PromptY = [int][math]::Min($canvas.Height - 2, $footerY + 2)
    $scene.HintY = $scene.PromptY + 1
    if ($Model.View -eq 'SCANNING') { $scene.WorkLabel = 'SCANNING'; $scene.WorkProgress = -1.0 }
    $script:LastPanel = [pscustomobject]@{ Kind = 'Storage'; Model = $Model; Page = $Page; Stream = $false }
    $script:CurrentScene = $scene
    if ($Animate -and $visible.Count) {
        Show-TerminalPrint -Scene $scene -Top $bodyTop -Bottom ($bodyTop + $visible.Count - 1) -DurationMs ([int][math]::Min(220, 35 * $visible.Count))
    } else { Write-CanvasRegion -Canvas $canvas }
}

function Show-SavedPanel {
    param([int]$Page = 0, [switch]$Animate)

    if ($null -eq $script:LastPanel) { return }
    $saved = $script:LastPanel
    if ($saved.Kind -eq 'Storage') { Show-StorageTerminal -Model $saved.Model -Page $Page -Animate:$Animate }
    else { Show-ModulePanel -Title $saved.Title -Lines $saved.Lines -Page $Page }
}

function Get-StorageDrives {
    foreach ($drive in ([IO.DriveInfo]::GetDrives() | Sort-Object Name)) {
        try {
            if (-not $drive.IsReady) { continue }
            [pscustomobject]@{
                Letter = $drive.Name.Substring(0, 1).ToUpperInvariant()
                Root = $drive.Name
                Label = $drive.VolumeLabel
                Format = $drive.DriveFormat
                Type = [string]$drive.DriveType
                Total = [long]$drive.TotalSize
                Free = [long]$drive.TotalFreeSpace
            }
        } catch { }
    }
}

function Select-StorageDrive {
    $notice = ''
    while ($true) {
        $drives = @(Get-StorageDrives)
        $model = [pscustomobject]@{ View = 'DRIVES'; Drives = $drives; Notice = $notice }
        Show-StorageTerminal -Model $model -Animate
        $choice = Read-ModuleCommand -Prompt 'drive > '
        if ($choice -in @('0', 'ESC')) { return $null }
        if ($choice -eq 'REFRESH') { Show-PageTransition -Text 'REFRESHING DRIVES'; $notice = ''; continue }
        $letter = $choice.TrimEnd(':')
        $selected = $drives | Where-Object { $_.Letter -eq $letter } | Select-Object -First 1
        if ($selected) { Show-PageTransition -Text ('SCANNING DRIVE ' + $selected.Letter + ':'); return $selected }
        $notice = 'Choose one of the drive letters listed above.'
    }
}

function Get-StorageSummaryLines {
    param($Drive, $Scan, [timespan]$Elapsed, [datetime]$Started)

    $used = $Drive.Total - $Drive.Free
    $percent = if ($Drive.Total -gt 0) { 100.0 * $used / $Drive.Total } else { 0.0 }
    $state = if ($Scan.Cancelled) { 'STOPPED / PARTIAL SNAPSHOT' }
        elseif ($Scan.Root.Limited -or $Scan.Links) { 'COMPLETED / EXCLUSIONS LISTED BELOW' }
        else { 'COMPLETED' }
    'DRIVE {0} / {1} / {2} / {3}' -f $Drive.Root, $Drive.Label, $Drive.Format, $Drive.Type
    'CAPACITY: {0} / USED: {1} ({2:N1}%) / FREE: {3}' -f (Format-Bytes $Drive.Total), (Format-Bytes $used), $percent, (Format-Bytes $Drive.Free)
    ''
    '{0} / {1}' -f $state, $Started.ToString('yyyy-MM-dd HH:mm:ss')
    'Elapsed: {0:hh\:mm\:ss} / {1:N0} files / {2:N0} folders visited' -f $Elapsed, $Scan.Files, $Scan.Folders
    'Scanned file sizes: {0}' -f (Format-Bytes $Scan.Bytes)
    'Hidden files: {0:N0} / System files: {1:N0}' -f $Scan.HiddenFiles, $Scan.SystemFiles
    'Not modified in 365+ days: {0:N0} files / {1}' -f $Scan.OldFiles, (Format-Bytes $Scan.OldBytes)
    'Unreadable or changed entries: {0:N0} / Links skipped: {1:N0} / Cloud or offline entries skipped: {2:N0}' -f $Scan.Errors, $Scan.Links, $Scan.Cloud
    if ($Scan.PendingFolders) { 'Discovered folders not visited before stopping: {0:N0}' -f $Scan.PendingFolders }
    ''
    'Sizes are logical file lengths, not allocated disk space. Hard links, compression, sparse files and protected data can make these totals differ from Windows drive usage.'
    'This is a read-only snapshot. No file contents are opened, downloaded, changed or deleted.'
}

function Show-StorageExplorer {
    param($Drive, $Scan, [timespan]$Elapsed, [datetime]$Started)

    $node = $Scan.Root
    $view = 'FOLDERS'
    $folderPage = 0
    $notice = ''
    while ($true) {
        $folderPages = [int][math]::Max(1, [math]::Ceiling($node.Children.Count / 25.0))
        $folderPage = [int][math]::Max(0, [math]::Min($folderPages - 1, $folderPage))
        $children = @($node.Children | Select-Object -Skip ($folderPage * 25) -First 25)
        $model = [pscustomobject]@{
            View = $view; Drive = $Drive; Scan = $Scan; Node = $node; Children = $children
            FolderPage = $folderPage; FolderPages = $folderPages; Elapsed = $Elapsed; Started = $Started; Notice = $notice
        }
        Show-StorageTerminal -Model $model -Animate
        $command = Read-ModuleCommand -Prompt 'space-hunter > '
        $notice = ''
        $previousLocation = '{0}/{1}/{2}' -f $view, $node.Path, $folderPage
        switch ($command) {
            { $_ -in @('0', 'ESC') } { return 'BACK' }
            'D' { Show-PageTransition -Text 'CHOOSE DRIVE'; return 'DRIVE' }
            { $_ -in @('R', 'REFRESH') } { Show-PageTransition -Text 'RESCANNING DRIVE'; return 'RESCAN' }
            'S' { $view = 'SUMMARY' }
            'F' { $view = 'FILES' }
            'T' { $view = 'TYPES' }
            'I' { $view = 'ISSUES' }
            'N' { if ($view -eq 'FOLDERS') { $folderPage = [math]::Min($folderPages - 1, $folderPage + 1) } }
            'P' { if ($view -eq 'FOLDERS') { $folderPage = [math]::Max(0, $folderPage - 1) } }
            'B' {
                if ($view -ne 'FOLDERS') { $view = 'FOLDERS' }
                elseif ($node.Parent) { $node = $node.Parent; $folderPage = 0 }
            }
            default {
                $number = 0
                if ($view -eq 'FOLDERS' -and [int]::TryParse($command, [ref]$number) -and $number -ge 1 -and $number -le $children.Count) {
                    $node = $children[$number - 1]
                    $folderPage = 0
                } else { $notice = 'Choose a listed folder number or command.' }
            }
        }
        if ($previousLocation -ne ('{0}/{1}/{2}' -f $view, $node.Path, $folderPage)) {
            Show-PageTransition -Text ('OPENING ' + $view)
        }
    }
}


function Invoke-SpaceHunter {
    Initialize-StorageScanner
    $drive = $null
    while ($true) {
        if ($null -eq $drive) { $drive = Select-StorageDrive }
        if ($null -eq $drive) { Show-PageTransition -Text 'RETURNING TO MAIN MENU'; return }
        $freshDrive = @(Get-StorageDrives | Where-Object { $_.Root -eq $drive.Root } | Select-Object -First 1)
        if ($freshDrive.Count -eq 0) { $drive = $null; continue }
        $drive = $freshDrive[0]
        $started = Get-Date
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $scan = [SysCtrl.StorageScan]::Begin($drive.Root)
        $size = ''
        $nextPanel = [DateTime]::MinValue
        try {
            while (-not $scan.Done) {
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if ($key.Key -eq 'Escape') { $scan.CancelRequested = $true }
                }
                if ($size -ne (Get-ConsoleSizeKey) -or [DateTime]::UtcNow -ge $nextPanel) {
                    $model = [pscustomobject]@{
                        View = 'SCANNING'; Drive = $drive; Scan = $scan; Elapsed = $timer.Elapsed; Notice = ''
                    }
                    Show-StorageTerminal -Model $model
                    $size = Get-ConsoleSizeKey
                    $nextPanel = [DateTime]::UtcNow.AddMilliseconds(750)
                }
                Update-TerminalAnimation
                Start-Sleep -Milliseconds 30
            }
            $timer.Stop()
            if ($scan.Error) { throw $scan.Error }
            if ($null -eq $scan.Root) { throw 'The selected drive could not be scanned.' }
            Show-PageTransition -Text 'BUILDING DRIVE DETAILS'
            $next = Show-StorageExplorer -Drive $drive -Scan $scan -Elapsed $timer.Elapsed -Started $started
        } finally {
            $scan.Dispose()
        }
        if ($next -eq 'BACK') { Show-PageTransition -Text 'RETURNING TO MAIN MENU'; return }
        if ($next -eq 'DRIVE') { $drive = $null }
    }
}

function Get-SystemToolPath {
    param([ValidateSet('DISM.exe', 'sfc.exe', 'shutdown.exe', 'SlideToShutDown.exe')][string]$Name)

    $directory = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        Join-Path $env:windir 'Sysnative'
    } else { Join-Path $env:windir 'System32' }
    $path = Join-Path $directory $Name
    if (-not [IO.File]::Exists($path)) { throw ('Windows tool is unavailable: ' + $Name) }
    return $path
}

function Format-ExitCode {
    param([long]$ExitCode)
    return ('{0} / 0x{1:X8}' -f $ExitCode, ($ExitCode -band 0xFFFFFFFFL))
}

function Invoke-WindowsRepair {
    $dism = Get-SystemToolPath -Name DISM.exe
    $sfc = Get-SystemToolPath -Name sfc.exe
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Show-ModulePanel -Title 'WINDOWS REPAIR RUN' -Stream -Lines @(
        'Sequence: DISM RestoreHealth, then SFC /scannow.',
        'Keep the PC connected to power. DISM may need Windows Update.',
        'Both commands show their full output. No automatic restart is requested.'
    )
    Show-PageTransition -Text 'STARTING DISM'
    Show-ModulePanel -Title '[ 1 / 2 ] DISM RESTOREHEALTH' -PreserveOutput
    $script:CurrentScene = $null
    $stageTimer = [Diagnostics.Stopwatch]::StartNew()
    & $dism /Online /Cleanup-Image /RestoreHealth
    $dismExit = $LASTEXITCODE
    $dismDuration = $stageTimer.Elapsed
    Show-PageTransition -Text 'STARTING SFC'
    Show-ModulePanel -Title '[ 2 / 2 ] SFC /SCANNOW' -PreserveOutput
    $script:CurrentScene = $null
    $stageTimer.Restart()
    & $sfc /scannow
    $sfcExit = $LASTEXITCODE
    $sfcDuration = $stageTimer.Elapsed
    $timer.Stop()
    $dismResult = if ($dismExit -eq 0) { 'Command completed' }
        elseif ($dismExit -eq 3010) { 'Command completed; restart required' }
        else { 'Command reported an error; review the DISM output' }
    $sfcResult = if ($sfcExit -eq 0) { 'Command finished; read its integrity result above' }
        else { 'Command returned a nonzero status; review the SFC output' }
    Show-PageTransition -Text 'BUILDING REPAIR RESULTS'
    Show-ModulePanel -Title 'WINDOWS REPAIR / RESULTS' -PreserveOutput -Lines @(
        ('DISM: {0}' -f $dismResult),
        ('Exit: {0} / Duration: {1:hh\:mm\:ss}' -f (Format-ExitCode $dismExit), $dismDuration),
        ('SFC: {0}' -f $sfcResult),
        ('Exit: {0} / Duration: {1:hh\:mm\:ss}' -f (Format-ExitCode $sfcExit), $sfcDuration),
        ('Total duration: {0:hh\:mm\:ss}' -f $timer.Elapsed),
        $(if ($dismExit -eq 3010 -or $sfcExit -eq 3010) { 'Use RESTART from the menu after saving your work.' } else { 'The command output above contains the actual repair findings.' }),
        ('DISM log: {0}\Logs\DISM\dism.log' -f $env:windir),
        ('SFC log: {0}\Logs\CBS\CBS.log' -f $env:windir)
    )
}

function Get-WinGetResultLine {
    param([long]$ExitCode)

    if ($ExitCode -eq 0) { return 'WinGet completed the update run.' }
    if (Test-WinGetNoUpdate -ExitCode $ExitCode) { return 'No applicable updates remain.' }
    $hex = '{0:X8}' -f ($ExitCode -band 0xFFFFFFFFL)
    if ($ExitCode -eq 3010 -or $hex -eq '8A150109') { return 'A restart is required to finish an installation. Save your work, then use RESTART.' }
    if ($hex -eq '8A15002C') { return 'The update run finished with one or more package failures. Other packages may have updated successfully; review the results above.' }
    if ($hex -in @('8A15000B', '8A15000F', '8A150015', '8A150045', '8A15004B')) {
        return 'A WinGet source is missing or unavailable. Check your connection and the configured WinGet sources.'
    }
    if ($hex -in @('8A150002', '8A150059')) { return 'This WinGet version rejected an argument. Update Microsoft App Installer, then retry.' }
    return ('WinGet ended with status {0}. Review the package output above.' -f (Format-ExitCode $ExitCode))
}

function Test-WinGetNoUpdate {
    param([long]$ExitCode)
    # No applicable update, or no installed package matching this unfiltered preview.
    $hex = '{0:X8}' -f ($ExitCode -band 0xFFFFFFFFL)
    return $hex -in @('8A15002B', '8A150014')
}

function Invoke-AppUpdateRun {
    $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
    if (-not $winget) {
        Show-PageTransition -Text 'CHECKING WINGET'
        Show-ModulePanel -Title 'APP UPDATE RUN' -Lines @(
            'WinGet is not available on this Windows installation.',
            'Install or update Microsoft App Installer from Microsoft Store, then reopen SYS CTRL.'
        )
        return
    }

    $previewArguments = @(
        'list',
        '--upgrade-available',
        '--include-unknown',
        '--accept-source-agreements'
    )
    $upgradeArguments = @(
        'upgrade',
        '--all',
        '--include-unknown',
        '--accept-source-agreements',
        '--accept-package-agreements'
    )

    Show-ModulePanel -Title 'APP UPDATE RUN / PACKAGE PREVIEW' -Stream -Lines @(
        'Checking packages with available upgrades...',
        'Unknown installed versions are included. Pinned packages keep their existing policy.'
    )
    $script:CurrentScene = $null
    & $winget.Source @previewArguments
    $previewExit = $LASTEXITCODE
    $previewHex = '{0:X8}' -f ([long]$previewExit -band 0xFFFFFFFFL)
    if ($previewHex -in @('8A150002', '8A150059')) {
        Write-RetroFrameLine -Text 'Retrying the preview using WinGet upgrade listing for compatibility.' -Color Yellow
        # Without --all or a package selector, upgrade lists packages and installs nothing.
        & $winget.Source upgrade --include-unknown --accept-source-agreements
        $previewExit = $LASTEXITCODE
    }

    if (Test-WinGetNoUpdate -ExitCode $previewExit) {
        Show-ModulePanel -Title 'APP UPDATE RUN' -PreserveOutput -Lines @('No applicable updates are available.')
        return
    }
    if ($previewExit -ne 0) {
        Show-PageTransition -Text 'UPDATE CHECK FAILED'
        Show-ModulePanel -Title 'APP UPDATE RUN' -PreserveOutput -Lines @(
            ('WinGet could not build the update list. Status: {0}.' -f (Format-ExitCode $previewExit)),
            (Get-WinGetResultLine -ExitCode $previewExit)
        )
        return
    }

    Write-Host ''
    Write-RetroBorder
    Write-RetroFrameLine 'Install every available WinGet update?' -Color Yellow
    Write-RetroFrameLine '[Y] Update all     [N] Return without updating' -Color Cyan
    Write-RetroBorder -Position Bottom

    do {
        $answer = (Read-Host '  INSTALL UPDATES [Y/N]').Trim().ToUpperInvariant()
    } until ($answer -eq 'Y' -or $answer -eq 'N')

    if ($answer -eq 'N') {
        Show-PageTransition -Text 'CANCELLING UPDATE RUN'
        Show-ModulePanel -Title 'APP UPDATE RUN' -PreserveOutput -Lines @(
            'Update run cancelled. The package preview was not changed.'
        )
        return
    }
    Show-PageTransition -Text 'STARTING APP UPDATES'
    Show-ModulePanel -Title 'APP UPDATE RUN / INSTALLING AVAILABLE UPDATES' -PreserveOutput -Lines @(
        'Running the standard WinGet upgrade sequence.',
        'Installer windows may appear when a package requires them.'
    )
    $script:CurrentScene = $null
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & $winget.Source @upgradeArguments
    $updateExit = $LASTEXITCODE
    $timer.Stop()
    Show-PageTransition -Text 'BUILDING UPDATE REPORT'

    Show-ModulePanel -Title 'APP UPDATE RUN // COMPLETE' -PreserveOutput -Lines @(
        (Get-WinGetResultLine -ExitCode $updateExit),
        ('Status: {0} / Duration: {1:hh\:mm\:ss}' -f (Format-ExitCode $updateExit), $timer.Elapsed),
        'Successful package updates are kept even if another package fails.',
        'To see what remains, run APP UPDATE RUN again.'
    )
}


function Invoke-Shutdown {
    $tool = Get-SystemToolPath -Name SlideToShutDown.exe
    Show-ModulePanel -Title 'POWER CONTROL / SLIDE TO SHUT DOWN' -Lines @(
        'Opening the Windows slide-to-shutdown screen.',
        'Slide down to shut down, or dismiss the screen to keep working.'
    )
    Start-Process -FilePath $tool -ErrorAction Stop
}

function Invoke-WindowsRestart {
    param([switch]$Firmware)

    $tool = Get-SystemToolPath -Name shutdown.exe
    if ($Firmware) {
        if (-not ('SysCtrl.PowerSupport' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
namespace SysCtrl {
    public static class PowerSupport {
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFirmwareType(out uint type);
        public static uint FirmwareType() {
            uint type;
            if (!GetFirmwareType(out type)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return type;
        }
    }
}
'@ -ErrorAction Stop
        }
        if ([SysCtrl.PowerSupport]::FirmwareType() -ne 2) {
            throw 'This PC is not booted in UEFI mode. Automatic firmware entry is unavailable.'
        }
    }
    $title = if ($Firmware) { 'BIOS / UEFI RESTART' } else { 'RESTART WINDOWS' }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $size = ''
    while ($timer.Elapsed.TotalSeconds -lt 5) {
        if ($size -ne (Get-ConsoleSizeKey)) {
            Show-ModulePanel -Title ('POWER CONTROL / ' + $title) -Lines @(
                'Save your work. Windows will restart after the countdown.',
                'Press Escape now to cancel.',
                'Open applications may ask you to save before Windows closes.'
            )
            $size = Get-ConsoleSizeKey
        }
        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq 'Escape') { return }
        }
        $remaining = [int][math]::Ceiling(5 - $timer.Elapsed.TotalSeconds)
        $countdown = Get-TerminalBar -Width 18 -Progress ([math]::Max(0.0, (5 - $timer.Elapsed.TotalSeconds) / 5))
        Write-RetroInline -Text ('  RESTART IN {0}s  [{1}]  Esc: cancel' -f $remaining, $countdown) -Color Yellow
        Update-TerminalAnimation
        Start-Sleep -Milliseconds 30
    }
    $script:CurrentScene = $null
    $arguments = @('/r', '/t', '0')
    if ($Firmware) { $arguments += '/fw' }
    # A positive shutdown.exe timeout implies /f; the cancellable countdown above avoids that.
    & $tool @arguments
    if ($LASTEXITCODE -ne 0) {
        throw ('Windows rejected the restart. Status: {0}. Check the output above.' -f (Format-ExitCode $LASTEXITCODE))
    }
    $script:PowerRequested = $true
}

function Invoke-Restart {
    Invoke-WindowsRestart
}

function Invoke-FirmwareRestart {
    Invoke-WindowsRestart -Firmware
}

function Invoke-SysCtrlModule {
    param([string]$Name, [scriptblock]$Action, [switch]$PowerAction, [switch]$OwnNavigation)

    try {
        Show-PageTransition -Text ('OPENING ' + $Name)
        & $Action
    } catch {
        Show-ModulePanel -Title ($Name + ' // FAILED') -Lines @($_.Exception.Message, 'You can return to the menu and try again.')
        Pause-SysCtrl
        return
    }
    if (-not $PowerAction -and -not $OwnNavigation) { Pause-SysCtrl }
}

function Start-SysCtrl {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal $identity
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host ('Requesting administrator access for {0}...' -f $script:AppName)
        $sourcePath = if ($env:SYSCTRL_SCRIPT) { $env:SYSCTRL_SCRIPT } else { $PSCommandPath }
        if ([string]::IsNullOrWhiteSpace($sourcePath)) { throw 'Run SYS CTRL.bat from the project folder.' }
        $escapedPath = $sourcePath.Replace("'", "''")
        $bootstrap = '$env:SYSCTRL_SCRIPT = ''' + $escapedPath + '''; $env:SYSCTRL_ELEVATED = ''1''; $ErrorActionPreference = ''Stop''; & ([scriptblock]::Create([IO.File]::ReadAllText($env:SYSCTRL_SCRIPT, [Text.Encoding]::UTF8)))'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($bootstrap))
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + $encoded) -ErrorAction Stop
        return
    }

    if ([Console]::IsInputRedirected) { throw 'Run SYS CTRL in an interactive terminal window.' }
    $originalForeground = $Host.UI.RawUI.ForegroundColor
    $originalBackground = $Host.UI.RawUI.BackgroundColor
    $originalTitle = $Host.UI.RawUI.WindowTitle
    $originalCursor = [Console]::CursorVisible
    try {
        Initialize-TerminalTheme
        Repair-InterruptedSysCtrlUpdate
        if (-not $script:RelaunchRequested) {
            Show-BootSequence
            if ($script:UpdateNotice) {
                Show-ModulePanel -Title 'SYS CTRL UPDATE / COMPLETE' -Lines @(
                    ('[+] ' + $script:UpdateNotice),
                    'The installed version is ready. Opening the main menu...'
                )
                Invoke-AnimationFrames -DurationMs 1800 -Render { param($progress) Update-TerminalAnimation }
            }
        }
        $running = -not $script:RelaunchRequested
        while ($running) {
            Show-MainMenu
            $choice = Read-MainMenuChoice
            switch ($choice) {
                'UPDATE' { Invoke-SysCtrlSelfUpdate }
                '1' { Invoke-SysCtrlModule -Name 'TEMP SWEEP' -Action { Invoke-TempSweep } }
                '2' { Invoke-SysCtrlModule -Name 'SPACE HUNTER' -Action { Invoke-SpaceHunter } -OwnNavigation }
                '3' { Invoke-SysCtrlModule -Name 'WINDOWS REPAIR' -Action { Invoke-WindowsRepair } }
                '4' { Invoke-SysCtrlModule -Name 'APP UPDATE RUN' -Action { Invoke-AppUpdateRun } }
                '5' { Invoke-SysCtrlModule -Name 'SHUT DOWN' -Action { Invoke-Shutdown } -PowerAction }
                '6' { Invoke-SysCtrlModule -Name 'RESTART' -Action { Invoke-Restart } -PowerAction }
                '7' { Invoke-SysCtrlModule -Name 'BIOS / UEFI' -Action { Invoke-FirmwareRestart } -PowerAction }
                '0' { Show-PageTransition -Text 'CLOSING SYS CTRL'; $running = $false }
            }
            if ($script:PowerRequested -or $script:RelaunchRequested) { $running = $false }
        }
    } finally {
        if ($null -ne $script:UpdateRequest) {
            $pendingStage = $script:UpdateRequest.Stage
            try { $script:UpdateRequest.Worker.Stop() } catch { }
            $script:UpdateRequest.Worker.Dispose()
            $script:UpdateRequest = $null
            Remove-UpdateStage -Path $pendingStage
        }
        if ($null -ne $script:UpdateStatus -and $script:UpdateStatus.State -eq 'Ready') { Remove-UpdateStage -Path $script:UpdateStatus.Package.Stage }
        if ($script:UseAnsi) { [Console]::Write(([string][char]27 + '[0m')) }
        $Host.UI.RawUI.ForegroundColor = $originalForeground
        $Host.UI.RawUI.BackgroundColor = $originalBackground
        $Host.UI.RawUI.WindowTitle = $originalTitle
        [Console]::CursorVisible = $originalCursor
        if ($null -ne $script:OriginalConsoleMode) { [SysCtrl.TerminalMode]::Restore($script:OriginalConsoleMode) }
    }
    if ($script:RelaunchRequested) {
        $sourcePath = Join-Path $script:SourceDirectory 'SystemControl.ps1'
        $escapedPath = $sourcePath.Replace("'", "''")
        $bootstrap = '$env:SYSCTRL_SCRIPT = ''' + $escapedPath + '''; $env:SYSCTRL_ELEVATED = ''1''; $ErrorActionPreference = ''Stop''; & ([scriptblock]::Create([IO.File]::ReadAllText($env:SYSCTRL_SCRIPT, [Text.Encoding]::UTF8)))'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($bootstrap))
        $process = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + $encoded) -NoNewWindow -Wait -PassThru -ErrorAction Stop
        if ($process.ExitCode -ne 0) { throw 'The updated version could not start. Reopen SYS CTRL.bat to run update recovery.' }
    }
}

try {
    Start-SysCtrl
} catch {
    Write-TerminalText -Text ('SYS CTRL: ' + $_.Exception.Message) -Color Red
    if ($env:SYSCTRL_ELEVATED -eq '1' -and -not [Console]::IsInputRedirected) {
        [void](Read-Host 'PRESS ENTER TO CLOSE')
    }
    exit 1
}
