# Author: Harold Kammermeyer

function Get-QuserPath {
    <#
    .SYNOPSIS
        Returns the full path to quser.exe.
    #>
    [CmdletBinding()]
    param()

    # A 32-bit host on 64-bit Windows only sees the real System32 through SysNative.
    foreach ($folder in 'System32', 'SysNative') {
        $path = Join-Path $env:SystemRoot "$folder\quser.exe"
        if (Test-Path -LiteralPath $path) { return $path }
    }
    throw 'quser.exe was not found on this computer.'
}

function ConvertFrom-QuserOutput {
    <#
    .SYNOPSIS
        Converts quser.exe text into one object per session.
    #>
    [CmdletBinding()]
    param(
        [string]$ComputerName,
        [string]$Text
    )

    # USERNAME is padded to 20 characters. SESSIONNAME is blank for disconnected sessions, so it is optional here.
    $rowPattern = '^[> ](?<User>.{20,}?)\s{2,}(?:(?<Session>\S+)\s+)?(?<Id>\d+)\s+(?<State>\S+)\s+(?<Idle>\S+)\s+(?<Logon>\S.*)$'

    $header, $rows = $Text -split '\r?\n' | Where-Object { $_.Trim() }
    # The states are only known in English, so output in another language must not be classified.
    if ($header -and $header -notmatch '^\s*USERNAME\s+SESSIONNAME\s') { throw "Unrecognized quser output: $header" }

    foreach ($row in $rows) {
        if ($row -notmatch $rowPattern) { throw "Unrecognized quser output: $row" }
        $fields = $Matches

        # Optional groups are read by index because a missing property is an error in strict mode.
        # Idle is [days+][hours:]minutes. 'none' and '.' mean no measurable idle time and stay $null.
        $idle = $null
        if ($fields.Idle -match '^(?:(?<Days>\d+)\+)?(?:(?<Hours>\d+):)?(?<Minutes>\d+)$') {
            $idle = New-TimeSpan -Days ([int]$Matches['Days']) -Hours ([int]$Matches['Hours']) -Minutes ([int]$Matches['Minutes'])
        }

        # TryParse uses the current culture, which is also what quser uses to print the date.
        $logon = [datetime]::MinValue

        [PSCustomObject]@{
            ComputerName     = $ComputerName
            UserName         = $fields.User.Trim()
            SessionName      = [string]$fields['Session']
            Id               = [int]$fields.Id
            State            = $fields.State
            IdleTime         = $idle
            LogonTime        = if ([datetime]::TryParse($fields.Logon, [ref]$logon)) { $logon } else { $null }
            IsCurrentSession = $row.StartsWith('>')
        }
    }
}

function New-QuserStateResult {
    <#
    .SYNOPSIS
        Builds the result for one computer from the output of quser.exe.
    #>
    [CmdletBinding()]
    param(
        [string]$ComputerName,
        [timespan]$IdleTime,
        [string]$StdOut,
        [string]$StdErr
    )

    $result = [PSCustomObject]@{
        PSTypeName   = 'QuserState'
        ComputerName = $ComputerName
        State        = 'Error'
        IdleDuration = $null
        TimeToIdle   = $null
        Timestamp    = Get-Date
        SessionCount = 0
        Session      = @()
        Error        = $null
    }

    try {
        $sessions = @(ConvertFrom-QuserOutput -ComputerName $ComputerName -Text $StdOut)
    }
    catch {
        $result.Error = $_.Exception.Message
        return $result
    }

    $message = ($StdErr -replace '\s+', ' ').Trim()
    if ($sessions.Count -eq 0) {
        if ($message -like '*No User exists for*') {
            $result.State = 'Empty'
        }
        else {
            # 1722 is RPC_S_SERVER_UNAVAILABLE.
            if ($message -like '*`[1722`]*') { $result.State = 'RPC Unavailable' }
            $result.Error = if ($message) { $message } else { 'quser returned no output.' }
        }
        return $result
    }

    $result.SessionCount = $sessions.Count
    $result.Session = $sessions

    # The list may be incomplete after an error, so an active user could be missing from it.
    if ($message) {
        $result.Error = $message
        return $result
    }

    # quser sometimes reports an idle time of many years for a session that is in use.
    $buggedIdleTime = [timespan]::FromDays(365)

    $activeSessions = @($sessions | Where-Object {
        $_.State -eq 'Active' -and
        ($null -eq $_.IdleTime -or $_.IdleTime -lt $IdleTime -or $_.IdleTime -gt $buggedIdleTime)
    })
    if ($activeSessions.Count -gt 0) {
        $result.State = 'Active'
        return $result
    }

    # A computer has only been idle as long as its most recently used session.
    $leastIdle = ($sessions | ForEach-Object {
        if ($null -eq $_.IdleTime) { [timespan]::Zero } else { $_.IdleTime }
    } | Measure-Object -Minimum).Minimum

    if ($leastIdle -ge $IdleTime) {
        $result.State = 'Idle'
        $result.IdleDuration = $leastIdle
    }
    else {
        $connected = @($sessions | Where-Object { $_.State -ne 'Disc' })
        $result.State = if ($connected.Count -eq 0) { 'Disc' } else { 'Mixed' }
        $result.TimeToIdle = $IdleTime - $leastIdle
    }

    $result
}

