# Read-only local report collector. Windows PowerShell 5.1, STA.
# Reads only explicitly copied AEX1 packets and recently changed game save files.
# Does not interact with game input, process memory, network or trade actions.
param([string]$GameRoot = (Join-Path $env:USERPROFILE 'Documents\ArcheRage'),
      [string]$OutputDir = (Join-Path $env:USERPROFILE 'Documents\ArcheRageEconomistDesk\Exports'),
      [string]$DesktopReportDir = (Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'AA Addon Reports'),
      [switch]$ClipboardOnly, [switch]$SelfTest)
$ErrorActionPreference = 'Stop'
if ($SelfTest) {
    $testDir=Join-Path ([IO.Path]::GetTempPath()) ('AE-Bridge-Test-'+[guid]::NewGuid())
    $OutputDir=Join-Path $testDir 'Exports'
    $DesktopReportDir=Join-Path $testDir 'Desktop Reports'
} else {
    Add-Type -AssemblyName System.Windows.Forms
    # In classic conhost selecting text can suspend output and block the collector.
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class AEConsole {
 [DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
 [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
 [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
}
'@
        $handle=[AEConsole]::GetStdHandle(-10)
        [uint32]$mode=0
        if ([AEConsole]::GetConsoleMode($handle,[ref]$mode)) { [void][AEConsole]::SetConsoleMode($handle,(($mode -bor 128) -band 0xffffffbfL)) }
    } catch { }
}
$mutex = [System.Threading.Mutex]::new($false,'Local\ArcheRageEconomistReportBridge052')
if (-not $SelfTest -and -not $mutex.WaitOne(0)) { Write-Host 'Report Bridge already running.'; return }
$utf8 = New-Object System.Text.UTF8Encoding($false,$true)
$null = New-Item -ItemType Directory -Force -Path $OutputDir
$null = New-Item -ItemType Directory -Force -Path $DesktopReportDir
$latestFile=Join-Path $DesktopReportDir 'Economic Report.txt'
$combatFile=Join-Path $DesktopReportDir 'Combat Report.jsonl'
$state = @{}; $seenFiles = @{}; $last = ''; $latestOrder = ''; $latestChecksum = ''; $restoring = $false
$pattern = 'AEX1;([0-9-]{1,100});([0-9]{1,5});([0-9]{1,5});([0-9]{1,7});([0-9]{1,10});([0-9]{1,6});([A-Za-z0-9+/=]{4,9000});END'
$combatIdPattern='(?:[0-9]{8}-[0-9]{6}|time-unavailable)-[0-9]{12}-[0-9]{10}'
$combatPattern='ACR1;('+$combatIdPattern+');([0-9]{1,4});([0-9]{1,4});([0-9]{1,7});([0-9A-F]{2,4000});END'
$combatState=@{}; $combatOrder=''
function Write-LatestReport([string]$Path,[string]$Text) {
    $tmp=$Path+'.tmp'
    [IO.File]::WriteAllText($tmp,$Text,$utf8)
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp,$Path,[NullString]::Value) }
    else { [IO.File]::Move($tmp,$Path) }
}
function Receive-CombatPacket([Text.RegularExpressions.Match]$Match) {
    $id=$Match.Groups[1].Value
    if ($id -ceq $combatOrder -or ($id -notlike 'time-unavailable-*' -and $combatOrder -notlike 'time-unavailable-*' -and
        [string]::CompareOrdinal($id,$combatOrder) -lt 0)) { return }
    $part=[int]$Match.Groups[2].Value; $total=[int]$Match.Groups[3].Value; $size=[int]$Match.Groups[4].Value
    $hex=$Match.Groups[5].Value
    if ($size -lt 1 -or $size -gt 4000000 -or $total -ne [Math]::Ceiling($size/2000.0) -or $part -lt 1 -or $part -gt $total -or
        $hex.Length -ne 2*[Math]::Min(2000,$size-2000*($part-1))) { throw 'Invalid combat packet' }
    if (-not $combatState.ContainsKey($id)) {
        if ($combatState.Count -ge 4) { $combatState.Remove(($combatState.Keys | Sort-Object | Select-Object -First 1)) }
        $combatState[$id]=@{ size=$size; parts=@{} }
    }
    $s=$combatState[$id]
    if ($s.size -ne $size -or ($s.parts.ContainsKey($part) -and $s.parts[$part] -cne $hex)) { throw 'Conflicting combat packet' }
    $s.parts[$part]=$hex
    if ($s.parts.Count -ne $total) { return }
    $bytes=New-Object byte[] $size
    for ($p=1;$p -le $total;$p++) {
        $chunk=$s.parts[$p]; $offset=2000*($p-1)
        for ($i=0;$i -lt $chunk.Length;$i+=2) { $bytes[$offset+($i -shr 1)]=[Convert]::ToByte($chunk.Substring($i,2),16) }
    }
    $text=$utf8.GetString($bytes)
    $nl=$text.IndexOf("`n")
    if ($nl -lt 0 -or -not $text.EndsWith("`n")) { throw 'Incomplete combat report' }
    $header=ConvertFrom-Json -InputObject $text.Substring(0,$nl)
    if ($header.kind -cne 'report' -or $header.report_id -cne $id -or $header.rows -ne ([regex]::Matches($text,"`n").Count-1)) { throw 'Invalid combat report header' }
    Write-LatestReport $combatFile $text
    $script:combatOrder=$id
    foreach ($key in @($combatState.Keys)) { if ([string]::CompareOrdinal($key,$id) -le 0) { $combatState.Remove($key) } }
    Write-Host "COMPLETE (combat): $($header.rows) rows -> $combatFile" -ForegroundColor Green
}
# Join fragments of LevelDB logical records before matching packet text.
function Read-GameJournal([string]$path) {
    $stream=[IO.File]::Open($path,'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $limit=$stream.Length
        $pos=[long]$seenFiles[$path]
        if ($limit -lt $pos) { $pos=0 }
        $null=$stream.Seek($pos,'Begin')
        $reader=[IO.BinaryReader]::new($stream)
        $record=[IO.MemoryStream]::new()
        try {
            $pending=$false
            while ($pos+7 -le $limit) {
                $remaining=32768-($pos%32768)
                if ($remaining -lt 7) {
                    $pos+=$remaining
                    $null=$stream.Seek($pos,'Begin')
                    continue
                }
                $null=$reader.ReadUInt32()
                $length=$reader.ReadUInt16()
                $type=$reader.ReadByte()
                if ($type -eq 0 -and $length -eq 0) {
                    if ($pos+$remaining -ge $limit) { break }
                    $pos+=$remaining
                    $null=$stream.Seek($pos,'Begin')
                    continue
                }
                if ($type -notin 1,2,3,4 -or $length+7 -gt $remaining) { throw "Invalid journal record at $pos" }
                if ($pos+7+$length -gt $limit) { break }
                $fragment=$reader.ReadBytes($length)
                if ($fragment.Length -ne $length) { break }
                if ($type -in 1,2) { $record.SetLength(0); $pending=$true }
                if ($pending) { $record.Write($fragment,0,$length) }
                $pos+=7+$length
                if ($type -in 1,4) {
                    if ($pending) {
                        $value=[Text.Encoding]::ASCII.GetString($record.GetBuffer(),0,[int]$record.Length)
                        foreach ($match in [regex]::Matches($value,$pattern)) { Receive-Packet $match.Value ('SaveData '+$path) }
                        foreach ($match in [regex]::Matches($value,$combatPattern)) { Receive-CombatPacket $match }
                    }
                    $pending=$false
                    $seenFiles[$path]=$pos
                }
            }
        } finally { $record.Dispose() }
    } finally { $stream.Dispose() }
}
function Expand-Report([string]$Base64,[int]$Size,[uint64]$ExpectedSum,[int]$Rows,[string]$Id) {
    $compressed = [Convert]::FromBase64String($Base64)
    $out = New-Object byte[] $Size
    $i=0; $j=0; $a=1L; $b=0L
    while ($j -lt $Size) {
        if ($i -ge $compressed.Length) { throw 'Truncated compressed data' }
        $flags=[int]$compressed[$i]; $i++
        for($bit=0;$bit -lt 8 -and $j -lt $Size;$bit++) {
            if (($flags -band (1 -shl $bit)) -ne 0) {
                if ($i+1 -ge $compressed.Length) { throw 'Truncated match' }
                $v=[int]$compressed[$i]*256+[int]$compressed[$i+1]; $i+=2
                $dist=1+($v -shr 5); $count=3+($v -band 31)
                if ($dist -gt $j -or $j+$count -gt $Size) { throw 'Invalid match' }
                for($k=0;$k -lt $count;$k++) { $out[$j]=$out[$j-$dist]; $j++ }
            } else {
                if ($i -ge $compressed.Length) { throw 'Truncated literal' }
                $out[$j]=$compressed[$i]; $j++; $i++
            }
        }
    }
    if ($i -ne $compressed.Length) { throw 'Unexpected trailing data' }
    foreach($v in $out) { $a=($a+$v)%65521; $b=($b+$a)%65521 }
    if ([uint64]($b*65536+$a) -ne $ExpectedSum) { throw 'Checksum mismatch' }
    $raw=$utf8.GetString($out); $lines=@($raw -split "`n")
    if ($lines.Count -ne $Rows) { throw 'Row count mismatch' }
    $sizes=@{AE3=14; AEL=11; AEH=12; AEM=6; AEI=11; AED=4; AEB=10}
    $manifests=@{}; $slots=@{}
    foreach($line in $lines) {
        $f=$line.Split(';'); $kind=$f[0]
        $extendedBid=$kind -eq 'AEB' -and $f.Count -eq 12 -and $f[9] -cmatch '^(\?|[0-9]+)$' -and $f[10] -cmatch '^[01]$'
        if ((-not $extendedBid -and (-not $sizes.ContainsKey($kind) -or $f.Count -ne $sizes[$kind])) -or $f[-1] -ne 'END') { throw 'Invalid protocol row' }
        if($kind -eq 'AEM') { $key=$f[1]+'|'+$f[2]; if($manifests.ContainsKey($key)){throw 'Duplicate inventory manifest'}; $manifests[$key]=@([int]$f[3],[int]$f[4]) }
        if($kind -eq 'AEI') { $key=$f[1]+'|'+$f[2]; if(-not $slots.ContainsKey($key)){$slots[$key]=@{}}; $slot=[int]$f[3]; if($slots[$key].ContainsKey($slot)){throw 'Duplicate inventory slot'}; $slots[$key][$slot]=$true }
    }
    foreach($key in $manifests.Keys){$m=$manifests[$key]; $n=0; if($slots.ContainsKey($key)){$n=$slots[$key].Count; foreach($slot in $slots[$key].Keys){if($slot -lt 1 -or $slot -gt $m[0]){throw 'Inventory slot out of range'}}}; if($n -ne $m[1]){throw 'Incomplete inventory snapshot'}}
    foreach($key in $slots.Keys){if(-not $manifests.ContainsKey($key)){throw 'Inventory manifest missing'}}
    # Standard existing AEP/AEZ protocol for Market Desk (<=200 rows per block).
    $blocks=New-Object 'System.Collections.Generic.List[string]'
    $total=[int][Math]::Ceiling($lines.Count/100.0)
    for($p=1;$p -le $total;$p++){
        $start=($p-1)*100; $end=[Math]::Min($p*100,$lines.Count)-1; $part=@($lines[$start..$end]); $count=$part.Count
        $blocks.Add("AEP;$Id;$p;$total;$count;END`r`n"+($part -join "`r`n")+"`r`nAEZ;$Id;$p;$count;END")
    }
    return ($blocks -join "`r`n")
}
function Save-EconomistArchive([string]$ReportPath) {
    if ($SelfTest) { return }
    try {
        $scriptPath=Join-Path $PSScriptRoot 'Archive.py'
        $params=@('-I',$scriptPath)
        if ($ReportPath) { $params += $ReportPath }
        if (Get-Command py.exe -ErrorAction SilentlyContinue) { & py.exe -3 @params }
        elseif (Get-Command python.exe -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch 'WindowsApps' }) { & python.exe @params }
        else { throw 'Install Python 3.9+ for SQLite. TXT export remains active.' }
        if ($LASTEXITCODE -ne 0) { throw 'Check Archive.py output. Original TXT retained.' }
    } catch { Write-Warning $_.Exception.Message }
}
function Receive-Packet([string]$Packet,[string]$Source) {
    $m=[regex]::Match($Packet,'^'+$pattern+'$'); if(-not $m.Success){return}
    $id=$m.Groups[1].Value; $p=[int]$m.Groups[2].Value; $total=[int]$m.Groups[3].Value; $size=[int]$m.Groups[4].Value; $sum=[uint64]$m.Groups[5].Value; $rows=[int]$m.Groups[6].Value; $payload=$m.Groups[7].Value
    if($total -lt 1 -or $total -gt 10000 -or $p -lt 1 -or $p -gt $total -or $size -lt 1 -or $size -gt 4000000 -or $rows -lt 1 -or $rows -gt 200000 -or $sum -gt 4294967295){throw 'Packet bounds'}
    if(-not $state.ContainsKey($id) -and (Test-Path -LiteralPath (Join-Path $OutputDir ('AE_full_'+$id+'.txt')))){return}
    if(-not $state.ContainsKey($id)){$state[$id]=@{total=$total;size=$size;sum=$sum;rows=$rows;parts=@{};done=$false;conflict=$false}}
    $s=$state[$id]; if($s.conflict){return}; if($s.total -ne $total -or $s.size -ne $size -or $s.sum -ne $sum -or $s.rows -ne $rows){$s.conflict=$true;throw 'Report metadata conflict'}
    if($s.parts.ContainsKey($p)){if($s.parts[$p] -cne $payload){$s.conflict=$true;throw 'Conflicting packet'};if($s.done -or $s.parts.Count -lt $total){return}}
    
    if(-not $restoring){
        $dir=Join-Path $OutputDir ('packed-'+$id);$null=New-Item -ItemType Directory -Force -Path $dir
        [IO.File]::WriteAllText((Join-Path $dir ('part-{0:D5}.txt' -f $p)),$Packet,$utf8)
    }
    $s.parts[$p]=$payload
    if (-not $restoring -and ($s.parts.Count -eq 1 -or $s.parts.Count % 10 -eq 0 -or $s.parts.Count -eq $total)) {
        Write-Host ("Receiving {0}: {1}/{2} packets" -f $id,$s.parts.Count,$total)
    }
    if($Source -eq 'clipboard'){Write-Host ("Clipboard: {0}/{1}; part {2}" -f $s.parts.Count,$total,$p); if($s.parts.Count -lt $total){try{[Console]::Beep(850,80)}catch{}}}
    if($s.parts.Count -eq $total -and -not $s.done){
        $all=@(for($k=1;$k -le $total;$k++){if(-not $s.parts.ContainsKey($k)){throw 'Missing packet'};$s.parts[$k]}) -join ''
        $text=Expand-Report $all $size $sum $rows $id
        $dest=Join-Path $OutputDir ('AE_full_'+$id+'.txt'); [IO.File]::WriteAllText($dest+'.tmp',$text,$utf8); Move-Item -LiteralPath ($dest+'.tmp') -Destination $dest -Force
        # Do not let an older saved report replace a more recent report on this run.
        $order=$id.Split('-')[0]; $latest=$latestFile
        if($order -ge $latestOrder -and (-not $restoring -or -not (Test-Path -LiteralPath $latest))){ Write-LatestReport $latest $text
            $script:latestOrder=$order; $script:latestChecksum=[string]$sum
        }
        if (-not $SelfTest -and -not $restoring -and $Source -like 'SaveData *' -and $order -eq $script:latestOrder -and $text -match '(?m)^AED;[^;]+;VISIBLE_PAGES_START_430;END\r?$') {
            try {
                $age=((Get-Date)-[datetime]::ParseExact($order,'yyyyMMddHHmmss',[Globalization.CultureInfo]::InvariantCulture)).TotalSeconds
                if ([Math]::Abs($age) -le 120) {
                    $exe=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                    $scriptFile=Join-Path $PSScriptRoot 'Auto.ps1'
                    Start-Process -FilePath $exe -ArgumentList ('-NoProfile -STA -ExecutionPolicy Bypass -File "'+$scriptFile+'"') -WindowStyle Minimized
                } else {Write-Warning 'Clock difference or delayed request. Use Economist Auto shortcut.'}
            } catch {Write-Warning $_.Exception.Message}
        }
        Save-EconomistArchive $dest
        $s.done=$true; Write-Host "COMPLETE ($Source): $rows rows -> $dest" -ForegroundColor Green
        if(-not $restoring -and -not $SelfTest){try{[Console]::Beep(1250,220)}catch{try{[System.Media.SystemSounds]::Asterisk.Play()}catch{}}}
    }
}
try {
    if ($SelfTest) {
        $path=Join-Path $testDir '000001.log'
        $packet=[Text.Encoding]::ASCII.GetBytes('AEX1;20260101000000-1-1;1;1;51;568396663;1;AEFFQjsyMDI2AC0wMS0wMSAwADA6MDA6MDA7ADc7MDtUZXN0ADsxMjM7MTsxADIzOzE1MDA7AEVORA==;END')
        $prefix=New-Object byte[] 32761
        [Array]::Copy($packet,0,$prefix,32745,16)
        $stream=[IO.File]::Open($path,'Create','Write','ReadWrite')
        try {
            $w=[IO.BinaryWriter]::new($stream)
            $w.Write([uint32]0);$w.Write([uint16]32761);$w.Write([byte]2);$w.Write($prefix);$w.Flush()
            Read-GameJournal $path
            if (Test-Path $latestFile) { throw 'Partial report published' }
            $w.Write([uint32]0);$w.Write([uint16]($packet.Length-16));$w.Write([byte]4)
            $w.Write($packet,16,$packet.Length-16);$w.Flush()
            Read-GameJournal $path
            Read-GameJournal $path
            if (-not (Test-Path $latestFile)) { throw 'Live journal test failed' }
            $result=[IO.File]::ReadAllText($latestFile)
            if (-not $result.Contains('AEB;2026-01-01 00:00:00;7;0;Test;123;1;123;1500;END')) { throw 'Decoded report mismatch' }
            if (@(Get-ChildItem $OutputDir -Filter 'AE_full_*.txt').Count -ne 1) { throw 'Duplicate report' }
        } finally { $stream.Dispose() }
        $legacy='AEB;2026-01-01 00:00:00;7;0;Test;123;1;123;1500;END'
        $extended='AEB;2026-01-01 00:00:00;7;0;Test;124;1;123;1500;3600;1;END'
        $raw=$utf8.GetBytes($legacy+"`n"+$extended)
        $literal=New-Object 'System.Collections.Generic.List[byte]'
        $a=1L; $b=0L
        for($i=0;$i -lt $raw.Length;$i++) {
            if($i%8 -eq 0){$literal.Add(0)}
            $literal.Add($raw[$i]); $a=($a+$raw[$i])%65521; $b=($b+$a)%65521
        }
        $mixed=Expand-Report ([Convert]::ToBase64String($literal.ToArray())) $raw.Length ([uint64]($b*65536+$a)) 2 '20260101000000-2-1'
        if(-not $mixed.Contains($legacy) -or -not $mixed.Contains($extended)){throw 'Mixed AEB compatibility test failed'}
        $combatJournal=Join-Path $testDir '000002.log'
        $stream=[IO.File]::Open($combatJournal,'Create','Write','ReadWrite')
        try {
            $w=[IO.BinaryWriter]::new($stream)
            function Add-CombatTestPart([string]$Id,[byte[]]$Raw,[int]$Part) {
                $offset=2000*($Part-1);$length=[Math]::Min(2000,$Raw.Length-$offset)
                $hex=[BitConverter]::ToString($Raw,$offset,$length).Replace('-','')
                $payload=[Text.Encoding]::ASCII.GetBytes(('ACR1;{0};{1};{2};{3};{4};END' -f $Id,$Part,[Math]::Ceiling($Raw.Length/2000.0),$Raw.Length,$hex))
                $w.Write([uint32]0);$w.Write([uint16]$payload.Length);$w.Write([byte]1);$w.Write($payload);$w.Flush()
                Read-GameJournal $combatJournal
            }
            $id='20260101-000000-000000000001-0000000001'
            $body='{"kind":"event","name":"'+([string][char]0x416)*1000+'"}'
            $text='{"kind":"report","report_id":"'+$id+'","rows":1}'+"`n"+$body+"`n"
            $raw=$utf8.GetBytes($text)
            Add-CombatTestPart $id $raw 2
            if (Test-Path -LiteralPath $combatFile) { throw 'Partial combat report published' }
            Add-CombatTestPart $id $raw 1
            if ([IO.File]::ReadAllText($combatFile) -cne $text) { throw 'Combat report mismatch' }
            $newId='20260101-000000-000000000002-0000000002'
            $newText='{"kind":"report","report_id":"'+$newId+'","rows":0}'+"`n"
            Add-CombatTestPart $newId ($utf8.GetBytes($newText)) 1
            Add-CombatTestPart $id $raw 1
            Add-CombatTestPart $id $raw 2
            if ([IO.File]::ReadAllText($combatFile) -cne $newText -or [IO.File]::ReadAllText($latestFile) -cne $result) {
                throw 'Latest reports not preserved independently'
            }
        } finally { $stream.Dispose() }
        Write-Host 'Report Bridge self-test passed.' -ForegroundColor Green
        return
    }
    Save-EconomistArchive ''
    $started=Get-Date; $lastScan=[datetime]::MinValue
    Write-Host 'AA Report Bridge (Combat Analyst and Economist). Leave running for exports.'
    Write-Host "Latest reports: $DesktopReportDir"
    Write-Host "Economist archive: $OutputDir"
    Write-Host 'Keep the auction open during scan. A completed scan publishes a report. Waiting for SaveData...'
    # Only recover partials from this day; existing full reports stay on disk.
    $desktopReport=$latestFile
    if (-not (Test-Path -LiteralPath $desktopReport)) {
        $archived=Get-ChildItem -LiteralPath $OutputDir -File -Filter 'AE_full_*.txt' |
            Sort-Object Name -Descending | Select-Object -First 1
        if ($archived) { Write-LatestReport $desktopReport ([IO.File]::ReadAllText($archived.FullName,$utf8)) }
    }
    if(Test-Path -LiteralPath $desktopReport){
        $header=Get-Content -LiteralPath $desktopReport -TotalCount 1
        if($header -match '^AEP;([0-9]{14})-'){ $latestOrder=$Matches[1] }
    }
    if (Test-Path -LiteralPath $combatFile) {
        try {
            $header=Get-Content -LiteralPath $combatFile -Encoding UTF8 -TotalCount 1 | ConvertFrom-Json
            if ($header.kind -ceq 'report' -and $header.report_id -cmatch ('^'+$combatIdPattern+'$')) { $combatOrder=$header.report_id }
        } catch { Write-Warning $_.Exception.Message }
    }
    $restoring=$true
    Get-ChildItem -LiteralPath $OutputDir -Directory -Filter 'packed-*' | Where-Object {$_.LastWriteTime -gt $started.AddDays(-1)} | Sort-Object Name | ForEach-Object {
        if(Test-Path -LiteralPath (Join-Path $OutputDir ('AE_full_'+$_.Name.Substring(7)+'.txt'))){return}; Get-ChildItem -LiteralPath $_.FullName -File -Filter 'part-*.txt' | Sort-Object Name | ForEach-Object {try{Receive-Packet ([IO.File]::ReadAllText($_.FullName)) 'recovery'}catch{Write-Warning $_.Exception.Message}}
    }
    $restoring=$false
    while($true){
        try{
            $t=[Windows.Forms.Clipboard]::GetText([Windows.Forms.TextDataFormat]::UnicodeText).Trim()
            if ($t -and $t -ne $last) {
                if ($t.StartsWith('AEB1|')) {
                    $pieces = $t.Split('|')
                    if ($pieces.Count -lt 3 -or $pieces[-1] -ne 'END_BUNDLE') {
                        Write-Warning 'Incomplete clipboard group. Copy the full text again.'
                    } else {
                        $packets = @($pieces[1..($pieces.Count-2)])
                        $bad = @($packets | Where-Object { -not [regex]::IsMatch($_, '^'+$pattern+'$') })
                        if ($bad.Count) { Write-Warning 'Invalid clipboard group.' }
                        else { foreach ($packet in $packets) { Receive-Packet $packet 'clipboard-group' } }
                    }
                } elseif ($t.StartsWith('AEX1;')) {
                    if ([regex]::IsMatch($t,'^'+$pattern+'$')) { Receive-Packet $t 'clipboard' }
                    else { Write-Warning 'Clipboard packet truncated.' }
                }
                $last=$t
            }
        }catch{Write-Warning $_.Exception.Message}
        if (-not $ClipboardOnly -and ((Get-Date)-$lastScan).TotalSeconds -ge 2) {
            $lastScan=Get-Date
            foreach ($journal in @(Get-ChildItem -Path (Join-Path $GameRoot 'USER*\udf\*.log') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+\.log$' } | Sort-Object Name)) {
                try { Read-GameJournal $journal.FullName }
                catch { if ($lastErrorText -ne $_.Exception.Message) { Write-Warning $_.Exception.Message; $lastErrorText=$_.Exception.Message } }
            }
        }
        Start-Sleep -Milliseconds 100
    }
} finally {
    if ($SelfTest) { if (Test-Path $testDir) { Remove-Item -LiteralPath $testDir -Recurse -Force } }
    else { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
