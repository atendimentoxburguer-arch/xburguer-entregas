param(
  [string]$RepositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
)

$migrationOrder = @(
  '20260912_guard_closing_metric_consistency.sql',
  '20260913_harden_closing_and_delivery_integrity_v2.sql',
  '20260913_add_delivery_consistency_constraints_v2.sql',
  '20260918_harden_runtime_integrity_and_rpc_access_v3.sql',
  '20260918_add_authoritative_backup_restore_admin_rpcs_v4.sql',
  '20260918_enforce_delivery_value_and_address_v5.sql',
  '20260918_strengthen_closing_snapshot_validation_v6.sql',
  '20260918_add_atomic_backup_restore_v7.sql',
  '20260918_restrict_critical_rpc_execute_to_authenticated_v8.sql',
  '20260921_reopen_2026_09_20_until_explicit_finalization_v9.sql',
  '20260921_block_legacy_auto_finalize_and_require_explicit_close_v10.sql',
  '20260921_actually_reopen_2026_09_20_authoritative_v12.sql',
  '20260921_hide_internal_finalize_and_secure_explicit_rpc_v13.sql',
  '20260926_delivery_delete_tombstones_v9.sql',
  '20260918_stabilize_operational_day_and_delivery_lifecycle_v9.sql',
  '20260918_protect_closed_delivery_days_v10.sql',
  '20260918_align_backup_and_closing_validation_with_business_date_v11.sql',
  '20261204_add_lightweight_sync_revision_v1.sql',
  '20261204_batch_sync_revision_updates.sql',
  '20261204_incremental_sync_changes.sql'
)

$parts = [System.Collections.Generic.List[string]]::new()
$baseSchema = Join-Path $PSScriptRoot 'schema.sql'
if (-not (Test-Path -LiteralPath $baseSchema)) { throw 'supabase/schema.sql não foi encontrado.' }
$parts.Add("-- X-Burguer Entregas - projeto Supabase novo e vazio`r`n-- Consolidado do schema atual e das migrações mantidas no repositório.`r`n-- Execute uma vez no SQL Editor do projeto novo. Não execute no projeto atual.`r`n" + (Get-Content -LiteralPath $baseSchema -Raw))

foreach ($migration in $migrationOrder) {
  $path = Join-Path $PSScriptRoot (Join-Path 'migrations' $migration)
  if (-not (Test-Path -LiteralPath $path)) { throw "Migração ausente: $migration" }
  $parts.Add("`r`n-- Fonte: supabase/migrations/$migration`r`n" + (Get-Content -LiteralPath $path -Raw))
}

$output = Join-Path $PSScriptRoot 'fresh-project.sql'
[System.IO.File]::WriteAllText($output, ($parts -join "`r`n"), [System.Text.UTF8Encoding]::new($false))
Write-Output "Gerado $output com $($migrationOrder.Count) migrações."
