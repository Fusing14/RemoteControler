# Identidad visual de SecureDeck

El panel conserva el monograma SD, la tipografía local del sistema y la familia índigo. Los fondos grafito distinguen niveles de información. El acento identifica la siguiente acción. Los estados de conexión combinan texto y color.

La fuente de valores es el bloque `:root` de `host/ui/web/styles.css`.

| Web | Correspondencia futura en Flutter |
|---|---|
| bg, surface, surface-elevated, border | ColorScheme.surface, surfaceContainer, surfaceContainerHigh, outlineVariant |
| text, text-muted, accent, danger | onSurface, onSurfaceVariant, primary, error |
| ok, warn, focus | ThemeExtension para estados y foco |
| size-title, size-body, size-label, font-mono | TextTheme y estilo monoespaciado para identificadores |
| space-1/2/3, radius, shadow-dialog | Separaciones de 8/16/24 px, ShapeBorder y elevación de diálogo |
| control-height, disabled-opacity, motion-fast, ease | ButtonStyle, WidgetState y duración/curva de transición |

## Contraste calculado en sRGB

| Uso | Colores | Relación |
|---|---|---:|
| Texto | #f8fafc / #11141c | 17.60 a 1 |
| Secundario | #94a3b8 / #171c28 | 6.64 a 1 |
| Acción principal | #ffffff / #5146ba | 7.16 a 1 |
| Foco | #bbb5ff / #171c28 | 9.06 a 1 |

## Interacción

Una acción primaria por contexto. Botones secundarios para recargar, acciones destructivas rotuladas y cancelación visible en confirmaciones. Formularios con etiquetas nativas, ayudas junto al campo y validación del navegador. Listas y estados vacíos incluyen una acción pertinente. Usar summary para información opcional. Los errores y las notificaciones deben explicar el resultado con texto.

Objetivo de altura de control de 44 px. Foco visible y circular en el diálogo, cierre con Escape y retorno al activador. Transiciones breves. El modo de movimiento reducido desactiva animaciones y transiciones. Los ratios cubren los pares indicados y la aceptación con lector de pantalla queda pendiente.
