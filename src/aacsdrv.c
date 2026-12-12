/*
 * The AACS MMC channel for aacsdrive.zig: the SCSI passthrough commands a volume ID read needs, on the
 * three platforms the plugin builds for.
 *
 * The device handle comes from VLC's own file API (vlc_open/vlc_close, which is CreateFileW on Windows,
 * open() elsewhere), so only the command itself is platform code:
 *
 *   Linux    ioctl(fd, SG_IO) on /dev/srN
 *   Windows  DeviceIoControl(IOCTL_SCSI_PASS_THROUGH_DIRECT) on \\.\X:
 *   macOS    ioctl(fd, DKIOCDVD{REPORTKEY,READSTRUCTURE,SENDKEY}) on /dev/rdiskN
 *
 * macOS carries only the three AACS commands (all a volume ID read sends), and reports no sense data;
 * there a failed command means the drive refused it.
 *
 * Return codes of hddvd_drv_cmd(): 0 the command ran, -1 it could not be sent, -2 the drive refused it
 * (CHECK CONDITION), -3 this channel cannot carry it.
 */

#ifdef _WIN32
# include "win32_fixups.h" /* must precede the VLC headers */
#endif

#include <vlc_common.h>

/*
 * libvlccore's file API (declare vlc_fs.h's functions: the plugin SDK does not ship that header, but both
 * are exported and are what VLC's own modules use). vlc_open() is CreateFileW on Windows, which is what
 * opening "\\.\X:" needs, and open() elsewhere.
 */
int vlc_open(const char *filename, int flags, ...);
int vlc_close(int fd);

#include <string.h>
#include <stdio.h>
#include <fcntl.h>
#include <stdlib.h>

#include "aacsdrv.h"

#ifdef _WIN32
# include <windows.h>
# include <winioctl.h>
# include <ntddscsi.h>
# include <io.h>
# include <ctype.h>

/* FILE_SHARE_DELETE keeps a mounted volume usable; SPTI needs at least read access. */
static int drv_open(const char *dev)
{
    int fd = vlc_open(dev, O_RDWR | O_BINARY);
    if (fd == -1)
        fd = vlc_open(dev, O_RDONLY | O_BINARY);
    return fd;
}

static int drv_cmd(int fd, const unsigned char *cdb, unsigned char *buf,
                   unsigned int len, int dir)
{
    intptr_t h = _get_osfhandle(fd);
    if (h == -1)
        return -1;

    struct {
        SCSI_PASS_THROUGH_DIRECT sptd;
        UCHAR sense[64];
    } req;

    memset(&req, 0, sizeof(req));
    req.sptd.Length = sizeof(req.sptd);
    req.sptd.CdbLength = 16;
    req.sptd.SenseInfoLength = sizeof(req.sense);
    req.sptd.DataIn = dir == HDDVD_DRV_OUT ? SCSI_IOCTL_DATA_OUT
                   : dir == HDDVD_DRV_IN  ? SCSI_IOCTL_DATA_IN
                                          : SCSI_IOCTL_DATA_UNSPECIFIED;
    req.sptd.DataTransferLength = len;
    req.sptd.TimeOutValue = 20; /* seconds */
    req.sptd.DataBuffer = len ? buf : NULL;
    req.sptd.SenseInfoOffset = offsetof(typeof(req), sense);
    memcpy(req.sptd.Cdb, cdb, 16);

    DWORD ret = 0;
    if (!DeviceIoControl((HANDLE)h, IOCTL_SCSI_PASS_THROUGH_DIRECT,
                         &req, sizeof(req), &req, sizeof(req), &ret, NULL))
        return -1;
    return req.sptd.ScsiStatus ? -2 : 0;
}

/* The drive of a folder on a disc (GetDriveType says CD-ROM), else -1. */
static int drv_device_disc(const char *path, char *out, size_t n)
{
    if (!isalpha((unsigned char)path[0]) || path[1] != ':')
        return -1;
    char drive[] = { path[0], ':', '\\', 0 };
    if (GetDriveTypeA(drive) != DRIVE_CDROM)
        return -1;
    snprintf(out, n, "\\\\.\\%c:", path[0]);
    return 0;
}

/* "D:" or "D:\…" → "\\.\D:" */
static int drv_device(const char *path, char *out, size_t n)
{
    if (!strncmp(path, "\\\\\\\\.\\\\", 6)) {
        snprintf(out, n, "%s", path);
        return 0;
    }
    if (isalpha((unsigned char)path[0]) && path[1] == ':') {
        snprintf(out, n, "\\\\.\\%c:", path[0]);
        return 0;
    }
    return -1;
}

#elif defined(__APPLE__)

