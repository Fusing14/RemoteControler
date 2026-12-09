"""
Punto de entrada principal (Panel Web Local + System Tray, CLI Daemon y GUI Legacy) de RemoteControler Host.
Manejo de subcomandos: 'web' (por defecto), 'gui', 'run', 'pair', 'verify-audit', 'set-pin'.
"""

import sys
import argparse
import getpass
import logging
import uvicorn
import qrcode

# Asegurar codificación UTF-8 en consola de Windows para renderizado del QR
if sys.platform == "win32":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception as exc:
        logging.getLogger("RemoteControler.Main").debug("No se pudo reconfigurar stdout UTF-8: %s", type(exc).__name__)
    try:
        from host.engine.handlers.mouse import make_process_dpi_aware
        make_process_dpi_aware()
    except Exception as exc:
        logging.getLogger("RemoteControler.Main").debug("No se pudo activar DPI awareness: %s", type(exc).__name__)

from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.pairing import PairingManager
from host.core.security.anti_replay import AntiReplayValidator
from host.core.security.rate_limiter import RateLimiter
from host.core.security.tls_pinning import cleanup_uvicorn_ssl_key, collect_host_san_ips
from host.core.audit.logger import AuditLogger, verify_audit_log_integrity, install_log_redaction_filter
from host.engine.dispatcher import CommandDispatcher
from host.engine.handlers.unlock import set_unlock_pin
from host.transport.network_utils import (
    get_tailscale_ip,
    validate_bind_address,
    SecurityConfigurationError,
    check_port_available,
    classify_startup_error,
    resolve_startup_port_with_recovery,
)
from host.transport.server import create_app
from host.ui.gui import launch_gui
from host.ui.tray import launch_web_tray
from host.ui.web_panel import DEFAULT_WEB_PANEL_PORT

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s"
)
install_log_redaction_filter()
logger = logging.getLogger("RemoteControler.Main")


def cmd_pair(args):
    """Subcomando 'pair': Genera desafío efímero y muestra código QR para la app móvil."""
    device_store = TrustedDeviceStore()
    pairing_mgr = PairingManager(device_store, default_ttl_seconds=args.ttl)

    endpoint = args.endpoint
    if not endpoint:
        tailscale_ip = get_tailscale_ip()
        if tailscale_ip:
            endpoint = f"{tailscale_ip}:{args.port}"
        elif args.dev:
            endpoint = f"127.0.0.1:{args.port}"
        else:
            print("[-] ERROR: No se detectó ninguna IP de Tailscale activa.")
            print("    Asegúrate de que Tailscale esté conectado o usa '--dev' para pruebas locales.")
            sys.exit(1)

    endpoint_ip = endpoint.split(":", 1)[0].strip()
    device_store.get_host_cert_fingerprint(san_ips=collect_host_san_ips([endpoint_ip]))

    challenge = pairing_mgr.create_pairing_challenge(tailscale_endpoint=endpoint, ttl_seconds=args.ttl)
    qr_payload = pairing_mgr.get_qr_payload()

    print("\n" + "=" * 65)
    print("      REMOTECONTROLER - EMPAREJAMIENTO DE DISPOSITIVO MÓVIL")
    print("=" * 65)
    print(f"[*] Host Device ID : {challenge.host_device_id}")
    print(f"[*] Endpoint       : https://{challenge.tailscale_endpoint}")
    if challenge.cert_fingerprint:
        print(f"[*] TLS SHA-256    : {challenge.cert_fingerprint[:16]}...{challenge.cert_fingerprint[-12:]}")
    print(f"[*] Token Efímero  : {challenge.pairing_token}")
    print(f"[*] Válido por     : {args.ttl} segundos (Token de un solo uso)")
    print(f"[*] Estado Vault   : Guardado seguro en disco ('{pairing_mgr.challenge_path.name}')")
    print("=" * 65)
    print("\nEscanea el siguiente código QR desde la App Móvil de RemoteControler:\n")

    qr = qrcode.QRCode()
    qr.add_data(qr_payload)
    qr.make(fit=True)
    qr.print_ascii(invert=True)

    print("\nPayload crudo (si no puedes escanear):")
    print(qr_payload)
    print("\n" + "=" * 65 + "\n")


