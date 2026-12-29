# Revisão do fork do Lightpanda — 28/12/2026

Branch `alugue-rc1-patches`, commit `ca7bbc832`.
Foram revistos os 32 commits próprios de `f61f39e18` até `ca7bbc832` (30 do fork e 2 trazidos do projeto oficial) e o merge `0e7858a9e`.
A revisão em si não alterou nada no fork. O que foi feito depois dela está na primeira seção.

Cada caso das tabelas rodou em três lugares: o binário de 24/12 às 14:42 ("antes"), o binário instalado hoje ("agora", que é exatamente o HEAD) e o Chromium com GPU Metal.
Onde está escrito "leitor", quem rodou foi só um dos leitores, e eu não repeti.

## Depois da revisão: o que foi feito (29/12)

Primeiro a `main` oficial entrou no fork e depois os seis problemas graves foram corrigidos.
O item 8, dos shaders, só acontece em casos raros e ficou de fora.

| Commit no fork | O que faz | Itens |
|---|---|---|
| `85743c270` | junta 141 commits oficiais, até `14b9a898a` | |
| `485e57bce` | janela nova espera o cliente sem perder nem repetir navegação | 1, 2 e 3 |
| `1c1eed9c0` | o vigia do MCP para também o segundo laço | 4 |
| `780058bb8` | IndexedDB só adianta leitura quando o cursor segue andando | 9 |
| `6247c2aee` | clique, toque ou arrasto acorda a animação parada | 7 |
| `d9c6f97d3` | as fotos adiadas de uma página são decididas juntas | 6 |
| `2621bc5ae` | `::before`, bordas, lados lógicos, `1fr` e quebra de linha | 5 |
| `40cd1a868` | a navegação nova é avisada antes de cancelar a antiga | 1 |
| `0a67774be` | junta mais 11 commits oficiais, de 29/12 | 5 |

O segundo merge trouxe a versão oficial dos lados lógicos no `getComputedStyle`. Ela substituiu a do fork nesse ponto, e o cálculo de layout ganhou três ajustes que o teste oficial novo pediu: recuo de lista em RTL, valor inválido e troca de `direction`.

### Conferência

Binário comparado: `1.1.0-dev.2169+0a67774be`, que agora é o instalado. "Antes" é o `ca7bbc832`.

| O que foi medido | Antes | Agora | Chromium |
|---|---|---|---|
| Testes nativos, na Colab | não rodaram | 2.997 de 2.997 | |
| 57 medidas de página: iguais ao Chromium | 13 | 56 | |
| 18 casos de janela nova: iguais ao Chromium | 6 | 14 | |
| 24 servidores abrindo janela com outro endereço ou formulário | 20 morrem | nenhum morre | |
| 240 leituras no IndexedDB, memória | 46 → 1.003 MB | 46 → 61 MB | |
| MCP, dois laços seguidos | sem resposta | erro em 4,7 s, e o processo sai | |
| Limite de memória no MCP: CPU parado | 100% | 0% | |
| Quadros por segundo ao arrastar | 4 | 61 | 125 |
| Foto adiada criada em shadow DOM | 8 de 40 | 40 de 40 | 40 de 40 |
| 1.000 fotos num grid: até abrir | 392 ms | 5 ms | 15 ms |
| Abrir uma aba com página pequena | 6,8 ms | 6,5 ms | |
| 3.000 linhas com `::before` | 9,8 ms | 14,1 ms | |

Os quatro casos de janela diferentes não mudam o resultado final: em três o fork faz um pedido a menos, e no outro o `readyState` lido na hora é `loading` em vez de `complete`.
A medida que ainda difere é a do botão de `width:100%`, abaixo.
Os testes antigos de regressão continuam passando: página parada 12 de 12, e os seis problemas de 24/12.

### O que continua diferente do Chromium

- Trocar o endereço de um iframe enquanto a página anterior ainda carrega: o Playwright não vê a troca. É antigo.
- `goto` numa página lenta, com um script que muda de endereço no meio: o `goto` fica sem resposta. É antigo.
- Foto criada por `innerHTML` dentro de um shadow DOM não é pedida. É antigo.
- `1fr 1fr` com botão de `width:100%` e texto longo: 403 e 8, contra 304 e 10.
- `::before` dentro de um grid não vira item, e o alinhamento pela linha de base não existe.
- `width` do `body` vinda de uma folha de estilo não vale. É escolha do projeto oficial.
- Os itens das listas abaixo que não aparecem na tabela de commits.

## Versões na data da revisão

