# Windows PowerShell port of the official deploy/global-images start scripts
# (start-memory-core.sh / start-memory-hub.sh / start-proxy.sh).
# Adapted from TencentDB Agent Memory (MIT License); see THIRD_PARTY_NOTICES.md.
# Scope: default SQLite deployment; MongoDB / ClickHouse / JEV are not enabled here.
# Requires Docker Desktop (WSL2 backend). Reads deploy/.env by default;
# copy deploy/.env.example to deploy/.env and fill in the values first.
param(
  [switch]$SkipPull,
  [string]$EnvPath = ''
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$scriptDir = $PSScriptRoot
$projectRoot = Split-Path -Parent $scriptDir
$deployDir = Join-Path $projectRoot 'deploy'
$envFile = Join-Path $deployDir '.env'
if (-not [string]::IsNullOrWhiteSpace($EnvPath)) {
  $envFile = [IO.Path]::GetFullPath($EnvPath)
  $deployDir = Split-Path -Parent $envFile
}
$adminKeyFile = Join-Path $deployDir '.admin-key'
$coreConfigDir = Join-Path $deployDir '.memory-core-config'
$coreConfig = Join-Path $coreConfigDir 'tdai-gateway.yaml'
$proxyConfigDir = Join-Path $deployDir '.proxy-config'
$proxyConfig = Join-Path $proxyConfigDir 'config.yaml'

# Locate docker.exe: PATH first, then the default Docker Desktop install locations.
$docker = $null
$dockerCmd = Get-Command docker.exe -ErrorAction SilentlyContinue
if ($null -ne $dockerCmd -and -not [string]::IsNullOrWhiteSpace($dockerCmd.Source)) {
  $docker = $dockerCmd.Source
}
if ([string]::IsNullOrWhiteSpace($docker)) {
  $candidates = @()
  if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
    $candidates += (Join-Path $env:ProgramFiles 'Docker\Docker\resources\bin\docker.exe')
  }
  $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
  if (-not [string]::IsNullOrWhiteSpace($pf86)) {
    $candidates += (Join-Path $pf86 'Docker\Docker\resources\bin\docker.exe')
  }
  $docker = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
if ([string]::IsNullOrWhiteSpace($docker)) {
  throw 'docker.exe not found. Install Docker Desktop and restart your shell.'
}
$dockerBin = Split-Path -Parent $docker
$env:Path = "$dockerBin;$env:Path"

function Write-Step([string]$message) {
  Write-Host "[TDAM] $message"
}

function Read-DotEnv([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) {
    throw ".env not found: $path"
  }
  $map = @{}
  foreach ($rawLine in (Get-Content -LiteralPath $path -Encoding UTF8)) {
    $line = $rawLine.Trim()
    if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }
    $eq = $line.IndexOf('=')
    if ($eq -lt 1) { continue }
    $key = $line.Substring(0, $eq).Trim()
    $val = $line.Substring($eq + 1).Trim()
    if ($val.Length -ge 2) {
      $first = [int]$val[0]
      $last = [int]$val[$val.Length - 1]
      if (($first -eq 34 -and $last -eq 34) -or ($first -eq 39 -and $last -eq 39)) {
        $val = $val.Substring(1, $val.Length - 2)
      }
    }
    $map[$key] = $val
  }
  return $map
}

function Get-EnvValue([string]$key, [string]$defaultValue = '') {
  if ($script:envMap.ContainsKey($key)) {
    $v = [string]$script:envMap[$key]
    if ($v.Length -gt 0) { return $v }
  }
  return $defaultValue
}

function Set-EnvValue([string]$key, [string]$value) {
  $lines = @(Get-Content -LiteralPath $script:envFile -Encoding UTF8)
  $found = $false
  $pattern = '^\s*' + [regex]::Escape($key) + '\s*='
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match $pattern) {
      $lines[$i] = "$key=$value"
      $found = $true
      break
    }
  }
  if (-not $found) { $lines += "$key=$value" }
  $text = ($lines -join "`n") + "`n"
  [IO.File]::WriteAllText($script:envFile, $text, (New-Object System.Text.UTF8Encoding($false)))
  $script:envMap[$key] = $value
}

