Analiza primero el código existente y utiliza la imagen adjunta como referencia visual del resultado esperado. Las instrucciones escritas tienen prioridad sobre la imagen en caso de discrepancias. Respeta las funcionalidades existentes, incluso aquellas que no aparezcan en la referencia visual. Trabaja directamente sobre el proyecto, reutilizando sus componentes y evitando reescrituras innecesarias.

Te dejo el prompt listo para copiar y pegar en Claude o Codex. Está pensado para que implemente el rediseño sobre tu aplicación actual, respetando las funciones existentes.

---

## PROMPT — Rediseño de interfaz de Secuencias

Quiero que rediseñes la interfaz gráfica de la aplicación **Secuencias**, un reproductor multipista profesional para presentaciones musicales en vivo.

Utiliza como referencia visual la imagen adjunta y conserva la arquitectura, el motor de audio y las funcionalidades existentes.

El objetivo es conseguir una interfaz minimalista, elegante, moderna, intuitiva y profesional, inspirada en la filosofía de diseño de macOS, Logic Pro y MainStage, optimizada para operar durante presentaciones en vivo.

### 1. Principios generales de diseño

- Utilizar un diseño oscuro, sobrio y limpio.
- Eliminar elementos visuales redundantes.
- Reducir al mínimo los bordes, contenedores y recuadros.
- Priorizar la legibilidad a distancia.
- Mantener una jerarquía visual clara.
- Aprovechar eficientemente el espacio disponible.
- Utilizar componentes nativos de macOS siempre que sea posible.
- Utilizar SF Symbols para la iconografía.
- Utilizar SF Pro como tipografía principal y números monoespaciados para tiempos y valores numéricos.
- Evitar sombras excesivas, degradados innecesarios y efectos visuales distractores.
- Mantener consistencia entre todos los menús, ventanas y controles.

#### Paleta de colores propuesta

| Elemento | Color |
|---|---|
| Fondo principal | `#0B0B0C` |
| Fondo secundario | `#141416` |
| Controles | `#232326` |
| Separadores | `#2C2C2F` |
| Texto principal | `#F5F5F7` |
| Texto secundario | `#A1A1AA` |
| Verde principal | `#62EF91` |
| Ámbar | `#FFB020` |
| Rojo | `#FF453A` |
| Onda pendiente | `#909096` |

Centralizar estos valores en un sistema de estilos reutilizable.

### 2. Barra superior

Reorganizar la barra superior en tres zonas claramente diferenciadas.

#### Zona izquierda — Transporte

Incluir, en este orden:

- BPM actual.
- Compás.
- Tiempo transcurrido.
- Tiempo restante.
- Canción anterior.
- Reproducir/Pausar.
- Canción siguiente.
- Control de Fade Out existente.

El botón de reproducción debe ser circular, de color verde menta y ligeramente más grande que los controles secundarios.

Los tiempos deben utilizar números monoespaciados para evitar desplazamientos durante la reproducción.

El tiempo transcurrido debe tener mayor peso visual que el tiempo restante.

#### Zona central — Información musical

Aprovechar el espacio actualmente vacío para mostrar la información musical en tiempo real.

Ejemplo visual:

**Mesías　│　Instrumental → Puente　en 00:12**

- Nombre de la canción en blanco.
- Sección actual en verde menta.
- Flecha de transición en gris.
- Próxima sección en blanco.
- Cuenta regresiva en ámbar.

La cuenta regresiva debe calcularse dinámicamente utilizando la posición real del cabezal de reproducción y el siguiente marcador musical.

Debe actualizarse correctamente al reproducir, pausar, adelantar, retroceder o cambiar de sección.

Cuando falten cinco segundos para el cambio, aumentar ligeramente el énfasis visual de la cuenta regresiva, evitando parpadeos agresivos.

Cuando no exista una sección posterior, mostrar «Fin de canción».

Evitar que los cambios de texto provoquen movimientos en el resto de la interfaz.

#### Zona derecha — Sistema

Incluir:

- Indicador de conexión de la interfaz de audio.
- Nombre del dispositivo activo.
- Selector de modo Edición / En vivo.
- Biblioteca.
- Configuración general.

Utilizar un punto verde cuando la interfaz esté conectada y un indicador de advertencia cuando exista algún problema.

La configuración del mezclador, las salidas y la tonalidad deberán mantenerse accesibles desde la barra superior, agrupadas en un menú si el espacio disponible lo requiere.

### 3. Rediseño del Setlist

Conservar la distribución horizontal implementada actualmente.

El objetivo es reducir su altura y evitar que las canciones parezcan tarjetas independientes demasiado grandes.

Cada canción debe mostrar:

- Número de posición.
- Nombre.
- Tonalidad.
- BPM.
- Duración.

Ejemplo:

**01　Mesías　 G# · 72 BPM · 08:16**

#### Canción activa

- Fondo ligeramente diferenciado.
- Nombre en blanco y semibold.
- Línea inferior verde de 2 o 3 puntos.
- Eliminar el borde verde que rodea completamente la tarjeta.

#### Canciones inactivas

- Fondo integrado con el resto de la interfaz.
- Texto secundario ligeramente atenuado.
- Resaltar discretamente al colocar el cursor encima.

#### Funcionalidades

- Permitir contraer y expandir el Setlist.
- Mantener el desplazamiento horizontal.
- Permitir reordenar canciones mediante arrastrar y soltar en modo edición.
- Mantener visible la canción activa automáticamente.
- Conservar el selector de Setlist.
- Conservar las opciones de creación, edición y eliminación.
- Ocultar «Agregar canción» durante el modo En vivo.

### 4. Rediseño de la forma de onda

Este es uno de los cambios visuales más importantes.

Actualmente, la parte reproducida de la canción genera un fondo verde que ocupa toda la superficie de la forma de onda.

Eliminar completamente ese relleno.

#### Comportamiento visual

- Fondo negro grafito uniforme.
- Forma de onda reproducida en verde menta.
- Forma de onda pendiente en gris.
- Mantener la amplitud real de la representación existente.
- Conservar las proporciones originales del audio.
- Evitar degradados, resplandores y transparencias excesivas.

El progreso debe representarse cambiando directamente el color de la forma de onda conforme avanza la reproducción.

El cambio de color debe seguir exactamente la posición real del cabezal.

#### Cabezal de reproducción

- Línea vertical blanca de aproximadamente 2 puntos.
- Pequeño triángulo invertido en la parte superior.
- Alto contraste.
- Movimiento fluido.
- Sin sombras ni efectos luminosos.

#### Regla temporal

- Mantenerla sobre la forma de onda.
- Utilizar marcas principales y secundarias discretas.
- Adaptar automáticamente los intervalos según la duración y el nivel de zoom.
- Evitar superposiciones entre etiquetas.
- Utilizar tipografía pequeña pero legible.

### 5. Rediseño de las indicaciones musicales

Eliminar las etiquetas blancas actuales que generan demasiado contraste y saturación visual.

Crear una franja específica para las indicaciones musicales, inmediatamente debajo de la regla temporal y encima de la forma de onda.

#### Indicaciones normales

- Fondo gris oscuro.
- Texto blanco.
- Bordes redondeados discretos.
- Sin contornos.
- Altura uniforme.
- Separación visual suficiente.

#### Indicación actual

- Fondo verde menta.
- Texto negro.
- Tipografía semibold.

#### Próxima indicación

- Fondo ámbar.
- Texto negro.
- Tipografía semibold.

#### Indicaciones anteriores

- Fondo oscuro.
- Texto ligeramente atenuado.
- Mantenerlas disponibles para navegación.

#### Líneas divisorias

Reducir considerablemente la intensidad de las líneas verticales que atraviesan la forma de onda.

Utilizar líneas finas de bajo contraste para evitar que interfieran con la lectura del audio.

#### Gestión de indicaciones cercanas

Cuando existan múltiples indicaciones próximas entre sí:

- Evitar la superposición de textos.
- Utilizar una segunda fila cuando sea necesario.
- Permitir abreviaciones y mostrar el nombre completo mediante tooltip.
- Incorporar agrupación visual cuando el espacio sea insuficiente.
- Priorizar siempre la indicación actual y la siguiente.
- Mantener la posición temporal exacta de cada marcador.
- Nunca eliminar indicaciones ni alterar sus tiempos para resolver problemas visuales.

Cuando existan indicaciones auxiliares como «Suave», «Entra batería» o «Solo guitarra», diferenciarlas visualmente de las secciones estructurales como «Verso», «Coro» y «Puente», siempre que el modelo de datos permita distinguirlas.

### 6. Rediseño del mezclador

El mezclador debe conservar su funcionamiento actual, pero adoptar una apariencia más limpia y profesional.

#### Distribución dinámica

Actualmente existe un espacio vacío considerable entre el último canal y el canal maestro.

Eliminar ese espacio mediante una distribución automática de los canales.

- Distribuir los canales uniformemente utilizando todo el ancho disponible.
- Adaptar el ancho según el número de pistas.
- Mantener un ancho mínimo que garantice la usabilidad.
- Utilizar desplazamiento horizontal cuando existan demasiados canales.
- Mantener el canal maestro anclado al extremo derecho.
- Mantener visibles todos los canales cuando exista espacio suficiente.

No establecer un número fijo de canales.

La interfaz debe adaptarse correctamente a canciones con 4, 8, 12, 17, 24 o más pistas.

#### Diseño de cada canal

Orden vertical en modo En vivo:

1. Valor actual del volumen en dB.
2. Fader.
3. Medidor de señal.
4. Botones Mute y Solo.
5. Nombre de la pista.
6. Línea inferior de identificación por color.

Eliminar los contenedores individuales de cada canal y utilizar separadores verticales muy discretos.

#### Faders

- Diseño minimalista.
- Carril superior gris oscuro.
- Carril inferior con el color correspondiente al instrumento.
- Control deslizante blanco.
- Área de interacción suficientemente amplia.
- Escala de decibelios discreta.
- Mantener el comportamiento y la curva de volumen actuales.
- Conservar el ajuste preciso existente.

#### Medidores de señal

- Mantener indicadores independientes por canal.
- Verde para niveles normales.
- Ámbar para niveles elevados.
- Rojo para saturación.
- Movimiento fluido.
- Conservar la medición real del motor de audio.
- Mostrar claramente los indicadores de clipping.
- Evitar que el medidor de una pista silenciosa simule actividad.

#### Mute y Solo

Aumentar ligeramente el tamaño de los botones.

- Inactivos en gris oscuro.
- Mute activo en rojo.
- Solo activo en ámbar.
- Texto de alto contraste.
- Estados claramente identificables.
- Evitar bordes innecesarios.

#### Identificación de instrumentos

Conservar los colores actuales de cada grupo mediante una línea inferior de aproximadamente 3 puntos.

| Grupo | Color sugerido |
|---|---|
| Guía | Azul |
| Indicaciones | Azul claro |
| Click Track | Cian |
| Bajo | Morado |
| Voces | Rosa |
| Batería | Coral |
| Guitarras | Amarillo |
| Teclados | Turquesa |
| Percusiones | Naranja |
| Piano | Verde |
| Sintetizadores | Violeta |
| Maestro | Verde menta |

No utilizar fondos completamente coloreados para identificar instrumentos.

Respetar los nombres, colores personalizados, agrupaciones y configuraciones que el usuario ya tenga guardados.

#### Canal maestro

- Mantenerlo fijo en el extremo derecho.
- Utilizar una separación ligeramente más visible.
- Nombre en verde menta.
- Valor de volumen en verde menta.
- Fader identificado con el mismo color.
- Medidor estéreo cuando corresponda.
- Indicador de saturación claramente visible.
- Evitar repetir innecesariamente el nombre «Maestro».

### 7. Implementar dos modos de operación

