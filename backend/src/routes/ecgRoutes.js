'use strict';

/**
 * Rutas del módulo de Cardiología IA (`/api/ecg`).
 *
 * Autenticación: verifyFlexible (JWT propio o Firebase ID token).
 * Autorización: solo admin o médico con especialidad Cardiología.
 *
 * El CSV viaja en crudo (text/csv) para no añadir dependencias multipart al
 * backend Node. El controlador lo reenvía al servicio FastAPI.
 */

const express = require('express');
const router = express.Router();
const config = require('../config/config');
const { verifyFlexible } = require('../middleware/verifyFlexible');
const { rateLimit } = require('../middleware/rateLimiter');
const {
  autorizarCardiologia,
  health,
  analizar,
} = require('../controllers/ecgController');

router.use(verifyFlexible);
router.use(autorizarCardiologia);

router.get('/health', health);

router.post(
  '/analizar',
  rateLimit({
    max: config.ecg.rateMax,
    windowMs: 15 * 60 * 1000,
    mensaje: 'Demasiados análisis de ECG desde este dispositivo. Espere unos minutos.',
  }),
  express.raw({
    type: ['text/csv', 'application/csv', 'application/octet-stream', 'text/plain'],
    limit: config.ecg.maxBytes,
  }),
  analizar
);

module.exports = router;
