variable "wallet_url" {
  description = "Base URL de la API de la wallet (incluye /v1)."
  type        = string
}

variable "city_id" {
  description = "Código de la ciudad que publica los mensajes de la saga."
  type        = string
  default     = "TK3"
}

variable "rabbitmq_exchange" {
  description = "Exchange AMQP para mensajes dirigidos a otras ciudades."
  type        = string
  default     = "energy.x"
}

variable "rails_internal_url" {
  description = "URL privada de Rails para las Lambdas de reserva/compensación; no debe apuntar al origen público."
  type        = string
  default     = ""
}

variable "saga_reservation_enabled" {
  description = "Habilita las operaciones Rails de reserva/compensación desde las Lambdas."
  type        = bool
  default     = false
}

variable "saga_reservation_subnet_ids" {
  description = "Subnets privadas con ruta a Rails y salida a Secrets Manager para reservar/compensar."
  type        = list(string)
  default     = []
}

variable "saga_reservation_security_group_ids" {
  description = "Security Groups de las Lambdas reservar/compensar; deben permitir salida al endpoint Rails."
  type        = list(string)
  default     = []
}

variable "rails_security_group_id" {
  description = "Security Group de EC2 Rails al que se agregará ingress TCP/8080 desde los SG de saga."
  type        = string
  default     = ""
}
