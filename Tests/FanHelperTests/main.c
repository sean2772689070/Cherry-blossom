#include <assert.h>
#include <unistd.h>
#include <stdio.h>
#include <math.h>
static int mock_usleep(useconds_t value) { (void)value; return 0; }
#define usleep mock_usleep
#define main helper_entry
#include "../../Sources/MiniCarePrivilegedHelper/main.c"
#undef main
#undef usleep

static double mock_mode = 0, mock_target = 1000, mock_temperature = 55;
static bool invalid_range = false;
static bool missing_sensors = false, reject_writes = false;
static int writes = 0;
uint32_t mc_smc_open(void) { return 1; }
void mc_smc_close(uint32_t value) { (void)value; }
int mc_reclaim_volatile_memory(void) { return 0; }
bool mc_smc_read(uint32_t connection, const char *key, double *value) {
    (void)connection;
    if (!strcmp(key, "F0Md")) *value = mock_mode;
    else if (!strcmp(key, "F0Mn")) *value = 1000;
    else if (!strcmp(key, "F0Mx")) *value = invalid_range ? NAN : 4900;
    else if (!strcmp(key, "F0Ac")) *value = 1200;
    else if (!strcmp(key, "F0Tg")) *value = mock_target;
    else if (key[0] == 'T') { if (missing_sensors) return false; *value = mock_temperature; }
    else return false;
    return true;
}
bool mc_smc_write(uint32_t connection, const char *key, double value) {
    (void)connection; writes++;
    if (reject_writes) return false;
    if (!strcmp(key, "F0Md")) mock_mode = value;
    if (!strcmp(key, "F0Tg")) { assert(value <= 4200); mock_target = value; }
    return true;
}
static void active(void) {
    supported = true; mock_mode = 1; fan_policy = 2; last_lease = uptime();
    last_watchdog = 0; mock_temperature = 55; missing_sensors = false;
    reject_writes = false; curve = (MCFanCurve){0}; target_rpm = 1000;
}
int main(void) {
    active(); int before = writes;
    assert(!set_rpm(1, 4201)); assert(writes == before);
    assert(!set_rpm(1, NAN)); assert(writes == before);
    invalid_range = true; assert(!set_rpm(1, 3000)); assert(writes == before); invalid_range = false;
    assert(set_rpm(1, 4200)); assert(mock_target == 4200);
    active(); mock_temperature = 80; watchdog(1);
    assert(fan_policy == 2 && mock_target == 4200);
    active(); mock_temperature = 85; watchdog(1);
    assert(fan_policy == 0 && !strcmp(reason, "overtemperature") && mock_mode == 0);
    active(); mock_temperature = NAN; watchdog(1);
    assert(fan_policy == 0 && !strcmp(reason, "invalid_sensor"));
    active(); missing_sensors = true; watchdog(1);
    assert(fan_policy == 0 && !strcmp(reason, "sensor_unavailable"));
    active(); last_lease = uptime() - 16; watchdog(1);
    assert(fan_policy == 0 && !strcmp(reason, "heartbeat_timeout"));
    active(); mock_mode = 0; watchdog(1);
    assert(fan_policy == 0 && !strcmp(reason, "control_lost"));
    active(); reject_writes = true; mock_temperature = 80; watchdog(1);
    assert(fan_policy == -1 && !strcmp(reason, "write_failed"));
    reject_writes = false; last_watchdog = 0; watchdog(1);
    assert(fan_policy == 0 && mock_mode == 0);
    // A slow admitted client cannot block a safety check or extend its deadline.
    int pair[2]; assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    fcntl(pair[0], F_SETFL, O_NONBLOCK);
    Client client = { .fd = pair[0], .deadline = uptime() + 1 };
    send(pair[1], "501\nFA", 6, 0);
    service_client(&client, 1); assert(client.fd >= 0);
    active(); last_lease = uptime() - 16; last_watchdog = 0; watchdog(1);
    assert(fan_policy == 0 && !strcmp(reason, "heartbeat_timeout"));
    client.deadline = uptime() - 1; service_client(&client, 1); assert(client.fd == -1); close(pair[1]);
    Client partial = { .used = 2 }; memcpy(partial.frame, "50", 2); char *command = NULL;
    assert(frame_command(&partial, &command) == 0);
    Client valid = { .used = 11 }; memcpy(valid.frame, "501\nSTATUS\n", 11);
    assert(frame_command(&valid, &command) == 1 && !strcmp(command, "STATUS"));
    Client bad = { .used = 13 }; memcpy(bad.frame, "501\nSTATUS\nx\n", 13);
    assert(frame_command(&bad, &command) == -1);
    puts("Fan helper fault injection: 15 scenarios passed (mock SMC, no hardware writes)");
}
