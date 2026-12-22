using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Text.RegularExpressions;

namespace Gym_System.Core
{
    /// <summary>
    /// Control anti fuerza bruta en memoria con bloqueo progresivo tras intentos fallidos consecutivos.
    /// </summary>
    public sealed class ControlIntentosLogin
    {
        private sealed class EstadoIntentos
        {
            public int FallosConsecutivos;
            public DateTime BloqueadoHastaUtc;
            public DateTime UltimoIntentoUtc;
        }

        public const int MaxEntradasRastreadas = 256;

        private readonly object _sync = new object();
        private readonly Dictionary<string, EstadoIntentos> _estados = new Dictionary<string, EstadoIntentos>(StringComparer.Ordinal);

        public bool EstaBloqueado(string claveRastreo, DateTime ahoraUtc, out int segundosRestantes)
        {
            segundosRestantes = 0;
            if (string.IsNullOrEmpty(claveRastreo))
            {
                return false;
            }

            lock (_sync)
            {
                EstadoIntentos estado;
                if (!_estados.TryGetValue(claveRastreo, out estado))
                {
                    return false;
                }

                if (estado.BloqueadoHastaUtc > ahoraUtc)
                {
                    double secs = Math.Ceiling((estado.BloqueadoHastaUtc - ahoraUtc).TotalSeconds);
                    segundosRestantes = secs < 1 ? 1 : (int)secs;
                    return true;
                }

                return false;
            }
        }

        public int RegistrarFallo(string claveRastreo, DateTime ahoraUtc)
        {
            if (string.IsNullOrEmpty(claveRastreo))
            {
                return 0;
            }

            lock (_sync)
            {
                if (_estados.Count >= MaxEntradasRastreadas && !_estados.ContainsKey(claveRastreo))
                {
                    LimpiarEntradasExpiradas(ahoraUtc);
                    if (_estados.Count >= MaxEntradasRastreadas)
                    {
                        _estados.Clear();
                    }
                }

                EstadoIntentos estado;
                if (!_estados.TryGetValue(claveRastreo, out estado))
                {
                    estado = new EstadoIntentos();
                    _estados[claveRastreo] = estado;
                }

                estado.FallosConsecutivos++;
                estado.UltimoIntentoUtc = ahoraUtc;

                int segundosBloqueo = CalcularSegundosBloqueo(estado.FallosConsecutivos);
                if (segundosBloqueo > 0)
                {
                    estado.BloqueadoHastaUtc = ahoraUtc.AddSeconds(segundosBloqueo);
                }

                return segundosBloqueo;
            }
        }

        public void Reiniciar(string claveRastreo)
        {
            if (string.IsNullOrEmpty(claveRastreo))
            {
                return;
            }

            lock (_sync)
            {
                _estados.Remove(claveRastreo);
            }
        }

        public void ReiniciarTodo()
        {
            lock (_sync)
            {
                _estados.Clear();
            }
        }

        private static int CalcularSegundosBloqueo(int fallos)
        {
            if (fallos >= 8)
            {
                return 300; // 5 minutos
            }

            if (fallos >= 5)
            {
                return 30;
            }

            if (fallos >= 3)
            {
                return 5;
            }

            return 0;
        }

        private void LimpiarEntradasExpiradas(DateTime ahoraUtc)
        {
            List<string> obsoletas = new List<string>();
            foreach (KeyValuePair<string, EstadoIntentos> par in _estados)
            {
                if ((ahoraUtc - par.Value.UltimoIntentoUtc) > TimeSpan.FromMinutes(30))
                {
                    obsoletas.Add(par.Key);
                }
            }

            for (int i = 0; i < obsoletas.Count; i++)
            {
                _estados.Remove(obsoletas[i]);
            }
        }
    }

    /// <summary>
    /// Servicio de autenticación y administración de cuentas de operador.
    /// Aplica las restricciones de permisos en Core, anti fuerza bruta, protección concurrente del último admin
    /// y auditoría atómica libre de contraseñas o texto libre de usuario en intentos fallidos.
    /// </summary>
    public sealed class ServicioOperadores
    {
        private static readonly Regex PatronUsuario = new Regex(
            @"^[a-z0-9._-]{3,50}$",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        private static readonly ControlIntentosLogin ControlGlobalIntentos = new ControlIntentosLogin();

        private readonly IRepositorioOperadores _repositorio;
        private readonly ControlIntentosLogin _controlIntentos;
        private readonly bool _esRepositorioSql;

        public ServicioOperadores()
            : this(new Operadores_conexion(), ControlGlobalIntentos)
        {
        }

        internal ServicioOperadores(IRepositorioOperadores repositorio, ControlIntentosLogin controlIntentos = null)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            _repositorio = repositorio;
            _controlIntentos = controlIntentos ?? ControlGlobalIntentos;
            _esRepositorioSql = repositorio is Operadores_conexion;
        }

