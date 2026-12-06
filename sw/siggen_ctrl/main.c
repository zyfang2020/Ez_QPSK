/*
 * siggen_ctrl: Unified Zynq-7020 PS controller for Ez_QPSK (AX7020).
 *
 * Replaces multi-bitstream PCAP reloading with a single unified PL bitstream
 * controlled via AXI4-Lite registers at 0x43C00000:
 *   - PS KEY1 (MIO50): next preset slot (+1, wrap 1..8)
 *   - PS KEY2 (MIO51): prev preset slot (-1, wrap 1..8)
 *   - PS LED1 (MIO0) / PS LED2 (MIO13): ternary slot indicator (slot = L1*3 + L2)
 *   - Optional SD card 0:/slot.txt persistence (skipped gracefully if no SD card)
 *   - USB-UART (115200 8N1) non-blocking command console for free tuning of:
 *       * Business QPSK mode (32-sym sync + 256-sym PRBS7, tunable gain/Vrms)
 *       * Pure Sine DDS mode (tunable frequency 0.001..45 MHz & amplitude/Vpp/Vrms)
 *       * DC mode (tunable 12-bit code 0..4095 or -11..+11 V)
 *       * TX/RX/BER/Selftest enables
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include "xparameters.h"
#include "xil_types.h"
#include "xil_io.h"
#include "xil_printf.h"
#include "xgpiops.h"
#include "xuartps_hw.h"
#include "sleep.h"
#include "ff.h"

/* AXI4-Lite PL control register bank */
#define PL_CTRL_BASE        0x43C00000U
#define REG_CTRL0_OFF       0x00U
#define REG_AMP_OFF         0x04U
#define REG_FREQ_OFF        0x08U
#define REG_DC_OFF          0x0CU
#define PL_CTRL_MAGIC       0x5150U

/* REG_CTRL0 bit definitions */
#define CTRL0_TX_EN_BIT     (1U << 0)
#define CTRL0_RX_EN_BIT     (1U << 1)
#define CTRL0_TX_MODE_SH    2U
#define CTRL0_BER_EN_BIT    (1U << 4)
#define CTRL0_BER_SELF_BIT  (1U << 5)
#define CTRL0_QPSK_MODE_SH  6U

/* TX signal modes */
#define TX_MODE_PRBS        0U
#define TX_MODE_SINE        1U
#define TX_MODE_DC          2U
#define TX_MODE_IDLE        3U

/* AX7020 PS MIO pins */
#define PIN_LED1            0U   /* PS_MIO0,  active low */
#define PIN_LED2            13U  /* PS_MIO13, active low */
#define PIN_KEY1            50U  /* PS_MIO50, active low (+1) */
#define PIN_KEY2            51U  /* PS_MIO51, active low (-1) */

/* Calibration constants (12-bit DAC full scale = 22.0 Vpp, default QPSK gain 1536 = 4.69 Vrms) */
#define DAC_FS_VPP_MV       22000.0
#define DAC_MID_CODE        2048U
#define SINE_AMP_MAX        2047U
#define QPSK_REF_GAIN_Q8    1536.0
#define QPSK_REF_VRMS_MV    4690.0
#define FCLK_HZ             100000000.0

#define NUM_SLOTS           8U
#define SLOT_SAVE_FILE      "0:/slot.txt"

typedef struct {
    u8   tx_en;
    u8   rx_en;
    u8   tx_mode;       /* 0=PRBS, 1=SINE, 2=DC, 3=IDLE */
    u8   ber_en;
    u8   ber_selftest;
    u8   qpsk_mode_sel; /* 2=32-sync+256-PRBS7 */
    u16  tx_gain_q8;    /* 0..4095 */
    u16  sine_amp;      /* 0..2047 */
    u32  sine_phase_inc;/* 24-bit */
    u16  dc_code;       /* 0..4095 */
} pl_cfg_t;

typedef struct {
    u8          slot_id;
    const char *name;
    pl_cfg_t    cfg;
} slot_preset_t;

/* Default 7.000 MHz phase increment = round(7e6 / 100e6 * 2^24) = 0x11EB85 */
#define PHASE_INC_7MHZ      0x11EB85U

