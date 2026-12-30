# WSL disk space cleanup - small GUI
# Procedure based on: https://helgeklein.com/blog/wsl-disk-space-cleanup/
# Deliberately runs without admin rights: only diskpart is elevated via UAC.
# This keeps HKCU (the list of distributions) correct even with a separate admin account.

$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Title      = 'WSL Disk Space Cleanup'
$script:WorkDir    = Join-Path $env:TEMP ('WslCleanup_' + [guid]::NewGuid().ToString('N'))
$script:Queue      = New-Object System.Collections.Queue
$script:Step       = $null      # current step
$script:Process    = $null
$script:Transcript = ''
$script:OnSuccess  = $null
$script:Target     = $null      # distribution of the current action
$script:SizeBefore = 0
[void](New-Item -ItemType Directory -Path $script:WorkDir)

# ---------------------------------------------------------------- Helpers

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f ($Bytes / 1MB)
}

function Get-FileSize([string]$Path) {
    if ($Path -and (Test-Path -LiteralPath $Path)) { return (Get-Item -LiteralPath $Path -Force).Length }
    return 0
}

function Get-WslDistro {
    $root = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    if (-not (Test-Path $root)) { return }
    foreach ($key in Get-ChildItem $root) {
        $name = $key.GetValue('DistributionName')
        $base = $key.GetValue('BasePath')
        if (-not $name -or -not $base) { continue }
        $file = $key.GetValue('VhdFileName')
        if (-not $file) { $file = 'ext4.vhdx' }
        $vhd = Join-Path ($base -replace '^\\\\\?\\', '') $file
        [pscustomobject]@{
            Name    = $name
            Version = $key.GetValue('Version')
            Vhd     = $vhd
            Size    = Get-FileSize $vhd
        }
    }
}

function Show-Info([string]$Text, [string]$Icon = 'Information') {
    [void][System.Windows.Forms.MessageBox]::Show($form, $Text, $script:Title, 'OK', $Icon)
}

function Confirm-Action([string]$Text) {
    $answer = [System.Windows.Forms.MessageBox]::Show($form, $Text, $script:Title, 'YesNo', 'Warning', 'Button2')
    return $answer -eq 'Yes'
}

function Get-SelectedDistro {
    if ($list.SelectedItems.Count -eq 0) {
        Show-Info 'Please select a distribution first.'
        return
    }
    return $list.SelectedItems[0].Tag
}

function Get-ShutdownWarning {
    $running = @(& wsl.exe --list --running --quiet 2>$null | Where-Object { $_ -and $LASTEXITCODE -eq 0 })
    $text = 'This shuts down WSL completely (all distributions, including Docker Desktop). Unsaved work in WSL will be lost.'
    if ($running.Count) { $text += "`n`nCurrently running: " + ($running -join ', ') }
    return $text
}

# Programs that keep a WSL connection open and restart WSL right after a shutdown.
function Get-WslClient {
    $all = @(Get-CimInstance Win32_Process)
    $names = @{}
    foreach ($p in $all) { $names[[int]$p.ProcessId] = $p.Name }
    $found = foreach ($p in $all) {
        if ($p.Name -eq 'Code.exe' -and $p.CommandLine -match 'wslDaemon\.js') { 'VS Code (WSL extension)' }
        elseif ($p.Name -eq 'Docker Desktop.exe') { 'Docker Desktop' }
        elseif ($p.Name -eq 'wsl.exe') {
            $parent = $names[[int]$p.ParentProcessId]
            if ($parent -eq 'Code.exe') { 'VS Code (WSL extension)' }
            elseif ($parent -eq 'wsl.exe') { }   # child process, its parent is already listed
            elseif ($parent) { "wsl.exe, started by $parent" }
            else { 'wsl.exe' }
        }
    }
    return $found | Sort-Object -Unique
}

function Confirm-NoWslClient {
    while ($true) {
        $clients = @(Get-WslClient)
        if (-not $clients.Count) { return $true }
        $text = "These programs are using WSL and may restart it immediately, which locks the VHDX:`n`n- " + ($clients -join "`n- ") +
                "`n`nPlease close them completely (all windows), then choose Retry. Ignore continues anyway."
        $answer = [System.Windows.Forms.MessageBox]::Show($form, $text, $script:Title, 'AbortRetryIgnore', 'Warning', 'Button2')
        if ($answer -eq 'Ignore') { return $true }
        if ($answer -ne 'Retry') { return $false }
    }
}

