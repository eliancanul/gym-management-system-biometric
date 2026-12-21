# Resumen de Cobro y Comprobante Interno (No Fiscal)

Este documento recoge las decisiones por defecto, el diseño de esquema, las reglas de validación y el flujo de interfaz para mostrar el resumen previo al cobro y emitir comprobantes internos (issue #13). El comprobante interno **no sustituye ni constituye facturación fiscal**.

---

## 1. Decisiones por Defecto

1. **Resumen previo a confirmar:**
   - Antes de persistir el pago, `PagoButWindow` consulta al servidor (`Miembro_Conexion.PrepararResumenCobro`) y muestra **socio**, **plan** (nombre y duración), **monto**, **medio de pago**, **fecha de pago** y **nueva vigencia** calculada con la misma regla determinista del servidor ([VigenciaCalculador.cs](../Gym_System.Core/Gym_System.Core/VigenciaCalculador.cs)), indicando si conserva días restantes en renovaciones anticipadas.
   - Al confirmar, se envía al servidor la instantánea mostrada (`InstantaneaPlanMostrado`), la cual es **obligatoria** en bases con la migración 005 aplicada y también se persiste junto con la referencia pendiente en `RegistroReferenciasCobroPendientes` para sobrevivir al cierre/reapertura de la ventana tras una respuesta incierta. Dentro de la misma transacción SQL bajo bloqueo (`UPDLOCK, ROWLOCK`), el servidor compara precio, duración, unidad, nombre, estado activo y nueva vigencia resultante contra lo mostrado.
   - Si el plan o la vigencia cambiaron entre el resumen y la confirmación (incluso tras reabrir la ventana y reintentar con la misma referencia), el servidor revierte sin crear ningún pago y lanza `PlanModificadoDuranteCobroException` con el resumen actualizado (o `null` si el plan fue retirado). La interfaz informa exactamente qué cambió y exige **reconfirmar**; nunca cobra con datos distintos de los mostrados.
   - Si el pago ya se había confirmado previamente en un intento anterior con la misma `ReferenciaOperacion` (reintento idempotente tras timeout), el servidor recupera el pago ya registrado aunque el plan haya cambiado después.

2. **Medio de pago obligatorio (lista configurable — acordar con recepción):**
   - Cada cobro nuevo (tanto por `RegistrarPago` / `RegistrarPagoIdempotente` como por `RegistrarPagoHistorial`) exige seleccionar explícitamente un medio de pago de la lista configurada y contar con operador autenticado; no se preselecciona ninguno por defecto.
   - Lista por defecto: **`Efectivo`**, **`Tarjeta`**, **`Transferencia`**.
   - Se configura en [Sistema_Gimnasio/App.config](../Sistema_Gimnasio/App.config) mediante `<add key="MediosPagoPermitidos" value="Efectivo,Tarjeta,Transferencia" />` y se valida en `Gym_System.Core` (`MedioPagoCatalogo.NormalizarYValidar`) y en SQL Server (`CK_Pagos_Comprobante_Obligatorio`, que exige `MedioPago`, `OperadorId` y `OperadorUsuario` en todo pago posterior a la migración 005).
   - **Nota operativa:** la lista definitiva de medios de pago aceptados debe acordarse con recepción antes del despliegue en producción.

3. **Comprobante interno (no fiscal) y reconsulta/reimpresión:**
   - **Folio legible y único solo para pagos con medio de pago:** columna calculada persistida `dbo.Pagos.FolioComprobante` derivada del `id` del pago con formato `COMP-000001` únicamente cuando `MedioPago` es no vacío (`NULL` en pagos legados anteriores a 005 sin medio de pago), respaldada por el índice único filtrado `UX_Pagos_FolioComprobante WHERE MedioPago IS NOT NULL`. Al ser calculada y persistida, no requiere `UPDATE` sobre `dbo.Pagos` y mantiene el modelo append-only de `rl_GymAppRuntime`.
   - **Contenido:** folio, concepto (plan y duración), fecha, monto, medio de pago, socio, nueva vigencia, operador y referencia de operación, más la leyenda explícita `DOCUMENTO INTERNO — NO VÁLIDO COMO COMPROBANTE FISCAL`.
   - **Reconsulta y reimpresión sin nuevo cargo:** desde [MiembrosView.xaml](../Sistema_Gimnasio/MiembrosView.xaml) (botón de comprobantes por socio) se abre [HistorialComprobantesWindow.xaml](../Sistema_Gimnasio/HistorialComprobantesWindow.xaml), que consulta únicamente en modo lectura (`ObtenerComprobantesPorMiembro`, `ObtenerComprobantePorPagoId`, `ObtenerComprobantePorReferencia` y `ObtenerComprobantePorFolio`) y abre [ComprobanteWindow.xaml](../Sistema_Gimnasio/ComprobanteWindow.xaml) con el sello de reimpresión.
   - **Impresión WPF sin dependencias nuevas:** [ComprobanteDocumentoBuilder.cs](../Sistema_Gimnasio/ComprobanteDocumentoBuilder.cs) construye un `FlowDocument` nativo de WPF y lo imprime mediante `PrintDialog`, sin añadir paquetes NuGet.

4. **Estados de la interfaz mientras se guarda (`CoordinadorEstadoCobro`):**
   - **Selección:** captura de plan activo, medio de pago obligatorio y fecha.
   - **Resumen:** muestra los datos calculados por el servidor y exige confirmación explícita (o volver a modificar).
   - **En curso:** todos los controles y botones quedan bloqueados, se muestra progreso y se impide el cierre accidental mientras la operación se ejecuta en segundo plano.
   - **Confirmado:** muestra el comprobante interno emitido con opciones para visualizar e imprimir.
   - **Resultado incierto:** ante timeout o pérdida de conexión, **bloquea un nuevo cobro y no permite descartar la referencia pendiente para generar un GUID nuevo** (protección frente a doble cobro incluso bajo `READ_COMMITTED_SNAPSHOT`, issue #35). Ofrece **«Verificar estado del cobro»** (`VerificarPagoPendiente` + `ObtenerPagoPorReferencia` con `UPDLOCK` sobre el socio y `WITH (READCOMMITTEDLOCK)` sobre `dbo.Pagos`, esperando a cualquier transacción concurrente en curso). Si el pago ya se había guardado, muestra directamente su comprobante sin duplicar el cargo; si tras la lectura confirmada todavía no existe en SQL, habilita reintentar con la **misma referencia** y la **instantánea del resumen persistida**.
   - **Anular cobro pendiente:** si el intento se revirtió y el socio decide pagar con otro medio, cambiar de plan o no pagar, el botón **«Anular cobro pendiente»** cancela la referencia **de forma definitiva en el servidor** (`AnularReferenciaPendiente`). En una sola transacción toma el `UPDLOCK` del socio (igual que `RegistrarPago`), busca el pago con `UPDLOCK, HOLDLOCK` (lectura bloqueante también bajo RCSI, que espera a un cobro en curso con esa referencia e impide que se inserte después) y, solo si no existe, inserta la fila en `dbo.ReferenciasCobroAnuladas` (referencia, socio, motivo, operador y hora UTC) junto con la auditoría `COBRO_ANULAR_REFERENCIA`. Si el cobro ya existía, **no se anula** y se muestra su comprobante. Solo tras una anulación confirmada se libera la pendiente y se permite una referencia nueva; cualquier cobro posterior con la referencia anulada (`RegistrarPago`, `RegistrarPagoIdempotente`, `RegistrarPagoHistorial`) se rechaza con `ReferenciaCobroAnuladaException`, comprobado con la misma lectura bloqueante.

---

## 2. Esquema y Migración 005

- **Instalación nueva:** [database/SistemaGimnasio.sql](../database/SistemaGimnasio.sql) incluye todas las columnas, restricciones `CHECK`, clave foránea `FK_Pago_Operador` e índice único `UX_Pagos_FolioComprobante`.
- **Actualización de base existente (tras 001–004):** ejecutar la migración atómica e idempotente [database/migrations/005_comprobantes.sql](../database/migrations/005_comprobantes.sql):

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/005_comprobantes.sql"
```

Columnas añadidas a `dbo.Pagos`:

| Columna | Tipo | Propósito |
| :--- | :--- | :--- |
| `MedioPago` | `NVARCHAR(40) NULL` | Medio de pago elegido (`NULL` permitido solo para filas anteriores a 005; obligatorio en cobros nuevos). |
| `OperadorId` | `BIGINT NULL` | FK `FK_Pago_Operador` (`ON DELETE NO ACTION`) al operador que registró el cobro. |
| `OperadorUsuario` | `NVARCHAR(50) NULL` | Usuario del operador al momento del cobro. |
| `OperadorNombreHistorico` | `NVARCHAR(120) NULL` | Nombre completo histórico del operador para el comprobante. |
| `VigenciaInicioHistorico` | `DATETIME NULL` | Inicio de vigencia otorgado en ese cobro. |
| `VigenciaFinHistorico` | `DATETIME NULL` | Fin de vigencia otorgado en ese cobro. |
| `FolioComprobante` | `AS (...) PERSISTED` | Folio legible único (`COMP-000001`) solo para pagos con `MedioPago` (`NULL` en legados), con índice filtrado `UX_Pagos_FolioComprobante`. |

La migración crea además `dbo.ReferenciasCobroAnuladas` (append-only, `UX_ReferenciasCobroAnuladas_Referencia` única y `FK_ReferenciaAnulada_Operador`) para la anulación definitiva de referencias pendientes.

- **Titularidad de referencias pendientes (migración 007):** ejecutar [database/migrations/007_anulacion_titularidad.sql](../database/migrations/007_anulacion_titularidad.sql) tras la migración 005. Crea `dbo.ReferenciasCobroEmitidas` (append-only, `UX_ReferenciasCobroEmitidas_Referencia` única y `IdMiembro > 0`) para vincular cada referencia al socio titular antes del intento de cobro e impedir anulaciones cruzadas por otro socio. La titularidad se exige también en el servidor: `FK_ReferenciaAnulada_Emision` (`ReferenciaOperacion`, `IdMiembro`) → `UX_ReferenciasCobroEmitidas_ReferenciaMiembro` y `CK_ReferenciasCobroAnuladas_IdMiembroAlta` hacen que un `INSERT` directo de `rl_GymAppRuntime` que atribuya a un socio la referencia emitida a otro (o una referencia no emitida, o sin socio) falle con el error 547. Las anulaciones creadas por la 005 antes de la 007 reciben su emisión con el mismo socio y operador (la referencia ya está anulada, así que no habilita nada nuevo); las históricas que no pueden vincularse (sin socio o en conflicto con la emisión de otro socio) quedan exentas creando la restricción `WITH NOCHECK`, que sigue validando todo `INSERT` nuevo. Sin la 007 aplicada (actualización parcial), anular un cobro pendiente falla con `EsquemaIncompletoException` y no escribe nada.

---

## 3. Permisos SQL y de Operadores

- **Rol SQL `rl_GymAppRuntime`** ([scripts/Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql)): mantiene `GRANT SELECT, INSERT ON dbo.Pagos` y `DENY UPDATE, DELETE ON dbo.Pagos`. Los comprobantes no pueden editarse ni borrarse desde la aplicación. `dbo.ReferenciasCobroAnuladas` y `dbo.ReferenciasCobroEmitidas` son igualmente append-only (`GRANT SELECT, INSERT`, `DENY UPDATE, DELETE`).
- **Permisos Core:**
  - `PrepararResumenCobro`, `RegistrarReferenciaPendiente`, `RegistrarPago`, `RegistrarPagoIdempotente`, `ObtenerPagoPorReferencia`, `ObtenerComprobantesPorMiembro`, `ObtenerComprobantePorPagoId`, `ObtenerComprobantePorReferencia`, `ObtenerComprobantePorFolio` y `AnularReferenciaPendiente` exigen `PermisoOperacion.CobrarPlan` (`recepcion` y `admin`).
  - `ObtenerPagosPorMiembro` (historial financiero general) permanece reservado a `admin` (`PermisoOperacion.VerReportesIngresos`).

---

## 4. Verificación Automatizada y Validación en Recepción

Suite automatizada (estáticas, en memoria y SQL Server en vivo con migraciones 001–005 y rol restringido):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-comprobantes.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
```

**Validación pendiente en el puesto de recepción:**
- Confirmar la lista final de medios de pago (`MediosPagoPermitidos`) con recepción.
- Probar la impresión física del `FlowDocument` mediante `PrintDialog` en la impresora del puesto de recepción.
- Verificar en vivo el flujo completo (resumen, cambio de plan en otro puesto, resultado incierto con desconexión y reimpresión desde el historial del socio).
