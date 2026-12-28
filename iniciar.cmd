@echo off
rem Mantem o Farol rodando. %1 = caminho do pwsh.exe
rem Codigo 0 = Sair pelo menu; 2 = falta token ou endereco do GitLab; outro = caiu, reabre em 1 min.
set FAROL_TAREFA=1
:inicio
"%~1" -NoProfile -ExecutionPolicy Bypass -File "%~dp0gitlab-notify.ps1"
if %errorlevel% equ 0 exit /b 0
if %errorlevel% equ 2 exit /b 2
ping -n 61 127.0.0.1 >nul
rem Espera interrompida = tarefa parada (console fechado): encerra em vez de repetir sem parar
if %errorlevel% neq 0 exit /b 1
goto inicio
