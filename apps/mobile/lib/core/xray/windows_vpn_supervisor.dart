import 'dart:io';

/// The single elevated owner of any native Windows VPN tunnel (Xray or Hysteria)
/// and its temporary network routes and DNS policies.
///
/// What it writes goes to [windowsSessionOutputs], a folder only
/// administrators can change; it reads the app's stop request from the
/// session's own folder. With `CleanUp` it only undoes what a session whose
/// supervisor was ended outright left behind.
const String windowsVpnSupervisorScript = r'''
param(
  [string]$Engine,
  [string]$ArgumentsJson,
  [string]$State,
  [string]$UpstreamIp,
  [string]$DnsServersJson,
  [int]$OwnerPid,
  [string]$IsXray,
  [string]$KillSwitch = 'false',
  [string]$BlockedJson = '[]',
  [string]$BypassJson = '[]',
  [string]$BlockedDnsJson = '[]',
  [string]$CleanUp = 'false',
  [string]$ConfigSha256 = ''
)
$ErrorActionPreference = 'Stop'
# The line above does not reach the network cmdlets (they are functions of a
# module): a firewall rule Windows refused was passed over, and the session
# said it was ready with no kill switch.
$PSDefaultParameterValues = @{ '*-Net*:ErrorAction' = 'Stop'; '*-DnsClient*:ErrorAction' = 'Stop' }
$stage = 'validating the VPN configuration'
$exitCode = 1
$child = $null
$adapter = $null
$ownedRoute = $null
$hostPrefixes = @()
$nrptName = $null
$dnsConfigured = $false
$ownerProcess = $null
$ready = $false
$isXrayFlag = ($IsXray -eq 'true' -or $IsXray -eq '$true' -or $IsXray -eq '1')
$killSwitchFlag = ($KillSwitch -eq 'true')
$fwGroup = 'Nebula VPN kill switch'
$blocking = $false
$held = $false
$session = $null
$Out = $null
# A crash, a blue screen or a power cut ends a session without the cleanup
# below, and the DNS rule and the kill switch are kept across a restart: the
# PC came back with no internet until the app connected again. While a
# session is up, a one-time task runs this at the next start, as SYSTEM; a
# session that ends normally removes the task.
$bootTask = 'Nebula VPN cleanup'
# At sign-in too: turned off and on again, Windows by default resumes instead
# of starting, and that is no start to the task. A supervisor ends with its
# sign-in, so one that still runs is another person's, and is left alone.
$bootCleanup = @'
$rules = @(Get-NetFirewallRule -Group 'Nebula VPN kill switch' -ErrorAction SilentlyContinue)
$live = $false
foreach ($run in Get-ChildItem "$env:ProgramData\NebulaVPN\run" -Directory -ErrorAction SilentlyContinue) {
  if (Test-Path "$($run.FullName)\stopped") { continue }
  $helper = Get-Process -Id ([int](Get-Content "$($run.FullName)\supervisor.pid" -ErrorAction SilentlyContinue)) -ErrorAction SilentlyContinue
  if ($helper.ProcessName -eq 'powershell' -and
      "$($helper.StartTime.ToUniversalTime().Ticks)" -eq (Get-Content "$($run.FullName)\supervisor.start" -ErrorAction SilentlyContinue)) {
    $live = $true
    $rules = @($rules | Where-Object { -not $_.Name.StartsWith("Nebula VPN kill switch $($run.Name) ") })
  } else {
    New-Item -ItemType File "$($run.FullName)\stopped" -Force | Out-Null
  }
}
$rules | Remove-NetFirewallRule
if (-not $live) {
  Get-DnsClientNrptRule | Where-Object { $_.Comment -like 'Nebula VPN session *' } |
    ForEach-Object { Remove-DnsClientNrptRule -Name $_.Name -Force }
  Unregister-ScheduledTask -TaskName 'Nebula VPN cleanup' -Confirm:$false
}
'@
$bootTaskSet = $false

function Get-SelectedRoute([string]$Address) {
  return Find-NetRoute -RemoteIPAddress $Address -ErrorAction SilentlyContinue |
    Where-Object { $null -ne $_.DestinationPrefix } |
    Select-Object -First 1
}

function Test-OwnerAlive { return -not $ownerProcess.HasExited }

# Called with a dot, like Undo-Tunnel.
function Register-BootTask {
  try {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($bootCleanup))
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
      -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"
    Register-ScheduledTask -TaskName $bootTask -Action $action `
      -Trigger @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn)) `
      -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest) -Force | Out-Null
    $bootTaskSet = $true
  } catch {}
}

# Whether the session, or its block, is still to be there. An app that ended
# by itself ends it: Quit asks for that, and when Windows or the installer
# closes the app its exit code is 0. One that crashed or was killed has
# another, and with the kill switch on the block then stays until the app is
# opened again and lifts it, or the PC restarts -- where the task for that is
# in place: without it a restart would not help.
function Test-Wanted {
  if (Test-Path -LiteralPath (Join-Path $State 'stop')) { return $false }
  return (Test-OwnerAlive) -or ($bootTaskSet -and $ownerProcess.ExitCode -ne 0)
}

# This session's own block: the one before it holds its own until this one is up.
function Get-OwnRules {
  return @(Get-NetFirewallRule -Name "$fwGroup $session *" -ErrorAction SilentlyContinue)
}

function Test-SessionAlive {
  if (Test-Path -LiteralPath (Join-Path $State 'stop')) { return $false }
  if (Test-Path -LiteralPath (Join-Path $State 'hold')) { return $false }
  if (-not (Test-OwnerAlive)) { return $false }
  if ($null -eq $child) { return $false }
  $child.Refresh()
  return -not $child.HasExited
}

function Test-TunnelRoutes([string[]]$Addresses, [int]$InterfaceIndex) {
  foreach ($address in $Addresses) {
    try { $route = Get-SelectedRoute $address } catch { return $false }
    if ($null -eq $route -or $route.InterfaceIndex -ne $InterfaceIndex) {
      return $false
    }
  }
  return $true
}

# What the PC is connected through now, cheap enough to read all session: the
# networks that are up, their addresses and gateways, without our own adapter.
function Get-NetworkMark {
  return (([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
    Where-Object { $_.Name -ne 'Nebula' -and $_.OperationalStatus -eq 'Up' } |
    ForEach-Object {
      $ip = $_.GetIPProperties()
      "$($_.Id)|$(@($ip.UnicastAddresses.Address) -join ',')|$(@($ip.GatewayAddresses.Address) -join ',')"
    } | Sort-Object) -join ';')
}

# The adapters the kill switch covers. Only those with an IP interface:
# naming one without (a card given to a Hyper-V switch) makes Windows refuse
# the whole rule, and it sends nothing anyway. Escaped, as the rule takes
# patterns.
function Get-PhysicalAliases {
  $withIp = @(Get-NetIPInterface | Select-Object -ExpandProperty InterfaceAlias)
  return @(Get-NetAdapter | Where-Object { $_.Name -ne 'Nebula' -and $withIp -contains $_.Name } |
    ForEach-Object { [WildcardPattern]::Escape($_.Name) })
}

# Keeps the server (and the DNS tunnel's resolvers) reachable around the VPN
# after the PC moved to another network: the routes made at connect name the
# old gateway, and Windows drops them with their adapter, so nothing got out
# until the person reconnected. Compared with the routes that are there, not
# with the last gateway. The new one is added before the old one goes.
function Update-HostRoutes([string[]]$Prefixes) {
  # One session's are of one kind: the server's address, or IPv4 resolvers.
  $v6 = $Prefixes[0].Contains(':')
  $family = if ($v6) { 'IPv6' } else { 'IPv4' }
  $none = if ($v6) { '::' } else { '0.0.0.0' }
  $all = @(Get-NetRoute -AddressFamily $family -PolicyStore ActiveStore)
  $way = $all | Where-Object {
      $_.DestinationPrefix -eq "$none/0" -and $_.NextHop -ne $none -and $_.InterfaceAlias -ne 'Nebula'
    } | Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } | Select-Object -First 1
  if ($null -eq $way) { return $false }
  foreach ($prefix in $Prefixes) {
    $there = @($all | Where-Object { $_.DestinationPrefix -eq $prefix })
    $right = @($there | Where-Object { $_.InterfaceIndex -eq $way.InterfaceIndex -and $_.NextHop -eq $way.NextHop })
    if ($right.Count -eq 0) {
      New-NetRoute -DestinationPrefix $prefix -PolicyStore ActiveStore -InterfaceIndex $way.InterfaceIndex `
        -NextHop $way.NextHop -RouteMetric 1 | Out-Null
    }
    foreach ($old in $there) {
      if ($right -contains $old) { continue }
      $old | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    }
  }
  return $true
}

# A supervisor ended outright (Task Manager, an antivirus) runs no cleanup:
# its engine keeps the adapter and the routes, and the DNS rule and the kill
# switch stay. Before the engine starts: a kill switch left on would keep it
# from its server.
function Remove-Leftovers {
  $live = @()
  foreach ($old in Get-ChildItem -LiteralPath $runRoot -Directory -ErrorAction SilentlyContinue) {
    if (Test-Path -LiteralPath (Join-Path $old.FullName 'stopped')) { continue }
    $ids = foreach ($name in @('supervisor.pid', 'xray.pid')) {
      [int](Get-Content -LiteralPath (Join-Path $old.FullName $name) -ErrorAction SilentlyContinue)
    }
    # The ids may be another program's by now: only our own names count, and
    # for a block to stay the same process, not one with its number.
    $supervisor = Get-Process -Id $ids[0] -ErrorAction SilentlyContinue
    if ($supervisor.ProcessName -eq 'powershell') {
      $since = Get-Content -LiteralPath (Join-Path $old.FullName 'supervisor.start') -ErrorAction SilentlyContinue
      if ("$($supervisor.StartTime.ToUniversalTime().Ticks)" -eq $since) { $live += $old.Name }
      continue
    }
    $orphan = Get-Process -Id $ids[1] -ErrorAction SilentlyContinue
    if ($null -ne $orphan -and @('xray', 'hysteria') -contains $orphan.ProcessName) {
      Stop-Process -Id $orphan.Id -Force -ErrorAction SilentlyContinue
      $orphan.WaitForExit(5000) | Out-Null
    }
    foreach ($prefix in @(Get-Content -LiteralPath (Join-Path $old.FullName 'host-routes') -ErrorAction SilentlyContinue)) {
      Remove-NetRoute -DestinationPrefix $prefix -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue
    }
    New-Item -ItemType File -Path (Join-Path $old.FullName 'stopped') -Force | Out-Null
  }
  Get-DnsClientNrptRule -ErrorAction SilentlyContinue |
    Where-Object { $_.Comment -like 'Nebula VPN session *' } |
    ForEach-Object { Remove-DnsClientNrptRule -Name $_.Name -Force -ErrorAction SilentlyContinue }
  Get-NetFirewallRule -Group $fwGroup -ErrorAction SilentlyContinue |
    Where-Object { $name = $_.Name; -not ($live | Where-Object { $name.StartsWith("$fwGroup $_ ") }) } |
    Remove-NetFirewallRule -ErrorAction SilentlyContinue
}

# Everything of the session but its block. Once: what a hold has undone may
# since be another session's. Called with a dot, like Start-Tunnel.
function Undo-Tunnel {
  if ($null -ne $nrptName) {
    try { Remove-DnsClientNrptRule -Name $nrptName -Force } catch { $cleanupFailed = $true }
    $nrptName = $null
  }
  if ($isXrayFlag -and $null -ne $adapter) {
    try { Remove-NetRoute -DestinationPrefix '0.0.0.0/1' -InterfaceIndex $adapter.ifIndex -Confirm:$false -ErrorAction SilentlyContinue } catch {}
    try { Remove-NetRoute -DestinationPrefix '128.0.0.0/1' -InterfaceIndex $adapter.ifIndex -Confirm:$false -ErrorAction SilentlyContinue } catch {}
  }
  if ($null -ne $child) {
    try {
      $child.Refresh()
      if (-not $child.HasExited) {
        Stop-Process -Id $child.Id -Force
        if (-not $child.WaitForExit(5000)) { $cleanupFailed = $true }
      }
    } catch { $cleanupFailed = $true }
    $child = $null
  }
  if ($dnsConfigured -and $null -ne $adapter) {
    try {
      $remainingAdapter = Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceGuid -eq $adapter.InterfaceGuid } | Select-Object -First 1
      if ($null -ne $remainingAdapter) {
        Set-DnsClientServerAddress -InterfaceIndex $remainingAdapter.ifIndex -ResetServerAddresses -ErrorAction SilentlyContinue
      }
    } catch { $cleanupFailed = $true }
  }
  $adapter = $null
  # By address, not by the route made at connect: following a network change
  # replaced it.
  foreach ($prefix in $hostPrefixes) {
    try { Remove-NetRoute -DestinationPrefix $prefix -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue } catch { $cleanupFailed = $true }
  }
  $hostPrefixes = @()
  Clear-DnsClientCache -ErrorAction SilentlyContinue
}

function Test-Ranges($Ranges) {
  foreach ($range in $Ranges) {
    if ($range -isnot [string] -or $range -notmatch '^[0-9a-fA-F:.]+-[0-9a-fA-F:.]+$') { return $false }
  }
  return $true
}

try {
  # What runs as administrator writes only to a folder administrators own,
  # never the person's temp folder: there a link planted under a known name
  # would have the write land wherever it points. The app reads from here;
  # the one thing it writes, the stop request, is only checked for.
  $session = [IO.Path]::GetFileName($State)
  if ($session -notmatch '^[A-Za-z0-9._-]{1,80}$') { throw 'invalid state' }
  $base = Join-Path $env:ProgramData 'NebulaVPN'
  $runRoot = Join-Path $base 'run'
  foreach ($dir in @($base, $runRoot)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'unsafe folder' }
    # Owned by Administrators, inherited by nothing else: SYSTEM and
    # Administrators change it, everyone else may only read.
    & icacls.exe $dir /setowner '*S-1-5-32-544' /Q | Out-Null
    & icacls.exe $dir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'unsafe folder' }
  }
  Remove-Leftovers
  if ($CleanUp -eq 'true') {
    Unregister-ScheduledTask -TaskName $bootTask -Confirm:$false -ErrorAction SilentlyContinue
    $exitCode = 0
    return
  }
  Get-ChildItem -LiteralPath $runRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
  $Out = Join-Path $runRoot $session
  if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Recurse -Force }
  New-Item -ItemType Directory -Path $Out | Out-Null
  Set-Content -LiteralPath (Join-Path $Out 'supervisor.pid') -Value $PID -NoNewline
  Set-Content -LiteralPath (Join-Path $Out 'supervisor.start') -Value (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks -NoNewline

  # Empty over Cloudflare WARP: no server is dialled directly, so none is
  # routed around the tunnel.
  $upstream = $null
  if ($UpstreamIp -ne '' -and
      -not [System.Net.IPAddress]::TryParse($UpstreamIp, [ref]$upstream)) {
    throw 'invalid upstream'
  }
  $v6 = $UpstreamIp.Contains(':')
  $family = if ($v6) { 'IPv6' } else { 'IPv4' }
  $none = if ($v6) { '::' } else { '0.0.0.0' }
  # Assigned first, then wrapped: Windows PowerShell 5.1's ConvertFrom-Json
  # emits a JSON array as one object, so wrapping the call itself in @() is a
  # one-item list holding the whole array, every element check fails, and
  # every connect stopped at 'validating the VPN configuration'.
  $parsedResolvers = ConvertFrom-Json -InputObject $DnsServersJson
  $resolvers = @($parsedResolvers)
  if ($resolvers.Count -eq 0 -or $resolvers.Count -gt 8) { throw 'invalid DNS' }
  foreach ($resolver in $resolvers) {
    $parsed = $null
    if ($resolver -isnot [string] -or
        -not [System.Net.IPAddress]::TryParse($resolver, [ref]$parsed)) {
      throw 'invalid DNS'
    }
  }
  if (-not (Test-Path -LiteralPath $Engine -PathType Leaf) -or
      -not (Test-Path -LiteralPath $State -PathType Container)) {
    throw 'missing local file'
  }
  # Held open: its exit code can be read once it has ended.
  $ownerProcess = Get-Process -Id $OwnerPid
  [void]$ownerProcess.Handle

  $stage = 'preserving the connection to the VPN server'
  $physicalRoute = $null
  if ($UpstreamIp -ne '') { $physicalRoute = Get-SelectedRoute $UpstreamIp }
  if ($null -eq $physicalRoute -or $physicalRoute.InterfaceAlias -eq 'Nebula') {
    $physicalRoute = Get-NetRoute -AddressFamily $family | Where-Object { $_.DestinationPrefix -eq "$none/0" -and $_.NextHop -ne $none } | Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
  }
  if ($null -eq $physicalRoute) { throw 'no physical gateway found' }
  # Followed to another network only where the way out was the default route:
  # a server reached by a route of the person's own stays on it.
  $followNetwork = ($physicalRoute.DestinationPrefix -eq "$none/0" -and $physicalRoute.NextHop -ne $none)

  $prefix = if ($v6) { "$UpstreamIp/128" } else { "$UpstreamIp/32" }
  $existingRoute = $null
  if ($UpstreamIp -ne '') {
    $existingRoute = Get-NetRoute -DestinationPrefix $prefix -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
      Where-Object { $_.InterfaceIndex -eq $physicalRoute.InterfaceIndex } | Select-Object -First 1
  }
  if ($UpstreamIp -ne '' -and $null -eq $existingRoute) {
    $ownedRoute = New-NetRoute -DestinationPrefix $prefix -PolicyStore ActiveStore `
      -InterfaceIndex $physicalRoute.InterfaceIndex -NextHop $physicalRoute.NextHop -RouteMetric 1 -ErrorAction SilentlyContinue
    if ($null -ne $ownedRoute) {
      $hostPrefixes += $prefix
      Add-Content -LiteralPath (Join-Path $Out 'host-routes') -Value $prefix
    }
  }

  # The DNS tunnel's resolvers: its engine runs outside the VPN and sends
  # to them, so they leave by the physical gateway like the server above.
  $parsedBypass = ConvertFrom-Json -InputObject $BypassJson
  $bypass = @($parsedBypass)
  if ($bypass.Count -gt 64) { throw 'invalid bypass' }
  foreach ($address in $bypass) {
    $parsed = $null
    if ($address -isnot [string] -or
        -not [System.Net.IPAddress]::TryParse($address, [ref]$parsed) -or
        $parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
      throw 'invalid bypass'
    }
    $there = Get-NetRoute -DestinationPrefix "$address/32" -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
      Where-Object { $_.InterfaceIndex -eq $physicalRoute.InterfaceIndex } | Select-Object -First 1
    if ($null -eq $there) {
      $made = New-NetRoute -DestinationPrefix "$address/32" -PolicyStore ActiveStore `
        -InterfaceIndex $physicalRoute.InterfaceIndex -NextHop $physicalRoute.NextHop -RouteMetric 1 -ErrorAction SilentlyContinue
      if ($null -ne $made) {
        $hostPrefixes += "$address/32"
        Add-Content -LiteralPath (Join-Path $Out 'host-routes') -Value "$address/32"
      }
    }
  }

  $stage = 'starting the VPN process'
  $runtimeDir = Split-Path $Engine -Parent
  $parsedArgs = ConvertFrom-Json -InputObject $ArgumentsJson
  $argsList = @($parsedArgs)
  # The engine runs as administrator and writes files wherever its config
  # says, so it gets the config the app wrote and no other: read once,
  # compared, and copied to the administrators' folder. The person's folder
  # is open to their other programs while the permission prompt waits.
  for ($i = 0; $i -lt $argsList.Count; $i++) {
    $arg = [string]$argsList[$i]
    if ($arg.StartsWith($State + '', [StringComparison]::OrdinalIgnoreCase)) {
      $config = [IO.File]::ReadAllBytes($arg)
      $sha256 = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($config)).Replace('-', '')
      if ($sha256 -ne $ConfigSha256) { throw 'unsafe config' }
      $copy = Join-Path $Out ([IO.Path]::GetFileName($arg))
      [IO.File]::WriteAllBytes($copy, $config)
      $argsList[$i] = $copy
      $configCopy = $copy
    }
  }
  $engineOut = Join-Path $Out 'engine.out'
  function Start-Engine {
    $started = Start-Process -FilePath $Engine `
      -ArgumentList $argsList `
      -WorkingDirectory $runtimeDir `
      -WindowStyle Hidden -PassThru `
      -RedirectStandardError (Join-Path $Out 'engine.err') `
      -RedirectStandardOutput $engineOut
    Set-Content -LiteralPath (Join-Path $Out 'xray.pid') -Value $started.Id -NoNewline
    return $started
  }
  # The engine with its adapter, routes and DNS, checked. Called with a dot,
  # so what it sets is the session's: the app runs this script from memory,
  # where `$script:` is somewhere else.
  function Start-Tunnel {
    $child = Start-Engine
    $startedAgain = $false

    $stage = 'creating the VPN adapter'
    for ($attempt = 0; $attempt -lt 80; $attempt++) {
      # An engine that cannot reach its server exits before it makes an
      # adapter (Hysteria2 to a blocked address does), which read as an
      # adapter fault.
      $child.Refresh()
      if ($child.HasExited) {
        # Windows can refuse a new adapter its address once ("The object
        # already exists") and take it a moment later.
        if (-not $startedAgain -and
            (Select-String -LiteralPath $engineOut -SimpleMatch 'unable to set ips' -Quiet)) {
          $startedAgain = $true
          Start-Sleep -Seconds 1
          $child = Start-Engine
          continue
        }
        $stage = 'connecting to the VPN server'
        throw 'engine exited'
      }
      if (-not (Test-SessionAlive)) { throw 'session stopped' }
      $adapter = Get-NetAdapter -IncludeHidden | Where-Object {
        $_.Name -eq 'Nebula' -and $_.Status -eq 'Up'
      } | Select-Object -First 1
      if ($null -ne $adapter) { break }
      Start-Sleep -Milliseconds 250
    }
    if ($null -eq $adapter) { throw 'adapter unavailable' }

    if ($isXrayFlag) {
      $stage = 'routing traffic through the VPN adapter'
      # An adapter whose driver was installed a moment ago refuses routes for a
      # second or two, and the first connection went without these.
      foreach ($half in @('0.0.0.0/1', '128.0.0.0/1')) {
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
          if (-not (Test-SessionAlive)) { throw 'session stopped' }
          if ($null -ne (New-NetRoute -DestinationPrefix $half -InterfaceIndex $adapter.ifIndex -NextHop '0.0.0.0' `
            -RouteMetric 5 -PolicyStore ActiveStore -ErrorAction SilentlyContinue)) { break }
          Start-Sleep -Milliseconds 250
        }
      }
    }

    $stage = 'configuring DNS through the VPN'
    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $resolvers -ErrorAction SilentlyContinue
    $dnsConfigured = $true
    if ($null -ne $nrptName) {
      Set-DnsClientNrptRule -Name $nrptName -NameServers $resolvers
    } elseif (-not (Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object { @($_.Namespace) -contains '.' })) {
      $rule = Add-DnsClientNrptRule -Namespace '.' -NameServers $resolvers `
        -Comment ('Nebula VPN session ' + [IO.Path]::GetFileName($State)) -PassThru -ErrorAction SilentlyContinue
      if ($null -ne $rule) { $nrptName = $rule.Name }
      if ($null -ne $nrptName) {
        Set-Content -LiteralPath (Join-Path $Out 'nrpt-rule') -Value $nrptName -NoNewline
      }
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue

    $stage = 'verifying full-device VPN routes'
    $routeChecks = @($resolvers) + @('1.1.1.1', '9.9.9.9')
    $routesReady = $false
    for ($attempt = 0; $attempt -lt 80; $attempt++) {
      if (-not (Test-SessionAlive)) { throw 'session stopped' }
      if (Test-TunnelRoutes $routeChecks $adapter.ifIndex) {
        $routesReady = $true
        break
      }
      Start-Sleep -Milliseconds 250
    }
    if (-not $routesReady) { throw 'incomplete routes' }
  }
  . Start-Tunnel

  # The config next-N.json asks for: the running one, which the app vouched
  # for when permission was given, with other rules. The person's folder is
  # open to their other programs and the engine is administrator, so nothing
  # else is taken from it: the rules, DNS, how names are read, and outbounds
  # that only drop, pass on or send out directly. Null when it asks for more.
  function Read-Swap([string]$Path) {
    $file = Get-Item -LiteralPath $Path -Force
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -gt 8MB) { return $null }
    $next = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path))
    $merged = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($config))
    $plain = @('blackhole', 'freedom', 'loopback', 'dns')
    $outbounds = New-Object Collections.ArrayList
    foreach ($o in $merged.outbounds) { if ($plain -cnotcontains $o.protocol) { [void]$outbounds.Add($o) } }
    foreach ($o in $next.outbounds) {
      if ($plain -cnotcontains $o.protocol) { continue }
      foreach ($name in $o.PSObject.Properties.Name) {
        if (@('tag', 'protocol', 'settings') -cnotcontains $name) { return $null }
      }
      [void]$outbounds.Add($o)
    }
    $servers = New-Object Collections.ArrayList
    $tun = $merged.inbounds | Where-Object { $_.tag -ceq 'tun-in' }
    $nextTun = $next.inbounds | Where-Object { $_.tag -ceq 'tun-in' }
    foreach ($server in $nextTun.settings.dns) {
      $parsed = $null
      if ($server -isnot [string] -or -not [System.Net.IPAddress]::TryParse($server, [ref]$parsed)) { return $null }
      [void]$servers.Add($server)
    }
    if ($servers.Count -eq 0 -or $servers.Count -gt 8) { return $null }
    $tun.settings.dns = $servers.ToArray()
    $tun | Add-Member -NotePropertyName sniffing -NotePropertyValue $nextTun.sniffing -Force
    $merged.outbounds = $outbounds.ToArray()
    foreach ($part in @('dns', 'routing')) {
      $merged | Add-Member -NotePropertyName $part -NotePropertyValue $next.$part -Force
    }
    return @{ Config = (ConvertTo-Json -InputObject $merged -Depth 100 -Compress); Dns = $servers.ToArray() }
  }

  # Other rules without ending the session: the kill switch and the DNS rule
  # stay while the engine is replaced. One that does not come up is ended,
  # which the session then reports as an engine that died, block and all.
  # Called with a dot, like the above.
  function Switch-Engine([int]$Number) {
    $swap = $null
    try { $swap = Read-Swap (Join-Path $State "next-$Number.json") } catch {}
    if ($null -eq $swap) {
      New-Item -ItemType File -Path (Join-Path $Out "refused-$Number") -Force | Out-Null
      return
    }
    try {
      Stop-Process -Id $child.Id -Force
      $child.WaitForExit(5000) | Out-Null
      for ($i = 0; $i -lt 40 -and (Get-NetAdapter -IncludeHidden | Where-Object { $_.Name -eq 'Nebula' -and $_.Status -eq 'Up' }); $i++) {
        Start-Sleep -Milliseconds 100
      }
      [IO.File]::WriteAllText($configCopy, $swap.Config)
      $resolvers = @($swap.Dns)
      . Start-Tunnel
      New-Item -ItemType File -Path (Join-Path $Out "swapped-$Number") -Force | Out-Null
    } catch {
      $child.Refresh()
      if (-not $child.HasExited) { Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue }
    }
  }

  # An engine that died is started again with the config it ran, behind the
  # same block: the app would have to ask for permission. Three tries, counted
  # anew once one has run for five minutes: one that keeps dying is not kept
  # going. The app shows it by the file "restarting", and forbids it with one
  # named "no-restart". Called with a dot, like the above.
  function Test-Restartable {
    foreach ($name in @('stop', 'hold', 'no-restart')) {
      if (Test-Path -LiteralPath (Join-Path $State $name)) { return $false }
    }
    return Test-OwnerAlive
  }
  function Restart-Engine {
    $back = $false
    if (((Get-Date) - $upSince).TotalMinutes -ge 5) { $restarts = 0 }
    New-Item -ItemType File -Path (Join-Path $Out 'restarting') -Force | Out-Null
    while (-not $back -and $restarts -lt 3 -and (Test-Restartable)) {
      $until = (Get-Date).AddSeconds(@(0, 5, 15)[$restarts])
      while ((Get-Date) -lt $until -and (Test-Restartable)) { Start-Sleep -Milliseconds 250 }
      if (-not (Test-Restartable)) { break }
      $restarts++
      try {
        for ($i = 0; $i -lt 40 -and (Get-NetAdapter -IncludeHidden | Where-Object { $_.Name -eq 'Nebula' -and $_.Status -eq 'Up' }); $i++) {
          Start-Sleep -Milliseconds 100
        }
        . Start-Tunnel
        $back = $true
        $upSince = Get-Date
      } catch {
        $child.Refresh()
        if (-not $child.HasExited) {
          Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue
          $child.WaitForExit(5000) | Out-Null
        }
      }
    }
    Remove-Item -LiteralPath (Join-Path $Out 'restarting') -Force -ErrorAction SilentlyContinue
  }

  # The kill switch: on the real adapters, nothing leaves but traffic to the
  # VPN server and the local network, and no DNS at all -- so a tunnel that
  # dies leaks nothing until it is back or the session is ended. Windows
  # Firewall rules, so it needs the firewall on; a profile with it off would
  # leave the rules inert while the app said protected.
  if ($killSwitchFlag) {
    $stage = 'turning on the kill switch (Windows Firewall must be on)'
    if (@(Get-NetFirewallProfile | Where-Object { -not $_.Enabled }).Count -gt 0) { throw 'firewall off' }
    $parsedBlocked = ConvertFrom-Json -InputObject $BlockedJson
    $blocked = @($parsedBlocked)
    if ($blocked.Count -eq 0 -or -not (Test-Ranges $blocked)) { throw 'invalid ranges' }
    $physical = @(Get-PhysicalAliases)
    if ($physical.Count -eq 0) { throw 'no network adapter' }
    # Before the first rule: nothing else takes the rules away at a restart.
    . Register-BootTask
    $blocking = $true
    New-Item -ItemType File -Path (Join-Path $Out 'blocking') -Force | Out-Null
    New-NetFirewallRule -Name "$fwGroup $session all" -DisplayName $fwGroup -Group $fwGroup -Direction Outbound -Action Block `
      -InterfaceAlias $physical -RemoteAddress $blocked -Profile Any | Out-Null
    # Over the DNS tunnel its resolvers answer on port 53: DNS is blocked to
    # every other address instead of to all of them.
    $parsedDnsBlocked = ConvertFrom-Json -InputObject $BlockedDnsJson
    $dnsBlocked = @($parsedDnsBlocked)
    if (-not (Test-Ranges $dnsBlocked)) { throw 'invalid ranges' }
    foreach ($protocol in @('UDP', 'TCP')) {
      if ($dnsBlocked.Count -gt 0) {
        New-NetFirewallRule -Name "$fwGroup $session $protocol" -DisplayName "$fwGroup (DNS)" -Group $fwGroup -Direction Outbound -Action Block `
          -InterfaceAlias $physical -Protocol $protocol -RemotePort 53 -RemoteAddress $dnsBlocked -Profile Any | Out-Null
      } else {
        New-NetFirewallRule -Name "$fwGroup $session $protocol" -DisplayName "$fwGroup (DNS)" -Group $fwGroup -Direction Outbound -Action Block `
          -InterfaceAlias $physical -Protocol $protocol -RemotePort 53 -Profile Any | Out-Null
      }
    }
  }

  New-Item -ItemType File -Path (Join-Path $Out 'routes-ready') -Force | Out-Null
  $ready = $true
  $exitCode = 0
  # After routes-ready, so the app is not kept waiting on it.
  if (-not $bootTaskSet) { . Register-BootTask }
  # Read every two seconds and acted on when the network changed, until it
  # worked: the mark is forgotten first, as a Wi-Fi that dropped and came back
  # reads the same with the routes gone. Every thirty seconds regardless, for
  # a drop too short to be seen. Never a reason to end the session.
  $networkMark = $null
  $tick = 0
  $swaps = 1
  $restarts = 0
  $upSince = Get-Date
  while ($true) {
    if (-not (Test-SessionAlive)) {
      . Restart-Engine
      if (-not $back) { break }
    }
    Start-Sleep -Milliseconds 250
    $tick++
    if ($isXrayFlag -and (Test-Path -LiteralPath (Join-Path $State "swap-$swaps"))) {
      . Switch-Engine $swaps
      $swaps++
      continue
    }
    if ($tick % 8 -ne 0) { continue }
    try {
      $mark = Get-NetworkMark
      if ($mark -eq $networkMark -and $tick % 120 -ne 0) { continue }
      $networkMark = $null
      $done = $true
      # The kill switch first: an adapter that came up during the session is
      # covered before anything is routed over it.
      if ($blocking) {
        $covered = @(Get-PhysicalAliases)
        if ($covered.Count -gt 0 -and ($covered -join '|') -ne ($physical -join '|')) {
          Get-OwnRules | Set-NetFirewallRule -InterfaceAlias $covered
          $physical = $covered
        }
      }
      if ($followNetwork -and $hostPrefixes.Count -gt 0) { $done = Update-HostRoutes $hostPrefixes }
      if ($done) { $networkMark = $mark }
    } catch {}
  }
  $child.Refresh()
  $asked = Test-Path -LiteralPath (Join-Path $State 'hold')
  if (Test-Wanted) {
    if (-not $asked -and (Test-OwnerAlive)) {
      Set-Content -LiteralPath (Join-Path $Out 'runtime.error') `
        -Value 'Windows VPN process stopped unexpectedly.' -NoNewline
      $exitCode = 1
    }
    # With the kill switch the block outlives the tunnel, after an engine that
    # died, while the app connects anew and after an app that crashed: until
    # the app asks for the end, which it does once the next session has a
    # block of its own, or the installer has taken the rules away.
    if ($blocking) {
      # On every adapter now, one plugged in since included, and before the
      # engine goes: the tunnel's own, which the rules had to spare, is not
      # needed any more.
      Get-OwnRules | Set-NetFirewallRule -InterfaceAlias Any -ErrorAction SilentlyContinue
      # Nor the DNS tunnel's resolvers: no lookup gets out from here on.
      foreach ($protocol in @('UDP', 'TCP')) {
        Set-NetFirewallRule -Name "$fwGroup $session $protocol" -RemoteAddress Any -ErrorAction SilentlyContinue
      }
      $cleanupFailed = $false
      . Undo-Tunnel
      $held = $true
      New-Item -ItemType File -Path (Join-Path $Out 'held') -Force | Out-Null
      # To connect, the app names in allow-N.json what may stay blocked:
      # everything but the addresses it has to reach.
      $asks = 1
      $tick = 0
      while (Test-Wanted) {
        $tick++
        if ($tick % 50 -eq 0 -and (Get-OwnRules).Count -eq 0) { break }
        $file = Join-Path $State "allow-$asks.json"
        if (Test-Path -LiteralPath $file) {
          try {
            $item = Get-Item -LiteralPath $file -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -gt 1MB) { throw 'unsafe file' }
            $want = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file))
            $all = @($want.blocked); $dns = @($want.dns)
            if ($all.Count -eq 0 -or -not (Test-Ranges $all) -or -not (Test-Ranges $dns)) { throw 'invalid ranges' }
            if ($dns.Count -eq 0) { $dns = @('Any') }
            Set-NetFirewallRule -Name "$fwGroup $session UDP" -RemoteAddress $dns
            Set-NetFirewallRule -Name "$fwGroup $session TCP" -RemoteAddress $dns
            Set-NetFirewallRule -Name "$fwGroup $session all" -RemoteAddress $all
            New-Item -ItemType File -Path (Join-Path $Out "allowed-$asks") -Force | Out-Null
          } catch {
            New-Item -ItemType File -Path (Join-Path $Out "refused-allow-$asks") -Force | Out-Null
          }
          $asks++
        }
        Start-Sleep -Milliseconds 100
      }
    }
  }
} catch {
  if (-not $ready -and $null -ne $Out) {
    Set-Content -LiteralPath (Join-Path $Out 'startup.error') `
      -Value ("Windows VPN failed while $stage.") -NoNewline -ErrorAction SilentlyContinue
  }
} finally {
  $cleanupFailed = $false
  if ($blocking) {
    try { Get-OwnRules | Remove-NetFirewallRule } catch { $cleanupFailed = $true }
  }
  if (-not $held) { . Undo-Tunnel }
  # Kept when cleanup failed, so the next start finishes it, and while the
  # session that followed this one needs it.
  if ($bootTaskSet -and -not $cleanupFailed -and
      -not (Get-NetFirewallRule -Group $fwGroup -ErrorAction SilentlyContinue) -and
      -not (Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object { $_.Comment -like 'Nebula VPN session *' })) {
    try { Unregister-ScheduledTask -TaskName $bootTask -Confirm:$false } catch {}
  }
  if ($cleanupFailed -and $null -ne $Out) {
    Set-Content -LiteralPath (Join-Path $Out 'cleanup.error') `
      -Value 'Windows could not fully restore the VPN network settings.' -NoNewline -ErrorAction SilentlyContinue
  }
  if ($null -ne $Out) {
    New-Item -ItemType File -Path (Join-Path $Out 'stopped') -Force -ErrorAction SilentlyContinue | Out-Null
  }
}
exit $exitCode
''';

/// Where the elevated supervisor leaves its files for the session in
/// [state]: a folder only administrators can change.
String windowsSessionOutputs(String state) =>
    '${Platform.environment['ProgramData'] ?? r'C:\ProgramData'}'
    r'\NebulaVPN\run\'
    '${state.split(r'\').last}';
