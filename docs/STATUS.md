# Mountly 0.7.0

## Envio automático opcional

Testes em 27 de dezembro de 2026 no macOS 27.2.1, Apple Silicon, Xcode 27.3, com servidores de teste no próprio Mac. A atualização mantém o envio manual nas conexões existentes. A bateria de integração executou 24 dos 26 testes cadastrados. A recuperação após interrupção passou nas cinco fases em uma execução separada. O teste opcional de escala SFTP ficou fora desta rodada.

| Ensaio | Resultado |
|---|---|
| SFTP, FTP, FTPS, WebDAV e S3 com MinIO | O observador recebeu a gravação parcial de um arquivo e a criação por substituição dentro de uma subpasta com nome acentuado. A revisão de conteúdo identificou uma edição com tamanho e data preservados |
| Controle de versões | A publicação de uma alteração indicada pelo observador foi recusada quando a versão no servidor mudou. A cópia de recuperação foi preservada |
| Perfil anterior e modelo exportado | O perfil antigo permaneceu sem envio automático. O modelo não inclui a preferência de envio |
| Ensaio completo pelo app com SFTP | O servidor recebeu um arquivo novo e apenas a última de três gravações rápidas de um documento. A operação em primeiro plano adiou os envios. O teste verificou os originais guardados no servidor |
| Pausa e filtros | O item que aguardava envio ao pausar, a edição durante a pausa, o arquivo temporário, o nome oculto, o arquivo vazio e o item excluído antes do envio ficaram fora do servidor |
| Queda de rede | Com o servidor SFTP desligado, o envio de um novo arquivo pausou a observação. O diário guardou o arquivo completo e impediu uma nova tentativa enquanto havia uma pendência |

O teste de integração exercita o observador e a rotina de publicação nos cinco protocolos. O teste com a interface e a fila automática completa usa SFTP. O intervalo de três segundos agrupa mudanças de cada caminho. Ele não confirma que o editor fechou o arquivo. Eventos perdidos, pastas movidas e formatos que salvam vários arquivos podem exigir revisão manual.

### Repouso com cinco observadores

Cinco discos de edição SFTP foram preparados para uso offline com um arquivo pequeno em cada. Com todos os observadores ativos e as filas vazias, o servidor não registrou novas listagens nem leituras entre as amostras. A memória física do processo instrumentado passou de 26,5 para 26,3 MiB. O tempo acumulado de CPU passou de 0,41 para 0,42 s. O intervalo programado foi de 43 segundos, com registros do processo nos segundos 7 e 52. A medição não inclui serviços do macOS nem o servidor.

## Histórico da versão 0.6.0

## Disco de edição offline

Testes em 27 de dezembro de 2026 no macOS 27.2.1, Apple Silicon, Xcode 27.3. Os servidores rodaram no próprio Mac com dados de teste. A bateria de integração executou 23 dos 25 testes cadastrados. A recuperação do diário passou separadamente nas cinco fases. O teste opcional de escala SFTP ficou fora desta rodada.

| Cenário | Resultado |
|---|---|
| SFTP, FTP, FTPS, WebDAV e S3 com MinIO | Na terceira montagem de cada disco, o cliente usou credenciais inválidas e registrou zero requisições e zero bytes de rede na leitura e na edição |
| Cancelamento e retomada | A preparação descontou os originais já salvos por envios anteriores. Após cancelar, os dois arquivos do primeiro lote continuaram disponíveis e faltava apenas o de 4 MiB |
| Versão do servidor substituída após a preparação | A leitura local de 4 MiB conferiu byte a byte com o original nos cinco protocolos |
| Edição de sete bytes com tamanho e hora de modificação preservados | A revisão rápida ignorou a mudança. A comparação do conteúdo local identificou a edição. Uma nova mudança com a mesma data e tamanho depois da revisão bloqueou o envio antes de acessar o servidor |
| Interface em português e inglês | Após o envio seletivo, o teste fechou o servidor SFTP, remontou o disco, leu 1 MiB e encontrou o rascunho local na revisão por conteúdo |

A preparação é explícita e usa o índice fixo do disco de edição. Os lotes agrupam até 64 arquivos de uma pasta, até 2 MiB por lote, com arquivos maiores transferidos individualmente. A retomada após cancelamento considera os arquivos já incorporados ao disco. A verificação de disponibilidade confere presença, tipo e tamanho dos originais, sem reler todo o conteúdo. A comparação por SHA-256 é opcional, realizada sob demanda. O modo não acompanha mudanças externas automaticamente.

