@echo off
setlocal EnableExtensions
pushd "%~dp0"

set "SCRIPT=%~dp0xp3-generic.ps1"
set "ARCHIVE="
set "PLUGIN="
set "EXE="
set /a ARCHIVE_COUNT=0
set /a PLUGIN_COUNT=0
set /a EXE_COUNT=0

for %%F in ("%~dp0*.xp3") do if exist "%%~fF" (
    set /a ARCHIVE_COUNT+=1
    set "ARCHIVE=%%~fF"
)
for %%F in ("%~dp0*.tpm") do if exist "%%~fF" (
    set /a PLUGIN_COUNT+=1
    set "PLUGIN=%%~fF"
)
for %%F in ("%~dp0*.exe") do if exist "%%~fF" (
    set /a EXE_COUNT+=1
    set "EXE=%%~fF"
)

if not exist "%SCRIPT%" (
    echo xp3-generic.ps1 파일을 찾을 수 없습니다.
    pause
    popd
    exit /b 1
)
if not "%ARCHIVE_COUNT%"=="1" (
    echo XP3 파일은 이 폴더에 정확히 1개 있어야 합니다.
    pause
    popd
    exit /b 1
)
if not "%PLUGIN_COUNT%"=="1" (
    echo TPM 파일은 이 폴더에 정확히 1개 있어야 합니다.
    pause
    popd
    exit /b 1
)
if not "%EXE_COUNT%"=="1" (
    echo EXE 파일은 이 폴더에 정확히 1개 있어야 합니다.
    pause
    popd
    exit /b 1
)

echo XP3, TPM, EXE를 분석하고 추출합니다.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -ArchivePath "%ARCHIVE%" -PluginPath "%PLUGIN%" -ExecutablePath "%EXE%" -Force
set "RESULT=%ERRORLEVEL%"

if "%RESULT%"=="0" (
    echo 작업이 완료되었습니다.
) else (
    echo 지원되지 않는 보호 방식이거나 작업에 실패했습니다.
)
pause
popd
exit /b %RESULT%
