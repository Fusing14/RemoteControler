# SecureDeck (RemoteControler)

**Sistema de control remoto personal Zero-Trust para Windows y Android.**

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Python 3.10+](https://img.shields.io/badge/Python-3.10%2B-blue.svg?logo=python&logoColor=white)](https://www.python.org/)
[![Flutter Android](https://img.shields.io/badge/Android-Flutter-02569B.svg?logo=flutter&logoColor=white)](https://flutter.dev/)
[![Security: Zero-Trust](https://img.shields.io/badge/Security-Zero--Trust%20%7C%20wss%3A%2F%2F%20%7C%20Ed25519-red.svg)](#arquitectura-y-seguridad)
[![OS: Windows 10/11](https://img.shields.io/badge/Host-Windows%2010%2F11-0078D4.svg?logo=windows11&logoColor=white)](https://www.microsoft.com/windows)

**SecureDeck** convierte tu móvil Android en un panel de control remoto seguro tipo *Stream Deck* y escritorio remoto para tu PC con Windows, diseñado desde el principio bajo un modelo **Zero-Trust**: sin abrir puertos en el router, sin subshells arbitrarios y con criptografía verificada de extremo a extremo.

---

## Características principales

### Host en Windows (Python)
- **Icono en bandeja del sistema (*System Tray*) + Panel Web Local seguro (`127.0.0.1`):** Interfaz moderna servida exclusivamente en loopback con token efímero de arranque, cookie `HttpOnly; SameSite=Strict` y defensas anti-DNS-Rebinding / anti-CSRF.
- **Control integral del sistema (APIs nativas Win32, cero subshells):**
  - Control multimedia, volumen maestro y mezclador de volumen por aplicación.
  - Gestión de energía (bloquear, suspender, hibernar, reiniciar, apagar).
  - Lanzador de aplicaciones instaladas y bibliotecas de juegos (Steam y Epic Games), además de gestión de procesos activos.
  - Monitor de rendimiento en tiempo real (CPU, RAM, red), ajustes rápidos de Windows y reenvío de notificaciones de Windows al móvil.
  - Pantalla remota interactiva, touchpad/teclado remoto, visualización de cámara y transmisión de audio/micrófono.
- **Integraciones nativas con OAuth integrado en el Panel Web:**
  - **Discord RPC & Go Live:** Mute, ensordecer, desconectar, gestión de llamadas, participantes en voz y atajo de retransmisión, con botón **Autorizar / Conectar Discord** y recarga en caliente (*hot-reload*).
  - **Spotify Web API:** Control de reproducción, barra de progreso, cola, favoritos, volumen y letras sincronizadas, con botón **Autorizar / Conectar Spotify** y recarga en caliente.
- **Auto-actualizador del Host:** Comprobación y aplicación de actualizaciones desde el propio Panel Web Local sobre HTTPS verificado de GitHub, preservando la configuración local.

### App móvil Android (Flutter)
- **Interfaz modular y rápida:** Panel tipo deck, gestión de múltiples PCs guardados, modo reloj *Standby* con protección anti-burn-in OLED, fondos personalizables y avisos de notificaciones del PC.
- **Actualizaciones OTA verificadas:** Descarga de nuevas versiones desde GitHub Releases con comprobación obligatoria de integridad **SHA-256**, protección anti-downgrade y verificación de firma Release.

### Arquitectura y seguridad
- **Transporte cifrado (`wss://`):** Servidor WebSocket sobre TLS con **Certificate Pinning SHA-256**, diseñado para operar sobre una red privada WireGuard (**Tailscale** `100.64.0.0/10`) sin exponer puertos al router ni a Internet.
- **Autenticación por dispositivo y anti-replay:** Cada comando viaja firmado con **Ed25519** sobre JSON canonicalizado (**RFC 8785 - JCS**), con ventana temporal de ±30 s, nonces CSPRNG de un solo uso y *Rate Limiting* con bloqueo adaptativo.
- **Secretos protegidos por hardware/SO:** Claves y tokens OAuth cifrados mediante **Windows DPAPI** en el Host (en `%APPDATA%\RemoteControler\`) y **Android Keystore** en el móvil.
- **Auditoría local verificable:** Registro de actividad encadenado criptográficamente con **HMAC-SHA256** y redacción automática de secretos.

---

## Nota transparente sobre el desarrollo (*Vibe Coding*)

Este proyecto se ha desarrollado aplicando **vibe coding** (desarrollo asistido por inteligencia artificial) como acelerador de implementación.

La dirección completa del proyecto se ha liderado manualmente: definición de producto y experiencia de usuario, decisiones de arquitectura cliente-servidor, requisitos de seguridad y modelo de amenazas Zero-Trust, diagnóstico y resolución de incidencias en entorno real, auditorías técnicas periódicas y verificación continua mediante suites de tests automatizados en Python y Flutter/Dart.

---

## Guía de instalación y puesta en marcha

### 1. Requisitos previos
- **PC con Windows 10 / 11**.
- **Python 3.10 o superior** (instalado con la opción *Add Python to PATH* activada).
- **Git** instalado en el PC.
- **Móvil Android** (Android 7.0 / API 24 o superior).
- **Tailscale** instalado e iniciado con la misma cuenta en el PC y en el móvil (recomendado para uso seguro en red privada; para pruebas estrictamente locales en el mismo equipo también existe el modo `--dev` en `127.0.0.1`).
- *(Opcional)* Cuenta de desarrollador en **Discord** y/o **Spotify** si deseas activar esas integraciones.

---

### 2. Instalación y arranque del Host (PC)

Clona el repositorio e instala las dependencias de Python:

```powershell
git clone https://github.com/Fusing14/RemoteControler.git
cd RemoteControler
pip install -r requirements.txt
```

> **Consejo:** También puedes usar un entorno virtual (`.venv`) o ejecutar `.\install_host.ps1` para instalar dependencias, crear un acceso directo en el Escritorio y configurar las reglas de firewall automáticamente.

#### Iniciar el Host
- **Opción recomendada (Windows):** Haz doble clic en `Iniciar_SecureDeck.bat`.
  - Solicitará permisos de Administrador (necesarios para funciones avanzadas como gestión de energía), colocará el icono de **SecureDeck** en la bandeja del sistema y abrirá automáticamente el **Panel Web Local** en `http://127.0.0.1:<puerto>`.
- **Opción desde terminal:**
  ```powershell
  python -m host.main
  ```

<details>
<summary>Opciones avanzadas de línea de comandos (CLI)</summary>

```powershell
# Iniciar Panel Web Local + bandeja minimizado
python -m host.main web --minimized

# Iniciar en modo desarrollo local (permite 127.0.0.1 sin Tailscale)
python -m host.main web --dev

# Iniciar solo el daemon wss:// en consola
python -m host.main run

# Generar QR de emparejamiento en terminal
python -m host.main pair

# Verificar integridad criptográfica del log de auditoría HMAC-SHA256
python -m host.main verify-audit
```

</details>

---

### 3. Instalación de la App Android y vinculación inicial

1. **Descargar el APK:** Accede a [GitHub Releases](https://github.com/Fusing14/RemoteControler/releases) desde tu móvil Android y descarga el archivo `SecureDeck-v*.apk` más reciente (opcionalmente puedes verificar su integridad con el archivo `.sha256` adjunto).
2. **Instalar:** Abre el APK descargado y autoriza la instalación desde orígenes desconocidos si Android lo solicita.
3. **Vincular con tu PC:**
   - Asegúrate de que el Host esté en marcha y **Tailscale** activo tanto en el PC como en el móvil.
   - En el **Panel Web Local** del PC, haz clic en **Vincular nuevo teléfono (QR)**.
   - Abre **SecureDeck** en tu móvil Android, pulsa en escanear/añadir equipo y apunta al código QR efímero.
   - La app intercambiará claves públicas **Ed25519**, fijará la huella **TLS SHA-256** del PC y quedará conectada de forma segura por `wss://`.

---

### 4. Configuración de Discord y Spotify (Opcional)

Ambas integraciones son opcionales, almacenan sus credenciales cifradas localmente mediante **Windows DPAPI** y se autorizan directamente desde la pestaña **Configuración** del Panel Web Local sin necesidad de reiniciar el Host.

#### Discord (RPC & Go Live)
1. Entra en [Discord Developer Portal](https://discord.com/developers/applications) y crea una nueva aplicación (o selecciona una existente).
2. Ve a la sección **OAuth2**:
   - Copia el **Client ID** y el **Client Secret**.
   - En **Redirects**, añade la siguiente Redirect URI y guarda los cambios:
     ```text
     http://127.0.0.1
     ```
3. Abre la pestaña **Configuración** en el Panel Web Local de SecureDeck, pega el **Client ID** y el **Client Secret** en la tarjeta de **Discord RPC & Go Live**.
4. Con la aplicación de **Discord abierta en tu PC**, pulsa **Autorizar / Conectar Discord** y acepta la solicitud dentro de Discord.

#### Spotify (Web API)
1. Entra en [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) y crea una nueva aplicación marcando **Web API**.
2. En los ajustes de la aplicación, añade la siguiente Redirect URI y guarda los cambios:
   ```text
   http://127.0.0.1:8888/callback
   ```
3. Copia el **Client ID** y el **Client Secret** en la tarjeta **Spotify Web API** de la pestaña **Configuración** del Panel Web Local.
4. Pulsa **Autorizar / Conectar Spotify** y completa el inicio de sesión en la ventana del navegador que se abrirá automáticamente.

> **Nota sobre Spotify Premium:** El control activo de reproducción a través de la Spotify Web API (pausar, cambiar pista, buscar en la barra de progreso, volumen, aleatorio/repetir) requiere una cuenta de **Spotify Premium** por restricción de la propia API de Spotify.

---

### 5. Actualizaciones

No es necesario reinstalar manualmente el proyecto cuando salgan nuevas versiones:

- **Host (PC):** Desde la pestaña **Estado y Conexión** del Panel Web Local, pulsa **Comprobar actualización**. Si existe una nueva versión oficial en GitHub, pulsa **Actualizar Host ahora** para descargarla, actualizar dependencias y reiniciar el Host manteniendo tu configuración y dispositivos vinculados.
- **App Android (OTA):** Desde la propia aplicación móvil puedes comprobar e instalar nuevas versiones publicadas en [GitHub Releases](https://github.com/Fusing14/RemoteControler/releases). La app descarga el APK por HTTPS oficial, verifica su checksum **SHA-256** antes de instalar y lanza el instalador de Android.

---

## Estructura del proyecto

```text
RemoteControler/
├── host/                   # Servidor Host Zero-Trust en Python (FastAPI, wss://, Win32, Panel Web y Tray)
├── mobile/                 # Aplicación cliente Android en Flutter / Dart
├── tests/                  # Suite de pruebas automatizadas del Host y seguridad (pytest)
├── docs/                   # Especificación del protocolo criptográfico (docs/PROTOCOL_SPEC.md)
├── .github/workflows/      # Pipeline CI/CD de compilación, firma Release y publicación de APK + SHA-256
├── Iniciar_SecureDeck.bat  # Lanzador principal del Host en Windows
├── install_host.ps1        # Asistente de instalación, acceso directo y firewall en Windows
└── requirements.txt        # Dependencias Python del Host
```

---

## Tests y verificación

Para ejecutar las suites de pruebas automatizadas en un entorno de desarrollo:

```powershell
# Pruebas del Host (criptografía, DPAPI, handlers Win32, Panel Web, OAuth, actualizador y seguridad)
python -m pytest tests/ -v

# Pruebas unitarias de la app móvil (canonicalización JCS, emparejamiento, OTA, TLS pinning y modelos)
cd mobile
flutter test
```

---

## Autoría y Licencia

- **Autor:** [Fusing14](https://github.com/Fusing14)
- **Licencia:** Este proyecto se distribuye bajo la **Licencia MIT**. Consulta el archivo [LICENSE](LICENSE) para más detalles.

> [!IMPORTANT]
> **Uso responsable:** SecureDeck otorga control remoto directo sobre tu PC personal. Utilízalo exclusivamente en equipos propios dentro de tu red privada autenticada y no compartas nunca credenciales OAuth, archivos de bóveda locales (`%APPDATA%\RemoteControler\`) ni códigos QR de emparejamiento.

El desbloqueo de Windows se realiza localmente. Actualiza el host para retirar la capacidad de los clientes anteriores.

Los accesos directos anteriores con `--legacy-gui` deben usar `web`. El alias `gui` abre el panel local con bandeja.
