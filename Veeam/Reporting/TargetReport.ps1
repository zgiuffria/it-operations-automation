#requires -Version 5.1
<#
.SYNOPSIS
Creates a read-only HTML/CSV inventory of Veeam Backup & Replication jobs, protected objects, job relationships, target repositories, and reported target capacity.

.DESCRIPTION
Connects to one or more Veeam Backup & Replication (VBR) servers with the supported
Veeam PowerShell module/snap-in. It only invokes Get-* cmdlets and object getter
methods; it does not start, stop, enable, disable, or modify jobs or repositories.

The primary output is a self-contained HTML report with summary cards, capacity
bars, filters, and expandable protected-object lists. CSV and JSON exports are also
created for analysis or archival.

Run this on a VBR server, or on a Windows management workstation that has the Veeam
Backup & Replication Console/PowerShell components installed and network access to
each VBR server.

.PARAMETER VBRServer
One or more VBR server FQDNs or names. If omitted, the script prompts for a
server name, comma-separated server names, or a server-list text file. Press Enter
at the prompt to use localhost.

.PARAMETER ServerListPath
Optional path to a text file containing VBR server names. Use one server per line;
comma-separated names are also accepted. Blank lines and lines beginning with # are
ignored. This parameter can be used instead of, or together with, -VBRServer.

.PARAMETER OutputFolder
Folder in which to create the HTML, CSV, JSON, and collection log files.
Default: .\Veeam-Job-Report-<timestamp>

.PARAMETER Credential
Optional PSCredential. If omitted, the script securely prompts once. The credential
is held only in process memory and is not written to the report or script.

.PARAMETER UseCurrentWindowsCredential
Attempts each connection without an explicit PSCredential. This is useful when the
current account already has the necessary Veeam permissions. If a connection fails,
the script prompts for a credential and retries that server.

.PARAMETER OpenReport
Open the generated HTML report in the default browser.

.EXAMPLE
.\Veeam-Job-Target-Report.ps1 -VBRServer vbr01.contoso.mil,vbr02.contoso.mil -OpenReport

.EXAMPLE
.\Veeam-Job-Target-Report.ps1 -VBRServer localhost -UseCurrentWindowsCredential

.EXAMPLE
.\Veeam-Job-Target-Report.ps1 -ServerListPath .\VBRServers.txt -UseCurrentWindowsCredential

.EXAMPLE
.\Veeam-Job-Target-Report.ps1
Prompts for a server or text file; pressing Enter selects localhost.

.NOTES
- Designed for Veeam Backup & Replication 12.x/13.x PowerShell components.
- Generic List[T] results are converted with .ToArray() for Windows PowerShell/.NET compatibility.
- Capacity is Veeam's last reported/cached repository capacity, not a live storage scan.
- Object storage quotas and some cloud/provider-managed targets may not expose a finite
  capacity through VBR; these are explicitly shown as "Not reported/provider-managed".
- Tape capacity is media-dependent; tape targets are reported by media pool, and no
  single fixed pool capacity is asserted.
- Exact coverage varies by installed Veeam version and licensed workload types. The
  collection log identifies unavailable cmdlets and fields.
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string[]]$VBRServer,

    [Alias('ServerFile','ServerList')]
    [string]$ServerListPath,

    [string]$OutputFolder,

    [System.Management.Automation.PSCredential]$Credential,

    [switch]$UseCurrentWindowsCredential,

    [switch]$OpenReport
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-CollectionLog {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR')][string]$Level = 'INFO')
    $entry = '[{0:u}] [{1}] {2}' -f (Get-Date), $Level, $Message
    $script:CollectionLog.Add($entry) | Out-Null
    if ($Level -eq 'WARN') { Write-Warning $Message }
    elseif ($Level -eq 'ERROR') { Write-Error $Message -ErrorAction Continue }
    else { Write-Verbose $Message }
}

function Get-PropertyValue {
    param(
        [Parameter(Mandatory = $false)]$InputObject,
        [Parameter(Mandatory = $true)][string[]]$Names
    )
    if ($null -eq $InputObject) { return $null }
    foreach ($name in $Names) {
        $property = $InputObject.PSObject.Properties[$name]
        if ($null -ne $property) {
            try {
                $value = $property.Value
                if ($null -ne $value -and [string]$value -ne '') { return $value }
            } catch { }
        }
    }
    return $null
}

function Invoke-Getter {
    param($InputObject, [string[]]$MethodNames)
    if ($null -eq $InputObject) { return $null }
    foreach ($methodName in $MethodNames) {
        $method = $InputObject.PSObject.Methods[$methodName]
        if ($null -ne $method) {
            try { return $method.Invoke() } catch { }
        }
    }
    return $null
}

function ConvertTo-NameList {
    param($Value)
    $result = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Value) { return @() }
    foreach ($item in @($Value)) {
        if ($null -eq $item) { continue }
        if ($item -is [string]) { $name = $item }
        else {
            $name = Get-PropertyValue -InputObject $item -Names @('Name','DisplayName','Path','HostName','DnsName','Description')
            if (-not $name) { $name = [string]$item }
        }
        if ($name -and $name -notmatch '^Veeam\.') { $result.Add([string]$name) | Out-Null }
    }
    return @($result | Select-Object -Unique)
}