static const slot_preset_t kPresets[NUM_SLOTS] = {
    /* Slot 1: TX 1V RMS (gain ~= 1536 * 1.0 / 4.69 = 328) */
    { 1U, "TX PRBS 1V RMS",
      { 1U, 0U, TX_MODE_PRBS, 0U, 0U, 2U, 328U,  1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 2: TX 2V RMS (gain ~= 655) */
    { 2U, "TX PRBS 2V RMS",
      { 1U, 0U, TX_MODE_PRBS, 0U, 0U, 2U, 655U,  1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 3: TX 3V RMS (gain ~= 983) */
    { 3U, "TX PRBS 3V RMS",
      { 1U, 0U, TX_MODE_PRBS, 0U, 0U, 2U, 983U,  1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 4: TX Default (~4.69V RMS, gain=1536) */
    { 4U, "TX PRBS Default (~4.69V RMS)",
      { 1U, 0U, TX_MODE_PRBS, 0U, 0U, 2U, 1536U, 1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 5: RX External + BER SPI (TX off -> DAC 0V midscale) */
    { 5U, "RX External + BER SPI",
      { 0U, 1U, TX_MODE_PRBS, 1U, 0U, 2U, 1536U, 1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 6: BER SPI Ideal Selftest (0 BER, TX off -> DAC 0V) */
    { 6U, "BER SPI Selftest (0 BER)",
      { 0U, 0U, TX_MODE_PRBS, 1U, 1U, 2U, 1536U, 1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 7: Loopback + BER SPI */
    { 7U, "Loopback PRBS + BER SPI",
      { 1U, 1U, TX_MODE_PRBS, 1U, 0U, 2U, 1536U, 1247U, PHASE_INC_7MHZ, DAC_MID_CODE } },
    /* Slot 8: Pure 7.000 MHz Sine CW (~13.4 Vpp / 4.74 Vrms, RX enabled for ILA) */
    { 8U, "Sine CW 7.0 MHz (~13.4 Vpp)",
      { 1U, 1U, TX_MODE_SINE, 0U, 0U, 2U, 1536U, 1247U, PHASE_INC_7MHZ, DAC_MID_CODE } }
};

static XGpioPs  g_gpio;
static FATFS    g_fatfs;
static u8       g_sd_ready = 0U;
static pl_cfg_t g_cfg;
static u8       g_cur_slot = 1U;
static u8       g_custom_override = 0U;

static void set_leds_raw(u8 led1_on, u8 led2_on)
{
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

static void apply_pl_cfg(const pl_cfg_t *c)
{
    u32 reg0 = ((c->tx_en ? 1U : 0U) << 0) |
               ((c->rx_en ? 1U : 0U) << 1) |
               (((u32)(c->tx_mode & 3U)) << CTRL0_TX_MODE_SH) |
               ((c->ber_en ? 1U : 0U) << 4) |
               ((c->ber_selftest ? 1U : 0U) << 5) |
               (((u32)(c->qpsk_mode_sel & 3U)) << CTRL0_QPSK_MODE_SH);
    u32 reg1 = ((u32)(c->sine_amp & 0x0FFFU) << 16) |
               ((u32)(c->tx_gain_q8 & 0xFFFFU));
    u32 reg2 = (c->sine_phase_inc & 0x00FFFFFFU);
    u32 reg3 = (c->dc_code & 0x0FFFU);

    Xil_Out32(PL_CTRL_BASE + REG_AMP_OFF,   reg1);
    Xil_Out32(PL_CTRL_BASE + REG_FREQ_OFF,  reg2);
    Xil_Out32(PL_CTRL_BASE + REG_DC_OFF,    reg3);
    Xil_Out32(PL_CTRL_BASE + REG_CTRL0_OFF, reg0);
}

static const char *mode_name(u8 mode)
{
    switch (mode & 3U) {
        case TX_MODE_PRBS: return "PRBS (QPSK)";
        case TX_MODE_SINE: return "SINE (CW)";
        case TX_MODE_DC:   return "DC";
        default:           return "IDLE (0V)";
    }
}

static void print_fixed3(int32_t milli_val)
{
    if (milli_val < 0) {
        xil_printf("-");
        milli_val = -milli_val;
    }
    xil_printf("%d.%03d", (int)(milli_val / 1000), (int)(milli_val % 1000));
}

static void print_status(void)
{
    u32 r0 = Xil_In32(PL_CTRL_BASE + REG_CTRL0_OFF);
    u32 r1 = Xil_In32(PL_CTRL_BASE + REG_AMP_OFF);
    u32 r2 = Xil_In32(PL_CTRL_BASE + REG_FREQ_OFF);
    u32 r3 = Xil_In32(PL_CTRL_BASE + REG_DC_OFF);

    int32_t qpsk_vrms_mv = (int32_t)((double)g_cfg.tx_gain_q8 * QPSK_REF_VRMS_MV / QPSK_REF_GAIN_Q8 + 0.5);
    int32_t sine_vpp_mv  = (int32_t)((double)g_cfg.sine_amp * 2.0 * DAC_FS_VPP_MV / 4095.0 + 0.5);
    int32_t sine_vrms_mv = (int32_t)((double)sine_vpp_mv / 2.82842712 + 0.5);
    int32_t freq_khz     = (int32_t)((double)g_cfg.sine_phase_inc * FCLK_HZ / 16777216.0 / 1000.0 + 0.5);
    int32_t dc_mv        = (int32_t)(((double)((int32_t)g_cfg.dc_code - 2048) * (DAC_FS_VPP_MV / 2.0) / 2047.5));

    xil_printf("\r\n--- Current Configuration ---\r\n");
    xil_printf("  Slot     : %u (%s)%s\r\n",
               (unsigned)g_cur_slot,
               kPresets[g_cur_slot - 1U].name,
               g_custom_override ? " [UART modified]" : "");
    xil_printf("  Mode     : %s | tx=%u rx=%u ber=%u selftest=%u\r\n",
               mode_name(g_cfg.tx_mode),
               (unsigned)g_cfg.tx_en, (unsigned)g_cfg.rx_en,
               (unsigned)g_cfg.ber_en, (unsigned)g_cfg.ber_selftest);
    xil_printf("  PRBS Gain: %u (~", (unsigned)g_cfg.tx_gain_q8);
    print_fixed3(qpsk_vrms_mv);
    xil_printf(" Vrms @ 22Vpp FS)\r\n");
    xil_printf("  Sine DDS : freq=");
    print_fixed3(freq_khz);
    xil_printf(" MHz (word=0x%06lx) | amp=%u (~",
               (unsigned long)g_cfg.sine_phase_inc, (unsigned)g_cfg.sine_amp);
    print_fixed3(sine_vpp_mv);
    xil_printf(" Vpp / ");
    print_fixed3(sine_vrms_mv);
    xil_printf(" Vrms)\r\n");
    xil_printf("  DC Level : code=%u/4095 (~", (unsigned)g_cfg.dc_code);
    print_fixed3(dc_mv);
    xil_printf(" V)\r\n");
    xil_printf("  PL Regs  : R0=0x%08lx R1=0x%08lx R2=0x%08lx R3=0x%08lx\r\n",
               (unsigned long)r0, (unsigned long)r1, (unsigned long)r2, (unsigned long)r3);
}

static void print_help(void)
{
    xil_printf("\r\n=== Ez_QPSK SigGen & Loopback UART Console (115200 8N1) ===\r\n");
    xil_printf("  slot <1..8>        : Load preset slot (same as KEY1/KEY2)\r\n");
    xil_printf("  mode prbs|sine|dc|off : Switch TX signal mode\r\n");
    xil_printf("  freq <MHz>         : Set sine frequency, e.g. 'freq 7.0' or 'freq 1.5'\r\n");
    xil_printf("  amp <0..2047>      : Set sine peak amplitude code (2047 = 22 Vpp)\r\n");
    xil_printf("  vpp <0..22>        : Set sine Vpp (22 Vpp FS) and switch to SINE\r\n");
    xil_printf("  vrms <val>         : Set Vrms (for current PRBS or SINE mode)\r\n");
    xil_printf("  gain <0..4095>     : Set QPSK business TX_GAIN_Q8 (1536 ~= 4.69 Vrms)\r\n");
    xil_printf("  dc <0..4095>       : Set DC 12-bit code (2048 = 0 V) and switch to DC\r\n");
    xil_printf("  dcv <-11..11>      : Set DC voltage (V) and switch to DC\r\n");
    xil_printf("  tx <0|1> | rx <0|1> | ber <0|1> | self <0|1>\r\n");
    xil_printf("  show | stat | help\r\n");
    xil_printf("Presets (KEY1:+1 / KEY2:-1):\r\n");
    for (u32 i = 0U; i < NUM_SLOTS; i++) {
        xil_printf("  [%u] %s\r\n", (unsigned)kPresets[i].slot_id, kPresets[i].name);
    }
}

static void save_slot_sd(u8 slot_id)
{
    if (!g_sd_ready) return;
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

static u8 read_slot_sd(void)
{
    if (!g_sd_ready) return 0U;
    FIL fil;
    UINT br = 0U;
    char ch = 0;
    if (f_open(&fil, SLOT_SAVE_FILE, FA_READ) == FR_OK) {
        if (f_read(&fil, &ch, 1U, &br) == FR_OK && br == 1U) {
            f_close(&fil);
            if (ch >= '1' && ch <= ('0' + (char)NUM_SLOTS)) {
                return (u8)(ch - '0');
            }
            return 0U;
        }
        f_close(&fil);
    }
    return 0U;
}

static void load_preset_slot(u8 slot_id)
{
    if (slot_id < 1U || slot_id > NUM_SLOTS) return;
    g_cur_slot = slot_id;
    g_cfg = kPresets[slot_id - 1U].cfg;
    g_custom_override = 0U;
    apply_pl_cfg(&g_cfg);
    save_slot_sd(slot_id);
    xil_printf("[SLOT %u] %s\r\n", (unsigned)slot_id, kPresets[slot_id - 1U].name);
}

static void str_tolower(char *s)
{
    while (*s) {
        *s = (char)tolower((unsigned char)*s);
        s++;
    }
}

static void handle_uart_line(char *line)
{
    char *tok1 = NULL;
    char *tok2 = NULL;

    /* Trim leading whitespace */
    while (*line && isspace((unsigned char)*line)) line++;
    if (*line == '\0') return;

    tok1 = line;
    while (*line && !isspace((unsigned char)*line)) line++;
    if (*line) {
        *line++ = '\0';
        while (*line && isspace((unsigned char)*line)) line++;
        if (*line) {
            tok2 = line;
            /* Trim trailing whitespace from tok2 */
            char *end = tok2 + strlen(tok2);
            while (end > tok2 && isspace((unsigned char)end[-1])) {
                *--end = '\0';
            }
        }
    }

    str_tolower(tok1);
    if (tok2) str_tolower(tok2);

    if (strcmp(tok1, "help") == 0 || strcmp(tok1, "?") == 0) {
        print_help();
        return;
    }
    if (strcmp(tok1, "show") == 0 || strcmp(tok1, "stat") == 0) {
        print_status();
        return;
    }

    if (!tok2) {
        xil_printf("[ERR] Missing argument for '%s'. Type 'help'.\r\n", tok1);
        return;
    }

    if (strcmp(tok1, "slot") == 0) {
        int s = atoi(tok2);
        if (s < 1 || s > (int)NUM_SLOTS) {
            xil_printf("[ERR] slot must be 1..%u\r\n", (unsigned)NUM_SLOTS);
            return;
        }
        load_preset_slot((u8)s);
        print_status();
        return;
    }

    if (strcmp(tok1, "mode") == 0) {
        if (strcmp(tok2, "prbs") == 0 || strcmp(tok2, "qpsk") == 0) {
            g_cfg.tx_mode = TX_MODE_PRBS;
            g_cfg.tx_en = 1U;
        } else if (strcmp(tok2, "sine") == 0 || strcmp(tok2, "cw") == 0) {
            g_cfg.tx_mode = TX_MODE_SINE;
            g_cfg.tx_en = 1U;
        } else if (strcmp(tok2, "dc") == 0) {
            g_cfg.tx_mode = TX_MODE_DC;
            g_cfg.tx_en = 1U;
        } else if (strcmp(tok2, "off") == 0 || strcmp(tok2, "idle") == 0) {
            g_cfg.tx_en = 0U;
        } else {
            xil_printf("[ERR] Unknown mode '%s' (use prbs|sine|dc|off)\r\n", tok2);
            return;
        }
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "freq") == 0) {
        double mhz = strtod(tok2, NULL);
        if (mhz < 0.0001 || mhz > 45.0) {
            xil_printf("[ERR] freq must be 0.0001..45.0 MHz\r\n");
            return;
        }
        u32 word = (u32)(mhz * 1e6 / FCLK_HZ * 16777216.0 + 0.5);
        g_cfg.sine_phase_inc = word & 0x00FFFFFFU;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "amp") == 0) {
        int a = atoi(tok2);
        if (a < 0) a = 0;
        if (a > (int)SINE_AMP_MAX) a = (int)SINE_AMP_MAX;
        g_cfg.sine_amp = (u16)a;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "vpp") == 0) {
        double vpp = strtod(tok2, NULL);
        if (vpp < 0.0) vpp = 0.0;
        if (vpp > 22.0) vpp = 22.0;
        int a = (int)(vpp / 22.0 * 2047.5 + 0.5);
        if (a > (int)SINE_AMP_MAX) a = (int)SINE_AMP_MAX;
        g_cfg.sine_amp = (u16)a;
        g_cfg.tx_mode = TX_MODE_SINE;
        g_cfg.tx_en = 1U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "vrms") == 0) {
        double vrms = strtod(tok2, NULL);
        if (vrms < 0.0) vrms = 0.0;
        if (g_cfg.tx_mode == TX_MODE_SINE) {
            double vpp = vrms * 2.82842712;
            if (vpp > 22.0) vpp = 22.0;
            int a = (int)(vpp / 22.0 * 2047.5 + 0.5);
            if (a > (int)SINE_AMP_MAX) a = (int)SINE_AMP_MAX;
            g_cfg.sine_amp = (u16)a;
        } else {
            int g = (int)(vrms * 1000.0 / QPSK_REF_VRMS_MV * QPSK_REF_GAIN_Q8 + 0.5);
            if (g < 0) g = 0;
            if (g > 4095) g = 4095;
            g_cfg.tx_gain_q8 = (u16)g;
        }
        g_cfg.tx_en = 1U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "gain") == 0) {
        int g = atoi(tok2);
        if (g < 0) g = 0;
        if (g > 4095) g = 4095;
        g_cfg.tx_gain_q8 = (u16)g;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "dc") == 0) {
        int code = atoi(tok2);
        if (code < 0) code = 0;
        if (code > 4095) code = 4095;
        g_cfg.dc_code = (u16)code;
        g_cfg.tx_mode = TX_MODE_DC;
        g_cfg.tx_en = 1U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "dcv") == 0) {
        double v = strtod(tok2, NULL);
        if (v < -11.0) v = -11.0;
        if (v > 11.0)  v = 11.0;
        int code = (int)(2048.0 + v / 11.0 * 2047.5 + 0.5);
        if (code < 0) code = 0;
        if (code > 4095) code = 4095;
        g_cfg.dc_code = (u16)code;
        g_cfg.tx_mode = TX_MODE_DC;
        g_cfg.tx_en = 1U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    if (strcmp(tok1, "tx") == 0) {
        g_cfg.tx_en = (atoi(tok2) != 0) ? 1U : 0U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }
    if (strcmp(tok1, "rx") == 0) {
        g_cfg.rx_en = (atoi(tok2) != 0) ? 1U : 0U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }
    if (strcmp(tok1, "ber") == 0) {
        g_cfg.ber_en = (atoi(tok2) != 0) ? 1U : 0U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }
    if (strcmp(tok1, "self") == 0) {
        g_cfg.ber_selftest = (atoi(tok2) != 0) ? 1U : 0U;
        if (g_cfg.ber_selftest) g_cfg.ber_en = 1U;
        g_custom_override = 1U;
        apply_pl_cfg(&g_cfg);
        print_status();
        return;
    }

    xil_printf("[ERR] Unknown command '%s'. Type 'help'.\r\n", tok1);
}

int main(void)
{
    xil_printf("\r\n==================================================\r\n");
    xil_printf("  Ez_QPSK Unified SigGen & Key Controller (AX7020)\r\n");
    xil_printf("==================================================\r\n");

    if (init_gpio() != XST_SUCCESS) {
        xil_printf("[FATAL] GPIO init failed\r\n");
        while (1) {}
    }

    /* Check PL AXI-Lite control bank accessibility */
    u32 r3 = Xil_In32(PL_CTRL_BASE + REG_DC_OFF);
    if ((r3 >> 16) != PL_CTRL_MAGIC) {
        xil_printf("[WARN] PL_CTRL magic mismatch: got 0x%04lx (expected 0x%04x). Is PL programmed?\r\n",
                   (unsigned long)(r3 >> 16), (unsigned)PL_CTRL_MAGIC);
    } else {
        xil_printf("[OK] PL_CTRL AXI-Lite online @ 0x%08lx (magic=0x%04lx)\r\n",
                   (unsigned long)PL_CTRL_BASE, (unsigned long)(r3 >> 16));
    }

    /* Try mounting SD card optionally for slot persistence */
    if (f_mount(&g_fatfs, "0:/", 1) == FR_OK) {
        g_sd_ready = 1U;
        xil_printf("[INFO] SD card mounted (0:/slot.txt persistence enabled)\r\n");
    } else {
        g_sd_ready = 0U;
        xil_printf("[INFO] No SD card mounted (RAM-only preset mode)\r\n");
    }

    u8 saved = read_slot_sd();
    if (saved >= 1U && saved <= NUM_SLOTS) {
        load_preset_slot(saved);
    } else {
        load_preset_slot(1U);
    }

    print_help();
    print_status();
    xil_printf("siggen> ");

    char line_buf[96];
    u32  line_len = 0U;
    u32  tick_10ms = 0U;
    u8   blink_phase = 1U;
    u8   k1_cnt = 0U, k2_cnt = 0U;
    u8   k1_latched = 0U, k2_latched = 0U;

    while (1) {
        /* 1. Non-blocking UART receive polling */
        while (XUartPs_IsReceiveData(STDIN_BASEADDRESS)) {
            char ch = (char)XUartPs_ReadReg(STDIN_BASEADDRESS, XUARTPS_FIFO_OFFSET);
            if (ch == '\r' || ch == '\n') {
                xil_printf("\r\n");
                line_buf[line_len] = '\0';
                if (line_len > 0U) {
                    handle_uart_line(line_buf);
                    line_len = 0U;
                }
                xil_printf("siggen> ");
            } else if (ch == '\b' || ch == 0x7F) {
                if (line_len > 0U) {
                    line_len--;
                    xil_printf("\b \b");
                }
            } else if (ch >= 0x20 && ch < 0x7F) {
                if (line_len + 1U < sizeof(line_buf)) {
                    line_buf[line_len++] = ch;
                    xil_printf("%c", ch);
                }
            }
        }

        /* 2. Debounced PS KEY1 (+1) / KEY2 (-1) polling */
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
            int next_slot = (int)g_cur_slot + dir;
            if (next_slot > (int)NUM_SLOTS) next_slot = 1;
            if (next_slot < 1) next_slot = (int)NUM_SLOTS;
            xil_printf("\r\n");
            load_preset_slot((u8)next_slot);
            print_status();
            xil_printf("siggen> ");
            blink_phase = 1U;
            tick_10ms = 0U;
        }

        /* 3. LED ternary indicator (300 ms blink half-period) */
        if ((tick_10ms % 30U) == 0U) {
            blink_phase = (u8)!blink_phase;
        }
        update_leds_for_slot(g_cur_slot, blink_phase);

        usleep(10000);
        tick_10ms++;
    }

    return 0;
}
