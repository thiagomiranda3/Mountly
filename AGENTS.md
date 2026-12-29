# Testes longos do Mountly no macOS

Antes, durante e ao fim de baterias com criação e ejeção de volumes, acompanhe o `Per-task.ledger` do `zprint`. Veja [como medir](docs/BUILD.md#acompanhamento-de-baterias-longas-no-mac). Para comandos sem monitor integrado, use `python3 scripts/test_resources.py -- COMANDO`. Confira as leituras durante a execução, inclusive se a saída for para um arquivo.

Avise o usuário com antecedência se a tendência ou falhas de alocação indicarem que um reinício do Mac pode ser necessário. Informe a contagem inicial, a atual e os sintomas observados. A contagem é do sistema inteiro. Não atribua a causa ao exFAT ou ao aplicativo apenas pela coincidência com as montagens.

Mantenha a cobertura dos testes sem cota fixa de ciclos. Não reinicie o computador nem altere itens de login por conta própria.
