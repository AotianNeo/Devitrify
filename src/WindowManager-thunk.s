#if defined(__arm64__) || defined(__aarch64__)

#if defined(__arm64e__) || (defined(__has_feature) && __has_feature(ptrauth_calls))
#define DV_WM_PTRAUTH 1
#else
#define DV_WM_PTRAUTH 0
#endif

.text
.p2align 2
.globl "_$s13WindowManager17ExposeCoordinatorC06createC16GestureAssertion9directionAA0cfG0CAG9DirectionO_tKFTj"
"_$s13WindowManager17ExposeCoordinatorC06createC16GestureAssertion9directionAA0cfG0CAG9DirectionO_tKFTj":
    mov x21, #0
    mov x0, #0
    b _dv_wm_make_expose_gesture_assertion

// void *dv_wm_acquire_expose_disable_assertion(void *shared_fn, void *create_fn)
// Calls WindowManager.shared (returns +1 retained in x0), invokes
// createExposeDisableAssertion() with guaranteed swiftself (x20) and swifterror (x21)=0,
// releases WindowManager.shared via _swift_release, and returns the +1
// ExposeDisableAssertion or NULL on error (releasing swifterror via _swift_errorRelease).
.p2align 2
.private_extern _dv_wm_acquire_expose_disable_assertion
_dv_wm_acquire_expose_disable_assertion:
    .cfi_startproc
#if DV_WM_PTRAUTH
    pacibsp
#endif
    stp x22, x21, [sp, #-48]!
    stp x20, x19, [sp, #16]
    stp x29, x30, [sp, #32]
    add x29, sp, #32
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    .cfi_offset w19, -24
    .cfi_offset w20, -32
    .cfi_offset w21, -40
    .cfi_offset w22, -48

    cbz x0, Ldv_wm_acquire_fail
    cbz x1, Ldv_wm_acquire_fail

    mov x19, x1
#if DV_WM_PTRAUTH
    blraaz x0
#else
    blr x0
#endif
    cbz x0, Ldv_wm_acquire_fail

    mov x20, x0
    mov x22, x0
    mov x21, #0
#if DV_WM_PTRAUTH
    blraaz x19
#else
    blr x19
#endif
    mov x19, x0
    mov x20, x21

    mov x0, x22
    bl _swift_release

    cbnz x20, Ldv_wm_acquire_error
    mov x0, x19
    b Ldv_wm_acquire_done

Ldv_wm_acquire_error:
    mov x0, x20
    bl _swift_errorRelease
Ldv_wm_acquire_fail:
    mov x0, #0

Ldv_wm_acquire_done:
    ldp x29, x30, [sp, #32]
    ldp x20, x19, [sp, #16]
    ldp x22, x21, [sp], #48
#if DV_WM_PTRAUTH
    retab
#else
    ret
#endif
    .cfi_endproc

// void dv_wm_release_object(void *object)
.p2align 2
.private_extern _dv_wm_release_object
_dv_wm_release_object:
    .cfi_startproc
    cbz x0, Ldv_wm_release_null
    b _swift_release
Ldv_wm_release_null:
    ret
    .cfi_endproc

#elif defined(__x86_64__)
.text
.p2align 4
.globl "_$s13WindowManager17ExposeCoordinatorC06createC16GestureAssertion9directionAA0cfG0CAG9DirectionO_tKFTj"
"_$s13WindowManager17ExposeCoordinatorC06createC16GestureAssertion9directionAA0cfG0CAG9DirectionO_tKFTj":
    xorl %r12d, %r12d
    xorl %edi, %edi
    jmp _dv_wm_make_expose_gesture_assertion

.p2align 4
.private_extern _dv_wm_acquire_expose_disable_assertion
_dv_wm_acquire_expose_disable_assertion:
    .cfi_startproc
    xorl %eax, %eax
    ret
    .cfi_endproc

.p2align 4
.private_extern _dv_wm_release_object
_dv_wm_release_object:
    .cfi_startproc
    testq %rdi, %rdi
    jz Ldv_wm_release_null_x64
    jmp _swift_release
Ldv_wm_release_null_x64:
    ret
    .cfi_endproc

#else
#error "Unsupported architecture for WindowManager-thunk.s"
#endif
