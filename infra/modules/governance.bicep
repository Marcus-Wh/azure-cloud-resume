// Azure Policy at resource group scope. Built-in definitions only, so there
// is nothing custom to maintain, and policy itself has no charge.
//
// Effects are chosen per policy, deliberately:
//
//   Deny            allowed locations. Cheap to get right, expensive to get
//                   wrong (data residency), and nothing legitimate here lives
//                   outside the list.
//   Audit           the security baselines. Both storage accounts and the
//                   function app already comply, except one known exception
//                   that's waived below. Audit reports drift without
//                   blocking a deploy at 2am.
//   DoNotEnforce    the tag requirement. That built-in is Deny-only, and the
//                   site account can't be retagged (Cloud Shell owns its tag),
//                   so enforcement would block every redeploy of main.bicep.
//                   DoNotEnforce still evaluates compliance; it just doesn't deny.
//
// Assignments only evaluate. None of them modify a resource, and none use
// Modify or DeployIfNotExists, so they need no managed identity.

@description('Regions resources in this group may be created in.')
param allowedLocations array

@description('Tag every resource should carry. Reported, not enforced.')
param requiredTagName string = 'project'

@description('The site storage account, which keeps shared key access for the Cloud Shell file share.')
param siteStorageAccountName string

@description('Short prefix used in resource names.')
param namePrefix string

var builtIn = {
  allowedLocations: 'e56962a6-4747-49cd-b67b-bf8b01975c4c'
  requireTag: '871b6d14-10aa-478d-b590-94f262ecfa99'
  storageSecureTransfer: '404c3081-a854-4457-ae30-26a93ef643f9'
  storageNoPublicAccess: '4fa4b6c0-31ca-4c0d-b10d-24b96f62a751'
  storageMinTls: 'fe83a0eb-a853-422d-aac2-1bffd182c5d0'
  storageNoSharedKey: '8c6a50c6-9ffd-4ae7-986f-5fa6111f9a54'
  functionAppHttpsOnly: '6d555dd1-86f2-4f1c-8ed7-5abae7c6cbab'
}

var assignments = [
  {
    key: 'allowed-locations'
    def: builtIn.allowedLocations
    displayName: 'Allowed locations'
    enforce: true
    parameters: {
      listOfAllowedLocations: { value: allowedLocations }
      effect: { value: 'Deny' }
    }
    message: 'Resources in this group must be created in: ${join(allowedLocations, ', ')}.'
  }
  {
    key: 'require-${requiredTagName}-tag'
    def: builtIn.requireTag
    displayName: 'Require a ${requiredTagName} tag (report only)'
    enforce: false
    parameters: {
      tagName: { value: requiredTagName }
    }
    message: 'Resources should carry a ${requiredTagName} tag for cost reporting.'
  }
  {
    key: 'storage-secure-transfer'
    def: builtIn.storageSecureTransfer
    displayName: 'Storage: secure transfer (HTTPS) only'
    enforce: true
    parameters: { effect: { value: 'Audit' } }
    message: 'Storage accounts should reject plain HTTP.'
  }
  {
    key: 'storage-no-public-access'
    def: builtIn.storageNoPublicAccess
    displayName: 'Storage: no anonymous blob access'
    enforce: true
    parameters: { effect: { value: 'Audit' } }
    message: 'Anonymous blob access should be off. The static website endpoint is unaffected by this setting.'
  }
  {
    key: 'storage-min-tls'
    def: builtIn.storageMinTls
    displayName: 'Storage: minimum TLS 1.2'
    enforce: true
    parameters: {
      effect: { value: 'Audit' }
      minimumTlsVersion: { value: 'TLS1_2' }
    }
    message: 'Storage accounts should require TLS 1.2 or later.'
  }
  {
    key: 'storage-no-shared-key'
    def: builtIn.storageNoSharedKey
    displayName: 'Storage: Entra ID only, no shared keys'
    enforce: true
    parameters: { effect: { value: 'Audit' } }
    message: 'Storage accounts should disable shared key access and use Entra ID.'
  }
  {
    key: 'function-https-only'
    def: builtIn.functionAppHttpsOnly
    displayName: 'Function apps: HTTPS only'
    enforce: true
    parameters: { effect: { value: 'Audit' } }
    message: 'Function apps should redirect HTTP to HTTPS.'
  }
]

resource policyAssignments 'Microsoft.Authorization/policyAssignments@2024-04-01' = [for a in assignments: {
  name: take('${namePrefix}-${a.key}', 64)
  properties: {
    displayName: '${namePrefix}: ${a.displayName}'
    policyDefinitionId: tenantResourceId('Microsoft.Authorization/policyDefinitions', a.def)
    parameters: a.parameters
    enforcementMode: a.enforce ? 'Default' : 'DoNotEnforce'
    nonComplianceMessages: [
      { message: a.message }
    ]
  }
}]

// ---------------------------------------------------------------- exemption

resource siteStorage 'Microsoft.Storage/storageAccounts@2024-01-01' existing = {
  name: siteStorageAccountName
}

// The site account is the one known exception to "no shared keys": it also
// hosts the Cloud Shell file share, and Azure Files mounts it with the key.
// A Waiver records that this is an accepted risk rather than leaving a
// permanent red X that everyone learns to ignore.
resource sharedKeyWaiver 'Microsoft.Authorization/policyExemptions@2022-07-01-preview' = {
  name: '${namePrefix}-cloudshell-shared-key'
  scope: siteStorage
  properties: {
    policyAssignmentId: resourceId('Microsoft.Authorization/policyAssignments', take('${namePrefix}-storage-no-shared-key', 64))
    exemptionCategory: 'Waiver'
    displayName: 'Cloud Shell file share needs shared key access'
    description: 'This account hosts the Cloud Shell file share, which Azure Files mounts with the account key. Deploys and the site pipeline use Entra ID only. Revisit if Cloud Shell storage moves to its own account.'
  }
  dependsOn: [policyAssignments]
}

output policyAssignmentIds array = [for (a, i) in assignments: policyAssignments[i].id]
