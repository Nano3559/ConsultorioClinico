import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/models/user.dart';
import '../data/models/specialty.dart';
import '../data/models/doctor.dart';
import '../data/models/patient.dart';
import '../data/models/appointment.dart';
import '../data/models/consult_record.dart';
import '../data/models/payment.dart';
import '../data/mock/mock_data.dart';
import '../core/constants/app_constants.dart';
import '../core/widgets/app_status_badge.dart';
import '../services/firestore_service.dart';
import '../services/api_client.dart';

/// Proveedor principal de la clínica.
///
/// Fuentes de verdad: catálogo + pacientes + citas + consultas + pagos
/// vía API Express (Supabase). Puentes Firestore que quedan (Fase 6):
/// doc de rol en `usuarios`, registro/login público de pacientes y
/// lecturas de respaldo ante 401/403. Apagados: overlay `disponibilidad`
/// y `foto_base64`.
/// [FirebaseAuth] notifica el cambio y [loadAll] recarga las listas
/// aplicando el alcance según el rol (RBAC).
class ClinicProvider extends ChangeNotifier {
  ClinicProvider() {
    FirebaseAuth.instance.authStateChanges().listen((_) => loadAll());
    loadAll();
  }

  final FirestoreService _fs = FirestoreService();
  final ApiClient _api = ApiClient();

  final List<Specialty> _specialties = [];
  final List<Doctor> _doctors = [];
  final List<Patient> _patients = [];
  final List<Appointment> _appointments = [];
  final List<ConsultRecord> _consults = [];
  final List<Payment> _payments = [];

  String? _uid;
  UserRole? _role;

  /// Firebase ID token para los endpoints protegidos de la API
  /// (pacientes, y en Fases 4-5: citas, consultas, pagos).
  String? _apiToken;
  String? _error;
  bool _loading = false;
  bool _catalogLoaded = false;

  /// Turnos ocupados en memoria (medico_id|fecha|hora), calculados de la
  /// lista local de citas. El overlay `disponibilidad` de Firestore quedó
  /// sin lectores y ya no se escribe (Fase 6).
  final Set<String> _occupied = {};

  /// IDs de pacientes creados por el médico en la sesión actual.
  /// Se usa para evitar que _scopePatientsToMedico los filtre antes de que
  /// tengan citas o consultas asociadas.
  final Set<String> _patientsCreadosPorMedico = {};

  // ---- Getters inmutables ------------------------------------------------
  List<Specialty> get specialties => List.unmodifiable(_specialties);
  List<Doctor> get doctors => List.unmodifiable(_doctors);
  List<Patient> get patients => List.unmodifiable(_patients);
  List<Appointment> get appointments => List.unmodifiable(_appointments);
  List<ConsultRecord> get consults => List.unmodifiable(_consults);
  List<Payment> get payments => List.unmodifiable(_payments);

  String? get error => _error;
  bool get usingApi => true;
  bool get isLoading => _loading;

  /// Inyecta el JWT tras el login (compatibilidad). La sesión real la maneja
  /// Firebase Auth, así que solo disparamos una recarga con el alcance correcto.
  void setAuthToken(String? token, {String? perfilTipo, String? perfilId}) {
    loadAll();
  }

