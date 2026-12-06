import 'dart:convert';
import 'dart:typed_data';
import 'package:test/test.dart';

import 'package:remote_controler_mobile/transport/certificate_pinning.dart';
import 'package:remote_controler_mobile/services/saved_hosts_service.dart';
import 'package:remote_controler_mobile/crypto/key_manager.dart';

void main() {
  group('Fase 1 #6 & #4 - Certificate Pinning SHA-256 y Tiempo Constante', () {
    test('Calcula SHA-256 síncrono correctamente y compara en tiempo constante',
        () {
      final sampleDer =
          Uint8List.fromList(utf8.encode('SecureDeck-Test-Certificate-DER'));
      final fp1 = CertificatePinningVerifier.computeSha256HexSync(sampleDer);
      final fp2 = CertificatePinningVerifier.computeSha256HexSync(sampleDer);

      expect(fp1.length, equals(64));
      expect(CertificatePinningVerifier.constantTimeEquals(fp1, fp2), isTrue);
      expect(
        CertificatePinningVerifier.constantTimeEquals(fp1, fp1.toUpperCase()),
        isTrue,
      );
      expect(
        CertificatePinningVerifier.constantTimeEquals(fp1, '0' * 64),
        isFalse,
      );
      expect(
        CertificatePinningVerifier.constantTimeEquals(fp1, ''),
        isFalse,
      );
    });

    test(
        'verifyCertificateDer rechaza certificados sin pin o con huella distinta (MitM)',
        () {
      final legitimateDer = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      final attackerDer = Uint8List.fromList([9, 9, 9, 9, 9, 9, 9, 9]);
      final pinnedHex =
          CertificatePinningVerifier.computeSha256HexSync(legitimateDer);

      // Certificado legítimo coincide con el pin del QR
      expect(
        CertificatePinningVerifier.verifyCertificateDer(
            legitimateDer, pinnedHex),
        isTrue,
      );

      // Certificado de atacante MitM es rechazado tajantemente
      expect(
        CertificatePinningVerifier.verifyCertificateDer(attackerDer, pinnedHex),
        isFalse,
      );

      // Sin fingerprint anclado se rechaza por defecto (Zero-Trust)
      expect(
        CertificatePinningVerifier.verifyCertificateDer(legitimateDer, null),
        isFalse,
      );
      expect(
        CertificatePinningVerifier.verifyCertificateDer(legitimateDer, ''),
        isFalse,
      );
    });
  });

  group(
      'SavedHostsService - Retrocompatibilidad sin campos WoL y Certificate Pinning',
      () {
    test(
        'SavedHost.fromJson ignora silenciosamente mac_address y broadcast_ip heredados',
        () {
      final legacyJson = <String, dynamic>{
        'id': 'legacy_host_01',
        'custom_name': 'PC Antiguo',
        'endpoint': '100.75.10.20:8443',
        'device_id': 'legacy_host_01',
        'mac_address': 'AA:BB:CC:DD:EE:FF',
        'broadcast_ip': '192.168.1.255',
        'lan_ip': '192.168.1.100',
        'cert_fingerprint': 'a' * 64,
        'last_connected_at': 1700000000,
      };

      final host = SavedHost.fromJson(legacyJson);
      expect(host.id, equals('legacy_host_01'));
      expect(host.customName, equals('PC Antiguo'));
      expect(host.endpoint, equals('100.75.10.20:8443'));
      expect(host.lanIp, equals('192.168.1.100'));
      expect(host.certFingerprint, equals('a' * 64));

      // Al volver a serializar no incluye claves WoL
      final serialized = host.toJson();
      expect(serialized.containsKey('mac_address'), isFalse);
      expect(serialized.containsKey('broadcast_ip'), isFalse);
    });

    test('Guarda y recupera lanIp y certFingerprint en SavedHost', () async {
      final storage = MemorySecureStorageAdapter();
      final service = SavedHostsService(storage: storage);

      await service.addOrUpdateHost(
        endpoint: '100.75.10.20:8443',
        deviceId: 'host_dev_123',
        customName: 'PC Gaming',
        lanIp: '192.168.1.100',
        certFingerprint: 'a' * 64,
      );

      final active = await service.getActiveHost();
      expect(active, isNotNull);
      expect(active!.lanIp, equals('192.168.1.100'));
      expect(active.certFingerprint, equals('a' * 64));
    });
  });
}
