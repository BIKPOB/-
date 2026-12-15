param([string]$Bundle='build/windows/x64/runner/Release')
$ErrorActionPreference='Stop'
$engines=Join-Path (Resolve-Path $Bundle) 'engines'
$helper=Join-Path $engines 'quietvpn-wfp-gate.exe'
if(!(Test-Path $helper)){throw 'WFP gate helper missing from Windows bundle'}
$network=& (Join-Path $engines 'network.ps1') -Operation network | ConvertFrom-Json
if($network.ambiguous -or $network.foreignVpn -or !$network.physicalInterfaceIndex){throw 'A unique physical interface is required for WFP gate test'}
function Test-DirectTcp {
 $client=[Net.Sockets.TcpClient]::new()
 try {
  $task=$client.ConnectAsync('1.1.1.1',443)
  if(!$task.Wait(3000)){return $false}
  return $client.Connected
 } catch { return $false } finally { $client.Dispose() }
}
$baseline=Test-DirectTcp
$start=[Diagnostics.ProcessStartInfo]::new()
$start.FileName=$helper
$start.UseShellExecute=$false
$start.RedirectStandardInput=$true
$start.RedirectStandardOutput=$true
$start.RedirectStandardError=$true
foreach($arg in @('install','--interface-index',[string]$network.physicalInterfaceIndex,'--allow',(Join-Path $engines 'xray.exe'),'--allow',(Join-Path $engines 'amneziawg.exe'))){[void]$start.ArgumentList.Add($arg)}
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
 if($baseline -and (Test-DirectTcp)){throw 'WFP gate did not block a non-engine process on the physical interface'}
 $p.StandardInput.WriteLine('release')
 $p.StandardInput.Close()
 if(!$p.WaitForExit(10000)){throw 'WFP gate did not release its dynamic filters'}
 if($p.ExitCode -ne 0){throw "WFP gate exited with code $($p.ExitCode)"}
 if($baseline -and !(Test-DirectTcp)){throw 'Physical-interface traffic did not recover after WFP gate release'}
} finally {
 if(!$p.HasExited){$p.Kill();$p.WaitForExit()}
 $p.Dispose()
}
'Windows WFP dynamic gate install/release passed.'
