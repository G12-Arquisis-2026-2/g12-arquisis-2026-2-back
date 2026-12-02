variable "region" {
  description = "Región principal del proyecto."
  type        = string
  default     = "us-east-2"
}

variable "domain" {
  description = "Dominio raíz (el DNS está en Namecheap, fuera de AWS)."
  type        = string
  default     = "sofiaguerrero.me"
}

variable "instance_type" {
  description = "Tipo de la EC2. Con t3.micro el connector se quedaba sin memoria (incidente 26/11)."
  type        = string
  default     = "t3.small"
}

variable "ssh_key_name" {
  description = "Nombre de un key pair existente en la cuenta para entrar por SSH. El .pem nunca va al repo."
  type        = string
}

variable "admin_cidr" {
  description = "Rango IP que puede entrar por SSH (por ejemplo, la IP de quien administra, x.x.x.x/32). Hallazgo de Prowler: no dejarlo en 0.0.0.0/0."
  type        = string
}

variable "front_bucket_name" {
  description = "Nombre del bucket del front (los nombres de S3 son únicos en todo AWS)."
  type        = string
}

variable "auth0_domain" {
  description = "Dominio del tenant de Auth0 (emisor de los JWT)."
  type        = string
  default     = "dev-cfhf068ydtxcw2cl.us.auth0.com"
}

variable "auth0_audience" {
  description = "Audience de la API en Auth0."
  type        = string
  default     = "https://api.sofiaguerrero.me"
}

variable "cors_allowed_origins" {
  description = "Orígenes que el API Gateway acepta por CORS."
  type        = list(string)
  default     = ["https://app.sofiaguerrero.me", "http://localhost:5173"]
}

variable "origin_verify_secret" {
  description = "Valor del header X-Origin-Verify que API Gateway agrega a cada request y nginx exige. Pasarlo con TF_VAR_origin_verify_secret, nunca en un .tfvars versionado. Queda en el state: usar un backend remoto cifrado y con acceso restringido."
  type        = string
  sensitive   = true
}
