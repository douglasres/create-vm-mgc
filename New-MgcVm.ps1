#Requires -Version 5.1
<#
.SYNOPSIS
    Criação interativa de VMs na Magalu Cloud (MGC) via CLI "mgc".

.DESCRIPTION
    Menu interativo para:
      - Criar VM (nome, VPC, subnet, security group, imagem, machine type/shape,
        IP público, chave SSH e zona de disponibilidade opcionais)
      - Listar VMs, imagens, machine types, VPCs, subnets, security groups e chaves SSH
      - Trocar de região

    Toda operação de listagem é [LEITURA]. A criação de VM é [BAIXO IMPACTO]
    (não causa indisponibilidade, mas gera custo; rollback = excluir a VM criada).

.PARAMETER Region
    Região MGC inicial: br-se1 (padrão), br-ne1 ou br-mgl1. Pode ser trocada no menu.

.PARAMETER DryRun
    Monta e exibe o comando de criação, mas NÃO executa.

.PARAMETER NoWait
    Não acompanha o status da VM após o create.

.PARAMETER UseApiKeyEnv
    Usa a API key da variável de ambiente MGC_API_KEY (--api-key) em vez da sessão
    do "mgc auth login". A chave nunca é exibida (é mascarada no log/tela).

.PARAMETER DebugJson
    Exibe o JSON bruto de cada resposta do mgc (diagnóstico de campos/colunas vazias).

.PARAMETER WaitTimeoutMinutes
    Tempo máximo acompanhando o status da VM até "running". Padrão: 10.

.EXAMPLE
    pwsh ./New-MgcVm.ps1
.EXAMPLE
    pwsh ./New-MgcVm.ps1 -Region br-ne1 -DryRun

.NOTES
    Pré-requisitos:
      - Windows PowerShell 5.1 ou PowerShell 7+ (arquivo salvo em UTF-8 com BOM: obrigatório no 5.1)
      - CLI mgc instalada e no PATH
      - Autenticado: "mgc auth login" (ou -UseApiKeyEnv com $env:MGC_API_KEY)
    Repositório: https://github.com/douglasres/create-vm-mgc
#>
[CmdletBinding()]
param(
    [ValidateSet('br-se1', 'br-ne1', 'br-mgl1')]
    [string]$Region = 'br-se1',
    [switch]$DryRun,
    [switch]$NoWait,
    [switch]$UseApiKeyEnv,
    [ValidateRange(1, 60)]
    [int]$WaitTimeoutMinutes = 10,
    [switch]$DebugJson
)
$script:DebugJson = [bool]$DebugJson

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Passagem de argumentos para executável nativo:
#   pwsh 7.3+ → modo Standard preserva aspas do JSON
#   5.1 / 7.0-7.2 → modo legado, o script escapa as aspas manualmente (ver Invoke-Mgc)
$script:LegacyArgPassing = $PSVersionTable.PSVersion -lt [version]'7.3'
if (-not $script:LegacyArgPassing) { $PSNativeCommandArgumentPassing = 'Standard' }

# mgc emite UTF-8; no console do Windows o padrão é CP850/1252 (acentos quebram)
$script:OrigOutputEncoding = [Console]::OutputEncoding
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$script:Region  = $Region
$script:Regions = @('br-se1', 'br-ne1', 'br-mgl1')

#region ── Utilitários de saída ───────────────────────────────────────────────

function Write-Title([string]$Text) {
    Write-Host ''
    Write-Host ('═' * 70) -ForegroundColor DarkRed
    Write-Host "  $Text" -ForegroundColor Red
    Write-Host ('═' * 70) -ForegroundColor DarkRed
}
function Write-Info([string]$Text) { Write-Host "[i] $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "[OK] $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host "[!] $Text" -ForegroundColor Yellow }
function Write-Err([string]$Text)  { Write-Host "[X] $Text" -ForegroundColor Red }

class MgcCancelException : System.Exception {
    MgcCancelException() : base('Operação cancelada pelo usuário.') {}
}

#endregion

#region ── Wrapper da CLI mgc ─────────────────────────────────────────────────

