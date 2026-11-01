#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <unistd.h>
#include <pwd.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>
#include <Security/Security.h>
#include <sys/time.h>
#include <signal.h>
#include <time.h>
#include <sys/select.h>
#include <fcntl.h>
#include <math.h>
#include "CNativeSensors.h"
#include "FanAlgorithm.h"
#include <sys/sysctl.h>

static const char *socket_path = "/tmp/minicare-privileged.sock";
static int fan_policy = 0;
static double target_rpm = 0, curve_start = 45, curve_end = 75;
static char curve_key[5] = "Tp0b";
static double last_lease = 0;
static MCFanCurve curve = {0};
static char session_id[64], reason[64] = "startup";
static unsigned long long policy_id = 0;
static time_t event_time = 0;
static bool supported = false;
static double last_watchdog = 0;
static unsigned int smc_failures = 0;
static void event(const char *value) {
    snprintf(reason, sizeof(reason), "%s", value); event_time = time(NULL);
}
static void begin_policy(int policy) {
    fan_policy = policy; policy_id++; event("applied");
}
static double uptime(void) { struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now); return now.tv_sec + now.tv_nsec / 1e9; }
static volatile sig_atomic_t stopping = 0;
static void stop_signal(int value) { (void)value; stopping = 1; }
static char fan_error[192] = "";
static bool read_matches(uint32_t smc, const char *key, double expected) {
    double value = -1;
    return mc_smc_read(smc, key, &value) && fabs(value - expected) < 2;
}
static bool automatic(uint32_t smc) {
    // Firmware applies writes asynchronously. Keep retrying restoration if a
    // previous manual policy could not yet be released.
    bool mode = mc_smc_write(smc, "F0Md", 0);
    if (mode) mc_smc_write(smc, "F0Tg", 0);
    double ftst = 0;
    if (mc_smc_read(smc, "Ftst", &ftst)) mc_smc_write(smc, "Ftst", 0);
    for (int i = 0; i < 20; i++) {
        double value = -1;
        if (mc_smc_read(smc, "F0Md", &value) && (value == 0 || value == 3)) { fan_policy = 0; return true; }
        usleep(50000);
    }
    fan_policy = -1;
    return false;
}
static bool temperature_safe(uint32_t smc) {
    const char *keys[] = {"Te05", "Te0S", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0Y", "Tp0b", "Tp0e"};
    int valid = 0;
    for (int i = 0; i < 9; i++) {
        double value = 0;
        if (mc_smc_read(smc, keys[i], &value)) {
            if (!isfinite(value) || value < 5 || value >= MC_FAN_THERMAL_LIMIT) return false;
            valid++;
        }
    }
    return valid > 0 && !stopping && (fan_policy <= 0 || uptime() - last_lease <= 15);
}
static bool set_rpm(uint32_t smc, double rpm) {
    fan_error[0] = 0;
    double minimum = 0, maximum = 0;
    if (!supported || !isfinite(rpm) || rpm > MC_FAN_LIMIT ||
        !mc_smc_read(smc, "F0Mn", &minimum) || !mc_smc_read(smc, "F0Mx", &maximum) ||
        !isfinite(minimum) || !isfinite(maximum) || minimum <= 0 || maximum < minimum ||
        rpm < minimum || rpm > maximum) {
        snprintf(fan_error, sizeof(fan_error), "unsupported hardware or RPM outside capped range"); return false;
    }
    if (!temperature_safe(smc)) { snprintf(fan_error, sizeof(fan_error), "thermal protection"); return false; }
    double mode = -1;
    bool wrote = mc_smc_write(smc, "F0Md", 1);
    // Some M4 firmware acknowledges before the new mode is readable. An
    // immediate read falsely reported failure and reset a working controller.
    for (int i = 0; wrote && i < 20 && !stopping; i++) {
        if (mc_smc_read(smc, "F0Md", &mode) && mode == 1) break;
        usleep(50000);
        if (!temperature_safe(smc)) return false;
    }
    if (mode != 1) {
        double ftst = 0;
        if (!mc_smc_read(smc, "Ftst", &ftst) || !mc_smc_write(smc, "Ftst", 1)) {
            snprintf(fan_error, sizeof(fan_error), "manual mode not acknowledged; F0Md=%.0f, Ftst unavailable", mode); return false;
        }
        for (int i = 0; i < 60 && !stopping; i++) {
            usleep(100000);
            if (!temperature_safe(smc)) return false;
            mc_smc_write(smc, "F0Md", 1);
            if (mc_smc_read(smc, "F0Md", &mode) && mode == 1) break;
        }
    }
    if (mode != 1 || stopping) { snprintf(fan_error, sizeof(fan_error), "manual mode not acknowledged; F0Md=%.0f", mode); return false; }
    if (!mc_smc_write(smc, "F0Tg", rpm)) { snprintf(fan_error, sizeof(fan_error), "target write rejected"); return false; }
    for (int i = 0; i < 20 && !stopping; i++) {
        usleep(50000);
        if (!temperature_safe(smc)) return false;
        if (read_matches(smc, "F0Tg", rpm) && mc_smc_read(smc, "F0Md", &mode) && mode == 1) return true;
    }
    snprintf(fan_error, sizeof(fan_error), "target did not settle at requested RPM"); return false;
}
static void fallback(uint32_t smc, const char *cause) {
    event(cause); automatic(smc);
}
static void watchdog(uint32_t smc) {
    if (!fan_policy) return;
    if (fan_policy < 0) { automatic(smc); return; }
    double now = uptime();
    if (now - last_watchdog < 0.9) return;
    last_watchdog = now;
    if (now - last_lease > 15) { fallback(smc, "heartbeat_timeout"); return; }
    const char *keys[] = {"Te05", "Te0S", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0Y", "Tp0b", "Tp0e"};
    int valid = 0;
    double hottest = 0;
    for (int i = 0; i < 9; ++i) {
        double temperature = 0;
        if (mc_smc_read(smc, keys[i], &temperature)) {
            if (!isfinite(temperature) || temperature < 5 || temperature > 130) { fallback(smc, "invalid_sensor"); return; }
            valid++; hottest = fmax(hottest, temperature);
        }
    }
    if (!valid) { smc_failures++; fallback(smc, "sensor_unavailable"); return; }
    if (hottest >= MC_FAN_THERMAL_LIMIT) { fallback(smc, "overtemperature"); return; }
    double actual = 0, mode = -1;
    if (!mc_smc_read(smc, "F0Ac", &actual) || !isfinite(actual) || actual < 100) { fallback(smc, "fan_stalled"); return; }
    if (!mc_smc_read(smc, "F0Md", &mode) || mode != 1) { fallback(smc, "control_lost"); return; }
    if (fan_policy == 2) {
        double min = 0, max = 0;
        if (!mc_smc_read(smc, "F0Mn", &min) || !mc_smc_read(smc, "F0Mx", &max)) { fallback(smc, "range_unavailable"); return; }
        double rpm = mc_fan_curve_step(&curve, hottest, min, max, curve_start, curve_end, now);
        if (!isfinite(rpm)) { fallback(smc, "invalid_sensor"); return; }
        if (fabs(rpm - target_rpm) >= 50 || (rpm == fmin(max, MC_FAN_LIMIT) && target_rpm != rpm)) {
            if (!set_rpm(smc, rpm)) fallback(smc, "write_failed"); else target_rpm = rpm;
        }
    }
}
static bool authorized(int fd) {
    uid_t uid; gid_t gid; pid_t pid = 0; socklen_t size = sizeof(pid);
    struct stat console;
    if (getpeereid(fd, &uid, &gid) || stat("/dev/console", &console) || uid != console.st_uid || uid == 0) return false;
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) || pid <= 0) return false;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    const void *keys[] = {kSecGuestAttributePid}; const void *values[] = {number};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    SecCodeRef code = NULL; SecRequirementRef requirement = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &code);
    if (status == errSecSuccess) status = SecRequirementCreateWithString(CFSTR("certificate root = H\"200085BDDD2FA4AA9BA9C8E56065535DB981BC61\""), kSecCSDefaultFlags, &requirement);
    if (status == errSecSuccess) status = SecCodeCheckValidity(code, kSecCSStrictValidate, requirement);
    if (status == errSecSuccess) {
        CFDictionaryRef info = NULL;
        status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
        CFStringRef identifier = info ? CFDictionaryGetValue(info, kSecCodeInfoIdentifier) : NULL;
        if (!identifier || !(CFEqual(identifier, CFSTR("local.sean.MiniCare")) || CFEqual(identifier, CFSTR("local.sean.MiniCare.panel")) || CFStringHasPrefix(identifier, CFSTR("local.sean.MiniCare.monitor.b5-")))) status = errSecCSReqFailed;
        if (info) CFRelease(info);
    }
    if (code) CFRelease(code); if (requirement) CFRelease(requirement); CFRelease(attributes); CFRelease(number);
    return status == errSecSuccess;
}
static void reply(int fd, const char *text) { send(fd, text, strlen(text), 0); send(fd, "\n", 1, 0); }
static void fan_status(int fd, uint32_t smc) {
    double rpm = 0, min = 0, max = 0, target = 0, mode = 0;
    if (!mc_smc_read(smc, "F0Ac", &rpm)) { smc_failures++; reply(fd, "ERR fan sensor unavailable"); return; }
    smc_failures = 0;
    mc_smc_read(smc, "F0Mn", &min); mc_smc_read(smc, "F0Mx", &max); mc_smc_read(smc, "F0Tg", &target); mc_smc_read(smc, "F0Md", &mode);
    char response[768];
    snprintf(response, sizeof(response), "OK version=9 rpm=%.0f min=%.0f max=%.0f target=%.0f mode=%s raw_mode=%.0f policy=%d cap=%.0f session=%s policy_id=%llu reason=%s event=%lld lease=%.1f supported=%d algorithm=hysteresis_v1", rpm, min, max, target, mode == 0 || mode == 3 ? "auto" : mode == 1 ? "manual" : "unknown", mode, fan_policy, fmin(max, MC_FAN_LIMIT), session_id, policy_id, reason, (long long)event_time, fan_policy > 0 ? fmax(0, 15 - (uptime() - last_lease)) : 0, supported);
    reply(fd, response);
}
static void handle(int fd, uint32_t smc, const char *command) {
    if (!strcmp(command, "STATUS") || !strcmp(command, "FAN STATUS")) { fan_status(fd, smc); return; }
    if (!strcmp(command, "PURGE")) {
        int status = mc_reclaim_volatile_memory();
        reply(fd, status == 0 ? "OK volatile cache reclaim requested" : "ERR system rejected volatile cache reclaim"); return;
    }
    if (!strcmp(command, "FAN LEASE")) {
        watchdog(smc);
        if (fan_policy <= 0) { fan_status(fd, smc); return; }
        last_lease = uptime(); fan_status(fd, smc); return;
    }
    if (!strcmp(command, "FAN AUTO")) {
        if (!supported) { reply(fd, "ERR unsupported hardware; read-only mode"); return; }
        event("requested_auto");
        if (automatic(smc)) reply(fd, "OK automatic fan control restored"); else reply(fd, "ERR could not restore automatic fan control"); return;
    }
    if (!smc || fan_policy < 0) { reply(fd, "ERR SMC unavailable or automatic restoration pending"); return; }
    if (!supported) { reply(fd, "ERR unsupported hardware; read-only mode"); return; }
    if (!strncmp(command, "FAN RPM ", 8)) {
        double value = 0, min = 0, max = 0; char extra;
        if (sscanf(command + 8, "%lf %c", &value, &extra) != 1) { reply(fd, "ERR invalid RPM"); return; }
        if (!isfinite(value) || !mc_smc_read(smc, "F0Mn", &min) || !mc_smc_read(smc, "F0Mx", &max) || value < min || value > fmin(max, MC_FAN_LIMIT)) { reply(fd, "ERR RPM is outside the allowed range (maximum 4200)"); return; }
        if (set_rpm(smc, value)) { begin_policy(1); target_rpm = value; last_lease = uptime(); last_watchdog = 0; watchdog(smc); reply(fd, fan_policy == 1 ? "OK manual fan control enabled" : "ERR protection fallback; automatic mode restored"); } else { fallback(smc, "write_failed"); char error[256]; snprintf(error, sizeof(error), "ERR fan control failed: %s", fan_error); reply(fd, error); }
        return;
    }
    if (!strncmp(command, "FAN CURVE ", 10)) {
        char key[5], extra; double low, high;
        if (sscanf(command + 10, "%4s %lf %lf %c", key, &low, &high, &extra) != 3 || !isfinite(low) || !isfinite(high) || low < 30 || high > 80 || high - low < 10) { reply(fd, "ERR invalid temperature curve"); return; }
        const char *allowed = "Te05 Te0S Tp01 Tp05 Tp09 Tp0D Tp0Y Tp0b Tp0e";
        if (strcmp(key, "MAX") && (strlen(key) != 4 || !strstr(allowed, key))) { reply(fd, "ERR unsupported sensor"); return; }
        double temperature = 0;
        if (strcmp(key, "MAX") && (!mc_smc_read(smc, key, &temperature) || !isfinite(temperature) || temperature < 5 || temperature >= 85)) { reply(fd, "ERR sensor unavailable"); return; }
        strcpy(curve_key, key); curve_start = low; curve_end = high;
        curve = (MCFanCurve){0};
        double min = 0, max = 0, initial = 0;
        if (!mc_smc_read(smc, "F0Mn", &min) || !mc_smc_read(smc, "F0Mx", &max) ||
            !mc_smc_read(smc, "F0Ac", &initial) || !isfinite(initial)) { fallback(smc, "range_unavailable"); reply(fd, "ERR fan range unavailable"); return; }
        initial = fmax(min, fmin(fmin(max, MC_FAN_LIMIT), initial));
        curve.target = initial;
        if (!set_rpm(smc, initial)) { fallback(smc, "write_failed"); reply(fd, "ERR curve initialization failed"); return; }
        begin_policy(2); last_lease = uptime(); target_rpm = initial; last_watchdog = 0;
        watchdog(smc);
        reply(fd, fan_policy == 2 ? "OK temperature curve enabled" : "ERR curve control failed; automatic mode restored"); return;
    }
    reply(fd, "ERR unknown command");
}
// Requests have an absolute deadline. No recv/send waits can delay watchdog.
#define CLIENT_LIMIT 8
#define FRAME_LIMIT 320
typedef struct { int fd; size_t used; double deadline; char frame[FRAME_LIMIT]; } Client;
static void close_client(Client *client) { close(client->fd); client->fd = -1; client->used = 0; }
static int frame_command(Client *client, char **command) {
    char *first = memchr(client->frame, '\n', client->used);
    if (!first) return client->used >= 63 ? -1 : 0;
    size_t offset = (size_t)(first - client->frame) + 1;
    char *last = memchr(client->frame + offset, '\n', client->used - offset);
    if (!last) return client->used - offset >= 255 ? -1 : 0;
    if (last + 1 != client->frame + client->used || memchr(client->frame, 0, client->used)) return -1;
    *last = 0; *command = client->frame + offset;
    return 1;
}
static void service_client(Client *client, uint32_t smc) {
    if (uptime() >= client->deadline) { close_client(client); return; }
    ssize_t count = recv(client->fd, client->frame + client->used, sizeof(client->frame) - client->used, 0);
    if (count <= 0) { if (count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) close_client(client); return; }
    client->used += (size_t)count;
    char *command = NULL; int complete = frame_command(client, &command);
    if (complete > 0) { handle(client->fd, smc, command); close_client(client); }
    else if (complete < 0 || client->used == sizeof(client->frame)) close_client(client);
}
int main(void) {
    if (geteuid() != 0) return 3;
    signal(SIGTERM, stop_signal); signal(SIGINT, stop_signal); signal(SIGPIPE, SIG_IGN);
    struct stat existing;
    if (lstat(socket_path, &existing) == 0 && (!S_ISSOCK(existing.st_mode) || existing.st_uid != 0)) return 4;
    unlink(socket_path); int server = socket(AF_UNIX, SOCK_STREAM, 0); if (server < 0) return 1;
    struct sockaddr_un address = {0}; address.sun_family = AF_UNIX; strncpy(address.sun_path, socket_path, sizeof(address.sun_path) - 1);
    if (bind(server, (struct sockaddr *)&address, sizeof(address)) || listen(server, CLIENT_LIMIT)) { close(server); return 2; }
    fcntl(server, F_SETFL, O_NONBLOCK); fcntl(server, F_SETFD, FD_CLOEXEC);
    chmod(socket_path, 0666); chown(socket_path, 0, 0);
    char model[64] = ""; size_t model_size = sizeof(model);
    supported = sysctlbyname("hw.model", model, &model_size, NULL, 0) == 0 && !strcmp(model, "Mac16,10");
    snprintf(session_id, sizeof(session_id), "%lld-%d", (long long)time(NULL), getpid()); event("startup");
    uint32_t smc = 0; double reconnect_at = 0, retry_delay = 1;
    Client clients[CLIENT_LIMIT]; for (int i = 0; i < CLIENT_LIMIT; i++) clients[i].fd = -1;
    while (!stopping) {
        double now = uptime();
        if (smc && smc_failures >= 3) { if (supported) automatic(smc); mc_smc_close(smc); smc = 0; smc_failures = 0; reconnect_at = now + 1; }
        if (!smc && now >= reconnect_at) {
            smc = mc_smc_open();
            if (smc) { if (supported) automatic(smc); event("startup"); retry_delay = 1; }
            else { event("smc_unavailable"); reconnect_at = now + retry_delay; retry_delay = fmin(60, retry_delay * 2); }
        }
        watchdog(smc);
        fd_set reads; FD_ZERO(&reads); FD_SET(server, &reads); int highest = server; bool pending = false;
        for (int i = 0; i < CLIENT_LIMIT; i++) if (clients[i].fd >= 0) {
            if (now >= clients[i].deadline) { close_client(&clients[i]); continue; }
            FD_SET(clients[i].fd, &reads); highest = clients[i].fd > highest ? clients[i].fd : highest; pending = true;
        }
        struct timeval wait = { .tv_sec = fan_policy || !smc ? 1 : 10, .tv_usec = 0 };
        if (pending) { wait.tv_sec = 0; wait.tv_usec = 100000; }
        int ready = select(highest + 1, &reads, NULL, NULL, &wait);
        if (ready < 0) continue;
        if (FD_ISSET(server, &reads)) {
            // One admission per turn bounds untrusted connection floods.
            int fd = accept(server, NULL, NULL);
            if (fd >= 0) {
                int slot = -1;
                for (int i = 0; i < CLIENT_LIMIT; i++) if (clients[i].fd < 0) { slot = i; break; }
                if (fd >= FD_SETSIZE || slot < 0 || !authorized(fd)) close(fd);
                else {
                    fcntl(fd, F_SETFL, O_NONBLOCK); fcntl(fd, F_SETFD, FD_CLOEXEC);
                    clients[slot] = (Client){ .fd = fd, .deadline = uptime() + 1.0 };
                }
            }
        }
        for (int i = 0; i < CLIENT_LIMIT; i++) if (clients[i].fd >= 0 && FD_ISSET(clients[i].fd, &reads)) {
            watchdog(smc); service_client(&clients[i], smc);
        }
    }
    for (int i = 0; i < CLIENT_LIMIT; i++) if (clients[i].fd >= 0) close_client(&clients[i]);
    if (fan_policy) fallback(smc, "helper_stopped");
    mc_smc_close(smc); close(server); unlink(socket_path); return 0;
}
