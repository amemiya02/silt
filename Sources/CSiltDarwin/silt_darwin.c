#include "silt_darwin.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/snapshot.h>
#include <sys/stat.h>
#include <sys/stdio.h>
#include <sys/vnode.h>
#include <unistd.h>

#define SILT_MAX_UNLINK_DEPTH 512U
#define SILT_PROGRESS_STRIDE  64U

static inline uint8_t silt_map_vtype(fsobj_type_t vtype) {
    switch (vtype) {
        case VREG:  return SILT_OBJ_REG;
        case VDIR:  return SILT_OBJ_DIR;
        case VLNK:  return SILT_OBJ_LNK;
        case VFIFO: return SILT_OBJ_FIFO;
        case VCHR:  return SILT_OBJ_CHR;
        case VBLK:  return SILT_OBJ_BLK;
        case VSOCK: return SILT_OBJ_SOCK;
        default:    return SILT_OBJ_UNKNOWN;
    }
}

static inline uint8_t silt_map_mode_type(mode_t mode) {
    if (S_ISREG(mode))  return SILT_OBJ_REG;
    if (S_ISDIR(mode))  return SILT_OBJ_DIR;
    if (S_ISLNK(mode))  return SILT_OBJ_LNK;
    if (S_ISFIFO(mode)) return SILT_OBJ_FIFO;
    if (S_ISCHR(mode))  return SILT_OBJ_CHR;
    if (S_ISBLK(mode))  return SILT_OBJ_BLK;
    if (S_ISSOCK(mode)) return SILT_OBJ_SOCK;
    return SILT_OBJ_UNKNOWN;
}

static inline bool silt_flags_protected(uint32_t flags) {
    const uint32_t protected_mask =
        (uint32_t)(SF_RESTRICTED | SF_IMMUTABLE | UF_IMMUTABLE | SF_FIRMLINK);
    return (flags & protected_mask) != 0U;
}

void *silt_bulk_buffer_create(size_t size) {
    if (size < 4096U) {
        size = SILT_BULK_BUFFER_DEFAULT_SIZE;
    }
    void *ptr = NULL;
    if (posix_memalign(&ptr, 4096U, size) != 0) {
        return NULL;
    }
    return ptr;
}

void silt_bulk_buffer_destroy(void *buffer) {
    free(buffer);
}

