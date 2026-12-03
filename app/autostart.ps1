# FIFTO SMC watchdog: keeps MT5 and the web server (http://127.0.0.1:8800, phone relay push) running.
# Started hidden at Windows login by SMC_autostart.vbs (Startup folder). Checks once a minute.
# Stop it: Task Manager -> "Windows PowerShell" running autostart.ps1, or run:  autostart.ps1 -Stop
param([switch]$Stop)
$ErrorActionPreference = 'SilentlyContinue'
$App = Split-Path -Parent $MyInvocation.MyCommand.Path
$Mt5 = 'C:\Program Files\MetaTrader 5\terminal64.exe'
$Py  = 'C:\Users\WELCOME\AppData\Local\Programs\Python\Python310\pythonw.exe'
$Log = Join-Path $App 'autostart.log'

function Note([string]$m) { Add-Content $Log ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $m) }
function ServerPids {
    Get-CimInstance Win32_Process -Filter "name='pythonw.exe' or name='python.exe'" |
        Where-Object { $_.CommandLine -like '*uvicorn server:app*' } | ForEach-Object { $_.ProcessId }
}

if ($Stop) {
    Get-CimInstance Win32_Process -Filter "name='powershell.exe'" | Where-Object { $_.CommandLine -like '*autostart.ps1*' -and $_.ProcessId -ne $PID } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    ServerPids | ForEach-Object { Stop-Process -Id $_ -Force }
    Note 'stopped'
    return
}

# only one watchdog at a time
$mutex = New-Object System.Threading.Mutex($false, 'Global\FIFTO_SMC_watchdog')
if (-not $mutex.WaitOne(0)) { return }

Note 'watchdog started'
while ($true) {
    if (-not (Get-Process terminal64)) {
        Note 'MT5 not running -> starting it'
        Start-Process $Mt5
        Start-Sleep 60                                   # let MT5 log in and the EAs write their state files
    }
    $listening = Get-NetTCPConnection -LocalPort 8800 -State Listen
    if (-not $listening) {
        ServerPids | ForEach-Object { Stop-Process -Id $_ -Force }   # a hung server that lost its port
        Note 'server not running -> starting it'
        Start-Process cmd.exe "/c `"`"$Py`" -m uvicorn server:app --host 127.0.0.1 --port 8800 >> server.log 2>&1`"" `
            -WorkingDirectory $App -WindowStyle Hidden
    }
    Start-Sleep 60
}
