using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// Persistencia SQL Server estrictamente append-only para dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral.
    /// Es internal para impedir consultas o inserciones eludiendo la autorización de Auditoria.
    /// No ejecuta UPDATE ni DELETE sobre ninguna tabla de auditoría.
    /// </summary>
    internal sealed class Auditoria_conexion : IRepositorioAuditoria
    {
        private readonly string connectionString;

        public Auditoria_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        public Auditoria_conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
        }

        public long Insertar(EventoAuditoria evento)
        {
            if (evento == null)
            {
                throw new ArgumentNullException(nameof(evento));
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                return InsertarInterno(conn, null, evento);
            }
        }

        /// <summary>
        /// Guarda un rechazo de acceso por huella (operación ACCESO_RECHAZO_HUELLA) solo si no existe ya otro del mismo socio
        /// (entidadId) y motivo dentro de los últimos <paramref name="ventanaSegundos"/> (contados hasta evento.FechaUtc).
        /// Un solo INSERT ... WHERE NOT EXISTS con UPDLOCK/HOLDLOCK: dos puestos que leen a la vez al mismo socio no duplican.
        /// La operación y la categoría van como literales para que el optimizador use el índice filtrado
        /// IX_AuditoriaOperaciones_RechazoHuella (migración 009) y el bloqueo quede en el rango de ese socio, no en la cola
        /// caliente de toda la auditoría. Devuelve true si insertó. Append-only: no ejecuta UPDATE ni DELETE.
        /// </summary>
        internal static bool InsertarRechazoHuellaSiNoHayReciente(SqlConnection conn, EventoAuditoria evento, int ventanaSegundos)
        {
            if (conn == null)
            {
                throw new ArgumentNullException(nameof(conn));
            }

            if (evento == null)
            {
                throw new ArgumentNullException(nameof(evento));
            }

            if (ventanaSegundos <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(ventanaSegundos), "La ventana de deduplicación debe ser mayor que cero.");
            }

            if (!evento.EntidadId.HasValue)
            {
                throw new ArgumentException("El rechazo por huella requiere el id del socio (EntidadId).", nameof(evento));
            }

            if (string.IsNullOrWhiteSpace(evento.Motivo))
            {
                throw new ArgumentException("El rechazo por huella requiere un motivo.", nameof(evento));
            }

            if (!string.Equals(evento.Operacion, OperacionAuditoria.AccesoRechazoHuella, StringComparison.Ordinal)
                || !string.Equals(evento.Categoria, CategoriaAuditoria.Acceso, StringComparison.Ordinal))
            {
                throw new ArgumentException("Solo se admite la operación ACCESO_RECHAZO_HUELLA de la categoría ACCESO.", nameof(evento));
            }

            const string query = @"
                INSERT INTO dbo.AuditoriaOperaciones
                    (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
                SELECT @FechaUtc, @OperadorId, @OperadorUsuario, @OperadorRol, @Categoria, @Operacion, @Entidad, @EntidadId, @Motivo, @Detalle, @Resultado, @Trimestre
                WHERE NOT EXISTS
                (
                    SELECT 1
                    FROM dbo.AuditoriaOperaciones WITH (UPDLOCK, HOLDLOCK)
                    WHERE operacion = N'ACCESO_RECHAZO_HUELLA'
                      AND categoria = N'ACCESO'
                      AND entidadId = @EntidadId
                      AND motivo = @Motivo
                      AND fechaUtc > DATEADD(SECOND, -@VentanaSegundos, @FechaUtc)
                )";

            using (SqlCommand cmd = new SqlCommand(query, conn))
            {
                cmd.CommandTimeout = 3;
                AgregarParametrosEvento(cmd, evento);
                cmd.Parameters.Add("@VentanaSegundos", SqlDbType.Int).Value = ventanaSegundos;

                return cmd.ExecuteNonQuery() > 0;
            }
        }

        // Enlace común de las 12 columnas de dbo.AuditoriaOperaciones (inserción normal y rechazo por huella deduplicado).
        private static void AgregarParametrosEvento(SqlCommand cmd, EventoAuditoria evento)
        {
            cmd.Parameters.Add("@FechaUtc", SqlDbType.DateTime2).Value = evento.FechaUtc;
            cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value =
                evento.OperadorId.HasValue ? (object)evento.OperadorId.Value : DBNull.Value;
            cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = evento.OperadorUsuario ?? "sistema";
            cmd.Parameters.Add("@OperadorRol", SqlDbType.NVarChar, 20).Value = evento.OperadorRol ?? RolOperador.Sistema;
            cmd.Parameters.Add("@Categoria", SqlDbType.NVarChar, 30).Value = evento.Categoria;
            cmd.Parameters.Add("@Operacion", SqlDbType.NVarChar, 60).Value = evento.Operacion;
            cmd.Parameters.Add("@Entidad", SqlDbType.NVarChar, 40).Value =
                string.IsNullOrWhiteSpace(evento.Entidad) ? (object)DBNull.Value : evento.Entidad;
            cmd.Parameters.Add("@EntidadId", SqlDbType.BigInt).Value =
                evento.EntidadId.HasValue ? (object)evento.EntidadId.Value : DBNull.Value;
            cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudMotivo).Value =
                string.IsNullOrWhiteSpace(evento.Motivo) ? (object)DBNull.Value : evento.Motivo;
            cmd.Parameters.Add("@Detalle", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudDetalle).Value =
                string.IsNullOrWhiteSpace(evento.Detalle) ? (object)DBNull.Value : evento.Detalle;
            cmd.Parameters.Add("@Resultado", SqlDbType.NVarChar, 20).Value = evento.Resultado ?? ResultadoAuditoria.Exitoso;
            cmd.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value =
                string.IsNullOrWhiteSpace(evento.Trimestre) ? Auditoria.CalcularTrimestre(evento.FechaUtc) : evento.Trimestre;
        }

        internal static long InsertarEnTransaccion(SqlConnection conn, SqlTransaction tx, EventoAuditoria evento)
        {
            if (conn == null)
            {
                throw new ArgumentNullException(nameof(conn));
            }

            if (tx == null)
            {
                throw new ArgumentNullException(nameof(tx));
            }

            if (evento == null)
            {
                throw new ArgumentNullException(nameof(evento));
            }

            return InsertarInterno(conn, tx, evento);
        }

        private static long InsertarInterno(SqlConnection conn, SqlTransaction tx, EventoAuditoria evento)
        {
            const string query = @"
                INSERT INTO dbo.AuditoriaOperaciones
                (
                    fechaUtc,
                    operadorId,
                    operadorUsuario,
                    operadorRol,
                    categoria,
                    operacion,
                    entidad,
                    entidadId,
                    motivo,
                    detalle,
                    resultado,
                    trimestre
                )
                OUTPUT INSERTED.id
                VALUES
                (
                    @FechaUtc,
                    @OperadorId,
                    @OperadorUsuario,
                    @OperadorRol,
                    @Categoria,
                    @Operacion,
                    @Entidad,
                    @EntidadId,
                    @Motivo,
                    @Detalle,
                    @Resultado,
                    @Trimestre
                )";

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                AgregarParametrosEvento(cmd, evento);

                object inserted = cmd.ExecuteScalar();
                return inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
            }
        }

        public List<EventoAuditoria> Consultar(
            DateTime? desdeUtc,
            DateTime? hastaUtc,
            string categoria,
            string trimestre,
            bool incluirArchivados,
            int limite)
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Consultar auditoría de operaciones");

            List<EventoAuditoria> eventos = new List<EventoAuditoria>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT TOP (@Limite)
                        o.id,
                        o.fechaUtc,
                        o.operadorId,
                        o.operadorUsuario,
                        o.operadorRol,
                        o.categoria,
                        o.operacion,
                        o.entidad,
                        o.entidadId,
                        o.motivo,
                        o.detalle,
                        o.resultado,
                        o.trimestre,
                        a.archivadoUtc,
                        a.archivadoPorOperadorId
                    FROM dbo.AuditoriaOperaciones AS o
                    OUTER APPLY (
                        SELECT TOP (1)
                            a.archivadoUtc,
                            a.archivadoPorOperadorId
                        FROM dbo.AuditoriaArchivoTrimestral AS a
                        WHERE a.trimestre = o.trimestre
                          AND o.id <= a.hastaAuditoriaId
                          AND o.operacion <> N'AUDITORIA_ARCHIVAR_TRIMESTRE'
                        ORDER BY a.hastaAuditoriaId ASC, a.id ASC
                    ) AS a
                    WHERE (@DesdeUtc IS NULL OR o.fechaUtc >= @DesdeUtc)
                      AND (@HastaUtc IS NULL OR o.fechaUtc < @HastaUtc)
                      AND (@Categoria IS NULL OR o.categoria = @Categoria)
                      AND (@Trimestre IS NULL OR o.trimestre = @Trimestre)
                      AND (
                          @IncluirArchivados = 1
                          OR (o.operacion <> N'AUDITORIA_ARCHIVAR_TRIMESTRE' AND a.archivadoUtc IS NULL)
                      )
                    ORDER BY o.fechaUtc DESC, o.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Limite", SqlDbType.Int).Value = limite;
                    cmd.Parameters.Add("@DesdeUtc", SqlDbType.DateTime2).Value =
                        desdeUtc.HasValue ? (object)desdeUtc.Value : DBNull.Value;
                    cmd.Parameters.Add("@HastaUtc", SqlDbType.DateTime2).Value =
                        hastaUtc.HasValue ? (object)hastaUtc.Value : DBNull.Value;
                    cmd.Parameters.Add("@Categoria", SqlDbType.NVarChar, 30).Value =
                        string.IsNullOrWhiteSpace(categoria) ? (object)DBNull.Value : categoria;
                    cmd.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value =
                        string.IsNullOrWhiteSpace(trimestre) ? (object)DBNull.Value : trimestre;
                    cmd.Parameters.Add("@IncluirArchivados", SqlDbType.Bit).Value = incluirArchivados;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            eventos.Add(new EventoAuditoria
                            {
                                Id = reader.GetInt64(0),
                                FechaUtc = DateTime.SpecifyKind(reader.GetDateTime(1), DateTimeKind.Utc),
                                OperadorId = reader.IsDBNull(2) ? (long?)null : reader.GetInt64(2),
                                OperadorUsuario = reader.GetString(3),
                                OperadorRol = reader.GetString(4),
                                Categoria = reader.GetString(5),
                                Operacion = reader.GetString(6),
                                Entidad = reader.IsDBNull(7) ? null : reader.GetString(7),
                                EntidadId = reader.IsDBNull(8) ? (long?)null : reader.GetInt64(8),
                                Motivo = reader.IsDBNull(9) ? null : reader.GetString(9),
                                Detalle = reader.IsDBNull(10) ? null : reader.GetString(10),
                                Resultado = reader.GetString(11),
                                Trimestre = reader.GetString(12),
                                ArchivadoUtc = reader.IsDBNull(13)
                                    ? (DateTime?)null
                                    : DateTime.SpecifyKind(reader.GetDateTime(13), DateTimeKind.Utc),
                                ArchivadoPorOperadorId = reader.IsDBNull(14) ? (long?)null : reader.GetInt64(14)
                            });
                        }
                    }
                }
            }

            return eventos;
        }

        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral()
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Consultar resumen trimestral de auditoría");

            List<ResumenTrimestreAuditoria> resumen = new List<ResumenTrimestreAuditoria>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        o.trimestre,
                        COUNT_BIG(*) AS totalEventos,
                        SUM(CASE WHEN a.archivadoUtc IS NULL THEN 1 ELSE 0 END) AS pendientesArchivo,
                        SUM(CASE WHEN a.archivadoUtc IS NOT NULL THEN 1 ELSE 0 END) AS archivados,
                        MAX(a.archivadoUtc) AS ultimaFechaArchivadoUtc
                    FROM dbo.AuditoriaOperaciones AS o
                    OUTER APPLY (
                        SELECT TOP (1)
                            a.archivadoUtc
                        FROM dbo.AuditoriaArchivoTrimestral AS a
                        WHERE a.trimestre = o.trimestre
                          AND o.id <= a.hastaAuditoriaId
                        ORDER BY a.hastaAuditoriaId ASC, a.id ASC
                    ) AS a
                    WHERE o.operacion <> N'AUDITORIA_ARCHIVAR_TRIMESTRE'
                    GROUP BY o.trimestre
                    ORDER BY o.trimestre DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        resumen.Add(new ResumenTrimestreAuditoria
                        {
                            Trimestre = reader.GetString(0),
                            TotalEventos = reader.GetInt64(1),
                            EventosPendientesArchivo = Convert.ToInt64(reader.GetValue(2)),
                            EventosArchivados = Convert.ToInt64(reader.GetValue(3)),
                            UltimaFechaArchivadoUtc = reader.IsDBNull(4)
                                ? (DateTime?)null
                                : DateTime.SpecifyKind(reader.GetDateTime(4), DateTimeKind.Utc)
                        });
                    }
                }
            }

            return resumen;
        }

        /// <summary>
        /// Inserta un corte inmutable en dbo.AuditoriaArchivoTrimestral por hastaAuditoriaId (MAX(id) del trimestre)
        /// y su evento de auditoría dentro de una misma transacción.
        /// Nunca marca como revisados eventos con id posterior al corte ni ejecuta UPDATE/DELETE sobre dbo.AuditoriaOperaciones.
        /// </summary>
        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo)
        {
            Autorizacion.Exigir(PermisoOperacion.ArchivarAuditoria, "Archivar trimestre de auditoría");
            if (eventoArchivo == null)
            {
                throw new ArgumentNullException(nameof(eventoArchivo), "El archivo trimestral exige evento de auditoría atómico.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    try
                    {
                        const string queryUltimoCorte = @"
                            SELECT ISNULL(MAX(hastaAuditoriaId), 0)
                            FROM dbo.AuditoriaArchivoTrimestral WITH (UPDLOCK, HOLDLOCK)
                            WHERE trimestre = @Trimestre";

                        long ultimoIdArchivado;
                        using (SqlCommand cmdCorte = new SqlCommand(queryUltimoCorte, conn, tx))
                        {
                            cmdCorte.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;
                            ultimoIdArchivado = Convert.ToInt64(cmdCorte.ExecuteScalar());
                        }

                        const string queryPendientes = @"
                            SELECT
                                COUNT_BIG(*) AS totalPendientes,
                                ISNULL(MAX(id), 0) AS maxIdPendiente
                            FROM dbo.AuditoriaOperaciones WITH (HOLDLOCK)
                            WHERE trimestre = @Trimestre
                              AND id > @UltimoIdArchivado
                              AND operacion <> N'AUDITORIA_ARCHIVAR_TRIMESTRE'";

                        long totalEventos = 0;
                        long maxIdPendiente = 0;
                        using (SqlCommand cmdPendientes = new SqlCommand(queryPendientes, conn, tx))
                        {
                            cmdPendientes.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;
                            cmdPendientes.Parameters.Add("@UltimoIdArchivado", SqlDbType.BigInt).Value = ultimoIdArchivado;
                            using (SqlDataReader reader = cmdPendientes.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    totalEventos = reader.GetInt64(0);
                                    maxIdPendiente = reader.GetInt64(1);
                                }
                            }
                        }

                        if (totalEventos <= 0 || maxIdPendiente <= ultimoIdArchivado)
                        {
                            tx.Rollback();
                            return 0;
                        }

                        const string queryInsertArchivo = @"
                            INSERT INTO dbo.AuditoriaArchivoTrimestral
                            (
                                trimestre,
                                archivadoUtc,
                                archivadoPorOperadorId,
                                hastaAuditoriaId,
                                totalEventosAlArchivar,
                                observacion
                            )
                            VALUES
                            (
                                @Trimestre,
                                @ArchivadoUtc,
                                @AdminId,
                                @HastaAuditoriaId,
                                @TotalEventos,
                                @Observacion
                            )";

                        using (SqlCommand cmdArchivo = new SqlCommand(queryInsertArchivo, conn, tx))
                        {
                            cmdArchivo.Parameters.Add("@Trimestre", SqlDbType.Char, 7).Value = trimestre;
                            cmdArchivo.Parameters.Add("@ArchivadoUtc", SqlDbType.DateTime2).Value = archivadoUtc;
                            cmdArchivo.Parameters.Add("@AdminId", SqlDbType.BigInt).Value = adminOperadorId;
                            cmdArchivo.Parameters.Add("@HastaAuditoriaId", SqlDbType.BigInt).Value = maxIdPendiente;
                            cmdArchivo.Parameters.Add("@TotalEventos", SqlDbType.BigInt).Value = totalEventos;
                            cmdArchivo.Parameters.Add("@Observacion", SqlDbType.NVarChar, 300).Value =
                                "Revisión y archivado trimestral sin borrado automático (corte por id)";
                            cmdArchivo.ExecuteNonQuery();
                        }

                        eventoArchivo.Detalle = AuditoriaSanitizador.Sanitizar(
                            "Trimestre=" + trimestre + "; EventosArchivados=" + totalEventos + "; HastaAuditoriaId=" + maxIdPendiente,
                            AuditoriaSanitizador.MaxLongitudDetalle);
                        InsertarInterno(conn, tx, eventoArchivo);

                        tx.Commit();
                        return totalEventos > int.MaxValue ? int.MaxValue : (int)totalEventos;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }
    }
}
