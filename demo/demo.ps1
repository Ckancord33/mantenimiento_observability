<#
.SYNOPSIS
  Guion de demo del microservicio de Mantenimiento: muestra los eventos viajando entre servicios.

.DESCRIPTION
  Requiere el modo local levantado (docker compose -f docker-compose.local.yml up -d --build).
  Cada acto se puede correr por separado:

    .\demo\demo.ps1 -Acto tokens           Pide las contraseñas de admin1 y tech1 y guarda sus ID tokens de Cognito (1 h)
    .\demo\demo.ps1 -Acto preparar         Verifica el entorno, los tokens y deja la base y las colas listas
    .\demo\demo.ps1 -Acto incidente        MS Incidentes -> SQS -> orden correctiva -> PUT a Vehiculos + evento a Notificaciones
    .\demo\demo.ps1 -Acto ciclo            Tecnico: EN_PROCESO -> avance -> COMPLETADO -> outbox -> evento a Vehiculos   (token de tecnico)
    .\demo\demo.ps1 -Acto caida-sns        SNS caido: el evento queda en el outbox, se reintenta y se entrega al volver
    .\demo\demo.ps1 -Acto caida-vehiculos  MS Vehiculos caido: la orden se crea igual y el bloqueo se reintenta por HTTP
    .\demo\demo.ps1 -Acto preventivo       Regla + inspeccion preventiva -> evento preventivo a Vehiculos              (token de admin)
    .\demo\demo.ps1 -Acto tecnico          Alta de tecnico -> evento para el dueño del User Pool de Cognito           (token de admin)
    .\demo\demo.ps1 -Acto colas            Estado de todas las colas (incluida la DLQ)
    .\demo\demo.ps1 -Acto todo             Todos los actos en orden, con pausas

  Tokens (ID token de Cognito, no el access token). El acto tokens los guarda en demo/.demo-tokens.json
  (ignorado por git); tambien se pueden pasar por variable de entorno, que tiene prioridad:
    $env:FLEETOPS_TECH_TOKEN   usuario del grupo MAINTENANCE_TECHNICIAN  (acto ciclo)
    $env:FLEETOPS_ADMIN_TOKEN  usuario del grupo FLEET_ADMIN             (actos preventivo y tecnico)

  $env:DEMO_SIN_PAUSAS = '1' quita las pausas entre pasos.
#>
param(
    [ValidateSet('tokens', 'preparar', 'incidente', 'ciclo', 'caida-sns', 'caida-vehiculos', 'preventivo', 'tecnico', 'colas', 'todo')]
    [string]$Acto = 'todo'
)

$ErrorActionPreference = 'Stop'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = $Utf8
[Console]::OutputEncoding = $Utf8

# ------------------------------------------------------------------------------------------------
# Configuracion
# ------------------------------------------------------------------------------------------------
$Compose = Join-Path (Split-Path $PSScriptRoot -Parent) 'docker-compose.local.yml'
$StateFile = Join-Path $PSScriptRoot '.demo-state.json'
$TokenFile = Join-Path $PSScriptRoot '.demo-tokens.json'
$CognitoUrl = 'https://cognito-idp.us-east-1.amazonaws.com/'
# App client publico del frontend (USER_PASSWORD_AUTH, sin secreto).
$CognitoClientId = if ($env:COGNITO_CLIENT_ID) { $env:COGNITO_CLIENT_ID } else { '2o56a6s9hml2mv078c983mqt5n' }
$Api = 'http://localhost:8083'
$Actuator = 'http://localhost:18001'
$WireMock = 'http://localhost:8089'
$Grafana = 'http://localhost:13000'
$QueueBase = 'http://localhost:4566/000000000000'
$IncidentTopic = 'arn:aws:sns:us-east-2:000000000000:fleetops-incident-events'
$MaintenanceTopic = 'arn:aws:sns:us-east-2:000000000000:fleetops-maintenance-events.fifo'
$VehicleIncident = '22222222-2222-4222-8222-222222222222'   # ABC123: actos incidente, ciclo y caida-sns
$VehicleOutage = '33333333-3333-4333-8333-333333333333'     # XYZ789: acto caida-vehiculos
$FallbackTechnician = if ($env:DEV_FALLBACK_TECHNICIAN_ID) { $env:DEV_FALLBACK_TECHNICIAN_ID } else { '11111111-1111-4111-8111-111111111111' }

$Queues = [ordered]@{
    'fleetops-maintenance-incidents'     = 'Entrada de Mantenimiento (desde MS Incidentes)'
    'fleetops-maintenance-incidents-dlq' = 'DLQ de incidentes (3 fallos)'
    'vehicles-maintenance.fifo'          = 'MS Vehiculos'
    'notifications-maintenance.fifo'     = 'MS Notificaciones'
    'identity-technicians.fifo'          = 'Dueño del User Pool de Cognito'
}

