#ifndef MCL_PLUGIN_H
#define MCL_PLUGIN_H

#include <Security/AuthorizationPlugin.h>

__attribute__((visibility("default")))
OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks,
                                   AuthorizationPluginRef *outPlugin,
                                   const AuthorizationPluginInterface **outInterface);

#endif
