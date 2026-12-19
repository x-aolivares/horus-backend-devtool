import { Component, computed, inject, signal } from '@angular/core';
import { RouterLink } from '@angular/router';
import { EnvironmentInfo } from '../../api-gen/models';
import { toApiError } from '../../core/services/api-error';
import { EnvironmentService } from '../../core/services/environment.service';
import { EmptyStateCard } from '../../components/empty-state-card/empty-state-card';
import { NoticeModal } from '../../components/notice-modal/notice-modal';
import { PageHeader } from '../../components/page-header/page-header';
import { StatusBadge } from '../../components/status-badge/status-badge';

@Component({
  selector: 'app-config-envs-page',
  imports: [RouterLink, PageHeader, EmptyStateCard, NoticeModal, StatusBadge],
  templateUrl: './config-envs.html',
  styleUrl: './config-envs.scss',
})
export class ConfigEnvsPage {
  private readonly envService = inject(EnvironmentService);

  readonly environments = signal<EnvironmentInfo[] | null>(null);
  readonly loading = signal(false);
  readonly error = signal<string | null>(null);
  readonly warnings = signal<string[]>([]);
  readonly busy = signal(false);

  // Editor
  readonly editing = signal(false);
  readonly isNew = signal(false);
  readonly envName = signal('');
  readonly content = signal('');
  readonly originalName = signal('');

  // Confirm delete
  readonly pendingDelete = signal<EnvironmentInfo | null>(null);

  readonly sorted = computed(() => {
    const all = this.environments() ?? [];
    return [...all].sort((a, b) => a.env.localeCompare(b.env));
  });

  readonly derivedName = computed(() => {
    const parsed = this.parseEnv(this.content());
    return (parsed['AWS_ENVIRONMENT'] || '').trim();
  });

  constructor() {
    void this.load();
  }

  async load(): Promise<void> {
    this.loading.set(true);
    this.error.set(null);
    try {
      const res = await this.envService.reload();
      this.environments.set(res.environments);
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.loading.set(false);
    }
  }

  startCreate(): void {
    this.isNew.set(true);
    this.envName.set('');
    this.content.set(this.template());
    this.originalName.set('');
    this.editing.set(true);
    this.error.set(null);
    this.warnings.set([]);
  }

  async startEdit(env: EnvironmentInfo): Promise<void> {
    this.busy.set(true);
    this.error.set(null);
    this.warnings.set([]);
    try {
      const file = await this.envService.get(env.env);
      this.isNew.set(false);
      this.envName.set(file.env);
      this.originalName.set(file.env);
      this.content.set(file.content);
      this.editing.set(true);
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.busy.set(false);
    }
  }

  cancelEdit(): void {
    this.editing.set(false);
    this.isNew.set(false);
    this.envName.set('');
    this.content.set('');
    this.originalName.set('');
    this.warnings.set([]);
  }

  async save(): Promise<void> {
    this.error.set(null);
    this.warnings.set([]);

    const parsed = this.parseEnv(this.content());
    let name = this.isNew() ? (parsed['AWS_ENVIRONMENT'] || '').trim() : this.envName().trim();
    if (!name) {
      name = this.envName().trim();
    }

    const warnings: string[] = [];

    if (!name) {
      this.error.set('Define AWS_ENVIRONMENT en el contenido (ese valor será el nombre del ambiente).');
      return;
    }
    if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name) || name === 'base' || name.endsWith('.example')) {
      this.error.set("Nombre inválido (AWS_ENVIRONMENT). Usa letras/números/._- y no uses 'base' ni '.example'.");
      return;
    }

    if (this.isNew()) {
      const exists = (this.environments() ?? []).some((e) => e.env.toLowerCase() === name.toLowerCase());
      if (exists) {
        this.error.set(`Ya existe un ambiente con el nombre "${name}". Cambia AWS_ENVIRONMENT para usar otro nombre.`);
        return;
      }
    }

    const required = this.requiredEnvKeys();
    const missing = required.filter((k) => !((parsed[k] || '').trim()));
    if (missing.length > 0) {
      warnings.push(`Campos requeridos sin valor: ${missing.join(', ')}.`);
    }

    if (warnings.length > 0) {
      this.warnings.set(warnings);
      // Advertencias de campos requeridos: bloquea guardado hasta completarlos.
      return;
    }

    this.busy.set(true);
    try {
      await this.envService.save(name, this.content());
      this.cancelEdit();
      await this.load();
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.busy.set(false);
    }
  }

  askDelete(env: EnvironmentInfo): void {
    this.pendingDelete.set(env);
  }

  cancelDelete(): void {
    this.pendingDelete.set(null);
  }

  async confirmDelete(): Promise<void> {
    const env = this.pendingDelete();
    this.pendingDelete.set(null);
    if (!env) return;
    this.busy.set(true);
    this.error.set(null);
    try {
      await this.envService.delete(env.env);
      if (this.originalName() === env.env) this.cancelEdit();
      await this.load();
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.busy.set(false);
    }
  }

  private parseEnv(content: string): Record<string, string> {
    const out: Record<string, string> = {};
    for (const raw of content.split(/\r?\n/)) {
      const line = raw.trim();
      if (!line || line.startsWith('#')) continue;
      const m = line.match(/^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/);
      if (m?.[1] !== undefined) out[m[1]] = (m[2] ?? '').trim();
    }
    return out;
  }

  private requiredEnvKeys(): string[] {
    // Basado en env.environment.example (campos esenciales).
    return ['AWS_PROFILE', 'AWS_ENVIRONMENT', 'AWS_REGION', 'DB_PORT', 'KAFDROP_PORT', 'DATABRICKS_PORT'];
  }

  private template(): string {
    return [
      '# Ambiente (completa los valores)',
      '# Copia basada en env.environment.example.',
      '# Un ambiente local (MySQL nativo, sin SSM) se declara con DB_MODE=local o',
      '# AWS_ENVIRONMENT=local.',
      'AWS_PROFILE=example-profile',
      'AWS_ENVIRONMENT=env',
      'AWS_REGION=region',
      '# Opcional — apunta AWS a un endpoint local (ej. LocalStack).',
      '# AWS_ENDPOINT_URL=',
      'AWS_INSTANCE=i-uuid',
      'AWS_CLUSTER=uuid',
      '# El puerto LOCAL donde escucha el túnel SSM a la base (no el de MySQL).',
      'DB_PORT=8101',
      'KAFDROP_PORT=9000',
      'DATABRICKS_PORT=4434',
      'AWS_HOST=example-commons-data-infra-${AWS_ENVIRONMENT}-aurora-cluster.cluster-${AWS_CLUSTER}.${AWS_REGION}.rds.amazonaws.com',
      'DATABRICKS_HOST=example-lakehouse-${AWS_ENVIRONMENT}.cloud.databricks.com',
      '',
      '# Region Sync — conexión directa opcional a la base (sin túnel SSM).',
      '# Si faltan AWS_INSTANCE/AWS_HOST/AWS_PORT, el diff de DB usa estos valores.',
      '# DB_MYSQL_PORT es el puerto de MySQL; DB_PORT (arriba) es el del túnel.',
      '# DB_HOST=',
      '# DB_MYSQL_PORT=3306',
      '# DB_USER=',
      '# DB_PASSWORD=',
      '',
      '# Opcional — tope de ejecución (ms) para las consultas de "Ejecutar SQL".',
      '# 0 desactiva el tope.',
      '# DB_QUERY_TIMEOUT_MS=60000',
      '',
    ].join('\n');
  }
}
