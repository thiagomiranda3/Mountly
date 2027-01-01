# Histórico de versões do Mountly

## 1.0.0-rc.36 · 1º de janeiro de 2027

**Compilação 320 para macOS 27 em Apple Silicon.** Esta candidata reúne as mudanças desde a [RC34](https://github.com/thiagomiranda3/Mountly/releases/tag/v1.0.0-rc.34). A publicação da RC35 foi suspensa ao reproduzir o problema da cópia vazia.

### Cópias no Finder

- **Correção de integridade.** Logo depois de enviar um arquivo pelo Finder, uma cópia de volta ao Mac podia ficar com 0 bytes. Agora o Mountly pede ao sistema que atualize o tamanho após confirmar o envio em um volume de rede. A proteção contra exclusões continua funcionando.
- Quando o servidor confirma os dados e o Mac demora ou recusa a atualização, o menu orienta a conferir o tamanho e reconectar. O aviso não repete o envio. Gravações sobrepostas compartilham a próxima atualização e a fila para quando o volume fica ocioso.
- Uma leitura interrompida mantém seu próprio aviso por arquivo. A limpeza de uma sessão antiga preserva os novos avisos e o progresso depois da reconexão. Se um envio SFTP ficar sem confirmação e houver uma cópia local verificada, use **Salvar cópia…** no aviso, inclusive após ejetar.
- Uma tentativa de edição durante a Visualização Rápida pode prosseguir após conferir a versão. O bloqueio de escrita durante uma leitura parcial aparece no histórico sem substituir os avisos de recuperação.

### Pastas, nomes e datas

- O Finder volta a abrir pastas com nomes que contêm `&`, `<` ou `>` seguidos de um acento combinante. Os endereços preservam os bytes originais de cada nome.
- A listagem reaproveita o endereço da pasta e a última data calculada. As consultas não mantêm um cache de datas crescente.
- Em FTP, FTPS explícito e implícito e SFTP, você pode escolher o fuso do servidor. As conexões existentes usam o fuso do Mac por padrão. Corrigimos também as datas sem ano na virada de dezembro para janeiro.
- Se houver uma data de modificação, o Finder a usa como referência quando falta a data de criação. Isso evita gravar uma data de criação zerada nas cópias locais. O servidor ainda pode atribuir uma nova data aos arquivos enviados pelo Mac.

### Ao atualizar da RC34

Confira as cópias feitas imediatamente após um envio. A atualização não recupera arquivos vazios que já estejam no Mac. Preserve os originais, confira as pendências e copie novamente para outro nome depois de verificar a versão do servidor.

### Verificação

Passaram 1.046 testes Swift. O laboratório com S3, WebDAV, SFTP, FTP e os dois modos FTPS conferiu 30 trajetos de cópia, 12 cópias imediatas durante gravações sobrepostas e os dados após a ejeção. Os testes usaram servidores descartáveis. A validação em dois Macs físicos ainda está aberta.

[Resultados e limites](docs/STATUS.md#compilação-320) · [Reproduzir a recópia imediata](docs/BUILD.md#recópia-imediata-após-o-envio) · [Versões publicadas](https://github.com/thiagomiranda3/Mountly/releases)
