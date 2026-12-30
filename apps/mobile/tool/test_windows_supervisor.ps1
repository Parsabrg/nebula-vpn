<#
Runs the Windows supervisor (windows_vpn_supervisor.dart) for real, with the
pinned Xray, and checks that:
  - a config other than the one the app wrote is refused;
  - the route to the server, gone with its network, is made again;
  - other rules are taken without lifting the block or the DNS rule, and
    nothing but rules is;
  - a stop undoes everything;
  - an engine that dies is started again behind the same block, three times;
  - with the kill switch on, its block outlives a dead engine, on every
    adapter, until the app asks;
  - a session gives way to the next one, or to one that fails, with its block
    in place throughout, and lets out only what the app names;
  - what a supervisor ended outright leaves is undone by its clean-up run, and
    by the next session.
It changes this machine's routes, DNS policy and firewall for about a minute:
for CI or a throwaway machine, as administrator, in Windows PowerShell 5.1.
  powershell -ExecutionPolicy Bypass -File tool\test_windows_supervisor.ps1   (from apps\mobile)
#>
$ErrorActionPreference = 'Stop'
$fw = 'Nebula VPN kill switch'
$work = Join-Path $env:TEMP ('nebula-supervisor-test-' + [guid]::NewGuid().ToString('N'))
$runs = Join-Path $env:ProgramData 'NebulaVPN\run'
New-Item -ItemType Directory $work | Out-Null

$source = [IO.File]::ReadAllText((Resolve-Path 'lib\core\xray\windows_vpn_supervisor.dart'))
$found = [regex]::Match($source, "(?s)windowsVpnSupervisorScript = r'''(.*?)''';")
if (-not $found.Success) { throw 'no supervisor script in the Dart source' }
$script = Join-Path $work 'supervisor.ps1'
[IO.File]::WriteAllText($script, $found.Groups[1].Value)

$pins = [IO.File]::ReadAllText((Resolve-Path 'tool\vendor_windows_runtime.ps1'))
$version = [regex]::Match($pins, "xrayVersion = '([^']+)'").Groups[1].Value
$hash = [regex]::Match($pins, "xrayHash = '([^']+)'").Groups[1].Value
$zip = Join-Path $work 'xray.zip'
$ProgressPreference = 'SilentlyContinue'
$url = [regex]::Match($pins, '"(https://[^"]+/Xray-windows-64\.zip)"').Groups[1].Value.Replace('$xrayVersion', $version)
Invoke-WebRequest -UseBasicParsing $url -OutFile $zip
if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $hash) { throw 'the Xray archive is not the pinned one' }
Expand-Archive $zip (Join-Path $work 'engine')
$engine = Join-Path $work 'engine\xray.exe'