# ------------------------------------------------------------------------------------------------
# Salida por pantalla
# ------------------------------------------------------------------------------------------------
function Write-Title([string]$Text) {
    Write-Host ''
    Write-Host ('=' * 96) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('=' * 96) -ForegroundColor DarkCyan
}
function Write-Step([string]$Text) { Write-Host ''; Write-Host ">> $Text" -ForegroundColor Yellow }
function Write-Info([string]$Text) { Write-Host "   $Text" -ForegroundColor Gray }
function Write-Ok([string]$Text) { Write-Host "   [OK] $Text" -ForegroundColor Green }
function Write-Bad([string]$Text) { Write-Host "   [!!] $Text" -ForegroundColor Red }
function Write-Json($Object, [ConsoleColor]$Color = 'White') {
    ($Object | ConvertTo-Json -Depth 12) -split "`n" | ForEach-Object { Write-Host "      $_" -ForegroundColor $Color }
}
function Wait-Presenter([string]$Text = 'continuar') {
    if ($env:DEMO_SIN_PAUSAS -eq '1') { return }
    Write-Host ''
    Read-Host "   [Enter] para $Text" | Out-Null
}

# ------------------------------------------------------------------------------------------------
# Docker, base de datos, colas y API
# ------------------------------------------------------------------------------------------------
function Invoke-Compose {
    & docker compose -f $Compose @args
    if ($LASTEXITCODE -ne 0) { throw "docker compose $($args -join ' ') fallo (codigo $LASTEXITCODE)" }
}

# El SQL va por stdin: asi no pasa por el parseo de argumentos de PowerShell 5.1.
function Invoke-Sql([string]$Sql, [switch]$Scalar) {
    $psqlArgs = @('exec', '-T', 'postgres', 'psql', '-U', 'fleetops', '-d', 'fleetops_maintenance', '-v', 'ON_ERROR_STOP=1', '-q')
    if ($Scalar) { $psqlArgs += @('-A', '-t') }
    $out = $Sql | & docker compose -f $Compose @psqlArgs
    if ($LASTEXITCODE -ne 0) { throw "La consulta SQL fallo: $Sql" }
    if ($Scalar) { return (($out | Where-Object { $_ -ne '' }) -join "`n").Trim() }
    $out | ForEach-Object { Write-Host "      $_" -ForegroundColor White }
}

function Format-SqlText([string]$Value) { return $Value.Replace("'", "''") }

# Copia un texto a un archivo dentro de LocalStack (por stdin, sin escapar comillas).
function Set-LocalstackFile([string]$Name, [string]$Content) {
    # PowerShell 5.1 antepone un BOM al texto que envia por stdin: se quita dentro del contenedor.
    $Content | & docker compose -f $Compose exec -T localstack sh -c "sed '1s/^\xEF\xBB\xBF//' > /tmp/$Name"
    if ($LASTEXITCODE -ne 0) { throw "No se pudo copiar /tmp/$Name a LocalStack" }
}

function Invoke-Aws {
    $out = & docker compose -f $Compose exec -T localstack awslocal --region us-east-2 @args
    if ($LASTEXITCODE -ne 0) { throw "awslocal $($args -join ' ') fallo" }
    return ($out -join "`n")
}

function Publish-Incident([hashtable]$Incident) {
    $json = $Incident | ConvertTo-Json -Depth 6 -Compress
    $attributes = @{ event_type = @{ DataType = 'String'; StringValue = $Incident.event_type } } | ConvertTo-Json -Depth 4 -Compress
    Set-LocalstackFile 'incident.json' $json
    Set-LocalstackFile 'incident-attributes.json' $attributes
    $result = Invoke-Aws sns publish --topic-arn $IncidentTopic --message file:///tmp/incident.json `
        --message-attributes file:///tmp/incident-attributes.json --output json | ConvertFrom-Json
    return $result.MessageId
}

