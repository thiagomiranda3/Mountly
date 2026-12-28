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

- [ ] **M10 · Escritores externos.** Repetir a disputa por criação e substituição a partir de dois computadores, incluindo clientes que ignoram as reservas do Mountly e caminhos alternativos para o mesmo servidor. Alterar o destino entre a última conferência e a publicação. Confirmar se o destino aceita as condições HTTP e se o servidor FTP permite substituir um nome durante a renomeação. Verificar a recuperação das duas versões. Documentar por protocolo quando é necessário limitar a escrita a um cliente.
- [ ] **M10 · S3 comercial.** Exercitar uma cópia grande, um multipart interrompido, uma resposta perdida e a mudança externa entre cópia e remoção. Conferir o histórico de versões em um bucket de teste com versionamento habilitado.
- [ ] **M10 · Outros adaptadores.** Exercitar SMB e NFS com servidores de teste reais e perda de conexão durante gravação. Validar a expiração de acesso e leituras interrompidas com contas de teste de Google Drive, Dropbox e OneDrive.
- [ ] **M11 · Retorno à rede.** Suspender e acordar o Mac com arquivos abertos, trocar de rede e testar um destino que reaparece com estado antigo. Confirmar que o diário permite exportar os bytes antes de qualquer nova tentativa.

## Depois da 1.0 · P2

- [ ] **M14** — escolher arquivos e subpastas offline sem baixar o volume inteiro.
- [ ] **M15** — reduzir a indexação inicial em coleções grandes e avaliar a expansão dos limites atuais.
- [ ] **M16** — avaliar escrita em remotos do rclone. Manter SMB e NFS com os clientes nativos enquanto isso.

Bancos de dados, máquinas virtuais, bibliotecas do Fotos e edição simultânea com bloqueio distribuído ficam fora do escopo proposto para a 1.0.

## Melhorias propostas após a RC3

Priorizar a integridade e o laboratório de falhas. A versão de entrega dos itens abaixo continua em aberto. Os critérios de lançamento de M10 e M11 permanecem válidos.

### Integridade e recuperação

