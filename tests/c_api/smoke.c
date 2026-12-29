#include "uWebZockets.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <process.h>
#include <windows.h>
#define close_socket(s) closesocket(s)
#define get_pid() ((unsigned int)_getpid())
#else
#include <errno.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>
#define close_socket(s) close(s)
#define get_pid() ((unsigned int)getpid())
#endif

#include <stdint.h>
#include <string.h>

#ifdef _WIN32
/* Bypass stdio buffers and locks so a stuck smoke leaves its last phase. */
static void smoke_log(const char *message)
{
    DWORD written;
    WriteFile(GetStdHandle(STD_ERROR_HANDLE), message, (DWORD) strlen(message), &written, NULL);
}

enum { smoke_timeout_ms = 60000, smoke_timeout_exit = 124 };

/* The standalone process exits with main, including on assertion failures. */
static DWORD WINAPI watchdog(void *unused)
{
    (void) unused;
    Sleep(smoke_timeout_ms);
    TerminateProcess(GetCurrentProcess(), smoke_timeout_exit);
    return 0;
}
#define smoke_phase(name) smoke_log("C smoke phase: " name "\n")
#else
#define smoke_phase(name) ((void) 0)
#endif

struct lifecycle_context {
    uwz_app **app;
    uwz_error response_result;
    uwz_error shutdown_result;
    uwz_error destroy_result;
    bool called;
};

static uwz_slice make_slice(const char *value)
{
    uwz_slice slice;

    slice.data = (const uint8_t *) value;
    slice.length = strlen(value);
    return slice;
}

static void route_handler(
    const uwz_request *request,
    uwz_response *response,
    void *user_data
)
{
    struct lifecycle_context *context = user_data;

    (void) request;
    smoke_phase("handler");
    context->called = true;
    context->response_result = uwz_response_end(
        response,
        make_slice("200 OK"),
        make_slice("ok")
    );
    smoke_phase("shutdown");
    context->shutdown_result = uwz_app_shutdown(*context->app);
    smoke_phase("destroy in handler");
    context->destroy_result = uwz_app_destroy(context->app);
}

static uwz_middleware_result middleware(
    const uwz_request *request,
    uwz_response *response,
    void *user_data
)
{
    (void) request;
    (void) response;
    (void) user_data;
    return UWZ_MIDDLEWARE_CONTINUE;
}

static int smoke(void)
{
    static const char route[] = "/query";
    static const char trace_route[] = "/trace";
    static const char bad_address[] = "not-an-ip-address";
    static const char request[] =
        "QUERY /query HTTP/1.1\r\n"
        "Host: localhost\r\n"
        "Connection: close\r\n"
        "Content-Type: application/octet-stream\r\n"
        "Content-Length: 0\r\n\r\n";
    struct lifecycle_context context;
    struct sockaddr_in address;
    uwz_app *app = NULL;
    uwz_error result;
    uint16_t port = 0;
#ifdef _WIN32
    SOCKET client = INVALID_SOCKET;
    WSADATA wsa_data;
    const ULONGLONG started = GetTickCount64();
    HANDLE timer = CreateThread(NULL, 0, watchdog, NULL, 0, NULL);
    if (timer == NULL)
        return 101;
    CloseHandle(timer);
    smoke_phase("startup");
    if (WSAStartup(MAKEWORD(2, 2), &wsa_data) != 0)
        return 100;
#else
    int client = -1;
#endif
    size_t sent = 0;
    unsigned int attempt;

    if (strcmp(uwz_version(), "3.1.0") != 0)
        return 1;
    if (strcmp(uwz_error_name(UWZ_OK), "ok") != 0)
        return 2;
    {
        /* *out_app must be NULL; a non-NULL value is left unchanged. */
        uwz_app *occupied = (uwz_app *) (uintptr_t) 1;
        if (uwz_app_create(&occupied) != UWZ_ERROR_INVALID_ARGUMENT ||
            occupied != (uwz_app *) (uintptr_t) 1)
            return 18;
    }
    if (uwz_app_create(&app) != UWZ_OK || app == NULL)
        return 3;
    context.app = &app;
    context.response_result = UWZ_ERROR_INTERNAL;
    context.shutdown_result = UWZ_ERROR_INTERNAL;
    context.destroy_result = UWZ_ERROR_INTERNAL;
    context.called = false;
    if (uwz_app_route(
            app,
            UWZ_HTTP_QUERY,
            route,
            sizeof(route) - 1,
            route_handler,
            &context
        ) != UWZ_OK)
        return 4;
    if (uwz_app_route(
            app,
            UWZ_HTTP_TRACE,
            trace_route,
            sizeof(trace_route) - 1,
            route_handler,
            &context
        ) != UWZ_OK)
        return 19;
    if (uwz_app_use(app, middleware, NULL) != UWZ_OK)
        return 5;
    if (uwz_app_listen(
            app,
            bad_address,
            sizeof(bad_address) - 1,
            8080
        ) != UWZ_ERROR_INVALID_ARGUMENT)
        return 6;

    for (attempt = 0; attempt < 512; attempt++) {
        port = (uint16_t) (20000U +
            (((unsigned int) get_pid() + attempt) % 30000U));
        result = uwz_app_listen(app, "127.0.0.1", 9, port);
        if (result == UWZ_OK)
            break;
        if (result != UWZ_ERROR_IO)
            return 7;
    }
    if (attempt == 512)
        return 8;

    client = socket(AF_INET, SOCK_STREAM, 0);
#ifdef _WIN32
    if (client == INVALID_SOCKET)
        return 9;
#else
    if (client == -1)
        return 9;
#endif
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(client, (const struct sockaddr *) &address, sizeof(address)) != 0)
        return 10;

    while (sent < sizeof(request) - 1) {
#ifdef _WIN32
        int written = send(
            client,
            request + sent,
            (int) (sizeof(request) - 1 - sent),
            0
        );
        if (written < 0 && WSAGetLastError() == WSAEINTR)
            continue;
        if (written <= 0)
            return 11;
#else
        ssize_t written = write(
            client,
            request + sent,
            sizeof(request) - 1 - sent
        );
        if (written < 0 && errno == EINTR)
            continue;
        if (written <= 0)
            return 11;
#endif
        sent += (size_t) written;
    }

    smoke_phase("run");
    if (uwz_app_run(app) != UWZ_OK)
        return 12;
    smoke_phase("run returned");
    if (!context.called || context.response_result != UWZ_OK)
        return 13;
    if (context.shutdown_result != UWZ_OK)
        return 14;
    if (context.destroy_result != UWZ_ERROR_INVALID_STATE || app == NULL)
        return 15;
    if (close_socket(client) != 0)
        return 16;