$owner = Start-Process ping.exe '-n 900 127.0.0.1' -WindowStyle Hidden -PassThru
function Literal($v) { "'" + ([string]$v).Replace("'", "''") + "'" }
function Launch([string]$Command) {
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
  Start-Process powershell.exe "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded" -WindowStyle Hidden -PassThru
}
function Until([scriptblock]$Test, [int]$Seconds) {
  $end = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $end) { if (& $Test) { return $true }; Start-Sleep -Milliseconds 250 }
  return $false
}
function Start-Session([string]$Name, [switch]$Swapped, [string]$Program = $engine, $App = $owner) {
  $state = Join-Path $work $Name
  New-Item -ItemType Directory $state | Out-Null
  $config = Join-Path $state 'xray.json'
  [IO.File]::WriteAllText($config, (@{
    log = @{ loglevel = 'warning' }
    inbounds = @(@{ tag = 'tun-in'; protocol = 'tun'; settings = @{
      name = 'Nebula'; desc = 'Nebula VPN'; mtu = 1500; gateway = @('172.19.0.1/30'); dns = @('1.1.1.1')
      autoSystemRoutingTable = @('0.0.0.0/0'); autoOutboundsInterface = 'auto' } })
    outbounds = @(@{ tag = 'proxy'; protocol = 'freedom' })
  } | ConvertTo-Json -Depth 8))
  $sha256 = (Get-FileHash $config -Algorithm SHA256).Hash
  if ($Swapped) { [IO.File]::AppendAllText($config, ' ') }
  # Only 1.1.1.1 and all DNS are blocked, so the machine keeps its own link.
  # From memory, as the app does once it has checked the file.
  $supervisor = Launch ("& ([scriptblock]::Create([IO.File]::ReadAllText($(Literal $script)))) $(Literal $Program) $(Literal (ConvertTo-Json -Compress @('run', '-c', $config))) $(Literal $state) " +
    "'192.0.2.10' '[""1.1.1.1""]' $($App.Id) 'true' 'true' '[""1.1.1.1-1.1.1.1""]' -ConfigSha256 $sha256")
  $out = Join-Path $runs $Name
  if ($Swapped -or $Program -like '*.cmd') {
    Until { Test-Path "$out\stopped" } 60 | Out-Null
    return @{ State = $state; Out = $out; Supervisor = $supervisor }
  }
  if (-not (Until { (Test-Path "$out\routes-ready") -or (Test-Path "$out\stopped") } 60) -or -not (Test-Path "$out\routes-ready")) {
    Get-ChildItem $out -ErrorAction SilentlyContinue | ForEach-Object { "--- $($_.Name)"; Get-Content $_.FullName -ErrorAction SilentlyContinue } | Out-Host
    throw "$Name did not start"
  }
  Until { Get-ScheduledTask 'Nebula VPN cleanup' -ErrorAction SilentlyContinue } 10 | Out-Null
  return @{ State = $state; Out = $out; Supervisor = $supervisor }
}
function Rules { @(Get-NetFirewallRule -Group $fw -ErrorAction SilentlyContinue) }
# What a session changes, empty when all of it is undone.
function Left {
  $left = @()
  if (Rules) { $left += 'kill switch' }
  if (Get-DnsClientNrptRule | Where-Object Comment -like 'Nebula VPN session *') { $left += 'DNS rule' }
  if (Get-Process xray -ErrorAction SilentlyContinue) { $left += 'engine' }
  if (Get-NetAdapter -IncludeHidden | Where-Object { $_.Name -eq 'Nebula' -and $_.Status -eq 'Up' }) { $left += 'adapter' }
  if (Get-NetRoute '192.0.2.10/32' -ErrorAction SilentlyContinue) { $left += 'host route' }
  if (Get-ScheduledTask 'Nebula VPN cleanup' -ErrorAction SilentlyContinue) { $left += 'boot task' }
  return $left -join ', '
}
function Reaches {
  $client = New-Object Net.Sockets.TcpClient
  try { return $client.ConnectAsync('1.1.1.1', 443).Wait(3000) -and $client.Connected } catch { return $false } finally { $client.Close() }
}
function Check([string]$What, [bool]$Ok) {
  if (-not $Ok) { throw "FAIL: $What (left: $(Left))" }
  "ok: $What"
}
function Stop-Session($s) {
  New-Item -ItemType File "$($s.State)\stop" -Force | Out-Null
  Until { Test-Path "$($s.Out)\stopped" } 20 | Out-Null
  Until { (Left) -eq '' } 5 | Out-Null
}

