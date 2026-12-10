"""Privilegios del proceso Windows y relanzamiento UAC."""
import logging
import os
import sys
from pathlib import Path

logger = logging.getLogger(__name__)


def is_elevated_admin() -> bool:
    """Comprueba si el proceso actual cuenta con privilegios de Administrador (UAC elevado)."""
    if sys.platform != "win32":
        return os.getuid() == 0 if hasattr(os, "getuid") else False
    try:
        import ctypes
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False



def relaunch_as_admin() -> bool:
    """Solicita elevación UAC y relanza el proceso actual con privilegios de Administrador."""
    if sys.platform != "win32":
        return False
    try:
        import ctypes
        project_root = Path(__file__).resolve().parent.parent.parent.parent
        bat_path = project_root / "Iniciar_SecureDeck.bat"
        if bat_path.exists():
            ret = ctypes.windll.shell32.ShellExecuteW(
                None,
                "runas",
                str(bat_path),
                " ".join(f'"{arg}"' for arg in sys.argv[1:]).strip(),
                str(project_root),
                1,
            )
            return ret > 32

        params = " ".join(f'"{arg}"' for arg in sys.argv[1:])
        cmd_file = sys.argv[0]
        ret = ctypes.windll.shell32.ShellExecuteW(
            None,
            "runas",
            sys.executable,
            f'"{cmd_file}" {params}'.strip(),
            str(project_root),
            1,
        )
        return ret > 32
    except Exception as e:
        logger.error("Error al solicitar elevación UAC: %s", e)
        return False
