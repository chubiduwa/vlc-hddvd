#ifndef HDDVD_AACSDRV_H
#define HDDVD_AACSDRV_H

#include <stddef.h>

/* Data direction of one SCSI command. */
#define HDDVD_DRV_IN   0
#define HDDVD_DRV_OUT  1
#define HDDVD_DRV_NONE 2

/*
 * The drive behind a folder that sits on a mounted disc: fills `out` (e.g. "/dev/rdiskN", "/dev/sr0",
 * "\\\\.\\E:") and returns 0, or returns -1 when the folder is not on an optical filesystem (an image on
 * a disk, a copy of a disc on a hard disk).
 */
int hddvd_drv_device_for_disc(const char *path, char *out, size_t n);

/*
 * Opens the drive behind `path` (a device or a mount point of one) for the AACS commands.
 * Returns a file descriptor, or -1 with a reason in `err`.
 */
int hddvd_drv_open(const char *path, char *err, size_t errlen);

/*
 * Sends one 16-byte CDB. 0: the command ran; -1: it could not be sent; -2: the drive refused it
 * (CHECK CONDITION); -3: this platform's channel does not carry it.
 */
int hddvd_drv_cmd(int fd, const unsigned char *cdb, unsigned char *buf,
                  unsigned int len, int dir);

void hddvd_drv_close(int fd);

#endif
