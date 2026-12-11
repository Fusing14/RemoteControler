# SecureDeck — Infraestructura de Validación Continua (PR-14 / QA-001)

Este documento describe el diseño, alcance, guardia de inventario, interoperabilidad, trazabilidad de artefactos y procedimiento operativo de `.github/workflows/ci_validation.yml`.

## 1. Propósito y separación respecto a `build_apk.yml`

- **`.github/workflows/ci_validation.yml`** (`SecureDeck — CI Validation`): valida Pull Requests hacia `main` y ejecuciones manuales (`workflow_dispatch`) en runners hospedados efímeros, con permisos mínimos (`contents: read`), sin secretos de firma y sin publicar releases.
- **`.github/workflows/build_apk.yml`** (`Build Android Release APK`): permanece intacto y exclusivo para compilaciones firmadas de producción y publicación de Releases.

## 2. Arquitectura de jobs y fijado de acciones

Ambos jobs se ejecutan en paralelo con cancelación automática de ejecuciones obsoletas por PR o referencia (`concurrency.cancel-in-progress: true`):

| Job | Runner | Timeout | Cobertura principal |
| :--- | :--- | :--- | :--- |
| `host-windows` | `windows-latest` | 15 min | AST Python (`host/` y `tests/`), `node --check host/ui/web/app.js`, auditoría AST de `shell=True`, guardia de inventario de fuente única de verdad y ejecución `pytest` de los módulos seguros clasificados. |
| `mobile-android` | `ubuntu-latest` | 25 min | `flutter pub get`, `flutter analyze --no-fatal-infos`, `flutter test --reporter expanded` (con reporte JSON diagnóstico ante fallos), contrato criptográfico cruzado Python ↔ Dart (RFC 8785 + Ed25519 + `SignedEnvelope`), `flutter build apk --debug` y publicación del artefacto de prueba (retención 7 días). |

### Acciones externas fijadas por SHA completo verificado
Todas las acciones utilizadas en `ci_validation.yml` están fijadas a su SHA de commit de 40 caracteres verificado contra los tags oficiales de GitHub:
- `actions/checkout@11d5960a326750d5838078e36cf38b85af677262` (`v4.4.0`)
- `actions/setup-python@a26af69be951a213d495a4c3e4e4022e16d87065` (`v5.6.0`)
- `actions/setup-node@49933ea5288caeca8642d1e84afbd3f7d6820020` (`v4.4.0`)
- `actions/setup-java@cf277c60eb25467037889841efdb72551f06f6c3` (`v4.9.1`)
- `subosito/flutter-action@1a449444c387b1966244ae4d4f8c696479add0b2` (`v2.23.0`)
- `actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02` (`v4.6.2`)

## 3. Guardia de inventario de tests del Host (`tests/`)

El paso `Verify Host test inventory and generate execution list` define una **única fuente de verdad** (`INVENTORY`) en `.github/workflows/ci_validation.yml` y genera el manifiesto `${RUNNER_TEMP}/host_safe_tests.txt` que consume directamente el paso `pytest`.

El job falla con error explicativo si detecta:
1. Un módulo nuevo (`test_*.py` / `*_test.py`) bajo `tests/` que no haya sido clasificado explícitamente.
2. Un módulo incluido que ya no existe en disco.
3. Un módulo excluido que ya no existe en disco.
4. Duplicados dentro o entre categorías.

### Clasificación vigente (27 módulos)
- **Seguros e incluidos — Categoría A (3):** `test_canonical.py`, `test_protocol.py`, `test_panel_controls.py`.
- **Dependientes de Windows, aislados con `tmp_path`/mocks e incluidos — Categoría B (21):** `test_audit.py`, `test_host_entrypoints.py`, `test_removed_unlock.py`, `test_nonce_admission.py`, `test_storage.py`, `test_dispatcher.py`, `test_handlers.py`, `test_server.py`, `test_security_hardening.py`, `test_zero_trust_audit.py`, `test_tls_startup.py`, `test_port_recovery.py`, `test_web_panel.py`, `test_updater.py`, `test_quick_settings.py`, `test_discord_rpc.py`, `test_spotify_controller.py`, `test_spotify_queue_track.py`, `test_windows_notifications.py`, `test_realtime_performance.py`, `test_ux_and_new_screens.py`.
- **Excluidos por efectos sobre sistema o hardware — Categoría C (2):**
  - `tests/test_major_update.py`: acceso directo real en Escritorio, autoarranque real en Registro y enumeración real de procesos interactivos.
  - `tests/test_new_features.py`: captura real de pantalla (`mss`), webcam real (OpenCV), ventanas GUI reales (`primary`) y terminación real de subprocesos (`APP_CLOSE`).
