# Encargo 3 — Mezclador, modo En vivo y proporción ajustable (secciones 6, 7 y 9)

Lee primero `encargos/rediseno/REGLAS.md`. Los encargos 1 y 2 ya cambiaron la barra, el setlist y la onda.

Archivos: `App/Sources/SecuenciasAppCore/Views/LiveMixerView.swift`, `LiveLayoutMetrics.swift`, y en `Views/MainLiveView.swift` SOLO la composición de `body` y `activeLayoutMetrics`. Pruebas: `App/Tests/SecuenciasAppTests/RedesignMixerTests.swift` (nuevo). Si una prueba existente fija una medida que cambia a propósito, no la edites: anótala al final.

**Ya existe, no lo rehagas:** canales planos con separadores, grupo de dirección (Guía, Indicaciones, Click a la izquierda con fondo más tenue: el usuario lo pidió, consérvalo), maestro fijo, M/S, medidores reales con saturación, desplazamiento horizontal, color por instrumento.

1. Reparte los canales en todo el ancho: quita el tope de 96 pt (`maxTrackStripWidth`), mínimo 74 pt, sin hueco antes del maestro. Fader, medidor y botones centrados en el canal, sin estirarse sin sentido con pocas pistas. Pruebas con 4, 8, 12, 17, 24 y 40 pistas a 1120, 1280, 1440, 1920 y 2560 pt. A 1440 siguen cabiendo 17 y maestro.
2. En En vivo, orden: dB, fader con medidor, M/S, nombre, línea de color de unos 3 pt. En En vivo se ocultan ganancia y selector de salida (hoy están bloqueados pero visibles) y ese alto pasa al fader. En Edición se ve todo.
3. Fader: carril superior gris oscuro, inferior con el color del instrumento, control blanco, misma curva, mismo arrastre relativo y ajuste fino. M y S algo más grandes, inactivos gris oscuro, M rojo, S ámbar, sin bordes.
4. Maestro: nombre y dB en verde menta, sin repetir «MAESTRO». Conserva sus botones actuales, M y «0 dB»; no agregues un Solo que no hace nada aunque la imagen lo muestre. El motor solo da un nivel maestro: no dibujes un medidor estéreo falso.
5. Medidores: verde, ámbar y rojo con los umbrales y datos actuales. Una pista muda o en silencio marca cero.
6. Separador arrastrable entre la onda y el mezclador, guardado con `@AppStorage`, con doble clic para volver al valor inicial (cerca de 41 % / 45 %). `LiveLayoutMetrics.compute` recibe la proporción y el modo como parámetros con valor por defecto, para no romper las llamadas de las pruebas. Limita el arrastre para que ni la onda ni el fader (90 pt de recorrido mínimo) se recorten. Quita el tope de 216 pt del fader para aprovechar ventanas grandes. Actualiza el presupuesto vertical documentado.
7. Cambiar de modo no puede reiniciar vistas de medidores, ni tocar volúmenes, posición o motor.
