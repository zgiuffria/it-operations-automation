<#
.SYNOPSIS
    Collects Veeam Backup & Replication (VBR) job and schedule inventory
    and produces a sortable HTML report and a CSV export.

.DESCRIPTION
    When no server is supplied, prompts for a server name. Press Enter
    to use the computer running the script, or enter one or more server
    names separated by commas.

    Local collection uses Veeam PowerShell directly, without WinRM.
    Remote collection uses PowerShell remoting. The Veeam Backup
    PowerShell module must be installed where the collector runs.

    The first connection attempt uses the current Windows account
    unless -Credential is supplied. A recognized authentication or
    access-denied error triggers one prompt and one retry for the
    local Veeam connection or remote WinRM connection.

    Reports default to C:\Temp on the computer running the script.
    The output directory is created if it does not exist.

    The script queries Veeam configuration; it does not modify jobs.

.EXAMPLE
    .\Get-VBRJobScheduleReport.ps1

.EXAMPLE
    .\Get-VBRJobScheduleReport.ps1 -LocalOnly

.EXAMPLE
    .\Get-VBRJobScheduleReport.ps1 -VbrServers VBR01,VBR02 -OutputDirectory C:\Reports

.EXAMPLE
    .\Get-VBRJobScheduleReport.ps1 -ServerListCsv C:\Reports\VbrServers.csv

.NOTES
    The server list CSV must have columns named VBRServer and Site.
    A blank Site value defaults to the server name.
#>

