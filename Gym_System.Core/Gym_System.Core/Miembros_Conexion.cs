using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Text;

namespace Gym_System.Core
{
    /// <summary>
    /// Reglas deterministas para generar, normalizar y validar referencias únicas de cobro
    /// e importes compatibles con DECIMAL(10,2).
    /// </summary>
    public static class CobroReferencia
    {
        public const int LongitudMaxima = 64;
        public const decimal MontoMinimo = -99999999.99m;
        public const decimal MontoMaximo = 99999999.99m;

        public static string GenerarNueva()
        {
            return Guid.NewGuid().ToString("D").ToLowerInvariant();
        }

        public static string Normalizar(string referenciaOperacion)
        {
            if (string.IsNullOrWhiteSpace(referenciaOperacion))
            {
                throw new ArgumentException(
                    "La referencia única de operación es obligatoria y no puede estar vacía.",
                    nameof(referenciaOperacion));
            }

            string limpia = referenciaOperacion.Trim();

            for (int i = 0; i < limpia.Length; i++)
            {
                if (char.IsControl(limpia[i]))
                {
                    throw new ArgumentException(
                        "La referencia única de operación no puede contener caracteres de control.",
                        nameof(referenciaOperacion));
                }
            }

            Guid guid;
            if (Guid.TryParse(limpia, out guid))
            {
                return guid.ToString("D").ToLowerInvariant();
            }

            if (limpia.Length > LongitudMaxima)
            {
                throw new ArgumentException(
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "La referencia única de operación no puede superar {0} caracteres (recibidos: {1}).",
                        LongitudMaxima,
                        limpia.Length),
                    nameof(referenciaOperacion));
            }

            return limpia;
        }

