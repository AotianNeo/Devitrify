// Hermetic unit + regression tests + read-only local SkyLight resolution smoke test for src/menubar.c.
// Compiles cleanly as a single translation unit:
//   env -u DYLD_INSERT_LIBRARIES clang -F/System/Library/PrivateFrameworks \
//       -framework SkyLight -framework CoreGraphics -arch arm64 -O0 -g -Wall -Wextra \
//       -DDEVITRIFY_TESTING tests/test_menubar.c -o build-test/test_menubar

#include "test_c_common.h"

#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <libproc.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// ---- Stubs & spy state injected into src/menubar.c via #ifdef DEVITRIFY_TESTING ----

static int g_mb_use_real_dyld = 0;
static int g_dlopen_fail = 0;

static const struct mach_header_64 *g_synth_mh = NULL;
static intptr_t g_synth_slide = 0;
static const char *g_synth_img_name = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight";
static int g_synth_present = 1;

static const void *g_dladdr_match_addr = NULL;
static const char *g_dladdr_match_sname = NULL;
static const void *g_dladdr_pkg_addr = NULL;
static void *g_dladdr_pkg_saddr = NULL;

static void *dv_mb_dlopen(const char *path, int mode) {
    if (g_mb_use_real_dyld) return dlopen(path, mode);
    return g_dlopen_fail ? NULL : (void *)0x2222;
}

static int dv_mb_dladdr(const void *addr, Dl_info *info) {
    if (g_mb_use_real_dyld) return dladdr(addr, info);
    memset(info, 0, sizeof(*info));
    if (g_dladdr_match_addr && addr == g_dladdr_match_addr) {
        info->dli_sname = g_dladdr_match_sname;
        return 1;
    }
    if (g_dladdr_pkg_addr && addr == g_dladdr_pkg_addr) {
        info->dli_saddr = g_dladdr_pkg_saddr;
        return 1;
    }
    return 0;
}

static uint32_t dv_mb_dyld_image_count(void) {
    if (g_mb_use_real_dyld) return _dyld_image_count();
    return g_synth_present ? 2 : 1;
}

static const char *dv_mb_dyld_get_image_name(uint32_t index) {
    if (g_mb_use_real_dyld) return _dyld_get_image_name(index);
    if (index == 0) return "/usr/lib/libSystem.B.dylib";
    if (index == 1 && g_synth_present) return g_synth_img_name;
    return NULL;
}

static const struct mach_header *dv_mb_dyld_get_image_header(uint32_t index) {
    if (g_mb_use_real_dyld) return _dyld_get_image_header(index);
    if (index == 1 && g_synth_present) return (const struct mach_header *)g_synth_mh;
    return NULL;
}

static intptr_t dv_mb_dyld_get_image_vmaddr_slide(uint32_t index) {
    if (g_mb_use_real_dyld) return _dyld_get_image_vmaddr_slide(index);
    if (index == 1 && g_synth_present) return g_synth_slide;
    return 0;
}

// ---- Mock proc_* ----

typedef struct {
    pid_t pid;
    const char *path;
} fake_proc_t;

static fake_proc_t g_fake_procs[8];
static int g_fake_proc_count = 0;
static int g_proc_list_err = 0;
static int g_proc_list_err_second = 0;
static int g_proc_list_calls = 0;

static int dv_mb_proc_listallpids(void *buffer, int buffersize) {
    g_proc_list_calls++;
    if (g_proc_list_err) return 0;
    if (!buffer || buffersize == 0) return g_fake_proc_count;
    if (g_proc_list_err_second) return -1;
    int max_n = buffersize / (int)sizeof(pid_t);
    int n = g_fake_proc_count < max_n ? g_fake_proc_count : max_n;
    pid_t *out = (pid_t *)buffer;
    for (int i = 0; i < n; i++) out[i] = g_fake_procs[i].pid;
    return n;
}

static int dv_mb_proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    for (int i = 0; i < g_fake_proc_count; i++) {
        if (g_fake_procs[i].pid == pid && g_fake_procs[i].path) {
            strlcpy((char *)buffer, g_fake_procs[i].path, buffersize);
            return (int)strlen((char *)buffer);
        }
    }
    return 0;
}

// ---- Mock Mach VM & SkyLight SPIs ----

#define MB_MOCK_TASK       0x7777U
#define MB_MOCK_INFOS_ADDR 0x100000000ULL

static int g_ports_live = 0;
static int g_tfp_fail = 0;
static int g_task_info_fail = 0;
static int g_read_infos_fail = 0;
static int g_read_insn_fail = 0;
static int g_suspend_fail = 0;
static int g_suspend_calls = 0;
static int g_resume_calls = 0;
static int g_protect_calls = 0;
static int g_protect_fail_first = 0;
static int g_protect_fail_all = 0;
static int g_protect_fail_rx = 0;
static int g_protect_fail_on_patch_call = 0;
static int g_patch_word_attempts = 0;
static int g_vm_write_fail = 0;
static int g_icache_flush_calls = 0;