int32_t silt_read_dir_bulk_fd(
    int                dirfd,
    void              *reusable_buf,
    size_t             reusable_buf_size,
    silt_dir_entry_cb  callback,
    void              *context
) {
    if (dirfd < 0 || callback == NULL) {
        return EINVAL;
    }

    void  *buf       = reusable_buf;
    size_t buf_size  = reusable_buf_size;
    bool   owned_buf = false;

    if (buf == NULL || buf_size < 4096U) {
        buf_size  = SILT_BULK_BUFFER_DEFAULT_SIZE;
        buf       = silt_bulk_buffer_create(buf_size);
        if (buf == NULL) {
            return ENOMEM;
        }
        owned_buf = true;
    }

    struct attrlist attr_list;
    memset(&attr_list, 0, sizeof(attr_list));
    attr_list.bitmapcount = ATTR_BIT_MAP_COUNT;
    attr_list.commonattr =
        ATTR_CMN_RETURNED_ATTRS |
        ATTR_CMN_ERROR |
        ATTR_CMN_NAME |
        ATTR_CMN_DEVID |
        ATTR_CMN_FSID |
        ATTR_CMN_OBJTYPE |
        ATTR_CMN_MODTIME |
        ATTR_CMN_ACCTIME |
        ATTR_CMN_FLAGS |
        ATTR_CMN_FILEID;
    attr_list.dirattr = ATTR_DIR_MOUNTSTATUS;
    attr_list.fileattr =
        ATTR_FILE_LINKCOUNT |
        ATTR_FILE_TOTALSIZE |
        ATTR_FILE_ALLOCSIZE;

    int32_t result_err = 0;

    for (;;) {
        int count = 0;
        do {
            count = getattrlistbulk(dirfd, &attr_list, buf, buf_size, 0);
        } while (count < 0 && errno == EINTR);

        if (count < 0) {
            result_err = errno;
            break;
        }
        if (count == 0) {
            break;
        }

        const uint8_t *cursor  = (const uint8_t *)buf;
        const uint8_t *buf_end = cursor + buf_size;
        bool should_continue   = true;

        for (int i = 0; i < count; i++) {
            if ((size_t)(buf_end - cursor) < sizeof(uint32_t)) {
                result_err = EIO;
                should_continue = false;
                break;
            }

            uint32_t entry_length = 0;
            memcpy(&entry_length, cursor, sizeof(entry_length));
            if (entry_length < sizeof(uint32_t) + sizeof(attribute_set_t) ||
                entry_length > (size_t)(buf_end - cursor)) {
                result_err = EIO;
                should_continue = false;
                break;
            }

            const uint8_t *entry_start = cursor;
            const uint8_t *entry_end   = entry_start + entry_length;
            const uint8_t *field       = entry_start + sizeof(uint32_t);
            cursor = entry_end;

            attribute_set_t returned;
            memcpy(&returned, field, sizeof(returned));
            field += sizeof(returned);

            silt_dir_entry_t entry;
            memset(&entry, 0, sizeof(entry));
            entry.link_count = 1U;

            /* Per man 2 getattrlistbulk, ATTR_CMN_ERROR precedes ATTR_CMN_NAME */
            if ((returned.commonattr & ATTR_CMN_ERROR) != 0U) {
                if ((size_t)(entry_end - field) < sizeof(uint32_t)) {
                    continue;
                }
                memcpy(&entry.entry_error, field, sizeof(uint32_t));
                field += sizeof(uint32_t);
            }

            if ((returned.commonattr & ATTR_CMN_NAME) != 0U) {
                if ((size_t)(entry_end - field) < sizeof(attrreference_t)) {
                    continue;
                }
                attrreference_t name_ref;
                memcpy(&name_ref, field, sizeof(name_ref));
                const uint8_t *name_base = field;
                field += sizeof(name_ref);

                if (name_ref.attr_dataoffset >= 0 &&
                    (size_t)name_ref.attr_dataoffset < (size_t)(entry_end - name_base)) {
                    const uint8_t *name_ptr = name_base + name_ref.attr_dataoffset;
                    size_t avail = (size_t)(entry_end - name_ptr);
                    size_t max_len = name_ref.attr_length;
                    if (max_len > avail) {
                        max_len = avail;
                    }
                    size_t actual_len = strnlen((const char *)name_ptr, max_len);
                    if (actual_len > UINT16_MAX) {
                        actual_len = UINT16_MAX;
                    }
                    entry.name     = (const char *)name_ptr;
                    entry.name_len = (uint16_t)actual_len;
                }
            }

            if ((returned.commonattr & ATTR_CMN_DEVID) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(dev_t)) {
                    dev_t dev_val = 0;
                    memcpy(&dev_val, field, sizeof(dev_val));
                    entry.dev = (int32_t)dev_val;
                    field += sizeof(dev_val);
                }
            }

            if ((returned.commonattr & ATTR_CMN_FSID) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(fsid_t)) {
                    fsid_t fsid_val;
                    memcpy(&fsid_val, field, sizeof(fsid_val));
                    entry.fsid_val0 = fsid_val.val[0];
                    entry.fsid_val1 = fsid_val.val[1];
                    field += sizeof(fsid_val);
                }
            }

            if ((returned.commonattr & ATTR_CMN_OBJTYPE) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(fsobj_type_t)) {
                    fsobj_type_t obj_type = VNON;
                    memcpy(&obj_type, field, sizeof(obj_type));
                    entry.obj_type = silt_map_vtype(obj_type);
                    field += sizeof(obj_type);
                }
            }

            if ((returned.commonattr & ATTR_CMN_MODTIME) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(struct timespec)) {
                    struct timespec ts;
                    memcpy(&ts, field, sizeof(ts));
                    entry.mtime_sec = (int64_t)ts.tv_sec;
                    field += sizeof(ts);
                }
            }

            if ((returned.commonattr & ATTR_CMN_ACCTIME) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(struct timespec)) {
                    struct timespec ts;
                    memcpy(&ts, field, sizeof(ts));
                    entry.atime_sec = (int64_t)ts.tv_sec;
                    field += sizeof(ts);
                }
            }

            if ((returned.commonattr & ATTR_CMN_FLAGS) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(uint32_t)) {
                    memcpy(&entry.bsd_flags, field, sizeof(uint32_t));
                    field += sizeof(uint32_t);
                }
            }

            if ((returned.commonattr & ATTR_CMN_FILEID) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(uint64_t)) {
                    memcpy(&entry.inode, field, sizeof(uint64_t));
                    field += sizeof(uint64_t);
                }
            }

            /* Directory attributes */
            if ((returned.dirattr & ATTR_DIR_MOUNTSTATUS) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(uint32_t)) {
                    uint32_t mnt_status = 0;
                    memcpy(&mnt_status, field, sizeof(mnt_status));
                    entry.is_mountpoint = ((mnt_status & DIR_MNTSTATUS_MNTPOINT) != 0U) ? 1U : 0U;
                    field += sizeof(mnt_status);
                }
            }

            /* File attributes */
            if ((returned.fileattr & ATTR_FILE_LINKCOUNT) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(uint32_t)) {
                    memcpy(&entry.link_count, field, sizeof(uint32_t));
                    field += sizeof(uint32_t);
                }
            }

            bool has_total_size = false;
            if ((returned.fileattr & ATTR_FILE_TOTALSIZE) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(off_t)) {
                    off_t total_sz = 0;
                    memcpy(&total_sz, field, sizeof(total_sz));
                    entry.logical_size = total_sz > 0 ? (uint64_t)total_sz : 0ULL;
                    has_total_size = true;
                    field += sizeof(total_sz);
                }
            }

            bool has_alloc_size = false;
            if ((returned.fileattr & ATTR_FILE_ALLOCSIZE) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(off_t)) {
                    off_t alloc_sz = 0;
                    memcpy(&alloc_sz, field, sizeof(alloc_sz));
                    entry.physical_size = alloc_sz > 0 ? (uint64_t)alloc_sz : 0ULL;
                    has_alloc_size = true;
                    field += sizeof(alloc_sz);
                }
            }

            if (has_total_size && !has_alloc_size) {
                entry.physical_size = entry.logical_size;
            }

            if (entry.name == NULL || entry.name_len == 0U) {
                continue;
            }
            if ((entry.name_len == 1U && entry.name[0] == '.') ||
                (entry.name_len == 2U && entry.name[0] == '.' && entry.name[1] == '.')) {
                continue;
            }

            if (!callback(&entry, context)) {
                should_continue = false;
                break;
            }
        }

        if (!should_continue) {
            break;
        }
    }

    if (owned_buf) {
        silt_bulk_buffer_destroy(buf);
    }
    return result_err;
}

