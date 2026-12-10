# SecureDeck — Infraestructura de Validación Continua (PR-14 / QA-001)

Este documento describe el diseño, alcance, inventario de pruebas y procedimiento operativo de `.github/workflows/ci_validation.yml`.

## 1. Propósito y separación respecto a `build_apk.yml`

- **`.github/workflows/ci_validation.yml`** (`SecureDeck — CI Validation`): valida Pull Requests hacia `main` y ejecuciones manuales (`workflow_dispatch`) en runners hospedados efímeros, con permisos mínimos (`contents: read`), sin secretos de firma y sin publicar releases.
- **`.github/workflows/build_apk.yml`** (`Build Android Release APK`): permanece intacto y exclusivo para compilaciones firmadas de producción y publicación de Releases.

## 2. Arquitectura de jobs

Ambos jobs se ejecutan en paralelo con cancelación automática de ejecuciones obsoletas por PR o referencia (`concurrency.cancel-in-progress: true`):

| Job | Runner | Timeout | Cobertura principal |
| :--- | :--- | :--- | :--- |
| `host-windows` | `windows-latest` | 15 min | AST Python (`host/` y `tests/`), `node --check host/ui/web/app.js`, auditoría AST de `shell=True`, suite `pytest` explícita (23 módulos seguros: categorías A y B). |
| `mobile-android` | `ubuntu-latest` | 25 min | `flutter pub get`, `flutter analyze --no-fatal-infos`, `flutter test`, contrato cruzado Python ↔ Dart (RFC 8785 + Ed25519 + `SignedEnvelope`), `flutter build apk --debug` y publicación del artefacto de prueba (retención 7 días). |

## 3. Inventario y clasificación de tests del Host (`tests/`)

### Categoría A — Seguros y aislados (incluidos en `host-windows`)
- `tests/test_canonical.py`: canonicalización RFC 8785 (JCS).
- `tests/test_protocol.py`: contrato `SignedEnvelope`, Ed25519, Anti-Replay y validación Pydantic.
- `tests/test_panel_controls.py`: inventario de conservación de los 39 controles del panel web local (PR-07).

### Categoría B — Dependientes de Windows y aislados con `tmp_path`/mocks (incluidos en `host-windows`)
- `tests/test_audit.py`: cadena HMAC-SHA256 del audit log y DPAPI en `tmp_path`.
- `tests/test_host_entrypoints.py`: enrutamiento de CLI y retirada de Tkinter (CLEAN-001).
- `tests/test_removed_unlock.py`: regresiones SEC-001 (retirada de `UNLOCK_PC`, `set-pin`, `unlock_pin`).
- `tests/test_nonce_admission.py`: regresiones SEC-002 (admisión atómica concurrente de nonces).
- `tests/test_storage.py`: cifrado Windows DPAPI, `TrustedDeviceStore` y `PairingManager` en `tmp_path`.
- `tests/test_dispatcher.py`: flujo completo de `CommandDispatcher` con handlers Win32 mockeados.
- `tests/test_handlers.py`: handlers Media, Power, Apps y Mouse con APIs Win32 mockeadas.
- `tests/test_server.py`: binding de red, rate limiter, FastAPI `TestClient` HTTP/WebSocket.
- `tests/test_security_hardening.py`: mitigación DoS (>64 KB), anti-bypass de rate limit, fuerza bruta en `/pair` y protección `APP_CLOSE` (`audio_stream` desactiva la salida de audio bajo `PYTEST_CURRENT_TEST`).
- `tests/test_zero_trust_audit.py`: mitigaciones CWE Zero-Trust, TLS pinning, Zip Slip, redacción de logs y auditoría concurrente.
- `tests/test_tls_startup.py`: auto-recuperación TLS/DPAPI en `tmp_path` y clasificación de errores de arranque.
- `tests/test_port_recovery.py`: recuperación de puerto en 4 capas y hooks pre-apagado mockeados.
- `tests/test_web_panel.py`: autenticación efímera, anti-DNS-Rebinding, anti-CSRF, CSP, QR y recarga OAuth en caliente en `isolated_panel_env`.
- `tests/test_updater.py`: modos `git`/`archive`/`exe` con verificación SHA-256 y subprocesos/red mockeados.
- `tests/test_quick_settings.py`: contratos, Night Light CloudStore y brillo/radios mockeados.
- `tests/test_discord_rpc.py`: framing IPC, DPAPI en `tmp_path`, pipes y hotkeys Win32 mockeados.
- `tests/test_spotify_controller.py`: contratos, DPAPI en `tmp_path`, API/LRCLIB mockeados y callback OAuth2 en loopback efímero.
- `tests/test_windows_notifications.py`: SQLite sintético `wpndatabase.db` en `tmp_path`, anti-XXE y push WS en `TestClient`.
- `tests/test_realtime_performance.py`: ruta rápida Touchpad mockeada, `mss.MSS` mockeado, cola acotada sin hilo hardware y purga O(1) de nonces.
- `tests/test_ux_and_new_screens.py`: UWP mockeado, `OPEN_URL`, `pycaw`/`comtypes` mockeados, `input_remote` mockeado y `SYSTEM_STATS` solo lectura.

