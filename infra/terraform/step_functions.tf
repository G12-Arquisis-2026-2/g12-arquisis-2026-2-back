resource "aws_cloudwatch_log_group" "seller_saga" {
  name              = "/aws/vendedlogs/states/${local.prefix}-saga-vendedor"
  retention_in_days = 14
}

resource "aws_cloudwatch_log_group" "buyer_saga" {
  name              = "/aws/vendedlogs/states/${local.prefix}-saga-comprador"
  retention_in_days = 14
}

locals {
  saga_function_names = toset([
    for name, _handler in local.saga_lambda_handlers : "${local.prefix}-${name}"
  ])
  asl_function_names = toset([
    "energyshark-reservar",
    "energyshark-proponer",
    "energyshark-avisar",
    "energyshark-cancelar",
    "energyshark-compensar",
    "energyshark-reconciliar",
    "energyshark-verificar",
    "energyshark-revisar-plazo",
    "energyshark-aceptar",
  ])
}

resource "aws_sfn_state_machine" "seller_saga" {
  name       = "${local.prefix}-saga-vendedor"
  role_arn   = aws_iam_role.saga_sfn.arn
  type       = "STANDARD"
  definition = file("${path.module}/../step-functions/seller.asl.json")

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.seller_saga.arn}:*"
    include_execution_data = false
    level                  = "ERROR"
  }

  lifecycle {
    precondition {
      condition     = length(setsubtract(local.asl_function_names, local.saga_function_names)) == 0
      error_message = "Todas las Lambdas invocadas por las sagas deben existir en saga_lambda_handlers."
    }
  }
}

resource "aws_sfn_state_machine" "buyer_saga" {
  name       = "${local.prefix}-saga-comprador"
  role_arn   = aws_iam_role.saga_sfn.arn
  type       = "STANDARD"
  definition = file("${path.module}/../step-functions/buyer.asl.json")

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.buyer_saga.arn}:*"
    include_execution_data = false
    level                  = "ERROR"
  }

  lifecycle {
    precondition {
      condition     = length(setsubtract(local.asl_function_names, local.saga_function_names)) == 0
      error_message = "Todas las Lambdas invocadas por las sagas deben existir en saga_lambda_handlers."
    }
  }
}

output "saga_seller_arn" {
  value = aws_sfn_state_machine.seller_saga.arn
}

output "saga_buyer_arn" {
  value = aws_sfn_state_machine.buyer_saga.arn
}