static uintptr_t g_ws_slide = 0x0000000010000000ULL;
static uint64_t g_addr_solarium = 0;
static uint64_t g_addr_sarlacc = 0;
static uint32_t g_mem_solarium = 0;
static uint32_t g_mem_sarlacc = 0;
static int g_write_count = 0;

static int g_dump_sarlacc_calls = 0;
static int g_set_sarlacc_calls = 0;
static int g_set_sarlacc_last_arg = -1;
static int g_usleep_calls = 0;
static int g_lstat_mode = S_IFREG | 0644;
static int g_lstat_fail = 0;
static int g_unlink_calls = 0;
static char g_last_unlink_path[256];
static uint32_t g_menubar_height_ret = 33;
static CGError g_menubar_height_err = kCGErrorSuccess;
static CGDirectDisplayID g_main_display_id = 1;

static kern_return_t dv_mb_task_for_pid(mach_port_name_t target_tport, int pid, mach_port_name_t *t) {
    (void)target_tport;
    (void)pid;
    if (g_tfp_fail) return KERN_FAILURE;
    *t = MB_MOCK_TASK;
    g_ports_live++;
    return KERN_SUCCESS;
}

static kern_return_t dv_mb_mach_port_deallocate(ipc_space_t task, mach_port_name_t name) {
    (void)task;
    if (name != MACH_PORT_NULL) g_ports_live--;
    return KERN_SUCCESS;
}

static kern_return_t dv_mb_task_info(task_name_t target_task, task_flavor_t flavor,
                                     task_info_t task_info_out, mach_msg_type_number_t *cnt) {
    (void)target_task;
    if (g_task_info_fail || flavor != TASK_DYLD_INFO) return KERN_FAILURE;
    struct task_dyld_info *di = (struct task_dyld_info *)task_info_out;
    memset(di, 0, sizeof(*di));
    di->all_image_info_addr = MB_MOCK_INFOS_ADDR;
    *cnt = TASK_DYLD_INFO_COUNT;
    return KERN_SUCCESS;
}

static kern_return_t dv_mb_task_suspend(task_read_t target_task) {
    (void)target_task;
    g_suspend_calls++;
    return g_suspend_fail ? KERN_FAILURE : KERN_SUCCESS;
}

static kern_return_t dv_mb_task_resume(task_read_t target_task) {
    (void)target_task;
    g_resume_calls++;
    return KERN_SUCCESS;
}

static kern_return_t dv_mb_mach_vm_read_overwrite(vm_map_read_t target_task, mach_vm_address_t address,
                                                  mach_vm_size_t size, mach_vm_address_t data,
                                                  mach_vm_size_t *outsize) {
    (void)target_task;
    if (address == MB_MOCK_INFOS_ADDR) {
        if (g_read_infos_fail) return KERN_FAILURE;
        struct dyld_all_image_infos infos;
        memset(&infos, 0, sizeof(infos));
        infos.sharedCacheSlide = g_ws_slide;
        size_t cp = size < sizeof(infos) ? (size_t)size : sizeof(infos);
        memcpy((void *)data, &infos, cp);
        if (outsize) *outsize = cp;
        return KERN_SUCCESS;
    }
    if (g_read_insn_fail) return KERN_INVALID_ADDRESS;
    if (address == g_addr_solarium && size == sizeof(uint32_t)) {
        memcpy((void *)data, &g_mem_solarium, sizeof(uint32_t));
        if (outsize) *outsize = sizeof(uint32_t);
        return KERN_SUCCESS;
    }
    if (address == g_addr_sarlacc && size == sizeof(uint32_t)) {
        memcpy((void *)data, &g_mem_sarlacc, sizeof(uint32_t));
        if (outsize) *outsize = sizeof(uint32_t);
        return KERN_SUCCESS;
    }
    return KERN_INVALID_ADDRESS;
}

