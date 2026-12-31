# Mountly · Análise da concorrência no macOS

Pesquisa de 27 de dezembro de 2026 · Cobertura revisada em 31 de dezembro · [Mountly](../README.md) · [Backlog](BACKLOG.md#cobertura-dos-concorrentes--30-de-dezembro-de-2026)

**Recomendação.** Preservar o disco local ejetável. Concentrar a 1.0 em demonstrar que uma edição pode ser recuperada e que uma cópia terminou corretamente. Depois, diminuir o trabalho para abrir só uma pasta de um bucket grande, encontrá-la sem internet e mantê-la disponível offline.

A pesquisa cobre dez aplicativos que dão acesso a arquivos remotos pelo Finder e três referências de colaboração ou transferência. Comparei as páginas e manuais oficiais com o código, os testes documentados e o backlog do Mountly. Os recursos abaixo são os relevantes para esse uso e podem variar por edição, provedor e modo. Não instalei nem medi os concorrentes. A ausência de uma função na documentação consultada fica em aberto.

## Acompanhamento após a pesquisa

A comparação inclui as entregas da `main` até a [compilação 211](STATUS.md#compilação-211). As [versões publicadas](https://github.com/thiagomiranda3/Mountly/releases) podem ter cobertura diferente. A pesquisa original continua datada de 27 de dezembro.

**M170 a M178.** As nove entregas priorizadas estão implementadas ou verificadas no escopo definido no [backlog](BACKLOG.md#cobertura-dos-concorrentes--30-de-dezembro-de-2026). A última, [M178](STATUS.md#compilação-146), também corrigiu uma leitura longa demais no volume de rede e uma troca de versão antes da remoção protegida.

### Onde ainda falta cobertura

| Uso do Mac | O que o Mountly já cobre | O que ainda requer trabalho |
|---|---|---|
| Editar com outro cliente ativo | Reservas entre instâncias do Mountly, detecção de conflitos e recuperação. Na [disputa dentro do comando final](BUILD.md#concorrência-durante-o-último-comando), S3, SFTP e WebDAV preservaram os bytes que o Linux acabara de gravar. Em FTP e FTPS o Mountly pede [confirmação de uso exclusivo](../README.md#escrita-em-ftp-e-ftps) antes de liberar a escrita. | Em FTP e nos dois modos FTPS um servidor que permite substituir um destino perdeu a edição do Linux. A configuração sem substituição preservou os seis arquivos. Testar outros servidores e dois Macs físicos. |
| Levar trabalho para outro local | Listas por volume, [versões alteradas em separado](../README.md#receber-versões-alteradas-em-separado), retomada em arquivo e pasta. Uma pausa no fim de uma [cópia WebDAV](../README.md#retomar-uma-cópia-webdav) invalida a conferência anterior. | Verificar repouso físico, mudança de rede e operação simultânea do Finder em dois Macs. A atualização da seleção é opcional e não faz espelhamento contínuo. |
| Guardar uma cópia criptografada | [Cofre local](../README.md#cofre-local) com vários arquivos e pastas, recuperável pelo próprio app e pelo rclone no Linux. [M242](STATUS.md#compilação-203) verifica o conteúdo sem extrair o cofre. [M243](STATUS.md#compilação-204) identifica uma versão pelo código guardado separadamente. [M244](../README.md#enviar-um-cofre-ao-s3) publica uma cópia nova no S3. [M246](../README.md#conferir-um-cofre-no-s3) confere a versão no servidor. [M248](../README.md#envios-multipart-incompletos) mostra as partes pendentes. [M250](../README.md#salvar-um-cofre-do-s3-no-mac) salva a cópia criptografada no Mac. | Editar cofres em uso com segurança em caso de conflito. |
| Editar na nuvem pessoal | Acesso de leitura a Google Drive, OneDrive, bibliotecas do SharePoint, Dropbox e cofres crypt já configurados. M239 acrescenta [uma cópia nova no Dropbox direto](BUILD.md#envio-de-cópia-ao-dropbox), com consentimento separado. [M241](STATUS.md#compilação-202) confere a cópia com o acesso de leitura. | Validar as contas reais e a criação no serviço do Dropbox. Para editar, exigir publicação que preserve a revisão concorrente por provedor. No [ensaio com o rclone](BUILD.md#comparação-com-o-rclone), duas opções de cópia genérica deixaram substituir a versão concorrente. |
| Trabalhar pelo Finder | Disco local ejetável, filtros, arraste, ação no menu, extensão opcional, [renomeação em lote no WebDAV](../README.md#renomear-arquivos-em-lote-no-webdav) e [duplicação com novos nomes no S3](../README.md#duplicar-arquivos-em-lote-no-s3) com [retomada de itens sem tentativa](RECOVERY.md#conferir-uma-duplicação-no-s3). | Validar indicadores com a extensão ativa, impacto do Spotlight e redes do usuário. Ampliar a renomeação em lote além do WebDAV e os destinos além dos fluxos documentados para S3. |

A contagem de entregas do backlog não mede a porcentagem de recursos cobertos nos 13 produtos. O ensaio com Linux também não mede o desempenho de outro aplicativo no Mac.

As sete oportunidades abaixo já têm pelo menos uma parte implementada. Ainda há diferenças importantes em permissões, gravação, seleção offline e integração com o Finder. O [backlog de cobertura](BACKLOG.md#cobertura-dos-concorrentes--30-de-dezembro-de-2026) identifica entregas separadas e verificações que exigem acesso a contas, redes ou máquinas adicionais.

- **[Configuração assistida](STATUS.md#compilação-128)** com escolha de remotos já configurados, primeiro acesso experimental ao Google Drive, OneDrive e [SharePoint por site ou ID](../README.md#biblioteca-do-sharepoint), seleção do serviço S3 e confirmação da identidade SFTP. No Dropbox, o [backend do rclone 1.76.1](https://github.com/rclone/rclone/blob/v1.76.1/backend/dropbox/dropbox.go#L92-L105) inclui escopos de escrita no pedido padrão. O [login direto M173](../README.md#entrar-no-dropbox) usa PKCE e exige apenas os três escopos de leitura.
- **[Edição WebDAV](STATUS.md#compilação-133)** com menor tráfego de metadados e conferência individual do original movido. A pasta inteira ainda é consultada antes da publicação.

- **[Catálogos de um milhão de arquivos em SFTP, FTP, FTPS e WebDAV](STATUS.md#compilação-35)** com pesquisa no índice sem rede e consulta sob demanda ao servidor. A divisão opcional em grupos no Finder também se aplica a essas conexões.

- **[Filtros de busca](STATUS.md#compilação-137)** para separar arquivos e pastas e procurar extensões exatas, inclusive em itens criados só no Mac. A busca usa o índice disponível ou percorre o disco de edição sob demanda.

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

- **[Originais no Mac](../README.md#salvar-os-originais-em-uma-pasta)** com listas salvas por disco, consulta opcional de versões ao reconectar, conferência de integridade e recuperação da seleção em uma pasta nova sem rede. A consulta automática compara metadados. A partir de M216, outra opção baixa os originais ausentes em S3 e WebDAV. Com [M219](../README.md#receber-versões-alteradas-em-separado), o usuário pode escolher receber versões alteradas em um lote separado para revisão.

- **Cópia recursiva retomável** para uma pasta local nova, com conferência por arquivo e retomada após encerramento. [Como usar](../README.md#salvar-uma-pasta-offline).

- **Histórico nativo do S3** com versões, exclusões e recuperação para um arquivo local novo. [Como usar](../README.md#histórico-no-s3).

- **Cópia direta e metadados S3** no modo de rede gravável, com aviso do tráfego de verificação. [Detalhes](../README.md#metadados-no-s3).
- **Saúde do volume** inclui contadores de transporte e estimativa de custos S3 com tarifas configuráveis por destino. [Limites](../README.md#saúde-do-volume).

- **Uso offline seletivo** permite preparar originais de arquivos e pastas no disco de edição. [M174](../README.md#conferir-as-versões-da-seleção-offline) consulta as versões no servidor sob demanda. [M184](../README.md#comparar-o-conteúdo-da-seleção-offline) compara o conteúdo dos itens selecionados com a última referência guardada. [M188](../README.md#salvar-a-versão-do-servidor-sem-mexer-no-rascunho) salva o arquivo remoto em separado, preservando o rascunho. [M195](../README.md#salvar-e-reabrir-uma-seleção-offline) guarda listas por nome para reabrir sem rede. [M196](../README.md#salvar-diferenças-em-uma-pasta) copia as diferenças escolhidas para uma pasta nova, com retomada por arquivo. [M200](STATUS.md#compilação-168) permite filtrar os caminhos e revisar o lote inteiro antes de copiar. [M202](../README.md#conferir-uma-lista-ao-montar) consulta os metadados de uma lista ao montar e reconectar, com adesão por disco. [M205](../README.md#conferir-os-originais-no-mac) verifica a integridade dos originais e da tabela de blocos sem rede. [M207](../README.md#salvar-os-originais-em-uma-pasta) exporta os originais de uma seleção. Com o disco ejetado, [M210 e M212](../README.md#recuperar-originais-com-o-disco-ejetado) recuperam um arquivo ou toda a lista filtrada sem consultar o servidor. [M216](../README.md#baixar-os-originais-que-faltam-ao-conectar) pode baixar originais ausentes ao conectar. [M219](../README.md#receber-versões-alteradas-em-separado) recebe alterações em separado, com duas leituras condicionais por arquivo e exportação sem rede.
- **[Cache em SSD](../README.md#escolher-o-ssd-para-o-cache)** permite escolher outro disco local. A retirada do disco suspende o cache e preserva o acesso pela rede. A volta depende da identidade do volume e da pasta. A validação em duas imagens APFS inclui a mesma pasta copiada para o segundo disco.
- **Pastas favoritas** já podem ser salvas e abertas pela estrela de cada montagem.
- **Explorar sem montar** permite escolher a pasta no formulário ou preparar outro perfil a partir de uma pasta de uma conexão salva. O S3 pagina diretamente no serviço. [Uso e limites](../README.md#escolher-uma-pasta-sem-montar).
- **[Busca local](../README.md#encontrar-um-arquivo-no-disco)** disponível pelo índice nos discos de leitura. No disco de edição, consulta os nomes presentes no Mac e inclui renomeações e novos arquivos. [Testes de busca e seleção offline](BUILD.md#busca-no-disco-de-edição).
- **Transferências** já mostram velocidade e estimativa em operações com contagem de bytes. **Salvar cópia offline** verifica o arquivo e permite [retomar ou escolher outro nome](../README.md#retomar-um-arquivo-ou-escolher-outro-nome) com versão forte em S3 e WebDAV. [Limites e recuperação](RECOVERY.md#retomar-uma-cópia-offline).

## O que o Mac enxerga

A expressão comercial “disco local” é ambígua. Para um app que consulta as propriedades do volume, uma pasta em `~/Library/CloudStorage`, um compartilhamento NFS e uma imagem exFAT podem se comportar de formas diferentes.

- **Mountly.** No [modo local](../Sources/MountCore/Mount.swift), o app verifica se o volume é local, ejetável e se a permissão de escrita corresponde ao perfil. No [modo de rede](../README.md), a ponte WebDAV permite navegar sem indexar a árvore inteira. SMB e NFS ficam com o macOS, fora do diário de gravação do Mountly.
- **Custo do modo local.** O [índice inicial](../Sources/MountCore/LocalImage.swift) limita a montagem a 200 mil entradas e 4.096 pastas. No disco de leitura, atualizar a lista requer remontagem. Na edição sem identificador forte de versão, preparar os originais pode exigir a leitura de todo o conteúdo e uma segunda transferência para conferência.
- **Consequência prática.** Para um bucket com um milhão de objetos e uma pasta de projeto com 800, oferecer a escolha da pasta antes de tentar montar o bucket. Explicar o custo de cada modo. Nunca trocar silenciosamente um disco local por um compartilhamento de rede.

## Dez opções de acesso pelo Finder

| Aplicativo | Recursos relevantes documentados | Comparação com o Mountly |
|---|---|---|
| [Mountain Duck 5](https://mountainduck.io/) | S3, SFTP, FTP, WebDAV, SMB e nuvens pessoais. Pastas offline, indicadores no Finder, Spotlight e versões. Há [modos de rede e pasta integrada](https://docs.cyberduck.io/mountainduck/connect/). Reconhece [bloqueios WebDAV e sinais de uso de editores compatíveis](https://docs.cyberduck.io/mountainduck/locking/). | M14, M32, M59 e M70 cobrem seleção offline, indicadores e versões. A montagem mantém os originais selecionados. M174 confere versões sob demanda. [M175](../README.md#conferir-um-bloqueio-webdav) consulta as travas do servidor. [M216](../README.md#baixar-os-originais-que-faltam-ao-conectar) prepara originais ausentes ao conectar. M219 recebe versões alteradas em separado. Incorporar essas versões ao disco do Finder sem perder edições locais permanece em aberto. Falta validar os indicadores e o Spotlight em campo. |
| [CloudMounter](https://www.electronic.us/products/cloudmounter/mac/) | Várias contas, S3, FTP, SFTP, WebDAV e serviços pessoais. Oferece [Native Drive, Network Drive e macFUSE](https://cloudmounter.net/faq/types-of-drive-mouting-used-in-cloudmounter/). As [preferências](https://help.electronic.us/support/solutions/articles/44002284286-preferences) incluem destino e validade do cache e opção de copiar ao arrastar, conforme o modo. | Modo local ou de rede por conexão, cache com validade e escolha de SSD em M111. [M178](STATUS.md#compilação-146) verificou os bytes após arraste no Finder com e sem modificadores, além de cancelamento e espaço insuficiente. O Finder escolhe o destino. O Mountly pode conferir um arquivo local diretamente em **Salvar cópia offline…**. |
| [ExpanDrive](https://www.expandrive.com/mac) | File Provider, arquivos sob demanda, Spotlight, etiquetas, Quick Look, OneDrive e SharePoint. No [S3](https://www.expandrive.com/integrations/amazon-s3), oferece escopo por prefixo, links temporários e autenticação com IAM, STS e MFA. | Já há prefixos, links temporários, perfis AWS e renovação sob demanda. M40 usa um pacote para preservar os atributos do Mac. Etiquetas locais não implicam sincronização das etiquetas com outros clientes. O login guiado cobre a unidade principal do OneDrive e a [biblioteca do SharePoint por ID](STATUS.md#compilação-142). [M217](STATUS.md#compilação-185) acrescenta busca por endereço do site e filtro local de bibliotecas. Falta validar com uma organização real. |
| [NetDrive 4](https://www.netdrive.net/) | FSKit em Apple Silicon com macOS 26 ou superior, navegador sem montar, fila de envio e [vários protocolos](https://www.netdrive.net/support/add-drive/). O [bloqueio](https://www.netdrive.net/support/file-lock/) depende de perfil salvo na conta NetDrive. | O Mountly já permite explorar sem montar, revisar envios e preservar pendências entre sessões. As reservas são específicas do destino e não exigem uma conta Mountly. A montagem local não depende de FSKit. |
| [S3Drive](https://s3drive.app/) | Busca recursiva por nome e tipo em índice, versões, sincronização, criptografia no cliente e compartilhamento. O [guia de instalação](https://docs.s3drive.app/install/) pede macFUSE ou FUSE-T para montar no Mac. | [Busca por nome, caminho, tipo e extensão](../README.md#encontrar-um-arquivo-no-disco) no índice local e no disco de edição (M171), versões do S3, comparação e entrega revisada. O acesso a volumes rclone crypt em M73 é de leitura. Não há espelhamento contínuo. |
| [Rclone UI](https://rcloneui.com/docs/ui/operations/mount) | NFS nativo no Mac, modos de cache e envios pendentes. O [lançador](https://rcloneui.com/docs/ui/launcher) recebe arquivos por arraste. A [sincronização](https://rcloneui.com/docs/ui/operations/sync) tem simulação prévia. | Há prévia por pasta, filtros e ordenação de tarefas revisadas. O envio de itens novos tem como destino o S3. [M172](../README.md#arrastar-do-finder-para-uma-prévia) recebe uma seleção do Finder, simula e só envia depois de confirmar. |
| [macsh](https://github.com/AyonPal/macsh) | Código aberto, barra de menus, rclone via WebDAV ou NFS, SFTP, FTPS explícito e implícito, perfis S3 para R2, B2, Wasabi e MinIO. | FTPS explícito e implícito estão separados no editor. [M162 e M170](../README.md#configurar-um-serviço-s3) oferecem modelos para AWS, R2, B2, Wasabi e MinIO. O último permite editar a região e a porta da API. |
| [SkyHook](https://github.com/mackid1993/SkyHook) | Código aberto, rclone por WebDAV, assistente de configuração, autenticação via navegador, monitor de transferências e ajustes por conexão. | M34 e M36 mostram transferências e diagnóstico por volume. O login pelo navegador é experimental para Drive, OneDrive e Dropbox. [M173](STATUS.md#compilação-143) abre o Dropbox com uma App key própria e confere revisões. O rclone continua disponível para contas já configuradas. |
| [SimpleMounter](https://github.com/angbadillo/SimpleMounter) | Código aberto, rclone por NFS, Google Drive e OneDrive com OAuth, SFTP, FTP, FTPS, WebDAV, registros por conexão e remontagem automática. | Login guiado experimental, contas já configuradas, remontagem por rede, diagnóstico por perfil e reconexão sob demanda. Faltam consentimento e renovação em contas de teste reais, além de suspensão e mudança de rede físicas (M35, M53, M161). |
| [SSHMount](https://sshmount.it/) | Especializado em SFTP via File Provider. Exibe a identidade do servidor no primeiro acesso, tem favoritos, terminal e recusa substituir uma versão remota alterada. | O editor exibe a impressão digital e distingue chave desconhecida de chave alterada. M52 permite favoritos. As versões são verificadas antes de publicar. Não há terminal integrado. |

## Três referências para tarefas específicas

| Referência | Recurso a estudar | Limite e aplicação |
|---|---|---|
| [LucidLink](https://support.lucidlink.com/hc/en-us/articles/31124899498509-Pinning-Files-and-Folders) | Fixar conteúdo no cache e consultar [estados anteriores de um Filespace](https://support.lucidlink.com/hc/en-us/articles/31125110095245-Filespace-snapshots). | M14 prepara originais selecionados e M33 reúne recuperação por volume. As versões individuais do S3 podem vir de momentos diferentes. O [bloqueio no Mac](https://support.lucidlink.com/hc/en-us/articles/45527285212045-How-file-locking-works-with-LucidLink) também depende do editor. |
| [ForkLift 4](https://binarynights.com/) | Dois painéis, comparação e sincronização de pastas, busca, reordenação da fila, regras de conflito e limites de banda. | Há comparação lado a lado, conferência por conteúdo, simulação, reordenação de tarefas e limites de banda. Só ações revisadas e compatíveis com o destino ficam disponíveis. Não há sincronização bidirecional automática. |
| [Transmit 5](https://panic.com/transmit/) | Sincronização entre destinos, favoritos e renomeação em lote. | M52, M55 e M56 cobrem favoritos, comparação e transferências para S3. [M176](../README.md#renomear-arquivos-em-lote-no-webdav) renomeia arquivos em lote no WebDAV de rede, com prévia, verificação do conteúdo e histórico por item. A Panic [removeu o Transmit Disk na versão 5.6.0](https://help.panic.com/transmit/transmit-disk/). |

## Decisões para o produto

### Antes da 1.0

Manter os critérios de campo de M10 e M11 e as [cinco prioridades já registradas](BACKLOG.md). A pesquisa reforça quatro decisões.

1. **Proteger o destino da recuperação.** M38 vincula o registro da edição ao destino. M162 impede trocar o servidor de um perfil com dados pendentes. Interromper o envio para A, reconfigurar o perfil para B e reiniciar. Exigir zero bytes enviados a B e permitir exportar a edição. Exercitar interrupções em cada etapa com M17 e M18.
2. **Distinguir salvar de publicar.** No menu, mostrar “Salvo neste Mac”, “Aguardando envio”, “Confirmado no servidor” ou “Revisão necessária”, com o horário da confirmação. Tratar disponibilidade offline como informação separada. O menu já mostra fila e conflitos (M09). M32 e M34 estendem a visibilidade por arquivo. Se a resposta se perder, evitar tanto o sucesso prematuro quanto o reenvio cego.
3. **Provar a cópia para uma pasta local.** [M178](STATUS.md#compilação-146) documenta arraste, modificadores, espaço insuficiente e cancelamento pelo Finder. O painel separa a [preparação dos dados](STATUS.md#compilação-155), as leituras do sistema e a confirmação de destino. A opção [Salvar cópia offline…](../README.md#arrastar-arquivos-entre-volumes) confere o conteúdo antes de publicar. A avaliação em escala de 50 GB e em serviços reais segue a matriz de M22–M25.
4. **Evitar danos em lote.** Conservar metadados do S3 e do Mac (M39–M40), identificar itens de resultado incerto após reinício (M41) e pausar mudanças em massa para revisão (M42). Medir downloads iniciados por prévias e indexação (M48) antes de aumentar a integração com o Finder.

### Oportunidades além do que está descrito até M64

São propostas para avaliação. Os números M indicam dependências ou trabalho relacionado. A ordem considera o uso pessoal, a integridade e o consumo em repouso.

| Ordem | Proposta e referência | O que acrescenta | Teste de aceitação proposto |
|---|---|---|---|
| 1 | **Explorar sem montar** · NetDrive | [Explorar sem montar](../README.md#escolher-uma-pasta-sem-montar) já permite preparar um perfil a partir de uma subpasta. O S3 pagina o prefixo no serviço. A compatibilidade dos nomes é conferida na montagem (M43). | Em um bucket com um milhão de objetos, entrar em um prefixo pequeno sem percorrer os demais. Cancelar sem criar disco ou gravar no servidor. |
| 2 | **Pesquisar no índice local** · S3Drive | A [busca no índice](../Sources/MountCore/DirectorySearch.swift) indica quando o disco foi montado. A [busca do disco de edição](../Sources/MountCore/EditSearch.swift) confere o nome atual antes de mostrar o arquivo ou copiar o caminho. M48 trata dos acessos do sistema. | Com 100 mil entradas, desligar a rede, buscar um nome acentuado em subpasta e abrir o resultado se estiver disponível. Exigir zero requisições, resultados paginados e medir a memória extra sem duplicar a árvore. |
| 3 | **Avisar sobre edição concorrente** · Mountain Duck | A [compilação 119](STATUS.md#compilação-119) complementa as reservas de publicação com a detecção de marcadores remotos de editores. Confere antes de publicar no disco de edição, pausa o envio automático e conserva a pendência. | Testar dois Macs, um cliente externo, marcador abandonado e trabalho offline. Nunca remover um marcador alheio nem inferir exclusividade pela ausência dele. Revalidar a versão ao publicar. |
| 4 | **Configurar sem Terminal** · SimpleMounter, macsh e ExpanDrive | M160 permite escolher um remoto local do rclone. O [login guiado de leitura](../README.md#entrar-pelo-navegador) é experimental no Drive, OneDrive, SharePoint e [Dropbox](../README.md#entrar-no-dropbox). [M162 e M170](../README.md#configurar-um-serviço-s3) oferecem predefinições e testam o prefixo em uma consulta. [M163](../README.md#conferir-a-identidade-ssh) explica a identidade SFTP e diferencia uma chave desconhecida de uma alterada. Restam os ensaios com contas reais (M161). M16 cobre escrita e M62 cobre credenciais AWS. | Cancelar o login e repetir com outra conta. Impedir que pendências da conta anterior acompanhem a troca. Não expor tokens em modelos ou registros. |
| 5 | **Escolher onde guardar o cache** · CloudMounter e [rclone VFS](https://rclone.org/commands/rclone_mount/) | [M111 implementado](STATUS.md#compilação-68) com escolha de outro SSD, validade dos blocos e reserva mínima de espaço livre. Separar o [cache de leitura](../Sources/MountCore/BlockCache.swift) de originais, rascunhos e itens fixados. M26 trata de pressão de memória. | Desconectar o SSD durante uma leitura. Reabrir pela mesma versão remota ou informar indisponibilidade. Garantir que a limpeza nunca remova a última cópia necessária a uma edição. |
| 6 | **Simular e ordenar transferências** · Rclone UI e ForkLift | [M112](STATUS.md#compilação-70) com prévia, filtros, bytes, criações, itens preservados, conflitos e cópia dos novos itens para o Mac. [M116](STATUS.md#compilação-71) permite ordenar tarefas independentes já revisadas e filtrar a fila da sessão. [M117](STATUS.md#compilação-73) acrescenta o envio condicional ao S3. [M120](STATUS.md#compilação-75) reduz o tráfego da conferência e [M121](STATUS.md#compilação-76) separa o progresso local, o envio e a releitura. | Simular dez mil arquivos sem escrever. Trocar uma origem depois da prévia e exigir nova decisão para o item alterado. Não interpretar exclusões de filtro como remoções. |
| 7 | **Avaliar cofres interoperáveis** · Mountain Duck e S3Drive | M73 monta um [volume rclone crypt](../README.md#volumes-rclone-crypt) em leitura. M234 cria e restaura [um arquivo por cofre local](../README.md#cofre-local). M235 permite incluir o cliente no pacote. M238 acrescenta [coleções com recibo verificável](BUILD.md#conferir-uma-coleção-sem-o-mountly). | [Recuperação independente e custo da leitura parcial](BUILD.md#conferir-o-cofre-local) em macOS e Linux. A documentação identifica onde os dados ficam legíveis. [M244](BUILD.md#publicar-um-cofre-novo-no-s3) publicou uma cópia nova no S3, preservou a gravação concorrente e permitiu restauração direta no Alpine. [M247](BUILD.md#cofre-s3-em-várias-partes) também cobre arquivos grandes e interrupções. |

### O que adiaria

- **Novos protocolos de escrita.** Priorizar os cinco adaptadores diretos. Validar o comportamento de cada provedor quando o conteúdo muda antes de habilitar escrita via rclone. M177 permite conferir e abrir uma biblioteca do SharePoint em modo de leitura.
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
