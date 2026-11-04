#include "CNativeSensors.h"
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <string.h>
#include <math.h>
#include <stdlib.h>
#include <libproc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <stdio.h>
#include <os/log.h>
#include <errno.h>
#include <signal.h>
#include <sys/proc.h>
#include <stddef.h>

// AppleSMC user-client wire format. Writes are used only by the root helper.
typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } SMCVersion;
typedef struct { uint16_t version, length; uint32_t cpu, gpu, memory; } SMCLimits;
typedef struct { uint32_t size, type; uint8_t attributes; } SMCKeyInfo;
typedef struct {
    uint32_t key;
    SMCVersion version;
    SMCLimits limits;
    SMCKeyInfo info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} SMCPacket;
_Static_assert(sizeof(SMCPacket) == 80, "AppleSMC packet ABI");

static uint32_t fourcc(const char *s) {
    return (uint32_t)(uint8_t)s[0]<<24 | (uint32_t)(uint8_t)s[1]<<16 | (uint32_t)(uint8_t)s[2]<<8 | (uint8_t)s[3];
}

uint32_t mc_smc_open(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return 0;
    io_connect_t connection = 0;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    return status == KERN_SUCCESS ? connection : 0;
}
void mc_smc_close(uint32_t connection) { if (connection) IOServiceClose(connection); }

bool mc_smc_key_info(uint32_t connection, const char *key, MCSMCKey *info) {
    if (!connection || !key || strlen(key) != 4 || !info) return false;
    SMCPacket input = {0}, output = {0};
    input.key = fourcc(key);
    input.command = 9;
    size_t size = sizeof(output);
    if (IOConnectCallStructMethod(connection, 2, &input, sizeof(input), &output, &size) || output.result) return false;
    if (size != sizeof(output) || !output.info.size || output.info.size > 32) return false;
    *info = (MCSMCKey){ .key = input.key, .type = output.info.type, .size = output.info.size };
    return true;
}

bool mc_smc_read_key(uint32_t connection, const MCSMCKey *info, double *result) {
    if (!connection || !info || !info->size || info->size > 32 || !result) return false;
    SMCPacket input = {0}, output = {0};
    input.key = info->key;
    input.command = 5;
    input.info.size = info->size;
    size_t size = sizeof(output);
    if (IOConnectCallStructMethod(connection, 2, &input, sizeof(input), &output, &size) || size != sizeof(output) || output.result) return false;
    double value;
    if (info->type == fourcc("flt ") && info->size == 4) {
        float f; memcpy(&f, output.bytes, 4); value = f;
    } else if (info->type == fourcc("sp78") && info->size == 2) {
        value = (int16_t)((output.bytes[0]<<8) | output.bytes[1]) / 256.0;
    } else if (info->type == fourcc("fpe2") && info->size == 2) {
        value = ((output.bytes[0]<<8) | output.bytes[1]) / 4.0;
    } else if (info->type == fourcc("ui8 ") && info->size == 1) {
        value = output.bytes[0];
    } else if (info->type == fourcc("ui16") && info->size == 2) {
        value = (output.bytes[0]<<8) | output.bytes[1];
    } else { return false; }
    if (!isfinite(value)) return false;
    *result = value;
    return true;
}

bool mc_smc_read(uint32_t connection, const char *key, double *result) {
    MCSMCKey info;
    return mc_smc_key_info(connection, key, &info) && mc_smc_read_key(connection, &info, result);
}

bool mc_smc_write(uint32_t connection, const char *key, double value) {
    if (!connection || !key || strlen(key) != 4 || !isfinite(value)) return false;
    SMCPacket input = {0}, output = {0};
    input.key = fourcc(key); input.command = 9;
    size_t size = sizeof(output);
    if (IOConnectCallStructMethod(connection, 2, &input, sizeof(input), &output, &size) || output.result) return false;
    SMCKeyInfo info = output.info;
    if (!info.size || info.size > 32) return false;
    memset(&input, 0, sizeof(input)); input.key = fourcc(key); input.command = 6; input.info.size = info.size;
    if (info.type == fourcc("flt ") && info.size == 4) {
        float raw = (float)value; memcpy(input.bytes, &raw, sizeof(raw));
    } else if (info.type == fourcc("fpe2") && info.size == 2) {
        uint16_t raw = (uint16_t)fmax(0, fmin(65535, round(value * 4.0)));
        input.bytes[0] = raw >> 8; input.bytes[1] = raw & 0xff;
    } else if (info.type == fourcc("ui8 ") && info.size == 1) {
        input.bytes[0] = (uint8_t)fmax(0, fmin(255, round(value)));
    } else if (info.type == fourcc("ui16") && info.size == 2) {
        uint16_t raw = (uint16_t)fmax(0, fmin(65535, round(value)));
        input.bytes[0] = raw >> 8; input.bytes[1] = raw & 0xff;
    } else { return false; }
    size = sizeof(output); memset(&output, 0, sizeof(output));
    kern_return_t status = IOConnectCallStructMethod(connection, 2, &input, sizeof(input), &output, &size);
    if (status != KERN_SUCCESS || output.result) os_log_error(OS_LOG_DEFAULT, "MiniCare SMC write %{public}s status=0x%x firmware=0x%x type=0x%x size=%u", key, status, output.result, info.type, info.size);
    return status == KERN_SUCCESS && output.result == 0;
}

