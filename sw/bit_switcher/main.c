/*
 * bit_switcher: Zynq-7020 SD multi-bitstream hot switcher for ALINX AX7020.
 *
 * Controls & Indicators (PS MIO):
 *   - PS KEY1 (MIO50, active-low): next slot (+1, wrap)
 *   - PS KEY2 (MIO51, active-low): prev slot (-1, wrap)
 *   - PS LED1 (MIO0,  active-low): ternary high digit (0=off, 1=blink, 2=on)
 *   - PS LED2 (MIO13, active-low): ternary low  digit (0=off, 1=blink, 2=on)
 *   - Slot number = LED1 * 3 + LED2, valid slots 1..8 (slot 0 = off/off unused
 *     so any active image always has at least one LED lit or blinking).
 *   - Alternating fast blink indicates SD/PCAP error.
 */

#include <stdint.h>
#include <string.h>
#include "xparameters.h"
#include "xil_types.h"
#include "xil_io.h"
#include "xil_cache.h"
#include "xil_printf.h"
#include "xdevcfg.h"
#include "xgpiops.h"
#include "sleep.h"
#include "ff.h"

/* AX7020 PS MIO pins */
#define PIN_LED1            0U   /* PS_MIO0,  active low */
#define PIN_LED2            13U  /* PS_MIO13, active low */
#define PIN_KEY1            50U  /* PS_MIO50, active low (+1) */
#define PIN_KEY2            51U  /* PS_MIO51, active low (-1) */

/* SLCR registers for PL reconfiguration */
#define SLCR_LOCK_ADDR      0xF8000004U
#define SLCR_UNLOCK_ADDR    0xF8000008U
#define SLCR_FPGA_RST_CTRL  0xF8000240U
#define SLCR_LVL_SHFTR_EN   0xF8000900U
#define SLCR_LOCK_KEY       0x0000767BU
#define SLCR_UNLOCK_KEY     0x0000DF0DU

#define PCAP_LAST_TRANSFER  0x00000001U
#define MAX_BIT_BYTES       (6U * 1024U * 1024U)
#define MAX_SLOTS           8U
#define SLOT_SAVE_FILE      "0:/slot.txt"

typedef struct {
    u8          slot_id;
    const char *path;
    const char *desc;
} bit_slot_t;

static const bit_slot_t kSlots[MAX_SLOTS] = {
    { 1U, "0:/bits/1_tx1v.bit",  "TX 1V RMS" },
    { 2U, "0:/bits/2_tx2v.bit",  "TX 2V RMS" },
    { 3U, "0:/bits/3_tx3v.bit",  "TX 3V RMS" },
    { 4U, "0:/bits/4_txdef.bit", "TX Default (~4.68V RMS)" },
    { 5U, "0:/bits/5_rxber.bit", "RX External + BER SPI" },
    { 6U, "0:/bits/6_self.bit",  "BER SPI Selftest (0 BER)" },
    { 7U, "0:/bits/7_loop.bit",  "Loopback + BER SPI" },
    { 8U, "0:/bits/8_extra.bit", "Extra User Slot" }
};

static FATFS   g_fatfs;
static XGpioPs g_gpio;
static XDcfg   g_dcfg;

static u8  g_raw_buf[MAX_BIT_BYTES] __attribute__((aligned(64)));
static u32 g_dma_buf[MAX_BIT_BYTES / 4U] __attribute__((aligned(64)));
static u8  g_slot_present[MAX_SLOTS];

static inline u32 bswap32(u32 v)
{
    return ((v & 0x000000FFU) << 24) |
           ((v & 0x0000FF00U) << 8)  |
           ((v & 0x00FF0000U) >> 8)  |
           ((v & 0xFF000000U) >> 24);
}

static void set_leds_raw(u8 led1_on, u8 led2_on)
{
    /* Active-low LEDs on AX7020 */
    XGpioPs_WritePin(&g_gpio, PIN_LED1, led1_on ? 0U : 1U);
    XGpioPs_WritePin(&g_gpio, PIN_LED2, led2_on ? 0U : 1U);
}

static void update_leds_for_slot(u8 slot_id, u8 blink_phase)
{
    u8 hi = slot_id / 3U; /* 0=off, 1=blink, 2=on */
    u8 lo = slot_id % 3U;
    u8 l1 = (hi == 2U) ? 1U : ((hi == 1U) ? blink_phase : 0U);
    u8 l2 = (lo == 2U) ? 1U : ((lo == 1U) ? blink_phase : 0U);
    set_leds_raw(l1, l2);
}

