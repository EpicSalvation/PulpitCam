# Proc.psm1 -- the one safe way this app runs an outside program (ffmpeg, ffprobe).
#
# WHY IT EXISTS: Windows PowerShell 5.1 (the version every church PC has) starts a program
# from ONE command-line string, not a list of arguments. If a folder is called
# "OneDrive - First Church" and we do not quote it, ffmpeg sees three separate words and
# fails. Church PCs are full of folders and user names with spaces and accents, so quoting
# has to be done correctly in exactly one place. That place is here.
#
# It also gives the camera check a hard time limit: a program that hangs (a camera that
# accepts a connection and then says nothing) is killed instead of freezing the window.

function ConvertTo-ArgumentString {
    <#
    .SYNOPSIS
        Joins arguments into one Windows command-line string, quoting where needed.
    .DESCRIPTION
        Follows the rules Windows programs use to split a command line back into arguments:
        an argument containing a space or a quote is wrapped in double quotes, embedded
        quotes become \", and backslashes that sit right before a quote (or the closing
        quote) are doubled so they are not mistaken for an escape. Empty arguments become "".
        Plain arguments are left exactly as they are, so simple commands stay readable in logs.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$Arguments)

    $parts = foreach ($arg in $Arguments) {
        if ($arg.Length -gt 0 -and $arg -notmatch '[\s"]') { $arg; continue }   # nothing to protect

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('"')
        $backslashes = 0
        foreach ($ch in $arg.ToCharArray()) {
            if ($ch -eq '\') { $backslashes++; continue }
            if ($ch -eq '"') {
                # Backslashes before a quote must be doubled, and the quote itself escaped.
                [void]$sb.Append('\', ($backslashes * 2 + 1)); [void]$sb.Append('"')
            }
            else {
                [void]$sb.Append('\', $backslashes); [void]$sb.Append($ch)
            }
            $backslashes = 0
        }
        # Backslashes at the very end would escape our closing quote, so double them.
        [void]$sb.Append('\', ($backslashes * 2)); [void]$sb.Append('"')
        $sb.ToString()
    }
    return ($parts -join ' ')
}

function Invoke-Tool {
    <#
    .SYNOPSIS
        Runs a program, waits up to a time limit, and returns its output and exit code.
    .DESCRIPTION
        Output is read on background tasks while we wait; if we only read after the program
        exits, a program that prints a lot fills its pipe, blocks, and never exits (a classic
        deadlock). A program still running at the time limit is killed and the result has
        TimedOut = $true. This is for short checks, not for the long-running recording
        process, which Recorder.psm1 manages itself.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 30
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Path
    $psi.Arguments = if ($Arguments.Count -gt 0) { ConvertTo-ArgumentString -Arguments $Arguments } else { '' }
    $psi.UseShellExecute = $false          # required to redirect output
    $psi.CreateNoWindow = $true            # no black console window flashing in front of a volunteer
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = $false
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        $timedOut = $true
        try { $proc.Kill() } catch { }      # it may have exited in the instant since the check
        [void]$proc.WaitForExit(5000)
    }
    # Give the readers a moment to drain whatever was written before the end.
    [void][System.Threading.Tasks.Task]::WaitAll(@($outTask, $errTask), 3000)

    $result = [pscustomobject]@{
        ExitCode = if ($timedOut) { -1 } else { $proc.ExitCode }
        StdOut   = if ($outTask.IsCompleted) { $outTask.Result } else { '' }
        StdErr   = if ($errTask.IsCompleted) { $errTask.Result } else { '' }
        TimedOut = $timedOut
    }
    $proc.Dispose()
    return $result
}

Export-ModuleMember -Function ConvertTo-ArgumentString, Invoke-Tool
