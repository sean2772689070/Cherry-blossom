#include "FanAlgorithm.h"
#include <stdint.h>
#include <stdbool.h>
uint32_t mc_smc_open(void);
void mc_smc_close(uint32_t connection);
bool mc_smc_read(uint32_t connection, const char *key, double *result);
bool mc_smc_write(uint32_t connection, const char *key, double value);
uint64_t mc_physical_footprint(void);
typedef struct {
    char name[32];
    uint64_t received, sent;
} MCNetworkInterface;
int mc_network_interfaces(MCNetworkInterface *interfaces, int capacity);
typedef struct {
    int32_t pid;
    uint64_t footprint, resident, started;
    double cpu_seconds;
    char name[128];
    char path[4096];
} MCProcessUsage;
int mc_process_usages(MCProcessUsage *processes, int capacity, int *unreadable);
void mc_deallocate(void *pointer, uint64_t size);
uint64_t mc_relieve_own_memory(void);
int mc_reclaim_volatile_memory(void);
bool mc_install_local_helper(char *error, int capacity);
// Compact numeric records; names/paths are loaded only for new process identities.
typedef struct { int32_t pid; uint64_t footprint, started; double cpu_seconds; } MCProcessSample;
int mc_process_samples(MCProcessSample *samples, int capacity, int *unreadable, int *total);
void mc_process_identity(int32_t pid, char *name, int name_capacity, char *path, int path_capacity);
uint64_t mc_process_footprint(int32_t pid);
uint64_t mc_process_start_time(int32_t pid);
// Streaming directory traversal: no per-directory sibling array, no symlink following.
typedef struct {
    const char *path;
    int64_t logical_bytes, allocated_bytes;
    uint64_t top_inode;
    uint32_t top_length;
    int32_t error;
    uint8_t regular;
} MCFileWalkEntry;
typedef bool (*MCFileWalkVisitor)(const MCFileWalkEntry *entry, void *context);
int mc_walk_files(const char *root, MCFileWalkVisitor visitor, void *context);
