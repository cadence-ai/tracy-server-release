#requires -Version 5.1
<#
.SYNOPSIS
    Test end-to-end de l'API Tracy (voir openapi.yaml).

.DESCRIPTION
    Appelle toutes les routes de l'API dans un ordre qui respecte les
    dependances : liste -> creation -> utilisation -> suppression.
    Affiche PASS / FAIL / SKIP par route et un resume final.
    Code de sortie 1 si au moins un FAIL.

    Utilise System.Net.Http.HttpClient directement (pas Invoke-WebRequest) :
    - Invoke-WebRequest en Windows PowerShell 5.1 interdit un corps sur
      GET/HEAD ("Impossible d'envoyer un corps de contenu avec ce type
      de verbe"), or plusieurs routes de l'API (listFiles, getAgentByName,
      listConversations, listMessages) sont des GET avec body JSON.
    - Le multipart (uploadFile) fonctionne ainsi sur PS 5.1 et 7+.

.NOTES
    AUTH : token envoye dans l'en-tete "Authorization: Bearer <token>".
    Routes publiques (pas d'auth) : "/" et "/docs/*".

    Les routes upload / chat / extract necessitent Ollama + Qdrant operationnels
    ET les modeles reellement pulles sur Ollama (verifie GET /model : si vide,
    /chat et /extract echoueront cote Ollama meme si l'agent est bien cree).
    Utilise -SkipInference pour ne tester que la couche HTTP/DB.

.EXAMPLE
    .\test.ps1
    .\test.ps1 -BaseUrl "https://ton-domaine.com" -SkipInference
    .\test.ps1 -IncludeModelDownload -LlmModel llama3.2 -EmbeddingModel nomic-embed-text
#>

[CmdletBinding()]
param(
    [string]$BaseUrl         = "http://localhost:9090",
    [string]$Token           = "uRuROsQGDg7kvzcsjeEe5K0SVySaG399mjR2HkcuCSQ=",
    [string]$LlmModel        = "",   # auto-detecte depuis GET /model si vide
    [string]$EmbeddingModel  = "",   # auto-detecte depuis GET /model si vide
    [switch]$SkipInference,          # saute upload / chat / extract
    [switch]$IncludeModelDownload,   # inclut POST /model/download (long)
    [switch]$IncludeModelDelete,     # inclut DELETE /model (destructif)
    [int]$TimeoutSec         = 120
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

# ─── Client HTTP partage ────────────────────────────────────────────────────────
$script:Client = [System.Net.Http.HttpClient]::new()
$script:Client.Timeout = [TimeSpan]::FromSeconds([Math]::Max($TimeoutSec, 900))
$script:Client.DefaultRequestHeaders.Authorization =
    [System.Net.Http.Headers.AuthenticationHeaderValue]::new("Bearer", $Token)

# ─── Etat partage entre les etapes ────────────────────────────────────────────
$script:Results   = New-Object System.Collections.ArrayList
$stamp            = Get-Date -Format 'yyyyMMdd_HHmmss'
$collectionName   = "test_col_$stamp"
$agentName        = "test_agent_$stamp"
$extractorName    = "test_extractor_$stamp"
$uploadedFileName = $null
$ragAgentId       = $null
$extractorId      = $null
$conversationId   = $null

# ─── Client HTTP (bas niveau, contourne les restrictions GET+body de PS 5.1) ───
function Invoke-Api {
    param(
        [string]$Method,
        [string]$Path,
        $Body = $null
    )
    $uri = "$BaseUrl$Path"
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $uri)
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 10
        $req.Content = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, "application/json")
    }
    try {
        $resp = $script:Client.SendAsync($req).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        return [pscustomobject]@{ Status = [int]$resp.StatusCode; Body = $text }
    }
    catch {
        return [pscustomobject]@{ Status = $null; Body = $_.Exception.Message }
    }
    finally { $req.Dispose() }
}

function Invoke-ApiUpload {
    param(
        [string]$Path,
        [hashtable]$Fields,
        [string]$FilePath,
        [string]$FileFieldName = "file"
    )
    $uri = "$BaseUrl$Path"
    $mp  = [System.Net.Http.MultipartFormDataContent]::new()
    try {
        foreach ($k in $Fields.Keys) {
            $mp.Add([System.Net.Http.StringContent]::new([string]$Fields[$k]), $k)
        }
        $bytes = [System.IO.File]::ReadAllBytes($FilePath)
        $fc = [System.Net.Http.ByteArrayContent]::new($bytes)
        $fc.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new("application/octet-stream")
        $mp.Add($fc, $FileFieldName, (Split-Path $FilePath -Leaf))

        $resp = $script:Client.PostAsync($uri, $mp).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        return [pscustomobject]@{ Status = [int]$resp.StatusCode; Body = $text }
    }
    catch {
        return [pscustomobject]@{ Status = $null; Body = $_.Exception.Message }
    }
    finally { $mp.Dispose() }
}

