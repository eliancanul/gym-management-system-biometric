using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data.SqlClient;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Gym_System.Core
{
    public static class CategoriaAuditoria
    {
        public const string Cobro = "COBRO";
        public const string Plan = "PLAN";
        public const string Acceso = "ACCESO";
        public const string Operador = "OPERADOR";
        public const string Sesion = "SESION";
        public const string Socio = "SOCIO";
        public const string Autorizacion = "AUTORIZACION";
    }

    public static class OperacionAuditoria
    {
        public const string CobroPlan = "COBRO_PLAN";
        public const string CobroAnularReferencia = "COBRO_ANULAR_REFERENCIA";
        public const string CobroVisita = "COBRO_VISITA";
        public const string PlanCrear = "PLAN_CREAR";
        public const string PlanEditar = "PLAN_EDITAR";
        public const string PlanRetirar = "PLAN_RETIRAR";
        public const string AccesoExcepcion = "ACCESO_EXCEPCION";
        public const string AsistenciaManual = "ASISTENCIA_MANUAL";
        /// <summary>Rechazo de un socio identificado por huella (vencido, sin plan, pendiente de inicio); deduplicado por ventana.</summary>
        public const string AccesoRechazoHuella = "ACCESO_RECHAZO_HUELLA";
        public const string AsistenciaContingencia = "ASISTENCIA_CONTINGENCIA";
        public const string OperadorCrear = "OPERADOR_CREAR";
        public const string OperadorEditar = "OPERADOR_EDITAR";
        public const string OperadorRestablecerClave = "OPERADOR_RESTABLECER_CLAVE";
        public const string OperadorCambiarClave = "OPERADOR_CAMBIAR_CLAVE";
        public const string SesionLogin = "SESION_LOGIN";
        public const string SesionLogout = "SESION_LOGOUT";
        public const string SesionBloqueoInactividad = "SESION_BLOQUEO_INACTIVIDAD";
        public const string PermisoDenegado = "PERMISO_DENEGADO";
        public const string AuditoriaArchivarTrimestre = "AUDITORIA_ARCHIVAR_TRIMESTRE";
        public const string SocioCrear = "SOCIO_CREAR";
        public const string SocioEditar = "SOCIO_EDITAR";
        public const string SocioEliminar = "SOCIO_ELIMINAR";
        public const string SocioActualizarEstadosMasivo = "SOCIO_ACTUALIZAR_ESTADOS_MASIVO";
    }

    public static class ResultadoAuditoria
    {
        public const string Exitoso = "EXITOSO";
        public const string Denegado = "DENEGADO";
        public const string Error = "ERROR";
    }

    /// <summary>
    /// Registro inmutable de auditoría operativa (quién, cuándo, qué operación).
    /// Excluye plantillas biométricas, contraseñas y datos innecesarios.
    /// </summary>
    public sealed class EventoAuditoria
    {
        public long Id { get; set; }
        public DateTime FechaUtc { get; set; }
        public long? OperadorId { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorRol { get; set; }
        public string Categoria { get; set; }
        public string Operacion { get; set; }
        public string Entidad { get; set; }
        public long? EntidadId { get; set; }
        public string Motivo { get; set; }
        public string Detalle { get; set; }
        public string Resultado { get; set; }
        public string Trimestre { get; set; }
        public DateTime? ArchivadoUtc { get; set; }
        public long? ArchivadoPorOperadorId { get; set; }

        public string EstadoArchivo
        {
            get { return ArchivadoUtc.HasValue ? "Archivado" : "Activo"; }
        }
    }

    /// <summary>
    /// Resumen por trimestre calendario para la política de retención trimestral (append-only sin borrado ni UPDATE en auditoría).
    /// </summary>
    public sealed class ResumenTrimestreAuditoria
    {
        public string Trimestre { get; set; }
        public long TotalEventos { get; set; }
        public long EventosPendientesArchivo { get; set; }
        public long EventosArchivados { get; set; }
        public DateTime? UltimaFechaArchivadoUtc { get; set; }
    }

    /// <summary>
    /// Contrato interno de persistencia de auditoría estrictamente append-only (solo inserción y lectura; sin UPDATE ni DELETE).
    /// </summary>
    internal interface IRepositorioAuditoria
    {
        long Insertar(EventoAuditoria evento);

        List<EventoAuditoria> Consultar(
            DateTime? desdeUtc,
            DateTime? hastaUtc,
            string categoria,
            string trimestre,
            bool incluirArchivados,
            int limite);

        List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral();

        int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo);
    }

    /// <summary>
    /// Depura campos de texto de auditoría para garantizar que nunca se registren huellas biométricas,
    /// bloques base64 extensos ni credenciales.
    /// </summary>
    public static class AuditoriaSanitizador
    {
        public const int MaxLongitudMotivo = 300;
        public const int MaxLongitudDetalle = 500;

        private static readonly Regex PatronXmlBiometrico = new Regex(
            @"<\s*(?:Fmd|Fid|Template|Huella)\b[^>]*>[\s\S]*?</\s*(?:Fmd|Fid|Template|Huella)\s*>|<\s*(?:Fmd|Fid)\b[^>]*/>",
            RegexOptions.Compiled | RegexOptions.IgnoreCase);

        private static readonly Regex PatronBloqueBase64Largo = new Regex(
            @"[A-Za-z0-9+/=]{120,}",
            RegexOptions.Compiled);

        private static readonly Regex PatronSecretoTexto = new Regex(
            @"(?i)\b(clave(?:Hash|Sal)?|contrasena|contrase[nñ]a|pass(?:word)?|pwd|secret|token)\s*[:=]\s*[^\s;,]+",
            RegexOptions.Compiled);

        public static string Sanitizar(string texto, int maxLongitud)
        {
            if (string.IsNullOrWhiteSpace(texto))
            {
                return null;
            }

            string limpio = PatronXmlBiometrico.Replace(texto, "[OMITIDO_BIOMETRICO]");
            limpio = PatronSecretoTexto.Replace(limpio, "$1=[OMITIDO]");
            limpio = PatronBloqueBase64Largo.Replace(limpio, "[OMITIDO_BINARIO]");

            StringBuilder sb = new StringBuilder(limpio.Length);
            bool espacioPendiente = false;
            for (int i = 0; i < limpio.Length; i++)
            {
                char c = limpio[i];
                if (char.IsControl(c) || char.IsWhiteSpace(c))
                {
                    if (sb.Length > 0)
                    {
                        espacioPendiente = true;
                    }
                    continue;
                }

                if (espacioPendiente)
                {
                    sb.Append(' ');
                    espacioPendiente = false;
                }

                sb.Append(c);
            }

            string resultado = sb.ToString().Trim();
            if (resultado.Length == 0)
            {
                return null;
            }

            if (resultado.Length > maxLongitud)
            {
                resultado = resultado.Substring(0, maxLongitud);
            }

            return resultado;
        }
    }

    /// <summary>
    /// Fachada de auditoría para todos los módulos de Core y UI.
    /// Registra quién, cuándo y qué operación se realizó, con soporte transaccional atómico y retención trimestral append-only.
    /// </summary>
    public static class Auditoria
    {
        private static readonly Regex PatronTrimestre = new Regex(
            @"^[0-9]{4}-Q[1-4]$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly object _sync = new object();
        private static IRepositorioAuditoria _repositorio;

        internal static void ConfigurarRepositorio(IRepositorioAuditoria repositorio)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            lock (_sync)
            {
                _repositorio = repositorio;
            }
        }

        internal static void RestablecerRepositorioPorDefecto()
        {
            lock (_sync)
            {
                _repositorio = null;
            }
        }

        internal static bool TieneRepositorioPersonalizado
        {
            get
            {
                lock (_sync)
                {
                    return _repositorio != null;
                }
            }
        }

        public static string CalcularTrimestre(DateTime fechaUtc)
        {
            int trimestre = ((fechaUtc.Month - 1) / 3) + 1;
            return string.Format(CultureInfo.InvariantCulture, "{0:0000}-Q{1}", fechaUtc.Year, trimestre);
        }

        public static bool EsTrimestreValido(string trimestre)
        {
            return !string.IsNullOrWhiteSpace(trimestre) && PatronTrimestre.IsMatch(trimestre.Trim());
        }

        /// <summary>
        /// Registra un evento de auditoría atribuido al operador autenticado actual.
        /// No permite que código externo suplante el actor de auditoría.
        /// </summary>
        public static EventoAuditoria Registrar(
            string categoria,
            string operacion,
            string entidad = null,
            long? entidadId = null,
            string motivo = null,
            string detalle = null,
            string resultado = ResultadoAuditoria.Exitoso,
            DateTime? fechaUtc = null)
        {
            OperadorAutenticado operador = SesionOperador.Actual;
            return RegistrarInterno(
                categoria,
                operacion,
                entidad,
                entidadId,
                motivo,
                detalle,
                resultado,
                fechaUtc,
                operador,
                usuarioSistemaFallback: null);
        }

        internal static EventoAuditoria ConstruirEvento(
            string categoria,
            string operacion,
            string entidad = null,
            long? entidadId = null,
            string motivo = null,
            string detalle = null,
            string resultado = ResultadoAuditoria.Exitoso,
            DateTime? fechaUtc = null,
            OperadorAutenticado operadorExplicito = null,
            string usuarioSistemaFallback = null,
            long? operadorIdFallback = null)
        {
            if (string.IsNullOrWhiteSpace(categoria))
            {
                throw new ArgumentException("La categoría de auditoría es obligatoria.", nameof(categoria));
            }

            if (string.IsNullOrWhiteSpace(operacion))
            {
                throw new ArgumentException("La operación de auditoría es obligatoria.", nameof(operacion));
            }

            string resultadoNormalizado = NormalizarResultado(resultado);
            DateTime marcaUtc = fechaUtc ?? SesionOperador.ObtenerAhoraUtc();
            if (marcaUtc.Kind == DateTimeKind.Local)
            {
                marcaUtc = marcaUtc.ToUniversalTime();
            }

            OperadorAutenticado operador = operadorExplicito ?? SesionOperador.Actual;
            long? operadorId = operador != null ? (long?)operador.Id : operadorIdFallback;
            string operadorUsuario = operador != null
                ? operador.Usuario
                : (string.IsNullOrWhiteSpace(usuarioSistemaFallback) ? "sistema" : AuditoriaSanitizador.Sanitizar(usuarioSistemaFallback, 50));
            string operadorRol = operador != null ? operador.Rol : RolOperador.Sistema;

            return new EventoAuditoria
            {
                FechaUtc = marcaUtc,
                OperadorId = operadorId,
                OperadorUsuario = string.IsNullOrWhiteSpace(operadorUsuario) ? "sistema" : operadorUsuario,
                OperadorRol = operadorRol,
                Categoria = categoria.Trim().ToUpperInvariant(),
                Operacion = operacion.Trim().ToUpperInvariant(),
                Entidad = string.IsNullOrWhiteSpace(entidad) ? null : AuditoriaSanitizador.Sanitizar(entidad, 40),
                EntidadId = entidadId,
                Motivo = AuditoriaSanitizador.Sanitizar(motivo, AuditoriaSanitizador.MaxLongitudMotivo),
                Detalle = AuditoriaSanitizador.Sanitizar(detalle, AuditoriaSanitizador.MaxLongitudDetalle),
                Resultado = resultadoNormalizado,
                Trimestre = CalcularTrimestre(marcaUtc)
            };
        }

        internal static EventoAuditoria RegistrarInterno(
            string categoria,
            string operacion,
            string entidad = null,
            long? entidadId = null,
            string motivo = null,
            string detalle = null,
            string resultado = ResultadoAuditoria.Exitoso,
            DateTime? fechaUtc = null,
            OperadorAutenticado operadorExplicito = null,
            string usuarioSistemaFallback = null,
            long? operadorIdFallback = null)
        {
            EventoAuditoria evento = ConstruirEvento(
                categoria,
                operacion,
                entidad,
                entidadId,
                motivo,
                detalle,
                resultado,
                fechaUtc,
                operadorExplicito,
                usuarioSistemaFallback,
                operadorIdFallback);

            IRepositorioAuditoria repo = ResolverRepositorio(obligatorio: true);
            evento.Id = repo.Insertar(evento);
            return evento;
        }

        /// <summary>
        /// Persiste el evento de auditoría dentro de la misma conexión y transacción SQL de la operación de negocio.
        /// Garantiza atomicidad total: si falla la auditoría, se revierte también la operación de negocio.
        /// </summary>
        internal static long RegistrarEnTransaccion(SqlConnection conn, SqlTransaction tx, EventoAuditoria evento)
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

            long id = Auditoria_conexion.InsertarEnTransaccion(conn, tx, evento);
            evento.Id = id;
            return id;
        }

        public static List<EventoAuditoria> Consultar(
            DateTime? desdeUtc = null,
            DateTime? hastaUtc = null,
            string categoria = null,
            string trimestre = null,
            bool incluirArchivados = true,
            int limite = 500)
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Consultar auditoría de operaciones");

            if (!string.IsNullOrWhiteSpace(trimestre) && !EsTrimestreValido(trimestre))
            {
                throw new ArgumentException("Formato de trimestre inválido. Usa YYYY-Q1..Q4.", nameof(trimestre));
            }

            if (limite <= 0 || limite > 5000)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El límite debe estar entre 1 y 5000.");
            }

            IRepositorioAuditoria repo = ResolverRepositorio(obligatorio: true);
            return repo.Consultar(
                desdeUtc,
                hastaUtc,
                string.IsNullOrWhiteSpace(categoria) ? null : categoria.Trim().ToUpperInvariant(),
                string.IsNullOrWhiteSpace(trimestre) ? null : trimestre.Trim().ToUpperInvariant(),
                incluirArchivados,
                limite);
        }

        public static List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral()
        {
            Autorizacion.Exigir(PermisoOperacion.VerAuditoria, "Consultar resumen trimestral de auditoría");
            IRepositorioAuditoria repo = ResolverRepositorio(obligatorio: true);
            return repo.ObtenerResumenTrimestral();
        }

        /// <summary>
        /// Registra en dbo.AuditoriaArchivoTrimestral (append-only) un corte de revisión/archivado por trimestre
        /// hasta el último id (MAX(id)) registrado al momento de la revisión, SIN marcar como revisados eventos
        /// con id posterior del mismo trimestre ni actualizar/eliminar registros de dbo.AuditoriaOperaciones.
        /// </summary>
        public static int ArchivarTrimestre(string trimestre, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.ArchivarAuditoria,
                "Archivar trimestre de auditoría");

            if (!EsTrimestreValido(trimestre))
            {
                throw new ArgumentException("Formato de trimestre inválido. Usa YYYY-Q1..Q4.", nameof(trimestre));
            }

            string trimestreNorm = trimestre.Trim().ToUpperInvariant();
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();
            if (marcaUtc.Kind == DateTimeKind.Local)
            {
                marcaUtc = marcaUtc.ToUniversalTime();
            }

            EventoAuditoria eventoArchivo = ConstruirEvento(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.AuditoriaArchivarTrimestre,
                entidad: "Auditoria",
                entidadId: null,
                motivo: "Revisión y archivado trimestral append-only sin borrado automático",
                detalle: "Trimestre=" + trimestreNorm,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);

            IRepositorioAuditoria repo = ResolverRepositorio(obligatorio: true);
            return repo.MarcarTrimestreArchivado(trimestreNorm, admin.Id, marcaUtc, eventoArchivo);
        }

        internal static void RegistrarIntentoDenegadoSeguro(
            PermisoOperacion permiso,
            string contextoOperacion,
            OperadorAutenticado operador)
        {
            try
            {
                IRepositorioAuditoria repo = ResolverRepositorio(obligatorio: false);
                if (repo == null)
                {
                    return;
                }

                DateTime ahoraUtc = SesionOperador.ObtenerAhoraUtc();
                string detalle = "Permiso=" + permiso +
                    (string.IsNullOrWhiteSpace(contextoOperacion) ? string.Empty : "; Contexto=" + contextoOperacion.Trim());

                EventoAuditoria evento = ConstruirEvento(
                    CategoriaAuditoria.Autorizacion,
                    OperacionAuditoria.PermisoDenegado,
                    entidad: "Permiso",
                    entidadId: (long)permiso,
                    motivo: null,
                    detalle: detalle,
                    resultado: ResultadoAuditoria.Denegado,
                    fechaUtc: ahoraUtc,
                    operadorExplicito: operador,
                    usuarioSistemaFallback: "anonimo");

                repo.Insertar(evento);
            }
            catch
            {
                // Nunca ocultar AutorizacionException por un fallo secundario de almacenamiento de auditoría.
            }
        }

        internal static void RegistrarBloqueoInactividadSeguro(OperadorAutenticado operador)
        {
            RegistrarBloqueoInactividadSeguro(operador, null);
        }

        // Misma operación de auditoría, pero con el motivo real del cierre (p. ej. sesión revocada en el servidor o tope
        // absoluto) cuando no fue una inactividad de 10 minutos. Sin motivo conserva el texto de inactividad.
        internal static void RegistrarBloqueoInactividadSeguro(OperadorAutenticado operador, string motivoReal)
        {
            bool porInactividad = string.IsNullOrWhiteSpace(motivoReal);
            try
            {
                IRepositorioAuditoria repo = ResolverRepositorio(obligatorio: false);
                if (repo == null || operador == null)
                {
                    return;
                }

                DateTime ahoraUtc = SesionOperador.ObtenerAhoraUtc();
                EventoAuditoria evento = ConstruirEvento(
                    CategoriaAuditoria.Sesion,
                    OperacionAuditoria.SesionBloqueoInactividad,
                    entidad: "Operador",
                    entidadId: operador.Id,
                    motivo: porInactividad
                        ? "Expiración automática detectada en Core tras 10 minutos de inactividad"
                        : motivoReal.Trim(),
                    detalle: porInactividad
                        ? "Sesión expirada por inactividad."
                        : "Sesión cerrada por el servidor o por tope de duración (no por inactividad).",
                    resultado: ResultadoAuditoria.Denegado,
                    fechaUtc: ahoraUtc,
                    operadorExplicito: operador);

                repo.Insertar(evento);
            }
            catch
            {
                // Nunca ocultar AutorizacionException por un fallo secundario de auditoría.
            }
        }

        private static string NormalizarResultado(string resultado)
        {
            if (string.IsNullOrWhiteSpace(resultado))
            {
                return ResultadoAuditoria.Exitoso;
            }

            string upper = resultado.Trim().ToUpperInvariant();
            if (upper == ResultadoAuditoria.Exitoso || upper == ResultadoAuditoria.Denegado || upper == ResultadoAuditoria.Error)
            {
                return upper;
            }

            throw new ArgumentException("Resultado de auditoría no válido: " + resultado, nameof(resultado));
        }

        private static IRepositorioAuditoria ResolverRepositorio(bool obligatorio)
        {
            lock (_sync)
            {
                if (_repositorio != null)
                {
                    return _repositorio;
                }
            }

            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings != null && !string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                return new Auditoria_conexion(settings.ConnectionString);
            }

            if (obligatorio)
            {
                throw new InvalidOperationException(
                    "No se encontró repositorio de auditoría ni cadena de conexión 'GymDbConnection'.");
            }

            return null;
        }
    }
}
