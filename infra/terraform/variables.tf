variable "wallet_url" {
  description = "Base URL de la API de la wallet (incluye /v1)."
  type        = string
}

variable "city_id" {
  description = "Código de la ciudad que publica los mensajes de la saga."
  type        = string
}

variable "rabbitmq_exchange" {
  description = "Sin uso desde la E3 (avisar publica por el outbox de Rails). Se mantiene para no romper tfvars existentes."
  type        = string
  default     = "energy.x"
}

variable "rails_internal_url" {
  description = "URL privada de Rails para reservar/compensar; no debe apuntar al dominio público."
  type        = string
  default     = ""
}

variable "saga_reservation_enabled" {
  description = "Habilita el endpoint interno y la conectividad VPC para reservar/compensar."
  type        = bool
  default     = false
}

variable "saga_reservation_subnet_ids" {
  description = "Subnets privadas con ruta al EC2 y salida a Secrets Manager para reservar/compensar."
  type        = list(string)
  default     = []
}

variable "saga_reservation_security_group_ids" {
  description = "Security Groups de las Lambdas reservar/compensar."
  type        = list(string)
  default     = []
}

variable "rails_security_group_id" {
  description = "Security Group del EC2 Rails; se agrega ingress TCP/8080 desde los SG de saga."
  type        = string
  default     = ""
}

variable "saga_reservation_route_table_ids" {
  description = "Tablas de rutas de las subnets de la saga, para el endpoint gateway de DynamoDB (Lambda avisar)."
  type        = list(string)
  default     = []
}
