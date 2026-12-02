#include "MCLPlugin.h"

#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(MCL_PLUGIN_TESTING) && MCL_PLUGIN_TESTING
#define MCL_TESTING_BUILD 1
#else
#define MCL_TESTING_BUILD 0
#endif

#define MS(value) (UINT64_C(value) * UINT64_C(1000000))

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "FAIL at line %d: %s\n", __LINE__, #condition); exit(EXIT_FAILURE); \
} } while (0)

typedef struct {
    unsigned results;
    unsigned deactivations;
    AuthorizationResult result;
    OSStatus status;
} MockEngine;

static OSStatus setResult(AuthorizationEngineRef ref, AuthorizationResult result) {
    MockEngine *engine = (MockEngine *)ref;
    engine->results++;
    engine->result = result;
    return engine->status;
}

static OSStatus didDeactivate(AuthorizationEngineRef ref) {
    MockEngine *engine = (MockEngine *)ref;
    engine->deactivations++;
    return engine->status;
}

static void checkExports(const char *binary) {
    int descriptors[2];
    CHECK(pipe(descriptors) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        close(descriptors[0]);
        if (dup2(descriptors[1], STDOUT_FILENO) < 0) _exit(126);
        close(descriptors[1]);
        execl("/usr/bin/nm", "nm", "-gjU", binary, (char *)NULL);
        _exit(127);
    }
    close(descriptors[1]);
    FILE *output = fdopen(descriptors[0], "r");
    CHECK(output != NULL);
    char symbol[128];
    CHECK(fgets(symbol, sizeof(symbol), output) != NULL);
    CHECK(strcmp(symbol, "_AuthorizationPluginCreate\n") == 0);
    CHECK(fgetc(output) == EOF && !ferror(output));
    CHECK(fclose(output) == 0);
    int status;
    pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    CHECK(waited == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("PASS single exported symbol");
}

static void checkInvocation(const AuthorizationPluginInterface *interface, AuthorizationPluginRef plugin,
                            const char *name, OSStatus callbackStatus, AuthorizationResult expected,
                            uint64_t minimumNs, uint64_t maximumNs, const char *label) {
    MockEngine engine = { .result = kAuthorizationResultUndefined, .status = callbackStatus };
    AuthorizationMechanismRef mechanism = NULL;
    CHECK(interface->MechanismCreate(plugin, (AuthorizationEngineRef)&engine, name, &mechanism) == 0 && mechanism);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CHECK(interface->MechanismInvoke(mechanism) == callbackStatus);
    uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
    CHECK(elapsed >= minimumNs && elapsed < maximumNs);
    CHECK(engine.results == 1 && engine.result == expected && !engine.deactivations);
    CHECK(interface->MechanismDeactivate(mechanism) == callbackStatus);
    CHECK(interface->MechanismDestroy(mechanism) == 0);
    CHECK(engine.results == 1 && engine.deactivations == 1);
    printf("PASS %s %s (%.3f ms); callback status %d\n", label ? label : name,
           expected == kAuthorizationResultAllow ? "allowed" : "denied", elapsed / 1e6, (int)callbackStatus);
}

static void checkLifecycle(const AuthorizationPluginInterface *interface, AuthorizationPluginRef plugin,
                           const char *name, OSStatus callbackStatus) {
    checkInvocation(interface, plugin, name, callbackStatus, kAuthorizationResultDeny, 0, MS(200), NULL);
}

// MARK: - Mock broker on a real AF_UNIX socket

typedef enum {
    MockAllow,
    MockAllowFalse,
    MockWrongNonce,
    MockOversized,
    MockSilent,
    MockEmptyFrame,
    MockMalformedJSON,
    MockAllowAsNumber,
    MockWrongKind,
} MockScenario;

typedef struct {
    int listener;
    MockScenario scenario;
    int connections;
    int validRequest;
} MockBroker;

static int readExactly(int fd, uint8_t *bytes, size_t length) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = recv(fd, bytes + offset, length - offset, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        offset += (size_t)count;
    }
    return 1;
}

static void writeFrame(int fd, const char *body, uint32_t declared) {
    uint8_t header[4] = { (uint8_t)(declared >> 24), (uint8_t)(declared >> 16), (uint8_t)(declared >> 8), (uint8_t)declared };
    (void)send(fd, header, sizeof(header), 0);
    if (body && *body) (void)send(fd, body, strlen(body), 0);
}

