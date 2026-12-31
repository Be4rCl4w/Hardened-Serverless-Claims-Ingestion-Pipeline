# -----------------------------------------------------------------------------
# 1. Terraform and provider settings
# -----------------------------------------------------------------------------

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.8"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9.0"
    }
  }

  backend "azurerm" {
    resource_group_name  = "rg-tfstate"
    storage_account_name = "sttfstate1unique123"
    container_name       = "tfstate"
    key                  = "workload.tfstate"
    use_azuread_auth     = true
    use_oidc             = true
  }
}

provider "azurerm" {
  # 5.x registers no resource providers unless told to
  resource_providers_to_register = [
    "Microsoft.App",
    "Microsoft.CognitiveServices",
    "Microsoft.ContainerRegistry",
    "Microsoft.EventGrid",
    "Microsoft.Insights",
    "Microsoft.KeyVault",
    "Microsoft.ManagedIdentity",
    "Microsoft.Network",
    "Microsoft.OperationalInsights",
    "Microsoft.Storage",
  ]

  features {
    cognitive_account {
      purge_soft_delete_on_destroy = true
    }
  }

  storage_use_azuread = true
}

# -----------------------------------------------------------------------------
# 2. Variables and existing resources (created by bootstrap.tf)
# -----------------------------------------------------------------------------

variable "image" {
  type    = string
  default = "claims-ingestion-pipeline:v1.0.0"
}

data "azurerm_client_config" "current" {}

data "azurerm_resource_group" "claims" {
  name = "rg-claims-pipeline-demo"
}

data "azurerm_virtual_network" "claims" {
  name                = "vnet-claims-dev"
  resource_group_name = data.azurerm_resource_group.claims.name
}

data "azurerm_subnet" "job_subnet" {
  name                 = "ACAjob-subnet"
  virtual_network_name = data.azurerm_virtual_network.claims.name
  resource_group_name  = data.azurerm_resource_group.claims.name
}

data "azurerm_private_dns_zone" "blob" {
  name                = local.private_dns_zones["blob"]
  resource_group_name = data.azurerm_resource_group.claims.name
}

data "azurerm_container_registry" "claims" {
  name                = "acrclaimsdev"
  resource_group_name = data.azurerm_resource_group.claims.name
}

data "azurerm_log_analytics_workspace" "claims" {
  name                = "law-claims-dev"
  resource_group_name = data.azurerm_resource_group.claims.name
}

data "azurerm_key_vault" "claims" {
  name                = "kv1-claimsdev"
  resource_group_name = data.azurerm_resource_group.claims.name
}

# -----------------------------------------------------------------------------
# 3. Locals
# -----------------------------------------------------------------------------

