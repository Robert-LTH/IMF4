@echo off
rem IMF MDT-free engine launcher (launched by winpeshl.ini inside WinPE)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SystemDrive%\Scripts\WinPE\IMFDeploy.ps1"
shutdown /s /t 5