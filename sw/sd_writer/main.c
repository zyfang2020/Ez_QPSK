/*
 * sd_writer: Temporary JTAG-driven SD card writer running in Zynq PS DDR.
 *
 * Host XSCT writes payloads into DATA_BUF_ADDR (0x10000000) and commands into
 * MAILBOX_ADDR (0x0FFFF000). This app formats FAT32 if requested, creates
 * directories, writes files to SD0, and performs full byte-for-byte readback
 * verification plus CRC32.
 */

#include <stdint.h>
#include <string.h>
#include "xparameters.h"
#include "xil_types.h"
#include "xil_cache.h"
#include "xil_printf.h"
#include "xgpiops.h"
#include "sleep.h"
#include "ff.h"

#define MAILBOX_ADDR        0x0FFFF000U
#define DATA_BUF_ADDR       0x10000000U
#define MAX_WRITE_BYTES     (32U * 1024U * 1024U)

#define READY_MAGIC         0x53445752U /* "SDWR" */

#define CMD_IDLE            0U
#define CMD_MOUNT           1U /* flags: bit0=auto_mkfs, bit1=force_mkfs, bit2=require_fat32 */
#define CMD_MKDIR           2U
#define CMD_WRITE_VERIFY    3U
#define CMD_UNMOUNT         4U

#define STATUS_OK           0U
#define STATUS_BUSY         1U
#define STATUS_ERR_MOUNT    0x80000001U
#define STATUS_ERR_MKFS     0x80000002U
#define STATUS_ERR_MKDIR    0x80000003U
#define STATUS_ERR_OPEN_W   0x80000004U
#define STATUS_ERR_WRITE    0x80000005U
#define STATUS_ERR_OPEN_R   0x80000006U
#define STATUS_ERR_READ     0x80000007U
#define STATUS_ERR_VERIFY   0x80000008U
#define STATUS_ERR_PARAM    0x80000009U

#define PIN_LED1            0U
#define PIN_LED2            13U

typedef struct {
    volatile u32 cmd;
    volatile u32 status;
    volatile u32 file_size;
    volatile u32 flags;
    volatile u32 result_crc;
    volatile u32 detail_err;
    volatile u32 ready_magic;
    volatile u32 reserved;
    char         path[128];
} sd_mailbox_t;

static FATFS   g_fatfs;
static XGpioPs g_gpio;
static u8      g_mkfs_work[65536] __attribute__((aligned(64)));
static u8      g_verify_chunk[32768] __attribute__((aligned(64)));

static u32 crc32_update(u32 crc, const u8 *buf, u32 len)
{
    u32 c = crc ^ 0xFFFFFFFFU;
    for (u32 i = 0U; i < len; i++) {
        c ^= (u32)buf[i];
        for (int b = 0; b < 8; b++) {
            c = (c >> 1) ^ (0xEDB88320U & (u32)(-(int)(c & 1U)));
        }
    }
    return c ^ 0xFFFFFFFFU;
}

static void init_leds(void)
{
    XGpioPs_Config *cfg = XGpioPs_LookupConfig(XPAR_XGPIOPS_0_DEVICE_ID);
    if (cfg && XGpioPs_CfgInitialize(&g_gpio, cfg, cfg->BaseAddr) == XST_SUCCESS) {
        XGpioPs_SetDirectionPin(&g_gpio, PIN_LED1, 1U);
        XGpioPs_SetOutputEnablePin(&g_gpio, PIN_LED1, 1U);
        XGpioPs_SetDirectionPin(&g_gpio, PIN_LED2, 1U);
        XGpioPs_SetOutputEnablePin(&g_gpio, PIN_LED2, 1U);
        XGpioPs_WritePin(&g_gpio, PIN_LED1, 0U); /* LED1 ON = ready */
        XGpioPs_WritePin(&g_gpio, PIN_LED2, 1U);
    }
}

static void handle_mount(sd_mailbox_t *mb)
{
    FRESULT res;
    u32 force_mkfs = (mb->flags & 2U) != 0U;
    u32 auto_mkfs  = (mb->flags & 1U) != 0U;

    if (force_mkfs) {
        res = f_mkfs("0:/", FM_FAT32, 0U, g_mkfs_work, sizeof(g_mkfs_work));
        if (res != FR_OK) {
            mb->status = STATUS_ERR_MKFS;
            mb->detail_err = (u32)res;
            return;
        }
    }

    res = f_mount(&g_fatfs, "0:/", 1);
    if (res == FR_NO_FILESYSTEM && auto_mkfs) {
        res = f_mkfs("0:/", FM_FAT32, 0U, g_mkfs_work, sizeof(g_mkfs_work));
        if (res != FR_OK) {
            mb->status = STATUS_ERR_MKFS;
            mb->detail_err = (u32)res;
            return;
        }
        res = f_mount(&g_fatfs, "0:/", 1);
    }

    if (res != FR_OK) {
        mb->status = STATUS_ERR_MOUNT;
        mb->detail_err = (u32)res;
        return;
    }

    if ((mb->flags & 4U) != 0U && g_fatfs.fs_type != FS_FAT32) {
        mb->status = STATUS_ERR_MOUNT;
        mb->detail_err = 0x100U | (u32)g_fatfs.fs_type;
        return;
    }

    mb->status = STATUS_OK;
    mb->detail_err = 0U;
}

