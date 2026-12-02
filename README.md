<p align="center">
  <img src="assets/identidad-2026-11/personaje.png" width="180" alt="Gato Chismoso">
</p>

# Gato Chismoso

Grabador nativo para macOS que conserva los dos lados de una llamada y puede transcribirlos automáticamente.

- micrófono seleccionado
- audio que reproduce la Mac mediante ScreenCaptureKit
- stems separados y mezcla final en M4A
- transcripción con ElevenLabs Scribe v2 u OpenAI
- nombre obligatorio antes de grabar, compartido por audio y transcript
- progreso real de subida y tiempo de espera durante el procesamiento remoto
- visor para buscar, copiar y renombrar transcripts junto con sus audios vinculados
- medidores y alertas independientes para ambas fuentes
- app visible en el Dock y en la barra de menús, con ventana opcionalmente flotante

No depende de BlackHole, ffmpeg, Node ni modelos locales pesados. Captura audio del sistema, pero no guarda video de la pantalla.

## Estado

Build local 12 con transcripción por tramos, marcas durante la llamada y tareas con cita en Llama Encargada. La mesa muestra los dos canales y medidores RMS en dBFS. Permite filtrar por participante, localizar una cita con su hora y reproducirla desde el texto. Incluye biblioteca de conversaciones, búsqueda por nombre sin tildes, filtro Con texto, reproductor para audio sin transcripción y lector con audio, timestamps clicables y velocidad ajustable. Apariencia Sistema/Claro/Oscuro en Ajustes.

Atajos: ⌘R abre el formulario de grabación, ⌘S detiene y guarda, ⌘T abre transcripciones, ⌘F busca dentro del transcript y ⌘, abre ajustes.

Pruebas de workspace: `bash scripts/test-workspace.sh`. Para inspeccionar una biblioteca aislada: `open -n "dist/Gato Chismoso.app" --args --preview-directory "/ruta/a/fixtures"`. Usa subcarpetas `audio` y `text`, preferencias separadas y el proveedor de transcripción inicialmente desactivado. El botón de grabación sigue siendo real.

Alpha técnica Universal 2 para macOS 13 o posterior. La build todavía usa firma ad hoc y no está notarizada por Apple.

## Instalar una versión publicada

El código de esta rama corresponde a la build 12. La página de versiones identifica la build disponible para descargar.