function Resolve-Exe {
    <#
      Caminho completo de um executável: PATH → pasta atual → pasta do script.
      -ErrorAction Ignore evita a "Suggestion" do PowerShell ao sair.
    #>
    param([string]$Name)
    $cmd = Get-Command $Name -CommandType Application -ErrorAction Ignore | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    foreach ($c in @((Join-Path (Get-Location).Path "$Name.exe"), (Join-Path $PSScriptRoot "$Name.exe"))) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Test-Prerequisites {
    $script:MgcExe = Resolve-Exe 'mgc'
    if (-not $script:MgcExe) {
        Write-Err 'CLI "mgc" não encontrada no PATH, na pasta atual nem na pasta do script.'
        Write-Host '    Instalação: https://docs.magalu.cloud/docs/devops-tools/cli-mgc/how-to/download-and-install'
        exit 1
    }
    Write-Verbose "mgc: $script:MgcExe"
    if ($UseApiKeyEnv -and [string]::IsNullOrWhiteSpace($env:MGC_API_KEY)) {
        Write-Err '-UseApiKeyEnv informado, mas $env:MGC_API_KEY está vazia.'
        exit 1
    }
}

function Get-GlobalArgs([switch]$NoRegion) {
    # Comandos globais da conta (ex.: 'profile ssh-keys') não aceitam --region
    $g = if ($NoRegion) { @('-o', 'json', '--raw') } else { @("--region=$script:Region", '-o', 'json', '--raw') }
    if ($UseApiKeyEnv) { $g += "--api-key=$($env:MGC_API_KEY)" }
    return $g
}

function Format-CommandLine([string[]]$CliArgs) {
    # Representação para exibição/log, com API key mascarada
    $parts = foreach ($a in $CliArgs) {
        $shown = $a -replace '^(--api-key=).+$', '$1********'
        if ($shown -match '[\s"\[\]{}]') { "'" + $shown + "'" } else { $shown }
    }
    return 'mgc ' + ($parts -join ' ')
}

function Invoke-Mgc {
    <#
      Executa o mgc com saída JSON e retorna o objeto desserializado.
      Lança exceção com o stderr da CLI quando o exit code != 0.
    #>
    param(
        [Parameter(Mandatory)][string[]]$CliArgs,
        # Pula prompts da própria CLI (ex.: aviso de volume sem criptografia).
        # Usar SÓ depois da confirmação explícita no script: com a saída capturada,
        # o prompt do mgc não aparece e é respondido como "não" (user denied).
        [switch]$NoConfirm,
        [switch]$NoRegion
    )

    $full = @($CliArgs) + (Get-GlobalArgs -NoRegion:$NoRegion)
    if ($NoConfirm) { $full += '--no-confirm' }
    Write-Verbose (Format-CommandLine $full)

    # Windows PowerShell 5.1 / pwsh < 7.3 removem aspas internas ao chamar executável nativo.
    # Escapa " como \" para o JSON chegar intacto ao mgc (Go usa regras de argv do Windows).
    $native = if ($script:LegacyArgPassing) { @($full | ForEach-Object { $_ -replace '"', '\"' }) } else { $full }

    # EAP=Continue localmente: no 5.1, stderr de nativo + EAP=Stop vira exceção na 1ª linha
    $eapBackup = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw  = & $script:MgcExe @native 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $eapBackup
    }
    $stdout = @($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stderr = (@($raw | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() } |
        Where-Object { $_ -and $_.Trim() -ne 'System.Management.Automation.RemoteException' }) -join "`n")

    if ($code -ne 0) {
        $msg = if ($stderr) { $stderr.Trim() } else { ($stdout -join "`n").Trim() }
        if ($msg -match '(?i)401|unauthori|not logged|login|token') {
            $msg += "`n    → Sessão expirada/ausente? Rode: mgc auth login"
        }
        throw "mgc retornou código $code`n    Comando: $(Format-CommandLine $full)`n    $msg"
    }

    $text = ($stdout -join "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    if ($script:DebugJson) {
        $preview = if ($text.Length -gt 3000) { $text.Substring(0, 3000) + "`n... (truncado, $($text.Length) chars)" } else { $text }
        Write-Host "---- JSON bruto: $($CliArgs -join ' ') ----" -ForegroundColor DarkYellow
        Write-Host $preview -ForegroundColor DarkYellow
        Write-Host '---------------------------------------------' -ForegroundColor DarkYellow
    }
    # -NoEnumerate + vírgula: preserva arrays (inclusive de 1 item) sem desenrolar no pipeline
    try {
        if ($PSVersionTable.PSVersion.Major -ge 7) {
            $obj = ConvertFrom-Json -InputObject $text -Depth 50 -NoEnumerate
        }
        else {
            # 5.1 já não enumera arrays e não tem -Depth/-NoEnumerate
            $obj = ConvertFrom-Json -InputObject $text
        }
    }
    catch { throw "Saída do mgc não é JSON válido:`n$text" }
    return , $obj
}

function Get-Items {
    <#
      Normaliza respostas de listagem. A API pode devolver array puro ou objeto
      envelope ({ "images": [...], "meta": {...} }). Retorna sempre um array.
    #>
    param($Response)
    if ($null -eq $Response) { return , @() }
    if ($Response -is [array]) { return , @($Response | Where-Object { $null -ne $_ }) }

    $props = @($Response.PSObject.Properties)
    $arrayProp = $props | Where-Object { $_.Value -is [array] } | Select-Object -First 1
    if ($arrayProp) { return , @($arrayProp.Value | Where-Object { $null -ne $_ }) }

    # Envelope sem lista (ex.: {"meta":{...}} ou {"instances":null} quando não há itens).
    # Só trata como item único se parecer um recurso (tem "id").
    if (-not ($props | Where-Object { $_.Name -eq 'id' })) {
        Write-Verbose ("Resposta sem lista reconhecível (campos: " + (($props | ForEach-Object Name) -join ', ') + ') → tratada como vazia.')
        return , @()
    }
    return , @($Response)
}

function Get-Prop {
    <# Retorna o primeiro valor não-nulo entre vários caminhos (aceita "a.b.c"). #>
    param($Object, [string[]]$Paths, $Default = '')
    foreach ($p in $Paths) {
        $cur = $Object
        foreach ($seg in $p.Split('.')) {
            if ($null -eq $cur) { break }
            $prop = $cur.PSObject.Properties[$seg]
            $cur  = if ($prop) { $prop.Value } else { $null }
        }
        if ($null -ne $cur -and "$cur" -ne '') { return $cur }
    }
    return $Default
}

#endregion

#region ── Coleta de dados (todas [LEITURA]) ──────────────────────────────────

function Get-MgcInstances    { Get-Items (Invoke-Mgc @('virtual-machine', 'instances', 'list')) }
function Get-MgcImages       { Get-Items (Invoke-Mgc @('virtual-machine', 'images', 'list')) }
function Get-MgcMachineTypes { Get-Items (Invoke-Mgc @('virtual-machine', 'machine-types', 'list')) }
function Get-MgcVpcs         { Get-Items (Invoke-Mgc @('network', 'vpcs', 'list')) }
function Get-MgcSubnets([string]$VpcId) {
    Get-Items (Invoke-Mgc @('network', 'vpcs', 'subnets', 'list', "--vpc-id=$VpcId"))
}
function Get-MgcSecurityGroups { Get-Items (Invoke-Mgc @('network', 'security-groups', 'list')) }
function Get-MgcSshKeys        { Get-Items (Invoke-Mgc @('profile', 'ssh-keys', 'list') -NoRegion) }
function Get-MgcVolumes        { Get-Items (Invoke-Mgc @('block-storage', 'volumes', 'list')) }
function Get-MgcVolumeTypes    { Get-Items (Invoke-Mgc @('block-storage', 'volume-types', 'list')) }

#endregion

#region ── Projeções de exibição (colunas por recurso) ────────────────────────