static void handle_mkdir(sd_mailbox_t *mb)
{
    char path[128];
    memcpy(path, mb->path, sizeof(path));
    path[sizeof(path) - 1U] = '\0';

    FRESULT res = f_mkdir(path);
    if (res == FR_OK || res == FR_EXIST) {
        mb->status = STATUS_OK;
        mb->detail_err = (u32)res;
    } else {
        mb->status = STATUS_ERR_MKDIR;
        mb->detail_err = (u32)res;
    }
}

static void handle_write_verify(sd_mailbox_t *mb)
{
    FIL fil;
    FRESULT res;
    UINT xfer = 0U;
    u32 total = mb->file_size;
    const u8 *src = (const u8 *)(UINTPTR)DATA_BUF_ADDR;
    char path[128];

    memcpy(path, mb->path, sizeof(path));
    path[sizeof(path) - 1U] = '\0';

    if (total == 0U || total > MAX_WRITE_BYTES) {
        mb->status = STATUS_ERR_PARAM;
        mb->detail_err = total;
        return;
    }

    /* Invalidate cache so ARM reads exact bytes pushed by JTAG dow -data */
    Xil_DCacheInvalidateRange((UINTPTR)DATA_BUF_ADDR, total);

    /* Write file */
    res = f_open(&fil, path, FA_CREATE_ALWAYS | FA_WRITE);
    if (res != FR_OK) {
        mb->status = STATUS_ERR_OPEN_W;
        mb->detail_err = (u32)res;
        return;
    }

    u32 offset = 0U;
    while (offset < total) {
        u32 chunk = total - offset;
        if (chunk > 32768U) chunk = 32768U;
        res = f_write(&fil, src + offset, chunk, &xfer);
        if (res != FR_OK || xfer != chunk) {
            f_close(&fil);
            mb->status = STATUS_ERR_WRITE;
            mb->detail_err = (res != FR_OK) ? (u32)res : offset;
            return;
        }
        offset += chunk;
    }
    res = f_close(&fil);
    if (res != FR_OK) {
        mb->status = STATUS_ERR_WRITE;
        mb->detail_err = (u32)res;
        return;
    }

    /* Full byte-for-byte readback verify + CRC32 */
    res = f_open(&fil, path, FA_READ);
    if (res != FR_OK) {
        mb->status = STATUS_ERR_OPEN_R;
        mb->detail_err = (u32)res;
        return;
    }

    if ((u32)f_size(&fil) != total) {
        f_close(&fil);
        mb->status = STATUS_ERR_VERIFY;
        mb->detail_err = (u32)f_size(&fil);
        return;
    }

    u32 crc = 0U;
    offset = 0U;
    while (offset < total) {
        u32 chunk = total - offset;
        if (chunk > sizeof(g_verify_chunk)) chunk = sizeof(g_verify_chunk);
        res = f_read(&fil, g_verify_chunk, chunk, &xfer);
        if (res != FR_OK || xfer != chunk) {
            f_close(&fil);
            mb->status = STATUS_ERR_READ;
            mb->detail_err = (res != FR_OK) ? (u32)res : offset;
            return;
        }
        for (u32 i = 0U; i < chunk; i++) {
            if (g_verify_chunk[i] != src[offset + i]) {
                f_close(&fil);
                mb->status = STATUS_ERR_VERIFY;
                mb->detail_err = offset + i;
                return;
            }
        }
        crc = crc32_update(crc, g_verify_chunk, chunk);
        offset += chunk;
    }
    f_close(&fil);

    mb->result_crc = crc;
    mb->status = STATUS_OK;
    mb->detail_err = 0U;
}

int main(void)
{
    sd_mailbox_t *mb = (sd_mailbox_t *)(UINTPTR)MAILBOX_ADDR;
    u8 led2_state = 1U;

    init_leds();

    memset((void *)mb, 0, sizeof(*mb));
    mb->status = STATUS_OK;
    mb->ready_magic = READY_MAGIC;
    Xil_DCacheFlushRange((UINTPTR)MAILBOX_ADDR, sizeof(*mb));

    xil_printf("[SD_WRITER] Ready at mailbox 0x%08lx\r\n", (unsigned long)MAILBOX_ADDR);

    while (1) {
        Xil_DCacheInvalidateRange((UINTPTR)MAILBOX_ADDR, sizeof(*mb));
        u32 cmd = mb->cmd;
        if (cmd != CMD_IDLE) {
            XGpioPs_WritePin(&g_gpio, PIN_LED2, 0U); /* LED2 ON = busy */
            mb->status = STATUS_BUSY;
            Xil_DCacheFlushRange((UINTPTR)MAILBOX_ADDR, sizeof(*mb));

            switch (cmd) {
                case CMD_MOUNT:
                    handle_mount(mb);
                    break;
                case CMD_MKDIR:
                    handle_mkdir(mb);
                    break;
                case CMD_WRITE_VERIFY:
                    handle_write_verify(mb);
                    break;
                case CMD_UNMOUNT:
                    f_mount(NULL, "0:/", 0);
                    mb->status = STATUS_OK;
                    mb->detail_err = 0U;
                    break;
                default:
                    mb->status = STATUS_ERR_PARAM;
                    mb->detail_err = cmd;
                    break;
            }

            mb->cmd = CMD_IDLE;
            Xil_DCacheFlushRange((UINTPTR)MAILBOX_ADDR, sizeof(*mb));
            led2_state = (u8)!led2_state;
            XGpioPs_WritePin(&g_gpio, PIN_LED2, led2_state);
        }
        usleep(1000);
    }

    return 0;
}