def cmd_run(args):
    """Subcomando 'run': Inicia el servidor daemon en la interfaz segura."""
    bind_ip = args.bind_ip
    if not bind_ip:
        bind_ip = get_tailscale_ip()
        if not bind_ip:
            if args.dev:
                bind_ip = "127.0.0.1"
                logger.warning("Modo DEV activo: Enlazando a interfaz local 127.0.0.1")
            else:
                logger.critical("No se detectó la interfaz de Tailscale. Abortando por política Zero-Trust.")
                print("[-] ERROR: No se encontró la interfaz de Tailscale (100.64.0.0/10).")
                print("    El servidor se niega a iniciar para evitar exposición indebida.")
                print("    (Para pruebas locales sin Tailscale, ejecuta con el flag '--dev')")
                sys.exit(1)

    try:
        validated_ip = validate_bind_address(bind_ip, allow_loopback=args.dev)
    except SecurityConfigurationError as e:
        logger.critical("Violación de configuración de seguridad: %s", e)
        sys.exit(1)

    device_store = TrustedDeviceStore()
    anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
    dispatcher = CommandDispatcher(device_store, anti_replay)
    pairing_mgr = PairingManager(device_store)
    rate_limiter = RateLimiter(max_rate_per_second=10.0, base_ban_duration_seconds=300.0)
    audit_logger = AuditLogger()

    is_audit_ok, audit_msg = verify_audit_log_integrity(audit_logger.log_path, audit_logger.get_hmac_key())
    if not is_audit_ok:
        logger.critical("¡ALERTA CRÍTICA DE SEGURIDAD! El registro de auditoría local ha sido manipulado:")
        logger.critical(audit_msg)
        print("[-] FALLO DE INTEGRIDAD: El log de auditoría está corrupto o alterado.")
        sys.exit(1)
    else:
        logger.info("Verificación de integridad de auditoría: OK (%s)", audit_msg)

    try:
        recovery = resolve_startup_port_with_recovery(validated_ip, preferred_port=args.port)
    except OSError as port_err:
        diag = classify_startup_error(port_err, port=args.port)
        logger.critical("Fallo de arranque (%s): %s", diag.kind.value, diag.detail)
        print(f"[-] ERROR: {diag.detail}")
        sys.exit(1)

    active_port = recovery.port
    if recovery.terminated_own_pids:
        audit_logger.log_event(
            event_type="OWN_INSTANCE_RECOVERED",
            result_status="RECOVERED",
            details={
                "port": active_port,
                "terminated_pids": list(recovery.terminated_own_pids),
                "strategy": recovery.strategy,
            },
        )
    if recovery.fallback_active:
        logger.warning(recovery.message)
        audit_logger.log_event(
            event_type="PORT_FALLBACK_ACTIVATED",
            result_status="FALLBACK",
            details={
                "requested_port": recovery.preferred_port,
                "active_port": active_port,
                "strategy": recovery.strategy,
                "conflict_pid": recovery.conflict_owner.pid if recovery.conflict_owner else None,
                "conflict_process": recovery.conflict_owner.name if recovery.conflict_owner else "unknown",
                "is_tailscale_conflict": bool(recovery.conflict_owner and recovery.conflict_owner.is_tailscale),
            },
        )

    try:
        cert_path, key_path, tls_fp = device_store.prepare_tls_server_files(
            san_ips=collect_host_san_ips([validated_ip])
        )
    except Exception as tls_err:
        diag = classify_startup_error(tls_err, port=active_port)
        logger.critical("Fallo de inicialización TLS (%s): %s", diag.kind.value, diag.detail)
        print(f"[-] ERROR: {diag.detail}")
        sys.exit(1)

    audit_logger.log_event(
        event_type="DAEMON_STARTUP",
        result_status="INITIALIZED",
        details={
            "bind_ip": validated_ip,
            "port": active_port,
            "configured_port": args.port,
            "fallback_active": recovery.fallback_active,
            "dev_mode": args.dev,
            "tls_enabled": True,
            "tls_fingerprint_prefix": tls_fp[:16],
        },
    )

    app = create_app(
        dispatcher=dispatcher,
        device_store=device_store,
        pairing_manager=pairing_mgr,
        rate_limiter=rate_limiter,
        audit_logger=audit_logger,
        allow_loopback=args.dev,
    )

    logger.info(
        "Iniciando RemoteControler Host con TLS (https/wss) en %s:%d (SHA-256: %s...)",
        validated_ip,
        active_port,
        tls_fp[:16],
    )
    try:
        uvicorn.run(
            app,
            host=validated_ip,
            port=active_port,
            ssl_certfile=str(cert_path),
            ssl_keyfile=str(key_path),
            log_level="info",
        )
    finally:
        cleanup_uvicorn_ssl_key(key_path)