function Format-Bytes {
    param([Nullable[double]]$Bytes)
    if ($null -eq $Bytes -or $Bytes -lt 0) { return 'Not reported' }
    $units = @('B','KiB','MiB','GiB','TiB','PiB','EiB')
    $value = [double]$Bytes
    $index = 0
    while ($value -ge 1024 -and $index -lt ($units.Count - 1)) { $value /= 1024; $index++ }
    if ($index -eq 0) { return ('{0:N0} {1}' -f $value, $units[$index]) }
    return ('{0:N2} {1}' -f $value, $units[$index])
}

function ConvertTo-NullableDouble {
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        $number = [double]$Value
        if ($number -ge 0) { return $number }
    } catch { }
    return $null
}

function Get-RepositorySpaceFromObject {
    param($Repository)
    $totalNames = @('CachedTotalSpace','TotalSpace','Capacity','TotalCapacity','SizeLimit','Quota')
    $freeNames  = @('CachedFreeSpace','FreeSpace','AvailableSpace','FreeCapacity','Available')

    $total = ConvertTo-NullableDouble (Get-PropertyValue $Repository $totalNames)
    $free  = ConvertTo-NullableDouble (Get-PropertyValue $Repository $freeNames)

    if ($null -eq $total -or $null -eq $free) {
        $container = Invoke-Getter $Repository @('GetContainer','GetRepositoryContainer')
        if ($null -ne $container) {
            if ($null -eq $total) { $total = ConvertTo-NullableDouble (Get-PropertyValue $container $totalNames) }
            if ($null -eq $free)  { $free  = ConvertTo-NullableDouble (Get-PropertyValue $container $freeNames) }
        }
    }

    $used = $null
    $percent = $null
    if ($null -ne $total -and $null -ne $free -and $total -gt 0) {
        $used = [math]::Max(0, $total - $free)
        $percent = [math]::Round(($used / $total) * 100, 1)
    }
    [pscustomobject]@{ TotalBytes=$total; FreeBytes=$free; UsedBytes=$used; UsedPercent=$percent }
}

function Get-RepositoryInventory {
    $inventory = New-Object System.Collections.Generic.List[object]

    if (Get-Command Get-VBRBackupRepository -ErrorAction SilentlyContinue) {
        foreach ($repo in @(Get-VBRBackupRepository)) {
            $space = Get-RepositorySpaceFromObject $repo
            $inventory.Add([pscustomobject]@{
                Id = [string](Get-PropertyValue $repo @('Id','Uid','Guid'))
                Name = [string](Get-PropertyValue $repo @('Name'))
                Type = [string](Get-PropertyValue $repo @('Type','TypeDisplay','Kind'))
                Path = [string](Get-PropertyValue $repo @('Path','FriendlyPath','Folder','Description'))
                IsScaleOut = $false
                Parent = ''
                TotalBytes = $space.TotalBytes
                FreeBytes = $space.FreeBytes
                UsedBytes = $space.UsedBytes
                UsedPercent = $space.UsedPercent
                CapacityNote = if ($null -eq $space.TotalBytes) { 'Capacity not exposed by this repository object.' } else { 'Veeam cached/reported capacity.' }
                RawObject = $repo
            }) | Out-Null
        }

        try {
            $sobrs = @(Get-VBRBackupRepository -ScaleOut -ErrorAction Stop)
            foreach ($sobr in $sobrs) {
                $extentRows = New-Object System.Collections.Generic.List[object]
                if (Get-Command Get-VBRRepositoryExtent -ErrorAction SilentlyContinue) {
                    try {
                        foreach ($extent in @(Get-VBRRepositoryExtent -Repository $sobr)) {
                            $extentRepo = Get-PropertyValue $extent @('Repository','Repo')
                            if ($null -eq $extentRepo) { $extentRepo = $extent }
                            $extentSpace = Get-RepositorySpaceFromObject $extentRepo
                            $extentName = Get-PropertyValue $extentRepo @('Name')
                            if (-not $extentName) { $extentName = Get-PropertyValue $extent @('Name') }
                            $extentRows.Add([pscustomobject]@{ Name=[string]$extentName; Space=$extentSpace }) | Out-Null
                        }
                    } catch { Write-CollectionLog "Could not enumerate SOBR extents for '$($sobr.Name)': $($_.Exception.Message)" WARN }
                }
                $known = @($extentRows | Where-Object { $null -ne $_.Space.TotalBytes })
                $total = $null; $free = $null; $used = $null; $percent = $null
                if ($known.Count -gt 0) {
                    $total = [double](($known | ForEach-Object { $_.Space.TotalBytes } | Measure-Object -Sum).Sum)
                    $freeValues = @($known | ForEach-Object { $_.Space.FreeBytes } | Where-Object { $null -ne $_ })
                    if ($freeValues.Count -eq $known.Count) { $free = [double](($freeValues | Measure-Object -Sum).Sum) }
                    $used = [math]::Max(0, $total - $free)
                    if ($total -gt 0) { $percent = [math]::Round(($used / $total) * 100, 1) }
                }
                $extentText = (@($extentRows | ForEach-Object { '{0}: {1} total, {2} free' -f $_.Name,(Format-Bytes $_.Space.TotalBytes),(Format-Bytes $_.Space.FreeBytes) }) -join '; ')
                $inventory.Add([pscustomobject]@{
                    Id = [string](Get-PropertyValue $sobr @('Id','Uid','Guid'))
                    Name = [string](Get-PropertyValue $sobr @('Name'))
                    Type = 'Scale-out backup repository'
                    Path = $extentText
                    IsScaleOut = $true
                    Parent = ''
                    TotalBytes = $total
                    FreeBytes = $free
                    UsedBytes = $used
                    UsedPercent = $percent
                    CapacityNote = if ($known.Count -gt 0) { 'Aggregate of performance extents with reported capacity. Capacity/archive tiers may be provider-managed and are not added unless VBR exposes a finite value.' } else { 'No finite extent capacity was reported.' }
                    RawObject = $sobr
                }) | Out-Null
            }
        } catch { Write-CollectionLog "Scale-out repository enumeration unavailable: $($_.Exception.Message)" WARN }
    }

    if (Get-Command Get-VBRObjectStorageRepository -ErrorAction SilentlyContinue) {
        try {
            foreach ($repo in @(Get-VBRObjectStorageRepository)) {
                if (@($inventory | Where-Object Name -eq $repo.Name).Count -gt 0) { continue }
                $space = Get-RepositorySpaceFromObject $repo
                $inventory.Add([pscustomobject]@{
                    Id=[string](Get-PropertyValue $repo @('Id','Uid','Guid')); Name=[string]$repo.Name
                    Type='Object storage repository'; Path=[string](Get-PropertyValue $repo @('Folder','BucketName','ContainerName','Description'))
                    IsScaleOut=$false; Parent=''; TotalBytes=$space.TotalBytes; FreeBytes=$space.FreeBytes
                    UsedBytes=$space.UsedBytes; UsedPercent=$space.UsedPercent
                    CapacityNote=if ($null -eq $space.TotalBytes) { 'Not reported/provider-managed. Verify provider quota separately if a hard limit is configured.' } else { 'Veeam reported capacity/quota.' }
                    RawObject=$repo
                }) | Out-Null
            }
        } catch { Write-CollectionLog "Object storage repository enumeration unavailable: $($_.Exception.Message)" WARN }
    }
    # Avoid @($genericList), which can throw 'Argument types do not match' on some PowerShell/.NET builds.
    return $inventory.ToArray()
}

