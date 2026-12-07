/// Servicio de gestión y persistencia multi-PC (Multi-Host Manager).
/// Permite almacenar múltiples ordenadores vinculados, asignarles nombres personalizados,
/// almacenar su IP de Tailscale, IP LAN opcional y huella TLS (Certificate Pinning SHA-256),
/// monitorizar su estado (/health) y alternar entre ellos.
library;

import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../crypto/key_manager.dart';
import '../transport/certificate_pinning.dart';
import 'pairing_client.dart';

/// Modelo de datos que representa un ordenador (Host) guardado en el teléfono.
class SavedHost {
  final String id;
  final String customName;
  final String endpoint;
  final String deviceId;
  final String? lanIp;
  final String? certFingerprint;
  final int lastConnectedAt;

  const SavedHost({
    required this.id,
    required this.customName,
    required this.endpoint,
    required this.deviceId,
    this.lanIp,
    this.certFingerprint,
    required this.lastConnectedAt,
  });

  SavedHost copyWith({
    String? id,
    String? customName,
    String? endpoint,
    String? deviceId,
    String? lanIp,
    String? certFingerprint,
    int? lastConnectedAt,
  }) {
    return SavedHost(
      id: id ?? this.id,
      customName: customName ?? this.customName,
      endpoint: endpoint ?? this.endpoint,
      deviceId: deviceId ?? this.deviceId,
      lanIp: lanIp ?? this.lanIp,
      certFingerprint: certFingerprint ?? this.certFingerprint,
      lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'custom_name': customName,
        'endpoint': endpoint,
        'device_id': deviceId,
        'lan_ip': lanIp,
        'cert_fingerprint': certFingerprint,
        'last_connected_at': lastConnectedAt,
      };

  /// Deserialización retrocompatible: ignora silenciosamente campos heredados
  /// como 'mac_address' o 'broadcast_ip' si el usuario ya tenía ordenadores guardados.
  factory SavedHost.fromJson(Map<String, dynamic> json) => SavedHost(
        id: json['id'] as String? ??
            json['device_id'] as String? ??
            json['endpoint'] as String? ??
            'host_${DateTime.now().millisecondsSinceEpoch}',
        customName: json['custom_name'] as String? ?? 'Mi Ordenador',
        endpoint: json['endpoint'] as String? ?? '',
        deviceId: json['device_id'] as String? ?? '',
        lanIp: json['lan_ip'] as String?,
        certFingerprint: json['cert_fingerprint'] as String?,
        lastConnectedAt: json['last_connected_at'] as int? ?? 0,
      );
}

class SavedHostsService {
  static const String keyHostsList = 'rc_saved_hosts_list_v1';
  static const String keyActiveHostId = 'rc_active_host_id_v1';

  final SecureStorageAdapter _storage;
  final http.Client? _customHttpClient;

  SavedHostsService({
    required SecureStorageAdapter storage,
    http.Client? httpClient,
  })  : _storage = storage,
        _customHttpClient = httpClient;

  /// Inicializa y migra de forma transparente los datos del host individual anterior si existen.
  Future<void> ensureInitialized() async {
    final raw = await _storage.read(keyHostsList);
    if (raw != null && raw.trim().isNotEmpty) {
      return;
    }

    final legacyEndpoint = await _storage.read(PairingClient.keyPairedEndpoint);
    if (legacyEndpoint != null && legacyEndpoint.trim().isNotEmpty) {
      final legacyDeviceId =
          await _storage.read(PairingClient.keyPairedHostDeviceId) ??
              'migrated-host';
      final legacyLanIp = await _storage.read(PairingClient.keyPairedLanIp);
      final legacyCertFp =
          await _storage.read(PairingClient.keyPairedCertFingerprint);

      final migratedHost = SavedHost(
        id: legacyDeviceId.isNotEmpty ? legacyDeviceId : legacyEndpoint,
        customName: 'Mi Ordenador Principal',
        endpoint: legacyEndpoint.trim(),
        deviceId: legacyDeviceId,
        lanIp: legacyLanIp,
        certFingerprint: legacyCertFp,
        lastConnectedAt: DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000,
      );

      await saveHosts([migratedHost]);
      await setActiveHostId(migratedHost.id);
    }
  }