locals {
  app_name             = "ca-claims-dev"
  runtime_principal_id = azurerm_user_assigned_identity.app.principal_id
  deployer_id          = data.azurerm_client_config.current.object_id

  # Must match hubName in src/host.json; lowercased to match queue naming
  task_hub = lower("ClaimsIngestionHub")

  durable_queues = concat(
    ["${local.task_hub}-workitems"],
    [for i in range(4) : "${local.task_hub}-control-0${i}"] # default: 4 partitions
  )

  private_dns_zones = {
    blob   = "privatelink.blob.core.windows.net"
    queue  = "privatelink.queue.core.windows.net"
    table  = "privatelink.table.core.windows.net"
    vault  = "privatelink.vaultcore.azure.net"
    cogsvc = "privatelink.cognitiveservices.azure.com"
  }

  private_endpoints = {
    kv         = { name = "kv", resource_id = data.azurerm_key_vault.claims.id, subresource = "vault", dns_zone = "vault" }
    doc_intel  = { name = "docintel", resource_id = azurerm_cognitive_account.doc_intel.id, subresource = "account", dns_zone = "cogsvc" }
    data_blob  = { name = "stdata-blob", resource_id = azurerm_storage_account.data.id, subresource = "blob", dns_zone = "blob" }
    host_blob  = { name = "sthost-blob", resource_id = azurerm_storage_account.host.id, subresource = "blob", dns_zone = "blob" }
    host_queue = { name = "sthost-queue", resource_id = azurerm_storage_account.host.id, subresource = "queue", dns_zone = "queue" }
    host_table = { name = "sthost-table", resource_id = azurerm_storage_account.host.id, subresource = "table", dns_zone = "table" }
  }

  role_assignments = {
    current_user_data_blob = { scope = azurerm_storage_account.data.id, role = "Storage Blob Data Contributor", principal_id = local.deployer_id }
    current_user_host_blob = { scope = azurerm_storage_account.host.id, role = "Storage Blob Data Contributor", principal_id = local.deployer_id }
    app_data_blob          = { scope = azurerm_storage_account.data.id, role = "Storage Blob Data Contributor", principal_id = local.runtime_principal_id }
    app_host_blob          = { scope = azurerm_storage_account.host.id, role = "Storage Blob Data Contributor", principal_id = local.runtime_principal_id }
    app_host_queue         = { scope = azurerm_storage_account.host.id, role = "Storage Queue Data Contributor", principal_id = local.runtime_principal_id }
    app_host_table         = { scope = azurerm_storage_account.host.id, role = "Storage Table Data Contributor", principal_id = local.runtime_principal_id }
    app_cogsvc             = { scope = azurerm_cognitive_account.doc_intel.id, role = "Cognitive Services User", principal_id = local.runtime_principal_id }
    app_kv_secrets         = { scope = data.azurerm_key_vault.claims.id, role = "Key Vault Secrets User", principal_id = local.runtime_principal_id }
  }

  app_env = {
    WEBSITE_SITE_NAME                     = local.app_name
    AzureWebJobsSecretStorageType         = "blob"
    APPLICATIONINSIGHTS_CONNECTION_STRING = azurerm_application_insights.claims.connection_string
    DATA_STORAGE_BLOB_ENDPOINT            = azurerm_storage_account.data.primary_blob_endpoint
    DOCUMENT_INTELLIGENCE_ENDPOINT        = azurerm_cognitive_account.doc_intel.endpoint
    KEY_VAULT_URI                         = data.azurerm_key_vault.claims.vault_uri
    QUARANTINE_CONTAINER                  = azurerm_storage_container.data["quarantine"].name
    CURATED_CONTAINER                     = azurerm_storage_container.data["curated"].name
    REJECTED_CONTAINER                    = azurerm_storage_container.data["rejected"].name
    AzureWebJobsStorage__accountName      = azurerm_storage_account.host.name
    AzureWebJobsStorage__credential       = "managedidentity"
    AzureWebJobsStorage__clientId         = azurerm_user_assigned_identity.app.client_id
    AzureWebJobsStorage__blobServiceUri   = azurerm_storage_account.host.primary_blob_endpoint
    AzureWebJobsStorage__queueServiceUri  = azurerm_storage_account.host.primary_queue_endpoint
    AzureWebJobsStorage__tableServiceUri  = azurerm_storage_account.host.primary_table_endpoint
    AZURE_CLIENT_ID                       = azurerm_user_assigned_identity.app.client_id
    CLAIMS_EVENTS_QUEUE_NAME              = azurerm_storage_queue.claims_events.name
  }
}

# -----------------------------------------------------------------------------
# 4. Subnets
# -----------------------------------------------------------------------------

