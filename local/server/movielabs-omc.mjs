import { omcEntity, omcMetadata, omcRecord, omcReference, screenplayOmc } from '../contracts/movielabs-omc.mjs';
import { canonical, check, sha256 } from './storage.mjs';

export function exportProductionOmc(store, project) {
  const { id, title, sourceHash, productionDraftRef } = project;
  const draft = productionDraftRef && store.history(productionDraftRef.id).find(record =>
    record.kind === 'screenplay-draft' && record.version === productionDraftRef.version && record.sha256 === productionDraftRef.sha256);
  check(!productionDraftRef || (draft && sha256(draft.data.body) === sourceHash), 'OMC_PRODUCTION_SOURCE_CHANGED', 409);
  const { entities, work, script, sceneRefs } = screenplayOmc({
    title, identity: draft?.id ?? `production:${id}`, sourceSha256: sourceHash, body: draft?.data.body,
    revision: productionDraftRef, app: 'qimovi',
  });
  const refs = (type, ...parts) => omcReference(type, id, sourceHash, ...parts);
  const records = store.rawList().filter(record => record.data.sourceHash === sourceHash);
  const recordsByScene = Map.groupBy(records, record => record.data.sceneId);
  const cellsByScene = Map.groupBy(project.cells, cell => cell.sceneId);
  const exportedBriefs = new Set();
  const revisionRef = (type, record) => refs(type, record.id, record.version, record.sha256);

  const filmContext = refs('production-context');
  entities[0].Context.push(filmContext);
  const productionScenes = [];
  for (const [index, scene] of project.scenes.entries()) {
    const sceneRef = refs('production-scene', scene.id);
    const context = refs('scene-context', scene.id);
    const assets = [];
    const shotAssets = new Map();
    productionScenes.push(sceneRef);
    for (const shot of scene.shots) {
      const ref = refs('planned-shot', scene.id, shot.id);
      const shotContext = refs('shot-context', scene.id, shot.id);
      shotAssets.set(shot.id, { ref, context: shotContext, assets: [] });
      assets.push(ref);
      entities.push(omcEntity('Asset', ref, {
        name: shot.label, assetFC: { functionalType: 'shot' }, Context: [shotContext],
        customData: omcMetadata({ shotId: shot.id, plannedDurationMs: shot.plannedDurationMs, status: 'PLANNED' }),
      }));
    }

    function addAsset(ref, name, functionalType, shotId, metadata) {
      const shot = shotAssets.get(shotId);
      (shot?.assets ?? assets).push(ref);
      entities.push(omcEntity('Asset', ref, {
        name, assetFC: { functionalType }, Context: [shot?.context ?? context],
        customData: omcMetadata(metadata),
      }));
    }

    const exportedCells = new Set();
    function addStoryboard(cell) {
      const ref = refs('storyboard-frame', cell.id, cell.candidateSha256 ?? cell.imageHash ?? null);
      const key = ref.identifier[0].identifierValue;
      if (exportedCells.has(key)) return ref;
      exportedCells.add(key);
      const record = cell.candidateRecordId
        ? { id: cell.candidateRecordId, version: cell.candidateVersion, sha256: cell.candidateSha256 }
        : null;
      addAsset(ref, `Storyboard ${cell.role} · ${cell.id}`,
        'artwork.storyboard.frame', cell.shotId, {
          cellId: cell.id, imageSha256: cell.imageHash, role: cell.role, status: cell.review,
          ...(record ? { record } : {}),
          ...(cell.originCameraRef ? { cameraRef: cell.originCameraRef } : {}),
          ...(cell.originDccReturnRef ? { dccRef: cell.originDccReturnRef } : {}),
        });
      return ref;
    }

    for (const cell of cellsByScene.get(scene.id) ?? []) addStoryboard(cell);

    function addBrief(record) {
      const ref = revisionRef('generation-brief', record);
      const key = ref.identifier[0].identifierValue;
      if (exportedBriefs.has(key)) return ref;
      const data = record.data;
      check(record.kind === 'generation-brief' && sha256(canonical(data)) === record.sha256, 'OMC_SAVED_RECORD_CHANGED', 409);
      exportedBriefs.add(key);
      const captured = store.capturedStoryboardCells(record);
      const capturedById = new Map((captured ?? []).map(cell => [cell.id, cell]));
      const storyboardAssets = data.cellIds.flatMap(id => {
        const cell = capturedById.get(id);
        return cell ? [addStoryboard(cell)] : [];
      });
      const briefContext = revisionRef('generation-brief-context', record);
      entities.push(omcEntity('Asset', ref, {
        name: data.title,
        Context: [context, briefContext],
        customData: omcMetadata({
          record: omcRecord(record), status: data.status, basisSha256: data.basisHash,
          shotIds: data.shotIds, storyboardCellIds: data.cellIds, openingCellId: data.initialFrameCellId,
          characterIds: data.characterIds, mediaInputs: data.mediaInputs ?? [],
          storyboardAssets,
          ...(data.contextBundleRef ? { contextBundle: data.contextBundleRef } : {}),
        }),
      }));
      entities.push(omcEntity('Context', briefContext, {
        contextType: 'production', ForEntity: [ref], usedIn: { ProductionScene: [sceneRef] },
        ...(storyboardAssets.length ? { uses: { Asset: storyboardAssets } } : {}),
      }));
      return ref;
    }

    const sceneRecords = recordsByScene.get(scene.id) ?? [];
    const reviews = new Map(sceneRecords.filter(record => record.kind === 'take-review').map(record => [record.data.takeRef.id, record]));
    for (const record of sceneRecords) {
      const data = record.data;
      if (record.kind === 'generation-brief') {
        assets.push(addBrief(record));
      } else if (record.kind === 'camera-observation' || record.kind === 'shot-keyframes') {
        check(sha256(canonical(data)) === record.sha256, 'OMC_SAVED_RECORD_CHANGED', 409);
        addAsset(revisionRef('camera-guide', record), record.kind === 'shot-keyframes' ? 'Shot keyframes' : 'Camera observation',
          'technicalReferenceMaterial', data.shotId, { record: omcRecord(record), kind: record.kind, status: data.status, artifacts: data.artifacts });
      } else if (record.kind === 'measured-media-take') {
        check(sha256(canonical(data)) === record.sha256, 'OMC_SAVED_RECORD_CHANGED', 409);
        const brief = data.briefRef && store.history(data.briefRef.id).find(row => row.sha256 === data.briefRef.sha256);
        check(!data.briefRef || (brief && brief.data.sceneId === scene.id && brief.data.sourceHash === sourceHash), 'OMC_TAKE_BRIEF_MISSING', 409);
        const briefRef = brief && addBrief(brief);
        const review = reviews.get(record.id);
        const exactReview = review?.data.takeRef.sha256 === record.sha256;
        check(!exactReview || sha256(canonical(review.data)) === review.sha256, 'OMC_SAVED_RECORD_CHANGED', 409);
        addAsset(revisionRef('measured-take', record), data.originalFilename, 'shot', data.shotId, {
          record: omcRecord(record), mediaSha256: data.blob.sha256, origin: data.origin,
          providerProvenance: data.providerProvenance,
          ...(brief ? { brief: { record: omcRecord(brief), asset: briefRef } } : {}),
          ...(data.retainedSource ? { retainedSource: data.retainedSource } : {}),
          ...(exactReview ? { review: { ...omcRecord(review), decision: review.data.decision, scope: review.data.scope } } : {}),
        });
      }
    }
    entities.push(omcEntity('ProductionScene', sceneRef, {
      name: scene.heading, sceneHeader: scene.heading, Context: [context],
      customData: omcMetadata({ sceneId: scene.id, ordinal: scene.index, sourceSha256: sourceHash }),
    }));
    entities.push(omcEntity('Context', context, {
      contextType: 'production', ForEntity: [sceneRef],
      uses: { Asset: [script] },
      ...(assets.length ? { has: { Asset: assets } } : {}),
      ...(sceneRefs[index] ? { represents: { NarrativeScene: [sceneRefs[index]] } } : {}),
    }));
    for (const shot of shotAssets.values()) {
      entities.push(omcEntity('Context', shot.context, {
        contextType: 'production', ForEntity: [shot.ref], usedIn: { ProductionScene: [sceneRef] },
        ...(shot.assets.length ? { has: { Asset: shot.assets } } : {}),
      }));
    }
  }
  entities.push(omcEntity('Context', filmContext, {
    contextType: 'production', ForEntity: [work], has: { ProductionScene: productionScenes },
    customData: omcMetadata({ projectId: id, sourceSha256: sourceHash }),
  }));
  return entities;
}
