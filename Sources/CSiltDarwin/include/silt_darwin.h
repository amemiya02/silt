#ifndef SILT_DARWIN_H
#define SILT_DARWIN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Recommended aligned buffer size for getattrlistbulk() */
#define SILT_BULK_BUFFER_DEFAULT_SIZE (128U * 1024U)

/* Object types mapped from <sys/vnode.h> enum vtype */
#define SILT_OBJ_UNKNOWN 0U
#define SILT_OBJ_REG     1U
#define SILT_OBJ_DIR     2U
#define SILT_OBJ_LNK     3U
#define SILT_OBJ_FIFO    4U
#define SILT_OBJ_CHR     5U
#define SILT_OBJ_BLK     6U
#define SILT_OBJ_SOCK    7U

/* BSD file flags exposed for Swift without relying on header macro re-exports */
#define SILT_FLAG_UF_IMMUTABLE  0x00000002U
#define SILT_FLAG_UF_COMPRESSED 0x00000020U
#define SILT_FLAG_UF_DATAVAULT  0x00000080U
#define SILT_FLAG_SF_IMMUTABLE  0x00020000U
#define SILT_FLAG_SF_RESTRICTED 0x00080000U
#define SILT_FLAG_SF_FIRMLINK   0x00800000U

/* Process lock types */
#define SILT_LOCK_OPEN_FD 1U
#define SILT_LOCK_CWD     2U

typedef struct silt_dir_entry {
    const char *name;          /* UTF-8 NUL-terminated pointer valid only during callback */
    uint16_t    name_len;      /* Byte length excluding NUL terminator */
    uint8_t     obj_type;      /* SILT_OBJ_* */
    uint8_t     is_mountpoint; /* Non-zero if DIR_MNTSTATUS_MNTPOINT is set */
    int32_t     dev;           /* ATTR_CMN_DEVID */
    int32_t     fsid_val0;     /* ATTR_CMN_FSID val[0] */
    int32_t     fsid_val1;     /* ATTR_CMN_FSID val[1] */
    uint64_t    inode;         /* ATTR_CMN_FILEID */
    uint64_t    logical_size;  /* ATTR_FILE_TOTALSIZE */
    uint64_t    physical_size; /* ATTR_FILE_ALLOCSIZE */
    int64_t     mtime_sec;     /* ATTR_CMN_MODTIME tv_sec */
    int64_t     atime_sec;     /* ATTR_CMN_ACCTIME tv_sec */
    uint32_t    bsd_flags;     /* ATTR_CMN_FLAGS */
    uint32_t    link_count;    /* ATTR_FILE_LINKCOUNT */
    uint32_t    entry_error;   /* ATTR_CMN_ERROR if non-zero */
} silt_dir_entry_t;

typedef bool (*silt_dir_entry_cb)(const silt_dir_entry_t *entry, void *context);

typedef struct silt_process_lock {
    int32_t     pid;
    int32_t     fd;            /* >= 0 for SILT_LOCK_OPEN_FD, -1 for SILT_LOCK_CWD */
    uint8_t     lock_kind;     /* SILT_LOCK_OPEN_FD or SILT_LOCK_CWD */
    const char *process_name;  /* Short executable name, valid during callback */
    const char *process_path;  /* Full executable path (may be empty), valid during callback */
    const char *locked_path;   /* Open file or CWD path, valid during callback */
} silt_process_lock_t;

typedef bool (*silt_process_lock_cb)(const silt_process_lock_t *lock_entry, void *context);

typedef struct silt_snapshot_entry {
    const char *name;          /* UTF-8 NUL-terminated snapshot name, valid during callback */
    uint16_t    name_len;      /* Byte length excluding NUL terminator */
    uint64_t    obj_id;        /* Snapshot object ID if returned, else 0 */
    int64_t     crtime_sec;    /* Snapshot creation time (Unix seconds) if returned, else 0 */
} silt_snapshot_entry_t;

typedef bool (*silt_snapshot_cb)(const silt_snapshot_entry_t *snapshot, void *context);

typedef struct silt_unlink_progress {
    uint64_t files_deleted;
    uint64_t dirs_deleted;
    uint64_t bytes_freed;
} silt_unlink_progress_t;

typedef void (*silt_unlink_progress_cb)(const silt_unlink_progress_t *progress, void *context);

typedef struct silt_unlink_result {
    uint64_t files_deleted;
    uint64_t dirs_deleted;
    uint64_t bytes_freed;
    int32_t  first_error;
    bool     was_cancelled;
} silt_unlink_result_t;