# include <sys/types.h>
# include <sys/ioctl.h>
# include <sys/param.h>
# include <sys/mount.h>
# include <errno.h>
# include <IOKit/storage/IODVDMediaBSDClient.h>

static int drv_open(const char *dev)
{
    int fd = vlc_open(dev, O_RDWR | O_NONBLOCK);
    if (fd == -1)
        fd = vlc_open(dev, O_RDONLY | O_NONBLOCK);
    return fd;
}

static int drv_cmd(int fd, const unsigned char *cdb, unsigned char *buf,
                   unsigned int len, int dir)
{
    VLC_UNUSED(dir);
    int rv;
    int err;

    switch (cdb[0]) {
    case 0xAD: { /* READ DISC STRUCTURE */
        dk_dvd_read_structure_t s;
        memset(&s, 0, sizeof(s));
        s.format      = cdb[7];
        s.address     = ((uint32_t)cdb[2] << 24) | ((uint32_t)cdb[3] << 16) |
                        ((uint32_t)cdb[4] << 8) | cdb[5];
        s.layer       = cdb[6];
        s.grantID     = (cdb[10] >> 6) & 0x03;
        s.buffer      = buf;
        s.bufferLength = (uint16_t)len;
        rv = ioctl(fd, DKIOCDVDREADSTRUCTURE, &s);
        break;
    }
    case 0xA4: { /* REPORT KEY */
        dk_dvd_report_key_t s;
        memset(&s, 0, sizeof(s));
        s.format   = cdb[10] & 0x3F;
        s.keyClass = cdb[7];
        s.address  = ((uint32_t)cdb[2] << 24) | ((uint32_t)cdb[3] << 16) |
                     ((uint32_t)cdb[4] << 8) | cdb[5];
        s.grantID  = (cdb[10] >> 6) & 0x03;
        s.buffer   = buf;
        s.bufferLength = (uint16_t)len;
        rv = ioctl(fd, DKIOCDVDREPORTKEY, &s);
        break;
    }
    case 0xA3: { /* SEND KEY */
        dk_dvd_send_key_t s;
        memset(&s, 0, sizeof(s));
        s.format   = cdb[10] & 0x3F;
        s.keyClass = cdb[7];
        s.grantID  = (cdb[10] >> 6) & 0x03;
        s.buffer   = buf;
        s.bufferLength = (uint16_t)len;
        rv = ioctl(fd, DKIOCDVDSENDKEY, &s);
        break;
    }
    default:
        return -3; /* INQUIRY and friends: not carried here */
    }

    err = errno;
    if (rv == 0)
        return 0;
    if (err == ENOTTY || err == EINVAL || err == EOPNOTSUPP)
        return -3;
    return -2; /* no sense data: the drive refused */
}

/* The disk of a folder on an optical filesystem (a mounted disc), else -1. */
static int drv_device_disc(const char *path, char *out, size_t n)
{
    struct statfs st;
    if (statfs(path, &st) != 0)
        return -1;
    if (strcmp(st.f_fstypename, "cd9660") != 0 && strcmp(st.f_fstypename, "udf") != 0)
        return -1;
    const char *base = strrchr(st.f_mntfromname, '/');
    base = base ? base + 1 : st.f_mntfromname;
    if (strncmp(base, "disk", 4) != 0)
        return -1;
    char disk[64];
    snprintf(disk, sizeof(disk), "%s", base);
    char *s = strrchr(disk, 's');
    if (s && s[1] >= '0' && s[1] <= '9' && s > disk + 4)
        *s = '\0';
    snprintf(out, n, "/dev/r%s", disk);
    return 0;
}

/* "/dev/rdiskN", "/dev/diskN", "/dev/diskNsM" or a mount point → "/dev/rdiskN" */
static int drv_device(const char *path, char *out, size_t n)
{
    if (!strncmp(path, "/dev/r", 6)) {
        snprintf(out, n, "%s", path);
        return 0;
    }
    if (!strncmp(path, "/dev/disk", 9)) {
        char disk[64];
        snprintf(disk, sizeof(disk), "%s", path + 5); /* "diskN[sM]" */
        char *s = strrchr(disk, 's');
        if (s && s[1] >= '0' && s[1] <= '9' && s > disk + 4)
            *s = '\0';
        snprintf(out, n, "/dev/r%s", disk);
        return 0;
    }
    struct statfs st;
    if (statfs(path, &st) != 0)
        return -1;
    const char *base = strrchr(st.f_mntfromname, '/');
    base = base ? base + 1 : st.f_mntfromname;
    if (strncmp(base, "disk", 4) != 0)
        return -1;
    char disk[64];
    snprintf(disk, sizeof(disk), "%s", base);
    char *s = strrchr(disk, 's');
    if (s && s[1] >= '0' && s[1] <= '9' && s > disk + 4)
        *s = '\0';
    snprintf(out, n, "/dev/r%s", disk);
    return 0;
}

