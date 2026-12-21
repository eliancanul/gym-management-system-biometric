/*
===========================================================
 Gym System
 Base de Datos: SistemaGimnasio

 Autor: Angel Rodriguez || AetherAngell

 Descripción:
 Script para crear la base de datos del sistema de gimnasio.


 Compatible con:
 - SQL Server Express
 - SQL Server 2019+

===========================================================
*/

USE master;
GO

IF DB_ID('SistemaGimnasio') IS NULL
BEGIN
    CREATE DATABASE SistemaGimnasio;
END
GO

USE SistemaGimnasio;
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/*==========================================================
  TABLA: Membresias
==========================================================*/

CREATE TABLE dbo.Membresias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    duracion INT NOT NULL,

    precio DECIMAL(10,2) NOT NULL,

    unidadDuracion NVARCHAR(20) NOT NULL,

    activa BIT NOT NULL
        CONSTRAINT DF_Membresias_Activa
        DEFAULT (1),

    fechaRetiro DATETIME NULL,

    CONSTRAINT CK_Membresias_Activa_FechaRetiro
        CHECK (activa = 0 OR fechaRetiro IS NULL)
);
GO


/*==========================================================
  TABLA: Miembros
==========================================================*/

CREATE TABLE dbo.Miembros
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    telefono NVARCHAR(20) NULL,

    direccion NVARCHAR(200) NULL,

    edad INT NULL,

    estado NVARCHAR(20) NULL
        CONSTRAINT DF_Miembros_Estado
        DEFAULT('Activo'),

    fechaRegistro DATETIME NOT NULL,

    fechaInicio DATETIME NULL,

    fechaFin DATETIME NULL,

    idMembresia BIGINT NULL,

    huella NVARCHAR(MAX) NULL
);
GO


/*==========================================================
  TABLA: Pagos
==========================================================*/

CREATE TABLE dbo.Pagos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    IdMembresia BIGINT NOT NULL,

    IdMiembro BIGINT NULL,

    Fecha DATETIME NOT NULL,

    Monto DECIMAL(10,2) NOT NULL,

    ReferenciaOperacion NVARCHAR(64) NULL,

    NombreSocioHistorico NVARCHAR(100) NULL,

    NombrePlanHistorico NVARCHAR(100) NULL,

    PrecioPlanHistorico DECIMAL(10,2) NULL,

    DuracionPlanHistorico INT NULL,

    UnidadDuracionHistorico NVARCHAR(20) NULL,

    MedioPago NVARCHAR(40) NULL,

    OperadorId BIGINT NULL,

    OperadorUsuario NVARCHAR(50) NULL,

    OperadorNombreHistorico NVARCHAR(120) NULL,

    VigenciaInicioHistorico DATETIME NULL,

    VigenciaFinHistorico DATETIME NULL,

    AplicaVigencia BIT NULL,

    FolioComprobante AS (
        CASE
            WHEN MedioPago IS NOT NULL AND LEN(LTRIM(RTRIM(MedioPago))) > 0
            THEN CONVERT(
                NVARCHAR(32),
                N'COMP-' + CASE
                    WHEN id < 1000000 THEN RIGHT(N'000000' + CAST(id AS NVARCHAR(20)), 6)
                    ELSE CAST(id AS NVARCHAR(20))
                END
            )
            ELSE NULL
        END
    ) PERSISTED,

    CONSTRAINT CK_Pagos_ReferenciaOperacion_NoVacia
        CHECK (ReferenciaOperacion IS NULL OR LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),

    CONSTRAINT CK_Pagos_OperacionCompleta
        CHECK (
            ReferenciaOperacion IS NULL
            OR (
                LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0
                AND NombreSocioHistorico IS NOT NULL
                AND LEN(LTRIM(RTRIM(NombreSocioHistorico))) > 0
                AND NombrePlanHistorico IS NOT NULL
                AND LEN(LTRIM(RTRIM(NombrePlanHistorico))) > 0
                AND PrecioPlanHistorico IS NOT NULL
                AND DuracionPlanHistorico IS NOT NULL
                AND DuracionPlanHistorico > 0
                AND UnidadDuracionHistorico IS NOT NULL
                AND LEN(LTRIM(RTRIM(UnidadDuracionHistorico))) > 0
            )
        ),

    CONSTRAINT CK_Pagos_MedioPago_NoVacio
        CHECK (MedioPago IS NULL OR LEN(LTRIM(RTRIM(MedioPago))) > 0),

    CONSTRAINT CK_Pagos_Comprobante_Obligatorio
        CHECK (
            MedioPago IS NOT NULL
            AND LEN(LTRIM(RTRIM(MedioPago))) > 0
            AND OperadorId IS NOT NULL
            AND OperadorUsuario IS NOT NULL
            AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
        ),

    CONSTRAINT CK_Pagos_VigenciaHistorica_Coherente
        CHECK (
            VigenciaInicioHistorico IS NULL
            OR VigenciaFinHistorico IS NULL
            OR VigenciaFinHistorico >= VigenciaInicioHistorico
        )
);
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_ReferenciaOperacion
    ON dbo.Pagos (ReferenciaOperacion)
    WHERE ReferenciaOperacion IS NOT NULL;
GO

CREATE UNIQUE NONCLUSTERED INDEX UX_Pagos_FolioComprobante
    ON dbo.Pagos (FolioComprobante)
    WHERE MedioPago IS NOT NULL;
GO

CREATE NONCLUSTERED INDEX IX_Pagos_IdMiembro_Fecha
    ON dbo.Pagos (IdMiembro, Fecha DESC, id DESC);
