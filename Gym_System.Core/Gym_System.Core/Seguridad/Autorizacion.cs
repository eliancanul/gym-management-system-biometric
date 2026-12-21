using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Configuration;

namespace Gym_System.Core
{
    /// <summary>
    /// Excepción lanzada en la capa Core cuando el operador actual carece del permiso requerido,
    /// su sesión venció por inactividad o su cuenta/rol fue revocado.
    /// </summary>
    public sealed class AutorizacionException : UnauthorizedAccessException
    {
        public PermisoOperacion PermisoRequerido { get; }
        public string RolActual { get; }
        public string UsuarioActual { get; }

        public AutorizacionException(
            string mensaje,
            PermisoOperacion permisoRequerido,
            string rolActual,
            string usuarioActual)
            : base(mensaje)
        {
            PermisoRequerido = permisoRequerido;
            RolActual = rolActual ?? string.Empty;
            UsuarioActual = usuarioActual ?? string.Empty;
        }
    }

    /// <summary>
    /// Punto central de autorización en Core. Todas las operaciones restringidas deben invocar
    /// <see cref="Exigir(PermisoOperacion, string)"/> independientemente de la visibilidad de botones en UI.
    /// Verifica sesión activa, caducidad por inactividad (10 min) y estado/rol vigente en dbo.Operadores.
    /// </summary>
    public static class Autorizacion
    {
        private const string MensajeInactividad = "La sesión expiró tras 10 minutos de inactividad. Inicia sesión nuevamente.";

        private static readonly object _syncValidador = new object();
        private static Func<long, OperadorResumen> _validadorOperador;

        private static readonly HashSet<PermisoOperacion> PermisosRecepcion = new HashSet<PermisoOperacion>
        {
            PermisoOperacion.CobrarPlan,
            PermisoOperacion.CobrarVisita,
            PermisoOperacion.VerVisitas,
            PermisoOperacion.VerSocios,
            PermisoOperacion.AltaSocio,
            PermisoOperacion.EditarSocio,
            PermisoOperacion.OperarAcceso,
            PermisoOperacion.RegistrarExcepcionAcceso,
            PermisoOperacion.RegistrarAsistenciaManual,
            PermisoOperacion.VerPlanesActivos
        };

        private static readonly HashSet<PermisoOperacion> PermisosAdmin = ConstruirPermisosAdmin();

        private static HashSet<PermisoOperacion> ConstruirPermisosAdmin()
        {
            HashSet<PermisoOperacion> todos = new HashSet<PermisoOperacion>();
            foreach (PermisoOperacion permiso in Enum.GetValues(typeof(PermisoOperacion)))
            {
                todos.Add(permiso);
            }

            return todos;
        }

        internal static void ConfigurarValidadorOperador(Func<long, OperadorResumen> validador)
        {
            lock (_syncValidador)
            {
                _validadorOperador = validador;
            }
        }

        internal static void RestablecerValidadorPorDefecto()
        {
            lock (_syncValidador)
            {
                _validadorOperador = null;
            }
        }

        public static bool TienePermiso(string rol, PermisoOperacion permiso)
        {
            string normalizado = RolOperador.Normalizar(rol);
            if (string.Equals(normalizado, RolOperador.Admin, StringComparison.Ordinal))
            {
                return PermisosAdmin.Contains(permiso);
            }

            if (string.Equals(normalizado, RolOperador.Recepcion, StringComparison.Ordinal))
            {
                return PermisosRecepcion.Contains(permiso);
            }

            return false;
        }

        public static bool TienePermisoActual(PermisoOperacion permiso)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null || SesionOperador.EstaInactiva())
            {
                return false;
            }

