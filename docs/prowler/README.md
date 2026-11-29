# Prowler: revisión de seguridad de la cuenta AWS (RNF03)

Cuenta: 624005845126 · Región: us-east-2 · Herramienta: Prowler CLI v5.53.0

### Cómo se corrió
Desde AWS CloudShell, limitado a la región del proyecto y a severidad media o superior:

```bash
pip install prowler
prowler aws -f us-east-2 --severity medium high critical -M html csv
```

### Resumen de los dos reportes

| Reporte | Fecha (UTC) | Resultados | Fallidos | Críticos | Altos | Medios | Archivo |
|---|---|---|---|---|---|---|---|
| Inicial | 27/11/2026 19:45 | 167 | 79 | 2 | 19 | 58 | `reporte-inicial.html` |
| Posterior | 29/11/2026 17:47 | 266 | 106 | 2 | 31 | 73 | `reporte-posterior.html` |

El número de fallidos sube porque entre los dos reportes se crearon los recursos nuevos de la E3 (roles de la saga, tabla de task tokens, secretos y el bucket de CloudTrail), y Prowler revisa cada uno. No son regresiones de lo que ya existía: los tres hallazgos reparados pasan de FAIL a PASS o quedan corregidos (ver tabla siguiente). Los hallazgos nuevos de esos recursos se revisaron y se dejan anotados más abajo.

### Hallazgos reparados

| # | Check | Severidad | Riesgo que cierra | Qué se hizo | Reporte inicial | Reporte posterior |
|---|---|---|---|---|---|---|
| 1 | `ec2_instance_account_imdsv2_enabled` | High | La cuenta no exigía IMDSv2 por defecto. Una instancia nueva podía quedar expuesta a que, mediante un SSRF en la aplicación, se roben las credenciales temporales de su rol desde el servicio de metadatos. | Se configuró IMDSv2 obligatorio y hop limit 2 como valor por defecto de la cuenta en us-east-2. La instancia del backend ya tenía IMDSv2 obligatorio; el hop limit 2 permite que los contenedores Docker sigan obteniendo credenciales del rol. | FAIL | PASS |
| 2 | `ecr_repository_image_no_secrets` | High | La imagen de `web` en ECR contenía respaldos del `.env` (`.env.bak-*`, `.env.save`) con credenciales de producción. Cualquiera con lectura sobre ECR o con una copia de la imagen podía obtenerlas. | Se movieron los respaldos fuera de la carpeta del build en el EC2, el `.dockerignore` pasó de excluir `.env` a excluir `.env*` (salvo `.env.example`), se reconstruyó y desplegó la imagen (commit `6d70b6b`) y se borraron de ECR todas las imágenes anteriores. Se verificó que el historial de git nunca contuvo un `.env` real. | FAIL | FAIL (falso positivo, ver nota) |
| 3 | `cloudtrail_multi_region_enabled` | High | No había un registro de auditoría de las acciones en la cuenta en todas las regiones. Ante un incidente no se podría saber quién hizo qué ni cuándo. | Se creó el registro de seguimiento `energyshark-trail`: multi-región, eventos de administración (lectura y escritura), validación de archivos de registro y almacenamiento en un bucket S3. | FAIL | PASS |

Nota sobre el hallazgo 2: este check busca patrones de texto que parecen credenciales dentro de todas las capas de la imagen. En los dos reportes marca archivos del sistema operativo y de la librería estándar de Ruby (por ejemplo `usr/local/lib/ruby/3.3.0/net/http.rb` o `usr/share/doc/libc6/copyright`), que contienen palabras como "password" en su código o documentación. Son falsos positivos y aparecen en cualquier imagen basada en `ruby:3.3-slim`, por eso el check sigue en FAIL. Prowler además indicó que no alcanzó a escanear parte de la imagen. El problema real, los respaldos del `.env` dentro de la imagen, se encontró al revisar el contenido a mano y se verificó corregido de la misma forma: en la imagen nueva `ls -la /rails/.env*` muestra solo `.env.example`.

### Hallazgos revisados y no reparados en esta entrega

| Check | Severidad | Por qué no se reparó ahora |
|---|---|---|
| `iam_root_hardware_mfa_enabled` | Critical | Exige una llave de MFA física, que el grupo no tiene. La cuenta root sí tiene MFA virtual. |
| `ec2_instance_port_ssh_exposed_to_internet` | Critical | Cerrar el puerto 22 sin una alternativa (Session Manager o IPs fijas) puede dejar sin acceso al grupo y al deploy. Se deja planificado. |
| `iam_user_mfa_enabled_console_access` (usuario `Correccion-E0`) | High | Es el usuario de los ayudantes para corregir; exigirle MFA les bloquearía el acceso. |
| `s3_account_level_public_access_blocks` | High | Hay que confirmar primero cómo CloudFront lee el bucket del frontend, para no dejar el sitio sin servir. |
| `iam_avoid_root_usage` | High | La cuenta es personal y root tiene MFA; para el grupo se crearon usuarios IAM con permisos mínimos (grupo `proyecto-arquisis`). Los escaneos se corrieron con root. |
| `iam_role_cross_service_confused_deputy_prevention` (roles `energyshark-saga-lambda` y `energyshark-saga-sfn`) | High | Recursos nuevos de la E3. Las políticas de confianza permiten que Lambda y Step Functions asuman el rol sin condicionar a nuestra cuenta (`aws:SourceAccount`). Se agregará esa condición en Terraform, empezando por el rol de Step Functions, una vez que las máquinas de estados estén funcionando, para no bloquear su puesta en marcha. |
| `secretsmanager_automatic_rotation_enabled` (`energyshark/wallet-api-key` y `energyshark/broker`) | High | La API key de la wallet y las credenciales del broker las entrega el curso; no se pueden regenerar desde nuestra cuenta, así que no hay una rotación automática que configurar. |
| `secretsmanager_has_restrictive_resource_policy` (los mismos dos secretos) | High | El acceso ya está limitado por IAM: solo el rol `energyshark-saga-lambda` puede leerlos. Una política de recurso adicional queda como mejora. |
| Otros hallazgos medios de los recursos nuevos (tabla de tokens, bucket de CloudTrail) | Medium | Se revisarán al cerrar la saga. |

### Evidencia
Carpeta `evidencia/`:

- `imdsv2-antes.png`: `get-instance-metadata-defaults` sin valores configurados a nivel de cuenta.
- `imdsv2-despues.png`: `HttpTokens: required` y `HttpPutResponseHopLimit: 2` a nivel de cuenta.
- `ecr-env-antes.png`: respaldos del `.env` dentro de la imagen de `web` que corría en producción.
- `ecr-env-despues.png`: solo `.env.example` dentro de la imagen nueva.
- `ecr-antes.png` y `ecr-despues.png`: imágenes del repositorio `energyshark-back-web` antes y después de borrar las anteriores al despliegue.
- `cloudtrail-despues.png`: registro `energyshark-trail` activo, multi-región y con validación de archivos (el "antes" es el FAIL en `reporte-inicial.html`).