### Categoría C — Excluidos (hardware o estado real del sistema)
- `tests/test_major_update.py`: crea un acceso directo real en el Escritorio (`create_desktop_shortcut()`), modifica el autoarranque real de Windows (`enable_autostart()` / `disable_autostart()`) y enumera procesos reales esperando sesión interactiva.
- `tests/test_new_features.py`: ejecuta captura real de pantalla vía `mss`, captura real de cámara vía OpenCV (`camera_index=0`), enumera ventanas GUI reales exigiendo categoría `primary`, escanea juegos instalados en el sistema y lanza/mata subprocesos reales mediante `APP_CLOSE`.

### Categoría D — Excluidos de `host-windows` (dependencia dual sin entorno conjunto)
- `tests/test_cross_platform.py`: requiere simultáneamente Windows DPAPI (`TrustedDeviceStore` importa `host.core.storage.dpapi`, que lanza `RuntimeError` fuera de `win32`) y Dart SDK + `flutter pub get` en `mobile/`. En `windows-latest` sin Flutter hace `pytest.skip` y en `ubuntu-latest` falla al importar `dpapi`.
  - **Cobertura adoptada**: el contrato criptográfico cruzado Python ↔ Dart (RFC 8785 JCS, generación de par Ed25519 y `SignedEnvelope` en Dart con `KeyManager`/`EnvelopeBuilder`, validación estricta Pydantic + Ed25519 y detección de manipulación en Python) se ejecuta en `mobile-android`, reutilizando el Flutter/Dart SDK ya instalado junto a un entorno virtual mínimo con `pydantic` y `cryptography`.
  - **Propuesta futura**: desacoplar `test_cross_platform.py` de `TrustedDeviceStore`/DPAPI (inyectando un almacén en memoria en el test) permitiría ejecutar ese propio archivo `pytest` directamente en `ubuntu-latest`.

## 4. Auditoría AST de `shell=True`

El paso `Audit shell=True usage via AST` analiza el árbol sintáctico de todos los archivos `.py` en `host/` y `tests/`, diferenciando llamadas ejecutables (`ast.Call` con argumento `shell` distinto de literal `False`) de menciones no ejecutables en comentarios, docstrings o literales de texto.
- En el commit base `9c822cb` existen **0** llamadas ejecutables `shell=True` y **16** menciones puramente documentales.
- Cualquier nueva llamada ejecutable `shell=True` hará fallar el job `host-windows`.

## 5. Artefacto Android Debug de prueba

El job `mobile-android` compila `mobile/build/app/outputs/flutter-apk/app-debug.apk` usando únicamente la firma debug de Android (sin secretos ni keystore de producción) y sube el artefacto `SecureDeck-DEBUG-TEST-APK-run-<run_number>` con retención de **7 días** (`if-no-files-found: error`), conteniendo:
- `app-debug.apk`
- `app-debug.apk.sha256`
- `DEBUG_BUILD_INFO.txt` (SHA de checkout, SHA del head del PR si aplica, ref, número de run, tamaño y SHA-256).

## 6. Condiciones de disparo y procedimiento operativo

