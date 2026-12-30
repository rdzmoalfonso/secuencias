# Pendientes

Actualizado el 30 de diciembre de 2026. Versión más reciente: `App/dist/Consola ajustes 16`. Respaldo: `App/dist/Consola ajustes 7`.

Al terminar algo, márcalo con `[x]` y anota la fecha. Lo ya hecho se detalla en `CAMBIOS.md`.

**Fechas:** 28, resto de las pruebas con el equipo real (propuesta) · 29, se congelan las funciones · 30, ensayo y decisión · 31, culto.

## 0. Versión 0.5.0 (`App/dist/Secuencias 0.5.0`)

- [ ] Autorizar que 0.5.0 pase a `main` y se publique el release, para que Antigravity y el actualizador dejen de partir de código viejo.
- [ ] Probar una actualización real desde la app, después del culto.

## 1. Probar a mano en Consola ajustes 16

Hasta ahora todo se probó con audio simulado.

- [ ] Arrastrar el separador entre la onda y el mezclador; doble clic lo regresa a su lugar. La prueba automática no logró simular el arrastre: empezar por aquí.
- [ ] Cerrar y abrir la app: el separador debe quedar donde se dejó.
- [ ] Biblioteca con la ventana sin maximizar: buscar, desplazar la lista, cerrar con Escape y con un clic fuera.
- [ ] «Editar canción»: escribir el autor, elegir compás y tonalidad, cambiar inicio y final, guardar y volver a abrir.
- [ ] Mover faders y ganancia con el ratón.
- [ ] Reordenar canciones arrastrándolas en Edición.
- [ ] Arrastrar indicaciones y abrir el grupo «+N», también con zoom.
- [ ] Zoom y desplazamiento con el trackpad y con la rueda.
- [ ] Ventana de 1280 × 720 y pantalla de 3840 × 2160. Se revisó de 1120 a 2560 de ancho, pero no esas dos medidas exactas.

## 2. Probar con interfaz de audio

- [ ] Sonido, medidores y Mute del maestro con la MiniFuse 4.
- [ ] Separar click y guía de la música. Con la MiniFuse compartían las salidas 1 y 2.
- [ ] Grabar una indicación propia con el micrófono.
- [ ] Bocinas de 44.1 kHz.
- [ ] Escuchar las voces de Leticia, sobre todo las 11 de verso, coro y puente, y decir si alguna se repite.

## 3. Prueba con el equipo del culto

MacBook Air M1, Behringer UMC1820 y Soundcraft Ui24R.

- [x] Reunir los tres equipos (27 de diciembre).
- [x] Copiar la app a la MacBook Air y confirmar que abre (27 de diciembre). Hay que moverla a Aplicaciones **antes** de abrirla: desde otra carpeta el ícono rebotaba y no abría.
- [x] Reproducir un setlist y una canción en la M1 con la UMC1820 conectada a la consola: detectó la interfaz y repartió bien los canales (27 de diciembre, prueba del usuario; no se anotó cuánto duró).
- [ ] Pasar la biblioteca (canciones, setlists, indicaciones y grabaciones) a la MacBook Air.
- [ ] Revisar la salida de cada pista en la UMC1820 con las canciones del culto. Con la secuencia de prueba salió bien.
- [ ] 60 minutos seguidos con 16 pistas y cero cortes.
- [ ] Desconectar y reconectar la interfaz: debe detenerse, avisar y no reanudar sola.
- [ ] Setlist completo dos veces seguidas con la consola.
- [ ] Control remoto desde un teléfono o iPad real por Wi-Fi.

## 4. Antes del 31

- [ ] Elegir la versión del culto: ajustes 16 si pasa las pruebas, o ajustes 7. Lo que no esté probado el 29 no entra.
- [ ] Copiar `~/Library/Application Support/Secuencias` a otro disco. GitHub no respalda canciones, setlists ni grabaciones propias.
- [ ] Usar canciones en WAV si es posible: algunos MP3 pueden entrar unos milisegundos tarde.
- [ ] Tener listo Playback como respaldo.

## 5. Por decidir o aclarar

- [x] Voces y conteos a tiempo con el click (28 de diciembre): análisis automático del click, alineación por la vocal y ajuste a mano por voz.
- [ ] Confirmar de oído las voces alineadas, en la Mac del culto y con la interfaz.
- [x] Clic, doble clic, arrastre y clic derecho en las indicaciones actúan sobre la elegida, comprobado con ratón (28 de diciembre).
- [ ] Doble clic en una indicación: el usuario dijo «propiedades de esa canción». Se abre «Editar indicación»; confirmar si quería «Editar canción».

- [ ] Forma de onda («espectrograma»): falta la explicación de «selecciona desde el principio». El usuario la dejó para después.
- [ ] Fundido automático y cruce entre canciones: ¿antes del 29 o después del 31? Recomendado después, porque cambia el motor de audio. Hoy solo existen «Esperar», «Continuar» y el fade manual.

## 6. Después del 31

Rediseño:
- [ ] Parte 4, menús y ventanas secundarias («Editar canción» ya está hecha). Encargo listo en `encargos/rediseno/4-menus.md`; falta confirmar el envío a Antigravity.
- [ ] Medidor estéreo del maestro. El motor solo entrega un nivel.
- [ ] Botones de la ventana (rojo, amarillo y verde) integrados en la barra superior.

Producto:
- [ ] App para iPad. El núcleo ya se preparó para iPadOS; mientras tanto se usa el control remoto web.
- [ ] Módulo para controlar las letras en Presenter, de Loop Community.
- [ ] Probar a Codex con una pantalla, por ejemplo la del iPad, y comparar.
- [ ] Funciones de Playback que quedaron fuera de la primera versión: repeticiones y saltos por sección, arreglos, guías dinámicas, cambio de tono y tempo, pads, MIDI, automatizaciones, SMPTE, redundancia y Planning Center.

Orden del proyecto:
- [ ] Unir la rama `interfaz-consola` a `main`, cuando el usuario apruebe el diseño.
- [ ] Quitar versiones viejas de `App/dist`, con permiso del usuario. Conservar `Secuencias.app`, `Revisión final aprobada` y las elegidas para el culto.
- [ ] Borrar los archivos temporales de las pruebas del rediseño.
