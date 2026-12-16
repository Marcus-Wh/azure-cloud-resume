// Cloud resume: the whole stack in one template.
//
//   site storage   static website ($web) that serves the resume
//   api storage    private account for the Function host, its deployment
//                  package and the visitor counter table
//   function app   Flex Consumption, Node 22, one HTTP function
//   monitoring     Log Analytics + workspace-based Application Insights,
//                  availability alert and KQL workbook (modules/monitoring.bicep)
//   governance     built-in Azure Policy assignments (modules/governance.bicep)
//   budget         optional cost alert on the resource group
//
// Defender for Cloud is subscription scope and lives in defender.bicep.
//
// No keys or connection strings anywhere. Every hop authenticates with
// Entra ID: the Function uses its system-assigned managed identity, and the
// GitHub deploy identity gets one narrowly scoped role per thing it deploys.
//
// Deploy into the existing resource group (cloud-labs). Run what-if first:
//   az deployment group what-if -g cloud-labs -f infra/main.bicep -p infra/main.bicepparam

targetScope = 'resourceGroup'

@description('Region for everything. Defaults to the resource group\'s region.')
param location string = resourceGroup().location

@description('Existing static website storage account. Kept by name so the live site and its URL survive.')
@minLength(3)
@maxLength(24)
param siteStorageAccountName string = 'marcuscloudresume'

@description('SKU of the site account. Must match what it already is, or the deployment will try to change it.')
@allowed(['Standard_LRS', 'Standard_GRS', 'Standard_RAGRS', 'Standard_ZRS'])
param siteStorageSku string = 'Standard_LRS'

@description('Tags on the existing site account. Kept as they are today, so the deploy doesn\'t strip the Cloud Shell tag.')
param siteTags object = { 'ms-resource-usage': 'azure-cloud-shell' }

@description('Short prefix for the new API resources.')
@maxLength(12)
param namePrefix string = 'resume'

@description('Object ID of the GitHub Actions OIDC service principal (the gh-azure-cloud-resume app). Leave empty to skip its role assignments.')
param deployPrincipalId string = ''

@description('Have Bicep own the pipeline\'s blob write role on the site account. Leave false while the assignment setup-oidc.sh created still exists, or the deployment fails with RoleAssignmentExists.')
param manageSiteDeployRole bool = false

@description('Name of the table that holds the visitor count.')
param visitorTableName string = 'visitors'

@description('Max Function instances. 40 is the lowest Flex Consumption allows, and it caps how far a traffic spike can scale (and bill).')
@minValue(40)
param maximumInstanceCount int = 40

@description('Instance memory in MB. 512 is the smallest size and stretches the monthly free grant furthest.')
@allowed([512, 2048, 4096])
param instanceMemoryMB int = 512

@description('Daily ingestion cap for Log Analytics, in GB. Keeps a log storm from turning into a bill.')
param logDailyCapGb string = '0.1'

@description('Monthly budget for the resource group in your billing currency. Alerts only, never stops anything.')
param monthlyBudget int = 5

@description('Emails for the budget alert. Leave empty to skip creating the budget.')
param budgetContactEmails array = []

@description('First day of the budget period. Must be the first of a month.')
param budgetStartDate string = '${utcNow('yyyy-MM')}-01'

@description('Email for availability alerts. Set RESUME_ALERT_EMAIL before deploying (see main.bicepparam); empty means alerts show in the portal only.')
param alertEmail string = ''

@description('Regions the allowed-locations policy permits in this resource group. Must include every region already in use, or redeploys of those resources are denied.')
param allowedLocations array = [location]

@description('Assign the Azure Policy definitions in modules/governance.bicep.')
param enableGovernance bool = true

param tags object = {
  project: 'cloud-resume'
  managedBy: 'bicep'
}

// ---------------------------------------------------------------- names

