/*
================================================================================
 Gym System - Migración 007: Titularidad de referencias de cobro emitidas
 Archivo: database/migrations/007_anulacion_titularidad.sql
 Motor: Microsoft SQL Server 2019+ / 2022 / SQL Server Express

 USO VÍA SQLCMD:
   sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i database/migrations/007_anulacion_titularidad.sql

 PROPÓSITO:
 - Crea dbo.ReferenciasCobroEmitidas (append-only, UNIQUE en ReferenciaOperacion)
   para vincular cada referencia de cobro pendiente al socio titular en el
   servidor antes del primer intento de cobro.
 - Impide que una anulación enviada con el id de otro socio (o con una
   referencia no vinculada a ese socio) anule la referencia de A, bloquee su
   reintento legítimo o atribuya la anulación al socio equivocado en auditoría.
 - Refuerza la titularidad en el servidor (no solo en la aplicación): clave única
   UX_ReferenciasCobroEmitidas_ReferenciaMiembro (ReferenciaOperacion, IdMiembro) y
   FK_ReferenciaAnulada_Emision (ReferenciaOperacion, IdMiembro) en
   dbo.ReferenciasCobroAnuladas, más CK_ReferenciasCobroAnuladas_IdMiembroAlta
   (IdMiembro obligatorio y > 0). Un INSERT directo de rl_GymAppRuntime que atribuya
   a B una referencia emitida a A (o una referencia no emitida, o sin socio) falla
   con el error 547.
 - Anulaciones previas a la 007 (creadas por la 005): se completa su emisión con el
   mismo socio y operador de la anulación (backfill). Es seguro porque la referencia
   ya está anulada de forma definitiva (UNIQUE en ReferenciasCobroAnuladas): la
   emisión sintética no habilita ninguna anulación ni cobro nuevo. Las filas legadas
   con IdMiembro NULL o en conflicto con una emisión de otro socio no pueden
   vincularse; en ese caso las restricciones se crean WITH NOCHECK (solo exentan esas
   filas históricas: todo INSERT nuevo se valida igual) y se informa el número de filas.
 - Si el rol [rl_GymAppRuntime] ya existe, aplica automáticamente permisos
   append-only (GRANT SELECT, INSERT; DENY UPDATE, DELETE) sin requerir
   re-ejecutar Configure-SqlLeastPrivilege.sql.
 - Transaccional, idempotente (también sobre una 007 anterior sin estas restricciones)
   y conserva intactos los pagos y anulaciones previas.
 (Nota: la migración 006 queda reservada para asistencia/sesiones.)
================================================================================
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DbName SYSNAME = DB_NAME();

IF OBJECT_ID(N'dbo.Membresias', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Miembros', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Pagos', N'U') IS NULL
    OR OBJECT_ID(N'dbo.Operadores', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
BEGIN
    RAISERROR(N'ERROR: La base de datos [%s] no contiene las tablas requeridas (incluyendo dbo.ReferenciasCobroAnuladas de migración 005). Aplica primero las migraciones 001 a 005.', 16, 1, @DbName);
    RETURN;
END;

DECLARE @PagosAntes BIGINT;
DECLARE @TotalPagosAntes DECIMAL(18,2);
DECLARE @AnuladasAntes BIGINT;

SELECT @PagosAntes = COUNT_BIG(*), @TotalPagosAntes = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;
SELECT @AnuladasAntes = COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;

BEGIN TRY
    BEGIN TRANSACTION;

    -- 1. Registro append-only de titularidad de referencias emitidas antes del intento de cobro
    IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
    BEGIN
        EXEC sp_executesql N'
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
                CONSTRAINT CK_ReferenciasCobroEmitidas_Referencia CHECK (LEN(LTRIM(RTRIM(ReferenciaOperacion))) > 0),
                CONSTRAINT CK_ReferenciasCobroEmitidas_IdMiembro CHECK (IdMiembro > 0),
                CONSTRAINT CK_ReferenciasCobroEmitidas_Operador CHECK (LEN(LTRIM(RTRIM(OperadorUsuario))) > 0),
                CONSTRAINT FK_ReferenciaEmitida_Operador FOREIGN KEY (OperadorId)
                    REFERENCES dbo.Operadores(id) ON DELETE NO ACTION
            );
        ';
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.indexes
        WHERE name = N'IX_ReferenciasCobroEmitidas_IdMiembro'
          AND object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas')
    )
    BEGIN
        EXEC sp_executesql N'
            CREATE NONCLUSTERED INDEX IX_ReferenciasCobroEmitidas_IdMiembro
                ON dbo.ReferenciasCobroEmitidas (IdMiembro, FechaEmisionUtc DESC, id DESC);
        ';
    END;

    -- 2. Clave única (referencia + socio) para que las anulaciones referencien la emisión exacta
    IF NOT EXISTS (
        SELECT 1
        FROM sys.key_constraints
        WHERE name = N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro'
          AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas')
    )
    BEGIN
        EXEC sp_executesql N'
            ALTER TABLE dbo.ReferenciasCobroEmitidas
                ADD CONSTRAINT UX_ReferenciasCobroEmitidas_ReferenciaMiembro UNIQUE (ReferenciaOperacion, IdMiembro);
        ';
    END;

    -- 3. Backfill: emisión de las anulaciones creadas por la 005 antes de la 007 (mismo socio y operador).
    --    La referencia ya está anulada definitivamente, así que esta emisión no abre ninguna anulación ni cobro nuevo.
    DECLARE @EmisionesCompletadas INT = 0;
    EXEC sp_executesql N'
        INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario, FechaEmisionUtc)
        SELECT a.ReferenciaOperacion, a.IdMiembro, a.OperadorId, a.OperadorUsuario, a.FechaAnulacionUtc
        FROM dbo.ReferenciasCobroAnuladas AS a
        WHERE a.IdMiembro IS NOT NULL
          AND a.IdMiembro > 0
          AND NOT EXISTS (
              SELECT 1 FROM dbo.ReferenciasCobroEmitidas AS e WITH (UPDLOCK, HOLDLOCK)
              WHERE e.ReferenciaOperacion = a.ReferenciaOperacion
          );
        SET @Filas = @@ROWCOUNT;',
        N'@Filas INT OUTPUT',
        @Filas = @EmisionesCompletadas OUTPUT;

    -- 4. Restricciones en servidor sobre dbo.ReferenciasCobroAnuladas: socio obligatorio y vínculo con su emisión.
    --    Las filas históricas que no pueden vincularse (IdMiembro NULL o emisión de otro socio) quedan exentas
    --    creando la restricción WITH NOCHECK; cualquier INSERT nuevo se valida igualmente (error 547).
    DECLARE @AnuladasSinSocio INT;
    DECLARE @AnuladasSinEmision INT;
    EXEC sp_executesql N'
        SELECT @SinSocio = COUNT(*) FROM dbo.ReferenciasCobroAnuladas WHERE IdMiembro IS NULL OR IdMiembro <= 0;
        SELECT @SinEmision = COUNT(*)
        FROM dbo.ReferenciasCobroAnuladas AS a
        WHERE a.IdMiembro IS NOT NULL
          AND NOT EXISTS (
              SELECT 1 FROM dbo.ReferenciasCobroEmitidas AS e
              WHERE e.ReferenciaOperacion = a.ReferenciaOperacion AND e.IdMiembro = a.IdMiembro
          );',
        N'@SinSocio INT OUTPUT, @SinEmision INT OUTPUT',
        @SinSocio = @AnuladasSinSocio OUTPUT,
        @SinEmision = @AnuladasSinEmision OUTPUT;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta'
          AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas')
    )
    BEGIN
        IF @AnuladasSinSocio = 0
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH CHECK
                ADD CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta CHECK (IdMiembro IS NOT NULL AND IdMiembro > 0);';
        ELSE
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH NOCHECK
                ADD CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta CHECK (IdMiembro IS NOT NULL AND IdMiembro > 0);';
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM sys.foreign_keys
        WHERE name = N'FK_ReferenciaAnulada_Emision'
          AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas')
    )
    BEGIN
        IF @AnuladasSinEmision = 0
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH CHECK
                ADD CONSTRAINT FK_ReferenciaAnulada_Emision FOREIGN KEY (ReferenciaOperacion, IdMiembro)
                    REFERENCES dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro)
                    ON DELETE NO ACTION ON UPDATE NO ACTION;';
        ELSE
            EXEC sp_executesql N'ALTER TABLE dbo.ReferenciasCobroAnuladas WITH NOCHECK
                ADD CONSTRAINT FK_ReferenciaAnulada_Emision FOREIGN KEY (ReferenciaOperacion, IdMiembro)
                    REFERENCES dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro)
                    ON DELETE NO ACTION ON UPDATE NO ACTION;';
    END;

    -- Una restricción deshabilitada no protege: fallar si alguien la desactivó (NOCHECK CONSTRAINT)
    IF EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND is_disabled = 1)
        OR EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 1)
    BEGIN
        THROW 50071, N'ERROR: FK_ReferenciaAnulada_Emision o CK_ReferenciasCobroAnuladas_IdMiembroAlta está deshabilitada. Reactívala (ALTER TABLE dbo.ReferenciasCobroAnuladas CHECK CONSTRAINT ...) y reintenta.', 1;
    END;

    -- 5. Si el rol de mínimos privilegios ya existe, conceder permisos append-only en dbo.ReferenciasCobroEmitidas
    --    y reafirmarlos en dbo.ReferenciasCobroAnuladas y dbo.Pagos
    IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
    BEGIN
        EXEC sp_executesql N'
            GRANT SELECT, INSERT ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.ReferenciasCobroEmitidas TO [rl_GymAppRuntime];
            GRANT SELECT, INSERT ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.ReferenciasCobroAnuladas TO [rl_GymAppRuntime];
            GRANT SELECT, INSERT ON dbo.Pagos TO [rl_GymAppRuntime];
            DENY UPDATE, DELETE ON dbo.Pagos TO [rl_GymAppRuntime];
        ';
    END;

    -- 6. Verificar conservación exacta de pagos y anulaciones previas
    DECLARE @PagosDespues BIGINT;
    DECLARE @TotalPagosDespues DECIMAL(18,2);
    DECLARE @AnuladasDespues BIGINT;

    SELECT @PagosDespues = COUNT_BIG(*), @TotalPagosDespues = ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;
    SELECT @AnuladasDespues = COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;

    IF @PagosAntes <> @PagosDespues
        OR @TotalPagosAntes <> @TotalPagosDespues
        OR @AnuladasAntes <> @AnuladasDespues
    BEGIN
        THROW 50070, N'ERROR: Inconsistencia detectada en conteos o totales tras la migración 007. Se revierte la transacción.', 1;
    END;

    COMMIT TRANSACTION;

    PRINT N'OK: Migración 007 (titularidad de referencias de cobro emitidas) aplicada correctamente en [' + @DbName + N'].';
    PRINT N'     Pagos=' + CAST(@PagosDespues AS NVARCHAR(20))
        + N', TotalPagos=' + CAST(@TotalPagosDespues AS NVARCHAR(30))
        + N', Anuladas=' + CAST(@AnuladasDespues AS NVARCHAR(20))
        + N', EmisionesCompletadas=' + CAST(@EmisionesCompletadas AS NVARCHAR(20));
    IF @AnuladasSinSocio > 0 OR @AnuladasSinEmision > 0
        PRINT N'AVISO: anulaciones históricas sin vínculo con su emisión (exentas, WITH NOCHECK): SinSocio='
            + CAST(@AnuladasSinSocio AS NVARCHAR(20)) + N', EmisionDeOtroSocio=' + CAST(@AnuladasSinEmision AS NVARCHAR(20))
            + N'. Toda anulación nueva se valida contra su emisión.';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
