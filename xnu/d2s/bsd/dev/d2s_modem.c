/*
 * Samsung Galaxy Note 10+ (d2s / SM-N975F, Exynos 9825) S5000AP integrated
 * cellular modem driver (Phase 2: UFS TOC/load, PMU, TZ sec_check, IPC boot).
 *
 * Completely inert during kernel boot: no MMIO/SMC accesses happen unless
 * triggered explicitly via kern.d2s_modem_* sysctls.
 */
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/sysctl.h>
#include <sys/errno.h>
#include <sys/malloc.h>
#include <kern/locks.h>
#include <kern/clock.h>
#include <kern/kalloc.h>
#include <machine/machine_routines.h>
#include <vm/pmap.h>
#include <libkern/libkern.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern vm_offset_t ml_io_map_unmappable(vm_offset_t phys_addr, vm_size_t size,
    unsigned int flags);
extern void ml_io_unmap(vm_offset_t addr, vm_size_t sz);

extern uint64_t sweet_ufs_radio_size(void);
extern int sweet_ufs_read_radio(uint64_t byte_off, void *dst, size_t len);
extern int d2s_read_file_buf(const char *path, void *buf, size_t cap, size_t *out_len);

#ifndef VM_WIMG_WCOMB
#define VM_WIMG_WCOMB           0x6u
#endif

/* Exynos 9825 S5000AP hardware blocks */
#define PMU_BASE                0x15860000ULL
#define PMU_SIZE                0x4000u
#define PMU_CP_CONFIGURATION    0x3000u
#define PMU_CP_STATUS           0x3004u
#define PMU_CP_STATUS_BIT       0x1u
#define PMU_CP_OUT              0x3020u
#define PMU_CP_IN               0x3024u
#define PMU_CP_IN_RESET_BIT     0x10u

#define AP2CP_CFG_BASE          0x15020000ULL
#define AP2CP_CFG_SIZE          0x1000u

#define MBOX_CP_BASE            0x15920000ULL
#define MBOX_CP_SIZE            0x1000u
#define MBOX_MCUCTLR            0x00u
#define MBOX_INTGR0             0x08u
#define MBOX_INTCR0             0x0cu
#define MBOX_INTMR0             0x10u
#define MBOX_INTSR0             0x14u
#define MBOX_INTMSR0            0x18u
#define MBOX_INTGR1             0x1cu
#define MBOX_INTCR1             0x20u
#define MBOX_INTMR1             0x24u
#define MBOX_INTSR1             0x28u
#define MBOX_INTMSR1            0x2cu
#define MBOX_ISSR0              0x80u
#define MBOX_ISSR1              0x84u
#define MBOX_ISSR2              0x88u
#define MBOX_ISSR3              0x8cu

#define MASK_CMD_VALID          0x40u
#define MASK_INT_VALID          0x80u
#define CMD_INIT_START          0x01u
#define CMD_INIT_END            0x02u
#define CMD_PHONE_START         0x08u
#define CMD_PIF_INIT_DONE       0x0du

/* DTB mif_pdata interrupt / shared-register numbers on Exynos 9825 */
#define MBOX_INT_AP2CP_MSG      0u
#define MBOX_INT_AP2CP_WAKEUP   1u
#define MBOX_INT_AP2CP_STATUS   2u
#define MBOX_INT_AP2CP_ACTIVE   3u
#define MBOX_IRQ_CP2AP_MSG      0u

#define SHMEM_BASE              0xf0000000ULL
#define SHMEM_SIZE              0x0b900000u
#define SHMEM_CP_SIZE           0x07800000u
#define SHMEM_VSS_OFF           0x07800000u
#define SHMEM_VSS_SIZE          0x00800000u
#define SHMEM_IPC_OFF           0x0b200000u
#define SHMEM_IPC_PA            (SHMEM_BASE + SHMEM_IPC_OFF)
#define SHMEM_CP_LOG_BASE       0x40000000u

#define SMC_ID_MODEM            0x82000700ULL
#define SMC_READ_CTRL           3u
#define SMC_WRITE_CTRL          4u
#define SMC_CP_CTRL_S           0u
#define SMC_CP_CTRL_NS          1u
#define SMC_SEC_CONTINUE        0x8ULL
#define CP_CHECK_SIGN_NOT_FIN   0x100ULL

#define SMC_ID_CLK              0x82001011ULL
#define SSS_CLK_ENABLE          0ULL
#define SSS_CLK_DISABLE         1ULL

#define MAX_TOC_ENTRIES         16u
#define LOAD_CHUNK_SIZE         0x40000u        /* 256 KiB per transient mapping */
#define MODEM_LOG_CAP           4096u

struct cp_toc_element {
	char name[12];
	uint32_t b_offset;
	uint32_t m_offset;
	uint32_t size;
	uint32_t crc;
	uint32_t toc_count;
} __attribute__((packed));

static LCK_GRP_DECLARE(modem_lck_grp, "d2s_modem");
static LCK_MTX_DECLARE(modem_lock, &modem_lck_grp);

static vm_offset_t pmu_va;
static vm_offset_t mbox_va;
static vm_offset_t ap2cp_cfg_va;

static struct cp_toc_element toc_entries[MAX_TOC_ENTRIES];
static uint32_t toc_num;
static bool toc_valid;
static bool use_cp_memory_map;
static bool images_loaded;
static bool sec_locked;
static uint32_t cached_boot_size;
static uint32_t cached_main_size;
static uint32_t cached_nv_rel = 0x05600000u;
static uint32_t cached_nv_size = 0x00100000u;
static char last_cmd[32] = "idle";