var suffix = uniqueString(resourceGroup().id, namePrefix)
var apiStorageName = take(toLower('${namePrefix}api${suffix}'), 24)
var functionAppName = '${namePrefix}-api-${suffix}'
var planName = '${namePrefix}-plan-${suffix}'
var logName = '${namePrefix}-log-${suffix}'
var appInsightsName = '${namePrefix}-ai-${suffix}'
var deploymentContainerName = 'app-package'

// Built-in role definition IDs
var roles = {
  storageBlobDataOwner: 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b'
  storageTableDataContributor: '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3'
  monitoringMetricsPublisher: '3913510d-42f4-4e42-8a64-420c390055eb'
  storageBlobDataContributor: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
  websiteContributor: 'de139f84-1756-47ae-9be6-808fbbe84772'
}

// ---------------------------------------------------------------- site storage

// Static website hosting itself is a data-plane setting, not an ARM property,
// so Bicep can't switch it on. It's already on for this account. On a fresh
// rebuild, run once:
//   az storage blob service-properties update --account-name <name> \
//     --auth-mode login --static-website --index-document index.html \
//     --404-document index.html
resource siteStorage 'Microsoft.Storage/storageAccounts@2024-01-01' = {
  name: siteStorageAccountName
  location: location
  tags: siteTags
  kind: 'StorageV2'
  sku: { name: siteStorageSku }
  properties: {
    accessTier: 'Hot'
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    // $web is served by the static website endpoint, which ignores this.
    // It only stops anonymous reads through the blob endpoint.
    allowBlobPublicAccess: false
    // Stays on: this account also hosts the Cloud Shell file share, which
    // mounts with the account key. Deploys still use Entra ID (--auth-mode login).
    allowSharedKeyAccess: true
  }
}

// The pipeline identity can write blobs to this account and nothing else.
// setup-oidc.sh already created this by hand, hence the flag. On a clean
// rebuild, set manageSiteDeployRole = true and Bicep owns it.
resource deployerSiteWrite 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (manageSiteDeployRole && !empty(deployPrincipalId)) {
  name: guid(siteStorage.id, deployPrincipalId, roles.storageBlobDataContributor)
  scope: siteStorage
  properties: {
    principalId: deployPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageBlobDataContributor)
  }
}

// The static website origin for CORS: scheme + host, no trailing slash.
var siteOrigin = 'https://${split(siteStorage.properties.primaryEndpoints.web, '/')[2]}'

// ---------------------------------------------------------------- api storage

resource apiStorage 'Microsoft.Storage/storageAccounts@2024-01-01' = {
  name: apiStorageName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    accessTier: 'Hot'
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
  }
}

resource apiBlobService 'Microsoft.Storage/storageAccounts/blobServices@2024-01-01' = {
  parent: apiStorage
  name: 'default'
}

resource deploymentContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2024-01-01' = {
  parent: apiBlobService
  name: deploymentContainerName
  properties: { publicAccess: 'None' }
}

resource apiTableService 'Microsoft.Storage/storageAccounts/tableServices@2024-01-01' = {
  parent: apiStorage
  name: 'default'
}

resource visitorTable 'Microsoft.Storage/storageAccounts/tableServices/tables@2024-01-01' = {
  parent: apiTableService
  name: visitorTableName
}

// ---------------------------------------------------------------- monitoring

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logName
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
    workspaceCapping: { dailyQuotaGb: json(logDailyCapGb) }
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: appInsightsName
  location: location
  tags: tags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
    // Telemetry ingestion requires an Entra token (the app's identity), so
    // the connection string alone can't be used to write junk into it.
    DisableLocalAuth: true
  }
}

// ---------------------------------------------------------------- function app

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: planName
  location: location
  tags: tags
  kind: 'functionapp'
  sku: {
    name: 'FC1'
    tier: 'FlexConsumption'
  }
  properties: {
    reserved: true
  }
}

