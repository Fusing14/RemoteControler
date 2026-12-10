# Informe de Auditoría Ofensiva/Defensiva Zero-Trust y Cambios de Ingeniería — SecureDeck / RemoteControler

---

## 1. FASE 1 (PRIORIDAD CRÍTICA #1): Blindaje de Ciberseguridad Zero-Trust (12 Vulnerabilidades Mitigadas)

| # | Vulnerabilidad / CWE | Vector Detectado | Mitigación Implementada (Host & Mobile) |
| :--- | :--- | :--- | :--- |
| **1** | **RCE por Inyección de Comandos del SO (`CWE-78`)** | Interpolación de rutas en scripts PowerShell (`create_desktop_shortcut`) y riesgo de rutas arbitrarias o UNC en lanzamiento de aplicaciones. | Eliminada toda interpolación en PowerShell (paso de rutas por variables de entorno `SD_SHORTCUT_PATH`, `SD_TARGET_PATH`, `SD_WORK_DIR`). Cero uso de `shell=True`. Validación de lista blanca y bloqueo de rutas UNC (`\\`), secuencias `..` y metacaracteres en `AppLaunchPayload` y `launch_system_app`. |
| **2** | **Secuestro de WebSockets / CSWSH y Bypass (`CWE-306`)** | Conexiones WebSocket/HTTP desde navegadores locales maliciosos o sesiones que permanecían abiertas tras revocar un dispositivo. | Middleware HTTP y filtro de handshake en `/ws/control` que rechaza cabeceras `Origin` de navegadores (`403 Forbidden` / `1008 Policy Violation`). Revalidación criptográfica Ed25519 en cada trama y **cierre inmediato en caliente (`1008 Policy Violation`)** mediante callback en `TrustedDeviceStore.revoke_device()`. |
| **3** | **Ataques de Repetición (`CWE-294`)** | Reenvío de tramas capturadas de `UNLOCK_PC` o `SYS_POWER`. | Ventana temporal estricta de `±30s`, caché acotada de nonces únicos (`max_cache_size = 10000`) y verificación `compute_session_hmac` / `verify_session_hmac` (HMAC-SHA256) en tiempo constante en `host/core/security/anti_replay.py`. |
| **4** | **Ataques de Timing en Comparación de Secretos (`CWE-208`)** | Comparaciones con `==` en tokens, IDs o huellas. | Sustituidas todas las comparaciones sensibles por `hmac.compare_digest` en Python (`pairing.py`, `device_store.py`, `unlock.py`, `tls_pinning.py`, `logger.py`) y `CertificatePinningVerifier.constantTimeEquals` en Dart (`certificate_pinning.dart`). |
| **5** | **Fuerza Bruta y Enumeración de Emparejamiento/PIN (`CWE-307`)** | Intentos automatizados contra `/pair` o `UNLOCK_PC`. | `RateLimiter` por IP y por `device_id` con **Exponential Backoff** (el tiempo de bloqueo se duplica en cada reincidencia: `5m -> 10m -> 20m -> 60m`) y **rotación automática del token QR** (`rotate_pairing_challenge`) ante fallos repetidos o caducidad. |
| **6** | **Man-in-the-Middle por Certificados sin Pinning (`CWE-295`)** | Aceptación ciega de certificados autofirmados en redes LAN/Wi-Fi. | Creado `host/core/security/tls_pinning.py` (generación de certificado X.509 autofirmado con clave privada cifrada en DPAPI y huella SHA-256 incluida en el QR y en `HOST_INFO`) y `mobile/lib/transport/certificate_pinning.dart` (`badCertificateCallback` solo devuelve `true` si el SHA-256 DER coincide en tiempo constante con `pinnedFingerprint`). |
| **7** | **Escalación de Privilegios Local y Rutas sin Entrecomillar (`CWE-426 / CWE-427`)** | Invocación de `powershell`, `schtasks`, `reg`, `ipconfig`, `taskkill`, `tscon` sin ruta absoluta o tareas programadas sin comillas. | Creado `host/core/security/path_security.py` (`resolve_system_binary` verificando `%SystemRoot%\System32`, `quote_executable_path`, `NoDefaultCurrentDirectoryInExePath=1` y `enforce_restrictive_acls` con `icacls.exe`). |
| **8** | **Exposición de Credenciales/PIN en Disco o Logs (`CWE-312 / CWE-532`)** | Riesgo de almacenar el PIN sin entropía de aplicación o filtrar secretos en logs. | PIN cifrado con **Windows DPAPI (`CryptProtectData`) + entropía de aplicación (`PIN_DPAPI_ENTROPY`)** y borrado seguro con sobrescritura de ceros. Filtro global `SensitiveDataRedactingFilter` y `redact_sensitive_dict` que enmascara cualquier PIN, password, token o clave privada como `***REDACTED***`. |
| **9** | **Denegación de Servicio por Memoria/Hilos (`CWE-400`)** | Payloads gigantes en HTTP o WebSocket y exceso de conexiones abiertas. | Límite estricto de `64 KB` tanto en tramas WebSocket (`MESSAGE_TOO_LARGE`) como en cuerpos HTTP (`413 Payload Too Large`), límite de clientes concurrentes (`MAX_CONCURRENT_WS_CLIENTS = 10`), timeout de inactividad y heartbeat `PING`/`PONG` cada 15s. |
| **10** | **Secuestro de Actualizaciones y Zip Slip (`CWE-22 / CWE-494`)** | Archivos ZIP con rutas `../../Windows/...` o descargas sin validar HTTPS. | Creado `host/core/updater.py` con `validate_https_github_url` (solo HTTPS hacia `github.com`) y `extract_zip_safely` (validación previa de cada entrada con `os.path.commonpath` antes de extraer un solo byte, más backup previo en `logs/backup_pre_update`). |
| **11** | **Inyección de Input Descontrolada (`CWE-20`)** | Posibilidad de inyectar teclas arbitrarias en endpoints multimedia o caracteres de control en el PIN. | Lista blanca cerrada `ALLOWED_MEDIA_VK_CODES` (`0xAD`..`0xB3`) en `send_virtual_key()` y sanitización estricta en `sanitize_unlock_credential()` y `UnlockPcPayload` (prohibidos caracteres de control `\x00`..`\x1f`, `\x7f`). |
| **12** | **Fuga de Información en Respuestas de Error (`CWE-209`)** | Exposición potencial de rutas locales o errores internos al cliente. | Middleware global de captura de excepciones en `server.py` y sanitización en `dispatcher.py` y `process_manager.py`, devolviendo únicamente códigos y mensajes estandarizados al cliente. |

---

## 2. FASE 2 (PRIORIDAD CRÍTICA #2): Solución Definitiva a Wake-on-LAN con PC Apagado (Cold Boot S5)

### Causa Raíz Identificada
1. **Tailscale inactivo con el PC apagado (S5):** Al emparejar por Tailscale (`100.x.y.z`), la app móvil desconocía la IP LAN física del PC (`192.168.x.y`), y los paquetes de broadcast `255.255.255.255` no atraviesan túneles WireGuard/Tailscale cuando el PC está apagado.
2. **Inicio Rápido de Windows 10/11 (`HiberbootEnabled = 1`):** El apagado híbrido (estado S4) apaga el controlador de red en muchas placas base e impide despertar por Magic Packet.
3. **Adaptadores virtuales:** La presencia de interfaces virtuales (`Tailscale`, `ZeroTier`, `WSL`, `Hyper-V`, `Docker`, `VMware`, `VirtualBox`) podía interferir en la detección de la MAC física.

### Solución Implementada
- **Detección Física Estricta (`host/core/network/wol.py`):** Filtra 22 tipos de adaptadores virtuales y prioriza adaptadores **Ethernet cableados con puerta de enlace activa** sobre Wi-Fi, obteniendo `mac`, `lan_ip`, `broadcast_ip` y `subnet`.
- **Autoconfiguración de Energía y NIC en Windows (`configure_windows_wol`):**
  - Desactiva Inicio Rápido en el Registro (`HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power\HiberbootEnabled = 0`).
  - Activa `Enable-NetAdapterPowerManagement -WakeOnMagicPacket` y las propiedades avanzadas del driver (`*WakeOnMagicPacket = 1`, `*PMARPOffload = 1`, `*WakeOnPattern = 1`).
- **Estrategia Multi-Ruta en Flutter (`mobile/lib/services/wol_service.dart`):**
  - El payload del código QR y el comando `HOST_INFO` ahora incluyen `lan_ip`, `broadcast_ip`, `mac_address` y `cert_fingerprint`, persistidos en `SavedHost` y `PairingClient`.
  - `WolService.wakeWithRetryAndPolling()` transmite ráfagas UDP por los puertos **7, 9 y 40000** simultáneamente hacia:
    1. `255.255.255.255` (Broadcast global LAN).
    2. El broadcast dirigido de la subred del PC (`192.168.x.255`) y de la interfaz Wi-Fi actual del móvil.
    3. Unicast directo a la IP LAN física del PC (`lan_ip`) y a la IP de Tailscale (`100.x.y.z`).
  - Reintenta automáticamente cada 2 segundos mientras hace polling a `/health` y reconecta el WebSocket en cuanto el PC responde.

---

## 3. FASE 3 (PRIORIDAD CRÍTICA #3): Desbloqueo de Sesión de Windows 11 (Pre-Login y Bloqueo Normal)

### Causa Raíz Identificada
En la versión anterior de `host/engine/handlers/unlock.py`, `execute_unlock_pc()` ejecutaba `tscon.exe <session_id> /dest:console` y, como `tscon.exe` devuelve código `0` en una sesión de consola local bloqueada (`Win+L`) sin quitar la pantalla de bloqueo `Winlogon`, la función hacía `if tscon_success: return` en la línea 315 **sin llegar jamás a levantar la cortina de bloqueo ni escribir el PIN**.

### Solución Implementada
1. **Arranque Pre-Login y Post-Login Elevado (`host/core/autostart.py`):**
   - Registra `SecureDeckHostAutoStart` (`/SC ONLOGON /RL HIGHEST`) y `SecureDeckHostBootStart` (`/SC ONSTART /RU "NT AUTHORITY\SYSTEM" /RL HIGHEST`) con rutas absolutas entrecomilladas.
2. **Desbloqueo en 1 Toque con PIN Cifrado en DPAPI + Entropía (`unlock.py` y `deck_screen.dart`):**
   - Añadido botón **"⚡ Desbloqueo Rápido en 1 Toque (PIN DPAPI)"** en la app móvil (`use_stored_pin: true`) además de la entrada manual de PIN/contraseña en tiempo real.
3. **Secuencia Infalible de 5 Pasos para Windows 11 (`_inject_win32_unlock_sequence`):**
   - **Paso 1 (Despertar Monitor):** `SendMessageW(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, -1)` + movimiento de ratón + pulsación `Shift`.
   - **Paso 2 (Acoplar al Escritorio Seguro):** `OpenInputDesktop` -> `OpenDesktopW("Winlogon")` -> `SetThreadDesktop`.
   - **Paso 3 (Levantar la Cortina de Bloqueo):** Envía `Escape` + `Space` + clic izquierdo y espera `650ms` para que la caja de texto de PIN de Windows 11 reciba el foco.
   - **Paso 4 (Inyección de Hardware Scan Codes):** Limpia el campo (`Ctrl+A` -> `Backspace`), inyecta cada dígito mediante `SendInput` con `KEYEVENTF_SCANCODE` con cadencia de `40ms` entre teclas, y pulsa `Enter`.
   - **Paso 5 (Verificación Post-Inyección):** Espera `1.5s`, comprueba `is_workstation_locked()` y devuelve `UNLOCK_SUCCESS` o `UNLOCK_FAILED` al teléfono.

---

## 4. FASE 4: Reparación del Actualizador del Servidor (Error Git 128) y Scripts de Inicio

- **Solución al error `Command ['git', 'rev-parse', ...] returned non-zero exit status 128` (`host/core/updater.py`):**
  - Si la carpeta del proyecto fue descargada como ZIP y no contiene `.git`, `repair_and_update_git_repo()` ejecuta automáticamente `git init`, vincula el remoto oficial `https://github.com/Fusing14/RemoteControler.git`, hace `git fetch origin main --depth=1` y sincroniza el árbol de trabajo sin borrar configuraciones locales (`.venv`, `logs`, `host_config.json`, `trusted_devices.json`, `unlock_pin.dat`).
  - Si `git` no está instalado en el PC, `update_via_https_zip()` descarga automáticamente el paquete ZIP oficial por HTTPS, valida cada ruta contra **Zip Slip (`CWE-22`)** con `os.path.commonpath` y actualiza los archivos.
- **Scripts Blindados (`Iniciar_SecureDeck.bat` e `install_host.ps1`):**
  - Detectan automáticamente carpetas anidadas (`RemoteControler\RemoteControler`), fijan el directorio de trabajo con `cd /d "%~dp0"`, instalan desde `host\requirements.txt`, configuran las reglas de Firewall TCP (`8443`, `8000`) y UDP (`7`, `9`, `40000`), y registran cualquier error de arranque en `logs\startup_error.log`.

---

## 5. Instrucciones Rápidas de Uso

1. **Instalación / Puesta a punto inicial (ejecutar una vez en PowerShell como Administrador):**
   ```powershell
   .\install_host.ps1
   ```
   Esto instalará las dependencias, desactivará el Inicio Rápido de Windows (`HiberbootEnabled = 0`), activará `Wake on Magic Packet` en tu tarjeta de red física, abrirá los puertos en el Firewall y creará el acceso directo **`SecureDeck Host.lnk`** en tu Escritorio.
2. **Iniciar el Host:**
   Haz doble clic en **`SecureDeck Host.lnk`** en el Escritorio (o ejecuta `Iniciar_SecureDeck.bat`).
3. **Configurar el PIN para Desbloqueo en 1 Toque:**
   En la ventana de RemoteControler Host, pulsa **"Configurar PIN"** e introduce tu PIN de Windows Hello. Quedará cifrado con Windows DPAPI + entropía de aplicación.
4. **Vincular o Actualizar Datos en el Teléfono:**
   Si ya tenías el teléfono vinculado, simplemente abre la app móvil: al conectarse recibirá automáticamente la nueva información de red (`lan_ip`, `broadcast_ip`, `mac_address`, `cert_fingerprint` y `has_stored_pin`) mediante `HOST_INFO`. Si deseas vincular un teléfono nuevo, pulsa **"Vincular nuevo teléfono (Mostrar QR)"**.

---

## 6. Registro de Verificación Convergente (Protocolo de Doble Vuelta Limpia)