static char modem_log[MODEM_LOG_CAP];
static size_t modem_log_len;

static void
modem_log_clear(void)
{
	modem_log_len = 0;
	modem_log[0] = '\0';
}

__printflike(1, 2)
static void
modem_logf(const char *fmt, ...)
{
	char line[256];
	va_list ap;

	va_start(ap, fmt);
	int n = vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	if (n <= 0) {
		return;
	}
	size_t len = (size_t)MIN(n, (int)(sizeof(line) - 1));
	if (modem_log_len + len + 2 > MODEM_LOG_CAP) {
		/* Keep recent tail by dropping oldest half. */
		size_t drop = modem_log_len / 2;
		char *nl = memchr(modem_log + drop, '\n', modem_log_len - drop);
		if (nl != NULL) {
			drop = (size_t)((nl - modem_log) + 1);
		}
		if (drop > 0 && drop < modem_log_len) {
			memmove(modem_log, modem_log + drop, modem_log_len - drop);
			modem_log_len -= drop;
		} else {
			modem_log_len = 0;
		}
	}
	if (modem_log_len + len + 1 < MODEM_LOG_CAP) {
		memcpy(modem_log + modem_log_len, line, len);
		modem_log_len += len;
		if (line[len - 1] != '\n') {
			modem_log[modem_log_len++] = '\n';
		}
		modem_log[modem_log_len] = '\0';
	}
	printf("d2s_modem: %s%s", line, (line[len - 1] == '\n') ? "" : "\n");
}

static inline uint32_t
mmio_rd32(vm_offset_t base, uint32_t off)
{
	return *(volatile uint32_t *)(base + off);
}

static inline void
mmio_wr32(vm_offset_t base, uint32_t off, uint32_t val)
{
	*(volatile uint32_t *)(base + off) = val;
	__builtin_arm_dsb(0xf);
}

static uint64_t
modem_smc(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
    uint64_t *out1, uint64_t *out2, uint64_t *out3)
{
	register uint64_t x0 __asm__("x0") = a0;
	register uint64_t x1 __asm__("x1") = a1;
	register uint64_t x2 __asm__("x2") = a2;
	register uint64_t x3 __asm__("x3") = a3;

	__asm__ volatile("smc #0"
	    : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3)
	    :
	    : "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11",
	      "x12", "x13", "x14", "x15", "x16", "x17", "memory");
	if (out1) {
		*out1 = x1;
	}
	if (out2) {
		*out2 = x2;
	}
	if (out3) {
		*out3 = x3;
	}
	return x0;
}

static uint32_t
modem_smc_read_ctrl(uint64_t reg, uint64_t *lo_out, uint64_t *hi_out)
{
	uint64_t lo = modem_smc(SMC_ID_MODEM, SMC_READ_CTRL, 0ULL, reg, NULL, NULL, NULL);
	uint64_t hi = modem_smc(SMC_ID_MODEM, SMC_READ_CTRL, 1ULL, reg, NULL, NULL, NULL);
	if (lo_out) {
		*lo_out = lo;
	}
	if (hi_out) {
		*hi_out = hi;
	}
	if ((lo & 0xffffULL) || (hi & 0xffffULL)) {
		return 0xffffffffu;
	}
	return (uint32_t)(((hi >> 16) << 16) | ((lo >> 16) & 0xffffu));
}

static uint64_t
modem_smc_write_ctrl(uint64_t reg, uint32_t val)
{
	return modem_smc(SMC_ID_MODEM, SMC_WRITE_CTRL, (uint64_t)val, reg, NULL, NULL, NULL);
}

static int
ensure_pmu_mbox_mapped(void)
{
	if (!pmu_va) {
		pmu_va = ml_io_map(PMU_BASE, PMU_SIZE);
		if (!pmu_va) {
			return ENOMEM;
		}
	}
	if (!mbox_va) {
		mbox_va = ml_io_map(MBOX_CP_BASE, MBOX_CP_SIZE);
		if (!mbox_va) {
			return ENOMEM;
		}
	}
	return 0;
}

static bool
is_allowed_toc_image(const char *name)
{
	return strcmp(name, "TOC") == 0 ||
	       strcmp(name, "BOOT") == 0 ||
	       strcmp(name, "MAIN") == 0 ||
	       strcmp(name, "VSS") == 0;
}

