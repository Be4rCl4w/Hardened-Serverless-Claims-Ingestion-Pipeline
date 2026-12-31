terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.8"
    }

    azuread = {
      source = "hashicorp/azuread"
      version = ">=3.5.0"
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
  resource_groups = [
    "rg-tfstate",
    "rg-claims-pipeline-demo"
  ]
}

resource "azurerm_resource_group" "rg" {
  for_each = toset(local.resource_groups)
  name     = each.value
  location = "Sweden Central"
}

resource "azurerm_role_definition" "enterprise_iac_role" {
  name        = "Enterprise IaC Deployment Role"
  scope       = data.azurerm_subscription.primary.id
  description = "Least-privilege custom role for Terraform/CI/CD pipelines to provision core infrastructure, excluding authorization and role assignment capabilities."

  # Actions allowed across core resource providers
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
      "Microsoft.App/jobs/write",
      "Microsoft.PolicyInsights/*",
      "Microsoft.Insights/*",
      "Microsoft.OperationalInsights/*"
    ]
    not_actions = [
      "Microsoft.Authorization/roleAssignments/*",
      "Microsoft.Authorization/roleDefinitions/*",
      "Microsoft.Authorization/locks/*"
    ]
    data_actions     = []
    not_data_actions = []
  }

  assignable_scopes = [
    data.azurerm_subscription.primary.id
  ]
}

resource "azuread_application" "github_deploy" {
  display_name = "gh-deploy"
}

resource "azuread_service_principal" "github_deploy" {
  client_id = azuread_application.github_deploy.client_id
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

  condition_version = "2.0"

  # This condition restricts the pipeline to assigning ONLY specific, 
  # pre-approved data and runtime roles to Service Principals. (Storage Blob Data Contributor, Key Vault Secrets User, AcrPull,Container Registry Repository Reader ,Cognitive Services User, Storage Queue Data Contributor, Storage Table Data Contributor,Storage Queue Data Message Sender,)
  condition = <<EOF
(
  !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
  OR
  (
    @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {ba92f5b4-2d11-453d-a403-e96b0029c9fe, 4633458b-17de-408a-b874-0445c86b69e6, a97b65f3-24c7-4388-baec-2e87135dc908, 974c5e8b-45b9-4653-ba55-5f855dd0fb88, 0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3, b93aa761-3e63-49ed-ac28-beffa264f7ac,c6a89b2d-59bc-44d0-9896-0f6e12d7b80a}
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

resource "azurerm_role_assignment" "deployer_kv_officer" {
  scope                = azurerm_resource_group.rg["rg-claims-pipeline-demo"].id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id

  depends_on = [azurerm_key_vault.claim]
}

resource "azurerm_user_assigned_identity" "runner" {
  name                = "id-runner"
  location            = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
}

resource "azurerm_role_assignment" "acr_pull" {
  scope                = azurerm_container_registry.claim.id
  role_definition_name = "Container Registry Repository Reader"
  principal_id         = azurerm_user_assigned_identity.runner.principal_id
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'gh-runner')"

  depends_on = [azurerm_container_registry.claim]
}

resource "azurerm_role_assignment" "acr_push" {
  scope                = azurerm_container_registry.claim.id
  role_definition_name = "Container Registry Repository Writer"
  principal_id         = data.azurerm_client_config.current.object_id
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'gh-runner')"

  depends_on = [azurerm_container_registry.claim]
}

resource "azurerm_role_assignment" "acr_push_CICD" {
  scope                = azurerm_container_registry.claim.id
  role_definition_name = "Container Registry Repository Writer"
  principal_id         = azuread_service_principal.github_deploy.object_id
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'claims-ingestion-pipeline')"

  depends_on = [azurerm_container_registry.claim]
}

resource "azurerm_role_assignment" "secret_user" {
  scope                = azurerm_key_vault.claim.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.runner.principal_id

  depends_on = [azurerm_key_vault.claim, azurerm_key_vault_secret.github_pat_token]
}


resource "azuread_application_federated_identity_credential" "github_branch" {
  application_id = azuread_application.github_deploy.id
  display_name   = "github-prod-environment"
  description    = "Federated credential for GitHub Actions locked to the production environment."
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "repo:Be4rCl4w@121987346/Hardened-Serverless-Claims-Ingestion-Pipeline@1517780112:environment:production"
}

resource "azurerm_log_analytics_workspace" "claim" {
  name                = "law-claims-dev"
  location            = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  sku                 = "PerGB2018"
  retention_in_days   = 30
}

resource "azurerm_storage_account" "tfstate" {
  name                = "sttfstate1unique123"
  resource_group_name = azurerm_resource_group.rg["rg-tfstate"].name
  location            = azurerm_resource_group.rg["rg-tfstate"].location

  account_tier             = "Standard"
  account_replication_type = "LRS"
  shared_access_key_enabled = false
  default_to_oauth_authentication = true
  public_network_access = "Disabled"

  allow_nested_items_to_be_public = false
  min_tls_version                  = "TLS1_2"

  blob_properties {
    versioning_enabled = true
  }
}

resource "azurerm_storage_container" "tfstate" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.tfstate.id
  container_access_type = "private"
}

resource "azurerm_virtual_network" "claims" {
  name                = "vnet-claims-dev"
  location            = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  address_space       = ["10.20.0.0/16"]
}

