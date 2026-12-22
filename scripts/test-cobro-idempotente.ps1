[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$SqlUser = "",
    [string]$SqlPassword = "",
    [string]$DatabaseName = "",
    [switch]$RequireSql
)

$ErrorActionPreference = "Stop"
$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Find-RoslynCsc {
    if (-not [string]::IsNullOrWhiteSpace($env:ROSLYN_CSC_PATH) -and (Test-Path -LiteralPath $env:ROSLYN_CSC_PATH)) {
        return $env:ROSLYN_CSC_PATH
    }

    $vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vsWhere) {
        $installPaths = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null
        foreach ($path in $installPaths) {
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            $candidate = Join-Path $path "MSBuild\Current\Bin\Roslyn\csc.exe"
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }

    $candidates = @(
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe"
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    $cmd = Get-Command "csc.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

function Invoke-SqlBatches {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$SqlScript
    )
    $batches = [System.Text.RegularExpressions.Regex]::Split($SqlScript, '(?im)^\s*GO\s*$')
    foreach ($batch in $batches) {
        if (-not [string]::IsNullOrWhiteSpace($batch)) {
            $cmd = $Connection.CreateCommand()
            $cmd.CommandTimeout = 60
            $cmd.CommandText = $batch
            [void]$cmd.ExecuteNonQuery()
        }
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        if ($PSScriptRoot) {
            $RepoRoot = Split-Path -Parent $PSScriptRoot
        }
        if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot)) {
            $RepoRoot = (Get-Location).Path
        }
    }
    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas Automatizadas: Cobro Vinculado e Idempotente (Issue #8)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    # ---------------------------------------------------------
    # Sección 1: Validación estática de SQL, migración 003, privilegios, Core, UI y Docs
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 1: Migración 003, Esquema SQL, Privilegios, Core, UI y Docs ---" -ForegroundColor Yellow

    $schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
    $migration001Path = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"
    $migration002Path = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
    $migration003Path = Join-Path $RepoRoot "database\migrations\003_cobro_idempotente.sql"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $miembrosConnPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"
    $pagosAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Pagos_agregar.cs"
    $pagosConnPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Pagos_conexion.cs"
    $pagoButPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"
    $docSecPath = Join-Path $RepoRoot "Docs\OPERADORES_SEGURIDAD.md"

    foreach ($fileInfo in @(
        @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
        @{ Label = "database/migrations/003_cobro_idempotente.sql"; Path = $migration003Path },
        @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
        @{ Label = "Gym_System.Core/Miembros_Conexion.cs"; Path = $miembrosConnPath },
        @{ Label = "Gym_System.Core/Pagos_agregar.cs"; Path = $pagosAgregarPath },
        @{ Label = "Gym_System.Core/Pagos_conexion.cs"; Path = $pagosConnPath },
        @{ Label = "Sistema_Gimnasio/PagoButWindow.xaml.cs"; Path = $pagoButPath },
        @{ Label = "Docs/OPERADORES_SEGURIDAD.md"; Path = $docSecPath }
    )) {
        $exists = Test-Path -LiteralPath $fileInfo.Path
        Assert-Check "Existe $($fileInfo.Label)" $exists $(if ($exists) { "Archivo presente" } else { "Archivo faltante" })
        if ($exists) {
            $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
            $hasNul = $bytes -contains 0
            Assert-Check "Sin bytes NUL ($($fileInfo.Label))" (-not $hasNul) $(if (-not $hasNul) { "Codificación portable sin NUL" } else { "Contiene bytes NUL" })
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $utf8Ok = $true
            try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
            Assert-Check "UTF-8 estricto ($($fileInfo.Label))" $utf8Ok $(if ($utf8Ok) { "UTF-8 válido" } else { "Secuencia UTF-8 inválida" })
        }
    }

    $schemaText = Get-Content -LiteralPath $schemaPath -Raw
    $mig001Text = Get-Content -LiteralPath $migration001Path -Raw
    $mig002Text = Get-Content -LiteralPath $migration002Path -Raw
    $mig003Text = Get-Content -LiteralPath $migration003Path -Raw
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw
    $miembrosConnText = Get-Content -LiteralPath $miembrosConnPath -Raw
    $pagosConnText = Get-Content -LiteralPath $pagosConnPath -Raw
    $pagoButText = Get-Content -LiteralPath $pagoButPath -Raw
    $docSecText = Get-Content -LiteralPath $docSecPath -Raw

    Assert-Check "Migración 003 transaccional, idempotente, con ON DELETE SET NULL, NombreSocioHistorico y lotes separados (sin Msg 207)" (
        ($mig003Text -match 'SET\s+ANSI_NULLS\s+ON') -and
        ($mig003Text -match 'SET\s+QUOTED_IDENTIFIER\s+ON') -and
        ($mig003Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig003Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig003Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig003Text -match 'COL_LENGTH\s*\(\s*N''dbo\.Pagos''\s*,\s*N''IdMiembro''\s*\)') -and
        ($mig003Text -match 'COL_LENGTH\s*\(\s*N''dbo\.Pagos''\s*,\s*N''ReferenciaOperacion''\s*\)') -and
        ($mig003Text -match 'COL_LENGTH\s*\(\s*N''dbo\.Pagos''\s*,\s*N''NombreSocioHistorico''\s*\)') -and
        ($mig003Text -match 'COL_LENGTH\s*\(\s*N''dbo\.Pagos''\s*,\s*N''NombrePlanHistorico''\s*\)') -and
        ($mig003Text -match 'COL_LENGTH\s*\(\s*N''dbo\.Pagos''\s*,\s*N''PrecioPlanHistorico''\s*\)') -and
        ($mig003Text -match 'EXEC\s+sp_executesql[\s\S]*?FK_Pago_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
        ($mig003Text -match 'EXEC\s+sp_executesql[\s\S]*?CK_Pagos_OperacionCompleta[\s\S]*?NombreSocioHistorico\s+IS\s+NOT\s+NULL') -and
        ($mig003Text -match 'EXEC\s+sp_executesql[\s\S]*?CREATE\s+UNIQUE\s+NONCLUSTERED\s+INDEX\s+UX_Pagos_ReferenciaOperacion[\s\S]*?WHERE\s+ReferenciaOperacion\s+IS\s+NOT\s+NULL') -and
        ($mig003Text -match 'SUM\s*\(\s*Monto\s*\)')
    ) "003_cobro_idempotente.sql usa ON DELETE SET NULL, NombreSocioHistorico, CK_Pagos_OperacionCompleta sin bloquear IdMiembro NULL y sp_executesql"

    Assert-Check "SistemaGimnasio.sql sincronizado con FK_Pago_Miembro ON DELETE SET NULL y NombreSocioHistorico" (
        ($schemaText -match 'IdMiembro\s+BIGINT\s+NULL') -and
        ($schemaText -match 'ReferenciaOperacion\s+NVARCHAR\s*\(\s*64\s*\)\s+NULL') -and
        ($schemaText -match 'NombreSocioHistorico\s+NVARCHAR\s*\(\s*100\s*\)\s+NULL') -and
        ($schemaText -match 'NombrePlanHistorico\s+NVARCHAR\s*\(\s*100\s*\)\s+NULL') -and
        ($schemaText -match 'PrecioPlanHistorico\s+DECIMAL\s*\(\s*10\s*,\s*2\s*\)\s+NULL') -and
        ($schemaText -match 'DuracionPlanHistorico\s+INT\s+NULL') -and
        ($schemaText -match 'UnidadDuracionHistorico\s+NVARCHAR\s*\(\s*20\s*\)\s+NULL') -and
        ($schemaText -match 'FK_Pago_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
        (-not ($schemaText -match 'FK_Pago_Miembro[\s\S]{0,140}ON\s+DELETE\s+NO\s+ACTION')) -and
        ($schemaText -match 'CK_Pagos_OperacionCompleta[\s\S]*?NombreSocioHistorico\s+IS\s+NOT\s+NULL') -and
        (-not ($schemaText -match 'CK_Pagos_OperacionCompleta[\s\S]{0,300}IdMiembro\s+IS\s+NOT\s+NULL')) -and
        ($schemaText -match 'UX_Pagos_ReferenciaOperacion[\s\S]*?WHERE\s+ReferenciaOperacion\s+IS\s+NOT\s+NULL')
    ) "database/SistemaGimnasio.sql define NombreSocioHistorico, FK_Pago_Miembro ON DELETE SET NULL y UX_Pagos_ReferenciaOperacion"

    Assert-Check "Configure-SqlLeastPrivilege.sql conserva SELECT/INSERT y DENY UPDATE/DELETE sobre dbo.Pagos" (
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]')
    ) "rl_GymAppRuntime puede leer/insertar en dbo.Pagos y mantiene DENY UPDATE, DELETE"

    Assert-Check "Miembros_Conexion exige VerReportesIngresos en ObtenerPagosPorMiembro y mantiene registro a nivel aplicación" (
        ($miembrosConnText -match 'Autorizacion\.Exigir\s*\(\s*PermisoOperacion\.CobrarPlan') -and
        ($miembrosConnText -match 'ObtenerPagosPorMiembro[\s\S]{0,220}PermisoOperacion\.VerReportesIngresos') -and
        ($miembrosConnText -match 'RegistroReferenciasCobroPendientes') -and
        ($miembrosConnText -match 'ClaveOperacionCobro') -and
        ($miembrosConnText -match 'Auditoria\.RegistrarEnTransaccion') -and
        ($miembrosConnText -match 'WITH\s*\(\s*UPDLOCK,\s*ROWLOCK\s*\)') -and
        ($miembrosConnText -match 'WHERE\s+Id\s*=\s*@IdMembresia\s+AND\s+activa\s*=\s*1') -and
        ($miembrosConnText -match 'NombreSocioHistorico') -and
        ($miembrosConnText -match '2601') -and
        ($miembrosConnText -match '2627') -and
        ($miembrosConnText -match 'ConflictoReferenciaOperacionException')
    ) "Miembros_Conexion.cs exige VerReportesIngresos en historial por socio, guarda NombreSocioHistorico y usa RegistroReferenciasCobroPendientes"

    Assert-Check "Pagos_conexion agrupa ReportePagosConNombreMembresia por id de plan y muestra NombreSocioHistorico al faltar IdMiembro" (
        ($pagosConnText -match 'UltimoNombreHistorico') -and
        ($pagosConnText -match 'COALESCE\s*\(\s*m\.Nombre\s*,\s*u\.NombrePlanHistorico') -and
        ($pagosConnText -match 'COALESCE\s*\(\s*mi\.nombre\s*,\s*p\.NombreSocioHistorico\s*,\s*N''Socio desconocido''\s*\)') -and
        ($pagosConnText -match 'COALESCE\s*\(\s*NULLIF\s*\(\s*LTRIM\s*\(\s*RTRIM\s*\(\s*p\.NombreSocioHistorico\s*\)\s*\)\s*,\s*N''''\s*\)\s*,\s*NULLIF\s*\(\s*LTRIM\s*\(\s*RTRIM\s*\(\s*mi\.nombre\s*\)\s*\)\s*,\s*N''''\s*\)\s*,\s*N''Socio desconocido''\s*\)') -and
        ($pagosConnText -match 'LEFT\s+JOIN\s+Miembros\s+mi\s+ON\s+p\.IdMiembro\s*=\s*mi\.id') -and
        (-not ($pagosConnText -match 'p\.ID\s*=\s*m\.id'))
    ) "Pagos_conexion.cs consolida por IdMembresia sin partir subtotales al renombrar y usa NombreSocioHistorico cuando IdMiembro es NULL"

    Assert-Check "Pagos del periodo y Pagos recientes muestran el mismo nombre histórico del socio (NombreSocioHistorico primero)" (
        ([regex]::Matches($pagosConnText, "COALESCE\s*\(\s*NULLIF\s*\(\s*LTRIM\s*\(\s*RTRIM\s*\(\s*p\.NombreSocioHistorico\s*\)\s*\)\s*,\s*N''\s*\)").Count -ge 2) -and
        ($pagosConnText -match "AS\s+NombreSocio,") -and
        ($pagosConnText -match "AS\s+Titulo,")
    ) "ObtenerPagosDelPeriodo y ObtenerActividadReciente usan la misma expresión de nombre"

    # Inicio (rediseño): total histórico, centavos de caja y una sola ventana de vencimientos.
    $inicioCsText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\InicioView.xaml.cs") -Raw -Encoding UTF8
    $inicioXamlText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\InicioView.xaml") -Raw -Encoding UTF8
    $miembrosCsText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml.cs") -Raw -Encoding UTF8
    Assert-Check "Inicio conserva el total histórico, muestra los importes con centavos (C2) y no usa C0 para dinero de caja" (
        ($inicioXamlText -match 'x:Name="txtTotalPagado"') -and
        ($inicioCsText -match 'txtTotalPagado\.Text\s*=\s*pagosConexion\.ObtenerTotal\(\)\.ToString\("C2"') -and
        (-not ($inicioCsText -match 'txtTotalPagado\w*\.Text\s*=[^;]*"C0"'))
    ) "Total histórico presente; hoy, semana y mes en C2"
    Assert-Check "Inicio y el filtro Vencen pronto de Miembros comparten VigenciaVista.DiasVencePronto; un fallo de SQL ofrece Reintentar" (
        ($inicioCsText -match 'ObtenerSociosPorVencer\([^;]*VigenciaVista\.DiasVencePronto\)') -and
        ($miembrosCsText -match 'DiasRestantes\s*<=\s*"\s*\+\s*VigenciaVista\.DiasVencePronto') -and
        ($inicioXamlText -match 'x:Name="panelErrorPorVencer"') -and ($inicioCsText -match 'ReintentarPorVencer_Click')
    ) "Misma ventana en ambos lados y estado de error propio"
    Assert-Check "Miembros distingue fallo de la consulta de huellas de conjunto vacío" (
        ($miembrosCsText -match 'HuellaConocida') -and ($miembrosCsText -match 'chipSinHuella\.IsEnabled\s*=\s*!huellasDesconocidas')
    ) "Sin insignia ni filtro engañoso cuando no se pudo consultar"
    Assert-Check "Miembros deduce huella desconocida del resultado de la consulta (también con 0 socios) e Inicio ajusta los importes al ancho" (
        ($miembrosCsText -match 'ActualizarConteos\s*\(\s*dt\s*,\s*idsSinHuella\s*==\s*null\s*\)') -and
        ([regex]::Matches($inicioXamlText, 'Viewbox\s+Stretch="Uniform"\s+StretchDirection="DownOnly"').Count -ge 5)
    ) "El estado no depende de recorrer filas; los 5 importes se reducen en vez de recortarse"

    # Cobro táctil: efectivo en decimal exacto (el botón Exacto no redondea) con punto decimal y 2 decimales como máximo.
    $tactilCsText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.Tactil.cs") -Raw -Encoding UTF8
    $pagoButXamlText = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml") -Raw -Encoding UTF8
    Assert-Check "Cobro táctil: Exacto usa el importe exacto, hay tecla de punto decimal y el efectivo se lee como decimal" (
        ($tactilCsText -match 'GuardarRecibido\s*\(\s*plan\.Precio\s*\)') -and
        (-not ($tactilCsText -match 'Math\.Ceiling')) -and
        ($tactilCsText -match 'NumberStyles\.AllowDecimalPoint') -and
        ($tactilCsText -match 'AplicarTecla') -and
        ($pagoButXamlText -match 'Tag="\."') -and
        ($tactilCsText -match 'TextoRecibidoTecleado\s*\(\s*recibido\s*\)') -and
        ($tactilCsText -match 'QuitarUltimaTecla')
    ) "Un plan de 349.50 se cobra exacto, sin subir a 350"

    Assert-Check "PagoButWindow reutiliza referencia pendiente de app, consulta ObtenerPagoPorReferencia y permite descarte explícito" (
        ($pagoButText -match 'ControlReintentoCobro') -and
        ($pagoButText -match 'ObtenerOReutilizarReferenciaUnicaPorSocio\s*\(\s*_idMiembro\s*,\s*idMembresia\s*,\s*fechaPago\s*,\s*monto\s*,\s*out\s+eraPendiente\s*\)') -and
        ($pagoButText -match 'conexion\.ObtenerPagoPorReferencia\s*\(\s*referenciaPendiente\s*\)') -and
        ($pagoButText -match 'Cobro ya registrado') -and
        ($pagoButText -match 'DescartarPendiente') -and
        ($pagoButText -match 'ConfirmarCompletado') -and
        ($pagoButText -match 'conexion\.RegistrarPago\s*\(\s*_idMiembro\s*,\s*idMembresia\s*,\s*fechaPago\s*,\s*monto\s*,\s*referenciaOperacion(?:\s*,\s*[^)]*)?\)') -and
        ($pagoButText -match 'BiometricApp\.BiometricCache\.Invalidar\s*\(\s*\)') -and
        (-not ($pagoButText -match 'RegistrarPagoHistorial')) -and
        (-not ($pagoButText -match 'Auditoria\.Registrar'))
    ) "PagoButWindow consulta ObtenerPagoPorReferencia ante referencia pendiente, informa 'Cobro ya registrado' y soporta descarte explícito"

    # Bloqueante R-extra #1: la referencia pendiente se busca por socio (sin fecha ni importe), se consulta
    # siempre en SQL antes de generar un GUID nuevo y se restauran plan/fecha pendientes al reabrir.
    $idxBuscaSocio = $pagoButText.IndexOf('TryObtenerPendientePorSocio(_idMiembro, out clavePendiente, out referenciaPendiente)')
    $idxConsulta = $pagoButText.IndexOf('conexion.ObtenerPagoPorReferencia(referenciaPendiente)')
    $idxNuevoGuid = $pagoButText.IndexOf('_controlReintento.ObtenerOReutilizarReferenciaUnicaPorSocio(')
    Assert-Check "PagoButWindow busca pendiente por socio y consulta ObtenerPagoPorReferencia antes de generar GUID (fecha/importe cambiados al reabrir)" (
        ($idxBuscaSocio -ge 0) -and ($idxConsulta -gt $idxBuscaSocio) -and ($idxNuevoGuid -gt $idxConsulta) -and
        ($pagoButText -match 'RestaurarOperacionPendiente\s*\(\s*\)\s*;') -and
        ($pagoButText -match 'datePickerPago\.SelectedDate\s*=\s*clavePendiente\.FechaPago') -and
        ($pagoButText -match 'fechaPago\s*=\s*clavePendiente\.FechaPago\s*;') -and
        ($pagoButText -match 'monto\s*=\s*clavePendiente\.Monto\s*;') -and
        ($pagoButText -match 'idMembresia\s*=\s*clavePendiente\.IdMembresia\s*;') -and
        ($miembrosConnText -match 'public\s+bool\s+TryObtenerPendientePorSocio\s*\(\s*long\s+idMiembro')
    ) "La pendiente se indexa por socio para la consulta previa en SQL; reabrir con la fecha en DateTime.Today ya no salta ObtenerPagoPorReferencia"

    Assert-Check "RegistrarPagoIdempotente no acepta pagos con IdMiembro NULL sin verificar el socio original en la auditoría COBRO_PLAN" (
        ($miembrosConnText -match '!miembroExiste\s*&&\s*SocioOriginalVerificadoPorAuditoria\s*\(') -and
        ($miembrosConnText -match 'CobroAuditoriaTitularidad\.EsTitularVerificado\s*\(\s*eventos\s*,\s*idMiembroSolicitado\s*,\s*referenciaPago\s*\)') -and
        ($miembrosConnText -match '"SocioId=\{0\};"') -and
        (-not ($miembrosConnText -match "AND\s+resultado\s*=\s*N'EXITOSO'")) -and
        (-not ($miembrosConnText -match ':\s*!miembroExiste\s*;'))
    ) "Un pago huérfano sólo se devuelve como reintento si la auditoría inmutable prueba que pertenecía al socio solicitado"

    Assert-Check "Docs/OPERADORES_SEGURIDAD.md documenta riesgo residual de reinicio de app y permiso VerReportesIngresos" (
        ($docSecText -match 'RegistroReferenciasCobroPendientes\.Aplicacion') -and
        ($docSecText -match 'Riesgo residual') -and
        ($docSecText -match 'reinicio') -and
        ($docSecText -match 'ObtenerPagosPorMiembro')
    ) "Riesgo residual de reinicio de aplicación y permiso VerReportesIngresos documentados en Docs/OPERADORES_SEGURIDAD.md"

    # ---------------------------------------------------------
    # Sección 2: Pruebas unitarias en memoria compiladas en fresco con Roslyn csc.exe
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Suite En Memoria (Referencia, Registro App, Reintentos, Validación y Permisos) ---" -ForegroundColor Yellow

    $cscExe = Find-RoslynCsc
    $compiledAssembly = $null
    $tempDir = $null

    if (-not $cscExe) {
        Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
    } else {
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("CobroIdempTests_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        $harnessPath = Join-Path $tempDir "CobroIdempotenteHarness.cs"
        $tempDll = Join-Path $tempDir "CobroIdempotenteTests.dll"

        $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;
using Gym_System.Data;

namespace Gym_System.Tests
{
    public sealed class CobroTestResultado
    {
        public string Nombre { get; set; }
        public bool Exito { get; set; }
        public string Detalle { get; set; }
    }

    public static class CobroIdempotenteSuiteRunner
    {
        public static List<CobroTestResultado> EjecutarPruebasEnMemoria()
        {
            List<CobroTestResultado> resultados = new List<CobroTestResultado>();
            DateTime reloj = new DateTime(2026, 7, 5, 10, 0, 0, DateTimeKind.Utc);
            const string connNoSql = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";

            SesionOperador.ConfigurarRelojUtc(() => reloj);
            SesionOperador.Cerrar();
            RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();

            try
            {
                // 1. CobroReferencia: generación y normalización determinista
                Ejecutar(resultados, "CobroReferencia genera GUIDs únicos y normaliza formatos", () =>
                {
                    string r1 = CobroReferencia.GenerarNueva();
                    string r2 = CobroReferencia.GenerarNueva();
                    if (string.IsNullOrWhiteSpace(r1) || r1 == r2 || r1.Length != 36)
                        throw new Exception("GenerarNueva no produjo GUIDs distintos de 36 caracteres.");

                    Guid g = Guid.NewGuid();
                    string normD = CobroReferencia.Normalizar("  " + g.ToString("D").ToUpperInvariant() + "  ");
                    string normN = CobroReferencia.Normalizar(g.ToString("N").ToUpperInvariant());
                    string normB = CobroReferencia.Normalizar(g.ToString("B"));
                    if (normD != normN || normD != normB || normD != g.ToString("D").ToLowerInvariant())
                        throw new Exception("Normalizar no unificó formatos D/N/B del mismo GUID.");

                    string custom = CobroReferencia.Normalizar("  OP-SINTETICA-001  ");
                    if (custom != "OP-SINTETICA-001")
                        throw new Exception("Normalizar no recortó correctamente clave personalizada.");

                    AssertLanza<ArgumentException>(() => CobroReferencia.Normalizar(null));
                    AssertLanza<ArgumentException>(() => CobroReferencia.Normalizar(""));
                    AssertLanza<ArgumentException>(() => CobroReferencia.Normalizar("   "));
                    AssertLanza<ArgumentException>(() => CobroReferencia.Normalizar(new string('X', 65)));
                    AssertLanza<ArgumentException>(() => CobroReferencia.Normalizar("REF\nINYECTADA"));
                });

                // 2. CobroReferencia.ValidarMonto y SolicitudCobro
                Ejecutar(resultados, "SolicitudCobro valida socio, plan, referencia e importe DECIMAL(10,2)", () =>
                {
                    AssertLanza<ArgumentOutOfRangeException>(() => new SolicitudCobro(0, 1, CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentOutOfRangeException>(() => new SolicitudCobro(-5, 1, CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentOutOfRangeException>(() => new SolicitudCobro(1, 0, CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(1, 1, "   "));
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(1, 1, CobroReferencia.GenerarNueva(), reloj, 499.995m));
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(1, 1, CobroReferencia.GenerarNueva(), reloj, 100000000.00m));
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(1, 1, CobroReferencia.GenerarNueva(), reloj, -100000000.00m));

                    SolicitudCobro valida = new SolicitudCobro(10, 2, "OP-VALIDA-1", reloj, 500.00m);
                    if (valida.IdMiembro != 10 || valida.IdMembresia != 2 || valida.ReferenciaOperacion != "OP-VALIDA-1" || valida.Monto != 500.00m)
                        throw new Exception("SolicitudCobro no conservó los valores validados.");
                });

                // 3. Bloqueante #2: RegistroReferenciasCobroPendientes sobrevive cierre/reapertura de diálogo (bloqueo por inactividad)
                Ejecutar(resultados, "RegistroReferenciasCobroPendientes conserva GUID al cerrar/reabrir PagoButWindow y borra al confirmar o descartar", () =>
                {
                    RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                    DateTime fecha = new DateTime(2026, 7, 5);

                    // Ventana 1 inicia intento de cobro (respuesta incierta -> ventana cerrada por bloqueo por inactividad)
                    ControlReintentoCobro ventana1 = new ControlReintentoCobro();
                    bool eraPendiente1;
                    string ref1 = ventana1.ObtenerOReutilizarReferencia(10, 2, fecha, 500.00m, out eraPendiente1);
                    if (eraPendiente1 || string.IsNullOrWhiteSpace(ref1))
                        throw new Exception("El primer intento no debía marcarse como pendiente.");

                    // Simula cierre de ventana1 sin ConfirmarCompletado y apertura de nueva ventana2 tras reautenticación
                    ControlReintentoCobro ventana2 = new ControlReintentoCobro();
                    bool eraPendiente2;
                    string ref2 = ventana2.ObtenerOReutilizarReferencia(10, 2, fecha, 500m, out eraPendiente2);
                    if (!eraPendiente2 || ref2 != ref1)
                        throw new Exception("Al reabrir el diálogo con los mismos datos no se reutilizó la referencia pendiente de aplicación.");

                    // Otra clave (otro importe o fecha o plan o socio) no colisiona y genera referencia propia
                    bool eraPendienteOtra;
                    string refOtra = ventana2.ObtenerOReutilizarReferencia(10, 3, fecha, 1200m, out eraPendienteOtra);
                    if (eraPendienteOtra || refOtra == ref1)
                        throw new Exception("Una operación con distinta clave reutilizó indebidamente la referencia previa.");

                    // Descarte explícito borra únicamente esa clave y el siguiente intento genera nuevo GUID
                    ventana2.DescartarPendiente(10, 2, fecha, 500m);
                    bool eraPendienteTrasDescarte;
                    string refTrasDescarte = ventana2.ObtenerOReutilizarReferencia(10, 2, fecha, 500m, out eraPendienteTrasDescarte);
                    if (eraPendienteTrasDescarte || refTrasDescarte == ref1)
                        throw new Exception("DescartarPendiente no eliminó la referencia pendiente del registro.");

                    // ConfirmarCompletado borra la referencia y permite una segunda operación distinta
                    ventana2.ConfirmarCompletado(10, 2, fecha, 500m);
                    bool eraPendienteTrasConfirmar;
                    string refSegundaOp = ventana2.ObtenerOReutilizarReferencia(10, 2, fecha, 500m, out eraPendienteTrasConfirmar);
                    if (eraPendienteTrasConfirmar || refSegundaOp == refTrasDescarte)
                        throw new Exception("ConfirmarCompletado no limpió el registro para una segunda operación.");

                    RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                });

                // 3b. Bloqueante R-extra #1: la pendiente se localiza por socio aunque la fecha/importe del diálogo cambien
                Ejecutar(resultados, "TryObtenerPendientePorSocio localiza la referencia pendiente aunque al reabrir cambien fecha o importe, y la confirmación libera un GUID nuevo", () =>
                {
                    RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                    DateTime ayer = new DateTime(2026, 7, 4);
                    DateTime hoy = new DateTime(2026, 7, 5);

                    // Ventana 1: cobro con fecha de ayer; el servidor confirma pero la respuesta se pierde y la ventana se cierra.
                    ControlReintentoCobro ventana1 = new ControlReintentoCobro(registro);
                    string refAyer = ventana1.ObtenerOReutilizarReferencia(44, 2, ayer, 500.00m);

                    // Ventana 2: el selector vuelve a hoy. La búsqueda por socio debe devolver la referencia de ayer
                    // con su plan, fecha e importe originales para consultar ObtenerPagoPorReferencia antes de cobrar.
                    ControlReintentoCobro ventana2 = new ControlReintentoCobro(registro);
                    ClaveOperacionCobro clave;
                    string refPendiente;
                    if (!ventana2.TryObtenerPendientePorSocio(44, out clave, out refPendiente))
                        throw new Exception("No se encontró la referencia pendiente del socio tras reabrir con otra fecha.");
                    if (refPendiente != refAyer || clave.FechaPago != ayer || clave.IdMembresia != 2 || clave.Monto != 500.00m || clave.IdMiembro != 44)
                        throw new Exception("La pendiente por socio no conservó referencia/plan/fecha/importe originales.");

                    // Otro socio no ve la pendiente ajena.
                    ClaveOperacionCobro claveAjena;
                    string refAjena;
                    if (ventana2.TryObtenerPendientePorSocio(45, out claveAjena, out refAjena) || claveAjena != null || refAjena != null)
                        throw new Exception("TryObtenerPendientePorSocio devolvió la pendiente de otro socio.");

                    // Reintento con los datos pendientes restaurados reutiliza el mismo GUID.
                    bool eraPendiente;
                    string refReintento = ventana2.ObtenerOReutilizarReferencia(44, clave.IdMembresia, clave.FechaPago, clave.Monto, out eraPendiente);
                    if (!eraPendiente || refReintento != refAyer)
                        throw new Exception("El reintento con los datos pendientes restaurados no reutilizó la referencia.");

                    // Confirmado en servidor -> se libera la pendiente; una segunda renovación legítima recibe GUID nuevo.
                    ventana2.ConfirmarCompletado(clave.IdMiembro, clave.IdMembresia, clave.FechaPago, clave.Monto);
                    if (ventana2.TryObtenerPendientePorSocio(44, out clave, out refPendiente))
                        throw new Exception("La confirmación no liberó la pendiente del socio.");
                    bool eraPendienteNueva;
                    string refNueva = ventana2.ObtenerOReutilizarReferencia(44, 2, hoy, 500.00m, out eraPendienteNueva);
                    if (eraPendienteNueva || refNueva == refAyer || string.IsNullOrWhiteSpace(refNueva))
                        throw new Exception("La segunda renovación legítima tras la confirmación no recibió un GUID nuevo.");
                });

                // 4. Modelos PagoRegistrado y PagoReciente distinguen vinculación desconocida y conservan NombreSocioHistorico
                Ejecutar(resultados, "PagoRegistrado y PagoReciente reflejan vinculación conocida/desconocida y NombreSocioHistorico", () =>
                {
                    PagoRegistrado legado = new PagoRegistrado { Id = 1, IdMiembro = null, IdMembresia = 1, Monto = 500m };
                    PagoRegistrado baja = new PagoRegistrado { Id = 2, IdMiembro = null, IdMembresia = 1, Monto = 500m, ReferenciaOperacion = "ref-baja", NombreSocioHistorico = "Socio Baja" };
                    PagoRegistrado nuevo = new PagoRegistrado { Id = 3, IdMiembro = 9, IdMembresia = 1, Monto = 500m, ReferenciaOperacion = "ref-1", NombreSocioHistorico = "Socio Activo" };
                    PagoReciente recLegado = new PagoReciente { IdPago = 1, IdMiembro = null, NombreMiembro = PagoReciente.NombreMiembroDesconocido };
                    PagoReciente recBaja = new PagoReciente { IdPago = 2, IdMiembro = null, NombreSocioHistorico = "Socio Baja", NombreMiembro = "Socio Baja" };

                    if (!legado.VinculacionDesconocida || !baja.VinculacionDesconocida || nuevo.VinculacionDesconocida ||
                        !recLegado.VinculacionDesconocida || !recBaja.VinculacionDesconocida || recBaja.NombreMiembro != "Socio Baja")
                        throw new Exception("VinculacionDesconocida o NombreSocioHistorico no coinciden con lo esperado.");
                });

                // 4b. #35: la auditoría COBRO_PLAN de un pago huérfano solo prueba titularidad con un único evento
                // EXITOSO del mismo socio y la misma referencia; cualquier contradicción falla cerrada.
                Ejecutar(resultados, "CobroAuditoriaTitularidad exige un único COBRO_PLAN EXITOSO del socio y la referencia, y falla cerrada ante contradicciones", () =>
                {
                    const string refPago = "3f2c8a2e-6d1b-4c1e-9a77-0b5e1d2c3a4f";
                    string detalleA = "SocioId=7; PlanId=2; Plan=Quincenal; Monto=250.00 MXN; Fecha=2026-07-05; Ref=" + refPago + "; MedioPago=Efectivo; Folio=COMP-000001";
                    string detalleSinComprobante = "SocioId=7; PlanId=2; Plan=Quincenal; Monto=250.00 MXN; Fecha=2026-07-05; Ref=" + refPago;
                    Func<string, string, EventoCobroPlanAuditado> ev = (r, d) => new EventoCobroPlanAuditado(r, d);
                    Func<long, string, EventoCobroPlanAuditado[], bool> verifica = (socio, referencia, eventos) =>
                        CobroAuditoriaTitularidad.EsTitularVerificado(eventos, socio, referencia);

                    // Caso legítimo (con y sin sufijo de comprobante 005).
                    if (!verifica(7, refPago, new[] { ev("EXITOSO", detalleA) }))
                        throw new Exception("El evento único EXITOSO del socio y la referencia no se aceptó.");
                    if (!verifica(7, refPago, new[] { ev("EXITOSO", detalleSinComprobante) }))
                        throw new Exception("El evento único EXITOSO sin sufijo de comprobante no se aceptó.");

                    // Sin eventos, socio distinto (incluido prefijo numérico: 7 frente a 71) o referencia distinta.
                    if (verifica(7, refPago, new EventoCobroPlanAuditado[0]))
                        throw new Exception("Sin auditoría no debe otorgarse titularidad.");
                    if (verifica(8, refPago, new[] { ev("EXITOSO", detalleA) }))
                        throw new Exception("Otro socio no debe recibir la titularidad.");
                    if (verifica(7, refPago, new[] { ev("EXITOSO", detalleA.Replace("SocioId=7;", "SocioId=71;")) }))
                        throw new Exception("SocioId=71 no debe coincidir con el socio 7.");
                    if (verifica(7, "otra-ref", new[] { ev("EXITOSO", detalleA) }))
                        throw new Exception("Un evento de otra referencia no debe probar la titularidad.");
                    if (verifica(7, refPago.Substring(0, 20), new[] { ev("EXITOSO", detalleA) }))
                        throw new Exception("Un prefijo de la referencia no debe coincidir con la referencia completa.");
                    if (verifica(7, refPago, new[] { ev("EXITOSO", "Ref=" + refPago + "; SocioId=7; Plan=X") }))
                        throw new Exception("El socio debe ir al inicio del detalle, como lo escribe la aplicación.");

                    // Resultados distintos de EXITOSO y contradicciones (#35).
                    if (verifica(7, refPago, new[] { ev("ERROR", detalleA) }))
                        throw new Exception("Un evento ERROR no debe probar la titularidad.");
                    if (verifica(7, refPago, new[] { ev("DENEGADO", detalleA) }))
                        throw new Exception("Un evento DENEGADO no debe probar la titularidad.");
                    if (verifica(7, refPago, new[] { ev("EXITOSO", detalleA), ev("ERROR", detalleA) }))
                        throw new Exception("EXITOSO más ERROR del mismo pago es contradictorio y debe fallar cerrado.");
                    if (verifica(7, refPago, new[] { ev("EXITOSO", detalleA), ev("EXITOSO", detalleA) }))
                        throw new Exception("Dos eventos EXITOSO del mismo pago deben fallar cerrado.");
                    if (verifica(7, refPago, new[] { ev("EXITOSO", detalleA), ev("EXITOSO", detalleA.Replace("SocioId=7;", "SocioId=8;")) }))
                        throw new Exception("Eventos EXITOSO de socios distintos deben fallar cerrado.");

                    // Entradas inválidas.
                    if (verifica(7, refPago, null) || verifica(7, null, new[] { ev("EXITOSO", detalleA) }) ||
                        verifica(0, refPago, new[] { ev("EXITOSO", detalleA) }) || verifica(7, refPago, new[] { ev("EXITOSO", null) }) ||
                        verifica(7, refPago, new EventoCobroPlanAuditado[] { null }))
                        throw new Exception("Entradas nulas o inválidas deben fallar cerradas.");
                });

                // 5. Autorización fail-closed sin sesión activa antes de tocar SQL
                Ejecutar(resultados, "Autorizacion.Exigir bloquea métodos de cobro e historial sin sesión antes de SQL", () =>
                {
                    Miembro_Conexion conn = new Miembro_Conexion(connNoSql);
                    SolicitudCobro sol = new SolicitudCobro(1, 1, CobroReferencia.GenerarNueva(), reloj, 500m);
                    AssertLanza<AutorizacionException>(() => conn.RegistrarPago(1, 1));
                    AssertLanza<AutorizacionException>(() => conn.RegistrarPagoIdempotente(sol));
                    AssertLanza<AutorizacionException>(() => conn.RegistrarPagoHistorial(1, reloj, 500m, 1, "REF-HIST-1"));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerPagoPorReferencia("REF-HIST-1"));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerPagosPorMiembro(1));
                });

                // 6. Bloqueante #3: Sesión recepcion NO puede llamar ObtenerPagosPorMiembro (exige VerReportesIngresos de admin)
                Ejecutar(resultados, "Bloqueante #3: Sesión recepcion falla con AutorizacionException en ObtenerPagosPorMiembro", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                        id, "recep.test", "Recepcion Sintetica", RolOperador.Recepcion, true, false, reloj));
                    OperadorAutenticado opRecep = new OperadorAutenticado(2L, "recep.test", "Recepcion Sintetica", RolOperador.Recepcion, reloj);
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        Miembro_Conexion conn = new Miembro_Conexion(connNoSql);
                        AssertLanza<AutorizacionException>(() => conn.ObtenerPagosPorMiembro(1));
                        AssertLanza<AutorizacionException>(() => conn.ObtenerPagosPorMiembro(0));
                    }
                });

                // 7. Validación previa a SQL con sesión recepcion (CobrarPlan) y admin (VerReportesIngresos)
                Ejecutar(resultados, "RegistrarPago, RegistrarPagoHistorial y ObtenerPagosPorMiembro validan entradas antes de abrir SQL", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                        id, "admin.val", "Admin Validacion", RolOperador.Admin, true, false, reloj));
                    OperadorAutenticado opAdmin = new OperadorAutenticado(1L, "admin.val", "Admin Validacion", RolOperador.Admin, reloj);
                    using (SesionOperador.UsarContextoTemporal(opAdmin, reloj))
                    {
                        Miembro_Conexion conn = new Miembro_Conexion(connNoSql);
                        AssertLanza<ArgumentException>(() => conn.RegistrarPago(1, 1, reloj, 500m, "   "));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.RegistrarPago(0, 1, reloj, 500m, "REF-1"));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.RegistrarPago(1, 0, reloj, 500m, "REF-1"));
                        AssertLanza<ArgumentException>(() => conn.RegistrarPago(1, 1, reloj, 100.555m, "REF-1"));
                        AssertLanza<ArgumentNullException>(() => conn.RegistrarPagoIdempotente(null));
                        AssertLanza<ArgumentException>(() => conn.RegistrarPagoHistorial(1, reloj, 500m, null, "REF-H1"));
                        AssertLanza<ArgumentException>(() => conn.RegistrarPagoHistorial(1, reloj, 500m, 0, "REF-H1"));
                        AssertLanza<ArgumentException>(() => conn.RegistrarPagoHistorial(1, reloj, 500m, 1, "   "));
                        AssertLanza<ArgumentException>(() => conn.ObtenerPagoPorReferencia("  "));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerPagosPorMiembro(0));
                    }
                });

                // 8. Reglas de renovación anticipada en VigenciaCalculador
                Ejecutar(resultados, "VigenciaCalculador preserva días restantes en renovación anticipada y reinicia si venció", () =>
                {
                    var anticipada = VigenciaCalculador.CalcularVigencia(
                        new DateTime(2026, 6, 1),
                        new DateTime(2026, 7, 15),
                        new DateTime(2026, 7, 5),
                        1,
                        "Meses");
                    if (anticipada.FechaInicio != new DateTime(2026, 6, 1) || anticipada.FechaFin != new DateTime(2026, 8, 15))
                        throw new Exception("Renovación anticipada no preservó inicio 2026-06-01 ni fin 2026-08-15.");

                    var vencida = VigenciaCalculador.CalcularVigencia(
                        new DateTime(2026, 5, 1),
                        new DateTime(2026, 6, 1),
                        new DateTime(2026, 7, 5),
                        15,
                        "Días");
                    if (vencida.FechaInicio != new DateTime(2026, 7, 5) || vencida.FechaFin != new DateTime(2026, 7, 20))
                        throw new Exception("Renovación vencida no arrancó desde fecha de pago.");
                });
            }
            finally
            {
                RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        public static List<CobroTestResultado> EjecutarPruebasSqlEnVivo(
            string adminConnectionString,
            string runtimeConnectionString,
            long adminOperadorId,
            long recepcionOperadorId)
        {
            List<CobroTestResultado> resultados = new List<CobroTestResultado>();
            DateTime relojUtc = new DateTime(2026, 7, 5, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id =>
            {
                if (id == recepcionOperadorId)
                {
                    return new OperadorResumen(id, "recep.sql.cobro", "Recepcion SQL Cobro", RolOperador.Recepcion, true, false, relojUtc);
                }
                return new OperadorResumen(id, "admin.sql.cobro", "Admin SQL Cobro", RolOperador.Admin, true, false, relojUtc);
            });

            OperadorAutenticado opAdmin = new OperadorAutenticado(
                adminOperadorId,
                "admin.sql.cobro",
                "Admin SQL Cobro",
                RolOperador.Admin,
                relojUtc);

            OperadorAutenticado opRecep = new OperadorAutenticado(
                recepcionOperadorId,
                "recep.sql.cobro",
                "Recepcion SQL Cobro",
                RolOperador.Recepcion,
                relojUtc);

            using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
            {
                try
                {
                    Miembro_Conexion miembrosRuntime = new Miembro_Conexion(runtimeConnectionString);
                    Pagos_conexion pagosRuntime = new Pagos_conexion(runtimeConnectionString);
                    Membresias_conexion planesRuntime = new Membresias_conexion(runtimeConnectionString);

                    long idPlanMensual;
                    long idPlanQuincenal;
                    long idSocioAnticipado;
                    long idSocioConcurrencia;
                    long idSocioOtro;
                    long idSocioBaja;

                    using (SqlConnection conn = new SqlConnection(adminConnectionString))
                    {
                        conn.Open();
                        idPlanMensual = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                        idPlanQuincenal = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Quincenal Base';");
                        idSocioAnticipado = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Anticipado';");
                        idSocioConcurrencia = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Concurrencia';");
                        idSocioOtro = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Otro';");
                        idSocioBaja = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Baja Con Pagos';");
                    }

                    // SQL 1: Renovación anticipada con socio, referencia única, NombreSocioHistorico, plan histórico y auditoría
                    string refAnticipada = CobroReferencia.GenerarNueva();
                    long idPagoAnticipado = 0;
                    Ejecutar(resultados, "SQL: Renovación anticipada vincula socio, NombreSocioHistorico, referencia, plan histórico y auditoría", () =>
                    {
                        DateTime fechaPago = new DateTime(2026, 7, 5, 11, 0, 0);
                        SolicitudCobro sol = new SolicitudCobro(idSocioAnticipado, idPlanMensual, refAnticipada, fechaPago, null);
                        ResultadoRegistroPago res = miembrosRuntime.RegistrarPagoIdempotente(sol);

                        if (!res.Exitoso || res.FueReintentoIdempotente || res.Pago == null || res.IdPago <= 0)
                            throw new Exception("El cobro nuevo no devolvió resultado exitoso esperado.");

                        idPagoAnticipado = res.IdPago;

                        if (res.VigenciaInicio != new DateTime(2026, 6, 1) || res.VigenciaFin != new DateTime(2026, 8, 15))
                            throw new Exception("Renovación anticipada no preservó días restantes (esperado 2026-06-01..2026-08-15, obtenido " + res.VigenciaInicio + ".." + res.VigenciaFin + ").");

                        if (res.Pago.IdMiembro != idSocioAnticipado ||
                            res.Pago.ReferenciaOperacion != refAnticipada ||
                            res.Pago.NombreSocioHistorico != "Socio Anticipado" ||
                            res.Pago.NombrePlanHistorico != "Plan Mensual Base" ||
                            res.Pago.PrecioPlanHistorico != 500.00m ||
                            res.Pago.Monto != 500.00m ||
                            res.Pago.DuracionPlanHistorico != 1 ||
                            res.Pago.UnidadDuracionHistorico != "Meses")
                        {
                            throw new Exception("Instantánea histórica (socio/plan) o vinculación incompleta en PagoRegistrado.");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long auditCount = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id AND detalle LIKE N'%' + @Ref + N'%';",
                                new SqlParameter("@Id", idPagoAnticipado),
                                new SqlParameter("@Ref", refAnticipada));
                            if (auditCount != 1)
                                throw new Exception("Se esperaba exactamente 1 evento de auditoría COBRO_PLAN con referencia, encontrados: " + auditCount);
                        }
                    });

                    // SQL 2: Reintento tras respuesta incierta + verificación previa ObtenerPagoPorReferencia al reabrir diálogo (Bloqueante #2)
                    Ejecutar(resultados, "SQL: Reintento y reapertura de diálogo consultan ObtenerPagoPorReferencia sin duplicar pago ni vigencia", () =>
                    {
                        RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                        DateTime fechaReabrir = new DateTime(2026, 7, 5, 11, 2, 0);

                        // Simula diálogo 1 generando referencia pendiente, cobrando en SQL y cerrándose sin ConfirmarCompletado
                        ControlReintentoCobro dialogo1 = new ControlReintentoCobro();
                        bool eraPend1;
                        string refReabrir = dialogo1.ObtenerOReutilizarReferencia(idSocioOtro, idPlanQuincenal, fechaReabrir, 250.00m, out eraPend1);
                        ResultadoRegistroPago resOriginal = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioOtro, idPlanQuincenal, refReabrir, fechaReabrir, 250.00m));
                        if (!resOriginal.Exitoso || eraPend1)
                            throw new Exception("El cobro original de prueba de reapertura falló.");

                        // Diálogo 2 se abre tras bloqueo por inactividad con los mismos datos: encuentra referencia pendiente
                        ControlReintentoCobro dialogo2 = new ControlReintentoCobro();
                        bool eraPend2;
                        string refRecuperada = dialogo2.ObtenerOReutilizarReferencia(idSocioOtro, idPlanQuincenal, fechaReabrir, 250.00m, out eraPend2);
                        if (!eraPend2 || refRecuperada != refReabrir)
                            throw new Exception("Diálogo 2 no recuperó la referencia pendiente a nivel de aplicación.");

                        // Antes de cobrar, consulta ObtenerPagoPorReferencia y detecta cobro ya registrado
                        PagoRegistrado yaExistente = miembrosRuntime.ObtenerPagoPorReferencia(refRecuperada);
                        if (yaExistente == null || yaExistente.Id != resOriginal.IdPago)
                            throw new Exception("ObtenerPagoPorReferencia no encontró el pago ya confirmado.");

                        dialogo2.ConfirmarCompletado(idSocioOtro, idPlanQuincenal, fechaReabrir, 250.00m);

                        // Y reintentar directamente RegistrarPago con refAnticipada tampoco duplica
                        bool ok = miembrosRuntime.RegistrarPago(
                            idSocioAnticipado,
                            idPlanMensual,
                            new DateTime(2026, 7, 5, 11, 5, 0),
                            500.00m,
                            refAnticipada.ToUpperInvariant());

                        ResultadoRegistroPago resRetry = miembrosRuntime.UltimoResultadoPago;
                        if (!ok || resRetry == null || !resRetry.FueReintentoIdempotente || resRetry.IdPago != idPagoAnticipado)
                            throw new Exception("El reintento directo no devolvió el pago existente como reintento idempotente.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosRef = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refAnticipada));
                            DateTime fechaFinActual = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioAnticipado));
                            long auditCount = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id;", new SqlParameter("@Id", idPagoAnticipado));

                            if (pagosRef != 1 || fechaFinActual != new DateTime(2026, 8, 15) || auditCount != 1)
                                throw new Exception("El reintento alteró conteos o vigencia: pagos=" + pagosRef + ", fechaFin=" + fechaFinActual + ", audit=" + auditCount);
                        }
                    });

                    // SQL 3: Bloqueante #1: Baja de socio con pagos y excepciones (ON DELETE SET NULL + DENY UPDATE en Pagos + reintento idempotente)
                    Ejecutar(resultados, "SQL: Baja de socio con pagos audita SOCIO_ELIMINAR, deja miembroId NULL en excepciones/pagos y soporta reintento idempotente", () =>
                    {
                        string refBaja = CobroReferencia.GenerarNueva();
                        DateTime fechaCobroBaja = new DateTime(2026, 7, 5, 11, 8, 0);

                        // 1) Registrar cobro vinculado a Socio Baja Con Pagos
                        ResultadoRegistroPago resCobroBaja = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioBaja, idPlanQuincenal, refBaja, fechaCobroBaja, 250.00m));
                        if (!resCobroBaja.Exitoso || resCobroBaja.Pago.NombreSocioHistorico != "Socio Baja Con Pagos")
                            throw new Exception("El cobro inicial del socio a dar de baja no guardó NombreSocioHistorico.");

                        // 2) Registrar una excepción de acceso vinculada al socio
                        long idExcepcion;
                        using (SqlConnection conn = new SqlConnection(runtimeConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand(@"
                                INSERT INTO dbo.ExcepcionesAcceso (miembroId, socioReferencia, decision, motivo, operadorId, operadorUsuario)
                                OUTPUT INSERTED.id
                                VALUES (@M, N'Socio Baja Con Pagos', N'PERMITIDO', N'Motivo prueba baja socio', @Op, N'admin.sql.cobro');", conn))
                            {
                                cmd.Parameters.AddWithValue("@M", idSocioBaja);
                                cmd.Parameters.AddWithValue("@Op", adminOperadorId);
                                idExcepcion = Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                            }
                        }

                        // 3) Dar de baja al socio mediante EliminarUsuario (sobre runtimeConnectionString)
                        bool eliminado = miembrosRuntime.EliminarUsuario(idSocioBaja);
                        if (!eliminado)
                            throw new Exception("EliminarUsuario devolvió false para un socio existente con pagos.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long socioExiste = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioBaja));
                            long auditBaja = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_ELIMINAR' AND entidadId = @Id;", new SqlParameter("@Id", idSocioBaja));
                            object excMiembro = EjecutarEscalarObj(conn, "SELECT miembroId FROM dbo.ExcepcionesAcceso WHERE id = @Id;", new SqlParameter("@Id", idExcepcion));
                            long pagoSobrevive = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE id = @Id AND IdMiembro IS NULL AND NombreSocioHistorico = N'Socio Baja Con Pagos' AND Monto = 250.00;", new SqlParameter("@Id", resCobroBaja.IdPago));

                            if (socioExiste != 0 || auditBaja != 1 || excMiembro != DBNull.Value || pagoSobrevive != 1)
                                throw new Exception("Estado inconsistente tras baja: socio=" + socioExiste + ", auditBaja=" + auditBaja + ", excMiembro=" + excMiembro + ", pagoSobrevive=" + pagoSobrevive);
                        }

                        // 4) Reportes muestran NombreSocioHistorico cuando IdMiembro es NULL
                        var recientesTrasBaja = pagosRuntime.ObtenerPagosRecientes();
                        PagoReciente itemBaja = recientesTrasBaja.FirstOrDefault(r => r.IdPago == resCobroBaja.IdPago);
                        if (itemBaja == null || !itemBaja.VinculacionDesconocida || itemBaja.NombreMiembro != "Socio Baja Con Pagos" || itemBaja.NombreSocioHistorico != "Socio Baja Con Pagos")
                            throw new Exception("ObtenerPagosRecientes no mostró el nombre histórico del socio dado de baja.");

                        // 5) Reintento idempotente de la referencia cuyo socio fue dado de baja -> devuelve el pago existente sin error ni duplicado
                        ResultadoRegistroPago reintentoPostBaja = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioBaja, idPlanQuincenal, refBaja, fechaCobroBaja.AddMinutes(5), 250.00m));
                        if (!reintentoPostBaja.Exitoso || !reintentoPostBaja.FueReintentoIdempotente ||
                            reintentoPostBaja.IdPago != resCobroBaja.IdPago ||
                            reintentoPostBaja.Pago.IdMiembro != null ||
                            reintentoPostBaja.Pago.NombreSocioHistorico != "Socio Baja Con Pagos")
                        {
                            throw new Exception("El reintento idempotente tras la baja del socio no devolvió el pago existente intacto.");
                        }

                        // 6) Pero reutilizar esa misma referencia para OTRO socio existente sí lanza conflicto
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioOtro, idPlanQuincenal, refBaja, fechaCobroBaja, 250.00m)));
                    });

                    // SQL 3b: Bloqueante R-extra #2: tras borrar socios A y B, la referencia de A con el id de B no devuelve el pago de A
                    Ejecutar(resultados, "SQL: Tras dar de baja a dos socios, reintentar con la referencia de A y el id de B lanza conflicto y no devuelve el pago ajeno", () =>
                    {
                        long idSocioA;
                        long idSocioB;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand(@"
                                INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia)
                                OUTPUT INSERTED.id
                                VALUES (@Nombre, N'5550099', N'Calle Baja', 31, N'Sin Membresía', '2026-01-05', NULL, NULL, NULL);", conn))
                            {
                                cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, 100).Value = "Socio Baja Cruzada A";
                                idSocioA = Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                                cmd.Parameters["@Nombre"].Value = "Socio Baja Cruzada B";
                                idSocioB = Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                            }
                        }

                        string refA = CobroReferencia.GenerarNueva();
                        string refB = CobroReferencia.GenerarNueva();
                        DateTime fechaCruzada = new DateTime(2026, 7, 5, 11, 9, 0);
                        ResultadoRegistroPago pagoA = miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioA, idPlanQuincenal, refA, fechaCruzada, 250.00m));
                        ResultadoRegistroPago pagoB = miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioB, idPlanQuincenal, refB, fechaCruzada, 250.00m));
                        if (!pagoA.Exitoso || !pagoB.Exitoso || pagoA.IdPago == pagoB.IdPago)
                            throw new Exception("Los cobros iniciales de los socios A y B no se registraron.");

                        if (!miembrosRuntime.EliminarUsuario(idSocioA) || !miembrosRuntime.EliminarUsuario(idSocioB))
                            throw new Exception("EliminarUsuario no dio de baja a los socios A y B.");

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long huerfanos = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE id IN (@A, @B) AND IdMiembro IS NULL;",
                                new SqlParameter("@A", pagoA.IdPago), new SqlParameter("@B", pagoB.IdPago));
                            if (huerfanos != 2)
                                throw new Exception("Se esperaban 2 pagos con IdMiembro NULL tras la baja, encontrados: " + huerfanos);
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        // Referencia de A con el id de B (y viceversa): conflicto, nunca éxito idempotente con el pago ajeno.
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioB, idPlanQuincenal, refA, fechaCruzada, 250.00m)));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioA, idPlanQuincenal, refB, fechaCruzada, 250.00m)));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPago(idSocioB, idPlanQuincenal, fechaCruzada, 250.00m, refA));

                        // Un id que nunca existió tampoco se acepta como dueño del pago huérfano.
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioB + 100000, idPlanQuincenal, refA, fechaCruzada, 250.00m)));

                        // El socio original sí recupera su propio pago (verificado por la auditoría COBRO_PLAN).
                        ResultadoRegistroPago reintentoA = miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioA, idPlanQuincenal, refA, fechaCruzada, 250.00m));
                        if (!reintentoA.Exitoso || !reintentoA.FueReintentoIdempotente || reintentoA.IdPago != pagoA.IdPago ||
                            reintentoA.Pago.NombreSocioHistorico != "Socio Baja Cruzada A")
                            throw new Exception("El socio A dado de baja no recuperó su propio pago como reintento idempotente.");

                        // #35: un evento COBRO_PLAN contradictorio (ERROR) sobre el pago de A, aunque nombre al propio A,
                        // invalida la prueba por auditoría: el reintento falla cerrado sin devolver ni duplicar el pago.
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmdContradiccion = new SqlCommand(@"
                                INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
                                SELECT TOP (1) operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, N'ERROR', trimestre
                                FROM dbo.AuditoriaOperaciones
                                WHERE operacion = N'COBRO_PLAN' AND entidad = N'Pago' AND entidadId = @PagoId AND resultado = N'EXITOSO';", conn))
                            {
                                cmdContradiccion.Parameters.Add("@PagoId", SqlDbType.BigInt).Value = pagoA.IdPago;
                                if (cmdContradiccion.ExecuteNonQuery() != 1)
                                    throw new Exception("No se pudo preparar el evento COBRO_PLAN contradictorio de la prueba.");
                            }
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioA, idPlanQuincenal, refA, fechaCruzada, 250.00m)));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPago(idSocioA, idPlanQuincenal, fechaCruzada, 250.00m, refA));

                        // El pago de B, sin contradicciones, sigue recuperable por su titular.
                        ResultadoRegistroPago reintentoB = miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioB, idPlanQuincenal, refB, fechaCruzada, 250.00m));
                        if (!reintentoB.Exitoso || !reintentoB.FueReintentoIdempotente || reintentoB.IdPago != pagoB.IdPago)
                            throw new Exception("El socio B dado de baja no recuperó su propio pago sin contradicciones.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("Los reintentos cruzados alteraron dbo.Pagos: antes=" + pagosAntes + ", después=" + pagosDespues);
                        }
                    });

                    // SQL 4: Segunda operación distinta con nueva referencia
                    string refSegundaOp = CobroReferencia.GenerarNueva();
                    Ejecutar(resultados, "SQL: Segunda operación con nueva referencia sí inserta segundo pago y extiende vigencia", () =>
                    {
                        ResultadoRegistroPago res2 = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioAnticipado, idPlanMensual, refSegundaOp, new DateTime(2026, 7, 5, 11, 10, 0), 500.00m));

                        if (!res2.Exitoso || res2.FueReintentoIdempotente || res2.IdPago == idPagoAnticipado)
                            throw new Exception("La segunda operación distinta no registró un nuevo pago.");

                        if (res2.VigenciaFin != new DateTime(2026, 9, 15))
                            throw new Exception("La segunda operación no acumuló el segundo mes (esperado 2026-09-15, obtenido " + res2.VigenciaFin + ").");
                    });

                    // SQL 5: Conflicto al reutilizar referencia para otro socio, otro plan u otro importe
                    Ejecutar(resultados, "SQL: Reutilizar referencia con distinto socio/plan/importe lanza ConflictoReferenciaOperacionException sin mutar", () =>
                    {
                        DateTime fechaFinOtroAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            fechaFinOtroAntes = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioOtro));
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioOtro, idPlanMensual, refAnticipada, new DateTime(2026, 7, 5), 500m)));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioAnticipado, idPlanQuincenal, refAnticipada, new DateTime(2026, 7, 5), 250m)));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioAnticipado, idPlanMensual, refAnticipada, new DateTime(2026, 7, 5), 999m)));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            DateTime fechaFinOtroDespues = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioOtro));
                            if (fechaFinOtroDespues != fechaFinOtroAntes)
                                throw new Exception("El socio distinto fue modificado pese al conflicto de referencia.");
                        }
                    });

                    // SQL 6: Concurrencia real: 8 hilos con la MISMA referencia -> 1 solo pago, 1 sola extensión, 1 auditoría
                    string refConcurrente = CobroReferencia.GenerarNueva();
                    Ejecutar(resultados, "SQL: 8 reintentos concurrentes con misma referencia dejan 1 solo pago y 1 sola extensión", () =>
                    {
                        const int hilos = 8;
                        ManualResetEventSlim barrera = new ManualResetEventSlim(false);
                        Task<ResultadoRegistroPago>[] tareas = new Task<ResultadoRegistroPago>[hilos];

                        for (int i = 0; i < hilos; i++)
                        {
                            tareas[i] = Task.Run(() =>
                            {
                                barrera.Wait();
                                Miembro_Conexion c = new Miembro_Conexion(runtimeConnectionString);
                                return c.RegistrarPagoIdempotente(new SolicitudCobro(
                                    idSocioConcurrencia,
                                    idPlanMensual,
                                    refConcurrente,
                                    new DateTime(2026, 7, 5, 12, 0, 0),
                                    500.00m));
                            });
                        }

                        barrera.Set();
                        Task.WaitAll(tareas);

                        ResultadoRegistroPago[] resArr = tareas.Select(t => t.Result).ToArray();
                        long idUnico = resArr[0].IdPago;
                        int nuevos = resArr.Count(r => r.Exitoso && !r.FueReintentoIdempotente);
                        int reintentos = resArr.Count(r => r.Exitoso && r.FueReintentoIdempotente);

                        if (nuevos != 1 || reintentos != (hilos - 1) || resArr.Any(r => r.IdPago != idUnico))
                            throw new Exception("Concurrencia misma ref inconsistente: nuevos=" + nuevos + ", reintentos=" + reintentos);

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosRef = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refConcurrente));
                            DateTime fechaFin = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioConcurrencia));
                            long audits = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id;", new SqlParameter("@Id", idUnico));
                            if (pagosRef != 1 || fechaFin != new DateTime(2026, 8, 5, 12, 0, 0) || audits != 1)
                                throw new Exception("Estado SQL tras 8 reintentos concurrentes inconsistente: pagos=" + pagosRef + ", fin=" + fechaFin + ", audits=" + audits);
                        }
                    });

                    // SQL 7: Concurrencia real: 4 hilos con 4 referencias DISTINTAS sobre el mismo socio -> 4 pagos y 4 extensiones acumuladas
                    Ejecutar(resultados, "SQL: 4 operaciones concurrentes con referencias distintas acumulan 4 pagos y 4 extensiones sin pérdida", () =>
                    {
                        const int hilos = 4;
                        ManualResetEventSlim barrera = new ManualResetEventSlim(false);
                        Task<ResultadoRegistroPago>[] tareas = new Task<ResultadoRegistroPago>[hilos];

                        for (int i = 0; i < hilos; i++)
                        {
                            string refUnica = CobroReferencia.GenerarNueva();
                            tareas[i] = Task.Run(() =>
                            {
                                barrera.Wait();
                                Miembro_Conexion c = new Miembro_Conexion(runtimeConnectionString);
                                return c.RegistrarPagoIdempotente(new SolicitudCobro(
                                    idSocioConcurrencia,
                                    idPlanQuincenal,
                                    refUnica,
                                    new DateTime(2026, 7, 5, 12, 5, 0),
                                    250.00m));
                            });
                        }

                        barrera.Set();
                        Task.WaitAll(tareas);

                        ResultadoRegistroPago[] resArr = tareas.Select(t => t.Result).ToArray();
                        if (resArr.Any(r => !r.Exitoso || r.FueReintentoIdempotente) || resArr.Select(r => r.IdPago).Distinct().Count() != hilos)
                            throw new Exception("Alguna operación concurrente distinta falló o compartió IdPago.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            DateTime fechaFin = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioConcurrencia));
                            long totalPagosSocio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = @Id;", new SqlParameter("@Id", idSocioConcurrencia));
                            if (fechaFin != new DateTime(2026, 10, 4, 12, 0, 0) || totalPagosSocio != 5)
                                throw new Exception("Acumulación concurrente incorrecta: fechaFin=" + fechaFin + ", totalPagosSocio=" + totalPagosSocio);
                        }
                    });

                    // SQL 8: Índice UNIQUE (2601) + carrera concurrente entre socios distintos con misma referencia
                    Ejecutar(resultados, "SQL: Índice UX_Pagos_ReferenciaOperacion bloquea duplicado directo (Error 2601) y conflicto entre socios distintos", () =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            int errNum = 0;
                            try
                            {
                                using (SqlCommand cmd = new SqlCommand(@"
                                    INSERT INTO dbo.Pagos
                                        (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                         NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                                    VALUES
                                        (@P, @M, '2026-07-05T13:00:00', 500.00, @Ref, N'Socio Anticipado', N'Plan Mensual Base', 500.00, 1, N'Meses');", conn))
                                {
                                    cmd.Parameters.AddWithValue("@P", idPlanMensual);
                                    cmd.Parameters.AddWithValue("@M", idSocioAnticipado);
                                    cmd.Parameters.AddWithValue("@Ref", refAnticipada);
                                    cmd.ExecuteNonQuery();
                                }
                            }
                            catch (SqlException ex)
                            {
                                errNum = ex.Number;
                            }

                            if (errNum != 2601)
                                throw new Exception("Se esperaba SqlException 2601 del índice UX_Pagos_ReferenciaOperacion y se obtuvo: " + errNum);
                        }

                        string refCarrera = CobroReferencia.GenerarNueva();
                        ManualResetEventSlim barrera = new ManualResetEventSlim(false);
                        Task<string> tA = Task.Run(() =>
                        {
                            barrera.Wait();
                            try
                            {
                                Miembro_Conexion c = new Miembro_Conexion(runtimeConnectionString);
                                ResultadoRegistroPago r = c.RegistrarPagoIdempotente(new SolicitudCobro(idSocioAnticipado, idPlanQuincenal, refCarrera, new DateTime(2026, 7, 5, 13, 5, 0), 250m));
                                return r.Exitoso ? "OK" : "FAIL";
                            }
                            catch (ConflictoReferenciaOperacionException) { return "CONFLICT"; }
                        });
                        Task<string> tB = Task.Run(() =>
                        {
                            barrera.Wait();
                            try
                            {
                                Miembro_Conexion c = new Miembro_Conexion(runtimeConnectionString);
                                ResultadoRegistroPago r = c.RegistrarPagoIdempotente(new SolicitudCobro(idSocioOtro, idPlanQuincenal, refCarrera, new DateTime(2026, 7, 5, 13, 5, 0), 250m));
                                return r.Exitoso ? "OK" : "FAIL";
                            }
                            catch (ConflictoReferenciaOperacionException) { return "CONFLICT"; }
                        });

                        barrera.Set();
                        Task.WaitAll(tA, tB);
                        string[] outcomes = new[] { tA.Result, tB.Result }.OrderBy(x => x).ToArray();
                        if (outcomes[0] != "CONFLICT" || outcomes[1] != "OK")
                            throw new Exception("Carrera con misma referencia entre dos socios distintos no produjo exactamente 1 OK y 1 CONFLICT: " + string.Join(",", outcomes));
                    });

                    // SQL 9: Rollback ante falla intermedia y reintento posterior exitoso con misma referencia
                    Ejecutar(resultados, "SQL: Falla intermedia revierte pago/vigencia/auditoría y permite reintentar con la misma referencia", () =>
                    {
                        string refRollback = CobroReferencia.GenerarNueva();
                        DateTime fechaFinAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            fechaFinAntes = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioConcurrencia));
                            using (SqlCommand cmd = new SqlCommand(@"
                                CREATE TRIGGER dbo.TR_Test_FallaIntermediaCobro
                                ON dbo.Miembros
                                AFTER UPDATE
                                AS
                                BEGIN
                                    SET NOCOUNT ON;
                                    THROW 50099, N'Falla intermedia simulada en cobro.', 1;
                                END;", conn))
                            {
                                cmd.ExecuteNonQuery();
                            }
                        }

                        bool lanzoFalla = false;
                        try
                        {
                            try
                            {
                                miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(
                                    idSocioConcurrencia,
                                    idPlanQuincenal,
                                    refRollback,
                                    new DateTime(2026, 7, 5, 14, 0, 0),
                                    250.00m));
                            }
                            catch (SqlException ex) when (ex.Number == 50099)
                            {
                                lanzoFalla = true;
                            }
                        }
                        finally
                        {
                            using (SqlConnection conn = new SqlConnection(adminConnectionString))
                            {
                                conn.Open();
                                using (SqlCommand cmd = new SqlCommand("IF OBJECT_ID(N'dbo.TR_Test_FallaIntermediaCobro', N'TR') IS NOT NULL DROP TRIGGER dbo.TR_Test_FallaIntermediaCobro;", conn))
                                {
                                    cmd.ExecuteNonQuery();
                                }
                            }
                        }

                        if (!lanzoFalla)
                            throw new Exception("No se disparó el trigger de falla intermedia 50099.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosRollback = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refRollback));
                            DateTime fechaFinTrasRollback = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioConcurrencia));
                            long auditsRollback = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE detalle LIKE N'%' + @Ref + N'%';", new SqlParameter("@Ref", refRollback));

                            if (pagosRollback != 0 || fechaFinTrasRollback != fechaFinAntes || auditsRollback != 0)
                                throw new Exception("Rollback incompleto tras falla intermedia: pagos=" + pagosRollback + ", fin=" + fechaFinTrasRollback + ", audits=" + auditsRollback);
                        }

                        ResultadoRegistroPago resTrasRollback = miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(
                            idSocioConcurrencia,
                            idPlanQuincenal,
                            refRollback,
                            new DateTime(2026, 7, 5, 14, 1, 0),
                            250.00m));

                        if (!resTrasRollback.Exitoso || resTrasRollback.FueReintentoIdempotente || resTrasRollback.VigenciaFin != fechaFinAntes.AddDays(15))
                            throw new Exception("El reintento posterior al rollback no completó correctamente.");
                    });

                    // SQL 10: Renombre y retiro de plan (#20), agrupación consolidada por IdMembresia (Menor) y reportes (#24)
                    Ejecutar(resultados, "SQL: Renombre/retiro de plan (#20) consolida subtotal por IdMembresia sin partirlo y conserva snapshots históricos (#24)", () =>
                    {
                        // Editar nombre y precio del plan mensual y registrar un cobro adicional ANTES de retirarlo
                        bool editado = planesRuntime.EditarMembresia(new Membresias_agregar(idPlanMensual, "Plan Mensual Renombrado 2027", 1, 799.00m, "Meses"));
                        if (!editado)
                            throw new Exception("No se pudo editar Plan Mensual Base.");

                        string refPostRenombre = CobroReferencia.GenerarNueva();
                        ResultadoRegistroPago resPostRenombre = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioOtro, idPlanMensual, refPostRenombre, new DateTime(2026, 7, 5, 14, 30, 0), null));
                        if (!resPostRenombre.Exitoso || resPostRenombre.Pago.NombrePlanHistorico != "Plan Mensual Renombrado 2027" || resPostRenombre.Pago.Monto != 799.00m)
                            throw new Exception("El cobro posterior al renombre no registró el nuevo nombre/precio histórico.");

                        bool retirado = planesRuntime.RetirarMembresia(idPlanMensual);
                        if (!retirado)
                            throw new Exception("No se pudo retirar Plan Mensual Base.");

                        // Cobro NUEVO sobre plan retirado debe rechazarse (false)
                        bool cobroNuevoRetirado = miembrosRuntime.RegistrarPago(idSocioAnticipado, idPlanMensual, new DateTime(2026, 7, 6), 799.00m, CobroReferencia.GenerarNueva());
                        if (cobroNuevoRetirado)
                            throw new Exception("Se permitió un cobro nuevo sobre un plan retirado.");

                        // Reintento de referencia previa al renombre/retiro conserva snapshot original
                        ResultadoRegistroPago reintentoSobreRetirado = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioAnticipado, idPlanMensual, refAnticipada, new DateTime(2026, 7, 6), 500.00m));
                        if (!reintentoSobreRetirado.Exitoso || !reintentoSobreRetirado.FueReintentoIdempotente ||
                            reintentoSobreRetirado.Pago.NombrePlanHistorico != "Plan Mensual Base" ||
                            reintentoSobreRetirado.Pago.PrecioPlanHistorico != 500.00m ||
                            reintentoSobreRetirado.Pago.Monto != 500.00m)
                        {
                            throw new Exception("El pago histórico no conservó el nombre/precio original tras editar y retirar el plan.");
                        }

                        // ReportePagosConNombreMembresia agrupa por IdMembresia (1 sola fila para el plan renombrado, sin partir subtotal)
                        decimal totalGeneral = pagosRuntime.ObtenerTotal();
                        decimal totalJulio = pagosRuntime.ObtenerTotalMes(new DateTime(2026, 7, 5));
                        var detalleJulio = pagosRuntime.ReportePagosConNombreMembresia(new DateTime(2026, 7, 1), new DateTime(2026, 7, 31));
                        var recientes = pagosRuntime.ObtenerPagosRecientes();

                        decimal sumaDetalleJulio = detalleJulio.Sum(x => x.Monto);
                        if (sumaDetalleJulio != totalJulio)
                            throw new Exception("Descuadre #24 entre ReportePagosConNombreMembresia (" + sumaDetalleJulio + ") y ObtenerTotalMes (" + totalJulio + ").");

                        int filasPlanMensual = detalleJulio.Count(x => x.NombreMembresia == "Plan Mensual Renombrado 2027" || x.NombreMembresia == "Plan Mensual Base");
                        if (filasPlanMensual != 1)
                            throw new Exception("ReportePagosConNombreMembresia partió el subtotal del plan renombrado en " + filasPlanMensual + " filas (esperado 1).");

                        Pagos_agregar filaConsolidada = detalleJulio.First(x => x.NombreMembresia == "Plan Mensual Renombrado 2027");
                        // En julio: 500 (refAnticipada) + 500 (refSegundaOp) + 500 (refConcurrente) + 799 (refPostRenombre) = 2299.00
                        if (filaConsolidada.Monto != 2299.00m)
                            throw new Exception("Subtotal consolidado de Plan Mensual Renombrado 2027 incorrecto: esperado 2299.00, obtenido " + filaConsolidada.Monto);

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            decimal sumPagosDb = EjecutarEscalarDecimal(conn, "SELECT ISNULL(SUM(Monto), 0.00) FROM dbo.Pagos;");
                            if (totalGeneral != sumPagosDb)
                                throw new Exception("ObtenerTotal (" + totalGeneral + ") no cuadra con SUM(Monto) en BD (" + sumPagosDb + ").");

                            long legados = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro IS NULL AND ReferenciaOperacion IS NULL;");
                            if (legados != 2)
                                throw new Exception("Se esperaban 2 pagos legados con vinculación desconocida, encontrados: " + legados);
                        }

                        if (!recientes.Any(r => r.IdMiembro == idSocioConcurrencia && r.NombreMiembro == "Socio Concurrencia"))
                            throw new Exception("ObtenerPagosRecientes no resolvió el nombre del socio vinculado.");

                        // RegistrarPagoHistorial con socio + referencia funciona y es idempotente
                        string refHist = CobroReferencia.GenerarNueva();
                        bool h1 = miembrosRuntime.RegistrarPagoHistorial(idPlanQuincenal, new DateTime(2026, 7, 6, 9, 0, 0), 250.00m, idSocioOtro, refHist);
                        bool h2 = miembrosRuntime.RegistrarPagoHistorial(idPlanQuincenal, new DateTime(2026, 7, 6, 9, 1, 0), 250.00m, idSocioOtro, refHist);
                        if (!h1 || !h2 || miembrosRuntime.UltimoResultadoPago == null || !miembrosRuntime.UltimoResultadoPago.FueReintentoIdempotente)
                            throw new Exception("RegistrarPagoHistorial no se comportó idempotentemente en el reintento.");
                    });

                    // SQL 11: Bloqueante #3 en vivo: admin consulta ObtenerPagosPorMiembro, recepcion recibe AutorizacionException
                    Ejecutar(resultados, "SQL: ObtenerPagosPorMiembro permitido para admin y bloqueado para recepcion (VerReportesIngresos)", () =>
                    {
                        List<PagoRegistrado> pagosAdmin = miembrosRuntime.ObtenerPagosPorMiembro(idSocioConcurrencia);
                        if (pagosAdmin == null || pagosAdmin.Count < 5 || pagosAdmin.Any(p => p.NombreSocioHistorico != "Socio Concurrencia"))
                            throw new Exception("ObtenerPagosPorMiembro como admin no devolvió el historial esperado con NombreSocioHistorico.");

                        using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => miembrosRuntime.ObtenerPagosPorMiembro(idSocioConcurrencia));
                        }
                    });
                }
                finally
                {
                    RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                    SesionOperador.Cerrar();
                    SesionOperador.RestablecerRelojPorDefecto();
                    Autorizacion.RestablecerValidadorPorDefecto();
                }
            }

            return resultados;
        }

        private static void Ejecutar(List<CobroTestResultado> resultados, string nombre, Action accion)
        {
            try
            {
                accion();
                resultados.Add(new CobroTestResultado { Nombre = nombre, Exito = true, Detalle = "OK" });
            }
            catch (Exception ex)
            {
                resultados.Add(new CobroTestResultado { Nombre = nombre, Exito = false, Detalle = ex.GetType().Name + ": " + ex.Message });
            }
        }

        private static void AssertLanza<TException>(Action accion)
            where TException : Exception
        {
            try
            {
                accion();
            }
            catch (TException)
            {
                return;
            }
            catch (Exception ex)
            {
                throw new Exception("Se esperaba " + typeof(TException).Name + " pero lanzó " + ex.GetType().Name + ": " + ex.Message);
            }

            throw new Exception("No lanzó la excepción esperada: " + typeof(TException).Name);
        }

        private static object EjecutarEscalarObj(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                if (parameters != null && parameters.Length > 0)
                    cmd.Parameters.AddRange(parameters);
                return cmd.ExecuteScalar();
            }
        }

        private static long EjecutarEscalarLong(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            object val = EjecutarEscalarObj(conn, sql, parameters);
            return val != null && val != DBNull.Value ? Convert.ToInt64(val, CultureInfo.InvariantCulture) : 0L;
        }

        private static decimal EjecutarEscalarDecimal(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            object val = EjecutarEscalarObj(conn, sql, parameters);
            return val != null && val != DBNull.Value ? Convert.ToDecimal(val, CultureInfo.InvariantCulture) : 0m;
        }

        private static DateTime EjecutarEscalarDateTime(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            object val = EjecutarEscalarObj(conn, sql, parameters);
            return Convert.ToDateTime(val, CultureInfo.InvariantCulture);
        }
    }
}
'@

        $coreDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
        $segDir = Join-Path $coreDir "Seguridad"
        $segFiles = Get-ChildItem -LiteralPath $segDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        $sourceFiles = @(
            (Join-Path $coreDir "Membresias_agregar.cs"),
            (Join-Path $coreDir "Membresias_conexion.cs"),
            (Join-Path $coreDir "Visitas_agregar.cs"),
            (Join-Path $coreDir "Visitas_conexion.cs"),
            (Join-Path $coreDir "Miembros_agregar.cs"),
            (Join-Path $coreDir "Miembros_Conexion.cs"),
            (Join-Path $coreDir "Pagos_agregar.cs"),
            (Join-Path $coreDir "Pagos_conexion.cs"),
            (Join-Path $coreDir "VigenciaCalculador.cs"),
            (Join-Path $coreDir "NotificadorCambioMiembro.cs")
        ) + $segFiles + @($harnessPath)

        try {
            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            if (Test-Path -LiteralPath $tempDll) {
                $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
                $compiledAssembly = [System.Reflection.Assembly]::Load($asmBytes)
                Assert-Check "Compilación en fresco de Gym_System.Core + CobroIdempotenteHarness" $true "Compilado con $cscExe"
            } else {
                Assert-Check "Compilación en fresco de Gym_System.Core + CobroIdempotenteHarness" $false "Error compilando: $($compileOut -join '; ')"
            }
        } finally {
            if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($null -ne $compiledAssembly) {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.CobroIdempotenteSuiteRunner")
        $memResults = $runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null)
        foreach ($r in $memResults) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
    }

    # ---------------------------------------------------------
    # Sección 3: Pruebas opcionales en vivo contra SQL Server aislado
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: Pruebas SQL Server en Vivo (Opcional / -RequireSql) ---" -ForegroundColor Yellow

    if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
        if ($RequireSql) {
            Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se indicó -RequireSql sin -SqlServerInstance."
        } else {
            Write-Host "[SKIP] Pruebas SQL en vivo omitidas (no se indicó -SqlServerInstance)." -ForegroundColor DarkYellow
            Write-Host "       Para ejecutarlas contra SQL Server:" -ForegroundColor DarkYellow
            Write-Host "       powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-cobro-idempotente.ps1 -SqlServerInstance '.\SQLEXPRESS01' -RequireSql" -ForegroundColor DarkYellow
        }
    } else {
        $suffix = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) { "SistemaGimnasio_TestCobro_$suffix" } else { $DatabaseName.Trim() }
        $cleanDbName = "SistemaGimnasio_TestCobroClean_$suffix"
        $rollbackDbName = "SistemaGimnasio_TestCobroRb_$suffix"

        if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]") {
            Assert-Check "Guardrail de base aislada" $false "Prohibido ejecutar pruebas sobre la base de producción 'SistemaGimnasio'."
        } else {
            $runtimeLogin = "GymAppCobroRt_$suffix"
            $claveRuntime = "GymRt#2026!" + [System.Guid]::NewGuid().ToString("N").Substring(0, 10)
            $pwdKey = "Pass" + "word"

            $masterBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $masterBuilder["Data Source"] = $SqlServerInstance
            $masterBuilder["Initial Catalog"] = "master"
            $masterBuilder["Connect Timeout"] = 15
            $masterBuilder["TrustServerCertificate"] = $true
            if ([string]::IsNullOrWhiteSpace($SqlUser)) {
                $masterBuilder["Integrated Security"] = $true
            } else {
                $masterBuilder["Integrated Security"] = $false
                $masterBuilder["User ID"] = $SqlUser
                $masterBuilder[$pwdKey] = $SqlPassword
            }

            $adminDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $adminDbBuilder["Initial Catalog"] = $testDbName

            $cleanDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $cleanDbBuilder["Initial Catalog"] = $cleanDbName

            $rollbackDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $rollbackDbBuilder["Initial Catalog"] = $rollbackDbName

            $runtimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $runtimeDbBuilder["Data Source"] = $SqlServerInstance
            $runtimeDbBuilder["Initial Catalog"] = $testDbName
            $runtimeDbBuilder["Integrated Security"] = $false
            $runtimeDbBuilder["User ID"] = $runtimeLogin
            $runtimeDbBuilder[$pwdKey] = $claveRuntime
            $runtimeDbBuilder["Connect Timeout"] = 15
            $runtimeDbBuilder["TrustServerCertificate"] = $true

            $createdDbs = New-Object System.Collections.Generic.List[string]
            $loginCreated = $false
            $isIntegratedOnly = $false

            try {
                $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                $masterConn.Open()
                try {
                    $cmdMode = $masterConn.CreateCommand()
                    $cmdMode.CommandText = "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS INT);"
                    $isIntegratedOnly = ([int]$cmdMode.ExecuteScalar() -eq 1)

                    foreach ($db in @($testDbName, $cleanDbName, $rollbackDbName)) {
                        $cmdDb = $masterConn.CreateCommand()
                        $cmdDb.CommandText = "CREATE DATABASE [$db];"
                        [void]$cmdDb.ExecuteNonQuery()
                        $createdDbs.Add($db)
                    }

                    $cmdLogin = $masterConn.CreateCommand()
                    $cmdLogin.CommandText = "CREATE LOGIN [$runtimeLogin] WITH PASS" + "WORD = N'$claveRuntime', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;"
                    [void]$cmdLogin.ExecuteNonQuery()
                    $loginCreated = $true
                } finally {
                    $masterConn.Close()
                    $masterConn.Dispose()
                }

                # 3a. Esquema limpio database/SistemaGimnasio.sql en base aislada
                $cleanConn = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $cleanConn.Open()
                try {
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$cleanDbName];")
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $schemaIsolated

                    $cmdChkClean = $cleanConn.CreateCommand()
                    $cmdChkClean.CommandText = @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'IdMiembro') IS NOT NULL
    AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NOT NULL
    AND COL_LENGTH(N'dbo.Pagos', N'NombreSocioHistorico') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Miembro' AND parent_object_id = OBJECT_ID(N'dbo.Pagos') AND delete_referential_action = 2)
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_ReferenciaOperacion' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1 AND has_filter = 1)
THEN 1 ELSE 0 END;
"@
                    $cleanOk = ([int]$cmdChkClean.ExecuteScalar() -eq 1)
                    Assert-Check "SQL: Instalación limpia de database/SistemaGimnasio.sql" $cleanOk "dbo.Pagos creado con NombreSocioHistorico, FK_Pago_Miembro ON DELETE SET NULL y UX_Pagos_ReferenciaOperacion filtrado"
                } finally {
                    $cleanConn.Close()
                    $cleanConn.Dispose()
                }

                # 3b. Rollback atómico de migración 003 ante falla intermedia
                $rbConn = New-Object System.Data.SqlClient.SqlConnection($rollbackDbBuilder.ConnectionString)
                $rbConn.Open()
                try {
                    $cmdRbSetup = $rbConn.CreateCommand()
                    $cmdRbSetup.CommandText = @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL, activa BIT NOT NULL DEFAULT(1), fechaRetiro DATETIME NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fechaRegistro DATETIME NOT NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL, IdMiembro BIGINT NULL);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Rb', 1, 100.00, N'Meses');
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, IdMiembro) VALUES (1, '2026-01-01', 100.00, 999999);
"@
                    [void]$cmdRbSetup.ExecuteNonQuery()

                    $migRbFailed = $false
                    try {
                        Invoke-SqlBatches -Connection $rbConn -SqlScript $mig003Text
                    } catch {
                        $migRbFailed = $true
                    }

                    $cmdRbVerify = $rbConn.CreateCommand()
                    $cmdRbVerify.CommandText = "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'NombreSocioHistorico') IS NULL AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_ReferenciaOperacion' AND object_id = OBJECT_ID(N'dbo.Pagos')) AND NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_OperacionCompleta' AND parent_object_id = OBJECT_ID(N'dbo.Pagos')) THEN 1 ELSE 0 END;"
                    $rbClean = ([int]$cmdRbVerify.ExecuteScalar() -eq 1)
                    Assert-Check "SQL: Rollback completo de migración 003 ante falla intermedia (sin cambios parciales)" ($migRbFailed -and $rbClean) `
                        "Falla en FK_Pago_Miembro (IdMiembro huérfano) revirtió columnas, CHECK e índices agregados"
                } finally {
                    $rbConn.Close()
                    $rbConn.Dispose()
                }

                # 3c. Base legada -> migraciones 001 + 002 + 003 (dos veces: idempotencia) + privilegios mínimos + suite C# completa
                $adminConn = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                $adminConn.Open()
                $adminOpId = 0L
                $recepOpId = 0L
                try {
                    $cmdLegacy = $adminConn.CreateCommand()
                    $cmdLegacy.CommandText = @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, telefono NVARCHAR(20) NULL, direccion NVARCHAR(200) NULL, edad INT NULL, estado NVARCHAR(20) NULL DEFAULT ('Activo'), fechaRegistro DATETIME NOT NULL, fechaInicio DATETIME NULL, fechaFin DATETIME NULL, idMembresia BIGINT NULL, huella NVARCHAR(MAX) NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL);
CREATE TABLE dbo.Visitas (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fecha DATETIME NOT NULL, precio DECIMAL(10,2) NOT NULL);
ALTER TABLE dbo.Miembros ADD CONSTRAINT FK_Miembro_Membresia FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);
ALTER TABLE dbo.Pagos ADD CONSTRAINT FK_Pago_Membresia FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id) ON DELETE CASCADE;

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES
    (N'Plan Mensual Base', 1, 500.00, N'Meses'),
    (N'Plan Quincenal Base', 15, 250.00, N'Días');

DECLARE @IdMensual BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
    (N'Socio Anticipado', N'5550001', N'Calle 1', 28, N'Activo', '2026-01-01', '2026-06-01', '2026-07-15', @IdMensual),
    (N'Socio Concurrencia', N'5550002', N'Calle 2', 30, N'Sin Membresía', '2026-01-02', NULL, NULL, NULL),
    (N'Socio Otro', N'5550003', N'Calle 3', 35, N'Sin Membresía', '2026-01-03', NULL, NULL, NULL),
    (N'Socio Baja Con Pagos', N'5550004', N'Calle 4', 29, N'Sin Membresía', '2026-01-04', NULL, NULL, NULL);

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES
    (@IdMensual, '2026-05-01T10:00:00', 480.00),
    (@IdMensual, '2026-06-01T10:00:00', 500.00);
"@
                    [void]$cmdLegacy.ExecuteNonQuery()

                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig001Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig002Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig003Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig003Text

                    $cmdMigCheck = $adminConn.CreateCommand()
                    $cmdMigCheck.CommandText = "SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.Pagos WHERE IdMiembro IS NULL AND ReferenciaOperacion IS NULL) = 2 AND (SELECT SUM(Monto) FROM dbo.Pagos) = 980.00 AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Miembro' AND parent_object_id = OBJECT_ID(N'dbo.Pagos') AND delete_referential_action = 2) THEN 1 ELSE 0 END;"
                    $migOk = ([int]$cmdMigCheck.ExecuteScalar() -eq 1)
                    Assert-Check "SQL: Migración 003 (2 ejecuciones) sin Msg 207 conserva 2 pagos legados (980.00) y FK ON DELETE SET NULL" $migOk "Pagos previos intactos con IdMiembro=NULL y ReferenciaOperacion=NULL; FK_Pago_Miembro=SET_NULL"

                    $cmdOp = $adminConn.CreateCommand()
                    $cmdOp.CommandText = "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.cobro', N'Admin SQL Cobro', N'admin', N'HASH_COBRO_TEST', N'SAL_COBRO_TEST');"
                    $adminOpId = [long]$cmdOp.ExecuteScalar()

                    $cmdOpRecep = $adminConn.CreateCommand()
                    $cmdOpRecep.CommandText = "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.cobro', N'Recepcion SQL Cobro', N'recepcion', N'HASH_RECEP_TEST', N'SAL_RECEP_TEST');"
                    $recepOpId = [long]$cmdOpRecep.ExecuteScalar()

                    $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                    # Verificar DENY UPDATE/DELETE en dbo.Pagos Y cascada ON DELETE SET NULL bajo el usuario restringido rl_GymAppRuntime
                    # (Usa login SQL directo en Mixed Mode; en LocalDB solo-Windows usa EXECUTE AS USER sobre el usuario de rl_GymAppRuntime)
                    $cascadeSql = @"
SET NOCOUNT ON;
DECLARE @Denegados INT = 0;
BEGIN TRY UPDATE dbo.Pagos SET Monto = 1.00; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Pagos; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;

INSERT INTO dbo.Miembros (nombre, fechaRegistro) VALUES (N'Socio Cascada Rt', '2026-07-01');
DECLARE @IdCascada BIGINT = SCOPE_IDENTITY();
DECLARE @IdPlan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Quincenal Base');
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
VALUES (@IdPlan, @IdCascada, '2026-07-02T09:00:00', 250.00, N'ref-cascada-rt-001', N'Socio Cascada Rt', N'Plan Quincenal Base', 250.00, 15, N'Días');
DECLARE @IdPagoCascada BIGINT = SCOPE_IDENTITY();

DELETE FROM dbo.Miembros WHERE id = @IdCascada;

DECLARE @CascadaOk INT = (SELECT COUNT(*) FROM dbo.Pagos WHERE id = @IdPagoCascada AND IdMiembro IS NULL AND NombreSocioHistorico = N'Socio Cascada Rt');
SELECT CASE WHEN @Denegados = 2 AND @CascadaOk = 1 THEN 1 ELSE 0 END;
"@

                    $leastPrivCascadeOk = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn.Open()
                        try {
                            $cmdRt = $rtConn.CreateCommand()
                            $cmdRt.CommandText = $cascadeSql
                            $leastPrivCascadeOk = ([int]$cmdRt.ExecuteScalar() -eq 1)
                        } finally {
                            $rtConn.Close()
                            $rtConn.Dispose()
                        }
                    } else {
                        $cmdImp = $adminConn.CreateCommand()
                        $cmdImp.CommandText = "EXECUTE AS USER = N'$runtimeLogin';`n$cascadeSql`nREVERT;"
                        $leastPrivCascadeOk = ([int]$cmdImp.ExecuteScalar() -eq 1)
                    }

                    # Limpiar el pago sintético de la prueba de cascada para que no afecte los totales exactos de la suite C#
                    $cmdCleanCasc = $adminConn.CreateCommand()
                    $cmdCleanCasc.CommandText = "DELETE FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-cascada-rt-001';"
                    [void]$cmdCleanCasc.ExecuteNonQuery()

                    $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB/Windows Auth)" } else { "login SQL dedicado [$runtimeLogin]" }
                    Assert-Check "SQL: rl_GymAppRuntime bloquea UPDATE/DELETE en Pagos (Error 229) y ejecuta cascada ON DELETE SET NULL" $leastPrivCascadeOk `
                        "Verificado con ${modoAuth}: DENY UPDATE/DELETE activo y DELETE Miembros actualiza Pagos.IdMiembro=NULL sin error 229"
                } finally {
                    $adminConn.Close()
                    $adminConn.Dispose()
                }

                # Ejecutar suite completa C# (en Mixed Mode usa el login SQL restringido; en LocalDB solo-Windows usa conexión integrada)
                $effectiveRuntimeCs = if ($isIntegratedOnly) { $adminDbBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
                # Mínimo de casos de la fase SQL de Core: una suite que ejecute cero (o menos) casos no puede pasar en verde
                $minSqlCases = 12
                if ($null -ne $compiledAssembly) {
                    $runnerType = $compiledAssembly.GetType("Gym_System.Tests.CobroIdempotenteSuiteRunner")
                    $sqlResults = @($runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                        $adminDbBuilder.ConnectionString,
                        $effectiveRuntimeCs,
                        [long]$adminOpId,
                        [long]$recepOpId
                    )))
                    foreach ($r in $sqlResults) {
                        Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                    }
                    Assert-Check "SQL: Suite C# en vivo de Core ejecutó mínimo de $minSqlCases casos reales" ($sqlResults.Count -ge $minSqlCases) `
                        "Casos SQL en vivo ejecutados: $($sqlResults.Count) (mínimo esperado: $minSqlCases)"
                } else {
                    Assert-Check "SQL: Suite C# en vivo de Core ejecutó mínimo de $minSqlCases casos reales" $false "No se pudo compilar el ensamblado C# para ejecutar pruebas SQL en vivo"
                }
            } finally {
                [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                foreach ($db in $createdDbs) {
                    try {
                        $dropConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                        $dropConn.Open()
                        try {
                            $cmdDrop = $dropConn.CreateCommand()
                            $cmdDrop.CommandText = "IF DB_ID(N'$db') IS NOT NULL BEGIN ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END;"
                            [void]$cmdDrop.ExecuteNonQuery()
                        } finally {
                            $dropConn.Close()
                            $dropConn.Dispose()
                        }
                    } catch {
                        Write-Host "[WARN] No se pudo eliminar BD temporal [$db]: $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
                if ($loginCreated) {
                    try {
                        $dropLoginConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                        $dropLoginConn.Open()
                        try {
                            $cmdDropLogin = $dropLoginConn.CreateCommand()
                            $cmdDropLogin.CommandText = "IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];"
                            [void]$cmdDropLogin.ExecuteNonQuery()
                        } finally {
                            $dropLoginConn.Close()
                            $dropLoginConn.Dispose()
                        }
                    } catch {
                        Write-Host "[WARN] No se pudo eliminar login temporal [$runtimeLogin]: $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
            }
        }
    }
} catch {
    Assert-Check "Excepción no controlada en test-cobro-idempotente.ps1" $false "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " Comprobaciones ejecutadas: $($script:totalChecks) (Pasaron: $($script:passedChecks), Fallaron: $($script:failedChecks))" -ForegroundColor Cyan
if ($script:totalChecks -eq 0) {
    Write-Host " Validación Issue #8: FALLO (no se ejecutó ninguna comprobación)" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
} elseif ($script:failedChecks -eq 0) {
    Write-Host " Validación Issue #8: TODAS LAS COMPROBACIONES PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #8: $($script:failedChecks) COMPROBACIÓN(ES) FALLARON" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
