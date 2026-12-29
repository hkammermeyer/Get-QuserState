#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

BeforeAll {
    . "$PSScriptRoot\Get-QuserState.ps1"

    $script:header = ' USERNAME              SESSIONNAME        ID  STATE   IDLE TIME  LOGON TIME'

    function New-Row ($User, $Session, $Id, $State, $Idle, $Mark = ' ') {
        # Same column layout as quser.exe, with the date in the current culture.
        '{0}{1,-22}{2,-19}{3,-4}{4,-8}{5,9}  {6:g}' -f $Mark, $User, $Session, $Id, $State, $Idle, [datetime]'2026-12-20 19:33'
    }

    function Get-State ([string[]]$Row, [timespan]$IdleTime = '01:00:00') {
        New-QuserStateResult -ComputerName 'SRV' -IdleTime $IdleTime -StdOut ((@($header) + $Row) -join "`r`n")
    }

    # Stands in for quser.exe: SLOW hangs, BIG overfills the output pipe, anything else is empty.
    $script:fake = Join-Path $TestDrive 'quser.cmd'
    $big = Join-Path $TestDrive 'big.txt'
    @($header) + (1..500 | ForEach-Object { New-Row "user$_" '' $_ 'Disc' '5' }) | Set-Content -LiteralPath $big
    @(
        '@echo off'
        "if /i ""%~1""==""/server:SLOW"" (ping -n 6 127.0.0.1 >nul & exit /b)"
        "if /i ""%~1""==""/server:BIG"" (type ""$big"" & exit /b)"
        'echo No User exists for * 1>&2'
        'exit /b 1'
    ) | Set-Content -LiteralPath $fake -Encoding Ascii
    Mock Get-QuserPath { $fake }
}

Describe 'ConvertFrom-QuserOutput' {
    It 'parses every column' {
        $s = ConvertFrom-QuserOutput 'SRV' "$header`r`n$(New-Row 'jdoe' 'rdp-tcp#12' 3 'Active' '1:05' '>')`r`n"
        $s.ComputerName | Should -Be 'SRV'
        $s.UserName | Should -Be 'jdoe'
        $s.SessionName | Should -Be 'rdp-tcp#12'
        $s.Id | Should -Be 3
        $s.State | Should -Be 'Active'
        $s.IdleTime | Should -Be ([timespan]'01:05:00')
        $s.LogonTime | Should -Be ([datetime]'2026-12-20 19:33')
        $s.IsCurrentSession | Should -BeTrue
    }

    It 'parses a blank session name, a 20 character name and a name with a space' {
        $s = @(ConvertFrom-QuserOutput 'SRV' "$header`n$(New-Row 'abcdefghijklmnopqrst' '' 12 'Disc' '5')`n$(New-Row 'john doe' '' 4 'Disc' '5')")
        $s[0].UserName | Should -Be 'abcdefghijklmnopqrst'
        $s[0].SessionName | Should -Be ''
        $s[0].Id | Should -Be 12
        $s[1].UserName | Should -Be 'john doe'
    }

    It 'keeps consecutive spaces in the name of a disconnected user' {
        $s = ConvertFrom-QuserOutput 'SRV' "$header`n$(New-Row 'mary  jane' '' 4 'Disc' '5')"
        $s.UserName | Should -Be 'mary  jane'
        $s.SessionName | Should -Be ''
    }

    It 'works in strict mode' {
        Set-StrictMode -Version Latest
        (ConvertFrom-QuserOutput 'SRV' "$header`n$(New-Row 'a' '' 1 'Disc' '5')").IdleTime | Should -Be ([timespan]'00:05:00')
    }

    It 'converts idle <Idle> to <Expected>' -ForEach @(
        @{ Idle = 'none'; Expected = $null }
        @{ Idle = '.'; Expected = $null }
        @{ Idle = '7'; Expected = '00:07:00' }
        @{ Idle = '23:59'; Expected = '23:59:00' }
        @{ Idle = '2+03:04'; Expected = '2.03:04:00' }
    ) {
        $s = ConvertFrom-QuserOutput 'SRV' "$header`n$(New-Row 'a' '' 1 'Disc' $Idle)"
        if ($null -eq $Expected) { $s.IdleTime | Should -BeNullOrEmpty }
        else { $s.IdleTime | Should -Be ([timespan]$Expected) }
    }
}

