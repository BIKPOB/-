param([ValidateSet('network','tunnel','prepare','cleanup','recover','check')][string]$Operation,
      [string]$Path, [ValidateSet('QuietVPN-Xray','QuietVPN-AWG')][string]$Alias='QuietVPN-Xray')
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
# Local-only Hyper-V/WSL adapters do not carry the direct Internet sample.
# Unknown/malformed prefixes remain conservative and block measurement.
function Test-LocalOnlyPrefix([string]$Prefix) {
 try {
  $parts=$Prefix.Split('/')
  if($parts.Count -ne 2){ return $false }
  $ip=[Net.IPAddress]::Parse($parts[0]); $bits=[int]$parts[1]; $b=$ip.GetAddressBytes()
  if($b.Length -eq 4) {
   if($bits -lt 0 -or $bits -gt 32){return $false}
   return (($bits -ge 8 -and $b[0] -in @(0,10,127)) -or
    ($bits -ge 12 -and $b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
    ($bits -ge 16 -and (($b[0] -eq 192 -and $b[1] -eq 168) -or ($b[0] -eq 169 -and $b[1] -eq 254))) -or
    ($bits -ge 4 -and $b[0] -ge 224 -and $b[0] -le 239) -or
    ($bits -eq 32 -and $ip.ToString() -eq '255.255.255.255'))
  }
  if($bits -lt 0 -or $bits -gt 128){return $false}
  return (($bits -ge 7 -and ($b[0] -band 254) -eq 252) -or
   ($bits -ge 10 -and $b[0] -eq 254 -and ($b[1] -band 192) -eq 128) -or
   ($bits -ge 8 -and $b[0] -eq 255) -or ($bits -eq 128 -and $ip.Equals([Net.IPAddress]::IPv6Loopback)))
 } catch { return $false }
}
function Get-CombinedMetric($Route) { return ([long]$Route.RouteMetric + [long]$Route.InterfaceMetric) }
function Get-WifiChannel([Guid]$InterfaceGuid) {
 try {
  if(!('QuietVpnWlanApi' -as [type])) {
   $assembly=Join-Path $PSScriptRoot 'QuietVpnWlanApi.dll'
   if(!(Test-Path $assembly)){return $null}
   Add-Type -Path $assembly -ErrorAction Stop | Out-Null
  }
  return [QuietVpnWlanApi]::GetChannel($InterfaceGuid)
 } catch { return $null }
}
function Get-NetworkFingerprint([string]$AdapterGuid,[string]$ProfileName,[string]$Gateway,[string]$Dns,[string]$Prefix) {
 $identity="adapter=$AdapterGuid|profile=$ProfileName|gw=$Gateway|dns=$Dns|prefix=$Prefix"
 $hash=[System.Security.Cryptography.SHA256]::Create()
 try { return ([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity)))).Replace('-','') }
 finally { $hash.Dispose() }
}
function Get-EthernetFingerprint([string]$AdapterGuid,[string]$Gateway,[string]$Prefix) {
 # Ethernet display profile and DNS can refresh independently of the physical LAN.
 $identity="ethernet|adapter=$AdapterGuid|gw=$Gateway|prefix=$Prefix"
 $hash=[System.Security.Cryptography.SHA256]::Create()
 try { return ([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity)))).Replace('-','') }
 finally { $hash.Dispose() }
}
function Get-WintunInstanceId([string]$Name) {
 if($Name -ne 'QuietVPN-Xray'){throw 'Wintun recovery is restricted to the Quiet VPN Xray adapter'}
 $md5=[Security.Cryptography.MD5]::Create()
 try {
  $bytes=$md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Name))
  $guid=[guid]::new($bytes)
  return "SWD\Wintun\$($guid.ToString('B').ToUpperInvariant())"
 } finally { $md5.Dispose() }
}
function Get-WifiCenterFrequency([Nullable[uint32]]$Channel,[int]$Build=[Environment]::OSVersion.Version.Build) {
 if($null -eq $Channel) { return $null }
 # Windows 11 can use 6 GHz, whose channel numbers overlap 2.4/5 GHz.
 # Until the API returns center frequency, keep newer systems unscoped rather than misclassifying 6 GHz.
 if($Build -ge 22000) { return $null }
 $c=[int]$Channel
 if($c -ge 1 -and $c -le 13) { return 2407 + (5*$c) }
 if($c -eq 14) { return 2484 }
 if($c -ge 32 -and $c -le 177) { return 5000 + (5*$c) }
 return $null
}
switch ($Operation) {
 'check' {
  $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
  if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator required' }
  # Exercise the native WLAN API binding without requiring a Wi-Fi adapter on CI.
  $null=Get-WifiChannel ([guid]::Empty)
  $same=Get-NetworkFingerprint 'adapter' 'profile' '192.0.2.1' '192.0.2.53' '4:24'
  if($same -ne (Get-NetworkFingerprint 'adapter' 'profile' '192.0.2.1' '192.0.2.53' '4:24')){throw 'Wi-Fi fingerprint is not stable'}
  if($same -eq (Get-NetworkFingerprint 'adapter' 'profile' '198.51.100.1' '192.0.2.53' '4:24')){throw 'Different Wi-Fi gateways shared a fingerprint'}
  if($same -eq (Get-NetworkFingerprint 'adapter' 'profile' '192.0.2.1' '192.0.2.54' '4:24')){throw 'Different Wi-Fi DNS networks shared a fingerprint'}
  $ethernet=Get-EthernetFingerprint 'adapter' '192.0.2.1' '4:24'
  if($ethernet -ne (Get-EthernetFingerprint 'adapter' '192.0.2.1' '4:24')){throw 'Ethernet fingerprint is not stable'}
  if($ethernet -eq (Get-EthernetFingerprint 'adapter' '198.51.100.1' '4:24')){throw 'Different Ethernet gateways shared a fingerprint'}
  if($ethernet -eq (Get-EthernetFingerprint 'adapter' '192.0.2.1' '4:25')){throw 'Different Ethernet prefixes shared a fingerprint'}
  if((Get-WintunInstanceId 'QuietVPN-Xray') -ne 'SWD\Wintun\{2C34925D-3ABB-6775-E2E3-E18770E8E504}') {throw 'Wrong deterministic Wintun instance ID'}
  $cases=@(
   @{channel=1;expected=2412}, @{channel=6;expected=2437},
   @{channel=11;expected=2462}, @{channel=14;expected=2484},
   @{channel=36;expected=5180}, @{channel=149;expected=5745},
   @{channel=0;expected=$null}, @{channel=178;expected=$null}
  )
  if($null -ne (Get-WifiCenterFrequency ([uint32]1) 22000)){throw 'Windows 11 ambiguous channels must remain unscoped'}
  foreach($case in $cases) {
   $actual=Get-WifiCenterFrequency ([uint32]$case.channel) 20348
   if($null -eq $case.expected) {
    if($null -ne $actual){throw "Unexpected Wi-Fi frequency for channel $($case.channel): $actual"}
   } elseif($actual -ne $case.expected) {
    throw "Wrong Wi-Fi frequency for channel $($case.channel): $actual"
   }
  }
  @{admin=$true;wlanHelper=$true;fingerprint=$true;wintunIdentity=$true} | ConvertTo-Json -Compress
 }
 'prepare' {
  New-Item -ItemType Directory -Force -Path $Path | Out-Null
  $acl=Get-Acl -LiteralPath $Path
  $acl.SetAccessRuleProtection($true,$false)
  foreach($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value,'S-1-5-18','S-1-5-32-544')) {
   $identity=[Security.Principal.SecurityIdentifier]::new($sid)
   $rule=[Security.AccessControl.FileSystemAccessRule]::new($identity,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
   $acl.AddAccessRule($rule)
  }
  Set-Acl -LiteralPath $Path -AclObject $acl
 }
 'network' {
  $physical=@(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
  $routes=@(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceIndex -in $physical.ifIndex } | Sort-Object { Get-CombinedMetric $_ })
  $a=if($routes.Count){$physical | Where-Object ifIndex -eq $routes[0].InterfaceIndex | Select-Object -First 1}else{$physical | Select-Object -First 1}
  if(!$a){ @{type='offline';session=''} | ConvertTo-Json -Compress; break }
  $medium=[int]$a.NdisPhysicalMedium
  $type=if($medium -in @(1,9)){'wifi'}elseif($medium -eq 8){'mobile'}else{'ethernet'}
  # Build a local-only network fingerprint from adapter + profile + link properties.
  # Gateway/DNS/prefix keep networks distinct even when Windows has no profile name.
  $profile=Get-NetConnectionProfile -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue
  $ipConfig=Get-NetIPConfiguration -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue
  $gateways=@(
   $ipConfig.IPv4DefaultGateway | ForEach-Object { $_.NextHop }
   $ipConfig.IPv6DefaultGateway | ForEach-Object { $_.NextHop }
  ) | Where-Object { $_ } | Sort-Object
  $dns=@($ipConfig.DNSServer.ServerAddresses | Where-Object { $_ } | Sort-Object)
  $prefixes=@(
   $ipConfig.IPv4Address | ForEach-Object { "4:$($_.PrefixLength)" }
   $ipConfig.IPv6Address | ForEach-Object { "6:$($_.PrefixLength)" }
  ) | Where-Object { $_ } | Sort-Object
  # Keep the legacy learning/session key byte-for-byte stable so existing
  # Windows training data remains addressable. Use a separate cancellation
  # identity that ignores transient Ethernet profile/DNS refreshes.
  $session=Get-NetworkFingerprint ([string]$a.InterfaceGuid) ([string]$profile.Name) ($gateways -join ',') ($dns -join ',') ($prefixes -join ',')
  $connectionIdentity=if($type -eq 'ethernet') {
   Get-EthernetFingerprint ([string]$a.InterfaceGuid) ($gateways -join ',') ($prefixes -join ',')
  } else {$session}
  # Inspect routes, not merely the presence of an Up virtual adapter.
  $virtual=@(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and !$_.HardwareInterface })
  $external=@(Get-NetRoute -ErrorAction Stop | Where-Object { $_.InterfaceIndex -in $virtual.ifIndex -and !(Test-LocalOnlyPrefix $_.DestinationPrefix) })
  $binding=Get-NetAdapterBinding -Name $a.Name -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
  $disabled=(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters' -Name DisabledComponents -ErrorAction SilentlyContinue).DisabledComponents
  $ipv6=($binding.Enabled -eq $true -and (($disabled -band 255) -ne 255))
  $forwarding=@(Get-NetIPInterface -InterfaceIndex $a.ifIndex -ErrorAction Stop | Where-Object Forwarding -eq Enabled).Count -gt 0
  $wifiMhz=if($type -eq 'wifi'){Get-WifiCenterFrequency (Get-WifiChannel ([guid]$a.InterfaceGuid))}else{$null}
  $linkMbps=[int]([double]$a.ReceiveLinkSpeed / 1000000)
  if($linkMbps -le 0){$linkMbps=$null}
  @{physicalInterface=[string]$a.Name;physicalInterfaceIndex=[int]$a.ifIndex;physicalInterfaceIndices=@([int[]]$physical.ifIndex);ipv6=$ipv6;forwarding=$forwarding;foreignVpn=(@($external | Where-Object InterfaceAlias -notin @('QuietVPN-Xray','QuietVPN-AWG')).Count -gt 0);type=$type;session=$session;connectionIdentity=$connectionIdentity;wifiMhz=$wifiMhz;linkMbps=$linkMbps;ownVpn=(@($external | Where-Object InterfaceAlias -in @('QuietVPN-Xray','QuietVPN-AWG')).Count -gt 0);vpnPresent=($external.Count -gt 0);ambiguous=($routes.Count -eq 0 -or ($routes.Count -gt 1 -and (Get-CombinedMetric $routes[0]) -eq (Get-CombinedMetric $routes[1])))} | ConvertTo-Json -Compress
 }
 'tunnel' {
  $a=Get-NetAdapter -Name $Alias -ErrorAction SilentlyContinue
  $ip=Get-NetIPAddress -InterfaceAlias $Alias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object AddressState -eq Preferred | Select-Object -First 1
  if(!$a -or !$ip -or $a.Status -ne 'Up'){ @{ready=$false} | ConvertTo-Json -Compress; break }
  $routes=@(Get-NetRoute -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object DestinationPrefix -in @('0.0.0.0/0','0.0.0.0/1'))
  if(!$routes.Count){ @{ready=$false} | ConvertTo-Json -Compress; break }
  $s=Get-NetAdapterStatistics -Name $Alias
  @{ready=$true;address=$ip.IPAddress;received=[long]$s.ReceivedBytes;sent=[long]$s.SentBytes} | ConvertTo-Json -Compress
 }
 'recover' {
  # Called only after Xray reports Wintun ERROR_ALREADY_EXISTS.
  # Never remove a device while this installation still owns an Xray process.
  $xrayPath=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'xray.exe'))
  $owners=@(Get-CimInstance Win32_Process -Filter "Name='xray.exe'" -ErrorAction Stop |
    Where-Object { $_.ExecutablePath -and ([IO.Path]::GetFullPath([string]$_.ExecutablePath) -ieq $xrayPath) })
  if($owners.Count){throw 'Xray still owns the Wintun adapter; refusing device removal'}
  $instanceId=Get-WintunInstanceId $Alias
  $adapter=Get-NetAdapter -Name $Alias -ErrorAction SilentlyContinue
  $device=Get-PnpDevice -InstanceId $instanceId -ErrorAction SilentlyContinue
  $visibleBefore=($null -ne $adapter -or $null -ne $device)
  $pnputil=Join-Path $env:SystemRoot 'System32\pnputil.exe'
  $null=& $pnputil /remove-device $instanceId 2>&1
  $removeExit=$LASTEXITCODE
  # Some orphaned Wintun device objects are absent from PnP enumeration.
  # A failed pnputil lookup is fatal only when Windows still exposes the adapter.
  if($removeExit -ne 0 -and $visibleBefore){throw "Wintun device removal failed ($removeExit)"}
  $removed=$false
  for($i=0;$i -lt 40;$i++){
   $adapter=Get-NetAdapter -Name $Alias -ErrorAction SilentlyContinue
   $device=Get-PnpDevice -InstanceId $instanceId -ErrorAction SilentlyContinue
   if(!$adapter -and !$device){$removed=$true;break}
   Start-Sleep -Milliseconds 250
  }
  if(!$removed){throw 'Wintun orphan removal was not confirmed'}
  @{removed=($removeExit -eq 0);visibleBefore=$visibleBefore;verified=$true} | ConvertTo-Json -Compress
 }
 'cleanup' {
  # Touch only the interface owned by this application, never physical adapters.
  $a=Get-NetAdapter -Name 'QuietVPN-Xray' -ErrorAction SilentlyContinue
  if($a){
   # The owner process must have exited before this operation. Remove only our
   # fixed adapter's configuration, including state left by forced termination.
   Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop
   Get-NetIPAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -in @('172.29.211.1','fd7a:115c:a1e0::1','3fff::1') } | Remove-NetIPAddress -Confirm:$false -ErrorAction Stop
   Get-NetRoute -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object DestinationPrefix -in @('0.0.0.0/0','::/0','0.0.0.0/1','128.0.0.0/1','::/1','8000::/1') | Remove-NetRoute -Confirm:$false -ErrorAction Stop
   $remaining=@(Get-NetRoute -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object DestinationPrefix -in @('0.0.0.0/0','::/0','0.0.0.0/1','128.0.0.0/1','::/1','8000::/1'))
   $addresses=@(Get-NetIPAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -in @('172.29.211.1','fd7a:115c:a1e0::1','3fff::1') })
   if($remaining.Count -or $addresses.Count){throw 'Owned TUN cleanup not confirmed'}
  }
 }
}
