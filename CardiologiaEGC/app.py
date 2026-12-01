"""Centro Cardiológico - API de análisis de ECG con IA (ONNX Runtime).

Modelo: ECG_ResNet1D entrenado sobre PTB-XL (5 clases). Se exportó a ONNX
para que el bundle en Vercel sea pequeño (~50 MB en vez de ~735 MB con
PyTorch) y la inferencia en CPU sea rápida.

Uso académico/demostrativo: NO es un diagnóstico médico y no sustituye la
valoración de un cardiólogo.
"""

from fastapi import FastAPI, UploadFile, File, HTTPException, Header
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import HTMLResponse
import hmac
import os
from typing import Optional

import numpy as np
import onnxruntime as ort

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
MODEL_PATH = os.path.join(BASE_DIR, "modelo_ecg.onnx")

# Clave compartida con el backend Node. Si está definida, /api/analizar-ecg
# exige el header x-ecg-key. El frontend nunca llama directo a este servicio:
# el backend valida el JWT del médico y reenvía el CSV.
SERVICE_KEY = os.environ.get("ECG_SERVICE_KEY", "").strip()

# CORS restringido: el servicio es server-to-server, pero se listan los
# orígenes de la app para pruebas locales/despliegue.
ALLOWED_ORIGINS = [
    origen.strip()
    for origen in os.environ.get(
        "ECG_ALLOWED_ORIGINS",
        "https://consultorioclinico-2026.web.app,"
        "https://consultorio-clinico-brayan.vercel.app,"
        "http://localhost:3000,http://localhost:8080,http://localhost:5000",
    ).split(",")
    if origen.strip()
]

# Límite de entrada: un CSV de 12 derivaciones x 2500 muestras pesa ~200 KB.
MAX_BYTES = int(os.environ.get("ECG_MAX_BYTES", str(3 * 1024 * 1024)))

app = FastAPI(title="Centro Cardiológico - IA ECG (ONNX)")

app.add_middleware(
    CORSMiddleware,
    allow_origins=ALLOWED_ORIGINS,
    allow_credentials=False,
    allow_methods=["GET", "POST", "OPTIONS"],
    allow_headers=["Content-Type", "x-ecg-key"],
)

CLASES = [
    "Fibrilación Auricular (AFib)",
    "Bloqueo de Rama Izquierda (LBBB)",
    "Isquemia / Infarto Agudo",
    "Ritmo Sinusal Normal",
    "Contracción Ventricular Prematura (PVC)",
]

INFORMACION_CLINICA = {
    "Ritmo Sinusal Normal": {
        "bpm_sincronizado": "72 BPM (Ritmo Regular)",
        "estado": "Normal",
        "causas": [
            "Conducción eléctrica cardíaca fisiológica y estable.",
            "Ausencia de cardiopatías estructurales e isquémicas.",
            "Adecuado balance del sistema nervioso autónomo.",
        ],
        "recomendaciones": [
            "Mantener hábitos de vida saludables y ejercicio aeróbico regular.",
            "Realizar chequeos cardiológicos preventivos anuales.",
            "Mantener dieta balanceada baja en sodio y grasas saturadas.",
        ],
    },
    "Fibrilación Auricular (AFib)": {
        "bpm_sincronizado": "110 BPM (Arritmia Severa)",
        "estado": "Alerta / Arritmia",
        "causas": [
            "Hipertensión arterial no controlada o enfermedad valvular.",
            "Remodelado eléctrico o estructural de la aurícula izquierda.",
            "Estrés agudo, consumo de alcohol, cafeína o disfunción tiroidea.",
        ],
        "recomendaciones": [
            "Evaluación cardiológica urgente para control de frecuencia/ritmo.",
            "Valoración del riesgo de tromboembolia (Escala CHA₂DS₂-VASc).",
            "Realizar ecocardiograma transtorácico para descartar trombos.",
        ],
    },
    "Isquemia / Infarto Agudo": {
        "bpm_sincronizado": "88 BPM (Alerta Isquémica)",
        "estado": "Urgencia Médica",
        "causas": [
            "Oclusión trombótica o espasmo de arterias coronarias.",
            "Ateroesclerosis coronaria con ruptura de placa inestable.",
            "Desbalance agudo entre el aporte y la demanda de oxígeno miocárdico.",
        ],
        "recomendaciones": [
            "Atención médica de URGENCIA e ingreso a sala de hemodinamia.",
            "Dosificación inmediata de troponinas e isoenzimas cardíacas.",
            "Reposo absoluto y monitorización electrocardiográfica continua.",
        ],
    },
    "Bloqueo de Rama Izquierda (LBBB)": {
        "bpm_sincronizado": "65 BPM (Retardo de Conducción)",
        "estado": "Atención Especializada",
        "causas": [
            "Cardiopatía hipertensiva o enfermedad coronaria subyacente.",
            "Miocardiopatía dilatada o degeneración del sistema de conducción.",
            "Efecto secundario a procedimientos quirúrgicos o infarto previo.",
        ],
        "recomendaciones": [
            "Ecocardiograma para evaluar la fracción de eyección del ventrículo izquierdo.",
            "Evaluación de desincronización ventricular sintomática.",
            "Descartar cardiopatía isquémica silente con prueba de esfuerzo.",
        ],
    },
    "Contracción Ventricular Prematura (PVC)": {
        "bpm_sincronizado": "80 BPM (Ectopia Frecuente)",
        "estado": "Monitoreo Requerido",
        "causas": [
            "Focos ectópicos ventriculares hiperirritables.",
            "Ansiedad, exceso de estimulantes (cafeína, bebidas energizantes).",
            "Desequilibrios electrolíticos (hipopotasemia o hipomagnesemia).",
        ],
        "recomendaciones": [
            "Holter de ECG de 24 horas para cuantificar la carga ectópica.",
            "Perfil bioquímico con electrólitos séricos completos.",
            "Evitar el consumo de estimulantes, tabaco y bebidas alcohólicas.",
        ],
    },
}