Describe 'New-QuserStateResult' {
    It 'is Active when one of several users is active' {
        (Get-State (New-Row 'a' 'console' 1 'Active' 'none'), (New-Row 'b' '' 2 'Disc' '5+00:00')).State | Should -Be 'Active'
    }

    It 'is Active when quser reports the bogus multi-year idle time' {
        (Get-State (New-Row 'a' 'console' 1 'Active' '24692+13:29')).State | Should -Be 'Active'
    }

    It 'is Idle at exactly the threshold, using the least idle session' {
        $r = Get-State (New-Row 'a' 'rdp-tcp#1' 1 'Active' '3:00'), (New-Row 'b' '' 2 'Disc' '1:00')
        $r.State | Should -Be 'Idle'
        $r.IdleDuration | Should -Be ([timespan]'01:00:00')
        $r.TimeToIdle | Should -BeNullOrEmpty
        $r.SessionCount | Should -Be 2
    }

    It 'is Disc with the time left until idle' {
        $r = Get-State (New-Row 'a' '' 1 'Disc' '20')
        $r.State | Should -Be 'Disc'
        $r.TimeToIdle | Should -Be ([timespan]'00:40:00')
    }

    It 'never reports a negative time to idle when a session has no idle time' {
        (Get-State (New-Row 'a' '' 1 'Disc' '2:00'), (New-Row 'b' '' 2 'Disc' '.')).TimeToIdle | Should -Be ([timespan]'01:00:00')
    }

    It 'is Mixed when an idle user and a recently disconnected user remain' {
        (Get-State (New-Row 'a' 'rdp-tcp#1' 1 'Active' '3:00'), (New-Row 'b' '' 2 'Disc' '20')).State | Should -Be 'Mixed'
    }

    It 'maps "<StdErr>" to <State>' -ForEach @(
        @{ StdErr = 'No User exists for *'; State = 'Empty' }
        @{ StdErr = "Error 0x000006BA enumerating sessionnames`r`nError [1722]:The RPC server is unavailable."; State = 'RPC Unavailable' }
        @{ StdErr = 'Error [5]:Access is denied.'; State = 'Error' }
        @{ StdErr = ''; State = 'Error' }
    ) {
        $r = New-QuserStateResult -ComputerName 'SRV' -StdErr $StdErr
        $r.State | Should -Be $State
        [bool]$r.Error | Should -Be ($State -ne 'Empty')
    }

    It 'is Error but keeps the sessions when quser returns both sessions and an error' {
        $text = "$header`r`n$(New-Row 'a' '' 1 'Disc' '3:00')"
        $r = New-QuserStateResult -ComputerName 'SRV' -IdleTime '01:00:00' -StdOut $text -StdErr "Error [5]:Access is denied.`r`n"
        $r.State | Should -Be 'Error'
        $r.Error | Should -Be 'Error [5]:Access is denied.'
        $r.SessionCount | Should -Be 1
        $r.Session[0].UserName | Should -Be 'a'
        $r.IdleDuration | Should -BeNullOrEmpty
    }

    It 'reports unrecognized output as an error' {
        (Get-State 'something unexpected').Error | Should -BeLike 'Unrecognized quser output*'
    }

    It 'reports output in another language as an error instead of guessing the state' {
        $text = " BENUTZERNAME          SITZUNGSNAME       ID  STATUS  LEERLAUF   ANMELDEZEIT`n$(New-Row 'a' 'console' 1 'Aktiv' '24692+13:29')"
        $r = New-QuserStateResult -ComputerName 'SRV' -IdleTime '01:00:00' -StdOut $text
        $r.State | Should -Be 'Error'
        $r.Error | Should -BeLike 'Unrecognized quser output*'
    }
}

