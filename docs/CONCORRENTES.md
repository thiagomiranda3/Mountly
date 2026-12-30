# Mountly · Análise da concorrência no macOS

27 de dezembro de 2026 · [Mountly 1.0.0-rc.4](../README.md) · [Backlog](BACKLOG.md)

**Recomendação.** Preservar o disco local ejetável. Concentrar a 1.0 em demonstrar que uma edição pode ser recuperada e que uma cópia terminou corretamente. Depois, diminuir o trabalho para abrir só uma pasta de um bucket grande, encontrá-la sem internet e mantê-la disponível offline.

A pesquisa cobre dez aplicativos que dão acesso a arquivos remotos pelo Finder e três referências de colaboração ou transferência. Comparei as páginas e manuais oficiais com o código, os testes documentados e o backlog do Mountly. Os recursos abaixo são os relevantes para esse uso e podem variar por edição, provedor e modo. Não instalei nem medi os concorrentes. A ausência de uma função na documentação consultada fica em aberto.

## Acompanhamento após a pesquisa

- **[Catálogos de um milhão de arquivos em SFTP, FTP, FTPS e WebDAV](STATUS.md#compilação-35)** com pesquisa no índice sem rede e consulta sob demanda ao servidor. A divisão opcional em grupos no Finder também se aplica a essas conexões.

- **[Índice de um milhão de objetos S3](STATUS.md#compilação-32)** com pesquisa sem rede e agrupamento opcional de pastas no disco de leitura. Para começar por um subconjunto pequeno, a escolha do prefixo continua evitando a listagem completa do bucket.

- **[FTPS implícito](../README.md#escolher-o-modo-ftps)** disponível como protocolo separado, com gravação opcional. O macsh também oferece os dois modos de negociação TLS. Os [testes de integração](BUILD.md#ftps-explícito-e-implícito) incluem os dois modos.

- **[Serviço no Finder](../README.md#ações-do-mountly-no-finder)** para salvar uma cópia verificada ou preparar conteúdo offline. A demonstração passou pelo menu do aplicativo instalado e a cópia local permaneceu íntegra depois da ejeção.
- **[Navegação e cópia](STATUS.md#compilação-19)** medidas pelo Finder e pelo Quick Look com discos locais. A leitura S3 reaproveita o caminho e a versão já conhecidos. O agrupamento de pedidos contíguos respeita um limite compartilhado entre discos.
- **[Volumes criptografados](../README.md#volumes-rclone-crypt)** com remotos crypt já configurados no rclone. Leitura sob demanda e recuperação pelo cliente externo. Uma corrida de publicação no [WebDAV de teste](BUILD.md#remotos-do-rclone) impediu liberar a escrita genérica.
- **[Dois destinos](../README.md#salvar-em-dois-destinos)** para uma mesma leitura verificada e **[cópia entre buckets](../README.md#copiar-entre-buckets)** no mesmo serviço S3. Cada destino recebe uma conferência independente.
- **[Histórico opcional por arquivo](../README.md#consultar-o-histórico-de-um-arquivo)** com filtro por revisão. O disco de edição também pode reter rascunhos locais sem enviar nada ao servidor.
- **[Uso de recursos](STATUS.md#compilação-16)** com limite de memória por volume, economia na bateria, preferência por blocos reutilizados no SSD e medição da espera no transporte.

- **[Atalhos](../README.md#atalhos-do-macos)** para montar, consultar, copiar e ejetar por perfil. O pacote inclui as quatro ações. Falta validar o fluxo em um atalho criado no app da Apple.
- **[Recuperação por volume](../README.md#recuperação-por-volume)** reúne as pendências, versões locais de edição e versões no S3. O envio automático passou a reter a versão anterior e a edição preparada.

- **[Ações no Finder](../README.md#ações-do-mountly-no-finder)** por meio de Serviços, com opções para a seleção. O menu apareceu na instalação. Até 256 itens da mesma pasta podem ser selecionados. Os [estados por arquivo](../README.md#estado-dos-arquivos-no-finder) aparecem na consulta. A extensão opcional inclui cinco indicadores, com validação visual no Finder ainda em aberto.
- **[Recuperação local](RECOVERY.md)** com comparação de bytes, prévia de texto e verificação de outra cópia antes da limpeza. O envio automático pausa se a integridade da sessão anterior não puder ser confirmada.
- **[Lixeira em buckets versionados](../README.md#lixeira-no-s3)** com retenção de uma cópia verificada no mesmo diretório e restauração sem substituir outro objeto. A [proteção opcional do Finder](../README.md#proteger-exclusões-de-rede-pelo-finder) também cobre WebDAV com identificador forte.
- **[Pacotes do Mac](../README.md#transportar-arquivos-com-atributos-do-mac)** preservam datas e atributos, inclusive bifurcações de recursos, nos cinco protocolos.
- **[Histórico no S3](../README.md#histórico-no-s3)** com recuperação de versões em blocos paralelos quando a latência e a memória permitirem.
- **Montagem por rede** com regras de Wi-Fi, Ethernet, custo da conexão e VPN reconhecida pelo macOS. O usuário pode ocultar discos locais da barra lateral e [ampliar um disco de edição](../README.md#ampliar-um-disco-de-edição) já criado. [Medições e limites](STATUS.md).

- **[Envios multipart incompletos](../README.md#envios-multipart-incompletos)** com inspeção e cancelamento restrito a pendências verificadas deste Mac.

- **[Object Lock](../README.md#object-lock-no-s3)** com indicação de retenção e proteção das operações quando o servidor informa a restrição.

- **[Glacier e Deep Archive](../README.md#restaurar-do-glacier)** com pedido para versão específica e consulta manual do estado.

- **[Classe S3 por conexão](../README.md#classe-de-armazenamento-no-s3)** com política de substituição e consulta sob demanda.

- **[Atualização opcional](../README.md#atualizações)** pelo GitHub com validação da origem, instalação ao sair e reversão se a conferência da troca falhar.

- **[Backup de configurações](../README.md#backup-de-configurações)** com restauração seletiva, revisão de conflitos e reautenticação. A transferência de credenciais e dados de trabalho fica de fora.

- **Transferência entre protocolos** de SFTP, FTP, FTPS e WebDAV para S3 com prévia e retomada. [Cobertura atual](../README.md#copiar-para-s3).

- **Comparação visual de pastas** disponível no painel, com verificação de conteúdo opcional. A [simulação](../README.md#simular-uma-transferência) inclui filtros, [conferência de conteúdo em todas as páginas](../README.md#conferir-o-conteúdo-de-várias-páginas), revisão dos itens novos para o Mac e [envio dos novos itens ao S3](../README.md#enviar-apenas-os-itens-novos-ao-s3) com [revisão após interrupção](../README.md#conferir-um-lote-interrompido-no-s3). A sincronização contínua entre destinos segue em aberto. [Como usar](../README.md#comparar-pastas).

- **Cópia recursiva retomável** para uma pasta local nova, com conferência por arquivo e retomada após encerramento. [Como usar](../README.md#salvar-uma-pasta-offline).

- **Histórico nativo do S3** com versões, exclusões e recuperação para um arquivo local novo. [Como usar](../README.md#histórico-no-s3).

- **Cópia direta e metadados S3** no modo de rede gravável, com aviso do tráfego de verificação. [Detalhes](../README.md#metadados-no-s3).
- **Saúde do volume** inclui contadores de transporte e estimativa de custos S3 com tarifas configuráveis por destino. [Limites](../README.md#saúde-do-volume).

- **Uso offline seletivo** permite preparar originais de arquivos e pastas no disco de edição sob demanda. A seleção não sincroniza alterações futuras do servidor.
- **[Cache em SSD](../README.md#escolher-o-ssd-para-o-cache)** permite escolher outro disco local. A retirada do disco suspende o cache e preserva o acesso pela rede. A volta depende da identidade do volume e da pasta. A validação em duas imagens APFS inclui a mesma pasta copiada para o segundo disco.
- **Pastas favoritas** já podem ser salvas e abertas pela estrela de cada montagem.
- **Explorar sem montar** permite escolher a pasta no formulário ou preparar outro perfil a partir de uma pasta de uma conexão salva. O S3 pagina diretamente no serviço. [Uso e limites](../README.md#escolher-uma-pasta-sem-montar).
- **[Busca local](../README.md#encontrar-um-arquivo-no-disco)** disponível pelo índice nos discos de leitura. No disco de edição, consulta os nomes presentes no Mac e inclui renomeações e novos arquivos. [Testes de busca e seleção offline](BUILD.md#busca-no-disco-de-edição).
- **Transferências** já mostram velocidade e estimativa em operações com contagem de bytes. **Salvar cópia offline** verifica o arquivo e oferece retomada com versão forte em S3 e WebDAV. [Limites e recuperação](RECOVERY.md#retomar-uma-cópia-offline).

## O que o Mac enxerga

A expressão comercial “disco local” é ambígua. Para um app que consulta as propriedades do volume, uma pasta em `~/Library/CloudStorage`, um compartilhamento NFS e uma imagem exFAT podem se comportar de formas diferentes.

- **Mountly.** No [modo local](../Sources/MountCore/Mount.swift), o app verifica se o volume é local, ejetável e se a permissão de escrita corresponde ao perfil. No [modo de rede](../README.md), a ponte WebDAV permite navegar sem indexar a árvore inteira. SMB e NFS ficam com o macOS, fora do diário de gravação do Mountly.
- **Custo do modo local.** O [índice inicial](../Sources/MountCore/LocalImage.swift) limita a montagem a 200 mil entradas e 4.096 pastas. No disco de leitura, atualizar a lista requer remontagem. Na edição sem identificador forte de versão, preparar os originais pode exigir a leitura de todo o conteúdo e uma segunda transferência para conferência.
- **Consequência prática.** Para um bucket com um milhão de objetos e uma pasta de projeto com 800, oferecer a escolha da pasta antes de tentar montar o bucket. Explicar o custo de cada modo. Nunca trocar silenciosamente um disco local por um compartilhamento de rede.

## Dez opções de acesso pelo Finder

| Aplicativo | Recursos relevantes documentados | Comparação com o Mountly |
|---|---|---|
| [Mountain Duck 5](https://mountainduck.io/) | S3, SFTP, FTP, WebDAV, SMB e nuvens pessoais. Pastas offline, indicadores no Finder, Spotlight e versões. Há [modos de rede e pasta integrada](https://docs.cyberduck.io/mountainduck/connect/). Reconhece [bloqueios WebDAV e sinais de uso de editores compatíveis](https://docs.cyberduck.io/mountainduck/locking/). | A RC3 prepara o disco inteiro ou salva uma cópia avulsa. Faltam fixação por pasta, indicadores e navegação por versões (M14, M32, M59). Vale antecipar avisos de edição concorrente. |
| [CloudMounter](https://www.electronic.us/products/cloudmounter/mac/) | Várias contas, S3, FTP, SFTP, WebDAV e serviços pessoais. Oferece [Native Drive, Network Drive e macFUSE](https://cloudmounter.net/faq/types-of-drive-mouting-used-in-cloudmounter/). As [preferências](https://help.electronic.us/support/solutions/articles/44002284286-preferences) incluem destino e validade do cache e opção de copiar ao arrastar, conforme o modo. | Já escolhemos o modo por conexão. Convém permitir direcionar o cache descartável a outro SSD e verificar no Finder quando arrastar implica copiar ou mover. M22–M25 cobrem principalmente copiar e colar. |
| [ExpanDrive](https://www.expandrive.com/mac) | File Provider, arquivos sob demanda, Spotlight, etiquetas, Quick Look, OneDrive e SharePoint. No [S3](https://www.expandrive.com/integrations/amazon-s3), oferece escopo por prefixo, links temporários e autenticação com IAM, STS e MFA. | A RC3 aceita prefixo e token de sessão e gera links com a AWS CLI. A compilação 15 acrescenta [perfil e renovação sob demanda](../README.md#perfil-da-aws-cli). Faltam validar a expiração em campo (M62) e a persistência de etiquetas (M40). Exibir uma etiqueta no Mac não prova que ela voltou do servidor. |
| [NetDrive 4](https://www.netdrive.net/) | FSKit em Apple Silicon com macOS 26 ou superior, navegador sem montar, fila de envio e [vários protocolos](https://www.netdrive.net/support/add-drive/). O [bloqueio](https://www.netdrive.net/support/file-lock/) depende de perfil salvo na conta NetDrive. | O [navegador da RC3](../Sources/Mountly/VolumeDetails.swift) depende de uma conexão montada. Vale liberar a exploração antes da montagem. Evitar exigir uma conta Mountly para coordenar clientes. |
| [S3Drive](https://s3drive.app/) | Busca recursiva por nome e tipo em índice, versões, sincronização, criptografia no cliente e compartilhamento. O [guia de instalação](https://docs.s3drive.app/install/) pede macFUSE ou FUSE-T para montar no Mac. | Podemos aproveitar o índice do disco local para busca sem tráfego. Avaliar cofres interoperáveis separadamente, com atenção às cópias locais em claro. |
| [Rclone UI](https://rcloneui.com/docs/ui/operations/mount) | NFS nativo no Mac, modos de cache e envios pendentes. O [lançador](https://rcloneui.com/docs/ui/launcher) recebe arquivos por arraste. A [sincronização](https://rcloneui.com/docs/ui/operations/sync) tem simulação prévia. | Já há revisão de edições. Estender a prévia para cópias entre pastas e protocolos, incluindo itens ignorados e volume de dados (M41, M55, M56). |
| [macsh](https://github.com/AyonPal/macsh) | Código aberto, barra de menus, rclone via WebDAV ou NFS, SFTP, FTPS explícito e implícito, perfis S3 para R2, B2, Wasabi e MinIO. | A RC3 aceita endpoint S3 personalizado e FTPS explícito. Oferecer modelos testados de provedores e identificar a modalidade de TLS antes de conectar. |
| [SkyHook](https://github.com/mackid1993/SkyHook) | Código aberto, rclone por WebDAV, assistente de configuração, autenticação via navegador, monitor de transferências e ajustes por conexão. | Já há limites por conexão, progresso por arquivo e velocidade por volume (M34). Simplificar a configuração de nuvens sem exigir que o usuário conheça o rclone. |
| [SimpleMounter](https://github.com/angbadillo/SimpleMounter) | Código aberto, rclone por NFS, Google Drive e OneDrive com OAuth, SFTP, FTP, FTPS, WebDAV, registros por conexão e remontagem automática. | Hoje Drive, Dropbox e OneDrive exigem configuração prévia do rclone e operam em leitura. Separar o assistente de login da futura avaliação de escrita (M16). Reconectar por evento ou demanda (M35). |
| [SSHMount](https://sshmount.it/) | Especializado em SFTP via File Provider. Exibe a identidade do servidor no primeiro acesso, tem favoritos, terminal e recusa substituir uma versão remota alterada. | A RC3 exige a identidade em `known_hosts` e já verifica divergências. Melhorar a explicação do primeiro acesso e de mudanças de identidade. Priorizar favoritos (M52) sobre um terminal embutido. |

## Três referências para tarefas específicas

| Referência | Recurso a estudar | Limite e aplicação |
|---|---|---|
| [LucidLink](https://support.lucidlink.com/hc/en-us/articles/31124899498509-Pinning-Files-and-Folders) | Fixar conteúdo no cache e consultar [estados anteriores de um Filespace](https://support.lucidlink.com/hc/en-us/articles/31125110095245-Filespace-snapshots). | É um espaço gerenciado. O [bloqueio no Mac](https://support.lucidlink.com/hc/en-us/articles/45527285212045-How-file-locking-works-with-LucidLink) depende do aplicativo. Usar como referência para M14 e M33. Uma coleção de versões individuais no S3 não garante uma fotografia simultânea da pasta. |
| [ForkLift 4](https://binarynights.com/) | Dois painéis, comparação e sincronização de pastas, busca, reordenação da fila, regras de conflito e limites de banda. | Aproveitar a revisão lado a lado de M55 e a prioridade das tarefas de M46 em uma janela sob demanda. Manter o menu compacto. |
| [Transmit 5](https://panic.com/transmit/) | Sincronização entre destinos, favoritos e renomeação em lote. | Referência para M52, M55 e M56. A Panic [removeu o Transmit Disk na versão 5.6.0](https://help.panic.com/transmit/transmit5/transmit-disk/). |

## Decisões para o produto

### Antes da 1.0

Manter os critérios de campo de M10 e M11 e as [cinco prioridades já registradas](BACKLOG.md). A pesquisa reforça quatro decisões.

1. **Proteger o destino da recuperação.** Começar por M38 e reproduzir o cenário antes de classificá-lo como defeito. Interromper o envio para A, reconfigurar o perfil para B e reiniciar. Exigir zero bytes enviados a B e permitir exportar a edição. Exercitar interrupções em cada etapa com M17 e M18.
2. **Distinguir salvar de publicar.** No menu, mostrar “Salvo neste Mac”, “Aguardando envio”, “Confirmado no servidor” ou “Revisão necessária”, com o horário da confirmação. Tratar disponibilidade offline como informação separada. A RC3 já mostra fila e conflitos (M09). M32 e M34 estendem a visibilidade por arquivo. Se a resposta se perder, evitar tanto o sucesso prematuro quanto o reenvio cego.
3. **Provar a cópia para uma pasta local.** Executar M22–M25 com 50 GB. Separar os bytes entregues ao Finder da validação do arquivo no destino. Se o Mountly não puder observar o destino de ⌘C e ⌘V, oferecer **Copiar e verificar…** pelo painel ou ação rápida. Incluir arrastar, cancelar, encher o SSD e trocar a versão remota durante a leitura.
4. **Evitar danos em lote.** Conservar metadados do S3 e do Mac (M39–M40), identificar itens de resultado incerto após reinício (M41) e pausar mudanças em massa para revisão (M42). Medir downloads iniciados por prévias e indexação (M48) antes de aumentar a integração com o Finder.

### Oportunidades além do que está descrito até M64

São propostas para avaliação. Os números M indicam dependências ou trabalho relacionado. A ordem considera o uso pessoal, a integridade e o consumo em repouso.

| Ordem | Proposta e referência | O que acrescenta | Teste de aceitação proposto |
|---|---|---|---|
| 1 | **Explorar sem montar** · NetDrive | Antes de M43, listar só o nível escolhido e permitir “Montar esta pasta”. Mostrar estimativa de preparação apenas quando houver dados suficientes. | Em um bucket com um milhão de objetos, entrar em um prefixo pequeno sem percorrer os demais. Cancelar sem criar disco ou gravar no servidor. |
| 2 | **Pesquisar no índice local** · S3Drive | A [busca no índice](../Sources/MountCore/DirectorySearch.swift) indica quando o disco foi montado. A [busca do disco de edição](../Sources/MountCore/EditSearch.swift) confere o nome atual antes de mostrar o arquivo ou copiar o caminho. M48 trata dos acessos do sistema. | Com 100 mil entradas, desligar a rede, buscar um nome acentuado em subpasta e abrir o resultado se estiver disponível. Exigir zero requisições, resultados paginados e medir a memória extra sem duplicar a árvore. |
| 3 | **Avisar sobre edição concorrente** · Mountain Duck | A [compilação 119](STATUS.md#compilação-119) complementa as reservas de publicação com a detecção de marcadores remotos de editores. Confere antes de publicar no disco de edição, pausa o envio automático e conserva a pendência. | Testar dois Macs, um cliente externo, marcador abandonado e trabalho offline. Nunca remover um marcador alheio nem inferir exclusividade pela ausência dele. Revalidar a versão ao publicar. |
| 4 | **Configurar sem Terminal** · SimpleMounter, macsh e ExpanDrive | M160 permite escolher um remoto local do rclone. O [login guiado de leitura](../README.md#entrar-pelo-navegador) é experimental no Drive e OneDrive. [M162](../README.md#configurar-um-serviço-s3) oferece predefinições e testa o prefixo em uma consulta. [M163](../README.md#conferir-a-identidade-ssh) explica a identidade SFTP e diferencia uma chave desconhecida de uma alterada. Restam os ensaios com contas reais (M161). M16 cobre escrita e M62 cobre credenciais AWS. | Cancelar o login e repetir com outra conta. Impedir que pendências da conta anterior acompanhem a troca. Não expor tokens em modelos ou registros. |
| 5 | **Escolher onde guardar o cache** · CloudMounter e [rclone VFS](https://rclone.org/commands/rclone_mount/) | [M111 implementado](STATUS.md#compilação-68) com escolha de outro SSD, validade dos blocos e reserva mínima de espaço livre. Separar o [cache de leitura](../Sources/MountCore/BlockCache.swift) de originais, rascunhos e itens fixados. M26 trata de pressão de memória. | Desconectar o SSD durante uma leitura. Reabrir pela mesma versão remota ou informar indisponibilidade. Garantir que a limpeza nunca remova a última cópia necessária a uma edição. |
| 6 | **Simular e ordenar transferências** · Rclone UI e ForkLift | [M112](STATUS.md#compilação-70) com prévia, filtros, bytes, criações, itens preservados, conflitos e cópia dos novos itens para o Mac. [M116](STATUS.md#compilação-71) permite ordenar tarefas independentes já revisadas e filtrar a fila da sessão. [M117](STATUS.md#compilação-73) acrescenta o envio condicional ao S3. [M120](STATUS.md#compilação-75) reduz o tráfego da conferência e [M121](STATUS.md#compilação-76) separa o progresso local, o envio e a releitura. | Simular dez mil arquivos sem escrever. Trocar uma origem depois da prévia e exigir nova decisão para o item alterado. Não interpretar exclusões de filtro como remoções. |
| 7 | **Avaliar cofres interoperáveis** · Mountain Duck e S3Drive | Estudar integração opcional com um formato existente. Incluir no estudo nomes, cache, temporários, backups, prévias e recuperação. | Antes de oferecer a função, recuperar arquivos com outro cliente compatível e documentar onde ainda ficam dados legíveis. Medir custo de leitura parcial e memória. |

### O que adiaria

- **Novos protocolos de escrita.** Priorizar os cinco adaptadores diretos. Validar o comportamento de cada provedor quando o conteúdo muda antes de habilitar escrita via rclone. Avaliar SharePoint conforme a demanda real.
- **Espelhamento contínuo, conta central e terminal embutido.** Para este uso, o ganho é menor do que fixar uma pasta offline, receber um aviso de conflito e recuperar uma edição pelo menu.
- **Substituir o modo local por File Provider ou FSKit.** Antes de qualquer mudança, exigir um teste de compatibilidade com os apps que consultam as propriedades do volume e repetir as medições de repouso e recuperação.

## Como comparar desempenho e integridade

O [histórico de medições](STATUS.md) registra, com dez discos SFTP de edição ociosos, 0,66 s de CPU acumulada, memória física de 25,2 para 24,4 MiB e nenhuma leitura ou listagem SFTP em cerca de 31 minutos. Foi uma compilação instrumentada do ciclo 1.0, anterior aos últimos ajustes, com originais pequenos. O resultado cobre o processo medido e não demonstra ausência de qualquer tráfego do macOS.

A [revisão de consumo](STATUS.md#compilação-120) separa o custo físico do aplicativo e o dos processos do macOS que atendem aos discos locais. O [ensaio de leitura e repouso](BUILD.md#repouso-após-ler-um-arquivo) verifica também as conexões pelo lado do servidor. Em SFTP é possível comparar os bytes repetidos na origem com o conteúdo que chega ao aplicativo.

Para uma comparação prática, começar com Mountain Duck, CloudMounter e Rclone UI. Usar o mesmo Mac, servidor, conjunto de arquivos e condições de rede. Registrar versão, modo, auxiliares ativos e o que foi baixado na preparação. Separar cache frio e quente. Repetir cada carga ao menos cinco vezes e publicar mediana e intervalo. Registrar funções indisponíveis em cada modo à parte.

| Cenário | Medidas que importam |
|---|---|
| 1, 5 e 10 volumes parados por 30 minutos | CPU acumulada, despertares, memória do app e auxiliares, requisições e bytes. Separar atividade própria de Finder, Spotlight e Quick Look. |
| Pasta com 100 mil entradas e prefixo pequeno em bucket grande | Tempo até a primeira pasta utilizável, tempo até a lista completa, chamadas de listagem e pico de memória. |
| Abrir um documento durante cópia grande | Latência até o primeiro byte do documento, avanço da cópia, bytes extras lidos por antecipação e leituras simultâneas repetidas (M27, M45, M46). |
| Copiar 50 GB, interromper e retomar | Espaço temporário máximo, bytes retransmitidos, comparação integral do destino com a referência, preservação da origem e resultado após ejetar. |
| Dois Macs alterando o mesmo documento | Versões recuperáveis, avisos, resultado após perder a resposta do servidor, suspensão real e retorno em outra rede. Incluir um editor externo que ignore as reservas. |

**Critério decisivo.** Uma versão confirmada que desaparece sem recuperação, uma cópia parcial marcada como concluída ou uma publicação no destino errado impedem recomendar aquele fluxo de escrita, independentemente da velocidade.