$script:Views = @{
    Instance = {
        param($o)
        [ordered]@{
            Nome        = Get-Prop $o 'name'
            Status      = Get-Prop $o 'status', 'state'
            MachineType = Get-Prop $o 'machine_type.name', 'machine_type.id'
            Imagem      = Get-Prop $o 'image.name', 'image.id'
            AZ          = Get-Prop $o 'availability_zone'
            Id          = Get-Prop $o 'id'
        }
    }
    Image = {
        param($o)
        [ordered]@{
            Nome       = Get-Prop $o 'name'
            Plataforma = Get-Prop $o 'platform', 'os'
            Versao     = Get-Prop $o 'version'
            Status     = Get-Prop $o 'status'
            Id         = Get-Prop $o 'id'
        }
    }
    MachineType = {
        param($o)
        $ramMb = Get-Prop $o 'ram' 0
        [ordered]@{
            Nome    = Get-Prop $o 'name'
            vCPU    = Get-Prop $o 'vcpus'
            'RAM GB'= if ($ramMb) { [math]::Round([double]$ramMb / 1024, 1) } else { '' }
            'Disco GB' = Get-Prop $o 'disk'
            GPU     = Get-Prop $o 'gpu' 0
            Status  = Get-Prop $o 'status'
            Id      = Get-Prop $o 'id'
        }
    }
    Vpc = {
        param($o)
        [ordered]@{
            Nome    = Get-Prop $o 'name'
            Default = Get-Prop $o 'is_default' ''
            Status  = Get-Prop $o 'status'
            Id      = Get-Prop $o 'id'
        }
    }
    Subnet = {
        param($o)
        [ordered]@{
            Nome = Get-Prop $o 'name'
            CIDR = Get-Prop $o 'cidr_block', 'cidr'
            Zona = Get-Prop $o 'zone', 'availability_zone'
            IPv  = Get-Prop $o 'ip_version'
            Id   = Get-Prop $o 'id'
        }
    }
    SecurityGroup = {
        param($o)
        [ordered]@{
            Nome      = Get-Prop $o 'name'
            Descricao = Get-Prop $o 'description'
            Id        = Get-Prop $o 'id'
        }
    }
    SshKey = {
        param($o)
        [ordered]@{
            Nome = Get-Prop $o 'name'
            Tipo = Get-Prop $o 'key_type'
            Id   = Get-Prop $o 'id'
        }
    }
    Volume = {
        param($o)
        [ordered]@{
            Nome        = Get-Prop $o 'name'
            'GB'        = Get-Prop $o 'size'
            Tipo        = Get-Prop $o 'type.name', 'type.disk_type', 'type.id'
            Estado      = Get-Prop $o 'state'
            Status      = Get-Prop $o 'status'
            AZ          = Get-Prop $o 'availability_zone'
            'VM anexada'= Get-Prop $o 'attachment.instance.name', 'attachment.instance.id'
            Id          = Get-Prop $o 'id'
        }
    }
    VolumeType = {
        param($o)
        $zones = Get-Prop $o 'availability_zones' @()
        [ordered]@{
            Nome   = Get-Prop $o 'name'
            Disco  = Get-Prop $o 'disk_type'
            IOPS   = Get-Prop $o 'iops.total', 'iops.read'
            Zonas  = (@($zones) -join ', ')
            Status = Get-Prop $o 'status'
            Id     = Get-Prop $o 'id'
        }
    }
}

function Show-List {
    param([object[]]$Items, [string]$View, [string]$Title)
    Write-Title "$Title  (região: $script:Region)"
    if (-not $Items -or $Items.Count -eq 0) { Write-Warn 'Nenhum item encontrado.'; return }
    $proj = $script:Views[$View]
    $i = 0
    $rows = foreach ($it in $Items) {
        $i++
        $h = [ordered]@{ '#' = $i }
        (& $proj $it).GetEnumerator() | ForEach-Object { $h[$_.Key] = $_.Value }
        [pscustomobject]$h
    }
    $rows | Format-Table -AutoSize | Out-Host
    Write-Info "$($Items.Count) item(ns)."
}

#endregion

#region ── Seleção interativa ─────────────────────────────────────────────────

function Select-Item {
    <#
      Lista numerada com filtro por texto.
        número   → seleciona
        texto    → filtra (contém, em qualquer coluna)
        Enter    → limpa filtro (ou pula, se -Optional)
        q        → cancela a criação
      -Multi aceita "1,3,5".
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory)][string]$View,
        [Parameter(Mandatory)][string]$Title,
        [switch]$Optional,
        [switch]$Multi
    )
    if ($Items.Count -eq 0) {
        if ($Optional) { Write-Warn "$Title : nenhum item disponível, pulando."; return $null }
        throw "Nenhum item disponível para '$Title'."
    }

    $proj   = $script:Views[$View]
    $filter = ''
    while ($true) {
        $visible = @(
            foreach ($it in $Items) {
                $row = & $proj $it
                if ($filter -and -not (($row.Values -join ' ') -match [regex]::Escape($filter))) { continue }
                [pscustomobject]@{ Item = $it; Row = $row }
            }
        )

        Write-Title ($Title + $(if ($filter) { "  [filtro: '$filter']" } else { '' }))
        $i = 0
        $visible | ForEach-Object {
            $i++
            $h = [ordered]@{ '#' = $i }
            $_.Row.GetEnumerator() | ForEach-Object { $h[$_.Key] = $_.Value }
            [pscustomobject]$h
        } | Format-Table -AutoSize | Out-Host

        $hint = @('número' + $(if ($Multi) { '(s) separados por vírgula' } else { '' }), 'texto=filtrar')
        $hint += if ($Optional) { 'Enter=pular' } else { 'Enter=limpar filtro' }
        $hint += 'q=cancelar'
        $ans = ([string](Read-Host ("Escolha [" + ($hint -join ' | ') + "]"))).Trim()

        if ($ans -eq 'q') { throw [MgcCancelException]::new() }
        if ($ans -eq '') {
            if ($filter) { $filter = ''; continue }
            if ($Optional) { return $null }
            continue
        }

        $tokens = $ans -split '\s*,\s*'
        if ($tokens | Where-Object { $_ -notmatch '^\d+$' }) {
            if ($Multi -and ($tokens.Count -gt 1)) { Write-Warn 'Use apenas números na seleção múltipla.'; continue }
            $filter = $ans; continue
        }
        if (-not $Multi -and $tokens.Count -gt 1) { Write-Warn 'Selecione apenas um item.'; continue }

        $picked = foreach ($t in $tokens) {
            $n = [int]$t
            if ($n -lt 1 -or $n -gt $visible.Count) { $null } else { $visible[$n - 1].Item }
        }
        if ($picked -contains $null -or -not $picked) { Write-Warn 'Número fora da lista.'; continue }
        if ($Multi) { return , @($picked) } else { return $picked }
    }
}

