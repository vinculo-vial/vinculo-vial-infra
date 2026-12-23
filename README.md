# vinculo-vial-infra

Infraestructura de Vínculo Vial en AWS, con Terraform.

> Proyecto de tesis (UADE) finalizado en diciembre de 2026. El repo queda como referencia: con los pasos de
> abajo se puede volver a desplegar todo en una cuenta nueva.

## Arquitectura

```mermaid
flowchart LR
    app["App Android"] -- "HTTPS" --> alb["Application Load Balancer<br/>subredes públicas"]
    subgraph privada["VPC · subredes privadas"]
        kong["Kong<br/>ECS Fargate"]
        svc["identity · vehicle · alert · notification<br/>audit · benefits · ia<br/>ECS Fargate + Cloud Map"]
        rds[("RDS PostgreSQL")]
        mq[("Amazon MQ<br/>RabbitMQ")]
        kong --> svc
        svc --> rds
        svc --> mq
    end
    alb --> kong
    svc --> s3[("S3<br/>evidencia y Audit")]
    svc --> sm["Secrets Manager"]
    svc --> ses["SES · SMTP"]
    ecr["ECR<br/>caché de Docker Hub"] -.-> svc
```

## Qué crea

| Pieza | Servicio de AWS |
|---|---|
| Red | VPC en dos zonas, subredes públicas (balanceador y NAT) y privadas (todo lo demás), endpoint de S3 |
| Entrada | Application Load Balancer → Kong (único punto público) |
| Servicios | ECS Fargate: gateway, identity, vehicle, alert, notification, audit, benefits, ia |
| Tareas únicas | core (topología de RabbitMQ y buckets), db-init (usuarios y bases), ops (túnel de administración) |
| Descubrimiento | Cloud Map: `<servicio>.<entorno>.vinculo-vial.internal` |
| Bases | RDS PostgreSQL: una instancia, una base y un usuario por servicio |
| Broker | Amazon MQ for RabbitMQ (AMQPS, puerto 5671) |
| Email | SES por SMTP (reemplaza a Mailpit) |
| Imágenes | ECR como caché de Docker Hub (las sigue publicando CI) |
| Secretos | Secrets Manager |
| Permisos | Un rol IAM por servicio (reemplaza a los usuarios IAM con claves del `.env`) |
| Logs | CloudWatch Logs, `/ecs/vinculo-vial-<entorno>/<servicio>` |

La configuración no secreta de cada servicio está en `config/<servicio>.env` (salió del `.env.example` de su repo).
Los buckets de evidencia y de Audit los sigue creando Core: Object Lock solo se habilita al crear el bucket.

## Requisitos (una vez)

```powershell
winget install Hashicorp.Terraform        # 1.10 o superior
winget install Amazon.AWSCLI
winget install Amazon.SessionManagerPlugin  # solo para el túnel de administración
aws configure                              # credenciales de administrador de la cuenta
```

Además, un access token de Docker Hub de solo lectura (Account settings → Personal access tokens).

## Claves de producción

Generá claves nuevas; no reuses las de desarrollo:

- Identity: `genkeys` (JWT y HPKE de Identity).
- Vehicle: el par HPKE de Vehicle y el de IA.
- Audit: `audit-keygen`. La privada queda fuera de línea, como en desarrollo.

Las **públicas** van en `envs/prod.tfvars`. Las **privadas** van a un archivo por servicio, fuera del repo
(por ejemplo `D:\vv-prod\vehicle.env.prod`), con el mismo formato que el `.env` local. Cada servicio
necesita:

| Servicio | Claves |
|---|---|
| identity | `IDENTITY_HPKE_PRIVATE_KEY`, `AES_KEY`, `HMAC_SECRET`, `EMAIL_CODE_HMAC_KEY`, `JWT_PRIVATE_KEY` |
| vehicle | `VEHICLE_HPKE_PRIVATE_KEY`, `PAT_AES_KEY`, `PAT_HMAC_SECRET`, `ALERT_DEDUP_HMAC_KEY` |
| benefits | `BENEFITS_CODE_AES_KEY`, `BENEFITS_CODE_HMAC_KEY` |
| ia | `IA_HPKE_PRIVATE_KEY` |
| gateway | `APP_ATTESTATION_PSK` |

Archivos: las credenciales de Firebase (notification) y, con `attestation_source = "google"`, el service
account de Play Integrity (gateway).

Contraseñas de bases, del broker, del SMTP, `INTERNAL_SERVICE_TOKEN` y `ADMIN_API_KEY` las genera Terraform.

## Despliegue inicial

Todo desde la raíz del repo, en PowerShell.

**1. Bucket del state** (una vez por cuenta):

```powershell
cd bootstrap
terraform init
terraform apply -var "bucket_name=vinculo-vial-tfstate-<sufijo>"
cd ..
```

Poné ese nombre en `envs/prod.backend.hcl`.

**2. Variables:** copiá `envs/prod.tfvars.example` a `envs/prod.tfvars` y completalo.

**3. Infraestructura, con los servicios apagados** (tarda unos 20 minutos por RDS y Amazon MQ):

```powershell
$env:TF_VAR_dockerhub_token = "<token de Docker Hub>"
terraform init -backend-config="envs/prod.backend.hcl"
terraform apply -var-file="envs/prod.tfvars" -var "start_services=false"
```

SES le manda un email de verificación al remitente: abrí el enlace.

**4. Secretos de aplicación:**