        public static void ValidarMonto(decimal monto)
        {
            if (monto < MontoMinimo || monto > MontoMaximo)
            {
                throw new ArgumentException(
                    "El importe del cobro está fuera del rango permitido para DECIMAL(10,2) (-99999999.99 a 99999999.99).",
                    nameof(monto));
            }

            if (decimal.Round(monto, 2) != monto)
            {
                throw new ArgumentException(
                    "El importe del cobro debe tener como máximo 2 decimales (DECIMAL(10,2)).",
                    nameof(monto));
            }
        }
    }

    /// <summary>
    /// Evento COBRO_PLAN leído de dbo.AuditoriaOperaciones para un pago concreto.
    /// </summary>
    public sealed class EventoCobroPlanAuditado
    {
        public EventoCobroPlanAuditado(string resultado, string detalle)
        {
            Resultado = resultado;
            Detalle = detalle;
        }

        public string Resultado { get; private set; }

        public string Detalle { get; private set; }
    }

    /// <summary>
    /// Regla pura (sin SQL) que decide si la auditoría COBRO_PLAN de un pago huérfano
    /// (Pagos.IdMiembro NULL tras la baja del socio) demuestra que pertenecía al socio solicitado.
    /// Falla cerrada (#35): la aplicación solo escribe un único evento COBRO_PLAN EXITOSO por pago,
    /// dentro de la misma transacción que el pago. Cualquier otra cosa (ningún evento, varios, uno con
    /// resultado ERROR o DENEGADO, otro socio u otra referencia) se trata como contradicción y no
    /// otorga la titularidad, ni siquiera al socio que coincide.
    /// </summary>
    public static class CobroAuditoriaTitularidad
    {
        public static bool EsTitularVerificado(
            IList<EventoCobroPlanAuditado> eventosDelPago,
            long idMiembroSolicitado,
            string referenciaPago)
        {
            if (eventosDelPago == null || eventosDelPago.Count != 1 || idMiembroSolicitado <= 0 || string.IsNullOrWhiteSpace(referenciaPago))
            {
                return false;
            }

            EventoCobroPlanAuditado evento = eventosDelPago[0];
            if (evento == null ||
                !string.Equals(evento.Resultado, ResultadoAuditoria.Exitoso, StringComparison.Ordinal) ||
                string.IsNullOrEmpty(evento.Detalle))
            {
                return false;
            }

            string detalle = evento.Detalle;
            string prefijoSocio = string.Format(CultureInfo.InvariantCulture, "SocioId={0};", idMiembroSolicitado);
            if (!detalle.StartsWith(prefijoSocio, StringComparison.Ordinal))
            {
                return false;
            }

            // El detalle se guarda depurado por AuditoriaSanitizador; se compara con el mismo segmento depurado.
            string segmentoReferencia = AuditoriaSanitizador.Sanitizar(
                "; Ref=" + referenciaPago.Trim(),
                AuditoriaSanitizador.MaxLongitudDetalle);
            if (string.IsNullOrEmpty(segmentoReferencia))
            {
                return false;
            }

            int indice = detalle.IndexOf(segmentoReferencia, StringComparison.Ordinal);
            while (indice >= 0)
            {
                int fin = indice + segmentoReferencia.Length;
                if (fin == detalle.Length || detalle[fin] == ';')
                {
                    return true;
                }

                indice = detalle.IndexOf(segmentoReferencia, indice + 1, StringComparison.Ordinal);
            }

            return false;
        }
    }

    /// <summary>
    /// Excepción lanzada cuando se intenta reutilizar una ReferenciaOperacion existente
    /// con un socio, plan o importe distinto al pago ya persistido.
    /// </summary>
    public sealed class ConflictoReferenciaOperacionException : InvalidOperationException
    {
        public string ReferenciaOperacion { get; }

        public ConflictoReferenciaOperacionException(string referenciaOperacion, string message)
            : base(message)
        {
            ReferenciaOperacion = referenciaOperacion;
        }
    }

    /// <summary>
    /// La referencia de operación fue anulada definitivamente en el servidor (dbo.ReferenciasCobroAnuladas):
    /// ningún cobro puede registrarse ya con ella. Para cobrar hay que preparar un resumen nuevo.
    /// </summary>
    public sealed class ReferenciaCobroAnuladaException : InvalidOperationException
    {
        public string ReferenciaOperacion { get; }

        public ReferenciaCobroAnuladaException(string referenciaOperacion, string message)
            : base(message)
        {
            ReferenciaOperacion = referenciaOperacion;
        }
    }

    /// <summary>
    /// La base de datos no tiene completo el esquema que exige la operación (por ejemplo, una actualización
    /// parcial con la migración 005 aplicada pero sin la 007 de titularidad de referencias). La operación se
    /// rechaza sin escribir nada en lugar de continuar sin la validación de titularidad.
    /// </summary>
    public sealed class EsquemaIncompletoException : InvalidOperationException
    {
        public string MigracionRequerida { get; }

        public EsquemaIncompletoException(string migracionRequerida, string message)
            : base(message)
        {
            MigracionRequerida = migracionRequerida;
        }
    }

    public enum EstadoAnulacionReferencia
    {
        /// <summary>La referencia quedó anulada en esta operación.</summary>
        Anulada,
        /// <summary>La referencia ya estaba anulada para este socio (operación idempotente).</summary>
        YaAnulada,
        /// <summary>El cobro con esa referencia ya existe: la anulación no procede y se devuelve el pago.</summary>
        YaRegistrado
    }

    /// <summary>
    /// Resultado de anular en el servidor la referencia de un cobro pendiente sin resolver.
    /// </summary>
    public sealed class ResultadoAnulacionReferencia
    {
        public EstadoAnulacionReferencia Estado { get; private set; }
        public string ReferenciaOperacion { get; private set; }
        public long? IdAnulacion { get; private set; }
        public PagoRegistrado PagoExistente { get; private set; }

        public bool LiberaReferencia
        {
            get { return Estado == EstadoAnulacionReferencia.Anulada || Estado == EstadoAnulacionReferencia.YaAnulada; }
        }

        public ComprobanteInterno Comprobante
        {
            get { return PagoExistente != null ? ComprobanteInterno.DesdePagoRegistrado(PagoExistente) : null; }
        }

        internal static ResultadoAnulacionReferencia Crear(EstadoAnulacionReferencia estado, string referencia, long? idAnulacion, PagoRegistrado pago)
        {
            return new ResultadoAnulacionReferencia
            {
                Estado = estado,
                ReferenciaOperacion = referencia,
                IdAnulacion = idAnulacion,
                PagoExistente = pago
            };
        }
    }

    /// <summary>
    /// Formato determinista y parseo del folio legible único de comprobante interno (ej. COMP-000001),
    /// alineado con la columna calculada persistida dbo.Pagos.FolioComprobante.
    /// </summary>
    public static class FolioComprobante
    {
        public const string Prefijo = "COMP-";

        public static string Formatear(long idPago)
        {
            if (idPago <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idPago), "El identificador de pago debe ser mayor a cero para generar su folio.");
            }

            return Prefijo + idPago.ToString("D6", CultureInfo.InvariantCulture);
        }

        public static bool TryExtraerIdPago(string folio, out long idPago)
        {
            idPago = 0L;
            if (string.IsNullOrWhiteSpace(folio))
            {
                return false;
            }

            string limpio = folio.Trim();
            if (!limpio.StartsWith(Prefijo, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }

            string parteNumerica = limpio.Substring(Prefijo.Length);
            if (string.IsNullOrWhiteSpace(parteNumerica))
            {
                return false;
            }

            long parsed;
            if (!long.TryParse(parteNumerica, NumberStyles.None, CultureInfo.InvariantCulture, out parsed) || parsed <= 0)
            {
                return false;
            }

            idPago = parsed;
            return true;
        }
    }

    /// <summary>
    /// Catálogo configurable de medios de pago permitidos al cobrar membresías.
    /// Lista por defecto: Efectivo, Tarjeta, Transferencia (configurable mediante App.config: MediosPagoPermitidos).
    /// </summary>
    public static class MedioPagoCatalogo
    {
        public const string AppSettingKey = "MediosPagoPermitidos";
        public const int LongitudMaxima = 40;

        private static readonly string[] OpcionesPorDefecto = new[]
        {
            "Efectivo",
            "Tarjeta",
            "Transferencia"
        };

        private static readonly object _sync = new object();
        private static IReadOnlyList<string> _opcionesPersonalizadas;

        public static IReadOnlyList<string> ObtenerOpcionesPorDefecto()
        {
            return new ReadOnlyCollection<string>(new List<string>(OpcionesPorDefecto));
        }

        public static IReadOnlyList<string> ObtenerOpciones()
        {
            lock (_sync)
            {
                if (_opcionesPersonalizadas != null && _opcionesPersonalizadas.Count > 0)
                {
                    return _opcionesPersonalizadas;
                }
            }

            string valorConfig = null;
            try
            {
                valorConfig = ConfigurationManager.AppSettings[AppSettingKey];
            }
            catch
            {
                valorConfig = null;
            }

            IReadOnlyList<string> parseadas = ParsearLista(valorConfig);
            return parseadas.Count > 0 ? parseadas : ObtenerOpcionesPorDefecto();
        }

        public static IReadOnlyList<string> ParsearLista(string valorConfigurado)
        {
            List<string> resultado = new List<string>();
            if (string.IsNullOrWhiteSpace(valorConfigurado))
            {
                return new ReadOnlyCollection<string>(resultado);
            }

            HashSet<string> vistos = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            string[] partes = valorConfigurado.Split(new[] { ',', ';' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < partes.Length; i++)
            {
                string limpio = partes[i] != null ? partes[i].Trim() : string.Empty;
                if (limpio.Length == 0 || limpio.Length > LongitudMaxima)
                {
                    continue;
                }

                bool tieneControl = false;
                for (int j = 0; j < limpio.Length; j++)
                {
                    if (char.IsControl(limpio[j]))
                    {
                        tieneControl = true;
                        break;
                    }
                }

                if (tieneControl)
                {
                    continue;
                }

                if (vistos.Add(limpio))
                {
                    resultado.Add(limpio);
                }
            }

            return new ReadOnlyCollection<string>(resultado);
        }

        public static void ConfigurarOpcionesPersonalizadas(IEnumerable<string> opciones)
        {
            if (opciones == null)
            {
                throw new ArgumentNullException(nameof(opciones));
            }

            List<string> lista = new List<string>();
            HashSet<string> vistos = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string opcion in opciones)
            {
                if (string.IsNullOrWhiteSpace(opcion))
                {
                    continue;
                }

                string limpia = opcion.Trim();
                if (limpia.Length > LongitudMaxima)
                {
                    throw new ArgumentException(
                        string.Format(CultureInfo.InvariantCulture, "El medio de pago '{0}' supera {1} caracteres.", limpia, LongitudMaxima),
                        nameof(opciones));
                }

                for (int i = 0; i < limpia.Length; i++)
                {
                    if (char.IsControl(limpia[i]))
                    {
                        throw new ArgumentException("Los medios de pago no pueden contener caracteres de control.", nameof(opciones));
                    }
                }

                if (vistos.Add(limpia))
                {
                    lista.Add(limpia);
                }
            }

            if (lista.Count == 0)
            {
                throw new ArgumentException("Debe configurarse al menos un medio de pago válido.", nameof(opciones));
            }

            lock (_sync)
            {
                _opcionesPersonalizadas = new ReadOnlyCollection<string>(lista);
            }
        }

        public static void RestablecerPorDefecto()
        {
            lock (_sync)
            {
                _opcionesPersonalizadas = null;
            }
        }

        public static bool EsValido(string medioPago)
        {
            string normalizado;
            return TryNormalizar(medioPago, out normalizado);
        }

        public static bool TryNormalizar(string medioPago, out string medioNormalizado)
        {
            medioNormalizado = null;
            if (string.IsNullOrWhiteSpace(medioPago))
            {
                return false;
            }

            string limpio = medioPago.Trim();
            if (limpio.Length > LongitudMaxima)
            {
                return false;
            }

            for (int i = 0; i < limpio.Length; i++)
            {
                if (char.IsControl(limpio[i]))
                {
                    return false;
                }
            }

            IReadOnlyList<string> opciones = ObtenerOpciones();
            for (int i = 0; i < opciones.Count; i++)
            {
                if (string.Equals(opciones[i], limpio, StringComparison.OrdinalIgnoreCase))
                {
                    medioNormalizado = opciones[i];
                    return true;
                }
            }

            return false;
        }

        public static string NormalizarYValidar(string medioPago)
        {
            string normalizado;
            if (TryNormalizar(medioPago, out normalizado))
            {
                return normalizado;
            }

            IReadOnlyList<string> opciones = ObtenerOpciones();
            string listaTexto = string.Join(", ", opciones);
            if (string.IsNullOrWhiteSpace(medioPago))
            {
                throw new ArgumentException(
                    "El medio de pago es obligatorio. Opciones permitidas: " + listaTexto + ".",
                    nameof(medioPago));
            }

            throw new ArgumentException(
                string.Format(
                    CultureInfo.InvariantCulture,
                    "El medio de pago '{0}' no está permitido. Opciones permitidas: {1}.",
                    medioPago.Trim(),
                    listaTexto),
                nameof(medioPago));
        }
    }

    /// <summary>
    /// Instantánea del plan y vigencia mostrados en el resumen previo a confirmar.
    /// El servidor la compara dentro de la transacción de cobro para impedir cobrar
    /// con datos distintos de los mostrados al operador.
    /// </summary>
    public sealed class InstantaneaPlanMostrado
    {
        public string NombrePlan { get; }
        public decimal PrecioPlan { get; }
        public int DuracionPlan { get; }
        public string UnidadDuracion { get; }
        public DateTime? NuevaVigenciaInicio { get; }
        public DateTime? NuevaVigenciaFin { get; }

        public InstantaneaPlanMostrado(
            string nombrePlan,
            decimal precioPlan,
            int duracionPlan,
            string unidadDuracion,
            DateTime? nuevaVigenciaInicio = null,
            DateTime? nuevaVigenciaFin = null)
        {
            if (string.IsNullOrWhiteSpace(nombrePlan))
            {
                throw new ArgumentException("El nombre del plan mostrado es obligatorio.", nameof(nombrePlan));
            }

            CobroReferencia.ValidarMonto(precioPlan);

            if (duracionPlan <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(duracionPlan), "La duración del plan mostrado debe ser mayor a cero.");
            }

            if (string.IsNullOrWhiteSpace(unidadDuracion))
            {
                throw new ArgumentException("La unidad de duración del plan mostrado es obligatoria.", nameof(unidadDuracion));
            }

            NombrePlan = nombrePlan.Trim();
            PrecioPlan = precioPlan;
            DuracionPlan = duracionPlan;
            UnidadDuracion = unidadDuracion.Trim();
            NuevaVigenciaInicio = nuevaVigenciaInicio;
            NuevaVigenciaFin = nuevaVigenciaFin;
        }
    }

    /// <summary>
    /// Resumen previo al cobro calculado con la misma lógica del servidor (VigenciaCalculador).
    /// Muestra socio, plan, monto, fecha y nueva vigencia antes de confirmar.
    /// </summary>
    public sealed class ResumenCobro
    {
        public long IdMiembro { get; }
        public string NombreSocio { get; }
        public long IdMembresia { get; }
        public string NombrePlan { get; }
        public decimal PrecioPlan { get; }
        public int DuracionPlan { get; }
        public string UnidadDuracion { get; }
        public DateTime FechaPago { get; }
        public DateTime? VigenciaInicioActual { get; }
        public DateTime? VigenciaFinActual { get; }
        public DateTime NuevaVigenciaInicio { get; }
        public DateTime NuevaVigenciaFin { get; }
        public bool EsRenovacionAnticipada { get; }

        public decimal Monto
        {
            get { return PrecioPlan; }
        }

        public string Concepto
        {
            get
            {
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "Membresía {0} ({1} {2})",
                    NombrePlan,
                    DuracionPlan,
                    UnidadDuracion);
            }
        }

        public ResumenCobro(
            long idMiembro,
            string nombreSocio,
            long idMembresia,
            string nombrePlan,
            decimal precioPlan,
            int duracionPlan,
            string unidadDuracion,
            DateTime fechaPago,
            DateTime? vigenciaInicioActual,
            DateTime? vigenciaFinActual,
            DateTime nuevaVigenciaInicio,
            DateTime nuevaVigenciaFin)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio debe ser mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan debe ser mayor a cero.");
            }

            if (duracionPlan <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(duracionPlan), "La duración del plan debe ser mayor a cero.");
            }

            CobroReferencia.ValidarMonto(precioPlan);

            IdMiembro = idMiembro;
            NombreSocio = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + idMiembro : nombreSocio.Trim();
            IdMembresia = idMembresia;
            NombrePlan = string.IsNullOrWhiteSpace(nombrePlan) ? "Plan #" + idMembresia : nombrePlan.Trim();
            PrecioPlan = precioPlan;
            DuracionPlan = duracionPlan;
            UnidadDuracion = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
            FechaPago = fechaPago;
            VigenciaInicioActual = vigenciaInicioActual;
            VigenciaFinActual = vigenciaFinActual;
            NuevaVigenciaInicio = nuevaVigenciaInicio;
            NuevaVigenciaFin = nuevaVigenciaFin;
            EsRenovacionAnticipada = vigenciaFinActual.HasValue && vigenciaFinActual.Value > fechaPago;
        }

        public InstantaneaPlanMostrado CrearInstantaneaPlan()
        {
            return new InstantaneaPlanMostrado(
                NombrePlan,
                PrecioPlan,
                DuracionPlan,
                UnidadDuracion,
                NuevaVigenciaInicio,
                NuevaVigenciaFin);
        }
    }

    /// <summary>
    /// Excepción lanzada por el servidor cuando el plan (precio, duración, nombre o estado activo)
    /// o la vigencia resultante cambiaron entre mostrar el resumen y confirmar el cobro.
    /// Ningún cobro se persiste; la UI debe informar y pedir reconfirmar.
    /// </summary>
    public sealed class PlanModificadoDuranteCobroException : InvalidOperationException
    {
        public long IdMembresia { get; }
        public string MotivoCambio { get; }
        public ResumenCobro ResumenActualizado { get; }

        public PlanModificadoDuranteCobroException(
            long idMembresia,
            string motivoCambio,
            ResumenCobro resumenActualizado)
            : base(motivoCambio)
        {
            IdMembresia = idMembresia;
            MotivoCambio = motivoCambio ?? "El plan cambió durante el cobro.";
            ResumenActualizado = resumenActualizado;
        }
    }

    /// <summary>
    /// Comprobante interno (no fiscal) derivado de un pago persistido en dbo.Pagos.
    /// Se puede consultar y reimprimir sin generar nuevos cargos.
    /// </summary>
    public sealed class ComprobanteInterno
    {
        public const string LeyendaNoFiscal = "Comprobante interno (no fiscal) — Sin validez tributaria";
        public const string MedioPagoNoEspecificado = "No especificado";
        public const string OperadorNoRegistrado = "No registrado";

        public long IdPago { get; set; }
        public string Folio { get; set; }
        public string ReferenciaOperacion { get; set; }
        public long? IdMiembro { get; set; }
        public string NombreSocio { get; set; }
        public long IdMembresia { get; set; }
        public string NombrePlan { get; set; }
        public int? DuracionPlan { get; set; }
        public string UnidadDuracion { get; set; }
        public string Concepto { get; set; }
        public DateTime Fecha { get; set; }
        public decimal Monto { get; set; }
        public string MedioPago { get; set; }
        public long? OperadorId { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorNombre { get; set; }
        public DateTime? VigenciaInicio { get; set; }
        public DateTime? VigenciaFin { get; set; }

        public bool EsComprobanteFiscal
        {
            get { return false; }
        }

        public string MedioPagoVisible
        {
            get { return string.IsNullOrWhiteSpace(MedioPago) ? MedioPagoNoEspecificado : MedioPago; }
        }

        public string OperadorVisible
        {
            get
            {
                if (!string.IsNullOrWhiteSpace(OperadorNombre) && !string.IsNullOrWhiteSpace(OperadorUsuario))
                {
                    return string.Equals(OperadorNombre, OperadorUsuario, StringComparison.OrdinalIgnoreCase)
                        ? OperadorNombre
                        : OperadorNombre + " (" + OperadorUsuario + ")";
                }

                if (!string.IsNullOrWhiteSpace(OperadorNombre))
                {
                    return OperadorNombre;
                }

                if (!string.IsNullOrWhiteSpace(OperadorUsuario))
                {
                    return OperadorUsuario;
                }

                return OperadorNoRegistrado;
            }
        }

        public string VigenciaVisible
        {
            get
            {
                if (VigenciaInicio.HasValue && VigenciaFin.HasValue)
                {
                    return string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:dd/MM/yyyy} al {1:dd/MM/yyyy}",
                        VigenciaInicio.Value,
                        VigenciaFin.Value);
                }

                if (VigenciaFin.HasValue)
                {
                    return string.Format(CultureInfo.InvariantCulture, "Hasta {0:dd/MM/yyyy}", VigenciaFin.Value);
                }

                return "No registrada";
            }
        }

        public static string ConstruirConcepto(string nombrePlan, int? duracion, string unidadDuracion)
        {
            string planLimpio = string.IsNullOrWhiteSpace(nombrePlan) ? "Sin Membresía" : nombrePlan.Trim();
            if (duracion.HasValue && duracion.Value > 0 && !string.IsNullOrWhiteSpace(unidadDuracion))
            {
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "Membresía {0} ({1} {2})",
                    planLimpio,
                    duracion.Value,
                    unidadDuracion.Trim());
            }

            return "Membresía " + planLimpio;
        }

        public static ComprobanteInterno DesdePagoRegistrado(
            PagoRegistrado pago,
            DateTime? vigenciaInicio = null,
            DateTime? vigenciaFin = null)
        {
            if (pago == null)
            {
                return null;
            }

            // El folio/comprobante solo existe para pagos con medio de pago registrado.
            bool tieneMedioPago = !string.IsNullOrWhiteSpace(pago.MedioPago);
            string folio = !string.IsNullOrWhiteSpace(pago.FolioComprobante)
                ? pago.FolioComprobante
                : (tieneMedioPago && pago.Id > 0 ? FolioComprobante.Formatear(pago.Id) : null);

            if (string.IsNullOrWhiteSpace(folio))
            {
                return null;
            }

            string nombreSocio = !string.IsNullOrWhiteSpace(pago.NombreSocioHistorico)
                ? pago.NombreSocioHistorico
                : (pago.IdMiembro.HasValue ? "Socio #" + pago.IdMiembro.Value : "Socio desconocido");

            string nombrePlan = !string.IsNullOrWhiteSpace(pago.NombrePlanHistorico)
                ? pago.NombrePlanHistorico
                : "Plan #" + pago.IdMembresia;

            DateTime? inicioEfectivo = pago.VigenciaInicioHistorico ?? vigenciaInicio;
            DateTime? finEfectivo = pago.VigenciaFinHistorico ?? vigenciaFin;

            return new ComprobanteInterno
            {
                IdPago = pago.Id,
                Folio = folio,
                ReferenciaOperacion = pago.ReferenciaOperacion,
                IdMiembro = pago.IdMiembro,
                NombreSocio = nombreSocio,
                IdMembresia = pago.IdMembresia,
                NombrePlan = nombrePlan,
                DuracionPlan = pago.DuracionPlanHistorico,
                UnidadDuracion = pago.UnidadDuracionHistorico,
                Concepto = ConstruirConcepto(nombrePlan, pago.DuracionPlanHistorico, pago.UnidadDuracionHistorico),
                Fecha = pago.Fecha,
                Monto = pago.Monto,
                MedioPago = pago.MedioPago,
                OperadorId = pago.OperadorId,
                OperadorUsuario = pago.OperadorUsuario,
                OperadorNombre = pago.OperadorNombreHistorico,
                VigenciaInicio = inicioEfectivo,
                VigenciaFin = finEfectivo
            };
        }
    }

    /// <summary>
    /// Estados observables de la interfaz de cobro durante preparación, confirmación y guardado.
    /// </summary>
    public enum EstadoInterfazCobro
    {
        Seleccion = 0,
        Resumen = 1,
        EnCurso = 2,
        Confirmado = 3,
        ResultadoIncierto = 4
    }

    /// <summary>
    /// Máquina de estados pura y testeable en memoria para la interfaz de cobro (PagoButWindow).
    /// Distingue Selección, Resumen, En curso (controles bloqueados), Confirmado (muestra comprobante)
    /// y Resultado incierto (impide cobrar de nuevo; ofrece verificar por referencia).
    /// </summary>
    public sealed class CoordinadorEstadoCobro
    {
        public EstadoInterfazCobro EstadoActual { get; private set; }
        public ResumenCobro UltimoResumen { get; private set; }
        public InstantaneaPlanMostrado PlanMostradoPendiente { get; private set; }
        public string MedioPagoSeleccionado { get; private set; }
        public string ReferenciaIncierta { get; private set; }
        public ComprobanteInterno ComprobanteConfirmado { get; private set; }
        public bool EsReintentoConfirmado { get; private set; }
        public bool VerificadoNoExisteEnServidor { get; private set; }
        public string MensajeEstado { get; private set; }
        public string AvisoPlanModificado { get; private set; }

        public bool ControlesEdicionHabilitados
        {
            get { return EstadoActual == EstadoInterfazCobro.Seleccion; }
        }

        public bool PuedeConfirmarResumen
        {
            get { return EstadoActual == EstadoInterfazCobro.Resumen && UltimoResumen != null && !string.IsNullOrWhiteSpace(MedioPagoSeleccionado); }
        }

        public bool PuedeIniciarNuevoCobro
        {
            get { return string.IsNullOrWhiteSpace(ReferenciaIncierta) && (EstadoActual == EstadoInterfazCobro.Seleccion || EstadoActual == EstadoInterfazCobro.Resumen); }
        }

        public bool PuedeVerificarPendiente
        {
            get { return EstadoActual == EstadoInterfazCobro.ResultadoIncierto && !string.IsNullOrWhiteSpace(ReferenciaIncierta); }
        }

        public bool PuedeReintentarMismaReferencia
        {
            get { return EstadoActual == EstadoInterfazCobro.ResultadoIncierto && VerificadoNoExisteEnServidor && !string.IsNullOrWhiteSpace(ReferenciaIncierta); }
        }

        public bool PuedeAnularPendiente
        {
            get { return EstadoActual == EstadoInterfazCobro.ResultadoIncierto && !string.IsNullOrWhiteSpace(ReferenciaIncierta); }
        }

        /// <summary>
        /// Tras anular en el servidor la referencia pendiente (o al recibir confirmación de referencia ya anulada
        /// durante un intento en curso), vuelve a Selección sin resumen previo para permitir un cobro nuevo
        /// (otro medio de pago u otro plan) con una referencia distinta.
        /// </summary>
        public void RegistrarAnulacion(string mensaje)
        {
            if (EstadoActual != EstadoInterfazCobro.EnCurso && EstadoActual != EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("Solo se puede registrar la anulación desde un cobro en curso o con resultado incierto.");
            }

            ReferenciaIncierta = null;
            PlanMostradoPendiente = null;
            UltimoResumen = null;
            MedioPagoSeleccionado = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = null;
            MensajeEstado = mensaje;
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }

        public CoordinadorEstadoCobro()
        {
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }

        public void MostrarResumen(ResumenCobro resumen, string medioPago)
        {
            if (EstadoActual == EstadoInterfazCobro.EnCurso)
            {
                throw new InvalidOperationException("No se puede cambiar el resumen mientras el cobro está en curso.");
            }

            if (EstadoActual == EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("Existe un cobro con resultado incierto pendiente de verificación; no se puede iniciar un nuevo cobro.");
            }

            if (resumen == null)
            {
                throw new ArgumentNullException(nameof(resumen));
            }

            string medioNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            UltimoResumen = resumen;
            PlanMostradoPendiente = resumen.CrearInstantaneaPlan();
            MedioPagoSeleccionado = medioNormalizado;
            AvisoPlanModificado = null;
            MensajeEstado = "Revisa el resumen antes de confirmar el cobro.";
            EstadoActual = EstadoInterfazCobro.Resumen;
        }

        public void VolverASeleccion()
        {
            if (EstadoActual == EstadoInterfazCobro.EnCurso)
            {
                throw new InvalidOperationException("No se puede editar mientras el cobro está en curso.");
            }

            if (EstadoActual == EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("No se puede volver a selección sin verificar la operación incierta.");
            }

            AvisoPlanModificado = null;
            MensajeEstado = null;
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }

        public void IniciarGuardado(string referenciaOperacion = null, string mensaje = null)
        {
            if (EstadoActual != EstadoInterfazCobro.Resumen && EstadoActual != EstadoInterfazCobro.ResultadoIncierto)
            {
                throw new InvalidOperationException("Solo se puede guardar desde Resumen o desde una verificación/reintento de ResultadoIncierto.");
            }

            if (!string.IsNullOrWhiteSpace(referenciaOperacion))
            {
                ReferenciaIncierta = CobroReferencia.Normalizar(referenciaOperacion);
            }

            MensajeEstado = string.IsNullOrWhiteSpace(mensaje) ? "Guardando cobro en el servidor..." : mensaje.Trim();
            EstadoActual = EstadoInterfazCobro.EnCurso;
        }

        public void RegistrarConfirmado(ComprobanteInterno comprobante, bool yaEstabaRegistrado)
        {
            if (comprobante == null)
            {
                throw new ArgumentNullException(nameof(comprobante));
            }

            ComprobanteConfirmado = comprobante;
            EsReintentoConfirmado = yaEstabaRegistrado;
            ReferenciaIncierta = null;
            PlanMostradoPendiente = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = null;
            MensajeEstado = yaEstabaRegistrado
                ? string.Format(CultureInfo.InvariantCulture, "Cobro ya registrado (Folio {0}). No se generó un cargo duplicado.", comprobante.Folio)
                : string.Format(CultureInfo.InvariantCulture, "Cobro confirmado (Folio {0}).", comprobante.Folio);
            EstadoActual = EstadoInterfazCobro.Confirmado;
        }

        public void RegistrarPlanModificado(string motivoCambio, ResumenCobro resumenActualizado)
        {
            ReferenciaIncierta = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = string.IsNullOrWhiteSpace(motivoCambio)
                ? "El plan cambió mientras se confirmaba el cobro. Revisa los nuevos datos y vuelve a confirmar."
                : motivoCambio.Trim();

            if (resumenActualizado != null)
            {
                UltimoResumen = resumenActualizado;
                PlanMostradoPendiente = resumenActualizado.CrearInstantaneaPlan();
                MensajeEstado = "El plan cambió en el servidor. Confirma nuevamente con los datos actualizados.";
                EstadoActual = EstadoInterfazCobro.Resumen;
            }
            else
            {
                UltimoResumen = null;
                PlanMostradoPendiente = null;
                MensajeEstado = "El plan dejó de estar activo. Selecciona otro plan disponible.";
                EstadoActual = EstadoInterfazCobro.Seleccion;
            }
        }

        public void RegistrarResultadoIncierto(
            string referenciaOperacion,
            string detalleError,
            bool verificadoNoExiste = false,
            InstantaneaPlanMostrado planMostrado = null,
            string medioPago = null)
        {
            ReferenciaIncierta = CobroReferencia.Normalizar(referenciaOperacion);
            if (planMostrado != null)
            {
                PlanMostradoPendiente = planMostrado;
            }

            if (!string.IsNullOrWhiteSpace(medioPago))
            {
                MedioPagoSeleccionado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            }

            VerificadoNoExisteEnServidor = verificadoNoExiste;
            MensajeEstado = string.IsNullOrWhiteSpace(detalleError)
                ? "No se recibió confirmación del servidor. Usa «Verificar» antes de reintentar con la misma referencia."
                : detalleError.Trim();
            EstadoActual = EstadoInterfazCobro.ResultadoIncierto;
        }

        public void RegistrarVerificacionNoEncontrado()
        {
            if (string.IsNullOrWhiteSpace(ReferenciaIncierta))
            {
                throw new InvalidOperationException("No existe una referencia pendiente para marcar como no encontrada.");
            }

            VerificadoNoExisteEnServidor = true;
            MensajeEstado = "La referencia aún no figura registrada tras la verificación confirmada. Puedes reintentar con la misma referencia (sin generar un nuevo folio).";
            EstadoActual = EstadoInterfazCobro.ResultadoIncierto;
        }

        public void RegistrarRechazoLimpio(string motivo)
        {
            ReferenciaIncierta = null;
            PlanMostradoPendiente = null;
            VerificadoNoExisteEnServidor = false;
            AvisoPlanModificado = null;
            MensajeEstado = motivo;
            EstadoActual = EstadoInterfazCobro.Seleccion;
        }
    }

    /// <summary>
    /// Solicitud inmutable y validada de cobro de membresía con socio, referencia única de operación,
    /// medio de pago opcional/obligatorio según migración 005 e instantánea del plan mostrado en el resumen.
    /// </summary>
    public sealed class SolicitudCobro
    {
        public long IdMiembro { get; }
        public long IdMembresia { get; }
        public DateTime FechaPago { get; }
        public decimal? Monto { get; }
        public string ReferenciaOperacion { get; }
        public string MedioPago { get; }
        public InstantaneaPlanMostrado PlanMostrado { get; }

        public SolicitudCobro(
            long idMiembro,
            long idMembresia,
            string referenciaOperacion,
            DateTime? fechaPago = null,
            decimal? monto = null,
            string medioPago = null,
            InstantaneaPlanMostrado planMostrado = null)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio del cobro debe ser un identificador válido mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan de membresía debe ser un identificador válido mayor a cero.");
            }

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            if (monto.HasValue)
            {
                CobroReferencia.ValidarMonto(monto.Value);
            }

            string medioPagoNormalizado = null;
            if (medioPago != null)
            {
                medioPagoNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            }

            if (planMostrado != null && monto.HasValue && monto.Value != planMostrado.PrecioPlan)
            {
                throw new ArgumentException(
                    "El importe de la solicitud debe coincidir con el precio del plan mostrado en el resumen.",
                    nameof(monto));
            }

            IdMiembro = idMiembro;
            IdMembresia = idMembresia;
            FechaPago = fechaPago ?? DateTime.Now;
            Monto = monto;
            ReferenciaOperacion = referenciaNormalizada;
            MedioPago = medioPagoNormalizado;
            PlanMostrado = planMostrado;
        }

        /// <summary>
        /// Crea una solicitud de cobro confirmada a partir del resumen previo y con medio de pago obligatorio.
        /// </summary>
        public static SolicitudCobro CrearConfirmada(
            ResumenCobro resumen,
            string medioPago,
            string referenciaOperacion)
        {
            if (resumen == null)
            {
                throw new ArgumentNullException(nameof(resumen));
            }

            string medioNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            return new SolicitudCobro(
                resumen.IdMiembro,
                resumen.IdMembresia,
                referenciaOperacion,
                resumen.FechaPago,
                resumen.PrecioPlan,
                medioNormalizado,
                resumen.CrearInstantaneaPlan());
        }
    }

    /// <summary>
    /// Registro persistido en dbo.Pagos, incluyendo vinculación a socio, referencia única,
    /// medio de pago, folio de comprobante interno, operador e instantánea histórica del plan.
    /// </summary>
    public sealed class PagoRegistrado
    {
        public long Id { get; set; }
        public long? IdMiembro { get; set; }
        public long IdMembresia { get; set; }
        public DateTime Fecha { get; set; }
        public decimal Monto { get; set; }
        public string ReferenciaOperacion { get; set; }
        public string NombreSocioHistorico { get; set; }
        public string NombrePlanHistorico { get; set; }
        public decimal? PrecioPlanHistorico { get; set; }
        public int? DuracionPlanHistorico { get; set; }
        public string UnidadDuracionHistorico { get; set; }
        public string MedioPago { get; set; }
        public long? OperadorId { get; set; }
        public string OperadorUsuario { get; set; }
        public string OperadorNombreHistorico { get; set; }
        public DateTime? VigenciaInicioHistorico { get; set; }
        public DateTime? VigenciaFinHistorico { get; set; }
        public string FolioComprobante { get; set; }

        public bool VinculacionDesconocida
        {
            get { return !IdMiembro.HasValue; }
        }
    }

    /// <summary>
    /// Resultado de RegistrarPagoIdempotente distinguiendo un cobro nuevo de la recuperación
    /// idempotente de un pago ya confirmado.
    /// </summary>
    public sealed class ResultadoRegistroPago
    {
        public bool Exitoso { get; private set; }
        public bool FueReintentoIdempotente { get; private set; }
        public PagoRegistrado Pago { get; private set; }
        public DateTime? VigenciaInicio { get; private set; }
        public DateTime? VigenciaFin { get; private set; }
        public string MotivoFallo { get; private set; }

        public long IdPago
        {
            get { return Pago != null ? Pago.Id : 0L; }
        }

        public string ReferenciaOperacion
        {
            get { return Pago != null ? Pago.ReferenciaOperacion : null; }
        }

        public string FolioComprobante
        {
            get
            {
                if (Pago == null)
                {
                    return null;
                }

                if (!string.IsNullOrWhiteSpace(Pago.FolioComprobante))
                {
                    return Pago.FolioComprobante;
                }

                return !string.IsNullOrWhiteSpace(Pago.MedioPago) && Pago.Id > 0
                    ? Gym_System.Core.FolioComprobante.Formatear(Pago.Id)
                    : null;
            }
        }

        public ComprobanteInterno Comprobante
        {
            get { return Exitoso && Pago != null ? ComprobanteInterno.DesdePagoRegistrado(Pago, VigenciaInicio, VigenciaFin) : null; }
        }

        private ResultadoRegistroPago()
        {
        }

        public static ResultadoRegistroPago CrearNuevo(PagoRegistrado pago, DateTime? vigenciaInicio, DateTime? vigenciaFin)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = true,
                FueReintentoIdempotente = false,
                Pago = pago,
                VigenciaInicio = vigenciaInicio,
                VigenciaFin = vigenciaFin,
                MotivoFallo = null
            };
        }

        public static ResultadoRegistroPago CrearReintento(PagoRegistrado pago, DateTime? vigenciaInicio, DateTime? vigenciaFin)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = true,
                FueReintentoIdempotente = true,
                Pago = pago,
                VigenciaInicio = vigenciaInicio,
                VigenciaFin = vigenciaFin,
                MotivoFallo = null
            };
        }

        public static ResultadoRegistroPago CrearRechazado(string motivo)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = false,
                FueReintentoIdempotente = false,
                Pago = null,
                VigenciaInicio = null,
                VigenciaFin = null,
                MotivoFallo = motivo
            };
        }
    }

    /// <summary>
    /// Clave determinista de un intento de cobro pendiente (socio + plan + importe + fecha)
    /// para conservar la ReferenciaOperacion entre cierres/reaperturas de PagoButWindow.
    /// </summary>
    public sealed class ClaveOperacionCobro : IEquatable<ClaveOperacionCobro>
    {
        public long IdMiembro { get; }
        public long IdMembresia { get; }
        public decimal Monto { get; }
        public DateTime FechaPago { get; }

        public ClaveOperacionCobro(long idMiembro, long idMembresia, decimal monto, DateTime fechaPago)
        {
            IdMiembro = idMiembro;
            IdMembresia = idMembresia;
            Monto = decimal.Round(monto, 2);
            FechaPago = fechaPago;
        }

        public bool Equals(ClaveOperacionCobro other)
        {
            if (ReferenceEquals(other, null))
            {
                return false;
            }

            if (ReferenceEquals(this, other))
            {
                return true;
            }

            return IdMiembro == other.IdMiembro
                && IdMembresia == other.IdMembresia
                && Monto == other.Monto
                && FechaPago == other.FechaPago;
        }

        public override bool Equals(object obj)
        {
            return Equals(obj as ClaveOperacionCobro);
        }

        public override int GetHashCode()
        {
            unchecked
            {
                int hash = 17;
                hash = (hash * 31) + IdMiembro.GetHashCode();
                hash = (hash * 31) + IdMembresia.GetHashCode();
                hash = (hash * 31) + Monto.GetHashCode();
                hash = (hash * 31) + FechaPago.GetHashCode();
                return hash;
            }
        }
    }

    /// <summary>
    /// Registro thread-safe a nivel de aplicación para referencias GUID de cobros pendientes.
    /// Sobrevive al cierre y reapertura de PagoButWindow (por ejemplo tras bloqueo por inactividad).
    /// Riesgo residual documentado: vive en la memoria del proceso local; reiniciar la aplicación
    /// limpia las referencias pendientes no confirmadas.
    /// </summary>
    public sealed class RegistroReferenciasCobroPendientes
    {
        private static readonly RegistroReferenciasCobroPendientes _aplicacion = new RegistroReferenciasCobroPendientes();

        private readonly object _sync = new object();
        private readonly Func<string> _generadorReferencia;
        private readonly Dictionary<ClaveOperacionCobro, string> _pendientes = new Dictionary<ClaveOperacionCobro, string>();
        private readonly Dictionary<ClaveOperacionCobro, string> _mediosPagoPendientes = new Dictionary<ClaveOperacionCobro, string>();
        private readonly Dictionary<ClaveOperacionCobro, InstantaneaPlanMostrado> _planesMostradosPendientes = new Dictionary<ClaveOperacionCobro, InstantaneaPlanMostrado>();

        public static RegistroReferenciasCobroPendientes Aplicacion
        {
            get { return _aplicacion; }
        }

        public RegistroReferenciasCobroPendientes()
            : this(CobroReferencia.GenerarNueva)
        {
        }

        public RegistroReferenciasCobroPendientes(Func<string> generadorReferencia)
        {
            if (generadorReferencia == null)
            {
                throw new ArgumentNullException(nameof(generadorReferencia));
            }

            _generadorReferencia = generadorReferencia;
        }

        public int CantidadPendientes
        {
            get
            {
                lock (_sync)
                {
                    return _pendientes.Count;
                }
            }
        }

        public bool TryObtenerPendiente(ClaveOperacionCobro clave, out string referencia)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                return _pendientes.TryGetValue(clave, out referencia);
            }
        }

        public string ObtenerOCrear(ClaveOperacionCobro clave, out bool eraPendiente)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                string existente;
                if (_pendientes.TryGetValue(clave, out existente) && !string.IsNullOrWhiteSpace(existente))
                {
                    eraPendiente = true;
                    return existente;
                }

                string nueva = CobroReferencia.Normalizar(_generadorReferencia());
                _pendientes[clave] = nueva;
                eraPendiente = false;
                return nueva;
            }
        }

        /// <summary>
        /// Busca cualquier referencia pendiente del socio sin importar plan, importe ni fecha, para que
        /// PagoButWindow consulte siempre el servidor antes de generar un GUID nuevo aunque al reabrir
        /// el diálogo el selector de fecha o el plan hayan cambiado (p. ej. vuelva a DateTime.Today).
        /// </summary>
        public bool TryObtenerPendientePorSocio(long idMiembro, out ClaveOperacionCobro clave, out string referencia)
        {
            lock (_sync)
            {
                foreach (KeyValuePair<ClaveOperacionCobro, string> par in _pendientes)
                {
                    if (par.Key.IdMiembro == idMiembro && !string.IsNullOrWhiteSpace(par.Value))
                    {
                        clave = par.Key;
                        referencia = par.Value;
                        return true;
                    }
                }
            }

            clave = null;
            referencia = null;
            return false;
        }

        /// <summary>
        /// Obtiene o crea una referencia única garantizando que no se genere una nueva referencia
        /// mientras exista otra operación pendiente sin resolver para el mismo socio.
        /// </summary>
        public string ObtenerOCrearUnicaPorSocio(ClaveOperacionCobro clave, out bool eraPendiente)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                string existente;
                if (_pendientes.TryGetValue(clave, out existente) && !string.IsNullOrWhiteSpace(existente))
                {
                    eraPendiente = true;
                    return existente;
                }

                foreach (KeyValuePair<ClaveOperacionCobro, string> par in _pendientes)
                {
                    if (par.Key.IdMiembro == clave.IdMiembro && !string.IsNullOrWhiteSpace(par.Value))
                    {
                        throw new InvalidOperationException(
                            string.Format(
                                CultureInfo.InvariantCulture,
                                "Existe una operación de cobro pendiente sin resolver para el socio #{0} (Ref: {1}). Verifica o reintenta esa referencia antes de iniciar un nuevo cobro.",
                                clave.IdMiembro,
                                par.Value));
                    }
                }

                string nueva = CobroReferencia.Normalizar(_generadorReferencia());
                _pendientes[clave] = nueva;
                eraPendiente = false;
                return nueva;
            }
        }

        public void GuardarMedioPagoPendiente(ClaveOperacionCobro clave, string medioPago)
        {
            if (clave == null || string.IsNullOrWhiteSpace(medioPago))
            {
                return;
            }

            string medioNormalizado = MedioPagoCatalogo.NormalizarYValidar(medioPago);
            lock (_sync)
            {
                if (_pendientes.ContainsKey(clave))
                {
                    _mediosPagoPendientes[clave] = medioNormalizado;
                }
            }
        }

        public bool TryObtenerMedioPagoPendiente(ClaveOperacionCobro clave, out string medioPago)
        {
            medioPago = null;
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                return _mediosPagoPendientes.TryGetValue(clave, out medioPago) && !string.IsNullOrWhiteSpace(medioPago);
            }
        }

        public void GuardarContextoPendiente(
            ClaveOperacionCobro clave,
            string medioPago,
            InstantaneaPlanMostrado planMostrado)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            string medioNormalizado = !string.IsNullOrWhiteSpace(medioPago)
                ? MedioPagoCatalogo.NormalizarYValidar(medioPago)
                : null;

            lock (_sync)
            {
                if (!_pendientes.ContainsKey(clave))
                {
                    return;
                }

                if (medioNormalizado != null)
                {
                    _mediosPagoPendientes[clave] = medioNormalizado;
                }

                if (planMostrado != null)
                {
                    _planesMostradosPendientes[clave] = planMostrado;
                }
            }
        }

        public bool TryObtenerPlanMostradoPendiente(ClaveOperacionCobro clave, out InstantaneaPlanMostrado planMostrado)
        {
            planMostrado = null;
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                return _planesMostradosPendientes.TryGetValue(clave, out planMostrado) && planMostrado != null;
            }
        }

        public bool Confirmar(ClaveOperacionCobro clave)
        {
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                _mediosPagoPendientes.Remove(clave);
                _planesMostradosPendientes.Remove(clave);
                return _pendientes.Remove(clave);
            }
        }

        public bool Descartar(ClaveOperacionCobro clave)
        {
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                _mediosPagoPendientes.Remove(clave);
                _planesMostradosPendientes.Remove(clave);
                return _pendientes.Remove(clave);
            }
        }

        public void LimpiarTodo()
        {
            lock (_sync)
            {
                _pendientes.Clear();
                _mediosPagoPendientes.Clear();
                _planesMostradosPendientes.Clear();
            }
        }
    }

    /// <summary>
    /// Controla el ciclo de vida de la referencia única generada en la UI por intento de cobro,
    /// respaldado por un registro a nivel de aplicación (clave socio+plan+importe+fecha) para
    /// reutilizar la referencia pendiente al reabrir el diálogo tras un cierre o bloqueo por inactividad.
    /// </summary>
    public sealed class ControlReintentoCobro
    {
        private readonly RegistroReferenciasCobroPendientes _registro;
        private ClaveOperacionCobro _claveActiva;
        private string _referenciaActiva;

        public ControlReintentoCobro()
            : this(RegistroReferenciasCobroPendientes.Aplicacion)
        {
        }

        public ControlReintentoCobro(RegistroReferenciasCobroPendientes registro)
        {
            if (registro == null)
            {
                throw new ArgumentNullException(nameof(registro));
            }

            _registro = registro;
        }

        public ControlReintentoCobro(Func<string> generadorReferencia)
            : this(new RegistroReferenciasCobroPendientes(generadorReferencia))
        {
        }

        public string ReferenciaActiva
        {
            get { return _referenciaActiva; }
        }

        public bool TryObtenerReferenciaPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out string referencia)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            return _registro.TryObtenerPendiente(clave, out referencia);
        }

        public bool TryObtenerPendientePorSocio(long idMiembro, out ClaveOperacionCobro clave, out string referencia)
        {
            return _registro.TryObtenerPendientePorSocio(idMiembro, out clave, out referencia);
        }

        public void GuardarMedioPagoPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, string medioPago)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.GuardarMedioPagoPendiente(clave, medioPago);
        }

        public bool TryObtenerMedioPagoPendiente(ClaveOperacionCobro clave, out string medioPago)
        {
            return _registro.TryObtenerMedioPagoPendiente(clave, out medioPago);
        }

        public void GuardarContextoPendiente(
            long idMiembro,
            long idMembresia,
            DateTime fechaPago,
            decimal monto,
            string medioPago,
            InstantaneaPlanMostrado planMostrado)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.GuardarContextoPendiente(clave, medioPago, planMostrado);
        }

        public bool TryObtenerPlanMostradoPendiente(ClaveOperacionCobro clave, out InstantaneaPlanMostrado planMostrado)
        {
            return _registro.TryObtenerPlanMostradoPendiente(clave, out planMostrado);
        }

        public string ObtenerOReutilizarReferenciaUnicaPorSocio(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out bool eraPendiente)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            string referencia = _registro.ObtenerOCrearUnicaPorSocio(clave, out eraPendiente);
            _claveActiva = clave;
            _referenciaActiva = referencia;
            return referencia;
        }

        public string ObtenerOReutilizarReferencia(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            bool eraPendiente;
            return ObtenerOReutilizarReferencia(idMiembro, idMembresia, fechaPago, monto, out eraPendiente);
        }

        public string ObtenerOReutilizarReferencia(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out bool eraPendiente)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            string referencia = _registro.ObtenerOCrear(clave, out eraPendiente);
            _claveActiva = clave;
            _referenciaActiva = referencia;
            return referencia;
        }

        public void ConfirmarCompletado()
        {
            if (_claveActiva != null)
            {
                _registro.Confirmar(_claveActiva);
            }

            _claveActiva = null;
            _referenciaActiva = null;
        }

        public void ConfirmarCompletado(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.Confirmar(clave);
            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }
        }

        public void DescartarPendiente()
        {
            if (_claveActiva != null)
            {
                _registro.Descartar(_claveActiva);
            }

            _claveActiva = null;
            _referenciaActiva = null;
        }

        public void DescartarPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.Descartar(clave);
            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }
        }

        public void Reiniciar()
        {
            DescartarPendiente();
        }

        /// <summary>
        /// Anula en el servidor la referencia pendiente del socio. Solo si la anulación se confirma
        /// (o ya estaba anulada) se libera la pendiente local; si el cobro ya existía, se marca como
        /// completado y se devuelve el pago. Ante cualquier excepción la pendiente se conserva.
        /// </summary>
        public ResultadoAnulacionReferencia AnularPendienteEnServidor(Miembro_Conexion conexion, long idMiembro, string motivo)
        {
            if (conexion == null)
            {
                throw new ArgumentNullException(nameof(conexion));
            }

            ClaveOperacionCobro clave;
            string referencia;
            if (!_registro.TryObtenerPendientePorSocio(idMiembro, out clave, out referencia))
            {
                throw new InvalidOperationException("No existe un cobro pendiente sin resolver para este socio.");
            }

            ResultadoAnulacionReferencia resultado = conexion.AnularReferenciaPendiente(idMiembro, referencia, motivo);
            if (resultado.LiberaReferencia)
            {
                _registro.Descartar(clave);
            }
            else
            {
                _registro.Confirmar(clave);
            }

            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }

            return resultado;
        }
    }

    public class Miembro_Conexion : IRepositorioMiembros
    {
        private readonly string connectionString;

        public ResultadoRegistroPago UltimoResultadoPago { get; private set; }

        public Miembro_Conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        /// <summary>
        /// Constructor con cadena de conexión explícita (seam para pruebas con SQL aislado).
        /// </summary>
        public Miembro_Conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
        }

        public void InsertarMiembro(Miembros_agregar miembro)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.AltaSocio,
                "Registrar nuevo socio");

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarEntidadParaAlta(miembro);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(miembro));
            }

            string estadoNormalizado = !string.IsNullOrWhiteSpace(miembro.Estado)
                ? miembro.Estado.Trim()
                : "Activo";

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            const string query = @"
                        INSERT INTO dbo.Miembros
                          (nombre, telefono, direccion, edad,
                           estado, fechaRegistro, fechaInicio,
                           fechaFin, idMembresia, huella)
                        VALUES
                          (@nombre, @telefono, @direccion, @edad,
                           @estado, @fechaRegistro, @fechaInicio,
                           @fechaFin, @idMembresia, @huella);
                        SELECT CAST(SCOPE_IDENTITY() AS BIGINT);";

                            long nuevoId;
                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value = validacion.NombreNormalizado;
                                command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value = validacion.TelefonoNormalizado;
                                command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value = validacion.DireccionNormalizada;
                                command.Parameters.Add("@edad", SqlDbType.Int).Value = validacion.EdadValidada.Value;
                                command.Parameters.Add("@estado", SqlDbType.NVarChar, MiembrosValidador.EstadoLongitudMaxima).Value = estadoNormalizado;
                                command.Parameters.Add("@fechaRegistro", SqlDbType.DateTime).Value = miembro.FechaRegistro;
                                command.Parameters.Add("@fechaInicio", SqlDbType.DateTime).Value = miembro.FechaInicio.HasValue ? (object)miembro.FechaInicio.Value : DBNull.Value;
                                command.Parameters.Add("@fechaFin", SqlDbType.DateTime).Value = miembro.FechaFin.HasValue ? (object)miembro.FechaFin.Value : DBNull.Value;
                                command.Parameters.Add("@idMembresia", SqlDbType.BigInt).Value = miembro.IdMembresia.HasValue ? (object)miembro.IdMembresia.Value : DBNull.Value;
                                command.Parameters.Add("@huella", SqlDbType.NVarChar, -1).Value =
                                    !string.IsNullOrEmpty(miembro.TemplateHuella)
                                        ? (object)miembro.TemplateHuella
                                        : DBNull.Value;

                                object scalarResult = command.ExecuteScalar();
                                if (scalarResult == null || scalarResult == DBNull.Value)
                                {
                                    throw new InvalidOperationException("No se insertó ninguna fila.");
                                }

                                nuevoId = Convert.ToInt64(scalarResult);
                                if (nuevoId <= 0)
                                {
                                    throw new InvalidOperationException("No se obtuvo un identificador válido para el socio insertado.");
                                }
                            }

                            // Auditoría atómica sin plantilla biométrica ni datos innecesarios
                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioCrear,
                                entidad: "Miembro",
                                entidadId: nuevoId,
                                motivo: null,
                                detalle: "SocioId=" + nuevoId + "; Estado=" + estadoNormalizado,
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            transaccion.Commit();

                            miembro.id = nuevoId;
                            miembro.Nombre = validacion.NombreNormalizado;
                            miembro.Telefono = validacion.TelefonoNormalizado;
                            miembro.Direccion = validacion.DireccionNormalizada;
                            miembro.Edad = validacion.EdadValidada.Value;
                            miembro.Estado = estadoNormalizado;

                            NotificadorCambioMiembro.Notificar();
                        }
                        catch
                        {
                            try { transaccion.Rollback(); } catch { }
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al insertar miembro: " + ex.Message, ex);
                }
            }
        }

        public void ActualizarMiembro(Miembros_agregar miembro)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Editar datos de socio");

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarEntidadParaEdicion(miembro);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(miembro));
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            const string query = @"
                        UPDATE dbo.Miembros
                        SET
                            nombre = @nombre,
                            edad = @edad,
                            direccion = @direccion,
                            telefono = @telefono
                        WHERE id = @id";

                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@id", SqlDbType.BigInt).Value = miembro.id;
                                command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value = validacion.NombreNormalizado;
                                command.Parameters.Add("@edad", SqlDbType.Int).Value = validacion.EdadValidada.Value;
                                command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value = validacion.DireccionNormalizada;
                                command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value = validacion.TelefonoNormalizado;

                                int rowsAffected = command.ExecuteNonQuery();
                                if (rowsAffected <= 0)
                                {
                                    throw new InvalidOperationException("No se actualizó el miembro.");
                                }
                            }

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioEditar,
                                entidad: "Miembro",
                                entidadId: miembro.id,
                                motivo: null,
                                detalle: "SocioId=" + miembro.id + "; Campos=nombre,telefono,direccion,edad",
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            transaccion.Commit();

                            miembro.Nombre = validacion.NombreNormalizado;
                            miembro.Telefono = validacion.TelefonoNormalizado;
                            miembro.Direccion = validacion.DireccionNormalizada;
                            miembro.Edad = validacion.EdadValidada.Value;

                            NotificadorCambioMiembro.Notificar();
                        }
                        catch
                        {
                            try { transaccion.Rollback(); } catch { }
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al actualizar el miembro: " + ex.Message, ex);
                }
            }
        }

        public void ActualizarMiembroCampos(MiembroEdicionSolicitud solicitud)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Editar campos de socio");

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarSolicitudEdicionParcial(solicitud);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(solicitud));
            }

            if (!solicitud.TieneCambios)
            {
                return;
            }

            List<string> asignaciones = new List<string>();
            List<string> camposAudit = new List<string>();
            if (solicitud.ActualizarNombre)
            {
                asignaciones.Add("nombre = @nombre");
                camposAudit.Add("nombre");
            }
            if (solicitud.ActualizarTelefono)
            {
                asignaciones.Add("telefono = @telefono");
                camposAudit.Add("telefono");
            }
            if (solicitud.ActualizarDireccion)
            {
                asignaciones.Add("direccion = @direccion");
                camposAudit.Add("direccion");
            }
            if (solicitud.ActualizarEdad)
            {
                asignaciones.Add("edad = @edad");
                camposAudit.Add("edad");
            }

            string query = "UPDATE dbo.Miembros SET " + string.Join(", ", asignaciones) + " WHERE id = @id";

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@id", SqlDbType.BigInt).Value = solicitud.IdUsuario;

                                if (solicitud.ActualizarNombre)
                                {
                                    command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value =
                                        validacion.NombreNormalizado ?? string.Empty;
                                }
                                if (solicitud.ActualizarTelefono)
                                {
                                    command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value =
                                        validacion.TelefonoNormalizado != null ? (object)validacion.TelefonoNormalizado : DBNull.Value;
                                }
                                if (solicitud.ActualizarDireccion)
                                {
                                    command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value =
                                        validacion.DireccionNormalizada != null ? (object)validacion.DireccionNormalizada : DBNull.Value;
                                }
                                if (solicitud.ActualizarEdad)
                                {
                                    command.Parameters.Add("@edad", SqlDbType.Int).Value =
                                        validacion.EdadValidada.HasValue ? (object)validacion.EdadValidada.Value : DBNull.Value;
                                }

                                int rowsAffected = command.ExecuteNonQuery();
                                if (rowsAffected <= 0)
                                {
                                    throw new InvalidOperationException("No se actualizó el miembro.");
                                }
                            }

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioEditar,
                                entidad: "Miembro",
                                entidadId: solicitud.IdUsuario,
                                motivo: null,
                                detalle: "SocioId=" + solicitud.IdUsuario + "; Campos=" + string.Join(",", camposAudit),
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            transaccion.Commit();

                            NotificadorCambioMiembro.Notificar();
                        }
                        catch
                        {
                            try { transaccion.Rollback(); } catch { }
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al actualizar el miembro: " + ex.Message, ex);
                }
            }
        }

        public DataTable ObtenerMiembros()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar lista de socios");

            DataTable dt = new DataTable();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                string query = @"
            SELECT 
                m.id, 
                m.nombre, 
                m.telefono, 
                m.direccion, 
                m.edad, 
                m.estado, 
                m.fechaRegistro, 
                m.fechaInicio, 
                m.fechaFin, 
                m.idMembresia,
                me.nombre AS NombreMembresia
            FROM Miembros m
            LEFT JOIN Membresias me ON m.idMembresia = me.id";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                {
                    adapter.Fill(dt);
                }
            }

            return dt;
        }

        /// <summary>
        /// Identificadores de socios sin plantilla de huella registrada (solo lectura; no transfiere la plantilla).
        /// Alimenta el filtro "Sin huella" de la lista de miembros.
        /// </summary>
        public HashSet<long> ObtenerIdsSociosSinHuella()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar socios sin huella");

            HashSet<long> ids = new HashSet<long>();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                using (SqlCommand cmd = new SqlCommand(
                    "SELECT id FROM Miembros WHERE huella IS NULL OR LEN(huella) = 0", connection))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        ids.Add(Convert.ToInt64(reader["id"]));
                    }
                }
            }

            return ids;
        }

        /// <summary>
        /// Socios cuyo vencimiento cae entre (hoy - diasPasados) y (hoy + diasFuturos), ambos inclusivos.
        /// Solo lectura y parametrizada; la usa el tablero de inicio ("Vencen esta semana").
        /// </summary>
        public DataTable ObtenerSociosPorVencer(DateTime hoy, int diasPasados, int diasFuturos, bool renovarSesion = true)
        {
            // Los refrescos automáticos (renovarSesion = false) validan sesión y permiso sin contar como actividad del operador.
            if (renovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar socios por vencer");
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerSocios, "Consultar socios por vencer");
            }

            DataTable dt = new DataTable();
            DateTime desde = hoy.Date.AddDays(-Math.Abs(diasPasados));
            DateTime hastaExclusivo = hoy.Date.AddDays(Math.Abs(diasFuturos) + 1);

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                const string query = @"
                    SELECT
                        m.id,
                        m.nombre,
                        m.fechaInicio,
                        m.fechaFin,
                        m.idMembresia,
                        me.nombre AS NombreMembresia,
                        me.precio AS PrecioMembresia
                    FROM Miembros m
                    LEFT JOIN Membresias me ON m.idMembresia = me.id
                    WHERE m.fechaFin >= @Desde AND m.fechaFin < @HastaExclusivo
                    ORDER BY m.fechaFin ASC, m.id ASC";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                {
                    cmd.Parameters.Add("@Desde", SqlDbType.DateTime).Value = desde;
                    cmd.Parameters.Add("@HastaExclusivo", SqlDbType.DateTime).Value = hastaExclusivo;

                    using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                    {
                        adapter.Fill(dt);
                    }
                }
            }

            return dt;
        }

        /// <summary>
        /// Resumen ligero de vigencia (id, nombre, fechaInicio, fechaFin, idMembresia) de hasta 50 socios, sin plantillas
        /// de huella (a diferencia de <see cref="ObtenerUsuarioPorId"/>, que hace SELECT *). Pensado para listas de recepción.
        /// </summary>
        public DataTable ObtenerResumenVigenciaPorIds(IEnumerable<long> ids, bool renovarSesion = true)
        {
            // Sin ids no hay nada que consultar: no se revalida al operador (ni se toca SQL) para nada.
            List<long> lista = (ids ?? new long[0]).Distinct().Take(50).ToList();
            DataTable dt = new DataTable();
            if (lista.Count == 0)
            {
                return dt;
            }

            if (renovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar vigencia de socios");
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerSocios, "Consultar vigencia de socios");
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            using (SqlCommand cmd = new SqlCommand())
            {
                cmd.Connection = connection;
                string[] parametros = new string[lista.Count];
                for (int i = 0; i < lista.Count; i++)
                {
                    parametros[i] = "@Id" + i.ToString(System.Globalization.CultureInfo.InvariantCulture);
                    cmd.Parameters.Add(parametros[i], SqlDbType.BigInt).Value = lista[i];
                }

                cmd.CommandText = "SELECT id, nombre, fechaInicio, fechaFin, idMembresia FROM Miembros WHERE id IN (" + string.Join(", ", parametros) + ")";
                using (SqlDataAdapter da = new SqlDataAdapter(cmd))
                {
                    da.Fill(dt);
                }
            }

            return dt;
        }

        public DataTable ObtenerUsuarioPorId(long idUsuario, bool renovarSesion = true)
        {
            // Las consultas automáticas (renovarSesion = false) validan sesión y permiso sin contar como actividad del operador.
            if (renovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar detalle de socio");
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerSocios, "Consultar detalle de socio");
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                string query = "SELECT * FROM Miembros WHERE id = @Id";
                SqlCommand cmd = new SqlCommand(query, connection);
                cmd.Parameters.AddWithValue("@Id", idUsuario);

                SqlDataAdapter da = new SqlDataAdapter(cmd);
                DataTable dt = new DataTable();
                da.Fill(dt);

                return dt;
            }
        }

        public bool EliminarUsuario(long idUsuario)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EliminarSocio,
                "Eliminar socio");

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    try
                    {
                        string query = "DELETE FROM Miembros WHERE id = @id";
                        int rowsAffected;
                        using (SqlCommand cmd = new SqlCommand(query, connection, transaccion))
                        {
                            cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idUsuario;
                            rowsAffected = cmd.ExecuteNonQuery();
                        }

                        if (rowsAffected <= 0)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioEliminar,
                            entidad: "Miembro",
                            entidadId: idUsuario,
                            motivo: null,
                            detalle: "SocioId=" + idUsuario + "; Operacion=Baja",
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        transaccion.Commit();

                        NotificadorCambioMiembro.Notificar();
                        return true;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Prepara el resumen previo al cobro consultando socio y plan activo en SQL Server y
        /// calculando la nueva vigencia con la misma lógica del servidor (VigenciaCalculador).
        /// Operación de solo lectura (no modifica tablas ni genera pagos).
        /// </summary>
        public ResumenCobro PrepararResumenCobro(long idMiembro, long idMembresia, DateTime fechaPago)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Preparar resumen de cobro");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio del cobro debe ser un identificador válido mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan de membresía debe ser un identificador válido mayor a cero.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();

                DateTime? fechaInicioActual = null;
                DateTime? fechaFinActual = null;
                string nombreSocio = null;
                bool miembroExiste = false;

                const string queryMiembro = "SELECT FechaInicio, FechaFin, nombre FROM dbo.Miembros WHERE Id = @IdMiembro";
                using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, conn))
                {
                    cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            miembroExiste = true;
                            if (!reader.IsDBNull(0))
                                fechaInicioActual = reader.GetDateTime(0);
                            if (!reader.IsDBNull(1))
                                fechaFinActual = reader.GetDateTime(1);
                            if (!reader.IsDBNull(2))
                                nombreSocio = reader.GetString(2);
                        }
                    }
                }

                if (!miembroExiste)
                {
                    throw new InvalidOperationException("No se encontró el socio indicado.");
                }

                int duracion = 0;
                string unidadDuracion = "Meses";
                decimal precioMembresia = 0m;
                string nombreMembresia = null;
                bool membresiaExiste = false;

                const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM dbo.Membresias WHERE Id = @IdMembresia AND activa = 1";
                using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, conn))
                {
                    cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = idMembresia;
                    using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            membresiaExiste = true;
                            duracion = reader.GetInt32(0);
                            unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                            if (!reader.IsDBNull(2))
                                precioMembresia = reader.GetDecimal(2);
                            if (!reader.IsDBNull(3))
                                nombreMembresia = reader.GetString(3);
                        }
                    }
                }

                if (!membresiaExiste)
                {
                    throw new InvalidOperationException("El plan de membresía seleccionado no existe o fue retirado.");
                }

                if (duracion <= 0)
                {
                    throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                }

                string unidadNormalizada = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                var (nuevaInicio, nuevaFin) = VigenciaCalculador.CalcularVigencia(
                    fechaInicioActual,
                    fechaFinActual,
                    fechaPago,
                    duracion,
                    unidadNormalizada);

                return new ResumenCobro(
                    idMiembro,
                    nombreSocio,
                    idMembresia,
                    nombreMembresia,
                    precioMembresia,
                    duracion,
                    unidadNormalizada,
                    fechaPago,
                    fechaInicioActual,
                    fechaFinActual,
                    nuevaInicio,
                    nuevaFin);
            }
        }

        /// <summary>
        /// Registra un pago y actualiza la membresía del miembro de forma atómica, thread-safe e idempotente,
        /// vinculando el pago al socio con referencia única de operación, medio de pago, folio de comprobante
        /// e instantánea histórica del plan, incluyendo el registro de auditoría COBRO_PLAN dentro de la misma transacción SQL.
        /// Consulta la vigencia actual del miembro bajo la misma transacción (con bloqueo UPDLOCK/ROWLOCK)
        /// y calcula la nueva vigencia preservando días activos restantes mediante VigenciaCalculador.
        /// Si se suministra planMostrado y el plan cambió en el servidor, revierte y lanza PlanModificadoDuranteCobroException.
        /// Ante reintento con la misma referencia de operación (o violación del índice UNIQUE SQL),
        /// devuelve el pago existente sin duplicar el cobro ni volver a extender la vigencia.
        /// </summary>
        public bool RegistrarPago(
            long idMiembro,
            long idMembresia,
            DateTime? fechaPago = null,
            decimal? monto = null,
            string referenciaOperacion = null,
            string medioPago = null,
            InstantaneaPlanMostrado planMostrado = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía");

            string referenciaEfectiva = referenciaOperacion == null
                ? CobroReferencia.GenerarNueva()
                : referenciaOperacion;

            SolicitudCobro solicitud = new SolicitudCobro(
                idMiembro,
                idMembresia,
                referenciaEfectiva,
                fechaPago,
                monto,
                medioPago,
                planMostrado);

            ResultadoRegistroPago resultado = RegistrarPagoIdempotenteInterno(solicitud, operador);
            UltimoResultadoPago = resultado;
            return resultado.Exitoso;
        }

        /// <summary>
        /// Ejecuta el cobro idempotente completo devolviendo el detalle del pago nuevo o recuperado.
        /// </summary>
        public ResultadoRegistroPago RegistrarPagoIdempotente(SolicitudCobro solicitud)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía");

            if (solicitud == null)
            {
                throw new ArgumentNullException(nameof(solicitud));
            }

            ResultadoRegistroPago resultado = RegistrarPagoIdempotenteInterno(solicitud, operador);
            UltimoResultadoPago = resultado;
            return resultado;
        }

        private ResultadoRegistroPago RegistrarPagoIdempotenteInterno(SolicitudCobro solicitud, OperadorAutenticado operador)
        {
            // Vincular la referencia al socio fuera de la transacción de pago (migración 007) para
            // que sobreviva a cualquier reversión/timeout e impida anulaciones cruzadas por otro socio.
            AsegurarReferenciaEmitidaInterno(solicitud.IdMiembro, solicitud.ReferenciaOperacion, operador, exigirSocioExistente: false);

            bool violacionUnicidad = false;
            SqlException excepcionUnicidad = null;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        DateTime fechaOperacion = solicitud.FechaPago;
                        bool tieneEsquema005 = TieneEsquemaComprobantes(conn, transaccion);

                        // 1. Consultar miembro bajo bloqueo transaccional (UPDLOCK) para serializar cobros sobre el mismo socio
                        DateTime? fechaInicioActual = null;
                        DateTime? fechaFinActual = null;
                        string nombreSocio = string.Empty;
                        bool miembroExiste = false;

                        const string queryMiembro = "SELECT FechaInicio, FechaFin, nombre FROM Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, conn, transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    miembroExiste = true;
                                    if (!reader.IsDBNull(0))
                                        fechaInicioActual = reader.GetDateTime(0);
                                    if (!reader.IsDBNull(1))
                                        fechaFinActual = reader.GetDateTime(1);
                                    if (!reader.IsDBNull(2))
                                        nombreSocio = reader.GetString(2);
                                }
                            }
                        }

                        // 2. Comprobar si esta ReferenciaOperacion ya fue confirmada previamente (reintento idempotente,
                        //    incluso si el socio fue dado de baja posteriormente o el plan cambió después de confirmarse)
                        PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(conn, transaccion, solicitud.ReferenciaOperacion, tieneEsquema005);
                        if (pagoExistente != null)
                        {
                            ValidarConsistenciaReintento(conn, transaccion, solicitud, pagoExistente, miembroExiste);
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearReintento(
                                pagoExistente,
                                pagoExistente.VigenciaInicioHistorico ?? fechaInicioActual,
                                pagoExistente.VigenciaFinHistorico ?? fechaFinActual);
                        }

                        if (ReferenciaEstaAnuladaInterno(conn, transaccion, solicitud.ReferenciaOperacion))
                        {
                            transaccion.Rollback();
                            throw CrearExcepcionReferenciaAnulada(solicitud.ReferenciaOperacion);
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearRechazado("No se encontró el socio indicado.");
                        }

                        string medioPagoFinal = null;
                        if (tieneEsquema005)
                        {
                            if (string.IsNullOrWhiteSpace(solicitud.MedioPago))
                            {
                                transaccion.Rollback();
                                throw new ArgumentException(
                                    "El medio de pago es obligatorio. Opciones permitidas: " + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ".",
                                    nameof(solicitud));
                            }

                            if (solicitud.PlanMostrado == null)
                            {
                                transaccion.Rollback();
                                throw new ArgumentException(
                                    "Se requiere la instantánea del resumen previo (PlanMostrado) antes de confirmar el cobro.",
                                    nameof(solicitud));
                            }

                            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
                            {
                                transaccion.Rollback();
                                throw new InvalidOperationException("El cobro requiere un operador autenticado válido.");
                            }

                            medioPagoFinal = MedioPagoCatalogo.NormalizarYValidar(solicitud.MedioPago);
                        }
                        else if (!string.IsNullOrWhiteSpace(solicitud.MedioPago))
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException(
                                "La base de datos requiere aplicar database/migrations/005_comprobantes.sql para registrar el medio de pago y emitir comprobantes internos.");
                        }

                        // 3. Consultar duración, unidad, precio y nombre de la membresía activa bajo la transacción
                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0m;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM Membresias WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, conn, transaccion))
                        {
                            cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    membresiaExiste = true;
                                    duracion = reader.GetInt32(0);
                                    unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                                    if (!reader.IsDBNull(2))
                                        precioMembresia = reader.GetDecimal(2);
                                    if (!reader.IsDBNull(3))
                                        nombreMembresia = reader.GetString(3);
                                }
                            }
                        }

                        if (!membresiaExiste)
                        {
                            transaccion.Rollback();
                            if (solicitud.PlanMostrado != null)
                            {
                                throw new PlanModificadoDuranteCobroException(
                                    solicitud.IdMembresia,
                                    "El plan seleccionado fue retirado o dejó de estar activo mientras se confirmaba el cobro. Selecciona otro plan disponible y vuelve a confirmar.",
                                    null);
                            }

                            return ResultadoRegistroPago.CrearRechazado("El plan de membresía no existe o fue retirado.");
                        }

                        if (duracion <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                        }

                        string nombreSocioHistorico = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + solicitud.IdMiembro : nombreSocio.Trim();
                        string nombrePlanHistorico = string.IsNullOrWhiteSpace(nombreMembresia) ? "Plan #" + solicitud.IdMembresia : nombreMembresia.Trim();
                        string unidadDuracionHistorico = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                        decimal montoFinal = solicitud.Monto ?? precioMembresia;
                        CobroReferencia.ValidarMonto(montoFinal);
                        CobroReferencia.ValidarMonto(precioMembresia);

                        // 4. Calcular vigencia atómicamente dentro de la transacción
                        var (nuevaFechaInicio, nuevaFechaFin) = VigenciaCalculador.CalcularVigencia(
                            fechaInicioActual,
                            fechaFinActual,
                            fechaOperacion,
                            duracion,
                            unidadDuracionHistorico
                        );

                        // 4b. Si se mostró un resumen previo, comprobar que el plan y la vigencia no hayan cambiado
                        //     en el servidor antes de persistir el cobro. Si cambiaron, revertir y exigir reconfirmación.
                        if (solicitud.PlanMostrado != null)
                        {
                            string motivoCambio = EvaluarDiferenciasPlanMostrado(
                                solicitud.PlanMostrado,
                                nombrePlanHistorico,
                                precioMembresia,
                                duracion,
                                unidadDuracionHistorico,
                                nuevaFechaInicio,
                                nuevaFechaFin);

                            if (motivoCambio != null)
                            {
                                ResumenCobro resumenActualizado = new ResumenCobro(
                                    solicitud.IdMiembro,
                                    nombreSocioHistorico,
                                    solicitud.IdMembresia,
                                    nombrePlanHistorico,
                                    precioMembresia,
                                    duracion,
                                    unidadDuracionHistorico,
                                    fechaOperacion,
                                    fechaInicioActual,
                                    fechaFinActual,
                                    nuevaFechaInicio,
                                    nuevaFechaFin);

                                transaccion.Rollback();
                                throw new PlanModificadoDuranteCobroException(
                                    solicitud.IdMembresia,
                                    motivoCambio,
                                    resumenActualizado);
                            }
                        }

                        // 5. Insertar registro en dbo.Pagos con socio, referencia única y snapshots históricos (socio, plan, medio, operador, vigencia)
                        //    El índice UNIQUE UX_Pagos_ReferenciaOperacion en SQL Server es la garantía final contra duplicados.
                        long idPagoInsertado = 0L;
                        string folioComprobante = null;
                        long? operadorIdFinal = operador != null ? (long?)operador.Id : null;
                        string operadorUsuarioFinal = operador != null ? operador.Usuario : null;
                        string operadorNombreFinal = operador != null
                            ? (string.IsNullOrWhiteSpace(operador.NombreCompleto) ? operador.Usuario : operador.NombreCompleto.Trim())
                            : null;

                        bool tieneAplicaVigencia = TieneColumnaAplicaVigencia(conn, transaccion);

                        if (tieneEsquema005)
                        {
                            string insertPago005 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico,
                                     VigenciaInicioHistorico, VigenciaFinHistorico, AplicaVigencia)
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico,
                                     @VigenciaInicioHistorico, @VigenciaFinHistorico, 1)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico,
                                     VigenciaInicioHistorico, VigenciaFinHistorico)
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico,
                                     @VigenciaInicioHistorico, @VigenciaFinHistorico)";

                            using (SqlCommand cmdPago = new SqlCommand(insertPago005, conn, transaccion))
                            {
                                cmdPago.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmdPago.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmdPago.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaOperacion;

                                SqlParameter pMonto = cmdPago.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmdPago.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmdPago.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmdPago.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmdPago.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmdPago.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmdPago.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;
                                cmdPago.Parameters.Add("@MedioPago", SqlDbType.NVarChar, MedioPagoCatalogo.LongitudMaxima).Value = medioPagoFinal;
                                cmdPago.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = operadorIdFinal.HasValue ? (object)operadorIdFinal.Value : DBNull.Value;
                                cmdPago.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = !string.IsNullOrWhiteSpace(operadorUsuarioFinal) ? (object)operadorUsuarioFinal : DBNull.Value;
                                cmdPago.Parameters.Add("@OperadorNombreHistorico", SqlDbType.NVarChar, 120).Value = !string.IsNullOrWhiteSpace(operadorNombreFinal) ? (object)operadorNombreFinal : DBNull.Value;
                                cmdPago.Parameters.Add("@VigenciaInicioHistorico", SqlDbType.DateTime).Value = nuevaFechaInicio;
                                cmdPago.Parameters.Add("@VigenciaFinHistorico", SqlDbType.DateTime).Value = nuevaFechaFin;

                                using (SqlDataReader reader = cmdPago.ExecuteReader())
                                {
                                    if (reader.Read())
                                    {
                                        idPagoInsertado = reader.GetInt64(0);
                                        folioComprobante = reader.IsDBNull(1) ? FolioComprobante.Formatear(idPagoInsertado) : reader.GetString(1);
                                    }
                                }
                            }
                        }
                        else
                        {
                            string insertPago003 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     AplicaVigencia)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     1)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico)";

                            using (SqlCommand cmdPago = new SqlCommand(insertPago003, conn, transaccion))
                            {
                                cmdPago.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmdPago.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmdPago.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaOperacion;

                                SqlParameter pMonto = cmdPago.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmdPago.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmdPago.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmdPago.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmdPago.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmdPago.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmdPago.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;

                                object insertedPago = cmdPago.ExecuteScalar();
                                idPagoInsertado = insertedPago != null && insertedPago != DBNull.Value ? Convert.ToInt64(insertedPago) : 0L;
                                folioComprobante = null;
                            }
                        }

                        if (idPagoInsertado <= 0)
                        {
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearRechazado("No se obtuvo un identificador válido para el pago insertado.");
                        }

                        // 6. Actualizar fechas, membresía y estado 'Activo' del miembro
                        const string updateMiembro = @"
                            UPDATE Miembros
                            SET FechaInicio = @Inicio,
                                FechaFin = @Fin,
                                IdMembresia = @IdMembresia,
                                Estado = 'Activo'
                            WHERE Id = @IdMiembro";

                        using (SqlCommand cmdUpdate = new SqlCommand(updateMiembro, conn, transaccion))
                        {
                            cmdUpdate.Parameters.Add("@Inicio", SqlDbType.DateTime).Value = nuevaFechaInicio;
                            cmdUpdate.Parameters.Add("@Fin", SqlDbType.DateTime).Value = nuevaFechaFin;
                            cmdUpdate.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            cmdUpdate.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;

                            int rowsUpdated = cmdUpdate.ExecuteNonQuery();
                            if (rowsUpdated <= 0)
                            {
                                transaccion.Rollback();
                                return ResultadoRegistroPago.CrearRechazado("No se actualizó la vigencia del socio.");
                            }
                        }

                        // 7. Registrar auditoría COBRO_PLAN dentro de la misma transacción atómica
                        string sufijoComprobante = tieneEsquema005
                            ? string.Format(CultureInfo.InvariantCulture, "; MedioPago={0}; Folio={1}", medioPagoFinal, folioComprobante)
                            : string.Empty;

                        string detalleCobro = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}; Ref={5}{6}",
                            solicitud.IdMiembro,
                            solicitud.IdMembresia,
                            nombrePlanHistorico,
                            montoFinal,
                            fechaOperacion,
                            solicitud.ReferenciaOperacion,
                            sufijoComprobante);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroPlan,
                            entidad: "Pago",
                            entidadId: idPagoInsertado,
                            motivo: null,
                            detalle: detalleCobro,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);

                        transaccion.Commit();

                        PagoRegistrado pagoRegistrado = new PagoRegistrado
                        {
                            Id = idPagoInsertado,
                            IdMiembro = solicitud.IdMiembro,
                            IdMembresia = solicitud.IdMembresia,
                            Fecha = fechaOperacion,
                            Monto = montoFinal,
                            ReferenciaOperacion = solicitud.ReferenciaOperacion,
                            NombreSocioHistorico = nombreSocioHistorico,
                            NombrePlanHistorico = nombrePlanHistorico,
                            PrecioPlanHistorico = precioMembresia,
                            DuracionPlanHistorico = duracion,
                            UnidadDuracionHistorico = unidadDuracionHistorico,
                            MedioPago = medioPagoFinal,
                            OperadorId = tieneEsquema005 ? operadorIdFinal : null,
                            OperadorUsuario = tieneEsquema005 ? operadorUsuarioFinal : null,
                            OperadorNombreHistorico = tieneEsquema005 ? operadorNombreFinal : null,
                            VigenciaInicioHistorico = tieneEsquema005 ? (DateTime?)nuevaFechaInicio : null,
                            VigenciaFinHistorico = tieneEsquema005 ? (DateTime?)nuevaFechaFin : null,
                            FolioComprobante = folioComprobante
                        };

                        NotificadorCambioMiembro.Notificar();
                        return ResultadoRegistroPago.CrearNuevo(pagoRegistrado, nuevaFechaInicio, nuevaFechaFin);
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                        excepcionUnicidad = ex;
                    }
                    catch (Exception)
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }

            if (violacionUnicidad)
            {
                return RecuperarPagoTrasViolacionUnicidad(solicitud, excepcionUnicidad);
            }

            return ResultadoRegistroPago.CrearRechazado("No se pudo completar el registro del cobro.");
        }

        private static string EvaluarDiferenciasPlanMostrado(
            InstantaneaPlanMostrado mostrado,
            string nombreActual,
            decimal precioActual,
            int duracionActual,
            string unidadActual,
            DateTime vigenciaInicioActual,
            DateTime vigenciaFinActual)
        {
            List<string> cambios = new List<string>();

            if (precioActual != mostrado.PrecioPlan)
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "precio ({0:0.00} → {1:0.00})",
                    mostrado.PrecioPlan,
                    precioActual));
            }

            if (duracionActual != mostrado.DuracionPlan ||
                !string.Equals(unidadActual, mostrado.UnidadDuracion, StringComparison.OrdinalIgnoreCase))
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "duración ({0} {1} → {2} {3})",
                    mostrado.DuracionPlan,
                    mostrado.UnidadDuracion,
                    duracionActual,
                    unidadActual));
            }

            if (!string.Equals(nombreActual, mostrado.NombrePlan, StringComparison.Ordinal))
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "nombre ('{0}' → '{1}')",
                    mostrado.NombrePlan,
                    nombreActual));
            }

            if (mostrado.NuevaVigenciaFin.HasValue && vigenciaFinActual != mostrado.NuevaVigenciaFin.Value)
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "vigencia final ({0:dd/MM/yyyy} → {1:dd/MM/yyyy})",
                    mostrado.NuevaVigenciaFin.Value,
                    vigenciaFinActual));
            }
            else if (mostrado.NuevaVigenciaInicio.HasValue && vigenciaInicioActual != mostrado.NuevaVigenciaInicio.Value)
            {
                cambios.Add(string.Format(
                    CultureInfo.InvariantCulture,
                    "vigencia inicial ({0:dd/MM/yyyy} → {1:dd/MM/yyyy})",
                    mostrado.NuevaVigenciaInicio.Value,
                    vigenciaInicioActual));
            }

            if (cambios.Count == 0)
            {
                return null;
            }

            return "El plan o la vigencia cambiaron desde que se mostró el resumen: "
                + string.Join(", ", cambios)
                + ". No se realizó el cobro; revisa el resumen actualizado y vuelve a confirmar.";
        }

        /// <summary>
        /// Registra en el servidor (dbo.ReferenciasCobroEmitidas, migración 007) la titularidad de una
        /// referencia de cobro antes del primer intento, de modo que ningún otro socio pueda anularla ni
        /// apropiarse de ella si el intento se revierte o queda con resultado incierto.
        /// </summary>
        public string RegistrarReferenciaPendiente(long idMiembro, string referenciaOperacion)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Registrar referencia pendiente de cobro");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string referencia = CobroReferencia.Normalizar(referenciaOperacion);
            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
            {
                throw new InvalidOperationException("El registro de referencia requiere un operador autenticado válido.");
            }

            AsegurarReferenciaEmitidaInterno(idMiembro, referencia, operador, exigirSocioExistente: true);
            return referencia;
        }

        private void AsegurarReferenciaEmitidaInterno(
            long idMiembro,
            string referencia,
            OperadorAutenticado operador,
            bool exigirSocioExistente)
        {
            if (idMiembro <= 0 || string.IsNullOrWhiteSpace(referencia))
            {
                return;
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                if (!TieneEsquemaTitularidadReferencias(conn, null))
                {
                    return;
                }

                long? socioExistente = LeerSocioReferenciaEmitida(conn, null, referencia, conBloqueoActualizacion: false);
                if (socioExistente.HasValue)
                {
                    if (socioExistente.Value != idMiembro)
                    {
                        throw new ConflictoReferenciaOperacionException(
                            referencia,
                            "La referencia de operación pertenece a otro socio.");
                    }

                    return;
                }

                bool violacionUnicidad = false;
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        socioExistente = LeerSocioReferenciaEmitida(conn, transaccion, referencia, conBloqueoActualizacion: true);
                        if (socioExistente.HasValue)
                        {
                            transaccion.Rollback();
                            if (socioExistente.Value != idMiembro)
                            {
                                throw new ConflictoReferenciaOperacionException(
                                    referencia,
                                    "La referencia de operación pertenece a otro socio.");
                            }

                            return;
                        }

                        bool miembroExiste;
                        using (SqlCommand cmdMiembro = new SqlCommand(
                            "SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.Miembros WHERE id = @IdMiembro) THEN 1 ELSE 0 END;",
                            conn,
                            transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            miembroExiste = Convert.ToInt32(cmdMiembro.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            if (exigirSocioExistente)
                            {
                                throw new InvalidOperationException("No se encontró el socio indicado para registrar la referencia de cobro.");
                            }

                            return;
                        }

                        // Si la referencia ya pertenece a un pago o anulación previa (p. ej. anterior a migración 007),
                        // no crear un registro de emisión contradictorio y validar titularidad.
                        bool tieneEsquema005 = TieneEsquemaComprobantes(conn, transaccion);
                        PagoRegistrado pagoPrevio = LeerPagoPorReferenciaInterno(conn, transaccion, referencia, tieneEsquema005);
                        if (pagoPrevio != null)
                        {
                            bool socioCoincide = SocioCoincideConPago(conn, transaccion, pagoPrevio, idMiembro, miembroExiste);
                            transaccion.Rollback();
                            if (!socioCoincide)
                            {
                                throw new ConflictoReferenciaOperacionException(
                                    referencia,
                                    "La referencia de operación pertenece al cobro de otro socio.");
                            }

                            return;
                        }

                        if (TieneEsquemaAnulaciones(conn, transaccion))
                        {
                            bool anulacionExiste = false;
                            long? socioAnulacion = null;
                            using (SqlCommand cmdAnul = new SqlCommand(
                                "SELECT IdMiembro FROM dbo.ReferenciasCobroAnuladas WITH (READCOMMITTEDLOCK) WHERE ReferenciaOperacion = @Ref;",
                                conn,
                                transaccion))
                            {
                                cmdAnul.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                                using (SqlDataReader reader = cmdAnul.ExecuteReader())
                                {
                                    if (reader.Read())
                                    {
                                        anulacionExiste = true;
                                        socioAnulacion = reader.IsDBNull(0) ? (long?)null : reader.GetInt64(0);
                                    }
                                }
                            }

                            if (anulacionExiste)
                            {
                                transaccion.Rollback();
                                if (!socioAnulacion.HasValue || socioAnulacion.Value != idMiembro)
                                {
                                    throw new ConflictoReferenciaOperacionException(
                                        referencia,
                                        "La referencia de operación fue anulada para otro socio.");
                                }

                                return;
                            }
                        }

                        if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
                        {
                            transaccion.Rollback();
                            return;
                        }

                        using (SqlCommand cmdIns = new SqlCommand(@"
                            INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
                            VALUES (@Ref, @IdMiembro, @OperadorId, @OperadorUsuario);",
                            conn,
                            transaccion))
                        {
                            cmdIns.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                            cmdIns.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            cmdIns.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = operador.Id;
                            cmdIns.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = operador.Usuario;
                            cmdIns.ExecuteNonQuery();
                        }

                        transaccion.Commit();
                        return;
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { if (transaccion.Connection != null) transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                    }
                    catch
                    {
                        try { if (transaccion.Connection != null) transaccion.Rollback(); } catch { }
                        throw;
                    }
                }

                if (violacionUnicidad)
                {
                    long? socioConcurrente = LeerSocioReferenciaEmitida(conn, null, referencia, conBloqueoActualizacion: false);
                    if (socioConcurrente.HasValue && socioConcurrente.Value != idMiembro)
                    {
                        throw new ConflictoReferenciaOperacionException(
                            referencia,
                            "La referencia de operación pertenece a otro socio.");
                    }
                }
            }
        }

        private static bool TieneEsquemaTitularidadReferencias(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand(
                "SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL THEN 1 ELSE 0 END;",
                conn,
                transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        private static long? LeerSocioReferenciaEmitida(
            SqlConnection conn,
            SqlTransaction transaccion,
            string referencia,
            bool conBloqueoActualizacion)
        {
            string hint = conBloqueoActualizacion ? "UPDLOCK, HOLDLOCK" : "READCOMMITTEDLOCK";
            string sql = "SELECT IdMiembro FROM dbo.ReferenciasCobroEmitidas WITH (" + hint + ") WHERE ReferenciaOperacion = @Ref;";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                cmd.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                object res = cmd.ExecuteScalar();
                return res != null && res != DBNull.Value
                    ? (long?)Convert.ToInt64(res, CultureInfo.InvariantCulture)
                    : null;
            }
        }

        /// <summary>
        /// Anula definitivamente en el servidor la referencia de un cobro pendiente sin resolver
        /// (por ejemplo, el intento en efectivo se revirtió y el socio decide pagar con tarjeta o cancelar).
        /// En una sola transacción: bloquea al socio (UPDLOCK, igual que RegistrarPago), busca el pago con
        /// UPDLOCK + HOLDLOCK (lectura bloqueante también bajo READ_COMMITTED_SNAPSHOT, que espera a un cobro
        /// en curso con esa referencia e impide que se inserte después), valida titularidad (auditoría
        /// COBRO_PLAN si IdMiembro es NULL y dbo.ReferenciasCobroEmitidas si no hay pago), y solo si corresponde
        /// al socio inserta la fila en dbo.ReferenciasCobroAnuladas y la auditoría COBRO_ANULAR_REFERENCIA.
        /// Si el pago ya existe, no anula y devuelve el pago para mostrar su comprobante.
        /// </summary>
        public ResultadoAnulacionReferencia AnularReferenciaPendiente(long idMiembro, string referenciaOperacion, string motivo)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Anular cobro pendiente");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string referencia = CobroReferencia.Normalizar(referenciaOperacion);
            string motivoLimpio = motivo == null ? string.Empty : motivo.Trim();
            if (motivoLimpio.Length < 3)
            {
                throw new ArgumentException("Indica el motivo de la anulación (mínimo 3 caracteres).", nameof(motivo));
            }

            if (motivoLimpio.Length > 250)
            {
                motivoLimpio = motivoLimpio.Substring(0, 250);
            }

            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
            {
                throw new InvalidOperationException("La anulación requiere un operador autenticado válido.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        if (!TieneEsquemaAnulaciones(conn, transaccion))
                        {
                            throw new InvalidOperationException(
                                "La base de datos requiere aplicar database/migrations/005_comprobantes.sql (dbo.ReferenciasCobroAnuladas) para anular cobros pendientes.");
                        }

                        // Sin el esquema de titularidad (migración 007) no hay forma de comprobar en el servidor que la
                        // referencia pertenece a este socio: fallar cerrado en lugar de permitir anulaciones cruzadas
                        // en una actualización parcial (005 aplicada sin 007).
                        if (!TieneEsquemaTitularidadReferencias(conn, transaccion))
                        {
                            throw new EsquemaIncompletoException(
                                "007_anulacion_titularidad.sql",
                                "Esquema incompleto: la base de datos no tiene dbo.ReferenciasCobroEmitidas (titularidad de referencias de cobro). " +
                                "Aplica database/migrations/007_anulacion_titularidad.sql antes de anular cobros pendientes; no se anuló nada.");
                        }

                        // 1. Serializar con cualquier cobro del mismo socio (RegistrarPago toma el mismo UPDLOCK)
                        bool miembroExiste;
                        using (SqlCommand cmdLock = new SqlCommand("SELECT id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro;", conn, transaccion))
                        {
                            cmdLock.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            object resMiembro = cmdLock.ExecuteScalar();
                            miembroExiste = resMiembro != null && resMiembro != DBNull.Value;
                        }

                        // 2. Lectura bloqueante del pago por referencia (espera a un INSERT no confirmado y
                        //    mantiene el rango bloqueado hasta el COMMIT para que no se inserte después)
                        bool pagoExiste;
                        using (SqlCommand cmdPago = new SqlCommand(
                            "SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref) THEN 1 ELSE 0 END;",
                            conn,
                            transaccion))
                        {
                            cmdPago.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                            pagoExiste = Convert.ToInt32(cmdPago.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
                        }

                        if (pagoExiste)
                        {
                            PagoRegistrado pago = LeerPagoPorReferenciaInterno(conn, transaccion, referencia, true);
                            bool socioCoincide = SocioCoincideConPago(conn, transaccion, pago, idMiembro, miembroExiste);
                            transaccion.Rollback();
                            if (!socioCoincide)
                            {
                                throw new ConflictoReferenciaOperacionException(
                                    referencia,
                                    "La referencia de operación pertenece al cobro de otro socio; no se anuló ni se muestra su comprobante.");
                            }

                            return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.YaRegistrado, referencia, null, pago);
                        }

                        // 3. ¿Ya anulada? (idempotente solo para el mismo socio)
                        long? idAnulacionPrevia = null;
                        long? socioAnulacionPrevia = null;
                        using (SqlCommand cmdAnulada = new SqlCommand(
                            "SELECT id, IdMiembro FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref;",
                            conn,
                            transaccion))
                        {
                            cmdAnulada.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                            using (SqlDataReader reader = cmdAnulada.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    idAnulacionPrevia = reader.GetInt64(0);
                                    socioAnulacionPrevia = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1);
                                }
                            }
                        }

                        if (idAnulacionPrevia.HasValue)
                        {
                            transaccion.Rollback();
                            if (!socioAnulacionPrevia.HasValue || socioAnulacionPrevia.Value != idMiembro)
                            {
                                throw new ConflictoReferenciaOperacionException(
                                    referencia,
                                    "La referencia de operación fue anulada para otro socio.");
                            }

                            return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.YaAnulada, referencia, idAnulacionPrevia, null);
                        }

                        // 4. Titularidad en servidor (migración 007, obligatoria): rechazar anulaciones cruzadas o sin
                        //    titularidad. El servidor lo refuerza con FK_ReferenciaAnulada_Emision (referencia + socio).
                        long? socioEmitido = LeerSocioReferenciaEmitida(conn, transaccion, referencia, conBloqueoActualizacion: false);
                        if (!socioEmitido.HasValue)
                        {
                            transaccion.Rollback();
                            throw new ConflictoReferenciaOperacionException(
                                referencia,
                                "La referencia de operación no está vinculada a este socio en el servidor y no puede anularse.");
                        }

                        if (socioEmitido.Value != idMiembro)
                        {
                            transaccion.Rollback();
                            throw new ConflictoReferenciaOperacionException(
                                referencia,
                                "La referencia de operación pertenece a otro socio; no se anuló.");
                        }

                        // 5. Registrar la anulación y su auditoría en la misma transacción
                        long idAnulacion;
                        using (SqlCommand cmdIns = new SqlCommand(@"
                            INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
                            OUTPUT INSERTED.id
                            VALUES (@Ref, @IdMiembro, @Motivo, @OperadorId, @OperadorUsuario);",
                            conn,
                            transaccion))
                        {
                            cmdIns.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                            cmdIns.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            cmdIns.Parameters.Add("@Motivo", SqlDbType.NVarChar, 250).Value = motivoLimpio;
                            cmdIns.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = operador.Id;
                            cmdIns.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = operador.Usuario;
                            idAnulacion = Convert.ToInt64(cmdIns.ExecuteScalar(), CultureInfo.InvariantCulture);
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroAnularReferencia,
                            entidad: "ReferenciaCobro",
                            entidadId: idAnulacion,
                            motivo: motivoLimpio,
                            detalle: string.Format(CultureInfo.InvariantCulture, "SocioId={0}; Ref={1}", idMiembro, referencia),
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);
                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);

                        transaccion.Commit();
                        return ResultadoAnulacionReferencia.Crear(EstadoAnulacionReferencia.Anulada, referencia, idAnulacion, null);
                    }
                    catch (Exception)
                    {
                        try { if (transaccion.Connection != null) transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        private static bool TieneEsquemaAnulaciones(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL THEN 1 ELSE 0 END;", conn, transaccion))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        /// <summary>
        /// Lectura bloqueante (UPDLOCK + HOLDLOCK, válida bajo RCSI) de si la referencia fue anulada:
        /// espera a una anulación en curso y mantiene el rango bloqueado hasta el fin del cobro.
        /// </summary>
        private static bool ReferenciaEstaAnuladaInterno(SqlConnection conn, SqlTransaction transaccion, string referencia)
        {
            if (string.IsNullOrWhiteSpace(referencia) || !TieneEsquemaAnulaciones(conn, transaccion))
            {
                return false;
            }

            using (SqlCommand cmd = new SqlCommand(
                "SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref) THEN 1 ELSE 0 END;",
                conn,
                transaccion))
            {
                cmd.Parameters.Add("@Ref", SqlDbType.NVarChar, 64).Value = referencia;
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) == 1;
            }
        }

        private static ReferenciaCobroAnuladaException CrearExcepcionReferenciaAnulada(string referencia)
        {
            return new ReferenciaCobroAnuladaException(
                referencia,
                string.Format(
                    CultureInfo.InvariantCulture,
                    "La referencia de operación {0} fue anulada y no puede cobrarse. Prepara un resumen nuevo para registrar el cobro.",
                    referencia));
        }

        private static bool TieneEsquemaComprobantes(SqlConnection conn, SqlTransaction transaccion)
        {
            const string sql = "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NOT NULL THEN 1 ELSE 0 END;";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                object res = cmd.ExecuteScalar();
                return res != null && res != DBNull.Value && Convert.ToInt32(res, CultureInfo.InvariantCulture) == 1;
            }
        }

        private static bool TieneColumnaAplicaVigencia(SqlConnection conn, SqlTransaction transaccion)
        {
            const string sql = "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'AplicaVigencia') IS NOT NULL THEN 1 ELSE 0 END;";
            using (SqlCommand cmd = new SqlCommand(sql, conn, transaccion))
            {
                object res = cmd.ExecuteScalar();
                return res != null && res != DBNull.Value && Convert.ToInt32(res, CultureInfo.InvariantCulture) == 1;
            }
        }

        /// <summary>
        /// Consulta un pago persistido por su ReferenciaOperacion única usando lectura bloqueante
        /// (WITH READCOMMITTEDLOCK) para no devolver vacío prematuramente bajo READ_COMMITTED_SNAPSHOT
        /// mientras una transacción concurrente con la misma referencia sigue en curso.
        /// </summary>
        public PagoRegistrado ObtenerPagoPorReferencia(string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar cobro por referencia de operación");

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                return LeerPagoPorReferenciaInterno(conn, null, referenciaNormalizada, tieneEsquema005);
            }
        }

        /// <summary>
        /// Verifica de forma bloqueante si una operación de cobro pendiente de un socio ya quedó confirmada.
        /// Adquiere UPDLOCK sobre la fila del socio (esperando a cualquier transacción de cobro en curso
        /// incluso antes de insertar en dbo.Pagos) y lee dbo.Pagos con WITH (READCOMMITTEDLOCK), evitando
        /// lecturas vacías prematuras bajo READ_COMMITTED_SNAPSHOT (RCSI).
        /// </summary>
        public PagoRegistrado VerificarPagoPendiente(long idMiembro, string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Verificar cobro pendiente con lectura confirmada");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        bool tieneEsquema005 = TieneEsquemaComprobantes(conn, transaccion);

                        // Espera a cualquier RegistrarPagoIdempotente en curso sobre este socio (incluso bajo RCSI).
                        const string lockMiembro = "SELECT Id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMiembro";
                        using (SqlCommand cmdLock = new SqlCommand(lockMiembro, conn, transaccion))
                        {
                            cmdLock.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                            cmdLock.ExecuteScalar();
                        }

                        PagoRegistrado pago = LeerPagoPorReferenciaInterno(conn, transaccion, referenciaNormalizada, tieneEsquema005);
                        transaccion.Commit();
                        return pago;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Consulta el historial de pagos vinculados a un socio ordenados del más reciente al más antiguo.
        /// Reservado a administración (PermisoOperacion.VerReportesIngresos, igual que los reportes de #24).
        /// </summary>
        public List<PagoRegistrado> ObtenerPagosPorMiembro(long idMiembro)
        {
            Autorizacion.Exigir(
                PermisoOperacion.VerReportesIngresos,
                "Consultar historial de pagos del socio");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            List<PagoRegistrado> lista = new List<PagoRegistrado>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                string query = tieneEsquema005
                    ? @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        p.NombreSocioHistorico,
                        COALESCE(p.NombrePlanHistorico, m.nombre) AS NombrePlanHistorico,
                        p.PrecioPlanHistorico,
                        p.DuracionPlanHistorico,
                        p.UnidadDuracionHistorico,
                        p.MedioPago,
                        p.OperadorId,
                        p.OperadorUsuario,
                        p.OperadorNombreHistorico,
                        p.VigenciaInicioHistorico,
                        p.VigenciaFinHistorico,
                        p.FolioComprobante
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Membresias AS m ON p.IdMembresia = m.id
                    WHERE p.IdMiembro = @IdMiembro
                    ORDER BY p.Fecha DESC, p.id DESC"
                    : @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        p.NombreSocioHistorico,
                        COALESCE(p.NombrePlanHistorico, m.nombre) AS NombrePlanHistorico,
                        p.PrecioPlanHistorico,
                        p.DuracionPlanHistorico,
                        p.UnidadDuracionHistorico
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Membresias AS m ON p.IdMembresia = m.id
                    WHERE p.IdMiembro = @IdMiembro
                    ORDER BY p.Fecha DESC, p.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(MapearPagoRegistrado(reader, tieneEsquema005));
                        }
                    }
                }
            }

            return lista;
        }

        /// <summary>
        /// Consulta en modo solo lectura los comprobantes internos de un socio para reconsulta/reimpresión
        /// desde recepción o administración sin generar cargos nuevos.
        /// Solo incluye pagos con medio de pago y folio emitido.
        /// </summary>
        public List<ComprobanteInterno> ObtenerComprobantesPorMiembro(long idMiembro)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobantes internos del socio");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            List<ComprobanteInterno> lista = new List<ComprobanteInterno>();
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return lista;
                }

                string query = ConstruirSelectComprobante(true)
                    + " WHERE p.IdMiembro = @IdMiembro AND p.MedioPago IS NOT NULL AND p.FolioComprobante IS NOT NULL ORDER BY p.Fecha DESC, p.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(MapearComprobanteInterno(reader, true));
                        }
                    }
                }
            }

            return lista;
        }

        /// <summary>
        /// Consulta en modo solo lectura un comprobante interno por el Id del pago (sin generar otro cargo).
        /// Devuelve null para pagos legados sin medio de pago/folio.
        /// </summary>
        public ComprobanteInterno ObtenerComprobantePorPagoId(long idPago)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobante interno por identificador de pago");

            if (idPago <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idPago), "El identificador del pago debe ser mayor a cero.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return null;
                }

                string query = ConstruirSelectComprobante(true)
                    + " WHERE p.id = @IdPago AND p.MedioPago IS NOT NULL AND p.FolioComprobante IS NOT NULL";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdPago", SqlDbType.BigInt).Value = idPago;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            return MapearComprobanteInterno(reader, true);
                        }
                    }
                }
            }

            return null;
        }

        /// <summary>
        /// Consulta en modo solo lectura un comprobante interno por su ReferenciaOperacion única (sin generar otro cargo).
        /// Devuelve null para pagos legados sin medio de pago/folio.
        /// </summary>
        public ComprobanteInterno ObtenerComprobantePorReferencia(string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobante interno por referencia de operación");

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return null;
                }

                string query = ConstruirSelectComprobante(true)
                    + " WHERE p.ReferenciaOperacion = @ReferenciaOperacion AND p.MedioPago IS NOT NULL AND p.FolioComprobante IS NOT NULL";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaNormalizada;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            return MapearComprobanteInterno(reader, true);
                        }
                    }
                }
            }

            return null;
        }

        /// <summary>
        /// Consulta en modo solo lectura un comprobante interno por su folio legible (ej. COMP-000001).
        /// </summary>
        public ComprobanteInterno ObtenerComprobantePorFolio(string folio)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar comprobante interno por folio");

            if (string.IsNullOrWhiteSpace(folio))
            {
                throw new ArgumentException("El folio del comprobante es obligatorio.", nameof(folio));
            }

            string folioLimpio = folio.Trim().ToUpperInvariant();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                if (!tieneEsquema005)
                {
                    return null;
                }

                string query = ConstruirSelectComprobante(true)
                    + " WHERE p.FolioComprobante = @Folio AND p.MedioPago IS NOT NULL";
                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Folio", SqlDbType.NVarChar, 32).Value = folioLimpio;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            return MapearComprobanteInterno(reader, true);
                        }
                    }
                }
            }

            return null;
        }

        private static string ConstruirSelectComprobante(bool tieneEsquema005)
        {
            if (tieneEsquema005)
            {
                return @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        COALESCE(p.NombreSocioHistorico, mi.nombre, N'Socio desconocido') AS NombreSocio,
                        COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombrePlan,
                        COALESCE(p.DuracionPlanHistorico, me.duracion) AS DuracionPlan,
                        COALESCE(p.UnidadDuracionHistorico, me.unidadDuracion) AS UnidadDuracion,
                        p.MedioPago,
                        p.OperadorId,
                        p.OperadorUsuario AS OperadorUsuario,
                        COALESCE(p.OperadorNombreHistorico, p.OperadorUsuario) AS OperadorNombre,
                        p.VigenciaInicioHistorico,
                        p.VigenciaFinHistorico,
                        p.FolioComprobante
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Miembros AS mi ON p.IdMiembro = mi.id
                    LEFT JOIN dbo.Membresias AS me ON p.IdMembresia = me.id";
                // Sin JOIN a dbo.Operadores: el rol de la app no puede leer cuentas (#39); el comprobante usa la instantánea histórica del pago.
            }

            return @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    COALESCE(p.NombreSocioHistorico, mi.nombre, N'Socio desconocido') AS NombreSocio,
                    COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombrePlan,
                    COALESCE(p.DuracionPlanHistorico, me.duracion) AS DuracionPlan,
                    COALESCE(p.UnidadDuracionHistorico, me.unidadDuracion) AS UnidadDuracion
                FROM dbo.Pagos AS p
                LEFT JOIN dbo.Miembros AS mi ON p.IdMiembro = mi.id
                LEFT JOIN dbo.Membresias AS me ON p.IdMembresia = me.id";
        }

        private static ComprobanteInterno MapearComprobanteInterno(SqlDataReader reader, bool tieneEsquema005)
        {
            long idPago = reader.GetInt64(0);
            long? idMiembro = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1);
            long idMembresia = reader.GetInt64(2);
            DateTime fecha = reader.GetDateTime(3);
            decimal monto = reader.GetDecimal(4);
            string referencia = reader.IsDBNull(5) ? null : reader.GetString(5);
            string nombreSocio = reader.IsDBNull(6) ? "Socio desconocido" : reader.GetString(6);
            string nombrePlan = reader.IsDBNull(7) ? "Sin Membresía" : reader.GetString(7);
            int? duracion = reader.IsDBNull(8) ? (int?)null : reader.GetInt32(8);
            string unidad = reader.IsDBNull(9) ? null : reader.GetString(9);

            string medioPago = null;
            long? operadorId = null;
            string operadorUsuario = null;
            string operadorNombre = null;
            DateTime? vigInicio = null;
            DateTime? vigFin = null;
            string folio = null;

            if (tieneEsquema005)
            {
                medioPago = reader.IsDBNull(10) ? null : reader.GetString(10);
                operadorId = reader.IsDBNull(11) ? (long?)null : reader.GetInt64(11);
                operadorUsuario = reader.IsDBNull(12) ? null : reader.GetString(12);
                operadorNombre = reader.IsDBNull(13) ? null : reader.GetString(13);
                vigInicio = reader.IsDBNull(14) ? (DateTime?)null : reader.GetDateTime(14);
                vigFin = reader.IsDBNull(15) ? (DateTime?)null : reader.GetDateTime(15);
                folio = reader.IsDBNull(16) ? null : reader.GetString(16);
            }

            return new ComprobanteInterno
            {
                IdPago = idPago,
                Folio = folio,
                ReferenciaOperacion = referencia,
                IdMiembro = idMiembro,
                NombreSocio = nombreSocio,
                IdMembresia = idMembresia,
                NombrePlan = nombrePlan,
                DuracionPlan = duracion,
                UnidadDuracion = unidad,
                Concepto = ComprobanteInterno.ConstruirConcepto(nombrePlan, duracion, unidad),
                Fecha = fecha,
                Monto = monto,
                MedioPago = medioPago,
                OperadorId = operadorId,
                OperadorUsuario = operadorUsuario,
                OperadorNombre = operadorNombre,
                VigenciaInicio = vigInicio,
                VigenciaFin = vigFin
            };
        }

        private ResultadoRegistroPago RecuperarPagoTrasViolacionUnicidad(SolicitudCobro solicitud, SqlException excepcionOriginal)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                bool tieneEsquema005 = TieneEsquemaComprobantes(conn, null);
                PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(conn, null, solicitud.ReferenciaOperacion, tieneEsquema005);
                if (pagoExistente == null)
                {
                    throw excepcionOriginal;
                }

                DateTime? fechaInicioActual = null;
                DateTime? fechaFinActual = null;
                bool miembroExiste = false;
                const string queryVigencia = "SELECT FechaInicio, FechaFin FROM dbo.Miembros WHERE Id = @IdMiembro";
                using (SqlCommand cmdVig = new SqlCommand(queryVigencia, conn))
                {
                    cmdVig.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                    using (SqlDataReader reader = cmdVig.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            miembroExiste = true;
                            if (!reader.IsDBNull(0))
                                fechaInicioActual = reader.GetDateTime(0);
                            if (!reader.IsDBNull(1))
                                fechaFinActual = reader.GetDateTime(1);
                        }
                    }
                }

                ValidarConsistenciaReintento(conn, null, solicitud, pagoExistente, miembroExiste);
                return ResultadoRegistroPago.CrearReintento(
                    pagoExistente,
                    pagoExistente.VigenciaInicioHistorico ?? fechaInicioActual,
                    pagoExistente.VigenciaFinHistorico ?? fechaFinActual);
            }
        }

        private static PagoRegistrado LeerPagoPorReferenciaInterno(
            SqlConnection conn,
            SqlTransaction transaccion,
            string referenciaNormalizada,
            bool tieneEsquema005 = false)
        {
            // WITH (READCOMMITTEDLOCK) fuerza lectura confirmada bloqueante incluso cuando la base
            // usa READ_COMMITTED_SNAPSHOT (RCSI), esperando a que termine cualquier inserción en curso
            // con la misma referencia antes de responder.
            string query = tieneEsquema005
                ? @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    p.NombreSocioHistorico,
                    p.NombrePlanHistorico,
                    p.PrecioPlanHistorico,
                    p.DuracionPlanHistorico,
                    p.UnidadDuracionHistorico,
                    p.MedioPago,
                    p.OperadorId,
                    p.OperadorUsuario,
                    p.OperadorNombreHistorico,
                    p.VigenciaInicioHistorico,
                    p.VigenciaFinHistorico,
                    p.FolioComprobante
                FROM dbo.Pagos AS p WITH (READCOMMITTEDLOCK)
                WHERE p.ReferenciaOperacion = @ReferenciaOperacion"
                : @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    p.NombreSocioHistorico,
                    p.NombrePlanHistorico,
                    p.PrecioPlanHistorico,
                    p.DuracionPlanHistorico,
                    p.UnidadDuracionHistorico
                FROM dbo.Pagos AS p WITH (READCOMMITTEDLOCK)
                WHERE p.ReferenciaOperacion = @ReferenciaOperacion";

            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaNormalizada;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (reader.Read())
                    {
                        return MapearPagoRegistrado(reader, tieneEsquema005);
                    }
                }
            }

            return null;
        }

        private static PagoRegistrado MapearPagoRegistrado(SqlDataReader reader, bool tieneEsquema005 = false)
        {
            long id = reader.GetInt64(0);
            PagoRegistrado pago = new PagoRegistrado
            {
                Id = id,
                IdMiembro = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1),
                IdMembresia = reader.GetInt64(2),
                Fecha = reader.GetDateTime(3),
                Monto = reader.GetDecimal(4),
                ReferenciaOperacion = reader.IsDBNull(5) ? null : reader.GetString(5),
                NombreSocioHistorico = reader.IsDBNull(6) ? null : reader.GetString(6),
                NombrePlanHistorico = reader.IsDBNull(7) ? null : reader.GetString(7),
                PrecioPlanHistorico = reader.IsDBNull(8) ? (decimal?)null : reader.GetDecimal(8),
                DuracionPlanHistorico = reader.IsDBNull(9) ? (int?)null : reader.GetInt32(9),
                UnidadDuracionHistorico = reader.IsDBNull(10) ? null : reader.GetString(10),
                FolioComprobante = null
            };

            if (tieneEsquema005)
            {
                pago.MedioPago = reader.IsDBNull(11) ? null : reader.GetString(11);
                pago.OperadorId = reader.IsDBNull(12) ? (long?)null : reader.GetInt64(12);
                pago.OperadorUsuario = reader.IsDBNull(13) ? null : reader.GetString(13);
                pago.OperadorNombreHistorico = reader.IsDBNull(14) ? null : reader.GetString(14);
                pago.VigenciaInicioHistorico = reader.IsDBNull(15) ? (DateTime?)null : reader.GetDateTime(15);
                pago.VigenciaFinHistorico = reader.IsDBNull(16) ? (DateTime?)null : reader.GetDateTime(16);
                pago.FolioComprobante = reader.IsDBNull(17) ? null : reader.GetString(17);
            }

            return pago;
        }

        private static bool SocioCoincideConPago(
            SqlConnection conn,
            SqlTransaction transaccion,
            PagoRegistrado pago,
            long idMiembroSolicitado,
            bool miembroExiste)
        {
            if (pago == null)
            {
                return false;
            }

            // Si el pago perdió su vínculo (IdMiembro NULL por ON DELETE SET NULL tras la baja del socio),
            // no basta con que el socio solicitado tampoco exista: se exige demostrar con la auditoría
            // inmutable COBRO_PLAN que el pago se registró para ese mismo socio. Así nunca se devuelve
            // como propio el pago de otro socio dado de baja.
            return pago.IdMiembro.HasValue
                ? pago.IdMiembro.Value == idMiembroSolicitado
                : !miembroExiste && SocioOriginalVerificadoPorAuditoria(conn, transaccion, pago.Id, idMiembroSolicitado, pago.ReferenciaOperacion);
        }

        private static void ValidarConsistenciaReintento(
            SqlConnection conn,
            SqlTransaction transaccion,
            SolicitudCobro solicitud,
            PagoRegistrado pagoExistente,
            bool miembroExiste)
        {
            bool socioCoincide = SocioCoincideConPago(conn, transaccion, pagoExistente, solicitud.IdMiembro, miembroExiste);
            bool planCoincide = pagoExistente.IdMembresia == solicitud.IdMembresia;
            bool montoCoincide = !solicitud.Monto.HasValue || pagoExistente.Monto == solicitud.Monto.Value;
            bool medioPagoCoincide = string.IsNullOrWhiteSpace(solicitud.MedioPago)
                || string.IsNullOrWhiteSpace(pagoExistente.MedioPago)
                || string.Equals(pagoExistente.MedioPago, solicitud.MedioPago, StringComparison.OrdinalIgnoreCase);

            if (!socioCoincide || !planCoincide || !montoCoincide || !medioPagoCoincide)
            {
                throw new ConflictoReferenciaOperacionException(
                    solicitud.ReferenciaOperacion,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "La referencia de operación '{0}' ya pertenece a otro cobro registrado (PagoId={1}, SocioId={2}, PlanId={3}, Monto={4:0.00}).",
                        solicitud.ReferenciaOperacion,
                        pagoExistente.Id,
                        pagoExistente.IdMiembro.HasValue ? pagoExistente.IdMiembro.Value.ToString(CultureInfo.InvariantCulture) : "Desconocido",
                        pagoExistente.IdMembresia,
                        pagoExistente.Monto));
            }
        }

        private static bool SocioOriginalVerificadoPorAuditoria(
            SqlConnection conn,
            SqlTransaction transaccion,
            long idPago,
            long idMiembroSolicitado,
            string referenciaPago)
        {
            // Se leen TODOS los eventos COBRO_PLAN del pago, sin filtrar por resultado: un evento ERROR o
            // DENEGADO, o un segundo EXITOSO, sobre un pago confirmado es una contradicción y debe hacer
            // fallar la verificación (#35). El socio y la referencia se comprueban en
            // CobroAuditoriaTitularidad. El evento legítimo se inserta en la misma transacción que el
            // pago, que ya se leyó confirmado, así que no hace falta una lectura bloqueante adicional.
            // TOP (2) basta: dos eventos ya son una contradicción.
            const string query = @"
                SELECT TOP (2) resultado, detalle
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N'COBRO_PLAN'
                  AND entidad = N'Pago'
                  AND entidadId = @IdPago";

            List<EventoCobroPlanAuditado> eventos = new List<EventoCobroPlanAuditado>();
            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@IdPago", SqlDbType.BigInt).Value = idPago;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        eventos.Add(new EventoCobroPlanAuditado(
                            reader.IsDBNull(0) ? null : reader.GetString(0),
                            reader.IsDBNull(1) ? null : reader.GetString(1)));
                    }
                }
            }

            return CobroAuditoriaTitularidad.EsTitularVerificado(eventos, idMiembroSolicitado, referenciaPago);
        }

        private static bool EsErrorClaveDuplicada(SqlException ex)
        {
            if (ex == null)
            {
                return false;
            }

            if (ex.Number == 2601 || ex.Number == 2627)
            {
                return true;
            }

            foreach (SqlError error in ex.Errors)
            {
                if (error.Number == 2601 || error.Number == 2627)
                {
                    return true;
                }
            }

            return false;
        }

        public int ActualizarEstadosMasivo(DateTime? fechaReferencia = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Actualizar estados de vigencia masivo");

            DateTime fecha = fechaReferencia ?? DateTime.Now;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        const string query = @"
                            UPDATE Miembros
                            SET estado = CASE
                                WHEN fechaInicio <= @fecha AND fechaFin >= @fecha THEN 'Activo'
                                ELSE 'Inactivo'
                            END
                            WHERE fechaInicio IS NOT NULL AND fechaFin IS NOT NULL";

                        int affected;
                        using (SqlCommand command = new SqlCommand(query, conn, transaccion))
                        {
                            command.Parameters.Add("@fecha", SqlDbType.DateTime).Value = fecha;
                            affected = command.ExecuteNonQuery();
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioActualizarEstadosMasivo,
                            entidad: "Miembro",
                            entidadId: null,
                            motivo: null,
                            detalle: string.Format(
                                CultureInfo.InvariantCulture,
                                "FilasActualizadas={0}; FechaReferencia={1:yyyy-MM-dd}; Operador={2}",
                                affected,
                                fecha,
                                operador.Usuario),
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);
                        transaccion.Commit();

                        NotificadorCambioMiembro.Notificar();
                        return affected;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        public List<Miembros_agregar> ObtenerTodosLosMiembros()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar vigencias de socios");

            List<Miembros_agregar> lista = new List<Miembros_agregar>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                string query = "SELECT id, fechaInicio, fechaFin FROM miembros";
                SqlCommand command = new SqlCommand(query, conn);
                SqlDataReader reader = command.ExecuteReader();

                while (reader.Read())
                {
                    lista.Add(new Miembros_agregar
                    {
                        id = Convert.ToInt64(reader["id"]),
                        FechaInicio = reader["fechaInicio"] != DBNull.Value ? (DateTime?)Convert.ToDateTime(reader["fechaInicio"]) : null,
                        FechaFin = reader["fechaFin"] != DBNull.Value ? (DateTime?)Convert.ToDateTime(reader["fechaFin"]) : null
                    });
                }
            }

            return lista;
        }

        public void ActualizarEstadoMiembro(long id, string nuevoEstado)
        {
            Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Actualizar estado de socio");

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                string query = "UPDATE miembros SET estado = @estado WHERE id = @id";
                SqlCommand command = new SqlCommand(query, conn);
                command.Parameters.AddWithValue("@estado", nuevoEstado);
                command.Parameters.AddWithValue("@id", id);
                command.ExecuteNonQuery();
                NotificadorCambioMiembro.Notificar();
            }
        }

        /// <summary>
        /// Registra únicamente el asiento histórico de pago en dbo.Pagos (sin extender vigencia),
        /// exigiendo socio válido, referencia única de operación, instantánea histórica del plan,
        /// medio de pago y operador (cuando migración 005 está aplicada), con idempotencia por
        /// ReferenciaOperacion y auditoría atómica COBRO_PLAN.
        /// </summary>
        public bool RegistrarPagoHistorial(
            long idMembresia,
            DateTime fechaPago,
            decimal monto,
            long? idMiembro = null,
            string referenciaOperacion = null,
            string medioPago = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Registrar historial de cobro de plan");

            if (!idMiembro.HasValue || idMiembro.Value <= 0)
            {
                throw new ArgumentException(
                    "Cada cobro nuevo requiere un socio válido (idMiembro > 0).",
                    nameof(idMiembro));
            }

            string referenciaEfectiva = referenciaOperacion == null
                ? CobroReferencia.GenerarNueva()
                : referenciaOperacion;

            SolicitudCobro solicitud = new SolicitudCobro(
                idMiembro.Value,
                idMembresia,
                referenciaEfectiva,
                fechaPago,
                monto,
                medioPago);

            // Vincular la referencia al socio fuera de la transacción de pago (migración 007) para
            // que sobreviva a cualquier reversión/timeout e impida anulaciones cruzadas por otro socio.
            AsegurarReferenciaEmitidaInterno(solicitud.IdMiembro, solicitud.ReferenciaOperacion, operador, exigirSocioExistente: false);

            bool violacionUnicidad = false;
            SqlException excepcionUnicidad = null;

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    try
                    {
                        bool tieneEsquema005 = TieneEsquemaComprobantes(connection, transaccion);

                        bool miembroExiste = false;
                        string nombreSocio = string.Empty;
                        const string queryMiembro = "SELECT nombre FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, connection, transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    miembroExiste = true;
                                    if (!reader.IsDBNull(0))
                                        nombreSocio = reader.GetString(0);
                                }
                            }
                        }

                        PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(connection, transaccion, solicitud.ReferenciaOperacion, tieneEsquema005);
                        if (pagoExistente != null)
                        {
                            ValidarConsistenciaReintento(connection, transaccion, solicitud, pagoExistente, miembroExiste);
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearReintento(pagoExistente, null, null);
                            return true;
                        }

                        if (ReferenciaEstaAnuladaInterno(connection, transaccion, solicitud.ReferenciaOperacion))
                        {
                            transaccion.Rollback();
                            throw CrearExcepcionReferenciaAnulada(solicitud.ReferenciaOperacion);
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("No se encontró el socio indicado.");
                            return false;
                        }

                        string medioPagoFinal = null;
                        if (tieneEsquema005)
                        {
                            if (string.IsNullOrWhiteSpace(solicitud.MedioPago))
                            {
                                transaccion.Rollback();
                                throw new ArgumentException(
                                    "El medio de pago es obligatorio. Opciones permitidas: " + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ".",
                                    nameof(medioPago));
                            }

                            if (operador == null || operador.Id <= 0 || string.IsNullOrWhiteSpace(operador.Usuario))
                            {
                                transaccion.Rollback();
                                throw new InvalidOperationException("El cobro requiere un operador autenticado válido.");
                            }

                            medioPagoFinal = MedioPagoCatalogo.NormalizarYValidar(solicitud.MedioPago);
                        }
                        else if (!string.IsNullOrWhiteSpace(solicitud.MedioPago))
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException(
                                "La base de datos requiere aplicar database/migrations/005_comprobantes.sql para registrar el medio de pago.");
                        }

                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0m;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, connection, transaccion))
                        {
                            cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    membresiaExiste = true;
                                    duracion = reader.GetInt32(0);
                                    unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                                    if (!reader.IsDBNull(2))
                                        precioMembresia = reader.GetDecimal(2);
                                    if (!reader.IsDBNull(3))
                                        nombreMembresia = reader.GetString(3);
                                }
                            }
                        }

                        if (!membresiaExiste)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("El plan de membresía no existe o fue retirado.");
                            return false;
                        }

                        if (duracion <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                        }

                        string nombreSocioHistorico = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + solicitud.IdMiembro : nombreSocio.Trim();
                        string nombrePlanHistorico = string.IsNullOrWhiteSpace(nombreMembresia) ? "Plan #" + solicitud.IdMembresia : nombreMembresia.Trim();
                        string unidadDuracionHistorico = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                        decimal montoFinal = solicitud.Monto.Value;

                        long idPago = 0L;
                        string folioComprobante = null;
                        long? operadorIdFinal = operador != null ? (long?)operador.Id : null;
                        string operadorUsuarioFinal = operador != null ? operador.Usuario : null;
                        string operadorNombreFinal = operador != null
                            ? (string.IsNullOrWhiteSpace(operador.NombreCompleto) ? operador.Usuario : operador.NombreCompleto.Trim())
                            : null;

                        bool tieneAplicaVigencia = TieneColumnaAplicaVigencia(connection, transaccion);

                        if (tieneEsquema005)
                        {
                            string query005 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, AplicaVigencia)
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico, 0)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
                                OUTPUT INSERTED.id, INSERTED.FolioComprobante
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     @MedioPago, @OperadorId, @OperadorUsuario, @OperadorNombreHistorico)";

                            using (SqlCommand cmd = new SqlCommand(query005, connection, transaccion))
                            {
                                cmd.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = solicitud.FechaPago;

                                SqlParameter pMonto = cmd.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmd.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmd.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmd.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmd.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;
                                cmd.Parameters.Add("@MedioPago", SqlDbType.NVarChar, MedioPagoCatalogo.LongitudMaxima).Value = medioPagoFinal;
                                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = operadorIdFinal.Value;
                                cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value = operadorUsuarioFinal;
                                cmd.Parameters.Add("@OperadorNombreHistorico", SqlDbType.NVarChar, 120).Value = operadorNombreFinal;

                                using (SqlDataReader reader = cmd.ExecuteReader())
                                {
                                    if (reader.Read())
                                    {
                                        idPago = reader.GetInt64(0);
                                        folioComprobante = reader.IsDBNull(1) ? null : reader.GetString(1);
                                    }
                                }
                            }
                        }
                        else
                        {
                            string query003 = tieneAplicaVigencia
                                ? @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                     AplicaVigencia)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico,
                                     0)"
                                : @"
                                INSERT INTO dbo.Pagos
                                    (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                     NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                                OUTPUT INSERTED.id
                                VALUES
                                    (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                     @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico)";

                            using (SqlCommand cmd = new SqlCommand(query003, connection, transaccion))
                            {
                                cmd.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                                cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = solicitud.FechaPago;

                                SqlParameter pMonto = cmd.Parameters.Add("@Monto", SqlDbType.Decimal);
                                pMonto.Precision = 10;
                                pMonto.Scale = 2;
                                pMonto.Value = montoFinal;

                                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                                cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                                cmd.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                                SqlParameter pPrecioHist = cmd.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                                pPrecioHist.Precision = 10;
                                pPrecioHist.Scale = 2;
                                pPrecioHist.Value = precioMembresia;

                                cmd.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                                cmd.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;

                                object inserted = cmd.ExecuteScalar();
                                idPago = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                            }
                        }

                        if (idPago <= 0)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("No se obtuvo un identificador válido para el pago insertado.");
                            return false;
                        }

                        string sufijoComp = tieneEsquema005
                            ? string.Format(CultureInfo.InvariantCulture, "; MedioPago={0}; Folio={1}", medioPagoFinal, folioComprobante)
                            : string.Empty;

                        string detalle = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}; Ref={5}{6}",
                            solicitud.IdMiembro,
                            solicitud.IdMembresia,
                            nombrePlanHistorico,
                            montoFinal,
                            solicitud.FechaPago,
                            solicitud.ReferenciaOperacion,
                            sufijoComp);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroPlan,
                            entidad: "Pago",
                            entidadId: idPago,
                            motivo: null,
                            detalle: detalle,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        transaccion.Commit();

                        UltimoResultadoPago = ResultadoRegistroPago.CrearNuevo(
                            new PagoRegistrado
                            {
                                Id = idPago,
                                IdMiembro = solicitud.IdMiembro,
                                IdMembresia = solicitud.IdMembresia,
                                Fecha = solicitud.FechaPago,
                                Monto = montoFinal,
                                ReferenciaOperacion = solicitud.ReferenciaOperacion,
                                NombreSocioHistorico = nombreSocioHistorico,
                                NombrePlanHistorico = nombrePlanHistorico,
                                PrecioPlanHistorico = precioMembresia,
                                DuracionPlanHistorico = duracion,
                                UnidadDuracionHistorico = unidadDuracionHistorico,
                                MedioPago = medioPagoFinal,
                                OperadorId = tieneEsquema005 ? operadorIdFinal : null,
                                OperadorUsuario = tieneEsquema005 ? operadorUsuarioFinal : null,
                                OperadorNombreHistorico = tieneEsquema005 ? operadorNombreFinal : null,
                                FolioComprobante = folioComprobante
                            },
                            null,
                            null);

                        return true;
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                        excepcionUnicidad = ex;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }

            if (violacionUnicidad)
            {
                UltimoResultadoPago = RecuperarPagoTrasViolacionUnicidad(solicitud, excepcionUnicidad);
                return UltimoResultadoPago.Exitoso;
            }

            return false;
        }

        /// <summary>
        /// Obtiene la plantilla biométrica (XML) asociada a un miembro desde la base de datos.
        /// La huella se almacena como NVARCHAR(MAX) en formato XML serializado por el SDK DigitalPersona.
        /// </summary>
        /// <param name="idMiembro">Identificador único del miembro (columna id en tabla Miembros).</param>
        /// <returns>Cadena XML de la huella, o null si no se encuentra o es nula.</returns>
        public string ObtenerHuella(long idMiembro)
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Consultar plantilla biométrica de socio");

            string plantillaHuella = null;
            string query = "SELECT huella FROM Miembros WHERE id = @id";

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                SqlCommand cmd = new SqlCommand(query, conn);
                cmd.Parameters.AddWithValue("@id", idMiembro);

                conn.Open();

                var result = cmd.ExecuteScalar();
                if (result != null && result != DBNull.Value)
                {
                    plantillaHuella = result.ToString();
                }
            }

            return plantillaHuella;
        }
    }
}