# ---------------------------------------------------------------- Log

function Read-StepLog {
    if (-not $script:Step) { return '' }
    $text = ''
    foreach ($file in $script:Step.Logs) {
        if (-not (Test-Path -LiteralPath $file)) { continue }
        try {
            $stream = New-Object System.IO.FileStream($file, 'Open', 'Read', 'ReadWrite')
            $reader = New-Object System.IO.StreamReader($stream, $script:Step.Encoding)
            try { $text += $reader.ReadToEnd() } finally { $reader.Dispose() }
        } catch [System.IO.IOException] { }   # file briefly locked, retry on next tick
    }
    # Reduce progress lines (CR only) to their latest state
    $lines = ($text -replace "`r+`n", "`n") -split "`n" | ForEach-Object { ($_.TrimEnd("`r") -split "`r")[-1].TrimEnd() }
    return ($lines | Where-Object { $_ }) -join "`r`n"
}

function Update-Log([string]$Current = '') {
    $text = $script:Transcript + $Current
    if ($log.Text -ne $text) {
        $log.Text = $text
        $log.SelectionStart = $log.TextLength
        $log.ScrollToCaret()
    }
}

function Add-Log([string]$Text) {
    $script:Transcript += $Text + "`r`n"
    Update-Log
}

# ---------------------------------------------------------------- Running steps

function New-Step([string]$Name, [string]$File, [string]$Arguments) {
    $id = [guid]::NewGuid().ToString('N')
    [pscustomobject]@{
        Name = $Name; File = $File; Arguments = $Arguments; Elevated = $false
        Encoding = [System.Text.Encoding]::UTF8
        Logs = @((Join-Path $script:WorkDir "$id.out"), (Join-Path $script:WorkDir "$id.err"))
    }
}

