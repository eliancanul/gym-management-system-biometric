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

function Invoke-SqlScalar {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$Sql
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 60
    $cmd.CommandText = $Sql
    return $cmd.ExecuteScalar()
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

    Write-Host "======================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas Automatizadas: Resumen de Cobro y Comprobante Interno (#13)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "======================================================================" -ForegroundColor Cyan

    # ---------------------------------------------------------
    # Sección 1: Validación estática de SQL, migración 005, Core, UI, Config y Docs
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 1: Migración 005, Esquema, Privilegios, Core, UI y Docs ---" -ForegroundColor Yellow

    $schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
    $mig001Path = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"
    $mig002Path = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
    $mig003Path = Join-Path $RepoRoot "database\migrations\003_cobro_idempotente.sql"
    $mig004Path = Join-Path $RepoRoot "database\migrations\004_asistencia.sql"
    $mig005Path = Join-Path $RepoRoot "database\migrations\005_comprobantes.sql"
    $mig007Path = Join-Path $RepoRoot "database\migrations\007_anulacion_titularidad.sql"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $miembrosConnPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"
    $pagoButXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml"
    $pagoButCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"
    $docBuilderPath = Join-Path $RepoRoot "Sistema_Gimnasio\ComprobanteDocumentoBuilder.cs"
    $compWinXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\ComprobanteWindow.xaml"
    $compWinCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\ComprobanteWindow.xaml.cs"
    $histWinXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\HistorialComprobantesWindow.xaml"
    $histWinCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\HistorialComprobantesWindow.xaml.cs"
    $miembrosViewXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml"
    $miembrosViewCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml.cs"
    $appConfigPath = Join-Path $RepoRoot "Sistema_Gimnasio\App.config"
    $uiCsprojPath = Join-Path $RepoRoot "Sistema_Gimnasio\Sistema_Gimnasio.csproj"
    $packagesConfigPath = Join-Path $RepoRoot "Sistema_Gimnasio\packages.config"
    $docCompPath = Join-Path $RepoRoot "Docs\COMPROBANTES.md"

    $requiredFiles = @(
        @{ Label = "database/migrations/005_comprobantes.sql"; Path = $mig005Path },
        @{ Label = "database/migrations/007_anulacion_titularidad.sql"; Path = $mig007Path },
        @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
        @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
        @{ Label = "Gym_System.Core/Miembros_Conexion.cs"; Path = $miembrosConnPath },
        @{ Label = "Sistema_Gimnasio/PagoButWindow.xaml"; Path = $pagoButXamlPath },
        @{ Label = "Sistema_Gimnasio/PagoButWindow.xaml.cs"; Path = $pagoButCsPath },
        @{ Label = "Sistema_Gimnasio/ComprobanteDocumentoBuilder.cs"; Path = $docBuilderPath },
        @{ Label = "Sistema_Gimnasio/ComprobanteWindow.xaml"; Path = $compWinXamlPath },
        @{ Label = "Sistema_Gimnasio/ComprobanteWindow.xaml.cs"; Path = $compWinCsPath },
        @{ Label = "Sistema_Gimnasio/HistorialComprobantesWindow.xaml"; Path = $histWinXamlPath },
        @{ Label = "Sistema_Gimnasio/HistorialComprobantesWindow.xaml.cs"; Path = $histWinCsPath },
        @{ Label = "Sistema_Gimnasio/MiembrosView.xaml"; Path = $miembrosViewXamlPath },
        @{ Label = "Sistema_Gimnasio/MiembrosView.xaml.cs"; Path = $miembrosViewCsPath },
        @{ Label = "Sistema_Gimnasio/App.config"; Path = $appConfigPath },
        @{ Label = "Docs/COMPROBANTES.md"; Path = $docCompPath }
    )

    foreach ($fileInfo in $requiredFiles) {
        $exists = Test-Path -LiteralPath $fileInfo.Path
        Assert-Check "Existe $($fileInfo.Label)" $exists $(if ($exists) { "Archivo presente" } else { "Archivo faltante" })
        if ($exists) {
            $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
            $hasNul = $bytes -contains 0
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $utf8Ok = $true
            try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
            Assert-Check "UTF-8 estricto sin NUL ($($fileInfo.Label))" ((-not $hasNul) -and $utf8Ok) `
                $(if ((-not $hasNul) -and $utf8Ok) { "Codificación portable válida" } else { "Bytes NUL o UTF-8 inválido" })
        }
    }

    $schemaText = Get-Content -LiteralPath $schemaPath -Raw -Encoding UTF8
    $mig001Text = Get-Content -LiteralPath $mig001Path -Raw -Encoding UTF8
    $mig002Text = Get-Content -LiteralPath $mig002Path -Raw -Encoding UTF8
    $mig003Text = Get-Content -LiteralPath $mig003Path -Raw -Encoding UTF8
    $mig004Text = Get-Content -LiteralPath $mig004Path -Raw -Encoding UTF8
    $mig005Text = Get-Content -LiteralPath $mig005Path -Raw -Encoding UTF8
    $mig007Text = Get-Content -LiteralPath $mig007Path -Raw -Encoding UTF8
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8
    $miembrosConnText = Get-Content -LiteralPath $miembrosConnPath -Raw -Encoding UTF8
    $pagoButXamlText = Get-Content -LiteralPath $pagoButXamlPath -Raw -Encoding UTF8
    $pagoButCsText = Get-Content -LiteralPath $pagoButCsPath -Raw -Encoding UTF8
    $docBuilderText = Get-Content -LiteralPath $docBuilderPath -Raw -Encoding UTF8
    $compWinXamlText = Get-Content -LiteralPath $compWinXamlPath -Raw -Encoding UTF8
    $compWinCsText = Get-Content -LiteralPath $compWinCsPath -Raw -Encoding UTF8
    $histWinCsText = Get-Content -LiteralPath $histWinCsPath -Raw -Encoding UTF8
    $miembrosViewXamlText = Get-Content -LiteralPath $miembrosViewXamlPath -Raw -Encoding UTF8
    $miembrosViewCsText = Get-Content -LiteralPath $miembrosViewCsPath -Raw -Encoding UTF8
    $appConfigText = Get-Content -LiteralPath $appConfigPath -Raw -Encoding UTF8
    $uiCsprojText = Get-Content -LiteralPath $uiCsprojPath -Raw -Encoding UTF8
    $packagesText = Get-Content -LiteralPath $packagesConfigPath -Raw -Encoding UTF8
    $docCompText = Get-Content -LiteralPath $docCompPath -Raw -Encoding UTF8
    $opsDocText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\OPERATIONS.md") -Raw -Encoding UTF8

    Assert-Check "Migración 005 transaccional, idempotente, con FolioComprobante solo con MedioPago, CK_Pagos_Comprobante_Obligatorio y lotes separados" (
        ($mig005Text -match 'SET\s+ANSI_NULLS\s+ON') -and
        ($mig005Text -match 'SET\s+QUOTED_IDENTIFIER\s+ON') -and
        ($mig005Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig005Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig005Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'MedioPago'\s*\)") -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'OperadorId'\s*\)") -and
        ($mig005Text -match 'WHEN\s+MedioPago\s+IS\s+NOT\s+NULL[\s\S]*?PERSISTED') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?FK_Pago_Operador') -and
        ($mig005Text -match 'CK_Pagos_Comprobante_Obligatorio') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?CREATE\s+UNIQUE\s+NONCLUSTERED\s+INDEX\s+UX_Pagos_FolioComprobante[\s\S]*?WHERE\s+MedioPago\s+IS\s+NOT\s+NULL') -and
        ($mig005Text -match 'SUM\s*\(\s*Monto\s*\)')
    ) "005_comprobantes.sql exige MedioPago y OperadorId en pagos nuevos, limita folio a pagos con medio y usa índice filtrado"

    Assert-Check "Migración 005 crea dbo.ReferenciasCobroAnuladas idempotente, append-only y con referencia única" (
        ($mig005Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.ReferenciasCobroAnuladas'\s*,\s*N'U'\s*\)\s+IS\s+NULL") -and
        ($mig005Text -match 'UX_ReferenciasCobroAnuladas_Referencia\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*\)') -and
        ($mig005Text -match 'FK_ReferenciaAnulada_Operador') -and
        ($mig005Text -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.ReferenciasCobroAnuladas') -and
        ($mig005Text -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas') -and
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.ReferenciasCobroAnuladas') -and
        ($schemaText -match 'UX_ReferenciasCobroAnuladas_Referencia') -and
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.ReferenciasCobroAnuladas\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas\s+TO\s+\[rl_GymAppRuntime\]')
    ) "Anulación definitiva de referencias en 005, instalación limpia y privilegios mínimos"

    Assert-Check "Migración 007 crea dbo.ReferenciasCobroEmitidas idempotente, append-only y sincronizada con esquema y privilegios (#43)" (
        ($mig007Text -match 'SET\s+ANSI_NULLS\s+ON') -and
        ($mig007Text -match 'SET\s+QUOTED_IDENTIFIER\s+ON') -and
        ($mig007Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig007Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig007Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig007Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.ReferenciasCobroEmitidas'\s*,\s*N'U'\s*\)\s+IS\s+NULL") -and
        ($mig007Text -match 'UX_ReferenciasCobroEmitidas_Referencia\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*\)') -and
        ($mig007Text -match 'CK_ReferenciasCobroEmitidas_IdMiembro') -and
        ($mig007Text -match 'FK_ReferenciaEmitida_Operador') -and
        ($mig007Text -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.ReferenciasCobroEmitidas') -and
        ($mig007Text -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroEmitidas') -and
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.ReferenciasCobroEmitidas') -and
        ($schemaText -match 'UX_ReferenciasCobroEmitidas_Referencia') -and
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.ReferenciasCobroEmitidas\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroEmitidas\s+TO\s+\[rl_GymAppRuntime\]')
    ) "Titularidad de referencias emitidas en 007, SistemaGimnasio.sql y Configure-SqlLeastPrivilege.sql"

    Assert-Check "Migración 007 refuerza la titularidad en servidor: UNIQUE (referencia, socio), FK compuesta y CK de socio en ReferenciasCobroAnuladas, con backfill (#43 r1)" (
        ($mig007Text -match 'UX_ReferenciasCobroEmitidas_ReferenciaMiembro\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($mig007Text -match 'FK_ReferenciaAnulada_Emision\s+FOREIGN\s+KEY\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)\s*REFERENCES\s+dbo\.ReferenciasCobroEmitidas\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($mig007Text -match 'CK_ReferenciasCobroAnuladas_IdMiembroAlta\s+CHECK\s*\(\s*IdMiembro\s+IS\s+NOT\s+NULL') -and
        ($mig007Text -match 'INSERT\s+INTO\s+dbo\.ReferenciasCobroEmitidas[\s\S]{0,200}FROM\s+dbo\.ReferenciasCobroAnuladas') -and
        ($mig007Text -match 'is_disabled\s*=\s*1') -and
        ($schemaText -match 'UX_ReferenciasCobroEmitidas_ReferenciaMiembro\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($schemaText -match 'FK_ReferenciaAnulada_Emision\s+FOREIGN\s+KEY\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($schemaText -match 'CK_ReferenciasCobroAnuladas_IdMiembroAlta') -and
        ($miembrosConnText -match 'class\s+EsquemaIncompletoException') -and
        ($miembrosConnText -match '!TieneEsquemaTitularidadReferencias\(conn,\s*transaccion\)\)\s*\{\s*throw\s+new\s+EsquemaIncompletoException')
    ) "007 y SistemaGimnasio.sql vinculan cada anulación a su emisión; AnularReferenciaPendiente falla cerrado sin la 007"

    Assert-Check "PagoButWindow protege todos los manejadores async void y vincula referencia antes del cobro (#43)" (
        ($pagoButCsText -match 'btnVerificarCobro_Click[\s\S]{0,200}try[\s\S]{0,200}EjecutarVerificacionCobroAsync[\s\S]{0,200}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}ManejarErrorInesperadoAsync') -and
        ($pagoButCsText -match 'btnAnularPendiente_Click[\s\S]{0,200}try[\s\S]{0,200}EjecutarAnulacionPendienteAsync[\s\S]{0,200}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}ManejarErrorInesperadoAsync') -and
        ($pagoButCsText -match 'regPagoButton_Click[\s\S]{0,200}try[\s\S]{0,200}EjecutarConfirmacionCobroAsync[\s\S]{0,200}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}ManejarErrorInesperadoAsync') -and
        ($pagoButCsText -match 'conexion\.RegistrarReferenciaPendiente\s*\(\s*_idMiembro\s*,\s*referenciaOperacion\s*\)')
    ) "Ningún manejador async void deja escapar excepciones y la referencia se vincula al socio antes de cobrar"

    Assert-Check "PagoButWindow usa ObtenerOReutilizarReferenciaUnicaPorSocio (la función probada) y ofrece anulación en servidor" (
        ($pagoButCsText -match '_controlReintento\.ObtenerOReutilizarReferenciaUnicaPorSocio\s*\(') -and
        (-not ($pagoButCsText -match '_controlReintento\.ObtenerOReutilizarReferencia\s*\(')) -and
        ($pagoButXamlText -match 'x:Name="btnAnularPendiente"') -and
        ($pagoButXamlText -match 'Click="btnAnularPendiente_Click"') -and
        ($pagoButCsText -match '_controlReintento\.AnularPendienteEnServidor\s*\(') -and
        ($pagoButCsText -match 'catch\s*\(\s*ReferenciaCobroAnuladaException') -and
        ($pagoButCsText -match 'PuedeAnularPendiente')
    ) "La ventana genera referencias con la función cubierta por las pruebas y solo libera la pendiente tras anular en el servidor"

    Assert-Check "Docs/OPERATIONS.md: el simulacro manual inserta pagos compatibles con 005 (MedioPago y operador)" (
        -not [regex]::IsMatch($opsDocText, 'INSERT\s+INTO\s+dbo\.Pagos\s*\((?![^)]*MedioPago)[^)]*\)')
    ) "Ningún INSERT de dbo.Pagos en OPERATIONS.md omite MedioPago/OperadorId (CK_Pagos_Comprobante_Obligatorio rechazaría con 547)"

    Assert-Check "SistemaGimnasio.sql sincronizado con migración 005 (CK_Pagos_Comprobante_Obligatorio y UX_Pagos_FolioComprobante filtrado)" (
        ($schemaText -match 'MedioPago\s+NVARCHAR\s*\(\s*40\s*\)\s+NULL') -and
        ($schemaText -match 'OperadorId\s+BIGINT\s+NULL') -and
        ($schemaText -match 'VigenciaInicioHistorico\s+DATETIME\s+NULL') -and
        ($schemaText -match 'VigenciaFinHistorico\s+DATETIME\s+NULL') -and
        ($schemaText -match 'FolioComprobante\s+AS\s*\([\s\S]*?WHEN\s+MedioPago\s+IS\s+NOT\s+NULL[\s\S]*?PERSISTED') -and
        ($schemaText -match 'UX_Pagos_FolioComprobante[\s\S]*?WHERE\s+MedioPago\s+IS\s+NOT\s+NULL') -and
        ($schemaText -match 'FK_Pago_Operador') -and
        ($schemaText -match 'CK_Pagos_MedioPago_NoVacio') -and
        ($schemaText -match 'CK_Pagos_Comprobante_Obligatorio')
    ) "Instalación limpia y migración 005 definen el mismo esquema y restricciones"

    Assert-Check "App.config define MediosPagoPermitidos configurable (Efectivo,Tarjeta,Transferencia)" (
        ($appConfigText -match 'key="MediosPagoPermitidos"') -and
        ($appConfigText -match 'Efectivo,Tarjeta,Transferencia')
    ) "Lista configurable de medios de pago declarada en App.config"

    Assert-Check "Configure-SqlLeastPrivilege.sql conserva dbo.Pagos append-only (SELECT/INSERT, DENY UPDATE/DELETE)" (
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]')
    ) "rl_GymAppRuntime no puede modificar ni borrar pagos/comprobantes"

    Assert-Check "PagoButWindow persiste instantánea del plan al reabrir, bloquea descarte incierto y usa verificación bloqueante" (
        ($pagoButXamlText -match 'x:Name="cmbMedioPago"') -and
        ($pagoButXamlText -match 'x:Name="panelResumen"') -and
        ($pagoButXamlText -match 'x:Name="panelIncierto"') -and
        ($pagoButXamlText -match 'x:Name="panelConfirmado"') -and
        ($pagoButXamlText -match 'x:Name="btnVerificarCobro"') -and
        (-not ($pagoButXamlText -match 'btnDescartarPendiente')) -and
        (-not ($pagoButCsText -match 'btnDescartarPendiente_Click')) -and
        ($pagoButCsText -match 'PrepararResumenCobro\s*\(') -and
        ($pagoButCsText -match 'PlanModificadoDuranteCobroException') -and
        ($pagoButCsText -match 'GuardarContextoPendiente\s*\(') -and
        ($pagoButCsText -match 'TryObtenerPlanMostradoPendiente\s*\(') -and
        ($pagoButCsText -match 'VerificarPagoPendiente\s*\(') -and
        ($pagoButCsText -match 'CoordinadorEstadoCobro') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.EnCurso') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.Confirmado') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.ResultadoIncierto') -and
        ($pagoButCsText -match 'ComprobanteWindow') -and
        ($pagoButCsText -match 'ComprobanteDocumentoBuilder\.Imprimir')
    ) "PagoButWindow guarda PlanMostrado con la pendiente, elimina descarte inseguro de inciertas y verifica con bloqueo"

    Assert-Check "Miembros_Conexion usa WITH (READCOMMITTEDLOCK) y VerificarPagoPendiente para seguridad bajo RCSI" (
        ($miembrosConnText -match 'WITH\s*\(\s*READCOMMITTEDLOCK\s*\)') -and
        ($miembrosConnText -match 'public\s+PagoRegistrado\s+VerificarPagoPendiente\s*\(') -and
        ($miembrosConnText -match 'solicitud\.PlanMostrado\s*==\s*null') -and
        ($miembrosConnText -match 'ObtenerOCrearUnicaPorSocio')
    ) "Lectura bloqueante bajo RCSI, verificación con UPDLOCK en Miembros y exigencia de PlanMostrado en 005"

    Assert-Check "Comprobante imprimible usa FlowDocument y PrintDialog sin nuevas dependencias NuGet" (
        ($docBuilderText -match 'FlowDocument') -and
        ($docBuilderText -match 'PrintDialog') -and
        ($docBuilderText -match 'NO VÁLIDO COMO COMPROBANTE FISCAL') -and
        ($compWinXamlText -match 'FlowDocumentScrollViewer') -and
        ($compWinCsText -match 'ComprobanteDocumentoBuilder\.Imprimir') -and
        ($uiCsprojText -match 'ComprobanteDocumentoBuilder\.cs') -and
        ($uiCsprojText -match 'ComprobanteWindow\.xaml') -and
        ($uiCsprojText -match 'HistorialComprobantesWindow\.xaml') -and
        (-not ($packagesText -match '(?i)(itext|pdfsharp|questpdf|migradoc|crystal|fastreport)'))
    ) "Vista WPF nativa con FlowDocument/PrintDialog registrada en .csproj y cero paquetes nuevos"

    Assert-Check "HistorialComprobantesWindow y MiembrosView permiten reconsultar y reimprimir sin generar cargos" (
        ($miembrosViewXamlText -match 'x:Name="receiptButton"') -and
        ($miembrosViewCsText -match 'HistorialComprobantesWindow') -and
        ($histWinCsText -match 'ObtenerComprobantesPorMiembro') -and
        ($histWinCsText -match 'ObtenerComprobantePorPagoId') -and
        ($histWinCsText -match 'ObtenerComprobantePorFolio') -and
        ($histWinCsText -match 'ObtenerComprobantePorReferencia') -and
        (-not ($histWinCsText -match 'RegistrarPago'))
    ) "Acceso al historial de comprobantes desde MiembrosView estrictamente de solo lectura"

    Assert-Check "Docs/COMPROBANTES.md documenta decisiones, RCSI (#35), acuerdo con recepción y alcance no fiscal" (
        ($docCompText -match 'Efectivo') -and
        ($docCompText -match 'Tarjeta') -and
        ($docCompText -match 'Transferencia') -and
        ($docCompText -match 'acordarse con recepción') -and
        ($docCompText -match 'no fiscal') -and
        ($docCompText -match '005_comprobantes\.sql') -and
        ($docCompText -match 'READ_COMMITTED_SNAPSHOT') -and
        ($docCompText -match 'Resultado incierto')
    ) "Documentación de comprobantes completa y consistente"

    # ---------------------------------------------------------
    # Sección 2: Suite en memoria compilada en fresco con Roslyn csc.exe
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Pruebas en Memoria (Folio, Medios, Estados UI, Reapertura, Autorización) ---" -ForegroundColor Yellow

    $cscExe = Find-RoslynCsc
    $compiledAssembly = $null
    $tempDir = $null

    if (-not $cscExe) {
        Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
    } else {
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ComprobantesTests_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        $harnessPath = Join-Path $tempDir "ComprobantesHarness.cs"
        $tempDll = Join-Path $tempDir "ComprobantesTests.dll"

        $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Threading;
using Gym_System.Core;
using Gym_System.Data;
using Sistema_Gimnasio;

namespace BiometricApp
{
    public static class BiometricCache
    {
        public static int VecesInvalidado { get; set; }
        public static void Invalidar()
        {
            VecesInvalidado++;
        }
    }
}

namespace Sistema_Gimnasio
{
    public sealed class ComprobanteWindow : Window
    {
        public ComprobanteWindow(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
        }
    }

    public static class ComprobanteDocumentoBuilder
    {
        public static void Imprimir(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
        }
    }

    public partial class PagoButWindow
    {
        internal TextBlock txtSocioEncabezado;
        internal TextBlock txtVigenciaActual;
        internal Border bannerEstado;
        internal TextBlock txtEstadoTitulo;
        internal TextBlock txtEstadoDetalle;
        internal ProgressBar pbGuardando;
        internal Border bannerPlanModificado;
        internal TextBlock txtPlanModificadoDetalle;
        internal Border panelSeleccion;
        internal ComboBox cmbMembresias;
        internal TextBox txtPrecio;
        internal DatePicker datePickerPago;
        internal ComboBox cmbMedioPago;
        internal Button btnRevisarResumen;
        internal Border panelResumen;
        internal TextBlock txtResumenSocio;
        internal TextBlock txtResumenPlan;
        internal TextBlock txtResumenMonto;
        internal TextBlock txtResumenMedioPago;
        internal TextBlock txtResumenFecha;
        internal TextBlock txtResumenVigencia;
        internal Button btnModificarResumen;
        internal Button btnConfirmarCobro;
        internal Border panelIncierto;
        internal TextBlock txtInciertoDetalle;
        internal TextBlock txtInciertoReferencia;
        internal Button btnAnularPendiente;
        internal Button btnReintentarMismaRef;
        internal Button btnVerificarCobro;
        internal Border panelConfirmado;
        internal TextBlock txtConfirmadoTitulo;
        internal TextBlock txtCompFolio;
        internal TextBlock txtCompSocio;
        internal TextBlock txtCompConcepto;
        internal TextBlock txtCompFecha;
        internal TextBlock txtCompMonto;
        internal TextBlock txtCompMedioPago;
        internal TextBlock txtCompVigencia;
        internal TextBlock txtCompOperador;
        internal Button btnVerComprobante;
        internal Button btnImprimirComprobante;
        internal Button btnCerrarConfirmado;

        public void InitializeComponent()
        {
            txtSocioEncabezado = new TextBlock();
            txtVigenciaActual = new TextBlock();
            bannerEstado = new Border();
            txtEstadoTitulo = new TextBlock();
            txtEstadoDetalle = new TextBlock();
            pbGuardando = new ProgressBar { Visibility = Visibility.Collapsed };
            bannerPlanModificado = new Border { Visibility = Visibility.Collapsed };
            txtPlanModificadoDetalle = new TextBlock();
            panelSeleccion = new Border();
            cmbMembresias = new ComboBox();
            cmbMembresias.SelectionChanged += cmbMembresias_SelectionChanged;
            txtPrecio = new TextBox();
            datePickerPago = new DatePicker();
            datePickerPago.SelectedDateChanged += datePickerPago_SelectedDateChanged;
            cmbMedioPago = new ComboBox();
            btnRevisarResumen = new Button();
            btnRevisarResumen.Click += btnRevisarResumen_Click;
            panelResumen = new Border { Visibility = Visibility.Collapsed };
            txtResumenSocio = new TextBlock();
            txtResumenPlan = new TextBlock();
            txtResumenMonto = new TextBlock();
            txtResumenMedioPago = new TextBlock();
            txtResumenFecha = new TextBlock();
            txtResumenVigencia = new TextBlock();
            btnModificarResumen = new Button();
            btnModificarResumen.Click += btnModificarResumen_Click;
            btnConfirmarCobro = new Button();
            btnConfirmarCobro.Click += regPagoButton_Click;
            panelIncierto = new Border { Visibility = Visibility.Collapsed };
            txtInciertoDetalle = new TextBlock();
            txtInciertoReferencia = new TextBlock();
            btnAnularPendiente = new Button();
            btnAnularPendiente.Click += btnAnularPendiente_Click;
            btnReintentarMismaRef = new Button { Visibility = Visibility.Collapsed };
            btnReintentarMismaRef.Click += regPagoButton_Click;
            btnVerificarCobro = new Button();
            btnVerificarCobro.Click += btnVerificarCobro_Click;
            panelConfirmado = new Border { Visibility = Visibility.Collapsed };
            txtConfirmadoTitulo = new TextBlock();
            txtCompFolio = new TextBlock();
            txtCompSocio = new TextBlock();
            txtCompConcepto = new TextBlock();
            txtCompFecha = new TextBlock();
            txtCompMonto = new TextBlock();
            txtCompMedioPago = new TextBlock();
            txtCompVigencia = new TextBlock();
            txtCompOperador = new TextBlock();
            btnVerComprobante = new Button();
            btnVerComprobante.Click += btnVerComprobante_Click;
            btnImprimirComprobante = new Button();
            btnImprimirComprobante.Click += btnImprimirComprobante_Click;
            btnCerrarConfirmado = new Button();
            btnCerrarConfirmado.Click += btnCerrarConfirmado_Click;
            this.Closing += Window_Closing;
        }
    }
}

namespace Gym_System.Tests
{
    public sealed class ComprobanteTestResultado
    {
        public string Nombre { get; set; }
        public bool Exito { get; set; }
        public string Detalle { get; set; }
    }

    public static class ComprobantesSuiteRunner
    {
        public static List<ComprobanteTestResultado> EjecutarPruebasEnMemoria()
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime reloj = new DateTime(2026, 8, 10, 14, 0, 0, DateTimeKind.Utc);
            const string connNoSql = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";

            SesionOperador.ConfigurarRelojUtc(() => reloj);
            SesionOperador.Cerrar();
            MedioPagoCatalogo.RestablecerPorDefecto();
            RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();

            try
            {
                // 1. FolioComprobante: formato determinista y extracción de Id
                Ejecutar(resultados, "FolioComprobante formatea con relleno de 6 dígitos, soporta IDs grandes y parsea inversamente", () =>
                {
                    if (FolioComprobante.Formatear(1) != "COMP-000001")
                        throw new Exception("Esperado COMP-000001 para id=1.");
                    if (FolioComprobante.Formatear(42) != "COMP-000042")
                        throw new Exception("Esperado COMP-000042 para id=42.");
                    if (FolioComprobante.Formatear(999999) != "COMP-999999")
                        throw new Exception("Esperado COMP-999999 para id=999999.");
                    if (FolioComprobante.Formatear(1234567) != "COMP-1234567")
                        throw new Exception("Esperado COMP-1234567 para id=1234567.");

                    long idExtraido;
                    if (!FolioComprobante.TryExtraerIdPago("  comp-000042 ", out idExtraido) || idExtraido != 42)
                        throw new Exception("TryExtraerIdPago no extrajo 42 de 'comp-000042'.");
                    if (FolioComprobante.TryExtraerIdPago("OTRO-000001", out idExtraido))
                        throw new Exception("TryExtraerIdPago aceptó prefijo inválido.");
                    if (FolioComprobante.TryExtraerIdPago("COMP-0", out idExtraido))
                        throw new Exception("TryExtraerIdPago aceptó id=0.");
                    AssertLanza<ArgumentOutOfRangeException>(() => FolioComprobante.Formatear(0));
                    AssertLanza<ArgumentOutOfRangeException>(() => FolioComprobante.Formatear(-5));
                });

                // 2. MedioPagoCatalogo: lista por defecto, normalización, lista configurable y rechazos
                Ejecutar(resultados, "MedioPagoCatalogo exige opciones válidas y soporta lista configurable", () =>
                {
                    MedioPagoCatalogo.RestablecerPorDefecto();
                    IReadOnlyList<string> def = MedioPagoCatalogo.ObtenerOpciones();
                    if (def.Count != 3 || def[0] != "Efectivo" || def[1] != "Tarjeta" || def[2] != "Transferencia")
                        throw new Exception("Opciones por defecto inesperadas: " + string.Join(",", def));

                    if (MedioPagoCatalogo.NormalizarYValidar("  efectivo ") != "Efectivo")
                        throw new Exception("NormalizarYValidar no devolvió forma canónica 'Efectivo'.");
                    if (MedioPagoCatalogo.NormalizarYValidar("TRANSFERENCIA") != "Transferencia")
                        throw new Exception("NormalizarYValidar no devolvió forma canónica 'Transferencia'.");

                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar(null));
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar(""));
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar("   "));
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar("Cripto"));

                    IReadOnlyList<string> custom = MedioPagoCatalogo.ParsearLista("Efectivo, Tarjeta Débito; efectivo ;  Transferencia ");
                    if (custom.Count != 3 || custom[0] != "Efectivo" || custom[1] != "Tarjeta Débito" || custom[2] != "Transferencia")
                        throw new Exception("ParsearLista no deduplicó ni normalizó correctamente.");

                    MedioPagoCatalogo.ConfigurarOpcionesPersonalizadas(new[] { "Efectivo", "SPEI" });
                    if (MedioPagoCatalogo.NormalizarYValidar("spei") != "SPEI")
                        throw new Exception("ConfigurarOpcionesPersonalizadas no aplicó nueva opción SPEI.");
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar("Tarjeta"));
                    MedioPagoCatalogo.RestablecerPorDefecto();
                });

                // 3. SolicitudCobro.CrearConfirmada exige resumen, medio de pago y consistencia de monto
                Ejecutar(resultados, "SolicitudCobro exige medio de pago válido y coherencia entre Monto y PlanMostrado", () =>
                {
                    ResumenCobro resumen = new ResumenCobro(
                        10, "Socio Sintético", 2, "Mensual", 500.00m, 1, "Meses",
                        new DateTime(2026, 8, 10),
                        null, null,
                        new DateTime(2026, 8, 10),
                        new DateTime(2026, 9, 10));

                    AssertLanza<ArgumentNullException>(() => SolicitudCobro.CrearConfirmada(null, "Efectivo", CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => SolicitudCobro.CrearConfirmada(resumen, null, CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => SolicitudCobro.CrearConfirmada(resumen, "   ", CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => SolicitudCobro.CrearConfirmada(resumen, "Cheque", CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(
                        10, 2, CobroReferencia.GenerarNueva(), resumen.FechaPago, 999.00m, "Efectivo", resumen.CrearInstantaneaPlan()));

                    SolicitudCobro sol = SolicitudCobro.CrearConfirmada(resumen, "tarjeta", CobroReferencia.GenerarNueva());
                    if (sol.MedioPago != "Tarjeta" || sol.PlanMostrado == null || sol.PlanMostrado.PrecioPlan != 500.00m || sol.PlanMostrado.DuracionPlan != 1)
                        throw new Exception("SolicitudCobro.CrearConfirmada no conservó medio normalizado o instantánea de plan.");
                });

                // 4. Máquina de estados de la interfaz: EnCurso, Confirmado, ResultadoIncierto (sin descarte), PlanModificado
                Ejecutar(resultados, "CoordinadorEstadoCobro distingue EnCurso (bloqueado), Confirmado, ResultadoIncierto y PlanModificado", () =>
                {
                    CoordinadorEstadoCobro ui = new CoordinadorEstadoCobro();
                    ResumenCobro r1 = new ResumenCobro(
                        10, "Ana Prueba", 2, "Mensual", 500m, 1, "Meses",
                        new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 9, 10));

                    if (ui.EstadoActual != EstadoInterfazCobro.Seleccion || !ui.ControlesEdicionHabilitados)
                        throw new Exception("Estado inicial debe ser Seleccion con controles habilitados.");

                    ui.MostrarResumen(r1, "Efectivo");
                    if (ui.EstadoActual != EstadoInterfazCobro.Resumen || ui.ControlesEdicionHabilitados || !ui.PuedeConfirmarResumen)
                        throw new Exception("Estado Resumen debe bloquear edición y habilitar confirmación.");

                    string ref1 = CobroReferencia.GenerarNueva();
                    ui.IniciarGuardado(ref1);
                    if (ui.EstadoActual != EstadoInterfazCobro.EnCurso || ui.ControlesEdicionHabilitados || ui.PuedeConfirmarResumen || ui.PuedeIniciarNuevoCobro)
                        throw new Exception("Estado EnCurso debe bloquear edición, confirmación y nuevos cobros.");

                    ResumenCobro r2 = new ResumenCobro(
                        10, "Ana Prueba", 2, "Mensual", 600m, 1, "Meses",
                        new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 9, 10));
                    ui.RegistrarPlanModificado("Precio cambió 500 -> 600", r2);
                    if (ui.EstadoActual != EstadoInterfazCobro.Resumen || ui.UltimoResumen.PrecioPlan != 600m || string.IsNullOrWhiteSpace(ui.AvisoPlanModificado))
                        throw new Exception("Plan modificado debe volver a Resumen con nuevo precio y aviso.");

                    string ref2 = CobroReferencia.GenerarNueva();
                    ui.IniciarGuardado(ref2);
                    ui.RegistrarResultadoIncierto(ref2, "Timeout SQL", verificadoNoExiste: false, planMostrado: r2.CrearInstantaneaPlan(), medioPago: "Efectivo");
                    if (ui.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                        ui.ControlesEdicionHabilitados ||
                        ui.PuedeIniciarNuevoCobro ||
                        !ui.PuedeVerificarPendiente ||
                        ui.PuedeReintentarMismaReferencia ||
                        ui.PlanMostradoPendiente == null ||
                        ui.PlanMostradoPendiente.PrecioPlan != 600m)
                    {
                        throw new Exception("ResultadoIncierto debe conservar PlanMostradoPendiente, bloquear nuevo cobro y exigir verificar.");
                    }

                    AssertLanza<InvalidOperationException>(() => ui.MostrarResumen(r2, "Efectivo"));
                    AssertLanza<InvalidOperationException>(() => ui.VolverASeleccion());

                    ui.RegistrarVerificacionNoEncontrado();
                    if (ui.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                        ui.PuedeIniciarNuevoCobro ||
                        !ui.PuedeVerificarPendiente ||
                        !ui.PuedeReintentarMismaReferencia)
                    {
                        throw new Exception("Tras verificar no encontrado debe permitir reintento con misma ref y seguir bloqueando nuevo cobro.");
                    }

                    ComprobanteInterno comp = new ComprobanteInterno
                    {
                        IdPago = 7,
                        Folio = FolioComprobante.Formatear(7),
                        NombreSocio = "Ana Prueba",
                        Concepto = r2.Concepto,
                        Fecha = r2.FechaPago,
                        Monto = 600m,
                        MedioPago = "Efectivo",
                        OperadorNombre = "Recepción 1"
                    };
                    ui.RegistrarConfirmado(comp, yaEstabaRegistrado: false);
                    if (ui.EstadoActual != EstadoInterfazCobro.Confirmado ||
                        ui.ComprobanteConfirmado == null ||
                        ui.ComprobanteConfirmado.Folio != "COMP-000007" ||
                        ui.ComprobanteConfirmado.EsComprobanteFiscal)
                    {
                        throw new Exception("Estado Confirmado no expuso comprobante interno no fiscal con folio COMP-000007.");
                    }
                });

                // 5. Autorización fail-closed sin sesión y acceso para recepción en comprobantes y VerificarPagoPendiente
                Ejecutar(resultados, "PrepararResumenCobro, VerificarPagoPendiente y comprobantes exigen CobrarPlan y validan entradas", () =>
                {
                    Miembro_Conexion conn = new Miembro_Conexion(connNoSql);
                    AssertLanza<AutorizacionException>(() => conn.PrepararResumenCobro(1, 1, reloj));
                    AssertLanza<AutorizacionException>(() => conn.RegistrarReferenciaPendiente(1, "REF-1"));
                    AssertLanza<AutorizacionException>(() => conn.VerificarPagoPendiente(1, "REF-1"));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantesPorMiembro(1));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantePorPagoId(1));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantePorReferencia("REF-1"));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantePorFolio("COMP-000001"));

                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                        id, "recep.comp", "Recepcion Comprobantes", RolOperador.Recepcion, true, false, reloj));
                    OperadorAutenticado opRecep = new OperadorAutenticado(2L, "recep.comp", "Recepcion Comprobantes", RolOperador.Recepcion, reloj);
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.PrepararResumenCobro(0, 1, reloj));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.PrepararResumenCobro(1, 0, reloj));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.RegistrarReferenciaPendiente(0, "REF-1"));
                        AssertLanza<ArgumentException>(() => conn.RegistrarReferenciaPendiente(1, "  "));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.VerificarPagoPendiente(0, "REF-1"));
                        AssertLanza<ArgumentException>(() => conn.VerificarPagoPendiente(1, "  "));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerComprobantesPorMiembro(0));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerComprobantePorPagoId(0));
                        AssertLanza<ArgumentException>(() => conn.ObtenerComprobantePorReferencia("  "));
                        AssertLanza<ArgumentException>(() => conn.ObtenerComprobantePorFolio("  "));
                    }
                });

                // 6. Bloqueante #1 (en memoria): ControlReintentoCobro persiste InstantaneaPlanMostrado y MedioPago al cerrar/reabrir ventana
                Ejecutar(resultados, "Bloqueante #1: ControlReintentoCobro persiste InstantaneaPlanMostrado y MedioPago al reabrir ventana", () =>
                {
                    RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                    DateTime fecha = new DateTime(2026, 8, 10);
                    InstantaneaPlanMostrado snapOriginal = new InstantaneaPlanMostrado(
                        "Plan Mensual", 500.00m, 1, "Meses", fecha, fecha.AddMonths(1));

                    // Ventana 1 registra referencia pendiente + contexto completo y se cierra sin confirmar
                    ControlReintentoCobro ventana1 = new ControlReintentoCobro(reg);
                    bool eraPend1;
                    string refPend = ventana1.ObtenerOReutilizarReferencia(15, 3, fecha, 500.00m, out eraPend1);
                    ventana1.GuardarContextoPendiente(15, 3, fecha, 500.00m, "transferencia", snapOriginal);

                    // Ventana 2 reabre y recupera referencia + MedioPago + InstantaneaPlanMostrado
                    ControlReintentoCobro ventana2 = new ControlReintentoCobro(reg);
                    ClaveOperacionCobro clave;
                    string refOut;
                    string medioOut;
                    InstantaneaPlanMostrado planOut;
                    if (!ventana2.TryObtenerPendientePorSocio(15, out clave, out refOut) || refOut != refPend)
                        throw new Exception("No recuperó referencia pendiente.");
                    if (!ventana2.TryObtenerMedioPagoPendiente(clave, out medioOut) || medioOut != "Transferencia")
                        throw new Exception("No recuperó MedioPago normalizado ('Transferencia').");
                    if (!ventana2.TryObtenerPlanMostradoPendiente(clave, out planOut) || planOut == null ||
                        planOut.NombrePlan != "Plan Mensual" || planOut.PrecioPlan != 500.00m ||
                        planOut.DuracionPlan != 1 || planOut.UnidadDuracion != "Meses" ||
                        planOut.NuevaVigenciaFin != fecha.AddMonths(1))
                    {
                        throw new Exception("No recuperó la instantánea completa del resumen (PlanMostrado) al reabrir la ventana.");
                    }

                    ventana2.ConfirmarCompletado(15, 3, fecha, 500.00m);
                    if (ventana2.TryObtenerMedioPagoPendiente(clave, out medioOut) ||
                        ventana2.TryObtenerPlanMostradoPendiente(clave, out planOut))
                    {
                        throw new Exception("ConfirmarCompletado no limpió MedioPago ni PlanMostrado pendientes.");
                    }
                });

                // 7. Bloqueante #2 (en memoria): ObtenerOReutilizarReferenciaUnicaPorSocio impide generar nuevo GUID mientras haya pendiente
                Ejecutar(resultados, "Bloqueante #2: ObtenerOReutilizarReferenciaUnicaPorSocio impide generar nueva referencia mientras exista pendiente", () =>
                {
                    RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                    ControlReintentoCobro ctrl = new ControlReintentoCobro(reg);
                    DateTime fecha = new DateTime(2026, 8, 10);

                    bool eraPend1;
                    string ref1 = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 1, fecha, 500m, out eraPend1);
                    if (eraPend1 || string.IsNullOrWhiteSpace(ref1))
                        throw new Exception("Primer intento no debía ser pendiente.");

                    // Reintento con la misma operación sí reutiliza ref1
                    bool eraPend2;
                    string refReintento = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 1, fecha, 500m, out eraPend2);
                    if (!eraPend2 || refReintento != ref1)
                        throw new Exception("El reintento no devolvió la misma referencia.");

                    // Intentar generar un GUID nuevo para el mismo socio (otro plan/fecha/importe) falla cerrado
                    AssertLanza<InvalidOperationException>(() =>
                    {
                        bool ep;
                        ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 2, fecha.AddDays(1), 250m, out ep);
                    });

                    // Otro socio (21) sí puede iniciar su propia operación
                    bool eraPendOtro;
                    string refOtro = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(21, 1, fecha, 500m, out eraPendOtro);
                    if (eraPendOtro || refOtro == ref1)
                        throw new Exception("Otro socio no pudo iniciar su operación.");

                    // Tras confirmar el socio 20, una segunda renovación legítima recibe GUID nuevo
                    ctrl.ConfirmarCompletado(20, 1, fecha, 500m);
                    bool eraPendNueva;
                    string refNueva = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 2, fecha.AddDays(1), 250m, out eraPendNueva);
                    if (eraPendNueva || refNueva == ref1)
                        throw new Exception("Tras confirmar, el socio 20 debía poder iniciar una nueva operación.");
                });

                // 7b. Anulación (en memoria): permite EnCurso -> Selección y ResultadoIncierto -> Selección; rechaza otros estados (#43 #1)
                Ejecutar(resultados, "CoordinadorEstadoCobro: RegistrarAnulacion permite transición EnCurso -> Selección y ResultadoIncierto -> Selección (#43)", () =>
                {
                    CoordinadorEstadoCobro coord = new CoordinadorEstadoCobro();
                    // Desde Selección no procede anular
                    AssertLanza<InvalidOperationException>(() => coord.RegistrarAnulacion("Sin pendiente."));

                    string ref1 = CobroReferencia.GenerarNueva();
                    coord.RegistrarResultadoIncierto(ref1, "Intento en efectivo revertido.", verificadoNoExiste: false, medioPago: "Efectivo");
                    if (!coord.PuedeAnularPendiente || coord.PuedeIniciarNuevoCobro)
                        throw new Exception("Con referencia incierta debía poder anularse y no iniciar un cobro nuevo.");
                    AssertLanza<InvalidOperationException>(() => coord.VolverASeleccion());

                    // Secuencia real de la ventana: ResultadoIncierto -> IniciarGuardado (EnCurso) -> RegistrarAnulacion -> Selección
                    coord.IniciarGuardado(ref1, "Anulando en el servidor...");
                    if (coord.EstadoActual != EstadoInterfazCobro.EnCurso)
                        throw new Exception("IniciarGuardado debía pasar a EnCurso.");

                    coord.RegistrarAnulacion("Cobro pendiente anulado.");
                    if (coord.EstadoActual != EstadoInterfazCobro.Seleccion || coord.PuedeAnularPendiente ||
                        !coord.PuedeIniciarNuevoCobro || !coord.ControlesEdicionHabilitados ||
                        coord.UltimoResumen != null || coord.ReferenciaIncierta != null || coord.MedioPagoSeleccionado != null)
                        throw new Exception("Tras EnCurso -> RegistrarAnulacion el coordinador no quedó en Selección limpia.");

                    // También sigue permitida la transición directa desde ResultadoIncierto
                    coord.RegistrarResultadoIncierto(CobroReferencia.GenerarNueva(), "Segunda incierta.");
                    coord.RegistrarAnulacion("Anulada desde ResultadoIncierto.");
                    if (coord.EstadoActual != EstadoInterfazCobro.Seleccion || !coord.PuedeIniciarNuevoCobro)
                        throw new Exception("Tras ResultadoIncierto -> RegistrarAnulacion no quedó en Selección.");

                    // Desde Confirmado no se permite anular
                    coord.RegistrarConfirmado(new ComprobanteInterno { IdPago = 5, Folio = FolioComprobante.Formatear(5), MedioPago = "Tarjeta" }, false);
                    AssertLanza<InvalidOperationException>(() => coord.RegistrarAnulacion("No debe anular confirmado."));

                    ControlReintentoCobro sinPendiente = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                    AssertLanza<InvalidOperationException>(() => sinPendiente.AnularPendienteEnServidor(new Miembro_Conexion("Data Source=.;Initial Catalog=x;Integrated Security=True"), 30, "Motivo de prueba"));
                });

                // 8. Bloqueante #3 (en memoria): ComprobanteInterno no fabrica folio para pagos sin MedioPago
                Ejecutar(resultados, "Bloqueante #3: ComprobanteInterno.DesdePagoRegistrado devuelve null para pagos sin MedioPago ni folio", () =>
                {
                    PagoRegistrado sinMedio = new PagoRegistrado
                    {
                        Id = 99,
                        IdMiembro = 1,
                        IdMembresia = 1,
                        Fecha = reloj,
                        Monto = 500m,
                        MedioPago = null,
                        FolioComprobante = null
                    };
                    if (ComprobanteInterno.DesdePagoRegistrado(sinMedio) != null)
                        throw new Exception("Se fabricó un comprobante para un pago sin MedioPago ni FolioComprobante.");
                });

                // 9. Bloqueante #1 (en memoria / WPF STA): ningún manejador async void de PagoButWindow deja escapar excepciones (#43)
                Ejecutar(resultados, "PagoButWindow (#43 #1): ningún manejador async void deja escapar excepciones no controladas", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                        id, "recep.ui", "Recepcion UI", RolOperador.Recepcion, true, false, reloj));
                    OperadorAutenticado opUi = new OperadorAutenticado(3L, "recep.ui", "Recepcion UI", RolOperador.Recepcion, reloj);
                    using (SesionOperador.UsarContextoTemporal(opUi, reloj))
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                            ControlReintentoCobro ctrl = new ControlReintentoCobro(reg);
                            DateTime fecha = new DateTime(2026, 8, 10);
                            bool ep;
                            ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(77, 1, fecha, 500m, out ep);
                            ctrl.GuardarContextoPendiente(77, 1, fecha, 500m, "Efectivo",
                                new InstantaneaPlanMostrado("Plan Mensual", 500m, 1, "Meses", fecha, fecha.AddMonths(1)));

                            bool lanzarEnMensaje = false;
                            PagoButWindow win = new PagoButWindow(
                                77,
                                ctrl,
                                () => new Miembro_Conexion(connNoSql),
                                () => new Membresias_conexion(connNoSql),
                                (msg, title, btn, img) =>
                                {
                                    if (lanzarEnMensaje)
                                        throw new InvalidOperationException("Fallo simulado en cuadro de diálogo");
                                    return MessageBoxResult.Yes;
                                });

                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.ResultadoIncierto)
                                throw new Exception("La ventana con pendiente debía iniciar en ResultadoIncierto.");

                            // 1) Forzar excepción antes del try interno en btnAnularPendiente_Click (MessageBox falla)
                            lanzarEnMensaje = true;
                            win.btnAnularPendiente.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 5000);
                            if (win.CobroEnCurso)
                                throw new Exception("CobroEnCurso quedó bloqueado tras error inesperado en btnAnularPendiente_Click.");

                            // 2) Forzar excepción en regPagoButton_Click (MessageBox falla en validación previa)
                            win.btnConfirmarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 5000);
                            if (win.CobroEnCurso)
                                throw new Exception("CobroEnCurso quedó bloqueado tras error inesperado en regPagoButton_Click.");

                            // 3) Forzar fallo en btnVerificarCobro_Click (conexión no alcanzable)
                            lanzarEnMensaje = false;
                            win.btnVerificarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 10000);
                            if (win.CobroEnCurso)
                                throw new Exception("CobroEnCurso quedó bloqueado tras error en btnVerificarCobro_Click.");
                        });
                    }
                });
            }
            finally
            {
                MedioPagoCatalogo.RestablecerPorDefecto();
                RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>
        /// Bloqueante #1 (ronda 1 de #43): base con la 005 actual aplicada pero SIN la 007 (actualización parcial).
        /// Sin dbo.ReferenciasCobroEmitidas no puede validarse la titularidad, así que la anulación debe fallar
        /// con EsquemaIncompletoException sin escribir anulaciones ni auditoría (antes del arreglo se insertaba).
        /// </summary>
        public static List<ComprobanteTestResultado> EjecutarPruebasEsquemaSin007(
            string adminConnectionString,
            string runtimeConnectionString,
            long operadorId,
            long idSocioA,
            long idSocioB)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id =>
                new OperadorResumen(id, "recep.upg005", "Recepcion Upgrade 005", RolOperador.Recepcion, true, false, relojUtc));
            OperadorAutenticado op = new OperadorAutenticado(
                operadorId, "recep.upg005", "Recepcion Upgrade 005", RolOperador.Recepcion, relojUtc);

            try
            {
                using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                {
                    Ejecutar(resultados, "SQL Bloqueante #1 (#43 r1): con 005 sin 007, AnularReferenciaPendiente falla con EsquemaIncompletoException (ni el titular ni otro socio anulan) sin escribir anulación ni auditoría", () =>
                    {
                        Miembro_Conexion miembros = new Miembro_Conexion(runtimeConnectionString);
                        long anuladasAntes;
                        long auditAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL THEN 1 ELSE 0 END;") != 1)
                            {
                                throw new Exception("Fixture inválida: se esperaba la 005 aplicada sin la 007.");
                            }

                            anuladasAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;");
                            auditAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA';");
                        }

                        string refA = "ref-sin007-a-" + Guid.NewGuid().ToString("N").Substring(0, 8);
                        // El registro de titularidad no puede persistirse sin la 007 (el cobro sigue funcionando)
                        miembros.RegistrarReferenciaPendiente(idSocioA, refA);

                        EsquemaIncompletoException exCruzada = null;
                        try { miembros.AnularReferenciaPendiente(idSocioB, refA, "Anulacion cruzada sin 007"); }
                        catch (EsquemaIncompletoException ex) { exCruzada = ex; }
                        if (exCruzada == null)
                            throw new Exception("La anulación cruzada (socio B sobre la referencia de A) con 005 sin 007 no falló con EsquemaIncompletoException.");
                        if (exCruzada.MigracionRequerida != "007_anulacion_titularidad.sql" || exCruzada.Message.IndexOf("007_anulacion_titularidad.sql", StringComparison.Ordinal) < 0)
                            throw new Exception("El mensaje de esquema incompleto no indica la migración 007: " + exCruzada.Message);

                        AssertLanza<EsquemaIncompletoException>(() => miembros.AnularReferenciaPendiente(idSocioA, refA, "Anulacion del titular sin 007"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long anuladasDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;");
                            long auditDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA';");
                            if (anuladasDespues != anuladasAntes || auditDespues != auditAntes)
                                throw new Exception("Con esquema incompleto se escribieron anulaciones (" + anuladasAntes + "->" + anuladasDespues + ") o auditoría (" + auditAntes + "->" + auditDespues + ").");
                        }
                    });
                }
            }
            finally
            {
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        public static List<ComprobanteTestResultado> EjecutarPruebasSqlEnVivo(
            string adminConnectionString,
            string runtimeConnectionString,
            string rcsiAdminConnectionString,
            string rcsiRuntimeConnectionString,
            long adminOperadorId,
            long recepcionOperadorId,
            long rcsiOperadorId)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            MedioPagoCatalogo.RestablecerPorDefecto();

            Autorizacion.ConfigurarValidadorOperador(id =>
            {
                if (id == recepcionOperadorId || id == rcsiOperadorId)
                {
                    return new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc);
                }
                return new OperadorResumen(id, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, true, false, relojUtc);
            });

            if (adminOperadorId <= 0 || recepcionOperadorId <= 0 || rcsiOperadorId <= 0 ||
                adminOperadorId == recepcionOperadorId || adminOperadorId == rcsiOperadorId || recepcionOperadorId == rcsiOperadorId)
            {
                throw new InvalidOperationException("Fixture inválida: los IDs de operador deben ser positivos y distintos (admin=" +
                    adminOperadorId + ", recepcion=" + recepcionOperadorId + ", rcsi=" + rcsiOperadorId + ").");
            }

            OperadorAutenticado opAdmin = new OperadorAutenticado(
                adminOperadorId, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, relojUtc);
            OperadorAutenticado opRecep = new OperadorAutenticado(
                recepcionOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc);
            OperadorAutenticado opRcsi = new OperadorAutenticado(
                rcsiOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc);

            using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
            {
                try
                {
                    Miembro_Conexion miembrosRuntime = new Miembro_Conexion(runtimeConnectionString);
                    Membresias_conexion planesRuntime = new Membresias_conexion(runtimeConnectionString);

                    long idPlanMensual;
                    long idPlanQuincenal;
                    long idPlanRetirable;
                    long idSocioNuevo;
                    long idSocioAnticipado;
                    long idSocioBaja;

                    using (SqlConnection conn = new SqlConnection(adminConnectionString))
                    {
                        conn.Open();
                        idPlanMensual = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp';");
                        idPlanQuincenal = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Quincenal Comp';");
                        idPlanRetirable = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Retirable Comp';");
                        idSocioNuevo = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp';");
                        idSocioAnticipado = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Anticipado Comp';");
                        idSocioBaja = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Baja Comp';");
                    }

                    // SQL 1: PrepararResumenCobro calcula vigencia con la misma lógica del servidor (nuevo y anticipado)
                    Ejecutar(resultados, "SQL: PrepararResumenCobro calcula socio, plan, monto y nueva vigencia idéntica al servidor", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 10, 0, 0);
                        ResumenCobro resNuevo = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha);
                        if (resNuevo.NombreSocio != "Socio Nuevo Comp" ||
                            resNuevo.NombrePlan != "Plan Mensual Comp" ||
                            resNuevo.PrecioPlan != 500.00m ||
                            resNuevo.EsRenovacionAnticipada ||
                            resNuevo.NuevaVigenciaInicio != fecha ||
                            resNuevo.NuevaVigenciaFin != fecha.AddMonths(1))
                        {
                            throw new Exception("Resumen para socio nuevo incorrecto.");
                        }

                        ResumenCobro resAnt = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanMensual, fecha);
                        if (!resAnt.EsRenovacionAnticipada ||
                            resAnt.NuevaVigenciaInicio != new DateTime(2026, 7, 1) ||
                            resAnt.NuevaVigenciaFin != new DateTime(2026, 9, 20))
                        {
                            throw new Exception("Resumen para renovación anticipada no preservó días restantes (obtenido " + resAnt.NuevaVigenciaInicio + ".." + resAnt.NuevaVigenciaFin + ").");
                        }
                    });

                    // SQL 2: Medio de pago Y PlanMostrado obligatorios en BD con migración 005
                    Ejecutar(resultados, "SQL: Cobro sin medio de pago, con medio inválido o con PlanMostrado=null es rechazado sin insertar pagos", () =>
                    {
                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        DateTime fecha = new DateTime(2026, 8, 10, 10, 5, 0);
                        SolicitudCobro sinMedio = new SolicitudCobro(idSocioNuevo, idPlanMensual, CobroReferencia.GenerarNueva(), fecha, 500.00m);
                        SolicitudCobro sinPlanMostrado = new SolicitudCobro(idSocioNuevo, idPlanMensual, CobroReferencia.GenerarNueva(), fecha, 500.00m, "Efectivo", null);
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoIdempotente(sinMedio));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoIdempotente(sinPlanMostrado));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), "Efectivo", null));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), ""));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), "Cripto"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("Se insertaron pagos pese a faltar MedioPago o PlanMostrado.");
                        }
                    });

                    // SQL 3: Cobro confirmado con Efectivo/Tarjeta/Transferencia emite folio único y comprobante completo
                    long idPagoEfectivo = 0;
                    string folioEfectivo = null;
                    string refEfectivo = CobroReferencia.GenerarNueva();
                    Ejecutar(resultados, "SQL: Cobros con Efectivo, Tarjeta y Transferencia guardan medio de pago, operador, vigencia y folio único", () =>
                    {
                        DateTime fecha1 = new DateTime(2026, 8, 10, 10, 10, 0);
                        ResumenCobro resumen1 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha1);
                        ResultadoRegistroPago r1 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen1, "Efectivo", refEfectivo));

                        if (!r1.Exitoso || r1.FueReintentoIdempotente || r1.Comprobante == null)
                            throw new Exception("Cobro Efectivo falló.");

                        idPagoEfectivo = r1.IdPago;
                        folioEfectivo = r1.FolioComprobante;

                        ComprobanteInterno c1 = r1.Comprobante;
                        if (c1.Folio != FolioComprobante.Formatear(idPagoEfectivo) ||
                            c1.MedioPago != "Efectivo" ||
                            c1.NombreSocio != "Socio Nuevo Comp" ||
                            c1.Monto != 500.00m ||
                            c1.OperadorUsuario != "recep.sql.comp" ||
                            c1.OperadorNombre != "Recepcion SQL Comprobantes" ||
                            c1.VigenciaInicio != resumen1.NuevaVigenciaInicio ||
                            c1.VigenciaFin != resumen1.NuevaVigenciaFin ||
                            c1.EsComprobanteFiscal)
                        {
                            throw new Exception("Comprobante interno incompleto o inconsistente tras cobro Efectivo.");
                        }

                        DateTime fecha2 = new DateTime(2026, 8, 10, 10, 15, 0);
                        ResumenCobro resumen2 = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fecha2);
                        ResultadoRegistroPago r2 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen2, "Tarjeta", CobroReferencia.GenerarNueva()));
                        if (!r2.Exitoso || r2.Comprobante.MedioPago != "Tarjeta" || r2.FolioComprobante == folioEfectivo)
                            throw new Exception("Cobro Tarjeta no generó folio distinto o no persistió MedioPago.");

                        DateTime fecha3 = new DateTime(2026, 8, 10, 10, 20, 0);
                        ResumenCobro resumen3 = miembrosRuntime.PrepararResumenCobro(idSocioBaja, idPlanMensual, fecha3);
                        ResultadoRegistroPago r3 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen3, "Transferencia", CobroReferencia.GenerarNueva()));
                        if (!r3.Exitoso || r3.Comprobante.MedioPago != "Transferencia" ||
                            r3.FolioComprobante == folioEfectivo || r3.FolioComprobante == r2.FolioComprobante)
                        {
                            throw new Exception("Cobro Transferencia no generó folio único o no persistió MedioPago.");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long auditOk = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id AND detalle LIKE N'%MedioPago=Efectivo%' AND detalle LIKE N'%' + @Folio + N'%';",
                                new SqlParameter("@Id", idPagoEfectivo),
                                new SqlParameter("@Folio", folioEfectivo));
                            if (auditOk != 1)
                                throw new Exception("Auditoría COBRO_PLAN no incluyó MedioPago y Folio esperados.");
                        }
                    });

                    // SQL 4: Cambio de PRECIO del plan entre resumen y confirmación -> rechazado, pide reconfirmar
                    Ejecutar(resultados, "SQL: Cambio de precio del plan entre resumen y confirmación se rechaza sin cobrar y devuelve resumen actualizado", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 11, 0, 0);
                        ResumenCobro resumenMostrado = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha);

                        long pagosAntes;
                        DateTime finAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            finAntes = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioNuevo));
                        }

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.EditarMembresia(new Membresias_agregar(idPlanMensual, "Plan Mensual Comp", 1, 650.00m, "Meses")))
                                throw new Exception("No se pudo editar precio del plan.");
                        }

                        PlanModificadoDuranteCobroException exDetectada = null;
                        try
                        {
                            miembrosRuntime.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(resumenMostrado, "Efectivo", CobroReferencia.GenerarNueva()));
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exDetectada = ex;
                        }

                        if (exDetectada == null || exDetectada.ResumenActualizado == null || exDetectada.ResumenActualizado.PrecioPlan != 650.00m)
                            throw new Exception("No se lanzó PlanModificadoDuranteCobroException con el resumen actualizado a 650.00.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            DateTime finDespues = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioNuevo));
                            if (pagosDespues != pagosAntes || finDespues != finAntes)
                                throw new Exception("El rechazo por cambio de precio dejó cambios parciales en BD.");
                        }

                        ResultadoRegistroPago reconfirmado = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(exDetectada.ResumenActualizado, "Efectivo", CobroReferencia.GenerarNueva()));
                        if (!reconfirmado.Exitoso || reconfirmado.Pago.Monto != 650.00m)
                            throw new Exception("La reconfirmación tras cambio de precio no cobró el nuevo importe 650.00.");
                    });

                    // SQL 5: Cambio de DURACIÓN del plan entre resumen y confirmación -> rechazado sin cobrar
                    Ejecutar(resultados, "SQL: Cambio de duración del plan entre resumen y confirmación se rechaza sin cobrar y recalcula vigencia", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 11, 30, 0);
                        ResumenCobro resumenMostrado = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fecha);

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.EditarMembresia(new Membresias_agregar(idPlanQuincenal, "Plan Quincenal Comp", 20, 250.00m, "Días")))
                                throw new Exception("No se pudo editar duración del plan.");
                        }

                        PlanModificadoDuranteCobroException exDetectada = null;
                        try
                        {
                            miembrosRuntime.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(resumenMostrado, "Tarjeta", CobroReferencia.GenerarNueva()));
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exDetectada = ex;
                        }

                        if (exDetectada == null || exDetectada.ResumenActualizado == null || exDetectada.ResumenActualizado.DuracionPlan != 20)
                            throw new Exception("No se detectó cambio de duración (15 -> 20 Días).");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("El rechazo por cambio de duración insertó un pago indebido.");
                        }
                    });

                    // SQL 6: Retiro del plan entre resumen y confirmación -> rechazado sin cobrar
                    Ejecutar(resultados, "SQL: Retiro del plan entre resumen y confirmación lanza PlanModificadoDuranteCobroException (ResumenActualizado null)", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 11, 45, 0);
                        ResumenCobro resumenMostrado = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanRetirable, fecha);

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.RetirarMembresia(idPlanRetirable))
                                throw new Exception("No se pudo retirar el plan.");
                        }

                        PlanModificadoDuranteCobroException exDetectada = null;
                        try
                        {
                            miembrosRuntime.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(resumenMostrado, "Efectivo", CobroReferencia.GenerarNueva()));
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exDetectada = ex;
                        }

                        if (exDetectada == null || exDetectada.ResumenActualizado != null)
                            throw new Exception("Retiro de plan no lanzó PlanModificadoDuranteCobroException con ResumenActualizado null.");
                    });

                    // SQL 7 (Bloqueante #1): Reabrir ventana tras intento revertido + plan modificado -> reintento con misma ref exige reconfirmación
                    Ejecutar(resultados, "SQL Bloqueante #1: Reintentar con misma referencia tras reabrir ventana conserva PlanMostrado y rechaza si el plan cambió", () =>
                    {
                        RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                        DateTime fecha = new DateTime(2026, 8, 10, 12, 0, 0);

                        // Ventana 1 muestra resumen ($650, 1 Meses), guarda pendiente + contexto, falla/revierte y cierra
                        ResumenCobro resumenV1 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha);
                        ControlReintentoCobro ventana1 = new ControlReintentoCobro(registro);
                        bool eraPend1;
                        string refPendiente = ventana1.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioNuevo, idPlanMensual, fecha, resumenV1.PrecioPlan, out eraPend1);
                        ventana1.GuardarContextoPendiente(
                            idSocioNuevo, idPlanMensual, fecha, resumenV1.PrecioPlan, "Tarjeta", resumenV1.CrearInstantaneaPlan());

                        // Mientras la ventana estuvo cerrada, admin edita precio ($650 -> $720) y duración (1 -> 2 Meses)
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.EditarMembresia(new Membresias_agregar(idPlanMensual, "Plan Mensual Comp", 2, 720.00m, "Meses")))
                                throw new Exception("No se pudo editar plan entre cierre y reapertura.");
                        }

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        // Ventana 2 reabre, recupera referencia + medio + PlanMostrado, verifica en servidor (no existe) y reintenta con misma ref
                        ControlReintentoCobro ventana2 = new ControlReintentoCobro(registro);
                        ClaveOperacionCobro claveRec;
                        string refRec;
                        string medioRec;
                        InstantaneaPlanMostrado planRec;
                        if (!ventana2.TryObtenerPendientePorSocio(idSocioNuevo, out claveRec, out refRec) ||
                            !ventana2.TryObtenerMedioPagoPendiente(claveRec, out medioRec) ||
                            !ventana2.TryObtenerPlanMostradoPendiente(claveRec, out planRec) ||
                            refRec != refPendiente || planRec == null)
                        {
                            throw new Exception("Ventana 2 no recuperó referencia, medio de pago e instantánea del resumen.");
                        }

                        if (miembrosRuntime.VerificarPagoPendiente(idSocioNuevo, refRec) != null)
                            throw new Exception("La referencia revertida no debía existir todavía en SQL.");

                        PlanModificadoDuranteCobroException exReintento = null;
                        try
                        {
                            miembrosRuntime.RegistrarPago(
                                idSocioNuevo, claveRec.IdMembresia, claveRec.FechaPago, claveRec.Monto, refRec, medioRec, planRec);
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exReintento = ex;
                        }

                        if (exReintento == null || exReintento.ResumenActualizado == null ||
                            exReintento.ResumenActualizado.PrecioPlan != 720.00m ||
                            exReintento.ResumenActualizado.DuracionPlan != 2)
                        {
                            throw new Exception("El reintento tras reabrir ventana no detectó el cambio de plan ($650/1M -> $720/2M).");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("El reintento rechazado por cambio de plan insertó un pago indebido.");
                        }

                        // Tras reconfirmar con el resumen actualizado, el cobro sí se registra con $720 y 2 Meses
                        ResultadoRegistroPago reconf = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(exReintento.ResumenActualizado, medioRec, CobroReferencia.GenerarNueva()));
                        if (!reconf.Exitoso || reconf.Pago.Monto != 720.00m || reconf.Pago.DuracionPlanHistorico != 2)
                            throw new Exception("La reconfirmación posterior no aplicó el plan actualizado.");
                    });

                    // SQL 8: Recuperación tras resultado incierto (ya confirmado) recupera el pago original aunque el plan cambió después
                    Ejecutar(resultados, "SQL: Verificación tras resultado incierto recupera el pago original aunque el plan haya cambiado después (sin duplicar)", () =>
                    {
                        PagoRegistrado verificado = miembrosRuntime.VerificarPagoPendiente(idSocioNuevo, refEfectivo);
                        if (verificado == null || verificado.Id != idPagoEfectivo || verificado.FolioComprobante != folioEfectivo || verificado.MedioPago != "Efectivo")
                            throw new Exception("VerificarPagoPendiente no devolvió el pago con folio y medio de pago originales.");

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        InstantaneaPlanMostrado snapOriginal = new InstantaneaPlanMostrado("Plan Mensual Comp", 500.00m, 1, "Meses");
                        ResultadoRegistroPago reintento = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioNuevo, idPlanMensual, refEfectivo, new DateTime(2026, 8, 10, 10, 10, 0), 500.00m, "Efectivo", snapOriginal));

                        if (!reintento.Exitoso || !reintento.FueReintentoIdempotente || reintento.IdPago != idPagoEfectivo || reintento.FolioComprobante != folioEfectivo)
                            throw new Exception("El reintento idempotente no recuperó el pago original tras cambio posterior del plan.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("El reintento duplicó filas en dbo.Pagos.");
                        }
                    });

                    // SQL 9: Reconsulta / reimpresión NO crea pagos, funciona para recepción/admin, y pagos legados sin medio NO tienen folio/comprobante
                    Ejecutar(resultados, "SQL: Reconsultar comprobantes no crea cargos, conserva datos tras baja y excluye pagos legados sin medio", () =>
                    {
                        long pagosAntes;
                        long auditsAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            auditsAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN';");
                        }

                        // Pago legado id=1 (sin MedioPago) NO devuelve comprobante ni tiene folio
                        if (miembrosRuntime.ObtenerComprobantePorPagoId(1) != null)
                            throw new Exception("Un pago legado sin MedioPago (id=1) no debe devolver comprobante.");

                        List<ComprobanteInterno> histRecep = miembrosRuntime.ObtenerComprobantesPorMiembro(idSocioNuevo);
                        if (histRecep.Count < 3 || histRecep.Any(c => string.IsNullOrWhiteSpace(c.MedioPago) || string.IsNullOrWhiteSpace(c.Folio)))
                            throw new Exception("Recepción no obtuvo comprobantes válidos con MedioPago y Folio.");

                        ComprobanteInterno porId = miembrosRuntime.ObtenerComprobantePorPagoId(idPagoEfectivo);
                        ComprobanteInterno porRef = miembrosRuntime.ObtenerComprobantePorReferencia(refEfectivo);
                        ComprobanteInterno porFolio = miembrosRuntime.ObtenerComprobantePorFolio(folioEfectivo);

                        if (porId == null || porRef == null || porFolio == null ||
                            porId.Folio != folioEfectivo || porRef.Folio != folioEfectivo || porFolio.IdPago != idPagoEfectivo ||
                            porId.Monto != 500.00m || porId.MedioPago != "Efectivo" || porId.OperadorUsuario != "recep.sql.comp")
                        {
                            throw new Exception("Reconsulta por Id/Referencia/Folio devolvió datos incompletos o distintos.");
                        }

                        List<ComprobanteInterno> histBajaAntes = miembrosRuntime.ObtenerComprobantesPorMiembro(idSocioBaja);
                        if (histBajaAntes.Count != 1)
                            throw new Exception("Socio Baja debía tener 1 comprobante.");
                        long idPagoBaja = histBajaAntes[0].IdPago;

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!miembrosRuntime.EliminarUsuario(idSocioBaja))
                                throw new Exception("No se pudo dar de baja al socio de prueba.");

                            ComprobanteInterno trasBaja = miembrosRuntime.ObtenerComprobantePorPagoId(idPagoBaja);
                            if (trasBaja == null || trasBaja.NombreSocio != "Socio Baja Comp" || trasBaja.MedioPago != "Transferencia" || trasBaja.IdMiembro.HasValue)
                                throw new Exception("Comprobante tras baja del socio perdió nombre histórico o medio de pago.");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            long auditsDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN';");
                            if (pagosDespues != pagosAntes || auditsDespues != auditsAntes)
                                throw new Exception("Reconsultar comprobantes alteró conteos de Pagos o Auditoría COBRO_PLAN.");
                        }
                    });

                    // SQL 10 (Bloqueante #3): RegistrarPagoHistorial en BD 005 exige MedioPago y guarda OperadorId/Folio
                    Ejecutar(resultados, "SQL Bloqueante #3: RegistrarPagoHistorial exige MedioPago y registra OperadorId/Folio en BD 005", () =>
                    {
                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        AssertLanza<ArgumentException>(() =>
                            miembrosRuntime.RegistrarPagoHistorial(idPlanMensual, new DateTime(2026, 8, 10, 12, 30, 0), 720.00m, idSocioNuevo, CobroReferencia.GenerarNueva()));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosTrasRechazo = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosTrasRechazo != pagosAntes)
                                throw new Exception("RegistrarPagoHistorial sin MedioPago insertó una fila indebida.");
                        }

                        string refHist = CobroReferencia.GenerarNueva();
                        bool okHist = miembrosRuntime.RegistrarPagoHistorial(
                            idPlanMensual, new DateTime(2026, 8, 10, 12, 31, 0), 720.00m, idSocioNuevo, refHist, "Transferencia");
                        if (!okHist || miembrosRuntime.UltimoResultadoPago == null ||
                            miembrosRuntime.UltimoResultadoPago.Pago.MedioPago != "Transferencia" ||
                            miembrosRuntime.UltimoResultadoPago.Pago.OperadorId != recepcionOperadorId ||
                            string.IsNullOrWhiteSpace(miembrosRuntime.UltimoResultadoPago.FolioComprobante))
                        {
                            throw new Exception("RegistrarPagoHistorial con MedioPago no registró OperadorId o FolioComprobante.");
                        }
                    });

                    // SQL 11: Unicidad de FolioComprobante en pagos con MedioPago y NULL en legados sin MedioPago
                    Ejecutar(resultados, "SQL: Todos los pagos con MedioPago tienen FolioComprobante único y los legados sin MedioPago tienen NULL", () =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long conMedio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE MedioPago IS NOT NULL;");
                            long foliosDistintos = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(DISTINCT FolioComprobante) FROM dbo.Pagos WHERE FolioComprobante IS NOT NULL;");
                            long legadosConFolio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NOT NULL;");
                            long nuevosSinFolio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE MedioPago IS NOT NULL AND (FolioComprobante IS NULL OR FolioComprobante NOT LIKE N'COMP-[0-9][0-9][0-9][0-9][0-9][0-9]%');");
                            if (conMedio < 5 || conMedio != foliosDistintos || legadosConFolio != 0 || nuevosSinFolio != 0)
                            {
                                throw new Exception("Inconsistencia de folios (se esperan conMedio>=5 y conMedio=distintos): conMedio=" + conMedio + ", distintos=" + foliosDistintos + ", legadosConFolio=" + legadosConFolio + ", nuevosSinFolio=" + nuevosSinFolio);
                            }
                        }
                    });

                    // SQL 13 (Ronda 2, bloqueante): anular la referencia pendiente tras un intento revertido
                    Ejecutar(resultados, "SQL Anulación: tras intento revertido, anular libera la pendiente, rechaza reintentos con la referencia anulada y permite cobrar con tarjeta", () =>
                    {
                        RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                        ControlReintentoCobro ventana = new ControlReintentoCobro(registro);
                        DateTime fecha = new DateTime(2026, 8, 10, 14, 0, 0);
                        ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fecha);

                        // Intento en efectivo (camino de la ventana): pendiente + contexto + titularidad registrada en servidor; la transacción se revirtió (sin pago)
                        bool eraPend;
                        string refEfectivoRevertido = ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, out eraPend);
                        ventana.GuardarContextoPendiente(idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, "Efectivo", resumen.CrearInstantaneaPlan());
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocioAnticipado, refEfectivoRevertido);

                        // Mientras siga pendiente no se puede generar otra referencia (otro plan/medio)
                        AssertLanza<InvalidOperationException>(() =>
                        {
                            bool ep;
                            ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(idSocioAnticipado, idPlanMensual, fecha, 720.00m, out ep);
                        });

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        // Una anulación que falla (motivo inválido) conserva la pendiente
                        AssertLanza<ArgumentException>(() => ventana.AnularPendienteEnServidor(miembrosRuntime, idSocioAnticipado, " "));
                        ClaveOperacionCobro claveTmp;
                        string refTmp;
                        if (!ventana.TryObtenerPendientePorSocio(idSocioAnticipado, out claveTmp, out refTmp) || refTmp != refEfectivoRevertido)
                            throw new Exception("Una anulación fallida liberó la referencia pendiente.");

                        ResultadoAnulacionReferencia anul = ventana.AnularPendienteEnServidor(miembrosRuntime, idSocioAnticipado, "El socio prefiere pagar con tarjeta");
                        if (anul.Estado != EstadoAnulacionReferencia.Anulada || !anul.IdAnulacion.HasValue || anul.ReferenciaOperacion != refEfectivoRevertido)
                            throw new Exception("La anulación no devolvió estado Anulada con su identificador.");
                        if (ventana.TryObtenerPendientePorSocio(idSocioAnticipado, out claveTmp, out refTmp))
                            throw new Exception("Tras anular en el servidor la pendiente local no se liberó.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long filaAnulada = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE id = @Id AND ReferenciaOperacion = @Ref AND IdMiembro = @M AND OperadorId = @Op AND OperadorUsuario = N'recep.sql.comp' AND Motivo = N'El socio prefiere pagar con tarjeta';",
                                new SqlParameter("@Id", anul.IdAnulacion.Value), new SqlParameter("@Ref", refEfectivoRevertido),
                                new SqlParameter("@M", idSocioAnticipado), new SqlParameter("@Op", recepcionOperadorId));
                            long auditAnul = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND entidadId = @Id AND operadorId = @Op AND detalle LIKE N'%' + @Ref + N'%';",
                                new SqlParameter("@Id", anul.IdAnulacion.Value), new SqlParameter("@Op", recepcionOperadorId), new SqlParameter("@Ref", refEfectivoRevertido));
                            if (filaAnulada != 1 || auditAnul != 1)
                                throw new Exception("Anulación sin registro (" + filaAnulada + ") o sin auditoría COBRO_ANULAR_REFERENCIA (" + auditAnul + ").");
                        }

                        // Reintentos con la referencia anulada: rechazados por todos los caminos de cobro, sin insertar pagos
                        InstantaneaPlanMostrado snap = resumen.CrearInstantaneaPlan();
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioAnticipado, idPlanQuincenal, refEfectivoRevertido, fecha, resumen.PrecioPlan, "Efectivo", snap)));
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPago(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, refEfectivoRevertido, "Tarjeta", snap));
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPagoHistorial(
                            idPlanQuincenal, fecha, resumen.PrecioPlan, idSocioAnticipado, refEfectivoRevertido, "Efectivo"));

                        // Anular de nuevo es idempotente
                        ResultadoAnulacionReferencia otraVez = miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refEfectivoRevertido, "Reintento de anulación");
                        if (otraVez.Estado != EstadoAnulacionReferencia.YaAnulada || otraVez.IdAnulacion != anul.IdAnulacion)
                            throw new Exception("Repetir la anulación no fue idempotente (YaAnulada).");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;") != pagosAntes)
                                throw new Exception("Un reintento con la referencia anulada insertó un pago.");
                        }

                        // Cobro nuevo con tarjeta: referencia distinta y pago registrado
                        bool eraPendNueva;
                        string refTarjeta = ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, out eraPendNueva);
                        if (eraPendNueva || refTarjeta == refEfectivoRevertido)
                            throw new Exception("Tras anular no se generó una referencia nueva.");

                        ResultadoRegistroPago tarjeta = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen, "Tarjeta", refTarjeta));
                        if (!tarjeta.Exitoso || tarjeta.FueReintentoIdempotente || tarjeta.Pago.MedioPago != "Tarjeta" || tarjeta.Comprobante == null)
                            throw new Exception("El cobro nuevo con tarjeta tras anular no se registró.");
                        ventana.ConfirmarCompletado(idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan);

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;") != pagosAntes + 1)
                                throw new Exception("El cobro con tarjeta no dejó exactamente un pago nuevo.");
                        }
                    });

                    // SQL 14: anular la referencia de un cobro que sí quedó registrado no anula y devuelve el comprobante
                    Ejecutar(resultados, "SQL Anulación: si el cobro ya existe la anulación falla, muestra su comprobante y no registra anulación; otro socio recibe conflicto", () =>
                    {
                        RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes(() => refEfectivo);
                        ControlReintentoCobro ventana = new ControlReintentoCobro(registro);
                        bool eraPend;
                        ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(idSocioNuevo, idPlanMensual, new DateTime(2026, 8, 10, 10, 10, 0), 500.00m, out eraPend);

                        ResultadoAnulacionReferencia r = ventana.AnularPendienteEnServidor(miembrosRuntime, idSocioNuevo, "Cancelación tras resultado incierto");
                        if (r.Estado != EstadoAnulacionReferencia.YaRegistrado || r.LiberaReferencia || r.PagoExistente == null ||
                            r.PagoExistente.Id != idPagoEfectivo || r.Comprobante == null || r.Comprobante.Folio != folioEfectivo)
                            throw new Exception("La anulación de un cobro ya registrado no devolvió el pago y su comprobante.");

                        ClaveOperacionCobro claveTmp;
                        string refTmp;
                        if (ventana.TryObtenerPendientePorSocio(idSocioNuevo, out claveTmp, out refTmp))
                            throw new Exception("La pendiente debía marcarse como completada al encontrarse el cobro.");

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refEfectivo, "Socio equivocado"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refEfectivo)) != 0)
                                throw new Exception("Se registró una anulación para una referencia con pago existente.");
                        }
                    });

                    // SQL 12 (Bloqueante #2 / Issue #35 + Menor #1 de #43): RCSI activado mediante camino REAL de cobro
                    Ejecutar(resultados, "SQL Bloqueante #2 (#35/#43): Con RCSI y cobro real en curso, ObtenerPagoPorReferencia y VerificarPagoPendiente esperan y devuelven el pago confirmado", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opRcsi, relojUtc))
                        {
                            long idPlanRcsi;
                            long idSocioRcsi;
                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                long rcsiOn = EjecutarEscalarLong(c, "SELECT CAST(is_read_committed_snapshot_on AS BIGINT) FROM sys.databases WHERE name = DB_NAME();");
                                if (rcsiOn != 1)
                                    throw new Exception("La base de prueba RCSI no tiene READ_COMMITTED_SNAPSHOT activado.");
                                idPlanRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Membresias;");
                                idSocioRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Miembros;");
                            }

                            Miembro_Conexion rcsiClient = new Miembro_Conexion(rcsiRuntimeConnectionString);

                            // Caso A: Cobro REAL (RegistrarPago) pausado en AuditoriaOperaciones (ya ejecutó INSERT INTO dbo.Pagos sin COMMIT) bajo RCSI.
                            DateTime fechaA = new DateTime(2026, 8, 10, 13, 0, 0);
                            ResumenCobro resA = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaA);
                            string refRcsiA = CobroReferencia.GenerarNueva();
                            rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refRcsiA);
                            Task<bool> tareaCobroA;
                            Task<PagoRegistrado> tareaConsulta;
                            using (SqlConnection holdAuditConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                holdAuditConn.Open();
                                long spidHoldAudit = EjecutarEscalarLong(holdAuditConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction txHold = holdAuditConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdHold = new SqlCommand("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (TABLOCKX);", holdAuditConn, txHold))
                                    {
                                        cmdHold.ExecuteScalar();
                                    }

                                    tareaCobroA = Task.Run(() => rcsiClient.RegistrarPago(
                                        idSocioRcsi, idPlanRcsi, fechaA, resA.PrecioPlan, refRcsiA, "Efectivo", resA.CrearInstantaneaPlan()));
                                    long spidCobroA = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldAudit, tareaCobroA, "RegistrarPago pausado en AuditoriaOperaciones bajo RCSI");

                                    // Demostrar que una lectura normal SIN READCOMMITTEDLOCK devuelve 0 bajo RCSI (el bug original)
                                    using (SqlConnection snapConn = new SqlConnection(rcsiAdminConnectionString))
                                    {
                                        snapConn.Open();
                                        long sinBloqueo = EjecutarEscalarLong(snapConn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refRcsiA));
                                        if (sinBloqueo != 0)
                                            throw new Exception("Bajo RCSI una lectura sin READCOMMITTEDLOCK debía ver 0 filas antes de COMMIT.");
                                    }

                                    // ObtenerPagoPorReferencia usa WITH (READCOMMITTEDLOCK): debe BLOQUEARSE directamente sobre spidCobroA
                                    tareaConsulta = Task.Run(() => rcsiClient.ObtenerPagoPorReferencia(refRcsiA));
                                    EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidCobroA, tareaConsulta, "ObtenerPagoPorReferencia esperando a RegistrarPago bajo RCSI");

                                    txHold.Commit();
                                }
                            }

                            if (!tareaCobroA.Wait(10000) || !tareaCobroA.Result)
                                throw new Exception("RegistrarPago real en Caso A RCSI no completó exitosamente.");
                            if (!tareaConsulta.Wait(10000))
                                throw new Exception("ObtenerPagoPorReferencia no completó tras COMMIT de RegistrarPago bajo RCSI.");

                            PagoRegistrado encontrado = tareaConsulta.Result;
                            if (encontrado == null || encontrado.ReferenciaOperacion != refRcsiA || string.IsNullOrWhiteSpace(encontrado.FolioComprobante))
                                throw new Exception("ObtenerPagoPorReferencia devolvió vacío o incompleto tras el COMMIT bajo RCSI.");

                            // Caso B: Cobro REAL (RegistrarPago) pausado en dbo.Membresias (ya tomó UPDLOCK en dbo.Miembros, aún antes del INSERT en Pagos)
                            DateTime fechaB = new DateTime(2026, 8, 10, 13, 5, 0);
                            ResumenCobro resB = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaB);
                            string refRcsiB = CobroReferencia.GenerarNueva();
                            rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refRcsiB);
                            Task<bool> tareaCobroB;
                            Task<PagoRegistrado> tareaVerif;
                            using (SqlConnection holdPlanConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                holdPlanConn.Open();
                                long spidHoldPlan = EjecutarEscalarLong(holdPlanConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction txHold = holdPlanConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdHold = new SqlCommand("SELECT id FROM dbo.Membresias WITH (XLOCK, ROWLOCK) WHERE id = @P;", holdPlanConn, txHold))
                                    {
                                        cmdHold.Parameters.AddWithValue("@P", idPlanRcsi);
                                        cmdHold.ExecuteScalar();
                                    }

                                    tareaCobroB = Task.Run(() => rcsiClient.RegistrarPago(
                                        idSocioRcsi, idPlanRcsi, fechaB, resB.PrecioPlan, refRcsiB, "Tarjeta", resB.CrearInstantaneaPlan()));
                                    long spidCobroB = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldPlan, tareaCobroB, "RegistrarPago pausado en Membresias (con UPDLOCK en Miembros)");

                                    // VerificarPagoPendiente adquiere UPDLOCK en Miembros: debe esperar directamente a spidCobroB incluso antes del INSERT en Pagos
                                    tareaVerif = Task.Run(() => rcsiClient.VerificarPagoPendiente(idSocioRcsi, refRcsiB));
                                    EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidCobroB, tareaVerif, "VerificarPagoPendiente esperando UPDLOCK de RegistrarPago bajo RCSI");

                                    txHold.Commit();
                                }
                            }

                            if (!tareaCobroB.Wait(10000) || !tareaCobroB.Result)
                                throw new Exception("RegistrarPago real en Caso B RCSI no completó exitosamente.");
                            if (!tareaVerif.Wait(10000))
                                throw new Exception("VerificarPagoPendiente no completó tras COMMIT bajo RCSI.");

                            PagoRegistrado encontradoB = tareaVerif.Result;
                            if (encontradoB == null || encontradoB.ReferenciaOperacion != refRcsiB || encontradoB.MedioPago != "Tarjeta")
                                throw new Exception("VerificarPagoPendiente no devolvió el pago recién confirmado tras esperar el bloqueo del socio bajo RCSI.");
                        }
                    });

                    // SQL 15 (Menor #1 de #43): anulación concurrente con LOS TRES caminos REALES de cobro bajo RCSI (RegistrarPago, RegistrarPagoIdempotente, RegistrarPagoHistorial)
                    Ejecutar(resultados, "SQL Anulación RCSI (#43): los tres caminos reales de cobro (incluido RegistrarPagoHistorial) bloquean a AnularReferenciaPendiente por UPDLOCK en Miembros", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opRcsi, relojUtc))
                        {
                            long idPlanRcsi;
                            long idSocioRcsi;
                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                idPlanRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Membresias;");
                                idSocioRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Miembros;");
                            }

                            Miembro_Conexion rcsiClient = new Miembro_Conexion(rcsiRuntimeConnectionString);
                            string[] caminos = new[] { "RegistrarPago", "RegistrarPagoIdempotente", "RegistrarPagoHistorial" };
                            for (int i = 0; i < caminos.Length; i++)
                            {
                                string camino = caminos[i];
                                DateTime fechaCamino = new DateTime(2026, 8, 10, 13, 20 + i, 0);
                                ResumenCobro resumenCamino = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaCamino);
                                string refC = CobroReferencia.GenerarNueva();
                                rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refC);

                                Task tareaCobro;
                                Task<ResultadoAnulacionReferencia> tareaAnular;
                                using (SqlConnection holdPlanConn = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    holdPlanConn.Open();
                                    long spidHoldPlan = EjecutarEscalarLong(holdPlanConn, "SELECT CAST(@@SPID AS BIGINT);");
                                    using (SqlTransaction txHold = holdPlanConn.BeginTransaction())
                                    {
                                        // Bloquea SOLO dbo.Membresias: el cobro real toma primero UPDLOCK en dbo.Miembros y se detiene
                                        // aquí ANTES de insertar en dbo.Pagos. Si perdiera UPDLOCK en Miembros, Anular no se bloquearía.
                                        using (SqlCommand cmdHold = new SqlCommand("SELECT id FROM dbo.Membresias WITH (XLOCK, ROWLOCK) WHERE id = @P;", holdPlanConn, txHold))
                                        {
                                            cmdHold.Parameters.AddWithValue("@P", idPlanRcsi);
                                            cmdHold.ExecuteScalar();
                                        }

                                        if (camino == "RegistrarPago")
                                        {
                                            tareaCobro = Task.Run(() =>
                                            {
                                                if (!rcsiClient.RegistrarPago(idSocioRcsi, idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, refC, "Efectivo", resumenCamino.CrearInstantaneaPlan()))
                                                    throw new Exception("RegistrarPago devolvió false.");
                                            });
                                        }
                                        else if (camino == "RegistrarPagoIdempotente")
                                        {
                                            tareaCobro = Task.Run(() =>
                                            {
                                                ResultadoRegistroPago res = rcsiClient.RegistrarPagoIdempotente(
                                                    SolicitudCobro.CrearConfirmada(resumenCamino, "Tarjeta", refC));
                                                if (!res.Exitoso)
                                                    throw new Exception("RegistrarPagoIdempotente devolvió Exitoso=false.");
                                            });
                                        }
                                        else
                                        {
                                            tareaCobro = Task.Run(() =>
                                            {
                                                if (!rcsiClient.RegistrarPagoHistorial(idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, idSocioRcsi, refC, "Transferencia"))
                                                    throw new Exception("RegistrarPagoHistorial devolvió false.");
                                            });
                                        }

                                        long spidCobro = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldPlan, tareaCobro, camino + " pausado en Membresias bajo RCSI");

                                        tareaAnular = Task.Run(() => rcsiClient.AnularReferenciaPendiente(idSocioRcsi, refC, "Cambio a otro medio (" + camino + ")"));
                                        EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidCobro, tareaAnular, "AnularReferenciaPendiente esperando UPDLOCK de " + camino + " bajo RCSI");

                                        txHold.Commit();
                                    }
                                }

                                if (!tareaCobro.Wait(10000))
                                    throw new Exception(camino + " no terminó tras liberar el plan.");
                                if (!tareaAnular.Wait(10000))
                                    throw new Exception("AnularReferenciaPendiente no terminó tras COMMIT de " + camino + ".");

                                ResultadoAnulacionReferencia r = tareaAnular.Result;
                                if (r.Estado != EstadoAnulacionReferencia.YaRegistrado || r.PagoExistente == null || r.PagoExistente.ReferenciaOperacion != refC)
                                    throw new Exception("Con " + camino + " la anulación concurrente no detectó el cobro confirmado (estado " + r.Estado + ").");

                                using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    c.Open();
                                    long pagos = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refC));
                                    long anuladas = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refC));
                                    if (pagos != 1 || anuladas != 0)
                                        throw new Exception("Estado inconsistente tras " + camino + " concurrente: pagos=" + pagos + ", anulaciones=" + anuladas + ".");
                                }
                            }
                        }
                    });

                    // SQL 16 (Menor #1 de #43): los tres caminos REALES de cobro concurrentes con una AnularReferenciaPendiente REAL en curso bajo RCSI
                    Ejecutar(resultados, "SQL Anulación RCSI (#43): con AnularReferenciaPendiente real en curso, los tres caminos de cobro esperan el COMMIT y se rechazan sin insertar pago", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opRcsi, relojUtc))
                        {
                            long idPlanRcsi;
                            long idSocioRcsi;
                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                idPlanRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Membresias;");
                                idSocioRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Miembros;");
                            }

                            Miembro_Conexion rcsiClient = new Miembro_Conexion(rcsiRuntimeConnectionString);
                            string[] caminos = new[] { "RegistrarPago", "RegistrarPagoIdempotente", "RegistrarPagoHistorial" };
                            for (int i = 0; i < caminos.Length; i++)
                            {
                                string camino = caminos[i];
                                DateTime fechaCamino = new DateTime(2026, 8, 10, 13, 30 + i, 0);
                                ResumenCobro resumenCamino = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaCamino);
                                string refD = CobroReferencia.GenerarNueva();
                                rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refD);

                                Task<ResultadoAnulacionReferencia> tareaAnular;
                                Task tareaCobro;
                                using (SqlConnection holdAuditConn = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    holdAuditConn.Open();
                                    long spidHoldAudit = EjecutarEscalarLong(holdAuditConn, "SELECT CAST(@@SPID AS BIGINT);");
                                    using (SqlTransaction txHold = holdAuditConn.BeginTransaction())
                                    {
                                        // Bloquea SOLO dbo.AuditoriaOperaciones: AnularReferenciaPendiente real adquiere UPDLOCK en Miembros
                                        // e inserta en dbo.ReferenciasCobroAnuladas antes de pausarse esperando auditoría.
                                        using (SqlCommand cmdHold = new SqlCommand("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (TABLOCKX);", holdAuditConn, txHold))
                                        {
                                            cmdHold.ExecuteScalar();
                                        }

                                        tareaAnular = Task.Run(() => rcsiClient.AnularReferenciaPendiente(idSocioRcsi, refD, "Anulación real concurrente (" + camino + ")"));
                                        long spidAnular = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldAudit, tareaAnular, "AnularReferenciaPendiente pausada en AuditoriaOperaciones");

                                        if (camino == "RegistrarPago")
                                        {
                                            tareaCobro = Task.Run(() => rcsiClient.RegistrarPago(
                                                idSocioRcsi, idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, refD, "Tarjeta", resumenCamino.CrearInstantaneaPlan()));
                                        }
                                        else if (camino == "RegistrarPagoIdempotente")
                                        {
                                            tareaCobro = Task.Run(() => rcsiClient.RegistrarPagoIdempotente(
                                                SolicitudCobro.CrearConfirmada(resumenCamino, "Tarjeta", refD)));
                                        }
                                        else
                                        {
                                            tareaCobro = Task.Run(() => rcsiClient.RegistrarPagoHistorial(
                                                idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, idSocioRcsi, refD, "Tarjeta"));
                                        }

                                        EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidAnular, tareaCobro, camino + " esperando a AnularReferenciaPendiente bajo RCSI");
                                        txHold.Commit();
                                    }
                                }

                                if (!tareaAnular.Wait(10000) || tareaAnular.Result.Estado != EstadoAnulacionReferencia.Anulada)
                                    throw new Exception("AnularReferenciaPendiente real no completó con estado Anulada (" + camino + ").");

                                Exception errorCobro = null;
                                try
                                {
                                    if (!tareaCobro.Wait(10000))
                                        throw new Exception(camino + " no terminó tras COMMIT de la anulación concurrente.");
                                }
                                catch (AggregateException agg)
                                {
                                    errorCobro = agg.GetBaseException();
                                }

                                if (!(errorCobro is ReferenciaCobroAnuladaException))
                                    throw new Exception(camino + " concurrente con anulación real en curso no lanzó ReferenciaCobroAnuladaException (" +
                                        (errorCobro == null ? "completó sin excepción" : errorCobro.GetType().Name + ": " + errorCobro.Message) + ").");

                                using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    c.Open();
                                    long pagos = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refD));
                                    long anuladas = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refD));
                                    if (pagos != 0 || anuladas != 1)
                                        throw new Exception("Estado inconsistente tras " + camino + " concurrente con anulación: pagos=" + pagos + ", anulaciones=" + anuladas + ".");
                                }
                            }
                        }
                    });

                    // SQL 17 (Bloqueante #1 de #43 — secuencia REAL de PagoButWindow en WPF STA contra SQL en vivo)
                    Ejecutar(resultados, "SQL Bloqueante #1 (#43): PagoButWindow real recorre ResultadoIncierto -> clic anular -> EnCurso -> Anulada -> nuevo cobro con Tarjeta, y catch ReferenciaCobroAnuladaException desde EnCurso", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            RegistroReferenciasCobroPendientes registroUi = new RegistroReferenciasCobroPendientes();
                            ControlReintentoCobro ctrlUi = new ControlReintentoCobro(registroUi);
                            DateTime fechaWin = new DateTime(2026, 8, 10, 15, 0, 0);
                            ResumenCobro resPrevio = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fechaWin);

                            // 1) Preparar pendiente real en servidor (simula intento en efectivo revertido/incierto)
                            bool ep1;
                            string refWin1 = ctrlUi.ObtenerOReutilizarReferenciaUnicaPorSocio(
                                idSocioAnticipado, idPlanQuincenal, fechaWin, resPrevio.PrecioPlan, out ep1);
                            ctrlUi.GuardarContextoPendiente(
                                idSocioAnticipado, idPlanQuincenal, fechaWin, resPrevio.PrecioPlan, "Efectivo", resPrevio.CrearInstantaneaPlan());
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioAnticipado, refWin1);

                            List<string> mensajesMostrados = new List<string>();
                            PagoButWindow win = new PagoButWindow(
                                idSocioAnticipado,
                                ctrlUi,
                                () => new Miembro_Conexion(runtimeConnectionString),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) =>
                                {
                                    mensajesMostrados.Add(title + ": " + msg);
                                    return btn == MessageBoxButton.YesNo ? MessageBoxResult.Yes : MessageBoxResult.OK;
                                });

                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                                win.panelIncierto.Visibility != Visibility.Visible ||
                                !win.btnAnularPendiente.IsEnabled ||
                                win.cmbMedioPago.IsEnabled ||
                                win.btnRevisarResumen.IsEnabled)
                            {
                                throw new Exception("Al abrir con pendiente, PagoButWindow no quedó en ResultadoIncierto con anulación habilitada y edición bloqueada.");
                            }

                            // 2) Pulsar «Anular cobro pendiente» -> pasa síncronamente a EnCurso antes del await
                            win.btnAnularPendiente.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win.CobroEnCurso ||
                                win.Coordinador.EstadoActual != EstadoInterfazCobro.EnCurso ||
                                win.pbGuardando.Visibility != Visibility.Visible ||
                                win.btnAnularPendiente.IsEnabled ||
                                win.cmbMedioPago.IsEnabled)
                            {
                                throw new Exception("Tras pulsar «Anular cobro pendiente», PagoButWindow no entró a EnCurso con controles bloqueados.");
                            }

                            // 3) Esperar confirmación del servidor en el Dispatcher real
                            EsperarFinCobroEnDispatcher(win, 15000);

                            if (win.CobroEnCurso ||
                                win.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion ||
                                win.panelIncierto.Visibility != Visibility.Collapsed ||
                                win.panelSeleccion.Visibility != Visibility.Visible ||
                                !win.cmbMembresias.IsEnabled ||
                                !win.cmbMedioPago.IsEnabled ||
                                !win.datePickerPago.IsEnabled ||
                                !win.btnRevisarResumen.IsEnabled ||
                                win.cmbMedioPago.SelectedIndex != -1)
                            {
                                throw new Exception("Tras anulación confirmada en servidor, PagoButWindow quedó bloqueada (Estado=" +
                                    win.Coordinador.EstadoActual + ", CobroEnCurso=" + win.CobroEnCurso +
                                    ", panelIncierto=" + win.panelIncierto.Visibility + ", cmbMedioPago.IsEnabled=" + win.cmbMedioPago.IsEnabled +
                                    ", Mensaje=" + win.Coordinador.MensajeEstado + ").");
                            }

                            // 3b) La anulación de la referencia original quedó persistida en SQL (para este socio y sin pago)
                            using (SqlConnection connVerif = new SqlConnection(adminConnectionString))
                            {
                                connVerif.Open();
                                long anulacionesRef1 = EjecutarEscalarLong(connVerif,
                                    "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref AND IdMiembro = @IdMiembro;",
                                    new SqlParameter("@Ref", SqlDbType.NVarChar, 64) { Value = refWin1 },
                                    new SqlParameter("@IdMiembro", SqlDbType.BigInt) { Value = idSocioAnticipado });
                                long anulacionesRef1Total = EjecutarEscalarLong(connVerif,
                                    "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;",
                                    new SqlParameter("@Ref", SqlDbType.NVarChar, 64) { Value = refWin1 });
                                long pagosRef1 = EjecutarEscalarLong(connVerif,
                                    "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;",
                                    new SqlParameter("@Ref", SqlDbType.NVarChar, 64) { Value = refWin1 });
                                if (anulacionesRef1 != 1 || anulacionesRef1Total != 1 || pagosRef1 != 0)
                                {
                                    throw new Exception("La ventana pasó a Selección pero SQL no refleja la anulación de la referencia original " + refWin1 +
                                        " (anulacionesSocio=" + anulacionesRef1 + ", anulacionesTotal=" + anulacionesRef1Total + ", pagos=" + pagosRef1 + ").");
                                }
                            }

                            // 4) Cobro nuevo con Tarjeta desde la misma ventana ya desbloqueada
                            List<Membresias_agregar> planesCombo = win.cmbMembresias.ItemsSource as List<Membresias_agregar>;
                            if (planesCombo == null || planesCombo.Count == 0)
                                throw new Exception("cmbMembresias quedó vacío tras anular.");
                            win.cmbMembresias.SelectedItem = planesCombo.Find(p => p.id == idPlanQuincenal);
                            win.cmbMedioPago.SelectedItem = "Tarjeta";
                            win.datePickerPago.SelectedDate = fechaWin;

                            win.btnRevisarResumen.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.Resumen || !win.btnConfirmarCobro.IsEnabled)
                                throw new Exception("Tras anular no permitió preparar resumen para nuevo cobro con Tarjeta (Estado=" + win.Coordinador.EstadoActual + ").");

                            win.btnConfirmarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win.CobroEnCurso || win.Coordinador.EstadoActual != EstadoInterfazCobro.EnCurso)
                                throw new Exception("El nuevo cobro con Tarjeta no pasó a EnCurso.");

                            EsperarFinCobroEnDispatcher(win, 15000);
                            if (win.CobroEnCurso ||
                                win.Coordinador.EstadoActual != EstadoInterfazCobro.Confirmado ||
                                win.Coordinador.ComprobanteConfirmado == null ||
                                win.Coordinador.ComprobanteConfirmado.MedioPago != "Tarjeta" ||
                                win.Coordinador.ComprobanteConfirmado.ReferenciaOperacion == refWin1)
                            {
                                throw new Exception("El nuevo cobro con Tarjeta tras anular no se confirmó correctamente (Estado=" +
                                    win.Coordinador.EstadoActual + ", Mensaje=" + win.Coordinador.MensajeEstado + ").");
                            }

                            // 5) Secuencia real del catch (ReferenciaCobroAnuladaException) desde EnCurso en PagoButWindow
                            RegistroReferenciasCobroPendientes reg2 = new RegistroReferenciasCobroPendientes();
                            ControlReintentoCobro ctrl2 = new ControlReintentoCobro(reg2);
                            DateTime fechaWin2 = new DateTime(2026, 8, 10, 15, 10, 0);
                            ResumenCobro res2 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fechaWin2);
                            bool ep2;
                            string refAnuladaExterna = ctrl2.ObtenerOReutilizarReferenciaUnicaPorSocio(
                                idSocioNuevo, idPlanMensual, fechaWin2, res2.PrecioPlan, out ep2);
                            ctrl2.GuardarContextoPendiente(
                                idSocioNuevo, idPlanMensual, fechaWin2, res2.PrecioPlan, "Efectivo", res2.CrearInstantaneaPlan());
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioNuevo, refAnuladaExterna);
                            // Otro puesto o sesión anula esa referencia en el servidor antes de que esta ventana reintente
                            miembrosRuntime.AnularReferenciaPendiente(idSocioNuevo, refAnuladaExterna, "Anulada desde otro puesto");

                            PagoButWindow win2 = new PagoButWindow(
                                idSocioNuevo,
                                ctrl2,
                                () => new Miembro_Conexion(runtimeConnectionString),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) => MessageBoxResult.OK);

                            // Verificar primero (no existe en Pagos -> habilita Reintentar con misma referencia)
                            win2.btnVerificarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win2, 15000);
                            if (!win2.Coordinador.PuedeReintentarMismaReferencia || !win2.btnReintentarMismaRef.IsEnabled)
                                throw new Exception("Tras verificar no encontrado debía habilitar btnReintentarMismaRef.");

                            // Reintentar -> EnCurso -> SQL lanza ReferenciaCobroAnuladaException -> catch llama RegistrarAnulacion desde EnCurso
                            win2.btnReintentarMismaRef.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win2.CobroEnCurso || win2.Coordinador.EstadoActual != EstadoInterfazCobro.EnCurso)
                                throw new Exception("El reintento con referencia anulada debía pasar primero a EnCurso.");

                            EsperarFinCobroEnDispatcher(win2, 15000);
                            ClaveOperacionCobro cTmp;
                            string rTmp;
                            if (win2.CobroEnCurso ||
                                win2.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion ||
                                !win2.cmbMedioPago.IsEnabled ||
                                !win2.btnRevisarResumen.IsEnabled ||
                                ctrl2.TryObtenerPendientePorSocio(idSocioNuevo, out cTmp, out rTmp))
                            {
                                throw new Exception("Tras catch ReferenciaCobroAnuladaException desde EnCurso la ventana no volvió a Selección limpia (Estado=" +
                                    win2.Coordinador.EstadoActual + ", CobroEnCurso=" + win2.CobroEnCurso + ").");
                            }
                        });
                    });

                    // SQL 18 (Bloqueante #2 de #43): anulación con Pagos.IdMiembro NULL (dos socios dados de baja)
                    Ejecutar(resultados, "SQL Bloqueante #2 (#43): anulación con Pagos.IdMiembro NULL valida auditoría COBRO_PLAN y rechaza conflicto entre dos socios dados de baja", () =>
                    {
                        long idSocioBajaA;
                        long idSocioBajaB;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            idSocioBajaA = EjecutarEscalarLong(conn,
                                "INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio Baja A #43', N'5559001', N'Dir A', 30, N'Sin Membresía', '2026-01-10');");
                            idSocioBajaB = EjecutarEscalarLong(conn,
                                "INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio Baja B #43', N'5559002', N'Dir B', 32, N'Sin Membresía', '2026-01-11');");
                        }

                        DateTime fechaBaja = new DateTime(2026, 8, 10, 16, 0, 0);
                        ResumenCobro resA = miembrosRuntime.PrepararResumenCobro(idSocioBajaA, idPlanQuincenal, fechaBaja);
                        string refBajaA = CobroReferencia.GenerarNueva();
                        ResultadoRegistroPago pagoA = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resA, "Efectivo", refBajaA));
                        if (!pagoA.Exitoso)
                            throw new Exception("No se pudo registrar pago para Socio Baja A.");

                        // También registrar un segundo pago para probar auditoría contradictoria al final
                        ResumenCobro resA2 = miembrosRuntime.PrepararResumenCobro(idSocioBajaA, idPlanQuincenal, fechaBaja.AddMinutes(1));
                        string refBajaA2 = CobroReferencia.GenerarNueva();
                        ResultadoRegistroPago pagoA2 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resA2, "Tarjeta", refBajaA2));
                        if (!pagoA2.Exitoso)
                            throw new Exception("No se pudo registrar segundo pago para Socio Baja A.");

                        // Dar de baja a AMBOS socios (Pagos.IdMiembro queda NULL y ninguno existe en dbo.Miembros)
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!miembrosRuntime.EliminarUsuario(idSocioBajaA) || !miembrosRuntime.EliminarUsuario(idSocioBajaB))
                                throw new Exception("No se pudo dar de baja a ambos socios de prueba.");
                        }

                        // 1) Socio B (también dado de baja) pide anular refBajaA -> DEBE ser Conflicto (NO devolver comprobante de A)
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaB, refBajaA, "Intento desde socio B dado de baja"));

                        // 2) Socio activo tampoco puede recibir el comprobante huérfano de A
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioNuevo, refBajaA, "Intento desde socio activo"));

                        // 3) Socio A (titular original demostrado por auditoría COBRO_PLAN EXITOSO) sí recibe YaRegistrado con su comprobante
                        ResultadoAnulacionReferencia propioA = miembrosRuntime.AnularReferenciaPendiente(idSocioBajaA, refBajaA, "Consulta desde socio A dado de baja");
                        if (propioA.Estado != EstadoAnulacionReferencia.YaRegistrado ||
                            propioA.PagoExistente == null ||
                            propioA.PagoExistente.Id != pagoA.IdPago ||
                            propioA.Comprobante == null ||
                            propioA.Comprobante.Folio != pagoA.FolioComprobante)
                        {
                            throw new Exception("Socio A dado de baja no recuperó su propio comprobante verificado por auditoría.");
                        }

                        // 4) Un evento COBRO_PLAN con resultado ERROR atribuido a B no engaña la verificación
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmdErr = new SqlCommand(@"
                                INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
                                VALUES (@Op, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @PagoId, @Det, N'ERROR', N'2026-Q3');", conn))
                            {
                                cmdErr.Parameters.AddWithValue("@Op", recepcionOperadorId);
                                cmdErr.Parameters.AddWithValue("@PagoId", pagoA.IdPago);
                                cmdErr.Parameters.AddWithValue("@Det", "SocioId=" + idSocioBajaB + "; falso error");
                                cmdErr.ExecuteNonQuery();
                            }
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaB, refBajaA, "Auditoría ERROR no otorga titularidad"));

                        // #35: ese evento ERROR contradice la auditoría del pago de A, así que tampoco A puede probar ya
                        // la titularidad por auditoría: falla cerrado sin anular ni mostrar el comprobante.
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaA, refBajaA, "Auditoría contradictoria (ERROR) sobre el pago de A"));

                        // 5) Auditoría EXITOSO contradictoria sobre pagoA2 -> fail-closed para ambos
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmdDup = new SqlCommand(@"
                                INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
                                VALUES (@Op, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @PagoId, @Det, N'EXITOSO', N'2026-Q3');", conn))
                            {
                                cmdDup.Parameters.AddWithValue("@Op", recepcionOperadorId);
                                cmdDup.Parameters.AddWithValue("@PagoId", pagoA2.IdPago);
                                cmdDup.Parameters.AddWithValue("@Det", "SocioId=" + idSocioBajaB + "; contradictorio");
                                cmdDup.ExecuteNonQuery();
                            }
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaB, refBajaA2, "Auditoría contradictoria B"));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaA, refBajaA2, "Auditoría contradictoria A"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long anuladas = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (@R1, @R2);",
                                new SqlParameter("@R1", refBajaA), new SqlParameter("@R2", refBajaA2));
                            if (anuladas != 0)
                                throw new Exception("No debía registrarse ninguna anulación para pagos ya confirmados.");
                        }
                    });

                    // SQL 19 (Bloqueante #3 de #43): anular referencia pendiente con id de otro socio se rechaza sin afectar reintento legítimo de A
                    Ejecutar(resultados, "SQL Bloqueante #3 (#43): anulación cruzada de referencia pendiente de A con id de B se rechaza sin afectar el reintento legítimo de A", () =>
                    {
                        DateTime fechaCross = new DateTime(2026, 8, 10, 16, 30, 0);
                        ResumenCobro resumenA = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanQuincenal, fechaCross);

                        // Caso 1: Referencia emitida en servidor para socio A (idSocioNuevo)
                        string refPendA = CobroReferencia.GenerarNueva();
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocioNuevo, refPendA);

                        // Socio B (idSocioAnticipado) intenta anular refPendA -> DEBE rechazarse con ConflictoReferenciaOperacionException
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refPendA, "Anulación cruzada con id de socio B"));

                        // Referencia nunca emitida en servidor tampoco puede ser anulada por B
                        string refSinEmitir = CobroReferencia.GenerarNueva();
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refSinEmitir, "Anulación de referencia no emitida"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long anulCruzada = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (@R1, @R2);",
                                new SqlParameter("@R1", refPendA), new SqlParameter("@R2", refSinEmitir));
                            long auditCruzada = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND (detalle LIKE N'%' + @R1 + N'%' OR detalle LIKE N'%' + @R2 + N'%');",
                                new SqlParameter("@R1", refPendA), new SqlParameter("@R2", refSinEmitir));
                            if (anulCruzada != 0 || auditCruzada != 0)
                                throw new Exception("La anulación cruzada dejó fila en ReferenciasCobroAnuladas (" + anulCruzada + ") o auditoría (" + auditCruzada + ").");
                        }

                        // El reintento legítimo de socio A con refPendA sigue funcionando sin quedar bloqueado
                        ResultadoRegistroPago cobroLegitimoA = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumenA, "Efectivo", refPendA));
                        if (!cobroLegitimoA.Exitoso || cobroLegitimoA.Pago.IdMiembro != idSocioNuevo || cobroLegitimoA.ReferenciaOperacion != refPendA)
                            throw new Exception("El reintento legítimo de socio A tras el rechazo de anulación cruzada falló.");

                        // Caso 2: Intento de cobro de A que se revierte (p. ej. instantánea desactualizada -> PlanModificadoDuranteCobroException):
                        // la titularidad ya quedó registrada fuera de la transacción revertida
                        string refRevertidaA = CobroReferencia.GenerarNueva();
                        InstantaneaPlanMostrado snapDesactualizado = new InstantaneaPlanMostrado("Plan Quincenal Comp", 999.00m, 20, "Días");
                        AssertLanza<PlanModificadoDuranteCobroException>(() =>
                            miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanQuincenal, fechaCross.AddMinutes(5), 999.00m, refRevertidaA, "Tarjeta", snapDesactualizado));

                        // B intenta anular o cobrar usando refRevertidaA -> ambos rechazados por titularidad
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refRevertidaA, "Anulación cruzada tras intento revertido"));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPago(idSocioAnticipado, idPlanQuincenal, fechaCross.AddMinutes(5), 250.00m, refRevertidaA, "Tarjeta", resumenA.CrearInstantaneaPlan()));

                        // Socio A (titular) SÍ puede anular su propia referencia revertida y la auditoría se atribuye a A
                        ResultadoAnulacionReferencia anulA = miembrosRuntime.AnularReferenciaPendiente(idSocioNuevo, refRevertidaA, "Anulación legítima del socio titular A");
                        if (anulA.Estado != EstadoAnulacionReferencia.Anulada || !anulA.IdAnulacion.HasValue)
                            throw new Exception("El socio titular A no pudo anular su propia referencia revertida.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long auditA = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND entidadId = @Id AND detalle LIKE @Patron;",
                                new SqlParameter("@Id", anulA.IdAnulacion.Value),
                                new SqlParameter("@Patron", "SocioId=" + idSocioNuevo + "; Ref=" + refRevertidaA));
                            if (auditA != 1)
                                throw new Exception("La auditoría de anulación legítima de A no se atribuyó a SocioId=" + idSocioNuevo + ".");
                        }
                    });
                }
                finally
                {
                    MedioPagoCatalogo.RestablecerPorDefecto();
                    RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                    SesionOperador.Cerrar();
                    SesionOperador.RestablecerRelojPorDefecto();
                    Autorizacion.RestablecerValidadorPorDefecto();
                }
            }

            return resultados;
        }

        private static void Ejecutar(List<ComprobanteTestResultado> resultados, string nombre, Action accion)
        {
            try
            {
                accion();
                resultados.Add(new ComprobanteTestResultado { Nombre = nombre, Exito = true, Detalle = "OK" });
            }
            catch (Exception ex)
            {
                resultados.Add(new ComprobanteTestResultado { Nombre = nombre, Exito = false, Detalle = ex.GetType().Name + ": " + ex.Message });
            }
        }

        private static void EjecutarEnStaConDispatcher(Action<Action<Exception>> accion)
        {
            Exception errorPrincipal = null;
            Exception errorNoControlado = null;
            Thread sta = new Thread(() =>
            {
                Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
                SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(dispatcher));
                DispatcherUnhandledExceptionEventHandler handler = (s, e) =>
                {
                    if (errorNoControlado == null)
                        errorNoControlado = e.Exception;
                    e.Handled = true;
                };
                dispatcher.UnhandledException += handler;
                try
                {
                    accion(ex => { if (errorNoControlado == null) errorNoControlado = ex; });
                    DrenarDispatcher(dispatcher, 150);
                }
                catch (Exception ex)
                {
                    errorPrincipal = ex;
                }
                finally
                {
                    dispatcher.UnhandledException -= handler;
                    dispatcher.InvokeShutdown();
                }
            });
            sta.SetApartmentState(ApartmentState.STA);
            sta.Start();
            if (!sta.Join(45000))
                throw new Exception("Tiempo de espera agotado en el hilo STA de PagoButWindow.");
            if (errorNoControlado != null)
                throw new Exception("Excepción no controlada escapada de manejador async void en PagoButWindow: " + errorNoControlado.GetType().Name + ": " + errorNoControlado.Message);
            if (errorPrincipal != null)
                throw errorPrincipal;
        }

        private static void DrenarDispatcher(Dispatcher dispatcher, int maxMs)
        {
            DateTime fin = DateTime.UtcNow.AddMilliseconds(maxMs);
            while (DateTime.UtcNow < fin)
            {
                DispatcherFrame frame = new DispatcherFrame();
                dispatcher.BeginInvoke(DispatcherPriority.Background, new DispatcherOperationCallback(f =>
                {
                    ((DispatcherFrame)f).Continue = false;
                    return null;
                }), frame);
                Dispatcher.PushFrame(frame);
                Thread.Sleep(15);
            }
        }

        private static void EsperarFinCobroEnDispatcher(PagoButWindow win, int timeoutMs)
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            DateTime limite = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (win.CobroEnCurso && DateTime.UtcNow < limite)
            {
                DispatcherFrame frame = new DispatcherFrame();
                dispatcher.BeginInvoke(DispatcherPriority.Background, new DispatcherOperationCallback(f =>
                {
                    ((DispatcherFrame)f).Continue = false;
                    return null;
                }), frame);
                Dispatcher.PushFrame(frame);
                Thread.Sleep(15);
            }
            DrenarDispatcher(dispatcher, 100);
        }

        /// <summary>
        /// Constata en sys.dm_exec_requests que la consulta de la tarea llegó a SQL Server y está esperando un
        /// bloqueo (wait_type LCK_*) retenido por spidBloqueador, devolviendo el session_id de la sesión bloqueada.
        /// Falla si la tarea termina antes o si no se observa la espera.
        /// </summary>
        private static long EsperarSpidBloqueadoPor(string monitorConnectionString, long spidBloqueador, Task tarea, string descripcion)
        {
            DateTime limite = DateTime.UtcNow.AddSeconds(20);
            using (SqlConnection mon = new SqlConnection(monitorConnectionString))
            {
                mon.Open();
                while (DateTime.UtcNow < limite)
                {
                    if (tarea.IsCompleted)
                    {
                        string detalleTarea = tarea.IsFaulted && tarea.Exception != null
                            ? " (" + tarea.Exception.GetBaseException().GetType().Name + ": " + tarea.Exception.GetBaseException().Message + ")"
                            : " (estado " + tarea.Status + ")";
                        throw new Exception(descripcion + " terminó sin esperar el bloqueo de la sesión " + spidBloqueador + detalleTarea + ".");
                    }

                    object val = EjecutarEscalarObj(mon,
                        "SELECT TOP 1 CAST(session_id AS BIGINT) FROM sys.dm_exec_requests WHERE blocking_session_id = @Spid AND database_id = DB_ID() AND wait_type LIKE N'LCK[_]%';",
                        new SqlParameter("@Spid", (int)spidBloqueador));
                    if (val != null && val != DBNull.Value)
                        return Convert.ToInt64(val, CultureInfo.InvariantCulture);

                    Thread.Sleep(20);
                }
            }

            throw new Exception(descripcion + ": no se observó en sys.dm_exec_requests una espera LCK_* bloqueada por la sesión " + spidBloqueador + ".");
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
            (Join-Path $coreDir "NotificadorCambioMiembro.cs"),
            $pagoButCsPath
        ) + $segFiles + @($harnessPath)

        try {
            Add-Type -AssemblyName WindowsBase
            Add-Type -AssemblyName PresentationCore
            Add-Type -AssemblyName PresentationFramework
            Add-Type -AssemblyName System.Xaml
            $windowsBasePath = [System.Windows.Threading.Dispatcher].Assembly.Location
            $presentationCorePath = [System.Windows.UIElement].Assembly.Location
            $presentationFrameworkPath = [System.Windows.Window].Assembly.Location
            $systemXamlPath = [System.Windows.Markup.XamlReader].Assembly.Location

            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $cscArgs = @(
                "/nologo", "/target:library", "/out:$tempDll",
                "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll",
                "/r:$windowsBasePath", "/r:$presentationCorePath", "/r:$presentationFrameworkPath", "/r:$systemXamlPath"
            ) + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            if (Test-Path -LiteralPath $tempDll) {
                $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
                $compiledAssembly = [System.Reflection.Assembly]::Load($asmBytes)
                Assert-Check "Compilación en fresco de Gym_System.Core + PagoButWindow + ComprobantesHarness" $true "Compilado con $cscExe"
            } else {
                Assert-Check "Compilación en fresco de Gym_System.Core + PagoButWindow + ComprobantesHarness" $false "Error compilando: $($compileOut -join '; ')"
            }
        } finally {
            if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $minMemCases = 10
    if ($null -ne $compiledAssembly) {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
        $memResults = @($runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null))
        foreach ($r in $memResults) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
        Assert-Check "Suite en memoria ejecutó mínimo de $minMemCases casos" ($memResults.Count -ge $minMemCases) `
            "Casos en memoria ejecutados: $($memResults.Count) (mínimo esperado: $minMemCases)"
    } else {
        Assert-Check "Suite en memoria ejecutó mínimo de $minMemCases casos" $false "No se compiló el ensamblado de pruebas en memoria"
    }

    # ---------------------------------------------------------
    # Sección 3: Pruebas SQL Server en vivo (aisladas; sin SKIP con -RequireSql)
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: Pruebas SQL Server en Vivo (Migraciones 005/007, Actualización, Permisos, RCSI y Flujo Completo) ---" -ForegroundColor Yellow

    if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
        if ($RequireSql) {
            Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se indicó -RequireSql sin -SqlServerInstance."
        } else {
            Write-Host "[SKIP] Pruebas SQL en vivo omitidas (no se indicó -SqlServerInstance)." -ForegroundColor DarkYellow
            Write-Host "       Ejecuta: powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-comprobantes.ps1 -SqlServerInstance '(localdb)\MSSQLLocalDB' -RequireSql" -ForegroundColor DarkYellow
        }
    } else {
        $suffix = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) { "SistemaGimnasio_TestComp_$suffix" } else { $DatabaseName.Trim() }
        $cleanDbName = "SistemaGimnasio_TestCompClean_$suffix"
        $rollbackDbName = "SistemaGimnasio_TestCompRb_$suffix"
        $upgrade005DbName = "SistemaGimnasio_TestCompUpg005_$suffix"
        $rcsiDbName = "SistemaGimnasio_TestCompRcsi_$suffix"

        if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]") {
            Assert-Check "Guardrail de base aislada" $false "Prohibido ejecutar pruebas sobre la base de producción 'SistemaGimnasio'."
        } else {
            $runtimeLogin = "GymAppCompRt_$suffix"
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

            $upgrade005DbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $upgrade005DbBuilder["Initial Catalog"] = $upgrade005DbName

            $rcsiDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $rcsiDbBuilder["Initial Catalog"] = $rcsiDbName

            $runtimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $runtimeDbBuilder["Data Source"] = $SqlServerInstance
            $runtimeDbBuilder["Initial Catalog"] = $testDbName
            $runtimeDbBuilder["Integrated Security"] = $false
            $runtimeDbBuilder["User ID"] = $runtimeLogin
            $runtimeDbBuilder[$pwdKey] = $claveRuntime
            $runtimeDbBuilder["Connect Timeout"] = 15
            $runtimeDbBuilder["TrustServerCertificate"] = $true

            $upgrade005RuntimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($runtimeDbBuilder.ConnectionString)
            $upgrade005RuntimeDbBuilder["Initial Catalog"] = $upgrade005DbName

            $rcsiRuntimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($runtimeDbBuilder.ConnectionString)
            $rcsiRuntimeDbBuilder["Initial Catalog"] = $rcsiDbName

            $createdDbs = New-Object System.Collections.Generic.List[string]
            $loginCreated = $false
            $isIntegratedOnly = $false

            try {
                $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                $masterConn.Open()
                try {
                    $isIntegratedOnly = ([int](Invoke-SqlScalar -Connection $masterConn -Sql "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS INT);") -eq 1)

                    foreach ($db in @($testDbName, $cleanDbName, $rollbackDbName, $upgrade005DbName, $rcsiDbName)) {
                        [void](Invoke-SqlScalar -Connection $masterConn -Sql "CREATE DATABASE [$db];")
                        $createdDbs.Add($db)
                    }

                    # Activar READ_COMMITTED_SNAPSHOT en la base dedicada de prueba RCSI (#35)
                    [void](Invoke-SqlScalar -Connection $masterConn -Sql "ALTER DATABASE [$rcsiDbName] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;")

                    [void](Invoke-SqlScalar -Connection $masterConn -Sql ("CREATE LOGIN [$runtimeLogin] WITH PASS" + "WORD = N'$claveRuntime', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;"))
                    $loginCreated = $true
                } finally {
                    $masterConn.Close()
                    $masterConn.Dispose()
                }

                # 3a. Instalación limpia de database/SistemaGimnasio.sql
                $cleanConn = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $cleanConn.Open()
                try {
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$cleanDbName];")
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $schemaIsolated

                    $cleanOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL
    AND COL_LENGTH(N'dbo.Pagos', N'OperadorId') IS NOT NULL
    AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.computed_columns WHERE object_id = OBJECT_ID(N'dbo.Pagos') AND name = N'FolioComprobante' AND is_persisted = 1)
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1 AND has_filter = 1)
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Operador' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_MedioPago_NoVacio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroAnuladas_Referencia' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas') AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Operador' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas'))
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroEmitidas_Referencia' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas') AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroEmitidas_IdMiembro' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas'))
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaEmitida_Operador' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas'))
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ReferenciasCobroEmitidas_IdMiembro' AND object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas'))
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Instalación limpia de database/SistemaGimnasio.sql incluye esquemas 005 y 007" $cleanOk `
                        "dbo.Pagos, dbo.ReferenciasCobroAnuladas y dbo.ReferenciasCobroEmitidas creadas con restricciones e índices únicos"
                } finally {
                    $cleanConn.Close()
                    $cleanConn.Dispose()
                }

                # 3b. Rollback atómico de migración 005 ante falla intermedia (verifica error 547 en FK_Pago_Operador y reversión de columnas creadas en paso 1)
                #     y fallo cerrado de migración 007 sin dbo.ReferenciasCobroAnuladas
                $rbConn = New-Object System.Data.SqlClient.SqlConnection($rollbackDbBuilder.ConnectionString)
                $rbConn.Open()
                try {
                    [void](Invoke-SqlScalar -Connection $rbConn -Sql @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL, activa BIT NOT NULL DEFAULT(1), fechaRetiro DATETIME NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fechaRegistro DATETIME NOT NULL);
CREATE TABLE dbo.Operadores (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, usuario NVARCHAR(50) NOT NULL);
CREATE TABLE dbo.Pagos (
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    IdMembresia BIGINT NOT NULL,
    IdMiembro BIGINT NULL,
    Fecha DATETIME NOT NULL,
    Monto DECIMAL(10,2) NOT NULL,
    ReferenciaOperacion NVARCHAR(64) NULL,
    NombreSocioHistorico NVARCHAR(100) NULL,
    OperadorId BIGINT NULL
);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Rb', 1, 100.00, N'Meses');
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, OperadorId) VALUES (1, '2026-01-01', 100.00, 999999);
"@)

                    $rbAntesSinCols = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'OperadorUsuario') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NULL THEN 1 ELSE 0 END;") -eq 1)

                    # Testigo de cambios: un trigger DDL (creado fuera de la transacción de 005) emite un PRINT por
                    # cada ALTER TABLE completado. Los mensajes viajan al cliente aunque la transacción se revierta,
                    # así que prueban que el paso 1 sí modificó dbo.Pagos antes de la falla y del rollback.
                    [void](Invoke-SqlScalar -Connection $rbConn -Sql "CREATE TRIGGER trg_rb005_testigo_ddl ON DATABASE FOR ALTER_TABLE AS BEGIN SET NOCOUNT ON; PRINT N'RB005_ALTER_TABLE_OK'; END;")
                    $rbMensajes = New-Object 'System.Collections.Generic.List[string]'
                    $rbHandler = [System.Data.SqlClient.SqlInfoMessageEventHandler]{
                        param($src, $evt)
                        foreach ($m in $evt.Errors) { [void]$rbMensajes.Add([string]$m.Message) }
                    }.GetNewClosure()
                    $rbConn.add_InfoMessage($rbHandler)

                    $rbSqlError = $null
                    try {
                        Invoke-SqlBatches -Connection $rbConn -SqlScript $mig005Text
                    } catch {
                        $e = $_.Exception
                        while ($null -ne $e -and -not ($e -is [System.Data.SqlClient.SqlException])) { $e = $e.InnerException }
                        $rbSqlError = $e
                    } finally {
                        $rbConn.remove_InfoMessage($rbHandler)
                    }

                    $rbFkFailure = ($null -ne $rbSqlError) -and
                        (@($rbSqlError.Errors | Where-Object { $_.Number -eq 547 -and $_.Message -match 'FK_Pago_Operador' }).Count -ge 1)

                    # SqlClient entrega los PRINT previos al error dentro de SqlException.Errors (clase <= 10) en lugar de InfoMessage
                    if ($null -ne $rbSqlError) {
                        foreach ($m in $rbSqlError.Errors) { if ($m.Class -le 10) { [void]$rbMensajes.Add([string]$m.Message) } }
                    }
                    # Paso 1 sobre esta fixture (OperadorId ya existe): MedioPago, OperadorUsuario, OperadorNombreHistorico,
                    # VigenciaInicioHistorico, VigenciaFinHistorico y FolioComprobante => 6 ALTER TABLE completados.
                    $rbAlteraciones = @($rbMensajes | Where-Object { $_ -eq 'RB005_ALTER_TABLE_OK' }).Count
                    $rbHuboCambios = ($rbAlteraciones -ge 6)
                    [void](Invoke-SqlScalar -Connection $rbConn -Sql "IF EXISTS (SELECT 1 FROM sys.triggers WHERE name = N'trg_rb005_testigo_ddl' AND parent_class = 0) DROP TRIGGER trg_rb005_testigo_ddl ON DATABASE;")

                    $rbClean = ([int](Invoke-SqlScalar -Connection $rbConn -Sql @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'OperadorUsuario') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'OperadorNombreHistorico') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'VigenciaInicioHistorico') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'VigenciaFinHistorico') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NULL
    AND NOT EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Operador' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos'))
    AND NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
    AND @@TRANCOUNT = 0
