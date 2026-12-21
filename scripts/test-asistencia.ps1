[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$SqlUser = "",
    [string]$SqlPassword = "",
    [switch]$RequireSql
)

# Pruebas de la issue #9: identificación, decisión de acceso y registro de asistencia.
# Sección 1: estáticas. Sección 2: en memoria (Roslyn). Sección 3: SQL Server en vivo (-SqlServerInstance / -RequireSql).
# Cualquier excepción no controlada cuenta como fallo (try/catch global) y el script termina con exit 1.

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
            $cmd.CommandTimeout = 120
            $cmd.CommandText = $batch
            [void]$cmd.ExecuteNonQuery()
        }
    }
}

function Invoke-SqlScalar {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$Sql
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 120
    $cmd.CommandText = $Sql
    return $cmd.ExecuteScalar()
}

function Invoke-SqlNonQuery {
    param(
        [string]$ConnectionString,
        [string]$Sql
    )
    $c = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
    $c.Open()
    try {
        $cmd = $c.CreateCommand()
        $cmd.CommandTimeout = 120
        $cmd.CommandText = $Sql
        [void]$cmd.ExecuteNonQuery()
    } finally {
        $c.Close()
        $c.Dispose()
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
    Write-Host " Pruebas Automatizadas: Decisión de acceso y asistencia (Issue #9)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    # ---------------------------------------------------------
    # Sección 1: Validación estática
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 1: Migración 004, esquema, privilegios, Core, UI, Docs y CI ---" -ForegroundColor Yellow

    $schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
    $mig001Path = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"
    $mig002Path = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
    $mig003Path = Join-Path $RepoRoot "database\migrations\003_cobro_idempotente.sql"
    $mig004Path = Join-Path $RepoRoot "database\migrations\004_asistencia.sql"
    $mig005Path = Join-Path $RepoRoot "database\migrations\005_comprobantes.sql"
    $mig006Path = Join-Path $RepoRoot "database\migrations\006_asistencia_endurecida.sql"
    $mig008Path = Join-Path $RepoRoot "database\migrations\008_sesiones_autorizacion_transaccional.sql"
    $mig009Path = Join-Path $RepoRoot "database\migrations\009_auditoria_rechazo_huella.sql"
    $fingerprintMgrPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\FingerprintManager.cs"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $asistenciaPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Asistencia.cs"
    $coreCsprojPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Gym_System.Core.csproj"
    $permisoPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\PermisoOperacion.cs"
    $autorizacionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Autorizacion.cs"
    $accesoXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml"
    $accesoCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml.cs"
    $appCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml.cs"
    $operationsPath = Join-Path $RepoRoot "Docs\OPERATIONS.md"
    $asistenciaDocPath = Join-Path $RepoRoot "Docs\ASISTENCIA.md"
    $deployDocPath = Join-Path $RepoRoot "Docs\DEPLOYMENT.md"
    $ciPath = Join-Path $RepoRoot ".github\workflows\ci.yml"
    $ciDocPath = Join-Path $RepoRoot "Docs\CI.md"
    $mainWindowPath = Join-Path $RepoRoot "Sistema_Gimnasio\MainWindow.xaml.cs"
    $ucVerifyPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\UCVerifyFingerprint.cs"
    $bioCachePath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\BiometricCache.cs"
    $dpurunetDllPath = Join-Path $RepoRoot "libs\DPUruNet.dll"

    foreach ($fileInfo in @(
        @{ Label = "database/migrations/004_asistencia.sql"; Path = $mig004Path },
        @{ Label = "database/migrations/006_asistencia_endurecida.sql"; Path = $mig006Path },
        @{ Label = "database/migrations/008_sesiones_autorizacion_transaccional.sql"; Path = $mig008Path },
        @{ Label = "database/migrations/009_auditoria_rechazo_huella.sql"; Path = $mig009Path },
        @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
        @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
        @{ Label = "Gym_System.Core/Asistencia.cs"; Path = $asistenciaPath },
        @{ Label = "Sistema_Gimnasio/SistemaAcceso.xaml"; Path = $accesoXamlPath },
        @{ Label = "Sistema_Gimnasio/SistemaAcceso.xaml.cs"; Path = $accesoCsPath },
        @{ Label = "Docs/OPERATIONS.md"; Path = $operationsPath },
        @{ Label = "Docs/ASISTENCIA.md"; Path = $asistenciaDocPath }
    )) {
        $exists = Test-Path -LiteralPath $fileInfo.Path
        Assert-Check "Existe $($fileInfo.Label)" $exists $(if ($exists) { "Archivo presente" } else { "Archivo faltante" })
        if ($exists) {
            $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
            $hasNul = $bytes -contains 0
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $utf8Ok = $true
            try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
            Assert-Check "UTF-8 estricto sin NUL ($($fileInfo.Label))" ((-not $hasNul) -and $utf8Ok) $(if ((-not $hasNul) -and $utf8Ok) { "Codificación portable" } else { "Bytes NUL o UTF-8 inválido" })
        }
    }

    $schemaText = Get-Content -LiteralPath $schemaPath -Raw -Encoding UTF8
    $mig001Text = Get-Content -LiteralPath $mig001Path -Raw -Encoding UTF8
    $mig002Text = Get-Content -LiteralPath $mig002Path -Raw -Encoding UTF8
    $mig003Text = Get-Content -LiteralPath $mig003Path -Raw -Encoding UTF8
    $mig004Text = Get-Content -LiteralPath $mig004Path -Raw -Encoding UTF8
    $mig005Text = Get-Content -LiteralPath $mig005Path -Raw -Encoding UTF8
    $mig006Text = Get-Content -LiteralPath $mig006Path -Raw -Encoding UTF8
    $mig008Text = Get-Content -LiteralPath $mig008Path -Raw -Encoding UTF8
    $mig009Text = if (Test-Path -LiteralPath $mig009Path) { Get-Content -LiteralPath $mig009Path -Raw -Encoding UTF8 } else { "" }
    $fingerprintMgrText = Get-Content -LiteralPath $fingerprintMgrPath -Raw -Encoding UTF8
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8
    $asistenciaText = Get-Content -LiteralPath $asistenciaPath -Raw -Encoding UTF8
    $coreCsprojText = Get-Content -LiteralPath $coreCsprojPath -Raw -Encoding UTF8
    $permisoText = Get-Content -LiteralPath $permisoPath -Raw -Encoding UTF8
    $autorizacionText = Get-Content -LiteralPath $autorizacionPath -Raw -Encoding UTF8
    $auditoriaText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Auditoria.cs") -Raw -Encoding UTF8
    $auditoriaConexionText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Auditoria_conexion.cs") -Raw -Encoding UTF8
    $accesoXamlText = Get-Content -LiteralPath $accesoXamlPath -Raw -Encoding UTF8
    $accesoCsText = Get-Content -LiteralPath $accesoCsPath -Raw -Encoding UTF8
    $appCsText = Get-Content -LiteralPath $appCsPath -Raw -Encoding UTF8
    $operationsText = Get-Content -LiteralPath $operationsPath -Raw -Encoding UTF8
    $asistenciaDocText = if (Test-Path -LiteralPath $asistenciaDocPath) { Get-Content -LiteralPath $asistenciaDocPath -Raw -Encoding UTF8 } else { "" }
    $deployDocText = Get-Content -LiteralPath $deployDocPath -Raw -Encoding UTF8
    $ciText = Get-Content -LiteralPath $ciPath -Raw -Encoding UTF8
    $ciDocText = Get-Content -LiteralPath $ciDocPath -Raw -Encoding UTF8
    $mainWindowText = Get-Content -LiteralPath $mainWindowPath -Raw -Encoding UTF8
    $ucVerifyText = Get-Content -LiteralPath $ucVerifyPath -Raw -Encoding UTF8
    $bioCacheText = Get-Content -LiteralPath $bioCachePath -Raw -Encoding UTF8

    Assert-Check "Migración 004 idempotente, atómica y con lotes separados" (
        ($mig004Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig004Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig004Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig004Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.Asistencias'\s*,\s*N'U'\s*\)\s+IS\s+NULL") -and
        ($mig004Text -match 'EXEC\s+sp_executesql\s+N''\s*CREATE\s+TABLE\s+dbo\.Asistencias') -and
        ($mig004Text -match 'FK_Asistencias_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
        ($mig004Text -match 'CK_Asistencias_Origen') -and
        ($mig004Text -match 'CK_Asistencias_ManualConOperador') -and
        ($mig004Text -match "IF\s+NOT\s+EXISTS[\s\S]*?IX_Asistencias_IdMiembro_FechaUtc") -and
        ($mig004Text -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($mig004Text -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]')
    ) "004_asistencia.sql crea dbo.Asistencias con FK SET NULL, CHECKs, índice de ventana y permisos append-only"

    Assert-Check "Asistencias separada de Visitas (004 no altera dbo.Visitas)" (
        -not ($mig004Text -match 'ALTER\s+TABLE\s+dbo\.Visitas') -and
        -not ($mig004Text -match 'INSERT\s+INTO\s+dbo\.Visitas')
    ) "La migración no reutiliza ni modifica la tabla de pases de día"

    Assert-Check "SistemaGimnasio.sql sincronizado con dbo.Asistencias" (
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.Asistencias') -and
        ($schemaText -match 'FechaHora\s+DATETIME2\s*\(\s*3\s*\)\s+NOT\s+NULL[\s\S]*?DEFAULT\s*\(\s*SYSDATETIME\s*\(\s*\)\s*\)') -and
        ($schemaText -match 'FechaUtc\s+DATETIME2\s*\(\s*3\s*\)\s+NOT\s+NULL[\s\S]*?DEFAULT\s*\(\s*SYSUTCDATETIME\s*\(\s*\)\s*\)') -and
        ($schemaText -match "CK_Asistencias_Origen[\s\S]*?N'HUELLA',\s*N'MANUAL'") -and
        ($schemaText -match 'FK_Asistencias_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
        ($schemaText -match 'IX_Asistencias_IdMiembro_FechaUtc')
    ) "Instalación limpia y migración definen la misma tabla"

    Assert-Check "Configure-SqlLeastPrivilege.sql: SELECT/INSERT y DENY UPDATE/DELETE en dbo.Asistencias" (
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]') -and
        (-not ($leastPrivText -match 'GRANT\s+[^;]*UPDATE[^;]*ON\s+dbo\.Asistencias'))
    ) "rl_GymAppRuntime trata dbo.Asistencias como append-only"

    Assert-Check "Core: Asistencia.cs compilado en el csproj y permiso manual para recepción" (
        ($coreCsprojText -match '<Compile\s+Include="Asistencia\.cs"\s*/>') -and
        ($permisoText -match 'RegistrarAsistenciaManual\s*=\s*22') -and
        ($autorizacionText -match 'PermisosRecepcion[\s\S]*?PermisoOperacion\.RegistrarAsistenciaManual')
    ) "Gym_System.Core.csproj incluye Asistencia.cs; recepción y admin tienen RegistrarAsistenciaManual"

    Assert-Check "Core: decisión en transacción con bloqueo, hora del servidor y auditoría atómica" (
        ($asistenciaText -match 'dbo\.Miembros\s+AS\s+m\s+WITH\s*\(\s*UPDLOCK,\s*HOLDLOCK,\s*ROWLOCK\s*\)') -and
        ($asistenciaText -match 'dbo\.Asistencias\s+WITH\s*\(\s*UPDLOCK,\s*HOLDLOCK\s*\)') -and
        ($asistenciaText -match 'SYSDATETIME\(\)') -and
        ($asistenciaText -match 'SYSUTCDATETIME\(\)') -and
        ($asistenciaText -match 'DecisionAcceso\.Evaluar\s*\(\s*datos\s*,\s*ahoraGimnasio\s*\)') -and
        ($asistenciaText -match 'DecisionAcceso\.Evaluar\s*\(\s*datos\s*,\s*declarada\s*\)') -and
        ($asistenciaText -match 'Auditoria\.RegistrarEnTransaccion\s*\(\s*conn\s*,\s*tx\s*,\s*evento\s*\)') -and
        ($asistenciaText -match 'TryExigir\s*\(\s*PermisoOperacion\.RegistrarAsistenciaManual') -and
        ($asistenciaText -match 'TryExigir\s*\(\s*PermisoOperacion\.CargarAsistenciaContingencia') -and
        ($asistenciaText -match 'Autorizacion\.Exigir\s*\(\s*PermisoOperacion\.OperarAcceso') -and
        ($asistenciaText -match 'ResultadoAcceso\.NoDisponible')
    ) "Asistencia_conexion bloquea la fila del socio y la ventana, usa SYSDATETIME y audita el manual en la misma transacción"

    Assert-Check "Core: sin plan asignado nunca admite (idMembresia NULL -> SinPlan antes de mirar fechaFin)" (
        ($asistenciaText -match 'if\s*\(\s*!datos\.IdMembresia\.HasValue\s*\|\|\s*!datos\.FechaFin\.HasValue\s*\)')
    ) "DecisionAcceso.Evaluar trata idMembresia NULL como SinPlan aunque quede una fechaFin futura"

    Assert-Check "Core: contingencia por hora declarada, permiso solo admin y ventana centrada" (
        ($permisoText -match 'CargarAsistenciaContingencia\s*=\s*23') -and
        (-not ($autorizacionText -match 'PermisosRecepcion[^}]*CargarAsistenciaContingencia')) -and
        ($schemaText -match 'FechaUtc\s*<\s*DATEADD\(SECOND,\s*@VentanaSegundos,\s*@FechaUtc\)') -and
        ($asistenciaText -match 'ValidarContingenciaContraServidor') -and
        ($asistenciaText -match 'OperacionAuditoria\.AsistenciaContingencia') -and
        ($schemaText -match "N'HUELLA',\s*N'MANUAL',\s*N'CONTINGENCIA'") -and
        ($mig004Text -match "N''HUELLA'',\s*N''MANUAL'',\s*N''CONTINGENCIA''") -and
        ($schemaText -match 'FechaRegistroUtc\s+DATETIME2') -and
        ($schemaText -match 'Origen\s+NVARCHAR\s*\(\s*20\s*\)') -and
        ($asistenciaText -match '"@Origen",\s*SqlDbType\.NVarChar,\s*20') -and
        ($mig004Text -match "COL_LENGTH\s*\(\s*N'dbo\.Asistencias'\s*,\s*N'FechaRegistroUtc'\s*\)\s+IS\s+NULL")
    ) "RegistrarCargaContingencia: CONTINGENCIA en esquema y 004 (idempotente sobre tablas previas), FechaRegistroUtc y deduplicación alrededor de la hora declarada"

    Assert-Check "SQL: CONTINGENCIA solo por procedimiento validado (EXECUTE AS OWNER) y trigger contra INSERT directo" (
        ($schemaText -match 'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia[\s\S]*?WITH\s+EXECUTE\s+AS\s+OWNER[\s\S]*?INSERT\s+INTO\s+dbo\.AuditoriaOperaciones') -and
        ($schemaText -match "CREATE\s+OR\s+ALTER\s+TRIGGER\s+dbo\.TR_Asistencias_ContingenciaSoloPorProcedimiento[\s\S]*?AFTER\s+INSERT[\s\S]*?Origen\s*=\s*N'CONTINGENCIA'[\s\S]*?THROW\s+50099") -and
        ($mig004Text -match 'usp_Asistencia_RegistrarContingencia[\s\S]*?WITH\s+EXECUTE\s+AS\s+OWNER') -and
        ($mig004Text -match 'TR_Asistencias_ContingenciaSoloPorProcedimiento') -and
        ($mig004Text -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_Asistencia_RegistrarContingencia\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_Asistencia_RegistrarContingencia\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($asistenciaText -match '"dbo\.usp_Asistencia_RegistrarContingencia"') -and
        ($asistenciaText -match 'SELECT\s+CAST\(SCOPE_IDENTITY\(\)\s+AS\s+BIGINT\)') -and
        (-not ($asistenciaText -match 'OUTPUT\s+INSERTED'))
    ) "El rol de la app solo puede crear filas CONTINGENCIA mediante el procedimiento que valida y audita; sin OUTPUT (incompatible con triggers)"

    Assert-Check "Core: contingencia exige zona, regla de la zona en la fecha declarada, sin tolerancia de minuto e historial de pagos" (
        ($asistenciaText -match 'if\s*\(\s*_zonaHoraria\s*==\s*null\s*\)[\s\S]{0,200}throw\s+new\s+InvalidOperationException') -and
        ($asistenciaText -match 'zona\.IsAmbiguousTime\s*\(\s*local\s*\)') -and
        ($asistenciaText -match 'zona\.IsInvalidTime\s*\(\s*local\s*\)') -and
        ($asistenciaText -match 'FechaUtcDeclarada\.Value\s*>\s*ahoraUtc') -and
        (-not ($asistenciaText -match 'AddMinutes\(1\)')) -and
        (-not ($asistenciaText -match 'ahoraServidorLocal\s*-\s*ahoraUtc')) -and
        ($asistenciaText -match 'VigenciaHistorica\.Evaluar\s*\(\s*LeerHistorialPagos') -and
        ($asistenciaText -match 'requiereRevision\s*=\s*true') -and
        ($schemaText -match 'RequiereRevision\s+BIT\s+NOT\s+NULL') -and
        ($mig004Text -match "UPDATE\s+dbo\.Asistencias\s+SET\s+FechaRegistroUtc\s*=\s*FechaUtc")
    ) "Conversión por regla de zona (no desfase actual), horas ambiguas/inexistentes, comparación exacta, «a revisar» y FechaRegistroUtc derivada al migrar"

    Assert-Check "UI: toda lectura (sin coincidencia o error del lector) toma número y muestra «no identificado»" (
        ($ucVerifyText -match 'event\s+EventHandler<string>\s+LecturaNoIdentificada') -and
        ($ucVerifyText -match 'else\s*\{[\s\S]{0,600}NotificarLecturaNoIdentificada\s*\(\s*motivo\s*\)') -and
        ($ucVerifyText -match 'ErrorLector\s*\+=\s*OnErrorLectorDispositivo') -and
        ($ucVerifyText -match 'OnErrorLectorDispositivo[\s\S]{0,400}NotificarLecturaNoIdentificada') -and
        ($accesoCsText -match 'verificador\.LecturaNoIdentificada\s*\+=\s*Verificador_LecturaNoIdentificada') -and
        ($accesoCsText -match 'verificador\.LecturaNoIdentificada\s*-=\s*Verificador_LecturaNoIdentificada') -and
        ($accesoCsText -match 'Verificador_LecturaNoIdentificada[\s\S]{0,700}_coordinadorSolicitudes\.Iniciar\(\)[\s\S]{0,500}DecisionAcceso\.CrearNoIdentificado')
    ) "UCVerifyFingerprint avisa siempre; SistemaAcceso invalida resultados pendientes"

    Assert-Check "UI: la carga histórica se presenta aparte y en neutro (nunca ADMITIR / Permitir el paso)" (
        ($accesoCsText -match 'btnCargarContingencia_Click[\s\S]*?PresentacionCargaHistorica\.Describir\s*\(') -and
        (-not ($accesoCsText -match 'OrigenAsistencia\.Contingencia')) -and
        (-not ([regex]::Match($accesoCsText, 'private void btnCargarContingencia_Click[\s\S]*?private void MostrarResultadoHistorico').Value -match 'MostrarDecision|EjecutarAcceso|_coordinadorSolicitudes')) -and
        ($accesoXamlText -match 'x:Name="txtResultadoContingencia"') -and
        ($accesoXamlText -match 'x:Name="cmbContDesambiguacion"')
    ) "btnCargarContingencia_Click no usa el panel de decisión ni el coordinador de lecturas en vivo"

    Assert-Check "Core: zona horaria del gimnasio configurable" (
        ($asistenciaText -match 'ClaveConfigZonaHoraria\s*=\s*"ZonaHorariaGimnasio"') -and
        ($asistenciaText -match 'TimeZoneInfo\.ConvertTimeFromUtc\s*\(\s*ahoraUtc') -and
        ($accesoCsText -notmatch 'DateTime\.Now')
    ) "La fecha de decisión sale de SYSUTCDATETIME convertida a ZonaHorariaGimnasio (o SYSDATETIME si está vacía)"

    Assert-Check "UI: solo la última solicitud publica e incremento atómico antes de encolar en Dispatcher" (
        ($accesoCsText -match 'CoordinadorSolicitudesAcceso') -and
        ($accesoCsText -match 'long\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(\);[\s\S]{0,200}EjecutarAccesoConSolicitud') -and
        ($accesoCsText -match 'Verificador_LecturaNoIdentificada[\s\S]{0,400}long\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(\);[\s\S]{0,400}Dispatcher\.BeginInvoke') -and
        ($accesoCsText -match 'Verificador_IdentificacionNoDisponible[\s\S]{0,400}long\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(\);[\s\S]{0,400}Dispatcher\.BeginInvoke') -and
        ($accesoCsText -match 'Verificador_HuellaVerificada[\s\S]{0,400}long\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(\);[\s\S]{0,600}Dispatcher\.BeginInvoke') -and
        ($accesoCsText -match '_coordinadorSolicitudes\.PublicarSiVigente\s*\(\s*solicitud\s*,\s*\(\)\s*=>\s*PublicarResultado\s*\(')
    ) "Todos los manejadores de captura incrementan atómicamente el número de secuencia antes de encolar en Dispatcher"

    Assert-Check "UI (#39 menor): selector de ocurrencia del fin de caída en horas ambiguas DST" (
        ($accesoXamlText -match 'x:Name="cmbContDesambiguacionFin"') -and
        ($accesoCsText -match 'cmbContDesambiguacionFin') -and
        ($accesoCsText -match 'desambiguacionFin')
    ) "SistemaAcceso permite elegir también la ocurrencia del fin de la caída durante el atraso del reloj"

    Assert-Check "UI: fallos de SQL antes de decidir llegan al panel como DatosNoDisponibles" (
        ($bioCacheText -match 'public\s+bool\s+DatosNoDisponibles') -and
        ((([regex]::Matches($bioCacheText, 'DatosNoDisponibles\s*=\s*true')).Count) -eq 2) -and
        ($bioCacheText -match 'SeamCadenaConexion') -and
        ($ucVerifyText -match 'event\s+EventHandler<string>\s+IdentificacionNoDisponible') -and
        ($ucVerifyText -match 'match\.DatosNoDisponibles[\s\S]{0,300}IdentificacionNoDisponible\?\.Invoke') -and
        ($accesoCsText -match 'verificador\.IdentificacionNoDisponible\s*\+=\s*Verificador_IdentificacionNoDisponible') -and
        ($accesoCsText -match 'verificador\.IdentificacionNoDisponible\s*-=\s*Verificador_IdentificacionNoDisponible') -and
        ($accesoCsText -match 'Verificador_IdentificacionNoDisponible[\s\S]{0,800}ResultadoAcceso\.NoDisponible') -and
        ($accesoCsText -match 'ServicioAsistencia\.ComprobarAperturaVistaAcceso\(\)') -and
        (-not ($accesoCsText -match 'Autorizacion\.Exigir\s*\(')) -and
        ($mainWindowText -match 'acessoButton_Click[\s\S]{0,900}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}MostrarDatosNoDisponibles') -and
        ($mainWindowText -match 'EjecutarConPermiso[\s\S]{0,700}catch\s*\(\s*System\.Data\.SqlClient\.SqlException')
    ) "Caché vacía/invalidada con SQL caído -> evento IdentificacionNoDisponible -> panel ámbar; SQL caído al abrir Acceso -> vista en contingencia / mensaje controlado"

    Assert-Check "Core: el rechazo por huella de un socio identificado se guarda deduplicado y sin alterar la decisión (#59)" (
        ($asistenciaText -match 'const\s+int\s+VentanaRechazoHuellaSegundos\s*=\s*60\s*;') -and
        ($auditoriaText -match 'AccesoRechazoHuella\s*=\s*"ACCESO_RECHAZO_HUELLA"') -and
        ($asistenciaText -match 'RegistrarRechazoHuellaSeguro\s*\(\s*solicitud\s*,\s*resultadoConfirmado\s*,\s*ahoraUtcConfirmado\s*\)') -and
        ($asistenciaText -match 'OperacionAuditoria\.AccesoRechazoHuella') -and
        ($asistenciaText -match 'string\.Equals\(\s*solicitud\.Origen\s*,\s*OrigenAsistencia\.Huella') -and
        ($asistenciaText -match 'EstadoDecisionAcceso\.Vencido[\s\S]{0,120}EstadoDecisionAcceso\.SinPlan[\s\S]{0,120}EstadoDecisionAcceso\.PendienteInicio') -and
        (-not ($asistenciaText -match 'private\s+void\s+RegistrarRechazoHuellaSeguro[\s\S]{0,2500}EstadoDecisionAcceso\.NoIdentificado')) -and
        ($auditoriaConexionText -match "WHERE\s+NOT\s+EXISTS[\s\S]*?dbo\.AuditoriaOperaciones\s+WITH\s*\(\s*UPDLOCK,\s*HOLDLOCK\s*\)\s+WHERE\s+operacion\s*=\s*N'ACCESO_RECHAZO_HUELLA'[\s\S]*?DATEADD\(SECOND,\s*-@VentanaSegundos,\s*@FechaUtc\)") -and
        ($auditoriaConexionText -match 'ventanaSegundos\s*<=\s*0[\s\S]*?ArgumentOutOfRangeException') -and
        ($mig009Text -match "CREATE\s+(UNIQUE\s+)?NONCLUSTERED\s+INDEX\s+IX_AuditoriaOperaciones_RechazoHuella[\s\S]*?\(\s*entidadId\s*,\s*motivo\s*,\s*fechaUtc\s+DESC\s*\)[\s\S]*?WHERE\s+operacion\s*=\s*N'{1,2}ACCESO_RECHAZO_HUELLA'{1,2}") -and
        ($mig009Text -match "IF\s+NOT\s+EXISTS[\s\S]*?IX_AuditoriaOperaciones_RechazoHuella") -and
        ($schemaText -match "IX_AuditoriaOperaciones_RechazoHuella[\s\S]*?WHERE\s+operacion\s*=\s*N'ACCESO_RECHAZO_HUELLA'") -and
        ($asistenciaText -match 'private\s+void\s+RegistrarRechazoHuellaSeguro[\s\S]*?catch\s*\{\s*//[^}]*\}')
    ) "Asistencia.cs guarda ACCESO_RECHAZO_HUELLA (ventana de 60 s, INSERT ... WHERE NOT EXISTS) solo para Vencido/SinPlan/PendienteInicio de socios identificados por huella, tras el commit y con catch que no altera la decisión"

    Assert-Check "Core: el rechazo por huella se escribe en segundo plano, sin esperar, con conexión propia acotada a 3 s y misma identidad (#59)" (
        ($asistenciaText -match 'internal\s+Action<Action>\s+PlanificadorRechazoHuella') -and
        ($asistenciaText -match 'planificadorRechazoHuella\s*=\s*tarea\s*=>\s*Task\.Run\(\s*tarea\s*\)') -and
        ($asistenciaText -match 'TimeoutRechazoHuellaSegundos\s*=\s*3\s*;') -and
        ($asistenciaText -match 'tx\.Commit\(\)[\s\S]*?RegistrarRechazoHuellaSeguro\(\s*solicitud') -and
        ($asistenciaText -match 'PlanificadorRechazoHuella\(\s*\(\)\s*=>\s*GuardarRechazoHuellaEnSegundoPlano\(\s*evento\s*\)\s*\)') -and
        ($asistenciaText -match 'private\s+void\s+GuardarRechazoHuellaEnSegundoPlano[\s\S]*?AbrirConexionAcotada\(\s*TimeoutRechazoHuellaSegundos\s*\)[\s\S]*?InsertarRechazoHuellaSiNoHayReciente\(\s*conn\s*,\s*evento\s*,\s*VentanaRechazoHuellaSegundos\s*\)') -and
        ($asistenciaText -match 'SqlConnectionStringBuilder[\s\S]*?ConnectTimeout\s*=\s*connectTimeoutSegundos[\s\S]*?alAbrirConexion\?\.Invoke\(\s*conn\s*\)') -and
        (-not ($asistenciaText -match 'RegistrarRechazoHuellaSeguro\s*\(\s*conn')) -and
        (-not ($asistenciaText -match 'PlanificadorRechazoHuella[^;]*\.(Wait|Result|GetAwaiter)')) -and
        ($auditoriaConexionText -match 'CommandTimeout\s*=\s*3\s*;[\s\S]*?InsertarRechazoHuellaSiNoHayReciente|InsertarRechazoHuellaSiNoHayReciente[\s\S]*?CommandTimeout\s*=\s*3\s*;')
    ) "RegistrarPorHuella lanza el guardado tras el commit y no lo espera; la escritura abre su conexión (ConnectTimeout y CommandTimeout de 3 s, alAbrirConexion) y conserva el INSERT deduplicado"

    Assert-Check "Migración 009 (#59): sin conteo global de filas de auditoría, para no bloquear despliegues concurrentes" (
        ($mig009Text.Length -gt 0) -and
        (-not ($mig009Text -match '(?m)^[^-\r\n]*COUNT_BIG\s*\(')) -and
        (-not ($mig009Text -match 'THROW\s+50109')) -and
        ($mig009Text -match 'CREATE\s+NONCLUSTERED\s+INDEX\s+IX_AuditoriaOperaciones_RechazoHuella')
    ) "009 solo crea el índice si falta (idempotente), sin COUNT_BIG antes/después"
    Assert-Check "Rechazo por huella: AbrirConexionAcotada también acota ConnectTimeout = 0 (espera infinita) al tope de 3 s" (
        ($asistenciaText -match 'builder\.ConnectTimeout\s*==\s*0\s*\|\|\s*builder\.ConnectTimeout\s*>\s*connectTimeoutSegundos')
    ) "Una cadena con Connect Timeout=0 no deja la escritura en segundo plano esperando sin límite"

    Assert-Check "Core: sin caché de decisión (consulta SQL en cada acceso)" (
        -not ($asistenciaText -match 'static\s+(readonly\s+)?(Dictionary|ConcurrentDictionary|MemoryCache|List)<[^>]+>\s+_?\w+\s*(=|;)') -and
        -not ($asistenciaText -match 'BiometricCache')
    ) "Asistencia.cs no guarda socios ni decisiones en memoria estática"

    Assert-Check "UI: SistemaAcceso usa ServicioAsistencia y muestra decisión, motivo y siguiente paso" (
        ($accesoCsText -match 'new\s+ServicioAsistencia\s*\(') -and
        ($accesoCsText -match '\.RegistrarPorHuella\s*\(\s*idMiembro\s*\)') -and
        ($accesoCsText -match '\.RegistrarManual\s*\(\s*idMiembro\s*,\s*motivo\s*\)') -and
        ($accesoCsText -match 'decision\.Motivo') -and
        ($accesoCsText -match 'decision\.AccionSugerida') -and
        ($accesoCsText -match 'Task\.Run') -and
        (-not ($accesoCsText -match 'e\.FechaFin')) -and
        ($accesoXamlText -match 'x:Name="txtDecision"') -and
        ($accesoXamlText -match 'x:Name="txtMotivoDecision"') -and
        ($accesoXamlText -match 'x:Name="txtAccionDecision"') -and
        ($accesoXamlText -match 'x:Name="btnRegistrarManual"') -and
        ($accesoCsText -match 'verificador\.HuellaVerificada\s*-=\s*Verificador_HuellaVerificada')
    ) "La vigencia ya no se toma de la caché biométrica; la UI consulta Core fuera del hilo de UI"

    Assert-Check "Migración 006 (#39): procedimiento de contingencia con transacción propia o punto de guardado y XACT_ABORT" (
        ($mig006Text -match "CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia[\s\S]*?SET\s+XACT_ABORT\s+ON[\s\S]*?@@TRANCOUNT\s*=\s*0[\s\S]*?BEGIN\s+TRANSACTION[\s\S]*?SAVE\s+TRANSACTION\s+sp_AsistenciaContingencia[\s\S]*?INSERT\s+INTO\s+dbo\.Asistencias[\s\S]*?INSERT\s+INTO\s+dbo\.AuditoriaOperaciones[\s\S]*?COMMIT\s+TRANSACTION[\s\S]*?ROLLBACK\s+TRANSACTION\s+sp_AsistenciaContingencia") -and
        ($schemaText -match "SAVE\s+TRANSACTION\s+sp_AsistenciaContingencia") -and
        ($mig004Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.SesionesOperador'\s*,\s*N'U'\s*\)\s+IS\s+NULL\s+EXEC\s+sp_executesql\s+N'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia")
    ) "La entrada y su auditoría se confirman juntas también en autocommit; reejecutar la 004 no degrada el procedimiento de la 006"

    Assert-Check "Migración 006 (#39): operador por sesión del servidor y hora local derivada de la UTC en el servidor" (
        ($mig006Text -match "CREATE\s+TABLE\s+dbo\.SesionesOperador") -and
        ($mig006Text -match "CRYPT_GEN_RANDOM\s*\(\s*32\s*\)") -and
        ($mig006Text -match "HASHBYTES\(''SHA2_256'',\s*@Token\)") -and
        ($mig006Text -match "usp_Asistencia_RegistrarContingencia\s+@TokenSesion\s+VARBINARY\(32\)") -and
        (-not ([regex]::Match($mig006Text, "PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia[\s\S]*?\bAS\s+BEGIN").Value -match "@OperadorId|@FechaHora\s+DATETIME2|@InicioLocal|@FinLocal")) -and
        ($mig006Text -match "AT\s+TIME\s+ZONE\s+@Zona") -and
        ($mig006Text -match "DENY\s+SELECT,\s*INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.SesionesOperador\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($leastPrivText -match "DENY\s+SELECT,\s*INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.SesionesOperador\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($leastPrivText -match "GRANT\s+EXECUTE\s+ON\s+dbo\.usp_SesionOperador_Abrir") -and
        ($schemaText -match "CREATE\s+TABLE\s+dbo\.SesionesOperador") -and
        ($schemaText -match "CREATE\s+TABLE\s+dbo\.ConfiguracionGimnasio") -and
        ($asistenciaText -match '"@TokenSesion",\s*SqlDbType\.VarBinary,\s*32') -and
        (-not ([regex]::Match($asistenciaText, 'private static void RegistrarContingenciaEnServidor[\s\S]*?cmd\.ExecuteNonQuery').Value -match '"@OperadorId"|"@FechaHora"|"@InicioLocal"|"@FinLocal"'))
    ) "El procedimiento no recibe Id de operador ni hora local; SesionesOperador inaccesible para la app salvo por procedimiento"

    Assert-Check "Migración 006 (#39 R1+R2): dbo.Operadores protegida (DENY SELECT de toda la tabla, DENY INSERT/UPDATE/DELETE) y gestión por SPs, reparación exacta sin umbral 60 s y TLS en red" (
        ($leastPrivText -match "DENY\s+SELECT\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        (-not ($leastPrivText -match "GRANT\s+SELECT\s+ON\s+dbo\.Operadores")) -and
        (-not ($mig006Text -match "GRANT\s+SELECT\s+ON\s+dbo\.Operadores")) -and
        ($leastPrivText -match "DENY\s+INSERT,\s*UPDATE\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($leastPrivText -match "DENY\s+DELETE\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($mig006Text -match "DENY\s+SELECT\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_ObtenerParametrosClave") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_Crear") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_ActualizarPerfil") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_RestablecerClave") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_CambiarClavePropia") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_SesionOperador_Renovar") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_SesionOperador_CerrarPorHash") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Asistencia_RepararFechaRegistroUtc") -and
        ($mig006Text -match "AplicaVigencia\s+BIT\s+NULL") -and
        (-not ($mig006Text -match 'ABS\(DATEDIFF\(SECOND,[^\)]+FechaRegistroUtc\)\)\s*>\s*60')) -and
        ($deployDocText -match 'Encrypt=True;TrustServerCertificate=False') -and
        (-not ($deployDocText -match 'Encrypt=False;TrustServerCertificate=True')) -and
        ($appCsText -match 'ReintentarRevocacionesPendientesSeguro') -and
        ($appCsText -match 'BiometricCache\.ValidadorCadenaConexion\s*=\s*ValidadorConexionSql\.ExigirCifradoSiEsRed') -and
        ($coreCsprojText -match '<Compile\s+Include="Seguridad\\ValidadorConexionSql\.cs"\s*/>')
    ) "Operadores endurecida, SPs completos, reparación exacta sin umbral 60 s, reintento al arrancar y TLS obligatorio en DEPLOYMENT.md"

    Assert-Check "Migración 006 (#39 R2): sal falsa HMAC sin enumeración, limitación de intentos, Abrir bajo UPDLOCK/HOLDLOCK en una transacción, 50078 por cambio de clave pendiente, ventana de 12 min y reparación solo con marca del DBA" (
        ($mig006Text -match "CREATE\s+OR\s+ALTER\s+FUNCTION\s+dbo\.fn_Operador_HmacUsuario") -and
        ($mig006Text -match "CREATE\s+TABLE\s+dbo\.SecretosServidor") -and ($mig006Text -match "CREATE\s+TABLE\s+dbo\.IntentosLoginFallidos") -and
        ($schemaText -match "CREATE\s+TABLE\s+dbo\.SecretosServidor") -and ($schemaText -match "CREATE\s+OR\s+ALTER\s+FUNCTION\s+dbo\.fn_Operador_HmacUsuario") -and
        ([regex]::Match($mig006Text, "PROCEDURE\s+dbo\.usp_SesionOperador_Abrir[\s\S]*?\nEND';").Value -match "BEGIN\s+TRANSACTION;[\s\S]*FROM\s+dbo\.Operadores\s+WITH\s+\(UPDLOCK,\s*HOLDLOCK\)[\s\S]*INSERT\s+INTO\s+dbo\.SesionesOperador") -and
        ($mig006Text -match "THROW\s+50079") -and ((([regex]::Matches($mig006Text, "THROW\s+50078")).Count) -ge 6) -and
        (-not ($mig006Text -match "DATEADD\(MINUTE,\s*10,\s*@Ahora\)")) -and
        (-not ($mig006Text -match "SIN_MARCA_004'' *\)")) -and (-not ($mig006Text -match "sys\.default_constraints")) -and
        ($leastPrivText -match "GRANT\s+EXECUTE\s+ON\s+dbo\.usp_Operador_Listar") -and ($leastPrivText -match "DENY\s+EXECUTE\s+ON\s+dbo\.fn_Operador_HmacUsuario")
    ) "Sin token admin no se enumeran cuentas; credencial y token se comparan e insertan atómicamente; servidor exige el cambio de clave; reparación sin adivinar"

    # Menor R2: el incremento atómico de la secuencia debe ocurrir en el hilo de captura ANTES de Dispatcher.BeginInvoke, nunca dentro.
    $incFuera = $true; $detInc = @()
    foreach ($h in @("Verificador_HuellaVerificada", "Verificador_IdentificacionNoDisponible", "Verificador_LecturaNoIdentificada")) {
        $mH = [regex]::Match($accesoCsText, "private\s+void\s+$h\s*\([^)]*\)\s*\{(?<pre>[\s\S]*?)Dispatcher\.BeginInvoke\s*\((?<post>[\s\S]*?)\r?\n        \}")
        $okH = $mH.Success -and ($mH.Groups['pre'].Value -match '_coordinadorSolicitudes\.Iniciar\(\)') -and -not ($mH.Groups['post'].Value -match '\.Iniciar\(\)')
        if (-not $okH) { $incFuera = $false }
        $detInc += "$h=$okH"
    }
    Assert-Check "UI (#39 R2 menor): en los manejadores de producción de SistemaAcceso, _coordinadorSolicitudes.Iniciar() se ejecuta antes de Dispatcher.BeginInvoke y nunca dentro" $incFuera ($detInc -join "; ")

    # Punto 5 R2: el instalador aplica la misma política TLS que la app (Gym_System.Core.ValidadorConexionSql del paquete).
    $installGymText = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\Install-Gym.ps1") -Raw -Encoding UTF8
    Assert-Check "Instalador (#39 R2): usa Test-GymConnectionStringTls con el Gym_System.Core.dll del paquete; en red nueva genera Encrypt=True y en actualización cancela o migra con -MigrarCadenaConexionTls" (
        ($installGymText -match '\[switch\]\$MigrarCadenaConexionTls') -and
        ($installGymText -match 'Test-GymConnectionStringTls\s+-ConnectionString\s+\$defaultCs\s+-CoreAssemblyPath\s+\$coreDllNueva') -and
        ($installGymText -match 'Add-GymConnectionStringTls\s+-ConnectionString\s+\$defaultCs') -and
        ($installGymText -match 'Test-GymConnectionStringTls\s+-ConnectionString\s+\$effTls\.ConnectionString') -and
        ($installGymText -match 'if\s*\(-not\s+\$MigrarCadenaConexionTls\)\s*\{\s*throw')
    ) "Política de conexión idéntica a la app"

    Assert-Check "UI (#39): toda captura descartada (incompleta o sin características) invalida la decisión pendiente" (
        ($fingerprintMgrText -match 'event\s+EventHandler<string>\s+CapturaDescartada') -and
        ($fingerprintMgrText -match 'captureResult\s*==\s*null\)\s*\{\s*NotificarCapturaDescartada') -and
        ($fingerprintMgrText -match 'ResultCode\s*!=\s*Constants\.ResultCode\.DP_SUCCESS\)\s*\{[\s\S]{0,300}NotificarCapturaDescartada') -and
        ($fingerprintMgrText -match 'conversionResult\.Data\s*==\s*null\)\s*\{\s*NotificarCapturaDescartada') -and
        ($ucVerifyText -match 'CapturaDescartada\s*\+=\s*OnCapturaDescartada') -and
        ($ucVerifyText -match 'CapturaDescartada\s*-=\s*OnCapturaDescartada') -and
        ($ucVerifyText -match 'OnCapturaDescartada[\s\S]{0,500}NotificarLecturaNoIdentificada')
    ) "FingerprintManager notifica las capturas descartadas y UCVerifyFingerprint las reenvía como lectura no identificada"

    Assert-Check "Docs: contingencia SQL caído y decisiones documentadas" (
        ($operationsText -match 'Contingencia') -and
        ($operationsText -match '(?i)papel') -and
        ($operationsText -match '(?i)carga posterior') -and
        ($operationsText -match 'DatosNoDisponibles') -and
        ($asistenciaDocText -match 'AsistenciaVentanaMinutos') -and
        ($asistenciaDocText -match 'DatosNoDisponibles') -and
        ($asistenciaDocText -match 'UPDLOCK') -and
        ($asistenciaDocText -match 'ZonaHorariaGimnasio') -and
        ($operationsText -match 'Conciliaci') -and
        ($operationsText -match 'ASISTENCIA_CONTINGENCIA') -and
        ($operationsText -match 'ZonaHorariaGimnasio')
    ) "Docs/OPERATIONS.md describe la contingencia y Docs/ASISTENCIA.md las decisiones por defecto"

    Assert-Check "CI ejecuta test-asistencia.ps1 con SQL LocalDB obligatorio y Docs/CI.md lo lista" (
        ($ciText -match 'scripts/test-asistencia\.ps1\s+-SqlServerInstance\s+"\(localdb\)\\MSSQLLocalDB"\s+-RequireSql') -and
        ($ciDocText.Contains('scripts/test-asistencia.ps1'))
    ) "ci.yml y Docs/CI.md alineados"

    # ---------------------------------------------------------
    # Sección 2: Compilación en fresco y pruebas en memoria
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Suite en memoria (decisión pura, permisos, ventana y SQL caído) ---" -ForegroundColor Yellow

    $cscExe = Find-RoslynCsc
    $compiledAssembly = $null
    $tempDir = $null

    if (-not $cscExe) {
        Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
    } else {
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaTests_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        $harnessPath = Join-Path $tempDir "AsistenciaHarness.cs"
        $tempDll = Join-Path $tempDir "AsistenciaTests.dll"

        $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public sealed class AsistenciaTestResultado
    {
        public string Nombre { get; set; }
        public bool Exito { get; set; }
        public string Detalle { get; set; }
    }

    internal sealed class RepositorioFalso : IRepositorioAsistencia
    {
        public int Llamadas;
        public SolicitudAsistencia Ultima;
        public Func<SolicitudAsistencia, ResultadoAcceso> Comportamiento;

        public ResultadoAcceso EvaluarYRegistrar(SolicitudAsistencia solicitud)
        {
            Interlocked.Increment(ref Llamadas);
            Ultima = solicitud;
            return Comportamiento(solicitud);
        }
    }

    public static class AsistenciaSuiteRunner
    {
        private const string ConnSqlCaido = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connect Timeout=1;Pooling=False;";

        private static DatosSocioAcceso Socio(DateTime? inicio, DateTime? fin, long? plan = 1)
        {
            return new DatosSocioAcceso { IdMiembro = 7, Existe = true, Nombre = "Socio Sintetico", IdMembresia = plan, NombrePlan = plan.HasValue ? "Plan Sintetico" : null, FechaInicio = inicio, FechaFin = fin };
        }

        public static List<AsistenciaTestResultado> EjecutarPruebasEnMemoria()
        {
            List<AsistenciaTestResultado> resultados = new List<AsistenciaTestResultado>();
            DateTime reloj = new DateTime(2026, 7, 5, 10, 0, 0, DateTimeKind.Utc);
            DateTime servidor = new DateTime(2026, 7, 5, 23, 59, 0);
            SesionOperador.ConfigurarRelojUtc(() => reloj);
            SesionOperador.Cerrar();

            OperadorAutenticado opRecep = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));

            try
            {
                Ejecutar(resultados, "Decisión: plan vigente (fin futuro y fin = hoy con hora 00:00) admite", () =>
                {
                    DecisionAcceso d1 = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 1), new DateTime(2026, 8, 1)), servidor);
                    DecisionAcceso d2 = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 5), new DateTime(2026, 7, 5)), servidor);
                    DecisionAcceso d3 = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 7, 5, 18, 0, 0), new DateTime(2026, 7, 5, 9, 30, 0)), servidor);
                    if (d1.Estado != EstadoDecisionAcceso.Admitir || d2.Estado != EstadoDecisionAcceso.Admitir || d3.Estado != EstadoDecisionAcceso.Admitir)
                        throw new Exception("Se esperaba Admitir: " + d1.Estado + "/" + d2.Estado + "/" + d3.Estado);
                    if (!d1.PuedeAdmitir || d1.AccionSugerida != "Permitir el paso." || !d1.Motivo.Contains("01/08/2026"))
                        throw new Exception("Motivo o acción de Admitir incorrectos: " + d1.Motivo + " | " + d1.AccionSugerida);
                    if (d1.NombreSocio != "Socio Sintetico" || d1.NombrePlan != "Plan Sintetico" || d1.IdMiembro != 7)
                        throw new Exception("La decisión no conserva los datos mostrados a recepción.");
                });

                Ejecutar(resultados, "Decisión: plan vencido ayer no admite y sugiere cobrar renovación", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 4), new DateTime(2026, 7, 4, 23, 59, 59)), servidor);
                    if (d.Estado != EstadoDecisionAcceso.Vencido || d.PuedeAdmitir)
                        throw new Exception("Se esperaba Vencido, obtenido " + d.Estado);
                    if (!d.Motivo.Contains("04/07/2026") || !d.AccionSugerida.Contains("renovación"))
                        throw new Exception("Motivo/acción de Vencido incompletos: " + d.Motivo + " | " + d.AccionSugerida);
                });

                Ejecutar(resultados, "Decisión: sin plan (sin fechaFin, con o sin idMembresia) no admite", () =>
                {
                    DecisionAcceso sinNada = DecisionAcceso.Evaluar(Socio(null, null, null), servidor);
                    DecisionAcceso planSinFin = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 1), null, 3), servidor);
                    if (sinNada.Estado != EstadoDecisionAcceso.SinPlan || planSinFin.Estado != EstadoDecisionAcceso.SinPlan)
                        throw new Exception("Se esperaba SinPlan: " + sinNada.Estado + "/" + planSinFin.Estado);
                    if (sinNada.PuedeAdmitir || planSinFin.PuedeAdmitir || string.IsNullOrWhiteSpace(sinNada.AccionSugerida))
                        throw new Exception("SinPlan no debe admitir y debe sugerir acción.");
                });

                Ejecutar(resultados, "Decisión: plan que inicia mañana no admite (PendienteInicio)", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 7, 6), new DateTime(2026, 8, 6)), servidor);
                    if (d.Estado != EstadoDecisionAcceso.PendienteInicio || d.PuedeAdmitir || !d.Motivo.Contains("06/07/2026"))
                        throw new Exception("Se esperaba PendienteInicio: " + d.Estado + " " + d.Motivo);
                });

                Ejecutar(resultados, "Decisión: socio inexistente (baja) no admite (NoEncontrado)", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(new DatosSocioAcceso { IdMiembro = 99, Existe = false }, servidor);
                    if (d.Estado != EstadoDecisionAcceso.NoEncontrado || d.PuedeAdmitir || d.NombreSocio != null)
                        throw new Exception("Se esperaba NoEncontrado sin datos del socio: " + d.Estado);
                });

                Ejecutar(resultados, "Decisión: sin plan asignado (idMembresia NULL) con fechaFin futura no admite (SinPlan)", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 1), new DateTime(2026, 9, 1), null), servidor);
                    if (d.Estado != EstadoDecisionAcceso.SinPlan || d.PuedeAdmitir)
                        throw new Exception("Socio sin plan asignado con fechaFin residual admitido: " + d.Estado);
                    if (!d.Motivo.Contains("no tiene un plan asignado"))
                        throw new Exception("Motivo de SinPlan inesperado: " + d.Motivo);
                });

                Ejecutar(resultados, "UI: resultado lento de Ana (vigente) no se pinta sobre Bruno (vencido) que terminó antes", () =>
                {
                    CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso();
                    List<string> panel = new List<string>();
                    object sync = new object();
                    using (ManualResetEventSlim brunoPublicado = new ManualResetEventSlim(false))
                    {
                        long sAna = coord.Iniciar();
                        Task<bool> ana = Task.Run(() =>
                        {
                            brunoPublicado.Wait(5000); // Ana tarda: termina después de Bruno
                            lock (sync) return coord.PublicarSiVigente(sAna, () => panel.Add("ADMITIR Ana"));
                        });
                        long sBruno = coord.Iniciar();
                        Task<bool> bruno = Task.Run(() =>
                        {
                            bool ok;
                            lock (sync) ok = coord.PublicarSiVigente(sBruno, () => panel.Add("VENCIDO Bruno"));
                            brunoPublicado.Set();
                            return ok;
                        });
                        Task.WaitAll(ana, bruno);
                        if (!bruno.Result || ana.Result)
                            throw new Exception("Bruno publicado=" + bruno.Result + ", Ana publicada=" + ana.Result);
                    }
                    if (panel.Count != 1 || panel[panel.Count - 1] != "VENCIDO Bruno")
                        throw new Exception("El panel no refleja a la última persona: " + string.Join(" | ", panel));

                    // 30 solicitudes que terminan en orden inverso: solo la última se muestra.
                    long[] ss = new long[30];
                    for (int i = 0; i < ss.Length; i++) ss[i] = coord.Iniciar();
                    int publicadas = 0;
                    string ultima = null;
                    for (int i = ss.Length - 1; i >= 0; i--)
                    {
                        int k = i;
                        if (coord.PublicarSiVigente(ss[k], () => ultima = "solicitud " + k)) publicadas++;
                    }
                    if (publicadas != 1 || ultima != "solicitud 29")
                        throw new Exception("Con resultados desordenados se publicaron " + publicadas + " (última=" + ultima + ").");
                    AssertLanza<ArgumentNullException>(() => coord.PublicarSiVigente(ss[29], null));
                });

                Ejecutar(resultados, "Calendario: ZonaHorariaGimnasio vacía usa SQL; válida se resuelve; desconocida es error de configuración", () =>
                {
                    if (ServicioAsistencia.ResolverZonaHoraria(null) != null || ServicioAsistencia.ResolverZonaHoraria("  ") != null)
                        throw new Exception("Zona vacía debería devolver null (hora local del servidor SQL).");
                    TimeZoneInfo utc = ServicioAsistencia.ResolverZonaHoraria(" UTC ");
                    if (utc == null || utc.Id != "UTC")
                        throw new Exception("No se resolvió la zona UTC.");
                    AssertLanza<InvalidOperationException>(() => ServicioAsistencia.ResolverZonaHoraria("Zona/Inexistente Gimnasio"));
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.CrearDatosNoDisponibles(1, null), Origen = s.Origen } };
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), utc).RegistrarPorHuella(3);
                    }
                    if (repo.Ultima.ZonaHoraria == null || repo.Ultima.ZonaHoraria.Id != "UTC")
                        throw new Exception("La zona del gimnasio no llegó al repositorio.");
                });

                Ejecutar(resultados, "Apertura de la vista: sin sesión lanza AutorizacionException; SQL caído al revalidar -> DatosNoDisponibles", () =>
                {
                    SesionOperador.Cerrar();
                    AssertLanza<AutorizacionException>(() => ServicioAsistencia.ComprobarAperturaVistaAcceso());
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        if (ServicioAsistencia.ComprobarAperturaVistaAcceso() != null)
                            throw new Exception("Con sesión y operador vigente la apertura debería devolver null.");
                        Autorizacion.ConfigurarValidadorOperador(id => { throw new InvalidOperationException("SQL no disponible"); });
                        try
                        {
                            DecisionAcceso d = ServicioAsistencia.ComprobarAperturaVistaAcceso();
                            if (d == null || d.Estado != EstadoDecisionAcceso.DatosNoDisponibles || d.PuedeAdmitir)
                                throw new Exception("SQL caído al abrir la vista no produjo DatosNoDisponibles.");
                        }
                        finally
                        {
                            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                        }
                    }
                });

                Ejecutar(resultados, "Contingencia: solo admin; periodo, hora dentro de la caída y motivo se validan antes de SQL", () =>
                {
                    DateTime ini = new DateTime(2026, 7, 4, 8, 0, 0);
                    DateTime fin = new DateTime(2026, 7, 4, 12, 0, 0);
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time"));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        AssertLanza<AutorizacionException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), ini, fin, "Hoja de contingencia 1"));
                    }
                    if (Autorizacion.TienePermiso(RolOperador.Recepcion, PermisoOperacion.CargarAsistenciaContingencia) ||
                        !Autorizacion.TienePermiso(RolOperador.Admin, PermisoOperacion.CargarAsistenciaContingencia))
                        throw new Exception("La carga de contingencia debe ser solo de administración.");

                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => id == 1L
                        ? new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj)
                        : new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                    {
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), fin, ini, "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), ini, ini.AddDays(8), "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddMinutes(-1), ini, fin, "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, fin.AddMinutes(1), ini, fin, "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), ini, fin, "hoja"));
                        if (repo.Llamadas != 0) throw new Exception("El repositorio fue invocado con datos de contingencia inválidos.");

                        svc.RegistrarCargaContingencia(10, new DateTime(2026, 7, 4, 9, 0, 45), ini, fin, "Hoja de contingencia 1, línea 3");
                        SolicitudAsistencia u = repo.Ultima;
                        if (u.Origen != OrigenAsistencia.Contingencia || u.FechaHoraDeclarada != new DateTime(2026, 7, 4, 9, 0, 0) ||
                            u.InicioCaida != ini || u.FinCaida != fin || u.Operador.Id != 1L || u.Motivo != "Hoja de contingencia 1, línea 3" ||
                            u.FechaUtcDeclarada != new DateTime(2026, 7, 4, 16, 0, 0) || u.InicioCaidaUtc != new DateTime(2026, 7, 4, 15, 0, 0) || u.FinCaidaUtc != new DateTime(2026, 7, 4, 19, 0, 0))
                            throw new Exception("Solicitud de contingencia incorrecta (UTC " + u.FechaUtcDeclarada + ").");
                    }
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                });

                Ejecutar(resultados, "Contingencia: sin ZonaHorariaGimnasio se rechaza con mensaje claro antes de SQL", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                    ServicioAsistencia sinZona = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            try
                            {
                                sinZona.RegistrarCargaContingencia(10, new DateTime(2026, 7, 4, 9, 0, 0), new DateTime(2026, 7, 4, 8, 0, 0), new DateTime(2026, 7, 4, 12, 0, 0), "Hoja de contingencia 1");
                                throw new Exception("Sin zona no se rechazó la carga.");
                            }
                            catch (InvalidOperationException ex)
                            {
                                if (!ex.Message.Contains("ZonaHorariaGimnasio")) throw new Exception("Mensaje poco claro: " + ex.Message);
                            }
                        }
                        if (repo.Llamadas != 0) throw new Exception("Sin zona se llegó al repositorio.");
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Cambio de horario: la hora de la hoja usa la regla de la zona en esa fecha; inexistente se rechaza; repetida exige desambiguar", () =>
                {
                    TimeZoneInfo pst = TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time");
                    // Regla de cada fecha, no el desfase actual: invierno -8 h, verano -7 h.
                    if (ServicioAsistencia.ConvertirHoraGimnasioAUtc(new DateTime(2026, 1, 15, 10, 0, 0), pst, DesambiguacionHora.NoIndicada) != new DateTime(2026, 1, 15, 18, 0, 0) ||
                        ServicioAsistencia.ConvertirHoraGimnasioAUtc(new DateTime(2026, 7, 15, 10, 0, 0), pst, DesambiguacionHora.NoIndicada) != new DateTime(2026, 7, 15, 17, 0, 0))
                        throw new Exception("La conversión no usó la regla de la zona de cada fecha.");
                    // 2026-03-08 02:30 no existe (02:00 -> 03:00).
                    AssertLanza<ArgumentException>(() => ServicioAsistencia.ConvertirHoraGimnasioAUtc(new DateTime(2026, 3, 8, 2, 30, 0), pst, DesambiguacionHora.PrimeraOcurrencia));
                    // 2026-11-01 01:30 ocurre dos veces (02:00 -> 01:00).
                    DateTime ambigua = new DateTime(2026, 11, 1, 1, 30, 0);
                    AssertLanza<ArgumentException>(() => ServicioAsistencia.ConvertirHoraGimnasioAUtc(ambigua, pst, DesambiguacionHora.NoIndicada));
                    DateTime primera = ServicioAsistencia.ConvertirHoraGimnasioAUtc(ambigua, pst, DesambiguacionHora.PrimeraOcurrencia);
                    DateTime segunda = ServicioAsistencia.ConvertirHoraGimnasioAUtc(ambigua, pst, DesambiguacionHora.SegundaOcurrencia);
                    if (primera != new DateTime(2026, 11, 1, 8, 30, 0) || segunda != new DateTime(2026, 11, 1, 9, 30, 0) || primera.Kind != DateTimeKind.Utc)
                        throw new Exception("Desambiguación incorrecta: " + primera + " / " + segunda);

                    // A través del servicio: la hora ambigua sin desambiguar se rechaza antes del repositorio; con ella se envía el UTC correcto.
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 12, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), pst);
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            DateTime ini = new DateTime(2026, 11, 1, 0, 0, 0), fin = new DateTime(2026, 11, 1, 4, 0, 0);
                            AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ambigua, ini, fin, "Hoja de contingencia 4"));
                            AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, new DateTime(2026, 3, 8, 2, 30, 0), new DateTime(2026, 3, 8, 0, 0, 0), new DateTime(2026, 3, 8, 5, 0, 0), "Hoja de contingencia 5"));
                            if (repo.Llamadas != 0) throw new Exception("Una hora ambigua/inexistente llegó al repositorio.");
                            svc.RegistrarCargaContingencia(10, ambigua, ini, fin, "Hoja de contingencia 4", DesambiguacionHora.SegundaOcurrencia);
                            // Límites con la interpretación más amplia: 00:00 PDT = 07:00Z; 04:00 PST = 12:00Z.
                            if (repo.Ultima.FechaUtcDeclarada != segunda || repo.Ultima.InicioCaidaUtc != new DateTime(2026, 11, 1, 7, 0, 0) || repo.Ultima.FinCaidaUtc != new DateTime(2026, 11, 1, 12, 0, 0))
                                throw new Exception("UTC enviado al repositorio incorrecto: " + repo.Ultima.FechaUtcDeclarada + " " + repo.Ultima.InicioCaidaUtc + " " + repo.Ultima.FinCaidaUtc);
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "UI: una lectura sin coincidencia tras una pendiente invalida el resultado tardío de Ana y muestra «no identificado»", () =>
                {
                    CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso();
                    List<string> panel = new List<string>();
                    long sAna = coord.Iniciar();                                  // huella de Ana: consulta SQL en curso
                    long sSinCoincidencia = coord.Iniciar();                      // otra persona: huella sin coincidencia
                    DecisionAcceso noId = DecisionAcceso.CrearNoIdentificado("La huella no coincide con ningún socio registrado.");
                    if (!coord.PublicarSiVigente(sSinCoincidencia, () => panel.Add(noId.EtiquetaEstado)))
                        throw new Exception("La lectura sin coincidencia no se publicó.");
                    bool anaPublicada = coord.PublicarSiVigente(sAna, () => panel.Add("ADMITIR"));
                    if (anaPublicada || panel.Count != 1 || panel[0] != "NO ADMITIR: no identificado")
                        throw new Exception("El resultado tardío de Ana se pintó con otra persona delante: " + string.Join(" | ", panel));
                    if (noId.PuedeAdmitir || noId.Estado != EstadoDecisionAcceso.NoIdentificado || !noId.AccionSugerida.StartsWith("No admitir"))
                        throw new Exception("La decisión «no identificado» no es de no admisión.");
                });

                Ejecutar(resultados, "UI: la carga histórica se describe en neutro (registrada / a revisar / ya registrada / no registrada), nunca ADMITIR", () =>
                {
                    DateTime h = new DateTime(2026, 7, 4, 9, 0, 0);
                    DecisionAcceso admitida = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), h);
                    DecisionAcceso pendiente = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 7, 10), new DateTime(2026, 8, 10)), h);
                    var casos = new[]
                    {
                        new { R = new ResultadoAcceso { Decision = admitida, AsistenciaRegistrada = true, FechaHoraServidor = h }, Titulo = "Entrada histórica registrada", Accion = false },
                        new { R = new ResultadoAcceso { Decision = pendiente, AsistenciaRegistrada = true, RequiereRevision = true, FechaHoraServidor = h }, Titulo = "Entrada histórica registrada (a revisar)", Accion = false },
                        new { R = new ResultadoAcceso { Decision = admitida, YaRegistradaEnVentana = true, FechaHoraServidor = h }, Titulo = "Entrada histórica ya registrada (no se duplica)", Accion = false },
                        new { R = new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(new DatosSocioAcceso { IdMiembro = 9, Existe = false }, h) }, Titulo = "Entrada histórica no registrada", Accion = true },
                        new { R = ResultadoAcceso.NoDisponible(9, OrigenAsistencia.Contingencia, new TimeoutException("x")), Titulo = "Entrada histórica no cargada: datos no disponibles", Accion = true }
                    };
                    foreach (var c in casos)
                    {
                        PresentacionCargaHistorica p = PresentacionCargaHistorica.Describir(c.R);
                        string texto = p.Titulo + " " + p.Detalle;
                        if (p.Titulo != c.Titulo || p.RequiereAccion != c.Accion)
                            throw new Exception("Presentación inesperada: " + p.Titulo + " (acción=" + p.RequiereAccion + ")");
                        if (texto.Contains("ADMITIR") || texto.Contains("Permitir el paso"))
                            throw new Exception("La carga histórica muestra una orden de admisión: " + texto);
                    }
                });

                Ejecutar(resultados, "Vigencia histórica: el historial de pagos cubre una fecha anterior a la renovación", () =>
                {
                    List<PagoVigenciaHistorico> pagos = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Fecha = new DateTime(2026, 9, 10), Duracion = 1, UnidadDuracion = "Meses" },   // renovación tras vencer
                        new PagoVigenciaHistorico { Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" },    // 01/06 - 01/07
                        new PagoVigenciaHistorico { Fecha = new DateTime(2026, 6, 25), Duracion = 15, UnidadDuracion = "Días" }    // anticipada: hasta 16/07
                    };
                    DateTime i, f;
                    if (!VigenciaHistorica.CubreFecha(pagos, new DateTime(2026, 7, 10, 9, 0, 0), out i, out f) || f != new DateTime(2026, 7, 16))
                        throw new Exception("No se reconoció la vigencia anticipada del 10/07 (fin=" + f + ").");
                    if (VigenciaHistorica.CubreFecha(pagos, new DateTime(2026, 8, 1), out i, out f))
                        throw new Exception("Una fecha sin plan (01/08) se dio por cubierta.");
                    if (!VigenciaHistorica.CubreFecha(pagos, new DateTime(2026, 9, 20), out i, out f) || i != new DateTime(2026, 9, 10))
                        throw new Exception("No se reconoció el periodo de la renovación.");
                    if (VigenciaHistorica.CubreFecha(null, new DateTime(2026, 7, 10), out i, out f) || VigenciaHistorica.CubreFecha(new List<PagoVigenciaHistorico>(), new DateTime(2026, 7, 10), out i, out f))
                        throw new Exception("Sin pagos no puede haber vigencia histórica.");
                });

                Ejecutar(resultados, "Vigencia histórica (#39): se reconstruye en el orden real de aplicación (id); un pago fechado antes pero registrado después deja la fecha «a revisar»", () =>
                {
                    DateTime i, f;
                    // Orden real: id 1 cobrado el 10/09 (10/09 - 10/10); id 2, registrado después pero fechado el 01/06.
                    // Por fecha parecería que el 15/06 estaba cubierto (01/06 - 01/07), pero esa vigencia nunca se aplicó:
                    // al registrarse, el pago del 01/06 extendió el periodo vigente (10/09 - 10/11).
                    List<PagoVigenciaHistorico> desordenados = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" },
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 9, 10), Duracion = 1, UnidadDuracion = "Meses" }
                    };
                    ResultadoVigenciaHistorica r = VigenciaHistorica.Evaluar(desordenados, new DateTime(2026, 6, 15, 10, 0, 0), out i, out f);
                    if (r != ResultadoVigenciaHistorica.Inconsistente)
                        throw new Exception("Un pago fechado antes pero registrado después no se marcó inconsistente: " + r + " (" + i + " - " + f + ").");
                    if (VigenciaHistorica.CubreFecha(desordenados, new DateTime(2026, 6, 15, 10, 0, 0), out i, out f))
                        throw new Exception("CubreFecha confirmó una vigencia que nunca se aplicó.");

                    // Mismo historial en orden de aplicación coherente: sí cubre.
                    List<PagoVigenciaHistorico> ordenados = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 9, 10), Duracion = 1, UnidadDuracion = "Meses" },
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" }
                    };
                    if (VigenciaHistorica.Evaluar(ordenados, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.Cubre || i != new DateTime(2026, 6, 1))
                        throw new Exception("El historial coherente no cubrió el 15/06.");
                });

                Ejecutar(resultados, "Cambio de horario (#39): caída de la 1.ª 01:50 a la 2.ª 01:10 se valida en UTC tras convertir con la ocurrencia indicada", () =>
                {
                    TimeZoneInfo pst = TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time");
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 12, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), pst);
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            // 2026-11-01: 01:50 PDT (1.ª) = 08:50Z; 01:10 PST (2.ª) = 09:10Z. En hora local 01:10 < 01:50, en UTC es posterior.
                            DateTime ini = new DateTime(2026, 11, 1, 1, 50, 0), fin = new DateTime(2026, 11, 1, 1, 10, 0);
                            svc.RegistrarCargaContingencia(10, new DateTime(2026, 11, 1, 1, 5, 0), ini, fin, "Hoja de contingencia 8, línea 1",
                                DesambiguacionHora.SegundaOcurrencia, DesambiguacionHora.PrimeraOcurrencia, DesambiguacionHora.SegundaOcurrencia);
                            SolicitudAsistencia u = repo.Ultima;
                            if (u == null || u.InicioCaidaUtc != new DateTime(2026, 11, 1, 8, 50, 0) || u.FinCaidaUtc != new DateTime(2026, 11, 1, 9, 10, 0) || u.FechaUtcDeclarada != new DateTime(2026, 11, 1, 9, 5, 0))
                                throw new Exception("La caída válida durante el atraso del reloj no llegó con los UTC correctos.");
                            // Por defecto (interpretación más amplia de los extremos) también es válida.
                            svc.RegistrarCargaContingencia(10, new DateTime(2026, 11, 1, 1, 55, 0), ini, fin, "Hoja de contingencia 8, línea 2", DesambiguacionHora.PrimeraOcurrencia);
                            if (repo.Llamadas != 2) throw new Exception("La carga con los extremos por defecto no llegó al repositorio.");
                            // Al revés (de la 2.ª 01:10 a la 1.ª 01:50) el fin es anterior en UTC: se rechaza.
                            AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, new DateTime(2026, 11, 1, 1, 30, 0), fin, ini, "Hoja de contingencia 8, línea 3",
                                DesambiguacionHora.PrimeraOcurrencia, DesambiguacionHora.SegundaOcurrencia, DesambiguacionHora.PrimeraOcurrencia));
                            if (repo.Llamadas != 2) throw new Exception("Una caída con fin anterior al inicio en UTC llegó al repositorio.");
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Cambio de horario (#39 menor): fin de caída en la 1.ª 01:20 cargado en la 2.ª 01:15 (09:15Z) se acepta al elegir 1.ª ocurrencia del fin", () =>
                {
                    TimeZoneInfo pst = TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time");
                    // 2026-11-01 en Pacífico (atraso 02:00->01:00): 1.ª 01:20 = 08:20Z (PDT); 2.ª 01:15 = 09:15Z (PST); 2.ª 01:20 = 09:20Z (futura respecto a 09:15Z).
                    DateTime ahoraSegunda0115Utc = new DateTime(2026, 11, 1, 9, 15, 0, DateTimeKind.Utc);
                    RepositorioFalso repo = new RepositorioFalso
                    {
                        Comportamiento = s =>
                        {
                            Asistencia_conexion.ValidarContingenciaContraServidor(s, ahoraSegunda0115Utc);
                            return new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 12, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true };
                        }
                    };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), pst);
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            DateTime inicio = new DateTime(2026, 11, 1, 0, 30, 0);
                            DateTime entrada = new DateTime(2026, 11, 1, 1, 5, 0);
                            DateTime fin = new DateTime(2026, 11, 1, 1, 20, 0);

                            // Sin elegir la 1.ª ocurrencia del fin (por defecto 2.ª = 09:20Z), se rechaza como fin futuro frente a 09:15Z.
                            try
                            {
                                svc.RegistrarCargaContingencia(10, entrada, inicio, fin, "Hoja DST fin por defecto", DesambiguacionHora.PrimeraOcurrencia);
                                throw new Exception("El fin por defecto (2.ª 01:20 = 09:20Z) se aceptó a las 09:15Z.");
                            }
                            catch (ArgumentException ex)
                            {
                                if (ex.ParamName != "finCaida") throw new Exception("ParamName inesperado: " + ex.ParamName);
                            }

                            // Al indicar PrimeraOcurrencia para el fin (1.ª 01:20 = 08:20Z <= 09:15Z), se acepta con UTC exactos.
                            ResultadoAcceso ok = svc.RegistrarCargaContingencia(
                                10,
                                entrada,
                                inicio,
                                fin,
                                "Hoja DST fin 1ra 01:20",
                                DesambiguacionHora.PrimeraOcurrencia,
                                DesambiguacionHora.PrimeraOcurrencia,
                                DesambiguacionHora.PrimeraOcurrencia);
                            if (!ok.AsistenciaRegistrada || repo.Ultima == null ||
                                repo.Ultima.InicioCaidaUtc != new DateTime(2026, 11, 1, 7, 30, 0, DateTimeKind.Utc) ||
                                repo.Ultima.FechaUtcDeclarada != new DateTime(2026, 11, 1, 8, 5, 0, DateTimeKind.Utc) ||
                                repo.Ultima.FinCaidaUtc != new DateTime(2026, 11, 1, 8, 20, 0, DateTimeKind.Utc))
                            {
                                throw new Exception("No se aceptó el fin en la 1.ª 01:20 cargado en la 2.ª 01:15 con los UTC esperados.");
                            }
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Vigencia histórica (#39 R1): excluye asientos de RegistrarPagoHistorial (AplicaVigencia=false) y marca indeterminados (null) «a revisar»", () =>
                {
                    DateTime i, f;
                    List<PagoVigenciaHistorico> soloHistorial = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = false }
                    };
                    if (VigenciaHistorica.Evaluar(soloHistorial, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.NoCubre)
                        throw new Exception("Un asiento de RegistrarPagoHistorial (AplicaVigencia=false) no fue excluido.");

                    List<PagoVigenciaHistorico> indeterminado = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = null }
                    };
                    if (VigenciaHistorica.Evaluar(indeterminado, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.Inconsistente)
                        throw new Exception("Un pago legado de origen indeterminado (AplicaVigencia=null) no quedó «a revisar».");

                    // Pago aplicado real + asiento solo histórico en medio: solo cuenta el aplicado.
                    List<PagoVigenciaHistorico> mixto = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = true },
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 7, 5), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = false }
                    };
                    if (VigenciaHistorica.Evaluar(mixto, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.Cubre)
                        throw new Exception("El pago aplicado real no cubrió el 15/06.");
                    if (VigenciaHistorica.Evaluar(mixto, new DateTime(2026, 7, 15), out i, out f) != ResultadoVigenciaHistorica.NoCubre)
                        throw new Exception("El asiento histórico del 05/07 confirmó falsamente el 15/07.");
                });

                Ejecutar(resultados, "Seguridad red (#39 R1): ValidadorConexionSql rechaza red sin TLS verificado y permite local/LocalDB sin TLS", () =>
                {
                    string[] remotasInseguras = new[]
                    {
                        "Data Source=192.168.1.50,1433;Initial Catalog=SistemaGimnasio;User ID=u;Encrypt=False;TrustServerCertificate=True",
                        "Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;User ID=u;Encrypt=True;TrustServerCertificate=True",
                        "Data Source=tcp:10.0.0.5,1433;Initial Catalog=SistemaGimnasio;User ID=u"
                    };
                    foreach (string cs in remotasInseguras)
                    {
                        AssertLanza<InvalidOperationException>(() => ValidadorConexionSql.ExigirCifradoSiEsRed(cs));
                        AssertLanza<InvalidOperationException>(() => new Operadores_conexion(cs));
                        AssertLanza<InvalidOperationException>(() => new Asistencia_conexion(cs));
                        AssertLanza<InvalidOperationException>(() => new Miembro_Conexion(cs));
                    }

                    ValidadorConexionSql.ExigirCifradoSiEsRed("Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;User ID=u;Encrypt=True;TrustServerCertificate=False");
                    foreach (string localCs in new[]
                    {
                        "Data Source=.\\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True",
                        "Data Source=(localdb)\\MSSQLLocalDB;Initial Catalog=SistemaGimnasio;Integrated Security=True",
                        "Server=127.0.0.1,1433;Database=SistemaGimnasio;Integrated Security=True",
                        "Server=localhost;Database=SistemaGimnasio;Integrated Security=True",
                        "Server=[::1],1433;Database=SistemaGimnasio;Integrated Security=True",
                        "Data Source=lpc:SQLHOST;Initial Catalog=SistemaGimnasio;Integrated Security=True"
                    })
                    {
                        ValidadorConexionSql.ExigirCifradoSiEsRed(localCs);
                    }
                });

                Ejecutar(resultados, "Sesión (#39 R1): revocación síncrona con timeout corto, persistencia solo de SHA-256 ante fallo y reintento tras reinicio", () =>
                {
                    string archivoTmp = Path.Combine(Path.GetTempPath(), "revocar_test_" + Guid.NewGuid().ToString("N") + ".txt");
                    TimeSpan timeoutPrevio = SesionOperador.TimeoutRevocacionServidor;
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    Action<byte[]> cerrPrev = SesionOperador.CerradorSesionServidor;
                    Action<byte[]> cerrHashPrev = SesionOperador.CerradorHashSesionServidor;
                    try
                    {
                        SesionOperador.RutaArchivoPendientesRevocacion = archivoTmp;
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.TimeoutRevocacionServidor = TimeSpan.FromMilliseconds(200);

                        byte[] tokOk = new byte[32];
                        byte[] tokFail = new byte[32];
                        byte[] tokTimeout = new byte[32];
                        for (int k = 0; k < 32; k++) { tokOk[k] = (byte)(k + 1); tokFail[k] = (byte)(k + 40); tokTimeout[k] = (byte)(k + 90); }

                        // 1) Revocación síncrona: al volver de Cerrar() ya se invocó y completó.
                        int invocacionesSync = 0;
                        SesionOperador.CerradorSesionServidor = t => { Thread.Sleep(30); Interlocked.Increment(ref invocacionesSync); };
                        SesionOperador.Iniciar(new OperadorAutenticado(1L, "admin.mem", "Admin", RolOperador.Admin, reloj, false, tokOk), reloj);
                        SesionOperador.Cerrar();
                        if (invocacionesSync != 1 || SesionOperador.ContarPendientesRevocacion() != 0)
                            throw new Exception("La revocación síncrona no completó antes de regresar de Cerrar().");

                        // 2) Fallo de red + timeout corto: persiste solo SHA-256 (nunca token en claro) y sobrevive reinicio.
                        SesionOperador.CerradorSesionServidor = t => { throw new IOException("SQL caído"); };
                        SesionOperador.Iniciar(new OperadorAutenticado(1L, "admin.mem", "Admin", RolOperador.Admin, reloj, false, tokFail), reloj);
                        SesionOperador.Cerrar();

                        SesionOperador.CerradorSesionServidor = t => { Thread.Sleep(2000); };
                        SesionOperador.Iniciar(new OperadorAutenticado(1L, "admin.mem", "Admin", RolOperador.Admin, reloj, false, tokTimeout), reloj);
                        DateTime antes = DateTime.UtcNow;
                        SesionOperador.Cerrar();
                        if ((DateTime.UtcNow - antes).TotalMilliseconds > 1500)
                            throw new Exception("Cerrar() no respetó el timeout corto de revocación.");

                        if (!File.Exists(archivoTmp))
                            throw new Exception("No se persistieron los tokens pendientes en disco.");
                        string contenido = File.ReadAllText(archivoTmp);
                        string tokenFailHex = BitConverter.ToString(tokFail).Replace("-", "");
                        if (contenido.IndexOf(tokenFailHex, StringComparison.OrdinalIgnoreCase) >= 0)
                            throw new Exception("El archivo en disco contiene el token en claro en lugar de su SHA-256.");

                        // Simular reinicio limpiando solo memoria: al reintentar debe revocar ambos hashes desde disco.
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        List<string> hashesRevocados = new List<string>();
                        int rev = SesionOperador.ReintentarRevocacionesPendientes(h => hashesRevocados.Add(BitConverter.ToString(h).Replace("-", "")));
                        if (rev != 2 || hashesRevocados.Count != 2 || SesionOperador.ContarPendientesRevocacion() != 0 || File.Exists(archivoTmp))
                            throw new Exception("Reintento tras reinicio: rev=" + rev + ", pendientes=" + SesionOperador.ContarPendientesRevocacion());
                    }
                    finally
                    {
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                        SesionOperador.TimeoutRevocacionServidor = timeoutPrevio;
                        SesionOperador.CerradorSesionServidor = cerrPrev;
                        SesionOperador.CerradorHashSesionServidor = cerrHashPrev;
                    }
                });

                Ejecutar(resultados, "Decisión: DatosNoDisponibles nunca admite y remite a la contingencia", () =>
                {
                    DecisionAcceso d = DecisionAcceso.CrearDatosNoDisponibles(5, new TimeoutException("sin respuesta"));
                    if (d.Estado != EstadoDecisionAcceso.DatosNoDisponibles || d.PuedeAdmitir)
                        throw new Exception("DatosNoDisponibles admitió.");
                    if (!d.AccionSugerida.Contains("No admitir automáticamente") || !d.AccionSugerida.Contains("papel") || !d.DetalleTecnico.Contains("TimeoutException"))
                        throw new Exception("Acción o detalle de DatosNoDisponibles incompletos: " + d.AccionSugerida + " | " + d.DetalleTecnico);
                    AssertLanza<ArgumentNullException>(() => DecisionAcceso.Evaluar(null, servidor));
                });

                Ejecutar(resultados, "Decisión: cada estado tiene etiqueta, motivo y siguiente paso; solo Admitir permite el paso", () =>
                {
                    foreach (EstadoDecisionAcceso e in Enum.GetValues(typeof(EstadoDecisionAcceso)))
                    {
                        string etiqueta = DecisionAcceso.ObtenerEtiqueta(e);
                        if (string.IsNullOrWhiteSpace(etiqueta))
                            throw new Exception("Etiqueta vacía para " + e);
                        if ((e == EstadoDecisionAcceso.Admitir) != !etiqueta.StartsWith("NO ADMITIR", StringComparison.Ordinal))
                            throw new Exception("Etiqueta inconsistente para " + e + ": " + etiqueta);
                    }
                });

                Ejecutar(resultados, "Ventana configurable: AsistenciaVentanaMinutos válida se usa; inválida vuelve a 5", () =>
                {
                    if (ServicioAsistencia.LeerVentanaMinutos(null) != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("  ") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("10") != 10 ||
                        ServicioAsistencia.LeerVentanaMinutos(" 1 ") != 1 ||
                        ServicioAsistencia.LeerVentanaMinutos("120") != 120 ||
                        ServicioAsistencia.LeerVentanaMinutos("0") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("121") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("-3") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("cinco") != 5)
                        throw new Exception("LeerVentanaMinutos no aplicó valores por defecto/rango.");
                    RepositorioFalso repo = new RepositorioFalso();
                    AssertLanza<ArgumentNullException>(() => new ServicioAsistencia(null, TimeSpan.FromMinutes(5)));
                    AssertLanza<ArgumentOutOfRangeException>(() => new ServicioAsistencia(repo, TimeSpan.Zero));
                    AssertLanza<ArgumentOutOfRangeException>(() => new ServicioAsistencia(repo, TimeSpan.FromMinutes(121)));
                });

                Ejecutar(resultados, "Permisos: sin sesión, huella y manual lanzan AutorizacionException sin tocar el repositorio", () =>
                {
                    SesionOperador.Cerrar();
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    AssertLanza<AutorizacionException>(() => svc.RegistrarPorHuella(10));
                    AssertLanza<AutorizacionException>(() => svc.RegistrarManual(10, "Lector sin respuesta"));
                    if (repo.Llamadas != 0) throw new Exception("El repositorio fue invocado sin sesión.");
                });

                Ejecutar(resultados, "Sesión (#47): si la renovación del servidor es rechazada, Exigir bloquea la sesión y la lectura de huella no llega al repositorio; un fallo transitorio sí registra", () =>
                {
                    Func<byte[], bool> renovadorPrevio = SesionOperador.RenovadorSesionServidor;
                    Action<byte[]> cerradorPrevio = SesionOperador.CerradorSesionServidor;
                    TimeSpan intervaloPrevio = SesionOperador.IntervaloRenovacionServidor;
                    int cierresServidor = 0;
                    try
                    {
                        SesionOperador.IntervaloRenovacionServidor = TimeSpan.Zero;
                        SesionOperador.CerradorSesionServidor = t => Interlocked.Increment(ref cierresServidor);
                        RepositorioFalso repo = new RepositorioFalso
                        {
                            Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), new DateTime(2026, 7, 5)), Origen = s.Origen, AsistenciaRegistrada = true }
                        };
                        ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));

                        // a) Restablecimiento hecho en otro puesto: el servidor ya no reconoce el token (renovación = false).
                        SesionOperador.RenovadorSesionServidor = t => false;
                        OperadorAutenticado opServidor = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opServidor, reloj))
                        {
                            string msg = null;
                            try { svc.RegistrarPorHuella(10); } catch (AutorizacionException ex) { msg = ex.Message; }
                            if (msg != SesionOperador.MotivoFinServidor) throw new Exception("La huella no lanzó AutorizacionException con el motivo del servidor: " + (msg ?? "(sin excepción)"));
                            if (repo.Llamadas != 0) throw new Exception("La asistencia se registró pese a que el servidor rechazó la sesión.");
                            if (SesionOperador.Actual != null) throw new Exception("La sesión quedó abierta tras el rechazo del servidor.");
                            if (cierresServidor != 1) throw new Exception("No se intentó cerrar la sesión en el servidor (" + cierresServidor + ").");
                            AssertLanza<AutorizacionException>(() => svc.RegistrarManual(10, "Lector sin respuesta"));
                            if (repo.Llamadas != 0) throw new Exception("La entrada manual llegó al repositorio sin sesión.");
                        }

                        // b) Fallo transitorio de la renovación (SQL caído o tiempo agotado): no invalida la sesión y la lectura se registra.
                        SesionOperador.RenovadorSesionServidor = t => { throw new InvalidOperationException("SQL caído"); };
                        OperadorAutenticado opTransitorio = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opTransitorio, reloj))
                        {
                            ResultadoAcceso r = svc.RegistrarPorHuella(10);
                            if (repo.Llamadas != 1 || !r.AsistenciaRegistrada || SesionOperador.Actual == null)
                                throw new Exception("Un fallo transitorio de la renovación bloqueó la lectura de huella.");
                        }

                        // c) Renovación aceptada: la lectura se registra con normalidad.
                        SesionOperador.RenovadorSesionServidor = t => true;
                        OperadorAutenticado opVigente = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opVigente, reloj))
                        {
                            svc.RegistrarPorHuella(11);
                            if (repo.Llamadas != 2 || SesionOperador.Actual == null) throw new Exception("Con la renovación aceptada la lectura no se registró.");
                        }
                    }
                    finally
                    {
                        SesionOperador.RenovadorSesionServidor = renovadorPrevio;
                        SesionOperador.CerradorSesionServidor = cerradorPrevio;
                        SesionOperador.IntervaloRenovacionServidor = intervaloPrevio;
                    }
                });

                Ejecutar(resultados, "Permisos: recepción y admin tienen RegistrarAsistenciaManual; rol desconocido no", () =>
                {
                    if (!Autorizacion.TienePermiso(RolOperador.Recepcion, PermisoOperacion.RegistrarAsistenciaManual) ||
                        !Autorizacion.TienePermiso(RolOperador.Admin, PermisoOperacion.RegistrarAsistenciaManual) ||
                        Autorizacion.TienePermiso("invitado", PermisoOperacion.RegistrarAsistenciaManual))
                        throw new Exception("Matriz de permisos incorrecta para RegistrarAsistenciaManual.");
                });

                Ejecutar(resultados, "Validación: ID inválido y motivo manual corto se rechazan antes del repositorio", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        AssertLanza<ArgumentOutOfRangeException>(() => svc.RegistrarPorHuella(0));
                        AssertLanza<ArgumentOutOfRangeException>(() => svc.RegistrarManual(-1, "Lector sin respuesta"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarManual(10, null));
                        AssertLanza<ArgumentException>(() => svc.RegistrarManual(10, "  ok \n "));
                    }
                    if (repo.Llamadas != 0) throw new Exception("El repositorio fue invocado con datos inválidos.");
                });

                Ejecutar(resultados, "Solicitud: huella usa origen HUELLA y la ventana en segundos; manual pasa operador y motivo saneado", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso
                    {
                        Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), new DateTime(2026, 7, 5)), Origen = s.Origen, AsistenciaRegistrada = true }
                    };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        ResultadoAcceso r1 = svc.RegistrarPorHuella(10);
                        if (repo.Ultima.Origen != OrigenAsistencia.Huella || repo.Ultima.VentanaSegundos != 300 || repo.Ultima.IdMiembro != 10 || repo.Ultima.Motivo != null || repo.Ultima.Operador.Id != 2L)
                            throw new Exception("Solicitud de huella incorrecta.");
                        if (!r1.Decision.PuedeAdmitir) throw new Exception("Resultado de huella perdido.");

                        svc.RegistrarManual(11, "  Lector\tsin   respuesta  ");
                        if (repo.Ultima.Origen != OrigenAsistencia.Manual || repo.Ultima.Motivo != "Lector sin respuesta" || repo.Ultima.Operador.Usuario != "recep.mem")
                            throw new Exception("Solicitud manual incorrecta: " + repo.Ultima.Motivo);
                    }
                });

                Ejecutar(resultados, "SQL caído (repositorio lanza): huella y manual devuelven DatosNoDisponibles sin excepción", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new InvalidOperationException("Timeout expired. The timeout period elapsed prior to obtaining a connection."); } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        ResultadoAcceso h = svc.RegistrarPorHuella(10);
                        ResultadoAcceso m = svc.RegistrarManual(10, "Lector sin respuesta");
                        foreach (ResultadoAcceso r in new[] { h, m })
                        {
                            if (r.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || r.Decision.PuedeAdmitir || r.AsistenciaRegistrada || r.AsistenciaId.HasValue)
                                throw new Exception("Un fallo de datos no produjo DatosNoDisponibles cerrado.");
                        }
                        if (h.Origen != OrigenAsistencia.Huella || m.Origen != OrigenAsistencia.Manual || h.Decision.IdMiembro != 10)
                            throw new Exception("Origen o socio perdidos en DatosNoDisponibles.");
                    }
                });

                Ejecutar(resultados, "SQL caído (conexión real a servidor inaccesible): Asistencia_conexion devuelve DatosNoDisponibles", () =>
                {
                    ServicioAsistencia svc = new ServicioAsistencia(new Asistencia_conexion(ConnSqlCaido), TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        ResultadoAcceso h = svc.RegistrarPorHuella(10);
                        ResultadoAcceso m = svc.RegistrarManual(10, "Lector sin respuesta");
                        if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles)
                            throw new Exception("Se esperaba DatosNoDisponibles: " + h.Decision.Estado + "/" + m.Decision.Estado);
                        if (h.Decision.PuedeAdmitir || m.Decision.PuedeAdmitir || string.IsNullOrWhiteSpace(h.Decision.DetalleTecnico))
                            throw new Exception("SQL caído admitió o perdió el detalle técnico.");
                    }
                });

                Ejecutar(resultados, "SQL caído durante la revalidación del operador: DatosNoDisponibles (falla cerrado)", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => { throw new InvalidOperationException("SQL no disponible al revalidar operador"); });
                    try
                    {
                        RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                        ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                        using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                        {
                            ResultadoAcceso h = svc.RegistrarPorHuella(10);
                            ResultadoAcceso m = svc.RegistrarManual(10, "Lector sin respuesta");
                            if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || repo.Llamadas != 0)
                                throw new Exception("La caída al revalidar operador no falló cerrado.");
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        // ------------------------------------------------------------------
        // Pruebas SQL en vivo
        // ------------------------------------------------------------------

        private static Action<SqlConnection> CrearImpersonacion(string usuarioRuntime)
        {
            if (string.IsNullOrWhiteSpace(usuarioRuntime))
            {
                return null;
            }

            string escapado = usuarioRuntime.Replace("'", "''");
            return conn =>
            {
                using (SqlCommand cmd = conn.CreateCommand())
                {
                    cmd.CommandText = "EXECUTE AS USER = N'" + escapado + "';";
                    cmd.ExecuteNonQuery();
                }
            };
        }

        // Repositorio de las pruebas SQL: el guardado del rechazo por huella (#59) corre en línea, así que al volver
        // RegistrarPorHuella la fila ya existe y las comprobaciones son deterministas (sin esperas ni sondeos).
        private static Asistencia_conexion CrearRepoRuntime(string runtimeCs, string impersonarUsuario)
        {
            Asistencia_conexion repo = new Asistencia_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario));
            repo.PlanificadorRechazoHuella = tarea => tarea();
            return repo;
        }

        private static ServicioAsistencia CrearServicioRuntime(string runtimeCs, string impersonarUsuario, TimeSpan ventana)
        {
            return new ServicioAsistencia(CrearRepoRuntime(runtimeCs, impersonarUsuario), ventana);
        }

        public static List<AsistenciaTestResultado> EjecutarPruebasSqlEnVivo(
            string adminCs,
            string runtimeCs,
            string impersonarUsuario,
            long adminOperadorId,
            long recepcionOperadorId)
        {
            List<AsistenciaTestResultado> resultados = new List<AsistenciaTestResultado>();
            DateTime relojUtc = new DateTime(2026, 7, 5, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));

            // Zona del gimnasio fijada por el DBA (dbo.ConfiguracionGimnasio): la misma que usa el puesto de contingencia.
            Ejecutar(adminCs, "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'" + ZonaDelServidor(adminCs).Id.Replace("'", "''") + "';");
            // Sesiones emitidas por el servidor (migración 006): la identidad de la contingencia sale del token, no del Id.
            Operadores_conexion operadoresSql = new Operadores_conexion(adminCs);
            byte[] tokenAdmin = operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST");
            byte[] tokenRecep = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
            if (tokenAdmin == null || tokenAdmin.Length != 32 || tokenRecep == null || tokenRecep.Length != 32)
                throw new Exception("usp_SesionOperador_Abrir no devolvió tokens de 32 bytes.");
            OperadorAutenticado opAdmin = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokenAdmin);
            OperadorAutenticado opRecep = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tokenRecep);

            // Puesto A: recepción con el login restringido (o EXECUTE AS USER sobre rl_GymAppRuntime en LocalDB).
            ServicioAsistencia puestoA = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
            // Carga de contingencia: exige ZonaHorariaGimnasio; se usa la zona que coincide con la hora local del servidor.
            ServicioAsistencia puestoCont = new ServicioAsistencia(CrearRepoRuntime(runtimeCs, impersonarUsuario), TimeSpan.FromMinutes(5), ZonaDelServidor(adminCs));

            try
            {
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL: la regla cubre activo, vence hoy, sin plan (también con fechaFin residual), inicio futuro y socio inexistente con datos vivos", () =>
                    {
                        var casos = new[]
                        {
                            new { Nombre = "Socio Vigente", Esperado = EstadoDecisionAcceso.Admitir },
                            new { Nombre = "Socio Vence Hoy", Esperado = EstadoDecisionAcceso.Admitir },
                            new { Nombre = "Socio Sin Plan", Esperado = EstadoDecisionAcceso.SinPlan },
                            new { Nombre = "Socio Sin Plan Con Fecha", Esperado = EstadoDecisionAcceso.SinPlan },
                            new { Nombre = "Socio Futuro", Esperado = EstadoDecisionAcceso.PendienteInicio },
                            new { Nombre = "Socio Vencido Renueva", Esperado = EstadoDecisionAcceso.Vencido }
                        };
                        foreach (var c in casos)
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(IdSocio(adminCs, c.Nombre));
                            if (r.Decision.Estado != c.Esperado)
                                throw new Exception(c.Nombre + ": esperado " + c.Esperado + ", obtenido " + r.Decision.Estado + " (" + r.Decision.Motivo + " " + r.Decision.DetalleTecnico + ")");
                            if (r.AsistenciaRegistrada != (c.Esperado == EstadoDecisionAcceso.Admitir))
                                throw new Exception(c.Nombre + ": registro de asistencia inconsistente con la decisión.");
                        }
                        long maxId = Escalar(adminCs, "SELECT ISNULL(MAX(id), 0) FROM dbo.Miembros;");
                        ResultadoAcceso inexistente = puestoA.RegistrarPorHuella(maxId + 1000);
                        if (inexistente.Decision.Estado != EstadoDecisionAcceso.NoEncontrado || inexistente.AsistenciaRegistrada)
                            throw new Exception("Socio inexistente: " + inexistente.Decision.Estado);
                        long noAdmitidos = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias a JOIN dbo.Miembros m ON m.id = a.IdMiembro WHERE m.nombre IN (N'Socio Sin Plan', N'Socio Sin Plan Con Fecha', N'Socio Futuro', N'Socio Vencido Renueva');");
                        if (noAdmitidos != 0) throw new Exception("Se registró asistencia de socios no admitidos: " + noAdmitidos);
                    });

                    Ejecutar(resultados, "SQL: acceso admitido queda en dbo.Asistencias con hora del servidor, origen HUELLA y operador", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vigente");
                        long filas = ContarAsistencias(adminCs, id);
                        if (filas != 1) throw new Exception("Se esperaba 1 entrada de Socio Vigente, hay " + filas);
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand(@"
                                SELECT Origen, OperadorId, NombreSocioHistorico,
                                       ABS(DATEDIFF(SECOND, FechaHora, SYSDATETIME())) AS DifLocal,
                                       ABS(DATEDIFF(SECOND, FechaUtc, SYSUTCDATETIME())) AS DifUtc
                                FROM dbo.Asistencias WHERE IdMiembro = @Id;", conn))
                            {
                                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                                using (SqlDataReader rd = cmd.ExecuteReader())
                                {
                                    rd.Read();
                                    if (rd.GetString(0) != OrigenAsistencia.Huella || rd.IsDBNull(1) || rd.GetInt64(1) != recepcionOperadorId || rd.GetString(2) != "Socio Vigente")
                                        throw new Exception("Origen, operador o nombre histórico incorrectos.");
                                    // El reloj del cliente está fijado en 2026-07-05 16:00 UTC: si la hora viniera del cliente la diferencia sería enorme.
                                    if (rd.GetInt32(3) > 120 || rd.GetInt32(4) > 120)
                                        throw new Exception("FechaHora/FechaUtc no corresponden a la hora del servidor (dif " + rd.GetInt32(3) + "s/" + rd.GetInt32(4) + "s).");
                                }
                            }
                        }
                    });

                    Ejecutar(resultados, "SQL: lectura repetida dentro de la ventana de 5 minutos no crea otra entrada", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vigente");
                        long existente = Escalar(adminCs, "SELECT MAX(id) FROM dbo.Asistencias WHERE IdMiembro = " + id + ";");
                        for (int i = 0; i < 3; i++)
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                            if (!r.Decision.PuedeAdmitir || r.AsistenciaRegistrada || !r.YaRegistradaEnVentana || r.AsistenciaId != existente || !r.FechaHoraServidor.HasValue)
                                throw new Exception("La lectura repetida no se reconoció como duplicada (iteración " + i + ").");
                        }
                        // Otro puesto con su propio servicio también respeta la ventana (garantía en servidor, no en la UI).
                        ServicioAsistencia puestoB = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                        ResultadoAcceso rb = puestoB.RegistrarPorHuella(id);
                        if (rb.AsistenciaRegistrada || !rb.YaRegistradaEnVentana)
                            throw new Exception("Un segundo puesto duplicó la entrada dentro de la ventana.");
                        if (ContarAsistencias(adminCs, id) != 1) throw new Exception("Se multiplicaron entradas dentro de la ventana.");
                    });

                    Ejecutar(resultados, "SQL: pasada la ventana (entrada previa con más de 5 minutos) se registra una nueva entrada", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vigente");
                        Ejecutar(adminCs, "UPDATE dbo.Asistencias SET FechaUtc = DATEADD(MINUTE, -6, FechaUtc), FechaHora = DATEADD(MINUTE, -6, FechaHora) WHERE IdMiembro = " + id + ";");
                        ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                        if (!r.AsistenciaRegistrada || r.YaRegistradaEnVentana)
                            throw new Exception("Tras la ventana no se registró una nueva entrada.");
                        if (ContarAsistencias(adminCs, id) != 2) throw new Exception("Se esperaban 2 entradas tras la ventana.");
                    });

                    Ejecutar(resultados, "SQL: ventana configurable (1 minuto) respeta el valor configurado", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vence Hoy");
                        ServicioAsistencia corto = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(1));
                        Ejecutar(adminCs, "UPDATE dbo.Asistencias SET FechaUtc = DATEADD(SECOND, -90, FechaUtc) WHERE IdMiembro = " + id + ";");
                        // Entrada de hace 90 s: dentro de la ventana de 5 min (duplicada) pero fuera de la de 1 min (nueva).
                        ResultadoAcceso conLarga = puestoA.RegistrarPorHuella(id);
                        ResultadoAcceso conCorta = corto.RegistrarPorHuella(id);
                        if (conLarga.AsistenciaRegistrada || !conLarga.YaRegistradaEnVentana || !conCorta.AsistenciaRegistrada || ContarAsistencias(adminCs, id) != 2)
                            throw new Exception("La ventana configurada no se aplicó (larga=" + conLarga.AsistenciaRegistrada + ", corta=" + conCorta.AsistenciaRegistrada + ").");
                    });

                    for (int ronda = 1; ronda <= 3; ronda++)
                    {
                        int r0 = ronda;
                        Ejecutar(resultados, "SQL: " + 8 + " lecturas concurrentes del mismo socio desde conexiones distintas crean exactamente 1 entrada (ronda " + r0 + ")", () =>
                        {
                            long id = IdSocio(adminCs, "Socio Concurrente " + r0);
                            const int hilos = 8;
                            ResultadoAcceso[] res = new ResultadoAcceso[hilos];
                            Exception[] errores = new Exception[hilos];
                            using (Barrier barrera = new Barrier(hilos))
                            {
                                Thread[] ts = new Thread[hilos];
                                for (int i = 0; i < hilos; i++)
                                {
                                    int k = i;
                                    ts[k] = new Thread(() =>
                                    {
                                        try
                                        {
                                            ServicioAsistencia puesto = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                                            barrera.SignalAndWait();
                                            res[k] = puesto.RegistrarPorHuella(id);
                                        }
                                        catch (Exception ex) { errores[k] = ex; }
                                    });
                                    ts[k].Start();
                                }
                                foreach (Thread t in ts) t.Join();
                            }
                            Exception err = errores.FirstOrDefault(e => e != null);
                            if (err != null) throw new Exception("Excepción concurrente: " + err.GetType().Name + ": " + err.Message);
                            if (res.Any(x => x == null || x.Decision.Estado != EstadoDecisionAcceso.Admitir))
                                throw new Exception("Alguna lectura concurrente no admitió: " + string.Join(",", res.Select(x => x == null ? "null" : x.Decision.Estado + ":" + x.Decision.DetalleTecnico)));
                            int registradas = res.Count(x => x.AsistenciaRegistrada);
                            int duplicadas = res.Count(x => x.YaRegistradaEnVentana);
                            long filas = ContarAsistencias(adminCs, id);
                            if (registradas != 1 || duplicadas != hilos - 1 || filas != 1)
                                throw new Exception("Concurrencia: registradas=" + registradas + ", duplicadas=" + duplicadas + ", filas=" + filas);
                            if (res.Select(x => x.AsistenciaId).Distinct().Count() != 1)
                                throw new Exception("Las lecturas concurrentes no apuntan a la misma entrada.");
                        });
                    }

                    Ejecutar(resultados, "SQL: renovación desde otro puesto (otra conexión) se refleja al instante sin caché", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vencido Renueva");
                        ResultadoAcceso antes = puestoA.RegistrarPorHuella(id);
                        if (antes.Decision.Estado != EstadoDecisionAcceso.Vencido || antes.AsistenciaRegistrada)
                            throw new Exception("Antes de renovar se esperaba Vencido: " + antes.Decision.Estado);

                        // Puesto B (caja, conexión de administración): cobra la renovación real por Miembro_Conexion.
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                            ResultadoRegistroPago pago = CobrarConResumen(new Miembro_Conexion(adminCs), id, idPlan, DateTime.Now);
                            if (!pago.Exitoso) throw new Exception("La renovación en el puesto B falló: " + pago.MotivoFallo);
                        }

                        ResultadoAcceso despues = puestoA.RegistrarPorHuella(id);
                        if (despues.Decision.Estado != EstadoDecisionAcceso.Admitir || !despues.AsistenciaRegistrada)
                            throw new Exception("Tras renovar en otro puesto se esperaba Admitir y entrada: " + despues.Decision.Estado + " " + despues.Decision.Motivo);
                    });

                    Ejecutar(resultados, "SQL: baja desde otro puesto se refleja al instante (NoEncontrado) y conserva el historial", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Baja");
                        ResultadoAcceso antes = puestoA.RegistrarPorHuella(id);
                        if (!antes.AsistenciaRegistrada) throw new Exception("Antes de la baja se esperaba entrada registrada: " + antes.Decision.Estado);
                        long idAsistencia = antes.AsistenciaId.Value;

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!new Miembro_Conexion(adminCs).EliminarUsuario(id))
                                throw new Exception("La baja en el puesto B no eliminó al socio.");
                        }

                        ResultadoAcceso despues = puestoA.RegistrarPorHuella(id);
                        if (despues.Decision.Estado != EstadoDecisionAcceso.NoEncontrado || despues.AsistenciaRegistrada || despues.YaRegistradaEnVentana)
                            throw new Exception("Tras la baja se esperaba NoEncontrado sin entrada: " + despues.Decision.Estado);

                        long conservada = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE id = " + idAsistencia + " AND IdMiembro IS NULL AND NombreSocioHistorico = N'Socio Baja';");
                        if (conservada != 1) throw new Exception("La baja no conservó la entrada histórica con IdMiembro NULL.");
                    });

                    Ejecutar(resultados, "SQL: entrada manual con login restringido registra origen MANUAL, operador, motivo y auditoría atómica", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Manual");
                        ResultadoAcceso r = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción");
                        if (!r.Decision.PuedeAdmitir || !r.AsistenciaRegistrada || r.Origen != OrigenAsistencia.Manual)
                            throw new Exception("Manual no registró: " + r.Decision.Estado + " " + r.Decision.DetalleTecnico);
                        long fila = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE id = " + r.AsistenciaId.Value +
                            " AND Origen = N'MANUAL' AND OperadorId = " + recepcionOperadorId + " AND OperadorUsuario = N'recep.sql.asis' AND Motivo = N'Lector sin respuesta en recepción';");
                        long audit = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_MANUAL' AND categoria = N'ACCESO' AND entidad = N'Asistencia' AND entidadId = " + r.AsistenciaId.Value +
                            " AND operadorId = " + recepcionOperadorId + " AND operadorRol = N'recepcion' AND resultado = N'EXITOSO' AND detalle LIKE N'%Resultado=REGISTRADA%' AND motivo = N'Lector sin respuesta en recepción';");
                        if (fila != 1 || audit != 1) throw new Exception("Fila manual=" + fila + ", auditoría=" + audit);

                        ResultadoAcceso repetida = puestoA.RegistrarManual(id, "Segundo intento manual");
                        if (repetida.AsistenciaRegistrada || !repetida.YaRegistradaEnVentana || ContarAsistencias(adminCs, id) != 1)
                            throw new Exception("La entrada manual repetida dentro de la ventana duplicó la asistencia.");
                        long auditDup = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_MANUAL' AND detalle LIKE N'%SocioId=" + id + ";%DUPLICADA_EN_VENTANA%';");
                        if (auditDup != 1) throw new Exception("El intento manual duplicado no quedó auditado.");
                    });

                    Ejecutar(resultados, "SQL: entrada manual de socio vencido usa la misma decisión, no registra y audita DENEGADO", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Manual Vencido");
                        ResultadoAcceso r = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción");
                        if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada || ContarAsistencias(adminCs, id) != 0)
                            throw new Exception("Manual de vencido: " + r.Decision.Estado + ", registrada=" + r.AsistenciaRegistrada);
                        long audit = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_MANUAL' AND resultado = N'DENEGADO' AND entidadId IS NULL AND detalle LIKE N'%SocioId=" + id + ";%Decision=Vencido%NO_ADMITIDO%';");
                        if (audit != 1) throw new Exception("No se auditó el intento manual denegado.");
                    });

                    Ejecutar(resultados, "SQL: rechazo por huella de socio identificado se guarda una sola vez por socio y motivo dentro de la ventana (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Dedup");
                        string filtro = "operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido'";
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";") != 0)
                            throw new Exception("El socio de la prueba no debía tener rechazos previos.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") != 1)
                            throw new Exception("Falta el índice filtrado IX_AuditoriaOperaciones_RechazoHuella (la migración 009 no se aplicó a la base de la prueba).");
                        for (int i = 0; i < 3; i++)
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                            if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                                throw new Exception("La decisión cambió al guardar el rechazo: " + r.Decision.Estado);
                        }
                        long exactas = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro +
                            " AND categoria = N'ACCESO' AND entidad = N'Socio' AND resultado = N'DENEGADO' AND operadorId = " + recepcionOperadorId +
                            " AND operadorRol = N'recepcion' AND detalle LIKE N'%SocioId=" + id + ";%Decision=Vencido%NO_ADMITIDO%'" +
                            " AND ABS(DATEDIFF(SECOND, fechaUtc, SYSUTCDATETIME())) < 120;");
                        long total = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";");
                        if (total != 1 || exactas != 1)
                            throw new Exception("Tres lecturas seguidas debían dejar 1 registro con socio, operador y hora del servidor (total=" + total + ", exactas=" + exactas + ").");

                        // Fuera de la ventana vuelve a guardarse: se envejece el registro previo (solo en esta prueba, como admin).
                        Ejecutar(adminCs, "UPDATE dbo.AuditoriaOperaciones SET fechaUtc = DATEADD(SECOND, -120, fechaUtc) WHERE " + filtro + ";");
                        puestoA.RegistrarPorHuella(id);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";") != 2)
                            throw new Exception("Pasada la ventana debía guardarse un segundo rechazo.");

                        // Un socio admitido o inexistente no genera este registro.
                        long vigente = IdSocio(adminCs, "Socio Vigente");
                        puestoA.RegistrarPorHuella(vigente);
                        long inexistente = Escalar(adminCs, "SELECT ISNULL(MAX(id), 0) + 1000 FROM dbo.Miembros;");
                        puestoA.RegistrarPorHuella(inexistente);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId IN (" + vigente + ", " + inexistente + ");") != 0)
                            throw new Exception("Admitidos e inexistentes no deben guardarse como rechazo por huella.");

                        // Un rechazo manual del socio vencido no cuenta como rechazo por huella.
                        long manualVencido = IdSocio(adminCs, "Socio Manual Vencido");
                        puestoA.RegistrarManual(manualVencido, "Lector sin respuesta en recepción");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + manualVencido + ";") != 0)
                            throw new Exception("Un rechazo manual no debe guardarse como rechazo por huella.");
                    });

                    Ejecutar(resultados, "SQL: el mismo socio con otro motivo dentro de la ventana deja otro registro y la repetición no añade un tercero (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Motivos");
                        string baseFiltro = "operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id;
                        try
                        {
                            puestoA.RegistrarPorHuella(id);                      // Vencido
                            Ejecutar(adminCs, "UPDATE dbo.Miembros SET idMembresia = NULL, fechaInicio = NULL, fechaFin = NULL, estado = N'Sin Membresía' WHERE id = " + id + ";");
                            ResultadoAcceso sinPlan = puestoA.RegistrarPorHuella(id);   // SinPlan, dentro de la misma ventana
                            if (sinPlan.Decision.Estado != EstadoDecisionAcceso.SinPlan)
                                throw new Exception("Se esperaba SinPlan tras quitar el plan: " + sinPlan.Decision.Estado);
                            puestoA.RegistrarPorHuella(id);                      // repetición: sin tercer registro
                            puestoA.RegistrarPorHuella(id);
                            long vencido = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + baseFiltro + " AND motivo = N'Vencido';");
                            long sinPlanFilas = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + baseFiltro + " AND motivo = N'SinPlan';");
                            long total = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + baseFiltro + ";");
                            if (vencido != 1 || sinPlanFilas != 1 || total != 2)
                                throw new Exception("Se esperaba 1 Vencido + 1 SinPlan (vencido=" + vencido + ", sinPlan=" + sinPlanFilas + ", total=" + total + ").");
                        }
                        finally
                        {
                            Ejecutar(adminCs, "UPDATE dbo.Miembros SET idMembresia = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base'), " +
                                "fechaInicio = DATEADD(DAY, -40, CAST(SYSDATETIME() AS DATE)), fechaFin = DATEADD(DAY, -10, CAST(SYSDATETIME() AS DATE)), estado = N'Activo' WHERE id = " + id + ";");
                        }
                    });

                    Ejecutar(resultados, "SQL: PendienteInicio se guarda; si guardar el rechazo falla (DENY INSERT) la decisión se mantiene y se intentó el insert (#59)", () =>
                    {
                        long futuro = IdSocio(adminCs, "Socio Rechazo Futuro");
                        ResultadoAcceso f = puestoA.RegistrarPorHuella(futuro);
                        if (f.Decision.Estado != EstadoDecisionAcceso.PendienteInicio || f.AsistenciaRegistrada)
                            throw new Exception("Se esperaba PendienteInicio sin entrada: " + f.Decision.Estado);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + futuro + " AND motivo = N'PendienteInicio' AND resultado = N'DENEGADO';") != 1)
                            throw new Exception("El rechazo PendienteInicio no quedó guardado.");

                        long id = IdSocio(adminCs, "Socio Rechazo Auditoria");
                        string principal = string.IsNullOrWhiteSpace(impersonarUsuario) ? null : impersonarUsuario;
                        if (principal == null)
                        {
                            using (SqlConnection c = new SqlConnection(runtimeCs))
                            {
                                c.Open();
                                using (SqlCommand cmd = new SqlCommand("SELECT USER_NAME();", c)) principal = (string)cmd.ExecuteScalar();
                            }
                        }
                        string q = "[" + principal.Replace("]", "]]") + "]";
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + ";";
                        long antes = Escalar(adminCs, cuenta);
                        Ejecutar(adminCs, "DENY INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        try
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                            if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                                throw new Exception("Con la auditoría bloqueada la decisión debía mantenerse: " + r.Decision.Estado);
                        }
                        finally
                        {
                            Ejecutar(adminCs, "REVOKE INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        }
                        if (Escalar(adminCs, cuenta) != antes)
                            throw new Exception("Con DENY INSERT no debía quedar ninguna fila nueva.");

                        // Restablecido el permiso, la misma lectura sí guarda el rechazo: el intento anterior sí se hizo y falló.
                        puestoA.RegistrarPorHuella(id);
                        if (Escalar(adminCs, cuenta) != antes + 1)
                            throw new Exception("Con el permiso restablecido el rechazo debía guardarse.");
                    });

                    Ejecutar(resultados, "SQL: el rechazo por huella no retrasa la decisión: con la escritura retenida el resultado ya volvió sin fila y, al soltarla, queda exactamente 1 (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Retenido");
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido';";
                        List<Action> retenidas = new List<Action>();
                        Asistencia_conexion repoRetenido = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repoRetenido.PlanificadorRechazoHuella = tarea => retenidas.Add(tarea);   // encola sin ejecutar: la escritura queda retenida
                        ServicioAsistencia retenido = new ServicioAsistencia(repoRetenido, TimeSpan.FromMinutes(5));

                        ResultadoAcceso r = retenido.RegistrarPorHuella(id);
                        if (r == null || r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                            throw new Exception("La decisión debía volver Vencido sin entrada aunque la escritura siga retenida.");
                        if (retenidas.Count != 1)
                            throw new Exception("Se esperaba una escritura de rechazo retenida, hay " + retenidas.Count);
                        if (Escalar(adminCs, cuenta) != 0)
                            throw new Exception("Con la escritura retenida aún no debía existir la fila: el resultado no espera a la auditoría.");

                        // Segunda lectura mientras la primera sigue retenida (otro puesto): tampoco espera ni escribe todavía.
                        ResultadoAcceso r2 = retenido.RegistrarPorHuella(id);
                        if (r2.Decision.Estado != EstadoDecisionAcceso.Vencido || retenidas.Count != 2 || Escalar(adminCs, cuenta) != 0)
                            throw new Exception("La segunda lectura debía volver con ambas escrituras retenidas y sin fila (retenidas=" + retenidas.Count + ").");

                        foreach (Action tarea in retenidas) tarea();   // se sueltan las dos escrituras
                        long filas = Escalar(adminCs, cuenta);
                        if (filas != 1)
                            throw new Exception("Al soltar las dos escrituras la deduplicación debía dejar 1 fila, hay " + filas);
                    });

                    Ejecutar(resultados, "SQL: con el planificador por defecto (Task.Run) la escritura se completa en segundo plano y un planificador que falla no altera la decisión (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Planificador");
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido';";
                        Asistencia_conexion repoTarea = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        Task ultima = null;
                        repoTarea.PlanificadorRechazoHuella = tarea => { ultima = Task.Run(tarea); };   // el mismo Task.Run del valor por defecto, pero se conserva para esperarlo
                        ResultadoAcceso r = new ServicioAsistencia(repoTarea, TimeSpan.FromMinutes(5)).RegistrarPorHuella(id);
                        if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                            throw new Exception("La decisión cambió con la escritura en segundo plano: " + r.Decision.Estado);
                        if (ultima == null) throw new Exception("No se lanzó la escritura en segundo plano.");
                        ultima.Wait();
                        if (Escalar(adminCs, cuenta) != 1)
                            throw new Exception("Terminada la tarea de fondo debía existir 1 fila.");

                        long idFalla = IdSocio(adminCs, "Socio Rechazo Planificador Falla");
                        Asistencia_conexion repoFalla = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repoFalla.PlanificadorRechazoHuella = tarea => { throw new InvalidOperationException("planificador roto"); };
                        ResultadoAcceso rf = new ServicioAsistencia(repoFalla, TimeSpan.FromMinutes(5)).RegistrarPorHuella(idFalla);
                        if (rf.Decision.Estado != EstadoDecisionAcceso.Vencido || rf.AsistenciaRegistrada)
                            throw new Exception("Un planificador que falla no debía alterar la decisión: " + rf.Decision.Estado);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + idFalla + ";") != 0)
                            throw new Exception("Sin escritura lanzada no debía haber fila.");
                    });

                    Ejecutar(resultados, "SQL: 8 lecturas concurrentes por huella del mismo socio vencido, desde conexiones distintas, guardan exactamente 1 rechazo (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Concurrente");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") != 1)
                            throw new Exception("Falta el índice filtrado IX_AuditoriaOperaciones_RechazoHuella (la migración 009 no se aplicó a la base de la prueba).");
                        const int hilos = 8;
                        ResultadoAcceso[] res = new ResultadoAcceso[hilos];
                        Exception[] errores = new Exception[hilos];
                        using (Barrier barrera = new Barrier(hilos))
                        {
                            Thread[] ts = new Thread[hilos];
                            for (int i = 0; i < hilos; i++)
                            {
                                int k = i;
                                ts[k] = new Thread(() =>
                                {
                                    try
                                    {
                                        ServicioAsistencia puesto = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                                        barrera.SignalAndWait();
                                        res[k] = puesto.RegistrarPorHuella(id);
                                    }
                                    catch (Exception ex) { errores[k] = ex; }
                                });
                                ts[k].Start();
                            }
                            foreach (Thread t in ts) t.Join();
                        }
                        Exception err = errores.FirstOrDefault(e => e != null);
                        if (err != null) throw new Exception("Excepción concurrente: " + err.GetType().Name + ": " + err.Message);
                        if (res.Any(x => x == null || x.Decision.Estado != EstadoDecisionAcceso.Vencido || x.AsistenciaRegistrada))
                            throw new Exception("Alguna lectura concurrente no devolvió Vencido sin entrada.");
                        long filas = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido';");
                        if (filas != 1) throw new Exception("Las lecturas concurrentes debían dejar 1 rechazo, hay " + filas);
                    });

                    Ejecutar(resultados, "SQL: si la auditoría falla, la entrada manual se revierte completa y el resultado es DatosNoDisponibles", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Atomicidad");
                        string principal = string.IsNullOrWhiteSpace(impersonarUsuario) ? null : impersonarUsuario;
                        if (principal == null)
                        {
                            using (SqlConnection c = new SqlConnection(runtimeCs))
                            {
                                c.Open();
                                using (SqlCommand cmd = new SqlCommand("SELECT USER_NAME();", c)) principal = (string)cmd.ExecuteScalar();
                            }
                        }
                        string q = "[" + principal.Replace("]", "]]") + "]";
                        Ejecutar(adminCs, "DENY INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        try
                        {
                            ResultadoAcceso r = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción");
                            if (r.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || r.AsistenciaRegistrada)
                                throw new Exception("Con la auditoría bloqueada se esperaba DatosNoDisponibles: " + r.Decision.Estado);
                        }
                        finally
                        {
                            Ejecutar(adminCs, "REVOKE INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        }
                        if (ContarAsistencias(adminCs, id) != 0)
                            throw new Exception("La entrada manual quedó persistida sin su auditoría.");
                    });
                }

                Ejecutar(resultados, "SQL: el día de la regla lo define ZonaHorariaGimnasio cuando difiere del servidor", () =>
                {
                  using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                  {
                    DateTime utcServidor;
                    DateTime hoyServidor;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSUTCDATETIME(), CAST(SYSDATETIME() AS DATE);", conn))
                        using (SqlDataReader rd = cmd.ExecuteReader())
                        {
                            rd.Read();
                            utcServidor = DateTime.SpecifyKind(rd.GetDateTime(0), DateTimeKind.Utc);
                            hoyServidor = rd.GetDateTime(1);
                        }
                    }
                    // Margen de 15 min para que la fecha local de la zona no cambie durante la prueba.
                    TimeZoneInfo manana = TimeZoneInfo.GetSystemTimeZones().FirstOrDefault(z =>
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor, z).Date == hoyServidor.AddDays(1) &&
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor.AddMinutes(15), z).Date == hoyServidor.AddDays(1));
                    TimeZoneInfo ayer = TimeZoneInfo.GetSystemTimeZones().FirstOrDefault(z =>
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor, z).Date == hoyServidor.AddDays(-1) &&
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor.AddMinutes(15), z).Date == hoyServidor.AddDays(-1));
                    if (manana == null && ayer == null) throw new Exception("No hay zona horaria con otra fecha para la prueba.");

                    string hoySql = hoyServidor.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    string sqlSocio = manana != null
                        ? "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) SELECT N'Socio Zona', N'Activo', '2026-01-01', DATEADD(DAY, -10, '" + hoySql + "'), '" + hoySql + "', (SELECT TOP 1 id FROM dbo.Membresias);"
                        : "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) SELECT N'Socio Zona', N'Activo', '2026-01-01', '" + hoySql + "', DATEADD(DAY, 30, '" + hoySql + "'), (SELECT TOP 1 id FROM dbo.Membresias);";
                    Ejecutar(adminCs, sqlSocio);
                    long id = IdSocio(adminCs, "Socio Zona");

                    TimeZoneInfo zona = manana ?? ayer;
                    EstadoDecisionAcceso esperado = manana != null ? EstadoDecisionAcceso.Vencido : EstadoDecisionAcceso.PendienteInicio;
                    ServicioAsistencia conZona = new ServicioAsistencia(CrearRepoRuntime(runtimeCs, impersonarUsuario), TimeSpan.FromMinutes(5), zona);
                    ResultadoAcceso rz = conZona.RegistrarPorHuella(id);
                    if (rz.Decision.Estado != esperado || rz.AsistenciaRegistrada)
                        throw new Exception("Con zona " + zona.Id + " se esperaba " + esperado + ", obtenido " + rz.Decision.Estado + " " + rz.Decision.Motivo);

                    ResultadoAcceso rs = puestoA.RegistrarPorHuella(id);
                    if (rs.Decision.Estado != EstadoDecisionAcceso.Admitir || !rs.AsistenciaRegistrada)
                        throw new Exception("Sin zona (día del servidor) se esperaba Admitir: " + rs.Decision.Estado);
                  }
                });

                Ejecutar(resultados, "SQL: apertura de la vista con el validador real de operadores (dbo.Operadores) con SQL disponible", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new Operadores_conexion(adminCs).ObtenerPorId(id));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                        {
                            DecisionAcceso d = ServicioAsistencia.ComprobarAperturaVistaAcceso();
                            if (d != null) throw new Exception("Con SQL disponible la apertura devolvió " + d.Estado + ": " + d.DetalleTecnico);
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL: carga de contingencia conserva 09:00 y 10:00 del mismo socio, deduplica por hora declarada y audita", () =>
                {
                    long id = IdSocio(adminCs, "Socio Contingencia");
                    DateTime ahora = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                    }
                    if (ahora.Second >= 45)
                    {
                        // Evitar cruzar de minuto durante la prueba del minuto siguiente.
                        Thread.Sleep(TimeSpan.FromSeconds(61 - ahora.Second));
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                        }
                    }
                    DateTime baseMin = new DateTime(ahora.Year, ahora.Month, ahora.Day, ahora.Hour, ahora.Minute, 0);
                    DateTime ini = baseMin.AddHours(-4), fin = baseMin.AddMinutes(-30);
                    DateTime h1 = baseMin.AddHours(-3), h2 = baseMin.AddHours(-2);

                    using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                    {
                        AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, h1, ini, fin, "Hoja de contingencia 1, línea 1"));
                    }

                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        ResultadoAcceso r1 = puestoCont.RegistrarCargaContingencia(id, h1, ini, fin, "Hoja de contingencia 1, línea 1");
                        ResultadoAcceso r2 = puestoCont.RegistrarCargaContingencia(id, h2, ini, fin, "Hoja de contingencia 1, línea 2");
                        if (!r1.AsistenciaRegistrada || !r2.AsistenciaRegistrada || r1.Origen != OrigenAsistencia.Contingencia)
                            throw new Exception("Las dos entradas reales (con 1 h de diferencia) no se registraron: r1=" + r1.Decision.Estado + "/" + r1.AsistenciaRegistrada + ", r2=" + r2.Decision.Estado + "/" + r2.AsistenciaRegistrada + " " + r2.Decision.DetalleTecnico);

                        ResultadoAcceso r1bis = puestoCont.RegistrarCargaContingencia(id, h1, ini, fin, "Hoja de contingencia 1, línea 1 (repetida)");
                        ResultadoAcceso r1cerca = puestoCont.RegistrarCargaContingencia(id, h1.AddMinutes(3), ini, fin, "Hoja de contingencia 1, línea 9");
                        if (r1bis.AsistenciaRegistrada || !r1bis.YaRegistradaEnVentana || r1bis.AsistenciaId != r1.AsistenciaId || r1cerca.AsistenciaRegistrada || !r1cerca.YaRegistradaEnVentana)
                            throw new Exception("Cargar de nuevo la misma línea (o a 3 min) duplicó la entrada.");

                        // Un minuto de adelanto ya es futuro (comparación al instante exacto, sin tolerancia).
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddMinutes(1), baseMin.AddHours(-1), baseMin.AddMinutes(1), "Hoja con un minuto de adelanto"));
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddMinutes(20), baseMin.AddHours(-1), baseMin.AddMinutes(30), "Hoja con hora futura"));
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddDays(-39), baseMin.AddDays(-40), baseMin.AddDays(-39).AddHours(2), "Hoja demasiado antigua"));
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddHours(-5), ini, fin, "Hora fuera del periodo"));
                    }

                    if (ContarAsistencias(adminCs, id) != 2) throw new Exception("Se esperaban exactamente 2 entradas de contingencia, hay " + ContarAsistencias(adminCs, id));
                    string h1Sql = h1.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture);
                    string h2Sql = h2.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture);
                    long filasHora = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND OperadorId = " + adminOperadorId +
                        " AND FechaHora IN ('" + h1Sql + "', '" + h2Sql + "') AND ABS(DATEDIFF(SECOND, FechaRegistroUtc, SYSUTCDATETIME())) < 300 AND DATEDIFF(MINUTE, FechaUtc, FechaRegistroUtc) >= 25;");
                    if (filasHora != 2) throw new Exception("Las entradas no conservan la hora declarada / la hora de carga (" + filasHora + ").");
                    long auditReg = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND resultado = N'EXITOSO' AND operadorId = " + adminOperadorId + " AND detalle LIKE N'%SocioId=" + id + ";%Resultado=REGISTRADA%HoraDeclarada=%Caida=%';");
                    long auditDup = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND detalle LIKE N'%SocioId=" + id + ";%DUPLICADA_EN_VENTANA%';");
                    long auditH1 = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND detalle LIKE N'%HoraDeclarada=" + h1.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) + "%' AND motivo = N'Hoja de contingencia 1, línea 1';");
                    if (auditReg != 2 || auditDup != 2 || auditH1 != 1)
                        throw new Exception("Auditoría de contingencia: registradas=" + auditReg + ", duplicadas=" + auditDup + ", h1=" + auditH1);
                });

                Ejecutar(resultados, "SQL: contingencia evalúa la regla en la fecha de la hoja (plan vencido después de la entrada)", () =>
                {
                    long id = IdSocio(adminCs, "Socio Vencio Ayer");
                    using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                    {
                        ResultadoAcceso hoy = puestoA.RegistrarPorHuella(id);
                        if (hoy.Decision.Estado != EstadoDecisionAcceso.Vencido) throw new Exception("Hoy debería estar Vencido: " + hoy.Decision.Estado);
                    }
                    DateTime ayer = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(DATEADD(DAY, -1, CAST(SYSDATETIME() AS DATE)) AS DATETIME);", conn)) ayer = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, ayer.AddHours(10), ayer.AddHours(8), ayer.AddHours(12), "Hoja de contingencia 2, línea 1");
                        if (r.Decision.Estado != EstadoDecisionAcceso.Admitir || !r.AsistenciaRegistrada)
                            throw new Exception("La entrada de ayer (plan vigente ayer) no se aceptó: " + r.Decision.Estado + " " + r.Decision.Motivo + " " + r.Decision.DetalleTecnico);
                    }
                });

                Ejecutar(resultados, "SQL: tras renovar, una entrada en papel cubierta por el plan anterior se acepta por el historial de pagos", () =>
                {
                    long id = IdSocio(adminCs, "Socio Historial");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        // Plan anterior pagado hace 40 días (vigente hasta hace ~10 días) y renovación hoy (ya vencido: reinicia hoy).
                        if (!CobrarConResumen(caja, id, idPlan, hoy.AddDays(-40).AddHours(10)).Exitoso ||
                            !CobrarConResumen(caja, id, idPlan, hoy.AddHours(9)).Exitoso)
                            throw new Exception("No se pudieron registrar los pagos del escenario.");

                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                        {
                            ResultadoAcceso hoyHuella = puestoA.RegistrarPorHuella(id);
                            if (!hoyHuella.Decision.PuedeAdmitir) throw new Exception("Tras renovar hoy debería admitir: " + hoyHuella.Decision.Estado);
                        }
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia 3, línea 1");
                        if (r.Decision.Estado != EstadoDecisionAcceso.Admitir || !r.AsistenciaRegistrada || r.RequiereRevision || !r.Decision.Motivo.Contains("historial de pagos"))
                            throw new Exception("La entrada cubierta por el plan anterior no se aceptó por historial: " + r.Decision.Estado + " " + r.Decision.Motivo + " " + r.Decision.DetalleTecnico + " revisar=" + r.RequiereRevision);
                    }
                    long fila = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 0;");
                    if (fila != 1) throw new Exception("No quedó la entrada histórica sin revisión (" + fila + ").");
                });

                Ejecutar(resultados, "SQL: sin historial que confirme la vigencia, la entrada en papel se registra «a revisar» y se audita (no se pierde)", () =>
                {
                    long id = IdSocio(adminCs, "Socio Sin Historial");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        // Plan anterior asignado sin pago (alta/edición) y renovación hoy: el plan actual empieza hoy.
                        if (!CobrarConResumen(new Miembro_Conexion(adminCs), id, idPlan, hoy.AddHours(9)).Exitoso)
                            throw new Exception("No se pudo registrar la renovación del escenario.");
                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia 3, línea 2");
                        if (!r.AsistenciaRegistrada || !r.RequiereRevision || r.Decision.PuedeAdmitir)
                            throw new Exception("Se esperaba entrada registrada «a revisar»: registrada=" + r.AsistenciaRegistrada + ", revisar=" + r.RequiereRevision + ", " + r.Decision.Estado + " " + r.Decision.DetalleTecnico);
                        if (PresentacionCargaHistorica.Describir(r).Titulo != "Entrada histórica registrada (a revisar)")
                            throw new Exception("La presentación no indica «a revisar».");
                    }
                    long fila = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 1;");
                    long audit = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND detalle LIKE N'%SocioId=" + id + ";%Decision=PendienteInicio%Resultado=REGISTRADA%Revision=A_REVISAR%';");
                    if (fila != 1 || audit != 1) throw new Exception("Fila a revisar=" + fila + ", auditoría=" + audit);
                });

                Ejecutar(resultados, "SQL (#39): Id de un admin con la sesión de servidor de recepción se rechaza (50097) y no deja filas ni auditoría", () =>
                {
                    long id = IdSocio(adminCs, "Socio Identidad");
                    DateTime ahora = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                    }
                    DateTime h = new DateTime(ahora.Year, ahora.Month, ahora.Day, ahora.Hour, ahora.Minute, 0).AddHours(-2);
                    long auditAntes = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA';");

                    // El puesto declara ser el admin (Id y rol), pero la sesión del servidor es la de recepción.
                    OperadorAutenticado suplantado = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokenRecep);
                    OperadorAutenticado sinSesion = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc);
                    foreach (OperadorAutenticado op in new[] { suplantado, sinSesion })
                    {
                        using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, h, h.AddHours(-1), h.AddHours(1), "Hoja de contingencia 9, línea 1"));
                        }
                    }
                    if (ContarAsistencias(adminCs, id) != 0) throw new Exception("La sesión de recepción registró una entrada atribuida al admin.");
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA';") != auditAntes)
                        throw new Exception("El intento rechazado dejó auditoría de contingencia.");

                    // Con la sesión del admin sí se registra, atribuida al operador del token.
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, h, h.AddHours(-1), h.AddHours(1), "Hoja de contingencia 9, línea 2");
                        if (!r.AsistenciaRegistrada || r.FechaHoraServidor != h)
                            throw new Exception("Con la sesión del admin no se registró la entrada (o la hora devuelta no es la declarada): " + r.Decision.Estado + " " + r.FechaHoraServidor);
                    }
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND OperadorId = " + adminOperadorId + " AND OperadorUsuario = N'admin.sql.asis';") != 1)
                        throw new Exception("La entrada no quedó atribuida al operador del token.");

                    // Tras cerrar la sesión en el servidor, el mismo token deja de valer.
                    byte[] tokenEfimero = operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST");
                    operadoresSql.CerrarSesionServidor(tokenEfimero);
                    using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokenEfimero), relojUtc))
                    {
                        AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, h.AddMinutes(-30), h.AddHours(-1), h.AddHours(1), "Hoja de contingencia 9, línea 3"));
                    }
                    if (ContarAsistencias(adminCs, id) != 1) throw new Exception("Una sesión cerrada registró una entrada.");
                });

                Ejecutar(resultados, "SQL (#39): entrada en el pasado con fin de caída futuro se rechaza (no se mezcla con la hora futura)", () =>
                {
                    long id = IdSocio(adminCs, "Socio Identidad");
                    long antes = ContarAsistencias(adminCs, id);
                    DateTime ahora = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                    }
                    DateTime baseMin = new DateTime(ahora.Year, ahora.Month, ahora.Day, ahora.Hour, ahora.Minute, 0);
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        try
                        {
                            puestoCont.RegistrarCargaContingencia(id, baseMin.AddHours(-3), baseMin.AddHours(-4), baseMin.AddMinutes(30), "Hoja con fin de caída futuro");
                            throw new Exception("Una caída con fin futuro se aceptó.");
                        }
                        catch (ArgumentException ex)
                        {
                            if (ex.ParamName != "finCaida") throw new Exception("Se rechazó por otra causa (" + ex.ParamName + "): " + ex.Message);
                        }
                    }
                    if (ContarAsistencias(adminCs, id) != antes) throw new Exception("La caída con fin futuro dejó una entrada.");
                });

                Ejecutar(resultados, "SQL (#39): un pago fechado antes pero registrado después no confirma la vigencia: la entrada queda «a revisar»", () =>
                {
                    long id = IdSocio(adminCs, "Socio Orden Pagos");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        // Primero se cobra hoy; DESPUÉS se registra un pago fechado hace 40 días. Ordenado por fecha, el pago
                        // antiguo «cubriría» hace 15 días, pero al aplicarse solo extendió el periodo que empieza hoy.
                        if (!CobrarConResumen(caja, id, idPlan, hoy.AddHours(9)).Exitoso ||
                            !CobrarConResumen(caja, id, idPlan, hoy.AddDays(-40).AddHours(10)).Exitoso)
                            throw new Exception("No se pudieron registrar los pagos del escenario.");
                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia 3, línea 3");
                        if (!r.AsistenciaRegistrada || !r.RequiereRevision || r.Decision.PuedeAdmitir)
                            throw new Exception("Se esperaba entrada «a revisar» (orden de pagos inconsistente): registrada=" + r.AsistenciaRegistrada + ", revisar=" + r.RequiereRevision + ", " + r.Decision.Estado + " " + r.Decision.Motivo);
                    }
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 1;") != 1)
                        throw new Exception("No quedó la entrada marcada a revisar.");
                });

                Ejecutar(resultados, "SQL (#39 R1): asiento de RegistrarPagoHistorial (sin extender vigencia) queda excluido de la vigencia histórica y deja la entrada «a revisar»", () =>
                {
                    long id = IdSocio(adminCs, "Socio Pago Historial");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        bool okHist = caja.RegistrarPagoHistorial(idPlan, hoy.AddDays(-40).AddHours(10), 500m, id, CobroReferencia.GenerarNueva(), "Efectivo");
                        if (!okHist) throw new Exception("No se pudo registrar el asiento de RegistrarPagoHistorial.");
                        long marcadosCero = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + id + " AND AplicaVigencia = 0 AND VigenciaInicioHistorico IS NULL;");
                        if (marcadosCero != 1) throw new Exception("El asiento de RegistrarPagoHistorial no quedó marcado con AplicaVigencia=0 (" + marcadosCero + ").");

                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia historial puro");
                        if (!r.AsistenciaRegistrada || !r.RequiereRevision || r.Decision.PuedeAdmitir)
                            throw new Exception("Un asiento de RegistrarPagoHistorial confirmó falsamente la vigencia: estado=" + r.Decision.Estado + ", revisar=" + r.RequiereRevision + ", motivo=" + r.Decision.Motivo);
                    }
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 1;") != 1)
                        throw new Exception("No quedó registrada la entrada «a revisar» para Socio Pago Historial.");
                });

                Ejecutar(resultados, "SQL (#39 R1): con el login restringido, flujos legítimos de ServicioOperadores (login PBKDF2, alta, edición, reset y cambio propio) pasan por SPs sin leer claveHash; suplantación rechazada", () =>
                {
                    // 1) Bootstrap de admin real PBKDF2 por DBA (igual que scripts/Initialize-FirstAdmin.ps1).
                    const string claveAdminReal = "AdminReal#2026!";
                    const string claveRecepTemp = "RecepTemp#2026!";
                    const string claveRecepReset = "RecepReset#2026!";
                    const string claveRecepPropia = "RecepPropia#2026!";
                    ClaveHashResultado hAdmin = ClaveHasher.GenerarHash(claveAdminReal);
                    long idAdminReal;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand(@"
                            INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave)
                            OUTPUT INSERTED.id
                            VALUES (N'admin.r1.real', N'Admin R1 Real', N'admin', @H, @S, @I, @A, 1, 0);", conn))
                        {
                            cmd.Parameters.Add("@H", SqlDbType.NVarChar, 256).Value = hAdmin.HashBase64;
                            cmd.Parameters.Add("@S", SqlDbType.NVarChar, 128).Value = hAdmin.SalBase64;
                            cmd.Parameters.Add("@I", SqlDbType.Int).Value = hAdmin.Iteraciones;
                            cmd.Parameters.Add("@A", SqlDbType.NVarChar, 40).Value = hAdmin.Algoritmo;
                            idAdminReal = Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                        }
                    }

                    Operadores_conexion opsRuntime = new Operadores_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario));
                    ServicioOperadores svcOps = new ServicioOperadores(opsRuntime, new ControlIntentosLogin());
                    Autorizacion.ConfigurarValidadorOperador(id => opsRuntime.ObtenerPorId(id));
                    try
                    {
                        // 2) Login con clave errónea falla.
                        ResultadoAutenticacion bad = svcOps.Autenticar("admin.r1.real", "ClaveErronea#999", relojUtc);
                        if (bad.Exito) throw new Exception("Login con contraseña errónea devolvió éxito.");

                        // 3) Login legítimo como admin con login restringido (usa usp_Operador_ObtenerParametrosClave + usp_SesionOperador_Abrir).
                        ResultadoAutenticacion okA = svcOps.Autenticar("admin.r1.real", claveAdminReal, relojUtc);
                        if (!okA.Exito || okA.Operador == null || okA.Operador.Id != idAdminReal || !okA.Operador.TieneSesionServidor)
                            throw new Exception("Login legítimo de admin con rol restringido falló: " + okA.MensajeError);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SESION_LOGIN' AND operadorId = " + idAdminReal + " AND resultado = N'EXITOSO';") < 1)
                            throw new Exception("usp_SesionOperador_Abrir no auditó SESION_LOGIN.");

                        // 4) Alta de operador por admin vía usp_Operador_Crear.
                        OperadorResumen nuevaRecep = svcOps.CrearOperador("recep.r1.real", "Recepcion R1 Real", RolOperador.Recepcion, claveRecepTemp, true, relojUtc);
                        if (nuevaRecep == null || nuevaRecep.Id <= 0)
                            throw new Exception("CrearOperador por admin no devolvió cuenta creada.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_CREAR' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + idAdminReal + ";") != 1)
                            throw new Exception("usp_Operador_Crear no auditó atómicamente.");

                        // 5) Edición de nombre/estado/rol vía usp_Operador_ActualizarPerfil.
                        OperadorResumen editada = svcOps.EditarOperador(nuevaRecep.Id, "Recepcion R1 Editada", RolOperador.Recepcion, true, relojUtc);
                        if (editada.NombreCompleto != "Recepcion R1 Editada")
                            throw new Exception("EditarOperador no actualizó el nombre.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_EDITAR' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + idAdminReal + ";") != 1)
                            throw new Exception("usp_Operador_ActualizarPerfil no auditó atómicamente.");

                        // 6) Restablecimiento de clave por admin vía usp_Operador_RestablecerClave.
                        svcOps.RestablecerClave(nuevaRecep.Id, claveRecepReset, true, relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_RESTABLECER_CLAVE' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + idAdminReal + ";") != 1)
                            throw new Exception("usp_Operador_RestablecerClave no auditó atómicamente.");

                        svcOps.CerrarSesion(false, relojUtc);

                        // 7) Login de recepción con la contraseña restablecida + cambio propio (usp_Operador_CambiarClavePropia).
                        ResultadoAutenticacion okR = svcOps.Autenticar("recep.r1.real", claveRecepReset, relojUtc);
                        if (!okR.Exito || okR.Operador == null || !okR.Operador.TieneSesionServidor)
                            throw new Exception("Login de recepción tras reset falló: " + okR.MensajeError);

                        // Contraseña actual incorrecta rechazada en servidor.
                        AssertLanza<InvalidOperationException>(() => svcOps.CambiarClavePropia("OtraClave#123", claveRecepPropia, relojUtc));
                        // Cambio propio legítimo.
                        svcOps.CambiarClavePropia(claveRecepReset, claveRecepPropia, relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_CAMBIAR_CLAVE' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + nuevaRecep.Id + ";") != 1)
                            throw new Exception("usp_Operador_CambiarClavePropia no auditó atómicamente.");

                        // Suplantación: identidad en memoria dice admin pero token de servidor es de recepción -> 50081 -> AutorizacionException.
                        byte[] tokenRecepReal = okR.Operador.TokenSesionServidor;
                        using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(idAdminReal, "admin.r1.real", "Admin R1 Real", RolOperador.Admin, relojUtc, false, tokenRecepReal), relojUtc))
                        {
                            ClaveHashResultado hTmp = ClaveHasher.GenerarHash("ClaveIntruso#2026!");
                            EventoAuditoria evDummy = Auditoria.ConstruirEvento(CategoriaAuditoria.Operador, OperacionAuditoria.OperadorCrear, "Operador", null, null, "dummy", ResultadoAuditoria.Exitoso, relojUtc, SesionOperador.Actual);
                            AssertLanza<AutorizacionException>(() => opsRuntime.Crear("intruso.r1", "Intruso", RolOperador.Admin, hTmp, false, idAdminReal, relojUtc, evDummy));
                            AssertLanza<AutorizacionException>(() => opsRuntime.ActualizarPerfilConProteccionUltimoAdmin(nuevaRecep.Id, "Hack", RolOperador.Admin, true, relojUtc, evDummy));
                            AssertLanza<AutorizacionException>(() => opsRuntime.ActualizarClave(idAdminReal, hTmp, false, relojUtc, evDummy));
                        }

                        svcOps.CerrarSesion(false, relojUtc);

                        // Tras cambio propio, la clave anterior ya no abre sesión y la nueva sí.
                        if (svcOps.Autenticar("recep.r1.real", claveRecepReset, relojUtc).Exito)
                            throw new Exception("La clave anterior de recepción siguió abriendo sesión tras CambiarClavePropia.");
                        ResultadoAutenticacion okR2 = svcOps.Autenticar("recep.r1.real", claveRecepPropia, relojUtc);
                        if (!okR2.Exito) throw new Exception("La nueva clave propia de recepción no abrió sesión: " + okR2.MensajeError);
                        svcOps.CerrarSesion(false, relojUtc);
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL (#39 R1+R2): camino real de cierre revoca síncronamente; fallo persiste SHA-256 y reintenta al siguiente inicio; expiración deslizante de 12 min con tope de 12 h; si la renovación devuelve false la app cierra la sesión", () =>
                {
                    string archivoTmp = Path.Combine(Path.GetTempPath(), "revocar_sql_" + Guid.NewGuid().ToString("N") + ".txt");
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    TimeSpan intPrevio = SesionOperador.IntervaloRenovacionServidor;
                    Operadores_conexion opsRuntime = new Operadores_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario));
                    ServicioOperadores svcOps = new ServicioOperadores(opsRuntime, new ControlIntentosLogin());
                    Autorizacion.ConfigurarValidadorOperador(id => opsRuntime.ObtenerPorId(id));
                    try
                    {
                        SesionOperador.RutaArchivoPendientesRevocacion = archivoTmp;
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();

                        // 1) Abrir sesión real y verificar ventana inicial de 10 min (600 s) y tope de 12 h.
                        ResultadoAutenticacion r1 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        if (!r1.Exito || r1.Operador == null || !r1.Operador.TieneSesionServidor)
                            throw new Exception("No se pudo abrir sesión real para prueba de cierre.");
                        byte[] tok1 = r1.Operador.TokenSesionServidor;
                        string hash1Hex;
                        using (SHA256 sha = SHA256.Create()) hash1Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok1)).Replace("-", "");

                        long ventanaSegs = Escalar(adminCs, "SELECT DATEDIFF(SECOND, EmitidaUtc, ExpiraUtc) FROM dbo.SesionesOperador WHERE TokenHash = " + hash1Hex + ";");
                        long topeHoras = Escalar(adminCs, "SELECT DATEDIFF(HOUR, EmitidaUtc, ExpiracionAbsolutaUtc) FROM dbo.SesionesOperador WHERE TokenHash = " + hash1Hex + ";");
                        if (ventanaSegs != 720 || topeHoras != 12 || SesionOperador.VentanaDeslizanteServidor < SesionOperador.TiempoInactividadPorDefecto + SesionOperador.IntervaloRenovacionPorDefecto)
                            throw new Exception("La sesión no nació con ventana deslizante de 12 min (>= bloqueo local 10 min + renovación 2 min) y tope de 12 h: segs=" + ventanaSegs + ", h=" + topeHoras);

                        // 2) Camino real de cierre voluntario (logout): inmediatamente al regresar ya está cerrada en SQL (sin sleep).
                        svcOps.CerrarSesion(porInactividad: false, ahoraUtc: relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash1Hex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("CerrarSesion (logout) no revocó de forma síncrona la sesión en SQL.");

                        // 3) Camino real de bloqueo por inactividad: revoca síncronamente.
                        ResultadoAutenticacion r2 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        byte[] tok2 = r2.Operador.TokenSesionServidor;
                        string hash2Hex;
                        using (SHA256 sha = SHA256.Create()) hash2Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok2)).Replace("-", "");
                        svcOps.CerrarSesion(porInactividad: true, ahoraUtc: relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash2Hex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("CerrarSesion (bloqueo por inactividad) no revocó de forma síncrona la sesión en SQL.");

                        // 4) Fallo al cerrar: registra SHA-256 en disco; tras simular reinicio, el siguiente inicio/conexión la revoca en SQL.
                        ResultadoAutenticacion r3 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        byte[] tok3 = r3.Operador.TokenSesionServidor;
                        string hash3Hex;
                        using (SHA256 sha = SHA256.Create()) hash3Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok3)).Replace("-", "");
                        SesionOperador.CerradorSesionServidor = t => { throw new IOException("Fallo de red simulado al cerrar"); };
                        svcOps.CerrarSesion(porInactividad: false, ahoraUtc: relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash3Hex + " AND CerradaUtc IS NULL;") != 1)
                            throw new Exception("La sesión debió quedar abierta en SQL tras el fallo simulado.");
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        int revocados = SesionOperador.ReintentarRevocacionesPendientes(h => opsRuntime.CerrarSesionServidorPorHash(h));
                        if (revocados != 1 || Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash3Hex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("El reintento tras reinicio no revocó la sesión pendiente en SQL (revocados=" + revocados + ").");

                        // 5) Expiración deslizante: simular que quedan 2 min -> RegistrarActividad extiende ~12 min; si expiró se rechaza y la app cierra la sesión.
                        ResultadoAutenticacion r4 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        byte[] tok4 = r4.Operador.TokenSesionServidor;
                        string hash4Hex;
                        using (SHA256 sha = SHA256.Create()) hash4Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok4)).Replace("-", "");
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET ExpiraUtc = DATEADD(MINUTE, 2, SYSUTCDATETIME()) WHERE TokenHash = " + hash4Hex + ";");
                        SesionOperador.IntervaloRenovacionServidor = TimeSpan.Zero;
                        if (!SesionOperador.RegistrarActividad(relojUtc.AddMinutes(3)))
                            throw new Exception("RegistrarActividad no renovó sesión local vigente.");
                        long restanteDespues = Escalar(adminCs, "SELECT DATEDIFF(SECOND, SYSUTCDATETIME(), ExpiraUtc) FROM dbo.SesionesOperador WHERE TokenHash = " + hash4Hex + ";");
                        if (restanteDespues < 660 || restanteDespues > 725)
                            throw new Exception("La expiración deslizante no se extendió a ~12 min tras actividad: restante=" + restanteDespues + "s.");

                        // Tope absoluto: con 3 min de vida absoluta restante, la renovación no pasa del tope (ExpiraUtc = ExpiracionAbsolutaUtc).
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET ExpiracionAbsolutaUtc = DATEADD(MINUTE, 3, SYSUTCDATETIME()), ExpiraUtc = DATEADD(MINUTE, 1, SYSUTCDATETIME()) WHERE TokenHash = " + hash4Hex + ";");
                        if (!opsRuntime.RenovarSesionServidor(tok4))
                            throw new Exception("usp_SesionOperador_Renovar no renovó una sesión vigente cerca del tope absoluto.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash4Hex + " AND ExpiraUtc = ExpiracionAbsolutaUtc AND DATEDIFF(SECOND, SYSUTCDATETIME(), ExpiraUtc) <= 180;") != 1)
                            throw new Exception("La renovación sobrepasó el tope absoluto de la sesión.");

                        // Simular >10 min inactiva en SQL: renovación devuelve false y el procedimiento rechaza con 50097.
                        // Se envejece la sesión de forma coherente (emitida hace 20 min, última actividad hace 10 min 5 s) para respetar CK_SesionesOperador_Expira (ExpiraUtc > EmitidaUtc).
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET EmitidaUtc = DATEADD(MINUTE, -20, SYSUTCDATETIME()), UltimaActividadUtc = DATEADD(SECOND, -605, SYSUTCDATETIME()), ExpiraUtc = DATEADD(SECOND, -5, SYSUTCDATETIME()) WHERE TokenHash = " + hash4Hex + ";");
                        if (opsRuntime.RenovarSesionServidor(tok4))
                            throw new Exception("usp_SesionOperador_Renovar renovó una sesión ya expirada por inactividad.");

                        // (#39 R2) Estado de la app: la renovación real devuelve false -> RegistrarActividad lo refleja, la sesión queda
                        // finalizada con el motivo del servidor y la siguiente operación la cierra (mismo flujo que la inactividad).
                        if (SesionOperador.RegistrarActividad(relojUtc.AddMinutes(4)))
                            throw new Exception("RegistrarActividad ignoró el false de la renovación en el servidor.");
                        if (!SesionOperador.EstaInactiva(null, relojUtc.AddMinutes(4)) || SesionOperador.MotivoFinSesion != SesionOperador.MotivoFinServidor)
                            throw new Exception("La app no marcó la sesión como finalizada por el servidor: motivo=" + (SesionOperador.MotivoFinSesion ?? "(null)"));
                        string msgBloqueo = null;
                        try { Autorizacion.ExigirAutenticado("Operación tras rechazo del servidor"); }
                        catch (AutorizacionException exB) { msgBloqueo = exB.Message; }
                        if (msgBloqueo != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null)
                            throw new Exception("Tras el rechazo del servidor la app no bloqueó/cerró la sesión: mensaje=" + (msgBloqueo ?? "(sin excepción)") + ", sesión local abierta=" + (SesionOperador.Actual != null));
                        DateTime ahoraSrv = DateTime.MinValue;
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahoraSrv = (DateTime)cmd.ExecuteScalar();
                        }
                        DateTime hExp = new DateTime(ahoraSrv.Year, ahoraSrv.Month, ahoraSrv.Day, ahoraSrv.Hour, ahoraSrv.Minute, 0).AddHours(-2);
                        long idSoc = IdSocio(adminCs, "Socio Identidad");
                        AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(idSoc, hExp, hExp.AddHours(-1), hExp.AddHours(1), "Hoja con sesión expirada"));
                        SesionOperador.Cerrar();
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                        SesionOperador.IntervaloRenovacionServidor = intPrevio;
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL: entrada manual sin sesión no toca SQL (AutorizacionException) y no deja filas", () =>
                {
                    SesionOperador.Cerrar();
                    long id = IdSocio(adminCs, "Socio Atomicidad");
                    AssertLanza<AutorizacionException>(() => puestoA.RegistrarManual(id, "Lector sin respuesta en recepción"));
                    AssertLanza<AutorizacionException>(() => puestoA.RegistrarPorHuella(id));
                    if (ContarAsistencias(adminCs, id) != 0) throw new Exception("Se registró asistencia sin sesión.");
                });
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>
        /// Se invoca con la base de pruebas OFFLINE: SQL caído real. Debe devolver DatosNoDisponibles sin excepción.
        /// </summary>
        public static List<AsistenciaTestResultado> EjecutarPruebaSqlCaido(string runtimeCs, string impersonarUsuario, long idMiembro, long recepcionOperadorId)
        {
            List<AsistenciaTestResultado> resultados = new List<AsistenciaTestResultado>();
            DateTime relojUtc = new DateTime(2026, 7, 5, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc));
            OperadorAutenticado opRecep = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc);
            try
            {
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL caído (base OFFLINE): huella y manual devuelven DatosNoDisponibles y no admiten", () =>
                    {
                        ServicioAsistencia svc = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                        ResultadoAcceso h = svc.RegistrarPorHuella(idMiembro);
                        ResultadoAcceso m = svc.RegistrarManual(idMiembro, "Lector sin respuesta en recepción");
                        if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles)
                            throw new Exception("Con la base OFFLINE se esperaba DatosNoDisponibles: " + h.Decision.Estado + "/" + m.Decision.Estado);
                        if (h.Decision.PuedeAdmitir || m.Decision.PuedeAdmitir || h.AsistenciaRegistrada || m.AsistenciaRegistrada)
                            throw new Exception("Con SQL caído se admitió o registró.");
                        if (!h.Decision.AccionSugerida.Contains("papel"))
                            throw new Exception("La acción no remite a la contingencia en papel.");
                    });
                }

                // Validador de operador REAL (dbo.Operadores) contra la base OFFLINE: la revalidación falla por SQL.
                Autorizacion.ConfigurarValidadorOperador(id => new Operadores_conexion(runtimeCs).ObtenerPorId(id));
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL caído (base OFFLINE, validador real de operadores): abrir la vista y leer huella dan DatosNoDisponibles sin excepción", () =>
                    {
                        DecisionAcceso apertura = ServicioAsistencia.ComprobarAperturaVistaAcceso();
                        if (apertura == null || apertura.Estado != EstadoDecisionAcceso.DatosNoDisponibles || apertura.PuedeAdmitir)
                            throw new Exception("La apertura con SQL caído no produjo DatosNoDisponibles.");
                        ServicioAsistencia svc = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                        ResultadoAcceso h = svc.RegistrarPorHuella(idMiembro);
                        ResultadoAcceso m = svc.RegistrarManual(idMiembro, "Lector sin respuesta en recepción");
                        if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || h.AsistenciaRegistrada || m.AsistenciaRegistrada)
                            throw new Exception("Huella/manual con validador real y SQL caído: " + h.Decision.Estado + "/" + m.Decision.Estado);
                    });
                }
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        private static TimeZoneInfo ZonaDelServidor(string cs)
        {
            DateTime local;
            DateTime utc;
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME(), SYSUTCDATETIME();", conn))
                using (SqlDataReader rd = cmd.ExecuteReader())
                {
                    rd.Read();
                    local = rd.GetDateTime(0);
                    utc = DateTime.SpecifyKind(rd.GetDateTime(1), DateTimeKind.Utc);
                }
            }
            foreach (TimeZoneInfo z in new[] { TimeZoneInfo.Local, TimeZoneInfo.Utc })
            {
                if (Math.Abs((TimeZoneInfo.ConvertTimeFromUtc(utc, z) - local).TotalSeconds) < 90) return z;
            }
            throw new Exception("No se encontró una zona que coincida con la hora local del servidor SQL.");
        }

        // Cobro con la API vigente (#40): resumen previo del servidor -> instantánea PlanMostrado, medio de pago y referencia nueva.
        private static ResultadoRegistroPago CobrarConResumen(Miembro_Conexion caja, long idMiembro, long idPlan, DateTime fechaPago)
        {
            ResumenCobro resumen = caja.PrepararResumenCobro(idMiembro, idPlan, fechaPago);
            return caja.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", CobroReferencia.GenerarNueva()));
        }

        private static long IdSocio(string cs, string nombre)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand("SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = @N;", conn))
                {
                    cmd.Parameters.Add("@N", SqlDbType.NVarChar, 100).Value = nombre;
                    object v = cmd.ExecuteScalar();
                    if (v == null || v == DBNull.Value) throw new Exception("Socio sintético no encontrado: " + nombre);
                    return Convert.ToInt64(v, CultureInfo.InvariantCulture);
                }
            }
        }

        private static long ContarAsistencias(string cs, long idMiembro)
        {
            return Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + idMiembro.ToString(CultureInfo.InvariantCulture) + ";");
        }

        private static long Escalar(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(sql, conn))
                {
                    object v = cmd.ExecuteScalar();
                    return v != null && v != DBNull.Value ? Convert.ToInt64(v, CultureInfo.InvariantCulture) : 0L;
                }
            }
        }

        private static void Ejecutar(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(sql, conn))
                {
                    cmd.ExecuteNonQuery();
                }
            }
        }

        private static void Ejecutar(List<AsistenciaTestResultado> resultados, string nombre, Action accion)
        {
            try
            {
                accion();
                resultados.Add(new AsistenciaTestResultado { Nombre = nombre, Exito = true, Detalle = "OK" });
            }
            catch (Exception ex)
            {
                resultados.Add(new AsistenciaTestResultado { Nombre = nombre, Exito = false, Detalle = ex.GetType().Name + ": " + ex.Message });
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
            (Join-Path $coreDir "NotificadorCambioMiembro.cs"),
            (Join-Path $coreDir "Asistencia.cs")
        ) + $segFiles + @($harnessPath)

        try {
            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $cscArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tempDll)) {
                $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
                $compiledAssembly = [System.Reflection.Assembly]::Load($asmBytes)
                Assert-Check "Compilación en fresco (C# 7.3) de Gym_System.Core + AsistenciaHarness" $true "Compilado con $cscExe"
            } else {
                Assert-Check "Compilación en fresco (C# 7.3) de Gym_System.Core + AsistenciaHarness" $false "Error compilando: $($compileOut -join '; ')"
            }
        } finally {
            if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($null -ne $compiledAssembly) {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.AsistenciaSuiteRunner")
        $memResults = $runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null)
        foreach ($r in $memResults) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
    }

    # Caché biométrica real (BiometricApp/BiometricCache.cs + libs/DPUruNet.dll) para la prueba de SQL caído con caché vacía/invalidada.
    $bioCacheType = $null
    if ($cscExe -and (Test-Path -LiteralPath $dpurunetDllPath)) {
        $bioTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaBioCache_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $bioTemp -Force | Out-Null
        $bioDll = Join-Path $bioTemp "AsistenciaBioCache.dll"
        try {
            $bioArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$bioDll", "/reference:$dpurunetDllPath", "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", $bioCachePath)
            $bioOut = & $cscExe @bioArgs 2>&1
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $bioDll)) {
                [void][System.Reflection.Assembly]::LoadFrom($dpurunetDllPath)
                $bioAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($bioDll))
                $bioCacheType = $bioAsm.GetType("BiometricApp.BiometricCache")
                Assert-Check "Compilación en fresco de BiometricApp/BiometricCache.cs (caché real para la prueba OFFLINE)" ($null -ne $bioCacheType) "Compilado con DPUruNet.dll"
            } else {
                Assert-Check "Compilación en fresco de BiometricApp/BiometricCache.cs (caché real para la prueba OFFLINE)" $false "Error compilando: $($bioOut -join '; ')"
            }
        } finally {
            Remove-Item -LiteralPath $bioTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "Compilación en fresco de BiometricApp/BiometricCache.cs (caché real para la prueba OFFLINE)" $false "Falta csc.exe o libs/DPUruNet.dll"
    }

    # TLS en red (#39 R1) también para la caché biométrica: las plantillas de huella no viajan por red sin Encrypt=True/TrustServerCertificate=False.
    if (($null -ne $bioCacheType) -and ($null -ne $compiledAssembly)) {
        $bfTls = [System.Reflection.BindingFlags]'Public,Static'
        $pValTls = $bioCacheType.GetProperty('ValidadorCadenaConexion', $bfTls)
        $pCadTls = $bioCacheType.GetProperty('SeamCadenaConexion', $bfTls)
        $mConsTls = $bioCacheType.GetMethod('ConsultarPlantillasDesdeBd', [System.Reflection.BindingFlags]'NonPublic,Static')
        $valCoreTls = $compiledAssembly.GetType('Gym_System.Core.ValidadorConexionSql')
        $okTls = $false; $detTls = ''
        if (($null -eq $pValTls) -or ($null -eq $pCadTls) -or ($null -eq $mConsTls) -or ($null -eq $valCoreTls)) {
            $detTls = "Falta BiometricCache.ValidadorCadenaConexion/SeamCadenaConexion/ConsultarPlantillasDesdeBd o ValidadorConexionSql"
        } else {
            $delTls = [Delegate]::CreateDelegate([Action[string]], $valCoreTls.GetMethod('ExigirCifradoSiEsRed'))
            $errRed = $null; $errSinPolitica = $null
            try {
                # a) Cadena de red sin TLS verificado (TEST-NET 192.0.2.0/24): rechazada por la política antes de abrir conexión.
                $pValTls.SetValue($null, $delTls)
                $pCadTls.SetValue($null, 'Data Source=192.0.2.10,1433;Initial Catalog=SistemaGimnasio;User ID=u;Password=p;Encrypt=False;TrustServerCertificate=True;Connect Timeout=1')
                $swTls = [System.Diagnostics.Stopwatch]::StartNew()
                try { [void]$mConsTls.Invoke($null, @()) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $errRed = $e }
                $swTls.Stop()
                # b) Sin política configurada y sin seam (cadena de GymDbConnection): fail-closed sin conectar.
                $pValTls.SetValue($null, $null)
                $pCadTls.SetValue($null, $null)
                try { [void]$mConsTls.Invoke($null, @()) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $errSinPolitica = $e }
            } finally {
                $pValTls.SetValue($null, $null)
                $pCadTls.SetValue($null, $null)
            }
            # Si no hay GymDbConnection en el host de pruebas la carga devuelve vacía sin conectar (no hay cadena que validar); ambas salidas son seguras.
            $okRed = ($errRed -is [System.InvalidOperationException]) -and ($errRed.Message -match 'TLS') -and ($swTls.ElapsedMilliseconds -lt 900)
            $okSinPol = ($null -eq $errSinPolitica) -or (($errSinPolitica -is [System.InvalidOperationException]) -and ($errSinPolitica.Message -match 'ValidadorCadenaConexion'))
            $okTls = $okRed -and $okSinPol
            $detTls = "red sin TLS: $(if ($errRed) { $errRed.GetType().Name + ': ' + $errRed.Message } else { 'sin excepción' }) ($($swTls.ElapsedMilliseconds) ms); sin política: $(if ($errSinPolitica) { $errSinPolitica.GetType().Name + ': ' + $errSinPolitica.Message } else { 'sin cadena configurada' })"
        }
        Assert-Check "Seguridad red (#39 R1): BiometricCache rechaza cargar plantillas por red sin TLS verificado y es fail-closed sin política configurada" $okTls $detTls
    } else {
        Assert-Check "Seguridad red (#39 R1): BiometricCache rechaza cargar plantillas por red sin TLS verificado y es fail-closed sin política configurada" $false "No se compiló BiometricCache.cs o el ensamblado de Core"
    }

    # Punto 5 R2: funciones del instalador con el MISMO validador de la app (cargado desde un Gym_System.Core compilado en fresco).
    if (($null -ne $compiledAssembly) -and ($null -ne $asmBytes)) {
        $tlsTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaTlsInst_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tlsTemp -Force | Out-Null
        try {
            $coreTmpDll = Join-Path $tlsTemp "Gym_System.Core.dll"
            [System.IO.File]::WriteAllBytes($coreTmpDll, $asmBytes)
            Import-Module (Join-Path $RepoRoot "scripts\GymPackage.Common.psm1") -Force
            $csRed = "Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;Integrated Security=True"
            $rechazoRed = Test-GymConnectionStringTls -ConnectionString $csRed -CoreAssemblyPath $coreTmpDll
            $csRedTls = Add-GymConnectionStringTls -ConnectionString $csRed
            $rechazoTls = Test-GymConnectionStringTls -ConnectionString $csRedTls -CoreAssemblyPath $coreTmpDll
            $rechazoTrust = Test-GymConnectionStringTls -ConnectionString ($csRed + ";Encrypt=True;TrustServerCertificate=True") -CoreAssemblyPath $coreTmpDll
            $rechazoLocal = Test-GymConnectionStringTls -ConnectionString "Data Source=(localdb)\MSSQLLocalDB;Initial Catalog=SistemaGimnasio;Integrated Security=True" -CoreAssemblyPath $coreTmpDll
            $bTls = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($csRedTls)
            $okInst = (-not [string]::IsNullOrWhiteSpace($rechazoRed)) -and ($rechazoRed -match 'TLS') -and ($null -eq $rechazoTls) -and
                (-not [string]::IsNullOrWhiteSpace($rechazoTrust)) -and ($null -eq $rechazoLocal) -and $bTls.Encrypt -and (-not $bTls.TrustServerCertificate) -and ($bTls.DataSource -eq 'sql-gimnasio.local,1433')
            Assert-Check "Instalador (#39 R2): Test-GymConnectionStringTls aplica el validador de la app (red sin TLS o con TrustServerCertificate=True rechazada; LocalDB aceptada) y Add-GymConnectionStringTls genera una cadena aceptada" $okInst "red=$rechazoRed; con TLS=$rechazoTls; trust=$(-not [string]::IsNullOrWhiteSpace($rechazoTrust)); local=$rechazoLocal"
        } finally {
            Remove-Item -LiteralPath $tlsTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "Instalador (#39 R2): Test-GymConnectionStringTls aplica el validador de la app" $false "No se compiló Gym_System.Core"
    }

    # Captura descartada (#39 + R1): FingerprintManager -> UCVerifyFingerprint -> LecturaNoIdentificada -> Dispatcher real (orden FIFO).
    if ($cscExe -and (Test-Path -LiteralPath $dpurunetDllPath) -and ($null -ne $compiledAssembly)) {
        $bioUiTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaBioUi_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $bioUiTemp -Force | Out-Null
        $bioUiDll = Join-Path $bioUiTemp "AsistenciaBioUi.dll"
        $dispHarnessPath = Join-Path $bioUiTemp "DispatcherRaceHarness.cs"
        $bioDir = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp"
        $coreAsisPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Asistencia.cs"
        try {
            Add-Type -AssemblyName WindowsBase
            $windowsBaseDll = [System.Windows.Threading.Dispatcher].Assembly.Location
            $dispHarnessCode = @'
using System;
using System.Collections.Generic;
using System.Reflection;
using System.Threading;
using System.Windows.Threading;
using BiometricApp;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public static class CapturaDescartadaDispatcherTest
    {
        public static string Ejecutar()
        {
            FingerprintManager mgr = FingerprintManager.Instance;
            UCVerifyFingerprint uc = new UCVerifyFingerprint();
            CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso();
            List<string> panel = new List<string>();
            List<string> ordenEjecucion = new List<string>();
            Dispatcher uiDispatcher = null;
            ManualResetEventSlim uiLista = new ManualResetEventSlim(false);
            ManualResetEventSlim uiPausada = new ManualResetEventSlim(false);
            ManualResetEventSlim liberarColaUi = new ManualResetEventSlim(false);
            ManualResetEventSlim todoTerminado = new ManualResetEventSlim(false);
            Exception errorUi = null;

            Thread hiloUi = new Thread(() =>
            {
                try
                {
                    uiDispatcher = Dispatcher.CurrentDispatcher;
                    uiLista.Set();
                    Dispatcher.Run();
                }
                catch (Exception ex) { errorUi = ex; }
                finally { todoTerminado.Set(); }
            });
            hiloUi.SetApartmentState(ApartmentState.STA);
            hiloUi.IsBackground = true;
            hiloUi.Start();

            if (!uiLista.Wait(5000)) throw new Exception("Dispatcher STA no inició.");

            try
            {
                MethodInfo miOnDescartada = typeof(UCVerifyFingerprint).GetMethod(
                    "OnCapturaDescartada",
                    BindingFlags.NonPublic | BindingFlags.Instance);
                EventHandler<string> delUc = (EventHandler<string>)Delegate.CreateDelegate(typeof(EventHandler<string>), uc, miOnDescartada);
                mgr.CapturaDescartada += delUc;

                // Misma lógica que SistemaAcceso.Verificador_LecturaNoIdentificada:
                // incremento atómico (Interlocked) en el hilo de captura ANTES de encolar en Dispatcher.
                uc.LecturaNoIdentificada += (s, motivo) =>
                {
                    long sDesc = coord.Iniciar();
                    uiDispatcher.BeginInvoke((Action)(() =>
                    {
                        ordenEjecucion.Add("DESCARTADA");
                        coord.PublicarSiVigente(sDesc, () => panel.Add("NO ADMITIR: no identificado (" + motivo + ")"));
                    }));
                };

                // 1) Pausar la cola del Dispatcher real para poder encolar el resultado de Ana ANTES de la invalidación.
                uiDispatcher.BeginInvoke((Action)(() =>
                {
                    uiPausada.Set();
                    liberarColaUi.Wait(5000);
                }));
                if (!uiPausada.Wait(5000)) throw new Exception("El hilo UI no alcanzó el punto de pausa.");

                // 2) Resultado ya completado de Ana encolado PRIMERO en la cola FIFO del Dispatcher real.
                long sAna = coord.Iniciar();
                uiDispatcher.BeginInvoke((Action)(() =>
                {
                    ordenEjecucion.Add("ANA");
                    coord.PublicarSiVigente(sAna, () => panel.Add("ADMITIR Ana"));
                }));

                // 3) Antes de que el Dispatcher ejecute a Ana, llega una captura descartada en el hilo de captura.
                Thread hiloCaptura = new Thread(() =>
                {
                    mgr.SimularCapturaDescartada("Captura incompleta (DP_QUALITY_SCANNER_FAILURE). Vuelva a colocar el dedo.");
                });
                hiloCaptura.Start();
                if (!hiloCaptura.Join(5000)) throw new Exception("El hilo de captura no terminó.");

                // 4) Soltar la cola real: ANA se ejecuta primero en el Dispatcher, pero ya quedó invalidada y se descarta.
                uiDispatcher.BeginInvoke((Action)(() => uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background)));
                liberarColaUi.Set();
                if (!todoTerminado.Wait(5000)) throw new Exception("El Dispatcher no drenó la cola a tiempo.");
                if (errorUi != null) throw errorUi;

                if (ordenEjecucion.Count != 2 || ordenEjecucion[0] != "ANA" || ordenEjecucion[1] != "DESCARTADA")
                    throw new Exception("Orden de ejecución del Dispatcher inesperado: " + string.Join(" -> ", ordenEjecucion));
                if (panel.Count != 1 || !panel[0].StartsWith("NO ADMITIR: no identificado", StringComparison.Ordinal))
                    throw new Exception("Ana se pintó o faltó no identificado: " + string.Join(" | ", panel));

                return "Dispatcher real ejecutó " + string.Join(" -> ", ordenEjecucion) + "; panel=" + string.Join(" | ", panel);
            }
            finally
            {
                liberarColaUi.Set();
                if (uiDispatcher != null && !uiDispatcher.HasShutdownStarted)
                    uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Send);
                try { uc.Dispose(); } catch { }
                FingerprintManager.ResetearParaPruebas();
            }
        }
    }
}
'@
            [System.IO.File]::WriteAllText($dispHarnessPath, $dispHarnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $coreDirBio = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
            $segFilesBio = Get-ChildItem -LiteralPath (Join-Path $coreDirBio "Seguridad") -Filter "*.cs" -File | ForEach-Object { $_.FullName }
            $bioUiArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$bioUiDll", "/reference:$dpurunetDllPath", "/r:$windowsBaseDll",
                "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Drawing.dll", "/r:System.Windows.Forms.dll",
                (Join-Path $bioDir "BiometricCache.cs"), (Join-Path $bioDir "FingerprintManager.cs"), (Join-Path $bioDir "UCVerifyFingerprint.cs"), (Join-Path $bioDir "UCVerifyFingerprint.Designer.cs"),
                (Join-Path $bioDir "frmDBEnrollment.cs"), (Join-Path $bioDir "frmDBEnrollment.Designer.cs"),
                (Join-Path $coreDirBio "VigenciaCalculador.cs"), $coreAsisPath, $dispHarnessPath) + $segFilesBio
            $bioUiOut = & $cscExe @bioUiArgs 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $bioUiDll)) {
                Assert-Check "UI (#39 R1): captura descartada con Dispatcher real (resultado de Ana encolado antes que la invalidación)" $false "Error compilando BiometricApp + DispatcherRaceHarness: $($bioUiOut -join '; ')"
            } else {
                [void][System.Reflection.Assembly]::LoadFrom($dpurunetDllPath)
                $bioUiAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($bioUiDll))
                $raceType = $bioUiAsm.GetType("Gym_System.Tests.CapturaDescartadaDispatcherTest")
                $raceDetail = [string]$raceType.GetMethod("Ejecutar").Invoke($null, $null)
                Assert-Check "UI (#39 R1): con Dispatcher real, el resultado de Ana encolado antes que la captura descartada se descarta porque la secuencia incrementa atómicamente en el hilo de captura antes de encolar" $true $raceDetail
            }
        } finally {
            Remove-Item -LiteralPath $bioUiTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "UI (#39 R1): captura descartada con Dispatcher real" $false "Falta csc.exe, libs/DPUruNet.dll o el ensamblado de Core"
    }

    # Fin de sesión por el servidor o por el tope de 12 h (#39 R2 #4): el MonitorInactividad de producción dispara el mismo
    # bloqueo que la inactividad (#31) en cuanto la renovación devuelve false o se alcanza el tope; un fallo transitorio no bloquea.
    $monitorPath = Join-Path $RepoRoot "Sistema_Gimnasio\Seguridad\MonitorInactividad.cs"
    if ($cscExe -and (Test-Path -LiteralPath $monitorPath)) {
        $finTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaFinSesion_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $finTemp -Force | Out-Null
        try {
            Add-Type -AssemblyName WindowsBase
            Add-Type -AssemblyName PresentationCore
            Add-Type -AssemblyName System.Xaml
            $wbDll = [System.Windows.Threading.Dispatcher].Assembly.Location
            $pcDll = [System.Windows.Input.InputManager].Assembly.Location
            $xamlDll = [System.Xaml.XamlType].Assembly.Location
            $finHarness = Join-Path $finTemp "FinSesionHarness.cs"
            $finDll = Join-Path $finTemp "FinSesion.dll"
            [System.IO.File]::WriteAllText($finHarness, @'
using System;
using System.Reflection;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;

namespace Gym_System.Tests
{
    public static class FinSesionAppTest
    {
        private static DateTime _reloj;

        private static bool Disparar(MonitorInactividad monitor)
        {
            bool disparado = false;
            EventHandler h = (s, e) => disparado = true;
            monitor.InactividadDetectada += h;
            typeof(MonitorInactividad).GetField("_activo", BindingFlags.NonPublic | BindingFlags.Instance).SetValue(monitor, true);
            typeof(MonitorInactividad).GetField("_bloqueoEnCurso", BindingFlags.NonPublic | BindingFlags.Instance).SetValue(monitor, false);
            typeof(MonitorInactividad).GetMethod("Timer_Tick", BindingFlags.NonPublic | BindingFlags.Instance).Invoke(monitor, new object[] { null, EventArgs.Empty });
            monitor.InactividadDetectada -= h;
            return disparado;
        }

        public static string Ejecutar()
        {
            DateTime t0 = new DateTime(2026, 12, 1, 12, 0, 0, DateTimeKind.Utc);
            _reloj = t0;
            SesionOperador.ConfigurarRelojUtc(() => _reloj);
            TimeSpan intervaloPrevio = SesionOperador.IntervaloRenovacionServidor;
            Func<byte[], bool> renovadorPrevio = SesionOperador.RenovadorSesionServidor;
            MonitorInactividad monitor = new MonitorInactividad(intervaloRevision: TimeSpan.FromHours(1));
            try
            {
                SesionOperador.IntervaloRenovacionServidor = TimeSpan.Zero;
                OperadorAutenticado op = new OperadorAutenticado(7, "admin.app", "Admin App", RolOperador.Admin, t0, false, new byte[32]);

                // a) Fallo transitorio de la renovación (excepción): la sesión sigue vigente y el monitor no bloquea.
                SesionOperador.RenovadorSesionServidor = t => { throw new InvalidOperationException("SQL caído"); };
                SesionOperador.Iniciar(op, t0);
                _reloj = t0.AddSeconds(30);
                if (!SesionOperador.RegistrarActividad(_reloj)) throw new Exception("Un fallo transitorio de la renovación cerró la sesión.");
                if (Disparar(monitor)) throw new Exception("El monitor bloqueó por un fallo transitorio de la renovación.");

                // b) El servidor rechaza la renovación (false): RegistrarActividad false, motivo del servidor y el monitor bloquea.
                SesionOperador.RenovadorSesionServidor = t => false;
                _reloj = t0.AddSeconds(60);
                if (SesionOperador.RegistrarActividad(_reloj)) throw new Exception("RegistrarActividad ignoró el false de la renovación.");
                if (SesionOperador.MotivoFinSesion != SesionOperador.MotivoFinServidor) throw new Exception("Motivo inesperado: " + SesionOperador.MotivoFinSesion);
                if (!Disparar(monitor)) throw new Exception("El MonitorInactividad no disparó el bloqueo tras el rechazo del servidor.");
                string msg = null;
                try { Autorizacion.ExigirAutenticado("Prueba fin de sesión"); } catch (AutorizacionException ex) { msg = ex.Message; }
                if (msg != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null) throw new Exception("Autorizacion no cerró la sesión con el motivo del servidor: " + (msg ?? "(sin excepción)"));

                // c) Tope absoluto de 12 h con actividad continua y renovaciones aceptadas: bloqueo inmediato con su motivo.
                SesionOperador.RenovadorSesionServidor = t => true;
                SesionOperador.Iniciar(op, t0);
                TimeSpan paso = TimeSpan.FromMinutes(9);
                for (DateTime t = t0.Add(paso); t < t0.AddHours(12); t = t.Add(paso))
                {
                    _reloj = t;
                    if (!SesionOperador.RegistrarActividad(t)) throw new Exception("Se cerró antes del tope con actividad a las " + (t - t0));
                }
                if (Disparar(monitor)) throw new Exception("El monitor bloqueó antes del tope de 12 h.");
                _reloj = t0.AddHours(12).AddSeconds(1);
                if (SesionOperador.RegistrarActividad(_reloj)) throw new Exception("RegistrarActividad renovó pasado el tope de 12 h.");
                if (SesionOperador.MotivoFinSesion != SesionOperador.MotivoFinTopeAbsoluto) throw new Exception("Motivo de tope inesperado: " + SesionOperador.MotivoFinSesion);
                if (!Disparar(monitor)) throw new Exception("El MonitorInactividad no disparó el bloqueo al alcanzar el tope de 12 h.");

                return "transitorio sin bloqueo; false del servidor -> monitor bloquea y Autorizacion cierra; tope 12 h -> monitor bloquea";
            }
            finally
            {
                SesionOperador.Cerrar();
                monitor.Dispose();
                SesionOperador.RenovadorSesionServidor = renovadorPrevio;
                SesionOperador.IntervaloRenovacionServidor = intervaloPrevio;
                SesionOperador.RestablecerRelojPorDefecto();
            }
        }
    }
}
'@, (New-Object System.Text.UTF8Encoding($false)))
            $coreDirFin = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
            $segFilesFin = Get-ChildItem -LiteralPath (Join-Path $coreDirFin "Seguridad") -Filter "*.cs" -File | ForEach-Object { $_.FullName }
            $finArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$finDll", "/r:$wbDll", "/r:$pcDll", "/r:$xamlDll",
                "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll",
                (Join-Path $coreDirFin "VigenciaCalculador.cs"), (Join-Path $coreDirFin "Asistencia.cs"), $monitorPath, $finHarness) + $segFilesFin
            $finOut = & $cscExe @finArgs 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $finDll)) {
                Assert-Check "Sesión (#39 R2): rechazo de la renovación o tope de 12 h bloquean la app con el MonitorInactividad de producción" $false "Error compilando: $($finOut -join '; ')"
            } else {
                $finAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($finDll))
                $finDet = $null; $finOk = $false
                try { $finDet = [string]$finAsm.GetType("Gym_System.Tests.FinSesionAppTest").GetMethod("Ejecutar").Invoke($null, $null); $finOk = $true }
                catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $finDet = $e.GetType().Name + ": " + $e.Message }
                Assert-Check "Sesión (#39 R2): rechazo de la renovación o tope de 12 h bloquean la app con el MonitorInactividad de producción (mismo flujo que la inactividad); un fallo transitorio no" $finOk $finDet
            }
        } finally {
            Remove-Item -LiteralPath $finTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "Sesión (#39 R2): rechazo de la renovación o tope de 12 h bloquean la app con el MonitorInactividad de producción" $false "Falta csc.exe o MonitorInactividad.cs"
    }

    # ---------------------------------------------------------
    # Sección 3: SQL Server en vivo
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: Pruebas SQL Server en vivo (-SqlServerInstance / -RequireSql) ---" -ForegroundColor Yellow

    if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
        if ($RequireSql) {
            Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se indicó -RequireSql sin -SqlServerInstance."
        } else {
            Write-Host "[SKIP] Pruebas SQL en vivo omitidas (no se indicó -SqlServerInstance). En CI se ejecutan con -RequireSql." -ForegroundColor DarkYellow
            Write-Host "       powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-asistencia.ps1 -SqlServerInstance '(localdb)\MSSQLLocalDB' -RequireSql" -ForegroundColor DarkYellow
        }
    } else {
        $suffix = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $testDbName = "SistemaGimnasio_TestAsis_$suffix"
        $cleanDbName = "SistemaGimnasio_TestAsisClean_$suffix"
        $rollbackDbName = "SistemaGimnasio_TestAsisRb_$suffix"
        $runtimeLogin = "GymAppAsisRt_$suffix"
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

        # Conexión sin pool para EXECUTE AS USER (una conexión impersonada no puede volver al pool).
        $impersonatedBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($adminDbBuilder.ConnectionString)
        $impersonatedBuilder["Pooling"] = $false
        $impersonatedBuilder["Connect Timeout"] = 5

        $createdDbs = New-Object System.Collections.Generic.List[string]
        $loginCreated = $false
        $isIntegratedOnly = $false

        try {
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
            $masterConn.Open()
            try {
                $isIntegratedOnly = ([int](Invoke-SqlScalar -Connection $masterConn -Sql "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS INT);") -eq 1)
                foreach ($db in @($testDbName, $cleanDbName, $rollbackDbName)) {
                    [void](Invoke-SqlScalar -Connection $masterConn -Sql "CREATE DATABASE [$db];")
                    $createdDbs.Add($db)
                }
                [void](Invoke-SqlScalar -Connection $masterConn -Sql ("CREATE LOGIN [$runtimeLogin] WITH PASS" + "WORD = N'$claveRuntime', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;"))
                $loginCreated = $true
            } finally {
                $masterConn.Close()
                $masterConn.Dispose()
            }

            # 3a. Instalación limpia + 004 sobre esquema completo con rol existente (concede permisos)
            $cleanConn = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
            $cleanConn.Open()
            try {
                $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$cleanDbName];")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $schemaIsolated

                $cleanOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias') AND delete_referential_action = 2)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_ManualConOperador')
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc' AND object_id = OBJECT_ID(N'dbo.Asistencias'))
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: instalación limpia de database/SistemaGimnasio.sql crea dbo.Asistencias" $cleanOk "Tabla, FK ON DELETE SET NULL, CHECK manual e índice de ventana presentes"

                $chkSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
BEGIN TRY
    INSERT INTO dbo.Miembros (nombre, fechaRegistro) VALUES (N'Socio Check', SYSDATETIME());
    DECLARE @m BIGINT = SCOPE_IDENTITY();
    BEGIN TRY INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@m, N'MANUAL', N'Socio Check'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
    BEGIN TRY INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@m, N'OTRO', N'Socio Check'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
    INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@m, N'HUELLA', N'Socio Check');
    IF EXISTS (SELECT 1 FROM dbo.Asistencias WHERE IdMiembro = @m AND ABS(DATEDIFF(SECOND, FechaHora, SYSDATETIME())) < 60 AND ABS(DATEDIFF(SECOND, FechaUtc, SYSUTCDATETIME())) < 60) SET @ok += 1;
    DELETE FROM dbo.Asistencias WHERE IdMiembro = @m;
    DELETE FROM dbo.Miembros WHERE id = @m;
