@echo off
:: Launcher for Cloudflare_backup.ps1 (keep both files in the same folder).
:: Uses PowerShell 7 (pwsh) if installed, otherwise Windows PowerShell 5.1.
:: Any arguments are passed through, e.g.:
::   Cloudflare_backup.bat -KeepBackups 14
::   Cloudflare_backup.bat -BackupRoot "D:\Backups\Cloudflare"
:: Exit code: 0 = OK, 1 = some calls failed, 2 = fatal error.

setlocal
set "PS=powershell"
where pwsh >nul 2>&1 && set "PS=pwsh"

%PS% -NoProfile -ExecutionPolicy Bypass -File "%~dp0Cloudflare_backup.ps1" %*
exit /b %ERRORLEVEL%