function Read-Line([string]$Prompt) {
    $v = Read-Host $Prompt
    if ($null -eq $v) { return '' }
    return $v.Trim()
}

function Read-YesNo([string]$Question, [bool]$Default = $false) {
    $suffix = if ($Default) { '[S/n]' } else { '[s/N]' }
    while ($true) {
        $a = ([string](Read-Host "$Question $suffix")).Trim().ToLower()
        if ($a -eq '')                 { return $Default }
        if ($a -in 's', 'sim', 'y')    { return $true }
        if ($a -in 'n', 'nao', 'não')  { return $false }
        if ($a -eq 'q')                { throw [MgcCancelException]::new() }
    }
}

#endregion

#region ── Criação da VM ([BAIXO IMPACTO]) ────────────────────────────────────

function Read-VmName([object[]]$ExistingInstances) {
    $existing = @($ExistingInstances | ForEach-Object { Get-Prop $_ 'name' })
    while ($true) {
        $name = ([string](Read-Host 'Nome da VM (minúsculas, números e hífen; q=cancelar)')).Trim()
        if ($name -eq 'q') { throw [MgcCancelException]::new() }
        # Padrão DNS/hostname: evita problema de hostname no SO e em automações
        if ($name -notmatch '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$') {
            Write-Warn 'Nome inválido. Use 1-63 caracteres: a-z, 0-9 e "-" (sem começar/terminar com "-").'
            continue
        }
        if ($existing -contains $name) {
            Write-Warn "Já existe VM '$name' nesta região."
            if (-not (Read-YesNo 'Usar mesmo assim?')) { continue }
        }
        return $name
    }
}

function Wait-VmRunning([string]$InstanceId) {
    $deadline = (Get-Date).AddMinutes($WaitTimeoutMinutes)
    $last = ''
    Write-Info "Acompanhando status (timeout $WaitTimeoutMinutes min, Ctrl+C interrompe só o acompanhamento)..."
    while ((Get-Date) -lt $deadline) {
        try {
            $vm = Invoke-Mgc @('virtual-machine', 'instances', 'get', $InstanceId)
        }
        catch {
            Write-Warn "Falha ao consultar status: $($_.Exception.Message)"
            Start-Sleep -Seconds 10; continue
        }
        $status = "$(Get-Prop $vm 'status', 'state')"
        if ($status -ne $last) { Write-Host ("  {0:HH:mm:ss}  status = {1}" -f (Get-Date), $status); $last = $status }
        if ($status -match '(?i)^running$') { return $vm }
        if ($status -match '(?i)error|fail') { Write-Err "VM entrou em estado '$status'."; return $vm }
        Start-Sleep -Seconds 10
    }
    Write-Warn "Timeout atingido. Último status: '$last'. Verifique no console/CLI."
    return $null
}

function ConvertTo-FullAz([string]$Zone) {
    # Algumas respostas trazem só a letra da zona ("a"); a API espera "br-se1-a"
    if ([string]::IsNullOrWhiteSpace($Zone)) { return '' }
    $Zone = $Zone.Trim()
    if ($Zone -match '^[a-z]$') { return "$script:Region-$Zone" }
    return $Zone
}

function Register-MgcSshKey([string]$VmName) {
    <#
      Cadastra uma chave pública na conta MGC.
      Origem: arquivo .pub existente em ~/.ssh ou chave nova gerada com ssh-keygen (ed25519).
      A chave PRIVADA nunca sai da estação.
    #>
    $sshDir = Join-Path $HOME '.ssh'
    $pubs = @(Get-ChildItem -Path $sshDir -Filter '*.pub' -ErrorAction Ignore)

    Write-Host ''
    Write-Host 'Cadastrar chave SSH na MGC:' -ForegroundColor Gray
    $i = 0
    foreach ($f in $pubs) { $i++; Write-Host ("  {0}) usar {1}" -f $i, $f.FullName) }
    Write-Host '  g) gerar chave nova (ssh-keygen ed25519)'
    Write-Host '  q) cancelar'
    $ans = (Read-Line 'Opção')
    if ($ans -eq 'q') { throw [MgcCancelException]::new() }

    if ($ans -eq 'g') {
        $keygen = Resolve-Exe 'ssh-keygen'
        if (-not $keygen) { throw 'ssh-keygen não encontrado (instale o recurso "Cliente OpenSSH" do Windows).' }
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
        $keyPath = Join-Path $sshDir "mgc_$VmName"
        if (Test-Path $keyPath) { throw "Já existe $keyPath. Use a opção do arquivo .pub existente." }
        Write-Info "Gerando $keyPath (defina uma passphrase quando solicitado)..."
        & $keygen -t ed25519 -f $keyPath -C "mgc-$VmName"
        if ($LASTEXITCODE -ne 0) { throw 'ssh-keygen falhou.' }
        $pubFile = "$keyPath.pub"
    }
    else {
        $n = 0
        if (-not [int]::TryParse($ans, [ref]$n) -or $n -lt 1 -or $n -gt $pubs.Count) { throw 'Opção inválida.' }
        $pubFile = $pubs[$n - 1].FullName
    }

    $pub = (Get-Content -Raw -LiteralPath $pubFile).Trim()
    if ($pub -notmatch '^(ssh-(rsa|dss|ed25519)|ecdsa-sha|sk-)') { throw "Conteúdo de $pubFile não parece chave pública SSH." }

    $default = "mgc-$VmName"
    $keyName = Read-Line "Nome da chave na MGC (até 45) [Enter=$default]"
    if (-not $keyName) { $keyName = $default }
    if ($keyName.Length -gt 45) { $keyName = $keyName.Substring(0, 45) }

    if ($DryRun) {
        Write-Warn "DryRun: a chave '$keyName' NÃO foi cadastrada (o create vai referenciá-la)."
        return [pscustomobject]@{ name = $keyName; id = '(dry-run)' }
    }
    Write-Info "Cadastrando chave '$keyName' [BAIXO IMPACTO; rollback: mgc profile ssh-keys delete]..."
    $null = Invoke-Mgc @('profile', 'ssh-keys', 'create', "--name=$keyName", "--key=$pub") -NoRegion -NoConfirm
    Write-Ok "Chave '$keyName' cadastrada. Privada: $($pubFile -replace '\.pub$','')"
    return [pscustomobject]@{ name = $keyName; id = '' }
}