Aprovechar el selector de edición existente para crear dos experiencias diferenciadas.

## Modo Edición

Destinado a preparar canciones, configurar secuencias, grabar indicaciones y realizar ajustes técnicos.

Debe mostrar todas las herramientas disponibles.

## Modo En vivo

Destinado a operar la aplicación durante una presentación musical.

Debe reducir al mínimo las distracciones visuales y prevenir modificaciones accidentales.

| Funcionalidad | Edición | En vivo |
|---|:---:|:---:|
| Reproducción | Sí | Sí |
| Forma de onda | Sí | Sí |
| Indicaciones musicales | Sí | Sí |
| Sección actual y siguiente | Sí | Sí |
| Cuenta regresiva | Sí | Sí |
| Setlist | Sí | Sí |
| Faders | Sí | Sí |
| Medidores de señal | Sí | Sí |
| Mute y Solo | Sí | Sí |
| Canal maestro | Sí | Sí |
| Ganancias individuales | Sí | Oculto |
| Asignación de salidas | Sí | Oculto |
| Crear indicaciones | Sí | Oculto |
| Editar indicaciones | Sí | Bloqueado |
| Eliminar canciones | Sí | Bloqueado |
| Reordenar canciones | Sí | Bloqueado |
| Agregar canciones | Sí | Oculto |
| Deshacer y rehacer | Sí | Oculto |
| Configurar pulso | Sí | Oculto |
| Configurar voces | Sí | Oculto |
| Alertas importantes | Sí | Sí |

En modo En vivo, aprovechar el espacio liberado por los controles ocultos para ampliar la longitud de los faders y mejorar la legibilidad.

Eliminar también la barra intermedia de herramientas de edición cuando no sea necesaria.

El cambio entre ambos modos debe realizarse sin interrumpir la reproducción, modificar volúmenes, reiniciar el motor de audio ni alterar las posiciones musicales.

### 8. Rediseño de menús y ventanas emergentes

Aplicar el mismo lenguaje visual minimalista a todos los menús secundarios de la aplicación.

Utilizar como referencia el diseño aprobado del menú «Editar indicación».

#### Principios

- Ventanas compactas.
- Fondo oscuro uniforme.
- Etiquetas alineadas a la izquierda.
- Valores seleccionados alineados a la derecha.
- Menús desplegables discretos.
- Separadores horizontales sutiles.
- Evitar controles permanentemente visibles cuando su uso sea ocasional.
- Utilizar revelado progresivo de opciones avanzadas.
- Una única acción principal destacada en verde.
- Acciones destructivas en rojo.
- Opciones secundarias agrupadas en un menú de tres puntos.

#### Menú Editar indicación

Conservar únicamente los siguientes elementos visibles inicialmente.

| Control | Comportamiento |
|---|---|
| Tiempo musical | Despliega ajustes de precisión |
| Tipo | Lista base, Propias y Solo conteo |
| Indicación | Seleccionar o crear una indicación |
| Reproducción | Escuchar la indicación |
| Anticipación | Seleccionar anticipación |
| Conteo | Seleccionar conteo previo |
| Micrófono | Opciones de grabación y entrada |
| Tres puntos | Copiar, duplicar y eliminar |
| Cancelar | Cerrar sin guardar |
| Guardar | Confirmar modificaciones |

Cuando se seleccione «Solo conteo», ocultar automáticamente los controles que no correspondan a ese tipo de indicación.

Aplicar esta misma filosofía a configuración de audio, biblioteca, tonalidad, salidas y demás ventanas.

### 9. Adaptabilidad a diferentes pantallas

La interfaz debe ser completamente adaptable a diferentes resoluciones.

Optimizar especialmente para:

- 1280 × 720.
- 1440 × 900.
- 1920 × 1080.
- 2048 × 1152.
- 2560 × 1440.
- 3840 × 2160.

Evitar tamaños rígidos que provoquen recortes, superposiciones o espacios vacíos innecesarios.