  /// Recupera la lista completa de ordenadores registrados.
  Future<List<SavedHost>> getHosts() async {
    await ensureInitialized();
    final raw = await _storage.read(keyHostsList);
    if (raw == null || raw.trim().isEmpty) {
      return [];
    }

    try {
      final list = json.decode(raw) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map((item) => SavedHost.fromJson(item))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Guarda la lista completa de ordenadores.
  Future<void> saveHosts(List<SavedHost> hosts) async {
    final encoded = json.encode(hosts.map((h) => h.toJson()).toList());
    await _storage.write(keyHostsList, encoded);
  }

  /// Obtiene el identificador del ordenador actualmente activo.
  Future<String?> getActiveHostId() async {
    return _storage.read(keyActiveHostId);
  }

  /// Fija el ordenador activo y sincroniza las claves del PairingClient tradicional.
  Future<void> setActiveHostId(String hostId) async {
    await _storage.write(keyActiveHostId, hostId);

    final hosts = await getHosts();
    final found = hosts.where((h) => h.id == hostId).firstOrNull;
    if (found != null) {
      await _storage.write(PairingClient.keyPairedEndpoint, found.endpoint);
      await _storage.write(PairingClient.keyPairedHostDeviceId, found.deviceId);
      if (found.lanIp != null) {
        await _storage.write(PairingClient.keyPairedLanIp, found.lanIp!);
      }
      if (found.certFingerprint != null) {
        await _storage.write(
            PairingClient.keyPairedCertFingerprint, found.certFingerprint!);
      }
    }
  }

  /// Devuelve el Host actualmente seleccionado/activo.
  Future<SavedHost?> getActiveHost() async {
    final hosts = await getHosts();
    if (hosts.isEmpty) return null;

    final activeId = await getActiveHostId();
    if (activeId != null) {
      final match = hosts.where((h) => h.id == activeId).firstOrNull;
      if (match != null) return match;
    }

    return hosts.first;
  }

  /// Añade un nuevo ordenador o actualiza uno existente (por ID o endpoint).
  Future<SavedHost> addOrUpdateHost({
    required String endpoint,
    required String deviceId,
    String? customName,
    String? lanIp,
    String? certFingerprint,
  }) async {
    final hosts = await getHosts();
    final now = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final hostId = deviceId.isNotEmpty ? deviceId : endpoint;

    final existingIndex =
        hosts.indexWhere((h) => h.id == hostId || h.endpoint == endpoint);

    SavedHost targetHost;
    if (existingIndex >= 0) {
      final prev = hosts[existingIndex];
      targetHost = prev.copyWith(
        endpoint: endpoint,
        deviceId: deviceId,
        customName: customName ?? prev.customName,
        lanIp: lanIp ?? prev.lanIp,
        certFingerprint: certFingerprint ?? prev.certFingerprint,
        lastConnectedAt: now,
      );
      hosts[existingIndex] = targetHost;
    } else {
      final defaultName = customName ?? 'PC ${hosts.length + 1}';
      targetHost = SavedHost(
        id: hostId,
        customName: defaultName,
        endpoint: endpoint,
        deviceId: deviceId,
        lanIp: lanIp,
        certFingerprint: certFingerprint,
        lastConnectedAt: now,
      );
      hosts.add(targetHost);
    }

    await saveHosts(hosts);
    await setActiveHostId(targetHost.id);
    return targetHost;
  }

  /// Renombra un ordenador guardado.
  Future<void> renameHost(String hostId, String newName) async {
    final hosts = await getHosts();
    final index = hosts.indexWhere((h) => h.id == hostId);
    if (index >= 0) {
      hosts[index] = hosts[index].copyWith(customName: newName.trim());
      await saveHosts(hosts);
    }
  }

  /// Elimina un ordenador de la lista.
  Future<void> removeHost(String hostId) async {
    final hosts = await getHosts();
    hosts.removeWhere((h) => h.id == hostId);
    await saveHosts(hosts);

    final activeId = await getActiveHostId();
    if (activeId == hostId) {
      if (hosts.isNotEmpty) {
        await setActiveHostId(hosts.first.id);
      } else {
        await _storage.delete(keyActiveHostId);
        await _storage.delete(PairingClient.keyPairedEndpoint);
        await _storage.delete(PairingClient.keyPairedHostDeviceId);
        await _storage.delete(PairingClient.keyPairedLanIp);
        await _storage.delete(PairingClient.keyPairedCertFingerprint);
      }
    }
  }

  /// Comprueba en tiempo récord (timeout 1.5s) si un PC está encendido y accesible vía HTTPS con pinning.
  Future<bool> pingHost(
    String endpoint, {
    String? certFingerprint,
  }) async {
    if (endpoint.trim().isEmpty) return false;
    final clean = endpoint
        .trim()
        .replaceAll(RegExp(r'^(https?|wss?)://'), '')
        .replaceAll(RegExp(r'/+$'), '');
    final url = Uri.parse('https://$clean/health');

    if (_customHttpClient != null) {
      try {
        final res = await _customHttpClient!
            .get(url)
            .timeout(const Duration(milliseconds: 1500));
        return res.statusCode == 200;
      } catch (_) {
        return false;
      }
    }

    if (!CertificatePinningVerifier.hasValidFingerprint(certFingerprint)) {
      return false;
    }

    final pinnedClient = IOClient(
      CertificatePinningVerifier.createPinnedHttpClient(
        pinnedFingerprint: certFingerprint,
        connectionTimeout: const Duration(milliseconds: 1500),
      ),
    );
    try {
      final res = await pinnedClient
          .get(url)
          .timeout(const Duration(milliseconds: 1800));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      pinnedClient.close();
    }
  }
}
