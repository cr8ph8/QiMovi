import { useState } from 'react';
import { downloadLocalBlob } from './localDownload';
import type { WorkspaceRecord } from './types';

type Props = { draft: WorkspaceRecord | undefined; project?: never } | {
  project: { id: string; sourceHash: string }; draft?: never;
};

export function OmcExportButton({ draft, project }: Props) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const scope = project ? 'production' : 'screenplay';

  async function download() {
    const target = project ? {
      params: { projectId: project.id, sourceHash: project.sourceHash },
      revision: project.sourceHash.slice(0, 12),
    } : draft ? {
      params: { draftId: draft.id, version: String(draft.version), sha256: draft.sha256 },
      revision: `v${draft.version}`,
    } : null;
    if (busy || !target) return;
    setBusy(true);
    setError('');
    try {
      const response = await fetch(`/api/omc/${scope}?${new URLSearchParams(Object.entries(target.params))}`, { credentials: 'same-origin', redirect: 'error' });
      if (response.status === 409) throw new Error('The saved draft or production source changed. Refresh and export again.');
      if (!response.ok) throw new Error('Could not export MovieLabs OMC JSON.');
      const entities: unknown = await response.json();
      if (!Array.isArray(entities)) throw new Error('The local service returned an invalid OMC export.');
      downloadLocalBlob(new Blob([JSON.stringify(entities, null, 2)], { type: 'application/json' }), `qimovi-${scope}-${target.revision}.omc.json`);
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'MovieLabs OMC export failed.');
    } finally { setBusy(false); }
  }

  return <div>
    <button type="button" className="secondary" disabled={busy || (!project && !draft)} onClick={() => void download()}>
      {busy ? 'Exporting…' : project ? 'Export production OMC JSON' : 'Export screenplay OMC JSON'}
    </button>
    {error && <p role="alert">{error}</p>}
  </div>;
}
