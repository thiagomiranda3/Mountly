# Dependências

O código original do Mountly é MIT. Dependências mantêm as próprias licenças. A compilação inclui os textos de licença encontrados na instalação Homebrew de cada biblioteca em `Mountly.app/Contents/Resources/Licenses`. O empacotamento falha quando não encontra um aviso de licença para uma biblioteca copiada.

| Componente | Uso |
|---|---|
| Swift, SwiftUI, AppKit, CoreGraphics, Security, Network, FSKit, ServiceManagement e UserNotifications | SDK do macOS, também com NetFS, CoreWLAN, CoreLocation e CryptoKit |
| SQLite | Biblioteca do sistema para o diário de gravação |
| libcurl com libssh2 | Transferências, TLS, SFTP e assinatura das requisições S3 |
| OpenSSL, nghttp2, nghttp3, ngtcp2, libpsl, Brotli e Zstandard | Dependências transitivas da instalação Homebrew de libcurl em Apple Silicon |

Os utilitários externos rclone e AWS CLI são opcionais, encontrados em `/opt/homebrew/bin` ou `/usr/local/bin`. Não são redistribuídos no app. O rclone usa a configuração local do usuário. A AWS CLI recebe as credenciais do perfil selecionado apenas no ambiente do subprocesso de geração de link. O processo usa diretório temporário e não lê o perfil padrão da AWS.

A lista exata depende das garrafas instaladas no momento da compilação. As bibliotecas são ligadas dinamicamente. O código de teste em Python e os servidores simulados não são incluídos no aplicativo. Antes de distribuir um novo binário, confira com `otool -L` o executável e os dylibs, os arquivos de licença e as obrigações das versões efetivamente empacotadas.
