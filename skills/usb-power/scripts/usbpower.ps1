<#
.SYNOPSIS
  Control the USB power switch (VID 07F7 / PID 0032) over its virtual COM port.

.USAGE
  powershell -NoProfile -ExecutionPolicy Bypass -File usbpower.ps1 <command> [options]

  Commands:
    status              Print current state: PW=0 (off) / PW=1 (on)
    on                  Power on, then print state
    off                 Power off, then print state
    cycle               Power off -> wait -OffSeconds -> power on, then print state
    port                Print the detected COM port name

  Options:
    -Port COMx          Use this COM port instead of auto-detect
    -OffSeconds <sec>   Off duration for 'cycle' (default 2)
    -WaitFor <text>     After on/cycle: wait until a PnP device whose InstanceId contains <text>
                        appears (e.g. 'VID_1234&PID_5678'). After off: wait until it disappears.
    -Timeout <sec>      Timeout for -WaitFor (default 15)

  Exit codes:
    0 success
    1 switch replied ERROR
    2 switch not found
    3 serial communication error / no reply
    4 -WaitFor timed out
    5 invalid arguments
#>
param(
    [Parameter(Position = 0)][string]$Command,
    [string]$Port,
    [double]$OffSeconds = 2,
    [string]$WaitFor,
    [int]$Timeout = 15
)

$ErrorActionPreference = 'Stop'
$SwitchIdPattern = 'VID_07F7[&+]PID_0032'

function Fail([int]$Code, [string]$Message) {
    [Console]::Error.WriteLine("ERROR: $Message")
    exit $Code
}

function Find-SwitchPort {
    $devs = @(Get-CimInstance -ClassName Win32_PnPEntity -Filter "PNPClass = 'Ports'" |
        Where-Object { $_.DeviceID -match $SwitchIdPattern } |
        Sort-Object DeviceID)
    foreach ($d in $devs) {
        $name = $null
        try {
            $regPath = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.DeviceID)\Device Parameters"
            $name = (Get-ItemProperty -Path $regPath -Name PortName -ErrorAction Stop).PortName
        } catch { }
        if (-not $name -and $d.Name -match '\((COM\d+)\)') { $name = $Matches[1] }
        if ($name) { return $name }   # first one wins
    }
    return $null
}

function Invoke-Switch([string]$PortName, [string]$Cmd) {
    $sp = New-Object System.IO.Ports.SerialPort $PortName, 9600, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
    $sp.Handshake = [System.IO.Ports.Handshake]::None
    $sp.Encoding = [System.Text.Encoding]::ASCII
    $sp.NewLine = "`r`n"
    $sp.ReadTimeout = 2000
    $sp.WriteTimeout = 2000
    try {
        # The port can be briefly busy (e.g. another process just closed it); retry open a few times.
        for ($i = 1; $i -le 3; $i++) {
            try { $sp.Open(); break }
            catch { if ($i -eq 3) { throw }; Start-Sleep -Milliseconds 500 }
        }
        $sp.DiscardInBuffer()
        $sp.Write("$Cmd`r`n")

        $lines = New-Object System.Collections.Generic.List[string]
        while ($true) {
            $line = $sp.ReadLine().Trim()
            if ($line -eq '' -or $line -eq $Cmd) { continue }   # tolerate blank lines / local echo
            $lines.Add($line)
            if ($line -eq 'OK' -or $line -eq 'ERROR') { break }
        }
        return , $lines.ToArray()
    }
    finally {
        if ($sp.IsOpen) { $sp.Close() }
        $sp.Dispose()
    }
}

function Send-Checked([string]$PortName, [string]$Cmd) {
    try {
        $resp = Invoke-Switch $PortName $Cmd
    } catch {
        $ex = $_.Exception
        while ($ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [System.TimeoutException]) { Fail 3 "No reply from switch on $PortName for '$Cmd'" }
        Fail 3 "Serial error on ${PortName}: $($ex.Message)"
    }
    if ($resp[-1] -eq 'ERROR') { Fail 1 "Switch returned ERROR for '$Cmd'" }
    return $resp
}

function Get-PowerState([string]$PortName) {
    $resp = Send-Checked $PortName 'PW=?'
    $stateLine = $resp | Where-Object { $_ -match '^PW=([01])$' } | Select-Object -First 1
    if (-not $stateLine) { Fail 3 "Unexpected reply to 'PW=?': $($resp -join ' | ')" }
    return $stateLine
}

function Test-DevicePresent([string]$Text) {
    $hit = Get-CimInstance -ClassName Win32_PnPEntity |
        Where-Object { $_.DeviceID -and $_.DeviceID.IndexOf($Text, [StringComparison]::OrdinalIgnoreCase) -ge 0 } |
        Select-Object -First 1
    return [bool]$hit
}

function Wait-Device([string]$Text, [bool]$ShouldExist, [int]$TimeoutSec) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if ((Test-DevicePresent $Text) -eq $ShouldExist) {
            $verb = if ($ShouldExist) { 'appeared' } else { 'disappeared' }
            Write-Output ("WAIT: '{0}' {1} after {2:N1}s" -f $Text, $verb, $sw.Elapsed.TotalSeconds)
            return
        }
        Start-Sleep -Milliseconds 500
    }
    $verb = if ($ShouldExist) { 'appear' } else { 'disappear' }
    Fail 4 "Timed out after ${TimeoutSec}s waiting for '$Text' to $verb"
}

# ---- main ----
$valid = @('status', 'on', 'off', 'cycle', 'port')
if (-not $Command -or $valid -notcontains $Command.ToLower()) {
    Fail 5 "Usage: usbpower.ps1 <status|on|off|cycle|port> [-Port COMx] [-OffSeconds n] [-WaitFor text] [-Timeout n]"
}
$Command = $Command.ToLower()

if (-not $Port) {
    $Port = Find-SwitchPort
    if (-not $Port) { Fail 2 "USB power switch (VID_07F7 PID_0032) not found" }
}

switch ($Command) {
    'port' {
        Write-Output $Port
    }
    'status' {
        Write-Output (Get-PowerState $Port)
    }
    'on' {
        [void](Send-Checked $Port 'PW=1')
        Write-Output (Get-PowerState $Port)
        if ($WaitFor) { Wait-Device $WaitFor $true $Timeout }
    }
    'off' {
        [void](Send-Checked $Port 'PW=0')
        Write-Output (Get-PowerState $Port)
        if ($WaitFor) { Wait-Device $WaitFor $false $Timeout }
    }
    'cycle' {
        [void](Send-Checked $Port 'PW=0')
        if ($WaitFor) { Wait-Device $WaitFor $false $Timeout }
        Start-Sleep -Milliseconds ([int]($OffSeconds * 1000))
        [void](Send-Checked $Port 'PW=1')
        Write-Output (Get-PowerState $Port)
        if ($WaitFor) { Wait-Device $WaitFor $true $Timeout }
    }
}
exit 0
