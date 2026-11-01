#include "CNativeSensors.h"
#include <sys/stat.h>
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#define MC_WALK_PATH_LIMIT 65536
#define MC_WALK_DEPTH_LIMIT 128

typedef struct { char *path; dev_t device; MCFileWalkVisitor visit; void *context; } MCWalk;
static bool emit(MCWalk *walk, const struct stat *stamp, uint32_t top_length, uint64_t top_inode, int error) {
    MCFileWalkEntry entry = {0};
    entry.path = walk->path; entry.error = error; entry.top_length = top_length; entry.top_inode = top_inode;
    if (stamp && S_ISREG(stamp->st_mode)) {
        entry.regular = 1; entry.logical_bytes = stamp->st_size;
        entry.allocated_bytes = stamp->st_blocks >= 0 && stamp->st_blocks <= INT64_MAX / 512 ? stamp->st_blocks * 512 : stamp->st_size;
    }
    return walk->visit(&entry, walk->context);
}
static int walk_directory(MCWalk *walk, int descriptor, size_t length, unsigned depth, uint32_t top_length, uint64_t top_inode) {
    DIR *directory = fdopendir(descriptor);
    if (!directory) { int error = errno; close(descriptor); return emit(walk, NULL, top_length, top_inode, error) ? 0 : 1; }
    int result = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(directory);
        if (!entry) {
            int error = errno;
            walk->path[length] = 0;
            if (error && !emit(walk, NULL, top_length, top_inode, error)) result = 1;
            break;
        }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        walk->path[length] = 0;
        size_t name_length = strlen(entry->d_name), separator = length && walk->path[length - 1] != '/';
        if (length + separator + name_length + 1 > MC_WALK_PATH_LIMIT) {
            if (!emit(walk, NULL, top_length, top_inode, ENAMETOOLONG)) { result = 1; break; }
            continue;
        }
        if (separator) walk->path[length] = '/';
        memcpy(walk->path + length + separator, entry->d_name, name_length + 1);
        size_t child_length = length + separator + name_length;
        struct stat stamp;
        if (fstatat(dirfd(directory), entry->d_name, &stamp, AT_SYMLINK_NOFOLLOW)) {
            if (!emit(walk, NULL, top_length, top_inode, errno)) { result = 1; break; }
            continue;
        }
        if (!emit(walk, &stamp, top_length, top_inode, 0)) { result = 1; break; }
        if (!S_ISDIR(stamp.st_mode) || stamp.st_dev != walk->device) continue;
        if (depth >= MC_WALK_DEPTH_LIMIT) {
            if (!emit(walk, NULL, top_length, top_inode, ELOOP)) { result = 1; break; }
            continue;
        }
        int child = openat(dirfd(directory), entry->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (child < 0) {
            if (!emit(walk, NULL, top_length, top_inode, errno)) { result = 1; break; }
            continue;
        }
        struct stat opened;
        if (fstat(child, &opened) || opened.st_dev != stamp.st_dev || opened.st_ino != stamp.st_ino) {
            close(child);
            if (!emit(walk, NULL, top_length, top_inode, ESTALE)) { result = 1; break; }
            continue;
        }
        uint32_t next_top_length = depth == 0 ? (uint32_t)child_length : top_length;
        uint64_t next_top_inode = depth == 0 ? stamp.st_ino : top_inode;
        result = walk_directory(walk, child, child_length, depth + 1, next_top_length, next_top_inode);
        if (result) break;
    }
    walk->path[length] = 0;
    closedir(directory);
    return result;
}
int mc_walk_files(const char *root, MCFileWalkVisitor visitor, void *context) {
    if (!root || !visitor || strlen(root) >= MC_WALK_PATH_LIMIT) { errno = EINVAL; return -1; }
    int descriptor = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (descriptor < 0) return -1;
    struct stat stamp;
    if (fstat(descriptor, &stamp)) { int error = errno; close(descriptor); errno = error; return -1; }
    char *path = malloc(MC_WALK_PATH_LIMIT);
    if (!path) { close(descriptor); errno = ENOMEM; return -1; }
    strcpy(path, root);
    MCWalk walk = {path, stamp.st_dev, visitor, context};
    int result = walk_directory(&walk, descriptor, strlen(root), 0, 0, 0);
    free(path); return result;
}