function New-CompactStep([string]$Vhd) {
    # diskpart aborts a script on the first error. To avoid leaving the VHDX
    # attached in that case, it is detached separately on failure.
    $main   = Join-Path $script:WorkDir 'compact.txt'
    $detach = Join-Path $script:WorkDir 'detach.txt'
    $encoding = 'ASCII'
    if ($Vhd -match '[^\x00-\x7F]') { $encoding = 'Unicode' }
    "select vdisk file=`"$Vhd`"", 'attach vdisk readonly', 'compact vdisk', 'detach vdisk', 'exit' |
        Set-Content -LiteralPath $main -Encoding $encoding
    "select vdisk file=`"$Vhd`"", 'detach vdisk', 'exit' |
        Set-Content -LiteralPath $detach -Encoding $encoding

    $step = New-Step 'Compact VHDX (diskpart)' "$env:SystemRoot\System32\cmd.exe" ''
    $out = $step.Logs[0]
    $dp  = "$env:SystemRoot\System32\diskpart.exe"
    $wsl = "$env:SystemRoot\System32\wsl.exe"
    # Shut down again right before diskpart: WSL may have been restarted during the UAC prompt.
    $step.Arguments = "/d /s /c `"`"$wsl`" --shutdown > nul 2>&1 & `"$dp`" /s `"$main`" > `"$out`" 2>&1 || (`"$dp`" /s `"$detach`" > nul 2>&1 & exit 1)`""
    $step.Elevated  = $true
    $step.Encoding  = [System.Text.Encoding]::GetEncoding([cultureinfo]::CurrentCulture.TextInfo.OEMCodePage)
    return $step
}

function Set-Busy([bool]$Busy) {
    $actions.Enabled = -not $Busy
    $list.Enabled    = -not $Busy
    $refresh.Enabled = -not $Busy
    $progress.Visible = $Busy
}

function Start-Steps([object[]]$Steps, [scriptblock]$OnSuccess) {
    $script:Queue.Clear()
    foreach ($s in $Steps) { $script:Queue.Enqueue($s) }
    $script:OnSuccess = $OnSuccess
    Set-Busy $true
    Start-NextStep
}

function Start-NextStep {
    $script:Step = $script:Queue.Dequeue()
    Add-Log "[$(Get-Date -Format 'HH:mm:ss')] $($script:Step.Name) ..."
    $params = @{ FilePath = $script:Step.File; ArgumentList = $script:Step.Arguments; PassThru = $true; WindowStyle = 'Hidden' }
    if ($script:Step.Elevated) {
        $params.Verb = 'RunAs'
    } else {
        $params.RedirectStandardOutput = $script:Step.Logs[0]
        $params.RedirectStandardError  = $script:Step.Logs[1]
    }
    try {
        $script:Process = Start-Process @params
        [void]$script:Process.Handle   # otherwise PowerShell 5.1 returns no ExitCode
        $timer.Start()
    } catch {
        Stop-Steps "Could not be started: $($_.Exception.Message)"
    }
}

function Stop-Steps([string]$ErrorText) {
    $timer.Stop()
    $script:Queue.Clear()
    $script:Step = $null
    $script:Process = $null
    if ($ErrorText) {
        Add-Log "ERROR: $ErrorText`r`n"
    } elseif ($script:OnSuccess) {
        & $script:OnSuccess
    }
    Update-DistroList
    Set-Busy $false
    if ($ErrorText) { Show-Info "$ErrorText`n`nSee the log for details." 'Error' }
}

function Update-Step {
    if (-not $script:Process.HasExited) {
        Update-Log (Read-StepLog)
        return
    }
    $timer.Stop()
    $output = Read-StepLog
    if ($output) { Add-Log $output }
    $code = $script:Process.ExitCode
    if ($code -ne 0) {
        $message = "'$($script:Step.Name)' failed (exit code $code)."
        if ($script:Step.Elevated -and (& wsl.exe --list --running --quiet 2>$null) -and $LASTEXITCODE -eq 0) {
            $message += " WSL is running again: another program restarted it and locked the VHDX. Close programs that use WSL (e.g. VS Code) and try again."
        }
        Stop-Steps $message
    } elseif ($script:Queue.Count) {
        Start-NextStep
    } else {
        Stop-Steps
    }
}

# ---------------------------------------------------------------- Actions

function Update-DistroList {
    $selected = $null
    if ($list.SelectedItems.Count) { $selected = $list.SelectedItems[0].Text }
    $list.Items.Clear()
    foreach ($d in @(Get-WslDistro)) {
        $item = New-Object System.Windows.Forms.ListViewItem($d.Name)
        [void]$item.SubItems.Add([string]$d.Version)
        [void]$item.SubItems.Add((Format-Size $d.Size))
        [void]$item.SubItems.Add($d.Vhd)
        $item.Tag = $d
        [void]$list.Items.Add($item)
        if ($d.Name -eq $selected) { $item.Selected = $true }
    }
    if ($list.Items.Count -and -not $list.SelectedItems.Count) { $list.Items[0].Selected = $true }
}

function Invoke-Analyze {
    $d = Get-SelectedDistro
    if (-not $d) { return }
    # --exec bypasses the login shell, so nothing is evaluated twice
    $sh = 'if command -v ncdu >/dev/null; then exec ncdu ~; fi; ' +
          'echo ncdu is not installed, showing a simple du summary instead:; echo; ' +
          'du -xh --max-depth=3 ~ 2>/dev/null | sort -rh | head -n 30; echo; echo Press Enter to close; read _'
    # Run via cmd so the window stays open on errors.
    # Do not quote the distribution name: wsl.exe takes the quotes literally.
    Start-Process "$env:SystemRoot\System32\cmd.exe" -ArgumentList "/d /s /c `"wsl.exe -d $($d.Name) --cd ~ --exec sh -c `"$sh`" || pause`""
}

function Invoke-DockerPrune {
    $d = Get-SelectedDistro
    if (-not $d) { return }
    $text = "Clean up Docker in '$($d.Name)'?`n`nThis deletes ALL stopped containers, all images not used by a running container, " +
            'unused networks and the build cache. This cannot be undone.'
    if (-not (Confirm-Action $text)) { return }
    Start-Steps @(
        New-Step 'docker system prune -a' 'wsl.exe' "-d $($d.Name) -u root --exec docker system prune -a -f"
    ) { Add-Log "Done. Now shrink the VHDX to free up the space in Windows.`r`n" }
}

