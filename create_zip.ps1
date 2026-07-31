# AF-El-Master-De-La-Tecno-Banda
AF El Máster de la Tecnobanda es un intérprete, productor musical independiente y creador de contenido mexicano apasionado por preservar la historia y el sentimiento de la tecnobanda y el baile de la quebradita.  Desde su estudio independiente desarrolla grabaciones, versiones musicales y composiciones propias utilizando sus conocimientos digitales
# create_zip.ps1
# Ejecuta en PowerShell (Windows) para crear los archivos y empaquetarlos en un ZIP.
# Uso: powershell -ExecutionPolicy Bypass -File .\create_zip.ps1

$root = Join-Path $PWD "audacity-hotfolder-mastering"
if (Test-Path $root) { Remove-Item -Recurse -Force $root }
New-Item -ItemType Directory -Path $root | Out-Null

function write-file($relpath, $content) {
  $full = Join-Path $root $relpath
  $dir = Split-Path $full -Parent
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  # UTF8 without BOM
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
  [System.IO.File]::WriteAllBytes($full, $bytes)
  Write-Host "Creado:" $relpath
}

# hotfolder-watcher.js
write-file "hotfolder-watcher.js" @'
// hotfolder-watcher.js
// Node watcher para Windows (usa .env). Requiere: npm install chokidar dotenv
const chokidar = require('chokidar');
const { spawn } = require('child_process');
const path = require('path');
const fs = require('fs');
require('dotenv').config();

const IN = process.env.INCOMING_DIR || 'C:\\Mastering\\incoming';
const WORK = process.env.WORK_DIR || 'C:\\Mastering\\work';
const PYTHON = process.env.PYTHON_CMD || 'python'; // ajusta si usas python3

if (!fs.existsSync(IN)) fs.mkdirSync(IN, { recursive: true });
if (!fs.existsSync(WORK)) fs.mkdirSync(WORK, { recursive: true });

console.log('Watcher iniciado. Incoming:', IN, 'Work:', WORK);

const watcher = chokidar.watch(IN, { persistent: true, ignoreInitial: true });
watcher.on('add', filePath => {
  try {
    const filename = path.basename(filePath);
    const workFile = path.join(WORK, filename);
    fs.renameSync(filePath, workFile);
    console.log('Archivo detectado y movido a:', workFile);

    // Llamar al controlador Python que usa mod-script-pipe
    const py = spawn(PYTHON, [path.join(__dirname, 'audacity_pipe.py'), workFile], { stdio: 'inherit' });

    py.on('error', err => console.error('Error al ejecutar Python:', err));
    py.on('close', code => {
      console.log('Proceso de Audacity terminó con código', code);
      // El script Python llamará al postprocess/upload cuando termine.
    });
  } catch (err) {
    console.error('Error en watcher:', err);
  }
});
'@

# audacity_pipe.py
write-file "audacity_pipe.py" @'
#!/usr/bin/env python
# audacity_pipe.py
# Controlador para Audacity mod-script-pipe en Windows.
# Uso: python audacity_pipe.py "C:\Mastering\work\track.wav"
import os, sys, time

# Rutas de pipe en Windows (mod-script-pipe)
TO_PIPE  = r'\\.\pipe\ToSrvPipe'
FROM_PIPE = r'\\.\pipe\FromSrvPipe'

def send_cmd(cmd, timeout=5.0):
    """Enviar comando a Audacity y leer respuesta (simplificado)."""
    try:
        # escribir comando
        with open(TO_PIPE, 'w', encoding='utf-8', newline='\n') as w:
            w.write(cmd + '\n')
            w.flush()
    except Exception as e:
        return False, f'Error escribiendo en pipe: {e}'

    # esperar breve y leer todo lo que haya
    end = time.time() + timeout
    resp = ''
    while time.time() < end:
        try:
            with open(FROM_PIPE, 'r', encoding='utf-8') as r:
                data = r.read()
                if data:
                    resp += data
                    # Heurística: si vemos 'OK' o 'Export', asumimos final
                    if 'OK' in data or 'Export' in data or 'Exported' in data:
                        break
        except Exception:
            pass
        time.sleep(0.2)
    return True, resp

