# SYS CTRL

SYS CTRL is a Windows terminal multitool for temporary-file cleanup, storage inspection, Windows repairs, app updates, and power controls. A numbered command menu keeps the tools in one place.

Version: 2.1.0

## Requirements

- Windows 10 or Windows 11
- Windows PowerShell 5.1
- Administrator approval when SYS CTRL starts
- Internet access for SYS CTRL updates and WinGet updates
- WinGet for App Update Run

## Installation and launch

1. Download or clone the repository.
2. Keep `SYS CTRL.bat` and `SystemControl.ps1` in the same folder.
3. Run `SYS CTRL.bat`.
4. Approve the administrator prompt.

The batch file starts the PowerShell interface with UTF-8 support, allowing the terminal artwork to display correctly.

Choose a tool number and press Enter. Backspace changes the selection; `0` followed by Enter exits. Completed reports stay open until Enter or Escape. Left/Right or Page Up/Page Down browse long reports.

The menu uses a cyan ASCII banner on a pure black background. Cyan marks commands, green shows sizes and progress, yellow marks power controls and warnings, and red shows errors. The numbered maintenance and power groups use plain text selection markers.

Startup and storage lists print into place line by line. Navigation uses a short typed status line and an ASCII loader. Running operations use rotating text indicators and progress bars; the prompt has a blinking cursor.

Wide terminals show the command groups side by side. Narrow terminals stack them and use a smaller banner. Menus and report pages redraw when the window changes size, and SYS CTRL keeps your existing terminal font and zoom. Operation pages give the available width to results. DISM, SFC, and WinGet use scrolling command output, which stays available in terminal history. Other console hosts fall back to standard Windows colors.

## Included modules

| Key | Module | Purpose |
| --- | --- | --- |
| 1 | Temp Sweep | Clears user and Windows temporary folders. Shows file counts, bytes removed, empty folders removed, skipped-file reasons, and elapsed time. |
| 2 | Space Hunter | Scans a drive you choose, then lets you inspect folders, large files, file types, drive usage, and scan exclusions. |
| 3 | Windows Repair | Runs DISM RestoreHealth followed by SFC /scannow. Keeps command output and shows durations, result codes, restart requirements, and log paths. |
| 4 | App Update Run | Lists available WinGet upgrades and asks for `Y` or `N` before updating. Distinguishes package failures, source problems, no updates, and restart requirements. |
| 5 | Shut Down | Opens the Windows Slide to Shut Down screen. |
| 6 | Restart | Restarts Windows after a five-second countdown. Escape cancels before the restart is requested. |
| 7 | BIOS / UEFI | Checks that Windows is booted in UEFI mode, then requests a firmware restart with the same cancellable countdown. |
| 0 | Exit | Closes SYS CTRL. |

## Space Hunter

Choose a drive letter and press Enter. The drive picker shows readable volumes, their labels, file systems, capacities, and free space. Press F5 to refresh it or Escape to return to the main menu.

The scan includes hidden and system entries where Windows grants access. It runs in the background while the terminal displays file and folder counts, accumulated size, elapsed time, and the current folder. Escape requests a stop and keeps the partial results.

Results start at the drive root. Subfolders appear as numbered rows, sorted by size. Columns show names, sizes, percentage shares, and file and directory counts as the terminal width allows. Enter a row number to open that folder. A leading `*` marks partial folder totals; `~` marks a shortened table value. Summary keeps the full current path, direct file totals, largest file, and scan coverage details.

Commands remain visible below the list. Left/Right or Page Up/Page Down browse the current results, and columns adjust when you resize the terminal. Large folder lists are grouped into sets of 25; `N` and `P` switch sets. The largest-file view keeps full paths and modification dates beneath each row.

| Command | View or action |
| --- | --- |
| S | Drive summary and current-folder details, including the full path, direct file totals, largest file, and scan coverage. |
| F | The 50 largest scanned files, including full paths, sizes, and modification dates. |
| T | The 50 largest file types by total size, with file counts and percentage shares. |
| I | Counts of unreadable entries and excluded links or cloud placeholders, with example errors. |
| B | Return to the folder view or move to the parent folder. |
| R or F5 | Rescan the selected drive. |
| D | Choose another drive. |
| 0 or Escape | Return to the main menu. |

Commands require Enter except Escape, F5, and report paging keys. Left/Right and Page Up/Page Down browse long reports.

Space Hunter reads file metadata. It does not open file contents, delete files, follow linked folders or mounted volumes, or download cloud placeholders. Reported sizes are logical file lengths rather than allocated disk space. Hard links, compression, sparse files, changing files, and inaccessible folders can make the totals differ from Windows drive usage. Partial scans and access limits are marked in the results.

## Updates

SYS CTRL checks the latest published [GitHub release](https://github.com/SuCH-CHAoS/SYS-CTRL/releases/latest) in the background when it starts. When a newer version is available, it downloads the release package, verifies its SHA-256 digest, checks the included PowerShell source and version, then installs it at the main menu. It waits for a running maintenance operation to finish first.

After installation, SYS CTRL restarts in the same terminal and displays “downloaded and installed successfully.” The previous launch files and README are kept in `.sysctrl-backup`. Interrupted installations are recovered on the next launch. The updater replaces only `SYS CTRL.bat`, `SystemControl.ps1`, and `README.md`; other files in the folder are preserved. It never downgrades a newer local version.

If GitHub is unavailable or a download cannot be verified, the installed copy keeps working. Close and reopen SYS CTRL to retry. Downloads require a writable installation folder. Keep SYS CTRL in its own regular folder rather than a drive root or a linked folder.

**Copies older than v2.1.0 need a one-time manual update.** Their existing checker only reports new versions. Download the ZIP from Releases and replace the two launch files to enable automatic updates. Fresh installations from v2.1.0 onward have automatic updates enabled.

## Release process

1. Update the tool version in `SystemControl.ps1` and the version above. The launcher, boot screen, and menu use that version automatically.
2. Commit the release changes.
3. Push the commit to `main`, then create and push a matching Git tag, such as `v2.1.0`.
4. The release workflow packages the two launch files and README, verifies the uploaded ZIP, and publishes a GitHub Release. Check the workflow result before announcing the release. Tags alone do not install updates; the published release must contain its matching ZIP.

## Safety notes

Temp Sweep targets temporary-file folders only. It keeps browser caches, application caches, Windows Update downloads, Delivery Optimization data, cookies, history, Prefetch, printer spools, and personal files untouched. Files that Windows or another application has locked are skipped. Windows Repair and App Update Run use Microsoft servicing tools and WinGet, so their runtime depends on the condition of the local system and available network sources.

Cleanup checks each file's location again before deletion and keeps the root Temp folders in place. System-drive free-space changes can differ from removed file sizes because Windows and other applications continue writing data during a sweep. Diagnostic output from WinGet, DISM, and SFC remains available in the terminal after a run.

A module that fails displays the error and returns control to the menu. Operation results remain in the current terminal session; SYS CTRL does not maintain an activity-history database.

Restart and firmware restart use a countdown inside SYS CTRL, followed by `shutdown.exe /r /t 0` (with `/fw` for firmware entry). They do not force-close applications. Windows may ask you to save open work. SYS CTRL does not request an automatic restart during app updates or repairs.

## Copyright

Copyright (c) 2026 SuCH CHAoS. All rights reserved.

You may download and run an unmodified copy for personal evaluation. No permission is granted to copy, modify, redistribute, or use this software beyond that purpose without prior written permission from the copyright holder.
