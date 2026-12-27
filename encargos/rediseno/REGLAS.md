# Reglas comunes a todos los encargos

App macOS en SwiftUI «Secuencias», reproductor multipista para un culto en vivo el 31 de diciembre. Raíz: `/Volumes/MAC HD EXT/Users/alfonsordz/Programas Mios/Secuencias`. Lee antes `encargos/rediseno/ESPECIFICACION.md` (lo que pidió el usuario; manda sobre la imagen), mira `encargos/rediseno/referencia.png` y lee `CAMBIOS.md`.

- Solo escribe código. NO compiles, NO ejecutes pruebas ni la app: Claude lo hace después. Escribe con cuidado: el código debe compilar en Swift 6 / macOS 14 sin tu verificación.
- NO uses git de ninguna forma. NO borres archivos. NO toques `App/dist`, `App/Resources`, `App/Packaging`, `Packages/SequenceCore` (motor de audio y datos) ni `~/Library/Application Support/Secuencias`.
- Modifica SOLO los archivos que lista tu encargo. Otros encargos trabajan en los demás. Si necesitas algo fuera de tu lista, no lo hagas: dilo al final.
- Es un cambio visual. No puede perderse ninguna función, atajo, ayuda, etiqueta de accesibilidad, confirmación ni bloqueo. Lo que se oculte en En vivo debe volver igual en Edición.
- Rendimiento: las vistas grandes observan `store.engineState`, nunca `store.snapshot`. Solo subvistas pequeñas y aisladas observan `store.playbackPosition` o los medidores. Nada de sombras, desenfoques ni animaciones ligadas a la posición. Transiciones de estado de 120 a 200 ms.
- No cambies el motor, los volúmenes ni la posición al cambiar de modo.
- Todo botón `.buttonStyle(.plain)` lleva `.contentShape(Rectangle())` dentro de su etiqueta; los menús con etiqueta propia usan `.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)`.
- Textos en español, mínimo 11 pt, con `LiveTypography`; tiempos y dB con `.monospacedDigit()`. Colores solo desde `LiveTheme`.
- Conserva `TransportBarFramePreferenceKey`, `MasterStripFramePreferenceKey` y todos los `accessibilityIdentifier`.
- Todo debe caber sin recortes de 1120×700 a 3840×2160 puntos, con 0 y 2 avisos, en ambos modos y con barras de desplazamiento fijas.
- Pruebas: agrega o adapta solo en el archivo de pruebas de tu encargo, sin quitar comprobaciones de funciones.
- Al terminar, lista archivos cambiados, decisiones, dónde quedó cada función que se movió y lo que no pudiste comprobar.
