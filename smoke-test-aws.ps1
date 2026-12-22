# End-to-end smoke test against the AWS deployment.
# Run from the repo root:  powershell -ExecutionPolicy Bypass -File .\smoke-test-aws.ps1
param(
    [string]$Region    = "ap-south-1",
    # Empty = look up the ALB by name (its DNS name changes every time the stack is rebuilt).
    [string]$BaseUrl   = "",
    [string]$SecretId  = "payments/dev/keycloak/test-user-password",
    [string]$Username  = "test-user",
    [string]$AlbName   = "payments-dev-alb"
)

$ErrorActionPreference = "Stop"
if (-not $BaseUrl) {
    $dns = aws elbv2 describe-load-balancers --region $Region --names $AlbName --query "LoadBalancers[0].DNSName" --output text --no-cli-pager
    if (-not $dns -or $dns -eq "None") { throw "load balancer $AlbName not found (is the stack deployed?)" }
    $BaseUrl = "http://$dns"
}
$payer = "11111111-1111-1111-1111-111111111111"
$payee = "22222222-2222-2222-2222-222222222222"

function Step($text) { Write-Host ""; Write-Host "=== $text" -ForegroundColor Cyan }
function Fail($text, $err) {
    Write-Host "FAILED: $text" -ForegroundColor Red
    if ($err.Exception.Response) { Write-Host ("HTTP " + [int]$err.Exception.Response.StatusCode) -ForegroundColor Red }
    Write-Host $err.Exception.Message -ForegroundColor Red
    exit 1
}

Step "0. Your public IP (must match alb_ingress_cidrs in terraform.tfvars)"
(Invoke-RestMethod https://checkip.amazonaws.com -TimeoutSec 10).Trim()

Step "1. Gateway health: $BaseUrl/actuator/health"
try { (Invoke-RestMethod "$BaseUrl/actuator/health" -TimeoutSec 15).status }
catch {
    $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
    if ($code -eq 503) {
        Write-Host "FAILED: HTTP 503 - the ALB has no running gateway task." -ForegroundColor Red
        Write-Host "The app is probably paused (deploy_services = false) or still starting. Set deploy_services = true, tf apply, wait 5-8 min." -ForegroundColor Red
        exit 1
    }
    Fail "ALB/gateway not reachable. If this timed out, your IP probably changed: update alb_ingress_cidrs and run tf apply." $_
}

Step "2. Test-user password from Secrets Manager"
# Run the CLI in a background job with a timeout, so a stuck call reports instead of hanging.
$job = Start-Job -ScriptBlock {
    param($r, $id)
    $out = & aws secretsmanager get-secret-value --region $r --secret-id $id --query SecretString --output text --no-cli-pager 2>&1
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = ($out | Out-String).Trim() }
} -ArgumentList $Region, $SecretId
if (-not (Wait-Job $job -Timeout 30)) {
    Stop-Job $job; Remove-Job $job -Force
    Write-Host "FAILED: 'aws secretsmanager get-secret-value' did not answer within 30s." -ForegroundColor Red
    Write-Host "Run it directly in this window to see what it is waiting for:" -ForegroundColor Red
    Write-Host "  aws secretsmanager get-secret-value --region $Region --secret-id $SecretId --query SecretString --output text --no-cli-pager"
    exit 1
}
$res = Receive-Job $job; Remove-Job $job -Force
if ($res.Code -ne 0 -or -not $res.Out) {
    Write-Host "FAILED: could not read secret $SecretId (exit $($res.Code)):" -ForegroundColor Red
    Write-Host $res.Out
    exit 1
}
$pw = $res.Out
"ok (length $($pw.Length))"

Step "3. Keycloak token"
try {
    $tok = (Invoke-RestMethod -Method Post -Uri "$BaseUrl/realms/payment-platform/protocol/openid-connect/token" `
        -ContentType 'application/x-www-form-urlencoded' `
        -Body @{ grant_type = 'password'; client_id = 'payment-api'; username = $Username; password = $pw } -TimeoutSec 20).access_token
    "ok"
} catch { Fail "token request. 404 = realm not created yet (run keycloak_init_command); 401 = wrong password." $_ }
$h = @{ Authorization = "Bearer $tok" }

Step "4. Balance before"
try { $before = (Invoke-RestMethod "$BaseUrl/api/v1/accounts/$payer/balance" -Headers $h -TimeoutSec 20).balance; "balance: $before" }
catch { Fail "balance" $_ }

Step "5. Create payment of 200.00"
$body = "{""payerAccountId"":""$payer"",""payeeAccountId"":""$payee"",""amount"":100.00,""currency"":""INR""}"
try {
    $pay = Invoke-RestMethod -Method Post -Uri "$BaseUrl/api/v1/payments" `
        -Headers ($h + @{ 'Idempotency-Key' = [guid]::NewGuid().ToString() }) `
        -ContentType 'application/json' -Body $body -TimeoutSec 30
    "paymentId: $($pay.paymentId)  status: $($pay.status)"
} catch { Fail "payment" $_ }

Step "6. Balance after"
try { $after = (Invoke-RestMethod "$BaseUrl/api/v1/accounts/$payer/balance" -Headers $h -TimeoutSec 20).balance; "balance: $before -> $after" }
catch { Fail "balance after" $_ }

Step "7. Transaction history (outbox -> MSK -> transaction-history-service)"
$tx = $null
for ($i = 1; $i -le 12; $i++) {
    try { $tx = Invoke-RestMethod "$BaseUrl/api/v1/transactions/$($pay.paymentId)" -Headers $h -TimeoutSec 20; break }
    catch { Start-Sleep 5 }
}
if (-not $tx) { Write-Host "FAILED: payment not in history after 60s (check notification/transaction-history and payment-service logs)" -ForegroundColor Red; exit 1 }
"status: $($tx.status)  events: $($tx.eventsSeen)"

Write-Host ""
Write-Host "SMOKE TEST PASSED" -ForegroundColor Green
