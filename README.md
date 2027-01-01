<p align="center"><img src="docs/images/Mountly.png" alt="" width="100"></p>

# Mountly

Volumes remotos no Finder, controlados por um único ícone na barra de menus. Feito para macOS 27 em Swift 6, SwiftUI e AppKit. Código aberto sob [licença MIT](LICENSE).

> [!WARNING]
> **RC34 · Confira a cópia antes de apagar o original.** Se você acabou de enviar um arquivo pelo Finder para um volume de rede do Mountly, uma cópia imediata de volta ao Mac pode ficar com **0 bytes**, mesmo após um envio completo. Guarde o original. Confira se há pendências, aguarde a confirmação do envio e, se necessário, ejete e reconecte o volume. Copie para um novo nome e compare o tamanho e o conteúdo. Se já moveu o arquivo, verifique a versão no servidor antes de gravar sobre ela. [Veja o ensaio](docs/STATUS.md#rc35--publicação-suspensa).

**[Baixar RC34 para Apple Silicon](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.34)** · Para editar por FTP ou FTPS, revise a [confirmação de uso exclusivo](#escrita-em-ftp-e-ftps).

**1.0.0-rc.34** · [Conferir a versão ao copiar pelo Finder](docs/STATUS.md#compilação-311), [recuperar um arquivo pelo aviso de envio](docs/STATUS.md#compilação-306), [extrair ZIP](docs/STATUS.md#compilação-304), [resolver conflitos ao substituir](docs/STATUS.md#compilação-303) e [copiar seleções entre volumes](docs/STATUS.md#compilação-300). Veja também [pastas grandes](docs/STATUS.md#compilação-290), [conversão de discos antigos](#converter-um-disco-de-edição-antigo) e [Salvar Como para pacotes com anexos](docs/STATUS.md#compilação-281).

**Em desenvolvimento** · [Correção da recópia imediata](docs/STATUS.md#compilação-319), [avisos de leitura por arquivo](docs/STATUS.md#compilação-312), [datas das cópias locais](docs/STATUS.md#compilação-315), [edição após a Visualização Rápida](docs/STATUS.md#compilação-316) e [ajuste do fuso por servidor](#fuso-do-servidor).

**1.0.0-rc.25** · [Cópias pelo Finder](#copiar-pelo-finder), [renomear arquivos em lote no S3](#renomear-arquivos-em-lote-no-s3) e [escolher outra pasta para duplicar arquivos no S3 e no WebDAV](#duplicar-em-outra-pasta-do-mesmo-volume).

**Segurança dos arquivos** · [Proteção ao mover ou apagar no S3](#mover-ou-apagar-no-s3). [Arraste um arquivo do Finder para revisar a cópia](#arrastar-um-arquivo-para-a-nuvem) no Dropbox, OneDrive ou Google Drive.

**Outras melhorias** · [Conferência de gravações S3](docs/STATUS.md#compilação-249), [proteção contra reenvio após perda da resposta](docs/STATUS.md#compilação-246) e [cópias de até 1 GiB para a raiz ou uma subpasta do Dropbox](#enviar-uma-cópia-ao-dropbox). [Envie uma cópia ao Google Drive](#enviar-uma-cópia-ao-google-drive), [trabalhe com duas contas do mesmo serviço](#copiar-com-várias-contas) e [confira uma tentativa depois de reiniciar](#conferir-uma-tentativa-depois-de-reiniciar).

**1.0.0-rc.19** · [Envie ou confira uma cópia no OneDrive](#enviar-uma-cópia-ao-onedrive), [duplique arquivos no S3 com novos nomes](#duplicar-arquivos-em-lote-no-s3), [recupere um cofre do S3 no Mac](#salvar-um-cofre-do-s3-no-mac), [envie um cofre ao S3](#enviar-um-cofre-ao-s3), [guarde uma cópia no Dropbox](#enviar-uma-cópia-ao-dropbox) ou [crie um cofre local](#cofre-local).

[Retome um arquivo ou escolha outro nome](#retomar-um-arquivo-ou-escolher-outro-nome), [confira uma cópia de pasta interrompida](#salvar-uma-pasta-offline) e [pause a conferência local](#conferência-antes-de-salvar).

[Receba versões alteradas em separado](#receber-versões-alteradas-em-separado), [prepare uma lista ao conectar](#baixar-os-originais-que-faltam-ao-conectar) ou [confira apenas as versões](#conferir-uma-lista-ao-montar). Com o disco ejetado, [confira os originais](#conferir-uma-lista-com-o-disco-ejetado), [recupere um arquivo ou uma pasta](#recuperar-originais-com-o-disco-ejetado) ou [recrie uma tabela de blocos ausente](#recriar-uma-tabela-de-blocos-ausente). Se a tabela estiver danificada, [resgate o arquivo](#resgatar-um-arquivo-com-a-tabela-de-blocos-danificada). Antes de ficar sem rede, [salve uma seleção offline](#salvar-e-reabrir-uma-seleção-offline), [compare as versões](#comparar-o-conteúdo-da-seleção-offline) e [copie as diferenças para outra pasta](#salvar-diferenças-em-uma-pasta) sem alterar o rascunho.

Use dados de teste antes de habilitar a escrita. Consulte os [resultados](docs/STATUS.md), o [guia de recuperação](docs/RECOVERY.md) e os [critérios da 1.0](docs/BACKLOG.md).

<p><img src="docs/images/panel.png" alt="Painel com dois volumes de demonstração montados" width="368"> &nbsp; <img src="docs/images/empty.png" alt="Primeiro acesso" width="368"></p>

## Como começar

Para instalar um pacote, consulte os [pré-lançamentos para Apple Silicon](https://github.com/thiagomiranda3/Mountly/releases). Abra o DMG e copie o Mountly para a pasta de aplicativos de sua preferência. Para atualizar, ejete os volumes pelo Mountly, encerre o app e substitua a instalação existente.

Em um Mac com Xcode 27, ferramentas de linha de comando, Homebrew e Python 3, execute os comandos abaixo.

```sh
git clone https://github.com/thiagomiranda3/Mountly.git
cd Mountly
brew install curl
scripts/build.sh
scripts/install.sh
```

O script de instalação copia o app para `~/Applications` e o abre. Para atualizar uma instalação local sem guardar uma cópia da versão anterior, encerre o Mountly, execute `scripts/build.sh` e depois `scripts/install.sh --replace`. O instalador confere os pacotes e troca somente o aplicativo. Configurações, edições e cópias de recuperação ficam fora dessa troca. Confira a compilação nos Ajustes. Também é possível executar `open dist/.build.noindex/Mountly.app` sem instalar. A compilação local usa assinatura ad hoc e inclui libcurl com SFTP. O rclone e a AWS CLI são opcionais. Nos pacotes com [rclone incluído](docs/BUILD.md#incluir-o-rclone-no-pacote), o Mountly usa esse cliente sob demanda. Para as compilações sem ele, instale o rclone em `/opt/homebrew/bin` ou `/usr/local/bin` se precisar dos recursos que o utilizam. As conexões diretas funcionam sem esses utilitários.

1. Clique no ícone de disco na barra de menus. Use **Experimentar um volume de demonstração** para testar sem credenciais.
2. Em **Adicionar conexão**, defina o nome, o protocolo e o destino. Informe o host sem esquema nem caminho. A pasta ou o prefixo tem campo próprio.
3. Clique em **Testar conexão**, depois em **Salvar** e **Montar**. Clique no nome do volume para abrir sua raiz no Finder.
4. O lápis edita o perfil. A ejeção pelo painel ou pelo Finder preserva o cadastro. O botão de engrenagem abre uma única janela de ajustes. Fechá-la mantém os volumes disponíveis.
5. Se o ícone ficar escondido, reabra o aplicativo em execução pelo Finder. Em **Geral → Mostrar conexões…**, use os mesmos controles da barra de menus.
6. **Sair** tenta ejetar os volumes antes de encerrar o app. Não force a saída durante transferências.

<p><img src="docs/images/edit.png" alt="Editor de conexão SFTP" width="304"> &nbsp; <img src="docs/images/preferences.png" alt="Ajustes gerais do Mountly" width="440"></p>

## Copiar pelo Finder

Selecione arquivos ou pastas, pressione ⌘C, abra o destino e pressione ⌘V. O volume pode ser a origem ou, se aceitar escrita, o destino. Também é possível copiar entre duas montagens. Nesse fluxo, o Finder cuida da área de transferência e o Mountly atende às operações de arquivo do macOS. Dentro de uma [janela de revisão do Mountly](#arrastar-do-finder-para-uma-prévia), o app lê a seleção quando você usa **Colar do Finder** ou ⌘V.

Em um disco de edição, a cópia entra no disco local. O envio ao servidor segue a configuração dessa conexão. Em um volume de rede gravável, o Mountly registra os dados no Mac e confere a publicação no servidor. Consulte as [restrições de cada modo](docs/BACKLOG.md#experiência-nativa-do-finder-para-a-10).

No volume de rede, o macOS pode interromper e reabrir a leitura de um arquivo ou de seus atributos. Se pedir o restante usando apenas a data, o Mountly precisa reler o arquivo no servidor para confirmar que a parte já recebida pertence à mesma versão. Isso pode aumentar o tráfego durante a cópia.

No SFTP, FTP, FTPS e WebDAV, você pode renomear uma pasta e movê-la para outra pasta do volume. O Mountly acompanha as novas [reservas vazias](docs/RECOVERY.md#conflito-ao-copiar-ou-mover-pelo-finder) quando confirma a mudança pelo Finder neste Mac. No S3, o Mountly não move pastas inteiras.

**Ao extrair um ZIP**, o Mac pode criar uma pasta `__MACOSX` para os atributos. A proteção de exclusão pode conservar esses auxiliares no servidor. O Mountly registra uma limpeza recusada de metadados vazios em Atividade e mantém os avisos de falha de gravação separados. Um marcador de pasta no S3 sem versão verificável também pode permanecer. [Como testamos a extração](docs/BUILD.md#zip-entre-volumes-do-finder).

**Se o nome já existir**, o Finder pode tentar apagar o destino antes de substituir. No S3 com histórico e no WebDAV, a [proteção de exclusão](#proteger-exclusões-de-rede-pelo-finder) exige que a versão anterior seja preservada. Em FTP, FTPS e SFTP, essa proteção bloqueia o pedido de apagar. Escolha **Manter Ambos** quando disponível ou use outro nome para a cópia. Para duplicar na mesma pasta, selecione o arquivo e pressione ⌘D.

**Se a barra de menus mostrar uma exclamação**, abra o Mountly e confira o aviso na conexão. Em caso de [leitura interrompida](docs/RECOVERY.md#leitura-interrompida-pelo-finder), clique no aviso para ver os arquivos afetados em **Transferências**. Dispensar um aviso preserva os demais. Se o aviso mencionar atributos, a cópia pode ter chegado sem etiquetas ou outros dados do Mac.

**Se houver conflito ao salvar no editor**, mantenha a janela aberta. Em **Ver pendências**, use [**Salvar documento e atributos…**](docs/RECOVERY.md#gravação-interrompida-no-editor) quando disponível. Confira o arquivo recuperado antes de fechar o editor. Em APFS e HFS+, a cópia recupera as etiquetas reconhecidas do Finder. O arquivo `.appledouble` separado mantém todos os atributos recebidos.

**Se o Finder recusar uma substituição**, abra **Avisos de arquivos** no menu da conexão. O Finder pode mostrar apenas `-50`. Confira a versão no painel **Arquivos**. Para conservar as duas cópias, cole novamente e escolha **Manter Ambos** ou use outro nome. Os avisos sobre exclusões ou movimentos ficam disponíveis até você dispensá-los. Um envio posterior para o mesmo caminho não confirma o resultado da operação anterior.

**Em caso de falha no envio**, abra **Avisos de gravação** na conexão para identificar os caminhos afetados. Na compilação 306 em diante, use **Salvar cópia…** no aviso quando disponível. Você também pode recuperar arquivos em **Ver pendências**. O Finder pode indicar que a cópia terminou mesmo se o servidor recusar a gravação ao fechar o arquivo. Ao mover com ⌥⌘V, o próprio Finder pode remover o original local antes dessa confirmação. Mesmo quando a proteção da origem impede a exclusão, confira o aviso da conexão de destino. Se houver um aviso, [resgate o arquivo no Mac](docs/RECOVERY.md#conflito-ao-copiar-ou-mover-pelo-finder) antes de repetir a operação.

**Se o processo de cópia parar**, o destino pode estar vazio ou ter apenas parte dos dados. Na compilação 283, **Transferências** mostra quantos bytes o servidor confirmou em cada gravação recebida pelo volume de rede. O Mac pode encerrar a gravação sem informar o tamanho que pretendia copiar. Mantenha o original e [confira o destino](docs/RECOVERY.md#cópia-interrompida-antes-do-fim-do-arquivo).

### Salvar um documento aberto

Em volumes de rede graváveis, abra um arquivo de texto e use **Salvar** ou **Salvar Como** no editor. Alguns editores gravam em um arquivo temporário e só depois substituem o original. Nas sequências reconhecidas do macOS, o Mountly confere o conteúdo lido e o arquivo temporário antes da troca. Isso também vale se você apagar todo o texto e salvar.

Se outro computador tiver alterado o documento ou se o editor perder o bloqueio, a troca pode ser recusada. Abra **Ver pendências** e [salve a edição em outro lugar](docs/RECOVERY.md#gravação-interrompida-no-editor) antes de continuar. Em FTP e FTPS mantenha [um único escritor](#escrita-em-ftp-e-ftps). Os ensaios cobrem documentos simples. Aplicativos com formatos próprios podem usar outras sequências de gravação.

**Pacotes com anexos.** Um documento `.rtfd` contém texto e anexos, embora apareça como um arquivo no Finder. É possível copiar o pacote inteiro. A partir da compilação 281, em volumes de rede graváveis de SFTP, FTP, FTPS e WebDAV, também é possível criar um RTFD ou usar **Salvar Como** com um nome livre. O Mountly confere o conteúdo de até 64 arquivos em um único nível e mantém as cópias locais até conferir o destino. A troca de um pacote existente e a gravação direta de pacotes por editores no S3 continuam bloqueadas. Se o editor indicar falha, [salve uma cópia no Mac antes de fechar](docs/RECOVERY.md#pacote-com-anexos). A partir da compilação 282, procure **Salvar pacote com anexos…** em **Ver pendências** quando o Mountly já tiver recebido o conjunto fechado.

**Etiquetas e atributos.** Cada editor decide quais atributos manter ao salvar. Quando o Mac substitui o arquivo e pede a remoção dos atributos anteriores, o Mountly tenta guardar a versão anterior com os atributos dela. Se houver um aviso, [confira as duas versões](docs/RECOVERY.md#etiquetas-após-salvar) antes de voltar a editar.

## Escolher uma pasta sem montar

No formulário de conexão, preencha as credenciais e use o botão de pasta ao lado do caminho. Para uma conexão salva e desmontada, use o clique secundário → **Explorar sem montar**. Selecione uma subpasta e clique em **Criar perfil desta pasta…**. Confira o nome, salve e monte o novo perfil. Ele começa como disco local de leitura, sem envio ou montagem automáticos. O perfil de origem e as respectivas pendências continuam separados.

A exploração lista metadados sob demanda. Em S3 pede até 60 itens por página. Os demais adaptadores listam um diretório por vez e o painel pagina os resultados. Navegar no S3 pode gerar cobranças de listagem. SMB e NFS continuam com o cliente nativo do Mac.

Após suspensão ou mudança de rede, o explorador conserva o caminho e descarta as páginas anteriores. Use **Atualizar pasta** para conferir o conteúdo atual antes de selecionar. O Mountly espera esse comando para voltar a consultar a pasta.

## Encontrar um arquivo no disco

Abra os detalhes do volume na barra de menus.

- **Disco de leitura** · Em **Arquivos**, ative **Todo o disco**. A busca usa o índice da montagem. A data do índice aparece no painel.
- **Disco de edição** · Escolha **Buscar** e digite um nome, uma extensão ou parte de um caminho. A busca consulta o disco montado, inclusive arquivos criados ou renomeados no Mac. Clique em um resultado para mostrá-lo no Finder ou use o clique secundário para **Copiar caminho local**.

Na compilação 137, use **Todos**, **Arquivos** ou **Pastas** para limitar os resultados por tipo. Para buscar só PDFs, digite `pdf` ou `.pdf` em **Extensão**. O filtro aceita `tar.gz`, ignora maiúsculas e considera o final do nome do arquivo. Uma pasta chamada `Notas.pdf` e o arquivo `Notas.pdf.bak` ficam de fora da busca por `pdf`. Você pode deixar o nome vazio. O painel de **Uso offline** também permite filtrar a pasta sem desfazer a seleção.

<img src="docs/images/search-by-type.png" width="335" alt="Busca de arquivos com extensão txt no disco de edição">

Use `revisao` para achar `Revisão.txt` e `sao paulo/revisao` para restringir à pasta `São Paulo`. O painel mostra até 60 itens por página. Se você alterar a pasta, use **Atualizar** para repetir a busca. Um item que mudou deve ser selecionado de novo.

A consulta de nomes funciona offline e não envia nem baixa arquivos. Mostrar um resultado no Finder pode fazer o macOS solicitar uma prévia. Para abrir um arquivo cujo conteúdo ainda está no servidor sem depender da conexão, prepare-o antes em **Uso offline**. Use **Alterações** para revisar edições antes do envio.

## Editar no disco local

1. Abra o editor de uma conexão SFTP, FTP, FTPS, WebDAV ou S3. Desmarque **Somente leitura**, [confirme o uso exclusivo](#escrita-em-ftp-e-ftps) se usar FTP ou FTPS e marque **Disco local com edição**. Salve e monte. Em SFTP, FTP, FTPS e servidores sem ETag forte, o app pede autorização para baixar e verificar os originais antes da primeira montagem. Para coleções grandes, escolha uma subpasta ou um prefixo.
2. Crie ou edite arquivos pelo Finder. O Mac mantém as alterações ao ejetar. Nos discos antigos que já usavam a pasta virtual **Arquivos**, mantenha os itens dentro dela.
3. Feche os documentos e abra **Revisar e enviar… → Alterações**. Marque os itens desejados e confirme **Enviar selecionados…**. A revisão rápida usa tamanho, data e avisos de gravação. Para uma edição com tamanho e data preservados, use **Escolher arquivo…** ou **Uso offline → Comparar conteúdo**.
4. Aguarde a confirmação. Se o servidor recusar a gravação, consulte **Transferências** para salvar a cópia de recuperação ou enviá-la com outro nome. Ao reconectar, revise o estado do servidor antes de tentar novamente.

Ao abrir **Alterações**, a lista é preparada em segundo plano. Durante a leitura, você pode usar **Cancelar**, mudar para **Buscar** ou clicar em **Escolher arquivo…** para revisar um item específico. Nenhuma dessas ações descarta edições. Se houver um novo aviso de gravação durante a leitura, clique em **Revisar alterações** para obter a lista atualizada. O conteúdo dos itens selecionados é conferido antes do pedido de confirmação.

<img src="docs/images/review.png" alt="Revisão de arquivos novos e substituições antes do envio" width="368">

O envio é manual por padrão. O Mountly confirma cada arquivo antes de passar ao seguinte. Se um envio falhar, os anteriores permanecem publicados. A aba **Alterações** cria as pastas necessárias para os arquivos selecionados. Para uma pasta vazia, use a aba **Servidor**. Renomear ou mover um arquivo para um caminho novo preserva o original remoto. A ejeção e a remontagem conservam as edições no Mac.

Se a rede mudar durante a preparação, monte novamente para retomar os originais que faltam. O Mountly preserva os lotes já verificados. Se o macOS já tiver montado o volume quando a sessão mudar, ele continua visível. Nesse caso, use **Reconectar**, confira o servidor e retome o envio automático se ele ficou pausado.

O disco reabre o índice inicial e os blocos modificados no Mac. Os servidores com ETag forte permitem ler intervalos sob demanda. Se a versão mudar, uma leitura de um bloco ainda ausente poderá falhar. Para trabalhar sem essa dependência, prepare o disco offline antes de editar. Mantenha uma cópia independente dos documentos importantes.

A pasta `~/Library/Application Support/Mountly/Disks/<id>` guarda o índice, as versões confirmadas, os originais necessários para ler os blocos antigos e o arquivo `writes.shadow`. Na criação do disco, escolha aproximadamente 32 GiB (padrão), 64 GiB ou 128 GiB para edições. As opções maiores exigem espaço físico para duas vezes essa capacidade, os originais necessários e mais 64 MiB na criação. O espaço não é pré-alocado e pode ser ocupado por outros aplicativos. Os discos já criados preservam a capacidade inicial até uma ampliação explícita. Antes de substituir um arquivo, o Mountly pode precisar de espaço para o original e para uma cópia completa da edição. Os dados locais não têm criptografia adicional do app. Não modifique arquivos internos do disco.

Ao ejetar pelo Mountly, o app calcula o SHA-256 de `writes.shadow` depois que o macOS conclui a ejeção. Na próxima abertura, confere o tamanho e o conteúdo antes de consultar o servidor. Isso exige uma leitura sequencial do arquivo a cada etapa, com um buffer de 1 MiB e sem verificações periódicas. Se houver divergência, a montagem é interrompida. Preserve a pasta inteira do disco. Após uma interrupção, ejeção pelo Finder ou a primeira abertura de um disco antigo sem essa confirmação, revise as edições antes de retomar o envio automático.

**Quando falta espaço no Mac.** O Mountly reserva os blocos da gravação antes de aceitar o conteúdo. Se o tamanho chegar aos poucos, faz a reserva por etapas e tenta manter 64 MiB livres para a recuperação. Uma recusa antes de receber o arquivo pode deixar o Mac sem uma cópia recuperável pelo Mountly. Salve em outra pasta ou em outro disco com espaço antes de fechar o documento. Se já houver uma pendência em recebimento, exporte o que chegou e confira o arquivo antes de usá-lo. A cópia pode estar incompleta. O macOS pode ejetar o volume de rede após uma falha de gravação.

**Cópia de envio.** O Mountly confere e transmite os mesmos bytes a partir de um arquivo temporário privado. No mesmo volume APFS, tenta usar a [clonagem do macOS](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/clonefile.2). Sem suporte à clonagem, precisa de espaço temporário para mais uma cópia do arquivo e uma reserva de 64 MiB. Se a pendência mudar durante a transferência, [confira o que ficou no Mac](docs/RECOVERY.md#recuperação-por-volume).

**Metadados do Mac.** No disco de edição sobre S3, WebDAV, SFTP, FTP ou FTPS, o envio publica apenas o conteúdo principal. Etiquetas do Finder, bifurcações de recursos e outros atributos estendidos permanecem locais. A detecção desses dados pausa o envio automático. Confira o aviso ao publicar manualmente. Se precisar receber outra versão, escolha **Manter ambas no Mac**. Guarde a cópia local completa. Uma mudança só de etiqueta pode não aparecer na comparação de conteúdo. O horário remoto depende do servidor.

A opção **Mover disco de edição para o Lixo…** fica no clique secundário da conexão desmontada. Use-a somente depois de guardar todas as edições. A montagem seguinte cria outro disco com o índice atual do servidor. As pendências do diário e os arquivos do servidor permanecem separados.

## Recuperar a versão anterior a um envio

Em **Recuperação → Pendências → Ações**, use **Salvar cópia** para guardar a edição deste Mac. Se o arquivo já existia em SFTP, FTP, FTPS ou WebDAV e o Mountly conseguiu conferir o original antes da troca de nomes, use **Salvar versão anterior…** para buscar também o backup do servidor. Escolha nomes locais diferentes para comparar as duas versões.

A segunda ação só conclui a cópia se o tamanho e o SHA-256 corresponderem aos do original. Funciona inclusive com a mesma conexão reaberta em somente leitura. A disponibilidade do backup depende do ponto da interrupção. A pendência permanece no Mac, mesmo se a cópia for cancelada. Consulte o [guia de recuperação](docs/RECOVERY.md#salvar-a-versão-anterior-do-servidor).

## Converter um disco de edição antigo

A partir da compilação 291, o aviso **Disco exFAT · conferir pastas grandes** indica um disco de edição no formato anterior. Em testes com leituras simultâneas, o macOS chegou a listar menos arquivos do que havia na pasta. Se você copiou uma pasta grande, conserve a origem e compare os arquivos antes de apagar qualquer cópia.

1. Em **Revisar e enviar… → Uso offline**, prepare o disco inteiro. Use **Comparar conteúdo** e resolva os envios pendentes.
2. Feche os arquivos, ejete pelo Mountly e abra o menu de contexto da conexão. Escolha **Verificar formato do disco…**. A conversão requer confirmação. Se o disco já usa HFSX, o app apenas informa o formato.
3. Reserve 65, 129 ou 257 GiB livres no APFS para os limites de edição de 32, 64 ou 128 GiB, respectivamente. O Mountly cria uma nova imagem esparsa com o mesmo limite e confere a cópia offline depois de ejetar e remontar.
4. Monte o disco, use **Comparar conteúdo** e confira as alterações antes de retomar os envios. O menu **Mostrar discos anteriores** dá acesso à pasta original, que contém dados privados.

O HFSX diferencia maiúsculas de minúsculas e armazena datas até o segundo. Os arquivos ficam privados e perdem a permissão de execução simulada pelo exFAT. A pasta virtual **Arquivos** continua onde estava. Versões anteriores à compilação 291 recusam o formato convertido. [Veja como preservar e recuperar o disco](docs/RECOVERY.md#discos-de-edição-em-exfat).

## Ampliar um disco de edição

1. Prepare **todos** os originais para uso offline e resolva os envios sem confirmação. Os rascunhos ainda não enviados podem permanecer no disco.
2. Feche os arquivos e ejete pelo Mountly. No menu de contexto da conexão desmontada, escolha **Ampliar disco de edição** e selecione 64 ou 128 GiB. A pasta de dados deve estar em APFS e ter espaço livre para o novo limite e a recuperação.
3. Aguarde a verificação. A ampliação trabalha em duas cópias privadas e dispensa a rede. O Mountly cria outro mapa de setores a partir do índice original, transfere as mudanças e remonta a cópia para comparar nomes, bytes, datas e atributos. Uma falha antes da troca preserva o disco anterior.
4. Monte o disco ampliado e faça a comparação completa antes de retomar o envio automático. **Mostrar discos anteriores** abre a área de trabalho e a versão anterior. Conserve essa versão até conferir os arquivos. Ela contém dados privados, inclusive rascunhos.

As pastas de serviço `.fseventsd` e `.Spotlight-V100` da raiz são recriadas pelo macOS. O Mountly não combina o arquivo de alterações antigo com o mapa novo. Se ocorrer um encerramento abrupto durante a migração, mantenha os discos e as pastas de trabalho até confirmar qual versão está ativa.

## Conferir a edição com o original

Se você ainda tem a origem dos arquivos copiados para o disco de edição, pode detectar uma diferença que já existia na primeira leitura pelo Mountly. Antes de copiar, pause o envio automático. Em **Alterações**, marque os arquivos, escolha **Conferir com** e depois **Conferir e enviar…**. O Mountly só pede confirmação se todos os itens selecionados corresponderem à referência.

| Referência | O que escolher |
|---|---|
| Arquivo original | Um arquivo em outro disco local, por exemplo no SSD interno do Mac. Os nomes podem ser diferentes. |
| SHA-256 | Os 64 dígitos hexadecimais do conteúdo esperado de um arquivo. |
| Pasta de originais | A pasta que corresponde à raiz do volume. Para conferir `Fotos/Viagem.jpg`, a pasta deve conter `Fotos/Viagem.jpg`. |
| Lista SHA-256 | Um arquivo de texto local de até 64 MiB no formato de `shasum -a 256`. Inclua um caminho relativo por arquivo selecionado. |

Para gerar uma lista no Mac, entre na pasta dos originais e execute, por exemplo, `shasum -a 256 "Fotos/Viagem.jpg" "Notas.txt" > ../originais.sha256`. Guarde a lista fora do volume editável. Use uma origem independente e de confiança. O Mountly recusa links simbólicos dentro da pasta, uma lista incompleta ou dois valores para o mesmo item selecionado. O caminho escolhido fica apenas nesta revisão.

A conferência cobre o conteúdo principal. Para preservar etiquetas, atributos e outros dados do Mac, use **Salvar pacote do Mac…**. A opção padrão **Sem referência externa** ainda detecta mudanças posteriores à revisão. Sem uma origem independente, o Mountly não consegue distinguir um dano anterior à primeira leitura de uma edição intencional. Depois da confirmação, os arquivos são enviados um a um. Se o envio falhar, os arquivos já confirmados no servidor permanecem lá.

## Recuperação por volume

Na revisão manual, só os arquivos selecionados são lidos por inteiro antes de confirmar o envio. Se os bytes mudarem entre a revisão e a preparação, mesmo que o tamanho e a data sejam iguais, o envio para. Uma cópia parcial pode ser exportada para inspeção. Em SFTP, FTP e FTPS, a conexão original pode [inspecionar e liberar uma reserva abandonada](docs/RECOVERY.md#após-suspensão-queda-de-rede-ou-edição-em-outro-mac) quando a operação já terminou.

Abra os detalhes do volume e use o botão de histórico. **Pendências** reúne os envios interrompidos. **No Mac** aparece no disco de edição e permite comparar e exportar versões locais. Em **Versões no S3**, informe o caminho relativo, inclusive de um objeto excluído. A listagem só começa ao solicitar a consulta. Recupere para um nome novo e confira os arquivos antes de substituir qualquer versão.

### Recuperar originais com o disco ejetado

1. Clique com o botão direito na conexão e escolha **Recuperar originais sem montar…**. A opção aparece quando já existe um disco de edição no Mac.
2. Filtre pelo nome do arquivo ou por parte do caminho. O painel mostra o tamanho dos arquivos encontrados no Mac e separa os ausentes dos que já parecem incompletos.
3. Para um arquivo, use **Salvar cópia…**. Para vários, use **Salvar lista em pasta…**. O total inclui todas as páginas do filtro. Limpe a busca para incluir todos os originais disponíveis.
4. Confira o tamanho e escolha um nome livre em outra pasta local. O Mountly confere o conteúdo guardado na primeira montagem, os blocos de leitura e a cópia gravada.

A pasta nova só aparece depois da conferência de todos os arquivos. Ela mantém os caminhos, inclusive os dos arquivos de zero bytes. Pastas vazias, itens ausentes ou já identificados como incompletos e edições posteriores ficam de fora. Para [retomar uma cópia interrompida](docs/RECOVERY.md#recuperar-um-original-com-o-disco-ejetado), use a mesma lista, o mesmo nome e o mesmo destino.

Esse caminho funciona sem acesso ao servidor. O Mountly consulta a configuração local da conexão e não abre os rascunhos. Arquivos vazios podem ser recuperados pelo índice. Os outros precisam ter sido lidos ou preparados neste Mac. A presença na lista não garante a integridade dos bytes. Se um arquivo falhar, tente os demais.

Para buscar uma alteração posterior, consulte [as outras versões disponíveis](docs/RECOVERY.md#recuperação-por-volume).

### Conferir uma lista com o disco ejetado

Para separar os originais íntegros quando uma cópia em lote falhar, abra **Recuperar originais sem montar…**, filtre os caminhos se quiser e clique em **Conferir lista**. A conferência percorre todas as páginas, lê os dados locais disponíveis e verifica a tabela de blocos. Você pode cancelar. Sair da tela também interrompe a leitura.

<img src="docs/images/stored-check.png" alt="Originais sem confirmação e conferidos, separados por abas" width="342"> <img src="docs/images/stored-confirm.png" alt="Resumo antes de salvar oito arquivos conferidos, deixando sete de fora" width="342">

Em **Sem confirmação**, confira os nomes que precisam de atenção e preserve os dados do disco. Em **Conferidos**, revise os demais. **Salvar conferidos em pasta…** propõe uma pasta nova com apenas os itens dessa segunda lista. O Mountly volta a conferir cada arquivo ao copiá-lo. Se algo mudou e a cópia parar, atualize o índice pelo botão de recarregar e confira a lista outra vez.

### Resgatar um arquivo com a tabela de blocos danificada

Depois de **Conferir lista**, abra **Sem confirmação**. Para arquivos maiores que 256 KiB, o botão **Resgatar…** tenta validar o conteúdo inteiro com a soma registrada no Mac. Escolha um nome novo. A conferência do original acontece antes de criar a cópia. O Mountly confere o conteúdo novamente enquanto grava e relê a cópia antes de confirmar o resultado.

<img src="docs/images/stored-meter.png" alt="Conferência do arquivo inteiro com percentual e opção de cancelar" width="342">

Se o arquivo estiver incompleto, tiver sido trocado ou não tiver uma marca de integridade válida, o resgate para. O original e a tabela permanecem intactos. Salvar uma cópia não repara o disco. O arquivo continua em **Sem confirmação** enquanto houver um problema na leitura por blocos.

### Recriar uma tabela de blocos ausente

Depois de ejetar o disco, clique com o botão direito na conexão e abra **Recuperar originais sem montar…**. Filtre o caminho, clique em **Conferir lista** e veja os itens em **Sem confirmação**.

Se faltar a tabela de blocos de um arquivo maior que 256 KiB, **Recriar tabela ausente…** permite recuperá-la a partir dos bytes guardados no Mac. Para guardar uma cópia à parte antes, use **Resgatar…**. As duas ações dependem da soma registrada quando o Mountly guardou o original.

<img src="docs/images/stored-repair.png" alt="Confirmação do arquivo e da quantidade de dados a conferir antes de recriar a tabela" width="335">

Ao confirmar **Recriar tabela**, o Mountly lê o arquivo inteiro. Só instala a tabela nova se a soma SHA-256 conferir, o disco continuar ejetado e a tabela ainda estiver ausente. A operação preserva o original, as edições e os dados no servidor. Você pode cancelar durante a leitura.

Clique em **Conferir lista** novamente para conferir a leitura por blocos. Se a tabela existir e estiver danificada, use [Resgatar…](#resgatar-um-arquivo-com-a-tabela-de-blocos-danificada) e preserve a pasta do disco.

### Salvar uma cópia de recuperação

Escolha um nome novo fora dos volumes do Mountly. Ao salvar uma pendência, um original do disco, uma cópia de recuperação ou um pacote do Mac, o app mantém aberta a pasta selecionada. Se o caminho passar a apontar para outra pasta, confira a pasta original antes de repetir. Uma cópia já publicada pode estar lá. Para mover uma cópia de recuperação para o Lixo, mantenha o arquivo escolhido para a conferência no mesmo lugar até o fim.

No APFS, o arquivo aparece com o nome escolhido depois da verificação. No exFAT, o app reserva o nome e mantém a gravação oculta no Finder enquanto confere o conteúdo. Programas que leem arquivos ocultos já podem enxergá-la. Aguarde a confirmação. Se a exportação parar, **preserve o original** e use **⇧⌘.** no Finder para inspecionar arquivos ocultos. Uma cópia interrompida pode ocupar o nome. Tente de novo com outro nome e confira os bytes antes de descartar qualquer arquivo.

## Receber alterações do servidor

1. Abra **Revisar e enviar… → Uso offline**. Conclua a preparação se houver originais faltando.
2. Escolha **Servidor → Verificar servidor**. A comparação lê a última referência comum, o disco e o servidor. Pode reler todos os arquivos remotos. No WebDAV, a verificação completa lê o conteúdo mesmo se o identificador da versão continuar igual. Alguns servidores repetem o identificador em edições de mesmo tamanho. A verificação não envia nem substitui documentos.
3. Filtre pelo nome e escolha **Revisar** ao lado de um arquivo. Confira o caminho, a origem da alteração e os tamanhos antes de confirmar. O Mountly confere novamente as versões e pausa o envio automático ao aplicar a escolha.
4. Verifique novamente ao terminar. A prévia é uma fotografia daquela consulta. Se quiser, ative **Comparar o disco inteiro ao montar e reconectar**. A opção vale para a montagem e o comando **Reconectar**. Não há varredura periódica.

<img src="docs/images/server.png" alt="Conflito em Relatório.txt e dois novos arquivos com origens diferentes" width="368">

| O que aconteceu | Como decidir |
|---|---|
| Um lado mudou | Receba a versão do servidor ou envie a do Mac, conforme a origem |
| Ambos mudaram | **Manter ambas no Mac** guarda a local com prefixo `Local-` e coloca a remota no caminho original. Também é possível escolher uma versão |
| Conteúdos iguais | **Confirmar versão comum** atualiza a referência sem reenviar |
| Caminho ausente ou possível movimentação | Confira os dois caminhos. O app permite repor a cópia ausente e criar pastas. Exclusões nunca são propagadas automaticamente pelo disco de edição |
| Falha de acesso, versão alterada ou nomes incompatíveis | Resolva a causa e refaça a verificação. Confira as [cópias de recuperação](docs/RECOVERY.md) |

A comparação exclui nomes ocultos, temporários comuns, backups do Mountly e formatos reconhecidos de pacotes como `.pages`, `.app` e `.photoslibrary`. Um pacote pode conter muitos arquivos interdependentes. Para transportá-lo, feche o aplicativo e compacte o documento antes do envio. Confira a seleção manual, que pode listar componentes individuais.

## Guardar versões no Mac

O disco de edição retém as versões preparadas em envios manuais e automáticos. Em **Recuperação → No Mac**, compare ou exporte uma versão mesmo após apagar o arquivo no Finder. Para liberar espaço, indique uma cópia independente fora dos volumes do Mountly. Os bytes e atributos do Mac devem coincidir.

Se quiser proteger também os rascunhos, com o envio automático desligado, ative **Guardar versões dos rascunhos no Mac**. A primeira montagem pede autorização para baixar os originais que faltam. O app guarda uma versão depois de três segundos sem novos eventos naquele arquivo. Funciona sem rede. As versões usam espaço adicional até a remoção manual. A cópia pode não existir se você apagar o arquivo durante esse intervalo. Consulte as [exceções](docs/RECOVERY.md#recuperação-por-volume).

## Enviar automaticamente ao salvar

1. Ejete o disco e abra o lápis da conexão. Com **Disco local com edição** ativo, marque **Envio automático**, salve e monte. Perfis antigos e modelos importados continuam com envio manual.
2. Quando o Mac pedir autorização para guardar os originais, confira o tamanho e selecione **Baixar e verificar**. O app pode transferir o conteúdo duas vezes nessa etapa para conferir os bytes de servidores sem versão forte. Em discos anteriores, confirme apenas se o servidor ainda tiver os mesmos originais.
3. Edite pelo Finder. O número ao lado de **Envio automático** mostra quantos caminhos aguardam verificação. Assim que recebe o aviso de gravação, o Mountly começa a conferir o conteúdo. Espera pelo menos três segundos sem novos avisos daquele arquivo e compara os bytes preparados para envio com a primeira leitura. Se o conteúdo mudar sem uma nova gravação identificada, o app pausa o envio e pede revisão. Cada disco publica uma versão por vez. **Uma pausa na digitação pode publicar um documento ainda aberto.** Para arquivos sensíveis ou programas que salvam por etapas, prefira o envio manual.
4. Use **Pausar** antes de fazer edições privadas. A pausa vale até retomar ou remontar. **Retomar** acompanha gravações futuras. Edições feitas na pausa e itens ainda na fila ao pausar ou ejetar ficam disponíveis para revisão manual. Para desativar permanentemente, desmarque a opção no perfil.
5. Se o indicador mostrar uma falha, confira **Transferências** e **Revisar e enviar…**. Resolva as pendências antes de retomar. Não há repetição automática de um envio sem confirmação.

**Possível edição simultânea.** Antes da publicação no disco de edição, o Mountly procura na pasta remota nomes temporários usados por Word, Excel, PowerPoint e LibreOffice. Se houver um sinal compatível, preserva sua edição e pausa o envio automático. Um marcador pode estar desatualizado ou corresponder a mais de um documento. Confira as [opções de recuperação](docs/RECOVERY.md#possível-edição-simultânea) antes de retomar.

<img src="docs/images/automatic.png" alt="Envio automático pausado com duas alterações para revisão" width="368">

Antes de publicar automaticamente, o disco preserva a edição preparada e, quando há substituição, a versão anterior verificada. Essas cópias ficam no Mac mesmo se o arquivo for apagado no Finder. Uma cópia local pode corresponder a uma tentativa que falhou. Ela não comprova a publicação. O histórico usa espaço fora do cache e pode ser revisado em **Recuperação**. Se faltar espaço, o envio para antes de substituir o arquivo remoto.

O envio automático acompanha gravações locais por eventos do macOS. Ignora exclusões, arquivos vazios e os filtros de segurança da comparação. Mover uma pasta inteira pode gerar apenas um evento de diretório. Confira a revisão depois de movimentações em lote. O envio pausa quando o sistema relata eventos perdidos, a fila ultrapassa 512 caminhos ou há alterações em 32 caminhos distintos em 10 segundos. Renomeações e remoções contam para esse limite. A proteção age sobre eventos recebidos, pode atingir importações legítimas e não desfaz um envio iniciado. Confira a **Fila para revisão** e faça uma comparação completa, pois a lista mostra até 512 caminhos e a observação para durante a pausa. Marque os avisos como vistos depois de revisar. Retomar acompanha apenas novos eventos. A **Fila para revisão** guarda avisos recebidos antes de uma pausa ou interrupção. Use **Comparar conteúdo** para procurar outras mudanças. **Marcar avisos como vistos** limpa os avisos sem publicar as edições.

### Conferir um bloqueio WebDAV

Desde a compilação 141, abra o menu de contexto de um arquivo em **Arquivos** ou de uma substituição em **Revisar e enviar…** e escolha **Conferir bloqueio WebDAV…**. A [consulta de bloqueios do servidor](https://www.rfc-editor.org/rfc/rfc4918.html#section-15.8) é pontual. O Mountly não adquire nem libera travas de edição.

- **Bloqueio ativo** interrompe a operação antes da publicação. Aguarde a liberação e confira a versão do servidor.
- **Sem bloqueio informado** vale para o momento da consulta. Outra sessão ainda pode obter uma trava.
- **Consulta sem suporte** mantém as verificações habituais de versão. Uma resposta incompleta impede a substituição.

Antes de substituir, mover ou excluir um arquivo WebDAV existente, o app faz uma nova consulta. Uma trava que aparece durante a publicação pode deixar uma [pendência sem confirmação](docs/RECOVERY.md#possível-edição-simultânea). Não repita o envio até conferir os arquivos.

<img src="docs/images/dav-lock-locked.png" alt="O servidor informou um bloqueio de edição" width="335">

## Renomear arquivos em lote no S3

A partir da compilação 258, abra **Arquivos** no volume S3 de rede com escrita habilitada. Entre na pasta, escolha **Renomear em lote…** e selecione até 256 arquivos. Combine prefixo, sufixo e substituição de texto. Confira os nomes na prévia, clique em **Conferir conteúdo** e revise antes de autorizar a renomeação.

O bucket precisa de versionamento ativo e acesso ao histórico e às tags das versões. A conferência lê o conteúdo sem alterar o servidor. Depois da aprovação, o Mac lê cerca de quatro vezes o tamanho da seleção em um lote concluído, além das consultas de nomes e metadados. O serviço pode cobrar por tráfego, requisições e versões armazenadas. Reserve espaço no Mac para o maior arquivo e a margem de segurança.

O Mountly preserva uma cópia local durante cada renomeação. Cria o novo objeto com a condição de que o nome esteja livre, confere a versão publicada e só então solicita um marcador de exclusão na origem. O serviço precisa respeitar a criação condicional. Esses pedidos são separados e uma interrupção pode deixar os dois nomes visíveis.

<img src="docs/images/s3-rename.png" alt="Lote S3 com uma renomeação confirmada, outra para conferir e uma terceira sem tentativa" width="640">

Se houver um conflito, o lote para. Em **Recuperação → Renomeações…**, [salve o original e confira o histórico](docs/RECOVERY.md#conferir-uma-renomeação-s3). **Revisar itens sem tentativa** oferece uma nova prévia apenas dos arquivos que ficaram de fora.

## Renomear arquivos em lote no WebDAV

A partir da compilação 145, abra **Arquivos** em um volume WebDAV de rede com escrita habilitada. Entre na pasta e escolha **Renomear em lote…** na barra de ferramentas.

1. Selecione até 256 arquivos da mesma pasta. O filtro ajuda a encontrá-los e **Marcar página** inclui só a página visível. A seleção continua ao trocar de página ou filtro.
2. Combine prefixo, sufixo e substituição de texto. O sufixo entra antes da última extensão. Use **Ver prévia** para conferir os nomes lado a lado. O Mountly recusa nomes já ocupados, duplicados, equivalentes no Finder ou que exigiriam trocar duas posições.
3. Clique em **Conferir conteúdo**. Esta etapa lê os arquivos no servidor sem mudar nomes. Confira toda a lista e clique em **Renomear no servidor…** para autorizar as alterações.

A operação exige arquivos visíveis, versões fortes, consulta de bloqueios compatível e um servidor que respeite as condições do WebDAV. Pastas, itens de recuperação e marcadores de edição ficam fora da seleção. As garantias dependem do servidor. O app não adquire travas exclusivas.

Cada mudança é independente. Reserve espaço para o maior arquivo do lote e para a margem de segurança. Antes da alteração, o Mountly lê o original de novo e guarda uma cópia verificada no Mac. Depois, confere os dois nomes e o conteúdo do destino. Em uma conclusão normal, libera a cópia daquele item. Uma falha interrompe o lote e mantém as operações já concluídas.

<img src="docs/images/dav-rename.png" alt="Resultado com o primeiro arquivo confirmado, o segundo para conferir e o terceiro sem tentativa" width="640">

Para abrir um resultado depois de reiniciar, use **Recuperação → Renomeações…**. Se uma resposta se perder, [confira os dois nomes e salve o original](docs/RECOVERY.md#conferir-uma-renomeação-webdav) antes de iniciar outro lote.

A partir da compilação 253, **Revisar itens sem tentativa** prepara outra prévia com os nomes que ainda não foram enviados. Confira o conteúdo e autorize a continuação. A reserva do original de um item incerto continua acessível no lote anterior.

## Duplicar em outra pasta do mesmo volume

Na compilação 257 ou posterior, entre em **Arquivos** e use **Duplicar em lote** no [WebDAV](#duplicar-arquivos-em-lote-no-webdav) ou [S3](#duplicar-arquivos-em-lote-no-s3). Selecione os arquivos, clique em **Escolher pasta…** e escolha uma pasta existente ou a raiz do volume montado. Para manter os nomes, deixe os campos em branco. Para criar as cópias na origem com outros nomes, clique em **Mesma pasta**.

Confira a pasta de destino e os nomes na prévia. A operação exige nomes livres. Se uma cópia ficar sem confirmação, [confira o resultado antes de continuar](docs/RECOVERY.md#retomar-em-outra-pasta-do-mesmo-volume).

<img src="docs/images/batch-folder.png" alt="Seleção de três arquivos para copiar de Studio para Invoices no mesmo volume WebDAV" width="640">

## Duplicar arquivos em lote no WebDAV

A partir da compilação 252, abra **Arquivos** em um volume WebDAV de rede com escrita habilitada. Na pasta desejada, escolha **Duplicar em lote no WebDAV…**. Os originais ficam no lugar.

1. Selecione até 256 arquivos da mesma pasta. Escolha outra pasta ou defina um prefixo, um sufixo ou uma substituição. Clique em **Ver prévia**. O Mountly recusa conflitos entre nomes, inclusive grafias que o Finder trata como equivalentes.
2. Clique em **Conferir conteúdo**. Confira a estimativa de leitura, escolha **Criar cópias…** e confirme. Cada arquivo é uma operação independente.
3. Se o lote parar, abra **Recuperação → Duplicações…**. [Confira os itens incertos e revise os que ainda não foram enviados](docs/RECOVERY.md#conferir-uma-duplicação-no-webdav).

O servidor executa a cópia. Para confirmar o conteúdo, o Mac lê o original na revisão, lê de novo antes de copiar e depois lê os dois arquivos. Em um lote completo, conte com cerca de quatro vezes o tamanho selecionado em leituras. O histórico local guarda nomes, versões e resumos do conteúdo.

Use um servidor compatível com bloqueios de arquivo, versões fortes e criação condicional. O Mountly pede [COPY](https://www.rfc-editor.org/rfc/rfc4918.html#section-9.8) com [If-Match](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.1) na origem e [Overwrite definido como F](https://www.rfc-editor.org/rfc/rfc4918.html#section-10.6) no destino. Se o servidor ignorar essas condições, a conferência posterior pode detectar uma divergência, mas não consegue impedir a sobrescrita.

## Duplicar arquivos em lote no S3

Na compilação 213 ou posterior, abra **Arquivos** em um volume S3 de rede com escrita habilitada. Entre na pasta e escolha **Duplicar em lote no S3…**. Essa operação conserva todos os nomes originais.

1. Selecione até 256 arquivos da pasta. Combine prefixo, sufixo e substituição de texto. Com o sufixo `-revisto`, por exemplo, `Relatório.pdf` vira `Relatório-revisto.pdf`.
2. Clique em **Ver prévia**. Confira cada par de nomes. Se algum destino já existir ou se dois nomes puderem colidir, revise a regra antes de continuar.
3. **Conferir conteúdo** lê os originais no Mac. Confira o volume de dados para a etapa seguinte. Clique em **Criar cópias…** e confirme para iniciar.

A cópia acontece dentro do serviço. Para conferir o que foi criado, o Mac lê os originais antes e depois da operação e os arquivos novos após a publicação. Incluindo a prévia de conteúdo, isso equivale a cerca de quatro vezes o tamanho selecionado em leituras. O servidor pode cobrar por tráfego, requisições e armazenamento. O histórico local guarda os nomes e os resumos de conteúdo. Não guarda o corpo dos objetos.

Use um serviço que respeite a criação condicional, inclusive ao concluir um envio em partes. Cada arquivo é publicado separadamente. Ao cancelar, o Mountly interrompe as leituras e aguarda a resposta de uma gravação já enviada. Uma intervenção de outro cliente, um cancelamento ou uma resposta perdida pode deixar parte das cópias no S3. Use [Recuperação → Duplicações…](docs/RECOVERY.md#conferir-uma-duplicação-no-s3) antes de repetir.

Na compilação 215 ou posterior, **Revisar itens sem tentativa** prepara uma nova prévia só com os arquivos que o lote não chegou a enviar. O Mountly confere se os originais continuam iguais e pede uma nova aprovação. **Ver continuação** abre o resultado desse novo lote.

<img src="docs/images/s3-duplicates.png" alt="Resultado de três duplicações com um item confirmado, um para conferir e um sem tentativa" width="640">

## Mover ou apagar no S3

Até a RC19, evite mover, renomear ou apagar itens no S3 enquanto outra pessoa ou aplicativo puder modificá-los. Copie e mantenha a origem.

Desde a compilação 254, mover ou renomear pelo Finder requer espaço livre no Mac para uma cópia temporária do arquivo e uma margem de segurança. O Mountly grava a cópia durante a leitura de conferência da origem. Antes de apagar, verifica os dois nomes e os conteúdos. Depois da exclusão, relê o destino e confere a pasta. Isso acrescenta tráfego e pode levar tempo em arquivos grandes. Uma interrupção pode deixar os dois nomes no servidor.

Se a remoção ou a cópia final ficar sem confirmação, abra **Recuperação** e [salve o original em uma pasta local](docs/RECOVERY.md#movimentação-interrompida-no-s3). Nunca há nova tentativa automática de exclusão. A cópia temporária contém os dados do arquivo. Ela fica no Mac até a confirmação ou sua revisão.

Desde a compilação 258, **mover ou renomear no S3**, inclusive na AWS, exige versionamento ativo, acesso ao histórico e leitura da versão original com suas tags. Ao usar um endpoint personalizado, a exigência de versionamento e histórico também vale para remover arquivos e marcadores de pasta. Se faltar uma dessas condições, use **Copiar** e mantenha a origem. A configuração do bucket continua sob seu controle. O endpoint padrão da AWS usa [exclusão condicional](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-deletes.html).

Alguns serviços compatíveis aceitam uma exclusão mesmo após uma alteração concorrente. Um marcador pode ocultar a edição mais recente. Diante de um aviso, confira [o histórico do caminho original](#histórico-no-s3) e salve as versões importantes antes de repetir qualquer operação.

## Lixeira no S3

Em **Arquivos** de uma conexão S3 de rede gravável, escolha **Mover para a lixeira do S3…** em um arquivo e confira os dois caminhos. A proteção equivalente para o Finder depende da opção de exclusão da conexão de rede.

O Mountly exige acesso ao histórico e uma versão identificável. Cria um objeto visível na mesma pasta com o nome `Mountly-Trash-<UUID>-<nome>`, confere conteúdo e metadados, verifica a versão salva e solicita a remoção condicional do nome original. A conferência baixa o conteúdo das duas cópias e pode gerar cobranças. Objetos protegidos, nomes longos demais e provedores sem o suporte necessário podem impedir a operação.

Para recuperar, escolha **Restaurar cópia no S3…** no item guardado e confira o destino sugerido. O nome original precisa estar livre. Para outro nome, use **Copiar no S3…**. A cópia da lixeira permanece no bucket. O app não faz limpeza automática. Permissões, regras de expiração e outras pessoas com acesso ao bucket podem afetar a cópia.

Se a operação for interrompida, confira os dois nomes e seus históricos antes de repetir. A cópia e a remoção são operações separadas. A última verificação de versão e a remoção condicional por ETag também são separadas. Uma gravação concorrente com o mesmo ETag nesse intervalo pode mudar a versão que receberá o marcador de exclusão. Mantenha o versionamento ativo e um backup independente.

## Proteger exclusões de rede pelo Finder

Em conexões de rede com escrita, **Exigir lixeira pelo Finder** protege pedidos de exclusão de arquivos. Ao habilitar a escrita pela primeira vez numa conexão nova, o editor marca a proteção. Confira o ajuste em conexões antigas. Os discos locais de edição continuam tratando exclusões como mudanças locais.

| Protocolo | O que acontece com a proteção ativa |
| --- | --- |
| S3 | Exige a versão observada, o histórico e uma cópia verificada na mesma pasta. As restrições da lixeira do S3 também valem aqui. |
| WebDAV | Exige um identificador forte. Solicita [MOVE sem substituir](https://www.rfc-editor.org/rfc/rfc4918.html#section-9.9) e [If-Match](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.1). Compara o conteúdo antes e depois. Para restaurar, usa COPY e mantém o item guardado. |
| FTP, FTPS e SFTP | **Bloquear exclusões pelo Finder** recusa a remoção. Os comandos de remoção desses adaptadores não aceitam uma condição de versão. |

Quando falta o identificador na requisição do Finder, a ponte exige uma versão vista na mesma sessão há menos de dois minutos. A memória desse controle é limitada a 512 registros por ponte. Sem referência válida, escolha o item em **Arquivos** e revise a operação. A proteção recusa pastas e exclusões de itens já retidos. Ela não converte uma gravação de substituição ou uma renomeação comum em exclusão.

No S3 protegido, a partir da compilação 302, se o Finder interromper o download e pedir o restante, o Mountly pode concluir **Mover** depois de conferir [o conteúdo completo e os trechos enviados](docs/BUILD.md#retomada-antes-da-lixeira-protegida). Se o Finder avisar que copiou e não conseguiu excluir, confira as duas pastas antes de repetir. Uma nova tentativa pode criar outra cópia.

Na conexão WebDAV protegida, a partir da compilação 146, o Mountly também compara os bytes entregues ao macOS com a leitura que antecede a remoção. Se o servidor reutilizar o mesmo identificador para outro conteúdo, o Mountly interrompe a operação antes de mover o arquivo. Uma leitura parcial, concorrente, antiga ou de outra sessão pode exigir revisão em **Arquivos**. Há espaço para até 512 registros de conteúdo por ponte. Quando o limite é atingido e o histórico precisa ser renovado, uma listagem sozinha deixa de autorizar exclusões. A conferência acontece durante o uso, sem consultas periódicas.

Desde a compilação 264, o Mountly também reconhece servidores WebDAV que omitem aspas no [identificador da listagem](https://www.rfc-editor.org/rfc/rfc4918.html#section-15.6). Se o arquivo já foi lido pelo Mac, a leitura precisa estar completa e corresponder ao que o servidor entregar novamente. Para um arquivo ainda fechado, o Mountly confirma primeiro o tamanho e a versão com uma consulta de cabeçalhos. A leitura condicional precisa devolver o [identificador forte](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.1) esperado. A conferência inclui arquivos vazios. Sem confirmação, use outro nome para a cópia.

A retenção é manual, sem expiração pelo app. A cópia permanece visível na mesma pasta e pode gerar custos. As regras do servidor e operações de outros clientes continuam valendo. Em **Arquivos**, escolha **Restaurar cópia** no item retido. O nome precisa estar livre. Em caso de erro, confira os dois caminhos antes de repetir. Um servidor que ignora condições HTTP não oferece a mesma garantia.

## Histórico no S3

Em **Arquivos**, abra **Versões no S3** no menu do arquivo. Se ele já foi excluído, use **Ver versões de um caminho…** e informe o caminho relativo exato. A lista inclui marcadores de exclusão. O Mountly consulta o histórico sob demanda, em páginas de até 40 entradas. O provedor precisa aceitar [ListObjectVersions](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectVersions.html) e autorizar a [leitura da versão](https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html).

Escolha uma versão com identificador estável e salve em um nome local livre. O Mountly verifica os dados antes de publicar o arquivo e mantém a versão atual no servidor. Marcadores de exclusão e versões com identificador `null` não permitem download. Se cancelar uma cópia histórica, o próximo download começa do início.

A recuperação histórica lê blocos de 1 MiB. Quando a leitura demora pelo menos 8 ms, há memória disponível e a conexão não tem limite de banda, o Mountly pode ler dois blocos em paralelo. Há no máximo uma conexão adicional por servidor e duas por processo. O app volta à leitura em série se o ganho for pequeno e interrompe a recuperação se o servidor mudar a versão. As cópias comuns continuam usando uma transferência contínua.

Se você abrir outro arquivo no disco enquanto recupera uma versão, o Mountly prioriza a leitura do disco. Havendo recursos disponíveis, o histórico passa a usar apenas a conexão auxiliar enquanto houver leituras e por 300 ms depois da última. O próximo bloco pode voltar a usar as duas conexões. Pausar libera o canal auxiliar e a reserva de RAM assim que terminar de gravar os blocos recebidos no arquivo temporário.

## Classe de armazenamento no S3

Em uma conexão S3 com escrita habilitada, abra **Armazenamento no S3**. Para arquivos novos, deixe o padrão do bucket ou escolha `STANDARD`, `STANDARD_IA` ou `INTELLIGENT_TIERING`. As substituições preservam a classe por padrão. Para alterá-la nos próximos envios, marque **Aplicar também nas substituições**. O ajuste não migra objetos existentes. Cópias e renomeações no mesmo S3 preservam a classe de origem. A seleção de classe fica fora dos modelos e backups para evitar ativar uma política de cobrança na importação.

O menu de contexto de um arquivo na lista do volume tem **Armazenamento no S3**. A consulta usa [HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html) com a ETag da listagem, sem baixar o conteúdo. Há uma conferência adicional por envio com classe explícita. Uma recusa ou divergência interrompe a confirmação. Confira o servidor antes de reenviar. Em serviços compatíveis, a disponibilidade de classes varia. Verifique os [custos de leitura, monitoramento e permanência mínima por classe](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html), inclusive para a releitura de conferência.

## Restaurar do Glacier

Em um volume de rede S3, abra **Arquivos** e use **Armazenamento no S3** no menu do arquivo. A consulta mostra a classe, a versão quando disponível, o estado e a validade da cópia temporária informada pelo servidor. Use **Atualizar** quando precisar. Não há sondagem periódica.

Para pedir uma cópia temporária de um objeto `GLACIER` ou `DEEP_ARCHIVE`, use um perfil gravável e uma versão identificável. Escolha Standard ou Bulk e de 1 a 30 dias. Revise a versão e as possíveis cobranças antes de confirmar. Se o objeto mudar, atualize a listagem e confira de novo. O aceite não indica que o objeto está pronto. Em caso de resposta perdida, consulte o estado antes de repetir. Objetos sem versão imutável e camadas arquivadas de Intelligent-Tiering ficam apenas para consulta.

Consulte a [operação de restauração](https://docs.aws.amazon.com/AmazonS3/latest/API/API_RestoreObject.html) e os [prazos típicos na AWS](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html). Os prazos dependem do provedor e do tamanho do objeto.

## Envios multipart incompletos

Em **Arquivos** no volume S3, escolha **Envios multipart**. A consulta lista os envios do perfil sob demanda. Se um provedor não listar por pasta, pesquise pelo caminho relativo completo. Um resultado vazio pode refletir essa limitação. Abra um envio para consultar seu identificador, idade e tamanho de cada parte. Os pedidos de [listagem de envios](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListMultipartUploads.html) e [listagem de partes](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListParts.html) requerem permissões próprias.

Para um lote interrompido, abra **Recuperação → Lotes do S3… → Revisar**. Se o primeiro arquivo sem recibo puder ter sido enviado em partes, clique em **Consultar partes…**. A consulta usa o caminho completo. Quando há mais de uma tentativa, escolha uma para conferir a quantidade de partes e o tamanho acumulado. Esta tela funciona em modo de leitura e preserva os envios de outros clientes. Para verificar se o arquivo foi publicado, volte à [revisão do lote](#conferir-um-lote-interrompido-no-s3).

![Consulta de partes pendentes de um lote do S3](docs/images/s3-pending-parts.png)

Se o servidor [devolver identificadores contraditórios ou uma página incompleta](docs/BUILD.md#respostas-multipart-ambíguas-no-s3), o Mountly interrompe a operação. Mantenha a origem e confira o arquivo publicado antes de iniciar outro envio. A falta de confirmação pode ocorrer mesmo depois de o servidor ter recebido todos os dados.

O cancelamento manual é individual. Ele exige um perfil gravável, o registro local desse identificador e uma cópia íntegra do arquivo neste Mac. O Mountly bloqueia envios ativos e de origem desconhecida. Isso inclui envios antigos sem registro do identificador. O Mountly confere novamente as partes antes de [cancelar o envio](https://docs.aws.amazon.com/AmazonS3/latest/API/API_AbortMultipartUpload.html) e verifica que o identificador deixou de responder. A pendência local fica disponível para recuperação. O bloqueio é local. Evite compartilhar o mesmo identificador de envio com outro cliente, pois ele ainda pode enviar uma parte após a última conferência.

## Object Lock no S3

Em **Armazenamento no S3**, confira os sinais de retenção e preservação legal que o servidor informou. Ao detectar proteção, o Mountly interrompe a substituição, a cópia interna, a movimentação ou a exclusão. Mesmo uma retenção com data passada continua bloqueada enquanto o servidor divulgar a restrição. O Mountly não tenta suspender proteções. Se uma cópia tiver sido criada antes de o servidor recusar a remoção da origem, confira ambos os caminhos.

A visibilidade desses campos em [HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html) depende das permissões da conta. Não deduza que um objeto está livre de restrições pela ausência do aviso. O Mountly consulta o objeto antes de excluir e usa a ETag no pedido. Para pastas, exige um marcador vazio com ETag. Mudanças apenas de política ou outra versão com a mesma ETag ainda podem ocorrer entre consulta e exclusão. Mantenha versionamento, políticas e controles de acesso no servidor.

## Metadados no S3

Antes de substituir um objeto, o Mountly lê seus cabeçalhos e tags. O envio reaplica o tipo, idioma, codificação, disposição, controle de cache, validade, metadados personalizados e tags quando presentes e suportados. O Mountly confere os atributos após o envio. Ao mover, compara origem e cópia antes de remover a origem. Se não conseguir ler as tags ou interpretar os campos, interrompe a operação. Use um nome novo para preservar o objeto anterior.

A conexão precisa ler as tags e poder gravá-las quando existirem. Essas verificações adicionam requisições. Objetos com retenção detectada ou criptografia de servidor diferente de AES256 são recusados nesse fluxo. As condições de versão não garantem exclusividade para uma mudança simultânea restrita às tags. ACLs, políticas do bucket e cobrança ficam fora da verificação. Consulte as operações [HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html), [GetObjectTagging](https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObjectTagging.html), [PutObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObject.html), [CreateMultipartUpload](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CreateMultipartUpload.html) e [CopyObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CopyObject.html).

Em uma conexão S3 de rede com escrita, abra **Arquivos** e clique com o botão direito em um arquivo com versão forte. Use **Copiar no S3…** e informe um caminho novo relativo à raiz configurada, como `projeto/relatorio.pdf`. A pasta já deve existir. O Mountly usa [UploadPartCopy](https://docs.aws.amazon.com/AmazonS3/latest/API/API_UploadPartCopy.html) e [conclusão multipart condicional](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html) em cópias e movimentações de objetos não vazios. Um objeto vazio usa gravação condicional. O alerta informa a leitura esperada de duas vezes o tamanho do arquivo para conferir origem e destino. Há tráfego adicional de controle. Se a operação falhar, confira o destino antes de repetir. O Mountly não tenta outro método automaticamente.

Só habilite escrita concorrente em serviços que respeitem as condições na publicação e na remoção. Não há transação única entre a cópia e a remoção da origem.

## Transportar arquivos com atributos do Mac

Para enviar um arquivo com datas, etiquetas, bifurcação de recursos e atributos estendidos, escolha **Enviar pacote do Mac…** em **Arquivos** numa conexão de rede gravável. O Mountly cria um [Apple Archive](https://developer.apple.com/documentation/applearchive) com um nome novo e sufixo `.aar`. Ele extrai uma cópia privada do pacote recém-criado para conferir o conteúdo e os atributos antes do envio. O envio usa o diário e a conferência no servidor. Etiquetas e atributos podem conter informações pessoais.

No disco de edição, o menu de contexto de um item na revisão oferece **Salvar pacote do Mac…**. A cópia fica fora dos volumes do Mountly. A edição continua pendente e o arquivo simples no servidor permanece intacto.

Para recuperar um pacote de procedência conhecida, salve uma cópia verificada e abra-a no Mac. O Mountly não extrai arquivos recebidos automaticamente. O formato preserva os dados dentro de um único arquivo, sem depender de atributos nativos no S3, FTP, FTPS, SFTP ou WebDAV. Dono, grupo e ACLs ficam de fora. A cópia verificada de um arquivo simples tenta aplicar a data de modificação informada pelo servidor. A precisão depende do protocolo e do disco de destino.

## Consultar o histórico de um arquivo

Em **Limites desta conexão**, ative **Registrar atividades por arquivo** antes de montar. O padrão é desligado. Em **Recuperação → Atividades por arquivo**, filtre pelo caminho, referência de conteúdo, operação, resultado e período. O registro distingue uma cópia local, um envio com conteúdo verificado no servidor e outras operações aceitas pelo protocolo. Uma operação sem confirmação pode ter chegado ao servidor. Revise as pendências antes de repetir.

Os registros ficam em SQLite privado no Mac. Cada perfil retém no máximo 512 eventos. O app descarta os registros de mais de 30 dias ao consultar ou incluir um evento. Enquanto o app está ocioso, não há varredura. Desativar mantém o histórico anterior. **Limpar atividades** inclui destinos antigos desse perfil e preserva arquivos, diários e cópias de recuperação. Remover a conexão também limpa os registros.

O relatório compartilhável exclui os caminhos. O histórico registra os caminhos relativos, data, operação e resultado, junto de uma referência curta derivada do conteúdo confirmado quando disponível. Não registra senhas, o identificador bruto do servidor nem o destino local de uma exportação. Não é uma trilha de auditoria completa. Leituras comuns do Finder, arquivos individuais de lotes e operações internas podem ficar de fora.

## Saúde do volume

Nos detalhes, abra o estetoscópio para consultar a última comunicação, o tempo até o primeiro byte da última operação bem-sucedida, falhas e pendências. As reservas exibidas pertencem a operações do Mountly neste Mac. O espaço livre é o do armazenamento local. O botão de atualização consulta contadores em memória, sem abrir uma sessão de rede.

Em **Onde o volume demora**, os avisos usam apenas medições da sessão, sem sondagens. A média inclui todas as observações. Para classificar atrasos, o Mountly exige pelo menos três amostras da etapa e exclui a mais lenta do cálculo do alerta. Tempos acima dos limites sugerem onde investigar. A espera entre o [fim da preparação](https://curl.se/libcurl/c/CURLINFO_PRETRANSFER_TIME_T.html) e o [primeiro byte](https://curl.se/libcurl/c/CURLINFO_STARTTRANSFER_TIME_T.html) inclui a rede e o servidor. A recepção pode incluir a espera pela gravação local. O painel também informa pressão de memória, menos de 256 MiB livres ou falhas consecutivas.

Os dados incluem transferências e respostas de listagens, inclusive tentativas repetidas. A medição começa ao montar e termina ao ejetar. O transporte por rclone registra as operações solicitadas ao auxiliar e os bytes dos arquivos recebidos. O macOS gerencia diretamente SMB e NFS. **Copiar diagnóstico** coloca na área de transferência o protocolo, datas e métricas, sem endereços, nomes de arquivos, credenciais ou mensagens do servidor.

No S3, clique em **Estimativa S3** e informe suas tarifas em USD por mil requisições ou por GB decimal. Em branco significa desconhecido. Use zero para uma categoria gratuita. As tarifas ficam salvas por destino neste Mac. **Iniciar período** começa a medir a partir desse instante. **Desde a montagem** recupera os totais da sessão. Atualize após concluir a operação. Os contadores reiniciam ao ejetar. O cálculo inclui tentativas e releituras, usa as tarifas atuais para todo o período e não prevê a fatura do provedor.

## Quando um disco não monta

Se o Mountly detectar nomes incompatíveis, duplicados ou um limite do disco durante a listagem, a mensagem mostra o primeiro problema e caminhos relativos à conexão. Formas Unicode equivalentes aparecem com os códigos de caracteres que as diferenciam. Escolha uma subpasta que não inclua o problema. Para nomes que diferem apenas por maiúsculas, também é possível tentar o modo de rede. O Mountly preserva os nomes no servidor.

Ao salvar pelo Finder, os acentos podem chegar do Mac com uma representação diferente. O diário conserva a grafia do servidor para o arquivo existente. Se a conferência antes da publicação encontrar outro destino, a alteração fica disponível para revisão.

## Copiar entre buckets

Com duas conexões S3 montadas, em **Arquivos**, abra o menu de um objeto e escolha **Copiar entre buckets**. O destino precisa ser uma conexão de rede gravável em outro bucket, no mesmo serviço, região, porta e modo de transporte. O Mountly exige o mesmo identificador de acesso ou o mesmo perfil e conta esperada da AWS. O menu não oferece arquivos de um disco com edições locais.

Use um caminho novo em uma pasta existente. A cópia preserva a origem. Para objetos com conteúdo, o app solicita a [cópia de partes dentro do serviço](https://docs.aws.amazon.com/AmazonS3/latest/API/API_UploadPartCopy.html) e condiciona a [publicação à ausência do nome](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html). É necessário que o serviço respeite essas condições. O Mac lê os dois conteúdos para comparar os bytes e confere os metadados compatíveis. A confirmação informa esse volume de dados, sem incluir listagens e cabeçalhos. Se a conexão cair após a publicação, confira o destino antes de tentar de novo. Uma cópia sem confirmação não dispara remoção automática.

## Copiar para S3

Monte uma conexão S3 de rede com gravação habilitada. No painel **Arquivos** de uma conexão SFTP, FTP, FTPS ou WebDAV, clique com o botão secundário em um arquivo ou pasta e escolha **Copiar para S3** e o volume. Informe um caminho livre dentro de uma pasta existente. Confira origem, destino, número de arquivos, total de dados e maior arquivo temporário antes de confirmar.

O conteúdo passa pelo Mac, um arquivo por vez. A conferência pode exigir uma segunda leitura da origem e sempre relê o objeto enviado. Isso consome tráfego, requisições e possível espaço faturável. Cada objeto é criado condicionalmente e fica disponível ao terminar o envio. O lote inteiro não é atômico. A origem é preservada. O app não replica permissões, etiquetas ou timestamps do sistema de origem.

Uma pasta vazia gera um objeto de zero bytes com nome terminado em `/`. Se esse objeto sumir após uma tentativa de criação, a retomada para e preserva o que já chegou. [Veja como conferir o destino](docs/RECOVERY.md#retomar-uma-transferência-para-s3).

Para retomar uma interrupção, use as mesmas conexões e caminhos. O Mountly confere novamente as versões e os arquivos que já chegaram. Se outra pessoa ocupar ou alterar o destino, preserve o trabalho e escolha outro nome. Pausar e cancelar aguardam o envio em curso. Os objetos já publicados ficam no S3. O diário e eventuais cópias temporárias ficam em `~/Library/Application Support/Mountly/Transfers` até a conclusão, sem criptografia adicional. Não há envio automático após reiniciar.

O Mountly vincula o comprovante ao arquivo temporário e registra a versão observada no S3. A compilação 64 também exige que a pasta de destino mantenha a grafia confirmada na revisão. Comprovantes de versões anteriores podem exigir outro nome de destino. Se o Mountly recusar uma retomada, [preserve a pasta de trabalho e confira o destino](docs/RECOVERY.md#retomar-uma-transferência-para-s3).

## Recuperar a lista de conexões

Se o menu mostrar **Lista de conexões protegida**, termine as transferências e ejete os volumes. Clique em **Recarregar** se outra janela tiver salvo uma alteração. O Mountly suspende novas montagens e mudanças de perfil enquanto não puder conferir a lista. Os volumes abertos continuam acessíveis.

Com um registro local íntegro, **Revisar e restaurar…** confere cada conexão com o perfil correspondente nas Chaves e mostra quais nomes e protocolos podem voltar ao menu. Para prosseguir, confira a lista e escolha **Restaurar lista**. Se houver dados anteriores, salve uma cópia em um arquivo novo no Mac. O arquivo contém os dados originais da lista e pode incluir nomes privados. Ele fica sem criptografia. Escolha uma pasta local com permissões de acesso privado, fora dos volumes do Mountly. O app confere a pasta, o arquivo e os bytes antes de substituir a lista. Se você cancelar, trocar o arquivo ou mover a pasta durante a revisão, a restauração para. Uma cópia já salva é mantida. A restauração não altera credenciais, arquivos em edição nem pendências e não monta volumes por conta própria.

Se faltar uma referência confiável, use **Salvar original…** quando disponível. Guarde o arquivo junto do seu último backup de configurações. Uma cópia de uma lista danificada pode ser ilegível e não serve como backup completo. O app não tenta adivinhar quais conexões remover.

## Backup de configurações

Abra **Ajustes → Avançado → Exportar backup…** e escolha um nome novo. O JSON guarda os perfis, caminhos, limites, favoritos e sete preferências de rede e cache. Também mostra quais conexões tinham montagem automática. Marque a opção de redes Wi-Fi somente se quiser guardar os nomes delas. O arquivo fica legível. Proteja-o como informação privada. A soma SHA-256 detecta danos acidentais e não autentica a origem.

Em **Restaurar backup…**, confira os servidores antes de digitar credenciais. Escolha quais perfis configurar, use nomes livres e informe novamente usuário, segredo, chave ou remoto do rclone conforme o protocolo. Cada perfil ganha um identificador novo e começa em somente leitura, sem montagem ou envio automático. Ative manualmente as regras desejadas. Confira a rede se o nome foi omitido. Para importar os atalhos, marque **Restaurar favoritos nesta conta** depois de conferir o destino. O nome da conta original não fica no backup. **Aplicar desempenho** é independente e vale para o app inteiro.

O backup não contém arquivos de trabalho, discos, originais offline nem envios pendentes. Guarde as edições antes de trocar de Mac. Restaurar configurações não substitui conexões existentes nem liga um perfil novo a um disco antigo.

## Comparar pastas

Em **Arquivos**, clique no ícone de dois painéis. A pasta aberta começa em A. Escolha B no seletor do Mac. É possível trocar qualquer um dos lados por uma pasta local ou de outro volume montado. Para descartar dúvidas entre edições locais e dados publicados, o seletor recusa os discos de edição do Mountly. A comparação de um disco de leitura consulta o servidor novamente.

Cada nível mostra nomes exclusivos de A ou B, tamanhos ou tipos divergentes e itens ainda sem confirmação. Uma falha de listagem interrompe a comparação. Abra uma subpasta comum para comparar o próximo nível. A lupa lê os dois arquivos por inteiro e compara os resumos SHA-256. O Mountly confere se as pastas, os nomes e as sessões ainda correspondem à listagem. Sem versão forte, ele lê o conteúdo remoto duas vezes. Se a origem não tiver versão forte, a segunda leitura ocorre depois da conferência do destino, para detectar mudanças com o mesmo tamanho e data. Links simbólicos locais e arquivos especiais ficam sem conferência. Os resultados descrevem os bytes lidos durante a consulta. Use **Atualizar** após alterações. A comparação não escreve nos arquivos.

### Arrastar do Finder para uma prévia

Abra **Arquivos** em um volume de rede, navegue até o destino e clique em **Simular com itens do Finder…**. A janela fica aberta enquanto você escolhe os originais no Finder.

1. Selecione até 256 arquivos ou pastas da mesma pasta local no Finder. Use ⌘C, volte à janela do Mountly e pressione ⌘V. Também é possível arrastar a seleção ou usar **Escolher itens…**.
2. Confira o destino e os itens selecionados. Uma pasta inclui seu conteúdo. **Atualizar** mantém a seleção. Use a seta para voltar e escolher outros itens.
3. Em S3 de rede com escrita, **Revisar novos…** permite copiar somente itens novos depois da confirmação. Consulte os [limites de envio](#enviar-apenas-os-itens-novos-ao-s3). Nos demais destinos, a janela oferece simulação e comparação.

A partir da compilação 294, também é possível **arrastar anexos de outro app**. Solte os arquivos na área tracejada e espere a seleção completa. Se a entrega falhar, salve os anexos no Mac e escolha os arquivos locais. O Mountly aceita até 256 arquivos por vez nesse modo. Para pastas e pacotes, use o Finder. A janela aceita cópias e mantém os originais no app de origem.

Desde a compilação 288, a área tracejada também oferece **Colar do Finder** no menu de contexto. Para copiar entre pastas no próprio Finder, use ⌘C e ⌘V diretamente, sem abrir a simulação.

A simulação mantém os originais no Mac. Se a origem permitir apenas mover, se a seleção incluir links no primeiro nível ou se uma parte dela for inválida, o Mountly recusa o conjunto. Se uma versão mudar durante a revisão, confira os originais antes de recomeçar.

<img src="docs/images/finder-selected.png" alt="Prévia de três itens do Finder com dois arquivos novos e um arquivo já existente" width="640">

### Simular uma transferência

Depois de comparar duas pastas, clique em **Simular…**. A janela mostra a origem e o destino. Use **Inverter** para consultar a direção oposta. O Mountly lista as subpastas da origem e as correspondentes no destino, sem baixar o conteúdo dos arquivos. Cada listagem remota pode ter custo no provedor.

- **Novos** são arquivos e pastas que faltam no destino. Só esses arquivos entram na soma **A copiar**.
- **Manter** inclui as pastas em comum e os itens exclusivos do destino. A simulação preserva toda a árvore de uma pasta exclusiva do destino sem abrir suas subpastas.
- **Não conferidos** são arquivos com mesmo nome e tamanho. Use a lupa para uma comparação individual ou confira o filtro inteiro na simulação.
- **Conflitos** incluem tipos ou tamanhos diferentes, grafias que podem colidir e links na origem. A prévia não desce por uma pasta em conflito.

Filtre por caminho ou resultado. A lista mostra até 100 itens por página e os totais continuam valendo para a simulação inteira. Se uma listagem falhar, houver mais de 200 mil itens ou mais de 4.096 pastas a percorrer, escolha uma subpasta e tente de novo. **Atualizar** consulta os dois lados novamente.

### Conferir o conteúdo de várias páginas

Em **Simular…**, filtre os caminhos e clique em **Conferir conteúdo…**. A revisão reúne todos os arquivos de mesmo nome e tamanho que correspondem ao filtro, inclusive os das próximas páginas. Confira a lista e a estimativa antes de iniciar a leitura. **Via Mountly** estima os dados lidos pelos adaptadores remotos. O total considera os dois lados e as releituras de arquivos sem um identificador forte de versão. As listagens, falhas e outras pastas do Finder também podem gerar tráfego.

Clique em **Conferir conteúdo** para comparar o SHA-256 dos arquivos. O resultado separa **Idênticos**, **Diferentes** e **Sem confirmação**. Esta última categoria indica conteúdo que mudou entre leituras. A conferência considera os dados do arquivo. Datas, permissões e atributos do Finder ficam fora dessa comparação.

Se uma pasta mudar, a conexão falhar ou você cancelar, o Mountly descarta o resultado parcial. Use **Última conferência** para reabrir o último relatório concluído e conferir seu horário sem baixar os dados novamente. O relatório vale para os arquivos lidos naquele momento e fica em memória até outra conferência, uma atualização, uma inversão ou o fechamento da simulação. Conferir nunca grava, exclui ou autoriza substituições.

### Copiar apenas os itens novos

Com a origem em um volume remoto do Mountly e o destino em uma pasta local, **Revisar novos…** reúne os novos itens que correspondem ao filtro em todas as páginas. A revisão mostra os caminhos escolhidos, incluindo as pastas que faltam para chegar a eles, e recalcula o total. Filtrar por `.pdf` pode incluir `Exemplos/Montanha.pdf` e sua pasta sem incluir os demais arquivos de `Exemplos`.

O Mountly consulta novamente os dois lados. Se o servidor não fornecer uma versão forte, **Conferir conteúdo** lê os arquivos afetados para registrar seu SHA-256. Esses arquivos também serão lidos durante a cópia e ao final da verificação. Só **Copiar novos** inicia a gravação. Acompanhe, pause ou cancele em **Transferências**.

A cópia requer espaço livre para todos os arquivos selecionados. Os dados ficam em uma pasta privada no destino até a conferência do lote. Depois, cada nome é criado de forma exclusiva. Se outro aplicativo ocupar um nome nessa etapa, a cópia para e mantém tanto o item concorrente quanto os arquivos concluídos. Atualize a simulação antes de tentar de novo. Uma interrupção abrupta ou uma edição de um temporário pode deixar uma pasta oculta `.Mountly-….partial` para revisão. A cópia filtrada não retoma esses temporários automaticamente.

### Enviar apenas os itens novos ao S3

Use uma conexão S3 em **modo de rede com escrita**. Compare a pasta do volume com uma pasta local, abra **Simular…** e clique em **Inverter** para deixar o Mac na origem. Escolha o bucket ou uma pasta que já exista nele.

1. Filtre os caminhos e clique em **Revisar novos…**. Confira o nome da conexão, o bucket e as chaves completas, inclusive o prefixo configurado. O filtro vale para todas as páginas. O Mountly inclui as pastas necessárias e deixa de fora os caminhos com componentes iniciados por ponto. A opção de incluí-los exige uma nova conferência.
2. Clique em **Conferir arquivos**. O Mountly confere as listagens e calcula o SHA-256 dos arquivos locais selecionados. Essa etapa não grava nada no S3.
3. Clique em **Enviar novos**. Cada arquivo usa uma cópia temporária privada e verificada. Reserve espaço local para o maior arquivo. O Mountly preserva a grafia dos prefixos existentes, usa Unicode NFC nos componentes novos e cria marcadores de tamanho zero para pastas vazias. Envia o conteúdo principal dos arquivos. Etiquetas, permissões e outros atributos do Mac permanecem na origem.
4. Acompanhe em **Transferências**. O painel mostra o nome e a posição do item no lote. A barra recomeça em cada etapa, da preparação da cópia até a releitura no S3. A velocidade e a estimativa de tempo se referem ao envio do arquivo atual. A releitura pode gerar custos de tráfego e armazenamento. Aguarde **Envio confirmado** no histórico para considerar o lote concluído.
5. Pausar ou cancelar aguarda o item em curso. Os itens concluídos permanecem no bucket.

A proteção depende de o servidor respeitar [criações condicionais no S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html), inclusive ao concluir um multipart. A condição vale para uma chave por vez. Não há transação para a árvore inteira nem bloqueio de outras chaves. Se outro cliente ocupar uma chave ou a resposta se perder, o lote para. Quando possível, o Mountly consulta o objeto para informar se os bytes conferem. Mesmo conteúdo não comprova qual cliente o publicou. **Atualize** a simulação e use a lupa para conferir objetos que já existem antes de autorizar outro lote.

### Conferir um lote interrompido no S3

Se **Enviar novos** parar, monte a mesma conexão e abra **Recuperação → Lotes do S3…**. A revisão também funciona em modo somente leitura. Selecione a data e clique em **Revisar** para ver os caminhos previstos e quais têm recibo local. Nenhuma consulta ao S3 começa nessa etapa.

**Consultar o S3** confere os nomes antes e depois de reler o conteúdo. A estimativa considera os dados dos arquivos. O serviço também pode cobrar pelas consultas. A pasta do Mac pode estar desconectada. A referência é o conteúdo aprovado antes do envio.

| Resultado | Como interpretar |
| --- | --- |
| Confirmados | O Mac registrou a confirmação e os dados conferem. |
| Sem recibo | O conteúdo confere, mas o registro não prova quem o enviou. |
| Ausentes | O caminho faltava nas duas listagens. |
| Diferentes | O conteúdo ou tipo atual difere do aprovado. |

A revisão preserva o servidor. Para enviar o que falta, faça uma nova simulação. O registro guarda caminhos, tamanhos, resumos de conteúdo e confirmações no Mac. Ele não contém uma cópia dos arquivos. Conserve a origem. Consulte as [instruções de recuperação](docs/RECOVERY.md#conferir-um-lote-enviado-do-mac-ao-s3) para localizar ou descartar o registro.

Se você trocou o destino ou removeu a conexão, abra **Ajustes → Avançado → Dados locais → Registros neste Mac… → Envios S3**. Procure o código da pasta mostrado no aviso da edição ou remoção. Use **Ver registros → Mostrar no Finder**. A lista local funciona sem montar o volume e pode reunir vários destinos usados pelo mesmo perfil. Os recibos só podem ser consultados na conexão com o destino original.

### Ordenar cópias na fila

Na revisão dos itens novos para o Mac, escolha **Pôr na fila** para deixar uma cópia preparada. O número no botão **Transferências** indica quantas aguardam. A fila pode reunir destinos diferentes. Duas tarefas que usariam a mesma pasta ou pastas contidas uma na outra precisam ser feitas em rodadas separadas, com nova revisão.

- Use as setas para trocar a ordem e o × para retirar uma tarefa. Filtre por nome do volume ou caminho. Limpe o filtro para ordenar ou iniciar.
- **Iniciar fila** executa uma tarefa de cada vez na ordem escolhida, incluindo todas as páginas. Itens adicionados depois aguardam um novo início.
- **Pausar fila** deixa a cópia atual terminar. Para interrompê-la, use os controles da transferência em andamento.
- Se o volume estiver ocupado, a tarefa fica na fila. Se uma cópia falhar ou for cancelada, a fila para. Confira o que já foi salvo e revise essa cópia de novo.

A fila não faz consultas periódicas nem grava aprovações no disco. A troca de sessão ou a ejeção de um volume retira suas tarefas. Sair do Mountly limpa a fila. Até 32 tarefas podem aguardar ou estar em execução, com um limite conjunto de 8 MiB para seleções e comprovantes.

## Atalhos do macOS

Depois de instalar o app, procure **Mountly** nos Atalhos e escolha um volume salvo pelo nome. O identificador interno acompanha renomeações do perfil. Uma conexão removida precisa ser selecionada novamente.

- **Montar volume do Mountly** respeita as regras de rede. Se o disco precisar de autorização para baixar originais, faça a primeira montagem pelo menu.
- **Consultar estado do volume do Mountly** devolve texto com o estado atual.
- **Salvar arquivo do Mountly em Downloads** recebe um caminho relativo como `Fotos/praia.jpg` em um volume montado de leitura ou rede. Salva com o nome do arquivo, verifica o conteúdo e devolve o caminho local. Um nome já ocupado interrompe a operação.
- **Ejetar volume do Mountly** recusa volumes ocupados ou com edições aguardando revisão. Em discos editáveis, também confere os metadados locais em segundo plano. Essa etapa pode demorar em discos grandes. Se a sessão mudar ou surgir uma pendência durante a conferência, revise o volume antes de tentar de novo. A ejeção nunca é forçada.

## Salvar em dois destinos

Em **Arquivos**, escolha **Salvar em dois destinos…** no menu de um arquivo S3 ou WebDAV com versão forte. Selecione dois nomes locais livres. A atividade mostra progresso, pausa e cancelamento separados. Cada destino tem seu próprio ponto de retomada, verificação de conteúdo e publicação sem substituição.

Em cópias verificadas de pelo menos 8 MiB, o Mountly mostra o progresso desde o primeiro bloco. Em transferências rápidas com memória disponível, os blocos podem crescer de 128 para 256 KiB. Com pressão de memória ou queda de velocidade, voltam ao tamanho inicial.

Em duas cópias novas, uma única leitura pode abastecer ambas. Se um destino atrasar demais, ele pode sair dessa leitura compartilhada. No S3, o Mountly retoma a partir do intervalo em falta usando a mesma versão. No WebDAV, volta a conferir os bytes já recebidos. Um ponto de retomada anterior, pressão de memória, economia de bateria ou um limite baixo podem exigir leituras separadas ou execução sequencial. Cada publicação é independente. Confira o resultado de cada destino.

No diagnóstico do volume, `paired_read_fallbacks` conta quantas vezes um destino atrasado precisou continuar fora da leitura compartilhada. O contador é mantido em memória durante a montagem. O resultado da cópia aparece na atividade de cada destino.

### Retomar um arquivo ou escolher outro nome

Em **Transferências → Salvar cópia offline…**, escolha o mesmo arquivo S3 ou WebDAV e o mesmo destino local. Se houver uma tentativa compatível, o Mountly mostra quanto ficou registrado. A consulta lê só o registro local e os atributos dos arquivos. A confirmação da versão no servidor vem depois da escolha.

<img src="docs/images/resume-offer.png" width="400" alt="Retomar a cópia de Video.mov com 67,1 MB registrados e 1 MB adicional ainda sem confirmação">

- **Retomar** confere o trecho registrado. Os bytes recebidos além desse ponto ainda não estão confirmados e podem ser baixados novamente.
- **Outro nome…** abre o painel de salvamento com uma sugestão. Escolha um nome livre para copiar a versão atual desde o início e preservar a tentativa anterior.
- **Cancelar** ou fechar a janela mantém tudo como estava.

Se outra transferência estiver usando a pasta parcial ou se o registro for incompatível, só ficam disponíveis **Outro nome…** e **Cancelar**. Se a cópia mudar enquanto você decide, o Mountly interrompe a operação. Escolha o destino de novo para conferir a situação atual.

Para pastas e seleções, veja [Salvar uma pasta offline](#salvar-uma-pasta-offline). O Finder controla o destino de ⌘C e ⌘V. Listas offline e versões anteriores têm fluxos próprios.

### Conferir o trecho salvo no Mac

Na retomada de um arquivo, **Conferindo os dados no Mac** mostra a leitura local do trecho registrado. A barra indica quantos bytes já foram conferidos nessa etapa. Esse trabalho não aumenta a velocidade nem o total de bytes baixados. Use o botão de pausa para interromper a leitura entre blocos. Ao continuar, o Mountly confere a versão no servidor antes de aproveitar o que leu.

<img src="docs/images/resume-local.png" width="330" alt="Barra de leitura local com 19,33 GB de 51,54 GB e botões de pausa e cancelamento">

### Conferência antes de salvar

Ao terminar uma cópia verificada, o Mountly lê o arquivo temporário para comparar o conteúdo com os bytes recebidos. Em arquivos com mais de 1 MiB, **Conferindo os dados no Mac** também indica o progresso dessa leitura final. Em cópias rápidas, a etapa pode terminar antes de aparecer no painel.

Uma pausa durante a conferência final invalida o resultado. Ao continuar, o Mountly confere o arquivo inteiro novamente antes de salvá-lo no nome escolhido. Em um servidor com versão forte, essa leitura local não exige baixar todo o conteúdo outra vez. Em conexões sem identificador forte, a conferência independente pode precisar de outra leitura do servidor.

### Retomar uma cópia WebDAV

Para continuar uma cópia interrompida em **Salvar cópia offline…**, escolha a mesma pasta e o mesmo nome. O servidor precisa fornecer um identificador forte da versão. O Mountly preserva um ponto de retomada local quando a operação permite.

A partir da compilação 150, o Mountly lê novamente o começo do arquivo WebDAV no servidor. Compara essa parte com os dados salvos antes de acrescentar o restante. Isso também vale para pausas e para cópias que já tinham chegado ao último byte antes de fechar o app. O contador de bytes salvos permanece no mesmo valor durante a conferência.

Se a pausa ocorrer depois de receber o último byte, a partir da compilação 195 o Mountly confere o arquivo inteiro no servidor antes de mostrar o resultado final. Isso evita publicar uma versão desatualizada se o servidor reutilizar o mesmo ETag. Essa conferência pode transferir o arquivo de novo. Em **Salvar em dois destinos…**, a pausa de uma cópia não impede a outra de terminar.

A partir da compilação 154, o painel mostra **Conferindo a parte salva** e o percentual já comparado. No exemplo abaixo, o Mac já tem 524 KB de um arquivo de 2,1 MB. O Mountly conferiu 33% desses 524 KB. A segunda cópia aguarda outra leitura liberar a conexão. Você pode pausar ou cancelar a cópia durante a espera.

<img src="docs/images/copy-resume-progress.png" width="330" alt="Cópia de Report.pdf conferindo a parte salva e Photos.zip aguardando o canal de leitura">

Se a parte salva não conferir, o Mountly interrompe a operação e preserva o ponto de retomada. Confira a origem e escolha um nome novo para salvar a outra versão. O S3 mantém a retomada a partir do primeiro byte que falta.

### Interromper uma transferência em andamento

A partir da compilação 156, uma cópia gerenciada que usa o canal de transferência aceita **Pausar** ou **Cancelar cópia** mesmo quando o servidor demora para enviar o primeiro bloco. Se dois destinos compartilham uma leitura, o outro continua recebendo os dados. Quando todos saem, o Mountly libera a conexão. Uma pausa curta também exige que a cópia volte pelas verificações de retomada.

A partir da compilação 158, os mesmos controles interrompem a leitura inicial de um arquivo pequeno, inclusive em SFTP, FTP e FTPS. O Finder pode continuar usando um trecho solicitado em comum.

A partir da compilação 159, se a origem não tiver um identificador de versão forte, o Mountly também pode interromper a leitura de conferência de arquivos e pastas nos protocolos diretos. Ao continuar, o Mountly confere o arquivo desde o início. A cópia de uma pasta repete a verificação antes de publicar o resultado. Na preparação para uso offline, o Mountly repete apenas o lote em curso. Esses passos podem gerar tráfego adicional.

Aguarde a confirmação no painel antes de ejetar o volume. Uma consulta de metadados, uma conferência local ou uma gravação em curso pode levar mais tempo. Depois de alterar o servidor, o Mountly precisa confirmar o resultado da gravação. Para cancelar um arraste ou uma colagem, use a janela de transferência do Finder.

## Ações do Mountly no Finder

Selecione até 256 arquivos ou pastas da mesma pasta do volume e abra **Serviços → Ações do Mountly…** no Finder. Em inglês, procure **Services → Mountly Actions…**. Para uma seleção múltipla, escolha um nome novo para a pasta de destino. Para retomar, repita a seleção e use o mesmo destino. O Mountly verifica os arquivos antes de mostrar a pasta. No disco de edição, a seleção múltipla prepara os originais para uso offline. Em volumes de leitura e na ponte de rede você pode salvar uma cópia local independente. No disco de edição, prepare os originais do índice para uso offline. Ao selecionar um único arquivo, consulte os metadados remotos atuais. Essa consulta não compara o conteúdo da edição. Um arquivo S3 fora do disco de edição também oferece o link temporário com a AWS CLI disponível. A montagem nativa SMB/NFS fica fora desse serviço.

| Operação | Garantia verificável pelo Mountly |
|---|---|
| ⌘C e ⌘V pelo Finder | Acesso aos dados pedidos pelo macOS. O destino e a conclusão da cópia ficam sob controle do Finder. |
| Salvar cópia offline | O Mountly confere os bytes do temporário antes de publicar em um nome novo. A retomada de arquivos exige ETag forte em S3 ou WebDAV. |
| Preparar para uso offline | Os originais passam a integrar o disco de edição. Eles não constituem uma cópia independente das edições. |

O Finder pode antecipar leituras durante a seleção, especialmente no modo de rede. O tráfego de uma leitura não prova que a cópia terminou. Para S3 e WebDAV com ETag forte e cache no SSD, o Mountly também reaproveita trechos já verificados quando os pedidos têm tamanhos diferentes. O índice em memória guarda até 64 intervalos do objeto recente, sem guardar outra cópia dos dados.

Durante uma cópia pelo volume de rede, o macOS pode pedir novamente o fim do arquivo. Com uma versão forte e os mesmos metadados, o Mountly pode [atender a última releitura pelo temporário já verificado](docs/STATUS.md#compilação-161). Uma movimentação protegida no WebDAV ainda exige a leitura independente do servidor antes de levar a origem à lixeira.

No volume de rede, a partir da compilação 136, o Mountly respeita as [condições de versão enviadas pelo cliente](https://www.rfc-editor.org/rfc/rfc9110.html#section-13). Se a versão exigida por `If-Match` mudou, a leitura é recusada. Quando o cliente nativo envia um intervalo com `If-Range` e a versão não confere, o Mountly recusa o pedido. Em outros clientes HTTP, ele pode responder com o arquivo inteiro. Essa proteção depende dos pedidos que o cliente faz e da informação que o servidor fornece. Para confirmar os bytes do destino, use **Salvar cópia offline**.

O registro do [serviço do macOS](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/providing.html) acompanha o aplicativo. A disponibilidade no menu depende do registro pelo sistema. As ações equivalentes continuam no painel do Mountly.

### Abertura no volume de rede

A partir da compilação 149, o Mountly confere o trecho solicitado pelo cliente WebDAV do Mac antes de confirmar a leitura. Se a conexão cair e os dados não puderem ser recuperados, a abertura pode falhar. Antes dessa mudança, o macOS podia apresentar o começo de um arquivo como se fosse o arquivo inteiro.

- **Tempo de abertura.** O macOS pode pedir o arquivo inteiro, inclusive para uma prévia. Nesse caso, a abertura espera o download. As consultas às pastas continuam em uma fila separada.
- **Espaço.** Até 256 KiB ficam em memória. Para pedidos maiores, o Mountly grava em um temporário local sem nome, relê e compara o conteúdo. Reserva espaço também para uma possível cópia do sistema. Considere até duas vezes o trecho solicitado, além do espaço para o destino. A última leitura que usa o temporário libera o espaço dele.
- **Cópias importantes.** Use **Salvar cópia offline…** para que o Mountly confira também o conteúdo local antes de publicar. A ponte desconhece o resultado da gravação no destino escolhido pelo Finder.

O macOS pode consultar os metadados `._.` da raiz com o volume em repouso. Se esse nome estava ausente, o Mountly responde a essas consultas locais sem reabrir a conexão. Se outro cliente criar o arquivo, a próxima listagem da raiz no servidor volta a identificá-lo. Use a atualização do volume para descartar a informação antes disso.

O disco local, as montagens SMB e NFS do sistema e as cópias gerenciadas usam caminhos próprios. A preparação temporária desta seção vale apenas para o cliente WebDAV do macOS.

### Arrastar arquivos entre volumes

Para ter uma cópia local conferida pelo Mountly, escolha **Salvar cópia offline…** no menu do volume. Selecione a origem e um nome livre no destino. Antes de publicar, o Mountly relê o temporário e confere o conteúdo.

No arraste comum entre volumes, o Finder costuma copiar. A tecla ⌥ solicita uma cópia e ⌘ solicita um movimento. Consulte os [atalhos do Finder](https://support.apple.com/pt-br/102650). O resultado depende das permissões da origem.

| No [ensaio do Finder](docs/STATUS.md#compilação-146) | Resultado observado |
|---|---|
| Arraste, ⌥ ou ⌘ a partir de um disco S3 de leitura | O Finder criou uma cópia. O original permaneceu no volume nos três casos. |
| ⌘ em um WebDAV com escrita e proteção de exclusão | O Finder criou uma cópia e pediu a remoção. O servidor manteve o conteúdo com um nome de recuperação na mesma pasta. |
| Cancelamento ou espaço insuficiente | O arquivo temporário desapareceu no fim. O nome pode surgir no destino antes do primeiro byte. |

Apenas o Finder conhece o destino do arraste e da colagem. Antes de remover um original, abra e confira o arquivo que chegou ao destino. Uma prévia, uma barra de leitura concluída ou um arquivo com o tamanho esperado não atestam o conteúdo.

### Estado dos arquivos no Finder

**Serviços → Ações do Mountly…** mostra o estado local antes de oferecer as ações. Com vários itens, o painel agrupa as contagens. Durante uma transferência ou em uma seleção com itens novos fora do índice de edição, o painel limita-se à consulta. Validar a seleção pode exigir metadados do volume. O cálculo dos indicadores usa somente dados locais.

Para também ver os ícones quando o macOS permitir, abra **Configurações → Geral → Indicadores no Finder → Gerenciar…**. O sistema controla a ativação da [extensão Finder Sync](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/Finder.html). O menu de Serviços funciona independentemente dela.

| Estado em ordem de prioridade | Significado |
| --- | --- |
| Conflito com o servidor | A comparação ou o registro de envio detectou versões incompatíveis. Confira a revisão antes de publicar. |
| Leitura interrompida | A última falha de leitura registrada no volume corresponde a esse caminho. Uma falha ao retomar atributos reconhecidos também pode marcar o documento. Clique no aviso da conexão para conferir. |
| Transferência em andamento | Há uma cópia ou envio gerenciado pelo Mountly para esse caminho. Uma leitura do Finder por si só não confirma uma cópia. |
| Alteração local para revisar | Existe um rascunho, uma diferença para enviar ou um envio aguardando confirmação. |
| Original salvo neste Mac | O disco de edição tem o original local. A leitura verifica a integridade dos blocos. Uma edição posterior pode ainda não ter chegado ao servidor. |

Sem indicador, o estado é desconhecido. O ícone não confirma que um arquivo está sincronizado. Uma leitura em cache pode ser descartada e não conta como preparo offline. A extensão acompanha até 256 pedidos recentes por volume em `~/Volumes`. Enquanto o app inicia ou reconecta, ela preserva os nomes solicitados em até quatro volumes e dá prioridade às janelas abertas. Ao reconectar, os ícones reaparecem quando o app confirma o estado atual. Páginas virtuais de diretórios de rede podem ficar sem ícones para evitar consultar o servidor.

## Salvar uma pasta offline

Em **Arquivos**, clique com o botão secundário na pasta e escolha **Salvar pasta offline…**. Escolha um nome livre em disco local. A cópia inclui subpastas e os arquivos presentes nas listagens do servidor. A pasta aparece no destino depois da verificação final. É uma cópia independente, sem sincronização ou escrita remota.

Você pode pausar ou cancelar pelo menu mesmo que o servidor ainda esteja listando a pasta. Se a listagem for interrompida, o Mountly volta à raiz da seleção e confere os caminhos de novo. Isso também vale para uma pausa rápida durante a conferência final.

Para retomar, repita a operação com o mesmo perfil, a mesma pasta de origem e o mesmo destino. Enquanto estiver incompleta, a cópia fica em uma pasta oculta `.Mountly-….batch` ao lado do destino. Preserve-a. Se a origem ou os dados conferidos mudarem, escolha outro nome para começar uma cópia independente. O Mountly verifica os arquivos salvos, relê confirmações incertas e transfere os pendentes. Quando a origem não oferece uma versão forte, a conferência exige outra leitura integral. Objetos de pelo menos 16 MiB com versão forte em S3 e WebDAV também aceitam retomada dentro do arquivo.

**WebDAV.** Um servidor pode devolver o mesmo identificador para bytes diferentes. A partir da compilação 194, o Mountly também relê os arquivos concluídos antes da interrupção ou da última pausa, mesmo com ETag forte. Essa conferência usa rede e pode demorar. Se houver divergência, a tentativa permanece na pasta oculta. Escolha outro nome para salvar a versão atual. A conferência não impede mudanças posteriores no servidor.

Durante a retomada, a barra **Conferindo os dados no Mac** acompanha a verificação de cada arquivo local com mais de 1 MiB. Você pode pausar ou cancelar entre blocos. Quando a pausa interrompe a leitura de um arquivo já salvo, o Mountly revisa a lista na origem antes de conferir esse arquivo de novo. O contador do lote só avança após a confirmação.

Se o destino tiver uma pasta parcial, a compilação 193 mostra os registros completos da transferência e avisa quando o último ficou incompleto. Esse número vem do registro local. O Mountly ainda precisa conferir quais arquivos podem ser reaproveitados. A consulta inicial funciona sem listar a origem ou abrir os arquivos de conteúdo.

<img src="docs/images/resume-folder.png" width="400" alt="Retomada de Project.2026 com 7.999 registros completos e o último incompleto">

- **Retomar** confere a lista, o registro e os arquivos. Se alguém tiver mudado a pasta durante a escolha, a transferência para antes de publicar.
- **Outro nome…** sugere um destino separado e preserva a tentativa anterior. **Cancelar** mantém a pasta parcial como está.
- Com a pasta parcial em uso ou o registro inválido, só é possível escolher outro nome ou cancelar.

A mesma janela aparece ao repetir **Salvar cópia offline…** para uma seleção do Finder. Repita a seleção original para que a lista corresponda ao registro.

Antes de mostrar a pasta no Finder, o Mountly confere os arquivos locais, revisa a origem e compara novamente a estrutura e os metadados locais. Se você pausar nessa etapa, a verificação recomeça ao retomar. Não edite os arquivos temporários durante a transferência.

A compilação 57 exige que a área temporária, as subpastas e o diário de progresso correspondam ao lote original. Se a pasta parcial veio de uma versão anterior ou foi movida ou substituída, o Mountly pode recusar a retomada. Nesse caso, deixe a pasta intacta e selecione outro nome de destino.

O limite é de 200 mil itens por lote. Nomes incompatíveis, colisões de grafia, falta de espaço ou um destino ocupado interrompem a operação. O servidor pode mudar durante a leitura. A conferência compara as listagens antes e depois da transferência, sem exigir que o servidor ofereça uma versão atômica da pasta inteira. A cópia preserva os bytes dos arquivos, sem garantia de preservar etiquetas do Finder, datas e atributos estendidos.

## Trabalhar sem internet

1. Com **Disco local com edição** montado, abra **Revisar e enviar…** e selecione **Uso offline**. Por padrão, a preparação inclui os originais de **todo o disco**. Para baixar parte do conteúdo, use **Escolher arquivos e pastas…**, marque os itens e clique em **Calcular espaço**. Você pode abrir o seletor enquanto o cálculo do disco inteiro está em andamento. Uma pasta inclui todas as subpastas. Marcar também um arquivo da pasta conta o arquivo uma única vez. A seleção usa os nomes do índice inicial. Se já moveu arquivos localmente, prepare o disco inteiro. Em conexões que exigem todos os originais na primeira montagem, o disco já estará pronto.
2. Clique em **Baixar para uso offline**. É possível pausar, continuar ou cancelar. Após um cancelamento ou uma interrupção, use o mesmo botão para baixar o que falta. Os lotes concluídos ficam no Mac. Um arquivo grande interrompido pode recomeçar do início.
3. Aguarde **Originais selecionados no Mac** para a seleção ou **Disponível offline** para o disco inteiro. Os demais arquivos ainda podem exigir rede. Alterar a seleção preserva os originais já baixados. O disco pode ser ejetado e remontado sem internet. O primeiro índice continua sendo a referência. Se um original necessário mudou no servidor antes da preparação, a cópia pode falhar. Preserve suas edições antes de recriar o disco.
4. Para localizar edições com tamanho e data preservados, clique em **Comparar conteúdo**. Essa revisão opcional lê os arquivos locais e pode demorar em discos grandes. Revise a seleção e reconecte-se para enviar. **Todos** seleciona a lista inteira, inclusive as substituições.

Com ETag forte, o download completo é opcional para editar e obrigatório para comparar o disco inteiro. Os originais não expiram com o cache de leitura, pois as edições podem depender deles. A limpeza do cache não libera esse espaço. A quantidade indicada é a soma dos tamanhos dos arquivos que faltam. O uso real depende da alocação em disco, das edições e dos arquivos temporários.

### Salvar e reabrir uma seleção offline

1. Em **Revisar e enviar… → Uso offline**, clique em **Escolher arquivos e pastas…**. Marque os itens e clique em **Calcular espaço**.
2. Em **Salvar ou abrir seleção…**, dê um nome à lista e clique em **Salvar**. Para preparar os arquivos no Mac, use **Baixar para uso offline** e aguarde a confirmação. Salvar a lista só guarda os caminhos escolhidos.
3. Para voltar ao projeto, abra **Seleções salvas…** ou **Salvar ou abrir seleção…** e clique em **Usar**. O Mountly confere os caminhos no índice original e recalcula o espaço. Para incluir ou retirar itens, clique em **Alterar** e salve com um nome novo.

<img src="docs/images/offline-lists.png" alt="Listas com o número de arquivos e pastas e os botões para usar ou remover" width="335"> <img src="docs/images/offline-saved.png" alt="Nome da seleção ativa e confirmação de que os originais estão no Mac" width="335">

As listas ficam no Mac, na pasta do disco de edição. Você pode reabri-las sem internet. Uma pasta representa os itens do índice inicial. Para conferir mudanças no servidor, use **Conferir versões no servidor…**. Se algum caminho ou tipo já não corresponder ao índice, o Mountly recusa a seleção inteira. Remover uma lista exige confirmação e preserva os originais baixados, os rascunhos e os arquivos remotos.

### Conferir os originais no Mac

Depois de preparar os arquivos para trabalhar sem internet, abra **Revisar e enviar… → Uso offline**. Abra uma seleção ou escolha **Todo o disco**. Quando o conteúdo estiver disponível, clique em **Conferir originais no Mac…**. Veja o número de arquivos com conteúdo e os bytes que serão lidos. Clique em **Conferir agora** para iniciar. Você pode cancelar ou sair do painel.

<img src="docs/images/offline-audit.png" alt="Escopo, arquivos e bytes que serão lidos antes da confirmação" width="335"> <img src="docs/images/offline-audit-issue.png" alt="Conferência sem confirmação de integridade e caminho afetado" width="335">

A estimativa rápida verifica presença e tamanho. A conferência opcional lê cada original não vazio, compara a soma guardada no Mac e verifica a tabela de blocos que o Finder usa para ler trechos de arquivos grandes. Não usa a rede e não altera os arquivos. O resultado vale para os dados lidos durante essa conferência. Para conferir rascunhos ou alterações no servidor, use [a comparação de edições](#conferir-a-edição-com-o-original) ou [a comparação com o servidor](#comparar-o-conteúdo-da-seleção-offline).

Se a conferência falhar, preserve a pasta de edição. Anote o caminho indicado e salve as edições importantes em outro local. Consulte o [guia de recuperação](docs/RECOVERY.md). O Mountly não baixa uma versão mais recente por cima de um original que o disco ainda pode usar.

### Salvar os originais em uma pasta

No disco de edição, abra **Revisar e enviar… → Uso offline**. Se quiser recuperar só parte do disco, escolha arquivos e pastas ou abra uma [seleção salva](#salvar-e-reabrir-uma-seleção-offline). Com os originais disponíveis, clique em **Salvar originais em pasta…**. Confira o escopo e o tamanho antes de escolher uma pasta nova em outro local do Mac.

<img src="docs/images/offline-original-folder.png" alt="Seleção Documentos do projeto com dois originais antes de escolher o destino" width="335">

A pasta recebe os nomes e o conteúdo do índice inicial, inclusive arquivos e pastas vazios. O Mountly verifica cada original, relê a cópia e publica a pasta inteira com um nome livre. Você pode recuperar a versão inicial mesmo que tenha editado, movido ou excluído o arquivo no Finder. A exportação funciona sem rede e deixa as edições no lugar. Guarde à parte os rascunhos, as etiquetas e os demais metadados do Mac que quiser preservar.

Para retomar, repita a seleção e escolha o mesmo nome no mesmo destino. O app confere os arquivos concluídos e compara o trecho já gravado do próximo arquivo com os blocos do original antes de continuar. Se a verificação falhar, preserve a pasta parcial e consulte o [guia de recuperação](docs/RECOVERY.md#recuperar-os-originais-de-uma-seleção).

### Conferir uma lista ao montar

A partir da compilação 170, abra uma [seleção salva](#salvar-e-reabrir-uma-seleção-offline) e marque **Conferir esta lista ao montar e reconectar**. A opção vem desligada. Marcar a caixa só guarda a preferência. Na próxima montagem do disco de edição ou ao clicar em **Reconectar**, o Mountly consulta os metadados dos diretórios necessários uma vez. Arquivos fora da seleção podem aparecer na mesma listagem e ficam fora da contagem.

<img src="docs/images/offline-check-saved.png" alt="Lista de dois documentos com a hora da conferência e duas diferenças nos metadados" width="335">

Na compilação 171, se a consulta encontrar diferenças ou versões incertas, clique em **Lista offline** no menu do Mountly para abrir a seleção exata. O atalho mostra os totais da última consulta. Abrir o menu ou clicar nesse atalho não faz outra consulta ao servidor. Se a lista foi substituída, volte a **Uso offline** e escolha a nova seleção.

<img src="docs/images/offline-menu.png" alt="Atalho Lista offline com duas diferenças sob a conexão S3" width="368">

Em **Uso offline**, veja a hora, as diferenças e os casos em que o servidor não permite confirmar a versão. Metadados iguais não garantem conteúdo igual. Para examinar os arquivos, use **Abrir lista** e **Conferir versões no servidor…**. Cada revisão manual busca dados atuais. Por padrão, a consulta automática só lê metadados e não volta a consultar enquanto o disco estiver parado.

- Você pode acompanhar uma lista por disco. Para trocar, desative a conferência da lista anterior. Se já usa a comparação automática do disco inteiro, desative-a em **Servidor** antes de escolher a lista.
- O Mountly ignora a consulta se a rede estiver restrita ou indisponível, no modo de pouca energia, com leitura paralela desativada, limite de banda, pressão de memória ou sem conexão auxiliar livre. Uma transferência ou revisão manual tem prioridade.
- Apagar a lista no painel desativa a opção. Se a lista desaparecer ou mudar fora do aplicativo, a conferência fica incompleta. Recriar uma lista com o mesmo nome exige uma nova escolha.

### Baixar os originais que faltam ao conectar

Para levar um projeto no Mac, abra uma seleção salva no disco de edição S3 ou WebDAV. Em **Revisar e enviar… → Uso offline**, marque **Conferir esta lista ao montar e reconectar** e depois **Baixar também os originais que faltam**. A segunda opção vem desligada. A autorização vale apenas para essa lista. Para começar agora, clique em **Reconectar**.

<img src="docs/images/offline-prepared.png" alt="Preparação automática de uma lista com um arquivo S3. A conferência encontrou zero diferenças e o Mountly guardou um original." width="335">

- O Mountly compara as versões da lista. Se houver alguma diferença ou versão incerta, pede revisão. Só baixa originais que faltam no Mac. Cada arquivo precisa de ETag forte e de uma única resposta que confirme a versão. Um servidor que reutiliza um ETag para conteúdo diferente pode impedir a identificação da mudança. A soma local protege os bytes recebidos.
- Cada conexão pode trazer até **128 arquivos e 64 MiB de conteúdo**. Listagens, cabeçalhos e outros custos do protocolo ficam fora dessa conta. O Mac precisa informar espaço suficiente para manter pelo menos 256 MiB livres após a cópia. Acima do limite, use a preparação manual ou escolha uma lista menor.
- A preparação usa uma conexão auxiliar e segue as [restrições da conferência](#conferir-uma-lista-ao-montar). Você pode cancelar no menu. Se a operação for interrompida, confira o painel antes de sair da rede. Nenhuma tarefa fica consultando o servidor para tentar novamente.
- Depois de baixar, o Mountly confere a lista local e consulta de novo as pastas dos arquivos recebidos. Guarda os originais verificados sem substituir arquivos existentes, rascunhos ou pendências. Uma interrupção na instalação pode deixar parte dos originais concluídos. Na próxima conexão, apenas os que ainda faltam entram na conta.
- **Nenhum original para baixar** indica que o índice já tem cópias locais do tamanho esperado. Para testar os bytes, use [Conferir originais no Mac…](#conferir-os-originais-no-mac). Para receber uma versão diferente da original, [salve as diferenças em uma pasta nova](#salvar-diferenças-em-uma-pasta).

### Receber versões alteradas em separado

Se você quer levar a versão do servidor para comparar com seu rascunho mais tarde, abra a lista salva em **Revisar e enviar… → Uso offline**. Marque **Conferir esta lista ao montar e reconectar** e **Receber versões alteradas em separado**. Se já estiver baixando os originais ausentes, desmarque essa opção antes. Escolha **Reconectar** para conferir agora. Os dois tipos de download são opcionais e a autorização vale só para a lista escolhida.

<img src="docs/images/incoming-setting.png" alt="Lista salva com recebimento ativado e duas versões recebidas para revisão" width="335">
<img src="docs/images/incoming-versions.png" alt="Versões de Planejamento e Relatório guardadas para salvar em uma nova pasta" width="368">

- O Mountly consulta o S3 ou WebDAV uma vez por montagem ou reconexão, em rede sem restrições. Só recebe alterações de arquivos já conhecidos com ETag forte. Uma inclusão, remoção, mudança de nome, versão incerta ou arquivo alterado para zero bytes pede revisão manual.
- Cabem até 128 arquivos, com até 32 MiB no total. O Mountly faz duas leituras condicionais por arquivo, até 64 MiB de conteúdo, além dos metadados e do tráfego do protocolo. Compara as somas SHA-256 e confere a lista de novo. Uma divergência interrompe o lote inteiro. Se o servidor não mudar o ETag e os demais metadados, a alteração pode passar despercebida.
- Para ver o lote, clique em **Versões recebidas** no menu. Também vale clicar com o botão direito na conexão e escolher **Versões recebidas…**, mesmo com o disco ejetado e sem rede. Use **Salvar lote em pasta…** e escolha um nome novo. Confira a cópia antes de escolher **Mover para o Lixo…**.
- O disco guarda um lote por vez. A troca de lista ou a desativação do recebimento preserva as versões já recebidas. Depois de movê-las para o Lixo, a próxima conexão poderá baixar as mesmas diferenças. Mover o disco de edição inteiro para o Lixo também leva o lote.

Abrir o arquivo pelo Finder continua mostrando a versão do disco de edição. Receber e salvar o lote não altera os originais, os rascunhos nem o servidor. As versões foram conferidas individualmente e podem vir de momentos diferentes.

### Conferir as versões da seleção offline

A partir da compilação 140, abra **Revisar e enviar… → Uso offline → Escolher arquivos e pastas…**. Marque os itens, clique em **Calcular espaço** e depois em **Conferir versões no servidor…**. A consulta usa os caminhos do índice original e considera o último envio confirmado de cada arquivo. Funciona mesmo quando você preparou só uma parte do disco.

- **Mesmo identificador** indica que o S3 ou WebDAV devolveu o mesmo ETag forte. Um servidor pode reutilizá-lo. Em FTP, FTPS e SFTP, tamanho e data iguais também deixam o conteúdo incerto.
- A lista mostra mudanças de nome, tipo, versão ou tamanho. Uma pasta nova ou ausente representa o ramo inteiro. Um item ausente na resposta não é uma ordem para apagá-lo no Mac.
- **Cancelar** interrompe a espera por metadados, inclusive com o servidor sem responder. Quando há recursos, a consulta usa uma conexão separada para manter a pasta disponível no Finder. Se a conexão for compartilhada, uma nova listagem pode ter que esperar até a consulta terminar ou ser cancelada.
- **Conferir novamente** faz uma nova consulta de metadados. Para receber uma atualização no disco de edição, prepare o disco inteiro e use [Servidor](#receber-alterações-do-servidor).

<img src="docs/images/offline-selection.png" alt="Seleção offline com a ação de conferir versões no servidor" width="335"> <img src="docs/images/offline-versions.png" alt="Dois arquivos com versão ou metadados diferentes no servidor" width="335">

### Comparar o conteúdo da seleção offline

A partir da compilação 153, clique em **Conferir conteúdo…** no resultado da consulta de versões. Confira a estimativa de tráfego e clique em **Comparar agora**. A opção aparece quando a seleção inclui arquivos não vazios de mesmo nome e tamanho nos dois lados. O restante do disco pode continuar online.

- A referência é o último envio confirmado ou o original guardado pelo Mountly. Você pode continuar editando um rascunho. A conferência não o abre, substitui nem envia.
- Para arquivos de mesmo tamanho, o Mountly compara os resumos SHA-256. Faz uma leitura de um objeto S3 com versão forte e duas nos outros casos, inclusive WebDAV. Metadados, falhas e novas tentativas podem acrescentar tráfego. Um original ainda ausente no Mac é sinalizado sem buscar o conteúdo.
- **Conteúdo diferente** indica diferença de tamanho ou de bytes. Duas respostas diferentes do servidor deixam o resultado incerto. Se a pasta mudar durante as leituras ou o plano passar da estimativa, refaça a consulta de versões.
- **Cancelar** encerra a comparação. O Mountly não a reinicia em segundo plano.

<img src="docs/images/offline-content-estimate.png" alt="Dois arquivos selecionados, com estimativa de 2,1 MB de tráfego antes da confirmação" width="335">

### Salvar a versão do servidor sem mexer no rascunho

A partir da compilação 157, em **Uso offline**, consulte as [versões da seleção](#conferir-as-versões-da-seleção-offline). Clique na seta de download ao lado do arquivo novo ou alterado. Confira o caminho e o tráfego estimado. Em **Escolher destino…**, use um nome livre numa pasta local fora dos volumes do Mountly. Acompanhe, pause ou cancele a cópia pelo menu.

- Quando o Mountly já comparou os bytes, a cópia precisa corresponder ao conteúdo conferido. Se apenas o nome, o tamanho ou a versão foram consultados, ele lê o arquivo duas vezes e compara os resultados. Uma mudança anterior à primeira leitura pode passar despercebida se o serviço repetir os mesmos metadados.
- Para um arquivo vazio, o Mountly confere a listagem. Para um arquivo sem versão confiável, clique em **Conferir conteúdo…** antes de escolher a cópia. Pastas, nomes ambíguos, itens ausentes e leituras instáveis ficam sem a ação de salvar.
- Se você pausar enquanto o Mountly confere a versão, ele faz uma nova consulta ao retomar. Você pode cancelar mesmo que o servidor ainda não tenha respondido.
- Se o arquivo mudar ou a conexão for refeita, repita a consulta. O destino só aparece após a verificação. Novas tentativas podem repetir leituras. O Mountly mantém o rascunho, a referência offline e o arquivo remoto como estavam. A cópia separada deixa uma eventual divergência aberta para você decidir.

<img src="docs/images/offline-server-copy.png" alt="Salvar a versão do servidor em um novo destino com estimativa do tráfego" width="335">

### Salvar diferenças em uma pasta

A partir da compilação 164, se a consulta encontrar pelo menos dois arquivos novos ou alterados que podem ser copiados, clique em **Salvar diferenças em uma pasta…**.

1. Confira os caminhos. A lista começa com todos os arquivos marcados, inclusive eventuais cópias de segurança criadas no servidor. Desmarque o que quiser deixar de fora ou clique em **Limpar** e marque só o que deseja salvar. A seleção vale para todas as páginas. O tamanho e a estimativa de tráfego acompanham as mudanças.
2. Para encontrar um arquivo ou uma pasta, use **Filtrar caminhos**. Por exemplo, `relatorio` encontra `Projeto/Relatório.txt`. A busca funciona no relatório já aberto e mantém a seleção. **Só estes** substitui a seleção pelos resultados de todas as páginas. **Marcar** e **Desmarcar** alteram somente os resultados do filtro.
3. Se ainda houver arquivos marcados fora do filtro, clique em **Revisar marcados…** para conferir tudo que vai salvar. Desative **Só marcados** para voltar a ver os demais arquivos. Confira o total e a estimativa de tráfego.
4. Clique em **Escolher destino…** e informe um nome livre fora dos volumes do Mountly. Cada arquivo conserva o caminho a partir da raiz da conexão. Por exemplo, `Projeto/Notas.txt` será salvo em `Pasta nova/Projeto/Notas.txt`.
5. Acompanhe a cópia no menu. A pasta só aparece depois que o Mountly termina de conferir os arquivos e os caminhos. A seleção offline, os rascunhos e o servidor permanecem intactos.

Se a cópia for interrompida, refaça a consulta da mesma forma, marque os mesmos arquivos e escolha o mesmo destino. O Mountly pode aproveitar os arquivos completos que ainda passarem na conferência. Um arquivo incompleto começa do início. A retomada pode ler os dados outra vez. Se a versão ou o conteúdo da cópia parcial mudou, preserve a pasta parcial e use outro nome.

Uma pasta nova no servidor pode aparecer no relatório sem que os arquivos dentro dela tenham sido consultados. A cópia inclui apenas os caminhos de arquivos mostrados na seleção. Nenhum diretório é baixado recursivamente por esse botão.

<img src="docs/images/offline-batch.png" alt="Seleção de diferenças com caminho, tamanho e tráfego estimado" width="335"> <img src="docs/images/offline-batch-filter.png" alt="Busca por relatorio com um arquivo marcado fora do filtro e o botão Revisar marcados" width="335">

## Usar como disco local de leitura

Em uma conexão de **somente leitura**, marque **Montar como disco local** no editor. Para experimentar uma vez, use o clique secundário em uma conexão desmontada e escolha **Montar como disco local (somente leitura)**. Essa ação preserva as preferências do perfil. A demonstração criada pelo botão de primeiro acesso já usa o modo local.

| Modo | Como o Mac identifica | Quando usar |
|---|---|---|
| Disco local | Disco local ejetável de leitura, exFAT ou HFSX | Abrir arquivos em apps que verificam se o volume é local. A pasta é indexada durante a montagem. |
| Disco local com edição | Disco local gravável, exFAT ou HFSX | Editar no Finder e selecionar o que será publicado. |
| Volume de rede | Compartilhamento de rede | Navegar sem indexação recursiva, acompanhar alterações externas ou ativar a escrita experimental. |

O modo local atende SFTP, FTP, FTPS, S3, WebDAV e remotos do rclone. Usa os recursos de imagem de disco incluídos no macOS, sem instalar drivers, alterar a segurança do Mac ou exigir conta de desenvolvedor. Os perfis anteriores continuam com a configuração original. SMB e NFS usam o cliente nativo de rede.

No disco de leitura, o ícone ⓘ abre **Remontar**. Feche os arquivos em uso antes de remontar para atualizar o índice. A lista de nomes e os tamanhos permanecem fixos enquanto o disco está montado. O conteúdo vem do servidor durante as leituras, portanto o acesso depende da conexão. O Mountly recusa alterações detectadas na versão ou nos metadados. Evite arquivos que mudam durante o uso, especialmente em protocolos sem uma versão forte.

Os discos novos mostram os itens diretamente na raiz. Você pode colar arquivos e pastas ali com **⌘V** se a edição estiver ativa. Nos discos antigos que já exibiam uma pasta virtual **Arquivos**, abra essa pasta para colar. O Mountly preserva o caminho original e as alterações salvas ao reabrir ou ampliar o disco.

Todo disco novo com edição usa HFSX, mesmo quando começa vazio. Nos discos de leitura, o Mountly escolhe HFSX quando os nomes de uma pasta exigem mais de 48 KiB de registros de diretório em exFAT. O HFSX diferencia maiúsculas e minúsculas. [Veja os ensaios de leitura e edição simultâneas](docs/BUILD.md#edição-em-pastas-grandes). O conteúdo dos discos de leitura vem sob demanda e uma cópia fora do volume pode ser editada.

Discos com edições anteriores continuam no formato original. Em pastas exFAT muito grandes, [uma listagem simultânea pode repetir ou omitir nomes](docs/STATUS.md#compilação-290). Confira a lista e o conteúdo antes de apagar originais ou usar uma cópia do Finder como único backup.

O índice pode usar páginas temporárias em disco para reduzir o consumo de memória. O modo `rclone crypt` mantém os nomes descriptografados em memória no Mountly. Para coleções grandes, delimite a pasta ou o prefixo. No modo padrão os limites são 150 mil itens por pasta S3, 200 mil entradas no disco, 4.096 pastas incluindo a raiz, 48 MiB de registros de diretório e 16 TiB de conteúdo. Nomes incompatíveis com exFAT ou que diferem só por maiúsculas podem impedir a montagem. O rótulo exFAT comporta 11 unidades UTF-16. O caminho em `~/Volumes` mantém o nome do perfil. A capacidade e o espaço livre exibidos são virtuais.

Em pastas de leitura com mais de 16.384 entradas, o Mountly confere os nomes visíveis no disco com o índice antes de sinalizar que a montagem terminou. Essa etapa pode aumentar o tempo de montagem. Ela lê apenas os nomes e os metadados. No modo de grupos, vale a quantidade de entradas em cada pasta visível.

Se a listagem vier incompleta, tente novamente após restabelecer a conexão. FTP, FTPS e SFTP precisam entregar cada registro do diretório com fim de linha. O S3 e o WebDAV precisam responder a uma consulta de pasta sem indicar que o corpo é parcial. Um servidor que omite arquivos inteiros e declara sucesso pode ser indistinguível de uma pasta menor. Para cópias importantes, use [**Salvar pasta offline…**](#salvar-uma-pasta-offline) e mantenha a origem até conferir a cópia.

### Catálogos grandes em SFTP, FTP, FTPS e WebDAV

Em uma conexão de **Somente leitura**, marque **Montar como disco local** e **Índice temporário para catálogos grandes**. A opção de agrupamento distribui as pastas acima de 16.384 nomes em grupos de até 4.096 arquivos ou subpastas. Só o Finder vê essa divisão. Ao copiar a pasta inteira pelo Finder, os grupos vão junto. Desative o agrupamento para manter os caminhos.

O Mountly aceita um milhão de itens ao todo, dentro dos mesmos limites de espaço e quantidade de pastas do [índice S3](#catálogos-grandes-no-s3). A resposta de uma pasta deve caber em 512 MiB. As listagens passam por arquivos temporários locais. A montagem e a revisão de uma pasta usam espaço adicional para a resposta e a conferência dos nomes. O índice desaparece ao encerrar o volume.

A busca por nome funciona sem rede. Quando a listagem expira em uma pasta com mais de 4.096 itens, o Mountly tenta conferir apenas o arquivo aberto. Isso não renova os demais itens da pasta. Se o servidor não oferecer esse recurso ou o nome exigir uma consulta completa, o Mountly volta a listar a pasta. Uma resposta incompatível com o arquivo esperado interrompe a leitura.

FTP e SFTP não garantem uma versão exclusiva do arquivo. Uma troca que preserve tamanho e data pode ser invisível. No WebDAV o Mountly também confere o ETag quando disponível. Para arquivos importantes, guarde o original e confira a cópia antes de substituir algo.

### Catálogos grandes no S3

Em uma conexão S3, ative **Somente leitura**, **Montar como disco local** e **Índice temporário para catálogos grandes**. A montagem mostra a contagem de itens no menu e pode ser cancelada. O Mountly percorre o prefixo inteiro antes de montar. Isso pode levar minutos e gerar cobranças de listagem. Não precisa baixar o conteúdo dos objetos para listar os nomes.

- **No Finder**, pastas com mais de 16.384 itens aparecem divididas em grupos de até 4.096 itens. Os grupos existem apenas no Mac. A busca do Mountly e os favoritos usam o caminho original do S3. Cada grupo pode mudar ao remontar se houver inclusões ou exclusões.
- **Para manter os caminhos**, desative **Agrupar pastas acima de 16.384 itens**. Isso pode aumentar o tempo para abrir arquivos. O Finder mantém os grupos ao copiar a pasta inteira com o agrupamento ativo. Copiar um arquivo individual entrega o arquivo com seu nome original.
- **No Mac**, os dados do índice temporário ficam em páginas verificadas em disco. O app reserva no mínimo 1 GiB de espaço livre e respeita a reserva maior configurada para o cache. O índice admite até 1 GiB e a conferência dos nomes de uma pasta usa até 512 MiB temporários adicionais. O espaço é liberado ao encerrar a sessão. A busca no índice não consulta o servidor.
- **O limite é de um milhão de entradas** no total. O volume admite até 4.096 pastas reais incluindo a raiz, 40 mil páginas de listagem, 240 MiB de registros por pasta, 256 MiB no conjunto e 16 TiB de conteúdo. Cada arquivo precisa de um ETag forte. Uma resposta incompleta, uma versão ausente ou dois nomes incompatíveis com o mesmo volume interrompem a montagem sem publicar um índice parcial.

A lista reflete as respostas recebidas durante a montagem. O S3 pode mudar entre páginas. Para ler, o app usa a chave original e condiciona os pedidos à versão indexada. Nesse modo as leituras do volume usam o cache de memória e dispensam o cache persistente de conteúdo. Remonte para atualizar os nomes e as versões. Os limites da [cópia de pastas](#salvar-uma-pasta-offline) continuam valendo.

## Conexões

| Protocolo | Como configurar | Limites da prévia |
|---|---|---|
| SFTP | Porta 22, usuário, senha ou chave privada. [Confira a identidade SSH](#conferir-a-identidade-ssh) no arquivo `known_hosts`. | Listagens Unix em UTF-8. Links simbólicos não aparecem. Ao substituir um arquivo não vazio, guarda um backup no servidor. |
| S3 | Região, bucket, chave de acesso, segredo e token de sessão opcional. Para AWS deixe o endpoint vazio. Para serviços compatíveis use o host da API e a região do provedor. | Acesso HTTPS por caminho, listagem paginada por prefixo, leituras parciais, escrita condicional e multipart. Não move diretórios. Compatibilidade com cada serviço comercial ainda requer validação. |
| WebDAV | HTTPS, porta 443 por padrão, usuário e pasta remota. [Teste a pasta sem listar os arquivos](#testar-uma-pasta-webdav). | Requer Depth 1 e intervalos HTTP para navegar e ler. A escrita usa um temporário, ETag, MOVE condicional e `Overwrite: F`. Sem essas operações, o envio pode ficar pendente. |
| FTPS explícito | Porta 21 por padrão. O cliente solicita TLS antes do login. | Certificado válido obrigatório. Escrita opcional via envio temporário e renomeação. |
| FTPS implícito | Porta 990 por padrão. O TLS começa assim que a conexão é aberta. | Certificado válido obrigatório. A proteção de dados e os limites da renomeação são os mesmos do FTPS explícito. |
| FTP | Porta 21, habilitação explícita de tráfego sem criptografia. | Escrita opcional. Credenciais e dados trafegam em claro. Prefira FTPS ou SFTP. |
| SMB | Servidor e nome do compartilhamento. Porta padrão 445. | O macOS cuida da autenticação. Para um compartilhamento público, **Conectar como convidado** pede uma sessão separada sem solicitar uma conta. |
| NFS | Servidor e caminho exportado, inclusive `/` quando o servidor exporta a raiz. Porta padrão 2049. | Em NFSv3 por TCP, preencha **Porta de montagem (v3)** apenas se precisar indicar a porta do `mountd`. Pode ser diferente da porta NFS. Sem esse campo, o macOS escolhe o serviço de montagem. |
| rclone crypt | Informe o nome do [remoto crypt](#volumes-rclone-crypt) já configurado. | Disco local somente leitura. Exibe dados descriptografados no Finder. |
| Google Drive e OneDrive | Com o rclone incluído ou instalado, clique em **Escolher…**, digite o remoto sem dois-pontos ou use o [login experimental](#entrar-pelo-navegador). | Montagem em leitura. O rclone termina depois de cada consulta e precisa funcionar sem interação no terminal. Com o login pelo navegador, uma autorização separada permite [criar uma cópia em Meu Drive](#enviar-uma-cópia-ao-google-drive) ou [enviar e conferir um arquivo na pasta do aplicativo no OneDrive](#enviar-uma-cópia-ao-onedrive). |
| Dropbox | [Entrar diretamente com uma App key](#entrar-no-dropbox) ou escolher um remoto do rclone. | Volume em leitura. O acesso direto fixa a revisão e oferece [envio de uma cópia nova](#enviar-uma-cópia-ao-dropbox) com autorização separada. |
| Demonstração | Dispensa rede e conta. | Texto, PDF e arquivo virtual de 100 GiB. Evite copiar o arquivo inteiro para o disco. |

### Testar uma pasta WebDAV

Preencha o servidor e a pasta remota. **Testar conexão** consulta só a pasta indicada, mesmo em uma conexão com escrita. O pedido usa [PROPFIND com profundidade zero](https://www.rfc-editor.org/rfc/rfc4918.html#section-9.1) e solicita apenas o [tipo do recurso](https://www.rfc-editor.org/rfc/rfc4918.html#section-15.9). O Mountly confirma a pasta se o servidor identificar esse caminho como uma coleção em uma resposta de até 64 KiB.

A confirmação não testa permissão para listar, baixar ou gravar. Clique no ícone de pasta, **Explorar sem montar**, para ver os itens. Essa operação consulta o conteúdo separadamente. Se o servidor ignorar a profundidade, responder com outro caminho ou devolver mais de um resultado, o teste falha. Confira o endereço e o caminho antes de salvar.

Ao listar a pasta, o Mountly pede apenas tipo, tamanho, data de alteração e ETag. Se o servidor negar o ETag, ainda é possível consultar o arquivo. Substituir o conteúdo exige um identificador de versão válido. Se o servidor der respostas contraditórias sobre a mesma propriedade, o Mountly descarta a listagem.

### Conferir a identidade SSH

Em **Nova conexão → SFTP**, preencha o servidor e a porta. Abra **Como conferir a identidade SSH** para ver o arquivo de confiança e o nome a procurar nele. O padrão é `~/.ssh/known_hosts`. Para uma porta diferente de 22, a entrada segue o [formato do OpenSSH](https://man.openbsd.org/sshd.8#SSH_KNOWN_HOSTS_FILE_FORMAT), por exemplo `[files.example]:2222`.

1. Peça a impressão digital SHA-256 ao administrador por outro canal. Em **Testar conexão**, compare todos os caracteres com o valor exibido. Se o arquivo de confiança estiver ausente ou ilegível, selecione um arquivo verificado antes do teste.
2. **Chave desconhecida** significa que o arquivo não reconheceu o servidor nessa porta. **A chave SSH mudou** indica uma divergência. Nos dois casos o Mountly recusa o login. Confirme a identidade antes de usar um arquivo atualizado. O aplicativo [consulta o arquivo](https://curl.se/libcurl/c/CURLOPT_SSH_KNOWNHOSTS.html) e [recusa a conexão](https://curl.se/libcurl/c/CURLOPT_SSH_KEYFUNCTION.html) sem adicionar nem substituir entradas.
3. Para entrar com senha, deixe vazio o caminho da chave privada. Para uma chave protegida, selecione o arquivo e preencha a [frase de proteção](https://curl.se/libcurl/c/CURLOPT_KEYPASSWD.html). O Mountly limpa esse campo quando você troca a chave ou muda de forma de autenticação. Ele aceita o prefixo `~/` nos dois caminhos de arquivo.
4. Repita **Testar conexão**. Com a identidade conferida, o teste também verifica se a conta consegue listar a pasta remota. Se o login for recusado, confira o usuário, as permissões e o formato da chave.

<p><img src="docs/images/ssh-check.png" alt="Ajuda do editor SFTP com o arquivo de confiança e o nome para a porta 2222" width="321"></p>

### Configurar um serviço S3

A partir da compilação 128, em **Nova conexão → S3 → Configurar serviço S3…**, escolha o serviço e confira os dados no painel do provedor.

| Serviço | O que informar |
|---|---|
| [Amazon S3](https://docs.aws.amazon.com/general/latest/gr/s3.html) | A região do bucket, como `sa-east-1` para São Paulo. O campo de endpoint fica vazio e o Mountly usa o endereço regional. |
| [Cloudflare R2](https://developers.cloudflare.com/r2/api/s3/api/) | O ID da conta e a [jurisdição do bucket](https://developers.cloudflare.com/r2/reference/data-location/). A região é `auto`. |
| [Backblaze B2](https://www.backblaze.com/docs/cloud-storage-call-the-s3-compatible-api) | O código da região no endpoint do bucket, por exemplo `us-east-005`. |
| [Wasabi](https://docs.wasabi.com/docs/what-are-the-service-urls-for-wasabi-s-different-storage-regions) | A região do bucket, por exemplo `us-east-1`. |
| [MinIO ou S3 compatível](https://github.com/minio/minio/blob/master/README.md#quickstart) · compilação 135 | O nome DNS ou IPv4 do servidor, a porta da API e a [região da instalação](https://docs.min.io/aistor/reference/aistor-server/settings/site/). |

<img src="docs/images/s3-endpoint.png" alt="Prévia do endereço regional de um bucket em São Paulo" width="330"> <img src="docs/images/s3-minio.png" alt="Servidor MinIO com porta da API e região editáveis" width="330">

Para um MinIO no próprio Mac, por exemplo, preencha `127.0.0.1` e `9000` em campos separados. Confira se a porta é a da API S3 e se a região sugerida `us-east-1` corresponde à configuração do servidor. A porta do console web pode ser outra. O padrão é HTTPS. A opção de HTTP sem criptografia só aparece para `127.0.0.1` ou `localhost` e é desativada ao trocar de endereço ou porta.

**Aplicar** preenche o formulário sem consultar o serviço. Os modelos de nuvem usam HTTPS na porta 443. Ao alterar o servidor, a região, a porta, o protocolo ou o modo de autenticação, informe as credenciais novamente. O formulário volta para somente leitura e desativa a montagem automática. Confira o bucket e o prefixo, que permanecem no formulário. **Cancelar** na prévia preserva o rascunho. Apenas **Salvar** altera a conexão.

Use **Testar conexão** para conferir a leitura. O Mountly pede [uma página com no máximo uma entrada](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html) no prefixo escolhido. Uma resposta vazia pode indicar uma pasta vazia ou um prefixo incorreto. O teste não baixa os objetos, não verifica permissão de gravação e não monta o volume. A leitura exige suporte a `ListObjectsV2` e ao formato de URL com o bucket no caminho. As predefinições ajudam a preencher o endereço. A disponibilidade de versões, escrita condicional e demais operações depende do serviço.

Se há um disco de edição salvo ou envios pendentes do destino anterior, crie outra conexão para manter os dois destinos separados.

### Escolher um remoto do rclone

Na compilação 126 ou posterior, abra **Nova conexão**, selecione Google Drive, Dropbox, OneDrive ou rclone crypt e clique em **Escolher…**. O Mountly pede ao rclone os nomes configurados neste Mac e mostra os compatíveis com o provedor. Se houver mais de cinco opções, digite parte do nome para filtrar a lista ou passe para a próxima página.

<img src="docs/images/remotes.png" alt="Seletor de remotos do Google Drive com nomes de exemplo e filtro" width="305">

Clique no nome desejado, confira a pasta e use **Testar conexão** antes de salvar. Para desistir sem substituir o nome atual, pressione Esc. Também é possível digitar o nome diretamente. Abrir o formulário não consulta o rclone. A lista não faz login nem testa o acesso à nuvem. Se acabou de configurar um remoto no rclone, use a seta circular para atualizar a lista.

### Entrar pelo navegador

Na compilação 127 ou posterior, o primeiro acesso ao Google Drive e ao OneDrive pode ser feito pelo navegador. **Este recurso é experimental.** A validação com contas reais continua pendente. Use o rclone do pacote ou o instalado no Mac. Os testes locais usaram a versão 1.76.1.

1. Abra **Nova conexão**, dê um nome ao disco e escolha **Google Drive** ou **OneDrive**. Deixe em branco o nome do remoto.
2. Clique em **Entrar pelo navegador…** e depois em **Continuar no navegador**. Confira o pedido de leitura feito pelo rclone. A janela do Mountly permanece aberta. Se o navegador fechar, clique em **Cancelar**. A tentativa expira após três minutos.
3. Volte ao Mountly, confira o endereço da conta e clique em **Usar esta conta**. Para o OneDrive, confira se é a unidade principal pessoal ou corporativa. Para abrir uma biblioteca de documentos, siga as [instruções do SharePoint](#biblioteca-do-sharepoint).
4. Escolha a pasta, teste a conexão e clique em **Salvar**. A conexão continua somente para leitura. Para renovar o acesso, abra o editor e use **Entrar novamente…**. Para trocar de conta, crie outra conexão.

<img src="docs/images/cloud-confirmation.png" alt="Conferência de uma conta fictícia antes de voltar ao formulário" width="414">

Cada login usa uma configuração criptografada própria em `~/Library/Application Support/Mountly/Cloud.noindex`. O Mountly grava a chave dessa configuração nas Chaves do Mac ao salvar o perfil. Os modelos e os backups de preferências omitem a autorização. Em outro Mac, entre novamente. Criar uma conexão separada para uma subpasta também pede nova autorização da mesma conta. Assim, excluir um perfil não interrompe o outro.

Ao remover uma conexão ou confirmar um novo login, o Mountly descarta a configuração privada anterior. Se o rclone tiver renovado o arquivo desde a última sessão, o aplicativo confere em segundo plano a chave, a conexão e a identidade do arquivo. Se o rclone estiver ausente ou a conferência falhar, o arquivo criptografado pode permanecer no Mac.

Cancelar uma tentativa encerra a espera local. Para revogar permissões já concedidas ao rclone, use os ajustes da conta no provedor. O Mountly mantém os demais remotos do rclone separados deste fluxo.

### Entrar no Dropbox

Na compilação 143 ou posterior, o **Dropbox** oferece duas opções de leitura. Se você já configurou o rclone, continue usando **Escolher…**. Para o login direto experimental, você precisa de uma **App key** pública do Dropbox. O Mountly não inclui uma chave compartilhada. Não é necessário instalar o rclone nesse modo.

1. No [console de aplicativos](https://www.dropbox.com/developers/apps), crie um aplicativo com permissões por escopo. Escolha **App folder** se bastar uma pasta separada. Use **Full Dropbox** se precisar acessar os arquivos já existentes na conta. Veja os [tipos de acesso e o fluxo de autorização](https://docs.dropboxapi.com/dropbox-api/docs/oauth).
2. Habilite **Allow public clients** para usar PKCE. Em **Permissions**, habilite apenas `account_info.read`, `files.metadata.read` e `files.content.read`. Salve as alterações. O código aparece no próprio site do Dropbox e dispensa uma URL de retorno.
3. No Mountly, abra **Nova conexão → Dropbox → Entrar pelo navegador…**. Informe a **App key**. Nunca informe a **App secret**. Clique em **Continuar no navegador** e confira a conta e as permissões. Se o login de leitura pedir escrita, cancele.
4. Cole o código de uso único na janela do Mountly e clique em **Conferir conta**. Confirme o endereço, teste a pasta e salve. A autorização de renovação fica nas Chaves do Mac. O Mountly renova o acesso quando há uma solicitação e confere o identificador da conta. Depois de cancelar ou fechar a janela, inicie um novo login.

<img src="docs/images/dropbox-login.png" alt="Permissões e campo de App key para configurar o Dropbox" width="414">

A montagem lista arquivos que o Dropbox permite baixar. Documentos que exigem exportação em outro formato podem não aparecer. Cada trecho é pedido pela [revisão da listagem](https://github.com/dropbox/dropbox-api-spec/blob/main/files.stone#L1514-L1527). Se o Dropbox enviar um [hash de conteúdo](https://www.dropbox.com/developers/reference/content-hash), o Mountly também o calcula nas leituras integrais. Nas cópias gerenciadas pelo aplicativo, a conferência inclui os trechos recebidos antes e depois de uma pausa. Um resultado divergente impede a publicação do arquivo. Leituras parciais conferem intervalo, revisão e tamanho. Uma versão indisponível interrompe a leitura.

Para interromper o acesso no servidor, ejete o volume, abra o editor da conexão salva e entre em **Entrar novamente… → Revogar acesso no Dropbox…**. Confira a conta antes de confirmar. A [revogação](https://github.com/dropbox/dropbox-api-spec/blob/main/auth.stone#L84-L91) atinge os tokens vinculados àquela autorização. Se a resposta se perder ou se você já removeu a conexão localmente, confira os aplicativos conectados nos ajustes do Dropbox. Remover uma conexão do Mountly descarta a credencial local. Para voltar a usar uma autorização revogada, entre e salve novamente.

### Arrastar um arquivo para a nuvem

A partir da compilação 250, abra **Cópia no Dropbox…**, **Cópia no OneDrive…** ou **Cópia no Google Drive…** nos detalhes da conexão montada. Para revisar **um arquivo local**, copie-o no Finder com ⌘C e use ⌘V na janela do Mountly a partir da compilação 288. Você também pode arrastar o arquivo até a área tracejada ou clicar em **Escolher arquivo…**. A seleção só prepara a revisão. O original fica onde está. Confira a conta e o destino antes de autorizar e confirmar o envio.

Desde a compilação 294, você também pode arrastar um anexo de outro app. Se ele ainda estiver sendo baixado, aguarde ou clique em **Cancelar**. As três janelas recebem um arquivo por vez. Depois de conferir o nome e o tamanho, siga a autorização do serviço.

<img src="docs/images/cloud-drop.png" alt="Janela do Dropbox com área para arrastar ou colar um arquivo do Finder e atalho para as tentativas anteriores" width="425">

Selecione um documento já baixado no Mac, fora dos discos do Mountly e sem links. O limite é 1 GiB. O Dropbox também aceita arquivos vazios. Para trocar o documento, clique em **Trocar…**. No Google Drive, escolha o JSON de configuração pelo botão **Escolher JSON…**. A área tracejada recebe apenas o documento.

### Copiar com várias contas

A partir da compilação 228, cada conexão com [Dropbox](#enviar-uma-cópia-ao-dropbox), [OneDrive](#enviar-uma-cópia-ao-onedrive) ou [Google Drive](#enviar-uma-cópia-ao-google-drive) tem sua própria janela de cópia. O título mostra o nome do volume. Confira também a conta na janela antes de autorizar. Selecione a mesma ação no menu para voltar ao arquivo que escolheu para aquela conexão.

O Mountly pode [enviar ou conferir duas cópias ao mesmo tempo](docs/BUILD.md#duas-contas-do-mesmo-serviço) por serviço em conexões diferentes. Na mesma conexão, a segunda operação aguarda a primeira. Você pode cancelar uma operação na fila sem interromper as outras nem começar a enviar os dados desse arquivo.

A janela distingue a espera na fila, o envio, a espera pela resposta e a conferência. Cada porcentagem acompanha uma etapa. Depois do envio, a barra recomeça para mostrar quanto da cópia o Mountly já leu de volta. Aguarde o resultado da comparação e a confirmação da versão antes de apagar o original. Para arquivos vazios aceitos pelo serviço, a janela passa direto à confirmação da versão.

<img src="docs/images/dropbox-copy-checking.png" alt="Conferência da cópia no Dropbox em andamento, com o progresso em 33%" width="425">

A janela pertence à montagem em que você a abriu. Para ejetar pelo Mountly, termine ou cancele a operação desse volume. Se o volume desaparecer pelo Finder, o Mountly interrompe a operação assim que confirma a ejeção. A janela preserva o resultado e descarta a seleção e a autorização. Os outros volumes continuam funcionando.

Se o servidor já recebeu o arquivo, a ejeção não desfaz o envio. Em caso de dúvida, guarde o original, feche a janela e monte a mesma conexão para [conferir a tentativa](#conferir-uma-tentativa-depois-de-reiniciar).

Se o Mac suspender ou mudar de rede, a janela cancela a operação que depende da conexão e descarta a autorização de envio. Você pode continuar escolhendo o arquivo ou consultando o histórico local. Antes de autorizar novamente, confira a conta e veja se já existe uma tentativa sem confirmação. O retorno à rede não repete o envio.

### Conferir uma tentativa depois de reiniciar

Você pode voltar a uma cópia que ficou sem confirmação no Google Drive ou no OneDrive a partir da compilação 230 e no Dropbox direto a partir da compilação 233. Guarde o arquivo original. O registro contém uma referência para comparar o conteúdo e não permite reconstruir o documento.

1. Monte a mesma conexão e abra a janela de cópia do serviço. Antes de escolher um arquivo, clique em **Tentativas anteriores**. O número no botão conta os registros locais daquela conexão.
2. Encontre a data do envio e clique em **Ver registro**. Se houver mais de um, o código curto distingue tentativas do mesmo horário. Confira a conta, o nome, o tamanho e o destino. No Google Drive, confira o ID. No OneDrive e no Dropbox, confira a pasta.
3. No Dropbox, use **Apenas conferir** com o acesso de leitura do volume. No Google Drive, escolha o JSON do mesmo cliente. No OneDrive, informe o ID do mesmo aplicativo. Nesses dois serviços, clique em **Autorizar e conferir…**. A leitura pode baixar todo o arquivo. Esta ação nunca repete o envio.
4. Se os bytes coincidirem, a cópia atual corresponde à tentativa. Isso não identifica quem criou o arquivo. Se houver diferença, preserve as duas versões. Consulte o [guia de recuperação](docs/RECOVERY.md#conferir-um-envio-incerto-no-google-drive) antes de enviar de novo.

<img src="docs/images/onedrive-recovered.png" alt="Conferência de uma tentativa anterior no OneDrive com arquivo e conta de exemplo" width="445">

Se a conexão não está montada ou foi removida, você pode [localizar os registros](docs/RECOVERY.md#localizar-registros-depois-de-mudar-ou-excluir-a-conexão) em **Ajustes → Avançado → Dados locais → Registros neste Mac… → Nuvem**. Anote o código da pasta ao remover uma conexão. Recriar o mesmo nome não recupera o vínculo da conta.

Para identificar qual arquivo você tentou enviar, abra **Ver registros → Comparar…** e escolha um arquivo já baixado neste Mac. [A comparação local](docs/RECOVERY.md#comparar-um-arquivo-deste-mac-com-uma-tentativa) funciona mesmo com outro nome e com a conexão removida. O resultado se refere ao conteúdo da tentativa. Para confirmar o que está na nuvem, use **Tentativas anteriores** na conexão original.

O histórico fica neste Mac. Abrir a lista ou um registro não consulta o provedor. O [registro local](docs/BUILD.md#interrupção-depois-do-último-trecho) inclui o nome de destino e o resumo do conteúdo. Não inclui senha, autorização, caminho do original nem o documento. Para remover apenas um registro, abra-o e use a lixeira. Confira o nome antes de confirmar. A cópia remota e o original permanecem intactos.

### Enviar uma cópia ao Dropbox

A ação experimental **Cópia no Dropbox…** cria um arquivo na pasta inicial da conexão direta. Até a compilação 247, o comando se chama **Enviar cópia à raiz do Dropbox…** e atende apenas à raiz. O volume do Finder e a credencial guardada nas Chaves continuam em leitura. A [validação em laboratório](docs/BUILD.md#envio-de-cópia-ao-dropbox) usa um serviço simulado e dois clientes. Teste com um arquivo descartável antes de usar uma conta real.

1. Configure o [login direto de leitura](#entrar-no-dropbox) e indique uma subpasta existente ou deixe a pasta inicial vazia para usar a raiz `/`. Para permitir o envio, habilite também `files.content.write` na App key do console do Dropbox. Se o aplicativo usar **App folder**, a raiz corresponde à pasta dele na conta.
2. Com o disco montado, abra o menu de contexto da conexão ou os detalhes do volume. Clique em **Cópia no Dropbox…** e selecione um arquivo local de até 1 GiB na compilação 247 ou posterior. Nas anteriores, o limite é 150 MiB. Se precisar preservar atributos do Mac, comprima o item no Finder e confira o ZIP antes de enviar.
3. Confira o nome do destino. Clique em **Autorizar no navegador…**. A permissão de escrita do Dropbox é ampla. O Mountly só usa essa autorização para a cópia solicitada, sem salvar o acesso de escrita nem renovar a autorização. Confira a conta no navegador e no app.
4. Cole o código na janela e clique em **Conferir conta**. Confira o destino completo, o nome e, em subpastas, o identificador da pasta. Se o Dropbox indicar que ela é compartilhada, marque a caixa de confirmação. Só o botão **Enviar cópia** inicia a publicação. A conferência baixa a versão publicada e usa tráfego adicional equivalente ao tamanho do arquivo.

<img src="docs/images/dropbox-copy-review.png" alt="Revisão da conta, do caminho e da permissão para enviar uma cópia a uma pasta compartilhada no Dropbox" width="456">

**Se alguém mover a pasta.** Na compilação 248 ou posterior, o Mountly identifica a subpasta antes de abrir o navegador. Ele interrompe o envio se detectar que a pasta mudou antes da publicação. Na última chamada, a cópia acompanha o ID original, mesmo que outra pasta ocupe o mesmo caminho. Se o compartilhamento ou a localização mudar durante essa chamada, a cópia pode chegar à pasta movida e ficar disponível a quem tiver acesso a ela. O Mountly não bloqueia alterações de permissões. Confira a pasta antes de enviar conteúdo privado.

Para arquivos acima de 150 MiB, o Mountly envia [partes de até 16 MiB](docs/BUILD.md#envio-de-cópia-ao-dropbox) e confere de novo se o nome está livre antes de publicar. Uma interrupção durante as partes exige começar outra sessão. Se a interrupção ocorrer durante a confirmação, confira o destino antes de tentar de novo.

O Mountly preserva o original local. Se o nome já existir, inclusive com os mesmos bytes, escolha outro nome e autorize novamente. Se a confirmação se perder ou chegar antes de o Mac transmitir todos os bytes, o Mountly consulta o destino sem repetir o envio. **Conteúdo igual, envio sem confirmação** indica que a cópia atual tem os bytes esperados, mas a criação pode ter vindo de outro cliente. **Envio sem confirmação** exige conferir a cópia no Dropbox antes de decidir o próximo passo. Cancelar depois da publicação não desfaz a criação. Uma montagem com índice local pode precisar de atualização ou remontagem para mostrar o novo arquivo.

**Conferir sem reenviar.** A partir da compilação 202, depois de um envio incerto, clique em **Conferir destino**. Depois de fechar a janela, prefira [o registro da tentativa](docs/RECOVERY.md#conferir-um-envio-incerto-no-dropbox). Se não houver registro, reabra o mesmo disco, volte a **Cópia no Dropbox…**, selecione o original, informe o nome usado no Dropbox e escolha **Apenas conferir**. Esse caminho funciona com as permissões de leitura. Ele consulta o arquivo atual e, quando tamanho e hash correspondem, baixa os bytes para confirmar. Não requer o navegador nem registra uma nova tarefa de envio.

Um nome ausente indica apenas o que o servidor respondeu naquele momento. Se dois usuários criaram conteúdo idêntico, o resultado não identifica o autor. Se os conteúdos divergirem ou a leitura for interrompida, guarde o original. Use **Conferir de novo** depois que a rede voltar.

### Enviar uma cópia ao Google Drive

A partir da compilação 226, use o menu de contexto da conexão ou **Detalhes do volume → Arquivos → Cópia no Google Drive…**. A opção experimental exige a raiz de Meu Drive montada com o [login pelo navegador](#entrar-pelo-navegador). O volume continua somente leitura. O envio usa uma autorização separada e ainda aguarda validação com o serviço real.

1. No Google Cloud, [ative a Drive API e crie um cliente OAuth para computador](https://developers.google.com/workspace/drive/api/quickstart/python) no seu projeto. Configure a conta de teste, se necessário. Baixe o JSON e guarde-o em uma pasta local privada. O Mountly não precisa do código Python do exemplo.
2. Na janela do Mountly, escolha o arquivo de 1 byte a 1 GiB e clique em **Escolher JSON…** para localizar a configuração. O JSON fica no Mac. O Mountly confere o JSON antes de abrir o navegador. Se a nova escolha for inválida, selecione um JSON válido para continuar. Cancelar o seletor mantém a escolha anterior. A cópia recusa arquivos que reconhece como configurações de cliente OAuth para computador, mesmo renomeados.
3. Confira o nome sugerido ou digite outro. O Google Drive [permite nomes repetidos](https://developers.google.com/workspace/drive/api/reference/rest/v3/files). A sugestão inclui um sufixo curto para facilitar a identificação. O Mountly sempre pede a criação de um arquivo novo.
4. Clique em **Autorizar e revisar…**. Use a mesma conta do volume. O Mountly solicita [`drive.file`](https://developers.google.com/workspace/drive/api/guides/api-specific-auth) e confere a identidade da conta. A permissão também cobre outros arquivos que você criou ou abriu com esse cliente. O Mountly limita a operação a um ID, descarta o acesso depois de utilizá-lo e não guarda o token de renovação. O Google poderá lembrar seu consentimento.
5. Revise a conta, o nome e o ID reservado. Só então clique em **Enviar cópia**. A conferência baixa o arquivo inteiro. Preveja tráfego nos dois sentidos e espaço no disco para uma cópia temporária. As etiquetas e outros atributos do Mac ficam no original. Comprima no Finder os arquivos com bifurcação de recursos.

Se a rede cair, guarde o original e [confira a tentativa pelo ID](docs/RECOVERY.md#conferir-um-envio-incerto-no-google-drive) antes de iniciar outra cópia.

<img src="docs/images/google-drive-copy-review.png" alt="Revisão de uma cópia em Meu Drive com conta e identificador de exemplo" width="445">

### Enviar uma cópia ao OneDrive

Disponível para testes a partir da compilação 219. A montagem continua em leitura. Uma ação separada envia um arquivo novo de 1 byte a 1 GiB para a [pasta do aplicativo](https://learn.microsoft.com/en-us/graph/onedrive-sharepoint-appfolder) na sua unidade pessoal ou corporativa. Ainda falta validar com contas reais. Não se aplica a bibliotecas do SharePoint, subpastas montadas ou remotos externos do rclone.

**Configurar o acesso uma vez**

1. [Registre um aplicativo no Microsoft Entra](https://learn.microsoft.com/en-us/entra/identity-platform/quickstart-register-app) que aceite seu tipo de conta. Use um registro próprio e dedicado. O nome do registro determina o nome inicial da pasta dentro de `Apps`.
2. Em [Autenticação, adicione a plataforma iOS/macOS](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-redirect-uri). Informe o identificador `io.github.thiagomiranda3.Mountly` e confira o [endereço de retorno](https://learn.microsoft.com/en-us/entra/msal/objc/redirect-uris-ios) `msauth.io.github.thiagomiranda3.Mountly://auth`.
3. Configure as permissões delegadas `User.Read` e [`Files.ReadWrite.AppFolder`](https://learn.microsoft.com/en-us/graph/permissions-reference#filesreadwriteappfolder). A segunda está em prévia. Não habilite escrita geral na unidade. Copie o **ID do aplicativo (cliente)**. Não é necessário criar um segredo.

**Usar no Mac**

1. [Entre pelo navegador](#entrar-pelo-navegador) no OneDrive e monte a raiz da unidade. No menu de contexto da conexão ou em **Detalhes do volume → Arquivos**, escolha **Cópia no OneDrive…**.
2. Escolha o arquivo e confira o nome de destino. Informe o ID público. Se marcar **Lembrar ID neste Mac**, o Mountly guarda o ID para esta conexão após a autorização. Desmarque para removê-lo.

3. Clique em **Autorizar e consultar pasta…**. Confirme a conta no navegador. A consulta pode criar a pasta do aplicativo em `Apps` mesmo se você quiser apenas conferir um arquivo. O Mountly descarta o acesso após a operação. A Microsoft pode lembrar seu consentimento.
4. Confira a conta, a pasta, o nome e o tamanho. **Só conferir** compara o conteúdo sem enviar o arquivo. **Enviar cópia** pede a criação com nome livre e recusa a substituição. O Mountly baixa a cópia para comparar o SHA-256 e conferir se o identificador, a revisão, o tamanho e a pasta continuam os mesmos. Preveja tráfego nos dois sentidos e espaço no Mac para uma cópia temporária. As etiquetas e outros atributos ficam no original. Arquivos com bifurcação de recursos são recusados.

Se aparecer **Envio sem confirmação**, guarde o original. Na compilação 222 ou posterior, use **Autorizar e conferir…** na própria janela. O Mountly pede uma nova autorização e compara a cópia no OneDrive com o conteúdo preparado para aquela tentativa. Você pode ter editado ou movido o arquivo no Mac nesse intervalo. A consulta usa a identificação original da pasta e não a recria se ela tiver desaparecido. Para esse fluxo, o Mountly só permite ler o destino já escolhido. A leitura pode baixar o arquivo inteiro.

A partir da compilação 230, você pode [conferir novamente depois de fechar a janela](#conferir-uma-tentativa-depois-de-reiniciar). Em versões anteriores, use **Só conferir** com uma cópia local que você saiba corresponder ao envio. **Conteúdo igual, sem comprovante** indica que os bytes correspondem, mas outro dispositivo também pode ter criado o arquivo. O Mountly não repete o envio automaticamente.

A criação depende de o servidor respeitar conflitos de nome. Ainda precisamos validar o envio em partes com esse escopo em contas reais. Em caso de recusa, mantenha a permissão restrita. Consulte os [limites e testes do fluxo](docs/BUILD.md#cópia-na-pasta-do-aplicativo-no-onedrive).

### Biblioteca do SharePoint

Em **OneDrive → Entrar pelo navegador…**, escolha **SharePoint**. O login experimental aceita bibliotecas de documentos do serviço global. Use uma das duas opções.

- **Pelo endereço do site** (compilação 185). Cole um endereço como `https://empresa.sharepoint.com/sites/Equipe` ou `https://empresa.sharepoint.com/teams/Equipe`. Clique em **Buscar bibliotecas…**, entre com sua conta corporativa e filtre por nome ou endereço. Selecione uma biblioteca e clique em **Conectar biblioteca…**. O navegador abrirá novamente para confirmar o acesso com a mesma conta.
- **Pelo ID** (desde a compilação 142). Peça ao administrador o ID da unidade no Microsoft Graph, iniciado por `b!`. Esse caminho pula a consulta ao site e pede um único login. Links de compartilhamento e IDs de arquivos ou sites não servem.

<img src="docs/images/login-site.png" alt="Endereço de exemplo e explicação do acesso temporário" width="360"> <img src="docs/images/login-libraries.png" alt="Filtro de bibliotecas e seleção de Projetos pelo endereço" width="360">

A busca pelo endereço requer um OneDrive corporativo ativo e solicita [leitura dos sites acessíveis à conta](https://learn.microsoft.com/en-us/graph/api/site-getbypath?view=graph-rest-1.0) (`Sites.Read.All`). Esse consentimento pode continuar registrado na Microsoft. O Mountly descarta a configuração temporária e não guarda a lista ao fechar a janela. Se a organização restringir a busca, use o ID.

Nos dois caminhos, a [permissão delegada de leitura](https://learn.microsoft.com/en-us/graph/permissions-reference#filesreadall) pode abranger todos os arquivos aos quais a conta tem acesso. O Mountly usa a biblioteca indicada, sem enumerar outros sites nem pedir escrita. O administrador pode bloquear o aplicativo ou exigir aprovação. Caso o acesso seja recusado, confira o ID e a permissão com a organização. Nenhuma conexão existente será trocada por uma unidade pessoal.

<img src="docs/images/sharepoint-review.png" alt="Conta e biblioteca de teste, com o endereço do site para distinguir bibliotecas de mesmo nome" width="414">

Confira o endereço da conta, o nome da biblioteca e o caminho antes de clicar em **Usar esta conta**. Teste a pasta e salve. Ao renovar ou conectar uma subpasta, é preciso voltar à mesma conta e à mesma biblioteca. Para trocar de biblioteca, crie outra conexão. A opção **Escolher…** continua disponível para remotos externos do rclone. Nela, o Mountly mostra apenas os nomes locais, sem acessar a identidade do usuário.

### Volumes rclone crypt

Use **Nova conexão → rclone crypt**. Configure primeiro o [remoto crypt](https://rclone.org/crypt/) no rclone e informe o nome sem dois-pontos. Use um nome neutro para o disco. A montagem verifica o tipo do remoto, indexa as pastas em memória e usa [leituras por intervalo](https://rclone.org/commands/rclone_cat/). Remonte após alterações externas. Evite editar o mesmo conteúdo por outro cliente durante uma leitura, pois esse transporte não fixa a revisão do arquivo.

Para arquivos grandes, **Salvar cópia offline** usa uma leitura contínua e confere o conteúdo com uma segunda leitura. Isso reduz o número de chamadas ao rclone, mas transfere o conteúdo duas vezes. Ao copiar pelo Finder, o número de pedidos depende do tamanho e da ordem das leituras do macOS. Consulte as [medições em disco local](docs/STATUS.md#compilação-199).

- O rclone faz a criptografia e gerencia as chaves. A configuração precisa funcionar sem perguntas no Terminal. Confira no rclone se a proteção de conteúdo e nomes está habilitada. Guarde separadamente uma cópia segura da configuração e das chaves. O backup do Mountly omite o nome do remoto, a subpasta e os favoritos. Não permite recuperar as chaves.
- O disco abre somente para leitura. O Mountly usa memória para nomes e blocos, sem cache próprio em SSD, histórico por arquivo, favoritos, originais ou área de edição. O perfil nas Chaves pode conter o nome do remoto e a subpasta. O nome exibido no Finder também aparece nas preferências. O rclone recebe os caminhos em argumentos do processo.
- O conteúdo fica legível no Mac enquanto o disco estiver montado. O macOS e outros aplicativos podem manter prévias, itens recentes, índices, memória virtual ou cópias depois da ejeção. **Salvar cópia offline**, Atalhos e cópias pelo Finder produzem arquivos legíveis. Os temporários e dados de retomada no destino também podem ficar legíveis. Escolha uma pasta protegida.
- Para recuperar dados sem o Mountly, use o rclone com a configuração original em um ambiente confiável. Copie o arquivo do remoto para uma pasta nova e verifique os bytes antes de alterar a origem. Há um [teste reproduzível com dados descartáveis](docs/BUILD.md#remotos-do-rclone).

### Cofre local

Em **Ajustes → Avançado → Dados locais → Cofre local…**, guarde uma cópia criptografada em uma pasta nova. A operação funciona sem conta ou rede. A partir da compilação 200 você pode incluir **vários arquivos e pastas**. Os cofres de um arquivo da compilação 197 continuam compatíveis. A montagem de um [volume rclone crypt](#volumes-rclone-crypt) existente continua em leitura.

<img src="docs/images/vault-create.png" alt="Criar um cofre com arquivos ou pastas e confirmar a senha" width="444">

1. Em **Criar cofre**, escolha até 256 itens de uma mesma pasta local. Entram subpastas vazias e arquivos ocultos, exceto `.DS_Store`. Confira a quantidade de itens e o tamanho antes de prosseguir.
2. Escolha uma senha longa e exclusiva, repita-a e guarde-a em um gerenciador de senhas. São aceitos 12 caracteres ou mais, até 180 bytes, sem quebras de linha ou espaços nas pontas. O Mountly não salva a senha nas Chaves do Mac e não consegue recuperá-la.
3. Clique em **Escolher destino…** e dê um nome neutro à nova pasta. O Mountly relê a cópia e confere nomes, tamanhos e conteúdo antes de publicá-la. Guarde a pasta inteira, inclusive o recibo criptografado.
4. Para testar a integridade sem extrair os arquivos, use **Conferir** na compilação 203 ou posterior. Selecione a pasta do cofre, digite a senha e clique em **Conferir conteúdo**. O Mountly lê todo o conteúdo e compara o resultado com o recibo da criação. Uma alteração durante a leitura ou um arquivo ausente impede a confirmação.
5. Em **Restaurar cofre**, selecione a pasta inteira e digite a senha. Escolha um nome livre fora do cofre. Um arquivo volta como arquivo. Uma coleção volta como uma nova pasta com a estrutura original. O Mountly preserva um destino que surgir durante a operação.

**Identificar uma versão.** Na compilação 204 ou posterior, marque **Gerar identificador desta cópia** em **Conferir**. Ao terminar, clique em **Copiar identificador** e guarde o código `MV1-…` em um lugar confiável fora do cofre. Para conferir ou restaurar depois, cole o código em **Identificador salvo**. Se a pasta inteira tiver sido substituída por outra versão válida, o Mountly interrompe a operação antes de criar o destino. Deixar o campo em branco permite abrir o cofre sem comparar com uma cópia anterior.

<img src="docs/images/vault-verify.png" alt="Conferência do cofre local com identificador opcional" width="444">

O cálculo lê os arquivos criptografados mais uma vez. Mover ou copiar a pasta inteira preserva o identificador. Criptografar os mesmos originais de novo pode gerar outro código. A conferência depende de você ter guardado a referência correta. Também é possível [comparar o código no Linux](docs/BUILD.md#identificador-de-um-cofre) sem a senha.

**O que é preservado.** O cofre guarda o conteúdo principal, a estrutura e os nomes normalizados em Unicode NFC. A coleção admite até 4.096 itens, 32 níveis e 143 bytes por nome, dentro do limite de caminho do disco. A raiz reserva `Mountly.collection` para a lista de conferência. O formato de um arquivo reserva `Mountly.sha256`. Nomes ambíguos, links, aliases, pacotes e bifurcações de recursos podem impedir a operação. Se precisar de etiquetas, permissões ou outros metadados, use o Finder para comprimir os itens antes e confira o que foi preservado ao descompactar. Mantenha os originais.

**Privacidade.** Quem vê o cofre consegue observar o nome da pasta externa, a estrutura de diretórios, os tamanhos aproximados e as datas. Os originais e a restauração ficam legíveis nos discos escolhidos. Use um destino privado, de preferência em disco criptografado. O nome de um item pode aparecer nos argumentos locais do rclone e nos itens recentes. O macOS, outros aplicativos e backups podem guardar prévias e cópias. O Mountly propaga a quarentena do macOS e recusa registros incompatíveis. A configuração temporária do rclone fica criptografada em `~/Library/Application Support/Mountly/Vaults.noindex` e é removida ao encerrar a operação quando sua identidade é confirmada.

**Em caso de interrupção**, preserve o original e o cofre. Uma restauração interrompida à força pode deixar arquivos legíveis em uma pasta oculta `.Mountly-….vault.noindex` junto ao destino. Se o Mountly não puder remover com segurança os próprios temporários, use **Mostrar pasta temporária no Finder** para conferir o conteúdo.

**Recuperação independente.** Em um computador confiável com [rclone](https://rclone.org/crypt/), abra `rclone config`. Crie um remoto do tipo `crypt` chamado `leitura`, apontando para a pasta do cofre. Use criptografia de nomes `standard`, nomes de pasta criptografados, a mesma senha e nenhuma segunda senha. Evite incluir a senha em comandos. Na raiz do repositório, em um disco privado, use o bloco abaixo com Python 3 no macOS ou no Linux.

```sh
destino="$(mktemp -d ./restaurado.XXXXXXXX)" &&
rclone copy leitura: "$destino" --immutable --create-empty-src-dirs &&
python3 scripts/verify_vault.py "$destino"
```

O [verificador](scripts/verify_vault.py) lê a cópia restaurada e compara todos os itens com o recibo recuperado do mesmo cofre. Preserve esse recibo até concluir a conferência. Ele permite detectar uma restauração incompleta ou alterada, mas quem puder substituir a cópia legível e o recibo juntos poderá mudar os dois. Para um cofre de arquivo único, também é possível executar `shasum -a 256 -c Mountly.sha256` dentro da pasta restaurada no Mac. No Linux, use `sha256sum -c Mountly.sha256`.

O próprio rclone guarda a configuração que você cria manualmente. Proteja-a ou remova o remoto temporário depois da recuperação. Confira a [interoperabilidade e as medições](docs/BUILD.md#conferir-o-cofre-local).

### Enviar um cofre ao S3

Na compilação 205 ou posterior, use uma conexão S3 montada no modo de rede com escrita. A operação cria uma pasta nova na raiz configurada. Os volumes rclone crypt continuam em leitura.

1. Abra **Ajustes → Avançado → Dados locais → Cofre local… → Enviar ao S3**. Selecione um [cofre local](#cofre-local) e a conexão. Se você guardou o identificador `MV1-`, cole-o para exigir essa versão.
2. Informe a senha e clique em **Conferir e revisar…**. Esta etapa é local. Confira o servidor, o bucket e a pasta proposta. Guarde o identificador em outro lugar.
3. Clique em **Enviar cofre**. O Mountly envia os arquivos cifrados e marca as pastas vazias. O recibo cifrado vai por último. O servidor recebe nomes cifrados, tamanhos, estrutura e horários de envio. A senha do cofre fica no Mac.
4. Aguarde **Cofre enviado e conferido no S3**. Para testar a restauração, baixe a pasta `Mountly-…` inteira, confira a cópia com seu identificador e use **Restaurar cofre**. Mantenha o original.

<img src="docs/images/vault-s3.png" alt="Escolha da pasta do cofre e da conexão S3 antes da conferência" width="444">

**Se houver uma interrupção**, o destino pode conter parte do cofre. Veja [como conferir o lote](docs/RECOVERY.md#cofre-interrompido-no-s3). Uma nova aprovação escolhe outra pasta. O Mountly não apaga os objetos já enviados.

A proteção contra substituição depende de o serviço respeitar a [criação condicional do S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html). Cada objeto é protegido separadamente. A pasta inteira pode mudar durante ou depois do envio. Use um prefixo privado e confira a cópia antes de depender dela. A releitura para verificação gera tráfego e pode ter custo.

### Conferir um cofre no S3

Na compilação 207 ou posterior, basta uma conexão S3 montada no modo de rede com leitura. Tenha à mão o [identificador da cópia](#cofre-local) guardado fora do cofre e a pasta `Mountly-…` criada no envio. A conferência funciona mesmo em outro Mac, sem o histórico da transferência.

1. Abra **Ajustes → Avançado → Dados locais → Cofre local… → Conferir** e escolha **S3**.
2. Selecione a conexão que contém a pasta. Cole o nome completo `Mountly-…` ou o caminho `s3://…` exibido após o envio. Cole o identificador `MV1-…`. A senha do cofre fica fora desta operação.
3. Clique em **Consultar tamanho…**. O Mountly consulta nomes cifrados, tamanhos e marcadores de pastas vazias. Confira o servidor, o caminho e o volume de dados antes de prosseguir.
4. Escolha **Conferir conteúdo** para fazer só a leitura ou **Salvar no Mac…** para [guardar a pasta criptografada](#salvar-um-cofre-do-s3-no-mac). As duas ações leem o cofre inteiro e podem gerar custos de transferência. Se quiser uma cópia local, escolha a segunda opção diretamente para evitar um segundo download.

<img src="docs/images/vault-s3-check.png" alt="Revisão do endereço e tamanho de uma cópia criptografada antes da leitura no S3" width="444">

**Cofre conferido no S3** indica que os bytes e a estrutura observados correspondem à cópia identificada. A conferência por si só não grava arquivos locais. Se a leitura falhar ou o conteúdo divergir, preserve os originais e consulte a [recuperação de um cofre interrompido](docs/RECOVERY.md#cofre-interrompido-no-s3).

### Salvar um cofre do S3 no Mac

Na compilação 211 ou posterior, clique em **Salvar no Mac…** na [prévia do cofre](#conferir-um-cofre-no-s3). Escolha um nome novo em um disco local fora dos volumes do Mountly. Você precisa de espaço para todos os dados criptografados. A senha só será necessária ao abrir a cópia.

O Mountly lê os arquivos em uma pasta temporária, confere o identificador da transferência e lê os arquivos locais de novo. A pasta aparece no destino depois que as verificações passam. Se outro programa criar uma pasta com o mesmo nome, o Mountly preserva essa pasta. Em caso de queda breve, uma nova tentativa pode pedir só os bytes que faltam. Se você usar **Pausar**, o Mountly pode reler o arquivo em andamento. Se o app encerrar, comece uma nova transferência em outro destino. Preserve as pastas temporárias que contiverem alterações suas.

Após **Cofre salvo e conferido no Mac**, clique em **Mostrar no Finder**. Para recuperar os arquivos legíveis, escolha **Restaurar cofre**, selecione a pasta salva e informe a senha. Preserve a cópia criptografada até conferir a restauração.

### Perfil da AWS CLI

Em S3, ative **AWS CLI**, escolha o nome do perfil e informe região, bucket e conta de 12 dígitos. Faça login na AWS CLI v2 antes de montar. O modo exige o endpoint regional padrão em HTTPS e a mesma conta para o perfil e o proprietário do bucket. Use chaves configuradas manualmente para endpoints personalizados.

O Mountly pede [credenciais à CLI](https://docs.aws.amazon.com/cli/latest/reference/configure/export-credentials.html) sob demanda, confere a [identidade no STS](https://docs.aws.amazon.com/cli/latest/reference/sts/get-caller-identity.html) e envia a [conta esperada do bucket](https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucket-owner-condition.html) nas operações diretas. Mantém as chaves na memória da sessão, sem gravá-las na configuração. Nos últimos 90 segundos de validade, a próxima operação pede credenciais novas. Sem prazo informado, a sessão é reavaliada após 15 minutos de uso. Se a conta mudar ou o login expirar, revise as pendências antes de enviar novamente.

## Recursos do painel

- **Detalhes do volume** abre pelo botão ⓘ ou pelo clique secundário no nome. Em **Atividade**, consulte a sessão, os bytes lidos e o uso dos caches desde a montagem. Se a conexão estiver ocupada, o painel mostra primeiro o tráfego das requisições concluídas. Os demais contadores aparecem quando a fila é liberada. A seta circular atualiza os valores em memória sem acessar o servidor. A lua descarta a listagem e o bloco em memória e fecha a sessão ociosa. O volume continua disponível. **Reconectar** testa uma nova sessão lendo a pasta raiz.
- **Pastas favoritas** ficam na estrela de cada volume montado. Adicione uma pasta pelo seletor ou pelo clique secundário no navegador do painel. O Mac guarda os caminhos relativos nas preferências locais, separados por perfil e destino. Ao abrir, o app confere se o caminho continua sendo uma pasta no volume. Remover um favorito preserva a pasta.
- **Arquivos** busca na pasta atual, ignorando maiúsculas e acentos. Nos discos locais de leitura, marque **Todo o disco** para procurar em todas as pastas do índice, inclusive sem rede. Use uma extensão como `.pdf` ou uma parte do caminho como `Projetos/Logo`. A data indica quando a imagem foi aberta. Encontrar o nome não garante que o conteúdo esteja no Mac. O painel mostra 60 resultados por página. Clique em uma pasta para entrar ou em um arquivo para localizá-lo no Finder. O clique secundário permite copiar o caminho local ou o caminho relativo à raiz remota. Em pastas agrupadas, prefira o relativo para guardar referências. O menu também oferece cópia offline e, no S3, criação de link temporário.
- **Transferências** mostra os envios e os últimos 30 eventos da sessão. Em um envio longo, cada etapa local indica o que o Mac está fazendo. A porcentagem acompanha a etapa indicada. Enquanto o tamanho é desconhecido, o app mostra quantos bytes chegaram. A taxa de envio começa com o primeiro envio de conteúdo e exclui os bytes recebidos do Finder, copiados ou conferidos no Mac. A velocidade e o tempo restante estimados usam os eventos de progresso das cópias, da preparação offline e dos envios pela ponte ou pelo disco de edição. Para trabalhos simultâneos no mesmo volume, o painel soma as taxas recentes. O tempo estimado acompanha a tarefa mais demorada e só aparece quando todas as tarefas têm estimativas. Edições manuais, automáticas e envios durante a resolução de conflitos também aparecem em **Revisar e enviar…**. Quando o contador chega ao fim, aguarde a confirmação do servidor. O prazo cobre a transferência, sem incluir a verificação final. Em **Salvar cópia offline**, selecione o volume, um arquivo e um destino local novo. É possível pausar, continuar e cancelar entre blocos. O Mountly relê o temporário e compara o SHA-256 com os bytes recebidos antes de publicá-lo sem sobrescrever um destino existente. A cópia fica independente, sem sincronização posterior. Com ETag forte em S3 e WebDAV, repita a operação com a mesma origem, pasta e nome para retomar uma interrupção. Veja [recuperação de cópias](docs/RECOVERY.md#retomar-uma-cópia-offline). Envios do Finder não podem ser pausados.
- **Preparando leitura para o macOS** aparece em **Transferências** quando o cliente nativo de rede solicita um trecho maior que 256 KiB e a preparação demora mais de 200 ms com o painel aberto. Acompanhe o recebimento do trecho e a conferência da cópia temporária. A porcentagem se refere a esse pedido. Uma prévia pode usar só parte do arquivo.

  <img src="docs/images/network-preparing.png" width="356" alt="Preparação de uma leitura e conferência de outra antes da resposta ao macOS">

- **Leituras recentes do macOS** contam os bytes enviados à conexão local no volume de rede e os dados lidos da imagem no disco local. Se o Mountly recusar a preparação de uma resposta, o contador não avança. O total por volume inclui prévias e releituras. Até oito nomes são mantidos em memória e os três mais recentes aparecem por até seis segundos. A taxa some após dois segundos sem leitura. Uma cópia feita inteiramente pelo cache do sistema pode não aparecer. Para ver o destino, cancelar ou confirmar a conclusão de ⌘V, acompanhe a janela do Finder.
- **Leitura interrompida** aparece no menu e em **Transferências** quando o Mountly identifica uma falha na origem. Se o Finder mostrar o erro `-36`, consulte esse aviso. Ele pode indicar mudança de versão, falta de acesso, arquivo ausente ou falha de verificação. A última ocorrência por volume fica em RAM até você dispensar o aviso, ejetar o volume ou reiniciar a sessão. O aviso guarda a hora, a causa e só o nome do arquivo. Em rclone crypt, o aviso omite o nome. Cancelar pelo Finder ou escolher um destino sem espaço pode terminar a cópia sem erro na origem. Para conferir os bytes finais, use **Serviços → Ações do Mountly… → Salvar cópia offline…** em uma pasta com espaço livre.
- **Links S3** ficam em Transferências. Com a AWS CLI instalada, escolha um arquivo e confirme a cópia de um link de leitura válido por até 15 minutos. Quem tiver o link pode usá-lo. Ele permanece na área de transferência até ser substituído. Credenciais temporárias podem expirar antes.
- **Modelos de conexão** usam os botões de importar no painel e exportar no editor. O JSON inclui nome, servidor, porta, caminho, bucket, região e limites. Não inclui segredos, usuários, caminho de chaves, remoto do rclone ou rede Wi-Fi. Ao importar, revise o destino e informe suas credenciais. O perfil vem em somente leitura e sem montagem automática.
- **Ocultar o disco na barra lateral do Finder** vale para a próxima montagem. A partir da compilação 259, o disco local e o volume de rede têm preferências separadas. Escolha o modo antes de marcar a opção. Volumes novos aparecem normalmente. Para abrir uma pasta oculta, clique no nome do volume no menu do Mountly. O macOS ainda pode consultar pastas, criar miniaturas ou ler arquivos. SMB e NFS seguem o comportamento do sistema.
- **Montar automaticamente** aceita Wi-Fi, Ethernet, VPN do sistema conectada ou uma rede que o macOS classifica sem restrição de dados e sem custo elevado. Só identificar uma rede Wi-Fi pelo nome exige permissão de localização. A regra aguarda um segundo de estabilidade. O menu explica o que falta para montar, como a VPN do sistema ou a identificação do Wi-Fi. Depois da montagem, o menu e o histórico indicam a regra que foi usada, inclusive quando duas condições foram necessárias. O nome da rede fica fora dessas mensagens. Uma ejeção manual permanece válida até a condição deixar de valer e voltar. Mudar de rede preserva os discos já montados. O tipo de rede e o nome do Wi-Fi não autenticam o servidor.
- **VPN do sistema conectada** considera os serviços VPN, IPSec e L2TP reconhecidos pelo sistema. Interfaces virtuais isoladas não acionam a regra. A opção não escolhe o túnel nem controla a rota. Sair da VPN mantém os discos abertos.
- **Saúde do volume → Etapas do envio** mostra os tempos médio e máximo da conferência local, reserva e validação, publicação e confirmação remota. Uma tentativa interrompida contribui apenas para as etapas iniciadas.
- **Ajustes** permite definir o início de sessão, notificações, banda, validade das listagens, leitura antecipada e cache no SSD. A consulta de versões estáveis no GitHub é manual por padrão, com [instalação automática opcional](#atualizações). A interface acompanha o idioma do macOS em português do Brasil ou inglês.

<p><img src="docs/images/volume.png" alt="Atividade e controles de sessão por volume" width="368"> &nbsp; <img src="docs/images/transfers.png" alt="Transferências e cópia offline" width="368"></p>

## Atualizações

Em **Ajustes → Avançado**, marque **Instalar versões estáveis ao sair** se quiser atualizar o aplicativo em `~/Applications/Mountly.app`. O Mountly consulta o GitHub ao abrir, no máximo uma vez por dia, sem temporizador em segundo plano. **Verificar atualizações** inicia uma consulta imediata. Desmarcar a opção descarta o pacote preparado.

A instalação automática exige que o repositório público e o proprietário tenham os identificadores originais. A versão precisa ser estável, mais nova e publicada pelo proprietário como [release imutável](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases). O Mountly baixa o DMG da arquitetura atual pela [API de arquivos de release](https://docs.github.com/en/rest/releases/assets), confere o tamanho, o SHA-256 e a assinatura local do aplicativo e compara os arquivos da imagem com a cópia de trabalho. Essa validação depende da confiança no GitHub e na conta do publicador. A assinatura local, sozinha, não identifica o autor.

A troca só acontece ao sair normalmente, sem montagens, transferências ou envios aguardando recuperação. Se a conferência após a troca falhar, o aplicativo tenta reverter a operação. A verificação acontece antes da próxima abertura e não cobre falhas posteriores de execução. A instalação bem-sucedida remove a versão anterior.

## Como o volume funciona

**Disco local** cria uma imagem virtual durante a sessão. O Mountly envia apenas os setores solicitados pelo serviço de imagens do macOS através de HTTP em `127.0.0.1`. Uma URL aleatória é gerada a cada montagem. Trate essa URL como privada. O processo mantém as estruturas de exFAT ou HFSX e o índice de intervalos, sem gravar uma imagem do tamanho dos arquivos. A montagem usa `diskutil image attach` com `noexec,nodev,nosuid`. No modo de edição, o macOS grava as mudanças em uma camada local persistente com `--shadow`. A confirmação verifica o caminho, a classificação local, a capacidade de ejeção e a proteção de escrita. A disponibilidade do conteúdo depende do Mountly em execução.

**Volume de rede** usa o cliente WebDAV do macOS com uma ponte Swift em `127.0.0.1`, autenticada por sessão. Cada volume tem sua própria fila, conexão e cache. Os volumes aparecem em `~/Volumes/<nome>` e o sistema os identifica como **volumes de rede**. Apps que exigem armazenamento local podem recusá-los. O cliente do sistema pode materializar arquivos inteiros em cache, mesmo quando o adaptador sabe ler por intervalo.

Enquanto o Mountly publica um arquivo, você pode navegar em outras pastas, pesquisar em **Arquivos** e abrir outros arquivos no mesmo volume. Ao mudar de pasta ou de busca, o painel cancela as consultas anteriores que ainda estavam na fila. A pasta que recebe o envio pode mostrar a última listagem completa até a publicação terminar. O acesso ao próprio arquivo em gravação aguarda a operação. Em volumes de rede somente leitura, a navegação pode consultar nomes e tamanhos já em cache durante um download. Se você atualizar a pasta ou a listagem vencer, a consulta aguarda dados novos. O servidor e o Finder ainda podem manter suas próprias filas.

O canal extra de leitura só abre sob demanda. O Mountly mantém a fila normal se houver limite de banda, pouca memória, economia de energia ativa ou outro leitor ocupando a vaga. A confirmação dos envios e as decisões de sincronização continuam consultando o servidor de forma independente. [Ensaios com volumes montados](docs/BUILD.md#navegação-durante-envios).

A extensão [FSKit](https://developer.apple.com/documentation/fskit) de leitura também compila. A versão com extensão requer assinatura, perfis de provisionamento, grupo de Chaves compartilhado e ativação da extensão. A montagem direta em `/Volumes` permanece experimental e sem validação em máquina provisionada. Veja [compilação e distribuição](docs/BUILD.md).

Em SMB e NFS, o painel solicita ao macOS a montagem e a ejeção diretamente. A ponte, o diário de gravação, as cópias offline pelo painel e os limites de banda do Mountly não se aplicam a esses volumes. Valide o acesso no seu servidor antes de habilitar gravação. Se o Finder acusar falha após uma queda, mantenha a cópia local. Confira o destino antes de reenviar. Nos [testes de interrupção](docs/STATUS.md#compilação-27), o servidor SMB recebeu o arquivo inteiro mesmo quando o macOS informou falha ao sincronizar.

#### Fuso do servidor

A partir da compilação 318, se os horários de uma conexão FTP, FTPS ou SFTP aparecem adiantados ou atrasados, abra **Editar → Limites desta conexão → Fuso do servidor**. Escolha **UTC** ou busque a cidade que corresponde à hora usada na listagem. Por exemplo, se o servidor lista 12h17 em UTC, a mesma data aparece às 9h17 em São Paulo. Escolha **Horário deste Mac** para voltar ao padrão.

A opção só muda a interpretação de datas sem fuso. Os arquivos no servidor ficam intactos. O servidor pode informar apenas o minuto ou o dia. Quando a criação original é desconhecida, o volume de rede usa a modificação como referência para o Finder.

#### Escolher o modo FTPS

Use **Adicionar conexão → Protocolo** e escolha o modo informado pelo administrador do servidor. Você pode ajustar a porta em ambos. Perfis salvos como **FTPS** continuam no modo explícito. O Mountly exige TLS tanto para os comandos quanto para os dados. Se a conexão falhar, ele não tenta outro modo. Para usar outro modo, crie uma conexão separada. As pendências continuam vinculadas ao destino e ao protocolo originais.

Se o FTPS recusar a proteção mesmo após o login, confirme com o administrador se o canal de dados também aceita TLS. Para um aviso de certificado, confira o nome usado na conexão e a validade do certificado. A [verificação com servidores locais](docs/BUILD.md#políticas-de-substituição-em-ftp-e-ftps) inclui as duas situações.

#### Escrita em FTP e FTPS

Se outro Mac, uma rotina de sincronização ou outro aplicativo também grava nessa pasta, mantenha **Somente leitura**. Muitos servidores FTP aceitam substituir um arquivo que outro cliente acabou de criar, mesmo quando o Mountly conferiu o nome imediatamente antes de enviar. O TLS protege o transporte e mantém esse comportamento do FTP.

Se o Mountly neste Mac for o único a gravar na pasta, abra **Editar**, desmarque **Somente leitura** e marque **Só o Mountly neste Mac grava nesta pasta**. Essa confirmação também vale para os dois modos FTPS. Ela registra uma escolha sua e não impede outro cliente de escrever no servidor.

Depois de atualizar, conexões antigas com escrita aguardam sua confirmação antes de voltar a montar, inclusive ao iniciar a sessão. Você também pode voltar a **Somente leitura**. A confirmação fica vinculada à conexão, ao protocolo, à conta e ao destino. Confira a pasta de novo ao mudar esses dados. Edições e envios pendentes continuam guardados.

<img src="docs/images/ftp-writer.png" width="368" alt="Confirmação de escrita exclusiva em uma conexão FTP">

#### Conferir uma cópia em SMB ou NFS

Se a conexão cair durante uma gravação, preserve o original. Abra **Detalhes do volume → Conferir uma cópia**. Escolha o arquivo no compartilhamento e a cópia de referência no Mac. Clique em **Conferir conteúdo**. Você pode fechar o menu e voltar depois. Enquanto a leitura estiver ativa, **Ver conferência…** leva ao progresso e ao botão de cancelar. O cancelamento aguarda a chamada em andamento do macOS.

O Mountly abre outra montagem somente para leitura, sem pedir credenciais, e a ejeta ao terminar. Se o servidor recusar uma sessão separada, a comparação fica inconclusiva. O resultado mostra o horário, o tamanho e o SHA-256 de cada arquivo. Passe o ponteiro sobre os valores para ver os bytes exatos e o código completo. A comparação cobre o conteúdo lido naquele momento. Datas, atributos e etiquetas do Finder ficam de fora. Uma diferença pode indicar também uma edição por outra pessoa. Guarde as duas versões para revisão. A conferência nunca reenvia o arquivo.

**Pastas grandes no modo de rede** passam a exibir grupos virtuais de até 2.000 itens quando há mais de 5.000 entradas no modo de compatibilidade. O servidor não é alterado. Os grupos são somente leitura mesmo quando a escrita está habilitada. Seus caminhos são temporários e podem mudar ao remontar ou ao alterar a pasta. Não grave atalhos para esses grupos. A divisão evita enviar uma lista enorme de uma só vez ao cliente do sistema.

**Leituras longas no modo de rede e cópias offline** usam um canal extra por volume, aberto sob demanda. A fila de consulta às pastas continua disponível. No S3 com versão forte, pedidos idênticos da mesma sessão podem compartilhar o fluxo até a saída do primeiro bloco. O WebDAV permite [uma leitura para dois destinos](#salvar-em-dois-destinos). Para não misturar versões, a cópia gerenciada e o preparo do volume de rede WebDAV usam uma resposta contínua. Quando o canal está ocupado, outra cópia grande aguarda sem consultar a origem repetidamente. Cancelar um leitor preserva os demais. O produtor aguarda com até dois blocos à frente do leitor mais rápido e um em preparação. Um leitor atrasado pode acumular até quatro blocos. Se ficar para trás, o S3 retoma pelo trecho que falta. O WebDAV relê o prefixo e confere os bytes. A comparação e a verificação de envios WebDAV também aguardam o canal quando precisam de uma resposta grande. O canal fecha ao terminar. Uma cópia pausada libera a leitura e confere os metadados ao continuar. Em uma leitura contínua com versão forte, o Mountly tenta recuperar uma queda uma vez. No S3, pede o trecho que falta com a versão e o intervalo exatos. No WebDAV, pede o intervalo original e compara o trecho anterior à queda antes de usar o restante da resposta. Assim detecta servidores que reutilizam o identificador depois de mudar os dados já lidos. Gravações não são repetidas automaticamente.

O Mountly descarta sessões ociosas após o intervalo configurado e invalida sessões ao dormir, acordar ou mudar de rede. Leituras interrompidas por troca de sessão podem exigir uma nova tentativa. Uma cópia offline com ponto de retomada mantém os bytes verificados para quando o acesso voltar. O próximo acesso do Finder ou de outro app pode reabrir a conexão. O painel não faz sondagens periódicas.

**Consumo em repouso.** No modo de disco local, o macOS também mantém um processo `diskimagesiod` por imagem nas [medições deste Mac](docs/STATUS.md#compilação-120). Ao conferir a memória no Monitor de Atividade, considere esses processos junto com o Mountly. A memória dos índices pode continuar em uso enquanto a pasta estiver montada. Os testes de [repouso após uma cópia](docs/BUILD.md#repouso-após-ler-um-arquivo) conferem também no servidor se as conexões foram encerradas.

**Cache de leitura em RAM.** Cada sessão guarda até um bloco. A leitura antecipada começa no terceiro pedido consecutivo. Em **Ajustes → Leitura antecipada**, a opção **Adaptativa** mantém o teto de antecipação em 512 KiB para pedidos pequenos. Em discos locais sem limite de banda, seis leituras contíguas de ao menos 512 KiB permitem ampliar a janela até 4 MiB quando a versão é reutilizável e a memória permite. Uma pausa de 120 ms do leitor reinicia a previsão adaptativa. O tempo que o servidor demora para responder fica fora dessa conta. Se a leitura atravessa o fim de um bloco de RAM da mesma versão forte, o Mountly pode aproveitar o prefixo e buscar só o trecho que falta. Esse é o padrão para quem ainda não escolheu um valor. Limites fixos continuam valendo. Saltos, mudança de arquivo ou versão e cancelamento de um pedido de bloco interrompem a sequência. Os volumes do mesmo processo dividem 1/1.024 da RAM física, com mínimo de 4 MiB e máximo de 32 MiB. Os blocos usados há mais tempo saem primeiro. Sob alerta de memória o limite cai para um quarto. No nível crítico o cache é esvaziado e fica desativado até a pressão diminuir. Em **Atividade**, veja os acertos do volume e o uso, limite e pico dos blocos do processo. Os números excluem índices, transferências em curso, originais de edição e dados pendentes. O SSD mostra os blocos gerenciados enquanto o cache está habilitado.

**Cópias grandes no Finder.** O disco local pode reunir pedidos vizinhos da mesma versão em até 8 MiB por leitura, inclusive se chegarem fora de ordem. No modo adaptativo de S3, WebDAV ou SFTP somente leitura, com cache em SSD desligado, o Mountly preserva pedidos de 2 MiB quando os limites permitem. Em SFTP, ele reúne trechos já solicitados antes de abrir o arquivo no servidor. Sem versão forte, cada novo pedido que chega depois de iniciada a transferência fica para a próxima leitura. Em S3 e WebDAV com versão forte, depois de detectar leituras simultâneas com pelo menos 8 ms de espera, o Mountly pode aguardar 0,7 ms pelos trechos contíguos. Uma lacuna continua separada. Em S3 com ETag forte, o volume de leitura conhece a chave exata e pode conferir a versão pelo próprio GET, mesmo depois de descartar o catálogo da RAM. O cache local do macOS pode atender a uma leitura sem consultar o aplicativo.

As leituras de dados do disco local a partir de 256 KiB dividem um orçamento de 8 a 24 MiB por processo. Sob alerta de memória o limite cai para 8 MiB e no nível crítico, para 2 MiB. Uma leitura já admitida pode terminar. Um bloco maior que o novo limite que já estava na fila passa sozinho. Esse orçamento conta os trechos pedidos que estão em trânsito. O uso total também inclui o cache, as cópias do transporte, os arquivos pequenos e a interface. A fila só trabalha quando há pedidos.

Em **Limites desta conexão → RAM para leitura**, use o padrão automático, escolha de 256 KiB a 4 MiB ou desative a retenção de blocos. O teto alcança a antecipação, os blocos em RAM e o par de intervalos opcionais usado na recuperação de versões S3. Na pressão crítica o app libera os blocos e termina apenas as leituras já iniciadas antes de voltar ao modo sequencial. Pedidos explícitos do macOS ainda precisam de memória. O indicador do volume exclui a interface, o índice, as bibliotecas e o cache do próprio sistema. Ele não representa a memória residente do processo.

**Economizar energia na bateria** é opcional. O Mountly acompanha a [fonte de alimentação](https://developer.apple.com/documentation/iokit/iopowersources_h/1810316-iopsgetprovidingpowersourcetype) e as [mudanças do modo de pouca energia](https://developer.apple.com/documentation/foundation/nsnotification/name-swift.struct/nsprocessinfopowerstatedidchange). Na bateria ou nesse modo, a antecipação adaptativa cai para até 512 KiB e os próximos intervalos S3 passam a ser lidos em sequência. Uma janela fixa continua sujeita ao orçamento de RAM. Um único observador atende todos os volumes participantes, sem temporizador.

### Escolher o SSD para o cache

Em **Ajustes → Desempenho → Local do cache → Alterar…**, escolha a pasta de um disco local, confira o caminho e clique em **Criar e usar**. O Mountly cria uma subpasta exclusiva com o nome `Mountly Cache XXXXXXXX.noindex`. Em **Cache no SSD**, escolha o limite. Use apenas discos de confiança. Os blocos podem conter partes dos documentos sem criptografia adicional.

O local escolhido precisa oferecer um identificador de volume, identificadores persistentes de arquivos e uma pasta privativa. O ensaio de ejeção e retorno usa APFS. O Mountly dispensa o cache enquanto o disco estiver fora. As leituras podem usar a memória e a rede. Ao reconectar, a pasta original precisa estar no mesmo caminho. Se o disco for substituído ou a pasta recriada, faça uma nova seleção.

**Usar padrão** volta ao cache interno do Mac. A troca de local preserva a pasta anterior. Para liberar o espaço dela pelo app, limpe o cache antes de trocar de pasta. A opção **Limpar cache de leitura** atua somente no local atual. Edições, originais para recuperação e arquivos fixados continuam no Mac. O caminho da pasta do cache fica fora do backup das configurações.

O cache opcional em disco aceita blocos de S3 e WebDAV com ETag forte. Fica desligado por padrão e tem limite em bytes e de 8.192 blocos por processo. O app confere os bytes de cada bloco junto com a identidade da origem, a versão e a posição. Quando precisa liberar espaço, dá prioridade aos blocos reutilizados recentemente em até metade do cache. Reiniciar zera essa preferência e mantém a verificação dos blocos. Em Ajustes, escolha a validade e a reserva de espaço livre para o cache. A validade é conferida quando um bloco é solicitado e a reserva antes de gravar. Não há varredura em repouso. A reserva limita apenas novas gravações de cache. Desativar o cache interrompe o uso. Para remover o conteúdo, use **Ajustes → Avançado → Limpar cache de leitura**. O cache não garante acesso offline.

## Segurança das alterações

- O perfil começa em somente leitura. Ao habilitar escrita, use um destino descartável até verificar seus aplicativos. Não há garantia de salvamento atômico ou trava entre computadores. Bancos, máquinas virtuais, bibliotecas Fotos e edição concorrente não são suportados.
- A ponte preserva a cópia local e um diário SQLite de cada envio que recebe. Se a transferência falhar, abra **Transferências** e escolha **Salvar cópia** em um destino novo. Arquivos parciais podem estar incompletos. Para uma pendência completa, **Enviar com novo nome** cria uma cópia no servidor sem tocar no destino anterior. Compare as versões antes de mover a pendência para o Lixo.
- O app reserva os caminhos de origem e destino em cada operação de escrita. Dentro de um mesmo processo, outra conexão para o mesmo servidor, porta, bucket e caminho não pode alterá-los enquanto a reserva estiver ativa. Caminhos sobrepostos também ficam protegidos. Uma nova tentativa exige verificar o estado atual.
- No disco de edição e no volume de rede do Mountly, a confirmação do envio exige reler o conteúdo remoto e conferir o SHA-256 dos dados enviados. Se o servidor aceitar a gravação mas a conferência falhar, verifique o diário antes de repetir. Contas que permitem gravar e proíbem a leitura não conseguem confirmar a publicação.
- **[FTP e FTPS exigem um único escritor por pasta](#escrita-em-ftp-e-ftps).** Nos servidores de teste, a operação de renomear substituiu um destino ocupado. O Mountly agora exige uma listagem completa e recente antes de renomear e recusa um nome ocupado. Ainda há um intervalo entre essa consulta e a renomeação. Para pastas com outros aplicativos ou computadores gravando, mantenha o modo somente leitura.
- Nos envios em FTP e FTPS, uma interrupção na consulta inicial de nomes permite uma nova leitura do caminho antes da primeira alteração remota. A troca de sessão e o cancelamento impedem essa nova consulta. Se o servidor já puder ter recebido um comando de escrita, [confira a pendência](docs/RECOVERY.md) antes de tentar enviar de novo.
- Em SFTP, FTP e FTPS, os clientes a partir da RC3 criam uma pasta de reserva por operação e nome. A escrita requer permissão para criar, listar e remover pastas. Uma disputa pode suspender os dois envios. A proteção depende de listagens atualizadas e de todos os escritores cooperarem. Uma reserva abandonada continua bloqueando o nome até ser verificada. Consulte o [guia de recuperação](docs/RECOVERY.md).
- Quando a sessão muda por suspensão, retorno ou troca de rede, o app interrompe as próximas etapas da gravação e pausa o envio automático que estiver ocupado ou com arquivos na fila. Uma operação já recebida pelo servidor pode terminar. Verifique o destino e as pendências antes de retomar.
- SFTP, FTP, FTPS e WebDAV enviam primeiro um arquivo temporário e conferem seu tamanho e conteúdo. Ao substituir, conferem também o destino e os bytes que foram movidos para o backup. Antes da renomeação final conferem de novo os bytes do temporário. A versão anterior fica no servidor com nome `Mountly-backup-<id>`, inclusive se estava vazia. Arquivos `.partial` sem confirmação permanecem para [revisão](docs/RECOVERY.md#após-suspensão-queda-de-rede-ou-edição-em-outro-mac). Verifique o conteúdo antes de excluir qualquer cópia. Essas conferências acrescentam tráfego e tempo em arquivos grandes. Outro computador ainda pode gravar no intervalo entre a última conferência e a renomeação. Prefira um único escritor por arquivo.
- S3 e WebDAV exigem que as leituras com ETag forte recebam o identificador esperado, inclusive no primeiro intervalo. Antes de [mover ou apagar no S3](#mover-ou-apagar-no-s3), confira o espaço local e as permissões da conexão.
- Para arquivos sem identificador forte, a cópia offline exige uma segunda leitura para conferir o conteúdo. Uma leitura direta pelo Finder em modo de rede ou de somente leitura não oferece uma fotografia imutável de um arquivo que esteja sendo alterado externamente.
- O diário fica em `~/Library/Application Support/Mountly/Pending`. Limpar o cache de leitura não apaga dados pendentes. Cópias locais usam as permissões do usuário e não contam com criptografia adicional do app.
- As credenciais fornecidas ao Mountly ficam nas Chaves do macOS. O rclone mantém as próprias credenciais. A lista de perfis guarda nome, protocolo, identificador e preferências de montagem. Não há conta Mountly, telemetria ou sincronização geral em segundo plano.
- No modo de rede, alterações externas podem levar até a revalidação do diretório e a atualização do cache do Finder para aparecer. Os ajustes de cache, banda e ociosidade valem para a próxima montagem em modo de compatibilidade.

## Engenharia

[Laboratório com clientes Linux no Docker](docs/BUILD.md#clientes-linux-no-docker) para testar disputas, quedas de rede e recuperação sem o servidor nos seis protocolos de gravação direta.

Consulte [resultados e escopo](docs/STATUS.md), [instruções de teste e assinatura](docs/BUILD.md) e [licenças de terceiros](docs/DEPENDENCIES.md). A pasta `Sources/MountCore` contém os adaptadores, o cache, a ponte e o diário. `Sources/VolumeExtension` contém o módulo FSKit. `Sources/CMount` expõe a biblioteca de transporte ao Swift sem passar segredos pela linha de comando.
