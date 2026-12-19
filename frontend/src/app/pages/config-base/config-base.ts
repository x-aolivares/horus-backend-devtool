import { Component, inject, signal } from '@angular/core';
import { RouterLink } from '@angular/router';
import { toApiError } from '../../core/services/api-error';
import { EnvironmentService } from '../../core/services/environment.service';
import { EmptyStateCard } from '../../components/empty-state-card/empty-state-card';
import { NoticeModal } from '../../components/notice-modal/notice-modal';
import { PageHeader } from '../../components/page-header/page-header';

@Component({
  selector: 'app-config-base-page',
  imports: [RouterLink, PageHeader, EmptyStateCard, NoticeModal],
  templateUrl: './config-base.html',
  styleUrl: './config-base.scss',
})
export class ConfigBasePage {
  private readonly envService = inject(EnvironmentService);

  readonly exists = signal<boolean | null>(null);
  readonly loading = signal(false);
  readonly busy = signal(false);
  readonly error = signal<string | null>(null);

  readonly editing = signal(false);
  readonly content = signal('');
  readonly confirmDelete = signal(false);

  constructor() {
    void this.load();
  }

  async load(): Promise<void> {
    this.loading.set(true);
    this.error.set(null);
    try {
      const res = await this.envService.reload();
      this.exists.set(!!res.base_exists);
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.loading.set(false);
    }
  }

  async edit(): Promise<void> {
    this.busy.set(true);
    this.error.set(null);
    try {
      if (this.exists()) {
        const file = await this.envService.get('base');
        this.content.set(file.content);
      } else {
        this.content.set(this.template());
      }
      this.editing.set(true);
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.busy.set(false);
    }
  }

  create(): void {
    this.content.set(this.template());
    this.editing.set(true);
    this.error.set(null);
  }

  cancel(): void {
    this.editing.set(false);
    this.content.set('');
  }

  async save(): Promise<void> {
    this.busy.set(true);
    this.error.set(null);
    try {
      await this.envService.save('base', this.content());
      this.editing.set(false);
      await this.load();
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.busy.set(false);
    }
  }

  async doDelete(): Promise<void> {
    this.confirmDelete.set(false);
    this.busy.set(true);
    this.error.set(null);
    try {
      await this.envService.delete('base');
      this.editing.set(false);
      await this.load();
    } catch (err) {
      this.error.set(toApiError(err).message);
    } finally {
      this.busy.set(false);
    }
  }

  private template(): string {
    return [
      '# Shared defaults - loaded for all environments',
      'ORG_DOMAIN=example',
      'AWS_PROFILE=base-profile',
      '# BASE_AWS_CLI options native or emulator',
      'BASE_AWS_CLI=native',
      'AWS_USER=client@example.com.pa',
      'AWS_PORT=53360',
      '# KAFKA_PATH: override opcional. Por defecto lo instala Odin en ~/.odin/tools/kafka.',
      '# Las configs quedan en devkit/kafka/config.',
      '# KAFKA_PATH=/c/Users/Workspace/.odin/tools/kafka',
      'WORKSPACE_PATH=/workspaces',
      'CLUSTER_DOMAIN=appcloud.com',
      'CIRCLECI_TOKEN=random-string',
      'BITBUCKET_TOKEN=random-string',
      '',
      '# Versiones de herramientas que el instalador garantiza (install.sh / horus setup).',
      '# Si la herramienta no está instalada (o no cumple la versión), el instalador',
      '# descarga la distribución oficial de esta versión y la activa en el PATH.',
      '# Para subir de versión, cambia el valor aquí y vuelve a ejecutar el instalador.',
      'PYTHON_VERSION=3.14.3',
      'NODE_VERSION=24.15.0',
      'NPM_VERSION=11.12.1',
      'ANGULAR_CLI_VERSION=22.1.6',
      '',
      '# Workspace de Bitbucket: el `bg-ti` de git@bitbucket.org:bg-ti/<repo>.git.',
      '# Si no está, se usa bg-ti.',
      '# BITBUCKET_WORKSPACE=bg-ti',
      '# Prefijo del slug de CircleCI. El `bb/` NO es el workspace: sale de la URL de',
      '# CircleCI. Si no está, se usa bb/<BITBUCKET_WORKSPACE>.',
      '# CIRCLECI_SLUG_PREFIX=bb/bg-ti',
      '',
      '# Repos cuyo default branch no es master y librerías del modo "Librería" (JSON).',
      '# `language` decide el archivo de versión: JAVA -> pom.xml, PYTHON -> pyproject.toml.',
      '# Los repos que no estén acá usan master como rama por defecto.',
      '# BITBUCKET_SPECIAL_DEFINITIONS=[{"language":"JAVA","default_branch":"development","repositories":["horus-common-backend-library"]},{"language":"PYTHON","default_branch":"development","repositories":["horus-common-lambda-library"]}]',
      '',
      '# Catálogo de túneles ("Workflow / Recursos"):',
      '# <cluster>=<puerto>:<nombre>,<puerto>:<nombre>;...  (el nombre puede quedar vacío).',
      'CLUSTER_PORTS=',
      '',
    ].join('\n');
  }
}