function Select-OrRegisterSshKey([string]$VmName) {
    Write-Info 'Carregando chaves SSH da conta (obrigatória para imagens Linux)...'
    $keys = @()
    try { $keys = @((Get-MgcSshKeys) | Where-Object { $null -ne $_ }) }
    catch { Write-Warn "Não foi possível listar chaves SSH: $($_.Exception.Message)" }

    if ($keys.Count -gt 0) {
        $use = Read-Line "Há $($keys.Count) chave(s) cadastrada(s). [E]xistente ou [N]ova? (q=cancelar) [Enter=E]"
        if ($use -eq 'q') { throw [MgcCancelException]::new() }
        if ($use -notmatch '^[nN]') {
            return (Select-Item -Items $keys -View SshKey -Title 'Selecione a chave SSH')
        }
    }
    else {
        Write-Warn 'Nenhuma chave SSH cadastrada na conta: vamos cadastrar uma.'
    }
    return (Register-MgcSshKey -VmName $VmName)
}

function New-MgcVmInteractive {
    Write-Title "Criar nova VM  (região: $script:Region)"

    Write-Info 'Carregando VMs existentes...'
    $instances = Get-MgcInstances
    $name = Read-VmName $instances

    Write-Info 'Carregando VPCs...'
    $vpc = Select-Item -Items (Get-MgcVpcs) -View Vpc -Title 'Selecione a VPC'

    Write-Info 'Carregando subnets da VPC...'
    $subnet = Select-Item -Items (Get-MgcSubnets (Get-Prop $vpc 'id')) -View Subnet -Title "Selecione a subnet (VPC: $(Get-Prop $vpc 'name'))"

    Write-Info 'Carregando security groups...'
    $sgs = Select-Item -Items (Get-MgcSecurityGroups) -View SecurityGroup -Title 'Selecione o(s) security group(s)' -Multi

    Write-Info 'Carregando imagens...'
    $images = @((Get-MgcImages) | Where-Object { (Get-Prop $_ 'status') -notmatch '(?i)deprecated|deleted' })
    $image = Select-Item -Items $images -View Image -Title 'Selecione a imagem (dica: digite "ubuntu" ou "windows" para filtrar)'

    Write-Info 'Carregando machine types (shapes)...'
    $mts = @((Get-MgcMachineTypes) | Where-Object { (Get-Prop $_ 'status') -notmatch '(?i)deprecated|deleted' })
    $mt = Select-Item -Items $mts -View MachineType -Title 'Selecione o machine type (shape)'

    $publicIp = Read-YesNo 'Associar IP público?' $false

    $isWindows = (Get-Prop $image 'platform', 'name') -match '(?i)windows'
    $sshKey = $null
    if (-not $isWindows) {
        # A MGC exige chave SSH para imagens Linux (400: "You must provide a ssh key name for linux machines")
        $sshKey = Select-OrRegisterSshKey -VmName $name
    }

    $suggestedAz = "$(Get-Prop $subnet 'zone', 'availability_zone')"
    $azPrompt = if ($suggestedAz) { "Zona de disponibilidade [Enter=$suggestedAz | '-'=automática]" } else { 'Zona de disponibilidade (ex.: br-se1-a) [Enter=automática]' }
    $az = ([string](Read-Host $azPrompt)).Trim()
    if ($az -eq '' -and $suggestedAz) { $az = $suggestedAz }
    if ($az -eq '-') { $az = '' }
    $az = ConvertTo-FullAz $az

    # ── Monta argumentos ────────────────────────────────────────────────────
    $subnetsJson = ConvertTo-Json -Compress -InputObject @(@{ id = (Get-Prop $subnet 'id') })
    $sgJson      = ConvertTo-Json -Compress -InputObject @($sgs | ForEach-Object { @{ id = (Get-Prop $_ 'id') } })

    $createArgs = @(
        'virtual-machine', 'instances', 'create',
        "--name=$name",
        "--image.id=$(Get-Prop $image 'id')",
        "--machine-type.id=$(Get-Prop $mt 'id')",
        "--network.vpc.id=$(Get-Prop $vpc 'id')",
        "--network.interface.subnets=$subnetsJson",
        "--network.interface.security-groups=$sgJson",
        "--network.associate-public-ip=$($publicIp.ToString().ToLower())"
    )
    if ($sshKey) { $createArgs += "--ssh-key-name=$(Get-Prop $sshKey 'name')" }
    if ($az)     { $createArgs += "--availability-zone=$az" }

    # ── Resumo e confirmação ────────────────────────────────────────────────
    Write-Title 'Resumo  [BAIXO IMPACTO — gera custo; rollback = excluir a VM]'
    [pscustomobject][ordered]@{
        'Região'          = $script:Region
        'Nome'            = $name
        'VPC'             = "$(Get-Prop $vpc 'name') ($(Get-Prop $vpc 'id'))"
        'Subnet'          = "$(Get-Prop $subnet 'name') $(Get-Prop $subnet 'cidr_block','cidr') ($(Get-Prop $subnet 'id'))"
        'Security groups' = (@($sgs | ForEach-Object { Get-Prop $_ 'name' }) -join ', ')
        'Imagem'          = "$(Get-Prop $image 'name') ($(Get-Prop $image 'id'))"
        'Machine type'    = (& $script:Views.MachineType $mt | ForEach-Object { "$($_.Nome) — $($_.vCPU) vCPU / $($_.'RAM GB') GB RAM / $($_.'Disco GB') GB disco" })
        'IP público'      = $publicIp
        'Chave SSH'       = $(if ($sshKey) { Get-Prop $sshKey 'name' } else { '(nenhuma)' })
        'Zona'            = $(if ($az) { $az } else { '(automática)' })
    } | Format-List | Out-Host

    Write-Host 'Comando:' -ForegroundColor DarkGray
    Write-Host ('  ' + (Format-CommandLine (@($createArgs) + (Get-GlobalArgs)))) -ForegroundColor DarkGray

    if ($DryRun) { Write-Warn 'DryRun ativo: nada foi criado.'; return }
    if (-not (Read-YesNo 'Confirmar criação da VM?' $false)) { Write-Warn 'Criação abortada.'; return }

    # ── Execução ────────────────────────────────────────────────────────────
    $result = Invoke-Mgc $createArgs -NoConfirm
    $id = "$(Get-Prop $result 'id')"
    if (-not $id) {
        Write-Warn 'Create executado, mas o ID não veio na resposta:'
        $result | ConvertTo-Json -Depth 10 | Out-Host
        return
    }
    Write-Ok "VM '$name' solicitada. ID: $id"
    Write-Host "    Rollback: mgc virtual-machine instances delete $id --region=$script:Region" -ForegroundColor DarkGray

    if (-not $NoWait) {
        $vm = Wait-VmRunning $id
        if ($vm) {
            Write-Title 'Detalhes da VM'
            $vm | ConvertTo-Json -Depth 10 | Out-Host
        }
    }
}

