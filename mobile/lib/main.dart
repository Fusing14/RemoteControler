import 'ui/utils/spotify_route_observer.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'crypto/key_manager.dart';
import 'services/flutter_updater_adapter.dart';
import 'services/secure_storage_adapter.dart';
import 'services/pairing_client.dart';
import 'services/saved_hosts_service.dart';
import 'services/updater_service.dart';
import 'ui/screens/scanner_screen.dart';
import 'ui/screens/deck_screen.dart';
import 'ui/widgets/app_background.dart';
import 'ui/widgets/pc_notification_overlay.dart';
import 'ui/widgets/standby_wrapper.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Desbloquear las 4 orientaciones (Vertical y Horizontal) a nivel global
  await SystemChrome.setPreferredOrientations(const [
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);

  // 1. Inicialización de la identidad criptográfica respaldada por Hardware Keystore / Keychain
  final storage = FlutterSecureStorageAdapter();
  // Limpieza silenciosa en segundo plano de APKs obsoletos/parciales en cacheDir
  unawaited(
    UpdaterService(platformAdapter: const FlutterUpdaterPlatformAdapter())
        .cleanupStaleApkCache(),
  );
  await WallpaperController.initialize(storage);
  await StandbyController.initialize(storage);
  await PcNotificationHub.initialize(storage);
  final keyManager = KeyManager(storage: storage);
  await keyManager.ensureInitialized();

  // 2. Comprobar si ya existen ordenadores previamente vinculados
  final savedHostsService = SavedHostsService(storage: storage);
  await savedHostsService.ensureInitialized();
  final activeHost = await savedHostsService.getActiveHost();

  final pairingClient = PairingClient(
    keyManager: keyManager,
    storage: storage,
  );

  final pairedEndpoint =
      activeHost?.endpoint ?? await pairingClient.getPairedEndpoint();

  runApp(SecureDeckApp(
    keyManager: keyManager,
    pairingClient: pairingClient,
    initialEndpoint: pairedEndpoint,
  ));
}

/// Aplicación principal configurada con estética Stream Deck Dark Mode de alto contraste.
class SecureDeckApp extends StatelessWidget {
  final KeyManager keyManager;
  final PairingClient pairingClient;
  final String? initialEndpoint;

  const SecureDeckApp({
    super.key,
    required this.keyManager,
    required this.pairingClient,
    this.initialEndpoint,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorObservers: [spotifyRouteObserver],
      title: 'SecureDeck',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF090A0F),
        primaryColor: const Color(0xFF5146BA),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF5146BA),
          onPrimary: Colors.white,
          secondary: Color(0xFFBBB5FF),
          error: Color(0xFFEF4444),
          onSurface: Color(0xFFF8FAFC),
          onSurfaceVariant: Color(0xFF94A3B8),
          outline: Color(0xFF232A3D),
          surface: Color(0xFF11141C),
          background: Color(0xFF090A0F),
        ),
        focusColor: const Color(0xFFBBB5FF),
        materialTapTargetSize: MaterialTapTargetSize.padded,
        filledButtonTheme: FilledButtonThemeData(
            style: FilledButton.styleFrom(
          minimumSize: const Size(48, 48),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        )),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF11141C),
          elevation: 0,
        ),
      ),
      builder: (context, child) => StandbyWrapper(
        child: child ?? const SizedBox.shrink(),
      ),
      home: initialEndpoint != null
          ? DeckScreen(
              hostEndpoint: initialEndpoint!,
              pairingClient: pairingClient,
              keyManager: keyManager,
            )
          : ScannerScreen(
              pairingClient: pairingClient,
              keyManager: keyManager,
            ),
    );
  }
}
