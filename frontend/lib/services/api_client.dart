// ============================================================================
// CLIENTE HTTP PARA EL BACKEND (Node.js)
// ----------------------------------------------------------------------------
// El backend lo desarrollan tus compañeras. Este archivo centraliza la
// configuración de la API y el contrato de endpoints esperado, para que al
// conectar solo haya que completar la URL base y habilitar los métodos.
//
// CONTRATO DE ENDPOINTS ESPERADO (REST / JSON):
//   Auth
//     POST /api/auth/login        { email, password } -> { user, token }
//     POST /api/auth/register     { ...datos }        -> { user }
//   Especialidades
//     GET  /api/especialidades                          -> [Specialty]
//     POST /api/especialidades                          -> Specialty
//   Médicos
//     GET  /api/medicos                                 -> [Doctor]
//     GET  /api/medicos/:id                             -> Doctor
//     POST /api/medicos                                 -> Doctor
//     PUT  /api/medicos/:id                             -> Doctor
//     PATCH /api/medicos/:id/estado     { active }      -> Doctor
//   Pacientes
//     GET  /api/pacientes                               -> [Patient]
//     GET  /api/pacientes/:id                           -> Patient
//     POST /api/pacientes                               -> Patient
//     PUT  /api/pacientes/:id                           -> Patient
//   Citas
//     GET    /api/citas                                 -> [Appointment]
//     GET    /api/citas?fecha=YYYY-MM-DD                -> [Appointment]
//     POST   /api/citas                                 -> Appointment
//     PATCH  /api/citas/:id/estado     { status }       -> Appointment
//     PATCH  /api/citas/:id/reprogramar { fecha, hora } -> Appointment
//     DELETE /api/citas/:id                             -> 204 (libera horario)
//   Historia clínica
//     GET  /api/pacientes/:id/historia                  -> { patient, consults }
//     POST /api/consultas                               -> ConsultRecord
//   Pagos
//     GET  /api/pagos                                   -> [Payment]
//     POST /api/pagos                                   -> Payment
//     PATCH /api/pagos/:id/estado     { status }        -> Payment
//   Reportes
//     GET  /api/reportes?desde=&hasta=&medico=&especialidad=&estado=
//   Cardiología IA (CardiologiaEGC, FastAPI + ONNX)
//     GET  /ecg/health                 -> { disponible, modelo_listo }
//     POST /ecg/analizar (text/csv + x-filename, requiere JWT)
//          -> { posible_condicion, confianza, desglose, bpm,
//               causas, recomendaciones, no_es_diagnostico }
//   PreConsulta IA (rPPG + rostro + cuestionario)
//     GET  /api/preconsulta/consentimiento             -> catálogo
//     POST /api/preconsulta                            -> preconsulta
//     POST /api/preconsulta/:id/analizar               -> análisis
//     PUT  /api/preconsulta/:id/respuestas             -> respuestas
//     POST /api/preconsulta/:id/finalizar              -> sin captura
//     GET  /api/preconsulta/:id                        -> detalle
//     GET  /api/preconsulta/cita/:citaId               -> por cita
//     GET  /api/preconsulta/cola                       -> cola del día
//     GET  /api/preconsulta/metricas                   -> agregados
//     GET  /api/preconsulta/paciente/:id/tendencias    -> tendencias
//     PATCH /api/preconsulta/:id/revision              -> revisión clínica
//     GET  /api/preconsulta/:id/eventos                -> auditoría
// ============================================================================

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Configuración de la API.
class ApiConfig {
  ApiConfig._();

  /// URL del backend desplegado en Vercel. En local se puede sobreescribir con:
  /// flutter run --dart-define=API_BASE_URL=http://localhost:3000/api
  static const String baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'https://consultorio-clinico-brayan.vercel.app/api',
  );

  static const Duration timeout = Duration(seconds: 15);
}

/// Resultado genérico de una petición.
class ApiResult<T> {
  const ApiResult.success(this.data, [this.statusCode]) : error = null;
  const ApiResult.failure(this.error, [this.statusCode]) : data = null;