function New-AdminKey {
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $bytes = New-Object byte[] 64
  $rng.GetBytes($bytes)
  $rng.Dispose()
  $raw = [Convert]::ToBase64String($bytes) -replace '[^A-Za-z0-9]', ''
  if ($raw.Length -lt 32) { throw 'failed to generate admin key' }
  return 'sk-mem-' + $raw.Substring(0, 32)
}

function New-KnowledgeKey {
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $bytes = New-Object byte[] 24
  $rng.GetBytes($bytes)
  $rng.Dispose()
  $hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
  return 'ks-svc-' + $hex
}

function ConvertTo-YamlText([string]$value) {
  return $value.Replace('\', '\\').Replace('"', '\"')
}

function Invoke-HttpPost([string]$url, [string]$jsonBody, [hashtable]$headers, [int]$timeoutSec = 20) {
  try {
    $response = Invoke-WebRequest -UseBasicParsing -Uri $url -Method Post -ContentType 'application/json' -Body $jsonBody -Headers $headers -TimeoutSec $timeoutSec -ErrorAction Stop
    return [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Content = $response.Content }
  } catch {
    $resp = $_.Exception.Response
    if ($null -ne $resp) {
      return [pscustomobject]@{ StatusCode = [int]$resp.StatusCode; Content = '' }
    }
    throw
  }
}

function Wait-Healthy([string]$name, [int]$timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $status = (& $docker inspect -f '{{.State.Status}}' $name 2>$null)
    if ($null -eq $status) { $status = '' }
    $status = ([string]$status).Trim()
    $health = (& $docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $name 2>$null)
    if ($null -eq $health) { $health = '' }
    $health = ([string]$health).Trim()

    if ($status -ne 'running') {
      Write-Host "--- docker logs $name ---"
      & $docker logs --tail 60 $name 2>&1
      throw "$name is not running (status=$status)"
    }
    if ($health -eq 'healthy') {
      Write-Step "$name healthy"
      return
    }
    if ($health -eq 'unhealthy') {
      Write-Host "--- docker logs $name ---"
      & $docker logs --tail 60 $name 2>&1
      throw "$name is unhealthy"
    }
    if ($health -eq 'none') {
      Write-Step "$name running (no healthcheck)"
      return
    }
    Start-Sleep -Seconds 2
  }
  Write-Host "--- docker logs $name ---"
  & $docker logs --tail 60 $name 2>&1
  throw "$name did not become ready within ${timeoutSec}s"
}

function Remove-ContainerIfExists([string]$name) {
  $names = @(& $docker ps -a --format '{{.Names}}' 2>$null)
  if ($names -contains $name) {
    Write-Step "removing existing container $name"
    & $docker rm -f $name | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "failed to remove container $name" }
  }
}

function Ensure-Image([string]$image) {
  & $docker image inspect $image *> $null
  if ($LASTEXITCODE -ne 0) {
    if ($SkipPull) { throw "image not found locally: $image" }
    Write-Step "pulling $image"
    & $docker pull $image
    if ($LASTEXITCODE -ne 0) { throw "failed to pull $image" }
  }
}

function Ensure-Network([string]$name) {
  & $docker network inspect $name *> $null
  if ($LASTEXITCODE -ne 0) {
    Write-Step "creating docker network $name"
    & $docker network create $name | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "failed to create docker network $name" }
  }
}

function Assert-Required([string]$key) {
  if (-not $script:envMap.ContainsKey($key)) {
    $script:missing += $key
    return
  }
  $v = [string]$script:envMap[$key]
  if ([string]::IsNullOrWhiteSpace($v) -or $v -eq 'REPLACE_ME') {
    $script:missing += $key
  }
}

$script:envFile = $envFile
$script:envMap = Read-DotEnv $envFile