function Find-RepositoryRecord {
    param($RepositoryHint, [object[]]$RepositoryInventory)
    if ($null -eq $RepositoryHint) { return $null }
    $hintName = if ($RepositoryHint -is [string]) { $RepositoryHint } else { Get-PropertyValue $RepositoryHint @('Name','DisplayName') }
    $hintId = if ($RepositoryHint -is [string]) { '' } else { [string](Get-PropertyValue $RepositoryHint @('Id','Uid','Guid')) }
    $match = $null
    if ($hintId) { $match = @($RepositoryInventory | Where-Object { $_.Id -and $_.Id -eq $hintId }) | Select-Object -First 1 }
    if ($null -eq $match -and $hintName) { $match = @($RepositoryInventory | Where-Object { $_.Name -eq [string]$hintName }) | Select-Object -First 1 }
    return $match
}

function Get-JobTargetHints {
    param($Job)
    $targets = New-Object System.Collections.Generic.List[object]
    $getterValue = Invoke-Getter $Job @('GetTargetRepository','GetRepository','GetBackupRepository')
    foreach ($value in @($getterValue)) { if ($null -ne $value) { $targets.Add($value) | Out-Null } }
    foreach ($propName in @('TargetRepository','Repository','BackupRepository','ShortTermBackupRepository','LongTermBackupRepository','ArchiveRepository','SecondaryTarget','SecondaryTargets','TargetRepo','TapeMediaPool','MediaPool','FullBackupMediaPool','IncrementalBackupMediaPool','GfsMediaPool')) {
        $value = Get-PropertyValue $Job @($propName)
        foreach ($item in @($value)) { if ($null -ne $item) { $targets.Add($item) | Out-Null } }
    }
    $options = Get-PropertyValue $Job @('Options','JobOptions')
    if ($null -ne $options) {
        foreach ($propName in @('TargetRepository','Repository','BackupRepository','SecondaryTarget','ArchiveRepository')) {
            $value = Get-PropertyValue $options @($propName)
            foreach ($item in @($value)) { if ($null -ne $item) { $targets.Add($item) | Out-Null } }
        }
    }
    $unique = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($target in $targets) {
        $id = [string](Get-PropertyValue $target @('Id','Uid','Guid'))
        $name = if ($target -is [string]) { [string]$target } else { [string](Get-PropertyValue $target @('Name','DisplayName','Path')) }
        $key = if ($id) { $id } elseif ($name) { $name } else { [string]$target }
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $unique.Add($target) | Out-Null }
    }
    return $unique.ToArray()
}

