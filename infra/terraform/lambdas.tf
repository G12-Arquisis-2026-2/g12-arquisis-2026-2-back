locals {
  saga_lambda_handlers = {
    reservar      = "reservar"
    proponer      = "proponer"
    avisar        = "avisar"
    cancelar      = "cancelar"
    compensar     = "compensar"
    reconciliar   = "reconciliar"
    verificar     = "verificar"
    revisar-plazo = "revisar_plazo"
    aceptar       = "aceptar"
  }
  saga_lambda_package = "${path.module}/../lambdas/saga/dist/saga.zip"
  # Llaman al endpoint interno de Rails (8080): corren en la VPC cuando la reserva está habilitada.
  saga_vpc_lambdas = ["reservar", "compensar", "avisar"]
}

resource "aws_lambda_function" "saga_task" {
  for_each = local.saga_lambda_handlers

  function_name    = "${local.prefix}-${each.key}"
  description      = "Tarea ${each.key} de las sagas AD7"
  filename         = local.saga_lambda_package
  source_code_hash = filebase64sha256(local.saga_lambda_package)
  role             = aws_iam_role.saga_lambda.arn
  handler          = "handler.${each.value}"
  runtime          = "ruby3.3"
  architectures    = ["x86_64"]
  memory_size      = 256
  timeout          = contains(["reservar", "compensar"], each.key) ? 25 : 900

  environment {
    variables = {
      WALLET_URL                 = var.wallet_url
      WALLET_API_KEY_SECRET_ID   = aws_secretsmanager_secret.wallet_api_key.arn
      SAGA_RESERVATION_SECRET_ID = aws_secretsmanager_secret.saga_reservation.arn
      RAILS_INTERNAL_URL         = var.rails_internal_url
      SAGA_RESERVATION_ENABLED   = tostring(var.saga_reservation_enabled)
      TASK_TOKENS_TABLE          = aws_dynamodb_table.task_tokens.name
      TASK_TOKEN_TTL_SECONDS     = "3600"
      CITY_ID                    = var.city_id
    }
  }

  dynamic "vpc_config" {
    for_each = var.saga_reservation_enabled && contains(local.saga_vpc_lambdas, each.key) ? [true] : []

    content {
      subnet_ids         = var.saga_reservation_subnet_ids
      security_group_ids = var.saga_reservation_security_group_ids
    }
  }

  lifecycle {
    precondition {
      condition = !var.saga_reservation_enabled || (
        trimspace(var.rails_internal_url) != "" &&
        length(var.saga_reservation_subnet_ids) > 0 &&
        length(var.saga_reservation_security_group_ids) > 0 &&
        length(var.saga_reservation_route_table_ids) > 0 &&
        trimspace(var.rails_security_group_id) != ""
      )
      error_message = "Para habilitar reservas, configura URL privada, subnets, tablas de rutas, SG de Lambda y SG de Rails."
    }
  }

  depends_on = [
    aws_iam_role_policy.saga_lambda,
    aws_iam_role_policy_attachment.saga_lambda_logs,
    aws_iam_role_policy_attachment.saga_lambda_vpc,
    aws_vpc_security_group_ingress_rule.saga_reservation,
    aws_vpc_endpoint.secretsmanager,
    aws_vpc_endpoint.dynamodb,
    aws_cloudwatch_log_group.saga_lambda,
  ]
}

resource "aws_iam_role_policy_attachment" "saga_lambda_vpc" {
  count      = var.saga_reservation_enabled ? 1 : 0
  role       = aws_iam_role.saga_lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_vpc_security_group_ingress_rule" "saga_reservation" {
  for_each = (var.saga_reservation_enabled && trimspace(var.rails_security_group_id) != "" ? toset(var.saga_reservation_security_group_ids) : toset([]))

  security_group_id            = var.rails_security_group_id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  description                  = "Saga Lambda privada a endpoint interno Rails"
}

resource "aws_cloudwatch_log_group" "saga_lambda" {
  for_each = local.saga_lambda_handlers

  name              = "/aws/lambda/${local.prefix}-${each.key}"
  retention_in_days = 14
}