resource "azurerm_subnet" "aca_env" {
  name                 = "ACAjob-subnet"
  resource_group_name  = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  virtual_network_name = azurerm_virtual_network.claims.name
  address_prefixes     = ["10.20.6.0/24"]

  delegation {
    name = "aca-job-delegation"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_network_security_group" "github_runner" {
  name                = "Demo-github-runner-nsg"
  location            = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name


  security_rule {
    name                       = "github-runner-in-deny-all"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
    description                = "Explicit deny all inbound"
  }

  security_rule {
    name                       = "github-runner-outbound-allow"
    priority                   = 100
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
    description                = "Explicit allow all outbound"
  }
}

resource "azurerm_subnet_network_security_group_association" "github_runner" {
  subnet_id                 = azurerm_subnet.aca_env.id
  network_security_group_id = azurerm_network_security_group.github_runner.id
}

resource "azurerm_subnet" "private_endpoints" {
  name                 = "pe-subnet"
  resource_group_name  = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  virtual_network_name = azurerm_virtual_network.claims.name
  address_prefixes     = ["10.20.7.0/24"]
}

resource "azurerm_private_dns_zone" "blob" {
  name                = "privatelink.blob.core.windows.net"
  resource_group_name = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
}

resource "azurerm_private_dns_zone_virtual_network_link" "blob" {
  name                  = "blob-link"
  private_dns_zone_id = azurerm_private_dns_zone.blob.id
  virtual_network_id    = azurerm_virtual_network.claims.id
}

resource "azurerm_private_endpoint" "tfstate" {
  name                = "pe-tfstate"
  location            = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  subnet_id           = azurerm_subnet.private_endpoints.id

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

resource "azurerm_key_vault" "claim" {
  name                      = "kv1-claimsdev"
  location                  = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name       = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  tenant_id                 = data.azurerm_client_config.current.tenant_id
  sku_name                  = "standard"
  rbac_authorization_enabled  = true 
  public_network_access_enabled = true
  purge_protection_enabled      = false
  soft_delete_retention_days    = 7
}

# 3. GitHub PAT Secret
resource "azurerm_key_vault_secret" "github_pat_token" {
  name             = "github-pat-token"
  value            = var.github_pat_token
  key_vault_id     = azurerm_key_vault.claim.id

  #content_type = "application/x-pem-file"

  depends_on = [azurerm_key_vault.claim, azurerm_role_assignment.deployer_kv_officer]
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

# ---------- Registry + identity ----------
resource "azurerm_container_registry" "claim" {
  name                          = "acrclaimsdev"
  resource_group_name           = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  location                      = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  sku                           = "Standard"
  admin_enabled                 = false
  #public_network_access_enabled = false
  anonymous_pull_enabled        = false
  role_assignment_mode = "AbacRepositoryPermissions"
}


resource "terraform_data" "build_image" {
  provisioner "local-exec" {
    # Ensure your local execution context is authenticated via Azure CLI (az login) before running
    command = "az acr build --registry ${azurerm_container_registry.claim.name} --image gh-runner:v1.1.0 --source-acr-auth-id [caller] ."

    working_dir = "${path.module}/../"
  }

  depends_on = [azurerm_container_registry.claim]
}


# ---------- Container Apps environment (in your VNet) ----------
resource "azurerm_container_app_environment" "env" {
  name                       = "cae-${var.prefix}"
  location                   = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name        = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  logs_destination           = "log-analytics" 
  log_analytics_workspace_id = azurerm_log_analytics_workspace.claim.id
  infrastructure_subnet_id   = azurerm_subnet.aca_env.id
  internal_load_balancer_enabled = false
  public_network_access      = "Disabled"

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }
}

# ---------- The event-driven job ----------
resource "azurerm_container_app_job" "runner" {
  name                         = "caj-${var.prefix}"
  location                     = azurerm_resource_group.rg["rg-claims-pipeline-demo"].location
  resource_group_name          = azurerm_resource_group.rg["rg-claims-pipeline-demo"].name
  container_app_environment_id = azurerm_container_app_environment.env.id
  workload_profile_name        = "Consumption"

  replica_timeout_in_seconds = 1800  # max job runtime (incl. idle wait for a job)
  replica_retry_limit        = 0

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

        metadata = {
          githubAPIURL              = "https://api.github.com"
          owner                     = var.github_owner
          runnerScope               = var.github_runner_scope
          repos                     = var.github_repo   # ignored for org scope
          labels                    = var.runner_labels
          targetWorkflowQueueLength = "1"
          #applicationID             = var.github_app_id
          #installationID            = var.github_app_installation_id
          enableEtags               = "true"
        }

        authentication {
          secret_name       = "github-pat-token"
          trigger_parameter = "personalAccessToken"
        }
        identity_id = azurerm_user_assigned_identity.runner.id
      }
    }
  }

  template {
    container {
      name   = "runner"
      image  = "${azurerm_container_registry.claim.login_server}/gh-runner:v1.1.0"
      cpu    = "1"    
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
        name = "GH_URL"
        value = var.gh_url
      }
      env {
        name = "REGISTRATION_TOKEN_API_URL"
        value = var.reg_token_url
      }
      #env {
        #name  = "GITHUB_APP_ID"
        #value = var.github_app_id
      #}
      #env {
        #name  = "GITHUB_APP_INSTALLATION_ID"
        #value = var.github_app_installation_id
      #}
      env {
        name        = "GITHUB_PAT_TOKEN"
        secret_name = "github-pat-token"
      }
    }
  }
  lifecycle {
    ignore_changes = [
      template[0].container[0].image
    ]
  }

  depends_on = [
    azurerm_role_assignment.acr_pull,
    azurerm_key_vault_secret.github_pat_token,
    terraform_data.build_image
  ]
  
}