  final T? data;
  final String? error;

  /// Código HTTP de la respuesta (null si no hubo conexión).
  final int? statusCode;

  bool get isSuccess => error == null;
}

/// Cliente HTTP listo para consumir el backend.
class ApiClient {
  ApiClient({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Map<String, String> _headers({String? token, Map<String, String>? extra}) => {
    'Content-Type': 'application/json',
    if (token != null) 'Authorization': 'Bearer $token',
    ...?extra,
  };

  Future<ApiResult<Map<String, dynamic>>> getJson(
    String path, {
    Map<String, String>? query,
    String? token,
    Map<String, String>? extraHeaders,
    Duration? timeout,
  }) async {
    try {
      final uri = Uri.parse('${ApiConfig.baseUrl}$path')
          .replace(queryParameters: query);
      final res = await _client
          .get(
            uri,
            headers: _headers(token: token, extra: extraHeaders),
          )
          .timeout(timeout ?? ApiConfig.timeout);
      return _parse(res);
    } catch (e) {
      return ApiResult.failure('Sin conexión con el servidor');
    }
  }

  Future<ApiResult<Map<String, dynamic>>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
    Map<String, String>? extraHeaders,
    Duration? timeout,
  }) async {
    try {
      final uri = Uri.parse('${ApiConfig.baseUrl}$path');
      final res = await _client
          .post(
            uri,
            headers: _headers(token: token, extra: extraHeaders),
            body: jsonEncode(body),
          )
          .timeout(timeout ?? ApiConfig.timeout);
      return _parse(res);
    } catch (e) {
      return ApiResult.failure('Sin conexión con el servidor');
    }
  }