static kern_return_t dv_mb_mach_vm_protect(vm_map_t target_task, mach_vm_address_t address,
                                           mach_vm_size_t size, boolean_t set_maximum,
                                           vm_prot_t new_protection) {
    (void)target_task;
    (void)address;
    (void)size;
    (void)set_maximum;
    g_protect_calls++;
    if (new_protection == (VM_PROT_READ | VM_PROT_WRITE)) {
        g_patch_word_attempts++;
        if (g_protect_fail_on_patch_call == g_patch_word_attempts) return KERN_PROTECTION_FAILURE;
        if (g_protect_fail_all || g_protect_fail_first) return KERN_PROTECTION_FAILURE;
        return KERN_SUCCESS;
    }
    if (new_protection == (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) {
        if (g_protect_fail_on_patch_call == g_patch_word_attempts) return KERN_PROTECTION_FAILURE;
        if (g_protect_fail_all) return KERN_PROTECTION_FAILURE;
        return KERN_SUCCESS;
    }
    if (new_protection == (VM_PROT_READ | VM_PROT_EXECUTE)) {
        return g_protect_fail_rx ? KERN_PROTECTION_FAILURE : KERN_SUCCESS;
    }
    return KERN_SUCCESS;
}

static kern_return_t dv_mb_mach_vm_write(vm_map_t target_task, mach_vm_address_t address,
                                         vm_offset_t data, mach_msg_type_number_t dataCnt) {
    (void)target_task;
    if (g_vm_write_fail) return KERN_PROTECTION_FAILURE;
    if (dataCnt == sizeof(uint32_t)) {
        uint32_t val = 0;
        memcpy(&val, (const void *)data, sizeof(val));
        if (address == g_addr_solarium) g_mem_solarium = val;
        if (address == g_addr_sarlacc) g_mem_sarlacc = val;
        g_write_count++;
    }
    return KERN_SUCCESS;
}

static kern_return_t dv_mb_mach_vm_machine_attribute(vm_map_t target_task, mach_vm_address_t address,
                                                     mach_vm_size_t size, vm_machine_attribute_t attribute,
                                                     vm_machine_attribute_val_t *value) {
    (void)target_task;
    (void)address;
    (void)size;
    if (attribute == MATTR_CACHE && value && *value == MATTR_VAL_ICACHE_FLUSH) {
        g_icache_flush_calls++;
    }
    return KERN_SUCCESS;
}

void dv_mb_SLSDumpSarlaccCGPath(void) { g_dump_sarlacc_calls++; }
void dv_mb_SLSSetSarlaccPathShow(int show) {
    g_set_sarlacc_calls++;
    g_set_sarlacc_last_arg = show;
}
CGError dv_mb_SLSGetDisplayMenubarHeight(uint32_t display, uint32_t *height) {
    (void)display;
    if (height) *height = g_menubar_height_ret;
    return g_menubar_height_err;
}
static CGDirectDisplayID dv_mb_CGMainDisplayID(void) { return g_main_display_id; }
static int dv_mb_usleep(useconds_t usec) {
    (void)usec;
    g_usleep_calls++;
    return 0;
}
static int dv_mb_lstat(const char *path, struct stat *st) {
    (void)path;
    if (g_lstat_fail) return -1;
    memset(st, 0, sizeof(*st));
    st->st_mode = (mode_t)g_lstat_mode;
    return 0;
}
static int dv_mb_unlink(const char *path) {
    g_unlink_calls++;
    if (path) strlcpy(g_last_unlink_path, path, sizeof(g_last_unlink_path));
    return 0;
}

#include "../src/menubar.c"
#undef main

// ---- Synthetic Mach-O builder with explicit __TEXT,__text + __TEXT,__cstring sections ----

static void encode_adrp_add(uint64_t insn_addr, uint64_t target_addr,
                            uint32_t reg, uint32_t *out_adrp, uint32_t *out_add) {
    uint64_t pc_page = insn_addr & ~0xfffULL;
    uint64_t tgt_page = target_addr & ~0xfffULL;
    int64_t page_off = ((int64_t)tgt_page - (int64_t)pc_page) >> 12;
    uint32_t immlo = (uint32_t)(page_off & 0x3);
    uint32_t immhi = (uint32_t)((page_off >> 2) & 0x7ffff);
    *out_adrp = 0x90000000U | (immlo << 29) | (immhi << 5) | (reg & 0x1f);
    uint32_t imm12 = (uint32_t)(target_addr & 0xfffULL);
    *out_add = 0x91000000U | (imm12 << 10) | ((reg & 0x1f) << 5) | (reg & 0x1f);
}

static uint8_t g_synth_buf[0x8000] __attribute__((aligned(0x4000)));
static uint64_t g_synth_solarium_bl_addr = 0;
static uint64_t g_synth_sarlacc_bl_addr = 0;
static uint64_t g_synth_pkg_entry_addr = 0;

static void build_synthetic_skylight(int include_solarium, int include_sarlacc,
                                     int include_pkg, int use_cbz_after_bl,
                                     int omit_text_segment, int corrupt_cmdsize) {
    memset(g_synth_buf, 0, sizeof(g_synth_buf));
    struct mach_header_64 *mh = (struct mach_header_64 *)g_synth_buf;
    mh->magic = MH_MAGIC_64;
    mh->cputype = CPU_TYPE_ARM64;
    mh->ncmds = 2;

    struct segment_command_64 *seg0 = (struct segment_command_64 *)(mh + 1);
    seg0->cmd = LC_SEGMENT_64;
    seg0->cmdsize = corrupt_cmdsize ? 0 : sizeof(*seg0);
    strlcpy(seg0->segname, "__PAGEZERO", sizeof(seg0->segname));

    struct segment_command_64 *seg1 = seg0 + 1;
    seg1->cmd = LC_SEGMENT_64;
    seg1->nsects = 2;
    seg1->cmdsize = (uint32_t)(sizeof(*seg1) + 2 * sizeof(struct section_64));
    strlcpy(seg1->segname, omit_text_segment ? "__DATA" : "__TEXT", sizeof(seg1->segname));
    g_synth_slide = 0x0000000001000000LL;
    seg1->vmaddr = (uint64_t)(uintptr_t)g_synth_buf - (uint64_t)g_synth_slide;
    seg1->vmsize = sizeof(g_synth_buf);

    struct section_64 *sects = (struct section_64 *)(seg1 + 1);
    // Section 0: __TEXT,__text at +0x1000 .. +0x3000
    strlcpy(sects[0].sectname, "__text", sizeof(sects[0].sectname));
    strlcpy(sects[0].segname, "__TEXT", sizeof(sects[0].segname));
    sects[0].addr = (uint64_t)(uintptr_t)(g_synth_buf + 0x1000) - (uint64_t)g_synth_slide;
    sects[0].size = 0x2000;

    // Section 1: __TEXT,__cstring at +0x4100 .. +0x4200
    strlcpy(sects[1].sectname, "__cstring", sizeof(sects[1].sectname));
    strlcpy(sects[1].segname, "__TEXT", sizeof(sects[1].segname));
    sects[1].addr = (uint64_t)(uintptr_t)(g_synth_buf + 0x4100) - (uint64_t)g_synth_slide;
    sects[1].size = 0x100;

    mh->sizeofcmds = sizeof(*seg0) + seg1->cmdsize;

    char *s_swiftui = (char *)(g_synth_buf + 0x4100);
    char *s_solarium = (char *)(g_synth_buf + 0x4120);
    char *s_sarlacc = (char *)(g_synth_buf + 0x4140);
    char *s_pkg = (char *)(g_synth_buf + 0x4180);
    strcpy(s_swiftui, "SwiftUI");
    strcpy(s_solarium, "Solarium");
    strcpy(s_sarlacc, "/tmp/sarlacc_path.txt");
    strcpy(s_pkg, "PKGDisplay %{public}s is already inactive");

    uint32_t *code = (uint32_t *)(g_synth_buf + 0x1000);
    size_t idx = 0;

    if (include_solarium) {
        // Non-matching dummy (cbz after bl)
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_swiftui, 0, &code[idx], &code[idx + 1]);
        idx += 2;
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_solarium, 1, &code[idx], &code[idx + 1]);
        idx += 2;
        code[idx++] = 0x94000010U;
        code[idx++] = 0x34000040U;
        idx += 2;

        // Wrong register (x2 instead of x0) -> must be ignored
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_swiftui, 2, &code[idx], &code[idx + 1]);
        idx += 2;
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_solarium, 1, &code[idx], &code[idx + 1]);
        idx += 2;
        code[idx++] = 0x94000011U;
        code[idx++] = 0xd65f03c0U;
        idx += 2;

        // Real WS::Features::solarium_menubar_enabled
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_swiftui, 0, &code[idx], &code[idx + 1]);
        g_dladdr_match_addr = &code[idx];
        idx += 2;
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_solarium, 1, &code[idx], &code[idx + 1]);
        idx += 2;
        g_synth_solarium_bl_addr = (uint64_t)&code[idx];
        code[idx++] = 0x94000020U;
        code[idx++] = use_cbz_after_bl ? 0x34000060U : 0xd65f03c0U;
        idx += 4;
    }

    if (include_sarlacc) {
        code[idx++] = 0xb9402000U;
        g_synth_sarlacc_bl_addr = (uint64_t)&code[idx];
        code[idx++] = 0x94000030U;
        idx += 2;
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_sarlacc, 0, &code[idx], &code[idx + 1]);
        idx += 4;
    }

    if (include_pkg) {
        g_synth_pkg_entry_addr = (uint64_t)&code[idx];
        code[idx++] = 0xd503237fU; // pacibsp
        code[idx++] = 0xd503201fU; // nop
        g_dladdr_pkg_addr = &code[idx];
        g_dladdr_pkg_saddr = (void *)(uintptr_t)g_synth_pkg_entry_addr;
        encode_adrp_add((uint64_t)&code[idx], (uint64_t)s_pkg, 0, &code[idx], &code[idx + 1]);
        idx += 4;
    }

    g_synth_mh = mh;
    g_synth_present = 1;
}