uint64_t mc_physical_footprint(void) {
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}
void mc_deallocate(void *pointer, uint64_t size) { vm_deallocate(mach_task_self(), (vm_address_t)pointer, (vm_size_t)size); }
uint64_t mc_relieve_own_memory(void) { return malloc_zone_pressure_relief(NULL, 0); }
int mc_reclaim_volatile_memory(void) { int state = 0; return vm_purgable_control(mach_task_self(), 0, VM_PURGABLE_PURGE_ALL, &state); }

int mc_network_interfaces(MCNetworkInterface *interfaces, int capacity) {
    if (!interfaces || capacity <= 0) return -1;
    int mib[] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t size = 0;
    if (sysctl(mib, 6, NULL, &size, NULL, 0) || !size || size > 4 * 1024 * 1024) return -1;
    char *buffer = malloc(size);
    if (!buffer) return -1;
    if (sysctl(mib, 6, buffer, &size, NULL, 0)) { free(buffer); return -1; }
    int count = 0;
    for (char *cursor = buffer; cursor + 4 <= buffer + size;) {
        const struct if_msghdr *header = (const struct if_msghdr *)cursor;
        if (header->ifm_msglen < 4 || cursor + header->ifm_msglen > buffer + size) break;
        if (header->ifm_type == RTM_IFINFO2 && header->ifm_msglen >= sizeof(struct if_msghdr2)) {
            const struct if_msghdr2 *info = (const struct if_msghdr2 *)cursor;
            char name[IF_NAMESIZE] = {0};
            if (!(info->ifm_flags & IFF_UP)) { cursor += header->ifm_msglen; continue; }
            // NET_RT_IFLIST2 normally includes the link-layer name immediately
            // after the header. Reuse that snapshot instead of another routing
            // query via if_indextoname for every interface on every sample.
            const size_t offset = sizeof(*info);
            if ((info->ifm_addrs & RTA_IFP) && !(info->ifm_addrs & (RTA_IFP - 1)) &&
                header->ifm_msglen >= offset + offsetof(struct sockaddr_dl, sdl_data)) {
                const struct sockaddr_dl *link = (const struct sockaddr_dl *)(cursor + offset);
                size_t length = link->sdl_nlen;
                if (link->sdl_family == AF_LINK && length > 0 && length < sizeof(name) &&
                    offsetof(struct sockaddr_dl, sdl_data) + length <= link->sdl_len &&
                    offset + link->sdl_len <= header->ifm_msglen)
                    memcpy(name, link->sdl_data, length);
            }
            if (!name[0]) if_indextoname(info->ifm_index, name);
            if (strncmp(name, "en", 2) == 0 && count < capacity) {
                MCNetworkInterface *item = &interfaces[count++];
                memset(item, 0, sizeof(*item));
                strlcpy(item->name, name, sizeof(item->name));
                item->received = info->ifm_data.ifi_ibytes;
                item->sent = info->ifm_data.ifi_obytes;
            }
        }
        cursor += header->ifm_msglen;
    }
    free(buffer);
    return count;
}

int mc_process_usages(MCProcessUsage *processes, int capacity, int *unreadable) {
    int requested = proc_listallpids(NULL, 0);
    if (requested <= 0 || requested > 65536) return -1;
    int available = requested + 128;
    pid_t *pids = calloc((size_t)available, sizeof(pid_t));
    if (!pids) return -1;
    int length = proc_listallpids(pids, available * (int)sizeof(pid_t));
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    double seconds_per_tick = (double)timebase.numer / timebase.denom / 1e9;
    int count = 0;
    if (unreadable) *unreadable = 0;
    for (int index = 0; index < length && index < available && count < capacity; ++index) {
        if (pids[index] <= 0) continue;
        struct rusage_info_v2 usage = {0};
        if (proc_pid_rusage(pids[index], RUSAGE_INFO_V2, (rusage_info_t *)&usage)) {
            if (unreadable) ++*unreadable;
            continue;
        }
        MCProcessUsage *item = &processes[count++];
        memset(item, 0, sizeof(*item));
        item->pid = pids[index];
        item->footprint = usage.ri_phys_footprint;
        item->resident = usage.ri_resident_size;
        item->started = usage.ri_proc_start_abstime;
        item->cpu_seconds = ((double)usage.ri_user_time + usage.ri_system_time) * seconds_per_tick;
        proc_name(item->pid, item->name, sizeof(item->name));
        proc_pidpath(item->pid, item->path, sizeof(item->path));
    }
    free(pids);
    return count;
}

