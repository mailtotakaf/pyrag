variable "region" {
  type        = string
  description = "AWS region"
  default     = "ap-northeast-1"
}

variable "project_name" {
  type        = string
  description = "Prefix for resource names"
  default     = "pyrag"
}

variable "allow_origins" {
  type        = string
  description = "Comma-separated list for CORS (e.g., https://example.com,https://app.example.com)"
  default     = "*"
}

variable "kb_key" {
  type        = string
  description = "S3 object key for knowledge base JSON"
  default     = "kb.json"
}

variable "lambda_memory" {
  type        = number
  default     = 512
  description = "Lambda memory size (MB)"
}

variable "lambda_timeout" {
  type        = number
  default     = 10
  description = "Lambda timeout seconds"
}
