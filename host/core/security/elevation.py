"""Privilegios del proceso Windows."""
import os
import sys


def is_elevated_admin() -> bool:
    """Comprueba si el proceso actual cuenta con privilegios de Administrador (UAC elevado)."""
    if sys.platform != "win32":
        return os.getuid() == 0 if hasattr(os, "getuid") else False
    try:
        import ctypes
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False