$script:missing = @()
@(
  'MEMORY_LLM_BASE_URL','MEMORY_LLM_API_KEY','MEMORY_LLM_MODEL',
  'PROXY_UPSTREAM_URL','PROXY_UPSTREAM_API_KEY','PROXY_UPSTREAM_MODEL',
  'MEMORY_CORE_IMAGE','MEMORY_HUB_IMAGE','PROXY_IMAGE',
  'MEMORY_CORE_PORT','PANEL_PORT','KNOWLEDGE_PORT','PROXY_PORT',
  'MEMORY_CORE_VOLUME','PANEL_VOLUME','KNOWLEDGE_PUBLIC_BASE_URL'
) | ForEach-Object { Assert-Required $_ }

if ($script:missing.Count -gt 0) {
  throw ("Missing required .env values: " + (($script:missing | Sort-Object -Unique) -join ', ') + ". Edit $envFile and retry.")
}

$memBase = Get-EnvValue 'MEMORY_LLM_BASE_URL'
$memKey = Get-EnvValue 'MEMORY_LLM_API_KEY'
$memModel = Get-EnvValue 'MEMORY_LLM_MODEL'
$memProtocol = Get-EnvValue 'MEMORY_LLM_PROTOCOL' 'openai'
$proxyBase = Get-EnvValue 'PROXY_UPSTREAM_URL'
$proxyKey = Get-EnvValue 'PROXY_UPSTREAM_API_KEY'
$proxyModel = Get-EnvValue 'PROXY_UPSTREAM_MODEL'
$dshUpstreamUrl = Get-EnvValue 'PROXY_DSH_UPSTREAM_URL' ''
$dshUpstreamKey = Get-EnvValue 'PROXY_DSH_UPSTREAM_API_KEY' ''
if ([string]::IsNullOrWhiteSpace($dshUpstreamKey)) { $dshUpstreamKey = $proxyKey }

$coreImage = Get-EnvValue 'MEMORY_CORE_IMAGE'
$hubImage = Get-EnvValue 'MEMORY_HUB_IMAGE'
$proxyImage = Get-EnvValue 'PROXY_IMAGE'
$corePort = Get-EnvValue 'MEMORY_CORE_PORT'
$panelPort = Get-EnvValue 'PANEL_PORT'
$knowledgePort = Get-EnvValue 'KNOWLEDGE_PORT'
$proxyPort = Get-EnvValue 'PROXY_PORT'
$coreVolume = Get-EnvValue 'MEMORY_CORE_VOLUME'
$panelVolume = Get-EnvValue 'PANEL_VOLUME'
$storeMode = Get-EnvValue 'MEMORY_CORE_STORE_MODE' 'sqlite'
$triggerMode = Get-EnvValue 'MEMORY_CORE_PERSONA_TRIGGER_MODE' 'current'
$adminUsername = Get-EnvValue 'MEMORY_CORE_ADMIN_USERNAME' 'admin'
$gatewayKey = Get-EnvValue 'MEMORY_CORE_GATEWAY_API_KEY' ''
$promptMode = Get-EnvValue 'MEMORY_PROMPT_MODE' 'code'
$hubProxyPublicUrl = Get-EnvValue 'MEMORY_HUB_PROXY_PUBLIC_URL' "http://localhost:$proxyPort"
$knowledgePublicBase = Get-EnvValue 'KNOWLEDGE_PUBLIC_BASE_URL'
$panelAnalytics = Get-EnvValue 'PANEL_FEATURE_ANALYTICS_ENABLED' 'false'

if ($storeMode -ne 'sqlite') { throw "This Windows deploy script only supports MEMORY_CORE_STORE_MODE=sqlite (got '$storeMode')." }
if ($triggerMode -ne 'current') { throw "This Windows deploy script only supports MEMORY_CORE_PERSONA_TRIGGER_MODE=current (got '$triggerMode')." }
if ($promptMode -ne 'code' -and $promptMode -ne 'chat') { throw "MEMORY_PROMPT_MODE must be 'code' or 'chat' (got '$promptMode')." }

