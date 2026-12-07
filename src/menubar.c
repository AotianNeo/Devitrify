// devitrify-menubar: Enables the 33pt Solarium notched menu bar height in WindowServer
// while keeping SwiftUI/Solarium disabled system-wide.
//
// Zero hardcoded offsets: dynamically locates target instructions in SkyLight.framework
// by scanning __TEXT,__text instructions and __TEXT,__cstring cross-references, so it
// survives future macOS updates and dyld shared cache rebuilds automatically.

#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <libproc.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef DEVITRIFY_TESTING
#define dlopen dv_mb_dlopen
#define dladdr dv_mb_dladdr
#define _dyld_image_count dv_mb_dyld_image_count
#define _dyld_get_image_name dv_mb_dyld_get_image_name
#define _dyld_get_image_header dv_mb_dyld_get_image_header
#define _dyld_get_image_vmaddr_slide dv_mb_dyld_get_image_vmaddr_slide
#define proc_listallpids dv_mb_proc_listallpids
#define proc_pidpath dv_mb_proc_pidpath
#define task_for_pid dv_mb_task_for_pid
#define task_info dv_mb_task_info
#define task_suspend dv_mb_task_suspend
#define task_resume dv_mb_task_resume
#define mach_port_deallocate dv_mb_mach_port_deallocate
#define mach_vm_read_overwrite dv_mb_mach_vm_read_overwrite
#define mach_vm_protect dv_mb_mach_vm_protect
#define mach_vm_write dv_mb_mach_vm_write
#define mach_vm_machine_attribute dv_mb_mach_vm_machine_attribute
#define SLSDumpSarlaccCGPath dv_mb_SLSDumpSarlaccCGPath
#define SLSSetSarlaccPathShow dv_mb_SLSSetSarlaccPathShow
#define SLSGetDisplayMenubarHeight dv_mb_SLSGetDisplayMenubarHeight
#define CGMainDisplayID dv_mb_CGMainDisplayID
#define usleep dv_mb_usleep
#define lstat dv_mb_lstat
#define unlink dv_mb_unlink
#define main menubar_main
#endif

#define WINDOWSERVER_CANONICAL_PATH \
    "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"
#define SARLACC_TMP_PATH "/tmp/sarlacc_path.txt"

extern CGError SLSGetDisplayMenubarHeight(uint32_t display, uint32_t *height);
extern void SLSDumpSarlaccCGPath(void);
extern void SLSSetSarlaccPathShow(int show);

typedef struct {
    uint64_t off_solarium_bl;        // Unslid address of `bl _os_feature_enabled_impl` in WS::Features::solarium_menubar_enabled
    uint32_t orig_solarium_bl;       // Original `bl` instruction word in local shared cache
    uint64_t off_sarlacc_show_bl;    // Unslid address of `bl WSSetSarlaccDebugWindow` in _XSetSarlaccPathShow
    uint32_t orig_sarlacc_show_bl;   // Original `bl` instruction word in local shared cache
    uint64_t off_pkg_config_changed; // Unslid entry address of PKGDisplay_display_config_changed
} skylight_targets_t;

static uint64_t decode_adrp_add(const uint32_t *code, size_t idx, uint32_t *out_rd2) {
    uint32_t insn1 = code[idx];
    uint32_t insn2 = code[idx + 1];
    if ((insn1 & 0x9f000000U) != 0x90000000U || (insn2 & 0xff800000U) != 0x91000000U) return 0;
    uint32_t rd1 = insn1 & 0x1fU;
    uint32_t rn2 = (insn2 >> 5) & 0x1fU;
    if (rd1 != rn2) return 0;
    if (out_rd2) *out_rd2 = insn2 & 0x1fU;
    int64_t immhi = (int64_t)((insn1 >> 5) & 0x7ffffU);
    int64_t immlo = (int64_t)((insn1 >> 29) & 0x3U);
    int64_t page_off = (immhi << 2) | immlo;
    if (page_off & (1LL << 20)) page_off |= ~((1LL << 21) - 1);
    uint64_t page = ((uint64_t)&code[idx] & ~0xfffULL) + ((uint64_t)page_off << 12);
    uint32_t imm12 = (insn2 >> 10) & 0xfffU;
    if ((insn2 >> 22) & 1U) imm12 <<= 12;
    return page + imm12;
}