        public static string NormalizarYValidarUsuario(string usuario)
        {
            if (string.IsNullOrWhiteSpace(usuario))
            {
                throw new ArgumentException("Ingresa un nombre de usuario.", nameof(usuario));
            }

            string limpio = usuario.Trim().ToLowerInvariant();
            if (!PatronUsuario.IsMatch(limpio))
            {
                throw new ArgumentException(
                    "El usuario debe tener entre 3 y 50 caracteres (solo letras minúsculas, números, '.', '_' o '-').",
                    nameof(usuario));
            }

            return limpio;
        }

        public static string ValidarNombreCompleto(string nombreCompleto)
        {
            if (string.IsNullOrWhiteSpace(nombreCompleto))
            {
                throw new ArgumentException("Ingresa el nombre completo del operador.", nameof(nombreCompleto));
            }

            string limpio = nombreCompleto.Trim();
            if (limpio.Length < 2 || limpio.Length > 120)
            {
                throw new ArgumentException("El nombre completo debe tener entre 2 y 120 caracteres.", nameof(nombreCompleto));
            }

            return limpio;
        }

        public bool ExistenOperadoresRegistrados()
        {
            return _repositorio.ContarOperadoresTotales() > 0;
        }

        /// <summary>
        /// Reintenta de forma segura revocar en SQL Server sesiones pendientes cuyo cierre anterior falló
        /// (p. ej. al arrancar la aplicación tras un corte de red). Nunca lanza excepción al llamador.
        /// </summary>
        public static int ReintentarRevocacionesPendientesSeguro()
        {
            try
            {
                if (SesionOperador.ContarPendientesRevocacion() == 0)
                {
                    return 0;
                }

                Operadores_conexion sql = new Operadores_conexion();
                return SesionOperador.ReintentarRevocacionesPendientes(h => sql.CerrarSesionServidorPorHash(h));
            }
            catch
            {
                return 0;
            }
        }

