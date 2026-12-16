using './defender.bicep'

// Read from the environment so the address never lands in the repo:
//   $env:RESUME_ALERT_EMAIL = 'you@example.com'
param securityContactEmail = readEnvironmentVariable('RESUME_ALERT_EMAIL', '')
