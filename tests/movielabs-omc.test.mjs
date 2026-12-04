import test from 'node:test';
import assert from 'node:assert/strict';
import { canonical, sha256 } from '../local/server/storage.mjs';
import { savedDraftOmc } from '../local/contracts/movielabs-omc.mjs';
import { exportProductionOmc } from '../local/server/movielabs-omc.mjs';

function record(kind, suffix, version, data) {
  return { id: `${kind}:${suffix}`, kind, version, data, sha256: sha256(canonical(data)) };
}
function fixture() {
  const body = 'INT. ATTIC - DAY\n\nAUNTIE\nThe seed is here.\n';
  const draft = record('screenplay-draft', 'seed', 1, { title: 'Seed Reveal', body });
  const sourceHash = sha256(body), sceneId = 'scene-1', shotId = 'shot-1';
  const project = {
    id: 'qimon', title: 'QiMon', sourceHash,
    productionDraftRef: { id: draft.id, version: draft.version, sha256: draft.sha256 },
    scenes: [{ id: sceneId, index: 1, heading: 'INT. ATTIC - DAY', shots: [{ id: shotId, label: 'Reveal', plannedDurationMs: 2500 }] }],
    cells: [{ id: 'board-1', role: 'START', sceneId, shotId, imageHash: 'a'.repeat(64), review: 'PENDING' }],
  };
  const brief = record('generation-brief', 'reveal', 1, { sourceHash, sceneId, title: 'First brief', shotIds: [shotId],
    status: 'DRAFT', basisHash: 'b'.repeat(64), cellIds: ['board-1'], initialFrameCellId: 'board-1', characterIds: [], prompt: 'Private prompt' });
  const newer = record('generation-brief', 'reveal', 2, { ...brief.data, title: 'Later brief' });
  const take = record('measured-media-take', 'clip', 1, { sourceHash, sceneId, shotId, originalFilename: 'reveal.mp4',
    origin: 'IMPORTED_USER_MEDIA', providerProvenance: 'UNVERIFIED', briefRef: { id: brief.id, sha256: brief.sha256 }, blob: { sha256: 'c'.repeat(64) } });
  const review = record('take-review', 'clip', 1, { sourceHash, sceneId, decision: 'KEEP_CANDIDATE',
    takeRef: { id: take.id, sha256: take.sha256 }, scope: 'CANDIDATE_PREFERENCE_ONLY' });
  const camera = record('camera-observation', 'reveal', 1, { sourceHash, sceneId, status: 'CANDIDATE', artifacts: [{ name: 'guide.mp4', sha256: 'd'.repeat(64), bytes: 42 }] });
  const rows = [newer, take, review, camera];
  const previousBoard = { ...project.cells[0], imageHash: '9'.repeat(64) };
  const store = {
    rawList: () => rows,
    history: id => id === draft.id ? [draft] : id === brief.id ? [brief, newer] : [],
    capturedStoryboardCells: row => row.sha256 === brief.sha256 ? [previousBoard] : project.cells,
  };
  return { store, project, draft, brief, newer, take, rows };
}

test('production export keeps the transferred draft identity and the take’s exact historical brief', () => {
  const { store, project, draft, brief, newer } = fixture();
  const entities = exportProductionOmc(store, project);
  const original = savedDraftOmc({ ...draft, version: 4, sha256: 'e'.repeat(64) }, 'qiscreenwrite');
  assert.deepEqual(entities.find(row => row.entityType === 'NarrativeScene').identifier, original.sceneRefs[0].identifier);
  const video = entities.find(row => row.name === 'reveal.mp4');
  const metadata = video.customData[0].value;
  assert.equal(metadata.brief.record.sha256, brief.sha256);
  assert.notEqual(metadata.brief.record.sha256, newer.sha256);
  assert.deepEqual(metadata.brief.asset.identifier, entities.find(row => row.name === 'First brief').identifier);
  assert.equal(metadata.review.scope, 'CANDIDATE_PREFERENCE_ONLY');
  const firstBrief = entities.find(row => row.name === 'First brief');
  const boardRef = firstBrief.customData[0].value.storyboardAssets[0];
  const board = entities.find(row => row.identifier[0].identifierValue === boardRef.identifier[0].identifierValue);
  assert.equal(board.assetFC.functionalType, 'artwork.storyboard.frame');
  assert.equal(board.customData[0].value.imageSha256, '9'.repeat(64));
  assert.ok(entities.some(row => row.name === 'Camera observation'));
  assert.ok(!JSON.stringify(entities).includes('Private prompt'));
  assert.deepEqual(entities, exportProductionOmc(store, project));
});

test('production export fails closed on a missing exact brief or modified saved provenance', () => {
  const { store, project, take, rows } = fixture();
  assert.throws(() => exportProductionOmc({ ...store, history: id => id === take.data.briefRef.id ? [] : store.history(id) }, project), /OMC_TAKE_BRIEF_MISSING/);
  rows[1] = { ...take, data: { ...take.data, originalFilename: 'changed.mp4' } };
  assert.throws(() => exportProductionOmc(store, project), /OMC_SAVED_RECORD_CHANGED/);
});