| | Estado em 28/12 |
|---|---|
| Fork no GitHub | `ca7bbc832`, igual à pasta local; nada para baixar |
| Binário instalado | `1.1.0-dev.2008+ca7bbc832`, o mesmo código |
| Projeto oficial (`upstream/main`) | `92000e9f7`; o fork está 130 commits à frente e 133 atrás |

## Graves

### 1. Janela nova derruba o processo inteiro (P0, regressão)

Commit `2b173b894`. `src/server/cdp/domains/runtime.zig` (`runIfWaitingForDebugger`) chama `popup.navigate` direto, e a verificação em `src/browser/Frame.zig:754` (`frame.renavigate`) aborta o processo quando a janela já navegou.

| Página, com Playwright | Antes | Agora | Chromium |
|---|---|---|---|
| `w=window.open('','_blank'); w.location='/b'` | abre `/b` | processo morre, 8 de 8 | abre `/b` |
| `w=window.open('/a'); w.location='/b'` | abre `/b` (leitor) | processo morre, 8 de 8 | abre `/b` (leitor) |
| `<form target=_blank method=post>`, resposta imediata | abre `/b` | processo morre, 4 de 4 | abre `/b` |
| O mesmo formulário, resposta em 100 ms | — | vivo, 4 de 4 | — |

Caem todas as abas e conexões daquele servidor.
**Conserto:** esquecer a navegação guardada assim que outra navegação começar, e ao liberar só navegar se a janela ainda estiver em `.waiting`.

### 2. A página não consegue usar a janela que abriu (P1, regressão)

Mesmo commit. `Frame.zig` (`popup.js.setOrigin(popup.origin)`) roda antes de a janela ter origem.
`w=window.open(''); w.document.write(...)` dá `SecurityError`; antes e no Chromium funciona.
**Conserto:** não adiar endereço vazio nem `about:blank`, e dar a origem certa à janela adiada antes de devolver.

### 3. `addInitScript` roda duas vezes na janela nova (P1, regressão)

Mesmo commit. Um contador no script dá 2; antes e no Chromium dá 1.
**Conserto:** liberar pelo mesmo caminho de `Page.navigate`.

### 4. MCP: o vigia pode ficar cego, e o processo só sai à força (P1, regressão)

Commit `2a17a17a5` (trazido do oficial, que tem o mesmo furo). `src/mcp/Server.zig` (`clearTerminated`) limpa a parada, mas não rearma `entry.fired` em `src/Watchdog.zig`.

| `--watchdog-ms 2000` | Antes | Agora |
|---|---|---|
| Um laço infinito, depois `1+1` | a sessão fica inútil | responde 2 |
| Um laço num timer e outro laço logo depois | erro em 2,7 s | sem resposta em 20 s, 99% de CPU |
| 3 s depois de fechar a entrada | processo saiu | 100% de CPU |
| 3 s depois do SIGTERM | processo saiu | 98% de CPU |

Precisa de dois scripts presos em sequência. Com `--watchdog-ms` de 1000 ou menos, bastam dois `evaluate` seguidos (leitor). Com o valor padrão de 30 s não foi testado.
**Conserto:** renovar o sinal de vida em `clearTerminated` e tratar `fired` como falso quando não houver mais parada pendente.

### 5. Layout: páginas comuns saem com medidas erradas (P1, regressões)

| Caso | Commit | Antes | Agora | Chromium |
|---|---|---|---|---|
| Altura de bloco de 20 px com clearfix do Bootstrap | `19f72e393` | 20 | 60 | 20 |
| `space-between` com `::before`: posição do 2º item | `19f72e393` | 200 | 320 | 200 |
| `::before` com `float`: altura | `19f72e393` | 20 | 50 | 20 |
| `offsetLeft` num pai com borda de 4 px | `19f72e393` | 3 | 7 | 3 |
| `innerWidth` de iframe com borda de 10 px | `19f72e393` | 200 | 220 | 200 |
| `ul{padding:0;padding-inline-start:40px}`: recuo | `54a9cdfe5` | 40 | 0 | 40 |
| `inset:0;inset-inline-start:50px`: posição | `54a9cdfe5` | 50 | 0 | 50 |
| `row-reverse` em RTL: posição do 1º | `54a9cdfe5` | 0 | 1870 | 0 |
| `1fr 1fr` em 300 px, foto com `max-width:100%` | `947321fdd` | 150 / 150 | 400 / 8 | 150 / 150 |
| `1fr 1fr` em 300 px, quatro botões de 70 px | `947321fdd` | 150 / 150 | 280 / 20 | 150 / 150 |
| Cartão no grid recebe mais texto: altura | `947321fdd` | 40 → 80 | 40 → 40 | 40 → 80 |
| Sanfona que abre por `style.height` no grid | `947321fdd` | 20 → 90 | 20 → 20 | 20 → 90 |
| Link e botão que não cabem na linha: clique no link acerta | `91b8cb4fd` | o link | o botão | o link |
| Último botão cresce e quebra de linha: posição | `91b8cb4fd` | 86,0 | 0,0 | outra linha |
| Opção de `select` fechado: altura e visível | `0485699ad` | 0, não | 20, sim | 0, não |