```powershell
foreach ($s in "identity", "vehicle", "benefits", "ia", "gateway") {
  .\scripts\cargar-secretos.ps1 -Servicio $s -EnvFile "D:\vv-prod\$s.env.prod"
}
.\scripts\cargar-secretos.ps1 -Archivo firebase-credentials -Ruta D:\vv-prod\firebase-credentials.json.prod
.\scripts\cargar-secretos.ps1 -Archivo google-service-account -Ruta D:\vv-prod\google-service-account.json.prod
```

**5. Bases y topología:**

```powershell
.\scripts\ejecutar-tarea.ps1 -Tarea db-init
.\scripts\ejecutar-tarea.ps1 -Tarea core
```

**6. Encender los servicios:**

```powershell
terraform apply -var-file="envs/prod.tfvars"
```

Estado y logs:

```powershell
aws ecs describe-services --cluster vinculo-vial-prod `
  --services gateway identity vehicle alert notification audit benefits ia `
  --query "services[].[serviceName,runningCount,desiredCount]" --output table
aws logs tail /ecs/vinculo-vial-prod/alert --follow
```

## HTTPS y la app

Sin `certificate_arn`, el balanceador solo escucha HTTP, y Android bloquea el tráfico sin cifrar.

1. Pedí un certificado en ACM para `api.<tu-dominio>`, con validación por DNS.
2. Poné su ARN en `certificate_arn` y aplicá.
3. Creá un CNAME de `api.<tu-dominio>` a `terraform output alb_dns_name`.
4. En la app: URL base `https://api.<tu-dominio>` y las claves públicas de producción.

## Operación

**Nueva versión de un servicio:** cambiá su tag en `image_tags` y corré `terraform apply -var-file="envs/prod.tfvars"`.
ECS reemplaza las tareas sin cortar el servicio y vuelve atrás solo si las nuevas no arrancan. Si cambió la
topología de colas, corré antes `.\scripts\ejecutar-tarea.ps1 -Tarea core`.

**Puertos de administración (US-17):** no salen a internet.

```powershell
.\scripts\tunel-admin.ps1 -Servicio alert     # http://127.0.0.1:8083 → alert:8082
$key = (terraform output -json admin_api_keys | Out-String | ConvertFrom-Json).alert
curl.exe -H "X-Admin-Api-Key: $key" http://127.0.0.1:8083/...
```

**SES:** una cuenta nueva arranca en modo sandbox y solo envía a direcciones verificadas. Para enviar a
cualquier usuario, pedí acceso de producción en la consola de SES.

## Hibernar y despertar

Para no gastar el crédito del plan Free cuando no se usa el entorno. Desde la raíz del repo:

```powershell
.\scripts\hibernar.ps1     # muestra el plan, pide confirmación y detiene RDS
.\scripts\despertar.ps1    # sin confirmaciones: vuelve a dejar todo andando
```

| Al hibernar | Qué |
|---|---|
| Se conserva | RDS con sus datos (detenida), secretos, ALB (el CNAME no cambia), certificado, SES, el resto de la red, logs y buckets |
| Se destruye | El broker de Amazon MQ (con los mensajes que tenga en cola), el NAT gateway y su IP elástica (al despertar la IP de salida es otra) |
| Se apaga | Los servicios de ECS quedan en 0 tareas: la API no responde |

| Estado | Costo aproximado |
|---|---|
| Hibernado | US$ 1,30 por día |
| Encendido | US$ 11–12 por día |

- AWS enciende sola una RDS que lleva 7 días detenida. Volvé a correr `hibernar.ps1`: solo la detiene.
- `envs/prod.tfvars` no define `hibernate`. Con el stack hibernado, cualquier `terraform apply` manual tiene
  que llevar `-var="hibernate=true"`; sin eso, vuelve a crear el broker y el NAT y enciende los servicios.
- `despertar.ps1` es para un stack hibernado. Con el stack encendido deja los servicios en 0 mientras corre.

## Bajar todo

Poné `deletion_protection = false` en el tfvars, aplicá y corré `terraform destroy`.
Los buckets que creó Core no se borran (Object Lock); los secretos quedan 7 días recuperables.

### Borrar todo con el script

`scripts/destruir-todo.ps1` hace el destroy y borra también lo que vive fuera de Terraform: los buckets
`vinculo-vial-*` (con versiones y Object Lock), los repos `docker-hub/*` de ECR, el certificado de ACM, las
identidades de SES y, al final, el bucket del state. Funciona con el stack hibernado o despierto.

```powershell
.\scripts\destruir-todo.ps1                          # simulacro: solo lecturas, muestra qué borraría
.\scripts\destruir-todo.ps1 -Confirmar               # borra todo, menos las identidades de SES
.\scripts\destruir-todo.ps1 -Confirmar -IncluirSES   # borra también las identidades de SES
```

- **Es irreversible.** Corré primero el simulacro y revisalo. No hay confirmación adicional: `-Confirmar` borra.
- Si Terraform deja algo (cluster, RDS, broker, ALB, NAT, secretos o log groups), el script lo informa y corta antes de tocar los buckets y el del state. Se puede volver a correr.
- Los objetos con retención COMPLIANCE o legal hold no se pueden borrar: el script informa el bucket y cuántos quedan, y sigue con el próximo.
- Al terminar imprime un resumen y los pendientes manuales: borrar en Namecheap el CNAME `api` y el de validación de ACM, y desactivar y borrar las access keys de IAM.