static void reset_mb_state(void) {
    g_mb_use_real_dyld = 0;
    g_dlopen_fail = 0;
    g_synth_present = 1;
    g_dladdr_match_addr = NULL;
    g_dladdr_match_sname = NULL;
    g_dladdr_pkg_addr = NULL;
    g_dladdr_pkg_saddr = NULL;
    g_fake_proc_count = 0;
    g_proc_list_err = 0;
    g_proc_list_err_second = 0;
    g_proc_list_calls = 0;
    g_ports_live = 0;
    g_tfp_fail = 0;
    g_task_info_fail = 0;
    g_read_infos_fail = 0;
    g_read_insn_fail = 0;
    g_suspend_fail = 0;
    g_suspend_calls = 0;
    g_resume_calls = 0;
    g_protect_calls = 0;
    g_protect_fail_first = 0;
    g_protect_fail_all = 0;
    g_protect_fail_rx = 0;
    g_protect_fail_on_patch_call = 0;
    g_patch_word_attempts = 0;
    g_vm_write_fail = 0;
    g_icache_flush_calls = 0;
    g_ws_slide = 0x0000000010000000ULL;
    g_addr_solarium = 0;
    g_addr_sarlacc = 0;
    g_mem_solarium = 0;
    g_mem_sarlacc = 0;
    g_write_count = 0;
    g_dump_sarlacc_calls = 0;
    g_set_sarlacc_calls = 0;
    g_set_sarlacc_last_arg = -1;
    g_usleep_calls = 0;
    g_lstat_mode = S_IFREG | 0644;
    g_lstat_fail = 0;
    g_unlink_calls = 0;
    g_last_unlink_path[0] = '\0';
    g_menubar_height_ret = 33;
    g_menubar_height_err = kCGErrorSuccess;
    g_main_display_id = 1;
}

