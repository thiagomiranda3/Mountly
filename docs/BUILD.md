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
- A variável `MOUNTLY_MOUNT_TEST` habilita montagens reais pelo cliente WebDAV do sistema. Execute em uma sessão gráfica do macOS. Com MOUNTLY_QUICKLOOK_TEST, o qlmanage também gera uma miniatura do PDF de demonstração. A suíte desmonta os volumes ao terminar.
- O script de interface compila uma cópia de depuração com preferências isoladas, testa credenciais descartáveis nas Chaves, monta dois perfis de demonstração e confere edição, ejeção e a janela de ajustes. As renderizações das views ficam em `.build/views`. O teste não automatiza cliques na barra do sistema.
- `scripts/benchmark.sh 1800` usa uma compilação otimizada instrumentada para medir repouso de 1, 5 e 10 volumes sintéticos durante 30 minutos por cenário. Aguarde a conclusão para a ejeção automática. O primeiro argumento é o tempo de cada amostra em segundos.
- O Xcode pode abrir o pacote diretamente. Para conferir o comportamento de LSUIElement, use o bundle gerado com o script de build.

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