THEN 1 ELSE 0 END;
"@) -eq 1)
                    $rbDetalle = if ($null -eq $rbSqlError) { "sin SqlException" } else { "SqlException $($rbSqlError.Number): $($rbSqlError.Message)" }
                    Assert-Check "SQL: Rollback atómico de migración 005 falla en FK_Pago_Operador (547) tras paso 1 y revierte todas las columnas" ($rbAntesSinCols -and $rbFkFailure -and $rbHuboCambios -and $rbClean) `
                        "Fallo verificado: $rbDetalle; ALTER TABLE completados antes de la falla: $rbAlteraciones (mínimo 6); revertidas: $rbClean"

                    # Migración 007 falla cerrado si falta dbo.ReferenciasCobroAnuladas (de 005)
                    $mig007FalloPrereq = $false
                    try {
                        Invoke-SqlBatches -Connection $rbConn -SqlScript $mig007Text
                    } catch {
                        $mig007FalloPrereq = $_.Exception.Message -match 'ReferenciasCobroAnuladas'
                    }
                    $mig007SinTabla = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL AND @@TRANCOUNT = 0 THEN 1 ELSE 0 END;") -eq 1)
                    Assert-Check "SQL: Migración 007 falla cerrado si falta dbo.ReferenciasCobroAnuladas (migración 005 previa)" ($mig007FalloPrereq -and $mig007SinTabla) `
                        "Prerrequisito verificado sin crear dbo.ReferenciasCobroEmitidas ni dejar transacciones abiertas"
                } finally {
                    $rbConn.Close()
                    $rbConn.Dispose()
                }

                # 3b2 (Menor #2 de #43): Actualización desde la versión anterior de la 005 (sin ReferenciasCobroAnuladas)
                #     con comprobantes ya emitidos y rl_GymAppRuntime ya configurado
                $upgConn = New-Object System.Data.SqlClient.SqlConnection($upgrade005DbBuilder.ConnectionString)
                $upgConn.Open()
                try {
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, telefono NVARCHAR(20) NULL, direccion NVARCHAR(200) NULL, edad INT NULL, estado NVARCHAR(20) NULL DEFAULT ('Activo'), fechaRegistro DATETIME NOT NULL, fechaInicio DATETIME NULL, fechaFin DATETIME NULL, idMembresia BIGINT NULL, huella NVARCHAR(MAX) NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL);
CREATE TABLE dbo.Visitas (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fecha DATETIME NOT NULL, precio DECIMAL(10,2) NOT NULL);
ALTER TABLE dbo.Miembros ADD CONSTRAINT FK_Miembro_Membresia FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);
ALTER TABLE dbo.Pagos ADD CONSTRAINT FK_Pago_Membresia FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id) ON DELETE CASCADE;

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Upgrade 005', 1, 500.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Upgrade 005', N'Sin Membresía', '2026-01-01');
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (1, '2026-04-01T09:00:00', 480.00);
"@)

                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig001Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig002Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig003Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig004Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig005Text

                    # Simular exactamente la versión anterior de 005 (antes de añadir ReferenciasCobroAnuladas):
                    # retirar ReferenciasCobroAnuladas, emitir comprobantes reales y configurar rl_GymAppRuntime antes del upgrade.
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql "DROP TABLE dbo.ReferenciasCobroAnuladas;")

                    $upgOpId = [long](Invoke-SqlScalar -Connection $upgConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.upg005', N'Recepcion Upgrade 005', N'recepcion', N'HASH_UPG', N'SAL_UPG');")
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, VigenciaInicioHistorico, VigenciaFinHistorico)
VALUES
    (1, 1, '2026-07-01T10:00:00', 500.00, N'ref-upg005-comp-1', N'Socio Upgrade 005', N'Plan Upgrade 005', 500.00, 1, N'Meses', N'Efectivo', $upgOpId, N'recep.upg005', N'Recepcion Upgrade 005', '2026-07-01', '2026-08-01'),
    (1, 1, '2026-08-01T10:00:00', 500.00, N'ref-upg005-comp-2', N'Socio Upgrade 005', N'Plan Upgrade 005', 500.00, 1, N'Meses', N'Tarjeta',  $upgOpId, N'recep.upg005', N'Recepcion Upgrade 005', '2026-08-01', '2026-09-01');