typedef struct silt_path_stat {
    int32_t  dev;
    uint64_t inode;
    uint8_t  obj_type;
    uint32_t mode;
    uint32_t uid;
    uint32_t bsd_flags;
    uint32_t link_count;
    uint64_t logical_size;
    uint64_t physical_size;
    int64_t  mtime_sec;
    int64_t  atime_sec;
} silt_path_stat_t;

typedef struct silt_volume_info {
    char     mount_point[1024];
    char     fs_type_name[64];
    int32_t  fsid_val0;
    int32_t  fsid_val1;
    uint32_t block_size;
    uint64_t total_bytes;
    uint64_t free_bytes;
    uint64_t avail_bytes;
    bool     is_apfs;
} silt_volume_info_t;

/* Page-aligned reusable buffer for getattrlistbulk() workers */
void *silt_bulk_buffer_create(size_t size);
void  silt_bulk_buffer_destroy(void *buffer);

/*
 * Bulk directory metadata reader backed by Darwin getattrlistbulk().
 * Never follows symlinks (opens directory with O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC).
 * If reusable_buf is NULL, allocates a temporary 128 KB aligned buffer for the call.
 * Returns 0 on success (including cooperative early stop), or positive errno on open/read error.
 */
int32_t silt_read_dir_bulk(
    const char        *path,
    void              *reusable_buf,
    size_t             reusable_buf_size,
    int32_t           *out_dir_dev,
    silt_dir_entry_cb  callback,
    void              *context
);

/*
 * Variant operating on an already-opened directory file descriptor (does not close dirfd).
 */
int32_t silt_read_dir_bulk_fd(
    int                dirfd,
    void              *reusable_buf,
    size_t             reusable_buf_size,
    silt_dir_entry_cb  callback,
    void              *context
);

/*
 * Enumerates open vnode file descriptors and current working directories across accessible processes
 * via libproc (proc_listallpids, proc_pidpath, PROC_PIDVNODEPATHINFO, PROC_PIDLISTFDS).
 * Pass exclude_pid > 0 (e.g., getpid()) to skip a specific process, or 0 to inspect all PIDs.
 * Returns 0 on success, or positive errno on fatal allocation/enumeration failure.
 */
int32_t silt_collect_process_locks(
    int32_t              exclude_pid,
    silt_process_lock_cb callback,
    void                *context
);

/*
 * Lists APFS local snapshots on a mounted volume via fs_snapshot_list().
 * Returns 0 on success, or positive errno on failure (e.g., ENOTSUP on non-APFS volumes).
 */
int32_t silt_list_apfs_snapshots(
    const char       *mount_path,
    silt_snapshot_cb  callback,
    void             *context
);

/*
 * Configures calling worker thread for background CPU and throttled disk I/O
 * (PRIO_DARWIN_BG + IOPOL_THROTTLE), or restores default priority/I/O policy.
 * Returns 0 on success or positive errno.
 */
int32_t silt_enter_background_io_mode(void);
int32_t silt_leave_background_io_mode(void);
int32_t silt_get_thread_disk_iopolicy(void);

/*
 * Descriptor-safe recursive subtree unlinker.
 * Uses openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW) and unlinkat(), enforcing dev_t boundaries,
 * rejecting protected BSD flags (SF_RESTRICTED, SF_IMMUTABLE, UF_IMMUTABLE, SF_FIRMLINK),
 * never following symlinks, and supporting cooperative cancellation via *cancel_flag != 0.
 * Returns 0 on full success, ECANCELED if cancelled, or positive errno.
 */
int32_t silt_safe_unlink_subtree(
    const char              *target_path,
    const int32_t           *cancel_flag,
    silt_unlink_progress_cb  progress_cb,
    void                    *context,
    silt_unlink_result_t    *out_result
);

/*
 * Exclusive atomic rename (renamex_np with RENAME_EXCL): fails with EEXIST rather than overwriting.
 */
int32_t silt_atomic_rename_excl(const char *src_path, const char *dst_path);

/*
 * Lightweight stat/lstat helper surfacing physical blocks, BSD flags, dev_t, and inode.
 */
int32_t silt_stat_entry(const char *path, bool follow_symlinks, silt_path_stat_t *out_stat);

/*
 * Volume mount point and statfs metrics.
 */
int32_t silt_get_volume_info(const char *path, silt_volume_info_t *out_info);

/*
 * APFS Copy-on-Write clone helper (wraps clonefile(2)).
 */
int32_t silt_clonefile(const char *src_path, const char *dst_path);

/*
 * Returns current process ID (wrapper avoiding Darwin/Swift 6 concurrency globals issues).
 */
int32_t silt_current_pid(void);

#ifdef __cplusplus
}
#endif

#endif /* SILT_DARWIN_H */