- [ ] **M17 · Automatizar um laboratório de falhas.** Ampliar o [ensaio de dois processos](BUILD.md#dois-processos-e-falhas-durante-a-publicação) para milhares de criações, edições, cópias, renomeações e exclusões concorrentes. Sortear quedas, pausas, reinícios e falta de espaço. Registrar a semente e a sequência de operações para reproduzir cada falha. Manter uma referência independente dos conteúdos esperados. Ao final de cada execução, localizar e conferir byte a byte todas as versões que deveriam sobreviver. Incluir uma bateria curta na integração contínua e rodadas longas de regressão.
- [ ] **M18 · Interromper cada etapa da gravação.** Encerrar o processo antes e depois de persistir o diário, enviar o temporário, mover o original, publicar, verificar e confirmar. Simular também perda de energia em ambiente descartável. Após reiniciar, localizar o original e a edição, restaurar o nome ausente apenas se for seguro e impedir a repetição de um envio ambíguo.
- [ ] **M19 · Recuperar reservas abandonadas.** Identificar o caminho, a operação e o responsável pela reserva. Diferenciar um cliente parado de um encerrado. Nunca liberar por idade apenas. Se a propriedade for incerta, preservar a reserva, oferecer cópia com outro nome e orientar a recuperação manual. Testar a volta do primeiro Mac durante a liberação.
- [ ] **M20 · Detectar corrupção local.** Verificar originais, blocos alterados, índice, diário SQLite e conteúdo preparado para envio. Injetar alterações de um byte e truncamentos. Bloquear publicações com conteúdo inconsistente, preservar os dados recuperáveis e indicar quais arquivos precisam de revisão.
- [ ] **M21 · Manter histórico de versões.** Permitir localizar, comparar e restaurar versões anteriores a alterações e exclusões acidentais. Restaurar primeiro com outro nome. Distinguir cópias locais de versões disponíveis no servidor, mostrar o espaço usado e proteger a última cópia recuperável durante a limpeza.

### Cópia do S3 para uma pasta local pelo Finder

Na RC3, o Finder controla a gravação no destino de **⌘C → ⌘V**. O comando **Salvar cópia offline** já usa um temporário e oferece pausa e retomada entre blocos. Validar os dois fluxos separadamente.

- [ ] **M22 · Medir a cópia nativa.** Exercitar ⌘C no volume S3 e ⌘V em uma pasta local, nos modos de disco de leitura, disco de edição e volume de rede. Medir tráfego antes de colar, tempo até os primeiros bytes, memória, cache e espaço temporário com arquivos pequenos e de 50 GB. Verificar leitura progressiva, original remoto intacto e cópia local independente após ejetar. Incluir cache frio e quente.
- [ ] **M23 · Retomar uma cópia interrompida.** Testar queda de rede, suspensão, troca de Wi-Fi e reinício do Mac. Persistir o progresso confirmado quando houver controle da transferência. Revalidar a versão do objeto e o intervalo exato antes de continuar. Se o objeto mudou ou a versão for incerta, impedir a junção de versões, preservar o parcial separadamente e oferecer reinício seguro.
- [ ] **M24 · Verificar o destino antes de concluir.** Identificar quais sinais de erro, progresso e conclusão o Finder fornece ao Mountly e se é possível conferir o arquivo local inteiro. Testar cancelamento, SSD cheio, destino existente e alteração remota de mesmo tamanho. Conferir os bytes finais com uma referência independente. Não sinalizar sucesso com conteúdo parcial nem substituir uma cópia válida por uma incompleta.
- [ ] **M25 · Oferecer uma alternativa quando o Finder limitar a recuperação.** Documentar por modo quais garantias são possíveis. Para as etapas que exigem controle do destino, ampliar **Salvar cópia offline** com retomada persistente, verificação integral e publicação por troca atômica. Avaliar um atalho no Finder para iniciar essa cópia e distinguir uma transferência verificável de uma leitura comum.

### Desempenho e repouso

- [ ] **M26 · Adaptar o cache à memória disponível.** Definir um orçamento global entre volumes, reduzir o consumo sob pressão e medir acertos, uso de SSD e pico de memória. Preservar originais necessários à edição e arquivos pendentes.
- [ ] **M27 · Ajustar a leitura antecipada.** Ampliar a janela em leituras sequenciais e reduzi-la em saltos, cancelamento ou acesso aleatório. Medir vazão e bytes extras com vídeos, arquivos grandes e prévias do Finder.
- [ ] **M28 · Reduzir viagens de rede nas gravações.** Medir requisições e latência por etapa e protocolo. Eliminar consultas redundantes, mantendo as verificações de versão, conteúdo, backup e confirmação. Repetir M17 a cada otimização.
- [ ] **M29 · Paralelizar downloads com limites adaptativos.** Ajustar a concorrência por servidor e volume conforme latência, banda, memória e erros. Preservar a ordem dos blocos, a versão da origem e a capacidade de resposta do Finder.
- [ ] **M30 · Ampliar os testes de escala e latência.** Em conjunto com M15, exercitar coleções de milhões de arquivos, redes de alta latência e perda de pacotes. Medir montagem, listagem, abertura, cópia e memória. Verificar recusa explícita ao exceder limites, sem apresentar listagens parciais como completas.
- [ ] **M31 · Manter CPU próxima de zero em repouso.** Ampliar M12 para dezenas de volumes montados, com e sem envio automático. Medir CPU, memória, despertares e tráfego por pelo menos 30 minutos. Exigir ausência de sondagens periódicas do Mountly com as filas vazias e separar acessos iniciados pelo macOS.

### Experiência no Mac

- [ ] **M32 · Mostrar indicadores no Finder.** Avaliar como sinalizar arquivo disponível offline, envio pendente, transferência ativa, conflito e erro. Atualizar por eventos, sem varreduras contínuas.
- [ ] **M33 · Reunir as opções de recuperação.** Integrar histórico, pendências e backups em uma central com comparação de versões, prévia, exportação, restauração e opção de manter ambas.
- [ ] **M34 · Mostrar transferências e velocidade.** Exibir progresso, bytes, velocidade e tempo estimado por arquivo e volume. Oferecer pausa, retomada e cancelamento quando disponíveis. Diferenciar bytes lidos pelo Finder de uma cópia local concluída.
- [ ] **M35 · Reconectar após suspensão ou mudança de rede.** Reabrir a sessão sob demanda, validar a identidade do destino e a versão dos arquivos antes de continuar leituras. Manter gravações sem confirmação em revisão. Testar o retorno offline e com credenciais expiradas.
- [ ] **M36 · Diagnosticar a saúde de cada volume.** Mostrar última comunicação bem-sucedida, latência, falhas recentes, espaço disponível quando conhecido, reservas e pendências. Sugerir ações de recuperação e oferecer diagnóstico sob demanda sem expor credenciais.

- [ ] **M37 · Corrigir a oscilação da barra de rolagem ao expandir “Connection limits”.**
  - **Como reproduzir** — No menu do Mountly, clique em **Adicionar conexão**. Na janela **Nova conexão**, clique em **Limites desta conexão** (*Connection limits*) e observe a barra de rolagem durante a animação de abertura.
  - **Comportamento relatado** — A barra de rolagem aparece e desaparece repetidamente enquanto as opções se expandem, fazendo o formulário piscar.
  - **Critério de aceite** — A seção deve expandir e recolher sem oscilações ou saltos no formulário. Quando o conteúdo ultrapassar a altura disponível, todas as opções devem ficar acessíveis por rolagem. Validar também com a janela perto do limite em que a rolagem passa a ser necessária.
