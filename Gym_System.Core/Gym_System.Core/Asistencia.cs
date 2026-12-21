using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Threading;
using System.Threading.Tasks;

namespace Gym_System.Core
{
    /// <summary>
    /// Estados posibles de la decisión de acceso que ve recepción.
    /// Solo <see cref="Admitir"/> permite el paso y registra asistencia.
    /// </summary>
    public enum EstadoDecisionAcceso
    {
        Admitir = 0,
        Vencido = 1,
        SinPlan = 2,
        PendienteInicio = 3,
        NoEncontrado = 4,
        DatosNoDisponibles = 5,

        /// <summary>La lectura no identificó a nadie (huella sin coincidencia o error del lector).</summary>
        NoIdentificado = 6
    }

    /// <summary>
    /// Cómo interpretar una hora declarada que se repite al atrasar el reloj (fin del horario de verano).
    /// </summary>
    public enum DesambiguacionHora
    {
        /// <summary>No se indicó: una hora ambigua se rechaza.</summary>
        NoIndicada = 0,

        /// <summary>Primera vez que el reloj marcó esa hora (antes de atrasarlo; horario de verano).</summary>
        PrimeraOcurrencia = 1,

        /// <summary>Segunda vez que el reloj marcó esa hora (después de atrasarlo; horario estándar).</summary>
        SegundaOcurrencia = 2
    }

    /// <summary>
    /// Origen de una entrada en dbo.Asistencias.
    /// </summary>
    public static class OrigenAsistencia
    {
        public const string Huella = "HUELLA";
        public const string Manual = "MANUAL";

        /// <summary>Carga posterior autorizada de la hoja de contingencia con la hora real declarada.</summary>
        public const string Contingencia = "CONTINGENCIA";
    }

    /// <summary>
    /// Datos vigentes del socio leídos de SQL Server en el momento del acceso (sin caché).
    /// </summary>
    public sealed class DatosSocioAcceso
    {
        public long IdMiembro { get; set; }
        public bool Existe { get; set; }
        public string Nombre { get; set; }
        public long? IdMembresia { get; set; }
        public string NombrePlan { get; set; }
        public DateTime? FechaInicio { get; set; }
        public DateTime? FechaFin { get; set; }
    }

    /// <summary>
    /// Decisión de acceso pura y determinista: dado el estado del socio y la fecha del servidor,
    /// indica si recepción puede admitir, por qué y qué hacer a continuación.
    /// No consulta SQL ni conserva estado; el repositorio la evalúa con datos leídos en la misma transacción.
    /// </summary>
    public sealed class DecisionAcceso
    {
        public EstadoDecisionAcceso Estado { get; private set; }
        public string Motivo { get; private set; }
        public string AccionSugerida { get; private set; }
        public long? IdMiembro { get; private set; }
        public string NombreSocio { get; private set; }
        public string NombrePlan { get; private set; }
        public DateTime? FechaFin { get; private set; }

        /// <summary>
        /// Detalle técnico (tipo y mensaje del error) solo para diagnóstico cuando los datos no están disponibles.
        /// </summary>
        public string DetalleTecnico { get; private set; }

        public bool PuedeAdmitir
        {
            get { return Estado == EstadoDecisionAcceso.Admitir; }
        }

        public string EtiquetaEstado
        {
            get { return ObtenerEtiqueta(Estado); }
        }

        private DecisionAcceso()
        {
        }

        public static string ObtenerEtiqueta(EstadoDecisionAcceso estado)
        {
            switch (estado)
            {
                case EstadoDecisionAcceso.Admitir: return "ADMITIR";
                case EstadoDecisionAcceso.Vencido: return "NO ADMITIR: plan vencido";
                case EstadoDecisionAcceso.SinPlan: return "NO ADMITIR: sin plan";
                case EstadoDecisionAcceso.PendienteInicio: return "NO ADMITIR: plan aún no inicia";
                case EstadoDecisionAcceso.NoEncontrado: return "NO ADMITIR: socio no encontrado";
                case EstadoDecisionAcceso.DatosNoDisponibles: return "NO ADMITIR: datos no disponibles";
                case EstadoDecisionAcceso.NoIdentificado: return "NO ADMITIR: no identificado";
                default: return "NO ADMITIR";
            }
        }

        /// <summary>
        /// Evalúa la regla de acceso. La vigencia se compara por día calendario del gimnasio
        /// (zona <c>ZonaHorariaGimnasio</c> o, si no se configura, la hora local del servidor SQL):
        /// un plan con fechaFin = hoy admite durante todo el día; fechaInicio posterior a hoy no admite.
        /// El campo <c>estado</c> de dbo.Miembros no se usa (lo recalcula un proceso masivo y puede estar desfasado);
        /// las fechas son la fuente de verdad.
        /// </summary>
        public static DecisionAcceso Evaluar(DatosSocioAcceso datos, DateTime fechaServidor)
        {
            if (datos == null)
            {
                throw new ArgumentNullException(nameof(datos));
            }

            DateTime hoy = fechaServidor.Date;
            DecisionAcceso decision = new DecisionAcceso
            {
                IdMiembro = datos.IdMiembro > 0 ? (long?)datos.IdMiembro : null,
                NombreSocio = datos.Existe ? datos.Nombre : null,
                NombrePlan = datos.Existe ? datos.NombrePlan : null,
                FechaFin = datos.Existe ? datos.FechaFin : null
            };

            if (!datos.Existe)
            {
                decision.Estado = EstadoDecisionAcceso.NoEncontrado;
                decision.Motivo = "El socio identificado ya no existe en la base de datos (dado de baja o eliminado).";
                decision.AccionSugerida = "No admitir. Verificar identidad; si corresponde, dar de alta al socio o cobrar un pase de día en Visitas.";
                return decision;
            }

            // Sin plan asignado nunca admite, aunque quede una fechaFin residual (p. ej. plan desasignado).
            if (!datos.IdMembresia.HasValue || !datos.FechaFin.HasValue)
            {
                decision.Estado = EstadoDecisionAcceso.SinPlan;
                decision.Motivo = datos.IdMembresia.HasValue
                    ? "El socio tiene un plan asignado pero sin vigencia registrada."
                    : "El socio no tiene un plan asignado.";
                decision.AccionSugerida = "No admitir. Ofrecer un plan en Pagos o cobrar un pase de día en Visitas.";
                return decision;
            }

            if (datos.FechaInicio.HasValue && datos.FechaInicio.Value.Date > hoy)
            {
                decision.Estado = EstadoDecisionAcceso.PendienteInicio;
                decision.Motivo = "El plan inicia el " + Fecha(datos.FechaInicio.Value) + ".";
                decision.AccionSugerida = "No admitir hasta la fecha de inicio. Si procede, cobrar un pase de día en Visitas.";
                return decision;
            }

            if (datos.FechaFin.Value.Date < hoy)
            {
                decision.Estado = EstadoDecisionAcceso.Vencido;
                decision.Motivo = "El plan venció el " + Fecha(datos.FechaFin.Value) + ".";
                decision.AccionSugerida = "No admitir. Cobrar la renovación en Pagos y volver a pasar la huella; si procede una excepción, registrarla con motivo.";
                return decision;
            }

            decision.Estado = EstadoDecisionAcceso.Admitir;
            decision.Motivo = "Plan vigente hasta el " + Fecha(datos.FechaFin.Value) + ".";
            decision.AccionSugerida = "Permitir el paso.";
            return decision;
        }

        /// <summary>
        /// Decisión de seguridad cuando SQL Server no responde o la lectura falla: nunca admite automáticamente.
        /// </summary>
        public static DecisionAcceso CrearDatosNoDisponibles(long? idMiembro, Exception error)
        {
            string detalle = error == null
                ? null
                : AuditoriaSanitizador.Sanitizar(error.GetType().Name + ": " + error.Message, AuditoriaSanitizador.MaxLongitudDetalle);

            return new DecisionAcceso
            {
                Estado = EstadoDecisionAcceso.DatosNoDisponibles,
                IdMiembro = idMiembro.HasValue && idMiembro.Value > 0 ? idMiembro : null,
                Motivo = "No se pudo consultar la base de datos para verificar la vigencia.",
                AccionSugerida = "No admitir automáticamente. Aplicar la contingencia: registro manual en papel (Docs/OPERATIONS.md) y avisar al responsable.",
                DetalleTecnico = detalle
            };
        }

