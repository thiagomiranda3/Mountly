# Mountly · Backlog

**Meta para a 1.0** — editar documentos comuns no Finder, trabalhar offline e conciliar o disco com o servidor sem perder alterações locais ou sobrescrever outra versão silenciosamente. Manter o app na barra de menus, sem driver adicional ou conta paga da Apple.

**Situação da 1.0.0-rc.3** — A comparação, a resolução de conflitos e a recuperação estão disponíveis. O envio automático continua opcional. Os [resultados e a matriz de protocolos](STATUS.md) registram o que foi testado. Veja também o [guia de recuperação](RECOVERY.md).

**Para promover a versão estável**, concluir os itens de campo de M10 e M11 no [roteiro em dois Macs](BUILD.md#verificação-em-dois-macs). Os testes locais usaram processos e discos independentes no mesmo computador, pausa do processo durante a publicação, notificações locais, invalidação das sessões e cortes nas conexões de teste. Falta observar dois Macs, o retorno de uma suspensão do sistema e a troca real de rede. Não há propagação automática de exclusões nem garantia de bloqueio distribuído.

P0 cobre a segurança da escrita bidirecional. P1 bloqueia a versão estável. P2 fica para depois. Os títulos 0.8 e 0.9 identificam etapas do plano incorporadas à candidata.

## 0.8 · Comparar e recuperar antes de alterar

- [x] **M01 · P0 · Registrar a última versão comum.** Guardar por conexão e caminho a identidade do destino, a versão remota e a referência local confirmada. Migrar discos da 0.7.0 sem descartar originais, rascunhos ou pendências. Uma interrupção na migração deve permitir reabrir o estado anterior.
- [x] **M02 · P0 · Proteger edições parciais.** Fixar os bytes originais necessários ou recusar a leitura se a versão ficar incerta. Testar uma edição de sete bytes em 4 MiB seguida de troca remota antes do primeiro envio, com e sem preparação offline. Nunca devolver silenciosamente uma mistura das duas versões.
- [x] **M03 · P0 · Persistir a fila.** Registrar alterações aguardando envio e distinguir rascunhos, operações em curso, confirmações e conflitos. Após falha, ejeção ou reinício, recuperar a lista sem publicar rascunhos privados nem repetir uma gravação de resultado incerto. Se eventos se perderem, oferecer uma revisão completa.
- [x] **M04 · P0 · Comparar sem gravar.** Após M01, implementar **Verificar alterações no servidor**. Comparar a referência comum, o disco e o servidor. Apresentar o plano da tabela abaixo com caminhos, tamanhos e motivos. O teste deve confirmar zero gravações nos dois lados durante a comparação.

| Desde a última versão comum | Ação proposta |
|---|---|
| Só o Mac criou ou editou | Manter para envio conforme a preferência da conexão |
| Só o servidor criou ou editou | Propor receber, conferindo novamente antes de aplicar |
| Ambos chegaram ao mesmo conteúdo | Atualizar a referência sem retransmitir |
| Ambos editaram de forma diferente | Preservar as duas versões e pedir uma decisão |
| Um lado excluiu ou renomeou | Mostrar a operação separadamente e pedir confirmação antes de remover qualquer versão |
| Listagem incompleta, sem acesso ou versão incerta | Interromper a conciliação daquele item. Nunca interpretar falha como exclusão |

## 0.9 · Receber mudanças com segurança

- [x] **M05 · P0 · Atualizar o disco sem corromper o índice.** Depende de M01–M04. Aplicar mudanças por operações de arquivo no volume montado ou preparar uma nova imagem com troca reversível. Nunca associar o `writes.shadow` antigo a um novo mapa de setores. Testar mudança de tamanho, movimentação de pastas e falha no meio da aplicação. Permitir remontagem controlada quando necessária.
- [x] **M06 · P0 · Resolver conflitos.** Oferecer manter ambas, manter a local ou receber a remota, com prévia e cópia recuperável. Revalidar a escolha se outra edição ocorrer enquanto a janela estiver aberta. Testar também arquivos abertos, edição contra exclusão e nomes que colidem no exFAT.
- [x] **M07 · P1 · Detectar mudanças remotas sob demanda.** Começar pelo comando manual. Oferecer verificação ao montar ou reconectar e aproveitar notificações remotas quando disponíveis. Sem sinal do servidor, mostrar a última verificação. Em repouso, o padrão deve dispensar consultas periódicas e varreduras completas.
- [x] **M08 · P1 · Tratar operações do Finder.** Cobrir salvamento por substituição, arquivos vazios, pastas vazias, renomeação, movimentação em lote, nomes acentuados e pacotes de documentos. Uma pausa de três segundos não garante que o editor terminou. Encaminhar operações ambíguas para revisão. Manter exclusão remota automática desligada.
- [x] **M09 · P1 · Tornar o estado visível.** Mostrar no menu a última verificação, fila, conflitos, espaço usado e próximo passo. Permitir pausar, cancelar e retomar sem incluir edições privadas. Testar em português e inglês, inclusive com a rede indisponível.

## 1.0 · Critérios de lançamento

- [ ] **M10 · P1 · Validar cada protocolo.** Executar o fluxo completo em SFTP, FTP, FTPS, WebDAV e S3, incluindo um serviço S3 além do MinIO. Cobrir mudanças de mesmo tamanho e data, duas máquinas, envio interrompido e resposta perdida após gravação. Publicar uma matriz de capacidades. Restringir à revisão manual operações sem garantias suficientes.
- [ ] **M11 · P1 · Recuperar o disco e controlar espaço.** Simular encerramento abrupto com disco montado, volume ocupado, SSD cheio, suspensão, troca de rede e credencial expirada. Garantir que o usuário consiga localizar e exportar edições. Separar cache descartável de originais necessários. Oferecer limpeza segura dos temporários e backups.
- [x] **M12 · P1 · Medir desempenho e autonomia.** Repetir a [bateria de desempenho](BUILD.md) com 1, 5 e 10 volumes, 100 mil entradas e arquivos grandes. Medir tempo de montagem, latência de abertura, vazão, pico de memória e consumo após 30 minutos em repouso. Comparar com a 0.7.0 nas mesmas condições e investigar regressões. Confirmar ausência de consultas periódicas com filas vazias.
- [x] **M13 · P1 · Validar atualização e distribuição.** Automatizar os testes reproduzíveis em macOS e documentar os que exigem sessão gráfica. Verificar instalação limpa, atualização da 0.7.0, retorno à versão anterior com cópia preservada, permissões, proteção de segredos nos logs, DMG e ZIP. Publicar guia de recuperação, limites conhecidos e resultados antes de promover a versão estável.

- [x] **M10 e M11 · Simulação local em processos separados.** Criar e substituir o mesmo nome, reter a versão divergente após a retomada e verificar os diários depois de encerrar os dois clientes. Cortar os cinco transportes durante o envio, invalidar a sessão antes da publicação e interromper o SFTP após cada renomeação. Consulte os [resultados da RC3](STATUS.md).

## Casos de campo após a rodada de integridade

- [x] **M10 · FTPS implícito.** [Seleção do modo e porta](../README.md#escolher-o-modo-ftps), acesso em leitura, gravação opcional, TLS obrigatório para controle e dados e identificação separada das pendências. [Teste local](BUILD.md#ftps-explícito-e-implícito) com certificado temporário.
- [ ] **M10 · Escritores externos.** O servidor FTP e os dois servidores FTPS do laboratório substituíram o destino em uma renomeação direta. O Mountly [revalida o nome, a origem e a cópia anterior](STATUS.md#compilação-37). O temporário precisa passar na conferência de conteúdo antes de ocupar o nome final. As seis conexões preservaram as edições no ensaio local com escritor externo. Repetir a disputa por criação e substituição a partir de dois computadores, incluindo clientes que ignoram as reservas do Mountly e caminhos alternativos para o mesmo servidor. Alterar o destino entre a última conferência e a publicação. Confirmar se o destino aceita as condições HTTP e se o servidor FTP permite substituir um nome durante a renomeação. Verificar a recuperação das duas versões. Documentar por protocolo quando é necessário limitar a escrita a um cliente.
- [ ] **M10 · S3 comercial.** Exercitar uma cópia grande, um multipart interrompido, uma resposta perdida e a mudança externa entre cópia e remoção. Conferir o histórico de versões em um bucket de teste com versionamento habilitado.
- [x] **M10 · Escrita em compartilhamentos nativos.** [SMB e NFSv3](STATUS.md#compilação-27) passaram pela interrupção de transporte durante gravação em servidores locais, com conferência após remontar e no servidor. No SMB, o Mac sinalizou falha mesmo com todos os bytes no servidor.
- [x] **M10 · Conferência após escrita incerta.** [Conferir uma cópia](../README.md#conferir-uma-cópia-em-smb-ou-nfs) abre outra montagem, compara o conteúdo em leitura e preserva os dois arquivos. [Testes em SMB e NFSv3](STATUS.md#compilação-28) cobrem interrupção, cancelamento, divergência e saída abrupta.
- [ ] **M10 · Outros adaptadores.** Repetir em equipamento NAS com autenticação e em NFSv4. Validar a expiração de acesso e leituras interrompidas com contas de teste de Google Drive, Dropbox e OneDrive.
- [ ] **M11 · Retorno à rede.** Suspender e acordar o Mac com arquivos abertos, trocar de rede e testar um destino que reaparece com estado antigo. Confirmar que o diário permite exportar os bytes antes de qualquer nova tentativa.

## Depois da 1.0 · P2

- [x] **M14** — escolher arquivos e subpastas do índice original para [uso offline](../README.md#trabalhar-sem-internet) no disco editável com leitura sob demanda.
- [x] **M15 · Controlar o tamanho do índice.** O limite restante alcança os leitores S3, FTP, FTPS, SFTP, WebDAV e rclone. [Medições com 100 mil entradas](STATUS.md) sustentam manter o teto de 200 mil por disco e 150 mil por pasta S3 por enquanto. O custo do índice e as respostas não paginadas de até 32 MiB continuam relevantes. WebDAV passou a processar as respostas individualmente.
- [x] **M16 · Avaliar escrita pelo rclone.** Duas corridas de criação no [laboratório WebDAV](BUILD.md#remotos-do-rclone) perderam a versão do outro escritor com o rclone 1.76.1. Manter os remotos genéricos em leitura. Exigir proteção na publicação e teste por adaptador para mudar a decisão. SMB e NFS continuam nativos.

Bancos de dados, máquinas virtuais, bibliotecas do Fotos e edição simultânea com bloqueio distribuído ficam fora do escopo proposto para a 1.0.

## Melhorias propostas após a RC3

Priorizar a integridade e o laboratório de falhas. A versão de entrega dos itens abaixo continua em aberto. Os critérios de lançamento de M10 e M11 permanecem válidos.

### Integridade e recuperação

- [x] **M17 · Automatizar um laboratório de falhas.** [Sequência com duas instâncias](BUILD.md#laboratório-de-versões), 2.000 operações e 48 interrupções combinadas na semente 81173. Verificador independente conferiu 836 versões, 215 exclusões, 197 edições locais em conflito, os diários e as exportações. Sem novo PUT após a perda da resposta.
- [x] **M18 · Interromper cada etapa da gravação.** [66 interrupções em cinco protocolos](BUILD.md#encerramento-durante-a-gravação) e [oito estados de perda simulada em disco](BUILD.md#perda-simulada-de-gravações-locais), incluindo transação SQLite interrompida e remontagem. Cópia local independente para dados recuperáveis, sem reapresentar gravação ambígua ao servidor. O ensaio simula danos em dados descartáveis. Os testes físicos continuam em M11.
- [x] **M19 · Recuperar reservas abandonadas.** [Inspeção e liberação manual](RECOVERY.md#após-suspensão-queda-de-rede-ou-edição-em-outro-mac) exigem o diário no Mac de origem e uma nova conferência após a confirmação. Reservas estrangeiras, ocupadas, antigas ou alteradas ficam preservadas. Os casos físicos de M10 e M11 continuam pendentes.
- [ ] **M20 · Detectar corrupção local.** A conferência do conteúdo pendente antes de reenviar já está em M38. O cache de leitura também recusa blocos trocados de posição. M20 já confere novas gravações do índice, do histórico de versões, do ponto de montagem e da fila de revisão. Novos discos também verificam os originais em blocos ao ler. O diário SQLite tem validação estrutural e soma por registro. Os bytes preparados são conferidos antes do envio. A ejeção pelo app e a reabertura conferem `writes.shadow` com SHA-256. Testamos truncamento e alteração de um byte. Sem confirmação de ejeção, o envio automático exige revisão. A troca e o truncamento do arquivo de alterações durante o uso interrompem a publicação ao conferir o disco. Uma mudança com tamanho e data idênticos após a confirmação dos itens é recusada, com indicação de caminho e sem reenvio dos bytes suspeitos. O envio automático [inicia a conferência no evento](STATUS.md#compilação-24) e bloqueia uma troca silenciosa de bytes até mesmo com mesmo tamanho, data e identificador do arquivo. A [conferência com uma referência independente](../README.md#conferir-a-edição-com-o-original) cobre diferenças anteriores à primeira leitura no envio manual. Para edições feitas diretamente por outros aplicativos sem uma referência independente, continua impossível distinguir uma gravação incorreta de uma mudança legítima.
- [x] **M21 · Manter histórico de versões.** O [catálogo](RECOVERY.md) compara conteúdo e atributos, exporta e exige uma cópia independente antes da limpeza. Os envios manuais e automáticos retêm as versões nos cinco protocolos. O histórico de rascunhos é opcional e captura por eventos após 3 s. O teste offline apagou um arquivo original e um novo rascunho com duas versões e recuperou os três conteúdos sem rede. Permanecem os limites documentados para arquivos ainda não capturados, pacotes e eventos perdidos. Versões nativas do S3 em M59.

### Cópia do S3 para uma pasta local pelo Finder

Na RC3, o Finder controla a gravação no destino de **⌘C → ⌘V**. O comando **Salvar cópia offline** já usa um temporário e oferece pausa e retomada entre blocos. Validar os dois fluxos separadamente.

**Avanço após a RC3 em M23–M25** — O comando Salvar cópia offline agora verifica os bytes no destino temporário e publica sem sobrescrever. A retomada persistente funciona com identificador forte em S3 e WebDAV. As medições iniciais no Finder usaram 4 MiB. Faltam suspensão, arquivos de 50 GB e a ação completa pelo menu da instalação. [Recuperação](RECOVERY.md#retomar-uma-cópia-offline).

- [x] **M22 · Medir a cópia nativa.** [⌘C e ⌘V pelo Finder](STATUS.md#compilação-18) com 4 MiB e 50 GB, cache frio e repetição na mesma montagem. Zero bytes de conteúdo antes de colar. Medidos os tempos, GETs, memória e alocação dos destinos. As quatro cópias passaram na verificação integral depois da ejeção. O servidor de teste é somente leitura.
- [ ] **M23 · Retomar uma cópia interrompida.** [Teste com encerramento abrupto](BUILD.md#retomada-de-um-arquivo-s3) aprovado em MinIO e Moto, com recusa de versão alterada e de prefixo corrompido. O ensaio local de 50 GB retomou no primeiro byte ausente e passou na comparação integral. Repetir em campo com queda de rede, suspensão, troca de Wi-Fi e reinício do Mac. Persistir o progresso confirmado quando houver controle da transferência. Revalidar a versão do objeto e o intervalo exato antes de continuar. Se o objeto mudou ou a versão for incerta, impedir a junção de versões, preservar o parcial separadamente e oferecer reinício seguro.
- [x] **M24 · Verificar o destino antes de concluir.** No comando do Mountly, uma corrida pelo destino durante a retomada preservou as duas cópias em MinIO e Moto. O verificador externo conferiu duas cópias de 50 GB byte a byte. [Ensaios no Finder](STATUS.md#compilação-20) de cancelamento, destino sem espaço, nome existente e substituição remota de mesmo tamanho. A ponte mostra bytes entregues e falhas na origem. A conclusão de ⌘V fica no Finder. O serviço do Mountly permite conferir a cópia completa no destino.
- [x] **M25 · Oferecer uma alternativa quando o Finder limitar a recuperação.** A [tabela de garantias](../README.md#ações-do-mountly-no-finder) distingue a cópia nativa da cópia conferida. A publicação local usa nome novo e a retomada exige uma versão forte. A [cópia pelo serviço instalado](STATUS.md#compilação-19) foi conferida antes e depois de ejetar a demonstração (M50).

### Desempenho e repouso

- [x] **M26 · Adaptar o cache à memória disponível.** Os blocos de leitura compartilham um limite por processo. [Testes](STATUS.md) com 32 clientes e pressão simulada. Definir um orçamento global entre volumes, reduzir o consumo sob pressão e medir acertos, uso de SSD e pico de memória. Preservar originais necessários à edição e arquivos pendentes.
- [x] **M27 · Ajustar a leitura antecipada.** O modo adaptativo já ajusta a janela para leituras contíguas, saltos e pressão de memória. [Ensaio de 1 GiB](STATUS.md) com 260 GETs contra 1.024, sem tráfego extra. [AVPlayer e Quick Look](STATUS.md#compilação-18) medidos em três latências. [Prévias interativas e duas colagens de 256 MiB](STATUS.md#compilação-19) verificadas. O agrupamento respeitou lacunas, cancelamento, limites de memória e troca de sessão.
- [ ] **M28 · Reduzir viagens de rede nas gravações.** O painel e o diagnóstico separam preparação local, pré-condições, publicação e verificação. Testes nos cinco protocolos. Para 12 MiB mais 131 bytes no MinIO, a releitura independente caiu de quatro GETs para um e as 2.000 operações de M17 passaram novamente. No disco de edição WebDAV com ETag entre aspas, a compilação 25 reduziu a substituição de um arquivo de quase 4 MiB para quatro GETs. A [compilação 37](STATUS.md#compilação-37) requer cinco para recusar um temporário alterado durante a conferência do backup. O [teste de ETag repetido](BUILD.md#identificador-repetido-no-webdav) também cobre a gravação pelo volume de rede. Comparar latências em campo e eliminar consultas redundantes sem perder as verificações de versão, conteúdo, backup e confirmação. Repetir M17 a cada otimização.
- [x] **M29 · Prioridade de leitura durante a recuperação de versões.** [Trinta montagens com cinco condições de rede](STATUS.md#compilação-29), orçamento de RAM reduzido, banda limitada, pausa e falhas no primeiro e no terceiro bloco. A prioridade reutiliza o canal existente sem pedidos adicionais.
- [ ] **M29 · Paralelizar downloads com limites adaptativos.** A [recuperação de versões S3](../README.md#histórico-no-s3) ajusta a concorrência por latência, limite de banda e memória sem aumentar o número de requisições. Falta medir o impacto sobre o Finder em enlaces reais antes de estender a outros fluxos.
- [ ] **M30 · Ampliar os testes de escala e latência.** O modo convencional interrompe a montagem de um milhão de objetos S3 após 151 páginas sem expor entradas parciais. O [índice opcional](STATUS.md#compilação-32) montou o milhão de objetos e verificou todos os nomes. A [simulação com 80 ms por GET](STATUS.md) recusou uma segunda página interrompida, remontou e conferiu 12.288 nomes em 24 pastas. FTP, WebDAV e SFTP também passaram com 100 mil nomes. A [nova verificação da ponte local](STATUS.md#compilação-26) cobriu 48 montagens com 100 mil itens e seis conexões por montagem. O [erro de primeira leitura](STATUS.md#compilação-33) reapareceu com uma imagem sem rede. A montagem confere as pastas grandes contra o índice antes de informar que estão disponíveis. Repetir em outro Mac e em outra versão do macOS. O [teste de um milhão de arquivos](STATUS.md#compilação-35) passou nas cinco conexões restantes. A [reabertura após expiração](STATUS.md#compilação-36) levou de 85 a 250 ms com consulta individual em uma pasta de um milhão de itens. Falta medir perda de pacotes em enlaces reais. Medir montagem, listagem, abertura, cópia e memória. Verificar recusa explícita ao exceder limites, sem apresentar listagens parciais como completas.
- [x] **M31 · Manter CPU próxima de zero em repouso.** [Medição](STATUS.md) de 24 volumes SFTP em 1.859,75 s, metade com envio automático. CPU de 0,0746% de um núcleo e zero requisições remotas. Abertura explícita e prévias medidas à parte em M48. A repetição de M65 separou o uso de memória por categoria.

### Experiência no Mac

- [x] **M32 · Estado por arquivo.** [Serviços e extensão Finder Sync](../README.md#estado-dos-arquivos-no-finder) com original offline, edição pendente, transferência, conflito e erro de leitura. A extensão recebe apenas o estado dos caminhos exibidos, com limite de memória e invalidação por eventos.
- [ ] **M32 · Verificação no Finder com a extensão ativada.** [Roteiro de campo](BUILD.md#indicadores-no-finder) em uma sessão com a extensão habilitada pelo usuário. Confirmar ícones e remoção em janelas e diálogos, troca de pasta, ejeção e retorno. Medir consumo e tráfego com muitas miniaturas.
- [x] **M33 · Reunir as opções de recuperação.** A [central por volume](RECOVERY.md) reúne pendências, histórico do disco de edição e consulta de versões no S3, inclusive por caminho de arquivo excluído. Restauração sob nome novo. Uma cópia parcial fica sinalizada para revisão.
- [x] **M34 · Mostrar transferências e velocidade.** O painel cobre cópias, preparação offline, envios pela ponte e publicação manual, automática ou após conflito no disco de edição. O resumo por volume agrega taxas recentes e estima o tempo dos trabalhos simultâneos. [Leituras do macOS](STATUS.md#compilação-18) mostram bytes e taxa por arquivo e por volume. Controles e estimativas de conclusão permanecem com o responsável pela transferência. Só o Finder vê a conclusão de ⌘V.
- [ ] **M35 · Reconectar após suspensão ou mudança de rede.** Interrupção por troca de sessão e retomada após indisponibilidade e HTTP 403 testadas em WebDAV local. A expiração de uma sessão STS real passou em M62. [A sessão invalidada](STATUS.md#compilação-37) também deixa o original no backup e preserva a reserva para revisão quando a troca de nomes já começou. Falta a suspensão física. Reabrir a sessão sob demanda, validar a identidade do destino e a versão dos arquivos antes de continuar leituras. Manter gravações sem confirmação em revisão. Testar o retorno offline e com credenciais expiradas.
- [x] **M36 · Diagnosticar a saúde de cada volume.** [Saúde do volume](../README.md#saúde-do-volume) mostra comunicação, falhas, primeiro byte, pendências, reservas locais e espaço no Mac nas conexões com transporte do Mountly. Inclui relatório sem identificação. SMB e NFS são gerenciados pelo macOS.

- [x] **M37 · Corrigir a oscilação da barra de rolagem ao expandir “Connection limits”.**
  - **Implementação após a RC3** — Altura estável e transição sem animação. A transição do formulário foi medida em um painel de teste com barras permanentes, três dimensões, cinco protocolos e dois idiomas. [Resultados e limites](STATUS.md).
  - **Como reproduzir** — No menu do Mountly, clique em **Adicionar conexão**. Na janela **Nova conexão**, clique em **Limites desta conexão** (*Connection limits*) e observe a barra de rolagem durante a animação de abertura.
  - **Comportamento relatado** — A barra de rolagem aparece e desaparece repetidamente enquanto as opções se expandem, fazendo o formulário piscar.
  - **Critério de aceite** — A seção deve expandir e recolher sem oscilações ou saltos no formulário. Quando o conteúdo ultrapassar a altura disponível, todas as opções devem ficar acessíveis por rolagem. Validar também com a janela perto do limite em que a rolagem passa a ser necessária.

## Melhorias adicionais para volumes e transferências

**Cinco prioridades sugeridas antes da 1.0**, em conjunto com o laboratório de falhas de M17

1. Recuperar pendências somente no destino original (M38, implementado).
2. Preservar metadados do S3 e do macOS (M39 e M40).
3. Retomar transferências em lote (M41, implementado para downloads de pastas).
4. Conter alterações em massa (M42).
5. Reduzir acessos desnecessários do macOS (M48).

São propostas de priorização. Os critérios de lançamento de M10 e M11 permanecem válidos.

### Integridade dos arquivos e do destino

- [x] **M38 · Vincular cada pendência ao destino original.** Falha reproduzida no fluxo de recuperação de rede com S3 em loopback e corrigida após a RC3. [Resultados](STATUS.md). Interromper um envio para A, ejetar, reconfigurar o mesmo perfil para B e tentar recuperar a pendência. Confirmar que nenhum byte é enviado a B. Validar protocolo, servidor, porta, conta, região, bucket e pasta aplicáveis, inclusive após reiniciar. Se faltar identificação em um diário antigo, preservar a exportação local e bloquear o reenvio incerto.
- [x] **M39 · Preservar metadados do S3.** Substituição, multipart e cópia durante a movimentação validados no MinIO, Moto e rclone para tipo, idioma, cache, tags e campos personalizados. [Permissões e limites](../README.md#metadados-no-s3).
- [x] **M40 · Preservar metadados do macOS.** [Pacote do Mac](../README.md#transportar-arquivos-com-atributos-do-mac) opcional com datas, atributos, etiquetas e bifurcação de recursos. Testado em todos os cinco protocolos e na revisão do disco ampliado. A cópia verificada simples aproveita a data de modificação disponível. Dono, grupo e ACLs ficam fora do pacote.
- [ ] **M41 · Retomar transferências em lote.** [Cópia de pastas](../README.md#salvar-uma-pasta-offline) implementada e testada com reinício do processo no item 8.000. Falta repetir com reinício físico do Mac. Persistir o estado de cada item. Interromper uma cópia de 10 mil arquivos no item 8.000, reiniciar o Mac e distinguir concluídos, pendentes, incertos e alterados. Revalidar os incertos e retomar sem duplicar arquivos ou sobrescrever mudanças posteriores.
- [x] **M42 · Conter alterações em massa.** Implementado após a RC3 com 32 caminhos distintos em 10 segundos e revisão persistente. Detectar picos de substituições, renomeações ou exclusões. Pausar o envio automático antes de propagar o restante do lote, mostrar os caminhos afetados e permitir revisão. Testar também uma importação legítima. Manter as exclusões remotas automáticas desativadas.
- [x] **M43 · Verificar compatibilidade antes de montar.** A listagem inicial aponta a primeira incompatibilidade de nome, colisão ou limite do volume com caminhos relativos e alternativas, sem alterar os nomes remotos. [Teste de colisão no S3](STATUS.md).

### Desempenho, tráfego e capacidade

- [x] **M44 · Copiar diretamente no servidor.** [Copiar no S3](../README.md#metadados-no-s3) no painel de arquivos da conexão de rede gravável. Publicação condicional, conferência de conteúdo e atributos, aviso de tráfego e recusa se o serviço não suportar a operação. Corrida de criação reproduzida e testada com três serviços.
- [x] **M45 · Compartilhar leituras simultâneas.** Disco local e ponte de rede compartilham intervalos da mesma sessão e versão forte. No fluxo longo da ponte, o leitor precisa entrar antes do primeiro bloco. Cancelamento independente, isolamento de leitores lentos e contagem de GETs com cache frio [testados](STATUS.md).
- [x] **M46 · Priorizar operações interativas.** Canal independente e teste com resposta sintética de 100 GB no WebDAV. [Medições](STATUS.md). Medir a abertura de um documento pequeno e a listagem de pastas durante uma transferência de 100 GB. Reservar capacidade para essas operações e confirmar que a transferência longa continua avançando.
- [x] **M47 · Estimar custos do S3.** [Estimativa local](../README.md#saúde-do-volume) por volume e período dentro da montagem, com tarifas informadas pelo usuário, tentativas, releituras e indicação de custos desconhecidos.
- [ ] **M48 · Controlar acessos do Spotlight, Finder e Quick Look.** O modo oculto é opcional por disco. [Medições](STATUS.md) com listagem, `mdls`, miniatura e leitura explícita em MinIO. [Quarenta minutos com dois discos](STATUS.md#compilação-19), navegação em pastas de 12 mil itens e prévias de quatro formatos no Finder. Nenhum GET de conteúdo durante o repouso. O Spotlight indicou indexação desativada ou estado desconhecido. Falta observar um disco com indexação efetivamente ativa onde o macOS a suporte.
- [x] **M49 · Expandir o espaço virtual de edição.** [Ampliação offline](../README.md#ampliar-um-disco-de-edição) com troca atômica em APFS. Os ensaios cobriram 32 → 64 → 128 GiB, pouca capacidade, cancelamento, interrupção do processo, edição da cópia durante a troca, chegada de novo envio pendente e revisão das alterações após remontar.

### Integração com o Mac e gestão de volumes

- [x] **M50 · Oferecer ações rápidas no Finder.** O [serviço do Finder](../README.md#ações-do-mountly-no-finder) foi localizado no menu real. Seleções de até 256 itens da mesma pasta permitem uma cópia verificada ou preparação offline. A consulta de versão e o link S3 ficam restritos a um único arquivo. No app instalado, o Finder reconheceu o disco local e o comando salvou uma cópia independente da demonstração. Conferimos o arquivo inteiro após a ejeção.
- [x] **M51 · Integrar com o app Atalhos.** O pacote inclui [quatro ações](../README.md#atalhos-do-macos) por perfil. A cópia usa Downloads e exige um nome livre. A ejeção respeita ocupação e pendências. Os testes cobrem os comandos e o empacotamento. Falta validação manual de um fluxo no editor da Apple.
- [x] **M52 · Salvar pastas favoritas.** Implementado após a RC3. Fixar pastas no menu por conexão, preservá-las após remontar e sinalizar quando o caminho mudar ou ficar indisponível.
- [ ] **M53 · Ampliar as regras de montagem automática.** Regras para Wi-Fi, Ethernet e redes sem restrição disponíveis. A regra de VPN observa eventos do macOS e passou em simulação. Falta validar um túnel real e avaliar localização opcional. Explicar qual regra foi acionada. Testar mudanças rápidas e permissão negada, sem montar em destino incerto nem forçar ejeção durante uma gravação.
- [x] **M54 · Oferecer lixeira remota.** [Proteção do Finder](../README.md#proteger-exclusões-de-rede-pelo-finder) e restauração com retenção manual no S3 com histórico e no WebDAV com versão forte. A opção de proteção bloqueia a exclusão por FTP, FTPS e SFTP por falta de operação condicional. Cliente nativo, resposta perdida e mudança da origem cobertos no laboratório.
- [x] **M55 · Comparar duas pastas visualmente.** [Comparar pastas](../README.md#comparar-pastas) no painel, com navegação por nível e SHA-256 sob demanda. Mostrar itens exclusivos, divergentes, idênticos e incertos entre duas pastas locais ou remotas. Permitir conferir conteúdo sob demanda. Uma listagem parcial deve impedir conclusões sobre itens ausentes.
- [x] **M56 · Transferir entre protocolos.** [Copiar para S3](../README.md#copiar-para-s3) com origem SFTP, FTP, FTPS ou WebDAV, prévia, retomada e confirmação do conteúdo. Começar por SFTP → S3. Aplicar os controles de lote de M41, limitar memória e espaço temporário, conferir o destino e preservar a origem. Testar interrupções de ambos os lados.
- [x] **M57 · Fazer backup e restaurar configurações.** [Backup revisável](../README.md#backup-de-configurações) de múltiplos perfis, favoritos, limites, regras de montagem e sete ajustes de desempenho. Cada perfil recebe outra identidade, exige nova configuração de acesso e começa com automações desligadas. Conflitos de nome aparecem antes de salvar.
- [x] **M58 · Oferecer atualização automática opcional pelo GitHub.** [Instalação optativa](../README.md#atualizações) ao sair sem volumes, transferências ou envios pendentes. Testes com repositório público e DMG local descartável, incluindo rejeição de pacote alterado, repetição e reversão em caso de falha na troca. A primeira publicação imutável ainda precisará de conferência de ponta a ponta.

### Recursos avançados do S3

- [x] **M59 · Navegar pelas versões nativas dos objetos.** Integrar a M21 a listagem paginada de versões e marcadores de exclusão. Permitir baixar uma versão específica ou restaurá-la com outro nome, preservando a atual.
- [x] **M60 · Acompanhar restaurações do Glacier.** [Consulta manual](../README.md#restaurar-do-glacier) de estado e validade. Pedidos Standard e Bulk com revisão e confirmação para Glacier e Deep Archive em volumes de rede graváveis com versão imutável. Sem repetição automática nem consultas contínuas.
- [x] **M61 · Configurar a classe de armazenamento.** [Ajuste por conexão](../README.md#classe-de-armazenamento-no-s3), preservação padrão nas substituições, conferência com ETag, avisos e consulta sob demanda. A escolha de novos envios cobre o padrão do bucket e três classes com leitura imediata.
- [x] **M62 · Usar perfis da AWS CLI e renovar credenciais temporárias.** O [perfil opcional](../README.md#perfil-da-aws-cli) verifica a identidade e o proprietário esperado na AWS. Testes com CLI simulada cobrem 16 acessos simultâneos, expiração e troca de conta. O [MinIO emitiu sessões temporárias](STATUS.md#compilação-18) que venceram durante a leitura e o multipart. Dois diários sobreviveram ao reinício sem repetir uma conclusão incerta.
- [x] **M63 · Gerenciar envios multipart abandonados.** [Lista e revisão individual](../README.md#envios-multipart-incompletos) com partes, idade, espaço, identificação pelo diário e bloqueio de envios ativos ou desconhecidos. Dois clientes simulados no mesmo Mac. A validação física continua em M10.
- [x] **M64 · Respeitar o S3 Object Lock.** [Proteções visíveis](../README.md#object-lock-no-s3) bloqueiam substituição, cópia interna, movimentação e exclusão. Testes com preservação legal e retenção GOVERNANCE no Moto. As políticas e as permissões do servidor continuam determinantes.


### Acompanhamento do consumo de memória

- [x] **M65 · Explicar a variação de memória em repouso.** Nos [seis ciclos de 24 volumes](STATUS.md) a pequena alta de RSS acompanhou as páginas residentes do heap. A alocação após ejetar ficou em 13,3 MiB. Na última meia hora houve zero requisições e zero bytes. [Reprodução](BUILD.md) com pressão simulada no cache e contadores de memória.

## Recomendações adicionais · 28 de dezembro de 2026

As oito propostas abaixo ampliam recursos que já existem em parte. Uma função que depende de um servidor ou de software externo deve informar os limites antes de alterar dados.

- [x] **M66 · Reter blocos acessados com frequência.** O cache SSD promove um bloco após reutilização conferida e protege até metade do orçamento e das entradas. Os testes cobrem 120 leituras sequenciais em cache de quatro blocos, mudança do conjunto ativo, versão trocada, reinício, corrupção, limpeza e redução do limite. As preferências de uso ficam na memória. Nenhum arquivo é atualizado a cada acerto.
- [x] **M67 · Transferir pelo servidor entre conexões.** [Cópia entre buckets](../README.md#copiar-entre-buckets) da mesma identidade e serviço, com confirmação do tráfego de verificação e destino condicionado a nome novo. MinIO e Moto passaram com metadados, objeto vazio, origem alterada, sessão trocada e cliente concorrente. O cliente Python verificou os dois buckets e a ausência de multipart abandonado. M10 continua aberto para o serviço comercial.
- [x] **M68 · Compartilhar transferências idênticas.** [Cópia para dois destinos](../README.md#salvar-em-dois-destinos) no S3 e WebDAV com versão forte e mesma sessão. Um GET para as duas cópias de 4 MiB no caso normal. Controle independente, leitura lenta, destino ocupado, troca de origem, orçamento reduzido e verificação de ambos os destinos cobertos em laboratório.
- [x] **M69 · Economizar bateria.** Opção por conexão com notificações do macOS, redução da janela adaptativa e dos próximos acessos paralelos. Testes das políticas simuladas na bateria e na tomada, respeito à escolha fixa, compartilhamento e liberação do observador. Sem estimativa de autonomia física.
- [x] **M70 · Consultar o histórico por arquivo.** [Histórico local opcional](../README.md#consultar-o-histórico-de-um-arquivo) com filtro por caminho, período, operação, resultado e referência de conteúdo. Testado com oito escritores, troca de destino, expiração, remoção, banco substituído, limite de 512 eventos e remontagem offline. Separado das pendências e do diagnóstico.
- [x] **M71 · Identificar gargalos.** O painel exibe indícios com duração e contagem por etapa, inclusive rede, cache, disco e envio. Indica amostra insuficiente e não dispara requisições. Com atraso de 360 ms em seis GETs WebDAV, a análise mediu 319 ms em média incluindo a listagem e apontou a espera pela resposta.
- [x] **M72 · Limitar memória por volume.** Orçamentos por sessão para os blocos, a antecipação e as leituras paralelas opcionais. O painel separa uso individual e coletivo. Testes de sete configurações com o volume de demonstração, três sessões em um orçamento de 4 MiB, pressão normal, alerta e crítica, liberação das reservas e limpeza do cache.
- [x] **M73 · Criptografia transparente opcional.** [rclone crypt](../README.md#volumes-rclone-crypt) em leitura, sem segredos do remoto no Mountly. Disco local real, cinco intervalos, transferência contínua, inatividade, exportação independente pelo rclone e recusa de escrita verificados. O guia descreve o que fica legível no Mac.

## Integridade da configuração · 29 de dezembro de 2026

- [x] **M74 · Preservar a lista de conexões.** [Recuperação pelo menu](../README.md#recuperar-a-lista-de-conexões) com registro local de revisão, recusa de editores desatualizados, proteção contra duplicatas e exportação conferida. Testado com três encerramentos abruptos durante uma alteração, conflitos entre instâncias e dano no registro local.

Os testes físicos pendentes de M10 e M11 continuam como critérios para a versão estável. Não usar dados pessoais para simular falhas destrutivas.

## Escala no Finder · 29 de dezembro de 2026

- [x] **M75 · Montar um milhão de objetos S3 com memória limitada.** [Índice temporário de leitura](../README.md#catálogos-grandes-no-s3), validação de cada página, grupos opcionais no Finder, busca sem rede, confirmação de versão na cópia e cancelamento. Medições com o disco montado, em pasta única e em 245 grupos. A busca e as ações usam as chaves originais.

- [x] **M76 · Recusar listagens cortadas ou de outra consulta.** [Laboratório de falhas](BUILD.md#listagens-interrompidas-e-primeira-abertura-de-pastas-grandes) em SFTP, FTP, FTPS explícito e implícito, WebDAV e S3. Verificar também o conteúdo de uma cópia depois da ejeção.
- [x] **M77 · Conferir as listas do disco local.** Validar o primeiro acesso a pastas grandes da imagem de leitura e comparar duas enumerações independentes nas revisões, comparações, ampliações e antes de concluir uma cópia de pasta. Rejeitar sumiço, renomeação ou troca do diretório durante a conferência.

## Conferência de conteúdo e catálogos · 29 de dezembro de 2026

- [x] **M78 · Conferir uma edição com originais independentes.** [Arquivo, pasta, SHA-256 ou lista](BUILD.md#conferência-com-o-original). Validar a seleção inteira antes de solicitar a confirmação, manter a verificação até a publicação e dispensar o armazenamento dos caminhos de origem.

- [x] **M79 · Ampliar o índice para SFTP, FTP, FTPS e WebDAV.** [Discos com um milhão de arquivos](STATUS.md#compilação-35) em cada protocolo. Conferir as respostas em blocos, recusar listagem parcial e validar uma nova consulta depois de expirar a anterior.
- [x] **M80 · Evitar reler uma pasta gigante após o repouso.** A [consulta individual](STATUS.md#compilação-36) abrange SFTP, FTP, FTPS explícito e implícito e WebDAV. A confirmação de um arquivo não renova a pasta. Testes com alteração de versão, respostas inválidas e servidores sem o recurso.

- [x] **M81 · Evitar a publicação e a remoção de temporários alterados por terceiros.** [Reprodução e correção](STATUS.md#compilação-37) em SFTP, FTP, nos dois modos FTPS e em WebDAV. Preservar a edição local e não desfazer uma renomeação alheia ou sem confirmação.
- [x] **M82 · Recuperar a versão anterior a partir da pendência.** [Exportação do backup com tamanho e SHA-256](STATUS.md#compilação-38) em SFTP, FTP, FTPS e WebDAV. O destino local precisa estar livre. A bateria recuperou os bytes anteriores em 25 interrupções.
- [x] **M83 · Manter a tela de recuperação leve com muitas pendências.** [Lista em páginas](STATUS.md#compilação-39) com até 12 diários carregados fora da thread da interface. Zero reaberturas em 12 atualizações de progresso. Uma atualização manual relê a página mesmo sem mudar o total.
- [ ] **M84 · Proteger conexões quando a pasta de pendências fica indisponível.** Uma pasta sem acesso fez o app informar zero e permitiu remover o perfil de laboratório. Interromper ações que dependem da ausência de pendências, informar o erro e conferir a retomada após recuperar o acesso.