#endregion

#region ── Block storage ([BAIXO IMPACTO]) ────────────────────────────────────

function Wait-VolumeState {
    <#
      Acompanha o volume até "state" ou "status" casar com $TargetPattern.
      MGC usa dois campos: state (available / in-use ...) e status (completed, attaching_* ...).
    #>
    param(
        [Parameter(Mandatory)][string]$VolumeId,
        [Parameter(Mandatory)][string]$TargetPattern,
        [Parameter(Mandatory)][string]$Label
    )
    $deadline = (Get-Date).AddMinutes($WaitTimeoutMinutes)
    $last = ''
    Write-Info "Aguardando volume $Label (timeout $WaitTimeoutMinutes min)..."
    while ((Get-Date) -lt $deadline) {
        try {
            $vol = Invoke-Mgc @('block-storage', 'volumes', 'get', "--id=$VolumeId")
        }
        catch {
            Write-Warn "Falha ao consultar volume: $($_.Exception.Message)"
            Start-Sleep -Seconds 5; continue
        }
        $state  = "$(Get-Prop $vol 'state')"
        $status = "$(Get-Prop $vol 'status')"
        $now = "state=$state status=$status"
        if ($now -ne $last) { Write-Host ("  {0:HH:mm:ss}  {1}" -f (Get-Date), $now); $last = $now }
        if ($state -match $TargetPattern -or $status -match $TargetPattern) { return $vol }
        if ("$state $status" -match '(?i)error|fail') { Write-Err "Volume entrou em erro ($now)."; return $null }
        Start-Sleep -Seconds 5
    }
    Write-Warn "Timeout. Último estado: $last"
    return $null
}

function Read-VolumeName([object[]]$ExistingVolumes, [string]$Suggested) {
    $existing = @($ExistingVolumes | ForEach-Object { Get-Prop $_ 'name' })
    while ($true) {
        $prompt = 'Nome do volume (3-50: a-z, 0-9, "-"; q=cancelar)'
        if ($Suggested) { $prompt += " [Enter=$Suggested]" }
        $name = ([string](Read-Host $prompt)).Trim()
        if ($name -eq 'q') { throw [MgcCancelException]::new() }
        if ($name -eq '' -and $Suggested) { $name = $Suggested }
        if ($name -notmatch '^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$') {
            Write-Warn 'Nome inválido. Use 3-50 caracteres: a-z, 0-9 e "-" (sem começar/terminar com "-").'
            continue
        }
        if ($existing -contains $name) {
            Write-Warn "Já existe volume '$name' nesta região."
            if (-not (Read-YesNo 'Usar mesmo assim?')) { continue }
        }
        return $name
    }
}

function Read-VolumeSize {
    while ($true) {
        $a = ([string](Read-Host 'Tamanho em GB (mínimo 10; q=cancelar)')).Trim()
        if ($a -eq 'q') { throw [MgcCancelException]::new() }
        $n = 0
        if (-not [int]::TryParse($a, [ref]$n) -or $n -lt 10) { Write-Warn 'Informe um inteiro >= 10.'; continue }
        if ($n -gt 2048 -and -not (Read-YesNo "$n GB é um volume grande (custo). Confirmar tamanho?")) { continue }
        return $n
    }
}

function Show-AttachGuidance([object]$Vm) {
    $isWin = (Get-Prop $Vm 'image.platform', 'image.name') -match '(?i)windows'
    Write-Host ''
    Write-Info 'O disco anexado chega cru na VM. Próximo passo dentro do SO:'
    if ($isWin) {
        Write-Host '    Windows (PowerShell admin): Get-Disk | Where-Object PartitionStyle -eq RAW' -ForegroundColor DarkGray
        Write-Host '      → Initialize-Disk -Number <n> -PartitionStyle GPT; New-Partition -DiskNumber <n> -UseMaximumSize -AssignDriveLetter | Format-Volume -FileSystem NTFS' -ForegroundColor DarkGray
    }
    else {
        Write-Host '    Linux: lsblk  → identificar o disco novo (ex.: /dev/vdb)' -ForegroundColor DarkGray
        Write-Host '      → mkfs.ext4 /dev/vdb; mkdir -p /data; mount /dev/vdb /data; fstab com UUID (blkid) e "nofail"' -ForegroundColor DarkGray
    }
}