function Invoke-Compact {
    $d = Get-SelectedDistro
    if (-not $d) { return }
    if ($d.Version -ne 2 -or -not $d.Size) { Show-Info 'No VHDX was found for this distribution (WSL 2 only).' 'Warning'; return }
    $text = "Shrink the VHDX of '$($d.Name)'?`n`n$(Get-ShutdownWarning)`n`nWindows will then ask for admin rights for diskpart."
    if (-not (Confirm-Action $text)) { return }
    if (-not (Confirm-NoWslClient)) { return }
    $script:Target = $d
    $script:SizeBefore = Get-FileSize $d.Vhd
    Start-Steps @(
        (New-Step 'wsl --shutdown' 'wsl.exe' '--shutdown'),
        (New-CompactStep $d.Vhd)
    ) {
        $after = Get-FileSize $script:Target.Vhd
        Add-Log ("Done: {0} -> {1} (freed: {2})`r`n" -f (Format-Size $script:SizeBefore), (Format-Size $after),
            (Format-Size ([math]::Max(0, $script:SizeBefore - $after))))
    }
}

function Select-MoveTarget {
    $d = Get-SelectedDistro
    if (-not $d) { return }
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = "Parent folder. '$($d.Name)' will be created inside it."
    if ($dialog.ShowDialog($form) -eq 'OK') { $moveTarget.Text = Join-Path $dialog.SelectedPath $d.Name }
    $dialog.Dispose()
}