1. Descarga el ZIP desde [Releases](https://github.com/spookfrook/gato-chismoso/releases).
2. Mueve `Gato Chismoso.app` a `/Applications`.
3. Elimina la cuarentena de esta alpha y ábrela:

```bash
xattr -dr com.apple.quarantine "/Applications/Gato Chismoso.app"
open "/Applications/Gato Chismoso.app"
```

En el primer uso, macOS pedirá acceso al micrófono y a `Screen & System Audio Recording`. Después de activar el segundo permiso, pulsa `Reabrir app` dentro del tutorial.

La build publicada incluye `arm64` y `x86_64`, por lo que funciona de forma nativa en Apple Silicon e Intel.

## Compilar

Requisitos:

- macOS 13 o posterior
- Xcode Command Line Tools con Swift 5.8 o posterior

Build nativa para la arquitectura de la Mac actual:

```bash
./scripts/build-app.sh
```

Build Universal 2, cuando el toolchain instalado soporte ambas arquitecturas:

```bash
GATO_ARCHES="arm64 x86_64" ./scripts/build-app.sh
```

Instalación local:

```bash
./scripts/install-app.sh
```

La aplicación resultante queda en `dist/Gato Chismoso.app`.

Para generar el ZIP Universal 2 y su checksum:

```bash
./scripts/package-release.sh 1.0.0-alpha.4
```

Para firmar con una identidad propia:

```bash
GATO_SIGN_IDENTITY="Developer ID Application: Example" ./scripts/build-app.sh
```

## Configuración

Valores iniciales:

- grabaciones: `~/files/m4a`
- transcripts: `~/files/transcripts`
- idioma: español
- speakers esperados: deteccion automatica

Las carpetas, el micrófono, el proveedor y la API key se cambian desde Configuración.
En el visor de transcripts, el menú `Speakers` permite corregir los nombres en el TXT sin modificar el JSON original del proveedor.

Al pulsar Record, `Cmd+R` o `Empezar grabación`, la app pide un nombre. Conserva el título escrito en el transcript y el health JSON, y usa un slug seguro en los archivos. Por ejemplo, `Demo con Alex` produce una base como:

```text
gato-chismoso-demo-con-alex--20000115-143012-123
```

Para corregir una conversación anterior, usa `Opciones > Renombrar conversación` en el lector. Para una grabación que no tenga transcript, usa `Biblioteca > Renombrar grabación` y elige su M4A. La operación comprueba colisiones y mueve juntos mix, stems, health JSON, TXT y JSON del proveedor. Las rutas antiguas dejan de funcionar, por lo que la app siempre pide una acción explícita y nunca migra archivos automáticamente.

La app intenta usar el Data Protection Keychain. Una build ad hoc sin los entitlements de Apple usa como fallback `~/Library/Application Support/Gato Chismoso/credentials.plist` con permisos `0600`. Cada persona debe introducir sus propias credenciales.

Las carpetas de grabaciones y transcripts se protegen con permisos `0700`. Los archivos que crea Gato Chismoso usan permisos `0600`. Al abrir esta versión, la app corrige también los permisos de archivos anteriores cuyo nombre comienza por `gato-chismoso-` dentro de las carpetas configuradas.

Proveedores disponibles:

- ElevenLabs Scribe v2
- OpenAI `gpt-4o-transcribe-diarize`
- sin transcripción

## Archivos generados

Para una grabación con base `<nombre-seguro--id>`:

```text
~/files/m4a/<nombre-seguro--id>.m4a
~/files/m4a/<nombre-seguro--id>-mic.m4a
~/files/m4a/<nombre-seguro--id>-system.m4a
~/files/m4a/<nombre-seguro--id>-health.json
~/files/transcripts/<nombre-seguro--id>-raw.txt
~/files/transcripts/<nombre-seguro--id>-transcription.json
```

Si una fuente se desconecta, Gato Chismoso conserva la pista disponible y registra el problema en el archivo de salud. La mezcla compensa el desfase de inicio entre el micrófono y ScreenCaptureKit.

La transcripción continúa como trabajo independiente después de guardar el audio. La interfaz muestra porcentaje durante la subida y tiempo transcurrido mientras el proveedor procesa el archivo, ya que esa fase no ofrece un porcentaje verificable.

## Durante la llamada

**Transcribir hasta aquí** procesa el audio acumulado mientras la grabación continúa. Puedes ver los últimos turnos en la mesa, copiar el texto o abrir el lector. La siguiente pulsación añade el tramo nuevo al mismo documento y conserva los tiempos desde el comienzo de la llamada. Si el audio supera el límite de OpenAI, la app lo divide y guarda los fragmentos completados para un posible reintento. Un error deja disponible el último corte guardado.

En **Ajustes → Transcripción**, elige el proveedor y configura su clave. **Completar la transcripción al detener la grabación** controla el envío final. Desactívalo para transcribir únicamente a petición. Los proveedores asignan voces por separado en cada fragmento. Las etiquetas indican el número de tramo para que puedas identificar a los participantes en el lector.

**Marca esto** guarda el punto situado cinco segundos antes de la pulsación. El atajo global ⌃⌥⌘G funciona mientras Gato graba. En el lector y en la ventana de audio, cada marca lleva a ese instante. Las marcas se conservan por identificador en la carpeta privada `.gato-marcas` dentro de la carpeta de grabaciones.

Desde un turno del lector, **Crear tarea en Llama** abre un borrador que puedes editar y asignar a un proyecto. La tarea conserva la cita, el hablante y un enlace de vuelta al segundo de la grabación, incluso si cambias su título. Al seleccionar parte de un turno, se usa el tiempo de la primera palabra cuando está disponible. En los demás casos el borrador indica que apunta al inicio del turno. Llama guarda al confirmar el borrador.

Con la integración activada en **Lirón Sereno**, empezar a grabar pausa la mezcla y congela el tiempo que quedaba. Al terminar la captura aparece la opción de retomarla. Para coordinarse, Lirón solo consulta si hay una grabación en curso.

## Recuperar una captura interrumpida

Las dos pistas PCM se conservan por separado durante la grabación. Una captura que no llegó a guardarse por completo deja una carpeta de recuperación en `~/Library/Application Support/Gato Chismoso/Recuperacion/`. Para reconstruir una sesión cerrada, indica su carpeta y un destino nuevo. La recuperación conserva los fragmentos originales.

```bash
"/Applications/Gato Chismoso.app/Contents/MacOS/gato-chismoso" recover "CARPETA_DE_SESION" "DESTINO_NUEVO"
```

## Verificar

```bash
./scripts/test.sh
./scripts/package-release.sh 1.0.0-alpha.4
codesign --verify --deep --strict "dist/Gato Chismoso.app"
cd dist && shasum -a 256 -c Gato-Chismoso-1.0.0-alpha.4-macos-universal.zip.sha256
```

## CLI

```bash
"/Applications/Gato Chismoso.app/Contents/MacOS/gato-chismoso" doctor

"/Applications/Gato Chismoso.app/Contents/MacOS/gato-chismoso" record \
  --duration 10 \
  --no-transcribe \
  --name prueba
```

Opciones principales:

```text
--name NAME
--duration SECONDS
--no-transcribe
--provider elevenlabs|openai|none
--lang es
--speakers COUNT
--recordings-dir PATH
--transcripts-dir PATH
```

En CLI, `--name` es el título humano. Gato Chismoso lo normaliza y genera la base segura con un identificador temporal, igual que la app. Si omites `--speakers`, la diarizacion detecta automaticamente cuantas voces hay.

## Privacidad

Las grabaciones y transcripciones se guardan en las carpetas elegidas. Al pedir un corte se envía ese tramo al proveedor configurado. Si activas la transcripción al terminar, se envía el audio pendiente. Las marcas se guardan localmente. Comprueba las reglas de consentimiento aplicables antes de grabar o procesar una llamada.
