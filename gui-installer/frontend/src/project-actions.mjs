export function isVerifiedProjectInstall(state) {
    return Boolean(state && state.exists === true && state.complete === true &&
        state.knownVersion === true && state.integrityVerified === true);
}

export function resolveProjectAction(state, requestedAction = 'use') {
    if (!isVerifiedProjectInstall(state)) return 'install';
    return requestedAction === 'update' ? 'update' : 'use';
}
