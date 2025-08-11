output "api_endpoint" {
  value       = aws_apigatewayv2_api.http.api_endpoint
  description = "Base URL of the HTTP API"
}

output "chat_url" {
  value       = "${aws_apigatewayv2_api.http.api_endpoint}/chat"
  description = "POST endpoint for chat"
}

output "s3_bucket_name" {
  value = aws_s3_bucket.kb.bucket
}

output "dynamodb_table_name" {
  value = aws_dynamodb_table.inquiries.name
}

output "lambda_function_name" {
  value = aws_lambda_function.pyrag.function_name
}