  Future<ApiResult<Map<String, dynamic>>> putJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
    Duration? timeout,
  }) async {
    try {
      final uri = Uri.parse('${ApiConfig.baseUrl}$path');
      final res = await _client
          .put(
            uri,
            headers: _headers(token: token),
            body: jsonEncode(body),
          )
          .timeout(timeout ?? ApiConfig.timeout);
      return _parse(res);
    } catch (e) {
      return ApiResult.failure('Sin conexión con el servidor');
    }
  }

  Future<ApiResult<Map<String, dynamic>>> patchJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
    Duration? timeout,
  }) async {
    try {
      final uri = Uri.parse('${ApiConfig.baseUrl}$path');
      final res = await _client
          .patch(
            uri,
            headers: _headers(token: token),
            body: jsonEncode(body),
          )
          .timeout(timeout ?? ApiConfig.timeout);
      return _parse(res);
    } catch (e) {
      return ApiResult.failure('Sin conexión con el servidor');
    }
  }

  Future<ApiResult<Map<String, dynamic>>> deleteJson(
    String path, {
    String? token,
  }) async {
    try {
      final uri = Uri.parse('${ApiConfig.baseUrl}$path');
      final res = await _client
          .delete(uri, headers: _headers(token: token))
          .timeout(ApiConfig.timeout);
      return _parse(res);
    } catch (e) {
      return ApiResult.failure('Sin conexión con el servidor');
    }
  }

  ApiResult<Map<String, dynamic>> _parse(http.Response res) {
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (decoded is Map<String, dynamic>) {
      if (res.statusCode >= 200 && res.statusCode < 300) {
        return ApiResult.success(decoded, res.statusCode);
      }
      final msg =
          decoded['message'] ?? decoded['error'] ?? 'Error del servidor';
      return ApiResult.failure(msg.toString(), res.statusCode);
    }
    return ApiResult.failure(
      'Respuesta inesperada del servidor',
      res.statusCode,
    );
  }

  // ==========================================================================
  // PreConsulta IA
  // ==========================================================================

  /// Catálogo de consentimiento, secciones, preguntas y niveles de triage.
  Future<ApiResult<Map<String, dynamic>>> preconsultaCatalogo({
    String? token,
    int? pacienteId,
  }) => getJson(
    '/preconsulta/consentimiento',
    token: token,
    query: pacienteId == null ? null : {'paciente_id': '$pacienteId'},
  );

  /// Crea la preconsulta (consentimiento ya aceptado) antes de la captura.
  Future<ApiResult<Map<String, dynamic>>> preconsultaCrear({
    required int pacienteId,
    required String consentimientoVersion,
    String? token,
    int? citaId,
    int? medicoId,
    String canal = 'web',
    String? motivo,
  }) => postJson('/preconsulta', {
    'paciente_id': pacienteId,
    'consentimiento_aceptado': true,
    'consentimiento_version': consentimientoVersion,
    'cita_id': ?citaId,
    'medico_id': ?medicoId,
    'canal': canal,
    if (motivo != null && motivo.trim().isNotEmpty) 'motivo': motivo.trim(),
  }, token: token);

  /// Envía la captura (frames JPEG en web o video corto en nativo) al
  /// microservicio de visión. El análisis puede tardar; el timeout es amplio
  /// y el backend responde 502/504 si el servicio no está disponible.
  Future<ApiResult<Map<String, dynamic>>> preconsultaAnalizar({
    required int id,
    required String token,
    List<String>? frames,
    String? video,
    double? fps,
    double? duracionSeg,
    String? mime,
  }) => postJson(
    '/preconsulta/$id/analizar',
    {
      if (frames != null && frames.isNotEmpty) 'frames': frames,
      if (video != null && video.isNotEmpty) 'video': video,
      'fps': ?fps,
      'duracion_seg': ?duracionSeg,
      'mime': ?mime,
    },
    token: token,
    timeout: const Duration(seconds: 90),
  );

  /// Guarda las respuestas del cuestionario y recalcula el triage.
  Future<ApiResult<Map<String, dynamic>>> preconsultaRespuestas({
    required int id,
    required String token,
    required List<Map<String, dynamic>> respuestas,
  }) => putJson('/preconsulta/$id/respuestas', {
    'respuestas': respuestas,
  }, token: token);

  /// Finaliza sin cámara: solo cuestionario (degradación honesta).
  Future<ApiResult<Map<String, dynamic>>> preconsultaFinalizar({
    required int id,
    required String token,
    required List<Map<String, dynamic>> respuestas,
  }) => postJson('/preconsulta/$id/finalizar', {
    'respuestas': respuestas,
  }, token: token);

  Future<ApiResult<Map<String, dynamic>>> preconsultaDetalle({
    required int id,
    required String token,
  }) => getJson('/preconsulta/$id', token: token);

  Future<ApiResult<Map<String, dynamic>>> preconsultaPorCita({
    required int citaId,
    required String token,
  }) => getJson('/preconsulta/cita/$citaId', token: token);

  Future<ApiResult<Map<String, dynamic>>> preconsultaCola({
    required String token,
    String? fecha,
    int? nivel,
    String? estado,
    String? medicoId,
  }) => getJson(
    '/preconsulta/cola',
    token: token,
    query: {
      if (fecha != null && fecha.isNotEmpty) 'fecha': fecha,
      if (nivel != null) 'nivel': '$nivel',
      if (estado != null && estado.isNotEmpty) 'estado': estado,
      if (medicoId != null && medicoId.isNotEmpty) 'medico_id': medicoId,
    },
  );

  Future<ApiResult<Map<String, dynamic>>> preconsultaMetricas({
    required String token,
    int dias = 7,
  }) =>
      getJson('/preconsulta/metricas', token: token, query: {'dias': '$dias'});

  Future<ApiResult<Map<String, dynamic>>> preconsultaTendencias({
    required int pacienteId,
    required String token,
    int limite = 10,
  }) => getJson(
    '/preconsulta/paciente/$pacienteId/tendencias',
    token: token,
    query: {'limite': '$limite'},
  );

  Future<ApiResult<Map<String, dynamic>>> preconsultaRevisar({
    required int id,
    required String token,
    required int nivelRevisado,
    String nota = '',
  }) => patchJson('/preconsulta/$id/revision', {
    'nivel_revisado': nivelRevisado,
    'nota': nota,
  }, token: token);

  Future<ApiResult<Map<String, dynamic>>> preconsultaEventos({
    required int id,
    required String token,
  }) => getJson('/preconsulta/$id/eventos', token: token);

  void dispose() => _client.close();
}