$serviceToken = 'local'
if (-not [string]::IsNullOrWhiteSpace($gatewayKey)) { $serviceToken = $gatewayKey }

if ([string]::IsNullOrWhiteSpace((Get-EnvValue 'KNOWLEDGE_SERVICE_KEY' '')) -or (Get-EnvValue 'KNOWLEDGE_SERVICE_KEY' '') -eq 'REPLACE_ME') {
  $ksKey = New-KnowledgeKey
  Set-EnvValue 'KNOWLEDGE_SERVICE_KEY' $ksKey
  Write-Step "generated KNOWLEDGE_SERVICE_KEY and wrote it to .env"
} else {
  $ksKey = Get-EnvValue 'KNOWLEDGE_SERVICE_KEY'
}

if (-not (Test-Path -LiteralPath $docker)) {
  throw "docker.exe not found at $docker"
}
& $docker info *> $null
if ($LASTEXITCODE -ne 0) {
  throw "Docker Desktop is not running or not reachable."
}

Ensure-Network 'tdai-memory-stack'

# ---------------------------------------------------------------------------
# Generate configs
# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $coreConfigDir | Out-Null

$memBaseY = ConvertTo-YamlText $memBase
$memKeyY = ConvertTo-YamlText $memKey
$memModelY = ConvertTo-YamlText $memModel

$coreYaml = @"
# Generated by deploy-stack.ps1 - do not edit by hand.
deployMode: standalone
stateBackend: local

server:
  port: 8420
  host: 0.0.0.0

data:
  baseDir: /data/tdai-memory

llm:
  baseUrl: "$memBaseY"
  apiKey: "$memKeyY"
  model: "$memModelY"
  maxTokens: 32000
  timeoutMs: 300000

memory:
  promptMode: $promptMode
  capture: { enabled: true }
  extraction:
    enabled: true
    enableDedup: true
    maxMemoriesPerSession: 20
  persona:
    triggerEveryN: 50
    maxScenes: 15
    triggerMode: current
  pipeline:
    everyNConversations: 5
    enableWarmup: true
    l1IdleTimeoutSeconds: 600
    l2DelayAfterL1Seconds: 90
    l2MinIntervalSeconds: 900
    l2MaxIntervalSeconds: 3600
  recall:
    enabled: true
    maxResults: 5
    scoreThreshold: 0.3
    strategy: hybrid
    timeoutMs: 5000
  storeBackend: sqlite
  embedding:
    provider: none

skill:
  enabled: true
  routing:
    mode: bm25
    searchTopK: 20
  extraction:
    enabled: true
    maxIterations: 16
    queue:
      backend: local
      keyPrefix: tdai
      resultTtlSeconds: 86400
      lockTtlMs: 600000
      maxRetries: 2
      retryBackoffsMs: [5000, 15000]
  resources:
    maxResourceSizeBytes: 5000000
"@
[IO.File]::WriteAllText($coreConfig, $coreYaml, (New-Object System.Text.UTF8Encoding($false)))

New-Item -ItemType Directory -Force -Path $proxyConfigDir | Out-Null
$proxyBaseY = ConvertTo-YamlText $proxyBase
$proxyKeyY = ConvertTo-YamlText $proxyKey
$serviceTokenY = ConvertTo-YamlText $serviceToken

$proxyAgentsBlock = ''
if (-not [string]::IsNullOrWhiteSpace($dshUpstreamUrl)) {
  $dshUrlY = ConvertTo-YamlText $dshUpstreamUrl
  $dshKeyY = ConvertTo-YamlText $dshUpstreamKey
  $proxyAgentsBlock = @"
  agents:
    dsh:
      url: "$dshUrlY"
      apiKey: "$dshKeyY"
"@
}

$proxyYaml = @"
# Generated by deploy-stack.ps1 - do not edit by hand.
server:
  host: 0.0.0.0
  port: 8096
  forwardTimeoutMs: 600000

upstream:
  url: "$proxyBaseY"
  apiKey: "$proxyKeyY"
$proxyAgentsBlock