### Repouso após a preparação

Cinco discos SFTP preparados para uso offline, com um original pequeno e um rascunho local em cada. Em uma amostra com espera programada de 43 segundos, as leituras de `ps` ocorreram nos segundos 6 e 52 do processo. O tempo de CPU marcou 0,37 s nas duas leituras, com resolução de centésimos de segundo. A memória física indicada pelo `vmmap` passou de 26,2 para 26,0 MiB. Não houve novas leituras nem listagens no servidor nesse intervalo. Os valores medem apenas o processo instrumentado do Mountly. O uso durante a cópia ou a comparação depende dos arquivos e da rede.

## Histórico da versão 0.5.0

## Disco local com edição

Testes locais em 27 de dezembro de 2026 no macOS 27.2.1, Apple Silicon, Xcode 27.3. O novo modo usa exFAT e a camada de gravação nativa de imagens do macOS. As gravações do Finder modificam o arquivo local `writes.shadow`. Apenas a publicação explícita envia os arquivos selecionados.

| Cenário verificado | Resultado |
|---|---|
| Montagem em servidores de teste SFTP, FTP, FTPS, WebDAV e S3 com MinIO | Disco local, gravável e ejetável nos cinco protocolos |
| Reabertura | Uma nova sessão reabriu o índice original e o disco e encontrou o rascunho não enviado |
| Alterações | Edição parcial e criação de um arquivo de nome acentuado dentro de uma pasta nova, com conferência no servidor |
| Edição entre blocos | Após alterar sete bytes no meio de um arquivo de 4 MiB e substituir a versão no servidor, a remontagem preservou o arquivo local byte a byte nos cinco protocolos |
| Conflito | Uma alteração externa anterior ao envio foi preservada. O diário reteve a versão local completa |
| Falha de transporte | Uma interrupção SFTP durante a publicação preservou a cópia de recuperação byte a byte |
| Concorrência | Uma segunda abertura do mesmo disco falhou. A publicação de um arquivo alterado após a revisão foi recusada |
| Exclusão local | O arquivo permaneceu disponível no servidor |
| Interface | O teste do painel em português e inglês publicou um arquivo e deixou o rascunho desmarcado fora do servidor |
| Encerramento abrupto | O diário foi reaberto em outro processo após interrupção em cinco fases. O teste cobre o diário de publicação. A reabertura do disco foi testada após ejeção normal |

A bateria integrada executou 23 dos 25 testes disponíveis. O teste de recuperação em processo separado passou em uma execução independente. O teste de escala SFTP é opcional e ficou fora desta rodada.

A verificação após o envio lê o conteúdo remoto novamente e compara SHA-256 com a cópia preparada para envio. Isso aumenta o tráfego. A primeira substituição de um arquivo do índice também pode exigir uma leitura completa da versão anterior. A preservação dessa versão permite reconstruir os setores que ficaram fora das edições locais.

A revisão automática compara tamanho e data. Um editor que preserve os dois pode exigir **Escolher arquivo…**. A seleção explícita e a verificação de versões reduzem riscos, mas não oferecem bloqueio entre computadores. SFTP, FTP e FTPS podem apresentar a mesma data e o mesmo tamanho em versões diferentes. Uma substituição durante a publicação ainda pode causar um conflito. Não há propagação automática de exclusões nem atualização bidirecional do índice.

## Repouso após gravações locais

Cinco discos de edição SFTP ficaram montados com um rascunho novo em cada disco. Entre as duas amostras, passaram 43 segundos. A memória física do processo instrumentado passou de 26,8 para 25,9 MiB. O contador de CPU passou de 0,56 para 0,58 s. O servidor em loopback não registrou leituras nem listagens entre as amostras. O resultado exclui os processos do macOS e o servidor. Pastas grandes e o uso de outros aplicativos podem alterar as medições.

## Histórico da versão 0.4.0

## Disco local em modo de leitura

Testes em 27 de dezembro de 2026 no macOS 27.2.1, Apple Silicon, Xcode 27.3. A imagem virtual exFAT foi reconhecida pelas APIs do macOS como local, ejetável, navegável e somente leitura. O comando `diskutil verifyVolume` aprovou a imagem de demonstração ligada como dispositivo somente leitura. O Mountly usa a implementação exFAT do próprio sistema.