static int
cmd_toc(void)
{
	uint64_t radio_sz = sweet_ufs_radio_size();
	if (radio_sz < sizeof(struct cp_toc_element)) {
		modem_logf("toc: radio partition unavailable (sz=%llu)",
		    (unsigned long long)radio_sz);
		return ENXIO;
	}

	uint8_t *buf = (uint8_t *)kalloc_data(1024, Z_WAITOK);
	if (!buf) {
		return ENOMEM;
	}
	int err = sweet_ufs_read_radio(0, buf, 1024);
	if (err) {
		modem_logf("toc: read error=%d", err);
		kfree_data(buf, 1024);
		return err;
	}

	const struct cp_toc_element *elems = (const struct cp_toc_element *)buf;
	uint32_t cnt = elems[0].toc_count;
	if (cnt == 0 || cnt > MAX_TOC_ENTRIES) {
		modem_logf("toc: invalid toc_count=%u", cnt);
		kfree_data(buf, 1024);
		return EINVAL;
	}

	toc_valid = false;
	toc_num = 0;
	cached_boot_size = 0;
	cached_main_size = 0;
	cached_nv_rel = 0x05600000u;
	cached_nv_size = 0x00100000u;
	use_cp_memory_map = false;

	uint32_t boot_b_off = 0;
	uint32_t boot_sz = 0;
	for (uint32_t i = 0; i < cnt; i++) {
		struct cp_toc_element e = elems[i];
		e.name[sizeof(e.name) - 1] = '\0';
		uint64_t end_off = (uint64_t)e.b_offset + (uint64_t)e.size;
		bool allow = is_allowed_toc_image(e.name);
		uint32_t rel = (e.m_offset >= SHMEM_CP_LOG_BASE) ?
		    (e.m_offset - SHMEM_CP_LOG_BASE) : e.m_offset;
		modem_logf("toc[%u]: name=%s b_off=0x%08x m_off=0x%08x rel=0x%08x sz=0x%08x crc=0x%08x%s",
		    i, e.name, e.b_offset, e.m_offset, rel, e.size, e.crc,
		    allow ? " [ALLOW]" : " [SKIP]");
		if (end_off > radio_sz) {
			modem_logf("toc[%u]: out of bounds (radio_sz=0x%llx)",
			    i, (unsigned long long)radio_sz);
			kfree_data(buf, 1024);
			return EINVAL;
		}
		if (strcmp(e.name, "NV") == 0 && e.size > 0 && e.size <= 0x00200000u) {
			cached_nv_rel = rel;
			cached_nv_size = e.size;
		}
		if (allow) {
			toc_entries[toc_num++] = e;
			if (strcmp(e.name, "BOOT") == 0) {
				cached_boot_size = e.size;
				boot_b_off = e.b_offset;
				boot_sz = e.size;
			} else if (strcmp(e.name, "MAIN") == 0) {
				cached_main_size = e.size;
			}
		}
	}
	kfree_data(buf, 1024);

	if (boot_sz >= 0xe0) {
		uint8_t map_hdr[64];
		bzero(map_hdr, sizeof(map_hdr));
		if (sweet_ufs_read_radio((uint64_t)boot_b_off + 0xa0u, map_hdr, sizeof(map_hdr)) == 0) {
			/* cp_reserved_map_table at BOOT+0xa0 starts with 4-byte BE version/magic and "MEM" @ +0x30 or nearby */
			bool has_mem = false;
			for (size_t k = 0; k + 3 <= sizeof(map_hdr); k++) {
				if (map_hdr[k] == 'M' && map_hdr[k + 1] == 'E' && map_hdr[k + 2] == 'M') {
					has_mem = true;
					break;
				}
			}
			use_cp_memory_map = has_mem;
			modem_logf("toc: BOOT+0xa0 %02x%02x%02x%02x .. @+30=%02x%02x%02x%02x use_cp_map=%d",
			    map_hdr[0], map_hdr[1], map_hdr[2], map_hdr[3],
			    map_hdr[0x30], map_hdr[0x31], map_hdr[0x32], map_hdr[0x33],
			    use_cp_memory_map ? 1 : 0);
		}
	}

	toc_valid = (toc_num > 0 && cached_boot_size > 0 && cached_main_size > 0);
	modem_logf("toc: parsed=%d allowed=%u radio_mb=%llu",
	    toc_valid ? 1 : 0, toc_num,
	    (unsigned long long)(radio_sz >> 20));
	return toc_valid ? 0 : EINVAL;
}

static int
write_shmem_bytes(uint32_t rel_off, const uint8_t *mem_src, uint32_t radio_off, uint32_t total_sz)
{
	uint8_t *tmp = NULL;
	if (!mem_src) {
		tmp = (uint8_t *)kalloc_data(LOAD_CHUNK_SIZE, Z_WAITOK);
		if (!tmp) {
			return ENOMEM;
		}
	}

	int err = 0;
	uint32_t done = 0;
	while (done < total_sz) {
		uint32_t cur_rel = rel_off + done;
		uint32_t page_off = cur_rel & PAGE_MASK;
		uint32_t chunk = MIN(LOAD_CHUNK_SIZE - page_off, total_sz - done);
		uint64_t map_pa = (SHMEM_BASE + cur_rel) & ~((uint64_t)PAGE_MASK);
		vm_size_t map_sz = (vm_size_t)round_page(page_off + chunk);

		const void *src_ptr = mem_src ? (mem_src + done) : tmp;
		if (!mem_src) {
			err = sweet_ufs_read_radio((uint64_t)radio_off + done, tmp, chunk);
			if (err) {
				modem_logf("load: ufs read fail off=0x%x err=%d", radio_off + done, err);
				break;
			}
		}

		vm_offset_t va = ml_io_map_unmappable(map_pa, map_sz, VM_WIMG_WCOMB);
		if (!va) {
			modem_logf("load: io_map fail pa=0x%llx sz=0x%lx",
			    (unsigned long long)map_pa, (unsigned long)map_sz);
			err = ENOMEM;
			break;
		}
		memcpy((void *)(va + page_off), src_ptr, chunk);
		__builtin_arm_dsb(0xf);
		ml_io_unmap(va, map_sz);
		done += chunk;
	}

	if (tmp) {
		kfree_data(tmp, LOAD_CHUNK_SIZE);
	}
	return err;
}