GO


/*==========================================================
  TABLA: Visitas
==========================================================*/

CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    nombre NVARCHAR(100) NOT NULL,

    fecha DATETIME NOT NULL,

    precio DECIMAL(10,2) NOT NULL
);
GO


/*==========================================================
  FOREIGN KEYS
==========================================================*/

ALTER TABLE dbo.Miembros
ADD CONSTRAINT FK_Miembro_Membresia
FOREIGN KEY(idMembresia)
REFERENCES dbo.Membresias(id);
GO


ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Membresia
FOREIGN KEY(IdMembresia)
REFERENCES dbo.Membresias(id)
ON DELETE NO ACTION;
GO


ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Miembro
FOREIGN KEY(IdMiembro)
REFERENCES dbo.Miembros(id)
ON DELETE SET NULL;
GO


/*==========================================================
  TABLA: Operadores (cuentas de operador con hash+sal PBKDF2)
==========================================================*/

CREATE TABLE dbo.Operadores
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    usuario NVARCHAR(50) NOT NULL,

    nombreCompleto NVARCHAR(120) NOT NULL,

    rol NVARCHAR(20) NOT NULL,

    claveHash NVARCHAR(256) NOT NULL,

    claveSal NVARCHAR(128) NOT NULL,

    claveIteraciones INT NOT NULL
        CONSTRAINT DF_Operadores_ClaveIteraciones
        DEFAULT (600000),

    claveAlgoritmo NVARCHAR(40) NOT NULL
        CONSTRAINT DF_Operadores_ClaveAlgoritmo
        DEFAULT (N'PBKDF2-SHA256'),

    activo BIT NOT NULL
        CONSTRAINT DF_Operadores_Activo
        DEFAULT (1),

    requiereCambioClave BIT NOT NULL
        CONSTRAINT DF_Operadores_RequiereCambioClave
        DEFAULT (0),

    fechaCreacionUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_Operadores_FechaCreacionUtc
        DEFAULT (SYSUTCDATETIME()),

    fechaActualizacionUtc DATETIME2(0) NULL,

    ultimoAccesoUtc DATETIME2(0) NULL,

    creadoPorOperadorId BIGINT NULL,

    CONSTRAINT UQ_Operadores_Usuario UNIQUE (usuario),
    CONSTRAINT CK_Operadores_Usuario_NoVacio CHECK (LEN(LTRIM(RTRIM(usuario))) >= 3),
    CONSTRAINT CK_Operadores_Nombre_NoVacio CHECK (LEN(LTRIM(RTRIM(nombreCompleto))) >= 2),
    CONSTRAINT CK_Operadores_Rol CHECK (rol IN (N'admin', N'recepcion')),
    CONSTRAINT CK_Operadores_ClaveIteraciones CHECK (claveIteraciones >= 600000),
    CONSTRAINT FK_Operadores_CreadoPor
        FOREIGN KEY (creadoPorOperadorId)
        REFERENCES dbo.Operadores(id)
        ON DELETE NO ACTION
);
GO

ALTER TABLE dbo.Pagos
ADD CONSTRAINT FK_Pago_Operador
FOREIGN KEY(OperadorId)
REFERENCES dbo.Operadores(id)
ON DELETE NO ACTION;
GO


/*==========================================================
  TABLA: ReferenciasCobroAnuladas (migración 005, append-only)
  - Anulación definitiva y auditada de la referencia de un cobro
    pendiente sin resolver; ningún pago puede usar una referencia anulada.
==========================================================*/

CREATE TABLE dbo.ReferenciasCobroAnuladas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_ReferenciasCobroAnuladas PRIMARY KEY,
    ReferenciaOperacion NVARCHAR(64) NOT NULL,
    IdMiembro BIGINT NULL,
    Motivo NVARCHAR(250) NOT NULL,
    OperadorId BIGINT NOT NULL,
    OperadorUsuario NVARCHAR(50) NOT NULL,
    FechaAnulacionUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_ReferenciasCobroAnuladas_FechaUtc DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT UX_ReferenciasCobroAnuladas_Referencia UNIQUE (ReferenciaOperacion),
    CONSTRAINT CK_ReferenciasCobroAnuladas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
    CONSTRAINT CK_ReferenciasCobroAnuladas_Motivo CHECK (LEN(LTRIM(RTRIM(Motivo))) >= 3),
    CONSTRAINT CK_ReferenciasCobroAnuladas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
    -- Migración 007: toda anulación nueva identifica a su socio (y se vincula a su emisión con FK_ReferenciaAnulada_Emision)
    CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta CHECK (IdMiembro IS NOT NULL AND IdMiembro > 0),
    CONSTRAINT FK_ReferenciaAnulada_Operador FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
);
GO


/*==========================================================
  TABLA: ReferenciasCobroEmitidas (migración 007, append-only)
  - Vincula cada referencia de cobro pendiente a su socio titular
    en el servidor antes del intento de cobro, impidiendo que otro
    socio anule o se apropie de la referencia.
==========================================================*/