- **Excluidos por condiciones especiales:** ninguno actualmente (`excluded_special_conditions: {}`).
- **Excluidos con cobertura parcial en otro job (1):**
  - `tests/test_cross_platform.py`: exige simultáneamente Windows DPAPI y Flutter/Dart SDK (ver sección 4).

### Cómo incorporar futuros tests (incluida la Ola 2B)
1. Nunca se ejecutan automáticamente módulos sin revisar ni se omiten en silencio: al añadir un nuevo `tests/test_*.py`, el paso de inventario fallará informando del archivo sin clasificar.
2. Revisa que el nuevo test no escriba fuera de `tmp_path`, no toque Registro/Escritorio/autoarranque, no abra cámara/pantalla/audio reales ni realice peticiones a servicios externos reales.
3. Añádelo a la categoría correspondiente en `INVENTORY` dentro de `.github/workflows/ci_validation.yml` (`included_safe_isolated`, `included_windows_isolated`, `excluded_hardware_or_system`, `excluded_special_conditions` o `excluded_partial_other_job`) y actualiza esta tabla.
4. Ejecuta localmente la guardia de inventario y `pytest` sobre el nuevo módulo antes de abrir PR.

## 4. Contrato cruzado Python ↔ Dart: alcance real y diferencias con `test_cross_platform.py`

El paso `Verify Python-Dart cryptographic contract` en `mobile-android` reutiliza el Flutter/Dart SDK ya instalado tras `flutter pub get` e invoca **las implementaciones reales de producción**:
- **Dart (producción):** `mobile/lib/crypto/canonical.dart` (`canonicalizeJson`), `mobile/lib/crypto/key_manager.dart` (`KeyManager`, `MemorySecureStorageAdapter`) y `mobile/lib/protocol/envelope_builder.dart` (`EnvelopeBuilder`). Ninguno de estos módulos importa `package:flutter`.
- **Python (producción, compatible con Linux):** `host/core/crypto/canonical.py` (`canonicalize`), `host/core/crypto/signer.py` (`compute_device_id`), `host/core/crypto/verifier.py` (`load_public_key_from_raw_bytes`, `verify_canonical_signature`), `host/core/crypto/exceptions.py` (`InvalidSignatureError`), `host/engine/contracts/commands.py` (`CommandCatalog`) y `host/engine/contracts/envelope.py` (`SignedEnvelope`).

| Garantía | `mobile-android` (contrato cruzado) | `tests/test_cross_platform.py` |
| :--- | :--- | :--- |
| Canonicalización RFC 8785 (JCS) byte a byte Dart ↔ Python (incl. Unicode) | **Cubierta** | Implícita vía firma |
| Identidad Ed25519 y `device_id` SHA-256 Dart ↔ Python | **Cubierta** | **Cubierta** |
| Deserialización Pydantic V2 de `SignedEnvelope` + `validate_inner_payload()` | **Cubierta** | **Cubierta** |
| Verificación de firma Ed25519 + rechazo explícito ante payload manipulado | **Cubierta** | Firma válida (sin caso de manipulación) |
| Persistencia de clave en `TrustedDeviceStore` (Windows DPAPI) | **No cubierta** (cubierta aparte en `host-windows` vía `test_storage.py`) | **Cubierta** |
| Admisión `AntiReplayValidator` + ruteo en `CommandDispatcher.dispatch()` hasta handler mockeado | **No cubierta** (cubierta aparte en `host-windows` vía `test_dispatcher.py` y `test_nonce_admission.py`) | **Cubierta** |

**Limitación de `tests/test_cross_platform.py`:** importa `TrustedDeviceStore` → `host.core.storage.dpapi` (exclusivo de `win32`) y ejecuta `dart run` en `mobile/` (requiere `flutter pub get`), por lo que no sustituye 100 % al test original ni puede ejecutarse sin duplicar Flutter en `windows-latest` o desacoplar el almacén DPAPI en un PR posterior.

## 5. Auditoría AST de `shell=True`

El paso `Audit shell=True usage via AST` analiza el árbol sintáctico de todos los `.py` en `host/` y `tests/`, distinguiendo llamadas ejecutables (`ast.Call` con `shell` distinto de literal `False`) de menciones documentales en comentarios, docstrings o cadenas. Cualquier uso ejecutable hace fallar `host-windows`.

## 6. Artefacto Android Debug y trazabilidad

