import 'package:flutter_test/flutter_test.dart';

import 'package:consultorio_clinico/features/internal/ecg/ecg_csv.dart';

void main() {
  test('numeroEcg descarta NaN, Infinity y celdas vacías', () {
    expect(numeroEcg('0.25'), 0.25);
    expect(numeroEcg('0,25'), 0.25);
    expect(numeroEcg('1,234.5'), 1234.5);
    expect(numeroEcg(''), isNull);
    expect(numeroEcg('NaN'), isNull);
    expect(numeroEcg('nan'), isNull);
    expect(numeroEcg('Infinity'), isNull);
    expect(numeroEcg('-Infinity'), isNull);
  });

  test('parsearDerivacionV1 ignora NaN en la primera fila de V1', () {
    // Reproduce el fallo reportado: la columna 7 empieza con NaN. Antes,
    // min/rango quedaban en NaN y el trazado se dibujaba en blanco.
    final filas = <String>[];
    for (var i = 0; i < 2500; i++) {
      final row = [for (var c = 0; c < 12; c++) '0.${(i + c) % 9}'];
      if (i < 3) row[6] = 'NaN';
      filas.add(row.join(','));
    }
    final puntos = parsearDerivacionV1(filas.join('\n'));

    expect(puntos, isNotEmpty);
    expect(puntos.length, 2497);
    expect(puntos.every((p) => p.isFinite), isTrue);
    final min = puntos.reduce((a, b) => a < b ? a : b);
    final max = puntos.reduce((a, b) => a > b ? a : b);
    expect(min.isFinite, isTrue);
    expect((max - min).isFinite, isTrue);
  });

  test('parsearDerivacionV1 lee archivos transpuestos (12 filas x 2500)', () {
    final filas = <String>[
      for (var derivacion = 0; derivacion < 12; derivacion++)
        [for (var i = 0; i < 2500; i++) '${derivacion + i / 1000}'].join(','),
    ];
    final puntos = parsearDerivacionV1(filas.join('\n'));

    expect(puntos.length, 2500);
    // Fila 7 (índice 6) = derivación V1.
    expect(puntos.first, closeTo(6.0, 1e-9));
    expect(puntos.last, closeTo(6.0 + 2.499, 1e-9));
  });

  test('parsearDerivacionV1 tolera separadores y encabezados', () {
    final texto = [
      'I;II;III;aVR;aVL;aVF;V1;V2;V3;V4;V5;V6',
      '0,1;0,2;0,3;0,4;0,5;0,6;0,7;0,8;0,9;1,0;1,1;1,2',
      '0,2;0,3;0,4;0,5;0,6;0,7;0,8;0,9;1,0;1,1;1,2;1,3',
    ].join('\n');
    final puntos = parsearDerivacionV1(texto);

    expect(puntos, [0.7, 0.8]);
  });

  test('parsearDerivacionV1 devuelve vacío si no hay lecturas', () {
    expect(parsearDerivacionV1(''), isEmpty);
    expect(parsearDerivacionV1('solo texto\nsin numeros'), isEmpty);
  });
}