// ---- Unit & Regression Tests ----

static void test_decode_adrp_add_and_bl_encoding(void) {
    uint32_t buf[16] __attribute__((aligned(0x4000)));
    memset(buf, 0, sizeof(buf));
    uint32_t rd = 99;

    // Positive page offset + unshifted imm12
    uint64_t pc = (uint64_t)&buf[0];
    uint64_t target_pos = (pc & ~0xfffULL) + 0x5000ULL + 0x123ULL;
    encode_adrp_add(pc, target_pos, 0, &buf[0], &buf[1]);
    DV_ASSERT_UEQ(target_pos, decode_adrp_add(buf, 0, &rd));
    DV_ASSERT_EQ(0, rd);

    // Negative page offset (verified UB-free under -fsanitize=undefined!)
    uint64_t target_neg = (pc & ~0xfffULL) - 0x3000ULL + 0x456ULL;
    encode_adrp_add(pc, target_neg, 1, &buf[2], &buf[3]);
    DV_ASSERT_UEQ(target_neg, decode_adrp_add(buf, 2, &rd));
    DV_ASSERT_EQ(1, rd);

    // Shifted imm12 (bit 22 == 1)
    encode_adrp_add((uint64_t)&buf[4], (uint64_t)&buf[4] & ~0xfffULL, 2, &buf[4], &buf[5]);
    buf[5] = 0x91400000U | (3U << 10) | (2U << 5) | 2U;
    DV_ASSERT_UEQ(((uint64_t)&buf[4] & ~0xfffULL) + 0x3000ULL, decode_adrp_add(buf, 4, NULL));

    // Invalid opcodes / register mismatch -> 0
    buf[6] = 0xd503201fU;
    buf[7] = 0x91000000U;
    DV_ASSERT_UEQ(0, decode_adrp_add(buf, 6, NULL));

    encode_adrp_add((uint64_t)&buf[8], target_pos, 0, &buf[8], &buf[9]);
    buf[9] = 0x91000000U | (5U << 5) | 0U;
    DV_ASSERT_UEQ(0, decode_adrp_add(buf, 8, NULL));

    // Bounded cstring comparison (never reads past cstr_end even without NUL)
    char no_nul[4] = { 'S', 'w', 'i', 'f' };
    uint64_t base = (uint64_t)(uintptr_t)no_nul;
    DV_ASSERT_EQ(false, cstr_equals_bounded(base, base, base + 4, 0, 0, "SwiftUI"));
    DV_ASSERT_EQ(false, cstr_equals_bounded(base, base, base + 4, 0, 0, "Swif")); // needs NUL byte inside [start, end)
    DV_ASSERT_EQ(false, cstr_equals_bounded(base - 1, base, base + 4, 0, 0, "S"));

    // ARM64 BL range & alignment validation
    uint32_t insn = 0;
    DV_ASSERT_EQ(true,  encode_arm64_bl(0x100000000ULL, 0x100000100ULL, &insn));
    DV_ASSERT_UEQ(0x94000040U, insn);
    DV_ASSERT_EQ(true,  encode_arm64_bl(0x100000100ULL, 0x100000000ULL, &insn));
    DV_ASSERT_EQ(false, encode_arm64_bl(0x100000002ULL, 0x100000100ULL, &insn)); // unaligned
    DV_ASSERT_EQ(false, encode_arm64_bl(0x100000000ULL, 0x108000000ULL, &insn)); // +128MB out of range!
    DV_ASSERT_EQ(false, encode_arm64_bl(0x108000004ULL, 0x100000000ULL, &insn)); // -128MB-4 out of range!
    DV_ASSERT_EQ(true,  encode_arm64_bl(0x100000000ULL, 0x107fffffcULL, &insn)); // max positive (+128MB-4)
    DV_ASSERT_EQ(true,  encode_arm64_bl(0x108000000ULL, 0x100000000ULL, &insn)); // min negative (-128MB)
}

