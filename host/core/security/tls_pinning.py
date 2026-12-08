"""
Módulo de Certificate Pinning / TOFU (Trust On First Use) con verificación de huella SHA-256 (CWE-295).
Genera y gestiona el certificado TLS autofirmado del Host con validación previa de correspondencia
certificado/clave, verificación real con ssl.SSLContext.load_cert_chain, auto-recuperación atómica
ante archivos corruptos/truncados/expirados y comparación de huellas en tiempo constante (hmac.compare_digest).
"""

import atexit
import datetime
import hashlib
import hmac
import ipaddress
import logging
import os
import re
import socket
import ssl
import time
from pathlib import Path
from typing import Iterable, List, Optional, Set, Tuple

import psutil
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID

from host.core.security.path_security import enforce_restrictive_acls
from host.core.storage.dpapi import protect_bytes, unprotect_bytes

logger = logging.getLogger("RemoteControler.TLSPinning")

_RUNTIME_KEY_FILES: Set[Path] = set()
_MIN_CERT_REMAINING_VALIDITY = datetime.timedelta(hours=24)


class CertificatePinningError(Exception):
    """Excepción lanzada cuando la huella SHA-256 del certificado TLS no coincide."""


class TlsCertificateError(Exception):
    """Excepción controlada lanzada cuando falla la carga o validación del par TLS del Host."""


def _cleanup_all_runtime_keys() -> None:
    for key_path in list(_RUNTIME_KEY_FILES):
        cleanup_uvicorn_ssl_key(key_path)


atexit.register(_cleanup_all_runtime_keys)


def collect_host_san_ips(extra_ips: Optional[Iterable[str]] = None) -> List[str]:
    """
    Recopila las direcciones IP válidas que deben figurar en el SAN del certificado TLS del Host:
    127.0.0.1, IP de Tailscale (100.64.0.0/10), IP LAN local y cualquier IP explícita pasada.
    """
    candidates: List[str] = ["127.0.0.1"]

    if extra_ips:
        for raw in extra_ips:
            if not raw:
                continue
            cleaned = str(raw).strip()
            if ":" in cleaned and cleaned.count(":") == 1:
                cleaned = cleaned.split(":", 1)[0].strip()
            candidates.append(cleaned)

    try:
        adapters = psutil.net_if_addrs()
        for snics in adapters.values():
            for snic in snics:
                if snic.family == socket.AF_INET and snic.address:
                    addr = snic.address.strip()
                    try:
                        ip_obj = ipaddress.ip_address(addr)
                        if not ip_obj.is_unspecified and not ip_obj.is_link_local and not ip_obj.is_multicast:
                            candidates.append(addr)
                    except ValueError:
                        continue
    except Exception as exc:
        logger.debug("No se pudieron enumerar interfaces locales para SAN TLS: %s", exc)

    unique_valid: List[str] = []
    seen: Set[str] = set()
    for item in candidates:
        try:
            ip_norm = str(ipaddress.ip_address(item))
        except ValueError:
            continue
        if ip_norm not in seen:
            seen.add(ip_norm)
            unique_valid.append(ip_norm)
    return unique_valid


def _extract_cert_san_ips(cert_obj: x509.Certificate) -> Set[str]:
    """Extrae el conjunto de direcciones IP declaradas en la extensión SubjectAlternativeName."""
    try:
        san = cert_obj.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
        return {str(ip) for ip in san.get_values_for_type(x509.IPAddress)}
    except x509.ExtensionNotFound:
        return set()
    except Exception as exc:
        logger.debug("Error extrayendo SAN IPs del certificado TLS: %s", exc)
        return set()


def _get_cert_validity_utc(cert_obj: x509.Certificate) -> Tuple[datetime.datetime, datetime.datetime]:
    """Devuelve (not_before_utc, not_after_utc) con zona UTC explícita compatible con cryptography 41+."""
    not_before = getattr(cert_obj, "not_valid_before_utc", None)
    not_after = getattr(cert_obj, "not_valid_after_utc", None)
    if not_before is None:
        not_before = cert_obj.not_valid_before.replace(tzinfo=datetime.timezone.utc)
    if not_after is None:
        not_after = cert_obj.not_valid_after.replace(tzinfo=datetime.timezone.utc)
    return not_before, not_after