CREATE TABLE dbo.ReferenciasCobroEmitidas
(
    id BIGINT IDENTITY(1,1) NOT NULL
        CONSTRAINT PK_ReferenciasCobroEmitidas PRIMARY KEY,
    ReferenciaOperacion NVARCHAR(64) NOT NULL,
    IdMiembro BIGINT NOT NULL,
    OperadorId BIGINT NOT NULL,
    OperadorUsuario NVARCHAR(50) NOT NULL,
    FechaEmisionUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_ReferenciasCobroEmitidas_FechaUtc DEFAULT (SYSUTCDATETIME()),
    CONSTRAINT UX_ReferenciasCobroEmitidas_Referencia UNIQUE (ReferenciaOperacion),
    CONSTRAINT UX_ReferenciasCobroEmitidas_ReferenciaMiembro UNIQUE (ReferenciaOperacion, IdMiembro),
    CONSTRAINT CK_ReferenciasCobroEmitidas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
    CONSTRAINT CK_ReferenciasCobroEmitidas_IdMiembro CHECK (IdMiembro > 0),
    CONSTRAINT CK_ReferenciasCobroEmitidas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
    CONSTRAINT FK_ReferenciaEmitida_Operador FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
);
GO

CREATE NONCLUSTERED INDEX IX_ReferenciasCobroEmitidas_IdMiembro
    ON dbo.ReferenciasCobroEmitidas (IdMiembro, FechaEmisionUtc DESC, id DESC);
GO

-- Titularidad en servidor (migración 007): una anulación solo puede registrarse para la referencia
-- emitida a ese mismo socio; un INSERT directo que atribuya a B la referencia de A falla con 547.
ALTER TABLE dbo.ReferenciasCobroAnuladas WITH CHECK
    ADD CONSTRAINT FK_ReferenciaAnulada_Emision FOREIGN KEY (ReferenciaOperacion, IdMiembro)
        REFERENCES dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro)
        ON DELETE NO ACTION ON UPDATE NO ACTION;
GO


/*==========================================================
  TABLA: AuditoriaOperaciones (append-only, sin UPDATE/DELETE en runtime)
==========================================================*/

CREATE TABLE dbo.AuditoriaOperaciones
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    fechaUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_AuditoriaOperaciones_FechaUtc
        DEFAULT (SYSUTCDATETIME()),

    operadorId BIGINT NULL,

    operadorUsuario NVARCHAR(50) NOT NULL,

    operadorRol NVARCHAR(20) NOT NULL,

    categoria NVARCHAR(30) NOT NULL,

    operacion NVARCHAR(60) NOT NULL,

    entidad NVARCHAR(40) NULL,

    entidadId BIGINT NULL,

    motivo NVARCHAR(300) NULL,

    detalle NVARCHAR(500) NULL,

    resultado NVARCHAR(20) NOT NULL
        CONSTRAINT DF_AuditoriaOperaciones_Resultado
        DEFAULT (N'EXITOSO'),

    trimestre CHAR(7) NOT NULL,

    CONSTRAINT CK_AuditoriaOperaciones_Rol
        CHECK (operadorRol IN (N'admin', N'recepcion', N'sistema')),
    CONSTRAINT CK_AuditoriaOperaciones_Resultado
        CHECK (resultado IN (N'EXITOSO', N'DENEGADO', N'ERROR')),
    CONSTRAINT CK_AuditoriaOperaciones_Trimestre
        CHECK (trimestre LIKE '[0-9][0-9][0-9][0-9]-Q[1-4]'),
    CONSTRAINT FK_AuditoriaOperaciones_Operador
        FOREIGN KEY (operadorId)
        REFERENCES dbo.Operadores(id)
        ON DELETE NO ACTION
);
GO

CREATE INDEX IX_AuditoriaOperaciones_FechaUtc
    ON dbo.AuditoriaOperaciones (fechaUtc DESC, id DESC);
GO

CREATE INDEX IX_AuditoriaOperaciones_Trimestre_Categoria
    ON dbo.AuditoriaOperaciones (trimestre, categoria, fechaUtc DESC);
GO

-- Rechazos de acceso por huella (#59): deduplicación por socio y motivo sin bloquear el resto de la auditoría.
CREATE NONCLUSTERED INDEX IX_AuditoriaOperaciones_RechazoHuella
    ON dbo.AuditoriaOperaciones (entidadId, motivo, fechaUtc DESC)
    INCLUDE (categoria)
    WHERE operacion = N'ACCESO_RECHAZO_HUELLA';
GO


/*==========================================================
  TABLA: AuditoriaArchivoTrimestral (append-only: revisión trimestral sin borrado)
==========================================================*/

CREATE TABLE dbo.AuditoriaArchivoTrimestral
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    trimestre CHAR(7) NOT NULL,

    archivadoUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_AuditoriaArchivoTrimestral_ArchivadoUtc
        DEFAULT (SYSUTCDATETIME()),

    archivadoPorOperadorId BIGINT NOT NULL,

    hastaAuditoriaId BIGINT NOT NULL,

    totalEventosAlArchivar BIGINT NOT NULL,

    observacion NVARCHAR(300) NULL,

    CONSTRAINT CK_AuditoriaArchivoTrimestral_Trimestre
        CHECK (trimestre LIKE '[0-9][0-9][0-9][0-9]-Q[1-4]'),
    CONSTRAINT CK_AuditoriaArchivoTrimestral_HastaIdNoNegativo
        CHECK (hastaAuditoriaId >= 0),
    CONSTRAINT CK_AuditoriaArchivoTrimestral_TotalNoNegativo
        CHECK (totalEventosAlArchivar >= 0),
    CONSTRAINT FK_AuditoriaArchivoTrimestral_Operador
        FOREIGN KEY (archivadoPorOperadorId)
        REFERENCES dbo.Operadores(id)
        ON DELETE NO ACTION
);
GO

CREATE INDEX IX_AuditoriaArchivoTrimestral_Trimestre_HastaId
    ON dbo.AuditoriaArchivoTrimestral (trimestre, hastaAuditoriaId ASC, id ASC);
GO


/*==========================================================
  TABLA: ExcepcionesAcceso (decisiones de acceso con motivo obligatorio)
==========================================================*/

