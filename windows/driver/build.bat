@echo off
rem Build mactouchpump2.sys with MSVC Build Tools + WDK (KMDF 1.15, x64).
setlocal
set KITS=C:\Program Files (x86)\Windows Kits\10
set WDKVER=10.0.26100.0
set WDFVER=1.15
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
cd /d "%~dp0"
cl /nologo /c /kernel /GS- /W4 /O1 /Gy /Gz /GR- /EHs-c- /Zc:wchar_t- /D_AMD64_ /DAMD64 ^
   /I "%KITS%\Include\%WDKVER%\km" ^
   /I "%KITS%\Include\%WDKVER%\shared" ^
   /I "%KITS%\Include\wdf\kmdf\%WDFVER%" ^
   /Fomactouchpump2.obj mactouchpump.c
if errorlevel 1 (echo COMPILE_FAILED & exit /b 1)
link /nologo /DRIVER /SUBSYSTEM:NATIVE /ENTRY:FxDriverEntry /NODEFAULTLIB /OPT:REF /OPT:ICF ^
   /OUT:mactouchpump2.sys ^
   /LIBPATH:"%KITS%\Lib\%WDKVER%\km\x64" ^
   /LIBPATH:"%KITS%\Lib\wdf\kmdf\x64\%WDFVER%" ^
   mactouchpump2.obj ntoskrnl.lib hal.lib wmilib.lib bufferoverflowk.lib ^
   wdfdriverentry.lib wdfldr.lib
if errorlevel 1 (echo LINK_FAILED & exit /b 1)
echo BUILD_OK