function Get-QuserState {
    <#
    .SYNOPSIS
        Gets the overall user session state of many computers in parallel.

    .DESCRIPTION
        Runs quser.exe against each computer, several at a time, and returns one object per computer.
        It needs no other modules. Remote queries use RPC, not WinRM.

        State is one of:
            Active           At least one user is active.
            Idle             Every session has been idle for at least IdleTime.
            Disc             Every session is disconnected, but not all have reached IdleTime.
            Mixed            Nobody is active, but not all sessions have reached IdleTime.
            Empty            Nobody is logged on.
            RPC Unavailable  The computer could not be reached.
            Timeout          The query took longer than QueryTimeout.
            Error            Anything else. See the Error property.

    .PARAMETER ComputerName
        One or more computer names. Blank names are ignored. Defaults to the local computer.

    .PARAMETER IdleTime
        How long a session must be idle to count as idle. Defaults to 1 hour.

    .PARAMETER Clipboard
        Reads computer names from the clipboard, one per line, instead of ComputerName.

    .PARAMETER KeepDuplicates
        Queries a computer again each time its name is repeated.

    .PARAMETER Throttle
        The maximum number of queries to run at once. Defaults to 32.

    .PARAMETER QueryTimeout
        The number of seconds to allow for each computer. Defaults to 60.

    .PARAMETER NoProgress
        Hides the progress bar. It is only shown when more than one computer is queried.

    .EXAMPLE
        Get-QuserState -ComputerName 'SERVER01', 'WKSTN05'

    .EXAMPLE
        Get-ADComputer -Filter "Name -like 'RDS*'" | Get-QuserState | Where-Object State -eq 'Idle'

    .OUTPUTS
        QuserState with ComputerName, State, IdleDuration, TimeToIdle, Timestamp, SessionCount, Session, and Error.
    #>
    [CmdletBinding(DefaultParameterSetName = 'ComputerName')]
    [OutputType('QuserState')]
    param(
        [Parameter(ParameterSetName = 'ComputerName', ValueFromPipeline, ValueFromPipelineByPropertyName, Position = 0)]
        [Alias('ServerName', 'Server', 'Computer', 'Name', 'CN')]
        [ValidateNotNull()]
        [string[]]$ComputerName = $env:COMPUTERNAME,

        [ValidateScript({ $_ -ge [timespan]::Zero })]
        [timespan]$IdleTime = '01:00:00',

        [Parameter(ParameterSetName = 'Clipboard', Mandatory)]
        [switch]$Clipboard,

        [switch]$KeepDuplicates,

        [ValidateRange(1, 256)]
        [int]$Throttle = 32,

        [ValidateRange(1, 3600)]
        [int]$QueryTimeout = 60,

        [switch]$NoProgress
    )

    begin {
        $fn = $MyInvocation.MyCommand.Name
        $names = New-Object System.Collections.Generic.List[string]
        if ($Clipboard) { $names.AddRange([string[]]((Get-Clipboard) -split '\r?\n')) }
    }

    process {
        if (-not $Clipboard) { $names.AddRange($ComputerName) }
    }

    end {
        $targets = @($names | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $KeepDuplicates) { $targets = @($targets | Sort-Object -Unique) }
        if ($targets.Count -eq 0) {
            # An empty pipeline, such as a search without matches, is not an error.
            if ($names.Count -gt 0) { Write-Error 'No computer names were provided.' }
            return
        }

        Write-Verbose "[$fn] Querying $($targets.Count) computers, up to $Throttle at a time"
        $quserPath = Get-QuserPath
        $next = 0
        $running = New-Object System.Collections.Generic.List[object]
        $results = New-Object System.Collections.Generic.List[object]
        $showProgress = $targets.Count -gt 1 -and -not $NoProgress
        $progressShown = $false
        $progressTimer = [System.Diagnostics.Stopwatch]::StartNew()
        # The default Id is 0, which would replace the progress bar of a calling script.
        $progress = @{ Activity = 'Querying user sessions'; Id = 71 }

        try {
            while ($next -lt $targets.Count -or $running.Count -gt 0) {
                while ($next -lt $targets.Count -and $running.Count -lt $Throttle) {
                    $name = $targets[$next++]

                    if ($name -notmatch '^[\w.-]+$') {
                        $results.Add((New-QuserStateResult -ComputerName $name -StdErr 'Invalid computer name.'))
                        continue
                    }

                    $startInfo = New-Object System.Diagnostics.ProcessStartInfo $quserPath
                    # Querying the local computer without /server avoids needing remote RPC access to it.
                    if ($name -notin 'localhost', '.', $env:COMPUTERNAME) { $startInfo.Arguments = "/server:$name" }
                    $startInfo.UseShellExecute = $false
                    $startInfo.CreateNoWindow = $true
                    $startInfo.RedirectStandardOutput = $true
                    $startInfo.RedirectStandardError = $true

                    Write-Verbose "[$fn][Target: $name] Starting query"
                    try { $process = [System.Diagnostics.Process]::Start($startInfo) }
                    catch {
                        $results.Add((New-QuserStateResult -ComputerName $name -StdErr "Could not start quser.exe: $($_.Exception.Message)"))
                        continue
                    }
                    # Read while it runs: a server with many sessions can fill the pipe and block quser.
                    $running.Add([PSCustomObject]@{
                        Name    = $name
                        Process = $process
                        StdOut  = $process.StandardOutput.ReadToEndAsync()
                        StdErr  = $process.StandardError.ReadToEndAsync()
                        Timer   = [System.Diagnostics.Stopwatch]::StartNew()
                    })
                }

                # Drawing is slow in PowerShell 5.1, so update by time and not once per computer.
                if ($showProgress -and $progressTimer.ElapsedMilliseconds -ge 500) {
                    $status = "$($results.Count) of $($targets.Count) done, $($running.Count) running"
                    # Rounded down so that it cannot show 100% while a query is still running.
                    Write-Progress @progress -Status $status -PercentComplete ([math]::Floor(100 * $results.Count / $targets.Count))
                    $progressShown = $true
                    $progressTimer.Restart()
                }

                # Wait before checking and not after, so that finished queries are replaced right away.
                if ($running.Count -gt 0) { Start-Sleep -Milliseconds 50 }

                foreach ($query in $running.ToArray()) {
                    if ($query.Process.HasExited) {
                        $results.Add((New-QuserStateResult -ComputerName $query.Name -IdleTime $IdleTime -StdOut $query.StdOut.Result -StdErr $query.StdErr.Result))
                    }
                    elseif ($query.Timer.Elapsed.TotalSeconds -ge $QueryTimeout) {
                        Write-Verbose "[$fn][Target: $($query.Name)] Stopping query after $QueryTimeout seconds"
                        # The query can finish between the check above and this call.
                        try { $query.Process.Kill() } catch { Write-Verbose "[$fn][Target: $($query.Name)] Could not stop query: $($_.Exception.Message)" }
                        $result = New-QuserStateResult -ComputerName $query.Name -StdErr "No response within $QueryTimeout seconds."
                        $result.State = 'Timeout'
                        $results.Add($result)
                    }
                    else { continue }

                    Write-Verbose "[$fn][Target: $($query.Name)] Finished in $([int]$query.Timer.Elapsed.TotalMilliseconds) ms"
                    $query.Process.Dispose()
                    [void]$running.Remove($query)
                }
            }
        }
        finally {
            # Queries are only left here after an error or Ctrl+C.
            foreach ($query in $running) {
                try { $query.Process.Kill() } catch { Write-Verbose "[$fn][Target: $($query.Name)] Could not stop query: $($_.Exception.Message)" }
                $query.Process.Dispose()
            }
            if ($progressShown) { Write-Progress @progress -Completed }
        }

        $results | Sort-Object -Property ComputerName
    }
}

