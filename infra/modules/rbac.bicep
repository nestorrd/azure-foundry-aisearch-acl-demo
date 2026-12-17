// Asignaciones de roles (todo sin claves)
//  - AI Search (MI)        -> lee Blob y llama al modelo de embeddings
//  - Foundry cuenta (MI)   -> herramienta Azure AI Search con conexión pública y Entra ID
//  - Usuario de la demo    -> sube documentos, crea el índice y usa los agentes
param accountName string
param searchName string
param storageName string

@description('Object ID of the operator in the subscription tenant, not the administrator who assigns roles.')
param userPrincipalId string
@allowed(['User', 'ServicePrincipal'])
param userPrincipalType string = 'User'
param searchPrincipalId string
param accountPrincipalId string

var roles = {
  storageBlobDataReader: '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1'
  storageBlobDataContributor: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
  searchIndexDataContributor: '8ebe5a00-799e-43f5-93ac-243d3dce84a7'
  searchServiceContributor: '7ca78c08-252a-4471-8644-bb5ff32d4ba0'
  cognitiveServicesOpenAIUser: '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'
  azureAIUser: '53ca6127-db72-4b80-b1b0-d745d6d5456d' // "Foundry User" (antes Azure AI User)
}

resource account 'Microsoft.CognitiveServices/accounts@2025-06-01' existing = {
  name: accountName
}

resource search 'Microsoft.Search/searchServices@2023-11-01' existing = {
  name: searchName
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageName
}

// ---------------- AI Search (identidad administrada) ----------------
resource searchToBlob 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, searchPrincipalId, roles.storageBlobDataReader)
  scope: storage
  properties: {
    principalId: searchPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageBlobDataReader)
  }
}

resource searchToOpenAI 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, searchPrincipalId, roles.cognitiveServicesOpenAIUser)
  scope: account
  properties: {
    principalId: searchPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.cognitiveServicesOpenAIUser)
  }
}

// ---------------- Foundry: identidad administrada de la cuenta ----------------
resource foundryToSearchData 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(search.id, accountPrincipalId, roles.searchIndexDataContributor)
  scope: search
  properties: {
    principalId: accountPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.searchIndexDataContributor)
  }
}

resource foundryToSearchService 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(search.id, accountPrincipalId, roles.searchServiceContributor)
  scope: search
  properties: {
    principalId: accountPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.searchServiceContributor)
  }
}

// ---------------- Usuario que ejecuta la demo ----------------
resource userBlob 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, userPrincipalId, roles.storageBlobDataContributor)
  scope: storage
  properties: {
    principalId: userPrincipalId
    principalType: userPrincipalType
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageBlobDataContributor)
  }
}

resource userSearchData 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(search.id, userPrincipalId, roles.searchIndexDataContributor)
  scope: search
  properties: {
    principalId: userPrincipalId
    principalType: userPrincipalType
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.searchIndexDataContributor)
  }
}

resource userSearchService 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(search.id, userPrincipalId, roles.searchServiceContributor)
  scope: search
  properties: {
    principalId: userPrincipalId
    principalType: userPrincipalType
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.searchServiceContributor)
  }
}

resource userFoundry 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, userPrincipalId, roles.azureAIUser)
  scope: account
  properties: {
    principalId: userPrincipalId
    principalType: userPrincipalType
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.azureAIUser)
  }
}
