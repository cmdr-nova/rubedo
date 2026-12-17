import type { Persona, PersonaDetail } from '../api';

export type PersonaSelectionState = {
  loading: boolean;
  resolving: boolean;
  personaId: string;
  detail: PersonaDetail | null;
};

/** Default model comes only from the resolved detail, never the stale list. */
export function resolvedPersonaModel(
  detail: PersonaDetail | null,
): string | null {
  return detail?.model ?? null;
}

/** Default effort comes only from the resolved detail, never the stale list. */
export function resolvedPersonaEffort(detail: PersonaDetail | null): string {
  return detail?.effort ?? 'inherit';
}

/** Block model and effort selection while catalog or detail loading is in flight
 *  or a selected persona has not resolved its full definition. */
export function isPersonaSelectionBlocked(
  state: PersonaSelectionState,
): boolean {
  return (
    state.loading || state.resolving || (!!state.personaId && !state.detail)
  );
}

/** Keep the dropdown option summary aligned with the freshly fetched revision. */
export function syncResolvedPersonaRow(
  rows: Persona[],
  detail: PersonaDetail,
): Persona[] {
  return rows.map((row) =>
    row.id === detail.id
      ? {
          id: detail.id,
          revision: detail.revision,
          name: detail.name,
          description: detail.description,
          workspace: detail.workspace,
          model: detail.model,
          effort: detail.effort,
          source: detail.source,
        }
      : row,
  );
}
