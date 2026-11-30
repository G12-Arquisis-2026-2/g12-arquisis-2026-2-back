locals {
  saga_lambda_handlers = {
    reservar        = "reservar"
    proponer        = "proponer"
    avisar          = "avisar"
    cancelar        = "cancelar"
    compensar       = "compensar"
    reconciliar     = "reconciliar"
    verificar       = "verificar"
    revisar-plazo   = "revisar_plazo"
    aceptar         = "aceptar"
  }
  saga_lambda_package = "${path.module}/../lambdas/saga/dist/saga.zip"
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
  timeout          = 900

  environment {
    variables = {
      WALLET_URL                 = var.wallet_url
      WALLET_API_KEY_SECRET_ID   = aws_secretsmanager_secret.wallet_api_key.arn
      BROKER_SECRET_ID           = aws_secretsmanager_secret.broker.arn
      TASK_TOKENS_TABLE          = aws_dynamodb_table.task_tokens.name
      TASK_TOKEN_TTL_SECONDS     = "3600"
      CITY_ID                    = var.city_id
      RABBITMQ_EXCHANGE          = var.rabbitmq_exchange
    }
  }

  depends_on = [
    aws_iam_role_policy.saga_lambda,
    aws_iam_role_policy_attachment.saga_lambda_logs,
    aws_cloudwatch_log_group.saga_lambda,
  ]
}

resource "aws_cloudwatch_log_group" "saga_lambda" {
  for_each = local.saga_lambda_handlers

  name              = "/aws/lambda/${local.prefix}-${each.key}"
  retention_in_days = 14
}
