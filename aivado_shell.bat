@echo off
rem aivado_shell.bat -- 进 Aivado 的交互式命令行(等于 python aivado.py shell)。提示符里敲 help 看命令,start_gui 打开图形界面。
python "%~dp0aivado.py" shell %*
