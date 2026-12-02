# Recrear la infraestructura en una cuenta limpia

Esta carpeta describe la infraestructura que ya existía antes de la E3: la EC2 del backend, ECR, API Gateway con Auth0, el front en S3 con CloudFront y CloudTrail. Sirve para levantarla desde cero en otra cuenta de AWS.

**No se aplica en la cuenta actual.** Ahí estos recursos ya existen y se crearon a mano. El enunciado pide describirlos y poder recrearlos, no importarlos.

Lo nuevo de la E3 (sagas, Lambdas, tabla de tokens, secretos, rol de New Relic y budget) sí está desplegado desde código, en `../terraform`.

## Qué crea

| Archivo | Recursos |
|---|---|
| `ec2.tf` | Security group (80 y 443 abiertos, 22 solo para `admin_cidr`), rol `energyshark-ec2-ecr` con lectura de ECR, EC2 Ubuntu 24.04 `t3.small` con IMDSv2 obligatorio (hop limit 2) y disco gp3 cifrado, e IP elástica. |
| `ecr.tf` | Repos `energyshark-back-web` y `energyshark-back-connector`, con escaneo al subir y política que conserva solo las 10 últimas imágenes. |
| `api_gateway.tf` | HTTP API, authorizer JWT de Auth0, `ANY /{proxy+}` con JWT, rutas públicas `GET /up`, `GET /healthz` y `POST /events/newrelic-webhook` (Rails valida `X-Webhook-Secret`), header `X-Origin-Verify` en todas las integraciones, CORS, throttling y el dominio `api.<dominio>`. |
| `frontend.tf` | Bucket privado y cifrado, CloudFront con OAC, certificado en us-east-1, `app.<dominio>` y respuestas SPA (403/404 → `index.html`). |
| `cloudtrail.tf` | Trail multirregión con validación de archivos y su bucket privado. |

## Orden para recrear

1. **Variables:**
   ```bash
   export TF_VAR_origin_verify_secret="$(openssl rand -hex 32)"   # no se versiona
   cat > terraform.tfvars <<VARS
   ssh_key_name      = "<key pair existente>"
   admin_cidr        = "<tu IP>/32"
   front_bucket_name = "<nombre único>"
   VARS
   ```
2. **Infra base:** en esta carpeta, `terraform init` y `terraform apply`. El apply se queda esperando la validación de los certificados: crea en Namecheap los CNAME del output `acm_validation_records`.
3. **DNS:** crea los registros del output `dns_records_namecheap`, que son `api` → API Gateway, `app` → CloudFront y `stream` → IP de la EC2.
4. **Lo nuevo de la E3:** `cd ../terraform && terraform apply -var wallet_url=... -var city_id=...`. Agrega los permisos de la saga al rol `energyshark-ec2-ecr` creado en el paso 2. Después carga los valores de los secretos con `aws secretsmanager put-secret-value` y `read -s`, nunca en un `.tf`.
5. **EC2** (por SSH):
   - nginx: copiar `../nginx/api.conf` y `../nginx/stream.conf` a `/etc/nginx/conf.d/`, y crear `/etc/nginx/snippets/origin-verify.conf` con el mismo valor de `TF_VAR_origin_verify_secret`. Ese archivo no se versiona.
   - TLS del stream: `sudo certbot certonly --nginx -d stream.<dominio>`.
   - Backend: clonar el repo y crear `.env` desde `.env.example`, con los ARN de los outputs de `../terraform`. Después, `docker compose -f docker-compose.prod.yml up -d`.
6. **Imágenes:** build y push de web y connector a los repos de ECR.
7. **Front:** `npm run build` con `.env.production` (`VITE_API_BASE_URL` y `VITE_SSE_BASE_URL`), luego `aws s3 sync dist/ s3://<bucket> --delete` y una invalidación de CloudFront.

## Decisiones

- **SSE fuera de API Gateway:** API Gateway HTTP no deja pasar streams y `EventSource` no puede mandar el header de JWT. Por eso el feed va por `stream.<dominio>` directo a nginx, que expone solo `/events/stream`. Se autentica con un ticket de un solo uso que se pide por la API con JWT.
- **`X-Origin-Verify`:** la EC2 tiene el puerto 80 abierto, y nginx rechaza con 403 cualquier request que no traiga el header que agrega API Gateway. Así nadie puede saltarse el JWT llamando directo a la IP.
- **El secreto de origen queda en el state:** forma parte de la configuración de la integración de API Gateway. Por eso el state tiene que ir en un backend remoto cifrado y con acceso restringido.
- **Mejoras respecto de la cuenta actual:**
  - SSH restringido a `admin_cidr`. En la cuenta actual sigue abierto, como hallazgo pendiente de Prowler.
  - Bucket del front privado con OAC.
  - Disco cifrado.

## Validar sin crear nada

```bash
export TF_DATA_DIR=/tmp/tf-recreate   # distinto del de ../terraform
terraform init -backend=false
terraform validate
terraform fmt -check
```