SFTP, FTP, FTPS, WebDAV e S3 com MinIO foram montados individualmente no modo local. Os testes conferiram o nome acentuado, o conteúdo completo de 4 MiB e a ejeção. Nas quatro montagens com a pasta de 1.000 arquivos vazios, também foram conferidos a contagem e um arquivo vazio. Os servidores usaram dados descartáveis no próprio Mac.

## Medições no modo local

Servidor AsyncSSH local, cliente Release e 15 ms extras por abertura de arquivo. Uma amostra de desenvolvimento por operação. O contador considera bytes recebidos pelo núcleo do app, excluindo cabeçalhos, buffers do transporte e dados descartados antes de chegar ao núcleo.

| Operação | Resultado |
|---|---|
| Montagem SFTP com arquivo esparso de 100 GiB e arquivo de 128 MiB | 0,54 s e zero bytes de conteúdo recebidos na montagem |
| Leitura de 4 KiB na posição 50 GiB | 21 ms, uma requisição e 16 KiB recebidos pelo núcleo |
| Leitura sequencial de 128 MiB pelo volume | 2,61 s e 106 operações remotas. A ponte de rede da versão anterior foi mais rápida neste cenário. |
| Montagem com 100 mil nomes, incluindo indexação | 2,15 s |
| Listagem dos 100 mil nomes pelo caminho local | 0,96 s, com conferência de conteúdo posterior no primeiro e no último item |

A primeira tentativa de montar os 100 mil nomes diretamente na raiz falhou durante a verificação inicial. O serviço de imagens solicitou milhares de setores de 512 bytes. Para raízes com mais de 256 KiB de registros, o Mountly passou a expor uma única pasta virtual no primeiro nível. O teste validou a conversão entre os caminhos locais e remotos.

## Repouso com discos locais SFTP

Amostras de aproximadamente 42 segundos com o processo instrumentado em Release e uma pasta com um arquivo pequeno por volume. Não houve listagem nem leitura de conteúdo no servidor entre as marcas de início e fim de cada amostra.

| Discos | Memória física inicial | Memória física final | CPU acumulada |
|---|---:|---:|---:|
| 1 | 23,3 MiB | 23,0 MiB | 0,00 s na precisão do contador |
| 5 | 25,6 MiB | 25,5 MiB | 0,01 s |

A medição cobre o processo Mountly. Finder, serviço de imagens, exFAT e servidor estão fora da amostra. Índices maiores ocupam mais memória até a ejeção. Aplicativos que examinam discos locais podem iniciar acessos remotos. A classificação local também não garante compatibilidade com apps que exigem APFS, gravação ou recursos específicos do sistema de arquivos.

## Histórico da versão 0.3.0

Testes de desenvolvimento em 27 de dezembro de 2026, Apple Silicon, macOS 27.2.1 e Xcode 27.3. O [guia de compilação](BUILD.md) contém os comandos para reproduzir os cenários.

### Leitura e navegação

O servidor SFTP AsyncSSH rodou no próprio Mac com um atraso de 15 ms por abertura de arquivo. Esse atraso não simula o tempo de ida e volta de cada pacote pela internet. A tabela compara uma execução anterior à mudança com a última execução em Release.

| Operação | Antes | 0.3.0 |
|---|---:|---:|
| Cópia offline de 128 MiB, incluindo sincronização do arquivo local | 3,329 s | 0,509 s |
| Operações do cliente remoto durante a cópia, incluindo metadados | 130 | 3 |
| Ler 4 KiB na posição 64 MiB pelo volume montado | 149 ms | 80 ms |
| Dados recebidos pelo núcleo até dois segundos depois de fechar o arquivo | 4.460.544 bytes | 339.632 bytes |

Quatro execuções de desenvolvimento da cópia offline ficaram entre 0,504 e 0,509 s. O cliente do macOS ainda pode antecipar leituras. O contador do núcleo exclui os cabeçalhos, o tráfego de transporte e bytes descartados antes de chegar à aplicação.

