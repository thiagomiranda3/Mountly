# Mountly · Backlog até a 1.0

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

- [ ] **M10 · Escritores externos.** Repetir a disputa por criação e substituição a partir de dois computadores, incluindo clientes distintos e caminhos alternativos para o mesmo servidor. Confirmar se o destino aceita as condições HTTP e se o servidor FTP permite substituir um nome durante a renomeação.
- [ ] **M10 · S3 comercial.** Exercitar uma cópia grande, um multipart interrompido, uma resposta perdida e a mudança externa entre cópia e remoção. Conferir o histórico de versões em um bucket de teste com versionamento habilitado.
- [ ] **M10 · Outros adaptadores.** Exercitar SMB e NFS com servidores de teste reais e perda de conexão durante gravação. Validar a expiração de acesso e leituras interrompidas com contas de teste de Google Drive, Dropbox e OneDrive.
- [ ] **M11 · Retorno à rede.** Suspender e acordar o Mac com arquivos abertos, trocar de rede e testar um destino que reaparece com estado antigo. Confirmar que o diário permite exportar os bytes antes de qualquer nova tentativa.

## Depois da 1.0 · P2

- [ ] **M14** — escolher arquivos e subpastas offline sem baixar o volume inteiro.
- [ ] **M15** — reduzir a indexação inicial em coleções grandes e avaliar a expansão dos limites atuais.
- [ ] **M16** — avaliar escrita em remotos do rclone. Manter SMB e NFS com os clientes nativos enquanto isso.

Bancos de dados, máquinas virtuais, bibliotecas do Fotos e edição simultânea com bloqueio distribuído ficam fora do escopo proposto para a 1.0.