CREATE TABLE dbo.ExcepcionesAcceso
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    fechaUtc DATETIME2(0) NOT NULL
        CONSTRAINT DF_ExcepcionesAcceso_FechaUtc
        DEFAULT (SYSUTCDATETIME()),

    miembroId BIGINT NULL,

    socioReferencia NVARCHAR(100) NULL,

    decision NVARCHAR(20) NOT NULL,

    motivo NVARCHAR(300) NOT NULL,

    operadorId BIGINT NOT NULL,

    operadorUsuario NVARCHAR(50) NOT NULL,

    CONSTRAINT CK_ExcepcionesAcceso_Decision
        CHECK (decision IN (N'PERMITIDO', N'DENEGADO')),
    CONSTRAINT CK_ExcepcionesAcceso_Motivo_NoVacio
        CHECK (LEN(LTRIM(RTRIM(motivo))) >= 5),
    CONSTRAINT FK_ExcepcionesAcceso_Miembro
        FOREIGN KEY (miembroId)
        REFERENCES dbo.Miembros(id)
        ON DELETE SET NULL,
    CONSTRAINT FK_ExcepcionesAcceso_Operador
        FOREIGN KEY (operadorId)
        REFERENCES dbo.Operadores(id)
        ON DELETE NO ACTION
);
GO

CREATE INDEX IX_ExcepcionesAcceso_FechaUtc
    ON dbo.ExcepcionesAcceso (fechaUtc DESC, id DESC);
GO


/*==========================================================
  TABLA: Asistencias (registro de entradas admitidas, separado de Visitas)
  - FechaHora / FechaUtc: hora de la entrada (servidor SQL o zona ZonaHorariaGimnasio);
    en CONTINGENCIA es la hora real declarada en la hoja. FechaRegistroUtc: cuándo se grabó.
  - Origen HUELLA (lector), MANUAL (sin lector) o CONTINGENCIA (carga posterior de la hoja);
    MANUAL y CONTINGENCIA exigen operador y motivo.
  - La ventana anti-duplicado (5 min por defecto) se garantiza en la transacción
    de Asistencia_conexion con UPDLOCK/HOLDLOCK, no con una restricción.
  - Append-only para la app: rl_GymAppRuntime solo tiene SELECT/INSERT.
==========================================================*/

CREATE TABLE dbo.Asistencias
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,

    IdMiembro BIGINT NULL,

    FechaHora DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaHora
        DEFAULT (SYSDATETIME()),

    FechaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaUtc
        DEFAULT (SYSUTCDATETIME()),

    Origen NVARCHAR(20) NOT NULL,

    OperadorId BIGINT NULL,

    OperadorUsuario NVARCHAR(50) NULL,

    Motivo NVARCHAR(300) NULL,

    NombreSocioHistorico NVARCHAR(100) NOT NULL,

    FechaRegistroUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaRegistroUtc
        DEFAULT (SYSUTCDATETIME()),

    RequiereRevision BIT NOT NULL
        CONSTRAINT DF_Asistencias_RequiereRevision
        DEFAULT (0),

    CONSTRAINT CK_Asistencias_Origen
        CHECK (Origen IN (N'HUELLA', N'MANUAL', N'CONTINGENCIA')),
    CONSTRAINT CK_Asistencias_ManualConOperador
        CHECK (
            Origen = N'HUELLA'
            OR (
                OperadorId IS NOT NULL
                AND OperadorUsuario IS NOT NULL
                AND LEN(LTRIM(RTRIM(OperadorUsuario))) > 0
                AND Motivo IS NOT NULL
                AND LEN(LTRIM(RTRIM(Motivo))) >= 5
            )
        ),
    CONSTRAINT CK_Asistencias_Nombre_NoVacio
        CHECK (LEN(LTRIM(RTRIM(NombreSocioHistorico))) > 0),
    CONSTRAINT FK_Asistencias_Miembro
        FOREIGN KEY (IdMiembro)
        REFERENCES dbo.Miembros(id)
        ON DELETE SET NULL,
    CONSTRAINT FK_Asistencias_Operador
        FOREIGN KEY (OperadorId)
        REFERENCES dbo.Operadores(id)
        ON DELETE NO ACTION
);
GO

CREATE INDEX IX_Asistencias_IdMiembro_FechaUtc
    ON dbo.Asistencias (IdMiembro, FechaUtc DESC, id DESC);
GO

CREATE INDEX IX_Asistencias_FechaHora
    ON dbo.Asistencias (FechaHora DESC, id DESC);
GO

/*==========================================================
  Carga de contingencia: solo por procedimiento almacenado
  (valida en servidor y audita en la misma transacción)
==========================================================*/

CREATE OR ALTER TRIGGER dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento
ON dbo.Asistencias
AFTER INSERT
AS
BEGIN
    -- Las filas CONTINGENCIA solo pueden entrar por dbo.usp_Asistencia_RegistrarContingencia
    -- (EXECUTE AS OWNER => USER_NAME() = dbo). Un INSERT directo del rol de la app se rechaza.
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE Origen = N'CONTINGENCIA') AND USER_NAME() <> N'dbo'
    BEGIN
        THROW 50099, N'Las entradas CONTINGENCIA solo pueden registrarse mediante dbo.usp_Asistencia_RegistrarContingencia (valida y audita).', 1;
    END;
END
GO

