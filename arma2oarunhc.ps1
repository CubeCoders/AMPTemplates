# Arguments: [number_clients] [server_binding] [server_port] "<server_password>" "<mod_list>" "<hc_parameters_file>"

# Exit straight away if no headless clients are to be run
$count = 0
if (-not [int]::TryParse("$($args[0])", [ref]$count) -or $count -le 0) { exit 0 }
$port = [int]$args[2]

# Wait up to 3 minutes for the server to start listening; exit if it doesn't
$serverStarted = $false
for ($i = 1; $i -le 180; $i++) {
  if (Get-NetUDPEndpoint -LocalPort $port -ErrorAction SilentlyContinue) {
    $serverStarted = $true
    break
  }
  Start-Sleep -Seconds 1
}
if (-not $serverStarted) { exit 0 }

$connect = if ($args[1] -eq "0.0.0.0") { "127.0.0.1" } else { $args[1] }
$parfile = if ($args.Length -ge 6) { "$($args[5])" } else { "" }

Set-Location "$PSScriptRoot\arma2oa\33935"
$clients = @()
for ($i = 1; $i -le $count; $i++) {
  $clientArgs = @("-client", "-nosplash", "-nosound", "-name=HC$i", "-profiles=A2OAHC", "-connect=$connect", "-port=$port", "`"-password=$($args[3])`"", "`"-mod=$($args[4])`"")
  if ($parfile -ne "") { $clientArgs += "`"-par=$parfile`"" }
  $hcProcess = Start-Process -FilePath ".\ArmA2OA.exe" -ArgumentList $clientArgs -WindowStyle Hidden -PassThru
  $clients += $hcProcess.Id
}

# Stop the headless clients when the server stops
while ($true) {
  if (-not (Get-NetUDPEndpoint -LocalPort $port -ErrorAction SilentlyContinue)) {
    foreach ($processId in $clients) {
      Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
    }
    exit 0
  }
  Start-Sleep -Seconds 1
}
