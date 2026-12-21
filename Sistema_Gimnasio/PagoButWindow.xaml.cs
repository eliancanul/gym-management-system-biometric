using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Data;
using System.Globalization;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Gym_System.Core;
using Gym_System.Data;

namespace Sistema_Gimnasio
{
    public partial class PagoButWindow : Window
    {
        private readonly long _idMiembro;
        private readonly ControlReintentoCobro _controlReintento;
        private readonly CoordinadorEstadoCobro _coordinador = new CoordinadorEstadoCobro();
        private readonly Func<Miembro_Conexion> _crearMiembroConexion;
        private readonly Func<Membresias_conexion> _crearMembresiasConexion;
        private readonly Func<string, string, MessageBoxButton, MessageBoxImage, MessageBoxResult> _mostrarMensaje;
        private bool _cobroEnCurso;
        private bool _modoTactil;

        // Presentación táctil (PagoButWindow.Tactil.cs). Son métodos parciales: si ese archivo no se compila
        // (p. ej. una prueba que compila este archivo suelto) las llamadas desaparecen y la vista clásica no cambia.
        partial void ConfigurarModoTactil();
        partial void ActualizarVistaTactil();

        internal CoordinadorEstadoCobro Coordinador => _coordinador;
        internal bool CobroEnCurso => _cobroEnCurso;

        public PagoButWindow(long idMiembro)
            : this(idMiembro, false)
        {
        }

        /// <summary>
        /// <paramref name="modoTactil"/>: misma ventana y misma secuencia de cobro, con presentación táctil a pantalla completa
        /// (ver PagoButWindow.Tactil.cs).
        /// </summary>
        public PagoButWindow(long idMiembro, bool modoTactil)
            : this(
                idMiembro,
                modoTactil,
                new ControlReintentoCobro(),
                () => new Miembro_Conexion(),
                () => new Membresias_conexion(),
                (mensaje, titulo, botones, icono) => MessageBox.Show(mensaje, titulo, botones, icono))
        {
        }

        internal PagoButWindow(
            long idMiembro,
            ControlReintentoCobro controlReintento,
            Func<Miembro_Conexion> crearMiembroConexion,
            Func<Membresias_conexion> crearMembresiasConexion,
            Func<string, string, MessageBoxButton, MessageBoxImage, MessageBoxResult> mostrarMensaje)
            : this(idMiembro, false, controlReintento, crearMiembroConexion, crearMembresiasConexion, mostrarMensaje)
        {
        }

        private PagoButWindow(
            long idMiembro,
            bool modoTactil,
            ControlReintentoCobro controlReintento,
            Func<Miembro_Conexion> crearMiembroConexion,
            Func<Membresias_conexion> crearMembresiasConexion,
            Func<string, string, MessageBoxButton, MessageBoxImage, MessageBoxResult> mostrarMensaje)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Abrir cobro de plan");
            _controlReintento = controlReintento ?? throw new ArgumentNullException(nameof(controlReintento));
            _crearMiembroConexion = crearMiembroConexion ?? throw new ArgumentNullException(nameof(crearMiembroConexion));
            _crearMembresiasConexion = crearMembresiasConexion ?? throw new ArgumentNullException(nameof(crearMembresiasConexion));
            _mostrarMensaje = mostrarMensaje ?? throw new ArgumentNullException(nameof(mostrarMensaje));

            InitializeComponent();
            _idMiembro = idMiembro;
            _modoTactil = modoTactil;

            CargarDatosSocio();
            CargarComboMembresias();
            CargarComboMediosPago();
            datePickerPago.SelectedDate = DateTime.Today;
            RestaurarOperacionPendiente();
            if (_modoTactil)
            {
                ConfigurarModoTactil();
            }

            ActualizarInterfazEstado();
        }

        private void CargarDatosSocio()
        {
            try
            {
                Miembro_Conexion conexion = _crearMiembroConexion();
                DataTable dt = conexion.ObtenerUsuarioPorId(_idMiembro);
                if (dt != null && dt.Rows.Count > 0)
                {
                    DataRow row = dt.Rows[0];
                    string nombre = row["nombre"] != DBNull.Value ? row["nombre"].ToString() : ("Socio #" + _idMiembro);
                    DateTime? finActual = row.Table.Columns.Contains("fechaFin") && row["fechaFin"] != DBNull.Value
                        ? (DateTime?)Convert.ToDateTime(row["fechaFin"])
                        : null;

                    txtSocioEncabezado.Text = string.Format(CultureInfo.CurrentCulture, "Socio: {0} (ID #{1})", nombre, _idMiembro);
                    txtVigenciaActual.Text = finActual.HasValue
                        ? string.Format(CultureInfo.CurrentCulture, "Vigencia actual hasta: {0:dd/MM/yyyy}", finActual.Value)
                        : "Vigencia actual: Sin membresía activa";
                }
                else
                {
                    txtSocioEncabezado.Text = "Socio #" + _idMiembro;
                    txtVigenciaActual.Text = "Vigencia actual: No encontrada";
                }
            }
            catch
            {
                txtSocioEncabezado.Text = "Socio #" + _idMiembro;
                txtVigenciaActual.Text = "Vigencia actual: No disponible";
            }
        }

