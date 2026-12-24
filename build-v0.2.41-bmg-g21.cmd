@echo off
setlocal
rem Build the patched Strata v0.2.41 SYCL engine for Intel Arc B580 / B570 (bmg-g21).
rem Run this from a clean Strata v0.2.41 source checkout after applying
rem patches\0.2.41-b580-qwen4-kit.patch. Override the variables below if your
rem Visual Studio, Windows SDK, oneAPI, or source tree lives elsewhere.

if not defined STRATA_SRC set "STRATA_SRC=%CD%"
if not defined BUILD_DIR set "BUILD_DIR=%STRATA_SRC%\build-v0.2.41-bmg-g21"
if not defined VS_DEV_CMD set "VS_DEV_CMD=C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\VsDevCmd.bat"
if not defined ONESDK set "ONESDK=H:\Qwen4-35B-A3B\.runtime\strata-native-20261205\dflash2-b580-20261205\sycl-port\oneapi"
if not defined WDK_ROOT set "WDK_ROOT=C:\Program Files (x86)\Windows Kits\10"
if not defined WDK_VER set "WDK_VER=10.0.26100.0"

call "%VS_DEV_CMD%" -arch=x64 -host_arch=x64 >nul
if errorlevel 1 exit /b 1

if not exist "%BUILD_DIR%" mkdir "%BUILD_DIR%"
if not exist "%BUILD_DIR%\tmp" mkdir "%BUILD_DIR%\tmp"
set "TEMP=%BUILD_DIR%\tmp"
set "TMP=%BUILD_DIR%\tmp"

set "ICROOT=%ONESDK%\Library"
set "PATH=%ONESDK%\bin;%ICROOT%\bin;%ICROOT%\bin\compiler;%WDK_ROOT%\bin\%WDK_VER%\x64;%PATH%"
set "INCLUDE=%ICROOT%\include;%INCLUDE%;%WDK_ROOT%\Include\%WDK_VER%\ucrt;%WDK_ROOT%\Include\%WDK_VER%\um;%WDK_ROOT%\Include\%WDK_VER%\shared;%WDK_ROOT%\Include\%WDK_VER%\winrt"
set "LIB=%ICROOT%\lib;%LIB%;%WDK_ROOT%\Lib\%WDK_VER%\ucrt\x64;%WDK_ROOT%\Lib\%WDK_VER%\um\x64"

icx --version
cmake -G Ninja -S "%STRATA_SRC%\engine\sycl" -B "%BUILD_DIR%" -DCMAKE_EXE_LINKER_FLAGS=-fsycl-max-parallel-link-jobs=8 -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=icx -DCMAKE_CXX_COMPILER=icx -DSTRATA_SYCL_AOT=bmg-g21 -DSTRATA_SYCL_PARITY=OFF -DSTRATA_SYCL_NO_ONEMKL=ON -DSTRATA_GEOMETRY=q4_lite -DSTRATA_Q4S=OFF
if errorlevel 1 exit /b 1

cmake --build "%BUILD_DIR%" --target strata --parallel 8
if errorlevel 1 exit /b 1

echo.
echo Build completed: %BUILD_DIR%\strata.exe
echo For --lora-scaled, copy ggml-base.dll and libomp.dll next to strata.exe.
exit /b 0