- **Leitura sequencial pelo volume** — a leitura de 128 MiB pelo caminho montado após a leitura aleatória levou 0,615 s. Foram conferidos o tamanho e três bytes marcadores. O núcleo recebeu 140.378.112 bytes em 13 operações.
- **Pasta com 100 mil nomes** — abrir a raiz com 50 grupos levou 1,34 s. Encontrar o último arquivo pelo nome e calcular seu caminho no Finder com a lista em memória caiu de 183 ms para 4,0 ms após otimizar o filtro ASCII e reutilizar o índice da pasta. Essa medida exclui o intervalo de 160 ms para aguardar a digitação e a abertura da janela do Finder. Nomes não ASCII usam a busca do Foundation.
- **Arquivo esparso** — leitura de 1 MiB na posição 50 GiB de um arquivo de 100 GiB pelo núcleo.

### Repouso

Processo do app em Release instrumentado. As amostras foram obtidas com ps e vmmap. O intervalo solicitado foi de 90 s por cenário e passaram cerca de 96 s entre as leituras de cada par. Os volumes permaneceram montados.

| Volumes SFTP | Memória física inicial | Memória física final | CPU acumulada no intervalo |
|---|---:|---:|---:|
| 1 | 22,5 MiB | 22,2 MiB | 0,00 s na resolução da medição |
| 5 | 23,7 MiB | 22,3 MiB | 0,01 s |

Os números excluem o servidor, o Finder e auxiliares do sistema. Não houve novas listagens no servidor entre as marcas de início e fim de cada amostra. Abrir uma pasta ou outro aplicativo consultar o volume pode reativar a conexão.

### Verificações

- **Integração** — 20 testes executados e dois cenários separados de escala e recuperação. A rodada completa usou MinIO, AWS CLI, rclone com configuração de teste, Quick Look e volumes reais do macOS ligados a servidores locais. SFTP, FTP, FTPS, WebDAV e S3 passaram pelo salvamento com arquivo temporário do Foundation e pela conferência do conteúdo direto no servidor.
- **Interrupções** — a resposta WebDAV foi cortada após 512 KiB e 73 bytes. O cliente completou o arquivo com uma nova requisição e conferiu todos os bytes. Versão alterada, intervalo incorreto, ausência de versão na retomada, versão fraca após interrupção e segunda queda não produziram arquivos finais. A pausa liberou a leitura e manteve as consultas disponíveis. A retomada manual também passou pela comparação byte a byte.
- **Recuperação** — reabertura do diário em outro processo após encerramento abrupto em cinco fases de envio. A gravação continua experimental. Uma troca de nomes bem-sucedida não garante atomicidade remota.
- **Painel** — testes em português e inglês com dois volumes de demonstração, redefinição de sessão, reconexão, cópia offline, ajustes em janela única, edição e ejeção externa. O app permaneceu sem ícone no Dock.

### Pendências da versão 0.3.0

A montagem local usa o cliente de rede do macOS. Falta validar a classificação do disco e a compatibilidade com aplicativos que exigem um volume local. Também faltam testes em contas comerciais, compartilhamentos SMB e NFS reais, mudanças entre redes e salvamentos concorrentes. Pacotes de arquivos, tags e atributos estendidos do macOS exigem validação própria.

## Histórico da prévia 0.2.0

Validação local em 27 de dezembro de 2026, Apple Silicon, macOS 27.2.1 e Xcode 27.3. As medidas são observações em uma máquina. O modo de compatibilidade aparece no Finder como volume **de rede**. Ainda falta validar a extensão FSKit em um Mac provisionado.

### Evidências

| Área | Resultado |
|---|---|
| App | Compilação Debug e Release, assinatura ad hoc verificada, ZIP e DMG arm64 com soma de verificação. Atualização local de 0.1.0 para 0.2.0. O processo instalado iniciou em modo acessório. |
| Interface | O teste em português e inglês usou preferências isoladas, fez uma ida e volta pelas Chaves, montou dois volumes, criou uma cópia local, abriu uma única janela de ajustes e conferiu edição, ejeção externa e remoção. As imagens do README são renderizações das views SwiftUI. |
| Integração | 17 testes executados na rodada com MinIO, rclone, AWS CLI, montagem e Quick Look. Os dois ensaios separados de escala e recuperação possuem comandos próprios. O PDF foi lido pelo Quick Look diretamente do volume de demonstração. |
| Clientes diretos | SFTP por senha e por chave, FTP, FTPS explícito, WebDAV e S3 com MinIO em loopback. A suíte exerceu leitura e escrita por montagens do macOS, troca de arquivos, conflitos, envio multipart, link temporário, criação e exclusão. |
| Falhas | O servidor SFTP interrompeu a conexão durante o envio temporário. O original e o arquivo local permaneceram intactos e a leitura seguinte reconectou. Uma segunda falha induzida na renomeação restaurou o original. Cinco processos de teste foram encerrados abruptamente em diferentes estados do diário e os dados foram reabertos por outra execução. O teste de espaço insuficiente usou um tamanho declarado excessivo. |
| Cache e cópias | Verificação de integridade, limite, expulsão por uso, separação por versão, reaproveitamento em nova sessão, pausa, cancelamento, preservação de destino existente e recuperação com novo nome. |
| Integrações parciais | Testes de construção das URLs SMB/NFS e regras de Wi-Fi. O rclone foi executado com configuração temporária de três tipos de provedor e leitura parcial de um servidor WebDAV local com nome acentuado. Nenhuma conta comercial foi acessada. |