static bool str_in_section_equals(uint64_t addr, uint64_t start, uint64_t end, const char *lit) {
    if (start == 0 || addr < start || addr >= end) return false;
    size_t avail = (size_t)(end - addr);
    size_t lit_len = strlen(lit);
    if (lit_len >= avail) return false;
    return memcmp((const void *)(uintptr_t)addr, lit, lit_len + 1) == 0;
}

static bool cstr_equals_bounded(uint64_t addr, uint64_t cstr_start, uint64_t cstr_end,
                                uint64_t oslog_start, uint64_t oslog_end, const char *lit) {
    return str_in_section_equals(addr, cstr_start, cstr_end, lit) ||
           str_in_section_equals(addr, oslog_start, oslog_end, lit);
}

static bool resolve_skylight_targets(skylight_targets_t *out) {
    memset(out, 0, sizeof(*out));
    if (!dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)) {
        return false;
    }

    const struct mach_header_64 *mh = NULL;
    intptr_t slide = 0;
    uint32_t img_count = _dyld_image_count();
    for (uint32_t i = 0; i < img_count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, "/SkyLight.framework/")) {
            mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!mh || mh->magic != MH_MAGIC_64) return false;

    const uint32_t *code = NULL;
    size_t code_count = 0;
    uint64_t code_start = 0;
    uint64_t cstr_start = 0, cstr_end = 0;
    uint64_t oslog_start = 0, oslog_end = 0;

    const uint8_t *lc = (const uint8_t *)(mh + 1);
    const uint8_t *lc_end = lc + mh->sizeofcmds;
    for (uint32_t j = 0; j < mh->ncmds; j++) {
        if (lc + sizeof(struct load_command) > lc_end) break;
        const struct load_command *cmd = (const struct load_command *)lc;
        if (cmd->cmdsize < sizeof(struct load_command) || lc + cmd->cmdsize > lc_end) break;

        if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__TEXT", sizeof(seg->segname)) == 0) {
                size_t max_sects = (cmd->cmdsize - sizeof(struct segment_command_64)) / sizeof(struct section_64);
                uint32_t nsects = seg->nsects < max_sects ? seg->nsects : (uint32_t)max_sects;
                const struct section_64 *sects = (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < nsects; s++) {
                    if (strncmp(sects[s].sectname, "__text", sizeof(sects[s].sectname)) == 0 &&
                        sects[s].size >= 24) {
                        code_start = sects[s].addr + (uint64_t)slide;
                        code = (const uint32_t *)(uintptr_t)code_start;
                        code_count = (size_t)(sects[s].size / 4);
                    } else if (strncmp(sects[s].sectname, "__cstring", sizeof(sects[s].sectname)) == 0 &&
                               sects[s].size > 0) {
                        cstr_start = sects[s].addr + (uint64_t)slide;
                        cstr_end = cstr_start + sects[s].size;
                    } else if (strncmp(sects[s].sectname, "__oslogstring", sizeof(sects[s].sectname)) == 0 &&
                               sects[s].size > 0) {
                        oslog_start = sects[s].addr + (uint64_t)slide;
                        oslog_end = oslog_start + sects[s].size;
                    }
                }
                break;
            }
        }
        lc += cmd->cmdsize;
    }
    if (!code || code_count < 7 || (cstr_start == 0 && oslog_start == 0)) return false;

    for (size_t k = 0; k + 6 < code_count; k++) {
        uint32_t rd1 = 0;
        uint64_t s1 = decode_adrp_add(code, k, &rd1);
        bool in_cstr = (cstr_start != 0 && s1 >= cstr_start && s1 < cstr_end);
        bool in_oslog = (oslog_start != 0 && s1 >= oslog_start && s1 < oslog_end);
        if (!in_cstr && !in_oslog) continue;

        // 1. WS::Features::solarium_menubar_enabled():
        //    adrp/add x0, "SwiftUI"; adrp/add x1, "Solarium"; bl _os_feature_enabled_impl
        if (!out->off_solarium_bl && rd1 == 0 &&
            cstr_equals_bounded(s1, cstr_start, cstr_end, oslog_start, oslog_end, "SwiftUI")) {
            uint32_t rd2 = 0;
            uint64_t s2 = decode_adrp_add(code, k + 2, &rd2);
            if (rd2 == 1 && cstr_equals_bounded(s2, cstr_start, cstr_end, oslog_start, oslog_end, "Solarium")) {
                if ((code[k + 4] & 0xfc000000U) == 0x94000000U) {
                    Dl_info info = {0};
                    dladdr((const void *)&code[k], &info);
                    if ((info.dli_sname && strstr(info.dli_sname, "solarium_menubar_enabled")) ||
                        ((code[k + 5] & 0xff000000U) != 0x34000000U)) {
                        out->off_solarium_bl = (uint64_t)(uintptr_t)&code[k + 4] - (uint64_t)slide;
                        out->orig_solarium_bl = code[k + 4];
                    }
                }
            }
        }

        // 2. _XSetSarlaccPathShow: immediately precedes _XDumpSarlaccPath (which references "/tmp/sarlacc_path.txt")
        if (!out->off_sarlacc_show_bl &&
            cstr_equals_bounded(s1, cstr_start, cstr_end, oslog_start, oslog_end, SARLACC_TMP_PATH)) {
            for (size_t b = 1; b < 64 && b <= k; b++) {
                // `ldr w0, [x0, #0x20]` (0xb9402000) followed by `bl WSSetSarlaccDebugWindow`
                if (code[k - b] == 0xb9402000U && ((code[k - b + 1] & 0xfc000000U) == 0x94000000U)) {
                    out->off_sarlacc_show_bl = (uint64_t)(uintptr_t)&code[k - b + 1] - (uint64_t)slide;
                    out->orig_sarlacc_show_bl = code[k - b + 1];
                    break;
                }
            }
        }

        // 3. PKGDisplay_display_config_changed: references "PKGDisplay %{public}s is already inactive"
        if (!out->off_pkg_config_changed &&
            cstr_equals_bounded(s1, cstr_start, cstr_end, oslog_start, oslog_end,
                                "PKGDisplay %{public}s is already inactive")) {
            uint64_t entry_addr = 0;
            Dl_info info = {0};
            if (dladdr((const void *)&code[k], &info) && info.dli_saddr) {
                uint64_t saddr = (uint64_t)(uintptr_t)info.dli_saddr;
                if (saddr >= code_start && saddr <= (uint64_t)(uintptr_t)&code[k] &&
                    (saddr & 3ULL) == 0 && *(const uint32_t *)(uintptr_t)saddr == 0xd503237fU) {
                    entry_addr = saddr;
                }
            }
            if (!entry_addr) {
                for (size_t b = 1; b < 128 && b <= k; b++) {
                    if (code[k - b] == 0xd503237fU) { // pacibsp
                        entry_addr = (uint64_t)(uintptr_t)&code[k - b];
                        break;
                    }
                }
            }
            if (entry_addr) {
                out->off_pkg_config_changed = entry_addr - (uint64_t)slide;
            }
        }
    }

    return out->off_solarium_bl && out->off_sarlacc_show_bl && out->off_pkg_config_changed;
}

