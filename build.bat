@echo off
rem ============================================================
rem server-guard ビルド (Windows 用ラッパー)
rem 本体は bash スクリプトのため、WSL または Git Bash の bash で
rem build.sh を実行するだけの薄いラッパー。
rem ============================================================
setlocal
where wsl >nul 2>nul
if %ERRORLEVEL% equ 0 (
  wsl bash -lc "cd \"$(wslpath -a '%~dp0')\" && ./build.sh"
  exit /b %ERRORLEVEL%
)
where bash >nul 2>nul
if %ERRORLEVEL% equ 0 (
  bash "%~dp0build.sh"
  exit /b %ERRORLEVEL%
)
echo bash が見つかりません。WSL または Git Bash をインストールしてください。
exit /b 1