def main():
    if len(sys.argv) < 2:
        print('Uso: audacity_pipe.py <ruta_al_archivo>')
        return 2
    infile = os.path.abspath(sys.argv[1])
    if not os.path.exists(infile):
        print('Archivo no encontrado:', infile)
        return 3

    # Nombre de salida provisional generado por Audacity
    base, ext = os.path.splitext(infile)
    provisional = f"{base}_MASTER.wav"

    print('Importando a Audacity:', infile)
    ok, r = send_cmd(f'Import2: Filename=\"{infile}\"')
    print('Import resp:', ok, r)

    time.sleep(0.5)

    # Ejecutar Macro en Audacity; asegúrate de que la Macro existe con este nombre.
    MACRO_NAME = os.environ.get('AUDACITY_MACRO', 'MUSEFX-MASTER')
    print('Ejecutando Macro:', MACRO_NAME)
    ok, r = send_cmd(f'Macro: {MACRO_NAME}')
    print('Macro resp:', ok, r)

    # Esperar un poco para que procese (si tu Macro incluye procesos largos, aumenta el sleep)
    time.sleep(2)

    print('Exportando WAV provisional:', provisional)
    ok, r = send_cmd(f'Export2: Filename=\"{provisional}\"')
    print('Export resp:', ok, r)

    # Cerrar proyecto en Audacity para liberar memoria
    send_cmd('ProjectClose:')

    # Llamar al postprocesador Python para convertir/limpiar y subir
    # Asumimos que postprocess_and_upload.py está en la misma carpeta
    postscript = os.path.join(os.path.dirname(__file__), 'postprocess_and_upload.py')
    if os.path.exists(postscript):
        print('Llamando postprocess/upload...')
        ret = os.system(f'"{sys.executable}" "{postscript}" "{provisional}"')
        print('postprocess returned', ret)
    else:
        print('No se encontró postprocess_and_upload.py, termina aquí.')

    print('Hecho.')
    return 0

if __name__ == '__main__':
    sys.exit(main())
'@

# postprocess_and_upload.py
write-file "postprocess_and_upload.py" @'
#!/usr/bin/env python
# postprocess_and_upload.py
# Convierte a WAV 44.1k/24bit sin metadata y sube a S3 usando boto3.
# Requiere: pip install boto3
import os, sys, subprocess, boto3
from botocore.exceptions import ClientError

# Config desde env
S3_BUCKET = os.environ.get('S3_BUCKET')
S3_PREFIX = os.environ.get('S3_PREFIX','masters')
AWS_REGION = os.environ.get('AWS_REGION','us-east-1')
PRESIGN_EXPIRES = int(os.environ.get('PRESIGN_EXPIRES','604800'))  # 7 días

def ffmpeg_convert(infile, outfile):
    cmd = [
        'ffmpeg', '-y', '-i', infile,
        '-map_metadata', '-1',
        '-ar', '44100', '-ac', '2',
        '-c:a', 'pcm_s24le',
        outfile
    ]
    print('Ejecutando ffmpeg:', ' '.join(cmd))
    subprocess.check_call(cmd)

def upload_and_presign(localfile, bucket, key, region, expires):
    s3 = boto3.client('s3', region_name=region)
    print('Subiendo a S3:', bucket, key)
    s3.upload_file(localfile, bucket, key)
    url = s3.generate_presigned_url('get_object', Params={'Bucket': bucket, 'Key': key}, ExpiresIn=expires)
    return url

def main():
    if len(sys.argv) < 2:
        print('Uso: postprocess_and_upload.py <archivo_master_provisional.wav>')
        return 2
    provisional = os.path.abspath(sys.argv[1])
    if not os.path.exists(provisional):
        print('Archivo provisional no existe:', provisional)
        return 3

    final = provisional.replace('_MASTER.wav','_MASTER_44.1k_24bit.wav')
    try:
        ffmpeg_convert(provisional, final)
    except subprocess.CalledProcessError as e:
        print('ffmpeg falló:', e)
        return 4

    if not S3_BUCKET:
        print('S3_BUCKET no configurado. Archivo final queda en:', final)
        return 0

    key = f"{S3_PREFIX}/{os.path.basename(final)}"
    try:
        url = upload_and_presign(final, S3_BUCKET, key, AWS_REGION, PRESIGN_EXPIRES)
        print('URL prefirmada (entrega):', url)
        # Aquí puedes integrar envío de email o webhook con la URL
    except ClientError as e:
        print('Error subiendo a S3:', e)
        return 5

    return 0