function Get-JobObjectsFriendly {
    param($Job, [string]$Collector)
    $items = New-Object System.Collections.Generic.List[string]

    if ($Collector -eq 'Get-VBRJob' -and (Get-Command Get-VBRJobObject -ErrorAction SilentlyContinue)) {
        try {
            foreach ($obj in @(Get-VBRJobObject -Job $Job -ErrorAction Stop)) {
                $name = Get-PropertyValue $obj @('Name','DisplayName','Path')
                $type = Get-PropertyValue $obj @('Type','ObjectType','TypeDisplay')
                if ($name) { $items.Add($(if ($type) { "$name [$type]" } else { [string]$name })) | Out-Null }
            }
        } catch { Write-CollectionLog "Get-VBRJobObject failed for '$($Job.Name)': $($_.Exception.Message)" WARN }
    }

    if ($items.Count -eq 0) {
        $getterObjects = Invoke-Getter $Job @('GetObjectsInJob','GetObjects','GetIncludes','GetSources')
        foreach ($name in @(ConvertTo-NameList $getterObjects)) { $items.Add($name) | Out-Null }
    }

    if ($items.Count -eq 0) {
        foreach ($propName in @('Objects','Items','Includes','Sources','SourceObjects','Backup','Backups','BackupJob','BackupJobs','SourceRepository','SourceRepositories','ProtectedObjects','Computers','FileShares','ObjectStorage')) {
            $value = Get-PropertyValue $Job @($propName)
            foreach ($name in @(ConvertTo-NameList $value)) { $items.Add($name) | Out-Null }
        }
    }

    return @($items | Where-Object { $_ } | Select-Object -Unique)
}

function Get-SourceRelationship {
    param($Job)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($propName in @('BackupJob','BackupJobs','SourceJob','SourceJobs','LinkedJob','LinkedJobs','SourceBackup','SourceBackups','SourceRepository','SourceRepositories')) {
        foreach ($name in @(ConvertTo-NameList (Get-PropertyValue $Job @($propName)))) { $names.Add($name) | Out-Null }
    }
    return @($names | Select-Object -Unique)
}

function Get-JobEnabledValue {
    param($Job)
    $value = Get-PropertyValue $Job @('IsEnabled','Enabled')
    if ($null -ne $value) { try { return [bool]$value } catch { } }
    $info = Get-PropertyValue $Job @('Info')
    $value = Get-PropertyValue $info @('IsEnabled','Enabled')
    if ($null -ne $value) { try { return [bool]$value } catch { } }
    return $null
}

function Get-JobCategory {
    param($Job, [string]$Collector)
    $typeText = @(
        [string](Get-PropertyValue $Job @('JobType','Type','TypeToString','Platform')),
        $Job.GetType().FullName,
        $Collector
    ) -join ' '
    if ($typeText -match 'Tape') { return 'Tape / secondary' }
    if ($typeText -match 'Copy') { return 'Backup copy / secondary' }
    if ($typeText -match 'Replica|Replication') { return 'Replication' }
    if ($typeText -match 'File|NAS|Unstructured|ObjectStorage') { return 'File / object backup' }
    if ($typeText -match 'Agent|Computer|Endpoint') { return 'Agent backup' }
    if ($typeText -match 'Plugin|RMAN|HANA') { return 'Application plug-in' }
    return 'Primary backup / other'
}

function Get-JobsFromAvailableCollectors {
    $collectors = @(
        'Get-VBRJob',
        'Get-VBRComputerBackupJob',
        'Get-VBRComputerBackupCopyJob',
        'Get-VBRUnstructuredBackupJob',
        'Get-VBRPluginJob',
        'Get-VBRPluginBackupCopyJob',
        'Get-VBRTapeJob'
    )
    $seen = @{}
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($collector in $collectors) {
        if (-not (Get-Command $collector -ErrorAction SilentlyContinue)) {
            Write-CollectionLog "Collector $collector is not available in the installed Veeam PowerShell version." INFO
            continue
        }
        try {
            foreach ($job in @(& $collector)) {
                if ($null -eq $job) { continue }
                $id = [string](Get-PropertyValue $job @('Id','Uid','Guid'))
                $name = [string](Get-PropertyValue $job @('Name'))
                $key = if ($id) { $id } else { '{0}|{1}|{2}' -f $collector,$name,$job.GetType().FullName }
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $results.Add([pscustomobject]@{ Job=$job; Collector=$collector }) | Out-Null
            }
        } catch { Write-CollectionLog "Collector $collector failed: $($_.Exception.Message)" WARN }
    }
    return $results.ToArray()
}

function Connect-ToVBR {
    param([string]$Server, [System.Management.Automation.PSCredential]$CredentialToUse, [switch]$TryIntegrated)
    if (Get-Command Disconnect-VBRServer -ErrorAction SilentlyContinue) {
        try { Disconnect-VBRServer -ErrorAction SilentlyContinue | Out-Null } catch { }
    }
    if ($TryIntegrated) {
        try {
            Connect-VBRServer -Server $Server -ErrorAction Stop | Out-Null
            return $true
        } catch { Write-CollectionLog "Integrated connection to $Server failed; a credential prompt will be used. $($_.Exception.Message)" WARN }
    }
    if ($null -eq $CredentialToUse) { return $false }
    Connect-VBRServer -Server $Server -Credential $CredentialToUse -ErrorAction Stop | Out-Null
    return $true
}

function Encode-Html { param([AllowNull()][string]$Text) if ($null -eq $Text) { return '' }; return [System.Net.WebUtility]::HtmlEncode($Text) }

