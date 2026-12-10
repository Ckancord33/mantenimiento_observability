# Demo de eventos · Microservicio de Mantenimiento

Guion para mostrar, en vivo y con evidencia independiente del propio servicio, que Mantenimiento
recibe y emite eventos y se integra con los demás microservicios.

| Evidencia | Dónde se ve | Qué prueba |
|---|---|---|
| Colas SQS de cada consumidor | Salida de `demo.ps1` | El JSON exacto que recibe Vehículos, Notificaciones y Cognito, filtrado por `event_type` |
| Registro de peticiones del mock de Vehículos | `http://localhost:8089/__admin/requests` y Grafana | Las llamadas HTTP que hizo Mantenimiento (`GET` placa, `PUT` bloqueo con `maintenance_id`) |
| Tabla `outbox_message` | Salida de `demo.ps1` | Transactional Outbox: `PENDING` → `SENT`, reintentos y error registrado |
| Dashboard *FleetOps · Mantenimiento* | `http://localhost:13000`, fila **Eventos e integración** | Mensajes por minuto entre servicios, flujo de eventos, salud y Circuit Breaker |

## Topología local (LocalStack)

```
MS Incidentes ──SNS── fleetops-incident-events ──SQS── fleetops-maintenance-incidents ──▶ Mantenimiento
                                                            └─ 3 fallos ─▶ fleetops-maintenance-incidents-dlq

Mantenimiento ──SNS FIFO── fleetops-maintenance-events.fifo
                  ├─ maintenance_completed_event, preventivo.requerido ─▶ vehicles-maintenance.fifo
                  ├─ maintenance_technician_assigned_event             ─▶ notifications-maintenance.fifo
                  └─ maintenance_technician_registered_event           ─▶ identity-technicians.fifo

Mantenimiento ──HTTP (Circuit Breaker)──▶ MS Vehículos (WireMock: ABC123, XYZ789, PRV001)
```

## Preparación (una vez, antes de la clase)

Desde `mantenimiento_observability`, en PowerShell:

```powershell
docker compose down                                            # apaga el Prometheus/Grafana de producción (mismos puertos)
docker compose -f docker-compose.local.yml up -d --build       # 2-4 min la primera vez
.\demo\demo.ps1 -Acto tokens                                   # contraseñas de tech1 y admin1 (los tokens duran 1 h)
.\demo\demo.ps1 -Acto preparar                                 # verifica todo y deja base y colas limpias
```

Si PowerShell bloquea el script: `Set-ExecutionPolicy -Scope Process Bypass`.

`preparar` debe mostrar `db`, `vehicles` y `diskSpace` en UP y los dos tokens vigentes. Si el token del
técnico trae `custom:technician_id`, ese técnico se crea en la base local; si no, se usa
`DEV_FALLBACK_TECHNICIAN_ID` (ya configurado en el compose local).

## Durante la presentación

Pantalla dividida: terminal a la izquierda, Grafana a la derecha (fila **Eventos e integración**,
refresco de 10 s). Cada acto se corre por separado:

| Acto | Comando | Token | Qué se ve |
|---|---|---|---|
| 1 | `.\demo\demo.ps1 -Acto incidente` | — | Incidente por SNS/SQS → orden correctiva → `PUT` a Vehículos → evento a Notificaciones. Duplicado e incidente menor ignorados |
| 2 | `.\demo\demo.ps1 -Acto ciclo` | técnico | `EN_PROCESO` → avance con costo → `COMPLETADO` → outbox `PENDING` → `SENT` → evento en la cola de Vehículos con el mismo `incident_id` del acto 1 |
| 3a | `.\demo\demo.ps1 -Acto caida-sns` | — | Se borra el topic: el evento queda `PENDING` con el error, se restaura SNS y se entrega solo |
| 3b | `.\demo\demo.ps1 -Acto caida-vehiculos` | — | Vehículos apagado: la orden se crea igual, el bloqueo queda como `VEHICLE_CALL` y se reintenta por HTTP al volver |
| 4 | `.\demo\demo.ps1 -Acto preventivo` | admin | Regla global + inspección → orden preventiva de PRV001 → evento `preventivo.requerido` a Vehículos |
| 5 | `.\demo\demo.ps1 -Acto tecnico` | admin | Alta de técnico → evento para crear su usuario en Cognito |
| — | `.\demo\demo.ps1 -Acto colas` | — | Mensajes en cada cola, incluida la DLQ |

`-Acto todo` corre todo en orden con pausas. `$env:DEMO_SIN_PAUSAS = '1'` quita las pausas.

En Grafana, *Explore → Loki* también sirve para seguir un evento concreto:

```logql
{service="maintenance"} |= "<id de la orden o del incidente>"
{service="vehicles-mock"} |~ "PUT /vehicles"
```

## Si algo falla

| Síntoma | Causa y solución |
|---|---|
| `HTTP 401` en el acto 2, 4 o 5 | Token vencido: `.\demo\demo.ps1 -Acto tokens` |
| `HTTP 422 TECHNICIAN_NOT_ASSIGNED` | La orden es de otro técnico: corre `-Acto preparar` y luego `-Acto incidente` de nuevo |
| `HTTP 403 TECHNICIAN_IDENTITY_MISSING` | El token es un access token o el técnico no tiene identidad: usa el ID token (el acto `tokens` ya lo hace) |
| Paneles de eventos vacíos | El rango de tiempo de Grafana es anterior a la demo, o Loki tarda unos segundos: refresca |
| Un mensaje del outbox queda `FAILED` | La caída duró más de 3 intentos (unos 35 s); el script lo reprocesa solo |
| Empezar de cero | `docker compose -f docker-compose.local.yml down -v` y volver a levantar |

Al terminar: `docker compose -f docker-compose.local.yml down` y, si se quiere, `docker compose up -d`
para volver al monitoreo del EC2.