static int init_gpio(void)
{
    XGpioPs_Config *cfg = XGpioPs_LookupConfig(XPAR_XGPIOPS_0_DEVICE_ID);
    if (!cfg) return XST_FAILURE;
    if (XGpioPs_CfgInitialize(&g_gpio, cfg, cfg->BaseAddr) != XST_SUCCESS)
        return XST_FAILURE;

    XGpioPs_SetDirectionPin(&g_gpio, PIN_LED1, 1U);
    XGpioPs_SetOutputEnablePin(&g_gpio, PIN_LED1, 1U);
    XGpioPs_SetDirectionPin(&g_gpio, PIN_LED2, 1U);
    XGpioPs_SetOutputEnablePin(&g_gpio, PIN_LED2, 1U);

    XGpioPs_SetDirectionPin(&g_gpio, PIN_KEY1, 0U);
    XGpioPs_SetDirectionPin(&g_gpio, PIN_KEY2, 0U);

    set_leds_raw(0U, 0U);
    return XST_SUCCESS;
}

static int init_pcap(void)
{
    XDcfg_Config *cfg = XDcfg_LookupConfig(XPAR_XDCFG_0_DEVICE_ID);
    if (!cfg) return XST_FAILURE;
    if (XDcfg_CfgInitialize(&g_dcfg, cfg, cfg->BaseAddr) != XST_SUCCESS)
        return XST_FAILURE;
    XDcfg_EnablePCAP(&g_dcfg);
    XDcfg_SetControlRegister(&g_dcfg, XDCFG_CTRL_PCAP_PR_MASK);
    return XST_SUCCESS;
}

static int poll_pcap_intr(u32 mask, u32 timeout_ms)
{
    u32 elapsed = 0U;
    while (elapsed < timeout_ms * 100U) {
        u32 status = XDcfg_IntrGetStatus(&g_dcfg);
        if (status & mask) {
            return XST_SUCCESS;
        }
        usleep(10);
        elapsed++;
    }
    return XST_FAILURE;
}

static int fabric_reset_init(void)
{
    u32 ctrl;
    u32 elapsed;

    /* Unlock SLCR, assert PL resets, enable PS->PL level shifters only */
    Xil_Out32(SLCR_UNLOCK_ADDR, SLCR_UNLOCK_KEY);
    Xil_Out32(SLCR_FPGA_RST_CTRL, 0x0000000FU);
    Xil_Out32(SLCR_LVL_SHFTR_EN, 0x0000000AU);

    XDcfg_IntrClear(&g_dcfg, 0xFFFFFFFFU);

    /* Pulse PROG_B: High -> Low -> wait INIT==0 -> High -> wait INIT==1 */
    ctrl = XDcfg_ReadReg(g_dcfg.Config.BaseAddr, XDCFG_CTRL_OFFSET);
    ctrl |= XDCFG_CTRL_PCAP_MODE_MASK | XDCFG_CTRL_PCAP_PR_MASK;
    XDcfg_WriteReg(g_dcfg.Config.BaseAddr, XDCFG_CTRL_OFFSET,
                   ctrl | XDCFG_CTRL_PCFG_PROG_B_MASK);
    usleep(100);
    XDcfg_WriteReg(g_dcfg.Config.BaseAddr, XDCFG_CTRL_OFFSET,
                   ctrl & ~XDCFG_CTRL_PCFG_PROG_B_MASK);

    for (elapsed = 0U; elapsed < 5000U; elapsed++) {
        if ((XDcfg_GetStatusRegister(&g_dcfg) & XDCFG_STATUS_PCFG_INIT_MASK) == 0U)
            break;
        usleep(10);
    }
    if (elapsed >= 5000U) {
        xil_printf("[ERR] PCFG_INIT did not go low\r\n");
        return XST_FAILURE;
    }

    XDcfg_WriteReg(g_dcfg.Config.BaseAddr, XDCFG_CTRL_OFFSET,
                   ctrl | XDCFG_CTRL_PCFG_PROG_B_MASK);

    for (elapsed = 0U; elapsed < 20000U; elapsed++) {
        if ((XDcfg_GetStatusRegister(&g_dcfg) & XDCFG_STATUS_PCFG_INIT_MASK) != 0U)
            break;
        usleep(10);
    }
    if (elapsed >= 20000U) {
        xil_printf("[ERR] PCFG_INIT did not return high\r\n");
        return XST_FAILURE;
    }

    XDcfg_IntrClear(&g_dcfg, 0xFFFFFFFFU);
    return XST_SUCCESS;
}