static void test_resolve_skylight_targets_synthetic(void) {
    skylight_targets_t t;

    // 1. dlopen fails -> false
    reset_mb_state();
    g_dlopen_fail = 1;
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));

    // 2. SkyLight not loaded -> false
    reset_mb_state();
    g_synth_present = 0;
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));

    // 3. No __TEXT segment -> false
    reset_mb_state();
    build_synthetic_skylight(1, 1, 1, 0, 1, 0);
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));

    // 4. Corrupt cmdsize == 0 -> safely breaks without infinite loop
    reset_mb_state();
    build_synthetic_skylight(1, 1, 1, 0, 0, 1);
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));

    // 5. Full match via fallback + dladdr pkg saddr cross-check
    reset_mb_state();
    build_synthetic_skylight(1, 1, 1, 0, 0, 0);
    DV_ASSERT_EQ(true, resolve_skylight_targets(&t));
    DV_ASSERT_UEQ(g_synth_solarium_bl_addr - (uint64_t)g_synth_slide, t.off_solarium_bl);
    DV_ASSERT_UEQ(0x94000020U, t.orig_solarium_bl);
    DV_ASSERT_UEQ(g_synth_sarlacc_bl_addr - (uint64_t)g_synth_slide, t.off_sarlacc_show_bl);
    DV_ASSERT_UEQ(0x94000030U, t.orig_sarlacc_show_bl);
    DV_ASSERT_UEQ(g_synth_pkg_entry_addr - (uint64_t)g_synth_slide, t.off_pkg_config_changed);

    // 6. Full match when stripped (dladdr returns 0 for pkg -> backward pacibsp scan)
    reset_mb_state();
    build_synthetic_skylight(1, 1, 1, 1, 0, 0);
    g_dladdr_match_sname = "__ZN2WS8Features24solarium_menubar_enabledEv";
    g_dladdr_pkg_addr = NULL;
    DV_ASSERT_EQ(true, resolve_skylight_targets(&t));
    DV_ASSERT_UEQ(g_synth_pkg_entry_addr - (uint64_t)g_synth_slide, t.off_pkg_config_changed);

    // 7. Missing any single target -> false
    reset_mb_state();
    build_synthetic_skylight(0, 1, 1, 0, 0, 0);
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));
    reset_mb_state();
    build_synthetic_skylight(1, 0, 1, 0, 0, 0);
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));
    reset_mb_state();
    build_synthetic_skylight(1, 1, 0, 0, 0, 0);
    DV_ASSERT_EQ(false, resolve_skylight_targets(&t));
}

static void test_resolve_real_local_skylight_readonly(void) {
    reset_mb_state();
    g_mb_use_real_dyld = 1;
    skylight_targets_t t;
    DV_ASSERT_EQ(true, resolve_skylight_targets(&t));
    DV_ASSERT(t.off_solarium_bl != 0);
    DV_ASSERT(t.off_sarlacc_show_bl != 0);
    DV_ASSERT(t.off_pkg_config_changed != 0);
    uint32_t bl = 0;
    DV_ASSERT_EQ(true, encode_arm64_bl(t.off_sarlacc_show_bl, t.off_pkg_config_changed, &bl));
}

static void test_find_windowserver_pid_canonical_path(void) {
    reset_mb_state();
    g_proc_list_err = 1;
    DV_ASSERT_EQ(-1, find_windowserver_pid());

    reset_mb_state();
    g_fake_procs[0] = (fake_proc_t){ 10, "/bin/sh" };
    g_fake_proc_count = 1;
    g_proc_list_err_second = 1;
    DV_ASSERT_EQ(-1, find_windowserver_pid());

    // Regression: spoofed /tmp/WindowServer MUST be rejected; only canonical system path matches!
    reset_mb_state();
    g_fake_procs[0] = (fake_proc_t){ 0, "/sbin/launchd" };
    g_fake_procs[1] = (fake_proc_t){ 500, "/tmp/WindowServer" };
    g_fake_procs[2] = (fake_proc_t){ 88, WINDOWSERVER_CANONICAL_PATH };
    g_fake_proc_count = 3;
    DV_ASSERT_EQ(88, find_windowserver_pid());

    // Only spoofed /tmp/WindowServer present -> returns -1
    g_fake_proc_count = 2;
    DV_ASSERT_EQ(-1, find_windowserver_pid());
}