if __name__ == '__main__':
    sys.exit(main())
'@

# .env.example
write-file ".env.example" @'
# .env.example - copia a .env y edita
INCOMING_DIR=C:\\Mastering\\incoming
WORK_DIR=C:\\Mastering\\work
OUTPUT_DIR=C:\\Mastering\\deliverables
PYTHON_CMD=python
AUDACITY_MACRO=MUSEFX-MASTER

# AWS S3 (opcional)
S3_BUCKET=your-bucket-name
S3_PREFIX=masters
AWS_REGION=us-east-1
PRESIGN_EXPIRES=604800
'@

# README.md
write-file "README.md" @'
README - Automatización Audacity (Windows 10 64-bit)
---------------------------------------------------

Resumen
- Hotfolder automático que detecta archivos, abre Audacity via mod-script-pipe, aplica la Macro MUSEFX-MASTER, exporta un WAV provisional, convierte a WAV 44.1k/24-bit sin metadata, sube a S3 y genera URL prefirmado.

Requisitos (Windows)
1) Audacity (versión reciente) instalado.
2) Activar mod-script-pipe en Audacity:
   - Abrir Audacity -> Edit -> Preferences -> Modules / Scripting -> activar mod-script-pipe (si no aparece, revisa la versión o instala la build con scripting).
   - Reiniciar Audacity.
3) Crear Macro:
   - Tools -> Macros -> New -> nombre: MUSEFX-MASTER
   - Añadir los efectos que uses (Normalize, EQ, Limiter, etc.). Probar manualmente.
4) Instalar Python 3 y pip (https://www.python.org/downloads/)
   - pip install boto3
5) Instalar Node.js (https://nodejs.org/)
   - npm install chokidar dotenv
6) Instalar ffmpeg y añadir a PATH (https://ffmpeg.org/)
7) Configurar AWS credentials (opcional si usarás S3):
   - Instalar AWS CLI o crear %USERPROFILE%\\.aws\\credentials con AWS_ACCESS_KEY_ID y AWS_SECRET_ACCESS_KEY
   - Alternativamente, usa variables de entorno AWS_*
8) Copia .env.example a .env y ajusta rutas / S3 bucket.

Ejecución de prueba
1) Coloca un WAV de prueba en la carpeta INCOMING_DIR.
2) En una consola PowerShell (en la carpeta del proyecto):
   node hotfolder-watcher.js
3) Observa que el watcher mueve el archivo, Audacity lo importa y procesa, y que en consola se muestre la URL prefirmada al terminar.

Ejecutar como servicio en Windows
- Para producción usa NSSM (Non-Sucking Service Manager) o crea una tarea programada que ejecute node hotfolder-watcher.js al iniciar sesión.

Notas y recomendaciones
- Ajusta los sleeps en audacity_pipe.py si tu Macro tarda mucho.
- Asegúrate de que todos los plugins que uses estén instalados y licenciados en esa máquina.
- Mantén las credenciales fuera del repo (.env y variables de entorno).
- Si quieres notificaciones por email, puedo añadir integración con SES / SMTP / webhook.

Soporte
- Si quieres, creo el repo en GitHub y subo estos archivos para que clones directamente.
- Si quieres que haga la configuración remota (ej. crear bucket S3, añadir servicio Windows), dime y lo coordinamos.

Fin README
'@

# package.json
write-file "package.json" @'
{
  "name": "audacity-hotfolder-mastering",
  "version": "1.0.0",
  "description": "Hotfolder automation for Audacity mastering (Windows)",
  "main": "hotfolder-watcher.js",
  "scripts": {
    "start": "node hotfolder-watcher.js"
  },
  "author": "",
  "license": "MIT",
  "dependencies": {
    "chokidar": "^3.5.3",
    "dotenv": "^16.3.1"
  }
}
'@

# Crear ZIP
$zip = Join-Path $PWD "audacity-hotfolder-mastering.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $root "*") -DestinationPath $zip -Force
Write-Host "ZIP creado en:" $zip
Write-Host "Proceso terminado. Extrae el ZIP y sigue README.md para configuración."
