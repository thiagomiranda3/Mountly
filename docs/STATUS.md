# Prévia 0.2.0

Validação local em 27 de dezembro de 2026, Apple Silicon, macOS 27.2.1 e Xcode 27.3. As medidas são observações em uma máquina. O modo de compatibilidade aparece no Finder como volume **de rede**. Ainda falta validar a extensão FSKit em um Mac provisionado.

## Evidências

| Área | Resultado |
|---|---|
| App | Compilação Debug e Release, assinatura ad hoc verificada, ZIP e DMG arm64 com soma de verificação. Atualização local de 0.1.0 para 0.2.0. O processo instalado iniciou em modo acessório. |
| Interface | O teste em português e inglês usou preferências isoladas, fez uma ida e volta pelas Chaves, montou dois volumes, criou uma cópia local, abriu uma única janela de ajustes e conferiu edição, ejeção externa e remoção. As imagens do README são renderizações das views SwiftUI. |
| Integração | 17 testes executados na rodada com MinIO, rclone, AWS CLI, montagem e Quick Look. Os dois ensaios separados de escala e recuperação possuem comandos próprios. O PDF foi lido pelo Quick Look diretamente do volume de demonstração. |
| Clientes diretos | SFTP por senha e por chave, FTP, FTPS explícito, WebDAV e S3 com MinIO em loopback. A suíte exerceu leitura e escrita por montagens do macOS, troca de arquivos, conflitos, envio multipart, link temporário, criação e exclusão. |
| Falhas | O servidor SFTP interrompeu a conexão durante o envio temporário. O original e o arquivo local permaneceram intactos e a leitura seguinte reconectou. Uma segunda falha induzida na renomeação restaurou o original. Cinco processos de teste foram encerrados abruptamente em diferentes estados do diário e os dados foram reabertos por outra execução. O teste de espaço insuficiente usou um tamanho declarado excessivo. |
| Cache e cópias | Verificação de integridade, limite, expulsão por uso, separação por versão, reaproveitamento em nova sessão, pausa, cancelamento, preservação de destino existente e recuperação com novo nome. |
| Integrações parciais | Testes de construção das URLs SMB/NFS e regras de Wi-Fi. O rclone foi executado com configuração temporária de três tipos de provedor e leitura parcial de um servidor WebDAV local com nome acentuado. Nenhuma conta comercial foi acessada. |

## Repouso com SFTP montado

Medição de um volume conectado ao servidor AsyncSSH em loopback. Memória física do processo segundo vmmap e diferença do tempo de CPU segundo ps, com resolução de centésimos de segundo. Consultas de outros processos do sistema podem abrir sessões remotas.

| Compilação instrumentada | Janela observada | Memória inicial | Memória final | CPU acumulada |
|---|---:|---:|---:|---:|
| Base 0.1.0 com suporte ao teste de rede | 30 min 07 s | 22,6 MiB | 21,2 MiB | 0,20 s |
| Desenvolvimento 0.2.0 | 5 min 16 s | 22,7 MiB | 21,4 MiB | 0,02 s |
| Desenvolvimento 0.2.0 com script revisado | 97 s | 22,4 MiB | 22,3 MiB | 0,03 s |

A primeira amostra coincidiu com testes de outras montagens e registrou 18 novas listagens após a inicial. Na segunda, a leitura manual ocorreu antes da primeira nova listagem. O script foi modificado durante essa execução e falhou ao finalizar, depois da coleta. A terceira execução concluiu normalmente. Os números excluem o cliente WebDAV do macOS e outros serviços. Não sustentam uma promessa de consumo zero. Para comparar versões, repita o ensaio em uma sessão exclusiva.

## Escala e tráfego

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

## Antes de uma versão estável

1. Provisionar a extensão e o grupo de Chaves com uma equipe Apple Developer. Verificar ativação, classificação do disco, suspensão, reconexão e ejeção em um Mac limpo. A extensão atual é de leitura.
2. Validar SMB e NFS com servidores reais, a transição entre redes com permissão de localização, os três provedores de nuvem e diferentes serviços comerciais S3. Medir latência e consumo do conjunto de processos em redes reais.
3. Ampliar os testes com editores que fazem substituição atômica, falha física de disco, concorrência, pacotes, tags, atributos estendidos e resource forks. A ponte não promete preservar todos os metadados do Mac. A cópia offline é independente e não há sincronização bidirecional.
4. Validar instalação limpa pelo tap do Homebrew. Revisar as dependências, assinar com Developer ID e notarizar antes de divulgar binários.
