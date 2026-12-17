param searchName string
param storageId string

resource search 'Microsoft.Search/searchServices@2025-05-01' existing = {
  name: searchName
}

resource blobLink 'Microsoft.Search/searchServices/sharedPrivateLinkResources@2025-05-01' = {
  parent: search
  name: 'ragdemo-blob'
  properties: {
    groupId: 'blob'
    privateLinkResourceId: storageId
    requestMessage: 'ragdemo Search indexer private Blob access'
  }
}
