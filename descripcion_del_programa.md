# Sistema local de voz a texto

Sistema de dictado con el micrófono del Mac y transcripción remota mediante
OpenAI Whisper.

## Configuración actual

- **Servidor:** Debian, NVIDIA RTX 4090, driver 560.35.03.
- **Acceso:** Tailscale; servidor actual `100.81.151.98`, puerto 8000.
- **Cliente:** macOS 10.15.8 (Catalina), Python 3.9 y FFmpeg con AVFoundation.
- **Modelo:** Whisper `turbo`; detección automática del idioma.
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

El entorno del servidor está instalado con PyTorch 2.7.1+cu126, compatible con
el driver 560 sin cambiar el driver. CUDA detecta la RTX 4090 y Whisper Turbo
se cargó correctamente en GPU; la prueba de los endpoints de estado pasó. El
proceso se detuvo al terminar la prueba. La grabación real aún debe comprobarse
en el Mac con macOS Catalina.
