/// Cliente de emparejamiento seguro fuera de banda (QR Scanning & Pairing Exchange).
/// Valida la firma Ed25519 del Host antes de establecer la conexión o enviar credenciales,
/// y persiste los metadatos de red (IP Tailscale y huella TLS para Certificate Pinning).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:cryptography/cryptography.dart';

import '../crypto/key_manager.dart';
import '../crypto/canonical.dart';
import '../transport/certificate_pinning.dart';
import 'saved_hosts_service.dart';

class PairingClient {
  static const String keyPairedEndpoint = 'rc_paired_endpoint_v1';
  static const String keyPairedHostDeviceId = 'rc_paired_host_device_id_v1';
  static const String keyPairedLanIp = 'rc_paired_lan_ip';
  static const String keyPairedCertFingerprint = 'rc_paired_cert_fingerprint';

  final KeyManager _keyManager;
  final SecureStorageAdapter _storage;
  final http.Client? _customHttpClient;

  PairingClient({
    required KeyManager keyManager,
    required SecureStorageAdapter storage,
    http.Client? httpClient,
  })  : _keyManager = keyManager,
        _storage = storage,
        _customHttpClient = httpClient;

  KeyManager get keyManager => _keyManager;
  SecureStorageAdapter get storage => _storage;

  /// Procesa el contenido crudo escaneado desde el código QR:
  /// 1. Parsea el JSON del desafío emitido por el Host.
  /// 2. Comprueba que el token no haya expirado.
  /// 3. Verifica criptográficamente la firma Ed25519 del Host.
  /// 4. Realiza la llamada HTTP POST /pair para intercambiar credenciales.
  /// 5. Persiste el endpoint de Tailscale y la huella SHA-256 TLS.
  Future<String> pairWithQrContent(
    String qrContent, {
    String deviceLabel = 'Mobile Control Client',
  }) async {
    await _keyManager.ensureInitialized();

    Map<String, dynamic> challenge;
    try {
      challenge = json.decode(qrContent) as Map<String, dynamic>;
    } catch (e) {
      throw const SecurityStorageException(
          'El código QR escaneado no contiene un formato JSON válido.');
    }

    final requiredFields = [
      'host_device_id',
      'host_public_key_hex',
      'tailscale_endpoint',
      'pairing_token',
      'expires_at',
      'signature'
    ];
    for (final field in requiredFields) {
      if (!challenge.containsKey(field)) {
        throw SecurityStorageException(
            'Código QR incompleto: falta el campo obligatorio "$field".');
      }
    }

    // 1. Control de expiración del token
    final expiresAt = challenge['expires_at'] as int;
    final now = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    if (now > expiresAt) {
      throw const SecurityStorageException(
          'El código QR de emparejamiento ha expirado. Genera uno nuevo en el Host.');
    }

    // 2. Verificación criptográfica de la firma del Host
    final hostPubHex = challenge['host_public_key_hex'] as String;
    final hostPubBytes = _hexToBytes(hostPubHex);
    final hostPubKey = SimplePublicKey(hostPubBytes, type: KeyPairType.ed25519);

    final canonicalData = {
      'expires_at': expiresAt,
      'host_device_id': challenge['host_device_id'],
      'host_public_key_hex': hostPubHex,
      'pairing_token': challenge['pairing_token'],
      'tailscale_endpoint': challenge['tailscale_endpoint'],
      'version': challenge['version'] ?? 1,
    };

    final canonicalBytes = canonicalizeToBytes(canonicalData);
    final rawSignature = base64.decode(challenge['signature'] as String);

    final ed25519 = Ed25519();
    final isHostSignatureValid = await ed25519.verify(
      canonicalBytes,
      signature: Signature(rawSignature, publicKey: hostPubKey),
    );

    if (!isHostSignatureValid) {
      throw const SecurityStorageException(
        'ALERTA DE SEGURIDAD: La firma digital del Host en el QR no es válida. '
        'Posible código QR falsificado o ataque de suplantación en curso.',
      );
    }

    // 3. Intercambio HTTPS seguro vía POST /pair con Certificate Pinning estricto
    final rawEndpoint = (challenge['tailscale_endpoint'] as String).trim();
    final endpoint = rawEndpoint
        .replaceAll(RegExp(r'^(https?|wss?)://'), '')
        .replaceAll(RegExp(r'/+$'), '');
    final qrCertFp = (challenge['cert_fingerprint'] as String?)?.trim();
    final url = Uri.parse('https://$endpoint/pair');

    if (_customHttpClient == null &&
        !CertificatePinningVerifier.hasValidFingerprint(qrCertFp)) {
      throw const SecurityStorageException(
        'El código QR no incluye una huella TLS SHA-256 válida. '
        'Actualiza el Host de Windows y genera un nuevo código QR para emparejar con TLS.',
      );
    }

    final requestBody = json.encode({
      'pairing_token': challenge['pairing_token'],
      'client_public_key_hex': _keyManager.publicKeyHex,
      'client_device_id': _keyManager.deviceId,
      'label': deviceLabel,
    });

    http.Client? ephemeralPinnedClient;
    final activeClient = _customHttpClient ??
        (ephemeralPinnedClient = IOClient(
          CertificatePinningVerifier.createPinnedHttpClient(
            pinnedFingerprint: qrCertFp,
            connectionTimeout: const Duration(seconds: 10),
          ),
        ));

    http.Response response;
    try {
      response = await activeClient
          .post(
            url,
            headers: {'Content-Type': 'application/json'},
            body: requestBody,
          )
          .timeout(const Duration(seconds: 10));
    } on HandshakeException {
      throw const SecurityStorageException(
        'Certificado TLS rechazado durante el emparejamiento (Pinning SHA-256). '
        'Genera un código QR nuevo desde el Host.',
      );
    } catch (e) {
      throw SecurityStorageException(
        'Fallo de conexión HTTPS al contactar el Host en $endpoint. '
        'Verifica que el servidor TLS esté activo y Tailscale conectado.',
      );
    } finally {
      ephemeralPinnedClient?.close();
    }

    if (response.statusCode != 200) {
      throw SecurityStorageException(
          'El Host rechazó el emparejamiento (HTTP ${response.statusCode}).');
    }

    String? respCertFp;
    try {
      final respJson = json.decode(response.body) as Map<String, dynamic>;
      respCertFp = respJson['cert_fingerprint'] as String?;
    } catch (_) {}

    final lanIp = challenge['lan_ip'] as String?;
    final certFp = (challenge['cert_fingerprint'] as String?) ?? respCertFp;

    // 4. Persistencia del endpoint verificado en Hardware Keystore / Keychain
    await _storage.write(keyPairedEndpoint, endpoint);
    await _storage.write(
        keyPairedHostDeviceId, challenge['host_device_id'] as String);

    if (lanIp != null && lanIp.trim().isNotEmpty) {
      await _storage.write(keyPairedLanIp, lanIp.trim());
    }
    if (certFp != null && certFp.trim().isNotEmpty) {
      await _storage.write(keyPairedCertFingerprint, certFp.trim());
    }

    // 5. Registrar en el gestor multi-PC
    try {
      final hostsService = SavedHostsService(storage: _storage);
      await hostsService.addOrUpdateHost(
        endpoint: endpoint,
        deviceId: challenge['host_device_id'] as String,
        lanIp: lanIp,
        certFingerprint: certFp,
      );
    } catch (_) {}

    return endpoint;
  }

