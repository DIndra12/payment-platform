# Runs read-only SQL against Aurora (private subnets) using the existing db-init ECS task,
# then prints the result from its CloudWatch log.
#
#   powershell -ExecutionPolicy Bypass -File .\query-db-aws.ps1
#   powershell -ExecutionPolicy Bypass -File .\query-db-aws.ps1 -Database payment_db -Sql "SELECT id, status, amount FROM payments ORDER BY created_at DESC LIMIT 10"
#
# Sessions are forced read-only (default_transaction_read_only=on), so a typo cannot change data.
param(
    [string]$Database = "account_db",
    [string[]]$Sql = @(
        "SELECT id, owner_name, balance, version FROM accounts ORDER BY owner_name",
        "SELECT account_id, entry_type, amount, reference_id, created_at FROM ledger_entries ORDER BY created_at DESC LIMIT 20"
    ),
    [string]$Region  = "ap-south-1",
    [string]$Cluster = "payments-dev",
    # Empty = look up by name (IDs change every time the stack is rebuilt).
    [string]$Subnets = "",
    [string]$SecurityGroup = ""
)

$ErrorActionPreference = "Stop"

if (-not $Subnets) {
    $Subnets = (aws ec2 describe-subnets --region $Region --filters "Name=tag:Name,Values=$Cluster-private-*" `
        --query "Subnets[].SubnetId" --output text --no-cli-pager) -replace "\s+", ","
    if (-not $Subnets -or $Subnets -eq "None") { throw "no private subnets named $Cluster-private-* found (is the stack deployed?)" }
}
if (-not $SecurityGroup) {
    $SecurityGroup = aws ec2 describe-security-groups --region $Region --filters "Name=group-name,Values=$Cluster-db-init" `
        --query "SecurityGroups[0].GroupId" --output text --no-cli-pager
    if (-not $SecurityGroup -or $SecurityGroup -eq "None") { throw "security group $Cluster-db-init not found (is the stack deployed?)" }
}

$command = @("psql", "-v", "ON_ERROR_STOP=1")
foreach ($q in $Sql) { $command += @("-c", $q) }

$overrides = @{
    containerOverrides = @(@{
        name        = "db-init"
        command     = $command
        environment = @(
            @{ name = "PGDATABASE"; value = $Database },
            @{ name = "PGOPTIONS";  value = "-c default_transaction_read_only=on" }
        )
    })
} | ConvertTo-Json -Depth 6 -Compress

$net = @{ awsvpcConfiguration = @{
    subnets = $Subnets -split ","; securityGroups = @($SecurityGroup); assignPublicIp = "DISABLED" } } | ConvertTo-Json -Depth 4 -Compress

# Pass JSON through files: Windows PowerShell 5.1 mangles quotes in native-command arguments.
$ovFile  = Join-Path $env:TEMP "ecs-overrides.json"
$netFile = Join-Path $env:TEMP "ecs-network.json"
[IO.File]::WriteAllText($ovFile, $overrides)
[IO.File]::WriteAllText($netFile, $net)

Write-Host "Starting query task on $Database ..." -ForegroundColor Cyan
$taskArn = aws ecs run-task --region $Region --cluster $Cluster --launch-type FARGATE `
    --task-definition "$Cluster-db-init" --network-configuration "file://$netFile" `
    --overrides "file://$ovFile" --query "tasks[0].taskArn" --output text --no-cli-pager
if (-not $taskArn -or $taskArn -eq "None") { throw "run-task did not start a task" }
$taskId = ($taskArn -split "/")[-1]

Write-Host "Waiting for task $taskId to finish (about 1 minute) ..." -ForegroundColor Cyan
aws ecs wait tasks-stopped --region $Region --cluster $Cluster --tasks $taskArn --no-cli-pager

$exit = aws ecs describe-tasks --region $Region --cluster $Cluster --tasks $taskArn `
    --query "tasks[0].containers[0].exitCode" --output text --no-cli-pager

$json = aws logs get-log-events --region $Region --log-group-name "/ecs/$Cluster/db-init" `
    --log-stream-name "ecs/db-init/$taskId" --start-from-head --output json --no-cli-pager
($json -join "`n" | ConvertFrom-Json).events | ForEach-Object { $_.message }

Remove-Item $ovFile, $netFile -ErrorAction SilentlyContinue
if ($exit -ne "0") { Write-Host "Query task exited with code $exit" -ForegroundColor Red; exit 1 }
