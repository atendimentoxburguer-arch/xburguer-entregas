// X-Burguer Entregas — configuração do Supabase dedicado.
// Somente URL do projeto e chave PUBLICÁVEL entram neste arquivo.
// Nunca coloque service_role, senha do banco ou outro segredo no frontend.
window.XB_SUPABASE_CONFIG = Object.freeze({
  enabled: true,
  projectUrl: 'https://ncynzqhjjmymrmxpcnon.supabase.co',
  publishableKey: 'sb_publishable_EHPyDZkNLctxA9Inc-0HxQ_dAKZmfQX',
  // Os dados já foram restaurados no projeto novo. Isso impede que um aparelho
  // antigo envie uma cópia local desatualizada por cima do banco migrado.
  autoMigrateLocalData: false,
  autoSync: true,
  realtime: true,
  provider: 'supabase'
});
