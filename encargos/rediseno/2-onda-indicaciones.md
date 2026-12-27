# Encargo 2 — Forma de onda e indicaciones (secciones 4 y 5)

Lee primero `encargos/rediseno/REGLAS.md`. El encargo 1 ya agregó `LiveTheme.waveformPending`, `accentNext` y `controlBackground`, y ya muestra en la barra superior la indicación actual, la próxima y la cuenta.

Archivos: `App/Sources/SecuenciasAppCore/Views/WaveformTimelineView.swift`, `Views/CueMarkerLayout.swift` (nuevo, si conviene extraer ese código) y `App/Tests/SecuenciasAppTests/RedesignWaveformTests.swift` (nuevo).

**Ya existe, no lo rehagas:** regla con marcas adaptadas al zoom, zoom, desplazamiento, seguimiento del cabezal, carriles y texto truncado con ayuda en `CueMarkerLayout`.

1. Quita el rectángulo verde de `IsolatedPlayheadOverlay`. Lo ya tocado se ve pintando la propia onda en verde menta y lo pendiente en gris. Hazlo SIN redibujar la onda en cada sondeo: dos `StaticWaveformCanvas` iguales, gris y verde, y la verde recortada con una máscara cuyo ancho cambia en una subvista aislada. El corte debe coincidir con el cabezal al sub‑pixel, con zoom, recorte inicial, salto y arrastre. No cambies los picos ni la escala.
2. Cabezal blanco de 2 pt con triángulo invertido arriba, sin sombras.
3. Franja propia para indicaciones entre la regla y la onda, hasta dos filas de altura uniforme. La línea fina de cada indicación marca su punto exacto en la onda, con bajo contraste. Colores: normal gris oscuro con texto blanco; actual verde con texto negro semibold; próxima ámbar con texto negro semibold; anteriores atenuadas. La actual y la próxima cambian solo al cruzar una indicación: la subvista no debe recalcular el acomodo en cada sondeo.
4. Si no caben: segunda fila, luego abreviar con nombre completo en la ayuda, luego agrupar en «+N» con un menú que lista y permite seleccionar cada una. La actual y la próxima nunca se agrupan. Nunca cambies los tiempos ni pierdas una indicación. Función pura con pruebas para 0, 3, 30 y 60 indicaciones, incluidas varias en el mismo punto: todas aparecen como etiqueta o dentro de un grupo y ninguna se encima.
5. Estructurales (intro, verso, precoro, coro, puente, instrumental, solo, interludio y final, con sus variantes `-2`, `-3`, `-4`) y auxiliares (el resto y las propias) se distinguen con una diferencia discreta, por ejemplo etiqueta más baja o texto regular. Usa el identificador, no el nombre.
6. «Seleccionada», «grabación faltante» y «con aviso» deben seguir distinguiéndose sin confundirse con el ámbar de «próxima»: usa un icono pequeño para faltante y aviso, y un contorno para seleccionada.
7. Conserva arrastrar (con Opción sin ajustar), doble clic, menú contextual y sus bloqueos. Quita la fila grande `IsolatedLiveCueRow`, que ahora vive en la barra superior. En En vivo no dibujes `cueActionsToolbar`, pero conserva el zoom accesible (rueda y gestos).
