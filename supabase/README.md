# Banco de dados Supabase — X-Burguer Entregas

O aplicativo está conectado a um projeto Supabase dedicado da X-Burguer. O armazenamento local permanece como apoio de recuperação e cache, enquanto os dados operacionais ficam centralizados no banco online.

## Estrutura ativa

- `public.app_settings`: configurações gerais e sequência de pedidos;
- `public.couriers`: entregadores;
- `public.deliveries`: entregas e situação do pagamento;
- `public.daily_closings`: fechamentos, resumos e snapshot das entregas;
- `public.sync_state`: revisão compacta para detectar mudanças por usuário;
- RLS habilitado em todas as tabelas;
- Realtime utilizado pelo aplicativo através da tabela de revisão;
- função `xb_next_delivery_code()` para reserva atômica do número do pedido;
- restrição `unique (user_id, code)` para impedir duplicidade de número por usuário;
- índices para consultas por data e entregador; o índice remoto por situação foi removido por não ser usado pelas consultas do aplicativo.

## Sincronização

Depois do login pelo Supabase Auth, o aplicativo verifica o banco, mantém a sessão, envia alterações automaticamente e recebe mudanças de outros aparelhos via Realtime.

Com as migrações `20261204_add_lightweight_sync_revision_v1.sql`, `20261204_batch_sync_revision_updates.sql` e `20261204_incremental_sync_changes.sql`, as verificações consultam primeiro apenas a revisão do usuário, e cada comando SQL incrementa essa revisão uma vez por usuário, em vez de uma vez por linha. Quando outro aparelho altera dados, a aplicação recebe só os registros alterados; um diário limitado a cerca de 20 mil chaves permite recuperar mudanças recentes sem transferir todo o histórico. Uma cópia muito antiga, inválida ou com mais de 2 mil mudanças pendentes volta a receber um snapshot completo para manter a consistência. A cópia local conferida é reaproveitada quando continua na mesma revisão, e um envio normal não baixa novamente o histórico que acabou de enviar. A checagem automática de segurança ocorre a cada 15 minutos, com reconciliação ao retornar à janela ou à conexão.

Para ativar a redução em um projeto existente, aplique as três migrações depois de `20260926_delivery_delete_tombstones_v9.sql`. A segunda remove o índice de situação não utilizado em `deliveries`; a terceira cria a sincronização incremental.

A criação de uma nova entrega reserva primeiro o número do pedido diretamente no Supabase. Por isso, novos pedidos exigem conexão com a internet no momento do cadastro; isso elimina a possibilidade de dois aparelhos escolherem o mesmo número ao mesmo tempo.

## Criar uma cópia em outra conta Supabase

Projetos pertencem a organizações do Supabase, não diretamente a contas. Uma transferência normal preserva dados, usuários e URL, mas o Supabase bloqueia transferência entre organizações gratuitas quando a organização de origem está sob restrição de uso. Para continuar gratuito durante essa restrição, crie um **projeto novo** na outra conta e restaure uma cópia dos dados; isso é uma migração, não uma transferência.

O arquivo `fresh-project.sql` consolida `schema.sql` e as 20 migrações necessárias na ordem de dependência. Ele é destinado somente ao SQL Editor de um projeto Supabase novo e vazio. Para regenerá-lo após futuras mudanças de schema, execute `build-fresh-project.ps1`.

Procedimento:

1. Se o aplicativo antigo não abrir, mas o SQL Editor do projeto ainda estiver disponível, execute esta consulta no projeto antigo e use **Export → Download CSV**. Ela só lê dados:

   ```sql
   select jsonb_build_object(
     'app_settings', coalesce((select jsonb_agg(to_jsonb(x)) from public.app_settings x), '[]'::jsonb),
     'couriers', coalesce((select jsonb_agg(to_jsonb(x)) from public.couriers x), '[]'::jsonb),
     'deliveries', coalesce((select jsonb_agg(to_jsonb(x)) from public.deliveries x), '[]'::jsonb),
     'daily_closings', coalesce((select jsonb_agg(to_jsonb(x)) from public.daily_closings x), '[]'::jsonb),
     'delivery_tombstones', coalesce((select jsonb_agg(to_jsonb(x)) from public.delivery_tombstones x), '[]'::jsonb)
   ) as backup;
   ```

   Se o aplicativo ainda abrir, também é possível usar **Configurações → Backup dos dados**. Guarde o arquivo em local privado.
2. Na outra conta, crie um projeto Supabase gratuito novo.
3. Abra o SQL Editor desse projeto vazio e execute todo `fresh-project.sql`.
4. Em **Authentication → Users**, crie a conta de acesso com o mesmo e-mail e defina uma senha para o projeto novo. Senhas não são copiadas entre projetos. Digite a senha diretamente no painel; não a envie por mensagem.
5. Antes de importar, associe as linhas ao `user_id` da nova conta. Os IDs de usuário antigos não existem no projeto novo e não satisfazem as chaves estrangeiras nem as regras RLS.
6. Configure o aplicativo com o novo URL e a chave publicável; entre e confira entregas, entregadores, lixeira e fechamentos. Mantenha o projeto antigo intacto até confirmar a conferência.

O aplicativo reduz leituras repetidas com `sync_state`, mas os limites gratuitos do Supabase continuam existindo. As quotas atualmente publicadas incluem 500 MB de banco por projeto, 5 GB de tráfego não armazenado em cache e 2 milhões de mensagens Realtime por mês. Acompanhe o painel **Organization → Usage**; o mesmo tráfego excessivo ainda pode restringir o serviço. Consulte a [documentação de uso](https://supabase.com/docs/guides/platform/manage-your-usage) porque as quotas podem mudar.

## Acesso em produção

O primeiro acesso já foi concluído. O botão de criação de conta foi removido da tela inicial.

Em qualquer outro aparelho, use o mesmo e-mail e a mesma senha da conta já cadastrada. A área **Configurações > Acesso seguro** pode ser usada para alterar essas credenciais.

Se esquecer a senha, use **Esqueci minha senha** na tela de login. O link do e-mail retorna ao endereço publicado do aplicativo e permite definir uma senha nova para o usuário existente, sem apagar a conta ou os dados. No painel Supabase, em **Authentication → URL Configuration**, mantenha:

- **Site URL:** `https://atendimentoxburguer-arch.github.io/xburguer-entregas/`
- **Redirect URLs:** `https://atendimentoxburguer-arch.github.io/xburguer-entregas/` e `https://atendimentoxburguer-arch.github.io/xburguer-entregas/**`

Se o endereço de produção mudar, atualize esses valores para o endereço publicado atual. Links de recuperação expiram e só podem ser usados uma vez; nesse caso, solicite outro pelo login.

## Segurança

O GitHub Pages contém apenas a URL do projeto e uma chave **publishable**. Isso é esperado para aplicações frontend com Supabase, com RLS protegendo os dados.

Nunca colocar no repositório:

- `service_role`;
- senha do banco;
- access token administrativo do Supabase;
- segredos SMTP ou outros tokens privados.

As políticas usam `(select auth.uid())` para isolamento por usuário com melhor execução. O service worker ignora Supabase, autenticação, APIs e CDNs externas, evitando cache indevido de respostas sensíveis.
