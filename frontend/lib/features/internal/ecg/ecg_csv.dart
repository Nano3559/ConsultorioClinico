import 'dart:math' as math;

/// Utilidades de lectura del CSV de ECG.
///
/// El trazado de la vista necesita valores finitos: un solo `NaN` o
/// `Infinity` produce coordenadas no finitas y Flutter Web (CanvasKit)
/// descarta el dibujo, dejando el lienzo en blanco. Por eso aquí se
/// descartan esos valores en lugar de propagarlos.

/// Convierte un token a número aceptando coma decimal ("0,5").
///
/// Devuelve `null` para celdas vacías, texto no numérico y valores no
/// finitos (`NaN`, `Infinity`), que el servicio de IA imputa a 0.
double? numeroEcg(String token) {
  var t = token.trim().replaceAll('\u00a0', '').replaceAll(' ', '');
  if (t.isEmpty) return null;
  if (t.contains(',') && !t.contains('.')) {
    t = t.replaceAll(',', '.'); // coma decimal
  } else if (t.contains(',')) {
    t = t.replaceAll(',', ''); // separador de miles
  }
  final valor = double.tryParse(t);
  return valor != null && valor.isFinite ? valor : null;
}

/// Extrae la derivación V1 del CSV (columna 7 / fila 7) para el trazado.
///
/// Tolera separadores `;`, tabulación y `,`, encabezados, coma decimal y
/// archivos transpuestos (12 derivaciones en filas), igual que el backend.
/// Solo devuelve lecturas finitas.
List<double> parsearDerivacionV1(String texto) {
  final lineas = texto
      .split(RegExp(r'\r?\n'))
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lineas.isEmpty) return const [];

  var delim = ',';
  for (final c in [';', '\t', ',']) {
    if (lineas.first.contains(c)) {
      delim = c;
      break;
    }
  }

  final filas = <List<double?>>[];
  for (final ln in lineas) {
    final partes = ln.split(delim);
    if (partes.length < 2) continue;
    final fila = partes.map(numeroEcg).toList();
    // Encabezado o metadatos sin valores numéricos: se ignora.
    if (fila.every((v) => v == null)) continue;
    filas.add(fila);
  }
  if (filas.isEmpty) return const [];

  final ancho = filas.map((f) => f.length).reduce(math.max);
  for (final f in filas) {
    while (f.length < ancho) {
      f.add(null);
    }
  }

  final transpuesto = filas.length <= 15 && ancho > 15;
  final serie = transpuesto
      ? filas[filas.length > 6 ? 6 : 0]
      : [for (final f in filas) f[ancho > 6 ? 6 : 0]];

  return [for (final v in serie) ?v];
}
