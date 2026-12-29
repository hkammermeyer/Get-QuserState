# Get-QuserState

[![Tests](https://github.com/hkammermeyer/Get-QuserState/actions/workflows/tests.yml/badge.svg)](https://github.com/hkammermeyer/Get-QuserState/actions/workflows/tests.yml)

See the current user session state of many Windows computers at once: who is logged on, whether anyone is
actually using the machine, and how long it has been idle.

Windows already includes `quser.exe`, but it checks one computer at a time and returns plain text.
`Get-QuserState` runs it against many computers in parallel and returns PowerShell objects that you can filter,
sort and export.

## When it is useful

- **Before a reboot, patch or maintenance:** find which servers or workstations are free and which are in use.
- **Remote Desktop servers:** see active, idle and disconnected sessions across the whole farm.
- **Finding a user:** find the computers where someone is still logged on, for example when an account keeps locking out.
- **Shared, lab and kiosk computers:** see which ones are available right now.
- **Forgotten sessions:** list users who disconnected days ago and never logged off.

It shows the state at the moment you run it. It is not a logon history or a monitoring service, and it never logs
anyone off or changes the computers it queries.

## Quick start

Download `Get-QuserState.ps1`, then load it into your session:

```powershell
. .\Get-QuserState.ps1
Get-Content .\computers.txt | Get-QuserState | Format-Table ComputerName, State, IdleDuration, TimeToIdle, SessionCount
```

```text
ComputerName State           IdleDuration TimeToIdle SessionCount
------------ -----           ------------ ---------- ------------
LAB-PC07     Empty                                              0
OLD-SRV      RPC Unavailable                                    0
RDS01        Active                                             3
RDS02        Idle            05:12:00                           2
RDS03        Disc                         00:40:00              1
RDS04        Mixed                        00:15:00              2
SEC-SRV      Error                                              0
SLOW-SRV     Timeout                                            0
```

Every computer gets a result, even when it cannot be queried. [States](#states) explains each one.

## Commands

| Command | Returns |
|---|---|
| `Get-QuserState` | One object per computer, with its overall state |
| `Get-Quser` | One object per user session |

Run `Get-Help Get-QuserState -Full` for every parameter.

## Examples

The computer and user names below are made up.

### Computers

Check this computer, or name a few:

```powershell
Get-QuserState
Get-QuserState RDS01, RDS02, LAB-PC07
```

Find the Remote Desktop servers that nobody is using:

```powershell
Get-ADComputer -Filter "Name -like 'RDS*'" | Get-QuserState | Where-Object State -in 'Idle', 'Empty'
```

Restart the computers that are idle or empty. `-WhatIf` only shows what would restart:

```powershell
Get-Content .\computers.txt | Get-QuserState | Where-Object State -in 'Idle', 'Empty' |
    Restart-Computer -Force -WhatIf
```

Check the list, then remove `-WhatIf` to restart them. `-Force` restarts even if users are logged on, so anyone with an
idle or disconnected session loses unsaved work. Use `Where-Object State -eq 'Empty'` to skip those computers.

See which computers failed, and why:

```powershell
Get-Content .\computers.txt | Get-QuserState | Where-Object Error | Format-Table ComputerName, State, Error
```

```text
ComputerName State           Error
------------ -----           -----
OLD-SRV      RPC Unavailable Error 0x000006BA enumerating sessionnames Error [1722]:The RPC server is unavailable.
SEC-SRV      Error           Error 0x00000005 enumerating sessionnames Error [5]:Access is denied.
SLOW-SRV     Timeout         No response within 60 seconds.
```

See which computers will count as idle soonest:

```powershell
Get-Content .\computers.txt | Get-QuserState | Where-Object TimeToIdle |
    Sort-Object TimeToIdle | Format-Table ComputerName, State, TimeToIdle
```

```text
ComputerName State TimeToIdle
------------ ----- ----------
RDS04        Mixed 00:15:00
RDS03        Disc  00:40:00
```

Count the computers in each state:

```powershell
Get-Content .\computers.txt | Get-QuserState | Group-Object State -NoElement | Sort-Object Count -Descending
```

Check names copied from a spreadsheet or ticket, and count a computer as idle after 4 hours:

```powershell
Get-QuserState -Clipboard -IdleTime 04:00:00
```

Check a long list faster, and give up on slow computers sooner:

```powershell
Get-Content .\computers.txt | Get-QuserState -Throttle 64 -QueryTimeout 15
```

When you check more than one computer, a progress bar shows how many are done. Hide it with `-NoProgress`, which
works with both commands, or set `$ProgressPreference = 'SilentlyContinue'` to hide it for the whole session:

```powershell
Get-Content .\computers.txt | Get-QuserState -NoProgress
```

### Users and sessions

List every session on two servers:

```powershell
Get-Quser RDS01, RDS02 | Format-Table ComputerName, UserName, SessionName, Id, State, IdleTime, LogonTime
```

```text
ComputerName UserName SessionName Id State  IdleTime   LogonTime
------------ -------- ----------- -- -----  --------   ---------
RDS01        jdoe     rdp-tcp#4    2 Active            12/28/2026 8:05:00 AM
RDS01        asmith                3 Disc   02:15:00   12/28/2026 8:05:00 AM
RDS01        mlee                  5 Disc   3.04:10:00 12/22/2026 9:12:00 AM
RDS02        bwong    rdp-tcp#1    2 Active 05:12:00   12/28/2026 8:05:00 AM
RDS02        tnguyen               4 Disc   1.02:30:00 12/23/2026 1:40:00 PM
```

`3.04:10:00` means 3 days, 4 hours and 10 minutes.

Find where a user is logged on:

```powershell
Get-Content .\computers.txt | Get-Quser | Where-Object UserName -eq 'jdoe'
```

List sessions that have been disconnected for more than a day:

```powershell
Get-Content .\computers.txt | Get-Quser | Where-Object { $_.State -eq 'Disc' -and $_.IdleTime -gt '1.00:00:00' }
```

Save every session to a CSV file:

```powershell
Get-Content .\computers.txt | Get-Quser | Export-Csv .\sessions.csv -NoTypeInformation
```

`Get-Quser` shows a warning for each computer it cannot query and still returns the others.

## States

| State | Meaning |
|---|---|
| `Active` | At least one user is active |
| `Idle` | Every session has been idle for at least `-IdleTime` (1 hour by default) |
| `Disc` | Every session is disconnected, but not all have reached `-IdleTime` |
| `Mixed` | Nobody is active, but not all sessions have reached `-IdleTime` |
| `Empty` | Nobody is logged on |
| `RPC Unavailable` | The computer could not be reached |
| `Timeout` | The query took longer than `-QueryTimeout` (60 seconds by default) |
| `Error` | Anything else; see the `Error` property |

`IdleDuration` is how long an idle computer has been idle, based on its most recently used session. `TimeToIdle` is
how long until a `Disc` or `Mixed` computer counts as idle, if nobody returns.

## Requirements

- Windows PowerShell 5.1, on an edition of Windows that includes `quser.exe`. No other modules are needed.
- English Windows on the computer running the command. Output in another language is reported as `Error`.
- Permission to query sessions on the remote computers, and a firewall that allows it. Queries use RPC, not WinRM.

`quser.exe` sometimes reports an idle time of many years for a session that is in use. An active session that shows
more than 365 days is therefore treated as active.

## Tests

The tests use [Pester](https://pester.dev) 5 or later and a stand-in for `quser.exe`, so they need no other computers:

```powershell
Invoke-Pester -Path .\Get-QuserState.Tests.ps1
```

## Credits

`Get-Quser` was inspired by [QuserObject](https://github.com/VertigoRay/PSQuser) by Raymond Piller. The code here is
written from scratch.

## License

[MIT](LICENSE): free to use, change and share, including at work, as long as the license notice stays with it.