        public ResultadoAutenticacion Autenticar(string usuario, string clave, DateTime? ahoraUtc = null)
        {
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            if (string.IsNullOrWhiteSpace(usuario) || string.IsNullOrEmpty(clave))
            {
                return ResultadoAutenticacion.Fallido("Ingresa tu usuario y contraseña.");
            }

            string usuarioNormalizado = usuario.Trim().ToLowerInvariant();
            // Clave de rastreo anti fuerza bruta (en memoria únicamente; nunca se persiste si el usuario no existe)
            string claveRastreo = usuarioNormalizado.Length <= 50
                ? usuarioNormalizado
                : usuarioNormalizado.Substring(0, 50);

            int segundosRestantes;
            if (_controlIntentos.EstaBloqueado(claveRastreo, marcaUtc, out segundosRestantes))
            {
                return ResultadoAutenticacion.Fallido(
                    "Demasiados intentos fallidos. Espera " + segundosRestantes + " segundo(s) antes de volver a intentar.",
                    bloqueadoPorIntentos: true);
            }

            Operadores_conexion sqlRepo = _repositorio as Operadores_conexion;
            if (sqlRepo != null)
            {
                try
                {
                    SesionOperador.ReintentarRevocacionesPendientes(h => sqlRepo.CerrarSesionServidorPorHash(h));
                }
                catch
                {
                    // Reintento best-effort; no interrumpe el intento de inicio de sesión actual.
                }

                OperadorParametrosClave parametros;
                if (sqlRepo.TryObtenerParametrosClave(usuarioNormalizado, out parametros))
                {
                    return AutenticarConProcedimientoServidor(sqlRepo, usuarioNormalizado, claveRastreo, clave, marcaUtc, parametros);
                }
            }

            OperadorCredencialRegistro registro = _repositorio.ObtenerPorUsuario(usuarioNormalizado);

            if (registro == null || !registro.Cuenta.Activo)
            {
                // Igualar costo de derivación PBKDF2-SHA256 para evitar oráculo de tiempo por existencia de cuenta
                ClaveHasher.EjecutarDerivacionSimulada(clave);
                int bloqueoSecs = _controlIntentos.RegistrarFallo(claveRastreo, marcaUtc);

                // NUNCA persistir el texto libre tecleado ni distinguir si la cuenta existe (#47).
                RegistrarAuditoriaLoginFallido(marcaUtc);

                if (bloqueoSecs > 0)
                {
                    return ResultadoAutenticacion.Fallido(
                        "Usuario o contraseña incorrectos. Acceso pausado " + bloqueoSecs + " segundo(s) por intentos fallidos.",
                        bloqueadoPorIntentos: true);
                }

                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            bool claveValida = ClaveHasher.Verificar(
                clave,
                registro.ClaveHash,
                registro.ClaveSal,
                registro.ClaveIteraciones,
                registro.ClaveAlgoritmo);

            if (!claveValida)
            {
                int bloqueoSecs = _controlIntentos.RegistrarFallo(claveRastreo, marcaUtc);
                RegistrarAuditoriaLoginFallido(marcaUtc);

                if (bloqueoSecs > 0)
                {
                    return ResultadoAutenticacion.Fallido(
                        "Usuario o contraseña incorrectos. Acceso pausado " + bloqueoSecs + " segundo(s) por intentos fallidos.",
                        bloqueadoPorIntentos: true);
                }

                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            _controlIntentos.Reiniciar(claveRastreo);

            OperadorAutenticado autenticado = new OperadorAutenticado(
                registro.Cuenta.Id,
                registro.Cuenta.Usuario,
                registro.Cuenta.NombreCompleto,
                registro.Cuenta.Rol,
                marcaUtc,
                registro.Cuenta.RequiereCambioClave);

            // Sesión emitida por el servidor (migración 006): el procedimiento comprueba la prueba de la contraseña
            // y devuelve el token con el que los procedimientos sensibles identifican al operador.
            autenticado = AbrirSesionServidor(autenticado, registro);

            EventoAuditoria eventoLogin = Auditoria.ConstruirEvento(
                CategoriaAuditoria.Sesion,
                OperacionAuditoria.SesionLogin,
                entidad: "Operador",
                entidadId: autenticado.Id,
                motivo: null,
                detalle: "Inicio de sesión correcto.",
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: autenticado);

            _repositorio.RegistrarUltimoAcceso(registro.Cuenta.Id, marcaUtc, eventoLogin);

            if (!_esRepositorioSql)
            {
                Auditoria.RegistrarInterno(
                    eventoLogin.Categoria,
                    eventoLogin.Operacion,
                    eventoLogin.Entidad,
                    eventoLogin.EntidadId,
                    eventoLogin.Motivo,
                    eventoLogin.Detalle,
                    eventoLogin.Resultado,
                    eventoLogin.FechaUtc,
                    autenticado);
            }

            SesionOperador.Iniciar(autenticado, marcaUtc);
            return ResultadoAutenticacion.Correcto(autenticado);
        }

        private ResultadoAutenticacion AutenticarConProcedimientoServidor(
            Operadores_conexion sql,
            string usuarioNormalizado,
            string claveRastreo,
            string clave,
            DateTime marcaUtc,
            OperadorParametrosClave parametros)
        {
            if (parametros == null || !parametros.Encontrado)
            {
                ClaveHasher.EjecutarDerivacionSimulada(clave);
                int bloqueoSecs = _controlIntentos.RegistrarFallo(claveRastreo, marcaUtc);

                RegistrarAuditoriaLoginFallido(marcaUtc);

                if (bloqueoSecs > 0)
                {
                    return ResultadoAutenticacion.Fallido(
                        "Usuario o contraseña incorrectos. Acceso pausado " + bloqueoSecs + " segundo(s) por intentos fallidos.",
                        bloqueadoPorIntentos: true);
                }

                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            string hashDerivado = ClaveHasher.DerivarHashBase64(
                clave,
                parametros.ClaveSal,
                parametros.ClaveIteraciones,
                parametros.ClaveAlgoritmo);

            if (string.IsNullOrEmpty(hashDerivado))
            {
                // El rol de la app no puede leer dbo.Operadores (#39): se audita sin resolver la cuenta.
                int bloqueoSecs = _controlIntentos.RegistrarFallo(claveRastreo, marcaUtc);
                RegistrarAuditoriaLoginFallido(marcaUtc);

                if (bloqueoSecs > 0)
                {
                    return ResultadoAutenticacion.Fallido(
                        "Usuario o contraseña incorrectos. Acceso pausado " + bloqueoSecs + " segundo(s) por intentos fallidos.",
                        bloqueadoPorIntentos: true);
                }

                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            ResultadoAperturaSesionServidor sesionServidor;
            try
            {
                sesionServidor = sql.AbrirSesionServidorCompleta(usuarioNormalizado, hashDerivado);
            }
            catch (SqlException ex) when (ex.Number == 50079)
            {
                // Limitación de intentos en el servidor (no revela si la cuenta existe).
                _controlIntentos.RegistrarFallo(claveRastreo, marcaUtc);
                return ResultadoAutenticacion.Fallido(
                    "Demasiados intentos fallidos. Espera unos minutos antes de volver a intentar.",
                    bloqueadoPorIntentos: true);
            }
            catch (SqlException ex) when (ex.Number == 50080)
            {
                // dbo.usp_SesionOperador_Abrir ya registró el intento y lo auditó en el servidor.
                int bloqueoSecs = _controlIntentos.RegistrarFallo(claveRastreo, marcaUtc);

                if (bloqueoSecs > 0)
                {
                    return ResultadoAutenticacion.Fallido(
                        "Usuario o contraseña incorrectos. Acceso pausado " + bloqueoSecs + " segundo(s) por intentos fallidos.",
                        bloqueadoPorIntentos: true);
                }

                return ResultadoAutenticacion.Fallido("Usuario o contraseña incorrectos.");
            }

            if (sesionServidor == null || sesionServidor.TokenSesion == null)
            {
                return ResultadoAutenticacion.Fallido("No se pudo abrir la sesión de operador en el servidor.");
            }

            _controlIntentos.Reiniciar(claveRastreo);

            SesionOperador.CerradorSesionServidor = t => sql.CerrarSesionServidor(t);
            SesionOperador.CerradorHashSesionServidor = h => sql.CerrarSesionServidorPorHash(h);
            SesionOperador.RenovadorSesionServidor = t => sql.RenovarSesionServidor(t);

            OperadorAutenticado autenticado = new OperadorAutenticado(
                sesionServidor.OperadorId,
                usuarioNormalizado,
                sesionServidor.NombreCompleto,
                sesionServidor.Rol,
                marcaUtc,
                sesionServidor.RequiereCambioClave,
                sesionServidor.TokenSesion);

            SesionOperador.Iniciar(autenticado, marcaUtc);
            return ResultadoAutenticacion.Correcto(autenticado);
        }

        private OperadorAutenticado AbrirSesionServidor(OperadorAutenticado autenticado, OperadorCredencialRegistro registro)
        {
            Operadores_conexion sql = _repositorio as Operadores_conexion;
            if (sql == null)
            {
                return autenticado;
            }

            try
            {
                byte[] token = sql.AbrirSesionServidor(registro.Cuenta.Usuario, registro.ClaveHash);
                if (token == null)
                {
                    return autenticado;
                }

                SesionOperador.CerradorSesionServidor = t => sql.CerrarSesionServidor(t);
                SesionOperador.CerradorHashSesionServidor = h => sql.CerrarSesionServidorPorHash(h);
                SesionOperador.RenovadorSesionServidor = t => sql.RenovarSesionServidor(t);
                return autenticado.ConSesionServidor(token);
            }
            catch
            {
                // Sin sesión de servidor la app sigue operando (huella, manual, caja); las operaciones que la exigen
                // (carga de contingencia) se rechazan en el servidor y piden volver a iniciar sesión.
                return autenticado;
            }
        }

        public void CerrarSesion(bool porInactividad = false, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            if (actual != null)
            {
                try
                {
                    Auditoria.RegistrarInterno(
                        CategoriaAuditoria.Sesion,
                        porInactividad ? OperacionAuditoria.SesionBloqueoInactividad : OperacionAuditoria.SesionLogout,
                        entidad: "Operador",
                        entidadId: actual.Id,
                        motivo: porInactividad ? "Bloqueo automático tras 10 minutos de inactividad" : null,
                        detalle: porInactividad ? "Sesión bloqueada por inactividad." : "Cierre de sesión voluntario.",
                        resultado: ResultadoAuditoria.Exitoso,
                        fechaUtc: marcaUtc,
                        operadorExplicito: actual);
                }
                catch
                {
                    // El cierre o bloqueo de sesión siempre debe completarse aun si falla el registro secundario.
                }
            }

            SesionOperador.Cerrar();
        }

        public List<OperadorResumen> ListarOperadores()
        {
            Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Listar cuentas de operador");
            return _repositorio.ListarTodos();
        }

        public OperadorResumen CrearOperador(
            string usuario,
            string nombreCompleto,
            string rol,
            string claveInicial,
            bool requiereCambioClave = true,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.GestionarOperadores,
                "Crear cuenta de operador");

            string usuarioNorm = NormalizarYValidarUsuario(usuario);
            string nombreLimpio = ValidarNombreCompleto(nombreCompleto);
            string rolNorm = RolOperador.Normalizar(rol);

            if (!RolOperador.EsRolCuentaValido(rolNorm))
            {
                throw new ArgumentException("El rol debe ser 'admin' o 'recepcion'.", nameof(rol));
            }

            // En SQL el duplicado lo rechaza el procedimiento (50082) o la restricción única; el rol de la app no lee dbo.Operadores.
            bool yaExiste = !(_repositorio is Operadores_conexion) && _repositorio.ObtenerPorUsuario(usuarioNorm) != null;
            if (yaExiste)
            {
                throw new InvalidOperationException("Ya existe un operador con el usuario '" + usuarioNorm + "'.");
            }

            ClaveHashResultado hash = ClaveHasher.GenerarHash(claveInicial);
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            EventoAuditoria evento = Auditoria.ConstruirEvento(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorCrear,
                entidad: "Operador",
                entidadId: null,
                motivo: null,
                detalle: "Usuario=" + usuarioNorm + "; Rol=" + rolNorm + "; RequiereCambioClave=" + requiereCambioClave,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);

            long nuevoId = _repositorio.Crear(
                usuarioNorm,
                nombreLimpio,
                rolNorm,
                hash,
                requiereCambioClave,
                admin.Id,
                marcaUtc,
                evento);

            if (!_esRepositorioSql)
            {
                Auditoria.RegistrarInterno(
                    evento.Categoria,
                    evento.Operacion,
                    evento.Entidad,
                    nuevoId,
                    evento.Motivo,
                    evento.Detalle,
                    evento.Resultado,
                    evento.FechaUtc,
                    admin);
            }

            return new OperadorResumen(
                nuevoId,
                usuarioNorm,
                nombreLimpio,
                rolNorm,
                activo: true,
                requiereCambioClave: requiereCambioClave,
                fechaCreacionUtc: marcaUtc);
        }

        public OperadorResumen EditarOperador(
            long operadorId,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.GestionarOperadores,
                "Editar cuenta de operador");

            if (operadorId <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(operadorId), "El identificador de operador no es válido.");
            }

            OperadorResumen existente = _repositorio.ObtenerPorId(operadorId);
            if (existente == null)
            {
                throw new InvalidOperationException("No se encontró el operador especificado.");
            }

            string nombreLimpio = ValidarNombreCompleto(nombreCompleto);
            string rolNorm = RolOperador.Normalizar(rol);

            if (!RolOperador.EsRolCuentaValido(rolNorm))
            {
                throw new ArgumentException("El rol debe ser 'admin' o 'recepcion'.", nameof(rol));
            }

            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            EventoAuditoria evento = Auditoria.ConstruirEvento(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorEditar,
                entidad: "Operador",
                entidadId: operadorId,
                motivo: null,
                detalle: "Usuario=" + existente.Usuario + "; Rol=" + existente.Rol + "->" + rolNorm + "; Activo=" + activo,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);

            bool actualizado = _repositorio.ActualizarPerfilConProteccionUltimoAdmin(
                operadorId,
                nombreLimpio,
                rolNorm,
                activo,
                marcaUtc,
                evento);

            if (!actualizado)
            {
                throw new InvalidOperationException("No se pudo actualizar la cuenta del operador.");
            }

            if (!_esRepositorioSql)
            {
                Auditoria.RegistrarInterno(
                    evento.Categoria,
                    evento.Operacion,
                    evento.Entidad,
                    evento.EntidadId,
                    evento.Motivo,
                    evento.Detalle,
                    evento.Resultado,
                    evento.FechaUtc,
                    admin);
            }

            // Si el propio operador en sesión fue editado (desactivado o degradado), reflejar de inmediato
            OperadorAutenticado sesionActual = SesionOperador.Actual;
            if (sesionActual != null && sesionActual.Id == operadorId)
            {
                if (!activo)
                {
                    SesionOperador.MarcarMotivoFin(SesionOperador.MotivoFinCuentaDesactivada);
                    SesionOperador.Cerrar();
                }
                else if (!string.Equals(sesionActual.Rol, rolNorm, StringComparison.Ordinal))
                {
                    SesionOperador.ActualizarRolEnSesion(rolNorm);
                }
            }

            return new OperadorResumen(
                operadorId,
                existente.Usuario,
                nombreLimpio,
                rolNorm,
                activo,
                existente.RequiereCambioClave,
                existente.FechaCreacionUtc,
                marcaUtc,
                existente.UltimoAccesoUtc);
        }

        public void RestablecerClave(
            long operadorId,
            string nuevaClaveTemporal,
            bool requiereCambioClave = true,
            DateTime? ahoraUtc = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(
                PermisoOperacion.GestionarOperadores,
                "Restablecer contraseña de operador");

            if (operadorId <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(operadorId), "El identificador de operador no es válido.");
            }

            OperadorResumen existente = _repositorio.ObtenerPorId(operadorId);
            if (existente == null)
            {
                throw new InvalidOperationException("No se encontró el operador especificado.");
            }

            ClaveHashResultado hash = ClaveHasher.GenerarHash(nuevaClaveTemporal);
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            EventoAuditoria evento = Auditoria.ConstruirEvento(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorRestablecerClave,
                entidad: "Operador",
                entidadId: operadorId,
                motivo: "Restablecimiento administrativo de credencial",
                detalle: "Usuario=" + existente.Usuario + "; RequiereCambioClave=" + requiereCambioClave,
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: admin);

            bool actualizado = _repositorio.ActualizarClave(operadorId, hash, requiereCambioClave, marcaUtc, evento);
            if (!actualizado)
            {
                throw new InvalidOperationException("No se pudo restablecer la contraseña del operador.");
            }

            _controlIntentos.Reiniciar(existente.Usuario);

            if (!_esRepositorioSql)
            {
                Auditoria.RegistrarInterno(
                    evento.Categoria,
                    evento.Operacion,
                    evento.Entidad,
                    evento.EntidadId,
                    evento.Motivo,
                    evento.Detalle,
                    evento.Resultado,
                    evento.FechaUtc,
                    admin);
            }
        }

