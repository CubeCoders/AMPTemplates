# Starts the Trackmania server on Windows and copies its console log to stdout.
# On Windows the server writes its console to Logs\ConsoleLog.<pid>.txt instead of stdout,
# so AMP can't see it otherwise. All arguments are passed to TrackmaniaServer.exe.
$ErrorActionPreference = 'Stop'
$serverDir = $PSScriptRoot
$exe = Join-Path $serverDir 'TrackmaniaServer.exe'

function Say([string]$text) { [Console]::Out.WriteLine($text); [Console]::Out.Flush() }

# Re-quote arguments that contain spaces.
$argLine = ($args | Where-Object { "$_" -ne '' } | ForEach-Object {
    $a = "$_"
    if ($a -match '\s' -and $a -notmatch '^".*"$') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
}) -join ' '

# The server gets its own stdin so the quit command below always reaches this script.
$psi = New-Object Diagnostics.ProcessStartInfo($exe, $argLine)
$psi.WorkingDirectory = $serverDir
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$server = [Diagnostics.Process]::Start($psi)
$logFile = Join-Path $serverDir ("Logs\ConsoleLog.{0}.txt" -f $server.Id)
$reader = $null

function Copy-Log {
    if (-not $script:reader -and (Test-Path -LiteralPath $logFile)) {
        $stream = New-Object IO.FileStream($logFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        $script:reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
    }
    if ($script:reader) {
        while ($null -ne ($line = $script:reader.ReadLine())) {
            # Drop the "[yyyy/MM/dd HH:mm:ss] " prefix so lines match the Linux console.
            Say ($line -replace '^\[\d{4}/\d\d/\d\d \d\d:\d\d:\d\d\] ', '')
        }
    }
}

# AMP stops the server by sending "quit" on stdin. Console.In blocks, so read the raw stdin stream.
$stdin = New-Object IO.StreamReader([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
$pending = $stdin.ReadLineAsync()
$exitCode = 0
try {
    while (-not $server.HasExited) {
        Copy-Log
        if ($pending.IsCompleted) {
            $cmd = $pending.Result
            if ($null -eq $cmd -or $cmd.Trim() -match '^/?(quit|stop|exit)$') { break }
            if ($cmd.Trim()) { Say "Only 'quit' is supported here. Use XML-RPC (a server controller) for server commands." }
            $pending = $stdin.ReadLineAsync()
        }
        Start-Sleep -Milliseconds 250
    }
    if ($server.HasExited) { $exitCode = $server.ExitCode }
}
finally {
    if (-not $server.HasExited) {
        Say "Stopping Trackmania server..."
        # The Windows server has no console or window to close, and keeps nothing in memory that needs saving.
        Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue
        [void]$server.WaitForExit(10000)
        Say "Trackmania server stopped."
    }
    Copy-Log
    if ($reader) { $reader.Dispose() }
}
exit $exitCode