            return TienePermiso(actual.Rol, permiso);
        }

        public static IReadOnlyCollection<PermisoOperacion> ObtenerPermisosDeRol(string rol)
        {
            string normalizado = RolOperador.Normalizar(rol);
            if (string.Equals(normalizado, RolOperador.Admin, StringComparison.Ordinal))
            {
                return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>(PermisosAdmin));
            }

            if (string.Equals(normalizado, RolOperador.Recepcion, StringComparison.Ordinal))
            {
                return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>(PermisosRecepcion));
            }

            return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>());
        }

        public static OperadorAutenticado ExigirAutenticado(string contextoOperacion = null)
        {
            return ValidarSesionVigenteYActiva(PermisoOperacion.OperarAcceso, contextoOperacion);
        }

        /// <summary>
        /// Igual que <see cref="Exigir"/> en cuanto a sesión, caducidad, revocación y permiso, pero NO cuenta como actividad
        /// del operador (no llama a SesionOperador.RegistrarActividad). Para consultas automáticas (refrescos, lecturas del lector)
        /// que no deben alargar la sesión: solo la interacción del operador renueva el temporizador de inactividad de 10 minutos.
        /// <para>
        /// Revocación: además de la caducidad local y el estado vivo del operador (baja o cambio de rol), comprueba en el servidor
        /// que el token de sesión sigue vigente mediante <see cref="SesionOperador.VerificarVigenciaServidor"/>, con el mismo
        /// intervalo de renovación que Exigir pero sin tocar el reloj de inactividad. Si el servidor ya no la reconoce
        /// (restablecimiento de clave o cierre en otro puesto), se cierra la sesión y se lanza AutorizacionException con el motivo.
        /// Así la huella y los refrescos detectan la revocación dentro del intervalo de renovación sin alargar la inactividad local.
        /// </para>
        /// </summary>
        public static OperadorAutenticado ValidarSinRenovar(PermisoOperacion permiso, string contextoOperacion = null)
        {
            OperadorAutenticado actual = ValidarSesionVigenteYActiva(permiso, contextoOperacion);

            if (!TienePermiso(actual.Rol, permiso))
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, actual);

                string descripcion = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? permiso.ToString()
                    : contextoOperacion.Trim();
                throw new AutorizacionException(
                    "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" en la operación: " + descripcion + ".",
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            if (!SesionOperador.VerificarVigenciaServidor())
            {
                CerrarSesionRevocadaEnServidor(actual, permiso);
            }

            return actual;
        }

        // Sesión que el servidor ya no reconoce (o que alcanzó el tope absoluto) detectada sin renovar: se audita, se cierra
        // y se informa con el motivo; la app muestra el inicio de sesión (SesionCambiada).
        private static void CerrarSesionRevocadaEnServidor(OperadorAutenticado actual, PermisoOperacion permiso)
        {
            string motivo = SesionOperador.MotivoFinSesion;
            Auditoria.RegistrarBloqueoInactividadSeguro(actual, motivo);
            SesionOperador.Cerrar();

            throw new AutorizacionException(
                motivo ?? "La sesión expiró tras 10 minutos de inactividad. Inicia sesión nuevamente.",
                permiso,
                actual.Rol,
                actual.Usuario);
        }

        public static OperadorAutenticado Exigir(PermisoOperacion permiso, string contextoOperacion = null)
        {
            OperadorAutenticado actual = ValidarSesionVigenteYActiva(permiso, contextoOperacion);

            if (!TienePermiso(actual.Rol, permiso))
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, actual);

                string descripcion = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? permiso.ToString()
                    : contextoOperacion.Trim();
                throw new AutorizacionException(
                    "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" en la operación: " + descripcion + ".",
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            // La renovación puede descubrir que el servidor ya no reconoce la sesión (p. ej. restablecimiento de clave o
            // desactivación hechos en otro puesto). En ese caso la operación que la detecta NO se ejecuta: se bloquea la
            // sesión con el mismo flujo que la inactividad y se lanza la excepción antes de devolver el operador.
            if (!SesionOperador.RegistrarActividad())
            {
                BloquearSesionYLanzar(actual, permiso);
            }

            return actual;
        }

        private static void BloquearSesionYLanzar(OperadorAutenticado actual, PermisoOperacion permiso)
        {
            string motivoFin = SesionOperador.MotivoFinSesion;
            Auditoria.RegistrarBloqueoInactividadSeguro(actual, motivoFin);
            SesionOperador.Cerrar();

            throw new AutorizacionException(
                motivoFin ?? MensajeInactividad,
                permiso,
                actual.Rol,
                actual.Usuario);
        }

        private static OperadorAutenticado ValidarSesionVigenteYActiva(PermisoOperacion permiso, string contextoOperacion)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null)
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, null);

                string sufijo = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? string.Empty
                    : " (" + contextoOperacion.Trim() + ")";
                throw new AutorizacionException(
                    "Se requiere iniciar sesión para ejecutar esta operación" + sufijo + ".",
                    permiso,
                    string.Empty,
                    string.Empty);
            }

            // 1. Verificar caducidad por inactividad (10 min) directamente en Core
            //    (también si el servidor rechazó la renovación o se alcanzó el tope de 12 h: SesionOperador.MotivoFinSesion)
            if (SesionOperador.EstaInactiva())
            {
                string motivoFin = SesionOperador.MotivoFinSesion;
                Auditoria.RegistrarBloqueoInactividadSeguro(actual, motivoFin);
                SesionOperador.Cerrar();

                throw new AutorizacionException(
                    motivoFin ?? MensajeInactividad,
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            // 2. Revalidar estado activo y rol vigente en el repositorio de operadores (revocación inmediata)
            OperadorResumen estadoVivo = ConsultarEstadoOperadorVivo(actual.Id);
            if (estadoVivo != null)
            {
                if (!estadoVivo.Activo)
                {
                    Auditoria.RegistrarIntentoDenegadoSeguro(permiso, "Cuenta desactivada", actual);
                    SesionOperador.MarcarMotivoFin(SesionOperador.MotivoFinCuentaDesactivada);
                    SesionOperador.Cerrar();

                    throw new AutorizacionException(
                        SesionOperador.MotivoFinCuentaDesactivada,
                        permiso,
                        actual.Rol,
                        actual.Usuario);
                }

                if (!string.Equals(estadoVivo.Rol, actual.Rol, StringComparison.Ordinal))
                {
                    actual = SesionOperador.ActualizarRolEnSesion(estadoVivo.Rol);
                }
            }

            return actual;
        }

        private static OperadorResumen ConsultarEstadoOperadorVivo(long operadorId)
        {
            Func<long, OperadorResumen> validador;
            lock (_syncValidador)
            {
                validador = _validadorOperador;
            }

            if (validador != null)
            {
                OperadorResumen cuenta = validador(operadorId);
                if (cuenta == null)
                {
                    return new OperadorResumen(operadorId, "eliminado", "Eliminado", RolOperador.Recepcion, false, false, DateTime.MinValue);
                }

                return cuenta;
            }

            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings != null && !string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                Operadores_conexion repo = new Operadores_conexion(settings.ConnectionString);
                OperadorResumen cuenta = repo.ObtenerPorId(operadorId);
                if (cuenta == null)
                {
                    // La cuenta fue eliminada fuera de banda: tratar como inactiva (fail-closed)
                    return new OperadorResumen(operadorId, "eliminado", "Eliminado", RolOperador.Recepcion, false, false, DateTime.MinValue);
                }

                return cuenta;
            }

            return null;
        }
    }
}