static int
cmd_load_nv(void)
{
	if (sec_locked) {
		modem_logf("load_nv: refused because sec_locked=1 (run stop first)");
		return EBUSY;
	}
	if (cached_nv_size == 0 || cached_nv_size > 0x00200000u ||
	    (uint64_t)cached_nv_rel + cached_nv_size > SHMEM_CP_SIZE) {
		modem_logf("load_nv: invalid bounds rel=0x%x sz=0x%x",
		    cached_nv_rel, cached_nv_size);
		return EINVAL;
	}
	uint8_t *buf = (uint8_t *)kalloc_data(cached_nv_size, Z_WAITOK | Z_ZERO);
	if (!buf) {
		return ENOMEM;
	}
	size_t got = 0;
	int err = d2s_read_file_buf("/d2s-modem/nv_data.bin", buf, cached_nv_size, &got);
	if (err) {
		modem_logf("load_nv: read /d2s-modem/nv_data.bin failed err=%d", err);
		bzero(buf, cached_nv_size);
		kfree_data(buf, cached_nv_size);
		return err;
	}
	err = write_shmem_bytes(cached_nv_rel, buf, 0, cached_nv_size);
	bzero(buf, cached_nv_size);
	kfree_data(buf, cached_nv_size);
	if (!err) {
		modem_logf("load_nv: copied %zu bytes -> shmem+0x%08x (sz=0x%x)",
		    got, cached_nv_rel, cached_nv_size);
	}
	return err;
}

static int
cmd_load(void)
{
	if (sec_locked) {
		modem_logf("load: refused because sec_locked=1 (run stop first)");
		return EBUSY;
	}
	if (!toc_valid) {
		int err = cmd_toc();
		if (err) {
			return err;
		}
	}

	uint64_t t0 = mach_absolute_time();
	for (uint32_t i = 0; i < toc_num; i++) {
		const struct cp_toc_element *e = &toc_entries[i];
		if (!is_allowed_toc_image(e->name)) {
			continue;
		}
		uint32_t rel = (e->m_offset >= SHMEM_CP_LOG_BASE) ?
		    (e->m_offset - SHMEM_CP_LOG_BASE) : e->m_offset;
		if (strcmp(e->name, "VSS") == 0) {
			if (rel < SHMEM_VSS_OFF ||
			    (uint64_t)rel + e->size > SHMEM_VSS_OFF + SHMEM_VSS_SIZE) {
				modem_logf("load: VSS bounds invalid rel=0x%x sz=0x%x", rel, e->size);
				return EINVAL;
			}
		} else {
			if ((uint64_t)rel + e->size > SHMEM_CP_SIZE) {
				modem_logf("load: %s bounds invalid rel=0x%x sz=0x%x",
				    e->name, rel, e->size);
				return EINVAL;
			}
		}
		int err = write_shmem_bytes(rel, NULL, e->b_offset, e->size);
		if (err) {
			return err;
		}
		modem_logf("load: %s copied %u bytes -> shmem+0x%x", e->name, e->size, rel);
	}

	uint64_t ns = 0;
	absolutetime_to_nanoseconds(mach_absolute_time() - t0, &ns);
	images_loaded = true;
	modem_logf("load: complete in %llu ms", (unsigned long long)(ns / NSEC_PER_MSEC));
	return 0;
}

static int
cmd_cp_smc(void)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}

	uint64_t slo = 0, shi = 0, nlo = 0, nhi = 0;
	uint32_t cs = modem_smc_read_ctrl(SMC_CP_CTRL_S, &slo, &shi);
	uint32_t cns = modem_smc_read_ctrl(SMC_CP_CTRL_NS, &nlo, &nhi);
	modem_logf("cp_smc(pre): cs=%08x (lo=%llx hi=%llx) cns=%08x",
	    cs, (unsigned long long)slo, (unsigned long long)shi, cns);

	if (cs != 0xffffffffu && (cs & (1u << 3)) == 0) {
		uint64_t wret = modem_smc_write_ctrl(SMC_CP_CTRL_S, cs | (1u << 3));
		modem_logf("cp_smc: write ctrl_s ret=%llx", (unsigned long long)wret);
	}

	cs = modem_smc_read_ctrl(SMC_CP_CTRL_S, &slo, &shi);
	cns = modem_smc_read_ctrl(SMC_CP_CTRL_NS, &nlo, &nhi);
	modem_logf("cp_smc(post): cs=%08x cns=%08x", cs, cns);
	return 0;
}

static int
cmd_cp_pmu(void)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}

	uint32_t cfg = mmio_rd32(pmu_va, PMU_CP_CONFIGURATION);
	uint32_t stat = mmio_rd32(pmu_va, PMU_CP_STATUS);
	modem_logf("cp_pmu(pre): cfg=%08x stat=%08x", cfg, stat);

	mmio_wr32(pmu_va, PMU_CP_CONFIGURATION, cfg | 0x1u);

	uint32_t pin = 0;
	for (unsigned i = 0; i < 200; i++) {
		stat = mmio_rd32(pmu_va, PMU_CP_STATUS);
		pin = mmio_rd32(pmu_va, PMU_CP_IN);
		if ((stat & PMU_CP_STATUS_BIT) && (pin & PMU_CP_IN_RESET_BIT)) {
			break;
		}
		delay_for_interval(1, NSEC_PER_MSEC);
	}

	cfg = mmio_rd32(pmu_va, PMU_CP_CONFIGURATION);
	stat = mmio_rd32(pmu_va, PMU_CP_STATUS);
	uint32_t pout = mmio_rd32(pmu_va, PMU_CP_OUT);
	pin = mmio_rd32(pmu_va, PMU_CP_IN);
	modem_logf("cp_pmu(post): cfg=%08x stat=%08x out=%08x in=%08x",
	    cfg, stat, pout, pin);

	if ((stat & PMU_CP_STATUS_BIT) == 0) {
		modem_logf("cp_pmu: CP_STATUS bit0 still 0");
		return ETIMEDOUT;
	}
	return 0;
}