  /// Recupera el endpoint del Host emparejado previamente, si existe.
  Future<String?> getPairedEndpoint() async {
    return _storage.read(keyPairedEndpoint);
  }

  /// Recupera el device_id del Host emparejado.
  Future<String?> getPairedHostDeviceId() async {
    return _storage.read(keyPairedHostDeviceId);
  }

  /// Recupera la IP LAN local del Host (opcional).
  Future<String?> getPairedLanIp() async {
    return _storage.read(keyPairedLanIp);
  }

  /// Guarda la IP LAN local del Host (opcional).
  Future<void> savePairedLanIp(String ip) async {
    await _storage.write(keyPairedLanIp, ip);
  }

  /// Recupera la huella SHA-256 del certificado del Host (Certificate Pinning).
  Future<String?> getPairedCertFingerprint() async {
    return _storage.read(keyPairedCertFingerprint);
  }

  /// Guarda la huella SHA-256 del certificado del Host.
  Future<void> savePairedCertFingerprint(String fingerprint) async {
    await _storage.write(keyPairedCertFingerprint, fingerprint);
  }

  /// Desvincula el teléfono del Host y purga los secretos de sesión.
  Future<void> unpair() async {
    await _storage.delete(keyPairedEndpoint);
    await _storage.delete(keyPairedHostDeviceId);
    await _storage.delete(keyPairedLanIp);
    await _storage.delete(keyPairedCertFingerprint);
  }

  static Uint8List _hexToBytes(String hex) {
    final clean = hex.replaceAll(' ', '');
    final result = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < result.length; i++) {
      result[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return result;
  }
}