"@)

                    # Configurar rl_GymAppRuntime ANTES del upgrade (cuando ni ReferenciasCobroAnuladas ni ReferenciasCobroEmitidas existen)
                    $lpUpg = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $lpUpg

                    $preUpgOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
    AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
    AND (SELECT COUNT(*) FROM dbo.Pagos) = 3
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE FolioComprobante IN (N'COMP-000002', N'COMP-000003')) = 2
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 1
    AND EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
THEN 1 ELSE 0 END;
"@) -eq 1)

                    # Ejecutar actualización con 005 actual SIN re-ejecutar Configure-SqlLeastPrivilege.sql
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig005Text

                    # Bloqueante #1 (#43 r1): actualización parcial (005 sin 007). La anulación debe fallar con
                    # EsquemaIncompletoException, tanto la cruzada (B sobre referencia de A) como la del titular.
                    $upgSocioB = [long](Invoke-SqlScalar -Connection $upgConn -Sql "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio B Upgrade 005', N'Sin Membresía', '2026-01-02');")
                    $sin007Results = @()
                    if ($null -ne $compiledAssembly) {
                        $upgEffectiveRuntimeCs = if ($isIntegratedOnly) { $upgrade005DbBuilder.ConnectionString } else { $upgrade005RuntimeDbBuilder.ConnectionString }
                        $runnerSin007 = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
                        $sin007Results = @($runnerSin007.GetMethod("EjecutarPruebasEsquemaSin007").Invoke($null, @(
                            $upgrade005DbBuilder.ConnectionString,
                            $upgEffectiveRuntimeCs,
                            [long]$upgOpId,
                            [long]1,
                            [long]$upgSocioB
                        )))
                        foreach ($r in $sin007Results) {
                            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                        }
                    }
                    Assert-Check "SQL Bloqueante #1 (#43 r1): la prueba C# sobre base 005 sin 007 se ejecutó" ($sin007Results.Count -ge 1) `
                        "Casos ejecutados sobre 005 sin 007: $($sin007Results.Count)"

                    # Anulaciones creadas por la 005 antes de la 007 (como las insertaba la aplicación anterior),
                    # incluida una histórica sin socio (IdMiembro NULL)
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
VALUES (N'ref-upg005-anul-pre', 1, N'Anulada antes de 007', $upgOpId, N'recep.upg005'),
       (N'ref-upg005-anul-null', NULL, N'Anulada sin socio antes de 007', $upgOpId, N'recep.upg005');
"@)

                    # Aplicar 007 (dos veces)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text

                    $backfillOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg005-anul-pre' AND IdMiembro = 1 AND OperadorUsuario = N'recep.upg005') = 1
    AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg005-anul-null')
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas) = 2
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas') AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas') AND referenced_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas') AND is_disabled = 0 AND is_not_trusted = 0)
    AND (SELECT COUNT(*) FROM sys.foreign_key_columns fkc JOIN sys.foreign_keys fk ON fk.object_id = fkc.constraint_object_id WHERE fk.name = N'FK_ReferenciaAnulada_Emision') = 2
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 0 AND is_not_trusted = 1)
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL Bloqueante #2 (#43 r1): 007 completa la emisión de anulaciones previas (backfill) y crea FK compuesta confiable; la histórica sin socio queda exenta (CK WITH NOCHECK)" $backfillOk `
                        "ref-upg005-anul-pre -> emisión socio 1; ref-upg005-anul-null sin emisión; FK_ReferenciaAnulada_Emision (2 columnas, trusted) y CK_ReferenciasCobroAnuladas_IdMiembroAlta"

                    # 007 aplicada sobre una 007 anterior (sin clave compuesta, FK ni CK) que dejó pasar una anulación cruzada
                    # por INSERT directo (referencia emitida a 1 anulada para B) y otra anulación sin emisión.
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
ALTER TABLE dbo.ReferenciasCobroAnuladas DROP CONSTRAINT FK_ReferenciaAnulada_Emision;
ALTER TABLE dbo.ReferenciasCobroAnuladas DROP CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta;
ALTER TABLE dbo.ReferenciasCobroEmitidas DROP CONSTRAINT UX_ReferenciasCobroEmitidas_ReferenciaMiembro;
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
VALUES (N'ref-upg007-cruzada', 1, $upgOpId, N'recep.upg005');
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
VALUES (N'ref-upg007-cruzada', $upgSocioB, N'Cruzada con 007 anterior', $upgOpId, N'recep.upg005'),
       (N'ref-upg007-sinemision', 1, N'Sin emision con 007 anterior', $upgOpId, N'recep.upg005');
