# Estado da prévia 0.1.0

Validação local em 27 de dezembro de 2026, Apple Silicon, macOS 27.2.1, Xcode 27.3. As medidas são observações de uma máquina e não garantias de desempenho.

## Evidência local

| Área | Resultado |
|---|---|
| Build | Debug e Release compilam, incluindo o executável da extensão. O pacote de compatibilidade arm64 foi assinado localmente, verificado, instalado e iniciado. |
| Painel | Teste interno com preferências isoladas, ida e volta de um perfil descartável pelas Chaves, duas montagens, ejeção externa via diskutil, edição, exclusão e instância única dos ajustes. A política de ativação permaneceu acessória. As imagens do README são renderizações das views SwiftUI. |
| Montagem real | O sistema montou e ejetou a demonstração, SFTP, S3 emulado, FTP, FTPS e WebDAV. O modo de compatibilidade retorna `volumeIsLocal == false`. A demonstração recusou gravação e retornou o PDF e o texto originais. O Quick Look gerou a miniatura do PDF diretamente do volume. O sistema o indicou como navegável, sensível a maiúsculas e sem suporte a links simbólicos ou segurança estendida. |
| Testes de protocolo | Nove testes Swift passaram com servidores efêmeros locais e a flag de montagem habilitada. A suíte cobre nomes acentuados, intervalos, colisões, páginas S3, reconexão, limites de caminhos, leitura de FTP e FTPS, gravações em SFTP, WebDAV e S3, journal e autenticação da ponte local. |
| Integridade | Foi possível criar, mover e apagar arquivos de teste e criar e apagar pastas vazias nos três adaptadores com escrita. A suíte confirmou os bytes gravados pelo volume. O emulador S3 recebeu três partes de um arquivo de 16 MiB mais um byte. As leituras de fronteira e a rejeição de uma atualização com versão desatualizada passaram. |
| Cache | Após a primeira listagem SFTP de mil itens, 100 consultas à mesma pasta no núcleo não aumentaram a contagem de pedidos. O percentil 95 medido no núcleo foi de 0,019 ms. O tempo de renderização do Finder e a rede não estão incluídos. |
| Leitura parcial | O núcleo leu 1 MiB a partir do meio de um arquivo virtual de 100 GiB. O teste não comprova que o cliente WebDAV evita baixar um arquivo grande inteiro. |

## Repouso

Amostra curta com `scripts/benchmark.sh 35`, app otimizado e volumes sintéticos. A memória é o physical footprint de vmmap, apenas para o processo do Mountly. A diferença de CPU usa o tempo de processo acumulado do ps, com resolução de centésimos de segundo.

| Volumes | Início | Fim | Tempo de CPU acumulado na janela |
|---:|---:|---:|---:|
| 1 | 20,7 MiB | 20,3 MiB | 0,01 s |
| 5 | 20,9 MiB | 20,8 MiB | 0,01 s |
| 10 | 21,2 MiB | 21,0 MiB | 0,01 s |

O app mantém um prazo único de ociosidade por volume e libera a conexão e os buffers ao expirar. Não existe consulta periódica de alterações. Finder, Spotlight e outros processos podem gerar acessos. O teste curto não inclui a memória dos serviços do macOS nem ensaios de 30 minutos em rede.

## Pendências antes de uma versão estável

1. **M0** — provisionar e validar montagem pelo FSClient e o grupo compartilhado de Chaves. Verificar classificação, extensão, ativação, ejeção, suspensão e reinício em um Mac limpo. A compilação local não inclui a extensão.
2. **M1** — testar serviços comerciais de S3 com autorização do titular, SFTP por chave, servidores com listagem diferente e perfis grandes. A listagem S3 agrega as páginas do diretório solicitado e recusa mais de 150 mil itens. A interface não pagina essa lista. A rota de compatibilidade usa um detalhe do cliente de montagem do macOS para fornecer credenciais por descritor e requer reteste por versão do sistema.
3. **M2** — validar desligamento forçado e queda real durante cada fase da gravação, disco cheio, edições simultâneas e editores que fazem substituição atômica. O diário protege os bytes recebidos pela ponte. O momento em que o cliente WebDAV entrega dados à ponte está sob controle do sistema. Não confiar em confirmação de um editor como confirmação remota. O bloqueio da ponte só coordena a sessão local. Substituição de documentos SFTP existentes não está liberada. Mover no S3 usa cópia e exclusão separadas.
4. **M3** — ampliar os testes do Quick Look para outros formatos e validar diálogos em apps com sandbox, pacotes, tags, atributos estendidos, resource forks, maiúsculas e minúsculas e integração visual completa com o Finder. O app restringe alguns arquivos de manutenção e não promete preservar todos os metadados do Mac.
5. **M4** — comparar vazão com clientes diretos e rclone, medir consumo prolongado com rede e prévias ativas, validar latência simulada, revisar dependências, assinar com Developer ID, notarizar e testar instalação limpa antes da distribuição pública do binário.

SMB e NFS permanecem disponíveis pelos clientes do próprio macOS. O painel não gerencia esses protocolos. Sincronização offline completa, busca global, histórico remoto, integrações com provedores de documentos e distribuição por Homebrew não fazem parte desta prévia.