/*
 * Parse Vivado .bit (big-endian sync AA 99 55 66) or pre-swapped .bin
 * (little-endian sync 66 55 99 AA), strip header, and prepare 32-bit words
 * in g_dma_buf for Zynq PCAP DMA.
 */
static int prepare_bitstream_words(u32 raw_len, u32 *out_word_count)
{
    u32 scan_limit = (raw_len < 4096U) ? raw_len : 4096U;
    u32 sync_pos = 0xFFFFFFFFU;
    int need_bswap = 1;
    u32 i;

    for (i = 0U; i + 4U <= scan_limit; i++) {
        if (g_raw_buf[i] == 0xAAU && g_raw_buf[i + 1U] == 0x99U &&
            g_raw_buf[i + 2U] == 0x55U && g_raw_buf[i + 3U] == 0x66U) {
            sync_pos = i;
            need_bswap = 1;
            break;
        }
        if (g_raw_buf[i] == 0x66U && g_raw_buf[i + 1U] == 0x55U &&
            g_raw_buf[i + 2U] == 0x99U && g_raw_buf[i + 3U] == 0xAAU) {
            sync_pos = i;
            need_bswap = 0;
            break;
        }
    }

    if (sync_pos == 0xFFFFFFFFU) {
        xil_printf("[ERR] Bitstream sync word not found\r\n");
        return XST_FAILURE;
    }

    /* Step back over 0xFF dummy padding and optional bus-width sequence */
    u32 start = sync_pos;
    if (start >= 8U && need_bswap &&
        g_raw_buf[start - 8U] == 0xFFU && g_raw_buf[start - 1U] == 0xFFU) {
        /* Skip back over 0xFF and bus-width detect (00 00 00 BB 11 22 00 44) */
        u32 probe = start;
        while (probe >= 4U) {
            u8 b0 = g_raw_buf[probe - 4U];
            u8 b1 = g_raw_buf[probe - 3U];
            u8 b2 = g_raw_buf[probe - 2U];
            u8 b3 = g_raw_buf[probe - 1U];
            if ((b0 == 0xFFU && b1 == 0xFFU && b2 == 0xFFU && b3 == 0xFFU) ||
                (b0 == 0x00U && b1 == 0x00U && b2 == 0x00U && b3 == 0xBBU) ||
                (b0 == 0x11U && b1 == 0x22U && b2 == 0x00U && b3 == 0x44U)) {
                probe -= 4U;
            } else {
                break;
            }
        }
        start = probe;
    } else if (!need_bswap) {
        start = 0U;
    }

    u32 payload_bytes = raw_len - start;
    if ((payload_bytes < 1024U) || ((payload_bytes & 3U) != 0U)) {
        xil_printf("[ERR] Invalid bitstream payload length=%lu (start=%lu)\r\n",
                   (unsigned long)payload_bytes, (unsigned long)start);
        return XST_FAILURE;
    }

    u32 words = payload_bytes / 4U;
    for (i = 0U; i < words; i++) {
        u32 off = start + i * 4U;
        u32 w = ((u32)g_raw_buf[off]) |
                ((u32)g_raw_buf[off + 1U] << 8) |
                ((u32)g_raw_buf[off + 2U] << 16) |
                ((u32)g_raw_buf[off + 3U] << 24);
        g_dma_buf[i] = need_bswap ? bswap32(w) : w;
    }

    Xil_DCacheFlushRange((UINTPTR)g_dma_buf, payload_bytes);
    *out_word_count = words;
    return XST_SUCCESS;
}