def cmd_verify_audit(args):
    """Subcomando 'verify-audit': Audita la cadena criptográfica de logs."""
    audit_logger = AuditLogger()
    is_ok, msg = verify_audit_log_integrity(audit_logger.log_path, audit_logger.get_hmac_key())
    print("\n" + "=" * 65)
    print("      AUDITORÍA DE INTEGRIDAD CRIPTOGRÁFICA (HMAC-SHA256)")
    print("=" * 65)
    print(f"[*] Archivo de Log: {audit_logger.log_path}")
    if is_ok:
        print("[+] ESTADO: ÍNTEGRO (Válido)")
        print(f"[+] Detalle: {msg}")
    else:
        print("[-] ESTADO: ¡MANIPULACIÓN O CORRUPCIÓN DETECTADA!")
        print(f"[-] Detalle: {msg}")
    print("=" * 65 + "\n")
    if not is_ok:
        sys.exit(1)


def cmd_set_pin(args):
    """Subcomando 'set-pin': Configura el PIN de Windows Hello protegido por DPAPI."""
    pin = args.pin
    if not pin:
        pin = getpass.getpass("Introduce el nuevo PIN de Windows Hello: ").strip()
        confirm = getpass.getpass("Confirma el PIN de Windows Hello: ").strip()
        if pin != confirm:
            print("[-] ERROR: Los PINs ingresados no coinciden.")
            sys.exit(1)

    if not pin:
        print("[-] ERROR: El PIN no puede estar vacío.")
        sys.exit(1)

    try:
        set_unlock_pin(pin)
        print("[+] ÉXITO: PIN de Windows Hello cifrado y guardado con DPAPI.")
    except Exception as e:
        print(f"[-] ERROR al guardar el PIN: {e}")
        sys.exit(1)


