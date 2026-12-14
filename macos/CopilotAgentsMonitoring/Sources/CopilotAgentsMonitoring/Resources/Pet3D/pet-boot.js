// Page entry: species with painted 2.5D assets use the 2.5D renderer, every
// other species the procedural three.js pet (pet3d.js, unchanged). The
// species is the immutable document-start token from the native enum; only
// these fixed module paths can be imported.
const PET25D_SPECIES = Object.freeze({
  cat: () => Promise.all([
    import('./pet25d-cat-rigs.js'),
    import('./pet25d-cat-walk.js'),
    import('./pet25d-cat-trans.js'),
    import('./pet25d-cat-totype.js'),
  ]).then(([rigs, walk, trans, totype]) => ({
    rigs: rigs.default,
    sprites: { cat_walk: walk.default, cat_trans: trans.default, cat_totype: totype.default },
  })),
  dog: () => Promise.all([
    import('./pet25d-dog-rigs.js'),
    import('./pet25d-dog-walk.js'),
    import('./pet25d-dog-trans.js'),
    import('./pet25d-dog-totype.js'),
  ]).then(([rigs, walk, trans, totype]) => {
    const turn = walk.default.turn;
    if (!turn || turn.fullTurn !== true) throw new Error('Missing dog turn action');
    return {
      rigs: rigs.default,
      sprites: { dog_walk: walk.default, dog_turn: turn, dog_trans: trans.default, dog_totype: totype.default },
    };
  }),
});

const species = window.pet3dSpecies;
try {
  if (typeof species === 'string' && Object.hasOwn(PET25D_SPECIES, species)) {
    const { startPaintedPet } = await import('./pet25d-page.js');
    await startPaintedPet(species, PET25D_SPECIES[species]);
  } else {
    await import('./pet3d.js');
  }
} catch (_) {
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pet3d;
  try { if (handler) handler.postMessage({ type: 'error', message: 'Pet page failed to start' }); } catch (_) { /* native side gone */ }
}