int32_t silt_read_dir_bulk(
    const char        *path,
    void              *reusable_buf,
    size_t             reusable_buf_size,
    int32_t           *out_dir_dev,
    silt_dir_entry_cb  callback,
    void              *context
) {
    if (path == NULL || path[0] == '\0' || callback == NULL) {
        return EINVAL;
    }

    int dirfd = -1;
    do {
        dirfd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    } while (dirfd < 0 && errno == EINTR);

    if (dirfd < 0) {
        return errno;
    }

    if (out_dir_dev != NULL) {
        struct stat st;
        if (fstat(dirfd, &st) == 0) {
            *out_dir_dev = (int32_t)st.st_dev;
        } else {
            *out_dir_dev = 0;
        }
    }

    int32_t err = silt_read_dir_bulk_fd(dirfd, reusable_buf, reusable_buf_size, callback, context);
    (void)close(dirfd);
    return err;
}

int32_t silt_collect_process_locks(
    int32_t              exclude_pid,
    silt_process_lock_cb callback,
    void                *context
) {
    if (callback == NULL) {
        return EINVAL;
    }

    int estimated_pids = proc_listallpids(NULL, 0);
    if (estimated_pids <= 0) {
        return (errno != 0) ? errno : EPERM;
    }

    size_t pid_cap = (size_t)estimated_pids + 256U;
    pid_t *pids = (pid_t *)calloc(pid_cap, sizeof(pid_t));
    if (pids == NULL) {
        return ENOMEM;
    }

    int pid_count = proc_listallpids(pids, (int)(pid_cap * sizeof(pid_t)));
    if (pid_count <= 0) {
        int32_t err = (errno != 0) ? errno : EPERM;
        free(pids);
        return err;
    }
    if ((size_t)pid_count > pid_cap) {
        pid_count = (int)pid_cap;
    }

    size_t fd_buf_cap = 256U * sizeof(struct proc_fdinfo);
    struct proc_fdinfo *fd_buf = (struct proc_fdinfo *)malloc(fd_buf_cap);
    if (fd_buf == NULL) {
        free(pids);
        return ENOMEM;
    }

    char exec_path[PROC_PIDPATHINFO_MAXSIZE];
    char short_name[256];
    bool should_continue = true;

    for (int i = 0; i < pid_count && should_continue; i++) {
        pid_t pid = pids[i];
        if (pid <= 0 || (exclude_pid > 0 && pid == exclude_pid)) {
            continue;
        }

        exec_path[0] = '\0';
        int path_len = proc_pidpath(pid, exec_path, sizeof(exec_path));
        if (path_len <= 0) {
            exec_path[0] = '\0';
        } else if ((size_t)path_len >= sizeof(exec_path)) {
            exec_path[sizeof(exec_path) - 1U] = '\0';
        }

        short_name[0] = '\0';
        int name_len = proc_name(pid, short_name, (uint32_t)sizeof(short_name));
        if (name_len <= 0 || short_name[0] == '\0') {
            const char *slash = strrchr(exec_path, '/');
            if (slash != NULL && slash[1] != '\0') {
                snprintf(short_name, sizeof(short_name), "%s", slash + 1);
            } else if (exec_path[0] != '\0') {
                snprintf(short_name, sizeof(short_name), "%s", exec_path);
            } else {
                snprintf(short_name, sizeof(short_name), "pid-%d", (int)pid);
            }
        }

        /* 1. Current working directory (cwd) */
        struct proc_vnodepathinfo vpi;
        memset(&vpi, 0, sizeof(vpi));
        int vpi_res = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, (int)sizeof(vpi));
        if (vpi_res == (int)PROC_PIDVNODEPATHINFO_SIZE && vpi.pvi_cdir.vip_path[0] == '/') {
            vpi.pvi_cdir.vip_path[MAXPATHLEN - 1U] = '\0';
            silt_process_lock_t lock_entry;
            lock_entry.pid          = (int32_t)pid;
            lock_entry.fd           = -1;
            lock_entry.lock_kind    = SILT_LOCK_CWD;
            lock_entry.process_name = short_name;
            lock_entry.process_path = exec_path;
            lock_entry.locked_path  = vpi.pvi_cdir.vip_path;
            if (!callback(&lock_entry, context)) {
                should_continue = false;
                break;
            }
        }

        /* 2. Open vnode file descriptors */
        int fd_bytes_needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
        if (fd_bytes_needed <= 0) {
            continue;
        }

        size_t req_size = (size_t)fd_bytes_needed + (16U * sizeof(struct proc_fdinfo));
        if (req_size > fd_buf_cap) {
            struct proc_fdinfo *grown = (struct proc_fdinfo *)realloc(fd_buf, req_size);
            if (grown == NULL) {
                continue;
            }
            fd_buf     = grown;
            fd_buf_cap = req_size;
        }

        int fd_bytes_read = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fd_buf, (int)fd_buf_cap);
        if (fd_bytes_read <= 0) {
            continue;
        }

        int fd_count = fd_bytes_read / (int)sizeof(struct proc_fdinfo);
        for (int f = 0; f < fd_count; f++) {
            if (fd_buf[f].proc_fdtype != PROX_FDTYPE_VNODE) {
                continue;
            }

            struct vnode_fdinfowithpath vfi;
            memset(&vfi, 0, sizeof(vfi));
            int vfi_res = proc_pidfdinfo(
                pid,
                fd_buf[f].proc_fd,
                PROC_PIDFDVNODEPATHINFO,
                &vfi,
                (int)sizeof(vfi)
            );
            if (vfi_res == (int)PROC_PIDFDVNODEPATHINFO_SIZE && vfi.pvip.vip_path[0] == '/') {
                vfi.pvip.vip_path[MAXPATHLEN - 1U] = '\0';
                silt_process_lock_t lock_entry;
                lock_entry.pid          = (int32_t)pid;
                lock_entry.fd           = fd_buf[f].proc_fd;
                lock_entry.lock_kind    = SILT_LOCK_OPEN_FD;
                lock_entry.process_name = short_name;
                lock_entry.process_path = exec_path;
                lock_entry.locked_path  = vfi.pvip.vip_path;
                if (!callback(&lock_entry, context)) {
                    should_continue = false;
                    break;
                }
            }
        }
    }

    free(fd_buf);
    free(pids);
    return 0;
}

