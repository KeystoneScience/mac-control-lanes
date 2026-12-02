#ifndef MCL_LEASE_CLIENT_H
#define MCL_LEASE_CLIENT_H

#include <objc/objc.h>

#define MCL_LEASE_MAX_FRAME 8192u
#define MCL_LEASE_DEADLINE_NS UINT64_C(120000000)
#define MCL_LEASE_SOCKET_PATH "/Library/Application Support/MacControlLanes/run/locked-use.sock"

/// Asks the broker whether an unconsumed locked-use lease exists for this unlock evaluation.
/// Returns YES only for a verified broker reply `{"version":1,"kind":"unlock_decision","allow":true}`
/// echoing the exact nonce sent, within 120 ms. Every other outcome returns NO.
__attribute__((visibility("hidden"))) BOOL mclQueryBrokerUnlockLease(void);

#endif