static int
cmd_cp_init(void)
{
	int err = cmd_cp_smc();
	if (err) {
		return err;
	}
	return cmd_cp_pmu();
}

static int
cmd_sec_check(void)
{
	if (!toc_valid || cached_boot_size == 0 || cached_main_size == 0) {
		modem_logf("sec_check: run toc/load first (boot=0x%x main=0x%x)",
		    cached_boot_size, cached_main_size);
		return EINVAL;
	}

	uint64_t mode = use_cp_memory_map ? SHMEM_BASE : 0ULL;
	uint64_t clk_on = modem_smc(SMC_ID_CLK, SSS_CLK_ENABLE, 0, 0, NULL, NULL, NULL);
	uint64_t r1 = 0, r2 = 0, r3 = 0;
	uint64_t err = modem_smc(SMC_ID_MODEM, mode, cached_boot_size, cached_main_size,
	    &r1, &r2, &r3);

	unsigned loops = 0;
	while (err == CP_CHECK_SIGN_NOT_FIN && loops < 0x1000u) {
		delay(10);
		err = modem_smc(SMC_ID_MODEM, SMC_SEC_CONTINUE, 0, 0, &r1, &r2, &r3);
		loops++;
	}

	uint64_t clk_off = modem_smc(SMC_ID_CLK, SSS_CLK_DISABLE, 0, 0, NULL, NULL, NULL);
	modem_logf("sec_check: mode=0x%llx bl=0x%x main=0x%x clk=(%llx/%llx) loops=%u ret=0x%llx r=(%llx,%llx,%llx)",
	    (unsigned long long)mode, cached_boot_size, cached_main_size,
	    (unsigned long long)clk_on, (unsigned long long)clk_off,
	    loops, (unsigned long long)err,
	    (unsigned long long)r1, (unsigned long long)r2, (unsigned long long)r3);

	if (err == 0) {
		sec_locked = true;
		return 0;
	}
	return EACCES;
}

static void
mbox_ring_ap2cp(uint32_t int_num)
{
	mmio_wr32(mbox_va, MBOX_INTGR0, (1u << (16u + (int_num & 0xfu))));
}

static void
mbox_send_msg(uint32_t msg)
{
	mmio_wr32(mbox_va, MBOX_ISSR0, msg);
	mbox_ring_ap2cp(MBOX_INT_AP2CP_MSG);
	modem_logf("mbox: sent msg=%08x (sr0=%08x)", msg, mmio_rd32(mbox_va, MBOX_INTSR0));
}

static void
modem_poll_loop(vm_offset_t ipc_va, unsigned iterations, unsigned step_ms, const char *tag)
{
	uint32_t prev_sr1 = 0, prev_issr1 = 0, prev_issr3 = 0, prev_magic = 0, prev_access = 0;
	bool init_end_sent = false;
	bool ap_online_set = false;
	for (unsigned i = 0; i < iterations; i++) {
		delay_for_interval(step_ms, NSEC_PER_MSEC);
		uint32_t intsr1 = mmio_rd32(mbox_va, MBOX_INTSR1);
		uint32_t issr1 = mmio_rd32(mbox_va, MBOX_ISSR1);
		uint32_t issr3 = mmio_rd32(mbox_va, MBOX_ISSR3);
		uint32_t magic = mmio_rd32(ipc_va, 0x0);
		uint32_t access = mmio_rd32(ipc_va, 0x4);
		if (intsr1 != prev_sr1 || issr1 != prev_issr1 || issr3 != prev_issr3 ||
		    magic != prev_magic || access != prev_access) {
			modem_logf("%s@%ums: sr1=%08x issr1=%08x issr3=%08x ipc=(%08x,%08x)",
			    tag, (i + 1) * step_ms, intsr1, issr1, issr3, magic, access);
			prev_sr1 = intsr1;
			prev_issr1 = issr1;
			prev_issr3 = issr3;
			prev_magic = magic;
			prev_access = access;
		}
		if (!ap_online_set && ((issr3 >> 1) & 0xfu) != 0u) {
			uint32_t issr2 = mmio_rd32(mbox_va, MBOX_ISSR2) | (1u << 1);
			mmio_wr32(mbox_va, MBOX_ISSR2, issr2);
			mbox_ring_ap2cp(MBOX_INT_AP2CP_STATUS);
			mbox_ring_ap2cp(MBOX_INT_AP2CP_ACTIVE);
			ap_online_set = true;
			modem_logf("%s@%ums: cp_status=%u -> issr2=%08x (rang status+active)",
			    tag, (i + 1) * step_ms, (issr3 >> 1) & 0xfu, issr2);
		}
		if (intsr1 & 0xffffu) {
			mmio_wr32(mbox_va, MBOX_INTCR1, intsr1 & 0xffffu);
			if (!init_end_sent &&
			    (intsr1 & (1u << MBOX_IRQ_CP2AP_MSG)) != 0u &&
			    (issr1 & 0xffu) == (MASK_INT_VALID | MASK_CMD_VALID | CMD_INIT_START)) {
				mbox_send_msg(MASK_INT_VALID | MASK_CMD_VALID | CMD_INIT_END);
				init_end_sent = true;
				modem_logf("%s@%ums: replied CMD_INIT_END", tag, (i + 1) * step_ms);
			}
		}
	}
	modem_logf("%s(final): sr0=%08x sr1=%08x issr=(%08x,%08x,%08x,%08x) ipc=(%08x,%08x,%08x,%08x)",
	    tag,
	    mmio_rd32(mbox_va, MBOX_INTSR0),
	    mmio_rd32(mbox_va, MBOX_INTSR1),
	    mmio_rd32(mbox_va, MBOX_ISSR0),
	    mmio_rd32(mbox_va, MBOX_ISSR1),
	    mmio_rd32(mbox_va, MBOX_ISSR2),
	    mmio_rd32(mbox_va, MBOX_ISSR3),
	    mmio_rd32(ipc_va, 0x0),
	    mmio_rd32(ipc_va, 0x4),
	    mmio_rd32(ipc_va, 0x8),
	    mmio_rd32(ipc_va, 0xc));
}