[CmdletBinding(DefaultParameterSetName = 'ServerNames')]
param(
    [Parameter(ParameterSetName = 'ServerNames')]
    [ValidateNotNullOrEmpty()]
    [string[]]$VbrServers,

    [Parameter(Mandatory = $true, ParameterSetName = 'ServerList')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$ServerListCsv,

    [Parameter(Mandatory = $true, ParameterSetName = 'LocalOnly')]
    [switch]$LocalOnly,

    [Parameter(ParameterSetName = 'LocalOnly')]
    [ValidateNotNullOrEmpty()]
    [string]$LocalSite = [System.Environment]::MachineName,

    [ValidateNotNullOrEmpty()]
    [string]$OutputDirectory = 'C:\Temp',

    # Optional override for the first connection attempt.
    [pscredential]$Credential
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function New-ColorMap {
    param([string[]]$Values)

    $palette = @(
        '#E8F1FB', '#E9F6EE', '#FFF3D6', '#FCE8E6', '#EEE8F8',
        '#E3F4F1', '#F9E4EE', '#F1F0D8', '#E8EDF2', '#F4E7D3'
    )
    $map = @{}
    $index = 0

    foreach ($value in ($Values | Where-Object { $_ } | Sort-Object -Unique)) {
        $map[$value] = $palette[$index % $palette.Count]
        $index++
    }

    return $map
}

function ConvertTo-HtmlEncoded {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Connect-WithCredentialFallback {
    param(
        [scriptblock]$OpenConnection,
        [string]$ConnectionLabel,
        [pscredential]$InitialCredential
    )

    $connectionArgs = @{ ErrorAction = 'Stop' }
    if ($null -ne $InitialCredential) {
        $connectionArgs.Credential = $InitialCredential
    }

    try {
        return (& $OpenConnection $connectionArgs)
    } catch {
        $authFailure = (
            $_.CategoryInfo.Category -in @('AuthenticationError', 'PermissionDenied') -or
            $_.FullyQualifiedErrorId -match 'AccessDenied|LogonFailure|AuthenticationFailed' -or
            $_.Exception.Message -match (
                'access is denied|access denied|logon failure|login failed|' +
                'authentication failed|invalid credentials|user name or password is incorrect'
            )
        )

        if (-not $authFailure) { throw }

        Write-Warning "${ConnectionLabel}: $($_.Exception.Message)"
        $retryCredential = Get-Credential -Message "Enter an authorized account for $ConnectionLabel"

        if ($null -eq $retryCredential -or
            [string]::IsNullOrWhiteSpace($retryCredential.UserName)) {
            throw "Credential prompt canceled for $ConnectionLabel."
        }

        $connectionArgs.Credential = $retryCredential
        return (& $OpenConnection $connectionArgs)
    }
}

$localComputer = [System.Environment]::MachineName

if ($PSCmdlet.ParameterSetName -eq 'ServerNames' -and
    -not $PSBoundParameters.ContainsKey('VbrServers')) {
    $answer = Read-Host "VBR server [$localComputer] (or enter comma-separated server names)"
    $VbrServers = if ([string]::IsNullOrWhiteSpace($answer)) {
        $localComputer
    } else {
        $answer -split ','
    }
}

# Normalize all input methods into target objects with the same properties.
$targets = New-Object System.Collections.Generic.List[object]

switch ($PSCmdlet.ParameterSetName) {
    'ServerList' {
        foreach ($row in @(Import-Csv -LiteralPath $ServerListCsv)) {
            $serverColumn = $row.PSObject.Properties['VBRServer']
            $siteColumn = $row.PSObject.Properties['Site']

            if ($null -eq $serverColumn -or $null -eq $siteColumn) {
                throw "The CSV '$ServerListCsv' must have VBRServer and Site columns."
            }

            $serverName = ([string]$serverColumn.Value).Trim()
            $siteName = ([string]$siteColumn.Value).Trim()

            if ([string]::IsNullOrWhiteSpace($serverName)) {
                throw "Every row in '$ServerListCsv' must contain a VBRServer value."
            }
            if ([string]::IsNullOrWhiteSpace($siteName)) {
                $siteName = $serverName
            }

            $targets.Add([pscustomobject]@{
                VBRServer      = $serverName
                Site           = $siteName
                CollectionMode = 'Remote'
            })
        }
    }

    'LocalOnly' {
        $targets.Add([pscustomobject]@{
            VBRServer      = $localComputer
            Site           = $LocalSite.Trim()
            CollectionMode = 'Local'
        })
    }

    default {
        foreach ($server in $VbrServers) {
            $serverName = ([string]$server).Trim()
            if ([string]::IsNullOrWhiteSpace($serverName)) { continue }

            $isLocal = $serverName -in @($localComputer, 'localhost', '.')
            if ($isLocal) { $serverName = $localComputer }

            $targets.Add([pscustomobject]@{
                VBRServer      = $serverName
                Site           = $serverName
                CollectionMode = if ($isLocal) { 'Local' } else { 'Remote' }
            })
        }
    }
}

if ($targets.Count -eq 0) { throw 'No VBR server targets were supplied.' }

New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null

$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$csvPath   = Join-Path $OutputDirectory "VBR_Job_Schedules_$timestamp.csv"
$htmlPath  = Join-Path $OutputDirectory "VBR_Job_Schedules_$timestamp.html"
$errorPath = Join-Path $OutputDirectory "VBR_Job_Schedule_Collection_Errors_$timestamp.csv"

# Runs either in the current process or inside a remote PowerShell session.
$collector = {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    Import-Module Veeam.Backup.PowerShell -ErrorAction Stop

    function Get-LocalTextProperty {
        param([object]$Object, [string[]]$Names)

        if ($null -eq $Object) { return $null }

        foreach ($name in $Names) {
            $property = $Object.PSObject.Properties[$name]
            if ($null -ne $property -and $null -ne $property.Value) {
                $value = $property.Value
                if ($value -is [System.Array]) {
                    return (($value | ForEach-Object { $_.ToString() }) -join ', ')
                }
                return $value.ToString()
            }
        }

        return $null
    }

    function Get-LocalValue {
        param([object]$Object, [string[]]$Names)

        if ($null -eq $Object) { return $null }

        foreach ($name in $Names) {
            $property = $Object.PSObject.Properties[$name]
            if ($null -ne $property -and $null -ne $property.Value) {
                return ,($property.Value)
            }
        }

        return $null
    }

    function Format-LocalValue {
        param([object]$Value)

        if ($null -eq $Value) { return $null }
        if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd HH:mm:ss') }
        if ($Value -is [timespan]) { return $Value.ToString() }

        if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
            return (($Value | ForEach-Object { [string]$_ }) -join ', ')
        }

        return $Value.ToString()
    }

    function Get-ScheduleSummary {
        param([object]$Job)

        $schedule = $null
        $scheduleSource = $null

        foreach ($propertyName in @('ScheduleOptions', 'Schedule', 'ScheduleSettings')) {
            $property = $Job.PSObject.Properties[$propertyName]
            if ($null -ne $property -and $null -ne $property.Value) {
                $schedule = $property.Value
                $scheduleSource = "Job.$propertyName"
                break
            }
        }

        if ($null -eq $schedule) {
            try {
                $schedule = Get-VBRJobScheduleOptions -Job $Job -ErrorAction Stop
                $scheduleSource = 'Get-VBRJobScheduleOptions'
            } catch {
                Write-Verbose "Schedule lookup failed: $($_.Exception.Message)"
            }
        }

        if ($null -eq $schedule) {
            return [pscustomobject]@{
                ScheduleEnabled = $null
                ScheduleType    = 'Not returned by installed Veeam PowerShell API'
                StartTime       = $null
                Days            = $null
                NextRunTime     = $null
                LatestRunTime   = Format-LocalValue (Get-LocalValue $Job @('LatestRunLocal', 'LatestRunTime'))
                RetryCount      = $null
                RetryDelay      = $null
                ScheduleSummary = 'Review this job in the VBR console.'
                ScheduleRaw     = $null
                ScheduleSource  = $scheduleSource
            }
        }

        $enabled = Get-LocalTextProperty $schedule @('Enabled', 'Enable', 'IsEnabled')
        if ($null -eq $enabled) {
            $enabled = Get-LocalTextProperty $Job @('IsScheduleEnabled', 'ScheduleEnabled')
        }

        $startTime = Format-LocalValue (Get-LocalValue $schedule @('StartTime', 'Time', 'At'))
        $nextRunTime = Format-LocalValue (Get-LocalValue $schedule @('NextRunTime', 'NextRunLocal'))
        $latestRunTime = Format-LocalValue (Get-LocalValue $schedule @('LatestRunTime', 'LatestRunLocal'))

        if ($null -eq $latestRunTime) {
            $latestRunTime = Format-LocalValue (Get-LocalValue $Job @('LatestRunLocal', 'LatestRunTime'))
        }

        $retryCount = Format-LocalValue (Get-LocalValue $schedule @('RetryTimes', 'RetryCount', 'RetryAttempts'))
        $retryDelay = Format-LocalValue (Get-LocalValue $schedule @('RetryTimeout', 'RetryDelay', 'RetryInterval'))

        $daily = $schedule.PSObject.Properties['DailyOptions']
        $monthly = $schedule.PSObject.Properties['MonthlyOptions']
        $periodic = $schedule.PSObject.Properties['PeriodicallyOptions']
        $after = Get-LocalTextProperty $schedule @('AfterJob', 'AfterThisJob', 'Job')

        $type = 'Configured'
        $day = $null
        $parts = New-Object System.Collections.Generic.List[string]

        if ($null -ne $enabled) { $parts.Add("Enabled=$enabled") }

        if ($null -ne $daily -and $null -ne $daily.Value) {
            $type = 'Daily/Weekly'
            $day = Get-LocalTextProperty $daily.Value @('Days', 'DayOfWeek', 'WeekDays')
            $time = Get-LocalTextProperty $daily.Value @('StartTime', 'Period', 'Time', 'At')

            if ($null -eq $startTime -and $time) { $startTime = $time }
            if ($day) { $parts.Add("Days=$day") }
            if ($time) { $parts.Add("Time=$time") }
        }

        if ($null -ne $monthly -and $null -ne $monthly.Value) {
            $type = 'Monthly'
            $day = Get-LocalTextProperty $monthly.Value @('DayOfMonth', 'Days', 'Day')
            $month = Get-LocalTextProperty $monthly.Value @('Months', 'Month')
            $time = Get-LocalTextProperty $monthly.Value @('Period', 'Time', 'At')

            if ($day) { $parts.Add("Day=$day") }
            if ($month) { $parts.Add("Month=$month") }
            if ($time) { $parts.Add("Time=$time") }
        }

        if ($null -ne $periodic -and $null -ne $periodic.Value) {
            $type = 'Periodic'
            $period = Get-LocalTextProperty $periodic.Value @('Period', 'Every', 'Interval')
            $offset = Get-LocalTextProperty $periodic.Value @('Offset', 'PeriodicallyOffset')

            if ($period) { $parts.Add("Every=$period") }
            if ($offset) { $parts.Add("Offset=$offset") }
        }

        if ($after) {
            $type = 'After another job'
            $parts.Add("After=$after")
        }

        $raw = $schedule | ConvertTo-Json -Depth 8 -Compress -ErrorAction SilentlyContinue

        [pscustomobject]@{
            ScheduleEnabled = $enabled
            ScheduleType    = $type
            StartTime       = $startTime
            Days            = $day
            NextRunTime     = $nextRunTime
            LatestRunTime   = $latestRunTime
            RetryCount      = $retryCount
            RetryDelay      = $retryDelay
            ScheduleSummary = $parts -join '; '
            ScheduleRaw     = $raw
            ScheduleSource  = $scheduleSource
        }
    }

    $jobSources = @(
        @{ Name = 'Standard/Replication'; Command = 'Get-VBRJob' },
        @{ Name = 'Backup Copy';          Command = 'Get-VBRBackupCopyJob' },
        @{ Name = 'SureBackup';           Command = 'Get-VBRSureBackupJob' },
        @{ Name = 'Tape';                 Command = 'Get-VBRTapeJob' },
        @{ Name = 'Agent Policy';         Command = 'Get-VBRComputerBackupJob' },
        @{ Name = 'Plug-In';              Command = 'Get-VBRPluginJob' }
    )

    $seen = @{}

    foreach ($source in $jobSources) {
        if ($null -eq (Get-Command -Name $source.Command -ErrorAction SilentlyContinue)) {
            continue
        }

        try {
            $jobs = @(& $source.Command -ErrorAction Stop)
        } catch {
            Write-Warning "Veeam query $($source.Command) failed: $($_.Exception.Message)"
            continue
        }

        foreach ($job in $jobs) {
            if ($null -eq $job) { continue }

            $id = Get-LocalTextProperty $job @('Id', 'UID', 'JobId')
            $name = Get-LocalTextProperty $job @('Name')
            $key = "$($source.Name)|$id|$name"

            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true

            $schedule = Get-ScheduleSummary -Job $job
            $jobType = Get-LocalTextProperty $job @('TypeToString', 'JobType', 'Type')
            if ([string]::IsNullOrWhiteSpace($jobType)) { $jobType = $source.Name }

            [pscustomobject]@{
                JobName         = $name
                JobType         = $jobType
                JobFamily       = $source.Name
                JobId           = $id
                JobDescription  = Get-LocalTextProperty $job @('Description')
                JobEnabled      = Get-LocalTextProperty $job @('IsScheduleEnabled', 'Enabled', 'IsEnabled')
                ScheduleEnabled = $schedule.ScheduleEnabled
                ScheduleType    = $schedule.ScheduleType
                StartTime       = $schedule.StartTime
                Days            = $schedule.Days
                NextRunTime     = $schedule.NextRunTime
                LatestRunTime   = $schedule.LatestRunTime
                RetryCount      = $schedule.RetryCount
                RetryDelay      = $schedule.RetryDelay
                ScheduleSummary = $schedule.ScheduleSummary
                ScheduleSource  = $schedule.ScheduleSource
                ScheduleRaw     = $schedule.ScheduleRaw
            }
        }
    }
}

$allRows = New-Object System.Collections.Generic.List[object]
$collectionErrors = New-Object System.Collections.Generic.List[object]

foreach ($target in $targets) {
    $serverName = [string]$target.VBRServer
    $siteName = [string]$target.Site
    $mode = [string]$target.CollectionMode
    $stage = 'Starting collection'

    Write-Host "Collecting VBR job inventory from $serverName ($mode) ..." -ForegroundColor Cyan

    try {
        if ($mode -eq 'Local') {
            $stage = 'Loading local Veeam PowerShell'
            Import-Module Veeam.Backup.PowerShell -ErrorAction Stop

            # Protect an existing Veeam session from accidental reuse or disconnect.
            $stage = 'Checking for an existing Veeam session'
            if (Get-VBRServerSession -ErrorAction Stop) {
                throw 'A Veeam session is already open. Run this script from a fresh PowerShell window.'
            }

            $stage = 'Connecting to local Veeam'
            Connect-WithCredentialFallback -ConnectionLabel "local Veeam on $serverName" `
                -InitialCredential $Credential -OpenConnection {
                    param($options)
                    Connect-VBRServer -Server 'localhost' @options
                } | Out-Null

            try {
                $stage = 'Querying local Veeam'
                $rows = @(& $collector)
            } finally {
                Disconnect-VBRServer -ErrorAction Continue | Out-Null
            }
        } else {
            $stage = 'Opening WinRM session'
            $session = Connect-WithCredentialFallback -ConnectionLabel "WinRM on $serverName" `
                -InitialCredential $Credential -OpenConnection {
                    param($options)
                    New-PSSession -ComputerName $serverName @options
                }

            try {
                $stage = 'Running Veeam collector inside WinRM session'
                $rows = @(Invoke-Command -Session $session -ScriptBlock $collector -ErrorAction Stop)
            } finally {
                Remove-PSSession -Session $session -ErrorAction Continue
            }
        }

        $stage = 'Processing report rows'
        foreach ($row in $rows) {
            $allRows.Add([pscustomobject]@{
                Site            = $siteName
                VBRServer       = $serverName
                JobName         = $row.JobName
                JobType         = $row.JobType
                JobFamily       = $row.JobFamily
                JobId           = $row.JobId
                JobEnabled      = $row.JobEnabled
                ScheduleEnabled = $row.ScheduleEnabled
                ScheduleType    = $row.ScheduleType
                StartTime       = $row.StartTime
                Days            = $row.Days
                NextRunTime     = $row.NextRunTime
                LatestRunTime   = $row.LatestRunTime
                RetryCount      = $row.RetryCount
                RetryDelay      = $row.RetryDelay
                ScheduleSummary = $row.ScheduleSummary
                JobDescription  = $row.JobDescription
                ScheduleSource  = $row.ScheduleSource
                ScheduleRaw     = $row.ScheduleRaw
            })
        }
    } catch {
        $message = "${stage}: $($_.Exception.Message)"
        $collectionErrors.Add([pscustomobject]@{
            VBRServer      = $serverName
            Site           = $siteName
            CollectionMode = $mode
            Error          = $message
        })
        Write-Warning "Could not collect from $serverName ($mode): $message"
    }
}

$reportRows = @($allRows | Sort-Object Site, JobType, JobName)

if ($reportRows.Count -gt 0) {
    $reportRows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
} else {
    # Preserve the column headers even if no jobs were returned.
    $csvColumns = @(
        'Site', 'VBRServer', 'JobName', 'JobType', 'JobFamily', 'JobId',
        'JobEnabled', 'ScheduleEnabled', 'ScheduleType', 'StartTime', 'Days',
        'NextRunTime', 'LatestRunTime', 'RetryCount', 'RetryDelay',
        'ScheduleSummary', 'JobDescription', 'ScheduleSource', 'ScheduleRaw'
    )
    $header = ($csvColumns | ForEach-Object { '"' + $_ + '"' }) -join ','
    Set-Content -LiteralPath $csvPath -Value $header -Encoding UTF8
    Write-Warning 'No job records were returned. Check any collection warnings before treating this as an empty inventory.'
}

if ($collectionErrors.Count -gt 0) {
    $collectionErrors | Export-Csv -LiteralPath $errorPath -NoTypeInformation -Encoding UTF8
}

$siteColors = New-ColorMap -Values @($reportRows | ForEach-Object { $_.Site })
$typeColors = New-ColorMap -Values @($reportRows | ForEach-Object { $_.JobType })

$rowsHtml = foreach ($row in $reportRows) {
    $site = ConvertTo-HtmlEncoded $row.Site
    $server = ConvertTo-HtmlEncoded $row.VBRServer
    $name = ConvertTo-HtmlEncoded $row.JobName
    $type = ConvertTo-HtmlEncoded $row.JobType
    $family = ConvertTo-HtmlEncoded $row.JobFamily
    $enabled = ConvertTo-HtmlEncoded $row.JobEnabled
    $scheduleEnabled = ConvertTo-HtmlEncoded $row.ScheduleEnabled
    $scheduleType = ConvertTo-HtmlEncoded $row.ScheduleType
    $startTime = ConvertTo-HtmlEncoded $row.StartTime
    $days = ConvertTo-HtmlEncoded $row.Days
    $nextRun = ConvertTo-HtmlEncoded $row.NextRunTime
    $latestRun = ConvertTo-HtmlEncoded $row.LatestRunTime
    $retries = ConvertTo-HtmlEncoded $row.RetryCount
    $retryDelay = ConvertTo-HtmlEncoded $row.RetryDelay
    $summary = ConvertTo-HtmlEncoded $row.ScheduleSummary
    $description = ConvertTo-HtmlEncoded $row.JobDescription
    $raw = ConvertTo-HtmlEncoded $row.ScheduleRaw
    $rawLabel = if ($raw) { 'Hover for raw schedule data' } else { '' }

    @"
<tr>
  <td style="background:$($siteColors[$row.Site])">$site</td>
  <td>$server</td>
  <td>$name</td>
  <td style="background:$($typeColors[$row.JobType])">$type</td>
  <td>$family</td><td>$enabled</td><td>$scheduleEnabled</td><td>$scheduleType</td>
  <td>$startTime</td><td>$days</td><td>$nextRun</td><td>$latestRun</td>
  <td>$retries</td><td>$retryDelay</td><td>$summary</td><td>$description</td>
  <td title="$raw">$rawLabel</td>
</tr>
"@
}

$errorHtml = if ($collectionErrors.Count -gt 0) {
    $items = foreach ($failure in $collectionErrors) {
        $failedServer = ConvertTo-HtmlEncoded $failure.VBRServer
        $failedSite = ConvertTo-HtmlEncoded $failure.Site
        $failureMessage = ConvertTo-HtmlEncoded $failure.Error
        "<li><strong>$failedServer</strong> (${failedSite}): $failureMessage</li>"
    }

    "<section class='warning'><strong>Collection failures:</strong><ul>$($items -join "`n")</ul>See the accompanying errors CSV for the same details.</section>"
} else {
    ''
}

$html = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>VBR Job Schedule Inventory</title>
<style>
body { font-family: Segoe UI, Arial, sans-serif; margin: 24px; color: #1f2937; }
h1 { margin-bottom: 4px; }
.meta { color: #4b5563; margin-top: 0; }
.controls { display: flex; gap: 12px; flex-wrap: wrap; margin: 20px 0; }
input, select { padding: 7px; border: 1px solid #9ca3af; border-radius: 4px; min-width: 220px; }
table { border-collapse: collapse; width: 100%; font-size: 13px; }
th { background: #16365c; color: white; cursor: pointer; position: sticky; top: 0; text-align: left; }
th, td { border: 1px solid #cbd5e1; padding: 7px 8px; vertical-align: top; }
tbody tr:nth-child(even) td:not([style]) { background: #f8fafc; }
.legend { font-size: 12px; color: #4b5563; }
.warning { margin: 14px 0; padding: 12px; border-left: 5px solid #b45309; background: #fffbeb; }
.count { font-weight: 600; }
</style>
</head>
<body>
<h1>Veeam Backup &amp; Replication Job Schedule Inventory</h1>
<p class="meta">Generated $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K') | $($reportRows.Count) job records collected across $($targets.Count) requested VBR server(s).</p>
$errorHtml
<div class="controls">
  <input id="search" aria-label="Search report" placeholder="Search any column" oninput="filterRows()">
  <select id="siteFilter" aria-label="Filter by site" onchange="filterRows()">
    <option value="">All sites</option>
  </select>
  <select id="typeFilter" aria-label="Filter by job type" onchange="filterRows()">
    <option value="">All job types</option>
  </select>
  <span class="count" id="count"></span>
</div>
<p class="legend">Click a column heading to sort. Site and job-type cells are color-coded independently. Hover over the API Detail cell to view raw schedule data when available.</p>
<table id="report">
<thead><tr>
  <th>Site</th><th>VBR Server</th><th>Job Name</th><th>Job Type</th><th>Job Family</th>
  <th>Job Enabled</th><th>Schedule Enabled</th><th>Schedule Type</th><th>Start Time</th>
  <th>Run Days</th><th>Next Run</th><th>Latest Run</th><th>Retries</th><th>Retry Delay</th>
  <th>Schedule Summary</th><th>Description</th><th>API Detail</th>
</tr></thead>
<tbody>
$($rowsHtml -join "`n")
</tbody>
</table>
<script>
const table = document.getElementById('report');

function addOptions(id, column) {
  const select = document.getElementById(id);
  const values = [...new Set(
    [...table.tBodies[0].rows].map(row => row.cells[column].textContent).filter(Boolean)
  )].sort();

  for (const value of values) {
    const option = document.createElement('option');
    option.value = value;
    option.textContent = value;
    select.appendChild(option);
  }
}

function filterRows() {
  const text = document.getElementById('search').value.toLowerCase();
  const site = document.getElementById('siteFilter').value;
  const type = document.getElementById('typeFilter').value;
  let shown = 0;

  for (const row of table.tBodies[0].rows) {
    const matchesText = [...row.cells].some(cell => cell.textContent.toLowerCase().includes(text));
    const show = matchesText &&
      (!site || row.cells[0].textContent === site) &&
      (!type || row.cells[3].textContent === type);
    row.hidden = !show;
    if (show) shown++;
  }

  document.getElementById('count').textContent = shown + ' displayed';
}

const headings = [...table.tHead.rows[0].cells];

headings.forEach((heading, column) => {
  heading.addEventListener('click', () => {
    const body = table.tBodies[0];
    const rows = [...body.rows];
    const ascending = heading.dataset.order !== 'asc';

    rows.sort((a, b) =>
      a.cells[column].textContent.localeCompare(
        b.cells[column].textContent, undefined, { numeric: true }
      ) * (ascending ? 1 : -1)
    );

    rows.forEach(row => body.appendChild(row));
    headings.forEach(cell => delete cell.dataset.order);
    heading.dataset.order = ascending ? 'asc' : 'desc';
  });
});

addOptions('siteFilter', 0);
addOptions('typeFilter', 3);
filterRows();
</script>
</body>
</html>
"@

Set-Content -LiteralPath $htmlPath -Value $html -Encoding UTF8

Write-Host "Created HTML: $htmlPath" -ForegroundColor Green
Write-Host "Created CSV : $csvPath" -ForegroundColor Green

if ($collectionErrors.Count -gt 0) {
    Write-Host "Created errors CSV: $errorPath" -ForegroundColor Yellow
}