static int32_t silt_list_snapshots_with_attrs(
    int               dirfd,
    attrgroup_t       common_attrs,
    void             *buf,
    size_t            buf_size,
    silt_snapshot_cb  callback,
    void             *context
) {
    struct attrlist attr_list;
    memset(&attr_list, 0, sizeof(attr_list));
    attr_list.bitmapcount = ATTR_BIT_MAP_COUNT;
    attr_list.commonattr  = common_attrs;

    for (;;) {
        int count = 0;
        do {
            count = fs_snapshot_list(dirfd, &attr_list, buf, buf_size, 0);
        } while (count < 0 && errno == EINTR);

        if (count < 0) {
            return errno;
        }
        if (count == 0) {
            return 0;
        }

        const uint8_t *cursor  = (const uint8_t *)buf;
        const uint8_t *buf_end = cursor + buf_size;

        for (int i = 0; i < count; i++) {
            if ((size_t)(buf_end - cursor) < sizeof(uint32_t)) {
                return EIO;
            }
            uint32_t entry_len = 0;
            memcpy(&entry_len, cursor, sizeof(entry_len));
            if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t) ||
                entry_len > (size_t)(buf_end - cursor)) {
                return EIO;
            }

            const uint8_t *entry_start = cursor;
            const uint8_t *entry_end   = entry_start + entry_len;
            const uint8_t *field       = entry_start + sizeof(uint32_t);
            cursor = entry_end;

            attribute_set_t returned;
            memcpy(&returned, field, sizeof(returned));
            field += sizeof(returned);

            silt_snapshot_entry_t snap;
            memset(&snap, 0, sizeof(snap));

            if ((returned.commonattr & ATTR_CMN_NAME) != 0U) {
                if ((size_t)(entry_end - field) < sizeof(attrreference_t)) {
                    continue;
                }
                attrreference_t name_ref;
                memcpy(&name_ref, field, sizeof(name_ref));
                const uint8_t *name_base = field;
                field += sizeof(name_ref);

                if (name_ref.attr_dataoffset >= 0 &&
                    (size_t)name_ref.attr_dataoffset < (size_t)(entry_end - name_base)) {
                    const uint8_t *name_ptr = name_base + name_ref.attr_dataoffset;
                    size_t avail   = (size_t)(entry_end - name_ptr);
                    size_t max_len = name_ref.attr_length < avail ? name_ref.attr_length : avail;
                    size_t actual  = strnlen((const char *)name_ptr, max_len);
                    if (actual > UINT16_MAX) {
                        actual = UINT16_MAX;
                    }
                    snap.name     = (const char *)name_ptr;
                    snap.name_len = (uint16_t)actual;
                }
            }

            if ((returned.commonattr & ATTR_CMN_OBJID) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(fsobj_id_t)) {
                    fsobj_id_t oid;
                    memcpy(&oid, field, sizeof(oid));
                    snap.obj_id = ((uint64_t)oid.fid_generation << 32) | (uint64_t)oid.fid_objno;
                    field += sizeof(oid);
                }
            }

            if ((returned.commonattr & ATTR_CMN_CRTIME) != 0U) {
                if ((size_t)(entry_end - field) >= sizeof(struct timespec)) {
                    struct timespec ts;
                    memcpy(&ts, field, sizeof(ts));
                    snap.crtime_sec = (int64_t)ts.tv_sec;
                    field += sizeof(ts);
                }
            }

            if (snap.name != NULL && snap.name_len > 0U) {
                if (!callback(&snap, context)) {
                    return 0;
                }
            }
        }
    }
}