static int
cmd_poll(unsigned iterations, uint32_t send_cmd, const char *tag)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}
	vm_offset_t ipc_va = ml_io_map_unmappable(SHMEM_IPC_PA, PAGE_SIZE, VM_WIMG_WCOMB);
	if (!ipc_va) {
		return ENOMEM;
	}
	if (send_cmd != 0u) {
		mbox_send_msg(send_cmd);
	}
	modem_poll_loop(ipc_va, iterations, 20u, tag);
	ml_io_unmap(ipc_va, PAGE_SIZE);
	return 0;
}

static int
cmd_ring_status(void)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}
	vm_offset_t ipc_va = ml_io_map_unmappable(SHMEM_IPC_PA, PAGE_SIZE, VM_WIMG_WCOMB);
	if (!ipc_va) {
		return ENOMEM;
	}
	uint32_t issr2 = mmio_rd32(mbox_va, MBOX_ISSR2) | (1u << 5) | (1u << 1);
	mmio_wr32(mbox_va, MBOX_ISSR2, issr2);
	mbox_ring_ap2cp(MBOX_INT_AP2CP_STATUS);
	mbox_ring_ap2cp(MBOX_INT_AP2CP_ACTIVE);
	modem_logf("ring_status: issr2=%08x -> rang status+active", issr2);
	modem_poll_loop(ipc_va, 100u, 20u, "ring_status");
	ml_io_unmap(ipc_va, PAGE_SIZE);
	return 0;
}

static int
cmd_ipc_dump(void)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}
	vm_offset_t ipc_va = ml_io_map_unmappable(SHMEM_IPC_PA, PAGE_SIZE, VM_WIMG_WCOMB);
	if (!ipc_va) {
		return ENOMEM;
	}
	modem_logf("ipc0..3=%08x %08x %08x %08x",
	    mmio_rd32(ipc_va, 0x00u), mmio_rd32(ipc_va, 0x04u),
	    mmio_rd32(ipc_va, 0x08u), mmio_rd32(ipc_va, 0x0cu));
	modem_logf("ipc4..7=%08x %08x %08x %08x",
	    mmio_rd32(ipc_va, 0x10u), mmio_rd32(ipc_va, 0x14u),
	    mmio_rd32(ipc_va, 0x18u), mmio_rd32(ipc_va, 0x1cu));
	modem_logf("ipc8..b=%08x %08x %08x %08x",
	    mmio_rd32(ipc_va, 0x20u), mmio_rd32(ipc_va, 0x24u),
	    mmio_rd32(ipc_va, 0x28u), mmio_rd32(ipc_va, 0x2cu));
	modem_logf("ipcc..f=%08x %08x %08x %08x",
	    mmio_rd32(ipc_va, 0x30u), mmio_rd32(ipc_va, 0x34u),
	    mmio_rd32(ipc_va, 0x38u), mmio_rd32(ipc_va, 0x3cu));
	for (unsigned idx = 0; idx < 16u; idx++) {
		uint32_t v = mmio_rd32(mbox_va, MBOX_ISSR0 + idx * 4u);
		if (v != 0u) {
			modem_logf("issr[%u]=%08x", idx, v);
		}
	}
	ml_io_unmap(ipc_va, PAGE_SIZE);
	return 0;
}

