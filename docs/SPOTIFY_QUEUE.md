# Reproducción desde la cola

La respuesta de cola incorpora `play_uri` únicamente para pistas remotas compatibles. Los Hosts anteriores omiten el campo y el móvil conserva la lista de lectura. La operación firmada `SPOTIFY_ACTION` acepta `play_queue_track` y una URI de pista. El Host comprueba el dispositivo activo y la pertenencia a la cola actual antes de enviar una única petición PUT a /me/player/play con una lista de una URI. Usa el permiso existente user-modify-playback-state y necesita Premium.

El nombre del dispositivo Spotify de tipo Computer debe coincidir con el nombre del Host. Un dispositivo renombrado queda bloqueado si no puede verificarse. La API inicia la pista por URI. Dos apariciones de la misma pista son indistinguibles y el contexto posterior puede cambiar. La interfaz mantiene el orden devuelto por Spotify hasta la siguiente lectura.

El Host consulta los dispositivos visibles mediante GET /me/player/devices. Exige una sola coincidencia de nombre, sin distinguir mayúsculas, un único dispositivo activo y un ID inequívoco. Un homónimo inactivo también bloquea la operación. Una respuesta ausente o inconsistente impide el envío. El nombre es configurable y la lista depende de lo que Spotify expone a la cuenta: esta comprobación no acredita la identidad física del ordenador. Nunca se transfiere la reproducción a otro dispositivo.