function New-HtmlReport {
    param([object[]]$Rows, [object[]]$Repositories, [string[]]$Servers, [string]$Generated, [string]$Path)
    $totalJobs = $Rows.Count
    $enabled = @($Rows | Where-Object Enabled -eq 'Yes').Count
    $secondary = @($Rows | Where-Object { $_.Category -match 'secondary|copy|Tape' }).Count
    $warnings = @($Rows | Where-Object { $_.CapacityStatus -match 'High|Critical|Not reported' }).Count

    $rowsHtml = New-Object System.Text.StringBuilder
    foreach ($row in $Rows) {
        $capacityClass = switch -Regex ($row.CapacityStatus) { 'Critical' {'critical'} 'High' {'high'} 'Normal' {'normal'} default {'unknown'} }
        $objectDetails = if ($row.ProtectedObjectsList.Count -gt 0) {
            '<details><summary>{0} item(s)</summary><ul>{1}</ul></details>' -f $row.ProtectedObjectsList.Count,(($row.ProtectedObjectsList | ForEach-Object { '<li>{0}</li>' -f (Encode-Html $_) }) -join '')
        } else { '<span class="muted">Not exposed / dynamic selection</span>' }
        $bar = if ($null -ne $row.UsedPercent) {
            '<div class="bar"><span class="{0}" style="width:{1}%"></span></div><small>{1}% used</small>' -f $capacityClass,[math]::Min(100,[double]$row.UsedPercent)
        } else { '<span class="muted">No finite capacity reported</span>' }
        [void]$rowsHtml.AppendLine(('<tr data-server="{0}" data-category="{1}" data-enabled="{2}"><td><strong>{3}</strong><br><span class="muted">{4}</span></td><td>{5}</td><td>{6}</td><td>{7}</td><td><strong>{8}</strong><br><span class="muted">{9}</span></td><td>{10}<br><span class="muted">Total: {11}<br>Free: {12}</span></td><td><span class="pill {13}">{14}</span><br>{15}</td></tr>' -f
            (Encode-Html $row.VBRServer),(Encode-Html $row.Category),(Encode-Html $row.Enabled),(Encode-Html $row.JobName),(Encode-Html $row.JobType),
            (Encode-Html $row.Category),(Encode-Html $row.Enabled),$objectDetails,(Encode-Html $row.Target),(Encode-Html $row.SourceRelationship),
            (Encode-Html $row.TargetType),(Encode-Html $row.TotalCapacity),(Encode-Html $row.FreeCapacity),$capacityClass,(Encode-Html $row.CapacityStatus),$bar))
    }

    $repoHtml = New-Object System.Text.StringBuilder
    foreach ($repo in $Repositories) {
        $class = if ($null -eq $repo.UsedPercent) {'unknown'} elseif ($repo.UsedPercent -ge 90) {'critical'} elseif ($repo.UsedPercent -ge 80) {'high'} else {'normal'}
        $bar = if ($null -ne $repo.UsedPercent) { '<div class="bar"><span class="{0}" style="width:{1}%"></span></div>' -f $class,[math]::Min(100,[double]$repo.UsedPercent) } else { '' }
        [void]$repoHtml.AppendLine(('<tr><td>{0}</td><td><strong>{1}</strong><br><span class="muted">{2}</span></td><td>{3}</td><td>{4}</td><td>{5}</td><td>{6}<br>{7}</td></tr>' -f (Encode-Html $repo.VBRServer),(Encode-Html $repo.Name),(Encode-Html $repo.Path),(Encode-Html $repo.Type),(Encode-Html (Format-Bytes $repo.TotalBytes)),(Encode-Html (Format-Bytes $repo.FreeBytes)),(Encode-Html $repo.CapacityNote),$bar))
    }

    $serverOptions = (($Servers | ForEach-Object { '<option value="{0}">{0}</option>' -f (Encode-Html $_) }) -join '')
    $html = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Veeam Job and Target Report</title>
<style>
:root{--navy:#123047;--blue:#1687c9;--green:#3cae49;--amber:#e6a700;--red:#cf3c3c;--ink:#17212b;--muted:#667788;--line:#dce4ea;--bg:#f4f7f9}
*{box-sizing:border-box} body{margin:0;font:14px/1.45 "Segoe UI",Arial,sans-serif;color:var(--ink);background:var(--bg)}
header{background:linear-gradient(120deg,var(--navy),#176b91);color:white;padding:26px 32px} h1{margin:0 0 4px;font-size:28px} h2{margin-top:30px}.wrap{max-width:1600px;margin:auto;padding:22px}
.cards{display:grid;grid-template-columns:repeat(4,minmax(160px,1fr));gap:14px;margin-top:-36px}.card{background:white;border-radius:10px;padding:17px;box-shadow:0 3px 14px #0002;border-top:4px solid var(--blue)}.card b{font-size:28px;display:block}.card span,.muted{color:var(--muted)}
.controls{display:flex;flex-wrap:wrap;gap:10px;background:white;padding:14px;border:1px solid var(--line);border-radius:8px;margin:20px 0 12px}.controls input,.controls select{padding:8px 10px;border:1px solid #b9c8d2;border-radius:5px;min-width:180px}
.tablebox{overflow:auto;background:white;border:1px solid var(--line);border-radius:8px}table{border-collapse:collapse;width:100%;min-width:1150px}th{position:sticky;top:0;background:var(--navy);color:white;text-align:left;padding:10px}td{padding:10px;vertical-align:top;border-bottom:1px solid var(--line)}tr:hover td{background:#f3f9fc}details summary{cursor:pointer;color:#056ca5}ul{margin:6px 0;padding-left:18px;max-height:240px;overflow:auto}
.pill{display:inline-block;padding:3px 8px;border-radius:99px;font-size:12px;font-weight:700}.normal{background:#dff4e2;color:#176923}.high{background:#fff0c2;color:#765400}.critical{background:#ffe0e0;color:#8d1717}.unknown{background:#e8edf1;color:#52616b}.bar{height:9px;background:#e7edf1;border-radius:9px;overflow:hidden;min-width:130px;margin-top:5px}.bar span{display:block;height:100%}.bar span.normal{background:var(--green)}.bar span.high{background:var(--amber)}.bar span.critical{background:var(--red)}.bar span.unknown{background:#94a3ad}
.note{background:#eef7fc;border-left:4px solid var(--blue);padding:12px 14px;margin:16px 0}.footer{color:var(--muted);padding:25px 0;font-size:12px}@media(max-width:850px){.cards{grid-template-columns:1fr 1fr}.wrap{padding:12px}}
@media print{.controls{display:none}.wrap{max-width:none}.cards{margin-top:10px}header{padding:15px}.tablebox{overflow:visible}th{position:static}details>ul{display:block}body{background:white}}
</style></head>
<body><header><h1>Veeam Job and Target Report</h1><div>Servers: $(Encode-Html ($Servers -join ', ')) &nbsp; | &nbsp; Generated: $(Encode-Html $Generated)</div></header>
<div class="wrap"><div class="cards"><div class="card"><b>$totalJobs</b><span>Total jobs</span></div><div class="card"><b>$enabled</b><span>Enabled jobs</span></div><div class="card"><b>$secondary</b><span>Copy / secondary jobs</span></div><div class="card"><b>$warnings</b><span>Capacity review flags</span></div></div>
<div class="note"><strong>How to read capacity:</strong> values are Veeam's cached/reported repository figures. Object storage, tape, and provider-managed targets may not expose a single finite limit. "Not reported" is not the same as unlimited.</div>
<h2>Jobs and data flow</h2><div class="controls"><input id="search" placeholder="Search jobs, objects, targets..."><select id="server"><option value="">All VBR servers</option>$serverOptions</select><select id="category"><option value="">All job categories</option><option>Primary backup / other</option><option>Backup copy / secondary</option><option>Tape / secondary</option><option>Replication</option><option>File / object backup</option><option>Agent backup</option><option>Application plug-in</option></select><select id="enabled"><option value="">Enabled and disabled</option><option>Yes</option><option>No</option><option>Unknown</option></select></div>
<div class="tablebox"><table id="jobs"><thead><tr><th>VBR / Job</th><th>Category</th><th>Enabled</th><th>What is protected / selected</th><th>Target / source relationship</th><th>Target type and capacity</th><th>Capacity status</th></tr></thead><tbody>$($rowsHtml.ToString())</tbody></table></div>
<h2>Repository inventory</h2><div class="tablebox"><table><thead><tr><th>VBR</th><th>Repository / path</th><th>Type</th><th>Total</th><th>Free</th><th>Capacity notes</th></tr></thead><tbody>$($repoHtml.ToString())</tbody></table></div>
<div class="footer">Read-only inventory. Review the collection log for unavailable workload-specific cmdlets or fields. Validate capacity and job configuration in the Veeam console before operational decisions.</div></div>
<script>
const q=document.getElementById('search'),s=document.getElementById('server'),c=document.getElementById('category'),e=document.getElementById('enabled');
function filter(){const term=q.value.toLowerCase();document.querySelectorAll('#jobs tbody tr').forEach(r=>{const ok=(!term||r.innerText.toLowerCase().includes(term))&&(!s.value||r.dataset.server===s.value)&&(!c.value||r.dataset.category===c.value)&&(!e.value||r.dataset.enabled===e.value);r.style.display=ok?'':'none';});}
[q,s,c,e].forEach(x=>x.addEventListener('input',filter));
</script></body></html>
"@
    [System.IO.File]::WriteAllText($Path, $html, (New-Object System.Text.UTF8Encoding($false)))
}

# Initialization
$script:CollectionLog = New-Object System.Collections.Generic.List[string]

function Get-ServersFromTextFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Server-list text file was not found: $Path"
    }

    $servers = @(
        Get-Content -LiteralPath $Path -ErrorAction Stop |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and -not $_.StartsWith('#') } |
            ForEach-Object { $_ -split ',' } |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ }
    )

    if ($servers.Count -eq 0) {
        throw "Server-list text file contains no server names: $Path"
    }

    return @($servers | Select-Object -Unique)
}

$resolvedServers = New-Object System.Collections.Generic.List[string]
foreach ($specifiedServer in @($VBRServer)) {
    foreach ($name in @($specifiedServer -split ',')) {
        $name = $name.Trim()
        if ($name) { $resolvedServers.Add($name) | Out-Null }
    }
}

if ($ServerListPath) {
    foreach ($name in @(Get-ServersFromTextFile -Path $ServerListPath)) {
        $resolvedServers.Add($name) | Out-Null
    }
}

if ($resolvedServers.Count -eq 0) {
    $entered = Read-Host 'Enter a VBR server name, comma-separated names, or a server-list .txt path [localhost]'
    if ([string]::IsNullOrWhiteSpace($entered)) {
        $resolvedServers.Add('localhost') | Out-Null
    }
    elseif (Test-Path -LiteralPath $entered -PathType Leaf) {
        foreach ($name in @(Get-ServersFromTextFile -Path $entered)) {
            $resolvedServers.Add($name) | Out-Null
        }
    }
    else {
        foreach ($name in @($entered -split ',')) {
            $name = $name.Trim()
            if ($name) { $resolvedServers.Add($name) | Out-Null }
        }
    }
}

$VBRServer = @($resolvedServers | Select-Object -Unique)
if ($VBRServer.Count -eq 0) { throw 'At least one VBR server is required.' }

$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if (-not $OutputFolder) { $OutputFolder = Join-Path (Get-Location) "Veeam-Job-Report-$timestamp" }
$OutputFolder = [System.IO.Path]::GetFullPath($OutputFolder)
New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null

# Load supported Veeam PowerShell integration.
if (-not (Get-Command Connect-VBRServer -ErrorAction SilentlyContinue)) {
    try { Import-Module Veeam.Backup.PowerShell -ErrorAction Stop }
    catch {
        try { Add-PSSnapin VeeamPSSnapIn -ErrorAction Stop }
        catch { throw 'Veeam PowerShell components were not found. Install the Veeam Backup & Replication Console/PowerShell component, or run this script on a VBR server.' }
    }
}

if (-not $UseCurrentWindowsCredential -and $null -eq $Credential) {
    $Credential = Get-Credential -Message 'Enter a Veeam-authorized credential. It will remain only in memory and will not be saved.'
}

$allRows = New-Object System.Collections.Generic.List[object]
$allRepos = New-Object System.Collections.Generic.List[object]
$successfulServers = New-Object System.Collections.Generic.List[string]

foreach ($server in $VBRServer) {
    Write-Host "Collecting from $server ..." -ForegroundColor Cyan
    try {
        $connected = Connect-ToVBR -Server $server -CredentialToUse $Credential -TryIntegrated:$UseCurrentWindowsCredential
        if (-not $connected) {
            if ($null -eq $Credential) { $Credential = Get-Credential -Message "Enter a Veeam-authorized credential for $server. It will not be saved." }
            $connected = Connect-ToVBR -Server $server -CredentialToUse $Credential
        }
        if (-not $connected) { throw "Unable to connect to $server." }
        $successfulServers.Add($server) | Out-Null

        $serverInfo = if (Get-Command Get-VBRBackupServerInfo -ErrorAction SilentlyContinue) { try { Get-VBRBackupServerInfo } catch { $null } } else { $null }
        if ($serverInfo) { Write-CollectionLog "Connected to $server; VBR build $($serverInfo.Build), patch $($serverInfo.PatchLevel)." INFO }

        $repos = @(Get-RepositoryInventory)
        foreach ($repo in $repos) {
            $allRepos.Add([pscustomobject]@{
                VBRServer=$server; Id=$repo.Id; Name=$repo.Name; Type=$repo.Type; Path=$repo.Path; IsScaleOut=$repo.IsScaleOut
                TotalBytes=$repo.TotalBytes; FreeBytes=$repo.FreeBytes; UsedBytes=$repo.UsedBytes; UsedPercent=$repo.UsedPercent; CapacityNote=$repo.CapacityNote
            }) | Out-Null
        }

        foreach ($collected in @(Get-JobsFromAvailableCollectors)) {
            $job = $collected.Job
            $collector = $collected.Collector
            $jobName = [string](Get-PropertyValue $job @('Name'))
            if (-not $jobName) { $jobName = '(unnamed job)' }
            $category = Get-JobCategory $job $collector
            $jobType = [string](Get-PropertyValue $job @('JobType','Type','TypeToString','Platform'))
            if (-not $jobType) { $jobType = $job.GetType().Name }
            $enabledBool = Get-JobEnabledValue $job
            $enabled = if ($null -eq $enabledBool) { 'Unknown' } elseif ($enabledBool) { 'Yes' } else { 'No' }
            $objects = @(Get-JobObjectsFriendly $job $collector)
            $relationships = @(Get-SourceRelationship $job)
            $targetHints = @(Get-JobTargetHints $job)

            # Emit one row per target. If no target is exposed, retain the job with an explicit unknown target.
            if ($targetHints.Count -eq 0) { $targetHints = @($null) }
            $targetNumber = 0
            foreach ($targetHint in $targetHints) {
                $targetNumber++
                $repoRecord = Find-RepositoryRecord $targetHint $repos
                $targetName = if ($null -ne $repoRecord) { $repoRecord.Name } elseif ($null -ne $targetHint) { (ConvertTo-NameList $targetHint | Select-Object -First 1) } else { '' }
                if (-not $targetName) {
                    if ($category -eq 'Replication') { $targetName = [string](Get-PropertyValue $job @('TargetHost','TargetName','Target')) }
                    if (-not $targetName) { $targetName = 'Not exposed by installed Veeam cmdlets' }
                }
                $targetType = if ($null -ne $repoRecord) { $repoRecord.Type } elseif ($category -eq 'Replication') { 'Replication target (compute/storage)' } elseif ($category -eq 'Tape / secondary') { 'Tape media pool / tape target' } else { 'Unknown / workload-specific target' }
                $total = if ($null -ne $repoRecord) { $repoRecord.TotalBytes } else { $null }
                $free = if ($null -ne $repoRecord) { $repoRecord.FreeBytes } else { $null }
                $usedPercent = if ($null -ne $repoRecord) { $repoRecord.UsedPercent } else { $null }
                $capacityStatus = if ($null -eq $usedPercent) { 'Not reported' } elseif ($usedPercent -ge 90) { 'Critical (>=90% used)' } elseif ($usedPercent -ge 80) { 'High (>=80% used)' } else { 'Normal (<80% used)' }
                $allRows.Add([pscustomobject]@{
                    VBRServer=$server; JobName=$jobName; JobId=[string](Get-PropertyValue $job @('Id','Uid','Guid'))
                    Collector=$collector; JobType=$jobType; Category=$category; Enabled=$enabled
                    ProtectedObjectCount=$objects.Count; ProtectedObjects=($objects -join '; '); ProtectedObjectsList=$objects
                    SourceRelationship=if ($relationships.Count) { 'Source: ' + ($relationships -join '; ') } else { 'No linked source job exposed' }
                    Target=$targetName; TargetNumber=$targetNumber; TargetType=$targetType
                    TotalBytes=$total; FreeBytes=$free; UsedPercent=$usedPercent
                    TotalCapacity=Format-Bytes $total; FreeCapacity=Format-Bytes $free; CapacityStatus=$capacityStatus
                    CapacityNote=if ($null -ne $repoRecord) { $repoRecord.CapacityNote } else { 'Target could not be matched to a finite VBR repository capacity.' }
                }) | Out-Null
            }
        }
    } catch {
        # Preserve actionable diagnostics. The prior version only logged the outer catch line,
        # which obscured the command that actually failed.
        $failureDetails = New-Object System.Collections.Generic.List[string]
        $failureDetails.Add("Collection failed for ${server}: $($_.Exception.Message)") | Out-Null
        $failureDetails.Add("Exception type: $($_.Exception.GetType().FullName)") | Out-Null
        if ($_.InvocationInfo) {
            if ($_.InvocationInfo.ScriptLineNumber) { $failureDetails.Add("Script line: $($_.InvocationInfo.ScriptLineNumber)") | Out-Null }
            if ($_.InvocationInfo.Line) { $failureDetails.Add("Command: $($_.InvocationInfo.Line.Trim())") | Out-Null }
            if ($_.InvocationInfo.PositionMessage) { $failureDetails.Add($_.InvocationInfo.PositionMessage.Trim()) | Out-Null }
        }
        if ($_.ScriptStackTrace) { $failureDetails.Add("Stack trace: $($_.ScriptStackTrace)") | Out-Null }
        Write-CollectionLog ($failureDetails.ToArray() -join [Environment]::NewLine) ERROR
    } finally {
        if (Get-Command Disconnect-VBRServer -ErrorAction SilentlyContinue) {
            try { Disconnect-VBRServer -ErrorAction SilentlyContinue | Out-Null } catch { }
        }
    }
}

if ($successfulServers.Count -eq 0) { throw 'No VBR servers were successfully queried. Review the errors above.' }

$sortedRows = @($allRows | Sort-Object VBRServer,Category,JobName,TargetNumber)
$sortedRepos = @($allRepos | Sort-Object VBRServer,Name)
$successfulServerArray = $successfulServers.ToArray()
$htmlPath = Join-Path $OutputFolder 'Veeam-Job-Target-Report.html'
$csvPath = Join-Path $OutputFolder 'Veeam-Job-Target-Report.csv'
$repoCsvPath = Join-Path $OutputFolder 'Veeam-Repository-Capacity.csv'
$jsonPath = Join-Path $OutputFolder 'Veeam-Job-Target-Report.json'
$logPath = Join-Path $OutputFolder 'Veeam-Collection.log'

New-HtmlReport -Rows $sortedRows -Repositories $sortedRepos -Servers $successfulServerArray -Generated (Get-Date -Format 'yyyy-MM-dd HH:mm:ss K') -Path $htmlPath
$sortedRows | Select-Object VBRServer,JobName,JobId,Collector,JobType,Category,Enabled,ProtectedObjectCount,ProtectedObjects,SourceRelationship,Target,TargetType,TotalBytes,FreeBytes,UsedPercent,TotalCapacity,FreeCapacity,CapacityStatus,CapacityNote | Export-Csv -NoTypeInformation -Encoding UTF8 -Path $csvPath
$sortedRepos | Select-Object VBRServer,Name,Type,Path,TotalBytes,FreeBytes,UsedBytes,UsedPercent,CapacityNote | Export-Csv -NoTypeInformation -Encoding UTF8 -Path $repoCsvPath
@{ Generated=(Get-Date).ToString('o'); Servers=$successfulServerArray; Jobs=$sortedRows; Repositories=$sortedRepos } | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 -Path $jsonPath
$script:CollectionLog | Set-Content -Encoding UTF8 -Path $logPath

Write-Host "`nReport created:" -ForegroundColor Green
Write-Host "  HTML: $htmlPath"
Write-Host "  Jobs CSV: $csvPath"
Write-Host "  Repository CSV: $repoCsvPath"
Write-Host "  JSON: $jsonPath"
Write-Host "  Log: $logPath"
if ($OpenReport) { Start-Process $htmlPath }

[pscustomobject]@{ HtmlReport=$htmlPath; JobsCsv=$csvPath; RepositoryCsv=$repoCsvPath; Json=$jsonPath; Log=$logPath; Servers=$successfulServerArray; JobRows=$sortedRows.Count }