def _secure_zero_and_unlink(path: Path) -> None:
    """Sobrescribe con ceros y elimina un archivo sensible de disco sin lanzar excepciones."""
    if not path.exists():
        return
    try:
        size = path.stat().st_size
        if size > 0:
            with open(path, "r+b") as f:
                f.seek(0)
                f.write(b"\x00" * size)
                f.flush()
                os.fsync(f.fileno())
    except OSError as exc:
        logger.debug("No se pudo sobrescribir %s antes de eliminar: %s", path.name, exc)

    try:
        path.unlink(missing_ok=True)
    except PermissionError:
        enforce_restrictive_acls(path.parent)
        enforce_restrictive_acls(path)
        try:
            path.unlink(missing_ok=True)
        except OSError as retry_exc:
            logger.warning("No se pudo eliminar el archivo TLS %s tras reparar ACL: %s", path.name, retry_exc)
    except OSError as exc:
        logger.warning("No se pudo eliminar el archivo TLS %s: %s", path.name, exc)


def _atomic_write_bytes(target_path: Path, data: bytes) -> None:
    """Escribe datos de forma atómica (temporal + fsync + replace) y aplica ACLs restrictivas."""
    target_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = target_path.parent / f".{target_path.name}.{os.getpid()}.{time.time_ns()}.tmp"
    try:
        with open(tmp_path, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        enforce_restrictive_acls(tmp_path)
        try:
            os.replace(tmp_path, target_path)
        except PermissionError:
            enforce_restrictive_acls(target_path.parent)
            if target_path.exists():
                enforce_restrictive_acls(target_path)
            os.replace(tmp_path, target_path)
        enforce_restrictive_acls(target_path)
    except Exception:
        _secure_zero_and_unlink(tmp_path)
        raise


def _backup_and_clean_corrupt_tls_files(
    cert_pem_path: Path,
    key_dpapi_path: Path,
    reason: str,
) -> None:
    """
    Respalda el certificado corrupto (sin exponer claves privadas) y limpia de forma segura
    los artefactos TLS dañados antes de regenerar un par limpio.
    """
    logger.warning("Limpiando archivos TLS inválidos para auto-recuperación (%s).", reason)
    if cert_pem_path.exists():
        backup_path = cert_pem_path.with_name(f"{cert_pem_path.name}.corrupt.bak")
        try:
            os.replace(cert_pem_path, backup_path)
            enforce_restrictive_acls(backup_path)
        except OSError as exc:
            logger.debug("No se pudo respaldar certificado corrupto %s: %s", cert_pem_path.name, exc)
            _secure_zero_and_unlink(cert_pem_path)

    # La clave DPAPI dañada se limpia con sobrescritura de ceros (nunca se respalda en texto plano)
    _secure_zero_and_unlink(key_dpapi_path)


def cleanup_uvicorn_ssl_key(key_path: Optional[Path | str]) -> None:
    """Sobreescribe con ceros y elimina el archivo temporal de clave privada PEM de Uvicorn."""
    if not key_path:
        return
    path = Path(key_path)
    _RUNTIME_KEY_FILES.discard(path)
    _secure_zero_and_unlink(path)


def normalize_fingerprint(fp: str) -> str:
    """Normaliza una huella SHA-256 eliminando separadores (':', espacios) y pasando a minúsculas."""
    cleaned = re.sub(r"[^0-9a-fA-F]", "", fp.strip()).lower()
    if len(cleaned) != 64:
        raise ValueError(f"Huella SHA-256 inválida (se esperaban 64 caracteres hex): {fp}")
    return cleaned


def compute_cert_sha256_fingerprint(cert_der_or_pem: bytes) -> str:
    """
    Calcula la huella SHA-256 (64 caracteres hex en minúsculas) de un certificado X.509
    en formato DER o PEM.
    """
    if not cert_der_or_pem:
        raise ValueError("El certificado no puede estar vacío.")

    if cert_der_or_pem.strip().startswith(b"-----BEGIN"):
        cert_obj = x509.load_pem_x509_certificate(cert_der_or_pem)
        der_bytes = cert_obj.public_bytes(serialization.Encoding.DER)
    else:
        der_bytes = bytes(cert_der_or_pem)

    return hashlib.sha256(der_bytes).hexdigest().lower()


def verify_certificate_fingerprint(
    presented_cert_or_fingerprint: bytes | str,
    expected_fingerprint: str,
) -> bool:
    """
    Verifica en tiempo constante (CWE-208 / CWE-295) si el certificado presentado
    coincide exactamente con la huella SHA-256 fijada (Pinned Fingerprint).
    """
    if not expected_fingerprint or not presented_cert_or_fingerprint:
        return False

    try:
        clean_expected = normalize_fingerprint(expected_fingerprint)
        if isinstance(presented_cert_or_fingerprint, (bytes, bytearray)):
            actual_fp = compute_cert_sha256_fingerprint(bytes(presented_cert_or_fingerprint))
        else:
            actual_fp = normalize_fingerprint(str(presented_cert_or_fingerprint))

        return hmac.compare_digest(actual_fp.encode("ascii"), clean_expected.encode("ascii"))
    except Exception as e:
        logger.warning("Fallo en validación de Certificate Pinning: %s", e)
        return False


def validate_tls_cert_and_key_bytes(
    cert_pem_bytes: bytes,
    key_pem_bytes: bytes,
    required_san_ips: Optional[Set[str]] = None,
) -> Tuple[x509.Certificate, bytes, str]:
    """
    Valida criptográficamente que:
    1. Tanto el certificado PEM como la clave privada PEM existen y no están vacíos.
    2. El certificado está vigente (no caducado ni a punto de caducar).
    3. La clave pública del certificado coincide exactamente con la clave privada.
    4. Todas las IPs SAN requeridas (ej. Tailscale 100.x.x.x) están cubiertas.
    Retorna (cert_obj, cert_der_bytes, sha256_fingerprint).
    """
    if not cert_pem_bytes or not cert_pem_bytes.strip():
        raise TlsCertificateError("El archivo de certificado TLS está vacío.")
    if not key_pem_bytes or not key_pem_bytes.strip():
        raise TlsCertificateError("La clave privada TLS descifrada está vacía.")
    if not cert_pem_bytes.strip().startswith(b"-----BEGIN"):
        raise TlsCertificateError("Formato PEM de certificado TLS inválido.")
    if not key_pem_bytes.strip().startswith(b"-----BEGIN"):
        raise TlsCertificateError("Formato PEM de clave privada TLS inválido.")

    try:
        cert_obj = x509.load_pem_x509_certificate(cert_pem_bytes)
    except Exception as exc:
        raise TlsCertificateError(f"Certificado TLS corrupto o truncado: {exc}") from exc

    try:
        priv_obj = serialization.load_pem_private_key(key_pem_bytes, password=None)
    except Exception as exc:
        raise TlsCertificateError(f"Clave privada TLS corrupta o ilegible: {exc}") from exc

    now = datetime.datetime.now(datetime.timezone.utc)
    not_before, not_after = _get_cert_validity_utc(cert_obj)
    if not_after <= now + _MIN_CERT_REMAINING_VALIDITY:
        raise TlsCertificateError("El certificado TLS del Host ha expirado o está próximo a caducar.")
    if not_before > now + datetime.timedelta(minutes=5):
        raise TlsCertificateError("El certificado TLS aún no es válido (fecha futura).")

    cert_pub_der = cert_obj.public_key().public_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    priv_pub_der = priv_obj.public_key().public_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    if not hmac.compare_digest(cert_pub_der, priv_pub_der):
        raise TlsCertificateError("El certificado TLS y la clave privada no coinciden entre sí.")

    if required_san_ips:
        existing_ips = _extract_cert_san_ips(cert_obj)
        missing_ips = required_san_ips - existing_ips
        if missing_ips:
            raise TlsCertificateError(
                f"El certificado TLS no cubre las IPs SAN actuales: {sorted(missing_ips)}"
            )

    der_bytes = cert_obj.public_bytes(serialization.Encoding.DER)
    fingerprint = compute_cert_sha256_fingerprint(der_bytes)
    return cert_obj, der_bytes, fingerprint


def verify_ssl_context_loads(cert_pem_path: Path, key_pem_path: Path) -> ssl.SSLContext:
    """
    Comprueba que el par certificado/clave en disco existe, no está vacío y carga sin errores
    en un ssl.SSLContext TLS >= 1.2 antes de arrancar Uvicorn.
    """
    if not cert_pem_path.is_file() or cert_pem_path.stat().st_size == 0:
        raise TlsCertificateError(f"Archivo de certificado TLS ausente o vacío: {cert_pem_path.name}")
    if not key_pem_path.is_file() or key_pem_path.stat().st_size == 0:
        raise TlsCertificateError(f"Archivo de clave privada TLS ausente o vacío: {key_pem_path.name}")

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(certfile=str(cert_pem_path), keyfile=str(key_pem_path))
    return ctx


def _generate_and_persist_host_tls_certificate(
    vault_dir: Path,
    cert_pem_path: Path,
    key_dpapi_path: Path,
    host_device_id: str,
    secondary_entropy: Optional[bytes],
    requested_ips: Set[str],
) -> Tuple[Path, bytes, str]:
    """Genera un par X.509 RSA-2048 autofirmado y lo persiste de forma atómica con DPAPI y ACLs."""
    vault_dir.mkdir(parents=True, exist_ok=True)
    enforce_restrictive_acls(vault_dir)

    all_san_ips = collect_host_san_ips(requested_ips if requested_ips else None)
    san_entries: List[x509.GeneralName] = [x509.DNSName("localhost")]
    for ip_str in all_san_ips:
        san_entries.append(x509.IPAddress(ipaddress.ip_address(ip_str)))

    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = issuer = x509.Name([
        x509.NameAttribute(NameOID.ORGANIZATION_NAME, "SecureDeck Zero-Trust Host"),
        x509.NameAttribute(NameOID.COMMON_NAME, f"securedeck-{host_device_id[:16]}"),
    ])

    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=3650))
        .add_extension(
            x509.SubjectAlternativeName(san_entries),
            critical=False,
        )
        .sign(private_key, hashes.SHA256())
    )

    cert_pem = cert.public_bytes(serialization.Encoding.PEM)
    cert_der = cert.public_bytes(serialization.Encoding.DER)
    priv_pem = private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )

    encrypted_priv = protect_bytes(
        priv_pem,
        optional_entropy=secondary_entropy,
        description="SecureDeck Host TLS Key",
    )
    _atomic_write_bytes(cert_pem_path, cert_pem)
    _atomic_write_bytes(key_dpapi_path, encrypted_priv)

    fingerprint = compute_cert_sha256_fingerprint(cert_der)
    return cert_pem_path, cert_der, fingerprint