### Repouso com SFTP montado

Medição de um volume conectado ao servidor AsyncSSH em loopback. Memória física do processo segundo vmmap e diferença do tempo de CPU segundo ps, com resolução de centésimos de segundo. Consultas de outros processos do sistema podem abrir sessões remotas.

| Compilação instrumentada | Janela observada | Memória inicial | Memória final | CPU acumulada |
|---|---:|---:|---:|---:|
| Base 0.1.0 com suporte ao teste de rede | 30 min 07 s | 22,6 MiB | 21,2 MiB | 0,20 s |
| Desenvolvimento 0.2.0 | 5 min 16 s | 22,7 MiB | 21,4 MiB | 0,02 s |
| Desenvolvimento 0.2.0 com script revisado | 97 s | 22,4 MiB | 22,3 MiB | 0,03 s |

A primeira amostra coincidiu com testes de outras montagens e registrou 18 novas listagens após a inicial. Na segunda, a leitura manual ocorreu antes da primeira nova listagem. O script foi modificado durante essa execução e falhou ao finalizar, depois da coleta. A terceira execução concluiu normalmente. Os números excluem o cliente WebDAV do macOS e outros serviços. Não sustentam uma promessa de consumo zero. Para comparar versões, repita o ensaio em uma sessão exclusiva.

### Escala e tráfego

Servidor AsyncSSH local, cliente Release e rclone 1.76.1. A pasta simulada tinha 100 mil nomes e duas entradas com conteúdo real. O teste de leitura aleatória validou 1 MiB na posição 50 GiB de um arquivo esparso de 100 GiB, sem transferir o arquivo inteiro.

| Operação | Mountly | rclone |
|---|---:|---:|
| Leitura de 128 MiB no núcleo, blocos de 256 KiB, 1 MiB e 4 MiB | 1,18 s, 0,90 s e 0,82 s | 0,46 s com cat |
| Listagem inicial de 100 mil nomes no núcleo | 1,36 s | 1,02 s com lsf |
| 100 consultas à listagem em cache | 0,62 ms no total e nenhuma requisição adicional | Sem comparação |

A comparação usa o cliente Swift já conectado e um processo novo do rclone por operação com saída descartada. Há diferenças de estratégia de leitura e de trabalho por item. Os testes medem loopback, sem simular a latência da internet.

- **Cliente montado** — ao ler 4 KiB na posição 64 MiB de um arquivo de 128 MiB, o aplicativo recebeu os bytes em cerca de 68 ms. Dois segundos após fechar o arquivo, o núcleo havia recebido 5,25 MiB do SFTP nessa rodada e 4,25 MiB na anterior. O cliente do macOS antecipa leituras.
- **Pastas grandes** — a tentativa inicial de entregar os 100 mil itens de uma vez foi interrompida após cerca de dois minutos. O processo webdavfs_agent passou de 940 MiB de RSS. A versão revisada abriu a raiz em 1,39 s com 50 grupos de 2 mil itens. Foram conferidos o primeiro e o último grupo, incluindo a leitura dos arquivos e a recusa de gravação pelo caminho virtual. A medição da raiz não inclui abrir cada grupo.
- **Caminhos** — acima de 5 mil entradas, os grupos são uma representação temporária de leitura apenas na ponte. As entradas permanecem na pasta original no servidor. O núcleo ainda mantém o índice de um diretório grande em memória enquanto ele está ativo.
