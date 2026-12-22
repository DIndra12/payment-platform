# Runs one of the one-off setup tasks and prints its log.
#
#   powershell -ExecutionPolicy Bypass -File .\run-init-task.ps1 -Task db-init        # after the first tf apply
#   powershell -ExecutionPolicy Bypass -File .\run-init-task.ps1 -Task keycloak-init  # after Keycloak is running
#
# Both tasks are idempotent: running them again only reports what already exists.
param(
    [Parameter(Mandatory = $true)][ValidateSet("db-init", "keycloak-init")][string]$Task,
    [string]$Region  = "ap-south-1",
    [string]$Cluster = "payments-dev"
)

$ErrorActionPreference = "Stop"

$subnets = (aws ec2 describe-subnets --region $Region --filters "Name=tag:Name,Values=$Cluster-private-*" `
    --query "Subnets[].SubnetId" --output text --no-cli-pager) -split "\s+" | Where-Object { $_ }
$sg = aws ec2 describe-security-groups --region $Region --filters "Name=group-name,Values=$Cluster-$Task" `
    --query "SecurityGroups[0].GroupId" --output text --no-cli-pager
if (-not $subnets -or -not $sg -or $sg -eq "None") { throw "subnets or security group $Cluster-$Task not found (is the stack deployed?)" }

if ($Task -eq "keycloak-init") {
    $running = aws ecs describe-services --region $Region --cluster $Cluster --services keycloak `
        --query "services[0].runningCount" --output text --no-cli-pager
    if ($running -ne "1") { throw "Keycloak is not running yet (runningCount=$running). Set deploy_services = true, tf apply, wait a few minutes." }
}

# JSON via a file: Windows PowerShell 5.1 mangles quotes in native-command arguments.
$netFile = Join-Path $env:TEMP "ecs-network-$Task.json"
[IO.File]::WriteAllText($netFile, (@{ awsvpcConfiguration = @{ subnets = @($subnets); securityGroups = @($sg); assignPublicIp = "DISABLED" } } | ConvertTo-Json -Depth 4 -Compress))

Write-Host "Starting $Task ..." -ForegroundColor Cyan
$taskArn = aws ecs run-task --region $Region --cluster $Cluster --launch-type FARGATE `
    --task-definition "$Cluster-$Task" --network-configuration "file://$netFile" `
    --query "tasks[0].taskArn" --output text --no-cli-pager
Remove-Item $netFile -ErrorAction SilentlyContinue
if (-not $taskArn -or $taskArn -eq "None") { throw "run-task did not start a task" }
$taskId = ($taskArn -split "/")[-1]

Write-Host "Waiting for task $taskId to finish (1-3 minutes) ..." -ForegroundColor Cyan
aws ecs wait tasks-stopped --region $Region --cluster $Cluster --tasks $taskArn --no-cli-pager

$exit = aws ecs describe-tasks --region $Region --cluster $Cluster --tasks $taskArn `
    --query "tasks[0].containers[0].exitCode" --output text --no-cli-pager
$json = aws logs get-log-events --region $Region --log-group-name "/ecs/$Cluster/$Task" `
    --log-stream-name "ecs/$Task/$taskId" --start-from-head --output json --no-cli-pager
($json -join "`n" | ConvertFrom-Json).events | ForEach-Object { $_.message }

if ($exit -eq "0") { Write-Host "$Task finished OK" -ForegroundColor Green }
else {
    $reason = aws ecs describe-tasks --region $Region --cluster $Cluster --tasks $taskArn --query "tasks[0].stoppedReason" --output text --no-cli-pager
    Write-Host "$Task failed (exit code $exit): $reason" -ForegroundColor Red; exit 1
}
