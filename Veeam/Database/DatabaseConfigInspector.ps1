# Veeam v13 Database Configuration Inspector
# Read-only registry inspection
# Replace the example servers below and run the powershell script.

$servers = 'Server1', 'Server2'

$report = Invoke-Command -ComputerName $servers -ScriptBlock {
    $key = 'HKLM:\SOFTWARE\Veeam\Veeam Backup and Replication\DatabaseConfigurations'

    try {
        $engine = Get-ItemPropertyValue -LiteralPath $key `
            -Name SqlActiveConfiguration -ErrorAction Stop

        switch ($engine) {
            'MsSql' {
                $db = Get-ItemProperty -LiteralPath "$key\MsSql" -ErrorAction Stop
                $dbHost = $db.SqlServerName
                $instance = $db.SqlInstanceName
            }
            'PostgreSql' {
                $db = Get-ItemProperty -LiteralPath "$key\PostgreSql" -ErrorAction Stop
                $dbHost = $db.SqlHostName
                $instance = $null
            }
            default { throw "Unrecognized database engine: $engine" }
        }

        if (-not $dbHost -or -not $db.SqlDatabaseName) {
            throw 'The database host or database name is missing.'
        }

        [pscustomobject]@{
            Engine   = $engine
            DBHost   = $dbHost
            Instance = $instance
            Database = $db.SqlDatabaseName
            Status   = 'OK'
        }
    }
    catch {
        [pscustomobject]@{
            Engine   = $null
            DBHost   = $null
            Instance = $null
            Database = $null
            Status   = $_.Exception.Message
        }
    }
}

$report |
    Select-Object @{Name='VBRServer'; Expression={$_.PSComputerName}},
        Engine, DBHost, Instance, Database, Status |
    Format-Table -AutoSize
