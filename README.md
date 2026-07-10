<p align="center">
  <img src="assets/gato-chismoso-icon.png" width="180" alt="Gato Chismoso">
</p>

# Gato Chismoso

Grabador nativo para macOS que conserva los dos lados de una llamada y puede transcribirlos automáticamente.

- micrófono seleccionado
- audio que reproduce la Mac mediante ScreenCaptureKit
- stems separados y mezcla final en M4A
- transcripción con ElevenLabs Scribe v2 u OpenAI
- medidores y alertas independientes para ambas fuentes
- app de barra de menús con ventana opcionalmente flotante

No depende de BlackHole, ffmpeg, Node ni modelos locales pesados. Captura audio del sistema, pero no guarda video de la pantalla.

## Estado

Alpha técnica Universal 2 para macOS 13 o posterior. La build publicada todavía usa firma ad hoc y no está notarizada por Apple.

## Instalar la alpha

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
./scripts/package-release.sh 1.0.0-alpha.1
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
- speakers esperados: 2

Las carpetas, el micrófono, el proveedor y la API key se cambian desde Configuración.

La app intenta usar el Data Protection Keychain. Una build ad hoc sin los entitlements de Apple usa como fallback `~/Library/Application Support/Gato Chismoso/credentials.plist` con permisos `0600`. Cada persona debe introducir sus propias credenciales.

Proveedores disponibles:

- ElevenLabs Scribe v2
- OpenAI `gpt-4o-transcribe-diarize`
- sin transcripción

## Archivos generados

Para una grabación llamada `<nombre>`:

```text
~/files/m4a/<nombre>.m4a
~/files/m4a/<nombre>-mic.m4a
~/files/m4a/<nombre>-system.m4a
~/files/m4a/<nombre>-health.json
~/files/transcripts/<nombre>-raw.txt
~/files/transcripts/<nombre>-transcription.json
```

Si una fuente se desconecta, Gato Chismoso conserva la pista disponible y registra el problema en el archivo de salud. La mezcla compensa el desfase de inicio entre el micrófono y ScreenCaptureKit.

## Verificar

```bash
./scripts/test.sh
./scripts/build-app.sh
codesign --verify --deep --strict "dist/Gato Chismoso.app"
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
--speakers 2
--recordings-dir PATH
--transcripts-dir PATH
```

## Privacidad

Las grabaciones y transcripts permanecen en las carpetas elegidas. Solo el audio final se envía al proveedor seleccionado cuando la transcripción está habilitada. Comprueba las reglas de consentimiento aplicables antes de grabar una llamada.
