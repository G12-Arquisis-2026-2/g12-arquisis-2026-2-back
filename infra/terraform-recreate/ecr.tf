resource "aws_ecr_repository" "app" {
  for_each = toset(["energyshark-back-web", "energyshark-back-connector"])

  name                 = each.key
  image_tag_mutability = "MUTABLE" # el compose de produccion usa :latest

  image_scanning_configuration {
    scan_on_push = true
  }
}

# Guarda solo las ultimas imagenes (antes se acumulaban imagenes viejas con el .env adentro).
resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Conservar las 10 imagenes mas recientes"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}