# ─── Journalisation ──────────────────────────────────────────────────────────
function Record {
    param([string]$Name, [string]$Verb, [bool]$Ok, $Status, [string]$Body, [string]$State = $null)
    $tag = if ($State) { $State } elseif ($Ok) { 'PASS' } else { 'FAIL' }
    $color = switch ($tag) { 'PASS' {'Green'} 'FAIL' {'Red'} default {'DarkYellow'} }
    $short = ''
    if ($Body) {
        $short = ($Body -replace '\s+', ' ').Trim()
        if ($short.Length -gt 140) { $short = $short.Substring(0, 140) + '...' }
    }
    Write-Host ("[{0}] {1,-45} -> {2}" -f $tag, $Verb, $Status) -ForegroundColor $color
    if ($short) { Write-Host ("        {0}" -f $short) -ForegroundColor DarkGray }
    [void]$script:Results.Add([pscustomobject]@{ Name=$Name; Result=$tag })
}

function Step {
    param(
        [string]$Name,
        [string]$Method,
        [string]$Path,
        $Body = $null,
        [int[]]$Expect = @(200)
    )
    $r = Invoke-Api -Method $Method -Path $Path -Body $Body
    $ok = ($null -ne $r.Status) -and ($Expect -contains $r.Status)
    Record -Name $Name -Verb "$Method $Path" -Ok $ok -Status $r.Status -Body $r.Body
    return $r
}

function Skip {
    param([string]$Name, [string]$Verb, [string]$Reason)
    Record -Name $Name -Verb $Verb -Ok $false -Status '-' -Body $Reason -State 'SKIP'
}

function Get-Result {
    param([string]$Body)
    try { return ($Body | ConvertFrom-Json).result } catch { return $null }
}

# ═══════════════════════════════════════════════════════════════════════════════
Write-Host "`n=== Test API Tracy @ $BaseUrl ===`n" -ForegroundColor Cyan

# ─── MODEL ──────────────────────────────────────────────────────────────────
$r = Step "listModels" GET "/model"
$modelList = @()
if ($r.Status -eq 200) { $modelList = @(Get-Result $r.Body) }

if (-not $EmbeddingModel) {
    $EmbeddingModel = ($modelList | Where-Object { $_ -match 'embed' } | Select-Object -First 1)
    if (-not $EmbeddingModel) { $EmbeddingModel = 'nomic-embed-text' }
}
if (-not $LlmModel) {
    $LlmModel = ($modelList | Where-Object { $_ -notmatch 'embed' } | Select-Object -First 1)
    if (-not $LlmModel) { $LlmModel = 'llama3.2' }
}
Write-Host ("        modeles: LLM='{0}' embedding='{1}'" -f $LlmModel, $EmbeddingModel) -ForegroundColor DarkGray
if ($modelList.Count -eq 0) {
    Write-Host "        ATTENTION: aucun modele present sur Ollama -> /chat et /extract vont probablement echouer" -ForegroundColor Yellow
}
Write-Host ""

# ─── COLLECTION ───────────────────────────────────────────────────────────────
Step "listCollections"  GET    "/collection" | Out-Null
Step "createCollection" POST   "/collection" @{ name = $collectionName; size = 768 } | Out-Null   # SSE -> 200 en fin de flux
Step "listFiles(empty)" GET    "/collection/file" @{ collection = $collectionName } | Out-Null

# ─── UPLOAD (multipart) ────────────────────────────────────────────────────────
if ($SkipInference) {
    Skip "uploadFile" "POST /collection/file" "SkipInference"
}
else {
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "tracy_test_$stamp.txt"
    "Contrat signe le 01/01/2024 entre Dupont et Martin pour la somme de 5000 euros. Conges payes : 25 jours par an." |
        Set-Content -Path $tmp -Encoding UTF8
    $uploadedFileName = Split-Path $tmp -Leaf

    $r = Invoke-ApiUpload -Path "/collection/file" -Fields @{ collection = $collectionName; model = $EmbeddingModel } -FilePath $tmp
    $ok = ($r.Status -eq 200)
    Record "uploadFile" "POST /collection/file" $ok $r.Status $r.Body
    if (-not $ok) { $uploadedFileName = $null }
    Remove-Item $tmp -ErrorAction SilentlyContinue

    Step "listFiles(after)" GET "/collection/file" @{ collection = $collectionName } | Out-Null
}

# ─── AGENT ───────────────────────────────────────────────────────────────────
Step "listAgents" GET "/agent" | Out-Null

$r = Step "createAgent" POST "/agent/agent" @{
    name            = $agentName
    role            = "Tu es un assistant de test. Reponds de facon concise."
    folder          = $collectionName
    model           = $LlmModel
    embedding_model = $EmbeddingModel
} -Expect @(200)
if ($r.Status -eq 200) { $ragAgentId = (Get-Result $r.Body).id }
if (-not $ragAgentId) { $ragAgentId = (Get-Result $r.Body).ID }   # tolere PascalCase cote serveur

