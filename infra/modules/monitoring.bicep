// Alerting and dashboards on top of the App Insights resource in main.bicep.
//
//   action group   who gets told (email)
//   alert rule     availability of the site and the API, from the
//                  availabilityProbe function's results
//   workbook       KQL: visits per day, API latency, errors, availability
//
// Everything here is free at this scale: the first 10 metric time series an
// alert rule watches and the first 1,000 emails a month cost nothing, and
// workbooks have no charge of their own. See README, "Monitoring".

@description('Region for the workbook. Alert rules and action groups are global.')
param location string

@description('Name of the existing Application Insights resource.')
param appInsightsName string

@description('Email address for availability alerts. Empty creates the alert with no recipient, which still shows in the portal.')
param alertEmail string = ''

@description('Short prefix used in resource names.')
param namePrefix string

@description('Alert when availability over the window drops below this percent.')
@minValue(1)
@maxValue(100)
param availabilityThreshold int = 50

param tags object

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

// ---------------------------------------------------------------- action group

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: '${namePrefix}-alerts'
  location: 'global'
  tags: tags
  properties: {
    // Shown as the sender name in SMS and some email clients. 12 chars max.
    groupShortName: take('${namePrefix}alrt', 12)
    enabled: true
    emailReceivers: empty(alertEmail) ? [] : [
      {
        name: 'owner'
        emailAddress: alertEmail
        useCommonAlertSchema: true
      }
    ]
  }
}

// ---------------------------------------------------------------- availability alert

// The probe runs every 5 minutes, so a 15-minute window holds 3 results per
// test. Split by test name, so the site and the API alert separately and the
// email says which one is down. Below 50% means at least 2 of the last 3
// checks failed: one network blip doesn't page anyone, a real outage does
// within about 10-15 minutes.
resource availabilityAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: '${namePrefix}-availability'
  location: 'global'
  tags: tags
  properties: {
    description: 'Resume site or visitor API failed most of its availability checks in the last 15 minutes.'
    severity: 1
    enabled: true
    scopes: [appInsights.id]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'availability'
          metricNamespace: 'microsoft.insights/components'
          metricName: 'availabilityResults/availabilityPercentage'
          dimensions: [
            {
              name: 'availabilityResult/name'
              operator: 'Include'
              values: ['*']
            }
          ]
          operator: 'LessThan'
          threshold: availabilityThreshold
          timeAggregation: 'Average'
        }
      ]
    }
    actions: [
      { actionGroupId: actionGroup.id }
    ]
  }
}

// ---------------------------------------------------------------- workbook

// The workbook body lives in workbook.json so it can be edited in the portal,
// exported (Edit > Advanced Editor) and pasted back. The name is a GUID
// because workbooks require one; deriving it keeps redeploys idempotent.
var workbookContent = loadJsonContent('workbook.json')

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: guid(resourceGroup().id, appInsights.id, 'resume-workbook')
  location: location
  tags: union(tags, { 'hidden-title': 'Cloud resume: traffic and health' })
  kind: 'shared'
  properties: {
    displayName: 'Cloud resume: traffic and health'
    category: 'workbook'
    sourceId: toLower(appInsights.id)
    serializedData: string(union(workbookContent, { fallbackResourceIds: [appInsights.id] }))
  }
}

output actionGroupId string = actionGroup.id
output workbookId string = workbook.id