int mc_process_samples(MCProcessSample *samples, int capacity, int *unreadable, int *total) {
    if (unreadable) *unreadable = 0;
    if (total) *total = 0;
    int requested = proc_listallpids(NULL, 0);
    if (requested <= 0 || requested > 65536 || capacity <= 0) return -1;
    int available = requested + 128;
    pid_t *pids = calloc((size_t)available, sizeof(pid_t));
    if (!pids) return -1;
    int length = proc_listallpids(pids, available * (int)sizeof(pid_t));
    if (length <= 0) { free(pids); return -1; }
    if (total) *total = length;
    mach_timebase_info_data_t timebase; mach_timebase_info(&timebase);
    double seconds_per_tick = (double)timebase.numer / timebase.denom / 1e9;
    int count = 0;
    for (int i = 0; i < length && i < available; i++) {
        if (pids[i] <= 0) continue;
        struct rusage_info_v2 usage = {0};
        if (proc_pid_rusage(pids[i], RUSAGE_INFO_V2, (rusage_info_t *)&usage)) { if (unreadable) ++*unreadable; continue; }
        if (count < capacity) samples[count] = (MCProcessSample){ .pid = pids[i], .footprint = usage.ri_phys_footprint,
            .started = usage.ri_proc_start_abstime, .cpu_seconds = (usage.ri_user_time + (double)usage.ri_system_time) * seconds_per_tick };
        count++;
    }
    free(pids); return count;
}
void mc_process_identity(int32_t pid, char *name, int name_capacity, char *path, int path_capacity) {
    if (name && name_capacity > 0) { name[0] = 0; proc_name(pid, name, (uint32_t)name_capacity); name[name_capacity - 1] = 0; }
    if (path && path_capacity > 0) { path[0] = 0; proc_pidpath(pid, path, (uint32_t)path_capacity); path[path_capacity - 1] = 0; }
}
uint64_t mc_process_footprint(int32_t pid) {
    struct rusage_info_v2 usage = {0};
    return proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0 ? usage.ri_phys_footprint : 0;
}
uint64_t mc_process_start_time(int32_t pid) {
    struct rusage_info_v2 usage = {0};
    return proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0 ? usage.ri_proc_start_abstime : 0;
}

static bool visit_names(uint32_t filter, uint32_t uid, MCProcessNameVisitor visitor, void *context) {
    int requested = proc_listpids(filter, uid, NULL, 0);
    if (requested <= 0 || requested > 65536 * (int)sizeof(pid_t)) return false;
    int capacity = requested / (int)sizeof(pid_t) + 256;
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    if (!pids) return false;
    int bytes = proc_listpids(filter, uid, pids, capacity * (int)sizeof(pid_t));
    int count = bytes / (int)sizeof(pid_t);
    bool reliable = bytes > 0 && count < capacity;
    for (int i = 0; i < count && i < capacity; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
            struct proc_bsdinfo info = {0};
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) && info.pbi_status == SZOMB) continue;
            // libproc can deny a defunct setuid process even though its real UID
            // appears in the list. The kernel's read-only process state is enough
            // to establish that a zombie cannot reopen a cache.
            struct kinfo_proc kernel = {0};
            size_t kernel_size = sizeof(kernel);
            int query[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
            if (sysctl(query, 4, &kernel, &kernel_size, NULL, 0) == 0 && kernel_size == sizeof(kernel) && kernel.kp_proc.p_stat == SZOMB) continue;
            char name[128] = {0};
            int length = proc_name(pid, name, sizeof(name));
            if (length > 0 && length < (int)sizeof(info.pbi_name) - 1) { visitor(name, context); continue; }
            if (kill(pid, 0) == 0 || errno != ESRCH) reliable = false;
            continue;
        }
        const char *name = strrchr(path, '/');
        visitor(name ? name + 1 : path, context);
    }
    free(pids);
    return reliable;
}

bool mc_visit_process_names(uint32_t uid, MCProcessNameVisitor visitor, void *context) {
    if (!visitor) return false;
    bool effective = visit_names(PROC_UID_ONLY, uid, visitor, context);
    bool real = visit_names(PROC_RUID_ONLY, uid, visitor, context);
    return effective && real;
}