static int
cmd_boot(void)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}

	uint32_t stat = mmio_rd32(pmu_va, PMU_CP_STATUS);
	if ((stat & PMU_CP_STATUS_BIT) == 0) {
		modem_logf("boot: refused because CP_STATUS bit0 is 0 (run cp_init first)");
		return ENXIO;
	}

	/* Clear all 64 mailbox ISSR words (0x80..0x17c), interrupts, and set PDA_ACTIVE */
	for (uint32_t off = MBOX_ISSR0; off <= 0x17cu; off += 4u) {
		mmio_wr32(mbox_va, off, 0u);
	}
	mmio_wr32(mbox_va, MBOX_INTCR0, 0xffffu);
	mmio_wr32(mbox_va, MBOX_INTCR1, 0xffffu);
	mmio_wr32(mbox_va, MBOX_ISSR2, (1u << 5));

	/* Clear IPC header (magic=0, access=0) prior to CP release */
	vm_offset_t ipc_va = ml_io_map_unmappable(SHMEM_IPC_PA, PAGE_SIZE, VM_WIMG_WCOMB);
	if (!ipc_va) {
		return ENOMEM;
	}
	mmio_wr32(ipc_va, 0x0, 0u);
	mmio_wr32(ipc_va, 0x4, 0u);

	/* s5000ap_on: release CP CPU core via AP2CP_CFG = 1 */
	if (!ap2cp_cfg_va) {
		ap2cp_cfg_va = ml_io_map(AP2CP_CFG_BASE, AP2CP_CFG_SIZE);
		if (!ap2cp_cfg_va) {
			ml_io_unmap(ipc_va, PAGE_SIZE);
			return ENOMEM;
		}
	}
	uint32_t cfg_pre = mmio_rd32(ap2cp_cfg_va, 0x0);
	mmio_wr32(ap2cp_cfg_va, 0x0, 1u);
	uint32_t cfg_post = mmio_rd32(ap2cp_cfg_va, 0x0);
	modem_logf("boot: ap2cp_cfg: %08x -> %08x", cfg_pre, cfg_post);
	if (cfg_post != 1u) {
		modem_logf("boot: AP2CP_CFG verify failed (%08x != 1)", cfg_post);
		ml_io_unmap(ipc_va, PAGE_SIZE);
		return EIO;
	}
	mbox_ring_ap2cp(MBOX_INT_AP2CP_ACTIVE);

	modem_poll_loop(ipc_va, 100u, 20u, "boot");
	ml_io_unmap(ipc_va, PAGE_SIZE);
	return 0;
}

static int
cmd_stop(void)
{
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		return err;
	}
	if (ap2cp_cfg_va) {
		ml_io_unmap(ap2cp_cfg_va, AP2CP_CFG_SIZE);
		ap2cp_cfg_va = 0;
	}
	mmio_wr32(pmu_va, PMU_CP_CONFIGURATION, 0u);
	for (unsigned i = 0; i < 100; i++) {
		if ((mmio_rd32(pmu_va, PMU_CP_STATUS) & PMU_CP_STATUS_BIT) == 0) {
			break;
		}
		delay_for_interval(1, NSEC_PER_MSEC);
	}
	sec_locked = false;
	images_loaded = false;
	modem_logf("stop: cfg=%08x stat=%08x in=%08x",
	    mmio_rd32(pmu_va, PMU_CP_CONFIGURATION),
	    mmio_rd32(pmu_va, PMU_CP_STATUS),
	    mmio_rd32(pmu_va, PMU_CP_IN));
	return 0;
}

static int
sysctl_d2s_modem_stat(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char out[256];
	lck_mtx_lock(&modem_lock);
	int err = ensure_pmu_mbox_mapped();
	if (err) {
		lck_mtx_unlock(&modem_lock);
		return err;
	}
	snprintf(out, sizeof(out),
	    "pmu(cfg=%08x stat=%08x out=%08x in=%08x) "
	    "mbox(ctl=%08x sr0=%08x sr1=%08x mr1=%08x issr=%08x,%08x,%08x,%08x)",
	    mmio_rd32(pmu_va, PMU_CP_CONFIGURATION),
	    mmio_rd32(pmu_va, PMU_CP_STATUS),
	    mmio_rd32(pmu_va, PMU_CP_OUT),
	    mmio_rd32(pmu_va, PMU_CP_IN),
	    mmio_rd32(mbox_va, MBOX_MCUCTLR),
	    mmio_rd32(mbox_va, MBOX_INTSR0),
	    mmio_rd32(mbox_va, MBOX_INTSR1),
	    mmio_rd32(mbox_va, MBOX_INTMR1),
	    mmio_rd32(mbox_va, MBOX_ISSR0),
	    mmio_rd32(mbox_va, MBOX_ISSR1),
	    mmio_rd32(mbox_va, MBOX_ISSR2),
	    mmio_rd32(mbox_va, MBOX_ISSR3));
	lck_mtx_unlock(&modem_lock);
	return sysctl_io_string(req, out, sizeof(out), 0, NULL);
}

static int
sysctl_d2s_modem_smc(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char out[128];
	uint64_t slo = 0, shi = 0, nlo = 0, nhi = 0;
	lck_mtx_lock(&modem_lock);
	uint32_t cs = modem_smc_read_ctrl(SMC_CP_CTRL_S, &slo, &shi);
	uint32_t cns = modem_smc_read_ctrl(SMC_CP_CTRL_NS, &nlo, &nhi);
	lck_mtx_unlock(&modem_lock);

	snprintf(out, sizeof(out),
	    "smc ctrl_s=%08x (lo=%llx hi=%llx) ctrl_ns=%08x (lo=%llx hi=%llx)",
	    cs, (unsigned long long)slo, (unsigned long long)shi,
	    cns, (unsigned long long)nlo, (unsigned long long)nhi);
	return sysctl_io_string(req, out, sizeof(out), 0, NULL);
}

