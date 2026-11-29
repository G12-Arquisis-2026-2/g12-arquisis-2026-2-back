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