        public void CambiarClavePropia(string claveActual, string nuevaClave, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado actual = Autorizacion.ExigirAutenticado("Cambiar contraseña propia");

            if (string.IsNullOrEmpty(claveActual))
            {
                throw new ArgumentException("Ingresa tu contraseña actual.", nameof(claveActual));
            }

            Operadores_conexion sqlCambio = _repositorio as Operadores_conexion;
            OperadorParametrosClave parametrosCambio;
            if (sqlCambio != null && sqlCambio.TryObtenerParametrosClave(actual.Usuario, out parametrosCambio))
            {
                if (parametrosCambio == null || !parametrosCambio.Encontrado)
                {
                    throw new InvalidOperationException("La cuenta actual no se encuentra activa.");
                }

                string hashActual = ClaveHasher.DerivarHashBase64(
                    claveActual,
                    parametrosCambio.ClaveSal,
                    parametrosCambio.ClaveIteraciones,
                    parametrosCambio.ClaveAlgoritmo);
                if (string.IsNullOrEmpty(hashActual))
                {
                    throw new InvalidOperationException("La contraseña actual no es correcta.");
                }

                if (string.Equals(claveActual, nuevaClave, StringComparison.Ordinal))
                {
                    throw new ArgumentException("La nueva contraseña debe ser diferente a la actual.", nameof(nuevaClave));
                }

                ClaveHashResultado nuevoHashServidor = ClaveHasher.GenerarHash(nuevaClave);
                DateTime marcaServidorUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

                bool actualizadoServidor = sqlCambio.CambiarClavePropiaServidor(
                    actual.TokenSesionServidor,
                    hashActual,
                    nuevoHashServidor,
                    actual.Rol,
                    actual.Usuario);
                if (!actualizadoServidor)
                {
                    throw new InvalidOperationException("No se pudo actualizar la contraseña.");
                }

                OperadorAutenticado actualizadoSesionServidor = new OperadorAutenticado(
                    actual.Id,
                    actual.Usuario,
                    actual.NombreCompleto,
                    actual.Rol,
                    actual.InicioSesionUtc,
                    requiereCambioClave: false,
                    tokenSesionServidor: actual.TokenSesionServidor);
                SesionOperador.Iniciar(actualizadoSesionServidor, marcaServidorUtc, conservarInicioSesion: true);
                return;
            }

            OperadorCredencialRegistro registro = _repositorio.ObtenerPorUsuario(actual.Usuario);
            if (registro == null || !registro.Cuenta.Activo)
            {
                throw new InvalidOperationException("La cuenta actual no se encuentra activa.");
            }

            bool claveValida = ClaveHasher.Verificar(
                claveActual,
                registro.ClaveHash,
                registro.ClaveSal,
                registro.ClaveIteraciones,
                registro.ClaveAlgoritmo);

            if (!claveValida)
            {
                throw new InvalidOperationException("La contraseña actual no es correcta.");
            }

            if (string.Equals(claveActual, nuevaClave, StringComparison.Ordinal))
            {
                throw new ArgumentException("La nueva contraseña debe ser diferente a la actual.", nameof(nuevaClave));
            }

            ClaveHashResultado nuevoHash = ClaveHasher.GenerarHash(nuevaClave);
            DateTime marcaUtc = ahoraUtc ?? SesionOperador.ObtenerAhoraUtc();

            OperadorAutenticado actualizadoSesion = new OperadorAutenticado(
                actual.Id,
                actual.Usuario,
                actual.NombreCompleto,
                actual.Rol,
                actual.InicioSesionUtc,
                requiereCambioClave: false,
                tokenSesionServidor: actual.TokenSesionServidor);

            EventoAuditoria evento = Auditoria.ConstruirEvento(
                CategoriaAuditoria.Operador,
                OperacionAuditoria.OperadorCambiarClave,
                entidad: "Operador",
                entidadId: actual.Id,
                motivo: null,
                detalle: "Cambio de contraseña realizado por el propio operador.",
                resultado: ResultadoAuditoria.Exitoso,
                fechaUtc: marcaUtc,
                operadorExplicito: actualizadoSesion);

            bool actualizado = _repositorio.ActualizarClave(actual.Id, nuevoHash, false, marcaUtc, evento);
            if (!actualizado)
            {
                throw new InvalidOperationException("No se pudo actualizar la contraseña.");
            }

            if (!_esRepositorioSql)
            {
                Auditoria.RegistrarInterno(
                    evento.Categoria,
                    evento.Operacion,
                    evento.Entidad,
                    evento.EntidadId,
                    evento.Motivo,
                    evento.Detalle,
                    evento.Resultado,
                    evento.FechaUtc,
                    actualizadoSesion);
            }

            SesionOperador.Iniciar(actualizadoSesion, marcaUtc, conservarInicioSesion: true);
        }

        /// <summary>
        /// Audita un inicio de sesión rechazado SIN revelar si la cuenta existe (#47): la fila es idéntica para una clave
        /// incorrecta, una cuenta inactiva o una inexistente, porque el login de runtime puede leer la auditoría. Nunca
        /// persiste el texto tecleado. Con la migración 008, el servidor guarda la cuenta real y el motivo en
        /// dbo.AuditoriaLoginRechazado (solo DBA).
        /// </summary>
        private static void RegistrarAuditoriaLoginFallido(DateTime marcaUtc)
        {
            try
            {
                Auditoria.RegistrarInterno(
                    CategoriaAuditoria.Sesion,
                    OperacionAuditoria.SesionLogin,
                    entidad: "Operador",
                    entidadId: null,
                    motivo: null,
                    detalle: "Intento de inicio de sesión rechazado.",
                    resultado: ResultadoAuditoria.Denegado,
                    fechaUtc: marcaUtc,
                    operadorExplicito: null,
                    usuarioSistemaFallback: "desconocido",
                    operadorIdFallback: null);
            }
            catch
            {
                // Nunca interrumpir la respuesta de autenticación por un fallo de auditoría.
            }
        }
    }
}