static void test_patch_word_safety(void) {
    // 1. Unaligned address rejected immediately
    reset_mb_state();
    DV_ASSERT_EQ(false, patch_word(MB_MOCK_TASK, 0x200004002ULL, 0x52800020U));
    DV_ASSERT_EQ(0, g_suspend_calls);

    // 2. Regression: task_suspend failure MUST abort immediately without calling mach_vm_protect!
    reset_mb_state();
    g_addr_solarium = 0x200004008ULL;
    g_suspend_fail = 1;
    DV_ASSERT_EQ(false, patch_word(MB_MOCK_TASK, g_addr_solarium, 0x52800020U));
    DV_ASSERT_EQ(1, g_suspend_calls);
    DV_ASSERT_EQ(0, g_protect_calls);
    DV_ASSERT_EQ(0, g_write_count);
    DV_ASSERT_EQ(0, g_resume_calls);

    // 3. Normal success
    reset_mb_state();
    g_addr_solarium = 0x200004008ULL;
    g_mem_solarium = 0x94000020U;
    DV_ASSERT_EQ(true, patch_word(MB_MOCK_TASK, g_addr_solarium, 0x52800020U));
    DV_ASSERT_UEQ(0x52800020U, g_mem_solarium);
    DV_ASSERT_EQ(1, g_suspend_calls);
    DV_ASSERT_EQ(1, g_resume_calls);
    DV_ASSERT_EQ(1, g_icache_flush_calls);

    // 4. First RW protect fails -> VM_PROT_COPY succeeds
    reset_mb_state();
    g_addr_solarium = 0x200004008ULL;
    g_protect_fail_first = 1;
    DV_ASSERT_EQ(true, patch_word(MB_MOCK_TASK, g_addr_solarium, 0x52800020U));
    DV_ASSERT_EQ(1, g_resume_calls);

    // 5. Both RW and RW|COPY fail -> resumes task and returns false
    reset_mb_state();
    g_addr_solarium = 0x200004008ULL;
    g_protect_fail_all = 1;
    DV_ASSERT_EQ(false, patch_word(MB_MOCK_TASK, g_addr_solarium, 0x52800020U));
    DV_ASSERT_EQ(1, g_resume_calls);
    DV_ASSERT_EQ(0, g_write_count);

    // 6. mach_vm_write or RX restore failure -> returns false, still resumes task
    reset_mb_state();
    g_addr_solarium = 0x200004008ULL;
    g_vm_write_fail = 1;
    DV_ASSERT_EQ(false, patch_word(MB_MOCK_TASK, g_addr_solarium, 0x52800020U));
    DV_ASSERT_EQ(1, g_resume_calls);

    reset_mb_state();
    g_addr_solarium = 0x200004008ULL;
    g_protect_fail_rx = 1;
    DV_ASSERT_EQ(false, patch_word(MB_MOCK_TASK, g_addr_solarium, 0x52800020U));
    DV_ASSERT_EQ(1, g_resume_calls);
}

static void setup_menubar_main_env(void) {
    reset_mb_state();
    build_synthetic_skylight(1, 1, 1, 0, 0, 0);
    g_fake_procs[0] = (fake_proc_t){ 88, WINDOWSERVER_CANONICAL_PATH };
    g_fake_proc_count = 1;
    skylight_targets_t t;
    resolve_skylight_targets(&t);
    g_addr_solarium = t.off_solarium_bl + g_ws_slide;
    g_addr_sarlacc = t.off_sarlacc_show_bl + g_ws_slide;
    g_mem_solarium = t.orig_solarium_bl;
    g_mem_sarlacc = t.orig_sarlacc_show_bl;
}