#ifdef _WIN32
    WSACleanup();
#endif
    smoke_phase("destroy");
    if (uwz_app_destroy(&app) != UWZ_OK || app != NULL)
        return 17;
#ifdef _WIN32
    /* Reject late success even if the watchdog has not been scheduled. */
    if (GetTickCount64() - started >= smoke_timeout_ms)
        return smoke_timeout_exit;
#endif
    return 0;
}

#ifdef __linux__
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>

enum { stack_bytes = 8192 * 1024 };

static int check_constructors(void)
{
    uwz_app *app = NULL;
    struct rlimit limit;

    if (getrlimit(RLIMIT_STACK, &limit) != 0 ||
        limit.rlim_cur != stack_bytes || limit.rlim_max != stack_bytes)
        return 44;

    if (uwz_app_create(&app) != UWZ_OK || app == NULL)
        return 31;
    if (uwz_app_destroy(&app) != UWZ_OK || app != NULL)
        return 32;
    if (uwz_app_create_tls("", "", &app) == UWZ_OK || app != NULL)
        return 33;
    if (uwz_app_create_http3("", "", &app) == UWZ_OK || app != NULL)
        return 34;
    if (uwz_app_create_tls_ephemeral(&app) != UWZ_OK || app == NULL)
        return 35;
    if (uwz_app_destroy(&app) != UWZ_OK || app != NULL)
        return 36;
    if (uwz_app_create_http3_ephemeral(&app) != UWZ_OK || app == NULL)
        return 37;
    if (uwz_app_destroy(&app) != UWZ_OK || app != NULL)
        return 38;
    return 0;
}

/* An explicit loader owns /proc/self/exe. Preserve its library path and preload. */
static int constructor_args(char *cmdline, size_t len, const char *artifact, char **args)
{
    size_t count = 0;

    if (len == 0 || cmdline[len - 1] != '\0')
        return 45;
    for (size_t pos = 0; pos < len; pos += strlen(cmdline + pos) + 1) {
        if (count == 6 || cmdline[pos] == '\0')
            return 45;
        args[count++] = cmdline + pos;
    }
    if (count != 1 && count != 4 && count != 6)
        return 45;
    if (count > 1 && strcmp(args[1], "--library-path") != 0)
        return 45;
    if (count == 6 && strcmp(args[3], "--preload") != 0)
        return 45;
    if (strcmp(args[count - 1], artifact) != 0)
        return 45;
    args[count] = "--constructors";
    args[count + 1] = NULL;
    return 0;
}

static int check_stack(const char *artifact)
{
    const struct rlimit limit = { stack_bytes, stack_bytes };
    char cmdline[16384];
    char *args[8];
    int status;

    FILE *file = fopen("/proc/self/cmdline", "rb");
    if (file == NULL)
        return 46;
    size_t len = fread(cmdline, 1, sizeof(cmdline), file);
    int complete = feof(file) && !ferror(file);
    if (fclose(file) != 0 || !complete)
        return 46;
    int result = constructor_args(cmdline, len, artifact, args);
    if (result != 0)
        return result;

    pid_t child = fork();

    if (child < 0)
        return 39;
    if (child == 0) {
        /* Set the limit before exec so the kernel builds a fresh stack. */
        if (setrlimit(RLIMIT_STACK, &limit) != 0)
            _exit(40);
        alarm(60);
        execv("/proc/self/exe", args);
        _exit(41);
    }
    if (waitpid(child, &status, 0) != child)
        return 42;
    if (WIFSIGNALED(status))
        return 128 + WTERMSIG(status);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 43;
}

int main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "--constructors") == 0)
        return check_constructors();
    if (argc != 1)
        return 45;
    int result = check_stack(argv[0]);
    if (result != 0)
        return result;
    return smoke();
}
#else
int main(void)
{
    return smoke();
}
#endif