/*==========================================================
  TABLA: SesionesOperador (sesiones emitidas por el servidor)
  - usp_SesionOperador_Abrir compara el derivado PBKDF2 con
    dbo.Operadores (sin exponer claveHash) y devuelve un token de 32 bytes
    (se guarda solo su SHA-256) con expiración deslizante de 12 min (bloqueo local
    de 10 min + intervalo de renovación de 2 min) y tope de 12 h.
  - El rol de la app no lee ni escribe la tabla: solo los procedimientos.
==========================================================*/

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
GO

/*==========================================================
  TABLA: ConfiguracionGimnasio (la fija el DBA; la app solo lee)
  - ZonaHorariaGimnasio: con ella el servidor deriva la hora local
    de las entradas de contingencia a partir de su UTC.
==========================================================*/

CREATE TABLE dbo.ConfiguracionGimnasio
(
    Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
    Valor NVARCHAR(256) NOT NULL,
    ActualizadoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_ConfiguracionGimnasio_ActualizadoUtc DEFAULT (SYSUTCDATETIME())
);
GO

/*==========================================================
  TABLAS: SecretosServidor e IntentosLoginFallidos (solo procedimientos)
  - SecretosServidor guarda el secreto HMAC con el que se derivan la
    sal falsa de cuentas inexistentes y la clave de limitación de intentos.
  - IntentosLoginFallidos guarda solo el HMAC del usuario tecleado y la hora.
  - El rol de la app no lee ni escribe ninguna de las dos.
==========================================================*/

CREATE TABLE dbo.SecretosServidor
(
    Clave NVARCHAR(64) NOT NULL PRIMARY KEY,
    Valor VARBINARY(64) NOT NULL,
    CreadoUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_SecretosServidor_CreadoUtc DEFAULT (SYSUTCDATETIME())
);
GO

INSERT INTO dbo.SecretosServidor (Clave, Valor) VALUES (N'HmacUsuariosLogin', CRYPT_GEN_RANDOM(32));
GO

CREATE TABLE dbo.IntentosLoginFallidos
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    UsuarioMac VARBINARY(32) NOT NULL,
    FechaUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_IntentosLoginFallidos_FechaUtc DEFAULT (SYSUTCDATETIME())
);
GO

CREATE INDEX IX_IntentosLoginFallidos_Usuario ON dbo.IntentosLoginFallidos (UsuarioMac, FechaUtc);
GO

CREATE OR ALTER FUNCTION dbo.fn_Operador_HmacUsuario
(
    @Proposito NVARCHAR(20),
    @UsuarioLimpio NVARCHAR(50)
)
RETURNS VARBINARY(32)
AS
BEGIN
    -- HMAC-SHA256 (RFC 2104) con el secreto del servidor dbo.SecretosServidor('HmacUsuariosLogin').
    -- Solo la invocan procedimientos de dbo (cadena de propiedad); el rol de la app tiene DENY EXECUTE.
    DECLARE @Secreto VARBINARY(64) = (SELECT Valor FROM dbo.SecretosServidor WHERE Clave = N'HmacUsuariosLogin');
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

    DECLARE @Mensaje VARBINARY(200) = CAST(ISNULL(@Proposito, N'') + N'|' + ISNULL(@UsuarioLimpio, N'') AS VARBINARY(200));
    RETURN HASHBYTES('SHA2_256', @Opad + HASHBYTES('SHA2_256', @Ipad + @Mensaje));
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Configuracion_FijarZonaHoraria
    @Zona NVARCHAR(128)
