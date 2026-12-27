<p align="center"><img src="docs/images/Mountly.png" alt="" width="100"></p>

# Mountly

Volumes remotos no Finder, controlados por um único ícone na barra de menus. Feito para macOS 27 em Swift 6, SwiftUI e AppKit. Código aberto sob [licença MIT](LICENSE).

**Prévia de desenvolvimento · 0.1.0** — use somente leitura com dados importantes. A gravação é experimental. O Mountly não foi notarizado pela Apple.

<p><img src="docs/images/panel.png" alt="Painel com dois volumes de demonstração montados" width="368"> &nbsp; <img src="docs/images/empty.png" alt="Primeiro acesso" width="368"></p>

## Como começar

Em um Mac com Xcode 27, ferramentas de linha de comando, Homebrew e Python 3, execute os comandos abaixo.

```sh
git clone https://github.com/thiagomiranda3/Mountly.git
cd Mountly
brew install curl
scripts/build.sh
scripts/install.sh
```

O script de instalação copia o app para `~/Applications` e o abre. Também é possível executar `open dist/Mountly.app` sem instalar. A compilação local usa assinatura ad hoc e inclui libcurl com SFTP. Nenhum processo do Homebrew é iniciado na montagem.

1. Clique no ícone de disco na barra de menus. Use **Experimentar um volume de demonstração** para testar sem credenciais.
2. Em **Adicionar conexão**, defina o nome, o protocolo e o destino. Informe o host sem esquema nem caminho. A pasta ou o prefixo tem campo próprio.
3. Clique em **Testar conexão**, depois em **Salvar** e **Montar**. Clique no nome do volume para abrir sua raiz no Finder.
4. O lápis edita o perfil. A ejeção pelo painel ou pelo Finder preserva o cadastro. O botão de engrenagem abre uma única janela de ajustes. Fechá-la mantém os volumes disponíveis.
5. **Sair** tenta ejetar os volumes antes de encerrar o app. Não force a saída durante transferências.

<p><img src="docs/images/edit.png" alt="Editor de conexão SFTP" width="304"> &nbsp; <img src="docs/images/preferences.png" alt="Ajustes gerais do Mountly" width="440"></p>

## Conexões

| Protocolo | Como configurar | Limites da prévia |
|---|---|---|
| SFTP | Porta 22, usuário, senha ou caminho absoluto de uma chave privada. O arquivo `known_hosts` precisa conter a identidade verificada do servidor. | Listagens Unix em UTF-8. Links simbólicos não aparecem. Para editar um documento existente, salve com outro nome. |
| S3 | Região, bucket, chave de acesso, segredo e token de sessão opcional. Para AWS deixe o endpoint vazio. Para serviços compatíveis use o host da API e a região do provedor. | Acesso HTTPS por caminho, listagem paginada por prefixo, leituras parciais, escrita condicional e multipart. Não move diretórios. Compatibilidade com cada serviço comercial ainda requer validação. |
| WebDAV | HTTPS, porta 443 por padrão, usuário e pasta remota. | O servidor precisa aceitar Depth 1 e intervalos HTTP. Substituir exige ETag forte. |
| FTPS | TLS explícito, porta 21 por padrão. | Somente leitura. Certificado válido obrigatório. |
| FTP | Porta 21, habilitação explícita de tráfego sem criptografia. | Somente leitura. Credenciais e dados trafegam em claro. Prefira FTPS ou SFTP. |
| Demonstração | Dispensa rede e conta. | Texto, PDF e arquivo virtual de 100 GiB. Evite copiar o arquivo inteiro para o disco. |

## Como o volume funciona

A compilação local usa o cliente WebDAV do macOS com uma ponte Swift em `127.0.0.1`, autenticada por sessão. Cada volume tem sua própria fila, conexão e cache. Os volumes aparecem em `~/Volumes/<nome>` e o sistema os identifica como **volumes de rede**. Apps que exigem armazenamento local podem recusá-los. O cliente do sistema pode materializar arquivos inteiros em cache, mesmo quando o adaptador sabe ler por intervalo.

A extensão [FSKit](https://developer.apple.com/documentation/fskit) de leitura também compila. A versão com extensão requer assinatura, perfis de provisionamento, grupo de Chaves compartilhado e ativação da extensão. A montagem direta em `/Volumes` permanece experimental e sem validação em máquina provisionada. Veja [compilação e distribuição](docs/BUILD.md).

## Segurança das alterações

- O perfil começa em somente leitura. Ao habilitar escrita, use um destino descartável até verificar seus aplicativos. Não há garantia de salvamento atômico ou trava entre computadores. Bancos, máquinas virtuais, bibliotecas Fotos e edição concorrente não são suportados.
- O app preserva a cópia local e um diário SQLite de cada envio que recebe. Se a transferência falhar, abra **Transferências** e escolha **Salvar cópia** em um destino novo. Arquivos parciais podem estar incompletos. Verifique o servidor antes de repetir a transferência.
- O diário fica em `~/Library/Application Support/Mountly/Pending`. Limpar o cache de leitura não apaga dados pendentes. Cópias locais usam as permissões do usuário e não contam com criptografia adicional do app.
- Segredos ficam nas Chaves do macOS. A lista de perfis guarda nome, protocolo, identificador e preferências de montagem. Não há conta Mountly, telemetria ou sincronização geral em segundo plano.
- Alterações externas podem levar até a revalidação do diretório e a atualização do cache do Finder para aparecer. Os ajustes de cache, banda e ociosidade valem para a próxima montagem em modo de compatibilidade.

## Engenharia

Consulte [resultados e escopo](docs/STATUS.md), [instruções de teste e assinatura](docs/BUILD.md) e [licenças de terceiros](docs/DEPENDENCIES.md). A pasta `Sources/MountCore` contém os adaptadores, o cache, a ponte e o diário. `Sources/VolumeExtension` contém o módulo FSKit. `Sources/CMount` expõe a biblioteca de transporte ao Swift sem passar segredos pela linha de comando.