def ensure_host_tls_certificate(
    vault_dir: Path,
    host_device_id: str = "securedeck_host",
    secondary_entropy: Optional[bytes] = None,
    san_ips: Optional[Iterable[str]] = None,
    force_regenerate: bool = False,
) -> Tuple[Path, bytes, str]:
    """
    Asegura que el Host cuente con un certificado X.509 autofirmado válido y coincidente con su clave
    privada cifrada en DPAPI dentro de `vault_dir`.
    Si el certificado está corrupto, truncado, expirado, no coincide con la clave privada o faltan
    SANs requeridos, respalda/limpia de forma segura y regenera atómicamente con ACLs correctas.
    Retorna (cert_pem_path, cert_der_bytes, cert_sha256_fingerprint).
    """
    vault_dir.mkdir(parents=True, exist_ok=True)
    cert_pem_path = vault_dir / "host_tls_cert.pem"
    key_dpapi_path = vault_dir / "host_tls_key.dat"

    requested_ips: Set[str] = set()
    if san_ips is not None:
        for raw in san_ips:
            try:
                requested_ips.add(str(ipaddress.ip_address(str(raw).strip())))
            except ValueError:
                continue

    if not force_regenerate and cert_pem_path.exists() and key_dpapi_path.exists():
        try:
            pem_bytes = cert_pem_path.read_bytes()
            encrypted_key = key_dpapi_path.read_bytes()
            if not encrypted_key:
                raise TlsCertificateError("El archivo DPAPI de clave privada TLS está vacío.")
            decrypted_key = unprotect_bytes(encrypted_key, optional_entropy=secondary_entropy)
            _, der_bytes, fp = validate_tls_cert_and_key_bytes(
                cert_pem_bytes=pem_bytes,
                key_pem_bytes=decrypted_key,
                required_san_ips=requested_ips or None,
            )
            return cert_pem_path, der_bytes, fp
        except Exception as exc:
            _backup_and_clean_corrupt_tls_files(
                cert_pem_path=cert_pem_path,
                key_dpapi_path=key_dpapi_path,
                reason=str(exc),
            )
    elif force_regenerate or cert_pem_path.exists() or key_dpapi_path.exists():
        reason = "regeneración forzada" if force_regenerate else "par certificado/clave incompleto"
        _backup_and_clean_corrupt_tls_files(
            cert_pem_path=cert_pem_path,
            key_dpapi_path=key_dpapi_path,
            reason=reason,
        )

    return _generate_and_persist_host_tls_certificate(
        vault_dir=vault_dir,
        cert_pem_path=cert_pem_path,
        key_dpapi_path=key_dpapi_path,
        host_device_id=host_device_id,
        secondary_entropy=secondary_entropy,
        requested_ips=requested_ips,
    )