static void *serveMock(void *context) {
    MockBroker *broker = context;
    struct pollfd ready = { .fd = broker->listener, .events = POLLIN, .revents = 0 };
    if (poll(&ready, 1, 400) != 1) return NULL;
    int fd = accept(broker->listener, NULL, NULL);
    if (fd < 0) return NULL;
    broker->connections++;
    int one = 1;
    struct timeval timeout = { .tv_sec = 2, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

    static const char prefix[] = "{\"version\":1,\"kind\":\"unlock_check\",\"nonce\":\"";
    uint8_t header[4];
    char request[256] = {0};
    char nonce[33] = {0};
    if (readExactly(fd, header, 4)) {
        uint32_t length = ((uint32_t)header[0] << 24) | ((uint32_t)header[1] << 16) | ((uint32_t)header[2] << 8) | header[3];
        if (length == sizeof(prefix) - 1 + 32 + 2 && readExactly(fd, (uint8_t *)request, length) &&
            memcmp(request, prefix, sizeof(prefix) - 1) == 0 && strcmp(request + length - 2, "\"}") == 0) {
            memcpy(nonce, request + sizeof(prefix) - 1, 32);
            broker->validRequest = strspn(nonce, "0123456789abcdef") == 32;
        }
    }
    char reply[9000];
    switch (broker->scenario) {
    case MockAllow:
    case MockAllowFalse:
    case MockWrongNonce:
        if (broker->scenario == MockWrongNonce) nonce[0] = nonce[0] == 'a' ? 'b' : 'a';
        snprintf(reply, sizeof(reply), "{\"version\":1,\"kind\":\"unlock_decision\",\"allow\":%s,\"nonce\":\"%s\"}",
                 broker->scenario == MockAllowFalse ? "false" : "true", nonce);
        writeFrame(fd, reply, (uint32_t)strlen(reply));
        break;
    case MockOversized:
        memset(reply, ' ', 8193);
        reply[8193] = '\0';
        writeFrame(fd, reply, 8193);
        break;
    case MockEmptyFrame:
        writeFrame(fd, NULL, 0);
        break;
    case MockMalformedJSON:
        writeFrame(fd, "{\"version\":1,\"kind\":", (uint32_t)strlen("{\"version\":1,\"kind\":"));
        break;
    case MockAllowAsNumber:
    case MockWrongKind:
        snprintf(reply, sizeof(reply), "{\"version\":1,\"kind\":\"%s\",\"allow\":%s,\"nonce\":\"%s\"}",
                 broker->scenario == MockWrongKind ? "unlock_check" : "unlock_decision",
                 broker->scenario == MockAllowAsNumber ? "1" : "true", nonce);
        writeFrame(fd, reply, (uint32_t)strlen(reply));
        break;
    case MockSilent:
        break;
    }
    // Hold the connection until the plug-in closes it (EOF) so "silent" really is silent.
    uint8_t drain;
    while (recv(fd, &drain, 1, 0) > 0) {}
    close(fd);
    return NULL;
}

static void runMockScenario(const AuthorizationPluginInterface *interface, AuthorizationPluginRef plugin,
                            const char *name, const char *socketPath, MockScenario scenario, AuthorizationResult expected,
                            uint64_t minimumNs, uint64_t maximumNs, int expectConnection, const char *label) {
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    CHECK(strlen(socketPath) < sizeof(address.sun_path));
    address.sun_len = (unsigned char)sizeof(address);
    address.sun_family = AF_UNIX;
    strcpy(address.sun_path, socketPath);
    unlink(socketPath);
    MockBroker broker = { .listener = socket(AF_UNIX, SOCK_STREAM, 0), .scenario = scenario };
    CHECK(broker.listener >= 0);
    CHECK(bind(broker.listener, (const struct sockaddr *)&address, sizeof(address)) == 0);
    CHECK(listen(broker.listener, 4) == 0);
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, serveMock, &broker) == 0);
    checkInvocation(interface, plugin, name, errAuthorizationSuccess, expected, minimumNs, maximumNs, label);
    CHECK(pthread_join(thread, NULL) == 0);
    CHECK(close(broker.listener) == 0 && unlink(socketPath) == 0);
    CHECK(broker.connections == expectConnection);
    CHECK(!expectConnection || broker.validRequest);
}

