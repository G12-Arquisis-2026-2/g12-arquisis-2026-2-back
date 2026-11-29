resource "aws_cloudwatch_log_group" "seller_saga" {
  name              = "/aws/vendedlogs/states/${local.prefix}-saga-vendedor"
  retention_in_days = 14
}

resource "aws_cloudwatch_log_group" "buyer_saga" {
  name              = "/aws/vendedlogs/states/${local.prefix}-saga-comprador"
  retention_in_days = 14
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
}

output "saga_seller_arn" {
  value = aws_sfn_state_machine.seller_saga.arn
}

output "saga_buyer_arn" {
  value = aws_sfn_state_machine.buyer_saga.arn
}
