import test from 'node:test';
import assert from 'node:assert/strict';
import { isVerifiedProjectInstall, resolveProjectAction } from './project-actions.mjs';

const verified = { exists: true, complete: true, knownVersion: true, integrityVerified: true };

test('verified installation defaults to using the installed version', () => {
    assert.equal(isVerifiedProjectInstall(verified), true);
    assert.equal(resolveProjectAction(verified), 'use');
});

test('verified installation can explicitly select update', () => {
    assert.equal(resolveProjectAction(verified, 'update'), 'update');
});

test('unknown, partial, or unverified installations cannot enter update mode', () => {
    const states = [
        null, {}, { ...verified, exists: false }, { ...verified, complete: false },
        { ...verified, knownVersion: false }, { ...verified, integrityVerified: false },
    ];
    for (const state of states) assert.equal(resolveProjectAction(state, 'update'), 'install');
});

test('unexpected action values fall back to using the current version', () => {
    assert.equal(resolveProjectAction(verified, 'unexpected'), 'use');
});