AS
BEGIN
    -- Solo DBA: no se concede EXECUTE al rol de la aplicación.
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @ZonaLimpia NVARCHAR(128) = LTRIM(RTRIM(@Zona));
    IF @ZonaLimpia IS NULL OR NOT EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @ZonaLimpia)
    BEGIN
        THROW 50088, N'La zona horaria no existe en sys.time_zone_info (usa el identificador de Windows, p. ej. «Central Standard Time (Mexico)»).', 1;
    END;
    MERGE dbo.ConfiguracionGimnasio WITH (HOLDLOCK) AS t
    USING (SELECT N'ZonaHorariaGimnasio' AS Clave, @ZonaLimpia AS Valor) AS s
    ON t.Clave = s.Clave
    WHEN MATCHED THEN UPDATE SET Valor = s.Valor, ActualizadoUtc = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN INSERT (Clave, Valor) VALUES (s.Clave, s.Valor);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_ObtenerParametrosClave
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
        DECLARE @SalFalsa VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'sal', @UsuarioLimpio);
        SET @ClaveSal = CAST(N'' AS XML).value('xs:base64Binary(sql:variable("@SalFalsa"))', 'NVARCHAR(128)');
        SET @ClaveIteraciones = 600000;
        SET @ClaveAlgoritmo = N'PBKDF2-SHA256';
    END;

    SET @Encontrado = 1;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Abrir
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
        THROW 50080, N'Credenciales no válidas para abrir la sesión de operador en el servidor.', 1;
    END;

    DECLARE @Ahora DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Mac VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'intentos', @UsuarioLimpio);

    IF (SELECT COUNT(*) FROM dbo.IntentosLoginFallidos
        WHERE UsuarioMac = @Mac AND FechaUtc > DATEADD(MINUTE, -15, @Ahora)) >= 10
    BEGIN
        THROW 50079, N'Demasiados intentos fallidos para este usuario. Espera unos minutos antes de volver a intentar.', 1;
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
                (CAST(@Ahora AS DATETIME2(0)), @Id, ISNULL(@UsuarioReal, N'desconocido'), ISNULL(@RolActual, N'sistema'),
                 N'SESION', N'SESION_LOGIN', N'Operador', @Id, NULL,
                 CASE WHEN @Id IS NULL OR @Activo = 0
                      THEN N'Intento de inicio de sesión rechazado (cuenta inexistente o inactiva).'
                      ELSE N'Intento de inicio de sesión rechazado.' END,
                 N'DENEGADO',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

            IF @TranPropia = 1
                COMMIT TRANSACTION;
        END
        ELSE
        BEGIN
            INSERT INTO dbo.SesionesOperador
                (OperadorId, TokenHash, EmitidaUtc, UltimaActividadUtc, ExpiraUtc, ExpiracionAbsolutaUtc)
            VALUES
                (@Id, HASHBYTES('SHA2_256', @Token), @Ahora, @Ahora, @ExpiraDeslizante, @ExpiraAbsoluta);

            UPDATE dbo.Operadores
            SET ultimoAccesoUtc = CAST(@Ahora AS DATETIME2(0))
            WHERE id = @Id;

            DELETE FROM dbo.IntentosLoginFallidos WHERE UsuarioMac = @Mac;

            INSERT INTO dbo.AuditoriaOperaciones
                (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
            VALUES
                (CAST(@Ahora AS DATETIME2(0)), @Id, @UsuarioReal, @RolActual, N'SESION', N'SESION_LOGIN', N'Operador', @Id, NULL,
                 N'Inicio de sesión correcto.', N'EXITOSO',
                 CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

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
        THROW 50080, N'Credenciales no válidas para abrir la sesión de operador en el servidor.', 1;
    END;

    SET @TokenSesion = @Token;
    SET @OperadorId = @Id;
    SET @Rol = @RolActual;
    SET @NombreCompleto = @Nombre;
    SET @RequiereCambioClave = @ReqCambio;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Renovar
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
    WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_Cerrar
    @TokenSesion VARBINARY(32)
WITH EXECUTE AS OWNER
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @TokenSesion IS NULL OR DATALENGTH(@TokenSesion) <> 32 RETURN;
    UPDATE dbo.SesionesOperador
    SET CerradaUtc = SYSUTCDATETIME()
    WHERE TokenHash = HASHBYTES('SHA2_256', @TokenSesion) AND CerradaUtc IS NULL;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_SesionOperador_CerrarPorHash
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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_HayRegistrados
    @Hay BIT OUTPUT
WITH EXECUTE AS OWNER
AS
BEGIN
    -- Solo indica si existe alguna cuenta (pantalla de primer arranque); no lista ni cuenta usuarios.
    SET NOCOUNT ON;
    SET @Hay = CASE WHEN EXISTS (SELECT 1 FROM dbo.Operadores) THEN 1 ELSE 0 END;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_ObtenerPorId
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
    WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion);

    IF @SesOperador IS NULL RETURN;

    IF @SesOperador <> @OperadorId
    BEGIN
        SELECT @SesRol = rol, @SesReqCambio = requiereCambioClave, @SesActivo = activo
        FROM dbo.Operadores
        WHERE id = @SesOperador;

        IF @SesVigente = 0 OR ISNULL(@SesActivo, 0) = 0 OR ISNULL(@SesRol, N'') <> N'admin'
            THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede consultar otras cuentas.', 1;
        IF @SesReqCambio = 1
            THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    SELECT id, usuario, nombreCompleto, rol, activo, requiereCambioClave, fechaCreacionUtc, fechaActualizacionUtc, ultimoAccesoUtc
    FROM dbo.Operadores
    WHERE id = @OperadorId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_Listar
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
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @SesOperador IS NULL OR @SesRol <> N'admin'
        THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede listar las cuentas de operador.', 1;
    IF @SesReqCambio = 1
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;

    SELECT id, usuario, nombreCompleto, rol, activo, requiereCambioClave, fechaCreacionUtc, fechaActualizacionUtc, ultimoAccesoUtc
    FROM dbo.Operadores
    ORDER BY activo DESC, rol ASC, usuario ASC;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_Crear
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
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @AdminId IS NULL OR @AdminRol <> N'admin'
    BEGIN
        THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @AdminId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    DECLARE @UsuarioLimpio NVARCHAR(50) = LOWER(LTRIM(RTRIM(@Usuario)));
    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));

    IF @UsuarioLimpio IS NULL OR LEN(@UsuarioLimpio) < 3 OR LEN(@UsuarioLimpio) > 50
        THROW 50085, N'El usuario del operador no es válido.', 1;
    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
        THROW 50085, N'El nombre completo del operador no es válido.', 1;
    IF @RolLimpio NOT IN (N'admin', N'recepcion')
        THROW 50085, N'El rol del operador debe ser admin o recepcion.', 1;
    IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
        OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
        OR @ClaveAlgoritmo <> N'PBKDF2-SHA256'
        THROW 50085, N'Los parámetros criptográficos de la contraseña no cumplen la política.', 1;

    DECLARE @TranPropia BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    IF @TranPropia = 1
        BEGIN TRANSACTION;
    ELSE
        SAVE TRANSACTION sp_OperadorCrear;

    BEGIN TRY
        IF EXISTS (SELECT 1 FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE usuario = @UsuarioLimpio)
        BEGIN
            THROW 50082, N'Ya existe un operador con el usuario indicado.', 1;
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
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N'OPERADOR', N'OPERADOR_CREAR', N'Operador', @NuevoOperadorId, NULL,
             LEFT(N'Usuario=' + @UsuarioLimpio + N'; Rol=' + @RolLimpio + N'; RequiereCambioClave=' + CASE WHEN ISNULL(@RequiereCambioClave, 1) = 1 THEN N'True' ELSE N'False' END, 500),
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_ActualizarPerfil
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
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @AdminId IS NULL OR @AdminRol <> N'admin'
    BEGIN
        THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede gestionar operadores.', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @AdminId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    DECLARE @NombreLimpio NVARCHAR(120) = LTRIM(RTRIM(@NombreCompleto));
    DECLARE @RolLimpio NVARCHAR(20) = LOWER(LTRIM(RTRIM(@Rol)));
    IF @NombreLimpio IS NULL OR LEN(@NombreLimpio) < 2 OR LEN(@NombreLimpio) > 120
        THROW 50085, N'El nombre completo del operador no es válido.', 1;
    IF @RolLimpio NOT IN (N'admin', N'recepcion')
        THROW 50085, N'El rol del operador debe ser admin o recepcion.', 1;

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

        IF @ActivoActual = 1 AND @RolActual = N'admin' AND NOT (@Activo = 1 AND @RolLimpio = N'admin')
        BEGIN
            DECLARE @OtrosAdmins INT;
            SELECT @OtrosAdmins = COUNT(*)
            FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
            WHERE rol = N'admin' AND activo = 1 AND id <> @OperadorId;

            IF @OtrosAdmins < 1
            BEGIN
                THROW 50083, N'No se puede desactivar ni cambiar de rol al último administrador activo del sistema.', 1;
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
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N'OPERADOR', N'OPERADOR_EDITAR', N'Operador', @OperadorId, NULL,
             LEFT(N'Usuario=' + @UsuarioObj + N'; Rol=' + @RolActual + N'->' + @RolLimpio + N'; Activo=' + CASE WHEN @Activo = 1 THEN N'True' ELSE N'False' END, 500),
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_RestablecerClave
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
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @AdminId IS NULL OR @AdminRol <> N'admin'
    BEGIN
        THROW 50081, N'Solo un administrador activo con sesión vigente en el servidor puede restablecer contraseñas.', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @AdminId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    IF @ClaveHash IS NULL OR LEN(@ClaveHash) = 0 OR @ClaveSal IS NULL OR LEN(@ClaveSal) = 0
        OR @ClaveIteraciones IS NULL OR @ClaveIteraciones < 600000
        OR @ClaveAlgoritmo <> N'PBKDF2-SHA256'
        THROW 50085, N'Los parámetros criptográficos de la contraseña no cumplen la política.', 1;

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
            (CAST(@Ahora AS DATETIME2(0)), @AdminId, @AdminUsuario, @AdminRol, N'OPERADOR', N'OPERADOR_RESTABLECER_CLAVE', N'Operador', @OperadorId,
             N'Restablecimiento administrativo de credencial',
             LEFT(N'Usuario=' + @UsuarioObj + N'; RequiereCambioClave=' + CASE WHEN ISNULL(@RequiereCambioClave, 1) = 1 THEN N'True' ELSE N'False' END, 500),
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Operador_CambiarClavePropia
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
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;

    IF @OperadorId IS NULL
    BEGIN
        THROW 50084, N'Se requiere una sesión vigente en el servidor para cambiar la contraseña propia.', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    IF @ClaveHashActual IS NULL OR LEN(@ClaveHashActual) = 0
        OR CONVERT(VARBINARY(512), @HashGuardado) <> CONVERT(VARBINARY(512), @ClaveHashActual)
    BEGIN
        THROW 50080, N'La contraseña actual no es correcta.', 1;
    END;

    IF @ClaveHashNueva IS NULL OR LEN(@ClaveHashNueva) = 0 OR @ClaveSalNueva IS NULL OR LEN(@ClaveSalNueva) = 0
        OR @ClaveIteracionesNueva IS NULL OR @ClaveIteracionesNueva < 600000
        OR @ClaveAlgoritmoNueva <> N'PBKDF2-SHA256'
        THROW 50085, N'Los parámetros criptográficos de la nueva contraseña no cumplen la política.', 1;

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
            (CAST(@Ahora AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'OPERADOR', N'OPERADOR_CAMBIAR_CLAVE', N'Operador', @OperadorId, NULL,
             N'Cambio de contraseña realizado por el propio operador.',
             N'EXITOSO',
             CAST(YEAR(@Ahora) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @Ahora) AS NCHAR(1)));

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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RegistrarContingencia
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
        THROW 50090, N'La carga de contingencia exige un motivo de al menos 5 caracteres.', 1;
    END;
    IF @FechaUtc IS NULL OR @InicioUtc IS NULL OR @FinUtc IS NULL
    BEGIN
        THROW 50091, N'Faltan la hora declarada o el periodo de caída.', 1;
    END;
    IF @FinUtc <= @InicioUtc OR DATEDIFF(MINUTE, @InicioUtc, @FinUtc) > 7 * 24 * 60
    BEGIN
        THROW 50092, N'El periodo de caída no es válido (fin posterior al inicio, máximo 7 días).', 1;
    END;
    IF @FechaUtc < @InicioUtc OR @FechaUtc > @FinUtc
    BEGIN
        THROW 50093, N'La hora declarada está fuera del periodo de caída.', 1;
    END;
    IF @FechaUtc > @Ahora OR @FinUtc > @Ahora
    BEGIN
        THROW 50094, N'La hora declarada y el fin de la caída no pueden ser futuros.', 1;
    END;
    IF @InicioUtc < DATEADD(DAY, -30, @Ahora)
    BEGIN
        THROW 50095, N'La caída es anterior al límite de carga posterior (30 días).', 1;
    END;
    IF @VentanaSegundos IS NULL OR @VentanaSegundos < 60 OR @VentanaSegundos > 7200
    BEGIN
        THROW 50096, N'Ventana anti-duplicado fuera de rango (1 a 120 minutos).', 1;
    END;

    -- Identidad: la de la sesión emitida por el servidor (expiración deslizante de 12 min y tope de 12 h).
    IF @TokenSesion IS NOT NULL AND DATALENGTH(@TokenSesion) = 32
    BEGIN
        SELECT @SesionId = s.id, @OperadorId = o.id, @Usuario = o.usuario, @Rol = o.rol, @Absoluta = s.ExpiracionAbsolutaUtc
        FROM dbo.SesionesOperador AS s
        INNER JOIN dbo.Operadores AS o ON o.id = s.OperadorId
        WHERE s.TokenHash = HASHBYTES('SHA2_256', @TokenSesion)
          AND s.CerradaUtc IS NULL
          AND s.ExpiraUtc > @Ahora
          AND s.ExpiracionAbsolutaUtc > @Ahora
          AND o.activo = 1;
    END;
    IF @OperadorId IS NULL OR @Rol <> N'admin'
    BEGIN
        THROW 50097, N'Solo un administrador activo con una sesión abierta en el servidor puede cargar la hoja de contingencia.', 1;
    END;
    IF EXISTS (SELECT 1 FROM dbo.Operadores WHERE id = @OperadorId AND requiereCambioClave = 1)
    BEGIN
        THROW 50078, N'Debes cambiar tu contraseña antes de ejecutar operaciones en el servidor.', 1;
    END;

    UPDATE dbo.SesionesOperador
    SET UltimaActividadUtc = @Ahora,
        ExpiraUtc = CASE WHEN DATEADD(MINUTE, 12, @Ahora) < @Absoluta THEN DATEADD(MINUTE, 12, @Ahora) ELSE @Absoluta END
    WHERE id = @SesionId AND CerradaUtc IS NULL;

    -- Hora local derivada de la UTC con la zona que fijó el DBA (no se acepta una hora local del llamador).
    SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
    IF @Zona IS NULL
    BEGIN
        THROW 50089, N'Falta la zona horaria del gimnasio en el servidor: el DBA debe ejecutar dbo.usp_Configuracion_FijarZonaHoraria (Docs/OPERATIONS.md §6.6).', 1;
    END;
    IF @ZonaHorariaPuesto IS NULL OR @ZonaHorariaPuesto <> @Zona
    BEGIN
        THROW 50089, N'La zona horaria del puesto (ZonaHorariaGimnasio) no coincide con la del servidor; corrige App.config o la configuración del servidor.', 1;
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
            THROW 50098, N'El socio indicado no existe.', 1;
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
                (@IdMiembro, @FechaHora, @FechaUtc, N'CONTINGENCIA', @OperadorId, @Usuario, @MotivoLimpio, @NombreSocio, @AhoraRegistro, ISNULL(@RequiereRevision, 0));
            SET @AsistenciaId = CAST(SCOPE_IDENTITY() AS BIGINT);
            SET @FechaHoraRegistrada = @FechaHora;
        END;

        INSERT INTO dbo.AuditoriaOperaciones
            (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
        VALUES
            (CAST(@AhoraRegistro AS DATETIME2(0)), @OperadorId, @Usuario, @Rol, N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @AsistenciaId, @MotivoLimpio,
             LEFT(N'SocioId=' + CAST(@IdMiembro AS NVARCHAR(20))
                  + N'; Decision=' + ISNULL(@Decision, N'?')
                  + N'; Resultado=' + CASE WHEN @YaRegistrada = 1 THEN N'DUPLICADA_EN_VENTANA' ELSE N'REGISTRADA' END
                  + N'; Revision=' + CASE WHEN @YaRegistrada = 0 AND @RequiereRevision = 1 THEN N'A_REVISAR' ELSE N'NO' END
                  + N'; HoraDeclarada=' + CONVERT(NVARCHAR(16), @FechaHora, 120)
                  + N'; Caida=' + CONVERT(NVARCHAR(16), @InicioLocal, 120) + N'..' + CONVERT(NVARCHAR(16), @FinLocal, 120)
                  + N'; Zona=' + @Zona, 500),
             N'EXITOSO',
             CAST(YEAR(@AhoraRegistro) AS NCHAR(4)) + N'-Q' + CAST(DATEPART(QUARTER, @AhoraRegistro) AS NCHAR(1)));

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
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Asistencia_RepararFechaRegistroUtc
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
    WHERE Origen IN (N'HUELLA', N'MANUAL')
      AND FechaRegistroUtc = @MarcaMigracion004Utc
      AND FechaUtc < @MarcaMigracion004Utc;
    SET @Total += @@ROWCOUNT;

    UPDATE a
    SET FechaRegistroUtc = CAST(au.fechaUtc AS DATETIME2(3))
    FROM dbo.Asistencias AS a
    CROSS APPLY (
        SELECT TOP (1) x.fechaUtc
        FROM dbo.AuditoriaOperaciones AS x
        WHERE x.operacion = N'ASISTENCIA_CONTINGENCIA'
          AND x.entidad = N'Asistencia'
          AND x.entidadId = a.id
          AND x.detalle LIKE N'%Resultado=REGISTRADA%'
        ORDER BY x.id ASC
    ) AS au
    WHERE a.Origen = N'CONTINGENCIA'
      AND a.FechaRegistroUtc = @MarcaMigracion004Utc
      AND CAST(au.fechaUtc AS DATETIME2(3)) < @MarcaMigracion004Utc;
    SET @Total += @@ROWCOUNT;

    SET @FilasReparadas = @Total;
END
GO
