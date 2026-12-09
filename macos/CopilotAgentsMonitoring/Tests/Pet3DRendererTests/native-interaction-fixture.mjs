// Headless cross-language fixture: consume the real native document-start
// script, then emit actual page hit data for the Swift pointer-router checks.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { createContext, Script } from 'node:vm';
import * as THREE from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor/three.module.js';
import * as rigs from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d-rigs.js';

const url = new URL('../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d.js', import.meta.url);
const source = readFileSync(url, 'utf8');
const body = source.indexOf('const handler =');
assert.ok(body > 0);
const page = new Script(source.slice(body), { filename: 'pet3d.js' });

export function boot(script, { rendererError } = {}) {
  let frame, rig, camera;
  const messages = [];
  class WebGLRenderer {
    constructor() { if (rendererError) throw rendererError; }
    setClearColor() {}
    setPixelRatio() {}
    setSize() {}
    setAnimationLoop(callback) { frame = callback; }
    render() {}
    getContext() { return { getContextAttributes: () => ({ alpha: true }) }; }
    dispose() {}
    forceContextLoss() {}
  }
  const element = { addEventListener() {}, removeEventListener() {}, remove() {} };
  const document = { ...element, hidden: false, getElementById: () => element };
  const window = {
    ...element, innerWidth: 240, innerHeight: 200, matchMedia: () => ({ matches: false }),
    webkit: { messageHandlers: { pet3d: { postMessage(message) {
      messages.push(JSON.parse(JSON.stringify(message)));
    } } } },
  };
  const context = createContext({
    ...rigs, window, document, THREE: { ...THREE, WebGLRenderer },
    createPetRig: token => (rig = rigs.createPetRig(token)),
    createPetCamera: () => (camera = rigs.createPetCamera()),
  });
  new Script(script, { filename: 'native-document-start.js' }).runInContext(context);
  page.runInContext(context);
  frame(0);
  assert.deepEqual(messages.map(({ type }) => type), ['ready', 'hit']);
  return { window, rig, camera, hitMessage: messages[1], advance: time => frame?.(time) };
}

// The Swift harness runs this file directly; renderer tests import boot().
if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const [owlScript, spiderScript] = JSON.parse(readFileSync(0, 'utf8'));
  const owl = boot(owlScript);
  const spider = boot(spiderScript);
  try {
    assert.equal(owl.rig.species, 'owl');
    assert.ok(owl.rig.flaps.length === 2 && owl.rig.legs.length === 0);
    assert.equal(Object.getOwnPropertyDescriptor(owl.window, 'pet3dSpecies').writable, false);
    assert.equal(spider.rig.species, 'spider');
    const parts = [];
    spider.rig.body.traverse(node => { if (node.isMesh) parts.push(node); });
    const ray = new THREE.Raycaster();
    function visible([x, y]) {
      ray.setFromCamera(new THREE.Vector2(2 * x / 240 - 1, 1 - 2 * y / 200), spider.camera);
      return ray.intersectObjects(parts, false).length > 0;
    }
    const hit = [130, 126], gap = [104, 160], outside = [242, 126];
    assert.ok(visible(hit), 'The hit point is on the model mesh');
    assert.ok(visible([92, 160]) && visible([128, 160]), 'Visible spider legs bracket the real gap');
    assert.equal(visible(gap), false);
    assert.equal(visible(outside), false);
    process.stdout.write(JSON.stringify({ owl: owl.rig.species, message: spider.hitMessage, hit, gap, outside }));
  } finally {
    owl.window.pet3dNative.dispose();
    spider.window.pet3dNative.dispose();
  }
}