Antes del commit final se ejecutó el bucle de verificación convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`):

- **Correcciones previas al inicio de las vueltas limpias:**
  1. `host/core/updater.py`: Corregido argumento `" branch"` -> `"branch"` en la llamada a `git branch -M` durante la auto-reparación del repositorio Git.
  2. `host/transport/server.py`: Actualizada constante de estado HTTP `413` a `getattr(status, "HTTP_413_CONTENT_TOO_LARGE", 413)` para eliminar warnings de deprecación de Starlette.
  3. `mobile/lib/ui/screens/deck_screen.dart`: Eliminada cláusula `default:` redundante en el `switch (event.status)` exhaustivo sobre `OtaStatus`.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - Compilación estática de Python (`py_compile`): **59/59 módulos compilados sin errores**.
  - Auditoría estática de seguridad: **0 ocurrencias de `shell=True` o `os.system()`** en todo `host/`.
  - Suite completa de tests del Host (`pytest`): **122 passed** (incluyendo los 19 tests de auditoría Zero-Trust, WoL y Unlock en `tests/test_zero_trust_audit.py`).
  - Análisis estático Dart (`dart analyze`) y suite de tests móviles (`crypto_test.dart`, `pairing_test.dart`, `saved_hosts_test.dart`, `zero_trust_wol_test.dart`): **0 issues, 21/21 tests pasando**.
  - Modificaciones requeridas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-inspección integral de contratos Host ↔ Mobile (`CommandCatalog`: 16 comandos registrados == 16 manejados en `CommandDispatcher`, 13 comandos invocados desde Mobile 100% alineados).
  - Validación de sintaxis AST de PowerShell (`PSParser::Tokenize` sobre `install_host.ps1`): **0 errores**.
  - Re-ejecución completa de `py_compile` (59 archivos), `pytest` (**122 passed**), `dart analyze` (**0 issues**) y los 4 archivos de test de Dart (**21/21 passed**).
  - Modificaciones requeridas durante la Vuelta 2: **0 líneas**.

---

## 7. Arquitectura de Interacción Táctil 1:1 (Touch-to-Mouse Mapping) y Auditoría Post-Implementación

### 7.1 Arquitectura Matemática y Nativa de Extremo a Extremo
1. **Cliente Móvil (`mobile/lib/ui/utils/touch_coordinate_mapper.dart` + `screen_viewer_screen.dart`):**
   - **Compensación de Escena (`InteractiveViewer`):** Convierte las coordenadas locales del toque a coordenadas de escena mediante `_transformationController.toScene(localPosition)` para deshacer cualquier nivel de zoom o paneo activo.
   - **Compensación de `BoxFit.contain` (Letterboxing / Pillarboxing):** `TouchCoordinateMapper.calculateNormalizedCoordinates()` calcula el factor de escala real `containScale = min(containerW / imageW, containerH / imageH)`, el tamaño renderizado `(renderedW, renderedH)` y los márgenes de centrado `(dx, dy)`. Si el toque cae en las bandas negras exteriores, retorna `null` y lo descarta; si cae dentro del escritorio, proyecta al rango normalizado `[0.0, 1.0]`.
   - **Sincronización Dinámica de Dimensiones JPEG:** Además de leer `width` y `height` de los metadatos de `SCREEN_FRAME`, `TouchCoordinateMapper.extractJpegDimensions()` analiza las cabeceras binarias JPEG (`SOF0`/`SOF1`/`SOF2`) de cada fotograma recibido para garantizar que `_imageWidth` y `_imageHeight` reflejen siempre el aspect ratio exacto del monitor activo.
   - **Prevención de Conflictos de Gestos Multi-Touch:** Se incorporó seguimiento de punteros activos (`_activePointers`) mediante `Listener` y detección de cambio de matriz en `InteractiveViewer` (`_isMultiTouchGesture`, `_didPanOrZoomInGesture` y ventana de enfriamiento de `180ms` post-zoom/pan) para impedir que pellizcar o arrastrar la pantalla dispare clics accidentales.
   - **Feedback Visual Reactivo:** `RipplePainter` dibuja ondas expansivas codificadas por color (Cyan para clic izquierdo, Esmeralda para doble clic, Violeta con vibración háptica para clic derecho).
2. **Transporte Asíncrono Concurrente (`mobile/lib/transport/control_client.dart`):**
   - Implementada cola FIFO de `Completer` indexada por `command_id` (`_pendingCommandCompleters`) con bloque `try / finally` que garantiza la limpieza determinista de listas y claves vacías tanto al completarse como en caso de timeout o desconexión, evitando que el bucle continuo de `SCREEN_FRAME` interfiera con los paquetes de `MOUSE_CLICK`.
3. **Host Windows (`host/engine/handlers/mouse.py` + `commands.py` + `dispatcher.py`):**
   - **Contrato Zero-Trust (`MouseClickPayload`):** Valida rangos estrictos `x, y ∈ [0.0, 1.0]`, acciones permitidas (`left`, `right`, `middle`, `double_left`, `move`) y `monitor_index ∈ [0, 16]`.
   - **Conciencia de Escalado Físico (Per-Monitor DPI Aware V2):** `make_process_dpi_aware()` invoca `SetProcessDpiAwarenessContext(-4)` (con fallbacks a `SetProcessDpiAwareness(2)` y `SetProcessDPIAware()`) para evitar desvíos de coordenadas cuando Windows aplica escalados del 125%, 150% o 200%.
   - **Mapeo Multimonitor y Sincronización de Escritorio:** `get_monitor_geometry(monitor_index)` obtiene el rectángulo exacto `(left, top, width, height)` del monitor en `mss`, `_sync_input_desktop()` acopla el hilo al escritorio de entrada activo de forma no bloqueante, `SetCursorPos(target_x, target_y)` posiciona el cursor en el píxel físico exacto y `_send_mouse_event()` inyecta los eventos `SendInput` (`dx=0, dy=0`) con pausa nativa de `15ms` en `double_left`.

### 7.2 Registro del Bucle de Verificación Convergente Post-Mouse Mapping (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Correcciones aplicadas antes del bucle limpio:**
  1. **`mobile/lib/services/updater_service.dart` + `flutter_updater_adapter.dart` + `mobile/test/updater_test.dart`:** Desacoplado `UpdaterService` de los plugins nativos de Flutter mediante la interfaz `UpdaterPlatformAdapter` (`DefaultUpdaterPlatformAdapter` en Dart puro y `FlutterUpdaterPlatformAdapter` en `deck_screen.dart`), solucionando el fallo de `updater_test.dart` en ejecución directa con Dart SDK.
  2. **`mobile/lib/transport/control_client.dart`:** Añadido bloque `try / finally` en `sendCommand()` para eliminar fugas de memoria en `_pendingCommandCompleters` y aislado el enrutamiento por `cmdId` para que respuestas tardías nunca resuelvan completers de otro comando.
  3. **`mobile/lib/ui/screens/screen_viewer_screen.dart` + `touch_coordinate_mapper.dart`:** Añadido bloqueo de clics durante/tras gestos de zoom o paneo (`Listener` + `InteractiveViewer.onInteraction*`) y parser binario de dimensiones JPEG (`extractJpegDimensions`).
  4. **`host/engine/handlers/mouse.py` + `host/engine/dispatcher.py`:** Añadida sincronización no bloqueante con el escritorio de entrada (`_sync_input_desktop`), pausa nativa de `15ms` para `double_left` y captura explícita de `MouseExecutionError` en `CommandDispatcher`.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile`: **60/60 archivos Python compilados sin errores**.
  - `pytest tests`: **131/131 tests en verde**.
  - `dart analyze` + 6 suites en `mobile/test/` (`crypto_test.dart`, `pairing_test.dart`, `saved_hosts_test.dart`, `touch_coordinate_mapper_test.dart`, `updater_test.dart`, `zero_trust_wol_test.dart`): **0 issues, 35/35 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra de `py_compile` (**60/60 OK**), `pytest tests` (**131/131 passed**), `dart analyze` (**0 issues**) y las 6 suites de `mobile/test/` (**35/35 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 8. Refactorización Funcional: Landscape, Retirada de WoL, Fix de Procesos y Mis Aplicaciones

### 8.1 Cambios Implementados
1. **Soporte Completo de Orientación Horizontal (Landscape) en Flutter (`main.dart`, `orientation_helper.dart`, `deck_screen.dart`, `screen_viewer_screen.dart`, `hosts_manager_screen.dart`, `scanner_screen.dart`, `apps_screen.dart`, `deck_button.dart`):**
   - Desbloqueadas las 4 orientaciones (`portraitUp`, `portraitDown`, `landscapeLeft`, `landscapeRight`) desde el arranque en `main.dart` manteniendo `AndroidManifest.xml` libre de bloqueo vertical.
   - Añadido `OrientationHelper` y selector rápido de orientación (**Automático / Horizontal / Vertical**) en la barra superior de `DeckScreen` y `ScreenViewerScreen`.
   - Adaptados los layouts con `LayoutBuilder` / `OrientationBuilder` / `Wrap` y cuadrículas dinámicas (3–4 columnas en horizontal, controles multimedia lado a lado, `DeckButton` compacto sin `RenderFlex overflow`, y reseteo automático de la matriz de zoom en `ScreenViewerScreen` al rotar para preservar la precisión táctil 1:1 con `TouchCoordinateMapper`).
2. **Eliminación Completa de Wake-on-LAN (WoL):**
   - **Host:** Eliminado `host/core/network/wol.py` y retiradas todas las referencias en `host/ui/gui.py`, `host/core/storage/pairing.py`, `host/engine/dispatcher.py`, `host/engine/contracts/commands.py`, `host/core/autostart.py` e `install_host.ps1` (retiradas las modificaciones de `HiberbootEnabled`, `Enable-NetAdapterPowerManagement` y puertos UDP 7/9/40000; conservadas reglas TCP 8443/8000, dependencias y acceso directo).
   - **Mobile:** Eliminado `mobile/lib/services/wol_service.dart`, retirado el flujo y botones de WoL en `deck_screen.dart` y `hosts_manager_screen.dart`, limpiados `macAddress` y `broadcastIp` de `saved_hosts_service.dart` y `pairing_client.dart` manteniendo retrocompatibilidad silenciosa en `SavedHost.fromJson`, y migrado `zero_trust_wol_test.dart` -> `zero_trust_test.dart`.
3. **Auditoría y Corrección Definitiva de Detección de Procesos y Aplicaciones (`process_manager.py`, `app_scanner.py`, `game_scanner.py`, `apps.py`, `server.py`):**
   - Prototipos Win32 de 64-bit completos (`EnumDesktopWindows`, `EnumChildWindows`, `OpenInputDesktop`, `OpenProcess`, `CloseDesktop`, `PostMessageW`) y cierre garantizado de handles sin fugas.
   - Soporte real para aplicaciones UWP alojadas en `ApplicationFrameHost.exe` resolviendo el proceso hijo real y mostrando el título visible de la ventana.
   - Manejo granular por proceso de `psutil.NoSuchProcess`, `psutil.AccessDenied`, `psutil.ZombieProcess`, `OSError` y `PermissionError`, usando `cpu_percent(interval=None)` no bloqueante y filtrando procesos del núcleo/Session 0.
   - Despacho no bloqueante en `host/transport/server.py` ejecutando `dispatcher.dispatch_safe` mediante `await asyncio.to_thread(...)` para no bloquear el event loop `asyncio` durante escaneos Win32/`psutil`.
   - `app_scanner.py` migrado a recorrido tolerante con `os.walk(..., onerror=...)` resistente a `PermissionError`, `OSError`, `UnicodeDecodeError` y accesos directos `.lnk` rotos.
4. **Primer Apartado en Aplicaciones: "Mis Aplicaciones • Acceso Rápido" (`favorite_apps_service.dart`, `apps_screen.dart`):**
   - Añadido arriba del todo en la pestaña de aplicaciones instaladas (antes del buscador y catálogo completo) con lanzamiento en 1 toque mediante el contrato validado `APP_LAUNCH`.
   - Doble vía de adición: botón **`+ Añadir aplicación`** (selector rápido de apps detectadas en el PC o registro manual con validación Zero-Trust) e icono de **Estrella / Pin** en cada elemento del catálogo.
   - Persistencia por ordenador (`hostId`) en `FavoriteAppsService` sobre `SecureStorageAdapter`, con eliminación rápida (`✕` o pulsación larga).

### 8.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - Verificación de ausencia total de WoL: **OK (0 referencias residuales)**.
  - Sintaxis AST PowerShell (`install_host.ps1`): **0 errores**.
  - `py_compile`: **59/59 archivos Python compilados sin errores**.
  - `pytest tests`: **127/127 tests en verde**.
  - Parseo AST Dart (`dart format --output=none` en 29 archivos), `dart analyze` (**0 issues**) y **7 suites en `mobile/test/`** (`crypto_test.dart`, `favorite_apps_test.dart`, `pairing_test.dart`, `saved_hosts_test.dart`, `touch_coordinate_mapper_test.dart`, `updater_test.dart`, `zero_trust_test.dart`): **38/38 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución completa de auditoría WoL (**OK**), AST PowerShell (**OK**), `py_compile` (**59/59 OK**), `pytest tests` (**127/127 passed**), parseo AST Dart (**29/29 OK**), `dart analyze` (**0 issues**) y 7 suites de `mobile/test/` (**38/38 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 9. Mejora UX Horizontal, Fix Spotify/UWP + Webs y 3 Nuevas Pantallas Completas

### 9.1 Cambios Implementados
1. **Rediseño Horizontal Ultralimpio y Eliminación del Botón de Giro (`main.dart`, `deck_screen.dart`, `screen_viewer_screen.dart`, `apps_screen.dart`, `games_screen.dart`, `hosts_manager_screen.dart`):**
   - Eliminado `orientation_helper.dart` y el botón manual de orientación, manteniendo las 4 orientaciones desbloqueadas de forma natural en `main.dart` y `AndroidManifest.xml`.
   - En Landscape, todas las pantallas principales usan `SliverAppBar(floating: true, snap: true)` compacto (`40–42px`) o barras integradas de una sola fila; en `screen_viewer_screen.dart`, el modo horizontal activa `SystemUiMode.immersiveSticky` y reemplaza la barra fija por una píldora flotante semitransparente colapsable para aprovechar prácticamente el 100% de la pantalla.
2. **Fix Spotify / Microsoft Store / UWP en Descubrimiento y Favoritos (`app_scanner.py`, `commands.py`, `favorite_apps_service.dart`, `apps_screen.dart`):**
   - `app_scanner.py` ahora complementa el Menú Inicio con `scan_uwp_start_apps()` (`Get-StartApps` en PowerShell sin `shell=True`) descubriendo apps Store/UWP como **Spotify** (`shell:AppsFolder\SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify`) y **WhatsApp**.
   - `launch_system_app()`, `AppLaunchPayload` y `FavoriteApp.isTargetPathSafe()` validan y soportan `shell:AppsFolder\<AUMID>`, `.lnk`, `.exe` y `.appref-ms`, bloqueando estrictamente `..`, rutas UNC `\\`, `$`, `;`, `&`, `|`, `` ` `` y caracteres de control.
3. **Soporte de Páginas Web en "Mis Aplicaciones • Acceso Rápido" (`favorite_apps_service.dart`, `apps_screen.dart`, `commands.py`):**
   - Extendido `FavoriteApp` para admitir `type: 'app'` y `type: 'web'` (`url`, autocompletado `https://`, icono web distintivo y despacho mediante `OPEN_URL`).
   - El modal `+ Añadir` ofrece dos pestañas dedicadas: **Aplicación del PC** y **Página Web** (con validación estricta `http`/`https` y bloqueo de `file://`, `javascript:`, `cmd:`, `ms-msdt:`).
4. **Nueva Pantalla — Mezclador de Volumen por Aplicación (`host/engine/handlers/audio_mixer.py` + `mobile/lib/ui/screens/audio_mixer_screen.dart`):**
   - Implementados `AUDIO_SESSIONS_LIST` y `AUDIO_SESSION_SET_VOLUME` usando `pycaw` + `comtypes` envueltos en `CoInitialize()`/`CoUninitialize()` para ejecución segura en `asyncio.to_thread` (con dependencias añadidas en `requirements.txt` y fallback seguro si no estuvieran instaladas).
   - Interfaz ergonómica a una mano con **Volumen Maestro** fijo en la zona inferior del pulgar, botones Mute ≥ 48dp, sliders gruesos con debounce ligero y cuadrícula de 2 columnas en horizontal.
5. **Nueva Pantalla — Trackpad y Teclado Remoto (`host/engine/handlers/input_remote.py` + `mobile/lib/ui/screens/input_pad_screen.dart`):**
   - Implementados `MOUSE_MOVE_RELATIVE` (`dx`/`dy` acotados `[-500, 500]` + clic opcional en posición actual), `MOUSE_SCROLL` (`MOUSEEVENTF_WHEEL`/`HWHEEL`), `KEYBOARD_TYPE` (`KEYEVENTF_UNICODE` soportando `ñ`, acentos y símbolos, máx 256 chars) y `KEYBOARD_KEY` con lista blanca cerrada (`ALLOWED_SPECIAL_KEYS`).
   - Trackpad ergonómico con barra lateral derecha de scroll para 1 solo pulgar, botones grandes Clic Izquierdo/Derecho, fila de teclas rápidas y teclado nativo; en horizontal distribuye el trackpad a la izquierda y controles a la derecha.
6. **Nueva Pantalla — Monitor de Rendimiento en Vivo (`host/core/discovery/system_monitor.py` + `mobile/lib/ui/screens/system_monitor_screen.dart`):**
   - Implementado `SYSTEM_STATS` (CPU, RAM, GPU multi-fabricante con fallback `null` seguro sin `shell=True`, Disco principal, velocidad de Red por delta y Uptime).
   - Polling ligero cada `1.8s` con pausa/cancelación automática en `dispose()` y cambio de ciclo de vida, gráfica sparkline en vivo de CPU/RAM, cuadrícula de 2–3 columnas en horizontal y botón inferior directo a la pestaña de **Procesos** (`AppsScreen(initialTabIndex: 1)`).

### 9.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - Verificación de eliminación de `orientation_helper` y auditoría AST de `0` llamadas con `shell=True` en `host/`: **OK**.
  - `py_compile`: **63/63 módulos Python compilados sin errores**.
  - `pytest tests`: **132/132 tests en verde** (incluyendo `tests/test_ux_and_new_screens.py`).
  - Parseo AST Dart (`dart format --output=none` en 33 archivos), `dart analyze` (**0 issues**) y **8 suites en `mobile/test/`** (`crypto_test.dart`, `favorite_apps_test.dart`, `pairing_test.dart`, `remote_models_test.dart`, `saved_hosts_test.dart`, `touch_coordinate_mapper_test.dart`, `updater_test.dart`, `zero_trust_test.dart`): **40/40 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra de auditoría AST/seguridad (**OK**), `py_compile` (**63/63 OK**), `pytest tests` (**132/132 passed**), parseo AST Dart (**33/33 OK**), `dart analyze` (**0 issues**) y 8 suites de `mobile/test/` (**40/40 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 10. Rediseño de Favoritos con Iconos de Marca, Monitor Bento, Fondo Personalizado y Controlador de Discord

### 10.1 Cambios Implementados
1. **Rediseño de "Mis Aplicaciones • Acceso Rápido" sin botón `X` + Iconos de Marca (`brand_catalog.dart`, `brand_icon.dart`, `apps_screen.dart`):**
   - Eliminado por completo el botón visible `✕` en las tarjetas favoritas para prevenir eliminaciones accidentales.
   - Implementado **Modo Selección mediante Pulsación Larga (`onLongPress`)** con feedback háptico, resaltado rojo + marca de selección y botones dinámicos en el `AppBar` (**Papelera** para eliminar seleccionados y **Cancelar**).
   - Creado catálogo puro en Dart (`BrandCatalog`) y widget vectorial (`BrandIcon`) que reconocen automáticamente más de 30 marcas populares (YouTube, Spotify, Twitch, Netflix, Prime Video, Disney+, SoundCloud, VLC, Discord, WhatsApp, Telegram, X/Twitter, Instagram, Reddit, Steam, Epic Games, Riot/Valorant, Minecraft, Xbox, Battle.net, EA App, OBS Studio, Chrome, Edge, Firefox, Opera, Brave, VS Code, GitHub, ChatGPT, Notion, Visual Studio y Terminal/PowerShell) con sus colores oficiales y monogramas limpios de respaldo para apps/webs personalizadas.
2. **Modernización del Monitor de Rendimiento — Bento Grid "De un Vistazo" (`system_monitor_screen.dart`):**
   - Rediseñado con indicadores circulares (`_CircularGaugePainter`) lado a lado para **CPU %**, **RAM %** y **GPU %** (con temperatura y VRAM cuando están disponibles), tarjeta central con gráfica sparkline dual en vivo (CPU + RAM) y cuadrícula Bento 2x2 inferior (**Disco**, **Red en vivo**, **Tiempo Activo** y acceso directo a **Procesos**).
   - En **Horizontal (Landscape)** distribuye todo en un dashboard Bento de 1 sola pantalla (gauges + sparkline a la izquierda, 2x2 compacto a la derecha) sin scroll excesivo.
   - Todas las cifras dinámicas emplean `FontFeature.tabularFigures()` para evitar saltos horizontales al actualizarse cada `1.8s`, manteniendo pausa automática en `dispose()` y cambio de ciclo de vida.
3. **Fondo de Pantalla Personalizado de la App (`pubspec.yaml`, `wallpaper_service.dart`, `app_background.dart`, `wallpaper_settings_sheet.dart`, `main.dart`, pantallas principales):**
   - Añadidos `image_picker` y `path_provider` en `mobile/pubspec.yaml`.
   - Implementados `WallpaperService` (persistencia segura con límites acotados `dimOpacity [0.25..0.92]` por defecto `0.68`, `blurSigma [0..12]` y reset) y `WallpaperController` + `AppBackground` envolviendo todas las pantallas principales (`DeckScreen`, `AppsScreen`, `AudioMixerScreen`, `InputPadScreen`, `SystemMonitorScreen`, `DiscordScreen`, `GamesScreen`, `HostsManagerScreen`).
   - Ubicado de forma discreta dentro del menú **Ajustes (`⋮` / engranaje)** en el `AppBar` de `DeckScreen` (sin añadir botones extra al Deck), permitiendo elegir imagen desde la galería (copiada con nombre único al almacenamiento privado de la app), regular el oscurecimiento/desenfoque en tiempo real y restablecer el fondo oscuro por defecto en 1 toque.
4. **Controlador Completo de Discord (`host/engine/handlers/discord_rpc.py`, `commands.py`, `dispatcher.py`, `remote_models.dart`, `control_client.dart`, `discord_screen.dart`, `deck_screen.dart`):**
   - **Host (Python/Windows):** Implementados `DISCORD_STATUS` y `DISCORD_ACTION` con lista blanca cerrada (`toggle_mute`, `toggle_deaf`, `disconnect`, `accept_call`, `reject_call`), cliente real de protocolo binario Discord Local IPC (`\\.\pipe\discord-ipc-0..9`) con timeouts cortos (`1.0–1.5s`), almacenamiento de credenciales RPC cifrado con **Windows DPAPI** (`discord_rpc.dat`) y fallback seguro mediante atajos Win32 (`Ctrl+Shift+M` / `Ctrl+Shift+D`) cuando Discord está abierto sin enlace RPC, sin usar jamás `shell=True`.
   - **Móvil (Flutter):** Nueva pantalla `DiscordScreen` accesible directamente desde el Deck principal, con **banner condicional estricto de Llamada Entrante** (solo se muestra cuando `incomingCall.active == true`, con botones grandes **Aceptar** verde y **Rechazar** rojo), encabezado de canal de voz + lista de participantes (aro verde brillante al hablar, iconos de mute/ensordecido) y controles amplios en la zona del pulgar (**Mutear/Desmutear**, **Ensordecer/Audio** y **Colgar**). Polling ligero cada `1.5s` pausado automáticamente al ir a segundo plano y cancelado en `dispose()`.

### 10.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - Auditoría AST Zero-Trust (`0` llamadas con `shell=True` en `host/`) y auditoría de compatibilidad Flutter 3.19 / `TODO` (`0` hallazgos): **OK**.
  - `py_compile`: **65/65 módulos Python compilados sin errores ni `SyntaxWarning`**.
  - `pytest tests`: **147/147 tests en verde** (incluyendo `tests/test_discord_rpc.py`).
  - Parseo AST Dart (`dart format --output=none` en 40 archivos), `dart analyze` (**0 issues**) y **9 suites en `mobile/test/`** (incluyendo `brand_wallpaper_discord_test.dart`): **46/46 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución completa de auditoría AST/seguridad (**OK**), `py_compile` (**65/65 OK**), `pytest tests` (**147/147 passed**), parseo AST Dart (**40/40 OK**), `dart analyze` (**0 issues**) y 9 suites de `mobile/test/` (**46/46 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 11. Auditoría y Reparación Integral de Discord + Optimización y Limpieza Global (Sin Alterar Diseño ni Funciones)

### 11.1 Reparación Integral del Controlador de Discord (Host + GUI + Mobile)
1. **Cliente Persistente Discord Local IPC / OAuth2 Real (`host/engine/handlers/discord_rpc.py`, `host/core/audit/logger.py`):**
   - **Framing Binario y Seguridad Win32 64-bit:** Prototipos explícitos `argtypes`/`restype` en `kernel32` (`CreateFileW`, `WaitNamedPipeW`, `WriteFile`, `ReadFile`, `PeekNamedPipe`, `CloseHandle`) para evitar truncamiento de `HANDLE` de 64 bits; lectura exacta en bucle (`_pipe_read_exact_win32`) contra tramas fragmentadas; respuesta automática `IPC_OP_PING` -> `IPC_OP_PONG`; emparejamiento estricto por `nonce`; cierre limpio con `IPC_OP_CLOSE` y reconexión automática transparente si Discord se reinicia.
   - **Flujo OAuth2 Real + DPAPI + Auto-Refresh:** Implementado `authorize_discord_rpc()` (`HANDSHAKE` -> `AUTHORIZE` con scopes `rpc`, `rpc.voice.read`, `rpc.voice.write` -> `exchange_oauth2_code()` -> `AUTHENTICATE`), almacenamiento cifrado con **Windows DPAPI** de `client_id`, `client_secret`, `access_token`, `refresh_token`, `expires_at` y `redirect_uri`, borrado seguro con sobrescritura de ceros y refresco silencioso automático (`refresh_oauth2_token()`) cuando el token caduca. Ampliada la redacción en `host/core/audit/logger.py` para `access_token`, `refresh_token` y `client_secret`.
   - **Eventos en Tiempo Real y Estado Preciso (`DiscordRpcClient`):** Sesión persistente thread-safe que suscribe `VOICE_SETTINGS_UPDATE`, `VOICE_CHANNEL_SELECT`, `NOTIFICATION_CREATE` y dinámicamente `VOICE_STATE_CREATE`, `VOICE_STATE_UPDATE`, `VOICE_STATE_DELETE`, `SPEAKING_START` y `SPEAKING_STOP` por canal activo. Las notificaciones de texto normales se filtran estrictamente para que `incoming_call.active` solo sea `True` ante llamadas entrantes reales (con TTL automático de `45s`).
   - **Acciones Fiables y Fallback Real:** `SET_VOICE_SETTINGS` envía únicamente el campo modificado (`{"mute": ...}` o `{"deaf": ...}`) respetando la semántica nativa de Discord (desmutear estando ensordecido desactiva `deaf` sin re-ensordecer); `accept_call` y `reject_call` exigen una llamada entrante activa real; el fallback sin RPC (`_send_discord_fallback_hotkey`) utiliza `VK_LCONTROL`/`VK_LSHIFT` + `MapVirtualKeyW` (ScanCodes reales de hardware) y enfoque reversible seguro de la ventana visible de Discord sin usar jamás `shell=True`.
2. **Panel de Configuración y Estado Vivo en GUI del Host (`host/ui/gui.py`):**
   - Añadido indicador en vivo **Discord RPC** en la tarjeta de Servidor (`Conectado (RPC Vivo)`, `Configurado`, `Sin configurar (Modo Atajos)`) y diálogo modal **Configurar Discord RPC** para introducir credenciales, cifrarlas con DPAPI, lanzar la autorización OAuth2 nativa en segundo plano y cerrar limpiamente el pipe IPC al salir (`disconnect_discord_rpc()`).
3. **Sincronización Móvil Sin Condiciones de Carrera (`discord_screen.dart`, `control_client.dart`, `remote_models.dart`):**
   - Añadido `DiscordStatusSnapshot.copyWith(...)` y parseo tolerante a IDs numéricos en `remote_models.dart`.
   - En `discord_screen.dart`: control por generación monotónica (`_stateEpoch`) y pausa de polling durante acciones para impedir que respuestas previas sobrescriban pulsaciones recientes; actualización optimista inmediata con reconciliación y rollback automático en caso de error; banner compacto de error temporal sin romper la pantalla ni el banner condicional estricto de llamada entrante.
   - En `control_client.dart`: cierre real del `WebSocketChannel` en `_cleanupConnection()`, comprobación de `_isDisposed` tras `await channel.ready` y cola FIFO completa (`_fifoPendingCompleters`) para respuestas sin `command_id`.

### 11.2 Limpieza Global, Optimización y Caza de Bugs (Sin Alterar Diseño ni Funciones)
- **Host (`host/`):**
  - `screen.py`: Acotada `_LAST_FRAME_CACHE` (máximo 8 entradas con bloqueo thread-safe) para evitar crecimiento indefinido de RAM.
  - `mouse.py`: Añadidos prototipos 64-bit (`OpenInputDesktop`, `SetThreadDesktop`, `CloseDesktop`) en `_sync_input_desktop`.
  - `input_remote.py`: Poblado `wScan = MapVirtualKeyW(vk, 0)` en `execute_keyboard_key`.
  - `system_monitor.py`: Añadido `CREATE_NO_WINDOW` en consultas `nvidia-smi`/`powershell.exe` y sincronización completa con `_gpu_lock`.
  - Eliminados todos los imports sin usar en `apps.py`, `audio_mixer.py`, `dispatcher.py`, `gui.py`, `main.py`, `media.py`, `network_utils.py`, `power.py`, `process_manager.py`, `screen.py` y `tls_pinning.py`.
- **Móvil (`mobile/lib/`):**
  - `camera_viewer_screen.dart`: Añadido `WidgetsBindingObserver` (pausa automática en `paused`/`inactive`/`hidden`) y guarda `_isLoopRunning` contra bucles duplicados.
  - `screen_viewer_screen.dart`: Añadida guarda `_isLoopRunning` contra bucles concurrentes en transiciones rápidas de ciclo de vida.
  - `deck_screen.dart`: Prevenida fuga de `RemoteControlClient` si el widget se desmonta durante `_initControlClient`, cancelación previa de `_micStreamSub` en `_startMic`, y `dispose()` garantizado de `passwordController` y `urlController`.
  - `apps_screen.dart`, `hosts_manager_screen.dart`, `scanner_screen.dart`: `dispose()` garantizado de todos los `TextEditingController` locales de diálogos/hojas modales y verificación `mounted` tras `await` en `scanner_screen.dart`.
  - `games_screen.dart`: Protección contra `game_id` nulo o no-String en `_launchGame`.
  - `audio_mixer_screen.dart`: Guardia `mounted` dentro de los callbacks `Timer` de debounce.
  - `deck_button.dart`: Retirado mixin sin usar `SingleTickerProviderStateMixin`.
  - Eliminados imports sin usar `dart:async` en `apps_screen.dart`, `camera_viewer_screen.dart`, `games_screen.dart`, `hosts_manager_screen.dart` e `input_pad_screen.dart`.

### 11.3 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests ampliados:** `tests/test_discord_rpc.py` (+6 tests cubriendo framing binario IPC, DPAPI + redacción de secretos, flujo OAuth2 `AUTHORIZE` completo, eventos `SPEAKING_START`/`SPEAKING_STOP`/`VOICE_STATE_*`/`NOTIFICATION_CREATE`, guardias estrictas de `accept_call`/`reject_call` y fallback) y `mobile/test/brand_wallpaper_discord_test.dart` (+1 test de IDs numéricos y `copyWith` optimista).
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile`: **65/65 módulos Python compilados sin errores**.
  - Auditoría AST Zero-Trust: **0** llamadas con `shell=True`, **0** `os.system()`, **0** imports sin usar en `host/`, **0** `TODO` y **0** APIs incompatibles con Flutter 3.19.
  - `pytest tests -v`: **153/153 tests en verde**.
  - Parseo AST Dart (`dart format --output=none`), `dart analyze` (**0 issues**) y **9 suites en `mobile/test/`**: **47/47 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución completa de `py_compile` (**65/65 OK**), auditoría AST/seguridad y contratos (**27/27 comandos alineados, 0 violaciones**), `pytest tests -v` (**153/153 passed**), parseo AST Dart (**OK**), `dart analyze` (**0 issues**) y 9 suites de `mobile/test/` (**47/47 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 12. Optimización de Rendimiento, Altos FPS y Baja Latencia (Touchpad, Pantalla y Audio)

### 12.1 Cambios Implementados (Manteniendo Blindaje Zero-Trust)
1. **Touchpad Ultrafluido 90–120 Hz (`remote_models.dart`, `input_pad_screen.dart`, `input_remote.py`, `server.py`, `anti_replay.py`):**
   - Implementado `TouchpadDeltaCoalescer` (puro Dart) con acumulación de restos sub-píxel y curva de aceleración progresiva (`0.85x–1.0x` en movimientos lentos de precisión, hasta `2.55x` en desplazamientos rápidos) tanto para puntero como para scroll vertical/horizontal.
   - En `input_pad_screen.dart`: ticker de alta frecuencia cada `10 ms` (~100 Hz) activo únicamente durante gestos (pausado en ciclo de vida y cancelado en `dispose()`), despachando paquetes firmados vía `sendStreamPacket` en modo fire-and-forget sin `Completer`.
   - En `server.py` y `input_remote.py`: ruta rápida de alta frecuencia para dispositivos ya autorizados (`stream_rate_limiter` a `180 req/s`, sin `os.fsync()` en disco ni ACKs innecesarios en éxitos de `MOUSE_MOVE_RELATIVE` / `MOUSE_SCROLL`, manteniendo auditoría y rechazo completo en cualquier fallo/manipulación); sincronización de escritorio `_sync_input_desktop()` espaciada a `1.0s` con reintento instantáneo si `SendInput` retorna `0`.
   - En `anti_replay.py`: purga `_cleanup_expired` optimizada de `O(N)` a `O(1)` amortizado aprovechando el orden de inserción de Python `dict`.
2. **Transmisión de Pantalla de Altos FPS 30–60 FPS (`host/engine/handlers/screen.py`, `mobile/lib/ui/screens/screen_viewer_screen.dart`):**
   - En `screen.py`: reutilización de una única instancia `mss.MSS()` por hilo de trabajo (`threading.local`), conversión sin copia extra mediante `Image.frombuffer`, escalado rápido `BILINEAR`, codificación JPEG `4:2:0` (`subsampling=2`, `optimize=False`) y detección de pantalla estática sobre miniatura `48x27` (~3.8 KB en vez de copiar el frame RGB completo).
   - En `screen_viewer_screen.dart`: eliminada la pausa artificial de `120 ms` por frame; pipeline adaptativo con control de *backpressure* (1–2 frames en vuelo según latencia para no acumular nunca desfase); aislamiento del render de `Image.memory(..., gaplessPlayback: true)` mediante `ValueNotifier<Uint8List?>` y `ValueListenableBuilder` sin reconstruir la pantalla completa; añadido selector rápido discreto **Fluido (Máx. FPS)** vs **Alta Calidad (1080p Nitidez)** en vertical y en la píldora horizontal.
3. **Audio de Baja Latencia y Mayor Calidad (`host/engine/handlers/audio_stream.py`, `MainActivity.kt`, `deck_screen.dart`, `remote_models.dart`, `gui.py`):**
   - En `MainActivity.kt`: captura de micrófono actualizada a bloques de **20 ms** (`960 frames @ 48 kHz` con fallback automático a `1024 frames @ 44.1 kHz` / `16 kHz`) y fuente `VOICE_COMMUNICATION` con cancelación de eco/ruido nativa.
   - En `audio_stream.py`: reproductor continuo nativo Win32 `winmm.dll` (`waveOutOpen`/`waveOutWrite` sin chasquidos de reapertura y auto-cierre tras inactividad, con fallback a `winsound`), cola estrictamente acotada (`MAX_QUEUE_CHUNKS = 8`, `DROP_THRESHOLD_CHUNKS = 4`, descarte de paquetes `>160 ms`) y liberación ordenada al cerrar la GUI (`release_audio_stream()`).
   - En `deck_screen.dart` + `remote_models.dart`: `AudioJitterBuffer` acotado con bomba de envío de `20 ms`, descarte de bloques atrasados y limpieza inmediata en `_stopMic()` y `dispose()`.

### 12.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:** [test_realtime_performance.py](tests/test_realtime_performance.py) (ruta rápida touchpad + Zero-Trust, reutilización thread-local de `mss.MSS()`, cola acotada en `audio_stream.py`, purga `O(1)` en `AntiReplayValidator`) y pruebas en [remote_models_test.dart](mobile/test/remote_models_test.dart) para `TouchpadDeltaCoalescer` y `AudioJitterBuffer`.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile`: **66/66 módulos Python compilados sin errores**.
  - Auditoría AST Zero-Trust: **0** `shell=True`, **0** `os.system()`, **0** imports sin usar en `host/`, **0** `TODO`.
  - `pytest tests -v`: **158/158 passed**.
  - Parseo AST Dart, `dart analyze` (**0 issues**) y 9 suites en `mobile/test/`: **49/49 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra de `py_compile` (**66/66 OK**), auditoría AST/contratos (**0 violaciones**), `pytest tests -v` (**158/158 passed**), parseo AST Dart (**OK**), `dart analyze` (**0 issues**) y 9 suites de `mobile/test/` (**49/49 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 13. Modo Reposo (Standby 30s) con Reloj Analógico Minimalista OLED y Wakelock Seguro en Flutter

### 13.1 Cambios Implementados
1. **Wakelock Nativo Seguro en Ciclo de Vida (`MainActivity.kt`, `standby_service.dart`, `standby_wrapper.dart`):**
   - Añadido canal nativo `com.remotecontroler.securedeck/wakelock` en `MainActivity.kt` usando `WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON` (sin dependencias externas ni permisos extra, 100% compatible con Flutter 3.19 / Android Gradle CI), con limpieza defensiva en `onPause()` y `onDestroy()`.
   - `StandbyWrapper` implementa `WidgetsBindingObserver`: activa el wakelock al estar en primer plano (`resumed`) y lo desactiva junto con el temporizador inmediatamente al pasar a segundo plano (`paused`, `inactive`, `hidden`, `detached`) para permitir el bloqueo normal del teléfono.
2. **Detector Global de Inactividad de 30 Segundos y Supresión en Streaming (`standby_service.dart`, `standby_wrapper.dart`, `main.dart`, `screen_viewer_screen.dart`, `camera_viewer_screen.dart`, `deck_screen.dart`):**
   - `StandbyService` (puro Dart, persistido mediante `SecureStorageAdapter` con clave `rc_standby_enabled_v1`, activado por defecto a `30s`) gestiona el temporizador de inactividad, supresiones por referencia (`acquireSuppression`/`releaseSuppression`) y estado reactivo.
   - `StandbyWrapper` envuelve `MaterialApp.builder` en `main.dart` con `Listener(behavior: HitTestBehavior.translucent)` sobre `onPointerDown`, `onPointerMove` y `onPointerSignal`.
   - `ScreenViewerScreen` y `CameraViewerScreen` suprimen automáticamente el modo reposo mientras están abiertas y lo reanudan en `dispose()`.
   - Añadido control discreto **Modo reposo (30s): ON / OFF** dentro del menú **Ajustes** de `DeckScreen`.
3. **Reloj Analógico Minimalista OLED (`standby_clock_overlay.dart`):**
   - Overlay a pantalla completa sobre negro puro (`#000000`) con transición suave (`AnimatedOpacity` 350 ms) y modo inmersivo (`SystemUiMode.immersiveSticky`, restaurando `SystemUiMode.edgeToEdge` al despertar o salir).
   - Pintor vectorial `CustomPainter` (`_MinimalAnalogClockPainter`) con marcas de 60 minutos y 12 horas (12, 3, 6 y 9 destacadas), agujas de hora, minuto y segundero rojo fino actualizadas cada segundo con `Timer.periodic` cancelado en `dispose()`, fecha discreta en gris tenue, diámetro adaptativo (`min(width, height) * 0.65`) para vertical/horizontal y protección anti-burn-in **OLED Pixel Shift** (`±6 px` cada minuto).
   - Envoltorio `GestureDetector(behavior: HitTestBehavior.opaque)` que despierta la app al primer toque absorbiéndolo por completo para evitar pulsaciones accidentales debajo.

### 13.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:** [standby_clock_test.dart](mobile/test/standby_clock_test.dart) (+6 tests cubriendo timeout 30s, reinicio por actividad táctil, supresión en streaming y liberación, ciclo de vida del wakelock + persistencia ON/OFF, cálculo exacto de ángulos de agujas y OLED Pixel Shift).
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - Auditoría estática Flutter 3.19 / `TODO`: **0 hallazgos**.
  - Parseo AST Dart (`dart format --output=none`), `dart analyze` (**0 issues**) y **10 suites en `mobile/test/`**: **55/55 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra de auditoría estática (**0 hallazgos**), parseo AST Dart (**OK**), `dart analyze` (**0 issues**) y 10 suites en `mobile/test/` (**55/55 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 14. Pantalla Completa de Spotify (Carátula, Controles, Letra y Cola) + Sistema Global de Animaciones Suaves

### 14.1 Controlador de Spotify de Extremo a Extremo (Host Python/Windows + Cliente Móvil Flutter)
1. **Host Python/Windows (`spotify_controller.py`, `commands.py`, `dispatcher.py`, `gui.py`, `logger.py`):**
   - **OAuth2 + Windows DPAPI:** Persistencia cifrada con entropía dedicada (`SPOTIFY_DPAPI_ENTROPY`) y ACLs restrictivas de `client_id`, `client_secret`, `redirect_uri` (restringida estrictamente a loopback `127.0.0.1`/`localhost`, por defecto `http://127.0.0.1:8888/callback`), `access_token`, `refresh_token` y `expires_at`. Flujo OAuth2 local mediante servidor `HTTPServer` temporal en `127.0.0.1` con verificación CSRF `state` en tiempo constante (`hmac.compare_digest`), scopes `user-read-playback-state`, `user-modify-playback-state`, `user-read-currently-playing` y refresco automático silencioso del token antes de caducar o ante `HTTP 401`.
   - **GUI del Host (`host/ui/gui.py`):** Añadido indicador en vivo **Spotify API** y diálogo modal **Configurar Spotify** con fuentes en enteros `int`, campo Client ID, Client Secret enmascarado (`show="*"` + botón `Ver`/`Ocultar`), Redirect URI, botones `Guardar`, `Autorizar con Spotify`, `Eliminar credenciales` y `Cerrar`.
   - **Redacción de Secretos (`host/core/audit/logger.py`):** Ampliada la lista `SENSITIVE_FIELD_NAMES` y los patrones regex para redactar `spotify_access_token`, `spotify_refresh_token`, `spotify_client_secret`, `spotify_token` y cabeceras `Bearer`/`Basic`.
   - **Comandos Zero-Trust (`SPOTIFY_STATUS` y `SPOTIFY_ACTION`):**
     - `SPOTIFY_STATUS` (ejecutado en `asyncio.to_thread` desde `server.py`): devuelve en una sola respuesta pista actual, carátula, progreso, duración, aleatorio, repetición, volumen, dispositivo, cola (`GET /v1/me/player/queue`, acotada a `12` canciones) y letras cacheadas en memoria por `track_id` desde `https://lrclib.net/api/get` con timeout corto (`2.5s`) sin bloquear jamás la reproducción.
     - `SPOTIFY_ACTION`: validado con Pydantic (`extra="forbid"`, lista blanca cerrada `play_pause`, `next`, `previous`, `toggle_shuffle`, `cycle_repeat`, `seek` con `position_ms >= 0`, `set_volume` `0..100`) y **fallback limpio en modo básico** mediante `send_virtual_key` (`VK_MEDIA_PLAY_PAUSE`, `VK_MEDIA_NEXT_TRACK`, `VK_MEDIA_PREV_TRACK`) sin `shell=True`.
2. **Cliente Móvil Flutter (`spotify_screen.dart`, `deck_screen.dart`, `control_client.dart`, `remote_models.dart`):**
   - Acceso directo destacado **Spotify** en el Deck principal hacia `SpotifyScreen`.
   - Distribución responsive exacta (vertical y horizontal): **Zona Principal** (izquierda en horizontal / superior en vertical) con carátula redondeada y transición suave, título/artista, barra de progreso interactiva con `FontFeature.tabularFigures()`, controles ergonómicos a una mano y volumen rápido; **Columna Derecha / Sección Inferior** con **Letra de la canción** justo encima de la **Cola de reproducción** (resaltando y desplazando suavemente la línea sincronizada activa si hay letra, o cediendo espacio a la cola en estado discreto compacto si no existe).
   - Sin condiciones de carrera (`_stateEpoch`, actualizaciones optimistas con rollback, polling cada `1.8s` + interpolación local cada `1s`, pausa en segundo plano y limpieza en `dispose()`).

### 14.2 Sistema Global de Animaciones Cómodas y Sutiles (`motion_spec.dart`, `app_motion.dart`)
- Creado `AppMotionSpec` (puro Dart) y `AppMotion` / `AppPageRoute` / `SubtleTapScale` / `SmoothStateSwitcher` en `mobile/lib/ui/utils/app_motion.dart`:
  - Duraciones anti-mareo: `160ms` (micro), `240ms` (estado/contenido), `280ms` (navegación, `220ms` regreso) con `Curves.easeOutCubic` / `Curves.easeInOutCubic` y micro-desplazamiento de `0.03`.
  - Respeto estricto a accesibilidad mediante `MediaQuery.maybeDisableAnimationsOf(context) ?? false`.
- Sustituidos todos los `MaterialPageRoute` de la app por `AppPageRoute` (`deck_screen.dart`, `hosts_manager_screen.dart`, `scanner_screen.dart`, `system_monitor_screen.dart`) y aplicadas micro-animaciones coherentes en `deck_button.dart`, `spotify_screen.dart`, `discord_screen.dart`, `apps_screen.dart` y `system_monitor_screen.dart`.
- Intactas sin animaciones las superficies de latencia crítica (`screen_viewer_screen.dart`, `camera_viewer_screen.dart` e `input_pad_screen.dart`).

### 14.3 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:** [test_spotify_controller.py](tests/test_spotify_controller.py) (+11 tests Python cubriendo whitelist/rangos, DPAPI+redacción, `SPOTIFY_STATUS`+cola+caché `LRCLIB`, fallback multimedia Win32, flujo OAuth2 loopback real, enrutamiento Zero-Trust en `CommandDispatcher` y modal Tkinter) y [spotify_and_motion_test.dart](mobile/test/spotify_and_motion_test.dart) (+5 tests Dart cubriendo modelos de Spotify y `AppMotionSpec` con `disableAnimations`).
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile`: **68/68 módulos Python compilados sin errores**.
  - Auditoría AST Zero-Trust / Flutter 3.19 / Contratos: **29/29 comandos alineados, 0 `shell=True`, 0 `os.system()`, 0 `TODO`, 0 `MaterialPageRoute(` y 0 violaciones**.
  - `pytest tests -v`: **169/169 tests en verde**.
  - Parseo AST Dart (`dart format --output=none` sobre **48 archivos**), `dart analyze` (**0 issues**) y **11 suites en `mobile/test/`**: **60/60 tests en verde**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra de `py_compile` (**68/68 OK**), auditoría AST/Zero-Trust/Flutter 3.19 (**0 violaciones**), `pytest tests -v` (**169/169 passed**), parseo AST Dart (**48/48 OK**), `dart analyze` (**0 issues**) y 11 suites de `mobile/test/` (**60/60 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

---

## 15. Reorganización del Deck, Apps Cuadradas Arrastrables, Fix de Spotify (Letra/Cola/Me gusta) y Limpieza del Mezclador

### 15.1 Cambios Implementados
1. **Reorganización del Deck Principal e Iconos de Marca (`deck_screen.dart`, `deck_button.dart`):**
   - Añadido soporte `iconWidget` en `DeckButton` para renderizar logotipos oficiales de marca (`BrandIcon`) en los botones de **Spotify** (`#1DB954`) y **Discord** (`#5865F2`).
   - En **Control y Herramientas**: retirados `Abrir URL`, `Juegos Instalados`, `Ver Pantalla`, `Ver Cámara` y `Micrófono al PC`.
   - En **Energía & Sistema**: movidos `Ver Pantalla`, `Ver Cámara` y `Micrófono al PC` sin duplicados.
2. **Apartado de Aplicaciones (`apps_screen.dart`, `favorite_apps_service.dart`):**
   - Añadida la acción **Abrir URL en el navegador del PC** (validación Zero-Trust `OPEN_URL`) justo debajo del buscador de aplicaciones.
   - Añadida la **3ª pestaña "Juegos instalados"** (`DefaultTabController(length: 3)`) con búsqueda, filtros Steam/Epic y lanzamiento (`GAMES_LIST` / `GAME_LAUNCH`) en vertical y horizontal.
   - Corregido el bug visual de doble cruz (`+`) en el botón **Añadir**.
   - Cambiadas las tarjetas de **Mis Aplicaciones • Acceso Rápido** a **cuadradas (`aspectRatio: 1.0`)** con icono centrado y nombre debajo (máx. 2 líneas).
   - Implementada **reordenación arrastrando (`LongPressDraggable` + `DragTarget`)** persistida por `hostId` en `FavoriteAppsService.reorderFavorites()`, con **zona de papelera** al arrastrar y botón discreto de selección en la cabecera para evitar conflictos entre arrastrar y eliminar.
3. **Correcciones y Mejoras en Spotify (`spotify_controller.py`, `commands.py`, `remote_models.dart`, `spotify_screen.dart`):**
   - **Sincronización y centrado real de letras:** Parseo LRC multi-timestamp (`[00:12.50][01:20.00]`) y soporte de `[offset:...]`, ancla temporal cada `250ms` con compensación de latencia (`leadMs: 250`), `GlobalKey` por línea + `Scrollable.ensureVisible(alignment: 0.45)` y pausa automática de `4s` si el usuario hace scroll manual.
   - **Favorito (Me gusta):** Añadidos scopes `user-library-read` y `user-library-modify`, `is_liked` cacheado en memoria por `track_id` (`GET /v1/me/tracks/contains` con retorno limpio `None` si falta scope), acción `toggle_like` en la whitelist (`PUT`/`DELETE /v1/me/tracks`) y botón de corazón con actualización optimista.
   - **Ocultación de píldora "API Viva":** Eliminada la píldora de estado cuando la API funciona correctamente; solo aparece un aviso discreto si falta autorización o está en modo básico.
   - **Lectura completa de cola (hasta 15 canciones):** Descompresión `gzip` (`Accept-Encoding: gzip`) en `_spotify_api_request` para evitar timeouts en payloads grandes de `/v1/me/player/queue`, timeout de `4.0s`, soporte de pistas manuales + automáticas (playlist/álbum/radio, sin imágenes, locales o episodios) y caché de respaldo por `track_id`.
4. **Limpieza Visual del Mezclador (`audio_mixer_screen.dart`):**
   - Eliminada la línea secundaria (`proceso.exe • PID`) bajo cada aplicación, dejando únicamente el nombre limpio, botón de silencio, porcentaje y slider.

### 15.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests ampliados:** [test_spotify_controller.py](tests/test_spotify_controller.py) (+2 tests: LRC multi-timestamp + cola mixta automática/manual + `is_liked`/`toggle_like` + fallback `403` sin scope), [favorite_apps_test.dart](mobile/test/favorite_apps_test.dart) (+1 test de reordenación persistente por `hostId`) y [spotify_and_motion_test.dart](mobile/test/spotify_and_motion_test.dart) (compensación `leadMs` y `isLiked`/`toggle_like`).
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile`: **68/68 OK**; auditoría AST Zero-Trust / Flutter 3.19 / Contratos: **29/29 comandos, 0 violaciones**.
  - `pytest tests -v`: **171/171 passed**.
  - `dart format --output=none`: **48/48 OK**; `dart analyze`: **0 issues**; **11 suites en `mobile/test/`**: **61/61 passed**.
  - Modificaciones durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra de `py_compile` (**68/68 OK**), auditoría AST (**0 violaciones**), `pytest tests -v` (**171/171 passed**), `dart format --output=none` (**48/48 OK**), `dart analyze` (**0 issues**) y 11 suites de `mobile/test/` (**61/61 passed**).
  - Modificaciones durante la Vuelta 2: **0 líneas**.







---

## 16. Fix Spotify en Móvil, Centro de Control (`Win + A`), TLS Real (`wss://` / `https://`) con Pinning y Refactor Modular

### 16.1 Cambios Implementados
1. **Diagnóstico y Reparación Integral de Spotify en Móvil (`spotify_controller.py`, `remote_models.dart`, `control_client.dart`, `spotify_screen.dart`):**
   - **Descompresión y parseo seguro (`_spotify_api_request`):** Verificación explícita de `Content-Encoding: gzip` o magic bytes `\x1f\x8b` capturando `(OSError, EOFError, zlib.error)`, manejo limpio de `204 No Content` / cuerpos vacíos sin `JSONDecodeError`, y tolerancia a respuestas no JSON.
   - **Eliminación del cuello de botella de latencia (causa raíz de timeouts en móvil):** Paralelización de las subconsultas `queue` (`/me/player/queue`), `lyrics` (LRCLIB) e `is_liked` (`/me/tracks/contains`) en `get_spotify_status()` mediante `ThreadPoolExecutor(max_workers=3)` con aislamiento estricto `try/except`, degradación limpia a `is_liked: null` (en `403` por scopes antiguos), `queue: []` y `lyrics.available: false`, y timeout de cliente ampliado a `10s` en `control_client.dart`.
   - **Parseo defensivo y diagnóstico explícito:** Helpers `_safeInt` / `_safeMap` y alias `SpotifyStatusSnapshot.fromJson` en `remote_models.dart` (inmune a `double`, strings numéricos o campos nulos), y mensajes diagnósticos exactos (código HTTP o `error_code` + `message` del Host) en `spotify_screen.dart`.
2. **Nuevo Centro de Control (`Win + A`) en Energía & Sistema (`quick_settings.py`, `commands.py`, `dispatcher.py`, `quick_settings_screen.dart`, `deck_system_grid.dart`):**
   - **Host Python/Windows sin `shell=True` ni `os.system()`:** Nuevos comandos `QUICK_SETTINGS_STATUS` y `QUICK_SETTINGS_SET` con lista blanca cerrada Pydantic (`bluetooth`, `wifi`, `brightness`, `night_light`), brillo nativo dual (WMI en portátiles + DDC/CI `dxva2.dll` 64-bit en monitores externos), radios Wi-Fi/Bluetooth vía WinRT (`Windows.Devices.Radios`) + SSID con `netsh.exe` resuelto desde `System32`, Luz Nocturna mediante `winreg` (HKCU CloudStore `bluelightreductionstate`), y resumen de volumen/dispositivo de salida.
   - **Cliente Móvil Flutter:** Nuevo botón **Centro de Control** dentro de **Energía & Sistema** abriendo `QuickSettingsScreen` (`AppPageRoute`), cuadrícula responsive estilo `Win + A` (2 cols vertical / 3 cols horizontal), diálogo de confirmación de seguridad antes de apagar Wi-Fi, slider de brillo ergonómico en zona del pulgar con debounce de `80ms`, y estados deshabilitados limpios cuando el hardware no está disponible.
3. **Activación de TLS Real (`wss://` / `https://`) con Certificate Pinning Estricto (`tls_pinning.py`, `device_store.py`, `server.py`, `main.py`, `gui.py`, `certificate_pinning.dart`, `control_client.dart`, `pairing_client.dart`, `saved_hosts_service.dart`, `hosts_manager_screen.dart`):**
   - **Host:** Generación y validación automática de certificado X.509 autofirmado con SANs para `localhost`, `127.0.0.1`, IP Tailscale e IPs LAN locales (`collect_host_san_ips`). Clave privada persistida cifrada con Windows DPAPI (`host_tls_key.dat`), materializada únicamente en tiempo de ejecución en archivo con ACLs restrictivas (`prepare_uvicorn_ssl_files`) y sobreescrita con ceros + eliminada al detener/cerrar (`cleanup_uvicorn_ssl_key` + `atexit`). Uvicorn sirve `https://` y `wss://` por defecto en `gui.py` y `main.py`, con indicador **TLS Activo (WSS • SHA-256)** en la GUI y huella sincronizada con el QR.
   - **Móvil:** `RemoteControlClient` conecta por `wss://` mediante `WebSocket.connect(..., customClient: CertificatePinningVerifier.createPinnedHttpClient(...))` + `IOWebSocketChannel`; `PairingClient` (`/pair`) y `SavedHostsService.pingHost` (`/health`) operan sobre `https://` con `IOClient` anclado por SHA-256. Si un host legado carece de `certFingerprint`, se bloquea la conexión sin bypass silencioso y se muestra un banner claro para re-emparejar vía QR.
4. **Refactor Modular de Pantallas Grandes (`apps_screen.dart`, `deck_screen.dart`):**
   - `apps_screen.dart` (antes ~2968 líneas) dividido en `mobile/lib/ui/widgets/apps/`: `favorite_apps_section.dart`, `installed_apps_tab.dart`, `processes_tab.dart`, `installed_games_tab.dart` y `add_favorite_dialog.dart`.
   - `deck_screen.dart` (antes ~1578 líneas) dividido en `mobile/lib/ui/widgets/deck/`: `deck_header.dart`, `deck_media_controls.dart`, `deck_tools_grid.dart`, `deck_system_grid.dart` y `deck_dialogs.dart` (conservando el diseño exacto en vertical y horizontal, sin mini-reproductor).

### 16.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos/ampliados:**
  - [test_spotify_controller.py](tests/test_spotify_controller.py): `gzip`, `204 No Content`, `403` en `is_liked` sin abortar `SPOTIFY_STATUS`, fallos parciales en `queue`/`LRCLIB` y diagnóstico HTTP `429`.
  - [test_quick_settings.py](tests/test_quick_settings.py): lista blanca Pydantic, roundtrip binario CloudStore de Luz Nocturna, fallback WMI→DDC/CI, estado agregado y enrutamiento `CommandDispatcher`.
  - [test_zero_trust_audit.py](tests/test_zero_trust_audit.py): SANs Tailscale/`127.0.0.1`, `prepare_uvicorn_ssl_files`, borrado con ceros `cleanup_uvicorn_ssl_key` y sincronización QR ↔ Uvicorn.
  - [pairing_test.dart](mobile/test/pairing_test.dart) y [quick_settings_and_tls_test.dart](mobile/test/quick_settings_and_tls_test.dart): emparejamiento HTTPS + rechazo sin `cert_fingerprint`, parseo defensivo `SpotifyStatusSnapshot.fromJson`, `QuickSettingsSnapshot.fromJson`, `wss://` URI y rechazo estricto de `RemoteControlClient` sin huella TLS.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19 / Contratos: **70 archivos Python y 48 archivos Dart lib OK, 31/31 comandos alineados, 0 `shell=True`, 0 `os.system()`, 0 violaciones**.
  - `pytest tests -v`: **178/178 passed**.
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **0 issues**; **12 suites en `mobile/test/`**: **67/67 passed**.
  - Modificaciones durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + AST (**70 py / 48 dart OK, 0 violaciones**), `pytest tests -v` (**178/178 passed**), `dart format --output=none` (**0 errores**), `dart analyze` (**0 issues**) y **12 suites en `mobile/test/`** (**67/67 passed**).
  - Modificaciones durante la Vuelta 2: **0 líneas**.

---

## 17. Optimización de Fondo de Pantalla (Cero Delay), Fix de Cola de Spotify Vacía y Fix de Desconexión en Touchpad

### 17.1 Cambios Implementados
1. **Fondo de Pantalla Ultra-Fluido 60–120 FPS (`wallpaper_service.dart`, `app_background.dart`, `wallpaper_settings_sheet.dart`):**
   - **Redimensionado y caché de imagen:** `ImagePicker.pickImage` acotado a `maxWidth: 1440`, `maxHeight: 1440`, `imageQuality: 88` (evitando decodificar fotos de 12–48 MP en RAM); persistencia exclusiva de la ruta local en `getApplicationDocumentsDirectory()` (cero Base64); `WallpaperConfig.computeCacheDimension` aplicado a `cacheWidth`/`cacheHeight` con `gaplessPlayback: true`.
   - **Cero lag en sliders y previsualización:** `WallpaperSettingsSheet` usa un `ValueNotifier<WallpaperConfig>` local (`_draftNotifier`) + `_isDraggingSlider` (`FilterQuality.low` durante arrastre) envuelto en `RepaintBoundary`. Mover sliders actualiza únicamente memoria (0 I/O en `onChanged`, 0 reconstrucciones de `DeckScreen`) y persiste atómicamente solo en `onChangeEnd` (`WallpaperController.applyConfig`).
   - **Aislamiento de renderizado y desenfoque GPU:** `AppBackground` cachea la verificación de existencia de archivo (sin `File.existsSync()` por frame), pasa `RepaintBoundary(child: child)` como hijo estático de `ValueListenableBuilder`, aísla la capa del fondo en su propio `RepaintBoundary` independiente del contenido desplazable y **no monta filtro de desenfoque cuando `blurSigma < 0.5`** (y usa `ImageFiltered` cacheado en GPU dentro del `RepaintBoundary` cuando `blurSigma >= 0.5`).
2. **Diagnóstico y Reparación de Cola de Spotify Vacía (`spotify_controller.py`, `spotify_screen.dart`):**
   - **Eliminación de rate-limit 429 en `/me/player/queue`:** Añadida caché TTL inteligente de `12s` (`QUEUE_CACHE_TTL_SECONDS`) únicamente para respuestas exitosas con elementos reales, invalidada inmediatamente al cambiar pista o ejecutar `next`/`previous`/`toggle_shuffle`/`cycle_repeat`.
   - **Nunca cachear fallos como cola vacía:** Si `/me/player/queue` devuelve timeout, `429`, `403`, `5xx` o `0` elementos teniendo pista activa, **no se guarda `[]` en caché** (reintentando en el siguiente poll) y se emite log diagnóstico seguro sin tokens.
   - Timeout ampliado a `5.5s` (`fut_queue.result(timeout=6.0)`), soporte ampliado en `parse_spotify_queue` (listas directas, envoltorios `{"track": ...}` y `{"item": ...}`, pistas sin carátula/artista) y espera de `350ms` tras `next`/`previous` antes de refrescar en `spotify_screen.dart`.
3. **Blindaje contra Desconexión en el Touchpad (`server.py`, `input_remote.py`, `control_client.dart`, `input_pad_screen.dart`):**
   - **Cuota dedicada de puntero sin falsos baneos:** Nuevo `pointer_rate_limiter` (`320 req/s`, burst `500`) exclusivo para `MOUSE_MOVE_RELATIVE` y `MOUSE_SCROLL` (manteniendo verificación Ed25519 + anti-replay intacta y límites estrictos en el resto de comandos). `rate_limiter.record_failure(...)` ahora penaliza únicamente violaciones de seguridad/protocolo (`UNTRUSTED_DEVICE`, `INVALID_SIGNATURE`, `REPLAY_ATTACK`, `CLOCK_SKEW`, `MALFORMED_PAYLOAD`, `INVALID_ENVELOPE`), evitando baneos IP de 5 minutos y cierres `1008` por errores Win32 transitorios (`EXECUTION_ERROR`).
   - **Defensas en `input_remote.py`:** `_safe_clamped_int` tolera `0`, `None`, floats y `NaN`/`Inf` sin lanzar excepciones no capturadas; deltas cero actúan como no-op limpio.
   - **Transporte y UX móvil:** `control_client.dart` añade guarda `dropIfInFlight` en `sendStreamPacket`, doble verificación de socket conectado antes y después de firmar, y supresión de deltas cero. `input_pad_screen.dart` escucha `stateStream`, muestra indicador en vivo en la AppBar y barra no intrusiva de reconexión ante micro-caídas en `wss://`.

### 17.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_spotify_controller.py](tests/test_spotify_controller.py): fallo `429` de `/me/player/queue` no cachea vacío y el siguiente poll recupera la cola, reutilización TTL, invalidación al pulsar `next` y parseo de listas/envoltorios `item`.
  - [test_realtime_performance.py](tests/test_realtime_performance.py): ráfaga de 260 eventos Touchpad sin desconexión, 5 `InputRemoteError` transitorios sin ban IP y deltas límite (`0`, `None`, `float`, `NaN`, `Inf`).
  - [brand_wallpaper_discord_test.dart](mobile/test/brand_wallpaper_discord_test.dart) y [quick_settings_and_tls_test.dart](mobile/test/quick_settings_and_tls_test.dart): umbral `hasActiveBlur` (`>= 0.5`), `computeCacheDimension` acotado a `1440px`, parseo de cola Spotify y preservación de cola tras `copyWith` optimista.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19 / Contratos: **70 archivos Python y 48 Dart lib OK** (`0` `shell=True`, `0` `os.system()`, `0` violaciones, `31/31` comandos mapeados).
  - `pytest tests -v`: **180/180 passed**.
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **No issues found!**; **12 suites en `mobile/test/`**: **69/69 passed**.
  - Modificaciones durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + AST (**70 py / 48 dart OK, 0 violaciones**), `pytest tests -v` (**180/180 passed**), `dart format --output=none` (**0 errores**), `dart analyze` (**No issues found!**) y **12 suites en `mobile/test/`** (**69/69 passed**).
  - Modificaciones durante la Vuelta 2: **0 líneas**.

---

## 18. Compartir Pantalla (Go Live) y Configuración de Transmisión en Discord (Host + Mobile)

### 18.1 Cambios Implementados
1. **Host Python / Windows (`discord_rpc.py`, `commands.py`, `dispatcher.py`, `gui.py`):**
   - **Contratos Zero-Trust (`commands.py`, `dispatcher.py`):** Ampliación de `AllowedDiscordAction` y `DiscordActionPayload` (manteniendo `extra="forbid"` y listas blancas cerradas) con:
     - `toggle_stream` (opcional `target_pid` y/o `window_title` sin caracteres de control): si se especifica ventana/app destino, la localiza y trae al frente de forma segura mediante Win32 (`ShowWindow(SW_RESTORE)` + `SetForegroundWindow`), espera `120ms` y emite el atajo Go Live configurado mediante `SendInput` con ScanCodes reales (`_send_raw_hotkey_win32`, `0` `shell=True`). Si no se indica destino, dispara el atajo sobre la ventana activa actual.
     - `focus_discord`: restaura y enfoca la ventana principal de Discord en primer plano (`focus_discord_window`).
     - `set_stream_config`: valida y persiste atómicamente con ACLs restrictivas en `discord_stream_config.json` (preferencias no secretas): `stream_hotkey` contra lista blanca cerrada (`ctrl`/`shift`/`alt` + `f1..f12`/`a..z`/`0..9`, por defecto `ctrl+shift+f9`), `preferred_quality` (`720p` | `1080p` | `source`), `preferred_fps` (`15` | `30` | `60`) y `stream_audio` (`bool`).
     - `toggle_noise_suppression` y `toggle_echo_cancellation`: alternan en vivo `noise_suppression` y `echo_cancellation` mediante Discord RPC `SET_VOICE_SETTINGS`.
   - **Estado enriquecido en `DISCORD_STATUS`:** Incluye `stream_config`, `stream_windows` (lista compacta de ventanas de usuario visibles filtrando tool windows, sistema y Discord/SecureDeck), `noise_suppression` y `echo_cancellation`.
   - **Host GUI (`host/ui/gui.py`):** El modal **Configuración de Discord RPC (DPAPI)** añade el campo editable **Atajo de Go Live (Alternar transmisión)** pre-rellenado con el valor persistido (`ctrl+shift+f9` por defecto) y nota guía para sincronizarlo con *Discord → Ajustes → Atajos de teclado → Alternar transmisión*.
2. **Cliente Móvil Flutter / Dart (`remote_models.dart`, `control_client.dart`, `discord_screen.dart`, `discord_stream_sheet.dart`):**
   - **Modelos y cliente (`remote_models.dart`, `control_client.dart`):** Nuevos modelos `DiscordStreamConfig` y `DiscordStreamWindow`, integración en `DiscordStatusSnapshot` (incluyendo `noiseSuppression` y `echoCancellation`) y soporte completo de parámetros opcionales en `sendDiscordAction`.
   - **Tarjeta "Compartir Pantalla (Go Live)" (`discord_screen.dart`):** Visible y limpia en vertical y horizontal, con selector rápido de fuente (`Ventana activa actual` + `stream_windows`), botón principal **Compartir / Detener** con feedback háptico e indicador visual, y botón **Configurar**.
   - **Panel de Configuración de Transmisión (`discord_stream_sheet.dart`):** Bottom sheet con selección de calidad (`720p`, `1080p`, `Fuente`), FPS (`15`, `30`, `60`), switch de audio de aplicación, presets seguros + editor de atajo Go Live (`set_stream_config`), controles directos de audio en directo (**Supresión ruido**, **Cancel. eco**, **Micro**), botón **Abrir ventana de Discord en PC** (`focus_discord`) y nota explicativa del atajo nativo.

### 18.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos/actualizados:**
  - [test_discord_rpc.py](tests/test_discord_rpc.py): validación estricta de `validate_and_parse_stream_hotkey`, persistencia `set_stream_config` + rechazos Pydantic (`extra="forbid"`, calidad/FPS/atajo inválidos), orden exacto `focus → sleep(0.12) → SendInput` en `toggle_stream`, `focus_discord`, `stream_config`/`stream_windows` en `DISCORD_STATUS`, toggles RPC `noise_suppression`/`echo_cancellation` y verificación de 4 campos `Entry` en `TestDiscordGuiModal`.
  - [test_protocol.py](tests/test_protocol.py): endurecimiento determinista de `test_tampered_signature` evitando colisión 1/64 cuando la firma aleatoria comenzaba por `'A'`.
  - [brand_wallpaper_discord_test.dart](mobile/test/brand_wallpaper_discord_test.dart): parseo de `stream_config`, `stream_windows`, `noise_suppression`, `echo_cancellation`, defaults seguros y `allowedActions`.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19: **70 archivos Python y 49 archivos Dart lib OK** (`0` `shell=True`, `0` `os.system()`, `0` `.withValues(`, `0` `WidgetStateProperty`, `0` `MaterialPageRoute(`, `0` `// TODO`).
  - `pytest tests -v`: **184/184 passed**.
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **No issues found!**; **12 suites en `mobile/test/`**: **70/70 passed**.
  - Modificaciones durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + AST (**70 py / 49 dart OK, 0 violaciones**), `pytest tests -v` (**184/184 passed**), `dart format --output=none` (**0 errores**), `dart analyze` (**No issues found!**) y **12 suites en `mobile/test/`** (**70/70 passed**).
  - Modificaciones durante la Vuelta 2: **0 líneas**.

---

## 19. Sistema de Auto-Actualización In-App Real (GitHub Releases + Firma Release Verificada)

### 19.1 Cambios Implementados
1. **Firma Release Verificada y Bloqueo contra Debug Accidental (`.github/workflows/build_apk.yml`, `mobile/android/app/build.gradle`):**
   - **Pre-validación estricta en CI:** Si los 4 secrets (`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`) están definidos, se decodifica el keystore en `${RUNNER_TEMP}`, se verifica con `keytool -list` antes de compilar y se exporta `RELEASE_SIGNING_REQUIRED=true`. Si falta parcialmente alguno de los 4 secrets, el workflow aborta con error explícito; si los 4 están ausentes (ej. forks sin secrets), conserva fallback limpio a `debug`.
   - **Endurecimiento en `build.gradle`:** Limpieza segura de saltos `\r\n` en secrets, `v1SigningEnabled true` / `v2SigningEnabled true` en `signingConfigs.release`, y `GradleException` inmediata si `RELEASE_SIGNING_REQUIRED=true` y no está lista la firma Release (impidiendo caer silenciosamente en `signingConfigs.debug`).
   - **Verificación post-build con `apksigner` / `keytool`:** Se inspecciona el certificado real del APK compilado e imprime en el log de CI. Si `RELEASE_SIGNING_REQUIRED=true` y aparece `Android Debug` o falta `CN=SecureDeck`, el job falla explícitamente para no publicar nunca un APK incompatible.
   - **Versionado estrictamente creciente:** `--build-name=1.0.${{ github.run_number }}` y `--build-number=${{ github.run_number }}`.
2. **Publicación Automática en GitHub Releases (`.github/workflows/build_apk.yml`):**
   - Cada push a `main` renombra el APK verificado a `SecureDeck-v1.0.${{ github.run_number }}.apk`, sube el artefacto y publica/actualiza la GitHub Release con tag `v1.0.${{ github.run_number }}`, `make_latest: 'true'` y el `.apk` adjunto como asset descargable.
3. **Auto-Actualizador In-App Reparado (`updater_service.dart`, `flutter_updater_adapter.dart`, `deck_dialogs.dart`, `MainActivity.kt`, `AndroidManifest.xml`, `file_paths.xml`):**
   - **Comparación numérica completa (`version` + `buildNumber`):** `UpdaterService.checkForUpdate()` consulta `https://api.github.com/repos/Fusing14/RemoteControler/releases/latest`, prioriza assets `SecureDeck-*.apk` (con fallback a `app-release.apk` y cualquier `.apk` HTTPS) y compara tanto SemVer numérico (`1.0.10 > 1.0.9`) como `buildNumber` contra `v1.0.X` → build `X` (`v1.0.45` > `buildNumber: 44`, evitando bucles cuando ya está en `45`).
   - **Descarga segura en caché + validación APK + `FileProvider`:** Descarga en streaming al directorio temporal/caché de la app (`path_provider.getTemporaryDirectory()` → `context.cacheDir`, cubierto directamente por `file_paths.xml`), valida cabecera PKZIP (`PK\x03\x04`) y abre el instalador nativo Android con `FileProvider` (`${applicationId}.fileprovider` + `REQUEST_INSTALL_PACKAGES`).
   - **UX de permisos y red sin re-descargas:** Mensajes claros ante red caída, HTTP `404`/`403`/`429` o permiso faltante de *"Instalar aplicaciones desconocidas"*, con botones directos **"Abrir Ajustes"** (`openInstallPermissionSettings` en `MainActivity.kt`) y **"Reintentar instalación"** reutilizando el APK ya descargado en caché.

### 19.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos/ampliados:**
  - [updater_test.dart](mobile/test/updater_test.dart) (**13 tests**): comparación numérica `1.0.9` vs `1.0.10`, `v1.0.45` vs `buildNumber: 44` (y no-bucle en `45`/`46`), priorización `SecureDeck-v1.0.45.apk`, error claro en HTTP `404`, flujo completo streaming PKZIP → `PERMISSION_REQUIRED` → `openInstallPermissionSettings` → `retryInstallLastDownloadedApk` y rechazo de descargas HTML corruptas.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - Auditoría YAML/XML/Gradle/Flutter 3.19: **`build_apk.yml`, `build.gradle`, `AndroidManifest.xml`, `file_paths.xml` y 49 archivos Dart lib OK** (`0` violaciones).
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **No issues found!**; **12 suites en `mobile/test/`**: **74/74 passed**.
  - Modificaciones durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: auditoría YAML/XML/Gradle/Dart (**0 violaciones**), `dart format --output=none` (**0 errores**), `dart analyze` (**No issues found!**) y **12 suites en `mobile/test/`** (**74/74 passed**).
  - Modificaciones durante la Vuelta 2: **0 líneas**.


---

## 20. Auditoría Integral de Seguridad Zero-Trust + Blindaje Total de Actualizaciones OTA (SHA-256)

### 20.1 TAREA 1 (Prioridad Máxima): Blindaje Zero-Trust del Sistema de Actualizaciones OTA
1. **CI/CD y Releases Herméticas (`.github/workflows/build_apk.yml` + `mobile/android/app/build.gradle`):**
   - **Fallo explícito ante ausencia de secrets o firma debug:** Eliminado el fallback silencioso a debug cuando faltan los 4 secrets (`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`). El workflow lista los secrets faltantes y aborta de inmediato (`exit 1`), exige siempre `RELEASE_SIGNING_REQUIRED=true` y verifica el certificado post-build con `apksigner verify --verbose --print-certs` (con fallback a `keytool`) rechazando incondicionalmente cualquier APK firmado con `Android Debug` o sin `CN=SecureDeck`.
   - **Endurecimiento en `build.gradle`:** Rechaza con `GradleException` tanto si `RELEASE_SIGNING_REQUIRED=true`, si hay configuración parcial de firma, o si se ejecuta un build `release` en entorno CI sin las 4 credenciales válidas.
   - **Generación y publicación automática de `.sha256`:** Genera `SecureDeck-v1.0.${{ github.run_number }}.apk.sha256` en formato estándar `<hash>  <filename>`, se auto-verifica con `sha256sum -c` y regex `^[0-9a-f]{64}  <filename>$`, y se sube junto al APK tanto en `actions/upload-artifact@v4` como en la **GitHub Release** (`make_latest: 'true'`).
   - **Análisis estático en CI:** Incorporado paso `flutter analyze --no-fatal-infos` antes de `flutter test`.
2. **Integridad, Whitelist HTTPS, Anti-Downgrade y `FileProvider` en el Cliente Móvil (`updater_service.dart`, `flutter_updater_adapter.dart`, `deck_dialogs.dart`, `deck_screen.dart`, `main.dart`, `MainActivity.kt`, `AndroidManifest.xml`, `file_paths.xml`, `network_security_config.xml`):**
   - **Whitelist estricta de dominios HTTPS con validación por salto en redirecciones:** `UpdaterService.isTrustedOtaUri()` y `_sendValidatedGet()` (`followRedirects = false`) restringen las URLs iniciales exclusivamente a `https://api.github.com`, `https://github.com` y `https://objects.githubusercontent.com` (y redirecciones HTTPS oficiales a `objects.githubusercontent.com` / `release-assets.githubusercontent.com`), rechazando `http://`, puertos no 443, `userInfo` y cualquier host externo.
   - **Verificación SHA-256 obligatoria en tiempo constante:** Descarga el asset `.sha256` de la Release (`_fetchExpectedSha256` + `parseSha256Checksum`), descarga el APK en streaming a `securedeck_update.apk.part`, valida que no esté truncado y tenga cabecera `PK\x03\x04`, calcula el SHA-256 del archivo en disco mediante `Sha256().newHashSink()` y compara con `CertificatePinningVerifier.constantTimeEquals`. Ante cualquier fallo o discrepancia elimina el archivo de inmediato y aborta sin invocar `FileProvider`. `retryInstallLastDownloadedApk()` revalida el SHA-256 en disco contra TOCTOU antes de reintentar.
   - **Anti-downgrade estricto:** Impide tanto la notificación (`checkForUpdate`) como el inicio de descarga o reintento (`startOtaUpdate` / `retryInstallLastDownloadedApk`) cuando el `buildNumber` remoto es `<=` al instalado.
   - **Limpieza automática de caché OTA:** `cleanupStaleApkCache()` elimina `.apk`, `.apk.part` y `.apk.tmp` obsoletos al iniciar la app (`main.dart` y `DeckScreen.initState`) y antes de cada nueva descarga.
   - **Blindaje nativo Android 10–15:** Eliminado `filepaths.xml` duplicado e inseguro; restringido `file_paths.xml` únicamente a `<cache-path name="ota_cache" path="." />`; endurecido `MainActivity.kt` exigiendo ruta canónica estricta dentro de `cacheDir + File.separator`, extensión `.apk`, validación nativa de cabecera `PK\x03\x04` y captura de `SecurityException` en notificaciones Android 13–15; añadido `<queries>` de `application/vnd.android.package-archive` en `AndroidManifest.xml`; reforzado `network_security_config.xml` con `<certificates src="system" />` para los dominios OTA; y corregida en `deck_dialogs.dart` la carrera del auto-cierre de diálogo cuando se solicita permiso de instalación.

### 20.2 TAREA 2: Auditoría de Seguridad Zero-Trust (Host + Mobile)
- **Host Python (`host/`):**
  - Auditoría AST completa sobre los 52 módulos de `host/`: **`0` usos de `shell=True`, `0` `os.system()`, `0` `os.popen()`, `0` `eval()`, `0` `exec()`**.
  - Verificados los 31 contratos Pydantic en `commands.py` + `SignedEnvelope`: todos con `ConfigDict(extra="forbid", frozen=True)` y listas blancas cerradas. Añadido `ConfigDict(extra="forbid")` a `PairRequestBody` en `host/transport/server.py`.
  - **Hallazgo crítico corregido en `host/transport/server.py`:** `SECURITY_FAILURE_CODES` contenía `"REPLAY_ATTACK"` y `"MALFORMED_PAYLOAD"`, pero `CommandDispatcher.dispatch_safe()` emite `"REPLAY_DETECTED"` y `"INVALID_PAYLOAD"`. Añadidos ambos códigos a `SECURITY_FAILURE_CODES` para garantizar contabilización de strikes y bloqueo ante ataques de repetición o payloads inválidos, manteniendo `pointer_rate_limiter` dedicado para `MOUSE_MOVE_RELATIVE`/`MOUSE_SCROLL` bajo verificación completa Ed25519 + Anti-Replay.
  - **Redacción de logs ampliada (`host/core/audit/logger.py`):** Añadidos explícitamente `discord_token`, `discord_access_token`, `discord_refresh_token`, `discord_client_secret` y `oauth_token` a `SENSITIVE_FIELD_NAMES`, `_SECRET_PATTERNS` y `redact_sensitive_dict`.
- **Cliente Móvil (`mobile/lib/`):**
  - Confirmados intactos el Certificate Pinning SHA-256 en tiempo constante (`certificate_pinning.dart`, `control_client.dart`, `pairing_client.dart`), transporte exclusivo `wss://`/`https://` y almacenamiento de claves Ed25519 en Hardware Keystore/Keychain (`secure_storage_adapter.dart`, `key_manager.dart`).

### 20.3 TAREA 3: Auditoría de Salud General de Módulos Recientes
1. **Fondo de pantalla (`wallpaper_service.dart`, `app_background.dart`, `wallpaper_settings_sheet.dart`):** Sin regresiones; 0 I/O en `onChanged`, persistencia atómica solo en `onChangeEnd`, `RepaintBoundary` aislado, `cacheWidth`/`cacheHeight` acotados a `1440px`, blur omitido cuando `< 0.5` y disposición limpia de `ValueNotifier`.
2. **Spotify (`spotify_controller.py`, `spotify_screen.dart`):** Sin regresiones; caché TTL de cola únicamente para respuestas válidas no vacías (nunca cachea `[]` tras `429`/`403`/`5xx`/timeout), botón Me gusta con estado optimista y sincronización real, letras `lrclib.net` cacheadas por `track_id` y limpieza de timers/controladores en `dispose()`.
3. **Touchpad (`input_remote.py`, `control_client.dart`, `input_pad_screen.dart`):** Sin regresiones; bucket dedicado `320 req/s` (`burst 500`), `_safe_clamped_int` inmune a `0`/`None`/`NaN`/`Inf`, `dropIfInFlight` en micro-movimientos sin perder clics, reconexión no intrusiva y sin desconexiones `1008` bajo ráfaga de 100 Hz.
4. **Discord (`discord_rpc.py`, `discord_screen.dart`, `discord_stream_sheet.dart`):** Sin regresiones; Go Live `toggle_stream`, `set_stream_config`, `focus_discord`, toggles RPC `noise_suppression`/`echo_cancellation`/`toggle_mute` y ciclo de vida limpio.

### 20.4 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos/ampliados:**
  - [updater_test.dart](mobile/test/updater_test.dart) (**18 tests**): whitelist HTTPS estricta y rechazo de redirecciones maliciosas, flujo completo con verificación SHA-256 correcta (incluyendo redirect a `objects.githubusercontent.com`, limpieza de caché previa, `PERMISSION_REQUIRED` y revalidación anti-TOCTOU en reintento), rechazo por SHA-256 inválido con borrado inmediato del archivo y `0` llamadas a `FileProvider`, y protección anti-downgrade estricta (`buildNumber` igual o inferior bloqueado antes de tocar la red).
  - [test_zero_trust_audit.py](tests/test_zero_trust_audit.py) (**+2 tests**): validación automática de `extra="forbid"` en los 31 esquemas Pydantic + `PairRequestBody`, y verificación de redacción de tokens Spotify/Discord/claves privadas.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19 / XML / Workflow: **70/70 Python OK, 49 Dart lib OK, 0 violaciones** (`0` `shell=True`, `0` `os.system()`, `0` `eval()`, `0` `exec()`, `0` `.withValues(`, `0` `WidgetStateProperty`, `0` `MaterialPageRoute(`, `0` `// TODO`).
  - `pytest tests`: **186/186 passed**.
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **No issues found!**; **12 suites en `mobile/test/`**: **79/79 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST/Flutter 3.19/XML/Workflow (**70 py / 49 dart OK, 0 violaciones**), `pytest tests` (**186/186 passed**), `dart format --output=none lib test` (**0 errores**), `dart analyze` (**No issues found!**) y **12 suites en `mobile/test/`** (**79/79 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 21. Estabilización de Compartir Pantalla (Go Live) en Discord y Aislamiento Total UI/RPC

### 21.1 Cambios Implementados
1. **Blindaje de la UI de Discord en Móvil (`remote_models.dart`, `discord_screen.dart`, `discord_stream_sheet.dart`):**
   - **Deduplicación estricta por PID y selección resiliente:** Añadidos `DiscordStreamWindow.deduplicateByPid()` y `DiscordStreamWindow.resolveValidSelection()` invocados automáticamente en `DiscordStatusSnapshot.fromMap`, `_fetchStatus()` y `_buildScreenShareCard()`. Si llegan PIDs duplicados/inválidos o la ventana seleccionada se cierra entre polls, la selección regresa limpiamente a `null` (*"Ventana activa actual"*) sin romper el árbol de widgets.
   - **Aislamiento de estado (`_isStreamBusy`) y flujo dedicado (`_sendStreamAction`):** Las acciones de Go Live (`toggle_stream`, `set_stream_config`, `focus_discord`) utilizan su propio flag `_isStreamBusy` con `try / finally` (al igual que `_isSaving` y `_isRunningQuickAction` en `discord_stream_sheet.dart`), sin tocar `_isSendingAction`, sin pausar el polling de voz y sin revertir `DiscordStatusSnapshot`. Pulsar **Compartir** o **Configurar** jamás bloquea ni deshabilita **Mutear**, **Ensordecer**, **Colgar** ni el estado del canal.
   - **Feedback inmediato y transparente:** Muestra un `SnackBar` breve con el resultado exacto devuelto por el Host (por ejemplo, `"Atajo CTRL+SHIFT+F9 enviado a [Ventana]"` o el motivo exacto si Discord está cerrado, fuera de canal de voz o si falló).
2. **Reparación de `toggle_stream` y Aislamiento de RPC en Host (`host/engine/handlers/discord_rpc.py`):**
   - **Envío fiable del atajo Go Live (`_send_raw_hotkey_win32`):** Separado en dos lotes `SendInput` con `wVk` + `wScan` (`MapVirtualKeyW`): `KEY_DOWN` completo → pausa de `35ms` (`HOTKEY_HOLD_SECONDS`) para que Windows y el hook global de Discord registren el acorde → liberación garantizada `KEY_UP` en **orden inverso** dentro de `try / finally` para que `Ctrl`, `Shift` o `Alt` nunca queden pulsados.
   - **Enfoque seguro de ventana destino (`_bring_window_to_foreground_win32`):** Usa `AllowSetForegroundWindow(ASFW_ANY)` + `ShowWindow(SW_RESTORE)` si está minimizada + `BringWindowToTop` + `SetForegroundWindow` sin colgar hilos.
   - **Cero contención con Discord RPC y aislamiento de `DISCORD_STATUS`:** `toggle_stream`, `focus_discord` y `list_streamable_windows` nunca adquieren `_rpc_client._lock` (las comprobaciones de voz usan instantáneas sin bloqueo `rpc_connected_snapshot` / `in_voice_channel_snapshot`). `list_streamable_windows()` incorpora caché corta TTL de `2.5s`, deduplicación estricta por `pid` y doble guarda `try / except` devolviendo `[]` en caso de fallo Win32 sin romper nunca `DISCORD_STATUS`.
   - **Respuestas controladas sin excepciones:** Si Discord está cerrado, fuera de canal de voz o la ventana destino se cerró, `toggle_stream` retorna un resultado estructurado (`ok: False`, `stream_triggered: False`, `message` claro) sin lanzar excepciones.

### 21.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_discord_rpc.py](tests/test_discord_rpc.py) (**+3 tests**): liberación garantizada en orden inverso de `_send_raw_hotkey_win32` (incluso ante excepción durante la pausa), aislamiento de fallo en `list_streamable_windows` dentro de `DISCORD_STATUS`, y comportamiento no bloqueante/sin excepciones de `toggle_stream` cuando Discord está cerrado, fuera de voz o con `_rpc_client._lock` ocupado por otro hilo.
  - [brand_wallpaper_discord_test.dart](mobile/test/brand_wallpaper_discord_test.dart) (**+1 test**): deduplicación de `stream_windows` por PID y resolución segura de `resolveValidSelection` ante ventanas cambiantes o listas vacías.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19: **70/70 Python OK, 49 Dart lib OK, 0 violaciones** (`0` `shell=True`, `0` `os.system()`, `0` `.withValues(`, `0` `WidgetStateProperty`, `0` `MaterialPageRoute(`, `0` `// TODO`).
  - `pytest tests`: **189/189 passed**.
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **No issues found!**; **12 suites en `mobile/test/`**: **80/80 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST/Flutter 3.19 (**70 py / 49 dart OK, 0 violaciones**), `pytest tests` (**189/189 passed**), `dart format --output=none lib test` (**0 errores**), `dart analyze` (**No issues found!**) y **12 suites en `mobile/test/`** (**80/80 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 22. Blindaje de Arranque TLS, Auto-Recuperación de Certificados y Detección Resiliente de Tailscale (Host)

### 22.1 Cambios Implementados
1. **Validación Previa y Auto-Recuperación Atómica de Certificados TLS (`host/core/security/tls_pinning.py`, `host/core/security/path_security.py`, `host/core/storage/device_store.py`):**
   - **Validación criptográfica integral (`validate_tls_cert_and_key_bytes` + `verify_ssl_context_loads`):** Antes de arrancar Uvicorn verifica que tanto `host_tls_cert.pem` como la clave privada descifrada desde DPAPI existen, no están vacíos, están vigentes (no caducados), **coinciden criptográficamente en clave pública** (`hmac.compare_digest` sobre SPKI DER), cubren las IPs SAN actuales y cargan correctamente en un `ssl.SSLContext` (`TLS >= 1.2`) mediante `load_cert_chain`.
   - **Respaldo y regeneración atómica con ACLs seguras:** Si el certificado está corrupto, truncado, expirado, desajustado o falla `load_cert_chain`, respalda el certificado dañado (`host_tls_cert.pem.corrupt.bak`), sobrescribe/limpia la clave DPAPI dañada y regenera atómicamente (`tmp + fsync + os.replace`) aplicando `enforce_restrictive_acls` con `USERDOMAIN\USERNAME` (con fallback a `USERNAME`, `SYSTEM` y `Administradores`) para evitar bloqueos de permisos al alternar entre sesión elevada y usuario estándar.
   - **Eliminación de import circular:** Desacoplado el import de `tls_pinning` dentro de `TrustedDeviceStore` para permitir importar `tls_pinning` en cualquier orden.
2. **Clasificación Precisa de Errores y Verificación de Puerto (`host/transport/network_utils.py`, `host/transport/server.py`, `host/main.py`, `host/core/audit/logger.py`):**
   - Añadidos `resolve_server_bind_ip`, `check_port_available` (usando `SO_EXCLUSIVEADDRUSE` en Windows para detectar fielmente instancias en el mismo puerto), `classify_startup_error` (`StartupErrorKind`: `PORT_IN_USE`, `TAILSCALE_DISCONNECTED`, `TLS_ERROR`, `NETWORK_ERROR`) y `prepare_tls_server_startup`.
   - Eliminado el fallback silencioso a `127.0.0.1` en modo Tailscale Zero-Trust (que provocaba `SecurityConfigurationError` disfrazado de `"Error TLS al iniciar"`).
   - Añadido `private_key` a la expresión regular de redacción sin comillas en `host/core/audit/logger.py` para garantizar cero fuga de secretos en diagnósticos.
3. **Espera Resiliente a Tailscale (3s) y Botón de Recuperación en GUI (`host/ui/gui.py`):**
   - Si Tailscale no presenta IP `100.x.x.x` al arrancar en modo Zero-Trust, la GUI entra en estado `"● Esperando a Tailscale..."` / `"Esperando red Tailscale..."` y sondea `get_tailscale_ip()` cada `3s` en un hilo auxiliar sin congelar Tkinter ni llamar métodos Tk desde hilos secundarios, iniciando el servidor `wss://` automáticamente en cuanto Tailscale levanta.
   - En el panel **Servidor y Conexión**, los errores de arranque muestran su motivo real (p. ej. `"Error TLS: Puerto 8443 ocupado"` o `"Error de permisos o certificado TLS"`) junto a un banner con el botón **"Reintentar inicio"** visible **únicamente cuando hay error de arranque**, que desaparece automáticamente al iniciar o detener limpiamente el servidor.

### 22.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_tls_startup.py](tests/test_tls_startup.py) (**10 tests**): auto-regeneración ante certificado corrupto/truncado, desajuste cert/clave, certificado expirado y fallo en `load_cert_chain`; detección real de puerto ocupado y clasificación de `EADDRINUSE`/`WinError 10048`, Tailscale desconectado y errores TLS/permisos redactados; espera + arranque automático de la GUI cuando Tailscale levanta; y visibilidad/recuperación del botón `"Reintentar inicio"` ante puerto ocupado.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust: **71/71 Python OK, 0 violaciones** (`0` `shell=True`, `0` `os.system()`, `0` `eval()`, `0` `exec()`, `0` `except: pass` en módulos TLS/red/servidor).
  - `pytest tests -v`: **199/199 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST (**71/71 OK, 0 violaciones**) y `pytest tests -v` (**199/199 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 23. Espejado de Notificaciones de Windows en Tiempo Real (Host + Flutter)

### 23.1 Cambios Implementados
1. **Captura Segura de Notificaciones Nativas de Windows (`host/engine/handlers/windows_notifications.py`):**
   - Lectura estrictamente en **solo lectura** de `%LOCALAPPDATA%\Microsoft\Windows\Notifications\wpndatabase.db` mediante URI SQLite `file:...?mode=ro` + `PRAGMA query_only = ON` + `busy_timeout` corto (`350ms`) y tolerancia total a bloqueos transitorios (`OperationalError`) o BD inexistente. Funciona incluso con **Modo Juego / Asistente de concentración** activos.
   - Parseo seguro de XML Toast (`parse_toast_xml`) compatible con `defusedxml` y bloqueo explícito de `<!DOCTYPE` / `<!ENTITY` y payloads > 64 KB (defensa anti-XXE / Billion Laughs).
   - Resolución de nombre legible de aplicación (`HandlerAssets.DisplayName` ignorando recursos indirectos `@{...}`/`ms-resource:`, atribución y mapeo limpio de AUMIDs) y conversión Windows FILETIME a timestamp Unix UTC.
   - Línea base inicial (`initialize_baseline`) al arrancar para no reenviar notificaciones históricas, deduplicación acotada por `Id`, sanitización estricta de caracteres de control y límites de longitud (`app_name <= 80`, `title <= 160`, `body <= 500`).
   - **Privacidad estricta:** el texto/contenido de las notificaciones jamás se registra en `logger.py` ni en `AuditLogger`.
2. **Push Autenticado en Tiempo Real sobre `wss://` (`host/transport/server.py`):**
   - `create_app` integra el sondeo no bloqueante (`asyncio.to_thread`) en el `lifespan` de FastAPI y emite eventos `type: "PC_NOTIFICATION"` **exclusivamente** a sesiones WebSocket autenticadas con Ed25519 y no revocadas, serializando escrituras por socket mediante `asyncio.Lock` para evitar colisiones de tramas.
3. **Protocolo, Preferencias y Cola FIFO en Móvil (`remote_models.dart`, `control_client.dart`, `notification_settings_service.dart`):**
   - Añadido el modelo `PcNotificationEvent` (`id`, `appName`, `title`, `body`, `timestamp`) con sanitización cliente de defensa en profundidad y stream broadcast `notificationStream` en `RemoteControlClient`.
   - Servicio persistente `NotificationSettingsService` (`enabled` por defecto `true`, duración estándar `8s` configurable `4–15s`, duración en cola `5s` configurable `3–10s`).
   - Gestor `PcNotificationController` con cola FIFO estricta, deduplicación por `id`, cambio automático de `8s` a `5s` en cuanto entra una segunda notificación (recalculando el tiempo restante de la actual), descarte manual inmediato y limpieza total al desactivar la preferencia.
4. **UI de Configuración y Overlay Dual Fluido (`notification_settings_sheet.dart`, `pc_notification_overlay.dart`, `standby_clock_overlay.dart`, `standby_wrapper.dart`, `deck_header.dart`, `deck_screen.dart`, `main.dart`):**
   - Nueva sección **Notificaciones** en el menú **Ajustes** de `DeckHeaderBar` que abre `NotificationSettingsSheet` (interruptor activar/desactivar, sliders de duración estándar y en cola, y botón de prueba visual).
   - `PcNotificationOverlay` montado globalmente sobre `StandbyWrapper` en dos modos:
     - **Modo Reposo (Reloj activo):** cross-fade sincronizado de `450ms` (`Curves.easeInOutCubic`) con ligera escala y desenfoque transitorio entre el reloj analógico y una ventana centrada al **80% de ancho**, `BorderRadius.circular(18)`, nombre de app arriba-izquierda y mensaje centrado verticalmente con texto alineado a la izquierda (`TextAlign.left`); descartable tocando o deslizando.
     - **Modo Activo:** banner compacto del mismo **80% de ancho** que se desliza suavemente desde arriba (`SlideTransition` + `FadeTransition`, `Curves.easeOutCubic`) bajo `SafeArea`, auto-cierre suave hacia arriba y descarte manual siguiendo el dedo hacia arriba o hacia izquierda/derecha.
   - Compatibilidad estricta con **Flutter 3.19** (`0` `.withValues(`, `0` `WidgetStateProperty`, `0` `MaterialPageRoute(`).

### 23.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_windows_notifications.py](tests/test_windows_notifications.py) (**7 tests**): parseo de XML toast estándar/adaptativo, bloqueo estricto anti-XXE/ENTITY, sanitización y límites de longitud, resolución de nombres y FILETIME, línea base sin replay histórico + deduplicación + privacidad en logs, tolerancia a BD ausente/bloqueada y push WebSocket autenticado en tiempo real.
  - [pc_notifications_test.dart](mobile/test/pc_notifications_test.dart) (**8 tests**): parseo/sanitización de `PcNotificationEvent`, stream broadcast `PC_NOTIFICATION` en `RemoteControlClient`, persistencia y acotado de `NotificationSettingsService`, cola FIFO estricta, cambio automático de `8s` a `5s` (incluyendo avance inmediato si ya superó `5s`), descarte manual y toggle activado/desactivado.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19: **73/73 Python OK, 52 Dart lib OK, 0 violaciones** (`0` `shell=True`, `0` `os.system()`, `0` `eval()`, `0` `exec()`, `0` `.withValues(`, `0` `WidgetStateProperty`, `0` `MaterialPageRoute(`, `0` `// TODO`).
  - `pytest tests -v`: **206/206 passed**.
  - `dart format --output=none lib test`: **0 errores**; `dart analyze`: **No issues found!**; **13 suites en `mobile/test/`**: **88/88 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST/Flutter 3.19 (**73 py / 52 dart OK, 0 violaciones**), `pytest tests -v` (**206/206 passed**), `dart format --output=none lib test` (**0 errores**), `dart analyze` (**No issues found!**) y **13 suites en `mobile/test/`** (**88/88 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 24. Panel Web Local Zero-Trust (`127.0.0.1`) y Bandeja del Sistema (Host)

### 24.1 Cambios Implementados
1. **Backend del Panel Web Local Zero-Trust (`host/ui/web_panel.py`):**
   - **Aislamiento total del plano de control:** `LocalWebPanelServer` enlaza estrictamente a `127.0.0.1` (`DEFAULT_WEB_PANEL_PORT = 8765` con fallback automático a puerto loopback libre), completamente independiente del servidor `wss://` de Tailscale (`HostServerController`), garantizando diagnóstico y recuperación con **Reintentar inicio** aunque Tailscale esté desconectado o falle el arranque TLS.
   - **Autenticación efímera + anti-DNS-Rebinding / anti-CSRF:** Genera un token CSPRNG (`secrets.token_urlsafe(32)`) en cada arranque. `GET /?token=...` valida en tiempo constante (`hmac.compare_digest`), emite cookie `HttpOnly; SameSite=Strict` (`sd_panel_session`) y redirige `302` a `/` limpiando el token de la URL. Middleware estricto valida IP loopback, cabecera `Host` exacta (`127.0.0.1:<puerto>` o `localhost:<puerto>`), `Origin` en métodos mutadores y cabeceras CSP (`default-src 'self'`), `X-Frame-Options: DENY` y `Cache-Control: no-store`.
   - **Endpoints protegidos:** `GET /api/status`, `POST /api/server/retry`, `POST /api/pairing/qr` (PNG base64 + expiración + huella TLS), `GET /api/devices`, `DELETE /api/devices/{device_id}` (con hot-revocation), `GET /api/config`, `POST /api/config` (`extra="forbid"`, almacenamiento cifrado DPAPI, **cero secretos en texto plano**: solo `configured: true/false`) y `GET /api/logs` (últimas 100 líneas redactadas).
2. **Interfaz Web Dark-Tech 100% Offline (`host/ui/web/index.html`, `styles.css`, `app.js`):**
   - Sin frameworks ni CDNs externos (cumple CSP `script-src 'self'` y `style-src 'self'`, renderizado seguro vía `textContent`).
   - 4 secciones claras: **Estado y Conexión** (con refresco automático cada `3s`, banner de diagnóstico TLS + botón *Reintentar inicio* y modal QR con cuenta regresiva), **Dispositivos** (listado y revocación con confirmación en línea), **Configuración** (Red/Auto-arranque, Discord RPC + Go Live, Spotify API y PIN de desbloqueo con toasts de confirmación) y **Actividad / Logs** (consola solo lectura con auto-refresco opcional de `5s`).
3. **Bandeja del Sistema de Windows e Integración CLI (`host/ui/tray.py`, `host/main.py`, `requirements.txt`):**
   - `HostTrayApplication` genera el icono SecureDeck con Pillow y expone el menú contextual `pystray` (**Abrir Panel Web**, **Reintentar servidor TLS**, **Salir**), abriendo automáticamente la URL autenticada al iniciar y degradando limpiamente si `pystray` no está disponible.
   - `host/main.py` lanza el **Panel Web Local + System Tray** por defecto, conservando `--legacy-gui` para abrir la interfaz Tkinter clásica bajo demanda. Añadido `pystray>=0.19.5` en `requirements.txt`.

### 24.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_web_panel.py](tests/test_web_panel.py) (**7 tests**): rechazo `401/403` sin sesión válida, bloqueo anti-DNS-Rebinding (`Host` externo) y anti-CSRF (`Origin` externo), flujo token efímero -> cookie `HttpOnly; SameSite=Strict` + CSP/estáticos offline, confirmación de cero fuga de secretos en `GET/POST /api/config` y logs, generación de QR PNG base64 y listado/revocación de dispositivos, icono Pillow/degradación de bandeja, y resiliencia de `/api/server/retry` con Tailscale desconectado.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust: **76/76 Python OK, 0 violaciones** (`0` `shell=True`, `0` `os.system()`, `0` `eval()`, `0` `exec()`, `0` `except: pass` en módulos nuevos, `0` `TODO`), `node --check host/ui/web/app.js`: **OK**.
  - `pytest tests -v`: **213/213 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST (**76/76 OK, 0 violaciones**), `node --check` (**OK**) y `pytest tests -v` (**213/213 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 25. Auditoría Integral de Extremo a Extremo (Seguridad Zero-Trust, OTA, Fluidez Visual UX y Estabilidad)

### 25.1 Bloque 1 — Seguridad Zero-Trust (Prioridad Máxima)
1. **Concurrencia criptográfica y redacción ampliada en logs (`host/core/audit/logger.py`):**
   - Añadido `threading.Lock` (`_write_lock`) en `AuditLogger.log_event()` para serializar actualizaciones de `_last_index`, `_last_hash` y escritura `fsync` en disco, garantizando la integridad inmutable de la cadena HMAC-SHA256 bajo hilos WebSocket y Panel Web simultáneos.
   - Ampliadas las expresiones regulares de redacción para cubrir claves privadas PEM multilínea (`-----BEGIN ... PRIVATE KEY-----`), `unlock_pin`, `credential`, `passphrase`, `host_private_key_der_hex` y `sd_panel_session`, y eliminada la captura silenciosa en `SensitiveDataRedactingFilter`.
2. **Thread-safety de la bóveda DPAPI (`host/core/storage/device_store.py`):**
   - Añadido `threading.RLock()` alrededor de `_sync_from_disk_if_modified`, `register_device`, `revoke_device`, `is_device_trusted`, `get_device_public_key` y `list_trusted_devices`, más archivo temporal único con PID + nanosegundos en `_save_to_disk()` para eliminar colisiones atómicas.
3. **Endurecimiento adicional del Panel Web Local (`host/ui/web_panel.py`):**
   - Añadido límite estricto de cuerpo HTTP (`MAX_PANEL_BODY_SIZE = 65536` → `413 Payload Too Large`), bloqueo de `Sec-Fetch-Site: cross-site` y validación de `Referer` externo cuando falta `Origin` en métodos mutadores.
   - Eliminados estilos `style=` inline en las respuestas HTML `401`/`403` para cumplir al 100% con la propia política CSP (`style-src 'self'`).
4. **Actualizador del Host con whitelist por salto (`host/core/updater.py`):**
   - Añadido `_ZeroTrustGitHubRedirectHandler` para validar cada redirección 3xx contra `ALLOWED_UPDATE_HOSTS` (incluyendo `release-assets.githubusercontent.com`) y alineados `DEFAULT_REPO_URL` / `DEFAULT_ZIP_URL` con el repositorio real (`Fusing14/RemoteControler`).
5. **Auditoría estática Zero-Trust verificada:** **0** `shell=True`, **0** `os.system()`, **0** `os.popen()`, **0** `eval()`, **0** `exec()`, **40/40** modelos Pydantic con `extra="forbid"`, y **0** `except ...: pass` silenciosos en todo `host/` (75 bloques convertidos a `logger.debug` estructurado).

### 25.2 Bloque 2 — Blindaje Total de Actualizaciones OTA
1. **CI/CD y Firma Release (`.github/workflows/build_apk.yml` + `mobile/android/app/build.gradle`):** Verificado que `flutter analyze --no-fatal-infos` y `flutter test` bloquean la compilación ante cualquier fallo, que los 4 secrets de firma Release son obligatorios sin fallback debug y que `apksigner`/`keytool` rechazan `Android Debug` o ausencia de `CN=SecureDeck`, generando y validando `.apk` + `.apk.sha256` en la GitHub Release `latest`.
2. **Instalador nativo Android 10–15 (`MainActivity.kt`):** Añadido `ClipData.newRawUri` al `Intent.ACTION_VIEW` de `FileProvider` para propagación fiable de `FLAG_GRANT_READ_URI_PERMISSION` en OEMs Android 10–15, y captura explícita de `SecurityException` sin crashes devolviendo `PERMISSION_REQUIRED` si falta permiso de fuentes desconocidas.
3. **Ciclo de vida y protección de diálogo OTA (`deck_dialogs.dart`):** Envoltorio `PopScope(canPop: hasError || needsInstallPermission)` compatible con Flutter 3.19 para impedir cierres accidentales con el botón Atrás durante descarga o verificación SHA-256, más limpieza determinista de `StreamSubscription` y `Timer` en `.whenComplete()`.

### 25.3 Bloque 3 — Fluidez Visual, UX (0 Saltos Bruscos) y Panel Web Local
1. **Transiciones suaves en toda la app móvil (`app_motion.dart` + 6 pantallas/diálogos):**
   - Añadido `showSmoothDialog<T>` (`showGeneralDialog` con `FadeTransition` + `ScaleTransition(0.95 → 1.0)` sobre `Curves.easeOutCubic` / `Curves.easeInOutCubic` respetando `MediaQuery.maybeDisableAnimationsOf`) y sustituidas las **10/10** llamadas directas a `showDialog` en `deck_dialogs.dart`, `apps_screen.dart`, `hosts_manager_screen.dart`, `quick_settings_screen.dart`, `scanner_screen.dart` y `add_favorite_dialog.dart`.
   - Corregido el orden de lectura de `textController.text` antes de `Navigator.pop` en `scanner_screen.dart`.
   - Añadidos `AnimatedSize` + `SmoothStateSwitcher` en el banner de aviso TLS (`deck_screen.dart`) y en el banner de conexión y barra de teclado (`input_pad_screen.dart`).
2. **Reloj en Modo Reposo y Notificaciones del PC (`standby_clock_overlay.dart`, `pc_notification_overlay.dart`):**
   - Corregido el corte brusco al despertar del Modo Reposo: `StandbyClockOverlay` mantiene el contenido montado hasta `AnimatedOpacity.onEnd` para completar el fundido de salida de `350ms` (`Curves.easeInOutCubic`), y aísla el `CustomPaint` del reloj y los overlays animados de notificaciones con `RepaintBoundary`.
3. **Panel Web Local 100% fluido sin parpadeos (`host/ui/web/app.js`, `styles.css`, `index.html`):**
   - Refresco de estado cada `3s` mediante diff DOM (`setText`/`setClass`) + guardas anti-solapamiento (`statusInFlight`/`logsInFlight`) + caché por firma en `/api/logs` preservando posición de scroll (**0 parpadeos**).
   - Confirmación en línea de revocación de dispositivos instantánea desde caché local con botón *Cancelar*.
   - Animaciones CSS suaves (`panelFadeIn`, `modalBackdropIn`/`modalCardIn` con `backdrop-filter`, `toastIn`/`toast-leaving`, respetando `prefers-reduced-motion`).
   - Corregido placeholder de Spotify Redirect URI en `index.html` (`http://127.0.0.1:8888/callback`) para evitar colisión con el puerto `8765` del Panel Web.

### 25.4 Bloque 4 — Reconexión Resiliente y Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
1. **Detección de sockets medio abiertos (`mobile/lib/transport/control_client.dart`):** Conteo de `_missedPongs` en el heartbeat de `15s` para detectar pérdidas silenciosas de red o suspensión del PC/móvil y disparar reconexión automática tras 2 heartbeats sin respuesta, limpiando cualquier `HttpClient` previo antes de reconectar.
2. **Tests de regresión añadidos:**
   - [test_zero_trust_audit.py](tests/test_zero_trust_audit.py) (**+2 tests**): concurrencia multihilo de la cadena HMAC de `AuditLogger` + redacción de PEM/`unlock_pin`/`sd_panel_session`, y bloqueo de redirecciones externas en `_ZeroTrustGitHubRedirectHandler`.
   - [test_web_panel.py](tests/test_web_panel.py) (**+1 test**): bloqueo de `Sec-Fetch-Site: cross-site`, `Referer` externo, cuerpos `> 64 KB` (`413`) y ausencia de estilos inline en páginas `401`/`403`.
3. **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
   - `py_compile` + auditoría AST Zero-Trust / Flutter 3.19 / XML / Workflow / Web Panel: **76/76 Python OK, 52 Dart lib OK, 13 Dart test OK, 0 violaciones** (`0` `shell=True`, `0` `os.system()`, `0` `os.popen()`, `0` `eval()`, `0` `exec()`, `0` `except: pass` en `host/`, `0` `.withValues(`, `0` `WidgetStateProperty`, `0` `MaterialPageRoute(`, `0` `showDialog(`, `0` `// TODO`).
   - `node --check host/ui/web/app.js`: **OK**.
   - `pytest tests -v`: **216/216 passed**.
   - `dart format --output=none lib test`: **0 errores (65 archivos)**; `dart analyze`: **No issues found!**; **13 suites en `mobile/test/`**: **88/88 passed**.
   - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
4. **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
   - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST/Flutter 3.19/XML/Workflow/Web (**76 py / 65 dart OK, 0 violaciones**), `node --check` (**OK**), `pytest tests -v` (**216/216 passed**), `dart format --output=none lib test` (**0 errores**), `dart analyze` (**No issues found!**) y **13 suites en `mobile/test/`** (**88/88 passed**).
   - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 26. Rotación del Certificado de Firma Android Release (`v2`) y Blindaje de `.gitignore`

- **Fecha de rotación:** `2026-12-08`
- **Motivo:** Remediación preventiva tras detección de un keystore histórico (`v1`) y contraseña de prueba en commits anteriores a `f93677e` (ya eliminados del árbol activo). Se decidió mantener el historial sin reescritura (`git push --force`) y neutralizar el riesgo mediante rotación completa de la identidad de firma Release y blindaje de exclusiones.
- **Certificado de firma Release activo (`v2`):**
  - **Formato / Algoritmo:** `PKCS12` — `RSA 4096 bits` / `SHA256withRSA` (validez `10 000` días).
  - **Alias:** `securedeck`
  - **Sujeto (DN):** `CN=SecureDeck, OU=Mobile, O=SecureDeck, C=ES`
  - **Huella pública SHA-256 del certificado:** `BD:0A:29:2C:15:51:2B:3C:3C:85:16:6C:3D:84:98:BD:E9:49:57:DC:1D:74:D2:94:01:D1:CB:8A:F7:18:33:F4`
- **Controles aplicados:**
  - Blindaje adicional de exclusiones Git en `mobile/.gitignore` (`*.jks`, `*.keystore`, `*.p12`, `*.pfx`, `key.properties`, `android/key.properties`) reforzando `.gitignore` raíz (commit `725079d`).
  - Almacenamiento del keystore `v2` exclusivamente fuera del repositorio con ACLs NTFS restringidas al usuario propietario, eliminación de la copia local obsoleta `v1` y gestión de credenciales únicamente vía GitHub Actions Secrets (cero secretos en el repositorio).
  - **Nota de migración Android:** Los dispositivos con una APK firmada con el certificado `v1` requieren una única desinstalación limpia antes de instalar la primera Release firmada con `v2`; las actualizaciones OTA posteriores con `v2` continúan siendo transparentes.


---

## 27. Botones de Autorización OAuth (Discord y Spotify) en el Panel Web Local

### 27.1 Cambios Implementados
1. **Endpoints Zero-Trust de Autorización en Segundo Plano (`host/ui/web_panel.py`):**
   - Añadido `POST /api/discord/authorize` (`HostServerController.authorize_discord` ejecutado mediante `asyncio.to_thread`): reutiliza directamente `authorize_discord_rpc()` con las credenciales cifradas en Windows DPAPI, verifica que Discord Desktop esté en ejecución, protege frente a ejecuciones concurrentes con `_discord_auth_lock`, registra auditoría `DISCORD_OAUTH_AUTHORIZED` sin tokens ni secretos y devuelve estado descriptivo (`ok`, `authorized`, `discord_running`, `username`, `message`).
   - Añadido `POST /api/spotify/authorize` (`HostServerController.authorize_spotify` ejecutado mediante `asyncio.to_thread`): reutiliza directamente `authorize_spotify_oauth2(..., open_browser=True)` abriendo el flujo oficial de Spotify y esperando el callback en `http://127.0.0.1:8888/callback` sin congelar el event loop del Panel Web, con candado `_spotify_auth_lock`, auditoría `SPOTIFY_OAUTH_AUTHORIZED` sin secretos y errores legibles si faltan Client ID / Client Secret.
   - Protegidos automáticamente por el middleware Zero-Trust existente (loopback `127.0.0.1`, cookie `HttpOnly; SameSite=Strict`, validación estricta `Host`, `Origin`, `Referer` y `Sec-Fetch-Site: cross-site`).
   - Añadido indicador booleano `oauth_authorized` (sin secretos) en `/api/status` para Discord y Spotify.
2. **Interfaz Web Local (`host/ui/web/index.html`, `host/ui/web/app.js`, `host/ui/web/styles.css`):**
   - Añadidas barras de estado OAuth2 y botones **"Autorizar / Conectar Discord"** (`#btnAuthorizeDiscord`) y **"Autorizar / Conectar Spotify"** (`#btnAuthorizeSpotify`) dentro de las tarjetas de **Discord** y **Spotify** en la pestaña **Configuración**.
   - Estado de carga visual con spinner CSS (`.btn-loading`, compatible con CSP `style-src 'self'` y `prefers-reduced-motion`), feedback inmediato mediante toast y refresco automático de `/api/config` y `/api/status` al finalizar.

### 27.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_web_panel.py](tests/test_web_panel.py) (**+1 suite integral** `test_discord_and_spotify_authorize_endpoints_zero_trust_and_flows` y cobertura en `test_unauthenticated_requests_rejected_401`): verifica rechazo `401` sin sesión, bloqueo `403` ante `Sec-Fetch-Site: cross-site`, `Origin`/`Referer`/`Host` externos, validación de credenciales faltantes y Discord cerrado, invocación mockeada de `authorize_discord_rpc` / `authorize_spotify_oauth2` con `open_browser=True`, manejo de `DiscordRpcError`/`SpotifyControllerError` y cero fuga de secretos en respuestas y logs.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust + comprobación sin estilos inline en `index.html`: **76/76 Python OK, 0 violaciones**.
  - `node --check host/ui/web/app.js`: **OK**.
  - `pytest tests -v`: **217/217 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST (**76/76 OK, 0 violaciones**), `node --check host/ui/web/app.js` (**OK**) y `pytest tests -v` (**217/217 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 28. Controles de Actualización del Host (PC) en el Panel Web Local

### 28.1 Cambios Implementados
1. **Comprobación Segura de Actualizaciones (`host/core/updater.py`):**
   - Añadido `check_for_host_update()` reutilizando `validate_https_github_url`, `_open_validated_https_stream` (`_ZeroTrustGitHubRedirectHandler` + `ALLOWED_UPDATE_HOSTS`), límite de metadatos (`512 KB`) y `_find_git_executable()`.
   - Sanitización estricta de notas de versión (`_sanitize_release_notes`: elimina etiquetas HTML y caracteres de control, acotado a texto plano de máximo `600` caracteres).
2. **Endpoints Zero-Trust de Actualización (`host/ui/web_panel.py`):**
   - Añadido `GET /api/update/check` (`HostServerController.check_host_update` vía `asyncio.to_thread`): devuelve `current_version`, `latest_version`, `update_available`, `release_notes` sanitizado y `message` sin bloquear FastAPI.
   - Añadido `POST /api/update/apply` (`HostServerController.apply_host_update` vía `asyncio.to_thread`): protegido con candado anti-concurrencia `_update_lock` (responde `409 Conflict` con `in_progress: true` si ya hay una actualización en curso), ejecuta `perform_resilient_update()`, registra eventos de auditoría HMAC (`HOST_UPDATE_STARTED`, `HOST_UPDATE_APPLIED`, `HOST_UPDATE_FAILED`) y devuelve estado claro (`restart_required`, `will_restart`, `message`).
   - Ambos endpoints protegidos por el middleware loopback Zero-Trust (`127.0.0.1`, cookie `HttpOnly; SameSite=Strict`, `Host`, `Origin`/`Referer`, `Sec-Fetch-Site: cross-site`).
3. **Tarjeta de Actualización del Host en la UI (`host/ui/web/index.html`, `host/ui/web/app.js`, `host/ui/web/styles.css`):**
   - Añadida tarjeta **Actualización del Host (PC)** (`#cardHostUpdate`) en la pestaña **Estado y Conexión** con versión local/remota, notas en texto plano (`textContent`), botón **"Comprobar actualización"** (spinner `.btn-loading` + toast) y botón destacado **"Actualizar Host ahora"** con confirmación en dos pasos (*"Actualizar Host ahora"* → *"Confirmar actualización"* / *"Cancelar"*).
   - Mantiene **0** atributos `style=` inline en HTML cumpliendo al 100% la CSP (`style-src 'self'`).

### 28.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_web_panel.py](tests/test_web_panel.py) (**+1 suite integral** `test_host_update_check_apply_concurrency_and_zero_trust` y cobertura en `test_unauthenticated_requests_rejected_401`): verifica rechazo `401` sin sesión, bloqueo `403` ante `Sec-Fetch-Site: cross-site`/`Origin`/`Referer`/`Host` externos, sanitización de `release_notes`, rechazo `UpdateSecurityError` ante host no autorizado, comprobación con/sin actualización y error controlado, aplicación mockeada con eventos `HOST_UPDATE_STARTED`/`HOST_UPDATE_APPLIED`/`HOST_UPDATE_FAILED` y bloqueo anti-concurrencia `409 Conflict`.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust + HTML sin estilos inline: **76/76 Python OK, 0 violaciones**.
  - `node --check host/ui/web/app.js`: **OK**.
  - `pytest tests -v`: **218/218 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST (**76/76 OK, 0 violaciones**), `node --check host/ui/web/app.js` (**OK**) y `pytest tests -v` (**218/218 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 29. Auditoría Real y Endurecimiento Integral de `host/core/updater.py` + Reinicio Limpio del Host

### 29.1 Causas Reales de Fallo Corregidas
1. **Ruta real de dependencias (`host/core/updater.py`):** Corregido el bug por el que `create_config_backup` y `perform_resilient_update` buscaban `host/requirements.txt` (inexistente) en lugar de `requirements.txt` en la raíz del proyecto (`_resolve_requirements_file`), ejecutando `sys.executable -m pip install -r <requirements.txt> --quiet` con lista de argumentos y `CREATE_NO_WINDOW` (sin `shell=True`).
2. **Actualización Git no destructiva (`git fetch` + árbol limpio + `git pull --ff-only`):**
   - Añadida verificación previa `git status --porcelain --untracked-files=no`: si existen cambios locales sin commitear lanza `UpdateDirtyTreeError` con mensaje claro y accionable (sin destruir cambios con `git reset --hard` ni caer silenciosamente al fallback ZIP).
   - Validación HTTPS de `origin`, variables `GIT_TERMINAL_PROMPT=0` / `GCM_INTERACTIVE=never` y `CREATE_NO_WINDOW` en Windows para evitar cuelgues o parpadeos de consola.
   - Traducción de errores a excepciones tipadas legibles (`UpdateDirtyTreeError`, `UpdateNetworkError`, `UpdateRateLimitError`, `UpdatePermissionError`).
3. **Detección de modo (`git` / `archive` / `exe`), resiliencia frente a rate limit y reemplazo `.exe` con SHA-256:**
   - Añadidos `detect_update_mode()` y fallback automático a `git ls-remote` cuando `api.github.com` devuelve HTTP 403/429 rate limit en instalaciones Git.
   - Añadido `apply_frozen_exe_update()` para ejecutables congelados en Windows: valida URL HTTPS GitHub, verifica huella SHA-256 en tiempo constante (`hmac.compare_digest`), renombra el `.exe` en uso a `.old` y aplica reemplazo atómico con rollback ante fallo.
4. **Reinicio ordenado sin `ModuleNotFoundError` ni `Address already in use` (`updater.py`, `tray.py`, `gui.py`, `web_panel.py`):**
   - Añadido `build_host_restart_command()` usando `[sys.executable, "-m", "host.main"] + argv` en modo fuente (corrigiendo el relanzamiento `[sys.executable] + sys.argv` que fallaba al arrancar desde `Iniciar_SecureDeck.bat`).
   - `HostTrayApplication` registra `schedule_restart` en `HostServerController`, cierra ordenadamente `pystray`, `LocalWebPanelServer` (`127.0.0.1`) y el servidor `wss://` antes de lanzar el nuevo proceso (idempotente, máximo una vez).
   - `GET /api/update/check` expone `update_mode` (`git` / `archive` / `exe`) y la tarjeta de **Actualización del Host** en `index.html`/`app.js` muestra el modo y estado de reinicio automático/manual con cero estilos inline.

### 29.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos/ampliados:**
  - [test_updater.py](tests/test_updater.py) (**5 suites unitarias**): detección `git`/`archive`/`exe` y `build_host_restart_command`, comprobación con/sin actualización + fallback `git ls-remote` ante HTTP 403 + `UpdateRateLimitError`/`UpdateNetworkError`, bloqueo de árbol sucio `UpdateDirtyTreeError` sin fallback ZIP, `git pull --ff-only` + `pip install -r requirements.txt` raíz sin `shell=True`, y reemplazo atómico `.exe` con verificación SHA-256.
  - [test_web_panel.py](tests/test_web_panel.py): cobertura de `update_mode`, `UpdateRateLimitError`, `UpdateDirtyTreeError` y programación de reinicio automático (`will_restart: true`) vs manual (`restart_required: true`).
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust + HTML sin estilos inline: **77/77 Python OK, 0 violaciones**.
  - `node --check host/ui/web/app.js`: **OK**.
  - `pytest tests -v`: **223/223 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST (**77/77 OK, 0 violaciones**), `node --check host/ui/web/app.js` (**OK**) y `pytest tests -v` (**223/223 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## 30. Auditoría y Reparación del Flujo OAuth (Discord y Spotify) → DPAPI → WebSocket Móvil

### 30.1 Causas Raíz Corregidas
1. **Verificación real de persistencia DPAPI (`discord_rpc.py`, `spotify_controller.py`, `web_panel.py`):**
   - Añadidos `has_discord_oauth_tokens()` y `has_spotify_oauth_tokens()` para comprobar que existe un `access_token` o `refresh_token` real y descifrable en DPAPI.
   - Tanto `authorize_discord_rpc()` / `authorize_spotify_oauth2()` como `POST /api/discord/authorize` y `POST /api/spotify/authorize` verifican la lectura real en DPAPI antes de devolver `ok: true`; si el token no se persistió o falló el intercambio, devuelven `ok: false` con motivo accionable (parseando de forma segura `error`/`error_description` de Discord/Spotify sin exponer tokens ni secretos).
2. **Recarga en caliente (*hot-reload*) inmediata para el servidor WebSocket sin reiniciar el Host:**
   - **Discord (`reload_discord_rpc_client`):** limpia cualquier backoff de fallo previo (`_last_auth_fail_ts = 0.0`, `_last_error = None`), cierra cualquier handle obsoleto y precalienta la sesión IPC autenticada en `_rpc_client`.
   - **Spotify (`reload_spotify_controller`):** limpia atómicamente `_liked_cache`, `_last_known_queue`, `_last_known_playback` y `_lyrics_cache` en `set_spotify_credentials()` y tras completar `POST /api/spotify/authorize`.
3. **Callback Spotify dual IPv4 + IPv6 (`localhost` vs `127.0.0.1`) y auto-guardado en Panel Web:**
   - `authorize_spotify_oauth2()` usa `allow_reuse_address = True` y, cuando la `redirect_uri` usa `localhost`, abre un listener auxiliar en `::1` además de `127.0.0.1` para evitar rechazos de conexión cuando Windows resuelve `localhost` por IPv6.
   - `update_config()` conserva el `client_id` ya almacenado en DPAPI al actualizar parcialmente `client_secret` o `redirect_uri`, y `app.js` guarda automáticamente credenciales tecleadas en los campos antes de lanzar `/api/discord/authorize` o `/api/spotify/authorize`.
4. **Sincronización de estado y errores claros para el móvil:**
   - `GET /api/status`, `GET /api/config` y `DISCORD_STATUS` exponen de forma sincronizada `oauth_authorized`.
   - Cuando falta autorización OAuth, las acciones móviles de Discord y Spotify devuelven un mensaje claro nombrando exactamente la integración pendiente en el Panel Web del Host.

### 30.2 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos/ampliados:**
  - [test_web_panel.py](tests/test_web_panel.py): cobertura de verificación de persistencia DPAPI (rechazo `ok: false` si el token no se guarda) y nueva suite de integración `test_oauth_hot_reload_end_to_end_mobile_commands_without_host_restart` (estado inicial no autorizado → comandos móviles Discord/Spotify rechazados en `CommandDispatcher` → autorización en Panel Web con hot-reload → `/api/status` y `/api/config` en `oauth_authorized: true` → ejecución móvil exitosa al instante sin reiniciar el Host).
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust + HTML sin estilos inline: **77/77 Python OK, 0 violaciones**.
  - `node --check host/ui/web/app.js`: **OK**.
  - `pytest tests -v`: **224/224 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + auditoría AST (**77/77 OK, 0 violaciones**), `node --check host/ui/web/app.js` (**OK**) y `pytest tests -v` (**224/224 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.


---

## Resolución SEC-002 — admisión atómica (pendiente de revisión)

Tras verificar Ed25519 se revalida el tiempo bajo el mismo lock que protege la caché y el consumo. Se conservan 10 000 plazas, ±30 s de tolerancia y 60 s de retención con extremo inclusivo. La saturación rechaza trabajo nuevo hasta la expiración y un retroceso del reloj suspende la admisión hasta recuperar la marca previa. El nonce sigue consumido tras un fallo del handler. La garantía comprende un validador compartido en memoria. Reinicios y otras instancias tienen cachés independientes.

## 31. Arranque 100% Automático y Resiliente ante Conflictos del Puerto `8443` (Host + Tailscale + Fallback Móvil)

### 31.1 Auditoría de Causa Raíz y Reparaciones en el Host
1. **Recuperación automática en 4 capas (`host/transport/network_utils.py`, `host/ui/web_panel.py`, `host/main.py`):**
   - **Capa 1 — Auto-recuperación de instancia propia:** `is_verified_securedeck_process()` verifica estrictamente PID, ejecutable (`python`/`SecureDeck`) y `cmdline` (`host.main`/`host\main.py`) con revalidación viva en `terminate_verified_securedeck_process()`, vetando terminantemente PID actual, PID `<= 4`, `tailscaled.exe`, procesos del sistema o de terceros. Cierra ordenadamente solo instancias previas de SecureDeck y sondea el puerto `8443` hasta `5s`.
   - **Capa 2 — Resolución de choque con Tailscale sin matar `tailscaled`:** `get_tailscale_ip()` prioriza interfaces activas (`net_if_stats().isup == True`) y `is_tailscale_process()` protege estrictamente `tailscaled.exe`/`tailscale.exe`, saltando limpiamente al puerto de respaldo si `tailscaled` ocupa `8443`.
   - **Capa 3 — Reintentos en arranque frío de Windows:** reintentos controlados (`cold_boot_retries`) antes de cambiar de puerto si `8443` está liberándose durante el arranque del SO.
   - **Capa 4 — Fallback automático de puertos (`8443` → `8444..8447`):** si un proceso externo/sistema o `tailscaled` ocupa `8443`, el Host arranca automáticamente en el primer puerto libre de `8444..8447`, actualiza QR, `/api/status` (`port`, `configured_port`, `fallback_active`, `port_conflict`) y Panel Web, y registra `OWN_INSTANCE_RECOVERED` / `PORT_FALLBACK_ACTIVATED` (con PID y nombre del proceso conflictivo) en `AuditLogger`.
2. **Eliminación de colisión de arranque y cierre ordenado pre-apagado (`host/core/autostart.py`, `host/engine/handlers/power.py`, `host/ui/tray.py`, `install_host.ps1`):**
   - `enable_autostart()` elimina la entrada duplicada `HKCU\...\Run\SecureDeckHost` cuando se registra la tarea elevada `ONLOGON`, conservando `SecureDeckHostBootStart` (`--minimized`) para encendido remoto sin sesión iniciada.
   - `power.py` añade registro thread-safe de hooks `register_pre_shutdown_hook` / `run_pre_shutdown_hooks` ejecutados antes de `InitiateSystemShutdownExW` para cerrar ordenadamente `pystray`, Panel Web, `wss://` y claves TLS temporales antes de apagar o reiniciar Windows.
   - `install_host.ps1` actualiza la regla de Firewall TCP a `8443,8444,8445,8446,8447,8000`.

### 31.2 Auto-Descubrimiento Transparente de Puerto en la App Móvil (`mobile/lib/transport/control_client.dart`)
- `RemoteControlClient` añade `buildCandidateEndpoints()` y sondeo automático en el rango de respaldo `8444..8447` sobre el mismo host Zero-Trust cuando el puerto principal falla por `SocketException` (`Connection refused`) o `TimeoutException`, conservando intactos el **TLS Pinning SHA-256** (un `HandshakeException` o `TlsException` detiene inmediatamente el sondeo sin saltar puertos) y la firma **Ed25519**.
- Actualiza `activeEndpoint` transparentemente para reconexiones posteriores sin obligar a re-escanear el QR.

### 31.3 Registro del Bucle de Verificación Convergente (`VUELTAS_LIMPIAS_CONSECUTIVAS == 2`)
- **Tests añadidos:**
  - [test_port_recovery.py](file:///c:/Users/marco/Desktop/RemoteControler/tests/test_port_recovery.py) (**7 tests**): clasificación estricta Zero-Trust de procesos, Capa 1 (instancia propia recuperada en `8443`), Capa 2 (conflicto `tailscaled.exe` sin matar proceso → fallback `8444`), Capa 3 (reintento en arranque frío), Capa 4 (proceso externo jamás terminado → primer puerto libre `8445`), integración `HostServerController` (status + QR + `PORT_FALLBACK_ACTIVATED`) y orden exacto pre-shutdown hooks antes de `InitiateSystemShutdownExW`.
  - [port_fallback_test.dart](file:///c:/Users/marco/Desktop/RemoteControler/mobile/test/port_fallback_test.dart) (**3 tests**): generación de candidatos `8443..8447`, salto transparente a `8445` tras `SocketException`/`TimeoutException` manteniendo TLS pinning, y veto de fallback ante `HandshakeException`.
- **Vuelta Limpia #1 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 1`):**
  - `py_compile` + auditoría AST Zero-Trust + HTML sin estilos inline + Flutter 3.19: **78/78 Python OK, 66/66 Dart OK, 0 violaciones**.
  - `node --check host/ui/web/app.js`: **OK**.
  - `dart format --output=none --set-exit-if-changed` + `dart analyze` + `dart run test/port_fallback_test.dart`: **0 issues, +3 passed**.
  - `pytest tests -v`: **231/231 passed**.
  - Modificaciones realizadas durante la Vuelta 1: **0 líneas**.
- **Vuelta Limpia #2 (`VUELTAS_LIMPIAS_CONSECUTIVAS = 2`):**
  - Re-ejecución íntegra idéntica: `py_compile` + AST/HTML/Flutter (**78 py / 66 dart OK, 0 violaciones**), `node --check` (**OK**), `dart format`/`analyze`/`run` (**0 issues, +3 passed**) y `pytest tests -v` (**231/231 passed**).
  - Modificaciones realizadas durante la Vuelta 2: **0 líneas**.

## Resolución SEC-001 — retirada del desbloqueo remoto (pendiente de revisión)

La decisión sustituye la funcionalidad histórica de Winlogon. El inicio del host retira el archivo dedicado de PIN y su temporal sin descifrarlos. Si el sistema impide la limpieza, se reintenta en el siguiente inicio. La retirada requiere actualizar el host.