function Invoke-VolumeAttach {
    param([Parameter(Mandatory)]$Volume, [Parameter(Mandatory)]$Vm)
    $volId = "$(Get-Prop $Volume 'id')"
    $vmId  = "$(Get-Prop $Vm 'id')"
    $attachArgs = @('block-storage', 'volumes', 'attach', "--id=$volId", "--virtual-machine-id=$vmId")

    Write-Info "Anexando '$(Get-Prop $Volume 'name')' → VM '$(Get-Prop $Vm 'name')'..."
    Write-Host ('  ' + (Format-CommandLine (@($attachArgs) + (Get-GlobalArgs)))) -ForegroundColor DarkGray
    $null = Invoke-Mgc $attachArgs -NoConfirm

    $vol = Wait-VolumeState -VolumeId $volId -TargetPattern '(?i)^in-use$|^attached' -Label 'ficar anexado (in-use)'
    if ($vol) { Write-Ok "Volume anexado à VM '$(Get-Prop $Vm 'name')'." }
    Write-Host "    Rollback (desmontar no SO antes!): mgc block-storage volumes detach --id=$volId --region=$script:Region" -ForegroundColor DarkGray
    Show-AttachGuidance $Vm
}

function Select-VmForVolume([string]$Title, [string]$RequiredAz, [switch]$Optional) {
    # (Get-X) | Where → desenrola a lista; @(Get-X) criaria um array com 1 item (a lista inteira)
    $vms = @((Get-MgcInstances) | Where-Object { $null -ne $_ })
    if ($RequiredAz) {
        $sameAz = @($vms | Where-Object { (Get-Prop $_ 'availability_zone') -eq $RequiredAz })
        if ($sameAz.Count -lt $vms.Count) { Write-Info "Exibindo só VMs da zona $RequiredAz (volume e VM precisam estar na mesma AZ)." }
        $vms = $sameAz
    }
    if ($Optional) { return (Select-Item -Items $vms -View Instance -Title $Title -Optional) }
    return (Select-Item -Items $vms -View Instance -Title $Title)
}

function New-MgcVolumeInteractive {
    Write-Title "Criar block storage  (região: $script:Region)"

    # 1) VM primeiro: define a AZ do volume
    Write-Info 'Carregando VMs...'
    $vm = Select-VmForVolume -Title 'Selecione a VM onde anexar o volume (Enter = criar sem anexar)' -Optional

    $az = ''
    if ($vm) {
        $az = "$(Get-Prop $vm 'availability_zone')"
        if (-not $az) { Write-Warn 'A API não retornou a AZ da VM.' }
    }
    if (-not $az) {
        $az = ([string](Read-Host 'Zona de disponibilidade do volume (ex.: br-se1-a) [Enter=automática]')).Trim()
    }

    # 2) Nome e tamanho
    Write-Info 'Carregando volumes existentes...'
    $suggested = if ($vm) { "$(Get-Prop $vm 'name')-data01" } else { '' }
    if ($suggested.Length -gt 50) { $suggested = '' }
    $name = Read-VolumeName (Get-MgcVolumes) $suggested
    $size = Read-VolumeSize

    # 3) Tipo (filtra pelos tipos disponíveis na AZ, quando a API informa)
    Write-Info 'Carregando tipos de volume...'
    $types = @((Get-MgcVolumeTypes) | Where-Object { (Get-Prop $_ 'status') -notmatch '(?i)deprecated|deleted|inactive' })
    if ($az) {
        $typesAz = @($types | Where-Object {
            $z = @(Get-Prop $_ 'availability_zones' @())
            $z.Count -eq 0 -or $z -contains $az
        })
        if ($typesAz.Count -gt 0) { $types = $typesAz } else { Write-Warn "Nenhum tipo declara a zona $az; exibindo todos." }
    }
    $type = Select-Item -Items $types -View VolumeType -Title 'Selecione o tipo de volume'

    # Padrão = criptografado (política recomendada pela MGC)
    $encrypted = Read-YesNo 'Volume criptografado? (recomendado)' $true
    if (-not $encrypted) { Write-Warn 'Volume SEM criptografia: contraria a política recomendada da MGC.' }

    # ── Monta argumentos ────────────────────────────────────────────────────
    $createArgs = @(
        'block-storage', 'volumes', 'create',
        "--name=$name",
        "--size=$size",
        "--type.id=$(Get-Prop $type 'id')"
    )
    if ($az)        { $createArgs += "--availability-zone=$az" }
    $createArgs += "--encrypted=$($encrypted.ToString().ToLower())"

    Write-Title 'Resumo  [BAIXO IMPACTO — gera custo; rollback = detach + delete]'
    [pscustomobject][ordered]@{
        'Região'        = $script:Region
        'Nome'          = $name
        'Tamanho'       = "$size GB"
        'Tipo'          = "$(Get-Prop $type 'name') ($(Get-Prop $type 'id'))"
        'Zona'          = $(if ($az) { $az } else { '(automática)' })
        'Criptografado' = $encrypted
        'Anexar na VM'  = $(if ($vm) { "$(Get-Prop $vm 'name') ($(Get-Prop $vm 'id'))" } else { '(não anexar)' })
    } | Format-List | Out-Host

    Write-Host 'Comando(s):' -ForegroundColor DarkGray
    Write-Host ('  ' + (Format-CommandLine (@($createArgs) + (Get-GlobalArgs)))) -ForegroundColor DarkGray
    if ($vm) {
        Write-Host ('  ' + (Format-CommandLine (@('block-storage', 'volumes', 'attach', '--id=<id-do-volume>', "--virtual-machine-id=$(Get-Prop $vm 'id')") + (Get-GlobalArgs)))) -ForegroundColor DarkGray
    }

    if ($DryRun) { Write-Warn 'DryRun ativo: nada foi criado.'; return }
    if (-not (Read-YesNo 'Confirmar criação do volume?' $false)) { Write-Warn 'Criação abortada.'; return }

    # ── Execução ────────────────────────────────────────────────────────────
    $result = Invoke-Mgc $createArgs -NoConfirm
    $volId = "$(Get-Prop $result 'id')"
    if (-not $volId) {
        Write-Warn 'Create executado, mas o ID não veio na resposta:'
        $result | ConvertTo-Json -Depth 10 | Out-Host
        return
    }
    Write-Ok "Volume '$name' solicitado. ID: $volId"
    Write-Host "    Rollback: mgc block-storage volumes delete --id=$volId --region=$script:Region" -ForegroundColor DarkGray

    if (-not $vm) { return }

    # Attach só depois do volume ficar disponível
    $vol = Wait-VolumeState -VolumeId $volId -TargetPattern '(?i)^available$' -Label "ficar disponível"
    if (-not $vol) {
        Write-Warn "Volume não ficou 'available'. Anexe depois pela opção 4 do menu."
        return
    }
    Invoke-VolumeAttach -Volume $vol -Vm $vm
}