Os dois casos do cartão e da sanfona só falham quando a página já mediu os elementos de dentro antes da mudança.

**Consertos:**
- **`::before` e `::after`:** ler os códigos de escape, valer zero quando só há espaço, pular `float` e entrar na conta do espaço livre do flex.
- **Propriedades lógicas:** a última declaração do bloco vence. Hoje a física vence sempre (`StyleManager.zig:11149`).
- **Bordas:** uma função única para a caixa sem borda, usada em `offsetLeft`, `inset`, `innerWidth`, `scrollIntoView` e nos observadores.
- **`1fr`:** no tamanho mínimo, contar o item mais largo e não a soma da linha; contar zero para foto e `select` com largura em porcentagem.
- **Grid que não cresce:** em `LayoutMemo.boxesMoved` e `heightWritten`, não parar numa altura que veio do conteúdo.
- **Quebra de linha:** o cálculo de x conta texto, o de y não. Os dois precisam da mesma regra.

### 6. Fotos com `loading=lazy` (P1, regressões)

Commit `9bb226f68`, com `--load-resources image`.

| Caso | Antes | Agora | Chromium |
|---|---|---|---|
| 40 cartões com foto criada dentro de shadow DOM: carregadas | 40 | 8 | 40 (leitor) |
| Mesmo `src` de novo: evento `load` | chega | nunca chega | chega |
| Foto numa aba aberta só por CSS (`:checked`) | carrega | não carrega | carrega |
| 1.000 fotos num grid: tempo até abrir | 10 ms | 416 ms | 17 ms |

O tempo cresce com o quadrado do número de fotos: 2.000 levam 2,7 s (leitor).
O teste novo `dupLoads == 1`, em `image_fetch.html`, exige o comportamento errado: o Chromium dá 2 (leitor).
**Conserto:** guardar uma lista de fotos adiadas por página e decidir todas numa checagem só; disparar `load` mesmo sem baixar de novo; checar também quando só o CSS muda.

### 7. Animação fica em 4 quadros por segundo ao arrastar (P1, regressão)

Merge `0e7858a9e`. `src/browser/webapi/Timers.zig:214`: `onUserInput` baixa um campo que só vale durante um quadro, então não faz nada.
Parado e arrastando: antes 180 e 185; agora 4 e 4; Chromium 120 e 123. O alvo dessa exceção era o arrasto do mapa.
**Conserto:** baixar o `raf_depth` dos quadros já agendados e reagendar na hora.

### 8. Uniforms de shader (regressão em casos raros)

Commit `9c941c285`. `uniform vec4 a[(N>4)?N:4]` e tamanho escrito em duas linhas: `a[1]` em diante volta `null`; antes e no Chromium existe.
Os 277 programas reais de three.js e MapLibre batem com o Chrome (leitor).
**Conserto:** tratar o tamanho como desconhecido quando a conta não foi lida até o fim.

### 9. IndexedDB: ler um registro ocupa memória até a página fechar (P1, regressão)

Commit `81dc5fa16`. `IDBCursor.zig:409`: o primeiro passo de todo cursor lê 64 registros com os valores, e essa memória só volta quando a página fecha.

| Banco com 100 registros de 20 KB | Antes | Agora |
|---|---|---|
| 240 leituras do último registro por cursor | 46 → 61 MB | 46 → 1.003 MB |
| Cursor que apaga 1.000 registros de 20 KB | 44 ms | 139 ms |
| Dexie 4.4.7, 800 buscas com filtro (leitor) | 57 → 125 MB | 58 → 3.215 MB |
| 8 aberturas num banco com 64 fotos de 1 MB (leitor) | 319 → 327 MB | 383 → 1.961 MB |

Os dados saem certos: cerca de 8.000 sequências sorteadas, comparadas com o Chromium, não mostraram registro errado nem escrita perdida (leitor).
**Conserto:** ler um registro nos primeiros passos, adiantar só depois de uns três `continue()` seguidos, limitar o lote em bytes e soltar a memória no fim do cursor.

## Menores, confirmados

