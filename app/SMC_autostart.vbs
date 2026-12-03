' Starts the FIFTO SMC watchdog (MT5 + web server) with no window. A copy lives in the Windows Startup folder.
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\Users\WELCOME\Desktop\yuvaraj smc\app\autostart.ps1""", 0, False