"@)
                    $prev007Ok = ([int](Invoke-SqlScalar -Connection $upgConn -Sql "SELECT CASE WHEN OBJECT_ID(N'FK_ReferenciaAnulada_Emision', N'F') IS NULL AND OBJECT_ID(N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro', N'UQ') IS NULL THEN 1 ELSE 0 END;") -eq 1)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    $prev007Ok = $prev007Ok -and ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-sinemision' AND IdMiembro = 1) = 1
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-cruzada') = 1
    AND (SELECT IdMiembro FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-cruzada') = 1
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas) = 4
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro' AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND is_disabled = 0 AND is_not_trusted = 1)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 0)
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL Bloqueante #2 (#43 r1): 007 sobre una 007 anterior es idempotente, completa emisiones faltantes y exenta (WITH NOCHECK) solo la anulación cruzada histórica" $prev007Ok `
                        "Emisión de ref-upg007-cruzada conserva su titular (1); FK_ReferenciaAnulada_Emision activa y no confiable solo por la fila histórica"

                    $postUpgSchemaOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
    AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL
    AND (SELECT COUNT(*) FROM dbo.Pagos) = 3
    AND (SELECT SUM(Monto) FROM dbo.Pagos) = 1480.00
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE FolioComprobante IN (N'COMP-000002', N'COMP-000003')) = 2
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 1
THEN 1 ELSE 0 END;
"@) -eq 1)

                    # Verificar que rl_GymAppRuntime ya configurado recibió automáticamente permisos append-only en ambas tablas nuevas
                    $upgPermSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdOp BIGINT = $upgOpId;
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
VALUES (N'ref-upg-rt-001', 1, @IdOp, N'recep.upg005');
IF EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg-rt-001' AND IdMiembro = 1) SET @Ok += 1;
BEGIN TRY UPDATE dbo.ReferenciasCobroEmitidas SET IdMiembro = 2; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroEmitidas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;

BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-upg-rt-001', $upgSocioB, N'Cruzada tras upgrade', @IdOp, N'recep.upg005');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
VALUES (N'ref-upg-rt-001', 1, N'Upgrade 005 verificado', @IdOp, N'recep.upg005');
IF EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-upg-rt-001' AND IdMiembro = 1) SET @Ok += 1;
BEGIN TRY UPDATE dbo.ReferenciasCobroAnuladas SET Motivo = N'alterado'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroAnuladas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
SELECT @Ok;
"@
                    $upgPermOk = $false
                    if (-not $isIntegratedOnly) {
                        $upgRtConn = New-Object System.Data.SqlClient.SqlConnection($upgrade005RuntimeDbBuilder.ConnectionString)
                        $upgRtConn.Open()
                        try {
                            $upgPermOk = ([int](Invoke-SqlScalar -Connection $upgRtConn -Sql $upgPermSql) -eq 7)
                        } finally {
                            $upgRtConn.Close()
                            $upgRtConn.Dispose()
                        }
                    } else {
                        $upgPermOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$upgPermSql`nREVERT;") -eq 7)
                    }

                    Assert-Check "SQL Menor #2 (#43): actualización desde 005 anterior (sin ReferenciasCobroAnuladas) con comprobantes emitidos y rl_GymAppRuntime ya configurado" ($preUpgOk -and $postUpgSchemaOk -and $upgPermOk) `
                        "pre=$preUpgOk, postSchemaYComprobantes=$postUpgSchemaOk, permisosAutomaticosRlGymAppRuntime=$upgPermOk (7/7 sin re-ejecutar Configure-SqlLeastPrivilege, incluida anulación cruzada directa rechazada con 547)"
                } finally {
                    $upgConn.Close()
                    $upgConn.Dispose()
                }

                # 3c. Preparar base RCSI dedicada (esquema limpio + datos + privilegios mínimos)
                $rcsiConn = New-Object System.Data.SqlClient.SqlConnection($rcsiDbBuilder.ConnectionString)
                $rcsiConn.Open()
                $rcsiOpId = 0L
                try {
                    $schemaRcsi = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                    $schemaRcsi = [System.Text.RegularExpressions.Regex]::Replace($schemaRcsi, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                    $schemaRcsi = [System.Text.RegularExpressions.Regex]::Replace($schemaRcsi, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$rcsiDbName];")
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $schemaRcsi

                    # IDs de operador disjuntos entre bases: el validador del harness resuelve el rol por id, y un
                    # IDENTITY recién creado en ambas bases daría id=1 a admin (BD principal) y a recepción (BD RCSI).
                    [void](Invoke-SqlScalar -Connection $rcsiConn -Sql "DBCC CHECKIDENT (N'dbo.Operadores', RESEED, 900000) WITH NO_INFOMSGS;")
                    $rcsiOpId = [long](Invoke-SqlScalar -Connection $rcsiConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.comp', N'Recepcion SQL Comprobantes', N'recepcion', N'HASH_RCSI', N'SAL_RCSI');")
                    [void](Invoke-SqlScalar -Connection $rcsiConn -Sql @"
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan RCSI', 1, 500.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio RCSI', N'Sin Membresía', '2026-01-01');
"@)
                    $lpRcsi = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $lpRcsi
                } finally {
                    $rcsiConn.Close()
                    $rcsiConn.Dispose()
                }

                # 3d. Base legada -> migraciones 001 + 002 + 003 + 004 + 005 (x2) + 007 (x2) + privilegios + suite C#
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

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES
    (N'Plan Mensual Comp', 1, 500.00, N'Meses'),
    (N'Plan Quincenal Comp', 15, 250.00, N'Días'),
    (N'Plan Retirable Comp', 1, 400.00, N'Meses');

DECLARE @IdMensual BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
    (N'Socio Nuevo Comp', N'5551001', N'Calle A', 26, N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Anticipado Comp', N'5551002', N'Calle B', 31, N'Activo', '2026-01-02', '2026-07-01', '2026-08-20', @IdMensual),
    (N'Socio Baja Comp', N'5551003', N'Calle C', 29, N'Sin Membresía', '2026-01-03', NULL, NULL, NULL);

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES
    (@IdMensual, '2026-05-01T09:00:00', 480.00),
    (@IdMensual, '2026-06-01T09:00:00', 500.00);
"@)

                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig001Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig002Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig003Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig005Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig005Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig007Text

                    $migOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.Pagos) = 2
    AND (SELECT SUM(Monto) FROM dbo.Pagos) = 980.00
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 2
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1 AND has_filter = 1)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
    AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL
    AND (SELECT COUNT(*) FROM sys.tables WHERE name IN (N'ReferenciasCobroAnuladas', N'ReferenciasCobroEmitidas')) = 2
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Migraciones 005 y 007 (2 ejecuciones cada una sobre 001–004) idempotentes, conservan 2 pagos legados sin folio y crean tablas de anulación/titularidad" $migOk `
                        "2 pagos legados intactos (980.00) con FolioComprobante=NULL; ReferenciasCobroAnuladas y ReferenciasCobroEmitidas activas"

                    $adminOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.comp', N'Admin SQL Comprobantes', N'admin', N'HASH_COMP_ADM', N'SAL_COMP_ADM');")
                    $recepOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.comp', N'Recepcion SQL Comprobantes', N'recepcion', N'HASH_COMP_REC', N'SAL_COMP_REC');")

                    $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                    # Verificar con el login/rol restringido rl_GymAppRuntime:
                    # 1-2. DENY UPDATE/DELETE en dbo.Pagos (Error 229)
                    # 3. INSERT nuevo SIN MedioPago ni OperadorId -> Error 547 (CK_Pagos_Comprobante_Obligatorio)
                    # 4. INSERT nuevo con MedioPago vacío -> Error 547
                    # 5. INSERT nuevo con MedioPago pero OperadorId=NULL -> Error 547 (CK_Pagos_Comprobante_Obligatorio)
                    # 6. INSERT nuevo con OperadorId pero MedioPago=NULL -> Error 547
                    # 7. INSERT nuevo válido con MedioPago + OperadorId + OperadorUsuario -> OK con Folio COMP-xxxxxx
                    # El rol de la app no puede leer dbo.Operadores (#39): el Id del operador se resuelve con la conexión de administración.
                    $idOpComp = [long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT TOP 1 id FROM dbo.Operadores WHERE usuario = N'recep.sql.comp';")
                    $permSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdPlan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdOp BIGINT = $idOpComp;

BEGIN TRY UPDATE dbo.Pagos SET MedioPago = N'Efectivo'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Pagos; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-sin-nada', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-vacio', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'   ', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-sin-op', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', NULL, NULL);
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-null', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', NULL, @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;

INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@IdPlan, @IdSocio, '2026-08-02', 500.00, N'ref-rt-comp-001', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', @IdOp, N'recep.sql.comp', N'Recepcion SQL Comprobantes');
DECLARE @IdIns BIGINT = SCOPE_IDENTITY();
IF EXISTS (SELECT 1 FROM dbo.Pagos WHERE id = @IdIns AND FolioComprobante LIKE N'COMP-%' AND MedioPago = N'Efectivo') SET @Ok += 1;
SELECT @Ok;
"@

                    $permCheckOk = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn.Open()
                        try {
                            $permCheckOk = ([int](Invoke-SqlScalar -Connection $rtConn -Sql $permSql) -eq 7)
                        } finally {
                            $rtConn.Close()
                            $rtConn.Dispose()
                        }
                    } else {
                        $permCheckOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$permSql`nREVERT;") -eq 7)
                    }

                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "DELETE FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-rt-comp-001';")

                    # Anulación y titularidad con el rol restringido: lecturas bloqueantes + INSERT en ReferenciasCobroEmitidas y
                    # ReferenciasCobroAnuladas, y DENY UPDATE/DELETE (229) en ambas tablas
                    $anulPermSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdOp BIGINT = $idOpComp;
BEGIN TRY
    BEGIN TRANSACTION;
    SELECT @IdSocio = id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdSocio;
    IF NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'ref-anul-perm-001')
    BEGIN
        INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
        VALUES (N'ref-anul-perm-001', @IdSocio, @IdOp, N'recep.sql.comp');
        SET @Ok += 1;
    END;
    IF NOT EXISTS (SELECT 1 FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'ref-anul-perm-001')
        AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'ref-anul-perm-001')
    BEGIN
        INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
        VALUES (N'ref-anul-perm-001', @IdSocio, N'Prueba de permisos', @IdOp, N'recep.sql.comp');
        SET @Ok += 1;
    END;
    COMMIT TRANSACTION;
END TRY BEGIN CATCH IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION; END CATCH;
-- Bloqueante #2 (#43 r1): INSERT directo en ReferenciasCobroAnuladas acotado por FK_ReferenciaAnulada_Emision y
-- CK_ReferenciasCobroAnuladas_IdMiembroAlta (547): atribuir a B la referencia emitida a A, una referencia no emitida
-- o una anulación sin socio; después, la anulación legítima de A sobre la misma referencia sí entra.
DECLARE @IdSocioB BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Anticipado Comp');
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
VALUES (N'ref-anul-perm-002', @IdSocio, @IdOp, N'recep.sql.comp');
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-anul-perm-002', @IdSocioB, N'Cruzada directa', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-anul-perm-noemit', @IdSocioB, N'Referencia no emitida', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-anul-perm-002', NULL, N'Sin socio', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%CK_ReferenciasCobroAnuladas_IdMiembroAlta%' SET @Ok += 1; END CATCH;
IF NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (N'ref-anul-perm-002', N'ref-anul-perm-noemit')) SET @Ok += 1;
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
VALUES (N'ref-anul-perm-002', @IdSocio, N'Anulacion legitima directa', @IdOp, N'recep.sql.comp');
IF EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-anul-perm-002' AND IdMiembro = @IdSocio) SET @Ok += 1;
BEGIN TRY UPDATE dbo.ReferenciasCobroEmitidas SET IdMiembro = @IdSocio + 1; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroEmitidas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ReferenciasCobroAnuladas SET Motivo = N'alterado'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroAnuladas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
SELECT @Ok;
"@
                    $anulPermOk = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn2 = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn2.Open()
                        try {
                            $anulPermOk = ([int](Invoke-SqlScalar -Connection $rtConn2 -Sql $anulPermSql) -eq 11)
                        } finally {
                            $rtConn2.Close()
                            $rtConn2.Dispose()
                        }
                    } else {
                        $anulPermOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$anulPermSql`nREVERT;") -eq 11)
                    }
                    $anulPersistida = ([long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-anul-perm-001' AND Motivo = N'Prueba de permisos';") -eq 1)
                    $emitPersistida = ([long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-anul-perm-001';") -eq 1)
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "DELETE FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (N'ref-anul-perm-001', N'ref-anul-perm-002', N'ref-anul-perm-noemit'); DELETE FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion IN (N'ref-anul-perm-001', N'ref-anul-perm-002');")

                    $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB/Windows Auth)" } else { "login SQL dedicado [$runtimeLogin]" }
                    Assert-Check "SQL: rl_GymAppRuntime aplica DENY UPDATE/DELETE (229), exige MedioPago+OperadorId en nuevos pagos (547) y emite folio" $permCheckOk `
                        "Verificado con ${modoAuth}: 7/7 guardrails de permisos y CK_Pagos_Comprobante_Obligatorio cumplidos"
                    Assert-Check "SQL: rl_GymAppRuntime puede emitir/anular referencias (UPDLOCK/HOLDLOCK + INSERT), no puede modificarlas ni borrarlas (229) y su INSERT directo que atribuye a B la referencia de A falla (547, #43 r1)" ($anulPermOk -and $anulPersistida -and $emitPersistida) `
                        "Verificado con ${modoAuth}: emitida=$emitPersistida, anulada=$anulPersistida, 11/11 esperado (cruzada/no emitida/sin socio rechazadas con 547)=$anulPermOk"
                } finally {
                    $adminConn.Close()
                    $adminConn.Dispose()
                }

                $effectiveRuntimeCs = if ($isIntegratedOnly) { $adminDbBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
                $effectiveRcsiRuntimeCs = if ($isIntegratedOnly) { $rcsiDbBuilder.ConnectionString } else { $rcsiRuntimeDbBuilder.ConnectionString }
                $minSqlCases = 19
                if ($null -ne $compiledAssembly) {
                    $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
                    $sqlResults = @($runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                        $adminDbBuilder.ConnectionString,
                        $effectiveRuntimeCs,
                        $rcsiDbBuilder.ConnectionString,
                        $effectiveRcsiRuntimeCs,
                        [long]$adminOpId,
                        [long]$recepOpId,
                        [long]$rcsiOpId
                    )))
                    foreach ($r in $sqlResults) {
                        Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                    }
                    Assert-Check "SQL: Suite C# en vivo ejecutó mínimo de $minSqlCases casos reales" ($sqlResults.Count -ge $minSqlCases) `
                        "Casos SQL en vivo ejecutados: $($sqlResults.Count) (mínimo esperado: $minSqlCases)"
                } else {
                    Assert-Check "SQL: Suite C# en vivo ejecutó mínimo de $minSqlCases casos reales" $false "No se pudo compilar el ensamblado C# para ejecutar pruebas SQL en vivo"
                }
            } finally {
                [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                foreach ($db in $createdDbs) {
                    try {
                        $dropConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                        $dropConn.Open()
                        try {
                            [void](Invoke-SqlScalar -Connection $dropConn -Sql "IF DB_ID(N'$db') IS NOT NULL BEGIN ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END;")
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
                            [void](Invoke-SqlScalar -Connection $dropLoginConn -Sql "IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];")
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
    Assert-Check "Excepción no controlada en test-comprobantes.ps1" $false "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
}

Write-Host "`n======================================================================" -ForegroundColor Cyan
Write-Host " Comprobaciones ejecutadas: $($script:totalChecks) (Pasaron: $($script:passedChecks), Fallaron: $($script:failedChecks))" -ForegroundColor Cyan
$minTotalChecks = if ($RequireSql) { 80 } else { 52 }
if ($script:totalChecks -lt $minTotalChecks) {
    Write-Host " Validación Issue #13: FALLO (se esperaban al menos $minTotalChecks comprobaciones, ejecutadas: $($script:totalChecks))" -ForegroundColor Red
    Write-Host "======================================================================" -ForegroundColor Cyan
    exit 1
} elseif ($script:failedChecks -eq 0) {
    Write-Host " Validación Issue #13: TODAS LAS COMPROBACIONES PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "======================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #13: $($script:failedChecks) COMPROBACIÓN(ES) FALLARON" -ForegroundColor Red
    Write-Host "======================================================================" -ForegroundColor Cyan
    exit 1
}
