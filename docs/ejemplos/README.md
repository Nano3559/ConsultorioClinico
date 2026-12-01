# Ejemplos de CSV para el análisis de ECG

Archivo de muestra para probar el módulo **Evaluación de ECG con IA** del panel del
cardiólogo.

## `ECG_prueba_12_derivaciones.csv`

| Dato | Valor |
|---|---|
| Formato | CSV separado por comas, **sin cabecera** |
| Filas | 2500 (500 Hz ≈ 5 segundos) |
| Columnas | 12 derivaciones: I, II, III, aVR, aVL, aVF, V1–V6 |
| Tamaño | ~225 KB |
| Resultado esperado | Bloqueo de Rama Izquierda (LBBB) ≈ 90 % |

Cada fila es una muestra en el tiempo; cada columna es una derivación. Los valores
son amplitudes en milivoltios (se aceptan nulos/NaN: el servicio los imputa a 0).

## Cómo usarlo

1. Entra a la web con una cuenta de médico cuya especialidad sea **Cardiología**.
2. Abre **Mi panel → Evaluación de ECG con IA**.
3. Selecciona `ECG_prueba_12_derivaciones.csv`.
4. Pulsa **Ejecutar Inferencia IA**.

El resultado es una orientación académica: **no es un diagnóstico clínico**.