function New-IncidentEvent([string]$VehicleId, [string]$Severity, [string]$Description) {
    $incidentId = [guid]::NewGuid().ToString()
    $eventType = if ($Severity -eq 'minor') { 'minor_incident_reported_event' } else { 'incident_reported_event' }
    return @{
        event_id       = [guid]::NewGuid().ToString()
        event_type     = $eventType
        occurred_at    = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        correlation_id = [guid]::NewGuid().ToString()
        data           = [ordered]@{
            incident_id   = $incidentId
            assignment_id = [guid]::NewGuid().ToString()
            vehicle_id    = $VehicleId
            driver_id     = [guid]::NewGuid().ToString()
            severity      = $Severity
            description   = $Description
            reported_at   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
    }
}

# Lee una cola como lo haria su consumidor y borra lo leido (para que la siguiente lectura este limpia).
function Read-Queue([string]$Queue, [int]$WaitSeconds = 3, [switch]$Keep) {
    $raw = Invoke-Aws sqs receive-message --queue-url "$QueueBase/$Queue" --max-number-of-messages 10 `
        --wait-time-seconds $WaitSeconds --message-attribute-names All --attribute-names All --output json
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    $messages = @(($raw | ConvertFrom-Json).Messages)
    foreach ($m in $messages) {
        if (-not $Keep) { Invoke-Aws sqs delete-message --queue-url "$QueueBase/$Queue" --receipt-handle $m.ReceiptHandle | Out-Null }
    }
    return $messages
}

function Show-QueueMessages([string]$Queue, [int]$WaitSeconds = 3) {
    $messages = Read-Queue $Queue $WaitSeconds
    if ($messages.Count -eq 0) {
        Write-Bad "La cola $Queue ($($Queues[$Queue])) no tiene mensajes"
        return @()
    }
    $bodies = @()
    foreach ($m in $messages) {
        $type = $m.MessageAttributes.event_type.StringValue
        $group = $m.Attributes.MessageGroupId
        Write-Ok "Mensaje en $Queue -> $($Queues[$Queue])   event_type=$type   MessageGroupId=$group"
        $body = $m.Body | ConvertFrom-Json
        Write-Json $body Green
        $bodies += $body
    }
    return $bodies
}

function Clear-Queues {
    foreach ($q in $Queues.Keys) {
        # Una purga repetida en menos de 60 s se rechaza: en ese caso se vacia leyendo.
        try { Invoke-Aws sqs purge-queue --queue-url "$QueueBase/$q" | Out-Null }
        catch { while ((Read-Queue $q 0).Count -gt 0) { } }
    }
}

function Invoke-Api([string]$Method, [string]$Path, [string]$Token, $Body = $null) {
    $params = @{ Method = $Method; Uri = "$Api$Path"; Headers = @{ Authorization = "Bearer $Token" } }
    if ($null -ne $Body) {
        $params.ContentType = 'application/json; charset=utf-8'
        $params.Body = $Utf8.GetBytes(($Body | ConvertTo-Json -Depth 6))
    }
    Write-Host "   $Method $Path" -ForegroundColor Magenta
    try {
        $response = Invoke-RestMethod @params
        Write-Ok "Respuesta 2xx"
        if ($null -ne $response -and "$response" -ne '') { Write-Json $response }
        return $response
    } catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 'sin respuesta' }
        Write-Bad "HTTP $status $($_.ErrorDetails.Message)"
        throw "La llamada $Method $Path fallo (HTTP $status)"
    }
}

function Get-JwtClaims([string]$Token) {
    if ([string]::IsNullOrWhiteSpace($Token)) { return $null }
    $parts = $Token.Split('.')
    if ($parts.Count -lt 2) { return $null }
    $payload = $parts[1].Replace('-', '+').Replace('_', '/')
    switch ($payload.Length % 4) { 2 { $payload += '==' } 3 { $payload += '=' } }
    return ($Utf8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json)
}

# Revisa un token y devuelve sus claims; avisa de lo que impediria usarlo en la demo.
function Test-Token([string]$Name, [string]$Token, [string]$Group) {
    $claims = Get-JwtClaims $Token
    if ($null -eq $claims) { Write-Bad "$Name no definido o ilegible"; return $null }
    $groups = @($claims.'cognito:groups')
    $minutes = [math]::Floor(([DateTimeOffset]::FromUnixTimeSeconds([long]$claims.exp) - [DateTimeOffset]::UtcNow).TotalMinutes)
    $ok = $true
    if ($minutes -le 0) { Write-Bad "$Name vencido: pide uno nuevo"; $ok = $false }
    elseif ($minutes -lt 20) { Write-Bad "$Name vence en $minutes min: pide uno nuevo justo antes de presentar" }
    else { Write-Ok "$Name vigente ($minutes min restantes)" }
    if ($groups -notcontains $Group) { Write-Bad "$Name no tiene el grupo $Group (tiene: $($groups -join ', '))"; $ok = $false }
    if ($claims.token_use -ne 'id') { Write-Bad "$Name es un '$($claims.token_use)' token: usa el ID token (trae custom:technician_id)" }
    if (-not $ok) { return $null }
    return $claims
}

function Get-State {
    if (Test-Path $StateFile) { return (Get-Content $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json) }
    return $null
}
function Save-State([hashtable]$Values) {
    $state = @{}
    $old = Get-State
    if ($old) { $old.PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value } }
    foreach ($k in $Values.Keys) { $state[$k] = $Values[$k] }
    [IO.File]::WriteAllText($StateFile, ($state | ConvertTo-Json), $Utf8)
}

function Wait-Until([scriptblock]$Condition, [int]$TimeoutSeconds, [string]$Waiting) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    Write-Host "   $Waiting" -NoNewline -ForegroundColor DarkGray
    while ((Get-Date) -lt $deadline) {
        $value = & $Condition
        if ($value) { Write-Host ''; return $value }
        Write-Host '.' -NoNewline -ForegroundColor DarkGray
        Start-Sleep -Seconds 1
    }
    Write-Host ''
    return $null
}

function Show-Outbox([string]$OrderId) {
    Invoke-Sql @"
SELECT message_type AS tipo, status AS estado, attempts AS intentos,
       to_char(sent_at, 'HH24:MI:SS') AS enviado_utc,
       left(coalesce(last_error, ''), 70) AS ultimo_error
FROM outbox_message WHERE maintenance_order_id = '$OrderId' ORDER BY created_at;
"@
}

function Show-Order([string]$OrderId) {
    Invoke-Sql @"
SELECT o.id AS orden, o.vehicle_plate AS placa, o.maintenance_type AS tipo, o.status AS estado,
       o.origin AS origen, t.name AS tecnico, o.total_cost AS costo
FROM maintenance_order o LEFT JOIN technician t ON t.id = o.technician_id WHERE o.id = '$OrderId';
"@
}

function Wait-OrderForIncident([string]$IncidentId, [int]$TimeoutSeconds = 25) {
    return Wait-Until { Invoke-Sql "SELECT id FROM maintenance_order WHERE incident_id = '$IncidentId';" -Scalar } `
        $TimeoutSeconds 'Esperando a que Mantenimiento consuma el mensaje de la cola'
}

function Show-VehicleRequests([string]$VehicleId, [string]$Since) {
    $requests = (Invoke-RestMethod "$WireMock/__admin/requests?limit=50").requests |
        Where-Object { $_.request.url -like "/vehicles$VehicleId*" -and $_.request.loggedDateString -ge $Since } |
        Sort-Object { $_.request.loggedDate }
    if (-not $requests) { Write-Bad "MS Vehiculos no recibio peticiones en /vehicles$VehicleId"; return }
    foreach ($r in $requests) {
        $line = "$($r.request.method) $($r.request.url)   -> HTTP $($r.response.status)"
        if ($r.request.body) { $line += "   body: $($r.request.body)" }
        Write-Ok "MS Vehiculos recibio: $line"
    }
}

function Get-UtcStamp { return (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') }

function Get-CognitoIdToken([string]$Username, [Security.SecureString]$Password) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
    try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    $body = @{ AuthFlow = 'USER_PASSWORD_AUTH'; ClientId = $CognitoClientId; AuthParameters = @{ USERNAME = $Username; PASSWORD = $plain } } |
        ConvertTo-Json -Compress
    try {
        $response = Invoke-RestMethod -Method Post -Uri $CognitoUrl -ContentType 'application/x-amz-json-1.1' `
            -Headers @{ 'X-Amz-Target' = 'AWSCognitoIdentityProviderService.InitiateAuth' } -Body $Utf8.GetBytes($body)
    } catch {
        throw "Cognito rechazo el inicio de sesion de ${Username}: $($_.ErrorDetails.Message)"
    }
    if ($response -is [string]) { $response = $response | ConvertFrom-Json }
    if ($response.ChallengeName) {
        throw "Cognito pide el desafio $($response.ChallengeName) para ${Username} (p. ej. cambiar la contraseña temporal): inicia sesion una vez en el frontend"
    }
    return $response.AuthenticationResult.IdToken
}

# Tokens guardados por el acto tokens; una variable de entorno definida tiene prioridad.
if (Test-Path $TokenFile) {
    $savedTokens = Get-Content $TokenFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $env:FLEETOPS_TECH_TOKEN -and $savedTokens.tech) { $env:FLEETOPS_TECH_TOKEN = $savedTokens.tech }
    if (-not $env:FLEETOPS_ADMIN_TOKEN -and $savedTokens.admin) { $env:FLEETOPS_ADMIN_TOKEN = $savedTokens.admin }
}

# ------------------------------------------------------------------------------------------------
# Actos
# ------------------------------------------------------------------------------------------------
function Invoke-Tokens {
    Write-Title 'TOKENS: ID tokens de Cognito para el tecnico y el administrador'
    $saved = @{}
    foreach ($role in @(@{ Key = 'tech'; Default = 'tech1'; Group = 'MAINTENANCE_TECHNICIAN' },
                        @{ Key = 'admin'; Default = 'admin1'; Group = 'FLEET_ADMIN' })) {
        Write-Step "Usuario del grupo $($role.Group)"
        $user = Read-Host "   Usuario [$($role.Default)] (vacio = $($role.Default), '-' = omitir)"
        if ($user -eq '-') { continue }
        if ([string]::IsNullOrWhiteSpace($user)) { $user = $role.Default }
        $password = Read-Host "   Contraseña de $user" -AsSecureString
        $token = Get-CognitoIdToken $user $password
        if (Test-Token "Token de $user" $token $role.Group) { $saved[$role.Key] = $token }
    }
    [IO.File]::WriteAllText($TokenFile, ($saved | ConvertTo-Json), $Utf8)
    Remove-Item Env:FLEETOPS_TECH_TOKEN, Env:FLEETOPS_ADMIN_TOKEN -ErrorAction SilentlyContinue
    Write-Ok "Tokens guardados en $TokenFile (no se suben a git). Duran 1 hora: repite este acto antes de presentar."
}

function Invoke-Preparar {
    Write-Title 'PREPARACION: entorno, tokens, base de datos y colas'

    Write-Step 'Salud del servicio (Actuator)'
    try {
        $health = Invoke-RestMethod "$Actuator/actuator/health"
    } catch {
        throw "El servicio no responde en $Actuator. Levanta el modo local: docker compose -f docker-compose.local.yml up -d --build"
    }
    foreach ($c in $health.components.PSObject.Properties) {
        if ($c.Value.status -eq 'UP') { Write-Ok "$($c.Name): UP" } else { Write-Bad "$($c.Name): $($c.Value.status)" }
    }

    Write-Step 'Tokens de Cognito'
    $tech = Test-Token 'FLEETOPS_TECH_TOKEN' $env:FLEETOPS_TECH_TOKEN 'MAINTENANCE_TECHNICIAN'
    $null = Test-Token 'FLEETOPS_ADMIN_TOKEN' $env:FLEETOPS_ADMIN_TOKEN 'FLEET_ADMIN'

    $technicianId = $FallbackTechnician
    $email = 'tecnico.demo@fleetops.local'
    $name = 'Tecnico Demo'
    if ($tech) {
        if ($tech.'custom:technician_id') {
            $technicianId = $tech.'custom:technician_id'
            Write-Ok "El token del tecnico trae custom:technician_id = $technicianId"
        } else {
            Write-Info "El token no trae custom:technician_id: el servicio usa DEV_FALLBACK_TECHNICIAN_ID = $technicianId"
        }
        if ($tech.email) { $email = $tech.email }
        if ($tech.name) { $name = $tech.name }
    } else {
        Write-Info 'Sin token de tecnico: los actos incidente, caida-sns y caida-vehiculos funcionan igual; ciclo no.'
    }

    Write-Step "Tecnico de la demo en la base local ($name, $technicianId)"
    # Unico tecnico activo: asi la asignacion automatica le entrega las ordenes de la demo.
    $sqlEmail = Format-SqlText $email
    Invoke-Sql @"
UPDATE technician SET email = id || '@inactivo.local' WHERE email = '$sqlEmail' AND id <> '$technicianId';
UPDATE technician SET is_active = false WHERE id <> '$technicianId';
INSERT INTO technician (id, email, name, phone_number, is_active)
VALUES ('$technicianId', '$sqlEmail', '$(Format-SqlText $name)', '+573001234567', true)
ON CONFLICT (id) DO UPDATE SET is_active = true, email = EXCLUDED.email, name = EXCLUDED.name;
"@
    Invoke-Sql "SELECT id, name AS nombre, email, is_active AS activo FROM technician ORDER BY is_active DESC, name;"
    Save-State @{ technicianId = $technicianId }

    Write-Step 'Colas vaciadas para empezar limpio'
    Clear-Queues
    foreach ($q in $Queues.Keys) { Write-Ok "$q  ($($Queues[$q]))" }

    Write-Step 'Abre en el navegador'
    Write-Info "Grafana (dashboard, fila 'Eventos e integracion'):  $Grafana"
    Write-Info "Peticiones recibidas por MS Vehiculos:             $WireMock/__admin/requests"
    Write-Info "Swagger del servicio:                              $Api/swagger-ui/index.html"
}

function Invoke-Incidente {
    Write-Title 'ACTO 1 · MS Incidentes -> SQS -> Mantenimiento -> MS Vehiculos (HTTP) + MS Notificaciones (SNS)'
    $since = Get-UtcStamp
    $incident = New-IncidentEvent $VehicleIncident 'major' 'Falla en el sistema de frenos reportada en ruta'

    Write-Step 'Evento que publica MS Incidentes en su topic SNS (fleetops-incident-events)'
    Write-Json $incident Cyan
    Wait-Presenter 'publicarlo'
    $messageId = Publish-Incident $incident
    Write-Ok "Publicado en SNS (MessageId $messageId). SNS lo entrega a la cola fleetops-maintenance-incidents"

    Write-Step 'Mantenimiento consume la cola y crea la orden correctiva'
    $orderId = Wait-OrderForIncident $incident.data.incident_id
    if (-not $orderId) { throw 'No se creo la orden: revisa los logs del servicio (docker compose logs maintenance)' }
    Write-Ok "Orden $orderId creada para el incidente $($incident.data.incident_id)"
    Show-Order $orderId
    Save-State @{ orderId = $orderId; incidentId = $incident.data.incident_id }

    Write-Step 'Integracion sincrona: lo que recibio MS Vehiculos'
    Show-VehicleRequests "/$VehicleIncident" $since
    Write-Info 'GET = placa del vehiculo; PUT = bloqueo IN_MAINTENANCE con el maintenance_id de la orden.'
    Wait-Presenter 'ver el evento para Notificaciones'

    Write-Step 'Outbox de la orden (el relay publica cada 5 s)'
    $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND status = 'SENT';" -Scalar } 15 'Esperando al relay'
    Show-Outbox $orderId

    Write-Step 'Cola de MS Notificaciones: recibe SOLO el evento de tecnico asignado (filtro por event_type)'
    $null = Show-QueueMessages 'notifications-maintenance.fifo'
    Wait-Presenter 'probar idempotencia e incidentes menores'

    Write-Step 'Idempotencia: MS Incidentes reenvia el MISMO incidente (entrega al menos una vez)'
    $incident.event_id = [guid]::NewGuid().ToString()
    $null = Publish-Incident $incident
    Start-Sleep -Seconds 4
    $count = Invoke-Sql "SELECT count(*) FROM maintenance_order WHERE incident_id = '$($incident.data.incident_id)';" -Scalar
    Write-Ok "Ordenes para ese incidente: $count (el duplicado se ignora; ver 'Evento duplicado ignorado' en Grafana)"

    Write-Step 'Un incidente MENOR no genera orden'
    $minor = New-IncidentEvent $VehicleIncident 'minor' 'Rayon leve en la puerta trasera'
    $null = Publish-Incident $minor
    Start-Sleep -Seconds 4
    $count = Invoke-Sql "SELECT count(*) FROM maintenance_order WHERE incident_id = '$($minor.data.incident_id)';" -Scalar
    Write-Ok "Ordenes para el incidente menor: $count ('Incidente menor ignorado' en Grafana)"
}

function Invoke-Ciclo {
    Write-Title 'ACTO 2 · Ciclo de vida de la orden y Transactional Outbox -> MS Vehiculos'
    $token = $env:FLEETOPS_TECH_TOKEN
    if (-not (Test-Token 'FLEETOPS_TECH_TOKEN' $token 'MAINTENANCE_TECHNICIAN')) { throw 'Este acto necesita un ID token de tecnico vigente en $env:FLEETOPS_TECH_TOKEN' }
    $state = Get-State
    if (-not $state -or -not $state.orderId) { throw 'Primero corre el acto incidente: este acto completa esa orden' }
    $orderId = $state.orderId

    Write-Step "El tecnico consulta la orden $orderId"
    $null = Invoke-Api GET "/maintenance/$orderId" $token
    Wait-Presenter 'iniciar la orden'

    Write-Step 'Inicia el trabajo'
    $null = Invoke-Api PUT "/maintenance/$orderId/status" $token @{ estado = 'EN_PROCESO' }

    Write-Step 'Registra un avance con costo (bitacora HU-09)'
    $null = Invoke-Api POST "/maintenance/$orderId/logs" $token ([ordered]@{
        log_type  = 'PROGRESS'
        notes     = 'Cambio de pastillas y discos de freno delanteros'
        cost_delta = 350000
    })
    Wait-Presenter 'completar la orden'

    Write-Step 'Completa la orden'
    $null = Invoke-Api PUT "/maintenance/$orderId/status" $token @{ estado = 'COMPLETADO' }

    Write-Step 'Mismo instante: la orden y su evento se guardaron en la MISMA transaccion'
    Show-Outbox $orderId
    Write-Info 'maintenance_completed_event queda PENDING: Mantenimiento NO llama a Vehiculos al completar.'

    $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND message_type = 'maintenance_completed_event' AND status = 'SENT';" -Scalar } 15 'El relay lo publica en el siguiente ciclo (<= 5 s)'
    Show-Outbox $orderId

    Write-Step 'Cola de MS Vehiculos: el evento para reactivar el vehiculo'
    $bodies = Show-QueueMessages 'vehicles-maintenance.fifo'
    $completed = $bodies | Where-Object { $_.event_type -eq 'maintenance_completed_event' } | Select-Object -First 1
    if ($completed -and $completed.data.incident_id -eq $state.incidentId) {
        Write-Ok "incident_id del evento = incident_id del acto 1 ($($state.incidentId)): Incidentes -> Mantenimiento -> Vehiculos"
    }
}

function Invoke-CaidaSns {
    Write-Title 'ACTO 3a · SNS no disponible: el evento no se pierde (Transactional Outbox + reintentos)'
    Write-Step 'Simulamos la caida: se borra el topic de eventos de Mantenimiento'
    $null = Invoke-Aws sns delete-topic --topic-arn $MaintenanceTopic
    Write-Ok 'Topic fleetops-maintenance-events.fifo eliminado'

    Write-Step 'Llega un incidente nuevo: se crea la orden y su evento de tecnico asignado'
    $incident = New-IncidentEvent $VehicleIncident 'major' 'Sobrecalentamiento del motor'
    $null = Publish-Incident $incident
    $orderId = Wait-OrderForIncident $incident.data.incident_id
    if (-not $orderId) { throw 'No se creo la orden del incidente' }
    Write-Ok "Orden $orderId creada"

    $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND attempts >= 1;" -Scalar } 20 'El relay intenta publicar y falla'
    Show-Outbox $orderId
    Write-Info 'El evento sigue PENDING con el error registrado; se reintenta con backoff (10 s, 20 s).'
    Write-Info 'Se restaura SNS sin pausa: tras 3 intentos fallidos el mensaje quedaria FAILED.'

    # Las suscripciones deben existir antes del reintento: SNS no guarda mensajes para suscriptores futuros.
    # Restaurar toma ~3 s; si el reintento esta mas cerca, se deja fallar y se restaura antes del siguiente.
    $margin = Invoke-Sql "SELECT floor(extract(epoch FROM next_attempt_at - now())) FROM outbox_message WHERE maintenance_order_id = '$orderId' AND status = 'PENDING';" -Scalar
    if ($margin -and [int]$margin -lt 6) {
        $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND attempts >= 2;" -Scalar } 15 'Reintento inminente: se deja fallar una vez mas'
        Show-Outbox $orderId
    }

    Write-Step 'SNS vuelve: se recrea el topic con sus suscripciones'
    Invoke-Compose exec -T localstack bash /etc/localstack/init/ready.d/init-aws.sh restore-maintenance-topic | Out-Null
    Write-Ok 'Topic y suscripciones restaurados'

    $sent = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND status = 'SENT';" -Scalar } 40 'Esperando el siguiente reintento'
    Show-Outbox $orderId
    if (-not $sent) {
        Write-Bad 'El mensaje no se entrego a tiempo. Reproceso manual (operacion de soporte):'
        Invoke-Sql "UPDATE outbox_message SET status = 'PENDING', attempts = 0, next_attempt_at = now() WHERE maintenance_order_id = '$orderId' AND status <> 'SENT';"
        $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND status = 'SENT';" -Scalar } 15 'Reprocesando'
        Show-Outbox $orderId
    }

    Write-Step 'El evento llego a MS Notificaciones despues de la caida'
    $null = Show-QueueMessages 'notifications-maintenance.fifo'
}

function Invoke-CaidaVehiculos {
    Write-Title 'ACTO 3b · MS Vehiculos caido: Circuit Breaker + bloqueo pendiente reintentado por HTTP'
    $since = Get-UtcStamp
    Write-Step 'Se apaga MS Vehiculos'
    Invoke-Compose stop vehicles-mock | Out-Null
    Write-Ok 'vehicles-mock detenido (en Grafana, "vehicles" pasa a DOWN en menos de un minuto)'

    Write-Step 'Llega un incidente para el vehiculo XYZ789'
    $incident = New-IncidentEvent $VehicleOutage 'major' 'Fuga de aceite en la caja de cambios'
    $null = Publish-Incident $incident
    $orderId = Wait-OrderForIncident $incident.data.incident_id
    if (-not $orderId) { throw 'No se creo la orden del incidente' }
    Write-Ok "La orden $orderId se crea igual (sin placa: Vehiculos no respondio)"
    Show-Order $orderId

    Write-Step 'El bloqueo del vehiculo queda en el outbox como VEHICLE_CALL'
    $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND message_type = 'VEHICLE_CALL' AND attempts >= 1;" -Scalar } 20 'El relay reintenta el PUT y falla'
    Show-Outbox $orderId

    Write-Step 'Vuelve MS Vehiculos'
    Invoke-Compose start vehicles-mock | Out-Null
    $sent = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND message_type = 'VEHICLE_CALL' AND status = 'SENT';" -Scalar } 45 'Esperando el siguiente reintento'
    Show-Outbox $orderId
    if (-not $sent) {
        Write-Bad 'El bloqueo no se entrego a tiempo. Reproceso manual (operacion de soporte):'
        Invoke-Sql "UPDATE outbox_message SET status = 'PENDING', attempts = 0, next_attempt_at = now() WHERE maintenance_order_id = '$orderId' AND status <> 'SENT';"
        $null = Wait-Until { Invoke-Sql "SELECT 1 FROM outbox_message WHERE maintenance_order_id = '$orderId' AND message_type = 'VEHICLE_CALL' AND status = 'SENT';" -Scalar } 15 'Reprocesando'
        Show-Outbox $orderId
    }

    Write-Step 'MS Vehiculos recibio el bloqueo pendiente'
    Show-VehicleRequests "/$VehicleOutage" $since
    Write-Info "En Grafana: 'Salud por componente' y 'Llamadas a MS Vehiculos por resultado' muestran la caida."
    $null = Read-Queue 'notifications-maintenance.fifo' 1
}

function Invoke-Preventivo {
    Write-Title 'ACTO 4 · Inspeccion preventiva: MS Vehiculos (flota) -> reglas -> orden -> evento preventivo'
    $token = $env:FLEETOPS_ADMIN_TOKEN
    if (-not (Test-Token 'FLEETOPS_ADMIN_TOKEN' $token 'FLEET_ADMIN')) { throw 'Este acto necesita un ID token de administrador en $env:FLEETOPS_ADMIN_TOKEN' }

    Write-Step 'Regla global: mantenimiento cada 5.000 km o 180 dias'
    try {
        $null = Invoke-Api POST '/maintenance/rules' $token ([ordered]@{
            scope_type          = 'GLOBAL'
            mileage_interval_km = 5000
            time_interval_days  = 180
            routine_description = 'Cambio de aceite, filtros y revision general'
        })
    } catch {
        Write-Info 'Ya existe una regla global activa: se usa esa.'
    }
    Wait-Presenter 'ejecutar la inspeccion'

    Write-Step 'Inspeccion manual (la misma que corre el scheduler a las 02:00)'
    $start = Get-UtcStamp
    $null = Invoke-Api POST '/maintenance/inspections' $token
    Invoke-Sql @"
SELECT o.vehicle_plate AS placa, o.current_mileage AS km, o.reason AS motivo, o.status AS estado, t.name AS tecnico
FROM maintenance_order o LEFT JOIN technician t ON t.id = o.technician_id
WHERE o.origin = 'SCHEDULER' ORDER BY o.created_at DESC LIMIT 5;
"@
    Write-Info 'Solo los vehiculos sin una orden abierta generan orden nueva.'
    Show-VehicleRequests '' $start

    Start-Sleep -Seconds 6
    Write-Step 'Cola de MS Vehiculos: evento mantenimiento.preventivo.requerido'
    $null = Show-QueueMessages 'vehicles-maintenance.fifo'
    $null = Read-Queue 'notifications-maintenance.fifo' 1
}

function Invoke-Tecnico {
    Write-Title 'ACTO 5 · Alta de tecnico -> evento para crear su usuario en Cognito'
    $token = $env:FLEETOPS_ADMIN_TOKEN
    if (-not (Test-Token 'FLEETOPS_ADMIN_TOKEN' $token 'FLEET_ADMIN')) { throw 'Este acto necesita un ID token de administrador en $env:FLEETOPS_ADMIN_TOKEN' }
    $suffix = (Get-Random -Minimum 1000 -Maximum 9999)
    $created = Invoke-Api POST '/technicians' $token ([ordered]@{
        name         = "Ana Gomez $suffix"
        email        = "ana.gomez.$suffix@fleetops.test"
        phone_number = '3001234567'
    })
    Start-Sleep -Seconds 6
    Write-Step 'Cola del dueño del User Pool: recibe solo maintenance_technician_registered_event'
    $null = Show-QueueMessages 'identity-technicians.fifo'
    if ($created.id) {
        # Se desactiva para que la asignacion automatica siga entregando las ordenes al tecnico de la demo.
        Invoke-Sql "UPDATE technician SET is_active = false WHERE id = '$($created.id)';"
        Write-Info 'Tecnico nuevo desactivado en la base local para no alterar los demas actos.'
    }
}

function Invoke-Colas {
    Write-Title 'Estado de las colas'
    foreach ($q in $Queues.Keys) {
        $attrs = (Invoke-Aws sqs get-queue-attributes --queue-url "$QueueBase/$q" --attribute-names All --output json | ConvertFrom-Json).Attributes
        Write-Host ('   {0,-36} {1,-34} visibles={2,-3} en vuelo={3}' -f $q, $Queues[$q], $attrs.ApproximateNumberOfMessages, $attrs.ApproximateNumberOfMessagesNotVisible)
    }
}

# ------------------------------------------------------------------------------------------------
switch ($Acto) {
    'tokens' { Invoke-Tokens }
    'preparar' { Invoke-Preparar }
    'incidente' { Invoke-Incidente }
    'ciclo' { Invoke-Ciclo }
    'caida-sns' { Invoke-CaidaSns }
    'caida-vehiculos' { Invoke-CaidaVehiculos }
    'preventivo' { Invoke-Preventivo }
    'tecnico' { Invoke-Tecnico }
    'colas' { Invoke-Colas }
    'todo' {
        Invoke-Preparar; Wait-Presenter 'el acto 1'
        Invoke-Incidente; Wait-Presenter 'el acto 2'
        if ($env:FLEETOPS_TECH_TOKEN) { Invoke-Ciclo; Wait-Presenter 'el acto 3a' } else { Write-Bad 'Acto 2 omitido: falta FLEETOPS_TECH_TOKEN' }
        Invoke-CaidaSns; Wait-Presenter 'el acto 3b'
        Invoke-CaidaVehiculos
        if ($env:FLEETOPS_ADMIN_TOKEN) { Wait-Presenter 'el acto 4'; Invoke-Preventivo; Wait-Presenter 'el acto 5'; Invoke-Tecnico }
        Invoke-Colas
    }
}