static int load_bitstream_from_sd(const bit_slot_t *slot)
{
    FIL fil;
    FRESULT res;
    UINT br = 0U;
    u32 file_size;
    u32 word_count = 0U;
    int status;

    /* Both LEDs solid ON while loading */
    set_leds_raw(1U, 1U);

    xil_printf("[SWITCH] Loading slot %u (%s): %s\r\n",
               slot->slot_id, slot->desc, slot->path);

    res = f_open(&fil, slot->path, FA_READ);
    if (res != FR_OK) {
        xil_printf("[ERR] f_open(%s) failed: %d\r\n", slot->path, (int)res);
        return XST_FAILURE;
    }

    file_size = (u32)f_size(&fil);
    if (file_size == 0U || file_size > MAX_BIT_BYTES) {
        xil_printf("[ERR] Bad file size: %lu\r\n", (unsigned long)file_size);
        f_close(&fil);
        return XST_FAILURE;
    }

    res = f_read(&fil, g_raw_buf, file_size, &br);
    f_close(&fil);
    if (res != FR_OK || br != file_size) {
        xil_printf("[ERR] f_read failed: res=%d br=%u\r\n", (int)res, (unsigned)br);
        return XST_FAILURE;
    }

    if (prepare_bitstream_words(file_size, &word_count) != XST_SUCCESS) {
        return XST_FAILURE;
    }

    if (fabric_reset_init() != XST_SUCCESS) {
        return XST_FAILURE;
    }

    status = XDcfg_Transfer(&g_dcfg,
                            (u8 *)((UINTPTR)g_dma_buf | PCAP_LAST_TRANSFER),
                            word_count,
                            (u8 *)(UINTPTR)XDCFG_DMA_INVALID_ADDRESS,
                            0U,
                            XDCFG_NON_SECURE_PCAP_WRITE);
    if (status != XST_SUCCESS) {
        xil_printf("[ERR] XDcfg_Transfer failed: %d\r\n", status);
        return XST_FAILURE;
    }

    if (poll_pcap_intr(XDCFG_IXR_DMA_DONE_MASK, 2000U) != XST_SUCCESS) {
        xil_printf("[ERR] PCAP DMA done timeout (intr=0x%08lx)\r\n",
                   (unsigned long)XDcfg_IntrGetStatus(&g_dcfg));
        return XST_FAILURE;
    }

    if (poll_pcap_intr(XDCFG_IXR_PCFG_DONE_MASK, 2000U) != XST_SUCCESS) {
        xil_printf("[ERR] PCAP FPGA DONE timeout (intr=0x%08lx)\r\n",
                   (unsigned long)XDcfg_IntrGetStatus(&g_dcfg));
        return XST_FAILURE;
    }

    /* Enable all PS-PL level shifters and release PL reset */
    Xil_Out32(SLCR_UNLOCK_ADDR, SLCR_UNLOCK_KEY);
    Xil_Out32(SLCR_LVL_SHFTR_EN, 0x0000000FU);
    Xil_Out32(SLCR_FPGA_RST_CTRL, 0x00000000U);
    Xil_Out32(SLCR_LOCK_ADDR, SLCR_LOCK_KEY);

    xil_printf("[OK] Slot %u (%s) active (%lu words)\r\n",
               slot->slot_id, slot->desc, (unsigned long)word_count);
    return XST_SUCCESS;
}

static u32 scan_available_slots(void)
{
    u32 count = 0U;
    FILINFO fno;
    for (u32 i = 0U; i < MAX_SLOTS; i++) {
        if (f_stat(kSlots[i].path, &fno) == FR_OK && fno.fsize > 0U) {
            g_slot_present[i] = 1U;
            count++;
            xil_printf("  [Slot %u] %s (%lu bytes) - %s\r\n",
                       kSlots[i].slot_id, kSlots[i].path,
                       (unsigned long)fno.fsize, kSlots[i].desc);
        } else {
            g_slot_present[i] = 0U;
        }
    }
    return count;
}

static u8 read_saved_slot(void)
{
    FIL fil;
    UINT br = 0U;
    char ch = 0;
    if (f_open(&fil, SLOT_SAVE_FILE, FA_READ) == FR_OK) {
        if (f_read(&fil, &ch, 1U, &br) == FR_OK && br == 1U) {
            f_close(&fil);
            if (ch >= '1' && ch <= ('0' + (char)MAX_SLOTS)) {
                return (u8)(ch - '0');
            }
            return 0U;
        }
        f_close(&fil);
    }
    return 0U;
}

static void save_current_slot(u8 slot_id)
{
    FIL fil;
    UINT bw = 0U;
    char buf[4];
    buf[0] = (char)('0' + slot_id);
    buf[1] = '\r';
    buf[2] = '\n';
    if (f_open(&fil, SLOT_SAVE_FILE, FA_CREATE_ALWAYS | FA_WRITE) == FR_OK) {
        f_write(&fil, buf, 3U, &bw);
        f_sync(&fil);
        f_close(&fil);
    }
}