function Get-Quser {
    <#
    .SYNOPSIS
        Gets the user sessions on one or more computers, one object per session.

    .DESCRIPTION
        Uses Get-QuserState to run the queries in parallel and returns only the sessions.
        Computers that could not be queried produce a warning. Computers with nobody logged on return nothing.

    .PARAMETER ComputerName
        One or more computer names. Blank names are ignored. Defaults to the local computer.

    .PARAMETER Throttle
        The maximum number of queries to run at once. Defaults to 32.

    .PARAMETER QueryTimeout
        The number of seconds to allow for each computer. Defaults to 60.

    .PARAMETER NoProgress
        Hides the progress bar. It is only shown when more than one computer is queried.

    .EXAMPLE
        Get-Quser -ComputerName 'SERVER01', 'SERVER02' | Where-Object UserName -eq 'jdoe'

    .OUTPUTS
        Objects with ComputerName, UserName, SessionName, Id, State, IdleTime, LogonTime, and IsCurrentSession.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName, Position = 0)]
        [Alias('ServerName', 'Server', 'Computer', 'Name', 'CN')]
        [ValidateNotNull()]
        [string[]]$ComputerName = $env:COMPUTERNAME,

        [ValidateRange(1, 256)]
        [int]$Throttle = 32,

        [ValidateRange(1, 3600)]
        [int]$QueryTimeout = 60,

        [switch]$NoProgress
    )

    begin {
        $names = New-Object System.Collections.Generic.List[string]
    }

    process {
        $names.AddRange($ComputerName)
    }

    end {
        if ($names.Count -eq 0) { return }

        foreach ($result in Get-QuserState -ComputerName $names -Throttle $Throttle -QueryTimeout $QueryTimeout -NoProgress:$NoProgress) {
            if ($result.Error) { Write-Warning "$($result.ComputerName): $($result.Error)" }
            $result.Session
        }
    }
}
