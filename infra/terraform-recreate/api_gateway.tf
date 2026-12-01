# ---------- API Gateway HTTP con JWT de Auth0 ----------
resource "aws_apigatewayv2_api" "backend" {
  name          = "${local.prefix}-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = var.cors_allowed_origins
    allow_methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    allow_headers = ["authorization", "content-type"]
    max_age       = 3600
  }
}

resource "aws_apigatewayv2_authorizer" "auth0" {
  api_id           = aws_apigatewayv2_api.backend.id
  name             = "auth0-jwt"
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]

  jwt_configuration {
    issuer   = "https://${var.auth0_domain}/"
    audience = [var.auth0_audience]
  }
}

# Cada integracion agrega X-Origin-Verify: nginx rechaza (403) lo que no venga de API Gateway.
locals {
  backend_origin = "http://${aws_eip.backend.public_ip}"
  origin_header  = { "overwrite:header.X-Origin-Verify" = var.origin_verify_secret }
}

resource "aws_apigatewayv2_integration" "proxy" {
  api_id                 = aws_apigatewayv2_api.backend.id
  integration_type       = "HTTP_PROXY"
  integration_method     = "ANY"
  integration_uri        = "${local.backend_origin}/{proxy}"
  payload_format_version = "1.0"
  request_parameters     = local.origin_header
}

resource "aws_apigatewayv2_integration" "fixed" {
  for_each = {
    up      = { method = "GET", path = "/up" }
    healthz = { method = "GET", path = "/healthz" }
    webhook = { method = "POST", path = "/events/newrelic-webhook" }
  }

  api_id                 = aws_apigatewayv2_api.backend.id
  integration_type       = "HTTP_PROXY"
  integration_method     = each.value.method
  integration_uri        = "${local.backend_origin}${each.value.path}"
  payload_format_version = "1.0"
  request_parameters     = local.origin_header
}

# Todo lo demas exige JWT.
resource "aws_apigatewayv2_route" "proxy" {
  api_id             = aws_apigatewayv2_api.backend.id
  route_key          = "ANY /{proxy+}"
  target             = "integrations/${aws_apigatewayv2_integration.proxy.id}"
  authorization_type = "JWT"
  authorizer_id      = aws_apigatewayv2_authorizer.auth0.id
}

# Rutas publicas: health checks y el webhook de New Relic (Rails lo valida con X-Webhook-Secret).
resource "aws_apigatewayv2_route" "fixed" {
  for_each = {
    up      = "GET /up"
    healthz = "GET /healthz"
    webhook = "POST /events/newrelic-webhook"
  }

  api_id             = aws_apigatewayv2_api.backend.id
  route_key          = each.value
  target             = "integrations/${aws_apigatewayv2_integration.fixed[each.key].id}"
  authorization_type = "NONE"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.backend.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_burst_limit = 50
    throttling_rate_limit  = 20
  }
}

# ---------- Dominio propio api.<dominio> ----------
resource "aws_acm_certificate" "api" {
  domain_name       = "api.${var.domain}"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

# El DNS esta en Namecheap: crear a mano los CNAME de validacion (output acm_validation_records)
# y esperar a que el certificado quede ISSUED antes de crear el dominio.
resource "aws_acm_certificate_validation" "api" {
  certificate_arn = aws_acm_certificate.api.arn
}

resource "aws_apigatewayv2_domain_name" "api" {
  domain_name = "api.${var.domain}"

  domain_name_configuration {
    certificate_arn = aws_acm_certificate_validation.api.certificate_arn
    endpoint_type   = "REGIONAL"
    security_policy = "TLS_1_2"
  }
}

resource "aws_apigatewayv2_api_mapping" "api" {
  api_id      = aws_apigatewayv2_api.backend.id
  domain_name = aws_apigatewayv2_domain_name.api.id
  stage       = aws_apigatewayv2_stage.default.id
}
