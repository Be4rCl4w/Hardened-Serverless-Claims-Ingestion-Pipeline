terraform {
  required_version = ">= 1.7.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.8"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = ">= 3.5.0"
    }
  }
}

provider "azuread" {}

provider "azurerm" {
  features {
    key_vault {
      purge_soft_delete_on_destroy = true
    }
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}

data "azurerm_client_config" "current" {}
data "azurerm_subscription" "primary" {}

locals {
  runner_subnet_cidr = "10.30.0.0/24"
  runner_pe_cidr     = "10.30.1.0/24"
  workload_cidr      = "10.20.0.0/16"
  workload_pe_cidr   = "10.20.2.0/24"

  rg_name     = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  rg_location = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
}

resource "azurerm_resource_group" "rg" {
  for_each = toset(["rg-tfstate", "rg-claims-pipeline-demo"])
  name     = each.value
  location = "Sweden Central"
}

# ---------- Pipeline identity ----------
resource "azurerm_role_definition" "enterprise_iac_role" {
  name        = "Enterprise IaC Deployment Role"
  scope       = data.azurerm_subscription.primary.id
  description = "Custom role for the CI/CD pipeline, excluding authorization actions."

  permissions {
    actions = [
      "Microsoft.Resources/deployments/*",
      "Microsoft.Resources/subscriptions/resourceGroups/*",
      "Microsoft.ManagedIdentity/*",
      "Microsoft.Compute/*",
      "Microsoft.Network/*",
      "Microsoft.Storage/*",
      "Microsoft.CognitiveServices/*",
      "Microsoft.EventGrid/*",
      "Microsoft.App/*",
      "Microsoft.KeyVault/*",
      "Microsoft.ContainerService/*",
      "Microsoft.ContainerRegistry/*",
      "Microsoft.Cache/*",
      "Microsoft.PolicyInsights/*",
      "Microsoft.Insights/*",
      "Microsoft.OperationalInsights/*"
    ]
    not_actions = [
      "Microsoft.Authorization/roleAssignments/*",
      "Microsoft.Authorization/roleDefinitions/*",
      "Microsoft.Authorization/locks/*"
    ]
  }

  assignable_scopes = [data.azurerm_subscription.primary.id]
}

resource "azuread_application" "github_deploy" {
  display_name = "gh-deploy"
}

resource "azuread_service_principal" "github_deploy" {
  client_id = azuread_application.github_deploy.client_id
}

resource "azuread_application_federated_identity_credential" "github_branch" {
  application_id = azuread_application.github_deploy.id
  display_name   = "github-prod-environment"
  description    = "Federated credential locked to the production environment."
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "repo:Be4rCl4w@121987346/Hardened-Serverless-Claims-Ingestion-Pipeline@1517780112:environment:production"
}

resource "azurerm_role_assignment" "contributor" {
  scope                            = data.azurerm_subscription.primary.id
  role_definition_name             = azurerm_role_definition.enterprise_iac_role.name
  principal_id                     = azuread_service_principal.github_deploy.object_id
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "delegated_cicd_assignment" {
  scope                            = data.azurerm_subscription.primary.id
  role_definition_name             = "Role Based Access Control Administrator"
  principal_id                     = azuread_service_principal.github_deploy.object_id
  skip_service_principal_aad_check = true
  condition_version                = "2.0"

  # This condition restricts the pipeline to assigning ONLY specific, 
  # pre-approved data and runtime roles to Service Principals. (Storage Blob Data Contributor, Key Vault Secrets User,Container Registry Repository Reader ,Cognitive Services User, Storage Queue Data Contributor, Storage Table Data Contributor,Storage Queue Data Message Sender,Storage Blob Data Reader)
  condition                        = <<EOF
(
  !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
  OR
  (
    @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {ba92f5b4-2d11-453d-a403-e96b0029c9fe, 4633458b-17de-408a-b874-0445c86b69e6, a97b65f3-24c7-4388-baec-2e87135dc908, 974c5e8b-45b9-4653-ba55-5f855dd0fb88, 0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3, 7f951dda-4ed3-4680-a7ca-43fe172d538d, b93aa761-3e63-49ed-ac28-beffa264f7ac, c6a89b2d-59bc-44d0-9896-0f6e12d7b80a,2a2b9908-6ea1-4ae2-8e65-a410df84e7d1}
    AND
    @Request[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}
  )
)
EOF
}

resource "azurerm_role_assignment" "data_contributor" {
  scope                = azurerm_resource_group.rg["rg-tfstate"].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.github_deploy.object_id
}

# ---------- Runner network ----------
resource "azurerm_virtual_network" "runner" {
  name                = "vnet-runner-dev"
  location            = local.rg_location
  resource_group_name = local.rg_name
  address_space       = ["10.30.0.0/16"]
}

resource "azurerm_subnet" "runner" {
  name                 = "snet-runner"
  resource_group_name  = local.rg_name
  virtual_network_name = azurerm_virtual_network.runner.name
  address_prefixes     = [local.runner_subnet_cidr]

  delegation {
    name = "aca-job-delegation"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "runner_pe" {
  name                              = "snet-runner-pe"
  resource_group_name               = local.rg_name
  virtual_network_name              = azurerm_virtual_network.runner.name
  address_prefixes                  = [local.runner_pe_cidr]
  private_endpoint_network_policies = "Enabled"
}

resource "azurerm_network_security_group" "github_runner" {
  name                = "Demo-github-runner-nsg"
  location            = local.rg_location
  resource_group_name = local.rg_name

  security_rule {
    name                       = "allow-own-subnet-in"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = local.runner_subnet_cidr
    destination_address_prefix = local.runner_subnet_cidr
  }

  security_rule {
    name                       = "allow-lb-in"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "deny-all-in"
    priority                   = 4096
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  # Into the workload VNet, only HTTPS to private endpoints
  security_rule {
    name                       = "allow-workload-pe-out"
    priority                   = 100
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = local.runner_subnet_cidr
    destination_address_prefixes = ["10.20.2.20", "10.20.2.21", "10.20.2.22"]
  }

  security_rule {
    name                       = "deny-workload-out"
    priority                   = 200
    direction                  = "Outbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = local.workload_cidr
  }
}

resource "azurerm_subnet_network_security_group_association" "github_runner" {
  subnet_id                 = azurerm_subnet.runner.id
  network_security_group_id = azurerm_network_security_group.github_runner.id
}

resource "azurerm_network_security_group" "runner_pe" {
  name                = "nsg-runner-pe"
  location            = local.rg_location
  resource_group_name = local.rg_name

  security_rule {
    name                       = "allow-runner-https-in"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = local.runner_subnet_cidr
    destination_address_prefix = local.runner_pe_cidr
  }

  security_rule {
    name                       = "deny-all-in"
    priority                   = 4096
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "runner_pe" {
  subnet_id                 = azurerm_subnet.runner_pe.id
  network_security_group_id = azurerm_network_security_group.runner_pe.id
}

# ---------- Terraform state ----------
resource "azurerm_storage_account" "tfstate" {
  name                            = "sttfstate1unique123"
  resource_group_name             = azurerm_resource_group.rg["rg-tfstate"].name
  location                        = azurerm_resource_group.rg["rg-tfstate"].location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  public_network_access           = "Disabled"
  allow_nested_items_to_be_public = false
  min_tls_version                 = "TLS1_2"

  blob_properties {
    versioning_enabled = true
  }
}

resource "azurerm_storage_container" "tfstate" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.tfstate.id
  container_access_type = "private"
}

# Shared blob zone: main.tf links the workload VNet to it
resource "azurerm_private_dns_zone" "blob" {
  name                = "privatelink.blob.core.windows.net"
  resource_group_name = local.rg_name
}

resource "azurerm_private_dns_zone_virtual_network_link" "blob" {
  name                = "blob-link-runner"
  private_dns_zone_id = azurerm_private_dns_zone.blob.id
  virtual_network_id  = azurerm_virtual_network.runner.id
}

resource "azurerm_private_endpoint" "tfstate" {
  name                = "pe-tfstate"
  location            = local.rg_location
  resource_group_name = local.rg_name
  subnet_id           = azurerm_subnet.runner_pe.id

  private_service_connection {
    name                           = "tfstate-blob"
    private_connection_resource_id = azurerm_storage_account.tfstate.id
    subresource_names              = ["blob"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "blob"
    private_dns_zone_ids = [azurerm_private_dns_zone.blob.id]
  }
}

# ---------- Logs, Key Vault, registry ----------
resource "azurerm_log_analytics_workspace" "claim" {
  name                = "law-claims-dev"
  location            = local.rg_location
  resource_group_name = local.rg_name
  sku                 = "PerGB2018"
  retention_in_days   = 30
}

resource "azurerm_key_vault" "claim" {
  name                          = "kv1-claimsdev"
  location                      = local.rg_location
  resource_group_name           = local.rg_name
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  public_network_access_enabled = true
  purge_protection_enabled      = false
  soft_delete_retention_days    = 7
}

resource "azurerm_role_assignment" "deployer_kv_officer" {
  scope                = azurerm_resource_group.rg["rg-claims-pipeline-demo"].id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id

  depends_on = [azurerm_key_vault.claim]
}

resource "azurerm_key_vault_secret" "github_pat_token" {
  name         = "github-pat-token"
  value        = var.github_pat_token
  key_vault_id = azurerm_key_vault.claim.id

  depends_on = [azurerm_role_assignment.deployer_kv_officer]
}

resource "azurerm_monitor_diagnostic_setting" "claim" {
  name                       = "diag-${azurerm_key_vault.claim.name}"
  target_resource_id         = azurerm_key_vault.claim.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.claim.id

  enabled_log {
    category = "AuditEvent"
  }
  enabled_metric {
    category = "AllMetrics"
  }
}

resource "azurerm_container_registry" "claim" {
  name                   = "acrclaimsdev"
  resource_group_name    = local.rg_name
  location               = local.rg_location
  sku                    = "Standard"
  admin_enabled          = false
  anonymous_pull_enabled = false
  role_assignment_mode   = "AbacRepositoryPermissions"
}

resource "azurerm_user_assigned_identity" "runner" {
  name                = "id-runner"
  location            = local.rg_location
  resource_group_name = local.rg_name
}

resource "azurerm_role_assignment" "acr_pull" {
  scope                = azurerm_container_registry.claim.id
  role_definition_name = "Container Registry Repository Reader"
  principal_id         = azurerm_user_assigned_identity.runner.principal_id
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'gh-runner')"
}

resource "azurerm_role_assignment" "acr_push" {
  scope                = azurerm_container_registry.claim.id
  role_definition_name = "Container Registry Repository Writer"
  principal_id         = data.azurerm_client_config.current.object_id
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'gh-runner')"
}

resource "azurerm_role_assignment" "acr_push_CICD" {
  scope                = azurerm_container_registry.claim.id
  role_definition_name = "Container Registry Repository Writer"
  principal_id         = azuread_service_principal.github_deploy.object_id
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'claims-ingestion-pipeline')"
}

resource "azurerm_role_assignment" "secret_user" {
  scope                = azurerm_key_vault.claim.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.runner.principal_id

  depends_on = [azurerm_key_vault_secret.github_pat_token]
}

resource "terraform_data" "build_image" {
  provisioner "local-exec" {
    command     = "az acr build --registry ${azurerm_container_registry.claim.name} --image gh-runner:v1.1.0 --source-acr-auth-id [caller] ."
    working_dir = "${path.module}/../runner"
  }

  depends_on = [azurerm_role_assignment.acr_push]
}

# ---------- Runner environment and job ----------
resource "azurerm_container_app_environment" "env" {
  name                           = "cae-${var.prefix}"
  location                       = local.rg_location
  resource_group_name            = local.rg_name
  logs_destination               = "log-analytics"
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.claim.id
  infrastructure_subnet_id       = azurerm_subnet.runner.id
  internal_load_balancer_enabled = false
  public_network_access          = "Disabled"

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }

  depends_on = [azurerm_subnet_network_security_group_association.github_runner]
}

resource "azurerm_container_app_job" "runner" {
  name                         = "caj-${var.prefix}"
  location                     = local.rg_location
  resource_group_name          = local.rg_name
  container_app_environment_id = azurerm_container_app_environment.env.id
  workload_profile_name        = "Consumption"
  replica_timeout_in_seconds   = 1800
  replica_retry_limit          = 0

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.runner.id]
  }

  registry {
    server   = azurerm_container_registry.claim.login_server
    identity = azurerm_user_assigned_identity.runner.id
  }

  secret {
    name                = "github-pat-token"
    identity            = azurerm_user_assigned_identity.runner.id
    key_vault_secret_id = azurerm_key_vault_secret.github_pat_token.versionless_id
  }

  event_trigger_config {
    parallelism              = 1
    replica_completion_count = 1

    scale {
      min_executions              = 0
      max_executions              = var.max_runners
      polling_interval_in_seconds = 10

      rules {
        name             = "github-runner"
        custom_rule_type = "github-runner"
        identity_id      = azurerm_user_assigned_identity.runner.id

        metadata = {
          githubAPIURL              = "https://api.github.com"
          owner                     = var.github_owner
          runnerScope               = var.github_runner_scope
          repos                     = var.github_repo
          labels                    = var.runner_labels
          targetWorkflowQueueLength = "1"
          enableEtags               = "true"
        }

        authentication {
          secret_name       = "github-pat-token"
          trigger_parameter = "personalAccessToken"
        }
      }
    }
  }

  template {
    container {
      name   = "runner"
      image  = "${azurerm_container_registry.claim.login_server}/gh-runner:v1.1.0"
      cpu    = 1
      memory = "2Gi"

      env {
        name  = "GITHUB_OWNER"
        value = var.github_owner
      }
      env {
        name  = "GITHUB_REPO"
        value = var.github_repo
      }
      env {
        name  = "RUNNER_SCOPE"
        value = var.github_runner_scope
      }
      env {
        name  = "RUNNER_LABELS"
        value = var.runner_labels
      }
      env {
        name  = "GH_URL"
        value = var.gh_url
      }
      env {
        name  = "REGISTRATION_TOKEN_API_URL"
        value = var.reg_token_url
      }
      env {
        name        = "GITHUB_PAT_TOKEN"
        secret_name = "github-pat-token"
      }
    }
  }

  lifecycle {
    ignore_changes = [template[0].container[0].image]
  }

  depends_on = [
    azurerm_role_assignment.acr_pull,
    azurerm_role_assignment.secret_user,
    terraform_data.build_image,
  ]
}