END TRY BEGIN CATCH SET @ok = -100; END CATCH;
SELECT @ok;
"@
                $chkOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql $chkSql) -eq 3)
                Assert-Check "SQL: CHECKs rechazan manual sin operador/motivo y origen inválido; defaults usan hora del servidor" $chkOk "CK_Asistencias_ManualConOperador, CK_Asistencias_Origen y DEFAULT SYSDATETIME/SYSUTCDATETIME"

                # Tabla de una versión previa de 004 (Origen NVARCHAR(10), sin CONTINGENCIA ni FechaRegistroUtc): la 004 actual la amplía.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql @"
DROP TABLE dbo.Asistencias;
CREATE TABLE dbo.Asistencias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMiembro BIGINT NULL, FechaHora DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(), FechaUtc DATETIME2(3) NOT NULL DEFAULT SYSUTCDATETIME(),
    Origen NVARCHAR(10) NOT NULL, OperadorId BIGINT NULL, OperadorUsuario NVARCHAR(50) NULL, Motivo NVARCHAR(300) NULL, NombreSocioHistorico NVARCHAR(100) NOT NULL,
    CONSTRAINT CK_Asistencias_Origen CHECK (Origen IN (N'HUELLA', N'MANUAL')),
    CONSTRAINT CK_Asistencias_ManualConOperador CHECK (Origen <> N'MANUAL' OR (OperadorId IS NOT NULL AND Motivo IS NOT NULL)),
    CONSTRAINT FK_Asistencias_Miembro FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id) ON DELETE SET NULL);
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, NombreSocioHistorico) VALUES ('2026-11-01T04:00:00', '2026-11-01T10:00:00', N'HUELLA', N'Entrada previa');
"@)
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                $upgradeOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
IF COL_LENGTH(N'dbo.Asistencias', N'Origen') = 40 AND COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NOT NULL AND COL_LENGTH(N'dbo.Asistencias', N'RequiereRevision') IS NOT NULL AND (SELECT COUNT(*) FROM dbo.Asistencias) = 1
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa' AND FechaRegistroUtc = '2026-11-01T10:00:00' AND FechaUtc = '2026-11-01T10:00:00' AND RequiereRevision = 0) SET @ok += 1;
DECLARE @op BIGINT = (SELECT TOP 1 id FROM dbo.Operadores);
IF @op IS NULL BEGIN INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'admin.upg', N'Admin Upgrade', N'admin', N'H', N'S'); SET @op = SCOPE_IDENTITY(); END;
BEGIN TRY INSERT INTO dbo.Asistencias (Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico) VALUES (N'CONTINGENCIA', @op, N'admin.upg', N'Hoja de contingencia 1', N'Socio Upg'); SET @ok += 1; END TRY BEGIN CATCH END CATCH;
BEGIN TRY INSERT INTO dbo.Asistencias (Origen, NombreSocioHistorico) VALUES (N'CONTINGENCIA', N'Sin operador'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
SELECT @ok;
"@) -eq 3)
                Assert-Check "SQL: 004 sobre una versión previa de la tabla amplía Origen, deriva FechaRegistroUtc de la fecha existente (no la de migración) y añade CHECKs con CONTINGENCIA" $upgradeOk "La fila previa conserva FechaUtc=FechaRegistroUtc=2026-11-01 10:00; CONTINGENCIA con operador y motivo se acepta, sin operador se rechaza"

                # Doble ejecución sobre la tabla YA actualizada (sin borrarla), ahora con el rol existente.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "CREATE ROLE [rl_GymAppRuntime];")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                $rerunOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.Asistencias) = 2 AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa' AND FechaRegistroUtc = '2026-11-01T10:00:00') AND OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento', N'TR') IS NOT NULL AND EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G') THEN 1 ELSE 0 END;") -eq 1)
                Assert-Check "SQL: 004 dos veces más sobre la tabla actualizada es idempotente (filas y fechas intactas, procedimiento, trigger y EXECUTE)" $rerunOk "Comprobado sin borrar la tabla"
                $permOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND (
    SELECT COUNT(*) FROM sys.database_permissions p
    WHERE p.major_id = OBJECT_ID(N'dbo.Asistencias') AND p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      AND ((p.permission_name IN (N'SELECT', N'INSERT') AND p.state = 'G') OR (p.permission_name IN (N'UPDATE', N'DELETE') AND p.state = 'D'))
) = 4 THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: migración 004 (2 ejecuciones) sobre esquema completo concede SELECT/INSERT y DENY UPDATE/DELETE al rol existente" $permOk "Idempotente y con permisos append-only"

                # Reparación exacta (#39 R1): reproducir el DDL de la 004 anterior (ALTER TABLE ADD FechaRegistroUtc DEFAULT SYSUTCDATETIME())
                # con una fila antigua, una fila < 60 s (15 s antes del DDL) y una CONTINGENCIA correcta con espera larga de bloqueo (95 s tras auditoría).
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DELETE FROM dbo.Asistencias;
ALTER TABLE dbo.Asistencias DROP CONSTRAINT DF_Asistencias_FechaRegistroUtc;
ALTER TABLE dbo.Asistencias DROP COLUMN FechaRegistroUtc;
DECLARE @RecienteUtc DATETIME2(3) = DATEADD(SECOND, -15, SYSUTCDATETIME());
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, NombreSocioHistorico) VALUES
    ('2026-11-01T04:00:00', '2026-11-01T10:00:00', N'HUELLA', N'Entrada previa antigua'),
    (DATEADD(SECOND, -15, SYSDATETIME()), @RecienteUtc, N'HUELLA', N'Entrada previa <60s');
