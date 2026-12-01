'use strict';

/**
 * Pruebas del módulo de ECG (`/api/ecg`).
 *
 * Cubre la seguridad que pidió el usuario:
 *  - sin token => 401
 *  - rol paciente => 403
 *  - médico sin especialidad Cardiología => 403
 *  - admin => puede consultar health y analizar
 *  - el servicio FastAPI se simula con un fetch falso (no depende de red)
 *  - el CSV debe ser .csv y el resultado siempre marca no_es_diagnostico
 */

const { test, before, after, describe } = require('node:test');
const assert = require('node:assert/strict');
const request = require('supertest');
const path = require('path');
const mock = require('mock-require');
const supabaseMock = require('./mocks/supabaseMock');
const { getApp, restore } = require('./helpers/loadApp');

const __firebaseMock = {
  verifyIdToken: async () => {
    throw new Error('auth/argument-error');
  },
};
mock(path.resolve(__dirname, '../src/config/firebaseAdmin.js'), {
  getAdmin: () => {
    throw new Error('mock sin getAdmin');
  },
  verifyIdToken: (...args) => __firebaseMock.verifyIdToken(...args),
});

let app;
let tokenAdmin;
let tokenPaciente;
let tokenMedico;
let ipCounter = 0;
const nuevaIp = () => `198.18.${Math.floor(ipCounter / 250)}.${++ipCounter % 250}`;

async function loginToken(email, password) {
  const res = await request(app)
    .post('/api/auth/login')
    .set('x-forwarded-for', nuevaIp())
    .send({ email, password });
  assert.equal(res.status, 200, `login falló: ${JSON.stringify(res.body)}`);
  return res.body.data.token;
}

const fetchOriginal = global.fetch;

before(async () => {
  supabaseMock.reset();
  await supabaseMock.seedUsuarioConHash({
    id: 1,
    email: 'admin-ecg@test.com',
    password: 'AdminPass1',
    rol: 'admin',
    activo: true,
    nombre: 'Admin ECG',
  });
  await supabaseMock.seedUsuarioConHash({
    id: 2,
    email: 'paciente-ecg@test.com',
    password: 'PacPass1',
    rol: 'paciente',
    activo: true,
    nombre: 'Paciente ECG',
  });
  await supabaseMock.seedUsuarioConHash({
    id: 3,
    email: 'medico-ecg@test.com',
    password: 'MedPass1',
    rol: 'medico',
    activo: true,
    nombre: 'Médico ECG',
  });
  app = getApp();
  tokenAdmin = await loginToken('admin-ecg@test.com', 'AdminPass1');
  tokenPaciente = await loginToken('paciente-ecg@test.com', 'PacPass1');
  tokenMedico = await loginToken('medico-ecg@test.com', 'MedPass1');
});

after(() => {
  global.fetch = fetchOriginal;
  restore();
});

function stubServicioEcg({ ok = true, status = 200, payload = {} } = {}) {
  global.fetch = async (url) => {
    const esHealth = String(url).endsWith('/health');
    return {
      ok,
      status,
      json: async () =>
        esHealth ? { status: 'ok', modelo_listo: true } : payload,
      text: async () => JSON.stringify(payload),
    };
  };
}

const RESULTADO = {
  posible_condicion: 'Ritmo Sinusal Normal',
  diagnostico_principal: 'Ritmo Sinusal Normal',
  confianza: 91.2,
  desglose: { 'Ritmo Sinusal Normal': 91.2 },
  bpm: '72 BPM (Ritmo Regular)',
  causas: ['Conducción fisiológica'],
  recomendaciones: ['Chequeo anual'],
  no_es_diagnostico: true,
  modelo: 'ECG_ResNet1D (ONNX)',
  dataset: 'PTB-XL',
};

describe('Seguridad de /api/ecg', () => {
  test('401 sin token', async () => {
    const res = await request(app)
      .post('/api/ecg/analizar')
      .set('x-forwarded-for', nuevaIp())
      .set('Content-Type', 'text/csv')
      .set('x-filename', 'ecg.csv')
      .send('a,b\n1,2');
    assert.equal(res.status, 401);
    assert.equal(res.body.success, false);
  });

  test('403 para rol paciente', async () => {
    const res = await request(app)
      .post('/api/ecg/analizar')
      .set('x-forwarded-for', nuevaIp())
      .set('Authorization', `Bearer ${tokenPaciente}`)
      .set('Content-Type', 'text/csv')
      .set('x-filename', 'ecg.csv')
      .send('a,b\n1,2');
    assert.equal(res.status, 403);
  });

  test('403 para médico sin especialidad Cardiología', async () => {
    const res = await request(app)
      .post('/api/ecg/analizar')
      .set('x-forwarded-for', nuevaIp())
      .set('Authorization', `Bearer ${tokenMedico}`)
      .set('Content-Type', 'text/csv')
      .set('x-filename', 'ecg.csv')
      .send('a,b\n1,2');
    assert.equal(res.status, 403);
  });

  test('admin puede consultar el health del servicio', async () => {
    stubServicioEcg();
    const res = await request(app)
      .get('/api/ecg/health')
      .set('x-forwarded-for', nuevaIp())
      .set('Authorization', `Bearer ${tokenAdmin}`);
    assert.equal(res.status, 200);
    assert.equal(res.body.data.disponible, true);
    assert.equal(res.body.data.modelo_listo, true);
  });
});

describe('POST /api/ecg/analizar', () => {
  test('admin sube un CSV y recibe el resultado con aviso no diagnóstico', async () => {
    stubServicioEcg({ payload: RESULTADO });
    const res = await request(app)
      .post('/api/ecg/analizar')
      .set('x-forwarded-for', nuevaIp())
      .set('Authorization', `Bearer ${tokenAdmin}`)
      .set('Content-Type', 'text/csv')
      .set('x-filename', 'ecg.csv')
      .send('I,II\n1,2\n3,4');

    assert.equal(res.status, 200);
    assert.equal(res.body.success, true);
    assert.equal(res.body.data.posible_condicion, 'Ritmo Sinusal Normal');
    assert.equal(res.body.data.no_es_diagnostico, true);
  });

  test('400 si la extensión no es .csv', async () => {
    stubServicioEcg({ payload: RESULTADO });
    const res = await request(app)
      .post('/api/ecg/analizar')
      .set('x-forwarded-for', nuevaIp())
      .set('Authorization', `Bearer ${tokenAdmin}`)
      .set('Content-Type', 'text/csv')
      .set('x-filename', 'ecg.txt')
      .send('1,2');
    assert.equal(res.status, 400);
  });

  test('502 si el servicio de ECG responde con error', async () => {
    stubServicioEcg({
      ok: false,
      status: 500,
      payload: { detail: 'fallo del modelo' },
    });
    const res = await request(app)
      .post('/api/ecg/analizar')
      .set('x-forwarded-for', nuevaIp())
      .set('Authorization', `Bearer ${tokenAdmin}`)
      .set('Content-Type', 'text/csv')
      .set('x-filename', 'ecg.csv')
      .send('1,2');
    assert.equal(res.status, 502);
    assert.match(res.body.message, /fallo del modelo/);
  });
});