def _cargar_sesion():
    if not os.path.exists(MODEL_PATH):
        return None
    try:
        opciones = ort.SessionOptions()
        opciones.intra_op_num_threads = 2
        return ort.InferenceSession(
            MODEL_PATH, opciones, providers=["CPUExecutionProvider"]
        )
    except Exception as exc:  # pragma: no cover - depende del entorno
        print(f"[ecg] no se pudo cargar ONNX: {exc}", flush=True)
        return None


SESION = _cargar_sesion()


@app.get("/health")
async def health_check():
    return {"status": "ok", "modelo_listo": SESION is not None}


def _decodificar(contents: bytes) -> str:
    for enc in ("utf-8-sig", "utf-8", "latin-1"):
        try:
            return contents.decode(enc)
        except UnicodeDecodeError:
            continue
    return contents.decode("latin-1", errors="ignore")


def _detectar_delimitador(lineas):
    muestra = lineas[:20]
    for c in (";", "\t", "|", ","):
        conteos = [ln.count(c) for ln in muestra]
        maximo = max(conteos)
        if maximo >= 1 and conteos.count(maximo) >= max(2, len(conteos) // 2):
            return c
    candidatos = [",", ";", "\t", "|"]
    conteos = {c: "\n".join(muestra).count(c) for c in candidatos}
    mejor = max(conteos, key=conteos.get)
    return mejor if conteos[mejor] > 0 else ","


def _a_numero(token: str):
    t = token.strip().replace("\u00a0", "").replace(" ", "")
    if not t:
        return None
    if "," in t and "." not in t:
        t = t.replace(",", ".")
    elif "," in t:
        t = t.replace(",", "")
    try:
        return float(t)
    except ValueError:
        return None


def cargar_matriz_csv(contents: bytes) -> np.ndarray:
    texto = _decodificar(contents)
    lineas = [ln.strip() for ln in texto.splitlines() if ln.strip()]
    if not lineas:
        raise ValueError("El archivo CSV está vacío.")

    delim = _detectar_delimitador(lineas)
    filas = []
    for ln in lineas:
        partes = ln.split(delim)
        if len(partes) < 2:
            continue
        fila = []
        numericos = 0
        for p in partes:
            valor = _a_numero(p)
            fila.append(valor)
            if valor is not None:
                numericos += 1
        if numericos == 0:
            continue
        filas.append(fila)

    if not filas:
        raise ValueError("No se encontraron datos numéricos en el CSV.")

    ancho = max(len(f) for f in filas)
    filas = [f + [None] * (ancho - len(f)) for f in filas]
    data = np.array(filas, dtype=object)

    utiles = [i for i in range(ancho) if any(f[i] is not None for f in filas)]
    data = np.array(
        [[f[i] if f[i] is not None else np.nan for i in utiles] for f in filas],
        dtype=np.float64,
    )
    return data


def _softmax(x: np.ndarray) -> np.ndarray:
    e = np.exp(x - np.max(x))
    return e / e.sum()


@app.post("/api/analizar-ecg")
async def analizar_ecg(
    file: UploadFile = File(...),
    x_ecg_key: Optional[str] = Header(default=None, alias="x-ecg-key"),
):
    if SERVICE_KEY and not (
        x_ecg_key and hmac.compare_digest(str(x_ecg_key), SERVICE_KEY)
    ):
        raise HTTPException(
            status_code=401, detail="Credencial de servicio inválida."
        )
    if SESION is None:
        raise HTTPException(
            status_code=503, detail="El modelo de ECG no está disponible."
        )
    if not (file.filename or "").lower().endswith(".csv"):
        raise HTTPException(status_code=400, detail="El archivo debe ser CSV.")

    contents = await file.read(MAX_BYTES + 1)
    if len(contents) > MAX_BYTES:
        raise HTTPException(
            status_code=413,
            detail=f"El archivo supera el límite de {MAX_BYTES // (1024 * 1024)} MB.",
        )
    try:
        data = cargar_matriz_csv(contents)
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))

    if data.ndim != 2 or data.size == 0:
        raise HTTPException(status_code=400, detail="CSV inválido.")

    if data.shape[0] <= 15 and data.shape[1] > 15:
        data = data.T

    if data.shape[1] > 12 and data.shape[0] > 15:
        primera = data[:, 0]
        if np.all(np.isfinite(primera)) and np.all(np.diff(primera) > 0):
            data = np.delete(data, 0, axis=1)

    medias = np.nanmean(np.where(np.isfinite(data), data, np.nan), axis=0)
    medias = np.nan_to_num(medias, nan=0.0)
    ind = np.where(~np.isfinite(data))
    data[ind] = medias[ind[1]]
    data = np.nan_to_num(data, nan=0.0, posinf=0.0, neginf=0.0)

    if data.shape[1] < 12:
        raise HTTPException(
            status_code=400,
            detail=f"Se requieren 12 derivaciones. Detectadas: {data.shape[1]}",
        )

    data = data[:, :12]
    if data.shape[0] >= 2500:
        data = data[:2500, :]
    else:
        data = np.pad(data, ((0, 2500 - data.shape[0]), (0, 0)), mode="constant")

    if np.max(np.abs(data)) > 10.0:
        data = data / 1000.0

    minimo, maximo = float(np.min(data)), float(np.max(data))
    normalizada = (
        (data - minimo) / (maximo - minimo)
        if maximo - minimo > 1e-6
        else data
    )

    entrada = normalizada.T.astype(np.float32)[None, :, :]
    nombre_entrada = SESION.get_inputs()[0].name
    logits = SESION.run(None, {nombre_entrada: entrada})[0][0]
    probs = _softmax(np.asarray(logits, dtype=np.float64))

    idx = int(np.argmax(probs))
    diagnostico = CLASES[idx]
    info = INFORMACION_CLINICA.get(diagnostico, {})

    return {
        "posible_condicion": diagnostico,
        "diagnostico_principal": diagnostico,
        "confianza": round(float(probs[idx]) * 100, 2),
        "desglose": {
            CLASES[i]: round(float(probs[i]) * 100, 2)
            for i in range(len(CLASES))
        },
        "bpm": info.get("bpm_sincronizado", "75 BPM"),
        "causas": info.get("causas", []),
        "recomendaciones": info.get("recomendaciones", []),
        "no_es_diagnostico": True,
        "modelo": "ECG_ResNet1D (ONNX)",
        "dataset": "PTB-XL",
    }


@app.get("/", include_in_schema=False)
async def indice():
    # Servicio interno: el análisis se consume desde la app (backend Node ->
    # aquí). No se publica una interfaz web que pueda saltarse el JWT/rol.
    return HTMLResponse(
        "<h1>ConsultorioClínico · Servicio de ECG (IA)</h1>"
        "<p>Servicio interno de inferencia. El análisis de ECG se realiza "
        "desde el módulo de Cardiología de la aplicación, con sesión de "
        "médico y rol autorizado.</p>"
        "<p>Estado: <a href='/health'>/health</a></p>"
        "<p><strong>No es un diagnóstico clínico.</strong></p>"
    )


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="127.0.0.1", port=8000)