-- DDL exacto de la 004 anterior defectuosa: estampa la misma marca de migración en ambas filas (incluida la de <60 s).
ALTER TABLE dbo.Asistencias
    ADD FechaRegistroUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaRegistroUtc DEFAULT (SYSUTCDATETIME());
DECLARE @op BIGINT = (SELECT TOP 1 id FROM dbo.Operadores);
-- Fila de contingencia posterior que esperó 95 s por un bloqueo (auditoría 10:00:00, FechaRegistroUtc 10:01:35): hora correcta, NO debe tocarse.
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES ('2026-11-05T03:00:00', '2026-11-05T09:00:00', N'CONTINGENCIA', @op, N'admin.upg', N'Hoja espera larga bloqueo', N'Contingencia Espera Larga', '2026-11-05T10:01:35');
DECLARE @idEspera BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
VALUES ('2026-11-05T10:00:00', @op, N'admin.upg', N'admin', N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @idEspera, N'Hoja espera larga bloqueo', N'SocioId=1; Decision=Admitir; Resultado=REGISTRADA; Revision=NO', N'EXITOSO', '2026-Q4');
-- También dos filas estampadas con una marca conocida de 004 (2026-12-01 12:00) para probar el procedimiento DBA explícito.
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES ('2026-11-01T03:00:00', '2026-11-01T09:00:00', N'CONTINGENCIA', @op, N'admin.upg', N'Hoja de contingencia 7', N'Contingencia Auditada', '2026-12-01T12:00:00');
DECLARE @idAud BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
VALUES ('2026-11-02T08:00:05', @op, N'admin.upg', N'admin', N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @idAud, N'Hoja de contingencia 7', N'SocioId=1; Decision=Admitir; Resultado=REGISTRADA; Revision=NO', N'EXITOSO', '2026-Q4');
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES ('2026-11-01T04:00:00', '2026-11-01T10:00:00', N'CONTINGENCIA', @op, N'admin.upg', N'Hoja de contingencia 8', N'Contingencia Sin Auditoria', '2026-12-01T12:00:00');
-- Entrada MANUAL legítima registrada en los primeros instantes tras el DDL, con la MISMA marca (FechaUtc = FechaRegistroUtc = marca): nunca debe tocarse.
DECLARE @Marca DATETIME2(3) = (SELECT TOP 1 FechaRegistroUtc FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa antigua');
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES (SYSDATETIME(), @Marca, N'MANUAL', @op, N'admin.upg', N'Entrada manual legítima', N'Manual Primeros Segundos', @Marca);
SELECT 1;
"@)
                $marca004 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa antigua';")
                # a) Sin marca fijada por el DBA: la 006 (dos veces) NO repara ni adivina, y no graba estado que bloquee una reparación posterior.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'Migracion006_ReparacionFechaRegistroUtc', N'SIN_MARCA_004'); SELECT 1;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $sinMarcaOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN
    (SELECT COUNT(*) FROM dbo.Asistencias WHERE NombreSocioHistorico IN (N'Entrada previa antigua', N'Entrada previa <60s', N'Manual Primeros Segundos') AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) = N'$marca004') = 3
    AND NOT EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Clave = N'Migracion006_ReparacionFechaRegistroUtc')
    AND NOT EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Valor = N'SIN_MARCA_004')
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL (#39 R2): sin marca de la 004 fijada por el DBA, la 006 no repara ni adivina (filas estampadas y manual legítima intactas) y no deja SIN_MARCA_004 ni otro estado que bloquee" $sinMarcaOk "Marca real $marca004 sin aplicar tras 2 ejecuciones"

                # b) Con la marca explícita: repara solo coincidencias exactas; c) reejecutar es idempotente.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'Migracion004_MarcaFechaRegistroUtc', N'$marca004'); SELECT 1;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $estadoSql = @"
SELECT CASE WHEN
    EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa antigua' AND FechaRegistroUtc = '2026-11-01T10:00:00')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa <60s' AND FechaRegistroUtc = FechaUtc AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) <> N'$marca004')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Manual Primeros Segundos' AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) = N'$marca004' AND CONVERT(NVARCHAR(30), FechaUtc, 126) = N'$marca004')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Espera Larga' AND FechaRegistroUtc = '2026-11-05T10:01:35')
    AND (SELECT COUNT(*) FROM dbo.Asistencias) = 6
