param(
    [string]$Version = "1.0.3",
    [string]$Registry = "docker-registry.vertech.eu",
    [string]$ImageName = "tracy/tracy"
)

$ErrorActionPreference = "Stop"
$FullImage = "$Registry/$ImageName"

Write-Host "=== Build & push cross-plateforme : $FullImage`:$Version ===" -ForegroundColor Cyan

# Verification pre-build : les binaires doivent exister dans le contexte
foreach ($arch in @("amd64", "arm64")) {
    if (-not (Test-Path "TracyServer-$arch")) {
        throw "Binaire manquant : TracyServer-$arch (lance build.ps1 -Arch $arch d'abord)"
    }
    if (-not (Test-Path "TracyServer-$arch.sha256")) {
        throw "Hash manquant : TracyServer-$arch.sha256 (lance build.ps1 -Arch $arch d'abord)"
    }
}

docker login $Registry
if ($LASTEXITCODE -ne 0) { throw "Echec du login sur $Registry" }

docker buildx inspect multiarch *> $null
if ($LASTEXITCODE -ne 0) {
    docker buildx create --name multiarch --driver docker-container --use
} else {
    docker buildx use multiarch
}

docker buildx build `
    --platform linux/amd64,linux/arm64 `
    -t "$FullImage`:$Version" `
    --push `
    .

if ($LASTEXITCODE -ne 0) { throw "Echec du build multi-arch" }

Write-Host "`n=== Verification du manifest ===" -ForegroundColor Cyan
docker buildx imagetools inspect "$FullImage`:$Version"

Write-Host "`nTermine : $FullImage`:$Version pousse pour amd64 + arm64." -ForegroundColor Green