/// Configuración del módulo de IA de ECG (carpeta CardiologiaEGC).
///
/// El frontend NO llama directo al servicio FastAPI: pasa por el backend Node
/// (`/api/ecg/*`), que valida el JWT/ID token de Firebase y el rol de
/// Cardiología antes de reenviar el CSV. Así el servicio de inferencia queda
/// protegido con una clave de servicio que nunca viaja al navegador.
class EcgApiConfig {
  EcgApiConfig._();

  /// La primera inferencia en frío puede tardar en cargar el modelo ONNX.
  static const Duration timeout = Duration(seconds: 45);
}

/// Cliente HTTP del análisis de ECG de Cardiología.
class EcgApiClient {
  EcgApiClient({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Map<String, String> _headers(String token) => {
    'Authorization': 'Bearer $token',
  };

  /// Comprueba si el backend y el modelo de ECG están disponibles.
  Future<bool> servidorActivo({String? token}) async {
    if (token == null || token.isEmpty) return false;
    try {
      final res = await _client
          .get(
            Uri.parse('${ApiConfig.baseUrl}/ecg/health'),
            headers: _headers(token),
          )
          // 6 s es poco para el primer arranque en frío del servicio de IA.
          .timeout(const Duration(seconds: 15));
      // 304 = el navegador revalidó una respuesta anterior que era válida;
      // no significa que el servicio esté caído.
      if (res.statusCode == 304) return true;
      if (res.statusCode != 200) return false;
      final decoded = jsonDecode(utf8.decode(res.bodyBytes));
      if (decoded is! Map) return false;
      final data = decoded['data'];
      return data is Map &&
          data['disponible'] == true &&
          data['modelo_listo'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Envía el CSV de 12 derivaciones a `POST /api/ecg/analizar` con el token
  /// de la sesión y devuelve el resultado del modelo.
  Future<ApiResult<Map<String, dynamic>>> analizarEcg({
    required String nombreArchivo,
    required Uint8List bytes,
    required String? token,
  }) async {
    if (token == null || token.isEmpty) {
      return ApiResult.failure(
        'Tu sesión expiró. Vuelve a iniciar sesión para analizar el ECG.',
        401,
      );
    }
    try {
      final req =
          http.Request('POST', Uri.parse('${ApiConfig.baseUrl}/ecg/analizar'))
            ..headers.addAll(_headers(token))
            ..headers['Content-Type'] = 'text/csv'
            ..headers['x-filename'] = nombreArchivo
            ..bodyBytes = bytes;

      final streamed = await _client
          .send(req)
          .timeout(EcgApiConfig.timeout)
          .then(http.Response.fromStream);

      Map<String, dynamic>? decoded;
      try {
        final json = jsonDecode(utf8.decode(streamed.bodyBytes));
        if (json is Map<String, dynamic>) decoded = json;
        if (json is Map) decoded = Map<String, dynamic>.from(json);
      } catch (_) {
        decoded = null;
      }

      if (streamed.statusCode >= 200 && streamed.statusCode < 300) {
        final data = decoded?['data'];
        if (data is Map) {
          return ApiResult.success(
            Map<String, dynamic>.from(data),
            streamed.statusCode,
          );
        }
        return ApiResult.failure('Respuesta inesperada del servidor de ECG');
      }

      final msg =
          decoded?['message'] ??
          decoded?['detail'] ??
          (streamed.statusCode == 401
              ? 'Tu sesión expiró. Vuelve a iniciar sesión.'
              : streamed.statusCode == 403
              ? 'Solo el médico cardiólogo puede analizar ECG.'
              : 'Error al analizar el ECG');
      return ApiResult.failure(msg.toString(), streamed.statusCode);
    } on Exception {
      return ApiResult.failure('Sin conexión con el servidor de ECG');
    }
  }

  void dispose() => _client.close();
}