int32_t silt_list_apfs_snapshots(
    const char       *mount_path,
    silt_snapshot_cb  callback,
    void             *context
) {
    if (mount_path == NULL || mount_path[0] == '\0' || callback == NULL) {
        return EINVAL;
    }

    int dirfd = open(mount_path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) {
        return errno;
    }

    const size_t buf_size = 64U * 1024U;
    void *buf = silt_bulk_buffer_create(buf_size);
    if (buf == NULL) {
        (void)close(dirfd);
        return ENOMEM;
    }

    /* Try full metadata first; fall back gracefully if APFS restricts optional attr bits */
    int32_t err = silt_list_snapshots_with_attrs(
        dirfd,
        ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJID | ATTR_CMN_CRTIME,
        buf,
        buf_size,
        callback,
        context
    );
    if (err == EINVAL || err == ENOTSUP) {
        (void)lseek(dirfd, 0, SEEK_SET);
        err = silt_list_snapshots_with_attrs(
            dirfd,
            ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJID,
            buf,
            buf_size,
            callback,
            context
        );
    }
    if (err == EINVAL || err == ENOTSUP) {
        (void)lseek(dirfd, 0, SEEK_SET);
        err = silt_list_snapshots_with_attrs(
            dirfd,
            ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME,
            buf,
            buf_size,
            callback,
            context
        );
    }

    silt_bulk_buffer_destroy(buf);
    (void)close(dirfd);
    return err;
}

int32_t silt_enter_background_io_mode(void) {
    if (setpriority(PRIO_DARWIN_THREAD, 0, PRIO_DARWIN_BG) != 0) {
        return errno;
    }
    if (setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE) != 0) {
        return errno;
    }
    return 0;
}

int32_t silt_leave_background_io_mode(void) {
    int32_t first_err = 0;
    if (setpriority(PRIO_DARWIN_THREAD, 0, 0) != 0) {
        first_err = errno;
    }
    if (setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_DEFAULT) != 0) {
        if (first_err == 0) {
            first_err = errno;
        }
    }
    return first_err;
}

int32_t silt_get_thread_disk_iopolicy(void) {
    return getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD);
}

typedef struct silt_unlink_state {
    dev_t                   expected_dev;
    uid_t                   current_euid;
    const int32_t          *cancel_flag;
    silt_unlink_progress_cb progress_cb;
    void                   *context;
    uint64_t                files_deleted;
    uint64_t                dirs_deleted;
    uint64_t                bytes_freed;
    uint64_t                last_reported_ops;
    int32_t                 first_error;
    bool                    was_cancelled;
} silt_unlink_state_t;

