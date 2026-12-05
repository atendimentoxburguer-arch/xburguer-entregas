# X-Burguer Entregas

Sistema web responsivo e instalável como aplicativo para controle interno de entregas da X-Burguer.

## Funcionalidades

- Login seguro com Supabase Auth
- Dashboard gerencial
- Cadastro e edição completa de entregas
- Conferência de pagamento
- Cadastro e gestão de entregadores
- Fechamento diário detalhado
- Histórico das entregas por fechamento
- Relatórios, ticket médio e ranking
- Exportação CSV
- Backup e restauração em JSON
- PWA instalável em celular e computador
- Banco online Supabase com sincronização automática e atualização entre aparelhos
- Armazenamento local mantido como apoio para recuperação e uso das telas já carregadas
- Numeração de pedidos reservada de forma atômica no Supabase para evitar duplicidade entre aparelhos

## Verificações e publicação

Pull requests direcionados à `main` e alterações enviadas para `main` passam pelas verificações de sintaxe, testes de métricas e teste da estrutura do aplicativo. A publicação no GitHub Pages acontece somente após as verificações passarem em `main`.

Para executar as verificações localmente, use Node.js 24 ou compatível:

```sh
node tests/metrics-consistency.test.cjs
node tests/app-shell.test.cjs
node --test tests/cloud-sync.test.cjs
node --test tests/local-cache.test.cjs
node --test tests/resilience.test.cjs
```

## Banco de dados

O projeto dedicado do Supabase está conectado ao aplicativo. A aplicação usa somente a URL do projeto e a chave publicável no frontend; nenhuma chave administrativa ou senha do banco é exposta no GitHub Pages.

As tabelas usam Row Level Security (RLS), e as alterações de entregas, entregadores, configurações e fechamentos são sincronizadas automaticamente após o usuário entrar com Supabase Auth.

A sincronização manual aguarda os envios em andamento e informa sucesso somente após conferir a leitura do banco. Edições feitas durante a leitura permanecem na fila, e o fechamento só é confirmado depois de retornar do banco com um snapshot consistente. O resumo e o ticket médio do fechamento usam o dia escolhido no seletor, inclusive para dias anteriores.

Uma alteração local rejeitada não impede receber os dados do banco. Filas antigas de fechamento ou de entregas em dias já fechados são conciliadas com os registros confirmados: qualquer conflito é gravado e conferido no armazenamento deste aparelho antes de sair da fila. Em **Configurações > Banco de dados**, o botão **Baixar alterações preservadas** exporta essas cópias em JSON para conferência. Elas não reabrem dias nem alteram pagamentos automaticamente. Se a cópia não puder ser gravada, a alteração permanece na fila; erros de outros envios continuam visíveis nesse painel.

O histórico, os pontos de recuperação e a fila de sincronização usam IndexedDB para não depender do limite pequeno do localStorage. Na atualização, as cópias antigas são migradas e conferidas antes de liberar esse espaço; a autenticação e dados de outros aplicativos permanecem no armazenamento original. O envio e a confirmação da leitura do banco aguardam a gravação local. Se essa gravação falhar, o erro é informado e as alterações não são descartadas.

O aplicativo acompanha a gravação local e a estimativa de espaço do navegador. Em caso de falha, mantém as alterações em memória, tenta gravá-las novamente com intervalo crescente e oferece uma cópia completa para download, incluindo a fila pendente. A saída da página é sinalizada enquanto há gravação sem confirmação; o usuário deve manter o sistema aberto ou baixar a cópia até a recuperação. A proteção permanente pode ser solicitada ao navegador em **Proteger cópia local**; a concessão depende do navegador e não substitui backups fora do aparelho.

Em navegadores com Web Locks, apenas uma aba do sistema utiliza o cache por vez. Uma aba concorrente informa onde continuar sem abrir uma cópia desatualizada. Falhas de leitura e JSON inválido interrompem a inicialização sem sobrescrever os registros. Cópias legadas divergentes ficam preservadas para conferência em vez de substituir o IndexedDB já confirmado.

O envio limita lotes a 100 registros e confirma exclusões individualmente. Edições de entregas usam a versão consultada na condição do UPDATE; se outro aparelho modificar a linha durante o envio, os valores locais são preservados e a versão confirmada do banco é recebida. Requisições ao Supabase têm limite de 30 segundos, incluindo a leitura da resposta. A atualização em tempo real é o caminho principal; uma checagem leve de segurança ocorre a cada 15 minutos enquanto a janela está aberta. Retornos ao aplicativo são verificados, com limite para evitar consultas repetidas ao alternar entre janelas. Sessões com cópia local conferida e revisão sem mudanças reutilizam os dados locais. Mudanças feitas em outro aparelho são recebidas incrementalmente, com apenas os registros alterados; um histórico local inválido ou muito atrasado ainda pode exigir a conferência completa. Atualizações do PWA aguardam a gravação e não recarregam uma sessão de trabalho aberta.

O aplicativo foi ajustado para reduzir consultas e tráfego, mas nenhum código garante permanecer dentro do plano gratuito em qualquer volume de uso. Os limites publicados atualmente pelo Supabase incluem 500 MB de banco por projeto, 5 GB de tráfego não armazenado em cache, 5 GB de tráfego em cache e 2 milhões de mensagens Realtime por mês; confira o uso da organização e do projeto em **Organization → Usage**. Consulte também a [documentação de quotas do Supabase](https://supabase.com/docs/guides/platform/manage-your-usage) e [como o Realtime contabiliza mensagens](https://supabase.com/docs/guides/platform/manage-your-usage/realtime-messages), pois os limites podem mudar.

A criação de uma nova entrega reserva primeiro o número do pedido no banco por meio da função `xb_next_delivery_code()`. Isso evita que dois aparelhos recebam o mesmo número ao cadastrar pedidos ao mesmo tempo. Para manter essa garantia, novos pedidos precisam de conexão com a internet no momento do cadastro.

## Acesso em produção

O cadastro inicial já foi concluído e o botão de criação de primeiro acesso foi removido da tela de login. Em novos aparelhos, basta entrar com o mesmo e-mail e senha já cadastrados no Supabase Auth.

A área **Configurações > Acesso seguro** continua disponível para alterar o e-mail ou a senha da conta existente.

## Segurança

- a senha do usuário é gerenciada pelo Supabase Auth e não é gravada nas tabelas do aplicativo;
- RLS limita os dados ao usuário autenticado;
- o frontend usa apenas a chave publicável;
- a numeração dos pedidos possui restrição única no banco e reserva atômica;
- respostas do Supabase, autenticação, APIs e CDNs externas não são armazenadas pelo service worker;
- nunca adicionar `service_role`, senha do banco ou outros segredos ao repositório.
