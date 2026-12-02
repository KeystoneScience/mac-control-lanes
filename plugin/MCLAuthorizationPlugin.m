#include "MCLPlugin.h"
#include "MCLLeaseClient.h"

#include <stdlib.h>
#include <string.h>

typedef struct {
    OSStatus (*setResult)(AuthorizationEngineRef, AuthorizationResult);
    OSStatus (*didDeactivate)(AuthorizationEngineRef);
} MCLCallbacks;

typedef struct {
    MCLCallbacks callbacks;
    AuthorizationEngineRef engine;
    BOOL unlock;
} MCLMechanism;

static OSStatus pluginDestroy(AuthorizationPluginRef plugin) {
    free(plugin);
    return errAuthorizationSuccess;
}

static OSStatus mechanismCreate(AuthorizationPluginRef plugin, AuthorizationEngineRef engine,
                                AuthorizationMechanismId name, AuthorizationMechanismRef *outMechanism) {
    *outMechanism = NULL;
    BOOL unlock = strcmp(name, "unlock") == 0;
    if (!unlock && strcmp(name, "probe") != 0) return errAuthorizationDenied;
    MCLMechanism *mechanism = malloc(sizeof(*mechanism));
    if (!mechanism) return errAuthorizationInternal;
    *mechanism = (MCLMechanism){ .callbacks = *(const MCLCallbacks *)plugin, .engine = engine, .unlock = unlock };
    *outMechanism = mechanism;
    return errAuthorizationSuccess;
}

// "probe" never performs IPC and always denies. "unlock" allows only for a verified, nonce-bound broker lease;
// the rule's k-of-n fallback keeps the original screensaver policy available on Deny.
static OSStatus mechanismInvoke(AuthorizationMechanismRef ref) {
    const MCLMechanism *mechanism = ref;
    AuthorizationResult result = mechanism->unlock && mclQueryBrokerUnlockLease() ? kAuthorizationResultAllow
                                                                                   : kAuthorizationResultDeny;
    return mechanism->callbacks.setResult(mechanism->engine, result);
}

static OSStatus mechanismDeactivate(AuthorizationMechanismRef ref) {
    const MCLMechanism *mechanism = ref;
    return mechanism->callbacks.didDeactivate(mechanism->engine);
}

static OSStatus mechanismDestroy(AuthorizationMechanismRef mechanism) {
    free(mechanism);
    return errAuthorizationSuccess;
}

static const AuthorizationPluginInterface interface = {
    .version = kAuthorizationPluginInterfaceVersion,
    .PluginDestroy = pluginDestroy,
    .MechanismCreate = mechanismCreate,
    .MechanismInvoke = mechanismInvoke,
    .MechanismDeactivate = mechanismDeactivate,
    .MechanismDestroy = mechanismDestroy,
};

OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks,
                                   AuthorizationPluginRef *outPlugin,
                                   const AuthorizationPluginInterface **outInterface) {
    *outPlugin = NULL;
    *outInterface = NULL;
    if (callbacks->version < kAuthorizationCallbacksVersion || !callbacks->SetResult || !callbacks->DidDeactivate)
        return errAuthorizationInternal;
    MCLCallbacks *plugin = malloc(sizeof(*plugin));
    if (!plugin) return errAuthorizationInternal;
    *plugin = (MCLCallbacks){ .setResult = callbacks->SetResult, .didDeactivate = callbacks->DidDeactivate };
    *outPlugin = plugin;
    *outInterface = &interface;
    return errAuthorizationSuccess;
}
