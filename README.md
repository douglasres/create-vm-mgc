# create-vm-mgc

Script PowerShell interativo para **criar e consultar VMs na Magalu Cloud (MGC)** usando a CLI oficial `mgc`.

## Classificação

| Ação | Classificação | Rollback |
|---|---|---|
| Listagens (VMs, volumes, tipos de volume, imagens, machine types, VPCs, subnets, SGs, chaves SSH) | [LEITURA] | — |
| Criar VM | [BAIXO IMPACTO] — sem indisponibilidade, **gera custo** | `mgc virtual-machine instances delete <id> --region=<região>` (o script imprime o comando pronto) |
| Criar block storage | [BAIXO IMPACTO] — **gera custo** | `mgc block-storage volumes delete --id=<id> --region=<região>` |
| Anexar volume a VM | [BAIXO IMPACTO] — hot attach, sem reboot | Desmontar no SO **antes**, depois `mgc block-storage volumes detach --id=<id> --region=<região>` |

## Pré-requisitos

| Item | Detalhe |
|---|---|
| PowerShell | Windows PowerShell **5.1** (nativo do Windows) ou PowerShell **7+** (`pwsh`). No 5.1 o script escapa as aspas do JSON automaticamente |
| CLI `mgc` | Instalada e no PATH — [docs](https://docs.magalu.cloud/docs/devops-tools/cli-mgc/how-to/download-and-install) |
| Autenticação | `mgc auth login` (padrão) **ou** `-UseApiKeyEnv` com `$env:MGC_API_KEY`. Nunca grave a chave no script/repositório |
| Permissão | Usuário/API key com permissão de leitura em Network/VM e criação de instâncias no tenant |

## Instalação e execução no Windows (método validado)

Validado em **Windows PowerShell 5.1.26100** (sem `pwsh` instalado), com `mgc.exe` na mesma pasta do script (`C:\mgc`). Rodando de dentro dessa pasta, o script acha o `mgc.exe` sem precisar alterar o PATH.

```powershell
# Onde: estação do operador | Windows PowerShell 5.1 | pasta C:\mgc | usuário logado no mgc (mgc auth login)

# 1) [BAIXO IMPACTO] Baixa/atualiza o script (sobrescreve só o New-MgcVm.ps1)
Invoke-WebRequest -UseBasicParsing `
  -Uri 'https://raw.githubusercontent.com/douglasres/create-vm-mgc/main/New-MgcVm.ps1' `
  -OutFile 'C:\mgc\New-MgcVm.ps1'

# 2) [BAIXO IMPACTO] Remove a marca de download (Mark-of-the-Web) só deste arquivo
Unblock-File -Path C:\mgc\New-MgcVm.ps1

# 3) [LEITURA] Confere a versão — a 1ª linha deve ser: #Requires -Version 5.1
Get-Content C:\mgc\New-MgcVm.ps1 -TotalCount 1

# 4) [LEITURA] Primeiro teste sem criar nada
cd C:\mgc
.\New-MgcVm.ps1 -DryRun
```

> Para atualizar o script no futuro, repita os passos 1 a 3. Se o repositório estiver privado (404 no passo 1), baixe pelo navegador: GitHub → `New-MgcVm.ps1` → **Download raw file** → salve em `C:\mgc`, substituindo o anterior.

### Erros conhecidos

| Erro | Causa | Solução |
|---|---|---|
| `não está assinado digitalmente` / `PSSecurityException` | Arquivo baixado da internet com Mark-of-the-Web + política `RemoteSigned`/`AllSigned` | `Unblock-File` (passo 2) |
| `contém uma instrução "#requires" do Windows PowerShell 7.3` | Cópia antiga do script (versões anteriores exigiam PS 7.3) | Baixar de novo (passos 1 a 3) |
| `O termo 'pwsh' não é reconhecido` | PowerShell 7 não instalado | Não é necessário: execute `.\New-MgcVm.ps1` direto no 5.1 |
| `mgc` não encontrado / `Suggestion [3,General]` | Versão antiga do script procurava só no PATH | Baixar de novo: o script agora acha o `mgc.exe` no PATH, na pasta atual ou na pasta do script |
| Lista com linha em branco / colunas vazias | Formato de resposta da API diferente do esperado | Rodar com `-DebugJson` e ajustar os campos nas *Views* do script |
| `WARNING: You are creating a volume WITHOUT encryption ... user denied` | A CLI faz um prompt próprio, que fica invisível com a saída capturada e é negado | Corrigido: após a confirmação no script, os comandos de criação/attach vão com `--no-confirm` |
| `unknown flag: --region` em `profile ssh-keys` | Comandos de conta (`profile`) não aceitam `--region` | Corrigido: o script não envia `--region` nesses comandos |
| `400 You must provide a ssh key name for linux machines` | Imagem Linux sem chave SSH | Corrigido: a chave passou a ser obrigatória para Linux, com opção de cadastrar na hora |
| Erro 401 / token | Sessão do `mgc` expirada | `mgc auth login` |
| Parse error com caracteres estranhos (`â€”`) | Arquivo salvo sem BOM (copiado/colado ou editado em editor que remove BOM) | Baixar de novo pelo passo 1; ao editar, salvar como **UTF-8 com BOM** |

### Política de execução — alternativas

Se o `Unblock-File` não bastar (ex.: GPO com `AllSigned`), opções da menos para a mais abrangente:

```powershell
# Opção A [BAIXO IMPACTO] — libera só este arquivo (remove a marca de download)
Unblock-File -Path C:\mgc\New-MgcVm.ps1
.\New-MgcVm.ps1

# Opção B [BAIXO IMPACTO] — bypass só para esta janela do PowerShell (some ao fechar)
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
.\New-MgcVm.ps1

# Opção C — chamada única, sem alterar nada
powershell.exe -ExecutionPolicy Bypass -File C:\mgc\New-MgcVm.ps1 -DryRun
```

Não altere a política em `-Scope LocalMachine`; se houver GPO definindo `AllSigned`, use a opção C ou assine o script com o certificado de code signing da empresa.

## Uso

```powershell
# Onde executar: estação do operador, PowerShell 5.1 ou pwsh 7+, usuário logado no mgc
.\New-MgcVm.ps1                           # região padrão br-se1
.\New-MgcVm.ps1      -Region br-ne1
.\New-MgcVm.ps1      -DryRun              # monta e mostra o comando, não cria
.\New-MgcVm.ps1      -NoWait              # não acompanha o status após o create
.\New-MgcVm.ps1      -UseApiKeyEnv        # usa $env:MGC_API_KEY (mascarada em tela/log)
.\New-MgcVm.ps1      -Verbose             # mostra cada comando mgc executado
.\New-MgcVm.ps1      -DebugJson           # mostra o JSON bruto de cada resposta (diagnóstico de colunas vazias)
```

### Menu

```
 VMs
   1) Criar VM
   2) Listar VMs
 Block storage
   3) Criar block storage (e anexar a uma VM)
   4) Anexar volume existente a uma VM
   5) Listar volumes
   6) Listar tipos de volume
 Catálogo e rede
   7) Listar imagens
   8) Listar machine types (shapes)
   9) Listar VPCs
  10) Listar subnets de uma VPC
  11) Listar security groups
  12) Listar chaves SSH

   R) Trocar região
   0) Sair
```

### Fluxo de criação

1. **Nome** — validado no padrão hostname (`a-z`, `0-9`, `-`, até 63 caracteres); avisa se já existir VM com o mesmo nome na região.
2. **VPC** → 3. **Subnet** (somente as da VPC escolhida) → 4. **Security group(s)** (seleção múltipla: `1,3`).
5. **Imagem** (oculta deprecated) → 6. **Machine type / shape** (vCPU, RAM GB, disco GB, GPU).
7. **IP público** (padrão: não).
8. **Chave SSH**: **obrigatória para imagens Linux** (a MGC recusa o create sem ela). Escolha uma chave já cadastrada ou cadastre uma nova na hora: use um `.pub` de `~/.ssh` ou gere uma ed25519 com `ssh-keygen`. A chave privada não sai da estação.
9. **Zona de disponibilidade**: sugere a zona da subnet quando a API informa; `-` = automática. A zona curta (`a`) é convertida para `br-se1-a`.
10. **Resumo + comando completo** → confirmação explícita (padrão: **não**).
11. Acompanha o status até `running` (timeout configurável via `-WaitTimeoutMinutes`, padrão 10) e imprime os detalhes da VM.

Em qualquer lista: **número** seleciona, **texto** filtra (ex.: `ubuntu`, `windows`, `BV2`), **Enter** limpa o filtro, **q** cancela a criação e volta ao menu.

### Fluxo de block storage (opção 3)

1. **VM de destino** — escolhida primeiro, porque define a **zona de disponibilidade** do volume (volume e VM precisam estar na mesma AZ). Enter = criar sem anexar (aí a AZ é perguntada).
2. **Nome** — 3 a 50 caracteres (`a-z`, `0-9`, `-`); sugere `<vm>-data01`.
3. **Tamanho em GB** — mínimo 10; pede confirmação acima de 2048 GB.
4. **Tipo de volume** — filtrado pelos tipos que atendem a AZ (quando a API informa).
5. **Criptografia** — padrão: **sim** (política recomendada pela MGC); se escolher não, o script alerta.
6. **Resumo + comandos** → confirmação (padrão: **não**).
7. Cria o volume, aguarda `state=available`, executa o **attach** e aguarda `in-use`.
8. Mostra o rollback (`detach` / `delete`) e o próximo passo dentro do SO (inicializar/formatar o disco).

A **opção 4** anexa um volume já existente: lista só volumes `available` e só VMs da mesma AZ do volume.

```bash
# Comandos gerados (exemplo)
mgc block-storage volumes create --name=app-01-data01 --size=100 --type.id=<type-id> --availability-zone=br-se1-a --region=br-se1 -o json --raw
mgc block-storage volumes attach --id=<volume-id> --virtual-machine-id=<vm-id> --region=br-se1 -o json --raw
```

Depois do attach o disco chega **cru** no SO:

| SO | Próximo passo |
|---|---|
| Linux | `lsblk` → `mkfs.ext4 /dev/vdX` → `mount` → `/etc/fstab` com UUID (`blkid`) e `nofail` |
| Windows | `Get-Disk \| Where PartitionStyle -eq RAW` → `Initialize-Disk` (GPT) → `New-Partition -UseMaximumSize -AssignDriveLetter` → `Format-Volume NTFS` |

### Comando gerado (exemplo)

```bash
mgc virtual-machine instances create \
  --name=app-01 \
  --image.id=<image-id> \
  --machine-type.id=<machine-type-id> \
  --network.vpc.id=<vpc-id> \
  --network.interface.subnets='[{"id":"<subnet-id>"}]' \
  --network.interface.security-groups='[{"id":"<sg-id>"}]' \
  --network.associate-public-ip=false \
  --ssh-key-name=<chave> \
  --availability-zone=br-se1-a \
  --region=br-se1 -o json --raw
```

## Logs

Cada sessão gera transcript em `./logs/mgc-vm_<data_hora>.log` (pasta ignorada pelo Git). A API key, se usada, aparece mascarada.

## Pontos de atenção

| Ponto | Impacto | Mitigação |
|---|---|---|
| Paginação das listagens | Tenants com muitos recursos podem receber lista parcial (limite padrão da API) | Use o filtro por texto; se faltar item, valide com `mgc ... list --help` e ajuste o limite |
| Campos da API variam por versão da CLI | Alguma coluna pode aparecer vazia | O script lê campos de forma tolerante; o ID sempre é exibido |
| Imagens Linux sem chave SSH | VM sobe sem acesso | Cadastre a chave antes: `mgc profile ssh-keys create` |
| Sessão `mgc` expirada | Erro 401 | O script detecta e orienta `mgc auth login` |
| Cota do tenant / créditos | Create falha com erro da API | Mensagem do `mgc` é exibida integralmente |

## Checkpoint pós-criação

| Resultado | Ação |
|---|---|
| Status `running` | Validar acesso (SSH/RDP) e regras do security group |
| Status `error`/`failed` | Coletar o JSON exibido, excluir a VM (comando de rollback impresso) e reabrir com outro shape/zona |
| Timeout sem `running` | Consultar `mgc virtual-machine instances get <id>`; se 30 min sem evolução → excluir e recriar |