function Invoke-Move {
    $d = Get-SelectedDistro
    if (-not $d) { return }
    if ($d.Version -ne 2 -or -not $d.Size) { Show-Info 'No VHDX was found for this distribution (WSL 2 only).' 'Warning'; return }
    $target = $moveTarget.Text.Trim().Trim('"').TrimEnd('\')
    if ($target -notmatch '^[A-Za-z]:\\[^<>:"/|?*]+$') { Show-Info 'Please enter a full target folder path, e.g. D:\WSL\Ubuntu.' 'Warning'; return }

    $drive = New-Object System.IO.DriveInfo($target.Substring(0, 1))
    if (-not $drive.IsReady) { Show-Info "Drive $($drive.Name) is not available." 'Warning'; return }
    if ($target[0] -ne $d.Vhd[0] -and $drive.AvailableFreeSpace -lt $d.Size) {
        Show-Info "Not enough space on $($drive.Name): $(Format-Size $d.Size) required, available: $(Format-Size $drive.AvailableFreeSpace)." 'Warning'
        return
    }
    if ((Test-Path -LiteralPath $target) -and
        (-not (Test-Path -LiteralPath $target -PathType Container) -or (Get-ChildItem -LiteralPath $target -Force | Select-Object -First 1))) {
        Show-Info 'The target folder must be empty or not exist yet.' 'Warning'
        return
    }
    if (-not (Confirm-Action "Move '$($d.Name)' ($(Format-Size $d.Size)) to:`n$target`n`n$(Get-ShutdownWarning)")) { return }
    if (-not (Confirm-NoWslClient)) { return }

    # Quote only if the path contains spaces, see Invoke-Analyze
    $targetArg = $target
    if ($target -match '\s') { $targetArg = "`"$target`"" }
    try { [void][System.IO.Directory]::CreateDirectory($target) }
    catch { Show-Info "Could not create the target folder: $($_.Exception.Message)" 'Error'; return }
    Start-Steps @(
        (New-Step 'wsl --shutdown' 'wsl.exe' '--shutdown'),
        (New-Step "wsl --manage $($d.Name) --move" 'wsl.exe' "--manage $($d.Name) --move $targetArg")
    ) { Add-Log "Done. The distribution is now at the new location.`r`n" }
}

# ---------------------------------------------------------------- User interface

$form = New-Object System.Windows.Forms.Form
$form.Text = $script:Title
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.ClientSize = New-Object System.Drawing.Size(860, 600)
$form.MinimumSize = New-Object System.Drawing.Size(720, 520)
$form.StartPosition = 'CenterScreen'

$layout = New-Object System.Windows.Forms.TableLayoutPanel
$layout.Dock = 'Fill'
$layout.Padding = New-Object System.Windows.Forms.Padding(10)
$layout.ColumnCount = 1
$layout.RowCount = 4
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 130)))
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 36)))
$form.Controls.Add($layout)

$list = New-Object System.Windows.Forms.ListView
$list.Dock = 'Fill'
$list.View = 'Details'
$list.FullRowSelect = $true
$list.MultiSelect = $false
$list.HideSelection = $false
[void]$list.Columns.Add('Distribution', 150)
[void]$list.Columns.Add('WSL', 45)
[void]$list.Columns.Add('VHDX size', 90, 'Right')
[void]$list.Columns.Add('File', 530)
$layout.Controls.Add($list, 0, 0)

$actions = New-Object System.Windows.Forms.TableLayoutPanel
$actions.Dock = 'Fill'
$actions.AutoSize = $true
$actions.ColumnCount = 3
[void]$actions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 210)))
[void]$actions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
[void]$actions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Absolute', 110)))
$layout.Controls.Add($actions, 0, 1)

function Add-ActionButton([int]$Row, [string]$Text, [scriptblock]$OnClick) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.Dock = 'Fill'
    $button.Height = 30
    $button.TextAlign = 'MiddleLeft'
    $button.Add_Click($OnClick)
    $actions.Controls.Add($button, 0, $Row)
}

function Add-ActionText([int]$Row, [string]$Text) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Dock = 'Fill'
    $label.TextAlign = 'MiddleLeft'
    $actions.Controls.Add($label, 1, $Row)
    $actions.SetColumnSpan($label, 2)
}

Add-ActionButton 0 '1. Find large folders' { Invoke-Analyze }
Add-ActionText   0 'Opens ncdu in the home directory of the distribution (falls back to du).'
Add-ActionButton 1 '2. Clean up Docker ...' { Invoke-DockerPrune }
Add-ActionText   1 'docker system prune -a, only if Docker runs inside this distribution.'
Add-ActionButton 2 '3. Shrink VHDX ...' { Invoke-Compact }
Add-ActionText   2 'Shuts down WSL and compacts the file with diskpart (admin rights).'
Add-ActionButton 3 'Optional: Move ...' { Invoke-Move }

$moveTarget = New-Object System.Windows.Forms.TextBox
$moveTarget.Anchor = 'Left, Right'
$actions.Controls.Add($moveTarget, 1, 3)

$browse = New-Object System.Windows.Forms.Button
$browse.Text = 'Target folder ...'
$browse.Dock = 'Fill'
$browse.Add_Click({ Select-MoveTarget })
$actions.Controls.Add($browse, 2, 3)

$log = New-Object System.Windows.Forms.TextBox
$log.Dock = 'Fill'
$log.Multiline = $true
$log.ReadOnly = $true
$log.ScrollBars = 'Vertical'
$log.BackColor = [System.Drawing.SystemColors]::Window
$log.Font = New-Object System.Drawing.Font('Consolas', 9)
$layout.Controls.Add($log, 0, 2)

$bottom = New-Object System.Windows.Forms.Panel
$bottom.Dock = 'Fill'
$layout.Controls.Add($bottom, 0, 3)

$refresh = New-Object System.Windows.Forms.Button
$refresh.Text = 'Refresh'
$refresh.Dock = 'Left'
$refresh.Width = 110
$refresh.Add_Click({ Update-DistroList })
$bottom.Controls.Add($refresh)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Style = 'Marquee'
$progress.Dock = 'Right'
$progress.Width = 200
$progress.Visible = $false
$bottom.Controls.Add($progress)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 400
$timer.Add_Tick({ Update-Step })

$form.Add_FormClosing({
    param($sender, $e)
    if ($script:Step) {
        $e.Cancel = $true
        Show-Info 'An operation is still running. Please wait until it has finished.' 'Warning'
    }
})

Update-DistroList
if (-not $list.Items.Count) { Add-Log 'No WSL distributions found for this user.' }

try {
    [void]$form.ShowDialog()
} finally {
    $timer.Dispose()
    $form.Dispose()
    Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