Describe 'Get-QuserState' {
    It 'removes duplicates from both parameter and pipeline input' {
        @(Get-QuserState 'B', 'a', 'b ').ComputerName | Should -Be 'a', 'B'
        @('B', 'a', 'b' | Get-QuserState).Count | Should -Be 2
        @('B', 'a', 'b' | Get-QuserState -KeepDuplicates).Count | Should -Be 3
    }

    It 'accepts objects with a Name property' {
        ([PSCustomObject]@{ Name = 'SRV1' } | Get-QuserState).ComputerName | Should -Be 'SRV1'
    }

    It 'reads names from the clipboard and ignores blank lines' {
        Mock Get-Clipboard { 'SRV1', '', 'SRV2 ' }
        @(Get-QuserState -Clipboard).ComputerName | Should -Be 'SRV1', 'SRV2'
    }

    It 'rejects a computer name combined with the clipboard' {
        Mock Get-Clipboard { 'SRV1' }
        { Get-QuserState 'SRV2' -Clipboard } | Should -Throw
    }

    It 'returns nothing and no error for an empty pipeline' {
        @() | Get-QuserState -ErrorAction Stop | Should -BeNullOrEmpty
    }

    It 'ignores blank lines in piped names' {
        @('SRV1', '', 'SRV2' | Get-QuserState -ErrorAction Stop).ComputerName | Should -Be 'SRV1', 'SRV2'
        @('BIG', '' | Get-Quser -ErrorAction Stop).Count | Should -Be 500
    }

    It 'rejects a null computer name' {
        { Get-QuserState $null } | Should -Throw
    }

    It 'reports an error when only blank names are given' {
        { Get-QuserState ' ' -ErrorAction Stop } | Should -Throw 'No computer names were provided.'
    }

    It 'rejects a negative idle time' {
        { Get-QuserState 'SRV1' -IdleTime '-01:00:00' } | Should -Throw
    }

    It 'returns a result for every computer when quser cannot be started' {
        Mock Get-QuserPath { Join-Path $TestDrive 'missing.exe' }
        $r = @(Get-QuserState 'SRV1', 'SRV2')
        $r.Count | Should -Be 2
        $r[0].Error | Should -BeLike 'Could not start quser.exe*'
    }

    It 'returns every computer when there are more than the throttle' {
        $r = @(1..12 | ForEach-Object { "S$_" } | Get-QuserState -Throttle 3)
        $r.Count | Should -Be 12
        $r.State | Select-Object -Unique | Should -Be 'Empty'
    }

    It 'reads output larger than the pipe buffer' {
        (Get-QuserState 'BIG' -QueryTimeout 20).SessionCount | Should -Be 500
    }

    It 'reports a hung computer as Timeout and still returns the others' {
        $r = Get-QuserState 'SLOW', 'SRV1' -QueryTimeout 2
        ($r | Where-Object ComputerName -eq 'SLOW').State | Should -Be 'Timeout'
        ($r | Where-Object ComputerName -eq 'SRV1').State | Should -Be 'Empty'
    }

    It 'shows progress by time and not once per computer' {
        $script:updates = New-Object System.Collections.Generic.List[object]
        $script:clock = [System.Diagnostics.Stopwatch]::StartNew()
        Mock Write-Progress {
            if (-not $Completed) { $updates.Add([PSCustomObject]@{ Time = $clock.ElapsedMilliseconds; Status = $Status; Percent = $PercentComplete }) }
        }
        $null = @('SLOW') + (1..249 | ForEach-Object { "bad name $_" }) | Get-QuserState -QueryTimeout 2
        $updates.Count | Should -BeGreaterThan 1
        for ($i = 1; $i -lt $updates.Count; $i++) {
            # Updates are 500 ms apart. The margin allows for timer rounding.
            $updates[$i].Time - $updates[$i - 1].Time | Should -BeGreaterThan 450
        }
        $updates[-1].Status | Should -Be '249 of 250 done, 1 running'
        $updates[-1].Percent | Should -Be 99
        # Id 0 would replace the progress bar of a calling script.
        Should -Invoke Write-Progress -Times 0 -Exactly -ParameterFilter { $Id -eq 0 }
        Should -Invoke Write-Progress -Times 1 -Exactly -ParameterFilter { $Completed }
    }

    It 'does not touch progress when it finishes before a bar is shown' {
        Mock Write-Progress { }
        $null = Get-QuserState 'bad name 1', 'bad name 2'
        Should -Invoke Write-Progress -Times 0 -Exactly
    }

    It 'shows no progress for a single computer' {
        Mock Write-Progress { }
        $null = Get-QuserState 'SLOW' -QueryTimeout 1
        Should -Invoke Write-Progress -Times 0 -Exactly
    }

    It 'shows no progress with NoProgress' {
        Mock Write-Progress { }
        $null = Get-QuserState 'SLOW', 'SRV1' -QueryTimeout 1 -NoProgress
        $null = Get-Quser 'SLOW', 'SRV1' -QueryTimeout 1 -NoProgress -WarningAction SilentlyContinue
        Should -Invoke Write-Progress -Times 0 -Exactly
    }

    It 'rejects a name containing a command without running anything' {
        $r = Get-QuserState 'localhost; whoami'
        $r.State | Should -Be 'Error'
        $r.Error | Should -Be 'Invalid computer name.'
    }
}

Describe 'Get-Quser' {
    It 'returns one object per session' {
        $r = @('BIG' | Get-Quser -WarningVariable warnings)
        $r.Count | Should -Be 500
        $r[0].ComputerName | Should -Be 'BIG'
        $r[0].UserName | Should -Be 'user1'
        $warnings.Count | Should -Be 0
    }

    It 'returns nothing and does not warn when nobody is logged on' {
        @(Get-Quser 'SRV1' -WarningVariable warnings).Count | Should -Be 0
        $warnings.Count | Should -Be 0
    }

    It 'warns about a computer that fails and still returns the others' {
        $r = @(Get-Quser 'bad name', 'BIG' -WarningVariable warnings -WarningAction SilentlyContinue)
        $r.Count | Should -Be 500
        "$warnings" | Should -Be 'bad name: Invalid computer name.'
    }
}