def prepare_uvicorn_ssl_files(
    vault_dir: Path,
    host_device_id: str = "securedeck_host",
    secondary_entropy: Optional[bytes] = None,
    san_ips: Optional[Iterable[str]] = None,
) -> Tuple[Path, Path, str]:
    """
    Asegura el certificado X.509 del Host, materializa atómicamente la clave privada temporal
    protegida con ACLs estrictas y verifica que `ssl.SSLContext.load_cert_chain` carga sin errores.
    Si `load_cert_chain` detecta corrupción/desajuste, regenera automáticamente una vez.
    Debe llamarse `cleanup_uvicorn_ssl_key(key_path)` al detener el servidor.
    Retorna (cert_pem_path, runtime_key_pem_path, cert_sha256_fingerprint).
    """
    last_error: Optional[Exception] = None
    for attempt in range(2):
        force_regen = attempt > 0
        runtime_key_path: Optional[Path] = None
        try:
            cert_pem_path, _, fingerprint = ensure_host_tls_certificate(
                vault_dir=vault_dir,
                host_device_id=host_device_id,
                secondary_entropy=secondary_entropy,
                san_ips=san_ips,
                force_regenerate=force_regen,
            )
            key_dpapi_path = vault_dir / "host_tls_key.dat"
            encrypted_priv = key_dpapi_path.read_bytes()
            priv_pem = unprotect_bytes(encrypted_priv, optional_entropy=secondary_entropy)

            runtime_key_path = vault_dir / f".host_tls_runtime_{os.getpid()}.key"
            _atomic_write_bytes(runtime_key_path, priv_pem)
            _RUNTIME_KEY_FILES.add(runtime_key_path)

            verify_ssl_context_loads(cert_pem_path, runtime_key_path)
            return cert_pem_path, runtime_key_path, fingerprint
        except (ssl.SSLError, TlsCertificateError, ValueError, OSError) as exc:
            last_error = exc
            if runtime_key_path is not None:
                cleanup_uvicorn_ssl_key(runtime_key_path)
            if attempt == 0:
                logger.warning(
                    "load_cert_chain/validación TLS falló (%s); regenerando certificado automáticamente.",
                    exc,
                )
                continue
            raise TlsCertificateError(f"No se pudo inicializar el contexto TLS: {exc}") from exc

    raise TlsCertificateError(f"No se pudo inicializar el contexto TLS: {last_error}")
