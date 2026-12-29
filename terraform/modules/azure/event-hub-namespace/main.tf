provider "azurerm" {
  features {}
}

locals {
  event_hub_name = "${var.unique_project_name}-e2e-event-hub-namespace"
}

data "azurerm_resource_group" "rg" {
  name = var.resource_group_name
}

resource "azurerm_eventhub_namespace" "ehub_namespace" {
  name                = local.event_hub_name
  location            = var.location
  resource_group_name = data.azurerm_resource_group.rg.name
  sku                 = var.event_hub_sku
  capacity            = var.event_hub_capacity

  tags = var.tags
}

resource "azurerm_role_assignment" "roles" {
  count                = length(var.event_hub_admin_identities)
  scope                = azurerm_eventhub_namespace.ehub_namespace.id
  role_definition_name = "Azure Event Hubs Data Owner"
  principal_id         = var.event_hub_admin_identities[count.index].principal_id
}

// The Data Owner role above only covers the data plane. Creating and deleting event hubs is a management operation, so the
// identity that runs the e2e tests also needs Contributor, limited to this namespace.
resource "azurerm_role_assignment" "contributors" {
  count                = length(var.event_hub_contributor_principal_ids)
  scope                = azurerm_eventhub_namespace.ehub_namespace.id
  role_definition_name = "Contributor"
  principal_id         = var.event_hub_contributor_principal_ids[count.index]
}