static int
sysctl_d2s_modem_shmem(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char out[128];
	lck_mtx_lock(&modem_lock);
	vm_offset_t va = ml_io_map_unmappable(SHMEM_IPC_PA, PAGE_SIZE, VM_WIMG_WCOMB);
	if (!va) {
		lck_mtx_unlock(&modem_lock);
		return ENOMEM;
	}
	uint32_t w0 = mmio_rd32(va, 0x0);
	uint32_t w1 = mmio_rd32(va, 0x4);
	uint32_t w2 = mmio_rd32(va, 0x8);
	uint32_t w3 = mmio_rd32(va, 0xc);
	ml_io_unmap(va, PAGE_SIZE);
	lck_mtx_unlock(&modem_lock);

	snprintf(out, sizeof(out), "ipc@fb200000=(%08x,%08x,%08x,%08x)",
	    w0, w1, w2, w3);
	return sysctl_io_string(req, out, sizeof(out), 0, NULL);
}

static int
sysctl_d2s_modem_log(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char *copy = (char *)kalloc_data(MODEM_LOG_CAP, Z_WAITOK);
	if (!copy) {
		return ENOMEM;
	}
	lck_mtx_lock(&modem_lock);
	size_t len = modem_log_len;
	if (len >= MODEM_LOG_CAP) {
		len = MODEM_LOG_CAP - 1;
	}
	memcpy(copy, modem_log, len);
	copy[len] = '\0';
	lck_mtx_unlock(&modem_lock);

	int err = sysctl_io_string(req, copy, MODEM_LOG_CAP, 0, NULL);
	kfree_data(copy, MODEM_LOG_CAP);
	return err;
}

static int
sysctl_d2s_modem_cmd(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char buf[32];
	int changed = 0;

	lck_mtx_lock(&modem_lock);
	snprintf(buf, sizeof(buf), "%s", last_cmd);
	lck_mtx_unlock(&modem_lock);

	if (!req->newptr) {
		char info[224];
		snprintf(info, sizeof(info),
		    "last=%s toc=%d loaded=%d sec=%d (cmds: toc,load,load_nv,cp_smc,cp_pmu,cp_init,sec_check,boot,poll,ring_status,phone_start,init_end,ipc_dump,stop,clear)",
		    buf, toc_valid ? 1 : 0, images_loaded ? 1 : 0, sec_locked ? 1 : 0);
		return sysctl_io_string(req, info, sizeof(info), 0, NULL);
	}

	int err = sysctl_io_string(req, buf, sizeof(buf), 1, &changed);
	if (err || !changed) {
		return err;
	}

	/* Strip trailing whitespace/newlines */
	size_t blen = strlen(buf);
	while (blen > 0 && (buf[blen - 1] == '\n' || buf[blen - 1] == '\r' || buf[blen - 1] == ' ')) {
		buf[--blen] = '\0';
	}

	lck_mtx_lock(&modem_lock);
	snprintf(last_cmd, sizeof(last_cmd), "%s", buf);
	if (strcmp(buf, "clear") == 0) {
		modem_log_clear();
		err = 0;
	} else if (strcmp(buf, "toc") == 0) {
		err = cmd_toc();
	} else if (strcmp(buf, "load") == 0) {
		err = cmd_load();
	} else if (strcmp(buf, "load_nv") == 0) {
		err = cmd_load_nv();
	} else if (strcmp(buf, "cp_smc") == 0) {
		err = cmd_cp_smc();
	} else if (strcmp(buf, "cp_pmu") == 0) {
		err = cmd_cp_pmu();
	} else if (strcmp(buf, "cp_init") == 0) {
		err = cmd_cp_init();
	} else if (strcmp(buf, "sec_check") == 0) {
		err = cmd_sec_check();
	} else if (strcmp(buf, "boot") == 0) {
		err = cmd_boot();
	} else if (strcmp(buf, "poll") == 0) {
		err = cmd_poll(150u, 0u, "poll");
	} else if (strcmp(buf, "ring_status") == 0) {
		err = cmd_ring_status();
	} else if (strcmp(buf, "phone_start") == 0) {
		err = cmd_poll(150u, MASK_INT_VALID | MASK_CMD_VALID | CMD_PHONE_START, "phone_start");
	} else if (strcmp(buf, "init_end") == 0) {
		err = cmd_poll(50u, MASK_INT_VALID | MASK_CMD_VALID | CMD_INIT_END, "init_end");
	} else if (strcmp(buf, "ipc_dump") == 0) {
		err = cmd_ipc_dump();
	} else if (strcmp(buf, "stop") == 0) {
		err = cmd_stop();
	} else {
		modem_logf("unknown cmd: %s", buf);
		err = EINVAL;
	}
	lck_mtx_unlock(&modem_lock);
	return err;
}

SYSCTL_PROC(_kern, OID_AUTO, d2s_modem_stat,
    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    0, 0, sysctl_d2s_modem_stat, "A", "S5000AP PMU and mailbox status");

SYSCTL_PROC(_kern, OID_AUTO, d2s_modem_smc,
    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    0, 0, sysctl_d2s_modem_smc, "A", "S5000AP TrustZone SMC control status");

SYSCTL_PROC(_kern, OID_AUTO, d2s_modem_shmem,
    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    0, 0, sysctl_d2s_modem_shmem, "A", "S5000AP SHMEM IPC header probe");

SYSCTL_PROC(_kern, OID_AUTO, d2s_modem_log,
    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    0, 0, sysctl_d2s_modem_log, "A", "S5000AP Phase 2 ring log");

SYSCTL_PROC(_kern, OID_AUTO, d2s_modem_cmd,
    CTLTYPE_STRING | CTLFLAG_RW | CTLFLAG_LOCKED,
    0, 0, sysctl_d2s_modem_cmd, "A", "S5000AP Phase 2 command dispatcher");