static pid_t find_windowserver_pid(void) {
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return -1;
    size_t cap = (size_t)count * 2;
    size_t max_cap = (size_t)INT_MAX / sizeof(pid_t);
    if (cap > max_cap) cap = max_cap;

    pid_t *pids = calloc(cap, sizeof(pid_t));
    if (!pids) return -1;
    int actual = proc_listallpids(pids, (int)(cap * sizeof(pid_t)));
    if (actual <= 0) {
        free(pids);
        return -1;
    }

    pid_t found = -1;
    for (int i = 0; i < actual; i++) {
        if (pids[i] <= 0) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(pids[i], path, sizeof(path)) > 0 &&
            strcmp(path, WINDOWSERVER_CANONICAL_PATH) == 0) {
            found = pids[i];
            break;
        }
    }
    free(pids);
    return found;
}

static bool encode_arm64_bl(uint64_t from_addr, uint64_t to_addr, uint32_t *out_insn) {
    if ((from_addr & 3ULL) != 0 || (to_addr & 3ULL) != 0 || !out_insn) return false;
    int64_t diff = (int64_t)to_addr - (int64_t)from_addr;
    if ((diff & 3LL) != 0) return false;
    int64_t rel = diff >> 2;
    if (rel < -0x2000000LL || rel > 0x1ffffffLL) return false;
    *out_insn = 0x94000000U | ((uint32_t)rel & 0x03ffffffU);
    return true;
}