function Add-MgcVolumeToVmInteractive {
    Write-Title "Anexar volume existente a uma VM  (região: $script:Region)"

    Write-Info 'Carregando volumes disponíveis (não anexados)...'
    $free = @((Get-MgcVolumes) | Where-Object { (Get-Prop $_ 'state') -match '(?i)^available$' })
    $vol = Select-Item -Items $free -View Volume -Title 'Selecione o volume'

    $az = "$(Get-Prop $vol 'availability_zone')"
    $vm = Select-VmForVolume -Title "Selecione a VM (volume: $(Get-Prop $vol 'name'))" -RequiredAz $az

    Write-Title 'Resumo  [BAIXO IMPACTO — hot attach; rollback = detach]'
    Write-Host "  Volume: $(Get-Prop $vol 'name') ($(Get-Prop $vol 'size') GB, $(Get-Prop $vol 'id'))"
    Write-Host "  VM    : $(Get-Prop $vm 'name') ($(Get-Prop $vm 'id'))"

    if ($DryRun) {
        Write-Host ('  ' + (Format-CommandLine (@('block-storage', 'volumes', 'attach', "--id=$(Get-Prop $vol 'id')", "--virtual-machine-id=$(Get-Prop $vm 'id')") + (Get-GlobalArgs)))) -ForegroundColor DarkGray
        Write-Warn 'DryRun ativo: nada foi anexado.'
        return
    }
    if (-not (Read-YesNo 'Confirmar anexação?' $false)) { Write-Warn 'Abortado.'; return }
    Invoke-VolumeAttach -Volume $vol -Vm $vm
}

#endregion

#region ── Menu ───────────────────────────────────────────────────────────────

function Show-Menu {
    Write-Title "MGC — Gerenciador de VMs   |   Região: $script:Region$(if ($DryRun) { '   |   DRY-RUN' })"
    @(
        ' VMs',
        '   1) Criar VM',
        '   2) Listar VMs',
        ' Block storage',
        '   3) Criar block storage (e anexar a uma VM)',
        '   4) Anexar volume existente a uma VM',
        '   5) Listar volumes',
        '   6) Listar tipos de volume',
        ' Catálogo e rede',
        '   7) Listar imagens',
        '   8) Listar machine types (shapes)',
        '   9) Listar VPCs',
        '  10) Listar subnets de uma VPC',
        '  11) Listar security groups',
        '  12) Listar chaves SSH',
        '',
        '   R) Trocar região',
        '   0) Sair'
    ) | ForEach-Object { Write-Host $_ }
}

function Invoke-MenuAction([string]$Choice) {
    switch ($Choice) {
        '1'  { New-MgcVmInteractive }
        '2'  { Show-List (Get-MgcInstances)      Instance      'VMs' }
        '3'  { New-MgcVolumeInteractive }
        '4'  { Add-MgcVolumeToVmInteractive }
        '5'  { Show-List (Get-MgcVolumes)        Volume        'Volumes (block storage)' }
        '6'  { Show-List (Get-MgcVolumeTypes)    VolumeType    'Tipos de volume' }
        '7'  { Show-List (Get-MgcImages)         Image         'Imagens' }
        '8'  { Show-List (Get-MgcMachineTypes)   MachineType   'Machine types (shapes)' }
        '9'  { Show-List (Get-MgcVpcs)           Vpc           'VPCs' }
        '10' {
            $vpc = Select-Item -Items (Get-MgcVpcs) -View Vpc -Title 'Selecione a VPC'
            Show-List (Get-MgcSubnets (Get-Prop $vpc 'id')) Subnet "Subnets da VPC $(Get-Prop $vpc 'name')"
        }
        '11' { Show-List (Get-MgcSecurityGroups) SecurityGroup 'Security groups' }
        '12' { Show-List (Get-MgcSshKeys)        SshKey        'Chaves SSH' }
        { $_ -in 'r', 'R' } {
            Write-Host ("Regiões: " + ($script:Regions -join ', '))
            $r = ([string](Read-Host "Nova região [Enter=$script:Region]")).Trim()
            if ($r -eq '') { return }
            if ($script:Regions -contains $r) { $script:Region = $r; Write-Ok "Região alterada para $r." }
            else { Write-Warn "Região inválida: $r" }
        }
        default { Write-Warn 'Opção inválida.' }
    }
}

#endregion

#region ── Main ───────────────────────────────────────────────────────────────

Test-Prerequisites

$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$logFile = Join-Path $logDir ("mgc-vm_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $logFile -Append | Out-Null

$nullReads = 0
try {
    while ($true) {
        Show-Menu
        $in = Read-Host 'Opção'
        if ($null -eq $in) {
            # Console sem entrada (ex.: logo após um prompt interno do mgc). Evita loop infinito em EOF real.
            $nullReads++
            if ($nullReads -ge 3) { Write-Warn 'Entrada do console encerrada. Saindo.'; break }
            continue
        }
        $nullReads = 0
        $choice = $in.Trim()
        if ($choice -eq '') { continue }
        if ($choice -eq '0') { break }
        try {
            Invoke-MenuAction $choice
        }
        catch [MgcCancelException] {
            Write-Warn $_.Exception.Message
        }
        catch {
            Write-Err $_.Exception.Message
        }
    }
}
finally {
    Stop-Transcript | Out-Null
    try { [Console]::OutputEncoding = $script:OrigOutputEncoding } catch { }
    Write-Info "Log da sessão: $logFile"
}

#endregion