        /// <summary>
        /// Lectura que no identificó a nadie. Invalida cualquier decisión pendiente de una persona anterior.
        /// </summary>
        public static DecisionAcceso CrearNoIdentificado(string motivoLectura)
        {
            string detalle = AuditoriaSanitizador.Sanitizar(motivoLectura, AuditoriaSanitizador.MaxLongitudDetalle);
            return new DecisionAcceso
            {
                Estado = EstadoDecisionAcceso.NoIdentificado,
                Motivo = "Huella no reconocida" + (string.IsNullOrWhiteSpace(detalle) ? "." : ": " + detalle),
                AccionSugerida = "No admitir. Pedir que vuelva a colocar el dedo limpio y centrado; si persiste, usar la entrada manual con el ID del socio tras verificar su identidad.",
                DetalleTecnico = detalle
            };
        }

        /// <summary>
        /// Carga histórica: el plan actual no cubre la fecha de la hoja, pero el historial de pagos sí
        /// (p. ej. el socio renovó después de la entrada y su fechaInicio actual es posterior).
        /// </summary>
        public static DecisionAcceso CrearVigenteSegunHistorial(DatosSocioAcceso datos, DateTime fechaDeclarada, DateTime inicioPeriodo, DateTime finPeriodo)
        {
            if (datos == null)
            {
                throw new ArgumentNullException(nameof(datos));
            }

            return new DecisionAcceso
            {
                Estado = EstadoDecisionAcceso.Admitir,
                IdMiembro = datos.IdMiembro > 0 ? (long?)datos.IdMiembro : null,
                NombreSocio = datos.Nombre,
                NombrePlan = datos.NombrePlan,
                FechaFin = finPeriodo,
                Motivo = "El " + Fecha(fechaDeclarada) + " tenía un plan vigente según el historial de pagos (" + Fecha(inicioPeriodo) + " a " + Fecha(finPeriodo) + ").",
                AccionSugerida = "Entrada histórica: no es una orden de admisión actual."
            };
        }

        private static string Fecha(DateTime valor)
        {
            return valor.ToString("dd/MM/yyyy", CultureInfo.InvariantCulture);
        }
    }

    /// <summary>
    /// Ordena las solicitudes de acceso de un puesto: cada lectura (huella o manual) recibe un número creciente
    /// y solo la última puede publicar su resultado en pantalla. Un resultado lento de una persona anterior
    /// se descarta para no pintar su decisión sobre la de la persona que está ahora en recepción.
    /// (El registro en servidor de la solicitud descartada se conserva; solo se evita mostrarlo.)
    /// </summary>
    public sealed class CoordinadorSolicitudesAcceso
    {
        private long _ultima;

        /// <summary>Registra una solicitud nueva e invalida las anteriores.</summary>
        public long Iniciar()
        {
            return Interlocked.Increment(ref _ultima);
        }

        public bool EsVigente(long solicitud)
        {
            return Interlocked.Read(ref _ultima) == solicitud;
        }

        /// <summary>
        /// Ejecuta <paramref name="publicar"/> solo si <paramref name="solicitud"/> sigue siendo la última.
        /// Devuelve false si el resultado quedó obsoleto y se descartó.
        /// </summary>
        public bool PublicarSiVigente(long solicitud, Action publicar)
        {
            if (publicar == null)
            {
                throw new ArgumentNullException(nameof(publicar));
            }

            if (!EsVigente(solicitud))
            {
                return false;
            }

            publicar();
            return true;
        }
    }

    /// <summary>
    /// Resultado de evaluar un acceso e intentar registrar la asistencia.
    /// </summary>
    public sealed class ResultadoAcceso
    {
        public DecisionAcceso Decision { get; set; }
        public string Origen { get; set; }

        /// <summary>Se insertó una entrada nueva en dbo.Asistencias.</summary>
        public bool AsistenciaRegistrada { get; set; }

        /// <summary>Ya existía una entrada del socio dentro de la ventana anti-duplicado; no se creó otra.</summary>
        public bool YaRegistradaEnVentana { get; set; }

        /// <summary>Entrada nueva o la existente dentro de la ventana.</summary>
        public long? AsistenciaId { get; set; }

        /// <summary>Fecha y hora local del gimnasio de la entrada (nueva o existente; en contingencia, la hora de la hoja).</summary>
        public DateTime? FechaHoraServidor { get; set; }

        /// <summary>
        /// Solo contingencia: la entrada se registró pero ni el plan actual ni el historial de pagos confirman la vigencia
        /// en la fecha de la hoja; queda marcada «a revisar» en dbo.Asistencias y en la auditoría.
        /// </summary>
        public bool RequiereRevision { get; set; }

        public static ResultadoAcceso NoDisponible(long? idMiembro, string origen, Exception error)
        {
            return new ResultadoAcceso
            {
                Decision = DecisionAcceso.CrearDatosNoDisponibles(idMiembro, error),
                Origen = origen
            };
        }
    }

    /// <summary>
    /// Texto neutro para el resultado de una carga histórica (hoja de contingencia). Nunca muestra una orden de
    /// admisión actual («ADMITIR» / «Permitir el paso»): la persona ya no está en recepción.
    /// </summary>
    public sealed class PresentacionCargaHistorica
    {
        public string Titulo { get; private set; }
        public string Detalle { get; private set; }

        /// <summary>true si la línea NO quedó registrada (fallo de datos o regla) y hay que actuar.</summary>
        public bool RequiereAccion { get; private set; }

        public static PresentacionCargaHistorica Describir(ResultadoAcceso resultado)
        {
            if (resultado == null || resultado.Decision == null)
            {
                return new PresentacionCargaHistorica { Titulo = "Entrada histórica no registrada", Detalle = "Sin resultado.", RequiereAccion = true };
            }

            DecisionAcceso d = resultado.Decision;
            string hora = resultado.FechaHoraServidor.HasValue
                ? resultado.FechaHoraServidor.Value.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture)
                : null;

            if (d.Estado == EstadoDecisionAcceso.DatosNoDisponibles)
            {
                return new PresentacionCargaHistorica
                {
                    Titulo = "Entrada histórica no cargada: datos no disponibles",
                    Detalle = "No se pudo consultar la base de datos. Conserva la hoja y reintenta más tarde.",
                    RequiereAccion = true
                };
            }

            if (resultado.AsistenciaRegistrada && resultado.RequiereRevision)
            {
                return new PresentacionCargaHistorica
                {
                    Titulo = "Entrada histórica registrada (a revisar)",
                    Detalle = "Hora de la hoja: " + hora + ". El sistema no pudo confirmar la vigencia en esa fecha (" + d.Motivo + "). Concíliala con el responsable antes de destruir la hoja.",
                    RequiereAccion = false
                };
            }

            if (resultado.AsistenciaRegistrada)
            {
                return new PresentacionCargaHistorica
                {
                    Titulo = "Entrada histórica registrada",
                    Detalle = "Hora de la hoja: " + hora + ". " + d.Motivo,
                    RequiereAccion = false
                };
            }

            if (resultado.YaRegistradaEnVentana)
            {
                return new PresentacionCargaHistorica
                {
                    Titulo = "Entrada histórica ya registrada (no se duplica)",
                    Detalle = "Ya existe una entrada del socio a las " + hora + ", dentro de la ventana anti-duplicado.",
                    RequiereAccion = false
                };
            }

