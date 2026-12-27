# Dependências

O código original do Mountly é MIT. Dependências mantêm as próprias licenças. A compilação inclui os textos de licença encontrados na instalação Homebrew de cada biblioteca em `Mountly.app/Contents/Resources/Licenses`. O empacotamento falha quando não encontra um aviso de licença para uma biblioteca copiada.

| Componente | Uso |
|---|---|
| Swift, SwiftUI, AppKit, CoreGraphics, Security, Network, FSKit, ServiceManagement e UserNotifications | SDK do macOS |
| SQLite | Biblioteca do sistema para o diário de gravação |
| libcurl com libssh2 | Transferências, TLS, SFTP e assinatura das requisições S3 |
| OpenSSL, nghttp2, nghttp3, ngtcp2, libpsl, Brotli e Zstandard | Dependências transitivas da instalação Homebrew de libcurl em Apple Silicon |

A lista exata depende das garrafas instaladas no momento da compilação. As bibliotecas são ligadas dinamicamente. O código de teste em Python e os servidores simulados não são incluídos no aplicativo. Antes de distribuir um novo binário, confira com `otool -L` o executável e os dylibs, os arquivos de licença e as obrigações das versões efetivamente empacotadas.