El job `mobile-android` compila `mobile/build/app/outputs/flutter-apk/app-debug.apk` usando únicamente la firma debug de Android (sin secretos ni keystore de producción) y publica `SecureDeck-DEBUG-TEST-APK-run-<run_number>` (retención **7 días**, `if-no-files-found: error`) con:
- `app-debug.apk`
- `app-debug.apk.sha256`
- `DEBUG_BUILD_INFO.txt`

### Trazabilidad exacta del commit compilado
En eventos `pull_request`, GitHub crea un **commit temporal de merge** (`refs/pull/<N>/merge`) que combina la rama del PR con el estado vigente de `main`. Por ello:
- **`PR Head SHA`** identifica el último commit de la rama del PR, pero **por sí solo no acredita el árbol exacto compilado** si `main` avanzó o existió merge implícito.
- **`Compiled Checkout SHA`** (`github.sha`) identifica el commit exacto efectivamente compilado por el runner.
- **`PR Base SHA`**, **`Git Ref`** y **`Workflow Run (#N / id)`** completan la trazabilidad en `DEBUG_BUILD_INFO.txt` y `$GITHUB_STEP_SUMMARY`.

### Advertencia sobre firma debug e instalación física
- `app-debug.apk` está firmado con la clave debug de Android, **incompatible** con una instalación release existente (`CN=SecureDeck`). Android rechazará la actualización sobre la app de producción.
- **No desinstales tu instalación principal de SecureDeck** sin valorar previamente la pérdida de datos locales, configuración y emparejamientos guardados. Utiliza preferentemente un dispositivo de pruebas, perfil de trabajo/usuario secundario o emulador dedicado para la aceptación física.

## 7. Validación local de YAML y GitHub Actions

Si el entorno local no dispone de `actionlint` ni de `PyYAML`/`yamllint`, la comprobación semántica completa queda `PENDING` hasta ejecutarse en un entorno que cuente con dichas herramientas o en el primer run de GitHub Actions. Procedimiento recomendado cuando estén disponibles:
```bash
actionlint .github/workflows/ci_validation.yml
python -c "import yaml; yaml.safe_load(open('.github/workflows/ci_validation.yml', encoding='utf-8'))"
```

## 8. Procedimiento operativo para el Product Owner

1. **Orden recomendado de integración:** integrar primero `test/sec-001-command-schema-coverage` (PR-14.1A) o abrirlo antes/junto con `ci/pr-14-validation` (PR-14 + PR-14.1B) para que `host-windows` parta de una suite limpia (0 fallos conocidos).
2. **Publicar ramas cuando se autorice:**
   ```powershell
   git -C "C:\Users\marco\Desktop\RemoteControler-test-sec001" push -u origin test/sec-001-command-schema-coverage
   git -C "C:\Users\marco\Desktop\RemoteControler-ci-pr14" push -u origin ci/pr-14-validation
   ```
3. **Abrir Pull Request** hacia `main` para disparar `pull_request` sin merge prematuro (recuerda que `workflow_dispatch` solo aparece en GitHub cuando el workflow ya existe en `main`).
4. **Verificar resultados** de `host-windows` y `mobile-android` y, tras integrar PR-14 en `main`, utilizarlo para validar las ramas de la Ola 2B.
5. **Verificar el APK debug antes de pruebas físicas:** comprobar `Compiled Checkout SHA` + `PR Head SHA` + `Workflow Run` en `DEBUG_BUILD_INFO.txt` y validar integridad con `Get-FileHash .\app-debug.apk -Algorithm SHA256` frente a `app-debug.apk.sha256`.
6. **Recomendación futura (no aplicada):** una vez acreditados ambos jobs en verde, configurar `Host Windows Validation` y `Android / Flutter & Cross-Language Contract Validation` como *Required status checks* en la protección de `main`.

## 9. Limitaciones de reproducibilidad y hallazgos fuera de alcance

- **Flutter `'3.19.x'`:** rango minor coherente con `build_apk.yml` (no fijado a parche exacto).
- **Dependencias Python con rangos:** `requirements.txt` define rangos flexibles sin lockfile y omite `httpx` (requerido por `starlette.testclient.TestClient`; `ci_validation.yml` instala `httpx>=0.23.0,<1.0.0`). Además, `starlette 1.8.0` emite `StarletteDeprecationWarning` recomendando `httpx2`.
- **Ausencia de `mobile/pubspec.lock`:** `.gitignore` raíz ignora `*.lock`. No se modifica en PR-14.1.
- **Ausencia de `mobile/analysis_options.yaml`:** `mobile/pubspec.yaml` declara `flutter_lints: ^3.0.0` sin archivo `analysis_options.yaml`. No se modifica en PR-14.1.
