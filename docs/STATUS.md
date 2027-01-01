# Mountly 1.0.0-rc.36

## Validação entre macOS e Linux

**[M228 · Conflito durante o último comando](BUILD.md#concorrência-durante-o-último-comando).** Em 30 de dezembro, o cliente Linux gravou e confirmou o conteúdo enquanto o Mac aguardava a publicação. S3, WebDAV e SFTP preservaram o arquivo nos seis casos. No FTP e nos dois modos FTPS, a renomeação comum do pyftpdlib substituiu a versão do Linux nos seis casos. A mesma rodada preservou todos os arquivos quando o servidor usou a renomeação sem substituição do Linux. Isso mede os servidores de teste. Uma conferência antecipada do cliente não fecha o intervalo entre a consulta e a escrita.

**[M227 · Escritores independentes em contêineres](BUILD.md#clientes-linux-no-docker).** Em 30 de dezembro, os seis protocolos passaram nos 54 casos de publicação usando o núcleo Swift no Mac, servidores no Docker e outro escritor no Alpine. Em processos novos, com os servidores removidos, o Mountly exportou as 42 edições pendentes. A conferência de todos os bytes passou. A execução com diagnósticos levou cerca de um minuto com as imagens já disponíveis.

Em separado, no WebDAV do rclone 1.76.1, os modos `--immutable` e `--ignore-existing` retornaram sucesso e sobrescreveram uma criação concorrente confirmada pelo Linux. O ensaio do FTPS registrou respostas de sucesso do servidor com transferências incompletas. O rclone recusou dois desses envios em 12 tentativas na rodada com os seis protocolos. A frequência variou entre as rodadas. Isso reforça a importância da conferência de conteúdo. A causa das interrupções entre esses dois programas continua indeterminada.

## RC36 · 1º de janeiro de 2027

### Compilação 320

**[M320 · Nomes com acentos combinantes](BUILD.md#reservas-em-pastas-com-acentos).** Um sinal como `&` seguido de um acento pode formar um único caractere visual. A ponte deixava o sinal sem escape no XML. Uma única entrada impedia abrir a pasta SFTP inteira, inclusive o arquivo vizinho. O Mountly agora codifica cada delimitador e mantém os bytes do caminho solicitado. O ensaio confere 515 endereços em uma resposta de vários blocos e compara todos os nomes na montagem oculta. Também foram verificados identificadores de versão, caminhos de 4.095 bytes e a paginação de uma pasta com 5.001 arquivos.

No ensaio otimizado com blocos de 64 KiB, gerar a listagem de 30 mil itens com horários distintos levou 379,5 ms na raiz antes da correção e 128,3 ms depois. Em quatro níveis de pastas, passou de 650,7 para 98,5 ms. São medianas de seis medições alternadas por versão. A saída para os nomes de controle foi idêntica byte a byte. A mediana dos picos de memória de três processos separados por versão foi de 12,7 e 12,5 MiB, respectivamente. A medição isola a geração da resposta, sem servidor, interface ou montagem.

Passaram 1.046 testes Swift, as conferências de nomes e conteúdo nos seis serviços, as 12 cópias imediatas durante gravações sobrepostas e os 30 trajetos da seleção com o Finder. Veja o [histórico da RC36](../CHANGELOG.md), que inclui as mudanças das compilações 312 a 320.

### Compilação 319

**[M319 · Tamanho na recópia imediata](BUILD.md#recópia-imediata-após-o-envio).** Em volumes de rede graváveis, o Mountly pede ao WebDAVFS que atualize os atributos após um envio sequencial confirmado. A proteção contra exclusões permanece ligada no ensaio. Se o Mac recusar ou demorar, o aviso distingue o envio confirmado de uma possível leitura incorreta do tamanho. Guarde o original, confira as pendências e reconecte antes de copiar. O aviso não reenvia os dados nem descarta uma cópia recuperável.

No controle com a atualização desativada, as 12 cópias de duas gravações sobrepostas em seis serviços voltaram vazias. Com a correção, voltaram todos os 31.457.346 bytes e a conferência independente dos servidores passou. O caso de cópia de seleções também passou nos 30 trajetos com FileManager e nos 30 com participação do Finder, incluindo as 12 cópias imediatas de cada rodada. O teste do menu em português e inglês preservou a recuperação de um envio SFTP interrompido após dispensar o aviso de tamanho.

O cenário com gravações sobrepostas também passou com o Thread Sanitizer e em outra execução com a fila cooperativa restrita. Em uma terceira rodada com o Finder, o FTPS implícito levou 11 segundos a mais para criar uma pasta após as reservas iniciais. A seleção inteira voltou ao Mac, com verificação independente depois de ejetar.

**[M309 · Arraste entre janelas](BUILD.md#atalhos-em-uma-janela-do-finder).** A cópia Mac → S3 → SFTP → Mac passou pelo Finder com duas janelas e 2.097.167 bytes idênticos nas quatro pontas. Cada pasta tinha um arquivo, inclusive ao consultar as duas grafias Unicode. A duplicação visual anterior não se repetiu nessa rodada. Nas duas últimas etapas foi preciso soltar sobre a pasta de destino. Falta repetir com ⌥.

As datas da cópia que sai do Mac ainda podem mudar. O arquivo local tinha uma data de dois dias antes do ensaio. Nenhum dos 60 pedidos PUT observados na rodada com Finder trouxe um cabeçalho de data de arquivo identificado pela auditoria. Não houve pedido de alteração das propriedades. O [código publicado do WebDAVFS](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/webdav_fs.kextproj/webdav_fs.kmodproj/webdav_vnops.c#L3517-L3520) descreve essa limitação. O volume mostra a data informada pelo servidor.

## RC35 · Publicação suspensa

**M319 · Recópia imediata com 0 bytes.** No código da RC34 (compilação 311) e na preparação da RC35, o Finder enviou um arquivo de 3.145.733 bytes e a montagem continuou informando tamanho zero. A cópia imediata do volume para uma nova pasta do Mac via FileManager produziu um arquivo vazio. O ensaio reproduziu o problema em S3, WebDAV, SFTP, FTP, FTPS explícito e implícito com a proteção de exclusão ativa. Os originais e os dados dos servidores de teste passaram na conferência após a ejeção. A conferência anterior desses destinos sozinha não detectava o defeito.

> [!WARNING]
> **RC34 · Confira a cópia antes de apagar o original.** Se você acabou de enviar um arquivo pelo Finder para um volume de rede do Mountly, uma cópia imediata de volta ao Mac pode ficar com **0 bytes**, mesmo após um envio completo. Guarde o original. Confira se há pendências, aguarde a confirmação do envio e, se necessário, ejete e reconecte o volume. Copie para um novo nome e compare o tamanho e o conteúdo. Se já moveu o arquivo, verifique a versão no servidor antes de gravar sobre ela.

### Compilação 318

**[M318 · Fuso por conexão](../README.md#fuso-do-servidor).** Em FTP, FTPS explícito e implícito e SFTP, a listagem, o catálogo em blocos e as consultas individuais interpretam as datas sem fuso com a mesma configuração. Conexões existentes continuam usando a hora do Mac. A busca reconhece nomes com e sem acento. A lista de cidades só é preparada quando o seletor abre. A escolha acompanha o modelo da conexão e o backup das configurações.

O [ensaio de cópia](BUILD.md#datas-no-finder-e-na-cópia-local) fixou a modificação de dois arquivos em 30 de dezembro de 2026 às 12h17 UTC. Com o fuso UTC nas três variantes de FTP e o padrão no SFTP, as 16 medições devolveram o mesmo instante na montagem e no Mac, tanto via Finder quanto via FileManager. Com isso, as cópias dos três servidores FTP deixaram de apresentar a diferença de três horas. O horário de criação exibido para esses arquivos continua sendo uma aproximação baseada na modificação.

As duas rodadas passaram pelos 18 trajetos nos seis serviços. Os bytes e as pastas vazias conferiram após a ejeção. Passaram 1.037 testes Swift, incluindo mudanças de horário de verão, links simbólicos, dados inválidos e 6.500 arquivos em vários blocos de um catálogo com o fuso de Tóquio.

### Compilação 317

**[M318 · Datas sem ano em FTP, FTPS e SFTP](BUILD.md#catálogos-grandes).** Em 1º de janeiro de 2027, a listagem `Dec 31 23:55` de São Paulo era interpretada como 1º de janeiro de 2028 às 02h55 UTC. Agora corresponde a 1º de janeiro de 2027 às 02h55 UTC. A comparação de revisões continua exigindo a data completa disponível e os nomes remotos originais. A correção usa uma referência por listagem, inclusive no catálogo em blocos, sem tráfego adicional.

Num ensaio isolado em modo otimizado com 30 mil linhas e conferência de nomes, a mediana de 12 medições alternadas por versão foi de 1.481 para 66,5 ms com horários distintos. Com um horário repetido, passou de 46,9 para 49,8 ms. O pico mediano de memória dos três processos por versão foi de 43,7 para 21,5 MiB. Esses valores medem o processamento local, sem o servidor nem a montagem. O laboratório com servidores locais também confere a data de cada entrada e os bytes do último arquivo.

Em modo otimizado, o FTP listou 30 mil horários distintos em 105 a 117 ms nas três execuções. No SFTP, as duas listagens levaram 475 e 713 ms, incluindo 344 e 550 ms para o servidor percorrer os registros. Os testes usam UTC nas duas pontas. Uma hora sem fuso continua ambígua quando servidor e cliente estão em zonas diferentes. A tentativa de listar as mesmas 30 mil entradas com limite de 4.096 no SFTP terminou sem guardar resultados parciais.

### Compilação 316

**[M310 e M311 · Da prévia à edição](BUILD.md#atalhos-em-uma-janela-do-finder).** Na janela do Finder, a Visualização Rápida no SFTP provocou duas tentativas de abrir para escrita durante leituras incompletas. Ambas receberam 412 sem token. A cópia do Mac para o S3, do S3 para o SFTP e do SFTP de volta ao Mac terminou com os mesmos 2.097.167 bytes nas quatro pontas. A conferência após a ejeção também passou. O menu registra o bloqueio no histórico e mantém qualquer aviso de envio interrompido com sua cópia recuperável. O ensaio do menu passou em português e inglês.

Antes, uma abertura recusada podia bloquear uma edição legítima por dez minutos. Agora o histórico limitado guarda a identidade observada. Uma nova abertura exige a mesma sessão, o mesmo caminho no servidor, a mesma versão e uma comparação independente dos bytes lidos. Até confirmar a gravação, o volume protege o arquivo contra exclusão e renomeação automáticas e recusa envios finais sem token. Nos seis protocolos, o laboratório de concorrência conseguiu salvar duas vezes após completar a leitura. Quando outro cliente mudou o conteúdo com o mesmo tamanho entre a prévia e a releitura, o aviso de conflito apareceu e o arquivo externo permaneceu intacto. As rodadas passaram com e sem proteção de exclusões e com o Thread Sanitizer no modo protegido.

### Compilação 315

**[M308 e M309 · Datas no volume e na cópia local](BUILD.md#datas-no-finder-e-na-cópia-local).** Ao arrastar um arquivo do Mac para S3, de S3 para SFTP e de SFTP para o Mac, os 2.097.167 bytes voltaram intactos. A criação no volume e na pasta local ficou em 31 de dezembro de 1969 no fuso de São Paulo. Faltava o campo de criação na resposta ao cliente do macOS. Com a data de modificação como referência, a prévia do SFTP e o arquivo colado no Mac mostraram o mesmo horário. A criação histórica do original continua desconhecida.

As 24 verificações do laboratório cobrem o arquivo vazio e o binário na montagem e no Mac, nos seis protocolos. Os 18 trajetos conferiram os bytes e as pastas vazias depois da ejeção. Na interface, a segunda rodada usou colagem. Um aviso inesperado ao abrir a prévia ainda reprovou o ensaio interativo. O registro mostrou duas recusas de abertura para escrita sem outro envio. Também houve duas linhas temporárias de um mesmo nome acentuado na lista do Finder e três horas de diferença no horário informado pelos servidores FTP do laboratório.

### Recibos das cópias do Finder

**[M311 · Isolar um destino incompleto](BUILD.md#recibos-da-seleção-original).** O histórico da [compilação 262](#compilação-262) atribuía a interrupção ao auxiliar de cópia. O comando do Finder devolveu o código `-8003` em 31 de dezembro, por volta das 17h09 no horário de Brasília. O registro da operação e os eventos do sistema disponíveis no intervalo não confirmam que um processo tenha encerrado. A causa continua aberta.

O erro não reapareceu nos 18 trajetos com o Finder e atraso de 11 segundos no FTPS implícito. Os recibos dos 36 arquivos enviados corresponderam a 37.748.932 bytes. Nos seis protocolos, a interrupção controlada antes do primeiro byte deixou só uma criação vazia. Ao interromper depois de 131.073 bytes, o macOS informou exatamente esse comprimento no segundo envio. O arquivo selecionado tinha 3.145.733 bytes. No trajeto completo pelo Finder, o FTPS implícito recebeu os dados por uma requisição em blocos, sem tamanho total antecipado. O novo ensaio confere os recibos contra a seleção gerada no laboratório e compara os dados no servidor após a ejeção.

### Compilação 314

**[M311 · Recuperar um envio SFTP pelo aviso depois de ejetar](BUILD.md#recuperar-uma-gravação-interrompida-pelo-aviso).** O macOS devolveu sucesso ao copiar 3.145.752 bytes para a montagem. O servidor SFTP de teste tinha fechado a conexão depois de gravar 32 bytes no temporário. No destino ficou a criação vazia do Finder. O aviso mostrava a mensagem técnica em inglês mesmo com o menu em português. Agora explica que o envio ficou sem confirmação e o destino pode estar vazio ou incompleto. Os erros de autenticação e identidade SSH mantêm suas orientações próprias.

No aplicativo empacotado em português e na compilação otimizada de laboratório em inglês, **Salvar cópia…** recuperou todos os bytes depois da ejeção. A conferência independente identificou o mesmo temporário de 32 bytes registrado na pendência e uma única tentativa de enviar o conteúdo. Ao dispensar o aviso e remontar, só o caminho do destino foi marcado como pendente. A segunda ejeção preservou a edição. Passaram os 1.027 testes Swift.

### Compilação 313

**[M35 e M311 · Reconexão com a fila de rede ocupada](BUILD.md#troca-de-sessão-com-leituras-em-andamento).** A fila podia concluir a limpeza da sessão anterior depois da primeira leitura na nova conexão. Essa limpeza apagava o aviso da nova interrupção e zerava o progresso da leitura. A troca agora reinicia os indicadores junto com a sessão. Cada leitura leva a identificação dessa sessão até o envio dos bytes e dos erros, tanto nos volumes de rede quanto nos discos locais. O fechamento do transporte continua na fila. Quem acompanha os avisos recebe a atualização fora do bloqueio.

A reprodução controlada falhou nas quatro verificações antes da correção. Depois, o aviso novo e seus 17 bytes de progresso sobreviveram à limpeza. Os erros de arquivo e de atributos que chegaram após a ejeção ficaram fora do menu. Passaram 1.027 testes Swift, 70 interrupções de listagem nos seis protocolos e o ensaio de duas cópias interrompidas no app empacotado em português. O Thread Sanitizer acompanhou 27 testes de leituras e avisos.

### Compilação 312

**[M311 · Conservar os dois avisos de leitura](BUILD.md#avisos-de-leitura-no-aplicativo-empacotado).** No mesmo volume SFTP, o servidor fechou a primeira conexão após 1.050.000 bytes e a segunda após 8.010.000. Antes, o segundo aviso substituía o primeiro e tirava o indicador do Finder do primeiro arquivo. Os dois avisos agora aparecem em **Transferências**. Fechar um deles preserva o outro. Um arquivo com o mesmo nome em outra pasta ficou sem marca.

O volume mantém em memória até 16 avisos recentes, separando o conteúdo de seus atributos. Ao ultrapassar o limite, o menu também sinaliza avisos mais antigos. Os dados de identificação se limitam ao nome do arquivo e ao resumo SHA-256 do caminho. O indicador do Finder compara os bytes exatos. A lista não cria temporizadores, gravações ou chamadas de rede. O encerramento da sessão a limpa.

Após restaurar o SFTP, as duas novas cópias passaram na comparação de 16.711.685 bytes, com os originais intactos. O ensaio usou a montagem do aplicativo, a visualização do menu e a consulta de estado que atende à extensão do Finder. A presença visual dos indicadores depende da extensão ativa no Mac.

O ensaio passou em português na configuração de depuração e em inglês na compilação otimizada de teste. Passaram 1.024 testes Swift, incluindo 500 falhas sucessivas e o descarte simultâneo de avisos. O Thread Sanitizer acompanhou 14 testes focados.

## RC34 · Publicada em 1º de janeiro de 2027

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.34). A revisão `d64d2fe` passou no [GitHub Actions](https://github.com/thiagomiranda3/Mountly/actions/runs/53131908594) e na validação local de 1 h 40 min e 20 s. A rodada incluiu 1.022 testes Swift, o Thread Sanitizer, 2.000 operações com conferência de versões e exclusões, 80 encerramentos forçados e 60 verificações da interface em português e inglês. A migração de disco de 32 GiB passou. A expansão que exige 129 GiB livres ficou de fora.

O DMG baixado do GitHub tem 43.308.032 bytes e coincidiu byte a byte com a imagem verificada. O SHA-256 é `eb2553a6c5fdf5dc8e792a4e9740db7e51619f672ca4ea4b9c4080f1b2b4cdce`.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Em 180,06 s de repouso sem volumes do aplicativo instalado, a memória física permaneceu em 19,03 MiB nas sete amostras. Foram 0,000297 s de CPU, média de 0,000165% de um núcleo, três ativações por interrupção e zero bytes lidos e gravados nos contadores do processo principal. É uma janela curta e não inclui auxiliares do macOS.

### Compilação 311

**[M311 · Evitar uma cópia antiga com a mesma data](BUILD.md#revalidar-uma-cópia-do-macos).** Depois de concluir uma leitura, o [cliente WebDAV do macOS](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/mount.tproj/webdav_network.c#L3483-L3519) pode pedir para validar sua cópia com apenas a data de modificação. Um segundo cliente trocou um byte no começo de um arquivo de 265.955 bytes, preservando o tamanho. No FTP e nos dois modos FTPS o teste conservou a data original. No SFTP, WebDAV e S3 o pedido reproduziu uma data de cache posterior à do servidor.

Antes da correção, a ponte respondeu HTTP 304 aos doze pedidos de cabeçalho e conteúdo nos seis serviços. A versão em cache poderia ficar desatualizada. Agora uma data isolada não autoriza o volume de rede a reutilizar o arquivo. As respostas de conteúdo trouxeram os 265.955 bytes atuais. O teste também confere a precedência de `If-None-Match`, as recusas por versão e a resposta condicional a um cliente HTTP independente.

Essa proteção pode custar uma transferência completa em uma reabertura, mesmo se o conteúdo não mudou. Não há sondagem em segundo plano. Uma transferência parcial continua sujeita à verificação de retomada.

Na montagem FTP real, a leitura inicial recebeu HTTP 200. Após 65 segundos, o macOS enviou `If-Modified-Since` com a data anterior. A cópia para a pasta local recebeu HTTP 200 e passou na conferência da nova versão, inclusive depois da ejeção. O Thread Sanitizer acompanhou 15 testes focados e a reprodução por HTTP nos seis serviços.

### Compilação 310

**[M310 · Recusar a leitura de atributos em transição](BUILD.md#edição-em-um-processo-appkit).** Em uma pasta de rede, um editor abriu uma cópia criada com Salvar Como. O texto voltou correto. Durante o registro do último uso, `getxattr` informou sucesso e retornou 18 bytes do índice do AppleDouble no lugar do atributo do documento. A entrada do atributo tinha mudado da posição 160 para a 200. O formato observado é compatível com as [etapas separadas de localização e leitura no código público do XNU](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/vfs/vfs_xattr.c#L1550-L1625). O ensaio não identifica a versão desse código no sistema.

Para vincular uma revisão ou conferir uma recuperação, o Mountly compara duas leituras de cada atributo comum. Se divergirem ou surgir um atributo onde a lista estava vazia, a conferência falha e a cópia local continua disponível. Até 1 KiB a comparação é direta. Para valores maiores o Mountly compara os resumos SHA-256 reutilizando o espaço da primeira leitura. O recurso continua em blocos. Listar a pasta não lê os valores.

Na listagem, até 1 KiB de nomes cabe em uma única chamada. Se [listxattr](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/listxattr.2.html) indicar falta de espaço, a consulta mede a lista e exige a leitura integral dentro do limite de 1 MiB. Na medição local otimizada, a mediana para dois atributos passou de 7,34 para 3,06 microssegundos. Sem atributos, ficou próxima de 1,97 microssegundo nos dois casos. Seis amostras alternaram a ordem das rotinas com 15 mil consultas por amostra. Essa medida cobre os nomes em um arquivo local.

**Limite observado.** Um aplicativo que consulta o atributo por conta própria pode receber a primeira amostra incorreta durante uma alteração simultânea, inclusive dentro de uma leitura coordenada. Em duas baterias de 16 sequências no WebDAV, o teste que pediu os atributos primeiro registrou sete e onze falhas respectivamente. A proteção compartilhada recusou as 18 leituras. O índice ativo do arquivo auxiliar tinha o valor correto em todos os casos. A nova montagem e as 32 conferências no servidor passaram.

No FTP também houve uma divergência na segunda amostra depois de uma primeira leitura correta. Ambas tinham 18 bytes. Em um teste com duas aberturas independentes do mesmo arquivo, `flock` recusou a tentativa de bloqueio exclusivo durante um bloqueio compartilhado no disco local. No volume de rede do WebDAV, as 12 tentativas foram aceitas. [O código público do WebDAVFS](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/webdav_fs.kextproj/webdav_fs.kmodproj/webdav_vnops.c#L4491-L4506) também ilustra por que não se deve depender desse tipo de bloqueio.

Com a busca de nomes em uma chamada e a conferência do bloco auxiliar na montagem, 12 sequências no WebDAV e 16 no FTP passaram na abertura, no fechamento e na remontagem. O ensaio comum com os seis protocolos também passou. O laboratório ainda exige que a primeira e a segunda amostra coincidam com o valor esperado. Isso não exclui uma corrida em aplicativos com outra ordem de acesso.

Passaram 1.022 testes Swift. O Thread Sanitizer acompanhou 19 testes focados e os ensaios de retomada de leitura e de conflito de edição nos seis protocolos, incluindo a recuperação das 24 edições e dos atributos correspondentes.

**M317 · Menos chamadas para arquivos pequenos.** Uma resposta verificada de até 4.096 bytes chega à camada de rede junto com o cabeçalho. O teste de retomada conta as chamadas de envio para corpos completos e parciais. A mudança não dá atomicidade a leituras de atributos de outros aplicativos.

### Compilação 309

**[M317 · Evitar uma segunda transferência ao abrir no S3](BUILD.md#atalhos-em-uma-janela-do-finder).** No mesmo ensaio da compilação 308, o Finder pediu os cinco arquivos e três retomadas. Na abertura, os GETs ao S3 caíram de oito para cinco. O volume transferiu 14.739.574 bytes de conteúdo, 49,9% a menos. A cópia posterior com ⌘V ocorreu fora da janela de reaproveitamento. Incluindo essa cópia, a economia foi de 38,8%. As três consultas HEAD na abertura foram mantidas. No SFTP, que não ofereceu uma identidade de versão equivalente, a abertura continuou em 29.423.856 bytes. Os dez originais e as duas cópias locais passaram na comparação.

Por até um segundo, o volume de rede pode conservar o último arquivo anônimo já verificado de 2 a 16 MiB. Uma retomada por data precisa do mesmo caminho, sessão e metadados. O [GET completo](https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html) e um [HEAD novo](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html) precisam identificar a [mesma versão do objeto](https://docs.aws.amazon.com/AmazonS3/latest/userguide/versioning-workflows.html). O Mountly confere de novo o SHA-256 do conteúdo local inteiro antes de enviar o primeiro byte. Retomar não renova o prazo. Outra leitura completa libera a reserva anterior. A liberação ao vencer o prazo dispensa consultas periódicas.

Dois objetos de 2.097.435 bytes com conteúdo idêntico confirmaram a diferença. O que tinha versão exigiu um HEAD e zero bytes de conteúdo na retomada. O que existia antes da ativação do histórico exigiu a releitura completa. A verificação recusou também a modificação de um único byte do prefixo no arquivo temporário. Passaram 1.018 testes Swift, as retomadas nos seis protocolos e o controle de movimentação após interrupção do SFTP.

### Compilação 308

**[M317 · O que o Finder lê ao abrir uma pasta](BUILD.md#atalhos-em-uma-janela-do-finder).** Cada volume de rede continha dois textos, um ZIP de 2 MiB, dados de 4 MiB e um binário de 8 MiB. Sem janela, listar não gerou nenhum GET de conteúdo. Ao copiar o binário, o macOS pediu um corpo completo. Em algumas rodadas também pediu intervalos de 1 MiB. As leituras desses intervalos podem compartilhar a transferência principal ou chegar depois dela.

Com a janela do Finder, em uma rodada instrumentada, a ponte recebeu cinco pedidos completos e três retomadas até o fim do arquivo em cada volume antes da seleção. O S3 transferiu 29.419.754 bytes de conteúdo e o SFTP, 29.423.856 bytes. As retomadas do ZIP, dos dados e do binário exigiram nova conferência do arquivo inteiro. Abrir a prévia do texto e usar ⌘C não acrescentou leituras de conteúdo. O ⌘V pediu outra retomada do binário. O ensaio conferiu os dez arquivos remotos e as duas cópias locais após ejetar.

O custo depende do tipo de arquivo, da atividade do sistema e do modo de exibição. Em outra rodada o SFTP trouxe o ZIP uma vez a mais. O laboratório separa consultas à ponte de transferências remotas e não atribui as consultas a um processo específico do sistema. A instrumentação de pedidos é exclusiva de depuração.

## RC33 · Publicação suspensa

### Compilação 307

**[M309 e M311 · Interrupção da leitura no SFTP](BUILD.md#atalhos-em-uma-janela-do-finder).** Ao mover com ⌥⌘V para o Mac e o S3, o Finder informou que cada item estava em uso. O servidor de teste encerrou as conexões ao receber pedidos nas posições 1.050.000 e 8.010.000. A leitura parcial seguida de erro SSH agora informa no Mountly que a leitura foi interrompida. O diagnóstico exige uma transferência ativa com parte dos dados já recebida. Ele não muda o tratamento de identidade, autenticação ou gravação e não repete operações.

Com a exclusão permitida na conta SFTP de teste, os dois originais continuaram intactos. Conferimos os arquivos direto no servidor. O Finder chegou a criar uma reserva de zero byte no S3, que ficou na lixeira protegida. Assim que liberamos o serviço, repetimos os dois movimentos sem ejetar. Após a ejeção conferimos os 16.711.685 bytes nos destinos e o histórico do S3.

Na rodada com a janela visível, o SFTP registrou dois cortes por arquivo ao entrar na pasta e outro corte em cada comando de mover. A rodada com `FileManager` registrou apenas um por arquivo. Os números descrevem uma conexão com falhas. A medição de tráfego em uma pasta acessível está em M317.

Passaram 1.017 testes Swift. O Thread Sanitizer acompanhou 11 testes selecionados e os ensaios de interrupção com e sem repetição automática pelo laboratório. Os dois controles exigem que a origem registre a interrupção como falha de conexão.

Na verificação integral da compilação 307, a leitura imediata do atributo da cópia em um volume WebDAV apresentou o mesmo problema observado no FTP na compilação 304. A montagem seguinte e os dados nos seis servidores passaram. A [compilação 310](#compilação-310) detalha a proteção adotada.

### Compilação 306

**[M309 · Salvar uma cópia pelo aviso](RECOVERY.md#conflito-ao-copiar-ou-mover-pelo-finder).** Uma gravação individual com conteúdo verificado pode ser recuperada pelo botão **Salvar cópia…** no aviso do arquivo. O tamanho indicado é o que o Mac entregou ao Mountly. O arquivo original pode ser maior. O botão usa o registro daquela tentativa, mesmo que haja outras pendências com o mesmo nome.

A exportação funciona depois da ejeção. O Mountly confere a escolha ao fechar a janela de salvar e verifica o registro, o tamanho e o conteúdo antes de publicar a cópia em um nome livre. O trabalho de disco fica fora da interface. Fechar o aviso ou salvar a cópia mantém as pendências.

Na interface em português e inglês, simulamos uma nova gravação durante a escolha do destino, cancelamento, um nome ocupado e a recuperação da revisão mais recente. As duas pendências continuaram disponíveis. Após ejetar os volumes, a função usada pelo botão exportou os dois arquivos da compilação 305. Passaram 1.016 testes Swift. O Thread Sanitizer acompanhou 20 testes direcionados e os movimentos com falha nos dois volumes.

### Compilação 305

**[M309 · Falha no fim de um movimento entre discos](BUILD.md#atalhos-em-uma-janela-do-finder).** Usamos ⌘C e ⌥⌘V no Finder com arquivos de teste. Ao mover do SFTP protegido para o Mac, o Finder avisou que copiou sem apagar o original. Os dois arquivos permaneceram íntegros.

Outro cliente gravou no S3 enquanto o Mac enviava um arquivo local de 3.145.731 bytes. O Finder retirou a origem sem exibir erro e mostrou os 11 bytes do outro cliente no destino. No movimento do SFTP para o S3, o Finder avisou sobre a exclusão bloqueada, mas indicou que a cópia tinha ocorrido. O S3 continha os 14 bytes da outra versão. O original de 3.145.732 bytes permaneceu no SFTP.

O Mountly sinalizou as duas falhas de gravação. Depois de ejetar ambos os volumes, exportamos as pendências e comparamos os 6.291.463 bytes com os arquivos de entrada. Conferimos também o histórico de cada chave. O controle com `FileManager` reproduziu os resultados sem abrir janelas.

## RC32 · Publicação suspensa

### Compilação 304

**[M311 · Reabrir um arquivo recém-extraído](BUILD.md#zip-entre-volumes-do-finder).** O macOS pode tentar aplicar permissões antes de encerrar a leitura do arquivo que acabou de extrair. A investigação da falha do FTP registrou essa ordem no WebDAV. Antes da correção, manter o GET aberto e pedir o bloqueio por outra conexão também reproduziu a recusa no SFTP.

A ponte pode conceder um bloqueio limitado aos metadados durante essa leitura. Ele exige um arquivo criado nesta extração, renomeado na mesma pasta há menos de um minuto, com sessão, versão, nome, tamanho e data compatíveis. Uma faixa isolada, leituras simultâneas do mesmo arquivo ou uma versão diferente não permitem essa exceção. O bloqueio não confirma a leitura nem autoriza gravar, mover ou apagar. Não há espera artificial ou nova transferência para concluir o pedido.

Nos seis protocolos, o laboratório pediu o bloqueio com a leitura em curso e depois de interromper o pedido e solicitar apenas o final. Nos doze cenários, o Mountly recusou a gravação com HTTP 412, preservou o original e permitiu recuperar a edição. O Thread Sanitizer acompanhou esses cenários e 25 testes selecionados. A suíte completa passou com 1.013 testes. Na extração real com e sem proteção, o `ditto` terminou sem avisos e conferimos o CRC e o conteúdo após a remontagem nos seis serviços.

Na verificação integral da compilação 304, a extração passou nos seis protocolos. O editor de teste no FTP leu o texto certo após Salvar Como, mas falhou na leitura imediata do atributo de revisão. A nova montagem e a conferência independente no servidor encontraram o texto, o atributo e as versões anteriores corretos. A falha na primeira leitura bloqueou a publicação.

### Compilação 303

**[M311 · Repetir a cópia enquanto outro cliente grava](BUILD.md#atalhos-em-uma-janela-do-finder).** No Finder, o ensaio interrompeu o processo de cópia antes do primeiro byte e depois de 131.073 bytes. Parar preservou o destino vazio. Manter Ambos criou o segundo arquivo de 3.145.733 bytes. Substituir recuperou a cópia completa e guardou os 131.073 bytes anteriores na lixeira protegida. Enquanto o Finder perguntava sobre o terceiro arquivo, o segundo cliente publicou outra versão. O Finder mostrou o erro `-50` ao tentar substituir. Após a ejeção, o histórico do MinIO continha as três versões esperadas, sem marcador de exclusão desse arquivo.

Um controle da ponte encontrou outra sequência. Uma nova consulta de metadados entre a pergunta e a resposta podia associar a escolha à versão do outro cliente. O serviço respondeu 204 ao pedido de exclusão do arquivo ainda não lido. A operação guardou a versão na lixeira protegida, mas devia ter sido recusada. Com a correção, o mesmo pedido retorna 412. Após mudança, consumo ou descarte da referência anterior, uma listagem sozinha não permite substituir ou excluir. O registro de gravações locais confere a revisão que o Finder voltou a ver. O filtro de nomes usa resumos de tamanho limitado e só pode recusar. Não há consultas periódicas.

**[M309 · Avisos no menu](../README.md#copiar-pelo-finder).** A revisão da versão, a exclusão sem confirmação, o movimento e o envio têm avisos independentes, mesmo no mesmo caminho. Uma confirmação de envio não oculta o resultado da exclusão. O menu orienta a manter as duas cópias quando não foi possível validar a versão. Uma resposta HTTP 412 durante uma alteração remota não basta para assegurar que o servidor não executou a operação.

Passaram 1.011 testes Swift, 32 casos com Thread Sanitizer e a repetição no MinIO com o mesmo detector. A segunda rodada na janela do Finder, com a correção, confirmou o alerta específico de versão e a integridade dos dois lados depois da ejeção. O ensaio de interface em português e inglês verificou quatro avisos simultâneos e uma nova confirmação de envio. O laboratório também cobriu remoção protegida no macOS para WebDAV e S3, dezoito recusas no acesso WebDAV e a retomada de leitura nos seis protocolos.

## RC31 · Substituída durante a validação

### Compilação 302

**[M309 · Duplicar e mover no Finder](BUILD.md#atalhos-em-uma-janela-do-finder).** Na janela do Finder, ⌘V na pasta de origem e ⌘D criaram quatro arquivos em S3 e SFTP. O servidor preservou os originais. Com ⌥⌘V, o controle por FileManager passou, mas o Finder em duas rodadas copiou do S3 para o Mac sem conseguir remover o original. Em uma delas o mesmo ocorreu entre S3 e SFTP. O macOS fechou o GET depois do envio de 786.432 bytes e consultou novamente trechos sobrepostos.

**[M311 · Retomada antes da lixeira protegida](BUILD.md#retomada-antes-da-lixeira-protegida).** No S3 com histórico, a ponte guarda os resumos SHA-256 do conteúdo completo preparado para o Mac, do início enviado e das retomadas verificadas. Antes de criar a cópia recuperável, compara esses dados com uma leitura independente da origem. Faz essa comparação durante a leitura da origem que a lixeira já exigia. Também exige o nome remoto exato, o tamanho e a data da leitura original, mesmo se a listagem mais recente repetir o identificador. A retomada não aprova edição do arquivo nem remoção sem proteção.

Depois da correção, duas rodadas de ⌥⌘V no Finder concluíram os quatro movimentos de S3 e SFTP para o Mac e entre os dois serviços. Cada rodada conferiu 4.194.872 bytes nos destinos, as duas versões do S3 e suas cópias na lixeira após a ejeção. A segunda repetiu ⌘C nos dois arquivos recém-chegados e ⌘V no Mac sem atualizar nem reabrir a pasta. A interface de acessibilidade do Finder exibiu uma referência temporariamente inválida no SFTP. **Obter Informações** mostrou o tamanho correto e a cópia funcionou. O perfil SFTP descartável permitia exclusão. Com o bloqueio ativo, o Mountly mantém a origem.

Passaram 1.006 testes Swift e os 21 casos selecionados com Thread Sanitizer. A ponte recusou a leitura incompleta, o trecho final sem verificação do arquivo inteiro e a troca de um único byte por outro cliente antes da remoção.

## RC30 · Substituída durante a validação

A verificação da extração de ZIP no FTP registrou um erro de `chmod` do `ditto` e um aviso de conflito no Mountly. A verificação de CRC, as pastas, os arquivos e os bytes conferiram nos seis servidores. A [compilação 304](#compilação-304) trata a reabertura durante a leitura.

### Compilação 301

**[M311 · Avisos por arquivo](RECOVERY.md#conflito-ao-copiar-ou-mover-pelo-finder).** Duas falhas em `Drafts/Original.bin` e `Outtakes/Original.bin` deixavam um só aviso. A confirmação do segundo arquivo escondia o problema do primeiro. Agora cada conexão mostra os caminhos em **Transferências**. Para liberar um aviso automaticamente, a confirmação precisa corresponder ao pedido iniciado depois da falha e ao mesmo caminho em UTF-8. Uma confirmação provisória, um clique antigo e a remontagem preservam o aviso. Fechar a linha mantém as pendências.

Nos [testes de interface](BUILD.md#avisos-ao-gravar-vários-arquivos), o menu em português e inglês distinguiu as duas pastas. O volume de demonstração manteve o aviso após a ejeção e duas montagens locais. Uma rajada simulada de 1.024 falhas com três orientações produziu três decisões de notificar. Passaram 1.003 testes Swift e os cinco testes selecionados com Thread Sanitizer. A lista se manteve em 32 caminhos por conexão depois de mais de 4 mil falhas. O aviso de excedente continuou visível depois de rever os 32 itens. O controle usa memória enquanto houver avisos, sem agendamento periódico.

### Compilação 300

**[M308 e M309 · Atalhos em uma janela do Finder](BUILD.md#atalhos-em-uma-janela-do-finder).** A primeira colagem com ⌘C e ⌘V expôs cópias de recuperação desnecessárias. O Finder pode consultar a reserva de um arquivo vazio entre duas aberturas e de novo depois de fechar a segunda. O Mountly registra essa consulta apenas para a abertura nativa seguinte, no mesmo destino e sessão. Até dois segundos após a criação, essa sequência permite recusar a remoção da reserva e conferir seu estado antes de continuar. Um arquivo vazio pré-existente continua protegido. Se a cópia só voltar a consultar a reserva após o segundo fechamento, continuam valendo as regras de [repetição após interrupção](#compilação-283).

No ensaio com a seleção inteira, o Finder copiou do Mac para o S3, do S3 para o SFTP e do SFTP para o Mac. Depois da ejeção, o laboratório confirmou 3.145.742 bytes, um arquivo vazio, uma subpasta vazia e os nomes com acentos, `+`, `%` e `#`. No SFTP, as duas reservas internas de zero bytes ficaram fora da pasta copiada. Em outra rodada, ⌘D e renomear preservaram a amostra e a duplicata de 2.097.167 bytes no SFTP. No S3 com histórico, cancelar preservou a revisão, manter ambos criou `Contrato 2.txt` e substituir manteve o original recuperável. O movimento com ⌥⌘V deixou os bytes esperados no S3 e retirou apenas a origem escolhida.

O registro de progresso de pasta também variou com o caminho do Mac. Nos primeiros 20 caminhos, 15 deixaram registros extras no servidor. O caso `source-paths` com o Finder produziu os 50 tamanhos entre 240 e 1.024 bytes, em passos de 16. O verificador exige uma pasta recém-criada pela montagem, um AppleDouble de 4.096 bytes com estrutura de controle válida, FinderInfo vazio e mapa de recursos vazio. No novo ensaio dos 50 caminhos, todos os documentos e pastas vazias chegaram ao S3. A leitura das versões após ejetar confirmou que nenhum objeto de controle ou marcador de exclusão foi publicado.

Passaram 999 testes Swift e os controles com o Thread Sanitizer para criação, interrupção, conflito e metadados. Os seis servidores preservaram integralmente um registro com FinderInfo, outro com um recurso modificado e outro com atributo de origem de tamanho desconhecido. A cópia de seleção múltipla com atraso de 11 segundos no FTPS implícito também passou. Os atalhos foram exercitados em janelas do Finder com controle da interface. As verificações automáticas de versão usam `FileManager` sem abrir essas janelas.

### Compilação 299

**[M308 · Cópia de pastas com acentos](BUILD.md#reservas-em-pastas-com-acentos).** Uma seleção enviada do Mac ao S3 e depois ao SFTP trouxe um arquivo vazio interno ao voltar para o Mac. O SFTP listava `Árvore` com o acento junto da letra. A consulta do Mac separava o acento, e o Mountly deixava de reconhecer a própria reserva. Agora a listagem, a busca e a navegação pelas páginas usam a grafia remota que acompanha as entradas. Mostrar no Finder também exclui a reserva em pastas pequenas.

A repetição trouxe os 3.145.742 bytes originais e as pastas vazias sem o arquivo interno. No SFTP, o laboratório verificou as duas formas de escrever os acentos com 1 e 5.001 arquivos, preservou uma segunda reserva de outra origem e consultou novamente as mesmas pastas sem chamadas extras. Nenhum arquivo foi excluído do servidor para corrigir a exibição.

### Compilação 298

**[M45 · Leituras compartilhadas durante a atualização da pasta](BUILD.md#pausas-em-leituras-compartilhadas).** Uma execução no GitHub registrou três chamadas durante duas leituras, com os 4.456.448 bytes esperados. A atualização da pasta entre os pedidos reproduziu o mesmo resultado no Mac. O laboratório passou a separar as consultas de metadados dos downloads e a comparar os intervalos registrados pelo servidor com os bytes e as requisições do Mountly.

Quatro rodadas com 0 e 135 ms de pausa e outra com Thread Sanitizer confirmaram dois GETs e uma listagem. Com uma pausa longa, o segundo leitor retomou a partir de 512 KiB e recebeu até o último byte em quatro intervalos contíguos. O caminho de leitura do aplicativo continua igual.

### Compilação 297

**[M28 · Menos consultas em pastas grandes do S3](BUILD.md#caminho-completo-após-gravar-no-s3).** Depois de enviar um arquivo, o Mountly pode iniciar a leitura condicional assim que encontra a chave exata. As duas verificações completas da pasta foram mantidas. Com duas pastas ancestrais, seis páginas e 40 ms simulados por consulta, a contagem caiu de 22 para 17 na primeira página e para 19 na terceira. Continuou em 22 na última. Em duas rodadas, o envio na primeira página levou entre 0,77 e 0,81 s, ante 1,02 s antes da mudança.

O laboratório passou em 26 casos, inclusive com o Thread Sanitizer. Uma duplicata, um nome equivalente em Unicode ou um ciclo na última página impediram a confirmação e preservaram os bytes locais. No [MinIO](BUILD.md#custo-do-envio-revisado-ao-s3), a criação e a substituição passaram em duas profundidades com 1.001 objetos por pasta e ao passar de 2.000 para 2.001 entradas. O segundo cliente releu o conteúdo enviado e conferiu os ETags de 3.996 objetos anteriores nessa última rodada. Na bateria de 2.000 operações, foi possível recuperar as 197 edições que perderam uma disputa e os diários das 48 interrupções. Nenhum PUT foi repetido.

### Compilação 296

**[M311 · Conferir a saída de um volume](BUILD.md#confirmação-da-ejeção).** Depois de o Utilitário de Disco informar sucesso, o Mountly consulta a lista de montagens do kernel antes de liberar a conexão criada pelo app. Um resultado vazio ou incompleto não comprova a ejeção. Se outro volume ocupar o caminho, o app interrompe a operação. Ele não repete a ejeção. Em caso de recusa, a mensagem orienta a concluir cópias e fechar arquivos abertos caso o volume continue montado.

Os 21 testes selecionados passaram também com o Thread Sanitizer. A suíte local passou com 998 testes. A conferência dos eventos de gravação recusou uma confirmação antiga e preservou o último estado da fila em disco. Esses ensaios consultaram a montagem do sistema sem solicitar sua ejeção. A verificação com discos descartáveis é independente.

### Compilação 295

**[M316 · Separar as montagens de teste da pasta temporária do sistema](BUILD.md#pastas-temporárias-dos-testes-de-montagem).** Em 1º de janeiro, ao colar no S3 pelo teclado, o Finder mostrou zero bytes mesmo depois de o objeto inteiro chegar ao servidor de teste. A fila de cópia aguardava a sincronização de uma pasta local no Finder. A pasta temporária compartilhada continha mais de 101 mil entradas. A amostra de execução identifica a espera, mas não identifica qual pasta a causou.

Após o pedido de cancelamento, a primeira ejeção informou que o volume estava ocupado. O laboratório preservou o diretório. Quando a montagem saiu, a reabertura do MinIO confirmou o arquivo completo de 2.097.167 bytes, o original e os dois arquivos de controle. A janela de progresso ainda estava pendente ao encerrar a rodada. O trajeto completo entre volumes segue em M308.

O laboratório agora separa as pastas que o Python cria para os testes. Um ensaio descartado mostrou que alterar `TMPDIR` para todos os subprocessos também deslocava os arquivos de coordenação do SwiftPM. Os dez testes do monitor passaram com e sem a opção `-O`, incluindo a execução em um processo filho com a pasta original do compilador.

### Compilação 294

**[M308 · Arraste entre processos pelo AppKit](BUILD.md#entrega-real-de-anexos-pelo-appkit).** A janela de teste revelou que, ao entregar os arquivos, o macOS abrevia `/private/var` para `/var`. O receptor agora compara as grafias do sistema, verifica o identificador da pasta privada e continua pelo diretório aberto na criação. A tentativa de entregar um arquivo por um link criado para essa mesma pasta continua recusada.

Em 1º de janeiro, o gesto na sessão gráfica passou com um arquivo e com dois arquivos. Em dois processos separados do mesmo programa de teste, a origem recebeu a confirmação de cópia e o destino conferiu a ordem, a grafia dos nomes com acento e emoji e todos os bytes. O teste de arquivo único passou pela seleção local de Dropbox, Google Drive e OneDrive sem enviar. A área de transferência geral permaneceu fora do ensaio. Houve gestos cancelados antes de atingir o destino e o teste exigiu repetir esses casos.

### Compilação 293

**[M308 · Anexos entregues ao soltar](BUILD.md#arraste-de-uma-seleção-local-para-o-mountly).** Quando outro app oferece um arquivo que só ficará disponível ao soltar, as janelas de transferência e de cópia na nuvem podem receber o anexo em uma pasta temporária privada. A entrega usa o [receptor de arquivos do AppKit](https://developer.apple.com/documentation/appkit/nsfilepromisereceiver). O Mountly prepara a prévia quando todos os nomes e arquivos conferem. Cancelar, trocar a origem ou entregar um lote incompleto impede o envio daquele lote. A confirmação continua separada.

Em 1º de janeiro, as janelas ocultas passaram em português e inglês. O ensaio usou uma área de transferência privada com fornecedores do AppKit e simulou a entrega assíncrona em disco. A suíte conferiu 24 arquivos em paralelo e recusou trocas de mesmo tamanho e data, links, nomes extras e callbacks tardios. No MinIO, cancelar antes do primeiro envio deixou zero itens confirmados. Após nova revisão, um cliente independente conferiu os três objetos criados e os anteriores, incluindo um conflito preservado. A primeira rodada em paralelo expôs uma espera indevida criada pelo ensaio de limpeza na fila de recuperação. Com a limpeza em sua própria fila, os 995 testes passaram. O Thread Sanitizer completou 20 testes, incluindo uma exportação mantida em espera de propósito. O primeiro ensaio com gesto real revelou uma incompatibilidade no caminho temporário, corrigida na [compilação 294](#compilação-294).

## RC29 · Substituída antes da publicação

A validação da compilação 292 passou nos ensaios executados. A expansão de imagem exigia 129 GiB livres e ficou sem execução. A rodada seguinte incorporou as correções do Finder.

### Compilação 292

**[M315 · Datas ausentes na revisão offline](BUILD.md#busca-no-disco-de-edição).** No Mac de teste, o HFSX expôs como zero todas as datas anteriores a 1970. A comparação agora usa o mesmo segundo que o sistema de arquivos apresenta. O catálogo, as datas originais e as revisões já gravadas permanecem intactos.

Em 1º de janeiro, o catálogo S3 sem `LastModified` apresentou apenas o rascunho criado depois da montagem. A prévia com 100 mil entradas levou 0,57 s em depuração, sem ler o conteúdo remoto. O teste também detectou a edição registrada com o mesmo tamanho e a mesma data. Num ensaio separado, o disco continha 140 arquivos com conteúdo conhecido e 14 datas de referência. Após editar um deles, ejetar e remontar, a prévia e a comparação completa apontaram somente a edição. A conferência dos originais e de todos os arquivos montados passou sem acesso ao servidor.

### Compilação 291

**[M314 · Discos de edição em exFAT](BUILD.md#conversão-de-exfat-para-hfsx).** O menu avisa sobre listagens incompletas nos discos antigos. Com o disco ejetado, **Verificar formato do disco…** consulta o índice sob demanda. A troca para HFSX exige confirmação e mantém o limite de edição. Discos sem verificação de integridade ficam fora dessa operação. O usuário pode [recuperar as edições](RECOVERY.md#discos-de-edição-em-exfat) sem converter.

Em 1º de janeiro, dois discos com 1.024 entradas cada passaram pela conversão e pela conferência offline, com e sem a pasta virtual. A cópia preservou arquivos ocultos, nomes acentuados, diretório vazio, dados de etiquetas, anexo e registros AppleDouble. O teste rejeitou uma alteração posterior em um atributo. O HFSX guarda segundos inteiros. Por isso, o registro dos originais exFAT conserva a referência de dois segundos sem alterar as datas do servidor. Versões sem esse critério recusam o novo índice.

No MinIO, duas mudanças de oito bytes ficavam fora da prévia após a troca. Uma manteve a data exata e a outra acrescentou 370 ms. A comparação integral encontrava ambas. A conversão passou a usar os resultados das leituras que já fazia para registrar essas diferenças. A prévia identificou as duas, junto com os três rascunhos anteriores. Com 2.048 mudanças simuladas, a fila preserva os avisos existentes, sinaliza a necessidade de revisão integral e mantém até 512 caminhos.

O ensaio de 32 GiB testou falta de espaço, cancelamento, envio pendente, alteração da cópia de trabalho e interrupção de processo antes da troca. A pasta original permaneceu idêntica em cada caso e na versão retida após o sucesso. O Mac abriu a cópia sem acesso ao servidor. A extração independente de um pacote Apple Archive conferiu os bytes e o anexo de 70.001 bytes. O app mantém os atributos de quarentena. Uma atualização da data anônima só é admitida na cópia privada quando coincide com a data efetiva de montagem e preserva os demais atributos e sinalizadores.

O ensaio SFTP em português e inglês incluiu cancelamento, confirmação, nova consulta ao formato e reabertura com o servidor desligado. A configuração não mudou e a comparação completa separou o rascunho da edição já publicada. O ensaio fornece as respostas ao diálogo no próprio processo de teste.

## RC28 · Substituída durante a validação

A prévia offline marcou indevidamente 100 mil entradas S3 como edições num catálogo sem datas. A falha também ocorreu com 1.024 entradas. A RC28 não foi distribuída. A [compilação 292](#compilação-292) corrige a comparação.

### Compilação 290

**[M313 · Edição em pastas grandes](BUILD.md#edição-em-pastas-grandes).** Nos discos novos, os arquivos ficam na raiz do Finder, inclusive nas pastas de 100 mil itens. Todo disco novo com edição usa HFSX, inclusive quando a primeira pasta ainda está vazia. Nos discos de leitura, o critério continua sendo 48 KiB de registros exFAT em qualquer pasta. O sistema continua usando a mesma base e a mesma camada de alterações nos discos existentes.

Copiamos uma pasta com 4.096 arquivos pelo Finder para um disco exFAT vazio. Uma das 48 listagens simultâneas mostrou 3.490 nomes. Ao reabrir a mesma imagem, conferimos os 4.096 arquivos pelo nome e pelo conteúdo. Todos estavam intactos. O resultado explica por que escolher o formato só pelo tamanho inicial do catálogo deixava uma lacuna.

No HFSX vazio, a cópia de entrada pelo Finder levou 2,78 s e as 48 consultas retornaram todos os nomes. Depois de ejetar e remontar o disco, o Finder copiou a pasta de volta ao Mac. Cada arquivo coincidiu com o original. O teste usou o comando de cópia do Finder, sem simular teclas ou acessar a área de transferência.

Em dez rodadas, seis leitores consultaram a pasta enquanto o Mountly revisava as alterações e uma tarefa paralela gravava dados no mesmo disco. As 60 consultas identificaram os 100 mil nomes. A prévia encontrou a edição em todas as rodadas. A remontagem sem acesso ao servidor recuperou os bytes da última gravação.

A ampliação de um disco mantém o formato original. Na comparação de duas imagens de teste por formato, a cópia preservou etiquetas, atributos, o *resource fork*, uma renomeação e uma exclusão após a remontagem. A verificação também inclui as permissões do HFSX e o valor da quarentena que o macOS pode acrescentar ao copiar.

No [laboratório com clientes Linux](BUILD.md#edição-em-pastas-grandes), WebDAV, S3, SFTP, FTP e as duas variantes de FTPS concluíram a cópia, o envio, a preservação de duas versões concorrentes e a reabertura offline. Foram 18 montagens de HFSX no fluxo normal e outras 18 com uma interrupção entre a ejeção e o registro do fechamento. O ensaio com links recusou um caminho indireto, um arquivo com dois nomes e uma aprovação anterior à criação do segundo nome.

**Repouso depois de editar.** Em uma compilação otimizada no M3 Max, montamos discos locais ocultos sobre SFTP de teste. Os observadores ficaram ativos em 1, 3 e 5 discos, respectivamente. Os demais receberam um rascunho local. Cada intervalo começou depois de pelo menos 35 segundos de estabilização. As amostras tiveram zero pedidos ao servidor, canais abertos, bytes de cache e leituras ou gravações em disco pelo processo do Mountly. A medição exclui o Finder e os serviços de imagem de disco do macOS.

| Discos | Duração | CPU de um núcleo | Memória física ao fim |
| ---: | ---: | ---: | ---: |
| 1 | 63,35 s | 0,00043% | 24,47 MiB |
| 5 | 64,00 s | 0,00417% | 25,88 MiB |
| 10 | 63,35 s | 0,00295% | 27,72 MiB |

São amostras breves. A variação de CPU entre cinco e dez discos não estabelece uma tendência. Veja [como repetir o teste](BUILD.md#edição-em-pastas-grandes).

**[M310 · Retomada de leitura ao extrair um ZIP](BUILD.md#zip-entre-volumes-do-finder).** Durante a validação da RC27, o Mac informou que não conseguiu aplicar permissões a um arquivo extraído por SFTP e WebDAV. A comparação dos arquivos passou. Reproduzimos a recusa nos seis protocolos ao pedir um trecho final antes de reabrir para metadados. Esse pedido passa a preservar a informação de que a leitura foi interrompida. Ele nunca completa uma confirmação de entrega. Nos seis servidores de teste, o original ficou intacto após as tentativas de gravação e remoção. A edição recusada foi recuperada no Mac. O Thread Sanitizer acompanhou os 12 cenários de reabertura e as 12 extrações com `ditto`, com e sem proteção. Todas passaram. Os registros da primeira falha não identificam a ordem exata dos pedidos naquela execução.

## RC27 · Substituída durante a validação

A RC27 corrigiu a listagem de grandes pastas de leitura. Um disco de edição inicialmente vazio ainda podia apresentar a divergência após uma cópia grande do Finder. A [RC28](#compilação-290) inclui as correções das duas etapas. A RC27 fica como referência dos ensaios e não será distribuída.

### Compilação 289

**[M312 · Listagens simultâneas em discos locais](BUILD.md#listagem-simultânea-em-discos-locais).** A RC26 apresentou erro de entrada e saída ao abrir a pasta de 100 mil itens do WebDAV. As requisições da imagem tinham terminado sem erro. Em um ensaio local sem servidor, uma listagem com 100 mil resultados repetiu 606 nomes e omitiu outros 606. A contagem sozinha não bastava.

No controle sem código do Mountly, seis leitores alternaram entre Foundation, POSIX e os atributos em lote do Darwin. Em 480 leituras da mesma pasta de 100 mil nomes, houve 99 divergências no exFAT criado pelo macOS e nenhuma em HFS+ ou HFSX. O teste reproduz o sintoma neste Mac. Ele não identifica a causa interna do sistema e não permite prever a incidência em outro Mac.

Os discos de leitura passam a usar HFSX quando uma pasta excede 48 KiB em registros de diretório exFAT. O limite conservador considera o comprimento dos nomes. A imagem continua virtual e usa os mesmos intervalos verificados de arquivo. Não há conversão de alterações locais, arquivos de recuperação ou discos com edição. O controle do cofre usa somente memória para conferir os nomes descriptografados, inclusive quando o sistema muda a ordem.

**[M30 · Um milhão de objetos](BUILD.md#listagem-simultânea-em-discos-locais).** Em um M3 Max, o processo de teste otimizado listou e conferiu os nomes e leu dez amostras do serviço S3 local. A montagem é medida depois da preparação do índice e da busca. Os picos incluem o processo de teste. A memória em repouso usa o contador de memória física ao fim de 30 segundos. Os números não incluem o servidor, o Finder nem o serviço de imagens do Mac.

| Ensaio | Preparar índice | Montar | Listar e conferir | Pico de RSS | Memória física no fim |
| --- | ---: | ---: | ---: | ---: | ---: |
| Uma pasta | 13,70 s | 2,12 s | 149 ms | 74,1 MiB | 16,1 MiB |
| Grupos, datas distintas e cache SSD habilitado | 16,91 s | 315 ms | 1,40 s | 74,9 MiB | 27,1 MiB |

Os dois ensaios registraram zero pedidos ao S3 e zero despertares no contador do processo durante o intervalo parado. Os parâmetros diferentes impedem atribuir a diferença de tempo só ao agrupamento.

**[M308 · ZIP entre volumes](BUILD.md#zip-entre-volumes-do-finder).** A cópia em uma pasta local herda permissões que permitem editar. A origem permanece montada em leitura. O macOS pode interromper uma leitura ao aplicar os atributos do arquivo que acabou de extrair. Nesse caso, a reabertura para metadados não autoriza enviar, apagar ou mover os bytes. A proteção de exclusão mantém os auxiliares vazios do ZIP e registra a limpeza recusada em Atividade.

O teste de ZIP conferiu CRC, nomes, bytes, pastas vazias e permissões locais em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3, com e sem proteção. A suíte local completou 969 testes. O Thread Sanitizer não apontou corrida nos 76 testes selecionados nem nos ensaios de ZIP protegido e listagem simultânea. O cofre local `rclone crypt` retornou os 16.385 nomes esperados e terminou o intervalo ocioso sem requisições nem blocos armazenados no SSD.

### Compilação 288

**[M308 · Colar em uma janela de revisão](../README.md#arrastar-do-finder-para-uma-prévia).** Use ⌘V, o menu **Colar do Finder** ou a ação de acessibilidade na área tracejada. A simulação aceita até 256 itens da mesma pasta local. Os painéis de cópia do Dropbox, do OneDrive e do Google Drive aceitam um arquivo local. A seleção segue para a mesma conferência usada ao arrastar. A colagem preserva a origem e não inicia um envio.

O comando vale dentro da janela que recebe os arquivos. Ele não monitora o teclado ou a área de transferência do Mac. Os testes em português e inglês enviaram o atalho à janela AppKit oculta. Usaram áreas privadas para testar foco em texto, repetição de tecla, leitura adiada de uma seleção trocada, origem inválida, comando durante a conferência e seleção múltipla no S3. A colagem entre janelas do Finder continua a cargo do sistema.

**[M308 · Anexos de outros aplicativos](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** O teste com `NSItemProvider` recebeu dois arquivos locais e um anexo gerado na hora. Cancelar a entrega não criou arquivo. Um nome ocupado preservou o conteúdo anterior. Depois da ejeção, o Mac listou os quatro nomes esperados e recuperou todos os bytes em uma montagem somente leitura. Os seis serviços passaram com e sem proteção de exclusões. Este ensaio não mede a interação física de arrastar com o mouse.

**[M10 · Gravação concorrente sem resposta final](BUILD.md#interrupções-durante-uma-substituição-por-ftp).** Nos 18 ensaios de criação e substituição por FTP e FTPS, outro cliente ocupou o destino com um arquivo vazio, um trecho ou todo o conteúdo. O servidor omitiu a confirmação. O Mountly preservou os bytes presentes, deixou a edição disponível para exportação e manteve a cópia anterior nas substituições. A disputa ocorreu antes de conferir o nome pela última vez. A limitação de uma disputa durante a própria renomeação permanece.

## RC26 · Substituída durante a validação

A validação local encontrou uma falha de listagem em uma pasta grande. A RC26 não foi distribuída. A [compilação 289](#compilação-289) inclui o diagnóstico e a mudança do formato de leitura.

### Compilação 287

**[M310 · Etiquetas na cópia recuperada](RECOVERY.md#gravação-interrompida-no-editor).** Ao salvar o documento e os atributos juntos em APFS ou HFS+, o Mountly restaura as etiquetas reconhecidas no novo arquivo e confere os nomes e as cores antes de publicar a pasta. A leitura para localizar as etiquetas está limitada aos primeiros 64 KiB da cópia de atributos já conferida. A verificação da cópia integral continua obrigatória. O Mountly mantém os demais atributos e o recurso no arquivo `.appledouble`. Nomes como `Relatório.v2` são aceitos para a pasta de recuperação. Extensões que o Mac usa para pacotes, como `.rtfd`, são recusadas.

A suíte local passou com 959 testes. Em três rodadas com quatro conflitos por serviço, os seis serviços preservaram a versão concorrente. O macOS leu os nomes das três etiquetas na cópia exportada e uma conferência externa com `xattr` verificou as cores. Isso inclui os escritores no Docker. Os testes com formatos desconhecidos, índices incompletos, alteração de etiquetas durante a publicação e um recurso de mais de 512 KiB confirmaram que os bytes da edição e do arquivo de atributos continuaram disponíveis. O painel passou em português e inglês.

### Compilação 286

**[M310 · Recuperar o documento com os atributos](RECOVERY.md#gravação-interrompida-no-editor).** Em 24 conflitos de gravação do AppKit, o texto podia ser recuperado, mas o bloqueio dos 24 arquivos de atributos continuava ativo até a ejeção. Agora o Mountly libera o arquivo de atributos já fechado da mesma sessão e tentativa de salvamento. Em **Ver pendências**, uma ação salva os dois arquivos em uma pasta nova. A associação confere os identificadores, os caminhos e o conteúdo exato sob bloqueios locais. Uma interrupção entre os dois registros mantém o resgate individual disponível. Um salvamento bem-sucedido dispensa essas gravações adicionais.

Nos seis serviços de teste, conferimos 24 conflitos por rodada com a configuração padrão, com proteção de gravação, com um escritor Linux no Docker e com o Thread Sanitizer. O servidor manteve os bytes do concorrente. A exportação em conjunto, antes da ejeção, e as duas cópias individuais, depois da ejeção, corresponderam aos arquivos temporários do editor. Os dois idiomas passaram pelos cenários de cancelamento, clique repetido, nome ocupado e recuperação. Também passaram 955 testes da suíte e 61 testes selecionados com o detector de corridas.

### Compilação 285

**[M138 e M311 · Verificar o volume sem acessar o servidor](BUILD.md#visibilidade-e-navegação-pelo-finder).** Uma consulta de caminho ficou presa em `stat` antes de pedir a ejeção de um volume temporário. O macOS tentava decidir se podia retirar o prefixo `/private` do caminho. No ensaio com nomes ausentes, a comparação gerava uma requisição por volume nos seis protocolos. Depois da correção, foram zero nos seis. O Mountly compara caminhos locais válidos e consulta a tabela de montagens sem esperar pelo volume. Um caminho ambíguo não autoriza uma ejeção.

Na execução com o Finder, a verificação durante uma listagem S3 bloqueada chegou à chamada de ejeção em 0,63 ms. O ensaio simulou um disco ocupado antes de iniciar a ferramenta e leu a pasta depois de liberar a resposta. O tempo de uma ejeção real ainda depende do macOS.

**[Confirmação local da ejeção](BUILD.md#perda-de-resposta-ao-montar-e-ejetar).** Ao criar a pasta do disco, o mesmo caminho temporário podia mudar de grafia e impedir a gravação da confirmação local. O Mountly agora guarda o caminho usado para criar a pasta, exige a reserva original e mantém as verificações do dispositivo e do conteúdo. O disco de teste que revelou a falha foi reaberto sem rede. As três cópias de 4.194.441 bytes, os atributos e a confirmação de fechamento foram verificados.

Os [seis protocolos no Docker](BUILD.md#disco-do-mac-e-edição-pelo-linux) passaram com uma interrupção simulada após a ejeção e antes da confirmação local. O segundo processo exigiu revisão e recusou ampliar o disco pendente. Após nova ejeção, conferiu o registro de fechamento. Também passaram os 950 testes Swift, a perda de resposta da montagem do disco de edição S3 e as verificações de visibilidade com o Finder e com o Thread Sanitizer.

### Compilação 284

**[M310 · Salvar em um editor AppKit](BUILD.md#edição-em-um-processo-appkit).** Um editor em outro processo abriu o mesmo documento duas vezes, alterou o texto e executou salvamento automático, Salvar, exportação de cópia e Salvar Como. Um novo processo reabriu os documentos depois de remontar o volume. O texto e o atributo de cada revisão, inclusive das duas versões anteriores, corresponderam nos seis protocolos diretos com e sem proteção de exclusões.

Nas 48 disputas locais e nas [24 disputas com um cliente Linux](BUILD.md#disco-do-mac-e-edição-pelo-linux), o editor recebeu um erro e manteve o texto alterado vinculado ao arquivo de origem. O destino conservou a edição do segundo cliente. O verificador comparou cada texto exportado e seu arquivo de atributos com os bytes do estágio correspondente. Com o Thread Sanitizer, passaram os dois cenários do editor com proteção e os 56 testes relacionados.

Os painéis de abrir e salvar receberam pastas e nomes sem aparecer na tela. A interação com janelas de editores de terceiros ainda precisa de validação. O cliente Alpine acessou o servidor diretamente e apenas o Mac montou o volume.

### Compilação 283

**[M311 · Repetir uma cópia interrompida](BUILD.md#repetir-uma-cópia-interrompida).** Quando o processo de cópia terminou antes do primeiro byte, o destino ficou vazio. A primeira tentativa de substituir pelo Finder falhou nos seis protocolos. O Mountly tratava o pedido como uma etapa da criação em andamento. Agora, se o macOS voltar a consultar diretamente o arquivo após fechar as duas aberturas e a seleção não continuar em progresso, o pedido volta a seguir as regras de proteção. A consulta sozinha nunca autoriza remover um arquivo.

Com a proteção ligada, o Finder conseguiu repetir no S3 com histórico e no WebDAV. Os servidores preservaram a versão vazia e a versão de 131.073 bytes. SFTP, FTP e FTPS mantiveram o bloqueio e o aviso para usar outro nome. Os seis serviços conservaram a alteração feita pelo segundo cliente. Passaram o controle por FileManager e as duas rodadas com o Finder, com e sem aspas no ETag da listagem WebDAV. O ensaio simulou a saída de um processo auxiliar próprio. A causa do erro do Finder na [compilação 262](#compilação-262) continua em aberto.

Em **Transferências**, os envios de arquivos no volume de rede mostram a quantidade de bytes confirmada pelo servidor. O Mountly não conhece o tamanho da seleção quando o cliente entrega apenas um trecho como gravação válida. Veja [como conferir a cópia](RECOVERY.md#cópia-interrompida-antes-do-fim-do-arquivo).

Passaram os 947 testes Swift. Com o Thread Sanitizer, passaram também 56 testes focados e as interrupções com FileManager e Finder. A rodada com atraso de onze segundos no FTPS completou os 18 trajetos. A repetição sem histórico no S3 foi um teste de cópia para nomes livres.

### Compilação 282

**[M310 · Recuperação de RTFD](RECOVERY.md#pacote-com-anexos).** A linha do pacote em **Ver pendências** permite salvar o documento completo no Mac quando o Mountly recebeu o conjunto fechado do editor. Um registro no diário de `TXT.rtf` identifica até 64 arquivos daquela tentativa, com os nomes e as verificações de conteúdo. A exportação roda fora da interface, mantém os originais e só entrega o pacote com um nome livre. Se o conjunto estiver incompleto, os arquivos recebidos continuam disponíveis separadamente.

Nos cinco serviços com criação de pacotes, as duas rodadas de conflito recuperaram 60 documentos completos e 180 arquivos avulsos. O AppKit reabriu duas edições distintas do mesmo nome e verificou os anexos. Passaram os 946 testes Swift e 88 testes focados com o Thread Sanitizer. Em português e inglês, a interface passou pela configuração da janela de salvar, cancelamento, clique repetido e nome ocupado. Com 192 pendências, o painel ficou três segundos sem reler o diário nos dois idiomas. [Como reproduzir](BUILD.md#salvar-como-em-pacotes-rtfd).

### Compilação 281

**[M310 · Salvar Como em pacotes RTFD](BUILD.md#salvar-como-em-pacotes-rtfd).** O Finder continua copiando documentos com anexos nos seis serviços diretos. No modo de rede, FileWrapper e NSDocument já conseguem gravar um RTFD novo em SFTP, FTP, FTPS explícito, FTPS implícito e WebDAV com escrita habilitada. Exige nome livre, sem arquivo de atributos anterior, um único nível e até 64 arquivos, incluindo o texto. No FTP e em FTPS continua valendo a exigência de escritor exclusivo.

O Mountly verifica os arquivos recebidos, os bloqueios encerrados pelo macOS e o conteúdo de cada arquivo antes e depois de renomear a pasta. As leituras adicionais dependem do tamanho dos anexos. Uma interrupção mantém os arquivos já recebidos em **Ver pendências** para [exportação local](RECOVERY.md#pacote-com-anexos). O Mountly recusa a troca de pacotes existentes, subpastas e gravações de pacotes por esse fluxo no S3. O S3 não oferece uma renomeação única para todos os objetos.

Nos servidores descartáveis, com a proteção de exclusão ligada e desligada, as nove falhas simuladas em cinco serviços produziram 90 recusas e 180 arquivos recuperados. As dez gravações de controle passaram. A conferência externa preservou o conteúdo do outro cliente, inclusive quando ele chegou durante a última leitura. Esses testes não demonstram atomicidade em servidores sem uma operação condicional de troca.

O AppKit confirmou 20 criações, 28 recusas e 56 reaberturas com novo perfil. Passaram os 941 testes Swift e 33 testes focados com o Thread Sanitizer, além dos dois cenários de pacotes sob o sanitizador. Em uma rodada separada de documentos comuns, um segundo escritor em contêiner Linux interveio nas duas modalidades de salvamento nos seis serviços. O teste conferiu a versão do servidor e a edição exportada no Mac.

## RC25 · Publicada em 31 de dezembro de 2026

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.25). A revisão `480ac42` passou na validação local de 88 minutos e 30 segundos e no GitHub Actions. A rodada incluiu 921 testes Swift, o Thread Sanitizer, salvamentos interrompidos, conflitos com outro escritor e a interface em português e inglês. O ensaio de expansão de disco ficou de fora por exigir 129 GiB livres. O DMG baixado do GitHub coincidiu byte a byte com a imagem verificada localmente.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Na RC25, em 30 minutos de repouso sem volumes montados pelo aplicativo instalado, o processo acumulou 0,201 s de CPU, média de 0,0111% de um núcleo. A memória física passou de 19,05 para 19,06 MiB, com pico de 21,69 MiB desde a inicialização. O conjunto residente terminou em 49,34 MiB. Foram 52 ativações por interrupção e zero bytes lidos e gravados nos contadores do processo. Os auxiliares do sistema e as instâncias do laboratório ficam fora dessa medição.

No laboratório, a listagem de um servidor WebDAV muito lento atrasou a verificação da montagem em uma pasta temporária sob `/private`. A correção da consulta de caminho entra na RC26.

### Compilação 280

**[M309 · Pastas renomeadas](BUILD.md#reservas-depois-de-renomear-uma-pasta).** Ao trazer uma pasta de volta ao Mac depois de renomeá-la, o Finder copiava também reservas internas vazias de SFTP, FTP, FTPS explícito e implícito e WebDAV. O Mountly passa a reconhecer as novas reservas após a mudança de nome ou de pasta confirmada pelo servidor. Nenhum arquivo é apagado para isso.

A cópia pelo Finder e pelo FileManager, seguida de renomeação, mudança de pasta, ejeção e nova montagem, manteve os arquivos ocultos do usuário, os arquivos vazios e o pacote RTFD. No S3, a verificação usou apenas cópia, pois o Mountly continua recusando a movimentação de pastas inteiras nesse serviço.

O registro local cabe em 32 KiB mais 32 bytes de verificação. Com o registro cheio, mil emissões levaram 361 ms na primeira implementação e entre 60 e 65 ms em três repetições com a busca ordenada. Sem histórico, as três repetições levaram de 31 a 35 ms. O teste em compilação de depuração mede só a preparação local das reservas.

### Compilação 279

**[M311 · Espaço após fechar uma cópia temporária](BUILD.md#recepção-de-um-documento-com-pouco-espaço).** No disco APFS de 192 MiB, o teste anterior recebeu uma recusa de espaço em 2 de 12 repetições. Em 11 de 32 consultas separadas, a primeira contagem de espaço livre ainda incluía a cópia fechada. Uma nova consulta após até 1,4 ms já mostrou a liberação dos blocos naquela medição.

O Mountly permite uma segunda consulta antes de reservar os blocos de uma cópia temporária sem nome. Em caso de insuficiência, a espera de 2 ms ocorre fora da interface e do bloqueio de reservas. A margem de 64 MiB continua valendo. Uma transferência já iniciada nunca é repetida por essa verificação. As 24 repetições seguintes passaram.

O ensaio de conexões locais agora separa o cliente de teste das outras tarefas Swift. Com o executor cooperativo ocupado, as oito requisições em duas conexões terminaram antes da liberação do executor. O prazo de inatividade do servidor continua em cinco segundos.

### Compilação 278

**[M310 · Pacotes com anexos](RECOVERY.md#pacote-com-anexos).** No ensaio inicial, 10 das 12 substituições de pacotes RTFD deixaram o original sob um nome temporário `.sb-…`. O texto e o anexo continuavam lá, mas o caminho original tinha sumido. Agora o Mountly impede esse deslocamento e recusa a criação de um pacote na pasta temporária de salvamento antes de aceitar o primeiro anexo.

Na repetição, com e sem proteção contra exclusão, o macOS recebeu 48 recusas de gravação nos seis servidores. Após ejetar e remontar, as 36 cópias originais abriram com os textos e anexos intactos. Outro cliente acrescentou um arquivo entre a recusa e a limpeza da pasta. O arquivo sobreviveu às tentativas de exclusão em todos os casos. O controle local com AppKit salvou normalmente.

O Finder pode copiar um pacote completo. A edição de pacotes por substituição em volume de rede continua limitada. O aviso orienta salvar no Mac antes de fechar o editor. Em S3 a limpeza confere a versão do marcador. Nos outros serviços, o Mountly preserva a pasta vazia sob o nome `.Mountly-save-…`.

### Compilação 277

**[M311 · Avisos de leitura no menu](RECOVERY.md#leitura-interrompida-pelo-finder).** O ícone na barra de menus indica a última falha de leitura de cada volume montado. Um clique no aviso da conexão mostra o motivo no início de Transferências. A atualização usa os eventos de falha e dispensa da própria leitura. Não há consultas periódicas ao volume.

Quando o macOS tenta retomar um AppleDouble por data, uma falha nessa leitura podia marcar apenas o arquivo oculto. O Mountly agora sinaliza o documento visível se a leitura anterior confirmou a estrutura dos atributos, o nome, a data e a sessão. O teste distinguiu um auxiliar legítimo de um arquivo comum de mesmo prefixo e de um arquivo com a mesma estrutura e nome não relacionado. Também cobriu mudança apenas no início, outra data, remoção por um segundo cliente e troca de sessão.

Os testes em português e inglês conferiram o aviso no menu, a identificação exata do caminho no Finder e a dispensa do aviso. O arquivo de mesmo nome em outra pasta permaneceu sem marcação.

O ensaio de repouso S3 usou a compilação otimizada com um, cinco e dez volumes de rede ocultos. Após o aquecimento, os três intervalos tiveram zero requisições, zero bytes de rede e zero conexões ativas no servidor de teste. A tabela mostra apenas o processo do aplicativo, sem os auxiliares do macOS.

| Volumes | Intervalo (s) | CPU média | Memória física ao final |
| ---: | ---: | ---: | ---: |
| 1 | 47,8 | 0,018% | 28,1 MiB |
| 5 | 47,7 | 0,046% | 28,9 MiB |
| 10 | 123,6 | 0,097% | 29,4 MiB |

Para reproduzir, rode `MOUNTLY_BENCH_COUNTS=1,5,10 MOUNTLY_BENCH_LOCAL=0 MOUNTLY_BENCH_HIDDEN=1 MOUNTLY_BENCH_LAST_SECONDS=120 .build-fixtures/bin/python scripts/idle_s3.py 45` no Mac. Outras baterias de teste estavam ativas na máquina. As 16 listagens iniciais ficaram fora dos intervalos ociosos.

### Compilação 276

**[M308 · Reabrir um arquivo da nuvem](BUILD.md#retomar-leituras-da-nuvem-pelo-finder).** As montagens de rede de Google Drive, OneDrive e Dropbox usam a mesma conferência integral da [compilação 275](#compilação-275) ao retomar por data. Os três simuladores do rclone reproduziram a recusa indevida antes do ajuste. Depois dele, devolveram os 16.378 bytes corretos. A alteração de um único byte antes do intervalo, sem mudança na listagem, impediu a entrega nos três casos. As três tentativas de gravar foram bloqueadas.

Em separado, a API simulada do Dropbox retornou o intervalo de 5.111.826 bytes e uma cópia pelo disco local preservou os 5.242.897 bytes. Com o rclone real e um remoto crypt descartável, a cópia pelo disco local preservou os 16.777.353 bytes. O teste observou zero requisições em repouso e zero bytes nos caches de blocos da memória e do SSD. As oito interrupções com o servidor local também permitiram a leitura seguinte antes de liberar a resposta interrompida. Faltam medições em contas comerciais.

### Compilação 275

**[M308 · Retomar uma leitura sem perder os atributos](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Antes da correção, os seis serviços recusavam todos os 18 pedidos legítimos de continuação por data reproduzidos a partir do tráfego da montagem. O macOS podia devolver a cópia do documento sem a etiqueta, o atributo personalizado e o arquivo de recursos. A [compilação 274](#compilação-274) descreve a falha observada.

Quando o macOS pede o fim de um arquivo já aberto, o Mountly procura uma leitura integral da mesma sessão, caminho e versão. Confere novamente o conteúdo inteiro com SHA-256 em uma leitura independente e só então entrega o intervalo. A data sozinha nunca autoriza a operação. O histórico mantém até 128 comprovantes de até dez minutos, sem reter o conteúdo nem agendar trabalho em repouso. Uma data reutilizada para conteúdos diferentes ou um comprovante descartado podem impedir a retomada. Essa proteção é específica para a montagem nativa e não muda a validação dos demais clientes HTTP.

Nos seis serviços, os 18 pedidos válidos passaram, com o intervalo em memória ou em arquivo temporário. Os seis pedidos após mudança de um byte no trecho inicial foram recusados. O teste da verificação do conteúdo também recusou essa alteração nos dois tamanhos de intervalo mesmo usando os metadados atuais do servidor. Em duas rodadas com montagens aos pares, as 480 cópias sem proteção contra exclusões e as 960 com proteção conservaram os atributos esperados para cada tipo de salvamento. Os testes usam FileManager e comparam os resultados com os de um disco local.

### Compilação 274

**[M311 · Limpeza antes de publicar e após reconexão](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Um cliente independente pode criar arquivos na pasta de trabalho que o AppKit abriu para salvar um documento. Na simulação sem proteção contra exclusões, o servidor aceitou a remoção de um desses arquivos antes da troca e de outro depois de invalidar a sessão. A leitura direta confirmou as 12 ausências nos seis serviços de teste.

A ponte agora distingue a autorização para retirar uma pasta conferida do registro que impede limpezas indevidas. A autorização exige a sessão original e expira após um minuto sem progresso. A proteção usa o histórico em memória com tamanho limitado. Ela continua válida se a autorização expirar, se 130 novas pastas deslocarem o registro original ou se a sessão mudar. Um registro nesse histórico só pode bloquear uma operação e expira sem tarefas em segundo plano.

Nos seis serviços, com e sem a proteção opcional, o teste recusou a remoção antecipada, a movimentação de outro arquivo, a tentativa de devolver o documento à pasta de trabalho e a limpeza tardia do arquivo e da pasta. A conferência independente encontrou os três arquivos do segundo cliente intactos em cada uma das 12 execuções. O teste invalida a sessão local e usa protocolos reais em servidores descartáveis. A suspensão física do Mac continua pendente.

**M308 · Atributos na cópia local.** Duas montagens lendo os mesmos arquivos revelaram uma falha intermitente. Oito de 480 cópias chegaram ao Mac sem os atributos. A conferência independente dos seis serviços encontrou os originais e os arquivos auxiliares intactos. Em uma nova execução, o rastreamento mostrou uma retomada HTTP com `If-Range` baseado em data e resposta 412. O [cliente publicado pela Apple](https://github.com/apple-oss-distributions/webdavfs/blob/main/mount.tproj/webdav_network.c) também documenta esse pedido após interromper uma leitura. A [biblioteca de cópia](https://github.com/apple-oss-distributions/copyfile/blob/main/copyfile.c) pode retornar sucesso ao encontrar uma lista vazia de atributos. Um teste de retomada precisa exigir prova do conteúdo anterior mesmo quando o tamanho e a data não mudam.

### Compilação 273

**[M310 · Etiquetas após editar](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Em uma troca atômica, o macOS pode pedir a remoção do arquivo de atributos logo após salvar o texto. Com a proteção ligada, a edição continuava com os atributos antigos nos seis protocolos. Quando o AppKit enviava novos atributos, um arquivo de recuperação podia ficar visível no diretório de trabalho e impedir a limpeza.

O Mountly agora confere o conteúdo dos dois documentos e guarda os atributos anteriores junto da versão substituída. Um nome iniciado por `._` é insuficiente para autorizar a troca. O salvamento exige a estrutura AppleDouble, o conteúdo esperado e a relação entre os dois nomes. No diretório de trabalho, somente as cópias de atributos reconhecidas por nome, tamanho e conteúdo ficam fora da listagem do editor.

Nos seis serviços, com a proteção contra exclusões ligada e desligada, 36 edições reproduziram o resultado do disco local. A escrita direta manteve as etiquetas, o atributo personalizado e o recurso de 262.145 bytes. A troca atômica criou uma versão sem esses atributos. O editor AppKit manteve os dois primeiros. Após ejetar, uma nova montagem permitiu recuperar as 24 versões anteriores das duas formas de substituição, com os atributos originais completos. A leitura independente dos servidores conferiu os arquivos internos e as versões preservadas.

**M311 · Conflito durante a limpeza.** Com a proteção desligada, uma limpeza atrasada após o desbloqueio apagou os atributos de outro cliente nos seis serviços de teste. A autorização agora vale só uma vez, durante o bloqueio original. A ponte recusa o pedido tardio e avisa para conferir os atributos. Onze cenários por serviço e por modo de proteção resultaram em 132 recusas, com os dados conferidos diretamente nos servidores. Incluem um arquivo sem versão anterior, um arquivo comum com prefixo `._`, mudanças do mesmo tamanho, reabertura, troca de sessão e repetição da limpeza.

**Inicialização do serviço de rede.** O teste passou a entregar as respostas simuladas em fila própria. Ao ocupar a única linha de execução cooperativa por 5,9 segundos, a resposta de teste antes demorava 5,91 segundos e ultrapassava o prazo. Na fila própria, chegou em 15 ms. O prazo de teste continua em cinco segundos e cada tipo de erro tem uma verificação distinta.

### Compilação 272

**[M311 · Recusa na origem durante o salvamento](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Na simulação de um editor com um arquivo aberto, a ponte recusou um MOVE sem o identificador do bloqueio. A recusa ocorria antes da proteção dos dois nomes. Depois do desbloqueio, outro MOVE conseguiu tirar o original do lugar em 12 de 12 tentativas. O ensaio usou uma edição vazia e outra de 131.073 bytes em cada serviço. Esse resultado é de uma sequência simulada pela ponte de rede. Não observamos um editor real perder o identificador.

Agora o Mountly protege a origem e o destino desde a recusa. O arquivo aberto só pode oferecer uma cópia local para recuperação. Nenhuma transferência de nome é autorizada por essa consulta. A tentativa também preserva uma gravação em andamento e impede uma segunda pendência por repetição do mesmo pedido. Nas duas rodadas, com a proteção de exclusões ligada e desligada, os 24 originais permaneceram no lugar e o verificador recuperou todas as edições. A conferência incluiu os temporários e os dados no servidor após a ejeção.

**Confirmação final.** A ponte mantém os dois nomes reservados enquanto fecha o diário local. O teste retirou o diário de seu caminho após a confirmação remota e o devolveu depois da recusa. O registro continuou disponível e a limpeza dos dois caminhos foi recusada. O teste também cobre a falta da confirmação remota, um bloqueio expirado e uma recusa durante outro PUT.

### Compilação 271

**[M310 · Apagar o conteúdo e salvar](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Quando se apaga todo o texto, o cliente WebDAV do Mac pode criar e bloquear o arquivo de trabalho e pedir a troca de nome sem enviar outro PUT. Antes, 18 de 30 gravações falharam nesse cenário. Depois da correção, as 30 passaram nos seis protocolos, tanto na rodada normal quanto na que usou etiquetas entre aspas no WebDAV. A conferência no servidor incluiu as versões anteriores e a origem do Salvar Como.

O Mountly só aceita essa sequência para um arquivo vazio que a própria montagem criou e que o cliente nativo abriu. Uma escrita posterior invalida essa autorização. A ponte sela uma edição vazia no diário quando chega a solicitação de troca e verifica os dois arquivos antes da publicação. O aparecimento de um arquivo de zero bytes, por si só, não gera uma pendência.

**[M311 · Edição simultânea](BUILD.md#clientes-linux-no-docker).** O cliente Alpine conferiu o original e o arquivo temporário antes de intervir em 12 gravações do Mac, duas por serviço. O Mac recusou as trocas, a versão do Linux permaneceu no servidor e as 12 edições do Mac puderam ser exportadas. A simulação usa um segundo cliente em contêiner. O editor e a montagem rodam no Mac.

Nos conflitos com edições vazias, o laboratório alterou o original, preencheu o temporário depois do desbloqueio ou ocupou o destino. Nas 36 tentativas, com a proteção de exclusões ligada e desligada, a troca foi recusada e o verificador recuperou cada edição vazia. A mesma bateria passou com o Thread Sanitizer.

**Diagnóstico de pastas grandes.** Na validação da compilação 269 houve uma falha EIO ao listar a pasta de 100 mil itens de uma imagem FTP. A conferência da montagem passou antes do erro. A ponte local registrou 2.382 pedidos em seis conexões, nenhuma falha de resposta e a listagem não precisou chamar o servidor. Seis repetições no mesmo binário passaram. O [ensaio de catálogo](BUILD.md#catálogos-grandes) passou a verificar todos os nomes e a registrar como as outras interfaces do Mac se comportam depois de um erro. Dez leituras de imagens em memória com a verificação nova passaram. A causa do erro original continua em investigação.

**Prazo dos envios recusados.** Uma execução no GitHub registrou o encerramento da conexão do cliente de teste. Em uma reprodução local com a fila cooperativa bloqueada, o cliente levou 5.923 ms para voltar a enviar, depois do limite de 5 s da ponte. Com uma fila independente, voltou a enviar em 13 ms, com o mesmo limite. A validação mantém os quatro casos de cliente parado ou ativo com tamanho declarado ou transmissão em blocos. O teste local reproduz uma condição possível. Não há medição da fila no executor do GitHub.

### Compilação 270

**[M308 e M310 · Salvar depois de uma cópia grande](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Ao copiar uma pasta com 520 arquivos de um volume WebDAV para o Mac, a leitura 513 esvaziava a tabela de verificações. O volume recusava até nomes novos. Falharam três de cinco operações seguintes, entre elas criar um arquivo e usar Salvar Como. Depois da correção, as 30 gravações passaram nos seis serviços. A conferência independente comparou os 3.120 arquivos baixados e os documentos no servidor depois da ejeção.

A ponte conserva até 512 comprovantes completos e libera um de cada vez, sem tirar o lugar de transferências em andamento. Um filtro de Bloom registra os caminhos que perderam a conferência completa. Uma correspondência pode exigir nova leitura, nunca autorizar substituição ou exclusão. Os primeiros 8 KiB são alocados só quando falta espaço na tabela. O histórico de leituras usa até 1,13 MiB para esses filtros. Não existe varredura periódica.

**Limites medidos.** Em um ensaio otimizado do filtro com os resumos já calculados, todos os 500 mil nomes anteriores foram reconhecidos. Entre outros 50 mil, 12 exigiriam conferência desnecessária. Com 250 mil nomes anteriores, a mesma amostra não teve recusa indevida. Em sessões longas, um filtro cheio pode exigir uma nova leitura ou outro nome para salvar. Os tamanhos e tempos desse ensaio não medem a memória total nem o custo de rede do aplicativo.

**M311 · Muitos envios.** Depois de 20 mil registros de criação, o histórico de gravações bloqueava também a abertura de um arquivo sem relação com o lote. A lista de versões deslocadas usa agora blocos com prazo próprio. O teste avança o relógio entre três lotes de 20 mil registros, confere o bloqueio dos nomes anteriores, a abertura de nomes novos e o fim da proteção. Gravações verificadas continuam substituindo a referência anterior de cada arquivo.

### Compilação 269

**[M310 · Salvar e Salvar Como pelo macOS](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** O teste montou volumes descartáveis SFTP, FTP, FTPS explícito e implícito, WebDAV e S3 versionado. Em cada volume, o Mac gravou diretamente, criou e substituiu arquivos por escrita atômica e usou as duas operações do AppKit. As 30 gravações retornaram os bytes esperados. Depois da ejeção, um verificador independente conferiu os nomes, os dados, as cópias anteriores e o arquivo AppleDouble de Salvar Como.

O Mountly acompanha o temporário de uma gravação nativa até o nome definitivo. Só permite substituir um documento se tiver confirmado sua criação temporária e puder conferir o conteúdo anterior lido ou publicado por esta montagem. A troca mantém o original no servidor. O diário local permanece disponível para exportação se faltar a confirmação final. O painel mostra o nome proposto e o nome temporário. Os ensaios de edição usam [a operação de salvamento seguro do AppKit](https://developer.apple.com/documentation/appkit/nsdocument/writesafely(to:oftype:for:)) sem abrir a janela de um aplicativo.

**[M311 · Conflitos durante a troca](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Com e sem proteção contra exclusões, um cliente independente mudou o destino entre o envio e a troca, sem mudar o tamanho. Nas 24 tentativas, o Mac informou falha, o outro conteúdo permaneceu no destino e as 24 edições locais foram exportadas após a ejeção. A sequência de recuperação do editor tentou trocar o nome do original depois de um bloqueio. A ponte agora protege os dois caminhos antes de responder, inclusive após um desbloqueio.

O teste de interrupções também trocou os bytes do temporário, encerrou a conexão antes da troca, bloqueou o destino e mudou a sessão. Dois casos extras trataram um bloqueio ainda sem versão associada e a exigência de não sobrescrever. Nos seis serviços, os dois casos permitiam renomear o original depois da recusa. No segundo, o cliente conseguia apagar também o temporário. Agora a ponte mantém a proteção após soltar o bloqueio e reconhece o nome de destino anotado durante o envio, sem conceder permissão para substituir. O teste confere os originais e as seis edições em cada serviço, inclusive por exportação do diário após a desconexão. Uma leitura seguida da consulta dos últimos cinco bytes expôs uma falha ao salvar no S3. A publicação passou a usar a sessão de leitura somente para essa conferência, inclusive durante uma segunda gravação.

Quando outro cliente cria um arquivo na pasta de salvamento, a limpeza para e o menu pede para conferir a pasta. O Mountly não envia uma exclusão recursiva. A confirmação de um envio demorado renova o prazo de limpeza apenas para a pasta criada na mesma sessão. As reservas vazias do Mac podem ficar no servidor em pastas ocultas `.Mountly-save-…`. No S3 a pasta temporária usa um objeto de controle com versão própria. O servidor de teste não atribuiu versão aos marcadores terminados em barra. O ensaio não garante exclusão mútua com programas externos em servidores que não oferecem essa operação.

### Compilação 268

**[M311 · Envio sem tamanho declarado](BUILD.md#recepção-de-um-documento-com-pouco-espaço).** Duas execuções sob carga interromperam a conexão depois de o Mountly recusar uma gravação. Quando o Mac enviava em blocos, o prazo da primeira resposta podia terminar enquanto ainda chegavam dados. Agora cada MiB recebido renova o limite de cinco segundos, com ou sem tamanho declarado. O cliente já recebeu a recusa e os bytes descartados nunca chegam ao diário ou ao servidor.

O teste adianta o relógio da conexão ao primeiro vencimento. Na versão anterior, só falhou o envio em blocos que continuou transmitindo. Com a correção, os dois envios de 8 MiB terminaram e os dois clientes que pararam após 17 bytes foram desconectados. A bateria de rede também cancela uma leitura em uma conexão reutilizada e em uma sessão escolhida pelo macOS. A conferência independente exige um único pedido ao servidor quando um de dois leitores da mesma faixa é cancelado.

O verificador WebDAV passou a consultar a lista de pedidos de cada substituição. O ensaio anterior consultava por engano a última fase, que não envia um documento. As duas substituições exigem uma consulta de bloqueio antes do único envio e duas operações de renomeação. O teste passou com 512 arquivos vizinhos e com um documento de mais de 12 MiB.

### Compilação 267

**[M310 · Mudança entre Abrir e Salvar](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Depois de uma leitura completa, outro cliente gravou uma versão diferente do mesmo tamanho. A ponte recebeu uma consulta de propriedades e, em seguida, o pedido de bloqueio para gravar. Antes da correção, os seis protocolos responderam 200. O teste parou antes do envio. Agora os seis retornam 412 e recusam a limpeza do arquivo. Se os dados chegarem sem um bloqueio anterior, a edição em conflito fica no diário até que o usuário a recupere. O teste também cobriu uma remoção pelo outro cliente.

A conferência usa o conteúdo entregue ao Mac na mesma sessão. Uma consulta de pasta, uma prévia incompleta ou uma segunda leitura incompatível não autorizam substituir o arquivo. O volume guarda resumos de até 512 leituras e compartilha o limite de 8.192 trechos alinhados. Ao perder uma confirmação para liberar espaço, exige nova leitura antes de autorizar a alteração. Um salvamento confirmado atualiza a referência para a edição seguinte. A proteção da lixeira mantém o prazo próprio de dois minutos.

Em cada serviço, o cliente leu nove bytes e pediu os cinco últimos de novo. Ao abrir para edição, a conferência leu nove bytes de conteúdo do servidor. O mesmo fluxo verificou o arquivo e o trecho. Duas gravações em sequência foram confirmadas sem novo pedido de leitura do aplicativo. Com a proteção de exclusão ligada e desligada, a conferência externa encontrou os arquivos esperados em todos os serviços e verificou nove edições recuperáveis por serviço.

### Compilação 266

**[M311 · Resposta ao salvar sem espaço local](BUILD.md#recepção-de-um-documento-com-pouco-espaço).** Na validação da compilação 264, a sincronização de um documento ficou presa em `fsync` por mais de cinco minutos. A ponte local respondeu 507 antes do primeiro byte. O macOS ainda estava enviando o arquivo quando a ponte encerrou a conexão. O original de 128 KiB permaneceu intacto.

A ponte passou a [encerrar a conexão em duas etapas](https://www.rfc-editor.org/rfc/rfc9112.html#section-9.6). Ao recusar um envio nativo, devolve o erro imediatamente e deixa o Mac concluir os dados que já estão a caminho. Os blocos restantes ficam apenas na memória durante a leitura, sem gravação no diário ou no servidor. O limite de inatividade usa o temporizador das conexões locais. A última conexão encerrada desarma esse temporizador.

Com cerca de 66 MiB livres na imagem APFS de teste, as gravações de 8, 96 e 512 MiB retornaram o erro 640 do macOS em 0,19, 0,27 e 0,64 segundo, respectivamente. Tempos do ensaio com o volume montado, sem incluir a preparação da imagem e a compilação. O espaço livre continuou em 69.787.648 bytes nos três casos e o servidor recebeu zero operações de alteração. O ensaio de conexão também cobriu quatro combinações de tamanho conhecido ou em blocos e envio completo ou interrompido.

### Compilação 265

**[M310 · Renomear enquanto o arquivo continua aberto](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** Ao salvar um documento novo, o macOS gravou em um temporário e o moveu antes de liberar o bloqueio. O Mountly procurou o nome antigo e respondeu 423 nos seis serviços. Agora o bloqueio acompanha o documento. Durante a troca, os dois nomes ficam reservados até o destino ser verificado. Depois, o nome antigo recusa uma gravação atrasada que poderia substituir um arquivo novo.

O ensaio reproduziu a sequência pela ponte local nos seis serviços. A última gravação chegou sem o identificador do bloqueio. O outro cliente ocupou o nome anterior e alterou o destino sem mudar o tamanho. Ambos os conteúdos externos sobreviveram e a última tentativa em conflito ficou disponível para recuperação. Cada protocolo terminou com sete pendências verificadas.

**Custo da verificação.** Para mover um arquivo aberto de nove bytes, o Mountly leu 18 bytes de conteúdo no SFTP, FTP, FTPS explícito e implícito e WebDAV. Uma leitura conferiu a origem e outra o destino. No MinIO, a movimentação protegida leu 36 bytes de conteúdo e o bloqueio reutilizou a confirmação dessa operação. A verificação adicional depende de uma gravação ou abertura acompanhada pelo Mountly.

### Compilação 264

**[M309 · Duplicação, renomeação e nomes ocupados](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** O Finder criou duas cópias na mesma pasta, renomeou ambas e moveu uma delas. O teste usa os nomes devolvidos pelo Finder no idioma do Mac. Após a ejeção, o verificador encontrou o original e as duas cópias com os mesmos bytes e os nomes esperados nos seis serviços. A recusa de uma substituição manteve intactos ambos os arquivos.

Ao substituir, o Finder pediu para apagar o destino antes de criar a nova versão. Com a proteção ativa, o S3 com histórico e o WebDAV guardaram os bytes anteriores numa cópia de recuperação. Em FTP, FTPS explícito, FTPS implícito e SFTP, o bloqueio de exclusões recusou o pedido. O menu agora explica o bloqueio e sugere outro nome. O ensaio usa o comando do Finder sem interagir com a caixa de diálogo nem enviar teclas.

**WebDAV.** Alguns servidores devolvem um identificador sem aspas na listagem e um ETag forte ao consultar o arquivo. Para um documento já aberto, o Mountly exige uma leitura completa e recente pelo Mac e compara o conteúdo na releitura condicional. Para um arquivo nunca aberto, exige que a data e o tamanho continuem iguais, confirma os cabeçalhos com HEAD e verifica o arquivo com GET. Uma leitura parcial ou contraditória impede usar esse caminho. A conferência acontece durante a operação. O servidor de teste registrou a retenção e a restauração dos quatro documentos válidos, incluindo dois vazios. Nos 18 casos de falha, o cliente recusou a operação antes de enviar MOVE.

**Arquivos vazios.** A validação do ETag só ocorria na entrega do corpo da resposta. O ensaio retirou o ETag de uma resposta sem corpo e o cliente aceitou mover o arquivo. Agora o transporte verifica a versão também ao encerrar a resposta e rejeita valores repetidos ou enviados no final. Nos 34 cenários de movimentação e remoção com o MinIO, quatro alteraram o ETag na verificação de um objeto vazio. O servidor manteve a origem e o destino nos quatro casos e não recebeu DELETE.

**Conexão local.** Na execução da compilação 263 no GitHub, o cliente de teste usou duas conexões em vez de uma. O ensaio agora envia quatro consultas de propriedades e duas leituras numa conexão explícita. Confere os limites de cada resposta e o fechamento após a leitura de um arquivo inexistente. O teste de reaproveitamento com URLSession continua separado.

### Compilação 263

**[M30 · Consultas em pastas grandes](BUILD.md#consultas-em-pastas-grandes-pelo-finder).** O Finder pode consultar os nomes de uma página um a um. A ponte agora reutiliza o índice da listagem e guarda as posições visíveis só quando encontra uma reserva válida. Ao trocar a lista, mesmo por outra do mesmo tamanho, ou liberar a pasta em repouso, o cache descarta essas posições. A busca pode ler diretamente a mesma sequência.

Com 100 mil arquivos em memória, cada processo preparou a página inicial e fez 120 consultas a páginas e nomes. Alternamos o uso do índice no mesmo executável otimizado, em quatro processos. A tabela mostra a média das duas execuções de cada modo neste Mac.

| Conteúdo | Recalcular a cada consulta | Reutilizar o índice |
| --- | ---: | ---: |
| Arquivos comuns | 63,4 µs | 3,7 µs |
| Uma reserva antes dos arquivos | 255,2 µs | 4,0 µs |

A preparação inicial com o índice levou de 184 a 450 µs. O máximo de memória residente do processo inteiro ficou entre 61 e 70 MiB nos dois modos. A medição isola o custo interno após a listagem e não estima a latência do servidor ou do Finder. Os testes conferiram os limites entre páginas, a troca da listagem e o descarte do índice. A cópia de ida e volta pelo Finder também passou nos seis protocolos.

### Compilação 262

**[M308 · Trazer de volta a pasta inteira](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** A cópia de uma árvore inteira mostrou dois comportamentos que uma seleção de arquivos isolados não revelava. O SFTP recusava aspas nos comandos de publicação. Em cinco protocolos, o Finder também copiava reservas vazias do servidor para dentro da pasta e do pacote RTFD. O cliente SFTP agora trata aspas e barras invertidas como partes literais de cada nome. O teste inclui uma marca combinante depois da barra invertida e compara os nomes em UTF-8 antes e depois da renomeação.

Para reconhecer uma reserva, a montagem de rede exige um arquivo vazio e uma identificação HMAC-SHA256 válida para aquela transação, pasta e destino. O Mac cria uma única chave local como atributo da pasta de recuperação ao registrar a primeira reserva. As listagens comuns não precisam abrir essa pasta. Se a identificação estiver ausente ou inválida, o arquivo permanece na listagem. O filtro vale para o Finder, a busca e a paginação dessa montagem. A [recuperação](RECOVERY.md#conflito-ao-copiar-ou-mover-pelo-finder) e as conferências de gravação continuam consultando os arquivos do servidor.

O laboratório usa o Finder e `FileManager` para copiar uma pasta, ejetar, remontar com um novo perfil de leitura e trazer a pasta de volta. Compara separadamente a origem, o servidor e o destino. Inclui nomes reservados simulados, arquivo vazio, pasta vazia, pacote e símbolos. Também exercita as duas formas observadas do registro de progresso do Finder, com 288 e 416 bytes no atributo de origem. O reconhecimento exige a estrutura completa de controle e um recurso vazio.

Em uma repetição pelo Finder, o comando de cópia devolveu o erro `-8003`. O registro disponível não identifica a falha de um processo específico. A conferência detectou a interrupção. A origem continuou íntegra e o destino no FTPS implícito continha apenas a criação vazia do arquivo de 3.145.733 bytes. A causa da interrupção permanece desconhecida. As repetições com registro das operações e com atraso não reproduziram esse erro. Se o Finder interromper a cópia antes de enviar os dados, preserve o original e confira o destino antes de tentar novamente.

Um atraso superior a dez segundos reproduziu outro problema. O Mountly tratava uma tentativa de recriação como exclusão do usuário. Agora, enquanto o Finder atualiza o registro de progresso de uma pasta recém-criada na mesma seleção, a proteção continua a recusar a remoção da reserva sem disparar um alerta indevido. A exceção exige a mesma pasta de destino, sessão e versão vazia, duas aberturas prévias e progresso nos últimos dez segundos. Expira em um minuto. A abertura e a gravação continuam verificando o estado do arquivo. Os 18 trajetos passaram com uma pausa de onze segundos no servidor FTPS implícito. A conferência depois da ejeção também passou nos seis serviços.

### Compilação 261

**[Custo da ponte de leitura](BUILD.md#custo-da-ponte-de-leitura).** O cliente WebDAV do macOS pode reutilizar uma conexão local em até 4.096 pedidos. A ponte autentica cada pedido, confere os limites da resposta e encerra a conexão ao fim de uma gravação, falha de transferência ou cinco segundos à espera de outro pedido. Uma consulta de propriedades que confirma a ausência de um item pode devolver uma resposta vazia e continuar. O cancelamento de uma leitura em preparação libera a transferência no servidor.

Em duas execuções da mesma compilação de depuração, o cliente Python fez 21.600 consultas medidas por execução em loopback com o perfil de demonstração. As amostras do processo de testes Swift excluem o cliente e incluem o ambiente de teste. Cada rodada de 2.400 pedidos usou uma conexão com a opção de reutilização. Os valores variam com a carga do Mac.

| Medida | Uma conexão por pedido | Com reutilização |
| --- | ---: | ---: |
| Conexões nas nove rodadas | 21.600 | 9 |
| CPU média do servidor por consulta | 1.612 µs | 165 µs |
| Maior amostra de memória física após uma rodada | 96,5 MiB | 13,5 MiB |
| Memória física após dez segundos de repouso | 80,4 MiB | 13,4 MiB |

Outra execução com 43.200 pedidos confirmou a renovação automática em todas as rodadas. Com servidores de teste em seis protocolos, a sequência de 24 leituras intercalou arquivos inteiros, trechos, tamanho e propriedades em uma só conexão por protocolo. Uma falha de autorização na mesma conexão encerrou o atendimento. Essas medições isolam o transporte local. O tempo total de uma cópia também depende do serviço remoto.

**Criação após uma consulta à pasta.** O segundo cliente ocupou um nome que aparecia livre na listagem anterior. O Mountly agora atualiza a pasta de destino antes de aceitar a reserva vazia do Finder. Uma reserva recusada por esse motivo não cria uma pendência vazia. Nos seis protocolos a edição concorrente ficou preservada e cada edição local em conflito foi recuperada e conferida.

**Último envio depois do fechamento.** O alerta intermitente no arquivo auxiliar de progresso da compilação 260 foi reproduzido no S3. O macOS enviou mais 4 KiB depois do desbloqueio, sem repetir o identificador. Agora a ponte usa a última versão confirmada e impede duas gravações simultâneas nesse intervalo. O ensaio com os seis protocolos preservou um atributo verdadeiro recebido depois do desbloqueio e recusou sobrescrever a versão do outro cliente tanto em um arquivo auxiliar quanto em um documento comum. No último caso, mesmo depois de a consulta à pasta já mostrar a versão mais nova, o Mountly manteve a edição do outro cliente no servidor e os bytes locais em Pendências.

No ensaio com o Finder, 216 consultas nos volumes de origem usaram 24 conexões locais. Os volumes de destino receberam 1.403 pedidos em 702 conexões. A comparação de conteúdo nos 18 trajetos ocorreu após a ejeção. Repetimos a matriz três vezes depois da correção do último envio, inclusive com o S3 sem versionamento. No WebDAV e no S3, encerramos a ponte depois de aceitar o envio e antes do primeiro byte. A conexão apenas de leitura foi retirada e a gravação em curso terminou. Outro cliente conferiu os 131.073 bytes.

O Thread Sanitizer completou 24 testes de concorrência e leitura, as disputas de gravação e os arquivos auxiliares nos seis protocolos e duas interrupções de leitura em conexão reutilizada. Não emitiu alertas nessa rodada.

### Compilação 260

**[M308 a M311 · Cópias nativas e recuperação](BUILD.md#cópia-entre-volumes-e-conflitos-no-finder).** A ponte vincula a criação vazia, a abertura para escrita e as gravações seguintes à versão observada pelo Mac. Antes de mover ou excluir o arquivo recém-gravado, confere novamente a versão. Uma atualização de progresso do Finder não aparece como confirmação de envio. Uma recusa de gravação do layout `.DS_Store` não apaga alertas de documentos.

O laboratório verificou 18 trajetos de cópia por FileManager e outros 18 pelo comando do Finder, com seleção múltipla. A verificação posterior à ejeção incluiu as pastas vazias, nomes, tamanhos e conteúdo. Outro ensaio gravou e releu tags, recurso e um atributo próprio nos seis protocolos. Durante o desenvolvimento ocorreu uma falha isolada do Finder no S3, com código −8058. Em outra passagem houve um alerta de conflito no arquivo auxiliar de progresso de uma pasta. As três repetições seguintes completaram os 54 trajetos e a investigação dos dois sintomas continua.

O segundo cliente interveio em momentos diferentes. Quando a edição ocorreu antes da abertura, o Mac recusou a cópia. No conflito tardio, tanto o Finder quanto FileManager chegaram a informar conclusão. O Mountly preservou os bytes enviados em Pendências e manteve a edição concorrente no servidor. O comando de mover do Finder manteve a origem local nesse teste, enquanto `FileManager.moveItem` a removeu nos seis protocolos. A cópia local merece atenção especial nesse caso. A barra de menus indica pendências mesmo depois de outro envio bem-sucedido.

### Compilação 259

**[M307 · Visibilidade e navegação no Finder](BUILD.md#visibilidade-e-navegação-pelo-finder).** O menu informa quando um volume está em modo de leitura. O comando de abertura usa a pasta da montagem atual e aguarda o Finder de forma assíncrona. Ocultar o volume de rede na barra lateral é opcional e independente da preferência do disco local.

Em 12 montagens, o Finder reconheceu `Localização + #1.txt` nos seis protocolos diretos com as duas opções de visibilidade. A seleção em uma área de transferência privada e a leitura preservaram o nome e os 14 bytes. Depois da ejeção, os seis servidores de teste conservaram os dados. Essas consultas não exercitam os atalhos de teclado. Nos ensaios em português e inglês, a ação de abertura do menu recebeu o ponto de montagem atual e ficou indisponível após a ejeção. Durante as gravações em lote de S3 e WebDAV, a leitura de um segundo arquivo terminou em 20 a 33 ms, antes da resposta da gravação.

Em outro ensaio, o cliente WebDAV do macOS consultou a raiz e duas subpastas de um volume visível mesmo antes da abertura da janela de recuperação. O número de consultas permaneceu em três ao abrir a janela. Com o volume oculto, a contagem permaneceu em uma nessa rodada. A opção não impede que outros programas leiam a pasta.

### Compilação 258

**[M305 · Renomear arquivos em lote no S3](BUILD.md#renomeações-em-lote-no-s3).** A aprovação vincula conteúdo, versão, tags e metadados às linhas. O app usa o histórico para recuperar uma interrupção e reabre apenas itens sem tentativa com nova autorização. Em um lote normal, reserva espaço para um original de cada vez. Em caso de dúvida, conserva o arquivo já conferido.

**[M306 · Confirmar a versão exata ao mover no S3](BUILD.md#mover-e-apagar-no-s3).** A movimentação, a renomeação em lote e a lixeira vinculam a cópia ao identificador recebido na publicação e consultam a versão original depois do marcador de exclusão. Mover no endpoint padrão da AWS também exige versionamento ativo, histórico e leitura das tags da versão original.

No MinIO, a movimentação individual com alteração de tags durante a exclusão passou de HTTP 201 a 409. O arquivo de 24.000 bytes pôde ser salvo depois de reabrir o processo e a tag ficou acessível pelo identificador da versão de origem. Quando o segundo cliente recriou o destino com o mesmo ETag, a origem permaneceu intacta. As movimentações sem conflito, inclusive de um arquivo vazio, retornaram 201.

MinIO e RustFS passaram nos 28 cenários de renomeação em lote e nos 30 de movimentação e remoção por serviço. Em ambos, o ensaio interrompeu o processo antes e depois da exclusão. Com o Thread Sanitizer, passaram os 28 casos do lote e seis de movimentação, incluindo as duas novas corridas. Em volumes montados, as execuções em português e inglês criaram três cópias e três marcadores cada, sem repetir a segunda linha após a perda da resposta. Enquanto o serviço retinha a primeira resposta, o volume leu outro arquivo em 21 a 27 ms. Não houve novas requisições na janela de 1,25 s após o lote.

### Compilação 257

**[M304 · Duplicar em outra pasta do mesmo volume](BUILD.md#duplicações-entre-pastas).** No S3 e no WebDAV, a seleção permite manter o nome de até 256 arquivos ou aplicar uma regra. A confirmação mostra o destino e o histórico vincula a retomada às duas pastas. Os registros de pasta única continuam válidos. Uma versão que só conhece uma pasta recusa o novo registro.

No WebDAV e no S3, 12 cenários por serviço conferiram 69 objetos e 19 pedidos condicionais por execução. Repetimos com um cliente Linux em Alpine, usando WsgiDAV e RustFS. A edição concorrente sobreviveu. Depois de perder a resposta do segundo arquivo, o histórico ofereceu apenas o terceiro. Depois de cancelar no primeiro, ofereceu os outros dois. Nenhuma parte de envio ficou aberta.

No volume montado, a primeira implementação recusou a prévia quando o Finder devolveu uma grafia decomposta e a chave S3 usava o acento composto. O Mountly resolve a grafia na escolha inicial, depois exige que os bytes coincidam. O SDK confirmou as chaves completas para as duas formas de `Revisão + #1`. Nos quatro fluxos em inglês e português, a leitura de um arquivo vizinho durante a cópia levou de 9 a 24 ms em loopback. Não houve nova requisição nos 1.250 ms depois da interrupção.

## RC24 · Substituída durante a validação

A verificação posterior à cópia ainda podia aceitar um destino recriado com os mesmos bytes e ETag. No MinIO, uma alteração das tags durante a exclusão da origem retornou sucesso no Finder, embora a tag só estivesse na versão histórica. A distribuição foi suspensa. Veja a [correção na compilação 258](#compilação-258).

Na medição de repouso da compilação 256, o disco local S3 ficou 8,51 s sem pedidos nem conexões novas, com CPU média de 0,0037% e pico de 43,1 MiB de memória física do processo. O SFTP ficou 8,22 s nas mesmas condições, com CPU média de 0,0096% e pico de 34,1 MiB. A amostra curta cobre o período após a liberação da conexão.

### Compilação 256

**[M303 · Caminho completo ao duplicar no S3](BUILD.md#duplicações-em-lote-no-s3).** Em um lote de três arquivos, outra gravação criou a pasta `ＧＯＯＤ` enquanto o Mountly publicava a última cópia em `good`. O SDK encontrou as duas pastas e os seis arquivos originais e copiados com os bytes esperados. A compilação 255 registrou três confirmações sem perceber a ambiguidade para o Finder.

A compilação 256 volta a conferir o caminho depois de verificar os dois conteúdos e os metadados. As primeiras duas cópias ficaram confirmadas e a terceira exigiu revisão. Reabrir o histórico preservou o resultado sem nova tentativa. Para três arquivos em uma subpasta sem conflito, a conferência passou de 20 para 23 listagens. Não houve nova leitura de conteúdo.

### Compilação 255

**[M302 · Repouso depois de um lote](BUILD.md#cancelamento-durante-um-lote).** O macOS consultou o ícone do volume depois da interrupção de um lote em uma subpasta. No MinIO, reproduzir o pedido elevou o total de listagens de 16 para 17 na compilação 254. Na 255, o total permaneceu em 16. O Mountly libera as listas e guarda apenas quais dos seis nomes de metadados estavam ausentes na raiz, pelo prazo original da listagem. A atualização manual, uma nova sessão e alterações na raiz descartam essa informação.

Na duplicação S3, na renomeação WebDAV e na duplicação WebDAV, em português e inglês, as seis leituras de um arquivo vizinho pelo volume levaram de 18 a 45 ms em loopback, enquanto o servidor segurava a resposta da gravação. Nos 1.250 ms seguintes à interrupção, o ensaio consultou o ícone e observou zero pedidos adicionais e zero reservas ativas.

**[M301 · Concorrência na conclusão multipartes](BUILD.md#concorrência-na-conclusão-multipartes).** Dez cenários em cada um dos dois servidores, MinIO e RustFS, cobrem conflito na última etapa, perda de resposta e substituição logo após o envio. O segundo cliente em Alpine conferiu as versões separadamente. Nenhum envio parcial ficou aberto.

### Compilação 254

**[M300 · Mover e apagar no S3](BUILD.md#mover-e-apagar-no-s3).** No MinIO sem versionamento, uma alteração do destino durante a remoção da origem deixou a compilação 249 sem os 24.000 bytes originais e com uma resposta de sucesso. Separadamente, no MinIO de 15 de outubro de 2025, o SDK recebeu seis respostas 204 ao apagar com um ETag antigo. Sem versionamento, as três edições mais recentes se perderam. Com versionamento, os três marcadores ocultaram as edições. No mesmo ensaio, o servidor recusou quatro gravações com ETag antigo, inclusive as multipartes.

A compilação 254 guarda a origem durante a conferência, protege a cópia em disco antes de apagar e só a libera quando confirma a remoção e a nova leitura do destino. Em serviços com endpoint personalizado, exige versionamento ativo e acesso à versão por identificador. Confere os identificadores ao redor do marcador de exclusão para detectar gravações concorrentes, mesmo se o servidor ignorar a condição. Se houver dúvida, [salve as versões para conferir](RECOVERY.md#movimentação-interrompida-no-s3). O Mountly não ativa o versionamento nem remove marcadores automaticamente.

O cliente Alpine com RustFS manteve a edição concorrente visível e o servidor respondeu 412. No MinIO, a movimentação recebeu 409 do Mountly e as duas versões puderam ser lidas separadamente pelo SDK. Em uma renomeação dentro de uma subpasta, conferir os dois nomes na mesma resposta reduziu as listagens de dez para sete. A origem foi lida uma vez e o destino duas. A reserva insuficiente em APFS e HFS+ interrompeu a operação com 507 antes de qualquer escrita no bucket. O ensaio de repouso manteve o volume de rede disponível, sem novas requisições depois da movimentação ou da recusa.

Ao trocar um byte da cópia local sem mudar o tamanho, o Mountly recusou enviar o DELETE, deixou os dois objetos no servidor e sinalizou a divergência ao salvar a cópia para inspeção. O MinIO preservou arquivos vazios com identificador de versão, mas deixou o marcador de pasta como `null`. O Mountly recusou apagar esse marcador. O Moto exercitou a exclusão de um marcador com versão.

A bateria de protocolos executa o teste XPC dos indicadores do Finder em um processo separado. O agente remoto da compilação 253 recebeu a primeira chamada, mas perdeu o prazo na volta. A bateria mede 16 trocas e conserva os cinco segundos para a resposta. No Mac de teste, passaram também 32 trocas com uma espera inicial de 6,2 segundos antes do primeiro envio.

### Compilação 253

**[M299 · Retomar renomeações no WebDAV](BUILD.md#renomeações-webdav-em-lote).** O histórico abre uma nova prévia só com os itens sem tentativa. As versões e os resumos de conteúdo precisam coincidir com a revisão inicial. O usuário confere os nomes e aprova o lote seguinte. O original de uma renomeação incerta continua disponível no lote anterior.

Em 31 de dezembro, passaram 852 testes Swift. Dois processos aprovaram a mesma continuação, um sob o Thread Sanitizer. O servidor recebeu apenas um MOVE para o terceiro item. Em outro processo, a versão do MountCore da compilação 249 leu o registro atualizado e exportou o original do segundo item sem diferença de conteúdo. As telas em português e inglês mantiveram as três operações separadas e o volume respondeu durante a gravação.

### Compilação 252

**[M298 · Duplicar arquivos no WebDAV](BUILD.md#duplicações-em-lote-no-webdav).** A tela de arquivos permite criar até 256 cópias com novos nomes na mesma pasta. Antes da confirmação, mostra os nomes propostos e estima as leituras. Cada cópia exige uma nova conferência do original, criação condicional e leitura independente dos dois conteúdos. O histórico de duplicações fica separado das renomeações e só permite retomar itens sem tentativa, após nova aprovação.

Em 31 de dezembro, passaram 851 testes Swift. Com um cliente Alpine e depois com um processo local sob o Thread Sanitizer, cada rodada cobriu 13 cenários e registrou 23 pedidos COPY. O servidor manteve as gravações do outro cliente. Com a primeira resposta retida, a leitura de outro arquivo de 128 KiB pelo volume montado levou 40,6 e 41,7 ms. Após a interrupção, o teste não encontrou reserva ativa nem outro pedido em 1,25 s. O resultado vale para o WsgiDAV do laboratório. Em outros serviços, a proteção depende do cumprimento das condições de escrita.

### Compilação 251

**[M297 · Seleção e histórico com o Swift ocupado](BUILD.md#leituras-da-janela-de-cópia-com-o-swift-ocupado).** Com um único trabalhador cooperativo ocupado por dois segundos, a compilação 250 aguardava a liberação até para abrir um documento de sete bytes. O mesmo ocorreu ao escolher e reler o JSON do Google Drive e ao contar, listar, abrir ou conferir as tentativas locais. A janela agora encaminha essas leituras à fila de arquivos antes da primeira suspensão. A tarefa conserva a possibilidade de cancelamento.

Em 11 processos separados, as 88 medições terminaram enquanto o trabalhador continuava ocupado. A seleção levou de 2,29 a 3,02 ms. A mediana de abertura do registro e conferência da conta foi 0,78 ms. Em outro teste, a comparação local de 1 GiB recém-gravado levou 452 ms. A memória física atribuída ao processo subiu 896 KiB e o pico de RSS cresceu 1.104 KiB. O teste usa um arquivo local e pode aproveitar o cache do sistema. A suíte Swift passou com 849 testes.

### Compilação 250

**[M296 · Arrastar um arquivo para a nuvem](BUILD.md#arraste-de-um-arquivo-para-a-nuvem).** As janelas de cópia do Dropbox, OneDrive e Google Drive aceitam um documento do Finder para revisão. Escolher ou arrastar usa a mesma leitura local, com a materialização de arquivos sob demanda desativada durante a inspeção. Uma troca do item por outro do mesmo tamanho durante a abertura da pasta interrompe a seleção. O cliente do Google exige um JSON escolhido em separado, conferido novamente antes da autorização.

Passaram 848 testes Swift. As oito execuções de interface em português e inglês incluíram as três janelas e as subpastas do Dropbox. O receptor do AppKit recusou mover, selecionar parte de um grupo ou trocar a seleção em análise. Uma montagem simulada sobre a pasta do JSON impediu o acesso antes de abrir o navegador. O Thread Sanitizer não apontou disputas nos três serviços simulados. A conferência do gesto de ponta a ponta com provedores reais continua em aberto.

## RC23 · Substituída durante a validação

A corrida durante a remoção da origem no S3 impediu a publicação da RC23. A [compilação 254](#compilação-254) incorpora as alterações e amplia a conferência para a origem e o destino de uma movimentação.

### Compilação 249

**[M295 · Verificar o caminho após uma gravação](BUILD.md#caminho-completo-após-gravar-no-s3).** Na compilação 248, o servidor S3 simulado conseguiu quatro confirmações indevidas. A listagem omitiu uma pasta, apresentou um arquivo no lugar dela ou deixou de informar a versão de um arquivo comum ou vazio. Os dados enviados estavam corretos. A confirmação agora exige a presença de cada pasta no caminho. No S3, a releitura exige um ETag forte e não vazio. O teste passou nos quatro casos válidos e preservou os registros com os bytes originais nas 14 recusas.

O MinIO e o Moto registraram nove listagens para um envio três níveis abaixo da raiz. Antes eram doze no MinIO. Nesse mesmo caminho, o total de chamadas baixou de 14 para 11 na criação e de 18 para 15 na substituição. Na raiz, continuaram cinco e nove. No simulador com atraso de 40 ms por listagem, o envio a seis níveis passou de 21 para 15 consultas e de 998 ms para 727 ms em uma execução de cada versão. A economia depende da profundidade e da paginação.

A suíte Swift passou com 845 testes. Os 18 casos locais e a contagem de requisições passaram também com o Thread Sanitizer. As 24 trocas de grafia durante a conferência foram recusadas nos seis transportes. A rodada M17 com a semente 81173 registrou 2.000 operações, 836 versões, 215 exclusões e 16 arquivos finais. As 197 disputas preservaram as edições locais do cliente vencido. As 48 interrupções mantiveram os diários e as exportações, sem PUT repetido.

### Compilação 248

**[M294 · Enviar uma cópia à subpasta do Dropbox](BUILD.md#subpastas-do-dropbox).** A conexão direta consulta a identidade da pasta durante o envio explícito. A raiz mantém o fluxo anterior. O app pede confirmação em pastas compartilhadas, rejeita a substituição do destino entre a autorização e a publicação e guarda a identidade para comparações posteriores.

No serviço simulado, o Alpine moveu a pasta durante a publicação, criou outra no mesmo caminho e gravou um arquivo de mesmo nome. A cópia simples e a de 151 MiB usaram o ID original. Os dois arquivos do Alpine permaneceram intactos. Uma terceira substituição ocorreu após a leitura de confirmação. As três tentativas ficaram pendentes. Em outro processo, o Mountly rejeitou as três pastas substitutas. Quando as pastas originais voltaram ao mesmo caminho, um novo processo conferiu os bytes em leitura sem repetir a autorização de escrita. As telas em português e inglês cobriram a confirmação, o bloqueio do envio sem consentimento e a mudança de pasta. A suíte de 844 testes passou. As disputas na subpasta, os 18 casos de falha da sessão e a cópia simples passaram também com o Thread Sanitizer.

### Compilação 247

**[M293 · Enviar até 1 GiB ao Dropbox](BUILD.md#envio-de-cópia-ao-dropbox).** A ação da janela de cópia mantém o consentimento separado e a criação exclusiva na raiz. Acima de 150 MiB, envia partes de até 16 MiB, verifica a resposta de cada uma e reserva a publicação para uma última chamada. O disco no Finder permanece em leitura. A validação com uma conta real continua em M240.

A cópia de 1 GiB no serviço simulado usou 64 partes e a conferência releu todos os bytes. O aumento no pico de memória residente ficou entre 5,42 e 6,42 MiB nas duas medições. Com duas contas, dois arquivos distintos de 1 GiB e uma terceira operação cancelada na fila, o pico aumentou 10,58 MiB. A operação cancelada não iniciou uma sessão de envio. Nos 5 s seguintes, o processo Swift consumiu 263 µs de CPU e o servidor não recebeu novas requisições.

Passaram os 840 testes e as janelas em português e inglês. O laboratório de sessões cobriu 18 situações de falha. O cliente Alpine publicou antes da consulta final e durante a confirmação. Nos dois casos, seus bytes permaneceram intactos. Depois de encerrar o processo com um arquivo de 151 MiB já aceito, outro processo conferiu a cópia usando um registro de 631 bytes, reconheceu a alteração de um byte e recusou um registro adulterado sem tráfego. Houve uma única publicação.

## RC22 · Substituída durante a validação

A revisão da compilação 248 reproduziu confirmações indevidas no S3 com a mesma regra de validação de caminho usada na RC19 e na RC22. A RC23 combina a correção dessas confirmações com a proteção contra repetição de pedidos da compilação 246.

### Compilação 246

**[M292 · Resposta perdida ao reutilizar a conexão](BUILD.md#perda-de-resposta-em-uma-conexão-reutilizada).** Depois de receber uma alteração, o servidor HTTP local fechou a conexão antes de devolver a confirmação. Nas compilações 222 e 245, cada uma das cinco operações do S3 e das seis do WebDAV chegou duas vezes ao servidor. O cliente podia receber a recusa da segunda tentativa como se a primeira tivesse falhado. A contagem de chamadas no Swift, por si só, escondia a repetição interna do libcurl.

Com a correção, o servidor recebeu exatamente 11 alterações. As 11 interrupções chegaram ao cliente e a leitura independente encontrou o conteúdo do outro escritor. Seis envios seguintes usaram uma conexão saudável por protocolo. O ensaio passou também com o Thread Sanitizer e entrou na verificação de cada lançamento. A simulação usa HTTP/1.1 local e o transporte do Mountly. Não cobre repetições iniciadas por intermediários.

### Compilação 245

**[M291 · Pedidos contíguos fora de ordem](BUILD.md#pedidos-contíguos-fora-de-ordem).** A fila de oito pedidos do leitor de disco exigia três transferências para 16 MiB. Passou a usar duas em S3 e SFTP, sem espera adicional nem leitura de lacunas. O servidor SFTP confirmou as duas aberturas, nas posições 0 e 8 MiB. Passaram os 839 testes, a execução com o grupo cooperativo restrito e os testes de leitura com o Thread Sanitizer.

Em três cópias de 128 MiB por combinação no volume SFTP, as medianas sem atraso por abertura passaram de 33 para 29 aberturas, de 0,999 para 0,993 s e de 37,89 para 37,75 MiB de pico físico no processo. Com 75 ms por abertura, a mediana foi de 30 aberturas nas duas compilações e os tempos foram 3,27 e 3,20 s. As 12 cópias conferiram o conteúdo e ficaram em repouso em seguida. O ganho depende de quantos pedidos o macOS já colocou na fila.

### Compilação 244

**[M290 · Intervalos pequenos no SFTP](BUILD.md#intervalos-pequenos-no-sftp).** Nos 16 pedidos de até 32 KiB, os bytes lidos a mais na origem caíram de 434.755 para 29.236, redução de 93%. Uma leitura de 16 KiB no meio do arquivo deixou de trazer 60.000 bytes extras. Os 18 pedidos, inclusive os dois maiores, entregaram os bytes corretos. Os sete ensaios de interrupção e resposta parcial passaram também com o Thread Sanitizer.

Em três cópias por configuração de 128 MiB pelo disco local, a mediana dos bytes extras caiu de 1.003.616 para 788.304 sem atraso e para 818.304 com atraso de 15 ou 75 ms por abertura. Os tempos variaram nas duas direções. Sem atraso, as medianas foram 0,924 e 0,938 s. Com 15 ms, 2,351 e 1,572 s. Com 75 ms, 3,449 e 3,841 s. As 18 cópias conferiram o conteúdo e passaram pelo período de repouso. Outras compilações estavam em andamento.

Para separar o efeito do tamanho do buffer do número de aberturas, outro ensaio adicionou metade do atraso em cada sentido da conexão local. Com três repetições de 17 tamanhos de leitura na faixa do ajuste, as medianas por tamanho tiveram valor central de 118,7 e 118,2 ms com 25 ms de ida e volta, e 319,0 e 319,4 ms com 75 ms. Os resultados demonstram a redução dos bytes extras. A duração de uma cópia inteira depende também de como o macOS agrupa os pedidos.

### Compilação 243

**[M289 · Comparar uma tentativa com um arquivo local](BUILD.md#comparar-uma-tentativa-com-um-arquivo-local).** Em **Ajustes → Avançado → Dados locais → Registros neste Mac… → Nuvem**, a ação **Comparar…** reconhece arquivos renomeados e distingue alterações do mesmo tamanho. A conferência verifica a identidade do arquivo, da pasta e do registro. Ela independe de credenciais e não confirma uma publicação remota.

Na execução isolada com um arquivo local de 1 GiB, a comparação levou 0,457 s. O pico de memória residente do processo aumentou 1,11 MiB e a memória física ao final, 0,84 MiB. O intervalo exclui a criação do arquivo de teste. Passaram os 838 testes e os seis ensaios de interface com contas simuladas em português e inglês. Os testes cobrem cancelamento, alteração do registro durante a leitura, nomes ambíguos e reescrita do arquivo.

Nos discos descartáveis S3 e SFTP montados como locais, uma tentativa de selecionar o próprio volume para comparar não gerou requisições nem tráfego. Depois de uma leitura normal de 64 MiB por volume e 35 s de espera, não houve conexão aberta, requisição, tráfego ou leitura e gravação de disco durante os 8,3 s observados em cada serviço. O consumo de CPU foi de 0,0043% no S3 e 0,0042% no SFTP. Os servidores rodaram no próprio Mac.

### Compilação 242

**[M288 · Localizar registros sem a montagem](RECOVERY.md#localizar-registros-depois-de-mudar-ou-excluir-a-conexão).** Os ajustes reúnem tentativas do Dropbox, Google Drive e OneDrive, envios e duplicações no S3 e renomeações no WebDAV. A lista mostra o código da pasta mesmo depois de remover a conexão. O aviso de remoção indica onde procurar. A consulta remota continua exigindo a conexão original.

Passaram 832 testes. A consulta local reconheceu perfis removidos sem autorizar contas. Os testes trocaram pastas e registros depois da listagem e verificaram que o Mountly recusou a seleção antiga. A interface mostrou quatro pastas ou cinco registros por página. Em português e inglês, os testes de expansão dos limites da conexão cobriram dez tipos de conexão e três tamanhos de janela por idioma. A barra de rolagem mudou de visibilidade no máximo uma vez por clique.

### Compilação 241

**[M287 · Interromper as cópias ao mudar de sessão](BUILD.md#troca-de-sessão-durante-uma-cópia).** O teste reproduziu um trabalho que ficava agendado depois do encerramento da sessão de rede. O aviso de suspensão, retorno ou troca de rede agora interrompe os trabalhos remotos das janelas. A seleção de arquivo, a abertura e a remoção de registros locais continuam disponíveis. A janela descarta a permissão anterior e mantém a referência de um envio com resultado incerto.

Passaram os 831 testes e os seis cenários de interface com contas simuladas em português e inglês. Nos três serviços uma interrupção durante a leitura de volta preservou uma referência e o documento local. Nenhum segundo envio ocorreu após dois avisos de mudança. Para o Dropbox, o teste também interrompeu a autorização no navegador, a consulta anterior ao envio e a confirmação de uma gravação já aceita. A suspensão física e a troca de Wi-Fi em campo continuam em M11.

### Compilação 240

**[M286 · Servidores FTP e política de substituição](BUILD.md#políticas-de-substituição-em-ftp-e-ftps).** Dois clientes gravaram no mesmo nome depois da última listagem do Mac. No ProFTPD 1.3.9g do Alpine, com `AllowOverwrite off`, os seis casos de criação e atualização em FTP, FTPS explícito e FTPS implícito preservaram a gravação confirmada pelo Linux. O Mac exportou a edição recusada e conferiu o original anterior. Com `AllowOverwrite on`, os seis casos substituíram os bytes do outro cliente. O servidor FTP do rclone 1.76.1 também substituiu o conteúdo nas duas disputas. Mantenha a [restrição a um único escritor](../README.md#escrita-em-ftp-e-ftps).

O teste de disco local manteve as duas versões após a remoção dos servidores nos três modos do ProFTPD e no FTP do rclone. O conflito desse ensaio ocorre antes da revisão final. Repetimos as doze disputas tardias com as proteções dos servidores de referência e os 831 testes da suíte Swift.

O rclone em FTPS implícito aceitou o login e recusou a preparação do canal de dados. O Mountly informou a recusa em uma única tentativa, sem aceitar uma listagem vazia. A mensagem anterior era “Requested SSL level failed”. A nova versão separa essa situação de erro de negociação, certificado ou conta. Em ambos os modos FTPS, os certificados sem confiança foram recusados antes do login.

## RC21 · Substituída durante a validação

A compilação 239 passou na bateria de lançamento local, incluindo 80 encerramentos forçados, 2.000 operações e a preservação de 197 edições concorrentes. A decisão foi incorporar as mudanças na RC22 junto com a [correção para perda da resposta HTTP](#compilação-246). A RC21 não foi publicada.

### Compilação 239

**[M285 · Ejeção durante uma cópia na nuvem](BUILD.md#ejeção-durante-uma-cópia-na-nuvem).** Antes da correção, o teste com duas janelas aceitou a ejeção de um volume com uma operação em andamento. Agora o Mountly recusa esse pedido até que o trabalho termine ou o usuário o cancele. Uma janela da mesma conexão também recusa novos trabalhos desde a primeira verificação da ejeção. Quando o macOS informa que a montagem acabou e o app confirma a ausência, a janela cancela a operação e preserva o resultado. Uma notificação antiga não encerra uma nova montagem no mesmo caminho.

Passaram 830 testes e os seis cenários de interface dos três provedores em português e em inglês. No Dropbox simulado, uma ejeção depois do consentimento e antes da confirmação impediu o envio. A queda após o servidor aceitar os bytes deixou uma única cópia, o original intacto e uma referência local. A consulta à tabela de volumes foi real. A notificação de ejeção e os pontos de montagem foram simulados.

### Compilação 238

**[M282 · Progresso por etapa](../README.md#copiar-com-várias-contas).** As três janelas distinguem a fila, o envio e a conferência da cópia. O Dropbox passou a medir a transmissão e a leitura de volta separadamente, com até dez atualizações por segundo além das mudanças de etapa. A versão ainda precisa ser confirmada quando a leitura termina. Arquivos vazios passam por essa confirmação sem porcentagem.

Passaram 830 testes, 48 testes selecionados com Thread Sanitizer e as janelas de três serviços em português e inglês. Em pares de 128 MiB nos simuladores locais, o aumento de memória residente foi de 7,69 a 9,84 MiB. Os oito segundos seguintes consumiram entre 139 e 149 µs de CPU por processo, sem tráfego. A medição cobre o cliente de teste e os servidores locais, sem credenciais reais.

### Compilação 237

**[M284 · Transferência curta com resposta de sucesso](BUILD.md#requisições-para-conferir-gravações-grandes).** O transporte confere a quantidade transmitida com a prevista no descritor aberto ou no intervalo da parte. Uma resposta positiva com envio incompleto interrompe a operação antes da próxima parte, da verificação ou da renomeação. Permanecem as verificações independentes de conteúdo e versão.

No teste de transporte anterior, o WebDAV aceitou o retorno de sucesso com 393.216 bytes de 8.388.625 enviados. No S3, o mesmo aconteceu com um arquivo, uma parte e o POST de conclusão simulado. O teste não exercitava a publicação completa. Com a correção, o transporte recusou os quatro retornos, preservou os dois erros de conflito 412 e aceitou os arquivos de zero bytes em seguida. Cada chamada chegou ao servidor uma vez. As rodadas com 8 KiB e 12 MiB mais 131 bytes passaram também no FTP, FTPS explícito e implícito, SFTP, S3 e WebDAV. Passaram 830 testes Swift.

### Compilação 236

**[M283 · Resposta antecipada no Dropbox](BUILD.md#envio-de-cópia-ao-dropbox).** O servidor de teste recebeu 547.750 dos 5.242.897 bytes esperados e respondeu HTTP 200 com os dados de uma cópia idêntica publicada por outro cliente. Antes da correção, o Mountly atribuiu a criação a este Mac. A leitura posterior confirmou o conteúdo, mas não poderia identificar o autor.

Agora a confirmação de criação exige também a contagem completa de bytes enviados. Em quatro repetições, com 547.750 a 1.244.746 bytes recebidos pelo servidor, o resultado foi **Conteúdo igual, envio sem confirmação**. Repetimos com limite de 4 MiB/s e cliente Alpine. O serviço recebeu uma única requisição de envio e a conferência leu a versão identificada. Os envios normais de zero bytes e de 150 MiB continuaram a passar.

### Compilação 235

**[M281 · Cancelar uma chamada em andamento](BUILD.md#cancelamento-de-uma-chamada-em-espera).** No Dropbox simulado, a espera após cancelar a tarefa variava de 925 a 933 ms. Cancelar diretamente a autorização deixou a conexão aberta até o servidor encerrar a chamada quatro segundos depois. O cliente mostrou um erro de rede.

O cancelamento agora acorda apenas o canal da operação em espera. Autorizações no Dropbox e no OneDrive usam uma fila separada das transferências e podem avançar em duas conexões diferentes ao mesmo tempo. A fila libera a vaga quando a operação termina, inclusive em caso de erro.

Na rodada com o cliente Alpine, os seis cancelamentos do Dropbox levaram de 0,21 a 0,57 ms. Os três anteriores ao envio deixaram zero registros. Em cada uma das três interrupções após a criação remota, sobrou uma referência para conferir. O segundo login do mesmo perfil foi cancelado antes de transmitir o código. Outra conexão concluiu a autorização antes de o primeiro login terminar nos dois serviços. Esses casos passaram também com Thread Sanitizer.

### Compilação 234

**[M278 · Cópias entre contas independentes](BUILD.md#duas-contas-do-mesmo-serviço).** Cada serviço aceita dois envios ou conferências em conexões diferentes. Uma conexão tem uma operação ativa por vez. O acesso ao Finder continua separado. O mesmo controle de fila usado na recuperação permite cancelar operações em espera sem criar uma cópia temporária ou iniciar o envio.

Antes da mudança, na simulação do Google Drive, o segundo envio não chegou ao servidor em seis segundos. Na nova execução, com o primeiro arquivo de 128 MiB já aceito pelo servidor e sem resposta, o de 1 byte terminou em 39 ms no Google Drive, 32 ms no OneDrive e 36 ms no Dropbox. Cancelar o terceiro envio de outra tarefa levou menos de 1 ms nos três casos. Nenhuma consulta de destino ou transferência foi iniciada para ele.

Com dois arquivos de 128 MiB, incluindo a releitura dos dois, os resultados no Mac foram os seguintes. A vazão usa apenas os bytes dos arquivos enviados. O servidor roda no mesmo Mac. Em repouso, não houve novas requisições.

| Serviço simulado | Aumento do pico residente | Tempo total | Vazão útil | CPU nos 8 s seguintes |
|---|---:|---:|---:|---:|
| Google Drive | 7,62 MiB | 294 ms | 872 MiB/s | 0,27 ms |
| OneDrive | 7,91 MiB | 238 ms | 1.075 MiB/s | 0,34 ms |
| Dropbox | 9,39 MiB | 472 ms | 542 MiB/s | 0,25 ms |

Na rodada com dois arquivos de 1 GiB, o pico aumentou 7,55 MiB no Google Drive e 8,28 MiB no OneDrive. Com dois de 150 MiB no Dropbox, aumentou 9,16 MiB. Passaram 829 testes Swift, a verificação com Thread Sanitizer, as nove disputas com o cliente Alpine e a recuperação dos três serviços após encerrar o processo durante a confirmação.

### Compilação 233

**[M277 · Tentativas anteriores no Dropbox](RECOVERY.md#conferir-um-envio-incerto-no-dropbox).** As três janelas de cópia agora compartilham o controle de operação, cancelamento e fechamento. O Dropbox usa a permissão de leitura do volume para conferir o conteúdo mesmo depois de encerrar o aplicativo.

Passaram 828 testes Swift. A validação das três janelas em português e inglês usou arquivos locais de teste e serviços simulados. No Dropbox, um novo controlador de janela leu o registro, protegeu o original já editado e conferiu os bytes sem novo consentimento de escrita. O teste cancelou outra consulta, verificou a remoção do resultado anterior e simulou a retirada de um único registro. O servidor observou uma autorização de escrita, um envio e duas leituras manuais de conferência.

### Compilação 232

**[M279 · Leitura do Finder durante a entrega do último bloco](BUILD.md#memória-durante-a-cópia-de-rede).** Na reprodução com um arquivo de 8 MiB mais 113 bytes, o pedido de 32 KiB chegou 0,347 ms antes do fim da resposta completa. Quando a consulta dos metadados terminou, 0,199 ms depois do fim da resposta, o Mountly já havia liberado o temporário. A ponte agora identifica um pedido já em andamento mesmo se o envio terminar antes da análise dos cabeçalhos ou da consulta dos metadados. O limite continua em uma continuação por até 8 ms.

Com uma pausa de diagnóstico depois de 2 MiB enviados, a compilação anterior fez cinco consultas adicionais em 12 cópias. Na primeira correção, os mesmos 12 atrasos passaram. Em intervalos mais finos, o teste isolou também a chegada anterior ao processamento dos cabeçalhos. Com a correção da chegada, 23 de 24 cópias com pausa adicional usaram um GET. No caso restante, a conexão chegou 1,45 ms depois do fim da entrega, sem intervalo anterior para identificar uma continuação. O teste estrito apontou o GET adicional. A comparação independente de todos os bytes passou também nesse caso. Sem a pausa de diagnóstico, os ensaios de salto e leitura paralela usaram um GET. Os 10 testes Swift de leitura nativa passaram.

A rodada com o Thread Sanitizer incluiu 19 testes Swift, o salto e a leitura paralela no volume montado. Não houve alerta de corrida. Com 64 MiB mais 113 bytes e consulta de metadados a cada segundo, o processo teve crescimento de 2,64 MiB no pico residente. Nos oito segundos após copiar, o processo consumiu 2,03 ms de CPU sem pedidos à origem.

### Compilação 231

**[M277 e M280 · Conferência do Dropbox em outro processo](BUILD.md#interrupção-depois-do-último-trecho).** O cliente grava uma referência antes do único pedido de criação. Ela guarda o resumo de conteúdo do Dropbox, o nome e o tamanho. A recuperação exige a conexão, a conta e o aplicativo originais. A permissão de leitura permite conferir o conteúdo sem outra autorização de escrita. Uma resposta 401 truncada, 403 com codificação inesperada ou 429 com intervalo inválido depois da gravação não descarta a referência se a conferência for inconclusiva.

Com o servidor simulado, o processo saiu depois de enviar 5 MiB mais 17 bytes. A referência ocupou 627 bytes além do controle e dos metadados locais. Dois processos novos reconheceram o arquivo original e a alteração concorrente. O ensaio fez um único envio. Imagens APFS e HFS+ sem espaço bloquearam a publicação. O cliente Alpine venceu as disputas com conteúdo diferente e idêntico. A cópia de 150 MiB em loopback aumentou o pico residente em 6,08 MiB. Os 825 testes Swift da primeira rodada passaram.

### Compilação 230

**[M275 · Tentativas anteriores](../README.md#conferir-uma-tentativa-depois-de-reiniciar).** Ao abrir a janela de cópia no Google Drive ou OneDrive, o contador consulta uma vez os nomes das pastas de registro. A lista mostra a data e distingue registros do mesmo horário. Só a abertura do registro lê o nome de destino. A conferência exige o mesmo aplicativo e outra autorização. A remoção pede confirmação e move só o registro escolhido para o Lixo.

Os 824 testes Swift passaram. Os [ensaios da interface](BUILD.md#interrupção-depois-do-último-trecho) cobriram os dois idiomas, outra montagem, outra janela, troca de cliente, original editado, seis registros em duas páginas, conteúdo incompleto, clique duplo e cancelamento. Nos dois serviços simulados, a conferência após reabrir fez uma leitura, sem novo envio. O cancelamento da consulta seguinte retirou a confirmação anterior. A remoção usou uma pasta de teste.

### Compilação 229

**[M274 e M276 · Conferência em outro processo](BUILD.md#interrupção-depois-do-último-trecho).** O Mountly guarda uma referência local antes do envio final ao Google Drive ou OneDrive. O êxito após releitura libera um registro intacto. Uma resposta incerta preserva a referência. Cada conferência usa outra autorização e não dá acesso à publicação. A [compilação 230](#compilação-230) expõe essas referências na janela de cópia.

No laboratório, o cliente saiu depois que o servidor aceitou os últimos 113 bytes de um arquivo de 5 MiB mais 113 bytes. Com o original local alterado, clientes novos distinguiram o conteúdo igual do diferente sem repetir a publicação. A troca de um byte do registro bloqueou a leitura antes de qualquer pedido de rede. Os arquivos de referência tinham 649 bytes para o Drive e 684 para o OneDrive, além do arquivo de controle e dos metadados do sistema. Imagens APFS e HFS+ de 48 MiB sem espaço impediram as duas gravações finais. Os testes usaram serviços simulados.

## RC20 · Substituída durante a validação

A compilação 228 não foi publicada. Uma cópia de 8.388.721 bytes no volume de rede passou na comparação independente, mas um salto para 6 MiB durante o teste de leitura pediu 32 KiB adicionais ao WebDAV. As funcionalidades da RC20 passam à RC21, com nova validação da leitura nativa.

### Compilação 228

**[M272 · Janelas por conexão](../README.md#copiar-com-várias-contas).** O menu e os detalhes do volume abrem uma janela para cada conexão. Voltar à mesma montagem preserva a escolha. A troca de conta, de revisão do perfil ou de montagem bloqueia o uso de uma seleção anterior. O Dropbox passa a conferir também o titular, o endereço e o aplicativo da conta montada. A lista de ações disponíveis é calculada na montagem. A conta continua sendo verificada antes de cada operação.

Os 819 testes Swift passaram. Em cada serviço e idioma, duas janelas mantiveram arquivos distintos e o fechamento da primeira durante a leitura da segunda manteve a proteção contra saída. Uma notificação antiga de fechamento não removeu a nova janela. Os laboratórios com um segundo cliente no Alpine passaram para Dropbox, Google Drive e OneDrive, sem repetir um envio após perder a resposta. As contas eram simuladas.

### Compilação 227

**[M273 · Troca de cliente do Google Drive](../README.md#enviar-uma-cópia-ao-google-drive).** Ao escolher outro JSON, a janela descarta o cliente anterior antes de abrir o arquivo. Um documento inválido ou trocado bloqueia a autorização. O ID e a assinatura do conteúdo de um envio incerto continuam disponíveis para conferência. Cancelar a escolha no seletor do Mac preserva a configuração anterior.

A leitura da origem reconhece também o JSON válido de outro cliente de computador no formato aceito pelo Mountly, mesmo com outro nome. Essa proteção usa a mesma leitura do cálculo do SHA-256, analisa apenas arquivos de até 64 KiB e descarta os dados após a seleção. A validação cobriu um JSON comum, dois clientes diferentes e um arquivo alterado antes da conferência. A interface passou nos dois idiomas com contas simuladas.

### Reserva de memória durante a entrega ao Finder

**M271.** Uma execução no GitHub ainda encontrou 2 MiB reservados depois da espera do teste. A liberação de `DispatchData` pode ocorrer em outra fila. Não reproduzimos retenção permanente no Mac. O teste agora pede os 8 MiB do limite para a próxima leitura e compara todos os bytes. Duas respostas também dividem uma reserva enquanto outro volume usa o espaço restante. Se uma resposta mantiver parte do limite presa, a próxima leitura não consegue terminar e o teste falha.

Os dois cenários passaram com o agendamento estrito do libdispatch e junto aos 805 testes da rodada de rede. Sob carga local, a conferência levou até 4,86 s. Essa mudança afeta somente a validação, sem alterar o limite de memória nem o código do aplicativo.

### Compilação 226

**[M269 · Cópia no Google Drive](../README.md#enviar-uma-cópia-ao-google-drive).** A janela exibe a conta, sugere um nome distinto e mostra o ID antes do envio. O cliente OAuth é escolhido em um arquivo local. O Mountly detecta se o JSON foi trocado e bloqueia a seleção do mesmo conteúdo para envio, inclusive com outro nome. Se a resposta final não chegar, é possível [conferir a tentativa sem repetir o envio](RECOVERY.md#conferir-um-envio-incerto-no-google-drive).

Os 816 testes Swift e os laboratórios de Google Drive e OneDrive com um segundo cliente no Alpine passaram. As janelas dos dois serviços foram testadas em português e inglês com limitação de banda. As ações repetidas não causaram envios adicionais. A troca da conexão antes da confirmação impediu o envio. As janelas compartilham a seleção de arquivos, o cancelamento e os indicadores de progresso. Os testes usaram contas simuladas.

### Compilação 225

**[M268 · Cópias por ID em Meu Drive](BUILD.md#cópia-por-id-em-meu-drive).** Cada autorização permite reservar um identificador e aprovar um envio. A sessão de conferência de uma tentativa fica restrita a esse ID, à conexão, à conta e ao cliente OAuth originais. A releitura compara a versão, a revisão, a pasta, a identidade e os bytes. O volume do Finder continua em leitura.

Os 815 testes Swift passaram. O Thread Sanitizer também passou pelos 13 testes selecionados e pelo laboratório de transferência. O Mac pediu 62 reservas simuladas e fez 39 pedidos finais, sem repetição. O Alpine reservou outros IDs e releu os arquivos homônimos. Ao alterar o arquivo do Mac durante a conferência, o segundo cliente impediu uma confirmação indevida. Uma edição local entre blocos impediu o pedido final. A troca do original depois do último bloco deixou a confirmação pendente e preservou o arquivo novo. A simulação de 1 GiB verificou 16.384 blocos, com 104 envios e aumento de 5,11 MiB no pico de memória residente.

No laboratório de versões S3, dois processos executaram 2.000 operações. As 197 edições que perderam a disputa foram recuperadas intactas. Nenhuma das 48 interrupções provocou repetição do envio.

### Compilação 224

**Transporte para cópias em partes.** O núcleo compartilha o envio de blocos, a releitura por fluxo, o progresso e o controle de banda. Cada serviço define seus próprios endereços, respostas e permissões. A conexão é reutilizada apenas nas consultas de metadados da mesma operação. Nem o acesso da conta nem o endereço da sessão são gravados no disco.

Os 809 testes Swift e as duas línguas da interface passaram. As 49 sessões do OneDrive mantiveram 20 pedidos finais sem repetição. A simulação de 1 GiB conferiu o conteúdo com 104 partes e três conexões de consulta ao Graph. O aumento do máximo de memória residente foi de 5,59 MiB.

### Compilação 223

**[M267 · Autorização de cópia no Google Drive](BUILD.md#autorização-de-cópia-no-google-drive).** O núcleo confere a conta do volume e aceita uma única operação com `drive.file`. A porta local fecha ao terminar, cancelar ou expirar a autorização. O cliente usa o JSON escolhido pelo usuário para essa operação. O volume continua somente leitura. O envio e a janela fazem parte das próximas etapas.

Os 809 testes Swift passaram. O Thread Sanitizer não apontou corridas nos sete testes selecionados de autorização e progresso. Entre 16 chamadas concorrentes, só uma obteve acesso. O servidor local aceitou um único retorno válido de dois simultâneos. Nenhuma conta real foi usada.

## RC19 · Publicada em 31 de dezembro de 2026

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.19). A revisão `68c493d` passou na validação local de 59 minutos e no GitHub Actions. A rodada incluiu 803 testes Swift iniciais, 80 interrupções de gravação, 2.000 operações em processos separados e os fluxos de interface em português e inglês. As 197 disputas preservaram a edição que perdeu a corrida. Em 48 interrupções combinadas, não houve repetição de PUT. O NFS voltou à rede e o servidor conferiu os 8.388.921 bytes. Ficaram de fora os ensaios opcionais de SMB local e da expansão de 128 GiB, que requer 257 GiB livres.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Em 30 minutos de repouso, a RC19 acumulou 0,212 s de CPU, média de 0,0118% de um núcleo. A memória física terminou em 19,58 MiB, com pico de 22,20 MiB desde o início do processo. O conjunto residente terminou em 62,70 MiB. Houve 31 ativações por interrupção, sem leitura ou gravação de disco nos contadores do processo. A observação não inclui processos auxiliares do macOS.

### Compilação 222

**[M266 · Conferência depois de um envio incerto](RECOVERY.md#conferir-um-envio-incerto-no-onedrive).** A janela pode pedir nova autorização e conferir o destino com o resumo dos bytes da tentativa. A conta, a unidade, o aplicativo e a pasta precisam coincidir. O cliente não consulta a rota que cria a pasta nem aceita envio com esse acesso. Uma conferência bem-sucedida reconhece o conteúdo sem atribuir a criação ao Mac.

Os 803 testes Swift e as janelas em português e inglês passaram. O laboratório substituiu o arquivo local por outro do mesmo tamanho. A conferência continuou vinculada aos bytes preparados para o envio e preservou a edição mais recente. Também recusou troca do registro do aplicativo, remoção e troca de pasta, uso da autorização para gravar e repetição da consulta. As 49 sessões simuladas incluíram um cliente independente no Alpine e 20 pedidos finais de gravação, sem reenvio. O teste de 1 GiB releu todos os blocos com aumento de 5,52 MiB no máximo de memória residente.

### Compilação 221

**M265 · Progresso no OneDrive.** A janela mostra o percentual do envio e da releitura separadamente. A espera pela resposta e a conferência da revisão aparecem como etapas próprias. Os avisos de progresso usam as chamadas do transporte, com intervalo mínimo de 100 ms dentro de cada etapa. Ocioso, o indicador não mantém nenhum temporizador. Uma transferência em rajadas podia ficar em 0% até o último bloco. Agora o transporte pode exibir o último valor durante a pausa, sem somar os mesmos bytes duas vezes.

Os 803 testes Swift passaram. Com limite de 1,5 MiB/s, a interface em português e inglês exibiu o avanço antes de concluir uma parte, durante a conferência e em **Só conferir**. O cancelamento no meio da leitura fechou a conexão e limpou o progresso. Em uma cópia de 1 GiB, o laboratório conferiu todos os blocos com 104 pedidos de envio e aumento de 5,63 MiB na memória residente máxima.

### Compilação 220

**[M264 · Custo de uma cópia no OneDrive](BUILD.md#tamanho-das-partes-e-custo-da-conferência-no-onedrive).** O Mountly reaproveita o canal de consultas durante uma operação e aumenta as partes após duas confirmações rápidas. Cada gravação ainda parte de uma conexão nova. O canal de consultas fecha ao terminar.

| Arquivo | Conexões antes → depois | Pedidos de envio antes → depois | Tempo antes → depois |
|---|---:|---:|---:|
| 5 MiB | 15 → 7 | 1 → 1 | 241 → 125 ms |
| 64 MiB | 27 → 14 | 13 → 8 | 525 → 332 ms |

Medianas de três execuções em modo de depuração com 10 ms de atraso artificial por nova conexão. Em uma transferência de 1 GiB sem atraso artificial, os pedidos de envio caíram de 205 para 104. O máximo de memória residente do processo Swift subiu 5,56 MiB durante a cópia otimizada. O servidor local conferiu a posição e os bytes de todos os 16.384 blocos de 64 KiB. O cliente releu o arquivo inteiro.

Os 802 testes Swift, as janelas nas duas línguas e as 42 sessões simuladas passaram, incluindo um servidor que fecha a conexão a cada resposta. Nenhum dos 20 pedidos finais de gravação foi repetido. No ensaio de 2.000 operações com dois processos, as 197 edições em conflito permaneceram recuperáveis e as 48 interrupções não geraram envios duplicados.

### Compilação 219

**[M262 · Enviar ou conferir uma cópia no OneDrive](../README.md#enviar-uma-cópia-ao-onedrive).** A ação está no menu da conexão e nos detalhes do volume. Ela mostra o endereço da conta antes da autorização e o destino para revisão antes de enviar. O usuário pode guardar o ID público do aplicativo por conexão. O Mountly descarta o acesso de escrita após a operação e mantém o volume em leitura.

O laboratório simulou o navegador, conferiu o perfil antes de transferir e distinguiu uma criação confirmada de conteúdo idêntico sem comprovante. As janelas em português e inglês passaram pelos casos de conflito, interrupção e autorização de uso único. Os 800 testes Swift e as 41 sessões simuladas com o segundo cliente no Alpine passaram. A validação em contas reais continua em aberto no M263.

### Compilação 218

**[M261 · Cópia em uma pasta do aplicativo no OneDrive](BUILD.md#cópia-na-pasta-do-aplicativo-no-onedrive).** O motor experimental passou por 41 sessões simuladas, com 19 pedidos finais e nenhum reenvio. O cliente independente no Alpine publicou primeiro com bytes iguais e diferentes, e substituiu o conteúdo durante uma releitura. As três versões do outro cliente foram preservadas. O teste também enviou 1 byte, 5 MiB e 15 MiB mais 7 bytes. Um segundo processo distinguiu conteúdo idêntico, diferente e ausente. Quatro cancelamentos com a resposta retida levaram menos de 1 ms cada no laboratório local. A compatibilidade com contas reais continua em aberto.

Os 800 testes Swift passaram. As janelas de cópia do Dropbox em português e inglês e os cenários com o segundo escritor no Alpine passaram após a unificação das verificações do arquivo local. O acesso de leitura dos volumes permanece separado do envio.

## RC18 · Publicada em 31 de dezembro de 2026

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.18). A revisão `399970f` passou na validação local de 57 minutos e no GitHub Actions. O ensaio incluiu 796 testes Swift iniciais, 80 interrupções de gravação, 2.000 operações entre processos, 60 combinações de expansão do editor e os fluxos de retomada no S3 em português e inglês. O DMG baixado do GitHub coincidiu byte a byte com o pacote validado.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Em 30 minutos em repouso, a RC18 acumulou 0,318 s de CPU, média de 0,0176% de um núcleo. A memória física terminou em 18,80 MiB, com pico de 21,41 MiB desde a abertura. O RSS final foi de 70,98 MiB. Os contadores de leitura e escrita em disco não avançaram. A amostra exclui serviços do macOS e o kernel.

### Compilação 217

**[M259 · Capacidade em APFS e HFS+](BUILD.md#imagens-descartáveis-para-testes-de-capacidade).** Em 31 de dezembro, o FileManager tentou copiar 128 MiB de uma imagem montada pelo Mountly para um destino de 48 MiB em cada formato. Nos dois, retornou o erro 640, preservou a origem e não deixou arquivo parcial. A edição com o diário quase cheio não enviou mutações ao servidor WebDAV. Cada formato também passou pelos oito casos de falha com remontagem. O teste do FileManager é independente do gesto manual no Finder.

**[M260 · Recuperar a reserva do diário](BUILD.md#devolver-espaço-sem-encurtar-o-diário).** Em APFS, fechar um recebimento interrompido com 8 bytes deixou cerca de 79 MiB alocados antes da correção e 4 KiB depois. A próxima reserva voltou a caber e a mesma imagem suportou 12 interrupções consecutivas. Sem tamanho anunciado, o diário exportou todos os 126 MiB aceitos na imagem APFS e os 123 MiB na HFS+ e conservou pelo menos 64 MiB livres em ambas.

Passaram 796 testes Swift locais. Com o disco de capacidade em APFS, o laboratório M17 terminou 2.000 operações em dois processos, preservou as 197 edições que perderam uma disputa e não repetiu nenhum envio nas 48 interrupções.

### Compilação 216

**[M257 · Prévia de 100 mil nomes](BUILD.md#custo-da-prévia-de-nomes).** A preparação das listas de duplicação S3 e renomeação WebDAV reaproveita a mesma chave ao validar e detectar colisões. Nomes em ASCII dispensam a conversão de largura. A seleção continua ordenada pelos bytes originais. A validação também verifica o cancelamento enquanto percorre pastas grandes.

| Listagem | Preparar antes → depois | Conferir 256 nomes antes → depois | Memória física antes → depois |
|---|---:|---:|---:|
| Nomes ASCII | 266 → 142 ms | 36 → 16 ms | 41,56 → 34,02 MiB |
| Nomes com e sem acentos, uma colisão no fim | 383 → 243 ms | 70 → 51 ms | 45,13 → 36,61 MiB |

Medianas de três execuções locais com otimizações, sem tempo de rede. A memória inclui o processo de teste e a lista de entrada. Os dois nomes que colidiam ficaram fora da seleção. Os 794 testes Swift passaram e os dois servidores S3 terminaram com os 67 objetos esperados em cada um.

**[M258 · Abrir outro arquivo durante a publicação](BUILD.md#cancelamento-durante-um-lote).** Em 31 de dezembro, os servidores locais retiveram a resposta da primeira cópia S3 ou renomeação WebDAV. A listagem da pasta montada pelo aplicativo e a leitura de um arquivo vizinho pelo FileManager terminaram antes de liberar a resposta. As leituras levaram de 30 a 32 ms nos quatro ensaios em português e inglês. Cada servidor recebeu uma única leitura do arquivo vizinho. Em 1,25 s após a interrupção não houve pedidos adicionais ou reservas ativas. Esse tempo mede o acesso ao volume no Mac, sem incluir a renderização da janela do Finder.

Os testes em separado de fila compartilhada e canal auxiliar também passaram. No laboratório com dois processos e 2.000 operações, as 197 edições concorrentes seguiram recuperáveis. As 48 interrupções não repetiram o envio.

### Compilação 215

**[M256 · Retomar duplicações no S3](RECOVERY.md#conferir-uma-duplicação-no-s3).** A nova prévia exclui os itens confirmados e os que ainda precisam de conferência. Exige os nomes exatos, a versão e os bytes do lote original. Cada lote só pode gerar uma continuação, mesmo com aprovações em duas janelas. O histórico abre o novo resultado sem consultar o servidor. Sem uma contagem final válida, a retomada fica bloqueada.

No [laboratório](BUILD.md#duplicações-em-lote-no-s3), o MinIO e o RustFS terminaram com 67 objetos cada. Após perder a resposta do segundo arquivo, o Mountly copiou apenas o terceiro. Após uma pausa no primeiro, copiou os dois restantes. Nos dois servidores, o teste recusou nomes ocupados, mudanças de conteúdo com a mesma ETag e a perda de um registro inteiro entre a revisão e a aprovação. A interface nas duas línguas reabriu o lote na subpasta correta e ignorou uma aprovação antiga. Os 791 testes Swift passaram. O Thread Sanitizer acompanhou as duas aprovações concorrentes, os cancelamentos de leituras silenciosas e o ensaio do MinIO. A conferência das renomeações WebDAV também passou ao reabrir registros da compilação 212. Em 2.000 operações com dois processos, as 197 edições que perderam a disputa permaneceram recuperáveis e não houve envio repetido nas 48 interrupções.

### Compilação 214

**[M255 · Cancelar uma consulta sem resposta](BUILD.md#cancelamento-durante-um-lote).** Uma listagem WebDAV que bloqueava a fila compartilhada ainda estava pendente dois segundos depois de cancelar. O cancelamento agora interrompe apenas a leitura da operação. No ensaio com o servidor em silêncio, as 12 interrupções foram observadas em 6 a 8 ms. A requisição seguinte terminou antes de liberar a anterior no servidor. O teste verifica o resultado a cada 5 ms.

No MinIO e no RustFS, o cancelamento também interrompeu a consulta de etiquetas e a leitura da nova cópia. Entre a cópia de uma parte e a publicação, o Mountly encerrou exatamente um envio pendente. Durante a confirmação final, esperou pela resposta e preservou o registro para conferência. O inventário de cada servidor terminou com os 63 objetos previstos e nenhum envio incompleto.

### Compilação 213

**[M253 · Duplicar arquivos em lote no S3](../README.md#duplicar-arquivos-em-lote-no-s3).** A prévia recusa colisões e chaves longas. A aprovação vale para uma sessão e para os bytes conferidos. O comando usa a operação de cópia dentro do S3 e preserva os nomes originais. O histórico é separado das renomeações WebDAV. O leitor novo reabriu registros feitos pela compilação 212, inclusive um MOVE sem confirmação, sem repetir o pedido.

**[M254 · Outro cliente no último pedido](BUILD.md#duplicações-em-lote-no-s3).** Em 31 de dezembro, o MinIO e o RustFS passaram nos 11 cenários. O inventário de cada servidor terminou com os 49 objetos esperados. O SDK conferiu nomes, conteúdo e metadados. No Docker, o rclone no Alpine também leu os três objetos criados pelo Mac. Foram preservados o destino criado pelo outro cliente durante a conclusão e a origem alterada depois da cópia. Uma resposta adulterada com a mesma ETag, inclusive um corpo recebido para um arquivo vazio, interrompeu o lote.

No controle de três arquivos, a conferência conjunta das duas versões reduziu as listagens de 23 para 20. Cada original teve três leituras e cada destino uma. O encerramento entre a conferência e a gravação do comprovante deixou a operação sem confirmação. Outro processo consultou o conteúdo sem repetir a criação.

Passaram 787 testes Swift, 775 com os servidores de integração em cada uma de duas rodadas e as janelas em português e inglês. No S3 montado, uma confirmação dupla e uma resposta perdida produziram duas cópias distintas. A consulta manteve ambos os objetos. A tela de recuperação manteve os títulos legíveis em 335 e 368 pontos. Em [M17](BUILD.md#laboratório-de-versões), as 197 edições concorrentes continuaram recuperáveis ao longo de 2.000 operações e as 48 interrupções não geraram nenhum PUT duplicado.

## RC17 · Publicada em 31 de dezembro de 2026

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.17). A revisão `65e737e` passou nos 783 testes Swift iniciais, nas 80 interrupções de gravação, nas 2.000 operações entre dois processos e nas 60 combinações de **Limites de conexão** em português e inglês. O fluxo de testes do GitHub também passou. Conferimos o aplicativo, a extensão do Finder, o rclone 1.76.1 e sua licença na imagem montada. O DMG e o arquivo de verificação baixados do GitHub coincidiram byte a byte com os arquivos testados.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Em 30 minutos de observação da RC17 em repouso, o processo do Mountly usou 0,186 s de CPU, média de 0,0103% de um núcleo. Terminou com 19,53 MiB de memória física e 81,42 MiB de RSS. O pico de memória física desde o início do processo foi de 22,20 MiB. Os contadores de leitura e escrita em disco não avançaram. A amostra exclui os serviços do macOS e o kernel.

### Compilação 212

**[M251 · Falhas ao baixar o cofre](BUILD.md#salvar-um-cofre-do-s3-no-mac).** Em 31 de dezembro, sete disputas e falhas controladas por servidor preservaram os dados de outro processo, inclusive o objeto alterado durante a leitura, a pasta ou o link criado no destino e um arquivo temporário trocado por outro com mesmo tamanho e data. A troca de sessão e o cancelamento interromperam a operação depois da primeira leitura de conteúdo.

Nos seis [cenários de transferência](BUILD.md#cofre-s3-em-várias-partes), o MinIO e o RustFS receberam um novo pedido a partir do byte 4.194.304 após a interrupção. Uma continuação adulterada foi recusada mesmo com tamanho e ETag preservados. A pausa manual reiniciou a leitura do arquivo em andamento. Em uma execução com 16.781.493 bytes cifrados, o pico de RSS do processo de teste cresceu 2,30 MiB no MinIO e 2,06 MiB no RustFS durante a cópia normal. Na retomada, cresceu 2,42 e 2,73 MiB, respectivamente. Esses valores não incluem os servidores.

**[M252 · Compatibilidade multipart com o rclone](BUILD.md#respostas-multipart-ambíguas-no-s3).** O servidor S3 do rclone 1.76.1 revelou uma regressão na abertura de envios introduzida na compilação 210. Dois testes falharam. A correção reconhece o elemento de abertura sem o sufixo `Result` e mantém a conferência do bucket, da chave e do identificador único. Passaram os 771 testes com os servidores locais e os 783 testes Swift da bateria geral.

A nova execução de [M17](BUILD.md#laboratório-de-versões) completou 2.000 operações. Passaram as verificações de 836 versões, 215 exclusões, 197 edições recuperadas e 48 interrupções sem repetição de PUT.

### Compilação 211

**[M250 · Salvar um cofre do S3 no Mac](BUILD.md#salvar-um-cofre-do-s3-no-mac).** Em 31 de dezembro, o Mountly recuperou um cofre de arquivo único e outro com uma coleção, usando um processo novo sem o histórico, a senha ou a pasta original. Cada servidor recebeu seis leituras de conteúdo, uma por arquivo. Os dois identificadores e todas as pastas e arquivos cifrados conferiram no MinIO e no RustFS. A repetição no destino ocupado foi recusada antes da primeira requisição.

No Alpine sem acesso à rede, o rclone restaurou a coleção baixada do RustFS e devolveu os arquivos, as pastas vazias e o recibo esperados. No Mac, a ação do gerenciador produziu uma cópia idêntica e liberou o volume ao final. A bateria Swift passou em 783 testes. As telas foram verificadas em português e inglês.

### Compilação 210

**[M249 · Respostas multipart ambíguas](BUILD.md#respostas-multipart-ambíguas-no-s3).** Em 31 de dezembro, um servidor local respondeu com dois identificadores ao iniciar um envio. O Mountly não enviou a primeira parte nem tentou cancelar um identificador duvidoso. Em três consultas com a resposta alterada depois da revisão, o servidor recebeu zero pedidos de exclusão. Os três diários continuaram íntegros.

Passaram 783 testes Swift, as cópias entre buckets no MinIO e no Moto, os cenários de credenciais temporárias com reabertura e os oito casos do cofre em partes no MinIO e no RustFS. O rclone no Linux leu a cópia. O ensaio de credenciais usa a troca controlada do arquivo de sessão. O prazo de reabertura venceu durante uma compilação concorrente e a repetição em sequência passou.

Em [M17](BUILD.md#laboratório-de-versões), dois processos concluíram 2.000 operações com 836 versões e 215 exclusões. As 197 edições que perderam a disputa continuaram recuperáveis. As 48 interrupções não produziram nenhum PUT duplicado.

### Compilação 209

**[M248 · Partes pendentes de um lote](../README.md#envios-multipart-incompletos).** No MinIO e no RustFS, o Mountly consultou as sete chaves dos lotes interrompidos. Só uma exigiu a leitura dos metadados das partes. A consulta encontrou os 8 MiB deixados pelo processo encerrado. A troca de sessão e a troca de destino interromperam a operação.

No [ensaio com três envios pendentes](BUILD.md#cofre-s3-em-várias-partes), as duas tentativas para a mesma chave apareceram separadas. A terceira, com nome mais longo, ficou fora da lista. As três partes permaneceram intactas. A consulta usa somente leitura e só ocorre a pedido. A bateria Swift passou nos 777 testes. As telas foram conferidas em português e inglês.

### Compilação 208

**[M247 · Envio de cofre em várias partes](BUILD.md#cofre-s3-em-várias-partes).** Em 31 de dezembro, MinIO e RustFS passaram nos oito cenários. Cada servidor preservou as quatro versões esperadas e o arquivo vizinho, sem exclusão. A publicação concorrente foi preservada com HTTP 412 na tentativa do Mountly. Uma resposta HTTP 200 com erro no corpo não foi aceita. A perda da resposta final deixou o arquivo íntegro sem confirmação e impediu o envio do recibo.

Um novo processo leu os sete registros interrompidos. Só o encerramento abrupto deixou uma parte de 8 MiB no servidor. O MinIO retornou zero envios ao consultar a pasta e um ao consultar a chave completa. O RustFS retornou um nas duas consultas. O rclone no Alpine conferiu o SHA-256 do arquivo recuperado diretamente do cofre no RustFS. O ensaio simulou a mudança de sessão durante o envio. A suspensão física permanece em M11.

### Compilação 207

**[M246 · Conferir um cofre no S3](BUILD.md#conferir-um-cofre-no-s3-com-acesso-de-leitura).** Em 31 de dezembro, uma nova sessão de leitura no MinIO e no RustFS reconheceu pelo identificador salvo uma cópia simples, uma coleção e um envio que perdeu a confirmação final. A prévia de cinco objetos fez quatro listagens, uma consulta HEAD e nenhuma leitura de conteúdo. A verificação recusou um identificador diferente, coleções incompletas e uma substituição de arquivo pelo segundo cliente após a primeira leitura. A versão concorrente permaneceu intacta.

A janela de conferência passou nos ensaios em português e inglês, com pausa, rejeição de trabalho simultâneo e liberação do volume. A compilação corrige uma barra extra no endereço exibido ao enviar um cofre diretamente à raiz do bucket. Os testes de caminho cobrem a raiz, subpastas, espaços e grafias Unicode distintas. A repetição de M17 preservou as 197 edições concorrentes e não duplicou publicações nas 48 interrupções.

### Compilação 206

**[M245 · Reduzir as listagens de um cofre no S3](BUILD.md#consultas-durante-o-envio-de-um-cofre).** Em 31 de dezembro, o envio aprovado de 21 objetos em 66 pastas no MinIO local levou 62% menos tempo. A tabela mostra a mediana de três processos Swift em depuração por versão, com atraso artificial de 8 ms por pedido HTTP. A medição exclui a criação e a verificação local anterior à aprovação.

| Durante o envio | Antes | Depois |
|---|---:|---:|
| Tempo | 6,634 s | 2,492 s |
| Tempo de CPU | 353 ms | 199 ms |
| Consultas de listagem | 436 | 121 |
| XML das listagens | 370.651 bytes | 234.616 bytes |
| Variação da memória física | 1,55 MiB | 1,73 MiB |
| Aumento do pico residente | 6,39 MiB | 6,53 MiB |

Cada execução manteve 21 publicações condicionais, 20 leituras de conteúdo e três consultas de metadados por HEAD. As pequenas variações de memória entre processos não medem o consumo em repouso. O efeito em um serviço comercial depende da latência, dos nomes das chaves e da distribuição em pastas.

O caso maior chegou a 71 objetos em 266 pastas e voltou às verificações por caminho. No RustFS, outro cliente recuperou a coleção de 66 pastas e conferiu a árvore original. A repetição de [M17](BUILD.md#laboratório-de-versões) cobriu 2.000 operações, 836 versões e 48 interrupções sem PUT duplicado. As 197 edições que perderam uma disputa permaneceram recuperáveis.

### Compilação 205

**[M244 · Publicar um cofre em uma nova pasta do S3](BUILD.md#publicar-um-cofre-novo-no-s3).** Em 31 de dezembro, MinIO e RustFS passaram nos oito cenários com objetos pequenos. Cada rodada teve 27 tentativas de gravação condicional, nenhuma repetição e seis registros reabertos em outro processo sem escrita. O cliente Alpine recuperou toda a coleção diretamente do RustFS. No volume de rede montado, o gerenciador permitiu pausar, recusou dois envios simultâneos e descartou a autorização depois da ejeção. A conta comercial continua em M10.

## RC16 · Publicada em 31 de dezembro de 2026

[Pacote e SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.16). A revisão `19b7ae0` passou nos 763 testes Swift iniciais, em 80 interrupções de gravação, em 2.000 operações com dois processos e nas 60 combinações de **Limites de conexão** nos dois idiomas. O aplicativo, a extensão do Finder, o rclone 1.76.1 e sua licença foram conferidos na imagem montada. O pacote e o arquivo de verificação baixados do GitHub coincidiram byte a byte com os que passaram nos testes.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Na observação de 30 minutos da RC16, o aplicativo acumulou 0,234 s de CPU, média de 0,013% de um núcleo. Ao final, a memória física era de 18,91 MiB e o RSS de 71,56 MiB. Os contadores de leitura e escrita em disco do processo permaneceram em zero. A medição exclui os serviços do sistema e a memória do kernel.

### Compilação 204

**[M243 · Identificar um cofre com uma referência externa](BUILD.md#identificador-de-um-cofre).** Gere uma referência na aba **Conferir** e use-a para conferir ou restaurar a cópia desejada. Em 31 de dezembro, Swift e Python reconheceram os mesmos bytes após uma mudança de pasta. O ensaio rejeitou outro cofre íntegro com a mesma senha antes de restaurar. Um contêiner Linux confirmou a cópia sem receber a senha e recusou um arquivo alterado. A opção fica desmarcada por padrão e não cria um histórico automático.

### Compilação 203

**[M242 · Conferir um cofre sem extrair os arquivos](BUILD.md#conferir-o-cofre-local).** A aba **Conferir** mostra o total de arquivos e pastas depois de ler o conteúdo e reconstruir o recibo. Em 31 de dezembro, o ensaio local verificou um cofre de um arquivo e uma coleção de quatro arquivos e três pastas. Recusou arquivos trocados do mesmo tamanho, truncamento e uma pasta alterada. O teste de catálogo cobriu os 4.096 caminhos e rejeitou outra grafia Unicode. Os clientes independentes do macOS e do Alpine recuperaram os bytes de teste.

O conteúdo é comparado com o recibo guardado no próprio cofre. Uma troca da pasta inteira por outra cópia íntegra com a mesma senha pode passar nessa conferência. Guarde uma referência externa quando precisar confirmar uma versão específica.

### Compilação 202

**[M241 · Conferir o destino do Dropbox depois de uma interrupção](BUILD.md#envio-de-cópia-ao-dropbox).** Uma nova consulta usa a permissão de leitura do disco, compara o tamanho e o hash, lê a revisão quando os metadados correspondem e consulta o caminho novamente. Nenhuma autorização de escrita é necessária. Fechar a janela libera a referência da seleção. Depois de reiniciar o app, selecione o arquivo original e informe o nome usado no destino.

Em 31 de dezembro, um novo processo conferiu os arquivos que outro cliente Swift havia publicado no simulador. O contador de envios permaneceu inalterado. O teste recusou conteúdo truncado, troca de revisão, alteração da seleção e mudança de identidade. A versão concorrente do Linux permaneceu no servidor.

### Compilação 201

**[M239 · Enviar uma cópia nova ao Dropbox](BUILD.md#envio-de-cópia-ao-dropbox).** O disco permanece em leitura. O envio exige autorização temporária, sem renovação, e um nome livre na raiz. O cliente Alpine preservou sua versão em três disputas no servidor simulado, inclusive com bytes iguais. A conferência detectou alteração da revisão, troca de identidade e dano nos dados. A interface em português e inglês bloqueou o clique duplo e a conexão desatualizada.

Em 31 de dezembro, a mediana de três processos Swift de depuração por tamanho foi a seguinte. A medição compreende a seleção, o login de teste, a criação e a leitura de confirmação por loopback. O aumento do pico compara o máximo residente antes e depois da operação.

| Arquivo | Tempo | Aumento do pico | Variação da memória física |
|---|---:|---:|---:|
| 4 MiB | 25,7 ms | 4,55 MiB | 1,55 MiB |
| 150 MiB | 602 ms | 4,63 MiB | 1,63 MiB |

Oito chamadas simultâneas com a mesma autorização produziram um único envio. O cancelamento depois da gravação deixou o estado sem confirmação. Um byte acima do limite foi recusado na seleção. A validação de campo continua aberta.

## RC15 · Publicada em 31 de dezembro de 2026

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.15). A revisão `3413d55` passou nos 756 testes Swift da etapa inicial, nas 80 interrupções de gravação, em 2.000 operações com dois processos independentes e nas 60 combinações de **Limites de conexão** em português e inglês. A inspeção da imagem incluiu o aplicativo, a extensão do Finder, o rclone 1.76.1 e a licença do auxiliar. A imagem baixada do GitHub e o arquivo de verificação coincidiram byte a byte com a distribuição testada.

**[Processo instalado](BUILD.md#medir-o-aplicativo-instalado).** Em 30 minutos de observação com a RC15, o processo acumulou 0,289 s de CPU, média de 0,016% de um núcleo. A memória física terminou em 19,06 MiB e o RSS em 72,20 MiB. Os contadores de leitura e escrita em disco do processo não avançaram. A medição não inclui os serviços do macOS nem o custo do sistema de arquivos no kernel.

### Compilação 200

**[M238 · Guardar vários arquivos e pastas no cofre](BUILD.md#conferir-uma-coleção-sem-o-mountly).** A seleção inclui arquivos ocultos e pastas vazias. O ensaio restaurou 7 itens e 4.210.827 bytes pelo app e com rclone no macOS e no Alpine. O verificador independente recusou a troca de dois arquivos de tamanho idêntico e a ausência de uma pasta vazia. A quarentena de uma subpasta passou para os arquivos dela. Os testes de cancelamento e colisão preservaram os originais e o destino concorrente.

### Compilação 199

**[M237 · Ler intervalos maiores pelo rclone](BUILD.md#demanda-de-leitura-no-cofre-montado).** Quando o macOS solicita intervalos de 2 MiB em paralelo, a política automática mantém cada pedido inteiro e pode combinar vizinhos que já estejam na fila. A leitura respeita a pressão de memória, a economia de energia e os limites manuais. Os remotos sem revisão fixa continuam sem cache de conteúdo, leitura especulativa ou compartilhamento de uma transferência em andamento. O Dropbox com login direto mantém seu fluxo por revisão.

No Mac com rclone 1.76.1 e armazenamento local descartável, as duas primeiras linhas comparam três execuções por ajuste, intercaladas. Os valores são medianas. A leitura de 256 MiB teve duas execuções e as demais, uma. Cada arquivo inclui mais 137 bytes. O processo Swift de teste inclui o consumidor, com buffer de 8 MiB no leitor, e exclui o subprocesso rclone.

| Operação | Arquivo | Pedidos de conteúdo | Tempo | Memória após repouso |
|---|---:|---:|---:|---:|
| Leitor de 8 MiB, janela fixa | 64 MiB | 54 | 3,408 s | 24,1 MiB |
| Leitor de 8 MiB, automática | 64 MiB | 10 | 0,774 s | 24,7 MiB |
| Leitor de 8 MiB, automática | 256 MiB | 38 | 2,842 s | 24,6 MiB |
| Leitor de 8 MiB, automática | 512 MiB | 68 | 5,184 s | 24,8 MiB |
| FileManager, automática | 64 MiB | 65 | 4,162 s | 15,4 MiB |
| Salvar cópia offline, com conferência | 64 MiB | 2 | 0,776 s | 16,4 MiB |
| Salvar cópia offline, com conferência | 256 MiB | 2 | 1,701 s | 16,8 MiB |

Na cópia pelo FileManager o macOS pediu 1 MiB por vez. Foram 65 chamadas também antes da mudança. A cópia offline leu o conteúdo duas vezes. Os 12 ensaios terminaram com SHA-256 igual, sem reservas ativas, novos pedidos no repouso ou blocos persistidos, inclusive com cache em SSD habilitado para o teste. A memória dos intervalos grandes usa o mesmo mecanismo de páginas anônimas dos transportes diretos. O AddressSanitizer passou nos limites de tamanho, na cópia montada, nas interrupções e na recuperação do cofre.

### Compilação 198

**[M236 · Cancelar leituras pelo rclone antes da resposta](BUILD.md#cancelar-pedidos-do-rclone-no-volume).** Uma mudança de sessão ou o cancelamento de uma consulta do Finder, da navegação ou de uma cópia interrompe o processo auxiliar que aguardava a rede. A fila de outra leitura fica livre sem esperar o prazo do servidor. Antes da correção, três listagens canceladas entregavam respostas tardias e o pedido seguinte levava entre 5,10 e 5,24 s com o servidor bloqueado por cinco segundos. Em três rodadas dos oito cenários, a interrupção terminou em 63 a 101 ms e os novos bytes chegaram em 165 a 316 ms. O servidor local reteve a resposta anterior até a comparação da nova leitura em todos os 24 casos. O ensaio usou rclone crypt sobre WebDAV.

### Compilação 197

**[M234 · Criar e restaurar um cofre local](../README.md#cofre-local).** Cada pasta nova contém um arquivo e seu recibo SHA-256 em formato rclone crypt. O Mountly usa descritores independentes para a origem, confere o conteúdo por releitura e publica em um nome livre. Recusa bifurcações de recursos e preserva a quarentena. O painel indica onde revisar uma pasta temporária que não possa ser descartada com segurança. O disco de leitura crypt continua sem escrita remota.

O [ensaio](BUILD.md#conferir-o-cofre-local) recuperou os mesmos 4.194.441 bytes, o recibo e uma leitura parcial de 8.193 bytes no Mac e em um cliente Alpine sem o Mountly. Passaram arquivo vazio com nome de 143 bytes, senha de 180 bytes, cancelamento durante a restauração, destino ocupado por outro processo, pasta substituída, conteúdo truncado e reserva de espaço concorrente com uma gravação. O teste inclui a abertura após o Finder criar `.DS_Store`.

No Mac, o teste otimizado com o executável incluído obteve os valores abaixo. Cada caso acrescenta 137 bytes ao tamanho indicado. A variação de memória é a do processo Swift medida depois de restaurar, em relação ao início. Os processos auxiliares chegaram a 73,5 MiB de memória residente. A medição inclui o processo de testes e não representa o app parado.

| Original | Criar e verificar | Restaurar e verificar | Variação de memória |
|---|---:|---:|---:|
| 4 MiB | 0,66 s | 0,38 s | +2,80 MiB |
| 128 MiB | 1,46 s | 0,69 s | +2,73 MiB |
| 512 MiB | 4,44 s | 1,75 s | +2,56 MiB |

Em cada tamanho, quatro leituras independentes de 8.193 bytes pelo rclone crypt sobre WebDAV local consumiram sete GETs e 328.041 bytes de conteúdo criptografado. A comparação envolveu o início, a passagem entre blocos, o meio e o fim. A latência por trecho variou de 78 a 103 ms.

**[M235 · Cliente opcional dentro do pacote](BUILD.md#incluir-o-rclone-no-pacote).** A variante Apple Silicon validada inclui o rclone 1.76.1 e sua licença. Não altera programas instalados no sistema. O pacote sem esse cliente continua aceitando uma instalação externa. A verificação confere a versão, a localização, a licença e a assinatura e executa uma recuperação com o próprio cliente empacotado.

## RC14 · Publicada em 31 de dezembro de 2026

[Baixar o pacote e o SHA-256](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.14). A validação da revisão `17a90bd` incluiu 742 testes Swift na etapa inicial, 80 pontos de interrupção de gravação e 2.000 operações em um bucket de teste. As 197 edições que perderam uma disputa entre processos ficaram disponíveis para recuperação. O teste de **Limites de conexão** passou nas 60 combinações de protocolo, tamanho e idioma. A imagem montada em leitura passou na verificação do aplicativo e da extensão. O download do pacote publicado coincidiu byte a byte com a imagem de distribuição.

### Compilação 196

**[M230 · Confirmação de escrita em FTP e FTPS](../README.md#escrita-em-ftp-e-ftps).** A edição ou gravação exige confirmar que somente o Mountly neste Mac grava na pasta. Quem atualiza um perfil antigo pode abrir o editor e escolher **Somente leitura** ou confirmar o uso exclusivo. Trocar de destino exige nova confirmação. A escolha fica vinculada aos dados da conexão e não acompanha o modelo exportado. Uma pasta compartilhada continua sujeita à substituição pelo servidor FTP.

**[M231 · Compartilhamentos Linux pelo macOS](BUILD.md#servidor-nativo-em-um-contêiner).** O Mac montou SMB como convidado e NFSv3 em contêineres isolados. O teste cortou a conexão após 256 KiB em NFS e 3.072 KiB em SMB e depois repetiu o corte próximo ao fim, após 7.000 KiB enviados pelo cliente. Nos quatro casos, o Linux leu diretamente os 8.388.921 bytes esperados em cada servidor. O NFS confirmou as duas sincronizações. Em ambas as rodadas de SMB, o Mac informou erro 6 em `fsync` apesar de todos os bytes terem chegado. Uma nova montagem de leitura confirmou o conteúdo sem repetir o envio. O ensaio inclui a recuperação após encerrar o processo cliente. SMB autenticado, NFSv4 e NAS físicos continuam pendentes.

**[M232 · Copiar, editar e reabrir sem rede](BUILD.md#disco-do-mac-e-edição-pelo-linux).** WebDAV, S3, SFTP, FTP, FTPS explícito e implícito passaram na cópia de ida e volta de 4.194.441 bytes, no conflito com o Linux e na reabertura em outro processo sem servidor. Nos seis protocolos a recuperação exportou as etiquetas, o atributo de teste e o recurso de 70.001 bytes. O macOS pode atualizar a data da quarentena anônima ao copiar do disco de edição. A conferência só aceita essa mudança quando a data efetiva informada pelo sistema coincide nos dois arquivos e corresponde à montagem. Os indicadores, os demais atributos e a assinatura completa da cópia de recuperação continuam protegidos. A operação não altera a quarentena.

### Compilação 195

**[M229 · Conferir a origem após o último byte](../README.md#retomar-uma-cópia-webdav).** O WebDAV pode devolver o mesmo ETag para arquivos diferentes. Se a pausa alcançar a conferência final, a cópia avulsa e a exportação de uma edição remota voltam a comparar o conteúdo antes de publicar. Uma pausa durante a consulta invalida a tentativa inteira. Uma resposta completa sem pausa continua bastando para uma versão com ETag forte.

## RC13 · Validação interna de 30 de dezembro de 2026

A RC13 reúne as compilações 173 a 194 desde a RC9. A RC12 passou na validação anterior. Um novo ensaio encontrou um risco na retomada de pastas WebDAV em servidores que reutilizam identificadores. A RC13 inclui a correção para pastas. A validação parou nas conferências após uma pausa. A investigação identificou também o risco em cópias de arquivo avulso. A RC13 não foi publicada.

### Compilação 194

**[M226 · Conferir os arquivos já concluídos no WebDAV](../README.md#salvar-uma-pasta-offline).** Ao retomar uma pasta ou seleção, o Mountly relê os bytes que vieram de outra tentativa ou de antes da pausa. Na [simulação de ETag reutilizado](BUILD.md#retomada-de-pastas), a versão anterior publicou uma pasta desatualizada. A nova interrompeu as quatro tentativas com alteração e preservou os arquivos locais. Na retomada dos 10 mil arquivos, o teste contou uma leitura adicional para cada um dos 8 mil arquivos já salvos e uma única leitura para cada um dos 2 mil pendentes.

### Compilação 193

**[M225 · Retomar uma pasta ou salvar outra cópia](../README.md#salvar-uma-pasta-offline).** Antes de listar a origem, o painel oferece a retomada ou outro nome e mostra quantos registros completos há na pasta parcial. Uma escolha expira se a pasta, a árvore ou o diário mudar. A consulta de 200 mil registros em lote levou 246 ms em uma execução local. Com o executor cooperativo ocupado, a consulta de um nome livre passou de 2 s para 2,6 ms. Veja o [laboratório de retomada](BUILD.md#retomada-de-pastas).

### Compilação 192

**[M224 · Pausar a conferência dos arquivos de uma pasta](../README.md#salvar-uma-pasta-offline).** A retomada e a conferência final do lote usam a mesma leitura em blocos. Uma pausa invalida o resultado anterior e uma troca do arquivo interrompe a publicação. No [laboratório com 10 mil arquivos](BUILD.md#retomada-de-pastas), a interrupção no item 8.000 deixou 2.000 pendentes. Apenas o arquivo com registro truncado exigiu outra leitura do servidor. A comparação de todos os arquivos passou.

### Compilação 191

**[M223 · Revalidar o arquivo completo depois de uma pausa](../README.md#conferência-antes-de-salvar).** O Mountly confere o temporário pelo descritor aberto durante a transferência. A leitura final obedece a pausa e cancelamento. A confirmação do servidor e a conferência do conteúdo precisam pertencer à mesma tentativa ininterrupta. O [laboratório WebDAV](BUILD.md#conferência-local-e-pausa-na-publicação) confirmou duas leituras locais e um único GET em um arquivo de 4 MiB após uma pausa no fim.

### Compilação 190

**[M222 · Pausar a conferência local ao retomar](../README.md#conferir-o-trecho-salvo-no-mac).** A leitura local do progresso salvo aceita pausa e cancelamento entre blocos de até 1 MiB. O painel separa esses bytes dos transferidos. O Mountly libera o buffer durante a pausa. Em MinIO e Moto, a troca do objeto por outro cliente nessa etapa interrompeu a cópia sem baixar conteúdo nem descartar a parte sem confirmação. Na medição local de 1 GiB com cache quente, a conferência levou de 451 a 458 ms em três execuções de desenvolvimento. O maior aumento do pico de memória residente do processo foi de 1,11 MiB.

### Compilação 189

**[M221 · Escolha antes da retomada](../README.md#retomar-um-arquivo-ou-escolher-outro-nome).** Ao salvar um arquivo S3 ou WebDAV no mesmo destino, a janela separa o progresso registrado dos bytes sem confirmação. A opção **Outro nome…** permite recomeçar sem alterar a tentativa anterior. O Mountly solta a trava durante a escolha e revalida o registro antes de aproveitar os dados. MinIO e Moto confirmaram a preservação das duas versões após troca de origem e a retomada de 16 MiB com 4 MiB + 123 bytes restantes.

### Compilação 188

**[M220 · Recriar uma tabela de blocos ausente](../README.md#recriar-uma-tabela-de-blocos-ausente).** Com o disco ejetado, a conferência distingue uma tabela ausente de uma tabela danificada. A recriação exige confirmação, acesso exclusivo e a soma original do arquivo inteiro. O Mountly confere a nova tabela antes de instalá-la e preserva qualquer tabela já existente.

## RC12 · Validação interna de 30 de dezembro de 2026

### Compilação 187

**[M219 · Receber versões alteradas em separado](../README.md#receber-versões-alteradas-em-separado).** No S3 e WebDAV, uma lista pode receber até 128 alterações e 32 MiB para revisão. O Mountly lê cada versão duas vezes, confere novamente a lista e guarda um único lote fora dos originais. É possível salvar o lote sem rede, com o disco ejetado. A limpeza de uma transferência interrompida preserva pastas trocadas e itens não reconhecidos.

### Compilação 186

**[M218 · Instalar originais sem substituir tabelas de blocos](BUILD.md#publicação-de-originais-e-tabelas-de-blocos).** A instalação verifica a pasta, a identidade do arquivo, a soma de todo o conteúdo e os dados da tabela. Se uma interrupção deixou a tabela no Mac, a próxima tentativa só a reaproveita após conferir todos os bytes. Uma divergência interrompe a instalação e preserva a tabela anterior.

### Compilação 185

**[M217 · Escolher uma biblioteca pelo site do SharePoint](../README.md#biblioteca-do-sharepoint).** Na criação da conexão, cole o endereço de um site corporativo para consultar as bibliotecas. O filtro funciona localmente e exige uma seleção explícita. O acesso de busca é temporário. A conexão de leitura usa outra autorização e exige a mesma conta e biblioteca. O ID direto continua disponível. Veja os [limites da consulta](BUILD.md#login-guiado-sem-contas-reais).

### Compilação 184

**[M216 · Preparar arquivos ausentes de uma lista ao conectar](../README.md#baixar-os-originais-que-faltam-ao-conectar).** A opção adicional do S3 e WebDAV baixa até 128 originais e 64 MiB de conteúdo por conexão, depois de conferir a lista. Exige identificador forte, uma única resposta condicionada para cada arquivo e espaço para manter 256 MiB livres. O painel mostra o resultado e permite cancelar. Não substitui uma versão existente nem consulta o servidor em repouso. Consulte o [ensaio de memória e interrupção](BUILD.md#preparação-opcional-da-lista-ao-conectar).

## RC11 · Validação interna de 30 de dezembro de 2026

A RC11 reúne as compilações 173 a 183 desde a RC9. A RC10 e a RC11 ficaram em validação interna. A proteção das tabelas durante a instalação de originais está na [compilação 186](#compilação-186). As compilações seguintes acrescentaram a conferência com o disco ejetado, o resgate individual e uma correção na abertura da conexão FTPS implícita.

### Compilação 183

**[M215 · Resgatar um original pela soma do arquivo inteiro](../README.md#resgatar-um-arquivo-com-a-tabela-de-blocos-danificada).** Quando a tabela de blocos não passa na conferência, o menu do disco ejetado oferece uma tentativa individual. Primeiro valida o arquivo completo pela marca original. Depois confere os bytes durante a cópia e relê o destino. O usuário acompanha e pode cancelar cada etapa. A leitura do Finder, a exportação normal e os lotes continuam exigindo a tabela válida.

O [teste isolado de memória](BUILD.md#memória-ao-preparar-originais-grandes) recuperou 128 MiB mais 131 bytes em 0,22 s e 1 GiB mais 131 bytes em 1,62 s. No segundo caso a memória física do processo terminou 1 MiB acima do início da etapa. O pico de memória residente do processo aumentou 1,06 MiB. O teste comparou o SHA-256 de origem e destino com o conteúdo gerado antes do ensaio.

### Compilação 182

**[M214 · Tratar a perda da conexão inicial em FTPS implícito](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp).** Na compilação 178 o executor do GitHub informou falha ao conectar, código 7 da libcurl. As quedas locais costumam chegar durante a negociação TLS, código 35. Quando a consulta inicial de nome falha antes de qualquer comando ou resposta, os dois casos elegíveis podem repetir a leitura uma única vez. A verificação do certificado, o cancelamento e os limites para não repetir o envio continuam ativos.

Também ajustamos o teste que verifica a liberação do disco durante uma pausa. Com quatro segundos de atraso antes da pausa, o teste anterior falhou após 3,08 s. O novo aguarda o evento, verifica se outra operação consegue entrar no mesmo disco e confirma a cópia retomada. Passou em 4,06 s nesse ensaio e em oito rodadas com 53 testes de concorrência e recuperação.

### Compilação 181

**[M213 · Separar os originais conferidos dos que precisam de revisão](../README.md#conferir-uma-lista-com-o-disco-ejetado).** A conferência local opcional examina todos os resultados da busca. Um problema em um arquivo fica na lista de itens sem confirmação. Uma troca de índice, a perda de acesso ao disco ou o cancelamento invalida o resultado inteiro. A nova pasta exige uma escolha explícita e confere os originais novamente durante a cópia.

## RC10 · Validação interna de 30 de dezembro de 2026

As compilações 173 a 180 permitem verificar e recuperar originais no próprio Mac. Com o disco ejetado, é possível salvar um arquivo ou uma lista filtrada mesmo que o servidor esteja indisponível. Para recuperar alterações posteriores, veja o [guia de recuperação](RECOVERY.md).

### Compilação 180

**[M212 · Recuperar uma lista de originais após a ejeção](../README.md#recuperar-originais-com-o-disco-ejetado).** O menu salva todos os originais disponíveis ou os resultados do filtro em uma pasta local nova. A seleção abrange todas as páginas. A navegação reutiliza as posições encontradas na busca e a confirmação mostra quantos arquivos e bytes serão salvos. A cópia pode ser pausada, cancelada e retomada com a mesma lista. Depois de uma pausa, o Mountly volta a conferir a identidade do disco, dos originais e do destino antes de prosseguir.

Em uma execução otimizada com 100 mil arquivos vazios, ler o índice levou 266 ms. A busca encontrou 11.111 nomes em 86 ms. Percorrer as 1.852 páginas em memória levou 0,38 ms, excluindo o tempo de desenhar a interface. Em 12 reaberturas do catálogo, as alocações adicionais com a lista aberta ficaram abaixo de 8 MiB. O [ensaio em seis protocolos](BUILD.md#originais-com-o-disco-ejetado) recuperou os bytes iniciais depois de alterações no disco e no servidor.

### Compilação 179

**[M211 · Memória e busca de originais após a ejeção](BUILD.md#originais-com-o-disco-ejetado).** O navegador cria as linhas de apresentação só para a página visível e guarda os registros de integridade apenas dos arquivos com conteúdo. Em arquivos pouco numerosos no Mac, o índice de nomes evita consultar cada arquivo ausente no sistema de arquivos. A confirmação continua a usar o nome completo e os dados do original.

Em três processos com 12 aberturas cada, a lista de 100 mil arquivos vazios reteve de 4,0 a 5,7 MiB no alocador enquanto aberta, ante 22,6 MiB na compilação anterior. Após cada liberação, a variação das alocações em uso ficou abaixo de 171 KiB. A memória física do processo ainda incluía páginas reaproveitáveis. Em um índice de 100 mil entradas com poucas cópias locais, a abertura levou 0,34 s no núcleo otimizado. Os ensaios verificaram uma colisão de prefixos e os bytes recuperados em seis páginas.

### Compilação 178

**[M210 · Originais com o disco ejetado](../README.md#recuperar-originais-com-o-disco-ejetado).** O menu da conexão oferece busca e cópia individual do conteúdo da primeira montagem. A recuperação lê o índice local sem montar o disco, examinar os rascunhos ou conectar ao servidor. Exige a mesma conexão, o índice com verificação de integridade, o arquivo original e os blocos correspondentes. Um item incompleto não impede a recuperação dos demais.

Nos seis protocolos do laboratório, o painel salvou o original de um arquivo que tinha sido alterado no servidor e no disco de edição. O volume permaneceu ejetado. Os [testes](BUILD.md#originais-com-o-disco-ejetado) recusaram uma imagem ainda anexada, um segundo escritor, troca do índice e do arquivo, tabela danificada e um destino já ocupado. O índice de 100 mil nomes com poucas cópias locais abriu em 0,60 a 0,75 s no núcleo otimizado do M3 Max.

### Compilação 177

**[M209 · Retomar após interrupção na criação das subpastas](BUILD.md#retomada-de-pastas).** Antes, uma interrupção durante a criação da árvore deixava um registro incompleto que bloqueava o destino. Agora o nome de retomada fica reservado somente após a criação das subpastas e a releitura do cabeçalho. O cancelamento remove apenas itens vazios identificados e o registro da própria preparação. Dois preparadores não sobrescrevem a mesma cópia.

No ensaio com 4.096 subpastas, a nova tentativa funcionou no mesmo destino. Após o encerramento abrupto, outro processo ignorou a preparação abandonada e preservou um arquivo acrescentado por outro escritor. A retomada WebDAV de 10 mil arquivos voltou a passar com a interrupção no item 8.000.

### Compilação 176

**[M208 · Exportação de muitos originais no APFS](BUILD.md#muitos-originais-pequenos-no-apfs).** No M3 Max com APFS local, a exportação de 2.048 arquivos de 4 KiB no núcleo otimizado passou de 27,01 s para 1,29 a 1,43 s em três repetições. A memória física cresceu de 0,91 a 0,97 MiB na etapa, ante 12,9 MiB. O tempo de CPU caiu de 2,66 s para 0,92 a 0,97 s. Um lote de 8.192 arquivos levou 6,11 s e acrescentou 2,56 MiB. A preparação dos originais e a comparação externa do resultado ficaram fora da medição.

Cada arquivo e pasta de destino continua a ser sincronizado. O diário confirma os grupos no mesmo dispositivo antes da conferência final da árvore privada. Uma falha interrompe a operação antes da publicação. O teste de retomada também preservou o trecho de 18.874.505 bytes após o encerramento do processo.

### Compilação 175

**[M207 · Salvar os originais em uma pasta](../README.md#salvar-os-originais-em-uma-pasta).** O disco de edição exporta os originais locais de uma seleção, de uma lista salva ou do disco completo. A cópia inclui pastas e arquivos vazios. As edições atuais e as versões do servidor ficam separadas. O app verifica os blocos do original, o conteúdo copiado e a pasta completa antes de publicar com um nome livre.

Depois do encerramento forçado de um processo de teste, a [retomada](BUILD.md#retomada-dos-originais-em-uma-pasta-nova) reaproveitou 18.874.505 bytes do segundo arquivo. A troca desse arquivo por outro de conteúdo igual, um recibo alterado e um byte diferente impediram a retomada. Em seis protocolos e dois idiomas, a pasta com dois originais ficou intacta mesmo com alterações locais e remotas. O contador de requisições do Mountly permaneceu igual.

No M3 Max, a exportação de um original local recém-criado de 1 GiB mais 131 bytes levou 1,96 s no núcleo otimizado. A memória física cresceu 1 MiB entre o início e o fim da etapa. O maior RSS registrado no processo aumentou 1,47 MiB.

### Compilação 174

**[M206 · Estimar o espaço com poucos originais salvos](BUILD.md#conferência-de-versões-offline).** O disco inteiro pode calcular o que falta sem procurar um por um os arquivos ausentes. A partir de 512 entradas, o app lê a pasta duas vezes, com limite de uma entrada local por 32 itens do índice, até 512. Confere nomes e tamanhos e verifica de novo os arquivos encontrados. Em caso de dúvida, volta à consulta por caminho. A seleção, a preparação, a conferência de integridade e a indicação de disco pronto continuam usando consultas individuais.

No M3 Max, com 16 originais entre 100 mil arquivos, o núcleo otimizado levou 17 ms com tamanhos variados e 92 ms com tamanhos iguais na mediana de cinco execuções. As medições iniciais levaram 391 e 377 ms, respectivamente. A maior variação de memória física entre início e fim nessas dez amostras foi de 432 KiB. A medição usa arquivos locais recém-criados.

### Compilação 173

**[M205 · Conferir os originais no Mac](../README.md#conferir-os-originais-no-mac).** A conferência opcional lê apenas os originais locais do disco ou da seleção e confere também os blocos usados pelo Finder. O teste com dois arquivos em cada um dos seis protocolos preservou a edição local e não gerou requisições. Os [testes de integridade](BUILD.md#integridade-dos-originais-antes-de-ficar-offline) recusaram dez formas de dano e seis alterações durante a leitura. Uma tabela com um byte trocado impediu a confirmação mesmo quando a soma do arquivo inteiro estava correta.

Em uma leitura local de 1 GiB mais 131 bytes no M3 Max, o núcleo otimizado percorreu 4.097 blocos em 0,86 s com crescimento de 320 KiB de memória física. O arquivo havia sido escrito pouco antes e podia estar no cache do macOS. Com a leitura suspensa no laboratório, o painel ainda calculou espaço. Uma segunda conferência saiu da fila ao ser cancelada, e a primeira descartou o resultado após uma mudança nos recibos.

## RC9 · 30 de dezembro de 2026

A RC9 reúne as compilações 153 a 172 desde a RC7. A RC8 ficou em validação interna. O ensaio de memória acrescentado na compilação 172 mostrou que originais grandes podiam manter blocos anteriores na memória até o fim da operação. A correção acompanha a [conferência de listas ao conectar](../README.md#conferir-uma-lista-ao-montar), a comparação do conteúdo offline, o filtro das diferenças e a exportação para uma pasta nova.

### Compilação 172

**[M204 · Limitar a memória na leitura dos originais](BUILD.md#memória-ao-preparar-originais-grandes).** As leituras em sequência liberam objetos temporários do Foundation a cada bloco. A mesma rotina atende ao preparo de originais, à conferência de conteúdo, ao diário, à ampliação, aos pacotes do Mac, ao cache e à retomada. A leitura continua exigindo o tamanho e as verificações de integridade de cada operação.

Em depuração, preparar um original de 128 MiB mais 131 bytes elevou a memória física do processo em 127,7 MiB antes da correção e em 368 KiB na primeira repetição corrigida. No ensaio otimizado do núcleo em um M3 Max, com trechos distintos, o aumento na etapa de preparação foi de cerca de 400 KiB tanto com 128 MiB como com 1 GiB. No ensaio de 1 GiB, reler o original para conferir a soma acrescentou 768 KiB, gravar e conferir o diário acrescentou 928 KiB e ler os setores acrescentou 560 KiB. Os valores medem cada etapa isoladamente. O uso total do app depende também do disco, do cache e das demais transferências.

### Compilação 171

**[M203 · Abrir as diferenças pelo menu](../README.md#conferir-uma-lista-ao-montar).** Quando uma lista tem diferenças ou versões incertas, o menu exibe os totais e abre **Uso offline** na seleção conferida. O atalho usa o resultado em memória e valida a lista no Mac ao abrir. Os [seis protocolos](BUILD.md#conferência-de-uma-lista-na-reconexão) recusaram uma lista recriada com o mesmo nome e outros caminhos, sem outra consulta ao servidor.

### Compilação 170

**[M202 · Conferir uma lista ao montar](../README.md#conferir-uma-lista-ao-montar).** O usuário escolhe uma lista salva por disco de edição. O Mountly confere os metadados na montagem e na reconexão, guarda só o resumo e deixa a conexão disponível para o Finder. Não há consulta periódica. A preferência exige a mesma lista e o mesmo destino. A comparação do disco inteiro continua disponível separadamente.

No [teste de reconexão](BUILD.md#conferência-de-uma-lista-na-reconexão) em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3 local, foram duas requisições por disco, uma delas para reconectar. Cada consulta encontrou duas diferenças, ignorou o terceiro arquivo e preservou o rascunho local. Foram zero bytes de conteúdo de arquivos. Com rede restrita simulada, a consulta de metadados não fez requisições.

### Compilação 169

**[M201 · Liberar a conexão ao cancelar uma consulta offline](../README.md#conferir-as-versões-da-seleção-offline).** No ensaio WebDAV, o servidor segurou uma resposta antiga e o Finder solicitou a mesma pasta. A listagem do Finder ainda estava bloqueada após dois segundos em quatro cenários, três deles com o painel de conferência já cancelado. O leitor da comparação de conteúdo passou a atender também a consulta de metadados. Na primeira rodada após a mudança, a listagem em paralelo, o cancelamento normal, o cancelamento com a conexão auxiliar ocupada, o cancelamento com limite de banda e a troca de sessão terminaram em 5 a 7 ms, antes de liberar a resposta antiga. A nova listagem permaneceu no cache.

Nos [seis protocolos](BUILD.md#consultas-durante-a-troca-de-sessão), o cancelamento do leitor de metadados em uma resposta interrompida levou cerca de 3 ms no laboratório local. As consultas FTP e FTPS podem refazer uma listagem incompleta uma vez. A conferência usa uma conexão auxiliar somente quando o volume, a energia, a memória e o limite de conexões permitem.

### Compilação 168

**[M200 · Filtrar as diferenças por caminho](../README.md#salvar-diferenças-em-uma-pasta).** O seletor agora pesquisa o relatório inteiro, independentemente da página, e permite rever os marcados. A busca mantém os arquivos selecionados. Enquanto houver algum marcado fora do filtro, o botão de destino dá lugar a **Revisar marcados…**. A tela abre o painel apenas quando a seleção está visível no conjunto de resultados. Um filtro novo invalida o anterior.

Em depuração, pesquisar 100 mil caminhos levou de 160 a 229 ms fora da fila da interface. Marcar 11.111 resultados levou 4,7 ms. As medições do [ensaio local](BUILD.md#conferência-de-versões-offline) excluem a espera de 130 ms por digitação. O teste do menu procurou `relatorio` entre dois arquivos marcados. O app exigiu a revisão, limitou a seleção a `Relatório.txt` e salvou os seis bytes esperados sem tocar no rascunho.

## RC8 · Validação interna de 30 de dezembro de 2026

A RC8 reúne as compilações 153 a 167. A [comparação da seleção offline](../README.md#comparar-o-conteúdo-da-seleção-offline) estima as leituras antes de começar. Para preservar o rascunho e obter uma cópia independente, [salve a versão do servidor em um novo arquivo](../README.md#salvar-a-versão-do-servidor-sem-mexer-no-rascunho). O menu separa a conferência do progresso de cópia e responde à pausa de uma leitura sem dados. Para comparar vários arquivos de uma vez, [salve uma seleção](../README.md#salvar-e-reabrir-uma-seleção-offline) e [exporte as diferenças](../README.md#salvar-diferenças-em-uma-pasta) para uma pasta nova.

### Compilação 167

**[M199 · Pausa durante a cópia de pastas](../README.md#salvar-uma-pasta-offline).** O teste WebDAV retém a resposta de uma listagem por até 15 segundos. Na primeira versão, após os dois segundos de espera pela pausa ou pelo cancelamento, uma leitura de outro arquivo na mesma conexão ainda levava 13 segundos. Com a interrupção da consulta, essa leitura levou de 7 a 22 ms na primeira rodada corrigida. Os [seis protocolos diretos](BUILD.md#consultas-durante-a-troca-de-sessão) liberaram a conexão antes da resposta do servidor.

Na retomada, o Mountly descarta a árvore parcial e volta à raiz da seleção. Quando a pasta mudou de `Docs` para `docs`, a cópia parou antes do primeiro download. Nos cenários de pasta estável, a retomada deixou de percorrer a árvore duas vezes antes de transferir o arquivo. O teste confere a ordem exata das consultas e mantém a revisão final dos caminhos e dos arquivos locais.

### Compilação 166

**M198 · Consultas de um download pelo menu.** Agora os comandos de pausa e cancelamento também chegam à consulta inicial de um arquivo e à confirmação final. Ao retomar, o Mountly verifica a versão de novo. A proteção durante uma publicação remota continua independente desse mecanismo.

Em 12 rodadas com o servidor WebDAV local, o Mountly retirou 96 cópias da fila sem criar arquivos ou fazer pedidos extras. A operação que ocupava a fila permaneceu ativa. Nos 48 testes de pausa ou cancelamento dessa operação, a resposta levou de 5,1 a 6,4 ms. Listar e ler outro arquivo da mesma conexão levou de 1 a 2,9 ms, com a resposta anterior ainda retida pelo servidor.

Os [testes de listagem](BUILD.md#consultas-durante-a-troca-de-sessão) também interromperam o início da cópia nos seis protocolos diretos. Nenhum cancelamento mudou a sessão ou deixou arquivos parciais. O teste recuperou a listagem de 3.007 nomes e os bytes do último arquivo.

### Compilação 165

**[M197 · Pausar durante a consulta de versão](../README.md#salvar-a-versão-do-servidor-sem-mexer-no-rascunho).** Ao salvar um único arquivo do relatório offline, uma pausa seguida de retomada rápida permitia aceitar uma resposta anterior à pausa. O ensaio reproduziu a publicação da cópia já conferida em um nome novo, mesmo com a versão do servidor desatualizada. Os originais permaneceram intactos.

A consulta agora usa a mesma conferência de caminhos da exportação de uma pasta. O teste prende a resposta antes e depois da transferência. Pausar ou cancelar interrompe a espera e retomar exige uma nova listagem. A troca de versão impediu a publicação, inclusive quando a pausa terminou antes da liberação do servidor. Uma versão estável permitiu concluir com uma única leitura de conteúdo já comparado. Para um download comum sem identificador forte, uma pausa durante a verificação chegou a causar uma leitura completa extra. A retomada agora tem um único responsável pela nova tentativa. Os testes com arquivos de 128 KiB mais 7 bytes e de 4 MiB exigem uma transferência inicial, uma verificação interrompida e uma verificação completa ao retomar.

As [medições locais](BUILD.md#conferência-de-versões-offline) passaram de uma espera superior a dois segundos, encerrada pelo teste, para 5,1–31,5 ms em 48 pausas e cancelamentos. As 12 repetições de pausa e retomada imediatas exigiram outra listagem e recusaram a versão alterada. A pasta vizinha, aberta antes e depois da exportação, passou de duas consultas para uma. O teste inclui uma versão obsoleta na listagem em memória, bytes diferentes com o mesmo identificador e uma grafia que mudou só nas maiúsculas.

### Compilação 164

**[M196 · Salvar diferenças em uma pasta](../README.md#salvar-diferenças-em-uma-pasta).** A comparação offline agora permite escolher arquivos novos ou alterados e exportá-los de uma vez. A estimativa considera uma leitura quando a comparação já registrou o conteúdo e duas quando há apenas metadados. Os caminhos e as versões são conferidos no servidor antes de começar e antes de entregar a pasta. Uma pausa ou retomada pode exigir leituras extras.

Nos seis protocolos diretos do [laboratório](BUILD.md#conferência-de-versões-offline), os arquivos exportados conservaram os caminhos e o tráfego de conteúdo coincidiu com a estimativa. A primeira versão usava uma listagem antiga do Finder ao abrir um arquivo S3 e recusava uma versão já confirmada no servidor. A exportação agora abre o caminho exato da listagem nova, em uma leitura independente. Os testes incluem uma pasta de destino ocupada no último instante, uma alteração local de mesmo tamanho e respostas com bytes diferentes sob o mesmo identificador.

Em depuração, preparar um único caminho selecionado entre 100 mil passou de 16,5–18,7 ms para 0,22–0,30 ms. Preparar todos levou 613–624 ms. A conferência dos nomes na listagem inteira levou 194–217 ms para um selecionado e 354–401 ms para todos. O ensaio mede o processamento local fora da interface, sem transferência de conteúdo. As duas mil mudanças de seleção no modelo levaram menos de 1 ms.

### Compilação 163

**[M195 · Seleções offline salvas](../README.md#salvar-e-reabrir-uma-seleção-offline).** Guarde listas por nome no disco de edição e use uma lista para calcular o que falta baixar. A biblioteca só é consultada quando aberta. O formato registra os caminhos exatos, o tipo de cada item e a origem. Uma seleção com caminho incompatível é recusada por inteiro. A confirmação para remover uma lista mantém os originais, as alterações locais e os arquivos do servidor.

Nos seis protocolos diretos do [laboratório](BUILD.md#conferência-de-versões-offline), salvar, abrir e remover listas manteve os contadores de bytes e requisições inalterados. Marcar uma pasta e um dos arquivos dela contou os dados uma vez. Duas seleções reabriram sem credencial válida após expansões de 32 para 64 e 128 GiB. Cada imagem anterior e os objetos S3 originais permaneceram intactos.

Uma ejeção durante a espera na fila permitia alterar as listas antes de comunicar que o disco já estava indisponível. O teste reproduziu a falha com uma gravação e uma remoção. A nova validação do volume preservou os bytes da lista anterior. Passaram também a disputa de 12 gravações pelo mesmo nome, o cancelamento, a substituição do diretório e a alteração de um temporário por outro processo.

Em depuração, guardar 100.005 caminhos ocupou 2.389.218 bytes. A variação de memória do processo ao fim do ensaio passou de 33,9 MB no primeiro formato para 13,6 MB com os caminhos agrupados por tipo. Na última execução, salvar levou 181 ms, listar 3,7 ms e abrir 168 ms. A lista com uma única pasta ocupou 237 bytes e reabriu em 0,14 ms no mesmo índice. Essas medidas excluem o download de conteúdo.

### Compilação 162

**[M194 · Queda do canal de dados no FTP](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp).** Durante a validação da compilação 161, uma consulta FTPS implícita foi interrompida antes da primeira linha. Em uma reprodução com 288 interrupções, o servidor emitiu 426 nas 288. Em cinco operações FTPS, a biblioteca observou apenas 125 seguido de erro de recepção, sem bytes de listagem. Agora o cliente também reconhece a perda do canal após 125 ou 150 nessa condição. A consulta de diretório pode recomeçar em uma nova conexão uma única vez. As verificações dentro de uma publicação continuam sem repetição.

O laboratório interrompeu apenas a conexão de dados de mais 288 consultas, alternando as duas respostas iniciais. O servidor confirmou o segundo LIST, sem mutações, nos três modos. A bateria permanente passou de 36 para 44 condições por modo, com contagem independente das quedas provocadas. A versão anterior falhou nos três modos ao executar os casos novos. A correção passou nas 132 combinações.

Na listagem de pastas, o servidor de teste agora registra cada tentativa da mesma consulta separadamente. Os três modos de FTP recusaram duas interrupções seguidas, uma resposta truncada após a interrupção e a mesma resposta truncada na primeira tentativa. O cache só recebeu os itens da consulta completa seguinte.

### Compilação 161

**[M192 · Última releitura da cópia](BUILD.md#memória-durante-a-cópia-de-rede).** O macOS pediu mais 1 MiB ao terminar três de quatro cópias de 64 MiB e 113 bytes. Os arquivos estavam corretos, mas esse trecho voltou a trafegar pela rede. Agora o volume pode atender mais um bloco alinhado de 1 MiB pelo temporário verificado, por até 8 ms após a leitura completa. Exige uma releitura anterior, avanço no arquivo, mesmo caminho em bytes, sessão, metadados e versão forte. Nova abertura, alteração, ejeção ou fim do prazo invalidam o reaproveitamento. A liberação é pontual, inclusive quando a pasta fica ociosa.

No ensaio do volume de rede com WebDAV em loopback, dez repetições de 64 MiB e mais doze cópias de 16 a 512 MiB, todas com 113 bytes a mais, usaram um GET por arquivo. Na de 512 MiB, o aumento de pico de memória residente do processo foi de 3,56 MiB. Em outra leitura de 64 MiB com consultas de metadados, oito segundos de repouso consumiram 4,9 ms de CPU e zero requisições à origem. A medição exclui a memória dos outros processos e o espaço temporário em disco.

**[M193 · Movimentação protegida no WebDAV](BUILD.md#movimentação-protegida-de-arquivos-grandes).** Com 128 MiB e 113 bytes, o limite anterior de oito trechos podia impedir a movimentação mesmo com todos os bytes corretos. Agora cabem até 8.192 resumos de blocos alinhados entre os 512 nomes da montagem. Permanecem os limites de oito releituras simultâneas, oito intervalos irregulares por arquivo e o equivalente ao tamanho do arquivo em bytes distintos a conferir. O esgotamento, a expiração ou uma divergência exigem revisão.

O teste de 512 MiB e 113 bytes registrou 52 MiB de releituras locais, dois GETs na origem e um MOVE. A leitura independente antes do MOVE confere também os trechos repetidos. Uma edição de mesmo tamanho, horário e ETag preservou a origem. A perda da confirmação após o MOVE deixou o caso em revisão, sem repetição. O comprovante descreve os bytes entregues ao macOS. Apenas o laboratório conhece e confere o arquivo no destino.

**[M194 · Listagem FTP interrompida](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp).** Uma consulta após uma disputa de edição falhou com transferência parcial. O registro original não identifica a resposta final. O laboratório reproduziu a mesma mensagem com erro 18 e resposta 426 após uma linha válida com tamanho antigo. O cliente descarta todos os dados dessa resposta, encerra o canal e permite repetir uma vez a consulta de diretório. A nova tentativa respeita cancelamento e troca de sessão.

Passaram 36 condições em cada uma das três modalidades FTP. O servidor contou os comandos e conferiu os temporários. Interromper a leitura de um arquivo, o envio ou uma verificação após a reserva não repetiu a operação. Quatro rodadas de integridade passaram. A inspeção independente da criação e da substituição por outro cliente encontrou os bytes externos nos seis protocolos e as duas cópias esperadas nos cinco que usam renomeação.

**Concorrência no laboratório.** O histórico S3 e a comparação offline disputavam a única conexão auxiliar do mesmo servidor. As duas medições agora têm momentos separados e o ensaio força a disputa nos dois sentidos. Com a leitura parada no servidor, consultar a pasta levou 1,4 ms com a conexão auxiliar disponível e 1,4 ms com ela ocupada, em uma execução isolada. Na suíte completa, as mesmas consultas levaram 27 e 25 ms. As duas medições também passaram sob o Thread Sanitizer.

### Compilação 160

**[M191 · Espaço da seleção offline](BUILD.md#conferência-de-versões-offline).** O seletor fica acessível durante o cálculo do disco inteiro. Escolher um arquivo consulta a entrada correspondente. Escolher uma pasta aproveita o índice da imagem e verifica apenas os arquivos abrangidos. O painel conta cada original uma vez, inclusive quando a seleção contém a pasta e seus filhos.

Com 100 mil arquivos em uma pasta vizinha, identificar o que faltava levou entre 172 e 178 ms antes da mudança e entre 31 e 54 µs depois. A estimativa com a fila de leitura e a consulta de espaço livre levou de 36 a 47 µs. São medianas de cinco tentativas por seleção em compilação de depuração no mesmo Mac. O ensaio mede o cálculo local, sem o tempo de renderização do painel ou de transferência.

**Disco inteiro.** Em uma pasta de originais vazia, o custo da previsão de 100.001 arquivos caiu de 1,65 s e 62,5 MiB adicionais para 9 a 16 ms e até 160 KiB adicionais. Com um arquivo já presente, a verificação individual levou de 677 a 738 ms e até 224 KiB adicionais. As medições acima executaram o ensaio de espaço isoladamente. A memória é a diferença entre amostras do processo no início e no fim de cada cálculo. Esses valores dependem do armazenamento e da carga da máquina. O caminho rápido exige duas leituras da pasta vazia, identidade estável e ausência de recibos.

A fila de disco aceita cancelamento. Um teste manteve a fila do perfil S3 ocupada, cancelou uma prévia, invalidou outra por uma mudança nos recibos e pausou, retomou e cancelou uma preparação. A sessão continuou atendendo e nenhuma transferência começou antes da liberação da fila. Outra bateria rejeitou um link no lugar da pasta, original truncado, tamanho inválido e recibo sem conteúdo.

### Compilação 159

**[M190 · Interromper a conferência de uma cópia](BUILD.md#cancelamento-antes-do-primeiro-bloco).** A segunda leitura de arquivos sem versão forte podia continuar bloqueada depois do cancelamento. O laboratório reteve a resposta por dois segundos em arquivos de 128 KiB mais 7 bytes e 4 MiB. Com a correção, pausa e cancelamento foram observados entre 5 e 7 ms no ensaio isolado, com amostragem a cada 5 ms. Ao mudar o conteúdo após a pausa, o Mountly detectou a diferença e deixou o destino ausente. A mudança preserva as verificações posteriores a uma gravação no servidor.

O ensaio também interrompeu a preparação dos originais e a cópia de uma pasta antes de publicar os arquivos. Ao repetir, as duas operações terminaram com os bytes previstos. A retomada da pasta de um arquivo usou três pedidos de conteúdo em vez de quatro, contando a interrupção. A verificação do lote agora coordena a retomada.

**Custo de leitura em cache.** O [ensaio de consultas](BUILD.md#busca-e-cancelamento-da-fila) alternou a leitura normal e a usada pela navegação, com o mesmo índice S3 e arquivos em memória. Cada variante fez duas séries de 144 mil pares de consulta e leitura de nove bytes. As medianas por série foram de 15,67 e 15,28 µs na compilação 157 e de 15,21 e 15,30 µs com a mudança da 158. A memória física mediana ficou entre 12,2 e 12,4 MiB e não houve pedidos extras à rede. Os tempos medem o caminho interno em compilação otimizada.

### Compilação 158

**[M189 · Interromper a leitura de um arquivo pequeno](../README.md#interromper-uma-transferência-em-andamento).** No WebDAV local, com o primeiro bloco retido, a cópia de 4 MiB respondeu a Pausar e Cancelar em 6 ms. A de 128 KiB e 7 bytes continuava bloqueada após 2 segundos. Com a alteração, ambas liberaram a conexão em cerca de 5,5 ms no mesmo ensaio, com amostragem a cada 5 ms. Na bateria simultânea de 600 testes, a cópia menor levou 102 ms. O sinal acompanha só o pedido afetado. Quando uma cópia saiu de uma leitura compartilhada, o outro leitor recebeu os 113 bytes da faixa escolhida com uma única requisição.

Na [bateria dos seis protocolos](BUILD.md#cancelamento-antes-do-primeiro-bloco), o intervalo entre o cancelamento e a leitura completa de outro arquivo de 65.536 bytes foi de 0,7 a 9,1 ms no primeiro ensaio local. O servidor manteve o pedido anterior sem resposta até a verificação dos bytes. As medidas não incluem os tempos de rede de serviços externos.

### Compilação 157

**[M188 · Salvar a versão do servidor em outro arquivo](../README.md#salvar-a-versão-do-servidor-sem-mexer-no-rascunho).** A lista de diferenças em Uso offline permite obter uma cópia separada sem preparar o restante do disco. Se a comparação já leu o conteúdo, o resumo SHA-256 acompanha a seleção. Nos demais casos o Mountly pede duas leituras independentes do arquivo não vazio. A autorização é válida somente para a montagem, sessão, arquivo e pasta escolhidos. O conteúdo local temporário passa por outra conferência antes da publicação exclusiva.

Dois clientes locais alteraram o mesmo arquivo em S3, WebDAV, SFTP, FTP e FTPS explícito e implícito. O ensaio conferiu o tráfego, o nome ocupado, a sessão expirada e os bytes das duas versões. O laboratório WebDAV manteve o identificador e o tamanho em duas mudanças de conteúdo. Na primeira, o arquivo mudou depois da comparação. Na segunda, as respostas divergiram durante a exportação. A pasta de destino ficou vazia nos dois casos. A verificação vale para os bytes obtidos pelo Mountly. Ela não impede uma alteração posterior no servidor.

### Compilação 156

**[M187 · Pausa e cancelamento com o servidor em silêncio](../README.md#interromper-uma-transferência-em-andamento).** Uma leitura gerenciada ficava aguardando o primeiro bloco durante os dois segundos em que o laboratório reteve a resposta. Depois de separar o leitor da transferência, o painel podia parar a tarefa em 6 ms, mas a conexão continuava ocupada por cerca de um segundo. Ao avisar o transporte quando o último leitor sai, o tempo para liberar a conexão ficou em cerca de 5,5 ms no teste WebDAV local, com amostragem a cada 5 ms. A bateria de 598 testes registrou até 105 ms e a execução simultânea com Thread Sanitizer registrou 284 ms. Nenhum temporizador foi acrescentado ao aplicativo.

O [ensaio do canal de transferência](BUILD.md#cancelamento-antes-do-primeiro-bloco) manteve os servidores locais sem resposta e voltou a usar o mesmo canal para ler e conferir 65.536 bytes em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3. Inclui pausa breve e duas cópias em uma leitura. O outro destino continuou recebendo o conteúdo integral. Os tempos medem o laboratório local. A cobertura é do canal de transferência e não se estende a todas as consultas de metadados, leituras curtas ou envios.

### Compilação 155

**[M186 · Distinguir a preparação da resposta ao macOS](BUILD.md#atividade-da-leitura-nativa).** Um teste alterou o último byte da cópia temporária antes da conferência. O Mountly recusou o arquivo, mas o painel registrou 600.002 bytes lidos. Agora a preparação aparece separada e só o envio pela conexão local alimenta o contador do sistema. O indicador não confirma que o destino recebeu ou salvou um arquivo.

Em um volume de rede montado, três falhas de origem deixaram o contador em zero. Uma retomada de 8.388.721 bytes entregou o arquivo inteiro. Durante uma cópia de 128 MiB e 113 bytes, a consulta da pasta e a abertura de outro arquivo terminaram em 3,2 ms. O macOS pediu 1 MiB adicional do mesmo arquivo, atendido localmente. O servidor entregou o conteúdo desse arquivo uma vez. Os dois arquivos conferiram com os dados gerados. A memória física usada pelo processo de teste aumentou cerca de 3,05 MiB. Em 12 segundos de repouso com consultas locais de metadados, foram 2,8 ms de CPU e zero requisições à origem.

### Compilação 154

**[M185 · Progresso ao retomar uma cópia WebDAV](../README.md#retomar-uma-cópia-webdav).** O painel distingue a espera pela conexão, a conferência do trecho salvo e a transferência do restante. O total do volume conta uma única vez os bytes já gravados e suspende a previsão de término durante a espera. Quando o conteúdo salvo diverge do servidor, a mensagem orienta a salvar a outra versão com um nome novo. A conferência independe da atualização do painel.

### Compilação 153

**[M184 · Comparação de conteúdo da seleção offline](../README.md#comparar-o-conteúdo-da-seleção-offline).** A consulta de versões continua usando só metadados. Depois de conferir a estimativa, é possível ler o conteúdo dos arquivos selecionados. A comparação usa o original ou o último envio confirmado e deixa o rascunho em edição livre. As verificações em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3 local preservaram as alterações dos dois clientes e os arquivos fora da seleção.

Uma resposta de 128 KiB e 7 bytes foi retida no servidor durante a comparação. Uma consulta da pasta demorou 2,16 s com a leitura na fila principal do volume. Na repetição com uma conexão temporária, a consulta terminou em 1,24 ms e o cancelamento funcionou com o servidor ainda parado. A conexão respeita o limite de acessos por servidor, a disponibilidade de memória e a política de energia. Com uma consulta concorrente ocupando a conexão auxiliar, uma listagem demorou 2,04 s. Usando o canal de transferência existente, terminou em 0,99 ms no ensaio isolado e em 11 ms durante a bateria com servidores locais. Com limite de banda, os arquivos pequenos usam a fila do volume.

Em um [teste local do índice](BUILD.md#conferência-de-versões-offline) com 100 mil itens, uma única leitura de conteúdo bastou para comparar um item. O ensaio levou 0,57 s e acrescentou 7,1 MiB ao pico residente do processo de testes. As duas listagens já estavam na memória. A ordem mudou e um arquivo fora da seleção foi substituído entre as consultas. O teste mede o trabalho de comparação sem a latência de rede.

## RC7 · 30 de dezembro de 2026

A RC7 reúne as compilações 140 a 152. As nove entregas priorizadas na [comparação com outros aplicativos](CONCORRENTES.md#acompanhamento-após-a-pesquisa) chegaram à etapa de verificação. As contas externas de teste e duas máquinas físicas continuam pendentes para a 1.0.

### Compilação 152

**[M183 · Conferência WebDAV com o canal ocupado](BUILD.md#pausas-em-leituras-compartilhadas).** Um cliente que alterou os bytes e repetiu o ETag entre dois intervalos fez o verificador calcular um resumo que não correspondia a nenhuma versão do arquivo. Reproduzimos esse resultado em uma comparação e na conferência usada depois do envio. Agora ambas aguardam o canal para usar uma resposta contínua em arquivos grandes. A listagem continuou disponível durante a espera. O cancelamento e a troca de sessão retiraram os pedidos antes de consultar o servidor.

No teste de cópia dupla, uma alteração no primeiro byte na segunda leitura WebDAV impediu a publicação do destino atrasado. O destino que terminou antes conferiu com a origem. No ensaio de 16 MiB com canal ocupado, o S3 retomou na posição 786.432. O WebDAV releu desde o início e conferiu o prefixo.

### Compilação 151

**[M182 · Repouso do volume de rede](BUILD.md#memória-durante-a-cópia-de-rede).** O cliente WebDAV do Mac consultava repetidamente os metadados `._.` da raiz. Depois de vencer o cache, uma consulta dessas podia reabrir a conexão. O Mountly agora lembra se o nome estava ausente na última listagem completa, mesmo depois de soltar as entradas da pasta. Uma nova listagem da origem revê a informação. Uma atualização solicitada pelo usuário, uma alteração pela montagem ou uma troca de sessão a descarta.

Depois de copiar e conferir 536.871.025 bytes de um servidor local, observamos 125 segundos sem pedidos à origem. O processo Swift de teste gastou 3,2 ms de CPU nesse intervalo. O aumento do pico residente durante a cópia foi de 3,44 MiB. O sistema e o servidor de teste têm memória própria. Em outro ensaio, oito consultas explícitas do Mac ao volume montado também mantiveram a conexão fechada. Uma sequência de 32 consultas locais verificou a ausência sem depender do cache do macOS. O teste incluiu a criação de um arquivo real com o mesmo nome por outro cliente.

### Compilação 150

**[M180 · Retomada WebDAV](../README.md#retomar-uma-cópia-webdav).** Um segundo cliente mudou o arquivo sem alterar o tamanho nem o ETag. A versão anterior chegou a publicar uma cópia com partes das duas versões. A retomada agora compara a parte salva antes de anexar a parte que faltava. Os ensaios de pausa e reabertura recusaram a mudança, mantiveram o ponto de retomada e preservaram o destino existente. Uma nova cópia com outro nome conferiu com o conteúdo atualizado.

**[M181 · Uma resposta por arquivo](BUILD.md#memória-durante-a-cópia-de-rede).** O mesmo problema ocorreu em leituras sem interrupção, com um arquivo de 1 MiB e 113 bytes ou com cache no SSD. Os dois casos passaram a usar um único GET. Outra cópia grande pode aguardar o canal de leitura enquanto uma pequena consulta termina. Pausa, cancelamento e troca de sessão liberaram os pedidos em espera. A suíte com os servidores de teste registrou 581 testes. Os oito casos de retomada, concorrência e integridade passaram também com o Thread Sanitizer. Em uma verificação adicional, cancelar o pedido antes de o servidor liberar os bytes encerrou a leitura na origem e liberou a conexão para outro arquivo.

### Compilação 149

**[M179 · Interrupção da leitura no Finder](BUILD.md#interrupções-antes-da-abertura-no-mac).** Em um volume WebDAV de teste no macOS 27, uma origem interrompida fez uma leitura de 8.388.721 bytes terminar sem erro após apenas 1.114.112 bytes. O mesmo ocorreu com um servidor de teste sem o Mountly. A ponte agora prepara e confere o pedido antes de responder ao cliente nativo. O [tempo para abrir e o espaço temporário](../README.md#abertura-no-volume-de-rede) dependem do tamanho pedido pelo Mac.

Após uma queda, o WebDAV também compara o trecho inicial na segunda resposta. A abertura falhou nos ensaios de indisponibilidade, mudança de versão e conteúdo alterado sob o mesmo ETag. O destino ficou vazio e os arquivos remotos foram preservados. No ensaio de recuperação, todos os bytes conferiram. A consulta à pasta e a leitura de outro arquivo terminaram enquanto a origem mantinha a primeira transferência bloqueada. Na cópia com atraso, o servidor recebeu um único GET do arquivo, ante 16 em uma das reproduções anteriores. São medidas do laboratório local.

A suíte registrou 577 testes, incluindo os condicionais. Os 15 cenários com o cliente nativo passaram com o Thread Sanitizer e o executor cooperativo restrito. O ensaio de pouco espaço usou uma imagem descartável e recusou o preparo antes de receber o primeiro bloco. O teste do temporário detectou uma mudança de um byte no fim do arquivo.

### Compilação 148

**Duas cópias, uma leitura.** Um arquivo de 4 MiB foi salvo em dois destinos com um GET em S3 e um em WebDAV, tanto sob carga quanto na [medição separada](BUILD.md#uma-leitura-para-dois-destinos). Ao segurar um destino até o outro publicar, só o atrasado passou à leitura dos intervalos restantes. O diagnóstico registra essa transição em `paired_read_fallbacks` sem registrar nomes. O ensaio compara o conteúdo dos dois destinos e também cobre cancelamento, ocupação do nome e versão antiga.

A suíte com servidores locais registrou 573 testes, incluindo os condicionais. Os nove cenários do volume de rede e a recuperação de renomeações WebDAV passaram também com o Thread Sanitizer e o executor cooperativo restrito. Na cópia com a origem alterada sem mudar a ETag, o servidor não recebeu MOVE.

### Compilação 147

**FTPS implícito.** O ensaio local reproduziu uma queda da conexão antes do primeiro login. Quando o transporte identifica uma interrupção TCP nessa fase e não enviou comando nem recebeu resposta, o envio pode repetir uma única vez a consulta inicial do nome. O [servidor de teste](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp) observou duas conexões e um único envio. Uma segunda queda, um cancelamento, uma troca de sessão ou um certificado sem confiança impediram a publicação. Também passaram doze rodadas com oito clientes criando o mesmo arquivo.

**Confirmação enganosa no WebDAV.** Após a inclusão de `lockdiscovery`, um servidor simulado recusava uma consulta antes da etapa que deveria testar. O ensaio agora comprova que houve um único PUT condicional do temporário. Diante de um 204 sem conteúdo publicado, o cliente recusou a operação e conservou o arquivo local. O servidor não recebeu MOVE.

### Compilação 146

**[M178 · Arrastar entre volumes](../README.md#arrastar-arquivos-entre-volumes).** No Finder do macOS 27, os arrastes de um disco S3 de leitura sem modificador, com ⌥ e com ⌘ produziram três cópias locais de 25.165.841 bytes. Um processo independente conferiu cada arquivo depois da ejeção. A remoção solicitada diretamente ao sistema de arquivos retornou `EROFS`. Na colagem e no arraste, o painel lembra que só o Finder conhece o destino.

Ao cancelar uma cópia de 512 MiB pelo botão de parar, o Finder removeu o parcial após pedidos de 152 MiB. Com 128 MiB de origem e apenas 48 MiB de capacidade no destino, o nome apareceu com zero bytes enquanto o alerta de espaço estava aberto. Após a confirmação, o nome desapareceu. Não houve GET de conteúdo. Uma prova separada de troca de versão recusou a leitura após 17 MiB.

Com ⌘ no WebDAV gravável protegido, o servidor recebeu um único MOVE. O controlador excedeu o prazo de encerramento manual de dez minutos. Depois da desmontagem, conferimos separadamente os 8.388.721 bytes de cada cópia, local e retida no servidor. Os [cenários programáticos](BUILD.md#arraste-entre-volumes-no-finder) também exercitam a remoção, o erro após publicação e dois escritores.

**Correção de integridade.** O ensaio encontrou um servidor que repetia a ETag ao preservar tamanho e data. A edição do outro cliente podia sair do nome original e ir para a lixeira protegida. A ponte WebDAV com proteção ativa passou a resumir as leituras por conteúdo. A comparação usa a conferência que já ocorria antes do MOVE. No novo ensaio, a versão alterada ficou no lugar, a cópia local permaneceu íntegra e não houve MOVE. A proteção depende do cumprimento de `If-Match` e `Overwrite: F` pelo servidor na janela entre a última leitura e a alteração.

**Fim de arquivo no volume de rede.** No macOS 27.2.1, com o primeiro GET em andamento, o WebDAVFS pediu 1 MiB a partir do deslocamento 8.388.608. A ponte entregou uma resposta 206 com os 113 bytes válidos. O aplicativo recebeu 1 MiB nessa leitura e gravou 1.048.463 zeros extras, embora `stat` ainda indicasse o tamanho correto. A origem de teste permaneceu intacta. O [código aberto da Apple para leitura de intervalos](https://github.com/apple-oss-distributions/webdavfs/blob/main/webdav_fs.kextproj/webdav_fs.kmodproj/webdav_vnops.c#L1921-L2168) ajudou a orientar a reprodução. O comportamento foi medido no Mac.

A ponte de rede recusa a leitura nativa que ultrapassaria o fim com 416 e informa o tamanho do arquivo. Com a resposta nova, o cliente usou o GET em andamento. A cópia ficou idêntica com pausas de 110, 220 e 450 ms. A regra vale para todos os provedores que usam essa ponte. O disco local usa outro caminho. Para conferir o destino de uma cópia crítica pelo próprio Mountly, escolha **Salvar cópia offline…**.

**Releituras durante a cópia.** No WebDAV com escrita e exclusão protegida, a ponte confere também trechos que o sistema releu durante ou após o GET principal. A verificação percorre a leitura independente já prevista antes do MOVE. Mantém resumos para até 512 nomes por sessão, com até oito trechos distintos por arquivo nessa compilação (a [compilação 161](#compilação-161) amplia a cobertura de blocos alinhados) e no máximo o equivalente ao tamanho dele em bytes a conferir de novo. Um conflito ou limite de verificação pede revisão. Não há conteúdo dos arquivos guardado nesses resumos nem temporizador em repouso.

### Compilação 145

**[M176 · Renomear em lote](../README.md#renomear-arquivos-em-lote-no-webdav).** Prévia, conferência do conteúdo e confirmação única para até 256 arquivos de uma pasta WebDAV de rede com escrita. Cada MOVE pede a versão de origem e proíbe substituir o destino. A [recuperação por item](RECOVERY.md#conferir-uma-renomeação-webdav) permite conferir o servidor e salvar o original de uma mudança incerta. O histórico nunca repete comandos.

O [laboratório WebDAV](BUILD.md#renomeações-webdav-em-lote) interrompeu o processo após a confirmação do servidor e cortou outra conexão depois da segunda renomeação. Um processo independente reabriu os registros sem repetir o MOVE. O teste também revelou que um arquivo declarado vazio escapava da conferência e que um histórico truncado podia apresentar menos confirmações. O Mountly passou a exigir uma leitura condicional para o arquivo vazio e a registrar a contagem final separadamente.

A interrupção durante o download da cópia de segurança deixava um arquivo parcial em disco. Antes do primeiro MOVE de cada item, o Mountly agora pode remover esse arquivo se os bytes coincidirem com o trecho recebido. Uma alteração externa do arquivo impediu a limpeza no teste.

Ao segurar cada resposta por até dois segundos, uma listagem concorrente esperava 2,01 s nas duas etapas. Com o canal auxiliar, a listagem terminou em 6,6 ms durante uma leitura e 2,7 ms durante um MOVE. São amostras em loopback. Com limites de memória, energia, banda ou conexões, o volume pode usar a fila compartilhada. A confirmação não deixa uma conexão aberta enquanto a janela aguarda.

### Compilação 144

A preparação inicial da RC7 reuniu as compilações 140 a 143. É possível conferir as versões da seleção offline, consultar bloqueios no WebDAV, entrar diretamente no Dropbox e escolher uma biblioteca do SharePoint. Os dois novos acessos à nuvem são experimentais e permitem somente leitura.

Na compilação 143, a suíte local registrou 558 testes, incluindo casos condicionais. O laboratório do Dropbox executou quatro cenários também com o Thread Sanitizer e conferiu a interface em português e inglês. Os ensaios usaram serviços locais, credenciais fictícias e um disco temporário. A [validação de campo](BACKLOG.md) continua pendente.

### Compilação 143

**[M173 · Entrar diretamente no Dropbox](../README.md#entrar-no-dropbox).** O aplicativo oferece login com App key própria, PKCE e três permissões de leitura. Confere a identidade, guarda a credencial de renovação nas Chaves ao salvar e permite revogar o acesso de uma conexão ejetada. Um remoto já configurado no rclone continua independente. O acesso direto não usa o rclone. A opção ainda é experimental.

O [laboratório com servidor local](BUILD.md#login-direto-no-dropbox) registrou uma renovação para oito leitores simultâneos. Uma listagem terminou enquanto o servidor segurava a leitura do arquivo. O volume de rede recusou substituir, mover e excluir. O macOS reconheceu o disco local somente para leitura e copiou os 5.242.897 bytes sem diferença.

Cada trecho fica vinculado à revisão da listagem. Quatro casos de codificação inesperada passaram indevidamente durante o desenvolvimento. Agora tanto a leitura de trechos quanto a cópia progressiva recusam uma transformação do conteúdo ou codificações contraditórias antes de entregar bytes. Uma leitura inteira com hash disponível confere o conteúdo antes de liberar o último bloco. O laboratório também reproduziu a publicação indevida de uma cópia com um byte alterado após uma pausa. O Mountly agora valida o hash sobre os trechos reunidos antes de publicar, sem precisar baixar o arquivo outra vez. Os testes não confirmam o consentimento ou a expiração em contas reais.

### Compilação 142

**[M177 · Biblioteca do SharePoint](../README.md#biblioteca-do-sharepoint).** O login experimental em OneDrive permite escolher a unidade principal ou uma biblioteca por ID. A confirmação mostra conta, nome da biblioteca e endereço do site. A renovação e uma nova conexão de subpasta exigem a mesma identidade e unidade. A autorização para a biblioteca solicita leitura de arquivos acessíveis à conta, sem permissão de escrita. O escopo da unidade principal permanece o anterior.

O [ensaio local](BUILD.md) usa o rclone 1.76.1, respostas simuladas da Microsoft e uma configuração isolada. A validação com um ambiente corporativo real continua em M161. A janela de login também passou a reservar espaço para o cabeçalho e os botões quando o formulário é mais alto que a janela.

### Compilação 141

**[M175 · Conferir bloqueios WebDAV](../README.md#conferir-um-bloqueio-webdav).** O painel permite consultar o estado de um arquivo. Antes de alterar um arquivo existente, o Mountly confere novamente o bloqueio. Uma resposta incompleta interrompe a operação. A recusa explícita do método ou da propriedade mantém as proteções de versão.

O [teste com o WsgiDAV](BUILD.md#bloqueios-webdav-do-servidor) conferiu as duas corridas. O bloqueio anterior ao envio deixou a edição em recuperação. HTTP 423 durante o primeiro movimento preservou o original e manteve a publicação sem confirmação. O volume de rede também recusou mover, apagar e substituir um arquivo bloqueado, preservando os bytes recebidos. Com 512 vizinhos, a proteção acrescentou uma consulta individual, sem novas leituras de conteúdo. Os 16 casos de alteração ou falha na consulta da cópia anterior passaram.

### Compilação 140

**[M174 · Conferir versões de uma seleção offline](../README.md#conferir-as-versões-da-seleção-offline).** A ação em Uso offline consulta as pastas necessárias sem invalidar o cache de navegação do Finder. O relatório usa a versão indexada ou o último recibo confirmado. A falta de um identificador forte aparece como incerteza quando tamanho e data coincidem.

No [laboratório com discos de edição](BUILD.md#conferência-de-versões-offline), cada protocolo fez duas listagens, sem baixar bytes dos arquivos. Uma alteração remota, um arquivo novo e uma edição local concorrente foram preservados. O S3 também distinguiu versões do mesmo tamanho. A troca de sessão invalidou o resultado.

## RC6 · 30 de dezembro de 2026

### Compilação 139

Esta candidata reúne as compilações 133 a 138. O foco é conferir versões antes de gravar, encontrar arquivos por tipo e revisar uma seleção do Finder. Inclui a configuração de MinIO e os ajustes na liberação das cópias compartilhadas. A validação de campo com dois Macs e serviços externos continua no [roteiro da 1.0](BACKLOG.md).

Na compilação 138, a suíte local registrou 537 testes, incluindo casos condicionais. O laboratório de arraste foi executado em separado com MinIO e com a interface em português e inglês.

No [ensaio de repouso após uma leitura de 64 MiB](BUILD.md#repouso-após-ler-um-arquivo), a compilação otimizada com instrumentação manteve um disco montado por vez, sem envio automático. Cada observação durou aproximadamente 31 minutos. O processo registrou zero requisições e bytes remotos no intervalo, sem canais abertos, leituras ou escritas em disco.

| Servidor local | CPU média de um núcleo | Memória física inicial | Memória física final |
|---|---:|---:|---:|
| S3 | 0,0127% | 25,4 MiB | 24,8 MiB |
| SFTP | 0,0072% | 25,1 MiB | 24,9 MiB |

O custo dos serviços do macOS que atendem o disco é separado. A medição não inclui consultas externas do Finder, de indexadores ou de outros aplicativos.

O aplicativo instalado, sem volumes ativos, acumulou 0,104 s de CPU em 1.800 s de observação passiva. A memória física passou de 18,69 para 18,81 MiB e os contadores de leitura e escrita em disco ficaram zerados. A medição corresponde à instalação da RC6, separada dos processos de teste.

### Compilação 138

**[M172 · Arrastar itens do Finder](../README.md#arrastar-do-finder-para-uma-prévia).** A janela recebe arquivos e pastas do Mac. Atualizar a prévia conserva a seleção. O Mountly recusa mover originais e verifica a identidade da pasta e dos itens antes de permitir um envio. Apenas S3 em modo de rede com escrita oferece o envio dos itens novos.

A [verificação com MinIO e AppKit](BUILD.md#arraste-de-uma-seleção-local-para-o-mountly) cobriu as duas línguas e a prévia compacta. A seleção com um item inválido foi recusada por inteiro. O cliente independente encontrou os dois arquivos esperados e o objeto preexistente com os mesmos bytes de antes. A validação do arraste entre volumes no próprio Finder continua em M178.

### Compilação 137

**[M171 · Filtrar arquivos, pastas e extensões](../README.md#encontrar-um-arquivo-no-disco).** O filtro vale para uma pasta, o índice inteiro de um disco de leitura, o disco de edição e a seleção offline. Conta as correspondências antes de pular para a página pedida. Os resultados mantêm o caminho e a identidade do arquivo. O disco de edição continua verificando o item antes de mostrá-lo no Finder.

Os [ensaios locais](BUILD.md#busca-no-disco-de-edição) incluíram 531 testes, a interrupção de uma busca durante uma revisão, a busca com o servidor SFTP desligado e a inspeção dos painéis em português e inglês. O painel encontrou o rascunho local e não solicitou uma nova conexão.

Na execução otimizada deste Mac, chegar à última página por extensão no disco de edição com 100 mil arquivos levou 354 ms. A busca por caminho levou 62 ms. As duas buscas juntas acrescentaram 32 KiB à memória física medida. Em um catálogo S3 sintético de um milhão de objetos, a construção inicial levou 10,29 s, com 1.000 consultas locais ao simulador. Filtrar o índice pronto por extensão e obter a última página levou 179 ms. Nenhuma dessas buscas gerou pedidos de rede ou baixou conteúdo.

### Compilação 136

**[M169 · Leituras e gravações condicionais pelo Finder](BUILD.md#condições-de-versão-no-volume-de-rede).** O volume de rede valida as condições antes de servir intervalos ou autorizar o envio. A publicação confere novamente a versão sob o bloqueio de escrita. A alteração de outro cliente deixa os bytes recebidos disponíveis para recuperação. O cliente precisa informar a condição, e o servidor deve fornecer uma versão confiável.

O ensaio de demonstração reproduziu 13 falhas de verificação antes da mudança. Os 528 testes passaram após a correção. Com dois clientes independentes no mesmo Mac e servidores locais MinIO e WebDAV, a corrida entre a autorização e o envio preservou ambas as edições. Para uma versão conhecida, o S3 verificou o objeto por HEAD e o WebDAV consultou apenas o arquivo. A listagem dos vizinhos passou a ser refeita quando a versão mudou. O cliente nativo do Mac também interrompeu um envio concorrente no WebDAV e preservou o arquivo protegido na lixeira em ambos os serviços.

No disco de edição, o bloqueio de leitura durante a preparação de um envio termina mesmo após cancelamento ou se outro processo mantiver uma referência ao arquivo. O teste cobre os dois caminhos, com e sem cancelamento.

### Compilação 135

**[M170 · MinIO ou S3 compatível](../README.md#configurar-um-serviço-s3).** O assistente mostra o endereço da API, a porta e a região. Reabrir uma configuração manual conserva o destino. HTTPS é o padrão. HTTP exige seleção explícita e fica restrito ao próprio Mac. A troca do destino limpa as credenciais do formulário antes de qualquer consulta.

Os [ensaios](BUILD.md#editor-de-conexões-e-teste-s3) verificaram a troca de serviço, o descarte das chaves antigas, um prefixo com objetos, um vazio e a raiz do MinIO local. O painel passou em português e inglês nas larguras de 335 e 368 pontos. No servidor de medição com 20 mil objetos, o teste do prefixo recebeu 337 bytes de XML em uma consulta. A listagem completa recebeu 2.184.760 em 20 consultas.

A suíte passou com 524 testes. Na verificação da RC5, uma pasta de teste apareceu ocupada depois do fechamento de um bloqueio. O caso isolado e o grupo completo passaram na repetição. Foi possível reproduzir esse efeito com um processo filho que herdou a referência, sem confirmar a origem da ocorrência inicial. O teste agora usa a liberação explícita da sessão de edição e mantém uma referência duplicada durante a conferência.

### Compilação 134

**[M168 · Identidade de arquivos e versões](../Tests/MountCoreTests/EntryIdentityTests.swift).** A comparação padrão de strings no Swift pode considerar duas grafias Unicode iguais. Um nome no Finder ainda pode ser resolvido para a grafia que o servidor fornece. Depois dessa resolução, a identidade exige os bytes exatos do nome e do ETag, além de tamanho, tipo e data. A mesma regra vale em listas, valores opcionais, revalidação do cache e confirmação de renomeação. Também conferimos os bytes do identificador de versão do S3 e do [ETag em uma condição de alteração](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.1).

O ensaio reproduziu cinco comparações incorretas antes da mudança. A suíte passou com 522 testes, seguida por montagens com grafias acentuadas nos seis modos de transporte e trocas de nomes ou pastas durante confirmação, cópia e entrega. A recuperação no S3 e WebDAV ainda reteve as versões anteriores, inclusive depois de uma resposta perdida.

### Compilação 133

**[M167 · Cópia anterior no WebDAV](BUILD.md#identificador-repetido-no-webdav).** Depois de mover o original, o Mountly pede somente os metadados da cópia pelo nome exato, com resposta limitada a 64 KiB. A versão informada antes da renomeação pode ter mudado. A confirmação exige os bytes do original. A verificação final continua a listar a pasta inteira, com os dois arquivos, o destino e os sinais de outro editor.

No [mesmo cenário da compilação 132](#compilação-132), com 512 vizinhos e três rodadas, uma leitura da pasta virou uma consulta individual. A primeira substituição recebeu 1.430.604 bytes de XML em 1,011 s e a segunda recebeu 1.254.844 em 0,944 s, pelas medianas. O número de requisições e as cinco leituras de conteúdo permaneceram iguais.

No [ensaio de 16 casos](../scripts/dav_backup_lab.py), somente as respostas HTTP 405 e 501 ativaram a leitura da pasta como alternativa. Erro de rede ou informação ambígua não autoriza a publicação do arquivo novo. Cada falha manteve a edição local. A recuperação usou uma nova listagem e verificou novamente o original antes de restaurá-lo. A chegada de outro arquivo ao nome final impediu tanto a publicação quanto a restauração. O ensaio com mais de 12 MiB também recusou alterações no último trecho do temporário e da cópia anterior em SFTP, FTP, FTPS explícito, FTPS implícito e WebDAV. A repetição de M17 no MinIO preservou as 197 edições perdedoras em 2.000 operações com 48 interrupções.

## RC5 · 30 de dezembro de 2026

### Compilação 132

**[M166 · Menos metadados WebDAV](BUILD.md#teste-webdav-e-índice-provisório).** Ao listar ou conferir um arquivo, o Mountly pede tipo, tamanho, última alteração e ETag. Comparamos os quatro campos de 2.002 itens em servidores locais, inclusive uma pasta com espaço, acento e `&`. Os valores coincidiram com os da consulta padrão nas três rodadas. O XML recebido caiu de 1.641.508 para 696.702 bytes no WsgiDAV e de 1.259.699 para 651.528 bytes no rclone.

**Respostas contraditórias.** Antes da correção, 11 variações passaram pelo leitor, incluindo uma propriedade com dois resultados incompatíveis na mesma resposta, tipo de recurso negado com tamanho disponível e arquivo com barra final. Agora uma falha invalida a resposta inteira. Data e ETag indisponíveis são opcionais para a listagem, e um ETag recusado não autoriza substituir o arquivo. O ensaio com 8.065 entradas recusou o item errado, a resposta cortada, a duplicata e os três tipos de resposta parcial. A cópia de 10 mil arquivos retomou depois do item 8 mil com as duas edições preservadas.

**[Substituição no disco de edição](BUILD.md#identificador-repetido-no-webdav).** Medianas de três rodadas em Debug por versão no M3 Max, com WsgiDAV em loopback, 512 vizinhos vazios, arquivo de 4 MiB menos 127 bytes e atraso de 80 ms por GET. Os totais de XML incluem as listagens da operação, sem cabeçalhos HTTP. Os tempos são locais.

| Publicação | Propriedades | Listagens | XML enviado | XML recebido | Duração |
|---|---|---:|---:|---:|---:|
| Primeira | Padrão | 9 | 0 | 3.804.073 | 1,374 s |
| Primeira | Quatro | 9 | 981 | 1.609.073 | 1,068 s |
| Segunda | Padrão | 8 | 0 | 3.389.224 | 1,277 s |
| Segunda | Quatro | 8 | 872 | 1.433.706 | 1,005 s |

As cinco leituras de conteúdo somaram os mesmos 20.970.885 bytes por substituição. Os vizinhos e as duas versões anteriores permaneceram intactos. A alteração externa de um byte com a mesma data, tamanho e ETag impediu a primeira renomeação. Em separado, M17 repetiu as 2.000 operações no MinIO. Os dois processos preservaram as 197 edições perdedoras. Houve 48 interrupções e nenhum PUT duplicado.

### Compilação 131

**[M165 · Teste da pasta WebDAV](../README.md#testar-uma-pasta-webdav).** O editor pede apenas `resourcetype` da pasta selecionada. O corpo XML é fixo e o cliente limita a resposta a 64 KiB. A consulta não alimenta o índice do Finder. Listar arquivos, baixar um conteúdo ou escrever requer permissões que esse resultado não comprova.

**Correção da listagem.** Reproduzimos cinco casos em que uma resposta inválida virava pasta vazia. O servidor identificava o diretório como arquivo, devolvia um caminho Unicode com bytes diferentes, duplicava o diretório ou o tipo de recurso, ou enviava um estado HTTP malformado. Agora uma resposta sobre a própria pasta precisa identificá-la como coleção uma única vez. Antes de resolver o endereço, o cliente recusa [segmentos de ponto e ponto duplo](https://www.rfc-editor.org/rfc/rfc4918.html#section-8.3). A verificação rápida coincidiu com a leitura completa dos componentes em 270 combinações de endereços, incluindo nomes ocultos e escapes percentuais.

**[Custo do teste e integridade do índice](BUILD.md#teste-webdav-e-índice-provisório).** Medianas de três execuções em Release num M3 Max com 100 mil arquivos e 20 ms de atraso em cada consulta local. A consulta curta foi executada primeiro. Cada linha contabiliza o aumento sobre a marca anterior de memória residente.

| Operação | XML recebido | Duração | CPU | Aumento do pico |
|---|---:|---:|---:|---:|
| Listagem completa | 24.400.263 bytes | 1,271 s | 1.247 ms | 51,4 MiB |
| Teste do editor | 264 bytes | 35,2 ms | 3,24 ms | 5,8 MiB |

A separação de todos os caminhos para conferir os componentes elevou o tempo da listagem de 1,227 s para 1,351 s. Limitar essa etapa aos caminhos que podem conter esses segmentos recuperou 80 ms na mediana, com as mesmas verificações. O cancelamento fechou a consulta bloqueada sem interromper a outra sessão. O laboratório também entregou 4.096 nomes novos antes de uma resposta inválida sobre a pasta. As 16 páginas provisórias foram descartadas e o índice anterior continuou disponível. O ensaio de gravação com identificador repetido preservou as duas versões anteriores e bloqueou a troca depois de uma mudança externa. A suíte padrão passou com 518 testes. O ensaio de rede e a conferência de caminhos também passaram com o Thread Sanitizer.

### Compilação 130

**[M164 · Remoção de login após renovação](BUILD.md#login-guiado-sem-contas-reais).** Se uma sessão do rclone regravasse o arquivo criptografado, a remoção posterior do perfil deixava a configuração no disco. Reproduzimos o problema com uma troca atômica em pasta temporária. Após confirmar a alteração nas Chaves do Mac, o aplicativo verifica a configuração renovada em segundo plano. Exige a chave original, uma única conexão com o nome e o tipo esperados e o mesmo arquivo antes e depois da consulta. Não atualiza o perfil nem chama o provedor.

Uma troca de arquivo com os mesmos bytes durante a consulta preservou o substituto. A remoção também respeitou links, uma chave diferente, falta do executável e um login ainda em uso. Com o auxiliar retido, a chamada inicial devolveu o controle ao ator principal em 0,063 a 0,081 ms em três execuções locais em Debug. As janelas de login passaram nos dois idiomas com respostas simuladas. A suíte padrão passou com 514 testes e o Thread Sanitizer com 40 testes dirigidos. A validação dos provedores com contas reais permanece aberta.

### Compilação 129

**[M163 · Identidade SSH](../README.md#conferir-a-identidade-ssh).** O editor SFTP mostra o caminho de `known_hosts` e o nome esperado para a porta. O teste permite copiar a impressão digital SHA-256 e distingue chave desconhecida, chave alterada, arquivo ausente e login recusado. Ele recusa a conexão antes do login se a identidade divergir ou se não conseguir exibir uma impressão digital consistente. A montagem continua usando a verificação estrita da biblioteca. O Mountly não grava uma chave nova. A frase de proteção de uma chave privada não vai para o campo de senha do servidor.

**[Dois servidores com o mesmo endereço](BUILD.md#identidade-ssh-e-troca-do-servidor-com-edição-aberta).** O servidor foi substituído com uma edição local aberta. A nova máquina recebeu duas conexões e nenhum login. Os arquivos dos dois servidores ficaram intactos. Depois da ejeção, a reabertura offline preservou os bytes editados no disco e na pendência. A volta do servidor original permitiu a leitura sem reenvio automático. O mesmo cenário passou com o Thread Sanitizer.

**Compatibilidade verificada.** O servidor AsyncSSH registrou um login por senha e um com chave Ed25519 protegida no formato OpenSSH. A mesma pilha local, libcurl 8.24.0 com libssh2 1.11.1, recusou o exemplo Ed25519 cifrado em PKCS#8. O aviso de login com chave agora inclui a conferência do formato. Não foram usados arquivos pessoais.

### Compilação 128

**[M162 · Prévia e teste do destino S3](../README.md#configurar-um-serviço-s3).** A configuração oferece Amazon S3, Cloudflare R2, Backblaze B2 e Wasabi. A prévia mostra endereço, região, bucket e prefixo. Trocar de servidor, região, porta ou forma de autenticação limpa as credenciais no mesmo passo que modifica o formulário, desliga a montagem automática e volta a somente leitura. Cancelar preserva a configuração original. A opção manual continua disponível.

**Proteção das alterações locais.** Reproduzimos uma troca indevida entre dois caminhos visualmente iguais com bytes diferentes. A gravação do perfil agora usa a mesma identificação da recuperação. Dentro do bloqueio da lista de conexões, antes de alterar o registro ou as credenciais salvas, o Mountly verifica se há envios pendentes, um disco de edição ou arquivos que sobraram sem o índice. A simulação com `writes.shadow` preservou os dados mesmo sem `base.plist`. Renomear o volume ou atualizar um segredo para o mesmo destino continua permitido. A prévia de lotes S3 mantém o fluxo de confirmação separado.

**[Custo do teste](BUILD.md#editor-de-conexões-e-teste-s3).** Três execuções em Release, 100 mil objetos e 20 ms de atraso local por página. Tempos e aumentos do pico de memória do processo são medianas. A consulta curta foi medida primeiro.

| Operação | Consultas | XML recebido | Tempo | CPU | Aumento do pico |
|---|---:|---:|---:|---:|---:|
| Listagem completa anterior | 100 | 10.924.040 bytes | 3,78 s | 839 ms | 65,7 MiB |
| Teste de leitura do editor | 1 | 337 bytes | 33,7 ms | 4,7 ms | 6,4 MiB |

A consulta ficou restrita ao prefixo, sem download dos objetos e sem escrita. O cancelamento fechou a conexão bloqueada, e outra sessão do mesmo perfil continuou lendo. Uma resposta com o nome de outro bucket passou a ser rejeitada também nas listagens normais. O laboratório local passou com Moto, MinIO e rclone para S3, além de SFTP, FTP, FTPS explícito e implícito e WebDAV. Não foram usadas contas comerciais.

**Interface.** O símbolo de explorar pastas faltava no sistema. A pasta voltou a aparecer e a preparação da release verifica os símbolos no AppKit. A repetição rápida de um teste podia deixar o botão ocupado sem iniciar a nova consulta. O botão agora inicia a tarefa diretamente. Em português e inglês, 24 sequências em janelas ocultas de 335 e 368 pontos confirmaram a repetição, o descarte de respostas antigas e o cancelamento ao fechar. Passaram 504 testes padrão e 60 cenários de expansão de limites.

### Compilação 127

**[M161 · Primeiro login pela interface](BUILD.md#login-guiado-sem-contas-reais).** O fluxo experimental para Google Drive e OneDrive abre uma janela independente da barra de menus. A confirmação mostra o endereço devolvido pelo provedor. O Mountly confere a identidade antes de trocar as credenciais e preserva a configuração anterior até a gravação nas Chaves. Um perfil de subpasta exige autorização independente da mesma conta.

O teste com o rclone 1.76.1 chegou ao pedido de autorização manual dos dois provedores sem abrir o navegador. A confirmação de conta, a listagem e a leitura de um trecho do arquivo usaram respostas simuladas. O teste de cancelamento detectou inicialmente resíduos quando o rclone trocava o arquivo logo antes da interrupção. A correção reconhece a nova versão pela chave da tentativa. A limpeza preservou substituições externas, arquivos alterados e links. O fluxo segue experimental até validar contas reais e a renovação nos provedores.

Os 494 testes padrão passaram. Em português e inglês, a janela oculta confirmou o início explícito, o cancelamento, uma falha seguida de nova tentativa, a aceitação da conta e o fechamento durante o login. O rascunho não foi salvo automaticamente. As 60 verificações de rolagem do editor continuaram passando.

### Compilação 126

**[M160 · Escolher um remoto já configurado](BUILD.md#remotos-do-rclone).** No editor, a lista de Google Drive, Dropbox, OneDrive ou rclone crypt aparece sob demanda. O usuário pode filtrar nomes, avançar de cinco em cinco e voltar à entrada manual. A consulta local tem prazo de oito segundos e limite de 1 MiB. O processo termina ao concluir ou cancelar. O Mountly descarta respostas atrasadas, nomes ambíguos e opções de outros provedores. A montagem verifica novamente a grafia exata e o tipo.

Com o seletor aberto, Esc volta ao formulário e Enter não salva a conta anterior. Testar a conexão e explorar pastas ficam indisponíveis até fechar a lista. Em português e inglês, o teste de interface cobriu larguras de 305 e 338 pontos sem iniciar a consulta ao abrir o formulário. A verificação de rolagem passou em 60 combinações de protocolo, idioma e tamanho de janela. Os ensaios usaram nomes fictícios e dispensaram contas reais.

## RC4 · 29 de dezembro de 2026

### Compilação 125

**[M159 · Revisar alterações em pastas grandes](BUILD.md#busca-no-disco-de-edição).** A lista inicial de alterações usa `getattrlistbulk` em pastas com pelo menos 128 entradas. A consulta em lote precisa corresponder, nome por nome e byte por byte, a duas enumerações independentes. Somente arquivos regulares no mesmo volume e sem aviso de edição podem ser descartados pela comparação rápida de tamanho e data. O Mountly ainda verifica os demais individualmente. Dados inconsistentes interrompem a lista. Se a operação em lote não estiver disponível, a revisão volta à consulta individual. Nenhuma autorização de envio ou ejeção usa esse atalho.

No M3 Max, uma pasta exFAT com 100 mil arquivos recebeu um documento local e uma renomeação após o encerramento do servidor S3 de teste. A medição em modo de produção começa depois de montar o disco e pesquisar os nomes. Termina quando o painel obtém a lista de candidatos. Os dois caminhos localizaram a mesma edição, sem ler o conteúdo dos objetos nem fazer novas requisições.

| Leitura de metadados | Duração | CPU do processo |
| --- | ---: | ---: |
| Individual, uma execução | 497,605 s | 10,026 s |
| Em lote, três execuções | 238,5 a 245,0 ms | 127,2 a 129,5 ms |
| Em lote, mediana | 239,0 ms | 127,8 ms |
| Em lote, cada arquivo com data distinta | 239,8 ms | 128,3 ms |

Nas três execuções em lote, a memória física atribuída ao processo aumentou de 2,25 a 2,28 MiB durante a revisão. O pico de memória residente já atingido pelo processo não aumentou. O ensaio mede a lista de metadados de uma pasta grande com uma só alteração. Não mede o tempo de montagem, transferência ou comparação de todos os bytes.

Um segundo ensaio substituiu um arquivo do disco mantendo tamanho e data. Com o aviso de edição na fila, a revisão mostrou o arquivo e a conferência individual identificou os novos bytes. A pendência continuou na fila. Em APFS, os atributos de 850 arquivos foram comparados com consultas individuais. Os testes incluem tamanhos nulos, nomes acentuados, links, registros truncados, duplicatas, troca da pasta, cancelamento e leitura parcial.

Os 471 testes padrão passaram. Com o Thread Sanitizer, passaram 22 testes direcionados e o ensaio do disco montado com 2.048 entradas, incluindo cancelamento e edições concorrentes. A ferramenta não registrou corrida nesses cenários.

### Compilação 124

**[M158 · Continuar trabalhando durante a revisão](BUILD.md#busca-no-disco-de-edição).** A lista inicial de alterações usa uma fila criada no primeiro pedido. **Cancelar**, trocar de aba e escolher um arquivo interrompem a leitura. Uma resposta antiga não pode substituir outra lista. A sessão confere a conexão, a raiz do disco, as versões e a revisão da fila de pendências antes de mostrar o resultado. O painel precisa conferir os bytes dos arquivos selecionados para pedir autorização de envio.

No disco exFAT com 2.048 objetos e o servidor S3 local desligado, a leitura inicial dos metadados demorou 222 ms em depuração. Ao segurar a pasta aberta, a busca e a revisão de um único arquivo antes aguardavam o limite artificial de 6 s. Agora as duas operações terminaram em 8,5 ms com a pasta ainda retida. O ensaio registra outra edição no mesmo caminho, recusa a lista antiga e conserva o evento mais recente após cancelamento e nova leitura. Nenhum desses passos consultou o servidor.

Com 100 mil arquivos na mesma pasta, a leitura dos atributos individuais levou mais de oito minutos. A amostragem encontrou consultas do sistema de arquivos ao construir o caminho de cada item. Veja o resultado da [leitura em lote](#compilação-125).

### Compilação 123

**[M157 · Buscar no disco de edição](../README.md#encontrar-um-arquivo-no-disco).** A busca lê os nomes do disco montado sob demanda, sem criar um segundo índice. Aceita nome, extensão e caminho, ignora diferenças de acento e caixa e inclui arquivos novos ou renomeados neste Mac. Mostra no máximo 60 itens por página. Os resultados servem apenas para localização e cópia do caminho. Antes de uma ação o Mountly confere a sessão, a pasta, o nome atual, o identificador do arquivo, o tamanho e as datas.

No [ensaio com 100 mil objetos](BUILD.md#busca-no-disco-de-edição), o servidor S3 de teste encerrou a escuta após entregar 100 páginas do índice. O teste gravou um documento novo, mudou seu nome e conferiu a recusa da seleção anterior. Com o disco de edição montado em exFAT, a última página de `.BIN` levou 350 ms e a consulta `SAO PAULO/revisao` encontrou `São Paulo/Revisão.txt` em 63 ms. As duas consultas juntas usaram 49,8 ms de CPU. A memória física entre as duas amostras aumentou 16 KiB, sem novo pico de RSS. Esses valores medem uma execução local e excluem montagem e renderização do painel.

O teste de 2.048 itens interrompeu a busca com a pasta aberta. A revisão de um arquivo local terminou enquanto a busca estava suspensa. O cancelamento e a nova tentativa passaram. Em SFTP, a busca encontrou o rascunho depois da ejeção, do desligamento do servidor e da remontagem offline, nas duas traduções. Nenhuma consulta fez uma requisição de rede. A leitura de conteúdo pelo Finder é uma operação separada.

A revisão da busca inclui links simbólicos, substituição da raiz, mudança de caixa no nome da pasta, troca de arquivo pelo mesmo tamanho, cancelamento e caminhos com 128 componentes. A listagem é uma amostra do momento. A revisão para envio continua a conferir a pasta em duas passagens e vincular os itens selecionados ao conteúdo.

**Distribuição.** Os executáveis enviados aos usuários deixam de incluir os caminhos locais do ambiente de compilação. O arquivo de verificação do DMG usa apenas o nome do download. [Preparar um download público](BUILD.md#preparar-um-download-público).

## Após a RC3 · 29 de dezembro de 2026

### Compilação 122

**[M12 e M45 · Leitura pelo disco SFTP](BUILD.md#repouso-após-ler-um-arquivo).** No modo automático, o disco local somente para leitura pode manter inteiro um pedido de 2 MiB do macOS. Dividir pedidos simultâneos em duas metades criava lacunas na fila. Agora o Mountly pode atender até 8 MiB contíguos por abertura quando o orçamento permite. Cada trecho tem um leitor esperando. Em SFTP sem versão forte o Mountly continua sem antecipar conteúdo, sem guardar esses bytes para leituras futuras e sem incluir um novo leitor numa transferência já iniciada.

Com o mesmo processo no M3 Max, alternei quatro leituras com janela fixa de 512 KiB e quatro no modo automático. Cada uma montou um disco oculto em loopback, leu 128 MiB e conferiu o SHA-256. Com 15 ms de atraso por abertura do arquivo no servidor SFTP, as medianas foram de 3,012 s e 1,518 s. A CPU do Mountly passou de 556 para 491 ms. O servidor registrou de 114 a 119 aberturas com a janela fixa e de 32 a 33 no modo automático. As medianas de dados repetidos no servidor foram de 3,35 e 0,99 MiB. Em todos os casos o Mountly recebeu exatamente 134.217.728 bytes.

Em uma segunda série de oito cópias sem o atraso adicional, a mediana de duração passou de 1,049 s para 0,962 s e a de CPU, de 502 para 482 ms. Esta série usou intervalos curtos entre as montagens para medir a leitura. As conexões podiam continuar abertas nesses intervalos.

O maior custo físico do processo na primeira série foi de 33,27 MiB. Após os 35 s de espera por montagem, a memória ficou entre 24,38 e 25,08 MiB. Nos 68,2 s da última janela, a CPU consumiu 0,0016% de um núcleo. Nas oito janelas não houve requisição remota, conexão SSH, bloco em cache, leitura de disco ou escrita física ou lógica do app.

Em oito execuções alternadas, uma por processo, comparei as compilações 121 e 122, ambas no modo automático com 15 ms por abertura. A mediana passou de 2,941 s para 1,476 s e o tempo de CPU do app, de 517 para 483 ms. O pico físico mediano do processo subiu de 27,71 para 33,66 MiB. A 122 terminou mais cedo, consumiu menos CPU e atingiu um pico maior nos quatro pares. Esses números incluem a verificação externa no tempo total e valem para o servidor local de teste.

A [bateria com quatro leitores SFTP](BUILD.md#falhas-de-leitura-sftp) encerrou a transferência sem entregar nenhum dos quatro trechos quando o arquivo terminou cedo, o servidor omitiu um byte, uma resposta intermediária veio curta, a conexão caiu ou a sessão foi trocada. O cancelamento de um leitor permitiu entregar os outros três. Cada nova tentativa abriu o arquivo uma vez e conferiu os oito blocos. Os contadores registraram uma falha por transferência interrompida pelo serviço, nenhuma por troca de sessão ou cancelamento e zero falhas consecutivas após a recuperação.

Os 460 testes gerais passaram. Oito testes de leitura e orçamento passaram também com o executor cooperativo restrito e com Thread Sanitizer. A bateria inclui pedidos fora de ordem, cancelamento no meio da sequência e dois leitores pedindo o mesmo intervalo SFTP em momentos distintos.

Na [medição de consultas em cache](BUILD.md#busca-e-cancelamento-da-fila), os 144 mil pares de consulta de atributos e leitura de nove bytes dispensaram o acesso à rede. As medianas de seis rodadas de 12 mil pares foram de 15,04 µs na fila normal e 15,08 µs no caminho de navegação.

### Compilação 121

**[M143 · Resposta de conclusão antecipada em FTP](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp).** Na execução do GitHub da compilação 119, a conexão que enviou o original recebeu a confirmação. Uma conexão nova, aberta para consultar o nome antes de editar, recebeu `200` após `TYPE` e `226` antes de o servidor processar `LIST`. A consulta falhou sem dados. O log não estabelece por que o servidor enviou a resposta nessa ordem.

O laboratório reproduziu a sequência nos três modos de FTP. O libcurl indicou erro 19 tanto nessa situação quanto ao receber uma recusa 550. A correção usa a combinação de erro 19, resposta 226 e zero bytes em uma listagem comum. O canal falho é descartado. A consulta de pasta pode recomeçar uma vez depois de conferir a sessão e o cancelamento. O caminho de envio já autorizava uma segunda consulta inicial antes de reservar o nome. Nada reexecuta a gravação.

Os 75 casos de abertura passaram em execução normal, com o conjunto de tarefas cooperativas restrito e com o Thread Sanitizer. Os 48 cortes durante a substituição passaram também com o verificador de concorrência. Houve 96 substituições adicionais com outra conexão encerrando uma leitura parcial. O servidor confirmou a reutilização da sessão original nas 96 inspeções de resultado. Em 80 leituras até o fim por modalidade, cada servidor registrou um único login. Os 458 testes da suíte geral e os 12 de integridade com MinIO também passaram.

### Compilação 120

**[M12 · Revisão de desempenho](BUILD.md#medir-o-aplicativo-instalado).** Mac com M3 Max, 36 GiB, macOS 27.2.1 e Swift 6.4.4. Observei o aplicativo instalado sem discos montados, com o menu fechado. Em 720,07 s a compilação 112 gastou 140 ms de CPU. Em 1.200,14 s a 116 gastou 53 ms, ou 0,0044% de um núcleo. Na segunda janela o custo físico foi de 18,44 a 18,50 MiB, com dez despertares por interrupção, zero despertares do pacote e zero bytes de leitura ou escrita em disco. São janelas diferentes, com outras tarefas no Mac. A diferença de CPU entre elas não demonstra ganho de velocidade.

Em oito execuções alternadas de `scripts/scale.py`, quatro por compilação, o serviço SFTP local atrasou cada abertura em 15 ms. A leitura de 4 KiB na posição de 50 GiB de um arquivo esparso trouxe um único intervalo de 16 KiB. As medianas foram 21,58 ms na 112 e 21,59 ms na 119. A cópia sequencial de 128 MiB passou de 48,8 a 47,9 MiB/s pelo disco local com janela fixa, de 215,4 a 215,6 MiB/s pelo volume de rede e de 122,0 a 121,5 MiB/s pela transferência direta. O disco de 100 mil nomes montou em 2,42 e 2,37 s. A enumeração levou 145 e 144 ms. O pico de RSS do teste, que inclui o leitor da pasta, ficou em 241 e 240 MiB.

Uma montagem simples demorou 871 ms na primeira série. Repeti com `MOUNTLY_LOCAL_TEST=1 MOUNTLY_FAST_TEST=1 MOUNTLY_OPEN_MS=15` em mais 16 execuções alternadas. A mediana subiu de 566 para 585 ms, com faixas de 552 a 580 e de 557 a 636 ms. A abertura do trecho levou 20,74 e 20,86 ms. A variação inclui a criação do disco pelo macOS.

**[M65 · Memória depois de uma leitura](BUILD.md#repouso-após-ler-um-arquivo).** No laboratório S3 por HTTP persistente, a 119 concluiu a leitura de 128 MiB com SHA-256 correto e encerrou a conexão. Mesmo sem blocos em cache, o processo ainda ocupava 77,8 MiB após um minuto. O `vmmap` mostrou regiões vazias do alocador. Repetindo quatro vezes com a mesma instância, a memória ao início do repouso variou de 23,4 a 77,7 MiB.

A 120 usa [memória anônima](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/mmap.2.html) para intervalos de 1 a 16 MiB cujo tamanho exato é definido pelo cliente. A primeira entrega de dados ativa a reserva. O último consumidor do [conteúdo recebido](https://developer.apple.com/documentation/foundation/data/init%28bytesnocopy%3Acount%3Adeallocator%3A%29) permite [liberar a região inteira](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/munmap.2.html), inclusive após uma interrupção. No envio ao disco, o corpo grande mantém a fatia e sua reserva de memória até a camada de rede terminar de usar os bytes.

Em quatro ciclos iguais o pico de memória física do aplicativo caiu de 78,95 para 47,39 MiB. A memória em repouso ao começo de cada amostra ficou entre 25,7 e 27,4 MiB. A contagem do servidor confirmou 512 MiB e uma conexão por montagem. Todas as leituras passaram no SHA-256. Em nenhuma das janelas de repouso houve canal aberto, requisição, nova conexão, bloco retido ou E/S de disco no processo. As medianas de leitura, 371 e 404 ms, motivaram uma segunda comparação alternada.

O teste de interrupção parou após 17 bytes e também a um byte do fim. O cliente recusou ambas as respostas antes de expor dados e verificou a próxima leitura. Em oito discos simultâneos, o limite conjunto das respostas em andamento ficou em 24 MiB na condição normal e 2 MiB com pressão crítica simulada. A origem serviu cada byte solicitado uma vez.

A segunda comparação alternou uma instância nova por leitura de 384 MiB, com a mesma instrumentação e sem outras baterias pesadas. Cada uma das 24 leituras teve SHA-256 correto, uma listagem, uma conexão persistente e exatamente 402.653.184 bytes na origem. Nos 12 pares a memória física de pico do aplicativo caiu em todos, com medianas de 85,92 e 46,57 MiB. A mediana de tempo passou de 1.269 a 1.248 ms e a de CPU do aplicativo de 261 a 270 ms. Cada versão terminou primeiro em seis pares. Os 5 s após cada transferência ainda estão dentro do prazo de retenção da sessão e não são uma medida de repouso prolongado.

**M31 · Repouso com envio automático.** Em discos de edição ocultos, com o servidor SFTP local e a fila vazia, a compilação de teste otimizada encerrou todas as conexões antes da amostra. O servidor confirmou que nenhuma conexão nova surgiu nos três intervalos. Houve zero requisições, bytes remotos, leituras e gravações em disco e despertares do pacote durante as amostras. O Mac também compilava testes em parte do período.

| Discos | Segundos | CPU do aplicativo em um núcleo | Memória física ao fim | Serviços de imagem, soma de MEM |
|---:|---:|---:|---:|---:|
| 1 | 47,79 | 0,00073% | 23,30 MiB | 26 MiB |
| 5 | 47,87 | 0,00698% | 24,17 MiB | 131 MiB |
| 10 | 79,80 | 0,00081% | 24,99 MiB | 260 MiB |

Os serviços `diskimagesiod` pertencem ao macOS. A coluna `MEM` de `top` inclui memória comprimida. Nos cinco processos, 130 MiB apareceram em `CMPRS`. Nos dez, não houve compressão durante a amostra. Os contadores de CPU de `ps` ficaram constantes nas observações internas de 32, 34 e 61 s. A precisão é de centésimos de segundo por processo. Discos visíveis no Finder, prévias e programas que abrem arquivos podem gerar atividade adicional.

### Compilação 119

**[M10 · Possível edição simultânea](BUILD.md#avisos-de-edição-simultânea).** Dois clientes no mesmo Mac simularam um envio pendente enquanto um editor criava um marcador no servidor. Antes da mudança, os 28 envios prosseguiram. A nova verificação conservou o original, a edição e o marcador em todos os cenários e permitiu publicar os seis documentos independentes. Um sinal já presente na primeira listagem do destino interrompeu cada tentativa com uma única consulta, antes da reserva, do temporário e da transferência. Em FTP, nas duas variantes de FTPS, SFTP e WebDAV, a verificação inclui as listagens anteriores às trocas de nome. Depois de mover o original, permanece o aviso de operação sem confirmação.

A detecção consulta os nomes já listados para publicar no disco de edição. Ela considera a [abreviação de nomes pelo Word](https://support.microsoft.com/en-au/word/the-document-is-locked-for-editing-by-another-user-error-message-when-you-try-to-open-a-document-in), as [variantes para arquivos do Office](https://github.com/LibreOffice/core/blob/master/svl/source/misc/msodocumentlockfile.cxx) e a combinação de [prefixo](https://github.com/LibreOffice/core/blob/master/svl/source/misc/documentlockfile.cxx) e [sufixo](https://github.com/LibreOffice/core/blob/master/svl/source/misc/lockfilecommon.cxx) do LibreOffice. A verificação não precisa ler o conteúdo dos marcadores e não cria consultas periódicas. Editores podem ocultar ou omitir esses arquivos e o estado pode mudar depois da listagem. As verificações de versão e conteúdo continuam obrigatórias.

### Compilação 118

**[M35 · Abrir a próxima pasta com o servidor antigo travado](BUILD.md#consultas-durante-a-troca-de-sessão).** A sessão encerrada já descartava a resposta. Nos 48 casos iniciais a fila continuou ocupada durante os 250 ms em que o teste reteve os dados. O volume agora avisa as leituras em andamento, inclusive na conexão auxiliar cedida durante um envio. A fila responsável verifica a sessão antes de interromper cada leitura. As gravações, comandos, verificações de conteúdo e fluxos com controle próprio ficam fora dessa interrupção.

**SFTP.** A primeira mudança liberou os outros cinco protocolos. Em SFTP, quatro dos oito pedidos ainda esperavam dois segundos. Uma amostra mostrou o encerramento de SSH esperando outra resposta durante a remoção do pedido. O canal agora acompanha os sockets de SFTP quando o libcurl os [cria](https://curl.se/libcurl/c/CURLOPT_SOCKOPTFUNCTION.html) e [fecha](https://curl.se/libcurl/c/CURLOPT_CLOSESOCKETFUNCTION.html). Somente a fila que executa a leitura encerra a entrada da conexão invalidada. A conexão de gravação é independente.

**Medições no laboratório local.** Três rodadas de 52 casos com atrasos de 40 e 320 ms, uma delas com Thread Sanitizer, observaram o fim de todos os pedidos em até 3,3 ms. Cada rodada inclui quatro interrupções com conexão reutilizada. Nenhuma página adicional da sessão antiga foi solicitada. O WebDAV também [concluiu a busca seguinte](BUILD.md#busca-e-cancelamento-da-fila) antes da resposta do GET anterior. As 240 leituras até o fim do arquivo usaram um único login por variante de FTP. Em 78 mil pares de consultas ao cache aquecido, o contador de requisições não subiu. Três leituras do histórico S3 de 64 MiB e 317 bytes mantiveram as duas conexões e 68 pedidos por rodada. A suspensão física permanece pendente.

### Compilação 117

**[M29 e M35 · Interromper duas leituras simultâneas](BUILD.md#interromper-leituras-do-histórico-s3).** A recuperação do histórico S3 agora usa [curl_multi_wakeup](https://curl.se/libcurl/c/curl_multi_wakeup.html) para avisar a fila que está esperando a rede. A própria fila confere o cancelamento e a sessão antes de encerrar a transferência. O aviso só fica registrado durante a leitura. Nenhum monitor é executado em repouso.

Com os cabeçalhos retidos, os cinco casos da compilação 116 demoraram cerca de um segundo. No primeiro ensaio da 117, a interrupção e a nova leitura de 4 KiB terminaram em 71 a 76 ms. O servidor leva pelo menos 60 ms para atender essa segunda leitura. Em 128 pares de intervalos bloqueados, o encerramento dos dois pedidos levou até 2,2 ms, sem incluir a leitura seguinte. Também testamos 96 pares no executor restrito e 96 com Thread Sanitizer.

**[Conexões e memória](BUILD.md#reutilização-das-conexões-s3).** As duas compilações usaram duas conexões e fizeram as mesmas 68 requisições. Para 64 MiB e 317 bytes, três leituras da 116 levaram 35,5 a 37,2 ms e seis da 117 levaram 29,5 a 37,8 ms. A variação máxima amostrada de memória ficou perto de 4,1 MiB na 116 e entre 2 e 4,1 MiB na 117. As faixas se sobrepõem.

**[Disco montado](BUILD.md#histórico-s3-durante-leituras-do-disco).** Com 60 ms de atraso e 16 MiB/s compartilhados em loopback, a mediana das leituras de 16 arquivos de 64 KiB foi 71,6 ms sem recuperação, 165,9 ms em série e 71,7 ms no modo automático. A recuperação de 32 MiB e 317 bytes passou de 5,83 para 4,03 s entre os dois modos, com 49 GETs em cada. Os casos de queda, pausa, troca de sessão, cancelamento e versão divergente foram repetidos no primeiro e no terceiro trecho. Faltam medições em enlaces reais.

### Compilação 116

**[M29 e M35 · Histórico S3 interrompido](BUILD.md#interromper-leituras-do-histórico-s3).** No laboratório, o servidor reteve a resposta da consulta de versão ou do primeiro trecho de 1 MiB. Antes da correção, todos os cinco testes alcançaram o limite de quatro segundos. No canal auxiliar saiu uma segunda requisição mesmo depois da mudança de sessão.

As leituras usam o estado de cancelamento e a sessão do início da transferência nos dois canais. O canal auxiliar confere esses dados ao retirar o trabalho da fila. A transferência em curso verifica a interrupção na função de progresso. Não há temporizador do aplicativo. A contagem de operações do canal auxiliar reflete as requisições iniciadas pelo transporte.

Os cinco cenários terminaram em 0,97 a 1,08 s incluindo a próxima leitura de 4 KiB em loopback, mesmo com a resposta original bloqueada. O servidor recebeu somente o primeiro intervalo. A transferência não publicou arquivos parciais nem manteve reserva de memória. O teste mede a fila do núcleo sem montar um disco. O [ensaio com o disco montado](BUILD.md#histórico-s3-durante-leituras-do-disco) mede separadamente a disputa com o Finder.

### Compilação 115

**[M11, M60 e M63 · Decisões no S3](BUILD.md#reconexão-durante-uma-decisão-no-s3).** Uma montagem com o mesmo perfil podia reutilizar a inspeção de outra para cancelar um envio multipart ou iniciar uma restauração. O simulador do Glacier recebeu dois pedidos indevidos e o ensaio de multipart reproduziu o descarte de três partes após encerrar o processo de envio. A inspeção agora identifica a montagem e a sessão desde a consulta inicial. O app confere ambas antes de mostrar a confirmação e o núcleo confere novamente ao executar.

Na repetição, nenhuma das duas revisões vencidas gerou tráfego. Uma troca durante a segunda consulta de versão também impediu o pedido de restauração. Ao receber HTTP 202 depois da reconexão, o app indicou que faltava confirmação. A consulta seguinte mostrou a restauração em andamento. Os quatro pedidos autorizados chegaram uma única vez cada. Em MinIO e Moto, só a nova revisão permitiu descartar as três partes. A pendência, o objeto publicado e o envio do outro cliente ficaram intactos.

**M44 e M54.** A cópia no próprio S3 registra a sessão antes de abrir o diálogo de destino. A lixeira exige que a consulta da versão pertença à mesma montagem e sessão até a operação. O teste versionado com MinIO inclui a recusa antes da primeira consulta remota, a confirmação após nova revisão e a substituição externa com o mesmo ETag.

### Compilação 114

**[M11 · Retorno com uma versão anterior](BUILD.md#retorno-com-uma-versão-anterior).** O Mountly podia criar uma cópia de recuperação depois de uma reconexão ocorrida com o diálogo aberto ou a operação na fila. O teste reproduziu a criação nos seis protocolos. Agora a confirmação identifica a montagem e a sessão desde a abertura do diálogo. Se uma delas mudar, o envio é recusado antes da primeira requisição. A liberação de uma reserva abandonada também exige uma nova revisão após remontar ou reconectar.

No laboratório, cada um dos seis servidores recebeu os 64 KiB da edição. A sessão caiu antes da conferência e o destino voltou a mostrar o conteúdo antigo. Em um segundo processo, os bytes da edição foram exportados sem acesso remoto. Um terceiro processo confirmou a recusa da decisão antiga, criou uma cópia com uma decisão nova e exportou a pendência novamente. Os arquivos originais permaneceram intactos e as três versões da chave S3 continuaram disponíveis em MinIO e Moto. A suspensão física e a troca de rede entre dois Macs continuam pendentes.

### Compilação 113

**[M35 · Leituras simultâneas durante a troca de sessão](BUILD.md#busca-e-cancelamento-da-fila).** As respostas eram conferidas antes da entrega ao sistema de arquivos, mas 64 leitores de dois trechos continuavam esperando um servidor bloqueado. Ao liberar a resposta, a fila ainda iniciava uma busca desnecessária. Agora a mudança de sessão dispensa os leitores antigos, preserva outros volumes e impede que um pedido antigo adote a nova sessão. Se o último leitor desiste, a tarefa retira o pedido de memória ou de acesso à conexão que ainda estiver na fila.

Em 20 casos isolados com os dois modos de volume, a fila simulada esvaziou em 2,0 a 3,1 ms. Com os demais testes concorrendo pelo executor, observamos até 454 ms durante o desenvolvimento e até 315 ms na rodada final. O critério é liberar os leitores antes da resposta, sem limite de tempo para a rede real. Com 8 MiB já reservados, a leitura pequena avançou sem esperar que o outro volume devolvesse a memória. Em 24 casos com WebDAV local, o servidor recebeu só o GET original. As execuções de 451 testes passaram com e sem o Thread Sanitizer.

### Compilação 112

**[M35 · Troca de sessão antes da montagem](BUILD.md#troca-de-sessão-antes-da-montagem).** Na indexação comum e na preparação de originais, o Mountly podia seguir para a pasta ou o lote seguinte depois de uma troca de rede. Interrompi em cinco etapas por protocolo, da primeira listagem à confirmação final. Nos 30 casos de laboratório, as 157 requisições posteriores à interrupção caíram para zero. Uma aprovação interrompida não vinculou o perfil a um novo índice. As novas tentativas preservaram os lotes confirmados e conferiram os bytes dos dois arquivos. Com todos os originais confirmados, o disco reabriu sem rede.

O explorador sem montagem compartilha o observador de rede e suspensão enquanto está aberto. Em MinIO e Moto, o teste navegou até a segunda página, simulou a suspensão e o retorno e conferiu que apenas a atualização explícita voltou a consultar a pasta. A seleção antiga perdeu a validade, mesmo depois de recarregar o mesmo caminho. Fechar a última sessão liberou o observador. A suspensão física do Mac continua pendente.

No disco editável S3 local, o teste invalidou a sessão quando o macOS já havia devolvido o ponto de montagem. O disco continuou visível e o envio automático ficou pausado. A reconexão explícita manteve o mesmo caminho. Só depois da retomada o teste escreveu pelo sistema de arquivos montado e confirmou o conteúdo no servidor.

### Compilação 111

**[M35 · Consultas que atravessam uma troca de sessão](BUILD.md#consultas-durante-a-troca-de-sessão).** Em cada um dos seis protocolos, a listagem do Finder já recusava uma resposta tardia, mas outras seis consultas ainda entregavam dados antigos. O S3 chegou a pedir mais 12 páginas após a invalidação. A consulta agora confere a sessão ao entrar no transporte e antes de entregar o resultado, inclusive quando o nome parece ausente. Nos 48 casos a resposta antiga foi recusada, sem novas páginas. Uma nova consulta em cada servidor conferiu os 3.007 nomes e o conteúdo do último arquivo.

Uma consulta de atributos também ficou presa nos 12 segundos de uma transferência WebDAV bloqueada. Agora, as leituras que precisam da fila original podem ser canceladas enquanto aguardam e saem da fila ao mudar de sessão. As que continuam válidas preservam a ordem quando o envio começa e termina. O teste descartou dois grupos de 64 consultas antes de liberar o GET. Nenhuma das consultas antigas chegou ao servidor. Gravações em andamento mantêm o próprio protocolo de confirmação. Em três repetições isoladas, os grupos saíram da fila em 1,9 a 2,7 ms. Com os demais testes concorrendo na mesma execução, levaram até 385 ms.

Medi também a consulta de atributos seguida de leitura de nove bytes em cache, em versões otimizadas. Alternei duas execuções da 110 com duas da 111, descartei a primeira rodada de cada uma e comparei dez rodadas de 12 mil pares por modo. As medianas foram de 15,7 para 15,1 µs na fila normal e de 16,1 para 14,0 µs no caminho de navegação. Houve sobreposição nas faixas de tempo e nenhuma requisição de rede. Esse ensaio mede o núcleo, sem incluir a interface do Finder.

### Compilação 110

**[M53 · Montagem por rede](BUILD.md#regras-de-montagem-no-menu).** O menu explica por que uma conexão aguarda, por exemplo, uma VPN do sistema ou a identificação do Wi-Fi. Depois de montar, a linha mostra qual regra acionou o volume. A informação registra o momento da montagem e continua igual se a VPN cair. O histórico inclui condições combinadas e omite o nome da rede. Abrir o menu reutiliza a decisão já tomada.

Reproduzimos uma montagem indesejada ao ejetar manualmente antes da primeira avaliação da rede. A condição agora precisa deixar de valer e voltar para acionar o disco novamente. Conferimos 1.600 combinações de condições e o comportamento de discos de demonstração com mudanças de rede simuladas. Os testes dispensam acesso à localização e um túnel real.

### M143 · Investigação do FTP após a compilação 109

A [bateria de substituições](BUILD.md#interrupções-durante-uma-substituição-por-ftp) agora cobre 48 quedas em FTP, FTPS explícito e FTPS implícito. As 18 novas falhas atingem o cliente que havia enviado o original. Mesmo quando ele recebe todos os dados e perde apenas a confirmação final, a leitura falha e a sessão é descartada. A edição local continuou exportável. Nos três modos, o servidor preservou o temporário e a cópia alterada por outro cliente, sem repetir a gravação.

Sem quedas injetadas, cada modalidade passou por 48 substituições e outras 48 com Thread Sanitizer, sempre com uma leitura parcial em paralelo. O servidor confirmou as 288 sequências de listagem e leitura na conexão original e os bytes dos 288 pares de arquivos. A causa do erro espontâneo segue em investigação. Os novos registros ficam restritos ao laboratório.

### Compilação 109

**[M45 · Leitores com ritmos diferentes](BUILD.md#pausas-em-leituras-compartilhadas).** Durante a execução simultânea dos testes de protocolo, uma consulta de 256 KiB seguida de uma de 4 MiB precisou de cinco GETs e recebeu 6.684.672 bytes. O conteúdo estava correto. O leitor que ficou para trás precisou buscar o restante separadamente.

Reproduzimos o problema com uma pausa de 135 ms após o primeiro MiB. O teste passou de cinco GETs e 6,75 MiB recebidos para dois GETs e 4,25 MiB. O leitor rápido terminou em 825 a 866 ms nas repetições com a pausa, ante 834 ms na reprodução inicial. São medições do WebDAV local com 24 ms de atraso por bloco de 128 KiB.

Ao atingir quatro blocos pendentes, os leitores comuns podem aguardar até o tempo de mais quatro blocos, com tolerância mínima de 12 ms enquanto houver saldo. O limite acumulado de espera é de 100 ms para a transferência inteira. O número de blocos permanece igual. Se houver um leitor parado, os demais continuam e o atrasado pode retomar com intervalos condicionais. Se o leitor rápido sair durante a espera, o único leitor restante conserva a resposta original. Isso também vale para uma cópia em dois destinos.

### Compilação 108

**[M144 · Validar a pasta de destino sob carga](BUILD.md#teste-da-pasta-de-destino).** Com o executor cooperativo do Swift ocupado, o menu podia esperar antes mesmo de iniciar a consulta. A chamada agora escolhe a fila de verificação antes de sair da interface. O trabalho de disco permanece fora da thread principal. A tarefa conserva o cancelamento e confere a pasta escolhida antes de devolver o resultado.

No ensaio com o executor restrito, a consulta anterior só começou depois que o teste liberou o trabalhador, aos dois segundos. Em 12 processos após a correção, o menu recebeu a pasta em 2,1 a 3,0 ms, sempre antes da liberação. O ensaio mede a consulta a uma pasta temporária local. Ele reproduz a espera pelo executor. A causa exata da falha de seis segundos em uma execução da compilação 105 no GitHub segue incerta.

### Compilação 107

**[M28 · Conferência de gravações grandes](BUILD.md#requisições-para-conferir-gravações-grandes).** No SFTP, FTP, FTPS e WebDAV, cada conferência de um arquivo acima de 4 MiB agora calcula SHA-256 em uma única leitura contínua, separada das demais. O cliente confere tamanho, estado da sessão e, quando disponível, versão. Uma interrupção invalida a leitura. O conteúdo do Finder e do cache não participa da prova.

Com 12 MiB mais 131 bytes e sem uma referência prévia, a criação passou de cinco leituras para duas e a substituição de 21 para seis. O temporário continua sendo lido antes e depois de conferir o backup. O cliente releu a mesma quantidade de bytes nas duas compilações. Uma segunda conexão confirmou o arquivo publicado.

| Protocolo | Criação na 106 | Criação na 107 | Substituição na 106 | Substituição na 107 |
| --- | ---: | ---: | ---: | ---: |
| SFTP | 695 ms | 406 ms | 2.391 ms | 907 ms |
| FTP | 492 ms | 215 ms | 1.920 ms | 589 ms |
| FTPS explícito | 523 ms | 265 ms | 2.004 ms | 664 ms |
| FTPS implícito | 522 ms | 247 ms | 2.016 ms | 655 ms |
| WebDAV | 513 ms | 255 ms | 1.939 ms | 654 ms |

Medianas de três processos de depuração por versão no mesmo Mac, alternando as versões com 80 ms de espera antes de cada leitura no servidor local. Sem atraso artificial, o controle S3 no MinIO manteve uma leitura na criação e três na substituição. As medianas desse controle variaram de 41 para 45 ms e de 44 para 49 ms, respectivamente. O caminho de escrita do S3 permanece o mesmo. Ainda falta medir em rede real.

Em três processos separados, conferir 128 MiB mais 131 bytes por WebDAV elevou o pico de memória residente em 4,25 a 4,5 MiB. A suíte também recusou dez respostas incompletas, alteradas ou interrompidas e dez mudanças de último byte feitas por outro cliente no temporário ou no backup. A repetição de M17 passou nas 2.000 operações, preservou as 197 edições que perderam uma disputa e confirmou 48 interrupções sem envio duplicado.

### Compilação 106

**[Recuperação simultânea em conexões diferentes](BUILD.md#pendências-em-conexões-diferentes).** Com a primeira gravação local parada, a exportação de outra conexão antes aguardava o fim do bloqueio de seis segundos. Em oito rodadas com o executor cooperativo restrito, a segunda terminou em 24 a 56 ms com a primeira ainda parada. O ensaio usa duas pendências pequenas em uma pasta temporária.

As operações de arquivo seguem em ordem por conexão, com até três em paralelo. A leitura das páginas usa uma fila separada para até quatro conexões. Ambas trabalham sob demanda. O cancelamento retira um pedido da fila mesmo se a gravação em andamento continuar parada. A opção de cancelar acompanha a exportação desde a escolha da pasta.

### Compilação 105

**[Histórico local por página](BUILD.md#páginas-das-cópias-locais).** A abertura lê os atributos das pastas em lote e confere até 12 registros por página. A busca e o cálculo de tamanho percorrem o histórico sob demanda. A conferência ocorre fora da sessão de edição e da fila de exportação. A tela indica separadamente os registros danificados ou ambíguos, sem oferecer sua remoção.

| Cópias | Abertura anterior | Primeira página | Crescimento anterior do pico de RSS | Crescimento na primeira página |
| ---: | ---: | ---: | ---: | ---: |
| 2.001 | 279 ms | 8 a 9 ms | 8,36 MiB | 176 a 224 KiB |
| 10.001 | 1.398 ms | 34 a 36 ms | 40,84 MiB | 176 a 336 KiB |

Ensaios locais com recibos de teste no mesmo Mac, em processos de depuração. Com 10.001 cópias, a busca por “Seleção” encontrou 3.334 itens em 1,23 s. A última página abriu em 1,3 ms reaproveitando os nomes dos resultados. O crescimento do pico de RSS do processo de teste, medido a partir do fim da preparação até o fim da busca e da paginação, foi de 1,14 MiB. A consulta não fez requisições ao servidor.

### Compilação 104

**[Cópias de recuperação](BUILD.md#comparação-e-cancelamento-de-cópias-locais).** Antes da remoção, a conferência lê os bytes e os atributos do arquivo aberto na seleção. Uma troca temporária da pasta entre duas consultas pelo nome podia levar o app a conferir outro arquivo. A reprodução com 32 e 1.048.693 bytes falhou nos dois tamanhos antes da correção. Agora preserva os dois backups. Os testes usam uma pasta descartável para simular o Lixo.

As exportações e comparações usam uma fila por sessão de edição. Na reprodução que segurou uma exportação, a consulta local esperou 6,01 s até o teste a liberar. Nas seis rodadas com o executor cooperativo restrito, a consulta de originais e do histórico local terminou entre 0,65 e 0,87 ms com a operação ainda parada. As medições usam um histórico pequeno e nenhum acesso à rede.

É possível cancelar na conexão ou na tela de recuperação. Na cópia sem clone de 16.777.703 bytes, a interrupção no primeiro bloco terminou em 1 MiB, com e sem atributos. A nova tentativa preservou o conteúdo, as etiquetas e o recurso do Mac. O cancelamento depende do retorno das operações do sistema. Uma publicação já visível é preservada.

### Compilação 103

**[Recuperar a lista de conexões](BUILD.md#recuperação-da-lista-de-conexões).** A seleção do destino, a leitura dos perfis e a cópia do original deixam o menu disponível. A restauração mantém a reserva entre processos durante a conferência final. Se outra operação começar, a revisão mudar ou a cópia for trocada, a lista anterior permanece. A confirmação confere se a reserva ainda protege a pasta do índice e atualiza o índice e as preferências sem suspensão entre as gravações. Os testes em português e inglês recusaram outra pasta com o mesmo índice e preservaram os dois registros.

O Mountly confere as permissões antes de escrever e mantém o arquivo e a pasta abertos até terminar. A comparação lê no máximo 64 KiB por vez. Nos cinco casos de tamanho, de zero a 1.048.683 bytes, a comparação em blocos reduziu a mediana de 734 para 135 ms em três execuções locais com compilação de depuração e concorrência restrita. O tempo inclui a preparação dos arquivos, a troca de pasta e todas as verificações do teste.

### Disputa no S3 e testes de responsividade

**[Duplicata no passo 8](BUILD.md#repetir-parte-do-laboratório-e-identificar-uma-duplicata).** Na 12ª repetição de uma série com MinIO local, a resposta XML já continha quatro chaves, três distintas. O decodificador devolveu as quatro na mesma ordem. Isso localiza a duplicata antes da interpretação pelo Mountly. A causa interna do serviço permanece desconhecida.

Nas 40 repetições seguintes, os dois processos preservaram as duas edições em todas as disputas. Em duas repetições com a duplicata provocada antes do envio, o intermediário recebeu apenas uma consulta por disputa. O verificador encontrou as quatro versões e a edição recusada, byte a byte, após o encerramento dos clientes.

**Inspeção de pastas.** O teste que segura uma exportação media também o tempo até o próprio teste voltar a executar. Agora os seis segundos começam quando a outra operação pede para inspecionar a pasta ou consultar os metadados. Se a fila estiver ocupada pelo arquivo grande, o teste continua falhando. Passaram seis rodadas com o conjunto restrito de tarefas cooperativas e a sequência de protocolos da integração contínua no Mac local.

### Compilação 102

**[Localizar lotes do S3](RECOVERY.md#localizar-registros-depois-de-mudar-ou-excluir-a-conexão).** Após mudar um destino ou remover um perfil, os registros de lote continuam acessíveis pelos ajustes. O aviso informa o código da pasta. A consulta local dispensa montagem e credenciais. O leitor de recibos continua exigindo o destino original. Uma janela de edição desatualizada também deixa de poder remover o perfil modificado em outra janela.

O teste exercitou dez mudanças de identidade ou destino e preservou os bytes dos recibos. A consulta em português e inglês apresentou as páginas de seis pastas de conexão e de 13 registros sem requisições ao S3.

### Compilação 101

**[Exportações locais](BUILD.md#exportações-locais-e-arquivos-ocultos-no-exfat).** A pasta fica aberta desde a validação do destino para salvar originais, cópias de recuperação, pendências, pacotes do Mac e backups das configurações. Os painéis de seleção permitem continuar usando as outras conexões. A confirmação para enviar uma cópia ao Lixo acompanha também a identidade do arquivo que será mantido.

O ensaio trocou a pasta por outra ou por um link em quatro etapas, inclusive após publicar. Em uma disputa simultânea por um nome, só um arquivo foi publicado, com os bytes do vencedor. APFS e exFAT preservaram 2.097.289 bytes, etiquetas, atributos e o resource fork. Após interromper o processo e remontar o exFAT, a cópia parcial ficou oculta. A nova tentativa usou outro nome. [Como localizar uma cópia interrompida](../README.md#salvar-uma-cópia-de-recuperação).

### Compilação 100

**[Abertura das conexões](BUILD.md#recuperação-da-lista-de-conexões).** As consultas à lista local e às Chaves durante a montagem, a edição e a exploração passam para segundo plano. A configuração precisa continuar válida ao terminar a leitura e, no disco local, depois da preparação do catálogo. O Mountly também confere a conexão antes da troca na ampliação, ao comparar uma cópia em SMB ou NFS e ao avaliar as regras de rede.

Uma leitura atrasada foi interrompida por uma tentativa concorrente de montagem. O cancelamento por Atalhos liberou a conexão antes de montar. A simulação com duas instâncias recusou a exportação quando a outra instância alterou o destino. O backup das configurações confere a lista inteira no início e no fim da operação e valida cada perfil. Os testes em português e inglês usam preferências descartáveis.

Salvar e remover conexões continuam usando a transação exclusiva da lista de perfis. As operações de consulta liberam o menu enquanto aguardam o disco ou as Chaves.

### Compilação 99

**[Indicadores de pendências no Finder](BUILD.md#pendências-nos-indicadores-do-finder).** O leitor para após 512 entradas, descarta a resposta se a pasta for substituída e só reutiliza os avisos da mesma montagem e sessão. A verificação de um registro acontece em segundo plano. A tela de recuperação e as operações que modificam dados continuam considerando todas as pendências.

| Pastas | Seleção anterior | Seleção atual | Aumento do pico residente anterior | Aumento atual |
|---:|---:|---:|---:|---:|
| 5.000 | 10,87 ms | 1,28 ms | 6,77 MB | 0,46 MB |
| 20.000 | 46,26 ms | 1,26 ms | 23,43 MB | 0,44 MB |

Medianas locais de três processos por configuração, com 11 leituras por processo e ordem alternada. O ensaio otimizado isola a seleção dos nomes em diretórios vazios. A verificação de conteúdo em SQLite foi testada separadamente com conflito, gravação incompleta, outro destino, interrupção e reconexão.

**[Início da conexão local](BUILD.md#início-da-conexão-local).** A espera pela porta local aceita cancelamento e expira em dez segundos. A abertura conclui uma vez, mesmo quando a resposta chega durante o encerramento. O prazo é descartado na abertura e não afeta as transferências. O teste em memória passou por 800 disputas com Thread Sanitizer e outras 2.500 no modo otimizado.

### Compilação 98

**[Montagem interrompida e ejeção](BUILD.md#perda-de-resposta-ao-montar-e-ejetar).** O Mountly distingue uma ferramenta que não chegou a iniciar de uma operação sem resposta. Se a imagem local já montou, a recuperação exige a mesma origem, o dispositivo correto e, nos discos de edição, o mesmo arquivo de alterações. Uma montagem WebDAV precisa corresponder ao endereço local da sessão e ao modo de escrita.

Se o estado continuar incerto, a conexão fica reservada e o menu oferece **Conferir ejeção**. A consulta usa o inventário de imagens em segundo plano. A ausência da pasta no Finder, por si só, não libera uma imagem de edição ainda anexada. O fluxo mantém o arquivo de alterações e evita repetir uma montagem ou uma ejeção.

Passaram oito testes de falhas e recuperação, inclusive com exFAT e WebDAV montados. O ensaio de gravação completou três etapas em cada um dos seis serviços locais, com perda simulada da confirmação na segunda montagem do S3. O teste de interface cobre a ejeção pelo Finder no intervalo entre a conferência do app e o início do comando, durante o uso de uma segunda conexão.

### Compilação 97

**[Seleção de arquivos e remontagem](BUILD.md#seleção-de-arquivos-e-remontagem).** Cada disco pode ter um painel de seleção aberto. Repetir a ação traz o painel existente para frente. Ejetar fecha o painel daquele disco. As consultas de metadados para cópia, link S3 e revisão de edições saem da fila principal. O programa confere a montagem e a sessão após a espera.

O link S3 usa uma leitura assíncrona do perfil e das Chaves. Uma mudança de destino ou sessão impede a publicação na área de transferência. O aviso externo de ejeção agora exige que a pasta tenha saído da tabela de volumes e que a montagem ainda seja a mesma. Essa verificação só ocorre quando chega um aviso referente a um disco do Mountly.

O teste com dois volumes de demonstração passou em português e inglês para cancelamento, escolha em paralelo, reconexão, ejeção e remontagem. A consulta de perfil simulada também passou nos dois idiomas. A revisão posterior acrescentou uma entrega atrasada do aviso. Na suíte local do Swift Testing, 289 testes passaram e 97 condicionais foram pulados tanto em série quanto em paralelo. A rodada paralela incluiu um evento de gravação durante a conferência para ejeção.

### Compilação 96

**[Histórico local de lotes do S3](BUILD.md#histórico-local-de-lotes-do-s3).** Cada página mostra cinco registros. A primeira e a última guardam até cinco nomes durante a seleção. Uma página central pode reter cerca de metade dos nomes. A consulta usa metadados locais, permite cancelamento e só abre o conteúdo do lote ao clicar em Revisar. Uma pasta substituída com o mesmo nome exige atualizar a lista. Itens não reconhecidos permanecem acessíveis pelo Finder.

| Pastas | Leitura | Primeira | Central | Última | Cancelamento | Aumento do pico residente |
|---:|:---|---:|---:|---:|---:|---:|
| 5.000 | Lista completa | 21,8 ms | 21,5 ms | 21,5 ms | 8,84 ms | 6,03 MB |
| 5.000 | Por página | 5,7 ms | 7,1 ms | 6,0 ms | 0,09 ms | 0,87 MB |
| 20.000 | Lista completa | 88,5 ms | 88,4 ms | 88,2 ms | 44,59 ms | 24,36 MB |
| 20.000 | Por página | 27,0 ms | 32,8 ms | 26,7 ms | 0,13 ms | 1,85 MB |

Ensaio local otimizado em pastas vazias. Cada linha mostra a mediana de três processos, com seis leituras por posição em cada processo e 18 cancelamentos observados. A referência reproduz a seleção da compilação 95 e libera os objetos temporários a cada abertura. O pico considera as três posições em conjunto. O total de CPU para as 18 leituras de 20 mil pastas caiu de 1,60 s para 0,53 s. O volume de metadados lidos ainda cresce com o número de pastas.

O teste de escolha da pasta de destino agora separa duas esperas. Primeiro, uma consulta tem que abrir a pasta enquanto a exportação está parada. Depois, outra consulta precisa avançar com a primeira suspensa. Cada etapa conserva o prazo de seis segundos. Na compilação 94, uma execução no GitHub ultrapassou o limite anterior, que incluía a espera pela retomada das tarefas de teste.

O teste de interface em português e inglês renderizou a primeira e a última página de 13 entradas sem servidor. Não houve requisições. Em 192 pendências de gravação, 16 atualizações de outro volume não reabriram nenhum registro. A suíte passou com MinIO, Moto e Thread Sanitizer. Um teste separado encerrou o processo após o segundo envio e reabriu o lote sem repetir gravações.

### Compilação 95

**[Fila de cópias e seleções revisadas](BUILD.md#espera-pelo-disco-na-fila-de-cópias).** A fila mantém o item visível e informa que está conferindo o destino. Até o começo da transferência é possível pausar a fila, mudar a ordem e remover o item. Mesmo com o primeiro disco sem responder, o item promovido pode começar. Um erro tardio da consulta anterior não interrompe a nova cópia.

A conferência da pasta local vale para downloads revisados e envios de itens novos ao S3. Se outra transferência ocupar o volume durante a consulta, a fila pausa com os itens intactos. Os testes em português e inglês cobriram a mudança de ordem, a pausa e a retirada do item durante a consulta.

### Compilação 94

**[Escolha do destino de uma cópia](BUILD.md#teste-da-pasta-de-destino).** A consulta ao disco roda em segundo plano e pode avançar durante uma exportação de recuperação. Uma cópia explícita mantém a pasta aberta até a conclusão. Se a sessão ou o diretório mudar, a cópia não publica o arquivo na pasta substituta. A publicação continua exclusiva, inclusive na retomada.

Com uma consulta parada, os testes da interface em português e inglês copiaram um arquivo em outro volume. A operação inicial foi recusada após troca de sessão, início de outra transferência, cancelamento, substituição da pasta e remontagem do mesmo perfil. Os testes com S3 e WebDAV confirmaram duas cópias independentes com uma única leitura de conteúdo no caso normal. A retomada de pastas passou em SFTP, FTP, WebDAV, S3 e nos dois modos de FTPS.

### Compilação 93

**[Abrir pendências e cancelar a leitura](BUILD.md#páginas-de-recuperação).** O painel lê os atributos em blocos e seleciona os registros pelo extremo mais próximo da lista. A primeira e a última página mantêm até 12 nomes para a seleção. Uma página no meio pode reter cerca de metade dos nomes. Só as linhas exibidas abrem os arquivos do diário.

| Pastas | Leitura | Primeira | Central | Última | Cancelamento | Aumento do pico de memória |
|---:|:---|---:|---:|---:|---:|---:|
| 5.000 | Anterior | 26,3 ms | 26,2 ms | 25,8 ms | 10,56 ms | 4,80 MB |
| 5.000 | Em blocos | 9,9 ms | 11,0 ms | 9,2 ms | 0,11 ms | 2,02 MB |
| 20.000 | Anterior | 100,2 ms | 100,8 ms | 98,3 ms | 47,71 ms | 14,20 MB |
| 20.000 | Em blocos | 32,9 ms | 40,1 ms | 32,1 ms | 0,08 ms | 3,34 MB |

Medições locais em versão otimizada com pastas temporárias vazias. Cada linha mostra a mediana de três processos, cada um com seis leituras por posição e seis cancelamentos. Com 20 mil pastas, as 18 leituras consumiram 0,63 segundo de CPU, ante 1,79 segundo. O pico mede o acréscimo de memória residente do processo de teste em relação ao início das leituras. A tabela não inclui renderização nem acesso ao servidor.

No painel de depuração com 1.024 registros completos, a primeira página abriu 12 registros. Dezesseis atualizações de outro volume não reabriram nenhum deles. A tela recusa resultados incompletos. Quando o disco não fornece os atributos em bloco, a leitura recomeça com outra passagem pelo diretório. O envio e o descarte continuam verificando a pendência no momento da ação.

### Compilação 92

**[Substituições por FTP](BUILD.md#interrupções-durante-uma-substituição-por-ftp).** O servidor de teste confere cada gravação e todos os arquivos que restaram em 30 cenários de desconexão. Quando o servidor já publicou o arquivo, a perda da resposta preserva a edição local para revisão. Quando outro cliente altera a cópia anterior, o Mountly mantém essa versão e o temporário. Os testes passaram em FTP e nas duas modalidades de FTPS, inclusive com Thread Sanitizer.

Uma execução anterior teve erro de recepção no teste com outro escritor. Os registros mostraram a liberação da reserva, mas não identificaram o comando exato em que o cliente perdeu a conexão. As três repetições passaram. O teste agora identifica qual leitura independente falhou e mantém o erro visível.

**Cancelamento de consultas.** Um atraso de 5,3 segundos antes de pedir o cancelamento reproduziu a falha observada no GitHub. O teste agora mede o tempo para entrar e sair da fila separadamente, excluindo o período em que o próprio teste aguarda execução. O prazo continua em cinco segundos por etapa. O ensaio com uma solicitação de cancelamento omitida de propósito falhou dentro desse prazo.

### Compilação 91

**[Ejeção pelo menu e por Atalhos](BUILD.md#ejeção-durante-uma-edição).** Enquanto a confirmação está aberta, o volume fica reservado. O Mountly desiste se a sessão mudar, uma transferência começar ou chegar uma edição nova, mesmo que a quantidade de arquivos na fila continue igual. Uma gravação local ainda em andamento também impede a confirmação. Uma recusa mantém a observação e permite que o envio pendente prossiga.

Atalhos consulta o diário em segundo plano e recusa a ejeção sem abrir uma caixa de diálogo quando há trabalho pendente. A entrega de eventos do macOS pode demorar. Por isso, a ação de ejeção de um disco editável também verifica metadados no próprio disco quando não há pendências conhecidas. A busca para no primeiro arquivo alterado e pode levar mais tempo em discos grandes. A consulta de estado e o menu não fazem essa varredura.

Em SFTP, FTP, WebDAV, S3 e nas duas modalidades de FTPS, os testes encontraram a edição mesmo sem um observador de arquivos, sem requisições ao servidor. O teste com SFTP também confirmou que uma cópia secundária iniciada enquanto o aviso estava aberto impediu a ejeção.

### Compilação 90

**[Avisos de edição](BUILD.md#avisos-durante-uma-gravação-lenta).** O menu e os indicadores do Finder podem consultar a última lista de avisos enquanto uma nova edição é registrada. Confirmar que um arquivo continua igual e marcar avisos como vistos gravam em segundo plano. Se a fila mudou, o painel mantém os avisos abertos e pede uma nova conferência. Um erro de gravação suspende o envio automático.

No teste com uma gravação retida, a consulta usada pela interface antes esperava até o limite de dois segundos. Agora ela retornou em menos de 1 ms enquanto a gravação ainda estava parada. A medida cobre somente a leitura da fila. Em um disco montado com SFTP local, um segundo salvamento manteve o indicador de edição pendente mesmo após a confirmação da lista antiga.

### Compilação 89

**[Envio automático](BUILD.md#pendências-antes-do-envio-automático).** A consulta ao diário de recuperação roda em segundo plano antes de cada envio. O volume continua livre e o evento permanece na fila enquanto a resposta não chega. Se o usuário salvar outra versão, pausar o envio, trocar de sessão ou iniciar uma operação no volume, o resultado antigo não autoriza uma gravação. A observação da pasta começa sem uma espera assíncrona que possa perder o primeiro evento.

A consulta termina ao encontrar a primeira pendência. Para confirmar que uma pasta existente está vazia, o Mountly faz duas passagens e verifica a identidade do diretório. Em uma pasta local com 5 mil registros, a mediana de seis séries de 32 consultas passou de 414 ms para 1,66 ms. Esse ensaio mede só a procura local, sem rede.

Em SFTP, FTP, WebDAV, S3 e nas duas modalidades de FTPS, chamar diretamente o núcleo com um conflito anterior podia criar mais um registro antes de recusar o envio. O núcleo agora confere a sessão e o diário antes de preparar a cópia. Os testes confirmaram a preservação da edição, do conflito anterior e da fila, sem requisições ao servidor.

### Compilação 88

**[Listagem ambígua no S3](BUILD.md#listagens-interrompidas-e-primeira-abertura-de-pastas-grandes).** Na verificação da compilação 85, dois processos encontraram uma listagem com nome repetido no passo 8. O Mountly interrompeu a operação. A origem ainda não foi determinada. A mensagem agora mostra o caminho uma única vez e orienta a atualizar a pasta. O teste de depuração registra contagens da resposta no caso de nova falha.

Com a duplicata provocada, o servidor não recebeu criação, remoção, cópia nem renomeação. O cliente preservou o arquivo local, recusou a página e voltou a listar a pasta completa na consulta seguinte. Em duas rodadas de 2 mil operações com MinIO, as sementes 81173 e 81174 produziram 836 e 889 versões. A verificação independente leu todas, conferiu os bytes das 398 edições que perderam a disputa e confirmou que as 96 interrupções simuladas não provocaram envios repetidos.

**[Conexões da imagem local](BUILD.md#repouso-após-montagens-repetidas).** Uma conclusão atrasada para um cliente já removido podia armar o temporizador sem haver outra solicitação. O teste reproduziu o despertar indevido. Agora somente conexões presentes podem agendá-lo. Uma resposta em andamento permanece ativa enquanto expiram conexões à espera do próximo cabeçalho. Em quatro execuções locais, o encerramento ocioso ocorreu entre 5,00 e 5,14 s.

### Compilação 87

**Recuperação sem bloquear o menu.** A leitura das páginas e o trabalho com os arquivos usam filas separadas, acionadas sob demanda. A lista registra a identidade das pastas e dos arquivos sem ler o conteúdo de cada envio. Em uma execução local com 1.024 registros, a primeira página abriu 12 em 56 ms. A opção de abrir a pasta de recuperação deixou de enumerar os registros.

Antes de mover uma pendência para o Lixo, o Mountly reserva o registro, verifica novamente as pastas, o diário, os recibos e os dados. Para um envio com resumo SHA-256, confere também o conteúdo. Um arquivo parcial ainda não tem essa garantia. Nesse caso o Mountly verifica a identidade, o tamanho e as datas de modificação dos dados e dos metadados. Uma gravação ativa, uma troca, um vínculo adicional ou um arquivo desconhecido impedem a movimentação. O [ensaio de descarte](BUILD.md#descarte-de-uma-pendência) substitui o Lixo por outra pasta temporária.

**Teste de cancelamento.** No GitHub, o teste liberou a fila após cinco segundos enquanto ainda criava as 64 solicitações. Com um atraso local de 98 ms entre tentativas, o mesmo problema apareceu. O teste agora mantém a fila inativa até a última retirada e verifica o prazo de cada pedido. Com o atraso injetado, a execução levou 6,75 s e nenhuma das leituras retiradas chegou a rodar.

### Compilação 86

**Menu e recuperação durante uma sequência de envios.** Antes, cada confirmação enumerava as pastas de todas as conexões na fila da interface. A contagem agora acontece em segundo plano. O Mountly agrupa pedidos que chegam juntos e atualiza só o volume afetado. Se um novo pedido chegar durante a leitura, o resultado antigo é descartado. Um perfil removido não reaparece quando a contagem termina.

Em um [ensaio local](BUILD.md) com 5 mil pastas de recuperação em uma conexão e 32 confirmações seguidas em outra, o tempo ocupado na fila da interface caiu de 513 ms para 2,9 ms. Duas execuções terminaram a atualização em 15,3 e 19,5 ms, incluindo a espera pela contagem. O teste mede o processamento dos eventos simulados, sem rede nem renderização do Finder.

Na janela com 192 pendências, a primeira página abriu 12 registros. Nenhum foi reaberto durante 12 redesenhos ou 16 atualizações em outra conexão. Em 10 s de repouso não houve leitura de diário. A contagem serve para exibição. Antes de uma ação que exige a ausência de pendências, o aplicativo ainda consulta o disco diretamente. Uma pasta sem acesso não é tratada como vazia.

### Compilação 85

**[Recibos do envio em lote ao S3](BUILD.md#recuperação-de-um-lote-do-mac-para-o-s3).** A seleção sintética tem 200 mil itens, com 199.999 confirmações e um marcador pendente. Quatro rodadas locais por versão alternaram a ordem dos executáveis de depuração. O tempo mediano para registrar as confirmações caiu 34%. Os valores não incluem rede nem envio de objetos.

| Mediana | Antes | Depois |
| --- | ---: | ---: |
| Preparação | 4,32 s | 4,26 s |
| Confirmações | 9,68 s | 6,38 s |
| Reabertura | 1,44 s | 1,46 s |
| Tempo total de CPU medido | 12,22 s | 8,92 s |
| Pico do processo | 207,09 MB | 207,25 MB |

O escritor guarda os caminhos resolvidos uma vez e continua verificando o acesso efetivo, o proprietário e a identidade dos diretórios. Os testes substituíram a pasta base ou a pasta do perfil e recolocaram a subpasta original no lugar. Só conferir a subpasta permitia gravar um recibo e limpar o registro pelo caminho alterado. Agora o Mountly interrompe o registro e conserva o material para revisão. A verificação também recusa redirecionamento de diretório e troca, modificação ou criação de outro vínculo para o arquivo de reserva.

O fluxo normal publica em sequência. Ao provocar 24 chamadas concorrentes para a mesma posição, o teste reproduziu uma duplicação local. Agora uma única chamada pode registrar o item. O encerramento é definitivo e só permite limpeza após a confirmação de todos os itens. Os testes de interrupção após o segundo PUT e reabertura sem novos envios passaram em MinIO e Moto.

### Compilação 84

**[Navegação durante um download lento](BUILD.md#busca-e-cancelamento-da-fila).** O laboratório atrasou um GET no WebDAV depois de carregar a raiz de um volume somente leitura. A busca do painel esperava atrás do download. A primeira correção resolveu a busca, mas o teste com volume montado esperou 11,97 s pelo limite do servidor. O macOS consultava o auxiliar `._.`, ausente na pasta de teste. Uma listagem completa dentro do período de validade já permite responder a consultas por nomes presentes e ausentes.

Nas dez montagens seguintes, listar a pasta e consultar o tamanho de outro arquivo pelo sistema levou de 24,30 a 26,77 ms, com mediana de 25,80 ms. Os números excluem a montagem, a pintura do Finder e a latência de uma rede externa. O servidor local ainda retinha o download em todos os casos. As 640 consultas abandonadas após a invalidação não chegaram ao servidor. O teste também confere o conteúdo do download ou a sua recusa após a troca de sessão.

O índice e a lista de nomes ficam juntos. A navegação compartilha os dados imutáveis sem montar um segundo índice. O limite continua em 64 pastas, com uma pasta grande e até 25 mil itens nas demais. A suíte verifica expiração, pedidos simultâneos de atualização e leituras durante a reconstrução do índice. Este caminho não serve bytes de arquivos, consultas de gravação ou o catálogo grande do disco local.

Com 120 mil pares de consulta e leitura por rodada e modalidade, o custo mediano em cache foi de 14,25 µs na fila comum e 15,04 µs na navegação. Nenhum dos 1,44 milhão de pares fez requisições de rede. O ensaio usa um único arquivo pequeno, não inclui o Finder e não mede a velocidade de download.

### Compilação 83

**[Contadores com a conexão em uso](BUILD.md#busca-e-cancelamento-da-fila).** Com um GET bloqueado no WebDAV, o painel recebeu os totais das operações concluídas antes da liberação. Em uma execução ele recebeu depois os dados completos. Na outra, o fechamento cancelou a espera. Em seis protocolos o teste abriu e dispensou os contadores com o envio retido, com e sem troca de sessão. As operações não fizeram pedidos de rede. A leitura dos contadores no meio de um período ocioso manteve a expiração da conexão no tempo previsto.

O ensaio do painel em português e inglês incluiu um envio multipart para S3 com 16 MiB mais cinco bytes. O progresso ao vivo do arquivo inclui partes em curso. Os totais da conexão incluem apenas requisições que já terminaram e podem ser menores durante o envio.

**Troca de sessão.** Uma consulta que escolhia a fila antes da troca de sessão e entrava nela depois podia esperar até o fim do trabalho anterior para descobrir a mudança. O teste reproduziu esse intervalo inclusive sem envio ativo. A fila agora compara a revisão capturada antes de verificar a sessão e recusa a entrada antiga imediatamente.

### Compilação 82

**[Busca em Arquivos e cancelamento](BUILD.md#busca-e-cancelamento-da-fila).** Em cada um dos seis protocolos, foi possível pesquisar outra pasta e a pasta em publicação e calcular o caminho mostrado pelo Finder enquanto o envio permanecia retido. Uma busca que entrou na fila de um volume somente leitura também pode ser cancelada. Com um GET do WebDAV bloqueado, o ensaio descartou dois grupos de 32 consultas, um deles com troca de sessão. A fila não iniciou nenhuma consulta descartada após a liberação. A primeira nova busca fez exatamente uma requisição.

A fila só registra uma consulta para redirecionamento quando já há trabalho em curso. Em seis rodadas alternadas com 60 mil pares de consulta de metadados e leitura de nove bytes por modalidade, as medianas foram 13,62 µs na fila comum e 14,35 µs com navegação. Os 720 mil pares usaram apenas o cache. O ensaio rodou em modo otimizado durante outras verificações locais. Ele mede o custo das chamadas internas e não estabelece um prazo para a interface ou para a rede.

### Compilação 81

**[Navegar durante o envio](BUILD.md#navegação-durante-envios).** O ensaio segura o envio no servidor local e tenta abrir outro arquivo pelo mesmo volume. Na versão anterior, consultar e listar a outra pasta esperou os dois segundos do limite interno nos seis protocolos. A primeira tentativa de correção ainda deixava uma leitura anterior à publicação presa na fila. O teste agora coloca essa consulta explicitamente entre a preparação e o envio. Quando a fila muda, apenas leituras ainda sem execução podem escolher um canal diferente. Cancelar uma consulta na fila ou trocar a sessão a libera sem esperar pelo envio.

O laboratório montou 60 volumes no macOS em dez rodadas, cinco com MinIO e cinco com Moto. Em todas elas, a enumeração da pasta vizinha, a leitura do arquivo e a enumeração da pasta em publicação terminaram antes de liberar o envio. A mediana dessas três operações juntas ficou em 17,65 ms, com máximo de 56,15 ms. As medições usam a ponte montada pelo cliente WebDAV do macOS em loopback. A latência de um servidor externo e o tempo de desenho do Finder ficam fora desse resultado.

| Origem | Montagens | Mediana | Máximo |
| --- | ---: | ---: | ---: |
| SFTP | 10 | 19,72 ms | 56,15 ms |
| FTP | 10 | 14,11 ms | 19,85 ms |
| WebDAV | 10 | 13,44 ms | 34,59 ms |
| S3 | 10 | 14,95 ms | 16,94 ms |
| FTPS explícito | 10 | 19,58 ms | 41,23 ms |
| FTPS implícito | 10 | 18,90 ms | 25,11 ms |

- A consulta do próprio arquivo esperou pela publicação. A pasta em gravação manteve a listagem anterior, sem a reserva do escritor. A sincronização continua fazendo as próprias verificações.
- O leitor extra abre sob demanda. Ele divide com a recuperação de versões o limite de um por servidor e porta, até dois no processo, e respeita memória, energia e banda. A conexão pertence a uma única publicação. Ao terminar, ela fecha na própria fila.
- A troca de sessão interrompeu as seis publicações antes do nome final. O teste exportou os bytes locais e conferiu o conteúdo do servidor de forma independente. A suíte inclui uma disputa entre 1.024 consultas, mudanças de fila e cancelamentos, testes com execução cooperativa restrita e Thread Sanitizer.

### Compilação 80

**[Lotes interrompidos no S3](BUILD.md#recuperação-de-um-lote-do-mac-para-o-s3).** O laboratório encerrou o primeiro processo entre a publicação do segundo arquivo e a verificação. Depois de mover a origem, três processos reabriram o registro. Os testes em MinIO e Moto distinguiram dados confirmados, iguais sem recibo, ausentes e diferentes. Cancelamento e criação de arquivo durante a conferência impediram um relatório parcial. Um cliente Python verificou os históricos e os dados de origem. O painel em português e inglês leu 24 bytes dos 32 aprovados e identificou um item de cada grupo.

Com 1.010 objetos anteriores em cada pasta, o envio dos 12 novos arquivos manteve as contagens da compilação 75. Foram 102 listagens na pasta rasa e 154 na profunda, com 12 PUTs e 12 GETs em cada uma. O registro permanece local.

**Custo do registro.** Uma seleção sintética de 200 mil itens, com nomes curtos, ocupou 21.108.437 bytes em 394 arquivos de controle, sem contar metadados do sistema de arquivos. Ensaio de desenvolvimento no mesmo Mac, com a seleção em memória até o fim. Os tempos e o pico de memória incluem custos do processo de teste. As duas execuções usaram os mesmos dados e produziram os mesmos resultados.

| Medida | Primeira execução | Após limitar temporários e validar os caminhos uma vez |
| --- | ---: | ---: |
| Gravar o plano no disco | 3,74 s | 4,33 s |
| Registrar 199.999 confirmações | 9,74 s | 9,89 s |
| Reabrir e conferir | 2,05 s | 1,48 s |
| Pico de memória residente do processo | 358 MB | 207 MB |
| Memória física do processo após gravar | 227 MB | 96 MB |

A redução de memória aparece durante a gravação das confirmações. As medições isoladas não demonstram melhora de velocidade de gravação. O ensaio de escala exclui rede e arquivos reais do usuário.

### Compilação 79

**[Conferência em lote](../README.md#conferir-o-conteúdo-de-várias-páginas).** Um filtro local reuniu 206 dos 207 arquivos elegíveis em três páginas. A comparação encontrou 103 conteúdos diferentes e 103 iguais. A leitura do filtro no painel separou 112 diferentes e oito iguais em português e inglês.

No WebDAV de teste, dois diretórios com 101 arquivos cada exigiram uma listagem por lado na simulação, outra antes da leitura e uma terceira ao terminar. A seleção consultou apenas os índices em memória. Cada arquivo de cinco bytes com identificador forte exigiu um GET. Com identificador fraco foram duas leituras de cada lado. Uma alteração de mesmo tamanho e data ficou sem confirmação. Cancelamento, falha no segundo GET, erro na última listagem e troca de arquivo durante a conferência impediram a emissão do relatório.

A conferência não bloqueia os arquivos nos dois computadores. O relatório registra uma observação e seu horário. Os fluxos de cópia continuam fazendo suas próprias verificações.

### Compilação 78

**[Comparação pelo conteúdo](BUILD.md#integridade-da-comparação-de-pastas).** A lupa conserva a identidade das pastas e a sessão de cada lado desde a listagem. O teste com alteração WebDAV de mesmo tamanho e data devolvia igualdade porque as duas leituras da origem terminavam antes de começar a leitura do destino. Agora a segunda leitura da origem ocorre ao final. A comparação exige a mesma grafia remota e recusa troca de pasta, mesmo se o arquivo mantiver o inode.

No servidor de teste cada arquivo com ETag forte exigiu um GET. Para o ETag fraco foram dois, inclusive na comparação de arquivos de 4 MiB com o canal principal ocupado. Sem esse canal, a comparação recusa dividir um arquivo sem versão acima de 16 MiB. A troca de sessão interrompeu a consulta antes de outro GET.

### Compilação 77

**[Revisão do disco de edição](BUILD.md#leitura-da-pasta-durante-a-edição).** Uma leitura incompleta interrompeu a primeira revisão WebDAV no ensaio da compilação 75. Não foi possível identificar qual nome mudou nessa execução. O ensaio controlado reproduziu a mesma recusa ao criar um auxiliar `._` entre duas leituras. As etapas de remontagem agora dependem do sucesso da preparação, para que um erro inicial não pareça uma perda de arquivos em etapas posteriores.

Na revisão de edições, uma mudança de metadados da mesma pasta ou dos auxiliares do Mac permite uma única nova tentativa. Duas novas leituras precisam coincidir e os nomes relevantes precisam corresponder byte a byte aos que foram observados inicialmente. Troca de pasta, erro de leitura, alteração na lista de arquivos do usuário ou novo bloqueio de editor interrompem a operação. As verificações estritas das imagens somente leitura, das pendências e dos backups continuam independentes.

Em 14 montagens, as 112 mudanças controladas de auxiliares foram aceitas. Todas as 14 criações de documento e as 14 chegadas de marcador de editor interromperam a revisão em curso. A revisão seguinte localizou a edição. Nenhum PUT ocorreu nesse ensaio.

### Compilação 76

**[Progresso por arquivo no envio revisado](BUILD.md#conferir-envios-de-uma-pasta-local-ao-s3).** A tela de revisão mostra o SHA-256 da origem. Em **Transferências**, a barra acompanha a preparação da cópia privada, a conferência local, o envio e a leitura independente no servidor. A velocidade considera apenas os bytes enviados. As verificações rápidas do Finder dispensam as atualizações intermediárias. Cada lote em andamento mantém no máximo uma atualização pendente.

Com o limite de 4 MiB/s em português e inglês, o painel exibiu o avanço parcial de um arquivo de 16.777.221 bytes no multipart e na releitura. O histórico permaneceu inalterado até a confirmação do lote. O teste pelo disco de edição também verificou um envio de 2 MiB com velocidade e tempo estimado.

### Compilação 75

**[Custo do envio revisado ao S3](BUILD.md#custo-do-envio-revisado-ao-s3).** Com 1.010 arquivos anteriores por pasta e 12 novos de 16 bytes, a versão otimizada reduziu em cerca de 31% os bytes recebidos durante o envio no MinIO local. O custo de preparar a seleção ficou separado. As duas versões fizeram 12 PUTs condicionais e 12 GETs independentes por pasta.

| Destino | Listagens antes → agora | Bytes recebidos antes → agora | Tempo local antes → agora |
| --- | ---: | ---: | ---: |
| `Flat` | 126 → 102 | 8.509.190 → 5.829.260 | 3,62 s → 2,55 s |
| `Catalog/Year/Deep` | 202 → 154 | 9.042.080 → 6.194.288 | 3,61 s → 2,58 s |

Uma consulta de até um objeto fixa a chave e o ETag para a releitura após o envio. O Mountly ainda confere os diretórios antes de criar o objeto, após validar os bytes e ao concluir o lote. Uma exclusão que deixa apenas `nome.extra` na listagem de `nome` interrompe a operação. No Moto, criar `ALREADY` ao lado de `Already` antes do primeiro envio resultou em zero PUTs. Se a grafia concorrente apareceu na leitura de confirmação do primeiro arquivo, o segundo ficou no Mac.

### Compilação 74

**[Progresso das cópias](BUILD.md#custo-e-tráfego-da-cópia-verificada).** A transferência entrega o contador mais recente sem aguardar o desenho do painel. Cada destino pode ter uma única atualização pendente. O app encerra essa entrega antes de remover a linha e recusa mensagens atrasadas de uma cópia anterior do mesmo volume. Em repouso não há timer para atualizar o progresso.

No laboratório local com um arquivo de 8 MiB, aguardar uma resposta da interface durante 400 ms provocou um segundo GET de 7,5 MiB. Em oito rodadas por protocolo com o executor restrito, S3 e WebDAV pediram o arquivo uma vez por par de destinos, com os dois SHA-256 conferidos. O teste do painel em português e inglês também verificou uma troca de tarefa com progresso antigo pendente.

### Compilação 73

**[Envio dos itens novos ao S3](../README.md#enviar-apenas-os-itens-novos-ao-s3).** Depois de comparar uma pasta local com um volume S3 gravável, a simulação permite conferir uma seleção antes de enviar. O destino recebe uma criação condicional por chave. O Mountly confere o conteúdo e a identidade do destino, inclusive ao retomar depois de uma pausa. Um erro interrompe o lote e exige uma nova revisão.

O [ensaio com dois servidores S3 locais](BUILD.md#conferir-envios-de-uma-pasta-local-ao-s3) preservou os bytes dos concorrentes. A revisão em português e inglês criou seis arquivos e um marcador de pasta vazia. O arquivo existente ficou intacto e o arquivo oculto permaneceu no Mac. A tentativa de usar uma aprovação após a ejeção foi recusada. No Moto, a criação tardia de outra chave com mudança apenas de maiúsculas interrompeu a confirmação, inclusive quando a diferença estava no nome da pasta. Ambas as cópias ficaram disponíveis para revisão.

### Compilação 72

**[Leituras com o executor do Swift ocupado](BUILD.md#concorrência-e-falhas-de-transporte).** Uma consulta síncrona de atributos ao volume podia ocupar o último trabalhador disponível enquanto o macOS esperava a resposta do próprio Mountly. O servidor WebDAV e o de imagens agora usam uma fila concorrente compartilhada do sistema, inclusive ao agrupar leituras. O app não cria uma thread dedicada por disco nem consulta os volumes em intervalos fixos.

O teste sem montagem esgotou o prazo de três segundos na compilação 70 e passou em 75 ms na corrigida. Cinco rodadas no mesmo Mac com a restrição ativa passaram com os dois tipos de volume e a verificação do sistema de arquivos. Cada rodada terminou entre 1,17 e 1,53 s. Os tempos incluem anexar e ejetar os dispositivos de teste.

Na cópia de 128 MiB a partir da imagem montada, a mediana de três leituras foi de 752 ms, ante 756 ms na compilação 70. O servidor local simulou 10 ms de espera. Com oito volumes e 16 MiB por volume, a reserva máxima em uso passou de 24 MiB para 2 MiB sob pressão crítica simulada, sem repetir bytes nem deixar lacunas. São medidas de laboratório, com compilação de depuração.

Ao copiar para dois destinos, um atraso no executor também podia levar a uma retomada desnecessária pela rede. A [simulação com 8 MiB](BUILD.md#custo-e-tráfego-da-cópia-verificada) repetiu 7,5 MiB na compilação 70. Na 72, as doze execuções de depuração entre S3 e WebDAV pediram o conteúdo uma vez por par. Os leitores de uma cópia dupla usam uma fila compartilhada com prioridade de utilitário. Os limites de memória e o prazo para aguardar um leitor lento foram mantidos.

### Compilação 71

**[Fila de cópias](../README.md#ordenar-cópias-na-fila).** As revisões dos novos arquivos de um volume remoto para uma pasta local agora podem aguardar na fila de Transferências. Há busca, reordenação, remoção e pausa após o item atual. A execução só vale para as tarefas presentes ao clicar em **Iniciar fila**.

A fila conserva um resumo da listagem e referências fracas à conexão. Ao iniciar cada tarefa, o Mountly relê as duas árvores e confere as grafias, versões e a identidade das pastas. No [ensaio de 10 mil arquivos](BUILD.md#retomada-de-pastas) com versão forte e seleção completa, o resumo da listagem ocupou 32 bytes, além dos dados fixos da tarefa. O ensaio manteve as oito consultas de listagem e um GET por arquivo. Seleções parciais guardam índices e arquivos sem versão forte também guardam os resumos de conteúdo.

Em uma sessão de teste com dois volumes, a fila respeitou a ordem, a pausa e o volume ocupado. Uma criação concorrente preservou os bytes locais e impediu o início da tarefa seguinte. A fila voltou a executar após o comando explícito.

### Compilação 70

**[Copiar apenas os itens novos](../README.md#copiar-apenas-os-itens-novos).** A revisão usa o filtro da prévia inteira. A confirmação começa uma cópia do remoto para uma pasta local, com pausa e cancelamento. Nomes já ocupados ficam intactos. O Mountly confere as versões, os arquivos temporários e a identidade das pastas antes de criar cada nome. A publicação é exclusiva por item. Uma disputa no último instante pode deixar parte do lote concluída.

O [laboratório WebDAV](BUILD.md#retomada-de-pastas) copiou 10 mil arquivos de oito bytes em 4,61 s depois da confirmação em uma execução local. Foram 25 avisos de progresso, um GET por arquivo e oito consultas de listagem desde a simulação. O pico de memória residente do processo de teste cresceu 5,0 MiB na fase de cópia. Os números refletem o servidor no próprio Mac.

A cópia preservou um arquivo local de mesmo tamanho e trouxe uma subpasta com nome acentuado e um arquivo vazio em S3, WebDAV, SFTP, FTP e FTPS explícito e implícito. As interrupções de rede, trocas de versão e mudanças de conteúdo sem variação de tamanho foram recusadas antes da publicação. O teste com um nome ocupado após a última verificação manteve a versão concorrente e o primeiro arquivo já concluído.

### Compilação 69

**[Prévia de transferência](../README.md#simular-uma-transferência).** A comparação de pastas agora simula a cópia nos dois sentidos. A prévia separa conflitos, itens que já existem e arquivos ainda sem conferência. A busca por caminho roda fora da interface. Fechar a janela interrompe a listagem e libera o resultado.

No [laboratório com WebDAV local](BUILD.md), a prévia de 10 mil arquivos levou 0,23 s em uma execução. Incluindo uma segunda leitura para detectar mudanças, foram quatro consultas de listagem, nenhum GET e nenhuma escrita. A conferência identifica trocas de pasta, de sessão, de nome e de versão disponível nos metadados. Em servidores sem versão forte, o conteúdo pode mudar sem alterar o tamanho e a data.

### Compilação 68

**[Cache em outro SSD](../README.md#escolher-o-ssd-para-o-cache).** A opção em Ajustes → Desempenho inclui revisão da pasta, status do disco e volta ao padrão. Ao selecionar um local, o Mountly cria uma subpasta privada. O cache permanece desativado por padrão. A configuração personalizada deixa o primeiro acesso ao disco para a primeira leitura. Uma notificação de montagem só libera uma nova tentativa.

O [ensaio com duas imagens APFS](BUILD.md#cache-em-outro-volume) ejetou o volume, recusou outro com o mesmo nome e conteúdo e reutilizou os blocos do primeiro com o número de dispositivo alterado. S3 e WebDAV entregaram os mesmos bytes pela rede durante a indisponibilidade e leram o bloco do disco original sem novo download após o retorno. O teste de seleção também encontrou dois falsos negativos ao comparar caminhos locais por grafias diferentes. A verificação agora compara os componentes normalizados dos dois lados.

Os 306 testes passaram com MinIO, Moto e Thread Sanitizer. A interface em português e inglês preservou a preferência local e omitiu o caminho no backup portátil. Os testes de troca usaram discos virtuais. Falhas de um cabo ou controlador físico podem ter tempos de resposta diferentes.

### Compilação 67

**[Proteção do cache de leitura](BUILD.md#chaves-e-blocos-do-cache-de-leitura).** O cache abre a pasta por operação e confere a identidade antes de usar os arquivos. A publicação exige um nome livre. A limpeza só remove um bloco com identidade e estado confirmados, ou após conferir o conteúdo e seu resumo. Uma leitura iniciada antes da limpeza ou reconfiguração perde a permissão de gravar no cache. Os testes reproduziram 11 perdas de arquivos descartáveis alheios ao cache. Depois do ajuste, todos foram preservados.

A gravação envia o bloco e o resumo de 32 bytes separadamente, sem copiar todo o conteúdo para acrescentar o resumo. Em 12 lotes por versão, alternando entre as compilações 65 e 67, a mediana para gravar 64 blocos de 512 KiB caiu de 34,12 ms para 23,64 ms. A leitura verificada passou de 18,31 ms para 17,87 ms e a limpeza de 3,26 ms para 6,08 ms. As medidas são locais e incluem o cache do macOS.

**[Testes em computadores com poucos núcleos](BUILD.md#concorrência-e-falhas-de-transporte).** Duas execuções no GitHub esgotaram o prazo durante a suíte inicial. No Mac, um teste de leitura travou com o executor cooperativo limitado. O produtor de teste esperava a confirmação do leitor na única thread disponível. Os três produtores passaram a usar filas separadas, como o transporte do app. A suíte de 302 testes passou com a restrição, com MinIO e com o Thread Sanitizer.

### Compilação 66

**[Custo de uma chave de cache](BUILD.md#chaves-e-blocos-do-cache-de-leitura).** A conversão de bytes em texto hexadecimal passou a usar uma única tabela. O mesmo código atende nomes do cache, pastas de cópia, registros de edição e conferência dos dados. O teste de compatibilidade compara os 256 valores de byte e o nome completo de um bloco com acentos em duas formas de Unicode.

No mesmo Mac, 12 lotes de 20 mil chaves por versão, alternados entre as duas compilações otimizadas, deram mediana de 21,37 µs por chave na 65 e 1,21 µs na 66. O ensaio de leitura em disco mede separadamente o tempo de recuperar e conferir os dados. A mediana para 64 leituras de 512 KiB foi de 17,45 ms e 17,47 ms. A melhora é específica da preparação da chave. As rodadas de 298 testes passaram com MinIO e Thread Sanitizer.

### Compilação 65

**[Retomada de pastas vazias no S3](RECOVERY.md#retomar-uma-transferência-para-s3).** O Mountly registra cada tentativa antes de criar o marcador e confirma o objeto pelo caminho exato, tamanho zero, ETag, data e ID de versão quando disponível. Uma pasta removida após a tentativa não é recriada na retomada. Em cada gravação de uma entrega dentro de uma pasta existente, uma consulta de até uma chave confirma que o prefixo ainda contém um objeto atual. Outro cliente ainda pode agir no intervalo entre a consulta e a criação condicional.

Antes da correção, uma pasta excluída reapareceu na segunda tentativa. Um objeto de terceiro também bastava para confirmar uma pasta sem o marcador. O Moto com versionamento continuou anunciando um prefixo sem chaves atuais e o app chegou a escrever nele. Depois do ajuste, passaram [70 cenários sem versionamento e 75 com versionamento](BUILD.md#retomada-de-envios-ao-s3), inclusive com Thread Sanitizer. Os 296 testes passaram com MinIO, Moto e Thread Sanitizer.

### Compilação 64

**[Destino da cópia para o S3](BUILD.md#retomada-de-envios-ao-s3).** O Mountly mantém a grafia efetiva da pasta escolhida durante a revisão e no diário do lote. Antes de criar um objeto ou uma pasta vazia, o cliente confirma o caminho exato e a presença da pasta de destino original. A revisão final inclui as pastas vazias. Uma operação interrompida em uma versão anterior pode exigir [um novo nome de destino](RECOVERY.md#retomar-uma-transferência-para-s3).

Os testes reproduziram envio para um prefixo renomeado, recriação de prefixo removido e confirmação incorreta de uma pasta vazia que outro cliente havia apagado. Após o ajuste, os 45 cenários passaram com MinIO, Moto e Thread Sanitizer. Um segundo cliente conferiu as chaves e os bytes. Os 295 testes passaram com MinIO e Thread Sanitizer.

### Compilação 63

**[Origem de pastas, seleções e envios ao S3](BUILD.md#nome-da-pasta-em-uma-transferência).** O Finder pode informar a mesma letra acentuada com outra sequência de bytes. O Mountly resolve a grafia real na primeira consulta e inclui o caminho completo da origem na identificação do lote. Uma pausa durante a transferência exige nova conferência antes do próximo item, mesmo se o usuário retomar imediatamente.

Antes do ajuste, o laboratório publicou 48 pastas e terminou 10 envios após o servidor mudar a grafia de uma pasta. Uma solicitação inicial válida com nome equivalente também foi recusada. Os 78 cenários de troca passaram com MinIO, Moto e Thread Sanitizer. A rodada de 294 testes e o ensaio WebDAV com interrupção após 8 mil dos 10 mil arquivos também passaram.

### Compilação 62

**[Retomada do segundo destino](BUILD.md#custo-e-tráfego-da-cópia-verificada).** Na cópia dupla de 16 MiB, uma trava local de 1,1 segundo exigia 17 GETs. O Mountly agora volta a conferir a origem e abre uma leitura condicional no primeiro byte pendente quando a conexão de transferência fica livre. Os testes S3 e WebDAV usaram dois GETs no total, ou três quando a conexão continuou ocupada e foi necessário um intervalo intermediário.

A interrupção no meio de um bloco na retomada exigiu um terceiro GET no deslocamento exato. Um ETag diferente e uma resposta 412 impediram a publicação do destino afetado. Cancelar antes de retomar evitou uma nova leitura. A outra cópia permaneceu íntegra. Passaram 294 testes em MinIO, Moto e Thread Sanitizer.

### Compilação 61

**[Blocos adaptativos na cópia verificada](BUILD.md#custo-e-tráfego-da-cópia-verificada).** O primeiro bloco continua em 128 KiB. Com pelo menos 8 MiB restantes, sem limite de banda e com memória disponível, três blocos rápidos permitem passar a 256 KiB. Uma amostra acima de 32 ms ou pressão de memória desfaz o aumento. A cópia simples só obtém a reserva se puder preservar os dados em cache. A cópia dupla reutiliza a própria reserva. O primeiro bloco gravado já gera uma atualização de progresso em cópias grandes.

O teste local alternou as compilações 60 e 61, otimizadas, com objetos de 32 MiB servidos em loopback por S3 e WebDAV. Foram 96 operações, com 12 amostras de cada cenário em cada compilação, incluindo cancelamentos. A tabela mostra as medianas. A memória corresponde à ocupação do processo Swift no fim da operação, incluindo o próprio teste.

| Cenário | CPU do processo | Duração | Primeiro progresso | Memória |
| --- | --- | --- | --- | --- |
| Um destino, 60 | 39,48 ms | 38,00 ms | 22,53 ms | 14.233 KiB |
| Um destino, 61 | 37,36 ms | 36,88 ms | 1,88 ms | 14.897 KiB |
| Dois destinos, 60 | 78,30 ms | 42,09 ms | 25,66 ms | 14.657 KiB |
| Dois destinos, 61 | 71,11 ms | 38,46 ms | 1,95 ms | 15.377 KiB |

Cada operação usou um GET. O cancelamento de um destino da dupla levou 0,42 ms na mediana da compilação 61. Com aviso de pressão simulado, os blocos voltaram a 128 KiB e a reserva foi liberada. No ensaio de latência de 6 ms a cada 64 KiB, os blocos permaneceram em 128 KiB. A suíte passou com 293 testes, incluindo MinIO, Moto e Thread Sanitizer. Esses tempos medem o cliente local e não incluem a latência de um provedor externo.

### Compilação 60

**[Cópia dupla com um destino lento](BUILD.md#custo-e-tráfego-da-cópia-verificada).** Uma [execução no GitHub](https://github.com/thiagomiranda3/Mountly/actions/runs/52480731963) registrou dois GETs no S3. Um atraso local de 240 ms no fim de um arquivo de 4 MiB reproduziu a segunda leitura, com 631.668 bytes adicionais. O Mountly conserva o trecho final quando cabem até 1,5 MiB, incluindo os blocos em uso, na reserva de 2 MiB do par. A mudança só vale para dois destinos com memória reservada.

A bateria de 70 cópias e cancelamentos em S3 e WebDAV conferiu o conteúdo e os intervalos. O caso de atraso no fim passou com uma única leitura. Na interrupção de 1,1 s no início, o outro destino terminou primeiro e a retomada solicitou o trecho pendente. As 290 verificações passaram com MinIO, Moto e Thread Sanitizer.

### Compilação 59

**[Comprovantes de cópia para o S3](RECOVERY.md#retomar-uma-transferência-para-s3).** As cinco origens reproduziram o descarte indevido de arquivos que ocuparam os nomes de trabalho. A nova operação cria o comprovante de forma exclusiva antes do PUT, confere a identidade dos dois arquivos mesmo após reiniciar e sincroniza o diário antes da limpeza. Um lote antigo ou um arquivo temporário sem comprovação fica preservado para revisão.

Nos [ensaios com MinIO e Moto](BUILD.md#retomada-de-envios-ao-s3), a interrupção antes do envio resultou em um PUT na retomada. A perda da resposta após o envio exigiu apenas verificação. Uma substituição dos mesmos bytes com ETag idêntico e data diferente interrompeu o restante do lote. O verificador externo conferiu os objetos do S3 e a origem. Passaram os 288 testes, inclusive a execução com Thread Sanitizer.

### Compilação 58

**[Revisão final da pasta offline](BUILD.md#retomada-de-pastas).** Nos seis transportes, trocar uma subpasta durante o download fazia o arquivo aparecer na nova pasta temporária, apesar da recusa do lote. A cópia agora mantém a pasta original aberta e confirma seu identificador antes de salvar cada arquivo. Depois da leitura local e da nova conferência remota, o Mountly compara um resumo dos metadados locais. Pausar nessa fase exige repetir a revisão.

Os ensaios locais preservaram os arquivos após edição com tamanho e data mantidos, troca por outra cópia dos mesmos bytes, inclusão de nome novo, cancelamento e pausa. O teste de pausa curta contou duas revisões. Passaram as 288 verificações com MinIO e Moto, a rodada com Thread Sanitizer e a retomada de 10 mil arquivos WebDAV.

### Compilação 57

**[Integridade do lote interrompido](BUILD.md#retomada-de-pastas).** O novo diário vincula o lote ao volume, à pasta de trabalho, às subpastas e ao arquivo de progresso. A troca da área temporária interrompe a atualização dos registros. O Mountly recusa a substituição de registros completos e verifica os itens presentes antes da limpeza. Um lote de versão anterior deve ser preservado se o app recusar a retomada.

O laboratório WebDAV interrompeu o processo após 8.000 arquivos. A troca da árvore e a substituição do diário foram recusadas sem novo GET. Após restaurar a área original, o cliente releu um arquivo com o registro final truncado e baixou os 2.000 pendentes. O teste externo conferiu os 10.000 arquivos individualmente. Os seis transportes passaram na retomada de pastas e as cinco origens compatíveis passaram no envio entre protocolos. A suíte de 285 testes passou com e sem Thread Sanitizer.

### Compilação 56

**[Retomada após ejetar e reconectar o destino](BUILD.md#retomada-após-ejetar-o-destino).** O macOS pode atribuir outro número ao mesmo dispositivo. Antes do ajuste, o teste com duas imagens APFS recusou a pasta até no disco original. O novo registro usa o UUID do volume local quando o sistema de arquivos fornece identificadores persistentes. Os identificadores e as datas de criação da pasta, do conteúdo e do registro continuam obrigatórios, além da conferência dos bytes.

O teste recusou a pasta copiada para a segunda imagem, conservou seus arquivos e retomou 128 KiB no volume original após a troca de número. O laboratório de interrupção em S3 e as duas execuções de 280 testes, com e sem Thread Sanitizer, passaram.

### Compilação 55

**[Proteção de cópias locais e retomadas](BUILD.md#retomada-de-um-arquivo-s3).** O temporário, sua pasta e o registro de progresso são conferidos antes da retomada, atualização e publicação. A troca do registro conserva a versão anterior até o Mountly confirmar o que foi deslocado. A limpeza não deve apagar um novo arquivo que ocupe o mesmo caminho. Um registro antigo sem identidade dos arquivos fica [preservado para revisão](RECOVERY.md#retomar-uma-cópia-offline).

- Os 13 cenários iniciais de troca de arquivos, troca de pasta, edição e cancelamento falharam antes da correção e passaram depois. O teste com encerramento abrupto confirmou a recusa de substituições com conteúdo idêntico. MinIO e Moto reutilizaram respectivamente 16.875.156 e 16.824.240 bytes confirmados.
- No exFAT, o primeiro bloco alocado pode mudar o identificador de um arquivo que começou vazio. A preparação dentro da pasta privada de edição usa criação exclusiva. A transição exige que o descritor aberto e o nome apontem para o mesmo arquivo, e a instalação confere o SHA-256 do conteúdo. Os testes de dois discos passaram nos seis transportes com MinIO e com Moto. A suíte local de 278 testes e o ensaio de 44 mudanças de nome passaram com e sem Thread Sanitizer.

**Custo da escrita local.** Medianas de nove execuções alternadas por compilação em modo otimizado, com 32 MiB de dados por caso. A medição inclui criação, SHA-256 incremental, gravação e sincronização. Não inclui rede nem a conferência posterior.

| Bloco | CPU na 54 | CPU na 55 | Tempo decorrido na 54 | Tempo decorrido na 55 |
|---|---:|---:|---:|---:|
| 16 KiB | 23,71 ms | 33,19 ms | 26,47 ms | 35,86 ms |
| 128 KiB | 16,38 ms | 17,51 ms | 18,37 ms | 19,56 ms |
| 1 MiB | 15,32 ms | 15,31 ms | 17,33 ms | 17,34 ms |

A transferência contínua normalmente entrega pelo menos 128 KiB por bloco. Nesse caso, o pico de memória do processo de testes cresceu 48 KiB durante a escrita na compilação 55 e 32 KiB na 54. A medição depende do pico anterior do processo de testes.

### Compilação 54

**Pedidos de indicadores no Finder.** Os 15 segundos de validade começam na chegada do primeiro pedido sem janela aberta. Uma fila principal ocupada podia atrasar o início da contagem, deixando um caminho antigo aparecer em uma nova sessão. A fila verifica o prazo ao receber outra solicitação e ao entregar os caminhos para o app. A limpeza continua usando um único despertar por conjunto pendente. Janelas abertas não têm temporizador.

O teste impede que a fila principal execute o temporizador antes da reconexão. Antes da correção, o cliente recebeu o pedido vencido e carregou um caminho antigo na janela nova. Depois, os dois casos passaram. O teste do temporizador aguarda a conclusão da tarefa real. A suíte passou com 269 testes e o ensaio local completou 128 trocas XPC, com 6,2 segundos de espera inicial. O ensaio usa uma conexão anônima de laboratório e não habilita a extensão no Finder do usuário.

### Compilação 53

**[Cópias com mudança de nome na origem](BUILD.md#troca-de-nome-durante-a-cópia).** O Mountly fixa a grafia do caminho completo na abertura do arquivo. Quando a transferência volta de uma pausa, confere a origem antes de continuar a leitura. Se a pausa acontecer na verificação final, a conferência é repetida antes de publicar no destino.

- Antes da correção, nos 12 casos de troca durante a pausa inicial, o cliente ainda pediu conteúdo. Depois da correção, houve zero pedidos de conteúdo nesses casos.
- Passaram 44 trocas de nome em cada execução com MinIO e Moto. O laboratório também passou com MinIO sob Thread Sanitizer. Em cada operação o cliente preservou o novo nome remoto e recusou a publicação local.
- Os 24 casos de troca durante um envio e os 268 testes da suíte local passaram. A suíte também passou sob Thread Sanitizer. Um teste adicional dentro da suíte confere a retomada ou o cancelamento de 32 leitores aguardando o mesmo controle.

### Compilação 52

**[Menos uma consulta ao enviar por SFTP, FTP e FTPS](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp).** Em um envio individual, a listagem após a criação da reserva também confirma o estado do destino. Os dados anteriores à reserva são descartados. Operações com vários nomes mantêm a consulta separada.

- Nos 24 cenários da compilação 51, as chamadas de transporte caíram de 474 para 458. Cada criação e substituição nos quatro modos com reserva economizou uma listagem. O número de leituras de conteúdo permaneceu igual.
- As 33 situações em FTP e FTPS passaram, incluindo outro cliente que cria o destino durante a reserva ou o envio. As 360 disputas com oito escritores tiveram um vencedor cada e todos os 2.880 arquivos de origem permaneceram íntegros.
- Os 24 casos de troca de nome passaram. O laboratório com dois processos conferiu 2.000 operações, 836 versões, 215 exclusões e 48 interrupções. As 197 edições que perderam a disputa continuaram disponíveis e não houve repetição de PUT.

### Compilação 51

**[Confirmação do caminho completo](BUILD.md#troca-de-nome-após-a-publicação).** Outra aplicação pode trocar um nome em forma composta pela forma decomposta enquanto o Mountly confere a gravação. A leitura pode devolver os mesmos bytes sob o novo nome. Antes da mudança, 22 de 24 disputas encerraram a operação com sucesso no laboratório com MinIO.

As duas conferências agora comparam o caminho completo com a grafia usada para publicar. Incluem todos os diretórios e a identidade final do arquivo. Os 24 casos passaram tanto com MinIO quanto com Moto, inclusive em nova execução com MinIO sob Thread Sanitizer. Cada conflito preservou a cópia local e o nome escolhido no servidor.

Nos 24 testes de criação e substituição, as compilações 50 e 51 fizeram as mesmas 474 chamadas de transporte, com contagens idênticas por operação. Um arquivo de 8 KiB a três pastas da raiz precisou de 32 chamadas para substituição em FTP, FTPS ou SFTP, 25 em WebDAV e 18 em S3. As suítes locais de 267 testes passaram com e sem Thread Sanitizer.

### Compilação 50

**[Nomes Unicode na gravação e na recuperação](BUILD.md#nomes-unicode-entre-o-finder-e-o-servidor).** Um acento combinante no início do nome podia se juntar à barra anterior ou ao espaço da listagem Unix. Antes da correção, o laboratório recebeu quatro erros de formato e dois itens ausentes. O código agora separa os caminhos pelos bytes UTF-8 e conserva o nome confirmado no diário de envio.

- Os seis transportes passaram com MinIO e com Moto para S3. Em cada execução foram seis volumes de rede e seis discos de edição, com conferência independente de nomes e conteúdo após a ejeção.
- O teste abriu um mesmo arquivo com o acento composto no Mac e decomposto no servidor. As edições chegaram ao nome esperado. Também preservou um arquivo homônimo na raiz e outro em uma pasta de grafia diferente.
- Um teste separado reproduziu a aceitação de uma grafia diferente pelo registro de recuperação. A nova verificação recusou a divergência antes da reserva e da publicação. Foi possível reabrir e exportar o conteúdo do diário.

### Compilação 49

**[Custo local dos indicadores](BUILD.md#custo-da-rolagem).** A validação percorre o nome uma vez. A fila circular libera os nomes removidos sem deslocar até 255 outras entradas. A extensão distingue a barra de uma marca de combinação no início do nome seguinte, mesmo quando o Swift mostra os dois como um único caractere.

| Fila de indicadores | Itens por execução | Compilação 48 | Compilação 49 | Redução |
| --- | ---: | ---: | ---: | ---: |
| Nomes curtos | 12.000 | 461 ns | 249 ns | 46,0% |
| Vários idiomas | 12.000 | 957 ns | 439 ns | 54,1% |
| 120 pastas | 2.000 | 10.647 ns | 4.572 ns | 57,1% |
| Próximos a 4 KiB | 1.000 | 28.043 ns | 15.574 ns | 44,5% |

Tempos de CPU por pedido em modo otimizado. Mediana de cinco execuções alternadas em cada versão, cada uma com cinco amostras. Os resultados de validação, resolução e ocupação final coincidiram nos 12 casos. O teste de ordem comparou 8.192 pedidos com uma fila simples, incluindo as remoções dos ícones já exibidos. A validação também foi comparada com a anterior em 2.744 combinações e nos limites de tamanho e profundidade. O ensaio não mede a velocidade de desenho do Finder.

### Compilação 48

**[Reconexão dos indicadores do Finder](BUILD.md#indicadores-no-finder).** Antes, um pedido de ícone feito durante a abertura podia sumir depois de três segundos, mesmo com a pasta aberta. Agora a extensão preserva os caminhos das pastas observadas e descarta os estados da conexão anterior. A fila atende até quatro volumes em espera, sem temporizador para pastas abertas. Pedidos avulsos expiram em 15 segundos.

- No laboratório, uma conexão anônima levou 2,15 s para entregar a primeira chamada. A resposta chegou em menos de 2 ms após a entrega. Um atraso artificial de 6,2 s antes do envio reproduziu o vencimento do antigo prazo de 5 s. O registro anterior da integração não permite atribuir a falha no GitHub à mesma etapa.
- Com os prazos separados, 64 conexões consecutivas, incluindo a primeira atrasada, receberam os dois estados esperados. Há ensaios independentes de falta de entrega, falta de resposta, reconexão com nomes idênticos, Unicode, 12 mil solicitações e fechamento de pastas aninhadas.
- Os 257 testes passaram com servidores locais e com Thread Sanitizer. A extensão permaneceu desativada. A conferência dos ícones em janelas reais do Finder continua em M32.

### Compilação 47

**[Progresso da preparação no Mac](BUILD.md#indicador-de-preparação-e-envio).** O painel distingue a recepção do Finder, a gravação local, a conferência de conteúdo, a preparação da cópia privada e a consulta ao destino. O resumo de rede começa a medir a velocidade no primeiro corpo enviado. As etapas locais usam os contadores das operações existentes, sem nova leitura ou temporizador. O painel descarta valores atrasados, inclusive após o encerramento.

- Em dez segundos simulados, 10.001 amostras resultaram em 40 atualizações. Uma preparação abaixo de 250 ms não emitiu eventos extras.
- Na execução otimizada, um milhão de chamadas sintéticas ao contador usou 24 ms de CPU. Quatro clones de 256 MiB levaram 176 ms e não geraram avisos. Quatro cópias sem clonagem levaram 440 ms e geraram três avisos no total. Esses tempos variam com a carga do Mac.
- As oito transmissões do teste de troca da origem terminaram no contador exato, inclusive os 16.777.229 bytes do multipart. A interface passou nos dois idiomas com arquivo de 2 MiB no disco de edição e servidor SFTP local.

### Compilação 46

**[Recuperação da consulta inicial em FTP e FTPS](BUILD.md#desconexão-antes-e-depois-da-reserva-no-ftp).** Reproduzimos uma interrupção com o mesmo erro de transporte que apareceu na disputa da compilação 45. A causa da queda intermitente original permanece desconhecida. Agora, se a conexão cair ao resolver o caminho antes de qualquer alteração remota, o envio pode consultar o caminho uma segunda vez, com cache limpo. Mudança de sessão e cancelamento interrompem a operação. Nenhum comando de escrita é repetido pelo mecanismo.

Em 24 cenários, o servidor confirmou três recuperações da primeira listagem e três casos de resposta perdida após a publicação. Cada um desses seis casos gerou um único envio e uma única renomeação. Os outros 18 não transmitiram o arquivo. Todas as 21 operações sem confirmação mantiveram uma cópia local exportável. A disputa de oito escritores passou em 60 rodadas por conexão, com um vencedor por rodada e os 2.880 arquivos de entrada intactos.

### Compilação 45

**[Reserva durante o recebimento e aviso no menu](BUILD.md#recepção-de-um-documento-com-pouco-espaço).** O Finder, o disco de edição e os arquivos Apple Archive usam o mesmo gravador. Se o tamanho for conhecido, ele solicita espaço antes de receber o corpo. Em fluxos de tamanho desconhecido, avança por janelas de 1 MiB, ajustadas ao último espaço disponível. Dados incompletos ficam em recebimento e não iniciam a publicação. O destino precisa continuar sendo o arquivo original do diário.

No teste sem tamanho anunciado, a versão anterior escreveu 140 MiB e deixou 49.754.112 bytes livres. Com a correção, foram aceitos 123 MiB e recusado o próximo bloco, com mais de 64 MiB livres. A exportação dos 123 MiB correspondeu byte a byte à entrada. Também foram exercitados dois gravadores, uma cópia concorrente, cancelamento, troca de caminho, conteúdo excedente e fechamento prematuro.

O cliente WebDAV do macOS sinalizou falha ao tentar salvar 8 MiB e ejetou o volume de teste. O servidor conservou o documento de 128 KiB sem receber pedidos de alteração. O menu manteve um aviso para salvar uma cópia local mesmo depois da ejeção. Uma gravação bem-sucedida do mesmo arquivo remove o aviso. A interface foi exercitada nos dois idiomas.

Em uma execução ampla, uma conexão FTPS caiu antes do registro da reserva e a disputa de criação terminou sem vencedor. A bateria repetida passou e o teste isolado com 30 rodadas por modalidade confirmou 180 vencedores e os 1.440 arquivos de origem intactos. A falha intermitente motivou um teste separado de desconexão em etapas específicas.

### Compilação 44

**[Espaço temporário para envios simultâneos](BUILD.md#espaço-para-envios-simultâneos).** Duas cópias sem clonagem podiam contar com os mesmos blocos livres. No volume HFS+ de teste, sobraram 33.550.336 bytes antes da correção e 115.056.640 depois. Um dos dois pedidos foi recusado com 507. Após conclusão, cancelamento ou falha de escrita, uma nova tentativa passou.

| Preparação local de 256 MiB por envio | Tempo | Bytes privados dos temporários | Aumento do máximo de RSS |
|---|---:|---:|---:|
| 1 clone APFS | 127 ms | 0 | 48 KiB |
| 1 cópia | 423 ms | 268.435.456 | 272 KiB |
| 4 clones APFS | 208 ms | 0 | 3.088 KiB |
| 4 cópias | 669 ms | 1.073.741.824 | 896 KiB |

Uma execução otimizada, sem rede, com a mesma origem. Os máximos são cumulativos no processo de teste. A medição de memória física antes e depois das quatro clonagens passou de 13.042.408 a 16.204.520 bytes. Os dez descritores foram fechados e os conteúdos conferiram com o original. Se os blocos compartilhados forem alterados, os clones podem passar a ocupar mais espaço.

### Compilação 43

**[Reutilização da sessão de controle no FTP e no FTPS](BUILD.md#leituras-até-o-fim-no-ftp-e-ftps).** Uma faixa limitada faz a [libcurl encerrar a transferência com ABOR](https://github.com/curl/curl/blob/master/lib/ftp.c) e descartar a sessão de controle. Para um intervalo que termina no último byte conhecido, o Mountly solicita o arquivo inteiro ou [indica apenas o início](https://curl.se/libcurl/c/CURLOPT_RESUME_FROM_LARGE.html). O receptor mantém o limite de bytes e rejeita um tamanho incompatível. Uma leitura no meio continua limitada às posições solicitadas.

| 80 leituras por conexão | Antes | Depois | Logins antes e depois | Comandos ABOR antes e depois |
|---|---:|---:|---:|---:|
| FTP | 185 ms | 45 ms | 80 → 1 | 80 → 0 |
| FTPS explícito | 270 ms | 109 ms | 80 → 1 | 80 → 0 |
| FTPS implícito | 212 ms | 77 ms | 80 → 1 | 80 → 0 |

Tempos de uma execução em loopback com arquivo de 16 bytes, alternando leituras completas e a partir do sexto byte. Medem o custo de abrir e fechar sessões. Na repetição com 500 leituras por modalidade, os servidores contaram 500 RETR, 250 REST, um USER e zero ABOR por modalidade. As 1.500 respostas tiveram os bytes esperados.

### Compilação 42

**[Origem estável até a última parte](BUILD.md#troca-da-origem-durante-o-envio).** No MinIO de laboratório, uma troca depois da conferência de conteúdo podia fazer o S3 publicar outra revisão. A releitura final detectava o problema tarde demais. Em FTP, FTPS, WebDAV e SFTP, a divergência impedia publicar o temporário. Agora os protocolos leem do mesmo arquivo privado que forneceu o SHA-256. O envio usa um descritor aberto mesmo se o caminho original for substituído. Em APFS, o Mountly tenta clonar os blocos. A alternativa usa blocos de 256 KiB e dispensa manter o arquivo inteiro na memória.

Um segundo cliente conferiu a revisão aprovada em oito cenários, inclusive após a primeira parte do multipart. O Mac preservou os bytes alterados. As duas alternativas funcionaram com arquivos vazios, pequenos e maiores que o buffer. Um volume HFS+ descartável de 192 MiB confirmou também a recusa por falta de espaço e a preservação do original.

### Compilação 41

**[Conferência antes da limpeza local](RECOVERY.md#recuperação-por-volume).** A remoção recursiva de uma pendência confirmada apagou uma edição tardia e seis arquivos extras em [testes de laboratório](BUILD.md#alterações-locais-durante-a-confirmação). Agora o gravador registra a pasta, os arquivos e os comprovantes que criou. Ele compara o conjunto e a identidade dos itens antes da remoção individual. Uma divergência deixa a pendência para revisão. A verificação usa os metadados associados à leitura de preparação para evitar uma segunda leitura completa no caminho normal.

Um cliente independente leu os bytes enviados enquanto o diário continuou com a alteração local em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3. A confirmação não gerou novo envio. Alterar a origem antes da transmissão é um caso separado, acompanhado em M86.

### Compilação 40

**[Aviso de pasta de recuperação indisponível](RECOVERY.md#recuperação-por-volume).** Ao retirar o acesso à pasta de um perfil de demonstração, a versão anterior informou zero pendências e permitiu excluir a conexão. A nova versão preservou o perfil, contou também os diários ocultos pelo Finder e distinguiu o primeiro uso de uma pasta inacessível. Os Atalhos informam a falha. A exclusão, a ejeção por atalho e o envio automático exigem que o app consiga conferir a fila.

O [teste de interface](BUILD.md#pasta-de-recuperação-indisponível) repetiu o cenário em português e inglês, inclusive com uma gravação SFTP sem confirmação. O envio permaneceu pausado e a consulta local não fez requisições ao servidor. Após a recuperação do acesso, a fila voltou a mostrar a edição com os mesmos bytes.

### Compilação 39

**[Pendências por página](RECOVERY.md#recuperação-por-volume).** Com 192 pendências SQLite, a lista antiga abriu 384 diários ao aparecer e mais 2.304 em 12 atualizações de progresso. O novo painel abriu 12 diários e manteve a página em memória durante as 12 atualizações. A leitura ocorre fora da thread da interface e dispensa releitura quando mudam apenas os bytes transferidos. O teste também exigiu que uma atualização explícita relesse a página inteira quando o total não mudou.

| Ensaio local | Primeira apresentação | CPU nas 12 atualizações | Diários reabertos |
|---|---:|---:|---:|
| Antes, 192 pendências | 318 ms | 641 ms | 2.304 |
| Depois, 192 pendências | 52 ms | 128 ms | 0 |
| Depois, 1.024 pendências | 53 ms | 123 ms | 0 |

Medições pontuais da compilação de depuração, com redesenhos forçados em uma janela de teste. O tempo de CPU inclui todo o processo. A primeira apresentação da versão nova inclui a espera pela página. Uma repetição com 192 pendências e um minuto em repouso registrou 8,94 ms de CPU, pico de memória inalterado e zero novas aberturas de diário.

### Compilação 38

**[Salvar a versão anterior do servidor](RECOVERY.md#salvar-a-versão-anterior-do-servidor).** A pendência tem um comprovante separado, ligado à transação e aos bytes da edição. Os bytes do original já eram conferidos antes de mover o arquivo. O Mountly agora grava localmente esse SHA-256 e o tamanho, sem uma nova leitura remota. Se a gravação do comprovante falhar, o original permanece no nome inicial.

Na [bateria de 80 encerramentos](BUILD.md#encerramento-durante-a-gravação), 25 pontos deixaram uma pendência com backup no servidor. Um segundo processo recuperou os bytes anteriores em todos os 25, inclusive após a publicação e antes da confirmação. Outro teste interrompeu a conexão SFTP no servidor durante a gravação pelo disco de edição. O painel mostrou a pendência sem pedidos de rede e o fluxo de exportação preservou a edição local em português e inglês.

A suíte passou com 223 testes com os discos montados e em outra execução com Thread Sanitizer. Nos cinco modos de conexão com renomeação, o teste preservou o destino quando um arquivo local apareceu no último instante e recusou o backup alterado, inclusive com o mesmo tamanho. Houve também recusa após troca de sessão, retirada do comprovante e cancelamento. Um perfil reconfigurado foi recusado sem requisições. Danos no arquivo da edição não impediram o resgate independente do original.

### Compilação 37

**[Gravações em SFTP, FTP, FTPS e WebDAV](BUILD.md#concorrência-e-falhas-de-transporte).** Em um ensaio com servidores locais, um segundo cliente trocou o temporário entre o envio e a publicação. A versão anterior podia remover o temporário alterado ou deixar bytes incorretos no nome de destino até a verificação final. Outra disputa permitia desfazer uma renomeação iniciada pelo segundo cliente. Os testes reproduziram os dois problemas antes das correções.

O Mountly verifica o temporário antes de deslocar o original e novamente após verificar o backup. Confere os nomes e os metadados da origem, da cópia anterior e do destino antes de renomear. Uma falha não autoriza apagar o temporário. As cópias anteriores vazias seguem a mesma regra de preservação das demais. A restauração automática exige confirmação da primeira renomeação, sessão válida, destino livre e conteúdo anterior conferido. Uma troca de sessão deixa a reserva para [revisão explícita](RECOVERY.md#após-suspensão-queda-de-rede-ou-edição-em-outro-mac).

Isso não torna duas renomeações uma operação atômica. Um programa que ignore a reserva pode intervir entre a última conferência e a operação do servidor. Prefira um único escritor por caminho nesses protocolos. O [ensaio WebDAV](BUILD.md#identificador-repetido-no-webdav) com 4.194.177 bytes e 80 ms por GET passou de quatro para cinco leituras na substituição. Em troca, o arquivo temporário precisa corresponder à edição mesmo se o servidor reutilizar o ETag durante a troca.

A suíte com 222 testes passou com os volumes montados e em outra execução com Thread Sanitizer. Dois processos e dois discos de edição por protocolo passaram na disputa, na perda de resposta e na reabertura. A bateria de encerramentos abruptos conferiu 80 pontos nas seis conexões. A rodada S3 com semente `371203` conferiu 2.000 operações, 893 versões, 225 remoções e 15 arquivos ao final. As 199 edições que perderam disputas permaneceram intactas. Foram 48 interrupções sem envio duplicado. Os testes usam servidores descartáveis neste Mac.

### Compilação 36

**[Reabrir um arquivo depois que a listagem expira](BUILD.md#índice-temporário-em-sftp-ftp-ftps-e-webdav).** Tempo para copiar o último arquivo de 64 KiB pelo caminho montado, com um milhão de arquivos na pasta e a validade da listagem já encerrada. Uma execução local por conexão, com 80 ms de espera por operação de metadados no simulador. O servidor WebDAV também espera antes do GET. No SFTP, a nova medição inclui demora a cada consulta de atributos no servidor. Os dois modos FTPS usaram o laboratório otimizado com certificado descartável.

| Conexão | Relendo a pasta na compilação 35 | Conferindo o arquivo na compilação 36 |
|---|---:|---:|
| SFTP | 22,73 s | 250 ms |
| FTP | 7,25 s | 85 ms |
| FTPS explícito | sem medição | 90 ms |
| FTPS implícito | sem medição | 92 ms |
| WebDAV | 13,41 s | 168 ms |

O custo inicial de enumerar a pasta continua existindo. Após a cópia, em janelas de 60 s por conexão SFTP, FTP e WebDAV, o teste registrou zero pedidos remotos, zero despertares ociosos e 1,9 a 2,3 ms de CPU por janela.

A partir de 4.097 entradas, o Mountly pode pedir [LIST de um arquivo](https://www.rfc-editor.org/rfc/rfc959.html#section-4.1.3) em FTP e FTPS, [PROPFIND com profundidade zero](https://www.rfc-editor.org/rfc/rfc4918.html#section-9.1) em WebDAV ou tamanho e [data de modificação](https://curl.se/libcurl/c/CURLOPT_FILETIME.html) em SFTP. A consulta vale apenas para um arquivo já identificado. Respostas individuais têm limite de 64 KiB. Há até 256 confirmações recentes e até 256 registros de segundos exatos no SFTP. Se a precisão de um registro ainda presente desaparecer, a leitura para. Uma alteração que mantenha os metadados observáveis pode passar despercebida.

O teste com um milhão de arquivos recusou mudanças de tamanho ou versão. Também recusou troca de segundo dentro do mesmo minuto em SFTP, respostas truncadas, nomes inesperados e duplicatas em FTP, FTPS e WebDAV. A bateria com 8.065 entradas cobriu servidores sem consulta individual e exigiu uma nova listagem. Os mesmos cenários passaram com Thread Sanitizer em escala reduzida.

### Compilação 35

**[Catálogos de leitura nos cinco protocolos de arquivos](BUILD.md#índice-temporário-em-sftp-ftp-ftps-e-webdav).** Uma pasta com um milhão de arquivos por conexão, dividida em 245 grupos no Finder. Execuções locais com 80 ms de espera na listagem. Em WebDAV, o servidor também esperou antes do GET. Os tempos abaixo se referem a uma execução por conexão com a listagem ainda válida. O teste enumerou o conjunto inteiro sem omissões ou repetições, copiou o último arquivo de 64 KiB pelo caminho montado e conferiu o destino após ejetar. O pico de memória residente do processo foi coletado logo após a busca. Os dois ensaios FTPS usaram o mesmo processo de testes otimizado.

| Conexão | Criar índice | Buscar pelo nome | Montar no Mac | Enumerar | Copiar | Pico até a busca |
|---|---:|---:|---:|---:|---:|---:|
| FTP | 9,13 s | 159 ms | 0,63 s | 2,28 s | 3,2 ms | 55,7 MiB |
| FTPS explícito | 9,05 s | 159 ms | 0,55 s | 2,20 s | 4,3 ms | 57,3 MiB |
| FTPS implícito | 9,09 s | 159 ms | 0,57 s | 2,08 s | 3,5 ms | 62,9 MiB |
| WebDAV | 15,55 s | 167 ms | 0,50 s | 2,15 s | 87,1 ms | 53,8 MiB |
| SFTP | 19,06 s | 156 ms | 0,58 s | 2,24 s | 5,3 ms | 56,0 MiB |

Em FTP, a medição de um minuto de repouso registrou zero requisições, zero despertares do processador e 2,1 ms de CPU no processo do teste. O índice montado ocupou 131 MB em disco, ou 135 MB para WebDAV. As respostas completas passaram por arquivos locais sem nome, em blocos verificados de 256 KiB. Uma resposta de pasta pode ocupar até 512 MiB temporários adicionais.

Sem a listagem em memória, o custo para reabrir o último arquivo subiu para 22,73 s em SFTP, 7,25 s em FTP e 13,41 s em WebDAV. A conexão refez a consulta de um milhão de itens e buscou apenas os 65.536 bytes de conteúdo solicitados. A medição usa `--cold`.

Na rodada com 20.053 arquivos, a interrupção da conexão, uma sessão invalidada durante a consulta, cancelamento e alteração posterior de tamanho ou ETag impediram o uso de uma listagem incompleta ou obsoleta. O Thread Sanitizer passou nos 218 testes e no ensaio separado com discos, descarte da lista e as cinco conexões. O volume continua representando a árvore encontrada ao montar. Uma mudança sem diferença de metadados em protocolos sem versões ainda pode passar despercebida.

### Compilação 34

**[Conferir a edição com o original](../README.md#conferir-a-edição-com-o-original).** O envio manual pode comparar os arquivos selecionados com um original independente, uma pasta, um SHA-256 ou uma lista de somas. O verificador lê os originais em blocos de até 1 MiB e guarda apenas as somas dos itens marcados. Uma lista incompleta, cancelamento ou mudança do original durante a leitura impede a confirmação.

O [ensaio com discos de edição](BUILD.md#conferência-com-o-original) passou em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3 local. Validou uma publicação com origem correta e, após remontar offline, testou a recusa de conteúdo divergente antes e depois da revisão. Foram 215 testes na execução com esses discos habilitados e mais 215 com o Thread Sanitizer, sem alerta de concorrência. A interface passou em português e inglês. A conferência opcional cobre o conteúdo principal. Quando não há uma origem independente, permanece o limite descrito em M20.

### Compilação 33

**[Listagens e primeira abertura de pastas grandes](BUILD.md#listagens-interrompidas-e-primeira-abertura-de-pastas-grandes).** Reproduzimos três falhas durante a preparação do índice. Um servidor FTP que encerrava uma linha no meio de um nome e anunciava sucesso fazia surgir um arquivo chamado `file-0002`. Uma resposta HTTP parcial com XML bem formado deixava o WebDAV apresentar 230 de 3.007 nomes e o S3 mostrar 1.230. Uma segunda página S3 que devolvia outro prefixo, delimitador ou token também era aceita.

O leitor exige o término dos registros de FTP, FTPS e SFTP. Uma resposta HTTP de listagem parcial passa a ser recusada mesmo quando a indicação de intervalo só aparece depois do corpo. O leitor S3 valida as informações de consulta que o servidor devolve. Quando há codificação URL explícita, ele decodifica o nome uma única vez e preserva o token de paginação. Sem essa indicação, os sinais de porcentagem são literais. Nenhuma dessas medidas detecta um servidor que omite registros inteiros sem deixar evidência.

Em uma rodada com 100 mil arquivos por serviço e 80 ms de atraso simulado, os clientes recusaram 21 falhas de listagem e duas respostas de arquivo parciais. Cada instância retomou o acesso mediante uma nova solicitação. SFTP, FTP, FTPS explícito, FTPS implícito, WebDAV e S3 montaram as imagens, conferiram os nomes e entregaram cópias de 64 KiB idênticas à origem após a ejeção.

**Primeira enumeração no Mac.** Antes da correção, o `FileManager` devolveu 71.694 de 100 mil nomes no disco SFTP, sem erro. Faltavam 28.306 nomes consecutivos. Em outra rodada, houve um erro EIO em 15 montagens FTPS. A falha reapareceu na terceira de 36 montagens da imagem gerada em memória, sem servidor remoto. Nas três medições com diagnóstico, a ponte registrou zero falhas e as leituras seguintes conferiram todos os nomes sem novos pedidos à imagem. O teste com espera de até 26 ms por leitura local também passou sem a correção. O teste isolou a primeira enumeração do volume. A causa exata permanece indeterminada.

O Mountly agora lê via `readdir` as pastas de mais de 16.384 entradas na imagem de leitura e exige correspondência com o índice antes de sinalizar a montagem concluída. Nomes fora de ordem são conferidos em tabela temporária. A nova série de 36 montagens encontrou todos os nomes nas 36 primeiras leituras pelo `FileManager`. A repetição de 15 montagens FTPS também passou, incluindo a conferência de cada cópia após a ejeção. Na revisão de alterações, nas comparações, na ampliação e na validação da árvore de destino antes de publicar uma cópia, o app exige duas enumerações locais coincidentes. A proteção vale para essas operações. Aplicativos externos podem consultar o volume de forma independente.

**Custo da conferência em Release.** Os tempos abaixo são medianas de montagens com 100 mil arquivos e 80 ms de atraso em loopback, com o índice já em memória. A última coluna usa a soma dos tempos em cada execução. Foram três montagens de cada serviço na compilação 32 e seis na 33, em momentos distintos. A carga do Mac também pode afetar o resultado.

| Serviço e compilação | Montar | Enumerar | Montar e enumerar |
| --- | ---: | ---: | ---: |
| FTP 32 | 780 ms | 580 ms | 1.356 ms |
| FTP 33 | 1.187 ms | 180 ms | 1.366 ms |
| WebDAV 32 | 812 ms | 556 ms | 1.358 ms |
| WebDAV 33 | 1.302 ms | 183 ms | 1.486 ms |

No S3 com um milhão de nomes, a montagem da pasta única levou 6,06 s depois de preparar o índice e a listagem mais 3,45 s. Com 245 grupos, a montagem levou 0,56 s e a enumeração completa 2,09 s. O pico de RSS do processo ficou abaixo de 60 MB nos dois testes. Com datas distintas no índice e grupos, foram 14,86 s de preparação e 16,9 ms para ler as dez amostras, incluindo a cópia de uma delas.

### Compilação 32

**[Catálogos grandes no S3](../README.md#catálogos-grandes-no-s3).** O disco local de leitura pode guardar o índice em páginas temporárias com verificação SHA-256. A árvore só aparece após a validação do catálogo. Cada grupo é uma pasta virtual no volume. A pesquisa e os favoritos usam os nomes remotos, mesmo com o agrupamento ativo. Para copiar uma pequena seleção pelo menu, o app confirma os arquivos e pastas escolhidos sem repetir a listagem de todos os vizinhos.

No [laboratório local](BUILD.md#catálogo-s3-em-disco) com um milhão de objetos sintéticos, o índice usou 137.888.890 bytes temporários além da tabela de conferência dos nomes. Foram 1.000 pedidos de listagem e nenhum download de conteúdo para enumerar o volume. Em três execuções com agrupamento, as medianas foram 13,72 s para preparar o índice, 0,55 s para anexar o disco e 2,08 s para verificar todos os nomes. A busca pelo último nome levou cerca de 160 ms.

| Um milhão de nomes | Pasta única, duas execuções | 245 grupos, três execuções |
| --- | ---: | ---: |
| Enumerar todos os nomes | 5,00 a 5,04 s | 2,05 a 2,09 s |
| Ler dez amostras e copiar uma delas | 34,83 a 34,95 s | 16 a 20 ms |
| Pedidos locais à imagem até concluir as leituras | 304.767 | 25.143 a 25.256 |
| Pico de RSS do processo de teste | 59,9 a 60,0 MB | 59,9 a 60,1 MB |

O ensaio usou o volume exFAT do macOS montado em modo oculto, com enumeração por `readdir` e cópia por `FileManager`. O tempo de leitura inclui a resolução dos caminhos. As dez amostras incluíam um arquivo vazio e somaram 133.031 bytes. O RSS inclui o processo de teste em Release. A tabela usa respostas sem datas e sem atraso injetado. Não mede a interface do Finder, a memória do kernel ou uma rede comercial.

Com 100 mil datas distintas no formato UTC de segundos inteiros, o tempo mediano de preparação em três rodadas caiu de 7,62 para 1,56 s. As datas com fração não nula mantêm o leitor anterior para preservar os valores dos índices existentes. Em outro ensaio com um milhão de objetos, cache SSD configurado e 60 s sem uso, o processo consumiu 2,1 ms de CPU sem pedidos remotos nem despertares do pacote registrados. Com um milhão de datas distintas, a preparação levou 15,50 s e a enumeração 2,22 s. A segunda janela de repouso mediu 3,4 ms de CPU em 60 s, também sem pedidos ao S3 ou despertares registrados.

O teste de intervalos leu o endereço de cada arquivo nos registros exFAT entregues pela ponte. Conferiu leituras integrais e parciais sobre mais de um arquivo, fim de página, arquivos vazios e preenchimento com zeros. Entre as falhas simuladas, o app recusou página truncada, contagem divergente, cursor repetido, colisões e mudança de sessão. Três alterações na confirmação final de uma cópia verificada impediram a publicação no destino.

### Compilação 31

**[Proteção da lista de conexões](../README.md#recuperar-a-lista-de-conexões).** Reproduzimos duas perdas de configuração com preferências descartáveis. Ao salvar uma conexão, uma lista ilegível era substituída. Duas instâncias também podiam gravar versões incompatíveis. O menu agora bloqueia essas alterações e mantém a ejeção disponível.

A primeira abertura de uma lista anterior válida cria o registro `Connections.noindex/Index.plist` na pasta de suporte do Mountly. Ele guarda os resumos do menu e, durante uma mudança, a versão proposta. Cada novo salvamento associa uma revisão à entrada correspondente nas Chaves. O bloqueio de edição dura apenas durante a operação. A recuperação exige uma ação explícita e confere as revisões uma segunda vez ao aplicar a lista. Nenhum segredo do perfil é copiado para o registro.

O [teste de encerramento do processo](BUILD.md#recuperação-da-lista-de-conexões) recuperou a versão anterior quando o perfil ainda não tinha sido gravado e a nova nos outros dois pontos. Sem referência íntegra, uma lista incompleta continua protegida. Não é possível deduzir quais conexões já faltavam antes da primeira leitura válida.

### Compilação 30

**[FTPS implícito](../README.md#escolher-o-modo-ftps).** Os perfis anteriores continuam no modo explícito. O novo modo negocia TLS ao conectar, antes da saudação do servidor. As duas opções exigem TLS também no canal de dados. Cada uma tem uma identificação própria nos modelos, favoritos e registros de recuperação. Mesmo com o mesmo servidor, porta e identificador local, tentar recuperar uma pendência com o outro modo resultou em zero pedidos de rede.

O [laboratório FTPS](BUILD.md#ftps-explícito-e-implícito) exigiu TLS nos dois canais. Sem o certificado de teste, o processo separado tentou uma negociação por servidor e não chegou a enviar o nome de usuário. Com o certificado, o novo modo passou na leitura do disco local, na edição, na transferência para o S3 e na restauração de atributos do Mac com o utilitário `aa`. Os testes de dois processos preservaram as alterações e reabriram cinco diários de FTPS implícito depois das interrupções.

A [rodada de encerramento forçado](BUILD.md#encerramento-durante-a-gravação) passou em 80 pontos, incluindo 14 no novo modo. O teste de renomeação direta demonstrou que os três servidores da família FTP permitem substituir um nome ocupado. A conferência de destino preservou o conteúdo do outro escritor nos cenários ensaiados. Ainda existe um intervalo entre a conferência e a publicação em que um cliente externo pode alterar o destino.

### Compilação 29

**Leitura do disco durante a recuperação de versões S3.** Um pedido de 1 MiB na fila do volume podia bloquear a abertura de outro arquivo. O histórico agora usa a conexão auxiliar existente para a primeira amostra grande no modo local e durante as leituras do disco. Pode retomar o paralelismo 300 ms após a última leitura, respeitando os limites de banda, memória, energia e conexões. Não há temporizador para essa decisão. Ao pausar, o app termina de gravar os blocos recebidos no temporário e libera a conexão e a reserva de memória antes de aguardar.

O [laboratório de histórico](BUILD.md#histórico-s3-durante-leituras-do-disco) comparou a compilação 28 com a 29 em Release, alternando a ordem e repetindo cada combinação três vezes no mesmo Mac. A cada montagem, o teste leu 16 arquivos diferentes de 64 KiB pelo volume local e recuperou uma versão de 32 MiB e 317 bytes. Nas 30 execuções, a origem recebeu 33 GETs para o histórico e 16 para os arquivos atuais. Os bytes conferiram no destino. A tabela mostra a mediana das três execuções, usando a mediana das aberturas em cada uma.

| Atraso por resposta | Banda compartilhada | Ler arquivo antes | Ler arquivo agora | Histórico antes | Histórico agora |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 ms | sem limite | 1,5 ms | 1,5 ms | 0,049 s | 0,049 s |
| 8 ms | 5 MiB/s | 384,5 ms | 34,3 ms | 7,020 s | 7,107 s |
| 60 ms | 16 MiB/s | 175,8 ms | 71,1 ms | 3,821 s | 3,988 s |
| 100 ms | sem limite | 165,8 ms | 105,7 ms | 5,023 s | 3,269 s |
| 200 ms | 8 MiB/s | 530,6 ms | 216,1 ms | 10,036 s | 9,553 s |

Sem atraso, o histórico acabou logo no início da sequência. Nos demais casos, as 16 aberturas começaram durante a recuperação. O servidor e os limites de tráfego são simulados em loopback. O cliente usa a imagem de disco montada pelo macOS. O ensaio mede a abertura e leitura do arquivo pelo sistema, sem medir o desenho da janela do Finder.

Ao reter o primeiro bloco histórico até receber uma leitura do disco, a compilação 28 atingiu o limite de oito segundos e a 29 passou. Os testes também cobriram perda da conexão, resposta com outra versão, troca da sessão e cancelamento no primeiro e no terceiro bloco. Nenhum deles publicou o arquivo parcial. A pausa, que antes mantinha uma reserva de 2 MiB, passou com reserva zero e retomada sem repetir blocos.

### Compilação 28

**[Conferir uma cópia em SMB ou NFS](../README.md#conferir-uma-cópia-em-smb-ou-nfs).** Após uma resposta incerta, o painel pode comparar uma referência local com o conteúdo de uma segunda montagem, separada e somente para leitura. A leitura usa um buffer de 1 MiB, verifica os identificadores da montagem e dos arquivos e publica o progresso no máximo quatro vezes por segundo durante cada leitura. A comparação é manual. A seleção e o resultado ficam em memória até ejetar o volume ou sair do app.

Uma trava de diretório protege as conferências em uso. Ao iniciar, o app tenta ejetar montagens de conferência abandonadas que correspondem ao registro local, incluindo origem, sistema de arquivos, identificador, dono e opções de montagem. O registro contém uma impressão digital da origem, sem nomes de arquivo ou credenciais. Quando a identidade é incerta, o app mantém a montagem. A recuperação usa uma passagem na abertura, sem consultas periódicas.

Nos [testes locais](BUILD.md#compartilhamentos-nativos), SMB e NFSv3 passaram na comparação de 8.388.921 bytes iguais e na detecção de um byte diferente. O cancelamento, a troca do original e o encerramento abrupto do processo de conferência preservaram os dados. A limpeza recusou uma montagem em uso, um registro danificado e outro íntegro com identificador divergente. O resultado depende do conteúdo que o servidor entrega naquele momento. A leitura não comprova persistência física no NAS.

## Após a RC3 · 28 de dezembro de 2026

### Compilação 27

**SMB e NFS no cliente nativo.** Uma URL NFS com porta alternativa somente no endereço falhou com erro 61 no servidor de teste. A porta agora também segue nas opções de montagem que o [cliente NFS da Apple](https://github.com/apple-oss-distributions/NFS/blob/93733ffccece4daee73bf6306b291d1ae69130c0/NFSPlugin/NFSMount.c) entrega ao `mount_nfs`. Em NFSv3 é possível configurar uma porta TCP distinta para o `mountd`. O SMB oferece acesso explícito como convidado em uma sessão separada. Os modelos guardam essas opções e continuam importados em leitura.

O [laboratório de compartilhamentos](BUILD.md#compartilhamentos-nativos) usou NetFS, [rclone 1.76.1](https://rclone.org/commands/rclone_serve_nfs/) e [portable-smb-server 0.4.2](https://github.com/fiddyschmitt/portable-smb-server/tree/107bb541fbb1c5e848c1b4ebb28f22117c17d523), com arquivos descartáveis e tráfego limitado ao loopback. Interrompemos a conexão durante a atualização de 8.388.921 bytes e rejeitamos reconexões por 1,25 s. A conferência após ejetar e remontar em leitura e a leitura direta do servidor coincidiram. As tentativas de criar arquivos em somente leitura foram recusadas.

No NFSv3, `fsync` terminou após 11 a 12 segundos nas primeiras duas execuções. No SMB, cortes após aproximadamente 64, 256, 3.072, 6.144 e 8.000 KiB produziram `ENXIO` durante `fsync`. Mesmo assim, o servidor tinha todos os bytes novos nas cinco execuções. O teste não repetiu a gravação. Uma falha comunicada pelo cliente pode deixar o resultado incerto. O ensaio não garante a recuperação com outro NAS, queda prolongada ou reinício físico.

### Compilação 26

**Listagem do disco local.** Em uma verificação completa posterior aos ensaios da compilação 23, o macOS devolveu EIO ao enumerar a pasta virtual de um catálogo WebDAV. Foram registradas 14 conexões e 2.382 pedidos locais. Não foi possível atribuir essa falha ao esgotamento de portas. As 240 tentativas seguintes, incluindo sobreposição com outras montagens e 40 com troca de conexão a cada 24 pedidos, passaram sem reproduzir o erro.

A ponte agora conta falhas de entrega sem guardar URLs. A última resposta antes do fechamento sinaliza o fim ao transporte. O limite passou a 4.096 pedidos por conexão, com os mesmos limites de simultaneidade e repouso. As imagens novas deixam um intervalo virtual não alocado de 4 MiB depois da última pasta. Uma leitura antecipada dessa região não depende da disponibilidade do primeiro arquivo. Os mapas de discos de edição já existentes permanecem inalterados.

Em Debug e Release, 4.101 respostas usaram duas conexões e o teste conferiu o intervalo vazio por meio de leituras dos setores exFAT. Passaram todas as 48 [montagens de cem mil itens](BUILD.md#catálogos-grandes), sem acesso à origem entre o preparo do índice e o final da enumeração. Cada uma registrou 2.383 pedidos em seis conexões locais e zero falhas de entrega. Medianas, com 80 ms adicionais no servidor de teste e conteúdo do último arquivo conferido após ejetar.

| Protocolo | Execuções | Montar com índice em memória | Enumerar no Mac | Cópia de 64 KiB | Pico RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| FTP | 24 | 680 ms | 454 ms | 11,6 ms | 103 MiB |
| WebDAV | 24 | 740 ms | 452 ms | 10,1 ms | 128 MiB |

A causa do EIO isolado continua em investigação. Os testes registram o primeiro erro e não repetem silenciosamente uma operação malsucedida.

### Compilação 25

**WebDAV com identificador de versão repetido.** Uma substituição de um byte por outro cliente preservou data, tamanho, inode e ETag. Antes da correção, o Mountly adotava o conteúdo modificado como referência e concluía a substituição. O disco de edição agora compara o destino com a última cópia verificada no Mac ou com a versão explicitamente revisada. A verificação completa do servidor lê o conteúdo WebDAV mesmo com ETag igual. No volume de rede, a conferência do destino começa antes de receber a nova gravação.

O [laboratório local](BUILD.md#identificador-repetido-no-webdav) passou três vezes seguidas. Nos três conflitos de cada rodada, houve zero renomeações. A revisão vencida parou antes do PUT. Conferimos a edição local pendente, os bytes finais do outro cliente e os backups das duas versões anteriores. A proteção continua dependendo do servidor entre a última conferência e a execução do MOVE.

Em seis substituições válidas com 80 ms extras por GET e 4.194.177 bytes por arquivo, a duração ficou entre 477 e 494 ms. A leitura de uma referência redundante saiu do caminho. O servidor devolveu 16.776.708 bytes por operação em quatro GETs, ante cinco leituras completas. Permaneceram as leituras do temporário, do destino, do backup e da publicação final. M17 passou com 2.000 operações, 197 disputas, 48 interrupções e nenhuma duplicação de PUT.

### Compilação 24

**Conferência antecipada do envio automático.** Cada aviso de gravação recebe um identificador persistido antes de avisar a interface. A fila calcula o SHA-256 no início da espera e vincula a leitura ao disco, à sessão, ao caminho, ao identificador do arquivo e ao evento. Nova gravação no mesmo caminho cancela a leitura anterior. Um evento de remoção invalida o envio sem autorizar outro. O reinício perde a autorização automática e conserva os caminhos para revisão.

Cada volume faz uma leitura antecipada por vez, com um buffer de 1 MiB. Um arquivo que continua crescendo não prolonga a leitura além do tamanho inicial. A preparação confere os bytes de forma independente e a última leitura antes da publicação permanece obrigatória. Para descartar uma alteração aparentemente vazia, a fila relê o arquivo antes de retirar o aviso. Sem eventos não há varredura periódica.

Os ensaios incluem 60 notificações concorrentes, troca de um byte no mesmo arquivo sem novo evento, data e tamanho preservados, caminho trocado, arquivo vazio, remoção e recuperação da fila. Quando falha a comparação com a cópia preparada, o diário mantém os dados em `receiving` e impede o reenvio. Uma corrupção anterior à primeira leitura ainda pode ser indistinguível de uma edição legítima.

### Compilação 23

**Reutilização de conexões locais.** Ao listar cem mil nomes no disco virtual, a ponte anterior abria uma conexão por requisição. Uma sequência de testes com o cliente nativo e os servidores locais acumulou 16.891 conexões de loopback em `TIME_WAIT`. Ocorreram falhas na montagem, listagem e cópia. Outro teste local simultâneo também falhou ao conectar. As contagens do sistema incluem outros processos. Nenhum parâmetro de rede do Mac foi alterado.

A ponte passou a reutilizar a mesma conexão HTTP para até 256 pedidos de leitura de uma imagem de disco, sempre validando cada pedido. O cliente pode pedir o fechamento. Há um limite de 128 conexões simultâneas por volume. A espera pelo próximo cabeçalho expira após cinco segundos. Um corpo em transferência não sofre esse limite. A ejeção fecha as conexões. A ponte WebDAV de compatibilidade mantém uma requisição por conexão.

O teste direto leu 261 respostas em duas conexões, conferiu os setores, confirmou liberação no repouso e reconectou. A [rodada de catálogos](BUILD.md) usou 80 ms de latência adicionada à listagem, 100 mil arquivos e uma cópia de 64 KiB conferida após ejetar. Cada execução abaixo repete a montagem com o catálogo já carregado. Tempos e picos de memória são medianas apenas das execuções concluídas.

| Protocolo e ponte | Sucessos | Abrir diretório | Pico do processo |
| --- | ---: | ---: | ---: |
| FTP anterior | 15/24 | 947 ms | 120,9 MiB |
| FTP com reutilização | 24/24 | 461 ms | 104,5 MiB |
| WebDAV com reutilização | 24/24 | 460 ms | 127,8 MiB |

Todas as 48 montagens com reutilização fizeram 2.383 pedidos em 14 conexões locais, com até seis abertas ao mesmo tempo. O limite de regressão é verificado em cada tentativa. O resultado mede a listagem no disco, sem equivalência com a velocidade de um servidor na internet.

### Compilação 22

**[Estado dos arquivos no Finder](../README.md#estado-dos-arquivos-no-finder).** Ações do Mountly mostra as contagens de cinco estados e de itens sem indicador. O teste em português e inglês confirmou mudança de estado durante uma cópia e ao pausar, no disco local e na ponte de rede, sem requisições adicionais para calcular o estado. Um rascunho novo em SFTP mostrou a pendência e não ofereceu ações sobre o servidor.

A extensão Finder Sync é opcional. O pacote inclui um processo isolado sem acesso a rede ou Chaves. O teste XPC autenticou as duas pontas em uma conexão anônima de laboratório. Uma consulta contém até 256 caminhos relativos e até 64 KiB de nomes por volume. Ao rolar uma pasta com 12 mil nomes a janela reteve 256 entradas. Respostas de outra geração foram ignoradas. A observação de falhas não se inscreve nas notificações de progresso de leitura. A ativação e a exibição dos símbolos pelo Finder continuam no [roteiro de campo](BUILD.md#indicadores-no-finder).

### Compilação 21

**Reabertura do disco de edição.** A validação da compilação 20 registrou uma falha ao cancelar a primeira montagem e abrir em seguida o mesmo perfil SFTP. Um teste determinístico reproduziu a recusa com um descritor duplicado. Outro reproduziu o efeito no controle dos uploads multipart do S3. Não há evidência de que o servidor tenha causado a falha. A nova versão encerra explicitamente a reserva local ao concluir a operação, inclusive se a abertura falhar antes de criar a ponte. A troca de arquivos revisados e o envio de um disco à Lixeira também liberam o bloqueio antes de fechar o descritor.

Os dois testes de regressão passaram após a correção. [Um segundo processo](BUILD.md#bloqueios-locais) confirmou que não consegue assumir a sessão nem o upload durante a operação. Após a liberação, ele assume a reserva mesmo com uma referência duplicada ainda aberta. Enquanto o outro processo detém a reserva, o Mountly recusa uma nova operação.

**Teste de reabertura.** Foram 32 cancelamentos de preparação inicial em cada um de SFTP, FTP e FTPS antes do ciclo de montagem. Dois discos passaram nos cinco protocolos. Na repetição de 2.000 operações com versões, houve 197 disputas, 836 versões, 215 exclusões e 48 interrupções sem PUT duplicado. Os 66 pontos de encerramento forçado passaram na verificação de recuperação.

### Compilação 20

**Falhas em ⌘V.** [Quatro casos no Finder](BUILD.md#falhas-de-cópia-no-finder) com arquivos sintéticos. O destino foi conferido após ejetar a origem. A ponte sabe quais bytes entregou ao sistema. Apenas o laboratório externo teve acesso ao destino de ⌘V.

| Situação | Resultado observado |
| --- | --- |
| Nome existente, opção Manter ambos | Original de 37 bytes intacto. Os 128 MiB do segundo arquivo passaram na comparação independente. |
| Cancelamento de 512 MiB | O Finder retirou o parcial. A origem transferiu 96 MiB no primeiro ensaio e 104 MiB no segundo. Sem alerta de falha na origem. |
| Versão substituída, mesmo tamanho | Após 16 MiB, a origem recusou o ETag anterior. O Finder informou `-36` e retirou o parcial. A ponte identificou a mudança de versão. |
| Destino com 49.115.136 bytes livres | O Finder recusou a cópia de 128 MiB. Nenhum GET de conteúdo e nenhum arquivo de destino. |

**Transferências.** O aviso de falha da origem diferencia acesso, versão, ausência, indisponibilidade e validação. O nome fica fora do aviso em rclone crypt. Erros ao entregar os dados a um cliente que fechou a conexão ficam fora desse diagnóstico. O aviso sobrevive ao repouso sem temporizador, usa um registro por volume e pode ser dispensado. Um aviso antigo não apaga um mais recente. O teste automatizado de versão alterada também falhou de forma segura em uma leitura pelo sistema de arquivos montado.

### Compilação 19

**Serviço instalado.** Na compilação 18 instalada em `~/Applications`, reabrir o Mountly no Finder exibiu os ajustes. Por **Mostrar conexões**, montamos a demonstração. O Finder identificou o disco como externo e o sistema registrou exFAT local somente leitura. Pelo menu **Finder → Serviços → Mountly Actions…**, salvamos `Leia-me.txt` em uma pasta APFS vazia. A comparação com a origem montada e a comparação independente dos 75 bytes após a ejeção passaram. Removemos a conexão de teste.

**Cópias pelo Finder.** Na [mesma sequência de duas colagens](BUILD.md#duas-cópias-grandes-pelo-finder), o disco exFAT de leitura serviu 256 MiB por cópia. O servidor S3 sintético em loopback acrescentou 24 ms por requisição. Os dois processos de teste usaram Swift otimizado e janela adaptativa, sem cache SSD. Os tempos vão da primeira observação do prefixo no destino à detecção dos bytes finais. O monitor amostra de 100 em 100 ms. Após a ejeção, a conferência independente validou cada byte.

| Medida | Antes | Com agrupamento e orçamento compartilhado |
| --- | ---: | ---: |
| GETs de conteúdo nas duas colagens | 454 | 66 |
| Páginas de listagem | 3 | 1 |
| Dados transferidos | 512 MiB | 512 MiB |
| Primeira cópia | 6,422 s | 1,240 s |
| Segunda cópia | 6,669 s | 1,255 s |
| Pico de RSS do processo de teste | 63,27 MiB | 87,83 MiB |

O macOS pediu trechos de 2 MiB em conexões distintas e fora de ordem. Dividir cada trecho antes de agrupá-los criava lacunas. Agora o modo adaptativo mantém o pedido original quando os limites permitem. Após observar leituras simultâneas lentas, espera até a janela nominal de 700 µs pelos vizinhos. Reúne até 8 MiB contíguos da mesma sessão, caminho e versão. As fatias grandes podem compartilhar o mesmo bloco até o envio. A mudança troca mais memória durante uma cópia isolada por menos viagens à origem.

**Vários volumes.** No [ensaio de leituras simultâneas](BUILD.md#leituras-simultâneas-da-imagem) em depuração, 24 volumes leram 16 MiB cada. Antes do orçamento compartilhado, o pico de RSS foi 238,62 MiB em 0,728 s. Com o limite, 137,66 MiB em 0,874 s. O orçamento representa os trechos grandes em trânsito. A memória total inclui o Swift, o transporte e os buffers do macOS.

| Ensaio otimizado | Atraso | Tempo | GETs | Pico de RSS |
| --- | ---: | ---: | ---: | ---: |
| 1 × 256 MiB, adaptativa | 0 ms | 0,177 s | 81 | 70,25 MiB |
| 1 × 256 MiB, adaptativa | 12 ms | 0,843 s | 33 | 86,25 MiB |
| 1 × 256 MiB, fixa de 512 KiB | 12 ms | 4,385 s | 230 | 60,23 MiB |
| 1 × 128 MiB, alerta simulado | 24 ms | 4,449 s | 128 | 55,73 MiB |
| 8 × 32 MiB, pressão normal | 24 ms | 0,614 s | 74 | 117,88 MiB |
| 8 × 32 MiB, pressão crítica simulada | 24 ms | 4,100 s | 256 | 63,44 MiB |
| 24 × 16 MiB, pressão normal | 24 ms | 0,838 s | 115 | 137,34 MiB |

Cada volume listou a origem uma vez. O ensaio esvaziou a listagem após construir o disco. A soma de bytes solicitados e a de bytes recebidos corresponderam ao tamanho de cada conjunto. Em uma execução separada, uma resposta 412, ETag ausente, ETag alterada e tamanho total incorreto foram recusados sem expor bytes. A leitura da versão correta terminou e a cópia final passou na comparação. Doze testes de leituras e concorrência passaram com Thread Sanitizer. Os tempos medem o laboratório local e variam com a ordem e o escalonamento dos pedidos.

**Galeria do Finder.** No [ensaio de 40 minutos](BUILD.md#miniaturas-e-navegação-no-finder), antes da otimização da listagem S3, cada volume recebeu 13 páginas para montar o catálogo. Nos 20 minutos iniciais sem interação, nenhum deles leu conteúdo. O Finder mostrou 12.000 itens em cada pasta, de `00000.png` a `11999.bin`. O Quick Look abriu PNG, PDF e texto. O vídeo de 36 segundos avançou 15 segundos e continuou reproduzindo nos dois discos. A abertura das pastas gerou miniaturas por iniciativa do sistema.

| Contadores acumulados | Oculto | Visível |
| --- | ---: | ---: |
| Páginas de listagem | 41 | 28 |
| GETs de conteúdo | 299 | 162 |
| Bytes remotos | 50.109.665 | 30.442.552 |
| Vídeo recebido e não solicitado pelo disco | 0 | 0 |
| Bytes de vídeo repetidos | 81.920 | 0 |
| RAM de blocos após repouso | 0 | 0 |

Os tempos de exibição, a posição do salto e o estado das miniaturas variaram. Os números não permitem atribuir a diferença ao modo oculto. Nos últimos 15 minutos não houve novas consultas. `mdutil -s` informou indexação desativada no visível e estado desconhecido no oculto. Mantivemos a configuração do Spotlight. Os contadores do cliente e da origem coincidiram e a ejeção dos dois discos terminou normalmente.

Após a otimização, o roteiro com `--probe` leu sete arquivos por disco, inclusive no início, no meio e no fim do catálogo. Mesmo passados 17 segundos, além da validade da listagem, cada disco continuou com 13 páginas e fez sete GETs. A leitura dos prefixos e a comparação com as referências locais levaram 122 ms no oculto e 91 ms no visível.

### Compilação 18

**Reserva local.** Sob concorrência, a primeira revisão em SFTP podia deixar uma reserva ocupada para a seguinte. Reproduzimos o efeito mantendo outro descritor da mesma abertura. O último dono do escritor agora libera o bloqueio antes de fechar o descritor e a revisão encerra a própria reserva uma única vez. O ensaio de 100 ciclos por protocolo passou em SFTP, FTP e FTPS. Um segundo processo confirmou a exclusão mútua durante a escrita e a revisão e o acesso imediato depois delas. A liberação de marcadores remotos continua exigindo verificação e confirmação.

**Datas em pacotes do Mac.** Ao reabrir o disco de 64 GiB, o verificador bloqueou um pacote. O APFS recebeu a hora de modificação também como hora de criação. A diferença observada no exFAT era de 10 ms. Uma matriz de 24 combinações reproduziu 22 falhas na preparação. A correção aplica as duas datas ao descritor da cópia privada e confere de novo datas, dados, atributos e origem. O extrator independente `aa` restaurou os 24 pares de datas e as 24 bifurcações de recursos. A origem não foi alterada.

**Renovação durante transferências.** O [ensaio de expiração natural](BUILD.md#credenciais-temporárias-em-leitura-e-multipart) aguardou 900 segundos no MinIO. O servidor recusou a leitura e a segunda parte preparadas com a sessão antiga. O código HTTP foi 403 nos dois casos. A leitura pôde recomeçar na mesma versão. Quando a renovação ocorreu antes de preparar a requisição, leitura e multipart terminaram com a nova sessão. A perda da resposta de conclusão deixou a publicação em revisão. Um segundo processo conferiu os dois diários de 16.777.613 bytes e uma verificação independente encontrou uma única versão por chave publicada e nenhum multipart abandonado. O teste usou STS real do MinIO, exportação e identidade da CLI simuladas. A conta AWS comercial continua em M10.

**Leitura em disco local.** Uma requisição que atravessava o fim do bloco antecipado repetia 848 KiB em uma varredura de vídeo. A RAM agora fornece o prefixo quando o nome em bytes, a versão forte e o tamanho coincidem. A previsão adaptativa recomeça quando o leitor pausa por 120 ms entre entregas. O tempo da resposta remota fica fora da pausa. Nenhuma tarefa nova fica acordada no volume ocioso.

[Vídeo de 51.305.067 bytes](BUILD.md#vídeo-miniaturas-e-leitura-sob-demanda) em loopback, Swift otimizado. Cada varredura completa conferiu as 864 amostras comprimidas com a leitura em APFS. Cada modo usou uma montagem nova e o mesmo arquivo sintético a cada atraso. As taxas incluem o trabalho do AVFoundation.

| Atraso por GET | Adaptativa, 19 GETs | Fixa de 512 KiB, 53 GETs |
| --- | ---: | ---: |
| 10 ms | 129,21 MiB/s | 59,41 MiB/s |
| 40 ms | 48,56 MiB/s | 18,10 MiB/s |
| 80 ms | 27,06 MiB/s | 10,10 MiB/s |

Nas três medições, a janela adaptativa entregou 145 quadros pelo AVPlayer em seis segundos de reprodução, 96 KiB em dois GETs para a miniatura do Quick Look e 496 KiB em seis GETs para cinco saltos. Cada faixa baixada apareceu entre os pedidos do macOS. Não houve repetição de intervalos nessas três varreduras. O cancelamento durante a resposta inicial retornou sem quadros. Mesmo assim, o sistema ainda leu 1.520 KiB dos 1.536 KiB do ensaio. A amostragem final confirmou o repouso. O teste de miniatura usa `qlmanage`.

**Painel.** Na montagem local e na ponte de rede, a leitura da demonstração retornou 75 bytes e o painel registrou 75 bytes. Dezesseis leitores concorrentes enviaram 1.600 nomes. O medidor limitou a retenção a oito nomes e distinguiu grafias Unicode equivalentes em bytes diferentes. A interface libera a assinatura dos eventos ao sair de Transferências. A reabertura preservou uma única janela e o modo sem ícone no Dock.

**Cópia pelo Finder.** [Duas colagens por tamanho](BUILD.md#duas-cópias-grandes-pelo-finder) em pastas APFS distintas, no disco exFAT local de leitura montado sobre uma origem S3 sintética que aceita apenas GET. Passaram as quatro conferências byte a byte após ejetar. Tanto com 4 MiB quanto com 50 GB, a seleção e ⌘C trouxeram zero bytes de conteúdo. A listagem já existia. A segunda colagem usou o mesmo volume e o cache do sistema disponível naquele instante.

| Medida | 4 MiB | 50 GB decimais |
| --- | ---: | ---: |
| Conteúdo remoto na primeira colagem | 4 MiB | 50 GB |
| Conteúdo remoto na segunda colagem | 0 | 50 GB |
| GETs de conteúdo nas duas cópias | 4 | 84.358 |
| Pico de RSS do processo de teste | 54,94 MiB | 139,58 MiB |
| Pico de espaço nas duas pastas | 8.388.608 bytes | 100.000.006.144 bytes |

O arquivo pequeno terminou dentro da janela de amostragem. O primeiro prefixo apareceu na medição 29 ms após o primeiro GET. No grande, o primeiro GET veio 7 ms após a criação observada do destino e o primeiro prefixo visível após mais 1,55 s. A segunda colagem exibiu o prefixo 0,94 s após a criação observada. Do prefixo ao final foram 44,98 e 44,63 s, respectivamente. A alocação de 50 GB ocorreu antes da conclusão. Não observamos outra cópia temporária nas pastas de destino. Isso não mede espaços reservados pelo sistema fora dessas pastas. O cache de blocos persistente ficou desativado. O processo de teste usou Swift otimizado no ensaio grande. A origem recebeu pedidos fora de ordem já no início, nos deslocamentos 0, 4 e 1 MiB. A atividade que o Mountly observa na ponte não inclui a confirmação do destino, o progresso preciso nem o botão de cancelamento da janela do Finder.

### Compilação 17

**Atualizações.** A consulta anônima leu o repositório e a lista pública, sem versão estável disponível. O [ensaio local](BUILD.md#verificar-a-atualização-opcional) gerou e assinou duas cópias descartáveis e usou um DMG montado somente para leitura. Recusamos tamanho ou hash divergente, versão incorreta, arquivo adicionado à cópia pronta e repetição do mesmo pacote. A desistência limpou os temporários. Uma falha injetada depois da troca recuperou a instalação anterior. A instalação concluída não deixou cópia do app antigo. Falta confirmar a primeira distribuição real pelo GitHub. Uma falha na execução seguinte fica fora do mecanismo de reversão.

**Ampliação em APFS.** O laboratório ampliou o mesmo disco exFAT de 32 para 64 e depois para 128 GiB. Cada troca gerou um mapa novo. Cada remontagem usou outro processo sem credencial válida e registrou zero pedidos ao servidor. Conferimos arquivos vazios e ocultos, troca de bytes mantendo tamanho e data, alteração parcial atravessando um limite de bloco, pasta com etiqueta, renomeação, exclusão, originais e fila de revisão. O verificador externo comparou por SHA-256 os arquivos de ambas as versões anteriores e conferiu os objetos S3. Espaço insuficiente, cancelamento, saída abrupta antes da troca, modificação do índice da cópia e chegada de um envio pendente preservaram a versão ativa.

**Atributos do Mac.** Na expansão, a enumeração padrão omitia os arquivos AppleDouble. A verificação impediu a troca. Agora a migração lê as entradas de diretório do exFAT e instala cada arquivo auxiliar depois do item correspondente. Uma cópia do exFAT para o APFS também recebeu quarentena do sistema. Conservamos o atributo extra e verificamos o pacote contra essa cópia. O utilitário `aa` restaurou o arquivo do disco ampliado e os pacotes enviados e baixados por SFTP, FTP, FTPS, WebDAV e S3. Conferimos um nome acentuado, datas, conteúdo, etiquetas, um atributo personalizado e uma bifurcação de 70.001 bytes. A segunda publicação com o mesmo nome foi recusada.

**Exclusões de rede.** Uma remoção pelo cliente WebDAV nativo em cada uma de duas montagens descartáveis deixou uma cópia no S3 versionado e outra no WebDAV com identificador forte. Os servidores confirmaram as versões e os nomes. Testamos também mudança concorrente da origem, perda da resposta de MOVE e proibição da exclusão sem condição. O ensaio usa o cliente de arquivos do sistema, sem simular um clique do usuário. [Reprodução](BUILD.md#edição-pacotes-do-mac-e-lixeira-da-rede).

**Repouso com 24 discos (M65).** Repetimos a medição em Release de `b5e66ee` com 12 dos 24 discos SFTP em envio automático, sem compilar em paralelo. Após aquecer cada ciclo por 35 s, todos ficaram sem requisições ou bytes no servidor. Os cinco primeiros intervalos duraram entre 15,3 e 16 s. Os sinais de pressão são injetados no cache do app. No sexto ciclo, sob controle do macOS, os 1.859,98 s de repouso consumiram 0,00019% de um núcleo, com 11 despertares por interrupção e zero do pacote do processador. A memória física caiu 32 KiB enquanto os discos estavam montados.

| Ciclo | Pressão | RSS | Memória física | Heap residente | Heap alocado | Fragmentação | Arquivos mapeados residentes |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | normal | 105,22 | 31,44 | 28,6 | 13,3 | 12,1 | 13,3 |
| 2 | aviso | 105,84 | 28,95 | 29,2 | 13,3 | 12,3 | 13,3 |
| 3 | crítica | 106,11 | 28,11 | 29,5 | 13,3 | 11,9 | 13,3 |
| 4 | normal | 106,22 | 27,89 | 29,6 | 13,3 | 12,2 | 13,3 |
| 5 | normal | 106,28 | 27,67 | 29,6 | 13,3 | 12,3 | 13,3 |
| 6 | sistema | 106,25 | 27,49 | 29,6 | 13,3 | 12,1 | 13,3 |

Valores em MiB após ejetar. A variação de aproximadamente 1 MiB no RSS acompanha as páginas residentes do heap. O heap alocado e os mapeamentos ficaram constantes na precisão de `vmmap`. Nos três últimos ciclos o RSS variou menos de 0,07 MiB. As métricas se sobrepõem e não devem ser somadas. O ensaio indica estabilização neste cenário. [Como reproduzir](BUILD.md).

**Leituras em concorrência.** O GitHub mediu uma releitura de 442.368 bytes num ensaio sequencial. Agora o orçamento compartilhado prioriza, por até dois segundos de inatividade, os bytes já antecipados e ainda em leitura. Pressão de memória continua liberando os blocos. Para aferir o padrão isolado, o ensaio usa um orçamento próprio de 4 MiB. Em outro teste de 4 MiB com cache compartilhado, varreduras e reservas paralelas competiram com a reprodução. A leitura sequencial fez 11 GETs sem bytes excedentes. O teste com SSD intacto não repetiu as leituras e o teste de corrupção baixou o trecho inválido.

**Persistência do diário.** O modelo de perda de gravações em imagem descartável revelou que um diário SQLite com transação interrompida ainda podia apresentar uma versão legível. O Mountly passou a recusar transações residuais antes e depois da leitura. Depois da correção, oito recuperações produziram cópias idênticas aos dados restantes, quatro com confirmação independente da edição preparada. O ensaio conservou os arquivos de origem, inclusive o diário interrompido.

**Falhas combinadas.** No MinIO com a semente 81173, dois processos completaram 2.000 operações. As 48 falhas incluíram oito pausas reais do processo de teste, 16 encerramentos com reabertura offline, oito recusas por espaço numa imagem pequena, oito cortes antes do envio e oito respostas perdidas após o PUT. O verificador externo encontrou 836 versões, 215 marcadores de exclusão, 16 arquivos ativos e 197 edições perdedoras preservadas. Nenhum PUT duplicado. Não houve troca de rede nem suspensão física do Mac.

**Conferência após gravação.** Para 12.583.043 bytes no MinIO local com cache em SSD habilitado, a releitura passou de quatro GETs a um. A publicação com as conferências caiu de oito para cinco operações. A verificação de arquivos acima de 4 MiB com versão forte usa um fluxo independente. Ao simular uma leitura lenta já ocupando esse fluxo, a verificação continuou por quatro intervalos separados. Uma substituição de mesmo tamanho foi recusada. A repetição do laboratório de 2.000 operações produziu os mesmos totais de versões e edições preservadas.

**Catálogos de 100 mil entradas.** Na mesma máquina, com 80 ms de atraso no laboratório, o processo Swift em Release passou de 369.197.056 para 107.708.416 bytes de pico RSS durante a listagem WebDAV. A duração caiu de 6,55 para 1,24 s. FTP passou de 83.279.872 para 79.069.184 bytes com cerca de 0,42 s. As duas cópias locais de 64 KiB foram conferidas após ejeção. Com orçamento para mais 4.096 itens, ambos recusaram sem guardar catálogo parcial. No SFTP, a montagem incluindo acesso ao servidor levou 2,12 s. A busca após desconexão levou 4,4 ms sem requisições. São amostras do [laboratório local](BUILD.md#catálogos-grandes), incluindo o processo de teste.

### Compilação 16

**Gravações e reservas.** Nos cinco protocolos, uma troca de conteúdo com mesmo tamanho e data depois da revisão não foi publicada. As 66 interrupções de processo passaram novamente. Em SFTP, FTP e FTPS, pausar o processo manteve a reserva protegida. As 18 liberações autorizadas pelo diário de origem preservaram os bytes no servidor. O laboratório não simula a perda física da memória do computador.

**Recuperação local.** Nos cinco protocolos, a exclusão após publicação manual preservou a versão preparada. Os testes de comparação aceitaram cópias independentes com as mesmas etiquetas e a mesma bifurcação de recursos e recusaram cópias sem os atributos. Um teste adicional alterou o último byte de uma bifurcação de mais de 2 MiB. O macOS pode acrescentar quarentena ao copiar do disco de edição. A verificação preserva esse atributo e não aceita mudanças nos valores presentes na origem.

**Rascunhos.** Com SFTP local desligado e um volume preparado, dois salvamentos do mesmo tamanho geraram duas versões após a espera por eventos. A exportação após exclusão recuperou ambas e o original de outro arquivo de 1 MiB, com zero requisições. A exportação para destino ocupado foi recusada. O envio automático passou novamente pelos testes de agrupamento de eventos, pausa por alterações em massa e queda de conexão.

**Cache, recursos e painel.** A preferência limitada por blocos já usados resistiu a 120 blocos sequenciais num cache com quatro entradas. Os testes cobriram sete limites de memória e a troca de política de energia simulada. Trinta combinações de idioma, tamanho e protocolo passaram no teste de expansão dos limites. O Thread Sanitizer terminou sem alerta na rodada com MinIO, metadados, cinco protocolos e discos de edição (120 testes descobertos, 21 condicionais fora da configuração).

**Diagnóstico.** Seis leituras WebDAV com 360 ms adicionais e uma listagem normal tiveram espera média de 318.987 µs após preparar a conexão. O relatório apontou a resposta e não disparou nenhuma requisição adicional. A interpretação exige três medições por etapa. Após excluir a observação mais lenta, os limiares para cache, resolução de nome, abertura, negociação e resposta são 50, 100, 150, 250 e 250 ms. Para etapas de gravação o limiar é 500 ms. A indicação de vazão abaixo de 1 MiB/s requer ao menos três leituras de 256 KiB ou mais, 4 MiB acumulados e um segundo de recepção.

**Histórico opcional.** O teste de concorrência encontrou uma disputa na criação do banco. Com a abertura coordenada, 16 repetições com oito escritores passaram. Uma sessão offline mostrou os eventos corretos ao reabrir. Os perfis começam com o registro desligado.

**Duas cópias locais.** Com a mesma versão de 4 MiB, um GET alimentou dois destinos independentes no MinIO, Moto e WebDAV de teste. Os ensaios cobriram cancelamento, nome ocupado, leitor lento, mudança da origem, orçamento de memória reduzido e Thread Sanitizer.

**Entre buckets.** No MinIO e Moto, o servidor copiou o objeto. A conferência separada na origem e no destino preservou os bytes e metadados. A origem permaneceu intacta e o nome ocupado foi recusado. Uma cópia feita pelo servidor ainda exige tráfego de conferência.

**rclone 1.76.1.** O remoto crypt local levou 284 ms para cinco intervalos e 329 ms para ler 4.194.441 bytes no disco montado. Após a limpeza por ociosidade, dois segundos sem requisições novas e zero bytes nos caches de blocos do Mountly. A extração direta pelo rclone recuperou o mesmo conteúdo. No laboratório de escrita WebDAV, tanto `--ignore-existing` quanto `--immutable` retornaram sucesso e substituíram o arquivo publicado por outro cliente entre a verificação e o PUT. A escrita genérica continua indisponível.

### Compilação 15

**Instalação.** A versão local continua 1.0.0-rc.3. A compilação de produção substituiu a 14 sem backup do app. A assinatura, o ZIP, a igualdade dos executáveis e o registro do serviço do Finder foram conferidos após a geração do pacote. As quatro ações do Atalhos estão nos metadados. Falta montar um fluxo completo dentro do app Atalhos.

**Pacotes da prévia.** O código de `dcec99d` compilou em um diretório limpo a partir de `git archive`. A imagem DMG, o ZIP e a atualização em pasta temporária passaram nas verificações. Os pacotes locais em `dist/Mountly-preview-dcec99d-arm64.*` têm uma lista de somas SHA-256 própria. A distribuição publicada da RC3 continua a mesma.

**M10 e M11.** Em dois processos, os cinco protocolos passaram pela disputa, pela suspensão simulada e pela reabertura dos diários. Passaram também o teste de pouco espaço em uma imagem de 48 MiB e a migração de um disco sintético da versão 0.7, incluindo interrupção, reabertura e retorno à cópia anterior. A recuperação de download após saída abrupta retomou apenas o prefixo sincronizado.

**M18.** Repetimos as 66 interrupções nos cinco protocolos. Após cada encerramento do processo, o laboratório conferiu o estado do diário offline e a localização das versões no servidor. Queda física de energia segue pendente.

**M17.** Em MinIO com a semente 81173, dois processos Swift no mesmo Mac executaram 2.000 operações. O verificador independente conferiu 806 versões, 222 exclusões, 16 arquivos ativos e 188 edições locais preservadas após perderem a disputa. O cliente concorrente modificou o destino em 36 cópias e 46 movimentações e a origem em 35 exclusões após a checagem inicial. A simulação não cobre dois Macs físicos.

**M20, M21 e M33.** O disco confere se o arquivo de alterações foi substituído ou encolheu durante o uso. O teste de envio automático recuperou versões offline após exclusão local em SFTP, FTP, FTPS, WebDAV e S3. O [painel](RECOVERY.md) agrupa versões e pendências por volume. A interface passou nos dois idiomas. O macOS emitiu avisos de permissão durante o teste com a área de transferência privada. A seleção foi resolvida, mas a execução completa pelo menu real do Finder ainda precisa de validação. O Thread Sanitizer terminou sem falhas, com 93 testes executados e 21 condicionais pulados.

**M22 a M24.** Com uma origem S3 sintética local, o download verificado de 50.000.000.000 bytes retomou no byte de índice 33.554.555 após interrupção. Total de dois GETs, 65,05 s e RSS máximo do processo de 48,9 MiB. A cópia via `FileManager` no disco exFAT montado levou 127,51 s e 47.684 GETs, com RSS máximo de 116,5 MiB e teto de antecipação em 512 KiB. Em ambos os casos, o Python conferiu os 50 GB por inteiro. A segunda conferência ocorreu após ejetar o disco. Estes tempos excluem a conferência externa e não medem a área de transferência do Finder.

**M27 e M30.** No [ensaio de janela adaptativa](BUILD.md#cópia-grande-e-janela-adaptativa) sem SSD e sem atraso, 1 GiB passou de 1.024 GETs para 260, com o mesmo total de bytes e pico de cache de 4 MiB. Em outro ensaio, o servidor atrasou cada GET em 80 ms e interrompeu a segunda página de uma pasta. O Mountly recusou a montagem incompleta. Depois, a montagem levou cerca de 5 s. Conferimos todos os nomes nas 24 pastas de 512 itens e os bytes de um arquivo adicional de 128 MiB.

| Teto de antecipação | GETs de conteúdo | Tempo de cópia | RSS máximo do processo |
|---|---:|---:|---:|
| 512 KiB | 128 | 11,31 s | 62,2 MiB |
| Adaptativo | 36 | 3,37 s | 73,5 MiB |

Um ensaio por configuração, na mesma máquina. A antecipação maior usou mais memória. O atraso no servidor não simula perda de pacotes no enlace.

**M28, M53 e M62.** A saúde do volume mede as etapas do envio nos cinco protocolos. As mudanças de estado da VPN e a CLI da AWS foram simuladas. Dezesseis pedidos simultâneos compartilharam a renovação. A troca de conta foi recusada. Falta validar em uma VPN real e durante a expiração de uma sessão em multipart na AWS.

**M65.** Três ciclos de 24 discos SFTP ocultos de edição, 12 com envio automático. Após 35 s de aquecimento, as janelas de 15,7 a 16,0 s registraram zero requisições e bytes remotos, com CPU de 0,006% a 0,029%. Depois de ejetar, a memória física caiu de 32,8 para 31,3 e 30,6 MiB. O RSS subiu de 106,0 para 107,2 e 107,3 MiB. O resultado é curto demais para concluir estabilidade de longo prazo.

### Compilação 14 e medições anteriores

**Instalação local · compilação 14.** A versão continua 1.0.0-rc.3. A substituição sem backup passou pela verificação das assinaturas, pela comparação do executável com o pacote de produção e pela reabertura. O registro do serviço apontou para o app instalado. Em diretório temporário, o instalador recusou um link simbólico e uma pasta alheia, exigiu a opção explícita para atualizar e não deixou uma segunda cópia.

**M22 e M27 · Cópia nativa no Finder.** Em [MinIO local](BUILD.md#cópia-nativa-pelo-finder), copiamos um arquivo S3 de 4 MiB com ⌘C e duas colagens em pastas diferentes por modo. O verificador externo comparou todos os bytes com a referência após a ejeção e releu o original no servidor. As seis cópias iniciais e as duas na repetição passaram.

| Modo | Conteúdo recebido do S3 para as duas colagens |
|---|---:|
| Disco local somente leitura | 4.194.304 bytes |
| Disco local de edição | 4.194.304 bytes |
| Ponte de rede antes da mudança | 8.257.536 bytes |
| Ponte de rede com reuso de intervalos | 4.194.304 bytes |

O macOS iniciou leituras antes da primeira colagem na ponte de rede. A segunda colagem não aumentou o contador de conteúdo. O reaproveitamento de blocos verificados reduziu o tráfego de conteúdo em 49,2% neste ensaio com SSD habilitado. Não se mediu o tempo de transferência pela internet. Em testes separados com S3 e WebDAV, trechos desalinhados aproveitaram o cache, um bloco adulterado exigiu nova leitura e o servidor WebDAV sem ETag forte não usou o SSD.

**M23 e M24 · Cópia verificada pelo Mountly.** No [laboratório de retomada](BUILD.md#retomada-de-um-arquivo-s3), cinco processos por servidor percorreram interrupção, mudança remota de mesmo tamanho, corrupção do prefixo, concorrência pelo destino e publicação final. Com MinIO, a tentativa que encontrou o destino ocupado reaproveitou 16.863.888 bytes e recebeu 4.107.755. Com Moto, reaproveitou 16.840.260 e recebeu 4.131.383. Nas duas execuções, após liberar o nome, a publicação não precisou receber mais bytes do objeto. A comparação externa confirmou os dois arquivos e o original remoto. A suspensão física e o reinício do Mac ficam pendentes.

**M25 e M50 · Seleção múltipla.** O menu Serviços do Finder mostrou a ação instalada. Em área de transferência privada, a interface em português e inglês resolveu seleções em volumes de teste. O serviço limita o lote a 256 itens da mesma pasta. Em S3, WebDAV, FTP, FTPS e SFTP, os testes cobriram seleção restrita, cancelamento, retomada e alteração do conjunto. Falta acionar o serviço pelo menu do Finder com uma seleção de um volume gerenciado pela instalação pessoal.

**Validação da compilação 14.** Dos 108 testes descobertos ao fim da rodada, a execução padrão passou em 70 e pulou 38 condicionais. Com Thread Sanitizer, MinIO, explorador, discos de edição e versões, passaram 88 e 20 ficaram desativados. Nenhum alerta do sanitizador nessa execução. Os ensaios interativos do Finder e os processos de retomada acima rodaram separadamente.

**Prévia local `da50030`.** A compilação de produção em cópia limpa passou na conferência de assinatura do pacote, integridade do ZIP, verificação do DMG e comparação de SHA-256. A bateria com MinIO, montagens locais e de rede, edição, Quick Look, versões e metadados passou nos 103 testes. A repetição com Moto e os cenários de histórico e metadados também passou, inclusive a lixeira. Os testes com variáveis de ambiente usam cenários diferentes nas duas execuções. A última validação integral do roteiro de lançamento foi em `83f8fc7`. Os controles de limites de conexão passaram em 15 combinações de protocolo e tamanho da janela por idioma, em português e inglês.

**M31 · Repouso com 24 discos.** Em uma compilação de medição anterior à prévia, montamos 24 discos SFTP locais de edição ocultos em loopback. Doze tinham envio automático e doze guardavam rascunhos locais. Após o aquecimento de 45 segundos, foram 1.859,75 s de observação, com 1,39 s de CPU do processo (0,0746% de um núcleo), 474 despertares por interrupção, zero despertares do pacote em repouso, zero requisições e zero bytes remotos. O servidor também não registrou acessos nesse intervalo. Os 24 discos foram ejetados. O RSS caiu de 107,7 para 94,5 MiB, enquanto o indicador de memória física do processo subiu de 33,3 para 60,8 MiB. Outras compilações e testes ocorreram no mesmo Mac. Duas amostras não determinam a causa do aumento. O resultado não inclui o custo do servidor nem dos processos auxiliares do macOS. O acesso explícito do sistema foi medido separadamente em M48.

**M65 · Verificação curta.** Em nova execução com a prévia, os 24 discos permaneceram montados por 21,1 s após o aquecimento de 35 s. A memória física ficou em 37.880.768 bytes nas duas amostras. O teste automático aprovou o intervalo sem tráfego. Os controles negativos recusaram requisições, bytes, amostra vazia, tempo curto e encerramento ausente. O intervalo curto não explica a diferença observada na execução longa.

**M48.** Em dois discos S3 temporários, com e sem `nobrowse`, após a construção do índice, não houve leitura remota ao montar, durante três segundos em repouso, na listagem pelo sistema de arquivos ou na consulta por `mdls`. Cada miniatura por `qlmanage` fez uma requisição de 7.286 bytes. A leitura explícita posterior conferiu o PDF sem tráfego adicional. Esse ensaio não mede a indexação em segundo plano do Spotlight.

**M54.** Simulação no MinIO com versionamento, recuperação do nome original, segunda restauração recusada, corrida pela chave da cópia, mudança de sessão após a cópia e nova versão de mesmo ETag antes da última conferência. O teste verificou que as três falhas preservaram o original sem marcador de exclusão.

**Validação isolada.** A décima execução integral de `scripts/verify-release.sh` passou na revisão `83f8fc7`, com o registro do serviço no pacote, interface em dois idiomas, regras de rede, falhas de gravação e nova conferência de FTP. A janela adaptativa do S3, as alterações de recuperação e os novos tamanhos são posteriores a essa revisão.

**M49.** 101 testes com `MOUNTLY_EXTENDED_DISK=1 MOUNTLY_VERSIONS=1 MOUNTLY_WRITE_DISK_TEST=1` e MinIO. O sistema informou 68.737.302.528 bytes nas três montagens do disco de teste, mesmo trocando a preferência de 64 para 32 GiB e reabrindo offline. A conferência de saldo incluiu um byte a menos que o mínimo, capacidade indisponível e tamanhos inválidos. Com `MOUNTLY_EXTENDED_DISK=128`, o macOS informou 137.456.779.264 bytes nas três montagens. Os 102 testes com Thread Sanitizer, histórico, metadados e MinIO passaram. Em um bucket sem versões a operação de lixeira foi recusada sem criar outro objeto nem remover o original.

**M21 e M33.** A interface em português e inglês exibiu as versões local e remota de um conflito preservado nos cinco protocolos. 100 testes padrão e 100 com Thread Sanitizer e discos temporários nos cinco protocolos. Os testes rejeitaram cópia corrompida, conteúdo diferente de mesmo tamanho, link físico, link simbólico, arquivo do próprio catálogo e backup com atributos. A primeira rodada com 99 testes terminou com uma recusa do macOS durante o ensaio FTPS depois da segunda montagem. O erro não reapareceu na repetição. As falhas de montagem e ejeção agora indicam qual operação falhou sem revelar caminhos.

**M29.** Em loopback com atraso artificial, recuperar 12 MiB e 17 bytes em 13 GETs e um HEAD levou 0,742 s em série e 0,506 s com a janela adaptativa em uma execução. A conferência validou a ordem dos bytes mesmo com respostas invertidas. Uma versão incorreta na terceira resposta interrompeu a cópia sem arquivo final. O ganho depende do servidor e da rede.

**M25 e M50 · Primeira versão, seleção única.** Em dois volumes de demonstração montados pelo sistema, a seleção de teste em uma área de transferência privada aceitou arquivos e pastas, recusou seleções múltiplas, raiz e itens externos e não baixou conteúdo. O disco SFTP de edição ofereceu preparação e consulta. Naquele ensaio, o registro no Finder ainda estava pendente. O sistema registrou avisos de extensão de sandbox ao processar as URLs na área privada, sem falha na resolução.

**M53 e M28.** 97 testes padrão. A interface em português alternou 40 rotas simuladas, respeitou a ejeção manual, voltou a montar ao restabelecer a condição e manteve o disco em uso na troca de rede. A regra Ethernet não iniciou o monitor de SSID. O backup preservou a condição com montagem automática desativada. As medições de duração das operações mantiveram os argumentos de comandos fora do diagnóstico.

**Validação isolada.** A nona execução integral de `scripts/verify-release.sh` passou na revisão `172c8dd`. Inclui 66 interrupções, catálogo de um milhão, metadados, camada de edição e painel de progresso. As alterações posteriores de FTP e do laboratório de dois processos foram verificadas separadamente.

**M10.** Um cliente de teste independente gravou depois da última consulta durante a criação e a substituição. Antes da correção, FTP e FTPS com pyftpdlib sobrescreveram a versão externa nos quatro casos. Com a nova conferência antes de renomear, todos os dez casos passaram. Também testamos trocar um backup por bytes diferentes de mesmo tamanho em quatro protocolos. A recuperação não restaurou a versão trocada. O ensaio com Thread Sanitizer e discos de edição passou nos 95 testes. Ainda existe uma janela entre a consulta FTP e a renomeação.

**M17.** No MinIO, a semente 271828 gerou 2.000 ações em dois processos. Após a saída dos clientes, o Python conferiu as 187 edições perdedoras, as 842 versões, os 300 marcadores de exclusão e os 11 objetos atuais. Não houve multipart abandonado.

**M15 e M30.** Na rodada com 94 testes, um servidor HTTP em loopback simulou um milhão de objetos S3. O disco recusou a pasta ao exceder 150 mil itens em 1,83 s, com 151 requisições, zero entradas parciais no cache e nenhuma leitura de conteúdo. O teste reduzido também cobre os limites restantes de 0, 25, 1.000 e 1.001 entradas.

**M40.** 92 testes com MinIO e discos de edição. Em SFTP, FTP, FTPS, WebDAV e S3, a substituição de uma cópia local com metadados foi bloqueada. Manter ambas preservou os bytes da etiqueta, do atributo adicional e da bifurcação de 70.001 bytes, inclusive após remontar. Uma alteração de atributos depois da revisão invalidou o envio.

**M18 e M19.** Duas rodadas de 66 encerramentos controlados e reaberturas em processos distintos. Na segunda, conferimos também se os nomes registrados no diário coincidiam com os itens deixados nos servidores de teste. Nenhum reenvio automático. A referência do S3 foi o histórico independente do MinIO.

**Validação isolada.** A oitava execução integral de `scripts/verify-release.sh` passou em `faa8f1b`, incluindo as correções de retomada e a gestão de multipart. Essa execução antecede as mudanças de integridade da camada de edição.

**M20 e M34.** Passaram 89 testes padrão e 88 com Thread Sanitizer e MinIO (antes da inclusão do teste de velocidade agregada). Os discos de edição foram ejetados pelo aplicativo de teste e reabertos nos cinco protocolos. No disco S3, um byte alterado e um truncamento bloquearam a abertura sem tráfego e sem alteração dos dados nem da referência. Uma montagem interrompida exigiu revisão. No painel em português e inglês, combinamos o progresso de um envio real de 2 MiB por SFTP com uma amostra simulada de cópia. Conferimos a soma, o tempo restante, a ejeção e a reabertura sem rede.

**Conferência anterior.** A revisão de código `8b95ec7` compilou em produção e passou nos 87 testes padrão. Repetimos a etapa de interface em português e inglês no ambiente isolado, incluindo os cinco protocolos, a pausa automática, o servidor desconectado e a remontagem offline. Os ensaios de partes incompletas em MinIO e Moto passaram em separado. A próxima validação integral deve começar em uma cópia limpa e incluir a nova etapa multipart de `scripts/verify-release.sh`.

**M63.** MinIO e Moto receberam um envio real de 16 MiB + 7 bytes. Encerramos o processo Swift após transmitir as três partes e antes de confirmar a publicação. Na reabertura, o cliente vinculou o identificador ao diário, cancelou apenas o envio selecionado e conferiu novamente o arquivo. O boto3 verificou a ausência do envio e de uma publicação parcial. Em um segundo cenário, criou dois envios para o mesmo nome. O cliente bloqueou arquivo ocupado, origem desconhecida, revisão divergente e conteúdo local adulterado. Após cancelar o envio local, o outro envio e o objeto publicado permaneceram intactos. No MinIO, consultando o prefixo da pasta, tanto o cliente quanto o boto3 receberam zero envios. Pelo caminho completo, ambos receberam os dois resultados. Os testes exercitaram o núcleo sem confirmar cancelamento na interface do usuário.

**Retomada de cópias.** A sétima execução isolada em `dfbefce` encontrou uma falha intermitente ao reabrir um arquivo parcial. A etapa Moto reproduziu a recusa em duas execuções. Um teste separado reproduziu a mesma falha na revisão anterior mantendo um descritor duplicado após fechar a cópia. Não foi possível estabelecer se era a causa original. A correção libera explicitamente o bloqueio e evita herança na execução de auxiliares. Passaram 1.000 ciclos de retomada junto aos 87 testes com Moto e discos de edição, e outros 1.000 com MinIO e Thread Sanitizer. A verificação completa em uma execução única após as últimas mudanças ainda está pendente.

**M64.** 85 testes na rodada com Moto. Os testes tentaram substituir, copiar, mover e excluir objetos com retenção GOVERNANCE e preservação legal. A leitura independente do histórico pelo boto3 confirmou duas versões originais, nenhuma versão nova e nenhum marcador de exclusão. O arquivo local foi preservado. O simulador de exclusão de pastas recusou marcador com sete bytes, proteção legal ou ETag alterada. O marcador vazio foi excluído com condição HTTP.

**Validação isolada.** A sexta execução completa de `scripts/verify-release.sh` passou na revisão `f6d2881`, incluindo comparação de pastas, transferência para S3, backup, progresso de edição e os dois clientes suspensos. A instalação usou uma pasta temporária. As mudanças em classes de armazenamento, Glacier e Object Lock são posteriores a essa revisão.

**M60.** 83 testes com Moto. Em objetos versionados de Glacier e Deep Archive, boto3 confirmou a versão inalterada e o cabeçalho de restauração. O simulador HTTP recebeu três pedidos, incluindo uma resposta perdida, sem repetição. Verificamos validade, pedido em curso, identificador com caracteres especiais, perfil somente leitura, versão ausente, versão trocada antes do pedido e resposta desconhecida. O Moto simula disponibilidade imediata. Não medimos prazos nem custos reais.

**M61.** Em Moto, criamos e substituímos objetos de 43 bytes e 16 MiB + 5 bytes. O cliente manteve `STANDARD_IA` na primeira substituição, recusou a ETag antiga e só passou para `STANDARD` quando configurado. Um terceiro objeto usou `INTELLIGENT_TIERING`. O MinIO local respondeu `InvalidStorageClass` à sondagem independente do boto3 para `STANDARD_IA`. O cliente recusou o envio, não criou a chave e preservou o arquivo local. Os ensaios com `STANDARD` passaram nos dois tamanhos. O Python verificou os bytes finais. A bateria com MinIO, metadados e Thread Sanitizer passou com 81 testes. Sem cobranças nem uso de conta AWS.

**M34.** Em uma publicação manual de 2 MiB no SFTP local com limite de 768 KiB/s, a interface mostrou progresso crescente, taxa, estimativa e espera pela confirmação. Após o envio, a fila voltou ao estado ocioso. O servidor Python conferiu todos os bytes. O teste também remontou o disco após desligar o servidor. Execute `MOUNTLY_PROGRESS_TEST=1 MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR`.

**M57.** O teste do arquivo cobriu os 11 tipos de perfil, credenciais fictícias omitidas, dados alterados ou truncados, limites inválidos e recusa de substituição. Em português e inglês, o app de teste usou perfis de demonstração para verificar nomes repetidos, novos identificadores, importação opcional de favoritos restrita ao destino e ausência de montagem automática. A revisão foi renderizada sem operar os seletores de arquivos do usuário.

**Validação de concorrência.** A quinta rodada completa, em `d6d4b90`, parou em um HTTP 500 do WebDAV após uma criação concorrente. A espera pelo outro processo causou falhas em cascata nos casos seguintes. Antes, um cliente podia começar outra alteração na pasta enquanto o segundo ainda conferia a anterior. A causa interna do 500 não foi confirmada. Agora ambos conferem o resultado antes da disputa seguinte. Três repetições isoladas passaram nos cinco protocolos, com suspensão dos processos durante os envios e reabertura de 28 registros. Um teste separado injeta HTTP 500 na listagem WebDAV e exige que a comparação falhe sem aceitar entradas. Os 79 testes com Thread Sanitizer passaram.

**M56.** Com SFTP, FTP, FTPS e WebDAV como origens e MinIO como destino, verificamos a prévia sem conteúdo, a troca de sessão da origem após o primeiro item, a retomada com dois PUTs restantes, a mudança de sessão do destino, uma resposta perdida após publicação e um segundo cliente criando o mesmo objeto. Uma alteração concorrente no primeiro item do lote SFTP antes da conclusão foi detectada e preservada. O boto3 conferiu as chaves e os bytes do destino, além da verificação direta dos originais. Foram 78 testes Swift com Thread Sanitizer. Os testes usam dados sintéticos e não garantem o comportamento de outros serviços S3 compatíveis que desrespeitem as condições de gravação.

**M55.** A comparação por nível não transferiu conteúdo antes da conferência em SFTP, FTP, FTPS, WebDAV e MinIO. A bateria de 78 testes com Thread Sanitizer passou. Inclui listagem WebDAV parcialmente negada, mesmo tamanho com bytes diferentes, troca do primeiro arquivo durante leitura do segundo, nomes acentuados, itens exclusivos, subpastas, arquivo vazio, link simbólico e FIFO. A cobertura da comparação é do núcleo Swift, sem cliques automatizados no seletor de pastas.

**M37.** O painel AppKit de teste usou o formulário SwiftUI do app e o estilo de rolagem permanente. Foram duas aberturas e dois fechamentos por combinação, em cinco protocolos, português e inglês e dimensões de 335 × 320, 335 × 460 e 368 × 460 pontos. Nas 120 transições, a altura se manteve e a barra mudou de visibilidade no máximo uma vez por transição. O teste rolou até o fim quando havia conteúdo excedente. No S3 com 460 pontos, a altura do conteúdo alternou entre 409,5 e 482. O teste aciona o estado da seção em um painel sem foco, sem simular cliques no menu instalado. Execute `MOUNTLY_LIMIT_TEST=1 scripts/smoke.sh pt-BR` ou troque para `en` após o build do app.

**M41.** O laboratório WebDAV encerrou o processo Swift no item 8.000. Em execuções separadas, uma alteração remota e uma alteração local de mesmo tamanho impediram a retomada. Após repor os bytes de teste, truncamos a confirmação do último item. A retomada releu o item incerto e os 2.000 pendentes. O verificador Python conferiu os 10.000 arquivos e exatamente 10.001 GETs. Não reiniciamos o Mac. No SFTP, FTP, FTPS, WebDAV e MinIO, testamos cancelamento, troca de perfil, arquivo vazio, nome acentuado, subpasta e aparecimento de outro arquivo no destino. Os 75 testes passaram com Thread Sanitizer. Ampliamos a fila de conexão do servidor de teste de cinco para 64 após falhas esporádicas com seis clientes simultâneos. Dez repetições da bateria de seis leituras passaram.

**Validação isolada.** A quarta execução completa de `scripts/verify-release.sh` passou na revisão `b48198b`, incluindo M26, M27, M35, M45, M46 e M59. M41 foi testado depois, em separado.

**M27.** No WebDAV em loopback, oito blocos de 4 KiB distribuídos em quatro pares simularam uma prévia. Antes, recebemos 2.080.768 bytes além dos 32 KiB solicitados. Depois, nenhum byte extra nas três repetições, com os mesmos oito GETs. Leituras aleatórias também ficaram sem excedente. A leitura sequencial em blocos de 4 KiB sobre um arquivo de 4 MiB passou de nove para 11 GETs. Mediana de 18,01 ms nas três repetições (~222 MiB/s), contra 15,83 ms em uma medida anterior. A troca reduz tráfego em acessos curtos e acrescenta duas viagens à rede nesta sequência. O fluxo contínuo de arquivos grandes usa outro caminho.

**M46.** Durante uma requisição de 100 GB ao WebDAV local, 20 pares de listagem sem cache e abertura de um arquivo de 4 KiB levaram 2,81 ms ou menos em 95% dos casos. A transferência longa avançou 4.980.736 bytes no intervalo. O teste interrompe a transferência depois das medições e limita a resposta sintética a 64 MiB. A medição é do núcleo e não inclui a interface do Finder nem o tempo para transferir 100 GB.

**M45 na ponte.** Três consumidores concorrentes no WebDAV local, sem cache aquecido, pediram o mesmo intervalo, primeiro de 256 KiB e depois de 4 MiB. Em cada rodada cancelamos o primeiro e comparamos todos os bytes dos demais. Foram dois GETs no total e 4 MiB mais 256 KiB recebidos. No cenário de atraso de 700 ms, o consumidor lento retomou em intervalos condicionais e o total ficou abaixo de duas cópias completas. A bateria de 70 testes com MinIO e Thread Sanitizer passou. Os consumidores exercitam diretamente o caminho da ponte em Swift, sem abrir apps externos.

**M35.** Uma leitura fracionada de 1 MiB entregou dois blocos e sinalizou sucesso mesmo com invalidação da sessão depois do primeiro. A regressão agora exige que o segundo bloco seja recusado. A troca de sessão também cancela o transporte de leitura contínua. No WebDAV local, interrompemos uma cópia verificada de 4 MiB e simulamos uma desconexão sem resposta e uma recusa HTTP 403 nas duas retomadas seguintes. Os bytes parciais ficaram intactos, sem arquivo final. Uma nova tentativa transferiu apenas os bytes restantes e conferiu todos os bytes do resultado. Isso exercita a invalidação usada pelo monitor de rede e pelos eventos de sono, sem suspender o Mac.

**M26.** Com 32 clientes e blocos de 1 MiB, o cache configurado em 8 MiB manteve esse pico, reduziu os dados a 2 MiB em alerta e zerou no nível crítico. A recuperação do limite não trouxe os blocos descartados de volta. Em outra prova, 32 tarefas acessaram o cache durante 2.048 ciclos de escrita e leitura sob mudanças de pressão. Os dois testes passaram com Thread Sanitizer. Os eventos foram injetados sem esgotar a memória do Mac. A medição cobre os bytes de conteúdo retidos pelo cache, sem estimar a memória residente total.

**M59.** O MinIO acrescentou dados próprios ao marcador de paginação. Após devolver os marcadores intactos e filtrar a chave exata de cada entrada, o teste com páginas de duas entradas recuperou uma versão antiga de 4 MiB, distinguiu uma chave de prefixo semelhante e identificou a exclusão. O boto3 confirmou que o conteúdo atual continuou intacto. Cobertura adicional para perfil incompatível, marcador de exclusão e destino ocupado. O teste usa `MOUNTLY_VERSIONS=1`.

**M17 com Thread Sanitizer.** A semente `81173` completou 10.000 operações em MinIO, com 956 disputas, 4.105 versões, 1.344 marcadores de exclusão e 15 arquivos atuais. A verificação independente passou sem divergências e o sanitizador não emitiu alertas. Os dois clientes rodam no mesmo processo.

**Validação isolada.** A terceira execução completa de `scripts/verify-release.sh` passou na revisão `2315a47`, que inclui M39 e M44. O laboratório de versões e M59 foram testados separadamente depois dessa revisão.

**M17.** Em Moto, a rodada curta de 45 passos conferiu 18 versões e dez exclusões. Em MinIO, a semente `20261228` gerou 2.500 passos com 247 disputas. O boto3 conferiu os bytes de todas as 1.059 versões, 310 marcadores de exclusão e 16 arquivos atuais. Não restaram uploads multipart. São dois clientes Swift com filas separadas no mesmo processo.

**M44.** Em ensaios descartáveis via boto3, MinIO, Moto e rclone substituíram um objeto existente de 12 bytes por 4 MiB com `CopyObject` e `If-None-Match: *`. Nos três, a conclusão condicional de multipart recusou a troca. `verifyServerCopy` injetou outro cliente antes da publicação da cópia e da movimentação. O segundo conteúdo e a origem permaneceram intactos. Testamos ainda uma versão antiga, destino ocupado e pasta inexistente. A cópia de cinco bytes entre pastas leu dez bytes de conteúdo para verificação. O boto3 confirmou os atributos e as tags. A cobertura não inclui provedores que ignorem a condição também em multipart nem simula cliques no alerta de confirmação.

**M39.** Antes da correção, o MinIO perdeu tipo de conteúdo, idioma, controle de cache, dois campos personalizados e duas tags em PUT e multipart. A cópia durante o movimento preservou os campos. Depois, o cliente independente boto3 confirmou os três caminhos em MinIO, Moto e rclone com `MOUNTLY_METADATA=1`. O objeto multipart tem 16 MiB mais um byte. No simulador HTTP local, negar a consulta de tags impediu o PUT. Uma cópia com os bytes certos e metadados incompletos preservou a origem. Falta validar em uma conta AWS de teste.

**Validação isolada em `7f148f9`.** A segunda execução de `scripts/verify-release.sh` passou, incluindo as verificações de integridade, a seleção offline, o diagnóstico de nomes e as leituras compartilhadas. As medições de transporte e a preservação dos atributos S3 são posteriores.

**M47.** Um cenário com tarifas sintéticas, tentativa interrompida, leituras e gravações resultou em USD 0,081 no período e USD 0,182 na sessão. Os testes cobrem entradas inválidas, vírgula ou ponto decimal, tarifa zero e subtotal incompleto. Em MinIO, a medição de uma operação isolou um GET com erro e voltou ao total de dois GET e uma listagem. O total inclui respostas HTTP e tentativas. O custo real depende do provedor.

**M36.** Em Moto, uma listagem e um GET registraram duas operações. Um GET com versão divergente incrementou as falhas, mantendo o horário da última resposta bem-sucedida. Depois de fechar a sessão, consultar os contadores e gerar o relatório manteve o total de três requisições. Os testes cobrem 2.000 atualizações concorrentes, cancelamento, uma reserva local e a ausência de identificadores no texto. O painel passou em português e inglês com o perfil de demonstração.

**M20 e pendências.** A leitura do diário executa `quick_check` e verifica uma soma SHA-256 dos campos e da identidade da pasta em novas gravações. `journalRowIntegrity` mudou um byte do identificador de versão e truncou outro banco. O Mountly recusou a confirmação e preservou o arquivo em ambos. `pendingDestinationAndIntegrity` alterou os dados preparados antes da publicação. Não houve requisições. A ponte de rede calcula a soma durante a recepção e a compara com o arquivo gravado antes do envio.

**M20 e originais.** O Mountly calcula o SHA-256 dos dados recebidos, relê o arquivo antes de incorporá-lo e confere cada intervalo servido em blocos de 256 KiB. Acima desse tamanho, a tabela auxiliar contém 32 bytes por bloco. `originalBlocks` cobre um byte divergente, truncamento, tabela ausente e leitura atravessando a borda de um bloco. `missingOriginalProof` distingue uma imagem nova de um arquivo legado. Isso não valida o conteúdo de `writes.shadow`.

**M20 e arquivos de estado.** O teste `diskStateIntegrity` alterou um byte sem invalidar a sintaxe de cada plist, truncou o arquivo e trocou seu nome. O Mountly rejeitou as três variantes e preservou os dados. Os novos arquivos recebem uma soma SHA-256 em atributo estendido antes da troca atômica. O modo legado permite ler arquivos anteriores sem esse atributo. Nas novas imagens a marca no índice exige o atributo no próprio índice, no histórico de versões e nos originais. `scripts/lifecycle.py` passou da criação na versão 0.7 até a migração, interrupção, reabertura e retorno à cópia da versão anterior.

**M45 no disco local.** `verifySharedRanges` segurou o primeiro pedido até a entrada dos outros três. Cancelar o primeiro liberou esse leitor e manteve dois pedidos de 1 MiB e um de 4 KiB contido no primeiro intervalo. Moto registrou um GET e 1 MiB recebido com cache frio. O teste chama a fila usada pelo disco diretamente. Em unidade, outra montagem, outra versão e uma sessão reiniciada exigiram leituras independentes.

**M43.** O teste com Moto recusou um disco com `/Eventos/Foto` e `/Eventos/FOTO` antes de anexar a imagem. O erro apresentou os dois caminhos, com duas consultas de listagem, nenhum byte de arquivo e os dois objetos preservados. Casos de unidade cobrem nomes canonicamente equivalentes e quebras de linha.

**Validação em cópia isolada.** `scripts/verify-release.sh` passou em `d4c1691`, antes de M14 e M43. Incluiu recuperação e migração, geração de DMG e ZIP, instalação temporária, Finder e Quick Look, dois processos com cinco protocolos, S3 em MinIO, Moto e rclone, e interface em português e inglês. Os processos simulam dois clientes no mesmo Mac. O ensaio de suspensão usa notificações e interrupções controladas.

**M14.** Em Moto, o teste `verifySelectiveOffline` selecionou uma pasta, um arquivo contido nela e um arquivo externo. O plano contabilizou três originais distintos (16 bytes). Após ejetar e remontar com credenciais inválidas, os bytes selecionados permaneceram legíveis sem requisições. Um original de 10 bytes na pasta de nome parecido permaneceu pendente. A seleção não acompanha mudanças de nome nem inclui novos arquivos remotos.

**Cache em SSD.** O teste `swappedCacheBlocksFailClosed` trocou um bloco válido por outro de 4 KiB. A versão anterior aceitava os bytes incorretos, pois conferia somente o conteúdo. Agora a verificação inclui a chave do bloco e uma divergência causa nova leitura. A suíte também testa o prazo de validade, a reserva de espaço e a proteção de uma pasta que substituiu um arquivo de cache durante a limpeza.

**M52.** O teste do painel salvou uma pasta no perfil de demonstração de rede, confirmou isolamento entre perfis, ejetou, montou como disco local e abriu novamente a referência após remontagem. Cobertura de unidade para pasta movida, link simbólico e mudança de destino. O teste não aciona o seletor gráfico nem usa servidores SMB ou NFS externos.

**Explorar sem montar.** `MOUNTLY_EXPLORER=1 .build-fixtures/bin/python scripts/fixtures.py` verificou a listagem com sessão somente leitura nos cinco adaptadores diretos. Em Moto, 63 pastas exigiram duas páginas e abrir uma subpasta exigiu uma terceira requisição. Nenhum conteúdo de arquivo foi baixado. A listagem normal posterior retornou todas as entradas. O cenário não mede um bucket comercial com um milhão de objetos.

**Busca no índice local.** Uma execução Release de `scripts/scale.py` com `MOUNTLY_FAST_TEST=1 MOUNTLY_LOCAL_TEST=1 MOUNTLY_MANY_MOUNT=1` montou 100 mil arquivos SFTP em 2,08 s. Após encerrar a sessão, buscar `.TXT` e acessar a última página levou 4,4 ms no núcleo, sem novas requisições nem bytes recebidos. A medição exclui renderização e espera de digitação. A busca abrange o índice do disco de leitura. Faltam as alterações locais do disco editável.

**M23–M25, cópia pelo painel.** No S3 em Moto uma cópia de 16 MiB mais um byte retomou de 3 MiB. O WebDAV de teste retomou uma cópia cancelada de 4 MiB. Em ambos, o segundo cliente recebeu apenas o restante e o conteúdo final coincidiu com a referência. `scripts/recovery.sh` encerrou outro processo após 17 MiB e recuperou os 16 MiB sincronizados. Também foram testados versão incompatível, segundo escritor local, byte divergente, truncamento, link simbólico e aparecimento tardio do destino. O teste não exercitou o caminho de ⌘C e ⌘V do Finder.

**M42.** O ensaio de envio automático SFTP importou 40 arquivos em um disco exFAT de teste. A fila pausou, os 40 arquivos permaneceram íntegros no disco e nenhum apareceu no servidor. Retomar sem revisar falhou como esperado. Os testes de unidade abrangem eventos de remoção, a janela de dez segundos, gravações repetidas do mesmo arquivo, reabertura da fila e uma revisão desatualizada. Uma única notificação por pasta pode representar várias mudanças internas e escapar do limite.

**M38 e parte de M20.** Com o mesmo identificador de perfil, a recuperação de uma pendência em outro prefixo S3 publicou uma cópia no destino errado em Moto. O teste de regressão em `scripts/fixtures.py` exige recusa antes da primeira requisição, pasta B vazia e cópia íntegra com nome novo em A. Passou após a correção. O diário persiste a identificação do destino e o SHA-256 do conteúdo. A recuperação confere ambos. A identificação cobre o perfil configurado, sem comprovar a identidade física de um servidor substituído por trás do mesmo endereço.

Os testes cobrem também mudança de conta, protocolo, porta, região, bucket, caminho, normalização Unicode, perfil somente leitura e alteração ou truncamento do arquivo pendente. O ensaio `scripts/recovery.sh` reabriu o diário em outro processo após cinco fases de interrupção. A troca de prefixo foi testada na camada de recuperação, sem automatizar a edição do perfil pelo menu do Finder.


## Dois clientes, suspensão e interrupções de gravação

Rodada de 27 de dezembro de 2026 no macOS 27.2.1 em Apple Silicon. O teste usa dois processos Swift independentes, cada um com seu perfil, disco exFAT, cache e diário. Os destinos são descartáveis em loopback. Os processos compartilham apenas os sinais que ordenam os eventos do ensaio e os servidores de teste.

### Falhas reproduzidas antes das correções

| Situação | Resultado observado | Mudança na RC3 |
|---|---|---|
| Um processo para depois de verificar que o nome está livre e outro cria o arquivo | FTP e FTPS confirmaram as duas gravações. A primeira versão confirmada desapareceu do caminho remoto | Em FTP, FTPS e SFTP, cada escritor cria uma pasta de reserva exclusiva. Uma listagem nova precisa mostrar somente a reserva desse escritor para o nome desejado |
| A sessão é invalidada pouco antes da publicação | Os cinco protocolos ainda gravaram a edição porque a desconexão esperava na fila do volume | A invalidação sinaliza a mudança imediatamente. O envio verifica a sessão ao publicar e ao confirmar. O app pausa o envio automático se houver trabalho agendado ou em andamento |
| O corpo de um PUT WebDAV é interrompido | O original de 8 bytes foi substituído por um fragmento de 32 bytes | O app transfere para um nome novo, verifica os bytes, guarda a versão anterior e usa MOVE com condição de versão e proibição de sobrescrita |
| A limpeza da reserva reconecta após uma queda SFTP | A conexão auxiliar permaneceu ativa no teste de regressão | A limpeza encerra essa conexão ao terminar |

### Ensaios de recuperação

- O cliente A foi pausado com `SIGSTOP` durante uma criação, durante uma substituição e após revisar uma edição que se tornaria obsoleta. Em cada cenário o cliente B tentou gravar o mesmo caminho antes da retomada de A. As versões têm o mesmo tamanho e conteúdos diferentes. Cada disputa programada exigiu exatamente uma confirmação e o conteúdo remoto correspondente.
- Em SFTP, FTP, FTPS, WebDAV e S3, o servidor interrompeu a conexão com o processo cliente suspenso durante o envio. Em um cenário separado, o cliente invalidou a sessão antes da publicação. O SFTP também perdeu a resposta depois de mover o original e depois de instalar a edição. No primeiro caso o original voltou ao nome inicial. No segundo, a edição foi reconhecida na comparação sem um novo envio. O S3 teve a sessão invalidada antes de concluir um multipart de 16 MiB.
- Cada execução completa envolve 15 disputas, 13 falhas adicionais e 28 registros pendentes esperados. Dois processos novos remontam os dez discos, conferem todos os arquivos e diários byte a byte sem fazer requisições e só então consultam o servidor. **Manter ambas no Mac** precisa conservar cada edição divergente com o nome correspondente.
- As três execuções finais, alternando MinIO, rclone serve s3 e Moto, passaram com 45 disputas, 15 quedas durante a suspensão do cliente e 84 registros pendentes conferidos. A bateria de lançamento passou com instalação limpa, arquivos ZIP e DMG, recuperação após encerramento abrupto, migração, falta de espaço, Finder, Quick Look e painel nos dois idiomas. O teste combinado de suspensão e queda foi repetido separadamente após o ajuste do processo auxiliar.
- O Thread Sanitizer executou 32 dos 40 testes registrados na configuração de integração. Os demais dependem de condições específicas. Cinco rodadas extras de concorrência no mesmo processo cobriram 200 tentativas em 25 disputas, com uma confirmação por disputa. A reserva de outro cliente sobreviveu à tentativa de gravar o mesmo nome com capitalização diferente.

### Limites e custo

A reserva por nome depende de clientes cooperantes e de uma listagem consistente. Não expira por tempo. Uma interrupção pode deixar uma pasta de reserva, um temporário ou um backup. Veja [recuperação](RECOVERY.md). O servidor precisa permitir as operações adicionais. As verificações aumentam o número de requisições e as releituras durante a escrita. Não há renovação periódica de reservas em repouso.

A troca por renomeações pode deixar o nome temporariamente ausente. A invalidação de sessão não desfaz comandos já recebidos pelo servidor. Clientes externos, servidores que ignoram condições e movimentos de diretórios inteiros ainda podem interferir. Os ensaios com processos independentes cobrem o disco de edição do Mountly. Ainda faltam [dois Macs físicos, suspensão do sistema e troca real de rede](BACKLOG.md). SMB e NFS usam o cliente nativo do macOS. Os provedores via rclone continuam somente leitura.

---

# Mountly 1.0.0-rc.2

## Integridade sob concorrência e falhas de rede

Rodada de 27 de dezembro de 2026, macOS 27.2.1 em Apple Silicon e Xcode 27.3. Todos os destinos de escrita eram descartáveis e em loopback. Os testes de regressão estão em [Integrity.swift](../Tests/MountCoreTests/Integrity.swift) e nos dois servidores de teste [fixtures.py](../scripts/fixtures.py) e [interrupted_reads.py](../scripts/interrupted_reads.py). O [guia de compilação](BUILD.md) descreve como repetir a rodada.

### Falhas reproduzidas e correções

| Cenário | Resultado anterior | Proteção na RC2 |
|---|---|---|
| Oito clientes criando o mesmo arquivo | Uma rodada aceitou sete criações em FTP, sete em FTPS, quatro em WebDAV e uma em cada um de SFTP e S3. O conteúdo final podia divergir de uma gravação já aceita | A reserva do caminho considera servidor, porta, bucket, raiz e componentes do nome, inclusive diretórios sobrepostos e os dois lados de um movimento. A reserva cobre a releitura final |
| Temporário com um byte alterado, preservando o tamanho | SFTP, FTP e FTPS publicaram a cópia divergente | O cliente confere o SHA-256 do temporário antes da renomeação. Uma divergência interrompe a publicação |
| Outro escritor altera o destino sem mudar o tamanho ou a data | SFTP, FTP e FTPS substituíram o caminho que o outro escritor acabara de salvar. A versão anterior podia ficar no backup remoto | O cliente reconfere o conteúdo depois da transferência e verifica o backup antes da troca final. A alteração concorrente do teste permaneceu no caminho original |
| Servidor WebDAV aceita um PUT sem alterar os bytes | A operação de escrita do modo de rede podia ser considerada concluída | A verificação agora é comum ao disco de edição, à ponte de rede e à publicação de uma cópia recuperada. Uma resposta positiva com conteúdo divergente mantém a operação sem confirmação |
| Primeiro intervalo sem a ETag solicitada ou cópia com bytes mutáveis | Era possível concluir uma cópia sem comprovar a versão | A primeira resposta e as retomadas devem apresentar a ETag forte esperada. Uma cópia offline sem identificador forte exige a releitura do conteúdo antes de entregar o arquivo |
| S3 confirma uma cópia de tamanho correto e conteúdo divergente | O movimento apagava a origem do teste | O cliente verifica a resposta, as versões e o conteúdo dos dois objetos antes de tentar a remoção condicional da origem. No teste de falha, a origem ficou disponível |
| S3 com paginação inconsistente ou objeto não vazio com nome de pasta | A listagem podia omitir dados | O cliente rejeita respostas sem indicação de paginação válida, tokens contraditórios e marcadores de pasta que contenham dados |
| Inicialização com perfil inválido ou protocolo nativo enviado ao adaptador incorreto | Encerramento do processo por libdispatch ao liberar um objeto inativo | O perfil é validado antes de criar as fontes de eventos. O aplicativo recebe um erro comum |

### Limites

A reserva de caminhos é local ao processo. Outro Mac, um cliente externo, dois endereços diferentes para o mesmo servidor ou um provedor que ignore condições de escrita podem escapar dessa coordenação. FTP, FTPS e SFTP não garantem comparação e troca atômicas. Pode haver mudanças entre a última verificação e a renomeação. Uma interrupção nesse intervalo pode exigir inspeção do backup e do temporário. Em S3, copiar e apagar continuam sendo duas operações.

As releituras aumentam o tráfego durante gravações, substituições, movimentos S3 e cópias sem versão forte. Não há um novo temporizador em repouso. Um servidor que não devolva a ETag prometida pode passar a recusar leituras. Em um volume sem versão forte, uma segunda leitura grande concorrente pode ser recusada enquanto o canal de transferência está ocupado. Aplicativos que escrevem durante a cópia e leitores diretos do Finder ainda exigem atenção. Use um único escritor por arquivo e guarde uma cópia independente de dados importantes.

### Medição de custo das proteções

Em um ensaio SFTP de leitura em loopback, com 15 ms adicionais por abertura, a primeira implementação da releitura levou 1,94 s e 36 chamadas para copiar e verificar 128 MiB. A segunda passagem passou a usar um fluxo independente para arquivos grandes sem versão forte. O ensaio final levou 1,06 s e cinco chamadas. Uma leitura sem essa segunda verificação levava cerca de 0,5 s na RC1. A verificação do arquivo local reutiliza um buffer de 1 MiB. O pico RSS do processo de testes durante a bateria com 100 mil entradas passou de 342,2 para 250,2 MiB entre as duas implementações da RC2.

| Ensaio no Mac de teste | Observação na RC2 |
|---|---:|
| Montar um disco de leitura com 100 mil entradas | 2,07 s |
| Enumerar as 100 mil entradas | 0,98 s |
| Ler 4 KiB a 50 GiB no disco local | 20,64 ms e 16 KiB transferidos |
| Ler 128 MiB sequencialmente no disco local | 2,78 s |
| Ler 128 MiB sequencialmente no volume de rede | 0,57 s |

O cliente WebDAV do macOS pode iniciar uma leitura completa especulativa antes de um acesso aleatório. Evitar a junção de duas versões sem ETag elevou o tráfego de uma leitura de 4 KiB a 64 MiB para 9,57 MB no primeiro teste do volume de rede. A ponte agora dá ao cliente 20 ms para abandonar essa leitura depois do primeiro bloco, mantendo o mesmo fluxo se ele continuar. A medição caiu para 604 KB. Em três repetições específicas, foram 784 KB a 1,23 MB. Ainda há tráfego extra em relação ao acesso direto pelo disco local. Esses números são amostras com outras suítes ativas, sem medição de rede externa ou de bateria.

### Cobertura da rodada

- A bateria de lançamento passou com MinIO, rclone serve s3 e Moto. Os testes do painel em português e inglês cobriram os cinco protocolos, reconexão, senha SFTP expirada, ejeção e retomada offline. O executável do DMG montado em leitura e o instalado foram comparados com o app compilado. A verificação estrita de assinatura passou e o app iniciou sem Dock.
- Na versão final dos testes de concorrência com Thread Sanitizer, dez rodadas independentes contra os cinco protocolos produziram 50 disputas e 400 tentativas. Em cada disputa uma criação foi confirmada, sete foram recusadas como conflito e a leitura posterior conferiu todos os 65.536 bytes do vencedor. O detector não emitiu alertas nos cenários executados.
- Cada rodada também disputou confirmações e gravações de uma mesma fila persistente. A edição mais nova e os 64 itens independentes foram recuperados ao reabrir a fila.
- O ensaio de integração com MinIO executou 35 de 39 testes. Os quatro condicionais de migração, espaço, reinício e escala foram executados em processos separados. O detector de corridas também foi usado em uma execução independente com os adaptadores reais e servidores locais.
- No rclone, o ensaio conferiu a identificação dos três tipos de remoto, a recusa de gravação em Google Drive, Dropbox e OneDrive e a leitura de uma configuração WebDAV local pelo rclone, incluindo arquivo ausente e leitura curta. SMB e NFS foram exercitados na construção de URLs, separação dos adaptadores e validação dos perfis.
- As contas de nuvem reais, o tráfego entre dois computadores, a suspensão física, a troca de Wi-Fi e servidores reais SMB e NFS permanecem no [backlog](BACKLOG.md). Não foram usados arquivos pessoais. Os testes não demonstram impossibilidade de corrupção sob todas as condições.

---

# Mountly 1.0.0-rc.1

Rodada de 27 de dezembro de 2026 em um Mac Apple Silicon, macOS 27.2.1 e Xcode 27.3. Os serviços e os dados usados na validação são descartáveis e locais. A versão permanece candidata até a validação em dois Macs, com rede e suspensão reais. Veja o [roteiro de validação](BUILD.md), o [backlog](BACKLOG.md) e o [guia de recuperação](RECOVERY.md).

## Matriz do disco de edição

| Destino | Proteção na leitura | Publicação | Cobertura desta rodada |
|---|---|---|---|
| SFTP | Originais guardados e conferidos antes de editar | Temporário e renomeação | Senha, chave, interrupção, resposta perdida após gravação, reconexão e conflito |
| FTP | Originais guardados e conferidos antes de editar | Temporário e renomeação | Servidor local sem TLS e comparação por conteúdo |
| FTPS | Mesma proteção do FTP | Temporário e renomeação | TLS explícito com certificado da suíte local |
| WebDAV | ETag forte ou originais guardados | Condição HTTP. O servidor deve aceitar um identificador de versão | WsgiDAV com identificador sem aspas no PROPFIND. A escrita usa a forma entre aspas. Listagens parciais e respostas 403 foram recusadas nos testes de análise |
| S3 | Leituras condicionais por ETag | Condição HTTP na escrita | MinIO, rclone serve s3 e Moto. O fluxo do painel e o link temporário usaram MinIO |

A comparação e a resolução são explícitas. O envio automático é opcional. A aplicação de uma decisão pausa o envio. Novas gravações depois da retomada podem voltar a ser enviadas. FTP, FTPS e SFTP não fornecem uma operação atômica de comparação e troca. Ainda pode ocorrer uma alteração externa no intervalo entre a conferência e a gravação. O suporte S3 foi exercitado com implementações locais, sem conta de um provedor comercial.

SMB e NFS continuam com a montagem de rede do macOS. Os remotos acessados pelo cliente rclone permanecem em leitura. O uso de `rclone serve s3` como servidor de testes exercita o adaptador S3 do Mountly.

## Cenários de validação

| Ensaio | Evidência |
|---|---|
| M01 e M03 | Um disco criado pelo código da 0.7.0 manteve o documento confirmado, um rascunho e uma pendência sem confirmação. A nova versão recebeu outro documento. Um processo terminou com o disco ativo, o segundo acesso foi recusado e a reabertura recuperou o arquivo sincronizado em disco e o aviso da fila. O retorno usou uma cópia preservada anterior à migração |
| M02 | Alteração de sete bytes atravessando o limite de 2 MiB em 4 MiB. Depois da troca externa, o disco preparado conservou os demais bytes ao remontar. Em S3 com ETag e sem a preparação, a rotina de leitura de um setor ainda ausente recusou o original alterado. Em SFTP, FTP e FTPS, recusar a preparação impediu a primeira montagem e deixou o perfil livre |
| M04 a M06 | Em cada protocolo, a prévia preservou os nomes locais e a listagem remota. O teste recebeu uma versão de tamanho diferente, conferiu igualdade, enviou uma edição e exerceu as três escolhas de conflito. Uma falha de gravação no registro de versões depois da instalação dos dados preservou o backup local e o envio sem confirmação. A comparação reconheceu os dois conteúdos já entregues sem retransmitir. Mudanças após a prévia e bloqueio compartilhado por outro processo impediram a substituição. A exportação recusou uma cópia de segurança alterada sem mudança de tamanho |
| M07 a M09 | A revisão mostrou renomeação provável, pasta vazia, arquivo vazio, oito arquivos movidos em lote e nomes acentuados. O pacote de documento foi excluído da comparação. O modelo do painel recebeu eventos, enviou, pausou, reconectou e preservou ambas as versões. Eliminações não foram propagadas |
| M10 | Dois discos simultâneos com perfis, identificadores e sessões independentes editaram o mesmo documento. A publicação da revisão antiga foi recusada nos cinco protocolos. O SFTP interrompeu um envio e, em outro, encerrou a conexão depois de aceitar a gravação. O diário manteve a cópia, e a igualdade foi conferida sem retransmitir |
| M11 | A suíte reabriu as cinco fases do diário. Uma imagem de 48 MiB provocou a recusa de reserva com pouco espaço. O servidor SFTP passou a rejeitar a senha com o disco montado. O rascunho permaneceu legível, a falha e o histórico não expuseram a senha do teste, e a reconexão voltou a funcionar. As notificações de suspensão e retorno foram locais ao processo |
| M13 | Compilação de produção, verificação de assinatura, DMG e SHA-256, instalação em diretório vazio e ZIP extraído com assinatura válida e executável idêntico ao original. Testes em português e inglês de menu sem Dock, duas montagens, ejeção e janela de ajustes. Os segredos sintéticos usados nas duas suítes não apareceram no log consolidado |

A integração principal executou 29 dos 33 testes cadastrados. Os quatro condicionais foram executados separadamente nos ensaios de espaço, migração, interrupção e escala. Os testes do painel usam o modelo SwiftUI e capturas das views. Não simulam cada interação física com a barra do macOS.

## M12 · Desempenho

Medianas de três execuções alternadas por versão, em Release, em loopback SFTP com atraso adicional de 15 ms por abertura. Mesma máquina, instrumentação de memória e dados sintéticos. Os testes de escala usam volumes de leitura. A montagem de um disco editável sem identificadores fortes tem um custo inicial adicional proporcional ao volume de originais, com download e releitura para conferência.

| Ensaio | 0.7.0 | 1.0.0-rc.1 |
|---|---:|---:|
| Montagem do disco local com o arquivo esparso de 100 GiB | 484 ms | 476 ms |
| Leitura de 4 KiB a 50 GiB | 20,28 ms | 20,25 ms |
| Leitura sequencial de 128 MiB pelo disco local | 46,54 MiB/s | 46,55 MiB/s |
| Montagem local com 100 mil entradas | 2,101 s | 2,138 s |
| Enumeração das 100 mil entradas no disco | 0,963 s | 0,956 s |
| Pico RSS do processo de testes incluindo a enumeração | 248,7 MiB | 251,0 MiB |
| Listagem de 100 mil entradas no cliente SFTP | 1,346 s | 1,337 s |
| Leitura sequencial de 128 MiB pelo volume de rede | 229,61 MiB/s | 220,52 MiB/s |

A montagem com 100 mil entradas levou de 2,066 a 2,308 s na candidata. Para o acesso aleatório de 4 KiB, o servidor transferiu 16 KiB em uma requisição. O pico RSS inclui o cliente de teste, os nomes enumerados e alocações anteriores no processo. Não representa o tamanho de uma conexão ociosa.

Na leitura do volume de rede, a primeira série mostrou uma queda de cerca de 4% em vazão. As seis execuções fizeram 13 requisições e transferiram os mesmos 140.378.112 bytes por leitura. O resultado inclui o cliente WebDAV do sistema e a ponte local.

Para investigar a diferença na vazão, repetimos só a montagem de rede, o acesso aleatório e a leitura sequencial cinco vezes por versão, invertendo a ordem das versões. As medianas foram 213,12 MiB/s na 0.7.0 e 218,51 MiB/s na candidata. As faixas se sobrepuseram e a queda não se repetiu. Parte das execuções coincidiu com a suíte de integração. Os valores descrevem este Mac e não permitem concluir que há ganho ou perda sustentada em redes externas.

### Repouso com discos de edição

Discos SFTP com original pequeno guardado no Mac, envio automático ativo e filas vazias. Os valores usam o tempo de CPU acumulado de `ps` com resolução de 0,01 s e a memória física de `vmmap`. As janelas começam após a montagem e a preparação. O sistema e os servidores de teste ficam fora da conta. A amostra prolongada usou uma compilação instrumentada do ciclo 1.0 com a fila persistente e os originais protegidos, anterior aos ajustes finais de interface e recuperação. Outras montagens de teste ocorreram no mesmo Mac durante a coleta.

| Versão | Discos | Espera programada | CPU no intervalo | Memória física inicial → final | Leituras e listagens SFTP |
|---|---:|---:|---:|---:|---:|
| 0.7.0 | 1 | 43 s | 0,00 s | 23,7 → 23,6 MiB | 0 |
| 0.7.0 | 5 | 43 s | 0,01 s | 25,5 → 25,4 MiB | 0 |
| 0.7.0 | 10 | 43 s | 0,00 s | 28,4 → 27,7 MiB | 0 |
| 1.0 | 1 | 43 s | 0,01 s | 23,8 → 23,8 MiB | 0 |
| 1.0 | 5 | 43 s | 0,01 s | 25,7 → 25,5 MiB | 0 |
| 1.0 | 10 | 30 min | 0,66 s | 25,2 → 24,4 MiB | 0 |

Com dez discos, as amostras do processo ficaram separadas por 31 min e 1 s. O consumo médio correspondeu a aproximadamente 0,035% de um núcleo. A instrumentação verificou chamadas de leitura de arquivos e listagem no servidor SFTP. A medição não exclui outros eventos do sistema ou acessos de aplicativos ao volume. Os intervalos curtos da 0.7.0 permitem comparar o tamanho do processo, com duração insuficiente para comparar autonomia de bateria.

### Distribuição e limites de validação

O DMG também foi montado em leitura e o executável foi comparado com o app compilado. A instalação local substituiu a 0.7.0 depois da ejeção dos volumes de teste. A cópia instalada iniciou com política de app acessório e a verificação de assinatura passou. A análise estrita de estilo do Swift encontrou os mesmos oito apontamentos de nomes e laços presentes na 0.7.0. As 415 chaves de localização coincidem nos dois idiomas.

As medições e validações acima são locais. Continuam pendentes as etapas físicas de M10 e M11. O ensaio com pouco espaço usou uma imagem pequena, sem esgotar o SSD do Mac. A interrupção do transporte depois da aceitação pelo servidor foi induzida no SFTP. A falha de registro local depois da entrega foi induzida nos cinco protocolos. Para arquivos importantes, mantenha uma cópia independente.

---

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
