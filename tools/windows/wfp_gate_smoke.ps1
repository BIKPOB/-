param([string]$Bundle='build/windows/x64/runner/Release')
$ErrorActionPreference='Stop'
$engines=Join-Path (Resolve-Path $Bundle) 'engines'
$helper=Join-Path $engines 'quietvpn-wfp-gate.exe'
if(!(Test-Path $helper)){throw 'WFP gate helper missing from Windows bundle'}
& $helper cleanup
if($LASTEXITCODE -ne 0){throw "Initial idempotent WFP cleanup failed: $LASTEXITCODE"}
$network=& (Join-Path $engines 'network.ps1') -Operation network | ConvertFrom-Json
if($network.ambiguous -or $network.foreignVpn -or !$network.physicalInterfaceIndex){throw 'A unique physical route is required for WFP gate test'}
$indices=@($network.physicalInterfaceIndices | Where-Object {$_ -gt 0})
if(!$indices.Count){$indices=@($network.physicalInterfaceIndex)}
function Test-DirectTcp {
 $client=[Net.Sockets.TcpClient]::new()
 try {
  $task=$client.ConnectAsync('1.1.1.1',443)
  if(!$task.Wait(3000)){return $false}
  return $client.Connected
 } catch { return $false } finally { $client.Dispose() }
}
$baseline=Test-DirectTcp
if(!$baseline){throw 'Direct TCP baseline is unavailable; WFP gate behavior cannot be verified'}
$existing=[Net.Sockets.TcpClient]::new()
$existingConnect=$existing.ConnectAsync('1.1.1.1',443)
if(!$existingConnect.Wait(5000) -or !$existing.Connected){$existing.Dispose();throw 'Could not establish the pre-gate TCP flow needed to test established-session blocking'}
$start=[Diagnostics.ProcessStartInfo]::new()
$start.FileName=$helper
$start.UseShellExecute=$false
$start.RedirectStandardInput=$true
$start.RedirectStandardOutput=$true
$start.RedirectStandardError=$true
$argsList=[Collections.Generic.List[string]]::new()
[void]$argsList.Add('install')
foreach($index in $indices){[void]$argsList.Add('--interface-index');[void]$argsList.Add([string]$index)}
foreach($arg in @('--allow',(Join-Path $engines 'xray.exe'),'--allow',(Join-Path $engines 'amneziawg.exe'),'--allow-ip','203.0.113.1')){[void]$argsList.Add($arg)}
foreach($arg in $argsList){[void]$start.ArgumentList.Add($arg)}
$p=[Diagnostics.Process]::new()
$p.StartInfo=$start
if(!$p.Start()){throw 'Could not start WFP gate helper'}
try {
 $ready=$p.StandardOutput.ReadLineAsync()
 if(!$ready.Wait(10000)){throw 'WFP gate did not become ready'}
 if($ready.Result -ne 'READY'){
  $errorText=$p.StandardError.ReadToEnd()
  throw "WFP gate installation failed: $($ready.Result) $errorText"
 }
 if(Test-DirectTcp){throw 'WFP gate did not block a new non-engine connection on the physical interface'}
 $ssl=[Net.Security.SslStream]::new($existing.GetStream(),$false)
 $handshake=$ssl.AuthenticateAsClientAsync('cloudflare-dns.com')
 $handshakeCompleted=$false
 try{$handshakeCompleted=$handshake.Wait(3000)}catch{}
 if($handshakeCompleted -and $handshake.IsCompletedSuccessfully){throw 'WFP packet gate did not block an already-established direct TCP flow'}
 $ssl.Dispose()
 $existing.Dispose()
 $p.StandardInput.WriteLine('release')
 $p.StandardInput.Close()
 if(!$p.WaitForExit(10000)){throw 'WFP gate did not release its dynamic filters'}
 if($p.ExitCode -ne 0){throw "WFP gate exited with code $($p.ExitCode)"}
 if($baseline -and !(Test-DirectTcp)){throw 'Physical-interface traffic did not recover after WFP gate release'}
} finally {
 $existing.Dispose()
 if(!$p.HasExited){$p.Kill();$p.WaitForExit()}
 $p.Dispose()
}
# A helper crash must not silently remove the packet gate: persistent WFP
# filters remain until explicit cleanup or the next Quiet VPN startup.
$crashProcess=[Diagnostics.Process]::new()
$crashProcess.StartInfo=$start
if(!$crashProcess.Start()){throw 'Could not start crash-persistence WFP test'}
try {
 $ready=$crashProcess.StandardOutput.ReadLineAsync()
 if(!$ready.Wait(10000) -or $ready.Result -ne 'READY'){throw 'Persistent WFP gate did not become ready'}
 $crashProcess.Kill()
 if(!$crashProcess.WaitForExit(10000)){throw 'WFP helper did not terminate for crash-persistence test'}
 if(Test-DirectTcp){throw 'Persistent WFP filters were removed when the helper process crashed'}
 & $helper cleanup
 if($LASTEXITCODE -ne 0){throw "Stale WFP cleanup failed: $LASTEXITCODE"}
 if(!(Test-DirectTcp)){throw 'Direct traffic did not recover after persistent WFP cleanup'}
} finally {
 if(!$crashProcess.HasExited){$crashProcess.Kill();$crashProcess.WaitForExit()}
 $crashProcess.Dispose()
}
'Windows WFP gate install, established-flow blocking, crash persistence and cleanup passed.'