static inline bool silt_is_cancelled(const silt_unlink_state_t *state) {
    if (state->cancel_flag == NULL) {
        return false;
    }
    return __atomic_load_n(state->cancel_flag, __ATOMIC_ACQUIRE) != 0;
}

static inline void silt_record_error(silt_unlink_state_t *state, int32_t err) {
    if (err != 0 && state->first_error == 0) {
        state->first_error = err;
    }
}

static inline void silt_maybe_report_progress(silt_unlink_state_t *state, bool force) {
    if (state->progress_cb == NULL) {
        return;
    }
    uint64_t total_ops = state->files_deleted + state->dirs_deleted;
    if (force || (total_ops - state->last_reported_ops) >= SILT_PROGRESS_STRIDE) {
        state->last_reported_ops = total_ops;
        silt_unlink_progress_t prog;
        prog.files_deleted = state->files_deleted;
        prog.dirs_deleted  = state->dirs_deleted;
        prog.bytes_freed   = state->bytes_freed;
        state->progress_cb(&prog, state->context);
    }
}

/* Takes ownership of dir_fd and always closes it (via closedir or close). */
static void silt_unlink_dir_fd_recursive(
    int                  dir_fd,
    uint32_t             depth,
    silt_unlink_state_t *state
) {
    if (depth >= SILT_MAX_UNLINK_DEPTH) {
        silt_record_error(state, ELOOP);
        (void)close(dir_fd);
        return;
    }

    struct stat dir_st;
    if (fstat(dir_fd, &dir_st) != 0) {
        silt_record_error(state, errno);
        (void)close(dir_fd);
        return;
    }

    if (dir_st.st_dev != state->expected_dev) {
        silt_record_error(state, EXDEV);
        (void)close(dir_fd);
        return;
    }

    if (silt_flags_protected(dir_st.st_flags)) {
        silt_record_error(state, EPERM);
        (void)close(dir_fd);
        return;
    }

    /* Make read-only developer cache dirs (e.g., Go module cache 0555) writable when user-owned */
    if ((dir_st.st_mode & S_IWUSR) == 0 && dir_st.st_uid == state->current_euid) {
        (void)fchmod(dir_fd, (dir_st.st_mode & 07777U) | S_IRWXU);
    }

    DIR *dir = fdopendir(dir_fd);
    if (dir == NULL) {
        silt_record_error(state, errno);
        (void)close(dir_fd);
        return;
    }

    int dfd = dirfd(dir);

    for (unsigned pass = 0; pass < 4U; pass++) {
        if (pass > 0U) {
            rewinddir(dir);
        }

        bool saw_any_entry = false;
        bool made_progress = false;

        for (;;) {
            if (silt_is_cancelled(state)) {
                state->was_cancelled = true;
                (void)closedir(dir);
                return;
            }

            errno = 0;
            struct dirent *ent = readdir(dir);
            if (ent == NULL) {
                if (errno != 0) {
                    silt_record_error(state, errno);
                }
                break;
            }

            const char *name = ent->d_name;
            if ((name[0] == '.' && name[1] == '\0') ||
                (name[0] == '.' && name[1] == '.' && name[2] == '\0')) {
                continue;
            }

            saw_any_entry = true;

            struct stat child_st;
            if (fstatat(dfd, name, &child_st, AT_SYMLINK_NOFOLLOW) != 0) {
                if (errno != ENOENT) {
                    silt_record_error(state, errno);
                }
                continue;
            }

            if (child_st.st_dev != state->expected_dev) {
                silt_record_error(state, EXDEV);
                continue;
            }

            if (silt_flags_protected(child_st.st_flags)) {
                silt_record_error(state, EPERM);
                continue;
            }

            if (S_ISDIR(child_st.st_mode)) {
                int child_fd = openat(dfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (child_fd < 0) {
                    if (errno == EACCES && child_st.st_uid == state->current_euid) {
                        (void)fchmodat(dfd, name, (child_st.st_mode & 07777U) | S_IRWXU, AT_SYMLINK_NOFOLLOW);
                        child_fd = openat(dfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                    }
                    if (child_fd < 0) {
                        if (errno != ENOENT) {
                            silt_record_error(state, errno);
                        }
                        continue;
                    }
                }

                struct stat opened_st;
                if (fstat(child_fd, &opened_st) != 0) {
                    silt_record_error(state, errno);
                    (void)close(child_fd);
                    continue;
                }
                if (opened_st.st_dev != state->expected_dev || opened_st.st_ino != child_st.st_ino) {
                    silt_record_error(state, EXDEV);
                    (void)close(child_fd);
                    continue;
                }

                silt_unlink_dir_fd_recursive(child_fd, depth + 1U, state);
                if (state->was_cancelled) {
                    (void)closedir(dir);
                    return;
                }

                if (unlinkat(dfd, name, AT_REMOVEDIR) == 0) {
                    state->dirs_deleted += 1ULL;
                    made_progress = true;
                    silt_maybe_report_progress(state, false);
                } else if (errno != ENOENT) {
                    silt_record_error(state, errno);
                }
            } else {
                /* Regular file, symlink, FIFO, socket, etc. — never follow symlinks */
                if (unlinkat(dfd, name, 0) == 0) {
                    state->files_deleted += 1ULL;
                    if (S_ISREG(child_st.st_mode) && child_st.st_blocks > 0) {
                        state->bytes_freed += (uint64_t)child_st.st_blocks * 512ULL;
                    }
                    made_progress = true;
                    silt_maybe_report_progress(state, false);
                } else if (errno != ENOENT) {
                    silt_record_error(state, errno);
                }
            }
        }

        if (!saw_any_entry || !made_progress) {
            break;
        }
    }

    (void)closedir(dir);
}

int32_t silt_safe_unlink_subtree(
    const char              *target_path,
    const int32_t           *cancel_flag,
    silt_unlink_progress_cb  progress_cb,
    void                    *context,
    silt_unlink_result_t    *out_result
) {
    if (out_result != NULL) {
        memset(out_result, 0, sizeof(*out_result));
    }
    if (target_path == NULL || target_path[0] == '\0') {
        return EINVAL;
    }

    size_t raw_len = strlen(target_path);
    if (raw_len >= PATH_MAX) {
        return ENAMETOOLONG;
    }

    /* Trim trailing slashes while refusing "/" unconditionally */
    while (raw_len > 1U && target_path[raw_len - 1U] == '/') {
        raw_len--;
    }
    if (raw_len == 1U && target_path[0] == '/') {
        return EINVAL;
    }

    char normalized[PATH_MAX];
    memcpy(normalized, target_path, raw_len);
    normalized[raw_len] = '\0';

    const char *last_slash = strrchr(normalized, '/');
    char parent_path[PATH_MAX];
    const char *base_name = NULL;

    if (last_slash == NULL) {
        parent_path[0] = '.';
        parent_path[1] = '\0';
        base_name = normalized;
    } else if (last_slash == normalized) {
        parent_path[0] = '/';
        parent_path[1] = '\0';
        base_name = last_slash + 1;
    } else {
        size_t parent_len = (size_t)(last_slash - normalized);
        memcpy(parent_path, normalized, parent_len);
        parent_path[parent_len] = '\0';
        base_name = last_slash + 1;
    }

    if (base_name[0] == '\0' ||
        (base_name[0] == '.' && base_name[1] == '\0') ||
        (base_name[0] == '.' && base_name[1] == '.' && base_name[2] == '\0')) {
        return EINVAL;
    }

    int parent_fd = open(parent_path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (parent_fd < 0) {
        return errno;
    }

    struct stat root_st;
    if (fstatat(parent_fd, base_name, &root_st, AT_SYMLINK_NOFOLLOW) != 0) {
        int32_t err = errno;
        (void)close(parent_fd);
        return err;
    }

    if (silt_flags_protected(root_st.st_flags)) {
        (void)close(parent_fd);
        return EPERM;
    }

    silt_unlink_state_t state;
    memset(&state, 0, sizeof(state));
    state.expected_dev = root_st.st_dev;
    state.current_euid = geteuid();
    state.cancel_flag  = cancel_flag;
    state.progress_cb  = progress_cb;
    state.context      = context;

    if (silt_is_cancelled(&state)) {
        state.was_cancelled = true;
        (void)close(parent_fd);
        if (out_result != NULL) {
            out_result->was_cancelled = true;
        }
        return ECANCELED;
    }

    if (!S_ISDIR(root_st.st_mode)) {
        /* Regular file or symlink itself: unlink without following */
        if (unlinkat(parent_fd, base_name, 0) != 0) {
            int32_t err = errno;
            (void)close(parent_fd);
            return err;
        }
        state.files_deleted = 1ULL;
        if (S_ISREG(root_st.st_mode) && root_st.st_blocks > 0) {
            state.bytes_freed = (uint64_t)root_st.st_blocks * 512ULL;
        }
        silt_maybe_report_progress(&state, true);
        (void)close(parent_fd);
        if (out_result != NULL) {
            out_result->files_deleted = state.files_deleted;
            out_result->bytes_freed   = state.bytes_freed;
        }
        return 0;
    }

    int target_fd = openat(parent_fd, base_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (target_fd < 0) {
        if (errno == EACCES && root_st.st_uid == state.current_euid) {
            (void)fchmodat(parent_fd, base_name, (root_st.st_mode & 07777U) | S_IRWXU, AT_SYMLINK_NOFOLLOW);
            target_fd = openat(parent_fd, base_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        }
        if (target_fd < 0) {
            int32_t err = errno;
            (void)close(parent_fd);
            return err;
        }
    }

    struct stat opened_st;
    if (fstat(target_fd, &opened_st) != 0) {
        int32_t err = errno;
        (void)close(target_fd);
        (void)close(parent_fd);
        return err;
    }
    if (opened_st.st_dev != root_st.st_dev || opened_st.st_ino != root_st.st_ino) {
        (void)close(target_fd);
        (void)close(parent_fd);
        return EXDEV;
    }

    silt_unlink_dir_fd_recursive(target_fd, 0U, &state);

    if (!state.was_cancelled) {
        if (unlinkat(parent_fd, base_name, AT_REMOVEDIR) == 0) {
            state.dirs_deleted += 1ULL;
        } else if (errno != ENOENT) {
            silt_record_error(&state, errno);
        }
    }

    silt_maybe_report_progress(&state, true);
    (void)close(parent_fd);

    if (out_result != NULL) {
        out_result->files_deleted = state.files_deleted;
        out_result->dirs_deleted  = state.dirs_deleted;
        out_result->bytes_freed   = state.bytes_freed;
        out_result->first_error   = state.first_error;
        out_result->was_cancelled = state.was_cancelled;
    }

    if (state.was_cancelled) {
        return ECANCELED;
    }
    return state.first_error;
}

int32_t silt_atomic_rename_excl(const char *src_path, const char *dst_path) {
    if (src_path == NULL || dst_path == NULL) {
        return EINVAL;
    }
    if (renamex_np(src_path, dst_path, RENAME_EXCL) != 0) {
        return errno;
    }
    return 0;
}

int32_t silt_stat_entry(const char *path, bool follow_symlinks, silt_path_stat_t *out_stat) {
    if (path == NULL || out_stat == NULL) {
        return EINVAL;
    }
    memset(out_stat, 0, sizeof(*out_stat));
    struct stat st;
    int rc = follow_symlinks ? stat(path, &st) : lstat(path, &st);
    if (rc != 0) {
        return errno;
    }
    out_stat->dev           = (int32_t)st.st_dev;
    out_stat->inode         = (uint64_t)st.st_ino;
    out_stat->obj_type      = silt_map_mode_type(st.st_mode);
    out_stat->mode          = (uint32_t)st.st_mode;
    out_stat->uid           = (uint32_t)st.st_uid;
    out_stat->bsd_flags     = st.st_flags;
    out_stat->link_count    = (uint32_t)st.st_nlink;
    out_stat->logical_size  = st.st_size > 0 ? (uint64_t)st.st_size : 0ULL;
    out_stat->physical_size = st.st_blocks > 0 ? (uint64_t)st.st_blocks * 512ULL : 0ULL;
    out_stat->mtime_sec     = (int64_t)st.st_mtimespec.tv_sec;
    out_stat->atime_sec     = (int64_t)st.st_atimespec.tv_sec;
    return 0;
}

int32_t silt_get_volume_info(const char *path, silt_volume_info_t *out_info) {
    if (path == NULL || out_info == NULL) {
        return EINVAL;
    }
    memset(out_info, 0, sizeof(*out_info));
    struct statfs sfs;
    if (statfs(path, &sfs) != 0) {
        return errno;
    }
    snprintf(out_info->mount_point, sizeof(out_info->mount_point), "%s", sfs.f_mntonname);
    snprintf(out_info->fs_type_name, sizeof(out_info->fs_type_name), "%s", sfs.f_fstypename);
    out_info->fsid_val0   = sfs.f_fsid.val[0];
    out_info->fsid_val1   = sfs.f_fsid.val[1];
    out_info->block_size  = sfs.f_bsize;
    out_info->total_bytes = (uint64_t)sfs.f_blocks * (uint64_t)sfs.f_bsize;
    out_info->free_bytes  = (uint64_t)sfs.f_bfree * (uint64_t)sfs.f_bsize;
    out_info->avail_bytes = (uint64_t)sfs.f_bavail * (uint64_t)sfs.f_bsize;
    out_info->is_apfs     = (strcmp(sfs.f_fstypename, "apfs") == 0);
    return 0;
}

int32_t silt_clonefile(const char *src_path, const char *dst_path) {
    if (src_path == NULL || dst_path == NULL) {
        return EINVAL;
    }
    if (clonefile(src_path, dst_path, 0) != 0) {
        return errno;
    }
    return 0;
}

int32_t silt_current_pid(void) {
    return (int32_t)getpid();
}