static void checkMockBroker(const AuthorizationPluginInterface *interface, AuthorizationPluginRef plugin) {
    char directory[] = "/private/tmp/mcl-abi.XXXXXX";
    CHECK(mkdtemp(directory) != NULL && chmod(directory, 0700) == 0);
    char socketPath[PATH_MAX];
    snprintf(socketPath, sizeof(socketPath), "%s/locked-use.sock", directory);
    CHECK(setenv("MCL_LOCKED_USE_TEST_SOCKET", socketPath, 1) == 0);
#if MCL_TESTING_BUILD
    checkInvocation(interface, plugin, "unlock", errAuthorizationSuccess, kAuthorizationResultDeny, 0, MS(200),
                    "unlock (test socket missing)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockAllow, kAuthorizationResultAllow, 0, MS(200), 1,
                    "unlock (valid nonce, allow:true)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockAllowFalse, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (allow:false)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockWrongNonce, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (mismatched nonce)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockOversized, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (8193-byte frame)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockEmptyFrame, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (zero-length frame)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockMalformedJSON, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (malformed JSON)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockAllowAsNumber, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (allow:1 is not boolean)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockWrongKind, kAuthorizationResultDeny, 0, MS(200), 1,
                    "unlock (wrong reply kind)");
    runMockScenario(interface, plugin, "probe", socketPath, MockAllow, kAuthorizationResultDeny, 0, MS(200), 0,
                    "probe (never contacts a willing broker)");
    runMockScenario(interface, plugin, "unlock", socketPath, MockSilent, kAuthorizationResultDeny, MS(100), MS(250), 1,
                    "unlock (silent broker timeout)");
#else
    // Production builds must ignore the test override: a willing mock broker is never even contacted.
    runMockScenario(interface, plugin, "unlock", socketPath, MockAllow, kAuthorizationResultDeny, 0, MS(200), 0,
                    "unlock (production ignores MCL_LOCKED_USE_TEST_SOCKET)");
#endif
    CHECK(unsetenv("MCL_LOCKED_USE_TEST_SOCKET") == 0);
    CHECK(rmdir(directory) == 0);
}

int main(int argc, char **argv) {
    if (argc != 2) { fprintf(stderr, "Usage: %s <bundle executable>\n", argv[0]); return 2; }
    signal(SIGPIPE, SIG_IGN);
    CHECK(unsetenv("MCL_LOCKED_USE_TEST_SOCKET") == 0);
    char binary[PATH_MAX];
    CHECK(realpath(argv[1], binary) != NULL);
    checkExports(binary);
    void *bundle = dlopen(binary, RTLD_LOCAL | RTLD_NOW);
    if (!bundle) { fprintf(stderr, "dlopen: %s\n", dlerror()); return EXIT_FAILURE; }
    __typeof__(&AuthorizationPluginCreate) create = dlsym(bundle, "AuthorizationPluginCreate");
    CHECK(create != NULL);
    AuthorizationCallbacks callbacks = { .version = kAuthorizationCallbacksVersion, .DidDeactivate = didDeactivate };
    AuthorizationPluginRef plugin = NULL;
    const AuthorizationPluginInterface *interface = NULL;
    CHECK(create(&callbacks, &plugin, &interface) != 0 && !plugin && !interface);
    callbacks.SetResult = setResult;
    CHECK(create(&callbacks, &plugin, &interface) == 0 && plugin && interface);
    CHECK(interface->version == kAuthorizationPluginInterfaceVersion);
    CHECK(interface->PluginDestroy && interface->MechanismCreate && interface->MechanismInvoke &&
          interface->MechanismDeactivate && interface->MechanismDestroy);
    puts("PASS handshake and callback validation");
    MockEngine engine = {0};
    AuthorizationMechanismRef unknown = &engine;
    CHECK(interface->MechanismCreate(plugin, (AuthorizationEngineRef)&engine, "unknown", &unknown) == errAuthorizationDenied);
    CHECK(!unknown && !engine.results && !engine.deactivations);
    puts("PASS unknown mechanism rejected");
    checkLifecycle(interface, plugin, "probe", errAuthorizationSuccess);
    checkLifecycle(interface, plugin, "unlock", errAuthorizationSuccess);
    checkLifecycle(interface, plugin, "probe", errAuthorizationInternal);
    checkMockBroker(interface, plugin);
    printf("PASS all checks (%s build)\n", MCL_TESTING_BUILD ? "MCL_PLUGIN_TESTING" : "production");
    CHECK(interface->PluginDestroy(plugin) == 0);
    CHECK(dlclose(bundle) == 0);
    return EXIT_SUCCESS;
}
