/* Keep partial downloads beside the destination, and publish by rename only
   after the entire representation has been received and synced. */
#include <errno.h>
#include <sys/file.h>

typedef struct {
    int fd, resume, meta_fd, created;
    char *path, *partial, *meta;
    uint64_t resource;
} Download;

static int write_all(int fd, const void *data, size_t size) {
    const unsigned char *cursor = data;
    while (size) {
        ssize_t count = write(fd, cursor, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        cursor += count;
        size -= (size_t)count;
    }
    return 1;
}

static int regular_private_file(int fd) {
    struct stat s;
    return fd >= 0 && !fstat(fd, &s) && S_ISREG(s.st_mode) &&
           s.st_nlink == 1 && s.st_uid == geteuid();
}

void req_download_close(void *handle) {
    Download *d = handle;
    if (!d) return;
    if (d->meta_fd >= 0) close(d->meta_fd);
    if (d->fd >= 0) {
        if ((!d->resume || d->created) && d->partial) unlink(d->partial);
        close(d->fd);
    }
    free(d->partial);
    free(d->meta);
    free(d->path);
    free(d);
}

void *req_download_open(const char *path, const char *url, int resume,
                        int64_t *offset, char *validator, size_t capacity) {
    Download *d = calloc(1, sizeof(*d));
    if (!d) return NULL;
    d->fd = d->meta_fd = -1;
    d->resume = resume;
    d->path = strdup(path);
    size_t length = strlen(path) + 32;
    d->partial = malloc(length);
    d->meta = malloc(length);
    if (!d->partial || !d->meta || !d->path) goto error;
    *offset = 0;
    validator[0] = 0;
    if (!resume) {
        snprintf(d->partial, length, "%s.part.XXXXXX", path);
        d->fd = mkstemp(d->partial);
        if (d->fd < 0) goto error;
        return d;
    }
    /* Scope the validator to the URL without saving its query string. */
    d->resource = UINT64_C(14695981039346656037);
    while (*url) d->resource = (d->resource ^ (unsigned char)*url++) * UINT64_C(1099511628211);
    snprintf(d->partial, length, "%s.part", path);
    snprintf(d->meta, length, "%s.part.etag", path);
    int flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_RDWR;
    d->fd = open(d->partial, flags | O_CREAT | O_EXCL, 0600);
    if (d->fd >= 0) d->created = 1;
    else if (errno == EEXIST) d->fd = open(d->partial, flags);
    if (!regular_private_file(d->fd) || flock(d->fd, LOCK_EX | LOCK_NB)) goto error;
    off_t size = lseek(d->fd, 0, SEEK_END);
    if (size < 0) goto error;
    if (!d->created) {
        /* Refuse to truncate an unrelated .part or .etag file. */
        d->meta_fd = open(d->meta, flags);
        uint64_t resource;
        if (!regular_private_file(d->meta_fd) ||
            read(d->meta_fd, &resource, sizeof(resource)) != sizeof(resource) ||
            resource != d->resource) goto error;
        ssize_t n = read(d->meta_fd, validator, capacity);
        if (n < 0 || (size_t)n >= capacity) goto error;
        if (n >= 2 && validator[0] == '"' && validator[n-1] == '"' &&
            !memchr(validator, 0, (size_t)n)) {
            validator[n] = 0;
            *offset = size;
        }
    }
    return d;
error:
    req_download_close(d);
    return NULL;
}

int req_download_reset(void *handle, const char *etag) {
    Download *d = handle;
    if (ftruncate(d->fd, 0) || lseek(d->fd, 0, SEEK_SET)) return 0;
    if (!d->resume) return 1;
    if (d->created) {
        d->meta_fd = open(d->meta, O_CLOEXEC | O_NOFOLLOW | O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (d->meta_fd < 0) return 0;
    }
    int meta = d->meta_fd;
    if (ftruncate(meta, 0) || lseek(meta, 0, SEEK_SET) ||
        !write_all(meta, &d->resource, sizeof(d->resource)) ||
        !write_all(meta, etag, strlen(etag)) || fsync(meta)) {
        if (d->created) unlink(d->meta);
        return 0;
    }
    d->created = 0;
    return 1;
}

int req_download_write(void *handle, const unsigned char *data, size_t length) {
    return write_all(((Download *)handle)->fd, data, length);
}

int req_download_commit(void *handle) {
    Download *d = handle;
    if (fsync(d->fd) || rename(d->partial, d->path)) return 0;
    if (d->resume) unlink(d->meta);
    close(d->fd);
    d->fd = -1;
    return 1;
}
