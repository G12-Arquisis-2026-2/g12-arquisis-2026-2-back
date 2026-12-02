output "ec2_public_ip" {
  description = "IP elastica del backend (registro A de stream.<dominio>)."
  value       = aws_eip.backend.public_ip
}

output "api_gateway_url" {
  value = aws_apigatewayv2_api.backend.api_endpoint
}

output "cloudfront_domain" {
  value = aws_cloudfront_distribution.front.domain_name
}

output "front_bucket" {
  value = aws_s3_bucket.front.id
}

output "cloudfront_distribution_id" {
  value = aws_cloudfront_distribution.front.id
}

output "acm_validation_records" {
  description = "CNAME que hay que crear en Namecheap para validar los certificados."
  value = {
    for o in concat(
      tolist(aws_acm_certificate.api.domain_validation_options),
      tolist(aws_acm_certificate.app.domain_validation_options)
    ) : o.domain_name => { name = o.resource_record_name, type = o.resource_record_type, value = o.resource_record_value }
  }
}

output "dns_records_namecheap" {
  description = "Registros finales a crear en Namecheap."
  value = {
    "api.${var.domain}"    = "CNAME ${aws_apigatewayv2_domain_name.api.domain_name_configuration[0].target_domain_name}"
    "app.${var.domain}"    = "CNAME ${aws_cloudfront_distribution.front.domain_name}"
    "stream.${var.domain}" = "A ${aws_eip.backend.public_ip}"
  }
}