| Problema | Origem | Regressão |
|---|---|---|
| Limite de memória no MCP: só reiniciando; antes o `goto` recuperava | `f3e3ae232` | sim |
| `Storage.clearDataForOrigin` apaga também o `sessionStorage`; o Chromium não | `d3e9a1658` | sim |
| Worker continua pedindo na rede depois de `terminate()` | `deb1a5544` | não, conserto incompleto |
| Resposta 204 numa aba nova ou num iframe perde o documento | `e2717b2ee` | não, conserto incompleto |
| `formatBlock` numa lista cria um `<h2>` vazio e responde "deu certo" | `e230014b2` | antes respondia que não fazia |
| `Enter` num `<summary>` com foco não abre | `97a103695` | não; o oficial resolveu em `469e4d4d5` |
| `max()` e `min()` com % e px em `padding` e `margin` valem 0 | `8841e805b` | não, conserto incompleto |
| `inset:0` num pai com borda cobre a borda | `19f72e393` | não |
| Macro de shader vazia ou com argumentos perde o uniform | `da4c7189f` | não |
| Cartão de grid que perde `height` não estica | `72f0d3b7b` | não |

## Menores, só vistos pelos leitores

- Fechar a aba que abriu a janela pode esperar 15 s se houver um `confirm()` da janela na tela (`3a2dcdf70`).
- Uma página presa em `while(!confirm()){}` ainda derruba a conexão ao fechar, com as outras abas dela.
- `DOM.describeNode` com `pierce` perde um nível nos shadow roots (`1737ff12a`). O oficial já tem a linha certa.
- Criar e encerrar workers um a um falha depois de 127, por falta de contextos.
- Caixas `::before` são recalculadas a cada layout: 3.000 linhas passam de 40 para 215 ms.
- Mudar uma classe que afeta só o `::before` não refaz a medida do pai.
- Bordas lógicas (`border-inline`) e as do Tailwind 4 contam como zero.
- Dois filhos inseridos antes da leitura, um com `order:-1`, ficam um sobre o outro (`88ef50b74`, conserto incompleto).
- 10.000 elementos `inline-block` irmãos levam 317 ms; antes, 847.
- O teste "positioning thousands of siblings stays O(n)" não mede o custo que diz medir.
- `uniform_array_bounds`, em `webgl.html`, usa um shader que o Chrome nem compila.

IndexedDB, só vistos pelo leitor:
- Numa atualização de versão, percorrer um banco guarda uma cópia dele inteira: 179 → 283 MB com 5.000 registros de 20 KB (`0b30a45e2`, regressão).
- Transações não são liberadas enquanto a página vive, uns 45 KB cada uma. É antigo, e é o que faz o item 9 crescer sem fim.
- `tx.commit()` dentro de uma atualização perde ou repete eventos. É antigo.

## O que está certo

- Os seis problemas antigos que repeti estão resolvidos: linha de grid com colisão, quatro formas de uniform, cursor durante atualização do banco, chave alterada no `put()`, `confirm()` com outra aba fechando e `continue(key)`.
- O conserto da página parada continua valendo: 12 de 12 medidas iguais depois da parada.
- O layout ficou mais perto do Chromium em páginas novas: 4.879 de 6.000 páginas sorteadas batem, contra 3.837 antes (leitor).
- Abrir uma aba com página pequena caiu de 15,3 para 4,7 ms, e com página comum de 47,5 para 39,6 ms.
- Nenhum valor extremo de CSS e nenhum shader feito de propósito derrubou ou travou o processo (leitores).
- O merge não desfez nenhum conserto do projeto oficial que os leitores conferiram.

## Projeto oficial: o que faltava trazer (já entrou)

São 133 commits. Os que mais importam:
- `9954abec3`: página que falha ao abrir deixava memória presa.
- `5c1ae3110`: uma promessa entre janelas podia esperar para sempre.
- `22a929ec8` e `04549b59f`: consertos no cancelamento (`AbortSignal`).
- `1b979bb8a`: condição de `@media` muito aninhada estourava a pilha. No fork, 100 mil parênteses não derrubaram.
- `469e4d4d5`: `Enter` e espaço no `<summary>`.
- `15a0dc74b`, `c9594df8e` e `d49b4c05e`: versões oficiais de RTL e bordas, que o fork também fez por conta própria.

Um ensaio do merge, sem tocar na pasta, dá conflito em 28 arquivos. Os piores são `AXNode.zig` (22 trechos), `StyleManager.zig` (16) e `SemanticTree.zig` (9).

## O que não foi verificado na revisão

- A suíte nativa em Zig não rodou no `ca7bbc832`; rodou depois, no código novo (ver a primeira seção).
- Ficaram de fora: `border-image`, tabelas em RTL, shared workers, PixiJS e Mapbox GL de verdade, e o vigia do MCP no tempo padrão de 30 s.
