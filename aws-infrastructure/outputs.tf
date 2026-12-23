output "dr_capstone_aurora_cluster_identifier" {
  description = "DR Capstone aurora cluster identifier"
  value       = module.database[*].dr_capstone_aurora_cluster_identifier
}

output "rds_proxy_role_arn" {
  description = "RDS Proxy IAM role"
  value       = module.database[*].rds_proxy_role_arn
}

output "ecs_invoke_alb_infras_role_arn" {
  description = "ECS assume role on ALB infrastructure"
  value       = module.share[*].ecs_invoke_alb_infras_role_arn
}

output "bastion_host_ssm_role_arn" {
  description = "ARN of bastion role"
  value       = module.share[*].bastion_host_ssm_role_arn
}

output "bastion_host_ssm_role_name" {
  description = "Name of bastion role"
  value       = module.share[*].bastion_host_ssm_role_name
}

output "bastion_instance_profile_name" {
  description = "Bastion instance profile name"
  value       = module.share[*].bastion_instance_profile_name
}

output "driver_blue_green_hook_ecs_assume_role_id" {
  description = "ID of ecs assume role on driver blue green hook function"
  value       = module.share[*].driver_blue_green_hook_ecs_assume_role_id
}

output "driver_blue_green_hook_execution_role_arn" {
  description = "ARN of driver blue green hook execution role"
  value       = module.share[*].driver_blue_green_hook_execution_role_arn
}

output "driver_blue_green_hook_ecs_assume_role_arn" {
  description = "ARN of the Driver blue green hook ecs assume role"
  value       = module.share[*].driver_blue_green_hook_ecs_assume_role_arn
}

output "cognito_jwt_edge_auth_execution_role_arn" {
  description = "ARN of jwt authenticate lambda@edge execution role"
  value       = one(module.share[*].cognito_jwt_edge_auth_execution_role_arn)
}

output "capstone_ecs_task_execution_role_arn" {
  description = "ECS task execution role's ARN"
  value       = module.share[*].capstone_ecs_task_execution_role_arn
}

output "capstone_ecs_task_role_arn" {
  description = "ECS task role's ARN"
  value       = module.share[*].capstone_ecs_task_role_arn
}

output "cognito_jwt_edge_auth_function_qualified_arn" {
  description = "Specific published version ARN of jwt authenticate lambda edge"
  value       = module.edge_authenticate_function[*].cognito_jwt_edge_auth_function_qualified_arn
}

output "capstone_alb_dns" {
  description = "Capstone application load balancer DNS name"
  value       = module.alb.capstone_alb_dns
}