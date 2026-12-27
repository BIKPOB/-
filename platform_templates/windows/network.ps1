param([ValidateSet('network','tunnel','prepare','cleanup','check')][string]$Operation,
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
switch ($Operation) {
 'check' {
  $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
  if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator required' }
  @{admin=$true} | ConvertTo-Json -Compress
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
function Get-WifiChannel([Guid]$InterfaceGuid) {
 try {
  if(!('QuietVpnWlanApi' -as [type])) {
   Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class QuietVpnWlanApi {
 [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
 private struct InterfaceInfo {
  public Guid InterfaceGuid;
  [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string Description;
  public int State;
 }
 [DllImport("wlanapi.dll")] private static extern uint WlanOpenHandle(uint version, IntPtr reserved, out uint negotiated, out IntPtr handle);
 [DllImport("wlanapi.dll")] private static extern uint WlanEnumInterfaces(IntPtr handle, IntPtr reserved, out IntPtr list);
 [DllImport("wlanapi.dll")] private static extern uint WlanQueryInterface(IntPtr handle, ref Guid guid, int opcode, IntPtr reserved, out uint size, out IntPtr data, IntPtr valueType);
 [DllImport("wlanapi.dll")] private static extern void WlanFreeMemory(IntPtr memory);
 [DllImport("wlanapi.dll")] private static extern uint WlanCloseHandle(IntPtr handle, IntPtr reserved);
 public static uint? GetChannel(Guid target) {
  IntPtr handle=IntPtr.Zero, list=IntPtr.Zero, data=IntPtr.Zero;
  uint negotiated=0;
  try {
   if(WlanOpenHandle(2, IntPtr.Zero, out negotiated, out handle)!=0) return null;
   if(WlanEnumInterfaces(handle, IntPtr.Zero, out list)!=0 || list==IntPtr.Zero) return null;
   int count=Marshal.ReadInt32(list);
   int stride=Marshal.SizeOf(typeof(InterfaceInfo));
   for(int i=0;i<count;i++) {
    var info=(InterfaceInfo)Marshal.PtrToStructure(IntPtr.Add(list,8+i*stride),typeof(InterfaceInfo));
    if(info.InterfaceGuid!=target) continue;
    uint size;
    // wlan_intf_opcode_channel_number = 8; result is a ULONG.
    if(WlanQueryInterface(handle,ref target,8,IntPtr.Zero,out size,out data,IntPtr.Zero)!=0 || data==IntPtr.Zero) return null;
    return unchecked((uint)Marshal.ReadInt32(data));
   }
  } catch { return null; }
  finally {
   if(data!=IntPtr.Zero) WlanFreeMemory(data);
   if(list!=IntPtr.Zero) WlanFreeMemory(list);
   if(handle!=IntPtr.Zero) WlanCloseHandle(handle,IntPtr.Zero);
  }
  return null;
 }
}
'@ -ErrorAction Stop | Out-Null
  }
  return [QuietVpnWlanApi]::GetChannel($InterfaceGuid)
 } catch { return $null }
}
function Get-WifiCenterFrequency([Nullable[uint32]]$Channel) {
 if($null -eq $Channel) { return $null }
 # Windows 11 can use 6 GHz, whose channel numbers overlap 2.4/5 GHz.
 # Until the API returns center frequency, keep newer systems unscoped rather than misclassifying 6 GHz.
 if([Environment]::OSVersion.Version.Build -ge 22000) { return $null }
 $c=[int]$Channel
 if($c -ge 1 -and $c -le 13) { return 2407 + (5*$c) }
 if($c -eq 14) { return 2484 }
 if($c -ge 32 -and $c -le 177) { return 5000 + (5*$c) }
 return $null
}
 'check' {
  # Exercise the native WLAN API binding without requiring a Wi-Fi adapter on CI.
  $null=Get-WifiChannel ([guid]::Empty)
  $cases=@(
   @{channel=1;expected=2412}, @{channel=6;expected=2437},
   @{channel=11;expected=2462}, @{channel=14;expected=2484},
   @{channel=36;expected=5180}, @{channel=149;expected=5745},
   @{channel=0;expected=$null}, @{channel=178;expected=$null}
  )
  foreach($case in $cases) {
   $actual=Get-WifiCenterFrequency ([uint32]$case.channel)
   if($null -eq $case.expected) {
    if($null -ne $actual){throw "Unexpected Wi-Fi frequency for channel $($case.channel): $actual"}
   } elseif($actual -ne $case.expected) {
    throw "Wrong Wi-Fi frequency for channel $($case.channel): $actual"
   }
  }
  'Windows WLAN channel helper OK'
 }
 'network' {
  $physical=@(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
  $routes=@(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceIndex -in $physical.ifIndex } | Sort-Object { Get-CombinedMetric $_ })
  $a=if($routes.Count){$physical | Where-Object ifIndex -eq $routes[0].InterfaceIndex | Select-Object -First 1}else{$physical | Select-Object -First 1}
  if(!$a){ @{type='offline';session=''} | ConvertTo-Json -Compress; break }
  $medium=[int]$a.NdisPhysicalMedium
  $type=if($medium -in @(1,9)){'wifi'}elseif($medium -eq 8){'mobile'}else{'ethernet'}
  # Persist only a local hash to distinguish networks on the same adapter.
  $profile=Get-NetConnectionProfile -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue
  $identity=([string]$a.InterfaceGuid)+'|'+([string]$profile.Name)
  $hash=[System.Security.Cryptography.SHA256]::Create()
  try { $session=([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity)))).Replace('-','') } finally { $hash.Dispose() }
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
  @{physicalInterface=[string]$a.Name;physicalInterfaceIndex=[int]$a.ifIndex;physicalInterfaceIndices=@([int[]]$physical.ifIndex);ipv6=$ipv6;forwarding=$forwarding;foreignVpn=(@($external | Where-Object InterfaceAlias -notin @('QuietVPN-Xray','QuietVPN-AWG')).Count -gt 0);type=$type;session=$session;wifiMhz=$wifiMhz;linkMbps=$linkMbps;ownVpn=(@($external | Where-Object InterfaceAlias -in @('QuietVPN-Xray','QuietVPN-AWG')).Count -gt 0);vpnPresent=($external.Count -gt 0);ambiguous=($routes.Count -eq 0 -or ($routes.Count -gt 1 -and (Get-CombinedMetric $routes[0]) -eq (Get-CombinedMetric $routes[1])))} | ConvertTo-Json -Compress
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
 'cleanup' {
  # Touch only the interface owned by this application, never physical adapters.
  $a=Get-NetAdapter -Name 'QuietVPN-Xray' -ErrorAction SilentlyContinue
  if($a){
   # The owner process must have exited before this operation. Remove only our
   # fixed adapter's configuration, including state left by forced termination.
   Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop
   Get-NetIPAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -eq '172.29.211.1' -or $_.IPAddress -eq 'fd7a:115c:a1e0::1','3fff::1' } | Remove-NetIPAddress -Confirm:$false -ErrorAction Stop
   Get-NetRoute -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object DestinationPrefix -in @('0.0.0.0/0','::/0','0.0.0.0/1','128.0.0.0/1','::/1','8000::/1') | Remove-NetRoute -Confirm:$false -ErrorAction Stop
   $remaining=@(Get-NetRoute -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object DestinationPrefix -in @('0.0.0.0/0','::/0','0.0.0.0/1','128.0.0.0/1','::/1','8000::/1'))
   $addresses=@(Get-NetIPAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -eq '172.29.211.1' -or $_.IPAddress -eq 'fd7a:115c:a1e0::1','3fff::1' })
   if($remaining.Count -or $addresses.Count){throw 'Owned TUN cleanup not confirmed'}
  }
 }
}
