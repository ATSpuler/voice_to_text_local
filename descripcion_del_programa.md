# Sistema local de voz a texto

Sistema de dictado con el micrófono del Mac y transcripción remota mediante
Whisper (faster-whisper / CTranslate2). El mismo servidor sirve de backend STT
para VtV, de modo que la GPU mantiene un solo modelo.

## Configuración actual

- **Servidor:** Debian, NVIDIA RTX 4090, driver 560.35.03.
- **Acceso:** Tailscale; servidor actual `100.81.151.98`, puerto 8000.
- **Cliente:** macOS 10.15.8 (Catalina), Python 3.9 y FFmpeg con AVFoundation.
- **Modelo:** Whisper `large-v3` con faster-whisper, `int8_float16` en CUDA;
  detección automática del idioma. `VOICE_MODEL=turbo` está disponible pero
  rompe la compuerta F1 de VtV con ruido real.
- **Idioma:** la API usa `task="transcribe"`; conserva el idioma hablado y no
  traduce al inglés.

## Uso

En el servidor, preparar el entorno y arrancar:

```bash
bash setup_server_fixed.sh
.venv/bin/python server.py
```

En el Mac, instalar `requests` en el entorno Python existente. SQLite viene con
Python (`sqlite3`), por lo que no se necesita APSW ni PyAudio. FFmpeg debe
incluir soporte AVFoundation y la aplicación de terminal necesita permiso para
usar el micrófono.

Clientes disponibles:

- `client_simple.py`: grabación, archivos e historial.
- `client_simple_toggle.py`: grabación con tecla `c`; copia el texto con
  `pbcopy`.
- `client_streaming.py`: transcripción continua en fragmentos de 5 segundos.

El Mac debe poder alcanzar el servidor por Tailscale. La URL predeterminada es
`http://100.81.151.98:8000`; se puede cambiar con `VOICE_SERVER_URL`.

Cuando la app nativa administra la conexión SSH, usa exclusivamente la sesión
tmux `voice_server_native`. La inicia como máximo una vez durante cada ejecución
de la app y la detiene al elegir **Quit Voice to Text**. Si el proceso se mata
desde el servidor, la app no lo vuelve a iniciar; para arrancarlo otra vez hay
que cerrar y abrir la app de forma explícita. Los procesos iniciados manualmente
o por otros usuarios no se detienen desde la app.

## Recuperación verificada

El entorno del servidor está instalado con faster-whisper 1.2.1 y CTranslate2
4.9.2; PyTorch 2.7.1+cu126 queda para el rollback con openai-whisper. CUDA
detecta la RTX 4090 y Whisper `large-v3` se cargó correctamente en GPU (unos
1,9 GB de VRAM); las pruebas de `/transcribe` y `/transcribe/pcm` pasaron con
grabaciones humanas reales. El proceso se detuvo al terminar la prueba. La
grabación en vivo aún debe comprobarse en el Mac con macOS Catalina.
