import { Matrix4, Quaternion, Vector3 } from 'three';
import { PREVIS_FPS, PREVIS_MAX_SECONDS, type PrevisKey } from './visualPrevis.mjs';

export type PhoneSpatialTake = {
  id: string;
  durationSeconds: number;
  samples: { timeSeconds: number; positionMeters: [number, number, number]; quaternionXYZW: [number, number, number, number] }[];
};

export type PhonePrevisPlayback = { take: PhoneSpatialTake; sha256: string };
type Pose = { position: Vector3; orientation: Quaternion };

export function authoredCameraPose(key: PrevisKey): Pose {
  const position = new Vector3(key.cameraX / 100, key.cameraY / 100, key.cameraZ / 100);
  const target = new Vector3(key.subjectX / 100, key.aimHeight / 100, key.subjectZ / 100);
  if (target.distanceToSquared(position) < 0.0001) target.z -= 1;
  const orientation = new Quaternion().setFromRotationMatrix(new Matrix4().lookAt(position, target, new Vector3(0, 1, 0)));
  return { position, orientation };
}

export function phoneTakeFrameCount(take: PhoneSpatialTake) {
  return Math.min(PREVIS_MAX_SECONDS * PREVIS_FPS, Math.ceil(take.durationSeconds * PREVIS_FPS) + 1);
}

export function phoneTakePose(take: PhoneSpatialTake, seconds: number, opening: Pose): Pose {
  const index = take.samples.findIndex(sample => sample.timeSeconds >= seconds);
  const to = index === -1 ? take.samples[take.samples.length - 1] : take.samples[index];
  const from = index > 0 ? take.samples[index - 1] : to;
  const t = from === to ? 0 : (seconds - from.timeSeconds) / (to.timeSeconds - from.timeSeconds);
  const offset = new Vector3(...from.positionMeters).lerp(new Vector3(...to.positionMeters), t);
  const orientation = new Quaternion(...from.quaternionXYZW).normalize()
    .slerp(new Quaternion(...to.quaternionXYZW).normalize(), t);
  return {
    position: offset.applyQuaternion(opening.orientation).add(opening.position),
    orientation: opening.orientation.clone().multiply(orientation).normalize(),
  };
}
