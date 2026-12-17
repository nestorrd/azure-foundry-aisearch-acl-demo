// =============================================================================
// Demo RAG con Microsoft Foundry + Azure AI Search sobre Blob Storage
//   - Foundry (AIServices) + proyecto + modelos (chat + embeddings)
//   - Azure AI Search (índice vectorial + semántico sobre Blob Storage)
//   - Storage Account (fuente de datos: documentos técnicos en Blob)
//   - Application Insights (trazas de los agentes)
//   - RBAC se configura por separado en modules/rbac.bicep
// Ámbito: suscripción (crea el grupo de recursos)
// =============================================================================
targetScope = 'subscription'

@minLength(3)
@maxLength(12)
@description('Short environment name used for the resource group (rg-<name>) and to generate unique resource names.')
param environmentName string = 'ragdemo'

@description('Azure region. Sweden Central supports the demo models and semantic ranker.')
param location string = 'swedencentral'

// ---------- Modelos ----------
@description('Chat model used by the demo agents.')
param chatModelName string = 'gpt-5-mini'
param chatModelVersion string = '2025-08-07'
param chatModelSku string = 'GlobalStandard'
@description('Capacity in thousands of tokens per minute (TPM).')
param chatModelCapacity int = 50

@description('Embedding model for integrated vectorization in Azure AI Search.')
param embeddingModelName string = 'text-embedding-3-large'
param embeddingModelVersion string = '1'
param embeddingModelSku string = 'Standard'
param embeddingModelCapacity int = 50

// ---------- Datos ----------
@description('Blob Storage container holding the demo documents.')
param blobContainerName string = 'documentos'

@description('Disable public network access to Blob Storage and request a shared private link from Azure AI Search.')
param privateBlob bool = false

@allowed([
  'basic'
  'standard'
])
param searchSku string = 'basic'

var resourceToken = toLower(uniqueString(subscription().id, environmentName, location))
var tags = {
  'azd-env-name': environmentName
  purpose: 'foundry-rag-demo'
}

var names = {
  foundry: 'aif-${resourceToken}'
  project: 'proj-rag-demo'
  search: 'srch-${resourceToken}'
  storage: 'st${resourceToken}'
  logAnalytics: 'log-${resourceToken}'
  appInsights: 'appi-${resourceToken}'
}

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-${environmentName}'
  location: location
  tags: union(tags, {
    ragDemoToken: resourceToken
    ragDemoEnvironment: environmentName
  })
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'monitoring'
  scope: rg
  params: {
    location: location
    tags: tags
    logAnalyticsName: names.logAnalytics
    appInsightsName: names.appInsights
  }
}

module storage 'modules/storage.bicep' = {
  name: 'storage'
  scope: rg
  params: {
    location: location
    tags: tags
    name: names.storage
    containerName: blobContainerName
    privateBlob: privateBlob
  }
}

module search 'modules/search.bicep' = {
  name: 'search'
  scope: rg
  params: {
    location: location
    tags: tags
    name: names.search
    sku: searchSku
  }
}

module searchPrivateBlob 'modules/search-private-blob.bicep' = if (privateBlob) {
  name: 'search-private-blob'
  scope: rg
  params: {
    searchName: search.outputs.name
    storageId: storage.outputs.id
  }
}

module foundry 'modules/foundry.bicep' = {
  name: 'foundry'
  scope: rg
  params: {
    location: location
    tags: tags
    accountName: names.foundry
    projectName: names.project
    chatModelName: chatModelName
    chatModelVersion: chatModelVersion
    chatModelSku: chatModelSku
    chatModelCapacity: chatModelCapacity
    embeddingModelName: embeddingModelName
    embeddingModelVersion: embeddingModelVersion
    embeddingModelSku: embeddingModelSku
    embeddingModelCapacity: embeddingModelCapacity
  }
}

module connections 'modules/connections.bicep' = {
  name: 'connections'
  scope: rg
  params: {
    accountName: foundry.outputs.accountName
    projectName: foundry.outputs.projectName
    searchName: search.outputs.name
    storageName: storage.outputs.name
    containerName: blobContainerName
    appInsightsName: monitoring.outputs.appInsightsName
  }
}

// ---------- Salidas que usan los scripts (camelCase a propósito) ----------
output resourceGroupName string = rg.name
output azureLocation string = location
output storageAccountName string = storage.outputs.name
output storageAccountId string = storage.outputs.id
output storageContainer string = blobContainerName
output searchServiceName string = search.outputs.name
output searchEndpoint string = search.outputs.endpoint
output foundryAccountName string = foundry.outputs.accountName
output foundryProjectName string = foundry.outputs.projectName
output foundryProjectEndpoint string = foundry.outputs.projectEndpoint
output openAiEndpoint string = foundry.outputs.openAiEndpoint
output chatDeployment string = foundry.outputs.chatDeploymentName
output embeddingDeployment string = foundry.outputs.embeddingDeploymentName
output embeddingModel string = embeddingModelName
output searchConnectionId string = connections.outputs.searchConnectionId
output blobConnectionId string = connections.outputs.blobConnectionId