#else /* Linux and other *nix with sg.h */

# include <sys/types.h>
# include <sys/stat.h>
# include <sys/ioctl.h>
# include <scsi/sg.h>
# include <errno.h>

static int drv_open(const char *dev)
{
    int fd = vlc_open(dev, O_RDWR | O_NONBLOCK);
    if (fd == -1)
        fd = vlc_open(dev, O_RDONLY | O_NONBLOCK);
    return fd;
}

static int drv_cmd(int fd, const unsigned char *cdb, unsigned char *buf,
                   unsigned int len, int dir)
{
    struct sg_io_hdr hdr;
    unsigned char sense[32];

    memset(&hdr, 0, sizeof(hdr));
    hdr.interface_id = 'S';
    hdr.cmdp = (unsigned char *)cdb;
    hdr.cmd_len = 16;
    hdr.dxfer_direction = dir == HDDVD_DRV_OUT ? SG_DXFER_TO_DEV
                        : dir == HDDVD_DRV_IN  ? SG_DXFER_FROM_DEV
                                               : SG_DXFER_NONE;
    hdr.dxfer_len = len;
    hdr.dxferp = len ? buf : NULL;
    hdr.sbp = sense;
    hdr.mx_sb_len = sizeof(sense);
    hdr.timeout = 20000; /* ms */

    if (ioctl(fd, SG_IO, &hdr) < 0)
        return (errno == ENOTTY || errno == EINVAL) ? -3 : -1;
    return (hdr.status || hdr.host_status) ? -2 : 0;
}

/* The device of a folder on an optical filesystem (a mounted disc), else -1. */
static int drv_device_disc(const char *path, char *out, size_t n)
{
    char *real = realpath(path, NULL);
    if (!real)
        return -1;
    FILE *f = fopen("/proc/mounts", "r");
    if (!f) {
        free(real);
        return -1;
    }
    char line[512];
    size_t best = 0;
    int found = -1;
    while (fgets(line, sizeof(line), f)) {
        char dev[256], mnt[256], type[64];
        if (sscanf(line, "%255s %255s %63s", dev, mnt, type) != 3)
            continue;
        if (strcmp(type, "iso9660") != 0 && strcmp(type, "udf") != 0)
            continue;
        size_t l = strlen(mnt);
        if (l < best || strncmp(real, mnt, l) != 0)
            continue;
        if (real[l] != '\0' && real[l] != '/')
            continue;
        if (strncmp(dev, "/dev/", 5) != 0)
            continue;
        snprintf(out, n, "%s", dev);
        best = l;
        found = 0;
    }
    fclose(f);
    free(real);
    return found;
}

/* A block device as it is; otherwise the device behind the mount point. */
static int drv_device(const char *path, char *out, size_t n)
{
    struct stat st;
    if (stat(path, &st) != 0)
        return -1;
    if (S_ISBLK(st.st_mode)) {
        snprintf(out, n, "%s", path);
        return 0;
    }

    char *real = realpath(path, NULL);
    if (!real)
        return -1;

    FILE *f = fopen("/proc/mounts", "r");
    if (!f) {
        free(real);
        return -1;
    }
    char line[512];
    size_t best = 0;
    int found = -1;
    while (fgets(line, sizeof(line), f)) {
        char dev[256], mnt[256];
        if (sscanf(line, "%255s %255s", dev, mnt) != 2)
            continue;
        size_t l = strlen(mnt);
        if (l < best || strncmp(real, mnt, l) != 0)
            continue;
        if (real[l] != '\0' && real[l] != '/')
            continue;
        if (strncmp(dev, "/dev/", 5) != 0)
            continue;
        snprintf(out, n, "%s", dev);
        best = l;
        found = 0;
    }
    fclose(f);
    free(real);
    return found;
}

#endif

int hddvd_drv_device_for_disc(const char *path, char *out, size_t n)
{
    return drv_device_disc(path, out, n);
}

int hddvd_drv_open(const char *path, char *err, size_t errlen)
{
    char dev[256];
    if (drv_device(path, dev, sizeof(dev)) != 0) {
        snprintf(err, errlen, "not a drive or a path on one");
        return -1;
    }
    int fd = drv_open(dev);
    if (fd == -1)
        snprintf(err, errlen, "cannot open %s", dev);
    return fd;
}

int hddvd_drv_cmd(int fd, const unsigned char *cdb, unsigned char *buf,
                  unsigned int len, int dir)
{
    return drv_cmd(fd, cdb, buf, len, dir);
}

void hddvd_drv_close(int fd)
{
    vlc_close(fd);
}
