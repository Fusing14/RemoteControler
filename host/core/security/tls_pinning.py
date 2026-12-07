"""
Módulo de Certificate Pinning / TOFU (Trust On First Use) con verificación de huella SHA-256 (CWE-295).
Genera y gestiona el certificado TLS autofirmado del Host y valida huellas criptográficas
en tiempo constante (hmac.compare_digest) para impedir ataques Man-in-the-Middle (MitM).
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
    except Exception:
        return set()


def cleanup_uvicorn_ssl_key(key_path: Optional[Path | str]) -> None:
    """Sobreescribe con ceros y elimina el archivo temporal de clave privada PEM de Uvicorn."""
    if not key_path:
        return
    path = Path(key_path)
    _RUNTIME_KEY_FILES.discard(path)
    try:
        if path.exists():
            size = path.stat().st_size
            if size > 0:
                with open(path, "r+b") as f:
                    f.seek(0)
                    f.write(b"\x00" * size)
                    f.flush()
                    os.fsync(f.fileno())
            path.unlink(missing_ok=True)
    except OSError as exc:
        logger.warning("No se pudo limpiar la clave TLS temporal %s: %s", path.name, exc)


class CertificatePinningError(Exception):
    """Excepción lanzada cuando la huella SHA-256 del certificado TLS no coincide."""
    pass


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


def ensure_host_tls_certificate(
    vault_dir: Path,
    host_device_id: str = "securedeck_host",
    secondary_entropy: Optional[bytes] = None,
    san_ips: Optional[Iterable[str]] = None,
) -> Tuple[Path, bytes, str]:
    """
    Asegura que el Host cuente con un certificado X.509 autofirmado persistido en `vault_dir`.
    La clave privada del certificado se almacena cifrada con Windows DPAPI.
    Incluye SANs para localhost, 127.0.0.1, IP LAN local e IP Tailscale.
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

    if cert_pem_path.exists() and key_dpapi_path.exists():
        try:
            pem_bytes = cert_pem_path.read_bytes()
            cert_obj = x509.load_pem_x509_certificate(pem_bytes)
            # Verificar que la clave privada protegida en DPAPI sigue siendo descifrable
            encrypted_key = key_dpapi_path.read_bytes()
            decrypted_key = unprotect_bytes(encrypted_key, optional_entropy=secondary_entropy)
            if not decrypted_key.strip().startswith(b"-----BEGIN"):
                raise ValueError("Clave privada TLS descifrada inválida")

            existing_ips = _extract_cert_san_ips(cert_obj)
            if requested_ips and not requested_ips.issubset(existing_ips):
                logger.info(
                    "Regenerando certificado TLS del Host para incluir nuevas IPs SAN: %s",
                    sorted(requested_ips - existing_ips),
                )
            else:
                der_bytes = cert_obj.public_bytes(serialization.Encoding.DER)
                fp = compute_cert_sha256_fingerprint(der_bytes)
                return cert_pem_path, der_bytes, fp
        except Exception as e:
            logger.warning("Regenerando certificado TLS del Host tras error de lectura/validación: %s", e)

    # Construir lista completa de SANs (localhost + 127.0.0.1 + LAN + Tailscale + solicitadas)
    all_san_ips = collect_host_san_ips(requested_ips if requested_ips else None)
    san_entries: List[x509.GeneralName] = [x509.DNSName("localhost")]
    for ip_str in all_san_ips:
        san_entries.append(x509.IPAddress(ipaddress.ip_address(ip_str)))

    # Generar nuevo certificado X.509 autofirmado válido por 10 años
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

    encrypted_priv = protect_bytes(priv_pem, optional_entropy=secondary_entropy, description="SecureDeck Host TLS Key")
    cert_pem_path.write_bytes(cert_pem)
    key_dpapi_path.write_bytes(encrypted_priv)
    enforce_restrictive_acls(cert_pem_path)
    enforce_restrictive_acls(key_dpapi_path)

    fingerprint = compute_cert_sha256_fingerprint(cert_der)
    return cert_pem_path, cert_der, fingerprint


def prepare_uvicorn_ssl_files(
    vault_dir: Path,
    host_device_id: str = "securedeck_host",
    secondary_entropy: Optional[bytes] = None,
    san_ips: Optional[Iterable[str]] = None,
) -> Tuple[Path, Path, str]:
    """
    Asegura el certificado X.509 del Host y materializa temporalmente la clave privada
    descifrada desde DPAPI en un archivo PEM restringido con ACLs estrictas para Uvicorn.
    Debe llamarse `cleanup_uvicorn_ssl_key(key_path)` al detener el servidor.
    Retorna (cert_pem_path, runtime_key_pem_path, cert_sha256_fingerprint).
    """
    cert_pem_path, _, fingerprint = ensure_host_tls_certificate(
        vault_dir=vault_dir,
        host_device_id=host_device_id,
        secondary_entropy=secondary_entropy,
        san_ips=san_ips,
    )
    key_dpapi_path = vault_dir / "host_tls_key.dat"
    encrypted_priv = key_dpapi_path.read_bytes()
    priv_pem = unprotect_bytes(encrypted_priv, optional_entropy=secondary_entropy)

    runtime_key_path = vault_dir / f".host_tls_runtime_{os.getpid()}.key"
    runtime_key_path.write_bytes(priv_pem)
    enforce_restrictive_acls(runtime_key_path)
    _RUNTIME_KEY_FILES.add(runtime_key_path)
    return cert_pem_path, runtime_key_path, fingerprint
