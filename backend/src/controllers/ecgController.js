'use strict';

/**
 * Controlador del módulo Cardiología IA (carpeta CardiologiaEGC).
 *
 * Seguridad en dos capas:
 *  1. El backend Node valida el JWT propio o el ID token de Firebase con
 *     `verifyFlexible` y comprueba que el usuario sea médico de Cardiología
 *     (o administrador). El frontend nunca llama directo al servicio Python.
 *  2. El backend reenvía el CSV al servicio FastAPI con la clave compartida
 *     `ECG_SERVICE_KEY` (header x-ecg-key). El servicio rechaza llamadas sin
 *     esa clave, así que aunque alguien descubra su URL no puede consumirlo.
 *
 * El resultado se devuelve siempre con `no_es_diagnostico: true`: es una
 * orientación académica, no un diagnóstico clínico.
 */

const config = require('../config/config');
const { getSupabase } = require('../config/supabase');
const { sendSuccess, sendError, normalizarTexto } = require('../utils/helpers');

const MAX_BYTES = config.ecg.maxBytes;

/**
 * Devuelve el médico vinculado al usuario autenticado y si su especialidad
 * es Cardiología. El perfil se resuelve por id (camino Firebase) o por
 * usuario_id (camino JWT), y la especialidad por FK o por el texto legacy.
 */
async function perfilCardiologia(req) {
  if (!req.user) return { medico: null, esCardiologo: false };
  if (req.user.rol === 'admin') {
    return { medico: null, esCardiologo: true, esAdmin: true };
  }

  const supabase = getSupabase();
  let consulta = supabase
    .from('medicos')
    .select('id, nombre, apellido, especialidad, especialidad_id, email');

  if (req.user.perfilId != null && req.user.perfilTipo === 'medico') {
    consulta = consulta.eq('id', req.user.perfilId);
  } else {
    consulta = consulta.eq('usuario_id', req.user.id);
  }

  const { data, error } = await consulta.limit(1);
  if (error) throw error;

  const medico = data && data[0] ? data[0] : null;
  if (!medico) return { medico: null, esCardiologo: false };

  let nombreEspecialidad = String(medico.especialidad || '').trim();

  if (medico.especialidad_id != null && medico.especialidad_id !== '') {
    const { data: esp, error: errorEsp } = await supabase
      .from('especialidades')
      .select('nombre')
      .eq('id', medico.especialidad_id)
      .limit(1);
    if (errorEsp) throw errorEsp;
    if (esp && esp[0] && esp[0].nombre) {
      nombreEspecialidad = String(esp[0].nombre);
    }
  }

  return {
    medico,
    esCardiologo: normalizarTexto(nombreEspecialidad).includes('cardi'),
  };
}

/**
 * Middleware: solo administradores o médicos cuya especialidad es Cardiología.
 * Se ejecuta después de verifyFlexible.
 */
async function autorizarCardiologia(req, res, next) {
  try {
    if (!req.user) return sendError(res, 'No autenticado', 401);
    if (req.user.rol !== 'admin' && req.user.rol !== 'medico') {
      return sendError(
        res,
        'Acceso reservado al personal médico de Cardiología',
        403
      );
    }

    const { esCardiologo } = await perfilCardiologia(req);
    if (!esCardiologo) {
      return sendError(
        res,
        'Este módulo está disponible solo para médicos de Cardiología',
        403
      );
    }

    return next();
  } catch (error) {
    console.error('[ecg] autorizarCardiologia:', error.message);
    return sendError(res, 'No se pudo verificar el perfil de Cardiología', 500);
  }
}

function urlServicio(ruta) {
  return `${String(config.ecg.serviceUrl).replace(/\/+$/, '')}${ruta}`;
}

async function llamarServicio(ruta, opciones = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), config.ecg.timeoutMs);
  try {
    const headers = { ...(opciones.headers || {}) };
    if (config.ecg.serviceKey) headers['x-ecg-key'] = config.ecg.serviceKey;
    return await fetch(urlServicio(ruta), {
      ...opciones,
      headers,
      signal: controller.signal,
    });
  } finally {
    clearTimeout(timer);
  }
}

/**
 * GET /api/ecg/health
 * Comprueba que el servicio de inferencia esté vivo y con el modelo cargado.
 */
async function health(req, res) {
  // Es una comprobación de estado: no debe cachearse ni revalidarse con 304.
  res.set('Cache-Control', 'no-store');
  if (!config.ecg.enabled) {
    return sendSuccess(res, { disponible: false, motivo: 'deshabilitado' });
  }
  try {
    const resp = await llamarServicio('/health', { method: 'GET' });
    let data = {};
    try {
      data = await resp.json();
    } catch (_) {
      data = {};
    }
    return sendSuccess(res, {
      disponible: resp.ok,
      modelo_listo: data.modelo_listo === true,
      servicio: 'consultorio-ecg',
    });
  } catch (error) {
    const timeout = error && error.name === 'AbortError';
    return sendSuccess(res, {
      disponible: false,
      modelo_listo: false,
      motivo: timeout ? 'timeout' : 'sin_conexion',
    });
  }
}

/**
 * POST /api/ecg/analizar
 * Body: CSV en crudo (Content-Type: text/csv) + header x-filename.
 * Reenvía el archivo al servicio FastAPI y devuelve su dictamen.
 */
async function analizar(req, res) {
  if (!config.ecg.enabled) {
    return sendError(res, 'El módulo de ECG está deshabilitado', 503);
  }

  const bytes = req.body;
  if (!Buffer.isBuffer(bytes) || bytes.length === 0) {
    return sendError(res, 'Debes enviar el archivo CSV de ECG', 400);
  }
  if (bytes.length > MAX_BYTES) {
    return sendError(
      res,
      `El archivo supera el límite de ${Math.round(MAX_BYTES / (1024 * 1024))} MB`,
      413
    );
  }

  const nombre = String(req.headers['x-filename'] || 'ecg.csv')
    .replace(/[^\w.\- ]/g, '')
    .slice(0, 120);
  if (!nombre.toLowerCase().endsWith('.csv')) {
    return sendError(res, 'El archivo debe tener extensión .csv', 400);
  }

  const form = new FormData();
  form.append('file', new Blob([bytes], { type: 'text/csv' }), nombre);

  let resp;
  try {
    resp = await llamarServicio('/api/analizar-ecg', {
      method: 'POST',
      body: form,
    });
  } catch (error) {
    if (error && error.name === 'AbortError') {
      return sendError(
        res,
        'El servicio de ECG tardó demasiado en responder. Intenta de nuevo.',
        504
      );
    }
    console.error('[ecg] analizar/servicio:', error.message);
    return sendError(res, 'No se pudo conectar con el servicio de ECG', 502);
  }

  const texto = await resp.text();
  let data = null;
  try {
    data = JSON.parse(texto);
  } catch (_) {
    data = null;
  }

  if (!resp.ok) {
    const detalle =
      data && (data.detail || data.message)
        ? String(data.detail || data.message)
        : 'El servicio de ECG rechazó el archivo';
    const status = resp.status === 400 ? 400 : resp.status === 401 ? 502 : 502;
    return sendError(res, detalle, status);
  }

  if (!data || typeof data !== 'object') {
    return sendError(res, 'Respuesta inválida del servicio de ECG', 502);
  }

  return sendSuccess(
    res,
    {
      ...data,
      no_es_diagnostico: true,
    },
    'Análisis de ECG completado'
  );
}

module.exports = {
  autorizarCardiologia,
  health,
  analizar,
};
