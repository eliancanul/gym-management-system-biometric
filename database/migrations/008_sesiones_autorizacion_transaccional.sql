/*
================================================================================
 Gym System - Migración 008: Autorización de operador dentro de la transacción y login sin enumeración
 Archivo: database/migrations/008_sesiones_autorizacion_transaccional.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD (tras 001 a 006; no depende de 007):
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/008_sesiones_autorizacion_transaccional.sql

 NUMERACIÓN: el número 007 está reservado para 007_anulacion_titularidad.sql (#45). Esta migración solo
 redefine objetos de la 006 (sesiones, operadores y contingencia) y no toca dbo.Pagos ni las referencias de
 cobro, así que puede aplicarse con o sin la 007; el instalador aplica las migraciones por orden de nombre.

 PROPÓSITO (deuda #47 de #42):
 - dbo.usp_SesionOperador_ValidarEnTransaccion (solo interna; rl_GymAppRuntime: DENY EXECUTE): valida el token
   DENTRO de la transacción que escribe. Bloquea primero la fila del operador y después la de la sesión
   (UPDLOCK, HOLDLOCK), en el mismo orden que restablecer clave, editar perfil y cambiar la clave propia
   (operador -> sesiones). Comprueba sesión abierta y vigente, cuenta activa, rol admin cuando se exige y
   cambio de clave pendiente (50078), y renueva la ventana deslizante de 12 min. Un restablecimiento, una
   desactivación o un cierre confirmados en otro puesto antes de la escritura la rechazan; los posteriores
   esperan a que la operación confirme.
 - Usan esa validación dentro de su transacción: dbo.usp_Asistencia_RegistrarContingencia,
   dbo.usp_Operador_Crear, dbo.usp_Operador_ActualizarPerfil, dbo.usp_Operador_RestablecerClave y
   dbo.usp_Operador_CambiarClavePropia (que además compara la contraseña actual con la fila bloqueada).
   Los códigos de error y su orden se conservan (50081/50084/50097, 50078, 50085...).
 - dbo.usp_SesionOperador_Abrir: un intento rechazado se audita SIEMPRE igual (operadorId NULL, usuario
   «desconocido», rol «sistema», sin entidadId y con el mismo detalle), exista o no la cuenta, porque el login de
   runtime puede leer dbo.AuditoriaOperaciones. El detalle forense (operadorId si la cuenta existe y motivo:
   CUENTA_INEXISTENTE, CUENTA_INACTIVA o CLAVE_INCORRECTA) va en la misma transacción a
   dbo.AuditoriaLoginRechazado, que el rol de la app no puede leer ni escribir (consulta del DBA). Nunca se guarda
   el texto tecleado como usuario. Las filas de auditoría anteriores a esta migración no se modifican (append-only).
 - dbo.usp_Operador_ObtenerParametrosClave: la sal ficticia de cuentas inexistentes o inactivas usa las mismas
   iteraciones que la mayoría de las cuentas activas (empate: el valor mayor; mínimo 600 000), en lugar de un
   600 000 fijo que delataba a las cuentas con más iteraciones.
 - Idempotente y atómica (XACT_ABORT + transacción).

 CONSULTA DEL DBA (intentos rechazados con su cuenta real):
   SELECT a.fechaUtc, r.Motivo, r.OperadorId, o.usuario
   FROM dbo.AuditoriaLoginRechazado AS r
   JOIN dbo.AuditoriaOperaciones AS a ON a.id = r.AuditoriaId
   LEFT JOIN dbo.Operadores AS o ON o.id = r.OperadorId
   ORDER BY a.id DESC;
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR OBJECT_ID(N'dbo.IntentosLoginFallidos', N'U') IS NULL
    OR OBJECT_ID(N'dbo.fn_Operador_HmacUsuario', N'FN') IS NULL
    OR OBJECT_ID(N'dbo.usp_SesionOperador_Abrir', N'P') IS NULL
    OR OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no tiene los objetos de la migración 006 (sesiones de operador y contingencia). Aplica antes las migraciones 001 a 006.', 16, 1, @DbName);
    RETURN;
END;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Detalle forense de los inicios de sesión rechazados (sin acceso para el rol de la app)
    IF OBJECT_ID(N'dbo.AuditoriaLoginRechazado', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
            CREATE TABLE dbo.AuditoriaLoginRechazado
            (
                AuditoriaId BIGINT NOT NULL
                    CONSTRAINT PK_AuditoriaLoginRechazado PRIMARY KEY,
                OperadorId BIGINT NULL,
                Motivo NVARCHAR(30) NOT NULL
                    CONSTRAINT CK_AuditoriaLoginRechazado_Motivo
                        CHECK (Motivo IN (N''CUENTA_INEXISTENTE'', N''CUENTA_INACTIVA'', N''CLAVE_INCORRECTA'')),
                FechaUtc DATETIME2(0) NOT NULL,
                CONSTRAINT FK_AuditoriaLoginRechazado_Auditoria
                    FOREIGN KEY (AuditoriaId) REFERENCES dbo.AuditoriaOperaciones(id)
            );
        ';
    END;

    -- 2. Validación de sesión dentro de la transacción que escribe
    EXEC sp_executesql N'CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_ValidarEnTransaccion
    @TokenSesion VARBINARY(32),
    @ExigirAdmin BIT,
    @PermitirCambioClavePendiente BIT,
    @NumeroErrorSesion INT,
    @MensajeErrorSesion NVARCHAR(400),
    @SesionId BIGINT OUTPUT,
    @OperadorId BIGINT OUTPUT,
    @Usuario NVARCHAR(50) OUTPUT,
    @Rol NVARCHAR(20) OUTPUT,
    @ClaveHash NVARCHAR(256) OUTPUT
AS
BEGIN
    -- Solo la invocan procedimientos WITH EXECUTE AS OWNER dentro de SU transacción (rl_GymAppRuntime: DENY EXECUTE).
    -- Orden de bloqueo: fila del operador y después fila de la sesión (UPDLOCK, HOLDLOCK), el mismo que siguen
    -- restablecer clave, editar perfil y cambiar la clave propia (operador -> sesiones). Así, un restablecimiento,
    -- una desactivación o un cierre confirmados antes ya se ven aquí, y los posteriores esperan al COMMIT de la operación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @SesionId = NULL;
    SET @OperadorId = NULL;
    SET @Usuario = NULL;
    SET @Rol = NULL;
    SET @ClaveHash = NULL;

    IF @@TRANCOUNT = 0
    BEGIN
        THROW 50077, N''La validación de la sesión de operador debe ejecutarse dentro de la transacción de la operación.'', 1;
    END;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @TokenHash VARBINARY(32), @Candidato BIGINT, @Activo BIT, @ReqCambio BIT, @Absoluta DATETIME2(3);
    DECLARE @OpId BIGINT, @OpUsuario NVARCHAR(50), @OpRol NVARCHAR(20), @OpHash NVARCHAR(256), @Sid BIGINT;

    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SET @TokenHash = HASHBYTES(''SHA2_256'', @TokenSesion);
        SELECT @Candidato = OperadorId FROM dbo.SesionesOperador WHERE TokenHash = @TokenHash;
    END;

    IF @Candidato IS NOT NULL
    BEGIN
        SELECT
            @OpId = id,
            @OpUsuario = usuario,
            @OpRol = rol,
            @OpHash = claveHash,
            @Activo = activo,
            @ReqCambio = requiereCambioClave
        FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
        WHERE id = @Candidato;

        SELECT @Sid = id, @Absoluta = ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador WITH (UPDLOCK, HOLDLOCK)
        WHERE TokenHash = @TokenHash
          AND OperadorId = @Candidato
          AND CerradaUtc IS NULL
          AND ExpiraUtc > @Ahora
          AND ExpiracionAbsolutaUtc > @Ahora;
    END;

    IF @Sid IS NULL OR @OpId IS NULL OR ISNULL(@Activo, 0) = 0 OR (@ExigirAdmin = 1 AND ISNULL(@OpRol, N'''') <> N''admin'')
    BEGIN
        THROW @NumeroErrorSesion, @MensajeErrorSesion, 1;
    END;

    IF ISNULL(@PermitirCambioClavePendiente, 0) = 0 AND @ReqCambio = 1
    BEGIN
        THROW 50078, N''Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.'', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @Sid;

    SET @SesionId = @Sid;
    SET @OperadorId = @OpId;
    SET @Usuario = @OpUsuario;
    SET @Rol = @OpRol;
    SET @ClaveHash = @OpHash;
END';

    -- 3. Parámetros de derivación: la sal ficticia usa las iteraciones de la mayoría de las cuentas activas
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
    -- (HMAC-SHA256 con el secreto del servidor, 32 bytes en base64 como una sal real) con las iteraciones que usa
    -- la mayoría de las cuentas activas (empate: el valor mayor; mínimo 600 000) y @Encontrado = 1 siempre.
    -- La decisión real la toma dbo.usp_SesionOperador_Abrir (limitada por intentos).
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
        DECLARE @IteracionesHabituales INT;
        SELECT TOP (1) @IteracionesHabituales = claveIteraciones
        FROM dbo.Operadores
        WHERE activo = 1 AND claveAlgoritmo = N''PBKDF2-SHA256''
        GROUP BY claveIteraciones
        ORDER BY COUNT(*) DESC, claveIteraciones DESC;

        DECLARE @SalFalsa VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N''sal'', @UsuarioLimpio);
        SET @ClaveSal = CAST(N'''' AS XML).value(''xs:base64Binary(sql:variable("@SalFalsa"))'', ''NVARCHAR(128)'');
        SET @ClaveIteraciones = CASE WHEN @IteracionesHabituales >= 600000 THEN @IteracionesHabituales ELSE 600000 END;
        SET @ClaveAlgoritmo = N''PBKDF2-SHA256'';
    END;

    SET @Encontrado = 1;
END';

    -- 4. Abrir sesión: auditoría uniforme del rechazo y detalle forense solo para el DBA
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
    -- 10 fallos en 15 minutos pausan nuevos intentos (50079).
    -- Un rechazo se audita SIEMPRE igual en dbo.AuditoriaOperaciones (legible por el rol de la app), exista o no la
    -- cuenta; la cuenta real y el motivo quedan en dbo.AuditoriaLoginRechazado (sin acceso para el rol de la app).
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
            -- Fallo: se registra el intento (por HMAC, nunca el texto tecleado). La fila de auditoría es idéntica
            -- exista o no la cuenta; el detalle forense va a una tabla que el rol de la app no puede leer.
            INSERT INTO dbo.IntentosLoginFallidos (UsuarioMac, FechaUtc) VALUES (@Mac, @Ahora);
            DELETE FROM dbo.IntentosLoginFallidos WHERE UsuarioMac = @Mac AND FechaUtc < DATEADD(DAY, -1, @Ahora);

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@Ahora AS DATETIME2(0)), NULL, N''desconocido'', N''sistema'',
                 N''SESION'', N''SESION_LOGIN'', N''Operador'', NULL, NULL,
                 N''Intento de inicio de sesión rechazado.'',
                 N''DENEGADO'',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N''-Q'' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

            INSERT INTO dbo.AuditoriaLoginRechazado (AuditoriaId, OperadorId, Motivo, FechaUtc)
            VALUES
                (CAST(SCOPE_IDENTITY() AS BIGINT), @Id,
                 CASE WHEN @Id IS NULL THEN N''CUENTA_INEXISTENTE''
                      WHEN @Activo = 0 THEN N''CUENTA_INACTIVA''
                      ELSE N''CLAVE_INCORRECTA'' END,
                 CAST(@Ahora AS DATETIME2(0)));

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

    -- 5. Gestión de operadores: la sesión del administrador se valida dentro de la transacción que escribe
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
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @AdminHash NVARCHAR(256);
    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCrear;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50081,
            @MensajeErrorSesion = N''Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @AdminId OUTPUT,
            @Usuario = @AdminUsuario OUTPUT,
            @Rol = @AdminRol OUTPUT,
            @ClaveHash = @AdminHash OUTPUT;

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
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @AdminHash NVARCHAR(256);
    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorEditar;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50081,
            @MensajeErrorSesion = N''Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @AdminId OUTPUT,
            @Usuario = @AdminUsuario OUTPUT,
            @Rol = @AdminRol OUTPUT,
            @ClaveHash = @AdminHash OUTPUT;

        IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
            THROW 50085, N''El nombre completo del operador no es válido.'', 1;
        IF @RolLimpio NOT IN (N''admin'', N''recepcion'')
            THROW 50085, N''El rol del operador debe ser admin o recepcion.'', 1;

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
    DECLARE @SesionId BIGINT, @AdminId BIGINT, @AdminUsuario NVARCHAR(50), @AdminRol NVARCHAR(20), @AdminHash NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorResetClave;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50081,
            @MensajeErrorSesion = N''Solo un administrador activo con sesión vigente en el servidor puede restablecer contraseñas.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @AdminId OUTPUT,
            @Usuario = @AdminUsuario OUTPUT,
            @Rol = @AdminRol OUTPUT,
            @ClaveHash = @AdminHash OUTPUT;

        IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
            OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
            OR @ClaveAlgoritmo <> N''PBKDF2-SHA256''
            THROW 50085, N''Los parámetros criptográficos de la contraseña no cumplen la política.'', 1;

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
    -- La prueba de la contraseña actual se compara con la fila del operador BLOQUEADA dentro de la transacción:
    -- si un administrador la restablece en medio, el cambio propio espera y después falla (sesión cerrada).
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Actualizado = 0;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @HashGuardado NVARCHAR(256);

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCambiarClave;

    BEGIN TRY
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 0,
            @PermitirCambioClavePendiente = 1,
            @NumeroErrorSesion = 50084,
            @MensajeErrorSesion = N''Se requiere una sesión vigente en el servidor para cambiar la contraseña propia.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @HashGuardado OUTPUT;

        IF @ClaveHashActual IS NULL OR LEN(@ClaveHashActual) = 0
            OR CONVERT(VARBINARY(512), @HashGuardado) <> CONVERT(VARBINARY(512), @ClaveHashActual)
        BEGIN
            THROW 50080, N''La contraseña actual no es correcta.'', 1;
        END;

        IF @ClaveHashNueva IS NULL OR LEN(@ClaveHashNueva) = 0 OR @ClaveSalNueva IS NULL OR LEN(@ClaveSalNueva) = 0
            OR @ClaveIteracionesNueva IS NULL OR @ClaveIteracionesNueva < 600000
            OR @ClaveAlgoritmoNueva <> N''PBKDF2-SHA256''
            THROW 50085, N''Los parámetros criptográficos de la nueva contraseña no cumplen la política.'', 1;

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

    -- 6. Carga de contingencia: identidad, rol y cambio de clave pendiente comprobados dentro de la transacción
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
    -- rechaza el INSERT directo). La entrada y su auditoría se confirman juntas o no se confirma ninguna, y la sesión
    -- del administrador se valida con su fila bloqueada en esa misma transacción: un restablecimiento hecho en otro
    -- puesto antes del COMMIT impide la carga.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @MotivoLimpio NVARCHAR(300) = LTRIM(RTRIM(@Motivo));
    DECLARE @SesionId BIGINT, @OperadorId BIGINT, @Usuario NVARCHAR(50), @Rol NVARCHAR(20), @HashOperador NVARCHAR(256);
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

    -- Transacción propia (autocommit) o punto de guardado (transacción del llamador).
    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_AsistenciaContingencia;

    BEGIN TRY
        -- Identidad: la de la sesión emitida por el servidor, validada con la fila del operador y la de la sesión
        -- bloqueadas hasta el COMMIT (expiración deslizante de 12 min y tope de 12 h).
        EXEC dbo.usp_SesionOperador_ValidarEnTransaccion
            @TokenSesion = @TokenSesion,
            @ExigirAdmin = 1,
            @PermitirCambioClavePendiente = 0,
            @NumeroErrorSesion = 50097,
            @MensajeErrorSesion = N''Solo un administrador activo con una sesión abierta en el servidor puede cargar la hoja de contingencia.'',
            @SesionId = @SesionId OUTPUT,
            @OperadorId = @OperadorId OUTPUT,
            @Usuario = @Usuario OUTPUT,
            @Rol = @Rol OUTPUT,
            @ClaveHash = @HashOperador OUTPUT;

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

    -- 7. Permisos del rol de mínimos privilegios, si ya fue configurado
    IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL
    BEGIN
        EXEC sp_executesql N'
            DENY SELECT, INSERT, UPDATE, DELETE ON dbo.AuditoriaLoginRechazado TO [rl_GymAppRuntime];
            DENY EXECUTE ON dbo.usp_SesionOperador_ValidarEnTransaccion TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ObtenerParametrosClave TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_SesionOperador_Abrir TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_Crear TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_ActualizarPerfil TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_RestablecerClave TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Operador_CambiarClavePropia TO [rl_GymAppRuntime];
            GRANT EXECUTE ON dbo.usp_Asistencia_RegistrarContingencia TO [rl_GymAppRuntime];
        ';
    END;

    -- 8. Verificación final
    IF OBJECT_ID(N'dbo.AuditoriaLoginRechazado', N'U') IS NULL
        OR OBJECT_ID(N'dbo.usp_SesionOperador_ValidarEnTransaccion', N'P') IS NULL
    BEGIN
        THROW 50070, N'ERROR: La migración 008 no dejó dbo.AuditoriaLoginRechazado ni dbo.usp_SesionOperador_ValidarEnTransaccion. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 008 aplicada correctamente en [' + @DbName + N'] (autorización dentro de la transacción y login sin enumeración).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