  // ---- Carga inicial desde Firestore -------------------------------------
  Future<void> loadAll() async {
    _loading = true;
    _error = null;
    notifyListeners();

    try {
      _uid = FirebaseAuth.instance.currentUser?.uid;
      _role = null;
      if (_uid != null) {
        final u = await FirebaseFirestore.instance
            .collection('usuarios')
            .doc(_uid)
            .get();
        if (u.exists) {
          _role = UserRole.fromApi(u.data()!['rol']?.toString() ?? '');
        }
      }
      try {
        _apiToken = await FirebaseAuth.instance.currentUser?.getIdToken();
      } catch (_) {
        _apiToken = null;
      }

      // Cada sección se carga de forma independiente: si una fuente falla
      // (p. ej. Supabase caído), el panel del médico sigue mostrando lo que
      // sí se pudo obtener (catálogo de Firestore, perfil, etc.).
      Future<void> seguro(Future<void> Function() carga) async {
        try {
          await carga();
        } catch (_) {
          // Se ignora: la UI muestra lo disponible.
        }
      }

      await seguro(_loadEspecialidades);
      await seguro(_loadHorarios);
      await seguro(_loadMedicos);
      await seguro(_loadPacientes);

      // Las citas/consultas/pagos son privadas: solo se cargan con sesion.
      if (_uid != null) {
        await seguro(_loadCitas);
        await seguro(_loadConsultas);
        await seguro(_loadPagos);
      }

      if (_isMedico) _scopePatientsToMedico();

      // Solo es un error bloqueante si un médico no pudo resolver su perfil.
      if (_isMedico && _doctors.isEmpty) {
        _error = 'No se pudo cargar el directorio de médicos.';
      }
    } catch (e) {
      _error = 'No se pudo cargar la información. Revisa tu conexión.';
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  bool get _isMedico => _role == UserRole.medico && _uid != null;
  bool get _isPaciente => _role == UserRole.paciente && _uid != null;

  /// Carga el catálogo público (especialidades, horarios y médicos activos)
  /// sin requerir sesión. Fuente: API Express (Supabase).
  /// No incluye pacientes: el endpoint exige auth y la reserva usa el
  /// lookup por CI contra el backend.
  Future<void> loadPublicCatalog() async {
    if (_catalogLoaded) return;
    _catalogLoaded = true;
    _loading = true;
    notifyListeners();
    try {
      await _loadEspecialidades();
      await _loadHorarios();
      await _loadMedicos();
    } catch (e) {
      _error = 'No se pudo cargar el catálogo. Revisa tu conexión.';
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Carga los turnos ocupados de un médico en una fecha (API Supabase).
  /// Es mejor-esfuerzo: si falla, la regla de Firestore sigue impidiendo
  /// la doble reserva al intentar guardar.
  Future<void> loadAvailability(String medicoId, DateTime date) async {
    try {
      final f = _fmt(date);
      final res = await _api.getJson(
        '/horarios/disponibles',
        query: {'medico_id': medicoId, 'fecha': f},
      );
      if (res.isSuccess) {
        final data = res.data?['data'];
        if (data is List) {
          for (final d in data) {
            if (d is Map) {
              final h = (d['hora'] ?? '').toString();
              if (h.isNotEmpty) _occupied.add(_occKey(medicoId, f, h));
            }
          }
        }
      }
      notifyListeners();
    } catch (_) {
      // Silencioso: la disponibilidad es informativa; la regla lo garantiza.
    }
  }

  static String _occKey(String m, String f, String h) => '$m|$f|$h';
  bool _isOccupied(String m, String f, String h) =>
      _occupied.contains(_occKey(m, f, h));

  /// Catálogo de especialidades. La API (Supabase) es la fuente principal;
  /// si no responde, se usa el catálogo público de Firestore para que el
  /// panel del médico siga funcionando (p. ej. para detectar Cardiología).
  Future<void> _loadEspecialidades() async {
    List<dynamic> data = const [];
    try {
      final res = await _api.getJson('/especialidades');
      if (res.isSuccess) data = res.data?['data'] as List? ?? const [];
    } catch (_) {
      data = const [];
    }
    if (data.isEmpty) {
      try {
        data = await _fs.getList('especialidades');
      } catch (_) {
        data = const [];
      }
    }
    _specialties
      ..clear()
      ..addAll(
        data.whereType<Map>().map(
          (e) => Specialty.fromApi(Map<String, dynamic>.from(e)),
        ),
      );
  }

  Future<void> _loadHorarios() async {
    List<dynamic> data = const [];
    try {
      final res = await _api.getJson('/horarios');
      if (res.isSuccess) data = res.data?['data'] as List? ?? const [];
    } catch (_) {
      data = const [];
    }
    if (data.isEmpty) {
      try {
        data = await _fs.getList('horarios');
      } catch (_) {
        data = const [];
      }
    }
    final byDoctor = <String, Map<String, List<String>>>{};
    for (final h in data) {
      if (h is! Map) continue;
      final med = (h['medico_id'] ?? '').toString();
      final dia = _shortDay((h['dia_semana'] ?? '').toString());
      final slots = _expandSlots(
        (h['hora_inicio'] ?? '').toString(),
        (h['hora_fin'] ?? '').toString(),
      );
      byDoctor[med] ??= {};
      byDoctor[med]![dia] = [...(byDoctor[med]![dia] ?? []), ...slots];
    }
    _schedules
      ..clear()
      ..addAll(byDoctor.map((k, v) => MapEntry(k, DoctorSchedule(v))));
  }

  Future<void> _loadMedicos() async {
    List<dynamic> data = const [];
    try {
      final res = await _api.getJson('/medicos');
      if (res.isSuccess) data = res.data?['data'] as List? ?? const [];
    } catch (_) {
      data = const [];
    }
    if (data.isEmpty) {
      try {
        data = await _fs.getList('medicos');
      } catch (_) {
        data = const [];
      }
    }
    _doctors.clear();
    for (final m in data) {
      if (m is! Map) continue;
      final mm = Map<String, dynamic>.from(m);
      var sid = (mm['especialidad_id'] ?? '').toString();
      if (sid.isEmpty) {
        // Respaldo por nombre para filas sin FK (creadas antes de la
        // migración 004): si no se resuelve, el médico sería invisible al
        // filtrar por especialidad.
        final nombreEsp = (mm['especialidad'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        for (final s in _specialties) {
          if (s.name.trim().toLowerCase() == nombreEsp) {
            sid = s.id;
            break;
          }
        }
      }
      _doctors.add(
        Doctor.fromApi(
          mm,
          specialtyId: sid,
          schedule: _schedules[mm['id'].toString()] ?? const DoctorSchedule({}),
        ),
      );
    }
  }

  /// Lista de pacientes. Fuente: API Supabase (requiere sesión del staff).
  /// Sin sesión no hay lista (el lookup por CI de la reserva usa el
  /// endpoint público /pacientes/buscar). El rol paciente conserva la
  /// lectura acotada en Firestore (su ficha, por uid).
  Future<void> _loadPacientes() async {
    if (_uid == null || _apiToken == null || _isPaciente) {
      if (_isPaciente) {
        final data = await _fs.getList(
          'pacientes',
          scopeField: 'uid',
          scopeValue: _uid,
        );
        _patients
          ..clear()
          ..addAll(data.map(Patient.fromApi));
      } else {
        _patients.clear();
      }
      return;
    }
    final res = await _api.getJson('/pacientes', token: _apiToken);
    if (!res.isSuccess) throw Exception(res.error);
    final data = res.data?['data'];
    _patients
      ..clear()
      ..addAll(
        (data as List? ?? []).whereType<Map>().map(
          (e) => Patient.fromApi(Map<String, dynamic>.from(e)),
        ),
      );
  }

  // Un médico solo debe ver los pacientes que tienen citas o consultas a su nombre.
  // Los pacientes recién creados por el médico en esta sesión se conservan
  // aunque aún no tengan citas o consultas.
  void _scopePatientsToMedico() {
    final mine = <String>{
      for (final a in _appointments) a.patientId,
      for (final c in _consults) c.patientId,
    };
    // Conserva pacientes creados por este médico en la sesión actual.
    mine.addAll(_patientsCreadosPorMedico);
    _patients.removeWhere((p) => !mine.contains(p.id));
  }

  /// Token fresco para la API (usa el cacheado o lo pide a Firebase).
  Future<String?> _token() async {
    if (_apiToken != null) return _apiToken;
    try {
      _apiToken = await FirebaseAuth.instance.currentUser?.getIdToken();
    } catch (_) {
      _apiToken = null;
    }
    return _apiToken;
  }

  /// 401/403 = el backend no reconoce al usuario (aún no vinculado):
  /// se conserva el camino legacy en Firestore en vez de fallar.
  bool _esAuthError(ApiResult res) =>
      res.statusCode == 401 || res.statusCode == 403;

  /// Lista de citas desde la API. El staff ve todo; médico/paciente ven
  /// lo suyo vía /mis-citas (el backend resuelve el perfil desde el token).
  Future<void> _loadCitas() async {
    final token = await _token();
    if (_uid != null && token != null) {
      final path = (!_isMedico && !_isPaciente) ? '/citas' : '/citas/mis-citas';
      final res = await _api.getJson(path, token: token);
      if (res.isSuccess) {
        final data = res.data?['data'];
        final list = (data is Map ? data['citas'] : null) ?? data;
        _appointments
          ..clear()
          ..addAll(
            (list as List? ?? []).whereType<Map>().map(
              (e) => Appointment.fromApi(Map<String, dynamic>.from(e)),
            ),
          );
        return;
      }
      if (!_esAuthError(res)) throw Exception(res.error);
    }
    final data = await _fs.getList(
      'citas',
      scopeField: _isMedico
          ? 'medico_id'
          : (_isPaciente ? 'paciente_id' : null),
      scopeValue: _isMedico || _isPaciente ? _uid : null,
      orderBy: 'fecha',
    );
    _appointments
      ..clear()
      ..addAll(data.map(Appointment.fromApi));
  }

  /// Historial clínico desde la API (el servidor acota al médico a lo suyo).
  Future<void> _loadConsultas() async {
    final token = await _token();
    if (_uid != null && token != null) {
      final res = await _api.getJson('/consultas', token: token);
      if (res.isSuccess) {
        final data = res.data?['data'];
        _consults
          ..clear()
          ..addAll(
            (data as List? ?? []).whereType<Map>().map(
              (e) => ConsultRecord.fromApi(Map<String, dynamic>.from(e)),
            ),
          );
        return;
      }
      if (!_esAuthError(res)) throw Exception(res.error);
    }
    final data = await _fs.getList(
      'consultas',
      scopeField: _isMedico
          ? 'medico_id'
          : (_isPaciente ? 'paciente_id' : null),
      scopeValue: _isMedico || _isPaciente ? _uid : null,
      orderBy: 'fecha',
    );
    _consults
      ..clear()
      ..addAll(data.map(ConsultRecord.fromApi));
  }

  /// Pagos desde la API. `pagos` no tiene columna de médico: se enriquece
  /// el doctorId vía la cita vinculada (lo usa la pantalla de pagos).
  Future<void> _loadPagos() async {
    final token = await _token();
    if (_uid != null && token != null) {
      final res = await _api.getJson('/pagos', token: token);
      if (res.isSuccess) {
        final data = res.data?['data'];
        final medicoDeCita = {for (final a in _appointments) a.id: a.doctorId};
        _payments
          ..clear()
          ..addAll(
            (data as List? ?? []).whereType<Map>().map((e) {
              final p = Payment.fromApi(Map<String, dynamic>.from(e));
              final d = medicoDeCita[p.appointmentId];
              return (d == null || d.isEmpty) ? p : p.copyWith(doctorId: d);
            }),
          );
        return;
      }
      if (!_esAuthError(res)) throw Exception(res.error);
    }
    final data = await _fs.getList(
      'pagos',
      scopeField: _isMedico
          ? 'medico_id'
          : (_isPaciente ? 'paciente_id' : null),
      scopeValue: _isMedico || _isPaciente ? _uid : null,
      orderBy: 'fecha_pago',
    );
    _payments
      ..clear()
      ..addAll(data.map(Payment.fromApi));
  }

  final Map<String, DoctorSchedule> _schedules = {};

  static String _shortDay(String dia) {
    const map = {
      'lunes': 'Lun',
      'martes': 'Mar',
      'miércoles': 'Mié',
      'miercoles': 'Mié',
      'jueves': 'Jue',
      'viernes': 'Vie',
      'sábado': 'Sáb',
      'sabado': 'Sáb',
      'domingo': 'Dom',
    };
    return map[dia.toLowerCase()] ?? 'Lun';
  }

  static List<String> _expandSlots(String ini, String fin) {
    int? toMin(String t) {
      final p = t.split(':');
      if (p.length < 2) return null;
      final h = int.tryParse(p[0]);
      final mi = int.tryParse(p[1]);
      if (h == null || mi == null) return null;
      return h * 60 + mi;
    }

    final a = toMin(ini);
    final b = toMin(fin);
    if (a == null || b == null || b <= a) return const [];
    final out = <String>[];
    for (var m = a; m + 30 <= b; m += 30) {
      final hh = (m ~/ 60).toString().padLeft(2, '0');
      final mm = (m % 60).toString().padLeft(2, '0');
      out.add('$hh:$mm');
    }
    return out;
  }

  // ---- Helpers de resolución ----------------------------------------------
  /// Devuelve null si no existe la especialidad (evita Bad state: No element).
  Specialty? specialtyById(String id) {
    try {
      return _specialties.firstWhere((s) => s.id == id);
    } on StateError {
      return null;
    }
  }

  /// Devuelve null si no existe el médico (evita Bad state: No element).
  Doctor? doctorById(String id) {
    try {
      return _doctors.firstWhere((d) => d.id == id);
    } on StateError {
      return null;
    }
  }

  /// Devuelve null si no existe el paciente (evita Bad state: No element).
  Patient? patientById(String id) {
    try {
      return _patients.firstWhere((p) => p.id == id);
    } on StateError {
      return null;
    }
  }

  String doctorName(String id) {
    final d = doctorById(id);
    return d?.displayName ?? '';
  }

  String patientName(String id) {
    final p = patientById(id);
    return p?.fullName ?? '';
  }

  List<Patient> searchPatients(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return _patients;
    return _patients.where((p) {
      return p.fullName.toLowerCase().contains(q) ||
          p.ci.contains(q) ||
          p.phone.contains(q);
    }).toList();
  }

  String? specialtyNameOf(String? doctorId) {
    if (doctorId == null) return null;
    final d = doctorById(doctorId);
    if (d == null) return null;
    final s = specialtyById(d.specialtyId);
    return s?.name;
  }

  /// Resuelve el perfil de médico del usuario. Prioriza el id guardado en
  /// Firestore y, si falta o no coincide, cae al email de la sesión (casos en
  /// los que el perfil se creó sin `perfilId`).
  Doctor? doctorForUser(String? doctorId, {String? email, String? name}) {
    if (doctorId != null && doctorId.isNotEmpty) {
      for (final d in _doctors) {
        if (d.id == doctorId) return d;
      }
    }
    final mail = (email ?? '').trim().toLowerCase();
    if (mail.isNotEmpty) {
      for (final d in _doctors) {
        if (d.email.trim().toLowerCase() == mail) return d;
      }
    }
    final nombre = _normalizar(name ?? '');
    if (nombre.isNotEmpty) {
      for (final d in _doctors) {
        if (_normalizar(d.name) == nombre) return d;
      }
    }
    return null;
  }

  static String _normalizar(String texto) => texto
      .toLowerCase()
      .replaceAll(RegExp('[áàäâ]'), 'a')
      .replaceAll(RegExp('[éèëê]'), 'e')
      .replaceAll(RegExp('[íìïî]'), 'i')
      .replaceAll(RegExp('[óòöô]'), 'o')
      .replaceAll(RegExp('[úùüû]'), 'u')
      .trim();

  /// True si el médico indicado pertenece a la especialidad Cardiología.
  /// Acepta el id de Firestore o el email como respaldo y usa el nombre de la
  /// especialidad (FK o texto legacy) para no depender solo del catálogo.
  bool esCardiologo(String? doctorId, {String? email, String? name}) {
    final doctor = doctorForUser(doctorId, email: email, name: name);
    if (doctor == null) return false;

    for (final s in _specialties) {
      if (s.id == doctor.specialtyId) return s.isCardiologia;
    }
    return _normalizar(doctor.specialtyName).contains('cardi');
  }

  List<Doctor> doctorsBySpecialty(String specialtyId) =>
      _doctors.where((d) => d.specialtyId == specialtyId).toList();

  Doctor? firstActiveDoctor(String specialtyId) {
    for (final d in _doctors) {
      if (d.specialtyId == specialtyId && d.active) return d;
    }
    return null;
  }

  List<Doctor> get activeDoctors => _doctors.where((d) => d.active).toList();

  List<Appointment> appointmentsOfDoctor(String doctorId) =>
      _appointments.where((a) => a.doctorId == doctorId).toList()
        ..sort((a, b) => a.date.compareTo(b.date));

  List<Appointment> appointmentsOfPatient(String patientId) =>
      _appointments.where((a) => a.patientId == patientId).toList()
        ..sort((a, b) => b.date.compareTo(a.date));

  List<Appointment> appointmentsOfDay(DateTime day) =>
      _appointments
          .where(
            (a) =>
                a.date.year == day.year &&
                a.date.month == day.month &&
                a.date.day == day.day,
          )
          .toList()
        ..sort((a, b) => a.time.compareTo(b.time));

  List<ConsultRecord> historyOf(String patientId) =>
      _consults.where((c) => c.patientId == patientId).toList()
        ..sort((a, b) => b.date.compareTo(a.date));

  /// Devuelve el pago vinculado a una cita, o null si no tiene.
  Payment? paymentOfAppointment(String appointmentId) {
    for (final p in _payments) {
      if (p.appointmentId == appointmentId) return p;
    }
    return null;
  }

  // ---- Disponibilidad ------------------------------------------------------
  bool isSlotAvailable({
    required String doctorId,
    required DateTime date,
    required String time,
    String? excludeAppointmentId,
  }) {
    final doctor = doctorById(doctorId);
    if (doctor == null || !doctor.active) return false;
    final dayName = _weekdayName(date.weekday);
    if (!doctor.schedule.forDay(dayName).contains(time)) return false;

    final occupied = _appointments.any(
      (a) =>
          a.doctorId == doctorId &&
          a.date.year == date.year &&
          a.date.month == date.month &&
          a.date.day == date.day &&
          a.time == time &&
          a.status != AppointmentStatus.cancelada &&
          a.status != AppointmentStatus.noAsistio &&
          a.id != excludeAppointmentId,
    );
    if (occupied) return false;
    if (_isOccupied(doctorId, _fmt(date), time)) return false;
    return true;
  }

  List<String> availableSlots(String doctorId, DateTime date) {
    final doctor = doctorById(doctorId);
    if (doctor == null) return const [];
    final dayName = _weekdayName(date.weekday);
    return kTimeSlots.where((t) {
      if (!doctor.schedule.forDay(dayName).contains(t)) return false;
      return isSlotAvailable(doctorId: doctorId, date: date, time: t);
    }).toList();
  }

  static String _weekdayName(int weekday) => switch (weekday) {
    1 => 'Lun',
    2 => 'Mar',
    3 => 'Mié',
    4 => 'Jue',
    5 => 'Vie',
    6 => 'Sáb',
    _ => 'Lun',
  };

  String _fmt(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  // ---- Mutaciones (pacientes, citas, consultas y pagos: API Supabase con
  // fallback Firestore ante 401/403; ver puentes legacy) --
  /// Cuerpo para POST/PUT /pacientes: el backend usa `contacto_emergencia`
  /// (`observaciones` es solo el campo equivalente en Firestore).
  Map<String, dynamic> _patientApiBody(Patient p) {
    final body = p.toApiJson();
    if (p.observaciones.isNotEmpty) {
      body['contacto_emergencia'] = p.observaciones;
    }
    return body;
  }

  Future<Patient?> addPatient(Patient p) async {
    try {
      if (_apiToken == null) throw Exception('Sin sesión');
      final res = await _api.postJson(
        '/pacientes',
        _patientApiBody(p),
        token: _apiToken,
      );
      if (!res.isSuccess) throw Exception(res.error);
      final created = Patient.fromApi(
        Map<String, dynamic>.from(res.data?['data'] as Map),
      );
      _patients.add(created);
      // Marca al paciente como creado por este médico para que no sea
      // filtrado por _scopePatientsToMedico antes de tener citas.
      _patientsCreadosPorMedico.add(created.id);
      notifyListeners();
      return created;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return null;
    }
  }

  Future<String?> updatePatient(Patient p) async {
    try {
      if (_apiToken == null) throw Exception('Sin sesión');
      final res = await _api.putJson(
        '/pacientes/${p.id}',
        _patientApiBody(p),
        token: _apiToken,
      );
      if (!res.isSuccess) throw Exception(res.error);
      final updated = Patient.fromApi(
        Map<String, dynamic>.from(res.data?['data'] as Map),
      );
      final i = _patients.indexWhere((x) => x.id == p.id);
      if (i >= 0) _patients[i] = updated;
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  /// Puente legacy APAGADO (Fase 6): la foto del rostro ya viaja por el
  /// pack facial del backend (`_subirPackBackend`); nada lee `foto_base64`
  /// de Firestore. Se conserva la firma para no tocar al llamador.
  Future<String?> setPatientFace(String patientId, String base64) async {
    return null;
  }

  /// Nombre largo del día para la API (horarios.dia_semana).
  static String _diaLargo(String short) =>
      const {
        'Lun': 'Lunes',
        'Mar': 'Martes',
        'Mié': 'Miércoles',
        'Jue': 'Jueves',
        'Vie': 'Viernes',
        'Sáb': 'Sábado',
        'Dom': 'Domingo',
      }[short] ??
      short;

  /// Suma 30 min a un 'HH:mm' (para cerrar el rango del último slot).
  static String _mas30(String t) {
    final p = t.split(':');
    final total =
        (int.tryParse(p[0]) ?? 0) * 60 + (int.tryParse(p[1]) ?? 0) + 30;
    return '${((total ~/ 60) % 24).toString().padLeft(2, '0')}:${(total % 60).toString().padLeft(2, '0')}';
  }

  /// Reemplaza los horarios del médico en el backend, día por día: cada día
  /// se borra y se inserta de inmediato, y los días marcados "Sin atención"
  /// se eliminan al final. Si algo falla a mitad, los días no tocados
  /// conservan su horario (nunca se pierde todo el horario del médico).
  /// Devuelve mensaje de error o null.
  Future<String?> _reemplazarHorariosApi(
    String medicoId,
    DoctorSchedule schedule,
    String token,
  ) async {
    final actual = await _api.getJson(
      '/medicos/$medicoId/horarios',
      token: token,
    );
    if (!actual.isSuccess) return actual.error.toString();
    final existentes = <String, List<String>>{}; // dia corto -> ids de horarios
    for (final h in (actual.data?['data'] as List? ?? [])) {
      if (h is! Map) continue;
      final hid = (h['id'] ?? '').toString();
      if (hid.isEmpty) continue;
      final dia = _shortDay((h['dia_semana'] ?? '').toString());
      (existentes[dia] ??= []).add(hid);
    }
    for (final entry in schedule.byDay.entries) {
      final slots = entry.value;
      if (slots.isEmpty) continue;
      for (final previo in existentes.remove(entry.key) ?? const <String>[]) {
        final del = await _api.deleteJson('/horarios/$previo', token: token);
        if (!del.isSuccess) return del.error.toString();
      }
      final ins = await _api.postJson('/medicos/$medicoId/horarios', {
        'dia_semana': _diaLargo(entry.key),
        'hora_inicio': slots.first,
        'hora_fin': _mas30(slots.last),
      }, token: token);
      if (!ins.isSuccess) return ins.error.toString();
    }
    // Días que quedaron sin atención (no están en el nuevo horario).
    for (final ids in existentes.values) {
      for (final hid in ids) {
        final del = await _api.deleteJson('/horarios/$hid', token: token);
        if (!del.isSuccess) return del.error.toString();
      }
    }
    return null;
  }

  /// Nombres separados para la API (el backend exige nombre y apellido).
  static List<String> _nombreApellido(String full) {
    final partes = full.trim().split(RegExp(r'\s+'));
    if (partes.length < 2) return [full.trim(), full.trim()];
    return [partes.first, partes.sublist(1).join(' ')];
  }

  Future<Doctor?> addDoctor(Doctor d) async {
    try {
      final token = await _token();
      if (token == null) throw Exception('Sin sesión');
      final na = _nombreApellido(d.name);
      final res = await _api.postJson('/medicos', {
        ...d.toApiJson(especialidad: specialtyById(d.specialtyId)?.name ?? ''),
        'nombre': na[0],
        'apellido': na[1],
      }, token: token);
      if (!res.isSuccess) throw Exception(res.error);
      final row = Map<String, dynamic>.from(res.data?['data'] as Map);
      final id = row['id'].toString();
      final herr = await _reemplazarHorariosApi(id, d.schedule, token);
      if (herr != null) throw Exception(herr);
      final created = Doctor.fromApi(
        row,
        specialtyId: (row['especialidad_id'] ?? d.specialtyId).toString(),
        schedule: d.schedule,
      );
      _doctors.add(created);
      notifyListeners();
      return created;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return null;
    }
  }

  Future<String?> updateDoctor(Doctor d) async {
    try {
      final token = await _token();
      if (token == null) throw Exception('Sin sesión');
      final na = _nombreApellido(d.name);
      final res = await _api.putJson('/medicos/${d.id}', {
        'nombre': na[0],
        'apellido': na[1],
        'especialidad': specialtyById(d.specialtyId)?.name ?? '',
        'titulo': d.title,
        'descripcion': d.description,
        'anios_experiencia': d.yearsExperience,
      }, token: token);
      if (!res.isSuccess) throw Exception(res.error);
      var row = Map<String, dynamic>.from(res.data?['data'] as Map);
      // El formulario también edita el flag activo (PUT no lo toca):
      // si difiere, se invierte una vez vía PATCH.
      final quiereActivo = d.active;
      final quedoActivo = row['activo'] ?? true;
      if ((quedoActivo == true) != quiereActivo) {
        final tog = await _api.patchJson(
          '/medicos/${d.id}/estado',
          {},
          token: token,
        );
        if (!tog.isSuccess) throw Exception(tog.error);
        row = Map<String, dynamic>.from(tog.data?['data'] as Map);
      }
      final herr = await _reemplazarHorariosApi(d.id, d.schedule, token);
      if (herr != null) throw Exception(herr);
      final i = _doctors.indexWhere((x) => x.id == d.id);
      if (i >= 0) {
        _doctors[i] = Doctor.fromApi(
          row,
          specialtyId: (row['especialidad_id'] ?? d.specialtyId).toString(),
          schedule: d.schedule,
        );
      }
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> toggleDoctorActive(String id) async {
    try {
      final token = await _token();
      if (token == null) throw Exception('Sin sesión');
      final res = await _api.patchJson('/medicos/$id/estado', {}, token: token);
      if (!res.isSuccess) throw Exception(res.error);
      final row = Map<String, dynamic>.from(res.data?['data'] as Map);
      final i = _doctors.indexWhere((x) => x.id == id);
      if (i >= 0) {
        final current = _doctors[i];
        _doctors[i] = Doctor.fromApi(
          row,
          specialtyId: current.specialtyId,
          schedule: current.schedule,
        );
      }
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  /// El médico reemplaza sus propios horarios (días y franjas) vía API.
  /// Devuelve null en éxito o el mensaje de error.
  Future<String?> updateMySchedule(
    String medicoId,
    DoctorSchedule schedule,
  ) async {
    try {
      final token = await _token();
      if (token == null) throw Exception('Sin sesión');
      final herr = await _reemplazarHorariosApi(medicoId, schedule, token);
      if (herr != null) throw Exception(herr);
      _schedules[medicoId] = schedule;
      final i = _doctors.indexWhere((x) => x.id == medicoId);
      if (i >= 0) _doctors[i] = _doctors[i].copyWith(schedule: schedule);
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> bookAppointment({
    required String patientId,
    required String doctorId,
    required DateTime date,
    required String time,
    required String reason,
  }) async {
    final medicoId = _isMedico ? (_uid ?? doctorId) : doctorId;
    final fecha = _fmt(date);
    // Vía API (el servidor valida horario, evita duplicados con la BD y
    // fuerza el estado inicial). Sin sesión o sin vínculo en el backend
    // (401/403) se conserva el camino legacy en Firestore.
    final token = await _token();
    if (token != null) {
      final res = await _api.postJson('/citas', {
        'paciente_id': patientId,
        'medico_id': medicoId,
        'fecha': fecha,
        'hora': time,
        'motivo': reason,
      }, token: token);
      if (res.isSuccess) {
        final cita = Appointment.fromApi(
          Map<String, dynamic>.from(res.data?['data'] as Map),
        );
        _appointments.add(cita);
        _occupied.add(_occKey(cita.doctorId, fecha, cita.time));
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    final body = {
      'paciente_id': patientId,
      'medico_id': medicoId,
      'fecha': fecha,
      'hora': time,
      'motivo': reason,
      'estado': AppointmentStatus.pendiente.toApi(),
    };
    try {
      // Camino legacy (reserva pública sin sesión o usuario aún no
      // vinculado en el backend). Solo escribe la cita: el overlay
      // `disponibilidad` ya no lo lee nadie (Fase 6).
      final citaRef = FirebaseFirestore.instance.collection('citas').doc();
      final citaId = citaRef.id;
      await citaRef.set({...body, 'id': citaId});
      _appointments.add(Appointment.fromApi({...body, 'id': citaId}));
      _occupied.add(_occKey(medicoId, fecha, time));
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> setAppointmentStatus(
    String id,
    AppointmentStatus status,
  ) async {
    final token = await _token();
    if (token != null) {
      final res = await _api.patchJson('/citas/$id/estado', {
        'estado': status.toApi(),
      }, token: token);
      if (res.isSuccess) {
        final updated = Appointment.fromApi(
          Map<String, dynamic>.from(res.data?['data'] as Map),
        );
        final i = _appointments.indexWhere((a) => a.id == id);
        if (i >= 0) _appointments[i] = updated;
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    try {
      await _fs.update('citas', id, {'estado': status.toApi()});
      final i = _appointments.indexWhere((a) => a.id == id);
      if (i >= 0) {
        _appointments[i] = _appointments[i].copyWith(status: status);
      }
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> cancelAppointment(String id) async {
    final token = await _token();
    if (token != null) {
      final res = await _api.deleteJson('/citas/$id', token: token);
      if (res.isSuccess) {
        final updated = Appointment.fromApi(
          Map<String, dynamic>.from(res.data?['data'] as Map),
        );
        final i = _appointments.indexWhere((a) => a.id == id);
        if (i >= 0) {
          _occupied.remove(
            _occKey(updated.doctorId, _fmt(updated.date), updated.time),
          );
          _appointments[i] = updated;
        }
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    final i = _appointments.indexWhere((a) => a.id == id);
    final old = i >= 0 ? _appointments[i] : null;
    try {
      await _fs.update('citas', id, {
        'estado': AppointmentStatus.cancelada.toApi(),
      });
      if (old != null) {
        _occupied.remove(_occKey(old.doctorId, _fmt(old.date), old.time));
      }
      if (i >= 0) {
        _appointments[i] = _appointments[i].copyWith(
          status: AppointmentStatus.cancelada,
        );
      }
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> rescheduleAppointment(
    String id,
    DateTime date,
    String time,
  ) async {
    final i = _appointments.indexWhere((a) => a.id == id);
    final old = i >= 0 ? _appointments[i] : null;
    final medicoId = old?.doctorId ?? _uid ?? '';
    final nuevaFecha = _fmt(date);
    // Vía API (valida disponibilidad; si la cita estaba confirmada vuelve
    // a programada en el servidor, igual que abajo).
    final token = await _token();
    if (token != null) {
      final res = await _api.putJson('/citas/$id', {
        'fecha': nuevaFecha,
        'hora': time,
      }, token: token);
      if (res.isSuccess) {
        final updated = Appointment.fromApi(
          Map<String, dynamic>.from(res.data?['data'] as Map),
        );
        if (old != null) {
          _occupied.remove(_occKey(old.doctorId, _fmt(old.date), old.time));
        }
        _occupied.add(
          _occKey(updated.doctorId, _fmt(updated.date), updated.time),
        );
        if (i >= 0) _appointments[i] = updated;
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    try {
      await FirebaseFirestore.instance.collection('citas').doc(id).update({
        'fecha': nuevaFecha,
        'hora': time,
        'estado': AppointmentStatus.pendiente.toApi(),
      });
      if (old != null) {
        _occupied.remove(_occKey(old.doctorId, _fmt(old.date), old.time));
      }
      _occupied.add(_occKey(medicoId, nuevaFecha, time));
      if (i >= 0) {
        _appointments[i] = _appointments[i].copyWith(
          date: date,
          time: time,
          status: AppointmentStatus.pendiente,
        );
      }
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> addConsult(ConsultRecord c) async {
    // Vía API (un médico archiva bajo su perfil en el servidor).
    final token = await _token();
    if (token != null) {
      final res = await _api.postJson(
        '/consultas',
        c.toApiJson(),
        token: token,
      );
      if (res.isSuccess) {
        _consults.add(
          ConsultRecord.fromApi(
            Map<String, dynamic>.from(res.data?['data'] as Map),
          ),
        );
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    try {
      final data = {...c.toApiJson()};
      if (_isMedico) data['medico_id'] = _uid;
      final id = await _fs.add('consultas', data);
      _consults.add(ConsultRecord.fromApi({...data, 'id': id}));
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> addPayment(Payment p) async {
    // Vía API (el servidor fuerza estado pagado y fecha actual; `pagos`
    // no tiene columna de médico: el doctorId se deriva de la cita).
    final token = await _token();
    if (token != null) {
      final res = await _api.postJson('/pagos', {
        'paciente_id': p.patientId,
        'cita_id': p.appointmentId.isEmpty ? null : p.appointmentId,
        'monto': p.amount,
        'metodo_pago': p.method.toApi(),
      }, token: token);
      if (res.isSuccess) {
        var created = Payment.fromApi(
          Map<String, dynamic>.from(res.data?['data'] as Map),
        );
        for (final a in _appointments) {
          if (a.id == created.appointmentId && a.doctorId.isNotEmpty) {
            created = created.copyWith(doctorId: a.doctorId);
            break;
          }
        }
        _payments.add(created);
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    final body = {
      'paciente_id': p.patientId,
      'cita_id': p.appointmentId,
      'monto': p.amount,
      'metodo_pago': p.method.toApi(),
      'estado': p.status.toApi(),
      'fecha_pago': _fmt(p.date),
      if (_isMedico) 'medico_id': _uid,
    };
    try {
      final id = await _fs.add('pagos', body);
      _payments.add(Payment.fromApi({...body, 'id': id}));
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  Future<String?> setPaymentStatus(String id, PaymentStatus status) async {
    final token = await _token();
    if (token != null) {
      final res = await _api.patchJson('/pagos/$id/estado', {
        'estado': status.toApi(),
      }, token: token);
      if (res.isSuccess) {
        final updated = Payment.fromApi(
          Map<String, dynamic>.from(res.data?['data'] as Map),
        );
        final i = _payments.indexWhere((x) => x.id == id);
        if (i >= 0) {
          final d = _payments[i].doctorId;
          _payments[i] = (d.isEmpty) ? updated : updated.copyWith(doctorId: d);
        }
        notifyListeners();
        return null;
      }
      if (!_esAuthError(res)) {
        _error = res.error.toString();
        notifyListeners();
        return _error;
      }
    }
    try {
      await _fs.update('pagos', id, {'estado': status.toApi()});
      final i = _payments.indexWhere((x) => x.id == id);
      if (i >= 0) _payments[i] = _payments[i].copyWith(status: status);
      notifyListeners();
      return null;
    } catch (e) {
      _error = e.toString();
      notifyListeners();
      return _error.toString();
    }
  }

  // ---- Estadísticas (Dashboard) -------------------------------------------
  int get totalPatients => _patients.length;
  int get totalDoctors => _doctors.length;
  int get activeDoctorCount => activeDoctors.length;
  int get appointmentsToday => appointmentsOfDay(DateTime.now()).length;
  int countByStatus(AppointmentStatus s) =>
      _appointments.where((a) => a.status == s).length;
  int countByStatusToday(AppointmentStatus s) =>
      appointmentsOfDay(DateTime.now()).where((a) => a.status == s).length;
  double get totalIncome => _payments
      .where((p) => p.status == PaymentStatus.pagado)
      .fold(0, (acc, p) => acc + p.amount);
  int get pendingPayments =>
      _payments.where((p) => p.status == PaymentStatus.pendiente).length;

  int citasEnRango(DateTime desde, DateTime hasta, {String? doctorId}) =>
      _appointments.where((a) {
        final inRange = !a.date.isBefore(desde) && !a.date.isAfter(hasta);
        if (!inRange) return false;
        if (doctorId != null && a.doctorId != doctorId) return false;
        return true;
      }).length;

  int citasPorEstadoEnRango(
    DateTime desde,
    DateTime hasta,
    AppointmentStatus s,
  ) => _appointments
      .where(
        (a) =>
            a.status == s && !a.date.isBefore(desde) && !a.date.isAfter(hasta),
      )
      .length;

  double ingresosEnRango(DateTime desde, DateTime hasta) => _payments
      .where(
        (p) =>
            p.status == PaymentStatus.pagado &&
            !p.date.isBefore(desde) &&
            !p.date.isAfter(hasta),
      )
      .fold(0, (acc, p) => acc + p.amount);

  Map<Doctor, int> citasPorDoctorEnRango(DateTime desde, DateTime hasta) {
    final map = <Doctor, int>{};
    for (final d in _doctors) {
      map[d] = _appointments
          .where(
            (a) =>
                a.doctorId == d.id &&
                !a.date.isBefore(desde) &&
                !a.date.isAfter(hasta),
          )
          .length;
    }
    return map;
  }

  Map<String, int> citasPorEspecialidadEnRango(DateTime desde, DateTime hasta) {
    final map = <String, int>{};
    for (final s in _specialties) {
      final count = _appointments.where((a) {
        final inRange = !a.date.isBefore(desde) && !a.date.isAfter(hasta);
        if (!inRange) return false;
        final d = doctorById(a.doctorId);
        if (d == null) return false;
        return d.specialtyId == s.id;
      }).length;
      map[s.name] = count;
    }
    return map;
  }

  // ---- Utilidades ----------------------------------------------------------
  void _loadMock() {
    _specialties.addAll(MockData.specialties);
    _doctors.addAll(MockData.doctors);
    _patients.addAll(MockData.patients);
    _appointments.addAll(MockData.appointments);
    _consults.addAll(MockData.consults);
    _payments.addAll(MockData.payments);
  }

  void resetDemo() {
    _patients.clear();
    _doctors.clear();
    _specialties.clear();
    _appointments.clear();
    _consults.clear();
    _payments.clear();
    _loadMock();
    notifyListeners();
  }
}