resource functionApp 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  tags: tags
  kind: 'functionapp,linux'
  identity: { type: 'SystemAssigned' }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: '${apiStorage.properties.primaryEndpoints.blob}${deploymentContainerName}'
          authentication: { type: 'SystemAssignedIdentity' }
        }
      }
      scaleAndConcurrency: {
        maximumInstanceCount: maximumInstanceCount
        instanceMemoryMB: instanceMemoryMB
      }
      runtime: {
        name: 'node'
        version: '22'
      }
    }
    siteConfig: {
      minTlsVersion: '1.2'
      ftpsState: 'Disabled'
      // Only the resume site may call the API from a browser.
      cors: {
        allowedOrigins: [siteOrigin]
        supportCredentials: false
      }
      appSettings: [
        // Identity-based host storage: no AzureWebJobsStorage connection string.
        { name: 'AzureWebJobsStorage__accountName', value: apiStorage.name }
        { name: 'AzureWebJobsStorage__credential', value: 'managedidentity' }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }
        { name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING', value: 'Authorization=AAD' }
        { name: 'VISITOR_TABLE_ENDPOINT', value: apiStorage.properties.primaryEndpoints.table }
        { name: 'VISITOR_TABLE_NAME', value: visitorTableName }
        // Read by the availabilityProbe function. The API URL comes from the
        // platform's WEBSITE_HOSTNAME, so it isn't set here.
        { name: 'SITE_URL', value: siteStorage.properties.primaryEndpoints.web }
      ]
    }
  }
  dependsOn: [deploymentContainer]
}

// ---------------------------------------------------------------- RBAC
// Function identity: exactly what it needs, at the narrowest scope that works.

// Host storage and the deployment package. The Functions host needs Blob
// Data Owner on its own storage account; this account holds nothing else
// that matters, which is why it's separate from the site account.
resource fnHostStorage 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(apiStorage.id, functionApp.id, roles.storageBlobDataOwner)
  scope: apiStorage
  properties: {
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageBlobDataOwner)
  }
}

// Read/write on the one visitors table, not the whole table service.
resource fnVisitorTable 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(visitorTable.id, functionApp.id, roles.storageTableDataContributor)
  scope: visitorTable
  properties: {
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.storageTableDataContributor)
  }
}

// Lets the app send telemetry now that local auth is off.
resource fnTelemetry 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(appInsights.id, functionApp.id, roles.monitoringMetricsPublisher)
  scope: appInsights
  properties: {
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.monitoringMetricsPublisher)
  }
}

// Pipeline identity: can publish code to this one function app.
resource deployerFunctionPublish 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(deployPrincipalId)) {
  name: guid(functionApp.id, deployPrincipalId, roles.websiteContributor)
  scope: functionApp
  properties: {
    principalId: deployPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.websiteContributor)
  }
}

// ---------------------------------------------------------------- monitoring and governance

module monitoring 'modules/monitoring.bicep' = {
  name: 'monitoring'
  params: {
    location: location
    appInsightsName: appInsights.name
    alertEmail: alertEmail
    namePrefix: namePrefix
    tags: tags
  }
}

module governance 'modules/governance.bicep' = if (enableGovernance) {
  name: 'governance'
  params: {
    allowedLocations: allowedLocations
    siteStorageAccountName: siteStorage.name
    namePrefix: namePrefix
  }
}

// ---------------------------------------------------------------- budget

resource budget 'Microsoft.Consumption/budgets@2024-08-01' = if (!empty(budgetContactEmails)) {
  name: '${namePrefix}-monthly-budget'
  properties: {
    category: 'Cost'
    amount: monthlyBudget
    timeGrain: 'Monthly'
    timePeriod: { startDate: budgetStartDate }
    notifications: {
      actual80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: budgetContactEmails
      }
      forecast100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: budgetContactEmails
      }
    }
  }
}

// ---------------------------------------------------------------- outputs

output siteUrl string = siteStorage.properties.primaryEndpoints.web
output functionAppName string = functionApp.name
output visitorApiUrl string = 'https://${functionApp.properties.defaultHostName}/api/visitors'
output apiStorageAccountName string = apiStorage.name
output workbookId string = monitoring.outputs.workbookId
