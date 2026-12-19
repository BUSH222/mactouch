@echo off
rem Build the Windows verify canvas mactouch_verify.exe (x64, MSVC Build Tools 2022).
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
cd /d "%~dp0"
cl /nologo /O2 /EHsc /std:c++17 /W3 /D_CRT_SECURE_NO_WARNINGS mactouch_verify.cpp mactouch_recognizer.cpp /Fe:mactouch_verify.exe /link user32.lib gdi32.lib
if errorlevel 1 (echo BUILD_FAILED & exit /b 1)
echo BUILD_OK
