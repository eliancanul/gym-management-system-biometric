# Decisión de acceso y registro de asistencia

Este documento describe cómo la vista de acceso decide si admite a una persona y cómo queda la asistencia (issue #9). El código está en [Asistencia.cs](../Gym_System.Core/Gym_System.Core/Asistencia.cs), la tabla en [004_asistencia.sql](../database/migrations/004_asistencia.sql) y las pruebas en [test-asistencia.ps1](../scripts/test-asistencia.ps1).

## 1. Tres pasos separados

1. **Identificación.** El lector y `BiometricCache` solo responden «quién es» (`IdMiembro`). Sin lector, recepción escribe el ID en «Entrada manual».
2. **Decisión.** `DecisionAcceso.Evaluar` es una función pura: recibe los datos del socio y la fecha del servidor y devuelve estado, motivo y siguiente paso. No consulta SQL ni guarda estado, así que se prueba en memoria.
3. **Registro.** Si la decisión es `Admitir`, `Asistencia_conexion` inserta una fila en `dbo.Asistencias`. Los pases de día con precio siguen en `dbo.Visitas`; las dos tablas no se mezclan.

`ServicioAsistencia` une los tres pasos y exige el permiso del operador en Core.

## 2. Regla de acceso

La vigencia se compara por **día calendario del gimnasio** (ver §8): la zona `ZonaHorariaGimnasio` si está configurada o, si no, la hora local del servidor SQL. Un plan con fecha de fin igual a hoy admite durante todo el día. El campo `estado` de `dbo.Miembros` no se usa porque un proceso masivo lo recalcula y puede estar desfasado. Las fechas son la fuente de verdad.

| Estado | Cuándo | Motivo que ve recepción | Siguiente paso |
| :--- | :--- | :--- | :--- |
| `Admitir` | `fechaInicio` ≤ hoy ≤ `fechaFin` | Plan vigente hasta dd/MM/aaaa | Permitir el paso |
| `Vencido` | `fechaFin` < hoy | El plan venció el dd/MM/aaaa | No admitir. Cobrar la renovación en Pagos y volver a pasar la huella; si procede, registrar una excepción con motivo |
| `SinPlan` | Sin plan asignado (`idMembresia` NULL, aunque quede una `fechaFin`) o sin `fechaFin` | No tiene plan asignado / sin vigencia registrada | No admitir. Ofrecer un plan o cobrar un pase de día |
| `PendienteInicio` | `fechaInicio` > hoy | El plan inicia el dd/MM/aaaa | No admitir hasta esa fecha; si procede, pase de día |
| `NoEncontrado` | El socio ya no existe (baja o eliminación) | Dado de baja o eliminado | No admitir. Verificar identidad; alta o pase de día |
| `NoIdentificado` | La huella no coincide con ningún socio o falló el lector | Huella no reconocida | No admitir. Repetir la lectura o usar la entrada manual tras verificar la identidad |
| `DatosNoDisponibles` | SQL no responde, tiempo de espera, permisos o cualquier fallo de lectura | No se pudo consultar la base de datos | No admitir automáticamente. Contingencia en papel ([OPERATIONS.md §6](OPERATIONS.md)) |

Solo `Admitir` permite el paso. Las excepciones a la regla siguen el flujo existente de **excepción de acceso** con motivo obligatorio.

## 3. Datos vigentes en cada acceso (sin caché)

Cada lectura, con huella o manual, abre una conexión y en **una sola transacción**:

1. Lee el socio con `UPDLOCK, HOLDLOCK, ROWLOCK` junto con `SYSDATETIME()` y `SYSUTCDATETIME()` del servidor.
2. Evalúa `DecisionAcceso`.
3. Si admite, busca una entrada del mismo socio dentro de la ventana con `UPDLOCK, HOLDLOCK` y solo inserta si no la hay.
4. En el flujo manual, inserta la auditoría `ASISTENCIA_MANUAL` en la misma transacción.

No hay caché de socios ni de decisiones. Una renovación cobrada en otro puesto o una baja hecha desde administración se reflejan en la siguiente lectura. Las pruebas lo comprueban con dos conexiones: un puesto cobra o da de baja y el otro vuelve a leer al mismo socio.

Topología supuesta: uno o varios puestos de recepción contra la misma instancia SQL Server, con el mismo calendario (§8). No se requiere coordinación entre procesos porque la garantía está en el servidor.

## 4. Asistencia y ventana anti-duplicado

`dbo.Asistencias` guarda por entrada:

- `FechaHora`, la hora local del gimnasio;
- `FechaUtc`;
- `FechaRegistroUtc`, cuándo se grabó la fila;
- `IdMiembro`, con FK `ON DELETE SET NULL`;
- `NombreSocioHistorico`;
- `Origen`: `HUELLA`, `MANUAL` o `CONTINGENCIA`;
- en `MANUAL` y `CONTINGENCIA`, `OperadorId`, `OperadorUsuario` y `Motivo`, obligatorios por `CK_Asistencias_ManualConOperador`.

- **Ventana por defecto: 5 minutos.** Se configura con `AsistenciaVentanaMinutos` en `appSettings` del `App.config` de `Sistema_Gimnasio` (entero de 1 a 120; un valor ausente o inválido usa 5):

  ```xml
  <appSettings>
    <add key="AsistenciaVentanaMinutos" value="5" />
  </appSettings>
  ```

- Las lecturas repetidas del mismo socio dentro de la ventana devuelven `Admitir` con «entrada ya registrada a las HH:mm:ss; no se duplica» y no crean filas.
- La garantía está en el servidor. El bloqueo `UPDLOCK/HOLDLOCK` sobre la fila del socio serializa dos lecturas simultáneas, aunque vengan de puestos distintos. Las pruebas lanzan 8 lecturas concurrentes desde conexiones distintas y exigen exactamente una fila.
- Un interbloqueo (error 1205) se reintenta hasta 3 veces. Cualquier otro fallo produce `DatosNoDisponibles`.
- La baja de un socio conserva su historial: `IdMiembro` pasa a `NULL` y queda `NombreSocioHistorico`.

## 5. Flujo manual sin lector

- Requiere sesión de operador con el permiso `RegistrarAsistenciaManual` (recepción y administración) y un motivo de al menos 5 caracteres.
- Usa la misma decisión que la huella. Si no admite, no registra asistencia.
- Cada intento queda auditado en la misma transacción: `EXITOSO` con `Resultado=REGISTRADA` o `DUPLICADA_EN_VENTANA`, o `DENEGADO` con `Resultado=NO_ADMITIDO`. Si la auditoría falla, la entrada se revierte y la vista muestra `DatosNoDisponibles`.
- Los permisos son: recepción y administración para la entrada manual; solo administración para la carga de contingencia (§6).
- Las entradas por huella admitidas no generan auditoría: la fila de asistencia, con el operador de la sesión, es el registro.
- **Rechazos por huella de un socio identificado.** Si la huella identifica al socio y la decisión es `Vencido`, `SinPlan` o `PendienteInicio`, se guarda una fila en `dbo.AuditoriaOperaciones` (categoría `ACCESO`, operación `ACCESO_RECHAZO_HUELLA`, resultado `DENEGADO`, `entidadId` = socio, `motivo` = el estado, `detalle` con `SocioId=` y `Decision=`). Es un solo `INSERT ... WHERE NOT EXISTS` con `UPDLOCK, HOLDLOCK`: el mismo socio con el mismo motivo dentro de 60 s (`VentanaRechazoHuellaSegundos`) deja un solo registro, también con dos puestos a la vez; otro motivo del mismo socio es otro registro. La comprobación usa el índice filtrado `IX_AuditoriaOperaciones_RechazoHuella` (migración `009_auditoria_rechazo_huella.sql`, también en `SistemaGimnasio.sql`), así el bloqueo queda en el rango de ese socio y no frena el resto de la auditoría. Se escribe después de confirmar la decisión y **en segundo plano**: `RegistrarPorHuella` devuelve el resultado al panel sin esperar la escritura, así que un SQL lento no retrasa la decisión visible. La escritura usa su propia conexión (con la misma identidad, `ConnectTimeout` acotado a 3 s) y `CommandTimeout` de 3 s; si falla o agota el tiempo, se descarta sin afectar la decisión ni la interfaz. Como no se espera, el rechazo puede quedar guardado unos instantes después de mostrarse el resultado (y, si la aplicación se cierra en ese momento o SQL no responde, puede no guardarse). No se guardan las huellas sin identificar, los fallos del lector ni los socios inexistentes. El rol de la aplicación ya tiene `SELECT, INSERT` en esa tabla: la migración solo crea el índice.

## 6. Carga posterior de la hoja de contingencia

`ServicioAsistencia.RegistrarCargaContingencia(idMiembro, horaReal, inicioCaida, finCaida, motivo, desambiguacion, desambiguacionInicio, desambiguacionFin)` solo lo puede usar administración (`CargarAsistenciaContingencia`) y exige `ZonaHorariaGimnasio` en el puesto y la misma zona fijada en el servidor (migración 006).

- **Hora real, sin ambigüedad.** La hora de papel se convierte a UTC con la regla de la zona en esa fecha. Una hora inexistente, cuando el reloj se adelanta, se rechaza. Una hora repetida, cuando el reloj se atrasa, exige `DesambiguacionHora.PrimeraOcurrencia` o `SegundaOcurrencia`. Los extremos de la caída se convierten con la ocurrencia indicada (`desambiguacionInicio` y `desambiguacionFin`; la vista de acceso permite elegir también la ocurrencia del fin de la caída mediante `cmbContDesambiguacionFin`, p. ej. si la caída terminó en la primera 01:20 y se carga en la segunda 01:15).
- **Validación en UTC.** Todas las comparaciones se hacen después de convertir: la hora debe estar dentro de la caída y la caída debe durar 7 días como máximo. Una caída de la primera 01:50 a la segunda 01:10 del atraso del reloj es válida (08:50Z a 09:10Z en el Pacífico), aunque 01:10 parezca anterior en hora local. Con el instante exacto del servidor, sin tolerancia: ni la hora ni el fin pueden ser futuros, y la caída no puede tener más de 30 días.
- **Vigencia en la fecha de la hoja.** Primero se aplica el plan actual. Si no la cubre, se reconstruyen los periodos desde `dbo.Pagos` con la misma regla del cobro (`VigenciaHistorica`), **en el orden real de aplicación** (`dbo.Pagos.id`). Los asientos de `RegistrarPagoHistorial` (`AplicaVigencia = 0`, o pagos post-005 con `MedioPago` sin `VigenciaInicioHistorico`/`VigenciaFinHistorico`) nunca extendieron vigencia y quedan excluidos; las filas legadas anteriores a 005/006 de origen indeterminado (`AplicaVigencia IS NULL`) o los pagos fuera de orden dejan la entrada «a revisar» (`RequiereRevision = 1`). Si nada la confirma, la entrada se registra con `RequiereRevision = 1` y queda «a revisar» en la auditoría. Un socio inexistente no se registra; solo se audita el intento.
- **Ventana anti-duplicado.** Se aplica alrededor de la hora declarada, así que las entradas reales de las 09:00 y las 10:00 del mismo socio se conservan las dos.
- **Solo en servidor.** La inserción y su auditoría las hace `dbo.usp_Asistencia_RegistrarContingencia` (`WITH EXECUTE AS OWNER`, versión de la migración 006). `TR_Asistencias_ContingenciaSoloPorProcedimiento` rechaza (error 50099) cualquier `INSERT` directo de una fila `CONTINGENCIA` hecho por el rol de la aplicación. El procedimiento:
  - abre **su propia transacción** con `SET XACT_ABORT ON`, o un punto de guardado si el llamador ya tiene una. La entrada y su auditoría se confirman juntas: si la auditoría falla, tampoco queda la entrada, aunque se llame directamente en autocommit con el login de la aplicación;
  - **no recibe el operador**: lo obtiene del token de la sesión que el servidor emitió al iniciar sesión (`dbo.SesionesOperador`, ver §7.1). Debe ser un administrador activo con la sesión abierta y vigente (expiración deslizante de 10 minutos alineada con el bloqueo de la app, tope absoluto de 12 h). Una sesión de recepción no puede atribuir la carga a un administrador (error 50097);
  - **no recibe la hora local**: recibe instantes UTC y deriva `FechaHora` y los extremos de la caída con `AT TIME ZONE` y la zona de `dbo.ConfiguracionGimnasio`. Una UTC pasada no puede quedar con una hora local futura. Si la zona del puesto no coincide con la del servidor, rechaza la carga (error 50089);
  - captura `FechaRegistroUtc` y la fecha de auditoría tras adquirir los bloqueos, para que una espera por bloqueo no las separe.
- **Interfaz.** El resultado se presenta aparte, en tono neutro (`PresentacionCargaHistorica`): «Entrada histórica registrada», «a revisar», «ya registrada» o «no registrada». Nunca aparece como «ADMITIR».

El procedimiento operativo y la conciliación están en [OPERATIONS.md §6.4](OPERATIONS.md).

## 7. Permisos SQL

`rl_GymAppRuntime` tiene `SELECT, INSERT` en `dbo.Asistencias`, `DENY UPDATE, DELETE` y `EXECUTE` sobre `dbo.usp_Asistencia_RegistrarContingencia`. La asistencia es de solo inserción para la aplicación, y las filas `CONTINGENCIA` solo entran por el procedimiento. Los concede [Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql) y también la migración 004 si el rol ya existe.

Orden de despliegue en una base existente:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/004_asistencia.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/006_asistencia_endurecida.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/008_sesiones_autorizacion_transaccional.sql"
# Índice de rechazos por huella (#59).
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/009_auditoria_rechazo_huella.sql"
# Una vez, como DBA: la misma zona que ZonaHorariaGimnasio en App.config.
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -Q "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'Central Standard Time (Mexico)';"
# Si el rol se configuró antes, 004 y 006 ya conceden los permisos; re-ejecutar el script de privilegios es idempotente:
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -v AppSqlUser="GymAppRuntimeUser" -i "scripts/Configure-SqlLeastPrivilege.sql"
```

Reejecutar la 004 después de la 006, o la 006 después de la 008, no devuelve los procedimientos a la versión anterior. La 008 no depende de la 007 (reservada para #45); el instalador aplica todas las migraciones por orden de nombre.

### 7.1. Sesiones de operador y endurecimiento de `dbo.Operadores` (migración 006)

- **`dbo.Operadores` cerrada al login compartido:** `rl_GymAppRuntime` tiene `DENY SELECT` sobre **toda** la tabla (credenciales, usuarios, roles y estados) y `DENY INSERT, UPDATE, DELETE` directos. Las cuentas solo se leen por procedimiento y con el token de la sesión, mediante `usp_Operador_ObtenerPorId` (la propia cuenta, para revalidar rol y estado, o cualquier cuenta con sesión admin) y `usp_Operador_Listar` (solo admin). `usp_Operador_HayRegistrados` solo dice si existe alguna cuenta (primer arranque). Los comprobantes usan la instantánea histórica del pago, sin unir con `dbo.Operadores`.
- **Sin enumeración de cuentas:** `usp_Operador_ObtenerParametrosClave` devuelve para usuarios inexistentes o inactivos una sal falsa determinista (HMAC-SHA256 con el secreto de `dbo.SecretosServidor`), con el mismo formato que una cuenta real, `@Encontrado = 1` siempre y, desde la 008, las iteraciones que usa la mayoría de las cuentas activas (empate: el valor mayor; mínimo 600 000). Una cuenta con iteraciones distintas de las de la mayoría sigue siendo distinguible: conviene que todas compartan el mismo valor.
- **Limitación de intentos en el servidor:** `usp_SesionOperador_Abrir` guarda cada fallo en `dbo.IntentosLoginFallidos` por HMAC del usuario (nunca el texto tecleado) y, con 10 fallos en 15 minutos, rechaza nuevos intentos de ese usuario con 50079 aunque la clave sea correcta (riesgo aceptado: un atacante en la red puede pausar 15 min una cuenta concreta). Los fallos se auditan como `SESION_LOGIN` `DENEGADO` en el servidor y, desde la 008, la fila es **idéntica** exista o no la cuenta (`operadorId` NULL, usuario `desconocido`, rol `sistema`, sin `entidadId`), porque el login de runtime puede leer `dbo.AuditoriaOperaciones`. La cuenta real y el motivo (`CUENTA_INEXISTENTE`, `CUENTA_INACTIVA`, `CLAVE_INCORRECTA`) quedan en la misma transacción en `dbo.AuditoriaLoginRechazado`, sin acceso para `rl_GymAppRuntime` (consulta del DBA en la cabecera de la 008). Las filas anteriores a la 008 no se modifican (auditoría append-only).
- **Autenticación sin exponer el hash:** al iniciar sesión, la app solicita solo la sal y parámetros PBKDF2 con `dbo.usp_Operador_ObtenerParametrosClave` (nunca devuelve `claveHash`), deriva PBKDF2-HMAC-SHA256 en memoria y envía el derivado a `dbo.usp_SesionOperador_Abrir`. El servidor lo compara contra `dbo.Operadores.claveHash` y emite el token **en la misma transacción, con la fila del operador bloqueada (`UPDLOCK, HOLDLOCK`)**: un restablecimiento o cambio de clave confirmado en medio no deja una sesión válida con la clave anterior. Actualiza `ultimoAccesoUtc`, audita `SESION_LOGIN` en esa transacción y devuelve un token aleatorio de 32 bytes (en `dbo.SesionesOperador` se guarda solo su SHA-256).
- **Gestión de operadores por procedimiento (`WITH EXECUTE AS OWNER`):** alta (`usp_Operador_Crear`), edición de perfil/rol/estado (`usp_Operador_ActualizarPerfil`, con protección concurrente del último admin), restablecimiento (`usp_Operador_RestablecerClave`) y cambio propio (`usp_Operador_CambiarClavePropia`) validan el token de sesión en servidor y auditan en la misma transacción. Desde la 008, la sesión se valida **dentro** de la transacción que escribe (`usp_SesionOperador_ValidarEnTransaccion`, solo interno): bloquea la fila del operador y la de la sesión (`UPDLOCK, HOLDLOCK`) en el mismo orden que el restablecimiento, así que un restablecimiento, una desactivación o un cierre hechos en otro puesto antes del `COMMIT` rechazan la operación, y los posteriores esperan a que termine. Aplica también a `usp_Asistencia_RegistrarContingencia`, y el cambio propio compara la contraseña actual con la fila bloqueada. **Toda operación privilegiada rechaza (50078) las sesiones con cambio de clave pendiente**; solo se permiten el cambio propio de clave, renovar, cerrar sesión y leer la propia cuenta. El alta del **primer administrador** la ejecuta solo el DBA mediante `scripts/Initialize-FirstAdmin.ps1` (ver `Docs/OPERADORES_SEGURIDAD.md §3`).
- **Expiración deslizante y revocación síncrona:** cada sesión nace con una ventana deslizante de **12 minutos** en el servidor (bloqueo local de 10 min + intervalo de renovación de 2 min, para que el servidor nunca caduque antes que el bloqueo local) y un tope absoluto de 12 h; la actividad en la app la renueva mediante `usp_SesionOperador_Renovar`. Si la renovación devuelve `false` (sesión cerrada, caducada o cuenta desactivada) o se alcanza el tope de 12 h, la app bloquea de inmediato con el mismo flujo que la inactividad (`SesionOperador.MotivoFinSesion`); un fallo transitorio de red no bloquea. Si el rechazo lo descubre `Autorizacion.Exigir` al renovar antes de una operación (por ejemplo, una lectura de huella justo después de un restablecimiento en otro puesto), la operación **no** se ejecuta: Exigir cierra la sesión y lanza `AutorizacionException` (#47). Al cerrar sesión, bloquearse por inactividad o salir de la app (`App.OnExit`), `SesionOperador.Cerrar()` revoca el token de forma **síncrona** con timeout corto (3 s). Si SQL no responde, registra únicamente el SHA-256 del token en `%LOCALAPPDATA%\SistemaGimnasio\sesiones_pendientes_revocar.txt` (nunca el token en claro) y lo reintenta en el siguiente arranque o inicio de sesión mediante `usp_SesionOperador_CerrarPorHash`.
- `rl_GymAppRuntime` tiene `DENY` de lectura y escritura en `dbo.SesionesOperador` y solo `EXECUTE` de los procedimientos de sesión y operadores. `dbo.ConfiguracionGimnasio` es de solo lectura para la aplicación; la zona la fija el DBA con `dbo.usp_Configuracion_FijarZonaHoraria`.
- En despliegues por red, `ValidadorConexionSql` exige `Encrypt=True;TrustServerCertificate=False` (`Docs/DEPLOYMENT.md §5`).

### 7.2. `FechaRegistroUtc` de filas antiguas

Una versión previa de la 004 podía asignar una misma marca de tiempo de migración a `FechaRegistroUtc` de las filas existentes mediante `ALTER TABLE ... ADD FechaRegistroUtc DEFAULT (SYSUTCDATETIME())`. La 006 la repara de forma exacta (sin umbral de 60 s), **pero solo con la marca que fija el DBA; nunca la adivina**:

- **Sin marca** (`dbo.ConfiguracionGimnasio`, clave `Migracion004_MarcaFechaRegistroUtc`): la 006 no repara nada, imprime un aviso y no graba ningún estado, de modo que una reejecución posterior con la marca sí repara.
- **Cómo fijarla (DBA):** localizar el valor que comparten las filas estampadas (p. ej. `SELECT FechaRegistroUtc, COUNT(*) FROM dbo.Asistencias GROUP BY FechaRegistroUtc ORDER BY COUNT(*) DESC;` contrastado con la fecha en que se aplicó la 004 anterior), confirmarlo y ejecutar `INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'Migracion004_MarcaFechaRegistroUtc', N'2026-11-01T10:00:00.123');` antes de (re)aplicar la 006, o llamar directamente a `dbo.usp_Asistencia_RepararFechaRegistroUtc`.
- **Con marca** actualiza únicamente las filas cuya `FechaRegistroUtc` coincide exactamente con ella:
  - `HUELLA` y `MANUAL` con `FechaUtc < marca` recuperan `FechaUtc` (incluyendo marcas a menos de 60 s).
  - `CONTINGENCIA` con auditoría `ASISTENCIA_CONTINGENCIA` `Resultado=REGISTRADA` anterior a la marca recuperan la hora de esa auditoría.
  - Una fila `CONTINGENCIA` sin esa auditoría **no es recuperable**: conserva el valor y debe revisarse a mano contra la hoja conciliada.
- Las filas correctas (por ejemplo, una carga de contingencia que esperó más de 60 s por un bloqueo, o una entrada legítima registrada en el mismo instante de la marca, cuya `FechaUtc` no es anterior a ella) **nunca** se sobrescriben. Reejecutar la 006 es idempotente: las filas reparadas dejan de coincidir con la marca. La 006 elimina el estado `Migracion006_ReparacionFechaRegistroUtc` (incluido `SIN_MARCA_004`) de versiones previas para que no bloquee una reparación posterior.
- El DBA también puede ejecutar manualmente `EXEC dbo.usp_Asistencia_RepararFechaRegistroUtc @MarcaMigracion004Utc = '<marca-utc-exacta>';`.

**Refrescos automáticos de la pantalla de recepción y actividad del operador.** Los refrescos (actividad reciente, resúmenes de vigencia, vencimientos) usan `Autorizacion.ValidarSinRenovar`, que no toca ese reloj, pero sí llama a `SesionOperador.VerificarVigenciaServidor`: con el mismo intervalo de renovación (2 min) y el mismo motivo de fin (`MotivoFinServidor`) que `RegistrarActividad`, comprueba que el servidor sigue reconociendo la sesión. Esa comprobación usa el mismo procedimiento de renovación (`usp_SesionOperador_Renovar`), así que también desliza la caducidad **en el servidor**; el bloqueo local de 10 minutos no cambia y, al cumplirse, la app cierra y revoca el token. Si otro puesto restablece la clave o cierra la sesión, la recepción deja de admitir como máximo al terminar ese intervalo y la app muestra el inicio de sesión con el motivo real (`SesionOperador.UltimoMotivoCierre`).

**Política de huella (decisión explícita).** `ServicioAsistencia.RegistrarPorHuella` valida con `Autorizacion.ValidarSinRenovar`: las entradas por huella **no** cuentan como actividad del operador. A los 10 minutos sin teclado ni ratón la recepción se bloquea aunque haya entradas continuas; sí se sigue comprobando la vigencia en el servidor. Las demás operaciones (`RegistrarManual`, cobros, etc.) siguen renovando con `Autorizacion.Exigir`.

## 8. Calendario común

La zona horaria del gimnasio define el «día» de la regla y la `FechaHora` registrada.

- **`ZonaHorariaGimnasio`** (`appSettings`, identificador de zona de Windows): si está configurada, la hora del gimnasio se obtiene convirtiendo `SYSUTCDATETIME()` del servidor a esa zona. Así el reloj sigue siendo el del servidor y el calendario es el del gimnasio, aunque SQL esté en otra zona.
- **Vacío (por defecto):** se usa `SYSDATETIME()`, la hora local del servidor SQL.
- **Identificador inválido:** es un error de configuración y la vista muestra `DatosNoDisponibles`.
- **Recomendación:** misma zona de Windows y NTP en el servidor SQL y en todos los puestos, y el mismo valor de `ZonaHorariaGimnasio` en cada puesto ([OPERATIONS.md §6.6](OPERATIONS.md)).

## 9. Interfaz de recepción

`SistemaAcceso` muestra un recuadro de color: verde para admitir, rojo para no admitir y ámbar para datos no disponibles. Contiene el estado, el motivo, el siguiente paso y si la entrada se registró o ya existía.

- La consulta corre fuera del hilo de interfaz.
- Cada lectura incrementa atómicamente (`Interlocked`) el número de solicitud (`CoordinadorSolicitudesAcceso`) **en el hilo de captura antes de encolar nada en el `Dispatcher`** y solo la última se muestra. Esto incluye la huella verificada, la huella sin coincidencia, el error del lector y la **captura descartada** (`FingerprintManager.CapturaDescartada`), que muestran «NO ADMITIR: no identificado». Así, incluso un resultado de una persona anterior ya encolado en la cola de interfaz antes de la invalidación se descarta al ejecutarse y no se pinta sobre quien está ahora en recepción.
- Si la caché biométrica no puede cargarse porque SQL no responde, o si SQL cae antes de abrir la vista, el recuadro muestra `DatosNoDisponibles` con la contingencia, no un error genérico.
- Si la sesión del operador expiró, la vista lo indica y no registra nada.
