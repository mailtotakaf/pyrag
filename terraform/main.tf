terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.50"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.6"
    }
  }
}

provider "aws" {
  region = var.region
}

# -------------------------
# ネーミング & 共通
# -------------------------
locals {
  project = var.project_name
  tags = {
    Project = local.project
    Managed = "terraform"
  }
}

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  lower   = true
  number  = true
  special = false
}

# -------------------------
# S3: ナレッジ用バケット + 初期kb.json
# -------------------------
resource "aws_s3_bucket" "kb" {
  bucket        = "${local.project}-kb-${random_string.suffix.result}"
  force_destroy = true
  tags          = local.tags
}

# S3の推奨付随設定（所有権/パブリックブロック/バージョニングは任意）
resource "aws_s3_bucket_ownership_controls" "kb" {
  bucket = aws_s3_bucket.kb.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "kb" {
  bucket                  = aws_s3_bucket.kb.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# 初期ナレッジ（ローカルの kb.json をアップ）
resource "aws_s3_object" "kb" {
  bucket = aws_s3_bucket.kb.id
  key    = var.kb_key
  source = "${path.module}/kb.json"
  etag   = filemd5("${path.module}/kb.json")
  tags   = local.tags
}

# -------------------------
# DynamoDB: 問い合わせログ
# -------------------------
resource "aws_dynamodb_table" "inquiries" {
  name         = "${local.project}_Inquiries"
  billing_mode = "PAY_PER_REQUEST"

  hash_key = "id"

  attribute {
    name = "id"
    type = "S"
  }

  tags = local.tags
}

# -------------------------
# Lambda: パッケージング
# -------------------------
data "archive_file" "lambda_zip" {
  type        = "zip"
  source_dir  = "${path.module}/lambda_src"
  output_path = "${path.module}/lambda.zip"
}

# IAMロール
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda" {
  name               = "${local.project}-lambda-role-${random_string.suffix.result}"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
  tags               = local.tags
}

# CloudWatch Logs 標準ポリシー
resource "aws_iam_role_policy_attachment" "lambda_basic" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# S3 GetObject + DDB PutItem の最小権限
data "aws_iam_policy_document" "lambda_extra" {
  statement {
    sid     = "S3ReadKB"
    effect  = "Allow"
    actions = ["s3:GetObject", "s3:HeadObject"]
    resources = [
      "arn:aws:s3:::${aws_s3_bucket.kb.bucket}/${var.kb_key}"
    ]
  }

  statement {
    sid     = "DDBPutInquiry"
    effect  = "Allow"
    actions = ["dynamodb:PutItem"]
    resources = [aws_dynamodb_table.inquiries.arn]
  }

  statement {
    sid     = "BedrockInvoke"
    effect  = "Allow"
    actions = ["bedrock:InvokeModel"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "lambda_extra" {
  name   = "${local.project}-lambda-extra-${random_string.suffix.result}"
  policy = data.aws_iam_policy_document.lambda_extra.json
}

resource "aws_iam_role_policy_attachment" "lambda_extra" {
  role       = aws_iam_role.lambda.name
  policy_arn = aws_iam_policy.lambda_extra.arn
}

# Lambda 関数
resource "aws_lambda_function" "pyrag" {
  function_name = "${local.project}-chat"
  role          = aws_iam_role.lambda.arn
  filename      = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  runtime = "python3.12"
  handler = "handler.handler"
  memory_size = var.lambda_memory
  timeout     = var.lambda_timeout

  environment {
    variables = {
      DDB_TABLE     = aws_dynamodb_table.inquiries.name
      S3_BUCKET     = aws_s3_bucket.kb.bucket
      S3_KEY        = var.kb_key
      ALLOW_ORIGINS = var.allow_origins
      ENABLE_GENERATION = "1"
      BEDROCK_MODEL     = var.bedrock_model
    }
  }

  tags = local.tags
}

# -------------------------
# API Gateway HTTP API (v2)
# -------------------------
resource "aws_apigatewayv2_api" "http" {
  name          = "${local.project}-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_headers = ["content-type", "authorization"]
    allow_methods = ["POST", "OPTIONS"]
    allow_origins = split(",", var.allow_origins)
    max_age       = 3600
  }

  tags = local.tags
}

resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.http.id
  integration_type       = "AWS_PROXY"
  integration_method     = "POST"
  payload_format_version = "2.0"
  integration_uri        = aws_lambda_function.pyrag.invoke_arn
}

resource "aws_apigatewayv2_route" "chat_post" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "POST /chat"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

resource "aws_apigatewayv2_stage" "prod" {
  api_id      = aws_apigatewayv2_api.http.id
  name        = "$default"
  auto_deploy = true
  tags        = local.tags
}

# API → Lambda の実行権限
resource "aws_lambda_permission" "allow_apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.pyrag.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http.execution_arn}/*/*"
}

variable "bedrock_model" {
  type    = string
  default = "anthropic.claude-3-haiku-20240307"
}
