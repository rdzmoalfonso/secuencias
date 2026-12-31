# Reglas para trabajar en Secuencias

Las siguen todas las IAs que trabajan aquí (Antigravity y Claude). La rama `main` de GitHub es la única base.

## Al empezar

1. Revisa `git status`. Si hay cambios sin guardar que no hiciste, no los borres ni los escondas: pregunta al usuario.
2. Descarga lo último: `git fetch origin`, `git switch main` y `git pull --ff-only`. Si algo falla, detente y avisa.
3. Lee `CAMBIOS.md` y `PENDIENTES.md` antes de tocar código.

No partas de otra rama, de un release, de un `.app` ni de una copia anterior. `interfaz-consola` y `version-0.5` ya están incluidas en `main`.

## Mientras trabajas

- Por turnos: solo una IA a la vez. Si `main` cambió desde que empezaste, incorpora esos cambios antes de subir los tuyos.
- No quites funciones ni arreglos que ya están. Si algo parece sobrar, pregunta.
- No toques `App/dist` (apps guardadas del usuario) ni `~/Library/Application Support/Secuencias` (su biblioteca real). Prueba con una copia de los datos.
- El repositorio es público: no subas canciones, biblioteca, grabaciones propias, claves, certificados ni datos personales.

## Al terminar

1. Corre las pruebas: `swift test --package-path Packages/SequenceCore` y `swift test --package-path App`. No subas código que falle.
2. Anota lo hecho y lo que no pudiste comprobar en `CAMBIOS.md`, con lo más reciente arriba. Actualiza `PENDIENTES.md`.
3. Haz commit y `git push origin main`. Nunca uses `--force`. Si GitHub rechaza el envío, descarga lo nuevo e incorpóralo.

**Cada envío a `main` publica una versión descargable si pasa las pruebas.** Si solo cambiaste documentos, pon `[skip ci]` en el mensaje del commit para que no se publique nada.