### Disparador `workflow_dispatch`
GitHub solo muestra el botón **Run workflow** para un workflow una vez que su archivo `.github/workflows/ci_validation.yml` existe en la rama predeterminada (`main`). Antes de hacer merge a `main`, la validación inicial del propio PR-14 se realiza mediante el disparador `pull_request` abriendo un Pull Request desde `ci/pr-14-validation` hacia `main` (sujeto a que GitHub Actions esté habilitado en la configuración del repositorio y a las políticas de aprobación de workflows).

### Flujo recomendado para el Product Owner
1. **Revisar localmente** el worktree `../RemoteControler-ci-pr14` (`git log -1`, `git show --stat`, diff completo).
2. **Publicar solo la rama PR-14** cuando se autorice:
   ```powershell
   git -C "C:\Users\marco\Desktop\RemoteControler-ci-pr14" push -u origin ci/pr-14-validation
   ```
3. **Abrir un Pull Request** `ci/pr-14-validation` → `main` en GitHub para activar `pull_request` y validar el workflow sin fusionar prematuramente.
4. **Revisar resultados** de `host-windows` y `mobile-android` (nota: en `9c822cb`, `tests/test_zero_trust_audit.py:431` fallará de forma legítima por el conteo desactualizado de comandos tras SEC-001 hasta que se corrija en un PR independiente).
5. **Corregir si hiciera falta** el workflow en una nueva iteración autorizada antes del merge.
6. **Integrar PR-14 en `main`** mediante merge controlado una vez revisado. A partir de ese momento también quedará disponible `workflow_dispatch` y todos los PRs futuros hacia `main` (incluida la Ola 2B) se validarán automáticamente.
7. **Validar la Ola 2B**: abrir PR de las ramas de Codex hacia `main`, esperar ambos checks y descargar el artefacto `SecureDeck-DEBUG-TEST-APK-run-<N>`.
8. **Verificar el APK debug antes de la aceptación física**:
   - Comprobar en `DEBUG_BUILD_INFO.txt` que `PR Head SHA` coincide con el último commit de la rama probada.
   - Verificar la integridad del APK localmente en PowerShell:
     ```powershell
     Get-FileHash .\app-debug.apk -Algorithm SHA256
     ```
     y confirmar coincidencia exacta con `app-debug.apk.sha256`.
9. **Recomendación posterior (no aplicada automáticamente)**: una vez acreditada la estabilidad de ambos jobs (y corregido el test preexistente `test_zero_trust_audit.py:431`), configurar `Host Windows Validation` y `Android / Flutter & Cross-Language Contract Validation` como *Required status checks* en las reglas de protección de `main`.

## 7. Limitaciones conocidas y hallazgos fuera de alcance

- **Fallo preexistente en test**: `tests/test_zero_trust_audit.py:431` exige `len(COMMAND_PAYLOAD_SCHEMA_MAP) >= 31`, pero tras retirar `UNLOCK_PC` en SEC-001 existen 30 comandos. No se oculta en CI ni se modifica en PR-14.
- **Dependencia de test no declarada**: `requirements.txt` no incluye `httpx`, requerido por `starlette.testclient.TestClient`; el workflow lo instala explícitamente (`httpx>=0.23.0,<1.0.0`) sin alterar `requirements.txt`.
- **Reproducibilidad móvil**: `.gitignore` raíz ignora `*.lock` (por lo que `mobile/pubspec.lock` no está versionado) y `build_apk.yml` fija Flutter como `'3.19.x'` en canal `'stable'`. Tampoco existe `mobile/analysis_options.yaml` pese a declarar `flutter_lints: ^3.0.0` en `mobile/pubspec.yaml`; se recomienda añadirlo en un PR dedicado.
- **Fijado por SHA de acciones externas**: las acciones (`actions/checkout@v4`, `actions/setup-python@v5`, `actions/setup-node@v4`, `actions/setup-java@v4`, `subosito/flutter-action@v2`, `actions/upload-artifact@v4`) mantienen etiquetas de versión mayor coherentes con `build_apk.yml` porque sus SHAs completos no se verificaron criptográficamente en local (evitando inventar hashes). Se recomienda fijarlas por SHA completo verificado en una iteración posterior con acceso autorizado a los tags de GitHub.