THEN 1 ELSE 0 END;
"@
                $conMarcaOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoSql) -eq 1)
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $idemOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoSql) -eq 1)
                Assert-Check "SQL (#39 R2): con la marca explícita del DBA, la 006 repara solo coincidencias exactas (antigua y < 60 s), deja intactas la manual legítima de los primeros segundos y la contingencia con espera larga, y reejecutar es idempotente" ($conMarcaOk -and $idemOk) "con marca=$conMarcaOk; reejecución=$idemOk"

                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "DECLARE @rep INT; EXEC dbo.usp_Asistencia_RepararFechaRegistroUtc @MarcaMigracion004Utc = '2026-12-01T12:00:00', @FilasReparadas = @rep OUTPUT; SELECT @rep;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $repOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN
    EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Auditada' AND FechaRegistroUtc = '2026-11-02T08:00:05')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Sin Auditoria' AND FechaRegistroUtc = '2026-12-01T12:00:00')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Manual Primeros Segundos' AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) = N'$marca004')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Espera Larga' AND FechaRegistroUtc = '2026-11-05T10:01:35')
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL (#39 R1): el procedimiento DBA con marca explícita recupera la contingencia auditada, deja la que no tiene auditoría y no toca filas correctas al reejecutar la 006" $repOk "Auditada recuperada; sin auditoría y espera larga intactas"

                # 008 (#47): autorización dentro de la transacción y login sin enumeración (dos veces, idempotente); las pruebas
                # R2 siguientes deben seguir pasando con sus procedimientos.
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig008Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig008Text

                # R2 #2: usp_SesionOperador_Abrir compara e inserta el token en la MISMA transacción con la fila del operador bloqueada.
                # Con READ_COMMITTED_SNAPSHOT (lectura sin bloqueo), un restablecimiento en curso y confirmado mientras se abre la sesión
                # con la clave anterior no debe dejar una sesión válida: Abrir espera al reset y falla con 50080.
                $cleanConn.Close()
                Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "ALTER DATABASE [$cleanDbName] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;"
                $cleanConn.Open()
                $tokConcAdmin = [byte[]](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES
    (N'conc.admin', N'Conc Admin', N'admin', N'H_CONC_ADMIN', N'S1'),
    (N'conc.obj', N'Conc Objetivo', N'recepcion', N'H_CONC_VIEJO', N'S2'),
    (N'conc.obj2', N'Conc Admin Reset', N'admin', N'H_OBJ2_VIEJO', N'S3');
DECLARE @t VARBINARY(32), @o BIGINT, @r NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'conc.admin', @ClaveHash = N'H_CONC_ADMIN', @TokenSesion = @t OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT;
SELECT @t;
"@)
                $objId = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT id FROM dbo.Operadores WHERE usuario = N'conc.obj';")
                $connB = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $connA = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $concDetalle = ""; $concOk = $false
                try {
                    $connB.Open(); $connA.Open()
                    $rcsi = [int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE name = DB_NAME();")
                    $txB = $connB.BeginTransaction()
                    $cmdB = $connB.CreateCommand(); $cmdB.Transaction = $txB; $cmdB.CommandType = [System.Data.CommandType]::StoredProcedure
                    $cmdB.CommandText = "dbo.usp_Operador_RestablecerClave"
                    [void]$cmdB.Parameters.Add("@TokenSesion", [System.Data.SqlDbType]::VarBinary, 32); $cmdB.Parameters["@TokenSesion"].Value = $tokConcAdmin
                    [void]$cmdB.Parameters.AddWithValue("@OperadorId", $objId)
                    [void]$cmdB.Parameters.AddWithValue("@ClaveHash", "H_CONC_NUEVO")
                    [void]$cmdB.Parameters.AddWithValue("@ClaveSal", "S2N")
                    [void]$cmdB.Parameters.AddWithValue("@ClaveIteraciones", 600000)
                    [void]$cmdB.Parameters.AddWithValue("@ClaveAlgoritmo", "PBKDF2-SHA256")
                    [void]$cmdB.Parameters.AddWithValue("@RequiereCambioClave", $false)
                    $pActB = $cmdB.Parameters.Add("@Actualizado", [System.Data.SqlDbType]::Bit); $pActB.Direction = [System.Data.ParameterDirection]::Output
                    [void]$cmdB.ExecuteNonQuery()

                    $cmdA = $connA.CreateCommand(); $cmdA.CommandType = [System.Data.CommandType]::StoredProcedure; $cmdA.CommandTimeout = 60
                    $cmdA.CommandText = "dbo.usp_SesionOperador_Abrir"
                    [void]$cmdA.Parameters.AddWithValue("@Usuario", "conc.obj")
                    [void]$cmdA.Parameters.AddWithValue("@ClaveHash", "H_CONC_VIEJO")
                    $pTokA = $cmdA.Parameters.Add("@TokenSesion", [System.Data.SqlDbType]::VarBinary, 32); $pTokA.Direction = [System.Data.ParameterDirection]::Output
                    $pOidA = $cmdA.Parameters.Add("@OperadorId", [System.Data.SqlDbType]::BigInt); $pOidA.Direction = [System.Data.ParameterDirection]::Output
                    $pRolA = $cmdA.Parameters.Add("@Rol", [System.Data.SqlDbType]::NVarChar, 20); $pRolA.Direction = [System.Data.ParameterDirection]::Output
                    $taskA = $cmdA.ExecuteNonQueryAsync()
                    $esperoAlReset = -not $taskA.Wait(1500)
                    $txB.Commit()
                    $errA = $null
                    try { [void]$taskA.Wait(60000) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $errA = $e }
                    $abiertas = [int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.SesionesOperador WHERE OperadorId = $objId AND CerradaUtc IS NULL;")
                    $concOk = ($rcsi -eq 1) -and ($errA -is [System.Data.SqlClient.SqlException]) -and ($errA.Number -eq 50080) -and ($abiertas -eq 0)
                    $concDetalle = "RCSI=$rcsi; Abrir esperó al reset=$esperoAlReset; error=$(if ($errA) { $errA.GetType().Name + ' ' + $errA.Number } else { 'ninguno (sesión emitida con la clave anterior)' }); sesiones abiertas del operador=$abiertas"
                } finally {
                    $connA.Close(); $connA.Dispose(); $connB.Close(); $connB.Dispose()
                }
                Assert-Check "SQL (#39 R2): un restablecimiento confirmado mientras se abre sesión con la clave anterior (RCSI) no deja sesión válida: Abrir compara e inserta bajo UPDLOCK/HOLDLOCK y falla con 50080" $concOk $concDetalle

                # R2 #3: tras un restablecimiento con cambio obligatorio, la sesión del admin afectado no puede ejecutar operaciones
                # privilegiadas en el servidor (50078) hasta cambiar su clave; sí puede renovar, leer su cuenta y cambiar la clave propia.
                $reqRes = [int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DECLARE @ok INT = 0, @act BIT, @newId BIGINT, @vig BIT, @exp DATETIME2(3);
DECLARE @tAdm VARBINARY(32), @tObj VARBINARY(32), @o BIGINT, @r NVARCHAR(20), @req BIT;
DECLARE @obj2 BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'conc.obj2');
DECLARE @aid BIGINT, @ya BIT, @fhe DATETIME2(3), @fhr DATETIME2(3);
DECLARE @ahora DATETIME2(3) = SYSUTCDATETIME();
DECLARE @fUtc DATETIME2(3) = DATEADD(MINUTE, -60, @ahora), @iUtc DATETIME2(3) = DATEADD(MINUTE, -120, @ahora), @finUtc DATETIME2(3) = DATEADD(MINUTE, -30, @ahora);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'conc.admin', @ClaveHash = N'H_CONC_ADMIN', @TokenSesion = @tAdm OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT;
EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tAdm, @OperadorId = @obj2, @ClaveHash = N'H_OBJ2_TEMP', @ClaveSal = N'S3T', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 1, @Actualizado = @act OUTPUT;
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'conc.obj2', @ClaveHash = N'H_OBJ2_TEMP', @TokenSesion = @tObj OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT, @RequiereCambioClave = @req OUTPUT;
IF @tObj IS NOT NULL AND @req = 1 SET @ok += 1;
BEGIN TRY EXEC dbo.usp_Operador_Crear @TokenSesion = @tObj, @Usuario = N'req.nuevo', @NombreCompleto = N'Req Nuevo', @Rol = N'admin', @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @NuevoOperadorId = @newId OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_ActualizarPerfil @TokenSesion = @tObj, @OperadorId = $objId, @NombreCompleto = N'Escalado', @Rol = N'admin', @Activo = 1, @Actualizado = @act OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tObj, @OperadorId = $objId, @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @Actualizado = @act OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_Listar @TokenSesion = @tObj; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tObj, @OperadorId = $objId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tObj, @IdMiembro = 1, @FechaUtc = @fUtc, @InicioUtc = @iUtc, @FinUtc = @finUtc,
        @ZonaHorariaPuesto = N'UTC', @VentanaSegundos = 300, @Motivo = N'Hoja de prueba R2', @NombreSocio = N'Socio', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @aid OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fhe OUTPUT, @FechaHoraRegistrada = @fhr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
CREATE TABLE #propia (id BIGINT, usuario NVARCHAR(50), nombreCompleto NVARCHAR(120), rol NVARCHAR(20), activo BIT, req BIT, fc DATETIME2(0), fa DATETIME2(0) NULL, ua DATETIME2(0) NULL);
INSERT INTO #propia EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tObj, @OperadorId = @obj2;
IF EXISTS (SELECT 1 FROM #propia WHERE id = @obj2 AND req = 1) SET @ok += 1;
EXEC dbo.usp_SesionOperador_Renovar @TokenSesion = @tObj, @Vigente = @vig OUTPUT, @ExpiraUtc = @exp OUTPUT;
IF @vig = 1 AND DATEDIFF(SECOND, SYSUTCDATETIME(), @exp) BETWEEN 700 AND 721 SET @ok += 1;
EXEC dbo.usp_Operador_CambiarClavePropia @TokenSesion = @tObj, @ClaveHashActual = N'H_OBJ2_TEMP', @ClaveHashNueva = N'H_OBJ2_DEFINITIVA', @ClaveSalNueva = N'S3D', @ClaveIteracionesNueva = 600000, @ClaveAlgoritmoNueva = N'PBKDF2-SHA256', @Actualizado = @act OUTPUT;
BEGIN TRY
    EXEC dbo.usp_Operador_Crear @TokenSesion = @tObj, @Usuario = N'req.nuevo', @NombreCompleto = N'Req Nuevo', @Rol = N'recepcion', @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 1, @NuevoOperadorId = @newId OUTPUT;
    IF @act = 1 AND @newId IS NOT NULL SET @ok += 1;
END TRY BEGIN CATCH END CATCH;
SELECT @ok;
"@)
                Assert-Check "SQL (#39 R2): tras restablecer a un admin con cambio obligatorio, su sesión es rechazada (50078) en Crear, ActualizarPerfil, RestablecerClave, Listar, ObtenerPorId ajeno y contingencia; puede leer su cuenta, renovar (12 min) y cambiar su clave, y después opera" ($reqRes -eq 10) "$reqRes/10 condiciones"

                # #47: la contingencia, el cambio propio de clave y la gestión de operadores validan la sesión DENTRO de su
                # transacción, con la fila del operador y la de la sesión bloqueadas (008). Con RCSI, un restablecimiento hecho en
                # otro puesto y confirmado mientras la operación espera la rechaza; nunca se confirma con la sesión ya revocada.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
IF NOT EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio') EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'UTC';
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Carrera 47', N'Activo', GETDATE());
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES
    (N'c47.admin', N'Admin 47', N'admin', N'H_C47_ADMIN', N'S47A'),
    (N'c47.obj', N'Admin Objetivo 47', N'admin', N'H_C47_OBJ', N'S47O'),
    (N'c47.rec', N'Recepcion 47', N'recepcion', N'H_C47_REC', N'S47R');
SELECT 1;
"@)
                $abrir47 = {
                    param([string]$u, [string]$h)
                    ,([byte[]](Invoke-SqlScalar -Connection $cleanConn -Sql "SET NOCOUNT ON; DECLARE @t VARBINARY(32), @o BIGINT, @r NVARCHAR(20); EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'$u', @ClaveHash = N'$h', @TokenSesion = @t OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT; SELECT @t;"))
                }
                $carrera47 = {
                    # B restablece la clave de $objetivo en una transacción abierta; A ejecuta $sqlA con el token de $objetivo,
                    # debe esperar al COMMIT de B y fallar con $errorEsperado.
                    param([byte[]]$tokAdmin, [string]$objetivo, [byte[]]$tokObjetivo, [string]$sqlA, [int]$errorEsperado)
                    $idObj = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT id FROM dbo.Operadores WHERE usuario = N'$objetivo';")
                    $cB = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                    $cA = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                    try {
                        $cB.Open(); $cA.Open()
                        $tB = $cB.BeginTransaction()
                        $kB = $cB.CreateCommand(); $kB.Transaction = $tB
                        $kB.CommandText = "DECLARE @act BIT; EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tok, @OperadorId = $idObj, @ClaveHash = N'H_RESET_47', @ClaveSal = N'SR47', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 1, @Actualizado = @act OUTPUT;"
                        [void]$kB.Parameters.Add("@tok", [System.Data.SqlDbType]::VarBinary, 32); $kB.Parameters["@tok"].Value = $tokAdmin
                        [void]$kB.ExecuteNonQuery()
                        $kA = $cA.CreateCommand(); $kA.CommandTimeout = 60; $kA.CommandText = $sqlA
                        [void]$kA.Parameters.Add("@tok", [System.Data.SqlDbType]::VarBinary, 32); $kA.Parameters["@tok"].Value = $tokObjetivo
                        $task = $kA.ExecuteNonQueryAsync()
                        $espero = -not $task.Wait(1500)
                        $tB.Commit()
                        $err = $null
                        try { [void]$task.Wait(60000) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $err = $e }
                        $num = if ($err -is [System.Data.SqlClient.SqlException]) { $err.Number } else { 0 }
                        return [pscustomobject]@{ Ok = ($espero -and $num -eq $errorEsperado); Detalle = "esperó al restablecimiento=$espero; error=$(if ($err) { $err.GetType().Name + ' ' + $num } else { 'ninguno (la operación se confirmó con la sesión revocada)' })" }
                    } finally {
                        $cA.Close(); $cA.Dispose(); $cB.Close(); $cB.Dispose()
                    }
                }
                $tok47Admin = & $abrir47 'c47.admin' 'H_C47_ADMIN'
                $tok47Obj = & $abrir47 'c47.obj' 'H_C47_OBJ'
                $tok47Rec = & $abrir47 'c47.rec' 'H_C47_REC'
                $idSocio47 = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT MAX(id) FROM dbo.Miembros WHERE nombre = N'Socio Carrera 47';")
                $zona47 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';")
                $sqlCont47 = @"
DECLARE @aid BIGINT, @ya BIT, @fhe DATETIME2(3), @fhr DATETIME2(3), @ahora DATETIME2(3) = SYSUTCDATETIME();
DECLARE @fU DATETIME2(3) = DATEADD(MINUTE, -60, @ahora), @iU DATETIME2(3) = DATEADD(MINUTE, -120, @ahora), @fin DATETIME2(3) = DATEADD(MINUTE, -30, @ahora);
EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tok, @IdMiembro = $idSocio47, @FechaUtc = @fU, @InicioUtc = @iU, @FinUtc = @fin,
    @ZonaHorariaPuesto = N'$($zona47.Replace("'", "''"))', @VentanaSegundos = 300, @Motivo = N'Hoja carrera 47', @NombreSocio = N'Socio Carrera 47', @Decision = N'Admitir', @RequiereRevision = 0,
    @AsistenciaId = @aid OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fhe OUTPUT, @FechaHoraRegistrada = @fhr OUTPUT;
"@
                $r47Cont = & $carrera47 $tok47Admin 'c47.obj' $tok47Obj $sqlCont47 50097
                $sinFila47 = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.Asistencias WHERE Motivo = N'Hoja carrera 47';") -eq 0) -and
                    ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND motivo = N'Hoja carrera 47';") -eq 0)
                Assert-Check "SQL (#47): con RCSI, la contingencia de un admin cuya clave se restablece en otro puesto espera al COMMIT del restablecimiento y se rechaza (50097) sin fila ni auditoría" ($r47Cont.Ok -and $sinFila47) "$($r47Cont.Detalle); sin fila ni auditoría=$sinFila47"

                $sqlCambio47 = "DECLARE @act BIT; EXEC dbo.usp_Operador_CambiarClavePropia @TokenSesion = @tok, @ClaveHashActual = N'H_C47_REC', @ClaveHashNueva = N'H_C47_PROPIA', @ClaveSalNueva = N'SP47', @ClaveIteracionesNueva = 600000, @ClaveAlgoritmoNueva = N'PBKDF2-SHA256', @Actualizado = @act OUTPUT;"
                $r47Cambio = & $carrera47 $tok47Admin 'c47.rec' $tok47Rec $sqlCambio47 50084
                $prevalece47 = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.Operadores WHERE usuario = N'c47.rec' AND claveHash = N'H_RESET_47' AND requiereCambioClave = 1;") -eq 1)
                Assert-Check "SQL (#47): con RCSI, el cambio propio con la clave anterior mientras un admin la restablece espera y se rechaza (50084); prevalece el restablecimiento" ($r47Cambio.Ok -and $prevalece47) "$($r47Cambio.Detalle); prevalece el restablecimiento=$prevalece47"

                # #47: la sal ficticia (cuenta inexistente o inactiva) usa las iteraciones de la mayoría de las cuentas activas, no un
                # 600000 fijo que delataría a las cuentas con más iteraciones.
                $iterFalsas = [int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
UPDATE dbo.Operadores SET activo = 0 WHERE activo = 1 AND usuario NOT LIKE N'c47.%';
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones) VALUES
    (N'c47.iter1', N'Iteraciones Uno', N'recepcion', N'H_IT1', N'SI1', 900000),
    (N'c47.iter2', N'Iteraciones Dos', N'recepcion', N'H_IT2', N'SI2', 900000),
    (N'c47.iter3', N'Iteraciones Tres', N'recepcion', N'H_IT3', N'SI3', 900000),
    (N'c47.iter4', N'Iteraciones Cuatro', N'recepcion', N'H_IT4', N'SI4', 900000);
DECLARE @s NVARCHAR(128), @i1 INT, @i2 INT, @a NVARCHAR(40), @e BIT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'no.existe.47', @ClaveSal = @s OUTPUT, @ClaveIteraciones = @i1 OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
UPDATE dbo.Operadores SET activo = 0 WHERE usuario = N'c47.iter4';
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'c47.iter4', @ClaveSal = @s OUTPUT, @ClaveIteraciones = @i2 OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
SELECT CASE WHEN @i1 = 900000 AND @i2 = 900000 AND @e = 1 AND @s <> N'SI4' AND LEN(@s) = 44 THEN 1 ELSE 0 END;
"@)
                Assert-Check "SQL (#47): la sal ficticia de cuentas inexistentes o inactivas usa las iteraciones de la mayoría de las cuentas activas (900000 en la prueba)" ($iterFalsas -eq 1) "resultado=$iterFalsas"
            } finally {
                $cleanConn.Close()
                $cleanConn.Dispose()
            }

            # 3b. Rollback atómico de 004 ante falla intermedia
            $rbConn = New-Object System.Data.SqlClient.SqlConnection($rollbackDbBuilder.ConnectionString)
            $rbConn.Open()
            try {
                [void](Invoke-SqlScalar -Connection $rbConn -Sql @"
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL);
CREATE TABLE dbo.Operadores (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY);
CREATE TABLE dbo.AuditoriaOperaciones (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY);
CREATE TABLE dbo.Asistencias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMiembro BIGINT NULL, FechaHora DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(), FechaUtc DATETIME2(3) NOT NULL DEFAULT SYSUTCDATETIME());
INSERT INTO dbo.Asistencias (IdMiembro) VALUES (999999);
ALTER TABLE dbo.Asistencias WITH NOCHECK ADD CONSTRAINT FK_Asistencias_Miembro FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id);
"@)
                $rbSqlError = $null
                try {
                    Invoke-SqlBatches -Connection $rbConn -SqlScript $mig004Text
                } catch {
                    $e = $_.Exception
                    while ($null -ne $e -and -not ($e -is [System.Data.SqlClient.SqlException])) { $e = $e.InnerException }
                    $rbSqlError = $e
                }
                # El fallo esperado es el 547 (conflicto de FOREIGN KEY) al recrear FK_Asistencias_Miembro por la fila huérfana.
                $rbFkFailure = ($null -ne $rbSqlError) -and
                    (@($rbSqlError.Errors | Where-Object { $_.Number -eq 547 -and $_.Message -match 'FK_Asistencias_Miembro' }).Count -ge 1)
                $rbClean = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND delete_referential_action = 0) AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc') AND COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NULL AND @@TRANCOUNT = 0 THEN 1 ELSE 0 END;") -eq 1)
                $rbDetalle = if ($null -eq $rbSqlError) { "sin SqlException" } else { "SqlException $($rbSqlError.Number): $($rbSqlError.Message)" }
                Assert-Check "SQL: migración 004 falla por la FK huérfana (547 en FK_Asistencias_Miembro) y se revierte completa" ($rbFkFailure -and $rbClean) "Fallo: $rbDetalle; FK original, sin índice ni FechaRegistroUtc añadidos"
            } finally {
                $rbConn.Close()
                $rbConn.Dispose()
            }

            # 3c. Base legada -> 001 + 002 + 003 + 004 (dos veces) + privilegios mínimos + datos sintéticos
            $adminConn = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
            $adminConn.Open()
            $adminOpId = 0L
            $recepOpId = 0L
            try {
                [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, telefono NVARCHAR(20) NULL, direccion NVARCHAR(200) NULL, edad INT NULL, estado NVARCHAR(20) NULL DEFAULT ('Activo'), fechaRegistro DATETIME NOT NULL, fechaInicio DATETIME NULL, fechaFin DATETIME NULL, idMembresia BIGINT NULL, huella NVARCHAR(MAX) NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL);
CREATE TABLE dbo.Visitas (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fecha DATETIME NOT NULL, precio DECIMAL(10,2) NOT NULL);
ALTER TABLE dbo.Miembros ADD CONSTRAINT FK_Miembro_Membresia FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);
ALTER TABLE dbo.Pagos ADD CONSTRAINT FK_Pago_Membresia FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id) ON DELETE CASCADE;
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Mensual Base', 1, 500.00, N'Meses');
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visitante Sintetico', '2026-06-01', 50.00);
"@)
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig001Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig002Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig003Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig005Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                # 009 (#59): índice filtrado de rechazos por huella; idempotente. Las pruebas SQL de #59 corren con él aplicado.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig009Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig009Text
                $mig009Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") -eq 1)
                Assert-Check "SQL (#59): la 009 aplicada dos veces deja un único índice filtrado IX_AuditoriaOperaciones_RechazoHuella" $mig009Ok "sys.indexes: una fila con has_filter = 1"
                # Preservación de datos (la 009 ya no cuenta filas globalmente): se quita el índice filtrado (como administrador), se insertan
                # filas marcadas SIN índice, se aplica la 009 y se comprueba que las filas siguen intactas y que el índice vuelve a existir.
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "IF EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella') DROP INDEX IX_AuditoriaOperaciones_RechazoHuella ON dbo.AuditoriaOperaciones; SELECT 1;")
                $mig009SinIndice = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella';") -eq 0)
                Assert-Check "SQL (#59): antes de reaplicar la 009 el índice filtrado no existe (la prueba parte de una base sin índice)" $mig009SinIndice "sys.indexes sin IX_AuditoriaOperaciones_RechazoHuella"
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre) VALUES (SYSUTCDATETIME(), N'sistema', N'sistema', N'ACCESO', N'ACCESO_RECHAZO_HUELLA', N'Socio', -59, N'Marcador009', N'SocioId=-59; Decision=Marcador009', N'DENEGADO', N'2026-Q1'), (SYSUTCDATETIME(), N'sistema', N'sistema', N'ACCESO', N'ACCESO_RECHAZO_HUELLA', N'Socio', -58, N'Marcador009b', N'SocioId=-58; Decision=Marcador009b', N'DENEGADO', N'2026-Q1'); SELECT 1;")
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig009Text
                $mig009Datos = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND ((entidadId = -59 AND motivo = N'Marcador009' AND detalle = N'SocioId=-59; Decision=Marcador009') OR (entidadId = -58 AND motivo = N'Marcador009b' AND detalle = N'SocioId=-58; Decision=Marcador009b'));") -eq 2)
                $mig009IndiceVuelve = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") -eq 1)
                Assert-Check "SQL (#59): aplicar la 009 sobre una tabla con filas y sin índice conserva las filas marcadas y crea el índice filtrado" ($mig009Datos -and $mig009IndiceVuelve) "dos filas marcadas intactas (entidadId -59 y -58) e índice con has_filter = 1"
                # Reejecutar la 004 después de la 006 no debe devolver el procedimiento a la versión vulnerable.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                # 008 (#47) dos veces; reejecutar la 006 después tampoco degrada sus procedimientos.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig008Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig008Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                $mig006Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND name = N'@TokenSesion')
    AND NOT EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND name IN (N'@OperadorId', N'@FechaHora', N'@InicioLocal', N'@FinLocal'))
    AND OBJECT_ID(N'dbo.usp_SesionOperador_Abrir', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_SesionOperador_Cerrar', N'P') IS NOT NULL
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL (#39): 006 dos veces y la 004 reejecutada después dejan el procedimiento sin parámetros de operador ni de hora local" $mig006Ok "@TokenSesion presente; @OperadorId/@FechaHora/@InicioLocal/@FinLocal ausentes"

                $migOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND (SELECT COUNT(*) FROM dbo.Visitas) = 1 AND (SELECT COUNT(*) FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND delete_referential_action = 2) = 1 THEN 1 ELSE 0 END;") -eq 1)
                Assert-Check "SQL: base legada con 001..004 (004 dos veces) crea dbo.Asistencias sin tocar dbo.Visitas" $migOk "Migración idempotente; pases de día intactos"

                $adminOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.asis', N'Admin SQL Asistencia', N'admin', N'HASH_ASIS_TEST', N'SAL_ASIS_TEST');")
                $recepOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.asis', N'Recepcion SQL Asistencia', N'recepcion', N'HASH_RECEP_ASIS', N'SAL_RECEP_ASIS');")

                [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
    (N'Socio Vigente', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Vence Hoy', N'Activo', '2026-01-01', DATEADD(DAY, -30, @Hoy), @Hoy, @Plan),
    (N'Socio Sin Plan', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Futuro', N'Activo', '2026-01-01', DATEADD(DAY, 2, @Hoy), DATEADD(DAY, 32, @Hoy), @Plan),
    (N'Socio Vencido Renueva', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan),
    (N'Socio Baja', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Concurrente 1', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Concurrente 2', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Concurrente 3', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Manual', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Manual Vencido', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Atomicidad', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Cascada', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Sin Plan Con Fecha', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), NULL),
    (N'Socio Contingencia', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Vencio Ayer', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan),
    (N'Socio Historial', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Sin Historial', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Identidad', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Orden Pagos', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Pago Historial', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Autocommit', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Rechazo Dedup', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Motivos', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Futuro', N'Activo', '2026-01-01', DATEADD(DAY, 2, @Hoy), DATEADD(DAY, 32, @Hoy), @Plan),
    (N'Socio Rechazo Auditoria', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Concurrente', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Retenido', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Planificador', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Planificador Falla', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan);
SELECT 1;
"@)

                $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                # Zona del gimnasio fijada por el DBA: la que coincide con la hora local del servidor (misma regla que el arnés C#).
                $offsetSrv = [int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT DATEDIFF(SECOND, SYSUTCDATETIME(), SYSDATETIME());")
                $zonaSrv = $null
                foreach ($z in @([TimeZoneInfo]::Local, [TimeZoneInfo]::Utc)) {
                    if ([Math]::Abs($z.GetUtcOffset([DateTime]::UtcNow).TotalSeconds - $offsetSrv) -lt 90) { $zonaSrv = $z.Id; break }
                }
                if (-not $zonaSrv) { throw "No se encontró una zona que coincida con la hora local del servidor SQL (desfase $offsetSrv s)." }
                [void](Invoke-SqlScalar -Connection $adminConn -Sql ("EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'" + $zonaSrv.Replace("'", "''") + "'; SELECT 1;"))

                $lpPermOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN (
    SELECT COUNT(*) FROM sys.database_permissions p
    WHERE p.major_id = OBJECT_ID(N'dbo.Asistencias') AND p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      AND ((p.permission_name IN (N'SELECT', N'INSERT') AND p.state = 'G') OR (p.permission_name IN (N'UPDATE', N'DELETE') AND p.state = 'D'))
) = 4 AND IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin') = 1 THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: Configure-SqlLeastPrivilege.sql deja dbo.Asistencias en SELECT/INSERT + DENY UPDATE/DELETE" $lpPermOk "rl_GymAppRuntime append-only en asistencia y login de prueba miembro del rol"

                $runtimeRawSql = @"
SET NOCOUNT ON;
DECLARE @Denegados INT = 0;
DECLARE @IdCascada BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Cascada');
INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@IdCascada, N'HUELLA', N'Socio Cascada');
DECLARE @IdAsis BIGINT = SCOPE_IDENTITY();
BEGIN TRY UPDATE dbo.Asistencias SET Origen = N'MANUAL' WHERE id = @IdAsis; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Asistencias WHERE id = @IdAsis; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
DELETE FROM dbo.Miembros WHERE id = @IdCascada;
DECLARE @CascadaOk INT = (SELECT COUNT(*) FROM dbo.Asistencias WHERE id = @IdAsis AND IdMiembro IS NULL AND NombreSocioHistorico = N'Socio Cascada');
SELECT CASE WHEN @Denegados = 2 AND @CascadaOk = 1 THEN 1 ELSE 0 END;
"@
                $rawOk = $false
                if (-not $isIntegratedOnly) {
                    $rtConn = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                    $rtConn.Open()
                    try { $rawOk = ([int](Invoke-SqlScalar -Connection $rtConn -Sql $runtimeRawSql) -eq 1) } finally { $rtConn.Close(); $rtConn.Dispose() }
                } else {
                    $rawOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$runtimeRawSql`nREVERT;") -eq 1)
                }
                $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB, solo Windows)" } else { "login SQL dedicado [$runtimeLogin]" }
                Assert-Check "SQL: el login restringido inserta asistencia, recibe 229 en UPDATE/DELETE y la baja del socio aplica SET NULL" $rawOk "Verificado con $modoAuth"

                # Función auxiliar: ejecuta un lote con el login restringido (o EXECUTE AS USER en LocalDB) y devuelve el escalar.
                $invokeRuntime = {
                    param([string]$sqlRt)
                    if (-not $isIntegratedOnly) {
                        $c = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $c.Open()
                        try { return (Invoke-SqlScalar -Connection $c -Sql $sqlRt) } finally { $c.Close(); $c.Dispose() }
                    } else {
                        return (Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$sqlRt`nREVERT;")
                    }
                }

                # Hueco cerrado en servidor: el rol de la app no puede crear filas CONTINGENCIA sin el procedimiento que valida y audita,
                # el operador sale de la sesión del servidor (no de un Id) y la hora local la deriva el servidor de la UTC.
                $contRawSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
DECLARE @m BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Autocommit');
DECLARE @AuditAntes BIGINT = (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA');
BEGIN TRY
    INSERT INTO dbo.Asistencias (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico)
    VALUES (@m, DATEADD(HOUR, -2, SYSDATETIME()), DATEADD(HOUR, -2, SYSUTCDATETIME()), N'CONTINGENCIA', $adminOpId, N'admin.sql.asis', N'Insert directo sin auditoria', N'Socio Autocommit');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50099 SET @ok += 1; END CATCH;
DECLARE @tA VARBINARY(32), @tR VARBINARY(32), @tX VARBINARY(32), @oid BIGINT, @rol NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = N'HASH_ASIS_TEST', @TokenSesion = @tA OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
IF DATALENGTH(@tA) = 32 AND @oid = $adminOpId AND @rol = N'admin' SET @ok += 1;
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tR OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
BEGIN TRY
    EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = N'hash_asis_test', @TokenSesion = @tX OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50080 AND @tX IS NULL SET @ok += 1; END CATCH;
DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio');
DECLARE @OtraZona NVARCHAR(128) = CASE WHEN @Zona = N'Pacific Standard Time' THEN N'UTC' ELSE N'Pacific Standard Time' END;
DECLARE @id BIGINT, @ya BIT, @fe DATETIME2(3), @fr DATETIME2(3);
DECLARE @f DATETIME2(3) = DATEADD(HOUR, -2, SYSUTCDATETIME());
DECLARE @i DATETIME2(3) = DATEADD(HOUR, -3, SYSUTCDATETIME());
DECLARE @x DATETIME2(3) = DATEADD(HOUR, -1, SYSUTCDATETIME());
DECLARE @fut DATETIME2(3) = DATEADD(MINUTE, 1, SYSUTCDATETIME());
-- Sesión de recepción: rechazo aunque el puesto diga ser el admin (no hay parámetro de operador que falsear).
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tR, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia R', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @ok += 1; END CATCH;
-- Sin token: rechazo.
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = NULL, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia N', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @ok += 1; END CATCH;
-- Hora futura.
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @fut, @InicioUtc = @i, @FinUtc = @fut, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia F', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50094 SET @ok += 1; END CATCH;
-- Entrada en el pasado con fin de caída futuro (caso separado de la hora futura).
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @fut, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia P', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50094 SET @ok += 1; END CATCH;
-- Zona del puesto distinta de la del servidor.
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @OtraZona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia Z', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50089 SET @ok += 1; END CATCH;
IF NOT EXISTS (SELECT 1 FROM dbo.Asistencias WHERE Origen = N'CONTINGENCIA')
    AND (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA') = @AuditAntes SET @ok += 1;
-- Admin con sesión del servidor y UTC pasada: la hora local registrada la deriva el servidor (nunca futura).
EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
    @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia A', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
    @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
DECLARE @LocalEsperada DATETIME2(3) = CONVERT(DATETIME2(3), (CAST(@f AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
DECLARE @LocalAhora DATETIME2(3) = CONVERT(DATETIME2(3), (SYSDATETIMEOFFSET() AT TIME ZONE @Zona));
IF @ya = 0 AND @fr = @LocalEsperada
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE id = @id AND Origen = N'CONTINGENCIA' AND FechaUtc = @f AND FechaHora = @LocalEsperada AND FechaHora < @LocalAhora
                AND OperadorId = $adminOpId AND OperadorUsuario = N'admin.sql.asis')
    AND (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND entidadId = @id AND operadorId = $adminOpId) = 1
    SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tA;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tR;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @x, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia C', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @ok += 1; END CATCH;
SELECT @ok;
"@
                $contEsperado = 11
                $contRes = [int](& $invokeRuntime $contRawSql)
                Assert-Check "SQL (#39): con el login restringido, INSERT directo CONTINGENCIA falla (50099); la sesión del servidor decide el operador (recepción, sin token y sesión cerrada -> 50097; clave errónea -> 50080); hora futura, fin de caída futuro (50094) y zona distinta (50089) se rechazan; la hora local la deriva el servidor" ($contRes -eq $contEsperado) "Verificado con $modoAuth; $contRes/$contEsperado condiciones"

                # Bloqueante 1: llamada directa en AUTOCOMMIT con la auditoría fallando -> no queda la asistencia.
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "ALTER TABLE dbo.AuditoriaOperaciones WITH NOCHECK ADD CONSTRAINT CK_Test39_FalloAuditoria CHECK (operacion <> N'ASISTENCIA_CONTINGENCIA'); SELECT 1;")
                try {
                    $autoRawSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
DECLARE @m BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Autocommit');
DECLARE @antes BIGINT = (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = @m);
DECLARE @tA VARBINARY(32), @oid BIGINT, @rol NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = N'HASH_ASIS_TEST', @TokenSesion = @tA OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio');
DECLARE @id BIGINT, @ya BIT, @fe DATETIME2(3), @fr DATETIME2(3);
DECLARE @f DATETIME2(3) = DATEADD(HOUR, -6, SYSUTCDATETIME());
DECLARE @i DATETIME2(3) = DATEADD(HOUR, -8, SYSUTCDATETIME());
DECLARE @x DATETIME2(3) = DATEADD(HOUR, -4, SYSUTCDATETIME());
IF @@TRANCOUNT = 0 SET @ok += 1;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia autocommit', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
IF @@TRANCOUNT = 0 SET @ok += 1;
IF (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = @m) = @antes SET @ok += 1;
-- Dentro de una transacción del llamador (punto de guardado) tampoco queda nada tras revertir.
BEGIN TRANSACTION;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @x, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia externa', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
IF (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = @m) = @antes SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tA;
SELECT @ok;
"@
                    $autoRes = [int](& $invokeRuntime $autoRawSql)
                } finally {
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "ALTER TABLE dbo.AuditoriaOperaciones DROP CONSTRAINT CK_Test39_FalloAuditoria; SELECT 1;")
                }
                Assert-Check "SQL (#39): llamada directa en autocommit con el login restringido y la auditoría fallando (547) no deja la asistencia; con transacción del llamador tampoco" ($autoRes -eq 6) "Verificado con $modoAuth; $autoRes/6 condiciones"

                $permRawSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
BEGIN TRY DECLARE @n INT = (SELECT COUNT(*) FROM dbo.SesionesOperador); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.SesionesOperador (OperadorId, TokenHash, ExpiraUtc, ExpiracionAbsolutaUtc) VALUES ($adminOpId, HASHBYTES('SHA2_256', N'falso'), DATEADD(MINUTE, 10, SYSUTCDATETIME()), DATEADD(HOUR, 12, SYSUTCDATETIME())); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ConfiguracionGimnasio SET Valor = N'UTC'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'UTC'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Asistencia_RepararFechaRegistroUtc @MarcaMigracion004Utc = '2026-12-01T12:00:00'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
IF EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio') SET @ok += 1;
SELECT @ok;
"@
                $permRes = [int](& $invokeRuntime $permRawSql)
                Assert-Check "SQL (#39): el login restringido no lee ni escribe dbo.SesionesOperador, no cambia la zona ni llama al SP DBA de reparación (229) y solo lee ConfiguracionGimnasio" ($permRes -eq 6) "Verificado con $modoAuth; $permRes/6 condiciones"

                # R1 #1: Con el login restringido, SELECT claveHash/claveSal/* falla (230), INSERT/UPDATE/DELETE directos en dbo.Operadores fallan (229),
                # obtener sal por SP no expone claveHash y no se puede abrir sesión de admin leyendo el hash ni gestionar operadores con token de recepción.
                $opsHardSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
-- 1) SELECT directo sobre columnas de credenciales falla con 230.
BEGIN TRY DECLARE @h NVARCHAR(256) = (SELECT TOP 1 claveHash FROM dbo.Operadores WHERE usuario = N'admin.sql.asis'); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @s NVARCHAR(128) = (SELECT TOP 1 claveSal FROM dbo.Operadores WHERE usuario = N'admin.sql.asis'); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @x INT = (SELECT COUNT(*) FROM (SELECT TOP 1 * FROM dbo.Operadores) AS q); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
-- 2) (#39 R2) Sin token admin tampoco se leen usuarios, roles ni estados: DENY SELECT sobre toda la tabla (229).
BEGIN TRY DECLARE @u NVARCHAR(50) = (SELECT TOP 1 usuario FROM dbo.Operadores WHERE rol = N'admin' AND activo = 1); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @n INT = (SELECT COUNT(*) FROM dbo.Operadores); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
-- 3) INSERT, UPDATE y DELETE directos sobre dbo.Operadores fallan con 229.
BEGIN TRY UPDATE dbo.Operadores SET rol = N'admin' WHERE id = $recepOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.Operadores SET claveHash = N'HACKED' WHERE id = $adminOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'hack.admin', N'Hack Admin', N'admin', N'H', N'S'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Operadores WHERE id = $recepOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
-- 4) Obtener parámetros por SP devuelve sal/iteraciones/algoritmo (nunca claveHash).
DECLARE @sal NVARCHAR(128), @iter INT, @alg NVARCHAR(40), @enc BIT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'admin.sql.asis', @ClaveSal = @sal OUTPUT, @ClaveIteraciones = @iter OUTPUT, @ClaveAlgoritmo = @alg OUTPUT, @Encontrado = @enc OUTPUT;
IF @enc = 1 AND @sal = N'SAL_ASIS_TEST' AND @iter >= 600000 AND @alg = N'PBKDF2-SHA256' SET @ok += 1;
-- 4b) (#39 R2) Usuario inexistente: misma forma de respuesta (Encontrado=1, sal base64 de 32 bytes, 600000, PBKDF2-SHA256),
--     determinista para el mismo usuario y distinta entre usuarios: no permite enumerar cuentas.
DECLARE @sal1 NVARCHAR(128), @sal2 NVARCHAR(128), @sal3 NVARCHAR(128), @it1 INT, @al1 NVARCHAR(40), @en1 BIT, @it3 INT, @al3 NVARCHAR(40), @en3 BIT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'no.existe.asis', @ClaveSal = @sal1 OUTPUT, @ClaveIteraciones = @it1 OUTPUT, @ClaveAlgoritmo = @al1 OUTPUT, @Encontrado = @en1 OUTPUT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'NO.EXISTE.ASIS ', @ClaveSal = @sal2 OUTPUT, @ClaveIteraciones = @it3 OUTPUT, @ClaveAlgoritmo = @al3 OUTPUT, @Encontrado = @en3 OUTPUT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'otro.inexistente', @ClaveSal = @sal3 OUTPUT, @ClaveIteraciones = @it3 OUTPUT, @ClaveAlgoritmo = @al3 OUTPUT, @Encontrado = @en3 OUTPUT;
IF @en1 = 1 AND @en3 = 1 AND LEN(@sal1) = 44 AND DATALENGTH(CAST(N'' AS XML).value('xs:base64Binary(sql:variable("@sal1"))', 'VARBINARY(64)')) = 32
   AND @it1 = 600000 AND @al1 = N'PBKDF2-SHA256' AND @sal1 = @sal2 AND @sal1 <> @sal3 SET @ok += 1;
-- 4c) (#39 R2) Listado y lectura de otras cuentas solo con token admin; sin token no hay filas; secreto, intentos y HMAC inaccesibles.
DECLARE @tR2 VARBINARY(32), @oidR2 BIGINT, @rolR2 NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tR2 OUTPUT, @OperadorId = @oidR2 OUTPUT, @Rol = @rolR2 OUTPUT;
BEGIN TRY EXEC dbo.usp_Operador_Listar @TokenSesion = @tR2; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_Listar @TokenSesion = NULL; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tR2, @OperadorId = $adminOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
CREATE TABLE #propia (id BIGINT, usuario NVARCHAR(50), nombreCompleto NVARCHAR(120), rol NVARCHAR(20), activo BIT, req BIT, fc DATETIME2(0), fa DATETIME2(0) NULL, ua DATETIME2(0) NULL);
INSERT INTO #propia EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tR2, @OperadorId = $recepOpId;
INSERT INTO #propia EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = NULL, @OperadorId = $adminOpId;
IF (SELECT COUNT(*) FROM #propia) = 1 AND EXISTS (SELECT 1 FROM #propia WHERE id = $recepOpId AND rol = N'recepcion') SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tR2;
BEGIN TRY DECLARE @sv VARBINARY(64) = (SELECT TOP 1 Valor FROM dbo.SecretosServidor); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @ni INT = (SELECT COUNT(*) FROM dbo.IntentosLoginFallidos); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @hm VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'sal', N'no.existe.asis'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
-- 5) Intentar abrir sesión de admin con la sal obtenida (sin conocer la contraseña / sin poder leer claveHash) falla con 50080.
DECLARE @tFake VARBINARY(32), @oidF BIGINT, @rolF NVARCHAR(20);
BEGIN TRY
    EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = @sal, @TokenSesion = @tFake OUTPUT, @OperadorId = @oidF OUTPUT, @Rol = @rolF OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50080 AND @tFake IS NULL SET @ok += 1; END CATCH;
-- 6) Token de recepción rechazado (50081) en todos los SPs administrativos de operadores.
DECLARE @tR VARBINARY(32), @oidR BIGINT, @rolR NVARCHAR(20), @newId BIGINT, @act BIT;
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tR OUTPUT, @OperadorId = @oidR OUTPUT, @Rol = @rolR OUTPUT;
BEGIN TRY
    EXEC dbo.usp_Operador_Crear @TokenSesion = @tR, @Usuario = N'hack2', @NombreCompleto = N'Hack Dos', @Rol = N'admin', @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @NuevoOperadorId = @newId OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_Operador_ActualizarPerfil @TokenSesion = @tR, @OperadorId = $recepOpId, @NombreCompleto = N'Escalado', @Rol = N'admin', @Activo = 1, @Actualizado = @act OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tR, @OperadorId = $adminOpId, @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @Actualizado = @act OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tR;
SELECT @ok;
"@
                $opsHardRes = [int](& $invokeRuntime $opsHardSql)
                Assert-Check "SQL (#39 R1+R2): login restringido no lee dbo.Operadores (ni credenciales ni usuarios/roles/estados), no escribe (229); sal falsa determinista para inexistentes (sin enumeración); listado/lectura solo con token admin; secreto, intentos y HMAC inaccesibles; SPs admin rechazan token de recepción (50081)" ($opsHardRes -eq 22) "Verificado con $modoAuth; $opsHardRes/22 condiciones"

                # R2 #1: limitación de intentos en el servidor por HMAC del usuario (no revela existencia): 10 fallos en 15 min
                # pausan el usuario (50079) incluso con la clave correcta; los fallos quedan auditados como DENEGADO.
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'limite.asis', N'Limite Intentos', N'recepcion', N'HASH_LIMITE_ASIS', N'SAL_LIMITE_ASIS'); SELECT 1;")
                $limiteSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0, @i INT = 0, @fallos50080 INT = 0, @t VARBINARY(32), @oid BIGINT, @rol NVARCHAR(20);
WHILE @i < 10
BEGIN
    BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'limite.asis', @ClaveHash = N'MAL', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 50080 SET @fallos50080 += 1; END CATCH;
    BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'fantasma.asis', @ClaveHash = N'MAL', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 50080 SET @fallos50080 += 1; END CATCH;
    SET @i += 1;
END;
IF @fallos50080 = 20 SET @ok += 1;
SET @t = NULL;
BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'limite.asis', @ClaveHash = N'HASH_LIMITE_ASIS', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 50079 AND @t IS NULL SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'fantasma.asis', @ClaveHash = N'MAL', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 50079 SET @ok += 1; END CATCH;
-- Otro usuario no queda afectado.
DECLARE @tOk VARBINARY(32);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tOk OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
IF @tOk IS NOT NULL SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tOk;
SELECT @ok;
"@
                $limiteRes = [int](& $invokeRuntime $limiteSql)
                # #47: el rechazo se audita igual exista o no la cuenta (el login de runtime lee la auditoría); la cuenta real y el
                # motivo quedan en dbo.AuditoriaLoginRechazado, que el rol de la app no puede leer.
                $limiteAud = [int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN
    (SELECT COUNT(*) FROM dbo.AuditoriaLoginRechazado r JOIN dbo.Operadores o ON o.id = r.OperadorId JOIN dbo.AuditoriaOperaciones a ON a.id = r.AuditoriaId
     WHERE o.usuario = N'limite.asis' AND r.Motivo = N'CLAVE_INCORRECTA' AND a.operacion = N'SESION_LOGIN' AND a.resultado = N'DENEGADO') = 10
    AND (SELECT COUNT(*) FROM dbo.AuditoriaLoginRechazado r JOIN dbo.AuditoriaOperaciones a ON a.id = r.AuditoriaId
         WHERE r.OperadorId IS NULL AND r.Motivo = N'CUENTA_INEXISTENTE' AND a.operacion = N'SESION_LOGIN' AND a.resultado = N'DENEGADO') >= 10
    AND NOT EXISTS (SELECT 1 FROM dbo.AuditoriaOperaciones WHERE operacion = N'SESION_LOGIN' AND resultado = N'DENEGADO'
                    AND (operadorId IS NOT NULL OR entidadId IS NOT NULL OR operadorUsuario <> N'desconocido' OR operadorRol <> N'sistema' OR detalle <> N'Intento de inicio de sesión rechazado.'))
    AND NOT EXISTS (SELECT 1 FROM dbo.AuditoriaOperaciones WHERE operadorUsuario IN (N'fantasma.asis', N'limite.asis') OR detalle LIKE N'%fantasma%' OR detalle LIKE N'%inexistente%')
    AND NOT EXISTS (SELECT 1 FROM dbo.SesionesOperador s JOIN dbo.Operadores o ON o.id = s.OperadorId WHERE o.usuario = N'limite.asis')
THEN 1 ELSE 0 END;
"@)
                # #47: el login de runtime no puede leer ni escribir el detalle forense ni invocar la validación interna.
                $forenseRt = [int](& $invokeRuntime @"
SET NOCOUNT ON;
DECLARE @n INT = 0, @s BIGINT, @o BIGINT, @u NVARCHAR(50), @r NVARCHAR(20), @h NVARCHAR(256);
BEGIN TRY SELECT TOP (1) @s = AuditoriaId FROM dbo.AuditoriaLoginRechazado; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @n += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.AuditoriaLoginRechazado (AuditoriaId, Motivo, FechaUtc) VALUES (1, N'CLAVE_INCORRECTA', SYSUTCDATETIME()); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @n += 1; END CATCH;
BEGIN TRAN;
BEGIN TRY EXEC dbo.usp_SesionOperador_ValidarEnTransaccion @TokenSesion = 0x01, @ExigirAdmin = 0, @PermitirCambioClavePendiente = 1, @NumeroErrorSesion = 50081, @MensajeErrorSesion = N'x', @SesionId = @s OUTPUT, @OperadorId = @o OUTPUT, @Usuario = @u OUTPUT, @Rol = @r OUTPUT, @ClaveHash = @h OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @n += 1; END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
SELECT @n;
"@)
                Assert-Check "SQL (#47): el login de runtime no lee ni escribe dbo.AuditoriaLoginRechazado ni ejecuta dbo.usp_SesionOperador_ValidarEnTransaccion (229)" ($forenseRt -eq 3) "Verificado con $modoAuth; $forenseRt/3 denegaciones"
                Assert-Check "SQL (#39 R2): limitación de intentos en el servidor: 10 fallos en 15 min pausan el usuario (50079) aunque la clave sea correcta, igual para cuentas inexistentes; otro usuario no se ve afectado; fallos auditados de forma idéntica exista o no la cuenta (#47), sin guardar el texto tecleado y con la cuenta real solo en dbo.AuditoriaLoginRechazado" (($limiteRes -eq 4) -and ($limiteAud -eq 1)) "Verificado con $modoAuth; $limiteRes/4 condiciones; auditoría=$limiteAud"

                $execOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G') THEN 1 ELSE 0 END;") -eq 1)
                Assert-Check "SQL: Configure-SqlLeastPrivilege.sql concede EXECUTE del procedimiento de contingencia a rl_GymAppRuntime" $execOk "GRANT EXECUTE presente"
            } finally {
                $adminConn.Close()
                $adminConn.Dispose()
            }

            # 3d. Suite C# en vivo con el login restringido
            $runtimeCsEff = if ($isIntegratedOnly) { $impersonatedBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
            $impersonar = if ($isIntegratedOnly) { $runtimeLogin } else { "" }
            Write-Host "Modo de autenticación del puesto de recepción en pruebas: $modoAuth" -ForegroundColor Cyan

            if ($null -ne $compiledAssembly) {
                $runnerType = $compiledAssembly.GetType("Gym_System.Tests.AsistenciaSuiteRunner")
                $sqlResults = $runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                    $adminDbBuilder.ConnectionString,
                    $runtimeCsEff,
                    $impersonar,
                    [long]$adminOpId,
                    [long]$recepOpId
                ))
                foreach ($r in $sqlResults) {
                    Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                }

                # 3e. SQL caído real: base OFFLINE durante el acceso, luego ONLINE y sin filas nuevas
                $verifConn = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                $verifConn.Open()
                try {
                    $idVigente = [long](Invoke-SqlScalar -Connection $verifConn -Sql "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Atomicidad';")
                    $antes = [long](Invoke-SqlScalar -Connection $verifConn -Sql "SELECT COUNT_BIG(*) FROM dbo.Asistencias;")
                } finally { $verifConn.Close(); $verifConn.Dispose() }

                [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "ALTER DATABASE [$testDbName] SET OFFLINE WITH ROLLBACK IMMEDIATE;"
                try {
                    $downResults = $runnerType.GetMethod("EjecutarPruebaSqlCaido").Invoke($null, @($runtimeCsEff, $impersonar, [long]$idVigente, [long]$recepOpId))
                    foreach ($r in $downResults) {
                        Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                    }

                    if ($null -ne $bioCacheType) {
                        $bf = [System.Reflection.BindingFlags]'Public,Static'
                        $mLimpiar = $bioCacheType.GetMethod('Limpiar', $bf)
                        $mReset = $bioCacheType.GetMethod('ResetearCooldown', $bf)
                        $mIdent = $bioCacheType.GetMethod('Identificar', $bf)
                        $mInval = $bioCacheType.GetMethod('Invalidar', $bf)
                        $mFmd = $bioCacheType.GetMethod('CrearFmdMock', $bf)
                        $mReg = $bioCacheType.GetMethod('CrearRegistroMock', $bf)
                        $mSeamCmp = $bioCacheType.GetMethod('ConfigurarSeamSimulado', $bf)
                        $mCargador = $bioCacheType.GetMethod('ConfigurarCargadorSeam', $bf)
                        $pCadena = $bioCacheType.GetProperty('SeamCadenaConexion', $bf)
                        $pCargador = $bioCacheType.GetProperty('SeamCargadorDatos', $bf)
                        $pComparador = $bioCacheType.GetProperty('SeamComparador', $bf)
                        $threshold = [int](0x7fffffff / 100000)
                        try {
                            $pFmd = [object[]]::new(1); $pFmd[0] = [byte[]]@(10, 99)
                            $fmd = $mFmd.Invoke($null, $pFmd)

                            # a) Caché vacía (arranque del puesto con SQL caído)
                            $mLimpiar.Invoke($null, @())
                            $pCargador.SetValue($null, $null)
                            $pCadena.SetValue($null, $runtimeCsEff)
                            $m1 = $mIdent.Invoke($null, @($fmd, $threshold))
                            Assert-Check "SQL caído (base OFFLINE, caché biométrica vacía): Identificar señala DatosNoDisponibles, no un error genérico del lector" (($null -ne $m1) -and (-not $m1.Exitoso) -and $m1.DatosNoDisponibles -and -not [string]::IsNullOrWhiteSpace($m1.MensajeError)) "Exitoso=$($m1.Exitoso); DatosNoDisponibles=$($m1.DatosNoDisponibles); $($m1.MensajeError)"

                            # b) Caché cargada y luego invalidada (alta/pago en otro puesto) con SQL caído
                            $mLimpiar.Invoke($null, @())
                            $mReset.Invoke($null, @())
                            [void]$mSeamCmp.Invoke($null, @(50))
                            $rec = $mReg.Invoke($null, @([long]$idVigente, 'Socio Atomicidad', 'Plan Mensual Base', [DateTime]::Today.AddDays(20), [byte[]]@(10, 20, 30)))
                            $arr = [Array]::CreateInstance($rec.GetType(), 1); $arr.SetValue($rec, 0)
                            $pc = [object[]]::new(1); $pc[0] = $arr
                            [void]$mCargador.Invoke($null, $pc)
                            $m2a = $mIdent.Invoke($null, @($fmd, $threshold))
                            $mInval.Invoke($null, @())
                            $pCargador.SetValue($null, $null)
                            $m2b = $mIdent.Invoke($null, @($fmd, $threshold))
                            Assert-Check "SQL caído (base OFFLINE, caché biométrica invalidada): tras identificar con caché, la recarga fallida señala DatosNoDisponibles" ($m2a.Exitoso -and (-not $m2b.Exitoso) -and $m2b.DatosNoDisponibles) "Antes: Exitoso=$($m2a.Exitoso); después de invalidar: Exitoso=$($m2b.Exitoso), DatosNoDisponibles=$($m2b.DatosNoDisponibles)"
                        } finally {
                            $pCadena.SetValue($null, $null)
                            $pCargador.SetValue($null, $null)
                            $pComparador.SetValue($null, $null)
                            $mLimpiar.Invoke($null, @())
                        }
                    } else {
                        Assert-Check "SQL caído con caché biométrica vacía/invalidada" $false "No se pudo compilar BiometricCache.cs"
                    }
                } finally {
                    Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "ALTER DATABASE [$testDbName] SET ONLINE;"
                    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                }

                $verifConn2 = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                $verifConn2.Open()
                try {
                    $despues = [long](Invoke-SqlScalar -Connection $verifConn2 -Sql "SELECT COUNT_BIG(*) FROM dbo.Asistencias;")
                } finally { $verifConn2.Close(); $verifConn2.Dispose() }
                Assert-Check "SQL caído: al volver ONLINE no hay entradas creadas durante la caída" ($antes -eq $despues) "Asistencias antes=$antes, después=$despues"
            } else {
                Assert-Check "SQL: suite C# en vivo" $false "No se pudo compilar el ensamblado C# para ejecutar pruebas SQL en vivo"
            }
        } finally {
            [System.Data.SqlClient.SqlConnection]::ClearAllPools()
            foreach ($db in $createdDbs) {
                try {
                    Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "IF DB_ID(N'$db') IS NOT NULL BEGIN ALTER DATABASE [$db] SET ONLINE; ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END;"
                } catch {
                    Write-Host "[WARN] No se pudo eliminar BD temporal [$db]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
            if ($loginCreated) {
                try {
                    Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];"
                } catch {
                    Write-Host "[WARN] No se pudo eliminar login temporal [$runtimeLogin]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
        }
    }

    # Pantalla de recepción (#58): rechazos del día (manual + huella #61), día del gimnasio y sesión.
    $actividadPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\ActividadAcceso.cs"
    $panelAccesoPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.Panel.cs"
    $actividadText = Get-Content -LiteralPath $actividadPath -Raw -Encoding UTF8
    $panelAccesoText = Get-Content -LiteralPath $panelAccesoPath -Raw -Encoding UTF8
    Assert-Check "Actividad: rechazos manual y por huella" ($actividadText -match 'operacion IN \(@Operacion, @OperacionHuella\)' -and $actividadText -match 'OperacionRechazoHuella\s*=\s*"ACCESO_RECHAZO_HUELLA"' -and $actividadText -notmatch 'OperacionAuditoria\.AccesoRechazoHuella') "ObtenerIntentosDenegados lee ASISTENCIA_MANUAL y ACCESO_RECHAZO_HUELLA con constante local"
    Assert-Check "Actividad: día del gimnasio y tope de filas" ($actividadText -match 'ResolverZonaHoraria' -and $actividadText -match 'Math\.Min\(maximo, MaximoFilas\)') "Usa ZonaHorariaGimnasio y acota el máximo"
    $cuerpoValidarSinRenovar = [regex]::Match($autorizacionText, 'public\s+static\s+OperadorAutenticado\s+ValidarSinRenovar\s*\([\s\S]*?\n        \}\r?\n').Value
    Assert-Check "Sesión: ValidarSinRenovar verifica la vigencia en el servidor y no cuenta como actividad" (($cuerpoValidarSinRenovar.Length -gt 0) -and ($cuerpoValidarSinRenovar -match 'SesionOperador\.VerificarVigenciaServidor\s*\(\s*\)') -and (-not ($cuerpoValidarSinRenovar -match 'RegistrarActividad'))) "Huella y refrescos detectan la revocación del servidor sin renovar el reloj de inactividad"
    Assert-Check "Sesión: la revocación detectada sin renovar se audita con el motivo real, no como inactividad de 10 minutos" ($autorizacionText -match 'RegistrarBloqueoInactividadSeguro\s*\(\s*actual\s*,\s*motivo\s*\)' -and $autorizacionText -match 'RegistrarBloqueoInactividadSeguro\s*\(\s*actual\s*,\s*motivoFin\s*\)' -and $autorizacionText -notmatch 'RegistrarBloqueoInactividadSeguro\s*\(\s*actual\s*\)') "CerrarSesionRevocadaEnServidor pasa SesionOperador.MotivoFinSesion a la auditoría"
    Assert-Check "Panel: tras el alta de socio (finally) se reanuda la verificación y el indicador distingue lector en pausa" ($panelAccesoText -match 'finally\s*\{[\s\S]{0,300}ReanudarVerificacionRecepcion\s*\(\s*\)' -and $panelAccesoText -match 'FingerprintManager\.Instance\.IniciarVerificacion\s*\(\s*\)' -and $panelAccesoText -match 'Lector en pausa') "El enrolamiento deja el lector detenido: la recepción lo reanuda aunque el alta se cancele o falle"
    $cuerpoCatalogo = [regex]::Match($panelAccesoText, 'private\s+void\s+CargarCatalogoSocios\s*\(\s*\)[\s\S]*?\n        \}\r?\n').Value
    Assert-Check "Panel: un fallo de la carga del catálogo se avisa en la búsqueda y no invalida ninguna lectura de acceso" (($cuerpoCatalogo.Length -gt 0) -and ($cuerpoCatalogo -match 'MostrarErrorBusqueda\s*\(') -and (-not ($cuerpoCatalogo -match 'MostrarErrorEntrada')) -and (-not ($cuerpoCatalogo -match '_coordinadorSolicitudes\.Iniciar'))) "El error vive en el popup de búsqueda; la tarjeta de última lectura y el token de solicitud no se tocan"
    Assert-Check "Panel: el indicador exige captura activa (EstaCapturando) y el reloj reintenta IniciarVerificacion con retroceso" ($panelAccesoText -match 'FingerprintManager\.Instance\.EstaCapturando' -and $panelAccesoText -match 'VigilarLector\s*\(\s*\)' -and $panelAccesoText -match 'EsperaMaximaReintentoLector' -and $panelAccesoText -match '_altaSocioAbierto') "Un CaptureAsync fallido tras cancelar el alta deja «Lector en pausa» y se recupera solo"
    Assert-Check "Política: RegistrarPorHuella valida sin renovar la actividad del operador (TryExigir con renovarSesion = false)" ($asistenciaText -match 'TryExigir\s*\([^;]*OrigenAsistencia\.Huella[^;]*,\s*false\s*\)' -and $asistenciaText -match 'Autorizacion\.ValidarSinRenovar\s*\(\s*permiso\s*,\s*contexto\s*\)') "La lectura automática no reinicia los 10 minutos de inactividad"
    Assert-Check "Panel: sin consulta sin sesión y sin pérdida de refrescos" ($panelAccesoText -match '!SesionOperador\.EstaAutenticado' -and $panelAccesoText -match '_refrescoPendiente') "RefrescarActividad exige sesión y repite el refresco pendiente"
    Assert-Check "Panel: rechazos de sesión solo de socios identificados" ($panelAccesoText -match 'decision\.IdMiembro\.HasValue && resultado\.Origen == OrigenAsistencia\.Huella') "No se registran lecturas «No identificado» como entradas del día"
} catch {
    $errPos = if ($_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { "" }
    $inner = $_.Exception
    while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
    Assert-Check "Excepción no controlada en test-asistencia.ps1" $false "$($inner.GetType().FullName): $($inner.Message) $errPos"
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " Comprobaciones ejecutadas: $($script:totalChecks) (Pasaron: $($script:passedChecks), Fallaron: $($script:failedChecks))" -ForegroundColor Cyan
if ($script:totalChecks -eq 0) {
    Write-Host " Validación Issue #9: FALLO (no se ejecutó ninguna comprobación)" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
} elseif ($script:failedChecks -eq 0) {
    Write-Host " Validación Issue #9: TODAS LAS COMPROBACIONES PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #9: $($script:failedChecks) COMPROBACIÓN(ES) FALLARON" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
