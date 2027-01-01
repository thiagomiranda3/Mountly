# Compilação e validação

Abra o Package.swift com o Xcode 27 ou use o Swift Package Manager pelo Terminal. O target Mountly é o app, FinderExtension fornece os indicadores opcionais e VolumeExtension é a extensão FSKit. O script de empacotamento monta os bundles com Info.plist, ícone, bibliotecas e assinaturas.

## Acompanhamento de baterias longas no Mac

Os scripts de verificação da versão, estresse, interface, protocolos e benchmark registram a coluna `cur inuse` de `Per-task.ledger` e de `proc_task` do `zprint`. Há uma leitura no início, outra a cada 30 segundos enquanto o teste roda e uma final. Um teste chamado por outro usa o mesmo monitor. As linhas `[mountly-tests]` saem em stderr. A versão instalada não consulta esses contadores.

Para consultar uma vez ou acompanhar outro comando, use

```sh
python3 scripts/test_resources.py
python3 scripts/test_resources.py -- swift test
python3 scripts/test_resource_watch.py
```

Em uma sessão longa com muitas montagens, houve falhas de criação de processos e uma leitura de 17.068 registros, mesmo com baixa pressão de memória. Após reiniciar o Mac, a leitura caiu para 1.151. Essas observações são globais. Não identificam o responsável pelo crescimento nem estabelecem um limite universal do macOS.

O monitor emite um aviso a partir de 8.000 registros, de uma alta de 1.024 desde o início ou de uma alta de 512 com quatro leituras crescentes. A partir de 12.000, destaca a proximidade da faixa em que houve problemas. São sinais para acompanhar o Mac e avisar quem o usa com antecedência. A contagem pode variar com outros processos. Uma leitura ausente aparece como desconhecida. Os avisos mantêm a execução dos testes sem cota de ciclos e deixam a decisão de reiniciar o Mac com o usuário.

### Confirmação da ejeção

O teste `swift test --filter 'mountDeparture|mountFailureOffers'` consulta a tabela de montagens sem enviar comandos de ejeção. Confere o caso de um caminho ainda ocupado, uma URL inválida, um caminho livre e a orientação após a falha do comando. O app consulta a tabela do kernel com `getfsstat` e `MNT_NOWAIT`. Não abre pastas de rede para saber se o volume saiu.

Para verificar um disco local e um volume de rede descartáveis com resposta perdida, use `MOUNTLY_MOUNT_OUTCOMES=1 python3 scripts/test_resources.py -- swift test --filter mountHelperConfirmsLostReplies`. O teste verifica a identidade do volume e exige uma única execução de cada comando. Também verifica a recusa quando outro volume ocupa o caminho.

### Pastas temporárias dos testes de montagem

Quando o Python usa a pasta de sistema do usuário em `/var/folders`, os laboratórios que entram em `watching()` criam suas pastas temporárias em uma área privada sob `/private/tmp`. Isso vale também quando a verificação de uma versão já está medindo o uso de recursos. Uma pasta temporária personalizada continua valendo. O monitor mantém o `TMPDIR` dos processos filhos, pois o Swift Package Manager usa esse local para coordenar compilações concorrentes.

A limpeza dessa área externa usa somente `rmdir`. Se o laboratório deixou um volume ou algum arquivo, o monitor registra a pasta para inspeção. Não apague uma pasta que ainda contenha uma montagem. Consulte a lista de volumes e o resultado da ejeção antes de inspecionar os arquivos do teste.

Para verificar o isolamento, a restauração após erro e a preservação de pastas substituídas, execute `python3 scripts/test_resource_watch.py`.

## Indicadores no Finder

```sh
scripts/build.sh
MOUNTLY_INDICATOR_BUNDLE="$PWD/dist/.build.noindex/Mountly.app" swift test --filter finder
MOUNTLY_XPC_ROUNDS=32 MOUNTLY_XPC_DELAY_MS=6200 swift test --skip-build --filter finderRoundTripsThroughAnonymousXPC
scripts/smoke.sh pt-BR
scripts/smoke.sh en
MOUNTLY_EDIT_SMOKE=1 MOUNTLY_AUTO_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR
```

O empacotamento verifica o ponto de extensão, a classe principal, as versões, a assinatura e o isolamento. O app encontra o [serviço do Finder Sync](https://developer.apple.com/documentation/findersync/fifindersyncprotocol) no diretório pai local, sem procurar arquivos nos discos. As duas pontas conferem a identidade e o hash do executável emparelhado com [NSXPCConnection](https://developer.apple.com/documentation/foundation/nsxpcconnection/setcodesigningrequirement(_:)). O teste XPC usa uma conexão anônima e os protocolos de produção. Não ativa a extensão nem substitui o ensaio visual.

O segundo teste aguarda 6,2 segundos antes do primeiro envio da primeira rodada, enquanto a extensão simulada guarda duas solicitações. As próximas rodadas usam conexões novas sem atraso artificial. `FINDER_XPC us` registra, em microssegundos desde o início da rodada, o envio, a aceitação, a primeira entrega e a resposta. O teste dá até 15 segundos à abertura e exige a resposta correta em até 5 segundos a partir da entrega. Os limites valem só para o laboratório. A fila mantém até quatro volumes em espera, com até 64 KiB de nomes de arquivos e 64 KiB de nomes de pastas por volume. Os testes verificam reconexão, descarte de respostas antigas, fechamento parcial, pressão e expiração de pedidos sem pasta aberta.

Para exercitar a fila de caminhos antes da conexão com o app, use `swift test --filter finderPending`. O teste com prazo zero mantém a fila principal ocupada até a entrega e a reabertura. O teste com prazo de 30 ms aguarda o temporizador e verifica se o descarte poupou as janelas abertas.

Com a extensão ativada pelo usuário, execute também o roteiro abaixo em um perfil descartável.

1. Monte um volume de edição com originais sob demanda. Abra dois diretórios com arquivos de mesmo nome no Finder. Repita em um diálogo de abertura.
2. Prepare somente um original. Confira o ícone no caminho exato e compare a descrição em Serviços. Crie um rascunho e pause uma cópia gerenciada.
3. Em outro cliente, crie uma versão conflitante no servidor de laboratório. Compare as versões e confira a prioridade do conflito. Não aceite substituições durante esse ensaio.
4. Gere uma falha de leitura do lado da origem, descarte o aviso, feche a pasta e ejete o disco. Confira a remoção dos indicadores. Remonte com o mesmo nome e verifique que nenhum estado antigo reaparece.
5. Role 12 mil itens, compare requisições com e sem extensão, feche as janelas e observe o repouso. Separe as requisições do Finder e suas miniaturas das leituras do app. Registre versão do sistema, memória e CPU da extensão e do app.

### Custo da rolagem

Para medir somente a resolução local de URLs, a validação dos nomes e a fila de indicadores, execute na raiz do projeto.

```sh
mkdir -p .build
xcrun swiftc -O -whole-module-optimization -parse-as-library -package-name Mountly -swift-version 6 \
    Sources/BadgeKit/*.swift scripts/finder_load.swift -o ".build/finder-load"
".build/finder-load"
```

O programa prepara as entradas antes da medição, aquece cada caso uma vez e imprime a mediana de cinco amostras de CPU por chamada. Os quatro grupos têm nomes curtos, caracteres de vários idiomas, 120 diretórios aninhados e nomes sintéticos próximos ao limite de 4 KiB. Nenhum arquivo é aberto por meio das URLs de teste. Os tempos não incluem o desenho dos ícones, a comunicação com o app ou o Finder.

## Nomes Unicode entre o Finder e o servidor

```sh
swift test --filter remotePath
MOUNTLY_PATH_TEST=1 MOUNTLY_PATH_MOUNT=1 MOUNTLY_PATH_EDIT=1 \
    MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_PATH_TEST=1 MOUNTLY_PATH_MOUNT=1 MOUNTLY_PATH_EDIT=1 \
    .build-fixtures/bin/python scripts/fixtures.py
```

A primeira etapa testa separadores, listagens Unix, notificações do disco e recuperação. Cada execução dos servidores usa seis pastas de laboratório com nomes repetidos em níveis diferentes, uma pasta e um arquivo iniciados por acento combinante e um arquivo em forma decomposta. O processo Swift copia, grava e renomeia, recusa um diário que aponta para outra grafia e verifica o conteúdo local. Os dois parâmetros opcionais de montagem exercitam o acesso de rede pelo macOS e o disco de edição exFAT com originais offline. Após as ejeções, o processo Python lê diretamente os nomes e os bytes nos servidores e confere também os originais retidos por renomeação.

### Reservas em pastas com acentos

```sh
MOUNTLY_FINDER_ROUNDTRIP=spellings .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_FINDER_ROUNDTRIP=spellings .build-fixtures/bin/python scripts/fixtures.py
```

O caso `spellings` também cria uma pasta SFTP de 515 arquivos. O teste consulta a pasta via PROPFIND, interpreta o XML recebido em blocos e compara cada endereço com os bytes originais. Repita a primeira linha com `MOUNTLY_PATH_MOUNT=1` para montar o volume oculto, comparar a lista completa e ler os dois arquivos com pontuação seguida de acento e um vizinho. A verificação de lançamento já ativa essa opção.

Os [caracteres aceitos pelo XML 1.0](https://www.w3.org/TR/xml/#charsets) restringem o texto das propriedades. Uma propriedade opcional impossível de representar é omitida. A [identidade do recurso continua no endereço](https://www.rfc-editor.org/rfc/rfc4918.html#section-15.2). O teste `swift test --filter davProperties` verifica a grafia, a separação entre URL e nome exibido e o tratamento de identificadores de versão.

O servidor SFTP local apresenta `Páginas` com acento composto e `Canções` com acentos decompostos. O cliente abre cada uma pela grafia equivalente e depois repete com as duas grafias. A consulta anterior alimenta o cache. Cada pasta contém duas reservas vazias. O Mountly só deve ocultar a que corresponde aos bytes exatos do nome fornecido pelo servidor. A outra continua acessível pela busca e pelo comando de mostrar no Finder. As duas precisam continuar no servidor.

A pasta maior traz ainda 5.001 arquivos. O laboratório confere seis posições nos limites de página com o arquivo de controle ocupando a primeira posição. A pasta menor traz um arquivo e dispensa paginação. A segunda consulta e os pedidos por posição não podem fazer novas listagens. Este teste não monta volumes.

### Troca de nome após a publicação

```sh
MOUNTLY_NAME_RACE=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_NAME_RACE=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_WRITE_COUNTS=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

Nos dois primeiros comandos, um processo independente muda a grafia do arquivo ou de uma pasta enquanto o Swift aguarda uma confirmação. O teste exige conflito, confere o diário e lê os nomes e os bytes pela origem após a saída do cliente. Cada execução cobre duas etapas em cada uma das seis conexões. O terceiro comando conta as operações de transporte na criação e substituição de arquivos de 8 KiB na raiz e em três subpastas. A preparação das pastas e a leitura por um segundo cliente ficam fora dos contadores.

### Perda de resposta em uma conexão reutilizada

```sh
.build-fixtures/bin/python scripts/publication_replay.py
```

O teste inicia um servidor HTTP/1.1 local. Primeiro o cliente abre a conexão com HEAD. O servidor exige que a operação seguinte use a mesma conexão, confere o corpo completo e fecha a conexão antes da resposta. Uma leitura independente deve encontrar o conteúdo do outro escritor. A simulação cobre cinco operações S3 e seis WebDAV, incluindo arquivos vazios, uma parte com início diferente de zero, o manifesto, cópia, renomeação, criação de pasta e exclusão.

O libcurl pode tentar enviar novamente uma requisição após perder a conexão reutilizada. O Mountly usa [CURLOPT_PREREQFUNCTION](https://curl.se/libcurl/c/CURLOPT_PREREQFUNCTION.html) para barrar uma segunda tentativa da mesma transferência HTTP com corpo de arquivo ou método de gravação. Cada operação nova recebe uma autorização própria para transmitir. Se o transporte tentar repetir o pedido, o resultado é uma interrupção com publicação incerta. O cliente deve conferir o estado remoto antes de decidir como prosseguir. O teste também exige que três envios independentes de cada protocolo usem uma única conexão saudável.

O cenário local verifica a emissão de requisições no transporte. Ele não garante a execução única por proxies ou pelo serviço de destino. As pré-condições, os registros de recuperação e a conferência dos bytes continuam necessários.

### Requisições para conferir gravações grandes

Use servidores descartáveis. Os quatro comandos abaixo não montam volumes.

```sh
export MOUNTLY_MINIO="$PWD/.build/tools/minio"
MOUNTLY_WRITE_COUNTS=1 MOUNTLY_WRITE_BYTES=12583043 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_WRITE_COUNTS=1 MOUNTLY_WRITE_BYTES=12583043 MOUNTLY_WRITE_DELAY_MS=80 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_WRITE_PROOFS=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_PROOF_MEMORY=1 .build-fixtures/bin/python scripts/fixtures.py
```

Compare `WRITE_CALLS` e `WRITE_SAMPLE` por operação. O atraso opcional ocorre uma vez antes de cada leitura no SFTP, FTP, FTPS e WebDAV. O S3 serve de controle, sem atraso. O cronômetro inclui a preparação interna de `Storage.apply`, a publicação e a conferência. A montagem do laboratório, a criação do diário e a leitura por uma segunda conexão ficam fora da medição.

A criação deve verificar o temporário e o resultado final. A substituição sem referência anterior deve ler o original, o temporário, o original novamente, o backup, o temporário novamente e o resultado final. A quantidade de bytes deve cobrir todas essas leituras, inclusive a última parte do arquivo. Compare ainda o tamanho exato e o conteúdo no segundo cliente. Use tamanhos de 1 byte até 16 MiB para variar a posição do último bloco.

O terceiro comando altera o último byte do backup ou do temporário usando outra conexão. Verifica os arquivos do servidor e o conteúdo recuperável no diário. Um servidor WebDAV adicional exige intervalo completo e `If-Match`. Testa queda da conexão, sessão encerrada, cancelamento, intervalo incorreto, resposta curta ou longa, versão trocada e ETag ausente, repetido ou diferente. O quarto comando confere 128 MiB mais 131 bytes em um processo separado, mede o crescimento do pico de memória residente e recusa um aumento de 32 MiB ou mais.

Para a prova pelo disco montado, veja [Identificador repetido no WebDAV](#identificador-repetido-no-webdav). Repita a bateria M17 de 2.000 operações após cada otimização.

O teste `MOUNTLY_WRITE_PROOFS=1` também envia um arquivo de 8 MiB mais 17 bytes a um serviço local que responde antes de receber todos os dados. Cobre WebDAV e S3, uma parte de 5 MiB a partir de um deslocamento de 2 MiB e um corpo enviado por POST como no encerramento de multipart. O script confere a quantidade que chegou ao servidor e recusa uma segunda chamada no mesmo caminho. Depois de um conflito HTTP 412, a mesma conexão lógica precisa aceitar um arquivo vazio. A contagem do transporte é independente da comparação de conteúdo.

### Caminho completo após gravar no S3

O [laboratório de confirmação](../scripts/s3_write_readback.py) usa um serviço S3 descartável em loopback. Ele confere a ordem das listagens, o envio condicional único e a leitura pela versão. O primeiro comando inclui erros de caminho, versão e conteúdo. O segundo injeta 40 ms em cada listagem dos oito casos válidos e imprime o tempo do envio com a conferência. O último repete os casos com o Thread Sanitizer.

```sh
.build-fixtures/bin/python scripts/s3_write_readback.py
.build-fixtures/bin/python scripts/s3_write_readback.py --skip-build --delay-ms 40
.build-fixtures/bin/python scripts/s3_write_readback.py --tsan
```

O S3 devolve a chave inteira de cada objeto na [listagem do prefixo](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html). Em um envio individual, essa chave fornece os bytes do caminho completo antes da releitura. O Mountly mantém a consulta da pasta imediata e o delimitador usado na montagem, inclusive para [contas com restrição de prefixo](https://docs.aws.amazon.com/AmazonS3/latest/userguide/amazon-s3-policy-keys.html). A entrada precisa ter o tamanho esperado e um ETag forte e não vazio. A leitura solicita exatamente essa chave com `If-Match`. Um arquivo vazio não exige baixar bytes.

Se a pasta tiver várias páginas, a busca antes da leitura pode parar na página que contém a chave. Esse resultado parcial não alimenta o cache. A consulta anterior ao envio e a última conferência da pasta continuam até a página final. O laboratório usa seis páginas com o arquivo na primeira, terceira ou última e testa uma duplicata, uma grafia equivalente em Unicode e um token repetido mesmo depois de o arquivo aparecer.

A verificação final percorre todas as pastas. O Mountly rejeita a ausência de um componente, um arquivo no lugar de uma pasta ou uma grafia diferente. O tamanho, a data e a versão devem continuar iguais. A prova guarda um diário em cada recusa, reabre o registro e confere os bytes salvos. Para um arquivo a três níveis da raiz, com uma página por pasta, o laboratório exige quatro listagens antes do envio, uma antes da leitura e quatro na confirmação. As cópias em lote mantêm as próprias verificações de prefixo.

### Concorrência na conclusão multipartes

```sh
swift build --build-tests
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_COMPLETION=1 .build-fixtures/bin/python scripts/fixtures.py
.build-fixtures/bin/python scripts/s3_completion.py
```

Em M301, a interface que atende o Finder recebe 16 MiB mais 37 bytes por envio. O servidor recebe duas partes de 8 MiB e uma de 37 bytes. Na criação e na substituição, o segundo cliente grava enquanto a conclusão ainda está em trânsito ou depois de publicada, antes da resposta ao Mac. Outros cenários interrompem a resposta da segunda parte ou da conclusão. A conta de teste consulta todas as versões e verifica o conteúdo de cada uma, o arquivo atual, as cópias locais exportadas e a ausência de partes pendentes.

Em 31 de dezembro, a compilação 254 passou nos dez cenários com MinIO e nos mesmos dez com RustFS e Alpine. Os dois servidores responderam 412 quando o concorrente terminou primeiro. Após uma conclusão aceita seguida de edição externa, o Mountly detectou a divergência sem sobrescrever o novo conteúdo. As duas respostas de conclusão perdidas por servidor deixaram apenas uma publicação cada. O teste usa dados descartáveis em serviços locais.

### Mover e apagar no S3

Use dados gerados localmente. O cliente Swift passa pela interface de rede que atende o Finder. O teste encerra dois processos de propósito, um imediatamente antes da remoção e outro logo depois. Reabra as pendências em um processo independente para verificar os bytes. A leitura das pendências não deve emitir pedidos ao bucket.

```sh
swift build --build-tests
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_MOVES=1 .build-fixtures/bin/python scripts/fixtures.py
.build-fixtures/bin/python scripts/s3_moves.py
swift test --scratch-path .build/tsan-rc --sanitize=thread --filter s3Removal
MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_MOVES=1 .build-fixtures/bin/python scripts/fixtures.py
for format in APFS HFS+; do
  MOUNTLY_LAB_FILESYSTEM="$format" MOUNTLY_S3_MOVE_SPACE=1 MOUNTLY_S3_MOVES=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
done
```

O comando com `scripts/s3_moves.py` usa o RustFS e um cliente Alpine no Docker. Os demais usam o MinIO descartável. O intermediário bloqueia gravações inesperadas. Para objetos vazios, omite ou troca o ETag da origem e envia um ETag fraco ou repetido na conferência do destino. Nos quatro casos, confirme que ambos os nomes continuam presentes e que não houve pedido de exclusão. Quando o pedido de exclusão chega, outro cliente pode trocar a origem, trocar o destino ou apagar a cópia. O ensaio também interrompe a sessão, altera uma resposta com ETag igual, omite a confirmação e recusa a consulta final. A versão de cada escritor é conferida pelo segundo cliente. Nos ensaios de espaço, nenhuma publicação pode acontecer se o Mac não conseguir reservar a cópia local.

No endpoint padrão da AWS, a [exclusão condicional](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-deletes.html) depende do ETag. Para mover ou renomear no S3 e para excluir em serviços personalizados, confira [GetBucketVersioning](https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetBucketVersioning.html), [ListObjectVersions](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectVersions.html) e a leitura por identificador. As permissões correspondentes incluem `s3:GetBucketVersioning`, `s3:ListBucketVersions` e `s3:GetObjectVersion`. O Mountly só aceita `Enabled`, uma versão acessível diferente de `null` e um histórico coerente. Enviar `DELETE` com `versionId` pode [remover uma versão permanentemente](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteObject.html). O Mountly mantém o identificador fora da requisição de exclusão.

### Uma leitura para dois destinos

O comando `.build-fixtures/bin/python scripts/fixtures.py` inclui duas verificações com S3 e WebDAV. Na suíte concorrente, a cópia para dois destinos exige integridade e permite leituras adicionais somente se um consumidor ficou para trás. Há também uma pausa deliberada até o outro destino publicar. O consumidor pausado deve retomar a versão escolhida, e `paired_read_fallbacks` deve aumentar em um. O ensaio de custo roda em um processo separado, sem a carga dos outros testes. Exige exatamente um GET para duas cópias de 4 MiB, com 60 ms de diferença na preparação e zero retomadas. Confira as linhas `Measured paired copies`.

Para isolar a espera de um dos dois destinos, use a simulação de WebDAV lento.

```sh
MOUNTLY_PAIR_PACED=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O servidor entrega 4 MiB ao longo de mais de dez segundos. O cliente segura um destino até o outro publicar. O teste falha se o destino livre ficar dez segundos sem avançar enquanto o primeiro está parado. Listar a origem antes de iniciar a cópia não consome esse prazo. Avisos repetidos com a mesma contagem de bytes também não reiniciam a contagem. Além da ordem de conclusão, o teste confere a retomada independente do leitor em atraso e os bytes das duas cópias.

### Troca de nome durante a cópia

```sh
MOUNTLY_NAME_RACE=copy MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_NAME_RACE=copy .build-fixtures/bin/python scripts/fixtures.py
```

Cada execução altera o nome de um arquivo ou de uma pasta sem mudar os bytes. Os seis transportes passam pelas mesmas três etapas, em operações separadas. A troca ocorre após o último bloco, durante uma pausa antes da primeira leitura e durante uma pausa entre a verificação final e a publicação local. Na pausa inicial, o contador de leituras de conteúdo deve permanecer zerado.

WebDAV com ETag forte e S3 também passam pela retomada de um prefixo sincronizado e pela cópia para dois destinos. O laboratório verifica que nenhum destino foi publicado e que os quatro bytes do prefixo anterior permanecem disponíveis nos casos de retomada. O processo externo confere o nome e o conteúdo da origem uma segunda vez depois de o cliente terminar.

## Bloqueios locais

Com os serviços locais de teste instalados, rode na raiz do projeto.

```sh
swift test
.build-fixtures/bin/python scripts/claim_test.py
MOUNTLY_CLAIM_STRESS=32 MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_SYNC_ONLY=1 \
  MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro ensaio com dois processos usa apenas arquivos temporários. Verifica reserva do escritor, revisão, disco de edição e controle de upload em partes. O segundo repete o cancelamento da preparação inicial nos protocolos sem versão forte antes de comparar e reabrir discos. A liberação deve acontecer no fim da operação e preservar a exclusão mútua mesmo quando outro processo já assumiu o arquivo.

## Remotos do rclone

Para conferir a escolha local de uma conta sem acessar a nuvem, execute os comandos a seguir. Aponte a variável para o binário instalado se ele estiver em outro local.

```sh
MOUNTLY_RCLONE="$PWD/.build/tools/rclone" swift test --filter 'remoteNames|helperQuery|cloudRemotes'
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --skip-build --filter helperQuery
MOUNTLY_REMOTE_CHOICES=1 scripts/smoke.sh pt-BR
MOUNTLY_REMOTE_CHOICES=1 scripts/smoke.sh en
```

O teste de cancelamento de um processo auxiliar usa duas filas distintas para o observador e a chamada bloqueante. A linha `HELPER_CANCEL` separa o tempo de encerramento do auxiliar (`worker`) e o intervalo total até o retorno ao chamador (`caller`). Ambos precisam ficar abaixo de três segundos. A mesma verificação exige que o processo tenha sido recolhido e que a próxima consulta na fila funcione.

Os testes usam uma configuração temporária, verificam a grafia exata dos nomes e recusam dados ambíguos ou excessivos. A janela de depuração usa um provedor simulado para observar a consulta inicial, o cancelamento ao digitar, uma resposta atrasada, a nova tentativa e a escolha explícita. O editor precisa continuar inativo até o clique em **Escolher…**. Confira também a expansão de **Limites da conexão** com `MOUNTLY_LIMIT_TEST=1`.

Com o rclone disponível em `.build/tools/rclone` ou em `MOUNTLY_RCLONE`, execute na raiz do projeto com o ambiente de testes instalado.

```sh
.build-fixtures/bin/python scripts/crypt_fixture.py --mount
.build-fixtures/bin/python scripts/rclone_write_lab.py
```

O primeiro ensaio cria configuração privada, senha descartável e um armazenamento local em pasta temporária. A aplicação só lê o remoto. Verifica tipo incorreto, nomes Unicode, arquivo vazio, início, fim, quebras de bloco, leitura contínua e conteúdo do disco local. Confere os arquivos de origem antes e depois e recupera todos os bytes por uma invocação separada do rclone. Omita `--mount` para testar sem montar.

O segundo ensaio usa um servidor WebDAV de loopback. Insere um arquivo diferente logo antes do pedido de publicação e observa se os [modos de cópia do rclone](https://rclone.org/docs/#immutable) preservam a versão recém-criada. O resultado descreve o binário e o adaptador medidos. Uma resposta bem-sucedida do comando, isoladamente, não prova que o outro arquivo foi preservado.

### Demanda de leitura no cofre montado

```sh
for window in 512 0; do
  .build-fixtures/bin/python scripts/crypt_fixture.py --mount --mib 64 --method reader --window "$window"
done
.build-fixtures/bin/python scripts/crypt_fixture.py --mount --mib 64 --method manager
.build-fixtures/bin/python scripts/crypt_fixture.py --mount --mib 64 --method offline
```

O ensaio usa um disco de leitura, uma pasta local temporária e um arquivo aleatório de 2 a 512 MiB mais 137 bytes. Compara o SHA-256 da origem, do destino e de uma recuperação independente. `reader` pede até 8 MiB por leitura ao macOS. `manager` usa `FileManager.copyItem`. `offline` usa a cópia verificada do Mountly, com releitura integral do remoto. O modo `manager` mede uma operação pela API de arquivos do Mac. A cadência do Finder pode variar. A janela 0 usa o ajuste automático. A janela fixa de 512 KiB conserva a divisão anterior em requisições de até 1 MiB para a imagem.

`CRYPT_DEMAND` agrupa as requisições recebidas do macOS pelo tamanho em bytes e informa o máximo de bytes reservados para os dados em trânsito. `CRYPT_COPY` conta leituras de conteúdo pedidas pelo Mountly ao rclone e bytes já decifrados. Consultas de diretórios e operações internas do provedor ficam fora dessa conta. `CRYPT_IDLE` mede a memória física do processo Swift de teste após o intervalo de repouso. O teste inclui leitor e servidor no mesmo processo. O RSS máximo incorpora a preparação do teste e os resultados de memória excluem o subprocesso do rclone.

### Incluir o rclone no pacote

O build padrão permanece pequeno e não busca ferramentas na rede. Para distribuir um pacote Apple Silicon com o cliente incluído, passe o caminho do [ZIP oficial da versão 1.76.1](https://downloads.rclone.org/v1.76.1/) na variável `MOUNTLY_RCLONE_ARCHIVE`. O empacotamento recusa qualquer arquivo que não corresponda à [soma SHA-256 publicada](https://downloads.rclone.org/v1.76.1/SHA256SUMS) e fixada em [rclone_bundle.py](../scripts/rclone_bundle.py). Extrai apenas o executável e o aviso de [licença](https://rclone.org/licence/), confirma a arquitetura e assina o executável antes do aplicativo.

```sh
mkdir -p .build/tools
export MOUNTLY_RCLONE_ARCHIVE="$PWD/.build/tools/rclone-v1.76.1-osx-arm64.zip"
curl --fail --location --proto '=https' --proto-redir '=https' \
  -o "$MOUNTLY_RCLONE_ARCHIVE" https://downloads.rclone.org/v1.76.1/rclone-v1.76.1-osx-arm64.zip
scripts/build.sh
app="$PWD/dist/.build.noindex/Mountly.app"
codesign --verify --deep --strict "$app"
MOUNTLY_INDICATOR_BUNDLE="$app" swift test --filter packagedRcloneMatchesBuildOption
export MOUNTLY_RCLONE="$app/Contents/Helpers/rclone"
```

O Mountly procura o cliente em `Contents/Helpers` apenas na hora de usá-lo. Em uma compilação sem o cliente, a busca se limita a `/opt/homebrew/bin` e `/usr/local/bin`. Nenhum login ou volume é necessário para testar o empacotamento. Para validar o caminho sem cliente incluído, remova `MOUNTLY_RCLONE_ARCHIVE` do ambiente, compile novamente e repita o teste do pacote. Para a bateria de lançamento, use um binário externo em `MOUNTLY_RCLONE` antes de rodar `scripts/verify-release.sh`. A segunda parte da bateria passa a usar a cópia interna após recompilar o pacote.

### Conferir o cofre local

Com o ambiente de testes preparado, use um cliente externo ou o do pacote. A opção `--docker` exige a imagem do [laboratório no Alpine](#clientes-linux-no-docker). O teste também executa a recuperação independente no Mac.

```sh
.build-fixtures/bin/python scripts/vault_fixture.py --docker
.build-fixtures/bin/python scripts/vault_cost.py --mib 4
.build-fixtures/bin/python scripts/vault_cost.py --mib 128 --skip-build
.build-fixtures/bin/python scripts/power_cut.py
```

A [criação e a restauração](../README.md#cofre-local) usam pastas temporárias e uma senha de teste descartável. O rclone no Alpine recebe apenas os dois objetos criptografados e essa senha por um canal de entrada, sem acesso à rede ou a diretórios do Mac. O teste exige o mesmo conteúdo, o recibo SHA-256 e uma leitura parcial que atravessa o limite de um bloco. Também cobre arquivo vazio, nome com normalização diferente, metadados do Finder, cancelamento no primeiro bloco, arquivos truncados, links, troca de pasta, origem substituída e colisão no destino. O teste de falta de espaço usa um disco pequeno e verifica se o cofre e um recebimento respeitam a reserva um do outro.

O [ensaio de custo](../scripts/vault_cost.py) usa a configuração otimizada por padrão. Cada execução cria e restaura uma cópia local, confere o original e realiza quatro leituras independentes de 8.193 bytes pelo adaptador rclone crypt em um servidor WebDAV local. `body_bytes` mede os corpos das respostas GET enviados pela aplicação WebDAV, sem cabeçalhos, listagens ou custos de transporte. `phys_delta` é a variação em bytes da memória física do processo Swift entre o início e cada amostra. `maxrss` e `child_maxrss` são os picos de memória residente do processo de testes e dos filhos já encerrados. Os tempos incluem a criação do processo auxiliar. As medições não representam um provedor comercial.

Na compilação 203, a [conferência sem extração](../Sources/MountCore/VaultCheck.swift) usa o mesmo leitor de recibos da restauração. O rclone calcula SHA-256 durante a leitura de cada arquivo. O Mountly recebe a lista de somas, limitada a 512 bytes para o formato de um arquivo e a 8 MiB para coleções. O catálogo vincula os dados aos caminhos exatos, aos tamanhos e às pastas vazias. Basta uma linha desconhecida, duplicada ou incompleta para interromper a conferência. Os testes verificam um arquivo truncado, itens trocados com o mesmo tamanho, substituição de uma entrada depois de abrir a pasta, cancelamento e ausência de pasta de saída.

### Identificador de um cofre

O [identificador externo](../Sources/MountCore/VaultReference.swift) é opcional. O [verificador independente](../scripts/verify_vault.py) aceita a pasta ainda criptografada no macOS ou no Linux. Guarde o código fora dela, em um local de confiança. Para comparar, cole o código completo na segunda linha, quando o shell aguardar a entrada.

```sh
read -r referencia
python3 scripts/verify_vault.py "/caminho/do/cofre" --id "$referencia"
```

A comparação confirma que a árvore armazenada é a mesma da referência. Ela não atesta autoria nem testa a senha. Para testar a recuperação, use também **Conferir** no Mountly ou faça uma restauração de teste.

O valor começa com `MV1-` seguido do SHA-256 em hexadecimal minúsculo. O cálculo usa o cabeçalho `Mountly sealed 1` e uma linha por caminho criptografado relativo em ordem de bytes, inclusive o recibo e as pastas vazias. Cada linha termina com LF, inclusive o cabeçalho. As linhas são `D caminho` ou `F tamanho sha256 caminho`, com o tamanho em bytes decimais e a soma sobre os bytes criptografados. Datas, localização da raiz e o arquivo regular `.DS_Store` ficam de fora. Não há nomes originais no código. Uma referência guardada junto do cofre pode ser substituída com ele.

A bateria `vault_collection.py --docker` confere o identificador no Mac e em um contêiner separado sem a senha. Uma alteração de um byte impede a confirmação. O ensaio Swift verifica a troca por outro cofre válido com a mesma senha e exige que não apareça nenhum destino.

### Publicar um cofre novo no S3

O [laboratório de cofres S3](../scripts/vault_s3.py) usa os mesmos perfis de teste em loopback do [laboratório de protocolos](../scripts/fixtures.py). Use o binário local do rclone e a pasta de dependências de testes. Para comparar com um segundo cliente real, execute também a última linha com o Docker Desktop ativo.

```sh
export MOUNTLY_RCLONE="$PWD/.build/tools/rclone"
swift test --filter vaultPublicationRequiresExplicit
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_VAULT=1 .build-fixtures/bin/python scripts/fixtures.py
.build-fixtures/bin/python scripts/vault_s3.py --skip-build
```

A preparação reabre o cofre pelo descritor da pasta e confere recibo, árvores e hashes. O plano resultante contém o inventário cifrado e a identidade da sessão. A configuração temporária do rclone sai de uso antes da aprovação. O Mac registra o lote em disco, envia apenas objetos cifrados e os [marcadores de pastas vazias](https://rclone.org/s3/#s3-directory-markers), relê os arquivos com a versão observada e confere o SHA-256. O recibo cifrado só é enviado depois da revisão dos demais itens. Cada publicação exige [ausência da chave no S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html). A operação não faz reserva exclusiva da pasta.

O ensaio cobre um arquivo, uma coleção, criação concorrente, resposta perdida no meio e no fim, arquivo inesperado na pasta vazia, mudança de sessão e troca de conteúdo mantendo o tamanho. Depois, outro processo confere os seis lotes interrompidos com acesso de leitura, sem a pasta de origem e sem a senha. No Docker, o rclone no Alpine lê diretamente do RustFS. O teste compara os arquivos recuperados, as pastas e o recibo em memória. Nenhum diretório do Mac é montado no contêiner.

### Consultas durante o envio de um cofre

Para medir o custo de navegar por várias subpastas, acrescente grupos de quatro diretórios dentro de uma pasta comum. O laboratório do MinIO introduz o atraso indicado em cada pedido HTTP ao intermediário e conta as operações separadamente da criação do cofre. Execute a partir da raiz do repositório, depois de preparar as ferramentas descritas acima.

```sh
export MOUNTLY_RCLONE="$PWD/.build/tools/rclone"
export MOUNTLY_MINIO="$PWD/.build/tools/minio"
swift test --filter VaultS3ListingTests
MOUNTLY_S3_VAULT=1 MOUNTLY_VAULT_GROUPS=16 MOUNTLY_VAULT_LATENCY_MS=8 \
  .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_S3_VAULT=1 MOUNTLY_VAULT_GROUPS=66 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_VAULT_GROUPS=16 .build-fixtures/bin/python scripts/vault_s3.py --skip-build
```

A linha `S3VAULT` mede o intervalo do envio aprovado até a última verificação. Compare o tempo, a CPU em microssegundos e a variação da memória física e do pico residente em bytes. A linha `TRAFFIC scale` informa os pedidos e os bytes dos documentos de listagem sem os cabeçalhos HTTP. Some `LIST` e `probe` para obter o total de [ListObjectsV2](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html) com e sem delimitador. A verificação de 16 grupos com MinIO limita essa soma a 150 e o total dos corpos a 300.000 bytes. A ordem depende dos nomes cifrados. A rodada de 66 grupos atravessa o limite da otimização.

Para uma chave aninhada, entre a primeira e a 64ª publicação confirmada, a revisão pode conferir o prefixo inteiro de uma vez. Ela exige a grafia exata da raiz, o pai já confirmado e a ausência do primeiro componente novo. Depois disso, o envio volta a consultar o caminho de cada item. Assim, o tamanho das respostas de revisão por objeto não cresce indefinidamente com o cofre. O inventário final sempre percorre todas as páginas, antes e depois de publicar o recibo. Cada marcador de pasta vazia tem confirmação própria. A revisão não coloca uma árvore parcial no cache do Finder.

### Conferir um cofre no S3 com acesso de leitura

Use os comandos de [publicação de um cofre](#publicar-um-cofre-novo-no-s3). O ensaio remove do caminho de teste a pasta original, os cofres locais, o histórico e o arquivo com a senha. Um novo processo recebe o endereço e um identificador `MV1-`. O servidor intermediário rejeita qualquer gravação e exige o validador de versão em cada leitura de conteúdo.

A consulta de tamanho é cancelada antes de baixar qualquer arquivo. Nesse ponto, a contagem de GETs de conteúdo deve continuar em zero. O processo seguinte confere um arquivo, uma coleção e um envio com resposta final perdida. Repete a listagem a cada duas chaves para exercitar a paginação, pausa entre leituras e testa o cancelamento e a troca de sessão. Um segundo cliente grava novos bytes de mesmo tamanho depois que o servidor já leu o primeiro objeto, antes de o Mac receber a resposta. A revisão final precisa recusar a mudança. Outro processo volta a ler todo o cofre e precisa recusar a cópia pelo identificador. O programa externo confere que o objeto do segundo cliente foi preservado.

O [cálculo do identificador](../Sources/MountCore/VaultReference.swift) é comum às duas origens. No S3, o Mountly reconstrói as pastas implícitas a partir dos caminhos, exige os marcadores das vazias e compara listagens antes e depois da leitura. A verificação usa um leitor temporário sujeito aos limites do volume, sem consultar ou invalidar o cache do Finder. A leitura confirma os bytes observados. Ela não congela o bucket nem impede uma edição posterior.

### Salvar um cofre do S3 no Mac

O mesmo [ensaio](../scripts/vault_s3.py) executa a fase `download` com a conta de leitura em outro processo, sem a senha, a configuração do rclone ou os originais. Use os comandos de [publicação do cofre](#publicar-um-cofre-novo-no-s3). No MinIO e no RustFS, os seis arquivos dos dois cofres devem gerar seis GETs de conteúdo. A medição separa listagens e HEADs. A pausa acontece entre arquivos. A tentativa de repetir a cópia no mesmo destino deve falhar antes da primeira requisição.

O programa de controle confere os dois identificadores, todos os bytes cifrados e as pastas vazias. O `.DS_Store` do Finder fica fora do cofre. No ensaio com Docker, um contêiner Alpine sem rede recebe a pasta baixada e a senha de teste, abre a coleção com o rclone e devolve uma árvore para comparação com o original. Um segundo ensaio lê o bucket diretamente.

A transferência escreve no mesmo fluxo que calcula o identificador remoto. O aplicativo reabre os arquivos locais e recalcula o identificador antes da publicação exclusiva. Essa segunda leitura usa o disco do Mac. O botão de salvar depois de **Conferir conteúdo** começa uma transferência nova porque a conferência anterior descartou o conteúdo lido.

O [teste de concorrência](../scripts/vault_download.py) cria uma pasta ou um link no destino durante a leitura. Também troca um arquivo temporário depois da conferência local, mantendo tamanho e data, e substitui um objeto remoto entre a leitura pelo servidor e a entrega ao Mac. Verifique que o outro conteúdo permaneceu intacto e que nenhuma dessas tentativas publicou a pasta local. O cancelamento e a troca de sessão devem interromper a transferência após um GET. Com o identificador errado, os dois GETs terminam e a cópia é recusada.

### Cofre S3 em várias partes

O [laboratório multipart](../scripts/vault_parts.py) cria um bucket temporário com versões, um arquivo de 16 MiB mais nove bytes e um cofre de arquivo único. O arquivo cifrado exige três partes. A última é menor que 8 MiB. Use o MinIO para o teste local e a [rede descartável de contêineres](#clientes-linux-no-docker) com RustFS e Alpine para a verificação independente.

```sh
export MOUNTLY_RCLONE="$PWD/.build/tools/rclone"
swift test --filter vaultPublicationRequiresExplicit
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_VAULT_PARTS=1 .build-fixtures/bin/python scripts/fixtures.py
.build-fixtures/bin/python scripts/vault_parts.py
```

| Momento da interrupção | Resultado esperado |
|---|---|
| Controle sem interrupção | Arquivo e recibo completos, identificador válido |
| Segunda parte interrompida ou resposta perdida | Nenhum objeto publicado |
| Mudança da sessão após a primeira parte | Nenhuma parte seguinte e nenhum recibo |
| Segunda gravação antes de concluir | O segundo cliente conserva sua versão |
| Erro dentro de HTTP 200 | Envio sem confirmação |
| Resposta final perdida depois da publicação | Arquivo íntegro sem confirmação, recibo ausente |
| Processo encerrado após a primeira parte | Lote reaberto e uma sessão multipart de 8 MiB no servidor |

O mesmo teste simula falhas durante a leitura da cópia boa pelo Mac. Compare os deslocamentos solicitados em bytes, o número de leituras do recibo, o identificador e os resumos de cada arquivo. Nenhum caso deve afetar a origem nem deixar arquivos temporários.

| Leitura do arquivo cifrado | Início dos pedidos de conteúdo | Resultado esperado |
|---|---|---|
| Sem falha | 0 | Pasta idêntica |
| Queda após 4 MiB | 0 e 4.194.304 | Pasta idêntica |
| Nova queda durante a retomada | 0 e 4.194.304 | Nenhuma pasta publicada |
| Troca de um byte na continuação | 0 e 4.194.304 | Nenhuma pasta publicada |
| Troca de um byte na primeira resposta | 0 | Nenhuma pasta publicada |
| Pausa manual no meio do arquivo | 0 e 0 | Pasta idêntica |

Após reabrir os sete lotes em modo de leitura, confirme que só o processo encerrado deixou uma parte pendente. O teste cria uma segunda tentativa de 37 bytes para essa chave e uma de 99 bytes para uma chave com o mesmo prefixo. O Mountly deve listar duas tentativas ao consultar o lote. O cliente independente confere os três envios antes e depois da consulta.

O intermediário confere todas as partes, a ordem, a condição de criação na [conclusão](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html) e os pedidos de [cancelamento](https://docs.aws.amazon.com/AmazonS3/latest/API/API_AbortMultipartUpload.html). Uma resposta HTTP 200 pode trazer um erro no corpo. O código do servidor e os bytes efetivamente publicados são verificados separadamente. O teste proíbe apagar objetos e repetir partes. O cancelamento de uma sessão em curso pode deixar partes no servidor. O cliente de verificação lista as sessões por pasta e por chave completa e cruza os identificadores com os observados na rede.

Depois de remover os caminhos locais da origem, da senha e do cofre, outro processo verifica os sete registros interrompidos em modo de leitura. O SDK confere o hash de cada versão, a ausência de marcadores de exclusão e a preservação de um arquivo vizinho. O Linux lê o arquivo do cofre íntegro com o rclone e compara o SHA-256 do conteúdo original. O ensaio de troca de sessão usa uma interrupção no processo Swift. O Mac permanece acordado.

### Conferir uma coleção sem o Mountly

A [seleção de vários itens](../README.md#cofre-local) usa a mesma configuração local do cofre de um arquivo. O auxiliar recebe um item de cada vez por descritor em uma pasta de trabalho vazia. O destino final só é criado por renomeação exclusiva depois de sincronizar os arquivos e os diretórios, revalidar a origem e conferir os resultados. Uma interrupção antes da publicação só autoriza remover os itens conhecidos que conservaram a identidade conferida.

O [inventário](../Sources/MountCore/VaultIndex.swift) cruza a árvore no disco e os caminhos de [rclone lsjson](https://rclone.org/commands/rclone_lsjson/) com `--recursive --encrypted`. Cada entrada física deve ter uma única correspondência. O [recibo](../Sources/MountCore/VaultCatalog.swift) é gravado dentro do cofre como `Mountly.collection`. Os bytes UTF-8, com LF depois de cada linha, têm este formato.

```text
Mountly collection 1
<quantidade de arquivos e pastas> <soma dos tamanhos dos arquivos>
<SHA-256 da sequência de registros em hexadecimal minúsculo>
```

Cada registro traz `D <caminho>` para uma pasta, inclusive vazia, ou `F <tamanho> <SHA-256 do conteúdo> <caminho>` para um arquivo. As linhas também terminam em LF. Os caminhos relativos usam Unicode NFC e barras entre os componentes. Ordene pelos bytes UTF-8 dos caminhos, sem o próprio recibo. Os tamanhos são decimais e os resumos são hexadecimais minúsculos. Na criação, o Mountly lê o conjunto inteiro por [rclone hashsum](https://rclone.org/commands/rclone_hashsum/) com `SHA-256 --download` e confere inclusive os bytes do recibo. Na restauração, relê os arquivos produzidos e reconstrói o recibo antes de expor a pasta.

```sh
.build-fixtures/bin/python scripts/vault_collection.py --docker
```

O [ensaio](../scripts/vault_collection.py) usa nomes repetidos em pastas diferentes, uma pasta vazia, um arquivo vazio, um oculto e um irmão fora da seleção. O cliente no Alpine recebe apenas o cofre e a senha de ensaio. O segundo contêiner recebe os dados sintéticos recuperados e o [verificador Python](../scripts/verify_vault.py). Ambos rodam sem rede e sem montar diretórios do host. A verificação também recusa troca de conteúdo com tamanho idêntico, remoção de uma pasta vazia, links e itens desconhecidos. O ensaio Swift cobre a colisão no destino durante a publicação em ambos os sentidos, alteração de origem com restauração de data, arquivos truncados, cancelamento, troca de temporário e quarentena herdada somente na subpasta marcada.

### Retomar leituras da nuvem pelo Finder

```sh
swift test --filter nativeResumeOfUnversionedCloudReads
MOUNTLY_DROPBOX_MOUNTED=1 .build-fixtures/bin/python scripts/dropbox_lab.py --skip-build
MOUNTLY_RCLONE="$PWD/.build/tools/rclone" .build-fixtures/bin/python scripts/crypt_fixture.py --mount --method reader --mib 16 --skip-build
```

O primeiro teste simula a saída dos comandos do rclone para Google Drive, OneDrive e Dropbox. A montagem de rede atende um GET completo e um pedido de continuação por data. Um segundo escritor altera um byte antes do intervalo, sem mudar o tamanho ou a data da listagem. Verifique que a montagem recusa a continuação sem entregar bytes e que o PUT continua bloqueado.

O segundo comando usa a API do Dropbox simulada por um servidor local e testa também o disco de leitura. O terceiro usa o próprio rclone com dados temporários e confere o arquivo copiado do disco crypt. Esse tipo de conexão só aceita disco local e não passa pela retomada HTTP do volume de rede.

### Cancelar pedidos do rclone no volume

Execute `.build-fixtures/bin/python scripts/cloud_interrupt.py` com `MOUNTLY_RCLONE` apontando para o cliente de teste. O servidor WebDAV no próprio Mac atende um remoto crypt com dados descartáveis. Ele retém uma única resposta antes de enviar os cabeçalhos. Cada caso só libera essa resposta depois de receber e comparar outra leitura no mesmo volume. O limite de cinco segundos no servidor serve para encerrar um caso travado e conta como falha.

O [teste](../Tests/MountCoreTests/CloudInterruptions.swift) redefine a sessão durante a listagem e a leitura de conteúdo. Cancela a listagem normal, a navegação antes da montagem, a listagem do Finder e a leitura de um intervalo. Ao pausar a conferência de uma cópia, a nova consulta precisa usar a sequência posterior à pausa. O oitavo caso cancela essa conferência. O processo de teste informa o tempo até o retorno da operação interrompida e até obter os novos bytes. A fila deve estar livre antes de o servidor soltar a resposta antiga.

### Login guiado sem contas reais

```sh
MOUNTLY_RCLONE="$PWD/.build/tools/rclone" swift test --filter 'cloudLogin|cloudIdentity|cloudConfiguration|cloudRemotes|sharePoint|helperInput|helperQuery'
MOUNTLY_CLOUD_LOGIN=1 scripts/smoke.sh pt-BR
MOUNTLY_CLOUD_LOGIN=1 scripts/smoke.sh en
```

O teste real do [assistente do rclone](https://rclone.org/commands/rclone_config_create/) usa uma configuração nova para cada provedor e para no pedido de autorização manual. Não abre o navegador nem envia um código. O teste do processo de login combina criptografia real com respostas simuladas do provedor. Ele cobre a perda de rede, a rejeição nas Chaves, a troca de arquivo, a resposta tardia e o cancelamento antes e depois da gravação. A janela oculta usa apenas informações fictícias. Não capture telas, respostas ou registros de uma autorização real.

Para o [Google Drive](https://rclone.org/drive/#drive-readonly), o aplicativo solicita `drive.readonly` e consulta o identificador e o endereço em [about.get](https://developers.google.com/workspace/drive/api/reference/rest/v3/about/get). Para o [OneDrive](https://rclone.org/onedrive/#onedrive-access-scopes), solicita `Files.Read`, `User.Read` e `offline_access`. Confere [o usuário conectado](https://learn.microsoft.com/en-us/graph/api/user-get) e [o disco principal](https://learn.microsoft.com/en-us/graph/api/drive-get). A identidade depende do identificador do usuário e, no OneDrive, do disco. Um endereço de e-mail idêntico sozinho não autoriza a troca.

Na busca opcional do SharePoint, o [rclone](https://rclone.org/onedrive/) abre um login separado com `Files.Read User.Read Sites.Read.All`, sem pedir acesso offline. A configuração temporária é descartada antes da consulta do Mountly ao Graph. Depois de conferir a conta corporativa, o app [resolve o site pelo caminho](https://learn.microsoft.com/en-us/graph/api/site-getbypath?view=graph-rest-1.0) e [lista as bibliotecas](https://learn.microsoft.com/en-us/graph/api/drive-list?view=graph-rest-1.0). A [paginação](https://learn.microsoft.com/en-us/graph/paging) usa o próximo endereço completo apenas na mesma coleção do Graph. O limite é de 32 KiB por resposta, 32 páginas e 256 bibliotecas. Uma página incompleta, um destino estranho ou uma repetição abortam a busca inteira. A segunda autorização precisa confirmar o mesmo usuário, ID, nome e endereço. A simulação de interface usa dados fictícios em português e inglês. O ensaio local com rclone para antes da autorização externa. Ainda falta o teste com uma organização real.

Para abrir a biblioteca do SharePoint, o pedido separado usa [Files.Read.All](https://learn.microsoft.com/en-us/graph/permissions-reference#filesreadall), `User.Read` e `offline_access`. O ID informado vira o valor inicial da [pergunta sobre a unidade](https://github.com/rclone/rclone/blob/v1.76.1/backend/onedrive/onedrive.go#L673-L684) só no processo de criação. A leitura seguinte exige o mesmo ID gravado sem a variável de ambiente. A consulta ao [Microsoft Graph](https://learn.microsoft.com/en-us/graph/api/drive-get) precisa confirmar o ID e o [tipo documentLibrary](https://learn.microsoft.com/en-us/graph/api/resources/drive). Nome e endereço dão contexto à confirmação. Uma renomeação da mesma biblioteca é aceita. A troca de biblioteca exige outra conexão.

O teste do rclone real para antes do consentimento. Verifica ainda as duas perguntas locais de seleção com dados sintéticos em um diretório descartável. O restante do fluxo usa configuração criptografada, respostas simuladas e uma janela de teste em dois tamanhos e dois idiomas. O ensaio cobre rejeição de escopos adicionais, mudança de unidade, recusa do administrador, cancelamento e renovação malsucedida. Ainda é necessário verificar o consentimento real no Microsoft 365 e uma organização com restrições.

A configuração começa vazia e recebe [criptografia do rclone](https://rclone.org/commands/rclone_config_encryption_set/) antes do login. O [comando de senha](https://rclone.org/docs/#password-command-spaceseplist) recebe a chave por um canal privado de entrada. A consulta de identidade lê apenas a configuração isolada na memória. Não herda cookies, não aceita redirecionamentos e limita a resposta a 32 KiB. O rclone pode renovar a autorização e substituir o arquivo. O Mountly só assume a nova versão após abrir com a mesma chave e verificar se o arquivo permaneceu estável.

Para testar a remoção de uma conta após a renovação, o laboratório substitui o arquivo criptografado por gravação atômica e retém a verificação no rclone enquanto o ator principal executa outra operação. O fluxo deve preservar o novo login. O teste com um remoto local real também cobre uma chave diferente, um arquivo com os mesmos bytes trocado durante a consulta, links e ausência do executável. A conferência usa apenas `listremotes --json` no arquivo da conta. Não há acesso à nuvem.

## Renomeações em lote no S3

Use o MinIO descartável ou o laboratório Docker com RustFS. Os comandos criam chaves de teste em um prefixo aleatório. A segunda execução Swift consulta os recibos em outro processo. No Docker, um cliente Alpine altera a origem ou o destino e o SDK confere as versões.

```sh
swift test --filter 's3BatchRename|s3RenameApproval|s3Removal'
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_RENAMES=1 .build-fixtures/bin/python scripts/fixtures.py
.build-fixtures/bin/python scripts/s3_renames.py
swift test --scratch-path .build/tsan-rc --sanitize=thread --filter 's3BatchRename|s3RenameApproval'
MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_S3_RENAMES=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
for lang in pt-BR en; do
  MOUNTLY_S3_RENAME_UI="$lang" MOUNTLY_S3_RENAMES=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
done
```

Os 28 casos incluem bucket sem versão ou com versionamento suspenso, negação de acesso ao histórico, alterações de tags, outra publicação com os mesmos bytes e ETag, interrupção da sessão, encerramento do processo nos dois lados da exclusão e recuperação após perda da resposta. A prova de uma cópia concluída exige três leituras da origem, incluindo a prévia, e duas do destino. Uma mutação não pode ser repetida.

No fluxo montado, o serviço retém a primeira resposta de exclusão até o Finder conseguir ler outro arquivo. O teste interrompe a segunda resposta, abre o histórico e aceita uma nova prévia para o terceiro item. Confira as três criações condicionais e os três marcadores de exclusão. Para executar com serviços que cobram por tráfego, considere também o acesso às tags da versão histórica.

## Duplicações entre pastas

Com o ambiente de testes ativo, execute os cenários de cópia com destino no mesmo volume. A primeira bateria usa WebDAV local, a segunda usa MinIO e a terceira repete com um cliente Alpine independente para WebDAV e RustFS.

```sh
swift test --filter 'batchDirectories|batchDestinationLab|s3Continuation'
python scripts/batch_destinations.py
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_DESTINATIONS=1 python scripts/fixtures.py
python scripts/batch_destinations.py --docker
```

O [cliente Swift](../Tests/MountCoreTests/BatchDestinationLab.swift) cobre pasta irmã com espaço, `+` e `#`, nomes preservados, prefixo, raiz, destino ocupado, marcador de edição, pasta ausente, sessão antiga e cancelamento. O [servidor de teste](../scripts/batch_destinations.py) introduz uma alteração depois da revisão e outra durante a publicação, oculta a resposta de uma cópia aceita e acrescenta uma pasta com grafia equivalente. Outra execução confere o histórico e aprova as duas continuações. Confira os bytes e os nomes dos 69 objetos, os 19 pedidos condicionais e a ausência de envios multipartes abertos.

Use `MOUNTLY_BATCH_FOLDER_UI=1` junto das opções de interface de [WebDAV](#duplicações-em-lote-no-webdav) e [S3](#duplicações-em-lote-no-s3). O teste fornece ao seletor uma URL do volume de rede montado e verifica cancelamento, raiz, seleção da própria pasta e recusa de arquivos e de outra unidade. No S3, execute nos dois idiomas para verificar as chaves em Unicode composto e decomposto. A leitura vizinha deve terminar antes de liberar a primeira publicação e a retomada deve manter o destino escolhido.

O teste de caminhos conta cada consulta em uma travessia. Ao copiar de `Fotos/2026` para `Fotos/2027`, a raiz, `Fotos` e as duas pastas são consultadas uma vez por conferência. Uma alteração exige novas leituras.

## Duplicações em lote no WebDAV

Após `swift test`, use o servidor WsgiDAV descartável. O teste compara o conjunto dos nomes e cada conteúdo diretamente na pasta do servidor. Um segundo processo Swift abre o histórico, consulta a operação incerta e continua apenas a linha ainda sem tentativa.

```sh
.build-fixtures/bin/python scripts/dav_duplicate_lab.py --skip-build
.build-fixtures/bin/python scripts/dav_duplicate_lab.py --skip-build --docker
.build-fixtures/bin/python scripts/dav_duplicate_lab.py --tsan
.build-fixtures/bin/python scripts/dav_rename_lab.py --ui pt-BR --duplicate
.build-fixtures/bin/python scripts/dav_rename_lab.py --ui en --duplicate
```

O modo Docker usa um segundo cliente no Alpine para escrever depois da última consulta do Mac. O cliente relê e confere os próprios bytes. Os 13 cenários incluem destino ocupado, origem alterada antes e depois da criação, arquivo vazio, bloqueio, cancelamento, resposta perdida, status ambíguo e conteúdo divergente. O teste confere as condições de cada COPY e conta as solicitações por nome, inclusive depois de reabrir o histórico.

O teste de interface monta um volume com 70 arquivos. Mantém a primeira resposta pendente até que o Mac liste a pasta montada e leia outro arquivo de 128 KiB. O servidor confirma a criação da segunda cópia no seu próprio armazenamento e envia uma falha ao cliente. A consulta mantém essa linha em **Conferir**. O teste exige uma nova aprovação para o terceiro arquivo, verifica os 70 originais e as três cópias e encerra a montagem.

## Duplicações em lote no S3

O [teste](../scripts/s3_duplicates.py) cria um prefixo aleatório em um bucket descartável. O Mac revisa três arquivos, inclusive um vazio. O intermediário exige versão exata para cada leitura, origem condicionada para a cópia de partes e criação exclusiva na publicação. Recusa exclusões de objetos e pedidos de mutação repetidos. Os testes não usam configurações de serviços pessoais.

```sh
swift test --filter 's3Duplicate|davRename'
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_S3_DUPLICATES=1 .build-fixtures/bin/python scripts/fixtures.py
.build-fixtures/bin/python scripts/s3_duplicates.py
```

A segunda execução usa o RustFS e um cliente Linux independente no [Docker](#clientes-linux-no-docker). Confira o inventário inteiro e os metadados com o SDK. No controle, espere uma leitura de prévia, uma imediatamente antes da cópia e outra depois, além de uma leitura por destino. A conferência final verifica uma vez cada pasta do caminho e confere os dois nomes juntos na última listagem. Para três arquivos em uma subpasta, o controle exige 23 listagens em todo o fluxo. A leitura de um objeto vazio exige uma resposta vazia e a ETag solicitada.

| Cenário | Resultado esperado |
|---|---|
| Conteúdo alterado na segunda leitura ou sessão antiga | Nenhuma publicação |
| Cancelamento ou troca de sessão depois do primeiro arquivo | Uma cópia e duas linhas sem tentativa |
| Corpo inesperado em arquivo vazio | Duas cópias e nenhuma gravação para a terceira linha |
| Destino criado por outro cliente durante o último POST | Versão do outro cliente intacta |
| Resposta perdida ou leitura do destino adulterada | Sem confirmação, original mantido, nova consulta compara as duas cópias |
| Outra pasta com grafia equivalente aparece durante a última publicação | Duas confirmações e uma cópia para conferir, sem nova tentativa ao reabrir |
| Origem alterada após a criação da cópia | Nova versão mantida, observação inconclusiva |
| Encerramento depois da verificação, antes do registro final | Registro reaberto em outro processo, sem repetir a criação |

No ensaio de pastas equivalentes, o segundo cliente grava em `ＡＬＩＡＳ/other` durante a última publicação em `alias/`. O SDK precisa encontrar as duas grafias exatas. Com o MinIO local em APFS sem distinção de maiúsculas, trocar apenas a caixa das letras reuniu as duas chaves sob um só prefixo. O ensaio usa letras largas para garantir duas pastas distintas no servidor.

Em outra execução, defina `MOUNTLY_DUPLICATE_UI=pt-BR` ou `en` junto das duas variáveis do MinIO. O app monta um volume de rede, mostra a seleção, recebe duas confirmações para a mesma prévia e perde a resposta do segundo arquivo. O segundo comando de confirmação deve ser ignorado. Após reabrir o histórico, a conferência usa somente leitura. A retomada parte da raiz e deve abrir apenas a terceira linha na subpasta certa. Uma nova aprovação cria a última cópia. O atalho da continuação abre o resultado sem acessar a rede. O processo ejeta o volume ao sair.

A etapa de retomada usa processos novos para conferir o histórico, gerar uma nova prévia e validar o vínculo entre as tentativas. O intermediário recusa até leituras de conteúdo dos itens anteriores. Uma falha de confirmação no segundo arquivo deve permitir copiar apenas o terceiro. Uma troca de versão, alteração nos bytes sem mudar a ETag ou nome ocupado na última linha deve bloquear a seleção inteira. A remoção de um registro de intenção após a revisão deve impedir a escrita. Ao final, cada servidor deve conter exatamente 67 objetos.

Os [testes locais](../Tests/MountCoreTests/S3ContinuationTests.swift) reproduzem o formato da compilação 213. Confira a disputa entre dois leitores do mesmo registro, a rejeição de uma grafia Unicode diferente e a perda parcial e integral do último registro.

## Custo da prévia de nomes

O [ensaio local](../Tests/MountCoreTests/BatchNameScale.swift) recebe nomes em ordem alternada e confere uma prévia com 256 itens. O tempo para obter a listagem na rede fica fora da medição. A primeira pasta usa nomes ASCII. Na segunda, um quinto dos nomes tem acentos e a última entrada acrescenta um diretório que colide com o primeiro nome após a normalização. Os dois devem ficar fora da seleção.

```sh
MOUNTLY_BATCH_NAMES_COUNT=100000 swift test -c release -Xswiftc -DMOUNTLY_BENCH \
  --scratch-path .build/stream-load --filter batchNameSelectionCost
```

Use as medianas das três execuções de cada conjunto. O campo `index_us` mede a CPU para verificar, selecionar e ordenar os nomes. O campo `check_us` inclui a prévia e a nova conferência dos nomes. A memória física é a do processo inteiro com as entradas e a seleção em memória. O pico de RSS é acumulado desde o início do processo. A bateria comum também verifica nomes reservados, caracteres de controle, formas Unicode equivalentes e cancelamento antes de abrir e durante a validação.

## Cancelamento durante um lote

Execute `swift test --filter cancelSilentBatchReads` para compilar e depois `.build-fixtures/bin/python scripts/batch_cancel.py` para iniciar o servidor descartável e o teste com as variáveis necessárias. O servidor segura a resposta de uma listagem, de um arquivo com conteúdo ou de um objeto vazio. Cada caso roda no WebDAV e no S3, na fila compartilhada e na conexão independente. O cliente deve sair por cancelamento, liberar a espera e ler outro arquivo enquanto o servidor ainda retém a primeira resposta.

Os [testes de duplicação](#duplicações-em-lote-no-s3) também suspendem a resposta durante o envio. A primeira consulta de etiquetas pode ser interrompida antes de abrir o multipart. Na segunda, é preciso encerrar o envio já aberto. Uma vez enviado o pedido de publicação, o cliente deve aguardar a resposta. Se cancelar ao ler o destino, a cópia continua no servidor para conferência.

Os testes de interface de duplicação S3 e WebDAV e de renomeação WebDAV usam [uma barreira local](../scripts/batch_foreground.py). O servidor só libera a resposta do primeiro pedido de publicação depois de o aplicativo listar a pasta montada e ler um arquivo vizinho. O intermediário precisa observar o pedido real de leitura antes da liberação. Confira o tempo em `PASS foreground mounted read`. Nos 1.250 ms posteriores à interrupção, o total de requisições deve continuar constante. O ensaio usa uma conexão auxiliar. Na fila compartilhada com limite de banda, o teste de cancelamento acima verifica a leitura seguinte depois de cancelar a anterior.

O ensaio também consulta `.VolumeIcon.icns` pelo ponto de montagem 350 ms depois da interrupção. O teste de protocolo em `NativeRootProbe.swift` força o pedido mesmo quando o kernel já respondeu localmente. Depois de um lote em uma subpasta, a ponte só reaproveita a ausência de seis nomes de metadados em uma listagem completa da raiz. A resposta local exige `PROPFIND` do cliente nativo, profundidade zero e nenhuma condição. A validade original não se estende a cada consulta. O teste confirma a expiração, o esvaziamento das listas, a atualização, uma mudança na raiz, uma nova sessão, um pedido condicional e a leitura do conteúdo quando o ícone aparece no servidor. Execute `python scripts/fixtures.py` com o ambiente de testes ativo.

## Renomeações WebDAV em lote

Os testes usam uma pasta temporária e um WsgiDAV de loopback. A camada HTTP apresenta ETags entre aspas, semelhante a um servidor com validador forte. O ensaio de interface monta um volume de rede de teste em cada idioma.

```sh
swift test --filter 'davRename'
.build-fixtures/bin/python scripts/dav_rename_lab.py --skip-build
.build-fixtures/bin/python scripts/dav_rename_lab.py --skip-build --peers
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 .build-fixtures/bin/python scripts/dav_rename_lab.py --thread
.build-fixtures/bin/python scripts/dav_rename_lab.py --ui pt-BR
.build-fixtures/bin/python scripts/dav_rename_lab.py --ui en
```

O servidor independente verifica o método, os cabeçalhos, os destinos e os arquivos que ficaram no servidor. Durante uma leitura e um MOVE, aguarda uma listagem de outra pasta. O caso com limite de banda funciona em série. O laboratório cobre também nomes equivalentes, arquivo supostamente vazio, conteúdo diferente com a mesma versão, troca de pasta, criação tardia do destino, trava de um segundo cliente e reuso da confirmação.

Dois cenários cortam o segundo GET no meio do arquivo, antes de qualquer MOVE. A versão de origem precisa permanecer intacta nos dois. O ensaio exige que o Mountly libere o espaço usado pelo trecho incompleto quando ele corresponde aos bytes recebidos e que o preserve se outro processo tiver escrito no temporário.

Em um lote, o servidor fecha a conexão depois de aplicar a segunda mudança. Em outro, só o processo de teste termina depois da resposta e antes da releitura. Um novo processo abre o histórico, confere o resultado e exporta o original com exclusividade. O ensaio exige que não haja outra renomeação. Em seguida substitui a cópia de teste e danifica os registros, inclusive removendo dois comprovantes completos.

Em outro lote interrompido na segunda linha, a abertura do histórico recusa um destino ocupado por uma variante de maiúsculas. A revisão de conteúdo recusa a troca dos bytes do terceiro arquivo mesmo quando o tamanho, a data e a ETag coincidem. Após restaurar os bytes de teste, somente esse terceiro arquivo pode seguir em uma nova prévia. Com `--peers`, dois processos independentes aprovam a mesma continuação e aguardam um sinal comum. O laboratório exige um único MOVE adicional, um único vínculo com o lote anterior e a exportação intacta da segunda linha depois de reabrir o histórico.

Para validar um serviço real, use uma pasta descartável com acesso por um cliente independente. Verifique se o serviço respeita a versão de origem e a proibição de substituir o destino no MOVE. Confira os dois nomes e os bytes externamente depois de cada interrupção.

## Login direto no Dropbox

O [procedimento para o usuário](../README.md#entrar-no-dropbox) descreve os três escopos de leitura. O laboratório usa HTTP em loopback com um provedor simulado, limitado à compilação de depuração. A versão de distribuição fixa os endereços HTTPS do Dropbox. Nenhum teste requer uma conta, uma App key real ou acesso ao navegador.

```sh
swift test --filter 'dropbox'
.build-fixtures/bin/python scripts/dropbox_lab.py
MOUNTLY_DROPBOX_MOUNTED=1 .build-fixtures/bin/python scripts/dropbox_lab.py
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 .build-fixtures/bin/python scripts/dropbox_lab.py --sanitize thread
MOUNTLY_CLOUD_LOGIN=1 scripts/smoke.sh pt-BR
MOUNTLY_CLOUD_LOGIN=1 scripts/smoke.sh en
```

O servidor valida o desafio PKCE com uma implementação independente. Testa escopos adicionais, código vencido, conta incorreta, cancelamento, expiração, revogação, falha de rede, respostas 401, 403 e 429 e recusa de redirecionamento. Oito leitores devem compartilhar uma renovação. Em uma leitura concorrente, o servidor aguarda uma segunda listagem antes de entregar o primeiro byte. Se o canal da cópia bloquear a navegação, o ensaio falha.

O teste de dados confere o intervalo e o cabeçalho de metadados antes do primeiro bloco. Cobre ausência, duplicação e mudança de revisão, tamanho, codificação e conteúdo. Confere as duas bordas de um bloco de 4 MiB com valores de referência calculados separadamente. Em uma cópia gerenciada, força uma pausa e confirma no servidor uma nova solicitação a partir do deslocamento correto. A retomada íntegra deve chegar ao destino. A troca de um byte sem mudar os metadados, a queda de conexão e a troca de sessão devem deixar só o arquivo vizinho original. Com a opção de montagem, o macOS também copia o arquivo para outro diretório local. Os testes de consentimento real, conta corporativa e expiração no provedor continuam em M10 e M161.

## Autorização de cópia no Google Drive

O acesso de escrita é independente de `drive.readonly` da montagem. A ação exige uma conexão de Meu Drive criada pelo login guiado, na raiz, sem biblioteca compartilhada. Usa um [cliente OAuth para computador](https://developers.google.com/identity/protocols/oauth2/native-app) escolhido pelo usuário. O código lê a seção `installed` de um JSON local de até 64 KiB. Os endereços de autorização, troca e consulta de conta são fixos. O arquivo, as respostas e o acesso não vão para o perfil.

A porta de retorno fica em `127.0.0.1` durante o consentimento, por até dez minutos. O cliente solicita somente [`drive.file`](https://developers.google.com/workspace/drive/api/guides/api-specific-auth), usa PKCE e confere o `permissionId` e o endereço de e-mail com a conta montada antes de liberar uma operação. Apenas o acesso temporário entra na memória da operação. O Mountly ignora o campo de renovação que o Google pode devolver. O consentimento pode permanecer registrado no Google.

```sh
swift test --filter googleDrive
swift test --scratch-path .build/tsan-rc --sanitize=thread --filter googleDrive
```

Os testes simulam o navegador com requisições HTTP reais na interface de loopback e usam respostas locais de identidade e consentimento. Cobrem duas respostas simultâneas, interrupção, recusa, tempo limite, troca de conta, permissão ampla e disputa pela mesma autorização. O teste não abre o navegador do usuário nem solicita acesso a contas reais.

## Cópia por ID em Meu Drive

O cliente pede [um identificador único](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/generateIds) para um arquivo binário. Usa esse ID em uma [criação nova](https://developers.google.com/workspace/drive/api/guides/create-file), sem informar uma pasta. O destino padrão é a raiz de Meu Drive. O Google Drive [aceita nomes repetidos](https://developers.google.com/workspace/drive/api/reference/rest/v3/files). O Mountly usa o ID para consultar e reler o arquivo e não altera outros itens de mesmo nome.

A sessão de [envio em partes](https://developers.google.com/workspace/drive/api/guides/manage-uploads) recebe blocos de 5 ou 10 MiB, exceto o último. Cada resposta intermediária precisa confirmar exatamente todos os bytes anteriores, com um único `Range` e sem redirecionamento. O endereço temporário precisa corresponder à rota de criação do Google, não recebe a autorização da conta e não é armazenado. Se a conexão cair, a gravação não é repetida.

A confirmação exige o mesmo ID, nome, proprietário, pasta, tamanho, versão e revisão nas duas consultas em torno da releitura. O cliente compara o SHA-256 com o do arquivo local, inclusive quando o serviço não informa um checksum. Uma resposta final perdida pode resultar em conteúdo correspondente sem confirmação da criação. O código 404 também pode indicar perda de acesso. O Mountly não conclui que o arquivo foi removido.

```sh
swift test --filter googleDrive
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --skip-build
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --skip-build --docker
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --skip-build --mib 64 --connection-ms 10
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --skip-build --mib 1024
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --tsan
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --gui pt-BR
.build-fixtures/bin/python scripts/google_drive_copy_lab.py --gui en
```

Com `--docker`, outro processo no Alpine reserva um ID, publica um arquivo homônimo enquanto o Mac aguarda a resposta final e relê a versão que gravou. Em outro cenário, altera o ID já publicado durante a conferência do Mac. As credenciais, a API e os arquivos são de teste. A execução sem Docker também injeta trocas de revisão, deslocamentos incorretos, quedas, cancelamento e edições locais, inclusive entre partes. O ensaio por tamanho identifica cada bloco de 64 KiB pela posição e limita o uso de memória independentemente do tamanho total.

## Cópia na pasta do aplicativo no OneDrive

O laboratório usa uma conta fictícia. Testa o código Swift e o transporte real contra um serviço local que implementa o subconjunto esperado da API. A opção `--docker` executa um segundo escritor no Alpine, sem pastas do Mac compartilhadas.

```sh
swift test --filter oneDrive
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --skip-build
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --skip-build --docker
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --gui pt-BR
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --gui en
```

A opção `--gui` usa um retorno simulado no lugar do navegador e salva as telas em `.build/views/<idioma>/`. Ela verifica a revisão, o cancelamento, a troca de perfil, a autorização de uso único, a conferência sem envio e os resultados ambíguos. O aplicativo de teste não registra o endereço de retorno da instalação. Consulte o [passo a passo de uso](../README.md#enviar-uma-cópia-ao-onedrive) para os testes com registros próprios.

O fluxo separado usa [código de autorização com PKCE](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow), identificação da conta e [permissão delegada Files.ReadWrite.AppFolder](https://learn.microsoft.com/en-us/graph/permissions-reference#filesreadwriteappfolder), ainda em prévia. A conta precisa corresponder ao identificador e ao endereço da conexão. Apenas uma ação explícita inicia a consulta de [approot](https://learn.microsoft.com/en-us/graph/onedrive-sharepoint-appfolder), que pode criar a pasta em `Apps` na unidade já identificada. Um novo acesso exige nova autorização. Não há token de escrita no perfil.

O servidor precisa aceitar a [sessão de envio com conflito configurado para falhar](https://learn.microsoft.com/en-us/graph/api/driveitem-createuploadsession?view=graph-rest-1.0). A tabela de permissões gerais dessa operação lista `Files.ReadWrite`. Ainda falta confirmar a combinação com a permissão restrita em contas reais. Se houver recusa, o cliente encerra a operação sem pedir permissão mais ampla. O escopo do serviço permite outras alterações dentro da pasta, mas o fluxo do Mountly só oferece criação com nome livre e conferência de conteúdo.

O envio usa uma cópia privada local somente depois da revisão. O tamanho das partes varia de acordo com o tempo de resposta e o cliente só avança quando o servidor confirma o próximo deslocamento. O destino é conferido antes da sessão e antes do último PUT. A proteção contra um concorrente que chega durante o último pedido depende da condição aplicada pelo servidor. Para confirmar, o cliente exige criação com status 201, o mesmo identificador, a revisão, o nome e o tamanho, além de uma [segunda leitura do arquivo](https://learn.microsoft.com/en-us/graph/api/driveitem-get-content?view=graph-rest-1.0) com cálculo de SHA-256. A autorização da conta nunca segue para o endereço temporário de transferência. O servidor simulado verifica os cabeçalhos.

Se a confirmação se perder, o cliente pode reconhecer o conteúdo sem atribuir a criação ao Mac. Nenhum envio é repetido automaticamente. A aplicação não remove o arquivo nem apaga a sessão em caso de dúvida. As partes incompletas ficam sujeitas à expiração no serviço. O teste de cancelamento interrompe as quatro etapas com uma resposta retida, mede até o retorno ao chamador e confere a desconexão no servidor.

A conferência da tentativa na janela usa o identificador original da pasta. O laboratório exige que a nova autorização não consulte `special/approot`, não crie sessão de envio e não aceite outra seleção. Verifica mudança ou remoção da pasta, troca de cliente, alteração local com o mesmo tamanho, arquivo remoto diferente ou ausente e troca de revisão durante a leitura.

### Tamanho das partes e custo da conferência no OneDrive

```sh
swift test --filter oneDrive
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --skip-build --mib 64 --connection-ms 10
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --skip-build --mib 1024
```

Escolha de 1 a 1.024 MiB e deixe espaço para o arquivo e a cópia de trabalho. O laboratório gera blocos de 64 KiB marcados com a posição, confere cada intervalo e cada byte no recebimento e gera o conteúdo de novo na releitura. O cliente precisa conferir o SHA-256 e a revisão. O cronômetro inclui o consentimento simulado, a leitura local, o envio e a conferência. O parâmetro opcional `--connection-ms` acrescenta um atraso uma vez por conexão TCP. Não representa o tempo de uma rede real. `peak_growth` mede o aumento do máximo de memória residente do processo Swift durante a operação. `phys_delta` é a diferença entre as duas leituras de memória física, em bytes.

O Mountly limita o [reuso da conexão pelo libcurl](https://curl.se/libcurl/c/curl_multi_add_handle.html) aos pedidos GET no Microsoft Graph dentro de uma única cópia ou conferência. A autorização, a primeira consulta de `approot`, os pedidos de criação, as partes e a leitura do endereço temporário usam conexões separadas. Ao sair da operação, o cliente libera o canal de consultas. Os testes também cobrem respostas com `Connection: close`.

As [partes de envio](https://learn.microsoft.com/en-us/graph/api/driveitem-createuploadsession?view=graph-rest-1.0#best-practices) começam em 5 MiB. Depois de dois intervalos consecutivos aceitos a pelo menos 5 MiB/s, o próximo pode ter até 10 MiB. Um intervalo mais lento faz o tamanho voltar a 5 MiB. Antes de avançar, o cliente exige que o próximo byte solicitado pelo servidor seja exatamente o esperado. O último pedido pode ser menor e continua sujeito à conferência do nome antes da publicação.

## Duas contas do mesmo serviço

O [laboratório de cópias simultâneas](../scripts/cloud_copy_parallel.py) cria três contas de teste, cada uma com um endereço, uma conexão e uma autorização. O servidor local aceita o primeiro arquivo e segura a confirmação. O segundo, de 1 byte, precisa chegar antes dessa resposta. Com as duas respostas pendentes, o teste cancela a terceira operação na fila. O servidor confere que ela não iniciou a consulta do destino nem o envio. O segundo arquivo precisa terminar a releitura enquanto o primeiro continua à espera. Nenhum deles deve deixar uma tentativa incerta.

```sh
.build-fixtures/bin/python scripts/cloud_copy_parallel.py
.build-fixtures/bin/python scripts/cloud_copy_parallel.py --skip-build --mib 128 --pair --idle 8
.build-fixtures/bin/python scripts/cloud_copy_parallel.py --tsan --pair --mib 32
```

A opção `--pair` inicia dois envios grandes com conteúdos diferentes e mantém as duas respostas pendentes até o cancelamento da terceira operação. O servidor confere o conteúdo de cada envio. O cliente confere todos os bytes recebidos em seguida. Para ir até o tamanho máximo de cada serviço, use `--pair --service drive --mib 1024`, `--pair --service onedrive --mib 1024` ou `--pair --service dropbox --mib 150`.

A linha `CLOUD_PARALLEL` registra a variação do pico residente do processo Swift em bytes a partir da seleção dos arquivos. O tempo total começa no primeiro envio, após a autorização das três contas, e inclui a preparação das cópias privadas e a conferência. Divida a soma dos tamanhos enviados pelo tempo total para obter a vazão útil. Durante `--idle`, o servidor recusa tráfego adicional e o processo mede CPU em microssegundos. O resultado depende do Mac e da carga local.

### Ejeção durante uma cópia na nuvem

Os laboratórios de interface passam pelo mesmo observador de mudanças de montagem do app. Usam identificadores novos em diretórios temporários. Para o Dropbox, o teste chama também o tratamento de notificação de ejeção. A consulta à tabela de volumes precisa confirmar que o ponto está ausente. Os cenários de nuvem dispensam montar um disco real, abrir um navegador ou usar uma conta.

```sh
for lang in pt-BR en
do
    for provider in dropbox google_drive onedrive
    do
        python3 scripts/test_resources.py -- python3 "scripts/${provider}_copy_lab.py" --gui "$lang" || exit 1
    done
done
```

O primeiro caso abre duas janelas, tenta ejetar pelo app enquanto a seleção está ocupada, tenta começar uma operação durante a verificação de ejeção e retira a montagem antes de o trabalho agendado começar. Remontar no mesmo caminho e receber o evento da montagem anterior precisa preservar a nova janela e a seleção do outro volume.

No Dropbox, a primeira ejeção simulada entre a autorização e o envio deve descartar a permissão. Em outro caso, o servidor guarda os bytes e espera o fechamento do canal sem responder. O aplicativo deve preservar o aviso de incerteza, o documento original e um registro de conferência. O simulador exige um único envio e nenhuma leitura posterior pela janela antiga.

### Troca de sessão durante uma cópia

Os mesmos laboratórios de interface simulam a invalidação de sessão que o Mountly recebe ao suspender, acordar ou mudar de rede. A seleção local de uma janela deve prosseguir enquanto o trabalho de rede da outra é cancelado. A autorização anterior deve perder a validade antes de um novo envio. Para os três serviços há uma interrupção da conferência após o servidor aceitar o arquivo. O servidor exige um envio, mesmo depois de uma segunda invalidação. O Mac precisa preservar a referência e o original. O teste não coloca o computador em repouso físico.

## Interrupção depois do último trecho

Na compilação 229, o Google Drive e o OneDrive passaram a guardar uma referência de comparação antes do último pedido de envio. Os arquivos ficam em `~/Library/Application Support/Mountly/CloudChecks.noindex`, separados por conexão e tentativa. O registro contém o nome de destino, o tamanho, o SHA-256, a data, o ID do arquivo no Drive ou os dados da pasta de aplicativo no OneDrive, incluindo o servidor. A conta e o ID do cliente são vinculados por resumos locais. O registro não contém caminho de origem, conteúdo do documento, código de autorização, token, URL de envio ou JSON do cliente. O nome do arquivo pode ser privado.

O processo mantém um bloqueio até terminar. O registro precisa ser sincronizado, relido e validado antes do último pedido. Em um resultado incerto ou após encerrar o processo, uma nova autorização permite comparar o conteúdo. Um registro com o arquivo de controle substituído, uma soma incorreta ou uma identidade incompatível impede a consulta. A soma detecta corrupção acidental. Ela não autentica uma pessoa que pode escrever nessa pasta.

```sh
.build-fixtures/bin/python scripts/cloud_copy_restart.py --full-volume
MOUNTLY_LAB_FILESYSTEM=HFS+ .build-fixtures/bin/python scripts/cloud_copy_restart.py --skip-build --full-volume
```

O servidor aceita os bytes e suspende a resposta. Um processo Swift dedicado encerra com `_exit`. O teste muda o original local, relê a referência em dois processos novos e compara com conteúdo igual e diferente. Os contadores exigem uma única criação e um único envio final. Depois, altera um byte da referência e exige recusa sem tráfego. Uma pasta ocupada por outro arquivo impede o último envio e preserva esse arquivo. A opção `--full-volume` acrescenta uma imagem descartável de 48 MiB. O teste confere a identidade e a capacidade da imagem antes de provocar `ENOSPC`. A comparação usa serviços simulados no Mac. A [rodada com o segundo cliente no Linux](#cópia-por-id-em-meu-drive) cobre disputas em separado.

Desde a compilação 231, o mesmo ensaio inclui o Dropbox direto. A referência usa o resumo dos blocos de 4 MiB do Dropbox, inclusive o valor definido para um arquivo vazio. A vinculação à conta inclui a chave pública do aplicativo. O cliente recuperado só pode comparar, com o acesso de leitura do volume, a revisão encontrada no caminho original. Uma troca de revisão entre as duas consultas de metadados interrompe a comparação. No ensaio de reinício há um envio de 5 MiB mais 17 bytes e duas renovações com escopo de leitura. O servidor troca o conteúdo e a revisão entre os leitores. O arquivo original do Mac também é alterado antes da primeira leitura.

Na compilação 230, a janela [Tentativas anteriores](../README.md#conferir-uma-tentativa-depois-de-reiniciar) conta os registros sem abrir cada um. A lista lê apenas metadados locais, até cinco linhas por página. Os ensaios `scripts/google_drive_copy_lab.py --gui pt-BR` e `scripts/onedrive_copy_lab.py --gui pt-BR` reabrem a conexão com outro controlador de janela. Uma identificação de aplicativo incorreta deve falhar antes de abrir o navegador. A conferência usa os bytes preparados para o envio mesmo depois de editar a origem. Para verificar a remoção, o teste substitui o Lixo do usuário por uma pasta descartável. Use `--gui en` para cobrir o segundo idioma. A partir da compilação 233, `scripts/dropbox_copy_lab.py --gui pt-BR` e `--gui en` aplicam o mesmo teste ao Dropbox, sem abrir navegador. O servidor exige uma única autorização de escrita para o envio inicial e só leituras nas conferências.

## Envio de cópia ao Dropbox

O [envio explícito](../README.md#enviar-uma-cópia-ao-dropbox) usa uma autorização com [acesso temporário](https://dropbox.tech/developers/migrating-app-permissions-and-access-tokens). Os escopos de leitura da montagem permanecem separados. O fluxo de cópia verifica o identificador, a App key e o endereço confirmado, exige o escopo adicional `files.content.write`, rejeita uma autorização de renovação e aceita um só envio.

O laboratório também simula um intermediário que perde a resposta depois da publicação e devolve erros 401, 403 e 429 com corpo incompleto, codificação inesperada ou intervalo indevido. O teste exige um único envio, uma tentativa de consulta e a manutenção do registro se a consulta não concluir. Uma recusa válida antes da publicação preserva a semântica de conflito ou permissão da API.

O [contrato de upload](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L2800-L2812) limita a operação simples a 150 MiB. A seleção mantém um descritor, o SHA-256 e o [resumo de conteúdo do Dropbox](https://www.dropbox.com/developers/reference/content-hash). Após a aprovação, o app confere uma cópia privada com os mesmos bytes e exige ausência explícita do destino. A publicação usa [criação estrita](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L433-L460) com `mode=add`, `autorename=false` e `strict_conflict=true`. Os nomes seguem a [codificação de cabeçalhos JSON](https://www.dropbox.com/developers/reference/json-encoding).

Até 150 MiB, a requisição única inclui o [resumo do arquivo](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L2171-L2176). Acima desse tamanho e até 1 GiB, o app usa [sessões sequenciais](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L2813-L2830). Durante a seleção, guarda os resumos dos blocos de 4 MiB, no máximo 8 KiB por arquivo. A conferência do conjunto precisa reproduzir o resumo aprovado. Cada parte de até 16 MiB sai de um intervalo do mesmo arquivo privado, com o [resumo daquela parte](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L2180-L2191). O identificador da sessão fica apenas em memória.

O primeiro pedido inicia a sessão. Os seguintes indicam a posição exata e o último fecha o envio de dados. Nenhum desses pedidos inclui o nome de destino. Uma falha interrompe a sequência. O cliente confere a autorização, o arquivo local e a ausência do destino antes de preparar o registro. Só então envia a [confirmação da sessão](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L487-L496) sem corpo, numa conexão nova. O app não retoma uma sessão abandonada. O registro guarda a referência para uma conferência de leitura posterior, sem capacidade de repetir a escrita.

A resposta deve informar nome, caminho, identificador, revisão, tamanho e resumo válidos. O Mountly confere a revisão atual antes e depois de ler os bytes dessa revisão por streaming. Para um arquivo vazio, confere o tamanho e o resumo vazio. Se faltar a resposta de criação, uma leitura idêntica permite afirmar que há uma cópia igual, sem atribuir sua autoria. Um cancelamento durante essa verificação deixa a publicação sem confirmação.

```sh
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --docker
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --gui pt-BR
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --gui en
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --mib 4
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --mib 150 --skip-build
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --mib 151 --skip-build
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --mib 1024 --skip-build
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --sessions --docker --skip-build
.build-fixtures/bin/python scripts/cloud_copy_parallel.py --service dropbox --mib 1024 --pair --idle 5 --skip-build
.build-fixtures/bin/python scripts/cloud_copy_restart.py --skip-build
```

Sem `--docker`, o [servidor local](../scripts/dropbox_copy_lab.py) injeta alterações no instante da gravação. Com essa opção, o [cliente no Alpine](../scripts/dropbox_peer.py) publica bytes diferentes ou idênticos após a consulta de ausência do Mac e, no terceiro cenário, substitui uma revisão já publicada antes de a resposta se perder. Cada cliente usa apenas dados sintéticos. A simulação verifica contagens de operações, ausência de reenvio e os bytes preservados. A janela de teste intercepta a abertura do navegador. Um segundo clique não cria outra operação.

A opção `--sessions` testa falhas no início, nas partes, na confirmação e na releitura, incluindo a troca do original. Com Docker, o cliente Linux disputa o nome antes da última consulta e dentro do pedido de publicação. O ensaio de reinício encerra o processo após a criação de um arquivo de 151 MiB. Exige que outro processo confira o destino, reconheça a alteração de um byte e recuse um registro danificado sem emitir requisições.

A opção `--mib` usa um arquivo esparso com uma marca distinta por bloco para o envio em partes. Verifica o limite de tamanho antes de autorizar, recebe e devolve os dados em blocos e exige uma única publicação e uma leitura de conteúdo. `peak_growth` é o aumento do máximo de memória residente do processo Swift durante o teste. `phys_delta` compara o uso físico no início e no fim. O servidor e o processo de compilação ficam fora dessas medidas.

A partir da compilação 202, o mesmo laboratório abre outro processo Swift depois do envio e executa `dropboxCompareRelaunch` usando apenas as permissões de leitura. O teste mede as tentativas de envio nos dois processos. Inclui uma transferência cortada após 32 KiB, uma renovação por expiração, um nome ausente, dois arquivos de mesmo tamanho com conteúdo diferente, troca de identificador ou revisão, arquivo vazio, remoção, metadados inválidos e substituição da seleção local. Quando há divergência nos metadados, a conferência termina sem baixar o corpo. Em uma conexão direta o Mountly consulta o nome antes e depois da leitura por revisão. A janela usa o mesmo caminho após uma resposta incerta e permite repetir só a conferência.

### Subpastas do Dropbox

A compilação 248 usa a pasta inicial de uma conexão direta. O leitor resolve o caminho antes do consentimento. A confirmação no navegador, a consulta antes de publicar e a leitura de volta exigem a mesma pasta. A comparação usa os bytes do caminho, o [identificador da pasta](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L816-L823) e os [dados de compartilhamento](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L619-L632). A verificação rejeita uma grafia diferente, inclusive se o caminho configurado tiver outra capitalização ou composição Unicode. A pasta precisa existir. Na raiz não há consultas extras à pasta.

A [resposta técnica do Dropbox](https://community.dropbox.com/en/discussion/256136/sending-folder-ids-instead-of-folder-path-in-apis) mostra o envio de um filho pelo ID da pasta. Os parâmetros de [publicação simples](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L433-L460) e de [finalização da sessão](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L487-L491) compartilham esse formato. O Mountly endereça o filho por ID mais o nome nos dois casos e na consulta de metadados. Em caso de recusa, não recorre ao caminho textual nem cria a pasta. O download continua vinculado à revisão.

O servidor pode mover a pasta ou alterar os acessos entre a conferência e o envio. O ID protege contra uma pasta substituta no caminho antigo. Ele não congela o local nem a lista de pessoas autorizadas. O registro de recuperação permite repetir a leitura depois que o destino original voltar. A validação com contas reais e permissões de equipe continua pendente em [M240](BACKLOG.md#cofres-locais-e-acesso-à-nuvem).

O [laboratório local](../scripts/dropbox_folders.py) injeta mudanças antes, durante e depois da publicação. Com Docker, o [segundo cliente](../scripts/dropbox_folder_peer.py) move a pasta pelo ID, recria o caminho e envia um arquivo homônimo de conteúdo diferente. Dois processos novos conferem a recuperação antes e depois de restaurar a pasta. Os testes de interface cobrem a confirmação de pasta compartilhada e impedem o reaproveitamento do consentimento.

```sh
.build-fixtures/bin/python scripts/dropbox_folders.py --docker
.build-fixtures/bin/python scripts/dropbox_folders.py --tsan
.build-fixtures/bin/python scripts/dropbox_folders.py --gui pt-BR
.build-fixtures/bin/python scripts/dropbox_folders.py --gui en
```

### Cancelamento de uma chamada em espera

Os laboratórios do [Dropbox](../scripts/dropbox_copy_lab.py) e [OneDrive](../scripts/onedrive_copy_lab.py) seguram a resposta do primeiro login até o cliente encerrar a chamada. Uma conexão diferente deve conseguir concluir a autorização nesse intervalo. O Dropbox também verifica o cancelamento direto de um segundo login na fila da mesma conexão, sem transmitir o código.

No Dropbox, cada linha `DROPBOX_STOP` mostra a espera a partir do cancelamento e quantas referências locais surgiram. Antes do envio e nas duas formas de cancelar o login, o resultado esperado é zero. Na espera pela resposta final, pela confirmação dos metadados ou pelos bytes enviados, deve restar uma referência. O servidor confirma o encerramento da conexão e conta as chamadas de envio.

```sh
.build-fixtures/bin/python scripts/dropbox_copy_lab.py --tsan
.build-fixtures/bin/python scripts/onedrive_copy_lab.py --tsan --skip-build
```

## Editor de conexões e teste S3

Execute na raiz do repositório. Os servidores escutam apenas no endereço local e usam contas descartáveis. Os ensaios não montam volumes e não precisam de um serviço em nuvem.

```sh
swift test --filter 'destinationChange|pendingAdmission|s3Preset|s3Manual|s3Editor'
.build-fixtures/bin/python scripts/s3_connection.py --configuration release --count 100000 --delay-ms 20
MOUNTLY_EDITOR_SERVERS=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_EDITOR_SERVERS=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_EDITOR_SERVERS=1 MOUNTLY_S3_SERVER="$PWD/.build/tools/rclone" .build-fixtures/bin/python scripts/fixtures.py
for lang in pt-BR en; do
    MOUNTLY_CONNECTION_EDITOR=1 scripts/smoke.sh "$lang"
    MOUNTLY_PROFILE_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_LIMIT_TEST=1 scripts/smoke.sh "$lang"
done
```

O servidor de medição compara a consulta com `max-keys=1` e a listagem completa nas mesmas condições. Conta requisições, bytes de XML e páginas. O cliente mede tempo, CPU e crescimento do pico de memória do processo. A consulta curta ocorre primeiro. O pico da segunda operação mede o acréscimo sobre a marca anterior. Para repetir sem compilar, use `--skip-build` com a mesma configuração. A latência simulada vale para cada página. Os tempos dependem do Mac e do servidor.

O ensaio inclui prefixos com espaços, acentos e sinais, XML incompleto, resposta de outro bucket, redirecionamento, tamanho acima do limite de 64 KiB, cursor inconsistente, conexão interrompida e cancelamento durante uma espera. Depois de cancelar, o servidor verifica o fechamento do socket e uma segunda sessão do mesmo perfil continua lendo. Uma consulta parcial nunca alimenta o índice da pasta.

Com MinIO, o ensaio de configuração parte do modelo com uma porta local temporária e HTTP escolhido explicitamente. Antes de preencher as chaves do laboratório, verifica o descarte das credenciais do destino anterior. Confere um prefixo com dados, um vazio e a raiz. No painel, trocar de R2 para MinIO exige digitar o servidor. Uma porta inválida impede aplicar. Reabrir e aplicar o mesmo destino mantém o rascunho.

O laboratório de protocolos usa SFTP, FTP, WebDAV e FTPS explícito e implícito, além de S3 em Moto, MinIO ou rclone. O teste de interface usa o painel oculto de 335 e 368 pontos. Verifica o descarte de credenciais no formulário, a preservação do rascunho ao cancelar, a repetição rápida de consultas, uma resposta tardia, uma falha e o cancelamento ao fechar. O teste de perfis verifica bytes distintos no caminho, a sobrevivência de `writes.shadow` sem índice e uma publicação pendente. A preparação da release verifica no AppKit os nomes dos símbolos usados pelos controles e pela extensão do Finder.

Os servidores de teste HTTP e Moto usam portas dinâmicas em `127.0.0.1` e identificam o servidor pelo endereço numérico. A abertura da porta dispensa a consulta de nome reverso. O teste `.build-fixtures/bin/python scripts/test_loopback_server.py` bloqueia essa consulta dentro do teste, confirma o endereço e faz uma gravação condicional com leitura de volta no Moto. A política de resolução dos provedores no aplicativo permanece intacta.

Use `MOUNTLY_FIXTURE_TIMINGS=1` ao rodar `scripts/fixtures.py` para separar a abertura do servidor S3 da preparação do bucket e do tempo de operação. No GitHub Actions, a suíte comum tem até 60 minutos e a de interface até 90. Os limites individuais de cada cenário continuam valendo.

## Condições de versão no volume de rede

O [ensaio](../Tests/MountCoreTests/BridgeConditionsTests.swift) usa o servidor local do Mountly. Os testes do volume de demonstração exercitam os cabeçalhos sem depender de um serviço externo. Para os dois clientes, use MinIO e WebDAV descartáveis. A última etapa de cada um dos dois comandos finais também passa pelo cliente nativo do Mac.

```sh
swift test --filter 'networkVolume|entryIdentity|httpRanges|requestBoundaries|sharedEditRead'
MOUNTLY_BRIDGE_VERSION_TEST=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_WRITE_DISK_TEST=1 .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/dav_write_lab.py --neighbors 512
MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_TRASH_TEST=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
```

A primeira sessão lê um trecho do arquivo e guarda o identificador da versão. Com outro arquivo adicionado ao lado, a próxima consulta à mesma versão tem que conservar o índice de vizinhos. Quando a segunda sessão troca o arquivo por outro do mesmo tamanho, o conteúdo antigo fica incompatível com a retomada. Uma tentativa de criação exclusiva tem que parar antes de aceitar o corpo se o nome existir.

Para simular a corrida de gravação, o primeiro cliente envia apenas os cabeçalhos. Depois de receber `100 Continue`, o segundo cliente publica uma edição. Só então o primeiro envia os bytes. Verifique a recusa, o conteúdo remoto da segunda edição e a recuperação integral da primeira. O ensaio cobre também condições conflitantes, identificadores fracos, a consulta de versões antes de excluir e a recusa de uma exclusão sem conferência.

## Teste WebDAV e índice provisório

O laboratório usa HTTP em loopback e não monta discos. A permissão de escrita no perfil de teste força a verificação de que o cliente não a utiliza. O servidor exige exatamente um pedido de `resourcetype` para o caminho selecionado com `Depth: 0`. Confere os cabeçalhos e o XML. A medição de referência usa a listagem real com `Depth: 1`. O servidor exige o conjunto exato de propriedades da listagem e das consultas individuais de arquivo, com `resourcetype`, `getcontentlength`, `getlastmodified` e `getetag`. Os testes Swift combinam resultados 200, 403 e 404 em ordens diferentes e conferem que a falta de um ETag válido bloqueia a substituição.

```sh
swift test --filter 'davExplicitProperties|davCollection|davListing|completeWebDAVCatalog|pagedDAVDirectory|catalogDAVPointQuery'
.build-fixtures/bin/python scripts/dav_connection.py --configuration release --count 100000 --delay-ms 20
.build-fixtures/bin/python scripts/dav_connection.py --sanitize thread
```

O ensaio com 100 mil arquivos compara o tempo de parede, CPU e acréscimo no pico de memória residente. A consulta curta roda primeiro. O servidor prepara a resposta grande antes do cronômetro e conta os bytes de XML sem os cabeçalhos HTTP. Use `--skip-build` para repetir com a mesma configuração.

Há casos de arquivo no lugar da pasta, duas grafias Unicode, resposta destinada a outro servidor, propriedades duplicadas, falta de permissão, erro de status, resposta parcial, interrupção e cancelamento. Uma listagem comum volta a consultar o servidor na mesma sessão. Outro cenário instala um índice válido e tenta substituí-lo por 4.096 arquivos seguidos de uma resposta que descreve o diretório como arquivo. A consulta deve falhar, o item antigo continuar visível e os nomes provisórios ficarem de fora.

## Identidade SSH e troca do servidor com edição aberta

O laboratório do editor acima cria dois pares de chaves do servidor e uma chave de cliente OpenSSH protegida por frase. Ele confere a impressão digital calculada de forma independente no AsyncSSH, os logins por senha e por chave, a recusa de uma chave de servidor desconhecida ou alterada e os bytes e a data de modificação de `known_hosts`. Os caminhos pessoais do Mac ficam fora do ensaio.

Para testar a troca **durante uma gravação**, use o mesmo ambiente Python. O script cria dois servidores SFTP descartáveis no mesmo endereço de loopback em momentos distintos. Os arquivos dos dois têm o mesmo nome, tamanho e data, com bytes e chaves de servidor diferentes. O ensaio monta um disco local de edição, troca o servidor, força a tentativa de envio, ejeta, reabre offline e reconecta ao servidor original. Exige zero logins no substituto, os bytes da edição no disco e na pendência e ambos os originais intactos. A última linha de cada grupo precisa de uma sessão gráfica do macOS.

```sh
swift test --filter 'sshHostReview|sshDraft'
.build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/sftp_rotation.py --skip-build

MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_EDITOR_SERVERS=1 .build-fixtures/bin/python scripts/fixtures.py
swift test --scratch-path .build/tsan-rc --skip-build --sanitize=thread --filter 'sshHostReview|sshDraft'
.build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/sftp_rotation.py --sanitize thread --skip-build
```

## Onde ficam os arquivos da compilação

O script `scripts/build.sh` gera o aplicativo em `dist/.build.noindex/Mountly.app` para evitar um segundo resultado no Spotlight. O ZIP, o DMG e o arquivo de verificação continuam em `dist/`. Para uso diário, abra a cópia instalada por `scripts/install.sh` em `~/Applications/Mountly.app`.

Se uma compilação anterior ainda estiver em `dist/Mountly.app`, mova essa cópia para a pasta `dist/.build.noindex/` antes da primeira compilação nova. Preserve versões que queira guardar em outra pasta fora do índice.

## Testes locais

Os ensaios do app partem de `Sources/Mountly/Smoke.swift`. Cada caminho recebe a mesma lista de perfis de teste para poder ejetar os volumes mesmo após uma falha. Os testes de menu, revisão com servidores locais e edição ficam em `MenuSmoke.swift`, `ManagerSmoke.swift` e `EditSmoke.swift`. A demonstração e a medição de ociosidade ficam em `DemoSmoke.swift` e `BenchmarkSmoke.swift`. Só esses dois últimos caminhos e o ponto de entrada comum participam da compilação de medição com `-DMOUNTLY_BENCH`.

No M3 Max, ao recompilar uma alteração de código do app com `swift build --product Mountly --sanitize=thread -j 2`, o maior processo `swift-frontend` observado a cada 230 ms passou de 8.637.872 para 896.176 KiB de memória residente com a divisão da função principal. Essa amostragem exclui a soma de processos e o consumo do app. Para repetir, altere o corpo de um teste e use o mesmo diretório de compilação. Atualizar apenas a data do arquivo permite reutilizar o objeto anterior.

```sh
brew install curl
swift test
scripts/build.sh
scripts/smoke.sh
python3 -m venv .build-fixtures
.build-fixtures/bin/python -m pip install -r scripts/requirements.txt
MOUNTLY_MOUNT_TEST=1 MOUNTLY_QUICKLOOK_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
```

- O teste simples não exige rede nem montagem. A suíte de integração abre servidores efêmeros em loopback, usa dados de teste, gera as chaves temporárias e executa os clientes SFTP, FTP, FTPS explícito, FTPS implícito, WebDAV e S3. O certificado da fixture FTPS só é aceito pelo cliente em Debug para loopback.
- `MOUNTLY_LOCAL_TEST=1` acrescenta a montagem por imagem exFAT. O teste valida a classificação local, a proteção de escrita, a leitura de arquivos do servidor e a ejeção do dispositivo. Em escala, use `MOUNTLY_LOCAL_STREAM=1` para incluir a leitura sequencial de 128 MiB. No teste de repouso, omita `MOUNTLY_BENCH_LOCAL` para comparar com o modo de rede.
- A variável `MOUNTLY_MOUNT_TEST` habilita montagens reais pelo cliente WebDAV do sistema. Execute em uma sessão gráfica do macOS. Com MOUNTLY_QUICKLOOK_TEST, o qlmanage também gera uma miniatura do PDF de demonstração. A suíte desmonta os volumes ao terminar.
- O script de interface compila uma cópia de depuração com preferências isoladas, testa credenciais descartáveis nas Chaves, monta dois perfis de demonstração e confere edição, ejeção e a janela de ajustes. As renderizações das views ficam em `.build/views`. O teste não automatiza cliques na barra do sistema.
- `scripts/benchmark.sh 1800` usa uma compilação otimizada instrumentada para medir repouso de 1, 5 e 10 volumes sintéticos durante 30 minutos por cenário. Aguarde a conclusão para a ejeção automática. O primeiro argumento é o tempo de cada amostra em segundos.
- O Xcode pode abrir o pacote diretamente. Para conferir o comportamento de LSUIElement, use o bundle gerado com o script de build.

### Cache em outro volume

`.build-fixtures/bin/python scripts/cache_volume.py` cria duas imagens APFS locais de 128 MiB. Um processo Swift permanece ativo durante as ejeções. O primeiro disco recebe um bloco e um arquivo alheio ao cache. Depois de ejetá-lo, o script monta outro disco com o mesmo nome e caminho, copia a pasta e confere os bytes após uma tentativa de limpeza. Ao remontar o primeiro com outro número de dispositivo, o teste confere o reaproveitamento dos blocos, a reserva de espaço e a preservação do arquivo alheio. Não há ejeção forçada.

Com `MOUNTLY_EXPLORER=1` no laboratório de protocolos, a leitura em S3 e WebDAV com ETag forte busca 1 MiB na rede, usa o cache, volta à rede quando a pasta some ou é trocada e confirma zero bytes de download ao reencontrar o original. O teste de interface `MOUNTLY_CACHE_UI=1 scripts/smoke.sh pt-BR` usa preferências descartáveis, captura a revisão e verifica que o caminho não sai no backup. Para a outra localização, troque `pt-BR` por `en`.

### Chaves e blocos do cache de leitura

Execute `MOUNTLY_BLOCK_TRIAL=1 swift test -c release --filter measureBlockCache`. O ensaio usa uma pasta temporária e uma reserva de 128 MiB. Cada rodada mede a geração de 20 mil chaves e depois a gravação, a releitura conferida e a limpeza de lotes de 512 blocos de 4 KiB, 64 de 512 KiB e 16 de 4 MiB. Os tempos são em microssegundos por lote. A geração das chaves fica fora dos tempos de disco.

Para testar troca de arquivo, troca da pasta, reabertura, links e limpeza com uma leitura em trânsito, use `swift test --filter 'purgePreserves|cacheDoesNotFollow|cacheTicket|emptyCachePurge'`. O teste mantém os arquivos em uma pasta temporária e confere o conteúdo depois da limpeza.

Para comparar o custo no mesmo Mac, alterne a versão de referência e a nova, usando `--skip-build` após compilar cada uma. A medição não envolve rede. As leituras podem se beneficiar do cache de páginas do sistema.

## Validar uma candidata a lançamento

Use uma sessão gráfica de macOS 27, o ambiente Python acima, o histórico Git completo da 0.7.0 e dois executáveis locais, MinIO e rclone. A bateria monta e ejeta volumes descartáveis, grava arquivos de teste, usa as Chaves com identidades efêmeras e exige acesso ao Finder e ao Quick Look. Os servidores escutam apenas em loopback. Não rode a suíte em paralelo com outra cópia que utilize os mesmos artefatos de compilação.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_RCLONE="$PWD/.build/tools/rclone" \
  scripts/verify-release.sh
```

Para validar também os links temporários, acrescente `MOUNTLY_LINK_TEST=1` com a AWS CLI instalada. O MinIO usa conta e dados descartáveis. Os testes de escala e o repouso prolongado são separados da bateria principal.

| Comando | Cobertura |
|---|---|
| `scripts/capacity.sh` | [Imagem APFS de 48 MiB](#imagens-descartáveis-para-testes-de-capacidade). O diário e a preparação recusam gravações sem a reserva mínima. O SSD do usuário não é preenchido |
| `.build-fixtures/bin/python scripts/lifecycle.py` | Compila o código de `d33cda4` em uma pasta temporária. Migra uma edição e uma pendência, simula saída abrupta com volume ativo, reabre a sessão e usa a cópia preservada na versão anterior |
| `scripts/recovery.sh` | Reabre o diário de cada uma das cinco fases após a interrupção de outro processo |
| `MOUNTLY_BUCKET_COPY_TEST=1 .build-fixtures/bin/python scripts/fixtures.py` | Dois buckets em Moto. Defina `MOUNTLY_MINIO` para repetir com MinIO. Inclui interferência na última etapa e verificação independente por boto3. |
| `MOUNTLY_EDIT_SMOKE=1 MOUNTLY_DRAFT_HISTORY_TEST=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR` | Desliga o servidor, monta offline, grava duas versões, apaga o arquivo e compara as duas exportações. Exige zero requisições e nenhuma publicação. |
| `MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_SYNC_ONLY=1 .build-fixtures/bin/python scripts/fixtures.py` | Concilia duas montagens independentes de cada protocolo. O S3 usa Moto por padrão. Use `MOUNTLY_MINIO` ou `MOUNTLY_S3_SERVER` com o executável do rclone para os outros serviços |
| `MOUNTLY_MANAGER_TEST=1 MOUNTLY_LANG=en MOUNTLY_WRITE_DISK_TEST=1 .build-fixtures/bin/python scripts/fixtures.py` | Envio automático, reconexão, conflito e resolução pelo modelo do painel nas seis conexões de teste. O SFTP rejeita temporariamente a senha durante o ensaio. Também aceita `pt-BR` |
| `scripts/verify-release.sh` | Inclui os testes acima, montagem local e de rede, imagens, interface nos dois idiomas, instalação temporária sem abrir outra instância, comparação dos executáveis, verificação da assinatura, ZIP, DMG e SHA-256 |

A mensagem de falha do processo interrompido no ensaio de migração é esperada somente se o script confirmar a gravação da marca e a reabertura. O resultado final esperado é `PASS release checks`. Os testes de sessão emitem notificações dentro do processo e invalidam conexões. Não colocam o Mac para dormir nem alteram a rede do usuário.

O workflow macOS oferece a opção manual **gui** em um runner `xcode-27` com sessão gráfica, MinIO e rclone no PATH. Os eventos de push e pull request mantêm a bateria sem as montagens opcionais. O resultado documentado nesta versão é o da execução local.

### Conferência com o original

`swift test --filter reviewReference` verifica a leitura em blocos de até 1 MiB, cancelamento, substituição do original durante a leitura, limites, arquivos no próprio volume, links, listas em UTF-8, quebras CRLF, último registro sem quebra e caminhos com espaços e acentos. O leitor aceita dois espaços ou espaço e asterisco entre o SHA-256 e o nome. Caminhos absolutos, ambíguos, com barra invertida ou componentes de navegação são recusados. Um `./` inicial é permitido.

`MOUNTLY_WRITE_DISK_TEST=1 .build-fixtures/bin/python scripts/fixtures.py` monta os discos temporários, envia uma edição conferida, ejeta e reabre sem acesso ao servidor. Exige recusa de referências erradas e aceita conteúdo correto nas quatro modalidades. Depois altera o conteúdo mantendo tamanho, horário e identificador do arquivo e tenta publicar o material aprovado. Confere as pendências e exige zero requisições da conexão offline. `MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR` também passa pelo gerenciador do app. Repita com `en`.

### Início da conexão local

Execute `swift test --filter 'listenerStartup|imageConnectionsReuseReadsAndRetireOnEject'`. A espera termina assim que o serviço local recebe a porta. O teste cobre cancelamento antes e durante a abertura, interrupção pelo app, porta ausente, falha de rede e ausência de resposta. O prazo de dez segundos se aplica apenas à abertura da porta local. Depois disso o temporizador é descartado. Uma segunda tentativa de iniciar o mesmo serviço deve preservar a conexão que já atende o volume.

Para observar as corridas com o Thread Sanitizer, execute `swift test --sanitize=thread --filter listenerStartup`. O teste em memória combina cem vezes o encerramento, o cancelamento e o aviso de que a porta está pronta.

### Perda de resposta ao montar e ejetar

Em uma sessão gráfica, com MinIO e o ambiente de testes preparados, execute na raiz do projeto

```sh
MOUNTLY_MOUNT_OUTCOMES=1 python3 scripts/test_resources.py -- swift test \
  --filter 'mountHelperConfirmsLostReplies|mountDirectoryNever|mountCommandDistinguishes|mountUnconfirmed|mountInterrupted|mountReservation|diskAttachments'
MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_EDIT_OUTCOME=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" \
  .build-fixtures/bin/python scripts/fixtures.py
scripts/smoke.sh pt-BR
scripts/smoke.sh en
```

O teste `mountReservationKeepsThePrivatePathAfterDirectoryCreation` cria uma pasta de montagem em um caminho temporário real. Ele verifica que a criação não altera a identidade da reserva e que recusar o lançamento restaura o registro anterior sem tocar nas edições.

O primeiro comando usa discos de demonstração em exFAT e WebDAV. O teste simula a recusa de uma ferramenta antes de ela iniciar e descarta a resposta depois de uma montagem ou ejeção de verdade. Deve haver uma única execução de cada operação. A troca do identificador do volume precisa impedir a ejeção. Os ensaios com inventários incompletos e imagens ainda anexadas preservam os dados locais e o bloqueio da conexão.

O segundo comando perde a confirmação ao reabrir uma imagem com edições do S3. Confira a linha `PASS editing image recovered using original URL, shadow and device`. Os testes de interface antecipam a ejeção pelo Finder enquanto o app confere o mesmo disco e entregam um aviso antigo após a remontagem. A outra conexão deve continuar disponível.

Se a ferramenta falhar e o estado da imagem ficar incerto, confira o disco do Mountly no Utilitário de Disco. Mesmo sem pasta no Finder, a imagem ainda pode estar anexada. Depois de ejetar o disco correto, use **Conferir ejeção** no menu. O Mountly mantém a cópia local para revisão.

### Seleção de arquivos e remontagem

Execute `swift test --filter mountTableDistinguishes` para testar a leitura da tabela de volumes, o cancelamento e a recusa de caminhos inválidos. Em uma sessão gráfica, execute `scripts/smoke.sh pt-BR` e `scripts/smoke.sh en`. Os dois discos de demonstração pertencem ao próprio teste.

O teste usa painéis simulados para atrasar a resposta. Abre um em cada disco, repete a solicitação no primeiro, cancela e ejeta. Em seguida, remonta no mesmo caminho e entrega à mão o aviso da montagem anterior. Ambos os discos devem continuar acessíveis. Uma ejeção externa de verdade deve retirar apenas o disco ejetado.

Com uma leitura de metadados suspensa, o segundo disco deve responder e localizar outro arquivo. Uma troca de sessão ou uma remontagem invalida a seleção anterior. A tentativa de publicar um link de exemplo usa uma área de transferência privada e precisa preservar o conteúdo anterior. A simulação não gera um link da AWS.

### Recuperação da lista de conexões

Após gerar o app com `scripts/build.sh`, execute em uma sessão gráfica do Mac.

```sh
MOUNTLY_PROFILE_TEST=1 scripts/smoke.sh pt-BR
MOUNTLY_PROFILE_TEST=1 scripts/smoke.sh en
```

A recuperação simula um seletor de arquivo aberto enquanto o menu responde a outros comandos. O teste cancela a escolha, tenta iniciá-la duas vezes e troca a lista antes da resposta. A seguir, retém a leitura final dos perfis durante uma nova operação, um cancelamento, uma recarga e a troca do arquivo por outro com os mesmos bytes. As recusas precisam manter as preferências e o índice anterior, liberar a reserva e permitir nova restauração.

Para testar a cópia local sem abrir janelas, execute `swift test --filter 'exportedConnectionList|connectionRestoreRequires|connectionOriginalRequires|connectionExportCancellation'`. Os casos incluem pasta substituída, links, alteração no último byte, cópia vazia e permissões abertas antes da primeira escrita.

O teste também atrasa a leitura de uma conexão, abre outra consulta e inicia uma montagem concorrente pelo app Atalhos. A janela de edição atrasada deve perder a validade. O próprio teste cancela a montagem. Confira `PASS held editor, competing mount, shortcut cancellation and no disk`. Em seguida outra instância modifica o destino. Tanto a leitura quanto a exportação iniciadas com a revisão anterior precisam falhar.

Execute ainda `MOUNTLY_BACKUP_TEST=1 scripts/smoke.sh pt-BR` para testar restauração e favoritos e `swift test --filter 'portableSettings|cancelledSettingsExport'` para portabilidade, cancelamento e recusa de sobrescrita.

O ensaio usa perfis de demonstração, preferências descartáveis e uma pasta temporária por processo. Ele encerra o gravador com `_exit(77)` após registrar a intenção, após alterar o perfil e após atualizar as preferências. O processo principal verifica que o bloqueio foi liberado e confere o resultado depois de restaurar e reabrir a lista. A simulação usa uma gravação local no lugar de uma operação real nas Chaves. A passagem normal de credenciais pelas Chaves é coberta pelo teste de interface padrão com uma conta temporária.

Também são verificadas listas antigas, inválidas, com campos futuros ou identificadores repetidos, exclusão ou criação interrompida, alteração da cópia antes de confirmar, duas instâncias e uma mudança de destino sem mudança de nome. As capturas `profile-recovery.png` e `profile-protected.png` ficam em `.build/views/<idioma>`. A suíte Swift testa os limites de tamanho, as permissões, os vínculos entre arquivos e a soma de verificação.

O teste também suspende uma consulta à conta de demonstração. Outra instância precisa conseguir ler e gravar enquanto a primeira aguarda. A resposta anterior deve ser recusada se o destino mudar. A consulta cancelada não pode atualizar o perfil.

### Regras de montagem no menu

`MOUNTLY_RULE_CAPTIONS=1 scripts/smoke.sh pt-BR` verifica as mensagens do painel sem montar discos. Simula rotas incompatíveis e ambíguas, verifica que o nome da rede fica fora dos textos e confere a liberação dos observadores. Os exemplos de mensagens sobre permissão usam dados simulados.

`MOUNTLY_RULES_TEST=1 scripts/smoke.sh pt-BR` simula as condições de rede e monta discos reais de demonstração. A primeira consulta de um perfil é adiada até o usuário montar e ejetar. O teste confirma que a resposta não desfaz a ejeção, que a regra volta a montar após sair da rede e retornar e que a saída da VPN mantém o disco aberto. Troque `pt-BR` por `en` para verificar o inglês.

### FTPS explícito e implícito

Execute `MOUNTLY_FTPS_CHECK=1 MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_LOCAL_TEST=1 MOUNTLY_MOUNT_TEST=1 MOUNTLY_EXPLORER=1 .build-fixtures/bin/python scripts/fixtures.py` em uma sessão gráfica. O laboratório usa servidores separados em loopback. Ambos exigem TLS para o controle e para a transferência de dados. No modo implícito, o servidor só envia a saudação depois da negociação TLS. O certificado temporário é específico para 127.0.0.1. Um processo separado tenta listar os dois servidores sem a autoridade de teste. O controlador exige uma tentativa de TLS por servidor e nenhuma tentativa de login nesse processo.

O cliente usa os [dois modos FTPS da libcurl](https://everything.curl.dev/ftp/ftps.html), com a opção [CURLUSESSL_ALL](https://curl.se/libcurl/c/CURLOPT_USE_SSL.html). O endereço de FTP explícito conserva a porta 21 e o comando de negociação. No modo implícito, o esquema é `ftps://` e a porta padrão é 990. Os testes verificam ainda as portas alternativas, caminhos absolutos, importação em leitura e recusa de reenvio depois de trocar o modo mantendo o mesmo servidor e a mesma porta.

### Compartilhamentos nativos

Em uma sessão gráfica do Mac, use as dependências dos testes locais. O servidor [rclone serve nfs](https://rclone.org/commands/rclone_serve_nfs/) usa portas distintas para montar e ler o volume no ensaio. Para SMB, o executável opcional é o [portable-smb-server 0.4.2](https://github.com/fiddyschmitt/portable-smb-server/tree/107bb541fbb1c5e848c1b4ebb28f22117c17d523), compilado separadamente com Go. Ambos servem apenas dados temporários em `127.0.0.1`. Nenhum servidor acompanha o app.

```sh
MOUNTLY_RCLONE="$(command -v rclone)" .build-fixtures/bin/python scripts/native_shares.py --kind nfs
MOUNTLY_SMB_SERVER="$(command -v portable-smb-server)" .build-fixtures/bin/python scripts/native_shares.py --kind smb --drop-kib 3072
```

O parâmetro `--drop-kib` aceita 64 a 8.000. O teste interrompe uma conexão com o servidor temporário durante a escrita, aceita reconexões depois de 1,25 s e observa a resposta à sincronização. Não reenvia o arquivo em caso de resposta incerta. Compara os dados após remontar em leitura e novamente no servidor. Uma resposta de sucesso com conteúdo diferente falha no teste, assim como uma resposta incerta sem confirmação independente. A verificação completa inclui NFS e executa também SMB se o servidor estiver em `.build/tools/portable-smb-server` ou for indicado pela variável `MOUNTLY_SMB_SERVER`.

Em seguida, o laboratório abre outra montagem somente para leitura e compara o conteúdo com uma referência local. Verifica uma diferença de um byte sem alteração do tamanho, uma troca de arquivo, uma referência simbólica e o cancelamento. O processo de teste seguinte encerra com código 74 enquanto mantém uma montagem de conferência. O aviso de falha desse processo é esperado. O controlador exige o marcador criado antes da saída e exatamente uma montagem temporária. Um novo processo verifica registros danificados, uma identidade divergente e a limpeza com o registro íntegro. O controlador confere a tabela de montagens e relê os arquivos no servidor.

#### Servidor nativo em um contêiner

Com o Docker Desktop em execução, acrescente `--docker` para deixar o Mac montar o volume de um servidor Linux. Os dois comandos usam dados temporários no contêiner, sem montar pastas do usuário nem exigir privilégios de administrador.

```sh
.build-fixtures/bin/python scripts/native_shares.py --kind nfs --docker --drop-kib 256
.build-fixtures/bin/python scripts/native_shares.py --kind smb --docker --drop-kib 3072
```

O NFSv3 usa o rclone do Alpine. O SMB de convidado usa o [portable-smb-server 0.4.2](https://github.com/fiddyschmitt/portable-smb-server/releases/tag/v0.4.2) com SHA-256 fixado por arquitetura no [arquivo de construção](../scripts/docker/Native.Dockerfile). O cliente do macOS acessa uma porta em `127.0.0.1`. Após o corte, um processo Linux lê os bytes diretamente no servidor. A conferência independe do cache do Mac e do resultado de `fsync`. Uma nova montagem confere o resultado em modo de leitura. Faça os ensaios de SMB autenticado, NFSv4 e reconexão ao NAS separadamente.

### Bloqueios WebDAV do servidor

```sh
swift test --filter davLock
.build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/dav_lock_lab.py
```

O segundo comando monta um disco editável e usa dois clientes contra o mesmo WsgiDAV. O cliente externo cria uma trava antes da primeira consulta e outra após o envio temporário, antes de substituir o original. O servidor precisa observar a recusa HTTP 423 no segundo caso. O ensaio também cobre propriedade sem suporte, ausência de resposta para a propriedade, acesso negado, método recusado e resposta para o endereço errado. Confere os bytes dos originais, das edições locais e dos registros de recuperação. Nenhum pedido do Mountly deve assumir ou liberar uma trava. O mesmo ensaio usa o servidor local do volume de rede para tentar mover, excluir e substituir o arquivo bloqueado. As três respostas devem ser HTTP 423 e o diário precisa conservar todos os bytes recebidos.

A consulta solicita [DAV:lockdiscovery](https://www.rfc-editor.org/rfc/rfc4918.html#section-15.8) apenas para o arquivo exato, com profundidade zero e resposta limitada a 64 KiB. A listagem normal de pastas mantém os campos anteriores. O leitor não guarda proprietário nem token. A consulta individual da cópia após mover o original continua separada.

### Identificador repetido no WebDAV

Execute `.build-fixtures/bin/python scripts/dav_write_lab.py --neighbors 512` em uma sessão gráfica. O teste conta os bytes dos pedidos e das respostas XML por etapa e confere se os 512 arquivos vizinhos continuam vazios e com o mesmo nome. Repita com `--large` para usar 12 MiB mais 131 bytes no lugar de 4 MiB menos 127 bytes. O laboratório monta um disco de edição e um volume de rede descartáveis. Um segundo escritor altera um byte preservando tamanho, data, inode e ETag. O teste confere o diário e os bytes no servidor, inclusive se o destino mudar de novo após a revisão ou durante o recebimento pelo cliente WebDAV nativo. Registra as requisições e os bytes efetivamente devolvidos. Cada GET durante a publicação leva 80 ms adicionais. Uma substituição normal lê cinco vezes o conteúdo, na ordem do temporário, do original, da cópia anterior, do temporário novamente e do resultado final. Uma alteração silenciosa do original deve impedir o primeiro MOVE.

Para testar a consulta da cópia anterior sem montagem, execute `.build-fixtures/bin/python scripts/dav_backup_lab.py`. O WsgiDAV local trabalha em uma pasta com espaços e um sinal de porcentagem. O ensaio registra a resposta de cada consulta individual, rejeita falhas internas do simulador e confere o diário e os arquivos após a operação. Entre os casos estão 403, 404, 405, 412, 500, 501, XML incompleto, duplicado ou para outro caminho, resposta parcial ou acima de 64 KiB, outro cliente ocupando o nome e alteração no temporário ou na cópia anterior.

### Concorrência e falhas de transporte

Use `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --skip-build` após compilar os testes para reproduzir pressão no executor de tarefas. Os produtores de bytes simulam chamadas síncronas da rede em uma fila separada. Se o produtor bloquear a última tarefa disponível aguardando o consumidor, a leitura nunca termina. A verificação de lançamento repete os três testes desse fluxo com a restrição ativa.

O processo que consulta um volume também pode ser quem precisa responder ao macOS. Para testar esse ciclo sem deixar um volume preso em caso de regressão, `metadataPaddingIsIndependentOfRemoteObjects` pede os bytes de um arquivo da imagem enquanto o leitor espera de forma síncrona, com prazo de três segundos. O GitHub executa esse teste com o limite de concorrência. Para reproduzir a segunda etapa em uma sessão gráfica, rode os comandos abaixo em ordem. O segundo monta dois volumes de demonstração somente para leitura e verifica uma terceira imagem sem montá-la.

```sh
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter metadataPaddingIsIndependentOfRemoteObjects
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_MOUNT_TEST=1 MOUNTLY_LOCAL_TEST=1 MOUNTLY_VERIFY_IMAGE=1 \
  swift test --skip-build --filter '^(.*\.)?(mountedVolume|verifyImage|localDisk)\('
```

O comando abaixo repete as falhas de integridade dez vezes com o Thread Sanitizer. Use uma sessão dedicada aos testes. A compilação instrumentada fica em uma pasta separada do app instalado.

```sh
MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" scripts/stress.sh 10
```

Para uma rodada curta com Moto, execute `scripts/stress.sh 1`. Para rodar os testes de integração com o detector de corridas, use o comando a seguir.

```sh
MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_WRITE_DISK_TEST=1 \
  MOUNTLY_RCLONE="$PWD/.build/tools/rclone" MOUNTLY_MINIO="$PWD/.build/tools/minio" \
  .build-fixtures/bin/python scripts/fixtures.py
```

O teste de criação inicia oito clientes com perfis independentes para um caminho novo por protocolo. Exige exatamente um sucesso, sete conflitos e o arquivo completo do vencedor. A bateria inclui cópia S3 divergente, temporário alterado após transferência, edição externa com data e tamanho preservados, respostas HTTP ambíguas, uma cópia sem versão estável, reservas de pastas sobrepostas e atualizações concorrentes da fila persistente. O resultado de uma rodada com detector de corridas se aplica às operações efetivamente executadas.

`MOUNTLY_INTEGRITY_ONLY=1 .build-fixtures/bin/python scripts/fixtures.py` também executa `integrityServerChangesDuringStaging`. Outro cliente troca o temporário por bytes de mesmo tamanho ou maiores, modifica um envio vazio, altera o backup, move o original antes do primeiro comando ou invalida a sessão. A verificação lê os arquivos por uma conexão independente e confere o diário local. Um ensaio adicional usa o servidor para corromper o conteúdo assim que termina o envio em SFTP, FTP e nos dois modos FTPS.

## Clientes Linux no Docker

O [laboratório](../scripts/docker_lab.py) usa o mesmo código Swift de gravação e recuperação do Mountly no macOS. O servidor e o cliente concorrente rodam em contêineres separados no Docker Desktop. Um cliente Alpine lê o destino depois do teste. O Docker é opcional e o aplicativo não depende dele.

Com o ambiente de desenvolvimento pronto e o Docker Desktop em execução no Mac, rode na raiz do projeto

```sh
.build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/docker_lab.py
```

Para repetir apenas alguns protocolos com a compilação de depuração atual, use

```sh
.build-fixtures/bin/python scripts/docker_lab.py --skip-build --provider WebDAV --provider S3
```

O contexto usado é `desktop-linux`, com conexão local por socket Unix. A primeira execução baixa as imagens e constrói o [servidor de arquivos](../scripts/docker/Dockerfile). As imagens têm versões fixadas por digest. O rclone 1.76.1 no Alpine serve WebDAV e atua como cliente. O RustFS 1.1.0 recebe S3. O Alpine com AsyncSSH e pyftpdlib serve SFTP, FTP, FTPS explícito e implícito. Cada servidor SSH ou TLS gera uma identidade de teste e os clientes recebem a parte pública apenas para essa rodada.

Cada contêiner usa no máximo um núcleo e 192 MiB de memória, exceto o servidor S3, com 384 MiB. O sistema de arquivos raiz é somente leitura. Os dados de teste ficam em memória, sem montar diretórios do Mac no contêiner. O programa publica portas temporárias apenas em `127.0.0.1`. A rede do Docker permite comunicação entre os contêineres. Os clientes usam endereços e usuários de teste fixos e não recebem contas do Mac. Ao terminar, o script remove seus contêineres e sua rede. O Docker pode manter as imagens e o cache da compilação.

### Conferência dos arquivos

Cada um dos seis protocolos executa nove casos com arquivos de 262.147 bytes. O [cliente Swift](../Tests/MountCoreTests/ContainerPeer.swift) usa um diário de gravação por edição. A confirmação do Linux ocorre após uma leitura independente. Em seguida o Mac abre outra conexão para conferir o resultado.

| Caso | O que o teste exige |
|---|---|
| Criação e substituição simples | O Mac e o Linux leem todo o conteúdo publicado pelo Mountly. |
| Edição desatualizada | O Linux muda a origem depois da leitura do Mac. O envio encontra o conflito. |
| Criação e substituição em disputa | Antes da conferência final do Mountly, o Linux grava diretamente, sem participar das reservas. A nova versão deve sobreviver. |
| Suspensão do cliente | Um processo auxiliar suspende apenas o teste Swift enquanto o Linux grava e lê o mesmo destino. |
| Conexão interrompida | O servidor ou o [intermediário HTTP](../scripts/docker_faults.py) recebe uma parte do envio. O original permanece intacto. |
| Confirmação incorreta | Um arquivo temporário fica menor apesar da resposta de sucesso. No S3, o intermediário devolve sucesso sem gravar. O conteúdo anterior deve permanecer. |
| Resposta perdida | O servidor publica o arquivo, mas fecha a conexão antes da confirmação. O Mac preserva a pendência e o arquivo remoto deve estar completo. |

Depois de remover o servidor, outro processo Swift exporta as sete pendências de cada protocolo. O script compara cada byte com a tentativa original e verifica a sequência de falhas injetadas para identificar repetições de escrita. Uma rodada completa exige 54 resultados remotos e 42 exportações locais.

Este teste trabalha diretamente com o núcleo do Mountly. A suspensão é de um processo de teste. Continuam separados os testes com discos montados, dois Finders, repouso físico e provedores comerciais. Uma gravação de outro cliente depois da última consulta do Mountly ainda depende das garantias de publicação do servidor.

### Disco do Mac e edição pelo Linux

```sh
.build-fixtures/bin/python scripts/docker_lab.py --mounted --provider S3
.build-fixtures/bin/python scripts/docker_lab.py --mounted
.build-fixtures/bin/python scripts/docker_lab.py --documents
.build-fixtures/bin/python scripts/docker_lab.py --appkit
.build-fixtures/bin/python scripts/docker_lab.py --mounted --interrupt-after-eject
```

O primeiro comando verifica apenas S3. O segundo executa os seis protocolos. Para cada um, o Mac monta um disco local ejetável de leitura, copia `Ação 1.bin` para o Mac com `FileManager`, ejeta o disco e copia o arquivo de volta com outro nome em um disco de edição. O teste conserva etiquetas, um atributo extra e um recurso de 70.001 bytes na recuperação local. O Linux confere o conteúdo principal publicado. A automação usa as operações de arquivo do macOS. Os gestos na interface do Finder são [testados separadamente](#cópia-nativa-pelo-finder).

Em outro arquivo, o Linux grava depois da revisão no Mac. O envio da revisão antiga precisa ser recusado. Depois de manter as duas versões, o teste ejeta o disco e remove o servidor. Um novo processo monta o disco sem rede, confere as duas edições, o arquivo enviado e o original. A recuperação do arquivo enviado deve exportar também os atributos, com assinatura completa, sem solicitações ao servidor. O teste não remove o armazenamento de uma montagem sem ejeção confirmada.

O terceiro comando monta os seis volumes de rede, um de cada vez. Uma gravação atômica pelo Foundation e outra por um NSDocument ficam em espera depois de enviar o arquivo temporário. Um cliente Alpine lê os dois arquivos pelo serviço, muda o original mantendo o tamanho e verifica os bytes. Após a recusa e a ejeção, o verificador confere a versão do Linux e as duas edições exportadas pelo Mountly. Use `--provider` para isolar um serviço.

O quarto comando usa o [editor de teste](#edição-em-um-processo-appkit). Um contêiner Alpine lê a versão inicial, o novo texto e o atributo da revisão na pasta temporária. Outro grava no destino e uma nova leitura confirma a alteração antes de liberar o Mac. Após a ejeção, o Linux confere os originais, arquivos temporários e destinos. O verificador compara o texto e o AppleDouble exportados com os bytes recebidos pelo Linux.

Somente em `--appkit`, o servidor WebDAV do rclone tem cache de diretórios de 1 ms. Com o cache zerado no rclone 1.76.1, renomeações sucessivas saturaram o núcleo do contêiner. Uma reprodução por HTTP, sem montagem, mediu mediana de 686 ms para listar a segunda pasta com o cache zerado e 1,22 ms com 1 ms de cache. As duas pontas usam o mesmo servidor HTTP e conferem os bytes após cada publicação. O Mountly mantém a mesma configuração.

O quinto comando simula a interrupção do cliente depois que o macOS ejetou o disco de edição e antes de salvar a confirmação local. O processo termina com a pasta de montagem vazia e o estado de escrita em aberto. O cliente seguinte deve verificar a ausência do disco, exigir revisão, recusar a ampliação e reabrir os dados sem rede. Depois de ejetar normalmente, o teste confere o registro de fechamento, o conteúdo e os atributos dos arquivos exportados. Os dois clientes usam uma pasta temporária descartável.

### Concorrência durante o último comando

Para inserir a alteração do Linux depois da última listagem feita pelo Mac, use

```sh
.build-fixtures/bin/python scripts/docker_lab.py --last-write
.build-fixtures/bin/python scripts/docker_lab.py --observe-overwrite
```

Cada caso começa com um nome novo ou uma atualização. O servidor de arquivos aguarda a escrita e a releitura do outro cliente antes de executar a renomeação. No S3 e no WebDAV o intermediário segura a requisição condicional. O Mac e o Linux conferem o conteúdo final. Em uma publicação recusada o Mac verifica a cópia local recuperável e, quando o original havia saído do destino, seu backup.

- `--last-write` exige que os dados do segundo cliente sobrevivam nos 12 casos. O servidor FTP de teste usa [renameat2 com RENAME_NOREPLACE](https://man7.org/linux/man-pages/man2/rename.2.html) do Linux, que recusa um nome ocupado.
- `--observe-overwrite` usa a renomeação padrão do pyftpdlib nos três modos FTP. É um diagnóstico destrutivo somente de dados sintéticos. Em caso de substituição a saída indica `PEER OVERWRITTEN`. O código de saída zero indica que a observação terminou. O TLS protege o transporte e não muda essa decisão do servidor.

### Políticas de substituição em FTP e FTPS

Para repetir as disputas em outros servidores, execute na raiz do repositório com o Docker Desktop ativo.

```sh
.build-fixtures/bin/python scripts/docker_lab.py --ftp-server proftpd --last-write
.build-fixtures/bin/python scripts/docker_lab.py --ftp-server proftpd --observe-overwrite
.build-fixtures/bin/python scripts/docker_lab.py --ftp-server proftpd --mounted
.build-fixtures/bin/python scripts/docker_lab.py --ftp-server rclone --observe-overwrite
.build-fixtures/bin/python scripts/docker_lab.py --ftp-server rclone --mounted
.build-fixtures/bin/python scripts/docker_lab.py --ftps-refusal
```

O servidor [ProFTPD](https://github.com/proftpd/proftpd/blob/master/doc/howto/Nonroot.html) roda sem privilégios, com [mod_vroot](https://github.com/Castaglia/proftpd-mod_vroot) e diretório de teste descartável. A primeira execução usa `AllowOverwrite off` e a segunda usa `AllowOverwrite on`. As duas comparam os modos FTP, FTPS explícito e FTPS implícito. O terceiro comando monta discos no Mac e os reabre após desligar o servidor. Os dois comandos com `--ftp-server rclone` usam FTP simples no laboratório local.

O teste pausa o cliente de depuração entre a última listagem e o envio de `RNFR` e `RNTO`. Um contêiner independente grava e relê 262.147 bytes antes de o Mac continuar. Se o servidor recusar a publicação, o Mac precisa exportar seus bytes para outra pasta, preservando o conteúdo do Linux e, em uma atualização, a versão anterior. O resultado mede essa ordem de eventos. Não demonstra atomicidade em todas as configurações de servidor ou quando o conflito acontece durante a própria renomeação.

Com `--ftps-refusal`, o rclone 1.76.1 aceita a conexão TLS implícita e o login, mas responde 550 à solicitação `PBSZ 0`. O diretório contém um arquivo de teste. O Mountly deve comunicar a recusa da proteção em uma única tentativa e fechar o canal sem aceitar uma listagem. Use `MOUNTLY_FTPS_CHECK=1 MOUNTLY_INTEGRITY_ONLY=1 .build-fixtures/bin/python scripts/fixtures.py` para testar separadamente certificados não confiáveis.

### Comparação com o rclone

Para testar separadamente a gravação genérica, instale o rclone em `.build/tools/rclone` ou indique o binário do Mac em `MOUNTLY_RCLONE` e acrescente `--rclone-checks`. A saída `OBSERVED` descreve o comportamento de outros clientes.

- No WebDAV, o intermediário aguarda uma escrita confirmada pelo Linux logo antes de encaminhar a publicação do rclone do Mac. Confira se o arquivo do outro cliente sobreviveu mesmo quando o comando retorna sucesso.
- No FTPS, o servidor registra quantos bytes recebeu de cada envio pelo rclone. Uma resposta de sucesso com bytes diferentes reprova o teste. Uma falha com diagnóstico de tamanho é registrada separadamente. Nas disputas principais em FTPS, o cliente Linux usa Python FTP_TLS para enviar e rclone para ler em outra conexão.

### Dois processos e falhas durante a publicação

```sh
MOUNTLY_TWO_MACS=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_TWO_MACS=1 MOUNTLY_S3_SERVER="$PWD/.build/tools/rclone" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_TWO_MACS=1 .build-fixtures/bin/python scripts/fixtures.py
```

Execute em uma sessão gráfica. Cada comando cria servidores descartáveis em loopback, dois processos Swift com diretórios de compilação separados e um disco de edição por cliente e protocolo. Um processo auxiliar pausa apenas seu processo pai de teste com `SIGSTOP` e o libera com `SIGCONT` após a tentativa do outro cliente ou após 20 segundos. A rede do Mac continua ativa. Os pontos de interrupção existem apenas na compilação de depuração.

A bateria exige uma única confirmação nas três disputas programadas por protocolo. Em outro ensaio, o servidor recebe parte do corpo, aguarda o sinal de suspensão do processo e interrompe a conexão antes da retomada. Os testes também invalidam sessões e perdem respostas em dois pontos da troca de nomes SFTP. Na perda de resposta após mover o original, os bytes devem estar no backup e no envio temporário, sem renomeação adicional. Se a sessão mudar, o ensaio exige a revisão explícita da reserva interrompida em SFTP, FTP e FTPS. Depois da ejeção, outros dois processos reabrem os discos, conferem os bytes dos arquivos e diários sem acesso remoto e exercitam **Manter ambas no Mac**. A bateria de lançamento inclui o caso MinIO. Os casos rclone e Moto podem ser repetidos separadamente com os dois últimos comandos.

### Indicador de preparação e envio

```sh
swift test --filter uploadReporter
MOUNTLY_SNAPSHOT_MIB=256 swift test -c release --no-parallel --filter 'snapshotResources|uploadReporter'
MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh pt-BR
MOUNTLY_PROGRESS_TEST=1 MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py en
MOUNTLY_INTEGRITY_ONLY=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro teste avança um relógio simulado por dez segundos e verifica o limite de quatro atualizações locais por segundo. Inclui tamanho desconhecido, arquivo vazio, contadores repetidos, início do envio e amostras atrasadas. O segundo mede o tempo de CPU para um milhão de chamadas ao contador e observa a frequência dos avisos ao preparar arquivos reais. A execução sequencial separa os custos do processo.

Os testes de interface em pt-BR e en verificam as etapas, a taxa de rede no painel do volume, o tempo restante e a remoção dos indicadores. O último comando confere o primeiro e o último valor enviados pelo transporte nas seis conexões, incluindo uma troca local durante o multipart S3.

### Progresso da retomada WebDAV

Execute a bateria de `scripts/fixtures.py` com o servidor local de leituras interrompidas. O teste `davCheckpointProgressDoesNotCountTheSameBytesTwice` retém o canal de transferência, retoma um arquivo com 2 MiB e 13 bytes já salvos e confere o resultado completo. O teste `davCheckpointWithReusedTagNeverPublishesMixedBytes` altera a origem mantendo o identificador e exige a preservação do trecho salvo em quatro tamanhos, inclusive o arquivo inteiro.

```sh
swift test --filter copyVerificationAndBytesCoalesceIndependently
scripts/smoke.sh pt-BR
for lang in pt-BR en; do
  MOUNTLY_PROGRESS_TEST=1 MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py "$lang"
done
```

O painel testa a troca de uma tarefa antes de entregar as últimas atualizações e a contagem separada de dois destinos. As imagens `.build/views/<idioma>/copy-resume-progress.png` mostram exemplos de conferência e espera. A medição de bytes usa respostas reais do servidor local na bateria de leituras interrompidas.

### Cancelamento antes do primeiro bloco

```sh
swift test --filter 'independentCopiesCanRetire|sharedReaderSurvives'
.build-fixtures/bin/python scripts/listing_failures.py --skip-build --session-reads --delay-ms 40
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 .build-fixtures/bin/python scripts/listing_failures.py --thread-sanitizer --session-reads
```

O servidor retém o primeiro pedido a `silent.bin`. O teste exige o encerramento do canal anterior e uma leitura completa de `recovered.bin` antes de liberar a resposta atrasada. Compare `SILENT_BULK` com `FRESH_BULK` em cada protocolo. Após a listagem completa, o primeiro arquivo fica sem resposta durante o cancelamento e a leitura do segundo. `FRESH_BUFFER` informa o tempo de cancelamento e o tempo total até a conferência do novo arquivo de 65.536 bytes. Os ensaios com o servidor WebDAV de `scripts/fixtures.py` também mostram `SILENT_COPY` para a tarefa e `SILENT_FREE` para a conexão. Os dois tempos partem do comando de pausa ou cancelamento. O teste consulta o estado a cada 5 ms.

Com a mesma bateria, confira `SILENT_VERIFICATION` e `SILENT_BATCH`. No WebDAV sem versão forte, o laboratório libera a primeira leitura e segura a segunda. O cancelamento deve deixar o destino ausente. Ao continuar, exija uma nova leitura completa e recuse uma substituição de mesmo tamanho. Ao pausar a conferência do único arquivo da pasta, o total esperado é de três pedidos de conteúdo, contando a resposta interrompida. Ao cancelar e reabrir a preparação de originais, o lote sem confirmação é descartado e precisa de quatro pedidos ao todo.

### Interrupções durante uma substituição por FTP

Execute `MOUNTLY_FTP_STAGE_TEST=1 .build-fixtures/bin/python scripts/fixtures.py`. São 22 casos por protocolo, em FTP, FTPS explícito e FTPS implícito. Dois perdem a resposta de uma renomeação. Em outros oito, um segundo cliente altera a cópia anterior sem mudar o tamanho. O servidor corta a conexão antes de listar ou ler essa cópia, ao verificar se pode restaurá-la, antes ou depois de liberar a reserva e durante a consulta independente do resultado.

Em seis casos, o cliente que enviou o original consulta o resultado pela mesma conexão de controle, depois que outros dois clientes enviam a edição e alteram a cópia anterior. Para cada operação (listar, ler o temporário e ler a cópia anterior), o servidor encerra a conexão antes de iniciar os dados ou suprime a resposta final `226` depois de enviar todos os bytes. O teste exige uma interrupção por cenário. O servidor confere a ordem e o número de comandos de escrita, os nomes restantes e os bytes. O cliente confere a exportação local e usa outra conexão para verificar o resultado.

Os outros seis cenários exercitam a criação e a substituição com um segundo escritor. Depois de receber zero, quatro ou oito bytes desse cliente, o servidor encerra o canal sem enviar a resposta final `226`. Uma nova conexão precisa enxergar o arquivo no nome escolhido. O publicador precisa respeitar esse nome mesmo sem saber que houve uma interrupção. Exija seis linhas `FTP_PEER` com `ok True` por protocolo, sem repetição de escrita, sem remoção do concorrente e sem reserva abandonada. Compare o temporário com a exportação da edição. Na substituição, confira também o original guardado.

Para reproduzir a sequência sem injetar quedas, execute `MOUNTLY_FTP_REUSE_ROUNDS=48 .build-fixtures/bin/python scripts/fixtures.py`. Cada rodada inclui uma leitura parcial por outro cliente durante a inspeção. `FTP_REUSE` informa quantas sequências usaram a mesma conexão, quantos comandos de interrupção o outro cliente enviou e quantos pares de arquivos passaram na comparação independente. Adicione `MOUNTLY_THREAD_SANITIZER=1` a qualquer ensaio para ativar o detector de concorrência.

Quando a bateria falha, procure `Staging check failed` e `FTP_CONTROL`. Este último mostra até 96 eventos recentes por modalidade na pasta de teste, com identificador local da sessão, comando, função do arquivo e código de resposta. Os argumentos dos comandos e os textos das respostas ficam fora desse resumo. Os registros habituais do servidor de teste continuam separados.

### Desconexão antes e depois da reserva no FTP

O primeiro ensaio encerra a conexão TCP de FTPS implícito antes do login. Uma queda deve permitir repetir uma vez a consulta inicial do nome. Confira no servidor duas conexões, um login, uma reserva, um envio e uma renomeação. Com duas quedas consecutivas, cancelamento, troca de sessão ou certificado sem confiança, não deve haver envio nem alteração. O cliente usa os certificados temporários do ensaio apenas no processo de teste.

```sh
swift test --filter ftpsControlLoss
.build-fixtures/bin/python scripts/ftps_control_lab.py --rounds 16
MOUNTLY_FTP_OPEN_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_CREATE_ROUNDS=60 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O teste unitário cobre os códigos 7 e 35 da libcurl sem depender do momento em que o sistema entrega o erro TCP. No código 7, a conexão pode ter sido recusada, interrompida ou ter falhado sem detalhe do sistema. O código 35 requer evidência de interrupção TCP. Os dois exigem zero bytes de solicitação, nenhuma negociação concluída e nenhuma primeira resposta. Um timeout, erro de certificado ou falha de login fica de fora. O servidor local usa quatro portas independentes para a queda inicial por padrão. O parâmetro `--rounds` aumenta a amostra sem repetir a preparação de certificados para cada porta.

O comando com `MOUNTLY_FTP_OPEN_TEST=1` repete 45 condições em FTP, FTPS explícito e FTPS implícito. O servidor descarta o canal de controle antes de responder à listagem ou depois de executar um comando. Os registros de operações independem do resultado que o aplicativo observa. A bateria exige o número esperado de criações de reserva (MKD), transmissões (STOR) e publicações (RNTO). Confere também o conteúdo final, as reservas restantes e o conteúdo exportado do diário de cada envio interrompido.

| Interrupção | Resultado exigido |
|---|---|
| Primeira listagem | Uma nova consulta, um único envio, uma única publicação |
| Duas listagens seguidas | Parar antes de gravar no servidor |
| Outro cliente cria o arquivo durante a queda | Manter os bytes do outro cliente e recusar a substituição |
| Resposta à criação da reserva | Preservar a reserva sem confirmação para revisão e encerrar |
| Primeira consulta com a reserva criada | Parar e liberar a reserva confirmada, se a sessão ainda for válida |
| Resposta à publicação | Uma única publicação e diário sem confirmação |
| Cancelamento antes da nova consulta | Uma listagem e nenhuma alteração no servidor |
| Troca de sessão antes da nova consulta | Uma listagem e nenhuma alteração no servidor |
| Destino criado durante a reserva | Verificar a reserva e o novo destino na mesma listagem e não enviar o arquivo |
| Destino criado durante a transmissão | Manter os bytes do outro cliente, o temporário e o diário, sem publicar |
| Reserva concorrente na primeira consulta após MKD | Deixar a reserva do outro cliente e remover apenas a própria |

Outros 14 casos incluem uma resposta de conclusão [226](https://www.rfc-editor.org/rfc/rfc959) injetada logo após a confirmação do tipo, antes de o servidor processar o primeiro `LIST`. O [erro 19 do libcurl](https://curl.se/libcurl/c/libcurl-errors.html) também pode aparecer com uma recusa. O teste compara o [código retornado pelo servidor](https://curl.se/libcurl/c/CURLINFO_RESPONSE_CODE.html), os bytes recebidos e a quantidade de conexões.

| Sinal observado | Resultado exigido |
|---|---|
| Conclusão adiantada na consulta de um nome, na listagem normal ou do Finder, na montagem local, no instantâneo da pasta ou na tradução de caminho | Reconectar uma vez, retornar o arquivo do outro cliente e conservar apenas a listagem válida |
| Duas conclusões adiantadas | Encerrar sem cache nem conexão ativa após duas tentativas |
| Acesso recusado com 550 | Uma consulta, sem nova tentativa |
| Cancelamento ou troca de sessão entre as tentativas | Nenhuma segunda conexão |
| Inspeção direta de uma operação | Nenhuma repetição |
| Pré-condição inicial de envio | Renovar somente a consulta, enviar e publicar uma vez |
| Resposta adiantada após a reserva ou após o envio | Nenhuma repetição, manter a edição recuperável e não publicar |

Os 12 casos de resposta `426` cobrem uma listagem vazia e uma linha válida com tamanho incorreto, duas interrupções seguidas, cancelamento, mudança de sessão, chamada direta, verificação após reserva e após envio, leitura e gravação. O servidor mede as conexões e os comandos. Só a consulta de diretório isolada pode recuperar a entrada de 13 bytes. Nenhum tamanho da resposta abortada pode aparecer no cache.

O caso `replace426` reproduz uma interrupção observada no GitHub ao substituir oito bytes por outros oito. O servidor devolve uma listagem completa após criar a reserva e encerra com `426`. Ele deve observar exatamente `LIST LIST MKD LIST RMD`, encontrar apenas o original e não receber nenhum envio. O Mac deve conseguir recuperar a nova versão inteira pelo diário, sem recibo de troca. No ensaio `integrityServerChangesDuringStaging`, a simulação de uma falha ao guardar o recibo precisa alcançar a etapa posterior ao envio do temporário. A suíte executa os clientes desse ensaio em separado, mantém a leitura concorrente em outra conexão e verifica os arquivos diretamente nos cinco servidores com as linhas `STAGING_ORIGINAL`. Uma falha anterior continua interrompendo o teste.

Em mais oito casos, o servidor confirma o início da listagem com `125` ou `150` e interrompe somente a conexão de dados antes do primeiro byte. Confira `reset125`, `reset150` e `twice125`. O servidor precisa observar duas consultas em cada caso. Cancelamento, mudança de sessão e inspeção direta interrompem o processo após a primeira consulta. `reserved125` e `staged150` não podem apresentar um novo envio ou publicação. `FTP_RESET_MISSING` indica que o servidor não conseguiu provocar uma das quedas.

Com `MOUNTLY_INTEGRITY_ONLY=1`, procure seis linhas `EXTERNAL_WRITER`. Cada serviço tem um caso independente. Em `integrityExternalWriter`, uma conexão nova confere o nome, o tamanho e os bytes da publicação concorrente antes de o primeiro cliente prosseguir. Se a disputa não chegar a acontecer, o teste mostra a sequência das operações e o erro de origem. Um erro de conexão anterior à disputa não conta como recusa de sobrescrita. O laboratório lê diretamente as pastas dos servidores e os objetos de teste, verifica os dois arquivos do escritor externo e inspeciona as versões anteriores nos protocolos com renomeação.

O comando com `MOUNTLY_CREATE_ROUNDS=60` repete a disputa pela criação de um arquivo com oito escritores em cada uma das seis modalidades de conexão.

### Recepção de um documento com pouco espaço

```sh
swift test --filter journalWriter
.build-fixtures/bin/python scripts/power_cut.py
.build-fixtures/bin/python scripts/finder_space.py
.build-fixtures/bin/python scripts/finder_space.py --mib 512
swift test --filter loopbackRejectsAPut
MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh pt-BR
MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh en
MOUNTLY_CREATE_ROUNDS=30 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

No APFS, o espaço livre pode levar um intervalo curto para refletir o fechamento de uma cópia temporária. Se a primeira consulta recusar a preparação por falta de espaço, o Mountly pode fazer uma segunda consulta após 2 ms fora da interface. A segunda tentativa mantém a margem de 64 MiB e considera as reservas dos outros gravadores. A verificação ocorre antes da pré-alocação. O ensaio exige que nenhuma transferência comece sem espaço e que o cancelamento ou erro de escrita não repita a transferência.

As provas de recepção cobrem corpos HTTP completos, tamanho declarado, envio em partes, cancelamento, substituição do arquivo de trabalho e dois gravadores. O disco APFS de 192 MiB de `power_cut.py` também recebe até 140 blocos de 1 MiB sem tamanho anunciado. Uma recusa por falta de espaço precisa conservar os blocos já aceitos para exportação, com o estado de recebimento incompleto. Os testes também exigem que uma reserva em aberto limite as cópias privadas do mesmo dispositivo e seja liberada ao fechar.

`finder_space.py` usa o cliente WebDAV do macOS, um servidor local e um segundo disco de teste, que deixa cerca de 66 MiB livres. Tenta gravar 8 MiB sobre um arquivo de 128 KiB. Aceita também `--mib 96` e `--mib 512`. Cada execução verifica o erro no cliente, os eventos do Mountly e os pedidos no servidor. A saída precisa manter o arquivo original e zero pedidos de alteração. O cliente pode desmontar o volume por conta própria. A validação de versão exige tanto 8 quanto 512 MiB. O ensaio `loopbackRejectsAPut` espera a recusa antes do primeiro byte, prossegue com os dados em blocos ou simula a interrupção do envio. Exige uma única resposta e o encerramento do temporizador. Com tamanho declarado e em blocos, adianta a verificação ao prazo inicial após 2 MiB transferidos e exige a conclusão dos 8 MiB. Em duas conexões separadas, apenas 17 bytes de conteúdo não renovam o prazo. Os ensaios de interface distinguem uma recusa anterior à criação da pendência de uma interrupção durante a gravação e agrupam avisos repetidos da mesma tentativa.

A última linha repete a disputa por criação com oito clientes no mesmo processo para cada uma das seis conexões. Use de 1 a 200 rodadas. Cada rodada usa um nome novo, confere todos os arquivos de origem, exige um vencedor com os bytes corretos e confirma a recusa de remoção e renomeação com uma versão desatualizada.

### Avisos ao gravar vários arquivos

```sh
swift test --filter finderSaveWarnings
swift test --sanitize=thread --scratch-path .build/tsan --filter finderSaveWarnings
MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh pt-BR
MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh en
scripts/smoke.sh pt-BR
```

O painel recebe falhas simuladas para dois arquivos chamados `Original.bin`. Confira em `upload-warnings.png` os caminhos, a causa e a orientação de cada um. O teste exige que o primeiro aviso sobreviva ao sucesso do segundo envio e a recibos sem pedido correspondente, provisórios ou iniciados antes de outra falha. O botão de fechar dispensa apenas o aviso que estava visível no momento do clique. Uma pendência simulada continua acendendo o indicador. O último comando usa a demonstração para conferir o aviso após ejetar e remontar o volume. Os testes de núcleo exercitam nomes em NFC e NFD, memória limitada, o aviso de excedente e o agrupamento das notificações sem enviar alertas reais ao sistema.

### Espaço para envios simultâneos

```sh
MOUNTLY_SNAPSHOT_MIB=256 swift test -c release --filter snapshotResources
.build-fixtures/bin/python scripts/power_cut.py
```

O primeiro ensaio conserva abertos um e quatro arquivos temporários da mesma origem, primeiro permitindo clonagem e depois forçando cópias completas. Confere o SHA-256 de cada temporário, o arquivo de origem, o fechamento dos descritores e a ausência de arquivos extras. Mede tempo, CPU, memória física e máximo de RSS do processo. Em volumes compatíveis, [atributos estendidos de volume](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/getattrlist.2) permitem conferir a identidade dos clones e a alocação privada. Os valores de tempo variam com a máquina e não são limites de aprovação. Use de 1 a 1.024 MiB, com espaço para seis vezes o tamanho e 1 GiB de folga.

No disco APFS descartável de 192 MiB do segundo teste, dois temporários cabem separadamente, mas juntos invadiriam a margem de 64 MiB. Só um pode prosseguir. O teste tenta novamente após conclusão, cancelamento e erro de escrita. O Mountly usa [F_PREALLOCATE](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fcntl.2) quando disponível e controla reservas ainda não visíveis por dispositivo dentro do processo. Outros programas podem continuar consumindo espaço.

### Devolver espaço sem encurtar o diário

No APFS do Mac de teste, interromper um corpo de 83.132.416 bytes após receber 8 deixou 162.368 blocos de 512 bytes ocupados logo após fechar o arquivo. A reserva inviabilizou o próximo recebimento na imagem de 192 MiB. Em HFS+ os mesmos 8 bytes ocuparam um bloco de 4 KiB após fechar.

Desde a compilação 217, o escritor usa [F_TRANSFEREXTENTS](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fcntl.2) em APFS local ao interromper uma gravação ou concluir uma janela maior que os dados recebidos. A chamada transfere só os blocos além do fim lógico para um temporário sem nome no mesmo volume. Fechar esse temporário devolve o espaço. O Mountly confere os identificadores do arquivo e da pasta e mantém o descritor original. Não reduz o comprimento do arquivo, mesmo se outro processo acrescentar bytes. Se a verificação ou o sistema falhar, o diário tem prioridade e a reserva pode permanecer. Um encerramento abrupto antes do fechamento também pode impedir a liberação.

O ensaio `unlinkedUploadLimitedSpace` verifica a próxima reserva e exporta cada bloco aceito antes do erro 507. Para repetir os casos de interrupção, tamanhos próximos de 4 KiB, cancelamento e mudança do arquivo, execute `swift test --filter journalWriter`.

### Leituras até o fim no FTP e FTPS

Execute `MOUNTLY_FTP_END_TEST=80 .build-fixtures/bin/python scripts/fixtures.py`. O ensaio abre uma sessão por modalidade e alterna entre arquivo completo e trecho final. O cliente compara todos os bytes. Cada servidor exige um único login, uma transferência por leitura, uma retomada a cada duas leituras e nenhum comando de interrupção. A contagem aceita de 1 a 500 leituras por modalidade.

Na bateria comum, `integrityFTPChangedSizeAtEnd` usa uma listagem desatualizada com um byte a mais ou a menos. O cliente deve recusar tanto a leitura completa quanto o trecho final. Também verifica a próxima leitura correta, um intervalo intermediário e que uma leitura vazia dispensa a rede.

### Troca da origem durante o envio

Rode `MOUNTLY_INTEGRITY_ONLY=1 .build-fixtures/bin/python scripts/fixtures.py` com o Python do ambiente de teste e repita com `MOUNTLY_MINIO`. O teste `integrityPublishFromSnapshot` altera a origem depois da preparação. No S3, substitui o arquivo por outro, altera um byte no próprio arquivo e modifica a segunda parte após concluir a primeira, em ensaios separados. Em SFTP, FTP, FTPS e WebDAV, altera os dados imediatamente antes do envio temporário. Um cliente novo confere o conteúdo integral do destino e o teste confere também a nova edição local.

`swift test --filter unlinkedUploadSnapshot` exercita a clonagem e força a alternativa com cópia. A mesma bateria verifica a remoção do nome temporário, o cancelamento e a recusa de links. Em `scripts/power_cut.py`, o teste `unlinkedUploadLimitedSpace` usa um volume APFS de 192 MiB para exercitar a cópia entre volumes e a reserva de 64 MiB. O arquivo esparso fica na pasta descartável do ensaio, sem preencher o disco do Mac.

### Alterações locais durante a confirmação

`swift test --filter confirmationPreserves` troca a pasta, altera o arquivo com o mesmo tamanho e a mesma data, adiciona atributos e entradas ocultas, altera comprovantes e cria links. `swift test --filter confirmationRemovesOnly` exige a limpeza do caso normal.

O teste `integrityLateLocalEditAfterPublication` em `scripts/fixtures.py` faz uma nova edição local antes da confirmação final. Um segundo cliente confere o arquivo do servidor. A cópia local deve conter a edição posterior e continuar exportável. Nenhuma operação de rede é permitida durante a limpeza.

### Pasta de recuperação indisponível

Execute `MOUNTLY_DIRECTORY_TEST=1 scripts/smoke.sh pt-BR` e repita com `en`. O ensaio cria um perfil de demonstração com um diário oculto pelo Finder e um arquivo `.DS_Store`. Só a pasta descartável desse perfil em `TestPending` perde acesso durante o teste. A exclusão deve falhar enquanto o diário estiver presente, inclusive com a pasta inacessível. Ao restaurar o acesso, o ensaio exige o mesmo perfil, os bytes originais e a contagem correta.

A bateria de interface com `MOUNTLY_MANAGER_TEST=1` também testa essa condição após perder a resposta de uma renomeação por SFTP. Ela exige pausa do envio automático, nenhuma nova requisição e o aviso na tela de recuperação. O teste unitário `swift test --filter "journalDirectory|journalRedirect|concurrentJournalCreation"` cobre arquivos inesperados, links e a criação concorrente de 24 pendências.

### Memória ao preparar originais grandes

Execute `MOUNTLY_ORIGINAL_MIB=128 swift test --no-parallel --filter boundedOriginalMemory`. A validação de lançamento inclui esse ensaio. Para repetir em escala maior, use `MOUNTLY_ORIGINAL_MIB=1024` e reserve espaço para três cópias locais. O teste aceita de 64 a 1.024 MiB, acrescenta 131 bytes e identifica cada trecho de 1 MiB pela posição. A pasta é temporária e dispensa servidor e montagem.

A etapa `wholeRecovery` mantém o original e a marca de integridade em um disco de teste sem a tabela de blocos. A conferência individual lê o arquivo por inteiro antes de gravar e confere o destino de forma independente. O teste mede o processo inteiro, por isso roda isolado. Cada linha `ORIGINAL_MEMORY` mostra a diferença de memória física entre o início e o fim de uma etapa (`footprint_delta`), a alta do maior RSS registrado pelo processo (`peak_rss_delta`), o tempo de CPU em microssegundos e a duração. Os dois indicadores de memória estão em bytes. Um pico registrado em etapa anterior pode esconder um pico menor no RSS. O ensaio exige crescimento inferior a 32 MiB por etapa nos dois indicadores, inclusive ao preparar originais, reler os dados, escrever no diário, ler setores e exportar o original para uma pasta nova. As somas do conteúdo permitem detectar troca, omissão ou repetição de trechos. A leitura por setores também testa a tabela de blocos.

A etapa `rebuildTable` recria a tabela ausente do mesmo arquivo e compara sua soma com a da tabela inicial. Confere a identidade e os horários do original e repete a auditoria normal. Com 1 GiB mais 131 bytes, a etapa levou 0,858 s no Mac de teste e a memória física terminou 16 KiB acima do início. O pico residente do processo já tinha sido alcançado nas etapas anteriores.

### Publicação de originais e tabelas de blocos

Execute `swift test --filter originalInstallation`. Os casos criam uma pasta temporária e simulam interrupção entre a tabela e o arquivo, conflito com outra tabela de mesmo tamanho, links, substituição do conteúdo e troca de pasta após a leitura. Um arquivo de mais de 256 KiB recebe uma tabela de 32 bytes por bloco. A instalação confere todos os registros já presentes e compara a soma com a tabela calculada a partir dos bytes do original. Somente uma tabela idêntica e íntegra pode ser reaproveitada. Primeiro o Mountly instala a tabela, depois o original. A criação de ambos é exclusiva. Uma interrupção antes de publicar o arquivo pode deixar uma tabela sem original. A próxima tentativa repete a comparação.

`MOUNTLY_LOCAL_ORIGINAL_FILES=2048 swift test --no-parallel --filter offlineOriginalManyFiles` separa a gravação dos arquivos de teste, a preparação e o registro no índice de teste (`ORIGINALS_INSTALLED`) da exportação da pasta (`LOCAL_MANY`). A medição inclui 2.048 arquivos de 4 KiB. O ensaio de 1 GiB mais 131 bytes usa `MOUNTLY_ORIGINAL_MIB=1024` e também cobre a instalação de uma tabela maior do que o buffer de 64 KiB.

Na máquina de desenvolvimento com APFS, três rodadas em modo de depuração deram mediana de 0,385 s antes das novas verificações, 0,480 s com abertura de pastas por arquivo e 0,399 s na compilação 186, que reutiliza os descritores em grupos de até 64 arquivos. A medição cobre a criação dos arquivos de teste e a instalação. Para 1 GiB mais 131 bytes, uma instalação levou 0,835 s. O acréscimo de memória física entre as duas amostras foi de 544 KiB, e o maior RSS registrado no processo subiu 1.056 KiB. Os valores variam com o disco e as outras tarefas do Mac.

### Desempenho das pendências

Depois de compilar o aplicativo, execute `MOUNTLY_PENDING_TEST=192 MOUNTLY_PENDING_IDLE=60 scripts/smoke.sh pt-BR`. O ensaio cria diários reais em uma pasta descartável e mede a apresentação da primeira página, 12 redesenhos e o repouso. `MOUNTLY_PENDING_TEST=1024 scripts/smoke.sh en` aumenta a fila. As verificações exigem zero reaberturas durante o progresso e a leitura de uma única página quando o usuário atualiza a lista. `swift test --filter recoveryPagesPreserveAllFolders` confere a paginação com uma pendência ilegível e uma última página removida.

O mesmo teste confere que 16 atualizações de outra conexão não reabrem os arquivos visíveis. Use `MOUNTLY_COUNT_TEST=5000 scripts/smoke.sh pt-BR` para simular 32 confirmações sucessivas em um perfil enquanto outro tem 5 mil pastas de recuperação. O relatório `COUNT_BURST` separa o tempo na fila da interface (`main`) do tempo até a conclusão da atualização (`settled`). A versão de depuração usa pastas temporárias e também remove um perfil antes de receber o resultado. Para testar uma segunda solicitação durante uma leitura suspensa, mudanças na pasta e arquivos desconhecidos, execute `swift test --filter 'pendingTotal|coalescedPendingCounts'`.

### Originais com o disco ejetado

```sh
swift test --filter 'ejectedOriginals|storedFolder|storedAudit|storedWholeFile|storedRebuild'
MOUNTLY_OFFLINE_SCALE=1 swift test --skip-build --no-parallel --filter ejectedOriginalsLargeIndex
```

O primeiro comando cobre disco em uso, imagem ainda anexada, destino ocupado, troca de diretório, substituição do índice, seleção de outra consulta, tabela de blocos danificada e cópia de um arquivo vazio. Também verifica a seleção de várias páginas, o cancelamento durante uma pausa, a tentativa de remontagem, a retomada após nova consulta e a recusa de publicar uma pasta incompleta. O segundo mede a leitura de 100 mil entradas, a busca na lista e a passagem por todas as páginas encontradas. Os resultados usam `EJECTED_SCALE`, com tempos de leitura e busca separados e variação de memória em bytes.

Para testar a conferência sem criar um volume, execute `MOUNTLY_STORED_AUDIT_TEST=1 scripts/smoke.sh pt-BR` e repita em inglês com `en`. O disco de exemplo contém uma tabela de blocos alterada, seis arquivos sem a marca de integridade, um ausente, um incompleto e dois fora do filtro. Um destes últimos tem tabela ausente. O teste recria essa tabela e confere a leitura por blocos. A tabela alterada permanece intacta. O teste confere os oito arquivos que entram na pasta, inclusive um vazio, e impede uma segunda conferência enquanto o seletor de destino está aberto.

O ensaio com `MOUNTLY_MANAGER_TEST=1` altera um arquivo local e sua versão no servidor, ejeta o disco e salva um original e depois uma lista com uma linha por página usando o painel de destino simulado. Confere os bytes e exige que o volume continue ejetado nos seis protocolos. No SFTP também testa o cancelamento enquanto o painel está aberto e gera `ejected-originals.png` e `ejected-folder.png`.

Para medir o custo de manter a lista aberta, execute `MOUNTLY_STORED_REPEAT=1 swift test --no-parallel --filter ejectedOriginalsReopen`. O processo lê um índice com 100 mil arquivos vazios, busca a última página e libera a lista 12 vezes. `active_difference` compara os bytes em uso no alocador com a lista aberta e logo após a liberação. `after_close` mede a diferença para o início. `physical_delta` mede a memória física do processo, inclusive páginas que o alocador pode reutilizar. Rode o ensaio isolado. O limite da lista é de 12 MiB em alocações vivas. A diferença depois de fechar deve ficar abaixo de 8 MiB em todas as rodadas.

### Integridade dos originais antes de ficar offline

Execute `swift test --filter offlineAudit`. Os testes trocam um byte com o tamanho e a data preservados, alteram uma tabela sem mudar o original, simulam links, truncamento e substituição durante a leitura e cancelam a conferência após o primeiro bloco. `MOUNTLY_ORIGINAL_MIB=128 swift test --no-parallel --filter boundedOriginalMemory` inclui a conferência local completa. A leitura usa blocos de até 256 KiB.

O ensaio com `MOUNTLY_OFFLINE_VERSIONS=1` descrito abaixo verifica o contador de rede antes e depois da leitura em seis protocolos. No S3 local, ele retém uma leitura, calcula espaço, cancela uma segunda conferência na fila e altera o estado dos envios antes de liberar o resultado antigo. O teste de reconexão usa dois originais e um rascunho local com conteúdo diferente.

### Retomada dos originais em uma pasta nova

```bash
swift test --filter 'offlineOriginal|offlineAudit|recoveryQueue'
python3 scripts/original_restart.py
```

O segundo comando usa o binário do primeiro. Um processo termina durante a gravação do segundo arquivo. Outro rejeita um arquivo substituído, um registro alterado e um byte incorreto no fim do trecho salvo. A última execução retoma no meio de um bloco. O script verifica os bytes e os identificadores dos dois arquivos depois da publicação. A retomada dispensa rede e montagem.

O ensaio da interface abaixo escolhe dois arquivos em uma lista salva. Ele muda as versões no servidor e edita um rascunho. A pasta de destino deve conter apenas os dois conteúdos originais. O teste confere o rascunho e o contador de requisições do Mountly. Veja `offline-original-folder.png` nas capturas dos dois idiomas.

### Muitos originais pequenos no APFS

```sh
MOUNTLY_LOCAL_ORIGINAL_FILES=2048 swift test --no-parallel --filter offlineOriginalManyFiles
swift test --filter offlineOriginalExport
```

O primeiro comando gera originais diferentes de 4 KiB, mede só a exportação e depois compara todos os nomes e bytes. A linha `LOCAL_MANY` mostra o tempo decorrido, os microssegundos de CPU e a variação de memória do processo em bytes. A medição começa com os originais já preparados. Para repetir em modo otimizado, acrescente `-c release -Xswiftc -enable-testing`. A verificação de lançamento executa o caso de 2.048 arquivos isoladamente, com limite de 8 MiB para o aumento da memória física entre as amostras e no fim da etapa.

A exportação de vários originais em APFS local confirma o suporte a `F_FULLFSYNC` no diário antes de começar, inclusive na retomada. O Mountly chama `fsync` em cada arquivo antes de movê-lo para dentro da árvore privada e em cada pasta de destino alterada. Após 32 arquivos ou ao completar um arquivo que faça o grupo alcançar 8 MiB, sincroniza a pasta de trabalho e aplica `F_FULLFSYNC` ao diário. Os descritores pertencem ao mesmo dispositivo, requisito da [garantia descrita pela Apple](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/fcntl.2#L229-L243). O último grupo, mesmo incompleto, precisa passar pela confirmação antes da conferência final e da publicação exclusiva da pasta.

O segundo comando injeta erros de E/S nos três grupos de uma cópia de 65 arquivos vazios. Cada falha deve deixar o resultado privado. A nova tentativa deve conferir os bytes e reutilizar os arquivos válidos. Outro caso testa o limite de 8 MiB. Uma exportação unitária, outros sistemas de arquivos e gravações remotas conservam o protocolo anterior. A simulação não cobre corte físico de energia nem dispositivos que ignorem a confirmação de gravação.

### Conferência de uma lista na reconexão

Com os servidores locais preparados, execute `MOUNTLY_MANAGER_TEST=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py`. O teste monta os discos de edição do laboratório, muda três arquivos no servidor e cria um rascunho local. A lista contém dois dos arquivos. Cada linha `PASS automatic list on reconnect` deve registrar duas diferenças, uma pasta e zero bytes de conteúdo. O total de requisições inclui a reconexão. O teste também recusa ampliar o escopo de uma preferência ilegível, simula uma rede restrita, dá preferência a uma operação manual e descarta resultados após desativar ou excluir a lista. Em modo de pouca energia ou sob pressão de memória, confira se houve adiamento.

O mesmo ensaio reabre a seleção pelo atalho, recusa uma lista de mesmo nome com outros caminhos e verifica que o total de requisições permaneceu igual. Confira as capturas `offline-menu.png` e `offline-shortcut.png` em `.build/views/<idioma>/`. A segunda usa o painel com a seleção aberta e a estimativa calculada.

O teste `offlineVersionsMounted` abaixo reserva a conexão auxiliar antes da conferência e verifica que nenhuma requisição usou a conexão principal em seu lugar. Os testes `offlineLists` cobrem a troca da seleção no disco e a reutilização do nome. Os cenários não dependem de contas externas.

### Preparação opcional da lista ao conectar

Para testar sem montar discos, rode `swift test --filter offlinePreload` e `python3 scripts/preload_benchmark.py`. O segundo comando inicia um servidor HTTP temporário em loopback e quatro processos Swift independentes. É preciso permitir a conexão auxiliar, fora do modo de pouca energia. O servidor exige a faixa exata e o identificador de versão correto em cada pedido. Por arquivo, espera um único GET no preparo de originais e dois no recebimento de versões alteradas. A medição vai da requisição à instalação do original selado, com releitura local para conferir a soma. O teste posterior do SHA-256 contra os bytes gerados fica fora da medição.

O ensaio da compilação 187 mediu três execuções por combinação no Mac, com um aquecimento de 1 MiB por processo. O tempo inclui a transferência e a publicação local. No modo de recebimento o teste cria o manifesto e publica o lote em separado. As colunas de memória mostram o intervalo das variações após o aquecimento, em KiB. As respostas são sintéticas em rede local de loopback. Os tempos não incluem a montagem nem a listagem das pastas.

| Operação | Protocolo | Conteúdo por leitura | Leituras | Tempo mediano | Memória física | Pico residente |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Preparar original | WebDAV | 64 MiB | 1 | 109 ms | 0 a 32 | 0 a 48 |
| Preparar original | S3 | 64 MiB | 1 | 111 ms | 0 a 16 | 0 a 16 |
| Receber versão | WebDAV | 32 MiB | 2 | 87 ms | 0 | 16 |
| Receber versão | S3 | 32 MiB | 2 | 90 ms | 16 a 576 | 32 a 592 |

A bateria de protocolos usa o servidor WebDAV de `scripts/interrupted_reads.py`. Ele simula um servidor que muda os bytes entre requisições sem trocar o ETag, um intervalo incorreto, identificadores trocados ou omitidos e leituras bloqueadas. Em `offlineContentDoesNotBlockFolderWhileServerPauses` a listagem do Finder precisa terminar com o GET ainda bloqueado. Cancelamento e invalidação da sessão devem encerrar o pedido antes de o servidor liberar a resposta.

O ensaio `offlineVersionsMounted` verifica no MinIO a remoção da lista, o cancelamento e a troca de sessão antes de baixar. Depois confere os dois originais selecionados e a ausência de tráfego de conteúdo ao repetir. O [ensaio do painel](#conferência-de-uma-lista-na-reconexão) usa a reconexão do app, testa a preferência em uma rede restrita e verifica que o segundo arquivo fica fora da cópia automática.

### Recebimento de versões alteradas

`swift test --filter 'offlineInbox|offlinePreload'` exercita a publicação de uma pasta inteira, retomada com outra versão no mesmo lugar, colisão de nomes, links, tabelas alteradas e descarte após falhas. A limpeza de `ListStaging` exige a pasta criada pela sessão. Ao reabrir o disco, exige também a marca de criação vinculada à identidade da pasta e do diretório pai. Conteúdo inesperado, cópia de outra pasta, ligação física ou link simbólico interrompem a limpeza. A remoção usa descritores abertos e confere o arquivo antes e depois de isolá-lo. O lote pronto fica em `Incoming.noindex`, fora dos originais.

Com os serviços locais de `scripts/fixtures.py`, o servidor de `scripts/interrupted_reads.py` responde a duas leituras condicionais por arquivo. O teste `offlineInboxRequiresMatchingCompleteConditionalBodies` cobre uma versão estável, outra com o mesmo ETag e bytes trocados, e uma segunda leitura cortada. O ensaio de versões offline abaixo inclui o recebimento e a exportação depois da ejeção. Para conferir a tela nos dois idiomas, rode com `MOUNTLY_MANAGER_TEST=1`, `MOUNTLY_REVIEW_PROGRESS=1` e `MOUNTLY_LANG=pt-BR` ou `en`. Confira `incoming-setting.png` e `incoming-versions.png` em `.build/views/<idioma>/`.

### Conferência de versões offline

```sh
swift test --filter 'offlineVersions|offlineContent|offlineSelectionPlan|offlinePlanRefuses|offlineLists|offlineBatch|offlineSingleExport'
MOUNTLY_OFFLINE_SCALE=1 swift test --no-parallel --filter 'oneOfflinePlanInLargeIndex|offlineContentOneSelectionInLargeFolder|offlineListsInLargeIndex|offlineBatchLargeSelection|offlineSparseEstimateAtScale'
MOUNTLY_OFFLINE_VERSIONS=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro comando testa seleção aninhada, pasta inicialmente vazia, recibos de envio, identificadores ausentes, nomes com grafias equivalentes, cancelamento e listagem interrompida. O segundo compara uma entrada em duas listagens de 100 mil nomes com ordens diferentes e registra o pico residente. Também mede o cálculo dos caminhos ausentes e a estimativa com consulta de espaço livre em um índice com 100 mil arquivos fora da seleção. Repete a medição para um arquivo, sua pasta e ambos juntos. O terceiro monta um disco editável descartável para cada protocolo direto. No S3, o ensaio segura a fila de leituras do perfil enquanto uma prévia é cancelada e o estado de outra muda. A sessão precisa continuar acessível e rejeitar as duas respostas antigas. Dois clientes alteram o mesmo arquivo, um no disco e o outro no servidor. O segundo também acrescenta um arquivo.

As linhas `LOCAL_SPARSE` medem a estimativa do disco inteiro com 16 originais salvos entre 100 mil arquivos. A primeira amostra alterna tamanhos de 1 a 4.096 bytes. Na segunda todos têm 32 bytes. Compare o tempo, a CPU e a variação de memória física com a mesma configuração de compilação. A montagem, a criação dos arquivos e o preenchimento do índice ficam fora da medição. Os testes `swift test --filter offlineSparseTotals` comparam a estimativa com a consulta individual e exercitam tamanho incorreto, link, recibo sem original, nome estranho, cancelamento e mudança da pasta.

As linhas `OFFLINE_FILTER` mostram a duração da busca e da marcação para um, 11.111 e 100 mil resultados. Os testes `offlineBatchFindsPaths` e `offlineBatchFiltering` conferem a equivalência de acentos, a seleção de várias páginas, o cancelamento e a recusa de seleções ocultas. O teste do menu usa a busca para salvar apenas `Relatório.txt` e verifica os bytes do rascunho e da cópia.

As linhas `OFFLINE_BATCH` medem a seleção, o preparo dos caminhos e a conferência de uma listagem de 100 mil arquivos. Compare um item e a pasta inteira. Com `MOUNTLY_OFFLINE_VERSIONS=1`, verifique seis linhas `PASS nested server differences` para conteúdo, contagem de bytes, destino já ocupado e retomada.

Execute `.build-fixtures/bin/python scripts/fixtures.py` sem filtros para incluir os 11 cenários WebDAV de `BATCH_PROOF`. Incluem um cache desatualizado, bytes trocados sob a mesma versão, alteração da cópia local, troca do destino, pausa, retomada e servidor sem resposta. Depois da bateria principal, os testes de cancelamento com resposta retida rodam juntos, com os mesmos limites de tempo. A linha `PASS stalled transport barriers` exige que o servidor tenha chegado a todos os pontos de espera.

Para o arquivo avulso, as linhas `SINGLE_PROOF` mostram as consultas e leituras efetuadas por cenário. O servidor retém a primeira ou a última listagem e pode trocar a versão ao retomar. Confira `SINGLE_WAIT` para interrupções e a repetição da última listagem inclusive em `quick`, quando a pausa termina antes de liberar o servidor. Em `one-plain`, `one-compared` e `one-stale`, a listagem `NEIGHBORS` de uma pasta vizinha deve ocorrer uma única vez, antes da exportação.

As cinco linhas `HELD_VERSIONS` conferem a espera na listagem de versões. A resposta do Finder precisa chegar antes de liberar a consulta original. Confira o cancelamento com e sem limite de banda e com a conexão auxiliar ocupada, além da troca de sessão. A resposta antiga deve ficar fora do cache.

No download comum (`file-`), confira `SINGLE_QUEUED` para a retirada de oito cópias sem nenhuma consulta extra ou arquivo local. O teste pausa ou cancela a transferência que ocupa a fila e lê outro arquivo usando a mesma conexão. `SINGLE_FREE` mede essa leitura antes de o servidor liberar a primeira resposta.

Os cenários `folder-` exercitam o mesmo fluxo com uma seleção dentro de uma pasta. Em `FOLDER_RESTART`, a listagem da pasta filha fica retida. Nos casos `stable` e `quick`, espere uma leitura inicial da raiz e da pasta filha, outra após retomar, uma transferência do arquivo novo e a conferência final das duas pastas. A resposta antiga inclui `old.txt`, que nunca deve ser solicitado. Se a pasta de origem mudar de grafia, a cópia deve parar na consulta da raiz. Cancelar ou trocar de sessão deve deixar o destino vazio.

Para as listas salvas, confira as duas linhas `OFFLINE_LISTS`. Elas medem tempo para salvar, enumerar e abrir, tamanho em disco e variação de memória do processo. O ensaio usa uma pasta e depois 100.005 caminhos. Em `MOUNTLY_OFFLINE_VERSIONS`, a consulta e a remoção de listas devem manter as contagens de requisições e bytes inalteradas. No S3 de teste, duas ações esperam na fila até a ejeção e uma terceira é cancelada antes dela. Confira que só ficou a lista anterior, com os mesmos bytes. Repita com `MOUNTLY_THREAD_SANITIZER=1 LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`.

Use `MOUNTLY_EXPAND_TEST=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py` para reabrir as listas sem credencial válida após ampliar o disco de 32 para 64 GiB. Com 257 GiB livres, o teste repete a abertura após ampliar para 128 GiB. Os comandos que montam volumes devem ser acompanhados conforme a [orientação para baterias longas](#acompanhamento-de-baterias-longas-no-mac).

Verifique que a consulta lista a raiz e a pasta escolhida, sem baixar conteúdo ou alterar os originais disponíveis. Uma troca de sessão ao fim da leitura deve invalidar o relatório. O laboratório confere de forma independente os bytes originais, as alterações remotas e os arquivos fora da seleção. É um ensaio de dois clientes no mesmo Mac.

O mesmo laboratório exporta um arquivo novo e um alterado para nomes livres fora do disco. Confira o número de bytes recebidos e a recusa de uma versão de sessão anterior. A execução de `scripts/fixtures.py` sem filtro inclui `offlineServerExportRejectsReusedTagsAndRetiredApprovals`. Mantenha o mesmo ETag nas duas respostas diferentes e confira se o diretório permanece vazio. Com `MOUNTLY_MANAGER_TEST=1`, o painel simulado deve permitir cancelar e reabrir a escolha, conservar um arquivo que apareceu durante a escolha e salvar em outro nome sem tocar no rascunho.

Na comparação de conteúdo, a leitura de cada arquivo deve coincidir com a estimativa para as referências presentes. Para um arquivo ausente do disco S3, confirme que nenhum byte foi baixado. A troca de sessão invalida a resposta. A bateria completa com `scripts/fixtures.py` inclui um servidor WebDAV que retém o GET. Uma consulta independente da pasta precisa terminar antes de o servidor liberar o arquivo. O ensaio cobre a conexão auxiliar disponível, outra operação ocupando a conexão, a troca de sessão e o cancelamento com limite de banda.

### Ejeção durante uma edição

Execute `MOUNTLY_EJECTION_EVENTS=1 LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter 'ejectionCheck|draftPresentation'`. O teste retém apenas a primeira gravação recebida pelo FSEvents, mesmo se a criação e a modificação chegarem em lotes distintos. Uma segunda gravação no mesmo arquivo precisa gerar uma nova revisão persistida sem marcar uma lacuna. A leitura da lista responde com a revisão anterior, que já não serve para ejetar. O ensaio usa uma pasta isolada em `.build`. O teste de cancelamento também verifica a espera assíncrona.

Com `MOUNTLY_EDIT_SMOKE=1 MOUNTLY_AUTO_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR`, o ensaio pede ejeção por Atalhos logo após salvar e chama a rotina de confirmação com respostas simuladas. Verifica cancelamento, cópias primária e secundária, envio, diário novo, troca de sessão e duas edições sucessivas do mesmo arquivo. A ação de Atalhos é invocada pelo gerenciador do app de teste.

Nos testes com `MOUNTLY_WRITE_DISK_TEST=1`, cada disco editável recebe um novo arquivo antes da instalação do observador. A busca por metadados no disco limpo, alterado e limpo novamente deve fazer zero requisições ao servidor. Ela não lê os bytes de todos os arquivos. Uma edição com mesmo tamanho e data pode passar despercebida se nenhum evento for entregue. O disco local é preservado e uma ejeção nunca autoriza um envio.

### Avisos durante uma gravação lenta

Execute `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter draftPresentation`. O teste segura uma gravação até que a interface leia a revisão anterior e só então libera a operação. O limite de dois segundos serve para detectar bloqueio. As outras verificações simulam falha de persistência, cancelamento, eventos em lote e confirmação de uma revisão antiga, inclusive depois de reabrir a fila.

Para conferir o indicador do Finder em uma montagem de teste, execute `MOUNTLY_EDIT_SMOKE=1 MOUNTLY_AUTO_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR`. O ensaio usa um servidor SFTP local e consulta o estado calculado pelo Mountly. Não é necessário ativar a extensão no Finder.

### Pendências antes do envio automático

Execute `MOUNTLY_ADMISSION_COST=5000 swift test --filter pendingAdmission`. O teste compara seis séries de 32 verificações por método, alternando a ordem em uma pasta de recuperação temporária. Verifica também mudança entre as passagens, cancelamento, redirecionamento da pasta e o tratamento de `.DS_Store`. O objetivo é interromper a procura no primeiro indício de pendência. A ausência exige uma leitura completa e estável.

O ensaio `MOUNTLY_EDIT_SMOKE=1 MOUNTLY_AUTO_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR` suspende o retorno da leitura e provoca uma troca de sessão, uma segunda gravação e uma operação em primeiro plano. Verifica no SFTP local os bytes publicados e os arquivos que devem continuar apenas no disco. Com `MOUNTLY_WRITE_DISK_TEST=1` e os servidores de teste, o disco remontado recusa uma sessão antiga e uma pendência anterior sem criar outro diário. O ensaio então guarda os registros fora da fila e repete a alteração com mesmo tamanho e data para exercitar a conferência dos bytes.

### Pendências nos indicadores do Finder

Execute `swift test --filter finderPreview` para conferir o limite de 512 entradas, a troca de pasta no último item, o cancelamento, a troca de sessão e registros que pertencem a outro destino. O indicador ignora bancos de dados com mais de 1 MiB e caminhos com mais de 4.096 bytes. Todos os registros continuam na contagem e na recuperação manual. A prévia nunca decide se um envio ou uma exclusão são seguros.

Para medir apenas a seleção das pastas, use a referência `1` para listar tudo antes do corte e `0` para parar na entrada 512. Cada processo mede 11 leituras da mesma pasta temporária. O ensaio de interface com registros SQLite é separado.

```sh
for n in 5000 20000; do
  for reference in 0 1; do
    MOUNTLY_FINDER_PENDING_COST=$n MOUNTLY_FINDER_PENDING_REFERENCE=$reference \
      swift test -c release -Xswiftc -DMOUNTLY_BENCH --filter finderPreviewCost
  done
done
MOUNTLY_PENDING_TEST=192 scripts/smoke.sh pt-BR
```

### Páginas de recuperação

`swift test --filter 'pendingAttributes|pendingWindow|recoveryPages'` verifica empates de data, pastas ocultas, nomes Unicode, primeira e última página, cancelamento, troca do diretório e leitura incompleta. O teste compara a seleção com uma ordenação completa. Se o disco não fornecer os atributos em bloco, um teste descarta o resultado parcial e confere a segunda leitura item por item.

Para medir a enumeração com 5 mil e 20 mil pastas temporárias vazias, execute o trecho abaixo. `PAGE_COST` informa as medianas em milissegundos, a quantidade de cancelamentos observados, as variações de pico residente e memória física em bytes, e a CPU em microssegundos das 18 aberturas. Os valores dependem do disco e da carga do Mac.

```sh
for n in 5000 20000; do
  MOUNTLY_PAGE_COST=$n swift test -c release -Xswiftc -DMOUNTLY_BENCH --filter pendingPageCost
done
```

Para incluir a montagem da tela e registros com conteúdo, execute `MOUNTLY_PENDING_TEST=1024 scripts/smoke.sh pt-BR`. O relatório `PENDING` inclui a quantidade de registros abertos na primeira página e reabertos durante o progresso de outro volume.

### Localizar registros sem uma montagem

Execute `swift test --filter 'batchArchive|cloudCopyRecordArchive'`. Abra **Ajustes → Avançado → Dados locais → Registros neste Mac…** com e sem perfis cadastrados. A tela deve listar as pastas sem abrir as tentativas nem solicitar credenciais. A troca de pasta ou de registro durante a consulta deve interromper a navegação.

`MOUNTLY_PENDING_TEST=192 scripts/smoke.sh pt-BR` inclui os três tipos de lote e a troca de perfis. Os ensaios `--gui pt-BR` de `google_drive_copy_lab.py`, `onedrive_copy_lab.py` e `dropbox_copy_lab.py` localizam uma tentativa preservada sem o perfil e verificam a contagem de autorizações antes da consulta remota. Repita com `en`.

### Comparar uma tentativa com um arquivo local

`swift test --filter 'offlineDocument|cloudCopyRecord'` cobre nomes diferentes, substituição de pasta, arquivo ou registro durante a leitura, cancelamento, mudanças de mesmo tamanho, links e registros em uso. A leitura começa no deslocamento zero e usa no máximo 1 MiB por bloco. Dropbox usa o resumo por blocos de 4 MiB. Os demais serviços usam SHA-256. A operação devolve só o resultado local e não fornece um objeto para autorizar ou repetir o envio.

O leitor recusa os pontos de montagem do aplicativo, discos de rede e arquivos com `SF_DATALESS`. Na [política de leitura de arquivos sem dados do macOS](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/kern_resource.c), aplica `IOPOL_MATERIALIZE_DATALESS_FILES_OFF` na thread de leitura síncrona e restaura a política ao sair, inclusive no cancelamento. O teste confirma a restauração e a preservação do escopo do processo. A navegação do seletor do macOS é independente dessa leitura.

Execute isoladamente para medir o processo. O valor em MiB deve estar entre 8 e 1024. O ensaio confere a leitura integral e recusa aumento de 16 MiB ou mais no pico residente ou na memória física após a operação.

```sh
MOUNTLY_LOCAL_CHECK_MIB=1024 swift test --no-parallel --filter boundedLocalCloudCheck
```

Os ensaios de interface dos três provedores comparam uma edição do mesmo tamanho, recusam um ponto de montagem, interrompem a operação e verificam outra versão sem nenhuma autorização. Nos testes de repouso `idle_s3.py` e `network_benchmark.py`, combine `MOUNTLY_BENCH_OFFLINE_CHECK=1` com `MOUNTLY_BENCH_READ_MIB=64`. A primeira etapa deve recusar o arquivo do próprio volume sem requisições nem bytes. A leitura normal seguinte precisa buscar o arquivo e liberar a conexão durante o repouso.

### Histórico local de lotes do S3

`swift test --filter 'batchArchive|batchHistory|batchRecord|prematureCompletion'` exercita páginas com pastas de recibos, itens desconhecidos e um link simbólico. A verificação mantém o gravador aberto, tenta reaproveitar o nome de uma pasta e confere que o conteúdo local e o contador de requisições continuam intactos. Para renderizar a primeira e a última página sem servidor nem montagem, use `MOUNTLY_PENDING_TEST=192 scripts/smoke.sh pt-BR`. `MOUNTLY_MANAGER_TEST=1 MOUNTLY_REVIEW_PROGRESS=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py` exercita a interface e um lote interrompido em loopback.

Os testes `batchArchive` consultam a raiz sem credenciais, rejeitam trocas de pasta ou registro e variam os campos que identificam o destino. As capturas `s3-batch-archive`, `s3-batch-archive-last` e `s3-batch-archive-page` do ensaio `MOUNTLY_PENDING_TEST=192` cobrem seis pastas, perfis removidos e uma página de lotes. `MOUNTLY_PROFILE_TEST=1 scripts/smoke.sh pt-BR` também tenta excluir uma conexão a partir de uma janela com uma revisão antiga.

Para comparar a seleção de cinco linhas com a lista completa da compilação 95, use processos separados para cada medição. Os relatórios `HISTORY_COST` e `HISTORY_LIST_COST` usam as mesmas unidades e o mesmo número de repetições de `PAGE_COST`. As duas leituras percorrem os metadados do diretório. A seleção mantém os nomes do extremo mais próximo da página e só inspeciona os cinco itens visíveis. O teste cria pastas vazias de nomes aleatórios. O tempo para abrir um lote e verificar seu conteúdo no S3 fica fora da medição.

```sh
for n in 5000 20000; do
  for reference in 0 1; do
    MOUNTLY_HISTORY_COST=$n MOUNTLY_HISTORY_REFERENCE=$reference \
      swift test -c release -Xswiftc -DMOUNTLY_BENCH --filter batchHistoryCost
  done
done
```

### Descarte de uma pendência

Execute `swift test --filter 'pendingDiscard|recoveryQueue'`. Os testes substituem a chamada ao Lixo por uma movimentação entre pastas temporárias. Eles mantêm uma gravação em andamento nos seis protocolos, trocam os arquivos e seus diretórios, alteram uma gravação parcial sem mudar o tamanho e restauram a data de modificação. Também mantêm uma operação de arquivo bloqueada até a leitura da página. `MOUNTLY_COUNT_TEST=2000 scripts/smoke.sh pt-BR` verifica na interface que uma ação local em andamento recusa uma segunda ação no mesmo perfil e permite o trabalho em outra conexão.

### Imagens descartáveis para testes de capacidade

A partir da compilação 217, as provas de capacidade, perda de gravações, pressão no diário, cópia para destino pequeno e M17 com falhas criam imagens APFS pelo `diskutil`. Para repetir em HFS+ nos Macs que ainda oferecem esse formato pelo `hdiutil`, defina `MOUNTLY_LAB_FILESYSTEM=HFS+` apenas no comando desejado. Exemplos com o monitor de recursos ativo

```sh
scripts/capacity.sh
MOUNTLY_LAB_FILESYSTEM=HFS+ scripts/capacity.sh
.build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/finder_space.py
```

A imagem precisa ser nova e ter 48 ou 192 MiB. O teste confere o dispositivo que o macOS acabou de montar, o caminho, o formato, o tamanho, o nome e o UUID do volume. Se perder a identificação, interrompe a execução e evita a ejeção. `finder_space.py` também confere em qual dispositivo abriu o arquivo de preenchimento e escreve no máximo 128 MiB. `.build-fixtures/bin/python -O scripts/test_lab_image.py` simula caminhos e identificadores trocados sem montar discos.

### Perda simulada de gravações locais

`.build-fixtures/bin/python scripts/power_cut.py` cria uma imagem APFS descartável de 192 MiB e oito pendências. Encerra o gravador depois de preparar os bytes, ejeta e remonta o disco. Em outra montagem, simula o desaparecimento e a gravação incompleta do diário, alteração e truncamento dos dados, perda do comprovante, recebimento incompleto e uma transação SQLite interrompida. Um caso íntegro serve como controle.

Na terceira montagem, outro processo exporta os oito arquivos e compara os dados preservados com os encontrados em disco. O teste exige que as duas edições divergentes sejam recusadas sem requisições e que os bytes de todos os diários, comprovantes e arquivos permaneçam intactos. O teste modela os efeitos de escritas perdidas. A ejeção é controlada e não mede o comportamento elétrico de um SSD ou controlador.

### Respostas multipart ambíguas no S3

O Mountly confere o bucket e a chave que o servidor devolve ao [iniciar](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CreateMultipartUpload.html) e ao [concluir](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html) o envio. Sem identidade inequívoca na abertura, ele não envia partes nem tenta cancelar um identificador que pode pertencer a outro cliente. Se faltar a confirmação final, preserve a origem e confira o destino antes de tentar novamente.

No teste com `rclone serve s3` 1.76.1, a resposta inicial usou `InitiateMultipartUpload` em vez de `InitiateMultipartUploadResult`. O leitor admite esses dois nomes somente nessa etapa, com as mesmas exigências para os campos. Teste também esse servidor antes de fechar uma versão.

```sh
MOUNTLY_SYNC_ONLY=1 MOUNTLY_S3_SERVER="$PWD/.build/tools/rclone" .build-fixtures/bin/python scripts/fixtures.py
```

A [listagem de envios](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListMultipartUploads.html) e a [consulta de partes](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListParts.html) usam marcadores diferentes. O cliente exige correspondência byte a byte para os campos de identidade e valida a sequência de páginas. Em uma página final de partes, o MinIO devolveu zero no próximo marcador. O Moto e o RustFS devolveram o número da última parte. O cliente admite as duas formas. Uma página truncada precisa avançar até o número da última parte recebida.

```sh
swift test --filter MultipartListingTests
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_INTEGRITY_ONLY=1 .build-fixtures/bin/python scripts/fixtures.py
```

O servidor de teste devolve dois identificadores no início de uma cópia. Ele falha se receber uma parte ou um pedido de cancelamento. Em três outras tentativas, o cliente abre o diário e consulta as partes antes de pedir o cancelamento. Só na segunda leitura o servidor repete a ETag, repete o identificador ou troca os bytes da ETag por uma grafia Unicode equivalente. Confirme que não houve DELETE e que o diário manteve os bytes verificados.

### Reconexão durante uma decisão no S3

Execute `MOUNTLY_PARTS_TEST=1 .build-fixtures/bin/python scripts/fixtures.py` com Moto e repita com `MOUNTLY_MINIO="$PWD/.build/tools/minio"` antes do comando. O primeiro processo para com três partes enviadas. O segundo revisa o envio, tenta usar a revisão em outra montagem do mesmo perfil e depois na montagem original após reconectar. Ambos os casos devem ser recusados sem consultas ao serviço. Só uma nova revisão permite cancelar. O controlador confere as partes do outro cliente, o objeto publicado e a cópia do diário.

`MOUNTLY_ARCHIVE_TEST=1 .build-fixtures/bin/python scripts/fixtures.py` inclui o simulador de Glacier e o ensaio com Moto. O simulador bloqueia a segunda consulta da versão até a troca de sessão. Essa sequência precisa terminar sem pedido de restauração. Em outro objeto, segura o HTTP 202 depois de aceitar o pedido. O app deve informar que não recebeu confirmação válida. Ao consultar o estado novamente, o objeto deve estar em restauração. O servidor exige quatro pedidos no total, um por caso autorizado, incluindo a resposta perdida e a confirmação tardia. A simulação não usa uma conta comercial da AWS.

Para exercitar a cópia e a lixeira, use `MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_VERSIONS=1 .build-fixtures/bin/python scripts/fixtures.py`. Aplique a revisão da lixeira em outro cliente do mesmo perfil. Depois reinicie a sessão do primeiro cliente e tente tanto a cópia como a movimentação com as decisões antigas. Nenhuma dessas operações pode iniciar uma consulta. Confira que uma revisão nova permite mover para a lixeira e recuperar a versão.

### Retorno com uma versão anterior

`MOUNTLY_OLDER_ORIGIN=1 .build-fixtures/bin/python scripts/fixtures.py` usa Moto. Para repetir com MinIO, acrescente `MOUNTLY_MINIO="$PWD/.build/tools/minio"` antes do comando. São três processos Swift por execução. Os servidores do laboratório são descartáveis e usam a interface local.

1. Substituir 64 KiB em SFTP, FTP, WebDAV, S3 e nos dois modos FTPS. Invalidar a sessão depois da publicação, antes de conferir os bytes. O controlador Python confere que a edição chegou aos seis servidores e recoloca o conteúdo anterior. Nos cinco servidores com arquivos, manter tamanho e data de modificação da edição. No S3, manter as três versões.
2. Reabrir o diário e exportar os bytes originais da edição sem nenhuma requisição ao servidor. Comparar a exportação com a entrada e verificar que os destinos permanecem inalterados.
3. Ler os bytes antigos do servidor. Simular outra montagem do perfil e uma troca de sessão entre confirmação e envio. As duas ações antigas devem falhar antes do acesso remoto. Confirmar de novo e conferir uma única cópia nova, o original, as versões S3, a pendência e uma segunda exportação.

Para repetir a mesma troca antes de liberar uma reserva abandonada, execute `MOUNTLY_CREATE_ROUNDS=2 MOUNTLY_CLAIM_STRESS=4 .build-fixtures/bin/python scripts/fixtures.py`. A pasta de reserva vazia precisa continuar no servidor até uma nova revisão no SFTP, FTP e nos dois modos FTPS.

### Encerramento durante a gravação

```bash
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_CRASH_WRITES=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_INDEX_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro comando compila dois clientes em diretórios de trabalho separados antes de iniciar os cenários. O segundo cliente pode abrir o diário enquanto o primeiro estiver suspenso. Cada compilação tem até dez minutos. Os processos que exercitam gravação e recuperação continuam com o limite de dois minutos por execução. Uma falha indica qual etapa parou e preserva o final da saída do processo no relatório.

A simulação encerra um cliente de teste em 14 pontos de cada substituição SFTP, FTP, FTPS explícito, FTPS implícito e WebDAV e em dez pontos no S3. O processo de teste conduz as transições reais do diário e chama a publicação de `Storage`. Um segundo processo abre a pendência sem montar o volume. O Python confere os bytes exportados, original, backup, temporário, reserva e versões do MinIO conforme a etapa. As reservas de escritas interrompidas permanecem intocadas até descartar o servidor de teste. O caso anterior ao diário mantém o arquivo de entrada sob controle do teste. A interrupção de processo não simula a perda de energia do computador.

Em cinco dos pontos por protocolo com troca de nomes, o processo reaberto também baixa a versão anterior em modo de somente leitura. O servidor compara os 25 arquivos recuperados com a versão anterior e verifica que a operação deixou os arquivos remotos intactos. No ponto anterior à primeira renomeação, o comprovante já existe, mas o arquivo ainda não está em seu nome de backup. O destino local deve continuar ausente.

O segundo comando simula um catálogo S3 de um milhão de chaves e testa a recusa de montagem antes de expor um índice parcial. Também é possível explorar páginas de 60 itens depois da recusa.

### Avisos de edição simultânea

```sh
swift test --filter editorMarkersUseOnlySiblingNames
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_EDITOR_SIGNALS=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_EDIT_SMOKE=1 MOUNTLY_EDITOR_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR
```

O segundo comando usa clientes separados sem montagem. O primeiro prepara uma edição do mesmo tamanho que o original. O segundo cria um marcador depois da primeira consulta. Os seis protocolos diretos testam nomes do Word, Excel e LibreOffice e um documento independente. Os cinco que usam renomeação também recebem marcadores antes e depois do primeiro deslocamento do original. O cliente externo verifica os bytes finais. Repita com `MOUNTLY_THREAD_SANITIZER=1` ou sem `MOUNTLY_MINIO` para exercitar o Moto.

O terceiro comando monta um disco de edição SFTP e prepara os originais. O servidor cria o marcador e o cliente salva uma alteração local. Confira a pausa, a pendência legível, a recusa de repetição automática, uma única cópia com novo nome e a ejeção. Repita com `en` no lugar de `pt-BR`.

### Verificação em dois Macs

1. Crie em cada provedor um destino descartável com um documento, uma subpasta vazia e um arquivo de 4 MiB. Use um perfil separado por Mac. Desative o envio automático e prepare os dois discos offline.
2. Edite o mesmo documento nos dois Macs, preservando o tamanho. Publique no primeiro e tente publicar a revisão antiga no segundo. O segundo deve proteger a edição e oferecer a resolução do conflito. Salve e confira o conteúdo de ambas as cópias.
3. Com rascunhos privados no segundo Mac, suspenda e acorde o primeiro, mude de rede e reconecte. Verifique o disco pelo Finder. Em seguida, use credenciais de teste com validade curta. Confira o erro de autenticação, a legibilidade dos arquivos preparados e a recuperação depois de renovar o acesso.
4. Interrompa o transporte durante a gravação e depois da aceitação pelo servidor. Confira o diário, os hashes das versões e a ausência de reenvio sem confirmação. Use um destino de teste isolado. Não force a ejeção com documentos abertos.
5. Registre a versão do macOS, a configuração do servidor, o protocolo e os resultados, sem segredos nem caminhos pessoais. Verifique o guia de [recuperação](RECOVERY.md) antes da promoção.

## Escala, falhas e pacotes

### Consultas durante a troca de sessão

Execute `.build-fixtures/bin/python scripts/listing_failures.py --session-reads --delay-ms 40`. Cada servidor local recebe a consulta e retém a resposta até o cliente invalidar a sessão ou cancelar a cópia e verificar se o pedido terminou. A espera de dois segundos é uma salvaguarda do teste. Se chegar ao limite, o teste libera o servidor e registra a falha. O ensaio cobre SFTP, FTP, FTPS explícito, FTPS implícito, WebDAV e S3. Nenhum disco precisa ser montado.

Em cada protocolo, confira as oito recusas por mudança de sessão, o cancelamento da cópia de um arquivo (`late-copy`), de uma pasta (`late-folder`) e da consulta de versões (`late-review`), `STALE_PAGES` vazio e a recuperação de todos os nomes e dos bytes do último arquivo. Em SFTP, FTP e nas duas variantes FTPS, a última consulta interrompida deve reutilizar a conexão da listagem anterior. O servidor confere a reutilização. Cada linha `INTERRUPTED` deve indicar `true` e o tempo entre o início da invalidação e a observação do término. A amostragem acontece a cada dois milissegundos apenas no teste. O teste cobre listagem, atributos de um nome presente e de um ausente, índice da imagem, enumeração com verificador, resolução do caminho, explorador e listagem do Finder. O S3 contabiliza separadamente qualquer pedido de continuação da sessão antiga. Adicione `--thread-sanitizer` para repetir com o detector de concorrência.

### Troca de sessão antes da montagem

Em um Mac com as dependências do laboratório, execute os dois comandos abaixo.

```sh
MOUNTLY_PREPARE_RESET=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_EXPLORER_UI=1 .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro simula uma troca de sessão nos seis protocolos diretos em cinco pontos. Ele percorre duas pastas, interrompe após a primeira listagem, na aprovação, antes da primeira cópia ou depois de cada lote. Confira 30 linhas `PREPARE_RESET` com `extra=0`. Cada caso reabre a mesma pasta privada, confere quais originais ficaram salvos e valida o conteúdo. Após a confirmação final, reabrir deve funcionar sem consultas ao servidor. O teste não anexa volumes.

O segundo abre uma sessão de indexação e outra de navegação pelo mesmo perfil S3 em uma aplicação de teste. Simula notificações de suspensão e retorno apenas no processo, confere a invalidação da segunda página e da seleção, mede as consultas durante a espera e verifica a liberação do observador. Repita com `MOUNTLY_LANG=en` ou com MinIO. A validação completa também verifica um disco S3 editável no momento da montagem e a retomada explícita do envio.

### Listagens interrompidas e primeira abertura de pastas grandes

Para FTP, FTPS e FTPS implícito, o teste sem `--catalog` provoca três falhas. Em `abort-twice`, o servidor encerra as duas tentativas com 426. Em `abort-then-torn`, a segunda tentativa termina com 226 e a última linha cortada. Em `torn-success`, a primeira tentativa já contém essa linha cortada. Confira duas, duas e uma consulta, respectivamente, sem entradas nem bytes no cache. A próxima consulta precisa devolver todos os nomes e o último arquivo íntegro. Com `--catalog`, o teste mantém uma única tentativa por transferência interrompida.

Para conferir somente o S3, execute `.build-fixtures/bin/python scripts/listing_failures.py --kind S3`. Além de páginas parciais, o servidor produz repetições na mesma página, com a mesma ou outra versão, e uma repetição entre páginas. Os cenários de criação, remoção, renomeação e cópia exigem que o cliente detecte a ambiguidade na primeira listagem, mantenha o diário e não envie nenhuma requisição de alteração. A listagem completa seguinte deve funcionar. No laboratório com dois processos, uma falha inclui a quantidade de chaves e de nomes distintos na última página pequena. Esse diagnóstico usa os nomes ASCII sintéticos do teste e só existe em depuração.

O primeiro laboratório usa os pré-requisitos das integrações locais e exige uma sessão gráfica para `--mount`. Use o build Debug para os certificados temporários dos dois servidores FTPS. Os serviços escutam apenas em loopback.

```sh
.build-fixtures/bin/python scripts/listing_failures.py --mount --delay-ms 80
.build-fixtures/bin/python scripts/listing_failures.py --skip-build --count 100000 --mount --delay-ms 80
.build-fixtures/bin/python scripts/listing_failures.py --skip-build --count 100000 --kind FTPS --mount --repeat 15
MOUNTLY_COLD_FOLDER=100000 MOUNTLY_COLD_WAITS=0,500,1000 swift test --filter coldLocalDirectory
```

O SFTP interrompe a enumeração com erro e fecha a conexão em outra tentativa. FTP e os dois modos FTPS informam uma falha no canal de dados, depois enviam o fim de transferência com sucesso apesar do nome cortado. WebDAV e S3 interrompem o corpo HTTP, devolvem XML incompleto e indicam resposta parcial no status, no cabeçalho ou no fim de uma transferência em blocos. No S3 essas falhas começam na segunda página. O servidor também troca o prefixo, delimitador ou token de continuação. Por fim, cada serviço HTTP responde ao primeiro pedido do arquivo com status 200 e um intervalo incompatível.

Cada listagem recusada precisa deixar o índice vazio. A mesma instância tenta uma operação nova e confere os nomes recebidos. Com `--mount`, o laboratório confere ainda a pasta no volume, copia 64 KiB e compara os bytes depois da ejeção. O teste falha na primeira divergência. As leituras adicionais por `readdir` e `FileManager` servem para registrar a diferença. Nenhuma exclui o erro inicial.

O último comando cria uma imagem local de leitura com nomes sintéticos, sem rede externa. A lista `MOUNTLY_COLD_WAITS` determina o atraso adicional em microssegundos para cada leitura da imagem local em uma montagem. O relatório separa a montagem com conferência e a consulta subsequente pelo `FileManager`.

A verificação considera o [intervalo HTTP](https://www.rfc-editor.org/rfc/rfc9110.html#section-14.4), os [resultados de PROPFIND](https://www.rfc-editor.org/rfc/rfc4918.html#section-9.1), os campos de [ListObjectsV2](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html) e os [cabeçalhos e campos finais na libcurl](https://curl.se/libcurl/c/curl_easy_header.html).

### Conversão de exFAT para HFSX

Use uma sessão gráfica do macOS, a partir da raiz do repositório. Os comandos criam dados descartáveis. O ensaio de duas pastas largas usa imagens esparsas sem a troca de diretório. A troca completa no MinIO e o ensaio do menu com SFTP exigem APFS com pelo menos 65 GiB livres no volume temporário.

```sh
MOUNTLY_UPGRADE_TEST=1 python3 scripts/test_resources.py -- swift test --no-parallel --filter 'mirrorLegacyDiskOntoANewFilesystem|diskFormatInspection|conversionReview|conversionUsesLast|convertedHiddenRecords|upgradingPreserves'
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_EXPAND_TEST=1 MOUNTLY_FORMAT_UPGRADE=1 .build-fixtures/bin/python scripts/fixtures.py
for lang in pt-BR en; do
    MOUNTLY_EDIT_SMOKE=1 MOUNTLY_LEGACY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py "$lang"
done
```

- **Duas raízes.** Os dois mapas exFAT contêm 1.024 entradas. Uma das raízes usa a pasta virtual. A comparação inclui um arquivo oculto com atributos, diretório vazio, nomes acentuados, anexos, registros AppleDouble brutos, renomeação e remoção. A troca de um único atributo deve invalidar o resumo do disco.
- **Vários processos.** O MinIO fornece a base inicial de 32 GiB. A partir da segunda abertura, a credencial é inválida. A rotina encerra um processo antes da troca, altera uma cópia de trabalho e adiciona um envio pendente em fases distintas. Cada falha deve preservar o conteúdo da pasta original. Uma execução completa reabre a nova base, confere o conteúdo do servidor e extrai o pacote de recuperação com `aa`.
- **Menu.** O app de teste monta um disco antigo em SFTP e separa uma edição enviada de um rascunho. Ao desligar o servidor, o ensaio executa o comando do menu e fornece as respostas ao alerta sem mostrar uma janela ao usuário. Primeiro cancela, depois confirma e repete a consulta ao formato. Exige o mesmo perfil e zero requisições na reabertura.
- **Compatibilidade.** O mapa `hfsxFromExFATV1` usa a precisão de dois segundos dos originais exFAT na comparação rápida. A imagem preserva as datas remotas exatas. Mapas com identificadores ambíguos são recusados. O registro do estado original permanece separado da cópia em HFSX.

### Edição em pastas grandes

Para testar sem credenciais pessoais, use uma sessão gráfica do macOS. Execute os comandos a partir da raiz do repositório após preparar o ambiente de testes. Acompanhe o [consumo de recursos durante as montagens](#acompanhamento-de-baterias-longas-no-mac).

```sh
MOUNTLY_NATIVE_EDIT=1 python3 scripts/test_resources.py -- swift test --filter 'expandPrivateEditableImages|mountedEditRequiresIndependentFileAndRealParents'
MOUNTLY_PARALLEL_EDIT=100000 MOUNTLY_PARALLEL_ROUNDS=10 python3 scripts/test_resources.py -- swift test --skip-build --filter parallelEditableDirectory
.build-fixtures/bin/python scripts/docker_lab.py --mounted --wide
.build-fixtures/bin/python scripts/docker_lab.py --mounted --wide --interrupt-after-eject
```

O primeiro comando monta imagens esparsas de teste em HFSX e exFAT. O ensaio copia de uma base com 32 GiB adicionais para outra com 64 GiB, ejeta, reabre e confere a árvore. Inclui arquivos vazios, um arquivo com etiqueta, *resource fork* e atributo personalizado, renomeação e exclusão. Também exercita a recusa de caminhos com links. Ele não instala a cópia ampliada. Para validar a operação inteira com troca e reversão, o ensaio de ampliação da bateria de lançamento exige 129 GiB livres.

No segundo comando, cada rodada usa dois leitores por API (`FileManager`, `readdir` e `getattrlistbulk`), uma prévia de alterações e uma gravação que conserva o tamanho do arquivo. Os leitores conferem cada nome, inclusive repetições. O ensaio exige sobreposição das leituras e da escrita, verifica os bytes de cada rodada e reabre a imagem desconectada.

Para verificar o crescimento de um disco vazio, execute o comando abaixo com a autorização de automação do Finder já concedida ao processo de teste. Sem a variável `MOUNTLY_FINDER_NATIVE`, a cópia usa o gerenciador de arquivos do sistema. O teste usa uma pasta própria, mantém a área de transferência intacta e pode reproduzir o som normal de conclusão de uma cópia.

```sh
MOUNTLY_FINDER_NATIVE=1 MOUNTLY_GROW_EDIT=4096 python3 scripts/test_resources.py -- swift test --filter pasteLargeFolderOnEmptyEditableDisk
```

Na entrada, o Finder copia uma pasta do Mac para a raiz de um disco de edição vazio. O teste compara os nomes em 48 listagens simultâneas e confere o resultado da revisão. Após a ejeção, monta a mesma base e camada de alterações, copia a pasta para outro destino local e compara cada arquivo com a origem. Preserve os originais ao investigar qualquer divergência.

Os dois comandos com `docker_lab.py` requerem Docker. Em cada protocolo, o cliente Linux prepara nomes longos no servidor descartável e grava durante a publicação do Mac. São conferidos o disco de leitura, o disco com edição, as duas versões do conflito, a reabertura sem servidor e os atributos de uma cópia recuperada. A opção `--interrupt-after-eject` encerra o primeiro processo após a ejeção e antes de registrar a conclusão. A próxima montagem precisa pedir revisão.

Para repetir a medição de repouso após a edição em discos ocultos, evite montar outros volumes durante as amostras. O teste usa observadores automáticos em discos alternados e cria um rascunho local nos demais. As contagens incluem o processo do Mountly.

```sh
MOUNTLY_BENCH_TAG=Edit290 MOUNTLY_BENCH_REQUIRE_QUIET=1 MOUNTLY_BENCH_COUNTS=1,5,10 \
  MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_AUTO=mixed \
  MOUNTLY_BENCH_HIDDEN=1 MOUNTLY_BENCH_WARMUP=35 .build-fixtures/bin/python scripts/network_benchmark.py 60
```

Os mapas antigos mantêm seus setores e a pasta virtual original, se houver. Um mapa HFSX gravável inclui as páginas de metadados e ambos os cabeçalhos dentro do arquivo de estado com verificação de integridade. Versões antigas do programa que esperam um mapa exFAT recusam esse disco. A expansão cria uma base nova e compara o conteúdo após remontá-la. A imagem só de leitura pode descartar seu índice temporário ao ejetar.

### Listagem simultânea em discos locais

O ensaio com o Mountly alterna seis leitores entre `FileManager`, `readdir` e `getattrlistbulk`. Cada leitor abre seu próprio descritor. Ele verifica todos os nomes, inclusive repetições e omissões que não aparecem na contagem final. A consulta em lote confere também dispositivo, tipo e tamanho. A montagem deve terminar sem leitura de conteúdo no servidor.

```sh
MOUNTLY_COLD_NESTED=1 MOUNTLY_COLD_FOLDER=100000 MOUNTLY_COLD_API=mixed \
  MOUNTLY_COLD_READERS=6 MOUNTLY_COLD_REPEATS=20 swift test --filter coldLocalDirectory
.build-fixtures/bin/python scripts/crypt_fixture.py --mount --wide
```

O segundo comando usa um cofre local de teste e 16.385 nomes. Ele exige HFSX, confere o conjunto de nomes e verifica que o Mountly não criou páginas temporárias do catálogo em claro nem guardou conteúdo no cache persistente. A conferência de uma ordem diferente usa apenas memória nesse modo.

O controle independente abaixo compila um leitor sem `MountCore`. Cria um arquivo de imagem novo de 256 MiB, escreve nomes com as ferramentas do sistema, ejeta e remonta em leitura. Confere o caminho, o dispositivo e o identificador do volume antes da ejeção. O controle não usa credenciais, a área de transferência ou volumes do usuário.

```sh
.build-fixtures/bin/python scripts/test_resources.py -- \
  .build-fixtures/bin/python scripts/catalog_control.py --format HFSX --format ExFAT \
  --count 100000 --rounds 80
```

Os dois formatos são opcionais para diagnóstico. Sem argumentos, o controle só testa HFSX. A opção `--format` aceita ainda `HFS+` e `APFS`. O comando termina com erro se uma única listagem divergir. O controle exFAT já reproduziu a falha do sistema neste Mac. Não repita até obter um resultado favorável. Registre a versão do macOS, o formato, a quantidade de itens e o total de erros de cada API.

### ZIP entre volumes do Finder

Com os mesmos pré-requisitos do teste de cópia, use os dois comandos abaixo.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=archive \
  .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=archive MOUNTLY_FINDER_GUARD=1 \
  MOUNTLY_FINDER_DAV_QUOTED=1 .build-fixtures/bin/python scripts/fixtures.py
```

O `ditto` lê uma pasta de um disco HFSX, escreve o ZIP no volume de rede e o extrai ali. O ensaio confere a saída de erro de cada execução do `ditto`, que pode terminar com código zero mesmo quando não consegue aplicar as permissões. Depois da ejeção, uma nova imagem abre o ZIP e copia a árvore extraída de volta ao Mac. Os ensaios com e sem proteção usam respectivamente o catálogo paginado e o comum no retorno. O verificador abre o ZIP diretamente no servidor, confere o CRC e compara cada arquivo, a pasta vazia, acentos, símbolos e o item oculto. Com proteção, a recusa de limpeza deve preservar os registros auxiliares de `__MACOSX` com os bytes exatos do arquivo compactado.

Para reproduzir o pedido do fim de um arquivo antes de o macOS reabri-lo para aplicar as permissões, use o teste abaixo. O cliente fala com o serviço local de um volume de teste sem precisar montá-lo.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=archive-suffix \
  .build-fixtures/bin/python scripts/fixtures.py
```

Em cada protocolo, o cliente publica um arquivo temporário de 4.194.305 bytes e renomeia na mesma pasta. Em `Extract`, fecha a conexão após os primeiros 144 KiB e pede o restante antes de solicitar outro bloqueio. A resposta precisa conter exatamente os bytes solicitados. Em `Pending`, mantém a conexão de leitura aberta e pede o novo bloqueio por outra conexão. Em ambos os casos o bloqueio deve permitir só os metadados. A tentativa de trocar o conteúdo tem de retornar HTTP 412 e deixar uma cópia local verificável. O ensaio também recusa a remoção do original. O verificador externo compara os bytes do servidor e da edição recuperada.

O ensaio usa as chamadas normais de arquivo de outro processo. As janelas do Utilitário de Compressão e uma operação física de arrastar continuam no roteiro interativo.

### Busca no disco de edição

```sh
swift test --filter 'editSearch|editBatch|pendingAttributes|searchFilter|offlineIndexSearch'
lab=.build-fixtures/bin/python
MOUNTLY_HFS_CLOCK=1 "$lab" scripts/test_resources.py -- swift test --no-parallel --filter 'hfsCatalogDate|hfsMountedDates'
"$lab" scripts/test_resources.py -- "$lab" scripts/large_catalog.py --configuration debug --mount --edit-search --count 2048
"$lab" scripts/test_resources.py -- "$lab" scripts/large_catalog.py --configuration debug --mount --edit-search --count 2048 --distinct-dates
"$lab" scripts/test_resources.py -- "$lab" scripts/large_catalog.py --mount --edit-search --count 100000 --repeat 3
"$lab" scripts/test_resources.py -- "$lab" scripts/large_catalog.py --mount --edit-search --count 100000 --distinct-dates
MOUNTLY_EDIT_SMOKE=1 "$lab" scripts/network_benchmark.py pt-BR
MOUNTLY_EDIT_SMOKE=1 "$lab" scripts/network_benchmark.py en
```

O teste `hfsMountedDatesMatchTheOfflinePreview` monta uma imagem HFSX com 140 originais disponíveis offline. Ele compara as datas do catálogo com as de `lstat`, grava uma edição de mesmo tamanho, ejeta, remonta e confere os bytes de cada arquivo e de cada original. A prévia e a comparação integral devem concordar antes e depois. Os casos incluem a ausência de data, segundos anteriores a 1970, frações de segundo e o limite superior de datas do HFSX.

Sem `--distinct-dates`, o servidor da busca omite `LastModified`. O ensaio encerra o serviço ao completar a listagem e cria um rascunho. Exija um único candidato, `São Paulo/Revisão.txt`, e zero leituras de conteúdo. Em depuração, uma segunda edição registrada preserva tamanho e data e precisa continuar visível.

Para conferir a última página de uma busca por tipo em um catálogo de um milhão de objetos, execute `"$lab" scripts/test_resources.py -- "$lab" scripts/large_catalog.py --count 1000000`. A linha `FILTERED_INDEX` separa o tempo de busca no índice pronto da construção inicial. O teste também exige zero pedidos e zero bytes adicionais nas buscas, incluindo na pasta atual. Os ensaios em português e inglês usam nomes fictícios e geram prévias nas larguras de 335 e 368 pontos.

O servidor S3 de teste encerra a escuta ao entregar a última página. O teste cria e renomeia um documento local, recusa a seleção antiga, chega à última página da busca por extensão e encontra o documento pelo caminho sem acentos. Confere o conteúdo local e exige zero novas requisições e zero bytes de rede durante a busca. A linha `EDIT_SEARCH` registra tempo por consulta, CPU e variação da memória física e do pico de RSS. O pico inclui a preparação do volume.

A linha `EDIT_REVIEW count` registra o tempo da varredura de metadados, CPU em microssegundos e variações de memória física e do pico de memória residente em bytes. A linha `EDIT_SEARCH` separa busca e paginação. As duas medições começam após a montagem. Compare sempre o mesmo número de arquivos e o mesmo tipo de disco. Em depuração, o ensaio também substitui um arquivo de um byte e restaura a data anterior. A fila de edição deve forçar a revisão desse arquivo e manter o evento depois da conferência do SHA-256.

Em depuração, o teste mantém a busca parada durante a revisão de um arquivo. Cancela a consulta e exige que uma nova tentativa termine. No sentido inverso, interrompe a leitura inicial da lista de alterações com uma pasta aberta. A busca e a revisão de um único arquivo precisam terminar antes de liberar a pasta. Também registra duas edições sucessivas no mesmo caminho e exige que a lista antiga seja recusada. Depois de cancelar uma leitura e repetir a consulta, o identificador da edição mais recente deve continuar na fila. O ensaio SFTP remonta um disco após desligar o servidor e confere a seleção de um rascunho local nas duas traduções.

### Índice temporário em SFTP, FTP, FTPS e WebDAV

Execute com os servidores descartáveis de `scripts/listing_failures.py`. O S3 usa o laboratório próprio abaixo.

```sh
lab=.build-fixtures/bin/python
"$lab" scripts/listing_failures.py --catalog --mount --changed --interrupt --cold --item-faults --delay-ms 40 --count 20053
"$lab" scripts/listing_failures.py --catalog --mount --changed --cold --fallback --delay-ms 10 --count 8065
"$lab" scripts/listing_failures.py --catalog --mount --kind FTP --release --delay-ms 80 --count 1000000 --idle 60
"$lab" scripts/listing_failures.py --catalog --mount --kind SFTP --kind WebDAV --release --delay-ms 80 --count 1000000
"$lab" scripts/listing_failures.py --catalog --mount --kind FTPS --kind FTPS-Implicit --optimized-lab --delay-ms 80 --count 1000000
```

A primeira execução simula um corte, um cancelamento e uma troca de sessão com a listagem em andamento. Após remontar, ela verifica cada nome uma única vez, limpa a validade da listagem, copia o último arquivo de 65.536 bytes pelo disco local e confere o destino após ejetar. A última consulta altera o tamanho anunciado ou o ETag e deve impedir uma leitura com metadados antigos. `--item-faults` injeta respostas incorretas para o arquivo consultado, inclusive um segundo diferente durante o mesmo minuto em SFTP. Na segunda execução, `--fallback` exige que o Mountly volte à listagem completa diante de um servidor sem suporte à consulta individual. `--cold` força a primeira consulta após o descarte da listagem. Sem essa opção, o ensaio usa uma validade longa para separar o custo da cópia. `--delay-ms` adiciona uma espera no servidor. Não representa a latência de cada pacote.

`--optimized-lab` usa compilação de testes otimizada em uma pasta separada. A confiança na autoridade certificadora descartável de FTPS fica restrita ao laboratório em loopback. `--release` usa a configuração normal de produção. `swift test --filter 'pagedFTP|pagedDAV|catalogTransferBoundaries|strictSingleCatalogRows|catalogDAVPointQuery|catalogSSHTimeAndSize'` cobre recortes de linhas, XML, danos em um bloco temporário, nomes repetidos em páginas diferentes e limites de itens.

### Catálogo S3 em disco

O simulador atende apenas em loopback. O ensaio lê as entradas do volume com `readdir` e confere cada número em um mapa de bits, detectando nomes repetidos ou ausentes. O teste compara o conteúdo de dez amostras e copia um arquivo pelo volume. Também baixa uma cópia verificada pelo Mountly. Para a montagem real é necessária uma sessão gráfica do Mac.

```sh
.build-fixtures/bin/python scripts/large_catalog.py --count 1000000 --mount --repeat 3
.build-fixtures/bin/python scripts/large_catalog.py --skip-build --count 1000000 --mount --flat
.build-fixtures/bin/python scripts/large_catalog.py --skip-build --count 1000000 --mount --idle 60 --ssd
.build-fixtures/bin/python scripts/large_catalog.py --skip-build --count 100000 --distinct-dates --delay-ms 30
.build-fixtures/bin/python scripts/large_catalog.py --skip-build --tree
.build-fixtures/bin/python scripts/large_catalog.py --skip-build --faults
```

`--flat` conserva uma única pasta grande. `--ssd` configura o cache persistente de conteúdo para verificar a independência do índice. `--tree` monta um volume vazio e uma árvore com grupos, chaves Unicode e uma pasta vazia. Também lê diretamente das imagens os endereços exFAT e HFSX e confere pedidos que abrangem dois arquivos, espaço de preenchimento e páginas distintas. `--faults` injeta corte de página, cursor repetido, colisão, contagem divergente, falta de versão, cancelamento, mudança de sessão e alterações do objeto durante o download. Os testes Swift também corrompem uma página local em Debug.

O índice usa [ListObjectsV2](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html). As operações sobre uma seleção conferem os arquivos com [HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html). Para verificar nomes, o Mountly limita o [cache da tabela temporária](https://www.sqlite.org/pragma.html#pragma_cache_spill). Os formatos seguem a [especificação do exFAT](https://learn.microsoft.com/en-us/windows/win32/fileio/exfat-specification) e a [nota técnica TN1150 da Apple sobre HFS Plus e HFSX](https://developer.apple.com/library/archive/technotes/tn/tn1150.html).

### Catálogos grandes

O catálogo em blocos e a listagem comum usam o mesmo calendário da conexão. `swift test --filter 'unixListing|pagedFTPDirectory'` inclui uma listagem de 6.500 nomes em Tóquio, atravessando a virada do ano e mais de um bloco. Confira também o descarte dos links simbólicos, o horário de verão, os perfis antigos e a restauração dos modelos de conexão. Um horário repetido na volta do horário de verão pode representar dois instantes. Não use a data sozinha para autorizar uma alteração.

Para conferir o ano e o minuto de cada item no FTP e SFTP, gere 30 mil horários distintos. O servidor e o cliente do teste usam UTC para evitar ambiguidade na volta do horário de verão. A primeira execução compila os testes em modo otimizado. O arquivo final de 64 KiB deve ser legível e ter o conteúdo esperado. Remova `--vary-dates` para comparar com uma data repetida.

```sh
.build-fixtures/bin/python scripts/catalog_lab.py --kind FTP --count 30000 --vary-dates --repeat 3
.build-fixtures/bin/python scripts/catalog_lab.py --kind SFTP --count 30000 --vary-dates --repeat 3 --skip-build
swift test --filter unixListing
```

O teste de calendário fixa o instante e o fuso para reproduzir a meia-noite de 1º de janeiro, um servidor adiantado, fevereiro em anos bissextos e uma hora inexistente durante a troca de fuso. Nas listagens sem ano, o Mountly escolhe a ocorrência mais recente até 36 horas à frente do relógio de referência. A tolerância acomoda a diferença de calendário entre cliente e servidor. Uma data com ano explícito conserva o ano informado. Uma data impossível fica sem horário confiável. Os blocos do mesmo catálogo usam uma referência comum.

Os comandos abaixo geram diretórios com 100 mil entradas. Os dois primeiros usam FTP e WebDAV em loopback. O modo `--short` simula espaço para somente mais 4.096 entradas no índice e verifica que o catálogo incompleto não ficou em cache.

```sh
.build-fixtures/bin/python scripts/catalog_lab.py --mount --delay-ms 80 --repeat 3
.build-fixtures/bin/python scripts/catalog_lab.py --short --delay-ms 80
MOUNTLY_LOCAL_TEST=1 MOUNTLY_MANY_MOUNT=1 MOUNTLY_FAST_TEST=1 MOUNTLY_OPEN_MS=15 .build-fixtures/bin/python scripts/scale.py
```

A enumeração falha se o volume precisar buscar conteúdo remoto para listar o diretório, se alguma resposta de imagem falhar ou se a ponte deixar de reutilizar conexões. O verificador compara todos os nomes com o catálogo e aceita ordens diferentes. Depois de um erro, ele registra o resultado de `readdir`, de `getattrlistbulk` e de outra chamada ao `FileManager`. A rodada mantém a falha inicial mesmo se as leituras de diagnóstico passarem. Os tempos de enumeração e cópia excluem a validação dos nomes. Use `--kind FTP` ou `--kind WebDAV` para medir um transporte. Cada processo Swift em Release informa o pico RSS antes e depois da listagem. O atraso afeta a listagem FTP e as requisições WebDAV. O tempo de montagem no primeiro ensaio parte do catálogo em memória. A cópia de 64 KiB feita pelo FileManager é conferida após a ejeção. No terceiro ensaio, o tempo de montagem inclui a consulta SFTP. Não extrapole a vazão para um provedor comercial.

O modo de montagem mede as conexões HTTP locais abertas pelo cliente de imagem do macOS e o total de requisições. A listagem completa precisa reutilizar as conexões. O ensaio interrompe a sequência se o número de conexões abertas ultrapassar o limite. Use `--repeat 24` para reproduzir a rodada longa, mantendo os 100 mil nomes.

Para testar o S3 com MinIO em vez de Moto, indique o binário local na variável MOUNTLY_MINIO. Os caminhos abaixo são exemplos. Defina MOUNTLY_LINK_TEST apenas se a AWS CLI estiver instalada em um dos caminhos suportados. O teste usa o endpoint e as credenciais temporárias do MinIO.

```sh
MOUNTLY_VERIFY_IMAGE=1 swift test --filter verifyImage
MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR
MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py en
MOUNTLY_AUTO_SMOKE=1 MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py pt-BR
MOUNTLY_AUTO_SMOKE=1 MOUNTLY_EDIT_SMOKE=1 .build-fixtures/bin/python scripts/network_benchmark.py en
scripts/smoke.sh pt-BR
scripts/smoke.sh en
scripts/recovery.sh
MOUNTLY_MINIO="$(command -v minio)" MOUNTLY_RCLONE="$(command -v rclone)" \
  MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_LINK_TEST=1 MOUNTLY_LOCAL_TEST=1 MOUNTLY_MOUNT_TEST=1 MOUNTLY_QUICKLOOK_TEST=1 \
  .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_LOCAL_TEST=1 MOUNTLY_LOCAL_STREAM=1 MOUNTLY_SCALE_MOUNT=1 MOUNTLY_MANY_MOUNT=1 MOUNTLY_OPEN_MS=15 \
  .build-fixtures/bin/python scripts/scale.py "$(command -v rclone)"
MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_COUNTS=1,5 MOUNTLY_BENCH_TAG=Local4 \
  .build-fixtures/bin/python scripts/network_benchmark.py 40
scripts/dmg.sh
```

- O teste de montagem salva por cima de um arquivo temporário em cada protocolo gravável e relê diretamente pelo cliente remoto. A suíte também simula um servidor WebDAV que corta a resposta, troca a versão ou anuncia um intervalo errado.
- Com `MOUNTLY_WRITE_DISK_TEST=1`, a suíte abre discos de edição em diretórios temporários e compara os arquivos locais e remotos após três montagens por protocolo. A última usa credenciais inválidas e verifica se o contador de requisições permanece em zero. O ensaio de interface com `MOUNTLY_EDIT_SMOKE=1` confere a publicação seletiva e encerra o servidor SFTP isolado antes de remontar o disco e comparar os arquivos.
- Com `MOUNTLY_AUTO_SMOKE=1`, o ensaio de edição testa o observador, a pausa, o adiamento por operação em primeiro plano, os filtros, o envio de uma versão após salvamentos sucessivos e a falha com o servidor desligado. O servidor confere o conteúdo final e as versões de segurança. O diário do teste fica em uma pasta temporária.
- A recuperação termina deliberadamente um processo de teste em cada fase e relê o diário em outro processo. Os arquivos ficam em um diretório temporário.
- O teste de escala usa um arquivo esparso de 100 GiB, outro de 128 MiB e uma listagem sintética de 100 mil nomes. O teste montado confere os grupos de pastas, as leituras e o bloqueio de escritas pelo caminho virtual. A opção `MOUNTLY_OPEN_MS` acrescenta um atraso a cada abertura de arquivo SFTP. Para medir sem atraso, omita a opção. A leitura sequencial montada verifica o tamanho e os marcadores no início, no meio e no fim do arquivo. Sem as variáveis de montagem, mede somente o núcleo. Sem o argumento de caminho do rclone, não executa a comparação.
- Para medir 24 discos de edição ocultos, metade com envio automático, execute `MOUNTLY_BENCH_TAG=Mixed24 MOUNTLY_BENCH_REQUIRE_QUIET=1 MOUNTLY_BENCH_COUNTS=24 MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_AUTO=mixed MOUNTLY_BENCH_HIDDEN=1 MOUNTLY_BENCH_WARMUP=45 .build-fixtures/bin/python scripts/network_benchmark.py 1800`. A compilação de medição usa uma pasta separada. Compare as duas amostras de CPU, memória, despertares e tráfego do processo em `.build/benchMixed24.log`. Com `MOUNTLY_BENCH_REQUIRE_QUIET=1`, o script falha após a ejeção se faltar uma amostra, se o intervalo for menor que o solicitado ou se houver tráfego remoto. A saída do script inclui as categorias agregadas de memória do `vmmap`. A variável de ocultação do laboratório só afeta essa compilação. O formulário de conexão oferece a mesma opção por disco.
- Execute `MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_ACCESS_LAB=1 .build-fixtures/bin/python scripts/fixtures.py` para comparar os acessos do sistema a dois PDFs de teste. O ensaio monta um disco visível e outro oculto, confere a opção de montagem, executa `mdls` e `qlmanage` e valida a leitura dos bytes.
- Para medir o repouso após edições, use `MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_COUNTS=5 MOUNTLY_BENCH_TAG=Edit5 .build-fixtures/bin/python scripts/network_benchmark.py 40`. O app salva um rascunho local por disco antes da amostra. Acrescente `MOUNTLY_BENCH_OFFLINE=1` para baixar os originais antes de medir.
- Para medir cinco observadores em repouso sem rascunhos, use `MOUNTLY_BENCH_TAG=Auto7 MOUNTLY_BENCH_COUNTS=5 MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_OFFLINE=1 MOUNTLY_BENCH_AUTO=1 .build-fixtures/bin/python scripts/network_benchmark.py 43`.
- O teste de repouso mantém uma ou mais montagens SFTP em loopback. Os eventos de listagem do servidor são registrados. Evite criar outras montagens durante a amostra para reduzir o efeito das sondagens do sistema. A variável MOUNTLY_BENCH_COUNTS aceita uma lista crescente de tamanhos, como 1,5,10.
- Para medir 43 s com um disco, 43 s com cinco e 30 minutos com dez, use `MOUNTLY_BENCH_TAG=V1Idle MOUNTLY_BENCH_COUNTS=1,5,10 MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_OFFLINE=1 MOUNTLY_BENCH_AUTO=1 MOUNTLY_BENCH_LAST_SECONDS=1800 .build-fixtures/bin/python scripts/network_benchmark.py 43`. O servidor registra leituras e listagens. O tempo da amostra exclui preparação e ejeção.
- O DMG usa a versão e a arquitetura da compilação local. O script verifica a imagem e grava um SHA-256 em dist. A verificação da imagem não substitui a notarização.

### Medir o aplicativo instalado

Com uma única instância aberta, use `swift scripts/observe_app.swift 720 60`. O primeiro número é a duração em segundos e o segundo é o intervalo das amostras. Omitir o intervalo coleta apenas o início e o fim. O observador roda em outro processo, consulta contadores do macOS e termina com erro se o processo acompanhado mudar. Ele não abre o menu, as conexões nem os volumes. Anote separadamente quantos volumes estão montados e se houve atividade de outros aplicativos.

Cada linha mostra a CPU acumulada desde o início da janela em segundos e em porcentagem de um núcleo, o custo físico do processo em MiB, o RSS e o maior custo físico desde a abertura do aplicativo. O RSS inclui páginas mapeadas que podem ser compartilhadas. Os demais valores são diferenças desde a primeira amostra, com despertares, bytes de leitura e gravação em disco, gravações lógicas e entradas de páginas. Esses números abrangem somente o processo principal. O Finder, os serviços de montagem do macOS e os programas externos têm custos próprios.

Para observar também os processos do macOS que atendem aos discos locais, use `python3 scripts/observe_images.py 5 30` com cinco discos por 30 segundos. O primeiro argumento deve ser o total de discos locais do Mountly desse usuário. O programa verifica o formato do endereço de cada imagem, o proprietário, o processo e o conjunto de discos nas duas amostras. Não imprime endereços nem nomes. A saída traz a soma das colunas `MEM` e `CMPRS` de `top`, o RSS de `ps` e a diferença de tempo de CPU. Não some essas colunas entre si. A CPU de cada serviço é arredondada em centésimos de segundo. Uma diferença zero significa que o contador visível não avançou.

### Repouso após ler um arquivo

Com as dependências e o pacote de teste preparados, execute os dois ensaios em série. Eles usam serviços de teste em loopback, uma compilação otimizada com `MOUNTLY_BENCH`, um disco local oculto por vez e um verificador externo de SHA-256. A leitura de 128 MiB passa pelo arquivo montado. Cada bloco de 1 MiB tem uma identificação diferente. O verificador precisa obter o conteúdo inteiro e a origem precisa atender à leitura.

```sh
(
  set -eu
  export MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_HIDDEN=1 MOUNTLY_BENCH_COUNTS=1
  export MOUNTLY_BENCH_READ_MIB=128 MOUNTLY_BENCH_CYCLES=1 MOUNTLY_BENCH_WARMUP=35
  export MOUNTLY_BENCH_REQUIRE_QUIET=1 MOUNTLY_BENCH_REQUIRE_RELEASED=1
  for lab in idle_s3 network_benchmark
  do
    MOUNTLY_BENCH_TAG="$lab" .build-fixtures/bin/python "scripts/$lab.py" 60 >".build/$lab.log" 2>&1
    python3 scripts/idle_report.py ".build/$lab.log" --cycles 1 --volumes 1 --released --json
  done
)
```

`LOAD` mostra o custo antes e após a leitura, o pico do processo, os bytes mantidos em blocos na RAM e o tráfego recebido. A espera de 35 s inclui o prazo padrão de 30 s da sessão. `IDLE` mede somente a janela posterior à espera. Os servidores HTTP persistente e SSH registram a abertura e o encerramento das conexões com o mesmo relógio monotônico do aplicativo. A opção `MOUNTLY_BENCH_REQUIRE_RELEASED=1` rejeita conexões presentes no início, abertas durante o intervalo ou ainda presentes no fim, inclusive conexões breves entre as amostras. Ela também exige contadores de canais e blocos zerados nas duas pontas. `--released` confere os contadores guardados no relatório. A checagem independente das conexões acontece no servidor durante o ensaio. A liberação dos blocos não exige que o alocador devolva todas as páginas imediatamente ao macOS.

Para repetir quatro vezes no mesmo processo, use `MOUNTLY_BENCH_COUNTS=1,1,1,1` e `--cycles 4`. A coluna `peak` acumula o maior valor desde a abertura do processo. Em SFTP, `MOUNTLY_BENCH_OPEN_MS=15` acrescenta 15 ms a cada abertura do arquivo no servidor. O parâmetro opcional `MOUNTLY_BENCH_WINDOWS=512,0,0,512` alterna a janela fixa de 512 KiB e a leitura automática nas quatro montagens. O tempo em `LOAD` inclui a verificação externa. `cpu_us` acompanha só o processo do Mountly. Não use esses ensaios para estimar a taxa de uma ligação pela internet.

O relatório `SSH_READ` conta as aberturas do arquivo e soma os intervalos efetivamente lidos no servidor SFTP em cada montagem. `served` inclui dados que a biblioteca SSH pode pedir à frente. `repeated` mede quantos bytes foram servidos mais de uma vez. `received` conta o conteúdo que chegou ao Mountly. O ensaio rejeita lacunas, leituras fora do arquivo e aberturas sem uma cópia correspondente. Os totais não incluem o custo dos cabeçalhos de rede.

A verificação de versão em `scripts/verify-release.sh` faz uma leitura de 64 MiB em cada serviço e exige 8 s de repouso após os 35 s de espera. O teste falha se o conteúdo não conferir, faltar uma amostra, houver tráfego remoto ou restarem conexões ou blocos em cache. Os tempos de leitura, CPU e memória ficam no relatório para comparar entre execuções.

### Intervalos pequenos no SFTP

O ensaio abaixo lê 18 intervalos de um arquivo de 1 MiB, entre 1 byte e 128 KiB. O cliente compara o conteúdo com uma sequência gerada a partir da posição de cada byte. O servidor AsyncSSH soma os bytes atendidos por abertura, inclusive além do intervalo entregue ao Mac. A última leitura termina no fim do arquivo. A contagem mede os dados do arquivo, sem os cabeçalhos ou a criptografia do transporte.

O [libssh2 1.11.1](https://github.com/libssh2/libssh2/blob/libssh2-1.11.1/src/sftp.c#L1369) pode antecipar várias leituras de uma vez. Em pedidos SFTP acima de 1 KiB e até 32 KiB, o Mountly sugere ao libcurl um quarto do tamanho pedido, arredondado para cima, com mínimo de 1 KiB. O [tamanho do buffer](https://curl.se/libcurl/c/CURLOPT_BUFFERSIZE.html) é uma sugestão. O limite de dados e a verificação do intervalo continuam independentes desse ajuste. O pedido seguinte configura a transferência de novo, inclusive quando reutiliza a conexão.

### Pedidos contíguos fora de ordem

Em um disco local, o macOS pode pedir blocos de 2 MiB por conexões diferentes. Se o primeiro pedido da fila fica no meio de uma sequência comprida, começar pelos vizinhos que chegaram primeiro pode separar dois trechos pequenos. O Mountly identifica o início da sequência contígua que contém o pedido mais antigo. Quando o limite permite, escolhe um trecho de 8 MiB que inclua esse pedido e deixe juntos os blocos restantes. A decisão usa somente os pedidos já recebidos para o mesmo arquivo, conexão, entrada e sessão. Uma lacuna interrompe a sequência. Tamanhos misturados e orçamentos menores conservam a regra de agrupar apenas intervalos adjacentes ou sobrepostos.

O teste `queuedImageBurstsStayContiguous` repete a fila no leitor de disco com S3 e SFTP, inclusive com início desalinhado, pedidos repetidos e um último grupo parcial. O servidor local de `scripts/sftp_ranges.py` exige duas aberturas para oito pedidos de 2 MiB que chegam nas posições 6, 8, 10, 4, 0, 2, 12 e 14 MiB. A prova inclui a comparação dos bytes entregues aos oito leitores.

### Falhas de leitura SFTP

Execute com a biblioteca SSH de teste instalada. Este ensaio usa o caminho de leitura do disco com quatro consumidores, sem criar um volume.

```sh
.build-fixtures/bin/python scripts/sftp_ranges.py
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 .build-fixtures/bin/python scripts/sftp_ranges.py --skip-build
.build-fixtures/bin/python scripts/sftp_ranges.py --sanitize thread
.build-fixtures/bin/python scripts/sftp_ranges.py --sanitize address
```

Quatro pedidos fora de ordem de 2 MiB devem formar uma única leitura de 8 MiB. O servidor local simula fim do arquivo logo no início ou após 17 bytes, ausência do último byte, desconexão aos 3 MiB e uma pausa durante a troca de sessão. Nenhum dos quatro consumidores pode receber um trecho da resposta interrompida. Em outro ensaio um leitor cancela durante a pausa e os outros três devem receber seus intervalos completos. A cada rodada, confira a liberação do orçamento de memória, a abertura independente seguinte e o conteúdo de cada bloco.

Uma sétima variação encurta a resposta de um único pedido SFTP no meio do intervalo e mantém o arquivo completo para os demais. A biblioteca SSH pode falhar ou completar a leitura. Se entregar algum trecho ao disco, os quatro precisam corresponder exatamente à sequência original de blocos. O painel deve contar uma falha por transferência rejeitada pelo transporte e zerar a série na recuperação. Cancelar um leitor e descartar uma sessão antiga não são falhas do servidor.

### Repouso após montagens repetidas

Execute `swift test --filter 'imageDeadlines|imageIdleClients|imageConnectionsReuse'`. O primeiro teste usa conexões sem rede e adianta a verificação do prazo de inatividade. Os outros usam a imagem local por HTTP, contam conexões e verificam o encerramento ocioso sem fazer outro pedido. A margem para entrega do temporizador pertence ao teste. O prazo da imagem continua em cinco segundos.

Use uma sessão gráfica sem outras compilações. O teste cria 24 discos SFTP ocultos de edição, 12 com envio automático, e os ejeta em cada ciclo. O último intervalo dura pelo menos meia hora. Reserve tempo para a compilação, as montagens e o aquecimento de 35 segundos de cada ciclo. Não abra os discos durante as amostras.

```sh
mkdir -p .build
MOUNTLY_BENCH_TAG=Idle17 MOUNTLY_BENCH_REQUIRE_QUIET=1 \
  MOUNTLY_BENCH_COUNTS=24,24,24,24,24,24 MOUNTLY_BENCH_CYCLES=1 \
  MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_AUTO=mixed \
  MOUNTLY_BENCH_HIDDEN=1 MOUNTLY_BENCH_WARMUP=35 \
  MOUNTLY_BENCH_PRESSURE=normal,warning,critical,normal,normal,system \
  MOUNTLY_BENCH_LAST_SECONDS=1800 \
  .build-fixtures/bin/python scripts/network_benchmark.py 15 >.build/idle17.log 2>&1
python3 scripts/idle_report.py .build/idle17.log \
  --cycles 6 --volumes 24 --automatic 12 --final-seconds 1800
```

Os níveis simulados atuam apenas no cache do processo de medição. O último ciclo deixa o controle com o sistema. O analisador exige amostras completas, zero requisições, zero bytes e as categorias agregadas de memória antes e depois da espera e após a ejeção. Use `--json` para ver os contadores de despertares, alocações e fragmentação. Passe o log completo do comando, pois o log interno do app não contém o resumo do `vmmap`.

### Leitura da pasta durante a edição

```sh
MOUNTLY_WRITE_DISK_TEST=1 MOUNTLY_REVIEW_MOUNTS=14 \
  MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

Cada disco WebDAV descartável passa por quatro ciclos de criação e remoção de um documento com etiquetas, atributos e bifurcação de recursos. Entre as duas leituras de cada revisão o teste cria ou remove um arquivo auxiliar `._`. Exige duas novas leituras estáveis antes de aceitar o resultado. Em seguida cria um arquivo de usuário e um marcador `.~lock.`, cada um durante uma nova revisão. Ambos precisam interromper a operação sem PUT. A revisão manual seguinte deve localizar o arquivo do usuário. O ensaio local `swift test --filter checkedDirectory` inclui troca de pasta, link, renomeação e arquivo oculto criado pelo usuário.

### Edição, pacotes do Mac e lixeira da rede

Os três ensaios abaixo usam servidores descartáveis em loopback. O de ampliação requer uma sessão gráfica, APFS e ao menos 128 GiB livres mais a reserva de 64 MiB e o espaço dos arquivos de teste. Ele cria discos virtuais de 32 e 64 GiB sem pré-alocar essa capacidade.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_EXPAND_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_MAC_FILE_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_TRASH_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
```

- A ampliação encerra um processo deliberadamente antes da troca. Outro processo monta o disco ampliado sem credencial válida. O verificador externo compara os arquivos internos do disco anterior e todos os objetos S3. Com 257 GiB livres, a rotina também amplia de 64 para 128 GiB e confere novamente as duas cópias anteriores.
- O transporte de atributos testa as seis conexões com um arquivo com nome acentuado. O utilitário `aa` do macOS restaura os seis pacotes baixados para conferência independente.
- A retenção exercita o cliente WebDAV do macOS em duas montagens privadas, a troca de versão e uma resposta perdida após MOVE. Os serviços verificam as versões e os nomes finais. No WebDAV, o teste também fornece um identificador sem aspas na listagem. Uma releitura condicional com resposta forte permite guardar e restaurar os arquivos abertos pelo Mac. Para os documentos ainda fechados, verifique também a consulta HEAD anterior à leitura. Ambos incluem um caso com arquivo vazio. Verifique no servidor que uma leitura incompleta, uma versão ausente, fraca, alterada, ambígua ou enviada no final da resposta, uma troca de conteúdo ou uma desconexão impedem o MOVE.

### Preparar um download público

Use `scripts/build.sh` e `scripts/dmg.sh` no mesmo checkout limpo. A etapa de empacotamento retira o mapa de depuração das cópias distribuídas antes de assinar o app e suas extensões. Os executáveis originais e os símbolos de depuração ficam no diretório de compilação. A montagem do pacote falha se um arquivo do app contiver o caminho local do projeto, da pasta de compilação ou da pasta pessoal.

O DMG e o arquivo `.dmg.sha256` de mesmo nome devem ficar na mesma pasta. Confira o download nessa pasta. Para uma candidata, inclua o sufixo da versão no nome do arquivo.

```sh
shasum -a 256 -c Mountly-1.0.0-rc.3-arm64.dmg.sha256
```

Marque candidatas como pré-lançamentos no GitHub. Confira o commit da tag e compare o SHA-256 do DMG publicado com o obtido localmente.

### Verificar a atualização opcional

Execute `scripts/build.sh` e `python3 scripts/update_lab.py` para validar a troca com duas cópias descartáveis. O ensaio altera a versão de uma cópia, assina localmente, gera um DMG e testa divergência de hash, alteração após preparação, falha depois da troca e instalação sem cópia residual. A consulta opcional `MOUNTLY_RELEASE_FEED=1 swift test --filter publicReleaseFeed` só lê os metadados públicos. Ela não instala nada.

Para uma publicação compatível, use uma versão sem sufixo e um número de compilação crescente. Publique, pela conta proprietária, a tag `vX.Y.Z` e o arquivo `Mountly-X.Y.Z-arm64.dmg` ou `Mountly-X.Y.Z-x86_64.dmg` produzido por `scripts/dmg.sh`. A API precisa indicar que a release é imutável e conter o SHA-256 do arquivo. Pré-lançamentos e pacotes sem essas confirmações nunca são instalados pelo verificador.

## Homebrew experimental

A fórmula em `Formula/mountly.rb` compila o branch main em um Mac com macOS 27 e Xcode 27. A instalação pelo tap ainda precisa de validação em uma máquina limpa. Não há cask publicado no catálogo oficial. Evite abrir duas instalações do Mountly na mesma sessão.

```sh
brew tap thiagomiranda3/mountly https://github.com/thiagomiranda3/Mountly.git
brew install --HEAD thiagomiranda3/mountly/mountly
mountly
```

## Assinatura e FSKit

Por padrão, a assinatura ad hoc permite executar localmente o modo de compatibilidade. A extensão de leitura é compilada e só entra no bundle quando há perfis configurados. A API [mountSingleVolume](https://developer.apple.com/documentation/fskit/fsclient/mountsinglevolume%28resource%3Abundleid%3Aoptions%3Acompletionhandler%3A%29) requer a capacidade de montagem. O módulo precisa da capacidade de sistema de arquivos, sandbox e acesso de saída à rede.

Para validar em uma equipe Apple Developer, use identificadores compatíveis com os perfis e com os valores em `scripts/package.py` e `Manager.swift`. Configure as variáveis abaixo em uma sessão local. Não coloque certificados ou perfis no repositório.

| Variável | Conteúdo esperado |
|---|---|
| SIGN_IDENTITY | Identidade local de assinatura de código |
| TEAM_ID | Identificador da equipe |
| APP_PROFILE | Caminho absoluto do perfil do app com com.apple.developer.fskit.mount |
| EXT_PROFILE | Caminho absoluto do perfil da extensão com com.apple.developer.fskit.fsmodule |
| NOTARY_PROFILE | Nome de um perfil já configurado nas Chaves para notarytool |

Confirme que o grupo de Chaves do app é permitido nos dois perfis. Compile com `scripts/build.sh`, instale e ative a extensão nos Ajustes do Sistema. Em seguida, monte a demonstração, confirme o caminho retornado e a classificação do volume, teste o Finder, Terminal, Quick Look, ejeção e suspensão. Para voltar ao transporte de compatibilidade, desative a preferência por FSKit e remonte. O modo de escrita e o SFTP com arquivos externos de autenticação usam a ponte de compatibilidade.

Para distribuição com Developer ID, revise as licenças incluídas e execute `scripts/notarize.sh` apenas para uma compilação autorizada para envio à Apple. O script verifica a identidade, submete o zip, aguarda o resultado e anexa o comprovante antes da avaliação do Gatekeeper. Valide o pacote em um Mac limpo antes de divulgar o binário.

## Laboratório de versões

Para executar o plano em dois processos independentes com MinIO, use a opção de pares.

```bash
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_LAB_STEPS=2000 MOUNTLY_LAB_SEED=271828 MOUNTLY_LAB_PAIR=1 .build-fixtures/bin/python scripts/fixtures.py
```

Cada processo tem um cliente independente. Nas disputas os dois leem a mesma versão antes de tentar publicar. Ao terminar, um verificador em Python confere os bytes da edição perdedora e o estado do diário local, além das versões e dos marcadores de exclusão remotos. Os demais passos são ordenados para permitir a reprodução.

Para intercalar falta de espaço, pausa de um processo de teste, encerramentos antes e depois da publicação, corte antes de transmitir e perda da resposta após aceitar um PUT, use a sequência abaixo.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_LAB_STEPS=2000 MOUNTLY_LAB_SEED=81173 \
  MOUNTLY_LAB_PAIR=1 MOUNTLY_LAB_FAULTS=1 .build-fixtures/bin/python scripts/fixtures.py
```

Uma imagem privada de 48 MiB testa a reserva de espaço. Um intermediário em loopback interrompe apenas as requisições marcadas. Cada processo interrompido reabre o diário e exporta a edição antes de acessar a rede. O teste reprova um segundo PUT incerto, uma publicação a mais ou a menos, alteração dos dados recuperados e falta de qualquer edição ou exclusão esperada. Os encerramentos intencionais podem aparecer como falhas individuais do Swift Testing. Exija ao final os três resultados `PASS` do verificador Python e saída zero.

O cenário curto da integração contínua roda com Moto. A rodada longa usa MinIO descartável e, opcionalmente, Thread Sanitizer.

```bash
MOUNTLY_LAB_STEPS=45 MOUNTLY_LAB_SEED=271828 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_THREAD_SANITIZER=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" \
  MOUNTLY_LAB_STEPS=10000 MOUNTLY_LAB_SEED=81173 .build-fixtures/bin/python scripts/fixtures.py
```

O gerador em Python monta um plano para dois clientes Swift sobre um bucket local versionado. O log guarda a semente, a sequência e os vencedores. Repita o comando com a mesma versão do Python, semente e quantidade de passos para reconstruir o plano. O escalonamento das tarefas e os vencedores podem variar. No final o boto3 relê todas as versões e confere os bytes, os marcadores de exclusão, o conjunto atual de arquivos e a ausência de multipart pendente. A falta de espaço é simulada por uma reserva impossível. A troca de sessão ocorre antes da publicação. O ensaio em processos separados cobre outras interrupções de transporte.

### Repetir parte do laboratório e identificar uma duplicata

`MOUNTLY_LAB_PREFIX=9` executa os passos 0 a 8 inclusive. Mantenha a semente, o total planejado e as opções de falha da rodada original. Alterar o total muda também o sorteio de operações. O teste em `scripts/test_version_lab.py` compara os passos e as cargas com o plano inteiro.

Para forçar a duplicata durante a disputa do passo 8, use

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_LAB_STEPS=2000 MOUNTLY_LAB_SEED=81173 \
  MOUNTLY_LAB_PAIR=1 MOUNTLY_LAB_FAULTS=1 MOUNTLY_LAB_PREFIX=9 MOUNTLY_LAB_DUPLICATE=1 \
  .build-fixtures/bin/python scripts/fixtures.py
```

Sem `MOUNTLY_LAB_DUPLICATE`, os dois clientes recebem as respostas originais. Com a opção ativa, um intermediário local repete a primeira entrada na resposta da consulta que precede o PUT do segundo cliente. Ele só aceita um GET de listagem. A injeção exige um trecho que termine em disputa e não tenha outra interrupção programada.

Apenas no laboratório de depuração, uma segunda leitura do XML compara a sequência de chaves ASCII com o resultado do decodificador. O diagnóstico exibe contagens, sem guardar a resposta em disco. A comparação fica indisponível acima de oito páginas, de 128 KiB ou de mil entradas por página, ou para nomes fora do formato deste teste.

Uma recusa por duplicata só pode contar como edição perdedora quando as chaves coincidem, a duplicata explica exatamente o erro, o cliente ainda não tentou o PUT e o outro cliente venceu. O verificador ainda exige todas as versões, os bytes do vencedor e a edição recusada no diário depois de encerrar os processos. A verificação de lançamento executa o caso provocado e o plano completo separadamente.

## Retomada de pastas

Para conferir a escolha antes de listar a origem, execute os comandos abaixo.

~~~sh
MOUNTLY_BATCH_RECEIPTS=1 swift test --filter 'batchChoice|resumeChoice'
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test --skip-build --filter localCopyInspectionDeliversWhileCooperativePoolIsBusy
~~~

O primeiro comando inclui a contagem de 200 mil registros com leituras de até 64 KiB, sem percorrer a pasta. O segundo mantém um trabalhador do executor cooperativo ocupado enquanto o menu seleciona o destino e confere se há uma pasta parcial. A entrega precisa ocorrer antes de liberar o trabalhador. O laboratório de 10 mil arquivos exige 7.999 registros completos, o último incompleto e zero requisições durante a consulta inicial.

Execute `swift test --filter batchDigest` para interromper a leitura de um arquivo grande entre dois blocos. O teste prepara um registro local completo e uma lista de teste. Simula pausa breve durante o reaproveitamento e a conferência final, cancelamento nas duas etapas, alteração da lista, substituição por outro arquivo do mesmo tamanho e mudança da sessão. Verifica a sequência das confirmações, os bytes preservados e o avanço do contador uma única vez. Nenhum dos sete casos deve iniciar uma requisição.

Para conferir a prévia, execute `MOUNTLY_PREVIEW_UI=1 scripts/smoke.sh pt-BR` e repita com `en`. O teste abre uma janela com mais de 100 itens, captura dois tamanhos, verifica o limite de 100 linhas na primeira página e fecha a janela. A pasta de destino temporária precisa continuar intacta. O ensaio também exibe o botão para novos itens e a confirmação de um único PDF com sua pasta, excluindo o arquivo virtual de 100 GiB. A versão geral de `scripts/smoke.sh pt-BR` testa a cópia no gerenciador com o volume de demonstração montado, incluindo recusa por volume ocupado. O mesmo ensaio prepara quatro tarefas, troca a ordem, pausa após a primeira, injeta uma criação concorrente, retoma por comando explícito e invalida a sessão de uma cópia em espera. Captura o contador do menu, as páginas, o filtro e uma tarefa que entrou depois de iniciar a fila.

Para reproduzir somente a troca de conteúdo com o mesmo ETag, execute `.build-fixtures/bin/python scripts/folder_lab.py --recheck-only`. O servidor WebDAV de teste responde com o mesmo tamanho e identificador. A retomada de uma pasta, a retomada de uma seleção, a pausa no meio da cópia e a pausa na conferência final devem preservar os arquivos parciais sem publicar a pasta. No caso estável, apenas os dois itens anteriores à pausa precisam de outra leitura.

Execute `.build-fixtures/bin/python scripts/folder_lab.py`. O teste usa uma pasta temporária e WebDAV em loopback. Após os cinco casos de ETag reutilizado, simula e reconfere a transferência de 10 mil arquivos. Exige quatro listagens, zero GETs e zero escritas. Depois o laboratório interrompe a resposta do GET, altera a versão e troca os bytes sem fornecer ETag, durante a cópia e durante a última verificação. Em cada caso a pasta deve ficar vazia. Na transferência integral de 10 mil itens novos pela fila, confirma os 32 bytes do resumo da listagem, confere cada arquivo, exige oito listagens e um GET por item e mede as chamadas de progresso, o tempo, a CPU e o aumento de pico residente do processo. Em seguida, testa a cópia com retomada. O processo de cópia termina de propósito no item 8.000. O script confere a interrupção, troca a árvore de arquivos e substitui o diário por uma cópia idêntica. As duas tentativas devem ser recusadas sem nenhum GET adicional. Depois testa uma mudança remota e uma edição local, trunca o último comprovante e verifica os bytes e os GETs do lote retomado. O WebDAV deve registrar dois GETs por arquivo nos primeiros 8 mil itens e um por arquivo nos demais, contando as duas execuções. O sucesso é indicado por `PASS 10000 files`. Para a rodada curta dos seis transportes, execute `MOUNTLY_EXPLORER=1 .build-fixtures/bin/python scripts/fixtures.py`.

Os testes `swift test --filter folder` incluem substituição da subpasta entre a abertura e a publicação, outro escritor usando o mesmo nome, alteração com tamanho e data preservados, substituição por conteúdo idêntico, cancelamento e pausa na conferência final. A primeira passagem lê os bytes locais e a segunda compara um resumo dos metadados após a nova listagem remota. A comparação usa dispositivo, identificador, modo, tamanho e datas de criação, modificação e mudança de estado. Um sistema de arquivos com datas de baixa precisão pode ocultar alterações simultâneas. A renomeação exclusiva protege o nome do destino. A leitura de uma árvore inteira não constitui uma transação atômica.

O teste `swift test --filter folderPreparation` interrompe a criação de pastas no início, numa subpasta e com o cabeçalho pronto. Uma segunda tentativa com o mesmo destino precisa funcionar. Verifica também o caso de dois preparadores no mesmo destino. A ativação exclusiva deve preservar o diário e os dados de quem chegou primeiro. No cancelamento, arquivos imprevistos, links e diretórios substituídos precisam permanecer intocados.

Execute `.build-fixtures/bin/python scripts/original_restart.py` após compilar os testes de depuração. O primeiro processo termina durante a preparação da árvore, antes do cabeçalho. O teste coloca um arquivo independente na pasta abandonada, interrompe o segundo processo durante a cópia do conteúdo, tenta retomar após três alterações indevidas e confere o resultado em um novo processo. A pasta nova deve sair íntegra e o arquivo independente deve continuar no lugar.

### Lote entre duas inicializações do Mac

Para ensaiar o procedimento sem reiniciar, execute um dos comandos na raiz do repositório.

```sh
.build-fixtures/bin/python scripts/folder_boot.py rehearse
.build-fixtures/bin/python scripts/folder_boot.py remount
```

O primeiro encerra o processo de cópia no arquivo 8.000 e interrompe o último registro do diário sintético. Confirma que uma nova execução no mesmo Mac, sem reinício, não satisfaz o critério de campo. Em seguida, simula o restante do ensaio. O segundo usa duas imagens APFS descartáveis. Remonta a primeira no mesmo caminho com outro número de dispositivo. Uma cópia do lote parcial no segundo volume deve continuar intacta, sem receber dados.

O teste de campo usa duas etapas em inicializações diferentes. Para preparar os dados, execute uma vez

```sh
.build-fixtures/bin/python scripts/folder_boot.py prepare
```

A saída `PREPARED` confirma os 8.000 arquivos e o encerramento do servidor. Preserve `.build/folder-restart.noindex` e a pasta do repositório. O ensaio usa cerca de 32 MiB de dados sintéticos no APFS. Não há montagem, serviço persistente nem alteração dos itens de login. O comando não reinicia a máquina. Depois do próximo reinício normal, execute

```sh
.build-fixtures/bin/python scripts/folder_boot.py resume
```

A segunda etapa verifica a troca de sessão de inicialização do macOS antes de reabrir a porta em `127.0.0.1`. Se a porta estiver ocupada, o ensaio falha sem encerrar o outro serviço. O cliente deve recusar uma mudança externa, preservar a pasta e, com a revisão original disponível, reconhecer 7.999 registros completos, um incompleto e 2.000 pendentes. O servidor conta uma leitura de cada arquivo após a retomada, inclusive a revalidação dos anteriores. Só `PASS AFTER MACOS RESTART` confirma o resultado de campo. Os arquivos finais ficam no diretório do ensaio para inspeção. A pasta não é reutilizada automaticamente.

### Integridade da comparação de pastas

`swift test --filter comparisonPinsLocalDirectory` troca a pasta local por um link e depois por outra pasta com um link físico para o mesmo arquivo. A lupa precisa recusar as duas trocas. `.build-fixtures/bin/python scripts/fixtures.py` também altera a grafia de um ancestral remoto, reconecta antes da conferência, muda apenas os bytes de uma origem WebDAV durante a leitura do destino e ocupa o canal de leitura. As contagens de GETs separam validadores fortes e fracos. Uma versão incerta exige uma resposta independente por leitura, sem juntar intervalos diferentes.

`swift test --filter contentBatch` percorre um filtro de 206 arquivos em três páginas, valida o custo e o progresso, cancela em três fases e troca um arquivo antes da última listagem. Com `MOUNTLY_EXPLORER=1 .build-fixtures/bin/python scripts/fixtures.py`, o mesmo fluxo compara cada protocolo com o Mac. O WebDAV de teste conta as consultas de uma pasta com 101 arquivos por lado, muda o conteúdo sem mudar a data, recusa uma leitura e falha na última listagem. Espere um relatório incerto para leituras divergentes e nenhum relatório para as duas falhas.

`MOUNTLY_PREVIEW_UI=1 scripts/smoke.sh pt-BR` e a variante `en` conferem 120 arquivos do filtro e capturam a lista, o progresso, o resultado e o acesso ao último relatório. O teste verifica novamente a simulação original depois da consulta.

### Nome da pasta em uma transferência

Execute `MOUNTLY_NAME_RACE=folder MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py` ou omita a variável `MOUNTLY_MINIO` para usar Moto. O servidor começa com o nome `café` em NFC. Um processo independente o muda para NFD depois de conferir os dados originais. Uma consulta inicial com grafia equivalente deve funcionar. Se o nome informado pelo servidor mudar após essa consulta, a pasta deve permanecer oculta e a operação deve conservar os arquivos já baixados. Os 78 cenários cobrem seis transportes, uma pasta ancestral, uma seleção parcial, uma pausa, reabertura com um cliente novo e o envio para outro servidor. O processo externo verifica os nomes, os originais e a ausência de objetos novos no destino S3.

### Leituras da janela de cópia com o Swift ocupado

```sh
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test --filter cloudSelectionDeliversWhileCooperativePoolIsBusy
MOUNTLY_LOCAL_CHECK_MIB=1024 swift test --skip-build --filter boundedLocalCloudCheck
```

O primeiro comando executa cada leitura a partir de `MainActor` enquanto outra tarefa ocupa o único trabalhador cooperativo. O teste libera o trabalhador assim que a resposta chega à interface. Se depender dele, a espera de segurança expira após dois segundos e o teste falha. O critério é a independência das tarefas. Os tempos de um arquivo pequeno e um registro são apenas referências. O segundo comando mede a comparação dos bytes de um arquivo grande com a tentativa salva, sem chamar a rede.

### Arraste de um arquivo para a nuvem

```sh
swift test --filter 'cloudSelection|offlineDocument|googleDriveClient'
for lang in pt-BR en; do
  for lab in dropbox_copy_lab dropbox_folders onedrive_copy_lab google_drive_copy_lab; do
    .build-fixtures/bin/python "scripts/$lab.py" --gui "$lang"
  done
done
```

O teste das janelas usa uma área de transferência privada do AppKit. O próprio painel oculto recebe o evento de ⌘V. O teste confere o menu, a ação de acessibilidade e a recusa de uma troca de seleção durante a leitura. Um campo de texto com foco e uma tecla repetida devem produzir zero leituras de arquivos. Verifica a área real de recepção, o modo de cópia, o bloqueio de um segundo gesto e a integridade dos dois arquivos de origem. O teste do Google Drive também simula a montagem de um disco sobre a pasta do JSON antes da autorização. As imagens ficam em `.build/views/<idioma>/cloud-drop-*.png`.

Os testes do núcleo trocam o arquivo durante a inspeção da pasta e verificam a política de download da thread. Para testar o gesto completo, use uma conta de teste, arraste um documento do Finder e tente substituí-lo por outro sem clicar em **Trocar…**. Confira que o primeiro permanece selecionado. Repita com um arquivo só na nuvem e confira que o provedor não iniciou um download. Feche a janela antes de autorizar.

### Arraste de uma seleção local para o Mountly

```sh
swift test --filter 'dropSelection|promisedDrop'
swift test --scratch-path .build/tsan-rc --sanitize=thread --filter 'dropSelection|promisedDrop'
MOUNTLY_DROP_SELECTION=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MANAGER_TEST=1 MOUNTLY_LANG=pt-BR MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

Os ensaios Swift cobrem entradas inválidas, nomes equivalentes, links, troca de arquivo ou diretório e mudança enquanto a consulta aguarda o destino. O teste com 24 entregas simultâneas conserva a ordem da seleção. Uma regravação com tamanho e data preservados deve invalidar a prévia, mesmo se o identificador do arquivo permanecer igual. O MinIO descartável recebe apenas os itens selecionados após confirmação. Um segundo cliente confere a lista de chaves e os bytes, inclusive de um objeto preexistente.

Na segunda etapa do MinIO, o teste de anexos cancela o envio antes da primeira gravação. O registro precisa apresentar zero confirmações, sem permitir a repetição do consentimento. Após nova revisão, o cliente Python lê os bytes dos objetos, inclusive o arquivo vazio, e confere que o conflito e o objeto fora da seleção permanecem intactos.

O último comando usa montagens descartáveis. O atalho ⌘V deve montar uma prévia com exatamente três linhas e nenhum envio. Na janela do S3, o teste exercita o [receptor do AppKit](https://developer.apple.com/documentation/appkit/nsdraggingdestination) com uma área de transferência privada. A única operação aceita é [cópia](https://developer.apple.com/documentation/appkit/nsdragoperation/copy). Misturar texto com arquivos, repetir um item, exigir movimento ou oferecer somente um link precisa falhar. A prévia deve mostrar três itens, sem enviar nada. A ejeção invalida a seleção.

Para anexos, o painel oculto aceita tipos anunciados por `NSFilePromiseProvider` em uma área de transferência privada. A chamada de entrega pelo [AppKit](https://developer.apple.com/documentation/appkit/nsfilepromisereceiver/receivepromisedfiles%28atdestination%3Aoptions%3Aoperationqueue%3Areader%3A%29) é exclusiva de um arraste aceito. O ensaio simula essa etapa com uma fila de entrega controlada. Exija dois itens novos, um conflito e nenhum envio. Nas três janelas de nuvem, exija recusa de lote, cancelamento, erro e nova tentativa sem autorização automática.

No ensaio interativo, arraste um anexo de um app que entregue o arquivo ao soltar. Confirme que apenas passar sobre a área não inicia a entrega. Tente cancelar, soltar dois anexos em uma janela da nuvem e fechar a janela de simulação durante a entrega. Em uma seleção válida, confirme nome, tamanho e bytes antes e depois de enviar. A pasta temporária é privada. A limpeza preserva arquivos de identidade desconhecida ou alterados por terceiros.

Para conferir o gesto manual, arraste itens de uma pasta de teste no Finder para a janela. Use a seta para voltar, repita a seleção pelo teclado e feche durante a listagem. Confira que os originais continuam intactos e o destino não mudou. O arraste direto entre dois volumes do Finder tem roteiro próprio em M178.

### Entrega real de anexos pelo AppKit

Para conferir a entrega pelo macOS, execute um dos comandos em uma sessão gráfica. O script usa o pacote de teste do projeto. A janela só aparece em depuração e fecha depois da verificação, ao cancelar ou após 150 segundos.

```sh
scripts/promise-window.sh one
scripts/promise-window.sh two
scripts/promise-window.sh cross
```

Arraste **Arraste daqui** até **Solte aqui**. Em `one`, o app confere os bytes de um arquivo e passa pela seleção local dos três serviços de nuvem. Em `two`, o receptor verifica dois nomes Unicode e a ordem da entrega. Ambos ocorrem em um único processo. Em `cross`, o segundo processo cobre a área de destino da primeira janela. Só ele aceita arquivos. Aguarde as duas linhas `READY` com identificadores de processo diferentes. São necessárias duas confirmações `PASS`, uma da origem e outra do destino. Se o gesto for cancelado antes de chegar ao destino, repita o comando. O teste não autoriza acesso à nuvem, não usa a área de transferência geral e não simula eventos de mouse.

O receptor só considera grafias alternativas do sistema para a pasta temporária já aberta. O teste `promisedDropAcceptsDarwinTemporaryPathSpellingAndRejectsOtherLinks` cobre a abreviação de `/private/var`, uma grafia Unicode decomposta e a recusa de outro link para a pasta.

### Conferir envios de uma pasta local ao S3

```sh
MOUNTLY_EXPLORER=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_EXPLORER=1 MOUNTLY_MINIO="" MOUNTLY_S3_SERVER="" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MANAGER_TEST=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_LANG=pt-BR .build-fixtures/bin/python scripts/fixtures.py
```

O teste de integração começa com itens existentes, incluindo um prefixo em Unicode decomposto. A seleção contém um arquivo multipart de 16 MiB mais cinco bytes, um arquivo vazio, nomes ocultos e pastas vazias. O servidor recebe as chaves condicionais. Um cliente Python lista todo o prefixo e compara os bytes independentemente do Swift. O teste com o painel requer sessão gráfica e pode ser repetido com `MOUNTLY_LANG=en`.

Os casos de concorrência incluem uma gravação entre a consulta e o PUT, a remoção do prefixo escolhido, a perda da resposta depois de salvar dados iguais ou diferentes, e a substituição de um arquivo após a leitura de conferência. Cada aprovação tem uma única tentativa. A interrupção deve deixar intactos os objetos já criados e as versões dos outros clientes. O laboratório verifica primeiro se o serviço conserva separadamente `item` e `ITEM`. Em Moto a distinção é obrigatória. Esse caso cobre uma colisão com outro cliente durante a conferência final, tanto na chave quanto no nome de uma pasta. Um MinIO sobre um volume que ignora maiúsculas pode expor um nome só. No teste isolado de origem, até um link que leva ao mesmo arquivo precisa interromper a preparação.

Para observar o envio multipart, execute `MOUNTLY_REVIEW_PROGRESS=1 MOUNTLY_MANAGER_TEST=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py`. Repita com `MOUNTLY_LANG=en`. A conexão de teste usa um limite de 4 MiB/s e o arquivo tem 16 MiB mais cinco bytes. Confira em `.build/views/pt-BR` ou `.build/views/en` a amostra de preparação `s3-source-progress.png` e as capturas da transferência real `s3-sending.png` e `s3-readback.png`. A verificação exige progresso parcial nas duas direções e uma única conclusão após a leitura. O servidor é conferido por outro cliente.

### Navegação durante envios

Em um Mac com os servidores descartáveis do projeto, rode os dois cenários separadamente.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_RESPONSIVE=1 MOUNTLY_RESPONSIVE_MOUNT=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_RESPONSIVE=1 MOUNTLY_RESPONSIVE_RESET=1 .build-fixtures/bin/python scripts/fixtures.py
```

O teste coloca uma leitura na fila durante a verificação inicial e segura o envio logo após a primeira parte do S3 ou a transferência para o nome temporário em SFTP, FTP, FTPS explícito e implícito e WebDAV. O primeiro comando monta volumes descartáveis pelo WebDAV nativo do macOS. `MOUNTED_READ` mede a listagem da outra pasta, a abertura e leitura do arquivo e a listagem da pasta em gravação. `DURING_UPLOAD` mede chamadas internas em separado. Sem `MOUNTLY_RESPONSIVE_MOUNT` essas consultas começam com o canal auxiliar frio. A condição de aprovação exige que terminem com o envio ainda retido. A abertura do próprio destino deve aguardar a publicação. O teste também lê outro arquivo na mesma pasta e um fluxo de 2 MiB mais 7 bytes.

O segundo comando troca a sessão com uma leitura do próprio arquivo ainda na fila e antes de liberar o escritor. O teste exige que o Mountly recuse as duas listagens antigas, preserve a edição para exportação e não publique o arquivo final. Um cliente Python confere os bytes remotos. Remova `MOUNTLY_MINIO` para repetir com Moto ou acrescente `MOUNTLY_THREAD_SANITIZER=1` para procurar disputas de acesso à memória.

### Busca e cancelamento da fila

```sh
MOUNTLY_PANEL_QUEUE=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_PANEL_QUEUE=1 MOUNTLY_PANEL_MOUNT=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_LOOKUP_COST=12000 MOUNTLY_LOOKUP_RELEASE=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro comando retém um GET de um volume WebDAV somente leitura. Cada variante enfileira 64 consultas, incluindo buscas, atributos, páginas, enumerações e listagens completas. O teste espera a entrada de cada pedido na fila antes de cancelar. Uma variante troca a sessão com duas consultas na fila. Os pedidos devem terminar antes da liberação do GET. Nenhuma consulta descartada pode chegar ao servidor. A busca seguinte deve fazer uma única requisição.

O mesmo servidor registra todos os intervalos solicitados, inclusive quando o cliente cancela antes de receber os bytes. Em cada variante confira `PANEL_RANGES`. Dos 64 leitores adicionais, 32 dependem do GET original e 32 pedem um segundo trecho. Outra fila abandona um terceiro intervalo enquanto espera pela conexão. Só o primeiro GET, dos bytes 0 a 4.095, deve chegar ao servidor. No caso de cancelamento o leitor original recebe os 4.096 bytes. Na troca de sessão até esse leitor deve sair antes de a resposta ser liberada. `PANEL_RECONNECTED` mede o tempo da invalidação até o fim da nova busca, ainda com o primeiro GET retido. O painel de atividade também testa o cancelamento enquanto a fila está ocupada.

Para testar o agrupamento em memória, execute `swift test --filter 'sessionChangeRetiresShared|separateReadSessions|queuedImageReadRespects'`. As linhas `SESSION_RANGES` medem o tempo observado até a fila ficar vazia, incluindo a espera do teste pelo executor. Interromper uma fila não pode dispensar o leitor de outro volume. Reter todos os 8 MiB disponíveis para grandes respostas não pode prender uma leitura pequena atrás de uma reserva cancelada.

Com a conexão ocupada, `BUSY_ACTIVITY` mede o intervalo até o primeiro grupo de contadores em memória. O teste não usa esse tempo como critério de aprovação. O GET tem de permanecer retido e o total de requisições precisa ficar inalterado. Um caso aguarda os dados completos e outro cancela a espera. Os [ensaios de envio](#navegação-durante-envios) repetem a consulta em todos os protocolos.

O segundo comando também monta uma ponte WebDAV descartável enquanto o GET continua retido. `CACHED_MOUNT` separa o tempo de montagem do tempo de listar a raiz e consultar o tamanho de outro arquivo usando o macOS. `CACHED_FOLDER` mede a busca, consultas a nomes presentes e ausentes e a resolução do caminho no painel. As duas medições exigem que o servidor ainda esteja aguardando a liberação. A atualização do cache vem em seguida e deve impedir novos acertos antes de receber uma nova listagem.

O terceiro comando alterna a ordem das modalidades durante seis rodadas. Cada par faz uma consulta dos metadados e lê nove bytes do mesmo arquivo. `LOOKUP_COST` registra tempo decorrido e de CPU por par em nanossegundos, memória e pico do processo em bytes. `net` precisa ficar em zero após o aquecimento. Para aumentar a amostra, altere `MOUNTLY_LOOKUP_COST` para o número de pares por modalidade e por rodada, de 100 a 200 mil.

### Recuperação de um lote do Mac para o S3

```sh
swift test --filter 'batchRecord|batchWriter'
MOUNTLY_BATCH_RESTART=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_BATCH_RESTART=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_BATCH_SCALE=200000 swift test -j 4 --filter batchRecordScale
```

O ensaio encerra o processo logo depois do segundo PUT e antes de seu recibo. O cliente Python move a origem, cria objetos concorrentes, troca o primeiro arquivo e remove o segundo. Três processos reabrem o registro com o perfil somente leitura. O último cancela uma consulta e repete com uma criação concorrente durante a validação final. O verificador independente compara as versões, os marcadores de remoção e os arquivos locais. Só a gravação do outro cliente pode aparecer no histórico.

O ensaio de escala cria uma seleção sintética de chaves curtas, com um marcador no fim. Ele mede a preparação, a gravação de todas as confirmações menos uma e a reabertura em processo ainda com a seleção original em memória. A pasta temporária não contém dados do usuário. O teste recusa qualquer consulta à rede. O parâmetro aceita de dois a 200 mil itens. Para comparar o tempo de confirmação, use a mesma configuração de compilação, alterne a ordem das versões e compare a mediana do campo `ack`. O campo `cpu_us` cobre preparação, confirmações e reabertura. Para verificar chamadas duplicadas, fechamento e alterações de diretório, execute `swift test --filter 'batchWriter|simultaneousReceipts|prematureCompletion'`.

O teste de painel da seção anterior cancela depois do primeiro arquivo e usa outro cliente para publicar dois objetos. As capturas `s3-batch-list.png`, `s3-batch-review.png` e `s3-batch-results.png` permitem conferir o relatório nos dois idiomas.

### Custo do envio revisado ao S3

```sh
MOUNTLY_REVIEW_COST=12 MOUNTLY_REVIEW_SIBLINGS=1010 MOUNTLY_REVIEW_OPTIMIZED=1 \
  MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro número define quantos arquivos novos enviar por pasta (1 a 500), o segundo quantos já existem em cada uma (1 a 5.000). O servidor temporário recebe duas pastas com profundidades diferentes. A execução sem `MOUNTLY_REVIEW_OPTIMIZED` usa o build de depuração. `REVIEW_COST` separa a preparação do envio, conta chamadas por operação, bytes do corpo recebidos e enviados, CPU do processo em microssegundos, pico acumulado de RSS em bytes e duração. O tempo de preparar o servidor fica fora dessas medições.

Com ao menos 1.000 objetos anteriores por pasta, `S3_PAGE_WRITE` mede também a criação e a substituição individuais de um arquivo no início e de outro no fim da listagem do MinIO. A contagem separa as páginas antes do envio, a busca antes da releitura e a verificação final. O cliente Python compara todos os ETags anteriores, a lista de chaves e os bytes de cada arquivo enviado. Para cruzar o limite de 2.000 entradas na primeira criação, use `MOUNTLY_REVIEW_SIBLINGS=1998` e `MOUNTLY_REVIEW_COST=2`.

A checagem estabelece um teto de listagens em função da profundidade e das páginas necessárias, exige um PUT e um GET por arquivo novo e recusa tráfego de conteúdo durante a preparação. Um cliente independente percorre todas as páginas, compara as chaves e os ETags anteriores, relê amostras dos originais e verifica todos os bytes novos. O ensaio com `MOUNTLY_EXPLORER=1` também cobre mudanças no ancestral antes do PUT e logo após a leitura de confirmação.

### Retomada de envios ao S3

Execute `MOUNTLY_EXPLORER=1 MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py`. Omita `MOUNTLY_MINIO` para repetir com Moto. As cinco origens são SFTP, FTP, FTPS explícito e implícito e WebDAV. Os casos cobrem interrupção antes do PUT, perda da resposta, concorrência, comprovante inesperado e troca de arquivo por uma cópia com os mesmos bytes. Com SFTP o laboratório também repete o PUT por outro cliente com o mesmo ETag e data diferente entre duas execuções. O processo Python verifica de forma independente todas as chaves, os bytes de cada objeto e os originais.

Para testar a pasta de destino, execute `MOUNTLY_NAME_RACE=delivery MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py`. Um segundo cliente muda a grafia do prefixo, remove o último objeto da pasta de destino ou exclui o marcador de pasta vazia antes da verificação final. Os 70 cenários incluem reabertura depois de um envio interrompido e um caso válido com o nome fornecido pelo Finder em NFD e a pasta no S3 em NFC. O segundo cliente confere todas as chaves e seus bytes.

Para repetir com versionamento no Moto, execute `MOUNTLY_NAME_RACE=delivery MOUNTLY_MARKER_VERSIONS=1 MOUNTLY_MINIO="" MOUNTLY_S3_SERVER="" .build-fixtures/bin/python scripts/fixtures.py`. Esses 75 cenários incluem a troca do marcador por outro com bytes e ETag iguais. O teste exige um novo ID de versão, que o MinIO do laboratório não devolve nesse tipo de objeto. As duas rodadas também simulam desconexão antes de criar a pasta e após a gravação no S3, remoção com e sem outro arquivo no mesmo prefixo e substituição por um objeto com conteúdo. Na reabertura, o teste exige zero novos envios para cada pasta com tentativa registrada.

### Credenciais temporárias em leitura e multipart

Use MinIO local com STS. A verificação de distribuição executa o ensaio rápido. Para esperar a validade mínima de 900 segundos, rode o segundo comando. Os testes usam credenciais descartáveis, não chamam o programa `aws` e não acessam perfis reais.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_STS_TEST=quick .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_STS_TEST=wait .build-fixtures/bin/python scripts/fixtures.py
```

Ambos emitem credenciais temporárias no servidor e exercitam o mecanismo de renovação do Mountly. O modo rápido adianta a consulta do relógio e injeta HTTP 403. O segundo deixa a sessão de [AssumeRole](https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRole.html) vencer naturalmente e exige que o MinIO recuse requisições com a sessão vencida. A exportação pela CLI e a identidade da conta são simuladas. A injeção fica restrita à compilação de depuração e ao bucket de teste em 127.0.0.1.

O ensaio interrompe duas leituras, dois envios após a primeira parte e uma terceira publicação após [CompleteMultipartUpload](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html). O servidor recebe o último comando, mas sua resposta não chega ao cliente. O verificador exige uma única versão para cada publicação efetivada, nenhum multipart abandonado e dois diários locais íntegros em um novo processo, sem as credenciais do processo anterior.

## Retomada de um arquivo S3

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_COPY_RESTART=1 .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_COPY_RESTART=1 .build-fixtures/bin/python scripts/fixtures.py
```

Execute separadamente para MinIO e Moto. O programa cria um objeto aleatório reproduzível de 20 MiB + 123 bytes. O primeiro processo termina abruptamente após receber os últimos bytes, antes da conferência final. O Python verifica o SHA-256 do trecho sincronizado e o conteúdo privado. Outros processos tentam retomar com a origem alterada, com o prefixo corrompido e com os bytes ainda sem confirmação danificados. Na última tentativa, outro gravador ocupa o destino antes da publicação. O laboratório preserva esse arquivo com outro nome e confirma que a retomada seguinte publica sem tráfego de conteúdo adicional. Ao final, confere os dois arquivos e o objeto remoto byte a byte. O teste cobre encerramento do processo, sem desligar o Mac.

Na compilação 189, o laboratório examina o registro antes de autorizar a retomada. Com o objeto alterado, salva a nova versão com outro nome e confere se o conteúdo e o registro da tentativa anterior continuam iguais. A retomada do objeto inicial reaproveita 16 MiB e recebe 4 MiB + 123 bytes. Para verificar a janela, o fechamento e o cancelamento sem montar um volume, use os comandos abaixo.

~~~sh
MOUNTLY_RESUME_UI=1 scripts/smoke.sh pt-BR
MOUNTLY_RESUME_UI=1 scripts/smoke.sh en
~~~

Na compilação 190, um segundo cliente substitui o objeto com um arquivo do mesmo tamanho enquanto o primeiro está parado depois de conferir 1 MiB localmente. O processo só recebe a permissão de continuar depois da resposta à escrita. A retomada deve recusar a mudança antes de receber conteúdo, sem alterar os dados locais ou o registro, inclusive a parte sem confirmação. Execute também `swift test --filter localPrefix` para simular cancelamento, troca do arquivo, perda da sessão e pausa breve entre duas leituras.

O laboratório também substitui o arquivo de conteúdo, o registro de progresso e a pasta por cópias idênticas, uma de cada vez, antes da retomada. A leitura remota deve continuar zerada e a parte ainda sem confirmação deve permanecer intacta. Para testar a troca durante a própria operação, use os comandos abaixo.

```sh
swift test --filter 'partialCopy|localCopyPreservesReplacedTemporary'
MOUNTLY_PARTIAL_MIB=64 swift test -c release --filter checkpointWriterResources
```

A segunda linha mede a escrita local e a sincronização de 64 MiB por tamanho de bloco, junto com o SHA-256 incremental. A linha `CHECKPOINT_RESTORE` mede separadamente a conferência do trecho registrado. Inclui tempo de parede e CPU em microssegundos, variação do pico residente do processo em bytes e número de atualizações internas. Os testes de releitura, retomada e limpeza ficam fora do intervalo medido. `cpu_us` soma o tempo de CPU do processo em modo usuário e sistema. `peak_bytes` é o pico do processo de testes até o fim de cada caso. `peak_delta` indica quanto esse pico aumentou durante a escrita. O streaming começa em 128 KiB, exceto quando faltam menos bytes. Cópias verificadas a partir de 8 MiB podem aumentar o bloco para 256 KiB quando a conexão permanece rápida e há memória livre.

### Conferência local e pausa na publicação

O teste `swift test --filter finalCopyDigest` modifica ou troca o temporário durante a leitura. Confere cancelamento, pausa breve e posição do descritor. A bateria WebDAV de `scripts/fixtures.py` inclui `davFinalDigestFollowsTheLastPause`. A pausa e a continuação no mesmo bloco ou a pausa após a conferência precisam produzir uma segunda leitura local completa. No arquivo de 4 MiB com versão forte, cada execução deve fazer um único GET. Cancelamento e mudança da sessão deixam o destino livre e o conteúdo da pasta parcial intacto.

### Pausas em leituras compartilhadas

```sh
swift test --filter 'sharedReadGrace|sharedReaderSurvives|pairedTailUses|abortWhenBackpressured'
MOUNTLY_SHARED_READ_DELAY_MS=135 .build-fixtures/bin/python scripts/fixtures.py
```

No WebDAV de teste, três assinantes pedem o mesmo intervalo de 256 KiB e depois um arquivo de 4 MiB. Um pedido é cancelado antes da entrega. O servidor envia blocos de 128 KiB com 24 ms de intervalo. Uma das duas leituras restantes pausa após o primeiro MiB. A linha `SHARED` deve registrar `gets=2` e 4.456.448 bytes. Repita com atraso zero. Na execução dedicada, o teste atualiza a pasta entre as leituras para reproduzir a revalidação de metadados em uma máquina ocupada. A contagem `lists` inclui essas requisições. A execução conjunta deixa a expiração ocorrer normalmente. Para cada arquivo, compare também os intervalos anotados pelo servidor. Devem ser exatamente `0-262143` para o primeiro e `0-4194303` para o segundo.

Em `SHARED_FALLBACK`, o leitor lento só prossegue depois que o rápido recebe o arquivo inteiro. Confira os dois conteúdos e o uso de intervalos condicionais, com menos bytes que duas cópias completas. O servidor deve registrar uma leitura completa seguida por intervalos contíguos que cobrem somente o trecho pendente até o último byte. O teste unitário cancela o leitor rápido ao atingir quatro blocos pendentes e segura o outro leitor por mais 190 ms. O bloco seguinte só pode ser contado depois que o leitor restante prosseguir. Cancelar ambos também deve liberar o produtor.

### Custo e tráfego da cópia verificada

Execute o servidor de teste em loopback com o cliente Swift. O primeiro comando reproduz a verificação de distribuição. O segundo compila o cliente otimizado com instrumentação de testes e compara os blocos. A rodada usa uma pasta temporária e dispensa os serviços da conta.

```sh
.build-fixtures/bin/python scripts/copy_stream_lab.py --debug
.build-fixtures/bin/python scripts/copy_stream_lab.py --mib 32 --rounds 4 \
    --modes solo pair cancel split --kib 0 64 128 256 512
.build-fixtures/bin/python scripts/copy_stream_lab.py --debug --mib 16 --modes pressure cancel split
.build-fixtures/bin/python scripts/copy_stream_lab.py --debug --mib 8 --modes solo pair --delay-ms 6
```

O valor `--kib 0` usa a seleção normal de blocos. Os valores fixos servem apenas para comparar configurações na compilação de laboratório. `pressure` reduz o orçamento do processo Swift após 2 MiB e confere o retorno a blocos de 128 KiB depois de 4 MiB. O evento simulado fica restrito ao controlador de leitura do teste.

O servidor atende listagens S3 e WebDAV, exige `If-Match` e registra cada intervalo. O cliente confere o SHA-256 dos arquivos. `startup` atrasa um dos destinos na partida, `late` retém um leitor por 240 ms no fim e `stalled` retém o leitor por 1,1 s no começo. O servidor verifica que o primeiro intervalo de retomada começa no deslocamento observado pelo cliente e que os demais são contíguos. `split` cancela apenas uma das duas cópias.

Para testar a fila de cópias quando outra tarefa ocupa o executor cooperativo, rode o teste abaixo. Em `worker` o primeiro destino aguarda uma confirmação de 60 ms. Enquanto isso, outra tarefa síncrona ocupa o executor por 400 ms. Mesmo sob essa carga, o servidor de teste deve observar um único GET de conteúdo para os dois destinos, sem repetições. O cenário `stalled` cobre uma gravação realmente demorada e admite retomada por versão.

O caso `interface` simula o painel ocupado por 400 ms no primeiro progresso positivo. O tempo `us` mede a cópia até a conclusão dos dois leitores, sem incluir a espera pela renderização do último valor. O teste também exige que o último valor entregue ao painel coincida com o tamanho final. O servidor conta os pedidos e os bytes extras. Para esses dois cenários use ao menos 8 MiB e deixe o atraso do servidor em zero.

```sh
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 .build-fixtures/bin/python scripts/copy_stream_lab.py \
  --debug --mib 8 --modes worker interface --rounds 3
```

Em `COPY_LOAD`, `us` mede a duração. `first_us` marca o primeiro bloco gravado e `progress_us` o primeiro progresso positivo entregue à interface. `cancel_us` mede até o retorno do destino cancelado. `cpu_us` soma usuário e sistema. `footprint` mostra a memória do processo no fim da operação, `peak_bytes` o maior RSS desde o início do processo Swift e `read_peak` o maior uso contabilizado pelo controlador de leitura. São métricas distintas. `gets` mede requisições de dados e `extra` os bytes pedidos após a leitura inicial. A opção `--delay-ms` acrescenta latência por bloco de 64 KiB servido. As medidas locais não representam o tempo de uma conexão pela internet.

Para simular a recuperação do leitor que ficou para trás, use `.build-fixtures/bin/python scripts/copy_stream_lab.py --debug --mib 16 --modes stalled busy changed refused cut paused stopped`. No S3, `busy` segura a conexão principal até o primeiro intervalo de recuperação. No WebDAV, atrasa a primeira transferência e confere que o leitor em espera recomeçou do início depois dela. Em `changed` o servidor devolve outro ETag e em `refused` responde HTTP 412. Em `cut` interrompe a recuperação depois de 512 KiB e 17 bytes. Os dois últimos casos pausam ou cancelam o destino antes do primeiro GET adicional. O laboratório verifica os intervalos, a integridade da outra cópia e a ausência do nome final no destino que falhou.

No WebDAV, rode também `.build-fixtures/bin/python scripts/copy_stream_lab.py --debug --protocols dav --modes reused`. O servidor troca apenas o primeiro byte do segundo GET sem mudar o ETag. A primeira cópia precisa conferir com o arquivo original. O destino atrasado deve recusar a publicação. Em `DAVResume.swift`, os casos `davBusyVerification` mantêm uma leitura aberta enquanto o Mountly tenta confirmar outro arquivo de 4 MiB e 113 bytes. Se fossem usados dois intervalos, o servidor devolveria bytes de versões diferentes. Uma comparação por caminho exato e a verificação de envio devem usar uma única resposta cada. A troca de sessão e o cancelamento devem retirar pedidos em espera antes de chegarem ao servidor.

### Espera pelo disco na fila de cópias

`swift test --filter 'copyQueue|queuedReview'` compara as identidades locais e a sessão da seleção aprovada. O teste troca a pasta por outra de mesmo nome e confere as requisições antes e depois.

`scripts/smoke.sh pt-BR` segura a consulta de um destino e verifica que o item continua na fila. O programa de teste pausa a fila, inicia outra transferência no mesmo volume, move a segunda cópia para a primeira posição e remove uma cópia enquanto o disco ainda está ocupado. Confira a linha `PASS held queue lookup`. O teste `MOUNTLY_MANAGER_TEST=1 .build-fixtures/bin/python scripts/fixtures.py` cobre também o envio revisado ao S3.

### Cliente local com o executor ocupado

```sh
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test \
  --filter loopbackClientAndServerProgressWithBusyWorker
```

Execute o teste isoladamente. Uma tarefa ocupa o executor do Swift. Um cliente independente precisa completar oito requisições em duas conexões antes de liberar a tarefa. O servidor mantém o limite normal de cinco segundos de inatividade entre requisições. O teste usa o volume de demonstração em memória.

### Teste da pasta de destino

```sh
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test \
  --filter localCopyInspectionDeliversWhileCooperativePoolIsBusy
```

Execute esta sonda sozinha. Uma tarefa ocupa o executor cooperativo até que a consulta iniciada pela interface devolva a pasta ou o limite de dois segundos expire. A linha `DESTINATION delivered` deve indicar `independent true`. O ensaio normal com duas consultas e uma exportação mantém o limite de seis segundos por dependência.

`swift test --filter 'localCopy|copyApproval'` mantém a exportação e a consulta de um disco paradas enquanto outra pasta é aberta pelo menu. Testa cancelamento, redirecionamento de um link, origem diferente, mudança de sessão, troca do diretório durante a leitura e publicação de arquivos e pastas. Depois da troca, confere o conteúdo do novo diretório e os bytes preservados no ponto de retomada.

`scripts/smoke.sh pt-BR` usa dois volumes de demonstração. O teste `PASS held destination` segura uma consulta a uma pasta temporária enquanto o menu e Atalhos usam a outra conexão. Repete o ensaio cancelando a tarefa, trocando a pasta, iniciando outra transferência e remontando o mesmo perfil.

`MOUNTLY_EXPLORER=1 .build-fixtures/bin/python scripts/fixtures.py` também passa a pasta selecionada nas cópias em dois destinos por S3 e WebDAV e nos testes de retomada de pastas nos seis modos de acesso do laboratório.

### Pendências em conexões diferentes

```sh
swift test --filter 'independentPendingExport|recoveryTurns|pendingExportWaiter|pendingMetadata|recoveryQueueKeeps'
MOUNTLY_COUNT_TEST=2000 scripts/smoke.sh pt-BR
```

O primeiro teste segura uma gravação e só a libera depois que outra conexão salvar sua cópia. Verifique os dois conteúdos finais. Os demais cobrem uma leitura de metadados parada, 48 pedidos na mesma fila com 16 cancelamentos e 512 pedidos distribuídos por 17 perfis, incluindo falhas. O teste do menu cancela a escolha da pasta com o volume ejetado e confere o encerramento da tarefa e do painel. Repita com `en`.

### Páginas das cópias locais

```sh
swift test --filter 'recoveryPages|recoverySearchIncludes|recoveryPageRejects|recoveryPageDoes|recoveryInitialPage'
MOUNTLY_RECOVERY_COUNT=10000 swift test --skip-build --filter recoveryInitialPageWork
```

A segunda linha cria 10 mil pastas antigas e uma atual em uma pasta temporária. Compare a duração de abertura, o crescimento do pico de memória residente após a preparação e quantos registros a primeira página abriu. A busca inclui registros antigos de ambas as origens. Na última página, confira que ela reaproveita a seleção enquanto o conteúdo da pasta permanece estável. Os tempos variam com o Mac, a carga e o cache do sistema.

A sonda `MOUNTLY_PENDING_TEST=192 scripts/smoke.sh pt-BR` também abre 25 cópias descartáveis no painel SwiftUI sem montar o disco. O painel deve apresentar 12 registros e permanecer estável durante 16 atualizações. Repita com `en`.

### Comparação e cancelamento de cópias locais

Rode os testes com arquivos descartáveis. A etapa que simula o Lixo move apenas a pasta criada pelo próprio teste. A seleção é validada também depois de conferir os bytes, as etiquetas e o recurso do Mac.

```sh
swift test --filter 'recoveryExportLetsSession|recoveryInUseRejects|recoverySelectionRejects|recoveryMustRead|recoveryRemovalRequires|recoveryRetained|cancelStreamedExport|exportRequiresTheSame'
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --skip-build --filter 'recoveryExportLetsSession|recoveryInUseRejects'
```

Enquanto uma exportação está parada, a consulta local precisa terminar antes da liberação do arquivo. Durante a comparação, troque o diretório só no intervalo da leitura. O arquivo selecionado tem o mesmo tamanho e conteúdo diferente do arquivo que aparece em seu lugar. Confira que a cópia de recuperação continua intacta. O teste com atributos recusa uma cópia incompleta, invalida a seleção antiga, cancela a próxima tentativa e só então permite concluir com uma cópia válida.

Depois de compilar, execute `MOUNTLY_COUNT_TEST=2000 scripts/smoke.sh pt-BR` e repita com `en`. A sonda mantém um seletor aberto, confere o bloqueio de ações duplicadas, exercita outra conexão e cancela duas vezes antes de conferir a limpeza.

### Exportações locais e arquivos ocultos no exFAT

Execute `swift test --filter export` para testar a seleção do diretório, concorrência pelo mesmo nome, cancelamento, troca de temporário e substituição da pasta por link ou diretório antes e depois de publicar. O mesmo grupo compara as etiquetas, o resource fork e os atributos em uma cópia com clonagem permitida e em outra com a clonagem desativada. A saída de um original deve conter só os bytes do arquivo. O ensaio também troca o arquivo que o usuário escolheu manter durante a confirmação de envio da cópia de recuperação para o Lixo.

Execute `.build-fixtures/bin/python scripts/copy_volume.py` para o teste com imagens montadas. Além das duas imagens APFS descritas abaixo, ele cria uma imagem exFAT de 128 MiB. O processo termina abruptamente após gravar 128 KiB em um arquivo reservado. Outro processo, após ejeção e remontagem, compara o original, o arquivo parcial, a cópia completa e uma nova tentativa com nome diferente. A etapa inclui verificação de etiquetas e resource fork, concorrência por nome, cancelamento, espaço insuficiente e recusa de um arquivo auxiliar órfão. O teste mantém os arquivos em imagens descartáveis e acompanha o `Per-task.ledger`.

No Mac ensaiado, o exFAT devolveu `ENOTSUP` para `RENAME_EXCL` e links físicos. Por isso essas exportações usam `openat` com `O_CREAT | O_EXCL` e mantêm `UF_HIDDEN` durante a gravação e a conferência. Esse fluxo dá visibilidade no Finder após a conferência, sem garantir invisibilidade para outros processos. Uma interrupção pode deixar o nome reservado. O teste encerra o processo com o volume ainda montado. Não simula a remoção física de um disco com escritas pendentes.

### Retomada após ejetar o destino

Execute `.build-fixtures/bin/python scripts/copy_volume.py`. O teste cria duas imagens APFS de 128 MiB, salva um prefixo e ejeta a primeira imagem. Em seguida, copia os arquivos parciais para a segunda imagem e exige a recusa da retomada. Com a segunda imagem ainda montada, reconecta a primeira em outro caminho e confere o novo número de dispositivo. A retomada deve aproveitar apenas o prefixo confirmado, publicar todos os bytes e remover a pasta parcial original. O script ejeta ambas as imagens ao terminar.

## Visibilidade e navegação pelo Finder

Com o MinIO disponível e o ambiente de testes preparado, execute o comando abaixo. O laboratório usa servidores no próprio Mac. Cada protocolo direto recebe dois volumes de leitura, um de cada vez. Confira as opções `MNT_RDONLY` e `MNT_DONTBROWSE` no sistema, o nome recuperado da área de transferência privada e os bytes lidos. A conferência final usa os servidores diretamente após a ejeção.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=visibility \
  .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
```

Para incluir uma consulta pelo próprio Finder, acrescente `MOUNTLY_FINDER_NATIVE=1` ao ambiente. Esse modo opcional exige autorização prévia de Automação no processo de teste. Ele consulta apenas objetos do laboratório, mantém a área de transferência geral intacta e não envia atalhos de teclado. O Mountly distribuído não depende dessa autorização.

Nas montagens ocultas, o teste também compara a raiz com os caminhos usados pelo macOS e com nomes ausentes. Verifique se a contagem de requisições da ponte permanece igual. No S3, o teste retém a resposta de uma listagem em outra pasta, verifica a identidade no ator principal e simula um disco ocupado antes de iniciar `diskutil`. A listagem precisa terminar ao ser liberada. O tempo mostrado em `PASS checked identity during blocked S3 listing` inclui as verificações do Mountly até a chamada da ferramenta. A ejeção real ocorre no fim do teste, depois de liberar a leitura.

A saída mostra as requisições na montagem, durante 800 ms de espera e ao escolher o arquivo. A janela de tempo inclui a preparação inicial do volume pelo macOS. Em testes da janela de recuperação, prefira um volume oculto para medir pedidos adicionais da janela. Confira também a leitura de outro arquivo enquanto uma gravação aguarda resposta e a ausência de tráfego extra após o lote.

## Cópia entre volumes e conflitos no Finder

Use o ambiente de testes e o MinIO descritos acima. O exemplo não usa a área de transferência do sistema. Cada execução gera as próprias contas, arquivos, servidores e montagens de teste.

```sh
for caso in race companions conflict flush move-failure copy sequential attachments metadata return rename actions occupied interrupted-copy editor editor-race document document-empty document-race document-interrupt document-tags document-tag-conflict continuation package package-race; do
  MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP="$caso" \
    .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py || break
done
```

Por padrão as cópias usam `FileManager`. Para usar o processo do Finder nos casos com montagem, acrescente `MOUNTLY_FINDER_NATIVE=1` ao ambiente somente se o processo de teste já tiver autorização de Automação. O comando de cópia do Finder pode tocar o som de conclusão do Mac. O ensaio não muda o volume do som e não envia atalhos. A seleção passa por uma área de transferência privada. A verificação de atalhos na sessão gráfica é separada.

| Caso | O que conferir |
| --- | --- |
| `attachments` | Receber anexos via `NSItemProvider`. Copiar um arquivo vazio e outro de 2.097.153 bytes, gerar dados por demanda, cancelar antes de entregar e recusar um nome ocupado. Remontar em leitura e exportar cada item pela mesma API. Comparar originais, cópias e servidor. O caso usa representações temporárias do Foundation e dispensa movimentos do mouse. |
| `document` | Exercitar gravação direta, criação e substituição por `Data.write(.atomic)`, Salvar e Salvar Como por `NSDocument.writeSafely`. Depois da ejeção, verificar o servidor, as cópias anteriores e o AppleDouble. |
| `document-empty` | Gravar um conteúdo de zero bytes em arquivo existente e novo com as mesmas cinco operações. Conferir as versões anteriores, a origem do Salvar Como e a ausência de edições pendentes. |
| `editor` | Um processo AppKit abre o mesmo documento duas vezes, altera o texto, salva automaticamente, salva, exporta e usa Salvar Como. Outro processo lê os resultados após uma nova montagem. |
| `editor-race` | Provocar quatro conflitos, manter o documento editado e comparar o texto e os atributos exportados com as cópias no servidor. |
| `document-race` | Um segundo cliente altera o documento com o mesmo tamanho depois do envio temporário. A troca deve falhar, manter a versão externa e permitir exportar a edição pelo diário. |
| `document-interrupt` | Interromper antes da publicação, alterar o temporário, bloquear o destino e trocar a sessão. Repetir antes de o bloqueio registrar uma versão e com a condição de não substituir. Simular uma tentativa de mover o original após o desbloqueio e conferir sete edições comuns e quatro vazias pelo diário. Para os dois tamanhos, omitir o identificador do bloqueio na troca e tentar remover o temporário e mover o original após liberar o bloqueio. Em gravações de zero bytes, trocar o original ou o temporário e ocupar o destino antes da troca. Testar leitura sobreposta, arquivo vazio, duas substituições e uma pasta que recebe um arquivo de outro cliente. Conferir também três arquivos de outro cliente na pasta de trabalho antes da publicação e após invalidar a sessão. |
| `document-tags` | Comparar o salvamento direto, a troca atômica e o editor AppKit com o mesmo arquivo no disco local. Após ejetar, copiar o documento salvo e as duas versões anteriores para o Mac por uma nova conexão. Conferir as etiquetas, o atributo de teste e o recurso de 262.145 bytes, inclusive no servidor. |
| `continuation` | Reabrir quatro tamanhos de arquivo com o cabeçalho `If-Range` por data usado pelo macOS. Conferir o intervalo e os bytes devolvidos. Recusar data sem leitura anterior, intervalo fechado, validação vencida, sessão nova e mudança apenas no início do arquivo. No MinIO, comparar uma retomada com versão confirmada e outra de um arquivo criado antes de ativar o histórico. A primeira exige um HEAD e nenhum GET adicional. A segunda exige a releitura completa. Corromper só o início de um arquivo temporário isolado e exigir recusa. Repetir com `MOUNTLY_FINDER_DAV_QUOTED=1` para exercitar ETags entre aspas. |
| `package` | Criar um RTFD real com anexo e salvar com FileWrapper e NSDocument. Confirmar o nome novo nos serviços com renomeação de diretórios. Recusar a troca de um original e as operações de edição do pacote no S3. Remontar e conferir texto e anexos pelo AppKit e pelo servidor. |
| `package-race` | Introduzir um segundo cliente, interromper a sessão e verificar o destino durante a publicação. Conferir as cópias exportadas, inclusive o anexo vazio, os nomes no servidor e as reservas após a interrupção. |
| `document-tag-conflict` | Simular um segundo cliente ou a perda do bloqueio entre a publicação do texto e a limpeza dos atributos. Exigir recusa da limpeza, aviso para o documento certo e comparação independente de todos os arquivos no servidor. |
| `sequential` | [Enviar dois arquivos sobrepostos e copiar na hora](#recópia-imediata-após-o-envio). Conferir o tamanho sem listar a pasta, o corpo enviado em blocos e a recusa de exclusão em todos os casos. |
| `copy` | Nos seis protocolos, copiar uma seleção do Mac para o volume, do volume para o Mac e de um volume para o próximo. Após ejetar, comparar os arquivos diretamente nos servidores e nas pastas locais, inclusive os nomes Unicode, o arquivo vazio e a subpasta vazia. |
| `rename` | Copiar uma árvore, renomear e mover para outra pasta. Ejetar, montar com outro perfil e conferir a cópia no Mac, inclusive arquivos ocultos do usuário e pacote RTFD. Usar S3 como controle de cópia sem renomear a pasta. |
| `return` | Copiar a pasta inteira e ejetar. Montar para leitura com um perfil novo, trazer a pasta de volta e verificar arquivos ocultos, aspas, acentos, emoji, o pacote RTFD e os nomes que imitam reservas. Comparar também as reservas que permaneceram no servidor. Em SFTP, testar a criação, renomeação e remoção de nomes com aspas e barras invertidas e conferir seis posições em uma listagem de 5.001 arquivos. |
| `actions` | Duplicar duas vezes na mesma pasta. Usar os nomes escolhidos pelo Finder, renomear ambas as cópias com acentos e aspas e mover uma delas. Conferir os três arquivos e as reservas vazias depois da ejeção. |
| `occupied` | Recusar cópia sobre nome existente. Com o Finder, ler o arquivo e testar o mesmo comando com substituição. Conferir o anterior preservado no S3 e WebDAV e a recusa protegida nos servidores FTP, FTPS e SFTP. Repetir com `MOUNTLY_FINDER_DAV_QUOTED=1` para comparar listagens com e sem aspas no ETag. Testar ambas as opções com `MOUNTLY_FINDER_UNOPENED=1` para colar sem primeiro abrir o destino. |
| `metadata` | Gravar texto, tag, atributo próprio e um recurso de 70.001 bytes. Ejetar, remontar com outro perfil de leitura e copiar de volta. Comparar também a representação AppleDouble no servidor. |
| `race` | Alternar 24 leituras de dados e propriedades pela mesma conexão. Recusar uma criação quando o outro cliente já ocupou o nome desde a última consulta à pasta. Reproduzir por HTTP a sequência de criação, bloqueio, gravação, fechamento e limpeza. Intervir com outro cliente antes e depois do bloqueio, mudar um arquivo já existente, retirar a origem, gravar duas vezes com o mesmo tamanho e renovar a sessão. Mover um arquivo ainda bloqueado, liberar o bloqueio pelo novo nome, reenviar e conferir as duas edições externas depois de reutilizar o nome antigo. Conferir cada pendência, inclusive o último envio após o desbloqueio quando o cache já mostra a edição de outro cliente. Alterar ou remover um documento depois do GET e antes do LOCK ou do PUT sem bloqueio. Ler só o começo, exigir duas recusas de abertura sem token e impedir a exclusão automática. Conferir a releitura integral, a leitura do final do arquivo e dois salvamentos consecutivos. Em outro arquivo, mudar os bytes no servidor entre a prévia e a releitura, conservando o tamanho. Exigir aviso de conflito e conferir o conteúdo no servidor. Repetir com `MOUNTLY_FINDER_GUARD=1`. |
| `companions` | Reproduzir a abertura dupla do Finder, o arquivo vazio, o progresso de uma pasta e a chegada de atributos reais. Repetir o envio após o desbloqueio, sem identificador. Conferir a gravação do atributo verdadeiro e preservar tanto a edição concorrente quanto a cópia recuperável em caso de conflito. |
| `interrupted-copy` | Um processo descartável termina com o arquivo de destino aberto, sem enviar dados ou após 131.073 bytes. Repetir a cópia com o mesmo nome e alterar outro destino usando uma conexão independente. Conferir a origem, os bytes do outro cliente, as versões preservadas e os registros de atividade. |
| `conflict` | Gravar pelo segundo cliente depois da criação vazia e antes do primeiro bloqueio nativo. Exigir erro de abertura, alerta e originais intactos. |
| `flush` | Intervir depois da abertura ao receber o conteúdo. Exigir falha no Mountly e recuperação da edição mesmo se o chamador ignorar a falha de fechamento. |
| `move-failure` | Repetir a intervenção tardia com o comando de mover. Registrar se o chamador removeu a origem. Conferir o arquivo exportado por Pendências e os bytes do outro cliente. |

No caso `document-tags`, use `MOUNTLY_FINDER_TAGGED_READS=16` e `MOUNTLY_FINDER_TAGGED_PAIR=1` para abrir duas montagens independentes por vez e copiar cada uma das cinco versões em 16 rodadas por protocolo. A leitura dos atributos na própria montagem só acontece depois de uma divergência no destino local. A falha da primeira cópia permanece no resultado, mesmo que a próxima leitura recupere todos os atributos.

Com `MOUNTLY_FINDER_ROUNDTRIP=document` e `MOUNTLY_FINDER_BULK_READ=all`, copie uma pasta com 520 itens de cada volume antes de exercitar os cinco salvamentos. A variante `MOUNTLY_FINDER_BULK_READ=WebDAV` aplica o lote só a esse serviço. O verificador lê os arquivos do Mac e do servidor depois da ejeção. `swift test --filter 'finderOverflow|finderHistory|finderReads'` também testa o descarte de comprovantes de leitura, a rotação dos registros de gravação e a ocupação simultânea de todas as vagas de leitura.

Com `MOUNTLY_FINDER_GUARD=1`, os perfis de gravação usam a proteção contra exclusões do Finder, como nas novas conexões do aplicativo. Os casos `return`, `actions` e `occupied` sempre usam essa proteção. Na validação da versão, os seis casos de documento rodam primeiro sem a proteção e depois com `MOUNTLY_FINDER_GUARD=1` e `MOUNTLY_FINDER_DAV_QUOTED=1` para conferir o formato alternativo de versão no WebDAV. Repita `copy`, `metadata` e `return` com essa opção e com `MOUNTLY_FINDER_S3_UNVERSIONED=1` para validar também o S3 sem histórico. Nos outros ensaios de gravação, o MinIO tem versionamento ativo.

Com `MOUNTLY_FINDER_ROUNDTRIP=copy`, `MOUNTLY_FINDER_NATIVE=1`, `MOUNTLY_FINDER_GUARD=1` e `MOUNTLY_FINDER_DELAY=1`, o servidor FTPS implícito aguarda onze segundos antes de criar a pasta da seleção enviada pelo Mac. Confira se a pausa ocorreu uma vez, os arquivos chegaram completos e não houve aviso de exclusão nem cópia de segurança visível de uma reserva vazia. A pausa só existe no servidor de teste.

As contas FTP e FTPS são descartáveis e o ensaio força deliberadamente uma violação da regra de escritor exclusivo. Os resultados não garantem exclusão mútua contra clientes que desrespeitam essa regra. O laboratório testa os serviços em loopback e não substitui a validação em servidores reais.

### Recibos da seleção original

Nos modos `copy` e `interrupted-copy`, o laboratório de depuração tem uma referência independente para os tamanhos. Em `copy`, o Python grava um manifesto dos arquivos que gerou. O Swift compara a última confirmação de cada caminho com o manifesto mesmo se o Finder devolver um erro. A criação provisória só serve para um arquivo esperado de zero bytes. Uma nova gravação em andamento invalida o recibo anterior. Cada arquivo mantém até 12 eventos no teste, incluindo o tamanho declarado no PUT, o código de resposta da ponte e a contagem de bytes confirmada. A conferência do servidor depois da ejeção continua obrigatória.

No caso interrompido, `COPY interrupted` mostra apenas a criação vazia antes do primeiro byte. Depois de uma gravação de 131.073 bytes de um total de 3.145.733, a ponte pode receber um PUT que declara exatamente 131.073 e responde com sucesso. O teste reconhece o prefixo porque conhece a origem. O volume comum não recebe o manifesto e não consulta a área de transferência para inferir o tamanho original.

### Recópia imediata após o envio

O roteiro de lançamento inclui `sequential`. Para repetir com os seis serviços de teste, use um terminal na raiz do projeto.

```sh
export MOUNTLY_MINIO="$PWD/.build/tools/minio"
MOUNTLY_FINDER_ROUNDTRIP=sequential .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
MOUNTLY_FINDER_ROUNDTRIP=copy MOUNTLY_FINDER_NATIVE=1 MOUNTLY_FINDER_GUARD=1 .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
```

O primeiro comando dispensa o controle do Finder. O laboratório usa apenas arquivos novos em um volume de teste oculto e confere a identidade pelo descritor. Cria e reabre a reserva vazia, verifica a recusa do DELETE e ativa o [modo sequencial do WebDAVFS](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/webdav_fs.kextproj/webdav_fs.kmodproj/webdav.h#L575-L601). Após o primeiro MiB, abre um segundo arquivo, termina o segundo envio e o copia de volta antes de concluir o primeiro. Cada linha `STREAM` deve mostrar o mesmo tamanho nos três campos, um único envio em blocos e todos os bytes corretos na volta. A verificação externa lê o servidor e os arquivos locais após ejetar. Nos serviços com renomeação, exige exatamente duas reservas internas de tamanho zero.

O segundo comando usa a operação de cópia do Finder sobre dados sintéticos. O caso `copy` acrescenta aos 18 trajetos originais 12 cópias de volta para o Mac. Logo após o envio do Mac, usa FileManager para a volta. Logo após o envio de outro volume, usa o Finder para a volta. Sem `MOUNTLY_FINDER_NATIVE=1`, todas as cópias usam FileManager. Os tamanhos são conferidos antes de listar a pasta ou enviar outra seleção. As pastas vazias, os nomes e todos os conteúdos também são verificados após ejetar. A auditoria de metadados em depuração conta a presença de campos de data e pedidos de alteração de propriedades, sem registrar os valores dos cabeçalhos.

O [código publicado do cliente da Apple](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/mount.tproj/webdav_cache.c#L254-L266) conserva atributos por um intervalo. Uma reserva de tamanho zero pôde sobreviver ao envio sequencial até a próxima consulta. Por isso a ponte solicita [revalidação dos atributos](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/webdav_fs.kextproj/webdav_fs.kmodproj/webdav.h#L566-L573) depois de confirmar os bytes e antes de responder ao envio. A [invalidação abrange a montagem](https://github.com/apple-oss-distributions/webdavfs/blob/a239d37d7407700119e9c92f66f38ab0a296cb0f/mount.tproj/webdav_cache.c#L325-L339) e pode gerar novas consultas de metadados no uso seguinte. A implementação do sistema instalado pode diferir da publicação da Apple.

Cada montagem com escrita permite uma chamada por vez. Envios concluídos durante uma chamada dividem a próxima. O prazo de cada chamada é 150 ms para quem aguarda a resposta. Se o sistema ficar preso, a ponte libera quem espera, mostra um aviso e evita acumular chamadas até o retorno daquela operação. O prazo não interrompe a chamada do kernel. Um envio confirmado continua confirmado. Não há consulta periódica nem descritor permanente.

### Datas no Finder e na cópia local

O caso `copy` fixa a modificação do arquivo vazio e do binário às 12h17 UTC de dois dias antes do ensaio em quatro servidores de teste. O FTP e as duas variantes de FTPS do pyftpdlib emitem em UTC. O SFTP do laboratório usa o horário do Mac. As linhas `COPY dates` devem trazer o mesmo instante nos dois campos de cada arquivo desses quatro serviços no volume e no Mac. Repita com `MOUNTLY_FINDER_NATIVE=1` para conferir a cópia do Finder em vez de FileManager.

A [listagem LIST](https://www.rfc-editor.org/rfc/rfc959.html#section-4.1.3) pode omitir o fuso. A regra de [horários em UTC para comandos como MLSD](https://www.rfc-editor.org/rfc/rfc3659.html#section-7.5.2) não permite inferir o fuso de LIST. O Mountly aplica o [fuso escolhido para a conexão](../README.md#fuso-do-servidor), sem abrir uma segunda consulta nem trocar o comando que distingue links simbólicos.

O laboratório `copy` lê `st_birthtimespec` e `st_mtimespec` em arquivos conhecidos de cada servidor e nas cópias locais. Use o caso `gestures` abaixo com `MOUNTLY_GESTURE_EXTRA=` para conferir na interface. Arraste `São + 50% #1.bin` do Mac para o S3, depois do S3 para o SFTP e por último do SFTP para a pasta local `Volta`. A prévia em colunas e o arquivo em `Volta` devem ter datas válidas. Repita por colagem em uma rodada nova. Compare os dois resultados. No ensaio inicial, `FileManager` atribuiu uma data local válida mesmo quando o Finder preservou zero.

Só na resposta ao WebDAVFS, a ponte usa o horário de modificação da versão como referência de criação quando disponível, em UTC e com o [formato de DAV:creationdate](https://www.rfc-editor.org/rfc/rfc4918.html#section-15.1). A projeção é aproximada e pode mudar entre versões. Datas ausentes ou fora do intervalo aceito ficam sem esse campo. A ponte não grava metadados no servidor, muda os validadores nem consulta o serviço outra vez para calcular a data.

### Atalhos em uma janela do Finder

Para repetir a prévia do SFTP, use o caso vazio com `MOUNTLY_GESTURE_TRACE=1` no comando interativo abaixo. Copie o binário local para o S3 e do S3 para o SFTP com ⌘C e ⌘V. Selecione o item do SFTP, passe para a vista em colunas com ⌘3 e abra e feche a Visualização Rápida com a barra de espaço. Copie o arquivo para `Volta`. Feche a aba de teste e sinalize o fim. O laboratório compara a origem, as duas cópias nos servidores e o retorno ao Mac.

A opção de diagnóstico funciona no laboratório de gestos em depuração. Registra intervalos lidos, tamanho dos envios, forma Unicode do nome e resultados HTTP do arquivo sintético e de seu AppleDouble. O Finder pode pedir um bloqueio antes do fim da leitura. Nesse caso, `PREVIEW` com `LOCK 412` é uma recusa sem token. A sequência de requisições depende da versão do macOS e do cache. Uma falha de envio ou uma mudança da versão original continua reprovando o teste.

O caso `gestures` usa arquivos sintéticos, S3 com histórico no MinIO e SFTP local. A validação de versão usa `MOUNTLY_GESTURE_CONTROL=1`. Nesse modo, `FileManager` opera com montagens ocultas e deixa a área de transferência e as janelas do usuário intactas. Com `MOUNTLY_GESTURE_BUSY=1`, o teste mantém um arquivo aberto, exige a recusa da ejeção e lê os mesmos bytes antes de fechar o arquivo e tentar de novo.

```sh
for caso in selection duplicate conflicts same-folder outbound retry move-errors source-outage source-resume browse; do
  MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=gestures \
    MOUNTLY_FINDER_GUARD=1 MOUNTLY_GESTURE_EXTRA="$caso" \
    MOUNTLY_GESTURE_CONTROL=1 MOUNTLY_GESTURE_BUSY=1 \
    .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py || break
done
```

Para testar o teclado, execute **um caso por vez** em uma sessão gráfica. O exercício usa a área de transferência do sistema. Mantenha a janela restrita à pasta do ensaio. Tudo dentro dela, inclusive os objetos no servidor de teste, é descartável.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=gestures \
  MOUNTLY_FINDER_GUARD=1 MOUNTLY_GESTURE_EXTRA=selection \
  .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
```

Aguarde a criação de `ready` no caminho informado. Ele contém os nomes dos volumes desta rodada. No Finder, abra o caminho impresso após `FINDER STAGE` com ⇧⌘G. Use ⌘C e ⌘V para cada etapa.

| Valor de `MOUNTLY_GESTURE_EXTRA` | Ações no Finder |
| --- | --- |
| `browse` | Abra o SFTP, selecione o texto `Preview-SFTP.txt` e use a barra de espaço para abri-lo e fechá-lo na Visualização Rápida. Copie apenas `Read-SFTP.bin` para a pasta local `Volumes`. Repita no S3 com os arquivos de mesmo prefixo. Deixe alguns segundos entre as ações e anote os horários para comparar com o relatório. |
| `selection` | Selecione os três itens de `Origem` com ⌘A. Cole em `Entrada` no S3. Copie tudo dessa pasta para `Entrada` no SFTP. Copie a seleção do SFTP para `Volta`. Confira o documento vazio e a pasta vazia aninhada. |
| `duplicate` | Copie `São + 50% #1.bin` para o S3, do S3 para o SFTP e do SFTP para `Volta`. No SFTP, duplique com ⌘D e renomeie a duplicata para `Revisado.bin`. |
| `conflicts` | Copie o `Contrato.txt` local para cada pasta do S3. Interrompa em `Cancelar`, escolha **Manter Ambos** em `Ambos` e **Substituir** em `Substituir`. Copie `Mover.txt` local e use ⌥⌘V na raiz do S3. |
| `same-folder` | No S3 e no SFTP, selecione `Colar.bin`, use ⌘C e ⌘V na própria pasta e depois duplique `Duplicar.bin` com ⌘D. Deixe o Finder escolher os nomes. |
| `outbound` | Em cada volume, mova `Export-…` para a pasta local `Volta` com ⌘C e ⌥⌘V. Mova `Switch-…` para o outro volume com os mesmos atalhos. Ainda na pasta que recebeu o arquivo, use ⌘C nele e ⌘V em `Volta`. |
| `source-outage` | Do SFTP, mova `CutLocal.bin` para a pasta local `Volumes` e `CutRemote.bin` para a raiz do S3 com ⌘C e ⌥⌘V. Feche os dois diálogos de erro. O servidor encerra inclusive as novas conexões ao chegar na faixa interrompida. |
| `source-resume` | Repita os erros de `source-outage`. Ao fechar o segundo aviso, crie `peer-request` ao lado de `ready`. Aguarde `peer-ready`, que indica a liberação do SFTP depois das verificações locais. Repita os dois movimentos nas mesmas montagens. |
| `move-errors` | Use ⌘C e ⌥⌘V para mover `Guard.bin` do SFTP para a pasta local `Volumes`, `Late.bin` dessa pasta para o S3 e `Cross.bin` do SFTP para o S3. Feche os avisos sem tentar de novo. O SFTP protege os originais. Outro cliente grava no S3 durante os dois envios. Ao final, o laboratório confere o histórico, os dois originais remotos, a cópia de `Guard.bin` no Mac e os arquivos exportados do diário após a ejeção. Se o Mac conservar `Late.bin`, confere também os bytes dessa origem. |
| `retry` | O ensaio interrompe um processo antes do primeiro byte de `Before.bin` e depois de 131.073 bytes de `Prefix.bin` e `Peer.bin`. Cole `Before.bin` no S3 e interrompa. Cole outra vez e escolha **Manter Ambos**. Cole `Prefix.bin` e escolha **Substituir**. Para `Peer.bin`, siga a etapa abaixo antes de responder. |
| vazio | Faça o percurso do arquivo único, sem duplicar. |

Em `browse`, as linhas `BROWSE` trazem o horário Unix em milissegundos, protocolo, etapa, consultas LIST, HEAD e GET, bytes recebidos, falhas e pedidos à ponte. São contadores acumulados. Os bytes incluem a listagem. Cada linha `FINDER_READ` indica uma leitura de conteúdo solicitada à ponte, com o tamanho e o intervalo em bytes. O fim do intervalo é exclusivo. Os pedidos à ponte e ao servidor podem ter quantidades diferentes.

O controle sem janela exige zero GET ao listar e um único pedido completo do binário à ponte em cada volume. O macOS pode pedir blocos de 1 MiB em paralelo. Os dois destinos e todos os originais são comparados byte a byte depois da ejeção. A medição existe só no laboratório de depuração.

Nos dois casos de interrupção da origem, só a conta SFTP descartável permite a exclusão. O laboratório corta leituras de `CutLocal.bin` a partir de 1.048.576 bytes e de `CutRemote.bin` a partir de 8.000.000 bytes. Cada linha `CUT SFTP` registra arquivo, posição e instante do primeiro corte daquela conexão. O Finder pode iniciar consultas antes de ⌥⌘V. Diferencie as tentativas pelo horário. O controle oculto dispensa as ações manuais.

Sem a retomada, conferimos os originais nos servidores. Na repetição, a ponte verifica a presença de ambos os originais, a ausência dos destinos e o aviso da origem antes de liberar a conexão. Após a ejeção, o teste compara os dois destinos e o histórico do S3. O Finder pode criar uma versão vazia e transferi-la para a lixeira protegida antes da segunda tentativa. Tanto a versão quanto a reserva preservada precisam ter zero byte.

Em `retry`, cole `Peer.bin` no S3. Enquanto o Finder pergunta se deve substituir o destino, crie `peer-request` ao lado de `ready`. Aguarde o arquivo `peer-ready`, que confirma a nova versão no servidor. Só então escolha **Substituir**. O Finder deve recusar a operação. Neste Mac, o código exibido foi `-50`. O critério é a integridade das versões, independentemente da mensagem do sistema. Após a ejeção, o ensaio verifica os originais locais, os dois arquivos de `Before`, a cópia completa e os 131.073 bytes anteriores de `Prefix`, além do histórico de `Peer` sem remoção. O controle automático também intercala duas consultas `PROPFIND` com uma escrita do segundo cliente, sem ler o arquivo antes de solicitar `DELETE`. A resposta esperada é HTTP 412.

Feche só a aba de teste. Em outro terminal, crie o arquivo vazio `finish` ao lado de `ready` com `touch` no caminho indicado pelo ensaio. O prazo é de 15 minutos. A ejeção exige a identidade da montagem original. Se o Finder ainda estiver usando o volume, a rodada interativa aguarda e repete a solicitação sem forçar. O Python compara os originais, os destinos locais e os servidores após a ejeção. Em caso de erro interativo, o caminho preservado aparece no terminal. Verifique o conteúdo e as montagens antes de limpar o laboratório.

O caso [de interrupção](#repetir-uma-cópia-interrompida) reproduz também a sequência de consultas da janela visível. A ponte recebe uma consulta direta entre duas aberturas e outra após o segundo fechamento. O cliente tenta excluir a reserva e preencher o mesmo destino. O teste exige a recusa da exclusão, uma gravação confirmada sem alarme indevido e a preservação da versão concorrente quando outro cliente chega antes da exclusão.

O teste `outbound` configura a lixeira protegida na conta S3 de laboratório e permite a remoção no perfil descartável SFTP. Compara as quatro cópias locais e os arquivos que ficaram em cada serviço depois da ejeção. Confere diretamente as versões originais do S3 e a recuperação de cada item movido. Nenhum dos casos altera conexões configuradas no aplicativo.

### Retomada antes da lixeira protegida

```sh
swift test --filter finderReads
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=continuation \
  .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
```

O cliente de teste interrompe o GET nativo após ler 212.992 bytes de um objeto de 4.194.317 bytes. A primeira tentativa de remoção deve ser recusada. Ele pede dois trechos até o fim, a partir de 212.992 e 147.456. No arquivo de controle, um GET parcial comum continua insuficiente. Quando o macOS retoma pela data, a ponte exige que uma leitura independente do arquivo completo corresponda ao conteúdo preparado antes da interrupção. Outra tentativa altera um byte no começo do arquivo, sem mudar o tamanho, e atualiza os metadados vistos pelo Mac antes de pedir a remoção.

Apenas a retomada verificada e sem conflito pode gerar uma cópia na lixeira do S3. O início e os trechos finais precisam cobrir o conteúdo sem lacunas. Cada trecho é conferido na leitura da origem que precede a cópia. O limite é de oito trechos distintos, incluindo o primeiro. A permissão expira dois minutos depois da interrupção. A revisão do editor continua a exigir uma leitura completa. Para verificar a recusa com identificação reaproveitada, o ensaio `MOUNTLY_VERSIONS=1` usa resumos divergentes do corpo inteiro e de um trecho contido nele.

### Caminhos de origem e controles de progresso

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=source-paths \
  MOUNTLY_FINDER_NATIVE=1 .build-fixtures/bin/python scripts/test_resources.py -- \
  .build-fixtures/bin/python scripts/fixtures.py
```

O comando usa a operação de cópia do Finder com uma montagem oculta de S3 e 50 pastas de origem. Cada uma contém um documento e uma pasta vazia. O ensaio confere os originais no Mac e, depois da ejeção, os nomes, os bytes, todas as versões e a ausência de exclusões no MinIO. A mesma rodada sem `MOUNTLY_FINDER_NATIVE` usa `FileManager`. O caso `companions` envia também registros quase idênticos ao controle, mas com FinderInfo, bytes no mapa de recursos ou tamanho de origem desconhecido. Eles precisam permanecer íntegros nos seis servidores.

### Troca de sessão com leituras em andamento

```sh
swift test --filter 'readSessionReset|readActivity'
swift test --sanitize=thread --filter 'readSessionReset|readActivity'
```

O teste de reconexão retém a fila serial do volume enquanto troca de sessão. O novo leitor deve encontrar o medidor vazio e o aviso de interrupção dessa leitura deve continuar visível quando a fila concluir a limpeza do transporte. O progresso de 17 bytes da nova sessão deve permanecer sem os 41 da anterior ou os 51 de uma resposta atrasada. O teste de ejeção encerra leituras sem mudar a geração da rede e simula erros tardios de conteúdo e atributos. Os observadores de diagnóstico podem consultar o estado da sessão durante a entrega de um intervalo de bytes.

### Avisos de leitura no aplicativo empacotado

O ensaio sobe um servidor SFTP descartável e executa o app de teste, com identificador separado e a conta do laboratório. A montagem fica fora do Finder. O aplicativo copia dois arquivos com `FileManager`, exige uma falha no começo da primeira leitura e outra perto do fim da segunda. Sem injetar avisos, confere o estado da barra de menus, renderiza **Transferências** e consulta os indicadores pelo mesmo método que atende ao Finder.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_MOUNTED_WARNINGS=1 \
  MOUNTLY_WARNING_OPTIMIZED=1 MOUNTLY_LANG=pt-BR .build-fixtures/bin/python scripts/fixtures.py
```

Com `MOUNTLY_WARNING_OPTIMIZED=1`, o binário usa a compilação otimizada do laboratório de desempenho. Sem essa opção, usa a de depuração. A imagem do painel fica em `.build/views/pt-BR/interrupted-reads.png`. Use `MOUNTLY_LANG=en` para conferir a versão em inglês. O teste fecha o aviso mais recente e verifica se o anterior continua acessível. Depois libera as leituras no servidor, copia os arquivos de novo e ejeta. A conferência independente exige os dois originais, as duas cópias completas e nenhum arquivo parcial.

### Recuperar uma gravação interrompida pelo aviso

O [mesmo comando](#avisos-de-leitura-no-aplicativo-empacotado) monta uma segunda pasta SFTP com gravação habilitada e proteção de exclusões. O cliente copia um arquivo sintético de 3.145.752 bytes para o volume. O servidor escreve 32 bytes do temporário e corta a conexão. O teste registra se a cópia local retornou um erro. Em ambos os casos exige uma única tentativa, um aviso associado ao documento e uma pendência verificada com todos os bytes.

O app ejeta, consulta o nome registrado em **Localizar no servidor** e salva a imagem do menu em `.build/views/pt-BR/interrupted-save.png`. O ensaio escolhe um nome livre no lugar do usuário no painel de **Salvar cópia…** e verifica o original, o arquivo exportado e a pendência. Depois dispensa o aviso e remonta. Apenas o caminho do destino deve ter a marca de pendência. A segunda ejeção precisa preservar os dados.

Em separado, o servidor confere o conteúdo do temporário pelo nome exato que o aplicativo leu no registro e verifica se apareceu um destino vazio. O teste só remove o registro em `TestPending` da conexão descartável. Os estados do servidor ficam restritos à pasta temporária do laboratório.

### Revalidar uma cópia do macOS

Na bateria `continuation`, o cliente primeiro lê o arquivo inteiro. Outro escritor troca um byte que o pedido de retomada não inclui. O laboratório de FTP reaplica a mesma data às duas gravações em FTP, FTPS explícito e FTPS implícito. Nos outros três serviços o teste simula uma versão mais recente em cache. O pedido do volume com `If-Modified-Since` deve receber o conteúdo atual, inclusive o prefixo. Para um cliente HTTP comum, a [validação por data](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.3) permanece habilitada.

O comando abaixo acrescenta uma montagem FTP real à reprodução determinística. O cliente lê o arquivo, outro cliente envia a revisão e o teste espera 65 segundos para o macOS renovar a cópia. O log `REVALIDATION mounted FTP` lista as respostas aos GETs e os nomes dos validadores recebidos. Depois da ejeção, um processo independente compara o arquivo local e os dados no servidor.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=continuation \
  MOUNTLY_NATIVE_REVALIDATION=1 .build-fixtures/bin/python scripts/fixtures.py
```

### Edição em um processo AppKit

O exemplo usa um editor descartável com `NSDocumentController`, `NSTextView` e `NSDocument`. Antes de montar, o teste faz as mesmas operações em uma pasta local. O painel de abertura recebe a pasta e o de salvamento recebe a pasta e o novo nome. As janelas ficam invisíveis, sem solicitar o foco, alterar os recentes ou usar a área de transferência. A navegação e os cliques em aplicativos de terceiros ainda exigem uma sessão interativa.

Cada revisão leva um atributo próprio. O processo seguinte reabre cada documento, confere esse atributo e lê o texto com `NSFileCoordinator`. O verificador independente lê o índice de atributos de cada AppleDouble, compara os bytes das revisões correspondentes e procura arquivos extras no servidor. O macOS pode agrupar atualizações da data do último acesso.

Para reproduzir a corrida entre o acesso ao documento e a atualização do último uso, execute o editor várias vezes em diretórios separados da mesma montagem. A opção `MOUNTLY_EDITOR_FOCUS` aceita o nome exato de um dos seis serviços e `MOUNTLY_EDITOR_ROUNDS` permite de uma a 40 sequências. A conferência no servidor inclui cada pasta, mesmo se o processo do editor tiver retornado erro.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=editor \
  MOUNTLY_EDITOR_FOCUS=WebDAV MOUNTLY_EDITOR_ROUNDS=16 MOUNTLY_EDITOR_TRACE=1 \
  MOUNTLY_EDITOR_COORDINATED=1 .build-fixtures/bin/python scripts/fixtures.py
```

Com `MOUNTLY_EDITOR_TRACE=1`, o controle local tenta um bloqueio exclusivo sem espera enquanto outra abertura do mesmo arquivo tem um bloqueio compartilhado. `EDITOR LOCK` compara o retorno local com o da montagem. O valor zero em `exclusive` significa que a segunda tentativa teve sucesso.

O editor confere o atributo durante a abertura em `NSDocument.read`, após fechar o documento e dentro de `NSFileCoordinator`. O modo comum confere também a tabela ativa do arquivo auxiliar após fechar o documento na montagem. O teste pede os nomes dos atributos em até 1 KiB inicial, mede o comprimento, lê o valor, confirma os bytes com o mesmo código usado pelo Mountly e mede o comprimento de novo. O modo `MOUNTLY_EDITOR_COORDINATED=1` faz a leitura coordenada logo após fechar, pedindo primeiro o atributo em um espaço de tamanho conhecido. Uma primeira amostra incorreta sempre falha, mesmo que a segunda seja correta. O teste não usa nenhuma espera para encobrir mudanças.

Se a data do último uso ocupar uma nova entrada, o diagnóstico compara o valor devolvido com os bytes da tabela na posição calculada para o atributo anterior. Também verifica que o campo ativo da nova tabela tem o conteúdo esperado. `index=true` indica que a amostra incorreta coincide com bytes do índice. `stable=false` indica que a rotina do Mountly recusou a amostra. `EDITOR_RESPONSE` só registra operações dos três arquivos auxiliares sintéticos com os números da rodada e do documento, horário em milissegundos, etapa, método, resultado HTTP, nomes dos validadores presentes e número de envios locais. A instrumentação da ponte só existe na compilação de depuração.

Em `editor-race`, o segundo escritor troca o original durante o salvamento automático e **Salvar**. Também ocupa destinos novos antes da exportação de cópia e de **Salvar Como**. A operação deve retornar erro e o editor deve continuar associado ao original com a alteração aberta. Com o volume ainda montado, o teste confere os quatro pares de recibos e exporta cada par para uma nova pasta local. Após a ejeção, confere também as exportações individuais. Os arquivos de texto e os arquivos `.appledouble` precisam ter os mesmos bytes das versões provisórias registradas no servidor. Cada rascunho tem três etiquetas. O teste Swift lê os nomes pelo macOS e a conferência externa lê o atributo com `xattr`, compara nomes e cores e exige que o atributo particular do editor tenha ficado apenas no arquivo separado. Uma versão anterior pode ter sido registrada entre a escrita desse atributo particular e a das etiquetas. A versão final precisa ter ambos. O [laboratório Docker](#disco-do-mac-e-edição-pelo-linux) repete a disputa com um cliente Linux.

### Repetir uma cópia interrompida

O ensaio `interrupted-copy` usa um processo filho que abre um arquivo novo com criação exclusiva e sai com o descritor aberto. A origem tem 3.145.733 bytes. Um arquivo vazio legítimo serve de controle. O teste não encerra nenhum processo do sistema. A rodada padrão usa `FileManager` e exige a recusa do destino ocupado. Para pedir ao Finder que primeiro recuse e depois tente substituir, com autorização de Automação já disponível, use o comando abaixo.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_ROUNDTRIP=interrupted-copy MOUNTLY_FINDER_NATIVE=1 \
  .build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/fixtures.py
```

A montagem de teste usa a proteção de exclusões. Repita com `MOUNTLY_FINDER_DAV_QUOTED=1` para conferir também o ETag forte na listagem WebDAV. O Python lê o servidor sem usar a montagem após a ejeção. `swift test --filter finderEmptyReservationInspectedAfterClose` cobre consultas concorrentes, mudança de sessão, variações de grafia, rotação do histórico e a atividade de outra pasta na mesma seleção. Para conferir a apresentação da contagem em bytes, use `MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh pt-BR` ou `en` e veja `upload-counts.png` na pasta de prévias do idioma.

### Salvar Como em pacotes RTFD

```sh
for modo in package package-race; do
  for proteger in 0 1; do
    MOUNTLY_FINDER_ROUNDTRIP="$modo" MOUNTLY_FINDER_GUARD="$proteger" \
      MOUNTLY_MINIO="$PWD/.build/tools/minio" .build-fixtures/bin/python scripts/fixtures.py || break 2
  done
done
```

O controle local grava um RTFD e reabre o texto e o anexo no AppKit. Em volumes de rede, o teste usa `FileWrapper.write` e `NSDocument.writeSafely`. Depois da ejeção, um perfil novo verifica cada pacote. O Python compara os arquivos diretamente no servidor, inclusive as entradas ocultas. O S3 permanece como controle de recusa porque não há uma operação equivalente para renomear o conjunto de objetos.

Em `package-race`, o cliente reproduz a sequência de gravação e fechamento do WebDAVFS na ponte local. SFTP, WebDAV, FTP e os dois modos FTPS recebem uma gravação sem interferência e nove com falhas. Outro cliente acrescenta um arquivo, altera bytes mantendo o tamanho ou ocupa o destino. Também há anexo aberto, subpasta, troca de sessão antes e depois de renomear, mudança do texto já no destino e inserção de um arquivo durante a verificação final. O teste desafia a limpeza automática dos dois caminhos depois de trocar a sessão novamente. No caso de interrupção após a renomeação nos serviços que usam reservas, exige duas reservas vazias com o mesmo emissor, identificadores distintos e o nome esperado.

Com a compilação 282, cada rodada de `package-race` exige 30 exportações de pacotes completos e 90 de arquivos avulsos. As falhas com arquivo ainda aberto, subpasta ou sessão inválida antes do fechamento precisam manter os arquivos independentes sem oferecer um conjunto confirmado. `swift test --filter finderPackageRecovery` reabre duas tentativas com o mesmo nome, altera a área de trabalho durante a cópia e percorre até 64 arquivos distribuídos em páginas diferentes.

```sh
for idioma in pt-BR en; do
  MOUNTLY_PENDING_TEST=192 MOUNTLY_PENDING_IDLE=3 scripts/smoke.sh "$idioma" || break
done
```

O teste de interface prepara a janela de salvar do AppKit sem exibi-la. Um seletor de teste cancela, tenta repetir a ação e indica dois destinos, um ocupado e outro livre. O AppKit reabre o pacote e compara o texto e os bytes do anexo. Confira as imagens em `.build/views/{pt-BR,en}/pending-package.png`.

### Reservas depois de renomear uma pasta

`swift test --filter finderReservation` cobre a mesma pasta com outro perfil, pastas aninhadas, outro servidor, reutilização do nome anterior, falhas na leitura do registro e mudanças concorrentes. `MOUNTLY_RESERVATION_SCALE=1 swift test --filter finderReservationFullDirectoryMap` compara mil emissões com e sem histórico e confirma o limite local. Apenas identificadores de pastas e a verificação de integridade ficam no atributo estendido da pasta de pendências. A renomeação confere a listagem da pasta de origem e a de destino, uma única vez quando coincidem, sem listar os descendentes.

### Consultas em pastas grandes pelo Finder

Meça o acesso à página e a conferência do nome depois que a lista do servidor já chegou. O teste usa um processo por execução. Não monta volumes e não depende de rede. O controle recalcula a lista visível e percorre a página para localizar o nome. O segundo caminho usa o índice de nomes da mesma listagem e guarda as posições visíveis até a atualização ou o descarte da pasta.

```sh
for usar in 0 1 1 0; do
  MOUNTLY_FINDER_LIST_COST=100000 MOUNTLY_FINDER_LIST_ROUNDS=120 \
    MOUNTLY_FINDER_LIST_REUSE="$usar" swift test --scratch-path .build/bench-release \
    -c release -Xswiftc -DMOUNTLY_BENCH --filter finderListProjectionCost || break
done
```

Cada processo mede os mesmos nomes, primeiro sem reservas e depois com uma reserva válida antes do primeiro nome. Em `PAGES`, confira `first_us` para a preparação da primeira página e `hit_ns` e `cpu_ns` para o tempo médio e a CPU do processo por consulta posterior. `name_bytes` deve ser o mesmo em todas as rodadas. `peak_rss` é o máximo de memória residente do processo de teste até a amostra, em bytes.

Para conferir a integração, use o caso `return` da [cópia entre volumes](#cópia-entre-volumes-e-conflitos-no-finder). A mesma pasta no SFTP precisa mostrar 5.001 nomes e o servidor deve preservar 5.002 registros. Os testes `finderDirectory` também verificam a troca da listagem durante uma leitura e a liberação das posições quando o cache fica ocioso.

### Custo da ponte de leitura

Os dois ensaios abaixo usam o perfil de demonstração em loopback, sem montar discos. Cada número representa a quantidade de chamadas de cada método por rodada. O primeiro mede o custo conjunto do cliente e do servidor. O segundo executa o cliente Python em outro processo e mede a CPU e a memória do servidor Swift. Ele repete três rodadas por método e acompanha o repouso após a última consulta.

```sh
MOUNTLY_BRIDGE_READ_COST=800 swift test --filter finderBridgeReadCost
MOUNTLY_BRIDGE_PEER_COST=2400 MOUNTLY_BRIDGE_PEER_QUIET=120 swift test --filter finderBridgePeerCost
MOUNTLY_BRIDGE_PEER_REUSE=1 MOUNTLY_BRIDGE_PEER_COST=2400 MOUNTLY_BRIDGE_PEER_QUIET=120 \
  swift test --filter finderBridgePeerCost
```

O cliente Python fecha cada conexão por padrão. Com `MOUNTLY_BRIDGE_PEER_REUSE=1`, envia os pedidos de uma rodada na mesma conexão e precisa abrir outra a cada 4.096 consultas. Para testar a renovação automática, escolha uma contagem acima de 4.096. A saída `LOOPBACK` dos ensaios com montagem informa quantas conexões o sistema realmente abriu e quantos pedidos chegaram. Uma conexão pode carregar várias leituras seguidas e uma gravação final. O limite de espera pelo próximo pedido é de cinco segundos. O limite não se aplica à transferência de um arquivo aberto.

Confira a mediana e o percentil 95 em microssegundos, o tempo de CPU por consulta e a memória física em KiB. Durante o repouso, o tempo de CPU é o total do intervalo desde a amostra anterior. A contagem de requisições ao armazenamento deve permanecer estável.

## Cópia nativa pelo Finder

Com MinIO e o ambiente Python de testes, execute o comando abaixo. O laboratório cria apenas dados sintéticos. A cópia usa a área de transferência normal do Finder.

```sh
MOUNTLY_MINIO="$PWD/.build/tools/minio" MOUNTLY_FINDER_LAB=1 .build-fixtures/bin/python scripts/fixtures.py
```

Abra o arquivo indicado na linha `FINDER LOG` para consultar as origens e os destinos temporários. Para cada um dos volumes de leitura, edição e rede, selecione o arquivo indicado em `SOURCE`, pressione ⌘C, aguarde alguns segundos e cole com ⌘V nas pastas `Cold` e `Warm`. Use a mesma seleção para as duas colagens. Feche as abas de teste. Com `MOUNTLY_FINDER_LAB=network`, somente a ponte de rede participa.

A amostra de 150 ms registra alterações dos contadores de tráfego e cache. O tamanho do arquivo no destino é apenas uma indicação de progresso. O laboratório aguarda mais 15 segundos após detectar todos os tamanhos e tenta ejetar sem forçar. O limite para completar o ensaio é de dez minutos. O Python lê os originais diretamente no servidor e compara todos os bytes das duas cópias após a ejeção. Os arquivos temporários são descartados. Não use essas pastas para documentos pessoais.

### Atividade da leitura nativa

```sh
swift test --filter 'readActivity|nativeReadStage'
scripts/smoke.sh pt-BR
scripts/smoke.sh en
for caso in down stale reused resume copy seek; do
  .build-fixtures/bin/python scripts/finder_network_drag.py "$caso" --probe --skip-build
done
.build-fixtures/bin/python scripts/finder_network_drag.py parallel --probe --mib 128 --quiet 12 --sidecar --skip-build
```

Compare `Native delivered` com o tamanho esperado. O teste usa o volume montado e observa os mesmos intervalos do painel. Nas três recusas a contagem deve ser zero. Uma leitura bem-sucedida pode ter intervalos repetidos. Compare `Remote reads` para saber se a repetição exigiu outra consulta à origem. A confirmação do destino é independente dos dois contadores. A bateria de protocolos inclui o cancelamento antes do primeiro bloco e a leitura parcial de 400.005 bytes. Os testes de interface gravam `.build/views/<idioma>/network-preparing.png` com dados de exemplo.

### Duas cópias grandes pelo Finder

Para comparar a primeira colagem com uma segunda sem remontar o disco, use um destes comandos. Os destinos são privados e temporários. O ensaio de 50 GB precisa de espaço para as duas cópias e uma reserva de 12 GiB.

```sh
python3 scripts/large_copy.py --release --finder --ahead 0 --bytes 4194304
python3 scripts/large_copy.py --release --finder --ahead 0 --bytes 50000000000
```

Abra no Finder o diretório indicado por `FINDER source`. Selecione apenas `sample.bin`, pressione ⌘C e espere alguns segundos antes de colar. Volte um nível, abra `Cold` e use ⌘V. Depois da conclusão, cole novamente em `Warm`. O teste não lê a área de transferência. Ele mede a criação do destino, o prefixo e o final com amostras a cada 100 ms, os GETs da origem, a memória máxima do processo e a alocação dentro das duas pastas. O tempo inclui a variação da amostragem e da abertura do arquivo.

A presença do final é apenas um sinal para aguardar a estabilização e ejetar o disco. O teste só passa após conferir as duas cópias inteiras fora da montagem, bloco a bloco, contra a referência sintética independente. Um erro mantém o diretório do ensaio interativo para inspeção. O laboratório exclui arquivos pessoais, contas externas e despesas de tráfego. A vazão em loopback não prevê a taxa de um bucket distante.

## Ensaios adicionais da compilação 15

- `scripts/build.sh` extrai as quatro ações do Atalhos dos valores constantes produzidos pelo compilador. A montagem do pacote confere os identificadores antes da assinatura. Use o Xcode completo com o sistema de build padrão deste pacote.
- Para repetir os ciclos de montagem e ejeção, use o comando abaixo em uma sessão gráfica. Os três grupos são criados em sequência e cada medição começa após o aquecimento. O coletor registra CPU, RSS, memória física, categorias agregadas de memória e contadores remotos. Compare também as linhas `DETACHED` após cada ejeção.
- Em dois processos, `MOUNTLY_LAB_PAIR=1` também intercala um gravador após a leitura das pré-condições de cópia, movimentação e exclusão. O primeiro cliente deve recusar a operação. A referência em Python verifica o conjunto completo de versões e marcadores de exclusão.

```sh
MOUNTLY_BENCH_TAG=Cycles24 MOUNTLY_BENCH_REQUIRE_QUIET=1 MOUNTLY_BENCH_COUNTS=24,24,24 MOUNTLY_BENCH_CYCLES=1 MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_AUTO=mixed MOUNTLY_BENCH_HIDDEN=1 MOUNTLY_BENCH_WARMUP=35 .build-fixtures/bin/python scripts/network_benchmark.py 15
```

### Vídeo, miniaturas e leitura sob demanda

Com `ffmpeg` com o codificador `libx264`, uma sessão gráfica e cerca de 1 GiB livre, execute na raiz do projeto.

```sh
python3 scripts/media_lab.py --release --delay-ms 10 --json /tmp/mountly-video-10.json
python3 scripts/media_lab.py --release --skip-build --delay-ms 40 --json /tmp/mountly-video-40.json
python3 scripts/media_lab.py --release --skip-build --delay-ms 80 --json /tmp/mountly-video-80.json
```

O laboratório cria 36 segundos de vídeo sintético em 720p a 24 quadros por segundo. Cada modo usa um nome e uma montagem de leitura novos. A origem em loopback exige intervalo e versão. A leitura completa compara a quantidade, os comprimentos e o SHA-256 das amostras comprimidas com a leitura direta em APFS. A reprodução exige imagens decodificadas pelo AVPlayer por seis segundos. As buscas verificam cinco tempos exatos e a miniatura vem do Quick Look via `qlmanage`. O cancelamento ocorre durante a primeira resposta atrasada. O teste confere o repouso após escoar os pedidos em curso.

O JSON opcional só cria arquivos novos. `demand` guarda os intervalos entregues à montagem e `origin` os intervalos pedidos ao servidor. `extra` conta os bytes distintos pedidos à origem que ficaram sem uso. `repeated` soma os bytes pedidos mais de uma vez. `tail` mede os bytes adicionais observados depois do retorno da operação local. A taxa em uma leitura completa usa bytes distintos e inclui o processamento do AVFoundation. Evite `--skip-build` após alterar o código.

### Arraste entre volumes no Finder

Os ensaios usam arquivos gerados pelo laboratório. As origens ficam em loopback. Os comandos com `--probe` operam sobre o volume montado pelas APIs de arquivos, sem assumir o controle do Finder. Compile antes de reutilizar os testes.

```sh
swift build --build-tests
.build-fixtures/bin/python scripts/finder_failures.py move --probe --skip-build
for caso in copy move delete race same lost down stale reused resume seek parallel; do
  .build-fixtures/bin/python scripts/finder_network_drag.py "$caso" --probe --skip-build
done
for caso in copy move same; do
  .build-fixtures/bin/python scripts/finder_network_drag.py "$caso" --probe --skip-build --slow
done
```

O primeiro comando com `move` copia do disco de leitura e tenta remover o original. O segundo laboratório usa um WebDAV com escrita e lixeira exigida. `race` muda a versão depois da cópia. `same` muda o conteúdo no meio do arquivo e repõe o horário, mantendo tamanho e ETag. Nos dois casos o servidor precisa conservar a edição no nome original. Em `lost`, a resposta de um MOVE já aplicado é substituída por um erro 502. O histórico deve indicar revisão e o servidor deve observar um único MOVE. Para usar o Thread Sanitizer, compile os testes com `--sanitize thread --scratch-path .build/tsan-rc` e acrescente `--thread` ao laboratório WebDAV.

Com `--slow`, a origem pausa o GET principal por 450 ms depois do primeiro MiB. O processo externo lê até o fim do arquivo em blocos de 1 MiB, como faria um aplicativo que desconhece o tamanho. A origem tem 8 MiB e 113 bytes. O teste falha se faltarem bytes, se aparecerem zeros a mais ou se qualquer byte divergir. A cópia e a versão retida são lidas novamente depois da ejeção. O teste HTTP `networkVolumeNeverSatisfiesNativeReadsWithShortOrShiftedRanges` cobre também a resposta quando o sistema pede um intervalo maior que o trecho restante.

#### Movimentação protegida de arquivos grandes

Com os testes já compilados, varie o tamanho para exercitar as releituras alinhadas que acompanham um GET longo.

```sh
for caso in move same lost; do
  .build-fixtures/bin/python scripts/finder_network_drag.py "$caso" --mib 128 --probe --skip-build --slow
done
.build-fixtures/bin/python scripts/finder_network_drag.py move --mib 512 --probe --skip-build --slow
```

Espere exatamente dois GETs completos por caso, um para a cópia e outro para conferir a origem. `Native delivered` pode superar o tamanho do arquivo. Em `same`, a versão alterada deve permanecer onde estava. Em `lost`, confira um único MOVE e um pedido de revisão. O controlador lê os bytes do destino e da origem ou do arquivo retido após a ejeção.

#### Interrupções antes da abertura no Mac

Os casos `down`, `stale`, `reused` e `resume` fecham a conexão da origem depois de 1 MiB. A segunda requisição precisa repetir o intervalo completo com o mesmo `If-Match`. Os dois primeiros casos respondem com 503 ou 412. O terceiro altera os dois lados do corte enquanto preserva tamanho, horário e identificador. Os três devem recusar a abertura pelo macOS, sem arquivo no destino nem remoção da origem. Em `resume`, a nova resposta ainda tem o conteúdo original e a cópia deve conferir até o último byte.

O caso `seek` lê um trecho perto do fim e volta ao início. Em `parallel`, a origem só libera a transferência após o outro cliente listar a pasta e ler um arquivo diferente. Ambos exigem uma única leitura do arquivo grande na origem. Use `swift test --filter nativeRead` para conferir o temporário anônimo, a mudança de sessão, os intervalos e o corte dentro de um bloco. O teste `scripts/power_cut.py` também verifica o espaço reservado para o macOS em uma imagem descartável.

#### Memória durante a cópia de rede

Use `.build-fixtures/bin/python scripts/test_resources.py -- .build-fixtures/bin/python scripts/finder_network_drag.py parallel --probe --mib 256 --quiet 5`. Com `copy` em lugar de `parallel`, a leitura não tem a barreira para abrir outro arquivo. A medida inclui o processo de testes Swift. O servidor Python e o cache do macOS rodam fora dele. Os pedidos observados após a cópia incluem acessos de outros processos no Mac.

A linha `Remote reads` deve mostrar um único GET completo na cópia fria sem interrupção. A janela de 8 ms aceita no máximo uma continuação do temporário verificado. Exige correspondência exata de caminho, metadados, versão forte e sessão. Depois de um bloco alinhado de 1 MiB, só admite um próximo bloco alinhado à frente. Depois de uma leitura alinhada de 32 KiB, só aceita o bloco de 1 MiB correspondente ou o imediatamente seguinte.

Desde a compilação 232, o cliente que já chegou durante a resposta completa e ainda consulta os metadados conserva a oportunidade de ler até 1 MiB. A ponte anota a chegada da conexão antes da interpretação dos cabeçalhos apenas se houver uma única transferência elegível. Um identificador não guarda bytes. A autenticação e as condições do pedido continuam obrigatórias. Uma conexão que só apareceu após a conclusão, sem uma sequência observada, precisa consultar a origem. Nesse caso um GET adicional é preferível a reutilizar uma versão sem evidência de continuidade.

Use `swift test --filter nativeRead`. Os testes de `NativeReadStage.swift` invertem de forma determinística a ordem de conclusão e consulta dos metadados. Cobrem também troca de sessão, expiração, abertura posterior, abandono da conexão, mais de uma transferência, liberação sem novos acessos e recusa de uma versão fraca.

Para exercitar a consulta de metadados do macOS, use `parallel --probe --mib 64 --quiet 8 --sidecar`. Nesse ensaio, o volume de teste libera o cache e a conexão após um segundo. O teste procura `._.` a cada segundo no volume montado e confere a contagem de pedidos e a conexão no fim. Sem `--sidecar`, use `copy --probe --mib 512 --quiet 125` para medir a cópia e o repouso sem consultas induzidas. `NativeRootProbe.swift` exercita o mesmo caminho pela ponte, incluindo a alteração externa, uma nova listagem da raiz e a troca de sessão.

Os testes de `DAVResume.swift` rodam com `scripts/fixtures.py`. A origem mantém o identificador e altera o conteúdo entre leituras. A bateria inclui pontos salvos no primeiro byte, dentro de um bloco, no penúltimo e no último byte, uma pausa com outro cliente, cache no SSD, uma cópia menor que 2 MiB e uma conexão mantida em uso. Compare o resultado das duas cópias e o estado do arquivo parcial em cada recusa.

Para conferir o gesto real, execute um comando por vez. Escolha `copy`, `option` ou `move`.

```sh
.build-fixtures/bin/python scripts/finder_failures.py copy --skip-build
.build-fixtures/bin/python scripts/finder_network_drag.py move --skip-build
```

1. Abra no Finder as pastas impressas como `SOURCE` e `TARGET`. Use somente `sample.bin` do laboratório. O WebDAV também exibe `Reference.txt` para conferir a pasta de origem.
2. Arraste para o espaço livre de `TARGET`. Solte sem modificador em `copy`, com ⌥ em `option` ou com ⌘ em `move`. No disco S3 de leitura, confirme se o Finder fez uma cópia. No WebDAV, espere que o arquivo de origem seja retido com o nome de recuperação em `move`.
3. Aguarde o Finder concluir a operação e feche as janelas de teste. Antes de dez minutos, execute `touch` com o caminho indicado por `STOP`. O controlador verifica os bytes após a desmontagem. Se o ensaio falhar, a pasta é conservada para inspeção.

Para repetir o cancelamento e a falta de espaço, use os ensaios abaixo e arraste em vez de colar. A inspeção da cópia é feita pelo controlador do ensaio, que conhece o destino. O app não observa pastas arbitrárias do usuário.

### Falhas de cópia no Finder

Os quatro ensaios usam um disco local exFAT de leitura e uma origem S3 descartável em loopback. A opção `--probe` faz a leitura diretamente pelo sistema de arquivos, exige erro quando a versão muda e confere a causa que alimenta o painel. A verificação de versão roda este ensaio sem precisar de interação.

```sh
python3 scripts/finder_failures.py changed --probe
```

Para reproduzir a experiência no Finder, execute uma linha de cada vez. O laboratório aguarda até dez minutos. Abra `SOURCE` no Finder, copie `sample.bin` com ⌘C e cole com ⌘V em `TARGET`. Não use arquivos pessoais no laboratório. Após observar o resultado, feche as abas do ensaio e execute `touch` com o caminho completo impresso depois de `STOP`. O teste ejeta a origem sem forçar e confere o destino.

```sh
python3 scripts/finder_failures.py exists
python3 scripts/finder_failures.py cancel
python3 scripts/finder_failures.py changed
python3 scripts/finder_failures.py full
python3 scripts/finder_failures.py full --probe
```

- Em `exists`, escolha **Manter ambos**. O teste exige o original intacto e uma segunda cópia cujo conteúdo é conferido bloco a bloco.
- Em `cancel`, interrompa pelo botão de parar do Finder durante a cópia. A origem aguarda 500 ms por pedido. Deve ter havido transferência parcial e nenhum alerta de erro remoto.
- Em `changed`, a origem simula outro escritor com uma resposta 412 após pelo menos 16 MiB. O comprimento anunciado permanece o mesmo. O Mountly deve recusar a versão diferente e registrar a causa.
- Em `full`, confira o erro de capacidade. A imagem de destino é APFS de 48 MiB e está separada da origem de 128 MiB. Com `--probe`, o teste usa `FileManager.copyItem` sobre a origem montada, exige a recusa por falta de espaço e confere que nenhum arquivo de destino ficou para trás. A interação com o Finder permanece manual.

Os ensaios do serviço verificam o arquivo produzido pelo Mountly. O laboratório do Finder enxerga a pasta de destino porque ele próprio a criou. A ponte de leitura em produção não conhece o destino de ⌘V.

### Miniaturas e navegação no Finder

Com os mesmos pré-requisitos do ensaio de vídeo, execute o laboratório abaixo. Ele usa uma origem S3 local que exige intervalo e ETag, com um disco local visível e outro oculto. Cada um tem 12 mil arquivos no catálogo, além de texto, PDF, PNG e vídeo sintéticos na raiz.

```sh
python3 scripts/finder_gallery.py --seconds 2400 --json /tmp/mountly-gallery.json
```

Deixe os volumes em repouso durante 20 minutos. Confira o estado com `mdutil -s` nos pontos de montagem sem mudar as preferências do Spotlight. Com ⌘⇧G no Finder, abra cada caminho exibido em `GALLERY`. Pressione espaço em cada arquivo. Durante o vídeo, avance 15 segundos e confira que a reprodução continua. Abra `Catalog`, verifique a contagem na barra de estado, faça uma prévia de `00000.png` e vá ao fim da lista. O último arquivo deve ser `11999.bin`. Feche as abas e deixe o ensaio terminar. A leitura automática de miniaturas varia com os caches e a visualização do Finder.

Com `--probe --seconds 120`, o ensaio lê amostras dos dois discos após a validade de 15 segundos do catálogo. Confere os bytes com a fonte e exige que cada página tenha sido pedida uma única vez. Execute essa verificação separadamente da medição de repouso acima.

No final, a origem e o cliente devem concordar sobre os bytes. O relatório separa vídeo entregue, bytes adicionais e intervalos repetidos. Só o laboratório amostra contadores. Ele descarta as pastas temporárias após a ejeção. Não salve documentos nelas.

### Leituras simultâneas da imagem

O ensaio abre a mesma ponte de imagem local usada pelo macOS, sem montar no Finder. Cada volume tem uma sessão própria. O cliente envia quatro pedidos de 2 MiB em ordem variável, grava a primeira cópia em APFS e confere as outras ao recebê-las. A origem mede requisições, posições e bytes. O teste exige uma listagem por volume e exatamente os bytes solicitados. Com `--faults`, verifica também que uma troca de versão, uma resposta sem ETag, uma versão incorreta e um tamanho divergente são recusados antes da entrega.

```sh
python3 scripts/large_copy.py --release --bursts --faults --ahead 0 --delay-ms 24
python3 scripts/large_copy.py --release --skip-build --bursts --ahead 0 --volumes 24 --bytes 16777216 --delay-ms 24
python3 scripts/large_copy.py --release --skip-build --bursts --ahead 0 --volumes 8 --bytes 33554432 --delay-ms 24 --pressure critical
python3 scripts/large_copy.py --release --skip-build --finder --ahead 0 --bytes 268435456 --delay-ms 24
```

`--pressure` afeta apenas o processo Swift de teste. Compare janelas trocando `--ahead 0` por `--ahead 512`. Para a última linha, siga o roteiro de duas colagens. O JSON opcional registra até 4.096 intervalos de cada lado da ponte. Ele serve para confrontar lacunas e repetições. No Finder, os pedidos podem incluir setores de metadados da imagem. Evite `--skip-build` após editar o código.

### Interromper leituras do histórico S3

Execute `MOUNTLY_VERSION_RETIRE=1 .build-fixtures/bin/python scripts/fixtures.py`. O servidor na interface local aceita a requisição e retém os cabeçalhos até o teste autorizar a resposta. Não há montagem. Os cinco casos cobrem a troca de sessão durante a consulta inicial, o primeiro bloco no canal principal, o botão de cancelamento, o cancelamento da tarefa Swift e a troca de sessão no canal auxiliar com outro intervalo já na fila.

A leitura interrompida e uma nova leitura de 4 KiB precisam terminar antes da resposta antiga. A janela de quatro segundos serve para detectar travamento local e terminar o teste com diagnóstico. O simulador registra os intervalos efetivamente recebidos. Comparamos esse registro com as estatísticas do volume e procuramos destino parcial, reserva de memória ou operação ainda ativa. Execute também com `MOUNTLY_THREAD_SANITIZER=1` e, em outra rodada, com `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`.

O mesmo teste bloqueia em paralelo dois trechos do mesmo objeto. Confere que os dois pedidos já estão no servidor, alterna cancelamento, reconexão e ações simultâneas e contabiliza a liberação dos dois canais. Use `MOUNTLY_VERSION_RACES=128 MOUNTLY_VERSION_RETIRE=1 .build-fixtures/bin/python scripts/fixtures.py` para 128 pares. A resposta fica retida até o fim de cada caso.

### Reutilização das conexões S3

`python3 scripts/history_load.py --mode transport --blocks 64 --delay-ms 0 --mib-s 0` testa a fila de metadados e a auxiliar sem montar. A origem usa HTTP/1.1 e conta as conexões no servidor. O teste lista a raiz, consulta uma versão, alterna leituras nas duas filas, confere cada byte e atualiza a listagem. São 65 intervalos em 64 MiB e 317 bytes, uma consulta de versão e duas listagens. Exigimos 68 requisições e exatamente duas conexões. O tempo, a CPU e a variação máxima amostrada da memória física do processo são medidos a partir da primeira listagem concluída. A amostra inclui a conferência das leituras.

### Histórico S3 durante leituras do disco

O teste usa uma origem sintética em loopback. Cada execução monta um disco local oculto e abre 16 arquivos distintos de 64 KiB com uma pausa de 40 ms entre leituras. O servidor aplica o atraso antes da resposta e divide a banda informada entre as conexões. A versão histórica tem um bloco de 1 MiB por unidade de `--blocks` mais 317 bytes. O controlador confere todos os bytes do resultado e todos os intervalos pedidos, inclusive os 317 bytes finais. Use `--trace` para obter os tempos individuais em milissegundos.

```sh
.build-fixtures/bin/python scripts/history_load.py --release --delay-ms 60 --mib-s 16 --trace
.build-fixtures/bin/python scripts/history_load.py --blocks 8 --delay-ms 25 --mib-s 0 \
  --mode priority --mode limited --mode compact --mode reset --mode cancel --mode pause
.build-fixtures/bin/python scripts/history_load.py --blocks 8 --delay-ms 25 --mib-s 0 \
  --after 2 --mode pause --mode changed --mode cut
```

Sem especificar `--mode`, o teste mede o disco livre, a recuperação com o canal adicional ocupado e o modo automático. A condição `priority` segura a resposta do primeiro bloco histórico até receber o pedido do primeiro arquivo do disco. Esse teste depende da ordem das chamadas. Um limite de banda configurado no perfil ou um orçamento de RAM de 1 MiB impede o uso do canal adicional. As interrupções podem atingir o primeiro ou o terceiro bloco. O controlador exige a recusa de versões divergentes, ausência de repetição do pedido, remoção do temporário incompleto e leitura correta do arquivo atual. A pausa exige liberação da reserva e recuperação completa após continuar.

### Cópia grande e janela adaptativa

O ensaio cria uma origem S3 simplificada em loopback e grava uma cópia temporária no Mac. Reserve o tamanho escolhido mais 12 GiB livres. O padrão é 128 MiB. Execute uma variante por vez. O ensaio de 50 GB grava 50 bilhões de bytes por execução.

```sh
python3 scripts/large_copy.py --bytes 50000000000
python3 scripts/large_copy.py --mounted --bytes 50000000000
python3 scripts/large_copy.py --mounted --bytes 1073741824 --ahead 512
python3 scripts/large_copy.py --mounted --bytes 1073741824 --ahead 0
```

Sem `--mounted`, a origem corta o primeiro GET após 33.554.555 bytes. O verificador exige dois GETs e exatamente o tamanho esperado de tráfego útil. Com `--mounted`, o teste usa `FileManager.copyItem` sobre disco local de leitura e ejeta antes de conferir o resultado. O padrão do ensaio mantém o teto de 512 KiB para comparação. Use `--ahead 0` para a janela adaptativa. O Python gera novamente os blocos esperados e compara todos os bytes de destino. Não usa a área de transferência. Os testes curtos das duas modalidades fazem parte de `scripts/verify-release.sh`.

Acrescente `--catalog --delay-ms 80` ao modo `--mounted` para criar 24 pastas com 512 arquivos vazios em duas páginas cada e cortar uma resposta na segunda página. O teste exige recusa da montagem inicial, remonta e confere os nomes de todas as pastas. Repita com `--ahead 0` e `--ahead 512` para comparar os tempos de cópia. O atraso aplica-se a cada GET.