Utilizar el espacio lógico disponible de la ventana en puntos de macOS, respetando el escalado Retina y HiDPI.

Permitir ajustar verticalmente la proporción entre la forma de onda y el mezclador mediante un separador arrastrable.

Guardar esta preferencia entre sesiones.

Distribución inicial sugerida:

| Sección | Espacio vertical |
|---|---:|
| Barra superior | 8% |
| Setlist | 6% |
| Forma de onda e indicaciones | 41% |
| Mezclador | 45% |

Estos porcentajes son orientativos y deben adaptarse al tamaño disponible y al modo seleccionado.

### 10. Animaciones y comportamiento

Incorporar animaciones discretas y rápidas.

- Transiciones entre 120 y 200 ms.
- Cambios suaves entre estados.
- Retroalimentación visual al colocar el cursor sobre controles.
- Expansión y contracción fluida de paneles.
- Evitar animaciones innecesarias durante la reproducción.
- Mantener la sincronización exacta entre audio, cabezal, indicaciones y temporizadores.

La prioridad absoluta debe ser la estabilidad del audio.

### 11. Restricciones técnicas

**No modificar ni reconstruir innecesariamente el motor de audio existente.**

Preservar:

- Sincronización multipista.
- Enrutamiento de audio.
- Configuración de la Arturia MiniFuse 4.
- Asignaciones de salidas independientes.
- Ganancias.
- Volúmenes.
- Mute y Solo.
- Click Track.
- Indicaciones de voz.
- Anticipaciones y conteos.
- Marcadores musicales.
- Tonalidades.
- Configuración de BPM.
- Setlists.
- Biblioteca.
- Persistencia de datos.
- Atajos de teclado.
- Funcionalidades de reproducción existentes.

No sustituir datos reales por valores simulados.

No eliminar funcionalidades para conseguir una apariencia más limpia. Las funciones secundarias deben reorganizarse, agruparse u ocultarse según el contexto.

Evitar que las actualizaciones visuales provoquen reconstrucciones innecesarias de toda la interfaz, consumo excesivo de CPU, aumento de latencia o interrupciones de audio.

### 12. Implementación y comprobación

Antes de comenzar, inspecciona la arquitectura actual del proyecto e identifica los componentes responsables de cada sección.

Implementa los cambios de manera modular y progresiva.

1. Sistema visual y componentes reutilizables.
2. Barra superior.
3. Setlist.
4. Forma de onda.
5. Indicaciones musicales.
6. Mezclador.
7. Modo En vivo.
8. Menús secundarios.
9. Adaptabilidad y optimización.
10. Pruebas de regresión.

Compila la aplicación y comprueba el funcionamiento de cada componente.

Verifica especialmente que:

- No existan elementos superpuestos.
- No desaparezcan pistas.
- No existan espacios vacíos injustificados.
- Los cambios de modo no afecten la reproducción.
- Los indicadores correspondan al audio real.
- Las canciones existentes conserven su configuración.
- La interfaz funcione correctamente con diferentes cantidades de pistas.
- Se mantenga la estabilidad durante la reproducción.
- Los controles ocultos en modo En vivo vuelvan a estar disponibles en modo Edición.

Entrega un resumen de los cambios realizados, los archivos modificados y las pruebas ejecutadas. Indica cualquier aspecto que requiera comprobación con hardware físico.

### Objetivo final

La aplicación debe transmitir sencillez, precisión, estabilidad y profesionalismo.

Durante una presentación en vivo, el operador debe poder responder inmediatamente estas tres preguntas:

- **¿Dónde estamos?**
- **¿Qué viene después?**
- **¿Cuánto falta para el cambio?**

Toda la jerarquía visual de la aplicación debe construirse alrededor de estas tres preguntas.

Utiliza la imagen adjunta como referencia estética y de distribución, respetando siempre la cantidad real de canales, los controles y las funcionalidades del proyecto existente.

**Implementa los cambios directamente sobre el proyecto actual. No te limites a generar una propuesta, una maqueta o una descripción del rediseño.**