        private void CargarComboMediosPago()
        {
            cmbMedioPago.ItemsSource = MedioPagoCatalogo.ObtenerOpciones();
            cmbMedioPago.SelectedIndex = -1;
        }

        /// <summary>
        /// Si existe un intento de cobro pendiente para este socio (respuesta incierta y ventana cerrada,
        /// por ejemplo, por bloqueo de inactividad), restaura su plan, fecha y medio de pago y coloca la
        /// interfaz en estado de resultado incierto para verificar primero en el servidor.
        /// </summary>
        private void RestaurarOperacionPendiente()
        {
            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (!_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                return;
            }

            datePickerPago.SelectedDate = clavePendiente.FechaPago;
            List<Membresias_agregar> membresias = cmbMembresias.ItemsSource as List<Membresias_agregar>;
            if (membresias != null)
            {
                Membresias_agregar planPendiente = membresias.Find(m => m.id == clavePendiente.IdMembresia);
                if (planPendiente != null)
                {
                    cmbMembresias.SelectedItem = planPendiente;
                }
            }

            string medioGuardado;
            if (_controlReintento.TryObtenerMedioPagoPendiente(clavePendiente, out medioGuardado))
            {
                SeleccionarMedioPagoEnCombo(medioGuardado);
            }

            InstantaneaPlanMostrado planMostradoPendiente;
            _controlReintento.TryObtenerPlanMostradoPendiente(clavePendiente, out planMostradoPendiente);

            string descripcionPlan = planMostradoPendiente != null
                ? string.Format(
                    CultureInfo.CurrentCulture,
                    "{0} ({1} {2}), monto {3:C}",
                    planMostradoPendiente.NombrePlan,
                    planMostradoPendiente.DuracionPlan,
                    planMostradoPendiente.UnidadDuracion,
                    planMostradoPendiente.PrecioPlan)
                : string.Format(
                    CultureInfo.CurrentCulture,
                    "Plan #{0}, monto {1:C}",
                    clavePendiente.IdMembresia,
                    clavePendiente.Monto);

            _coordinador.RegistrarResultadoIncierto(
                referenciaPendiente,
                string.Format(
                    CultureInfo.CurrentCulture,
                    "Existe un cobro pendiente sin resolver para este socio ({0}, fecha {1:dd/MM/yyyy}{2}). No se puede iniciar un nuevo cobro; verifica su estado en el servidor antes de reintentar con la misma referencia.",
                    descripcionPlan,
                    clavePendiente.FechaPago,
                    !string.IsNullOrWhiteSpace(medioGuardado) ? ", medio " + medioGuardado : string.Empty),
                verificadoNoExiste: false,
                planMostrado: planMostradoPendiente,
                medioPago: medioGuardado);
        }

        private void SeleccionarMedioPagoEnCombo(string medioPago)
        {
            if (string.IsNullOrWhiteSpace(medioPago))
            {
                return;
            }

            IReadOnlyList<string> opciones = cmbMedioPago.ItemsSource as IReadOnlyList<string>;
            if (opciones == null)
            {
                return;
            }

            for (int i = 0; i < opciones.Count; i++)
            {
                if (string.Equals(opciones[i], medioPago, StringComparison.OrdinalIgnoreCase))
                {
                    cmbMedioPago.SelectedIndex = i;
                    return;
                }
            }
        }