static void test_menubar_main_regressions(void) {
    char *argv_apply[] = { "devitrify-menubar" };
    char *argv_restore[] = { "devitrify-menubar", "--restore" };
    char *argv_r[] = { "devitrify-menubar", "-r" };
    char *argv_help[] = { "devitrify-menubar", "--help" };
    char *argv_h[] = { "devitrify-menubar", "-h" };
    char *argv_bad[] = { "devitrify-menubar", "--bogus" };
    char *argv_extra[] = { "devitrify-menubar", "--restore", "extra" };

    // 1. CLI arg validation: --help/-h -> 0 (zero side effects); unknown/extra -> 2 (zero side effects)
    setup_menubar_main_env();
    DV_ASSERT_EQ(0, menubar_main(2, argv_help));
    DV_ASSERT_EQ(0, menubar_main(2, argv_h));
    DV_ASSERT_EQ(2, menubar_main(2, argv_bad));
    DV_ASSERT_EQ(2, menubar_main(3, argv_extra));
    DV_ASSERT_EQ(0, g_write_count);
    DV_ASSERT_EQ(0, g_ports_live);

    // 2. Error paths all deallocate task port cleanly (g_ports_live == 0)
    reset_mb_state();
    g_synth_present = 0;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    setup_menubar_main_env();
    g_fake_proc_count = 0;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    setup_menubar_main_env();
    g_tfp_fail = 1;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    setup_menubar_main_env();
    g_task_info_fail = 1;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    setup_menubar_main_env();
    g_read_infos_fail = 1;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    setup_menubar_main_env();
    g_read_insn_fail = 1;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    setup_menubar_main_env();
    g_mem_solarium = 0xdeadbeefU;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    // 3. Regression: unexpected _XSetSarlaccPathShow instruction rejected BEFORE patching anything!
    setup_menubar_main_env();
    uint32_t orig_sol = g_mem_solarium;
    g_mem_sarlacc = 0x11223344U;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_UEQ(orig_sol, g_mem_solarium);
    DV_ASSERT_EQ(0, g_write_count);
    DV_ASSERT_EQ(0, g_ports_live);

    // 4. Normal apply + symlink protection on /tmp/sarlacc_path.txt
    setup_menubar_main_env();
    orig_sol = g_mem_solarium;
    uint32_t orig_sar = g_mem_sarlacc;
    g_lstat_mode = S_IFLNK | 0777; // symlink -> must NOT unlink!
    DV_ASSERT_EQ(0, menubar_main(1, argv_apply));
    DV_ASSERT_UEQ(0x52800020U, g_mem_solarium);
    DV_ASSERT_UEQ(orig_sar, g_mem_sarlacc);
    DV_ASSERT_EQ(0, g_unlink_calls);
    DV_ASSERT_EQ(0, g_ports_live);

    // 5. Idempotent re-run -> 0 writes, 0 leaked ports
    g_write_count = 0;
    DV_ASSERT_EQ(0, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_write_count);
    DV_ASSERT_EQ(0, g_ports_live);

    // 6. --restore with regular /tmp/sarlacc_path.txt -> unlinks regular file & restores orig_sol
    g_lstat_mode = S_IFREG | 0644;
    DV_ASSERT_EQ(0, menubar_main(2, argv_restore));
    DV_ASSERT_UEQ(orig_sol, g_mem_solarium);
    DV_ASSERT_UEQ(orig_sar, g_mem_sarlacc);
    DV_ASSERT_EQ(1, g_unlink_calls);
    DV_ASSERT_STR_EQ(SARLACC_TMP_PATH, g_last_unlink_path);
    DV_ASSERT_EQ(0, g_ports_live);

    // -r idempotent
    g_write_count = 0;
    DV_ASSERT_EQ(0, menubar_main(2, argv_r));
    DV_ASSERT_EQ(0, g_write_count);
    DV_ASSERT_EQ(0, g_ports_live);

    // 7. Patch #1 failure -> returns 1, 0 leaked ports
    setup_menubar_main_env();
    g_protect_fail_on_patch_call = 1;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    // 8. Regression: Patch #2 failure ROLLS BACK addr_solarium to original instruction!
    setup_menubar_main_env();
    orig_sol = g_mem_solarium;
    g_protect_fail_on_patch_call = 2;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_UEQ(orig_sol, g_mem_solarium);
    DV_ASSERT_EQ(0, g_ports_live);

    // 9. Regression: Restore patch #3 failure returns 1 (not silently ignored!)
    setup_menubar_main_env();
    g_protect_fail_on_patch_call = 3;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    // 10. Regression: kCGNullDirectDisplay and SLSGetDisplayMenubarHeight error return 1
    setup_menubar_main_env();
    g_mem_solarium = 0x52800020U; // already patched
    g_main_display_id = kCGNullDirectDisplay;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);

    g_main_display_id = 1;
    g_menubar_height_err = kCGErrorFailure;
    DV_ASSERT_EQ(1, menubar_main(1, argv_apply));
    DV_ASSERT_EQ(0, g_ports_live);
}

int main(void) {
    DV_RUN_TEST(test_decode_adrp_add_and_bl_encoding);
    DV_RUN_TEST(test_resolve_skylight_targets_synthetic);
    DV_RUN_TEST(test_resolve_real_local_skylight_readonly);
    DV_RUN_TEST(test_find_windowserver_pid_canonical_path);
    DV_RUN_TEST(test_patch_word_safety);
    DV_RUN_TEST(test_menubar_main_regressions);
    DV_TEST_SUMMARY("test_menubar");
}