log:
  file: ""
  level: info
  backend: console

tdai:
  enabled: true
  endpoint: "http://memory-core:8420"
  apiKey: "$serviceTokenY"
  serviceId: default
  memory:
    enabled: true
    inject: true
    writeL0: true
    recallL1: true
    injectL2L3: true

skill:
  endpoint: "http://memory-core:8420"
  serviceToken: "$serviceTokenY"

knowledge:
  enabled: true
  endpoint: "http://memory-core:8420"
  serviceToken: "$serviceTokenY"
  serviceId: default

auth:
  enabled: true
  url: "http://memory-core:8420"
  timeoutMs: 5000

sessionInit:
  enabled: true
  maxRetries: 3
  injectAgentContext: true
  injectTaskContext: true
  headerAutoSelect:
    enabled: true
    teamHeader: "x-team-id"
    agentHeader: "x-agent-id"
    taskHeader: "x-task-id"
    onMismatch: "form"

costGuard:
  enabled: false

injection:
  enabled: true
  injectors:
    - skill
    - knowledge
    - tdai-memory

redis:
  enabled: false
"@
[IO.File]::WriteAllText($proxyConfig, $proxyYaml, (New-Object System.Text.UTF8Encoding($false)))

# ---------------------------------------------------------------------------
# MemoryCore
# ---------------------------------------------------------------------------
Ensure-Image $coreImage
Write-Step "starting tdai-memory-core"
Remove-ContainerIfExists 'tdai-memory-core'
$coreArgs = @(
  'run','-d','--name','tdai-memory-core',
  '--restart','unless-stopped',
  '--network','tdai-memory-stack','--network-alias','memory-core',
  '-p', "${corePort}:8420",
  '-v', "${coreVolume}:/data/tdai-memory",
  '-v', "${coreConfig}:/data/config/tdai-gateway.yaml:ro",
  '-e','TDAI_GATEWAY_PORT=8420',
  '-e','TDAI_GATEWAY_HOST=0.0.0.0',
  '-e', "TDAI_GATEWAY_API_KEY=$gatewayKey",
  '-e','TDAI_DATA_DIR=/data/tdai-memory',
  '-e','STORE_MODE=sqlite',
  $coreImage
)
& $docker @coreArgs
if ($LASTEXITCODE -ne 0) { throw 'failed to start tdai-memory-core' }
Wait-Healthy 'tdai-memory-core' 90

$coreBase = "http://127.0.0.1:$corePort"
$authHeaders = @{ 'x-tdai-service-id' = 'default' }
if (-not [string]::IsNullOrWhiteSpace($gatewayKey)) { $authHeaders['Authorization'] = "Bearer $gatewayKey" }

$adminKey = $null
if (Test-Path -LiteralPath $adminKeyFile) {
  $adminKey = (Get-Content -LiteralPath $adminKeyFile -Raw).Trim()
  if ([string]::IsNullOrWhiteSpace($adminKey)) { $adminKey = $null }
}
if ($null -eq $adminKey) { $adminKey = New-AdminKey }

$initBody = (@{ username = $adminUsername; user_key = $adminKey } | ConvertTo-Json -Compress)
$init = Invoke-HttpPost "$coreBase/v3/internal/meta/user/init-admin" $initBody $authHeaders
if ($init.StatusCode -eq 200) {
  [IO.File]::WriteAllText($adminKeyFile, $adminKey, (New-Object System.Text.UTF8Encoding($false)))
  Write-Step "admin user created; key saved to .admin-key"
} elseif ($init.StatusCode -eq 409) {
  if (-not (Test-Path -LiteralPath $adminKeyFile)) {
    throw "admin user already exists but .admin-key is missing; reset the core volume or supply the existing key."
  }
  $adminKey = (Get-Content -LiteralPath $adminKeyFile -Raw).Trim()
  Write-Step "admin user already exists; reusing saved .admin-key"
} else {
  throw "init-admin failed with HTTP $($init.StatusCode)"
}