try {
  Check 'the machine starts clean and online' ((Left) -eq '' -and (Reaches))

  $s = Start-Session 'nebula-tun-swapped' -Swapped
  Check 'a config changed after the app wrote it is refused' ((Test-Path "$($s.Out)\startup.error") -and
    -not (Test-Path "$($s.Out)\xray.pid") -and -not (Test-Path "$($s.Out)\xray.json") -and (Left) -eq '')

  # An engine refused its adapter's address every time.
  $refused = Join-Path $work 'refused.cmd'
  Set-Content $refused "@echo run>>`"$work\refused.txt`"`r`n@echo unable to set ips`r`n@exit /b 1"
  $s = Start-Session 'nebula-tun-refused' -Program $refused
  Check 'an engine refused its address is started once more, and then reported' (
    @(Get-Content "$work\refused.txt").Count -eq 2 -and (Test-Path "$($s.Out)\startup.error") -and (Left) -eq '')

  $s = Start-Session 'nebula-tun-a'
  Check 'a session sets up its block and DNS rule' ((Rules).Count -eq 3 -and (Left) -match 'DNS rule' -and (Left) -match 'host route')
  Remove-NetRoute '192.0.2.10/32' -Confirm:$false
  Check 'a route to the server that went with its network is made again' (Until { Get-NetRoute '192.0.2.10/32' -ErrorAction SilentlyContinue } 40)
  Check 'and the session is still up behind its block' ((Rules).Count -eq 3 -and -not (Test-Path "$($s.Out)\stopped"))

  # Other rules, while a second process tries the blocked address throughout.
  $first = (Get-Process xray).Id
  $next = Get-Content "$($s.State)\xray.json" -Raw | ConvertFrom-Json
  $next.inbounds[0].settings.dns = @('9.9.9.9')
  $next.outbounds = @($next.outbounds[0], @{ tag = 'blocked'; protocol = 'blackhole' })
  $next | Add-Member routing @{ rules = @(@{ type = 'field'; domain = @('domain:example.net'); outboundTag = 'blocked' }) }
  $next.log = @{ loglevel = 'debug'; access = "$work\written-by-the-engine" }
  $watch = Start-Job { param($fw) $gone = 0; $end = (Get-Date).AddSeconds(25)
    while ((Get-Date) -lt $end) {
      if (@(Get-NetFirewallRule -Group $fw -ErrorAction SilentlyContinue).Count -ne 3) { $gone++ }
      if (-not (Get-DnsClientNrptRule | Where-Object Comment -like 'Nebula VPN session *')) { $gone++ }
    }; $gone } -ArgumentList $fw
  Start-Sleep -Seconds 3
  [IO.File]::WriteAllText("$($s.State)\next-1.json", ($next | ConvertTo-Json -Depth 20))
  New-Item -ItemType File "$($s.State)\swap-1" | Out-Null
  $clock = [Diagnostics.Stopwatch]::StartNew()
  Check 'other rules are taken while connected' (Until { Test-Path "$($s.Out)\swapped-1" } 40)
  "    in $([int]$clock.Elapsed.TotalMilliseconds) ms"
  $now = Get-Content "$($s.Out)\xray.json" -Raw | ConvertFrom-Json
  Check 'by another engine, with those rules' ((Get-Process xray).Id -ne $first -and $now.routing.rules[0].outboundTag -eq 'blocked' -and
    @($now.outbounds).Count -eq 2 -and $now.outbounds[0].tag -eq 'proxy' -and $now.inbounds[0].settings.gateway[0] -eq '172.19.0.1/30')
  Check 'and nothing else from that file' ($now.log.loglevel -eq 'warning' -and $null -eq $now.log.access -and -not (Test-Path "$work\written-by-the-engine"))
  Check 'with its DNS servers' ((Get-DnsClientNrptRule | Where-Object Comment -like 'Nebula VPN session *').NameServers -contains '9.9.9.9')
  Check 'and the block and the DNS rule there throughout' (($watch | Wait-Job | Receive-Job) -eq 0)
  $second = (Get-Process xray).Id
  $next.outbounds = @($next.outbounds[0], @{ tag = 'x'; protocol = 'freedom'; streamSettings = @{ security = 'tls' } })
  [IO.File]::WriteAllText("$($s.State)\next-2.json", ($next | ConvertTo-Json -Depth 20))
  New-Item -ItemType File "$($s.State)\swap-2" | Out-Null
  Check 'more than rules is refused, the session left as it was' ((Until { Test-Path "$($s.Out)\refused-2" } 10) -and (Get-Process xray).Id -eq $second)

  Stop-Session $s
  Check 'a stop undoes everything' ((Left) -eq '')

  $s = Start-Session 'nebula-tun-b'
  # Only a connection from another address than the tunnel's has got out.
  $watch = Start-Job { param($fw, $done) $open = 0; $bare = 0; $tries = 0
    while (-not (Test-Path $done)) {
      if (@(Get-NetFirewallRule -Group $fw -ErrorAction SilentlyContinue).Count -lt 3) { $bare++ }
      $client = New-Object Net.Sockets.TcpClient
      try { if ($client.ConnectAsync('1.1.1.1', 443).Wait(400) -and $client.Connected -and
        $client.Client.LocalEndPoint.Address.MapToIPv4().ToString() -notlike '172.19.*') { $open++ } } catch {} finally { $client.Close() }
      $tries++
    }; "$open of $tries, rules missing in $bare" } -ArgumentList $fw, "$work\restarted"
  Start-Sleep -Seconds 3
  function New-Engine([int]$Old) { Until { -not (Test-Path "$($s.Out)\restarting") -and @(Get-Process xray -ErrorAction SilentlyContinue | Where-Object Id -ne $Old).Count -eq 1 } 40 }
  foreach ($try in 1..3) {
    $old = (Get-Process xray).Id
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Stop-Process -Id $old -Force
    Start-Sleep -Milliseconds 700
    Check "a dead engine is started again ($try)" ((Test-Path "$($s.Out)\restarting") -and (New-Engine $old) -and (Left) -match 'adapter' -and (Rules).Count -eq 3)
    "    in $([int]$clock.Elapsed.TotalMilliseconds) ms"
  }
  New-Item -ItemType File "$work\restarted" | Out-Null
  $seen = $watch | Wait-Job | Receive-Job
  "    open in $seen tries"
  Check 'and nothing got out meanwhile' ($seen -match '^0 of [1-9]\d+, rules missing in 0$')
  Stop-Process -Name xray -Force
  Check 'a fourth time it is reported' (Until { Test-Path "$($s.Out)\runtime.error" } 5)
  Start-Sleep -Seconds 3
  Check 'the block outlives the engine' ((Rules).Count -eq 3 -and -not (Reaches))
  $narrow = @(Rules | Get-NetFirewallInterfaceFilter | Where-Object { $_.InterfaceAlias -ne 'Any' })
  Check 'and covers every adapter, new ones too' ($narrow.Count -eq 0)
  Stop-Session $s
  Check 'a stop then lifts it' ((Left) -eq '' -and (Reaches))

  $s = Start-Session 'nebula-tun-forbidden'
  New-Item -ItemType File "$($s.State)\no-restart" | Out-Null
  Stop-Process -Name xray -Force
  Check 'an engine the app gave up on stays down' ((Until { Test-Path "$($s.Out)\held" } 20) -and (Left) -eq 'kill switch, boot task')
  Stop-Session $s
  $s = Start-Session 'nebula-tun-waiting'
  $old = (Get-Process xray).Id; Stop-Process -Name xray -Force; Start-Sleep -Milliseconds 700; New-Engine $old | Out-Null
  Stop-Process -Name xray -Force; Start-Sleep -Seconds 2
  Stop-Session $s; Start-Sleep -Seconds 6
  Check 'and one stopped between two tries is not started later' ((Left) -eq '' -and (Reaches))

  $f = Start-Session 'nebula-tun-f'
  # Through a tunnel the engine answers by itself, whatever gets out: only a
  # connection from another address than the tunnel's has left.
  $watch = Start-Job { param($fw, $done) $open = 0; $bare = 0; $tries = 0
    while (-not (Test-Path $done)) {
      if (@(Get-NetFirewallRule -Group $fw -ErrorAction SilentlyContinue).Count -lt 3) { $bare++ }
      $client = New-Object Net.Sockets.TcpClient
      try { if ($client.ConnectAsync('1.1.1.1', 443).Wait(400) -and $client.Connected -and
        $client.Client.LocalEndPoint.Address.MapToIPv4().ToString() -notlike '172.19.*') { $open++ } } catch {} finally { $client.Close() }
      $tries++
    }; "$open of $tries, rules missing in $bare" } -ArgumentList $fw, "$work\followed"
  Start-Sleep -Seconds 3
  New-Item -ItemType File "$($f.State)\hold" | Out-Null
  Check 'a session asked to hold lets go of its tunnel' ((Until { Test-Path "$($f.Out)\held" } 30) -and (Left) -eq 'kill switch, boot task')
  Check 'and keeps its block, on every adapter' ((Rules).Count -eq 3 -and
    @(Rules | Get-NetFirewallInterfaceFilter | Where-Object { $_.InterfaceAlias -ne 'Any' }).Count -eq 0)
  $s = Start-Session 'nebula-tun-failing' -Swapped
  Check 'which a session that fails leaves in place' ((Test-Path "$($s.Out)\startup.error") -and (Left) -eq 'kill switch, boot task' -and (Rules).Count -eq 3)
  $g = Start-Session 'nebula-tun-g'
  Check 'the next one comes up beside it' ((Rules).Count -eq 6 -and -not (Test-Path "$($f.Out)\stopped"))
  New-Item -ItemType File "$($f.State)\stop" | Out-Null
  Check 'the first then ends' (Until { Test-Path "$($f.Out)\stopped" } 20)
  Check 'and takes nothing of the next' ((Rules).Count -eq 3 -and @(Rules | Where-Object { $_.Name -notlike '*nebula-tun-g *' }).Count -eq 0 -and
    (Left) -eq 'kill switch, DNS rule, engine, adapter, host route, boot task')
  New-Item -ItemType File "$work\followed" | Out-Null
  $seen = $watch | Wait-Job | Receive-Job
  "    open in $seen tries"
  Check 'and nothing got out meanwhile' ($seen -match '^0 of [1-9]\d+, rules missing in 0$')

  New-Item -ItemType File "$($g.State)\hold" | Out-Null
  Until { Test-Path "$($g.Out)\held" } 30 | Out-Null
  [IO.File]::WriteAllText("$($g.State)\allow-1.json", '{"blocked":["everything"],"dns":[]}')
  Check 'a held block takes nothing but ranges' ((Until { Test-Path "$($g.Out)\refused-allow-1" } 10) -and -not (Reaches))
  [IO.File]::WriteAllText("$($g.State)\allow-2.json", '{"blocked":["1.1.1.2-1.1.1.2"],"dns":[]}')
  Check 'and lets out what the app names' ((Until { Test-Path "$($g.Out)\allowed-2" } 10) -and (Reaches) -and (Rules).Count -eq 3)
  Stop-Session $g
  Check 'until it is stopped' ((Left) -eq '')

  # The app: closed by Windows or the installer (exit code 0), or crashed.
  $app = Launch "while (-not (Test-Path $(Literal "$work\quit"))) { Start-Sleep -Milliseconds 200 }; exit 0"
  $s = Start-Session 'nebula-tun-closed' -App $app
  New-Item -ItemType File "$work\quit" | Out-Null
  Check 'an app that is closed leaves nothing' (Until { (Test-Path "$($s.Out)\stopped") -and (Left) -eq '' } 40)
  $app = Launch 'Start-Sleep 900'
  $s = Start-Session 'nebula-tun-crashed' -App $app
  Stop-Process -Id $app.Id -Force
  Check 'one that crashes leaves its block' ((Until { Test-Path "$($s.Out)\held" } 40) -and (Left) -eq 'kill switch, boot task' -and
    (Rules).Count -eq 3 -and -not (Reaches))
  function Run-BootTask {
    Start-ScheduledTask 'Nebula VPN cleanup'; Start-Sleep -Seconds 2
    Until { "$((Get-ScheduledTask 'Nebula VPN cleanup' -ErrorAction SilentlyContinue).State)" -ne 'Running' } 40 | Out-Null
  }
  Run-BootTask
  Check 'which another sign-in does not lift' ((Rules).Count -eq 3 -and -not (Test-Path "$($s.Out)\stopped"))
  # A restart ends the supervisor.
  Stop-Process -Id $s.Supervisor.Id -Force; $s.Supervisor.WaitForExit()
  Run-BootTask
  Check 'and a restart does' ((Left) -eq '' -and (Test-Path "$($s.Out)\stopped") -and (Reaches))
  $app = Launch 'Start-Sleep 900'
  $s = Start-Session 'nebula-tun-removed' -App $app
  Stop-Process -Id $app.Id -Force
  Until { Test-Path "$($s.Out)\held" } 40 | Out-Null
  Rules | Remove-NetFirewallRule
  Check 'as does the installer, and the supervisor ends' ((Until { (Test-Path "$($s.Out)\stopped") -and (Left) -eq '' } 40) -and
    $s.Supervisor.WaitForExit(10000) -and (Reaches))

  $s = Start-Session 'nebula-tun-c'
  Stop-Process -Id $s.Supervisor.Id -Force
  Start-Sleep -Seconds 1
  Check 'a supervisor ended outright leaves its session behind' ((Left) -match 'kill switch' -and (Left) -match 'engine')
  $clean = Launch "& $(Literal $script) -State $(Literal $s.State) -CleanUp true"
  Check 'the clean-up run finishes' ($clean.WaitForExit(30000))
  Check 'and undoes all of it' ((Until { (Left) -eq '' } 5) -and (Test-Path "$($s.Out)\stopped") -and (Reaches))

  $s = Start-Session 'nebula-tun-d'
  Stop-Process -Id $s.Supervisor.Id -Force
  $s = Start-Session 'nebula-tun-e'
  Check 'the next session starts over what was left' (@(Get-Process xray).Count -eq 1 -and (Rules).Count -eq 3)
  Stop-Session $s
  Check 'and leaves nothing' ((Left) -eq '')
} finally {
  Get-Process xray -ErrorAction SilentlyContinue | Where-Object Path -eq $engine | Stop-Process -Force
  Stop-Process -Id $owner.Id -Force -ErrorAction SilentlyContinue
  Rules | Remove-NetFirewallRule
  Get-DnsClientNrptRule | Where-Object Comment -like 'Nebula VPN session *' | ForEach-Object { Remove-DnsClientNrptRule -Name $_.Name -Force }
  Unregister-ScheduledTask 'Nebula VPN cleanup' -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