static int find_next_slot(int cur_idx, int dir)
{
    for (u32 step = 1U; step <= MAX_SLOTS; step++) {
        int cand = (cur_idx + dir * (int)step) % (int)MAX_SLOTS;
        if (cand < 0) cand += (int)MAX_SLOTS;
        if (g_slot_present[cand]) return cand;
    }
    return cur_idx;
}

static void error_blink_forever(void)
{
    u8 p = 0U;
    while (1) {
        set_leds_raw(p, (u8)!p);
        p = (u8)!p;
        usleep(120000);
    }
}

int main(void)
{
    FRESULT res;
    u32 avail_cnt;
    int cur_idx = -1;
    u8 saved_slot;

    xil_printf("\r\n=== Ez_QPSK Multi-Bitstream Switcher (AX7020) ===\r\n");

    if (init_gpio() != XST_SUCCESS || init_pcap() != XST_SUCCESS) {
        xil_printf("[FATAL] GPIO or PCAP init failed\r\n");
        while (1) {}
    }

    res = f_mount(&g_fatfs, "0:/", 1);
    if (res != FR_OK) {
        xil_printf("[FATAL] f_mount(0:/) failed: %d\r\n", (int)res);
        error_blink_forever();
    }

    xil_printf("[INFO] Scanning 0:/bits/ ...\r\n");
    avail_cnt = scan_available_slots();
    if (avail_cnt == 0U) {
        xil_printf("[FATAL] No .bit files found under 0:/bits/\r\n");
        error_blink_forever();
    }

    saved_slot = read_saved_slot();
    if (saved_slot >= 1U && saved_slot <= MAX_SLOTS && g_slot_present[saved_slot - 1U]) {
        cur_idx = (int)(saved_slot - 1U);
    } else {
        for (u32 i = 0U; i < MAX_SLOTS; i++) {
            if (g_slot_present[i]) {
                cur_idx = (int)i;
                break;
            }
        }
    }

    if (load_bitstream_from_sd(&kSlots[cur_idx]) != XST_SUCCESS) {
        error_blink_forever();
    }
    save_current_slot(kSlots[cur_idx].slot_id);

    /* Main loop: 10 ms tick, 300 ms blink half-period, debounced KEY1(+1) / KEY2(-1) */
    u32 tick_10ms = 0U;
    u8  blink_phase = 1U;
    u8  k1_cnt = 0U, k2_cnt = 0U;
    u8  k1_latched = 0U, k2_latched = 0U;

    while (1) {
        u8 k1_pressed = (XGpioPs_ReadPin(&g_gpio, PIN_KEY1) == 0U) ? 1U : 0U;
        u8 k2_pressed = (XGpioPs_ReadPin(&g_gpio, PIN_KEY2) == 0U) ? 1U : 0U;
        int dir = 0;

        if (k1_pressed) {
            if (k1_cnt < 3U) k1_cnt++;
            if (k1_cnt == 3U && !k1_latched) {
                k1_latched = 1U;
                dir = +1;
            }
        } else {
            k1_cnt = 0U;
            k1_latched = 0U;
        }

        if (k2_pressed) {
            if (k2_cnt < 3U) k2_cnt++;
            if (k2_cnt == 3U && !k2_latched) {
                k2_latched = 1U;
                dir = -1;
            }
        } else {
            k2_cnt = 0U;
            k2_latched = 0U;
        }

        if (dir != 0) {
            int next_idx = find_next_slot(cur_idx, dir);
            if (next_idx != cur_idx || avail_cnt == 1U) {
                if (load_bitstream_from_sd(&kSlots[next_idx]) == XST_SUCCESS) {
                    cur_idx = next_idx;
                    save_current_slot(kSlots[cur_idx].slot_id);
                    blink_phase = 1U;
                    tick_10ms = 0U;
                } else {
                    /* Brief error indication then restore display */
                    for (int e = 0; e < 6; e++) {
                        set_leds_raw((u8)(e & 1), (u8)!(e & 1));
                        usleep(100000);
                    }
                }
            }
        }

        if ((tick_10ms % 30U) == 0U) {
            blink_phase = (u8)!blink_phase;
        }
        update_leds_for_slot(kSlots[cur_idx].slot_id, blink_phase);

        usleep(10000);
        tick_10ms++;
    }

    return 0;
}