def main():
    # Arranque directo por defecto: Panel Web Local Zero-Trust + System Tray
    if len(sys.argv) == 1:
        launch_web_tray(minimized=False)
        return

    parser = argparse.ArgumentParser(
        description="RemoteControler Host - Sistema de Control Remoto Zero-Trust para Windows"
    )
    parser.add_argument(
        "--legacy-gui",
        action="store_true",
        help="Abre la interfaz clásica de escritorio en Tkinter en lugar del Panel Web Local",
    )
    parser.add_argument(
        "--minimized",
        action="store_true",
        help="Inicia en la bandeja del sistema sin abrir el navegador automáticamente",
    )
    parser.add_argument(
        "--dev",
        action="store_true",
        help="Habilita modo desarrollo local (127.0.0.1)",
    )
    parser.add_argument(
        "--web-port",
        type=int,
        default=DEFAULT_WEB_PANEL_PORT,
        help=f"Puerto preferido para el Panel Web Local en 127.0.0.1 (default: {DEFAULT_WEB_PANEL_PORT})",
    )
    subparsers = parser.add_subparsers(dest="command", required=False)

    # Subcomando web (Panel Web Local + System Tray)
    p_web = subparsers.add_parser("web", help="Inicia el Panel Web Local Zero-Trust y el icono en bandeja")
    p_web.add_argument("--minimized", action="store_true", help="Inicia en bandeja sin abrir el navegador")
    p_web.add_argument("--dev", action="store_true", help="Habilita modo desarrollo local (127.0.0.1)")
    p_web.add_argument(
        "--web-port",
        type=int,
        default=DEFAULT_WEB_PANEL_PORT,
        help=f"Puerto preferido del Panel Web Local (default: {DEFAULT_WEB_PANEL_PORT})",
    )

    # Subcomando gui (por defecto abre Panel Web + Tray; --legacy-gui abre Tkinter)
    p_gui = subparsers.add_parser("gui", help="Inicia la interfaz gráfica (Panel Web + Tray, o Tkinter con --legacy-gui)")
    p_gui.add_argument("--minimized", action="store_true", help="Inicia minimizado en bandeja / segundo plano")
    p_gui.add_argument("--dev", action="store_true", help="Habilita modo desarrollo local (127.0.0.1)")
    p_gui.add_argument("--legacy-gui", action="store_true", help="Usa la interfaz clásica en Tkinter")
    p_gui.add_argument(
        "--web-port",
        type=int,
        default=DEFAULT_WEB_PANEL_PORT,
        help=f"Puerto preferido del Panel Web Local (default: {DEFAULT_WEB_PANEL_PORT})",
    )

    # Subcomando run
    p_run = subparsers.add_parser("run", help="Inicia el servidor daemon en la interfaz segura")
    p_run.add_argument("--bind-ip", type=str, default=None, help="IP específica de enlace (debe ser Tailscale)")
    p_run.add_argument("--port", type=int, default=8443, help="Puerto de escucha (default: 8443)")
    p_run.add_argument("--dev", action="store_true", help="Habilita modo desarrollo local (permite 127.0.0.1)")

    # Subcomando pair
    p_pair = subparsers.add_parser("pair", help="Genera código QR efímero para emparejar cliente móvil")
    p_pair.add_argument("--endpoint", type=str, default=None, help="Endpoint host:puerto a publicitar")
    p_pair.add_argument("--port", type=int, default=8443, help="Puerto a publicitar si no se pasa --endpoint")
    p_pair.add_argument("--ttl", type=int, default=300, help="TTL del token de emparejamiento en segundos (default: 300)")
    p_pair.add_argument("--dev", action="store_true", help="Permite endpoint en localhost para pruebas locales")

    # Subcomando verify-audit
    subparsers.add_parser("verify-audit", help="Verifica la integridad de la cadena de auditoría HMAC")

    # Subcomando set-pin
    p_pin = subparsers.add_parser("set-pin", help="Configura el PIN de Windows Hello cifrado con DPAPI")
    p_pin.add_argument("pin", nargs="?", default=None, help="PIN de desbloqueo (opcional, se solicita si no se pasa)")

    args = parser.parse_args()

    if args.command in (None, "web", "gui"):
        minimized = getattr(args, "minimized", False)
        dev = getattr(args, "dev", False)
        use_legacy = getattr(args, "legacy_gui", False)
        web_port = getattr(args, "web_port", DEFAULT_WEB_PANEL_PORT)
        if use_legacy:
            launch_gui(minimized=minimized, dev_mode=dev)
        else:
            launch_web_tray(minimized=minimized, dev_mode=dev, web_port=web_port)
    elif args.command == "run":
        cmd_run(args)
    elif args.command == "pair":
        cmd_pair(args)
    elif args.command == "verify-audit":
        cmd_verify_audit(args)
    elif args.command == "set-pin":
        cmd_set_pin(args)


if __name__ == "__main__":
    main()
