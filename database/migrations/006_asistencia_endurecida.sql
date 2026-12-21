/*
================================================================================
 Gym System - Migración 006: Asistencia endurecida y operadores por procedimiento
 Archivo: database/migrations/006_asistencia_endurecida.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001, 002, 003, 004 y 005):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/006_asistencia_endurecida.sql
 Después, UNA VEZ y como DBA (no lo puede hacer el login de la aplicación):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -Q "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'Central Standard Time (Mexico)';"
   (el mismo identificador de Windows que ZonaHorariaGimnasio en App.config).

 BOOTSTRAP DEL PRIMER ADMINISTRADOR (SOLO DBA):
   El rol de la aplicación (rl_GymAppRuntime) tiene DENY SELECT sobre las columnas de credenciales
   y DENY INSERT/UPDATE/DELETE directos sobre dbo.Operadores. La creación del primer administrador
   la ejecuta exclusivamente el DBA (con permisos dbo/sysadmin) mediante scripts/Initialize-FirstAdmin.ps1.
   A partir de entonces, el alta, edición de rol/estado, restablecimiento y cambio propio de contraseña
   pasan únicamente por procedimientos almacenados (WITH EXECUTE AS OWNER) con token de sesión válido.

 PROPÓSITO:
 - dbo.SesionesOperador: sesiones de operador emitidas por el servidor con expiración deslizante de
   12 minutos (bloqueo local de 10 min + intervalo de renovación de 2 min) y límite absoluto de 12 horas.
   Si la renovación falla (sesión cerrada, caducada o tope alcanzado) la app se bloquea de inmediato.
   El rol de la app no puede leer ni escribir la tabla: solo abrir, renovar y cerrar por procedimiento.
 - dbo.Operadores endurecida: DENY SELECT sobre toda la tabla y DENY INSERT/UPDATE/DELETE directos para
   rl_GymAppRuntime (sin token admin no se leen usuarios, roles ni estados). Procedimientos WITH EXECUTE AS OWNER:
     * dbo.usp_Operador_ObtenerParametrosClave (sal/iteraciones/algoritmo; nunca claveHash; para cuentas
       inexistentes o inactivas devuelve una sal falsa determinista HMAC-SHA256 con dbo.SecretosServidor)
     * dbo.usp_SesionOperador_Abrir (compara el derivado PBKDF2 e inserta el token en la misma transacción con la
       fila del operador bloqueada; limita a 10 fallos por usuario en 15 min (50079); audita éxitos y fallos)
     * dbo.usp_SesionOperador_Renovar (renueva ventana deslizante de 12 min)
     * dbo.usp_Operador_ObtenerPorId / dbo.usp_Operador_Listar (propia cuenta o admin con token) y
       dbo.usp_Operador_HayRegistrados (solo si existe alguna cuenta)
     * Toda operación privilegiada rechaza (50078) sesiones con cambio de clave pendiente; solo se permiten
       el cambio propio de clave, renovar, cerrar sesión y leer la propia cuenta.
     * dbo.usp_SesionOperador_Cerrar / dbo.usp_SesionOperador_CerrarPorHash (revocación inmediata y reintento por SHA-256)
     * dbo.usp_Operador_Crear / dbo.usp_Operador_ActualizarPerfil / dbo.usp_Operador_RestablecerClave
       (exigen token de sesión admin vigente, protegen último admin con UPDLOCK/HOLDLOCK y auditan atómicamente)
     * dbo.usp_Operador_CambiarClavePropia (exige token propio y prueba de contraseña actual; audita atómicamente)
 - dbo.Pagos.AplicaVigencia: distingue cobros que aplicaron vigencia (1) de asientos solo históricos
   de RegistrarPagoHistorial (0), para que la vigencia histórica de contingencia no cuente asientos que
   nunca extendieron vigencia.
 - dbo.ConfiguracionGimnasio: zona horaria del gimnasio fijada por el DBA (solo lectura para la app).
 - dbo.usp_Asistencia_RegistrarContingencia: transacción propia con SET XACT_ABORT ON (o SAVE TRANSACTION),
   identidad por token de sesión admin (con expiración deslizante), hora local derivada en servidor y
   marca FechaRegistroUtc alineada con la auditoría tras adquirir bloqueos.
 - Reparación de FechaRegistroUtc solo con la marca de la 004 anterior que fija el DBA
   (ConfiguracionGimnasio.Migracion004_MarcaFechaRegistroUtc); sin marca no se repara ni se adivina, se avisa y
   una reejecución posterior con la marca sí repara. Procedimiento DBA dbo.usp_Asistencia_RepararFechaRegistroUtc.
 - Idempotente y atómica (XACT_ABORT + transacción).
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Asistencias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
    OR COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene las tablas requeridas (dbo.Asistencias con FechaRegistroUtc, dbo.Operadores, dbo.AuditoriaOperaciones, dbo.Pagos). Aplica antes las migraciones 001 a 005.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @AsistenciasAntes BIGINT;
SELECT @AsistenciasAntes = COUNT_BIG(*) FROM dbo.Asistencias;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Sesiones de operador emitidas por el servidor (expiración deslizante de 12 min + tope absoluto de 12 h)
    IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.SesionesOperador
            (
                id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
                OperadorId BIGINT NOT NULL,
                TokenHash VARBINARY(32) NOT NULL,
                EmitidaUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_SesionesOperador_EmitidaUtc DEFAULT (SYSUTCDATETIME()),
                UltimaActividadUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_SesionesOperador_UltimaActividadUtc DEFAULT (SYSUTCDATETIME()),
                ExpiraUtc DATETIME2(3) NOT NULL,
                ExpiracionAbsolutaUtc DATETIME2(3) NOT NULL,
                CerradaUtc DATETIME2(3) NULL,
                CONSTRAINT UQ_SesionesOperador_TokenHash UNIQUE (TokenHash),
                CONSTRAINT CK_SesionesOperador_Expira CHECK (ExpiraUtc > EmitidaUtc),
                CONSTRAINT CK_SesionesOperador_Absoluta CHECK (ExpiracionAbsolutaUtc >= ExpiraUtc),
                CONSTRAINT FK_SesionesOperador_Operador
                    FOREIGN KEY (OperadorId) REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END
    ELSE
    BEGIN
        IF COL_LENGTH(N'dbo.SesionesOperador', N'UltimaActividadUtc') IS NULL
        BEGIN
            EXEC sp_executesql N'ALTER TABLE dbo.SesionesOperador ADD UltimaActividadUtc DATETIME2(3) NULL;';
            EXEC sp_executesql N'UPDATE dbo.SesionesOperador SET UltimaActividadUtc = EmitidaUtc WHERE UltimaActividadUtc IS NULL;';
            EXEC sp_executesql N'ALTER TABLE dbo.SesionesOperador ALTER COLUMN UltimaActividadUtc DATETIME2(3) NOT NULL;';
            EXEC sp_executesql N'ALTER TABLE dbo.SesionesOperador ADD CONSTRAINT DF_SesionesOperador_UltimaActividadUtc DEFAULT (SYSUTCDATETIME()) FOR UltimaActividadUtc;';
        END;

        IF COL_LENGTH(N'dbo.SesionesOperador', N'ExpiracionAbsolutaUtc') IS NULL
        BEGIN
            EXEC sp_executesql N'ALTER TABLE dbo.SesionesOperador ADD ExpiracionAbsolutaUtc DATETIME2(3) NULL;';
            EXEC sp_executesql N'UPDATE dbo.SesionesOperador SET ExpiracionAbsolutaUtc = CASE WHEN DATEADD(HOUR, 12, EmitidaUtc) >= ExpiraUtc THEN DATEADD(HOUR, 12, EmitidaUtc) ELSE ExpiraUtc END WHERE ExpiracionAbsolutaUtc IS NULL;';
            EXEC sp_executesql N'ALTER TABLE dbo.SesionesOperador ALTER COLUMN ExpiracionAbsolutaUtc DATETIME2(3) NOT NULL;';
            EXEC sp_executesql N'ALTER TABLE dbo.SesionesOperador WITH CHECK ADD CONSTRAINT CK_SesionesOperador_Absoluta CHECK (ExpiracionAbsolutaUtc >= ExpiraUtc);';
        END;
    END;

    -- 2. Distinguir en dbo.Pagos los cobros que aplicaron vigencia (1) de los asientos solo históricos (0)
    IF COL_LENGTH(N'dbo.Pagos', N'AplicaVigencia') IS NULL
    BEGIN
        EXEC sp_executesql N'ALTER TABLE dbo.Pagos ADD AplicaVigencia BIT NULL;';
    END;

    -- Backfill determinista a partir de las columnas de la migración 005 cuando existen:
    --   * VigenciaInicioHistorico/VigenciaFinHistorico presentes => cobro que extendió vigencia (1).
    --   * MedioPago presente sin VigenciaInicioHistorico/VigenciaFinHistorico => RegistrarPagoHistorial post-005 (0).
    --   * Filas legadas pre-005 sin esos datos => NULL (origen indeterminado; contingencia las trata «a revisar»).
    IF COL_LENGTH(N'dbo.Pagos', N'VigenciaInicioHistorico') IS NOT NULL
        AND COL_LENGTH(N'dbo.Pagos', N'VigenciaFinHistorico') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            UPDATE dbo.Pagos
            SET AplicaVigencia = 1
            WHERE AplicaVigencia IS NULL
              AND VigenciaInicioHistorico IS NOT NULL
              AND VigenciaFinHistorico IS NOT NULL;
        ';

        IF COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL
        BEGIN
            EXEC sp_executesql N'
                UPDATE dbo.Pagos
                SET AplicaVigencia = 0
                WHERE AplicaVigencia IS NULL
                  AND MedioPago IS NOT NULL
                  AND VigenciaInicioHistorico IS NULL
                  AND VigenciaFinHistorico IS NULL;
            ';
        END;
    END;

    -- 3. Configuración del gimnasio que solo fija el DBA (la app solo la lee)
    IF OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.ConfiguracionGimnasio
            (
                Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
                Valor NVARCHAR(256) NOT NULL,
                ActualizadoUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_ConfiguracionGimnasio_ActualizadoUtc DEFAULT (SYSUTCDATETIME())
            );
        ';
    END;

    -- 3b. Secreto HMAC del servidor (sal falsa de cuentas inexistentes y clave de limitación de intentos)
    --     e intentos fallidos de inicio de sesión. Sin acceso directo para el rol de la app.
    IF OBJECT_ID(N'dbo.SecretosServidor', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.SecretosServidor
            (
                Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
                Valor VARBINARY(64) NOT NULL,
                CreadoUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_SecretosServidor_CreadoUtc DEFAULT (SYSUTCDATETIME())
            );
        ';
    END;

    EXEC sp_executesql N'
        IF NOT EXISTS (SELECT 1 FROM dbo.SecretosServidor WHERE Clave = N''HmacUsuariosLogin'')
            INSERT INTO dbo.SecretosServidor (Clave, Valor) VALUES (N''HmacUsuariosLogin'', CRYPT_GEN_RANDOM(32));
    ';

    IF OBJECT_ID(N'dbo.IntentosLoginFallidos', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.IntentosLoginFallidos
            (
                id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
                UsuarioMac VARBINARY(32) NOT NULL,
                FechaUtc DATETIME2(3) NOT NULL
                    CONSTRAINT DF_IntentosLoginFallidos_FechaUtc DEFAULT (SYSUTCDATETIME())
            );
            CREATE INDEX IX_IntentosLoginFallidos_Usuario ON dbo.IntentosLoginFallidos (UsuarioMac, FechaUtc);
        ';
    END;

    EXEC sp_executesql N'CREATE OR ALTER FUNCTION dbo.fn_Operador_HmacUsuario
(
    @Proposito NVARCHAR(20),
    @UsuarioLimpio NVARCHAR(50)
)
RETURNS VARBINARY(32)
AS
BEGIN
    -- HMAC-SHA256 (RFC 2104) con el secreto del servidor dbo.SecretosServidor(''HmacUsuariosLogin'').
    -- Solo la invocan procedimientos de dbo (cadena de propiedad); el rol de la app tiene DENY EXECUTE.
    DECLARE @Secreto VARBINARY(64) = (SELECT Valor FROM dbo.SecretosServidor WHERE Clave = N''HmacUsuariosLogin'');
    IF @Secreto IS NULL RETURN NULL;

    DECLARE @K BINARY(64) = CAST(@Secreto AS BINARY(64));
    DECLARE @Ipad VARBINARY(64) = 0x, @Opad VARBINARY(64) = 0x, @I INT = 1, @B INT;
    WHILE @I <= 64
    BEGIN
        SET @B = CAST(SUBSTRING(@K, @I, 1) AS INT);
        SET @Ipad = @Ipad + CAST(@B ^ 54 AS BINARY(1));
        SET @Opad = @Opad + CAST(@B ^ 92 AS BINARY(1));
        SET @I = @I + 1;
    END;

    DECLARE @Mensaje VARBINARY(200) = CAST(ISNULL(@Proposito, N'''') + N''|'' + ISNULL(@UsuarioLimpio, N'''') AS VARBINARY(200));
    RETURN HASHBYTES(''SHA2_256'', @Opad + HASHBYTES(''SHA2_256'', @Ipad + @Mensaje));
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Configuracion_FijarZonaHoraria
    @Zona NVARCHAR(128)
AS
BEGIN
    -- Solo DBA: no se concede EXECUTE al rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @ZonaLimpia NVARCHAR(128) = LTRIM(RTRIM(@Zona));
    IF @ZonaLimpia IS NULL OR NOT EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @ZonaLimpia)
    BEGIN
        THROW 50088, N''La zona horaria no existe en sys.time_zone_info (usa el identificador de Windows, p. ej. «Central Standard Time (Mexico)»).'', 1;
    END;
    MERGE dbo.ConfiguracionGimnasio WITH (HOLDLOCK) AS t
    USING (SELECT N''ZonaHorariaGimnasio'' AS Clave, @ZonaLimpia AS Valor) AS s
    ON t.Clave = s.Clave
    WHEN MATCHED THEN UPDATE SET Valor = s.Valor, ActualizadoUtc = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN INSERT (Clave, Valor) VALUES (s.Clave, s.Valor);
END';

    -- 4. Parámetros de derivación (sal, iteraciones, algoritmo) sin exponer jamás claveHash
    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_ObtenerParametrosClave
    @Usuario NVARCHAR(50),
    @ClaveSal NVARCHAR(128) OUTPUT,
    @ClaveIteraciones INT OUTPUT,
    @ClaveAlgoritmo NVARCHAR(40) OUTPUT,
    @Encontrado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Devuelve únicamente la sal y parámetros PBKDF2 para derivar en cliente; nunca expone claveHash.
    -- No permite enumerar cuentas: para usuarios inexistentes o inactivos devuelve una sal determinista falsa
    -- (HMAC-SHA256 con el secreto del servidor), con el mismo formato y parámetros que una cuenta real, y
    -- @Encontrado = 1 siempre. La decisión real la toma dbo.usp_SesionOperador_Abrir (limitada por intentos).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @ClaveSal = NULL;
    SET @ClaveIteraciones = NULL;
    SET @ClaveAlgoritmo = NULL;
    SET @Encontrado = 0;

    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) = 0 RETURN;

    SELECT
        @ClaveSal = claveSal,
        @ClaveIteraciones = claveIteraciones,
        @ClaveAlgoritmo = claveAlgoritmo
    FROM dbo.Operadores
    WHERE usuario = @UsuarioLimpio AND activo = 1;

    IF @ClaveSal IS NULL
    BEGIN
        DECLARE @SalFalsa VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N''sal'', @UsuarioLimpio);
        SET @ClaveSal = CAST(N'''' AS XML).value(''xs:base64Binary(sql:variable("@SalFalsa"))'', ''NVARCHAR(128)'');
        SET @ClaveIteraciones = 600000;
        SET @ClaveAlgoritmo = N''PBKDF2-SHA256'';
    END;

    SET @Encontrado = 1;
END';

    -- 5. Abrir, renovar y cerrar sesiones (únicas vías del rol de la app sobre dbo.SesionesOperador)
    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Abrir
    @Usuario NVARCHAR(50),
    @ClaveHash NVARCHAR(256),
    @TokenSesion VARBINARY(32) OUTPUT,
    @OperadorId BIGINT OUTPUT,
    @Rol NVARCHAR(20) OUTPUT,
    @NombreCompleto NVARCHAR(120) = NULL OUTPUT,
    @RequiereCambioClave BIT = NULL OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Compara el derivado PBKDF2 enviado por la app con claveHash sin exponer el valor almacenado.
    -- La comparación y el INSERT del token ocurren en la MISMA transacción con la fila del operador bloqueada
    -- (UPDLOCK, HOLDLOCK): un restablecimiento o cambio de clave confirmado en medio no deja una sesión válida
    -- con la credencial anterior. Emite token de 32 bytes (solo se guarda su SHA-256) con expiración deslizante
    -- de 12 min (bloqueo local de 10 min + intervalo de renovación de 2 min) y tope absoluto de 12 h.
    -- Limitación de intentos por usuario (HMAC con secreto del servidor; no revela si la cuenta existe):
    -- 10 fallos en 15 minutos pausan nuevos intentos (50079). Los fallos se auditan aquí mismo.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @TokenSesion = NULL;
    SET @OperadorId = NULL;
    SET @Rol = NULL;
    SET @NombreCompleto = NULL;
    SET @RequiereCambioClave = NULL;

    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) = 0
    BEGIN
        THROW 50080, N''Credenciales no válidas para abrir la sesión de operador en el servidor.'', 1;
    END;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Mac VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N''intentos'', @UsuarioLimpio);

    IF (SELECT COUNT(*) FROM dbo.IntentosLoginFallidos
        WHERE UsuarioMac = @Mac AND FechaUtc > DATEADD(MINUTE, -15, @Ahora)) >= 10
    BEGIN
        THROW 50079, N''Demasiados intentos fallidos para este usuario. Espera unos minutos antes de volver a intentar.'', 1;
    END;

    DECLARE @Id BIGINT, @UsuarioReal NVARCHAR(50), @RolActual NVARCHAR(20), @Hash NVARCHAR(256),
            @Nombre NVARCHAR(120), @ReqCambio BIT, @Activo BIT, @Valida BIT = 0;
    DECLARE @Token VARBINARY(32) = CRYPT_GEN_RANDOM(32);
    DECLARE @ExpiraDeslizante DATETIME2(3) = DATEADD(MINUTE, 12, @Ahora);
    DECLARE @ExpiraAbsoluta DATETIME2(3) = DATEADD(HOUR, 12, @Ahora);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_SesionOperadorAbrir;

    BEGIN TRY
        SELECT
            @Id = id,
            @UsuarioReal = usuario,
            @RolActual = rol,
            @Hash = claveHash,
            @Nombre = nombreCompleto,
            @ReqCambio = requiereCambioClave,
            @Activo = activo
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE usuario = @UsuarioLimpio;

        IF @Id IS NOT NULL AND @Activo = 1 AND @ClaveHash IS NOT NULL AND LEN(@ClaveHash) > 0
            AND CONVERT(VARBINARY(512), @Hash) = CONVERT(VARBINARY(512), @ClaveHash)
            SET @Valida = 1;

        IF @Valida = 0
        BEGIN
            -- Fallo: se registra el intento (por HMAC, nunca el texto tecleado) y se audita sin revelar existencia.
            INSERT INTO dbo.IntentosLoginFallidos (UsuarioMac, FechaUtc) VALUES (@Mac, @Ahora);
            DELETE FROM dbo.IntentosLoginFallidos WHERE UsuarioMac = @Mac AND FechaUtc < DATEADD(DAY, -1, @Ahora);

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@Ahora AS DATETIME2(0)), @Id, ISNULL(@UsuarioReal, N''desconocido''), ISNULL(@RolActual, N''sistema''),
                 N''SESION'', N''SESION_LOGIN'', N''Operador'', @Id, NULL,
                 CASE WHEN @Id IS NULL OR @Activo = 0
                      THEN N''Intento de inicio de sesión rechazado (cuenta inexistente o inactiva).''
                      ELSE N''Intento de inicio de sesión rechazado.'' END,
                 N''DENEGADO'',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

            IF @TranPropia = 1
                COMMIT TRANSACTION;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.SesionesOperador
                (OperadorId, TokenHash, EmitidaUtc, UltimaActividadUtc, ExpiraUtc, ExpiracionAbsolutaUtc)
            VALUES
                (@Id, HASHBYTES(''SHA2_256'', @Token), @Ahora, @Ahora, @ExpiraDeslizante, @ExpiraAbsoluta);

            UPDATE dbo.Operadores
            SET ultimoAccesoUtc = CAST(@Ahora AS DATETIME2(0))
            WHERE id = @Id;

            DELETE FROM dbo.IntentosLoginFallidos WHERE UsuarioMac = @Mac;

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@Ahora AS DATETIME2(0)), @Id, @UsuarioReal, @RolActual, N''SESION'', N''SESION_LOGIN'', N''Operador'', @Id, NULL,
                 N''Inicio de sesión correcto.'', N''EXITOSO'',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

            IF @TranPropia = 1
                COMMIT TRANSACTION;
        END;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_SesionOperadorAbrir;
        END;
        THROW;
    END CATCH;

    IF @Valida = 0
    BEGIN
        THROW 50080, N''Credenciales no válidas para abrir la sesión de operador en el servidor.'', 1;
    END;

    SET @TokenSesion = @Token;
    SET @OperadorId = @Id;
    SET @Rol = @RolActual;
    SET @NombreCompleto = @Nombre;
    SET @RequiereCambioClave = @ReqCambio;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Renovar
    @TokenSesion VARBINARY(32),
    @Vigente BIT OUTPUT,
    @ExpiraUtc DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Vigente = 0;
    SET @ExpiraUtc = NULL;

    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @Absoluta DATETIME2(3);

    SELECT @SesionId = s.id, @Absoluta = s.ExpiracionAbsolutaUtc
    FROM dbo.SesionesOperador AS s
    INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
    WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
      AND s.CerradaUtc IS NULL
      AND s.ExpiraUtc > @Ahora
      AND s.ExpiracionAbsolutaUtc > @Ahora
      AND o.activo = 1;

    IF @SesionId IS NULL RETURN;

    DECLARE @NuevaExpira DATETIME2(3) = CASE
        WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora)
        ELSE @Absoluta
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = @NuevaExpira
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    SET @Vigente = 1;
    SET @ExpiraUtc = @NuevaExpira;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Cerrar
    @TokenSesion VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;
    UPDATE dbo.SesionesOperador
    SET CerradaUtc = SYSUTCDATETIME()
    WHERE TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion) AND CerradaUtc IS NULL;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_CerrarPorHash
    @TokenHash VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @TokenHash IS NULL OR DATALENGTH(@TokenHash) <> 32 RETURN;
    UPDATE dbo.SesionesOperador
    SET CerradaUtc = SYSUTCDATETIME()
    WHERE TokenHash = @TokenHash AND CerradaUtc IS NULL;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_HayRegistrados
    @Hay BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Solo indica si existe alguna cuenta (pantalla de primer arranque); no lista ni cuenta usuarios.
    SET NOCOUNT ON;
    SET @Hay = CASE WHEN EXISTS (SELECT 1 FROM dbo.Operadores) THEN 1 ELSE 0 END;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_ObtenerPorId
    @TokenSesion VARBINARY(32),
    @OperadorId BIGINT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Lectura de una cuenta por token, nunca por acceso directo a dbo.Operadores:
    --   * La propia cuenta del token (revalidación de rol y estado en la app): se devuelve aunque la sesión ya esté
    --     cerrada o caducada, para que la app vea activo/rol reales; permitida aunque falte cambiar la clave.
    --   * Otra cuenta: exige sesión vigente de un admin activo sin cambio de clave pendiente (50081 / 50078).
    -- Un token desconocido no devuelve filas.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesOperador BIGINT, @SesVigente BIT, @SesRol NVARCHAR(20), @SesReqCambio BIT, @SesActivo BIT;

    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 OR @OperadorId IS NULL RETURN;

    SELECT
        @SesOperador = s.OperadorId,
        @SesVigente = CASE WHEN s.CerradaUtc IS NULL AND s.ExpiraUtc > @Ahora AND s.ExpiracionAbsolutaUtc > @Ahora THEN 1 ELSE 0 END
    FROM dbo.SesionesOperador AS s
    WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion);

    IF @SesOperador IS NULL RETURN;

    IF @SesOperador <> @OperadorId
    BEGIN
        SELECT @SesRol = rol, @SesReqCambio = requiereCambioClave, @SesActivo = activo
        FROM dbo.Operadores
        WHERE id = @SesOperador;

        IF @SesVigente = 0 OR ISNULL(@SesActivo, 0) = 0 OR ISNULL(@SesRol, N'''') <> N''admin''
            THROW 50081, N''Solo un administrador activo con sesión vigente en el servidor puede consultar otras cuentas.'', 1;
        IF @SesReqCambio = 1
            THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    SELECT id, usuario, nombreCompleto, rol, activo, requiereCambioClave, fechaCreacionUtc, fechaActualizacionUtc, ultimoAccesoUtc
    FROM dbo.Operadores
    WHERE id = @OperadorId;
END';

    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_Listar
    @TokenSesion VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Listado de cuentas solo para un admin activo con sesión vigente y sin cambio de clave pendiente.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesOperador BIGINT, @SesRol NVARCHAR(20), @SesReqCambio BIT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesOperador = o.id, @SesRol = o.rol, @SesReqCambio = o.requiereCambioClave
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @SesOperador IS NULL OR @SesRol <> N''admin''
        THROW 50081, N''Solo un administrador activo con sesión vigente en el servidor puede listar las cuentas de operador.'', 1;
    IF @SesReqCambio = 1
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;

    SELECT id, usuario, nombreCompleto, rol, activo, requiereCambioClave, fechaCreacionUtc, fechaActualizacionUtc, ultimoAccesoUtc
    FROM dbo.Operadores
    ORDER BY activo DESC, rol ASC, usuario ASC;
END';

    -- 6. Gestión de cuentas de operador por procedimiento (exigen sesión admin válida y auditan en la misma transacción)
    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_Crear
    @TokenSesion VARBINARY(32),
    @Usuario NVARCHAR(50),
    @NombreCompleto NVARCHAR(120),
    @Rol NVARCHAR(20),
    @ClaveHash NVARCHAR(256),
    @ClaveSal NVARCHAR(128),
    @ClaveIteraciones INT,
    @ClaveAlgoritmo NVARCHAR(40),
    @RequiereCambioClave BIT,
    @NuevoOperadorId BIGINT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @NuevoOperadorId = NULL;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @Absoluta DATETIME2(3);

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesionId = s.id, @AdminId = o.id, @AdminUsuario = o.usuario, @AdminRol = o.rol, @Absoluta = s.ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @AdminId IS NULL OR @AdminRol <> N''admin''
    BEGIN
        THROW 50081, N''Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.'', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @AdminId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));

    IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) < 3 OR LEN(@UsuarioLimpio) > 50
        THROW 50085, N''El usuario del operador no es válido.'', 1;
    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
        THROW 50085, N''El nombre completo del operador no es válido.'', 1;
    IF @RolLimpio NOT IN (N''admin'', N''recepcion'')
        THROW 50085, N''El rol del operador debe ser admin o recepcion.'', 1;
    IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
        OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
        OR @ClaveAlgoritmo <> N''PBKDF2-SHA256''
        THROW 50085, N''Los parámetros criptográficos de la contraseña no cumplen la política.'', 1;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCrear;

    BEGIN TRY
        IF EXISTS (SELECT 1 FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE usuario = @UsuarioLimpio)
        BEGIN
            THROW 50082, N''Ya existe un operador con el usuario indicado.'', 1;
        END;

        INSERT INTO [dbo].[Operadores]
        (
            usuario,
            nombreCompleto,
            rol,
            claveHash,
            claveSal,
            claveIteraciones,
            claveAlgoritmo,
            activo,
            requiereCambioClave,
            fechaCreacionUtc,
            creadoPorOperadorId
        )
        VALUES
        (
            @UsuarioLimpio,
            @NombreLimpio,
            @RolLimpio,
            @ClaveHash,
            @ClaveSal,
            @ClaveIteraciones,
            @ClaveAlgoritmo,
            1,
            ISNULL(@RequiereCambioClave, 1),
            CAST(@Ahora AS DATETIME2(0)),
            @AdminId
        );

        SET @NuevoOperadorId = CAST(SCOPE_IDENTITY() AS BIGINT);

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N''OPERADOR'', N''OPERADOR_CREAR'', N''Operador'', @NuevoOperadorId, NULL,
             LEFT(N''Usuario='' + @UsuarioLimpio + N''; Rol='' + @RolLimpio + N''; RequiereCambioClave='' + CASE WHEN ISNULL(@RequiereCambioClave, 1) = 1 THEN N''True'' ELSE N''False'' END, 500),
             N''EXITOSO'',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorCrear;
        END;
        SET @NuevoOperadorId = NULL;
        THROW;
    END CATCH;
END';

    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_ActualizarPerfil
    @TokenSesion VARBINARY(32),
    @OperadorId BIGINT,
    @NombreCompleto NVARCHAR(120),
    @Rol NVARCHAR(20),
    @Activo BIT,
    @Actualizado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @Absoluta DATETIME2(3);

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesionId = s.id, @AdminId = o.id, @AdminUsuario = o.usuario, @AdminRol = o.rol, @Absoluta = s.ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @AdminId IS NULL OR @AdminRol <> N''admin''
    BEGIN
        THROW 50081, N''Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.'', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @AdminId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));
    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
        THROW 50085, N''El nombre completo del operador no es válido.'', 1;
    IF @RolLimpio NOT IN (N''admin'', N''recepcion'')
        THROW 50085, N''El rol del operador debe ser admin o recepcion.'', 1;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorEditar;

    BEGIN TRY
        DECLARE @UsuarioObj NVARCHAR(50), @RolActual NVARCHAR(20), @ActivoActual BIT;
        SELECT @UsuarioObj = usuario, @RolActual = rol, @ActivoActual = activo
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @OperadorId;

        IF @UsuarioObj IS NULL
        BEGIN
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        IF @ActivoActual = 1 AND @RolActual = N''admin'' AND NOT (@Activo = 1 AND @RolLimpio = N''admin'')
        BEGIN
            DECLARE @OtrosAdmins INT;
            SELECT @OtrosAdmins = COUNT(*)
            FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
            WHERE rol = N''admin'' AND activo = 1 AND id <> @OperadorId;

            IF @OtrosAdmins < 1
            BEGIN
                THROW 50083, N''No se puede desactivar ni cambiar de rol al último administrador activo del sistema.'', 1;
            END;
        END;

        UPDATE dbo.Operadores
        SET nombreCompleto = @NombreLimpio,
            rol = @RolLimpio,
            activo = @Activo,
            fechaActualizacionUtc = CAST(@Ahora AS DATETIME2(0))
        WHERE id = @OperadorId;

        IF @Activo = 0
        BEGIN
            UPDATE dbo.SesionesOperador
            SET CerradaUtc = @Ahora
            WHERE OperadorId = @OperadorId AND CerradaUtc IS NULL;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N''OPERADOR'', N''OPERADOR_EDITAR'', N''Operador'', @OperadorId, NULL,
             LEFT(N''Usuario='' + @UsuarioObj + N''; Rol='' + @RolActual + N''->'' + @RolLimpio + N''; Activo='' + CASE WHEN @Activo = 1 THEN N''True'' ELSE N''False'' END, 500),
             N''EXITOSO'',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        SET @Actualizado = 1;

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorEditar;
        END;
        SET @Actualizado = 0;
        THROW;
    END CATCH;
END';

    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_RestablecerClave
    @TokenSesion VARBINARY(32),
    @OperadorId BIGINT,
    @ClaveHash NVARCHAR(256),
    @ClaveSal NVARCHAR(128),
    @ClaveIteraciones INT,
    @ClaveAlgoritmo NVARCHAR(40),
    @RequiereCambioClave BIT,
    @Actualizado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @Absoluta DATETIME2(3);

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesionId = s.id, @AdminId = o.id, @AdminUsuario = o.usuario, @AdminRol = o.rol, @Absoluta = s.ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @AdminId IS NULL OR @AdminRol <> N''admin''
    BEGIN
        THROW 50081, N''Solo un administrador activo con sesión vigente en el servidor puede restablecer contraseñas.'', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @AdminId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
        OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
        OR @ClaveAlgoritmo <> N''PBKDF2-SHA256''
        THROW 50085, N''Los parámetros criptográficos de la contraseña no cumplen la política.'', 1;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorResetClave;

    BEGIN TRY
        DECLARE @UsuarioObj NVARCHAR(50);
        SELECT @UsuarioObj = usuario FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE id = @OperadorId;

        IF @UsuarioObj IS NULL
        BEGIN
            IF @TranPropia = 1 COMMIT TRANSACTION;
            RETURN;
        END;

        UPDATE dbo.Operadores
        SET claveHash = @ClaveHash,
            claveSal = @ClaveSal,
            claveIteraciones = @ClaveIteraciones,
            claveAlgoritmo = @ClaveAlgoritmo,
            requiereCambioClave = ISNULL(@RequiereCambioClave, 1),
            fechaActualizacionUtc = CAST(@Ahora AS DATETIME2(0))
        WHERE id = @OperadorId;

        UPDATE dbo.SesionesOperador
        SET CerradaUtc = @Ahora
        WHERE OperadorId = @OperadorId
          AND CerradaUtc IS NULL
          AND id <> @SesionId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N''OPERADOR'', N''OPERADOR_RESTABLECER_CLAVE'', N''Operador'', @OperadorId,
             N''Restablecimiento administrativo de credencial'',
             LEFT(N''Usuario='' + @UsuarioObj + N''; RequiereCambioClave='' + CASE WHEN ISNULL(@RequiereCambioClave, 1) = 1 THEN N''True'' ELSE N''False'' END, 500),
             N''EXITOSO'',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        SET @Actualizado = 1;

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorResetClave;
        END;
        SET @Actualizado = 0;
        THROW;
    END CATCH;
END';

    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_CambiarClavePropia
    @TokenSesion VARBINARY(32),
    @ClaveHashActual NVARCHAR(256),
    @ClaveHashNueva NVARCHAR(256),
    @ClaveSalNueva NVARCHAR(128),
    @ClaveIteracionesNueva INT,
    @ClaveAlgoritmoNueva NVARCHAR(40),
    @Actualizado BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @HashGuardado NVARCHAR(256), @Absoluta DATETIME2(3);

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT
            @SesionId = s.id,
            @OperadorId = o.id,
            @Usuario = o.usuario,
            @Rol = o.rol,
            @HashGuardado = o.claveHash,
            @Absoluta = s.ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @OperadorId IS NULL
    BEGIN
        THROW 50084, N''Se requiere una sesión vigente en el servidor para cambiar la contraseña propia.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    IF @ClaveHashActual IS NULL OR LEN(@ClaveHashActual) = 0
        OR CONVERT(VARBINARY(512), @HashGuardado) <> CONVERT(VARBINARY(512), @ClaveHashActual)
    BEGIN
        THROW 50080, N''La contraseña actual no es correcta.'', 1;
    END;

    IF @ClaveHashNueva IS NULL OR LEN(@ClaveHashNueva) = 0 OR @ClaveSalNueva IS NULL OR LEN(@ClaveSalNueva) = 0
        OR @ClaveIteracionesNueva IS NULL OR @ClaveIteracionesNueva < 600000
        OR @ClaveAlgoritmoNueva <> N''PBKDF2-SHA256''
        THROW 50085, N''Los parámetros criptográficos de la nueva contraseña no cumplen la política.'', 1;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCambiarClave;

    BEGIN TRY
        UPDATE dbo.Operadores
        SET claveHash = @ClaveHashNueva,
            claveSal = @ClaveSalNueva,
            claveIteraciones = @ClaveIteracionesNueva,
            claveAlgoritmo = @ClaveAlgoritmoNueva,
            requiereCambioClave = 0,
            fechaActualizacionUtc = CAST(@Ahora AS DATETIME2(0))
        WHERE id = @OperadorId;

        UPDATE dbo.SesionesOperador
        SET CerradaUtc = @Ahora
        WHERE OperadorId = @OperadorId
          AND CerradaUtc IS NULL
          AND id <> @SesionId;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@Ahora AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''OPERADOR'', N''OPERADOR_CAMBIAR_CLAVE'', N''Operador'', @OperadorId, NULL,
             N''Cambio de contraseña realizado por el propio operador.'',
             N''EXITOSO'',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

        SET @Actualizado = 1;

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_OperadorCambiarClave;
        END;
        SET @Actualizado = 0;
        THROW;
    END CATCH;
END';

    -- 7. Carga de contingencia: transacción propia, identidad por sesión (deslizante) y hora local derivada en el servidor
    -- Si la 008 ya se aplicó, su versión (validación de la sesión dentro de la transacción) se conserva: reejecutar la 006 no la degrada.
    IF OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RegistrarContingencia
    @TokenSesion VARBINARY(32),
    @IdMiembro BIGINT,
    @FechaUtc DATETIME2(3),
    @InicioUtc DATETIME2(3),
    @FinUtc DATETIME2(3),
    @ZonaHorariaPuesto NVARCHAR(128),
    @VentanaSegundos INT,
    @Motivo NVARCHAR(300),
    @NombreSocio NVARCHAR(100),
    @Decision NVARCHAR(30),
    @RequiereRevision BIT,
    @AsistenciaId BIGINT OUTPUT,
    @YaRegistrada BIT OUTPUT,
    @FechaHoraExistente DATETIME2(3) OUTPUT,
    @FechaHoraRegistrada DATETIME2(3) OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Única vía para registrar entradas CONTINGENCIA (el trigger TR_Asistencias_ContingenciaSoloPorProcedimiento
    -- rechaza el INSERT directo). La entrada y su auditoría se confirman juntas o no se confirma ninguna.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @MotivoLimpio NVARCHAR(300) = LTRIM(RTRIM(@Motivo));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @Absoluta DATETIME2(3);
    DECLARE @Zona NVARCHAR(128);
    DECLARE @FechaHora DATETIME2(3), @InicioLocal DATETIME2(3), @FinLocal DATETIME2(3);

    SET @AsistenciaId = NULL;
    SET @YaRegistrada = 0;
    SET @FechaHoraExistente = NULL;
    SET @FechaHoraRegistrada = NULL;

    IF @MotivoLimpio IS NULL OR LEN(@MotivoLimpio) < 5
    BEGIN
        THROW 50090, N''La carga de contingencia exige un motivo de al menos 5 caracteres.'', 1;
    END;
    IF @FechaUtc IS NULL OR @InicioUtc IS NULL OR @FinUtc IS NULL
    BEGIN
        THROW 50091, N''Faltan la hora declarada o el periodo de caída.'', 1;
    END;
    IF @FinUtc <= @InicioUtc OR DATEDIFF(MINUTE, @InicioUtc, @FinUtc) > 7 * 24 * 60
    BEGIN
        THROW 50092, N''El periodo de caída no es válido (fin posterior al inicio, máximo 7 días).'', 1;
    END;
    IF @FechaUtc < @InicioUtc OR @FechaUtc > @FinUtc
    BEGIN
        THROW 50093, N''La hora declarada está fuera del periodo de caída.'', 1;
    END;
    IF @FechaUtc > @Ahora OR @FinUtc > @Ahora
    BEGIN
        THROW 50094, N''La hora declarada y el fin de la caída no pueden ser futuros.'', 1;
    END;
    IF @InicioUtc < DATEADD(DAY, -30, @Ahora)
    BEGIN
        THROW 50095, N''La caída es anterior al límite de carga posterior (30 días).'', 1;
    END;
    IF @VentanaSegundos IS NULL OR @VentanaSegundos < 60 OR @VentanaSegundos > 7200
    BEGIN
        THROW 50096, N''Ventana anti-duplicado fuera de rango (1 a 120 minutos).'', 1;
    END;

    -- Identidad: la de la sesión emitida por el servidor (expiración deslizante de 12 min y tope de 12 h).
    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesionId = s.id, @OperadorId = o.id, @Usuario = o.usuario, @Rol = o.rol, @Absoluta = s.ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;
    IF @OperadorId IS NULL OR @Rol <> N''admin''
    BEGIN
        THROW 50097, N''Solo un administrador activo con una sesión abierta en el servidor puede cargar la hoja de contingencia.'', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @OperadorId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    -- Hora local derivada de la UTC con la zona que fijó el DBA (no se acepta una hora local del llamador).
    SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N''ZonaHorariaGimnasio'';
    IF @Zona IS NULL
    BEGIN
        THROW 50089, N''Falta la zona horaria del gimnasio en el servidor: el DBA debe ejecutar dbo.usp_Configuracion_FijarZonaHoraria (Docs/OPERATIONS.md §6.6).'', 1;
    END;
    IF @ZonaHorariaPuesto IS NULL OR @ZonaHorariaPuesto <> @Zona
    BEGIN
        THROW 50089, N''La zona horaria del puesto (ZonaHorariaGimnasio) no coincide con la del servidor; corrige App.config o la configuración del servidor.'', 1;
    END;
    SET @FechaHora = CONVERT(DATETIME2(3), (CAST(@FechaUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
    SET @InicioLocal = CONVERT(DATETIME2(3), (CAST(@InicioUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
    SET @FinLocal = CONVERT(DATETIME2(3), (CAST(@FinUtc AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));

    -- Transacción propia (autocommit) o punto de guardado (transacción del llamador).
    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_AsistenciaContingencia;

    BEGIN TRY
        IF NOT EXISTS (SELECT 1 FROM dbo.Miembros WITH (UPDLOCK, HOLDLOCK) WHERE id = @IdMiembro)
        BEGIN
            THROW 50098, N''El socio indicado no existe.'', 1;
        END;

        -- Ventana anti-duplicado alrededor de la hora declarada (antes y después).
        SELECT TOP (1) @AsistenciaId = id, @FechaHoraExistente = FechaHora
        FROM dbo.Asistencias WITH (UPDLOCK, HOLDLOCK)
        WHERE IdMiembro = @IdMiembro
          AND FechaUtc > DATEADD(SECOND, -@VentanaSegundos, @FechaUtc)
          AND FechaUtc < DATEADD(SECOND, @VentanaSegundos, @FechaUtc)
        ORDER BY FechaUtc DESC, id DESC;

        DECLARE @AhoraRegistro DATETIME2(3) = SYSUTCDATETIME();

        IF @AsistenciaId IS NOT NULL
        BEGIN
            SET @YaRegistrada = 1;
            SET @FechaHoraRegistrada = @FechaHoraExistente;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.Asistencias
                (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc, RequiereRevision)
            VALUES
                (@IdMiembro, @FechaHora, @FechaUtc, N''CONTINGENCIA'', @OperadorId, @Usuario, @MotivoLimpio, @NombreSocio, @AhoraRegistro, ISNULL(@RequiereRevision, 0));
            SET @AsistenciaId = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @FechaHoraRegistrada = @FechaHora;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraRegistro AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N''ACCESO'', N''ASISTENCIA_CONTINGENCIA'', N''Asistencia'', @AsistenciaId, @MotivoLimpio,
             LEFT(N''SocioId='' + CAST(@IdMiembro AS NVARCHAR(20))
                  + N''; Decision='' + ISNULL(@Decision, N''?'')
                  + N''; Resultado='' + CASE WHEN @YaRegistrada = 1 THEN N''DUPLICADA_EN_VENTANA'' ELSE N''REGISTRADA'' END
                  + N''; Revision='' + CASE WHEN @YaRegistrada = 0 AND @RequiereRevision = 1 THEN N''A_REVISAR'' ELSE N''NO'' END
                  + N''; HoraDeclarada='' + CONVERT(NVARCHAR(16), @FechaHora, 120)
                  + N''; Caida='' + CONVERT(NVARCHAR(16), @InicioLocal, 120) + N''..'' + CONVERT(NVARCHAR(16), @FinLocal, 120)
                  + N''; Zona='' + @Zona, 500),
             N''EXITOSO'',
             CAST(YEAR(@AhoraRegistro) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @AhoraRegistro) AS NCHAR(1)));

        IF @TranPropia = 1
            COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @TranPropia = 1
        BEGIN
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END
        ELSE IF XACT_STATE() = 1
        BEGIN
            ROLLBACK TRANSACTION sp_AsistenciaContingencia;
        END;
        SET @AsistenciaId = NULL;
        SET @YaRegistrada = 0;
        SET @FechaHoraRegistrada = NULL;
        THROW;
    END CATCH;
END';

    -- 8. Reparación exacta de FechaRegistroUtc con la marca de la 004 anterior que indica el DBA (sin umbral de 60 s).
    --    Solo DBA: el procedimiento actualiza únicamente las filas cuya FechaRegistroUtc coincide exactamente con
    --    @MarcaMigracion004Utc (marca única asignada por ALTER TABLE ... ADD FechaRegistroUtc DEFAULT SYSUTCDATETIME()).
    --    Así recupera marcas con diferencia < 60 s y nunca sobrescribe filas correctas (p. ej. espera larga por bloqueo).
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RepararFechaRegistroUtc
    @MarcaMigracion004Utc DATETIME2(3),
    @FilasReparadas INT = NULL OUTPUT
AS
BEGIN
    -- Solo DBA: no se concede EXECUTE al rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @FilasReparadas = 0;
    IF @MarcaMigracion004Utc IS NULL RETURN;

    DECLARE @Total INT = 0;

    UPDATE dbo.Asistencias
    SET FechaRegistroUtc = FechaUtc
    WHERE Origen IN (N''HUELLA'', N''MANUAL'')
      AND FechaRegistroUtc = @MarcaMigracion004Utc
      AND FechaUtc < @MarcaMigracion004Utc;
    SET @Total += @@ROWCOUNT;

    UPDATE a
    SET FechaRegistroUtc = CAST(au.fechaUtc AS DATETIME2(3))
    FROM dbo.Asistencias AS a
    CROSS APPLY (
        SELECT TOP (1) x.fechaUtc
        FROM dbo.AuditoriaOperaciones AS x
        WHERE x.operacion = N''ASISTENCIA_CONTINGENCIA''
          AND x.entidad = N''Asistencia''
          AND x.entidadId = a.id
          AND x.detalle LIKE N''%Resultado=REGISTRADA%''
        ORDER BY x.id ASC
    ) AS au
    WHERE a.Origen = N''CONTINGENCIA''
      AND a.FechaRegistroUtc = @MarcaMigracion004Utc
      AND CAST(au.fechaUtc AS DATETIME2(3)) < @MarcaMigracion004Utc;
    SET @Total += @@ROWCOUNT;

    SET @FilasReparadas = @Total;
END';

    -- Reparación de FechaRegistroUtc SOLO con la marca que fija el DBA (nunca se adivina).
    --   * Sin dbo.ConfiguracionGimnasio('Migracion004_MarcaFechaRegistroUtc'): no se repara nada; se avisa y no se graba
    --     ningún estado, de modo que una reejecución posterior con la marca explícita sí repara.
    --   * Con marca: se reparan solo las filas cuya FechaRegistroUtc coincide EXACTAMENTE con ella (idempotente: las
    --     filas ya reparadas dejan de coincidir; las entradas legítimas registradas después nunca cumplen FechaUtc < marca).
    --   * Se elimina el estado de una versión previa de esta migración (incluido SIN_MARCA_004) para no bloquear nada.
    -- En lote compilado separado para no depender de dbo.ConfiguracionGimnasio al compilar la migración inicial.
    EXEC sp_executesql N'
        DELETE FROM dbo.ConfiguracionGimnasio WHERE Clave = N''Migracion006_ReparacionFechaRegistroUtc'';

        DECLARE @MarcaConfig NVARCHAR(256) = NULL;
        SELECT @MarcaConfig = Valor
        FROM dbo.ConfiguracionGimnasio
        WHERE Clave = N''Migracion004_MarcaFechaRegistroUtc'';

        IF @MarcaConfig IS NULL
        BEGIN
            IF EXISTS (SELECT 1 FROM dbo.Asistencias)
                PRINT N''AVISO: no se reparó FechaRegistroUtc porque el DBA no fijó la marca de la 004 anterior '' +
                      N''(ConfiguracionGimnasio.Migracion004_MarcaFechaRegistroUtc). Ver Docs/ASISTENCIA.md §7.2: '' +
                      N''fija la marca y reejecuta la 006 o ejecuta dbo.usp_Asistencia_RepararFechaRegistroUtc.'';
        END
        ELSE
        BEGIN
            DECLARE @Marca004 DATETIME2(3) = TRY_CONVERT(DATETIME2(3), @MarcaConfig, 126);
            IF @Marca004 IS NULL
            BEGIN
                THROW 50061, N''ConfiguracionGimnasio.Migracion004_MarcaFechaRegistroUtc no es una fecha ISO 8601 válida (yyyy-mm-ddThh:mi:ss.mmm).'', 1;
            END;

            DECLARE @Reparadas INT = 0;
            EXEC dbo.usp_Asistencia_RepararFechaRegistroUtc @MarcaMigracion004Utc = @Marca004, @FilasReparadas = @Reparadas OUTPUT;
            PRINT N''OK: reparación de FechaRegistroUtc con la marca del DBA '' + CONVERT(NVARCHAR(30), @Marca004, 126) +
                  N'': '' + CAST(@Reparadas AS NVARCHAR(12)) + N'' fila(s).'';
        END;
    ';

    -- 9. Permisos del rol de mínimos privilegios, si ya fue configurado
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            REVOKE SELECT ON dbo.Operadores FROM [rl_GymAppRuntime];
            DENY SELECT ON dbo.Operadores TO [rl_GymAppRuntime];
            REVOKE INSERT, UPDATE ON dbo.Operadores FROM [rl_GymAppRuntime];
            DENY INSERT, UPDATE ON dbo.Operadores TO [rl_GymAppRuntime];
            DENY DELETE ON dbo.Operadores TO [rl_GymAppRuntime];

            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.SesionesOperador TO [rl_GymAppRuntime];
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.SecretosServidor TO [rl_GymAppRuntime];
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.IntentosLoginFallidos TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.fn_Operador_HmacUsuario TO [rl_GymAppRuntime];
            GRANT SELECT ON dbo.ConfiguracionGimnasio TO [rl_GymAppRuntime];
            DENY INSERT, UPDATE, DELETE ON dbo.ConfiguracionGimnasio TO [rl_GymAppRuntime];

            GRANT EXECUTE ON dbo.usp_Operador_ObtenerParametrosClave TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Abrir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Renovar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Cerrar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_CerrarPorHash TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_Crear TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ActualizarPerfil TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_RestablecerClave TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_CambiarClavePropia TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_HayRegistrados TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ObtenerPorId TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_Listar TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Asistencia_RegistrarContingencia TO [rl_GymAppRuntime];

            DENY EXECUTE ON dbo.usp_Configuracion_FijarZonaHoraria TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_Asistencia_RepararFechaRegistroUtc TO [rl_GymAppRuntime];
        ';
    END;

    -- 10. Verificar que no se perdieron ni crearon entradas
    IF (SELECT COUNT_BIG(*) FROM dbo.Asistencias) <> @AsistenciasAntes
    BEGIN
        THROW 50060, N'ERROR: Inconsistencia en el conteo de dbo.Asistencias tras la migración 006. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 006 aplicada correctamente en [' + @DbName + N'] (operadores endurecidos, sesiones deslizantes y contingencia).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
