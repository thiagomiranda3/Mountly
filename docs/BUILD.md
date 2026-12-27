# Compilação e validação

Abra o Package.swift com o Xcode 27 ou use o Swift Package Manager pelo Terminal. O target Mountly é o app e VolumeExtension é a extensão FSKit. O script de empacotamento monta os bundles com Info.plist, ícone, bibliotecas e assinaturas.

## Testes locais

```sh
brew install curl
swift test
scripts/build.sh
scripts/smoke.sh
python3 -m venv .build-fixtures
.build-fixtures/bin/python -m pip install -r scripts/requirements.txt
MOUNTLY_MOUNT_TEST=1 MOUNTLY_QUICKLOOK_TEST=1 .build-fixtures/bin/python scripts/fixtures.py
```

- O teste simples não exige rede nem montagem. A suíte de integração abre servidores efêmeros em loopback, usa dados de teste, gera as chaves temporárias e executa os clientes SFTP, FTP, FTPS, WebDAV e S3. O certificado da fixture FTPS só é aceito pelo cliente em Debug para loopback.
- `MOUNTLY_LOCAL_TEST=1` acrescenta a montagem por imagem exFAT. O teste valida a classificação local, a proteção de escrita, a leitura de arquivos do servidor e a ejeção do dispositivo. Em escala, use `MOUNTLY_LOCAL_STREAM=1` para incluir a leitura sequencial de 128 MiB. No teste de repouso, omita `MOUNTLY_BENCH_LOCAL` para comparar com o modo de rede.
- A variável `MOUNTLY_MOUNT_TEST` habilita montagens reais pelo cliente WebDAV do sistema. Execute em uma sessão gráfica do macOS. Com MOUNTLY_QUICKLOOK_TEST, o qlmanage também gera uma miniatura do PDF de demonstração. A suíte desmonta os volumes ao terminar.
- O script de interface compila uma cópia de depuração com preferências isoladas, testa credenciais descartáveis nas Chaves, monta dois perfis de demonstração e confere edição, ejeção e a janela de ajustes. As renderizações das views ficam em `.build/views`. O teste não automatiza cliques na barra do sistema.
- `scripts/benchmark.sh 1800` usa uma compilação otimizada instrumentada para medir repouso de 1, 5 e 10 volumes sintéticos durante 30 minutos por cenário. Aguarde a conclusão para a ejeção automática. O primeiro argumento é o tempo de cada amostra em segundos.
- O Xcode pode abrir o pacote diretamente. Para conferir o comportamento de LSUIElement, use o bundle gerado com o script de build.

## Escala, falhas e pacotes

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
- Para medir o repouso após edições, use `MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_COUNTS=5 MOUNTLY_BENCH_TAG=Edit5 .build-fixtures/bin/python scripts/network_benchmark.py 40`. O app salva um rascunho local por disco antes da amostra. Acrescente `MOUNTLY_BENCH_OFFLINE=1` para baixar os originais antes de medir.
- Para medir cinco observadores em repouso sem rascunhos, use `MOUNTLY_BENCH_TAG=Auto7 MOUNTLY_BENCH_COUNTS=5 MOUNTLY_BENCH_EDIT=1 MOUNTLY_BENCH_OFFLINE=1 MOUNTLY_BENCH_AUTO=1 .build-fixtures/bin/python scripts/network_benchmark.py 43`.
- O teste de repouso mantém uma montagem SFTP em loopback. Os eventos de listagem do servidor são registrados. Evite criar outras montagens durante a amostra para reduzir o efeito das sondagens do sistema. A variável MOUNTLY_BENCH_COUNTS aceita uma lista crescente de tamanhos, como 1,5,10.
- O DMG usa a versão e a arquitetura da compilação local. O script verifica a imagem e grava um SHA-256 em dist. A verificação da imagem não substitui a notarização.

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
