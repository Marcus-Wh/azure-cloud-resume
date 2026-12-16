// Microsoft Defender for Cloud, free tier only. Subscription scope, so it's
// deployed separately from main.bicep (which targets the resource group):
//
//   az deployment sub what-if -l westus2 -f infra/defender.bicep -p infra/defender.bicepparam
//   az deployment sub create  -l westus2 -f infra/defender.bicep -p infra/defender.bicepparam
//
// What the free tier (Foundational CSPM) gives you: secure score, security
// recommendations against the Microsoft cloud security benchmark, and the
// asset inventory. What it doesn't: threat detection alerts. Those come from
// the paid Defender plans (for Storage, App Service, and so on), which this
// file never turns on.

targetScope = 'subscription'

@description('Where Defender sends security notifications. Empty skips the contact.')
param securityContactEmail string = ''

// Pins Cloud Security Posture Management to the free tier. It's already free
// by default on a new subscription; declaring it makes the intent explicit
// and means a portal click that starts a paid trial shows up as drift in
// what-if. Only this one plan is managed here; any other plan is left alone.
resource cspm 'Microsoft.Security/pricings@2024-01-01' = {
  name: 'CloudPosture'
  properties: {
    pricingTier: 'Free'
  }
}

// One contact per subscription, and it must be called 'default'.
resource contact 'Microsoft.Security/securityContacts@2023-12-01-preview' = if (!empty(securityContactEmail)) {
  name: 'default'
  properties: {
    emails: securityContactEmail
    isEnabled: true
    notificationsByRole: {
      state: 'On'
      roles: ['Owner']
    }
    notificationsSources: [
      {
        sourceType: 'Alert'
        minimalSeverity: 'High'
      }
    ]
  }
}