            return new PresentacionCargaHistorica
            {
                Titulo = "Entrada histórica no registrada",
                Detalle = d.Motivo + " Registra una excepción de acceso que cite la hoja y la línea.",
                RequiereAccion = true
            };
        }
    }

    /// <summary>Pago con instantánea histórica del plan (dbo.Pagos desde la migración 003/005/006).</summary>
    public sealed class PagoVigenciaHistorico
    {
        /// <summary>dbo.Pagos.id (IDENTITY): orden real en que el cobro se aplicó al socio.</summary>
        public long Id { get; set; }
        public DateTime Fecha { get; set; }
        public int Duracion { get; set; }
        public string UnidadDuracion { get; set; }

        /// <summary>
        /// Indica si este pago realmente extendió la vigencia del socio:
        /// true = cobro aplicado (RegistrarPago/RegistrarPagoIdempotente);
        /// false = asiento solo histórico (RegistrarPagoHistorial) que nunca aplicó vigencia y se excluye;
        /// null = fila legada anterior a 005/006 de origen indeterminado (marca la evaluación «a revisar»).
        /// </summary>
        public bool? AplicaVigencia { get; set; } = true;

        /// <summary>Inicio de vigencia real registrado por la migración 005, si existe.</summary>
        public DateTime? VigenciaInicioHistorico { get; set; }

        /// <summary>Fin de vigencia real registrado por la migración 005, si existe.</summary>
        public DateTime? VigenciaFinHistorico { get; set; }
    }

    /// <summary>Resultado de reconstruir la vigencia histórica para una fecha.</summary>
    public enum ResultadoVigenciaHistorica
    {
        /// <summary>Ningún periodo reconstruido cubre la fecha.</summary>
        NoCubre = 0,

        /// <summary>Un periodo reconstruido en el orden real de aplicación cubre la fecha.</summary>
        Cubre = 1,

        /// <summary>
        /// El orden de aplicación (id) no coincide con el de las fechas de pago, o existen pagos históricos
        /// legados de origen indeterminado (no se puede distinguir si aplicaron vigencia o fueron asientos de
        /// RegistrarPagoHistorial). La vigencia aplicada no se puede confirmar con certeza; la entrada queda «a revisar».
        /// </summary>
        Inconsistente = 2
    }

    /// <summary>
    /// Reconstruye los periodos de vigencia de un socio a partir de su historial de pagos EN EL ORDEN REAL DE APLICACIÓN
    /// (id de dbo.Pagos), con la misma regla de <see cref="VigenciaCalculador"/> que aplicó el cobro.
    /// Excluye los asientos de <c>RegistrarPagoHistorial</c> (<see cref="PagoVigenciaHistorico.AplicaVigencia"/> == false)
    /// que nunca extendieron vigencia; si hay filas legadas de origen indeterminado (<c>null</c>) o pagos fuera de orden,
    /// devuelve <see cref="ResultadoVigenciaHistorica.Inconsistente"/> para dejar la entrada «a revisar».
    /// </summary>
    public static class VigenciaHistorica
    {
        public static bool CubreFecha(IEnumerable<PagoVigenciaHistorico> pagos, DateTime fecha, out DateTime inicioPeriodo, out DateTime finPeriodo)
        {
            return Evaluar(pagos, fecha, out inicioPeriodo, out finPeriodo) == ResultadoVigenciaHistorica.Cubre;
        }

        public static ResultadoVigenciaHistorica Evaluar(IEnumerable<PagoVigenciaHistorico> pagos, DateTime fecha, out DateTime inicioPeriodo, out DateTime finPeriodo)
        {
            inicioPeriodo = DateTime.MinValue;
            finPeriodo = DateTime.MinValue;
            if (pagos == null)
            {
                return ResultadoVigenciaHistorica.NoCubre;
            }

            List<PagoVigenciaHistorico> ordenados = new List<PagoVigenciaHistorico>();
            bool hayOrigenIndeterminado = false;
            foreach (PagoVigenciaHistorico p in pagos)
            {
                if (p == null || p.Duracion <= 0 || string.IsNullOrWhiteSpace(p.UnidadDuracion))
                {
                    continue;
                }

                // Asientos solo históricos (RegistrarPagoHistorial): nunca extendieron vigencia -> excluir siempre.
                if (p.AplicaVigencia == false)
                {
                    continue;
                }

                if (p.AplicaVigencia == null)
                {
                    hayOrigenIndeterminado = true;
                    continue;
                }

                ordenados.Add(p);
            }

            // Orden de aplicación: id (IDENTITY). Pagos sin id (0) conservan el orden por fecha entre sí.
            ordenados.Sort((a, b) =>
            {
                int c = a.Id.CompareTo(b.Id);
                return c != 0 ? c : a.Fecha.CompareTo(b.Fecha);
            });

            for (int i = 1; i < ordenados.Count; i++)
            {
                if (ordenados[i].Fecha < ordenados[i - 1].Fecha)
                {
                    return ResultadoVigenciaHistorica.Inconsistente;
                }
            }

            if (hayOrigenIndeterminado)
            {
                // Si hay pagos legados de origen indeterminado (pre-005/006), solo se puede confirmar la fecha
                // cuando un pago confirmado con vigencia exacta registrada (005) la cubre directamente.
                foreach (PagoVigenciaHistorico p in ordenados)
                {
                    if (p.VigenciaInicioHistorico.HasValue && p.VigenciaFinHistorico.HasValue &&
                        p.VigenciaInicioHistorico.Value.Date <= fecha.Date &&
                        fecha.Date <= p.VigenciaFinHistorico.Value.Date)
                    {
                        inicioPeriodo = p.VigenciaInicioHistorico.Value;
                        finPeriodo = p.VigenciaFinHistorico.Value;
                        return ResultadoVigenciaHistorica.Cubre;
                    }
                }

                return ResultadoVigenciaHistorica.Inconsistente;
            }

            DateTime? inicio = null;
            DateTime? fin = null;
            foreach (PagoVigenciaHistorico p in ordenados)
            {
                DateTime periodoInicio;
                DateTime periodoFin;
                if (p.VigenciaInicioHistorico.HasValue && p.VigenciaFinHistorico.HasValue)
                {
                    periodoInicio = p.VigenciaInicioHistorico.Value;
                    periodoFin = p.VigenciaFinHistorico.Value;
                }
                else
                {
                    var periodo = VigenciaCalculador.CalcularVigencia(inicio, fin, p.Fecha, p.Duracion, p.UnidadDuracion);
                    periodoInicio = periodo.FechaInicio;
                    periodoFin = periodo.FechaFin;
                }

                inicio = periodoInicio;
                fin = periodoFin;
                if (periodoInicio.Date <= fecha.Date && fecha.Date <= periodoFin.Date)
                {
                    inicioPeriodo = periodoInicio;
                    finPeriodo = periodoFin;
                    return ResultadoVigenciaHistorica.Cubre;
                }
            }

            return ResultadoVigenciaHistorica.NoCubre;
        }
    }

    internal sealed class SolicitudAsistencia
    {
        public long IdMiembro { get; set; }
        public string Origen { get; set; }
        public OperadorAutenticado Operador { get; set; }
        public string Motivo { get; set; }
        public int VentanaSegundos { get; set; }

        /// <summary>Zona horaria que define el día del gimnasio; null = hora local del servidor SQL.</summary>
        public TimeZoneInfo ZonaHoraria { get; set; }

        /// <summary>Solo contingencia: hora real (local del gimnasio) anotada en la hoja.</summary>
        public DateTime? FechaHoraDeclarada { get; set; }
        public DateTime? InicioCaida { get; set; }
        public DateTime? FinCaida { get; set; }

        /// <summary>Instantes UTC calculados con la regla de la zona del gimnasio en cada fecha (no el desfase actual).</summary>
        public DateTime? FechaUtcDeclarada { get; set; }
        public DateTime? InicioCaidaUtc { get; set; }
        public DateTime? FinCaidaUtc { get; set; }
    }

    internal interface IRepositorioAsistencia
    {
        ResultadoAcceso EvaluarYRegistrar(SolicitudAsistencia solicitud);
    }

    /// <summary>
    /// Persistencia SQL Server de dbo.Asistencias. En una sola transacción:
    /// 1) lee el socio con UPDLOCK/HOLDLOCK (serializa accesos concurrentes del mismo socio) y la hora del servidor,
    /// 2) evalúa <see cref="DecisionAcceso"/>,
    /// 3) si admite, busca una entrada dentro de la ventana anti-duplicado (UPDLOCK/HOLDLOCK) y solo inserta si no hay,
    /// 4) en el flujo manual y en la carga de contingencia, registra la auditoría en la misma transacción.
    /// Es internal para exigir el paso por <see cref="ServicioAsistencia"/> (permiso + validación).
    /// </summary>
    internal sealed class Asistencia_conexion : IRepositorioAsistencia
    {
        /// <summary>
        /// Ventana de deduplicación de rechazos por huella: el mismo socio con el mismo motivo (EstadoDecisionAcceso)
        /// dentro de estos segundos deja un solo registro en dbo.AuditoriaOperaciones.
        /// </summary>
        internal const int VentanaRechazoHuellaSegundos = 60;

        /// <summary>Tope de ConnectTimeout y de CommandTimeout (segundos) de la escritura en segundo plano del rechazo por huella.</summary>
        internal const int TimeoutRechazoHuellaSegundos = 3;

        private const int MaxReintentosInterbloqueo = 3;
        private const int SqlErrorInterbloqueo = 1205;

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;
        private Action<Action> planificadorRechazoHuella = tarea => Task.Run(tarea);

        /// <summary>
        /// Seam de pruebas: cómo se lanza la escritura del rechazo por huella. Por defecto va al grupo de hilos
        /// (<c>Task.Run</c>) y <c>RegistrarPorHuella</c> no la espera. Una prueba puede retener la tarea para comprobar que
        /// la decisión ya volvió sin fila, o ejecutarla en línea para esperar de forma determinista. Null restablece el valor por defecto.
        /// </summary>
        internal Action<Action> PlanificadorRechazoHuella
        {
            get { return planificadorRechazoHuella; }
            set { planificadorRechazoHuella = value ?? (tarea => Task.Run(tarea)); }
        }

        public Asistencia_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        public Asistencia_conexion(string customConnectionString)
            : this(customConnectionString, null)
        {
        }

        /// <summary>
        /// Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir cada conexión
        /// (p. ej. EXECUTE AS USER para validar el rol de mínimos privilegios en LocalDB).
        /// </summary>
        internal Asistencia_conexion(string customConnectionString, Action<SqlConnection> alAbrir)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        public ResultadoAcceso EvaluarYRegistrar(SolicitudAsistencia solicitud)
        {
            if (solicitud == null)
            {
                throw new ArgumentNullException(nameof(solicitud));
            }

            int intento = 0;
            while (true)
            {
                intento++;
                try
                {
                    return EvaluarYRegistrarUnaVez(solicitud);
                }
                catch (SqlException ex) when (ex.Number == SqlErrorInterbloqueo && intento < MaxReintentosInterbloqueo)
                {
                    // Víctima de interbloqueo: la transacción ya se revirtió; se reintenta completa.
                }
            }
        }

        private ResultadoAcceso EvaluarYRegistrarUnaVez(SolicitudAsistencia solicitud)
        {
            bool esContingencia = string.Equals(solicitud.Origen, OrigenAsistencia.Contingencia, StringComparison.Ordinal);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);

                ResultadoAcceso resultadoConfirmado = null;
                DateTime ahoraUtcConfirmado = DateTime.UtcNow;

                using (SqlTransaction tx = conn.BeginTransaction(IsolationLevel.ReadCommitted))
                {
                    try
                    {
                        DateTime ahoraServidorLocal;
                        DateTime ahoraUtc;
                        DatosSocioAcceso datos = LeerSocioBloqueado(conn, tx, solicitud.IdMiembro, out ahoraServidorLocal, out ahoraUtc);

                        ResultadoAcceso resultado = esContingencia
                            ? RegistrarContingencia(conn, tx, solicitud, datos, ahoraUtc)
                            : RegistrarEnVivo(conn, tx, solicitud, datos, ahoraServidorLocal, ahoraUtc);

                        tx.Commit();
                        resultadoConfirmado = resultado;
                        ahoraUtcConfirmado = ahoraUtc;
                    }
                    catch (SqlException ex) when (ex.Number == 50097 || ex.Number == 50078)
                    {
                        // El servidor no reconoce una sesión de administrador vigente para este puesto.
                        try { tx.Rollback(); } catch { }
                        throw new AutorizacionException(
                            ex.Message + " Cierra sesión y vuelve a entrar con una cuenta de administración.",
                            PermisoOperacion.CargarAsistenciaContingencia,
                            solicitud.Operador != null ? solicitud.Operador.Rol : string.Empty,
                            solicitud.Operador != null ? solicitud.Operador.Usuario : string.Empty);
                    }
                    catch (SqlException ex) when (ex.Number >= 50089 && ex.Number <= 50099)
                    {
                        // Validación del procedimiento almacenado de contingencia: error del dato, no caída de SQL.
                        try { tx.Rollback(); } catch { }
                        throw new ArgumentException(ex.Message, "fechaHoraReal", ex);
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }

                // La decisión ya está confirmada: el rechazo se lanza en segundo plano y no se espera, así que el panel
                // recibe el resultado sin depender de SQL. La escritura abre su propia conexión (la actual se cierra al salir).
                RegistrarRechazoHuellaSeguro(solicitud, resultadoConfirmado, ahoraUtcConfirmado);
                return resultadoConfirmado;
            }
        }

        /// <summary>
        /// Lanza en segundo plano el guardado del rechazo de un socio IDENTIFICADO por huella (Vencido, SinPlan o
        /// PendienteInicio). Se llama después del commit y no espera la escritura: la decisión ya está tomada y no depende
        /// de este paso; cualquier fallo se ignora (mismo criterio que los helpers *Seguro de Auditoria).
        /// No guarda los NoIdentificado, NoEncontrado ni fallos del lector: no llegan aquí con un socio identificado y rechazado.
        /// </summary>
        private void RegistrarRechazoHuellaSeguro(SolicitudAsistencia solicitud, ResultadoAcceso resultado, DateTime ahoraUtc)
        {
            try
            {
                if (solicitud == null || resultado == null || resultado.Decision == null
                    || !string.Equals(solicitud.Origen, OrigenAsistencia.Huella, StringComparison.Ordinal))
                {
                    return;
                }

                DecisionAcceso decision = resultado.Decision;
                bool rechazoDeSocioIdentificado = !decision.PuedeAdmitir
                    && (decision.Estado == EstadoDecisionAcceso.Vencido
                        || decision.Estado == EstadoDecisionAcceso.SinPlan
                        || decision.Estado == EstadoDecisionAcceso.PendienteInicio);
                if (!rechazoDeSocioIdentificado)
                {
                    return;
                }

                EventoAuditoria evento = Auditoria.ConstruirEvento(
                    CategoriaAuditoria.Acceso,
                    OperacionAuditoria.AccesoRechazoHuella,
                    entidad: "Socio",
                    entidadId: solicitud.IdMiembro,
                    motivo: decision.Estado.ToString(),
                    detalle: "SocioId=" + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture) +
                             "; Decision=" + decision.Estado +
                             "; Resultado=NO_ADMITIDO",
                    resultado: ResultadoAuditoria.Denegado,
                    fechaUtc: DateTime.SpecifyKind(ahoraUtc, DateTimeKind.Utc),
                    operadorExplicito: solicitud.Operador);

                // El evento se construye aquí, en el hilo de la solicitud (operador de la sesión); la escritura no toca la UI.
                PlanificadorRechazoHuella(() => GuardarRechazoHuellaEnSegundoPlano(evento));
            }
            catch
            {
                // La decisión de acceso ya está tomada y no depende de este registro: un fallo al lanzarlo se ignora.
            }
        }

        /// <summary>
        /// Escritura del rechazo con conexión propia (ConnectTimeout y CommandTimeout acotados a 3 s) y la misma identidad
        /// (alAbrirConexion). Conserva la deduplicación entre puestos: un solo INSERT ... WHERE NOT EXISTS con UPDLOCK/HOLDLOCK.
        /// Nunca lanza ni toca la UI: un fallo solo se registra en el rastro de depuración.
        /// </summary>
        private void GuardarRechazoHuellaEnSegundoPlano(EventoAuditoria evento)
        {
            try
            {
                using (SqlConnection conn = AbrirConexionAcotada(TimeoutRechazoHuellaSegundos))
                {
                    Auditoria_conexion.InsertarRechazoHuellaSiNoHayReciente(conn, evento, VentanaRechazoHuellaSegundos);
                }
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("Rechazo por huella no guardado: " + ex.GetType().Name);
            }
        }

        private SqlConnection AbrirConexionAcotada(int connectTimeoutSegundos)
        {
            string cs = connectionString;
            try
            {
                SqlConnectionStringBuilder builder = new SqlConnectionStringBuilder(connectionString);
                if (builder.ConnectTimeout == 0 || builder.ConnectTimeout > connectTimeoutSegundos)
                {
                    builder.ConnectTimeout = connectTimeoutSegundos;
                    cs = builder.ConnectionString;
                }
            }
            catch
            {
                cs = connectionString;
            }

            SqlConnection conn = new SqlConnection(cs);
            try
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                return conn;
            }
            catch
            {
                conn.Dispose();
                throw;
            }
        }

        private static ResultadoAcceso RegistrarEnVivo(
            SqlConnection conn,
            SqlTransaction tx,
            SolicitudAsistencia solicitud,
            DatosSocioAcceso datos,
            DateTime ahoraServidorLocal,
            DateTime ahoraUtc)
        {
            bool esManual = string.Equals(solicitud.Origen, OrigenAsistencia.Manual, StringComparison.Ordinal);

            // Hora "del gimnasio": zona configurada o, por defecto, la hora local del servidor SQL.
            DateTime ahoraGimnasio = solicitud.ZonaHoraria != null
                ? TimeZoneInfo.ConvertTimeFromUtc(ahoraUtc, solicitud.ZonaHoraria)
                : ahoraServidorLocal;

            DecisionAcceso decision = DecisionAcceso.Evaluar(datos, ahoraGimnasio);
            ResultadoAcceso resultado = new ResultadoAcceso { Decision = decision, Origen = solicitud.Origen };

            if (decision.PuedeAdmitir)
            {
                long existenteId;
                DateTime existenteFecha;
                if (BuscarEnVentana(conn, tx, solicitud.IdMiembro, ahoraUtc, solicitud.VentanaSegundos, out existenteId, out existenteFecha))
                {
                    resultado.YaRegistradaEnVentana = true;
                    resultado.AsistenciaId = existenteId;
                    resultado.FechaHoraServidor = existenteFecha;
                }
                else
                {
                    resultado.AsistenciaId = Insertar(conn, tx, solicitud, datos, ahoraGimnasio, ahoraUtc);
                    resultado.AsistenciaRegistrada = true;
                    resultado.FechaHoraServidor = ahoraGimnasio;
                }
            }

            if (esManual)
            {
                string resultadoTexto = !decision.PuedeAdmitir
                    ? "NO_ADMITIDO"
                    : (resultado.AsistenciaRegistrada ? "REGISTRADA" : "DUPLICADA_EN_VENTANA");

                EventoAuditoria evento = Auditoria.ConstruirEvento(
                    CategoriaAuditoria.Acceso,
                    OperacionAuditoria.AsistenciaManual,
                    entidad: "Asistencia",
                    entidadId: resultado.AsistenciaId,
                    motivo: solicitud.Motivo,
                    detalle: "SocioId=" + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture) +
                             "; Decision=" + decision.Estado +
                             "; Resultado=" + resultadoTexto,
                    resultado: decision.PuedeAdmitir ? ResultadoAuditoria.Exitoso : ResultadoAuditoria.Denegado,
                    operadorExplicito: solicitud.Operador);
                Auditoria.RegistrarEnTransaccion(conn, tx, evento);
            }

            return resultado;
        }

        /// <summary>
        /// Carga posterior de la hoja de contingencia. La regla se evalúa en la fecha de la hoja; si el plan actual no la
        /// cubre (p. ej. renovó después), se consulta el historial de pagos; si tampoco lo confirma, la entrada se registra
        /// marcada «a revisar» en vez de perderse. La inserción y su auditoría las hace el procedimiento
        /// dbo.usp_Asistencia_RegistrarContingencia (valida en servidor, EXECUTE AS OWNER): el rol de la app no puede
        /// insertar filas CONTINGENCIA directamente.
        /// </summary>
        private static ResultadoAcceso RegistrarContingencia(
            SqlConnection conn,
            SqlTransaction tx,
            SolicitudAsistencia solicitud,
            DatosSocioAcceso datos,
            DateTime ahoraUtc)
        {
            ValidarContingenciaContraServidor(solicitud, ahoraUtc);

            DateTime declarada = solicitud.FechaHoraDeclarada.Value;
            DecisionAcceso decision = DecisionAcceso.Evaluar(datos, declarada);
            bool requiereRevision = false;

            if (!decision.PuedeAdmitir && datos.Existe)
            {
                DateTime inicioPeriodo;
                DateTime finPeriodo;
                if (VigenciaHistorica.Evaluar(LeerHistorialPagos(conn, tx, solicitud.IdMiembro), declarada, out inicioPeriodo, out finPeriodo) == ResultadoVigenciaHistorica.Cubre)
                {
                    decision = DecisionAcceso.CrearVigenteSegunHistorial(datos, declarada, inicioPeriodo, finPeriodo);
                }
                else
                {
                    requiereRevision = true;
                }
            }

            ResultadoAcceso resultado = new ResultadoAcceso { Decision = decision, Origen = solicitud.Origen };

            if (datos.Existe && (decision.PuedeAdmitir || requiereRevision))
            {
                RegistrarContingenciaEnServidor(conn, tx, solicitud, datos, decision, requiereRevision, resultado);
            }
            else
            {
                // Socio inexistente: nada que registrar; queda auditado el intento.
                EventoAuditoria evento = Auditoria.ConstruirEvento(
                    CategoriaAuditoria.Acceso,
                    OperacionAuditoria.AsistenciaContingencia,
                    entidad: "Asistencia",
                    entidadId: null,
                    motivo: solicitud.Motivo,
                    detalle: "SocioId=" + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture) +
                             "; Decision=" + decision.Estado +
                             "; Resultado=NO_ADMITIDO" +
                             "; HoraDeclarada=" + FormatoIso(declarada) +
                             "; Caida=" + FormatoIso(solicitud.InicioCaida.Value) + ".." + FormatoIso(solicitud.FinCaida.Value),
                    resultado: ResultadoAuditoria.Denegado,
                    operadorExplicito: solicitud.Operador);
                Auditoria.RegistrarEnTransaccion(conn, tx, evento);
            }

            return resultado;
        }

        private static void RegistrarContingenciaEnServidor(
            SqlConnection conn,
            SqlTransaction tx,
            SolicitudAsistencia solicitud,
            DatosSocioAcceso datos,
            DecisionAcceso decision,
            bool requiereRevision,
            ResultadoAcceso resultado)
        {
            string nombre = AuditoriaSanitizador.Sanitizar(datos.Nombre, 100);
            if (string.IsNullOrWhiteSpace(nombre))
            {
                nombre = "Socio " + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture);
            }

            using (SqlCommand cmd = new SqlCommand("dbo.usp_Asistencia_RegistrarContingencia", conn, tx))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                // Sin Id de operador ni hora local: el servidor obtiene la identidad del token de sesión y deriva
                // la hora local de la UTC con la zona que fijó el DBA (migración 006).
                byte[] token = solicitud.Operador != null ? solicitud.Operador.TokenSesionServidor : null;
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = (object)token ?? DBNull.Value;
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                cmd.Parameters.Add("@FechaUtc", SqlDbType.DateTime2).Value = solicitud.FechaUtcDeclarada.Value;
                cmd.Parameters.Add("@InicioUtc", SqlDbType.DateTime2).Value = solicitud.InicioCaidaUtc.Value;
                cmd.Parameters.Add("@FinUtc", SqlDbType.DateTime2).Value = solicitud.FinCaidaUtc.Value;
                cmd.Parameters.Add("@ZonaHorariaPuesto", SqlDbType.NVarChar, 128).Value =
                    solicitud.ZonaHoraria != null ? (object)solicitud.ZonaHoraria.Id : DBNull.Value;
                cmd.Parameters.Add("@VentanaSegundos", SqlDbType.Int).Value = solicitud.VentanaSegundos;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudMotivo).Value = solicitud.Motivo;
                cmd.Parameters.Add("@NombreSocio", SqlDbType.NVarChar, 100).Value = nombre;
                cmd.Parameters.Add("@Decision", SqlDbType.NVarChar, 30).Value = decision.Estado.ToString();
                cmd.Parameters.Add("@RequiereRevision", SqlDbType.Bit).Value = requiereRevision;
                SqlParameter pId = cmd.Parameters.Add("@AsistenciaId", SqlDbType.BigInt);
                pId.Direction = ParameterDirection.Output;
                SqlParameter pYa = cmd.Parameters.Add("@YaRegistrada", SqlDbType.Bit);
                pYa.Direction = ParameterDirection.Output;
                SqlParameter pFecha = cmd.Parameters.Add("@FechaHoraExistente", SqlDbType.DateTime2);
                pFecha.Direction = ParameterDirection.Output;
                SqlParameter pRegistrada = cmd.Parameters.Add("@FechaHoraRegistrada", SqlDbType.DateTime2);
                pRegistrada.Direction = ParameterDirection.Output;

                cmd.ExecuteNonQuery();

                if (pId.Value == null || pId.Value == DBNull.Value)
                {
                    throw new InvalidOperationException("El procedimiento de contingencia no devolvió la entrada.");
                }

                resultado.AsistenciaId = Convert.ToInt64(pId.Value, CultureInfo.InvariantCulture);
                bool ya = pYa.Value != null && pYa.Value != DBNull.Value && Convert.ToBoolean(pYa.Value, CultureInfo.InvariantCulture);
                resultado.YaRegistradaEnVentana = ya;
                resultado.AsistenciaRegistrada = !ya;
                resultado.RequiereRevision = !ya && requiereRevision;
                resultado.FechaHoraServidor = pRegistrada.Value != null && pRegistrada.Value != DBNull.Value
                    ? (DateTime)pRegistrada.Value
                    : (ya && pFecha.Value != null && pFecha.Value != DBNull.Value ? (DateTime)pFecha.Value : solicitud.FechaHoraDeclarada.Value);
            }
        }

        private static List<PagoVigenciaHistorico> LeerHistorialPagos(SqlConnection conn, SqlTransaction tx, long idMiembro)
        {
            bool tieneAplicaVigencia = false;
            bool tieneColumnas005 = false;
            const string queryCols = @"
                SELECT
                    CASE WHEN COL_LENGTH(N'dbo.Pagos', N'AplicaVigencia') IS NOT NULL THEN 1 ELSE 0 END,
                    CASE WHEN COL_LENGTH(N'dbo.Pagos', N'VigenciaInicioHistorico') IS NOT NULL
                          AND COL_LENGTH(N'dbo.Pagos', N'VigenciaFinHistorico') IS NOT NULL
                          AND COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL THEN 1 ELSE 0 END;";
            using (SqlCommand cmdCols = new SqlCommand(queryCols, conn, tx))
            using (SqlDataReader rdCols = cmdCols.ExecuteReader())
            {
                if (rdCols.Read())
                {
                    tieneAplicaVigencia = rdCols.GetInt32(0) == 1;
                    tieneColumnas005 = rdCols.GetInt32(1) == 1;
                }
            }

            string selectExtra =
                (tieneAplicaVigencia ? ", AplicaVigencia" : ", CAST(NULL AS BIT) AS AplicaVigencia") +
                (tieneColumnas005
                    ? ", VigenciaInicioHistorico, VigenciaFinHistorico, MedioPago"
                    : ", CAST(NULL AS DATETIME) AS VigenciaInicioHistorico, CAST(NULL AS DATETIME) AS VigenciaFinHistorico, CAST(NULL AS NVARCHAR(40)) AS MedioPago");

            string query = @"
                SELECT id, Fecha, DuracionPlanHistorico, UnidadDuracionHistorico" + selectExtra + @"
                FROM dbo.Pagos
                WHERE IdMiembro = @IdMiembro
                  AND DuracionPlanHistorico IS NOT NULL
                  AND UnidadDuracionHistorico IS NOT NULL
                ORDER BY id ASC;";

            List<PagoVigenciaHistorico> pagos = new List<PagoVigenciaHistorico>();
            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        bool? aplicaCol = reader.IsDBNull(4) ? (bool?)null : reader.GetBoolean(4);
                        DateTime? vigIni = reader.IsDBNull(5) ? (DateTime?)null : reader.GetDateTime(5);
                        DateTime? vigFin = reader.IsDBNull(6) ? (DateTime?)null : reader.GetDateTime(6);
                        string medio = reader.IsDBNull(7) ? null : reader.GetString(7);

                        // Distinguir pagos que extendieron vigencia de asientos solo históricos (RegistrarPagoHistorial):
                        // 1) Columna explícita AplicaVigencia (006) si está informada;
                        // 2) Columnas 005: VigenciaInicio/Fin presentes => true; MedioPago presente sin VigenciaInicio/Fin => false;
                        // 3) Filas legadas sin esos datos => null (origen indeterminado, conservador -> «a revisar»).
                        bool? aplicaEfectivo = aplicaCol;
                        if (!aplicaEfectivo.HasValue)
                        {
                            if (vigIni.HasValue && vigFin.HasValue)
                            {
                                aplicaEfectivo = true;
                            }
                            else if (!string.IsNullOrWhiteSpace(medio))
                            {
                                aplicaEfectivo = false;
                            }
                        }

                        pagos.Add(new PagoVigenciaHistorico
                        {
                            Id = reader.GetInt64(0),
                            Fecha = reader.GetDateTime(1),
                            Duracion = reader.GetInt32(2),
                            UnidadDuracion = reader.GetString(3),
                            AplicaVigencia = aplicaEfectivo,
                            VigenciaInicioHistorico = vigIni,
                            VigenciaFinHistorico = vigFin
                        });
                    }
                }
            }

            return pagos;
        }

        private static string FormatoIso(DateTime valor)
        {
            return valor.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
        }

        /// <summary>
        /// Validaciones de la carga posterior contra el instante exacto del servidor (UTC, sin tolerancia):
        /// la hora declarada y el fin de la caída no pueden ser futuros y la caída no puede superar el límite de antigüedad.
        /// </summary>
        internal static void ValidarContingenciaContraServidor(SolicitudAsistencia solicitud, DateTime ahoraUtc)
        {
            if (solicitud.FechaUtcDeclarada.Value > ahoraUtc)
            {
                throw new ArgumentException("La hora declarada en la hoja de contingencia no puede ser futura.", "fechaHoraReal");
            }

            if (solicitud.FinCaidaUtc.Value > ahoraUtc)
            {
                throw new ArgumentException("El fin de la caída no puede ser futuro: la carga posterior se hace con SQL ya restablecido.", "finCaida");
            }

            if (solicitud.InicioCaidaUtc.Value < ahoraUtc.AddDays(-ServicioAsistencia.DiasMaximosCargaContingencia))
            {
                throw new ArgumentException(
                    "La caída es anterior al límite de carga posterior (" + ServicioAsistencia.DiasMaximosCargaContingencia + " días). Regístrala como excepción con el responsable.",
                    "inicioCaida");
            }
        }

        private static DatosSocioAcceso LeerSocioBloqueado(
            SqlConnection conn,
            SqlTransaction tx,
            long idMiembro,
            out DateTime ahoraLocal,
            out DateTime ahoraUtc)
        {
            // La fila del socio se bloquea con UPDLOCK + HOLDLOCK hasta el fin de la transacción:
            // dos lecturas simultáneas del mismo socio (dos puestos o lecturas repetidas) se serializan aquí.
            const string query = @"
                SELECT
                    SYSDATETIME() AS AhoraLocal,
                    SYSUTCDATETIME() AS AhoraUtc,
                    m.id,
                    m.nombre,
                    m.idMembresia,
                    m.fechaInicio,
                    m.fechaFin,
                    me.nombre AS NombrePlan
                FROM (SELECT 1 AS uno) AS s
                LEFT JOIN dbo.Miembros AS m WITH (UPDLOCK, HOLDLOCK, ROWLOCK)
                    ON m.id = @IdMiembro
                LEFT JOIN dbo.Membresias AS me
                    ON me.id = m.idMembresia;";

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (!reader.Read())
                    {
                        throw new InvalidOperationException("SQL Server no devolvió la hora del servidor.");
                    }

                    ahoraLocal = reader.GetDateTime(0);
                    ahoraUtc = DateTime.SpecifyKind(reader.GetDateTime(1), DateTimeKind.Utc);

                    DatosSocioAcceso datos = new DatosSocioAcceso { IdMiembro = idMiembro, Existe = !reader.IsDBNull(2) };
                    if (datos.Existe)
                    {
                        datos.Nombre = reader.IsDBNull(3) ? string.Empty : reader.GetString(3);
                        datos.IdMembresia = reader.IsDBNull(4) ? (long?)null : reader.GetInt64(4);
                        datos.FechaInicio = reader.IsDBNull(5) ? (DateTime?)null : reader.GetDateTime(5);
                        datos.FechaFin = reader.IsDBNull(6) ? (DateTime?)null : reader.GetDateTime(6);
                        datos.NombrePlan = reader.IsDBNull(7) ? null : reader.GetString(7);
                    }

                    return datos;
                }
            }
        }

        private static bool BuscarEnVentana(
            SqlConnection conn,
            SqlTransaction tx,
            long idMiembro,
            DateTime ahoraUtc,
            int ventanaSegundos,
            out long existenteId,
            out DateTime existenteFecha)
        {
            const string query = @"
                SELECT TOP (1) id, FechaHora
                FROM dbo.Asistencias WITH (UPDLOCK, HOLDLOCK)
                WHERE IdMiembro = @IdMiembro
                  AND FechaUtc > DATEADD(SECOND, -@VentanaSegundos, @AhoraUtc)
                ORDER BY FechaUtc DESC, id DESC;";

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                cmd.Parameters.Add("@VentanaSegundos", SqlDbType.Int).Value = ventanaSegundos;
                cmd.Parameters.Add("@AhoraUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (reader.Read())
                    {
                        existenteId = reader.GetInt64(0);
                        existenteFecha = reader.GetDateTime(1);
                        return true;
                    }
                }
            }

            existenteId = 0;
            existenteFecha = DateTime.MinValue;
            return false;
        }

        private static long Insertar(
            SqlConnection conn,
            SqlTransaction tx,
            SolicitudAsistencia solicitud,
            DatosSocioAcceso datos,
            DateTime fechaLocal,
            DateTime fechaUtc)
        {
            // Sin OUTPUT: dbo.Asistencias tiene un trigger (TR_Asistencias_ContingenciaSoloPorProcedimiento).
            const string query = @"
                INSERT INTO dbo.Asistencias
                (
                    IdMiembro,
                    FechaHora,
                    FechaUtc,
                    Origen,
                    OperadorId,
                    OperadorUsuario,
                    Motivo,
                    NombreSocioHistorico
                )
                VALUES
                (
                    @IdMiembro,
                    @FechaHora,
                    @FechaUtc,
                    @Origen,
                    @OperadorId,
                    @OperadorUsuario,
                    @Motivo,
                    @NombreSocioHistorico
                );
                SELECT CAST(SCOPE_IDENTITY() AS BIGINT);";

            string nombre = AuditoriaSanitizador.Sanitizar(datos.Nombre, 100);
            if (string.IsNullOrWhiteSpace(nombre))
            {
                nombre = "Socio " + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture);
            }

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                cmd.Parameters.Add("@FechaHora", SqlDbType.DateTime2).Value = fechaLocal;
                cmd.Parameters.Add("@FechaUtc", SqlDbType.DateTime2).Value = fechaUtc;
                cmd.Parameters.Add("@Origen", SqlDbType.NVarChar, 20).Value = solicitud.Origen;
                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value =
                    solicitud.Operador != null ? (object)solicitud.Operador.Id : DBNull.Value;
                cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value =
                    solicitud.Operador != null ? (object)solicitud.Operador.Usuario : DBNull.Value;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudMotivo).Value =
                    string.IsNullOrWhiteSpace(solicitud.Motivo) ? (object)DBNull.Value : solicitud.Motivo;
                cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombre;

                object inserted = cmd.ExecuteScalar();
                long id = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted, CultureInfo.InvariantCulture) : 0L;
                if (id <= 0)
                {
                    throw new InvalidOperationException("No se pudo registrar la asistencia.");
                }

                return id;
            }
        }
    }

    /// <summary>
    /// Servicio Core de acceso: separa identificación (huella o ID manual), decisión de acceso y registro de asistencia.
    /// Consulta SIEMPRE SQL Server en el momento del acceso (sin caché), de modo que una renovación o una baja hechas
    /// desde otro puesto se reflejan en la siguiente lectura. Si SQL no responde devuelve DatosNoDisponibles y no admite.
    /// </summary>
    public sealed class ServicioAsistencia
    {
        public const string ClaveConfigVentanaMinutos = "AsistenciaVentanaMinutos";
        public const string ClaveConfigZonaHoraria = "ZonaHorariaGimnasio";
        public const int VentanaMinutosPorDefecto = 5;
        public const int VentanaMinutosMinima = 1;
        public const int VentanaMinutosMaxima = 120;
        public const int LongitudMinimaMotivoManual = 5;

        /// <summary>Duración máxima de una caída que puede cargarse a posteriori desde la hoja de contingencia.</summary>
        public const int HorasMaximasCaida = 7 * 24;

        /// <summary>Antigüedad máxima (desde el inicio de la caída) para la carga posterior.</summary>
        public const int DiasMaximosCargaContingencia = 30;

        private readonly IRepositorioAsistencia _repositorio;
        private readonly TimeSpan _ventana;
        private readonly TimeZoneInfo _zonaHoraria;

        public ServicioAsistencia()
            : this(
                new Asistencia_conexion(),
                TimeSpan.FromMinutes(LeerVentanaMinutos(ConfigurationManager.AppSettings[ClaveConfigVentanaMinutos])),
                ResolverZonaHoraria(ConfigurationManager.AppSettings[ClaveConfigZonaHoraria]))
        {
        }

        internal ServicioAsistencia(IRepositorioAsistencia repositorio, TimeSpan ventana)
            : this(repositorio, ventana, null)
        {
        }

        internal ServicioAsistencia(IRepositorioAsistencia repositorio, TimeSpan ventana, TimeZoneInfo zonaHoraria)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            if (ventana <= TimeSpan.Zero || ventana > TimeSpan.FromMinutes(VentanaMinutosMaxima))
            {
                throw new ArgumentOutOfRangeException(nameof(ventana), "La ventana anti-duplicado debe ser mayor a cero y como máximo " + VentanaMinutosMaxima + " minutos.");
            }

            _repositorio = repositorio;
            _ventana = ventana;
            _zonaHoraria = zonaHoraria;
        }

        /// <summary>Ventana dentro de la cual las lecturas repetidas del mismo socio no crean otra entrada.</summary>
        public TimeSpan Ventana
        {
            get { return _ventana; }
        }

        /// <summary>Zona horaria que define el día del gimnasio; null = hora local del servidor SQL.</summary>
        public TimeZoneInfo ZonaHoraria
        {
            get { return _zonaHoraria; }
        }

        /// <summary>
        /// Interpreta el valor configurado de la ventana (minutos enteros). Valores ausentes, no numéricos
        /// o fuera de rango [1, 120] usan el valor por defecto (5 minutos).
        /// </summary>
        public static int LeerVentanaMinutos(string valorConfigurado)
        {
            int minutos;
            if (!string.IsNullOrWhiteSpace(valorConfigurado) &&
                int.TryParse(valorConfigurado.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out minutos) &&
                minutos >= VentanaMinutosMinima &&
                minutos <= VentanaMinutosMaxima)
            {
                return minutos;
            }

            return VentanaMinutosPorDefecto;
        }

        /// <summary>
        /// Resuelve <c>ZonaHorariaGimnasio</c> (identificador de zona de Windows, p. ej. «Central Standard Time (Mexico)»).
        /// Vacío = se usa la hora local del servidor SQL. Un identificador desconocido es un error de configuración
        /// (InvalidOperationException): la vista de acceso lo muestra como DatosNoDisponibles en lugar de decidir con otro calendario.
        /// </summary>
        public static TimeZoneInfo ResolverZonaHoraria(string valorConfigurado)
        {
            if (string.IsNullOrWhiteSpace(valorConfigurado))
            {
                return null;
            }

            try
            {
                return TimeZoneInfo.FindSystemTimeZoneById(valorConfigurado.Trim());
            }
            catch (Exception ex) when (ex is TimeZoneNotFoundException || ex is InvalidTimeZoneException)
            {
                throw new InvalidOperationException(
                    "La zona horaria configurada en '" + ClaveConfigZonaHoraria + "' no existe en este equipo: " + valorConfigurado.Trim() + ".",
                    ex);
            }
        }

        /// <summary>
        /// Comprueba el permiso para abrir la vista de acceso. Lanza <see cref="AutorizacionException"/> si el operador
        /// no puede operar el acceso. Si la revalidación del operador falla porque SQL no responde, devuelve una decisión
        /// DatosNoDisponibles (la vista se abre en modo contingencia, sin admitir); si todo está bien devuelve null.
        /// </summary>
        public static DecisionAcceso ComprobarAperturaVistaAcceso()
        {
            try
            {
                Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Abrir sistema de acceso");
                return null;
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (Exception ex)
            {
                return DecisionAcceso.CrearDatosNoDisponibles(null, ex);
            }
        }

        /// <summary>
        /// Flujo con lector: la huella solo identifica al socio; la decisión se toma con datos vigentes de SQL.
        /// Lanza <see cref="AutorizacionException"/> si no hay sesión con permiso; cualquier fallo de datos devuelve DatosNoDisponibles.
        /// </summary>
        public ResultadoAcceso RegistrarPorHuella(long idMiembro)
        {
            ValidarIdMiembro(idMiembro);

            OperadorAutenticado operador;
            ResultadoAcceso noDisponible;
            if (!TryExigir(PermisoOperacion.OperarAcceso, "Registrar acceso por huella", idMiembro, OrigenAsistencia.Huella, out operador, out noDisponible, false))
            {
                return noDisponible;
            }

            return Ejecutar(new SolicitudAsistencia
            {
                IdMiembro = idMiembro,
                Origen = OrigenAsistencia.Huella,
                Operador = operador,
                Motivo = null,
                VentanaSegundos = (int)_ventana.TotalSeconds,
                ZonaHoraria = _zonaHoraria
            });
        }

        /// <summary>
        /// Flujo manual sin lector: requiere operador autenticado con permiso <see cref="PermisoOperacion.RegistrarAsistenciaManual"/>
        /// y motivo; usa la misma decisión que la huella y queda auditado en la misma transacción (también si no se admite).
        /// </summary>
        public ResultadoAcceso RegistrarManual(long idMiembro, string motivo)
        {
            ValidarIdMiembro(idMiembro);

            OperadorAutenticado operador;
            ResultadoAcceso noDisponible;
            if (!TryExigir(PermisoOperacion.RegistrarAsistenciaManual, "Registrar entrada manual", idMiembro, OrigenAsistencia.Manual, out operador, out noDisponible))
            {
                return noDisponible;
            }

            string motivoLimpio = ValidarMotivo(motivo);

            return Ejecutar(new SolicitudAsistencia
            {
                IdMiembro = idMiembro,
                Origen = OrigenAsistencia.Manual,
                Operador = operador,
                Motivo = motivoLimpio,
                VentanaSegundos = (int)_ventana.TotalSeconds,
                ZonaHoraria = _zonaHoraria
            });
        }

        /// <summary>
        /// Carga posterior autorizada de una línea de la hoja de contingencia (SQL estuvo caído).
        /// Solo administración (<see cref="PermisoOperacion.CargarAsistenciaContingencia"/>) y exige <c>ZonaHorariaGimnasio</c>:
        /// la hora declarada se convierte a UTC con la regla de la zona EN ESA FECHA (no con el desfase actual), así un
        /// reintento tras un cambio de horario no duplica. Una hora inexistente (adelanto del reloj) se rechaza; una hora
        /// repetida (atraso del reloj) exige <paramref name="desambiguacion"/>. Validada: dentro de la caída, no futura
        /// (instante exacto del servidor), caída ≤ 7 días y ≤ 30 días de antigüedad. La regla se evalúa en la fecha de la
        /// hoja (con historial de pagos si el plan actual no la cubre; si nada lo confirma, se registra «a revisar»).
        /// La inserción y su auditoría (ASISTENCIA_CONTINGENCIA) las hace un procedimiento almacenado validado en servidor.
        /// Los extremos de la caída se convierten a UTC con la ocurrencia indicada (por defecto la interpretación más amplia:
        /// primera vez para el inicio, segunda para el fin) y TODAS las comparaciones se hacen en UTC: una caída de la primera
        /// 01:50 a la segunda 01:10 del atraso del reloj es válida aunque 01:10 sea «anterior» en hora local.
        /// </summary>
        public ResultadoAcceso RegistrarCargaContingencia(
            long idMiembro,
            DateTime fechaHoraReal,
            DateTime inicioCaida,
            DateTime finCaida,
            string motivo,
            DesambiguacionHora desambiguacion = DesambiguacionHora.NoIndicada,
            DesambiguacionHora desambiguacionInicio = DesambiguacionHora.PrimeraOcurrencia,
            DesambiguacionHora desambiguacionFin = DesambiguacionHora.SegundaOcurrencia)
        {
            ValidarIdMiembro(idMiembro);

            OperadorAutenticado operador;
            ResultadoAcceso noDisponible;
            if (!TryExigir(PermisoOperacion.CargarAsistenciaContingencia, "Cargar hoja de contingencia de asistencia", idMiembro, OrigenAsistencia.Contingencia, out operador, out noDisponible))
            {
                return noDisponible;
            }

            if (_zonaHoraria == null)
            {
                throw new InvalidOperationException(
                    "La carga de la hoja de contingencia exige configurar '" + ClaveConfigZonaHoraria + "' en App.config " +
                    "(zona horaria de Windows del gimnasio) para convertir las horas de papel sin ambigüedad. Ver Docs/OPERATIONS.md §6.6.");
            }

            DateTime declarada = QuitarSegundos(fechaHoraReal);
            DateTime inicio = QuitarSegundos(inicioCaida);
            DateTime fin = QuitarSegundos(finCaida);
            string motivoLimpio = ValidarMotivo(motivo);

            // Primero se convierte cada hora con su ocurrencia; después se compara en UTC (no en hora local).
            DateTime declaradaUtc = ConvertirHoraGimnasioAUtc(declarada, _zonaHoraria, desambiguacion, "fechaHoraReal");
            DateTime inicioUtc = ConvertirHoraGimnasioAUtc(inicio, _zonaHoraria, desambiguacionInicio, "inicioCaida");
            DateTime finUtc = ConvertirHoraGimnasioAUtc(fin, _zonaHoraria, desambiguacionFin, "finCaida");
            ValidarPeriodoContingencia(declaradaUtc, inicioUtc, finUtc);

            return Ejecutar(new SolicitudAsistencia
            {
                IdMiembro = idMiembro,
                Origen = OrigenAsistencia.Contingencia,
                Operador = operador,
                Motivo = motivoLimpio,
                VentanaSegundos = (int)_ventana.TotalSeconds,
                ZonaHoraria = _zonaHoraria,
                FechaHoraDeclarada = declarada,
                InicioCaida = inicio,
                FinCaida = fin,
                FechaUtcDeclarada = declaradaUtc,
                InicioCaidaUtc = inicioUtc,
                FinCaidaUtc = finUtc
            });
        }

        /// <summary>
        /// Convierte una hora local del gimnasio a UTC con la regla de la zona vigente en ESA fecha.
        /// Rechaza horas inexistentes (adelanto del reloj) y exige desambiguar las repetidas (atraso del reloj).
        /// </summary>
        public static DateTime ConvertirHoraGimnasioAUtc(DateTime horaLocal, TimeZoneInfo zona, DesambiguacionHora desambiguacion, string nombreParametro = "horaLocal")
        {
            if (zona == null)
            {
                throw new ArgumentNullException(nameof(zona));
            }

            DateTime local = DateTime.SpecifyKind(horaLocal, DateTimeKind.Unspecified);
            if (zona.IsInvalidTime(local))
            {
                throw new ArgumentException(
                    "La hora " + local.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture) + " no existe en la zona del gimnasio (el reloj se adelantó). Revisa la hoja.",
                    nombreParametro);
            }

            if (zona.IsAmbiguousTime(local))
            {
                TimeSpan[] desfases = zona.GetAmbiguousTimeOffsets(local);
                TimeSpan mayor = desfases[0];
                TimeSpan menor = desfases[0];
                foreach (TimeSpan d in desfases)
                {
                    if (d > mayor) mayor = d;
                    if (d < menor) menor = d;
                }

                switch (desambiguacion)
                {
                    case DesambiguacionHora.PrimeraOcurrencia:
                        return DateTime.SpecifyKind(local - mayor, DateTimeKind.Utc);
                    case DesambiguacionHora.SegundaOcurrencia:
                        return DateTime.SpecifyKind(local - menor, DateTimeKind.Utc);
                    default:
                        throw new ArgumentException(
                            "La hora " + local.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture) + " se repite en la zona del gimnasio (el reloj se atrasó). Indica si es la primera o la segunda vez.",
                            nombreParametro);
                }
            }

            return DateTime.SpecifyKind(TimeZoneInfo.ConvertTimeToUtc(local, zona), DateTimeKind.Utc);
        }

        /// <summary>
        /// Validaciones de la carga de contingencia que no dependen del servidor (las de «no futura» se hacen
        /// con la hora del servidor dentro de la transacción). Se llaman con instantes UTC ya convertidos con la
        /// ocurrencia indicada: comparar horas locales rechazaría caídas válidas durante el atraso del reloj.
        /// </summary>
        public static void ValidarPeriodoContingencia(DateTime fechaHoraReal, DateTime inicioCaida, DateTime finCaida)
        {
            if (finCaida <= inicioCaida)
            {
                throw new ArgumentException("El fin de la caída debe ser posterior a su inicio.", nameof(finCaida));
            }

            if ((finCaida - inicioCaida).TotalHours > HorasMaximasCaida)
            {
                throw new ArgumentException(
                    "La caída declarada supera " + (HorasMaximasCaida / 24) + " días; revisa las fechas o registra excepciones con el responsable.",
                    nameof(finCaida));
            }

            if (fechaHoraReal < inicioCaida || fechaHoraReal > finCaida)
            {
                throw new ArgumentException("La hora anotada en la hoja debe estar dentro del periodo de caída declarado.", nameof(fechaHoraReal));
            }
        }

        private static DateTime QuitarSegundos(DateTime valor)
        {
            return new DateTime(valor.Year, valor.Month, valor.Day, valor.Hour, valor.Minute, 0, DateTimeKind.Unspecified);
        }

        private static string ValidarMotivo(string motivo)
        {
            string motivoLimpio = AuditoriaSanitizador.Sanitizar(motivo, AuditoriaSanitizador.MaxLongitudMotivo);
            if (string.IsNullOrWhiteSpace(motivoLimpio) || motivoLimpio.Length < LongitudMinimaMotivoManual)
            {
                throw new ArgumentException(
                    "La entrada exige un motivo de al menos " + LongitudMinimaMotivoManual + " caracteres (p. ej. «lector sin respuesta» o «hoja de contingencia 3»).",
                    nameof(motivo));
            }

            return motivoLimpio;
        }

        private static bool TryExigir(
            PermisoOperacion permiso,
            string contexto,
            long idMiembro,
            string origen,
            out OperadorAutenticado operador,
            out ResultadoAcceso noDisponible,
            bool renovarSesion = true)
        {
            operador = null;
            noDisponible = null;
            try
            {
                // La lectura del lector es automática: valida sesión y permiso sin contar como actividad del operador.
                operador = renovarSesion
                    ? Autorizacion.Exigir(permiso, contexto)
                    : Autorizacion.ValidarSinRenovar(permiso, contexto);
                return true;
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (Exception ex)
            {
                // La revalidación del operador consulta SQL; si SQL cae, fallar cerrado.
                noDisponible = ResultadoAcceso.NoDisponible(idMiembro, origen, ex);
                return false;
            }
        }

        private ResultadoAcceso Ejecutar(SolicitudAsistencia solicitud)
        {
            try
            {
                return _repositorio.EvaluarYRegistrar(solicitud);
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (ArgumentException)
            {
                throw;
            }
            catch (Exception ex)
            {
                // SQL caído, tiempo de espera, permisos SQL o cualquier fallo de lectura/escritura: nunca admitir automáticamente.
                return ResultadoAcceso.NoDisponible(solicitud.IdMiembro, solicitud.Origen, ex);
            }
        }

        private static void ValidarIdMiembro(long idMiembro)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El ID de socio debe ser un número entero positivo.");
            }
        }
    }
}