        private void CargarComboMembresias()
        {
            try
            {
                Membresias_conexion conexion = _crearMembresiasConexion();
                List<Membresias_agregar> membresias = conexion.ObtenerMembresiasActivas();
                cmbMembresias.ItemsSource = membresias;
                cmbMembresias.DisplayMemberPath = "Nombre";
                cmbMembresias.SelectedValuePath = "id";
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                _mostrarMensaje("Error al cargar membresías: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void cmbMembresias_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            if (cmbMembresias.SelectedItem is Membresias_agregar seleccionada)
            {
                txtPrecio.Text = seleccionada.Precio.ToString("C", CultureInfo.CurrentCulture);
            }
            else
            {
                txtPrecio.Text = string.Empty;
            }
        }

        private void datePickerPago_SelectedDateChanged(object sender, SelectionChangedEventArgs e)
        {
            // Reservado para mantener sincronía si el operador cambia la fecha en estado Selección.
        }

        private void btnRevisarResumen_Click(object sender, RoutedEventArgs e)
        {
            if (_cobroEnCurso)
            {
                return;
            }

            // Mientras exista una referencia pendiente sin resolver para este socio, no permitir
            // preparar ni generar un cobro nuevo.
            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                RestaurarOperacionPendiente();
                ActualizarInterfazEstado();
                return;
            }

            Membresias_agregar seleccionada = cmbMembresias.SelectedItem as Membresias_agregar;
            if (seleccionada == null)
            {
                _mostrarMensaje("Selecciona una membresía.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            string medioSeleccionado = cmbMedioPago.SelectedItem as string;
            if (string.IsNullOrWhiteSpace(medioSeleccionado))
            {
                _mostrarMensaje(
                    "Selecciona el medio de pago (" + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ").",
                    "Medio de pago obligatorio",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            DateTime fechaPago = datePickerPago.SelectedDate ?? DateTime.Today;

            try
            {
                Miembro_Conexion conexion = _crearMiembroConexion();
                ResumenCobro resumen = conexion.PrepararResumenCobro(_idMiembro, seleccionada.id, fechaPago);
                _coordinador.MostrarResumen(resumen, medioSeleccionado);
                ActualizarInterfazEstado();
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                _mostrarMensaje("No se pudo preparar el resumen de cobro: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                CargarComboMembresias();
            }
        }

        private void btnModificarResumen_Click(object sender, RoutedEventArgs e)
        {
            if (_cobroEnCurso)
            {
                return;
            }

            _coordinador.VolverASeleccion();
            ActualizarInterfazEstado();
        }

        private async void btnVerificarCobro_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarVerificacionCobroAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("verificar el cobro pendiente", ex);
            }
        }

        private async Task EjecutarVerificacionCobroAsync()
        {
            if (_cobroEnCurso)
            {
                return;
            }

            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (!_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                _coordinador.RegistrarRechazoLimpio("No se encontró ninguna referencia pendiente para verificar.");
                ActualizarInterfazEstado();
                return;
            }

            _cobroEnCurso = true;
            _coordinador.IniciarGuardado(referenciaPendiente, "Verificando en el servidor si el cobro ya quedó registrado...");
            ActualizarInterfazEstado();

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Verificar estado de cobro pendiente");
                Miembro_Conexion conexion = _crearMiembroConexion();

                // Verificación bloqueante (UPDLOCK en Miembros + READCOMMITTEDLOCK en Pagos) para
                // esperar a cualquier transacción de cobro en curso incluso bajo READ_COMMITTED_SNAPSHOT.
                PagoRegistrado pagoPrevio = await Task.Run(() =>
                    conexion.VerificarPagoPendiente(_idMiembro, referenciaPendiente)
                    ?? conexion.ObtenerPagoPorReferencia(referenciaPendiente));
                if (pagoPrevio != null)
                {
                    _controlReintento.ConfirmarCompletado(
                        clavePendiente.IdMiembro,
                        clavePendiente.IdMembresia,
                        clavePendiente.FechaPago,
                        clavePendiente.Monto);
                    BiometricApp.BiometricCache.Invalidar();

                    ComprobanteInterno comprobante = ComprobanteInterno.DesdePagoRegistrado(pagoPrevio);
                    if (comprobante != null)
                    {
                        _coordinador.RegistrarConfirmado(comprobante, yaEstabaRegistrado: true);
                        ActualizarInterfazEstado();
                        return;
                    }

                    _mostrarMensaje(
                        string.Format(
                            CultureInfo.CurrentCulture,
                            "Cobro ya registrado (Pago #{0}, Ref: {1}). No se realizó un nuevo cargo ni se volvió a extender la vigencia.",
                            pagoPrevio.Id,
                            pagoPrevio.ReferenciaOperacion),
                        "Cobro ya registrado",
                        MessageBoxButton.OK,
                        MessageBoxImage.Information);
                    this.Close();
                    return;
                }

                _coordinador.RegistrarVerificacionNoEncontrado();
                ActualizarInterfazEstado();
            }
            catch (AutorizacionException ex)
            {
                _coordinador.RegistrarResultadoIncierto(referenciaPendiente, ex.Message, verificadoNoExiste: false);
                ActualizarInterfazEstado();
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                _coordinador.RegistrarResultadoIncierto(
                    referenciaPendiente,
                    "No se pudo verificar el cobro en el servidor: " + ex.Message + " Intenta verificar nuevamente cuando se restablezca la conexión.",
                    verificadoNoExiste: false);
                ActualizarInterfazEstado();
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        /// <summary>
        /// Cancela definitivamente en el servidor la referencia del cobro pendiente (p. ej. el intento en
        /// efectivo se revirtió y el socio prefiere pagar con tarjeta, cambiar de plan o no pagar). Solo si
        /// el servidor confirma la anulación se libera la pendiente y se permite un cobro nuevo; si el cobro
        /// ya estaba registrado, no se anula y se muestra su comprobante.
        /// </summary>
        private async void btnAnularPendiente_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarAnulacionPendienteAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("anular el cobro pendiente", ex);
            }
        }

        private async Task EjecutarAnulacionPendienteAsync()
        {
            if (_cobroEnCurso)
            {
                return;
            }

            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            if (!_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
            {
                _coordinador.RegistrarRechazoLimpio("No hay ningún cobro pendiente que anular para este socio.");
                ActualizarInterfazEstado();
                return;
            }

            MessageBoxResult confirmacion = _mostrarMensaje(
                string.Format(
                    CultureInfo.CurrentCulture,
                    "Se anulará definitivamente en el servidor la referencia pendiente {0}.\n\n" +
                    "Si el cobro ya quedó registrado no se anulará y se mostrará su comprobante. " +
                    "Si se anula, no se realizará ningún cargo con ella y podrás cobrar con otro medio de pago u otro plan.\n\n¿Continuar?",
                    referenciaPendiente),
                "Anular cobro pendiente",
                MessageBoxButton.YesNo,
                MessageBoxImage.Question);
            if (confirmacion != MessageBoxResult.Yes)
            {
                return;
            }

            _cobroEnCurso = true;
            _coordinador.IniciarGuardado(referenciaPendiente, "Anulando en el servidor la referencia pendiente...");
            ActualizarInterfazEstado();

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Anular cobro pendiente");
                Miembro_Conexion conexion = _crearMiembroConexion();
                ResultadoAnulacionReferencia resultado = await Task.Run(() =>
                    _controlReintento.AnularPendienteEnServidor(
                        conexion,
                        _idMiembro,
                        "Cobro pendiente cancelado en recepción (cambio de medio de pago, de plan o cancelación del socio)"));

                if (resultado.LiberaReferencia)
                {
                    _coordinador.RegistrarAnulacion(string.Format(
                        CultureInfo.CurrentCulture,
                        "Cobro pendiente anulado (Ref: {0}). No se realizó ningún cargo. Selecciona plan y medio de pago para un cobro nuevo.",
                        resultado.ReferenciaOperacion));
                    CargarComboMembresias();
                    cmbMedioPago.SelectedIndex = -1;
                    return;
                }

                // El cobro ya existía: no se anuló.
                BiometricApp.BiometricCache.Invalidar();
                ComprobanteInterno comprobante = resultado.Comprobante;
                if (comprobante != null)
                {
                    _coordinador.RegistrarConfirmado(comprobante, yaEstabaRegistrado: true);
                    ActualizarInterfazEstado();
                    _mostrarMensaje(
                        "El cobro ya estaba registrado en el servidor, por lo que no se anuló. Se muestra su comprobante.",
                        "Cobro ya registrado",
                        MessageBoxButton.OK,
                        MessageBoxImage.Information);
                    return;
                }

                _mostrarMensaje(
                    string.Format(
                        CultureInfo.CurrentCulture,
                        "El cobro ya estaba registrado (Ref: {0}), por lo que no se anuló.",
                        resultado.ReferenciaOperacion),
                    "Cobro ya registrado",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
                this.Close();
            }
            catch (AutorizacionException ex)
            {
                _coordinador.RegistrarResultadoIncierto(referenciaPendiente, ex.Message, verificadoNoExiste: false);
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                // La pendiente se conserva: sin confirmación del servidor no se permite un cobro nuevo.
                _coordinador.RegistrarResultadoIncierto(
                    referenciaPendiente,
                    "No se pudo anular el cobro pendiente: " + ex.Message + " La referencia sigue pendiente; verifica su estado o vuelve a intentar la anulación.",
                    verificadoNoExiste: false);
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        private async void regPagoButton_Click(object sender, RoutedEventArgs e)
        {
            try
            {
                await EjecutarConfirmacionCobroAsync();
            }
            catch (Exception ex)
            {
                ManejarErrorInesperadoAsync("procesar el cobro", ex);
            }
        }

        private async Task EjecutarConfirmacionCobroAsync()
        {
            if (_cobroEnCurso)
            {
                return;
            }

            bool esReintentoDesdeIncierto = _coordinador.EstadoActual == EstadoInterfazCobro.ResultadoIncierto;
            if (esReintentoDesdeIncierto && !_coordinador.PuedeReintentarMismaReferencia)
            {
                _mostrarMensaje(
                    "Primero pulsa «Verificar estado del cobro» para confirmar si la operación pendiente ya quedó registrada.",
                    "Verificación obligatoria",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            if (!esReintentoDesdeIncierto && !_coordinador.PuedeConfirmarResumen)
            {
                _mostrarMensaje(
                    "Primero revisa el resumen del cobro y selecciona un medio de pago.",
                    "Resumen requerido",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            long idMembresia;
            DateTime fechaPago;
            decimal monto;
            string medioPago;
            InstantaneaPlanMostrado planMostrado = null;

            ClaveOperacionCobro clavePendiente;
            string referenciaPendiente;
            bool tienePendienteSocio = _controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente);

            if (tienePendienteSocio && !esReintentoDesdeIncierto)
            {
                RestaurarOperacionPendiente();
                ActualizarInterfazEstado();
                _mostrarMensaje(
                    "Existe una operación pendiente sin resolver para este socio. Verifica su estado antes de continuar.",
                    "Operación pendiente",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            if (esReintentoDesdeIncierto && tienePendienteSocio)
            {
                idMembresia = clavePendiente.IdMembresia;
                fechaPago = clavePendiente.FechaPago;
                monto = clavePendiente.Monto;
                string medioPendiente;
                if (_controlReintento.TryObtenerMedioPagoPendiente(clavePendiente, out medioPendiente))
                {
                    medioPago = medioPendiente;
                }
                else
                {
                    medioPago = _coordinador.MedioPagoSeleccionado ?? (cmbMedioPago.SelectedItem as string);
                }

                InstantaneaPlanMostrado planGuardado;
                if (_controlReintento.TryObtenerPlanMostradoPendiente(clavePendiente, out planGuardado))
                {
                    planMostrado = planGuardado;
                }
                else if (_coordinador.PlanMostradoPendiente != null)
                {
                    planMostrado = _coordinador.PlanMostradoPendiente;
                }
                else if (_coordinador.UltimoResumen != null && _coordinador.UltimoResumen.IdMembresia == idMembresia)
                {
                    planMostrado = _coordinador.UltimoResumen.CrearInstantaneaPlan();
                }
            }
            else if (_coordinador.UltimoResumen != null)
            {
                ResumenCobro resumenActual = _coordinador.UltimoResumen;
                idMembresia = resumenActual.IdMembresia;
                fechaPago = resumenActual.FechaPago;
                monto = resumenActual.PrecioPlan;
                medioPago = _coordinador.MedioPagoSeleccionado;
                planMostrado = resumenActual.CrearInstantaneaPlan();
            }
            else
            {
                _mostrarMensaje("Selecciona una membresía y revisa el resumen antes de confirmar.", "Advertencia", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            if (string.IsNullOrWhiteSpace(medioPago))
            {
                _mostrarMensaje(
                    "Selecciona el medio de pago (" + string.Join(", ", MedioPagoCatalogo.ObtenerOpciones()) + ").",
                    "Medio de pago obligatorio",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            if (planMostrado == null)
            {
                _mostrarMensaje(
                    "No se cuenta con la instantánea del resumen previo para validar el plan en el servidor. Verifica el estado del cobro o prepara nuevamente el resumen.",
                    "Resumen requerido",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            _cobroEnCurso = true;
            _coordinador.IniciarGuardado(
                tienePendienteSocio ? referenciaPendiente : null,
                "Operación en curso: guardando cobro en el servidor...");
            ActualizarInterfazEstado();

            string referenciaOperacion = null;
            bool cobroEnviadoAlServidor = tienePendienteSocio;
            try
            {
                Autorizacion.Exigir(
                    PermisoOperacion.CobrarPlan,
                    "Cobrar plan de membresía");

                Miembro_Conexion conexion = _crearMiembroConexion();

                // Antes de generar un GUID nuevo, buscar cualquier referencia pendiente del socio
                // y consultar siempre en SQL con lectura confirmada bloqueante si ya se confirmó.
                if (tienePendienteSocio)
                {
                    PagoRegistrado pagoPrevio = await Task.Run(() =>
                        conexion.VerificarPagoPendiente(_idMiembro, referenciaPendiente)
                        ?? conexion.ObtenerPagoPorReferencia(referenciaPendiente));
                    if (pagoPrevio != null)
                    {
                        _controlReintento.ConfirmarCompletado(
                            clavePendiente.IdMiembro,
                            clavePendiente.IdMembresia,
                            clavePendiente.FechaPago,
                            clavePendiente.Monto);
                        BiometricApp.BiometricCache.Invalidar();

                        ComprobanteInterno comprobantePrevio = ComprobanteInterno.DesdePagoRegistrado(pagoPrevio);
                        if (comprobantePrevio != null)
                        {
                            _coordinador.RegistrarConfirmado(comprobantePrevio, yaEstabaRegistrado: true);
                            ActualizarInterfazEstado();
                            return;
                        }

                        _mostrarMensaje(
                            string.Format(
                                CultureInfo.CurrentCulture,
                                "Cobro ya registrado (Pago #{0}, Ref: {1}). No se realizó un nuevo cargo.",
                                pagoPrevio.Id,
                                pagoPrevio.ReferenciaOperacion),
                            "Cobro ya registrado",
                            MessageBoxButton.OK,
                            MessageBoxImage.Information);
                        this.Close();
                        return;
                    }

                    idMembresia = clavePendiente.IdMembresia;
                    fechaPago = clavePendiente.FechaPago;
                    monto = clavePendiente.Monto;
                }

                // Obtiene o reutiliza la referencia GUID almacenada a nivel de aplicación (sin generar
                // otra referencia mientras exista una pendiente sin resolver para este socio).
                bool eraPendiente;
                referenciaOperacion = _controlReintento.ObtenerOReutilizarReferenciaUnicaPorSocio(
                    _idMiembro,
                    idMembresia,
                    fechaPago,
                    monto,
                    out eraPendiente);
                _controlReintento.GuardarContextoPendiente(_idMiembro, idMembresia, fechaPago, monto, medioPago, planMostrado);

                // Vincular la referencia al socio titular en el servidor antes del intento de cobro
                // (migración 007) para rechazar cualquier anulación cruzada por otro socio.
                await Task.Run(() => conexion.RegistrarReferenciaPendiente(_idMiembro, referenciaOperacion));
                cobroEnviadoAlServidor = true;

                // Registro atómico transaccional e idempotente con validación de plan mostrado, medio de pago y comprobante interno.
                bool exito = await Task.Run(() =>
                    conexion.RegistrarPago(_idMiembro, idMembresia, fechaPago, monto, referenciaOperacion, medioPago, planMostrado));

                if (exito)
                {
                    ResultadoRegistroPago detalle = conexion.UltimoResultadoPago;
                    _controlReintento.ConfirmarCompletado(_idMiembro, idMembresia, fechaPago, monto);
                    BiometricApp.BiometricCache.Invalidar();

                    ComprobanteInterno comprobante = detalle != null ? detalle.Comprobante : null;
                    bool fueReintento = detalle != null && detalle.FueReintentoIdempotente;
                    if (comprobante != null)
                    {
                        _coordinador.RegistrarConfirmado(comprobante, yaEstabaRegistrado: fueReintento);
                    }
                    else
                    {
                        _mostrarMensaje("Pago registrado exitosamente.", "Éxito", MessageBoxButton.OK, MessageBoxImage.Information);
                        this.Close();
                        return;
                    }

                    ActualizarInterfazEstado();
                }
                else
                {
                    _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                    _coordinador.RegistrarRechazoLimpio("No se pudo registrar el pago. Verifica que el socio exista y que el plan siga activo.");
                    CargarComboMembresias();
                    ActualizarInterfazEstado();
                    _mostrarMensaje(
                        "No se pudo registrar el pago. Verifica que el socio exista y que el plan seleccionado siga activo.",
                        "Error",
                        MessageBoxButton.OK,
                        MessageBoxImage.Error);
                }
            }
            catch (PlanModificadoDuranteCobroException ex)
            {
                // El servidor revirtió la transacción antes de insertar: no se generó ningún cobro.
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarPlanModificado(ex.MotivoCambio, ex.ResumenActualizado);
                CargarComboMembresias();
                if (ex.ResumenActualizado != null)
                {
                    SeleccionarPlanEnCombo(ex.ResumenActualizado.IdMembresia);
                }

                ActualizarInterfazEstado();
                _mostrarMensaje(
                    ex.MotivoCambio,
                    "Plan modificado — Reconfirmación requerida",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
            catch (ReferenciaCobroAnuladaException ex)
            {
                // La referencia fue anulada en el servidor: no hubo cargo y no puede reutilizarse.
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarAnulacion(ex.Message);
                CargarComboMembresias();
                cmbMedioPago.SelectedIndex = -1;
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Referencia anulada", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (ConflictoReferenciaOperacionException ex)
            {
                _controlReintento.DescartarPendiente();
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Conflicto de operación", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (AutorizacionException ex)
            {
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (ArgumentException ex)
            {
                _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                _coordinador.RegistrarRechazoLimpio(ex.Message);
                ActualizarInterfazEstado();
                _mostrarMensaje(ex.Message, "Datos inválidos", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                // Timeout o conexión perdida: se conserva la referencia pendiente y se bloquea un nuevo cobro
                // hasta verificar el estado con ObtenerPagoPorReferencia. Si falló antes de registrar/enviar
                // un cobro nuevo al servidor, no hubo intento de cargo y se limpia la pendiente local.
                string refIncierta = !string.IsNullOrWhiteSpace(referenciaOperacion)
                    ? referenciaOperacion
                    : (tienePendienteSocio ? referenciaPendiente : null);

                if (cobroEnviadoAlServidor && !string.IsNullOrWhiteSpace(refIncierta))
                {
                    _coordinador.RegistrarResultadoIncierto(
                        refIncierta,
                        "Resultado incierto al guardar el cobro (conexión perdida o tiempo de espera agotado): " + ex.Message
                        + "\n\nNo vuelvas a cobrar todavía. Pulsa «Verificar estado del cobro» para consultar con lectura confirmada si ya quedó registrado con la misma referencia.",
                        verificadoNoExiste: false,
                        planMostrado: planMostrado,
                        medioPago: medioPago);
                }
                else
                {
                    if (!string.IsNullOrWhiteSpace(referenciaOperacion))
                    {
                        _controlReintento.DescartarPendiente(_idMiembro, idMembresia, fechaPago, monto);
                    }

                    _coordinador.RegistrarRechazoLimpio("No se pudo comunicar con el servidor antes de iniciar el cobro: " + ex.Message);
                    _mostrarMensaje("Error antes de enviar el cobro: " + ex.Message, "Error", MessageBoxButton.OK, MessageBoxImage.Error);
                }
                ActualizarInterfazEstado();
            }
            finally
            {
                _cobroEnCurso = false;
                ActualizarInterfazEstado();
            }
        }

        private void ManejarErrorInesperadoAsync(string accion, Exception ex)
        {
            _cobroEnCurso = false;
            try
            {
                ClaveOperacionCobro clavePendiente;
                string referenciaPendiente;
                if (_controlReintento.TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente))
                {
                    _coordinador.RegistrarResultadoIncierto(
                        referenciaPendiente,
                        "Error inesperado al " + accion + ": " + ex.Message,
                        verificadoNoExiste: false);
                }
                else
                {
                    _coordinador.RegistrarRechazoLimpio("Error inesperado al " + accion + ": " + ex.Message);
                }

                ActualizarInterfazEstado();
            }
            catch
            {
                // Nunca dejar escapar una excepción desde un manejador async void.
            }

            try
            {
                _mostrarMensaje(
                    "Error inesperado al " + accion + ": " + ex.Message,
                    "Error",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
            }
            catch
            {
                // Nunca dejar escapar una excepción desde un manejador async void.
            }
        }

        private void SeleccionarPlanEnCombo(long idMembresia)
        {
            List<Membresias_agregar> membresias = cmbMembresias.ItemsSource as List<Membresias_agregar>;
            if (membresias == null)
            {
                return;
            }

            Membresias_agregar plan = membresias.Find(m => m.id == idMembresia);
            if (plan != null)
            {
                cmbMembresias.SelectedItem = plan;
            }
        }

        private void ActualizarInterfazEstado()
        {
            EstadoInterfazCobro estado = _coordinador.EstadoActual;
            bool enCurso = estado == EstadoInterfazCobro.EnCurso;

            Cursor = enCurso ? Cursors.Wait : Cursors.Arrow;
            pbGuardando.Visibility = enCurso ? Visibility.Visible : Visibility.Collapsed;

            // Controles de captura habilitados únicamente en Selección
            bool edicionHabilitada = _coordinador.ControlesEdicionHabilitados && !_cobroEnCurso;
            cmbMembresias.IsEnabled = edicionHabilitada;
            cmbMedioPago.IsEnabled = edicionHabilitada;
            datePickerPago.IsEnabled = edicionHabilitada;
            btnRevisarResumen.IsEnabled = edicionHabilitada;

            // Visibilidad de paneles según estado
            panelSeleccion.Visibility = (estado == EstadoInterfazCobro.Seleccion || estado == EstadoInterfazCobro.Resumen || estado == EstadoInterfazCobro.EnCurso)
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelResumen.Visibility = (estado == EstadoInterfazCobro.Resumen || (estado == EstadoInterfazCobro.EnCurso && _coordinador.UltimoResumen != null && !_coordinador.VerificadoNoExisteEnServidor))
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelIncierto.Visibility = (estado == EstadoInterfazCobro.ResultadoIncierto)
                ? Visibility.Visible
                : Visibility.Collapsed;

            panelConfirmado.Visibility = (estado == EstadoInterfazCobro.Confirmado && _coordinador.ComprobanteConfirmado != null)
                ? Visibility.Visible
                : Visibility.Collapsed;

            // Botones bloqueados mientras está EnCurso
            btnModificarResumen.IsEnabled = (estado == EstadoInterfazCobro.Resumen) && !_cobroEnCurso;
            btnConfirmarCobro.IsEnabled = _coordinador.PuedeConfirmarResumen && !_cobroEnCurso;
            btnVerificarCobro.IsEnabled = _coordinador.PuedeVerificarPendiente && !_cobroEnCurso;
            btnReintentarMismaRef.IsEnabled = _coordinador.PuedeReintentarMismaReferencia && !_cobroEnCurso;
            btnAnularPendiente.IsEnabled = _coordinador.PuedeAnularPendiente && !_cobroEnCurso;
            btnReintentarMismaRef.Visibility = _coordinador.PuedeReintentarMismaReferencia ? Visibility.Visible : Visibility.Collapsed;

            // Banner de plan modificado
            if (!string.IsNullOrWhiteSpace(_coordinador.AvisoPlanModificado))
            {
                bannerPlanModificado.Visibility = Visibility.Visible;
                txtPlanModificadoDetalle.Text = _coordinador.AvisoPlanModificado;
            }
            else
            {
                bannerPlanModificado.Visibility = Visibility.Collapsed;
                txtPlanModificadoDetalle.Text = string.Empty;
            }

            // Datos del resumen previo
            if (_coordinador.UltimoResumen != null)
            {
                ResumenCobro r = _coordinador.UltimoResumen;
                txtResumenSocio.Text = string.Format(CultureInfo.CurrentCulture, "{0} (ID #{1})", r.NombreSocio, r.IdMiembro);
                txtResumenPlan.Text = r.Concepto;
                txtResumenMonto.Text = r.Monto.ToString("C", CultureInfo.CurrentCulture);
                txtResumenMedioPago.Text = _coordinador.MedioPagoSeleccionado ?? string.Empty;
                txtResumenFecha.Text = r.FechaPago.ToString("dd/MM/yyyy", CultureInfo.CurrentCulture);
                txtResumenVigencia.Text = string.Format(
                    CultureInfo.CurrentCulture,
                    "{0:dd/MM/yyyy} al {1:dd/MM/yyyy}{2}",
                    r.NuevaVigenciaInicio,
                    r.NuevaVigenciaFin,
                    r.EsRenovacionAnticipada ? " (conserva días restantes)" : string.Empty);
            }

            // Datos de resultado incierto
            if (estado == EstadoInterfazCobro.ResultadoIncierto)
            {
                txtInciertoDetalle.Text = _coordinador.MensajeEstado;
                txtInciertoReferencia.Text = "Referencia pendiente: " + (_coordinador.ReferenciaIncierta ?? string.Empty);
            }

            // Datos de comprobante confirmado
            if (estado == EstadoInterfazCobro.Confirmado && _coordinador.ComprobanteConfirmado != null)
            {
                ComprobanteInterno c = _coordinador.ComprobanteConfirmado;
                txtConfirmadoTitulo.Text = _coordinador.EsReintentoConfirmado
                    ? "Cobro ya registrado — Sin cargo duplicado"
                    : "Cobro confirmado — Comprobante interno";
                txtCompFolio.Text = c.Folio;
                txtCompSocio.Text = c.IdMiembro.HasValue
                    ? string.Format(CultureInfo.CurrentCulture, "{0} (ID #{1})", c.NombreSocio, c.IdMiembro.Value)
                    : c.NombreSocio;
                txtCompConcepto.Text = c.Concepto;
                txtCompFecha.Text = c.Fecha.ToString("dd/MM/yyyy HH:mm", CultureInfo.CurrentCulture);
                txtCompMonto.Text = c.Monto.ToString("C", CultureInfo.CurrentCulture);
                txtCompMedioPago.Text = c.MedioPagoVisible;
                txtCompVigencia.Text = c.VigenciaVisible;
                txtCompOperador.Text = c.OperadorVisible;
            }

            // Estilo del banner superior según estado
            switch (estado)
            {
                case EstadoInterfazCobro.Seleccion:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "Soft");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Line");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Ink");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Ink2");
                    txtEstadoTitulo.Text = "Paso 1: Selecciona plan, medio de pago y fecha";
                    txtEstadoDetalle.Text = string.IsNullOrWhiteSpace(_coordinador.MensajeEstado)
                        ? "Antes de cobrar se mostrará el resumen completo con la nueva vigencia."
                        : _coordinador.MensajeEstado;
                    break;

                case EstadoInterfazCobro.Resumen:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "OkBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Ok");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoTitulo.Text = "Paso 2: Verifica el resumen antes de confirmar";
                    txtEstadoDetalle.Text = _coordinador.MensajeEstado ?? "Confirma el cobro si los datos coinciden.";
                    break;

                case EstadoInterfazCobro.EnCurso:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "Soft");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Muted");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Ink");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Ink2");
                    txtEstadoTitulo.Text = "En curso...";
                    txtEstadoDetalle.Text = _coordinador.MensajeEstado ?? "Guardando cobro en el servidor. Controles bloqueados.";
                    break;

                case EstadoInterfazCobro.ResultadoIncierto:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "WarnBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Warn");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Warn");
                    txtEstadoTitulo.Text = "Resultado incierto — No cobrar de nuevo";
                    txtEstadoDetalle.Text = "Usa «Verificar estado del cobro» para consultar con la misma referencia, o «Anular cobro pendiente» si el socio paga con otro medio o cancela.";
                    break;

                case EstadoInterfazCobro.Confirmado:
                    bannerEstado.SetResourceReference(Border.BackgroundProperty, "OkBg");
                    bannerEstado.SetResourceReference(Border.BorderBrushProperty, "Ok");
                    txtEstadoTitulo.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoDetalle.SetResourceReference(TextBlock.ForegroundProperty, "Ok");
                    txtEstadoTitulo.Text = _coordinador.EsReintentoConfirmado ? "Confirmado (Cobro ya registrado)" : "Confirmado";
                    txtEstadoDetalle.Text = _coordinador.MensajeEstado ?? "Comprobante interno emitido.";
                    break;
            }

            ActualizarVistaTactil();
        }

        private void btnVerComprobante_Click(object sender, RoutedEventArgs e)
        {
            if (_coordinador.ComprobanteConfirmado == null)
            {
                return;
            }

            try
            {
                ComprobanteWindow ventana = new ComprobanteWindow(
                    _coordinador.ComprobanteConfirmado,
                    esReimpresion: _coordinador.EsReintentoConfirmado)
                {
                    Owner = this
                };
                ventana.ShowDialog();
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
        }

        private void btnImprimirComprobante_Click(object sender, RoutedEventArgs e)
        {
            if (_coordinador.ComprobanteConfirmado == null)
            {
                return;
            }

            try
            {
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Imprimir comprobante interno");
                ComprobanteDocumentoBuilder.Imprimir(
                    _coordinador.ComprobanteConfirmado,
                    esReimpresion: _coordinador.EsReintentoConfirmado);
            }
            catch (AutorizacionException ex)
            {
                // Sin sesión, MainWindow ya encola el inicio de sesión con el motivo: no apilar un aviso modal encima.
                if (SesionOperador.EstaAutenticado)
                {
                    _mostrarMensaje(ex.Message, "Acceso denegado", MessageBoxButton.OK, MessageBoxImage.Warning);
                }
            }
            catch (Exception ex)
            {
                _mostrarMensaje("Error al imprimir el comprobante: " + ex.Message, "Error de impresión", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void btnCerrarConfirmado_Click(object sender, RoutedEventArgs e)
        {
            this.Close();
        }

        private void Window_Closing(object sender, CancelEventArgs e)
        {
            if (_cobroEnCurso && SesionOperador.EstaAutenticado)
            {
                e.Cancel = true;
                _mostrarMensaje(
                    "Hay un cobro en curso. Espera a que termine o se muestre el resultado antes de cerrar la ventana.",
                    "Operación en curso",
                    MessageBoxButton.OK,
                    MessageBoxImage.Information);
            }
        }
    }
}