$extractorFormat = @'
{
  "date":    { "type": "string" },
  "montant": { "type": "number" }
}
'@
$r = Step "createExtractor" POST "/agent/extractor" @{
    name   = $extractorName
    role   = "Tu extrais les informations cles d'un texte. Retourne uniquement le JSON demande."
    model  = $LlmModel
    format = $extractorFormat
} -Expect @(200)
if ($r.Status -eq 200) {
    $extractorId = (Get-Result $r.Body).id
    if (-not $extractorId) { $extractorId = (Get-Result $r.Body).ID }
}

Step "getAgentByName" GET "/agent/name" @{ name = $agentName } | Out-Null

# ─── CONVERSATION ──────────────────────────────────────────────────────────────
if ($ragAgentId) {
    Step "listConversations" GET "/conversation" @{ agent_id = $ragAgentId } | Out-Null
    $r = Step "createConversation" POST "/conversation" @{ agent_id = $ragAgentId }
    if ($r.Status -eq 200) {
        $conversationId = (Get-Result $r.Body).id
        if (-not $conversationId) { $conversationId = (Get-Result $r.Body).ID }
    }
}
else {
    Skip "listConversations"  "GET /conversation"  "agent RAG non cree"
    Skip "createConversation" "POST /conversation" "agent RAG non cree"
}

# ─── MESSAGE ─────────────────────────────────────────────────────────────────
if ($conversationId) {
    Step "listMessages" GET "/message" @{ conversation_id = $conversationId } | Out-Null
}
else {
    Skip "listMessages" "GET /message" "conversation non creee"
}

# ─── INFERENCE ───────────────────────────────────────────────────────────────
if ($SkipInference) {
    Skip "chat"    "POST /chat"    "SkipInference"
    Skip "extract" "POST /extract" "SkipInference"
}
else {
    if ($ragAgentId -and $conversationId) {
        Step "chat" POST "/chat" @{
            agent_id        = $ragAgentId
            conversation_id = $conversationId
            prompt          = "Bonjour, resume en une phrase."
            limit           = 5
        } | Out-Null   # SSE : bloque jusqu'a fin du flux
    }
    else { Skip "chat" "POST /chat" "agent/conversation manquant" }

    if ($extractorId) {
        Step "extract" POST "/extract" @{
            agent_id = $extractorId
            text     = "Contrat signe le 01/01/2024 pour la somme de 5000 euros."
            nb       = 3
        } -Expect @(200, 422) | Out-Null   # 422 tolere : depend du modele
    }
    else { Skip "extract" "POST /extract" "extracteur non cree" }
}

# ─── MODEL DOWNLOAD (optionnel) ─────────────────────────────────────────────────
if ($IncludeModelDownload) {
    Step "downloadModel" POST "/model/download" @{ model = $LlmModel } | Out-Null
}
else {
    Skip "downloadModel" "POST /model/download" "utilise -IncludeModelDownload"
}

# ═══ NETTOYAGE : suppression dans l'ordre inverse des dependances ═══════════════
Write-Host "`n--- Nettoyage ---" -ForegroundColor Cyan

if ($uploadedFileName) {
    Step "deleteFile" DELETE "/collection/file" @{ collection = $collectionName; name = $uploadedFileName } | Out-Null
}
else { Skip "deleteFile" "DELETE /collection/file" "aucun fichier uploade" }

if ($conversationId) {
    Step "deleteConversation" DELETE "/conversation" @{ conversation_id = $conversationId } | Out-Null
}
else { Skip "deleteConversation" "DELETE /conversation" "conversation non creee" }

if ($ragAgentId)   { Step "deleteAgent(RAG)"       DELETE "/agent" @{ id = $ragAgentId } | Out-Null }
else               { Skip "deleteAgent(RAG)"       "DELETE /agent" "agent non cree" }
if ($extractorId)  { Step "deleteAgent(extractor)" DELETE "/agent" @{ id = $extractorId } | Out-Null }
else               { Skip "deleteAgent(extractor)" "DELETE /agent" "extracteur non cree" }

Step "deleteCollection" DELETE "/collection" @{ name = $collectionName } | Out-Null

if ($IncludeModelDelete) {
    Step "deleteModel" DELETE "/model" @{ model = $LlmModel } | Out-Null
}
else {
    Skip "deleteModel" "DELETE /model" "destructif : utilise -IncludeModelDelete"
}

$script:Client.Dispose()

# ─── RESUME ──────────────────────────────────────────────────────────────────
$pass = ($script:Results | Where-Object Result -eq 'PASS').Count
$fail = ($script:Results | Where-Object Result -eq 'FAIL').Count
$skip = ($script:Results | Where-Object Result -eq 'SKIP').Count

Write-Host "`n=== Resume ===" -ForegroundColor Cyan
Write-Host ("PASS: {0}   FAIL: {1}   SKIP: {2}" -f $pass, $fail, $skip) `
    -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })

if ($fail) {
    Write-Host "`nEchecs :" -ForegroundColor Red
    $script:Results | Where-Object Result -eq 'FAIL' | ForEach-Object { Write-Host "  - $($_.Name)" -ForegroundColor Red }
    exit 1
}
exit 0