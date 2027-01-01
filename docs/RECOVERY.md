# Recuperar trabalho no Mountly

O disco de edição, o diário de envios e o servidor podem conter versões diferentes. Antes de tentar corrigir uma delas, pause o envio automático e feche os documentos. Salve o que ainda estiver aberto em outra pasta do Mac. Escolha sempre um destino novo fora do volume montado.

## Discos de edição em exFAT

Se uma pasta grande parecer incompleta, interrompa a movimentação, preserve a origem e feche outros aplicativos que estejam lendo essa pasta. Reabra a pasta e confira arquivos conhecidos pelo nome. Uma contagem de itens ou um nome que sumiu da tela não bastam para concluir que a cópia terminou ou que o arquivo foi apagado.

- **Antes de converter**, mantenha os originais e exporte as edições importantes. Faça a comparação completa em **Uso offline**. A [conversão](../README.md#converter-um-disco-de-edição-antigo) usa duas cópias privadas e mantém o disco anterior. A troca exige uma ejeção confirmada pelo Mountly, originais offline com integridade verificável e nenhuma pendência de envio. Se o disco for anterior a essas verificações, exporte as edições e use uma conexão nova para trabalhar no HFSX. Preserve a pasta antiga inteira.
- **Se a operação parar**, mantenha as pastas de dados e as imagens de trabalho. Se o macOS não confirmar a ejeção ou a gravação final, preserve as duas versões até identificar e exportar o trabalho mais recente. O Mountly nunca deve reaproveitar um arquivo `writes.shadow` junto com outro `base.plist`.
- **Depois da troca**, a pasta de dados ativa continua em `~/Library/Application Support/Mountly/Disks/<id>`. O item **Mostrar discos anteriores** abre `Disks/Expansion/<id>`. A versão que estava em uso fica em `<operação>/Previous/<id>` após uma troca concluída. Uma operação interrompida também pode deixar uma pasta `Previous` com uma cópia de trabalho. Confira o conteúdo e preserve o conjunto de cada pasta.
- Use **Comparar conteúdo** antes de marcar a fila como vista. A lista rápida pode conter até 512 avisos de caminhos. A comparação completa inclui mudanças que preservam tamanho e data. Confira também os documentos de origem e os arquivos auxiliares do Mac. A conversão preserva os arquivos AppleDouble e confere os atributos nativos depois de remontar.

## Leitura interrompida pelo Finder

Clique no aviso laranja da conexão. Ele abre **Transferências** com a última falha desse volume no início da lista. Os dois avisos mais recentes aparecem juntos. Abra **Mais avisos de leitura** para ver os demais. Cada conexão guarda até 16 avisos em memória. Um sinal de mais na contagem indica falhas anteriores fora da lista. Ejetar ou invalidar a sessão limpa esses avisos de leitura.

Se aparecer **Leitura de atributos interrompida**, o arquivo local pode ter o conteúdo esperado e mesmo assim estar sem etiquetas, atributos personalizados ou recursos usados pelo aplicativo.

1. Preserve o original e eventuais edições feitas nos dois lados. Não mova nem apague a origem ao conferir uma cópia.
2. Confira o arquivo na origem. Se a conexão caiu, restabeleça o acesso. Se os atributos sumiram na origem, procure uma [versão anterior](#etiquetas-após-salvar).
3. Copie o arquivo para outra pasta local vazia e abra a cópia no aplicativo. Confira também as etiquetas no Finder. Comparar só o tamanho ou o conteúdo do arquivo principal não verifica os atributos.
4. Use o botão de fechar do aviso para dispensá-lo. Isso não altera o arquivo nem resolve pendências de envio.

O sinal aparece quando o Mountly identifica uma falha de leitura. O Finder decide o que fazer no destino e pode deixar de copiar um atributo sem enviar esse pedido ao Mountly.

## Conflito ao copiar ou mover pelo Finder

Abra **Avisos de gravação** no menu da conexão para conferir a pasta, o arquivo e a orientação para cada falha. O Mountly mantém em memória até 32 caminhos por conexão e informa se houver mais. Se várias operações falharem em dois segundos, o Mac recebe uma notificação por tipo de orientação em cada conexão. Os avisos sobrevivem à remontagem na mesma sessão do aplicativo. Alterar a configuração ou encerrar o aplicativo limpa essa lista.

A partir da compilação 306, se aparecer **Salvar cópia…** no aviso, use o botão para resgatar aquela gravação. Escolha um nome livre em uma pasta local. O tamanho indica quantos bytes o Mac entregou ao Mountly. Compare esse número com o original, pois o aplicativo pode ter enviado apenas parte do documento. A exportação confere o registro e os bytes antes de criar o arquivo final. Se chegar outro aviso para o mesmo caminho enquanto você escolhe o nome, confira as duas edições em **Ver pendências**.

O botão é para um arquivo individual cuja gravação falhou após a recepção dos dados. Documentos com atributos, pacotes, tentativas recusadas antes da recepção e registros incompletos precisam de revisão em **Ver pendências**. A exportação não reenvia nem descarta dados.

**Se o SFTP não confirmar o envio**, mantenha o original e use **Salvar cópia…** mesmo que a cópia no Finder pareça ter terminado. Confira o tamanho e o conteúdo salvos antes de repetir a operação. O destino pode ter zero bytes e o servidor pode manter um arquivo temporário com só uma parte do conteúdo. Em **Ver pendências → Localizar no servidor**, compare os nomes. Um nome correspondente por si só não comprova a origem nem a integridade do arquivo. Preserve as versões até concluir a conferência.

O **×** fecha só o aviso selecionado. A lista de pendências é independente. Confira **Ver pendências** mesmo que o aviso tenha sumido depois de um novo envio.

1. Se o arquivo ainda estiver aberto, salve uma cópia no Mac com um nome novo. Mantenha o original quando ele ainda estiver disponível.
2. Clique no ícone do Mountly e em **Ver pendências**. Localize o volume e o caminho. Em caso de conflito tardio, o macOS pode informar que terminou a movimentação e remover o arquivo de origem. A indicação de cópia verificada exige que o arquivo recebido corresponda ao registro local. O aviso de cópia possivelmente incompleta exige conferir também o original.
3. Salve os bytes disponíveis em uma pasta local com outro nome. Confirme o conteúdo e compare com a versão disponível no servidor. Uma segunda cópia bem-sucedida não resolve uma pendência anterior. O símbolo de atenção continua enquanto houver registros pendentes ou a pasta de recuperação estiver inacessível.

Nas montagens de rede por SFTP, FTP, FTPS e WebDAV, uma gravação pode deslocar um arquivo anterior. O nome normal da versão anterior começa com `Mountly-backup-`. Em uma criação pelo Finder, o nome de uma reserva vazia deslocada começa com `.Mountly-empty-`. Para uma versão intermediária de um arquivo de atributos do Mac, ele pode começar com `.Mountly-metadata-`. Use ⇧⌘. para ver itens ocultos no Finder.

Desde a compilação 262, a listagem de rede do Mountly omite as novas reservas que ainda estejam vazias e cuja origem o Mac confirme na mesma conta, servidor e pasta. Isso evita incluí-las na cópia de uma pasta ou de um pacote. Elas permanecem no servidor. Outro cliente pode exibi-las, inclusive o Mountly em outro Mac. Uma reserva com conteúdo, uma versão anterior e um arquivo cujo nome só se parece com o de uma reserva continuam na listagem. Confira os dados antes de retirar qualquer um desses arquivos. O nome sozinho não prova que sejam descartáveis.

A partir da compilação 280, as novas reservas podem acompanhar a pasta e as subpastas quando o Finder confirmar a mudança pelo Mountly neste Mac. O histórico local guarda até 512 identificadores de origem e destino. Quando o histórico se renova, fica indisponível ou uma pasta é movida por outro cliente, arquivos de reserva podem voltar a aparecer. Essa identificação só afeta a visualização e a cópia pelo volume de rede. O Mountly nunca a usa para remover arquivos.

### Gravação interrompida no editor

Em **Ver pendências**, procure o nome do documento. Quando o editor usa um arquivo intermediário reconhecido pelo Mountly, o painel também mostra **Arquivo temporário** e o caminho de trabalho. A edição recebida fica disponível para salvar fora do volume. Confira o conteúdo do arquivo local, do documento e de qualquer temporário no servidor. Evite excluir um deles até identificar a versão que quer manter.

Quando aparecer **Documento sem confirmação · com atributos do Mac**, abra **Ações → Salvar documento e atributos…**. Escolha um nome livre para uma pasta no Mac. É possível fazer isso com o volume ainda montado. A pasta contém o documento e uma cópia visível dos atributos originais, como `Relatório.txt.appledouble`. Essa cópia separada preserva os bytes recebidos.

Em APFS e HFS+, o Mountly restaura as etiquetas reconhecidas na cópia nova. Confira os nomes e as cores em **Obter Informações** no Finder. Em outros formatos de disco e quando as etiquetas são desconhecidas, elas ficam apenas no `.appledouble`. Preserve esse arquivo se precisar de outros atributos ou de um recurso do Mac. O Mountly não altera o original nem aplica dados arbitrários ao documento.

Cada tentativa de salvar tem sua própria identificação, mesmo que os caminhos temporários coincidam. Se o par estiver ocupado, incompleto ou divergente, a pasta não será publicada. Para conferir o conteúdo individual, use **Salvar apenas o documento…** e **Salvar atributos…** nas respectivas linhas. As duas pendências ficam disponíveis após a exportação. O Mountly não reenvia esses arquivos ao servidor.

Se a edição consistia em apagar todo o texto, a cópia recuperada pode ter zero bytes. Se o aplicativo perdeu a conexão antes de enviar o conteúdo, verifique também a cópia que ainda está aberta no editor. O Mountly só pode exportar os bytes que recebeu e conseguiu registrar. Se o destino continuar bloqueado após um erro, salve com outro nome. A proteção contra limpeza automática pode permanecer por dez minutos após o fechamento do arquivo.

### Cópia interrompida antes do fim do arquivo

Se o Finder ou outro programa parar durante uma cópia para o volume de rede, mantenha o original. No Finder, use **Obter Informações** e compare os tamanhos em bytes. Para dados importantes, baixe a versão do servidor com outro nome e compare o conteúdo antes de remover a origem.

- O Mac pode ter criado um arquivo vazio sem enviar os dados. A criação inicial não gera um aviso de sucesso em **Transferências**.
- Se o Mac entregar só um trecho e encerrar a gravação normalmente, o servidor pode confirmar esse trecho. A partir da compilação 283, **Transferências** mostra a contagem exata da gravação em **Nesta sessão**. Os registros não se somam. Uma segunda gravação pode substituir a primeira. **Ver pendências** só pode recuperar os bytes que chegaram ao Mountly e permaneceram no diário.
- Para tentar de novo, prefira **Manter Ambos** ou outro nome. Com a proteção de exclusões ativa, uma substituição pelo Finder depende da preservação do destino anterior no S3 com histórico e no WebDAV. A proteção bloqueia a exclusão em SFTP, FTP e FTPS. Se o destino mudou por ação de outro cliente, verifique a nova versão antes de continuar.

### Pacote com anexos

Se o editor indicar que não conseguiu salvar um documento como `.rtfd`, mantenha a janela aberta. Use **Salvar Como** ou **Duplicar** e escolha um nome novo numa pasta local do Mac. Abra a nova cópia e confira o texto e cada anexo antes de fechar o original. A recusa pode acontecer antes de o editor enviar o conteúdo. Nesse caso **Ver pendências** não tem a versão nova.

Se o editor já tinha enviado e fechado os arquivos, a partir da compilação 282 você pode recuperar o pacote em uma ação.

1. Em **Ver pendências**, procure a linha com o nome do documento, como `Novo.rtfd`, e a indicação **Pacote RTFD sem confirmação**.
2. Em **Ações**, escolha **Salvar pacote com anexos…**. Use um nome livre em uma pasta local. O Mountly confere os arquivos da mesma tentativa e mantém as pendências e a versão do servidor.
3. Reabra a cópia no Mac e confira o texto e cada anexo. **Salvar apenas o texto RTF…** guarda o arquivo de texto, sem os arquivos anexos.

Se faltou algum arquivo, se o conjunto não foi confirmado ou se a pendência veio da compilação 281, exporte os arquivos disponíveis individualmente. Procure pelo caminho do documento, como `Novo.rtfd/TXT.rtf`. Mantenha as tentativas separadas, mesmo que os nomes coincidam. Se conseguir identificar todos os arquivos da mesma tentativa, reúna-os em uma pasta vazia com os nomes originais e dê à pasta a extensão `.rtfd`. Preserve uma cópia pelo próprio editor sempre que possível.

Se a rede caiu depois de o servidor mudar o nome, o pacote pode já estar no destino. Confira os dois caminhos antes de repetir o salvamento. Em SFTP, FTP ou FTPS, evite apagar as pastas `Mountly-lock-…` que sobraram. Sem prova de que a reserva está livre, use outro nome para a cópia.

Em versões anteriores, se o pacote tiver sumido depois da tentativa, confira a pasta no servidor. O original pode estar com um nome como `Relatório.rtfd.sb-b206767f-gi2QWX`. Pode haver outra versão dentro de uma pasta com nome iniciado por `(A Document Being Saved By `. Preserve as duas pastas completas em locais separados no Mac. Renomeie apenas as cópias locais para terminar em `.rtfd`, abra cada uma e confira todos os anexos. Evite combinar os arquivos internos ou apagar qualquer versão no servidor até recuperar o documento.

### Etiquetas após salvar

Em um volume de rede, o macOS pode enviar o documento e as etiquetas em operações separadas. Se você vir **Não foi possível confirmar as etiquetas**, o texto pode ter sido salvo mesmo com os atributos pendentes. Mantenha o editor aberto e salve sua edição em uma pasta local com outro nome. Confira também a versão que chegou ao servidor.

Procure a versão anterior na mesma pasta, com o nome começando por `Mountly-backup-`. Copie cada versão para uma pasta local separada pelo Finder, confira o conteúdo e veja as etiquetas em **Obter Informações**. Os arquivos ocultos com prefixo `._` podem conter etiquetas e outros dados de cada documento. Preserve esses arquivos e qualquer pasta temporária até conferir o resultado. Uma cópia exportada do diário de texto pode não incluir os atributos salvos separadamente.

## Recuperação por volume

Nos detalhes do volume, abra **Recuperação**. **Pendências** permite salvar os bytes disponíveis em um arquivo novo fora do Mountly. O app confere a cópia temporária e a publica sem substituir arquivos existentes. Se o diário estiver incompleto ou a soma registrada divergir, a cópia pode conter apenas parte da edição. Confira o conteúdo em outro aplicativo e preserve o diário original.

O painel mostra até 12 pendências por página, das mais recentes para as mais antigas. Use as setas para navegar. O botão **Atualizar** relê a página mesmo se o total continuar igual. Para ver o caminho completo de um item truncado, mantenha o ponteiro sobre o nome.

Se a contagem mostrar **—** e aparecer **Não foi possível ler a pasta de recuperação**, o Mountly não consegue verificar se existem edições pendentes. Use **Abrir pasta de recuperação** para localizar a pasta no Finder. Preserve seu conteúdo, verifique se a pasta original está acessível e clique em **Atualizar**. O envio automático permanece pausado até você resolver as pendências e retomá-lo. Evite substituir uma pasta indisponível por uma vazia.

**Confirmado · limpeza pendente** indica que o servidor confirmou a gravação, mas ainda existe conteúdo local. Isso pode acontecer após uma interrupção ou se outra edição, um novo atributo ou um arquivo extra apareceu na pasta durante a transferência. Confira a pasta inteira e salve as cópias que precisar antes de mover a pendência para o Lixo. Se a exportação indicar divergência, compare o arquivo salvo com o do servidor. A pendência confirmada não é reenviada automaticamente.

**No Mac** lista o histórico do disco de edição. Antes de publicar pelo disco de edição, o Mountly conserva a edição preparada e, em uma substituição, o original verificado. Isso vale para envio manual e automático. Essas versões ocupam espaço fora do cache, inclusive quando o envio falha. A limpeza exige uma cópia independente conferida.

O histórico mostra até 12 itens por página, começando pelas pastas de cópias criadas mais recentemente no Mac. **Filtrar por nome** busca no histórico inteiro e mostra o tamanho dos resultados. Use **Calcular total** para somar os tamanhos de todos os arquivos listados, sem incluir os atributos ou o espaço extra do sistema de arquivos. **Atualizar** refaz a consulta. Se um registro não puder ser conferido, use o ícone de pasta para localizá-lo no Finder. Preserve a pasta inteira.

Use **Cancelar** na conexão ou na tela de recuperação para interromper uma exportação ou comparação. O Mountly aguarda a operação em curso no sistema e mantém a cópia de recuperação. Se o arquivo salvo já estiver visível, confira-o antes de repetir. Em [exFAT](BUILD.md#exportações-locais-e-arquivos-ocultos-no-exfat), uma interrupção pode deixar o nome reservado por um arquivo oculto. Preserve o original e use um nome novo.

Você também pode cancelar ao escolher o destino de uma pendência. A exportação dos dados locais funciona com o volume ejetado. Para buscar a versão anterior no servidor, mantenha o volume montado. Enquanto uma conexão aguarda o disco, é possível consultar e salvar pendências de outras conexões.

Antes de mover um backup para o Lixo, selecione uma cópia em disco local, fora dos dados da sessão. O Mountly confere os bytes e atributos do arquivo que você escolheu. Se alterar ou substituir a cópia, selecione-a novamente. A remoção fica indisponível enquanto outra operação usa o backup.

Para guardar também rascunhos sem enviá-los, ative **Guardar versões dos rascunhos no Mac** na conexão. O monitor acompanha gravações futuras, inclusive com o servidor desligado. Aguarde o contador de **Histórico local** zerar. Excluir antes de a cópia terminar, pausar, perder eventos ou salvar apenas uma pasta inteira pode deixar uma edição sem versão. Confira o catálogo antes de apagar. Pacotes, arquivos temporários e ocultos ficam de fora. Uma sequência de alterações em massa pausa o monitor para revisão.

Em **No Mac → Originais do disco**, busque pelo nome no índice inicial, inclusive após uma exclusão. A lista exibe até 64 resultados por vez. A exportação exige um original local verificável ou um arquivo vazio do índice. Um arquivo listado mas nunca preparado pode não estar disponível. O app não busca a versão atual no servidor. O arquivo é salvo com nome livre, fora do Mountly. Os blocos que sustentam o disco não são removidos.

Em **Versões no S3**, informe o caminho relativo, mesmo para um arquivo já excluído. A restauração local usa um nome novo. Em serviços S3 compatíveis, o Mountly também consulta o histórico ao remover ou mover um item.

## Movimentação interrompida no S3

1. Aguarde a conclusão das transferências em andamento. Se uma movimentação ficar sem confirmação, abra **Recuperação → Pendências** na conexão. Procure a origem e o destino proposto.
2. Para **Movimentação no S3 · cópia para conferir**, clique em **Salvar cópia** e escolha um nome livre fora dos volumes do Mountly. A exportação confere o conteúdo local e funciona sem rede. Se ela avisar que a cópia está incompleta ou foi alterada, preserve também as versões do servidor. A cópia local preserva os bytes do arquivo. Para tags, classe de armazenamento ou outros metadados, consulte o serviço.
3. Confira os dois nomes no servidor. Em **Arquivos → Ver versões de um caminho…**, digite o caminho original mesmo que ele tenha sumido. Em serviços que ignoram uma condição de exclusão, um marcador pode ocultar a alteração feita por outra pessoa. Salve as versões importantes separadamente e confira o conteúdo com quem fez a edição.
4. Só depois escolha qual versão publicar com um nome novo. Evite apagar um marcador ou substituir o arquivo atual antes de recuperar todas as edições.

A partir da compilação 254, a cópia local fica protegida antes de o Mountly pedir a exclusão da origem. Uma interrupção anterior pode deixar uma cópia no destino e a origem ainda no servidor. Se a operação foi uma exclusão direta, procure o histórico do caminho e a lixeira da conexão, se estiver habilitada. A exclusão direta não cria a cópia local de uma movimentação.

## Recuperar as versões recebidas do servidor

Se você ativou [Receber versões alteradas em separado](../README.md#receber-versões-alteradas-em-separado), confira o lote antes de mover o disco de edição para o Lixo. Com o disco montado ou ejetado, clique com o botão direito na conexão e escolha **Versões recebidas…**. Confira o nome da lista, o horário e os caminhos. **Salvar lote em pasta…** cria uma pasta nova sem consultar o servidor. Compare os arquivos salvos com o rascunho e com os originais do disco antes de decidir o que publicar.

Um lote aguarda sua confirmação mesmo que você mude de lista. Se o conteúdo não passar na conferência, preserve os dados do disco para análise. **Mover para o Lixo…** dentro da tela de versões recebidas retira o lote inteiro. **Mover disco de edição para o Lixo…** também leva os originais e as edições ainda não enviadas.

## Recuperar um original com o disco ejetado

No menu de contexto da conexão, escolha **Recuperar originais sem montar…**. Busque por parte do caminho e clique em **Salvar cópia…**. A consulta só lê o índice e os dados locais necessários para identificar os originais presentes. O botão de atualizar refaz a leitura.

Para uma pasta, confirme a lista em **Salvar lista em pasta…**. A seleção inclui todas as páginas do filtro. Use o painel de progresso para pausar, continuar ou cancelar a operação. Para retomar depois de fechar o app, preserve a pasta oculta de trabalho, abra o mesmo disco pelo menu de recuperação e repita a seleção e o destino. Mantenha o volume ejetado. Se o conteúdo da lista mudar, use outro nome para a nova pasta.

Se a cópia em lote falhar por um problema em um arquivo, [confira a lista](../README.md#conferir-uma-lista-com-o-disco-ejetado). O Mountly separa os originais sem confirmação e permite copiar os que passaram na conferência. Ao mudar o conjunto de arquivos, escolha um novo nome para a pasta. Mantenha a pasta parcial anterior se precisar retomar o primeiro conjunto.

Se a tabela de blocos estiver ausente, o Mountly pode [recriá-la](../README.md#recriar-uma-tabela-de-blocos-ausente) com o disco ejetado após conferir o arquivo. Para recuperar uma cópia antes ou quando já houver uma tabela danificada, use [Resgatar…](../README.md#resgatar-um-arquivo-com-a-tabela-de-blocos-danificada) em **Sem confirmação**. Mantenha os arquivos de origem e os atributos estendidos mesmo após salvar uma cópia. Evite substituir a tabela ou criar uma soma a partir dos bytes suspeitos.

A exportação confere o destino da conexão, o índice original e a identidade dos arquivos. Se o disco estiver em uso ou uma montagem anterior ainda estiver ativa, encerre o uso e tente novamente. Se um arquivo não passar na conferência, preserve o disco e tente salvar os demais. Uma conexão alterada para outro destino exige restaurar o destino original primeiro.

Um índice antigo sem verificação, ilegível ou maior que 256 MiB não é aceito por essa consulta. Nesse caso, preserve a pasta inteira do disco antes de investigar. Para recuperar alterações locais ou envios interrompidos, veja as opções em [Recuperação por volume](#recuperação-por-volume).

## Recuperar os originais de uma seleção

Com o disco de edição aberto, use [Salvar originais em pasta…](../README.md#salvar-os-originais-em-uma-pasta) em **Uso offline**. A cópia usa o conteúdo guardado na primeira montagem. Escolha uma pasta nova, fora do disco e dos dados internos do Mountly. Salve também as edições locais que deseja preservar.

Se a cópia parar, mantenha juntos os dados da pasta oculta `.Mountly-….batch` e os dados do disco de edição. Dentro da pasta oculta, `contents` contém arquivos em preparação, `content` pode conter parte do arquivo atual e `progress` identifica a operação. Para retomar, abra a mesma seleção e escolha novamente o destino original.

Se outra pessoa criou a pasta de destino, a cópia parcial mudou ou o app recusou a retomada, mantenha o que existe e escolha outro nome. Se um original local estiver danificado, tente uma seleção sem o caminho indicado. Para comparar as outras versões, use as opções de recuperação por volume.

## Salvar a versão anterior do servidor

1. Exporte a edição pendente com **Salvar cópia** e guarde o diário. Essa ação usa os bytes locais disponíveis, inclusive quando a edição está incompleta.
2. Abra a mesma conexão e escolha **Recuperação → Pendências → Ações → Salvar versão anterior…**. A partir da compilação 38, a opção aparece nas substituições com uma confirmação local do conteúdo anterior em SFTP, FTP, FTPS e WebDAV. Use um nome novo em uma pasta local.
3. O Mountly lê o backup indicado pela transação e confere o tamanho e o SHA-256 registrados antes da renomeação. A verificação também relê os bytes gravados no Mac. A cópia pode ser pausada ou cancelada. O procedimento não envia arquivos, não libera reservas e não descarta a pendência.
4. Se a cópia falhar, veja **Localizar no servidor**. A primeira renomeação pode não ter acontecido ou o original já pode ter sido restaurado. Outro cliente também pode ter modificado o backup. Examine os candidatos separadamente e mantenha a pendência enquanto houver dúvida.

A recuperação verifica o conteúdo do arquivo. Consulte as [opções para atributos do Mac](../README.md#transportar-arquivos-com-atributos-do-mac) se precisar preservar também etiquetas e forks. Para S3, use **Versões no S3** quando houver histórico disponível.

## Quando o diário está ilegível

Em **Recuperação**, use **Salvar dados recuperáveis…** e escolha um local novo fora da pasta de recuperação. A extensão `.partial` serve como aviso. O Mountly copia os bytes restantes e confere o arquivo publicado. Se o comprovante independente `payload.plist` estiver íntegro, também informa se o conteúdo coincide com a edição preparada. Isso não confirma que o servidor recebeu o envio. Preserve o diretório original e confira a versão remota antes de decidir qual versão manter.

Se os dados forem incompletos ou não houver comprovante, a cópia continua disponível para inspeção. Um diário com transação pendente, ilegível ou danificado não habilita reenvio, liberação de reserva ou exclusão pelo app. O comprovante não contém credenciais e não permite gravações remotas.

O Mountly solicita [gravação persistente](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/fcntl.2.html) antes de promover uma edição para envio e usa [sincronização reforçada do SQLite](https://www.sqlite.org/pragma.html#pragma_fullfsync). Se o sistema de arquivos não aceitar `F_FULLFSYNC`, ainda exige `fsync`. Falhas de sincronização interrompem a preparação. A persistência física também depende do armazenamento.

## Retomar uma cópia offline

Se o processo terminar bem no início, uma pasta oculta `.Mountly-….preparing` pode sobrar ao lado do destino. Nessa etapa o Mountly só prepara os diretórios e o registro inicial. A próxima tentativa com o mesmo nome ignora a pasta abandonada. Verifique o conteúdo antes de removê-la. Uma pasta `.Mountly-….batch` pode conter arquivos em andamento e deve ser preservada para a retomada.

Em **Transferências → Salvar cópia offline**, escolha a mesma conexão, o mesmo arquivo e o mesmo nome de destino. Quando S3 ou WebDAV fornecem uma ETag forte, o Mountly conserva o progresso de cópias interrompidas ou canceladas em uma pasta oculta `.Mountly-….partial` no diretório de destino. Salva um ponto de retomada a cada 16 MiB ou mais e tenta registrar o restante ao interromper. Deixe espaço livre para os dados que faltam. A retomada exige reler o trecho já salvo e conferir a versão remota. Se a conferência falhar, escolha outro nome para começar do zero.

Desde a compilação 189, a [escolha de retomada](../README.md#retomar-um-arquivo-ou-escolher-outro-nome) mostra o trecho registrado e, separadamente, os bytes sem confirmação. O tamanho indicado vem do registro. A integridade do conteúdo só é conferida ao retomar. Se precisar preservar também os bytes sem confirmação, use **Outro nome…** e escolha um destino livre. Se a origem tiver mudado e a retomada falhar, repita a operação e faça essa escolha.

Durante [a leitura do trecho registrado](../README.md#conferir-o-trecho-salvo-no-mac), **Cancelar** preserva inclusive os bytes que ainda não foram confirmados. O mesmo vale se o servidor informar outra versão ao voltar de uma pausa. Depois de confirmar o trecho, o Mountly pode descartar e baixar novamente os bytes adicionais.

A partir da compilação 55, o registro também identifica a pasta, o arquivo de dados e o próprio registro de progresso. Se um deles tiver sido substituído, se o volume tiver mudado de identidade ou se o registro vier de uma compilação anterior, o Mountly deixa a pasta intacta. Escolha outro nome de destino para fazer uma nova cópia. Se a interrupção deixou dados após o último trecho sincronizado no arquivo original, a retomada confere o prefixo e descarta somente a parte ainda sem confirmação.

A compilação 56 reconhece um volume local que fornece um UUID e identificadores persistentes de arquivos mesmo que o macOS lhe atribua outro número após a ejeção. Se o registro foi criado na compilação 55 ou o volume não fornece esses dados, o número do dispositivo também precisa coincidir.

O arquivo `content` nessa pasta pode estar incompleto. Para liberar espaço, depois de conferir a cópia final e encerrar a transferência, use ⇧⌘. no Finder para mostrar itens ocultos. Mova para o Lixo somente a pasta parcial que identificar como dispensável. Sem uma versão forte, a cópia interrompida recomeça do início. O salvamento depende de o sistema de arquivos de destino aceitar publicação exclusiva. Em caso de incompatibilidade, tente uma pasta no disco interno.

Essas verificações se aplicam à cópia iniciada pelo Mountly. Na cópia comum com ⌘C e ⌘V o Finder controla o destino. O Mountly não pode confirmar o conteúdo final apenas pelos bytes lidos no volume.

## Conferir um envio incerto no Dropbox

Mantenha o arquivo original. Se a janela de envio estiver aberta, use **Conferir destino**. Mesmo depois de reiniciar, na compilação 233 ou posterior, monte a mesma conexão direta e abra **Cópia no Dropbox… → Tentativas anteriores**. Até a compilação 247, procure **Enviar cópia à raiz do Dropbox…**. Use **Ver registro** e confira a conta e o nome. Clique em **Apenas conferir**. A leitura usa a conta montada e não pede acesso de escrita.

Se a cópia tinha uma subpasta como destino, o registro guarda também o caminho e o ID originais e os identificadores de compartilhamento informados pelo Dropbox. Se a pasta mudou, outra pasta de mesmo nome não serve para conferir a tentativa. Procure a pasta original e a cópia no Dropbox. Preserve as duas versões e evite um novo envio até esclarecer o que aconteceu. Se precisar comparar com um arquivo deste Mac, use **Ajustes → Avançado → Dados locais → Registros neste Mac… → Nuvem**.

O Mountly compara o tamanho e o resumo de conteúdo original. Quando coincidem, confere os bytes da revisão atual e consulta novamente a identidade e a revisão do arquivo. A verificação funciona mesmo se você já moveu ou editou o original. Se o Dropbox mudar de revisão durante a conferência, confira novamente antes de tomar qualquer decisão.

Sem registro, [selecione o arquivo no Mac](../README.md#enviar-uma-cópia-ao-dropbox). Nesse caso, a comparação usa o conteúdo da nova seleção.

## Conferir um envio incerto no Google Drive

Na janela [Cópia no Google Drive](../README.md#enviar-uma-cópia-ao-google-drive), mantenha o original e confira o ID mostrado. O Google Drive pode ter vários arquivos de mesmo nome. **Autorizar e conferir…** pede outra autorização para reler o mesmo ID e comparar com os bytes preparados para a tentativa. O arquivo atual no Mac pode ter mudado.

Use a mesma conta e o mesmo registro de cliente. Se o JSON mudou de lugar, clique em **Trocar JSON…**. A conferência exige o ID original do cliente. Se o serviço recusar o acesso, confira a permissão e mantenha o original. Um ID inacessível não prova que o arquivo foi apagado.

**Conteúdo igual ao da tentativa** confirma os bytes. Se houver diferença, preserve as duas versões. Nenhuma conferência repete a gravação. A partir da compilação 230, [abra o registro da tentativa](../README.md#conferir-uma-tentativa-depois-de-reiniciar) para conferir novamente depois de fechar a janela ou reiniciar o Mac. Em versões anteriores, mantenha a janela aberta e anote o ID antes de sair.

## Conferir um envio incerto no OneDrive

Na janela [Cópia no OneDrive](../README.md#enviar-uma-cópia-ao-onedrive), guarde o original e use **Autorizar e conferir…**. O Mountly compara a cópia remota com os bytes da tentativa, mesmo se a versão atual do Mac for diferente. Se a conta, a unidade ou a pasta forem outras, a conferência para. Confira essas informações antes de tentar novamente.

**Conteúdo igual ao da tentativa** indica que o arquivo atual corresponde ao conteúdo preparado para aquela operação. Outro cliente pode tê-lo criado. Se o conteúdo divergir, conserve as duas versões. Um resultado de arquivo ausente vale apenas para o momento da consulta. Nenhuma dessas respostas inicia outro envio.

Desde a compilação 230, abra [Tentativas anteriores](../README.md#conferir-uma-tentativa-depois-de-reiniciar) para conferir depois de fechar a janela. Sem um registro, selecione um arquivo local conhecido e use **Só conferir**. O resultado valerá para essa nova seleção.

## Comparar um arquivo deste Mac com uma tentativa

Se você editou ou renomeou o documento depois da interrupção, compare as versões antes de decidir qual guardar. A partir da compilação 243, é possível fazer isso mesmo depois de remover a conexão.

1. Em **Ajustes → Avançado → Dados locais → Registros neste Mac… → Nuvem**, abra **Ver registros** na pasta da conexão.
2. Encontre a data e o código da tentativa do Dropbox, Google Drive ou OneDrive. Clique em **Comparar…** e escolha um arquivo comum que já esteja neste Mac. Use uma cópia local fora do Mountly, sem links. Se o arquivo só estiver disponível pela rede, salve-o primeiro.
3. Confira o nome exibido e o resultado. **Comparar outro arquivo…** usa a mesma tentativa. Em caso de mudança durante a conferência, aguarde o fim da edição e selecione o arquivo novamente.

<img src="images/cloud-local-check.png" alt="Comparação de um arquivo local com a referência de envio do Dropbox" width="565">

O Mountly compara o tamanho e o resumo dos dados do arquivo. O nome, as etiquetas, os atributos e os recursos do Mac ficam fora da comparação. O resultado descreve os bytes lidos naquele momento. Se forem diferentes, preserve as versões. Se forem iguais, ainda é preciso conferir o destino na conexão original para saber se o arquivo está lá. A comparação local não altera o registro, não envia nada e não restaura o documento.

## Se a tentativa estiver ausente ou incompleta

Um registro aparece antes do último trecho que pode publicar o arquivo. O Mountly o remove após conseguir conferir a cópia na própria operação ou receber uma recusa definitiva de criação. Uma interrupção pode ocorrer antes de publicar ou depois de o serviço aceitar os bytes. A presença ou a ausência de um registro, por si só, não confirma o resultado remoto.

A lista oferece até cinco registros por página. Abra **Tentativas anteriores** e clique em **Recarregar** para atualizar. Em caso de erro na leitura ou de troca da conta, conserve o original e os [arquivos de controle](BUILD.md#interrupção-depois-do-último-trecho). Confira no serviço a conta, o destino e o conteúdo antes de decidir se precisa de uma nova cópia. A conferência feita pelo histórico mantém o registro até você optar por removê-lo.

## Conferir uma renomeação S3

Abra a conexão original e escolha **Recuperação → Renomeações…**. Se a resposta de uma criação ou remoção se perder, o lote para na linha **Conferir**. Outros programas podem ter alterado o arquivo nesse intervalo.

1. Use **Salvar original…** para exportar os bytes conferidos para um nome livre em uma pasta local. As tags do S3 ficam no serviço. Guarde também o histórico do objeto.
2. Use **Conferir no servidor** para consultar os dois nomes. Um conteúdo igual no destino não comprova que a versão foi criada pelo Mountly. Se os dois nomes existirem, preserve ambos até esclarecer a diferença.
3. Confira as versões da origem e do destino. Um marcador de exclusão pode ocultar uma gravação de outro cliente. Verifique as tags da versão anterior mesmo se o ETag estiver igual.
4. **Revisar itens sem tentativa** abre uma nova prévia. A conferência exige as versões, os metadados e o conteúdo do lote inicial. A linha incerta fica de fora. Se o processo terminou sem registrar a contagem final, a retomada fica indisponível.

Os recibos ficam em `~/Library/Application Support/Mountly/S3Renames`. Preserve a pasta inteira se o registro estiver incompleto. Para uma movimentação individual feita pelo Finder, procure a cópia local nas pendências da conexão.

## Conferir uma renomeação WebDAV

Em **Recuperação → Renomeações…**, escolha o registro pela data e abra **Ver resultado**. A consulta usa o histórico local da conexão. A abertura do registro nunca retoma o lote.

| Resultado | O que fazer |
|---|---|
| **Confirmado** | O Mac conferiu o novo nome e os bytes após a mudança. Antes de editar, verifique se alguém alterou o arquivo desde então. |
| **Conferir** | O Mac registrou a intenção de mover. A operação pode ter ocorrido, mesmo se a conexão caiu antes da resposta. |
| **Sem tentativa** | O lote parou antes de enviar uma operação para aquele item. Use **Revisar itens sem tentativa** para preparar outra prévia. |
| **Sem registro** | O aplicativo não conseguiu registrar o fim do lote. Confira os nomes individualmente no servidor antes de fazer outra seleção. |

Na compilação 253 ou posterior, confira os nomes e o conteúdo na nova prévia antes de confirmar. A continuação deixa de fora as operações já confirmadas e as incertas. Cada lote admite uma continuação. Use **Ver continuação** para abrir o próximo resultado sem acessar o servidor. Se precisar salvar um original reservado, volte ao histórico e abra o lote que mostra **Conferir**.

Para um item marcado **Conferir**, use **Salvar original…** para criar uma cópia verificada com nome livre fora do volume. **Conferir no servidor** consulta os dois nomes e compara o conteúdo com o original. Essa consulta não altera o histórico nem faz outra renomeação. Se houver duas cópias, nenhuma delas ou dados diferentes, preserve as versões e faça a comparação manual.

O histórico fica em `~/Library/Application Support/Mountly/DAVRenames`, separado das cópias offline. Se um registro estiver incompleto ou pertencer a outro destino, use **Mostrar no Finder** e preserve toda a pasta, inclusive os arquivos de recuperação. O aplicativo não confia em um registro danificado para repetir operações ou descartar dados.

## Retomar em outra pasta do mesmo volume

Na compilação 257 ou posterior, se o lote copiou para outra pasta no S3 ou WebDAV, abra o resultado e confira o **Destino** no cabeçalho. A continuação mantém os dois caminhos. Se a pasta tiver mudado, se o nome estiver ocupado ou se houver uma pasta com grafia ambígua, verifique as duas pastas no servidor. Para escolher outro destino, faça uma nova seleção. Preserve os registros do lote anterior para conferir os itens incertos. As versões anteriores à 257 só conseguem revisar lotes de uma pasta.

## Conferir uma duplicação no WebDAV

Na conexão original, abra **Recuperação → Duplicações…** e escolha o lote. A abertura do histórico é local. Se a conexão já tiver sido removida, escolha **Duplicações WebDAV** em **Registros neste Mac** para localizar os arquivos pelo Finder.

- **Confirmado** significa que o servidor respondeu com criação e o Mountly verificou o conteúdo dos dois nomes naquele momento.
- Se aparecer **Conferir**, use **Conferir no servidor**. A consulta lê os nomes e os dados atuais. Mesmo se ambos coincidirem, outro cliente pode ter criado a cópia. O registro mantém a incerteza e não repete o pedido.
- **Revisar itens sem tentativa** abre uma nova prévia apenas para itens sem envio. Verifique nomes e conteúdo, depois confirme. Uma versão diferente ou um destino ocupado interrompe a retomada. **Ver continuação** abre o registro seguinte sem acessar a rede.
- Se o resultado não tiver sido salvo, confira os dois nomes no servidor antes de iniciar outra seleção.

As [duplicações no WebDAV](../README.md#duplicar-arquivos-em-lote-no-webdav) mantêm o arquivo original no servidor. O histórico registra a conferência e não contém uma cópia local dos dados.

## Conferir uma duplicação no S3

Em **Recuperação → Duplicações…**, abra **Ver resultado**. O histórico em `~/Library/Application Support/Mountly/S3Duplicates` registra o que o Mac presenciou. Abrir o registro usa o disco local. A leitura no servidor precisa da conexão montada.

| Resultado | Próximo passo |
|---|---|
| **Confirmado** | O Mac leu e conferiu origem e cópia. Verifique a versão atual se alguém puder ter escrito depois. |
| **Conferir** | Use **Conferir no servidor**. Se os dois conteúdos coincidirem com a prévia, não é preciso criar outra cópia. A consulta não identifica quem criou o objeto. Se houver divergência, preserve as duas versões e confira o histórico do bucket. |
| **Sem tentativa** | Este lote terminou antes do envio do item. Se já houver uma continuação, use **Ver continuação** para ver o resultado mais recente. |
| **Sem registro** | O processo terminou sem registrar a contagem final. Confira os dois nomes no S3 antes de fazer uma nova seleção. |

A partir da compilação 215, **Revisar itens sem tentativa** abre uma nova prévia com os mesmos nomes. Ela deixa de fora os itens confirmados e os que precisam de conferência. Clique em **Conferir conteúdo** e aprove apenas se a seleção estiver correta. Uma mudança de versão, de conteúdo ou um destino ocupado impede a retomada da seleção. Se uma publicação foi interrompida, a cópia pode existir mesmo sem confirmação.

A continuação tem um registro próprio. **Ver continuação** abre esse registro sem acessar o S3. Cada lote permite uma única continuação. Se o aplicativo foi interrompido antes de salvar o resultado, use o histórico para localizar as tentativas. O Mountly nunca repete um envio ao abrir o histórico.

O Mountly mantém os originais no S3 e não salva uma cópia de recuperação no Mac nesse fluxo. A consulta não repete a criação e não apaga objetos. Se o serviço ainda listar um [envio multipart aberto](../README.md#envios-multipart-incompletos), confirme quem o iniciou antes de intervir.

## Conferir um lote enviado do Mac ao S3

O comando **Enviar novos** registra o lote antes da primeira gravação. Em caso de falha, cancelamento ou encerramento inesperado, preserve a pasta original. Monte a mesma conexão e abra **Recuperação → Lotes do S3… → Revisar**. Veja os caminhos com e sem recibo e o horário do lote. A leitura dos registros é local. Os caminhos dos objetos são relativos ao destino mostrado na janela. A barra ao final de um caminho indica um marcador de pasta vazia.

Para conferir o estado do bucket agora, clique em **Consultar o S3**. O Mountly compara os bytes com os resumos SHA-256 aprovados antes da gravação. Uma interrupção pode ter ocorrido depois de o servidor aceitar o objeto, antes de o Mac guardar a confirmação. Um arquivo de outro cliente com os mesmos dados também pode aparecer em **Sem recibo**. Para pastas vazias a revisão confere a presença de um marcador de tamanho zero. A presença de arquivos dentro da pasta não basta.

Se a conta, o endereço do serviço, o bucket ou o prefixo mudaram, confira a configuração original. Se o registro estiver ocupado, aguarde o término do envio. Uma leitura incompleta, troca de sessão ou alteração observada durante a consulta impede a conclusão do relatório. Em caso de dúvida, preserve os originais e consulte o histórico do bucket. A revisão nunca repete gravações. Para autorizar outro envio, [simule novamente](../README.md#enviar-apenas-os-itens-novos-ao-s3).

Os registros ficam em `~/Library/Application Support/Mountly/S3Batches/<identificador da conexão>/`. Contêm os caminhos, horário, tamanhos, resumos e recibos. O conteúdo dos arquivos e as credenciais ficam fora do registro. Um lote concluído remove apenas os arquivos de controle que o próprio envio criou e que permaneceram intactos. Para localizar um registro, use **Registro local → Mostrar registro no Finder**. Depois de conferir o resultado, escolha **Mover para o Lixo…** e confirme. Se a pasta tiver mudado ou contiver outros arquivos, preserve-a para revisão manual.

### Cofre interrompido no S3

Preserve a pasta do Mac, a senha e o identificador guardado fora do cofre. Na compilação 205 ou posterior, abra **Recuperação → Lotes do S3…** na mesma conexão e consulte o lote. Ele aparece como **Cofre local** e usa caminhos cifrados. Para conferir os objetos, basta acesso de leitura ao destino. O registro omite o caminho da pasta local e a senha.

**Sem recibo** indica que o Mac não confirmou o envio daquele objeto. Mesmo que o servidor tenha todos os bytes, outra pessoa pode ter gravado a mesma cópia. Se houver itens inesperados, arquivos ausentes ou diferentes, mantenha as duas pastas. Uma consulta não completa nem limpa o cofre. Para publicar outra cópia, [revise o cofre de novo](../README.md#enviar-um-cofre-ao-s3). O destino terá outro nome.

A partir da compilação 209, **Consultar partes…** aparece se o primeiro item sem recibo for um arquivo de pelo menos 16 MiB. A consulta mostra envios ainda abertos para a chave exata. Se houver mais de um, confira o início e o final do identificador de cada tentativa antes de selecionar uma. Outro cliente pode ser responsável por qualquer uma delas. Uma lista vazia não confirma a publicação. Use a consulta do lote para conferir o objeto no S3.

Na compilação 207 ou posterior, você também pode [conferir todo o cofre no S3](../README.md#conferir-um-cofre-no-s3) pelo identificador salvo. Isso funciona com uma conexão de leitura mesmo depois de remover o registro de lote. Confira o servidor e o caminho exibidos antes de autorizar o tráfego.

Para recuperar a pasta criptografada, escolha [Salvar no Mac…](../README.md#salvar-um-cofre-do-s3-no-mac) na prévia do tamanho. Se o Mountly indicar uma pasta temporária após uma falha, use **Mostrar pasta temporária no Finder**. Preserve o conteúdo até conferir se outro aplicativo alterou a pasta. Só use **Restaurar cofre** após a confirmação da cópia completa.

Se o conteúdo estiver completo, baixe a pasta inteira para um local novo. Confira o identificador que você guardou antes do envio e verifique o recibo criptografado na aba **Conferir**. Esse recibo protege o conjunto de arquivos e pastas. Os recibos locais do lote registram o que o Mac conseguiu confirmar durante a transferência.

### Localizar registros depois de mudar ou excluir a conexão

Antes de remover uma conexão, confira os envios pendentes e anote os oito primeiros caracteres do identificador da pasta mostrados no aviso. A remoção do perfil preserva os registros neste Mac.

1. Acesse **Ajustes → Avançado → Dados locais → Registros neste Mac…**. Escolha **Nuvem** para tentativas do Dropbox, Google Drive ou OneDrive, **Envios S3** para lotes publicados, **Duplicações S3** para cópias entre chaves ou **WebDAV** para renomeações em lote.
2. Localize o código na lista. Cada pasta mostra o identificador completo, a última alteração e o nome atual da conexão ou **Sem conexão cadastrada**.
3. Em **Ver registros**, procure a data e o código da operação. Selecione **Mostrar no Finder**. Para inspecionar itens desconhecidos use **Mostrar pasta no Finder**.

<img src="images/receipt-archive.png" alt="Registros de envios S3 de uma conexão atual e de três conexões removidas" width="565">

A lista funciona sem credenciais e sem montagem. Ela não repete operações. Uma pasta pode reunir destinos anteriores. Para conferir o destino pelo Mountly é preciso usar a conexão original e a mesma conta ou o mesmo destino. Recriar um perfil com o mesmo nome gera outro identificador. Preserve os registros e os arquivos de origem.

## Retomar uma transferência para S3

Após uma interrupção em **Copiar para S3**, confira no bucket quais objetos chegaram e repita a ação com os mesmos perfis e caminhos. A origem continua no servidor. Se o S3 recebeu o arquivo mas a confirmação se perdeu, o Mountly verifica os bytes do objeto antes de considerar o envio concluído. Se o objeto continua ausente e há um comprovante válido, o app tenta criá-lo sem substituir outro objeto.

Na compilação 59, o comprovante identifica o arquivo temporário, o lote e o próprio comprovante. Cada registro de envio confirmado também leva em conta a chave, a data informada pelo S3, o tamanho, o ETag e o resumo dos bytes. Uma alteração que preserve todos esses campos pode ser indistinguível do envio original. Para recuperar versões antigas, consulte o histórico do bucket se o versionamento estiver ativo.

A partir da compilação 64, a retomada também verifica a grafia do destino informada pelo servidor. Se o prefixo original sumir ou mudar de nome, confira as chaves no bucket antes de repetir a cópia. O S3 representa pastas por prefixos e pode não distinguir um prefixo removido de outro recriado com o mesmo nome.

A compilação 65 registra a tentativa antes de criar cada pasta vazia. Se a resposta se perder, a retomada consulta o objeto de zero bytes terminado em `/` e compara sua versão com o comprovante, quando disponível. Se ele não existir, o app não consegue distinguir uma falha antes do envio de uma remoção pelo outro cliente. Confira o destino e repita com um nome novo. Um arquivo no mesmo prefixo não comprova a criação da pasta. Sem ID de versão, uma recriação com o mesmo ETag, tamanho e data pode ser indistinguível da original. Para uma transferência com pastas vazias iniciada em versão anterior à 65, use outro nome de destino.

Uma pasta de transferência anterior à compilação 64, um arquivo sem comprovante ou a substituição de arquivos de trabalho podem impedir a retomada. Preserve o conteúdo de `~/Library/Application Support/Mountly/Transfers`, inclusive os itens ocultos. Confira o que já existe no S3 e, se necessário, escolha outro nome no destino. Não basta copiar um comprovante de outro lote. O Mountly não remove objetos que já chegaram ao S3 quando interrompe o restante da transferência.

## Recuperar uma pendência depois de editar o perfil

Depois da RC3, **Enviar com novo nome** exige que o perfil montado corresponda ao destino registrado e que os bytes continuem íntegros. Mudar usuário, chave de acesso S3, região, bucket, prefixo ou servidor pode impedir o reenvio. **Salvar cópia** continua disponível, inclusive para registros antigos sem identificação do destino. Confira os bytes exportados antes de usá-los. Um registro parcial ou alterado pode ser útil para recuperação, mas a exportação não o torna completo.

## O disco está disponível

1. Copie os documentos importantes pelo Finder. Em uma raiz grande, entre em **Arquivos**.
2. Em **Revisar e enviar… → Alterações**, confira a **Fila para revisão**. A lista contém avisos recebidos pelo observador. Um encerramento pode ocorrer antes da entrega de um evento. Depois de uma falha, faça também a comparação completa em **Uso offline → Comparar conteúdo**.
3. Em **Transferências**, examine cada envio pendente. Use **Salvar cópia**. Uma interrupção durante a preparação pode deixar apenas parte do arquivo. Se a resposta se perdeu depois da gravação, o servidor pode já ter recebido tudo. Confira a cópia remota antes de tentar publicar de novo.
4. Com a conexão restabelecida, escolha **Servidor → Verificar servidor**. Se houver conflito, **Manter ambas no Mac** preserva a edição local ao lado da recebida. A cópia local ganha o prefixo `Local-`. O envio automático fica pausado ao aplicar uma decisão. Volte a verificar os caminhos antes de retomá-lo.
5. Em **Servidor → Cópias de recuperação**, confira a origem, data e tamanho. **Salvar cópia…** verifica a integridade do arquivo ao exportar. O botão de pasta abre o catálogo no Finder. **Comparar…** lê o arquivo escolhido por inteiro. A tela mostra tamanho, SHA-256 e uma prévia de texto UTF-8 de até 32 KiB. Para remover um backup, selecione uma segunda cópia local fora da pasta interna do disco e confirme. O app verifica o conteúdo completo e recusa links simbólicos, o mesmo arquivo com outro nome e cópias com atributos estendidos diferentes, inclusive etiquetas e bifurcações de recursos. Mantenha uma cópia independente também fora do Mac.

**O servidor respondeu, mas o envio ficou sem confirmação** — a partir da RC2, o app relê o destino e confere os bytes antes de concluir o envio. Uma interrupção nessa releitura pode ocorrer depois de o servidor ter aceitado todos os dados. Salve a cópia do diário fora do volume e compare as versões. Quando forem iguais, confirme a versão comum e confira a pendência antes de descartá-la. Não repita automaticamente a operação.

### Possível edição simultânea

1. Se aparecer **Envio pausado por possível edição simultânea**, mantenha o documento salvo no disco de edição e abra **Ver pendências**. Em **Ações**, use **Salvar cópia** para guardar o conteúdo em outra pasta do Mac.
2. Confirme se alguém ainda está editando o documento. Um editor pode deixar um marcador após uma falha. O nome abreviado também pode corresponder a outro arquivo. Evite apagar ou renomear os marcadores.
3. Se precisar compartilhar sua versão, escolha **Enviar com novo nome…** na conexão original. O Mountly confere os bytes e cria uma cópia independente. A pendência continua disponível para revisão. Só a descarte depois de verificar a cópia.
4. Se também houver um aviso de publicação sem confirmação, confira o destino e a versão anterior conforme o roteiro abaixo. Uma troca de nomes pode ter começado antes de o sinal aparecer.

No WebDAV, um [bloqueio informado pelo servidor](../README.md#conferir-um-bloqueio-webdav) também pode pausar uma substituição. Se a trava aparecer antes do envio, a edição preparada fica disponível em Recuperação. Uma recusa durante a publicação pode acontecer depois de uma troca de nomes. Nesse caso, preserve a pendência, confira o destino, a cópia anterior e o temporário antes de tentar novamente. O Mountly não desfaz a trava do outro cliente.

### Após suspensão, queda de rede ou edição em outro Mac

1. Pause o envio automático nos dois Macs. Preserve a edição de cada disco e exporte os envios pendentes para uma pasta local fora das montagens. Confira o arquivo no servidor a partir de uma listagem nova. A perda da resposta pode ocorrer depois da gravação.
2. Se o conteúdo for idêntico, confirme a versão já recebida. Para edições divergentes, escolha **Manter ambas no Mac** e compare os dois documentos. Evite repetir o envio para o nome original antes dessa conferência.
3. Em SFTP, FTP, FTPS e WebDAV, consulte **Transferências → Localizar no servidor** na pendência. Novas operações registram os nomes planejados antes de criar a reserva ou o temporário. Algum deles pode não existir. Se o nome estiver ausente, procure `Mountly-backup-<id>` e `Mountly-upload-<id>.partial` na mesma pasta. A troca de nomes tem duas etapas. O backup pode ser o único original remoto. Copie os candidatos para nomes novos antes de decidir qual restaurar. Um temporário pode conter só o início do documento ou ter sido alterado por outro programa. O Mountly preserva inclusive os backups que pareciam vazios durante o envio. Se a sessão mudar durante a troca de nomes, ele não faz novas renomeações pela sessão anterior. Se a primeira renomeação ficar sem resposta, ele não presume que o arquivo encontrado seja seu.
4. Em SFTP, FTP e FTPS, procure o **Código da conexão** em **Saúde do volume**. As reservas novas usam uma pasta vazia `Mountly-lock-<hash>-<código>-<id>.lock`. Na conexão original, escolha **Pendências → Ações → Inspecionar reserva…**. Confira o destino, a versão anterior e o temporário. A ação **Liberar reserva** confirma de novo as condições e remove somente a pasta vazia. Nenhum arquivo é renomeado, restaurado ou enviado. Outros clientes poderão voltar a escrever.
5. Um código igual ajuda a identificar a origem. A liberação também exige o bloqueio local livre, o diário e o arquivo de controle originais, os bytes conferidos e uma única reserva vazia que corresponda à operação. Um cliente adormecido pode concluir o envio. Se faltarem esses dados, inclusive em registros antigos, preserve a reserva e use outro nome. Não conclua que uma reserva expirou pelo horário da pasta.
6. Repita a comparação com o servidor antes de reativar o envio automático.

**Movimento S3 interrompido** — verifique origem e destino com uma listagem nova. Uma cópia pode existir mesmo que a origem não tenha sido removida. Se os conteúdos divergirem, preserve ambos separadamente e confira o histórico de versões do bucket, se disponível.

**Sem conexão** — um disco já preparado pode ser reaberto sem o servidor. Se um original com ETag forte nunca foi baixado e mudou no servidor, a leitura pode falhar. Restaure a versão original por meio do histórico do provedor ou de um backup independente. Não substitua o índice nem edite o arquivo de blocos.

**Arquivo ocupado** — feche os editores e o Quick Look e refaça a verificação. Aplicativos que ignoram os bloqueios de arquivo ainda podem escrever enquanto o Mountly trabalha.

## O app terminou e o volume continua no Finder

Feche os documentos do volume e tente ejetá-lo normalmente pelo Finder. O Mountly impede a reutilização de um ponto de montagem ativo. Se o disco continuar ocupado, localize o aplicativo que o mantém aberto antes de tentar a ejeção novamente. Evite forçar a desmontagem. Reabra o Mountly e monte o mesmo perfil. Um diretório vazio deixado pelo próprio app pode ser reaproveitado.

Se a abertura falhar, tente [recuperar os originais com o disco ejetado](#recuperar-um-original-com-o-disco-ejetado). Para localizar o restante, use **Mostrar dados do disco** no menu de contexto da conexão. Preserve uma cópia da pasta inteira e das pendências com o volume ejetado e o app fechado. As cópias em `Recovery` guardam `info.plist` e o documento anterior, chamado `local` ou `server`. Copie o documento para fora dessa pasta antes de abri-lo e recupere sua extensão pelo caminho indicado no plist.

## O Mac está sem espaço

| Local | O que fazer |
|---|---|
| Ajustes → Avançado → Limpar cache de leitura | Descarta blocos que podem ser baixados de novo |
| Servidor → Cópias de recuperação | Exporte uma cópia conferida e mova somente o backup dispensável para o Lixo |
| Transferências | Preserve as edições e compare com o servidor antes de descartar uma pendência |
| Servidor SFTP, FTP, FTPS ou WebDAV | Examine manualmente os arquivos `.partial` e `Mountly-backup-…`. Pode haver uma versão anterior útil |
| Dados do disco de edição | Mantenha juntos os originais, o índice, o histórico e `writes.shadow`. Os originais podem ser necessários mesmo depois de um arquivo mudar de nome |

**Falha de integridade.** Se o Mountly recusar uma leitura ou a abertura do disco, preserve a pasta inteira antes de tentar recuperar arquivos. Mantenha os atributos estendidos do macOS e os arquivos `.blocks` junto dos originais. Não recrie o índice a partir do servidor. Ele poderia apontar os blocos editados para arquivos diferentes. As novas imagens recusam o índice e histórico sem os atributos esperados, assim como leituras de originais sem as respectivas provas. Discos legados podem conter arquivos anteriores a essa verificação.

A preparação, os envios e as substituições podem exigir cópias completas e espaço adicional. O espaço mostrado pelo Finder no volume virtual não mede o espaço disponível no SSD. O Mountly descarta os temporários de preparação incompleta ao reabrir a sessão. Em caso de interrupção durante uma substituição, preserve também qualquer pasta oculta `.Mountly-…` ao lado do documento até conferir o original e o catálogo.

## Atualização da 0.7.0 e retorno

1. Antes de atualizar, ejete os discos e encerre o app. Guarde o app antigo e uma cópia de `~/Library/Application Support/Mountly/`, incluindo `Disks` e `Pending`. Não remova as credenciais das Chaves.
2. Abra a nova versão e monte a conexão original. O Mountly reutiliza o índice inicial e a camada de alterações. Em discos antigos com originais ausentes e sem identificador forte, prossiga com a preparação apenas se puder confirmar que os originais continuam iguais. A versão antiga pode não ter guardado informação suficiente para detectar mudanças de tamanho e data idênticos.
3. Para retornar, exporte primeiro o trabalho posterior à atualização. Ejete os volumes, saia e guarde os dados novos em outra pasta. Restaure a cópia anterior no caminho original junto com o app anterior. Abra uma única instalação por vez.
4. Compare as versões remotas antes de qualquer envio. Voltar ao aplicativo anterior não desfaz gravações no servidor.

O ensaio automatizado usa uma cópia preservada de um disco de teste da 0.7.0. Não há garantia de que a versão antiga consiga interpretar dados produzidos pela nova.