static bool patch_word(mach_port_t task, mach_vm_address_t addr, uint32_t val) {
    if ((addr & 3ULL) != 0) return false;
    mach_vm_size_t page_size = (mach_vm_size_t)vm_page_size;
    if (page_size == 0) page_size = 0x4000;
    mach_vm_address_t page = addr & ~(page_size - 1ULL);

    // Block termination signals while WindowServer is suspended so Ctrl-C / SIGTERM
    // cannot leave WindowServer permanently frozen.
    sigset_t block_set, old_set;
    sigemptyset(&block_set);
    sigaddset(&block_set, SIGINT);
    sigaddset(&block_set, SIGTERM);
    sigaddset(&block_set, SIGHUP);
    sigaddset(&block_set, SIGQUIT);
    bool sig_blocked = (sigprocmask(SIG_BLOCK, &block_set, &old_set) == 0);

    if (task_suspend(task) != KERN_SUCCESS) {
        if (sig_blocked) sigprocmask(SIG_SETMASK, &old_set, NULL);
        return false;
    }

    kern_return_t kr = mach_vm_protect(task, page, page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        kr = mach_vm_protect(task, page, page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    }
    if (kr != KERN_SUCCESS) {
        task_resume(task);
        if (sig_blocked) sigprocmask(SIG_SETMASK, &old_set, NULL);
        return false;
    }

    kr = mach_vm_write(task, addr, (vm_offset_t)&val, sizeof(val));
    kern_return_t kr_prot = mach_vm_protect(task, page, page_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    vm_machine_attribute_val_t mattr_val = MATTR_VAL_ICACHE_FLUSH;
    mach_vm_machine_attribute(task, page, page_size, MATTR_CACHE, &mattr_val);
    task_resume(task);
    if (sig_blocked) sigprocmask(SIG_SETMASK, &old_set, NULL);
    return kr == KERN_SUCCESS && kr_prot == KERN_SUCCESS;
}

static void print_usage(FILE *stream) {
    fprintf(stream, "Usage: devitrify-menubar [--restore | -r | --help | -h]\n");
}

int main(int argc, char **argv) {
    bool restore = false;
    if (argc == 2) {
        if (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0) {
            print_usage(stdout);
            return 0;
        }
        if (strcmp(argv[1], "--restore") == 0 || strcmp(argv[1], "-r") == 0) {
            restore = true;
        } else {
            fprintf(stderr, "devitrify-menubar: unknown argument '%s'.\n", argv[1]);
            print_usage(stderr);
            return 2;
        }
    } else if (argc > 2) {
        fprintf(stderr, "devitrify-menubar: too many arguments.\n");
        print_usage(stderr);
        return 2;
    }

    int rc = 1;
    mach_port_t task = MACH_PORT_NULL;

    skylight_targets_t targets;
    if (!resolve_skylight_targets(&targets)) {
        fprintf(stderr, "devitrify-menubar: failed to resolve SkyLight targets.\n");
        goto cleanup;
    }

    pid_t ws_pid = find_windowserver_pid();
    if (ws_pid <= 0) {
        fprintf(stderr, "devitrify-menubar: WindowServer not found.\n");
        goto cleanup;
    }

    kern_return_t kr = task_for_pid(mach_task_self(), ws_pid, &task);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "devitrify-menubar: task_for_pid(%d) failed: %s\n", ws_pid, mach_error_string(kr));
        goto cleanup;
    }

    struct task_dyld_info dyld_info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&dyld_info, &count) != KERN_SUCCESS) {
        fprintf(stderr, "devitrify-menubar: TASK_DYLD_INFO failed.\n");
        goto cleanup;
    }

    struct dyld_all_image_infos infos;
    mach_vm_size_t out_size = 0;
    if (mach_vm_read_overwrite(task, dyld_info.all_image_info_addr, sizeof(infos),
                               (mach_vm_address_t)&infos, &out_size) != KERN_SUCCESS) {
        fprintf(stderr, "devitrify-menubar: failed to read dyld_all_image_infos.\n");
        goto cleanup;
    }

    uintptr_t ws_slide = infos.sharedCacheSlide;
    uint64_t addr_solarium = targets.off_solarium_bl + ws_slide;
    uint64_t addr_sarlacc_show = targets.off_sarlacc_show_bl + ws_slide;
    uint64_t addr_pkg_changed = targets.off_pkg_config_changed + ws_slide;

    uint32_t bl_pkg_changed = 0;
    if (!encode_arm64_bl(addr_sarlacc_show, addr_pkg_changed, &bl_pkg_changed)) {
        fprintf(stderr, "devitrify-menubar: BL displacement out of range (0x%llx -> 0x%llx).\n",
                addr_sarlacc_show, addr_pkg_changed);
        goto cleanup;
    }
    uint32_t mov_w0_1 = 0x52800020U;

    uint32_t cur_solarium = 0;
    if (mach_vm_read_overwrite(task, addr_solarium, sizeof(cur_solarium),
                               (mach_vm_address_t)&cur_solarium, &out_size) != KERN_SUCCESS) {
        fprintf(stderr, "devitrify-menubar: failed to read target instruction.\n");
        goto cleanup;
    }
    if (cur_solarium != targets.orig_solarium_bl && cur_solarium != mov_w0_1) {
        fprintf(stderr, "devitrify-menubar: unexpected instruction 0x%08x at 0x%llx.\n", cur_solarium, addr_solarium);
        goto cleanup;
    }

    uint32_t desired_insn = restore ? targets.orig_solarium_bl : mov_w0_1;
    if (cur_solarium != desired_insn) {
        uint32_t cur_sarlacc = 0;
        if (mach_vm_read_overwrite(task, addr_sarlacc_show, sizeof(cur_sarlacc),
                                   (mach_vm_address_t)&cur_sarlacc, &out_size) != KERN_SUCCESS ||
            cur_sarlacc != targets.orig_sarlacc_show_bl) {
            fprintf(stderr, "devitrify-menubar: unexpected _XSetSarlaccPathShow instruction 0x%08x.\n", cur_sarlacc);
            goto cleanup;
        }

        if (!patch_word(task, addr_solarium, desired_insn)) {
            fprintf(stderr, "devitrify-menubar: failed to patch solarium_menubar_enabled.\n");
            goto cleanup;
        }

        if (!patch_word(task, addr_sarlacc_show, bl_pkg_changed)) {
            fprintf(stderr, "devitrify-menubar: failed to patch _XSetSarlaccPathShow; rolling back.\n");
            (void)patch_word(task, addr_solarium, cur_solarium);
            goto cleanup;
        }

        SLSDumpSarlaccCGPath();
        usleep(100000);
        SLSSetSarlaccPathShow(0);
        usleep(200000);

        struct stat st;
        if (lstat(SARLACC_TMP_PATH, &st) == 0 && S_ISREG(st.st_mode)) {
            unlink(SARLACC_TMP_PATH);
        }

        if (!patch_word(task, addr_sarlacc_show, targets.orig_sarlacc_show_bl)) {
            fprintf(stderr, "devitrify-menubar: CRITICAL: failed to restore _XSetSarlaccPathShow.\n");
            goto cleanup;
        }
    }

    CGDirectDisplayID main_display = CGMainDisplayID();
    if (main_display == kCGNullDirectDisplay) {
        fprintf(stderr, "devitrify-menubar: CGMainDisplayID() returned kCGNullDirectDisplay.\n");
        goto cleanup;
    }
    uint32_t h_after = 0;
    CGError cg_err = SLSGetDisplayMenubarHeight(main_display, &h_after);
    if (cg_err != kCGErrorSuccess) {
        fprintf(stderr, "devitrify-menubar: SLSGetDisplayMenubarHeight failed (%d).\n", (int)cg_err);
        goto cleanup;
    }
    printf("devitrify-menubar: menu bar height is now %u pt.\n", h_after);
    rc = 0;

cleanup:
    if (task != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), task);
    }
    return rc;
}