resource "azurerm_subnet" "aca_env" {
  name                 = "snet-aca-env"
  resource_group_name  = data.azurerm_resource_group.claims.name
  virtual_network_name = data.azurerm_virtual_network.claims.name
  address_prefixes     = ["10.20.4.0/23"]

  delegation {
    name = "aca-environment-delegation"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "private_endpoints" {
  name                 = "snet-private-endpoints"
  resource_group_name  = data.azurerm_resource_group.claims.name
  virtual_network_name = data.azurerm_virtual_network.claims.name
  address_prefixes     = ["10.20.2.0/24"]
}

# -----------------------------------------------------------------------------
# 5. Network security: Container Apps subnet
# -----------------------------------------------------------------------------

resource "azurerm_network_security_group" "aca" {
  name                = "nsg-aca-claims-dev"
  location            = data.azurerm_resource_group.claims.location
  resource_group_name = data.azurerm_resource_group.claims.name
}

resource "azurerm_network_security_rule" "aca_allow_vnet_inbound" {
  name                        = "AllowVNetInbound"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = data.azurerm_resource_group.claims.name
  network_security_group_name = azurerm_network_security_group.aca.name
}

resource "azurerm_network_security_rule" "aca_allow_azure_lb_inbound" {
  name                        = "AllowAzureLoadBalancerInbound"
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.claims.name
  network_security_group_name = azurerm_network_security_group.aca.name
}

resource "azurerm_network_security_rule" "aca_allow_job_runner" {
  name                         = "AllowJobRunnerInbound"
  priority                     = 300
  direction                    = "Inbound"
  access                       = "Allow"
  protocol                     = "*"
  source_port_range            = "*"
  destination_port_range       = "*"
  source_address_prefixes      = data.azurerm_subnet.job_subnet.address_prefixes
  destination_address_prefixes = azurerm_subnet.aca_env.address_prefixes
  resource_group_name          = data.azurerm_resource_group.claims.name
  network_security_group_name  = azurerm_network_security_group.aca.name
}

resource "azurerm_network_security_rule" "aca_deny_internet_inbound" {
  name                        = "DenyAllInternetInbound"
  priority                    = 4096
  direction                   = "Inbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "Internet"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.claims.name
  network_security_group_name = azurerm_network_security_group.aca.name
}

resource "azurerm_network_security_rule" "aca_allow_pe_outbound" {
  name                         = "AllowPrivateEndpointsOutbound"
  priority                     = 100
  direction                    = "Outbound"
  access                       = "Allow"
  protocol                     = "Tcp"
  source_port_range            = "*"
  destination_port_range       = "443"
  source_address_prefixes      = azurerm_subnet.aca_env.address_prefixes
  destination_address_prefixes = azurerm_subnet.private_endpoints.address_prefixes
  resource_group_name          = data.azurerm_resource_group.claims.name
  network_security_group_name  = azurerm_network_security_group.aca.name
}

resource "azurerm_network_security_rule" "aca_allow_azure_cloud_outbound" {
  name                        = "AllowAzureCloudHttpsOutbound"
  priority                    = 110
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefixes     = azurerm_subnet.aca_env.address_prefixes
  destination_address_prefix  = "AzureCloud"
  resource_group_name         = data.azurerm_resource_group.claims.name
  network_security_group_name = azurerm_network_security_group.aca.name
}

resource "azurerm_subnet_network_security_group_association" "aca" {
  subnet_id                 = azurerm_subnet.aca_env.id
  network_security_group_id = azurerm_network_security_group.aca.id
}

# -----------------------------------------------------------------------------
# 6. Network security: private endpoint subnet
# -----------------------------------------------------------------------------

resource "azurerm_network_security_group" "pe" {
  name                = "nsg-pe-claims-dev"
  location            = data.azurerm_resource_group.claims.location
  resource_group_name = data.azurerm_resource_group.claims.name
}

resource "azurerm_network_security_rule" "pe_allow_aca_https_inbound" {
  name                         = "AllowAcaSubnetHttpsInbound"
  priority                     = 100
  direction                    = "Inbound"
  access                       = "Allow"
  protocol                     = "Tcp"
  source_port_range            = "*"
  destination_port_range       = "443"
  source_address_prefixes      = azurerm_subnet.aca_env.address_prefixes
  destination_address_prefixes = azurerm_subnet.private_endpoints.address_prefixes
  resource_group_name          = data.azurerm_resource_group.claims.name
  network_security_group_name  = azurerm_network_security_group.pe.name
}

resource "azurerm_network_security_rule" "pe_allow_vnet_https_inbound" {
  name                         = "AllowVNetHttpsInbound"
  priority                     = 110
  direction                    = "Inbound"
  access                       = "Allow"
  protocol                     = "Tcp"
  source_port_range            = "*"
  destination_port_range       = "443"
  source_address_prefix        = "VirtualNetwork"
  destination_address_prefixes = azurerm_subnet.private_endpoints.address_prefixes
  resource_group_name          = data.azurerm_resource_group.claims.name
  network_security_group_name  = azurerm_network_security_group.pe.name
}

resource "azurerm_network_security_rule" "pe_deny_all_inbound" {
  name                        = "DenyAllInbound"
  priority                    = 4096
  direction                   = "Inbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.claims.name
  network_security_group_name = azurerm_network_security_group.pe.name
}

resource "azurerm_subnet_network_security_group_association" "pe" {
  subnet_id                 = azurerm_subnet.private_endpoints.id
  network_security_group_id = azurerm_network_security_group.pe.id
}

# -----------------------------------------------------------------------------
# 7. Private DNS and endpoints (the blob zone and link belong to bootstrap.tf)
# -----------------------------------------------------------------------------

resource "azurerm_private_dns_zone" "claims" {
  for_each            = { for k, v in local.private_dns_zones : k => v if k != "blob" }
  name                = each.value
  resource_group_name = data.azurerm_resource_group.claims.name
}

resource "azurerm_private_dns_zone_virtual_network_link" "claims" {
  for_each            = azurerm_private_dns_zone.claims
  name                = "pdzlink-${each.key}-claims-dev"
  virtual_network_id  = data.azurerm_virtual_network.claims.id
  private_dns_zone_id = each.value.id
}

resource "azurerm_private_endpoint" "all" {
  for_each            = local.private_endpoints
  name                = "pe-${each.value.name}-claims-dev"
  location            = data.azurerm_resource_group.claims.location
  resource_group_name = data.azurerm_resource_group.claims.name
  subnet_id           = azurerm_subnet.private_endpoints.id

  private_service_connection {
    name                           = "psc-${each.value.name}-claims-dev"
    private_connection_resource_id = each.value.resource_id
    is_manual_connection           = false
    subresource_names              = [each.value.subresource]
  }

  private_dns_zone_group {
    name = "pdz-${each.value.name}"
    private_dns_zone_ids = [
      each.value.dns_zone == "blob"
      ? data.azurerm_private_dns_zone.blob.id
      : azurerm_private_dns_zone.claims[each.value.dns_zone].id
    ]
  }
}

# -----------------------------------------------------------------------------
# 8. Monitoring and Document Intelligence
# -----------------------------------------------------------------------------

resource "azurerm_application_insights" "claims" {
  name                = "appi-claims-dev"
  location            = data.azurerm_resource_group.claims.location
  resource_group_name = data.azurerm_resource_group.claims.name
  workspace_id        = data.azurerm_log_analytics_workspace.claims.id
  application_type    = "web"
}

resource "azurerm_monitor_diagnostic_setting" "acr" {
  name                       = "diag-acr-claims-dev"
  target_resource_id         = data.azurerm_container_registry.claims.id
  log_analytics_workspace_id = data.azurerm_log_analytics_workspace.claims.id

  enabled_log {
    category = "ContainerRegistryRepositoryEvents"
  }

  enabled_log {
    category = "ContainerRegistryLoginEvents"
  }
}

resource "azurerm_cognitive_account" "doc_intel" {
  name                          = "cogni-docintel-claims-dev"
  location                      = data.azurerm_resource_group.claims.location
  resource_group_name           = data.azurerm_resource_group.claims.name
  kind                          = "FormRecognizer"
  sku_name                      = "S0"
  custom_subdomain_name         = "docintel-claimsdeve"
  public_network_access_enabled = false
  local_auth_enabled            = false

  identity {
    type = "SystemAssigned"
  }
}

# -----------------------------------------------------------------------------
# 9. Storage
# -----------------------------------------------------------------------------

resource "azurerm_storage_account" "host" {
  name                            = "sthostclaimsdev"
  resource_group_name             = data.azurerm_resource_group.claims.name
  location                        = data.azurerm_resource_group.claims.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  public_network_access           = "Disabled"
  default_to_oauth_authentication = true
}

resource "azurerm_storage_account_network_rules" "host" {
  storage_account_id = azurerm_storage_account.host.id
  default_action     = "Deny"
  bypass             = ["AzureServices"]
}

resource "azurerm_storage_account" "data" {
  name                            = "stdataclaimsdev"
  resource_group_name             = data.azurerm_resource_group.claims.name
  location                        = data.azurerm_resource_group.claims.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  public_network_access           = "Disabled"
  default_to_oauth_authentication = true

  blob_properties {
    versioning_enabled = true
  }
}

resource "azurerm_storage_container" "data" {
  for_each              = toset(["quarantine", "curated", "rejected"])
  name                  = each.key
  storage_account_id    = azurerm_storage_account.data.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "webjobs_secrets" {
  name                  = "azure-webjobs-secrets"
  storage_account_id    = azurerm_storage_account.host.id
  container_access_type = "private"
}

resource "azurerm_storage_queue" "claims_events" {
  name               = "claims-blob-events"
  storage_account_id = azurerm_storage_account.host.id
}

resource "azurerm_storage_queue" "claims_events_dlq" {
  name               = "claims-blob-events-poison"
  storage_account_id = azurerm_storage_account.host.id
}

# -----------------------------------------------------------------------------
# 10. Identity and role assignments
# -----------------------------------------------------------------------------

resource "azurerm_user_assigned_identity" "app" {
  name                = "uami-acrpull-claims-dev"
  location            = data.azurerm_resource_group.claims.location
  resource_group_name = data.azurerm_resource_group.claims.name
}

resource "azurerm_role_assignment" "all" {
  for_each             = local.role_assignments
  scope                = each.value.scope
  role_definition_name = each.value.role
  principal_id         = each.value.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "claims_repo_pull" {
  scope                = data.azurerm_container_registry.claims.id
  role_definition_name = "Container Registry Repository Reader"
  principal_id         = azurerm_user_assigned_identity.app.principal_id
  principal_type       = "ServicePrincipal"
  condition_version    = "2.0"
  condition            = "(@Resource[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase 'claims-ingestion-pipeline')"
}

resource "azurerm_role_assignment" "eventgrid_queue_sender" {
  scope                = azurerm_storage_account.host.id
  role_definition_name = "Storage Queue Data Message Sender"
  principal_id         = azurerm_eventgrid_system_topic.data_storage.identity[0].principal_id
  principal_type       = "ServicePrincipal"

  depends_on = [ azurerm_eventgrid_system_topic.data_storage ]
}

resource "time_sleep" "rbac" {
  create_duration = "30s"

  depends_on = [
    azurerm_role_assignment.all,
    azurerm_role_assignment.claims_repo_pull,
  ]
}

# -----------------------------------------------------------------------------
# 11. Function host keys
# -----------------------------------------------------------------------------

resource "random_password" "eventgrid_extension_key" {
  length  = 40
  special = false
}

resource "random_password" "functions_master_key" {
  length  = 40
  special = false
}

resource "azurerm_storage_blob" "host_secrets" {
  name                 = "${local.app_name}/host.json"
  storage_container_id = azurerm_storage_container.webjobs_secrets.id
  type                 = "Block"
  content_type         = "application/json"

  source_content = jsonencode({
    masterKey = {
      name      = "master"
      value     = random_password.functions_master_key.result
      encrypted = false
    }
    functionKeys = []
    systemKeys = [{
      name      = "eventgrid_extension"
      value     = random_password.eventgrid_extension_key.result
      encrypted = false
    }]
    hostName   = local.app_name
    instanceId = "00000000000000000000000000000000"
  })

  depends_on = [time_sleep.rbac, azurerm_private_endpoint.all]
}

# -----------------------------------------------------------------------------
# 12. Container Apps
# -----------------------------------------------------------------------------

resource "azurerm_container_app_environment" "claims" {
  name                               = "cae-claims-dev"
  location                           = data.azurerm_resource_group.claims.location
  resource_group_name                = data.azurerm_resource_group.claims.name
  infrastructure_subnet_id           = azurerm_subnet.aca_env.id
  infrastructure_resource_group_name = "rg-claims-aca-infra-dev"
  logs_destination                   = "log-analytics"
  log_analytics_workspace_id         = data.azurerm_log_analytics_workspace.claims.id

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }

  depends_on = [azurerm_subnet_network_security_group_association.aca]
}

resource "azurerm_container_app" "claims" {
  name                         = local.app_name
  container_app_environment_id = azurerm_container_app_environment.claims.id
  resource_group_name          = data.azurerm_resource_group.claims.name
  revision_mode                = "Single"
  workload_profile_name        = "Consumption"

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.app.id]
  }

  registry {
    server   = data.azurerm_container_registry.claims.login_server
    identity = azurerm_user_assigned_identity.app.id
  }

  ingress {
    external_enabled = false
    target_port      = 80
    transport        = "http"

    traffic_weight {
      percentage      = 100
      latest_revision = true
    }
  }

  template {
    min_replicas                = 0
    max_replicas                = 5
    cooldown_period_in_seconds  = 180
    polling_interval_in_seconds = 15

    # Needed so Event Grid requests can wake the app from zero
    http_scale_rule {
      name                = "http-scaler"
      concurrent_requests = "10"
    }

    dynamic "custom_scale_rule" {
      for_each = toset(concat(local.durable_queues, [azurerm_storage_queue.claims_events.name]))
      content {
        name             = "q-${custom_scale_rule.key}"
        custom_rule_type = "azure-queue"
        identity_id      = azurerm_user_assigned_identity.app.id
        metadata = {
          accountName = azurerm_storage_account.host.name
          queueName   = custom_scale_rule.key
          queueLength = "5"
          cloud       = "AzurePublicCloud"
        }
      }
    }

    container {
      name   = "claims-ingestion"
      image  = "${data.azurerm_container_registry.claims.login_server}/${var.image}"
      cpu    = 0.5
      memory = "1Gi"

      dynamic "env" {
        for_each = local.app_env
        content {
          name  = env.key
          value = env.value
        }
      }
    }
  }

  depends_on = [
    time_sleep.rbac,
    azurerm_private_endpoint.all,
    azurerm_private_dns_zone_virtual_network_link.claims,
    azurerm_storage_blob.host_secrets,
  ]
}

# -----------------------------------------------------------------------------
# 13. Event Grid (.pdf uploads to quarantine)
# -----------------------------------------------------------------------------

resource "time_sleep" "app_warmup" {
  create_duration = "90s"
  depends_on      = [azurerm_container_app.claims]
}

resource "azurerm_eventgrid_system_topic" "data_storage" {
  name                = "egst-claims-dev"
  location            = data.azurerm_resource_group.claims.location
  resource_group_name = data.azurerm_resource_group.claims.name
  source_resource_id  = azurerm_storage_account.data.id
  topic_type          = "Microsoft.Storage.StorageAccounts"

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_eventgrid_system_topic_event_subscription" "quarantine_pdf_created" {
  name                 = "evsub-quarantine-pdf-claims-dev"
  system_topic         = azurerm_eventgrid_system_topic.data_storage.name
  resource_group_name  = data.azurerm_resource_group.claims.name
  included_event_types = ["Microsoft.Storage.BlobCreated"]

  subject_filter {
    subject_begins_with = "/blobServices/default/containers/${azurerm_storage_container.data["quarantine"].name}/"
    subject_ends_with   = ".pdf"
  }

  storage_queue_endpoint {
    storage_account_id = azurerm_storage_account.host.id
    queue_name         = azurerm_storage_queue.claims_events.name
  }

  retry_policy {
    max_delivery_attempts = 10
    event_time_to_live    = 1440
  }

  delivery_identity {
    type = "SystemAssigned"
  }

  depends_on = [
    azurerm_storage_queue.claims_events,
    azurerm_storage_container.data,
    azurerm_role_assignment.all,
    azurerm_role_assignment.claims_repo_pull,
    azurerm_role_assignment.eventgrid_queue_sender,
    azurerm_storage_account_network_rules.host,
  ]
}

# -----------------------------------------------------------------------------
# 14. Outputs
# -----------------------------------------------------------------------------

output "acr_login_server" {
  value = data.azurerm_container_registry.claims.login_server
}