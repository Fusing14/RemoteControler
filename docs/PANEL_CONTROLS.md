# Conservación del panel local

Inventario previo al rediseño sobre 4f7aef5. Los botones de envío se identifican por formulario. La prueba de inventario compara controles, formularios y destinos. Los tests del panel comprueban las operaciones administrativas con datos sintéticos.

| Función anterior | Controles | Nueva ubicación | Interacción prevista |
|---|---|---|---|
| Navegación | status, devices, config | Inicio, Dispositivos, Ajustes | Botones de navegación |
| Actividad | logs, chkAutoRefreshLogs, btnRefreshLogs | Inicio → Diagnóstico | Abrir registro, refrescar, alternar temporizador |
| Inicio del servidor | btnRetryHeader, btnRetryBanner | Inicio y aviso de diagnóstico | Reintentar |
| Vinculación | btnOpenQr, btnOpenQrDevices, btnEmptyQr | Inicio, Dispositivos y lista vacía | Abrir el mismo diálogo |
| QR | btnCloseQr, btnRegenerateQr, btnDoneQr | Diálogo | Cerrar, regenerar, cerrar |
| Actualización del Host | btnCheckHostUpdate, btnCancelHostUpdate, btnApplyHostUpdate | Ajustes | Consultar, cancelar, confirmar y aplicar |
| Lista de teléfonos | btnRefreshDevices, revocar, confirmar, cancelar | Dispositivos | Actualizar y gestionar cada fila |
| Carga de ajustes | btnReloadConfig | Ajustes | Recargar |
| Red y autoarranque | formNetwork, cfgNetworkMode, cfgPort, cfgAutoStart | Ajustes → Red y arranque | Editar y guardar |
| Discord | btnAuthorizeDiscord, formDiscord, btnClearDiscord | Ajustes → Discord | Autorizar, guardar, limpiar |
| Spotify | btnAuthorizeSpotify, formSpotify, btnClearSpotify | Ajustes → Spotify | Autorizar, guardar, limpiar |
| Campos Discord | cfgDiscordBadge, cfgDiscordAuthStatus, cfgDiscordClientId, cfgDiscordClientSecret, cfgDiscordRedirectUri, cfgDiscordHotkey, cfgDiscordQuality, cfgDiscordFps, cfgDiscordStreamAudio | Ajustes → Configuración manual | Editar credenciales y parámetros |
| Campos Spotify | cfgSpotifyBadge, cfgSpotifyAuthStatus, cfgSpotifyClientId, cfgSpotifyClientSecret, cfgSpotifyRedirectUri | Ajustes → Configuración manual | Editar credenciales y parámetros |
