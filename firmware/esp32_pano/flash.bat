@echo off
cd /d "%~dp0"
set CLI=C:\arduino-cli_1.5.0_Windows_64bit\arduino-cli.exe
set PORT=COM3
set FQBN=esp32:esp32:esp32:UploadSpeed=115200

echo ========================================
echo    ESP32 PANORAMA - Nap code
echo ========================================
echo.

echo [1/2] Compiling...
"%CLI%" compile --fqbn %FQBN% .
if %errorlevel% neq 0 (
    echo.
    echo COMPILE LOI! Kiem tra code va thu lai.
    pause
    exit /b
)

echo.
echo [2/2] Uploading to %PORT% ...
"%CLI%" upload --fqbn %FQBN% -p %PORT% .
if %errorlevel% neq 0 (
    echo.
    echo UPLOAD LOI! Kiem tra COM3 va ESP32.
    pause
    exit /b
)

echo.
echo ====== HOAN TAT! ======
echo.
pause
