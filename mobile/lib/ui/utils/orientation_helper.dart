/// Utilidad para gestión dinámica de orientación (Automático, Vertical, Horizontal).
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

enum OrientationMode {
  auto,
  landscape,
  portrait,
}

class OrientationHelper {
  static final ValueNotifier<OrientationMode> modeNotifier =
      ValueNotifier<OrientationMode>(OrientationMode.auto);

  static OrientationMode get currentMode => modeNotifier.value;

  static Future<void> applyMode(OrientationMode mode) async {
    modeNotifier.value = mode;
    switch (mode) {
      case OrientationMode.auto:
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        break;
      case OrientationMode.portrait:
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
        break;
      case OrientationMode.landscape:
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        break;
    }
  }

  static Future<OrientationMode> cycleMode() async {
    final next = switch (modeNotifier.value) {
      OrientationMode.auto => OrientationMode.landscape,
      OrientationMode.landscape => OrientationMode.portrait,
      OrientationMode.portrait => OrientationMode.auto,
    };
    await applyMode(next);
    return next;
  }

  static String labelFor(OrientationMode mode) {
    return switch (mode) {
      OrientationMode.auto => 'Automático',
      OrientationMode.landscape => 'Horizontal',
      OrientationMode.portrait => 'Vertical',
    };
  }

  static IconData iconFor(OrientationMode mode) {
    return switch (mode) {
      OrientationMode.auto => Icons.screen_rotation_rounded,
      OrientationMode.landscape => Icons.stay_current_landscape_rounded,
      OrientationMode.portrait => Icons.stay_current_portrait_rounded,
    };
  }
}
