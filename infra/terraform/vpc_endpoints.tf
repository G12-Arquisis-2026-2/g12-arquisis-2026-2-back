# Salida privada de las Lambdas de la saga que corren en la VPC (reservar, compensar y avisar).
# No hay NAT: Secrets Manager va por un endpoint de interfaz y DynamoDB por uno de gateway (gratis).
# Solo existen con saga_reservation_enabled = true, para que con la reserva apagada no se cobre nada.
#
# Costo: el endpoint de interfaz cobra por hora en cada subnet (una por zona). Con una sola subnet
# son ~USD 7,3 al mes más el tráfico; entra en el presupuesto "serverless" (Amazon Virtual Private Cloud).

data "aws_subnet" "saga_reservation" {
  count = var.saga_reservation_enabled ? 1 : 0
  id    = var.saga_reservation_subnet_ids[0]
}

locals {
  saga_vpc_id = var.saga_reservation_enabled ? data.aws_subnet.saga_reservation[0].vpc_id : null
}

resource "aws_security_group" "secretsmanager_endpoint" {
  count       = var.saga_reservation_enabled ? 1 : 0
  name        = "${local.prefix}-secretsmanager-endpoint"
  description = "Endpoint de Secrets Manager: 443 solo desde las Lambdas de la saga y el EC2 de Rails"
  vpc_id      = local.saga_vpc_id
}

# Con DNS privado, todo en la VPC (también el EC2) resuelve Secrets Manager hacia este endpoint:
# Rails lee ahí el secreto de reserva, así que su SG también entra.
resource "aws_vpc_security_group_ingress_rule" "secretsmanager_endpoint" {
  for_each = var.saga_reservation_enabled ? toset(concat(var.saga_reservation_security_group_ids, [var.rails_security_group_id])) : toset([])

  security_group_id            = aws_security_group.secretsmanager_endpoint[0].id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS a Secrets Manager desde ${each.value}"
}

resource "aws_vpc_endpoint" "secretsmanager" {
  count = var.saga_reservation_enabled ? 1 : 0

  vpc_id              = local.saga_vpc_id
  service_name        = "com.amazonaws.${local.region}.secretsmanager"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = var.saga_reservation_subnet_ids
  security_group_ids  = [aws_security_group.secretsmanager_endpoint[0].id]
  private_dns_enabled = true

  tags = {
    Name = "${local.prefix}-secretsmanager"
  }
}

# La Lambda avisar guarda su task token en DynamoDB desde la VPC.
resource "aws_vpc_endpoint" "dynamodb" {
  count = var.saga_reservation_enabled ? 1 : 0

  vpc_id            = local.saga_vpc_id
  service_name      = "com.amazonaws.${local.region}.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = var.saga_reservation_route_table_ids

  tags = {
    Name = "${local.prefix}-dynamodb"
  }
}
