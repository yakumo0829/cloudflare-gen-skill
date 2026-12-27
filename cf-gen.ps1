<#
.SYNOPSIS
  Cloudflare Workers AI 圖生（多帳號自動切換）。
.DESCRIPTION
  依序嘗試環境變數中的帳號組：
    1: CF_API_TOKEN / CF_ACCOUNT_ID（亦接受 CF_API_TOKEN_1 / CF_ACCOUNT_ID_1）
    2..5: CF_API_TOKEN_N / CF_ACCOUNT_ID_N
  某帳號回額度用盡（daily free allocation / neurons / code 4006）→ 自動切下一個帳號。
  任何 API 失敗也會試下一個帳號（仍全部失敗才以非 0 結束）；絕不印出 token／account id。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File cf-gen.ps1 -Prompt "a cat" -OutPath C:\temp\cat.jpg
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File cf-gen.ps1 -Prompt "a cat" -OutPath C:\temp\cat.jpg -Model '@cf/black-forest-labs/flux-1-schnell'
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Prompt,
  [Parameter(Mandatory = $true)][string]$OutPath,
  [string]$Model = '@cf/black-forest-labs/flux-1-schnell'
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Get-CfEnv([string]$Name) {
  foreach ($scope in 'Process', 'User', 'Machine') {
    $v = [Environment]::GetEnvironmentVariable($Name, $scope)
    if (-not [string]::IsNullOrWhiteSpace($v)) { return $v.Trim() }
  }
  # 備援：技能目錄內的 .env（KEY=value，一行一組；值不印出）
  $envFile = Join-Path $PSScriptRoot '.env'
  if (Test-Path -LiteralPath $envFile) {
    foreach ($line in [System.IO.File]::ReadAllLines($envFile)) {
      $t = $line.Trim()
      if ($t -like "$Name=*") { return $t.Substring($Name.Length + 1).Trim().Trim('"').Trim("'") }
    }
  }
  return $null
}

$accounts = @()
for ($i = 1; $i -le 5; $i++) {
  $tok = Get-CfEnv "CF_API_TOKEN_$i"
  $acc = Get-CfEnv "CF_ACCOUNT_ID_$i"
  if ($i -eq 1) {
    if (-not $tok) { $tok = Get-CfEnv 'CF_API_TOKEN' }
    if (-not $acc) { $acc = Get-CfEnv 'CF_ACCOUNT_ID' }
  }
  if ($tok -and $acc) { $accounts += [pscustomobject]@{ Index = $i; Token = $tok; Account = $acc } }
}
if ($accounts.Count -eq 0) {
  throw '找不到任何 Cloudflare 帳號環境變數（CF_API_TOKEN/CF_ACCOUNT_ID 或 _2…_5）。'
}

$dir = Split-Path -Parent $OutPath
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

$bodyObj = @{ prompt = $Prompt }
$json = $bodyObj | ConvertTo-Json -Compress
$tmpTag = [System.IO.Path]::GetRandomFileName()
$reqFile = Join-Path $env:TEMP "cf-req-$tmpTag.json"
$respFile = Join-Path $env:TEMP "cf-resp-$tmpTag.json"
[System.IO.File]::WriteAllText($reqFile, $json, [System.Text.UTF8Encoding]::new($false))

$errors = @()
try {
  foreach ($a in $accounts) {
    $url = "https://api.cloudflare.com/client/v4/accounts/$($a.Account)/ai/run/$Model"
    curl.exe -s --max-time 180 -X POST $url -H "Authorization: Bearer $($a.Token)" -H 'Content-Type: application/json' -d "@$reqFile" -o $respFile
    $raw = [System.IO.File]::ReadAllText($respFile)
    try { $resp = $raw | ConvertFrom-Json } catch { $resp = $null }
    if ($resp -and $resp.success -and $resp.result.image) {
      [System.IO.File]::WriteAllBytes($OutPath, [System.Convert]::FromBase64String([string]$resp.result.image))
      $len = (Get-Item -LiteralPath $OutPath).Length
      Write-Output ("OK account={0} bytes={1} out={2}" -f $a.Index, $len, $OutPath)
      return
    }
    $msg = ''
    if ($resp -and $resp.errors) {
      $msg = (($resp.errors | ForEach-Object { "$($_.code): $($_.message)" }) -join ' | ')
    } else {
      $msg = 'non-JSON response: ' + $raw.Substring(0, [Math]::Min(300, $raw.Length))
    }
    $isQuota = $msg -match 'daily free allocation|used up|neurons|quota|4006|limit reached'
    $kind = if ($isQuota) { 'quota' } else { 'api-error' }
    $errors += "account $($a.Index) [$kind] $msg"
    Write-Output ("account {0}: {1} -> try next" -f $a.Index, $kind)
  }
} finally {
  Remove-Item -LiteralPath $reqFile, $respFile -Force -ErrorAction SilentlyContinue
}
throw ("all accounts failed:`n" + ($errors -join "`n"))