$verifyBody = (@{ user_key = $adminKey } | ConvertTo-Json -Compress)
$verify = Invoke-HttpPost "$coreBase/v3/meta/auth/verify" $verifyBody $authHeaders
if ($verify.StatusCode -ne 200) { throw "admin key verification failed with HTTP $($verify.StatusCode)" }
$masked = if ($adminKey.Length -gt 15) { $adminKey.Substring(0, 11) + '****' + $adminKey.Substring($adminKey.Length - 4) } else { '****' }
Write-Step "admin key verified: $masked"

# ---------------------------------------------------------------------------
# Memory Hub (Panel + Knowledge)
# ---------------------------------------------------------------------------
Ensure-Image $hubImage
Write-Step "starting tdai-memory-hub"
Remove-ContainerIfExists 'tdai-memory-hub'
$hubArgs = @(
  'run','-d','--name','tdai-memory-hub',
  '--restart','unless-stopped',
  '--network','tdai-memory-stack','--network-alias','memory-hub',
  '--add-host','host.docker.internal:host-gateway',
  '-p', "${panelPort}:8125",
  '-p', "${knowledgePort}:8424",
  '-v', "${panelVolume}:/data/knowledge",
  '-e','PANEL_PORT=8125',
  '-e', "PANEL_FEATURE_ANALYTICS_ENABLED=$panelAnalytics",
  '-e','KNOWLEDGE_PORT=8424',
  '-e', "KNOWLEDGE_PUBLIC_BASE_URL=$knowledgePublicBase",
  '-e', "KNOWLEDGE_SERVICE_KEY=$ksKey",
  '-e', "KNOWLEDGE_AUTH_TOKEN=$ksKey",
  '-e','KNOWLEDGE_CLICKHOUSE_ENABLED=false',
  '-e','REMOTE_INSTANCE_ID=default',
  '-e','REMOTE_INSTANCE_NAME=default',
  '-e','REMOTE_INSTANCE_URL=http://memory-core:8420',
  '-e', "REMOTE_INSTANCE_KEY=$serviceToken",
  '-e', "REMOTE_INSTANCE_PROXY_URL=$hubProxyPublicUrl",
  '-e','LLM_MODE=custom',
  '-e', "LLM_PROTOCOL=$memProtocol",
  '-e', "LLM_API_KEY=$memKey",
  '-e', "LLM_BASE_URL=$memBase",
  '-e', "LLM_MODEL=$memModel",
  '-e','KNOWLEDGE_LLM_BINDING_SYNC=0',
  $hubImage
)
& $docker @hubArgs
if ($LASTEXITCODE -ne 0) { throw 'failed to start tdai-memory-hub' }
Wait-Healthy 'tdai-memory-hub' 120

# ---------------------------------------------------------------------------
# Proxy
# ---------------------------------------------------------------------------
Ensure-Image $proxyImage
Write-Step "starting tdai-proxy"
Remove-ContainerIfExists 'tdai-proxy'
$proxyArgs = @(
  'run','-d','--name','tdai-proxy',
  '--restart','unless-stopped',
  '--network','tdai-memory-stack','--network-alias','proxy',
  '--add-host','host.docker.internal:host-gateway',
  '-p', "${proxyPort}:8096",
  '-v', "${proxyConfig}:/data/config.yaml:ro",
  $proxyImage
)
& $docker @proxyArgs
if ($LASTEXITCODE -ne 0) { throw 'failed to start tdai-proxy' }
Wait-Healthy 'tdai-proxy' 90

Write-Host ""
Write-Host "====================================================="
Write-Host "TencentDB Agent Memory is up"
Write-Host "  Panel UI:       http://localhost:$panelPort"
Write-Host "  Knowledge API:  http://localhost:$knowledgePort/docs"
Write-Host "  Memory Core:    http://localhost:$corePort/health"
Write-Host "  Proxy:          http://localhost:$proxyPort/health"
Write-Host "  Admin key file: $adminKeyFile"
Write-Host "====================================================="
Write-Host "Open the Panel and log in with the admin key from the file above."
