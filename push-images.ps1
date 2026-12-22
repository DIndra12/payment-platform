# Builds every service image from the local working copy and pushes it to ECR.
# Run from anywhere:  powershell -ExecutionPolicy Bypass -File .\push-images.ps1
param(
    [string]$Region   = "ap-south-1",
    [string]$Registry = "498529855507.dkr.ecr.ap-south-1.amazonaws.com",
    [string]$Tag      = "latest"
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot   # repo root: the Dockerfiles need the parent pom.xml

$services = 'api-gateway-service','account-service','fraud-service','payment-service','notification-service','transaction-history-service'

Write-Host "Logging in to $Registry ..." -ForegroundColor Cyan
aws ecr get-login-password --region $Region | docker login --username AWS --password-stdin $Registry
if ($LASTEXITCODE -ne 0) { throw "docker login failed (is Docker Desktop running?)" }

foreach ($s in $services) {
    $image = "$Registry/payments/${s}:$Tag"
    Write-Host ""
    Write-Host "=== BUILD $image" -ForegroundColor Cyan
    docker build -f "$s/Dockerfile" -t $image .
    if ($LASTEXITCODE -ne 0) { throw "build failed: $s" }

    Write-Host "=== PUSH  $image" -ForegroundColor Cyan
    docker push $image
    if ($LASTEXITCODE -ne 0) { throw "push failed: $s" }
}

Write-Host ""
Write-Host "Images in ECR:" -ForegroundColor Cyan
# Windows PowerShell 5.1 turns a native command's stderr into a terminating error under "Stop";
# a missing tag is an expected answer here, not a failure of the script.
$ErrorActionPreference = "Continue"
$missing = 0
foreach ($s in $services) {
    # Ask for the tag directly. (Docker Desktop also pushes untagged attestation manifests,
    # so listing all images and filtering on imageTags breaks on those.)
    $pushed = aws ecr describe-images --region $Region --repository-name "payments/$s" --image-ids "imageTag=$Tag" --query "imageDetails[0].imagePushedAt" --output text --no-cli-pager 2>$null
    if ($LASTEXITCODE -eq 0 -and $pushed) {
        "{0,-30} {1}  pushed {2}" -f $s, $Tag, $pushed
    } else {
        "{0,-30} MISSING" -f $s
        $missing++
    }
}

if ($missing -eq 0) { Write-Host "ALL PUSHED" -ForegroundColor Green }
else { Write-Host "$missing image(s) missing in ECR" -ForegroundColor Red; exit 1 }
